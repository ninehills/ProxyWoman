import FlowStore
import Foundation
import NIOCore
import NIOHTTP1
import RulesEngine

enum HTTPRetryPolicy { case existingProxyPolicy, never }
struct HTTPExecutionPolicy {
    var rulesEnabled = true, retry: HTTPRetryPolicy = .existingProxyPolicy, rejectsListener = false, recordsWhilePaused = false, virtualClient = false, http1Only = false
}
enum ExchangeRuleContinuation {
    case network(head: HTTPMessageHead, body: ExactBodySource?), local(MapLocalAction), localDirectory(DirectoryRoute), generated(GeneratedResponse), close(RulesEngine.CloseMode, ruleName: String)
}
struct ExchangeRuleFailure: Error, Equatable {
    let code: HTTPLocalFailureCode, message: String
    static func rejected(_ error: HTTPMutationError) -> Self { .init(code: .ruleRejected, message: HTTPLocalFailureText.ruleRejected(code: error.code.rawValue)) }
    static func unsupported(_ action: String) -> Self { .init(code: .ruleActionUnsupported, message: HTTPLocalFailureText.ruleActionUnsupported(action: action)) }
    static func selfTarget(_ authority: String) -> Self { .init(code: .ruleSelfTarget, message: HTTPLocalFailureText.ruleSelfTarget(authority: authority)) }
}

enum EffectiveRequestRoute {
    static func target(original: HTTPMessageTarget, decision: RequestRuleDecision) throws -> HTTPMessageTarget {
        guard case .remote(let remote) = decision.route else { return original }
        let target = remote.target(applyingTo: original)
        try HTTPMutationValidator.validate(head: .request(target, headers: []), body: .init(length: nil, complete: true, changed: false))
        return target
    }
    static func sanitizedHeaders(_ headers: [HeaderField], from original: HTTPMessageTarget, to target: HTTPMessageTarget,
                                 preserveCredentials: Bool, explicitCredentialFields: [HeaderField] = []) -> [HeaderField] {
        RequestRouting.sanitizedHeaders(headers, from: original, to: target, preserveCredentials: preserveCredentials, explicitCredentialFields: explicitCredentialFields)
    }
    static func requestTarget(_ target: HTTPMessageTarget) -> RequestTarget {
        RequestTarget(host: target.host, port: target.port, originForm: target.pathAndQuery, defaultPort: target.scheme.lowercased() == "https" ? 443 : 80)
    }
    static func resolve(_ target: RequestTarget, scheme: String, upgrade: Bool, remapped: Bool, listeners: ProxyListenerEndpoints?, http1Only: Bool = false) throws -> UpstreamRoute {
        if remapped, listeners?.containsLiteral(host: target.host, port: target.port) == true { throw ProxySelfTargetError(authority: target.authority) }
        return UpstreamRoute(scheme: scheme, host: target.host, port: target.port, policy: upgrade ? .http1OnlyUpgrade : (http1Only ? .http1Only : .automatic), rejectsListener: remapped)
    }
}

final class ExchangeFactsState {
    private(set) var upstream = FlowConnectionInfo(), upstreamVersion: HTTPWireVersion?
    func record(_ lease: UpstreamLease) -> FlowConnectionInfo {
        (upstream, upstreamVersion) = (ConnectionInfoReader.upstream(of: lease), lease.version)
        return upstream
    }
}

