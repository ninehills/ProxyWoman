import Darwin
import FlowStore
import Foundation
import Localization
import NIOCore
import NIOHTTP1
import RulesEngine

final class HTTPExchange {
    private struct BodyTransfer {
        enum Kind {
            case exact(body: BreakpointBodyContinuation, stream: UUID?, plan: FramingPlan?)
            case prefix(source: ExactBodySource?, tail: [BodyTailPart], ended: Bool)
        }
        var kind: Kind, offset: Int64 = 0, busy = false, write: EventLoopFuture<Void>? = nil, task: Task<Void, Never>? = nil
        var source: ExactBodySource? {
            switch kind {
            case .exact(let b, _, _): b.source
            case .prefix(let s, _, _): s
            }
        }
        var isExact: Bool { if case .exact = kind { true } else { false } }
        var isPrefix: Bool { if case .prefix = kind { true } else { false } }
        var prefixEnded: Bool { if case .prefix(_, _, let ended) = kind { ended } else { false } }
        var exactStream: UUID? { if case .exact(_, let stream, _) = kind { stream } else { nil } }
        var exactBody: BreakpointBodyContinuation? { if case .exact(let body, _, _) = kind { body } else { nil } }
        mutating func appendTail(_ part: BodyTailPart) {
            guard case .prefix(let source, var tail, var ended) = kind else { return }
            tail.append(part)
            if case .end = part { ended = true }
            kind = .prefix(source: source, tail: tail, ended: ended)
        }
        mutating func release() {
            task?.cancel()
            task = nil
            if let source { if let write { write.whenComplete { _ in source.cancel() } } else { source.cancel() } }
            if case .prefix(_, let tail, let ended) = kind { kind = .prefix(source: nil, tail: tail, ended: ended) }
        }
    }

    private struct Side {
        var delayStarted = false, delayTimer: Scheduled<Void>? = nil
        var peekStarted = false, peekSource: ExactBodySource? = nil, peekVersion: HTTPWireVersion = .http1_1
        var peekFed: Int64 = 0, peekFeeding: Task<Void, Never>? = nil
        var transfer: BodyTransfer? = nil, tap: StreamingBodyTap? = nil, deferredTapPeek: BodyPeek? = nil, pendingBytes = 0
        mutating func armDelay(ms: Int, on loop: EventLoop, _ body: @escaping () -> Void) {
            delayStarted = true
            delayTimer = loop.assumeIsolated().scheduleTask(in: .milliseconds(Int64(ms)), body)
        }
        mutating func cancelDelay() {
            delayTimer?.cancel()
            delayTimer = nil
        }
        mutating func releasePeek() {
            peekFeeding?.cancel()
            peekSource?.cancel()
            (peekFeeding, peekSource) = (nil, nil)
        }
        mutating func releaseBodies() {
            releasePeek()
            transfer?.release()
            transfer = nil
        }
        mutating func releaseTap() {
            tap?.cancel()
            (tap, deferredTapPeek) = (nil, nil)
        }
        mutating func releaseAll() {
            releaseBodies()
            releaseTap()
            cancelDelay()
        }
    }

    private struct PendingCompletion { var trailers: HTTPHeaders?, includeRequestTap: Bool, finalizeAfter: () -> Void }

    let requestHead: HTTPRequestHead, target: RequestTarget, downstream: DownstreamResponseWriter
    let connection: HTTPOutboundEnvironment, upgrade: Bool, trafficAdmission: TrafficAdmission, requestInitialEndStream: Bool
    private let scheme: String, policy: HTTPExecutionPolicy, factsState = ExchangeFactsState()
    private(set) var rules: ExchangeRuleSession?, effectiveRequestMethod: HTTPMethod?
    private var effectiveTarget: RequestTarget?, route: UpstreamRoute?
    private var finalResponseStage: (HTTPResponseHead, @escaping (HTTPResponseHead) -> Void) throws -> Void = { $1($0) }
    private var reqSide = Side(), resSide = Side()
    private var pending: [HTTPClientRequestPart] = [], responsePending: [HTTPClientResponsePart] = []
    private var pendingDeferredEvaluations = 0, pendingDownstreamWrites = 0
    private var bodyGate: (any ExchangeBodyGate)?, pendingCompletion: PendingCompletion?, detachedKeepAlive: HTTPExchange?
    private var collectedResponseTrailers: HTTPHeaders?, responseTrailers: HTTPHeaders?
    private lazy var bodyIO: BodyFileIO? = {
        guard let runtime = connection.environment.bodyRuntime, let pool = connection.environment.fileIOPool else { return nil }
        return runtime.makeIO(eventLoop: loop, pool: pool)
    }()
    private var loop: EventLoop { downstream.eventLoop }
    private var rewriteLimits: RulesLimits { connection.environment.bodyRuntime?.effectiveLimits ?? RulesLimits() }
    private var patternCache: PatternCache { connection.environment.rules?.patternCache ?? .shared }
    private var downstreamTargetVersion: HTTPWireVersion {
        downstream.version == .http2 ? .http2 : (requestHead.version == .http1_0 ? .http1_0 : .http1_1)
    }
    private(set) var localFailure: HTTPLocalFailureCode?, localFailureMessage: String?
    private(set) var upstreamRequestSubmitted = false, upstreamFinalHeadReceived = false
    private(set) var recorder: FlowRecorder?, requestComplete = false, responseStaging = false, terminal = false
    private(set) var attempt = 0, lease: UpstreamLease?
    var flowID: Int? { recorder?.id }
    private var lastRecordedRuleProvenance: FlowProvenance?, pendingWebSocket: WebSocketPendingHandshake?
    private var keepAlive: Bool, requestReadBatch: Bool
    private var uploadDiscardedByOrigin = false, responseComplete = false, localResponseClaimed = false
    private var localBusy = false, localHeadWritten = false, anyResponseHead = false, localContinueSent = false
    private var upgrading = false, upstreamReusable = true, forwardsRequest = true
    private var responseReplaced = false, responseAwaitingWrites = false, responseEndQueued = false
    private var flowRemovalRegistered = false, requestTapFedPending = false
    private var localCollectionEnded = false, localCollectionBodyAllowed = true
    private var requestIsChunked = false, responseBodyAllowed = true, responseIsChunked = false, responseReadBatch = false
    private var localSource: LocalResponseSource?, localGeneratedStream: UUID?
    private var directoryResolution: Task<Void, Never>?, localOperation: Task<Void, Never>?, uploadDisposalTimer: Scheduled<Void>?
    private var acquisition: UpstreamAcquisition?, replay: RequestReplayBuffer?, lastClientWrite: EventLoopFuture<Void>?
    private var upstreamRequestDestination: HTTPWireVersion?, downstreamResponseDestination: HTTPWireVersion?
    private subscript(_ dir: HTTPMessageDirection) -> Side {
        get { dir == .request ? reqSide : resSide }
        set { if dir == .request { reqSide = newValue } else { resSide = newValue } }
    }

    init(
        requestHead clientHead: HTTPRequestHead, target: RequestTarget, scheme: String,
        downstream: DownstreamResponseWriter, connection: HTTPOutboundEnvironment, transport: HTTPTransportMetadata,
        requestInitialEndStream: Bool = false, requestReadBatch: Bool = false,
        policy: HTTPExecutionPolicy = .init(), provenance: FlowProvenance = .passive
    ) {
        (self.requestReadBatch, self.policy, self.requestInitialEndStream) = (requestReadBatch, policy, requestInitialEndStream)
        var head = clientHead
        head.uri = target.originForm
        head.headers.remove(name: "proxy-connection")
        if !head.headers.contains(name: "host") { head.headers.add(name: "Host", value: target.hostHeader) }
        (self.requestHead, self.target, self.downstream, self.connection, self.scheme) = (head, target, downstream, connection, scheme)
        let trafficPolicy = connection.environment.traffic?.current()
        trafficAdmission = trafficPolicy.flatMap {
            $0.affectsExchanges ? $0.admission(request: .init(scheme: scheme, host: target.host, port: target.port, method: head.method.rawValue, pathAndQuery: target.originForm), explicitSend: policy.virtualClient) : nil
        } ?? .unchanged
        let isUpgrade = head.headers.contains(name: "upgrade") && head.headers[canonicalForm: "connection"].contains { $0.lowercased() == "upgrade" }
        (self.upgrade, keepAlive) = (isUpgrade, (downstream.version == .http2 || clientHead.isKeepAlive) && !isUpgrade)
        guard connection.register(self, streamID: transport.downstreamStreamID) else {
            cancel(reason: L10n.string("proxyFailure.clientDisconnected"))
            return
        }
        let ruleProvider = policy.rulesEnabled && trafficAdmission.appliesRules ? connection.environment.rules : nil
        let published = ruleProvider?.active()
        let store = policy.recordsWhilePaused ? connection.environment.recording.store : connection.environment.recording.activeStore
        recorder = trafficAdmission.records ? store.map {
            FlowRecorder(
                store: $0, scheme: scheme, method: head.method.rawValue, host: target.host, port: target.port, path: target.originForm,
                requestHeaders: clientHead.headers, client: connection.knownClient, eventLoop: loop, transport: transport,
                virtualClient: policy.virtualClient, holdPublication: published?.canHideAtRequestPoint == true)
        } : nil
        if provenance != .passive {
            recorder?.setProvenance(provenance)
            lastRecordedRuleProvenance = provenance
        }
        if case .block(let entryID) = trafficAdmission.action { recorder?.mergeTools { $0.blockedByEntry = entryID } }
        connection.bindShaping(host: target.host, port: target.port)
        if let resolved = trafficPolicy?.conditions.resolve(host: target.host, port: target.port) { recorder?.mergeTools { $0.networkCondition = resolved.label } }
        if let recorder {
            connection.onClient(recorder.setClient)
            recorder.setConnectionInfo(FlowConnectionInfo(clientIP: connection.clientIP, downstreamTLSVersion: connection.downstreamTLSVersion))
            pendingWebSocket = WebSocketPendingHandshake(request: clientHead, budget: connection.environment.recording.store.webSocketBudget)
        }
        if let provider = ruleProvider, let published {
            let original = HTTPMessageHead.request(.init(scheme: scheme, host: target.host, port: target.port, method: head.method.rawValue, pathAndQuery: target.originForm), headers: head.headers.fields)
            let source = ExchangeRuleSession.FactsSource.exchange(connection: connection, clientVersion: downstream.version, state: factsState, virtualClient: policy.virtualClient, comment: { [weak recorder] in recorder?.comment })
            let runtime = connection.environment.bodyRuntime
            let session = ExchangeRuleSession(snapshot: published, hits: provider.hits, originalRequest: original, provenance: provenance,
                                              factsSource: source, limits: { runtime?.effectiveLimits ?? RulesLimits() }, cache: provider.patternCache)
            rules = session
            if published.requirements.completion { recorder?.completionHook = session.completion }
        }
        connection.whenForwardingAllowed { [weak self] in
            self?.sendPending()
            self?.updateReading()
        }
    }

