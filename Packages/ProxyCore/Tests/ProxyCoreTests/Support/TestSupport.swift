import CertKit
import Crypto
import CWebSocketZlib
import FlowStore
import Foundation
import NIOCore
import NIOHPACK
import NIOHTTP1
import NIOHTTP2
import NIOPosix
import NIOSSL
import NIOTLS
import os
@testable import ProxyCore
import RulesEngine
import Testing

struct WaitTimeoutError: Error, CustomStringConvertible { let description: String }

func waitUntil(timeout: Duration = .seconds(5), _ label: String = "condition", condition: () async throws -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if try await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    if try await condition() { return }
    throw WaitTimeoutError(description: "Timed out waiting for \(label)")
}

func makeTempDir(_ prefix: String = "pw-test") throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

struct OriginReply: Sendable {
    var status: HTTPResponseStatus = .ok, headers: [(String, String)] = [], body = Data(), trailers: [(String, String)] = []
    var closeAfter = false, dropSilently = false, delayMs = 0, earlyOnHead = false, resetNoErrorOnHead = false
    var wsProtocol: String? = nil, wsExtensions: String? = nil
}

struct CapturedRequest: Sendable { let head: HTTPRequestHead, body: Data, trailers: HTTPHeaders?, streamID: Int? }

final class TestOrigin: Sendable {
    typealias Responder = @Sendable (HTTPRequestHead, Data, HTTPHeaders?) -> OriginReply
    private struct Log: Sendable { var connections = 0, negotiated: [NegotiatedHTTPProtocol] = [], requests: [CapturedRequest] = [] }
    let ca: CertificateAuthority?, port: Int
    private let group: MultiThreadedEventLoopGroup, channel: Channel, log: OSAllocatedUnfairLock<Log>
    var connections: Int { log.withLock { $0.connections } }
    var negotiated: [NegotiatedHTTPProtocol] { log.withLock { $0.negotiated } }
    var requests: [CapturedRequest] { log.withLock { $0.requests } }

    private init(ca: CertificateAuthority?, port: Int, group: MultiThreadedEventLoopGroup, channel: Channel, log: OSAllocatedUnfairLock<Log>) {
        (self.ca, self.port, self.group, self.channel, self.log) = (ca, port, group, channel, log)
    }

