import Atomics
import CertKit
import Darwin
import FlowStore
import Foundation
import Localization
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import os
import RulesEngine

public enum ProxyServerError: Error, Equatable { case portUnavailable }

struct ProxyEnvironment: Sendable {
    var configuration: ProxyConfiguration, recording: FlowRecording, tls: TLSInterception
    var passthrough: PassthroughRegistry, clientLookup: ClientLookupBatcher
    var runConnections: ProxyRunConnections? = nil, webSockets: WebSocketCaptureCoordinator? = nil
    var rules: RuleSnapshotProvider? = nil, assets: ManagedAssetStore? = nil, directories: MappedDirectoryResolver? = nil
    var breakpoints: BreakpointCoordinator? = nil, fileIOPool: NIOThreadPool? = nil, bodyRuntime: BreakpointBodyRuntime? = nil
    var listeners: ProxyListenerEndpoints? = nil, traffic: TrafficPolicyProvider? = nil
}

struct FlowRecording: Sendable {
    let store: FlowStore, isEnabled: ManagedAtomic<Bool>, webSocketController: WebSocketRecordingController
    init(store: FlowStore, isEnabled: ManagedAtomic<Bool>) {
        (self.store, self.isEnabled, self.webSocketController) = (store, isEnabled, WebSocketRecordingController(store: store))
        webSocketController.setEnabled(isEnabled.load(ordering: .relaxed), revision: 1)
    }
    var activeStore: FlowStore? { isEnabled.load(ordering: .relaxed) ? store : nil }
}

