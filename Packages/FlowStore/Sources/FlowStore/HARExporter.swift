import Foundation

struct JSONBox: Encodable {
    private let encodeBody: (Encoder) throws -> Void
    init(_ value: some Encodable) { encodeBody = value.encode(to:) }
    func encode(to encoder: Encoder) throws { try encodeBody(encoder) }
}

struct NullBox<T: Encodable>: Encodable {
    let value: T?
    init(_ value: T?) { self.value = value }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        if let value { try c.encode(value) } else { try c.encodeNil() }
    }
}

func jsonObj(_ pairs: (String, (any Encodable)?)...) -> [String: JSONBox] {
    var result: [String: JSONBox] = [:]
    for (key, value) in pairs where value != nil { result[key] = JSONBox(value!) }
    return result
}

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
        _ flows: [Flow], creatorName: String, creatorVersion: String, includeHidden: Bool = false,
        decodeBody: (_ data: Data, _ contentEncoding: String?) -> Data? = { _, _ in nil }
    ) throws -> Data {
        try export(flows, creatorName: creatorName, creatorVersion: creatorVersion, webSocketSummaryForFlow: { _ in nil }, includeHidden: includeHidden, decodeBody: decodeBody)
    }

    public static func export(
        _ flows: [Flow], creatorName: String, creatorVersion: String,
        webSocketSummaryForFlow: (Flow) -> WebSocketHARSummary?, includeHidden: Bool = false,
        decodeBody: (_ data: Data, _ contentEncoding: String?) -> Data? = { _, _ in nil }
    ) throws -> Data {
        let entries = flows
            .filter { (includeHidden || !$0.isHidden) && $0.method != "CONNECT" && $0.state != .tunnel }
            .map { entry(for: $0, webSocket: webSocketSummaryForFlow($0), decodeBody: decodeBody) }
        let har = jsonObj(("log", jsonObj(
            ("version", "1.2"), ("creator", jsonObj(("name", creatorName), ("version", creatorVersion))), ("entries", entries))))
        return try makeISOJSONEncoder(outputFormatting: [.prettyPrinted, .sortedKeys]).encode(har)
    }

    private static func entry(for flow: Flow, webSocket: WebSocketHARSummary?, decodeBody: (Data, String?) -> Data?) -> [String: JSONBox] {
        let time = (flow.duration ?? 0) * 1000, snapshots = !flow.messages.isEmpty
        var unreadable: Set<HTTPMessageBoundary> = []
        let req = buildRequest(flow: flow, snapshot: snapshots ? flow.clientVisibleMessage(.request) : nil, unreadable: &unreadable)
        let resp = buildResponse(flow: flow, snapshots: snapshots, snapshot: snapshots ? flow.clientVisibleMessage(.response) : nil, decodeBody: decodeBody, unreadable: &unreadable)
        let boundaries: [String: [String: JSONBox]]? = snapshots ? Dictionary(uniqueKeysWithValues: flow.messages.map {
            ($0.key.rawValue, boundaryJSON($0.value, bodyReadFailed: unreadable.contains($0.key)))
        }) : nil
        return jsonObj(
            ("startedDateTime", utcISOStyle.format(flow.startedAt)), ("time", time),
            ("request", req), ("response", resp),
            ("cache", [String: JSONBox]()), ("timings", jsonObj(("send", 0.0), ("wait", time), ("receive", 0.0))),
            ("_proxywoman", jsonObj(
                ("upstreamRequestVersion", flow.transport.upstreamRequest), ("upstreamResponseVersion", flow.transport.upstreamResponse),
                ("downstreamStreamID", flow.transport.downstreamStreamID), ("upstreamStreamID", flow.transport.upstreamStreamID),
                ("requestTrailers", flow.requestTrailers), ("responseTrailers", flow.responseTrailers),
                ("provenance", provenanceJSON(flow.provenance, execute: flow)), ("boundaries", boundaries), ("mark", flow.displayMark.map(markJSON)))),
            ("_proxywomanWebSocket", webSocket), ("comment", flow.comment))
    }

    private static func markJSON(_ mark: FlowMark) -> [String: JSONBox] {
        let (source, runID, ruleID, ruleName): (String, String?, String?, String?) = switch mark.source {
        case .manual: ("manual", nil, nil, nil)
        case .rule(let id, let name): ("rule", nil, id.uuidString, name)
        case .execute(let run, let id, let name): ("execute", run.uuidString, id.uuidString, name)
        }
        return jsonObj(("background", mark.background), ("foreground", mark.foreground), ("text", mark.text), ("source", source), ("runID", runID), ("ruleID", ruleID), ("ruleName", ruleName))
    }

    private static func provenanceJSON(_ value: FlowProvenance, execute flow: Flow) -> [String: JSONBox] {
        let executeSummary = flow.execute.map {
            jsonObj(("runID", $0.runID.uuidString), ("ruleIDs", $0.matches.ruleIDs.map(\.uuidString)), ("modified", flow.executeOverlay != nil))
        }
        guard value.isKnown else { return jsonObj(("known", false), ("execute", executeSummary)) }
        var compose: (sendID: String, flowID: Int?, boundary: HTTPMessageBoundary?)?
        if case .compose(let s, let f, let b) = value.source { compose = (s.uuidString, f, b) }
        let m = value.ruleMatches
        return jsonObj(
            ("known", true), ("execute", executeSummary), ("rulesModified", value.rulesModified ? true : nil),
            ("source", compose != nil ? "compose" : "passive"), ("virtualClient", compose != nil ? true : nil),
            ("composeSendID", compose?.sendID), ("composeSourceFlowID", compose?.flowID), ("composeSourceBoundary", compose?.boundary),
            ("ruleRevision", m?.revision), ("ruleIDs", m?.ruleIDs.map(\.uuidString)),
            ("ruleMatchTotal", m?.total), ("ruleMatchOmitted", m?.omitted),
            ("ruleOutcomes", m?.outcomes.map { jsonObj(("ruleID", $0.ruleID.uuidString), ("code", $0.code.rawValue)) }),
            ("generatedResponse", value.generatedResponse.map { jsonObj(("assetID", $0.assetID?.uuidString), ("size", $0.size)) }),
            ("rulesDisabled", value.rulesDisabled ? true : nil),
            ("trafficTools", value.tools.isEmpty ? nil : jsonObj(
                ("blockedByEntry", value.tools.blockedByEntry?.uuidString), ("noCaching", value.tools.noCaching ? true : nil),
                ("networkCondition", value.tools.networkCondition), ("repeatRunID", value.tools.repeatRun?.runID.uuidString),
                ("repeatIndex", value.tools.repeatRun?.index), ("repeatTotal", value.tools.repeatRun?.total))))
    }

    private static func boundaryJSON(_ s: HTTPMessageSnapshot, bodyReadFailed: Bool) -> [String: JSONBox] {
        jsonObj(
            ("wireVersion", s.wireVersion), ("streamID", s.streamID), ("transferState", s.transferState),
            ("bodyState", s.bodyState), ("observedBytes", s.observedBytes), ("bodyBytes", s.body?.count),
            ("method", s.target?.method), ("url", s.target?.url), ("status", s.status),
            ("trailers", s.trailers.isEmpty ? nil : s.trailers), ("bodyReadFailed", bodyReadFailed ? true : nil))
    }

    private static func buildRequest(flow: Flow, snapshot: HTTPMessageSnapshot?, unreadable: inout Set<HTTPMessageBoundary>) -> [String: JSONBox] {
        let target = snapshot?.target, headers = target != nil ? snapshot!.headers : flow.requestHeaders
        let loaded = target != nil ? loadBody(snapshot!.body) : loadBody(flow.requestBody)
        if target != nil, loaded.failed { unreadable.insert(snapshot!.boundary) }
        let postData: [String: JSONBox]? = loaded.data.isEmpty && !loaded.failed ? nil : jsonObj(
            ("mimeType", headers.value(for: "content-type") ?? ""),
            ("text", String(data: loaded.data, encoding: .utf8) ?? loaded.data.base64EncodedString()),
            ("comment", loaded.failed ? "body unreadable" : nil))
        return jsonObj(
            ("method", target?.method ?? flow.method), ("url", target?.url ?? flow.url),
            ("httpVersion", target != nil ? (snapshot!.wireVersion?.rawValue ?? "") : (flow.transport.downstreamRequest?.rawValue ?? "")),
            ("cookies", MessageParsing.requestCookies(headers).map { HeaderField(name: $0.name, value: $0.value) }), ("headers", headers),
            ("queryString", MessageParsing.queryItems(path: target?.pathAndQuery ?? flow.path).map { HeaderField(name: $0.name, value: $0.value) }),
            ("postData", postData), ("headersSize", -1), ("bodySize", target != nil ? Int(clamping: snapshot!.observedBytes) : loaded.data.count))
    }

    private static func buildResponse(
        flow: Flow, snapshots: Bool, snapshot: HTTPMessageSnapshot?,
        decodeBody: (Data, String?) -> Data?, unreadable: inout Set<HTTPMessageBoundary>
    ) -> [String: JSONBox] {
        let headers = snapshots ? (snapshot?.headers ?? []) : flow.responseHeaders
        let loaded = snapshots ? loadBody(snapshot?.body) : loadBody(flow.responseBody)
        if snapshots, loaded.failed, let snapshot { unreadable.insert(snapshot.boundary) }
        var body = loaded.data, compression: Int?
        if let encoding = headers.value(for: "content-encoding"), let decoded = decodeBody(loaded.data, encoding) {
            body = decoded
            compression = loaded.data.count - decoded.count
        }
        let text = String(data: body, encoding: .utf8)
        return jsonObj(
            ("status", snapshots ? (snapshot?.status ?? 0) : (flow.statusCode ?? 0)),
            ("statusText", snapshots ? (snapshot?.reason ?? "") : (flow.statusReason ?? "")),
            ("httpVersion", snapshots ? (snapshot?.wireVersion?.rawValue ?? "") : (flow.transport.downstreamResponse?.rawValue ?? "")),
            ("cookies", MessageParsing.responseCookies(headers).map { HeaderField(name: $0.name, value: $0.value) }), ("headers", headers),
            ("content", jsonObj(
                ("size", body.count), ("mimeType", headers.value(for: "content-type") ?? ""),
                ("text", text ?? body.base64EncodedString()), ("compression", compression),
                ("encoding", text == nil ? "base64" : nil), ("comment", loaded.failed ? "body unreadable" : nil))),
            ("redirectURL", headers.value(for: "location") ?? ""), ("headersSize", -1),
            ("bodySize", snapshots ? Int(clamping: snapshot?.observedBytes ?? 0) : loaded.data.count))
    }

    private static func loadBody(_ ref: BodyRef?) -> (data: Data, failed: Bool) { loadChecked { try ref?.load() ?? Data() } }
    private static func loadBody(_ slice: HTTPBodySlice?) -> (data: Data, failed: Bool) { loadChecked { slice.map { $0.count > 0 } == true ? try slice!.load() : Data() } }
    private static func loadChecked(_ read: () throws -> Data) -> (data: Data, failed: Bool) {
        do { return (try read(), false) } catch { return (Data(), true) }
    }
}

