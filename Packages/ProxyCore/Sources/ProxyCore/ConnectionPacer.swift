import NIOCore
import NIOSSL
import RulesEngine

enum NetworkConditionError: Error { case offline }

final class UpstreamSocketCloser: ChannelOutboundHandler {
    typealias OutboundIn = NIOAny
    private var context: ChannelHandlerContext?
    func handlerAdded(context: ChannelHandlerContext) { self.context = context }
    func handlerRemoved(context: ChannelHandlerContext) { self.context = nil }
    func closeSocket() { context?.close(promise: nil) }
}

final class ConnectionPacer: ChannelDuplexHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = NIOAny
    typealias OutboundOut = NIOAny
    enum Direction { case upload, download }
    private enum Mode { case passthrough, shaping, offline }
    private enum Item { case data(ByteBuffer, due: Duration), readComplete, inactive, endOfInput, userEvent(Any), error(Error) }
    static let sliceBytes = 16_384, maxQueuedBytes = 262_144, pausedRecheck: TimeAmount = .milliseconds(10)
    private let direction: Direction, traffic: TrafficPolicyProvider, clock: () -> Duration, random: @Sendable () -> Double
    private var context: ChannelHandlerContext?, target: (host: String, port: Int)?, seenRevision: UInt64 = 0
    private var mode = Mode.passthrough { didSet { if mode != oldValue { updateHalfClosure() } } }
    private var shaper: TrafficShaper?, queue = CircularBuffer<Item>()
    private(set) var queuedBytes = 0, autoReadHeld = false
    private var halfClosureRequested = false, raggedTLSEnd = false, readRequested = false, socketReadOwed = false, deliveredSinceComplete = false, pumping = false
    private var timer: Scheduled<Void>?, timerDeadline: NIODeadline?
    init(direction: Direction, traffic: TrafficPolicyProvider,
         clock: @escaping () -> Duration = { .nanoseconds(Int64(NIODeadline.now().uptimeNanoseconds)) },
         random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) }) {
        (self.direction, self.traffic, self.clock, self.random) = (direction, traffic, clock, random)
    }
    func bind(host: String, port: Int) {
        (target, seenRevision) = ((host, port), traffic.revision)
        resolve(closingWhenOffline: false)
    }
    func holdsAutoRead(_ enabled: Bool) -> Bool {
        guard enabled, queuedBytes >= Self.maxQueuedBytes, let context else {
            autoReadHeld = false
            return false
        }
        autoReadHeld = true
        pump(context)
        return true
    }
    func handlerAdded(context: ChannelHandlerContext) { self.context = context }
    func handlerRemoved(context: ChannelHandlerContext) {
        cancelTimer()
        let pending = queue
        queue.removeAll()
        queuedBytes = 0
        pending.forEach { release($0, context: context) }
        if deliveredSinceComplete { completeCycle(context) }
        if socketReadOwed, context.channel.isActive {
            socketReadOwed = false
            context.read()
        }
        releaseAutoRead(context)
        self.context = nil
    }
    func read(context: ChannelHandlerContext) {
        refresh()
        switch mode {
        case .offline: goOffline(context)
        case .passthrough where queue.isEmpty: context.read()
        case .passthrough, .shaping:
            (readRequested, socketReadOwed) = (true, true)
            pump(context)
        }
    }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        refresh()
        switch mode {
        case .offline: goOffline(context)
        case .passthrough where queue.isEmpty: context.fireChannelRead(data)
        case .passthrough, .shaping:
            enqueue(unwrapInboundIn(data))
            pump(context)
        }
    }
    func channelReadComplete(context: ChannelHandlerContext) { if queue.isEmpty { context.fireChannelReadComplete() } else { queueAndPump(.readComplete, context: context) } }
    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if halfClosureRequested, let e = event as? ChannelEvent, e == .inputClosed { return queueAndPump(.endOfInput, context: context) }
        if queue.isEmpty { context.fireUserInboundEventTriggered(event) } else { queueAndPump(.userEvent(event), context: context) }
    }
    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if halfClosureRequested, case NIOSSLError.uncleanShutdown = error { raggedTLSEnd = true }
        if queue.isEmpty { context.fireErrorCaught(error) } else { queueAndPump(.error(error), context: context) }
    }
    func channelInactive(context: ChannelHandlerContext) { if queue.isEmpty { context.fireChannelInactive() } else { queueAndPump(.inactive, context: context) } }
    private func queueAndPump(_ item: Item, context: ChannelHandlerContext) {
        queue.append(item)
        pump(context)
    }
    private func refresh() {
        let rev = traffic.revision
        guard rev != seenRevision else { return }
        seenRevision = rev
        resolve(closingWhenOffline: true)
    }
    private func resolve(closingWhenOffline: Bool) {
        guard let target, let profile = traffic.current().conditions.resolve(host: target.host, port: target.port)?.profile else {
            mode = .passthrough
            return
        }
        if profile.isOffline {
            mode = closingWhenOffline ? .offline : .passthrough
            return
        }
        let kbps = direction == .upload ? profile.uploadKbps : profile.downloadKbps
        let config = TrafficShaper.Config(bytesPerSecond: kbps.flatMap { $0 > 0 ? min($0, Int.max / 125) * 125 : nil },
                                          latency: .milliseconds(max(0, profile.latencyMs)), lossPercent: max(0, profile.lossPercent))
        guard config.bytesPerSecond != nil || config.latency > .zero || config.lossPercent > 0 else {
            mode = .passthrough
            return
        }
        mode = .shaping
        if shaper == nil { shaper = TrafficShaper(config) } else { shaper?.reconfigure(config) }
    }
    private func updateHalfClosure() {
        guard direction == .download, let context else { return }
        let wanted = mode == .shaping
        if wanted != halfClosureRequested, (try? context.channel.syncOptions?.setOption(ChannelOptions.allowRemoteHalfClosure, value: wanted)) != nil { halfClosureRequested = wanted }
    }
    private func goOffline(_ context: ChannelHandlerContext) {
        cancelTimer()
        queue.removeAll()
        (queuedBytes, readRequested, socketReadOwed, deliveredSinceComplete, autoReadHeld) = (0, false, false, false, false)
        context.close(promise: nil)
    }
    private func enqueue(_ buffer: ByteBuffer) {
        var buffer = buffer
        let now = clock()
        repeat {
            let length = min(buffer.readableBytes, Self.sliceBytes), slice = buffer.readSlice(length: length)!
            var due = now
            if mode == .shaping {
                let draw = (shaper?.config.lossPercent ?? 0) > 0 ? random() : 1
                if let delay = shaper?.delay(forChunkOf: length, at: now, lossDraw: draw) { due = now + delay }
            }
            queue.append(.data(slice, due: due))
            queuedBytes += length
        } while buffer.readableBytes > 0
    }
    private func pump(_ context: ChannelHandlerContext) {
        guard !pumping else { return }
        pumping = true
        defer { pumping = false }
        var wake: Duration?
        delivery: while let item = queue.first {
            switch item {
            case .data(let buffer, let due):
                let now = clock()
                if due > now {
                    wake = due
                    break delivery
                }
                let autoRead = (try? context.channel.syncOptions?.getOption(ChannelOptions.autoRead)) ?? true
                guard readRequested || autoReadHeld || autoRead else {
                    wake = now + .nanoseconds(Self.pausedRecheck.nanoseconds)
                    break delivery
                }
                queue.removeFirst()
                (queuedBytes, deliveredSinceComplete) = (queuedBytes - buffer.readableBytes, true)
                context.fireChannelRead(wrapInboundOut(buffer))
            case .readComplete:
                queue.removeFirst()
                if deliveredSinceComplete { completeCycle(context) }
            case .userEvent, .error, .inactive, .endOfInput:
                queue.removeFirst()
                release(item, context: context)
            }
            guard self.context != nil else { return }
        }
        if wake != nil, deliveredSinceComplete { completeCycle(context) }
        arm(wake, context: context)
        if socketReadOwed, queuedBytes < Self.maxQueuedBytes {
            socketReadOwed = false
            context.read()
        }
        if queuedBytes < Self.maxQueuedBytes { releaseAutoRead(context) }
    }
    private func releaseAutoRead(_ context: ChannelHandlerContext) {
        guard autoReadHeld else { return }
        autoReadHeld = false
        try? context.channel.syncOptions?.setOption(ChannelOptions.autoRead, value: true)
    }
    private func completeCycle(_ context: ChannelHandlerContext) {
        (deliveredSinceComplete, readRequested) = (false, false)
        context.fireChannelReadComplete()
    }
    private func release(_ item: Item, context: ChannelHandlerContext) {
        switch item {
        case .data(let buffer, _):
            deliveredSinceComplete = true
            context.fireChannelRead(wrapInboundOut(buffer))
        case .readComplete: if deliveredSinceComplete { completeCycle(context) }
        case .userEvent(let event): context.fireUserInboundEventTriggered(event)
        case .error(let error): context.fireErrorCaught(error)
        case .inactive: context.fireChannelInactive()
        case .endOfInput:
            if raggedTLSEnd, let closer = try? context.pipeline.syncOperations.handler(type: UpstreamSocketCloser.self) { closer.closeSocket() }
            else { context.close(promise: nil) }
        }
    }
    private func arm(_ wake: Duration?, context: ChannelHandlerContext) {
        guard let wake else { return cancelTimer() }
        let c = wake.components, deadline = NIODeadline.uptimeNanoseconds(UInt64(max(0, c.seconds * 1_000_000_000 + c.attoseconds / 1_000_000_000)))
        if timer != nil, timerDeadline == deadline { return }
        cancelTimer()
        timerDeadline = deadline
        timer = context.eventLoop.assumeIsolated().scheduleTask(deadline: deadline) { [weak self] in
            guard let self else { return }
            (self.timer, self.timerDeadline) = (nil, nil)
            if let context = self.context { self.pump(context) }
        }
    }
    private func cancelTimer() {
        timer?.cancel()
        (timer, timerDeadline) = (nil, nil)
    }
}
