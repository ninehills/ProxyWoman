import FlowStore
import Foundation
import NIOCore
import NIOHTTP1
import RulesEngine

/// The body peek (D12, D13): Zero-Hold streaming observation (`StreamingBodyTap`) for annotation-only
/// rules, or collect-and-scan streaming hold (`ExchangeBodyPeeker`) for rules that modify, route,
/// delay, close, hide at request point, or require Spec 5.5.5 materialized text. Supports known-length
/// and unknown-length (`chunked` / HTTP/2) bodies, early decisions, and overflow spill via
/// `PrefixThenStreamContinuation`.
extension HTTPExchange {
    /// The peeked request or response body, from its collection until a continuation takes it or it is given up.
    struct RequestPeek {
        /// The point of this exchange took a body-condition path (Zero-Hold tap or holding peek).
        var started = false
        /// The complete collected body; owned here until a continuation takes it.
        var source: ExactBodySource?
        var version: HTTPWireVersion = .http1_1
        /// How much of `source` was fed to a gate that collects the body again (a full-body breakpoint).
        var fed: Int64 = 0
        var feeding: Task<Void, Never>?
    }

    /// The provider's pattern cache: its breakers and body budget.
    var patternCache: PatternCache { connection.environment.rules?.patternCache ?? .shared }

    /// Called by `execute()` before the request point.
    /// - Returns `false` when the synchronous request point runs now (either no body rule can match,
    ///   or all possibly-matching body rules are Zero-Hold observation-only and a `StreamingBodyTap`
    ///   was installed without holding forwarding).
    /// - Returns `true` when the request point is deferred off-loop (holding `ExchangeBodyPeeker`,
    ///   or an immediate `.empty` / `.skip` classification judged off-loop).
    func startRequestPeek() -> Bool {
        guard let rules, !terminal, !upgrade, !requestPeek.started, rules.snapshot.requirements.requestBody else { return false }
        if case .block = trafficAdmission.action { return false }
        downstream.eventLoop.preconditionInEventLoop()
        let assessment = rules.assessRequestBodyNeed(cache: patternCache)
        guard assessment.needsBody else { return false }
        requestPeek.started = true
        let wire = requestHead.headers
        requestPeek.version = HTTPWireVersion(requestHead.version) ?? .http1_1
        let noBody = requestPeek.version == .http2
            ? requestInitialEndStream : !(wire.contains(name: "transfer-encoding") || wire.contains(name: "content-length"))
        let limits = rewriteLimits
        switch BodyPeekRules.classify(headers: wire.fields, knownLength: nil, isHeadOrNoBody: noBody, limits: limits) {
        case .empty:
            evaluatePeekedRequest(.empty)
            return true
        case .skip(let code):
            evaluatePeekedRequest(.skipped(code))
            return true
        case .collect:
            break
        }

        let plan = rules.snapshot.bodyMatchPlan(for: .request)
        if !assessment.requiresPreForwardHold && !assessment.needsMaterializedText {
            installRequestTap(
                headers: wire.fields, plan: plan, limits: limits, allowEarlyExit: assessment.allowsEarlyDecision)
            return false
        }

        let allowEarly = assessment.allowsEarlyDecision && !Self.snapshotHasBodyConsumer(rules.snapshot, direction: .request)
        if !collectRequestPeek(
            plan: plan, limits: limits, materializeWithinRewriteCap: assessment.needsMaterializedText,
            allowEarlyExit: allowEarly)
        {
            evaluatePeekedRequest(.skipped(.bodySkippedUnavailable))
        }
        return true
    }

