import FlowStore
import Foundation
import NIOCore
import NIOHTTP1
import RulesEngine

struct FlowCompletionInput { var state: CompletionFacts.SessionState, durationMilliseconds: Int, responseWireBytes: Int? }
struct FlowCompletionOutput { var annotations: [FlowAnnotation], provenance: FlowProvenance? }
struct RecordedBodyStream { var capture: BodyCapture?, final: (ref: BodyRef?, truncated: Bool)? = nil }

struct MessageBoundaryState {
    var head: HTTPMessageHead, version: HTTPWireVersion?, streamID: Int?, trailers: [HeaderField] = []
    var stream: UUID? = nil, accepted: UInt64 = 0, transfer: HTTPTransferState, finished = false, complete = false
    func snapshot(_ boundary: HTTPMessageBoundary, streams: [UUID: RecordedBodyStream]) -> HTTPMessageSnapshot {
        let final = stream.flatMap { streams[$0]?.final }, closed = stream == nil || final != nil
        var slice: HTTPBodySlice?, state = HTTPBodyState.pending
        if closed, let ref = final?.ref {
            let count = min(Int(clamping: accepted), ref.size)
            if count > 0 { slice = HTTPBodySlice(ref: ref, offset: 0, count: count) }
        }
        if finished {
            if complete && accepted == 0 { state = .complete }
            else if closed {
                let count = slice?.count ?? 0
                state = !complete ? .incomplete : (UInt64(count) == accepted ? .complete : (count > 0 ? .truncated : .unavailable))
            }
        }
        return HTTPMessageSnapshot(boundary: boundary, head: head, trailers: trailers, wireVersion: version, streamID: streamID,
                                   body: slice, bodyState: state, observedBytes: accepted, transferState: transfer)
    }
}

