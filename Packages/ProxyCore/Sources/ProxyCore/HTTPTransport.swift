import FlowStore
import Foundation
import Localization
import NIOCore
import NIOHTTP1
import NIOHTTP2
import os
import RulesEngine

typealias UpstreamConnectionFactory = (String, Int, EventLoop) -> EventLoopFuture<Channel>
enum UpstreamProtocolPolicy: Hashable { case automatic, http1OnlyUpgrade, http1Only }
struct UpstreamRoute: Hashable {
    let scheme: String, host: String, port: Int, policy: UpstreamProtocolPolicy
    var rejectsListener = false
}
struct HTTPRequestDecision {
    var head: HTTPRequestHead, target: RequestTarget, scheme: String? = nil, remapped = false, allowsReplay = true
    var finalResponseStage: (HTTPResponseHead, @escaping (HTTPResponseHead) -> Void) throws -> Void = { $1($0) }
}

protocol UpstreamResponseSink: AnyObject {
    func receiveResponse(_ part: HTTPClientResponsePart)
    func responseReadStarted()
    func responseReadComplete()
    func upstreamWritabilityChanged(_ writable: Bool)
    func upstreamClosed(error: Error?)
}
extension UpstreamResponseSink {
    func responseReadStarted() {}
    func responseReadComplete() {}
}

protocol UpstreamLease: AnyObject {
    var channel: Channel { get }
    var version: HTTPWireVersion { get }
    var wasReused: Bool { get }
    var isWritable: Bool { get }
    var streamID: HTTP2StreamID? { get }
    var responseHeaders: HTTP2StreamHeaders? { get }
    func write(_ part: HTTPClientRequestPart) -> EventLoopFuture<Void>
    func flush()
    func setResponseReading(_ enabled: Bool)
    func release(reusable: Bool)
    func cancel(error: Error?)
    func detachForUpgrade() -> Channel?
}
extension UpstreamLease {
    var streamID: HTTP2StreamID? { nil }
    var responseHeaders: HTTP2StreamHeaders? { nil }
    func detachForUpgrade() -> Channel? { nil }
}

protocol DownstreamResponseWriter: AnyObject {
    var eventLoop: EventLoop { get }
    var version: HTTPWireVersion { get }
    var isWritable: Bool { get }
    var isActive: Bool { get }
    var isAttached: Bool { get }
    var supportsUpgrade: Bool { get }
    func write(_ part: HTTPServerResponsePart) -> EventLoopFuture<Void>
    func flush()
    func setRequestReading(_ enabled: Bool)
    func responseFinished()
    func finish(keepAlive: Bool, after: EventLoopFuture<Void>?, discardUpload: Bool)
    func upgrade(lease: UpstreamLease, observation: ObservationHandle?)
    func abort(_ error: Error)
    func closeConnection(_ mode: RulesEngine.CloseMode)
}
extension DownstreamResponseWriter {
    var isAttached: Bool { true }
    var supportsUpgrade: Bool { false }
    func closeConnection(_ mode: RulesEngine.CloseMode) { abort(HTTPTransportError.cancelled) }
    func finish(keepAlive: Bool, after: EventLoopFuture<Void>?, discardUpload: Bool) { responseFinished() }
    func upgrade(lease: UpstreamLease, observation: ObservationHandle?) {
        lease.cancel(error: nil)
        abort(HTTPTransportError.closed)
    }
}

