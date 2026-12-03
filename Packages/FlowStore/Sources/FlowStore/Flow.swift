import Foundation

private func formatHTTPURL(_ scheme: String, _ host: String, _ port: Int, _ path: String) -> String {
    let isDefault = (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
    return "\(scheme)://\(host)\(isDefault ? "" : ":\(port)")\(path)"
}

public struct HeaderField: Sendable, Hashable, Codable {
    public var name, value: String
    public init(name: String, value: String) { (self.name, self.value) = (name, value) }
}
extension Array where Element == HeaderField {
    public func value(for name: String) -> String? { first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value }
    public func values(for name: String) -> [String] { filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value) }
}
public struct ClientApp: Sendable, Hashable {
    public var pid: Int32
    public var name: String
    public var executablePath: String?
    public init(pid: Int32, name: String, executablePath: String? = nil) { (self.pid, self.name, self.executablePath) = (pid, name, executablePath) }
}
public enum FlowState: Sendable, Equatable { case inProgress, completed, failed(String), tunnel }
public enum HTTPWireVersion: String, Sendable, Equatable, Codable { case http1_0 = "HTTP/1.0", http1_1 = "HTTP/1.1", http2 = "HTTP/2" }
public enum HTTPMessageDirection: String, Sendable, Equatable, Hashable, Codable { case request, response }
public enum HTTPBodyState: String, Sendable, Codable, Equatable { case pending, complete, truncated, incomplete, unavailable }
public enum HTTPTransferState: String, Sendable, Codable, Equatable { case observed, acceptedByWriter, partiallySent, finished, failed }
public enum HTTPMessageBoundary: String, Sendable, Codable, CaseIterable, Hashable {
    case downstreamRequest, upstreamRequest, upstreamResponse, downstreamResponse, generatedResponse, composeSubmitted, composeDelivered
    public var isReceived: Bool { self == .downstreamRequest || self == .upstreamResponse }
}

public enum BodyRef: Sendable, Equatable {
    case memory(Data), file(URL, size: Int), managed(HTTPBodyHandle)
    public var size: Int {
        switch self {
        case .memory(let data): data.count
        case .file(_, let size): size
        case .managed(let handle): handle.size
        }
    }
    public func load() throws -> Data {
        if case .file(let url, _) = self { return try Data(contentsOf: url) }
        return try load(offset: 0, maxBytes: size)
    }
    public func load(offset: Int, maxBytes: Int) throws -> Data {
        let start = max(0, offset), wanted = max(0, min(maxBytes, size - start))
        guard wanted > 0 else { return Data() }
        return switch self {
        case .memory(let data): Data(data[(data.startIndex + start)..<(data.startIndex + start + wanted)])
        case .file(let url, _): try Self.readFile(url, offset: start, limit: wanted).data
        case .managed(let handle): try handle.load(offset: start, maxBytes: wanted)
        }
    }
    public func load(maxBytes: Int) throws -> (data: Data, isTruncated: Bool) {
        let limit = max(0, maxBytes)
        if case .file(let url, _) = self { return try Self.readFile(url, offset: 0, limit: limit, checkMore: true) }
        return (try load(offset: 0, maxBytes: limit), size > limit)
    }
    private static func readFile(_ url: URL, offset: Int, limit: Int, checkMore: Bool = false) throws -> (data: Data, isTruncated: Bool) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        if offset > 0 { try handle.seek(toOffset: UInt64(offset)) }
        let data = try handle.read(upToCount: limit) ?? Data()
        return (data, checkMore && data.count == limit ? !(try handle.read(upToCount: 1) ?? Data()).isEmpty : false)
    }
    public func openReadLease() throws -> HTTPBodyReadLease {
        switch self {
        case .memory(let d): HTTPBodyReadLease(size: d.count, source: .memory(d), owner: nil)
        case .file(let url, let s): HTTPBodyReadLease(size: max(0, s), source: .file(try HTTPBodyReadLease.openBorrowedFile(url, minSize: max(0, s))), owner: nil)
        case .managed(let h): try h.registry.acquire(h)
        }
    }
}

