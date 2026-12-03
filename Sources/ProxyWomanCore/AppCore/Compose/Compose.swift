import Foundation
import Localization
import Observation

private func ctr(_ k: String) -> String { tr("compose.\(k)") }
private func ctr(_ k: String, _ a: CVarArg...) -> String { L10n.localizer.format("compose.\(k)", arguments: a) }
private func hexNibble(_ b: UInt8) -> UInt8? { (48...57).contains(b) ? b - 48 : (65...70).contains(b) ? b - 55 : (97...102).contains(b) ? b - 87 : nil }
private func pctEnc(_ s: String, _ kept: Set<UInt8>) -> String { s.utf8.map { kept.contains($0) ? String(UnicodeScalar($0)) : String(format: "%%%02X", $0) }.joined() }
private func splitURL(_ s: String) -> (b: Substring, q: Substring?, f: Substring?) {
  let h = s.firstIndex(of: "#"), pre = s[..<(h ?? s.endIndex)]
  return pre.firstIndex(of: "?").map { (pre[..<$0], pre[pre.index(after: $0)...], h.map { s[$0...] }) } ?? (pre, nil, h.map { s[$0...] })
}
private func isSafeReplay(_ m: String) -> Bool { m == "GET" || m == "HEAD" || m == "OPTIONS" }
private let tokEx: Set<UInt8> = [33, 35, 36, 37, 38, 39, 42, 43, 45, 46, 94, 95, 96, 124, 126]
private let qKept = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~!$'()*+,;:@/?".utf8)
private let wireKept = qKept.union([38, 61, 37])
private func isTok(_ s: String) -> Bool { !s.isEmpty && s.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || tokEx.contains($0) } }
private func isFVal(_ s: String) -> Bool { s.utf8.allSatisfy { $0 == 9 || ($0 >= 32 && $0 != 127) } }