protocol HTTPOutboundEnvironment: AnyObject {
    var contextID: UUID { get }
    var environment: ProxyEnvironment { get }
    var limits: HTTPTransportLimits { get }
    var upstreamPool: UpstreamSessionPool { get }
    var knownClient: ClientApp? { get }
    var clientIP: String? { get }
    var downstreamTLSVersion: String? { get }
    var forwardingAllowed: Bool { get }
    func onClient(_ callback: @escaping (ClientApp) -> Void)
    func whenForwardingAllowed(_ callback: @escaping () -> Void)
    func register(_ exchange: HTTPExchange, streamID: Int?) -> Bool
    func unregister(_ exchange: HTTPExchange)
    func reservePendingBytes(_ count: Int) -> Bool
    func releasePendingBytes(_ count: Int)
    func breakpointPauseChanged(_ paused: Bool)
    func bindShaping(host: String, port: Int)
}
extension HTTPOutboundEnvironment {
    var clientIP: String? { nil }
    var downstreamTLSVersion: String? { nil }
    func breakpointPauseChanged(_ paused: Bool) {}
    func bindShaping(host: String, port: Int) {}
}

final class GlueHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer
    private var partner: GlueHandler?, context: ChannelHandlerContext?
    var onRead: ((Int) -> Void)?, onObservedRead: ((ByteBuffer) -> Void)?, onClose: (() -> Void)?
    private init() {}
    static func makePair() -> (GlueHandler, GlueHandler) {
        let a = GlueHandler(), b = GlueHandler()
        (a.partner, b.partner) = (b, a)
        return (a, b)
    }
    static func joinTunnel(client: Channel, upstream: Channel, recorder: TunnelRecorder?, installClientGlue: (GlueHandler) throws -> Void) throws {
        let (clientGlue, upstreamGlue) = makePair()
        (clientGlue.onRead, upstreamGlue.onRead) = (recorder?.addSent, recorder?.addReceived)
        (clientGlue.onClose, upstreamGlue.onClose) = (recorder?.close, recorder?.close)
        try upstream.pipeline.syncOperations.addHandler(upstreamGlue)
        try installClientGlue(clientGlue)
        client.setAutoRead(upstream.isWritable)
        upstream.setAutoRead(client.isWritable)
    }
    func handlerAdded(context: ChannelHandlerContext) { self.context = context }
    func handlerRemoved(context: ChannelHandlerContext) { (self.context, partner) = (nil, nil) }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        onRead?(buffer.readableBytes)
        onObservedRead?(buffer)
        partner?.context?.writeAndFlush(wrapOutboundOut(buffer), promise: nil)
    }
    func channelInactive(context: ChannelHandlerContext) {
        onClose?()
        partner?.context?.close(promise: nil)
        context.fireChannelInactive()
    }
    func errorCaught(context: ChannelHandlerContext, error: Error) { context.close(promise: nil) }
    func channelWritabilityChanged(context: ChannelHandlerContext) {
        partner?.context?.channel.setAutoRead(context.channel.isWritable)
        context.fireChannelWritabilityChanged()
    }
}

final class DeferredInactiveHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    private var armed = true
    func channelInactive(context: ChannelHandlerContext) {
        if armed { context.eventLoop.assumeIsolated().execute { context.fireChannelInactive() } } else { context.fireChannelInactive() }
    }
    static func removeDecoder(_ decoder: RemovableChannelHandler, from pipeline: ChannelPipeline.SynchronousOperations, on loop: EventLoop) throws {
        let guardHandler = DeferredInactiveHandler(), removed = loop.makePromise(of: Void.self)
        try pipeline.addHandler(guardHandler, position: .before(decoder))
        removed.futureResult.assumeIsolated().whenComplete { _ in guardHandler.armed = false }
        pipeline.removeHandler(decoder, promise: removed)
    }
}

extension Channel {
    func setAutoRead(_ enabled: Bool) {
        guard let options = syncOptions else { return setOption(ChannelOptions.autoRead, value: enabled).whenFailure { _ in } }
        if let pacer = try? pipeline.syncOperations.handler(type: ConnectionPacer.self), pacer.holdsAutoRead(enabled) { return }
        try? options.setOption(ChannelOptions.autoRead, value: enabled)
    }
}

