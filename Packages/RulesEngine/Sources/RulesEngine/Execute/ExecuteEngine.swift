import FlowStore
import Foundation

public struct FlowOriginals: Sendable {
    public struct Body: Sendable {
        public var slice: HTTPBodySlice?
        public var legacy: BodyRef?
        public var state: HTTPBodyState
        public var legacyTruncated: Bool

        public init(slice: HTTPBodySlice? = nil, legacy: BodyRef? = nil, state: HTTPBodyState = .complete, legacyTruncated: Bool = false) {
            (self.slice, self.legacy, self.state, self.legacyTruncated) = (slice, legacy, state, legacyTruncated)
        }

        public var size: Int { slice?.count ?? legacy?.size ?? 0 }

        public func load(maxBytes: Int) throws -> Data {
            if let slice { return try slice.load(maxBytes: maxBytes).data }
            return try legacy?.load(maxBytes: maxBytes).data ?? Data()
        }

        private enum Inspect { case ready(ref: BodyRef, count: Int), early(BodyPeek) }

        private func inspect(allowDisk: Bool, limits: RulesLimits) -> Inspect {
            let ref: BodyRef, count: Int
            if let slice {
                if state == .truncated { return .early(.skipped(.bodyTooLarge)) }
                if state != .complete { return .early(.skipped(.bodySkippedStreaming)) }
                (ref, count) = (slice.ref, slice.count)
            } else if let legacy {
                if legacyTruncated { return .early(.skipped(.bodyTooLarge)) }
                (ref, count) = (legacy, legacy.size)
            } else { return .early(state == .complete ? .empty : .skipped(.bodySkippedStreaming)) }
            guard count > 0 else { return .early(.empty) }
            if !allowDisk {
                if case .file = ref { return .early(.skipped(.bodySkippedOnDisk)) }
                if case .managed(let h) = ref, h.isOnDisk { return .early(.skipped(.bodySkippedOnDisk)) }
            }
            return count <= limits.conditionBodyBytes ? .ready(ref: ref, count: count) : .early(.skipped(.bodyTooLarge))
        }

        public func peek(headers: [HeaderField], allowDisk: Bool, limits: RulesLimits) -> BodyPeek {
            switch inspect(allowDisk: allowDisk, limits: limits) {
            case .early(let early): return early
            case .ready:
                guard let data = try? load(maxBytes: limits.conditionBodyBytes) else { return .skipped(.bodySkippedUnavailable) }
                return BodyPeek.decode(data, headers: headers, limits: limits)
            }
        }

        public func evaluate(
            headers: [HeaderField], plan: BodyMatchPlan, allowDisk: Bool, limits: RulesLimits,
            cache: PatternCache = .shared, materializeWithinRewriteCap: Bool = false, allowEarlyExit: Bool = true,
            isCancelled: @Sendable () -> Bool = { false }
        ) -> BodyPeek {
            switch inspect(allowDisk: allowDisk, limits: limits) {
            case .early(let early): return early
            case .ready(let ref, let infoCount):
                let lease: HTTPBodyReadLease, offset: Int, count: Int
                do {
                    if let slice { (lease, offset, count) = try slice.openReadLease() }
                    else {
                        lease = try ref.openReadLease()
                        (offset, count) = (0, min(max(0, infoCount), lease.size))
                    }
                } catch { return .skipped(.bodySkippedUnavailable) }
                defer { lease.cancel() }
                return StreamingBodyEvaluator.evaluate(
                    lease: lease, offset: offset, count: count, headers: headers, plan: plan, limits: limits,
                    cache: cache, materializeWithinRewriteCap: materializeWithinRewriteCap, allowEarlyExit: allowEarlyExit, isCancelled: isCancelled)
            }
        }
    }

    public struct Message: Sendable {
        public var head: HTTPMessageHead
        public var body: Body
        public init(head: HTTPMessageHead, body: Body) { (self.head, self.body) = (head, body) }
        public var headers: [HeaderField] { head.headers }
        public var target: HTTPMessageTarget? { if case .request(let t, _) = head { t } else { nil } }
        public var status: Int? { if case .response(let s, _, _) = head { s } else { nil } }
    }

    public var request: Message
    public var response: Message?
    public var facts: ExchangeFacts
    public var completion: CompletionFacts
    public var isFinished = true
    public var isTunnel: Bool
    public var hadOriginResponse: Bool

    public static func of(_ flow: Flow, timeZone: TimeZone = .current) -> FlowOriginals? { flow.state == .inProgress ? nil : build(flow, timeZone: timeZone) }
    public static func inFlight(_ flow: Flow, timeZone: TimeZone = .current) -> FlowOriginals { build(flow, timeZone: timeZone) }

