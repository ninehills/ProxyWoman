import Darwin
import FlowStore
import NIOCore
import NIOHPACK
import NIOHTTP1
import NIOHTTP2
import NIOTLS
import RulesEngine

enum NegotiatedHTTPProtocol: Sendable { case http1, http2 }
struct HTTPProtocolNegotiation: Sendable { let readyProtocol: EventLoopFuture<NegotiatedHTTPProtocol> }
struct HTTP2StreamHeaders: Sendable {
    enum Kind: Sendable { case informational, initial, trailers }
    let regularHeaders: HTTPHeaders, authority: String?
    var scheme: String? = nil, path: String? = nil, method: String? = nil
    let endStream: Bool, streamID: HTTP2StreamID, kind: Kind
}

enum HTTP2Pipeline {
    static func installNegotiation(
        on channel: Channel, configure: @escaping @Sendable (NegotiatedHTTPProtocol, Channel) -> EventLoopFuture<Void>
    ) -> EventLoopFuture<HTTPProtocolNegotiation> {
        channel.eventLoop.makeCompletedFuture {
            let completion = NegotiationCompletion(loop: channel.eventLoop)
            let handler = ApplicationProtocolNegotiationHandler { result, channel in
                let selected: NegotiatedHTTPProtocol
                switch result {
                case .negotiated("h2"): selected = .http2
                case .negotiated("http/1.1"), .fallback: selected = .http1
                case .negotiated(let token):
                    let error = HTTP2TransportError.unsupportedALPN(token)
                    completion.fail(error, channel: channel)
                    return channel.eventLoop.makeFailedFuture(error)
                }
                let configured = configure(selected, channel).hop(to: channel.eventLoop)
                configured.assumeIsolated().whenComplete {
                    switch $0 {
                    case .success: completion.succeed(selected, channel: channel)
                    case .failure(let error): completion.fail(error, channel: channel)
                    }
                }
                return configured
            }
            do { try channel.pipeline.syncOperations.addHandlers([completion, handler]) }
            catch {
                completion.fail(error, channel: channel)
                throw error
            }
            return HTTPProtocolNegotiation(readyProtocol: completion.promise.futureResult)
        }
    }
    static func installServer(on channel: Channel, connection: ClientConnectionContext, authority: RequestTarget) -> EventLoopFuture<Void> {
        let owner = NIOLoopBound(connection, eventLoop: channel.eventLoop)
        return installServer(on: channel, limits: connection.limits) { child in
            child.eventLoop.makeCompletedFuture {
                let metadata = HTTP2StreamMetadataHandler(role: .request, limits: owner.value.limits)
                try child.pipeline.syncOperations.addHandlers([
                    metadata, HTTP2FramePayloadToHTTP1ServerCodec(),
                    HTTP2DownstreamHandler(channel: child, connection: owner.value, authority: authority, metadata: metadata),
                ])
            }
        }
    }
    static func installServer(
        on channel: Channel, limits: HTTPTransportLimits, streamInitializer: @escaping @Sendable (Channel) -> EventLoopFuture<Void>
    ) -> EventLoopFuture<Void> {
        channel.eventLoop.makeCompletedFuture { _ = try installCore(on: channel, mode: .server, limits: limits, inboundStreamInitializer: streamInitializer) }
    }
    static func installClient(on channel: Channel, route: UpstreamRoute, limits: HTTPTransportLimits) -> EventLoopFuture<HTTP2Session> {
        channel.eventLoop.preconditionInEventLoop()
        let promise = channel.eventLoop.makePromise(of: HTTP2Session.self)
        do {
            let (mux, observer) = try installCore(on: channel, mode: .client, limits: limits, inboundStreamInitializer: { $0.close() })
            let session = HTTP2Session(channel: channel, route: route, limits: limits, multiplexer: mux)
            observer.session = session
            promise.assumeIsolated().succeed(session)
        } catch { promise.fail(error) }
        return promise.futureResult
    }
    private static func installCore(
        on channel: Channel, mode: NIOHTTP2Handler.ParserMode, limits: HTTPTransportLimits,
        inboundStreamInitializer: @escaping @Sendable (Channel) -> EventLoopFuture<Void>
    ) throws -> (HTTP2StreamMultiplexer, HTTP2ConnectionObserver) {
        let server = mode == .server
        var list: HTTP2Settings = [
            .init(parameter: .maxConcurrentStreams, value: server ? limits.downstreamStreams : 0),
            .init(parameter: .initialWindowSize, value: limits.receiveWindow),
            .init(parameter: .maxHeaderListSize, value: limits.headerBytes),
        ]
        if !server { list.append(.init(parameter: .enablePush, value: 0)) }
        let mux = HTTP2StreamMultiplexer(
            mode: mode, channel: channel, targetWindowSize: limits.receiveWindow,
            outboundBufferSizeHighWatermark: limits.highWatermark, outboundBufferSizeLowWatermark: limits.lowWatermark,
            inboundStreamInitializer: inboundStreamInitializer)
        let observer = HTTP2ConnectionObserver()
        try channel.pipeline.syncOperations.addHandlers([NIOHTTP2Handler(mode: mode, initialSettings: list), observer, mux])
        return (mux, observer)
    }
}