public struct FlowMark: Sendable, Equatable, Hashable {
    public enum Source: Sendable, Equatable, Hashable { case rule(id: UUID, name: String), manual, execute(runID: UUID, ruleID: UUID, ruleName: String) }
    public static let maxTextBytes = 256
    public var background: String
    public var foreground, text: String?
    public var source: Source
    public init?(background: String, foreground: String? = nil, text: String? = nil, source: Source) {
        guard let bg = Self.normalizedHex(background) else { return nil }
        let fg = foreground.flatMap(Self.normalizedHex)
        guard foreground == nil || fg != nil else { return nil }
        (self.background, self.foreground, self.text, self.source) = (bg, fg, Self.truncated(text, maxBytes: Self.maxTextBytes).flatMap { $0.isEmpty ? nil : $0 }, source)
    }
    public static func normalizedHex(_ raw: String) -> String? {
        let digits = raw.hasPrefix("#") ? raw.dropFirst() : Substring(raw)
        guard (digits.utf8.count == 6 || digits.utf8.count == 8),
              digits.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else { return nil }
        return "#" + digits.uppercased()
    }
    public static func reset(_ mark: FlowMark?, background: Bool, foreground: Bool) -> FlowMark? {
        guard var mark, !background else { return nil }
        if foreground { mark.foreground = nil }
        return mark
    }
    static func truncated(_ text: String?, maxBytes: Int) -> String? {
        guard let text, text.utf8.count > maxBytes else { return text }
        var used = 0
        return String(text.prefix { ch in
            used += ch.utf8.count
            return used <= maxBytes
        })
    }
}

public struct RuleOutcomeCode: Sendable, Equatable, Hashable, Codable, RawRepresentable {
    public let rawValue: String
    public init?(rawValue: String) {
        guard let first = rawValue.unicodeScalars.first, rawValue.unicodeScalars.count <= 64,
              first.isASCII && CharacterSet.letters.contains(first),
              rawValue.unicodeScalars.allSatisfy({ $0.isASCII && CharacterSet.alphanumerics.contains($0) }) else { return nil }
        self.rawValue = rawValue
    }
    private init(unchecked value: String) { rawValue = value }
    public static let breakpointLengthCorrected = Self(unchecked: "breakpointLengthCorrected"), breakpointTrailersDropped = Self(unchecked: "breakpointTrailersDropped"), breakpointBodyIgnored = Self(unchecked: "breakpointBodyIgnored")
    public static let applied = Self(unchecked: "applied"), rejected = Self(unchecked: "rejected"), unsupportedUpgradeAction = Self(unchecked: "unsupportedUpgradeAction")
    public static let skippedByTool = Self(unchecked: "skippedByTool"), delayCapped = Self(unchecked: "delayCapped"), editNoMatch = Self(unchecked: "editNoMatch")
}