    static func start(tlsHost: String? = nil, alpn: [String] = ["http/1.1"], ca providedCA: CertificateAuthority? = nil,
                      responder: @escaping Responder = TestOrigin.defaultResponder) async throws -> TestOrigin {
        let ca: CertificateAuthority?, sslContext: NIOSSLContext?
        if let tlsHost {
            let authority = try providedCA ?? CertificateAuthority.generate(commonName: "Test Origin CA"), leaf = try authority.leaf(for: tlsHost)
            var cfg = TLSConfiguration.makeServerConfiguration(
                certificateChain: [.certificate(try NIOSSLCertificate(bytes: leaf.certificateDER, format: .der))],
                privateKey: .privateKey(try NIOSSLPrivateKey(bytes: leaf.privateKeyDER, format: .der)))
            cfg.applicationProtocols = alpn
            (ca, sslContext) = (authority, try NIOSSLContext(configuration: cfg))
        } else { (ca, sslContext) = (nil, nil) }
        let log = OSAllocatedUnfairLock(initialState: Log()), group = MultiThreadedEventLoopGroup(numberOfThreads: 1), usesH2 = alpn.contains("h2")
        @Sendable func installHTTP1(_ ch: Channel) -> EventLoopFuture<Void> {
            ch.eventLoop.makeCompletedFuture {
                try ch.pipeline.syncOperations.addHandlers([
                    HTTPMessageTranslation.responseEncoder(), HTTP1TransferCodingFramer<HTTPResponseHead>(),
                    ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .forwardBytes)), OriginHTTPHandler(responder: responder, log: log, metadata: nil),
                ])
            }
        }
        do {
            let channel = try await ServerBootstrap(group: group)
                .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .childChannelInitializer { channel in
                    log.withLock { $0.connections += 1 }
                    guard let sslContext else { return installHTTP1(channel) }
                    return channel.eventLoop.makeCompletedFuture {
                        try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: sslContext))
                    }.flatMap {
                        guard usesH2 else { return installHTTP1(channel) }
                        return HTTP2Pipeline.installNegotiation(on: channel) { selected, ch in
                            log.withLock { $0.negotiated.append(selected) }
                            guard selected == .http2 else { return installHTTP1(ch) }
                            return HTTP2Pipeline.installServer(on: ch, limits: .init()) { child in
                                child.eventLoop.makeCompletedFuture {
                                    let meta = HTTP2StreamMetadataHandler(role: .request, limits: .init())
                                    try child.pipeline.syncOperations.addHandlers([meta, HTTP2FramePayloadToHTTP1ServerCodec(), OriginHTTPHandler(responder: responder, log: log, metadata: meta)])
                                }
                            }
                        }.map { _ in () }
                    }
                }.bind(host: "127.0.0.1", port: 0).get()
            return TestOrigin(ca: ca, port: channel.localAddress!.port!, group: group, channel: channel, log: log)
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
    }

    func stop() async {
        try? await channel.close().get()
        try? await group.shutdownGracefully()
    }
    var trustRoots: NIOSSLTrustRoots? { ca.flatMap { try? NIOSSLCertificate(bytes: $0.rootCertificateDER, format: .der) }.map { .certificates([$0]) } }

    @Sendable static func defaultResponder(_ head: HTTPRequestHead, _ body: Data, _ trailers: HTTPHeaders?) -> OriginReply {
        switch head.uri {
        case "/hello": return OriginReply(headers: [("Content-Type", "text/plain")], body: Data("hello".utf8))
        case "/json": return OriginReply(headers: [("Content-Type", "application/json")], body: Data(#"{"ok":true,"msg":"hello"}"#.utf8))
        case "/echo": return OriginReply(headers: [("Content-Type", head.headers.first(name: "content-type") ?? "application/octet-stream"), ("X-Method", head.method.rawValue)], body: body)
        case "/trailers": return OriginReply(headers: [("Content-Type", "text/plain"), ("Trailer", "x-done")], body: Data("with-trailers".utf8), trailers: [("x-done", "yes")])
        case "/close": return OriginReply(headers: [("Content-Type", "text/plain")], body: Data("bye".utf8), closeAfter: true)
        case "/early413": return OriginReply(status: .payloadTooLarge, headers: [("Content-Type", "text/plain")], body: Data("too large".utf8), closeAfter: true, earlyOnHead: true)
        case "/reject-h2": return OriginReply(status: .payloadTooLarge, headers: [("Content-Type", "text/plain")], body: Data("rejected".utf8), resetNoErrorOnHead: true)
        case "/ws": return OriginReply(status: .switchingProtocols, wsProtocol: head.headers.first(name: "sec-websocket-protocol"))
        default:
            if head.uri.hasPrefix("/status/"), let code = Int(head.uri.dropFirst(8)) {
                return OriginReply(status: .init(statusCode: code), headers: [("Content-Type", "text/plain")], body: (code == 204 || code == 304) ? Data() : Data("status-\(code)".utf8))
            }
            return OriginReply(headers: [("Content-Type", "text/plain"), ("X-URI", head.uri)], body: Data("ok:\(head.uri)".utf8))
        }
    }

    private final class OriginHTTPHandler: ChannelInboundHandler, RemovableChannelHandler {
        typealias InboundIn = HTTPServerRequestPart
        typealias OutboundOut = HTTPServerResponsePart
        let responder: Responder, log: OSAllocatedUnfairLock<Log>, metadata: HTTP2StreamMetadataHandler?
        var head: HTTPRequestHead?, body = Data(), ignoring = false
        init(responder: @escaping Responder, log: OSAllocatedUnfairLock<Log>, metadata: HTTP2StreamMetadataHandler?) {
            (self.responder, self.log, self.metadata) = (responder, log, metadata)
        }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            switch unwrapInboundIn(data) {
            case .head(let h):
                (head, ignoring) = (h, false)
                body.removeAll(keepingCapacity: true)
                if h.headers.contains(name: "expect") { context.writeAndFlush(wrapOutboundOut(.head(.init(version: h.version, status: .continue))), promise: nil) }
                if h.uri == "/early413" || h.uri == "/reject-h2" {
                    let probe = responder(h, Data(), nil)
                    if probe.earlyOnHead || probe.resetNoErrorOnHead {
                        ignoring = true
                        let sid = metadata?.initialHeaders.map { Int($0.streamID) }
                        log.withLock { $0.requests.append(CapturedRequest(head: h, body: Data(), trailers: nil, streamID: sid)) }
                        writeReply(probe, for: h, context: context)
                    }
                }
            case .body(let buf): if !ignoring { body.append(contentsOf: buf.readableBytesView) }
            case .end(let trailers):
                if ignoring {
                    (ignoring, head) = (false, nil)
                    return
                }
                guard let h = head else { return }
                let capturedBody = body, sid = metadata?.initialHeaders.map { Int($0.streamID) }
                head = nil
                log.withLock { $0.requests.append(CapturedRequest(head: h, body: capturedBody, trailers: trailers, streamID: sid)) }
                let reply = responder(h, capturedBody, trailers)
                if reply.dropSilently { return context.close(promise: nil) }
                if reply.status == .switchingProtocols, metadata == nil { return upgradeWebSocket(h, reply: reply, context: context) }
                if reply.delayMs > 0 { context.eventLoop.assumeIsolated().scheduleTask(in: .milliseconds(Int64(reply.delayMs))) { self.writeReply(reply, for: h, context: context) } }
                else { writeReply(reply, for: h, context: context) }
            }
        }
        func errorCaught(context: ChannelHandlerContext, error: Error) { context.close(promise: nil) }
        private func writeReply(_ reply: OriginReply, for req: HTTPRequestHead, context: ChannelHandlerContext) {
            let isH2 = metadata != nil
            var headers = HTTPHeaders(reply.headers)
            if !isH2 {
                if !reply.trailers.isEmpty { headers.replaceOrAdd(name: "Transfer-Encoding", value: "chunked") }
                else if !headers.contains(name: "content-length") && !headers.contains(name: "transfer-encoding") && reply.status != .noContent && reply.status != .notModified {
                    headers.add(name: "Content-Length", value: String(reply.body.count))
                }
                if reply.closeAfter { headers.replaceOrAdd(name: "Connection", value: "close") }
            }
            context.write(wrapOutboundOut(.head(.init(version: isH2 ? .http2 : .http1_1, status: reply.status, headers: headers))), promise: nil)
            if req.method != .HEAD && !reply.body.isEmpty { context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(bytes: reply.body)))), promise: nil) }
            let future = context.writeAndFlush(wrapOutboundOut(.end(reply.trailers.isEmpty ? nil : HTTPHeaders(reply.trailers))))
            if reply.resetNoErrorOnHead, isH2 {
                future.assumeIsolated().whenComplete { _ in
                    if let codec = try? context.pipeline.syncOperations.context(handlerType: HTTP2FramePayloadToHTTP1ServerCodec.self) {
                        codec.writeAndFlush(NIOAny(HTTP2Frame.FramePayload.rstStream(.noError)), promise: nil)
                    }
                }
            } else if reply.closeAfter && !isH2 { future.assumeIsolated().whenComplete { _ in context.close(promise: nil) } }
        }
        private func upgradeWebSocket(_ req: HTTPRequestHead, reply: OriginReply, context: ChannelHandlerContext) {
            let key = req.headers.first(name: "sec-websocket-key") ?? ""
            let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
            var text = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n"
            if let proto = reply.wsProtocol { text += "Sec-WebSocket-Protocol: \(proto)\r\n" }
            if let ext = reply.wsExtensions { text += "Sec-WebSocket-Extensions: \(ext)\r\n" }
            let raw = Data((text + "\r\n").utf8)
            let p = context.pipeline.syncOperations
            do {
                let enc = try p.handler(type: HTTPResponseEncoder.self), framer = try p.handler(type: HTTP1TransferCodingFramer<HTTPResponseHead>.self)
                let dec = try p.handler(type: ByteToMessageHandler<HTTPRequestDecoder>.self)
                try p.addHandler(EchoRawHandler())
                p.removeHandler(context: context, promise: nil)
                p.removeHandler(enc, promise: nil)
                p.removeHandler(framer, promise: nil)
                p.removeHandler(dec, promise: nil)
                context.channel.writeAndFlush(ByteBuffer(bytes: raw), promise: nil)
            } catch { context.close(promise: nil) }
        }
    }
    private final class EchoRawHandler: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        func channelRead(context: ChannelHandlerContext, data: NIOAny) { context.writeAndFlush(data, promise: nil) }
    }
}

