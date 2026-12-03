import FlowStore
import Foundation
import NIOCore
import os
import RulesEngine

enum BodyTailPart: Sendable { case body(ByteBuffer), end([HeaderField]) }
enum BodyPeekCompletion: Sendable { case complete(ExactBodySource, BodyPeek), prefix(source: ExactBodySource?, tail: [BodyTailPart], peek: BodyPeek) }
enum BodyRewriteFailure: Error, Equatable { case tooLarge, timedOut, unavailable, cancelled }
struct BodyRewriteCompletion { let continuation: BreakpointBodyContinuation, outcomes: [RuleOutcome] }
private struct WeakRef<T: AnyObject> { weak var value: T? }

actor StreamingScanWorker {
    private let evaluator: StreamingBodyEvaluator
    private let cancelled = OSAllocatedUnfairLock(initialState: false), reservation: OwnedFileReservation?
    init(headers: [HeaderField], plan: BodyMatchPlan, limits: RulesLimits, cache: PatternCache,
         materializeWithinRewriteCap: Bool, allowEarlyExit: Bool, reservation: OwnedFileReservation?) {
        self.evaluator = StreamingBodyEvaluator(headers: headers, plan: plan, limits: limits, cache: cache,
                                                materializeWithinRewriteCap: materializeWithinRewriteCap, allowEarlyExit: allowEarlyExit)
        self.reservation = reservation
    }
    deinit { reservation?.release() }
    nonisolated func markCancelled() { cancelled.withLock { $0 = true } }
    nonisolated func releaseReservation() { reservation?.release() }
    func feed(_ data: Data) -> StreamingBodyEvaluator.FeedOutcome { evaluator.feed(data, isCancelled: { [cancelled] in cancelled.withLock { $0 } }) }
    func finish() -> BodyPeek { evaluator.finish(isCancelled: { [cancelled] in cancelled.withLock { $0 } }) }
}

final class BodyDeadlines {
    private let loop: EventLoop, idleSeconds: Int64, totalSeconds: Int64
    private var idleTimer: Scheduled<Void>?, totalTimer: Scheduled<Void>?, generation = 0, active = false
    init(loop: EventLoop, idleSeconds: Int, totalSeconds: Int) {
        (self.loop, self.idleSeconds, self.totalSeconds) = (loop, Int64(min(max(idleSeconds, 1), 86_400)), Int64(min(max(totalSeconds, 1), 86_400)))
    }
    func start(onTimeout: @escaping () -> Void) {
        guard !active else { return }
        active = true
        armIdle(onTimeout: onTimeout)
        totalTimer = loop.assumeIsolated().scheduleTask(in: .seconds(totalSeconds)) { [weak self] in
            guard let self, self.active else { return }
            self.totalTimer = nil
            onTimeout()
        }
    }
    func touch(onTimeout: @escaping () -> Void) { if active, idleTimer != nil { armIdle(onTimeout: onTimeout) } }
    private func armIdle(onTimeout: @escaping () -> Void) {
        idleTimer?.cancel()
        generation += 1
        let gen = generation
        idleTimer = loop.assumeIsolated().scheduleTask(in: .seconds(idleSeconds)) { [weak self] in
            guard let self, self.active, self.generation == gen else { return }
            self.idleTimer = nil
            onTimeout()
        }
    }
    func cancel() {
        active = false
        idleTimer?.cancel()
        totalTimer?.cancel()
        (idleTimer, totalTimer) = (nil, nil)
    }
}

