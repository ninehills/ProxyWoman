import FlowStore
import Foundation

public struct RuleCarry: Sendable, Equatable {
    public struct PendingRule: Sendable, Equatable {
        public var position: Int
        public var ruleID: UUID
        public var actionIndices: [Int]
        public init(position: Int, ruleID: UUID, actionIndices: [Int]) { (self.position, self.ruleID, self.actionIndices) = (position, ruleID, actionIndices) }
    }
    public struct FinalStop: Sendable, Equatable {
        public var position: Int
        public var actionIndex: Int
        public init(position: Int, actionIndex: Int) { (self.position, self.actionIndex) = (position, actionIndex) }
    }
    public var target: HTTPMessageTarget
    public var pending: [PendingRule]
    public var finalStop: FinalStop?
    public var remote: MapRemoteAction?
    public var requestHeaders: [HeaderField]
    public var requestBody: BodyPeek

    public init(target: HTTPMessageTarget, pending: [PendingRule] = [], finalStop: FinalStop? = nil, remote: MapRemoteAction? = nil, requestHeaders: [HeaderField] = [], requestBody: BodyPeek = .notCollected) {
        (self.target, self.pending, self.finalStop, self.remote, self.requestHeaders, self.requestBody) = (target, pending, finalStop, remote, requestHeaders, requestBody)
    }
}

struct EditContext: Sendable {
    var allowance = RegexAllowance()
    var cache = PatternCache.shared
    var limits = RulesLimits()
}

extension Rule {
    var runsAtConnect: Bool { conditions.judgmentPoint == .connect && actions.contains { $0.kind.canRunAtConnect } }
    var isConnectOnlyRule: Bool { !actions.isEmpty && actions.allSatisfy { $0.kind.isConnectOnly } }
}

public enum RuleEvaluator {
    static let completionBodyRegexLimit = Duration.milliseconds(2)
    enum TargetEdit { case failed(RuleOutcomeCode?), unchanged, moved(MapRemoteAction) }

    public static func request(
        _ original: HTTPMessageHead, snapshot: RuleSnapshot, hits: RuleHitCounter? = nil,
        facts: ExchangeFacts = ExchangeFacts(), allowance: RegexAllowance = RegexAllowance(),
        limits: RulesLimits = RulesLimits(), cache: PatternCache = .shared, requestBody: BodyPeek = .notCollected,
        offline: Bool = false
    ) throws -> RequestRuleDecision {
        guard case .request(let origTarget, let origHeaders) = original else { throw HTTPMutationError(code: .messageKindMismatch, field: .message) }
        let upgrade = HTTPMutationValidator.isUpgradeCandidate(origHeaders), rules = snapshot.evaluationOrder
        let ctx = EditContext(allowance: allowance, cache: cache, limits: limits)
        var run = PointRun(direction: .request, originalHeaders: origHeaders, upgrade: upgrade, lastPosition: rules.count - 1, facts: facts, context: ctx, peek: requestBody, offline: offline)
        var target = origTarget, route = RuleRoute.original, remoteRoute: MapRemoteAction?, pending: [RuleCarry.PendingRule] = []
        do {
            for (pos, rule) in rules.enumerated() {
                guard run.finalStop == nil else { break }
                guard !rule.isConnectOnlyRule, rule.conditions.judgmentPoint < .response,
                    run.matched(rule, allowance: allowance, cache: cache, limits: limits, input: { ConditionInput(target: target, requestHeaders: $0.headers, facts: $0.currentFacts, requestBody: $0.peek) }),
                    occurs(rule, hits: hits, position: pos, log: &run.log)
                else { continue }
                let waiting = try run.perform(rule, at: pos, indices: Array(rule.actions.indices)) { kind, _ in
                    if case .closeConnection(let mode) = kind {
                        route = .close(mode, ruleID: rule.id)
                        return .applied
                    }
                    switch kind {
                    case .returnFile, .returnDirectory, .mapRemote, .modifyURL, .modifyQuery, .returnHandwritten, .returnPreset:
                        if upgrade { return .unsupportedUpgradeAction }
                    default: return nil
                    }
                    switch kind {
                    case .returnFile(let file): route = .local(file)
                    case .returnDirectory(let dir, let prefix):
                        let sub = (prefix.hasPrefix("/") && prefix.hasSuffix("/")) ? DirectorySubpath.resolve(pathAndQuery: target.pathAndQuery, prefix: prefix) : .unsafe
                        route = .localDirectory(DirectoryRoute(action: dir, subpath: sub, method: target.method))
                    case .mapRemote(let remote):
                        let composed = remoteRoute.map { $0.followed(by: remote) } ?? remote
                        (remoteRoute, route, target) = (composed, .remote(composed), remote.target(applyingTo: target))
                    case .modifyURL, .modifyQuery:
                        switch try editedTarget(kind, from: target, ctx) {
                        case .failed(let code): return code
                        case .unchanged: break
                        case .moved(let remote):
                            let composed = remoteRoute.map { $0.followed(by: remote) } ?? remote
                            (remoteRoute, route, target) = (composed, .remote(composed), remote.target(applyingTo: target))
                        }
                    case .returnHandwritten(let hw): route = .generated(try generated(hw, limits: limits))
                    case .returnPreset(let p): route = .generated(try generated(p))
                    default: return nil
                    }
                    return .applied
                }
                if !waiting.isEmpty { pending.append(RuleCarry.PendingRule(position: pos, ruleID: rule.id, actionIndices: waiting)) }
            }
            let localRoute = if case .original = route { false } else if case .remote = route { false } else { true }
            let bodyRewrites = try run.settle(response: nil, localRoute: localRoute, limits: limits)
            return RequestRuleDecision(
                effectiveHead: .request(origTarget, headers: run.headers), route: route, breakpoint: run.breakpoint,
                matches: run.summary(revision: snapshot.revision), bodyRewrites: bodyRewrites, rulesModified: run.modified,
                carry: RuleCarry(target: target, pending: pending, finalStop: run.finalStop, remote: remoteRoute, requestHeaders: run.headers, requestBody: run.settledPeek(limits: limits, cache: cache)),
                annotations: run.annotations, delayMilliseconds: run.delayMilliseconds)
        } catch let mutation as HTTPMutationError { throw run.failure(mutation, revision: snapshot.revision) }
    }