    private static func build(_ flow: Flow, timeZone: TimeZone) -> FlowOriginals {
        let state: CompletionFacts.SessionState = switch flow.state {
        case .failed: .failed
        case .tunnel: .tunnel
        default: .completed
        }
        let isLegacy = flow.messages.isEmpty
        let reqSnap = flow.provenance.isCompose ? flow.messages[.composeSubmitted] : flow.messages[.downstreamRequest]
        let respSnap = flow.provenance.isCompose ? flow.messages[.composeDelivered] : (flow.messages[.upstreamResponse] ?? flow.messages[.generatedResponse])
        let target = reqSnap?.target ?? HTTPMessageTarget(scheme: flow.scheme, host: flow.host, port: flow.port, method: flow.method, pathAndQuery: flow.path)
        let unknownReqBody = reqSnap == nil && flow.state == .inProgress && flow.requestBody == nil
        let request = Message(
            head: .request(target, headers: reqSnap?.headers ?? flow.requestHeaders),
            body: Body(slice: reqSnap?.body, legacy: reqSnap == nil ? flow.requestBody : nil, state: reqSnap?.bodyState ?? (unknownReqBody ? .pending : .complete), legacyTruncated: flow.requestBodyTruncated))
        var response: Message?
        if flow.state != .tunnel {
            if let s = respSnap, s.status != nil {
                response = Message(head: s.head, body: Body(slice: s.body, legacy: nil, state: s.bodyState, legacyTruncated: flow.responseBodyTruncated))
            } else if isLegacy, let status = flow.statusCode {
                response = Message(head: .response(status: status, reason: nil, headers: flow.responseHeaders), body: Body(slice: nil, legacy: flow.responseBody, state: .complete, legacyTruncated: flow.responseBodyTruncated))
            }
        }
        let hadOrigin = isLegacy ? flow.statusCode != nil : flow.messages[.upstreamResponse] != nil
        let facts = ExchangeFacts(
            clientIP: flow.clientIP, remoteIP: flow.remoteIP, clientHTTPVersion: flow.transport.downstreamRequest,
            upstreamHTTPVersion: flow.transport.upstreamRequest ?? flow.transport.upstreamResponse,
            clientTLSVersion: flow.transport.downstreamTLSVersion, upstreamTLSVersion: flow.transport.upstreamTLSVersion,
            certificate: flow.upstreamCertificate,
            app: flow.client.map(ExchangeFacts.AppLookup.known) ?? (flow.provenance.isCompose ? .notApplicable : .unknown),
            requestStartedAt: flow.startedAt, timeZone: timeZone, comment: flow.comment,
            rulesModified: flow.provenance.rulesModified, isPausedAtBreakpoint: flow.isPausedAtBreakpoint)
        let duration = flow.completedAt.map { Int(($0.timeIntervalSince(flow.startedAt) * 1000).rounded()) } ?? 0
        return FlowOriginals(
            request: request, response: response, facts: facts,
            completion: CompletionFacts(state: state, durationMilliseconds: duration, responseWireBytes: hadOrigin ? flow.bytesReceived : nil),
            isFinished: flow.state != .inProgress, isTunnel: flow.state == .tunnel, hadOriginResponse: hadOrigin)
    }
}

public enum ExecuteRuleScope: Sendable, Equatable { case allEnabled, items(Set<UUID>) }

public enum ExecuteRuleSet {
    public static func snapshot(from snapshot: RuleSnapshot, scope: ExecuteRuleScope) -> RuleSnapshot {
        guard case .items(let chosen) = scope else { return snapshot }
        let parents = Dictionary(snapshot.groups.map { ($0.id, $0.parentID) }, uniquingKeysWith: { first, _ in first })
        func below(_ start: UUID?) -> Bool {
            var cur = start, seen = Set<UUID>()
            while let id = cur, seen.insert(id).inserted {
                if chosen.contains(id) { return true }
                cur = parents[id] ?? nil
            }
            return false
        }
        var derived = snapshot
        derived.groups = snapshot.groups.map { g in
            var copy = g
            copy.enabled = true
            return copy
        }
        derived.rules = snapshot.rules.map { r in
            var copy = r
            copy.enabled = chosen.contains(r.id) || below(r.groupID)
            return copy
        }
        return derived
    }
    public static func ruleCount(in snapshot: RuleSnapshot, scope: ExecuteRuleScope) -> Int { self.snapshot(from: snapshot, scope: scope).evaluationOrder.count }
}