public struct RuleOutcome: Sendable, Equatable, Hashable, Codable {
    public var ruleID: UUID
    public var code: RuleOutcomeCode
    public var actionIndex: Int?
    public init(ruleID: UUID, code: RuleOutcomeCode, actionIndex: Int? = nil) { (self.ruleID, self.code, self.actionIndex) = (ruleID, code, actionIndex) }
}
public struct RuleMatchSummary: Sendable, Equatable, Hashable, Codable {
    public static let maxRecords = 256
    public var revision: UInt64
    public var ruleIDs: [UUID]
    public var total, omitted: Int
    public var outcomes: [RuleOutcome]
    public var hasRecords: Bool { total > 0 || !outcomes.isEmpty }
    public init(revision: UInt64, ruleIDs: [UUID], total: Int, omitted: Int = 0, outcomes: [RuleOutcome] = []) {
        (self.revision, self.ruleIDs, self.total) = (revision, Array(ruleIDs.prefix(Self.maxRecords)), max(0, total))
        (self.omitted, self.outcomes) = (max(0, omitted) + max(0, max(ruleIDs.count, outcomes.count) - Self.maxRecords), Array(outcomes.prefix(Self.maxRecords)))
    }
}
public struct GeneratedResponseSource: Sendable, Equatable, Hashable, Codable {
    public var assetID: UUID?
    public var size: UInt64?
    public init(assetID: UUID? = nil, size: UInt64? = nil) { (self.assetID, self.size) = (assetID, size) }
}
public struct RepeatRunTag: Sendable, Equatable, Hashable, Codable {
    public var runID: UUID
    public var index, total: Int
    public init(runID: UUID, index: Int, total: Int) { (self.runID, self.index, self.total) = (runID, index, total) }
}
public struct TrafficToolsProvenance: Sendable, Equatable, Hashable, Codable {
    public var blockedByEntry: UUID?
    public var noCaching: Bool
    public var networkCondition: String?
    public var repeatRun: RepeatRunTag?
    public var isEmpty: Bool { blockedByEntry == nil && !noCaching && networkCondition == nil && repeatRun == nil }
    public init(blockedByEntry: UUID? = nil, noCaching: Bool = false, networkCondition: String? = nil, repeatRun: RepeatRunTag? = nil) {
        (self.blockedByEntry, self.noCaching, self.networkCondition, self.repeatRun) = (blockedByEntry, noCaching, networkCondition, repeatRun)
    }
    public func merging(_ newer: Self) -> Self {
        Self(blockedByEntry: newer.blockedByEntry ?? blockedByEntry, noCaching: newer.noCaching || noCaching,
             networkCondition: newer.networkCondition ?? networkCondition, repeatRun: newer.repeatRun ?? repeatRun)
    }
}
public struct FlowProvenance: Sendable, Equatable {
    public enum Source: Sendable, Equatable { case passive, compose(sendID: UUID, sourceFlowID: Int?, sourceBoundary: HTTPMessageBoundary?) }
    public var source: Source
    public var isKnown, rulesDisabled, rulesModified: Bool
    public var ruleMatches: RuleMatchSummary?
    public var generatedResponse: GeneratedResponseSource?
    public var tools: TrafficToolsProvenance
    public static let unknown = Self(isKnown: false), passive = Self()
    public var isCompose: Bool { if case .compose = source { true } else { false } }
    public var isRepeat: Bool { tools.repeatRun != nil }
    public init(source: Source = .passive, isKnown: Bool = true, ruleMatches: RuleMatchSummary? = nil, generatedResponse: GeneratedResponseSource? = nil, rulesDisabled: Bool = false, tools: TrafficToolsProvenance = .init(), rulesModified: Bool = false) {
        (self.source, self.isKnown, self.ruleMatches, self.generatedResponse, self.rulesDisabled, self.tools, self.rulesModified) = (source, isKnown, ruleMatches, generatedResponse, rulesDisabled, tools, rulesModified)
    }
}
public struct HTTPTransportMetadata: Sendable, Equatable {
    public var downstreamRequest, downstreamResponse, upstreamRequest, upstreamResponse: HTTPWireVersion?
    public var downstreamStreamID, upstreamStreamID: Int?
    public var downstreamTLSVersion, upstreamTLSVersion: String?
    public init(
        downstreamRequest: HTTPWireVersion? = nil, downstreamResponse: HTTPWireVersion? = nil,
        upstreamRequest: HTTPWireVersion? = nil, upstreamResponse: HTTPWireVersion? = nil,
        downstreamStreamID: Int? = nil, upstreamStreamID: Int? = nil,
        downstreamTLSVersion: String? = nil, upstreamTLSVersion: String? = nil
    ) {
        (self.downstreamRequest, self.downstreamResponse, self.upstreamRequest, self.upstreamResponse) = (downstreamRequest, downstreamResponse, upstreamRequest, upstreamResponse)
        (self.downstreamStreamID, self.upstreamStreamID, self.downstreamTLSVersion, self.upstreamTLSVersion) = (downstreamStreamID, upstreamStreamID, downstreamTLSVersion, upstreamTLSVersion)
    }
}
public struct HTTPMessageTarget: Sendable, Equatable, Hashable, Codable {
    public var scheme, host, method, pathAndQuery: String
    public var port: Int
    public init(scheme: String, host: String, port: Int, method: String, pathAndQuery: String) { (self.scheme, self.host, self.port, self.method, self.pathAndQuery) = (scheme, host, port, method, pathAndQuery) }
    public var url: String { formatHTTPURL(scheme, host, port, pathAndQuery) }
}
public enum HTTPMessageHead: Sendable, Equatable {
    case request(HTTPMessageTarget, headers: [HeaderField]), response(status: Int, reason: String?, headers: [HeaderField])
    public var headers: [HeaderField] { switch self { case .request(_, let h), .response(_, _, let h): h } }
}
public struct HTTPBodySlice: Sendable, Equatable {
    public let ref: BodyRef
    public let offset, count: Int
    public init(ref: BodyRef, offset: Int, count: Int) { (self.ref, self.offset, self.count) = (ref, max(0, offset), max(0, count)) }
    public func load(maxBytes: Int) throws -> (data: Data, isTruncated: Bool) {
        let avail = max(0, min(count, ref.size - offset)), limit = max(0, min(maxBytes, avail))
        return (try ref.load(offset: offset, maxBytes: limit), avail > limit)
    }
    public func load() throws -> Data { try load(maxBytes: count).data }
    public func openReadLease() throws -> (lease: HTTPBodyReadLease, offset: Int, count: Int) {
        let lease = try ref.openReadLease(), start = min(max(0, offset), lease.size)
        return (lease, start, min(max(0, count), lease.size - start))
    }
}
public struct HTTPMessageSnapshot: Sendable, Equatable {
    public var boundary: HTTPMessageBoundary
    public var head: HTTPMessageHead
    public var trailers: [HeaderField]
    public var wireVersion: HTTPWireVersion?
    public var streamID: Int?
    public var body: HTTPBodySlice?
    public var bodyState: HTTPBodyState
    public var observedBytes: UInt64
    public var transferState: HTTPTransferState
    public init(
        boundary: HTTPMessageBoundary, head: HTTPMessageHead, trailers: [HeaderField] = [],
        wireVersion: HTTPWireVersion? = nil, streamID: Int? = nil, body: HTTPBodySlice? = nil,
        bodyState: HTTPBodyState = .pending, observedBytes: UInt64 = 0, transferState: HTTPTransferState = .observed
    ) {
        (self.boundary, self.head, self.trailers, self.wireVersion, self.streamID) = (boundary, head, trailers, wireVersion, streamID)
        (self.body, self.bodyState, self.observedBytes, self.transferState) = (body, bodyState, observedBytes, transferState)
    }
    public var headers: [HeaderField] { head.headers }
    public var target: HTTPMessageTarget? { if case .request(let target, _) = head { target } else { nil } }
    public var status: Int? { if case .response(let status, _, _) = head { status } else { nil } }
    public var reason: String? { if case .response(_, let reason, _) = head { reason } else { nil } }
}