public struct WebSocketHARSummary: Sendable, Encodable {
    private let token: WebSocketSessionToken
    private let summary: WebSocketSummary
    private let limits: WebSocketLimits

    init(token: WebSocketSessionToken, summary: WebSocketSummary, limits: WebSocketLimits) {
        var stripped = summary
        stripped.handshake = WebSocketHandshake()
        self.token = token
        self.summary = stripped
        self.limits = limits
    }

    public func encode(to encoder: Encoder) throws {
        let c = summary.clientToServer, s = summary.serverToClient
        try jsonObj(
            ("schemaVersion", 1), ("messagesIncluded", false), ("token", token), ("lifecycle", summary.lifecycle),
            ("clientCapture", c.capture), ("serverCapture", s.capture), ("clientWireBytes", c.wireBytes), ("serverWireBytes", s.wireBytes),
            ("clientApplicationBytes", c.applicationBytes), ("serverApplicationBytes", s.applicationBytes),
            ("clientDroppedEvents", c.droppedEvents), ("serverDroppedEvents", s.droppedEvents),
            ("lowerBound", summary.lowerBound), ("openedAt", summary.openedAt), ("closedAt", summary.closedAt),
            ("clientCompletedClose", c.completedClose), ("serverCompletedClose", s.completedClose),
            ("clientCloseCode", c.closeCode), ("serverCloseCode", s.closeCode), ("pausedIntervals", summary.pausedIntervals), ("limits", limits),
            ("wireByteDomain", "observedDecryptedPostHTTPIncludingFrameAndMask"), ("applicationByteDomain", "decodedTextBinaryExcludingControl")
        ).encode(to: encoder)
    }
}

extension FlowStore {
    public func webSocketHARSummary(token: WebSocketSessionToken) -> WebSocketHARSummary? {
        state.withLock { $0.webSockets.session(token).map { WebSocketHARSummary(token: token, summary: $0.summary, limits: webSocketLimits) } }
    }
}