public struct ExecuteFlowResult: Sendable, Equatable {
    public enum Skip: Sendable, Equatable { case inProgress, hidden }
    public var flowID: Int
    public var skipped: Skip?
    public var matches: RuleMatchSummary?
    public var annotations: [FlowAnnotation]
    public var overlay: ExecuteOverlay?
    public var notApplicableActions: Int
    public init(flowID: Int, skipped: Skip? = nil, matches: RuleMatchSummary? = nil, annotations: [FlowAnnotation] = [], overlay: ExecuteOverlay? = nil, notApplicableActions: Int = 0) {
        (self.flowID, self.skipped, self.matches, self.annotations, self.overlay, self.notApplicableActions) = (
            flowID, skipped, matches, annotations, overlay, notApplicableActions)
    }
}

extension RuleOutcomeCode { public static let notApplicableOffline = RuleOutcomeCode(rawValue: "notApplicableOffline")! }

public enum ExecuteOutcomes {
    public static func relabelOffline(_ summary: RuleMatchSummary, rules: [Rule]) -> (summary: RuleMatchSummary, notApplicable: Int) {
        let byID = Dictionary(rules.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var relabelled = 0, out: [RuleOutcome] = []
        for var o in summary.outcomes where o.code != .delayCapped {
            if o.code == .applied, let rule = byID[o.ruleID] {
                let idx = o.actionIndex ?? (rule.actions.count == 1 ? 0 : -1)
                if rule.actions.indices.contains(idx) {
                    switch rule.actions[idx].expandingMagicString().kind {
                    case .closeConnection, .returnConnectTunnel, .noDecrypt, .breakpoint, .delay:
                        (o.code, relabelled) = (.notApplicableOffline, relabelled + 1)
                    default: break
                    }
                }
            }
            out.append(o)
        }
        var res = summary
        res.outcomes = out
        return (res, relabelled)
    }

    public static func merge(_ summaries: [RuleMatchSummary?], revision: UInt64) -> RuleMatchSummary? {
        var merged: RuleMatchSummary?
        for case let next? in summaries where next.hasRecords {
            guard let first = merged else {
                merged = RuleMatchSummary(revision: revision, ruleIDs: next.ruleIDs, total: next.total, omitted: next.omitted, outcomes: next.outcomes)
                continue
            }
            let listed = Set(first.ruleIDs), added = next.ruleIDs.filter { !listed.contains($0) }
            merged = RuleMatchSummary(
                revision: revision, ruleIDs: first.ruleIDs + added,
                total: first.total + next.total - (next.ruleIDs.count - added.count),
                omitted: first.omitted + next.omitted, outcomes: first.outcomes + next.outcomes)
        }
        return merged
    }
}

public enum ExecuteWriter {
    public static func baseline(of flow: Flow) -> ExecuteFieldValues {
        let cur = ExecuteFieldValues(ruleMark: flow.ruleMark, comment: flow.comment, isHidden: flow.isHidden)
        guard let rec = flow.execute else { return cur }
        return ExecuteFieldValues(
            ruleMark: cur.ruleMark == rec.written.ruleMark ? rec.baseline.ruleMark : cur.ruleMark,
            comment: cur.comment == rec.written.comment ? rec.baseline.comment : cur.comment,
            isHidden: cur.isHidden == rec.written.isHidden ? rec.baseline.isHidden : cur.isHidden)
    }

    public static func apply(_ result: ExecuteFlowResult, runID: UUID, at date: Date = .now, to flow: inout Flow) {
        guard result.skipped == nil else { return }
        if result.matches == nil && result.annotations.isEmpty && result.overlay == nil {
            guard flow.execute != nil else { return }
            write(baseline(of: flow), to: &flow)
            (flow.executeOverlay, flow.execute) = (nil, nil)
            return
        }
        let base = baseline(of: flow)
        var vals = base
        for ann in result.annotations {
            switch ann {
            case .mark(var m):
                if case .rule(let id, let name) = m.source { m.source = .execute(runID: runID, ruleID: id, ruleName: name) }
                vals.ruleMark = m
            case .resetMark(let bg, let fg): vals.ruleMark = FlowMark.reset(vals.ruleMark, background: bg, foreground: fg)
            case .comment(let c): vals.comment = c.applying(to: vals.comment)
            case .hide: vals.isHidden = true
            }
        }
        write(vals, to: &flow)
        flow.executeOverlay = result.overlay
        flow.execute = ExecuteRecord(runID: runID, executedAt: date, matches: result.matches ?? RuleMatchSummary(revision: 0, ruleIDs: [], total: 0), baseline: base, written: vals)
    }

    @discardableResult
    public static func undo(_ flow: inout Flow, onlyRun: UUID? = nil) -> Bool {
        guard let rec = flow.execute else { return false }
        if let onlyRun, rec.runID != onlyRun { return false }
        write(baseline(of: flow), to: &flow)
        (flow.executeOverlay, flow.execute) = (nil, nil)
        return true
    }