    public static func response(
        _ original: HTTPMessageHead, after request: RequestRuleDecision, snapshot: RuleSnapshot,
        requestWasUpgradeCandidate: Bool = false, isLocalResponse: Bool = false, hits: RuleHitCounter? = nil,
        facts: ExchangeFacts = ExchangeFacts(), allowance: RegexAllowance = RegexAllowance(),
        limits: RulesLimits = RulesLimits(), cache: PatternCache = .shared, responseBody: BodyPeek = .notCollected,
        offline: Bool = false
    ) throws -> ResponseRuleDecision {
        try response(
            original, after: request, snapshot: snapshot, requestWasUpgradeCandidate: requestWasUpgradeCandidate,
            isLocalResponse: isLocalResponse, hits: hits, facts: facts, allowance: allowance, limits: limits,
            cache: cache, responseBody: responseBody, offline: offline) { assertionFailure($0) }
    }

    static func response(
        _ original: HTTPMessageHead, after request: RequestRuleDecision, snapshot: RuleSnapshot,
        requestWasUpgradeCandidate: Bool = false, isLocalResponse: Bool = false, hits: RuleHitCounter? = nil,
        facts: ExchangeFacts = ExchangeFacts(), allowance: RegexAllowance = RegexAllowance(),
        limits: RulesLimits = RulesLimits(), cache: PatternCache = .shared, responseBody: BodyPeek = .notCollected,
        offline: Bool = false, onMismatch: (String) -> Void
    ) throws -> ResponseRuleDecision {
        guard case .response(let origStatus, let reason, let origHeaders) = original else { throw HTTPMutationError(code: .messageKindMismatch, field: .message) }
        let rules = snapshot.evaluationOrder
        guard let carry = carry(of: request, revision: snapshot.revision, rules: rules) else {
            onMismatch("the response point needs the request decision RuleEvaluator.request made on this snapshot")
            return ResponseRuleDecision(effectiveHead: original, breakpoint: nil, matches: RuleMatchSummary(revision: snapshot.revision, ruleIDs: [], total: 0))
        }
        let upgrade = requestWasUpgradeCandidate || origStatus == 101 || HTTPMutationValidator.isUpgradeCandidate(origHeaders)
        let stop = carry.finalStop, reachable = min(stop?.position ?? rules.count - 1, rules.count - 1)
        var entering = facts
        entering.rulesModified = facts.rulesModified || request.rulesModified
        var run = PointRun(
            direction: .response, originalHeaders: origHeaders, upgrade: upgrade, lastPosition: reachable,
            facts: entering, context: EditContext(allowance: allowance, cache: cache, limits: limits),
            peek: responseBody, offline: offline, recordsRequestActions: true)
        let pending = Dictionary(carry.pending.map { ($0.position, $0) }, uniquingKeysWith: { first, _ in first })
        var status = origStatus, statusRewrite: Int?, statusReason: String?, replacement: ResponseReplacement?
        do {
            for (pos, rule) in rules.enumerated() {
                guard run.finalStop == nil, pos <= reachable else { break }
                let indices: [Int]
                if let entry = pending[pos] {
                    indices = entry.actionIndices.filter { idx in stop.map { $0.position != pos || idx < $0.actionIndex } ?? true }
                } else if !rule.isConnectOnlyRule, rule.conditions.judgmentPoint == .response, pos != stop?.position,
                    run.matched(rule, allowance: allowance, cache: cache, limits: limits, input: {
                        ConditionInput(target: carry.target, requestHeaders: carry.requestHeaders, response: (status, $0.headers), facts: $0.currentFacts, requestBody: carry.requestBody, responseBody: $0.peek)
                    }), occurs(rule, hits: hits, position: pos, log: &run.log)
                { indices = Array(rule.actions.indices) } else { continue }
                _ = try run.perform(rule, at: pos, indices: indices) { kind, label in
                    if case .closeConnection(let mode) = kind {
                        replacement = ResponseReplacement(.close(mode), ruleID: rule.id, actionIndex: label)
                        return .applied
                    }
                    if case .rewriteStatus(let rw) = kind {
                        if upgrade { return .unsupportedUpgradeAction }
                        if isLocalResponse && !rw.includeLocalResponses { return .statusSkippedLocal }
                        (status, statusRewrite, statusReason) = (rw.status, rw.status, rw.reason)
                        return .applied
                    }
                    let rep: ResponseReplacement.Kind
                    switch kind {
                    case .returnFile, .returnHandwritten, .returnPreset:
                        if upgrade { return .unsupportedUpgradeAction }
                        if isLocalResponse { return .responseAlreadyLocal }
                    default: return nil
                    }
                    switch kind {
                    case .returnFile(let f): rep = .file(f)
                    case .returnHandwritten(let hw): rep = .generated(try generated(hw, limits: limits))
                    case .returnPreset(let p): rep = .generated(try generated(p))
                    default: return nil
                    }
                    replacement = ResponseReplacement(rep, ruleID: rule.id, actionIndex: label)
                    return .applied
                }
            }
            if replacement != nil { run.breakpoint = nil }
            let bodyRewrites = try run.settle(response: (status, carry.target.method), localRoute: replacement != nil, limits: limits)
            return ResponseRuleDecision(
                effectiveHead: .response(status: status, reason: statusRewrite == nil ? reason : statusReason, headers: run.headers),
                breakpoint: run.breakpoint, matches: run.summary(revision: snapshot.revision), bodyRewrites: bodyRewrites,
                statusRewrite: statusRewrite, statusReason: statusReason, rulesModified: run.modified,
                annotations: run.annotations, recordedRequestActions: run.recordedRequestActions,
                replacement: replacement, delayMilliseconds: run.delayMilliseconds,
                carry: responseCarry(finalStop: run.finalStop ?? stop, status: status, headers: run.headers, body: run.settledPeek(limits: limits, cache: cache), replacement: replacement, limits: limits))
        } catch let mutation as HTTPMutationError { throw run.failure(mutation, revision: snapshot.revision) }
    }

