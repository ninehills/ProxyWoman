import Darwin
import Foundation
import Localization
import NIOCore
import NIOPosix
import NIOSSL
import RulesEngine

enum UpstreamProxyError: Error { case unreachable(proxy: String, underlying: any Error), rejected(status: Int), invalidResponse, closed, timedOut }

final class UpstreamConnectAttempt {
    private var channels: [Channel] = []
    private(set) var isCancelled = false
    func opened(_ channel: Channel) { if isCancelled { channel.close(promise: nil) } else { channels.append(channel) } }
    func cancel() {
        guard !isCancelled else { return }
        isCancelled = true
        let open = channels
        channels.removeAll()
        open.forEach { $0.close(promise: nil) }
    }
}

struct UpstreamConnector: Sendable {
    var connectTimeout: TimeAmount, upstreamProxy: UpstreamProxy?, traffic: TrafficPolicyProvider?
    init(configuration: ProxyConfiguration, traffic: TrafficPolicyProvider? = nil) { (connectTimeout, upstreamProxy, self.traffic) = (configuration.connectTimeout, configuration.upstreamProxy, traffic) }
    func isTunneled(_ host: String) -> Bool { upstreamProxy.map { !$0.shouldBypass(host) } ?? false }
    func isOffline(host: String, port: Int) -> Bool { traffic?.current().conditions.resolve(host: host, port: port)?.profile.isOffline == true }
    func connect(host: String, port: Int, on eventLoop: EventLoop, attempt: UpstreamConnectAttempt? = nil) -> EventLoopFuture<Channel> {
        guard let traffic else { return open(host: host, port: port, on: eventLoop, attempt: attempt) }
        if isOffline(host: host, port: port) { return eventLoop.makeFailedFuture(NetworkConditionError.offline) }
        return open(host: host, port: port, on: eventLoop, attempt: attempt).flatMapThrowing { channel in
            do {
                let pacer = ConnectionPacer(direction: .download, traffic: traffic)
                try channel.pipeline.syncOperations.addHandler(pacer, position: .first)
                pacer.bind(host: host, port: port)
            } catch {
                channel.close(promise: nil)
                throw error
            }
            return channel
        }
    }
    private func open(host: String, port: Int, on eventLoop: EventLoop, attempt: UpstreamConnectAttempt?) -> EventLoopFuture<Channel> {
        guard let proxy = upstreamProxy, !proxy.shouldBypass(host) else { return openTCP(host: host, port: port, on: eventLoop, attempt: attempt) }
        let deadline = NIODeadline.now() + connectTimeout, proxyAuthority = Self.authority(host: proxy.host, port: proxy.port)
        return openTCP(host: proxy.host, port: proxy.port, on: eventLoop, attempt: attempt)
            .flatMapErrorThrowing { throw UpstreamProxyError.unreachable(proxy: proxyAuthority, underlying: $0) }
            .flatMap { channel in
                let established = channel.eventLoop.makePromise(of: Void.self)
                do { try channel.pipeline.syncOperations.addHandler(UpstreamProxyHandshake(host: host, port: port, timeout: deadline - .now(), promise: established)) }
                catch {
                    channel.close(promise: nil)
                    return channel.eventLoop.makeFailedFuture(error)
                }
                return established.futureResult.map { channel }
            }
    }
    private func openTCP(host: String, port: Int, on eventLoop: EventLoop, attempt: UpstreamConnectAttempt?) -> EventLoopFuture<Channel> {
        var bootstrap = ClientBootstrap(group: eventLoop).connectTimeout(connectTimeout).channelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)
        guard let attempt else { return bootstrap.connect(host: host, port: port) }
        guard !attempt.isCancelled else { return eventLoop.makeFailedFuture(HTTPTransportError.cancelled) }
        let owner = NIOLoopBound(attempt, eventLoop: eventLoop)
        bootstrap = bootstrap.channelInitializer { channel in
            owner.value.opened(channel)
            return owner.value.isCancelled ? channel.eventLoop.makeFailedFuture(HTTPTransportError.cancelled) : channel.eventLoop.makeSucceededVoidFuture()
        }
        return bootstrap.connect(host: host, port: port).flatMapErrorThrowing { throw owner.value.isCancelled ? HTTPTransportError.cancelled : $0 }
    }
    static func authority(host: String, port: Int) -> String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }
    static func describe(_ error: Error, localizer: Localizer = L10n.localizer) -> String {
        switch error {
        case let error as HTTPTransportError: error.description(localizer: localizer)
        case let error as HTTP2TransportError: error.description(localizer: localizer)
        case let error as HTTPTranslationError: error.description(localizer: localizer)
        case NetworkConditionError.offline: localizer.string("proxyLocalFailure.conditionOffline")
        case UpstreamProxyError.unreachable(let proxy, let underlying): localizer.format("proxyFailure.upstreamProxyUnreachable", arguments: [proxy, describe(underlying, localizer: localizer)])
        case UpstreamProxyError.rejected(let status): localizer.format("proxyFailure.upstreamProxyRejected", arguments: [status])
        case UpstreamProxyError.invalidResponse: localizer.string("proxyFailure.upstreamProxyInvalidResponse")
        case UpstreamProxyError.closed: localizer.string("proxyFailure.upstreamProxyClosed")
        case UpstreamProxyError.timedOut: localizer.string("proxyFailure.upstreamProxyTimedOut")
        case ChannelError.connectTimeout: localizer.string("proxyFailure.connectTimeout")
        case NIOSSLError.handshakeFailed: localizer.string("proxyFailure.tlsHandshakeFailed")
        case let error as NIOConnectionError:
            error.connectionErrors.first.map { describe($0.error, localizer: localizer) }
                ?? (error.dnsAError != nil || error.dnsAAAAError != nil ? localizer.string("proxyFailure.dnsFailed") : "\(error)")
        case let error as IOError:
            switch error.errnoCode {
            case ECONNREFUSED: localizer.string("proxyFailure.connectionRefused")
            case ECONNRESET: localizer.string("proxyFailure.connectionReset")
            case ETIMEDOUT: localizer.string("proxyFailure.connectTimeout")
            case ENETUNREACH, EHOSTUNREACH: localizer.string("proxyFailure.networkUnreachable")
            default: "\(error)"
            }
        default: "\(error)"
        }
    }
}