final class FlowRecorder {
    static let publishInterval: TimeAmount = .milliseconds(250)
    let id: Int, requestStream: UUID, responseStream: UUID, clientRequestBoundary: HTTPMessageBoundary, clientResponseBoundary: HTTPMessageBoundary
    private let store: FlowStore, eventLoop: EventLoop, transport: HTTPTransportMetadata, startedAt = Date.now
    private var streams: [UUID: RecordedBodyStream] = [:], boundaries: [HTTPMessageBoundary: MessageBoundaryState] = [:]
    private var dirty: Set<HTTPMessageBoundary> = [], pendingLegacy: [(inout Flow) -> Void] = []
    private var provenance = FlowProvenance.passive, upstreamOrigin: (scheme: String, host: String, port: Int)
    private var bytesSent = 0, bytesReceived = 0, originDiscarded = false, generatedBodyStream: UUID?, publishTask: Scheduled<Void>?
    var completionHook: ((FlowCompletionInput) -> FlowCompletionOutput)?
    private(set) var isFinished = false
    init(store: FlowStore, scheme: String, method: String, host: String, port: Int, path: String,
         requestHeaders: HTTPHeaders, client: ClientApp?, eventLoop: EventLoop,
         transport: HTTPTransportMetadata = .init(), virtualClient: Bool = false, holdPublication: Bool = false) {
        let started = startedAt, clientReq: HTTPMessageBoundary = virtualClient ? .composeSubmitted : .downstreamRequest
        let headers = requestHeaders.fields, host = Self.flowHost(host), reqStream = UUID()
        let original = MessageBoundaryState(
            head: .request(.init(scheme: scheme, host: host, port: port, method: method, pathAndQuery: path), headers: headers),
            version: transport.downstreamRequest, streamID: transport.downstreamStreamID, stream: reqStream, transfer: .observed)
        let snapshot = original.snapshot(clientReq, streams: [:])
        (self.clientRequestBoundary, self.clientResponseBoundary) = (clientReq, virtualClient ? .composeDelivered : .downstreamResponse)
        (self.store, self.eventLoop, self.transport, self.upstreamOrigin) = (store, eventLoop, transport, (scheme, host, port))
        (self.requestStream, self.responseStream) = (reqStream, UUID())
        self.id = store.begin(deferringPublication: holdPublication) { id in
            var flow = Flow(id: id, scheme: scheme, method: method, host: host, port: port, path: path, requestHeaders: headers)
            (flow.startedAt, flow.client, flow.transport, flow.provenance) = (started, client, transport, .passive)
            flow.messages[clientReq] = snapshot
            return flow
        }
        boundaries[clientReq] = original
        streams[requestStream] = RecordedBodyStream(capture: store.makeBodyCapture())
        streams[responseStream] = RecordedBodyStream(capture: store.makeBodyCapture())
    }
    func apply(_ annotations: [FlowAnnotation]) { if !annotations.isEmpty { store.update(id) { Self.apply(annotations, to: &$0) } } }
    fileprivate static func apply(_ annotations: [FlowAnnotation], to flow: inout Flow) {
        for annotation in annotations {
            switch annotation {
            case .mark(let mark): flow.ruleMark = mark
            case .resetMark(let bg, let fg): flow.ruleMark = FlowMark.reset(flow.ruleMark, background: bg, foreground: fg)
            case .comment(let action): flow.comment = action.applying(to: flow.comment)
            case .hide: flow.isHidden = true
            }
        }
    }
    func applyRecordedRequestActions(_ actions: [RecordedRequestAction], allowance: RegexAllowance, cache: PatternCache, limits: RulesLimits) {
        guard !actions.isEmpty else { return }
        store.update(id) { flow in
            let target = HTTPMessageTarget(scheme: flow.scheme, host: flow.host, port: flow.port, method: flow.method, pathAndQuery: flow.path)
            guard case .request(let edited, let headers) = RecordedRequestEditing.apply(
                actions, to: .request(target, headers: flow.requestHeaders), allowance: allowance, cache: cache, limits: limits) else { return }
            (flow.scheme, flow.host, flow.port, flow.method, flow.path, flow.requestHeaders) = (edited.scheme, edited.host, edited.port, edited.method, edited.pathAndQuery, headers)
        }
    }
    func releasePublication() { store.publish(id) }
    func setClient(_ client: ClientApp) { commit { $0.client = client } }
    func setPausedAtBreakpoint(_ paused: Bool) { commit { $0.isPausedAtBreakpoint = paused } }
    var comment: String? { store.flow(id)?.comment }
    func setUpstreamOrigin(scheme: String, host: String, port: Int) { upstreamOrigin = (scheme, Self.flowHost(host), port) }
    func captureBody(stream: UUID, bytes: ByteBuffer) { streams[stream]?.capture?.append(bytes.readableBytesView) }
    func finishMessage(boundary: HTTPMessageBoundary, trailers: [HeaderField], complete: Bool) { if endBoundary(boundary, trailers: trailers, complete: complete) { commit() } }
    func complete(trailers: HTTPHeaders? = nil, note: String? = nil) { finish(.completed, trailers: trailers, note: note) }
    func fail(_ reason: String) {
        finishRequest(complete: false)
        finish(.failed(reason), trailers: nil, note: nil)
    }
    func setConnectionInfo(_ info: FlowConnectionInfo) {
        guard !info.isEmpty else { return }
        commit { f in
            if let v = info.clientIP { f.clientIP = v }
            if let v = info.remoteIP { f.remoteIP = v }
            if let v = info.downstreamTLSVersion { f.transport.downstreamTLSVersion = v }
            if let v = info.upstreamTLSVersion { f.transport.upstreamTLSVersion = v }
            if let v = info.upstreamCertificate { f.upstreamCertificate = v }
        }
    }
    func makeBodyStream() -> UUID {
        let id = UUID()
        streams[id] = RecordedBodyStream(capture: store.makeBodyCapture())
        return id
    }
    func observeBody(boundary: HTTPMessageBoundary, stream: UUID, byteCount: Int) {
        guard byteCount > 0, var state = boundaries[boundary], !state.finished else { return }
        if state.stream != stream { (state.stream, state.accepted) = (stream, 0) }
        state.accepted += UInt64(byteCount)
        boundaries[boundary] = state
        dirty.insert(boundary)
        if publishTask == nil {
            publishTask = eventLoop.assumeIsolated().scheduleTask(in: Self.publishInterval) {
                self.publishTask = nil
                let sent = self.bytesSent, received = self.bytesReceived
                self.commit { ($0.bytesSent, $0.bytesReceived) = (sent, received) }
            }
        }
    }
    private func mergedProvenance(_ value: FlowProvenance) -> FlowProvenance {
        var merged = value
        if merged.generatedResponse == nil { merged.generatedResponse = provenance.generatedResponse }
        merged.tools = provenance.tools.merging(merged.tools)
        provenance = merged
        return merged
    }
    func setProvenance(_ value: FlowProvenance) {
        let merged = mergedProvenance(value)
        commit { $0.provenance = merged }
    }
    func mergeTools(_ change: (inout TrafficToolsProvenance) -> Void) {
        change(&provenance.tools)
        let value = provenance
        commit { $0.provenance = value }
    }
    @discardableResult
    func recordGeneratedResponse(status: HTTPResponseStatus, headers: HTTPHeaders, body: ByteBuffer?, assetID: UUID? = nil) -> UUID {
        let stream = beginGeneratedResponse(status: status, headers: headers, assetID: assetID, representationLength: UInt64(body?.readableBytes ?? 0))
        if let body { recordGeneratedBody(body, stream: stream) }
        finishGeneratedResponse(stream: stream, complete: true)
        return stream
    }
    func beginGeneratedResponse(status: HTTPResponseStatus, headers: HTTPHeaders, assetID: UUID?, representationLength: UInt64, projectsBody: Bool = false) -> UUID {
        let stream = makeBodyStream()
        if assetID != nil || projectsBody { generatedBodyStream = stream }
        startBoundary(.response(status: Int(status.code), reason: status.reasonPhrase, headers: headers.fields), boundary: .generatedResponse, version: nil, streamID: nil, transfer: .observed)
        boundaries[.generatedResponse]?.stream = stream
        provenance.generatedResponse = GeneratedResponseSource(assetID: assetID, size: representationLength)
        let value = provenance
        commit { $0.provenance = value }
        return stream
    }
    func recordGeneratedBody(_ bytes: ByteBuffer, stream: UUID) {
        captureBody(stream: stream, bytes: bytes)
        observeBody(boundary: .generatedResponse, stream: stream, byteCount: bytes.readableBytes)
        if generatedBodyStream == stream { bytesReceived += bytes.readableBytes }
    }
    func finishGeneratedResponse(stream: UUID, complete: Bool) {
        closeStream(stream)
        _ = endBoundary(.generatedResponse, trailers: [], complete: complete)
        commit()
    }
    func recordUpstreamWrite(_ part: HTTPClientRequestPart, version: HTTPWireVersion?, streamID: Int?, succeeded: Bool, bodyStream: UUID? = nil) {
        switch part {
        case .head(let head):
            let target = HTTPMessageTarget(scheme: upstreamOrigin.scheme, host: upstreamOrigin.host, port: upstreamOrigin.port, method: head.method.rawValue, pathAndQuery: head.uri)
            startBoundary(.request(target, headers: head.headers.fields), boundary: .upstreamRequest, version: version, streamID: streamID, transfer: succeeded ? nil : .partiallySent)
            commit()
        case .body(let body):
            if succeeded { observeBody(boundary: .upstreamRequest, stream: bodyStream ?? requestStream, byteCount: body.readableBytes) }
            else { finishMessage(boundary: .upstreamRequest, trailers: [], complete: false) }
        case .end(let trailers): finishMessage(boundary: .upstreamRequest, trailers: trailers?.fields ?? [], complete: succeeded)
        }
    }
    func recordDownstreamWrite(_ part: HTTPServerResponsePart, bodyStream: UUID?, succeeded: Bool) {
        switch part {
        case .head(let head):
            startBoundary(.response(status: Int(head.status.code), reason: head.status.reasonPhrase, headers: head.headers.fields),
                          boundary: clientResponseBoundary, version: clientResponseBoundary == .composeDelivered ? nil : HTTPWireVersion(head.version),
                          streamID: transport.downstreamStreamID, transfer: succeeded ? nil : .partiallySent)
            commit()
            if succeeded, head.status == .switchingProtocols { finishMessage(boundary: clientResponseBoundary, trailers: [], complete: true) }
        case .body(let body):
            if succeeded, let bodyStream { observeBody(boundary: clientResponseBoundary, stream: bodyStream, byteCount: body.readableBytes) }
            else if !succeeded { finishMessage(boundary: clientResponseBoundary, trailers: [], complete: false) }
        case .end(let trailers): finishMessage(boundary: clientResponseBoundary, trailers: trailers?.fields ?? [], complete: succeeded)
        }
    }
    func finishExactStream(_ stream: UUID) {
        closeStream(stream)
        commit()
    }
    func finishOriginalResponse(trailers: [HeaderField]) {
        closeStream(responseStream)
        _ = endBoundary(.upstreamResponse, trailers: trailers, complete: true)
        commit()
    }
    func discardOriginResponse() {
        guard !isFinished, !originDiscarded else { return }
        (originDiscarded, bytesReceived) = (true, 0)
        closeStream(responseStream)
        _ = endBoundary(.upstreamResponse, trailers: [], complete: false)
        commit { ($0.statusCode, $0.statusReason, $0.responseHeaders, $0.responseBody, $0.responseBodyTruncated, $0.bytesReceived) = (nil, nil, [], nil, false, 0) }
    }
    func recordRequestBody(_ buffer: ByteBuffer) {
        guard streams[requestStream]?.capture != nil else { return }
        bytesSent += buffer.readableBytes
        captureBody(stream: requestStream, bytes: buffer)
        observeBody(boundary: clientRequestBoundary, stream: requestStream, byteCount: buffer.readableBytes)
    }
    func finishRequest(trailers: HTTPHeaders? = nil, complete: Bool = true) {
        guard streams[requestStream]?.capture != nil else { return }
        let (body, truncated) = closeStream(requestStream), fields = trailers?.fields ?? [], sent = bytesSent
        _ = endBoundary(clientRequestBoundary, trailers: fields, complete: complete)
        commit { ($0.requestTrailers, $0.requestBody, $0.requestBodyTruncated, $0.bytesSent) = (fields, body, truncated, sent) }
    }
    func recordResponseHead(_ head: HTTPResponseHead, upstreamVersion: HTTPWireVersion? = nil, streamID: Int? = nil) {
        guard !isFinished else { return }
        let headers = head.headers.fields, version = upstreamVersion ?? HTTPWireVersion(head.version)
        startBoundary(.response(status: Int(head.status.code), reason: head.status.reasonPhrase, headers: headers), boundary: .upstreamResponse, version: version, streamID: streamID, transfer: .observed)
        boundaries[.upstreamResponse]?.stream = responseStream
        commit { ($0.transport.upstreamResponse, $0.statusCode, $0.statusReason, $0.responseHeaders) = (version, Int(head.status.code), head.status.reasonPhrase, headers) }
    }
    func recordResponseBody(_ buffer: ByteBuffer) {
        guard !isFinished, streams[responseStream]?.capture != nil else { return }
        bytesReceived += buffer.readableBytes
        captureBody(stream: responseStream, bytes: buffer)
        observeBody(boundary: .upstreamResponse, stream: responseStream, byteCount: buffer.readableBytes)
    }
    private func startBoundary(_ head: HTTPMessageHead, boundary: HTTPMessageBoundary, version: HTTPWireVersion?, streamID: Int?, transfer: HTTPTransferState?) {
        let state = transfer ?? (boundary.isReceived ? .observed : .acceptedByWriter)
        boundaries[boundary] = MessageBoundaryState(head: head, version: version, streamID: streamID, transfer: state)
        dirty.insert(boundary)
        guard state != .partiallySent, state != .failed else { return }
        if boundary == .upstreamRequest { pendingLegacy.append { ($0.transport.upstreamRequest, $0.transport.upstreamStreamID) = (version, streamID) } }
        else if boundary == .downstreamResponse { pendingLegacy.append { $0.transport.downstreamResponse = version } }
    }
    @discardableResult
    private func endBoundary(_ boundary: HTTPMessageBoundary, trailers: [HeaderField], complete: Bool) -> Bool {
        guard var state = boundaries[boundary], !state.finished else { return false }
        (state.trailers, state.finished, state.complete) = (trailers, true, complete)
        state.transfer = complete ? .finished : (boundary.isReceived ? .failed : .partiallySent)
        boundaries[boundary] = state
        dirty.insert(boundary)
        return true
    }
    @discardableResult
    private func closeStream(_ id: UUID) -> (body: BodyRef?, truncated: Bool) {
        guard var stream = streams[id] else { return (nil, false) }
        if let final = stream.final { return (final.ref, final.truncated) }
        let (body, truncated) = stream.capture?.finish() ?? (nil, false)
        (stream.capture, stream.final) = (nil, (body, truncated))
        streams[id] = stream
        for (boundary, state) in boundaries where state.stream == id { dirty.insert(boundary) }
        return (body, truncated)
    }
    private func commit(_ legacy: ((inout Flow) -> Void)? = nil) {
        let changed = dirty.map { ($0, boundaries[$0]?.snapshot($0, streams: streams)) }, extra = pendingLegacy
        dirty.removeAll()
        pendingLegacy.removeAll()
        guard legacy != nil || !changed.isEmpty || !extra.isEmpty else { return }
        store.update(id) { flow in
            extra.forEach { $0(&flow) }
            legacy?(&flow)
            for case (let boundary, let snapshot?) in changed { flow.messages[boundary] = snapshot }
        }
    }
    private func finish(_ state: FlowState, trailers: HTTPHeaders?, note: String?) {
        guard !isFinished else { return }
        isFinished = true
        publishTask?.cancel()
        publishTask = nil
        let failed: Bool = if case .failed = state { true } else { false }
        let answeredLocally = boundaries[.upstreamResponse] == nil || originDiscarded
        let responseBody = originDiscarded ? generatedBodyStream : (answeredLocally ? (generatedBodyStream ?? responseStream) : responseStream)
        let (body, truncated) = responseBody.map { closeStream($0) } ?? (nil, false)
        let generated = answeredLocally && generatedBodyStream != nil ? boundaries[.generatedResponse]?.head : nil
        let fields = trailers?.fields ?? []
        _ = endBoundary(.upstreamResponse, trailers: fields, complete: !failed)
        if failed {
            streams.keys.forEach { _ = closeStream($0) }
            boundaries.keys.forEach { _ = endBoundary($0, trailers: [], complete: false) }
        }
        let received = bytesReceived, now = Date.now
        var completion = FlowCompletionOutput(annotations: [], provenance: nil)
        if let hook = completionHook {
            completionHook = nil
            completion = hook(.init(state: failed ? .failed : .completed, durationMilliseconds: Int((now.timeIntervalSince(startedAt) * 1000).rounded()),
                                    responseWireBytes: answeredLocally ? nil : received))
        }
        if let incoming = completion.provenance { completion.provenance = mergedProvenance(incoming) }
        commit { f in
            if case .response(let status, let reason, let headers) = generated { (f.statusCode, f.statusReason, f.responseHeaders) = (status, reason, headers) }
            (f.responseTrailers, f.responseBody, f.responseBodyTruncated, f.bytesReceived, f.state, f.completedAt, f.isPausedAtBreakpoint) = (fields, body, truncated, received, state, now, false)
            if let note { f.note = note }
            Self.apply(completion.annotations, to: &f)
            if let value = completion.provenance { f.provenance = value }
        }
    }
    static func flowHost(_ host: String) -> String {
        let l = host.lowercased()
        return l.contains(":") && !l.hasPrefix("[") ? "[\(l)]" : l
    }
}