    private static func write(_ v: ExecuteFieldValues, to flow: inout Flow) {
        (flow.ruleMark, flow.comment, flow.isHidden) = (v.ruleMark, v.comment, v.isHidden)
    }
}

public struct ExecuteEnvironment: Sendable {
    public var assets: ManagedAssetStore
    public var limits: RulesLimits
    public var cache: PatternCache
    public var timeZone: TimeZone
    public var makeBody: @Sendable (Data) -> BodyRef
    var makeAllowance: @Sendable () -> RegexAllowance = { RegexAllowance() }
    public init(assets: ManagedAssetStore, limits: RulesLimits = RulesLimits(), cache: PatternCache = PatternCache(), timeZone: TimeZone = .current, makeBody: @escaping @Sendable (Data) -> BodyRef) {
        (self.assets, self.limits, self.cache, self.timeZone, self.makeBody) = (assets, limits, cache, timeZone, makeBody)
    }
}

struct LocalResponse: Sendable, Equatable {
    var status: Int
    var reason: String?
    var headers: [HeaderField]
    var body: Data
}
enum LocalResolution: Sendable, Equatable { case response(LocalResponse), fallBackToNetwork, rejected(ruleID: UUID, actionIndex: Int?) }
enum LeaseRead: Sendable, Equatable { case data(Data), unreadable }

struct ExecuteEvaluation: Sendable {
    var flowID: Int
    var skipped: ExecuteFlowResult.Skip?
    var originals: FlowOriginals?
    var request: RequestRuleDecision?
    var response: ResponseRuleDecision?
    var local: LocalResponse?
    var annotations: [FlowAnnotation] = []
    var matches: RuleMatchSummary?
    var notApplicable = 0
}

public enum ExecuteEngine {
    public static func prepare(_ snapshot: RuleSnapshot, cache: PatternCache) {
        for rule in snapshot.evaluationOrder { rule.preparePatterns(in: cache) }
        let reqs = snapshot.requirements
        if reqs.requestBody { _ = snapshot.bodyMatchPlan(for: .request) }
        if reqs.responseBody { _ = snapshot.bodyMatchPlan(for: .response) }
    }

    public static func run(_ flow: Flow, snapshot: RuleSnapshot, environment: ExecuteEnvironment) async throws -> ExecuteFlowResult {
        let eval = try await evaluate(flow, snapshot: snapshot, environment: environment)
        let built = try await ExecuteOverlayBuilder.build(eval, snapshot: snapshot, environment: environment)
        return ExecuteFlowResult(flowID: eval.flowID, skipped: eval.skipped, matches: built.matches, annotations: eval.annotations, overlay: built.overlay, notApplicableActions: eval.notApplicable)
    }