final class TestProxy: Sendable {
    let server: ProxyServer, store: FlowStore, ca: CertificateAuthority, passthrough: PassthroughRegistry
    let rules: RuleSnapshotProvider?, breakpoints: BreakpointCoordinator?, traffic: TrafficPolicyProvider?, assets: ManagedAssetStore?
    private let tempRoot: URL
    var port: Int { server.boundPort! }

    private init(server: ProxyServer, store: FlowStore, ca: CertificateAuthority, passthrough: PassthroughRegistry,
                 rules: RuleSnapshotProvider?, breakpoints: BreakpointCoordinator?, traffic: TrafficPolicyProvider?, assets: ManagedAssetStore?, tempRoot: URL) {
        (self.server, self.store, self.ca, self.passthrough, self.rules, self.breakpoints, self.traffic, self.assets, self.tempRoot) = (
            server, store, ca, passthrough, rules, breakpoints, traffic, assets, tempRoot)
    }

    static func start(
        configuration: ProxyConfiguration? = nil, trustRoots: NIOSSLTrustRoots? = nil, rules: [Rule] = [], enableRules: Bool = false,
        breakpoints: BreakpointCoordinator? = nil, traffic: TrafficPolicy? = nil, assets: ManagedAssetStore? = nil,
        processLookup: ProcessLookup = .none, store providedStore: FlowStore? = nil, passthrough: PassthroughRegistry = PassthroughRegistry(),
        composeLimits: ComposeService.Limits? = nil, limits: RulesLimits = RulesLimits()
    ) async throws -> TestProxy {
        let ca = try CertificateAuthority.generate(commonName: "ProxyWoman Test CA")
        let tempRoot = try makeTempDir("pw-proxy")
        let store = providedStore ?? FlowStore(bodyDirectory: tempRoot.appendingPathComponent("bodies"), maxFlows: 200)
        var config = configuration ?? ProxyConfiguration()
        if configuration == nil { config.port = 0 }
        if config.rootCertificatePEM == nil { config.rootCertificatePEM = ca.rootCertificatePEM }
        if let trustRoots { config.upstreamTrustRoots = trustRoots }
        let ruleProvider: RuleSnapshotProvider? = (enableRules || !rules.isEmpty) ? RuleSnapshotProvider(RuleSnapshot(revision: 1, rules: rules)) : nil
        let trafficProvider = traffic.map { TrafficPolicyProvider($0) }
        let spoolDir = tempRoot.appendingPathComponent("spool")
        let runtime = BreakpointBodyRuntime(directory: spoolDir, budgets: assets?.bodyBudgets ?? OwnedFileBudgets(limits: limits), limits: limits)
        let drain = ProxyDrainDeadline { loop, expire in
            let task = loop.scheduleTask(in: .milliseconds(400), expire)
            return { task.cancel() }
        }
        let server = ProxyServer(
            configuration: config, certificateAuthority: ca, store: store, passthrough: passthrough, processLookup: processLookup,
            drainDeadline: drain, rules: ruleProvider, assets: assets, breakpoints: breakpoints, bodyRuntime: runtime,
            breakpointSpoolDirectory: spoolDir, composeLimits: composeLimits, traffic: trafficProvider)
        try await server.start()
        return TestProxy(server: server, store: store, ca: ca, passthrough: passthrough, rules: ruleProvider, breakpoints: breakpoints,
                         traffic: trafficProvider, assets: assets, tempRoot: tempRoot)
    }