public struct CertificateSummary: Sendable, Equatable, Hashable {
    public var subject, issuer, serialNumber, sha256Fingerprint, sha1Fingerprint: String
    public var issuerCommonName, issuerOrganization, issuerCountry, subjectCommonName, subjectOrganization, subjectCountry, publicKey, signature: String
    public var notBefore, notAfter: Date
    public var version: Int?
    public var subjectAlternativeNames: [String]
    public var isTrusted: Bool?
    public init(
        subject: String, issuer: String, serialNumber: String, sha256Fingerprint: String, notBefore: Date, notAfter: Date,
        version: Int? = nil, sha1Fingerprint: String = "", issuerCommonName: String = "", issuerOrganization: String = "",
        issuerCountry: String = "", subjectCommonName: String = "", subjectOrganization: String = "",
        subjectCountry: String = "", subjectAlternativeNames: [String] = [], publicKey: String = "",
        signature: String = "", isTrusted: Bool? = nil
    ) {
        (self.subject, self.issuer, self.serialNumber, self.sha256Fingerprint, self.notBefore, self.notAfter) = (subject, issuer, serialNumber, sha256Fingerprint, notBefore, notAfter)
        (self.version, self.sha1Fingerprint, self.issuerCommonName, self.issuerOrganization, self.issuerCountry) = (version, sha1Fingerprint, issuerCommonName, issuerOrganization, issuerCountry)
        (self.subjectCommonName, self.subjectOrganization, self.subjectCountry, self.subjectAlternativeNames) = (subjectCommonName, subjectOrganization, subjectCountry, subjectAlternativeNames)
        (self.publicKey, self.signature, self.isTrusted) = (publicKey, signature, isTrusted)
    }
}
public struct ExecuteOverlay: Sendable, Equatable {
    public var request, response: HTTPMessageSnapshot?
    public var responseIsLocal: Bool
    public init(request: HTTPMessageSnapshot? = nil, response: HTTPMessageSnapshot? = nil, responseIsLocal: Bool = false) { (self.request, self.response, self.responseIsLocal) = (request, response, responseIsLocal) }
    public var isEmpty: Bool { request == nil && response == nil }
}
public struct ExecuteFieldValues: Sendable, Equatable {
    public var ruleMark: FlowMark?
    public var comment: String?
    public var isHidden: Bool
    public init(ruleMark: FlowMark? = nil, comment: String? = nil, isHidden: Bool = false) { (self.ruleMark, self.comment, self.isHidden) = (ruleMark, comment, isHidden) }
}
public struct ExecuteRecord: Sendable, Equatable {
    public var runID: UUID
    public var executedAt: Date
    public var matches: RuleMatchSummary
    public var baseline, written: ExecuteFieldValues
    public init(runID: UUID, executedAt: Date, matches: RuleMatchSummary, baseline: ExecuteFieldValues, written: ExecuteFieldValues) { (self.runID, self.executedAt, self.matches, self.baseline, self.written) = (runID, executedAt, matches, baseline, written) }
}