final class SpoolPump {
    var spool: ExactBodySpool?
    private let deadlines: BodyDeadlines?
    init(spool: ExactBodySpool? = nil, deadlines: BodyDeadlines? = nil) { (self.spool, self.deadlines) = (spool, deadlines) }
    var canRead: Bool { spool?.canRead == true }
    var receivedBytes: Int64 { spool?.receivedBytes ?? 0 }
    func start(onTimeout: @escaping () -> Void) { deadlines?.start(onTimeout: onTimeout) }
    func cancelDeadlines() { deadlines?.cancel() }
    func append(
        _ bytes: ByteBuffer, onTimeout: @escaping () -> Void = {}, isActive: @escaping () -> Bool,
        onError: @escaping (Error) -> Void, onChanged: @escaping () -> Void
    ) -> EventLoopFuture<Void>? {
        guard let spool else { return nil }
        if bytes.readableBytes > 0 { deadlines?.touch(onTimeout: onTimeout) }
        let future = spool.append(bytes)
        future.assumeIsolated().whenComplete { result in
            guard isActive() else { return }
            if case .failure(let error) = result { onError(error) } else { onChanged() }
        }
        return future
    }
    func finish(
        trailers: [HeaderField], prefix: Bool = false, isActive: @escaping () -> Bool,
        onError: @escaping (Error) -> Void, onSuccess: @escaping (ExactBodySource) -> Void
    ) {
        guard let spool else { return }
        spool.finish(trailers: trailers, prefix: prefix).assumeIsolated().whenComplete { [weak self] result in
            guard isActive() else {
                if case .success(let source) = result { source.cancel() }
                return
            }
            self?.spool = nil
            switch result {
            case .failure(let error): onError(error)
            case .success(let source): onSuccess(source)
            }
        }
    }
    func cancel() {
        deadlines?.cancel()
        spool?.cancel()
        spool = nil
    }
}

final class ScanPump {
    static let budgetBytes: Int64 = 262_144
    private var worker: StreamingScanWorker?, continuation: AsyncStream<Data>.Continuation?, task: Task<Void, Never>?
    var hasContinuation: Bool { continuation != nil }
    init(
        loop: EventLoop, worker: StreamingScanWorker, onChunk: (@Sendable (Data) -> Void)? = nil,
        onOutcome: ((StreamingBodyEvaluator.FeedOutcome, Int) -> Bool)? = nil, onFinish: @escaping (BodyPeek) -> Void
    ) {
        self.worker = worker
        let (stream, cont) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        self.continuation = cont
        let owner = NIOLoopBound(WeakRef(value: self), eventLoop: loop)
        let callbacks = NIOLoopBound((onOutcome, onFinish), eventLoop: loop), perChunk = onOutcome != nil
        self.task = Task {
            var early: BodyPeek?
            for await data in stream {
                onChunk?(data)
                let outcome = await worker.feed(data), count = data.count
                if perChunk {
                    loop.execute { _ = owner.value.value.map { _ in callbacks.value.0?(outcome, count) } }
                } else {
                    switch outcome {
                    case .needMore: continue
                    case .overflowTooLarge: early = .skipped(.bodyTooLarge)
                    case .earlyDecided(let peek): early = peek
                    case .failed(let code): early = .skipped(code)
                    }
                    break
                }
            }
            let finalPeek = if let early { early } else { await worker.finish() }
            loop.execute {
                if let me = owner.value.value {
                    me.task = nil
                    me.worker?.releaseReservation()
                    me.worker = nil
                }
                callbacks.value.1(finalPeek)
            }
        }
    }
    func yield(_ data: Data) -> Bool {
        guard let continuation else { return false }
        if case .terminated = continuation.yield(data) { return false }
        return true
    }
    func finishInput() {
        continuation?.finish()
        continuation = nil
    }
    func cancel() {
        finishInput()
        worker?.markCancelled()
        task?.cancel()
        if task == nil {
            worker?.releaseReservation()
            worker = nil
        }
    }
}