    var caTrustRoots: NIOSSLTrustRoots { .certificates([try! NIOSSLCertificate(bytes: ca.rootCertificateDER, format: .der)]) }
    func stop() async {
        try? await server.stop()
        try? FileManager.default.removeItem(at: tempRoot)
    }
}

final class RawClient: Sendable {
    private let group: MultiThreadedEventLoopGroup, channel: Channel, received: OSAllocatedUnfairLock<[UInt8]>
    private init(group: MultiThreadedEventLoopGroup, channel: Channel, received: OSAllocatedUnfairLock<[UInt8]>) {
        (self.group, self.channel, self.received) = (group, channel, received)
    }
    static func connect(port: Int) async throws -> RawClient {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1), received = OSAllocatedUnfairLock<[UInt8]>(initialState: [])
        do {
            let channel = try await ClientBootstrap(group: group)
                .channelInitializer { ch in ch.eventLoop.makeCompletedFuture { try ch.pipeline.syncOperations.addHandler(Collector(received: received)) } }
                .connect(host: "127.0.0.1", port: port).get()
            return RawClient(group: group, channel: channel, received: received)
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
    }
    func send(_ string: String) async throws { try await send(bytes: Array(string.utf8)) }
    func send(bytes: [UInt8]) async throws { try await channel.writeAndFlush(ByteBuffer(bytes: bytes)).get() }
    func startTLS(trustRoots: NIOSSLTrustRoots, serverName: String?, alpn: [String] = ["http/1.1"]) async throws {
        var cfg = TLSConfiguration.makeClientConfiguration()
        cfg.trustRoots = trustRoots
        cfg.applicationProtocols = alpn
        let ctx = try NIOSSLContext(configuration: cfg), promise = channel.eventLoop.makePromise(of: Void.self), ch = self.channel
        ch.eventLoop.execute {
            do {
                let tls = try NIOSSLClientHandler(context: ctx, serverHostname: serverName)
                try ch.pipeline.syncOperations.addHandler(tls, position: .first)
                try ch.pipeline.syncOperations.addHandler(HandshakeWaiter(promise: promise), position: .after(tls))
            } catch { promise.fail(error) }
        }
        try await promise.futureResult.get()
    }
    func receive(until marker: String, timeout: Duration = .seconds(5)) async throws -> String {
        let needle = Array(marker.utf8)
        var out: [UInt8]?
        try await waitUntil(timeout: timeout, "marker \(marker.debugDescription)") {
            out = received.withLock { bytes in
                guard bytes.count >= needle.count else { return nil }
                for start in 0...(bytes.count - needle.count) where bytes[start..<(start + needle.count)].elementsEqual(needle) {
                    let end = start + needle.count
                    defer { bytes.removeFirst(end) }
                    return Array(bytes[..<end])
                }
                return nil
            }
            return out != nil
        }
        return String(decoding: out!, as: UTF8.self)
    }
    func receive(count: Int, timeout: Duration = .seconds(5)) async throws -> [UInt8] {
        try await waitUntil(timeout: timeout, "\(count) bytes") { received.withLock { $0.count >= count } }
        return received.withLock { bytes in
            defer { bytes.removeFirst(count) }
            return Array(bytes.prefix(count))
        }
    }
    func readHTTPResponse(timeout: Duration = .seconds(5)) async throws -> (status: Int, head: String, body: String) {
        let head = try await receive(until: "\r\n\r\n", timeout: timeout)
        let status = Int(head.split(separator: "\r\n", maxSplits: 1).first?.split(separator: " ").dropFirst().first ?? "") ?? 0
        let lines = head.components(separatedBy: "\r\n")
        if let clLine = lines.first(where: { $0.lowercased().hasPrefix("content-length:") }),
           let len = Int(clLine.split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces) ?? "") {
            return (status, head, String(decoding: len > 0 ? try await receive(count: len, timeout: timeout) : [], as: UTF8.self))
        }
        if lines.contains(where: { $0.lowercased().hasPrefix("transfer-encoding:") && $0.lowercased().contains("chunked") }) {
            var body = Data()
            while true {
                let sizeHex = try await receive(until: "\r\n", timeout: timeout).split(separator: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
                let size = Int(sizeHex, radix: 16) ?? 0
                if size == 0 {
                    while try await receive(until: "\r\n", timeout: timeout) != "\r\n" {}
                    break
                }
                body.append(contentsOf: try await receive(count: size, timeout: timeout))
                _ = try await receive(count: 2, timeout: timeout)
            }
            return (status, head, String(decoding: body, as: UTF8.self))
        }
        return (status, head, "")
    }
    func waitUntilClosed(timeout: Duration = .seconds(5)) async throws { try await waitUntil(timeout: timeout, "close") { !channel.isActive } }
    func close() async {
        try? await channel.close().get()
        try? await group.shutdownGracefully()
    }
    private final class Collector: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        let received: OSAllocatedUnfairLock<[UInt8]>
        init(received: OSAllocatedUnfairLock<[UInt8]>) { self.received = received }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let buf = unwrapInboundIn(data)
            received.withLock { $0.append(contentsOf: buf.readableBytesView) }
        }
    }
    private final class HandshakeWaiter: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        let promise: EventLoopPromise<Void>
        init(promise: EventLoopPromise<Void>) { self.promise = promise }
        func handlerAdded(context: ChannelHandlerContext) { if !context.channel.isActive { promise.fail(ChannelError.eof) } }
        func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
            if case TLSUserEvent.handshakeCompleted = event { promise.succeed() }
            context.fireUserInboundEventTriggered(event)
        }
        func errorCaught(context: ChannelHandlerContext, error: Error) {
            promise.fail(error)
            context.fireErrorCaught(error)
        }
        func channelInactive(context: ChannelHandlerContext) {
            promise.fail(ChannelError.eof)
            context.fireChannelInactive()
        }
    }
}