    static func responseCarry(finalStop: RuleCarry.FinalStop?, status: Int, headers: [HeaderField], body: BodyPeek, replacement: ResponseReplacement?, limits: RulesLimits) -> ResponseCarry {
        switch replacement?.kind {
        case .generated(let g): ResponseCarry(finalStop: finalStop, status: g.status, headers: g.clientHeaders, body: BodyPeek.decode(g.body, headers: g.headers, limits: limits))
        case .file(let f): ResponseCarry(finalStop: finalStop, status: f.status, headers: f.headers, body: .notCollected)
        case .close, nil: ResponseCarry(finalStop: finalStop, status: status, headers: headers, body: body)
        }
    }

    public static func completion(
        after request: RequestRuleDecision, response: ResponseRuleDecision?, snapshot: RuleSnapshot,
        facts: ExchangeFacts, completion: CompletionFacts, hits: RuleHitCounter? = nil,
        allowance: RegexAllowance = RegexAllowance(), limits: RulesLimits = RulesLimits(), cache: PatternCache = .shared
    ) -> CompletionRuleDecision {
        Self.completion(after: request, response: response, snapshot: snapshot, facts: facts, completion: completion, hits: hits, allowance: allowance, limits: limits, cache: cache) { assertionFailure($0) }
    }

    public static func completion(
        afterRejectedRequest original: HTTPMessageHead, snapshot: RuleSnapshot,
        facts: ExchangeFacts, completion: CompletionFacts, hits: RuleHitCounter? = nil,
        allowance: RegexAllowance = RegexAllowance(), limits: RulesLimits = RulesLimits(), cache: PatternCache = .shared
    ) -> CompletionRuleDecision {
        guard case .request(let target, let headers) = original else {
            assertionFailure("a request head")
            return CompletionRuleDecision(matches: RuleMatchSummary(revision: snapshot.revision, ruleIDs: [], total: 0))
        }
        let req = RequestRuleDecision(effectiveHead: original, route: .original, breakpoint: nil, matches: RuleMatchSummary(revision: snapshot.revision, ruleIDs: [], total: 0), carry: RuleCarry(target: target, requestHeaders: headers))
        return Self.completion(after: req, response: nil, snapshot: snapshot, facts: facts, completion: completion, hits: hits, allowance: allowance, limits: limits, cache: cache)
    }