    private func runTask<T: Sendable>(_ work: @escaping @Sendable () async throws -> T, onComplete: @escaping (Result<T, Error>) -> Void) -> Task<Void, Never> {
        let promise = loop.makePromise(of: T.self)
        let task = promise.completeWithTask { try await work() }
        promise.futureResult.assumeIsolated().whenComplete(onComplete)
        return task
    }
    private func activateGate(_ gate: any ExchangeBodyGate, direction: HTTPMessageDirection, expectations: [String] = []) {
        bodyGate = gate
        gate.start()
        if direction == .request {
            if bodyGate === gate, !expectations.isEmpty { sendLocalContinue() }
            updateReading()
        } else { lease?.setResponseReading(gate.canRead) }
    }
    private func planExactBody(_ dir: HTTPMessageDirection, edited: HTTPMessageHead, destination: HTTPWireVersion, requestMethod: String) throws -> FramingPlan? {
        guard let exact = self[dir].transfer?.exactBody else { return nil }
        let computed = try BreakpointFraming.plan(original: exact.original, edited: edited, body: exact.descriptor,
                                                  source: exact.version, target: destination, requestMethod: requestMethod)
        if case .exact(let body, let stream, _) = self[dir].transfer?.kind { self[dir].transfer?.kind = .exact(body: body, stream: stream, plan: computed) }
        recordBodyOutcomes(computed, direction: dir)
        return computed
    }
    private func startLocal(_ source: LocalResponseSource, generatedID: UUID? = nil) {
        guard claimLocalResponse() else { return source.cancel() }
        localSource = source
        prepareLocalResponse(source, generatedID: generatedID ?? rules?.directoryRuleID)
        updateReading()
    }

    func execute(decided: Result<RequestRuleDecision, Error>? = nil) {
        if let rules, !terminal, rules.snapshot.requirements.clientApp, !policy.virtualClient, !connection.forwardingAllowed {
            return connection.whenForwardingAllowed { [weak self] in self?.execute() }
        }
        if decided == nil, startRequestPeek() { return }
        defer { recorder?.releasePublication() }
        if case .block = trafficAdmission.action, !terminal {
            return fail(status: .forbidden, code: .blockedByList, message: HTTPLocalFailureText.blocked(authority: target.authority))
        }
        guard let rules, !terminal else { return execute(HTTPRequestDecision(head: requestHead, target: target)) }
        loop.preconditionInEventLoop()
        let continuation: ExchangeRuleContinuation
        do {
            defer { recordRuleProvenanceIfChanged(rules.provenance) }
            let decision = try decided?.get() ?? rules.prepareRequest(limits: rewriteLimits)
            if let tap = reqSide.tap, !requestTapFedPending {
                requestTapFedPending = true
                for part in pending { if case .body(.byteBuffer(let bytes)) = part { tap.tap(bytes) } }
                if requestComplete { tap.finish() }
                if let p = reqSide.deferredTapPeek {
                    reqSide.deferredTapPeek = nil
                    handleTapSettled(p, direction: .request)
                }
            }
            if decision.delayMilliseconds > 0, !reqSide.delayStarted, !terminal {
                return reqSide.armDelay(ms: decision.delayMilliseconds, on: loop) { [weak self] in
                    guard let self, !self.terminal else { return }
                    self.reqSide.cancelDelay()
                    self.execute(decided: .success(decision))
                }
            }
            if let mode = decision.breakpoint {
                guard let coordinator = connection.environment.breakpoints else { throw ExchangeRuleFailure.unsupported("requestBreakpoint") }
                try coordinator.validatePauseMode(mode, bodySupported: bodyIO != nil)
            }
            continuation = try rules.continuation(for: decision)
            if let mode = decision.breakpoint, let coordinator = connection.environment.breakpoints {
                let (head, routeKind): (HTTPMessageHead, BreakpointRouteKind) = if case .network(let effective, _) = continuation { (effective, .network) } else { (decision.effectiveHead, .local) }
                if try installBreakpointGate(
                    coordinator: coordinator, direction: .request, mode: mode, routeKind: routeKind,
                    originalHead: rules.originalRequest, effectiveHead: head, matches: decision.matches,
                    sourceVersion: HTTPWireVersion(requestHead.version) ?? .http1_1, requestMethod: requestHead.method.rawValue,
                    pause: { try $0.pause(ticket: $1, continuation: continuation) }, onBypass: { self.executeContinuation(continuation) }) { updateReading() }
                return
            }
            if decision.breakpoint == nil, !decision.bodyRewrites.isEmpty, case .network(let effective, _) = continuation {
                let wire = requestHead.headers, sourceVersion = HTTPWireVersion(requestHead.version) ?? .http1_1
                let hasLen = wire.first(name: "content-length").flatMap { Int64($0.trimmingCharacters(in: .whitespaces)) }
                let framed = sourceVersion == .http2 ? !requestInitialEndStream : (wire.contains(name: "transfer-encoding") || (hasLen ?? 0) > 0)
                let expectations = wire["expect"]
                if !framed { recordSkippedRewrite(decision.bodyRewrites, code: .bodySkippedNoBody, direction: .request) }
                else if !Self.expect100ContinueOnly(expectations) { recordSkippedRewrite(decision.bodyRewrites, code: .bodySkippedUnavailable, direction: .request) }
                else if startRewrite(direction: .request, steps: decision.bodyRewrites, effective: effective,
                                     expected: sourceVersion != .http2 && wire.contains(name: "transfer-encoding") ? nil : hasLen,
                                     sourceVersion: sourceVersion, expectations: expectations, onDone: { self.executeContinuation(continuation) }) { return }
            }
        } catch { return failRule(error) }
        executeContinuation(continuation)
    }
    private func installBreakpointGate(
        coordinator: BreakpointCoordinator, direction: HTTPMessageDirection, mode: BreakpointPauseMode, routeKind: BreakpointRouteKind,
        originalHead: HTTPMessageHead, effectiveHead: HTTPMessageHead, matches: RuleMatchSummary,
        sourceVersion: HTTPWireVersion, requestMethod: String,
        pause: (ExchangeBreakpointGate, BreakpointTicket) throws -> Bool, onBypass: () -> Void
    ) throws -> Bool {
        guard let rules else { return false }
        let now = coordinator.clock.now
        let ticket = BreakpointTicket(
            token: .init(ticketID: .init(), generation: 0, revision: rules.snapshot.revision), contextID: connection.contextID,
            flowID: recorder?.id, direction: direction, originalHead: originalHead, effectiveHead: effectiveHead, routeKind: routeKind,
            source: rules.provenance.source, mode: mode, state: .pausedHeaders, matchedAt: now,
            deadline: now + .seconds(Int64(coordinator.limits.ticketSeconds)), matches: matches)
        let gate = ExchangeBreakpointGate(
            loop: loop, coordinator: coordinator, io: bodyIO, sourceVersion: sourceVersion, requestMethod: requestMethod,
            changed: { [weak self] in self?.collectionChanged() },
            bodyFailure: { [weak self] in self?.failBody($0, direction: direction) },
            continueBody: { [weak self] in self?.acceptBody($0, direction: direction) },
            sendContinue: { [weak self] in if direction == .request { self?.sendLocalContinue() } },
            pauseChanged: { [weak self, weak connection = self.connection] in
                connection?.breakpointPauseChanged($0)
                self?.recorder?.setPausedAtBreakpoint($0)
            },
            resume: { [weak self] in self?.executeContinuation($0) },
            fail: { [weak self] reason in
                let code: HTTPLocalFailureCode = reason == .expired ? .breakpointTimeout : .breakpointCancelled
                self?.fail(status: reason == .expired ? .gatewayTimeout : .badGateway, code: code, message: HTTPLocalFailureText.breakpoint(code))
            })
        bodyGate = gate
        do {
            if try pause(gate, ticket) {
                if direction == .response { lease?.setResponseReading(gate.canRead) }
                if let id = recorder?.id {
                    let store = connection.environment.recording.store
                    let ok = flowRemovalRegistered ? (store.flow(id) != nil) : {
                        flowRemovalRegistered = true
                        return store.registerFlowRemoval(flowID: id) { [weak coordinator] in coordinator?.revoke(flowIDs: [id], reason: .cancelled) }
                    }()
                    if !ok { coordinator.revoke(flowIDs: [id], reason: .cancelled) }
                }
                return true
            }
            bodyGate = nil
            onBypass()
            return false
        } catch let mutation as HTTPMutationError {
            gate.abandon()
            throw ExchangeRuleFailure.rejected(mutation)
        } catch let failure as ExchangeRuleFailure {
            gate.abandon()
            throw failure
        } catch let error as OwnedFileError {
            gate.abandon()
            failBody(error, direction: direction)
            return false
        } catch {
            gate.abandon()
            fail(status: .serviceUnavailable, code: .breakpointCapacity, message: HTTPLocalFailureText.breakpoint(.breakpointCapacity))
            return false
        }
    }
    private func startRewrite(
        direction: HTTPMessageDirection, steps: [BodyRewriteStep], effective: HTTPMessageHead,
        expected: Int64?, sourceVersion: HTTPWireVersion, expectations: [String] = [], onDone: @escaping () -> Void
    ) -> Bool {
        guard rules != nil else { return false }
        if self[direction].transfer?.isPrefix == true {
            recordSkippedRewrite(steps, code: .bodySkippedTooLarge, direction: direction)
            return false
        }
        guard let io = bodyIO else {
            recordSkippedRewrite(steps, code: .bodySkippedUnavailable, direction: direction)
            return false
        }
        let generation = attempt
        do {
            let rewriter = try ExchangeBodyRewriter(
                loop: loop, io: io, limits: io.limits, cache: patternCache, direction: direction, steps: steps,
                effectiveHead: effective, expectedLength: expected, sourceVersion: sourceVersion, collected: self[direction].peekSource,
                changed: { [weak self] in self?.collectionChanged() },
                completed: { [weak self] completion in
                    guard let self, !self.terminal, self.attempt == generation, let rules = self.rules else { return completion.continuation.source.cancel() }
                    if (self.bodyGate as? ExchangeBodyRewriter)?.direction == direction { self.bodyGate = nil }
                    self.acceptBody(completion.continuation, direction: direction)
                    rules.recordBodyRewriteOutcomes(completion.outcomes, direction: direction)
                    self.recordRuleProvenanceIfChanged(rules.provenance)
                    onDone()
                },
                failed: { [weak self] failure, outcomes in
                    guard let self, !self.terminal, self.attempt == generation else { return }
                    if let rules = self.rules {
                        rules.recordBodyRewriteOutcomes(outcomes, direction: direction)
                        self.recordRuleProvenanceIfChanged(rules.provenance)
                    }
                    let (code, status): (HTTPLocalFailureCode, HTTPResponseStatus) = switch failure {
                    case .tooLarge: (.rewriteBodyTooLarge, direction == .request ? .payloadTooLarge : .badGateway)
                    case .timedOut: (.rewriteBodyTimeout, .gatewayTimeout)
                    case .unavailable, .cancelled: (.rewriteBodyUnavailable, .badGateway)
                    }
                    self.fail(status: status, code: code, message: HTTPLocalFailureText.rewrite(code, limitMiB: self.rewriteLimits.rewriteBodyBytes / 1_048_576))
                })
            self[direction].peekSource = nil
            activateGate(rewriter, direction: direction, expectations: expectations)
            return true
        } catch BodyRewriteFailure.tooLarge {
            recordSkippedRewrite(steps, code: .bodySkippedTooLarge, direction: direction)
            return false
        } catch {
            recordSkippedRewrite(steps, code: .bodySkippedUnavailable, direction: direction)
            return false
        }
    }
    private func recordSkippedRewrite(_ steps: [BodyRewriteStep], code: RuleOutcomeCode, direction: HTTPMessageDirection) {
        guard let rules else { return }
        rules.recordBodyRewriteOutcomes(steps.map { .init(ruleID: $0.ruleID, code: code, actionIndex: $0.actionIndex) }, direction: direction)
        if direction == .response { recordRuleProvenanceIfChanged(rules.provenance) }
    }
    private func executeContinuation(_ continuation: ExchangeRuleContinuation) {
        loop.preconditionInEventLoop()
        guard let rules, !terminal else { return }
        switch continuation {
        case .local(let action):
            guard let assets = connection.environment.assets else { return failRule(ExchangeRuleFailure.unsupported("mapLocal")) }
            startLocal(LocalResponseSource(action: action, assets: assets), generatedID: action.assetID)
        case .localDirectory(let route): startDirectoryResponse(route)
        case .generated(let response): startLocal(LocalResponseSource(generated: response))
        case .close(let mode, let ruleName):
            if claimLocalResponse() { cancel(reason: HTTPLocalFailureText.ruleClosed(ruleName: ruleName), closing: mode) }
        case .network(.response, _): preconditionFailure("request continuation requires request head")
        case .network(.request(let effective, let fields), _):
            let remapped = effective != rules.originalTarget
            var head = requestHead
            (head.method, head.uri, head.headers) = (HTTPMethod(rawValue: effective.method), effective.pathAndQuery, HTTPHeaders(fields: fields))
            var decision = HTTPRequestDecision(head: head, target: remapped ? EffectiveRequestRoute.requestTarget(effective) : target)
            adoptPeeked(.request(effective, headers: fields), direction: .request)
            (decision.allowsReplay, decision.scheme, decision.remapped) = (reqSide.transfer == nil, effective.scheme, remapped)
            decision.finalResponseStage = { [weak self] head, resume in try self?.applyResponseRules(head, isLocal: false, resume: resume) }
            execute(decision)
        }
    }
    private func applyResponseRules(
        _ original: HTTPResponseHead, isLocal: Bool, decided: Result<ResponseRuleDecision, Error>? = nil, resume: @escaping (HTTPResponseHead) -> Void
    ) throws {
        guard let rules else { return resume(original) }
        if responseReplaced {
            localCollectionBodyAllowed = HTTPMessageTranslation.responseBodyAllowed(requestMethod: requestHead.method, status: original.status)
            return resume(original)
        }
        if decided == nil, startResponseOffLoop(original, isLocal: isLocal, resume: resume) { return }
        defer { recordRuleProvenanceIfChanged(rules.provenance) }
        let head = HTTPMessageHead.response(status: Int(original.status.code), reason: original.status.reasonPhrase, headers: original.headers.fields)
        let response = try decided?.get() ?? rules.prepareResponse(head, isLocalResponse: isLocal, limits: rewriteLimits)
        if let pendingPeek = resSide.deferredTapPeek {
            resSide.deferredTapPeek = nil
            handleTapSettled(pendingPeek, direction: .response)
        }
        if bodyGate is ExchangeBodyPeeker { bodyGate = nil }
        if !response.recordedRequestActions.isEmpty {
            recorder?.applyRecordedRequestActions(response.recordedRequestActions, allowance: rules.allowance, cache: patternCache, limits: rewriteLimits)
        }
        let generation = attempt
        if response.delayMilliseconds > 0, !resSide.delayStarted, !terminal {
            lease?.setResponseReading(false)
            return resSide.armDelay(ms: response.delayMilliseconds, on: loop) { [weak self] in
                guard let self, !self.terminal, self.attempt == generation, self.responseStaging, let rules = self.rules else { return }
                self.resSide.cancelDelay()
                defer { self.recordRuleProvenanceIfChanged(rules.provenance) }
                do { try self.continueResponseRules(response, original: original, head: head, isLocal: isLocal, resume: resume) }
                catch { self.failRule(error, defaultCode: .responseUntranslatable) }
            }
        }
        try continueResponseRules(response, original: original, head: head, isLocal: isLocal, resume: resume)
    }
    private func continueResponseRules(
        _ response: ResponseRuleDecision, original: HTTPResponseHead, head: HTTPMessageHead,
        isLocal: Bool, resume: @escaping (HTTPResponseHead) -> Void
    ) throws {
        guard let rules else { return resume(original) }
        if let replacement = response.replacement {
            func discardOrigin() -> Bool {
                guard !terminal else { return false }
                (responseReplaced, responseReadBatch) = (true, false)
                recorder?.discardOriginResponse()
                resSide.releasePeek()
                if resSide.transfer?.isPrefix == true {
                    resSide.transfer?.release()
                    resSide.transfer = nil
                }
                resSide.releaseTap()
                return true
            }
            switch replacement.kind {
            case .close(let mode): cancel(reason: HTTPLocalFailureText.ruleClosed(ruleName: rules.ruleName(of: replacement.ruleID)), closing: mode)
            case .generated(let generated): if discardOrigin() { startLocal(LocalResponseSource(generated: generated)) }
            case .file(let action):
                guard discardOrigin() else { return }
                guard let assets = connection.environment.assets else { return failRule(ExchangeRuleFailure.unsupported("mapLocal")) }
                startLocal(LocalResponseSource(action: action, assets: assets), generatedID: action.assetID)
            }
            return
        }
        let wrappedResume: (HTTPResponseHead) -> Void = resSide.peekSource == nil ? resume : { [weak self] staged in
            self?.adoptPeeked(response.effectiveHead, direction: .response)
            resume(staged)
        }
        var staged = original
        staged.headers = HTTPHeaders(fields: response.effectiveHead.headers)
        if let code = response.statusRewrite {
            staged.status = response.statusReason.map { .custom(code: UInt(code), reasonPhrase: $0) } ?? HTTPResponseStatus(statusCode: code)
        }
        if isLocal { localCollectionBodyAllowed = HTTPMessageTranslation.responseBodyAllowed(requestMethod: requestHead.method, status: staged.status) }
        guard let mode = response.breakpoint else {
            if response.bodyRewrites.isEmpty { return wrappedResume(staged) }
            let allowed = HTTPMessageTranslation.responseBodyAllowed(requestMethod: effectiveRequestMethod ?? requestHead.method, status: original.status)
            let expected: Int64? = allowed ? original.headers.first(name: "content-length").flatMap(Int64.init) : 0
            if !startRewrite(direction: .response, steps: response.bodyRewrites, effective: response.effectiveHead, expected: expected,
                             sourceVersion: HTTPWireVersion(original.version) ?? .http1_1, onDone: { wrappedResume(staged) }) { wrappedResume(staged) }
            return
        }
        guard let coordinator = connection.environment.breakpoints else { throw ExchangeRuleFailure.unsupported("responseBreakpoint") }
        _ = try installBreakpointGate(
            coordinator: coordinator, direction: .response, mode: mode, routeKind: isLocal ? .local : .network,
            originalHead: head, effectiveHead: response.effectiveHead, matches: response.matches,
            sourceVersion: HTTPWireVersion(original.version) ?? .http1_1, requestMethod: (effectiveRequestMethod ?? requestHead.method).rawValue,
            pause: { try $0.pauseResponse(ticket: $1, head: staged, resume: wrappedResume) }, onBypass: { wrappedResume(staged) })
    }
    private func dropBodyGate() {
        if let rewriter = bodyGate as? ExchangeBodyRewriter, let direction = rewriter.direction, let rules {
            rules.recordBodyRewriteOutcomes(rewriter.steps.map { .init(ruleID: $0.ruleID, code: .bodySkippedAborted, actionIndex: $0.actionIndex) }, direction: direction)
            recordRuleProvenanceIfChanged(rules.provenance)
        }
        bodyGate?.abandon()
        bodyGate = nil
    }
    private func recordRuleProvenanceIfChanged(_ provenance: FlowProvenance) {
        if let rules { recorder?.apply(rules.drainAnnotations()) }
        guard let matches = provenance.ruleMatches, matches.total > 0 || !matches.outcomes.isEmpty,
              provenance != lastRecordedRuleProvenance, let recorder else { return }
        recorder.setProvenance(provenance)
        lastRecordedRuleProvenance = provenance
    }