private final class NegotiationCompletion: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    let promise: EventLoopPromise<NegotiatedHTTPProtocol>
    private var settled = false
    init(loop: EventLoop) { promise = loop.makePromise() }
    func succeed(_ selected: NegotiatedHTTPProtocol, channel: Channel) {
        guard !settled else { return }
        settled = true
        promise.succeed(selected)
        channel.pipeline.syncOperations.removeHandler(self, promise: nil)
    }
    func fail(_ error: Error, channel: Channel) {
        guard !settled else { return }
        settled = true
        promise.fail(error)
        channel.close(promise: nil)
    }
    func errorCaught(context: ChannelHandlerContext, error: Error) {
        fail(error, channel: context.channel)
        context.fireErrorCaught(error)
    }
    func channelInactive(context: ChannelHandlerContext) {
        fail(HTTPTransportError.closed, channel: context.channel)
        context.fireChannelInactive()
    }
}

final class HTTP2ConnectionObserver: ChannelInboundHandler {
    typealias InboundIn = HTTP2Frame
    typealias InboundOut = HTTP2Frame
    var session: HTTP2Session?
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data).payload {
        case .settings(.settings(let settings)): session?.receivedPeerSettings(settings)
        case .goAway(let lastStreamID, let errorCode, _): session?.receivedGoAway(lastStreamID: lastStreamID, errorCode: errorCode)
        default: break
        }
        context.fireChannelRead(data)
    }
    func errorCaught(context: ChannelHandlerContext, error: Error) {
        let connectionError = !(error is NIOHTTP2Errors.StreamError)
        if connectionError { session?.close(error: error) }
        context.fireErrorCaught(error)
        if connectionError { context.close(promise: nil) }
    }
    func channelInactive(context: ChannelHandlerContext) {
        session?.close(error: nil)
        context.fireChannelInactive()
    }
}