    static func evaluate(_ flow: Flow, snapshot: RuleSnapshot, environment: ExecuteEnvironment) async throws -> ExecuteEvaluation {
        try Task.checkCancellation()
        var eval = ExecuteEvaluation(flowID: flow.id)
        guard flow.state != .inProgress, let orig = FlowOriginals.of(flow, timeZone: environment.timeZone) else {
            eval.skipped = .inProgress
            return eval
        }
        guard !flow.isHidden else {
            eval.skipped = .hidden
            return eval
        }
        eval.originals = orig
        var entering = orig.facts
        entering.comment = ExecuteWriter.baseline(of: flow).comment
        let allowance = environment.makeAllowance()
        var summaries: [RuleMatchSummary?] = []

        func factsAfter(_ anns: [FlowAnnotation]) -> ExchangeFacts {
            var f = entering
            f.comment = anns.reduce(entering.comment) { c, a in if case .comment(let act) = a { act.applying(to: c) } else { c } }
            return f
        }
        func finish() -> ExecuteEvaluation {
            guard let merged = ExecuteOutcomes.merge(summaries, revision: snapshot.revision) else { return eval }
            let rel = ExecuteOutcomes.relabelOffline(merged, rules: snapshot.rules)
            (eval.matches, eval.notApplicable) = (rel.summary, rel.notApplicable)
            return eval
        }
        func finishRejected() -> ExecuteEvaluation {
            let comp = RuleEvaluator.completion(afterRejectedRequest: orig.request.head, snapshot: snapshot, facts: factsAfter(eval.annotations), completion: orig.completion, hits: nil, allowance: allowance, limits: environment.limits, cache: environment.cache)
            eval.annotations += comp.annotations
            summaries.append(comp.matches)
            return finish()
        }
        func peekBody(_ body: FlowOriginals.Body, headers: [HeaderField], dir: HTTPMessageDirection) -> BodyPeek {
            let plan = snapshot.bodyMatchPlan(for: dir)
            return body.evaluate(headers: headers, plan: plan, allowDisk: true, limits: environment.limits, cache: environment.cache, materializeWithinRewriteCap: plan.hasUpstreamRewriteRule, allowEarlyExit: !plan.hasUpstreamRewriteRule, isCancelled: { Task.isCancelled })
        }

        if orig.isTunnel || orig.request.target?.method.uppercased() == "CONNECT" {
            let dec = RuleEvaluator.connect(
                target: HTTPMessageTarget(scheme: "https", host: flow.host, port: flow.port, method: "CONNECT", pathAndQuery: ""),
                snapshot: snapshot, tool: connectTool(of: flow, rules: snapshot.rules), hits: nil, facts: entering,
                allowance: allowance, limits: environment.limits, cache: environment.cache)
            eval.annotations = dec.annotations
            summaries.append(dec.matches)
            return finish()
        }

        var reqPeek = BodyPeek.notCollected
        if snapshot.requirements.requestBody {
            reqPeek = peekBody(orig.request.body, headers: orig.request.headers, dir: .request)
            try Task.checkCancellation()
        }
        var request: RequestRuleDecision
        do {
            request = try RuleEvaluator.request(orig.request.head, snapshot: snapshot, hits: nil, facts: entering, allowance: allowance, limits: environment.limits, cache: environment.cache, requestBody: reqPeek, offline: true)
        } catch let rejected as RuleEvaluationError {
            eval.annotations += rejected.annotations
            summaries.append(rejected.matches)
            return finishRejected()
        } catch is HTTPMutationError { return finishRejected() }
        eval.annotations += request.annotations
        try Task.checkCancellation()

        var respHead: HTTPMessageHead?, respPeek = BodyPeek.notCollected, isLocal = false
        func useOriginalResponse() {
            guard let o = orig.response else { return }
            respHead = o.head
            if snapshot.requirements.responseBody { respPeek = peekBody(o.body, headers: o.headers, dir: .response) }
        }
        switch request.route {
        case .original, .remote: useOriginalResponse()
        case .local, .localDirectory, .generated:
            switch try await resolveLocal(route: request.route, decision: request, snapshot: snapshot, environment: environment) {
            case .response(let local):
                (eval.local, respHead, isLocal) = (local, .response(status: local.status, reason: local.reason, headers: local.headers), true)
                if snapshot.requirements.responseBody {
                    let plan = snapshot.bodyMatchPlan(for: .response)
                    respPeek = local.body.count <= environment.limits.conditionBodyBytes
                        ? StreamingBodyEvaluator.evaluate(data: local.body, headers: local.headers, plan: plan, limits: environment.limits, cache: environment.cache, materializeWithinRewriteCap: plan.hasUpstreamRewriteRule, allowEarlyExit: !plan.hasUpstreamRewriteRule)
                        : .skipped(.bodyTooLarge)
                }
            case .fallBackToNetwork:
                request.route = request.carry?.remote.map(RuleRoute.remote) ?? .original
                useOriginalResponse()
            case .rejected(let rid, let idx): request.matches = rejecting(request.matches, ruleID: rid, actionIndex: idx)
            }
        case .close: break
        }
        try Task.checkCancellation()
        summaries.append(request.matches)
        eval.request = request

        if let respHead {
            do {
                var resp = try RuleEvaluator.response(
                    respHead, after: request, snapshot: snapshot, requestWasUpgradeCandidate: HTTPMutationValidator.isUpgradeCandidate(orig.request.headers),
                    isLocalResponse: isLocal, hits: nil, facts: factsAfter(eval.annotations), allowance: allowance, limits: environment.limits, cache: environment.cache, responseBody: respPeek, offline: true)
                if let route = resp.replacement?.route {
                    var shim = request
                    shim.carry?.finalStop = resp.carry.finalStop
                    switch try await resolveLocal(route: route, decision: shim, snapshot: snapshot, environment: environment) {
                    case .response(let local): (eval.local, resp.effectiveHead) = (local, .response(status: local.status, reason: local.reason, headers: local.headers))
                    case .rejected(let rid, let idx): resp.matches = rejecting(resp.matches, ruleID: rid, actionIndex: idx)
                    case .fallBackToNetwork: break
                    }
                }
                eval.response = resp
                eval.annotations += resp.annotations
                summaries.append(resp.matches)
            } catch let rejected as RuleEvaluationError {
                eval.annotations += rejected.annotations
                summaries.append(rejected.matches)
            } catch is HTTPMutationError {}
        }

        let comp = RuleEvaluator.completion(after: request, response: eval.response, snapshot: snapshot, facts: factsAfter(eval.annotations), completion: orig.completion, hits: nil, allowance: allowance, limits: environment.limits, cache: environment.cache)
        eval.annotations += comp.annotations
        summaries.append(comp.matches)
        return finish()
    }

