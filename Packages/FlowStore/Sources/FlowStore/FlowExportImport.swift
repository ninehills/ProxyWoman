import Foundation

struct JSONBox: Encodable {
    private let body: (Encoder) throws -> Void
    init(_ value: some Encodable) { body = value.encode(to:) }
    private init(body: @escaping (Encoder) throws -> Void) { self.body = body }
    static func nullable(_ value: (some Encodable)?) -> JSONBox {
        JSONBox {
            var c = $0.singleValueContainer()
            if let value { try c.encode(value) } else { try c.encodeNil() }
        }
    }
    func encode(to encoder: Encoder) throws { try body(encoder) }
}
func jsonObj(_ pairs: (String, (any Encodable)?)...) -> [String: JSONBox] { Dictionary(uniqueKeysWithValues: pairs.compactMap { k, v in v.map { (k, JSONBox($0)) } }) }
let utcISOStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: TimeZone(secondsFromGMT: 0)!)
func makeISOJSONEncoder(outputFormatting: JSONEncoder.OutputFormatting = []) -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.outputFormatting = outputFormatting
    encoder.dateEncodingStrategy = .custom { date, encoder in
        var c = encoder.singleValueContainer()
        try c.encode(utcISOStyle.format(date))
    }
    return encoder
}

public enum HARExporter {
    public static func export(
        _ flows: [Flow], creatorName: String, creatorVersion: String,
        webSocketSummaryForFlow: (Flow) -> WebSocketHARSummary? = { _ in nil },
        includeHidden: Bool = false, decodeBody: (_ data: Data, _ contentEncoding: String?) -> Data? = { _, _ in nil }
    ) throws -> Data {
        let entries = flows.filter { (includeHidden || !$0.isHidden) && $0.method != "CONNECT" && $0.state != .tunnel }.map { entry(for: $0, webSocket: webSocketSummaryForFlow($0), decodeBody: decodeBody) }
        return try makeISOJSONEncoder(outputFormatting: [.prettyPrinted, .sortedKeys]).encode(jsonObj(("log", jsonObj(("version", "1.2"), ("creator", jsonObj(("name", creatorName), ("version", creatorVersion))), ("entries", entries)))))
    }
    private static func entry(for flow: Flow, webSocket: WebSocketHARSummary?, decodeBody: (Data, String?) -> Data?) -> [String: JSONBox] {
        let time = (flow.duration ?? 0) * 1000, hasSnaps = !flow.messages.isEmpty
        var unreadable: Set<HTTPMessageBoundary> = []
        let reqSnap = hasSnaps ? flow.clientVisibleMessage(.request) : nil, respSnap = hasSnaps ? flow.clientVisibleMessage(.response) : nil
        let activeReq = reqSnap?.target != nil ? reqSnap : nil, target = activeReq?.target, reqHeaders = activeReq?.headers ?? flow.requestHeaders
        let reqBody = loadBody(activeReq?.body, fallback: activeReq == nil ? flow.requestBody : nil)
        if let activeReq, reqBody.failed { unreadable.insert(activeReq.boundary) }
        let postData: [String: JSONBox]? = reqBody.data.isEmpty && !reqBody.failed ? nil : jsonObj(
            ("mimeType", reqHeaders.value(for: "content-type") ?? ""), ("text", String(data: reqBody.data, encoding: .utf8) ?? reqBody.data.base64EncodedString()), ("comment", reqBody.failed ? "body unreadable" : nil))
        let reqJSON = jsonObj(
            ("method", target?.method ?? flow.method), ("url", target?.url ?? flow.url), ("httpVersion", (activeReq != nil ? activeReq?.wireVersion : flow.transport.downstreamRequest)?.rawValue ?? ""),
            ("cookies", MessageParsing.requestCookies(reqHeaders).map { HeaderField(name: $0.name, value: $0.value) }), ("headers", reqHeaders),
            ("queryString", MessageParsing.queryItems(path: target?.pathAndQuery ?? flow.path).map { HeaderField(name: $0.name, value: $0.value) }),
            ("postData", postData), ("headersSize", -1), ("bodySize", activeReq.map { Int(clamping: $0.observedBytes) } ?? reqBody.data.count))
        let respHeaders = hasSnaps ? (respSnap?.headers ?? []) : flow.responseHeaders
        let respLoaded = loadBody(hasSnaps ? respSnap?.body : nil, fallback: hasSnaps ? nil : flow.responseBody)
        if hasSnaps, respLoaded.failed, let respSnap { unreadable.insert(respSnap.boundary) }
        let decoded = respHeaders.value(for: "content-encoding").flatMap { decodeBody(respLoaded.data, $0) }, body = decoded ?? respLoaded.data, text = String(data: body, encoding: .utf8)
        let contentJSON = jsonObj(
            ("size", body.count), ("mimeType", respHeaders.value(for: "content-type") ?? ""),
            ("text", text ?? body.base64EncodedString()), ("compression", decoded.map { respLoaded.data.count - $0.count }),
            ("encoding", text == nil ? "base64" : nil), ("comment", respLoaded.failed ? "body unreadable" : nil))
        let respJSON = jsonObj(
            ("status", hasSnaps ? (respSnap?.status ?? 0) : (flow.statusCode ?? 0)), ("statusText", hasSnaps ? (respSnap?.reason ?? "") : (flow.statusReason ?? "")),
            ("httpVersion", (hasSnaps ? respSnap?.wireVersion : flow.transport.downstreamResponse)?.rawValue ?? ""),
            ("cookies", MessageParsing.responseCookies(respHeaders).map { HeaderField(name: $0.name, value: $0.value) }), ("headers", respHeaders),
            ("content", contentJSON), ("redirectURL", respHeaders.value(for: "location") ?? ""), ("headersSize", -1),
            ("bodySize", hasSnaps ? Int(clamping: respSnap?.observedBytes ?? 0) : respLoaded.data.count))
        let boundaries: [String: [String: JSONBox]]? = hasSnaps ? Dictionary(uniqueKeysWithValues: flow.messages.map { k, s in
            (k.rawValue, jsonObj(
                ("wireVersion", s.wireVersion), ("streamID", s.streamID), ("transferState", s.transferState),
                ("bodyState", s.bodyState), ("observedBytes", s.observedBytes), ("bodyBytes", s.body?.count),
                ("method", s.target?.method), ("url", s.target?.url), ("status", s.status),
                ("trailers", s.trailers.isEmpty ? nil : s.trailers), ("bodyReadFailed", unreadable.contains(k) ? true : nil)))
        }) : nil
        let ext = jsonObj(
            ("upstreamRequestVersion", flow.transport.upstreamRequest), ("upstreamResponseVersion", flow.transport.upstreamResponse),
            ("downstreamStreamID", flow.transport.downstreamStreamID), ("upstreamStreamID", flow.transport.upstreamStreamID),
            ("requestTrailers", flow.requestTrailers), ("responseTrailers", flow.responseTrailers),
            ("provenance", provenanceJSON(flow.provenance, execute: flow)), ("boundaries", boundaries), ("mark", flow.displayMark.map(markJSON)))
        return jsonObj(
            ("startedDateTime", utcISOStyle.format(flow.startedAt)), ("time", time), ("request", reqJSON), ("response", respJSON),
            ("cache", [String: JSONBox]()), ("timings", jsonObj(("send", 0.0), ("wait", time), ("receive", 0.0))),
            ("_proxywoman", ext), ("_proxywomanWebSocket", webSocket), ("comment", flow.comment))
    }
    private static func markJSON(_ mark: FlowMark) -> [String: JSONBox] {
        let (src, runID, ruleID, ruleName): (String, String?, String?, String?) = switch mark.source {
        case .manual: ("manual", nil, nil, nil)
        case .rule(let id, let name): ("rule", nil, id.uuidString, name)
        case .execute(let run, let id, let name): ("execute", run.uuidString, id.uuidString, name)
        }
        return jsonObj(("background", mark.background), ("foreground", mark.foreground), ("text", mark.text), ("source", src), ("runID", runID), ("ruleID", ruleID), ("ruleName", ruleName))
    }
    private static func provenanceJSON(_ value: FlowProvenance, execute flow: Flow) -> [String: JSONBox] {
        let exec = flow.execute.map { jsonObj(("runID", $0.runID.uuidString), ("ruleIDs", $0.matches.ruleIDs.map(\.uuidString)), ("modified", flow.executeOverlay != nil)) }
        guard value.isKnown else { return jsonObj(("known", false), ("execute", exec)) }
        let compose: (sendID: String, flowID: Int?, boundary: HTTPMessageBoundary?)? = if case .compose(let s, let f, let b) = value.source { (s.uuidString, f, b) } else { nil }
        let m = value.ruleMatches
        return jsonObj(
            ("known", true), ("execute", exec), ("rulesModified", value.rulesModified ? true : nil), ("source", compose != nil ? "compose" : "passive"), ("virtualClient", compose != nil ? true : nil),
            ("composeSendID", compose?.sendID), ("composeSourceFlowID", compose?.flowID), ("composeSourceBoundary", compose?.boundary),
            ("ruleRevision", m?.revision), ("ruleIDs", m?.ruleIDs.map(\.uuidString)), ("ruleMatchTotal", m?.total), ("ruleMatchOmitted", m?.omitted),
            ("ruleOutcomes", m?.outcomes.map { jsonObj(("ruleID", $0.ruleID.uuidString), ("code", $0.code.rawValue)) }),
            ("generatedResponse", value.generatedResponse.map { jsonObj(("assetID", $0.assetID?.uuidString), ("size", $0.size)) }), ("rulesDisabled", value.rulesDisabled ? true : nil),
            ("trafficTools", value.tools.isEmpty ? nil : jsonObj(
                ("blockedByEntry", value.tools.blockedByEntry?.uuidString), ("noCaching", value.tools.noCaching ? true : nil),
                ("networkCondition", value.tools.networkCondition), ("repeatRunID", value.tools.repeatRun?.runID.uuidString),
                ("repeatIndex", value.tools.repeatRun?.index), ("repeatTotal", value.tools.repeatRun?.total))))
    }
    private static func loadBody(_ slice: HTTPBodySlice?, fallback ref: BodyRef?) -> (data: Data, failed: Bool) {
        do { return (try slice.map { $0.count > 0 ? try $0.load() : Data() } ?? (try ref?.load() ?? Data()), false) }
        catch { return (Data(), true) }
    }
}