final class StreamingBodyTap {
    static let scanBudgetBytes = ScanPump.budgetBytes, defaultMaxQueuedBytes = 4 * 1_048_576
    private let loop: EventLoop, limits: RulesLimits, maxQueuedBytes: Int, onSettled: (BodyPeek) -> Void
    private var scan: ScanPump?, totalRawBytes: Int64 = 0
    private let queuedBytes = OSAllocatedUnfairLock(initialState: 0)
    private var finishRequested = false, settled = false, cancelled = false, unavailable = false
    var isSettled: Bool {
        loop.preconditionInEventLoop()
        return settled
    }
    init(
        loop: EventLoop, budgets: OwnedFileBudgets?, headers: [HeaderField], plan: BodyMatchPlan, limits: RulesLimits,
        cache: PatternCache, allowEarlyExit: Bool = true, maxQueuedBytes: Int = StreamingBodyTap.defaultMaxQueuedBytes,
        onSettled: @escaping (BodyPeek) -> Void
    ) {
        loop.preconditionInEventLoop()
        (self.loop, self.limits, self.maxQueuedBytes, self.onSettled) = (loop, limits, max(1, maxQueuedBytes), onSettled)
        let reservation: OwnedFileReservation?
        if let budgets {
            do { reservation = try budgets.reserve(category: .bodyScan, bytes: Self.scanBudgetBytes) }
            catch {
                unavailable = true
                loop.assumeIsolated().execute { [weak self] in self?.settle(.skipped(.bodySkippedUnavailable)) }
                return
            }
        } else { reservation = nil }
        let worker = StreamingScanWorker(headers: headers, plan: plan, limits: limits, cache: cache,
                                         materializeWithinRewriteCap: false, allowEarlyExit: allowEarlyExit, reservation: reservation)
        let queued = queuedBytes
        self.scan = ScanPump(
            loop: loop, worker: worker,
            onChunk: { data in queued.withLock { $0 = max(0, $0 - data.count) } },
            onFinish: { [weak self] peek in if let self, !self.settled, !self.cancelled { self.settle(peek) } })
    }
    func tap(_ bytes: ByteBuffer) {
        loop.preconditionInEventLoop()
        let count = bytes.readableBytes
        guard !settled, !finishRequested, !cancelled, count > 0 else { return }
        guard !unavailable, let scan, scan.hasContinuation else { return settle(.skipped(.bodySkippedUnavailable)) }
        guard totalRawBytes + Int64(count) <= Int64(limits.conditionBodyBytes) else { return settle(.skipped(.bodyTooLarge)) }
        let maxQ = maxQueuedBytes
        guard queuedBytes.withLock({ q -> Bool in
            guard q + count <= maxQ else { return false }
            q += count
            return true
        }) else { return settle(.skipped(.bodySkippedBusy)) }
        totalRawBytes += Int64(count)
        _ = scan.yield(Data(bytes.readableBytesView))
    }
    func finish() {
        loop.preconditionInEventLoop()
        guard !settled, !finishRequested, !cancelled else { return }
        finishRequested = true
        if unavailable { settle(.skipped(.bodySkippedUnavailable)) }
        else if totalRawBytes == 0 { settle(.empty) }
        else { scan?.finishInput() }
    }
    func cancel() {
        loop.preconditionInEventLoop()
        guard !cancelled else { return }
        (cancelled, settled) = (true, true)
        scan?.cancel()
    }
    private func settle(_ peek: BodyPeek) {
        guard !settled, !cancelled else { return }
        settled = true
        scan?.cancel()
        onSettled(peek)
    }
}