    private func startPeek(
        direction: HTTPMessageDirection, headers: HTTPHeaders, version: HTTPWireVersion, noBody: Bool,
        assessment: BodyNeedAssessment, onResult: @escaping (BodyPeek) -> Void
    ) -> Bool {
        guard let rules else { return false }
        let limits = rewriteLimits
        switch BodyPeekRules.classify(headers: headers.fields, knownLength: nil, isHeadOrNoBody: noBody, limits: limits) {
        case .empty:
            onResult(.empty)
            return true
        case .skip(let code):
            onResult(.skipped(code))
            return true
        case .collect: break
        }
        let plan = rules.snapshot.bodyMatchPlan(for: direction)
        if !assessment.requiresPreForwardHold && !assessment.needsMaterializedText {
            if self[direction].tap == nil {
                let generation = attempt
                self[direction].tap = StreamingBodyTap(
                    loop: loop, budgets: connection.environment.bodyRuntime?.budgets, headers: headers.fields, plan: plan,
                    limits: limits, cache: patternCache, allowEarlyExit: assessment.allowsEarlyDecision,
                    onSettled: { [weak self] peek in if let self, self.attempt == generation { self.handleTapSettled(peek, direction: direction) } })
            }
            return false
        }
        let hasConsumer = rules.snapshot.evaluationOrder.contains { rule in
            !rule.actions.isEmpty && !rule.actions.allSatisfy({ $0.kind.isConnectOnly }) && rule.actions.contains {
                switch $0.kind {
                case .breakpoint(let side, _), .rewriteBody(let side, _): side == direction
                default: false
                }
            }
        }
        if !collectPeek(direction: direction, headers: headers, version: version, plan: plan, limits: limits,
                        materialize: assessment.needsMaterializedText, allowEarly: assessment.allowsEarlyDecision && !hasConsumer, onPeek: onResult) {
            onResult(.skipped(.bodySkippedUnavailable))
        }
        return true
    }
    private func startRequestPeek() -> Bool {
        guard let rules, !terminal, !upgrade, !reqSide.peekStarted, rules.snapshot.requirements.requestBody else { return false }
        if case .block = trafficAdmission.action { return false }
        loop.preconditionInEventLoop()
        let assessment = rules.assessRequestBodyNeed(cache: patternCache)
        guard assessment.needsBody else { return false }
        let wire = requestHead.headers, version = HTTPWireVersion(requestHead.version) ?? .http1_1
        (reqSide.peekStarted, reqSide.peekVersion) = (true, version)
        let noBody = version == .http2 ? requestInitialEndStream : !(wire.contains(name: "transfer-encoding") || wire.contains(name: "content-length"))
        return startPeek(direction: .request, headers: wire, version: version, noBody: noBody, assessment: assessment) { [weak self] peek in
            guard let self, let rules = self.rules else { return }
            let recorder = self.recorder
            rules.prepareRequestOffLoop(peek: peek, limits: self.rewriteLimits, cache: self.patternCache, on: self.loop)
                .assumeIsolated().whenComplete { [weak self] result in
                    guard let self, !self.terminal else { return recorder?.releasePublication() ?? () }
                    self.execute(decided: result)
                }
        }
    }
    private func startResponseOffLoop(_ original: HTTPResponseHead, isLocal: Bool, resume: @escaping (HTTPResponseHead) -> Void) -> Bool {
        guard let rules, !terminal else { return false }
        let head = HTTPMessageHead.response(status: Int(original.status.code), reason: original.status.reasonPhrase, headers: original.headers.fields)
        let assessment: BodyNeedAssessment = (rules.snapshot.requirements.responseBody && !upgrade && original.status != .switchingProtocols)
            ? rules.assessResponseBodyNeed(head, cache: patternCache) : .none
        let needsOffLoopForRequestBody: Bool = if reqSide.peekStarted, let body = rules.requestDecision?.carry?.requestBody {
            switch body {
            case .text, .readOnlyText, .empty: true
            case .notCollected, .evaluated, .skipped: false
            }
        } else { false }
        guard assessment.needsBody || needsOffLoopForRequestBody else { return false }
        resSide.peekStarted = assessment.needsBody
        let generation = attempt
        let eval: (BodyPeek) -> Void = { [weak self] peek in
            guard let self, let rules = self.rules else { return }
            self.lease?.setResponseReading(false)
            rules.prepareResponseOffLoop(head, isLocalResponse: isLocal, limits: self.rewriteLimits, cache: self.patternCache, responseBody: peek, on: self.loop)
                .assumeIsolated().whenComplete { [weak self] result in
                    guard let self, !self.terminal, self.attempt == generation, self.responseStaging else { return }
                    do { try self.applyResponseRules(original, isLocal: isLocal, decided: result, resume: resume) }
                    catch { self.failRule(error, defaultCode: .responseUntranslatable) }
                }
        }
        guard assessment.needsBody else {
            eval(.notCollected)
            return true
        }
        let noBody = !HTTPMessageTranslation.responseBodyAllowed(requestMethod: effectiveRequestMethod ?? requestHead.method, status: original.status)
        let held = startPeek(direction: .response, headers: original.headers, version: HTTPWireVersion(original.version) ?? .http1_1, noBody: noBody, assessment: assessment, onResult: eval)
        if !held && needsOffLoopForRequestBody {
            eval(.notCollected)
            return true
        }
        return held
    }
    private func collectPeek(
        direction: HTTPMessageDirection, headers: HTTPHeaders, version: HTTPWireVersion, plan: BodyMatchPlan,
        limits: RulesLimits, materialize: Bool, allowEarly: Bool, onPeek: @escaping (BodyPeek) -> Void
    ) -> Bool {
        let expectations = direction == .request ? headers["expect"] : []
        guard (direction == .response || Self.expect100ContinueOnly(expectations)), let io = bodyIO else { return false }
        let expected: Int64? = !headers.contains(name: "transfer-encoding")
            ? headers.first(name: "content-length").flatMap { Int64($0.trimmingCharacters(in: .whitespaces)) }.flatMap { $0 >= 0 ? $0 : nil } : nil
        let generation = attempt
        self[direction].peekVersion = version
        do {
            let peeker = try ExchangeBodyPeeker(
                loop: loop, io: io, limits: limits, expectedLength: expected,
                headers: headers.fields, direction: direction, plan: plan, cache: patternCache,
                materializeWithinRewriteCap: materialize, allowEarlyExit: allowEarly,
                changed: { [weak self] in self?.collectionChanged() },
                completed: { [weak self] completion in
                    guard let self, !self.terminal, self.attempt == generation else {
                        switch completion {
                        case .complete(let source, _): source.cancel()
                        case .prefix(let source, _, _): source?.cancel()
                        }
                        if direction == .request { self?.recorder?.releasePublication() }
                        return
                    }
                    switch completion {
                    case .complete(let source, let peek):
                        if direction == .request, self.bodyGate is ExchangeBodyPeeker { self.bodyGate = nil }
                        self[direction].peekSource = source
                        onPeek(peek)
                    case .prefix(let source, let tail, let peek):
                        if self.bodyGate is ExchangeBodyPeeker { self.bodyGate = nil }
                        if source != nil || !tail.isEmpty {
                            let ended = tail.contains { if case .end = $0 { true } else { false } }
                            self[direction].transfer = BodyTransfer(kind: .prefix(source: source, tail: tail, ended: ended))
                        }
                        if direction == .request { self.updateReading() }
                        onPeek(peek)
                    }
                },
                failed: { [weak self] failure in
                    guard let self, !self.terminal, self.attempt == generation else { return }
                    let taken = (self.bodyGate as? ExchangeBodyPeeker)?.received ?? 0
                    if direction == .request, self.bodyGate is ExchangeBodyPeeker { self.bodyGate = nil }
                    guard taken == 0 else {
                        let code: HTTPLocalFailureCode = switch (direction, failure == .timedOut) {
                        case (.request, true): .peekBodyTimeout
                        case (.request, false): .peekBodyUnavailable
                        case (.response, true): .peekResponseBodyTimeout
                        case (.response, false): .peekResponseBodyUnavailable
                        }
                        self.fail(status: failure == .timedOut ? .gatewayTimeout : .badGateway, code: code, message: HTTPLocalFailureText.peek(code))
                        if direction == .request { self.recorder?.releasePublication() }
                        return
                    }
                    if self.bodyGate is ExchangeBodyPeeker { self.bodyGate = nil }
                    if direction == .request { self.updateReading() }
                    onPeek(.skipped(.bodySkippedUnavailable))
                })
            activateGate(peeker, direction: direction, expectations: expectations)
            return true
        } catch { return false }
    }
    private func handleTapSettled(_ peek: BodyPeek, direction: HTTPMessageDirection) {
        self[direction].tap = nil
        guard !terminal, let rules else { return tryFinishPendingCompletion() }
        guard (direction == .request ? rules.requestDecision != nil : rules.responseDecision != nil) else {
            self[direction].deferredTapPeek = peek
            return
        }
        pendingDeferredEvaluations += 1
        let future = direction == .request
            ? rules.applyDeferredRequestBody(peek, limits: rewriteLimits, cache: patternCache, on: loop)
            : rules.applyDeferredResponseBody(peek, limits: rewriteLimits, cache: patternCache, on: loop)
        future.assumeIsolated().whenComplete { [weak self] _ in
            guard let self else { return }
            self.pendingDeferredEvaluations -= 1
            if !self.terminal, let rules = self.rules { self.recordRuleProvenanceIfChanged(rules.provenance) }
            self.tryFinishPendingCompletion()
        }
    }
    private func hasPendingTapWork(includeRequestTap: Bool) -> Bool {
        pendingDeferredEvaluations > 0 || (resSide.tap?.isSettled == false) || (includeRequestTap && reqSide.tap?.isSettled == false)
    }
    private func adoptPeeked(_ head: HTTPMessageHead, direction: HTTPMessageDirection) {
        guard let source = self[direction].peekSource else { return }
        self[direction].peekSource = nil
        guard !terminal, self[direction].transfer?.isExact != true else { return source.cancel() }
        let descriptor = HTTPBodyDescriptor(length: source.size, complete: true, changed: false, trailers: source.trailers)
        acceptBody(.init(source: source, original: head, descriptor: descriptor, bytesChanged: false, version: self[direction].peekVersion), direction: direction)
    }
    private func readExactChunk(
        _ source: ExactBodySource, offset: Int64, maxBytes: Int, budgetBytes: Int64, direction: HTTPMessageDirection,
        storeTask: (Task<Void, Never>) -> Void, isCurrent: @escaping () -> Bool, onData: @escaping (Data, OwnedFileReservation) -> Void
    ) {
        guard let io = bodyIO else { return failBody(OwnedFileError(.cancelled), direction: direction) }
        let charge: OwnedFileReservation
        do { charge = try io.budgets.reserve(category: .io, bytes: budgetBytes) } catch { return failBody(error, direction: direction) }
        storeTask(runTask({ try await source.read(offset: offset, maxBytes: maxBytes) }) { [weak self] result in
            guard let self, isCurrent() else {
                charge.release()
                return source.cancel()
            }
            switch result {
            case .failure(let error):
                charge.release()
                self.failBody(error, direction: direction)
            case .success(let data) where data.isEmpty:
                charge.release()
                self.failBody(OwnedFileError(.shortRead), direction: direction)
            case .success(let data): onData(data, charge)
            }
        })
    }
    private func feedPeeked(to gate: any ExchangeBodyGate) {
        guard let direction = gate.direction, gate.isCollecting, !gate.receivedEnd, gate.canRead,
              self[direction].peekFeeding == nil, let source = self[direction].peekSource, let io = bodyIO else { return }
        let offset = self[direction].peekFed
        guard offset < source.size else {
            self[direction].peekSource = nil
            gate.finishBody(trailers: source.trailers)
            return source.cancel()
        }
        let count = min(65_536, max(1, io.limits.ioChunkBytes), Int(source.size - offset))
        readExactChunk(
            source, offset: offset, maxBytes: count, budgetBytes: Int64(count), direction: direction,
            storeTask: { self[direction].peekFeeding = $0 },
            isCurrent: { [weak self] in
                guard let self, self[direction].peekFeeding != nil, self[direction].peekSource != nil else { return false }
                self[direction].peekFeeding = nil
                return self.bodyGate?.direction == direction && self.bodyGate?.isCollecting == true
            },
            onData: { [weak self] data, charge in
                defer { charge.release() }
                guard let self, let gate = self.bodyGate, gate.direction == direction, gate.isCollecting else { return }
                self[direction].peekFed += Int64(data.count)
                gate.append(ByteBuffer(bytes: data))
            })
    }