    /// Starts the streaming peek gate. Supports both known-length and unknown-length (`chunked` /
    /// HTTP/2) requests. False when the body cannot be held (no body runtime, an `Expect` other than
    /// `100-continue`, no spool budget): nothing was taken from the client then.
    private func collectRequestPeek(
        plan: BodyMatchPlan, limits: RulesLimits, materializeWithinRewriteCap: Bool, allowEarlyExit: Bool
    ) -> Bool {
        let wire = requestHead.headers
        let expectations = wire["expect"]
        guard expectations.allSatisfy({ value in
            value.split(separator: ",", omittingEmptySubsequences: false).allSatisfy {
                $0.trimmingCharacters(in: .whitespaces).lowercased() == "100-continue"
            }
        }), let io = bodyIO else { return false }
        let expectedLength: Int64?
        if wire.contains(name: "transfer-encoding") {
            expectedLength = nil
        } else if let raw = wire.first(name: "content-length")?.trimmingCharacters(in: .whitespaces),
                  let parsed = Int64(raw), parsed >= 0
        {
            expectedLength = parsed
        } else {
            expectedLength = nil
        }
        let generation = attempt
        let peeker: ExchangeBodyPeeker
        do {
            peeker = try ExchangeBodyPeeker(
                loop: downstream.eventLoop, io: io, limits: limits, expectedLength: expectedLength, headers: wire.fields,
                direction: .request, plan: plan, cache: patternCache,
                materializeWithinRewriteCap: materializeWithinRewriteCap, allowEarlyExit: allowEarlyExit,
                changed: { [weak self] in self?.collectionChanged() },
                completed: { [weak self] completion in
                    guard let self, !self.terminal, self.attempt == generation else {
                        Self.cancelCompletion(completion)
                        self?.recorder?.releasePublication()
                        return
                    }
                    if self.bodyGate is ExchangeBodyPeeker { self.bodyGate = nil }
                    switch completion {
                    case .complete(let source, let peek):
                        self.requestPeek.source = source
                        self.evaluatePeekedRequest(peek)
                    case .prefix(let source, let tail, let peek):
                        if source != nil || !tail.isEmpty {
                            let ended = tail.contains { if case .end = $0 { return true }; return false }
                            self.requestPrefix = PrefixStream(source: source, tail: tail, ended: ended)
                        }
                        self.updateReading()
                        self.evaluatePeekedRequest(peek)
                    }
                },
                failed: { [weak self] failure in
                    guard let self, !self.terminal, self.attempt == generation else { return }
                    let taken = (self.bodyGate as? ExchangeBodyPeeker)?.received ?? 0
                    if self.bodyGate is ExchangeBodyPeeker { self.bodyGate = nil }
                    guard taken == 0 else {
                        // Bytes already taken from the client can no longer be forwarded as they arrived.
                        let code: HTTPLocalFailureCode = failure == .timedOut ? .peekBodyTimeout : .peekBodyUnavailable
                        self.fail(status: failure == .timedOut ? .gatewayTimeout : .badGateway, code: code,
                                  message: HTTPLocalFailureText.peek(code))
                        self.recorder?.releasePublication()
                        return
                    }
                    // Nothing was taken: the request goes on with its body unknown and streams as usual.
                    self.updateReading()
                    self.evaluatePeekedRequest(.skipped(.bodySkippedUnavailable))
                })
        } catch {
            return false
        }
        bodyGate = peeker
        peeker.start()
        // The client must not upload until the collection exists (and wasn't degraded on start).
        if bodyGate === peeker, !expectations.isEmpty { sendLocalContinue() }
        updateReading()
        return true
    }

    /// Evaluates the request point in a task and continues `execute` with its decision on the loop. The
    /// publication hold (R2) is released there, or here when the exchange ended meanwhile.
    private func evaluatePeekedRequest(_ peek: BodyPeek) {
        guard let rules else { return }
        let recorder = self.recorder
        rules.prepareRequestOffLoop(
            peek: peek, limits: rewriteLimits, cache: patternCache, on: downstream.eventLoop
        ).assumeIsolated().whenComplete { [weak self] result in
            guard let self, !self.terminal else { recorder?.releasePublication(); return }
            self.execute(decided: result)
        }
    }