final class HTTP2StreamMetadataHandler: ChannelInboundHandler, ChannelOutboundHandler {
    typealias InboundIn = HTTP2Frame.FramePayload
    typealias InboundOut = HTTP2Frame.FramePayload
    typealias OutboundIn = HTTP2Frame.FramePayload
    typealias OutboundOut = HTTP2Frame.FramePayload
    enum Role { case request, response }
    private let role: Role, limits: HTTPTransportLimits
    private(set) var initialHeaders: HTTP2StreamHeaders?, currentHeaders: HTTP2StreamHeaders?, trailingHeaders: HTTP2StreamHeaders?
    private var receivedFinalHead = false
    init(role: Role, limits: HTTPTransportLimits) { (self.role, self.limits) = (role, limits) }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        do {
            if case .headers(let headers) = unwrapInboundIn(data) {
                try validateBudget(headers.headers)
                var regular = HTTPHeaders()
                var authority: String?, scheme: String?, path: String?, method: String?, status: String?
                for h in headers.headers {
                    switch h.name {
                    case ":authority": authority = h.value
                    case ":scheme": scheme = h.value
                    case ":path": path = h.value
                    case ":method": method = h.value
                    case ":status": status = h.value
                    default: if !h.name.hasPrefix(":") { regular.add(name: h.name, value: h.value) }
                    }
                }
                let trailers = receivedFinalHead
                if role == .request, !trailers {
                    authority = authority ?? regular.first(name: "host")
                    let defaultPort = scheme == "http" ? 80 : 443
                    guard let authority, let ep = Self.parseEndpoint(authority, defaultPort: defaultPort),
                          regular["host"].allSatisfy({ Self.parseEndpoint($0, defaultPort: defaultPort).map { $0 == ep } == true })
                    else { throw HTTP2TransportError.invalidAuthority }
                }
                guard let options = context.channel.syncOptions else { throw ChannelError.operationUnsupported }
                let streamID = try options.getOption(HTTP2StreamChannelOptions.streamID)
                let kind: HTTP2StreamHeaders.Kind = trailers ? .trailers : (role == .response && status?.hasPrefix("1") == true ? .informational : .initial)
                let snapshot = HTTP2StreamHeaders(regularHeaders: regular, authority: authority, scheme: scheme, path: path, method: method,
                                                  endStream: headers.endStream, streamID: streamID, kind: kind)
                if kind == .initial { (initialHeaders, receivedFinalHead) = (snapshot, true) }
                currentHeaders = snapshot
                if trailers { trailingHeaders = snapshot }
                context.fireUserInboundEventTriggered(snapshot)
            }
            context.fireChannelRead(data)
        } catch {
            context.fireErrorCaught(error)
            context.close(promise: nil)
        }
    }
    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        do {
            if case .headers(let headers) = unwrapOutboundIn(data) { try validateBudget(headers.headers) }
            context.write(data, promise: promise)
        } catch {
            promise?.fail(error)
            context.fireErrorCaught(error)
            context.close(promise: nil)
        }
    }
    private func validateBudget(_ headers: HPACKHeaders) throws {
        var bytes = 0, fields = 0
        for h in headers {
            fields += 1
            bytes += h.name.utf8.count + h.value.utf8.count + 32
            guard fields <= limits.headerFields, bytes <= limits.headerBytes else { throw HTTP2TransportError.headerLimitExceeded }
        }
    }
    static func sameEndpoint(_ left: String, _ right: String, defaultPort: Int) -> Bool {
        guard let lhs = parseEndpoint(left, defaultPort: defaultPort), let rhs = parseEndpoint(right, defaultPort: defaultPort) else { return false }
        return lhs == rhs
    }
    private static func parseEndpoint(_ text: String, defaultPort: Int) -> (host: String, port: Int)? {
        guard !text.isEmpty, text.utf8.allSatisfy({ $0 > 32 && $0 < 127 }), !text.contains(where: { "/@?#\\".contains($0) }) else { return nil }
        let host: String, remainder: Substring
        if text.first == "[" {
            guard let end = text.firstIndex(of: "]") else { return nil }
            var addr = in6_addr(), buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_pton(AF_INET6, String(text[text.index(after: text.startIndex)..<end]), &addr) == 1,
                  inet_ntop(AF_INET6, &addr, &buf, socklen_t(buf.count)) != nil else { return nil }
            host = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            remainder = text[text.index(after: end)...]
        } else {
            let split = text.firstIndex(of: ":") ?? text.endIndex, h = text[..<split]
            guard !h.isEmpty, h.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_" }) else { return nil }
            (host, remainder) = (h.lowercased(), text[split...])
        }
        if remainder.isEmpty { return (host, defaultPort) }
        let portText = remainder.dropFirst()
        guard remainder.first == ":", !portText.isEmpty, portText.allSatisfy(\.isNumber), let port = UInt16(portText), port > 0 else { return nil }
        return (host, Int(port))
    }
}