public final class ProxyServer: Sendable {
    private struct Running: Sendable {
        var group: MultiThreadedEventLoopGroup, threadPool: NIOThreadPool, fileIOPool: NIOThreadPool
        var directoryOwner: SpoolDirectoryOwner, channel: Channel, port: Int
        var connections: ProxyRunConnections, webSockets: WebSocketCaptureCoordinator
    }
    private enum Lifecycle: Sendable {
        case stopped, starting(UUID, Task<Running, Error>), running(Running), stopping(UUID, Task<Void, Error>)
    }
    private struct State: Sendable {
        var configuration: ProxyConfiguration, lifecycle: Lifecycle = .stopped, recordingRevision: UInt64 = 1
    }
    private let state: OSAllocatedUnfairLock<State>, tls: TLSInterception, recording: FlowRecording, traffic = TrafficMeter()
    private let passthrough: PassthroughRegistry, processLookup: ProcessLookup, drainDeadline: ProxyDrainDeadline
    private let rules: RuleSnapshotProvider?, assets: ManagedAssetStore?, breakpoints: BreakpointCoordinator?
    private let listeners = ProxyListenerEndpoints(), trafficPolicy: TrafficPolicyProvider?, bodyRuntime: BreakpointBodyRuntime
    public let compose: ComposeService
    public convenience init(
        configuration: ProxyConfiguration, certificateAuthority: CertificateAuthority, store: FlowStore,
        passthrough: PassthroughRegistry, processLookup: ProcessLookup = .live, rules: RuleSnapshotProvider? = nil,
        assets: ManagedAssetStore? = nil, breakpoints: BreakpointCoordinator? = nil,
        breakpointSpoolDirectory: URL? = nil, traffic: TrafficPolicyProvider? = nil
    ) {
        self.init(
            configuration: configuration, certificateAuthority: certificateAuthority, store: store, passthrough: passthrough,
            processLookup: processLookup, drainDeadline: .standard, rules: rules, assets: assets, breakpoints: breakpoints,
            breakpointSpoolDirectory: breakpointSpoolDirectory, traffic: traffic)
    }
    init(
        configuration: ProxyConfiguration, certificateAuthority: CertificateAuthority, store: FlowStore,
        passthrough: PassthroughRegistry, processLookup: ProcessLookup, drainDeadline: ProxyDrainDeadline,
        rules: RuleSnapshotProvider? = nil, assets: ManagedAssetStore? = nil, breakpoints: BreakpointCoordinator? = nil,
        bodyRuntime: BreakpointBodyRuntime? = nil, breakpointSpoolDirectory: URL? = nil,
        composeLimits: ComposeService.Limits? = nil, traffic: TrafficPolicyProvider? = nil
    ) {
        let limits = breakpoints?.limits ?? RulesLimits()
        let dir = breakpointSpoolDirectory ?? FileManager.default.temporaryDirectory.appendingPathComponent("ProxyWoman-Breakpoints-" + UUID().uuidString)
        self.compose = ComposeService(limits: composeLimits ?? ComposeService.Limits(limits))
        self.bodyRuntime = bodyRuntime ?? BreakpointBodyRuntime(directory: dir, budgets: assets?.bodyBudgets ?? OwnedFileBudgets(limits: limits), limits: limits)
        (self.rules, self.assets, self.breakpoints, self.trafficPolicy, self.drainDeadline) = (rules, assets, breakpoints, traffic, drainDeadline)
        self.state = OSAllocatedUnfairLock(initialState: State(configuration: configuration))
        self.tls = TLSInterception(certificateAuthority: certificateAuthority)
        self.recording = FlowRecording(store: store, isEnabled: ManagedAtomic(configuration.recordingEnabled))
        (self.passthrough, self.processLookup) = (passthrough, processLookup)
    }
    public func start() async throws {
        while true {
            let lifecycle = state.withLock { s in
                if case .stopped = s.lifecycle {
                    let id = UUID(), config = s.configuration
                    s.lifecycle = .starting(id, Task { try await self.makeRunning(config) })
                }
                return s.lifecycle
            }
            switch lifecycle {
            case .starting(let id, let task):
                do {
                    let running = try await task.value
                    state.withLock { if case .starting(let cur, _) = $0.lifecycle, cur == id { $0.lifecycle = .running(running) } }
                    return
                } catch {
                    state.withLock { if case .starting(let cur, _) = $0.lifecycle, cur == id { $0.lifecycle = .stopped } }
                    throw error
                }
            case .stopping(_, let cleanup): try await cleanup.value
            case .running: return
            case .stopped: continue
            }
        }
    }
    private func makeRunning(_ configuration: ProxyConfiguration) async throws -> Running {
        bodyRuntime.beginRun()
        breakpoints?.beginRun()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: System.coreCount)
        let threadPool = NIOThreadPool(numberOfThreads: 2), fileIOPool = NIOThreadPool(numberOfThreads: 2)
        threadPool.start()
        fileIOPool.start()
        let connections = ProxyRunConnections(loop: group.next(), deadline: drainDeadline)
        let webSockets = WebSocketCaptureCoordinator(store: recording.store, controller: recording.webSocketController)
        var directoryOwner: SpoolDirectoryOwner?
        do {
            let owner = try await bodyRuntime.makeIO(eventLoop: group.next(), pool: fileIOPool).prepareRun()
            directoryOwner = owner
            let clientLookup = ClientLookupBatcher(processLookup: processLookup, threadPool: threadPool)
            let channel = try await bind(configuration, group: group, clientLookup: clientLookup, connections: connections, webSockets: webSockets, fileIOPool: fileIOPool)
            compose.beginRun(ComposeService.Runtime(loops: group, environment: { [self] in
                var env = makeEnvironment(clientLookup: clientLookup, connections: connections, webSockets: webSockets, fileIOPool: fileIOPool)
                env.runConnections = nil
                return env
            }))
            return Running(group: group, threadPool: threadPool, fileIOPool: fileIOPool, directoryOwner: owner, channel: channel,
                           port: channel.localAddress?.port ?? configuration.port, connections: connections, webSockets: webSockets)
        } catch {
            connections.stopAdmission()
            webSockets.stopAdmission()
            _ = await teardown(channel: nil, connections: connections, webSockets: webSockets, directoryOwner: directoryOwner,
                               fileIOPool: fileIOPool, threadPool: threadPool, group: group, loop: group.next(), stopCompose: false)
            throw error
        }
    }
    private func teardown(
        channel: Channel?, connections: ProxyRunConnections, webSockets: WebSocketCaptureCoordinator, directoryOwner: SpoolDirectoryOwner?,
        fileIOPool: NIOThreadPool, threadPool: NIOThreadPool, group: MultiThreadedEventLoopGroup, loop: EventLoop, stopCompose: Bool
    ) async -> Error? {
        var failure: Error?
        func capture(_ work: () async throws -> Void) async { do { try await work() } catch { if failure == nil { failure = error } } }
        breakpoints?.shutdown()
        if let channel {
            await capture { try await channel.close().get() }
            listeners.removeAll()
        }
        await capture { try await connections.drain().get() }
        if stopCompose {
            await compose.shutdown()
            breakpoints?.shutdown()
        }
        await webSockets.shutdown()
        await bodyRuntime.drain()
        if let owner = directoryOwner { await capture { try await fileIOPool.runIfActive(eventLoop: loop) { owner.release() }.get() } }
        await capture { try await fileIOPool.shutdownGracefully() }
        await capture { try await threadPool.shutdownGracefully() }
        await capture { try await group.shutdownGracefully() }
        return failure
    }
    public func stop() async throws {
        while true {
            let lifecycle = state.withLock { s in
                if case .running(let r) = s.lifecycle {
                    let id = UUID()
                    r.connections.stopAdmission()
                    r.webSockets.stopAdmission()
                    compose.stopAdmission()
                    s.lifecycle = .stopping(id, Task {
                        let failure = await self.teardown(
                            channel: r.channel, connections: r.connections, webSockets: r.webSockets, directoryOwner: r.directoryOwner,
                            fileIOPool: r.fileIOPool, threadPool: r.threadPool, group: r.group, loop: r.channel.eventLoop, stopCompose: true)
                        self.state.withLock { if case .stopping(let cur, _) = $0.lifecycle, cur == id { $0.lifecycle = .stopped } }
                        if let failure { throw failure }
                    })
                }
                return s.lifecycle
            }
            switch lifecycle {
            case .stopping(_, let task): return try await task.value
            case .starting: try await start()
            case .stopped: return
            case .running: continue
            }
        }
    }
    public var boundPort: Int? { state.withLock { if case .running(let r) = $0.lifecycle { r.port } else { nil } } }
    public func trafficTotals() -> TrafficTotals { traffic.totals }
    public func updateConditionBodyBytes(_ bytes: Int) { bodyRuntime.updateConditionBodyBytes(bytes) }
    public func updateConfiguration(_ mutate: @Sendable (inout ProxyConfiguration) -> Void) {
        let (enabled, revision) = state.withLock { s -> (Bool, UInt64) in
            let before = s.configuration.recordingEnabled
            mutate(&s.configuration)
            recording.isEnabled.store(s.configuration.recordingEnabled, ordering: .relaxed)
            if before != s.configuration.recordingEnabled && s.recordingRevision < .max { s.recordingRevision += 1 }
            return (s.configuration.recordingEnabled, s.recordingRevision)
        }
        recording.webSocketController.setEnabled(enabled, revision: revision)
    }
    private func bind(
        _ configuration: ProxyConfiguration, group: MultiThreadedEventLoopGroup, clientLookup: ClientLookupBatcher,
        connections: ProxyRunConnections, webSockets: WebSocketCaptureCoordinator, fileIOPool: NIOThreadPool
    ) async throws -> Channel {
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)
            .childChannelInitializer { [self] channel in
                guard connections.accept(channel) else { return channel.close() }
                let env = makeEnvironment(clientLookup: clientLookup, connections: connections, webSockets: webSockets, fileIOPool: fileIOPool)
                return channel.eventLoop.makeCompletedFuture {
                    var handlers: [ChannelHandler] = [TrafficCountingHandler(meter: traffic)]
                    if let trafficPolicy { handlers.append(ConnectionPacer(direction: .upload, traffic: trafficPolicy)) }
                    handlers += [
                        HTTPMessageTranslation.responseEncoder(), HTTP1TransferCodingFramer<HTTPResponseHead>(),
                        ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .forwardBytes)),
                        ProxyHandler(mode: .forwardProxy, environment: env),
                    ]
                    try channel.pipeline.syncOperations.addHandlers(handlers)
                }
            }
        for port in configuration.port...min(65535, configuration.port + max(0, configuration.portFallbackCount)) {
            do {
                let channel = try await bootstrap.bind(host: configuration.acceptsLANConnections ? "0.0.0.0" : configuration.listenHost, port: port).get()
                listeners.add(channel.localAddress)
                return channel
            } catch let error as IOError where error.errnoCode == EADDRINUSE { continue }
        }
        throw ProxyServerError.portUnavailable
    }
    private func makeEnvironment(
        clientLookup: ClientLookupBatcher, connections: ProxyRunConnections, webSockets: WebSocketCaptureCoordinator, fileIOPool: NIOThreadPool
    ) -> ProxyEnvironment {
        ProxyEnvironment(
            configuration: state.withLock { $0.configuration }, recording: recording, tls: tls, passthrough: passthrough,
            clientLookup: clientLookup, runConnections: connections, webSockets: webSockets, rules: rules, assets: assets,
            directories: assets?.directoryResolver(), breakpoints: breakpoints, fileIOPool: fileIOPool,
            bodyRuntime: bodyRuntime, listeners: listeners, traffic: trafficPolicy)
    }
}