public struct WebSocketHARSummary: Sendable, Encodable {
    private let token: WebSocketSessionToken, summary: WebSocketSummary, limits: WebSocketLimits
    init(token: WebSocketSessionToken, summary: WebSocketSummary, limits: WebSocketLimits) {
        var stripped = summary
        stripped.handshake = WebSocketHandshake()
        (self.token, self.summary, self.limits) = (token, stripped, limits)
    }
    public func encode(to encoder: Encoder) throws {
        let c = summary.clientToServer, s = summary.serverToClient
        try jsonObj(
            ("schemaVersion", 1), ("messagesIncluded", false), ("token", token), ("lifecycle", summary.lifecycle),
            ("clientCapture", c.capture), ("serverCapture", s.capture), ("clientWireBytes", c.wireBytes), ("serverWireBytes", s.wireBytes),
            ("clientApplicationBytes", c.applicationBytes), ("serverApplicationBytes", s.applicationBytes), ("clientDroppedEvents", c.droppedEvents), ("serverDroppedEvents", s.droppedEvents),
            ("lowerBound", summary.lowerBound), ("openedAt", summary.openedAt), ("closedAt", summary.closedAt),
            ("clientCompletedClose", c.completedClose), ("serverCompletedClose", s.completedClose), ("clientCloseCode", c.closeCode), ("serverCloseCode", s.closeCode),
            ("pausedIntervals", summary.pausedIntervals), ("limits", limits), ("wireByteDomain", "observedDecryptedPostHTTPIncludingFrameAndMask"), ("applicationByteDomain", "decodedTextBinaryExcludingControl")
        ).encode(to: encoder)
    }
}