final class ExchangeRuleSession {
    struct FactsSource {
        weak var connection: HTTPOutboundEnvironment?
        var clientVersion: HTTPWireVersion?, state: ExchangeFactsState?, virtualClient = false, comment: () -> String? = { nil }, requestStartedAt = Date()
        static func exchange(connection: HTTPOutboundEnvironment, clientVersion: HTTPWireVersion, state: ExchangeFactsState,
                             virtualClient: Bool, comment: @escaping () -> String?) -> Self {
            Self(connection: connection, clientVersion: clientVersion, state: state, virtualClient: virtualClient, comment: comment)
        }
    }
    private struct ActionKey: Hashable { let ruleID: UUID, actionIndex: Int? }
    let snapshot: RuleSnapshot, originalRequest: HTTPMessageHead, originalTarget: HTTPMessageTarget, allowance: RegexAllowance
    private let hits: RuleHitCounter?, upgradeCandidate: Bool, factsSource: FactsSource, limitsProvider: () -> RulesLimits, patternCache: PatternCache
    private(set) var provenance: FlowProvenance, requestDecision: RequestRuleDecision?, responseDecision: ResponseRuleDecision?
    private var responseMatches: RuleMatchSummary?, settledBodyActions: Set<ActionKey> = []
    private var offLoopTask: Task<Void, Never>?, deferredTasks: [UUID: Task<Void, Never>] = [:], responseIsLocal = false
    private var evaluatedRequestRules: Set<UUID> = [], evaluatedResponseRules: Set<UUID> = []
    private var highestAppliedMarkOrder: (point: Int, position: Int)?, commentAfterRequest: String??, pendingAnnotations: [FlowAnnotation] = []
    private lazy var rulesByID = Dictionary(snapshot.evaluationOrder.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    private lazy var positionByID = Dictionary(snapshot.evaluationOrder.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
    private lazy var readsComment = snapshot.evaluationOrder.contains { $0.conditions.rows.contains { $0.field == .comment } }
    init(snapshot: RuleSnapshot, hits: RuleHitCounter?, originalRequest: HTTPMessageHead, provenance: FlowProvenance,
         factsSource: FactsSource = FactsSource(), allowance: RegexAllowance = RegexAllowance(),
         limits: @escaping () -> RulesLimits = { RulesLimits() }, cache: PatternCache = .shared) {
        guard case .request(let target, let headers) = originalRequest else { preconditionFailure("request head required") }
        (self.snapshot, self.hits, self.originalRequest, self.originalTarget, self.provenance) = (snapshot, hits, originalRequest, target, provenance)
        (self.upgradeCandidate, self.factsSource, self.allowance, self.limitsProvider, self.patternCache) = (
            HTTPMutationValidator.isUpgradeCandidate(headers), factsSource, allowance, limits, cache)
    }
    func facts() -> ExchangeFacts {
        let app: ExchangeFacts.AppLookup = snapshot.requirements.clientApp
            ? (factsSource.virtualClient ? .notApplicable : (factsSource.connection?.knownClient.map(ExchangeFacts.AppLookup.known) ?? .unknown)) : .notApplicable
        return ExchangeFacts(
            clientIP: factsSource.connection?.clientIP, remoteIP: factsSource.state?.upstream.remoteIP,
            clientHTTPVersion: factsSource.clientVersion, upstreamHTTPVersion: factsSource.state?.upstreamVersion,
            clientTLSVersion: factsSource.connection?.downstreamTLSVersion, upstreamTLSVersion: factsSource.state?.upstream.upstreamTLSVersion,
            certificate: factsSource.state?.upstream.upstreamCertificate, app: app, requestStartedAt: factsSource.requestStartedAt,
            comment: readsComment ? commentAfterRequest ?? factsSource.comment() : nil, rulesModified: provenance.rulesModified)
    }
    func drainAnnotations() -> [FlowAnnotation] {
        defer { pendingAnnotations.removeAll() }
        return pendingAnnotations
    }
    func prepareRequest(limits: RulesLimits = RulesLimits()) throws -> RequestRuleDecision {
        precondition(requestDecision == nil, "request rules run once")
        let entering = facts()
        return try commitRequest(entering: entering) {
            try RuleEvaluator.request(originalRequest, snapshot: snapshot, hits: hits, facts: entering, allowance: allowance, limits: limits, cache: patternCache)
        }
    }
    func prepareRequestOffLoop(peek: BodyPeek, limits: RulesLimits, cache: PatternCache, on loop: EventLoop) -> EventLoopFuture<RequestRuleDecision> {
        loop.preconditionInEventLoop()
        precondition(requestDecision == nil, "request rules run once")
        let entering = facts(), original = originalRequest, snapshot = snapshot, hits = hits, allowance = allowance
        return offLoop(on: loop, {
            try RuleEvaluator.request(original, snapshot: snapshot, hits: hits, facts: entering, allowance: allowance, limits: limits, cache: cache, requestBody: peek)
        }, commit: { try self.commitRequest(entering: entering, $0) })
    }
    func prepareResponse(_ original: HTTPMessageHead, isLocalResponse: Bool = false, limits: RulesLimits = RulesLimits()) throws -> ResponseRuleDecision {
        guard let request = requestDecision else { preconditionFailure("response follows request") }
        guard responseMatches == nil else { throw ExchangeRuleFailure.unsupported("repeatedResponse") }
        responseIsLocal = isLocalResponse
        let entering = facts()
        return try commitResponse {
            try RuleEvaluator.response(original, after: request, snapshot: snapshot, requestWasUpgradeCandidate: upgradeCandidate,
                                       isLocalResponse: isLocalResponse, hits: hits, facts: entering, allowance: allowance, limits: limits, cache: patternCache)
        }
    }
    func prepareResponseOffLoop(
        _ original: HTTPMessageHead, isLocalResponse: Bool, limits: RulesLimits, cache: PatternCache, responseBody: BodyPeek = .notCollected, on loop: EventLoop
    ) -> EventLoopFuture<ResponseRuleDecision> {
        loop.preconditionInEventLoop()
        guard let request = requestDecision else { preconditionFailure("response follows request") }
        guard responseMatches == nil else { return loop.makeFailedFuture(ExchangeRuleFailure.unsupported("repeatedResponse")) }
        responseIsLocal = isLocalResponse
        let entering = facts(), snapshot = snapshot, upgrade = upgradeCandidate, hits = hits, allowance = allowance
        return offLoop(on: loop, {
            try RuleEvaluator.response(original, after: request, snapshot: snapshot, requestWasUpgradeCandidate: upgrade,
                                       isLocalResponse: isLocalResponse, hits: hits, facts: entering, allowance: allowance, limits: limits, cache: cache, responseBody: responseBody)
        }, commit: { try self.commitResponse($0) })
    }
    private func offLoop<T: Sendable>(on loop: EventLoop, _ evaluate: @escaping @Sendable () throws -> T, commit: @escaping (() throws -> T) throws -> T) -> EventLoopFuture<T> {
        let promise = loop.makePromise(of: T.self), committed = loop.makePromise(of: T.self)
        offLoopTask = promise.completeWithTask {
            try Task.checkCancellation()
            return try evaluate()
        }
        promise.futureResult.assumeIsolated().whenComplete { result in
            self.offLoopTask = nil
            committed.completeWith(Result { try commit { try result.get() } })
        }
        return committed.futureResult
    }
    func cancelOffLoop() {
        offLoopTask?.cancel()
        offLoopTask = nil
        deferredTasks.values.forEach { $0.cancel() }
        deferredTasks.removeAll()
    }
    private func commit<T>(point: Int, _ evaluate: () throws -> T, onError: (RuleEvaluationError) -> Void, apply: (T) -> Void) throws -> T {
        do {
            let decision = try evaluate()
            apply(decision)
            return decision
        } catch let error as RuleEvaluationError {
            recordAppliedMarks(error.annotations, point: point)
            pendingAnnotations += error.annotations
            onError(error)
            throw ExchangeRuleFailure.rejected(error.mutation)
        } catch let error as HTTPMutationError { throw ExchangeRuleFailure.rejected(error) }
    }
    private func commitRequest(entering: ExchangeFacts, _ evaluate: () throws -> RequestRuleDecision) throws -> RequestRuleDecision {
        try commit(point: 0, evaluate, onError: { if $0.matches.hasRecords { provenance.ruleMatches = $0.matches } }) { d in
            requestDecision = d
            evaluatedRequestRules.formUnion(d.matches.ruleIDs + d.matches.outcomes.map(\.ruleID))
            if readsComment { commentAfterRequest = Self.comment(entering.comment, after: d.annotations) }
            recordAppliedMarks(d.annotations, point: 0)
            pendingAnnotations += d.annotations
            if d.matches.hasRecords { provenance.ruleMatches = d.matches }
            if d.rulesModified { provenance.rulesModified = true }
        }
    }
    private func commitResponse(_ evaluate: () throws -> ResponseRuleDecision) throws -> ResponseRuleDecision {
        try commit(point: 1, evaluate, onError: {
            responseMatches = $0.matches
            merge($0.matches)
        }) { d in
            responseDecision = d
            evaluatedResponseRules.formUnion(d.matches.ruleIDs + d.matches.outcomes.map(\.ruleID))
            recordAppliedMarks(d.annotations, point: 1)
            pendingAnnotations += d.annotations
            responseMatches = d.matches
            merge(d.matches)
            if d.rulesModified { provenance.rulesModified = true }
        }
    }
    func assessRequestBodyNeed(cache: PatternCache) -> BodyNeedAssessment {
        snapshot.requirements.requestBody ? RuleEvaluator.assessRequestBodyNeed(originalRequest, snapshot: snapshot, facts: facts(), cache: cache) : .none
    }
    func assessResponseBodyNeed(_ original: HTTPMessageHead, cache: PatternCache) -> BodyNeedAssessment {
        guard snapshot.requirements.responseBody, let request = requestDecision else { return .none }
        return RuleEvaluator.assessResponseBodyNeed(original, after: request, snapshot: snapshot, facts: facts(), cache: cache)
    }
    func applyDeferredRequestBody(_ peek: BodyPeek, limits: RulesLimits, cache: PatternCache, on loop: EventLoop) -> EventLoopFuture<Void> {
        loop.preconditionInEventLoop()
        guard var request = requestDecision, var carry = request.carry else { return loop.makeSucceededVoidFuture() }
        carry.requestBody = peek
        request.carry = carry
        requestDecision = request
        let ordered = snapshot.evaluationOrder, stopPos = carry.finalStop?.position ?? ordered.count
        let candidates = ordered.prefix(stopPos).filter { r in
            !Self.isConnectOnlyRule(r) && r.conditions.judgmentPoint < .response && !evaluatedRequestRules.contains(r.id)
                && r.conditions.rows.contains { $0.field == .requestBody } && r.actions.allSatisfy { $0.kind.isAnnotation || $0.kind.isConnectOnly }
        }
        guard !candidates.isEmpty else {
            return responseDecision != nil ? applyDeferredResponseObservations(limits: limits, cache: cache, on: loop) : loop.makeSucceededVoidFuture()
        }
        evaluatedRequestRules.formUnion(candidates.map(\.id))
        let deferred = Self.deferredSnapshot(revision: snapshot.revision, rules: Array(candidates))
        let effectiveHead = HTTPMessageHead.request(carry.target, headers: carry.requestHeaders)
        var entering = facts()
        entering.rulesModified = entering.rulesModified || request.rulesModified
        let captured = entering, hits = self.hits, allowance = self.allowance
        return runDeferred(on: loop, work: {
            try RuleEvaluator.request(effectiveHead, snapshot: deferred, hits: hits, facts: captured, allowance: allowance, limits: limits, cache: cache, requestBody: peek)
        }, apply: { d in
            if self.readsComment { self.commentAfterRequest = Self.comment(captured.comment, after: d.annotations) }
            self.pendingAnnotations += self.filterDeferredAnnotations(d.annotations, point: 0)
            self.merge(d.matches)
        }).assumeIsolated().flatMap {
            self.responseDecision != nil ? self.applyDeferredResponseObservations(limits: limits, cache: cache, on: loop) : loop.makeSucceededVoidFuture()
        }.nonisolated()
    }
    func applyDeferredResponseBody(_ peek: BodyPeek, limits: RulesLimits, cache: PatternCache, on loop: EventLoop) -> EventLoopFuture<Void> {
        loop.preconditionInEventLoop()
        guard var response = responseDecision else { return loop.makeSucceededVoidFuture() }
        response.carry.body = peek
        responseDecision = response
        return applyDeferredResponseObservations(limits: limits, cache: cache, on: loop)
    }
    private func applyDeferredResponseObservations(limits: RulesLimits, cache: PatternCache, on loop: EventLoop) -> EventLoopFuture<Void> {
        loop.preconditionInEventLoop()
        guard let request = requestDecision, let reqCarry = request.carry, let response = responseDecision, response.replacement == nil else {
            return loop.makeSucceededVoidFuture()
        }
        let hasReq = reqCarry.requestBody != .notCollected, hasResp = response.carry.body != .notCollected
        guard hasReq || hasResp else { return loop.makeSucceededVoidFuture() }
        let ordered = snapshot.evaluationOrder, stopPos = [reqCarry.finalStop?.position, response.carry.finalStop?.position].compactMap { $0 }.min() ?? ordered.count
        let candidates = ordered.prefix(stopPos).filter { r in
            guard !Self.isConnectOnlyRule(r), r.conditions.judgmentPoint == .response, !evaluatedResponseRules.contains(r.id),
                  r.actions.allSatisfy({ $0.kind.isAnnotation || $0.kind.isConnectOnly }) else { return false }
            let rr = r.conditions.rows.contains { $0.field == .requestBody }, rs = r.conditions.rows.contains { $0.field == .responseBody }
            return (rr || rs) && (!rr || hasReq) && (!rs || hasResp)
        }
        guard !candidates.isEmpty else { return loop.makeSucceededVoidFuture() }
        evaluatedResponseRules.formUnion(candidates.map(\.id))
        let deferred = Self.deferredSnapshot(revision: snapshot.revision, rules: Array(candidates))
        var synthetic = request
        (synthetic.breakpoint, synthetic.bodyRewrites, synthetic.annotations, synthetic.delayMilliseconds) = (nil, [], [], 0)
        synthetic.matches = RuleMatchSummary(revision: snapshot.revision, ruleIDs: [], total: 0)
        synthetic.rulesModified = request.rulesModified || response.rulesModified
        synthetic.carry = RuleCarry(target: reqCarry.target, pending: [], finalStop: nil, remote: reqCarry.remote, requestHeaders: reqCarry.requestHeaders, requestBody: reqCarry.requestBody)
        let capturedRequest = synthetic, effectiveResponse = response.effectiveHead, responseBody = response.carry.body
        let upgrade = upgradeCandidate, isLocal = responseIsLocal, hits = self.hits, allowance = self.allowance
        var entering = facts()
        entering.rulesModified = entering.rulesModified || request.rulesModified || response.rulesModified
        let capturedFacts = entering
        return runDeferred(on: loop, work: {
            try RuleEvaluator.response(effectiveResponse, after: capturedRequest, snapshot: deferred, requestWasUpgradeCandidate: upgrade,
                                       isLocalResponse: isLocal, hits: hits, facts: capturedFacts, allowance: allowance, limits: limits, cache: cache, responseBody: responseBody)
        }, apply: { d in
            self.pendingAnnotations += self.filterDeferredAnnotations(d.annotations, point: 1)
            self.merge(d.matches)
        })
    }
    private func runDeferred<T: Sendable>(on loop: EventLoop, work: @escaping @Sendable () throws -> T, apply: @escaping (T) -> Void) -> EventLoopFuture<Void> {
        let taskID = UUID(), promise = loop.makePromise(of: T.self), done = loop.makePromise(of: Void.self)
        deferredTasks[taskID] = promise.completeWithTask {
            try Task.checkCancellation()
            return try work()
        }
        promise.futureResult.assumeIsolated().whenComplete { [weak self] result in
            if let self {
                self.deferredTasks.removeValue(forKey: taskID)
                if case .success(let value) = result { apply(value) }
            }
            done.succeed(())
        }
        return done.futureResult
    }
    private static func isConnectOnlyRule(_ rule: Rule) -> Bool { !rule.actions.isEmpty && rule.actions.allSatisfy { $0.kind.isConnectOnly } }
    private static func deferredSnapshot(revision: UInt64, rules: [Rule]) -> RuleSnapshot {
        RuleSnapshot(revision: revision, rules: rules.enumerated().map { idx, rule in
            var copy = rule
            (copy.groupID, copy.order) = (nil, idx)
            return copy
        })
    }
    private func recordAppliedMarks(_ annotations: [FlowAnnotation], point: Int) {
        for annotation in annotations {
            guard case .mark(let mark) = annotation, case .rule(let id, _) = mark.source, let pos = positionByID[id] else { continue }
            if highestAppliedMarkOrder.map({ (point, pos) > $0 }) ?? true { highestAppliedMarkOrder = (point, pos) }
        }
    }
    private func filterDeferredAnnotations(_ annotations: [FlowAnnotation], point: Int) -> [FlowAnnotation] {
        annotations.filter { annotation in
            switch annotation {
            case .mark(let mark):
                if case .rule(let id, _) = mark.source, let pos = positionByID[id] {
                    if let existing = highestAppliedMarkOrder, (point, pos) < existing { return false }
                    highestAppliedMarkOrder = (point, pos)
                }
                return true
            case .resetMark: return highestAppliedMarkOrder.map { point >= $0.point } ?? true
            case .comment, .hide: return true
            }
        }
    }
    func ruleName(of id: UUID) -> String { rulesByID[id]?.name ?? id.uuidString }
    func continuation(for decision: RequestRuleDecision) throws -> ExchangeRuleContinuation {
        switch decision.route {
        case .local(let local): return .local(local)
        case .localDirectory(let route): return .localDirectory(route)
        case .generated(let response): return .generated(response)
        case .close(let mode, let ruleID): return .close(mode, ruleName: ruleName(of: ruleID))
        case .original, .remote: break
        }
        if case .remote(let remote) = decision.route, case .preserve = remote.path, originalTarget.pathAndQuery == "*" {
            throw ExchangeRuleFailure.rejected(HTTPMutationError(code: .invalidPath, field: .path))
        }
        let target: HTTPMessageTarget
        do { target = try EffectiveRequestRoute.target(original: originalTarget, decision: decision) }
        catch let error as HTTPMutationError { throw ExchangeRuleFailure.rejected(error) }
        let preserve: Bool = if case .remote(let remote) = decision.route { remote.preserveCredentials } else { false }
        let headers = EffectiveRequestRoute.sanitizedHeaders(decision.effectiveHead.headers, from: originalTarget, to: target, preserveCredentials: preserve)
        return .network(head: .request(target, headers: headers), body: nil)
    }
    func networkFallback() throws -> ExchangeRuleContinuation {
        guard var decision = requestDecision else { preconditionFailure("fallback follows request rules") }
        decision.route = decision.carry?.remote.map(RuleRoute.remote) ?? .original
        return try continuation(for: decision)
    }
    var directoryRuleID: UUID? {
        guard let decision = requestDecision, case .localDirectory = decision.route else { return nil }
        return decision.matches.outcomes.first { $0.code == .applied && (action(of: $0).map { if case .returnDirectory = $0 { true } else { false } } ?? false) }?.ruleID
    }
    func recordBodyOutcomes(_ codes: [RuleOutcomeCode], direction: HTTPMessageDirection) {
        guard let matches = direction == .request ? requestDecision?.matches : responseMatches, let summary = provenance.ruleMatches else { return }
        let additions = matches.outcomes.filter {
            guard $0.code == .applied, case .breakpoint(let side, _)? = action(of: $0) else { return false }
            return side == direction
        }.flatMap { bp in codes.map { RuleOutcome(ruleID: bp.ruleID, code: $0, actionIndex: bp.actionIndex) } }
        provenance.ruleMatches = RuleMatchSummary(revision: summary.revision, ruleIDs: summary.ruleIDs, total: summary.total, omitted: summary.omitted, outcomes: summary.outcomes + additions)
    }
    func recordBodyRewriteOutcomes(_ outcomes: [RuleOutcome], direction: HTTPMessageDirection) {
        guard let summary = provenance.ruleMatches else { return }
        let steps = (direction == .request ? requestDecision?.bodyRewrites : responseDecision?.bodyRewrites) ?? []
        let expected = Set(steps.map { ActionKey(ruleID: $0.ruleID, actionIndex: $0.actionIndex) })
        var recorded = summary.outcomes
        for outcome in outcomes {
            let key = ActionKey(ruleID: outcome.ruleID, actionIndex: outcome.actionIndex)
            guard expected.contains(key), settledBodyActions.insert(key).inserted else { continue }
            if outcome.code == .applied { provenance.rulesModified = true }
            if let i = recorded.firstIndex(where: { $0.code == .applied && ActionKey(ruleID: $0.ruleID, actionIndex: $0.actionIndex) == key }) { recorded[i] = outcome }
        }
        provenance.ruleMatches = RuleMatchSummary(revision: summary.revision, ruleIDs: summary.ruleIDs, total: summary.total, omitted: summary.omitted, outcomes: recorded)
    }
    func completion(_ input: FlowCompletionInput) -> FlowCompletionOutput {
        var annotations = drainAnnotations(), entering = facts()
        if readsComment { entering.comment = Self.comment(factsSource.comment(), after: annotations) }
        let comp = CompletionFacts(state: input.state, durationMilliseconds: input.durationMilliseconds, responseWireBytes: input.responseWireBytes), limits = limitsProvider()
        let decision: CompletionRuleDecision = if let request = requestDecision {
            RuleEvaluator.completion(after: request, response: responseDecision, snapshot: snapshot, facts: entering, completion: comp, hits: hits, allowance: allowance, limits: limits, cache: patternCache)
        } else {
            RuleEvaluator.completion(afterRejectedRequest: originalRequest, snapshot: snapshot, facts: entering, completion: comp, hits: hits, allowance: allowance, limits: limits, cache: patternCache)
        }
        annotations += decision.annotations
        guard decision.matches.hasRecords else { return FlowCompletionOutput(annotations: annotations, provenance: nil) }
        merge(decision.matches)
        return FlowCompletionOutput(annotations: annotations, provenance: provenance)
    }
    private func merge(_ incoming: RuleMatchSummary) {
        guard incoming.hasRecords else { return }
        let existing = provenance.ruleMatches, listed = Set(existing?.ruleIDs ?? []), added = incoming.ruleIDs.filter { !listed.contains($0) }
        provenance.ruleMatches = RuleMatchSummary(
            revision: snapshot.revision, ruleIDs: (existing?.ruleIDs ?? []) + added,
            total: (existing?.total ?? 0) + incoming.total - (incoming.ruleIDs.count - added.count),
            omitted: (existing?.omitted ?? 0) + incoming.omitted, outcomes: (existing?.outcomes ?? []) + incoming.outcomes)
    }
    private func action(of outcome: RuleOutcome) -> ActionKind? {
        guard let rule = rulesByID[outcome.ruleID] else { return nil }
        let index = outcome.actionIndex ?? (rule.actions.count == 1 ? 0 : -1)
        return rule.actions.indices.contains(index) ? rule.actions[index].kind : nil
    }
    private static func comment(_ comment: String?, after annotations: [FlowAnnotation]) -> String? {
        annotations.reduce(comment) { cur, ann in if case .comment(let a) = ann { a.applying(to: cur) } else { cur } }
    }
}

extension HTTPHeaders {
    init(fields: [HeaderField]) { self.init(fields.map { ($0.name, $0.value) }) }
    var fields: [HeaderField] { map { HeaderField(name: $0.name, value: $0.value) } }
}