    private func execute(_ original: HTTPRequestDecision) {
        loop.preconditionInEventLoop()
        precondition(route == nil && effectiveTarget == nil, "exchange executes once")
        var decision = original
        (effectiveTarget, effectiveRequestMethod) = (decision.target, decision.head.method)
        let resolvedScheme = decision.scheme ?? scheme
        do {
            if trafficAdmission.appliesNoCaching { try applyNoCaching(to: &decision) }
            route = try EffectiveRequestRoute.resolve(
                decision.target, scheme: resolvedScheme, upgrade: upgrade,
                remapped: decision.remapped || policy.rejectsListener, listeners: connection.environment.listeners, http1Only: policy.http1Only)
        } catch { return failRule(error) }
        finalResponseStage = decision.finalResponseStage
        guard !terminal, forwardsRequest else { return }
        if decision.remapped { recorder?.setUpstreamOrigin(scheme: resolvedScheme, host: decision.target.host, port: decision.target.port) }
        if decision.allowsReplay, !localContinueSent, policy.retry == .existingProxyPolicy {
            var buf = RequestReplayBuffer(head: decision.head)
            for part in pending { buf.append(part) }
            replay = buf
        }
        appendPending(.head(decision.head))
        guard !terminal, forwardsRequest else { return }
        pending.insert(pending.removeLast(), at: 0)
        acquire(forceFresh: false)
    }
    private func applyNoCaching(to decision: inout HTTPRequestDecision) throws {
        let upgradeCandidate = HTTPMutationValidator.isUpgradeCandidate(decision.head.headers.fields)
        guard !upgradeCandidate else { return }
        func apply(_ fields: [HeaderField], _ direction: HTTPMessageDirection, status: Int? = nil) throws -> HTTPHeaders {
            do { return HTTPHeaders(fields: try NoCaching.apply(fields, direction: direction, status: status, upgradeCandidate: upgradeCandidate)) }
            catch let error as HTTPMutationError { throw ExchangeRuleFailure.rejected(error) }
        }
        decision.head.headers = try apply(decision.head.headers.fields, .request)
        let inner = decision.finalResponseStage
        decision.finalResponseStage = { head, resume in
            var edited = head
            edited.headers = try apply(head.headers.fields, .response, status: Int(head.status.code))
            try inner(edited, resume)
        }
        recorder?.mergeTools { $0.noCaching = true }
    }
    private func routeRequestPart(_ part: HTTPClientRequestPart) {
        if let gate = bodyGate, gate.direction == .request, gate.isCollecting {
            switch part {
            case .body(.byteBuffer(let bytes)): gate.append(bytes)
            case .end(let trailers): gate.finishBody(trailers: trailers?.fields ?? [])
            default: break
            }
        } else if reqSide.transfer?.isPrefix == true {
            switch part {
            case .body(.byteBuffer(let bytes)) where bytes.readableBytes > 0: reqSide.transfer?.appendTail(.body(ByteBuffer(bytes: bytes.readableBytesView)))
            case .end(let trailers): reqSide.transfer?.appendTail(.end(trailers?.fields ?? []))
            default: break
            }
        } else if forwardsRequest { send(part) }
    }
    private func routeResponsePart(_ part: HTTPClientResponsePart, allowGate: Bool, finishTap: Bool) {
        let collecting = allowGate && bodyGate?.direction == .response && bodyGate?.isCollecting == true
        if collecting || resSide.transfer?.isPrefix == true {
            switch part {
            case .body(let bytes):
                if collecting { bodyGate?.append(bytes) }
                else if bytes.readableBytes > 0 { resSide.transfer?.appendTail(.body(ByteBuffer(bytes: bytes.readableBytesView))) }
            case .end(let trailers):
                let fields = trailers?.fields ?? []
                collectedResponseTrailers = trailers
                recorder?.finishOriginalResponse(trailers: fields)
                if finishTap { resSide.tap?.finish() }
                if collecting { bodyGate?.finishBody(trailers: fields) } else { resSide.transfer?.appendTail(.end(fields)) }
            case .head: failBody(OwnedFileError(.lengthMismatch), direction: .response)
            }
            return
        }
        if finishTap, case .end = part { resSide.tap?.finish() }
        if responseStaging { appendResponsePending(part) } else if let lease { deliverResponse(part, lease: lease) }
    }
    func receiveRequest(_ part: HTTPServerRequestPart) {
        guard !terminal else { return }
        switch part {
        case .head: assertionFailure("request head already supplied")
        case .body(let buffer):
            recorder?.recordRequestBody(buffer)
            if requestTapFedPending { reqSide.tap?.tap(buffer) }
            routeRequestPart(.body(.byteBuffer(buffer)))
        case .end(let trailers):
            guard !requestComplete else { return }
            requestComplete = true
            recorder?.finishRequest(trailers: trailers)
            if requestTapFedPending { reqSide.tap?.finish() }
            routeRequestPart(.end(trailers))
            finishIfDone()
        }
        updateReading()
    }
    func requestReadStarted() { requestReadBatch = true }
    func requestReadComplete() {
        requestReadBatch = false
        lease?.flush()
    }
    func responseReadStarted() { responseReadBatch = true }
    func responseReadComplete() {
        responseReadBatch = false
        downstream.flush()
    }
    private func acquire(forceFresh: Bool) {
        guard !terminal, forwardsRequest, let route else { return }
        let generation = attempt
        let acq = connection.upstreamPool.acquire(route: route, forceFresh: forceFresh, responseSink: AttemptSink(exchange: self, attempt: generation))
        acquisition = acq
        acq.futureResult.assumeIsolated().whenComplete { [weak self] result in
            guard let self, !self.terminal, self.attempt == generation else {
                if case .success(let lease) = result { lease.release(reusable: false) }
                return
            }
            self.acquisition = nil
            switch result {
            case .success(let lease):
                self.lease = lease
                lease.setResponseReading(self.downstream.isWritable)
                self.sendPending()
                self.updateReading()
            case .failure(let error): self.upstreamClosed(error: error, attempt: generation)
            }
        }
    }
    private func send(_ part: HTTPClientRequestPart) {
        if uploadDiscardedByOrigin { return }
        replay?.append(part)
        if let lease, connection.forwardingAllowed {
            write(part, lease: lease)
            if !requestReadBatch || part.isEnd { lease.flush() }
        } else { appendPending(part) }
    }
    private func reservePending(_ count: Int, dir: HTTPMessageDirection) -> Bool {
        guard count <= connection.limits.pendingBytesPerExchange - (reqSide.pendingBytes + resSide.pendingBytes),
              connection.reservePendingBytes(count) else {
            let reason = UpstreamConnector.describe(HTTPTransportError.pendingBytesExceeded)
            fail(status: .badGateway, code: .pendingBytesExceeded,
                 message: HTTPLocalFailureText.unreachable(authority: (effectiveTarget ?? target).authority, reason: reason), reason: reason)
            return false
        }
        self[dir].pendingBytes += count
        return true
    }
    private func clearPending(_ dir: HTTPMessageDirection) {
        if dir == .request { pending.removeAll() } else {
            responsePending.removeAll()
            responseEndQueued = false
        }
        connection.releasePendingBytes(self[dir].pendingBytes)
        self[dir].pendingBytes = 0
    }
    private func appendPending(_ part: HTTPClientRequestPart) {
        let count: Int
        var owned = part
        switch part {
        case .head(let head): count = head.uri.utf8.count + head.method.rawValue.utf8.count + head.headers.estimatedBytes
        case .body(.byteBuffer(let buffer)):
            count = buffer.readableBytes
            if count == 0 { return }
            owned = .body(.byteBuffer(ByteBuffer(bytes: buffer.readableBytesView)))
        case .body(.fileRegion(let region)): count = region.readableBytes
        case .end(let trailers): count = trailers?.estimatedBytes ?? 0
        }
        guard reservePending(count, dir: .request) else { return }
        pending.append(owned)
    }
    private func sendPending() {
        guard !terminal, connection.forwardingAllowed, let lease else { return }
        if !pending.isEmpty {
            let parts = pending
            clearPending(.request)
            for part in parts {
                guard !terminal, self.lease === lease else { return }
                write(part, lease: lease)
            }
            if !requestReadBatch || parts.contains(where: \.isEnd) { lease.flush() }
        }
        pumpTransfer(direction: .request)
    }
    @discardableResult
    private func write(_ part: HTTPClientRequestPart, lease: UpstreamLease) -> EventLoopFuture<Void> {
        let translated: HTTPClientRequestPart
        do {
            switch part {
            case .head(let head):
                guard let source = HTTPWireVersion(head.version) else { throw HTTPTranslationError.invalidFraming }
                let destination = lease.version == .http2 ? .http2 : (source == .http2 ? lease.version : source)
                guard let effectiveTarget else { preconditionFailure("request written before execute") }
                let edited = HTTPMessageHead.request(.init(scheme: route?.scheme ?? scheme, host: effectiveTarget.host, port: effectiveTarget.port,
                                                           method: head.method.rawValue, pathAndQuery: head.uri), headers: head.headers.fields)
                let plan = try planExactBody(.request, edited: edited, destination: destination, requestMethod: head.method.rawValue)
                var out = try HTTPMessageTranslation.request(head, target: effectiveTarget, source: source, destination: destination, endStream: requestInitialEndStream, framingPlan: plan)
                if localContinueSent { out.headers.remove(name: "expect") }
                upstreamRequestDestination = destination
                requestIsChunked = try HTTPMessageTranslation.transferCodings(out.headers).last == "chunked"
                translated = .head(out)
            case .body: translated = part
            case .end(let fields):
                let dest = upstreamRequestDestination ?? lease.version
                translated = .end(try fields.flatMap { try HTTPMessageTranslation.trailers($0, destination: dest, bodyAllowed: dest == .http2 || requestIsChunked) })
            }
        } catch {
            fail(status: .badGateway, code: .requestUntranslatable, message: UpstreamConnector.describe(error))
            return loop.makeFailedFuture(error)
        }
        let generation = attempt, version = upstreamRequestDestination, recorder = self.recorder, stream = reqSide.transfer?.exactStream
        let result = lease.write(translated)
        result.assumeIsolated().whenComplete { [weak self, weak lease] outcome in
            if (self?.attempt ?? generation) == generation {
                let ok: Bool = if case .success = outcome { true } else { false }
                recorder?.recordUpstreamWrite(translated, version: version, streamID: lease?.streamID.map { Int($0) }, succeeded: ok, bodyStream: stream)
                if ok, case .head = translated { self?.upstreamRequestSubmitted = true }
            }
            guard let self, case .failure(let error) = outcome, let lease, !self.terminal, !self.responseComplete,
                  self.attempt == generation, self.lease === lease else { return }
            if isCleanUpstreamStreamClose(error) { self.uploadDiscardedByOrigin = true } else { lease.cancel(error: error) }
        }
        return result
    }
    private func writeDownstream(_ part: HTTPServerResponsePart, bodyStream: UUID? = nil, records: Bool = true) -> EventLoopFuture<Void> {
        guard !terminal else { return loop.makeFailedFuture(HTTPTransportError.closed) }
        pendingDownstreamWrites += 1
        let generation = attempt, result = downstream.write(part), recorder = records ? self.recorder : nil
        result.assumeIsolated().whenComplete { [weak self] outcome in
            if let recorder {
                let ok: Bool = if case .success = outcome { true } else { false }
                recorder.recordDownstreamWrite(part, bodyStream: bodyStream, succeeded: ok)
            }
            guard let self else { return }
            self.pendingDownstreamWrites -= 1
            guard !self.terminal, self.attempt == generation else { return }
            switch outcome {
            case .failure(let error): self.cancel(reason: UpstreamConnector.describe(error))
            case .success: self.completeDeliveredResponse()
            }
        }
        if !responseReadBatch || part.isEnd || !requestComplete { downstream.flush() }
        return result
    }
    private func sendLocalContinue() {
        loop.preconditionInEventLoop()
        guard !terminal, !localContinueSent else { return }
        (localContinueSent, anyResponseHead, replay) = (true, true, nil)
        lastClientWrite = writeDownstream(.head(.init(version: downstream.version == .http2 ? .http2 : requestHead.version, status: .continue)), records: false)
        downstream.flush()
    }
    fileprivate func receiveResponse(_ part: HTTPClientResponsePart, attempt: Int) {
        guard !terminal, self.attempt == attempt, !responseComplete, lease != nil else { return }
        if case .body(let buffer) = part {
            recorder?.recordResponseBody(buffer)
            resSide.tap?.tap(buffer)
        }
        routeResponsePart(part, allowGate: responseStaging, finishTap: true)
    }
    private func deliverResponse(_ part: HTTPClientResponsePart, lease: UpstreamLease) {
        switch part {
        case .head(let upstreamHead):
            (anyResponseHead, replay) = (true, nil)
            let interim = (100..<200).contains(upstreamHead.status.code) && upstreamHead.status != .switchingProtocols
            let endStream = lease.responseHeaders?.endStream ?? false
            if interim {
                if !localContinueSent || upstreamHead.status != .continue {
                    writeResponseHead(upstreamHead, original: upstreamHead, interim: true, endStream: endStream, lease: lease)
                }
                return
            }
            recorder?.recordResponseHead(upstreamHead, streamID: lease.streamID.map { Int($0) })
            recorder?.setConnectionInfo(factsState.record(lease))
            (upstreamFinalHeadReceived, responseStaging) = (true, true)
            let generation = attempt
            do {
                try finalResponseStage(upstreamHead) { [weak self] staged in
                    guard let self, !self.terminal, self.attempt == generation, self.responseStaging else { return }
                    self.responseStaging = false
                    self.writeResponseHead(staged, original: upstreamHead, interim: false, endStream: endStream, lease: lease)
                    if self.resSide.transfer != nil { self.pumpTransfer(direction: .response) }
                    else {
                        let parts = self.responsePending
                        self.clearPending(.response)
                        for p in parts {
                            guard !self.terminal, let l = self.lease else { break }
                            self.deliverResponse(p, lease: l)
                        }
                    }
                    if !self.terminal { self.lease?.setResponseReading(self.resSide.transfer == nil && self.downstream.isWritable) }
                }
            } catch { failRule(error, defaultCode: .responseUntranslatable) }
        case .body(let buffer):
            if responseBodyAllowed { lastClientWrite = writeDownstream(.body(.byteBuffer(buffer)), bodyStream: recorder?.responseStream) }
            if !downstream.isWritable { lease.setResponseReading(false) }
        case .end(let trailers):
            if upgrading {
                downstream.flush()
                guard !terminal else { return }
                let pending = pendingWebSocket.take()
                let observation: ObservationHandle? = if let pending, let recorder, let coordinator = connection.environment.webSockets, downstream.supportsUpgrade {
                    pending.begin(flowID: recorder.id, coordinator: coordinator, eventLoop: loop)
                } else { nil }
                recorder?.complete(trailers: trailers, note: ProxyHandler.upgradeNote)
                self.lease = nil
                settle()
                return downstream.upgrade(lease: lease, observation: observation)
            }
            do {
                let dest = downstreamResponseDestination ?? downstream.version
                let fields = try trailers.flatMap { try HTTPMessageTranslation.trailers($0, destination: dest, bodyAllowed: responseBodyAllowed && (dest == .http2 || responseIsChunked)) }
                lastClientWrite = writeDownstream(.end(fields))
            } catch { return lease.cancel(error: error) }
            guard !terminal else { return }
            responseComplete = true
            if requestComplete {
                (responseAwaitingWrites, responseTrailers) = (true, trailers)
                completeDeliveredResponse()
            } else {
                (self.lease, replay, forwardsRequest) = (nil, nil, false)
                lease.release(reusable: false)
                clearPending(.request)
                resSide.tap?.finish()
                finishEarlyResponse(trailers: trailers, keepOpenForUpload: keepAlive)
            }
        }
    }
    private func translateResponseHead(
        _ head: HTTPResponseHead, source: HTTPWireVersion, destination: HTTPWireVersion, endStream: Bool, bodyLength: UInt64?, interim: Bool
    ) throws -> HTTPResponseHead {
        let plan = interim ? nil : try planExactBody(.response, edited: .response(status: Int(head.status.code), reason: head.status.reasonPhrase, headers: head.headers.fields),
                                                     destination: destination, requestMethod: requestHead.method.rawValue)
        return try HTTPMessageTranslation.response(head, requestMethod: requestHead.method, source: source, destination: destination, endStream: endStream, bodyLength: bodyLength, framingPlan: plan)
    }
    private func writeResponseHead(
        _ head: HTTPResponseHead, original upstreamHead: HTTPResponseHead, interim: Bool, endStream: Bool, lease: UpstreamLease
    ) {
        guard !terminal else { return }
        if !interim { if upstreamHead.status == .switchingProtocols { pendingWebSocket?.captureResponse(head) } else { pendingWebSocket = nil } }
        let translated: HTTPResponseHead
        do {
            guard let source = HTTPWireVersion(upstreamHead.version) else { throw HTTPTranslationError.invalidFraming }
            let dest: HTTPWireVersion = downstream.version == .http2 ? .http2
                : (requestHead.version == .http1_0 ? .http1_0 : (source == .http2 ? downstream.version : source))
            let reqMethod = effectiveRequestMethod ?? requestHead.method
            let synthesizeZero = !interim && !HTTPMessageTranslation.responseBodyAllowed(requestMethod: reqMethod, status: upstreamHead.status)
                && HTTPMessageTranslation.responseBodyAllowed(requestMethod: requestHead.method, status: head.status)
            translated = try translateResponseHead(head, source: source, destination: dest, endStream: endStream, bodyLength: synthesizeZero ? 0 : nil, interim: interim)
            if !interim {
                downstreamResponseDestination = dest
                responseBodyAllowed = HTTPMessageTranslation.responseBodyAllowed(requestMethod: requestHead.method, status: head.status)
                    && HTTPMessageTranslation.responseBodyAllowed(requestMethod: reqMethod, status: upstreamHead.status)
                responseIsChunked = try HTTPMessageTranslation.transferCodings(translated.headers).last == "chunked"
            }
        } catch { return fail(status: .badGateway, code: .responseUntranslatable, message: UpstreamConnector.describe(error)) }
        if interim {
            lastClientWrite = writeDownstream(.head(translated), records: false)
            return
        }
        if upstreamHead.status == .switchingProtocols { upgrading = true }
        else {
            keepAlive = keepAlive && (downstream.version == .http2 || translated.isKeepAlive)
            upstreamReusable = lease.channel.isActive && HTTPMessageTranslation.responseIsPersistent(upstreamHead, requestMethod: effectiveRequestMethod ?? requestHead.method)
        }
        lastClientWrite = writeDownstream(.head(translated), records: downstream.isAttached)
    }
    private func appendResponsePending(_ part: HTTPClientResponsePart) {
        guard !responseEndQueued else { return }
        let count: Int, stored: HTTPClientResponsePart
        switch part {
        case .head: return fail(status: .badGateway, code: .responseUntranslatable, message: UpstreamConnector.describe(HTTPTranslationError.invalidFraming))
        case .body(let buffer):
            guard buffer.readableBytes > 0 else { return }
            (count, stored) = (buffer.readableBytes, .body(ByteBuffer(bytes: buffer.readableBytesView)))
        case .end(let fields): (count, stored) = (max(1, fields?.estimatedBytes ?? 0), part)
        }
        guard reservePending(count, dir: .response) else { return }
        responsePending.append(stored)
        if case .end = part { responseEndQueued = true }
    }
    fileprivate func upstreamClosed(error: Error?, attempt: Int) {
        guard !terminal, self.attempt == attempt, !responseComplete else { return }
        if ((responseStaging && (responseEndQueued || bodyGate?.receivedEnd == true || resSide.peekSource != nil))
            || resSide.transfer?.prefixEnded == true), error == nil {
            upstreamReusable = false
            return
        }
        if responseStaging, bodyGate?.isCollecting == true { return failBody(error ?? OwnedFileError(.lengthMismatch), direction: .response) }
        if let selfTarget = error as? ProxySelfTargetError { return failRule(ExchangeRuleFailure.selfTarget(selfTarget.authority)) }
        let oldLease = lease
        lease = nil
        let (reason, tlsFailure): (String, Bool) = if error is TLSHandshakeTimeout { (ProxyHandler.upstreamHandshakeTimeout, true) }
        else if let certReason = error.flatMap(TLSInterception.certificateFailureReason) { (L10n.format("proxyFailure.upstreamCertificateFailed", certReason), true) }
        else { (error.map { UpstreamConnector.describe($0) } ?? L10n.string("proxyFailure.upstreamClosedEarly"), false) }
        if anyResponseHead {
            abortAfterResponseHead(reason: reason, error: error ?? HTTPTransportError.closed, discardUpload: false)
        } else if (oldLease?.version == .http1_0 || oldLease?.version == .http1_1), oldLease?.wasReused == true,
                  self.attempt == 0, requestComplete, downstream.isActive, Self.isRetryableTransportFailure(error),
                  let parts = replay?.replayParts {
            (self.attempt, replay) = (1, nil)
            clearPending(.request)
            pending = parts
            oldLease?.cancel(error: nil)
            acquire(forceFresh: true)
        } else if tlsFailure { fail(status: .badGateway, code: .upstreamTLSFailed, message: reason) }
        else { fail(status: .badGateway, code: .upstreamUnreachable, message: HTTPLocalFailureText.unreachable(authority: (effectiveTarget ?? target).authority, reason: reason), reason: reason) }
    }
    private func abortAfterResponseHead(reason: String, error: Error, discardUpload: Bool) {
        recorder?.fail(reason)
        if let recorder { lastClientWrite?.assumeIsolated().whenComplete { _ in recorder.finishMessage(boundary: recorder.clientResponseBoundary, trailers: [], complete: false) } }
        settle()
        keepAlive = false
        if downstream.supportsUpgrade {
            downstream.flush()
            downstream.finish(keepAlive: false, after: lastClientWrite, discardUpload: discardUpload)
        } else { downstream.abort(error) }
    }
    static func isRetryableTransportFailure(_ error: Error?) -> Bool {
        guard let error else { return true }
        if let ch = error as? ChannelError { return ch == .eof || ch == .ioOnClosedChannel || ch == .outputClosed }
        if let io = error as? IOError { return io.errnoCode == ECONNRESET || io.errnoCode == EPIPE }
        return false
    }
    fileprivate func upstreamWritabilityChanged(_ writable: Bool, attempt: Int) {
        guard !terminal, self.attempt == attempt else { return }
        pumpTransfer(direction: .request)
        updateReading()
    }
    func downstreamWritabilityChanged(_ writable: Bool) {
        guard !terminal else { return }
        if responseStaging, let gate = bodyGate, gate.direction == .response, gate.isCollecting { lease?.setResponseReading(gate.canRead) }
        else { lease?.setResponseReading(writable && !responseStaging && resSide.transfer == nil) }
        if writable {
            readLocalResponse()
            pumpTransfer(direction: .response)
        }
    }
    private func updateReading() {
        guard !terminal else { return }
        if let gate = bodyGate, gate.direction == .request, gate.isCollecting { downstream.setRequestReading(gate.canRead) }
        else if reqSide.transfer?.isPrefix == true { downstream.setRequestReading(false) }
        else { downstream.setRequestReading(!forwardsRequest || requestComplete || (connection.forwardingAllowed && lease?.isWritable == true)) }
    }
    private func collectionChanged() {
        guard !terminal, let gate = bodyGate else { return }
        feedPeeked(to: gate)
        if gate.isCollecting {
            if gate.direction == .request, !pending.isEmpty {
                let parts = pending
                clearPending(.request)
                parts.forEach(routeRequestPart)
            } else if gate.direction == .response, !responsePending.isEmpty {
                let parts = responsePending
                clearPending(.response)
                for part in parts { routeResponsePart(part, allowGate: bodyGate === gate, finishTap: false) }
            }
        }
        updateReading()
        if gate.direction == .response {
            lease?.setResponseReading(gate.canRead)
            if gate.canRead { readLocalResponse() }
        }
    }
    private func failBody(_ error: Error, direction: HTTPMessageDirection) {
        if let gate = bodyGate, gate.direction == direction, gate.isCollecting { return gate.failBodyCallback(error, operation: nil) }
        let large = (error as? OwnedFileError)?.code == .fileTooLarge
        let code: HTTPLocalFailureCode = large ? .breakpointBodyTooLarge : .breakpointBodyUnavailable
        fail(status: large && direction == .request ? .payloadTooLarge : .badGateway, code: code, message: HTTPLocalFailureText.breakpoint(code))
    }
    private func acceptBody(_ body: BreakpointBodyContinuation, direction: HTTPMessageDirection) {
        let stream = body.bytesChanged ? recorder?.makeBodyStream()
            : (direction == .request ? recorder?.requestStream : (localGeneratedStream ?? recorder?.responseStream))
        self[direction].transfer = BodyTransfer(kind: .exact(body: body, stream: stream, plan: nil))
        clearPending(direction)
    }
    private func recordBodyOutcomes(_ plan: FramingPlan, direction: HTTPMessageDirection) {
        guard let rules else { return }
        var outcomes = plan.outcomes
        if direction == .response, resSide.transfer?.exactBody?.ignoredBodyEdit == true, !outcomes.contains(.breakpointBodyIgnored) { outcomes.append(.breakpointBodyIgnored) }
        rules.recordBodyOutcomes(outcomes, direction: direction)
        recordRuleProvenanceIfChanged(rules.provenance)
    }