final class UpstreamProxyHandshake: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer
    typealias OutboundOut = ByteBuffer
    static let maxHeadSize = 16 * 1024
    private static let headTerminator = Data([13, 10, 13, 10])
    private let target: String, timeout: TimeAmount, promise: EventLoopPromise<Void>
    private var context: ChannelHandlerContext?, buffered = ByteBuffer(), timer: Scheduled<Void>?, started = false, finished = false
    init(host: String, port: Int, timeout: TimeAmount, promise: EventLoopPromise<Void>) {
        (self.target, self.timeout, self.promise) = (UpstreamConnector.authority(host: host, port: port), timeout, promise)
    }
    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        if context.channel.isActive { start(context: context) }
    }
    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
        if !finished {
            finished = true
            timer?.cancel()
            promise.fail(UpstreamProxyError.closed)
        }
    }
    func channelActive(context: ChannelHandlerContext) {
        start(context: context)
        context.fireChannelActive()
    }
    private func start(context: ChannelHandlerContext) {
        guard !started else { return }
        started = true
        timer = context.eventLoop.assumeIsolated().scheduleTask(in: timeout) { self.fail(UpstreamProxyError.timedOut) }
        context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: "CONNECT \(target) HTTP/1.1\r\nHost: \(target)\r\n\r\n")), promise: nil)
    }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !finished else { return context.fireChannelRead(data) }
        var incoming = unwrapInboundIn(data)
        buffered.writeBuffer(&incoming)
        guard let end = Data(buffered.readableBytesView).range(of: Self.headTerminator)?.upperBound else {
            if buffered.readableBytes > Self.maxHeadSize { fail(UpstreamProxyError.invalidResponse) }
            return
        }
        guard end <= Self.maxHeadSize, let head = buffered.getString(at: buffered.readerIndex, length: end),
              let line = head.split(separator: "\r\n", maxSplits: 1, omittingEmptySubsequences: false).first else { return fail(UpstreamProxyError.invalidResponse) }
        let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/1."), parts[1].count == 3, let status = Int(parts[1]) else { return fail(UpstreamProxyError.invalidResponse) }
        guard (200..<300).contains(status) else { return fail(UpstreamProxyError.rejected(status: status)) }
        finished = true
        timer?.cancel()
        buffered.moveReaderIndex(forwardBy: end)
        promise.succeed(())
        context.pipeline.syncOperations.removeHandler(context: context, promise: nil)
    }
    func removeHandler(context: ChannelHandlerContext, removalToken: ChannelHandlerContext.RemovalToken) {
        if finished, buffered.readableBytes > 0 {
            let leftover = buffered
            buffered = ByteBuffer()
            context.fireChannelRead(wrapInboundOut(leftover))
            context.fireChannelReadComplete()
        }
        context.leavePipeline(removalToken: removalToken)
    }
    func channelInactive(context: ChannelHandlerContext) {
        fail(UpstreamProxyError.closed)
        context.fireChannelInactive()
    }
    func errorCaught(context: ChannelHandlerContext, error: Error) { if finished { context.fireErrorCaught(error) } else { fail(error) } }
    private func fail(_ error: Error) {
        guard !finished else { return }
        finished = true
        timer?.cancel()
        promise.fail(error)
        context?.close(promise: nil)
    }
}