final class ExchangeBodyPeeker: ExchangeBodyGate {
    private enum Phase { case collecting, drainingPrefix, finalizing, resolved }
    static let scanBudgetBytes = ScanPump.budgetBytes
    private let loop: EventLoop, messageDirection: HTTPMessageDirection, io: BodyFileIO, limits: RulesLimits
    private let expectedLength: Int64?, allowEarlyExit: Bool, pump: SpoolPump
    private let changed: () -> Void, completed: (BodyPeekCompletion) -> Void, failed: (BodyRewriteFailure) -> Void
    private var phase = Phase.collecting, scan: ScanPump?, finishingSource: ExactBodySource?
    private(set) var received: Int64 = 0, receivedEnd = false
    private var scanUnavailable = false, scanStopped = false, queuedScanChunks = 0, queuedScanBytes = 0
    private var scanTerminalPeek: BodyPeek?, drainingPeek: BodyPeek?, finishingPeek: BodyPeek?, pendingTail: [BodyTailPart] = []
    var direction: HTTPMessageDirection? { messageDirection }
    var isCollecting: Bool { phase == .collecting || phase == .drainingPrefix }
    var canRead: Bool { phase == .collecting && !receivedEnd && pump.canRead && queuedScanChunks < 2 && queuedScanBytes < 131_072 }
    init(
        loop: EventLoop, io: BodyFileIO, limits: RulesLimits, expectedLength: Int64?, headers: [HeaderField],
        direction: HTTPMessageDirection = .request, plan: BodyMatchPlan, cache: PatternCache,
        materializeWithinRewriteCap: Bool = false, allowEarlyExit: Bool = false,
        changed: @escaping () -> Void, completed: @escaping (BodyPeekCompletion) -> Void, failed: @escaping (BodyRewriteFailure) -> Void
    ) throws {
        let cap = min(Int64(limits.conditionBodyBytes), Int64(io.limits.breakpointBodyBytes))
        if let expectedLength {
            guard expectedLength >= 0 else { throw BodyRewriteFailure.unavailable }
            guard expectedLength <= cap else { throw BodyRewriteFailure.tooLarge }
        }
        (self.loop, self.io, self.limits, self.messageDirection, self.expectedLength, self.allowEarlyExit) = (loop, io, limits, direction, expectedLength, allowEarlyExit)
        (self.changed, self.completed, self.failed) = (changed, completed, failed)
        self.pump = SpoolPump(deadlines: BodyDeadlines(loop: loop, idleSeconds: limits.rewriteSeconds, totalSeconds: limits.conditionBodyTotalSeconds))
        let reservation: OwnedFileReservation
        do { reservation = try io.budgets.reserve(category: .bodyScan, bytes: Self.scanBudgetBytes) }
        catch {
            scanUnavailable = true
            return
        }
        do { pump.spool = try ExactBodySpool(expectedLength: expectedLength, io: io) }
        catch {
            reservation.release()
            throw error
        }
        let worker = StreamingScanWorker(headers: headers, plan: plan, limits: limits, cache: cache,
                                         materializeWithinRewriteCap: materializeWithinRewriteCap, allowEarlyExit: allowEarlyExit, reservation: reservation)
        self.scan = ScanPump(
            loop: loop, worker: worker,
            onOutcome: { [weak self] outcome, count in
                self?.scanChunkDone(outcome, byteCount: count)
                return true
            },
            onFinish: { [weak self] peek in self?.scanFinished(peek) })
    }
    func start() {
        loop.preconditionInEventLoop()
        guard phase == .collecting else { return }
        if scanUnavailable {
            resolve()
            return completed(.prefix(source: nil, tail: [], peek: .skipped(.bodySkippedUnavailable)))
        }
        pump.start { [weak self] in if self?.phase == .collecting { self?.fail(.timedOut) } }
        changed()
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
            if count > 0 { pendingTail.append(.body(ByteBuffer(bytes: bytes.readableBytesView))) }
            return loop.makeSucceededVoidFuture()
        }
        if received + count > min(Int64(limits.conditionBodyBytes), Int64(io.limits.breakpointBodyBytes)) {
            received += count
            if count > 0 { pendingTail.append(.body(ByteBuffer(bytes: bytes.readableBytesView))) }
            beginDrainPrefix(peek: .skipped(.bodyTooLarge))
            return loop.makeSucceededVoidFuture()
        }
        received += count
        guard let future = pump.append(
            bytes, onTimeout: { [weak self] in if self?.phase == .collecting { self?.fail(.timedOut) } },
            isActive: { [weak self] in self?.phase == .collecting },
            onError: { [weak self] in self?.failBodyCallback($0, operation: nil) },
            onChanged: { [weak self] in self?.changed() }) else { return loop.makeFailedFuture(OwnedFileError(.cancelled)) }
        if count > 0, !scanStopped, let scan, scan.yield(Data(bytes.readableBytesView)) {
            (queuedScanChunks, queuedScanBytes) = (queuedScanChunks + 1, queuedScanBytes + Int(count))
        }
        changed()
        return future
    }
    func finishBody(trailers: [HeaderField]) {
        loop.preconditionInEventLoop()
        guard isCollecting, !receivedEnd else { return }
        receivedEnd = true
        if phase == .drainingPrefix { return pendingTail.append(.end(trailers)) }
        guard pump.spool != nil else { return }
        phase = .finalizing
        pump.cancelDeadlines()
        changed()
        guard phase == .finalizing else { return }
        pump.finish(trailers: trailers, isActive: { [weak self] in self?.phase == .finalizing },
                    onError: { [weak self] in self?.fail(Self.mapError($0)) }) { [weak self] source in
            self?.finishingSource = source
            self?.tryComplete()
        }
        if let terminal = scanTerminalPeek {
            finishingPeek = terminal
            stopScan()
            tryComplete()
        } else if received == 0 {
            finishingPeek = .empty
            stopScan()
            tryComplete()
        } else if scan?.hasContinuation == true {
            scan?.finishInput()
        } else {
            finishingPeek = .skipped(.bodySkippedUnavailable)
            tryComplete()
        }
    }
    func failBodyCallback(_ error: Error, operation: UUID?) {
        loop.preconditionInEventLoop()
        if isCollecting { fail(Self.mapError(error)) }
    }
    func abandon() {
        loop.preconditionInEventLoop()
        if phase != .resolved { resolve() }
    }
    private func scanChunkDone(_ outcome: StreamingBodyEvaluator.FeedOutcome, byteCount: Int) {
        (queuedScanChunks, queuedScanBytes) = (max(0, queuedScanChunks - 1), max(0, queuedScanBytes - byteCount))
        guard phase == .collecting, !scanStopped else { return }
        switch outcome {
        case .needMore: changed()
        case .overflowTooLarge: beginDrainPrefix(peek: .skipped(.bodyTooLarge))
        case .earlyDecided(let peek): if allowEarlyExit { beginDrainPrefix(peek: peek) } else { recordTerminalScan(peek) }
        case .failed(let code):
            if allowEarlyExit || expectedLength == nil { beginDrainPrefix(peek: .skipped(code)) } else { recordTerminalScan(.skipped(code)) }
        }
    }
    private func scanFinished(_ peek: BodyPeek) {
        scanStopped = true
        guard phase == .finalizing, finishingPeek == nil else { return }
        finishingPeek = peek
        tryComplete()
    }
    private func recordTerminalScan(_ peek: BodyPeek) {
        scanTerminalPeek = peek
        stopScan()
        changed()
    }
    private func stopScan() {
        scanStopped = true
        scan?.cancel()
    }
    private func beginDrainPrefix(peek: BodyPeek) {
        guard phase == .collecting else { return }
        (phase, drainingPeek) = (.drainingPrefix, peek)
        pump.cancelDeadlines()
        stopScan()
        changed()
        guard phase == .drainingPrefix else { return }
        guard pump.receivedBytes > 0 else {
            pump.cancel()
            return loop.assumeIsolated().execute { [weak self] in
                guard let self, self.phase == .drainingPrefix, let peek = self.drainingPeek else { return }
                let tail = self.pendingTail
                self.resolve()
                self.completed(.prefix(source: nil, tail: tail, peek: peek))
            }
        }
        pump.finish(trailers: [], prefix: true, isActive: { [weak self] in self?.phase == .drainingPrefix && self?.drainingPeek != nil },
                    onError: { [weak self] in self?.fail(Self.mapError($0)) }) { [weak self] source in
            guard let self, let peek = self.drainingPeek else { return source.cancel() }
            let tail = self.pendingTail
            self.resolve()
            self.completed(.prefix(source: source, tail: tail, peek: peek))
        }
    }
    private func tryComplete() {
        guard phase == .finalizing, let source = finishingSource, let peek = finishingPeek else { return }
        (finishingSource, finishingPeek) = (nil, nil)
        resolve()
        completed(.complete(source, peek))
    }
    private func fail(_ failure: BodyRewriteFailure) {
        guard phase != .resolved else { return }
        resolve()
        failed(failure)
    }
    private func resolve() {
        phase = .resolved
        pump.cancel()
        finishingSource?.cancel()
        (finishingSource, finishingPeek, drainingPeek) = (nil, nil, nil)
        pendingTail.removeAll()
        stopScan()
    }
    fileprivate static func mapError(_ error: Error) -> BodyRewriteFailure { (error as? OwnedFileError)?.code == .fileTooLarge ? .tooLarge : .unavailable }
}