    /// Called by the response stage before the response point.
    /// - Returns `false` when the synchronous response point runs now (including Zero-Hold
    ///   `StreamingBodyTap` when no materialized request text requires off-loop evaluation).
    /// - Returns `true` when the response point runs off the event loop (holding `ExchangeBodyPeeker`,
    ///   immediate `.empty` / `.skip` classification, or materialized request text).
    func startResponseOffLoop(_ original: HTTPResponseHead, isLocal: Bool, resume: @escaping (HTTPResponseHead) -> Void) -> Bool {
        guard let rules, !terminal else { return false }
        let head = HTTPMessageHead.response(status: Int(original.status.code), reason: original.status.reasonPhrase,
                                            headers: original.headers.fields)
        let assessment: BodyNeedAssessment
        if rules.snapshot.requirements.responseBody && !upgrade && original.status != .switchingProtocols {
            assessment = rules.assessResponseBodyNeed(head, cache: patternCache)
        } else {
            assessment = .none
        }
        let wantsBody = assessment.needsBody
        let needsOffLoopForRequestBody: Bool
        if requestPeek.started, let carry = rules.requestDecision?.carry {
            switch carry.requestBody {
            case .text, .readOnlyText, .empty:
                needsOffLoopForRequestBody = true
            case .notCollected, .evaluated, .skipped:
                needsOffLoopForRequestBody = false
            }
        } else {
            needsOffLoopForRequestBody = false
        }
        guard wantsBody || needsOffLoopForRequestBody else { return false }
        responsePeek.started = wantsBody
        guard wantsBody else {
            evaluateResponse(head, original: original, isLocal: isLocal, peek: .notCollected, resume: resume)
            return true
        }

        let limits = rewriteLimits
        let noBody = !HTTPMessageTranslation.responseBodyAllowed(
            requestMethod: effectiveRequestMethod ?? requestHead.method, status: original.status)
        switch BodyPeekRules.classify(headers: original.headers.fields, knownLength: nil, isHeadOrNoBody: noBody, limits: limits) {
        case .empty:
            evaluateResponse(head, original: original, isLocal: isLocal, peek: .empty, resume: resume)
            return true
        case .skip(let code):
            evaluateResponse(head, original: original, isLocal: isLocal, peek: .skipped(code), resume: resume)
            return true
        case .collect:
            break
        }

        let plan = rules.snapshot.bodyMatchPlan(for: .response)
        if !assessment.requiresPreForwardHold && !assessment.needsMaterializedText {
            installResponseTap(
                headers: original.headers.fields, plan: plan, limits: limits, allowEarlyExit: assessment.allowsEarlyDecision)
            if needsOffLoopForRequestBody {
                evaluateResponse(head, original: original, isLocal: isLocal, peek: .notCollected, resume: resume)
                return true
            }
            return false
        }

        let allowEarly = assessment.allowsEarlyDecision && !Self.snapshotHasBodyConsumer(rules.snapshot, direction: .response)
        if !collectResponsePeek(
            head, original: original, isLocal: isLocal, plan: plan, limits: limits,
            materializeWithinRewriteCap: assessment.needsMaterializedText, allowEarlyExit: allowEarly,
            resume: resume)
        {
            evaluateResponse(head, original: original, isLocal: isLocal, peek: .skipped(.bodySkippedUnavailable), resume: resume)
        }
        return true
    }

