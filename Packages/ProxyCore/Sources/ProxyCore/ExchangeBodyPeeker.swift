import FlowStore
import Foundation
import NIOCore
import RulesEngine

/// Wire parts arriving after a streaming peek decided early or spilled an overflow prefix.
enum BodyTailPart: Sendable {
    case body(ByteBuffer)
    case end([HeaderField])
}

/// Result of a streaming `ExchangeBodyPeeker`: either the whole body was collected (`complete`),
/// or a partial prefix was sealed so forwarding can switch to live streaming (`prefix`).
enum BodyPeekCompletion: Sendable {
    /// Complete body collected through END. May be adopted as an exact body, rewritten, or paused in a breakpoint.
    case complete(ExactBodySource, BodyPeek)
    /// Partial prefix sealed (early decision, overflow > `conditionBodyBytes`, or streaming decode failure).
    /// Must be forwarded via `PrefixThenStreamContinuation`, never handed to body rewrites or breakpoints.
    case prefix(source: ExactBodySource?, tail: [BodyTailPart], peek: BodyPeek)
}

/// Collects a request or response body whose holding rules have body conditions (D12), scanning it
/// off the event loop in pipelined streaming mode (or via the legacy custom-decode overload used by
/// unit tests), and handing the collected body (or prefix + tail) on so wire bytes are read once.
///
/// Streaming mode supports both known-length and unknown-length (`chunked` / HTTP/2) bodies,
/// reserves a fixed 256 KiB from `.bodyScan`, bounds in-flight scan chunks via `canRead`, spills
/// cleanly to `.prefix` on early decision or overflow beyond `conditionBodyBytes` (never failing
/// with 502 on overflow), and releases every budget and file on every exit.
///
/// Deadlines: `rewriteSeconds` without a new chunk (idle), `conditionBodyTotalSeconds` (60 s) overall.
/// Confined to `loop`; off-loop work captures only `Sendable` values. No callback fires after
/// `abandon()` or after the gate resolved.
final class ExchangeBodyPeeker: ExchangeBodyGate {
    private enum Phase { case collecting, drainingPrefix, finalizing, resolved }

    private enum Mode {
        case legacy(
            decode: @Sendable (Data, [HeaderField], RulesLimits) -> BodyPeek,
            completed: (ExactBodySource, BodyPeek) -> Void
        )
        case streaming(
            allowEarlyExit: Bool,
            completed: (BodyPeekCompletion) -> Void
        )
    }

    static let scanBudgetBytes: Int64 = 262_144
    private static let maxQueuedScanChunks = 2
    private static let maxQueuedScanBytes = 131_072

    /// `BodyPeek.decode` with the run's limits; injectable so tests can observe where it runs.
    static let standardDecode: @Sendable (Data, [HeaderField], RulesLimits) -> BodyPeek = {
        BodyPeek.decode($0, headers: $1, limits: $2)
    }

    private let loop: EventLoop
    private let messageDirection: HTTPMessageDirection
    private let io: BodyFileIO
    private let limits: RulesLimits
    private let expectedLength: Int64?
    private let headers: [HeaderField]
    private let mode: Mode
    private let changed: () -> Void
    private let failed: (BodyRewriteFailure) -> Void

    private var phase = Phase.collecting
    private var collector: BreakpointBodyCollector?
    /// Body bytes taken from the peer so far.
    private(set) var received: Int64 = 0
    private(set) var receivedEnd = false
    private var timer: Scheduled<Void>?
    private var overallTimer: Scheduled<Void>?
    private var deadlineGeneration = 0

    // Legacy decode state
    private var collected: ExactBodySource?
    private var decoding: Task<Void, Never>?

    // Streaming collect-and-scan state
    private var worker: StreamingScanWorker?
    private var scanUnavailable = false
    private var scanStopped = false
    private var scanTerminalPeek: BodyPeek?
    private var queuedScanChunks = 0
    private var queuedScanBytes = 0
    private var inFlightScanCount = 0
    private var lastScanTask: Task<Void, Never>?
    private var drainingPeek: BodyPeek?
    private var pendingTail: [BodyTailPart] = []
    private var finishingSource: ExactBodySource?
    private var finishingPeek: BodyPeek?