final class HTTP1UpstreamSession: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundOut = HTTPClientRequestPart
    let channel: Channel, route: UpstreamRoute
    private weak var pool: UpstreamSessionPool?
    private let idleTimeout: TimeAmount
    private var context: ChannelHandlerContext?, idleTimer: Scheduled<Void>?, activeLease: Lease?, closeError: Error?
    private var used = false, closed = false, detached = false
    var available: Bool { !closed && !detached && activeLease == nil && channel.isActive }
    init(channel: Channel, route: UpstreamRoute, idleTimeout: TimeAmount, pool: UpstreamSessionPool) throws {
        (self.channel, self.route, self.pool, self.idleTimeout) = (channel, route, pool, idleTimeout)
        try channel.pipeline.syncOperations.addHandlers([
            HTTPMessageTranslation.requestEncoder(), HTTP1TransferCodingFramer<HTTPRequestHead>(),
            ByteToMessageHandler(HTTPResponseDecoder(leftOverBytesStrategy: .forwardBytes, informationalResponseStrategy: .forward)), self,
        ])
        channel.closeFuture.assumeIsolated().whenComplete { [weak self] _ in
            guard let self, !self.detached else { return }
            self.notifyClosed(error: nil)
            self.pool?.sessionClosed(self)
        }
    }
    func handlerAdded(context: ChannelHandlerContext) { self.context = context }
    func handlerRemoved(context: ChannelHandlerContext) { self.context = nil }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !closed, !detached else { return }
        guard let sink = activeLease?.sink else { return close(error: nil) }
        sink.responseReadStarted()
        sink.receiveResponse(unwrapInboundIn(data))
    }
    func channelReadComplete(context: ChannelHandlerContext) {
        activeLease?.sink?.responseReadComplete()
        context.fireChannelReadComplete()
    }
    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if !closed, !detached { activeLease?.sink?.upstreamWritabilityChanged(context.channel.isWritable) }
        context.fireChannelWritabilityChanged()
    }
    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if closeError == nil { closeError = error }
        context.close(promise: nil)
    }
    func channelInactive(context: ChannelHandlerContext) {
        notifyClosed(error: nil)
        context.fireChannelInactive()
    }
    func lease(sink: UpstreamResponseSink) -> UpstreamLease {
        precondition(available)
        idleTimer?.cancel()
        idleTimer = nil
        let lease = Lease(session: self, sink: sink, wasReused: used)
        (used, activeLease) = (true, lease)
        return lease
    }
    func close(error: Error?) {
        guard !detached else { return }
        if let error, closeError == nil { closeError = error }
        notifyClosed(error: closeError)
        channel.close(promise: nil)
    }
    private func notifyClosed(error: Error?) {
        guard !closed, !detached else { return }
        closed = true
        idleTimer?.cancel()
        let sink = activeLease?.sink
        activeLease?.invalidate()
        activeLease = nil
        sink?.upstreamClosed(error: error ?? closeError)
    }
    private func release(_ lease: Lease, reusable: Bool) {
        guard activeLease === lease else { return }
        activeLease = nil
        lease.invalidate()
        guard reusable, !closed, channel.isActive else { return close(error: nil) }
        context?.channel.setAutoRead(true)
        idleTimer = channel.eventLoop.assumeIsolated().scheduleTask(in: idleTimeout) { [weak self] in self?.close(error: nil) }
        pool?.sessionAvailable(self)
    }
    private func detach(_ lease: Lease) -> Channel? {
        guard activeLease === lease, !closed, !detached else { return nil }
        (detached, activeLease) = (true, nil)
        lease.invalidate()
        idleTimer?.cancel()
        pool?.detach(self)
        return channel
    }
    private final class Lease: UpstreamLease {
        let channel: Channel, version: HTTPWireVersion = .http1_1, wasReused: Bool
        fileprivate var sink: UpstreamResponseSink?
        private weak var session: HTTP1UpstreamSession?
        init(session: HTTP1UpstreamSession, sink: UpstreamResponseSink, wasReused: Bool) {
            (self.session, self.channel, self.sink, self.wasReused) = (session, session.channel, sink, wasReused)
        }
        var isWritable: Bool { session?.channel.isWritable == true }
        func write(_ part: HTTPClientRequestPart) -> EventLoopFuture<Void> {
            session?.context.map { $0.write(session!.wrapOutboundOut(part)) } ?? channel.eventLoop.makeFailedFuture(ChannelError.ioOnClosedChannel)
        }
        func flush() { session?.context?.flush() }
        func setResponseReading(_ enabled: Bool) { session?.context?.channel.setAutoRead(enabled) }
        func release(reusable: Bool) { session?.release(self, reusable: reusable) }
        func cancel(error: Error?) { session?.close(error: error) }
        func detachForUpgrade() -> Channel? { session?.detach(self) }
        fileprivate func invalidate() { (session, sink) = (nil, nil) }
    }
}