    static func completion(
        after request: RequestRuleDecision, response: ResponseRuleDecision?, snapshot: RuleSnapshot,
        facts: ExchangeFacts, completion: CompletionFacts, hits: RuleHitCounter? = nil,
        allowance: RegexAllowance = RegexAllowance(), limits: RulesLimits = RulesLimits(),
        cache: PatternCache = .shared, onMismatch: (String) -> Void
    ) -> CompletionRuleDecision {
        let rules = snapshot.evaluationOrder
        guard let carry = carry(of: request, revision: snapshot.revision, rules: rules), response.map({ $0.matches.revision == snapshot.revision }) ?? true else {
            onMismatch("the completion point needs the decisions RuleEvaluator made on this snapshot")
            return CompletionRuleDecision(matches: RuleMatchSummary(revision: snapshot.revision, ruleIDs: [], total: 0))
        }
        let end = min([carry.finalStop?.position, response?.carry.finalStop?.position].compactMap { $0 }.min() ?? rules.count, rules.count)
        var entering = facts
        entering.rulesModified = facts.rulesModified || request.rulesModified || (response?.rulesModified ?? false)
        var run = PointRun(direction: .response, originalHeaders: [], upgrade: false, lastPosition: end - 1, facts: entering)
        let respHead = response.map { (status: $0.carry.status, headers: $0.carry.headers) }
        for (pos, rule) in rules.enumerated() {
            guard run.finalStop == nil, pos < end else { break }
            guard !rule.isConnectOnlyRule, rule.conditions.judgmentPoint == .completion,
                run.matched(rule, allowance: allowance, cache: cache, limits: limits, input: {
                    ConditionInput(target: carry.target, requestHeaders: carry.requestHeaders, response: respHead, facts: $0.currentFacts, completion: completion, requestBody: carry.requestBody, responseBody: response?.carry.body ?? .notCollected, bodyRegexLimit: completionBodyRegexLimit)
                }), occurs(rule, hits: hits, position: pos, log: &run.log)
            else { continue }
            _ = try? run.perform(rule, at: pos, indices: rule.actions.indices.filter { rule.actions[$0].kind.isAnnotation }) { _, _ in nil }
        }
        return CompletionRuleDecision(matches: run.summary(revision: snapshot.revision), annotations: run.annotations)
    }