    private func pumpTransfer(direction: HTTPMessageDirection) {
        guard !terminal, var transfer = self[direction].transfer, !transfer.busy else { return }
        if direction == .request {
            guard (!transfer.isPrefix || (forwardsRequest && !uploadDiscardedByOrigin)),
                  connection.forwardingAllowed, lease?.isWritable == true, upstreamRequestDestination != nil else { return }
        } else {
            guard !responseStaging, downstream.isWritable, downstreamResponseDestination != nil else { return }
            if transfer.isPrefix, localSource != nil, !localHeadWritten || localBusy { return }
        }
        switch transfer.kind {
        case .exact(let body, let stream, let plan):
            guard transfer.offset == body.source.size || plan?.bodyAllowed == false else {
                return pumpSourceChunk(body.source, direction: direction, stream: stream, captureExact: body.bytesChanged)
            }
            transfer.busy = true
            self[direction].transfer = transfer
            let trailers = plan.map { HTTPHeaders(fields: $0.trailers) }
            if direction == .request, let lease {
                let write = write(.end(trailers), lease: lease)
                lease.flush()
                self[direction].transfer?.write = write
                write.assumeIsolated().whenComplete { [weak self] _ in
                    if let stream { self?.recorder?.finishExactStream(stream) }
                    body.source.cancel()
                    self?.reqSide.transfer = nil
                }
            } else if direction == .response {
                if let stream { recorder?.finishExactStream(stream) }
                if let lease { deliverResponse(.end(trailers), lease: lease) } else { endLocalResponse() }
                self[direction].transfer?.write = lastClientWrite
            }
        case .prefix(let source, let tail, let ended):
            if direction == .response, !responseBodyAllowed {
                source?.cancel()
                resSide.transfer = nil
                if case .end(let trailers)? = tail.first(where: { if case .end = $0 { true } else { false } }) {
                    if let lease { deliverResponse(.end(trailers.isEmpty ? nil : HTTPHeaders(fields: trailers)), lease: lease) } else { endLocalResponse() }
                } else if localSource != nil { endLocalResponse() }
                else if !terminal { lease?.setResponseReading(downstream.isWritable) }
                return
            }
            if let source, transfer.offset < source.size {
                return pumpSourceChunk(source, direction: direction, stream: direction == .response ? (localGeneratedStream ?? recorder?.responseStream) : nil, captureExact: false)
            }
            source?.cancel()
            self[direction].transfer = nil
            drainPrefixTail(tail, ended: ended, direction: direction)
        }
    }
    private func pumpSourceChunk(_ source: ExactBodySource, direction: HTTPMessageDirection, stream: UUID?, captureExact: Bool) {
        guard var transfer = self[direction].transfer else { return }
        let chunkLen = min(65_536, source.size - transfer.offset), offset = transfer.offset
        transfer.busy = true
        self[direction].transfer = transfer
        readExactChunk(
            source, offset: offset, maxBytes: Int(chunkLen), budgetBytes: 2 * chunkLen, direction: direction,
            storeTask: { self[direction].transfer?.task = $0 },
            isCurrent: { [weak self] in
                guard let self, !self.terminal, self[direction].transfer != nil else { return false }
                self[direction].transfer?.task = nil
                return true
            },
            onData: { [weak self] data, charge in
                guard let self, var current = self[direction].transfer else {
                    charge.release()
                    return source.cancel()
                }
                let bytes = ByteBuffer(bytes: data)
                if captureExact, let stream { self.recorder?.captureBody(stream: stream, bytes: bytes) }
                let writeFuture: EventLoopFuture<Void>
                if direction == .request {
                    guard let lease = self.lease, (!current.isPrefix || (self.forwardsRequest && !self.uploadDiscardedByOrigin)) else {
                        charge.release()
                        if current.isPrefix {
                            current.busy = false
                            self[direction].transfer = current
                        } else { source.cancel() }
                        return
                    }
                    writeFuture = self.write(.body(.byteBuffer(bytes)), lease: lease)
                    lease.flush()
                } else {
                    writeFuture = self.writeDownstream(.body(.byteBuffer(bytes)), bodyStream: stream)
                    self.lastClientWrite = writeFuture
                    self.downstream.flush()
                }
                (current.offset, current.write) = (current.offset + Int64(data.count), writeFuture)
                self[direction].transfer = current
                writeFuture.assumeIsolated().whenComplete { [weak self] outcome in
                    charge.release()
                    guard let self, !self.terminal, var latest = self[direction].transfer else { return source.cancel() }
                    (latest.busy, latest.write) = (false, nil)
                    self[direction].transfer = latest
                    if case .success = outcome { self.pumpTransfer(direction: direction) }
                }
            })
    }
    private func drainPrefixTail(_ tail: [BodyTailPart], ended: Bool, direction: HTTPMessageDirection) {
        let activeLease = direction == .response ? lease : nil
        for part in tail {
            guard !terminal else { return }
            if direction == .request {
                guard forwardsRequest else { return }
                switch part {
                case .body(let b) where b.readableBytes > 0: send(.body(.byteBuffer(b)))
                case .end(let t): send(.end(t.isEmpty ? nil : HTTPHeaders(fields: t)))
                default: break
                }
            } else if let activeLease {
                guard self.lease === activeLease else { return }
                switch part {
                case .body(let b) where b.readableBytes > 0: deliverResponse(.body(b), lease: activeLease)
                case .end(let t): deliverResponse(.end(t.isEmpty ? nil : HTTPHeaders(fields: t)), lease: activeLease)
                default: break
                }
            } else if localSource != nil, case .body(let b) = part, b.readableBytes > 0 {
                lastClientWrite = writeDownstream(.body(.byteBuffer(b)), bodyStream: localGeneratedStream)
            }
        }
        if direction == .request {
            if !tail.isEmpty { lease?.flush() }
            updateReading()
        } else if let activeLease {
            if !tail.isEmpty { downstream.flush() }
            if !terminal && !responseComplete { activeLease.setResponseReading(downstream.isWritable) }
        } else if localSource != nil {
            if !tail.isEmpty { downstream.flush() }
            if ended || localCollectionEnded { endLocalResponse() } else { readLocalResponse() }
        }
    }