public enum HARImporter {
    public struct ImportError: Error, Equatable, LocalizedError {
        public var message: String
        public var errorDescription: String? { message }
    }
    public struct Entry: Equatable, Sendable {
        public var startedAt: Date
        public var duration: TimeInterval?
        public var method, scheme, host, path: String
        public var port: Int
        public var requestHeaders, responseHeaders: [HeaderField]
        public var requestBody, responseBody: Data?
        public var statusCode: Int?
        public var statusReason, comment: String?
    }

    public static func parse(_ data: Data) throws -> [Entry] {
        do { return try JSONDecoder().decode(File.self, from: data).log.entries.compactMap(entry) }
        catch { throw ImportError(message: "not a HAR file (\(error.localizedDescription))") }
    }
    @discardableResult
    public static func add(_ entries: [Entry], to store: FlowStore) -> Int {
        for e in entries {
            let req = e.requestBody.map(store.makeManagedBody), resp = e.responseBody.map(store.makeManagedBody)
            store.begin { id in
                var f = Flow(id: id, startedAt: e.startedAt, scheme: e.scheme, method: e.method, host: e.host, port: e.port, path: e.path, requestHeaders: e.requestHeaders)
                (f.requestBody, f.bytesSent, f.responseBody, f.bytesReceived) = (req, e.requestBody?.count ?? 0, resp, e.responseBody?.count ?? 0)
                (f.statusCode, f.statusReason, f.responseHeaders, f.comment) = (e.statusCode, e.statusReason, e.responseHeaders, e.comment)
                (f.completedAt, f.state) = (e.duration.map { e.startedAt.addingTimeInterval($0) } ?? e.startedAt, e.statusCode == nil ? .failed("no response in HAR") : .completed)
                return f
            }
        }
        return entries.count
    }