final class TunnelRecorder {
    private let id: Int, store: FlowStore, eventLoop: EventLoop
    private var bytesSent = 0, bytesReceived = 0, publishTask: Scheduled<Void>?, isFinished = false
    init(store: FlowStore, host: String, port: Int, client: ClientApp?, eventLoop: EventLoop, holdPublication: Bool = false) {
        (self.store, self.eventLoop) = (store, eventLoop)
        self.id = Self.begin(store: store, host: host, port: port, client: client, state: .tunnel, deferringPublication: holdPublication)
    }
    @discardableResult
    static func recordFailure(store: FlowStore, host: String, port: Int, client: ClientApp?, reason: String, note: String?,
                              provenance: FlowProvenance = .unknown, annotations: [FlowAnnotation] = []) -> Int {
        begin(store: store, host: host, port: port, client: client, state: .failed(reason)) {
            ($0.completedAt, $0.note, $0.provenance) = ($0.startedAt, note, provenance)
            FlowRecorder.apply(annotations, to: &$0)
        }
    }
    private static func begin(store: FlowStore, host: String, port: Int, client: ClientApp?, state: FlowState,
                              deferringPublication: Bool = false, customize: (inout Flow) -> Void = { _ in }) -> Int {
        let host = FlowRecorder.flowHost(host)
        return store.begin(deferringPublication: deferringPublication) { id in
            var flow = Flow(id: id, scheme: "https", method: "CONNECT", host: host, port: port, path: "")
            (flow.state, flow.client) = (state, client)
            customize(&flow)
            return flow
        }
    }
    func setClient(_ client: ClientApp) { store.update(id) { $0.client = client } }
    func apply(annotations: [FlowAnnotation], provenance: FlowProvenance) {
        store.update(id) {
            $0.provenance = provenance
            FlowRecorder.apply(annotations, to: &$0)
        }
    }
    func addSent(_ count: Int) {
        bytesSent += count
        schedulePublish()
    }
    func addReceived(_ count: Int) {
        bytesReceived += count
        schedulePublish()
    }
    func close() { finish(failure: nil) }
    func fail(_ reason: String) { finish(failure: reason) }
    private func schedulePublish() {
        guard !isFinished, publishTask == nil else { return }
        publishTask = eventLoop.assumeIsolated().scheduleTask(in: FlowRecorder.publishInterval) {
            self.publishTask = nil
            self.publish()
        }
    }
    private func publish(completing: Bool = false, failure: String? = nil) {
        let sent = bytesSent, received = bytesReceived
        store.update(id) {
            ($0.bytesSent, $0.bytesReceived) = (sent, received)
            if completing { $0.completedAt = .now }
            if let failure { $0.state = .failed(failure) }
        }
    }
    private func finish(failure: String?) {
        guard !isFinished else { return }
        isFinished = true
        publishTask?.cancel()
        publishTask = nil
        publish(completing: true, failure: failure)
    }
}

extension HTTPWireVersion {
    init?(_ version: HTTPVersion) {
        switch (version.major, version.minor) {
        case (1, 0): self = .http1_0
        case (1, 1): self = .http1_1
        case (2, 0): self = .http2
        default: return nil
        }
    }
}