    static func connectTool(of flow: Flow, rules: [Rule]) -> ConnectToolDecision {
        guard let outcomes = flow.provenance.ruleMatches?.outcomes, !outcomes.isEmpty else { return .tunnel }
        let byID = Dictionary(rules.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let ruleDecided = outcomes.contains { o in
            guard o.code == .applied, let rule = byID[o.ruleID] else { return false }
            let idx = o.actionIndex ?? (rule.actions.count == 1 ? 0 : -1)
            guard rule.actions.indices.contains(idx) else { return false }
            switch rule.actions[idx].expandingMagicString().kind {
            case .noDecrypt, .returnConnectTunnel, .closeConnection: return true
            default: return false
            }
        }
        return ruleDecided ? .decrypt : .tunnel
    }

    static func withLength(_ headers: [HeaderField], status: Int, len: Int, stripTE: Bool = false) -> [HeaderField] {
        var kept = headers.filter {
            let n = $0.name.lowercased()
            return n != "content-length" && (!stripTE || n != "transfer-encoding")
        }
        if !(100..<200).contains(status) && status != 204 { kept.append(HeaderField(name: "Content-Length", value: String(len))) }
        return kept
    }

    static func resolveLocal(route: RuleRoute, decision: RequestRuleDecision, snapshot: RuleSnapshot, environment: ExecuteEnvironment) async throws -> LocalResolution {
        let limits = environment.limits
        func validated(status: Int, headers: [HeaderField], body: Data) -> LocalResponse? {
            guard (try? HTTPMutationValidator.validate(head: .response(status: status, reason: nil, headers: headers), body: HTTPBodyDescriptor(length: Int64(body.count), complete: true, changed: false), limits: limits)) != nil else { return nil }
            return LocalResponse(status: status, reason: nil, headers: withLength(headers, status: status, len: body.count), body: body)
        }
        func reject() -> LocalResolution {
            let rules = snapshot.evaluationOrder
            guard let stop = decision.carry?.finalStop, rules.indices.contains(stop.position) else { return .rejected(ruleID: UUID(), actionIndex: nil) }
            let r = rules[stop.position]
            return .rejected(ruleID: r.id, actionIndex: r.actions.count > 1 ? stop.actionIndex : nil)
        }
        switch route {
        case .generated(let g): return .response(LocalResponse(status: g.status, reason: g.reason, headers: withLength(g.headers, status: g.status, len: g.body.count), body: g.body))
        case .local(let act):
            guard let lease = try? await environment.assets.lease(act.assetID) else {
                try Task.checkCancellation()
                return reject()
            }
            guard case .data(let body) = try await readLease(lease, cap: limits.rewriteBodyBytes, chunkBytes: limits.ioChunkBytes),
                let resp = validated(status: act.status, headers: act.headers, body: body) else { return reject() }
            return .response(resp)
        case .localDirectory(let dir):
            switch await environment.assets.directoryResolver().resolve(dir) {
            case .file(let lease, let ct):
                let headers = (dir.action.headers.contains { $0.name.lowercased() == "content-type" } ? [] : [HeaderField(name: "Content-Type", value: ct)]) + dir.action.headers
                guard case .data(let body) = try await readLease(lease, cap: limits.rewriteBodyBytes, chunkBytes: limits.ioChunkBytes),
                    let resp = validated(status: 200, headers: headers, body: body) else { return reject() }
                return .response(resp)
            case .notFound where dir.action.missing == .network, .methodNotAllowed where dir.action.missing == .network:
                try Task.checkCancellation()
                return .fallBackToNetwork
            case .notFound, .unsafe:
                try Task.checkCancellation()
                return .response(LocalResponse(status: 404, reason: nil, headers: withLength([HeaderField(name: "X-ProxyWoman-Map-Local", value: "not-found")], status: 404, len: 0), body: Data()))
            case .methodNotAllowed:
                try Task.checkCancellation()
                return .response(LocalResponse(status: 405, reason: nil, headers: withLength([HeaderField(name: "Allow", value: "GET, HEAD"), HeaderField(name: "X-ProxyWoman-Map-Local", value: "method-not-allowed")], status: 405, len: 0), body: Data()))
            case .unavailable:
                try Task.checkCancellation()
                return reject()
            }
        case .original, .remote, .close: return .fallBackToNetwork
        }
    }

    static func readLease(_ lease: OwnedFileLease, cap: Int, chunkBytes: Int = 65_536) async throws -> LeaseRead {
        defer { lease.cancel() }
        guard lease.size <= Int64(cap) else { return .unreadable }
        let chunk = max(1, min(chunkBytes, 65_536))
        var data = Data()
        data.reserveCapacity(Int(lease.size))
        while true {
            try Task.checkCancellation()
            let next: Data
            do { next = try await lease.read(offset: Int64(data.count), maxBytes: chunk) } catch {
                try Task.checkCancellation()
                return .unreadable
            }
            if next.isEmpty { return .data(data) }
            data.append(next)
            if data.count > cap { return .unreadable }
        }
    }

    private static func rejecting(_ summary: RuleMatchSummary, ruleID: UUID, actionIndex: Int?) -> RuleMatchSummary {
        var s = summary
        if let i = s.outcomes.firstIndex(where: { $0.ruleID == ruleID && $0.actionIndex == actionIndex && $0.code == .applied }) { s.outcomes[i].code = .rejected }
        return s
    }
}

enum ExecuteOverlayBuilder {
    struct Built: Sendable {
        var overlay: ExecuteOverlay?
        var matches: RuleMatchSummary?
        var rulesModified: Bool
    }
    enum BodySource {
        case captured(FlowOriginals.Body), bytes(Data)
        var isOriginal: Bool { if case .captured = self { true } else { false } }
    }
    struct Planned {
        var head: HTTPMessageHead
        var body: BodySource
    }