    public static func connect(
        target: HTTPMessageTarget, snapshot: RuleSnapshot, tool: ConnectToolDecision, hits: RuleHitCounter? = nil,
        facts: ExchangeFacts = ExchangeFacts(), allowance: RegexAllowance = RegexAllowance(),
        limits: RulesLimits = RulesLimits(), cache: PatternCache = .shared
    ) -> ConnectRuleDecision {
        let rules = snapshot.evaluationOrder, lastPos = rules.lastIndex(where: \.runsAtConnect) ?? -1
        var run = PointRun(direction: .request, originalHeaders: [], upgrade: false, lastPosition: lastPos, facts: facts, allowConnectOnly: true)
        var disposition = ConnectRuleDecision.Disposition.proceed
        for (pos, rule) in rules.enumerated() {
            guard run.finalStop == nil else { break }
            guard rule.runsAtConnect, run.matched(rule, allowance: allowance, cache: cache, limits: limits, input: { ConditionInput(target: target, facts: $0.currentFacts) }) else { continue }
            let indices = rule.actions.indices.filter { rule.actions[$0].kind.canRunAtConnect }
            let skippedByTool = tool == .tunnel && indices.allSatisfy { rule.actions[$0].kind.isConnectOnly }
            guard skippedByTool || occurs(rule, hits: hits, position: pos, isConnect: true, log: &run.log) else { continue }
            _ = try? run.perform(rule, at: pos, indices: indices) { kind, _ in
                switch kind {
                case .closeConnection(let mode): disposition = .close(mode, ruleID: rule.id)
                case .noDecrypt: if tool == .tunnel { return .skippedByTool } else { disposition = .noDecrypt }
                case .returnConnectTunnel: if tool == .tunnel { return .skippedByTool }
                default: return nil
                }
                return .applied
            }
        }
        return ConnectRuleDecision(disposition: disposition, matches: run.summary(revision: snapshot.revision), annotations: run.annotations, finalStop: run.finalStop)
    }

    static func carry(of request: RequestRuleDecision, revision: UInt64, rules: [Rule]) -> RuleCarry? {
        guard let carry = request.carry, request.matches.revision == revision else { return nil }
        return carry.pending.allSatisfy { e in
            rules.indices.contains(e.position) && rules[e.position].id == e.ruleID && e.actionIndices.allSatisfy(rules[e.position].actions.indices.contains)
        } ? carry : nil
    }

    static func editedTarget(_ kind: ActionKind, from target: HTTPMessageTarget, _ ctx: EditContext) throws -> TargetEdit {
        let edited: HTTPMessageTarget, preserveCredentials: Bool
        switch kind {
        case .modifyURL(let action):
            preserveCredentials = action.preserveCredentials
            switch URLEditing.apply(action, to: target, allowance: ctx.allowance, cache: ctx.cache, limits: ctx.limits) {
            case .success(let moved): edited = moved
            case .failure(.invalidResult): throw HTTPMutationError(code: .invalidPath, field: .path)
            case .failure(.patternTimedOut): return .failed(.patternTimedOut)
            case .failure(.patternDisabled): return .failed(.patternDisabled)
            case .failure(.inputTooLarge): return .failed(nil)
            }
        case .modifyQuery(let action):
            preserveCredentials = false
            let res = QueryEditing.apply(action.operations, to: target.pathAndQuery, allowance: ctx.allowance, cache: ctx.cache)
            if let p = res.patternProblem { return .failed(p) }
            var changed = target
            changed.pathAndQuery = res.pathAndQuery
            edited = changed
        default: return .unchanged
        }
        let remote = MapRemoteAction(targetScheme: edited.scheme, targetHost: edited.host, targetPort: edited.port, path: .replace(edited.pathAndQuery), preserveCredentials: preserveCredentials)
        return remote.target(applyingTo: target) == target ? .unchanged : .moved(remote)
    }

    static func generated(_ hw: HandwrittenResponse, limits: RulesLimits) throws -> GeneratedResponse {
        switch hw.parse(limits: limits) {
        case .success(let parsed): return parsed.response
        case .failure(.empty), .failure(.invalidStatusLine), .failure(.unsupportedVersion), .failure(.invalidStatus): throw HTTPMutationError(code: .invalidStatus, field: .status)
        case .failure(.invalidHeader): throw HTTPMutationError(code: .invalidHeaderName, field: .headers)
        case .failure(.forbiddenHeader(let n)): throw HTTPMutationError(code: .protectedHeader, field: .header(name: n))
        case .failure(.tooLarge), .failure(.bodyNotAllowed): throw HTTPMutationError(code: .invalidFraming, field: .body)
        }
    }