    var direction: HTTPMessageDirection? { messageDirection }
    var isCollecting: Bool { phase == .collecting || phase == .drainingPrefix }
    var canRead: Bool {
        guard phase == .collecting, !receivedEnd, collector?.canRead == true else { return false }
        if case .streaming = mode {
            return queuedScanChunks < Self.maxQueuedScanChunks && queuedScanBytes < Self.maxQueuedScanBytes
        }
        return true
    }
    var timerCount: Int { loop.preconditionInEventLoop(); return timer == nil ? 0 : 1 }
    var overallTimerCount: Int { loop.preconditionInEventLoop(); return overallTimer == nil ? 0 : 1 }

    /// Legacy / test custom-decode initializer: known length within `conditionBodyBytes`, reserving
    /// `.editor` memory when decoding the completed body off the event loop.
    init(loop: EventLoop, io: BodyFileIO, limits: RulesLimits, expectedLength: Int64, headers: [HeaderField],
         direction: HTTPMessageDirection = .request,
         decode: @escaping @Sendable (Data, [HeaderField], RulesLimits) -> BodyPeek = ExchangeBodyPeeker.standardDecode,
         changed: @escaping () -> Void,
         completed: @escaping (_ collected: ExactBodySource, _ peek: BodyPeek) -> Void,
         failed: @escaping (BodyRewriteFailure) -> Void) throws {
        guard expectedLength <= Int64(limits.conditionBodyBytes) else { throw BodyRewriteFailure.tooLarge }
        self.loop = loop; self.io = io; self.limits = limits; self.messageDirection = direction
        self.expectedLength = expectedLength; self.headers = headers
        self.mode = .legacy(decode: decode, completed: completed)
        self.changed = changed; self.failed = failed
        collector = try BreakpointBodyCollector(expectedLength: expectedLength, io: io)
    }

    /// Streaming collect-and-scan initializer: supports known-length and unknown-length (`nil`)
    /// bodies, reserves a bounded 256 KiB from `.bodyScan`, and emits `.complete` or `.prefix`.
    /// If `.bodyScan` is exhausted, no spool is created and `start()` degrades immediately to
    /// `.prefix(source: nil, tail: [], peek: .skipped(.bodySkippedUnavailable))`.
    init(loop: EventLoop, io: BodyFileIO, limits: RulesLimits, expectedLength: Int64?, headers: [HeaderField],
         direction: HTTPMessageDirection = .request,
         plan: BodyMatchPlan,
         cache: PatternCache,
         materializeWithinRewriteCap: Bool = false,
         allowEarlyExit: Bool = false,
         changed: @escaping () -> Void,
         completed: @escaping (BodyPeekCompletion) -> Void,
         failed: @escaping (BodyRewriteFailure) -> Void) throws {
        let cap = min(Int64(limits.conditionBodyBytes), Int64(io.limits.breakpointBodyBytes))
        if let expectedLength {
            guard expectedLength >= 0 else { throw BodyRewriteFailure.unavailable }
            guard expectedLength <= cap else { throw BodyRewriteFailure.tooLarge }
        }
        self.loop = loop; self.io = io; self.limits = limits; self.messageDirection = direction
        self.expectedLength = expectedLength; self.headers = headers
        self.mode = .streaming(allowEarlyExit: allowEarlyExit, completed: completed)
        self.changed = changed; self.failed = failed

        let reservation: OwnedFileReservation
        do {
            reservation = try io.budgets.reserve(category: .bodyScan, bytes: Self.scanBudgetBytes)
        } catch {
            self.scanUnavailable = true
            return
        }
        do {
            self.collector = try BreakpointBodyCollector(expectedLength: expectedLength, io: io)
        } catch {
            reservation.release()
            throw error
        }
        self.worker = StreamingScanWorker(
            headers: headers,
            plan: plan,
            limits: limits,
            cache: cache,
            materializeWithinRewriteCap: materializeWithinRewriteCap,
            allowEarlyExit: allowEarlyExit,
            reservation: reservation
        )
    }

    /// Arms the idle and the overall deadline, and lets the owner route queued parts.
    func start() {
        loop.preconditionInEventLoop()
        guard phase == .collecting, timer == nil else { return }
        if scanUnavailable {
            resolve()
            if case .streaming(_, let completed) = mode {
                completed(.prefix(source: nil, tail: [], peek: .skipped(.bodySkippedUnavailable)))
            }
            return
        }
        armDeadline()
        overallTimer = loop.assumeIsolated().scheduleTask(in: .seconds(ExchangeBodyRewriter.deadlineSeconds(limits.conditionBodyTotalSeconds))) { [weak self] in
            guard let self, self.phase == .collecting else { return }
            self.overallTimer = nil
            self.fail(.timedOut)
        }
        changed()
    }