struct ProxyDrainDeadline: Sendable {
    let schedule: @Sendable (EventLoop, @escaping @Sendable () -> Void) -> @Sendable () -> Void
    static let standard = ProxyDrainDeadline { loop, expire in
        let task = loop.scheduleTask(in: .seconds(30), expire)
        return { task.cancel() }
    }
}

final class ProxyRunConnections: Sendable {
    private struct Entry: Sendable {
        let channel: Channel
        var context: NIOLoopBound<ClientConnectionContext>?
    }
    private struct State: Sendable {
        var accepting = true, draining = false, deadlineReady = false, completed = false
        var entries: [ObjectIdentifier: Entry] = [:], cancelDeadline: (@Sendable () -> Void)?
    }
    private let state = OSAllocatedUnfairLock(initialState: State()), loop: EventLoop, deadline: ProxyDrainDeadline, completion: EventLoopPromise<Void>
    init(loop: EventLoop, deadline: ProxyDrainDeadline = .standard) { (self.loop, self.deadline, self.completion) = (loop, deadline, loop.makePromise()) }
    var permitsExchange: Bool { state.withLock { $0.accepting } }
    func stopAdmission() { state.withLock { $0.accepting = false } }
    func accept(_ channel: Channel) -> Bool {
        let admitted = state.withLock { s -> Bool in
            guard s.accepting else { return false }
            s.entries[ObjectIdentifier(channel)] = Entry(channel: channel)
            return true
        }
        if admitted {
            channel.closeFuture.whenComplete { [self] _ in
                if state.withLock({ $0.entries[ObjectIdentifier(channel)]?.context == nil }) { remove(channel) }
            }
        }
        return admitted
    }
    func attach(_ context: ClientConnectionContext) {
        let ch = context.channel, owner = NIOLoopBound(context, eventLoop: ch.eventLoop)
        let retained = state.withLock { s -> Bool in
            guard s.entries[ObjectIdentifier(ch)] != nil else { return false }
            s.entries[ObjectIdentifier(ch)]?.context = owner
            return true
        }
        context.cleanupFuture.whenComplete { [self] _ in remove(ch) }
        if !retained { context.forceClose() }
    }
    func drain() -> EventLoopFuture<Void> {
        guard state.withLock({ s -> Bool in
            guard !s.draining else { return false }
            (s.accepting, s.draining) = (false, true)
            return true
        }) else { return completion.futureResult }
        @Sendable func signalAll(force: Bool, entries: [Entry]) {
            for e in entries {
                e.channel.eventLoop.execute {
                    if let ctx = e.context { if force { ctx.value.forceClose() } else { ctx.value.beginDrain() } }
                    else { e.channel.close(promise: nil) }
                }
            }
        }
        let cancel = deadline.schedule(loop) { [self] in signalAll(force: true, entries: state.withLock { Array($0.entries.values) }) }
        let entries = state.withLock { s -> [Entry] in
            (s.cancelDeadline, s.deadlineReady) = (cancel, true)
            return Array(s.entries.values)
        }
        signalAll(force: false, entries: entries)
        finishIfEmpty()
        return completion.futureResult
    }
    private func remove(_ channel: Channel) {
        _ = state.withLock { $0.entries.removeValue(forKey: ObjectIdentifier(channel)) }
        finishIfEmpty()
    }
    private func finishIfEmpty() {
        let (done, cancel) = state.withLock { s -> (Bool, (@Sendable () -> Void)?) in
            guard s.draining, s.deadlineReady, s.entries.isEmpty, !s.completed else { return (false, nil) }
            s.completed = true
            defer { s.cancelDeadline = nil }
            return (true, s.cancelDeadline)
        }
        cancel?()
        if done { completion.succeed(()) }
    }
}

