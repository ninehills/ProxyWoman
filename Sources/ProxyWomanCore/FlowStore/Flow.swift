import Foundation
typealias Hdr = HeaderField
typealias MsgSnap = HTTPMessageSnapshot
typealias MsgBound = HTTPMessageBoundary
typealias BodyLease = HTTPBodyReadLease
extension Data {
  func slice(_ o: Int, _ n: Int) -> Data { n == 0 ? Data() : Data(self[(startIndex + o)..<(startIndex + o + n)]) }
  var utf8: String? { String(data: self, encoding: .utf8) }
}
extension StringProtocol {
  var lc: String { lowercased() }
  var trim: String { trimmingCharacters(in: .whitespaces) }
  var trimNL: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
func httpURL(_ s: String, _ h: String, _ p: Int, _ path: String) -> String { "\(s)://\(h)\((s == "http" && p == 80) || (s == "https" && p == 443) ? "" : ":\(p)")\(path)" }
func bsearch(_ lo: Int, _ hi: Int, _ lt: (Int) -> Bool) -> Int {
  var l = lo, r = hi
  while l < r {
    let m = (l + r) / 2
    if lt(m) { l = m + 1 } else { r = m }
  }
  return l
}
public struct HeaderField: Sendable, Hashable, Codable { var name, value: String }
extension [Hdr] {
  func value(for n: String) -> String? { first { $0.name.caseInsensitiveCompare(n) == .orderedSame }?.value }
  func values(for n: String) -> [String] { filter { $0.name.caseInsensitiveCompare(n) == .orderedSame }.map(\.value) }
}
public struct ClientApp: Sendable, Hashable { var pid: Int32, name: String, executablePath: String? = nil }
enum FlowState: Equatable { case inProgress, completed, failed(String), tunnel }
public enum HTTPWireVersion: String, Sendable, Codable { case http1_0 = "HTTP/1.0", http1_1 = "HTTP/1.1", http2 = "HTTP/2" }
public enum HTTPMessageDirection: String, Sendable, Hashable, Codable { case request, response }
public enum HTTPBodyState: String, Sendable, Codable { case pending, complete, truncated, incomplete, unavailable }
enum HTTPTransferState: String, Codable { case observed, acceptedByWriter, partiallySent, finished, failed }
public enum HTTPMessageBoundary: String, Sendable, Codable, CaseIterable, Hashable {
  case downstreamRequest, upstreamRequest, upstreamResponse, downstreamResponse, generatedResponse, composeSubmitted, composeDelivered
  var isReceived: Bool { self == .downstreamRequest || self == .upstreamResponse }
}
public enum BodyRef: Sendable, Equatable {
  case memory(Data), file(URL, size: Int), managed(HTTPBodyHandle)
  var size: Int { switch self { case .memory(let d): d.count case .file(_, let s): s case .managed(let h): h.size } }
  func load() throws -> Data { if case .file(let u, _) = self { try Data(contentsOf: u) } else { try load(offset: 0, maxBytes: size) } }
  func load(offset off: Int, maxBytes mb: Int) throws -> Data {
    let s = max(0, off), n = max(0, min(mb, size - s))
    guard n > 0 else { return Data() }
    return switch self { case .memory(let d): d.slice(s, n) case .file(let u, _): try Self.rf(u, s, n).0 case .managed(let h): try h.load(offset: s, maxBytes: n) }
  }
  func load(maxBytes mb: Int) throws -> (data: Data, isTruncated: Bool) {
    let l = max(0, mb)
    return if case .file(let u, _) = self { try Self.rf(u, 0, l, more: true) } else { (try load(offset: 0, maxBytes: l), size > l) }
  }
  static func rf(_ u: URL, _ off: Int, _ lim: Int, more: Bool = false) throws -> (Data, Bool) {
    let fh = try FileHandle(forReadingFrom: u)
    defer { try? fh.close() }
    if off > 0 { try fh.seek(toOffset: UInt64(off)) }
    let d = try fh.read(upToCount: lim) ?? Data()
    return try (d, more && d.count == lim && !(fh.read(upToCount: 1) ?? Data()).isEmpty)
  }
  func openReadLease() throws -> BodyLease {
    switch self { case .memory(let d): BodyLease(d.count, .memory(d)) case .file(let u, let s): BodyLease(max(0, s), .file(try BodyLease.openFD(u, max(0, s)))) case .managed(let h): try h.registry.acquire(h) }
  }
}
public struct FlowMark: Sendable, Hashable {
  enum Source: Hashable { case rule(id: UUID, name: String), manual, execute(runID: UUID, ruleID: UUID, ruleName: String) }
  static let maxTextBytes = 256
  var background: String, foreground: String? = nil, text: String? = nil, source: Source
  init?(background b: String, foreground f: String? = nil, text t: String? = nil, source s: Source) {
    guard let bg = Self.normalizedHex(b), f == nil || Self.normalizedHex(f!) != nil else { return nil }
    (background, foreground, text, source) = (bg, f.flatMap(Self.normalizedHex), Self.truncated(t, maxBytes: Self.maxTextBytes).flatMap { $0.isEmpty ? nil : $0 }, s)
  }
  static func normalizedHex(_ raw: String) -> String? {
    let d = raw.hasPrefix("#") ? raw.dropFirst() : Substring(raw)
    return (d.count == 6 || d.count == 8) && d.allSatisfy({ $0.isASCII && $0.isHexDigit }) ? "#" + d.uppercased() : nil
  }
  static func reset(_ m: FlowMark?, background b: Bool, foreground f: Bool) -> FlowMark? {
    guard var m, !b else { return nil }
    if f { m.foreground = nil }
    return m
  }
  static func truncated(_ t: String?, maxBytes lim: Int) -> String? {
    guard let t, t.utf8.count > lim else { return t }
    var n = 0
    return String(t.prefix {
      n += $0.utf8.count
      return n <= lim
    })
  }
}
public struct RuleOutcomeCode: Sendable, Hashable, Codable, RawRepresentable {
  public let rawValue: String
  public init?(rawValue v: String) {
    guard let f = v.first, v.utf8.count <= 64, f.isASCII && f.isLetter, v.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
    rawValue = v
  }
  private init(_ v: String) { rawValue = v }
  static let breakpointLengthCorrected = Self("breakpointLengthCorrected"), breakpointTrailersDropped = Self("breakpointTrailersDropped"), breakpointBodyIgnored = Self("breakpointBodyIgnored"), applied = Self("applied")
  static let rejected = Self("rejected"), unsupportedUpgradeAction = Self("unsupportedUpgradeAction"), skippedByTool = Self("skippedByTool"), delayCapped = Self("delayCapped"), editNoMatch = Self("editNoMatch")
}
public struct RuleOutcome: Sendable, Hashable, Codable { var ruleID: UUID, code: RuleOutcomeCode, actionIndex: Int? = nil }
public struct RuleMatchSummary: Sendable, Hashable, Codable {
  static let maxRecords = 256
  var revision: UInt64, ruleIDs: [UUID], total, omitted: Int, outcomes: [RuleOutcome]
  var hasRecords: Bool { total > 0 || !outcomes.isEmpty }
  init(revision r: UInt64, ruleIDs ids: [UUID], total t: Int, omitted o: Int = 0, outcomes oc: [RuleOutcome] = []) {
    (revision, ruleIDs, total) = (r, Array(ids.prefix(Self.maxRecords)), max(0, t))
    (omitted, outcomes) = (max(0, o) + max(0, max(ids.count, oc.count) - Self.maxRecords), Array(oc.prefix(Self.maxRecords)))
  }
}
struct GeneratedResponseSource: Hashable { var assetID: UUID? = nil, size: UInt64? = nil }
public struct RepeatRunTag: Sendable, Hashable, Codable { var runID: UUID, index, total: Int }
public struct TrafficToolsProvenance: Sendable, Hashable, Codable {
  var blockedByEntry: UUID? = nil, noCaching = false, networkCondition: String? = nil, repeatRun: RepeatRunTag? = nil
  var isEmpty: Bool { blockedByEntry == nil && !noCaching && networkCondition == nil && repeatRun == nil }
  func merging(_ n: Self) -> Self { Self(blockedByEntry: n.blockedByEntry ?? blockedByEntry, noCaching: n.noCaching || noCaching, networkCondition: n.networkCondition ?? networkCondition, repeatRun: n.repeatRun ?? repeatRun) }
}
public struct FlowProvenance: Sendable, Equatable {
  public enum Source: Sendable, Equatable { case passive, compose(sendID: UUID, sourceFlowID: Int?, sourceBoundary: HTTPMessageBoundary?) }
  var source: Source = .passive, isKnown = true, ruleMatches: RuleMatchSummary? = nil, generatedResponse: GeneratedResponseSource? = nil
  var rulesDisabled = false, tools = TrafficToolsProvenance(), rulesModified = false
  static let unknown = Self(isKnown: false), passive = Self()
  var isCompose: Bool { if case .compose = source { true } else { false } }
  var isRepeat: Bool { tools.repeatRun != nil }
}
public struct HTTPTransportMetadata: Sendable, Equatable {
  var downstreamRequest: HTTPWireVersion? = nil, downstreamResponse: HTTPWireVersion? = nil, upstreamRequest: HTTPWireVersion? = nil, upstreamResponse: HTTPWireVersion? = nil
  var downstreamStreamID: Int? = nil, upstreamStreamID: Int? = nil, downstreamTLSVersion: String? = nil, upstreamTLSVersion: String? = nil
}
public struct HTTPMessageTarget: Sendable, Hashable, Codable {
  var scheme, host: String, port: Int, method, pathAndQuery: String
  var url: String { httpURL(scheme, host, port, pathAndQuery) }
}
public enum HTTPMessageHead: Sendable, Equatable {
  case request(HTTPMessageTarget, headers: [HeaderField]), response(status: Int, reason: String?, headers: [HeaderField])
  var headers: [Hdr] { switch self { case .request(_, let h), .response(_, _, let h): h } }
}
public struct HTTPBodySlice: Sendable, Equatable {
  let ref: BodyRef, offset, count: Int
  init(ref r: BodyRef, offset o: Int, count c: Int) { (ref, offset, count) = (r, max(0, o), max(0, c)) }
  func load(maxBytes mb: Int) throws -> (data: Data, isTruncated: Bool) {
    let a = max(0, min(count, ref.size - offset)), l = max(0, min(mb, a))
    return (try ref.load(offset: offset, maxBytes: l), a > l)
  }
  func load() throws -> Data { try load(maxBytes: count).data }
  func openReadLease() throws -> (lease: BodyLease, offset: Int, count: Int) {
    let l = try ref.openReadLease(), s = min(offset, l.size)
    return (l, s, min(count, l.size - s))
  }
}
struct HTTPMessageSnapshot: Equatable {
  var boundary: MsgBound, head: HTTPMessageHead, trailers: [Hdr] = [], wireVersion: HTTPWireVersion? = nil, streamID: Int? = nil
  var body: HTTPBodySlice? = nil, bodyState: HTTPBodyState = .pending, observedBytes: UInt64 = 0, transferState: HTTPTransferState = .observed
  var headers: [Hdr] { head.headers }
  var target: HTTPMessageTarget? { if case .request(let t, _) = head { t } else { nil } }
  var status: Int? { if case .response(let s, _, _) = head { s } else { nil } }
  var reason: String? { if case .response(_, let r, _) = head { r } else { nil } }
}
public struct CertificateSummary: Sendable, Hashable {
  var subject, issuer, serialNumber, sha256Fingerprint: String, notBefore, notAfter: Date, version: Int? = nil, sha1Fingerprint = ""
  var issuerCommonName = "", issuerOrganization = "", issuerCountry = "", subjectCommonName = "", subjectOrganization = "", subjectCountry = ""
  var subjectAlternativeNames: [String] = [], publicKey = "", signature = "", isTrusted: Bool? = nil
}
public struct ExecuteOverlay: Sendable, Equatable {
  var request: MsgSnap? = nil, response: MsgSnap? = nil, responseIsLocal = false
  var isEmpty: Bool { request == nil && response == nil }
}
public struct ExecuteFieldValues: Sendable, Equatable { var ruleMark: FlowMark? = nil, comment: String? = nil, isHidden = false }
struct ExecuteRecord: Equatable { var runID: UUID, executedAt: Date, matches: RuleMatchSummary, baseline, written: ExecuteFieldValues }
public struct Flow: Identifiable, Sendable, Equatable {
  static let maxCommentBytes = 4096
  public let id: Int
  var startedAt: Date = .now, scheme, method, host: String, port: Int, path: String, requestHeaders: [Hdr] = [], completedAt: Date? = nil, transport = HTTPTransportMetadata()
  var requestTrailers: [Hdr] = [], responseTrailers: [Hdr] = [], responseHeaders: [Hdr] = [], requestBody: BodyRef? = nil, responseBody: BodyRef? = nil, requestBodyTruncated = false, responseBodyTruncated = false
  var isHidden = false, isPausedAtBreakpoint = false, statusCode: Int? = nil, statusReason: String? = nil, note: String? = nil, comment: String? = nil, clientIP: String? = nil, remoteIP: String? = nil
  var state: FlowState = .inProgress, client: ClientApp? = nil, bytesSent = 0, bytesReceived = 0, messages: [MsgBound: MsgSnap] = [:], provenance: FlowProvenance = .unknown
  var ruleMark: FlowMark? = nil, manualMark: FlowMark? = nil, upstreamCertificate: CertificateSummary? = nil, executeOverlay: ExecuteOverlay? = nil, execute: ExecuteRecord? = nil
  var displayMark: FlowMark? { manualMark ?? ruleMark }
  static func limitedComment(_ t: String?) -> String? { t.flatMap { $0.allSatisfy(\.isWhitespace) ? nil : FlowMark.truncated($0, maxBytes: maxCommentBytes) } }
  func bnd(_ d: HTTPMessageDirection) -> MsgBound { provenance.isCompose ? (d == .request ? .composeSubmitted : .composeDelivered) : (d == .request ? .downstreamRequest : .downstreamResponse) }
  func clientVisibleMessage(_ d: HTTPMessageDirection) -> MsgSnap? { messages[bnd(d)] }
  var url: String { method == "CONNECT" ? "\(host):\(port)" : httpURL(scheme, host, port, path) }
  var duration: TimeInterval? { completedAt.map { $0.timeIntervalSince(startedAt) } }
  func viewingExecuteOverlay() -> Flow {
    guard let ov = executeOverlay, !ov.isEmpty else { return self }
    var c = self
    func put(_ s: MsgSnap, _ d: HTTPMessageDirection) {
      guard !messages.isEmpty else { return }
      var m = s
      m.boundary = bnd(d)
      c.messages[m.boundary] = m
    }
    if let r = ov.request {
      if let t = r.target { (c.scheme, c.method, c.host, c.port, c.path) = (t.scheme, t.method, t.host, t.port, t.pathAndQuery) }
      (c.requestHeaders, c.requestTrailers, c.requestBody, c.requestBodyTruncated) = (r.headers, r.trailers, r.body?.ref, r.bodyState == .truncated)
      put(r, .request)
    }
    if let r = ov.response {
      (c.statusCode, c.statusReason, c.responseHeaders, c.responseTrailers, c.responseBody, c.responseBodyTruncated) = (r.status, r.reason, r.headers, r.trailers, r.body?.ref, r.bodyState == .truncated)
      put(r, .response)
    }
    return c
  }
}