    private func armDeadline() {
        timer?.cancel()
        deadlineGeneration += 1
        let generation = deadlineGeneration
        timer = loop.assumeIsolated().scheduleTask(in: .seconds(ExchangeBodyRewriter.deadlineSeconds(limits.rewriteSeconds))) { [weak self] in
            guard let self, self.phase == .collecting, self.deadlineGeneration == generation else { return }
            self.timer = nil
            self.fail(.timedOut)
        }
    }

    @discardableResult
    func append(_ bytes: ByteBuffer) -> EventLoopFuture<Void> {
        loop.preconditionInEventLoop()
        guard isCollecting, !receivedEnd else { return loop.makeFailedFuture(OwnedFileError(.cancelled)) }
        let count = Int64(bytes.readableBytes)
        if let expectedLength, received + count > expectedLength {
            received += count
            fail(.tooLarge)
            return loop.makeFailedFuture(OwnedFileError(.fileTooLarge))
        }
        if phase == .drainingPrefix {
            received += count
            if count > 0 {
                pendingTail.append(.body(ByteBuffer(bytes: bytes.readableBytesView)))
            }
            return loop.makeSucceededVoidFuture()
        }
        guard let collector else { return loop.makeFailedFuture(OwnedFileError(.cancelled)) }

        if case .streaming(let allowEarlyExit, _) = mode {
            let cap = min(Int64(limits.conditionBodyBytes), Int64(io.limits.breakpointBodyBytes))
            if received + count > cap {
                received += count
                if count > 0 {
                    pendingTail.append(.body(ByteBuffer(bytes: bytes.readableBytesView)))
                }
                beginDrainPrefix(peek: .skipped(.bodyTooLarge))
                return loop.makeSucceededVoidFuture()
            }
            received += count
            if count > 0, timer != nil { armDeadline() }
            let future = collector.append(bytes)
            future.assumeIsolated().whenComplete { [weak self] result in
                guard let self else { return }
                if self.phase == .collecting {
                    if case .failure(let error) = result { self.failBodyCallback(error, operation: nil) }
                    else { self.changed() }
                }
            }
            if count > 0, !scanStopped, let worker {
                enqueueScan(Data(bytes.readableBytesView), byteCount: Int(count), allowEarlyExit: allowEarlyExit, worker: worker)
            }
            changed()
            return future
        }

        // Legacy mode
        received += count
        if count > 0, timer != nil { armDeadline() }
        let future = collector.append(bytes)
        future.assumeIsolated().whenComplete { [weak self] result in
            guard let self, self.phase == .collecting else { return }
            if case .failure(let error) = result { self.failBodyCallback(error, operation: nil) } else { self.changed() }
        }
        changed()
        return future
    }

    func finishBody(trailers: [HeaderField]) {
        loop.preconditionInEventLoop()
        guard isCollecting, !receivedEnd else { return }
        receivedEnd = true
        if phase == .drainingPrefix {
            pendingTail.append(.end(trailers))
            return
        }
        guard let collector else { return }

        switch mode {
        case .legacy:
            collector.finish(trailers: trailers).assumeIsolated().whenComplete { [weak self] result in
                guard let self, self.phase == .collecting else {
                    if case .success(let source) = result { source.cancel() }
                    return
                }
                switch result {
                case .failure(let error): self.failBodyCallback(error, operation: nil)
                case .success(let source):
                    self.collector = nil
                    self.timer?.cancel(); self.timer = nil
                    self.overallTimer?.cancel(); self.overallTimer = nil
                    self.collected = source
                    self.phase = .finalizing
                    self.changed()
                    // The owner may have reacted to `changed` by giving everything up.
                    if self.phase == .finalizing { self.beginLegacyDecode(source) }
                }
            }
            changed()

        case .streaming:
            phase = .finalizing
            timer?.cancel(); timer = nil
            overallTimer?.cancel(); overallTimer = nil
            changed()
            guard phase == .finalizing else { return }
            collector.finish(trailers: trailers).assumeIsolated().whenComplete { [weak self] result in
                guard let self, self.phase == .finalizing else {
                    if case .success(let source) = result { source.cancel() }
                    return
                }
                self.collector = nil
                switch result {
                case .failure(let error):
                    self.fail((error as? OwnedFileError)?.code == .fileTooLarge ? .tooLarge : .unavailable)
                case .success(let source):
                    self.finishingSource = source
                    self.tryCompleteStreaming()
                }
            }
            if let terminal = scanTerminalPeek {
                finishingPeek = terminal
                scanStopped = true
                releaseWorkerIfIdle()
                tryCompleteStreaming()
            } else if received == 0 {
                finishingPeek = .empty
                scanStopped = true
                worker?.markCancelled()
                releaseWorkerIfIdle()
                tryCompleteStreaming()
            } else if let worker {
                inFlightScanCount += 1
                let previous = lastScanTask
                let promise = loop.makePromise(of: BodyPeek.self)
                lastScanTask = promise.completeWithTask {
                    if let previous { await previous.value }
                    return await worker.finish()
                }
                promise.futureResult.assumeIsolated().whenComplete { [weak self] result in
                    guard let self else { return }
                    self.inFlightScanCount -= 1
                    self.scanStopped = true
                    self.releaseWorkerIfIdle()
                    guard self.phase == .finalizing else { return }
                    switch result {
                    case .success(let peek): self.finishingPeek = peek
                    case .failure: self.finishingPeek = .skipped(.bodySkippedUnavailable)
                    }
                    self.tryCompleteStreaming()
                }
            } else {
                finishingPeek = .skipped(.bodySkippedUnavailable)
                tryCompleteStreaming()
            }
        }
    }