    static func build(_ eval: ExecuteEvaluation, snapshot: RuleSnapshot, environment: ExecuteEnvironment) async throws -> Built {
        try Task.checkCancellation()
        guard let orig = eval.originals, let req = eval.request else { return Built(overlay: nil, matches: eval.matches, rulesModified: false) }
        var settled: [RuleOutcome] = [], bodyChanged = false, plannedReq: Planned?
        do {
            guard let origTarget = orig.request.target else { throw HTTPMutationError(code: .invalidPath, field: .path) }
            var target = origTarget, headers = req.effectiveHead.headers
            if case .original = req.route {
                target = try RequestRouting.target(original: origTarget, decision: req)
                headers = RequestRouting.sanitizedHeaders(headers, from: origTarget, to: target, preserveCredentials: false)
            } else if case .remote(let r) = req.route {
                target = try RequestRouting.target(original: origTarget, decision: req)
                headers = RequestRouting.sanitizedHeaders(headers, from: origTarget, to: target, preserveCredentials: r.preserveCredentials)
            }
            var plan = Planned(head: .request(target, headers: headers), body: .captured(orig.request.body))
            let rw = try await rewrite(req.bodyRewrites, head: plan.head, source: .captured(orig.request.body), environment: environment)
            settled += rw.outcomes
            if let r = rw.result { (plan, bodyChanged) = (r, true) }
            plannedReq = plan.head == orig.request.head && plan.body.isOriginal ? nil : plan
        } catch is HTTPMutationError {
            settled += req.bodyRewrites.map { RuleOutcome(ruleID: $0.ruleID, code: .rejected, actionIndex: $0.actionIndex) }
        }
        if let recorded = eval.response?.recordedRequestActions, !recorded.isEmpty {
            var plan = plannedReq ?? Planned(head: orig.request.head, body: .captured(orig.request.body))
            let edited = RecordedRequestEditing.apply(recorded, to: plan.head, allowance: environment.makeAllowance(), cache: environment.cache, limits: environment.limits)
            if edited != plan.head {
                plan.head = edited
                plannedReq = plan
            }
        }
        try Task.checkCancellation()

        var plannedResp: Planned?
        if let resp = eval.response {
            let source: BodySource = eval.local.map { .bytes($0.body) } ?? orig.response.map { .captured($0.body) } ?? .bytes(Data())
            var head = resp.effectiveHead
            if case .response(let s, nil, let h) = head, resp.statusRewrite != nil || eval.local != nil {
                head = .response(status: s, reason: GeneratedResponse.standardReason(for: s), headers: h)
            }
            var plan = Planned(head: head, body: source)
            let rw = try await rewrite(resp.bodyRewrites, head: head, source: source, environment: environment)
            settled += rw.outcomes
            if let r = rw.result { (plan, bodyChanged) = (r, true) }
            if eval.local != nil, case .bytes(let b) = plan.body, case .response(let s, let r, let h) = plan.head {
                plan.head = .response(status: s, reason: r, headers: ExecuteEngine.withLength(h, status: s, len: b.count, stripTE: true))
            }
            if eval.local != nil || plan.head != orig.response?.head || !plan.body.isOriginal { plannedResp = plan }
        }
        try Task.checkCancellation()
        let overlay = ExecuteOverlay(
            request: plannedReq.map { snapshotOf($0, boundary: .upstreamRequest, environment: environment) },
            response: plannedResp.map { snapshotOf($0, boundary: .downstreamResponse, environment: environment) },
            responseIsLocal: plannedResp != nil && eval.local != nil)
        let steps = req.bodyRewrites + (eval.response?.bodyRewrites ?? [])
        var matches = eval.matches.map { settle($0, with: settled, steps: steps) }
        if let m = matches { matches = ExecuteOutcomes.relabelOffline(m, rules: snapshot.rules).summary }
        return Built(overlay: overlay.isEmpty ? nil : overlay, matches: matches, rulesModified: req.rulesModified || (eval.response?.rulesModified ?? false) || bodyChanged)
    }