final class ClientConnectionContext: HTTPOutboundEnvironment {
    let contextID = UUID(), channel: Channel, environment: ProxyEnvironment
    let clientLookup: EventLoopFuture<ClientApp?>, limits: HTTPTransportLimits, upstreamPool: UpstreamSessionPool
    private(set) var knownClient: ClientApp?, downstreamTLSVersion: String?, lookupDone = false, forwardingAllowed = false
    private var lookupWaiters: [(ClientApp) -> Void] = [], forwardingWaiters: [() -> Void] = [], grace: Scheduled<Void>?
    private var exchanges: [ObjectIdentifier: HTTPExchange] = [:], detachedTransports: [ObjectIdentifier: Channel] = [:]
    private var pendingBytes = 0, localOperations = 0, lastDownstreamStreamID = 0, transportWork = 0
    private var closed = false, draining = false, socketClosed = false, poolClosed = false, cleanupCompleted = false
    private let cleanup: EventLoopPromise<Void>
    private lazy var pacer: ConnectionPacer? = environment.traffic == nil ? nil : try? channel.pipeline.syncOperations.handler(type: ConnectionPacer.self)
    var clientIP: String? { ConnectionInfoReader.peerIP(of: channel) }
    var cleanupFuture: EventLoopFuture<Void> { cleanup.futureResult }
    var permitsExchange: Bool { !closed && !draining && environment.runConnections?.permitsExchange != false }
    init(channel: Channel, environment: ProxyEnvironment, clientLookup: EventLoopFuture<ClientApp?>,
         limits: HTTPTransportLimits = .init(), connectionFactory: UpstreamConnectionFactory? = nil) {
        (self.cleanup, self.channel, self.environment, self.clientLookup, self.limits) = (
            channel.eventLoop.makePromise(), channel, environment, clientLookup, limits)
        self.upstreamPool = UpstreamSessionPool(eventLoop: channel.eventLoop, environment: environment, limits: limits, connectionFactory: connectionFactory)
        grace = channel.eventLoop.assumeIsolated().scheduleTask(in: ProxyHandler.clientLookupGrace) { [weak self] in self?.allowForwarding() }
        clientLookup.assumeIsolated().whenComplete { [self] result in
            lookupDone = true
            if case .success(let app) = result { knownClient = app }
            if let app = knownClient { lookupWaiters.forEach { $0(app) } }
            lookupWaiters.removeAll()
            allowForwarding()
        }
        channel.closeFuture.assumeIsolated().whenComplete { [self] _ in
            close(error: nil)
            socketClosed = true
            upstreamPool.shutdown(error: nil).assumeIsolated().whenComplete { [self] _ in
                poolClosed = true
                finishCleanup()
            }
            finishCleanup()
        }
        environment.runConnections?.attach(self)
    }
    func setDownstreamTLSVersion(_ version: String?) { downstreamTLSVersion = version }
    func onClient(_ callback: @escaping (ClientApp) -> Void) { if let knownClient { callback(knownClient) } else if !lookupDone, !closed { lookupWaiters.append(callback) } }
    func whenForwardingAllowed(_ callback: @escaping () -> Void) { if forwardingAllowed { callback() } else if !closed { forwardingWaiters.append(callback) } }
    private func allowForwarding() {
        guard !closed, !forwardingAllowed else { return }
        forwardingAllowed = true
        grace?.cancel()
        grace = nil
        let waiters = forwardingWaiters
        forwardingWaiters.removeAll()
        waiters.forEach { $0() }
    }
    func register(_ exchange: HTTPExchange, streamID: Int? = nil) -> Bool {
        guard permitsExchange else { return false }
        if let streamID { lastDownstreamStreamID = max(lastDownstreamStreamID, streamID) }
        exchanges[ObjectIdentifier(exchange)] = exchange
        return true
    }
    func unregister(_ exchange: HTTPExchange) {
        exchanges.removeValue(forKey: ObjectIdentifier(exchange))
        closeIfDrained()
    }
    func admitLocalOperation() -> Bool {
        guard permitsExchange else { return false }
        localOperations += 1
        return true
    }
    func finishLocalOperation() {
        localOperations -= 1
        closeIfDrained()
    }
    func beginDrain() {
        guard !draining, !closed else { return }
        draining = true
        if (try? channel.pipeline.syncOperations.handler(type: HTTP2StreamMultiplexer.self)) != nil {
            channel.writeAndFlush(HTTP2Frame(streamID: .rootStream, payload: .goAway(
                lastStreamID: HTTP2StreamID(lastDownstreamStreamID), errorCode: .noError, opaqueData: nil)), promise: nil)
        }
        closeIfDrained()
    }
    private var isDrained: Bool { exchanges.isEmpty && localOperations == 0 && detachedTransports.isEmpty && transportWork == 0 }
    private func closeIfDrained() {
        guard draining, isDrained else { return }
        let owner = NIOLoopBound(self, eventLoop: channel.eventLoop)
        channel.eventLoop.execute { if owner.value.isDrained { owner.value.channel.close(promise: nil) } }
    }
    func retainTransport(_ transport: Channel) {
        let key = ObjectIdentifier(transport)
        guard detachedTransports[key] == nil else { return }
        detachedTransports[key] = transport
        transport.closeFuture.assumeIsolated().whenComplete { [self] _ in
            detachedTransports.removeValue(forKey: key)
            closeIfDrained()
            finishCleanup()
        }
        if closed { transport.close(promise: nil) }
    }
    func retainTransportWork(_ future: EventLoopFuture<Channel>) -> EventLoopFuture<Channel> {
        transportWork += 1
        future.assumeIsolated().whenComplete { [self] result in
            if case .success(let transport) = result { retainTransport(transport) }
            transportWork -= 1
            closeIfDrained()
            finishCleanup()
        }
        return future
    }
    private func finishCleanup() {
        guard socketClosed, poolClosed, transportWork == 0, detachedTransports.isEmpty, !cleanupCompleted else { return }
        cleanupCompleted = true
        cleanup.succeed(())
    }
    func forceClose() {
        close(error: HTTPTransportError.cancelled)
        channel.close(promise: nil)
    }
    func bindShaping(host: String, port: Int) {
        channel.eventLoop.preconditionInEventLoop()
        pacer?.bind(host: host, port: port)
    }
    func reservePendingBytes(_ count: Int) -> Bool {
        guard count <= limits.pendingBytesPerContext - pendingBytes else { return false }
        pendingBytes += count
        return true
    }
    func releasePendingBytes(_ count: Int) {
        pendingBytes -= count
        assert(pendingBytes >= 0)
    }
    func close(error: Error?) {
        guard !closed else { return }
        closed = true
        grace?.cancel()
        grace = nil
        forwardingWaiters.removeAll()
        Array(exchanges.values).forEach { $0.cancel(reason: L10n.string("proxyFailure.clientDisconnected")) }
        upstreamPool.shutdown(error: error)
        Array(detachedTransports.values).forEach { $0.close(promise: nil) }
    }
}