final class H2Client: Sendable {
    struct Response: Sendable { var status = 0, headers = HTTPHeaders(), body = "", trailers: HTTPHeaders? = nil }
    let channel: Channel, selected: NegotiatedHTTPProtocol
    private let group: MultiThreadedEventLoopGroup
    private init(channel: Channel, selected: NegotiatedHTTPProtocol, group: MultiThreadedEventLoopGroup) { (self.channel, self.selected, self.group) = (channel, selected, group) }
    static func connectThroughProxy(proxyPort: Int, targetHost: String = "localhost", targetPort: Int,
                                    trustRoots: NIOSSLTrustRoots, alpn: [String] = ["h2", "http/1.1"]) async throws -> H2Client {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1), loop = group.next()
        var cfg = TLSConfiguration.makeClientConfiguration()
        cfg.trustRoots = trustRoots
        cfg.applicationProtocols = alpn
        let sslContext = try NIOSSLContext(configuration: cfg), tunnel = loop.makePromise(of: Void.self)
        do {
            let channel = try await ClientBootstrap(group: loop)
                .channelInitializer { ch in ch.eventLoop.makeCompletedFuture { try ch.pipeline.syncOperations.addHandler(ConnectAckHandler(promise: tunnel)) } }
                .connect(host: "127.0.0.1", port: proxyPort).get()
            let authority = "\(targetHost):\(targetPort)"
            try await channel.writeAndFlush(ByteBuffer(string: "CONNECT \(authority) HTTP/1.1\r\nHost: \(authority)\r\n\r\n")).get()
            try await tunnel.futureResult.get()
            let sni = TLSInterception.isIPLiteral(targetHost) ? nil : targetHost
            let selected = try await loop.flatSubmit {
                channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(NIOSSLClientHandler(context: sslContext, serverHostname: sni)) }.flatMap {
                    HTTP2Pipeline.installNegotiation(on: channel) { proto, ch in
                        guard proto == .http2 else { return ch.eventLoop.makeSucceededVoidFuture() }
                        return ch.configureHTTP2Pipeline(mode: .client, inboundStreamInitializer: { $0.close() }).map { _ in () }
                    }
                }.flatMap(\.readyProtocol)
            }.get()
            return H2Client(channel: channel, selected: selected, group: group)
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
    }
    func request(method: String = "GET", path: String = "/", authority: String = "localhost",
                 headers extra: [(String, String)] = [], body: String? = nil, trailers: [(String, String)]? = nil) async throws -> Response {
        let ch = self.channel
        return try await ch.eventLoop.flatSubmit {
            let promise = ch.eventLoop.makePromise(of: Response.self)
            do {
                let mux = try ch.pipeline.syncOperations.handler(type: HTTP2StreamMultiplexer.self)
                mux.createStreamChannel { child in child.eventLoop.makeCompletedFuture { try child.pipeline.syncOperations.addHandler(StreamCollector(promise: promise)) } }.whenComplete { result in
                    switch result {
                    case .failure(let error): promise.fail(error)
                    case .success(let child):
                        var hpack = HPACKHeaders([(":method", method), (":scheme", "https"), (":authority", authority), (":path", path)])
                        for (k, v) in extra { hpack.add(name: k.lowercased(), value: v) }
                        child.write(HTTP2Frame.FramePayload.headers(.init(headers: hpack, endStream: body == nil && trailers == nil)), promise: nil)
                        if let body { child.write(HTTP2Frame.FramePayload.data(.init(data: .byteBuffer(ByteBuffer(string: body)), endStream: trailers == nil)), promise: nil) }
                        if let trailers { child.write(HTTP2Frame.FramePayload.headers(.init(headers: HPACKHeaders(trailers), endStream: true)), promise: nil) }
                        child.flush()
                    }
                }
            } catch { promise.fail(error) }
            return promise.futureResult
        }.get()
    }
    func stop() async {
        try? await channel.close().get()
        try? await group.shutdownGracefully()
    }
    private final class ConnectAckHandler: ChannelInboundHandler, RemovableChannelHandler {
        typealias InboundIn = ByteBuffer
        let promise: EventLoopPromise<Void>
        var buf = Data()
        init(promise: EventLoopPromise<Void>) { self.promise = promise }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            buf.append(contentsOf: unwrapInboundIn(data).readableBytesView)
            guard let range = buf.range(of: Data("\r\n\r\n".utf8)) else { return }
            let status = String(decoding: buf[..<range.lowerBound], as: UTF8.self), rem = buf[range.upperBound...]
            context.pipeline.syncOperations.removeHandler(context: context, promise: nil)
            if status.contains(" 200 ") {
                promise.succeed(())
                if !rem.isEmpty { context.fireChannelRead(NIOAny(ByteBuffer(bytes: rem))) }
            } else { promise.fail(HTTPTransportError.closed) }
        }
        func errorCaught(context: ChannelHandlerContext, error: Error) { promise.fail(error) }
        func channelInactive(context: ChannelHandlerContext) { promise.fail(ChannelError.eof) }
    }
    private final class StreamCollector: ChannelInboundHandler {
        typealias InboundIn = HTTP2Frame.FramePayload
        let promise: EventLoopPromise<Response>
        var response = Response(), done = false
        init(promise: EventLoopPromise<Response>) { self.promise = promise }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            guard !done else { return }
            switch unwrapInboundIn(data) {
            case .headers(let payload):
                if response.status == 0 {
                    for h in payload.headers { if h.name == ":status" { response.status = Int(h.value) ?? 0 } else { response.headers.add(name: h.name, value: h.value) } }
                } else { response.trailers = HTTPHeaders(payload.headers.map { ($0.name, $0.value) }) }
                if payload.endStream {
                    done = true
                    promise.succeed(response)
                }
            case .data(let payload):
                if case .byteBuffer(let bytes) = payload.data { response.body += String(buffer: bytes) }
                if payload.endStream {
                    done = true
                    promise.succeed(response)
                }
            case .rstStream:
                done = true
                promise.fail(HTTPTransportError.closed)
            default: break
            }
        }
        func errorCaught(context: ChannelHandlerContext, error: Error) {
            guard !done else { return }
            done = true
            promise.fail(error)
        }
        func channelInactive(context: ChannelHandlerContext) {
            guard !done else { return }
            done = true
            promise.fail(ChannelError.eof)
        }
    }
}

