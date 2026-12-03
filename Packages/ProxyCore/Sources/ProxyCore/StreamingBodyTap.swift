import FlowStore
import Foundation
import NIOCore
import os
import RulesEngine

/// Serial off-loop worker driving a single non-`Sendable` `StreamingBodyEvaluator` inside actor
/// isolation. Owns the bounded `.bodyScan` reservation so the budget stays charged until the last
/// in-flight scan task finishes, even after cancellation.
actor StreamingScanWorker {
    private let evaluator: StreamingBodyEvaluator
    private let cancelled = OSAllocatedUnfairLock(initialState: false)
    private let reservation: OwnedFileReservation?

    init(
        headers: [HeaderField],
        plan: BodyMatchPlan,
        limits: RulesLimits,
        cache: PatternCache,
        materializeWithinRewriteCap: Bool,
        allowEarlyExit: Bool,
        reservation: OwnedFileReservation?
    ) {
        self.evaluator = StreamingBodyEvaluator(
            headers: headers,
            plan: plan,
            limits: limits,
            cache: cache,
            materializeWithinRewriteCap: materializeWithinRewriteCap,
            allowEarlyExit: allowEarlyExit
        )
        self.reservation = reservation
    }

    deinit {
        reservation?.release()
    }

    nonisolated func markCancelled() {
        cancelled.withLock { $0 = true }
    }

    nonisolated func releaseReservation() {
        reservation?.release()
    }

    func feed(_ data: Data) -> StreamingBodyEvaluator.FeedOutcome {
        let cancelled = self.cancelled
        return evaluator.feed(data, isCancelled: { cancelled.withLock { $0 } })
    }

    func finish() -> BodyPeek {
        let cancelled = self.cancelled
        return evaluator.finish(isCancelled: { cancelled.withLock { $0 } })
    }
}

/// Lock-protected FIFO chunk queue shared between the event-loop producer (`StreamingBodyTap`)
/// and its single background consumer task. Decrements `queuedBytes` immediately on pop so fast
/// bursts (such as localhost loopback) drain without waiting on per-chunk event-loop round trips.
private final class TapQueue: Sendable {
    struct State: Sendable {
        var chunks: [Data] = []
        var headIndex = 0
        var queuedBytes = 0
        var finishRequested = false
        var stopped = false
        var draining = false
    }

    let state = OSAllocatedUnfairLock(initialState: State())
}

/// Zero-Hold observation-only body tap for rules that only annotate (`mark`, `comment`, response
/// `hide`, or `completion`-only rules). Never installs as `bodyGate`, never allocates a spool file,
/// and never backpressures or delays wire forwarding.
///
/// Confined to `loop` for all external calls; scanning runs off-loop in strict FIFO order on a
/// `StreamingScanWorker`, reserving a fixed 256 KiB from `.bodyScan`. If `.bodyScan` is full,
/// resolves with `.skipped(.bodySkippedUnavailable)`. If wire chunks outpace background scanning
/// past `maxQueuedBytes`, drops scanning for this flow and resolves with `.skipped(.bodySkippedBusy)`
/// without slowing the wire.
final class StreamingBodyTap {
    static let scanBudgetBytes: Int64 = 262_144
    static let defaultMaxQueuedBytes = 4 * 1_048_576

    private let loop: EventLoop
    private let limits: RulesLimits
    private let maxQueuedBytes: Int
    private let onSettled: (BodyPeek) -> Void
    private let queue = TapQueue()
    private var worker: StreamingScanWorker?
    private var totalRawBytes: Int64 = 0
    private var activeDrains = 0
    private var finishRequested = false
    private var settled = false
    private var cancelled = false
    private var unavailable = false

    var isSettled: Bool {
        loop.preconditionInEventLoop()
        return settled
    }

    init(
        loop: EventLoop,
        budgets: OwnedFileBudgets?,
        headers: [HeaderField],
        plan: BodyMatchPlan,
        limits: RulesLimits,
        cache: PatternCache,
        allowEarlyExit: Bool = true,
        maxQueuedBytes: Int = StreamingBodyTap.defaultMaxQueuedBytes,
        onSettled: @escaping (BodyPeek) -> Void
    ) {
        loop.preconditionInEventLoop()
        self.loop = loop
        self.limits = limits
        self.maxQueuedBytes = max(1, maxQueuedBytes)
        self.onSettled = onSettled
        let reservation: OwnedFileReservation?
        if let budgets {
            do {
                reservation = try budgets.reserve(category: .bodyScan, bytes: Self.scanBudgetBytes)
            } catch {
                self.unavailable = true
                loop.assumeIsolated().execute { [weak self] in
                    self?.settle(.skipped(.bodySkippedUnavailable))
                }
                return
            }
        } else {
            reservation = nil
        }
        self.worker = StreamingScanWorker(
            headers: headers,
            plan: plan,
            limits: limits,
            cache: cache,
            materializeWithinRewriteCap: false,
            allowEarlyExit: allowEarlyExit,
            reservation: reservation
        )
    }