struct ComposeBodyFile: Hashable {
  var assetID: UUID, displayName: String, size: Int64
  var summary: String { ctr("body.file.summary", displayName, Formatting.size(Int(clamping: size))) }
}
protocol ComposeBodyFiles: Sendable {
  func importFile(_ url: URL, displayName: String) async throws -> ComposeBodyFile
  func importStream(expectedSize: Int64, displayName: String, read: @escaping @Sendable (_ offset: Int64, _ maxBytes: Int) async throws -> Data) async throws -> ComposeBodyFile
  func discard(_ ids: Set<UUID>) async
}
struct ComposeOutgoingRequest: Equatable {
  var id: UUID, method, url: String, headers: [HdrField], body: Data, sourceFlowID: Int?
  var applyRules: Bool, timeoutSeconds: Int, http1Only: Bool, repeatTag: RepeatRunTag? = nil, bodyAsset: ComposeBodyFile? = nil
}
struct ComposeResponseSnapshot: Equatable { var status: Int, reason: String, headers: [HdrField], body: Data, bodyBytes: UInt64, truncated: Bool, trailers: [HdrField] }
struct ComposeOutcomeFailure: Equatable { var code, message: String, isCancellation = false }
enum ComposeDeliveryState { case notSent, unknown, answered }
struct ComposeOutcome: Equatable {
  var flowID: Int?
  var response: CmpSnap? = nil, failure: ComposeOutcomeFailure? = nil, partialResponse: CmpSnap? = nil
  var delivery: ComposeDeliveryState
}
protocol ComposeClient: AnyObject, Sendable {
  func send(_ request: CmpReq) async -> ComposeOutcome
  func cancel(_ id: UUID)
}
enum ComposeCloseAssessment {
  case none, confirmDiscard, confirmCancelSend, confirmBoth
  init(isDirty: Bool, isInFlight: Bool) { self = isDirty ? (isInFlight ? .confirmBoth : .confirmDiscard) : (isInFlight ? .confirmCancelSend : .none) }
  var needsConfirmation: Bool { self != .none }
  var messageText: String? { self == .none ? nil : ctr("close." + (self == .confirmDiscard ? "discardMessage" : self == .confirmCancelSend ? "cancelSendMessage" : "bothMessage")) }
  static var titleText: String { ctr("close.title") }
}
enum ComposeBodyOmission: Equatable {
  case replay(ReplayBlockReason), unreadable, importFailed
  var localizedDescription: String { switch self { case .replay(let r): tr(r.localizationKey) case .unreadable: ctr("body.unreadable") case .importFailed: ctr("body.importFailed") } }
}
struct CapturedBodyImport: Equatable { var slice: HTTPBodySlice, displayName: String, size: Int64 }
enum ComposeBodyMode: String, CaseIterable, Identifiable {
  case none, text, hex, file
  var id: Self { self }
  var localizationKey: String { "compose.body.mode.\(rawValue)" }
}
enum ComposeDraftBody: Equatable {
  case none, text(String), hex(String), omitted(ComposeBodyOmission), file(ComposeBodyFile), pending(CapturedBodyImport)
  var mode: ComposeBodyMode? { switch self { case .none: ComposeBodyMode.none case .text: .text case .hex: .hex case .file: .file case .omitted, .pending: nil } }
  var omissionReason: String? { if case .omitted(let r) = self { r.localizedDescription } else { nil } }
  var file: ComposeBodyFile? { if case .file(let f) = self { f } else { nil } }
  var bytes: Data? { switch self { case .none: Data() case .text(let s): Data(s.utf8) case .hex(let s): Self.parseHex(s) case .omitted, .file, .pending: nil } }
  func converted(to m: ComposeBodyMode) -> CmpBody? {
    if mode == m { return self }
    if m == .file { return nil }
    if m == .none { return CmpBody.none }
    if mode == nil || mode == .file { return m == .text ? .text("") : .hex("") }
    guard let b = bytes else { return nil }
    if m == .hex { return .hex(Self.hexText(b)) }
    let s = String(decoding: b, as: UTF8.self)
    return Data(s.utf8) == b ? .text(s) : nil
  }
  static func parseHex(_ t: String) -> Data? {
    var d = Data(), hi: UInt8?
    for b in t.utf8 where ![32, 9, 10, 13].contains(b) {
      guard let n = hexNibble(b) else { return nil }
      if let f = hi { (hi, _) = (nil, d.append(f << 4 | n)) } else { hi = n }
    }
    return hi == nil ? d : nil
  }
  static func hexText(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined(separator: " ") }
}
struct ComposeDraftPolicy: Equatable {
  static let timeoutRange = 1...600
  var applyRules = false, timeoutSeconds = 60, http1Only = false
}
struct ComposeDraftIssue: Hashable {
  enum Code: String, CaseIterable, Error {
    case unsupportedScheme, invalidURL, userinfoNotAllowed, invalidPercentEncoding, invalidMethod, connectNotAllowed
    case invalidHeaderName, invalidHeaderValue, headersTooLarge, upgradeNotSupported
    case invalidHex, bodyOmitted, bodyImporting, timeoutOutOfRange, missingContentType, bodyNotJSON, hostHeaderMismatch
    var severity: Severity { self == .missingContentType || self == .bodyNotJSON || self == .hostHeaderMismatch ? .warning : .error }
    var localizationKey: String { "compose.issue.\(rawValue)" }
  }
  enum Field: Hashable { case method, url, headers, body, policy, header(UUID) }
  enum Severity { case error, warning }
  let code: Code, field: Field
  var severity: Severity { code.severity }
  var localizedDescription: String { tr(code.localizationKey) }
}
struct EditableQuery: Equatable {
  struct Row: Identifiable, Equatable {
    let id: UUID
    var name, rawName: String, value, rawValue: String?, oName: (String, String), oVal: (String, String)?
    var raw: String { rawName + (rawValue.map { "=" + $0 } ?? "") }
    init(id: UUID, raw: String) {
      let (rn, rv) = raw.firstIndex(of: "=").map { (String(raw[..<$0]), Optional(String(raw[raw.index(after: $0)...]))) } ?? (raw, nil)
      let (n, v) = (rn.removingPercentEncoding ?? rn, rv.map { $0.removingPercentEncoding ?? $0 })
      (self.id, name, rawName, value, rawValue, oName, oVal) = (id, n, rn, v, rv, (n, rn), v.flatMap { x in rv.map { (x, $0) } })
    }
    init(id: UUID, name: String, value: String?) {
      let rn = pctEnc(name, qKept), (v, rv) = value == nil && !rn.isEmpty ? (nil, nil) : (value ?? "", pctEnc(value ?? "", qKept))
      (self.id, self.name, rawName, self.value, rawValue, oName, oVal) = (id, name, rn, v, rv, (name, rn), v.flatMap { x in rv.map { (x, $0) } })
    }
    static func == (l: Row, r: Row) -> Bool { l.id == r.id && l.name == r.name && l.value == r.value && l.rawName == r.rawName && l.rawValue == r.rawValue }
  }
  var segs: [Row]
  var rows: [Row] { segs.filter { !$0.raw.isEmpty } }
  var rawValue: String { segs.map(\.raw).joined(separator: "&") }
  init(raw: String, reusing prev: [Row] = []) {
    var ids = prev.map(\.id).makeIterator()
    segs = raw.isEmpty ? [] : raw.split(separator: "&", omittingEmptySubsequences: false).map { $0.isEmpty ? Row(id: UUID(), raw: "") : Row(id: ids.next() ?? UUID(), raw: String($0)) }
  }
  mutating func setName(_ id: UUID, _ n: String) { edit(id) { ($0.rawName, $0.name) = (Self.reencode(n, $0.name, $0.rawName, $0.oName), n) } }
  mutating func setValue(_ id: UUID, _ val: String?) {
    edit(id) { r in
      r.rawValue = val.map { v in r.value.flatMap { s in r.rawValue.map { Self.reencode(v, s, $0, r.oVal) } } ?? (r.oVal?.0 == v ? r.oVal!.1 : pctEnc(v, qKept)) }
      r.value = val
    }
  }
  mutating func appendRow(name: String, value: String?) -> UUID {
    let r = Row(id: UUID(), name: name, value: value)
    if let i = segs.indices.last, segs[i].raw.isEmpty { segs[i] = r } else { segs.append(r) }
    return r.id
  }
  mutating func removeRow(_ id: UUID) { segs.removeAll { $0.id == id && !$0.raw.isEmpty } }
  mutating func edit(_ id: UUID, _ f: (inout Row) -> Void) {
    guard let i = segs.firstIndex(where: { $0.id == id && !$0.raw.isEmpty }) else { return }
    f(&segs[i])
    if segs[i].raw.isEmpty { (segs[i].rawValue, segs[i].value) = ("", "") }
  }
  static func reencode(_ text: String, _ shown: String, _ raw: String, _ orig: (String, String)?) -> String {
    if let orig, orig.0 == text { return orig.1 }
    guard let u = units(of: raw), u.map(\.0) == Array(shown.unicodeScalars) else { return pctEnc(text, qKept) }
    let t = Array(text.unicodeScalars)
    var (pre, suf) = (0, 0)
    while pre < u.count, pre < t.count, u[pre].0 == t[pre] { pre += 1 }
    while suf < u.count - pre, suf < t.count - pre, u[u.count - 1 - suf].0 == t[t.count - 1 - suf] { suf += 1 }
    return u[..<pre].map(\.1).joined() + pctEnc(String(String.UnicodeScalarView(t[pre..<(t.count - suf)])), qKept) + u[(u.count - suf)...].map(\.1).joined()
  }
  static func units(of raw: String) -> [(Unicode.Scalar, String)]? {
    guard let dec = raw.removingPercentEncoding else { return raw.unicodeScalars.map { ($0, String($0)) } }
    var bs: [(UInt8, String)] = [], i = 0, out: [(Unicode.Scalar, String)] = [], s = 0
    let src = Array(raw.utf8)
    while i < src.count {
      if src[i] == 37, i + 2 < src.count, let hi = hexNibble(src[i + 1]), let lo = hexNibble(src[i + 2]) {
        bs.append((hi << 4 | lo, String(decoding: src[i...(i + 2)], as: UTF8.self)))
        i += 3
      } else {
        bs.append((src[i], ""))
        i += 1
      }
    }
    for sc in dec.unicodeScalars {
      let u8 = Array(String(sc).utf8)
      guard s + u8.count <= bs.count, u8 == bs[s..<(s + u8.count)].map(\.0) else { return nil }
      let p = bs[s..<(s + u8.count)]
      if p.allSatisfy({ $0.1.isEmpty }) { out.append((sc, String(sc))) }
      else if p.allSatisfy({ !$0.1.isEmpty }) { out.append((sc, p.map(\.1).joined())) }
      else { return nil }
      s += u8.count
    }
    return s == bs.count ? out : nil
  }
  static func encode(_ s: String) -> String { pctEnc(s, qKept) }
}
struct ComposeDraft: Equatable {
  let id: UUID
  var sourceFlowID: Int?, method: String
  private(set) var url: String, query: EditableQuery
  var headers: [HdrRow], body: CmpBody, policy: ComposeDraftPolicy
  init(id: UUID = UUID(), sourceFlowID: Int? = nil, method: String = "GET", url: String = "", headers: [HdrRow] = [], body: CmpBody = .none, policy: ComposeDraftPolicy = .init()) {
    (self.id, self.sourceFlowID, self.method, self.url, self.headers, self.body, self.policy) = (id, sourceFlowID, method, url, headers, body, policy)
    query = EditableQuery(raw: String(splitURL(url).q ?? ""))
  }
  init(from flow: Flow, variant: ComposeRequestVariant = .original) {
    let (t, h, b): (MsgTarget, [HdrField], HTTPBound)
    if variant == .effective, let up = flow.messages[.upstreamRequest], let ut = up.target { (t, h, b) = (ut, Self.strippingTransport(up.headers, target: ut), .upstreamRequest) }
    else {
      let o = Self.originalRequest(of: flow)
      (t, h, b) = (o.0, o.1, .downstreamRequest)
    }
    self.init(sourceFlowID: flow.id, method: t.method, url: BreakpointURL.display(t), headers: h.rows, body: Self.capturedBody(of: flow, boundary: b))
  }
  static func originalRequest(of f: Flow) -> (MsgTarget, [HdrField]) {
    let o = f.messages[.downstreamRequest]
    return (o?.target ?? .init(scheme: f.scheme, host: f.host, port: f.port, method: f.method, pathAndQuery: f.path), o?.headers ?? f.requestHeaders)
  }
  static let transport: Set<String> = ["content-length", "transfer-encoding", "connection", "keep-alive", "proxy-connection"]
  static func strippingTransport(_ hs: [HdrField], target t: MsgTarget) -> [HdrField] {
    hs.filter { f in
      let n = f.name.low
      return !transport.contains(n) && (n != "host" || !HTTPAuthority.accepts(hostHeader: f.value, scheme: t.scheme, host: t.host, port: t.port))
    }
  }
  func hasSameContent(as o: Self) -> Bool {
    method == o.method && url == o.url && body == o.body && policy == o.policy && headers.map { [$0.name, $0.value] } == o.headers.map { [$0.name, $0.value] }
  }
  mutating func setURL(_ text: String) { (url, query) = (text, EditableQuery(raw: String(splitURL(text).q ?? ""), reusing: query.rows)) }
  mutating func setQueryName(_ id: UUID, _ n: String) { editQ { $0.setName(id, n) } }
  mutating func setQueryValue(_ id: UUID, _ v: String?) { editQ { $0.setValue(id, v) } }
  @discardableResult mutating func appendQueryRow(name: String, value: String?) -> UUID { editQ { $0.appendRow(name: name, value: value) } }
  mutating func removeQueryRow(_ id: UUID) { (query.removeRow(id), rebuildURL(keepQ: !query.rawValue.isEmpty)).1 }
  mutating func editQ<T>(_ f: (inout EditableQuery) -> T) -> T {
    let o = f(&query)
    rebuildURL(keepQ: true)
    return o
  }
  mutating func rebuildURL(keepQ: Bool) {
    let (p, r) = (splitURL(url), query.rawValue)
    url = String(p.b) + (keepQ || !r.isEmpty ? "?" + r : "") + String(p.f ?? "")
  }
  func canSwitchBody(to m: ComposeBodyMode) -> Bool { body.converted(to: m) != nil }
  @discardableResult mutating func switchBody(to m: ComposeBodyMode) -> Bool {
    guard let c = body.converted(to: m) else { return false }
    body = c
    return true
  }
  typealias Wire = (sc: String, h: String, pq: String, port: Int, url: String)
  static func parseWire(_ s: String) -> Result<Wire, CmpIss.Code> {
    guard let sep = s.range(of: "://"), ["http", "https"].contains(s[..<sep.lowerBound].lowercased()) else { return .failure(.unsupportedScheme) }
    let sc = String(s[..<sep.lowerBound]), rest = s[sep.upperBound...], end = rest.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" } ?? rest.endIndex, auth = rest[..<end]
    if auth.contains("@") { return .failure(.userinfoNotAllowed) }
    guard let (h, port) = HTTPAuthority.parse(auth, defaultPort: HTTPAuthority.defaultPort(scheme: sc), strictPort: true) else { return .failure(.invalidURL) }
    let p = splitURL(String(rest[end...])), target = (p.b.isEmpty ? "/" : String(p.b)) + (p.q.map { "?" + $0 } ?? ""), b = Array(target.utf8)
    var i = 0
    while i < b.count {
      if b[i] == 37 {
        guard i + 2 < b.count, hexNibble(b[i + 1]) != nil, hexNibble(b[i + 2]) != nil else { return .failure(.invalidPercentEncoding) }
        i += 3
      } else { i += 1 }
    }
    let pq = pctEnc(target, wireKept)
    return .success((sc, h, pq, port, sc + "://" + auth + pq))
  }
  func validate() -> [CmpIss] {
    var es: [CmpIss] = [], ws: [CmpIss] = []
    func err(_ c: CmpIss.Code, _ f: CmpIss.Field) { es.append(.init(code: c, field: f)) }
    func warn(_ c: CmpIss.Code, _ f: CmpIss.Field) { ws.append(.init(code: c, field: f)) }
    if !isTok(method) { err(.invalidMethod, .method) } else if method.uppercased() == "CONNECT" { err(.connectNotAllowed, .method) }
    let target = Self.parseWire(url)
    if case .failure(let c) = target { err(c, .url) }
    for r in headers {
      if !isTok(r.name) { err(.invalidHeaderName, .header(r.id)) } else if !isFVal(r.value) { err(.invalidHeaderValue, .header(r.id)) }
    }
    let fs = headers.fields
    if HTTPMutationValidator.isUpgradeCandidate(fs) { err(.upgradeNotSupported, .headers) }
    else if es.isEmpty, case .success(let w) = target {
      let unf = fs.filter { !["content-length", "transfer-encoding"].contains($0.name.low) }
      do { try HTTPMutationValidator.validate(head: .request(.init(scheme: w.sc, host: w.h, port: w.port, method: method, pathAndQuery: w.pq), headers: unf), body: .init(length: nil, complete: true, changed: false)) }
      catch let e as HTTPMutationError { es.append(Self.issue(for: e)) }
      catch { err(.invalidURL, .url) }
    }
    switch body { case .omitted: err(.bodyOmitted, .body) case .pending: err(.bodyImporting, .body) case .hex where body.bytes == nil: err(.invalidHex, .body) default: break }
    if !ComposeDraftPolicy.timeoutRange.contains(policy.timeoutSeconds) { err(.timeoutOutOfRange, .policy) }
    let ct = fs.value(for: "Content-Type")?.low
    if let b = body.bytes, !b.isEmpty {
      if ct == nil { warn(.missingContentType, .body) }
      else if ct!.contains("json"), case .text = body, (try? JSONSerialization.jsonObject(with: b, options: .fragmentsAllowed)) == nil { warn(.bodyNotJSON, .body) }
    } else if let f = body.file, f.size > 0, ct == nil { warn(.missingContentType, .body) }
    if case .success(let w) = target, let h = fs.value(for: "Host"), !HTTPAuthority.accepts(hostHeader: h, scheme: w.sc, host: w.h, port: w.port) { warn(.hostHeaderMismatch, .headers) }
    return es + ws
  }
  func outgoingRequest(id: UUID) -> CmpReq? {
    guard !validate().contains(where: { $0.severity == .error }), case .success(let w) = Self.parseWire(url) else { return nil }
    let a = body.file
    guard let b = a == nil ? body.bytes : Data() else { return nil }
    return .init(id: id, method: method, url: w.url, headers: headers.fields, body: b, sourceFlowID: sourceFlowID, applyRules: policy.applyRules, timeoutSeconds: policy.timeoutSeconds, http1Only: policy.http1Only, bodyAsset: a)
  }
  static func issue(for e: HTTPMutationError) -> CmpIss {
    let p: (CmpIss.Code, CmpIss.Field) = switch e.code {
    case .invalidMethod: (.invalidMethod, .method) case .connectNotAllowed: (.connectNotAllowed, .method)
    case .invalidScheme: (.unsupportedScheme, .url) case .userinfoNotAllowed: (.userinfoNotAllowed, .url) case .headerBlockTooLarge, .tooManyHeaderFields: (.headersTooLarge, .headers)
    case .invalidHeaderName, .protectedHeader: (.invalidHeaderName, .headers) case .invalidHeaderValue: (.invalidHeaderValue, .headers) default: (.invalidURL, .url)
    }
    return .init(code: p.0, field: p.1)
  }
  static func capturedBody(of f: Flow, boundary b: HTTPBound) -> CmpBody {
    let maxB = RLim().assetFileBytes
    let res = f.messages[b].map { ReplayEligibility.checkBoundary($0, limit: maxB) } ?? (b == .downstreamRequest ? ReplayEligibility.checkLegacy(f, limit: maxB) : .failure(.bodyIncomplete))
    switch res {
    case .failure(let r): return .omitted(.replay(r))
    case .success(let s?) where ReplayEligibility.isOnDisk(s.ref) || s.count > ReplayEligibility.inlineLimit: return .pending(.init(slice: s, displayName: "request-body.bin", size: Int64(s.count)))
    case .success: break
    }
    guard let d = try? (f.messages[b] != nil ? f.messages[b]?.body?.load() : f.requestBody?.load()) ?? Data() else { return .omitted(.unreadable) }
    if d.isEmpty { return .none }
    let t = String(decoding: d, as: UTF8.self)
    return Data(t.utf8) == d ? .text(t) : .hex(CmpBody.hexText(d))
  }
}
enum ComposeEntryBlock: Equatable {
  case tunnel, upgrade, body(ReplayBlockReason), noEffectiveRequest
  var localizationKey: String {
    switch self {
    case .tunnel: "compose.entry.blocked.tunnel" case .upgrade: "compose.entry.blocked.upgrade"
    case .body(let r): r.localizationKey case .noEffectiveRequest: "compose.entry.blocked.noEffective"
    }
  }
  var localizedDescription: String { tr(localizationKey) }
}
enum ComposeRequestVariant: String, CaseIterable { case original, effective }
enum ComposeEntry {
  static func edit(_ f: Flow, variant: ComposeRequestVariant = .original) -> ComposeEntryBlock? {
    if f.method == "CONNECT" || f.state == .tunnel { return .tunnel }
    if HTTPMutationValidator.isUpgradeCandidate(f.messages[.downstreamRequest]?.headers ?? f.requestHeaders) { return .upgrade }
    return variant == .effective && !effectiveAvailable(f) ? .noEffectiveRequest : nil
  }
  static func comparable(_ hs: [HdrField], _ t: MsgTarget) -> [[String]] {
    var out: [[String]] = [], ci: Int?
    for f in ComposeDraft.strippingTransport(hs, target: t) {
      let n = f.name.low
      if n == "te" || n == "upgrade" { continue }
      if n == "cookie", let i = ci { out[i][1] += "; " + f.value } else {
        if n == "cookie" { ci = out.count }
        out.append([n, f.value])
      }
    }
    return out
  }
  static func effectiveAvailable(_ f: Flow) -> Bool {
    guard let up = f.messages[.upstreamRequest], let ut = up.target else { return false }
    let (t, h) = ComposeDraft.originalRequest(of: f)
    return ut != t || comparable(h, t) != comparable(up.headers, ut) || up.observedBytes != (f.messages[.downstreamRequest]?.observedBytes ?? UInt64(max(0, f.bytesSent)))
  }
  static func replay(_ f: Flow) -> ComposeEntryBlock? { edit(f) ?? { if case .failure(let r) = ReplayEligibility.evaluate(flow: f) { .body(r) } else { nil } }() }
}
struct ComposeResultPresentation: Equatable, Identifiable {
  var id: UUID, flowID: Int?, response: CmpSnap?, isPartial: Bool, failureCode, failureMessage: String?, delivery: ComposeDeliveryState, elapsed: Duration?
  init(id: UUID, outcome o: ComposeOutcome, elapsed: Duration?) {
    (self.id, flowID, response, isPartial) = (id, o.flowID, o.response ?? o.partialResponse, o.response == nil && o.partialResponse != nil)
    (failureCode, failureMessage, delivery, self.elapsed) = (o.failure?.code, o.failure?.message, o.delivery, elapsed)
  }
  var partialNotice: String? { isPartial ? ctr("response.partial") : nil }
  var deliveryNotice: String? { failureMessage != nil && delivery == .unknown && response == nil ? ctr("response.deliveryUnknown") : nil }
}
@MainActor @Observable final class ComposeViewModel: Identifiable {
  enum Phase { case idle, sending, done, failed }
  struct IO {
    let client: any ComposeClient, files: (any ComposeBodyFiles)?, access: ScopedFileAccess, acq: BodyLeaseAcquirer?
    var task: Task<Void, Never>? = nil, owned: Set<UUID> = [], closed = false, sendID: UUID? = nil, base: ComposeDraft
  }
  let id = UUID()
  var draft: ComposeDraft
  private(set) var phase: Phase = .idle
  private(set) var result: ComposeResultPresentation?
  private(set) var notice: String?
  private(set) var fileError: String?
  private(set) var isImportingFile = false
  private(set) var importProgress: (done: Int64, total: Int64)?
  var editedURL = false
  var triedSend = false
  @ObservationIgnored var io: IO
  init(draft: ComposeDraft, client: any ComposeClient, files: (any ComposeBodyFiles)? = nil, access: ScopedFileAccess = .securityScoped, acquireBody: BodyLeaseAcquirer? = nil) {
    (self.draft, io) = (draft, .init(client: client, files: files, access: access, acq: acquireBody, base: draft))
  }
  var importProgressText: String? { importProgress.map { ctr("body.importing", Formatting.size(Int(clamping: $0.done)), Formatting.size(Int(clamping: $0.total))) } }
  var issues: [CmpIss] { draft.validate() }
  var shownIssues: [CmpIss] { (!editedURL && !triedSend && draft.url.isEmpty) ? issues.filter { $0.field != .url } : issues }
  var isSending: Bool { phase == .sending }
  var canSend: Bool { phase != .sending && !issues.contains { $0.severity == .error } }
  var isSendEnabled: Bool { phase != .sending && (canSend || !shownIssues.contains { $0.severity == .error }) }
  var closeAssessment: ComposeCloseAssessment { .init(isDirty: !draft.hasSameContent(as: io.base), isInFlight: phase == .sending || io.task != nil || isImportingFile) }
  func setURL(_ t: String) { (editedURL, draft.setURL(t)).1 }
  func send() async {
    guard phase != .sending, !io.closed else { return }
    triedSend = true
    guard let req = draft.outgoingRequest(id: UUID()) else { return }
    (io.base, notice, io.sendID, phase) = (draft, nil, req.id, .sending)
    let t0 = ContinuousClock.now, out = await io.client.send(req)
    guard io.sendID == req.id else { return }
    (io.sendID, result, phase) = (nil, .init(id: req.id, outcome: out, elapsed: t0.duration(to: .now)), out.failure == nil ? .done : .failed)
  }
  func replayOnOpen() async {
    guard isSafeReplay(draft.method) else { return (notice = ctr("replay.held", draft.method)) }
    guard canSend else { return (notice = ctr("replay.notSent")) }
    await send()
  }
  func cancel() { io.sendID.map(io.client.cancel) }
  func cancelImport() { io.task?.cancel() }
  func attachFile(_ u: URL) async {
    guard !io.closed, !isImportingFile else { return }
    fileError = nil
    guard let fs = io.files else { return (fileError = ctr("body.file.noFiles")) }
    isImportingFile = true
    let imp = try? await io.access.withAccess(to: u) { try await fs.importFile(u, displayName: u.lastPathComponent) }
    isImportingFile = false
    guard let imp else { return (fileError = ctr("body.file.importFailed")) }
    guard !io.closed else { return await fs.discard([imp.assetID]) }
    let stale = io.owned
    (io.owned, draft.body) = ([imp.assetID], .file(imp))
    io.task?.cancel()
    if !stale.isEmpty { await fs.discard(stale) }
  }
  func removeFile() async {
    guard draft.body.file != nil else { return }
    (draft.body, fileError) = (.none, nil)
    await discardOwned()
  }
  func close() async {
    io.closed = true
    io.task?.cancel()
    await io.task?.value
    await discardOwned()
  }
  func importCapturedBody() async {
    guard !io.closed, io.task == nil, case .pending(let cap) = draft.body else { return }
    let t = Task { await self.runImport(cap) }
    io.task = t
    await t.value
    io.task = nil
  }
  func runImport(_ cap: CapturedBodyImport) async {
    importProgress = (0, cap.size)
    defer { importProgress = nil }
    var imp: ComposeBodyFile?
    if let fs = io.files, let acq = io.acq, let l = try? acq(cap.slice.ref) {
      let (base, chunk, total) = (cap.slice.offset, HTTPBodyReadLease.maxReadBytes, cap.size)
      imp = try? await fs.importStream(expectedSize: total, displayName: cap.displayName) { off, maxB in
        await MainActor.run { self.importProgress = (off, total) }
        return try await l.read(offset: base + Int(off), maxBytes: min(maxB, chunk))
      }
      l.cancel()
    }
    func arrive(_ b: CmpBody) {
      draft.body = b
      if io.base.body == .pending(cap) { io.base.body = b }
    }
    guard let imp, let fs = io.files else { return draft.body == .pending(cap) ? arrive(.omitted(.importFailed)) : () }
    guard !io.closed, draft.body == .pending(cap), !Task.isCancelled else {
      await fs.discard([imp.assetID])
      if !io.closed, draft.body == .pending(cap) { arrive(.omitted(.importFailed)) }
      return
    }
    io.owned.insert(imp.assetID)
    arrive(.file(imp))
  }
  func discardOwned() async {
    let owned = io.owned
    io.owned = []
    if !owned.isEmpty, let fs = io.files { await fs.discard(owned) }
  }
}
@MainActor @Observable final class ComposeWorkspaceModel {
  enum CloseChoice { case saveDraft, discard, cancel }
  struct Parked: Identifiable { let id: UUID, model: ComposeViewModel, parkedAt: Date }
  struct Env {
    var closing: Set<UUID> = []
    let make: @MainActor (ComposeDraft) -> ComposeViewModel, now: () -> Date
  }
  static let maxParked = 20
  private(set) var tabs: [ComposeViewModel] = []
  var selectedID: UUID?
  private(set) var parked: [Parked] = []
  private(set) var pendingClose: UUID?
  @ObservationIgnored var env: Env
  init(make: @escaping @MainActor (ComposeDraft) -> ComposeViewModel, now: @escaping () -> Date = Date.init) { env = .init(make: make, now: now) }
  var selected: ComposeViewModel? { selectedID.flatMap(tabs.byID) }
  @discardableResult func open(_ d: ComposeDraft) -> ComposeViewModel {
    let m = env.make(d)
    tabs.append(m)
    selectedID = m.id
    return m
  }
  @discardableResult func newBlankTab() -> ComposeViewModel { open(ComposeDraft()) }
  func cancelPendingClose() { pendingClose = nil }
  func requestClose(_ id: UUID) async {
    guard pendingClose == nil, !env.closing.contains(id), let m = tabs.byID(id) else { return }
    guard m.closeAssessment == .none else { return (pendingClose = id) }
    env.closing.insert(id)
    await m.close()
    removeTab(id)
    env.closing.remove(id)
  }
  func resolveClose(_ c: CloseChoice) async {
    guard let id = pendingClose else { return }
    pendingClose = nil
    guard c != .cancel, let m = tabs.byID(id) else { return }
    m.cancel()
    if c == .saveDraft {
      removeTab(id)
      parked.insert(.init(id: m.id, model: m, parkedAt: env.now()), at: 0)
      if parked.count > Self.maxParked { await parked.removeLast().model.close() }
    } else {
      await m.close()
      removeTab(id)
    }
  }
  func reopen(_ id: UUID) {
    guard let i = parked.idx(id) else { return }
    let e = parked.remove(at: i)
    tabs.append(e.model)
    selectedID = e.model.id
  }
  func discardParked(_ id: UUID) async { if let i = parked.idx(id) { await parked.remove(at: i).model.close() } }
  static func title(of m: ComposeViewModel) -> String {
    guard let h = URLComponents(string: m.draft.url)?.host, !h.isEmpty else { return ctr("page.untitled") }
    return ctr("tab.title", m.draft.method, h)
  }
  func removeTab(_ id: UUID) {
    guard let i = tabs.idx(id) else { return }
    tabs.remove(at: i)
    if selectedID == id { selectedID = i < tabs.count ? tabs[i].id : tabs.last?.id }
  }
}
struct RepeatOptions: Equatable {
  static let countRange = 1...1000, concurrencyRange = 1...10, intervalMillisecondsRange = 0...60_000
  var count = 10, concurrency = 1, intervalMilliseconds = 0, applyRules = false
  var isValid: Bool { Self.countRange.contains(count) && Self.concurrencyRange.contains(concurrency) && Self.intervalMillisecondsRange.contains(intervalMilliseconds) }
  func clamped() -> RepOpts { .init(count: min(max(count, 1), 1000), concurrency: min(max(concurrency, 1), 10), intervalMilliseconds: min(max(intervalMilliseconds, 0), 60_000), applyRules: applyRules) }
}
enum RepeatField: CaseIterable {
  case count, concurrency, interval
  var range: ClosedRange<Int> { self == .count ? RepOpts.countRange : self == .concurrency ? RepOpts.concurrencyRange : RepOpts.intervalMillisecondsRange }
  var keyPath: WritableKeyPath<RepOpts, Int> { self == .count ? \.count : self == .concurrency ? \.concurrency : \.intervalMilliseconds }
}
enum RepeatFieldIssue: Equatable { case notANumber, outOfRange(ClosedRange<Int>) }
struct RepeatProgress: Equatable {
  var total = 0, started = 0, succeeded = 0, failed = 0, cancelled = 0
  var finished: Int { succeeded + failed + cancelled }
}
struct RepeatFailure: Equatable { var index: Int, code, message: String }
@MainActor @Observable final class RepeatRunModel {
  enum Phase { case ready, running, finished, cancelled }
  struct Run {
    let client: any ComposeClient, sleep: @Sendable (Duration) async throws -> Void
    var next = 1, inFlight: Set<UUID> = [], cancelled = false, task: Task<Void, Never>? = nil
  }
  static let failureLimit = 20, invalidDraftCode = "repeat.invalidDraft"
  let runID: UUID
  var confirmedUnsafe = false
  private(set) var phase = Phase.ready
  private(set) var progress = RepeatProgress()
  private(set) var failures: [RepeatFailure] = []
  private(set) var flowIDs: [Int] = []
  var stored: RepOpts
  var texts: [RepeatField: String] = [:]
  @ObservationIgnored let draft: ComposeDraft
  @ObservationIgnored var run: Run
  init(draft: ComposeDraft, client: any ComposeClient, options: RepOpts = .init(), runID: UUID = UUID(), sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
    (self.draft, stored, self.runID, run) = (draft, options, runID, .init(client: client, sleep: sleep))
    syncTexts()
  }
  var options: RepOpts {
    get { stored }
    set {
      guard phase == .ready else { return }
      if newValue.count != stored.count { confirmedUnsafe = false }
      let ch = RepeatField.allCases.contains { newValue[keyPath: $0.keyPath] != stored[keyPath: $0.keyPath] }
      stored = newValue
      if ch { syncTexts() }
    }
  }
  func text(of f: RepeatField) -> String { texts[f] ?? "" }
  func setText(_ t: String, of f: RepeatField) {
    guard phase == .ready else { return }
    texts[f] = t
    guard let v = Self.parse(t) else { return }
    if f == .count, v != stored.count { confirmedUnsafe = false }
    stored[keyPath: f.keyPath] = v
  }
  func issue(of f: RepeatField) -> RepeatFieldIssue? {
    guard let v = Self.parse(text(of: f)) else { return .notANumber }
    return f.range.contains(v) ? nil : .outOfRange(f.range)
  }
  func message(of f: RepeatField) -> String? {
    switch issue(of: f) { case nil: nil case .notANumber?: tr("repeat.sheet.error.notNumber") case .outOfRange(let r)?: tr("repeat.sheet.error.range", r.lowerBound, r.upperBound) }
  }
  var requiresConfirmation: Bool { !isSafeReplay(draft.method) }
  var canStart: Bool { phase == .ready && RepeatField.allCases.allSatisfy { issue(of: $0) == nil } && stored.isValid && (!requiresConfirmation || confirmedUnsafe) }
  static func parse(_ s: String) -> Int? {
    let t = s.trimmed
    return !t.isEmpty && t.allSatisfy({ ($0.isASCII && $0.isNumber) || $0 == "-" || $0 == "+" }) ? Int(t) : nil
  }
  func syncTexts() { texts = Dictionary(uniqueKeysWithValues: RepeatField.allCases.map { ($0, "\(stored[keyPath: $0.keyPath])") }) }
  func start() async {
    guard canStart else { return }
    let opts = stored
    (phase, progress) = (.running, .init(total: opts.count))
    guard let tpl = draft.outgoingRequest(id: UUID()) else {
      return ((failures, phase) = ([.init(index: 0, code: Self.invalidDraftCode, message: tr("repeat.failure.invalidDraft"))], .finished))
    }
    let t = Task { @MainActor in await withTaskGroup(of: Void.self) { g in for _ in 0..<min(opts.concurrency, opts.count) { g.addTask { await self.runLane(opts, tpl) } } } }
    run.task = t
    await withTaskCancellationHandler { await t.value } onCancel: { Task { @MainActor in self.cancel() } }
    run.task = nil
    phase = run.cancelled && (progress.started < progress.total || progress.cancelled > 0) ? .cancelled : .finished
  }
  func cancel() {
    guard phase == .running, !run.cancelled else { return }
    run.cancelled = true
    run.inFlight.forEach(run.client.cancel)
    run.task?.cancel()
  }
  func runLane(_ o: RepOpts, _ tpl: CmpReq) async {
    while !run.cancelled, run.next <= o.count {
      let idx = run.next
      run.next += 1
      var req = tpl
      (req.id, req.applyRules, req.repeatTag) = (UUID(), o.applyRules, .init(runID: runID, index: idx, total: o.count))
      progress.started += 1
      run.inFlight.insert(req.id)
      let out = await run.client.send(req)
      run.inFlight.remove(req.id)
      if let fid = out.flowID { flowIDs.append(fid) }
      if let f = out.failure {
        if f.isCancellation { progress.cancelled += 1 } else {
          progress.failed += 1
          if failures.count < Self.failureLimit { failures.append(.init(index: idx, code: f.code, message: f.message)) }
        }
      } else { progress.succeeded += 1 }
      guard o.intervalMilliseconds > 0, !run.cancelled, run.next <= o.count else { continue }
      if (try? await run.sleep(.milliseconds(o.intervalMilliseconds))) == nil { return }
    }
  }
}