final class HTTP2DownstreamHandler: ChannelInboundHandler, DownstreamResponseWriter {
    typealias InboundIn = HTTPServerRequestPart
    let channel: Channel, version: HTTPWireVersion = .http2
    var eventLoop: EventLoop { channel.eventLoop }
    var isWritable: Bool { channel.isWritable }
    var isActive: Bool { channel.isActive }
    private let connection: ClientConnectionContext, authority: RequestTarget, metadata: HTTP2StreamMetadataHandler
    private var exchange: HTTPExchange?, finished = false, lastWrite: EventLoopFuture<Void>?
    private(set) var reading = true
    init(channel: Channel, connection: ClientConnectionContext, authority: RequestTarget, metadata: HTTP2StreamMetadataHandler) {
        (self.channel, self.connection, self.authority, self.metadata) = (channel, connection, authority, metadata)
    }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !finished else { return }
        let part = unwrapInboundIn(data)
        guard case .head(var head) = part else {
            exchange?.requestReadStarted()
            exchange?.receiveRequest(part)
            return
        }
        guard connection.permitsExchange, exchange == nil, let initial = metadata.initialHeaders else { return abort(HTTPTransportError.closed) }
        guard initial.scheme == "https", initial.method != "CONNECT", let path = initial.path, !path.contains("#"),
              path.utf8.allSatisfy({ $0 > 32 && $0 != 127 }), path.hasPrefix("/") || (path == "*" && initial.method == "OPTIONS")
        else { return reject(.badRequest, head: head, initial: initial) }
        guard let requested = initial.authority, HTTP2StreamMetadataHandler.sameEndpoint(requested, authority.authority, defaultPort: 443)
        else { return reject(.misdirectedRequest, head: head, initial: initial) }
        (head.version, head.headers) = (.http2, initial.regularHeaders)
        var target = authority
        target.originForm = head.uri
        exchange = HTTPExchange(
            requestHead: head, target: target, scheme: "https", downstream: self, connection: connection,
            transport: .init(downstreamRequest: .http2, downstreamStreamID: Int(initial.streamID)),
            requestInitialEndStream: initial.endStream, requestReadBatch: true)
        exchange?.execute()
    }
    func channelReadComplete(context: ChannelHandlerContext) {
        exchange?.requestReadComplete()
        context.fireChannelReadComplete()
    }
    private func reject(_ status: HTTPResponseStatus, head: HTTPRequestHead, initial: HTTP2StreamHeaders) {
        let headers = HTTPHeaders([("content-length", "0")])
        let recorder = connection.environment.recording.activeStore.map {
            FlowRecorder(
                store: $0, scheme: "https", method: head.method.rawValue, host: authority.host, port: authority.port,
                path: initial.path ?? head.uri, requestHeaders: initial.regularHeaders, client: connection.knownClient,
                eventLoop: channel.eventLoop, transport: .init(downstreamRequest: .http2, downstreamStreamID: Int(initial.streamID)))
        }
        if let recorder {
            connection.onClient(recorder.setClient)
            recorder.fail(HTTP2TransportError.invalidAuthority.description())
            recorder.recordGeneratedResponse(status: status, headers: headers, body: nil)
        }
        for part in [HTTPServerResponsePart.head(.init(version: .http2, status: status, headers: headers)), .end(nil)] {
            write(part).assumeIsolated().whenComplete { result in
                let ok: Bool = if case .success = result { true } else { false }
                recorder?.recordDownstreamWrite(part, bodyStream: nil, succeeded: ok)
            }
        }
        flush()
        responseFinished()
    }
    func write(_ part: HTTPServerResponsePart) -> EventLoopFuture<Void> {
        let result = channel.write(part)
        lastWrite = result
        return result
    }
    func flush() { channel.flush() }
    func setRequestReading(_ enabled: Bool) {
        guard reading != enabled else { return }
        reading = enabled
        channel.setAutoRead(enabled)
        if enabled { channel.read() }
    }
    func responseFinished() {
        guard !finished else { return }
        (finished, exchange) = (true, nil)
        if let lastWrite { lastWrite.whenComplete { [channel] _ in channel.close(promise: nil) } } else { channel.close(promise: nil) }
    }
    func abort(_ error: Error) {
        guard !finished else { return }
        finished = true
        let active = exchange
        exchange = nil
        active?.cancel(reason: UpstreamConnector.describe(error))
        channel.close(promise: nil)
    }
    func closeConnection(_ mode: RulesEngine.CloseMode) {
        guard !finished else { return }
        (finished, exchange) = (true, nil)
        guard let codec = try? channel.pipeline.syncOperations.context(handlerType: HTTP2FramePayloadToHTTP1ServerCodec.self) else { return channel.close(promise: nil) }
        codec.writeAndFlush(NIOAny(HTTP2Frame.FramePayload.rstStream(mode == .reset ? .internalError : .noError))).whenComplete { [channel] _ in channel.close(promise: nil) }
    }
    func channelWritabilityChanged(context: ChannelHandlerContext) {
        exchange?.downstreamWritabilityChanged(channel.isWritable)
        context.fireChannelWritabilityChanged()
    }
    func errorCaught(context: ChannelHandlerContext, error: Error) { abort(error) }
    func channelInactive(context: ChannelHandlerContext) {
        let owner = NIOLoopBound(self, eventLoop: context.eventLoop)
        context.eventLoop.execute { owner.value.abort(HTTPTransportError.closed) }
        context.fireChannelInactive()
    }
}