final class ProxyHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart
    enum Mode { case forwardProxy, mitm(host: String, port: Int) }
    private final class LocalExchange {
        let requestHead: HTTPRequestHead, target: RequestTarget?, keepAlive: Bool
        var requestComplete = false, responseComplete = false, isConnect = false, lastClientWrite: EventLoopFuture<Void>?
        init(requestHead: HTTPRequestHead, target: RequestTarget?, isConnect: Bool = false) {
            (self.requestHead, self.target, self.isConnect) = (requestHead, target, isConnect)
            let upgrade = requestHead.headers.contains(name: "upgrade") && requestHead.headers[canonicalForm: "connection"].contains { $0.lowercased() == "upgrade" }
            self.keepAlive = requestHead.isKeepAlive && !upgrade && requestHead.method != .CONNECT
        }
    }
    static var upgradeNote: String { L10n.string("proxyFailure.webSocketUpgradeNote") }
    static let connectEstablished = "HTTP/1.1 200 Connection Established\r\n\r\n"
    static var upstreamHandshakeTimeout: String { L10n.string("proxyFailure.upstreamTLSTimeout") }
    static let clientLookupGrace: TimeAmount = .milliseconds(50)
    static let discardUploadTimeout: TimeAmount = .seconds(2)
    private let mode: Mode, connector: UpstreamConnector, connectionFactory: UpstreamConnectionFactory?, inheritedClientLookup: EventLoopFuture<ClientApp?>?
    let environment: ProxyEnvironment
    private(set) var connection: ClientConnectionContext?, context: ChannelHandlerContext?
    private var exchange: HTTPExchange?, localExchange: LocalExchange?
    private var queuedParts = CircularBuffer<(part: HTTPServerRequestPart, bytes: Int)>(), queuedBytes = 0
    private var clientReading = true, exchangeReading = true, closing = false, discardingInput = false, requestReadBatch = false
    init(mode: Mode, environment: ProxyEnvironment, inheritedClientLookup: EventLoopFuture<ClientApp?>? = nil,
         connectionFactory: UpstreamConnectionFactory? = nil, inheritedConnection: ClientConnectionContext? = nil) {
        (self.mode, self.environment, self.inheritedClientLookup, self.connectionFactory, self.connection) = (
            mode, environment, inheritedClientLookup, connectionFactory, inheritedConnection)
        self.connector = UpstreamConnector(configuration: environment.configuration, traffic: environment.traffic)
    }
    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        if context.channel.isActive { startConnection(context) }
    }
    func handlerRemoved(context: ChannelHandlerContext) {
        clearQueuedParts()
        self.context = nil
    }
    func channelActive(context: ChannelHandlerContext) {
        startConnection(context)
        context.fireChannelActive()
    }
    private func startConnection(_ context: ChannelHandlerContext) {
        guard connection == nil else { return }
        let lookup: EventLoopFuture<ClientApp?> = if let inheritedClientLookup { inheritedClientLookup }
        else if let clientPort = context.channel.remoteAddress?.port, let proxyPort = context.channel.localAddress?.port {
            environment.clientLookup.lookup(clientPort: clientPort, proxyPort: proxyPort, on: context.eventLoop)
        } else { context.eventLoop.makeSucceededFuture(nil) }
        connection = ClientConnectionContext(channel: context.channel, environment: environment, clientLookup: lookup, connectionFactory: connectionFactory)
    }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !closing else { return }
        requestReadBatch = true
        let part = unwrapInboundIn(data)
        if exchange?.requestComplete == true || localExchange?.requestComplete == true {
            appendQueuedPart(part)
            updateClientReading()
        } else { process(part) }
    }
    func channelReadComplete(context: ChannelHandlerContext) {
        requestReadBatch = false
        exchange?.requestReadComplete()
        context.fireChannelReadComplete()
    }
    func channelWritabilityChanged(context: ChannelHandlerContext) {
        exchange?.downstreamWritabilityChanged(context.channel.isWritable)
        context.fireChannelWritabilityChanged()
    }
    func channelInactive(context: ChannelHandlerContext) {
        closing = true
        connection?.close(error: nil)
        (exchange, localExchange) = (nil, nil)
        clearQueuedParts()
        context.fireChannelInactive()
    }
    func errorCaught(context: ChannelHandlerContext, error: Error) { context.close(promise: nil) }
    private func process(_ part: HTTPServerRequestPart) {
        if let exchange {
            if requestReadBatch { exchange.requestReadStarted() }
            exchange.receiveRequest(part)
        } else if let localExchange {
            if case .end = part {
                localExchange.requestComplete = true
                if localExchange.isConnect { beginConnect(localExchange) } else { finishLocal(localExchange) }
            }
        } else if case .head(let head) = part { startExchange(head) }
    }
    private func startExchange(_ head: HTTPRequestHead) {
        guard connection?.permitsExchange == true else { return closeClient() }
        switch mode {
        case .forwardProxy:
            if head.method == .CONNECT { return startConnect(head) }
            if let pem = environment.configuration.rootCertificatePEM, CertificateDownload.matches(head.uri) {
                return respondLocally(to: head, status: .ok, body: pem, contentType: CertificateDownload.contentType,
                                      extraHeaders: [("Content-Disposition", "attachment; filename=\"\(CertificateDownload.fileName)\"")])
            }
            guard let target = RequestTarget(absoluteForm: head.uri) else {
                return respondLocally(to: head, status: head.uri.hasPrefix("/") ? .ok : .badRequest,
                                      body: head.uri.hasPrefix("/")
                                          ? L10n.format("proxyFailure.proxyRunning", environment.configuration.productName)
                                          : L10n.format("proxyFailure.unsupportedRequest", head.method.rawValue, head.uri))
            }
            startProxiedExchange(head, target: target, scheme: "http")
        case .mitm(let host, let port):
            guard head.uri.hasPrefix("/") else {
                return respondLocally(to: head, status: .badRequest, body: L10n.format("proxyFailure.unsupportedRequest", head.method.rawValue, head.uri))
            }
            startProxiedExchange(head, target: RequestTarget(host: host, port: port, originForm: head.uri, defaultPort: 443), scheme: "https")
        }
    }
    private func startProxiedExchange(_ head: HTTPRequestHead, target: RequestTarget, scheme: String) {
        guard let context, let connection else { return }
        exchange = HTTPExchange(
            requestHead: head, target: target, scheme: scheme, downstream: Writer(owner: self, channel: context.channel),
            connection: connection, transport: .init(downstreamRequest: HTTPWireVersion(head.version)), requestReadBatch: requestReadBatch)
        exchange?.execute()
        updateClientReading()
    }
    private func respondLocally(to head: HTTPRequestHead, status: HTTPResponseStatus, body: String,
                                contentType: String = "text/plain; charset=utf-8", extraHeaders: [(String, String)] = []) {
        guard connection?.admitLocalOperation() == true else { return closeClient() }
        let ex = LocalExchange(requestHead: head, target: nil)
        localExchange = ex
        writeLocalResponse(status: status, body: body, for: ex, contentType: contentType, extraHeaders: extraHeaders)
        updateClientReading()
    }
    private func writeLocalResponse(status: HTTPResponseStatus, body: String, for exchange: LocalExchange,
                                    contentType: String = "text/plain; charset=utf-8", extraHeaders: [(String, String)] = []) {
        guard let context else { return }
        let bytes = ByteBuffer(string: body)
        var headers = HTTPHeaders([("Content-Type", contentType)] + extraHeaders + [("Content-Length", String(bytes.readableBytes))])
        if !exchange.keepAlive { headers.add(name: "Connection", value: "close") }
        else if exchange.requestHead.version == .http1_0 { headers.add(name: "Connection", value: "keep-alive") }
        let version: HTTPVersion = exchange.requestHead.version == .http1_0 ? .http1_0 : .http1_1
        context.write(wrapOutboundOut(.head(.init(version: version, status: status, headers: headers))), promise: nil)
        if exchange.requestHead.method != .HEAD { context.write(wrapOutboundOut(.body(.byteBuffer(bytes))), promise: nil) }
        exchange.lastClientWrite = context.writeAndFlush(wrapOutboundOut(.end(nil)))
        exchange.responseComplete = true
        finishLocal(exchange)
    }
    private func localFailure(_ exchange: LocalExchange, status: HTTPResponseStatus = .badGateway, message: String) {
        writeLocalResponse(status: status, body: HTTPLocalFailureText.page(productName: environment.configuration.productName, message: message), for: exchange)
    }
    private func finishLocal(_ exchange: LocalExchange) {
        guard localExchange === exchange, exchange.requestComplete, exchange.responseComplete else { return }
        localExchange = nil
        let conn = connection
        exchange.lastClientWrite?.assumeIsolated().whenComplete { _ in conn?.finishLocalOperation() }
        finish(keepAlive: exchange.keepAlive, after: exchange.lastClientWrite, discardUpload: false)
    }
    private func finish(keepAlive: Bool, after write: EventLoopFuture<Void>?, discardUpload: Bool) {
        (exchange, exchangeReading) = (nil, true)
        if discardUpload { return closeAfterDiscardingUpload(after: write) }
        guard keepAlive else { return closeClient(after: write) }
        while !closing, exchange?.requestComplete != true, localExchange?.requestComplete != true, let entry = queuedParts.popFirst() {
            queuedBytes -= entry.bytes
            connection?.releasePendingBytes(entry.bytes)
            process(entry.part)
        }
        updateClientReading()
    }
    private func closeAfterDiscardingUpload(after write: EventLoopFuture<Void>?) {
        guard let context else { return }
        (closing, discardingInput) = (true, true)
        clearQueuedParts()
        updateClientReading()
        (write ?? context.eventLoop.makeSucceededVoidFuture()).assumeIsolated().whenComplete { _ in
            context.close(mode: .output, promise: nil)
            context.eventLoop.assumeIsolated().scheduleTask(in: Self.discardUploadTimeout) { context.close(promise: nil) }
        }
    }
    private func closeClient(after write: EventLoopFuture<Void>? = nil, reset: Bool = false) {
        guard let context else { return }
        closing = true
        clearQueuedParts()
        updateClientReading()
        if reset { RuleConnectionClose.reset(context.channel) }
        else if let write { write.assumeIsolated().whenComplete { _ in context.close(promise: nil) } }
        else { context.close(promise: nil) }
    }
    private func appendQueuedPart(_ part: HTTPServerRequestPart) {
        guard let connection else { return }
        let count: Int
        switch part {
        case .head(let h):
            let s = (1 + h.uri.utf8.count + h.method.rawValue.utf8.count).addingReportingOverflow(h.headers.estimatedBytes)
            count = s.overflow ? Int.max : s.partialValue
        case .body(let b):
            guard b.readableBytes > 0 else { return }
            count = b.readableBytes
        case .end(let f):
            let s = 1.addingReportingOverflow(f?.estimatedBytes ?? 0)
            count = s.overflow ? Int.max : s.partialValue
        }
        guard count <= connection.limits.pendingBytesPerExchange - queuedBytes, connection.reservePendingBytes(count) else {
            closing = true
            clearQueuedParts()
            connection.close(error: HTTPTransportError.pendingBytesExceeded)
            return context?.close(promise: nil) ?? ()
        }
        queuedBytes += count
        let owned: HTTPServerRequestPart = if case .body(let b) = part { .body(ByteBuffer(bytes: b.readableBytesView)) } else { part }
        queuedParts.append((owned, count))
    }
    private func clearQueuedParts() {
        queuedParts.removeAll()
        connection?.releasePendingBytes(queuedBytes)
        queuedBytes = 0
    }
    private func updateClientReading() {
        guard let context else { return }
        let shouldRead = discardingInput || (!closing && queuedParts.isEmpty && exchangeReading)
        guard shouldRead != clientReading else { return }
        clientReading = shouldRead
        context.channel.setAutoRead(shouldRead)
    }
    private func recordConnectFailure(target: RequestTarget, reason: String, provenance: FlowProvenance, annotations: [FlowAnnotation] = []) {
        guard let store = environment.recording.activeStore else { return }
        let id = TunnelRecorder.recordFailure(store: store, host: target.host, port: target.port, client: connection?.knownClient,
                                              reason: reason, note: nil, provenance: provenance, annotations: annotations)
        connection?.onClient { app in store.update(id) { $0.client = app } }
    }
    private func startConnect(_ head: HTTPRequestHead) {
        guard let target = RequestTarget(authorityForm: head.uri) else {
            return respondLocally(to: head, status: .badRequest, body: L10n.format("proxyFailure.unsupportedRequest", "CONNECT", head.uri))
        }
        guard connection?.admitLocalOperation() == true else { return closeClient() }
        connection?.bindShaping(host: target.host, port: target.port)
        localExchange = LocalExchange(requestHead: head, target: target, isConnect: true)
        updateClientReading()
    }
    private func beginConnect(_ exchange: LocalExchange) {
        guard let context, let target = exchange.target else { return }
        closing = true
        updateClientReading()
        let host = target.host.lowercased()
        let admission = environment.traffic.flatMap { $0.current() }
            .flatMap { $0.affectsExchanges ? $0.admission(connectHost: host, port: target.port) : nil } ?? .unchanged
        if case .block(let entryID) = admission.action {
            let message = HTTPLocalFailureText.blocked(authority: target.authority)
            if admission.records { recordConnectFailure(target: target, reason: message, provenance: FlowProvenance(tools: .init(blockedByEntry: entryID))) }
            return localFailure(exchange, status: .forbidden, message: message)
        }
        let toolDecrypts = admission.appliesRules && environment.configuration.decryption.shouldDecrypt(host) && !environment.passthrough.contains(host)
        if admission.appliesRules, let rules = environment.rules, let snapshot = rules.activeAtConnect() {
            evaluateConnectRules(exchange, target: target, rules: rules, snapshot: snapshot, toolDecrypts: toolDecrypts, records: admission.records)
        } else if toolDecrypts { intercept(exchange, host: host, port: target.port, context: context) }
        else { openTunnel(exchange, target: target, context: context, records: admission.records) }
    }
    private func evaluateConnectRules(
        _ exchange: LocalExchange, target: RequestTarget, rules: RuleSnapshotProvider, snapshot: RuleSnapshot, toolDecrypts: Bool, records: Bool
    ) {
        guard let connection else { return }
        let evaluate = { [self] in
            guard localExchange === exchange, let context else { return }
            let facts = ExchangeFacts(clientIP: connection.clientIP, app: connection.knownClient.map(ExchangeFacts.AppLookup.known) ?? .unknown, requestStartedAt: Date())
            let d = RuleEvaluator.connect(
                target: HTTPMessageTarget(scheme: "https", host: target.host, port: target.port, method: "CONNECT", pathAndQuery: ""),
                snapshot: snapshot, tool: toolDecrypts ? .decrypt : .tunnel, hits: rules.hits, facts: facts, cache: rules.patternCache)
            let ruleRecord: (FlowProvenance, [FlowAnnotation])? = d.matches.hasRecords || !d.annotations.isEmpty
                ? (FlowProvenance(ruleMatches: d.matches.hasRecords ? d.matches : nil), d.annotations) : nil
            switch d.disposition {
            case .proceed where toolDecrypts: intercept(exchange, host: target.host.lowercased(), port: target.port, context: context)
            case .proceed, .noDecrypt: openTunnel(exchange, target: target, context: context, records: records, rules: ruleRecord)
            case .close(let mode, let ruleID):
                if records {
                    let name = snapshot.rules.first { $0.id == ruleID }?.name ?? ruleID.uuidString
                    recordConnectFailure(target: target, reason: HTTPLocalFailureText.ruleClosed(ruleName: name),
                                         provenance: ruleRecord?.0 ?? FlowProvenance(), annotations: d.annotations)
                }
                localExchange = nil
                connection.finishLocalOperation()
                if mode == .reset { closeClient(reset: true) } else { closeAfterDiscardingUpload(after: nil) }
            }
        }
        if snapshot.requirements.connectClientApp { connection.whenForwardingAllowed(evaluate) } else { evaluate() }
    }
    private func intercept(_ exchange: LocalExchange, host: String, port: Int, context: ChannelHandlerContext) {
        let channel = context.channel, tlsContext: NIOSSLContext
        do { tlsContext = try environment.tls.serverContext(for: host) }
        catch { return localFailure(exchange, message: L10n.format("proxyFailure.certIssueFailed", host, "\(error)")) }
        localExchange = nil
        let session = InterceptedConnect(
            host: host, port: port, environment: environment, connector: connector, tlsContext: tlsContext,
            clientLookup: connection!.clientLookup, inheritedConnection: connection, connectionFactory: connectionFactory)
        do { try replaceHTTPHandlers(context) { try $0.addHandler(session.firstHandler) } }
        catch { return channel.close(promise: nil) }
        session.start(on: channel)
        connection?.finishLocalOperation()
        channel.setAutoRead(true)
    }
    private func openTunnel(
        _ exchange: LocalExchange, target: RequestTarget, context: ChannelHandlerContext,
        records: Bool = true, rules: (provenance: FlowProvenance, annotations: [FlowAnnotation])? = nil
    ) {
        let recorder = (records ? environment.recording.activeStore : nil).map {
            TunnelRecorder(store: $0, host: target.host, port: target.port, client: connection?.knownClient,
                           eventLoop: context.eventLoop, holdPublication: rules != nil)
        }
        if let rules { recorder?.apply(annotations: rules.annotations, provenance: rules.provenance) }
        if let recorder { connection?.onClient(recorder.setClient) }
        let connecting = connectionFactory?(target.host, target.port, context.eventLoop)
            ?? connector.connect(host: target.host, port: target.port, on: context.eventLoop)
        (connection?.retainTransportWork(connecting) ?? connecting).assumeIsolated().whenComplete { result in
            switch result {
            case .failure(let error):
                let reason = UpstreamConnector.describe(error)
                recorder?.fail(reason)
                if self.localExchange === exchange { self.localFailure(exchange, message: HTTPLocalFailureText.unreachable(authority: target.authority, reason: reason)) }
            case .success(let upstream):
                guard self.localExchange === exchange, let context = self.context else {
                    upstream.close(promise: nil)
                    return recorder?.fail(L10n.string("proxyFailure.clientDisconnected")) ?? ()
                }
                self.localExchange = nil
                do { try GlueHandler.joinTunnel(client: context.channel, upstream: upstream, recorder: recorder) { g in try self.replaceHTTPHandlers(context) { try $0.addHandler(g) } } }
                catch {
                    recorder?.fail(UpstreamConnector.describe(error))
                    upstream.close(promise: nil)
                    context.channel.close(promise: nil)
                }
            }
        }
    }
    private func replaceHTTPHandlers(_ context: ChannelHandlerContext, install: (ChannelPipeline.SynchronousOperations) throws -> Void) throws {
        let p = context.pipeline.syncOperations
        let encoder = try p.handler(type: HTTPResponseEncoder.self)
        let decoder = try p.handler(type: ByteToMessageHandler<HTTPRequestDecoder>.self)
        if let f = try? p.handler(type: HTTP1TransferCodingFramer<HTTPResponseHead>.self) { p.removeHandler(f, promise: nil) }
        p.removeHandler(encoder, promise: nil)
        context.writeAndFlush(NIOAny(ByteBuffer(string: Self.connectEstablished)), promise: nil)
        try install(p)
        p.removeHandler(context: context, promise: nil)
        try DeferredInactiveHandler.removeDecoder(decoder, from: p, on: context.eventLoop)
    }
    private func switchToRawRelay(lease: UpstreamLease, observation: ObservationHandle?) {
        guard let context, let upstream = lease.detachForUpgrade() else {
            observation?.relayFailed()
            lease.cancel(error: nil)
            return closeClient()
        }
        connection?.retainTransport(upstream)
        (exchange, closing) = (nil, true)
        let clientChannel = context.channel, (clientGlue, upstreamGlue) = GlueHandler.makePair()
        if let observation {
            (clientGlue.onObservedRead, upstreamGlue.onObservedRead) = ({ observation.offer($0, direction: .clientToServer) }, { observation.offer($0, direction: .serverToClient) })
            (clientGlue.onClose, upstreamGlue.onClose) = ({ observation.transportEnded(direction: .clientToServer) }, { observation.transportEnded(direction: .serverToClient) })
        }
        do {
            let client = context.pipeline.syncOperations, origin = upstream.pipeline.syncOperations
            let clientDecoder = try client.handler(type: ByteToMessageHandler<HTTPRequestDecoder>.self)
            let clientEncoder = try client.handler(type: HTTPResponseEncoder.self)
            let originDecoder = try origin.handler(type: ByteToMessageHandler<HTTPResponseDecoder>.self)
            let originEncoder = try origin.handler(type: HTTPRequestEncoder.self)
            let handler = try origin.handler(type: HTTP1UpstreamSession.self)
            try client.addHandler(clientGlue)
            try origin.addHandler(upstreamGlue)
            client.removeHandler(context: context, promise: nil)
            if let f = try? client.handler(type: HTTP1TransferCodingFramer<HTTPResponseHead>.self) { client.removeHandler(f, promise: nil) }
            client.removeHandler(clientEncoder, promise: nil)
            origin.removeHandler(handler, promise: nil)
            if let f = try? origin.handler(type: HTTP1TransferCodingFramer<HTTPRequestHead>.self) { origin.removeHandler(f, promise: nil) }
            origin.removeHandler(originEncoder, promise: nil)
            try DeferredInactiveHandler.removeDecoder(originDecoder, from: origin, on: upstream.eventLoop)
            try DeferredInactiveHandler.removeDecoder(clientDecoder, from: client, on: context.eventLoop)
        } catch {
            observation?.relayFailed()
            clientChannel.close(promise: nil)
            return upstream.close(promise: nil)
        }
        clientChannel.setAutoRead(upstream.isWritable)
        upstream.setAutoRead(clientChannel.isWritable)
    }
    final class Writer: DownstreamResponseWriter {
        private weak var owner: ProxyHandler?
        private let channel: Channel
        let version: HTTPWireVersion = .http1_1, supportsUpgrade = true
        var eventLoop: EventLoop { channel.eventLoop }
        var isWritable: Bool { channel.isWritable }
        var isActive: Bool { channel.isActive }
        var isAttached: Bool { owner?.context != nil }
        init(owner: ProxyHandler, channel: Channel) { (self.owner, self.channel) = (owner, channel) }
        func write(_ part: HTTPServerResponsePart) -> EventLoopFuture<Void> {
            owner?.context.map { $0.write(NIOAny(part)) } ?? channel.eventLoop.makeFailedFuture(ChannelError.ioOnClosedChannel)
        }
        func flush() { owner?.context?.flush() }
        func setRequestReading(_ enabled: Bool) {
            owner?.exchangeReading = enabled
            owner?.updateClientReading()
        }
        func responseFinished() { owner?.finish(keepAlive: true, after: nil, discardUpload: false) }
        func finish(keepAlive: Bool, after: EventLoopFuture<Void>?, discardUpload: Bool) { owner?.finish(keepAlive: keepAlive, after: after, discardUpload: discardUpload) }
        func upgrade(lease: UpstreamLease, observation: ObservationHandle?) {
            guard let owner else {
                observation?.relayFailed()
                return lease.cancel(error: nil)
            }
            owner.switchToRawRelay(lease: lease, observation: observation)
        }
        func abort(_ error: Error) { owner?.closeClient() }
        func closeConnection(_ mode: RulesEngine.CloseMode) {
            if mode == .reset { owner?.closeClient(reset: true) } else { owner?.closeAfterDiscardingUpload(after: nil) }
        }
    }
}