    func failBodyCallback(_ error: Error, operation: UUID?) {
        loop.preconditionInEventLoop()
        guard isCollecting else { return }
        fail((error as? OwnedFileError)?.code == .fileTooLarge ? .tooLarge : .unavailable)
    }

    func abandon() {
        loop.preconditionInEventLoop()
        guard phase != .resolved else { return }
        resolve()
    }

    // MARK: Streaming scan helpers

    private func enqueueScan(_ data: Data, byteCount: Int, allowEarlyExit: Bool, worker: StreamingScanWorker) {
        queuedScanChunks += 1
        queuedScanBytes += byteCount
        inFlightScanCount += 1
        let previous = lastScanTask
        let promise = loop.makePromise(of: StreamingBodyEvaluator.FeedOutcome.self)
        lastScanTask = promise.completeWithTask {
            if let previous { await previous.value }
            return await worker.feed(data)
        }
        promise.futureResult.assumeIsolated().whenComplete { [weak self] result in
            guard let self else { return }
            self.queuedScanChunks -= 1
            self.queuedScanBytes -= byteCount
            self.inFlightScanCount -= 1
            self.releaseWorkerIfIdle()
            guard self.phase == .collecting else { return }
            switch result {
            case .failure:
                self.scanStopped = true
                self.scanTerminalPeek = .skipped(.bodySkippedUnavailable)
                self.worker?.markCancelled()
                self.releaseWorkerIfIdle()
                self.changed()
            case .success(.needMore):
                self.changed()
            case .success(.overflowTooLarge):
                self.beginDrainPrefix(peek: .skipped(.bodyTooLarge))
            case .success(.earlyDecided(let peek)):
                if allowEarlyExit {
                    self.beginDrainPrefix(peek: peek)
                } else {
                    self.scanStopped = true
                    self.scanTerminalPeek = peek
                    self.worker?.markCancelled()
                    self.releaseWorkerIfIdle()
                    self.changed()
                }
            case .success(.failed(let code)):
                if allowEarlyExit || self.expectedLength == nil {
                    self.beginDrainPrefix(peek: .skipped(code))
                } else {
                    self.scanStopped = true
                    self.scanTerminalPeek = .skipped(code)
                    self.worker?.markCancelled()
                    self.releaseWorkerIfIdle()
                    self.changed()
                }
            }
        }
    }