    static func generated(_ preset: PresetResponse) throws -> GeneratedResponse {
        switch preset.build() {
        case .success(let r): return r
        case .failure(.locationRequired), .failure(.invalidLocation): throw HTTPMutationError(code: .invalidHeaderValue, field: .headerValue(name: "Location"))
        case .failure(.invalidField): throw HTTPMutationError(code: .invalidHeaderValue, field: .headers)
        }
    }

    static func judge(_ rule: Rule, allowance: RegexAllowance, cache: PatternCache, limits: RulesLimits = RulesLimits(), input: () -> ConditionInput) -> (matched: Bool, problems: [RuleOutcome]) {
        guard !rule.conditions.rows.isEmpty else { return (true, []) }
        let v = rule.conditions.evaluate(input(), allowance: allowance, cache: cache, limits: limits)
        if v.result == .matched { return (true, []) }
        let p: [RuleOutcome] = v.result == .patternTimedOut ? [RuleOutcome(ruleID: rule.id, code: .patternTimedOut)]
            : v.result == .patternDisabled ? [RuleOutcome(ruleID: rule.id, code: .patternDisabled)] : []
        return (false, p + v.notes.map { RuleOutcome(ruleID: rule.id, code: $0) })
    }

    private static func occurs(_ rule: Rule, hits: RuleHitCounter?, position: Int, isConnect: Bool = false, log: inout OutcomeLog) -> Bool {
        guard let hits else { return true }
        let count = isConnect ? hits.recordConnectHit(rule.id) : hits.recordHit(rule.id)
        guard case .times(let range) = rule.conditions.occurrence, !range.contains(count) else { return true }
        log.record(RuleOutcome(ruleID: rule.id, code: .occurrenceSkipped), at: position)
        return false
    }

    struct OutcomeLog {
        var outcomes: [RuleOutcome] = []
        private(set) var ruleIDs: [UUID] = []
        private var listed: Int?
        mutating func record(_ outcome: RuleOutcome, at position: Int) {
            if listed != position { (ruleIDs, listed) = (ruleIDs + [outcome.ruleID], position) }
            outcomes.append(outcome)
        }
        func summary(revision: UInt64, problems: [RuleOutcome]) -> RuleMatchSummary {
            RuleMatchSummary(revision: revision, ruleIDs: ruleIDs, total: ruleIDs.count, outcomes: outcomes + problems)
        }
    }

    struct PointRun {
        let direction: HTTPMessageDirection
        let originalHeaders: [HeaderField]
        let upgrade: Bool
        let lastPosition: Int
        let enteringFacts: ExchangeFacts
        var context: EditContext
        var headers: [HeaderField]
        var breakpoint: BreakpointPauseMode?
        var offline: Bool
        var recordsRequestActions: Bool
        var allowConnectOnly: Bool
        var log = OutcomeLog()
        var patternProblems: [RuleOutcome] = []
        var bodyCandidates: [(step: BodyRewriteStep, outcomeIndex: Int)] = []
        var peek: BodyPeek
        private var peekRewrites = 0
        var edits: Set<RuleOutcome> = []
        var failingEdit: (outcome: RuleOutcome, position: Int)?
        var finalStop: RuleCarry.FinalStop?
        var modified = false
        var annotations: [FlowAnnotation] = []
        var currentComment: String?
        var delayMilliseconds = 0
        var delayWasCapped = false
        var recordedRequestActions: [RecordedRequestAction] = []

        init(direction: HTTPMessageDirection, originalHeaders: [HeaderField], upgrade: Bool, lastPosition: Int, facts: ExchangeFacts, context: EditContext = EditContext(), peek: BodyPeek = .notCollected, offline: Bool = false, recordsRequestActions: Bool = false, allowConnectOnly: Bool = false) {
            (self.direction, self.originalHeaders, self.upgrade, self.lastPosition, self.enteringFacts, self.context) = (direction, originalHeaders, upgrade, lastPosition, facts, context)
            (self.headers, self.currentComment, self.peek, self.offline, self.recordsRequestActions, self.allowConnectOnly) = (originalHeaders, facts.comment, peek, offline, recordsRequestActions, allowConnectOnly)
        }

        var currentFacts: ExchangeFacts {
            var f = enteringFacts
            (f.rulesModified, f.comment) = (f.rulesModified || modified, currentComment)
            return f
        }