    func tap(_ bytes: ByteBuffer) {
        loop.preconditionInEventLoop()
        guard !settled, !finishRequested, !cancelled else { return }
        let count = bytes.readableBytes
        guard count > 0 else { return }
        if unavailable {
            settle(.skipped(.bodySkippedUnavailable))
            return
        }
        guard let worker else {
            settle(.skipped(.bodySkippedUnavailable))
            return
        }
        if totalRawBytes + Int64(count) > Int64(limits.conditionBodyBytes) {
            stopQueue()
            worker.markCancelled()
            settle(.skipped(.bodyTooLarge))
            return
        }
        let maxQueued = self.maxQueuedBytes
        let data = Data(bytes.readableBytesView)
        enum EnqueueResult { case enqueued(startDrain: Bool), busy, alreadyStopped }
        let result: EnqueueResult = queue.state.withLock { inner in
            guard !inner.stopped else { return .alreadyStopped }
            if inner.queuedBytes + count > maxQueued {
                inner.stopped = true
                inner.chunks.removeAll()
                inner.headIndex = 0
                inner.queuedBytes = 0
                return .busy
            }
            inner.chunks.append(data)
            inner.queuedBytes += count
            if inner.draining {
                return .enqueued(startDrain: false)
            }
            inner.draining = true
            return .enqueued(startDrain: true)
        }
        switch result {
        case .alreadyStopped:
            return
        case .busy:
            // Never backpressure wire forwarding: drop scanning for this flow instead.
            worker.markCancelled()
            settle(.skipped(.bodySkippedBusy))
        case .enqueued(let startDrain):
            totalRawBytes += Int64(count)
            if startDrain {
                startDrainTask(worker: worker)
            }
        }
    }

    func finish() {
        loop.preconditionInEventLoop()
        guard !settled, !finishRequested, !cancelled else { return }
        finishRequested = true
        if unavailable {
            settle(.skipped(.bodySkippedUnavailable))
            return
        }
        guard totalRawBytes > 0 else {
            stopQueue()
            settle(.empty)
            return
        }
        guard let worker else {
            settle(.skipped(.bodySkippedUnavailable))
            return
        }
        let shouldStart: Bool = queue.state.withLock { inner in
            guard !inner.stopped else { return false }
            inner.finishRequested = true
            if inner.draining { return false }
            inner.draining = true
            return true
        }
        if shouldStart {
            startDrainTask(worker: worker)
        }
    }

    func cancel() {
        loop.preconditionInEventLoop()
        guard !cancelled else { return }
        cancelled = true
        settled = true
        stopQueue()
        worker?.markCancelled()
        releaseWorkerIfIdle()
    }

    private func startDrainTask(worker: StreamingScanWorker) {
        activeDrains += 1
        let queue = self.queue
        let promise = loop.makePromise(of: BodyPeek?.self)
        promise.completeWithTask {
            while true {
                enum Next { case chunk(Data), finish, idle }
                let next: Next = queue.state.withLock { inner in
                    if inner.stopped {
                        inner.draining = false
                        return .idle
                    }
                    if inner.headIndex < inner.chunks.count {
                        let chunk = inner.chunks[inner.headIndex]
                        inner.headIndex += 1
                        inner.queuedBytes -= chunk.count
                        if inner.headIndex >= 32 && inner.headIndex * 2 >= inner.chunks.count {
                            inner.chunks.removeFirst(inner.headIndex)
                            inner.headIndex = 0
                        }
                        return .chunk(chunk)
                    }
                    inner.chunks.removeAll(keepingCapacity: true)
                    inner.headIndex = 0
                    if inner.finishRequested {
                        inner.stopped = true
                        inner.draining = false
                        return .finish
                    }
                    inner.draining = false
                    return .idle
                }
                switch next {
                case .idle:
                    return nil
                case .chunk(let data):
                    switch await worker.feed(data) {
                    case .needMore:
                        continue
                    case .overflowTooLarge:
                        queue.state.withLock { inner in
                            inner.stopped = true
                            inner.draining = false
                            inner.chunks.removeAll()
                            inner.headIndex = 0
                            inner.queuedBytes = 0
                        }
                        return .skipped(.bodyTooLarge)
                    case .earlyDecided(let peek):
                        queue.state.withLock { inner in
                            inner.stopped = true
                            inner.draining = false
                            inner.chunks.removeAll()
                            inner.headIndex = 0
                            inner.queuedBytes = 0
                        }
                        return peek
                    case .failed(let code):
                        queue.state.withLock { inner in
                            inner.stopped = true
                            inner.draining = false
                            inner.chunks.removeAll()
                            inner.headIndex = 0
                            inner.queuedBytes = 0
                        }
                        return .skipped(code)
                    }
                case .finish:
                    return await worker.finish()
                }
            }
        }
        promise.futureResult.assumeIsolated().whenComplete { [weak self] result in
            guard let self else { return }
            self.activeDrains -= 1
            guard !self.settled, !self.cancelled else {
                self.releaseWorkerIfIdle()
                return
            }
            switch result {
            case .failure:
                self.settle(.skipped(.bodySkippedUnavailable))
            case .success(let maybePeek):
                if let peek = maybePeek {
                    self.settle(peek)
                } else {
                    let restart = self.queue.state.withLock { inner -> Bool in
                        guard !inner.stopped, !inner.draining else { return false }
                        if inner.headIndex < inner.chunks.count || inner.finishRequested {
                            inner.draining = true
                            return true
                        }
                        return false
                    }
                    if restart, let worker = self.worker {
                        self.startDrainTask(worker: worker)
                    } else {
                        self.releaseWorkerIfIdle()
                    }
                }
            }
        }
    }

    private func stopQueue() {
        queue.state.withLock { inner in
            inner.stopped = true
            inner.chunks.removeAll()
            inner.headIndex = 0
            inner.queuedBytes = 0
        }
    }

    private func settle(_ peek: BodyPeek) {
        guard !settled, !cancelled else { return }
        settled = true
        stopQueue()
        worker?.markCancelled()
        releaseWorkerIfIdle()
        onSettled(peek)
    }

    private func releaseWorkerIfIdle() {
        if activeDrains == 0 && (settled || cancelled) {
            worker?.releaseReservation()
            worker = nil
        }
    }
}