    private func beginDrainPrefix(peek: BodyPeek) {
        guard phase == .collecting else { return }
        phase = .drainingPrefix
        drainingPeek = peek
        scanStopped = true
        worker?.markCancelled()
        timer?.cancel(); timer = nil
        overallTimer?.cancel(); overallTimer = nil
        releaseWorkerIfIdle()
        changed()
        guard phase == .drainingPrefix else { return }

        guard let collector, collector.receivedBytes > 0 else {
            self.collector?.cancel()
            self.collector = nil
            // Defer by one event-loop turn so any remaining parts in the current read batch or
            // `collectionChanged` loop are captured into `pendingTail` in strict FIFO order.
            loop.assumeIsolated().execute { [weak self] in
                guard let self, self.phase == .drainingPrefix, let peek = self.drainingPeek else { return }
                let tail = self.pendingTail
                self.pendingTail.removeAll()
                self.resolve()
                if case .streaming(_, let completed) = self.mode {
                    completed(.prefix(source: nil, tail: tail, peek: peek))
                }
            }
            return
        }

        collector.finishPrefix(trailers: []).assumeIsolated().whenComplete { [weak self] result in
            guard let self, self.phase == .drainingPrefix, let peek = self.drainingPeek else {
                if case .success(let source) = result { source.cancel() }
                return
            }
            self.collector = nil
            switch result {
            case .failure(let error):
                self.fail((error as? OwnedFileError)?.code == .fileTooLarge ? .tooLarge : .unavailable)
            case .success(let source):
                let tail = self.pendingTail
                self.pendingTail.removeAll()
                self.resolve()
                if case .streaming(_, let completed) = self.mode {
                    completed(.prefix(source: source, tail: tail, peek: peek))
                } else {
                    source.cancel()
                }
            }
        }
    }

    private func tryCompleteStreaming() {
        guard phase == .finalizing, let source = finishingSource, let peek = finishingPeek else { return }
        finishingSource = nil
        finishingPeek = nil
        resolve()
        if case .streaming(_, let completed) = mode {
            completed(.complete(source, peek))
        } else {
            source.cancel()
        }
    }

    // MARK: Legacy decode

    /// Reads and decodes the collected body in a task. The memory it needs (the wire bytes plus the
    /// decoded text, each up to the cap) is reserved first; without it, or when the read fails, the
    /// peek is unknown (`bodySkippedUnavailable`) and the collected body still continues.
    private func beginLegacyDecode(_ source: ExactBodySource) {
        guard case .legacy(let decode, _) = mode else { return }
        let reservation: OwnedFileReservation
        let decodedEstimate = min(Int64(limits.conditionBodyBytes), Int64(limits.rewriteBodyBytes))
        do { reservation = try io.budgets.reserve(category: .editor, bytes: source.size + 2 * decodedEstimate) }
        catch { handLegacy(.skipped(.bodySkippedUnavailable)); return }
        let headers = self.headers, limits = self.limits, size = source.size
        let promise = loop.makePromise(of: BodyPeek.self)
        decoding = promise.completeWithTask {
            var body = Data()
            body.reserveCapacity(Int(size))
            while Int64(body.count) < size {
                try Task.checkCancellation()
                let chunk = try await source.read(offset: Int64(body.count), maxBytes: 65_536)
                guard !chunk.isEmpty else { throw OwnedFileError(.shortRead) }
                body.append(chunk)
            }
            return decode(body, headers, limits)
        }
        promise.futureResult.assumeIsolated().whenComplete { [weak self] result in
            // The task has settled: nothing reads the source any more.
            reservation.release()
            guard let self, self.phase == .finalizing else { return }
            self.decoding = nil
            switch result {
            case .success(let peek): self.handLegacy(peek)
            case .failure: self.handLegacy(.skipped(.bodySkippedUnavailable))
            }
        }
    }

    private func handLegacy(_ peek: BodyPeek) {
        guard let source = collected else { assertionFailure("a peek hands on the collected body"); return }
        collected = nil
        resolve()
        if case .legacy(_, let completed) = mode {
            completed(source, peek)
        } else {
            source.cancel()
        }
    }

    private func fail(_ failure: BodyRewriteFailure) {
        guard phase != .resolved else { return }
        resolve()
        failed(failure)
    }

    private func releaseWorkerIfIdle() {
        if inFlightScanCount == 0 && (scanStopped || phase == .resolved) {
            worker?.releaseReservation()
            worker = nil
            lastScanTask = nil
        }
    }

    /// Releases what this gate owns. In-flight decode/scan work keeps its reservation until it settles.
    private func resolve() {
        phase = .resolved
        scanStopped = true
        worker?.markCancelled()
        collector?.cancel(); collector = nil
        timer?.cancel(); timer = nil
        overallTimer?.cancel(); overallTimer = nil
        decoding?.cancel(); decoding = nil
        collected?.cancel(); collected = nil
        finishingSource?.cancel(); finishingSource = nil
        finishingPeek = nil
        drainingPeek = nil
        pendingTail.removeAll()
        releaseWorkerIfIdle()
    }
}