        mutating func settledPeek(limits: RulesLimits, cache: PatternCache) -> BodyPeek {
            if peekRewrites < bodyCandidates.count {
                peek = peek.applying(bodyCandidates[peekRewrites...].map(\.step), contentType: headers.values(for: "content-type").first, limits: limits, cache: cache)
                peekRewrites = bodyCandidates.count
            }
            return peek
        }

        mutating func matched(_ rule: Rule, allowance: RegexAllowance, cache: PatternCache, limits: RulesLimits, input: (PointRun) -> ConditionInput) -> Bool {
            _ = settledPeek(limits: limits, cache: cache)
            let v = RuleEvaluator.judge(rule, allowance: allowance, cache: cache, limits: limits) { input(self) }
            patternProblems += v.problems
            return v.matched
        }

        mutating func perform(_ rule: Rule, at pos: Int, indices: [Int], pointAction: (ActionKind, Int?) throws -> RuleOutcomeCode?) throws -> [Int] {
            let labelled = rule.actions.count > 1
            var waiting: [Int] = []
            for (offset, index) in indices.enumerated() {
                let action = rule.actions[index], label = labelled ? index : nil
                if !allowConnectOnly && action.kind.isConnectOnly { continue }
                if finalStop != nil {
                    log.record(RuleOutcome(ruleID: rule.id, code: .skippedAfterFinal, actionIndex: index), at: pos)
                    continue
                }
                guard action.kind.direction == direction || action.kind.direction == nil else {
                    if direction == .request { waiting.append(index) }
                    if recordsRequestActions, action.kind.direction == .request {
                        let applies = RecordedRequestEditing.appliesToRecord(action.kind)
                        if applies { recordedRequestActions.append(RecordedRequestAction(ruleID: rule.id, actionIndex: index, kind: action.kind)) }
                        log.record(RuleOutcome(ruleID: rule.id, code: applies ? .requestActionVisibleOnly : .requestActionSkippedAtResponse, actionIndex: label), at: pos)
                    }
                    continue
                }
                var code = RuleOutcomeCode.applied, canEnd = true
                switch action.kind {
                case .editHeaders(_, let ops):
                    failingEdit = (RuleOutcome(ruleID: rule.id, code: .rejected, actionIndex: label), pos)
                    try HTTPMutationValidator.validateEdits(ops, originalHeaders: originalHeaders, upgradeCandidate: upgrade)
                    failingEdit = nil
                    let res = headers.applying(ops, allowance: context.allowance, cache: context.cache)
                    headers = res.headers
                    if let p = res.patternProblem { patternProblems.append(RuleOutcome(ruleID: rule.id, code: p, actionIndex: label)) }
                    if res.changed || ops.contains(where: \.isLegacyMethod) { modified = true }
                    code = res.matchedNothing && res.patternProblem == nil ? .editNoMatch : .applied
                    edits.insert(RuleOutcome(ruleID: rule.id, code: code, actionIndex: label))
                case .breakpoint(_, let mode):
                    if upgrade { code = .unsupportedUpgradeAction }
                    else if !offline { breakpoint = (breakpoint == .fullBody || mode == .fullBody) ? .fullBody : .headers }
                case .rewriteBody(_, let body):
                    bodyCandidates.append((BodyRewriteStep(ruleID: rule.id, actionIndex: label, action: body), log.outcomes.count))
                    canEnd = !upgrade
                case .mark(let mark):
                    if let fm = mark.flowMark(ruleID: rule.id, ruleName: rule.name) { annotations.append(.mark(fm)) }
                    else if let reset = mark.colorReset { annotations.append(.resetMark(background: reset.background, foreground: reset.foreground)) }
                    else if !MarkAction.isNoColorChoice(mark.background) { continue }
                case .comment(let comment):
                    if MagicStringAction.isInert(comment) { break }
                    annotations.append(.comment(comment))
                    currentComment = comment.applying(to: currentComment)
                case .hide: annotations.append(.hide)
                case .editCookies(_, let ops):
                    let res = direction == .request
                        ? CookieEditing.applyToRequest(ops, headers: headers, allowance: context.allowance, cache: context.cache)
                        : CookieEditing.applyToResponse(ops, headers: headers, allowance: context.allowance, cache: context.cache)
                    headers = res.headers
                    if let p = res.patternProblem { patternProblems.append(RuleOutcome(ruleID: rule.id, code: p, actionIndex: label)) }
                    edits.insert(RuleOutcome(ruleID: rule.id, code: .applied, actionIndex: label))
                    modified = true
                case .delay(let ms):
                    let cap = context.limits.delayMillisecondsMax, (sum, ovf) = delayMilliseconds.addingReportingOverflow(max(ms, 0))
                    if ovf || sum > cap {
                        delayMilliseconds = cap
                        if !delayWasCapped {
                            delayWasCapped = true
                            patternProblems.append(RuleOutcome(ruleID: rule.id, code: .delayCapped, actionIndex: label))
                        }
                    } else { delayMilliseconds = sum }
                default:
                    switch action.kind {
                    case .modifyURL, .modifyQuery, .returnHandwritten, .returnPreset:
                        failingEdit = (RuleOutcome(ruleID: rule.id, code: .rejected, actionIndex: label), pos)
                    default: break
                    }
                    let pointResult = try pointAction(action.kind, label)
                    failingEdit = nil
                    guard let pointCode = pointResult else { continue }
                    code = pointCode
                    if code == .applied, case .closeConnection = action.kind {} else if code == .applied { modified = true }
                }
                log.record(RuleOutcome(ruleID: rule.id, code: code, actionIndex: label), at: pos)
                if action.isFinalEffective, code == .applied, canEnd {
                    finalStop = RuleCarry.FinalStop(position: pos, actionIndex: index)
                    if offset < indices.count - 1 || pos < lastPosition { log.record(RuleOutcome(ruleID: rule.id, code: .finalStop, actionIndex: index), at: pos) }
                }
            }
            return waiting
        }