public struct Flow: Identifiable, Sendable, Equatable {
    public static let maxCommentBytes = 4096
    public let id: Int
    public var startedAt: Date
    public var completedAt: Date? = nil
    public var scheme, method, host, path: String
    public var port: Int
    public var transport: HTTPTransportMetadata = .init()
    public var requestTrailers: [HeaderField] = [], responseTrailers: [HeaderField] = [], requestHeaders: [HeaderField], responseHeaders: [HeaderField] = []
    public var requestBody: BodyRef? = nil, responseBody: BodyRef? = nil
    public var requestBodyTruncated = false, responseBodyTruncated = false, isHidden = false, isPausedAtBreakpoint = false
    public var statusCode: Int? = nil
    public var statusReason: String? = nil, note: String? = nil, comment: String? = nil, clientIP: String? = nil, remoteIP: String? = nil
    public var state: FlowState = .inProgress
    public var client: ClientApp? = nil
    public var bytesSent = 0, bytesReceived = 0
    public var messages: [HTTPMessageBoundary: HTTPMessageSnapshot] = [:]
    public var provenance: FlowProvenance = .unknown
    public var ruleMark: FlowMark? = nil, manualMark: FlowMark? = nil
    public var upstreamCertificate: CertificateSummary? = nil
    public var executeOverlay: ExecuteOverlay? = nil
    public var execute: ExecuteRecord? = nil
    public init(id: Int, startedAt: Date = .now, scheme: String, method: String, host: String, port: Int, path: String, requestHeaders: [HeaderField] = []) {
        (self.id, self.startedAt, self.scheme, self.method, self.host, self.port, self.path, self.requestHeaders) = (id, startedAt, scheme, method, host, port, path, requestHeaders)
    }
    public var displayMark: FlowMark? { manualMark ?? ruleMark }
    public static func limitedComment(_ text: String?) -> String? {
        guard let text, !text.allSatisfy(\.isWhitespace) else { return nil }
        return FlowMark.truncated(text, maxBytes: maxCommentBytes)
    }
    private func clientBoundary(_ direction: HTTPMessageDirection) -> HTTPMessageBoundary {
        provenance.isCompose ? (direction == .request ? .composeSubmitted : .composeDelivered) : (direction == .request ? .downstreamRequest : .downstreamResponse)
    }
    public func clientVisibleMessage(_ direction: HTTPMessageDirection) -> HTTPMessageSnapshot? { messages[clientBoundary(direction)] }
    public var url: String { method == "CONNECT" ? "\(host):\(port)" : formatHTTPURL(scheme, host, port, path) }
    public var duration: TimeInterval? { completedAt.map { $0.timeIntervalSince(startedAt) } }
    public func viewingExecuteOverlay() -> Flow {
        guard let overlay = executeOverlay, !overlay.isEmpty else { return self }
        var copy = self
        func putBoundary(_ snap: HTTPMessageSnapshot, _ direction: HTTPMessageDirection) {
            guard !messages.isEmpty else { return }
            var shown = snap
            shown.boundary = clientBoundary(direction)
            copy.messages[shown.boundary] = shown
        }
        if let req = overlay.request {
            if let t = req.target { (copy.scheme, copy.method, copy.host, copy.port, copy.path) = (t.scheme, t.method, t.host, t.port, t.pathAndQuery) }
            (copy.requestHeaders, copy.requestTrailers, copy.requestBody, copy.requestBodyTruncated) = (req.headers, req.trailers, req.body?.ref, req.bodyState == .truncated)
            putBoundary(req, .request)
        }
        if let resp = overlay.response {
            (copy.statusCode, copy.statusReason, copy.responseHeaders, copy.responseTrailers, copy.responseBody, copy.responseBodyTruncated) = (resp.status, resp.reason, resp.headers, resp.trailers, resp.body?.ref, resp.bodyState == .truncated)
            putBoundary(resp, .response)
        }
        return copy
    }
}