final class UpstreamAcquisition {
    let futureResult: EventLoopFuture<UpstreamLease>
    fileprivate let promise: EventLoopPromise<UpstreamLease>, route: UpstreamRoute, forceFresh: Bool, sink: UpstreamResponseSink
    fileprivate var deadline: Scheduled<Void>?, settled = false
    private weak var pool: UpstreamSessionPool?
    fileprivate init(pool: UpstreamSessionPool, route: UpstreamRoute, forceFresh: Bool, sink: UpstreamResponseSink, loop: EventLoop) {
        (self.pool, self.route, self.forceFresh, self.sink, self.promise) = (pool, route, forceFresh, sink, loop.makePromise(of: UpstreamLease.self))
        self.futureResult = promise.futureResult
    }
    func cancel() { pool?.cancel(self, error: HTTPTransportError.cancelled) }
    fileprivate func fail(_ error: Error) {
        guard !settled else { return }
        settled = true
        deadline?.cancel()
        deadline = nil
        promise.fail(error)
    }
    fileprivate func succeed(_ lease: UpstreamLease) {
        guard !settled else { return lease.release(reusable: false) }
        settled = true
        deadline?.cancel()
        deadline = nil
        promise.assumeIsolated().succeed(lease)
    }
}

final class UpstreamSessionPool {
    private enum ConfiguredSession { case http1(HTTP1UpstreamSession), http2(HTTP2Session) }
    private struct Pending {
        let acquisition: UpstreamAcquisition
        var attempt: UpstreamConnectAttempt? = nil, channel: Channel? = nil, configured: ConfiguredSession? = nil, active = true, settingUp = true
        var isEmpty: Bool { !active && !settingUp && channel == nil && configured == nil && attempt == nil }
    }
    private let eventLoop: EventLoop, environment: ProxyEnvironment, limits: HTTPTransportLimits
    private let connector: UpstreamConnector, connectionFactory: UpstreamConnectionFactory?, cleanup: EventLoopPromise<Void>
    private var waiting: [UpstreamAcquisition] = [], pending: [ObjectIdentifier: Pending] = [:], opening: [ObjectIdentifier: UpstreamAcquisition] = [:]
    private var sessions: [ObjectIdentifier: HTTP1UpstreamSession] = [:], http2: [ObjectIdentifier: HTTP2Session] = [:], knownHTTP1: Set<UpstreamRoute> = []
    private var closed = false, pumping = false, cleanupCompleted = false
    init(eventLoop: EventLoop, environment: ProxyEnvironment, limits: HTTPTransportLimits, connectionFactory: UpstreamConnectionFactory? = nil) {
        (self.cleanup, self.eventLoop, self.environment, self.limits, self.connectionFactory) = (eventLoop.makePromise(), eventLoop, environment, limits, connectionFactory)
        self.connector = UpstreamConnector(configuration: environment.configuration, traffic: environment.traffic)
    }
    func acquire(route: UpstreamRoute, forceFresh: Bool, responseSink: UpstreamResponseSink) -> UpstreamAcquisition {
        let result = UpstreamAcquisition(pool: self, route: route, forceFresh: forceFresh, sink: responseSink, loop: eventLoop)
        guard !closed else {
            result.fail(HTTPTransportError.closed)
            return result
        }
        let inFlightCount = waiting.count + opening.values.filter { !$0.settled }.count + pending.values.filter { $0.active && !$0.acquisition.settled }.count
        guard inFlightCount < limits.pendingAcquisitions else {
            result.fail(HTTPTransportError.capacityExceeded)
            return result
        }
        result.deadline = eventLoop.assumeIsolated().scheduleTask(in: environment.configuration.connectTimeout) { [weak self, weak result] in
            guard let self, let result else { return }
            let negotiatingTLS = result.route.scheme == "https" && self.pending[ObjectIdentifier(result)]?.channel != nil
            self.cancel(result, error: negotiatingTLS ? TLSHandshakeTimeout() : HTTPTransportError.acquisitionTimedOut)
        }
        waiting.append(result)
        pump()
        return result
    }
    fileprivate func cancel(_ acquisition: UpstreamAcquisition, error: Error) {
        guard !acquisition.settled else { return }
        waiting.removeAll { $0 === acquisition }
        acquisition.fail(error)
        let key = ObjectIdentifier(acquisition), attempt = pending[key]?.attempt
        pending[key]?.attempt = nil
        attempt?.cancel()
        pending[key]?.channel?.close(promise: nil)
        prune(key)
        pump()
    }
    private func prune(_ key: ObjectIdentifier) { if pending[key]?.isEmpty == true { pending.removeValue(forKey: key) } }
    private func pump() {
        checkCleanup()
        guard !closed, !pumping else { return }
        pumping = true
        defer { pumping = false }
        var index = 0
        while index < waiting.count {
            let acq = waiting[index]
            if connector.isOffline(host: acq.route.host, port: acq.route.port) {
                waiting.remove(at: index)
                acq.fail(NetworkConditionError.offline)
                continue
            }
            if !acq.forceFresh, let shared = http2.values.first(where: { $0.route == acq.route && $0.availableStreams > 0 }) {
                waiting.remove(at: index)
                open(acq, on: shared)
                continue
            }
            if !acq.forceFresh, let idle = sessions.values.first(where: { $0.route == acq.route && $0.available }) {
                waiting.remove(at: index)
                acq.succeed(idle.lease(sink: acq.sink))
                continue
            }
            let activeConnecting = pending.values.filter(\.active)
            let routeCount = sessions.values.filter { $0.route == acq.route }.count
                + activeConnecting.filter { $0.acquisition.route == acq.route }.count
                + http2.values.filter { $0.route == acq.route && !$0.isDraining }.count
            let routeLimit = knownHTTP1.contains(acq.route) ? limits.http1SocketsPerRoute : 1
            let total = sessions.count + http2.count + activeConnecting.count
            if routeCount >= routeLimit { sessions.values.first { $0.route == acq.route && $0.available }?.close(error: nil) }
            else if total >= limits.totalUpstreamSockets { sessions.values.first { $0.available }?.close(error: nil) }
            guard routeCount < routeLimit, total < limits.totalUpstreamSockets else {
                index += 1
                continue
            }
            waiting.remove(at: index)
            let key = ObjectIdentifier(acq), attempt = connectionFactory == nil ? UpstreamConnectAttempt() : nil
            pending[key] = Pending(acquisition: acq, attempt: attempt)
            let future = connectionFactory?(acq.route.host, acq.route.port, eventLoop) ?? connector.connect(host: acq.route.host, port: acq.route.port, on: eventLoop, attempt: attempt)
            future.assumeIsolated().whenComplete { [self] in connected($0, acquisition: acq) }
        }
    }
    private func open(_ acquisition: UpstreamAcquisition, on session: HTTP2Session) {
        let key = ObjectIdentifier(acquisition)
        opening[key] = acquisition
        session.openStream(responseSink: acquisition.sink).assumeIsolated().whenComplete { [self] result in
            opening.removeValue(forKey: key)
            switch result {
            case .success(let lease): acquisition.succeed(lease)
            case .failure(let error): acquisition.fail(error)
            }
            pump()
        }
    }
    private func connected(_ result: Result<Channel, Error>, acquisition: UpstreamAcquisition) {
        let key = ObjectIdentifier(acquisition)
        pending[key]?.attempt = nil
        switch result {
        case .failure(let error):
            pending[key]?.settingUp = false
            pending[key]?.active = false
            prune(key)
            acquisition.fail(error)
            pump()
        case .success(let upstream):
            pending[key]?.channel = upstream
            upstream.closeFuture.assumeIsolated().whenComplete { [self] _ in
                let wasActive = pending[key]?.active == true
                pending[key]?.channel = nil
                pending[key]?.configured = nil
                pending[key]?.active = false
                prune(key)
                if wasActive { acquisition.fail(HTTPTransportError.closed) }
                pump()
            }
            let abortConnect: (Error?) -> Void = { [self] err in
                pending[key]?.settingUp = false
                prune(key)
                if let err { acquisition.fail(err) }
                upstream.close(promise: nil)
                checkCleanup()
            }
            guard !closed, !acquisition.settled else { return abortConnect(nil) }
            if acquisition.route.rejectsListener, !connector.isTunneled(acquisition.route.host),
               environment.listeners?.isListener(remote: upstream.remoteAddress, local: upstream.localAddress) == true {
                return abortConnect(ProxySelfTargetError(authority: UpstreamConnector.authority(host: acquisition.route.host, port: acquisition.route.port)))
            }
            if acquisition.route.scheme != "https" {
                configure(.http1, channel: upstream, acquisition: acquisition).assumeIsolated().whenComplete { [self] in ready($0, acquisition: acquisition, channel: upstream) }
                return
            }
            let owner = NIOLoopBound(self, eventLoop: upstream.eventLoop), pendingAcq = NIOLoopBound(acquisition, eventLoop: upstream.eventLoop)
            HTTP2Pipeline.installNegotiation(on: upstream) { selected, channel in owner.value.configure(selected, channel: channel, acquisition: pendingAcq.value) }
                .assumeIsolated().whenComplete { [self] installed in
                    switch installed {
                    case .failure(let error): ready(.failure(error), acquisition: acquisition, channel: upstream)
                    case .success(let negotiation):
                        negotiation.readyProtocol.assumeIsolated().whenComplete { [self] result in ready(result.map { _ in () }, acquisition: acquisition, channel: upstream) }
                        do {
                            let tls = try environment.tls.upstreamHandler(host: acquisition.route.host, trustRoots: environment.configuration.upstreamTrustRoots,
                                                                          tunneled: connector.isTunneled(acquisition.route.host), policy: acquisition.route.policy)
                            try upstream.pipeline.syncOperations.addHandler(tls, position: .first)
                            if (try? upstream.pipeline.syncOperations.handler(type: ConnectionPacer.self)) != nil {
                                try upstream.pipeline.syncOperations.addHandler(UpstreamSocketCloser(), position: .first)
                            }
                        } catch { ready(.failure(error), acquisition: acquisition, channel: upstream) }
                    }
                }
        }
    }
    private func configure(_ selected: NegotiatedHTTPProtocol, channel: Channel, acquisition: UpstreamAcquisition) -> EventLoopFuture<Void> {
        guard !closed, !acquisition.settled else { return channel.eventLoop.makeFailedFuture(HTTPTransportError.cancelled) }
        let key = ObjectIdentifier(acquisition)
        if selected == .http2 {
            return HTTP2Pipeline.installClient(on: channel, route: acquisition.route, limits: limits).assumeIsolated().map { [self] session in
                guard !closed, channel.isActive else { return session.close(error: HTTPTransportError.closed) }
                pending[key]?.configured = .http2(session)
            }.nonisolated()
        }
        return channel.eventLoop.makeCompletedFuture {
            let session = try HTTP1UpstreamSession(channel: channel, route: acquisition.route, idleTimeout: self.limits.idleTimeout, pool: self)
            self.pending[key]?.configured = .http1(session)
        }
    }
    private func ready(_ result: Result<Void, Error>, acquisition: UpstreamAcquisition, channel: Channel) {
        let key = ObjectIdentifier(acquisition)
        pending[key]?.settingUp = false
        defer {
            prune(key)
            checkCleanup()
        }
        switch result {
        case .failure(let error):
            acquisition.fail(error)
            channel.close(promise: nil)
        case .success:
            guard !closed, !acquisition.settled else { return channel.close(promise: nil) }
            let session = pending[key]?.configured
            pending[key]?.active = false
            pending[key]?.channel = nil
            pending[key]?.configured = nil
            switch session {
            case .http2(let h2):
                let channelKey = ObjectIdentifier(channel)
                http2[channelKey] = h2
                h2.stateChanged = { [weak self] in self?.pump() }
                channel.closeFuture.assumeIsolated().whenComplete { [self] _ in
                    http2.removeValue(forKey: channelKey)
                    pump()
                }
                open(acquisition, on: h2)
            case .http1(let h1):
                sessions[ObjectIdentifier(h1)] = h1
                knownHTTP1.insert(acquisition.route)
                acquisition.succeed(h1.lease(sink: acquisition.sink))
            case .none: acquisition.fail(HTTPTransportError.closed)
            }
        }
        pump()
    }
    func sessionAvailable(_ session: HTTP1UpstreamSession) { pump() }
    func sessionClosed(_ session: HTTP1UpstreamSession) {
        sessions.removeValue(forKey: ObjectIdentifier(session))
        pump()
    }
    func detach(_ session: HTTP1UpstreamSession) { sessionClosed(session) }
    @discardableResult
    func shutdown(error: Error?) -> EventLoopFuture<Void> {
        guard !closed else { return cleanup.futureResult }
        closed = true
        let activeWaiting = waiting + pending.values.filter(\.active).map(\.acquisition) + Array(opening.values)
        waiting.removeAll()
        activeWaiting.forEach { $0.fail(error ?? HTTPTransportError.closed) }
        Array(sessions.values).forEach { $0.close(error: error) }
        Array(http2.values).forEach { $0.close(error: error) }
        let channels = pending.values.compactMap(\.channel), attempts = pending.values.compactMap(\.attempt)
        for key in Array(pending.keys) {
            pending[key]?.attempt = nil
            prune(key)
        }
        channels.forEach { $0.close(promise: nil) }
        attempts.forEach { $0.cancel() }
        checkCleanup()
        return cleanup.futureResult
    }
    private func checkCleanup() {
        guard closed, !cleanupCompleted, pending.isEmpty, opening.isEmpty, sessions.isEmpty, http2.isEmpty else { return }
        cleanupCompleted = true
        cleanup.succeed(())
    }
}