final class ExchangeBodyRewriter: ExchangeBodyGate {
    private enum Phase { case collecting, transforming, writing, resolved }
    private let loop: EventLoop, io: BodyFileIO, limits: RulesLimits, cache: PatternCache
    private let messageDirection: HTTPMessageDirection, effectiveHead: HTTPMessageHead, sourceVersion: HTTPWireVersion, pump: SpoolPump
    let steps: [BodyRewriteStep]
    private let changed: () -> Void, completed: (BodyRewriteCompletion) -> Void, failed: (BodyRewriteFailure, [RuleOutcome]) -> Void
    private var phase = Phase.collecting, collected: ExactBodySource?, received: Int64 = 0
    private(set) var receivedEnd = false
    private var transform: Task<Void, Never>?, cancelReplacement: (() -> Void)?
    var direction: HTTPMessageDirection? { messageDirection }
    var isCollecting: Bool { phase == .collecting }
    var canRead: Bool { isCollecting && !receivedEnd && pump.canRead }
    init(
        loop: EventLoop, io: BodyFileIO, limits: RulesLimits, cache: PatternCache, direction: HTTPMessageDirection,
        steps: [BodyRewriteStep], effectiveHead: HTTPMessageHead, expectedLength: Int64?, sourceVersion: HTTPWireVersion,
        collected: ExactBodySource? = nil, changed: @escaping () -> Void,
        completed: @escaping (BodyRewriteCompletion) -> Void, failed: @escaping (BodyRewriteFailure, [RuleOutcome]) -> Void
    ) throws {
        if let length = collected?.size ?? expectedLength, length > Int64(limits.rewriteBodyBytes) { throw BodyRewriteFailure.tooLarge }
        (self.loop, self.io, self.limits, self.cache, self.messageDirection, self.steps) = (loop, io, limits, cache, direction, steps)
        (self.effectiveHead, self.sourceVersion, self.changed, self.completed, self.failed) = (effectiveHead, sourceVersion, changed, completed, failed)
        self.pump = SpoolPump(spool: collected == nil ? try ExactBodySpool(expectedLength: expectedLength, io: io) : nil,
                              deadlines: BodyDeadlines(loop: loop, idleSeconds: limits.rewriteSeconds, totalSeconds: limits.rewriteTotalSeconds))
        if let collected { (self.collected, received, receivedEnd, phase) = (collected, collected.size, true, .transforming) }
    }
    func start() {
        loop.preconditionInEventLoop()
        if phase == .transforming, transform == nil, let collected {
            changed()
            if phase == .transforming { beginTransform(collected) }
            return
        }
        guard phase == .collecting else { return }
        pump.start { [weak self] in if self?.phase == .collecting { self?.fail(.timedOut) } }
        changed()
    }
    @discardableResult
    func append(_ bytes: ByteBuffer) -> EventLoopFuture<Void> {
        loop.preconditionInEventLoop()
        guard isCollecting, !receivedEnd else { return loop.makeFailedFuture(OwnedFileError(.cancelled)) }
        let count = Int64(bytes.readableBytes)
        guard received + count <= Int64(limits.rewriteBodyBytes) else {
            fail(.tooLarge)
            return loop.makeFailedFuture(OwnedFileError(.fileTooLarge))
        }
        received += count
        guard let future = pump.append(
            bytes, onTimeout: { [weak self] in if self?.phase == .collecting { self?.fail(.timedOut) } },
            isActive: { [weak self] in self?.phase == .collecting },
            onError: { [weak self] in self?.failBodyCallback($0, operation: nil) },
            onChanged: { [weak self] in self?.changed() }) else { return loop.makeFailedFuture(OwnedFileError(.cancelled)) }
        changed()
        return future
    }
    func finishBody(trailers: [HeaderField]) {
        loop.preconditionInEventLoop()
        guard isCollecting, !receivedEnd, pump.spool != nil else { return }
        receivedEnd = true
        pump.finish(trailers: trailers, isActive: { [weak self] in self?.phase == .collecting },
                    onError: { [weak self] in self?.failBodyCallback($0, operation: nil) }) { [weak self] source in
            guard let self else { return source.cancel() }
            self.pump.cancelDeadlines()
            (self.collected, self.phase) = (source, .transforming)
            self.changed()
            if self.phase == .transforming { self.beginTransform(source) }
        }
        changed()
    }
    func failBodyCallback(_ error: Error, operation: UUID?) {
        loop.preconditionInEventLoop()
        if isCollecting { fail(ExchangeBodyPeeker.mapError(error)) }
    }
    func abandon() {
        loop.preconditionInEventLoop()
        if phase != .resolved { resolve() }
    }
    private func beginTransform(_ source: ExactBodySource) {
        let reservation: OwnedFileReservation
        do {
            let (bytes, overflow) = encodingChoice == .removeEncoding
                ? source.size.addingReportingOverflow(2 * Int64(limits.rewriteBodyBytes))
                : source.size.multipliedReportingOverflow(by: 3)
            guard !overflow else { throw OwnedFileError(.capacityExceeded) }
            reservation = try io.budgets.reserve(category: .editor, bytes: bytes)
        } catch { return complete(rewritten: nil, outcomes: skipped(.bodySkippedBusy)) }
        let steps = self.steps, limits = self.limits, cache = self.cache
        let ct = effectiveHead.headers.values(for: "content-type").first
        let encs = effectiveHead.headers.values(for: "content-encoding"), ce = encs.isEmpty ? nil : encs.joined(separator: ", ")
        let promise = loop.makePromise(of: BodyRewriteResult.self)
        transform = promise.completeWithTask {
            try await BodyRewriter.apply(steps: steps, to: try await readAllExactBody(source), contentType: ct, contentEncoding: ce, limits: limits, cache: cache)
        }
        promise.futureResult.assumeIsolated().whenComplete { [weak self] result in
            guard let self, self.phase == .transforming else { return reservation.release() }
            self.transform = nil
            switch result {
            case .success(.rewritten(let data, let outcomes)): self.writeReplacement(data, outcomes: outcomes, reservation: reservation)
            case .success(.unchanged(let outcomes)):
                reservation.release()
                self.complete(rewritten: nil, outcomes: outcomes)
            case .failure:
                reservation.release()
                self.complete(rewritten: nil, outcomes: self.skipped(.bodySkippedUnavailable))
            }
        }
    }
    private func writeReplacement(_ data: Data, outcomes: [RuleOutcome], reservation: OwnedFileReservation) {
        let write: (future: EventLoopFuture<ExactBodySource>, cancel: () -> Void)
        do { write = try io.writeSpool(data: data) }
        catch {
            reservation.release()
            return complete(rewritten: nil, outcomes: skipped(.bodySkippedUnavailable))
        }
        (cancelReplacement, phase) = (write.cancel, .writing)
        write.future.assumeIsolated().whenComplete { [weak self] result in
            reservation.release()
            guard let self, self.phase == .writing else {
                if case .success(let source) = result { source.cancel() }
                return
            }
            self.cancelReplacement = nil
            switch result {
            case .success(let source): self.complete(rewritten: source, outcomes: outcomes)
            case .failure: self.complete(rewritten: nil, outcomes: self.skipped(.bodySkippedUnavailable))
            }
        }
    }
    private func skipped(_ code: RuleOutcomeCode) -> [RuleOutcome] { steps.map { .init(ruleID: $0.ruleID, code: code, actionIndex: $0.actionIndex) } }
    private var encodingChoice: BodyEncodingChoice {
        effectiveHead.headers.contains { $0.name.lowercased() == "content-encoding" && BodyContentCodec.hasRealEncoding($0.value) } ? .removeEncoding : .unchanged
    }
    private func complete(rewritten: ExactBodySource?, outcomes: [RuleOutcome]) {
        guard let original = collected else { return rewritten?.cancel() ?? () }
        collected = nil
        let changed = rewritten != nil, source = rewritten ?? original
        if changed { original.cancel() }
        resolve()
        let descriptor = HTTPBodyDescriptor(length: source.size, complete: true, changed: changed,
                                            encodingChoice: changed ? encodingChoice : .unchanged, trailers: original.trailers)
        completed(.init(continuation: .init(source: source, original: effectiveHead, descriptor: descriptor, bytesChanged: changed, version: sourceVersion), outcomes: outcomes))
    }
    private func fail(_ failure: BodyRewriteFailure) {
        guard phase != .resolved else { return }
        resolve()
        failed(failure, skipped(.rejected))
    }
    private func resolve() {
        phase = .resolved
        pump.cancel()
        transform?.cancel()
        collected?.cancel()
        cancelReplacement?()
        (transform, collected, cancelReplacement) = (nil, nil, nil)
    }
}