        mutating func settle(response: (status: Int, method: String)?, localRoute: Bool, limits: RulesLimits) throws -> [BodyRewriteStep] {
            var steps: [BodyRewriteStep] = []
            if !bodyCandidates.isEmpty {
                let lengths = headers.values(for: "content-length").map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }
                let msgSkip: RuleOutcomeCode? = upgrade ? .unsupportedUpgradeAction
                    : breakpoint != nil ? .bodySkippedBreakpoint
                    : localRoute ? .bodySkippedLocalRoute
                    : (response.map { $0.method.uppercased() == "HEAD" || (100...199).contains($0.status) || $0.status == 204 || $0.status == 304 || lengths.first.flatMap(Int.init) == 0 } == true ? .bodySkippedNoBody : nil)
                let ct = headers.values(for: "content-type").first, tooLarge = lengths.contains { Int($0).map { $0 > limits.rewriteBodyBytes } ?? true }
                for c in bodyCandidates {
                    if let skip = msgSkip ?? (!BodyTextCodec.isTextLike(contentType: ct, allowStreaming: c.step.action.allowsStreaming) ? .bodySkippedNotText : (tooLarge ? .bodySkippedTooLarge : nil)) {
                        log.outcomes[c.outcomeIndex] = RuleOutcome(ruleID: c.step.ruleID, code: skip, actionIndex: c.step.actionIndex)
                    } else { steps.append(c.step) }
                }
            }
            if headers != originalHeaders { try HTTPMutationValidator.validateBlock(headers, trailers: false, limits: limits) }
            return steps
        }

        func summary(revision: UInt64) -> RuleMatchSummary { log.summary(revision: revision, problems: patternProblems) }

        func failure(_ mutation: HTTPMutationError, revision: UInt64) -> RuleEvaluationError {
            var l = log
            if let f = failingEdit { l.record(f.outcome, at: f.position) }
            else { l.outcomes = l.outcomes.map { edits.contains($0) ? RuleOutcome(ruleID: $0.ruleID, code: .rejected, actionIndex: $0.actionIndex) : $0 } }
            return RuleEvaluationError(mutation: mutation, matches: l.summary(revision: revision, problems: patternProblems), annotations: annotations)
        }
    }
}

extension MapRemoteAction {
    fileprivate func followed(by later: MapRemoteAction) -> MapRemoteAction {
        let combinedPath: RemotePathPolicy = if case .replace = later.path { later.path } else { path }
        return MapRemoteAction(targetScheme: later.targetScheme, targetHost: later.targetHost, targetPort: later.targetPort, path: combinedPath, preserveCredentials: preserveCredentials && (later.preserveCredentials || hasSameOrigin(as: later)))
    }
}