    private func failRule(_ error: Error, defaultCode: HTTPLocalFailureCode = .requestUntranslatable) {
        if let failure = error as? ExchangeRuleFailure { fail(status: .badGateway, code: failure.code, message: failure.message) }
        else if let selfTarget = error as? ProxySelfTargetError { failRule(ExchangeRuleFailure.selfTarget(selfTarget.authority)) }
        else { fail(status: .badGateway, code: defaultCode, message: UpstreamConnector.describe(error)) }
    }
    private func fail(status: HTTPResponseStatus, code: HTTPLocalFailureCode, message: String, reason: String? = nil) {
        loop.preconditionInEventLoop()
        if localResponseClaimed, localSource != nil, !localHeadWritten, !terminal {
            dropBodyGate()
            responseStaging = false
            clearPending(.response)
            releaseLocalSource()
        } else { guard claimLocalResponse() else { return } }
        writeLocalFailure(status: status, code: code, message: message, reason: reason)
    }
    private func writeLocalFailure(status: HTTPResponseStatus, code: HTTPLocalFailureCode, message: String, reason: String? = nil) {
        reqSide.releaseTap()
        resSide.releaseTap()
        (localFailure, localFailureMessage, responseComplete) = (code, message, true)
        let page = HTTPLocalFailureText.page(productName: connection.environment.configuration.productName, message: message)
        guard downstream.isAttached else {
            recorder?.fail(reason ?? message)
            return settle()
        }
        let bytes = ByteBuffer(string: page), dest = downstreamTargetVersion
        var headers = HTTPHeaders([("Content-Type", "text/plain; charset=utf-8")])
        if !(100..<200).contains(status.code), status != .noContent { headers.add(name: "Content-Length", value: String(bytes.readableBytes)) }
        applyConnectionHeaders(&headers, dest: dest)
        let version: HTTPVersion = dest == .http2 ? .http2 : (dest == .http1_0 ? .http1_0 : .http1_1)
        (downstreamResponseDestination, responseIsChunked) = (dest, false)
        responseBodyAllowed = HTTPMessageTranslation.responseBodyAllowed(requestMethod: requestHead.method, status: status)
        let generated = recorder?.recordGeneratedResponse(status: status, headers: headers, body: bytes)
        recorder?.fail(reason ?? message)
        _ = writeDownstream(.head(HTTPResponseHead(version: version, status: status, headers: headers)))
        if responseBodyAllowed, bytes.readableBytes > 0 { _ = writeDownstream(.body(.byteBuffer(bytes)), bodyStream: generated) }
        lastClientWrite = writeDownstream(.end(nil))
        finishIfDone()
        if !requestComplete { scheduleUploadDisposal() }
        updateReading()
    }
    private func applyConnectionHeaders(_ headers: inout HTTPHeaders, dest: HTTPWireVersion) {
        guard dest != .http2 else { return }
        if !keepAlive { headers.replaceOrAdd(name: "Connection", value: "close") }
        else if dest == .http1_0 { headers.replaceOrAdd(name: "Connection", value: "keep-alive") }
    }
    private func claimLocalResponse() -> Bool {
        guard !terminal, !responseComplete, !localResponseClaimed else { return false }
        directoryResolution?.cancel()
        directoryResolution = nil
        dropBodyGate()
        rules?.cancelOffLoop()
        reqSide.releaseBodies()
        resSide.releaseBodies()
        resSide.releaseTap()
        (responseStaging, replay, forwardsRequest) = (false, nil, false)
        clearPending(.response)
        clearPending(.request)
        let old = lease, pendingAcq = acquisition
        (lease, acquisition, localResponseClaimed) = (nil, nil, true)
        old?.release(reusable: false)
        pendingAcq?.cancel()
        return true
    }
    private func startDirectoryResponse(_ route: DirectoryRoute) {
        guard let resolver = connection.environment.directories else { return failRule(ExchangeRuleFailure.unsupported("mapLocalDirectory")) }
        let generation = attempt
        var task: Task<Void, Never>?
        task = runTask({ await resolver.resolve(route) }) { [weak self] result in
            guard case .success(let resolution) = result else { return }
            guard let self, !self.terminal, !self.localResponseClaimed, self.attempt == generation, self.directoryResolution == task else {
                if case .file(let lease, _) = resolution { lease.cancel() }
                return
            }
            self.directoryResolution = nil
            switch resolution {
            case .file(let lease, let contentType):
                let ct: [HeaderField] = route.action.headers.contains { $0.name.lowercased() == "content-type" } ? [] : [.init(name: "Content-Type", value: contentType)]
                self.startLocal(LocalResponseSource(preResolved: lease, status: 200, headers: ct + route.action.headers))
            case .notFound where route.action.missing == .network, .methodNotAllowed where route.action.missing == .network:
                if let rules = self.rules { do { self.executeContinuation(try rules.networkFallback()) } catch { self.failRule(error) } }
            case .notFound, .unsafe:
                self.startLocal(LocalResponseSource(emptyStatus: 404, headers: [.init(name: "X-ProxyWoman-Map-Local", value: "not-found")]))
            case .methodNotAllowed:
                self.startLocal(LocalResponseSource(emptyStatus: 405, headers: [.init(name: "Allow", value: "GET, HEAD"), .init(name: "X-ProxyWoman-Map-Local", value: "method-not-allowed")]))
            case .unavailable: self.fail(status: .badGateway, code: .ruleLocalAssetUnavailable, message: HTTPLocalFailureText.localAssetUnavailable())
            }
        }
        directoryResolution = task
        updateReading()
    }
    private func runLocalTask<T: Sendable>(
        _ source: LocalResponseSource, _ work: @escaping @Sendable () async throws -> T, onSuccess: @escaping (T, Int) -> Void
    ) {
        localBusy = true
        let generation = attempt
        localOperation = runTask({ try await retryingCapacity(work) }) { [weak self] result in
            guard let self, !self.terminal, self.attempt == generation, self.localSource === source else { return source.cancel() }
            (self.localOperation, self.localBusy) = (nil, false)
            switch result {
            case .failure(let error): self.localSourceFailed(error, source: source)
            case .success(let value): onSuccess(value, generation)
            }
        }
    }
    private func prepareLocalResponse(_ source: LocalResponseSource, generatedID: UUID?) {
        guard !terminal, localSource === source, !localBusy else { return }
        runLocalTask(source, { try await source.prepare() }) { [weak self] prepared, generation in
            guard let self else { return }
            do {
                guard case .response(let status, let reason, let fields) = prepared.head else { preconditionFailure("local head") }
                var original = HTTPResponseHead(version: .http1_1, status: .init(statusCode: status, reasonPhrase: reason ?? ""), headers: HTTPHeaders(fields: fields))
                if status != 204, !(100..<200).contains(status) { original.headers.replaceOrAdd(name: "Content-Length", value: String(prepared.length)) }
                self.localCollectionBodyAllowed = HTTPMessageTranslation.responseBodyAllowed(requestMethod: self.requestHead.method, status: original.status)
                self.localGeneratedStream = self.recorder?.beginGeneratedResponse(
                    status: original.status, headers: original.headers, assetID: generatedID, representationLength: UInt64(prepared.length), projectsBody: source.isGenerated)
                self.responseStaging = true
                try self.applyResponseRules(original, isLocal: true) { [weak self] staged in
                    guard let self, !self.terminal, self.attempt == generation, self.localSource === source, self.responseStaging else { return }
                    self.responseStaging = false
                    do {
                        let dest = self.downstreamTargetVersion
                        var head = try self.translateResponseHead(staged, source: .http1_1, destination: dest, endStream: false, bodyLength: UInt64(prepared.length), interim: false)
                        self.applyConnectionHeaders(&head.headers, dest: dest)
                        guard self.downstream.isAttached else { return self.cancel(reason: HTTPLocalFailureText.localAssetUnavailable()) }
                        self.downstreamResponseDestination = dest
                        self.responseBodyAllowed = HTTPMessageTranslation.responseBodyAllowed(requestMethod: self.requestHead.method, status: head.status)
                        (self.responseIsChunked, self.anyResponseHead, self.localHeadWritten, self.localBusy) = (false, true, true, true)
                        let write = self.writeDownstream(.head(head))
                        self.lastClientWrite = write
                        write.assumeIsolated().whenSuccess { [weak self] in
                            guard let self, !self.terminal, self.attempt == generation, self.localSource === source else { return }
                            self.localBusy = false
                            if self.resSide.transfer != nil { self.pumpTransfer(direction: .response) }
                            else if self.responseBodyAllowed { self.readLocalResponse() }
                            else { self.endLocalResponse() }
                        }
                    } catch { self.localSourceFailed(error, source: source) }
                }
            } catch { self.localSourceFailed(error, source: source) }
        }
    }
    private func readLocalResponse() {
        let collecting = bodyGate?.direction == .response && bodyGate?.isCollecting == true
        guard !terminal, !responseComplete, (collecting || (!responseStaging && localHeadWritten)),
              let source = localSource, (!collecting || bodyGate?.canRead == true),
              !localCollectionEnded, resSide.transfer == nil, resSide.peekSource == nil, !localBusy, downstream.isWritable else { return }
        if collecting && !localCollectionBodyAllowed {
            localCollectionEnded = true
            resSide.tap?.finish()
            return bodyGate?.finishBody(trailers: []) ?? ()
        }
        runLocalTask(source, { try await source.readNext() }) { [weak self] data, generation in
            guard let self else { return }
            guard let data else {
                self.resSide.tap?.finish()
                if collecting {
                    self.localCollectionEnded = true
                    self.bodyGate?.finishBody(trailers: [])
                } else { self.endLocalResponse() }
                return
            }
            let bytes = ByteBuffer(bytes: data)
            if let stream = self.localGeneratedStream { self.recorder?.recordGeneratedBody(bytes, stream: stream) }
            self.resSide.tap?.tap(bytes)
            if collecting { return _ = self.bodyGate?.append(bytes) }
            self.localBusy = true
            let write = self.writeDownstream(.body(.byteBuffer(bytes)), bodyStream: self.localGeneratedStream)
            self.lastClientWrite = write
            write.assumeIsolated().whenSuccess { [weak self] in
                guard let self, !self.terminal, self.attempt == generation, self.localSource === source else { return }
                self.localBusy = false
                self.readLocalResponse()
            }
        }
    }
    private func endLocalResponse() {
        guard !terminal, !responseComplete else { return }
        resSide.tap?.finish()
        lastClientWrite = writeDownstream(.end(nil))
        guard !terminal else { return }
        (responseComplete, responseAwaitingWrites) = (true, true)
        completeDeliveredResponse()
    }
    private func localSourceFailed(_ error: Error, source: LocalResponseSource) {
        guard !terminal, localSource === source else { return }
        if !localHeadWritten {
            releaseLocalSource()
            if let failure = error as? ExchangeRuleFailure { writeLocalFailure(status: .badGateway, code: failure.code, message: failure.message) }
            else { writeLocalFailure(status: .badGateway, code: .ruleLocalAssetUnavailable, message: HTTPLocalFailureText.localAssetUnavailable()) }
        } else { abortAfterResponseHead(reason: HTTPLocalFailureText.localAssetUnavailable(), error: error, discardUpload: !requestComplete) }
    }
    private func releaseLocalSource() {
        localOperation?.cancel()
        localSource?.cancel()
        (localOperation, localSource, localBusy) = (nil, nil, false)
    }
    private func finishRecording(trailers: HTTPHeaders?, includeRequestTap: Bool, discardUpload: Bool, immediateFinish: Bool) {
        if hasPendingTapWork(includeRequestTap: includeRequestTap) {
            pendingCompletion = PendingCompletion(trailers: trailers, includeRequestTap: includeRequestTap) { [weak self] in
                if immediateFinish { self?.settle() } else { self?.finishIfDone() }
            }
            detachedKeepAlive = self
            if immediateFinish { downstream.finish(keepAlive: keepAlive, after: lastClientWrite, discardUpload: discardUpload) }
            tryFinishPendingCompletion()
        } else {
            recorder?.complete(trailers: trailers)
            if immediateFinish {
                settle()
                downstream.finish(keepAlive: keepAlive, after: lastClientWrite, discardUpload: discardUpload)
            } else { finishIfDone() }
        }
    }
    private func finishEarlyResponse(trailers: HTTPHeaders?, keepOpenForUpload: Bool) {
        if keepOpenForUpload {
            scheduleUploadDisposal()
            updateReading()
            finishRecording(trailers: trailers, includeRequestTap: false, discardUpload: false, immediateFinish: false)
        } else {
            reqSide.releaseTap()
            recorder?.finishRequest(complete: false)
            finishRecording(trailers: trailers, includeRequestTap: false, discardUpload: true, immediateFinish: true)
        }
    }
    private func completeDeliveredResponse() {
        guard !terminal, responseAwaitingWrites, pendingDownstreamWrites == 0 else { return }
        let isLocal = localSource != nil
        guard isLocal || lease != nil else { return }
        responseAwaitingWrites = false
        resSide.transfer?.source?.cancel()
        resSide.transfer = nil
        resSide.tap?.finish()
        if isLocal {
            if let stream = localGeneratedStream { recorder?.finishGeneratedResponse(stream: stream, complete: true) }
            releaseLocalSource()
            if requestComplete {
                reqSide.tap?.finish()
                finishRecording(trailers: nil, includeRequestTap: true, discardUpload: false, immediateFinish: true)
            } else { finishEarlyResponse(trailers: nil, keepOpenForUpload: downstream.version == .http2) }
        } else if let lease {
            let trailers = collectedResponseTrailers ?? responseTrailers
            (responseTrailers, self.lease) = (nil, nil)
            lease.release(reusable: upstreamReusable)
            if requestComplete { reqSide.tap?.finish() }
            finishRecording(trailers: trailers, includeRequestTap: requestComplete, discardUpload: false, immediateFinish: hasPendingTapWork(includeRequestTap: requestComplete))
        }
    }
    private func tryFinishPendingCompletion() {
        guard !terminal, let pending = pendingCompletion, !hasPendingTapWork(includeRequestTap: pending.includeRequestTap) else { return }
        pendingCompletion = nil
        recorder?.complete(trailers: pending.trailers)
        pending.finalizeAfter()
        if !terminal { detachedKeepAlive = nil }
    }
    private func scheduleUploadDisposal() {
        guard downstream.version == .http2, uploadDisposalTimer == nil, !terminal else { return }
        uploadDisposalTimer = loop.assumeIsolated().scheduleTask(in: connection.limits.drainTimeout) { [weak self] in
            guard let self, !self.terminal else { return }
            self.recorder?.finishRequest(complete: false)
            self.settle()
            self.downstream.abort(HTTPTransportError.cancelled)
        }
    }
    @discardableResult
    func disposeUnneededUpload() -> Bool {
        loop.preconditionInEventLoop()
        guard !terminal, responseComplete, !requestComplete, !forwardsRequest, !upgrading,
              !responseAwaitingWrites, pendingDownstreamWrites == 0, pendingCompletion == nil else { return false }
        recorder?.finishRequest(complete: false)
        settle()
        downstream.finish(keepAlive: keepAlive, after: lastClientWrite, discardUpload: true)
        return true
    }
    private func finishIfDone() {
        guard !terminal, requestComplete, responseComplete, !responseAwaitingWrites, pendingCompletion == nil else { return }
        settle()
        downstream.finish(keepAlive: keepAlive, after: lastClientWrite, discardUpload: false)
    }
    private func settle() {
        dropBodyGate()
        rules?.cancelOffLoop()
        reqSide.releaseAll()
        resSide.releaseAll()
        directoryResolution?.cancel()
        uploadDisposalTimer?.cancel()
        releaseLocalSource()
        clearPending(.response)
        clearPending(.request)
        recorder?.finishMessage(boundary: .upstreamRequest, trailers: [], complete: false)
        pendingWebSocket = nil
        (pendingCompletion, detachedKeepAlive, directoryResolution, responseTrailers, uploadDisposalTimer, replay) = (nil, nil, nil, nil, nil, nil)
        (responseStaging, terminal, responseAwaitingWrites) = (false, true, false)
        connection.unregister(self)
    }
    func cancel(reason: String, closing: RulesEngine.CloseMode? = nil) {
        guard !terminal else { return }
        if pendingCompletion != nil, closing == nil { return connection.unregister(self) }
        if closing != nil { (localFailure, localFailureMessage) = (.ruleClosed, reason) }
        recorder?.fail(reason)
        if let recorder { lastClientWrite?.assumeIsolated().whenComplete { _ in recorder.finishMessage(boundary: recorder.clientResponseBoundary, trailers: [], complete: false) } }
        settle()
        let oldAcq = acquisition, oldLease = lease
        (acquisition, lease) = (nil, nil)
        oldAcq?.cancel()
        oldLease?.release(reusable: false)
        if let closing { downstream.closeConnection(closing) } else { downstream.abort(HTTPTransportError.cancelled) }
    }
    static func expect100ContinueOnly(_ expectations: [String]) -> Bool {
        expectations.allSatisfy { $0.split(separator: ",", omittingEmptySubsequences: false).allSatisfy { $0.trimmingCharacters(in: .whitespaces).lowercased() == "100-continue" } }
    }
}

private final class AttemptSink: UpstreamResponseSink {
    private weak var exchange: HTTPExchange?
    private let attempt: Int
    init(exchange: HTTPExchange, attempt: Int) { (self.exchange, self.attempt) = (exchange, attempt) }
    func receiveResponse(_ part: HTTPClientResponsePart) { exchange?.receiveResponse(part, attempt: attempt) }
    func responseReadStarted() { exchange?.responseReadStarted() }
    func responseReadComplete() { exchange?.responseReadComplete() }
    func upstreamWritabilityChanged(_ writable: Bool) { exchange?.upstreamWritabilityChanged(writable, attempt: attempt) }
    func upstreamClosed(error: Error?) { exchange?.upstreamClosed(error: error, attempt: attempt) }
}

private extension HTTPPart {
    var isEnd: Bool { if case .end = self { true } else { false } }
}