    /// Starts the streaming response peek gate (known-length or unknown-length chunked/HTTP/2).
    /// False when it cannot be held (no body runtime, no spool budget): nothing was taken then.
    private func collectResponsePeek(
        _ head: HTTPMessageHead, original: HTTPResponseHead, isLocal: Bool,
        plan: BodyMatchPlan, limits: RulesLimits, materializeWithinRewriteCap: Bool, allowEarlyExit: Bool,
        resume: @escaping (HTTPResponseHead) -> Void
    ) -> Bool {
        guard let io = bodyIO else { return false }
        let expectedLength: Int64?
        if original.headers.contains(name: "transfer-encoding") {
            expectedLength = nil
        } else if let raw = original.headers.first(name: "content-length")?.trimmingCharacters(in: .whitespaces),
                  let parsed = Int64(raw), parsed >= 0
        {
            expectedLength = parsed
        } else {
            expectedLength = nil
        }
        let generation = attempt
        responsePeek.version = HTTPWireVersion(original.version) ?? .http1_1
        let peeker: ExchangeBodyPeeker
        do {
            peeker = try ExchangeBodyPeeker(
                loop: downstream.eventLoop, io: io, limits: limits, expectedLength: expectedLength,
                headers: original.headers.fields, direction: .response, plan: plan, cache: patternCache,
                materializeWithinRewriteCap: materializeWithinRewriteCap, allowEarlyExit: allowEarlyExit,
                changed: { [weak self] in self?.collectionChanged() },
                completed: { [weak self] completion in
                    guard let self, !self.terminal, self.attempt == generation else {
                        Self.cancelCompletion(completion)
                        return
                    }
                    switch completion {
                    case .complete(let source, let peek):
                        // The resolved gate stays as `bodyGate` (it has seen the END) until the decision is applied.
                        self.responsePeek.source = source
                        self.evaluateResponse(head, original: original, isLocal: isLocal, peek: peek, resume: resume)
                    case .prefix(let source, let tail, let peek):
                        if self.bodyGate is ExchangeBodyPeeker { self.bodyGate = nil }
                        if source != nil || !tail.isEmpty {
                            let ended = tail.contains { if case .end = $0 { return true }; return false }
                            self.responsePrefix = PrefixStream(source: source, tail: tail, ended: ended)
                        }
                        self.evaluateResponse(head, original: original, isLocal: isLocal, peek: peek, resume: resume)
                    }
                },
                failed: { [weak self] failure in
                    guard let self, !self.terminal, self.attempt == generation else { return }
                    let taken = (self.bodyGate as? ExchangeBodyPeeker)?.received ?? 0
                    guard taken == 0 else {
                        // Bytes already taken from the origin can no longer be forwarded as they arrived.
                        let code: HTTPLocalFailureCode = failure == .timedOut ? .peekResponseBodyTimeout : .peekResponseBodyUnavailable
                        self.fail(status: failure == .timedOut ? .gatewayTimeout : .badGateway, code: code,
                                  message: HTTPLocalFailureText.peek(code))
                        return
                    }
                    // Nothing was taken: the response goes on with its body unknown and streams as usual.
                    if self.bodyGate is ExchangeBodyPeeker { self.bodyGate = nil }
                    self.evaluateResponse(head, original: original, isLocal: isLocal, peek: .skipped(.bodySkippedUnavailable), resume: resume)
                })
        } catch {
            return false
        }
        bodyGate = peeker
        peeker.start()
        lease?.setResponseReading(peeker.canRead)
        return true
    }

    /// Evaluates the response point in a task and continues the stage with its decision on the loop.
    private func evaluateResponse(_ head: HTTPMessageHead, original: HTTPResponseHead, isLocal: Bool, peek: BodyPeek,
                                  resume: @escaping (HTTPResponseHead) -> Void) {
        guard let rules else { return }
        let generation = attempt
        lease?.setResponseReading(false)
        rules.prepareResponseOffLoop(head, isLocalResponse: isLocal, limits: rewriteLimits, cache: patternCache, responseBody: peek,
                                     on: downstream.eventLoop).assumeIsolated().whenComplete { [weak self] result in
            guard let self, !self.terminal, self.attempt == generation, self.responseStaging else { return }
            do { try self.applyResponseRules(original, isLocal: isLocal, decided: result, resume: resume) }
            catch { self.failResponseStage(error) }
        }
    }

    // MARK: Zero-Hold StreamingBodyTap

    private func installRequestTap(headers: [HeaderField], plan: BodyMatchPlan, limits: RulesLimits, allowEarlyExit: Bool) {
        guard requestTap == nil else { return }
        let generation = attempt
        requestTap = StreamingBodyTap(
            loop: downstream.eventLoop,
            budgets: connection.environment.bodyRuntime?.budgets,
            headers: headers,
            plan: plan,
            limits: limits,
            cache: patternCache,
            allowEarlyExit: allowEarlyExit,
            onSettled: { [weak self] peek in
                guard let self, self.attempt == generation else { return }
                self.handleRequestTapSettled(peek)
            }
        )
    }

    /// Replays any request body parts that arrived before `execute()` ran (e.g. while client-app
    /// lookup held admission) into `requestTap`, right after `prepareRequest()` committed.
    func feedPendingToRequestTap() {
        guard let tap = requestTap, !requestTapFedPending else { return }
        requestTapFedPending = true
        for part in pending {
            if case .body(.byteBuffer(let bytes)) = part {
                tap.tap(bytes)
            }
        }
        if requestComplete {
            tap.finish()
        }
        if let pendingPeek = deferredRequestTapPeek {
            deferredRequestTapPeek = nil
            handleRequestTapSettled(pendingPeek)
        }
    }