    private static func rewrite(_ steps: [BodyRewriteStep], head: HTTPMessageHead, source: BodySource, environment: ExecuteEnvironment) async throws -> (result: Planned?, outcomes: [RuleOutcome]) {
        guard !steps.isEmpty else { return (nil, []) }
        func skipped(_ code: RuleOutcomeCode) -> (Planned?, [RuleOutcome]) { (nil, steps.map { RuleOutcome(ruleID: $0.ruleID, code: code, actionIndex: $0.actionIndex) }) }
        let limits = environment.limits, data: Data
        switch source {
        case .bytes(let b): data = b
        case .captured(let body):
            guard body.state == .complete, !body.legacyTruncated, body.size <= limits.rewriteBodyBytes else { return skipped(.bodySkippedTooLarge) }
            do { data = try readBody(body, chunkBytes: limits.ioChunkBytes) }
            catch is CancellationError { throw CancellationError() }
            catch { return skipped(.bodySkippedUnavailable) }
        }
        let headers = head.headers, encs = headers.values(for: "content-encoding")
        switch try await BodyRewriter.apply(steps: steps, to: data, contentType: headers.values(for: "content-type").first, contentEncoding: encs.isEmpty ? nil : encs.joined(separator: ", "), limits: limits, cache: environment.cache) {
        case .unchanged(let o): return (nil, o)
        case .rewritten(let bytes, let o):
            let encoded = headers.contains { $0.name.lowercased() == "content-encoding" && BodyContentCodec.hasRealEncoding($0.value) }
            guard let norm = try? HTTPMutationValidator.normalize(head: head, body: HTTPBodyDescriptor(length: Int64(bytes.count), complete: true, changed: true, encodingChoice: encoded ? .removeEncoding : .unchanged), limits: limits).head else { return skipped(.rejected) }
            let cl = HeaderField(name: "Content-Length", value: String(bytes.count))
            let framed: HTTPMessageHead = switch norm {
            case .request(let t, let h): .request(t, headers: h + [cl])
            case .response(let s, let r, let h): .response(status: s, reason: r, headers: h + [cl])
            }
            return (Planned(head: framed, body: .bytes(bytes)), o)
        }
    }

    private static func readBody(_ body: FlowOriginals.Body, chunkBytes: Int) throws -> Data {
        let ref: BodyRef, start: Int, count: Int
        if let s = body.slice { (ref, start, count) = (s.ref, s.offset, s.count) }
        else if let l = body.legacy { (ref, start, count) = (l, 0, l.size) }
        else { return Data() }
        let chunk = max(1, min(65_536, chunkBytes))
        var data = Data()
        data.reserveCapacity(count)
        while data.count < count {
            try Task.checkCancellation()
            let next = try ref.load(offset: start + data.count, maxBytes: min(chunk, count - data.count))
            guard !next.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            data.append(next)
        }
        return data
    }

    private static func snapshotOf(_ planned: Planned, boundary: HTTPMessageBoundary, environment: ExecuteEnvironment) -> HTTPMessageSnapshot {
        let slice: HTTPBodySlice?, state: HTTPBodyState
        switch planned.body {
        case .bytes(let b): (slice, state) = (b.isEmpty ? nil : HTTPBodySlice(ref: environment.makeBody(b), offset: 0, count: b.count), .complete)
        case .captured(let body): (slice, state) = (body.slice ?? body.legacy.map { HTTPBodySlice(ref: $0, offset: 0, count: $0.size) }, body.legacyTruncated ? .truncated : body.state)
        }
        return HTTPMessageSnapshot(boundary: boundary, head: planned.head, wireVersion: nil, body: slice, bodyState: state, observedBytes: UInt64(slice?.count ?? 0), transferState: .finished)
    }

    private static func settle(_ summary: RuleMatchSummary, with outcomes: [RuleOutcome], steps: [BodyRewriteStep]) -> RuleMatchSummary {
        struct Key: Hashable {
            var ruleID: UUID
            var actionIndex: Int?
        }
        let expected = Set(steps.map { Key(ruleID: $0.ruleID, actionIndex: $0.actionIndex) })
        var done = Set<Key>(), recorded = summary.outcomes
        for o in outcomes {
            let key = Key(ruleID: o.ruleID, actionIndex: o.actionIndex)
            guard expected.contains(key), done.insert(key).inserted,
                let idx = recorded.firstIndex(where: { $0.code == .applied && $0.ruleID == key.ruleID && $0.actionIndex == key.actionIndex })
            else { continue }
            recorded[idx] = o
        }
        var res = summary
        res.outcomes = recorded
        return res
    }
}