final class HTTP2Session {
    let channel: Channel, route: UpstreamRoute
    private let limits: HTTPTransportLimits, multiplexer: HTTP2StreamMultiplexer
    var stateChanged: (() -> Void)?
    private var peerMaximum = Int.max, reservations = 0, streamCreations = 0, leases: [ObjectIdentifier: Lease] = [:]
    private var used = false, closed = false
    private(set) var isDraining = false
    private(set) var goAwayLastStreamID: HTTP2StreamID?
    private var idleTimer: Scheduled<Void>?, drainTimer: Scheduled<Void>?
    var availableStreams: Int {
        channel.eventLoop.preconditionInEventLoop()
        return closed || isDraining ? 0 : max(0, min(limits.upstreamStreams, peerMaximum) - reservations)
    }
    init(channel: Channel, route: UpstreamRoute, limits: HTTPTransportLimits, multiplexer: HTTP2StreamMultiplexer) {
        (self.channel, self.route, self.limits, self.multiplexer) = (channel, route, limits, multiplexer)
    }
    func openStream(responseSink: UpstreamResponseSink) -> EventLoopFuture<UpstreamLease> {
        channel.eventLoop.preconditionInEventLoop()
        guard !closed, channel.isActive else { return channel.eventLoop.makeFailedFuture(HTTPTransportError.closed) }
        guard !isDraining else { return channel.eventLoop.makeFailedFuture(HTTP2TransportError.draining) }
        guard availableStreams > 0 else { return channel.eventLoop.makeFailedFuture(HTTPTransportError.capacityExceeded) }
        (reservations, streamCreations) = (reservations + 1, streamCreations + 1)
        if streamCreations == limits.upstreamStreamCreationsPerSession { beginDraining() }
        idleTimer?.cancel()
        idleTimer = nil
        let reservation = Reservation(), held = NIOLoopBound(reservation, eventLoop: channel.eventLoop)
        let promise = channel.eventLoop.makePromise(of: UpstreamLease.self)
        let owner = NIOLoopBound(self, eventLoop: channel.eventLoop), sink = NIOLoopBound(responseSink, eventLoop: channel.eventLoop)
        let reused = used
        used = true
        multiplexer.createStreamChannel { child in
            child.eventLoop.makeCompletedFuture {
                let session = owner.value
                guard !session.closed else { throw HTTPTransportError.closed }
                let metadata = HTTP2StreamMetadataHandler(role: .response, limits: session.limits)
                let lease = Lease(session: session, channel: child, sink: sink.value, wasReused: reused, metadata: metadata, reservation: held.value)
                try child.pipeline.syncOperations.addHandlers([
                    metadata, HTTP2FramePayloadToHTTP1ClientCodec(httpProtocol: session.route.scheme == "https" ? .https : .http), lease,
                ])
                held.value.lease = lease
                session.leases[ObjectIdentifier(child)] = lease
            }
        }.assumeIsolated().whenComplete { [self] result in
            reservation.creating = false
            switch result {
            case .failure(let error):
                if let lease = reservation.lease { release(lease, error: error) }
                releaseReservation(reservation)
                promise.fail(error)
            case .success(let child):
                guard let lease = leases[ObjectIdentifier(child)], !closed, goAwayLastStreamID == nil else {
                    if let lease = leases[ObjectIdentifier(child)] { release(lease, error: HTTP2TransportError.draining) }
                    releaseReservation(reservation)
                    child.close(promise: nil)
                    return promise.fail(closed ? HTTPTransportError.closed : HTTP2TransportError.draining)
                }
                promise.assumeIsolated().succeed(lease)
            }
        }
        return promise.futureResult
    }
    func receivedPeerSettings(_ settings: HTTP2Settings) {
        channel.eventLoop.preconditionInEventLoop()
        for s in settings where s.parameter == .maxConcurrentStreams { peerMaximum = s.value }
        stateChanged?()
    }
    func receivedGoAway(lastStreamID: HTTP2StreamID, errorCode: HTTP2ErrorCode) {
        channel.eventLoop.preconditionInEventLoop()
        guard !closed else { return }
        let last = min(goAwayLastStreamID ?? lastStreamID, lastStreamID)
        goAwayLastStreamID = last
        beginDraining()
        for lease in Array(leases.values) {
            if let id = lease.streamID { if id > last { release(lease, error: NIOHTTP2Errors.streamClosed(streamID: id, errorCode: errorCode)) } }
            else { release(lease, error: HTTP2TransportError.draining) }
        }
        if !closed { afterRelease() }
    }
    private func beginDraining() {
        guard !isDraining else { return }
        isDraining = true
        idleTimer?.cancel()
        idleTimer = nil
        drainTimer = channel.eventLoop.assumeIsolated().scheduleTask(in: limits.drainTimeout) { [weak self] in self?.close(error: HTTP2TransportError.draining) }
        stateChanged?()
    }
    func close(error: Error?) {
        channel.eventLoop.preconditionInEventLoop()
        guard !closed else { return }
        closed = true
        idleTimer?.cancel()
        drainTimer?.cancel()
        (idleTimer, drainTimer) = (nil, nil)
        Array(leases.values).forEach { release($0, error: error ?? HTTPTransportError.closed) }
        channel.close(promise: nil)
        stateChanged?()
    }
    private func release(_ lease: Lease, error: Error?) {
        guard leases.removeValue(forKey: ObjectIdentifier(lease.channel)) != nil else { return }
        lease.finish(error: error)
        lease.channel.close(promise: nil)
        releaseReservation(lease.reservation)
    }
    private final class Reservation {
        var creating = true, released = false
        weak var lease: Lease?
    }
    private func releaseReservation(_ reservation: Reservation) {
        guard !reservation.creating, !reservation.released else { return }
        reservation.released = true
        reservations -= 1
        afterRelease()
    }
    private func afterRelease() {
        stateChanged?()
        guard !closed, reservations == 0 else { return }
        if isDraining { return close(error: nil) }
        idleTimer?.cancel()
        idleTimer = channel.eventLoop.assumeIsolated().scheduleTask(in: limits.idleTimeout) { [weak self] in self?.close(error: nil) }
    }
    private final class Lease: ChannelInboundHandler, UpstreamLease {
        typealias InboundIn = HTTPClientResponsePart
        let channel: Channel, version: HTTPWireVersion = .http2, wasReused: Bool, metadata: HTTP2StreamMetadataHandler, reservation: Reservation
        private weak var session: HTTP2Session?
        private var sink: UpstreamResponseSink?, responseEnded = false, ended = false, reading = true
        init(session: HTTP2Session, channel: Channel, sink: UpstreamResponseSink, wasReused: Bool, metadata: HTTP2StreamMetadataHandler, reservation: Reservation) {
            (self.session, self.channel, self.sink, self.wasReused, self.metadata, self.reservation) = (session, channel, sink, wasReused, metadata, reservation)
        }
        var responseHeaders: HTTP2StreamHeaders? { metadata.currentHeaders }
        var streamID: HTTP2StreamID? { try? channel.syncOptions?.getOption(HTTP2StreamChannelOptions.streamID) }
        var isWritable: Bool { !ended && channel.isWritable }
        func write(_ part: HTTPClientRequestPart) -> EventLoopFuture<Void> { ended ? channel.eventLoop.makeFailedFuture(HTTPTransportError.closed) : channel.write(part) }
        func flush() { if !ended { channel.flush() } }
        func setResponseReading(_ enabled: Bool) {
            guard !ended, reading != enabled else { return }
            reading = enabled
            channel.setAutoRead(enabled)
            if enabled { channel.read() }
        }
        func release(reusable: Bool) { session?.release(self, error: nil) }
        func cancel(error: Error?) { session?.release(self, error: error ?? HTTPTransportError.cancelled) }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            guard !ended else { return }
            var part = unwrapInboundIn(data)
            if case .head(var head) = part {
                head.version = .http2
                if let original = metadata.currentHeaders { head.headers = original.regularHeaders }
                part = .head(head)
            }
            if case .end = part { responseEnded = true }
            sink?.responseReadStarted()
            sink?.receiveResponse(part)
        }
        func channelReadComplete(context: ChannelHandlerContext) {
            sink?.responseReadComplete()
            context.fireChannelReadComplete()
        }
        func channelWritabilityChanged(context: ChannelHandlerContext) {
            sink?.upstreamWritabilityChanged(isWritable)
            context.fireChannelWritabilityChanged()
        }
        func errorCaught(context: ChannelHandlerContext, error: Error) { session?.release(self, error: error) }
        func channelInactive(context: ChannelHandlerContext) {
            session?.release(self, error: responseEnded ? nil : HTTPTransportError.closed)
            context.fireChannelInactive()
        }
        fileprivate func finish(error: Error?) {
            guard !ended else { return }
            ended = true
            let sink = sink
            (self.sink, session) = (nil, nil)
            if let error, !responseEnded { sink?.upstreamClosed(error: error) }
        }
    }
}

func isCleanUpstreamStreamClose(_ error: Error) -> Bool { (error as? NIOHTTP2Errors.StreamClosed)?.errorCode == .noError }