    private func installResponseTap(headers: [HeaderField], plan: BodyMatchPlan, limits: RulesLimits, allowEarlyExit: Bool) {
        guard responseTap == nil else { return }
        let generation = attempt
        responseTap = StreamingBodyTap(
            loop: downstream.eventLoop,
            budgets: connection.environment.bodyRuntime?.budgets,
            headers: headers,
            plan: plan,
            limits: limits,
            cache: patternCache,
            allowEarlyExit: allowEarlyExit,
            onSettled: { [weak self] peek in
                guard let self, self.attempt == generation else { return }
                self.handleResponseTapSettled(peek)
            }
        )
    }

    func flushDeferredResponseTapIfNeeded() {
        if let pendingPeek = deferredResponseTapPeek {
            deferredResponseTapPeek = nil
            handleResponseTapSettled(pendingPeek)
        }
    }

    private func handleRequestTapSettled(_ peek: BodyPeek) {
        requestTap = nil
        guard !terminal, let rules else {
            tryFinishPendingCompletion()
            return
        }
        if rules.requestDecision == nil {
            deferredRequestTapPeek = peek
            return
        }
        pendingDeferredEvaluations += 1
        rules.applyDeferredRequestBody(peek, limits: rewriteLimits, cache: patternCache, on: downstream.eventLoop)
            .assumeIsolated().whenComplete { [weak self] _ in
                guard let self else { return }
                self.pendingDeferredEvaluations -= 1
                if !self.terminal, let rules = self.rules {
                    self.recordRuleProvenanceIfChanged(rules.provenance)
                }
                self.tryFinishPendingCompletion()
            }
    }

    private func handleResponseTapSettled(_ peek: BodyPeek) {
        responseTap = nil
        guard !terminal, let rules else {
            tryFinishPendingCompletion()
            return
        }
        if rules.responseDecision == nil {
            deferredResponseTapPeek = peek
            return
        }
        pendingDeferredEvaluations += 1
        rules.applyDeferredResponseBody(peek, limits: rewriteLimits, cache: patternCache, on: downstream.eventLoop)
            .assumeIsolated().whenComplete { [weak self] _ in
                guard let self else { return }
                self.pendingDeferredEvaluations -= 1
                if !self.terminal, let rules = self.rules {
                    self.recordRuleProvenanceIfChanged(rules.provenance)
                }
                self.tryFinishPendingCompletion()
            }
    }

    func hasPendingTapWork(includeRequestTap: Bool) -> Bool {
        if pendingDeferredEvaluations > 0 { return true }
        if let responseTap, !responseTap.isSettled { return true }
        if includeRequestTap, let requestTap, !requestTap.isSettled { return true }
        return false
    }

    func releaseBodyTaps() {
        requestTap?.cancel(); requestTap = nil
        responseTap?.cancel(); responseTap = nil
        deferredRequestTapPeek = nil
        deferredResponseTapPeek = nil
    }

    // MARK: Adopting and feeding complete peeked bodies

    /// `resume` for a response whose body was peeked: whatever continues the response first takes the
    /// peeked body as its exact body (unless a gate already made a new one), as for a request.
    func adoptingPeekedResponse(_ resume: @escaping (HTTPResponseHead) -> Void, effective: HTTPMessageHead)
        -> (HTTPResponseHead) -> Void {
        guard responsePeek.source != nil else { return resume }
        return { [weak self] staged in
            self?.adoptPeekedResponse(effective)
            resume(staged)
        }
    }

    private func adoptPeekedResponse(_ head: HTTPMessageHead) {
        guard let source = responsePeek.source else { return }
        responsePeek.source = nil
        guard !terminal, exactResponse == nil else { source.cancel(); return }
        let descriptor = HTTPBodyDescriptor(length: source.size, complete: true, changed: false, trailers: source.trailers)
        acceptBody(BreakpointBodyContinuation(source: source, original: head, descriptor: descriptor, bytesChanged: false,
                                              version: responsePeek.version), direction: .response)
    }