    private static func entry(_ raw: RawEntry) -> Entry? {
        guard let c = URLComponents(string: raw.request.url), let scheme = c.scheme?.lowercased(), scheme == "http" || scheme == "https", let host = c.host, !host.isEmpty else { return nil }
        let path = (c.percentEncodedPath.isEmpty ? "/" : c.percentEncodedPath) + (c.percentEncodedQuery.map { "?\($0)" } ?? ""), status = raw.response?.status ?? 0
        return Entry(
            startedAt: (try? utcISOStyle.parse(raw.startedDateTime)) ?? (try? Date.ISO8601FormatStyle().parse(raw.startedDateTime)) ?? Date(),
            duration: raw.time.flatMap { $0 >= 0 ? $0 / 1000 : nil }, method: raw.request.method.uppercased(), scheme: scheme, host: host, path: path, port: c.port ?? (scheme == "https" ? 443 : 80),
            requestHeaders: filtered(raw.request.headers), responseHeaders: filtered(raw.response?.headers ?? []), requestBody: decode(raw.request.postData), responseBody: decode(raw.response?.content),
            statusCode: status > 0 ? status : nil, statusReason: raw.response?.statusText.flatMap { $0.isEmpty ? nil : $0 }, comment: raw.comment.flatMap { $0.isEmpty ? nil : $0 })
    }
    private static func filtered(_ fields: [HeaderField]) -> [HeaderField] {
        fields.filter {
            let n = $0.name.lowercased()
            return !n.hasPrefix(":") && n != "content-encoding" && n != "transfer-encoding"
        }
    }
    private static func decode(_ c: Content?) -> Data? {
        guard let text = c?.text, !text.isEmpty else { return nil }
        return c?.encoding?.lowercased() == "base64" ? Data(base64Encoded: text) : Data(text.utf8)
    }
    private struct File: Decodable { var log: Log }
    private struct Log: Decodable { var entries: [RawEntry] }
    private struct RawEntry: Decodable { var startedDateTime: String, time: Double?, request: RawRequest, response: RawResponse?, comment: String? }
    private struct RawRequest: Decodable { var method, url: String, headers: [HeaderField], postData: Content? }
    private struct RawResponse: Decodable { var status: Int, statusText: String?, headers: [HeaderField], content: Content? }
    private struct Content: Decodable { var text, encoding: String? }
}

public struct CurlOptions: Sendable {
    public var proxy: String?
    public var preserveOriginalHeaders: Bool
    public init(proxy: String? = nil, preserveOriginalHeaders: Bool = false) { (self.proxy, self.preserveOriginalHeaders) = (proxy, preserveOriginalHeaders) }
}
public enum CurlExporter {
    public static func command(for flow: Flow, options: CurlOptions = CurlOptions()) -> String {
        render(method: flow.method, url: flow.url, host: flow.host, port: flow.port, headers: flow.requestHeaders, body: flow.requestBody.flatMap { ref in ref.size > 0 ? bodyLine { try ref.load() } : nil }, options: options)
    }
    public static func command(for flow: Flow, options: CurlOptions = CurlOptions(), boundary: HTTPMessageBoundary) -> String? {
        guard let snap = flow.messages[boundary], let target = snap.target else { return nil }
        let body: (String, Bool)? = snap.bodyState != .complete
            ? (" \\\n  # request body omitted: incomplete (\(snap.bodyState.rawValue), recorded \(snap.body?.count ?? 0) of \(snap.observedBytes) bytes)", false)
            : snap.body.flatMap { slice in slice.count > 0 ? bodyLine { try slice.load() } : nil }
        return render(method: target.method, url: target.url, host: target.host, port: target.port, headers: snap.headers, body: body, options: options)
    }
    private static func render(method: String, url: String, host: String, port: Int, headers: [HeaderField], body: (text: String, sendsData: Bool)?, options: CurlOptions) -> String {
        let prefix = switch method.uppercased() {
        case "GET": body?.sendsData == true ? "curl -X GET" : "curl"
        case "HEAD": "curl -I"
        default: "curl -X \(method)"
        }
        var cmd = "\(prefix) \(quoted(url))"
        let auth = [host.lowercased(), "\(host.lowercased()):\(port)"]
        for h in headers {
            let n = h.name.lowercased()
            if (n == "content-length" && !options.preserveOriginalHeaders) || (n == "host" && auth.contains(h.value.lowercased())) { continue }
            cmd += " \\\n  -H \(quoted("\(h.name): \(h.value)"))"
        }
        if let body, body.sendsData { cmd += body.text }
        if let proxy = options.proxy { cmd += " \\\n  --proxy \(quoted(proxy))" }
        if let body, !body.sendsData { cmd += body.text }
        return cmd
    }
    private static func bodyLine(_ load: () throws -> Data) -> (String, Bool)? {
        guard let data = try? load() else { return (" \\\n  # request body omitted: unreadable (the recording may have been cleared)", false) }
        guard !data.isEmpty else { return nil }
        return String(data: data, encoding: .utf8).map { (" \\\n  --data-binary \(quoted($0))", true) } ?? (" \\\n  # request body omitted: binary (\(data.count) bytes)", false)
    }
    private static func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