enum WSWire {
    static func frame(opcode: UInt8, fin: Bool = true, rsv1: Bool = false, masked: Bool = true, payload: Data = Data()) -> [UInt8] {
        var out: [UInt8] = [(fin ? 0x80 : 0) | (rsv1 ? 0x40 : 0) | (opcode & 0x0F)]
        let maskBit: UInt8 = masked ? 0x80 : 0
        if payload.count < 126 { out.append(maskBit | UInt8(payload.count)) }
        else if payload.count <= Int(UInt16.max) { out += [maskBit | 126, UInt8((payload.count >> 8) & 0xFF), UInt8(payload.count & 0xFF)] }
        else {
            out.append(maskBit | 127)
            for shift in stride(from: 56, through: 0, by: -8) { out.append(UInt8((UInt64(payload.count) >> shift) & 0xFF)) }
        }
        if masked {
            let key: [UInt8] = [0x12, 0x34, 0x56, 0x78]
            out += key
            for (i, byte) in payload.enumerated() { out.append(byte ^ key[i & 3]) }
        } else { out.append(contentsOf: payload) }
        return out
    }
}

final class WebSocketDeflater {
    private let stream: UnsafeMutablePointer<z_stream>
    private var initialized = false
    init(windowBits: Int = 15) throws {
        stream = .allocate(capacity: 1)
        stream.initialize(to: z_stream())
        guard deflateInit2_(stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -Int32(windowBits), 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw HTTPTransportError.cancelled
        }
        initialized = true
    }
    func message(_ input: Data) throws -> Data {
        var output = Data()
        try input.withUnsafeBytes { src in
            stream.pointee.next_in = UnsafeMutablePointer(mutating: src.baseAddress?.assumingMemoryBound(to: UInt8.self))
            stream.pointee.avail_in = UInt32(input.count)
            defer {
                stream.pointee.next_in = nil
                stream.pointee.next_out = nil
            }
            repeat {
                var chunk = [UInt8](repeating: 0, count: 32_768)
                let status = chunk.withUnsafeMutableBufferPointer { dst in
                    stream.pointee.next_out = dst.baseAddress
                    stream.pointee.avail_out = UInt32(dst.count)
                    return deflate(stream, Z_SYNC_FLUSH)
                }
                guard status == Z_OK else { throw HTTPTransportError.cancelled }
                output.append(contentsOf: chunk.prefix(32_768 - Int(stream.pointee.avail_out)))
            } while stream.pointee.avail_in > 0 || stream.pointee.avail_out == 0
        }
        guard output.suffix(4) == Data([0, 0, 255, 255]) else { throw HTTPTransportError.cancelled }
        output.removeLast(4)
        return output
    }
    deinit {
        if initialized { deflateEnd(stream) }
        stream.deinitialize(count: 1)
        stream.deallocate()
    }
}

func makeRule(name: String = "rule", order: Int = 0, rows: [ConditionRow] = [], actions: [ActionKind], isFinal: Bool = false) -> Rule {
    Rule(id: UUID(), name: name, enabled: true, order: order, conditions: ConditionGroup(mode: .all, rows: rows), actions: actions.map { RuleAction($0, isFinal: isFinal) })
}