    /// The request continues on the network: the peeked body becomes its exact body, unless a gate
    /// already handed it a new one (a full-body breakpoint's copy), when the peeked one is given up.
    func adoptPeekedRequest(_ head: HTTPMessageHead) {
        guard let source = requestPeek.source else { return }
        requestPeek.source = nil
        guard exactRequest == nil else { source.cancel(); return }
        let descriptor = HTTPBodyDescriptor(length: source.size, complete: true, changed: false, trailers: source.trailers)
        acceptBody(BreakpointBodyContinuation(source: source, original: head, descriptor: descriptor, bytesChanged: false,
                                              version: requestPeek.version), direction: .request)
    }

    /// A gate that collects the body again after a peek (a full-body breakpoint) is fed from the
    /// peeked body, one bounded read at a time, never from the wire: the client sent it once. Called
    /// whenever a gate changes; a no-op unless such a gate can take the next part.
    func feedPeeked(to gate: any ExchangeBodyGate) {
        guard let direction = gate.direction else { return }
        let slot = direction == .request ? \HTTPExchange.requestPeek : \HTTPExchange.responsePeek
        guard gate.isCollecting, !gate.receivedEnd, gate.canRead, self[keyPath: slot].feeding == nil,
              let source = self[keyPath: slot].source, let io = bodyIO else { return }
        let offset = self[keyPath: slot].fed
        guard offset < source.size else {
            self[keyPath: slot].source = nil
            gate.finishBody(trailers: source.trailers)
            source.cancel()
            return
        }
        let count = min(65_536, max(1, io.limits.ioChunkBytes), Int(source.size - offset))
        let charge: OwnedFileReservation
        do { charge = try io.budgets.reserve(category: .io, bytes: Int64(count)) }
        catch { failBody(error, direction: direction); return }
        let promise = downstream.eventLoop.makePromise(of: Data.self)
        self[keyPath: slot].feeding = promise.completeWithTask { try await source.read(offset: offset, maxBytes: count) }
        promise.futureResult.assumeIsolated().whenComplete { [weak self] result in
            defer { charge.release() }
            // Given up meanwhile (`releaseRequestPeek`): nothing more is fed.
            guard let self, self[keyPath: slot].feeding != nil, self[keyPath: slot].source != nil else { return }
            self[keyPath: slot].feeding = nil
            guard let gate = self.bodyGate, gate.direction == direction, gate.isCollecting else { return }
            switch result {
            case .failure(let error): self.failBody(error, direction: direction)
            case .success(let data) where data.isEmpty: self.failBody(OwnedFileError(.shortRead), direction: direction)
            case .success(let data):
                self[keyPath: slot].fed += Int64(data.count)
                gate.append(ByteBuffer(bytes: data))
            }
        }
    }

    /// Gives up the peeked body and an evaluation not started yet (a local route, a failure, the end of the exchange).
    func releaseRequestPeek() {
        rules?.cancelOffLoop()
        requestPeek.feeding?.cancel(); requestPeek.feeding = nil
        requestPeek.source?.cancel(); requestPeek.source = nil
        responsePeek.feeding?.cancel(); responsePeek.feeding = nil
        responsePeek.source?.cancel(); responsePeek.source = nil
    }

    // MARK: Helpers

    private static func cancelCompletion(_ completion: BodyPeekCompletion) {
        switch completion {
        case .complete(let source, _):
            source.cancel()
        case .prefix(let source, _, _):
            source?.cancel()
        }
    }

    private static func snapshotHasBodyConsumer(_ snapshot: RuleSnapshot, direction: HTTPMessageDirection) -> Bool {
        snapshot.evaluationOrder.contains { rule in
            guard !rule.actions.isEmpty, !rule.actions.allSatisfy({ $0.kind.isConnectOnly }) else { return false }
            return rule.actions.contains { action in
                switch action.kind {
                case .breakpoint(let side, _) where side == direction:
                    return true
                case .rewriteBody(let side, _) where side == direction:
                    return true
                default:
                    return false
                }
            }
        }
    }
}
