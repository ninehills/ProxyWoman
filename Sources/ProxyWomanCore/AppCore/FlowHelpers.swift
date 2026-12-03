import Foundation
import Localization
import os

struct FlowAnnotationCommands {
  let store: FlowStore
  func mark(_ p: MarkPreset, flowID id: Int) { _ = markCustom(hex: p.lightHex, flowID: id) }
  @discardableResult func markCustom(hex: String, flowID id: Int) -> Bool {
    guard let m = FlowMark(background: hex, source: .manual) else { return false }
    store.setManualMark(m, for: id)
    return true
  }
  func clearMark(flowID id: Int) { store.setManualMark(nil, for: id) }
  func setComment(_ text: String?, flowID id: Int) { store.setComment(text, for: id) }
}
enum FlowAnnotationPresentation {
  static func colourName(forHex hex: String) -> String { tr(MarkPalette.preset(forHex: hex)?.localizationKey ?? "mark.color.custom") }
  static func markLine(_ m: FlowMark) -> String { tr("flowAnnotation.mark.line", m.text ?? colourName(forHex: m.background)) }
  static func markSourceLine(_ m: FlowMark) -> String {
    switch m.source {
    case .rule(_, let n): tr("flowAnnotation.mark.sourceRule", n) case .manual: tr("flowAnnotation.mark.sourceManual")
    case .execute(_, _, let n): tr("flowAnnotation.mark.sourceExecute", n)
    }
  }
  static func commentLine(_ c: String) -> String { tr("flowAnnotation.comment.line", c) }
  static func tooltip(for f: Flow) -> String? {
    let ls = (f.displayMark.map { [markLine($0), markSourceLine($0)] } ?? []) + (f.comment.map { [commentLine($0)] } ?? [])
    return ls.isEmpty ? nil : ls.joined(separator: "\n")
  }
}
struct FlowDiagnostics: Equatable {
  let failure, note: String?, incompleteBoundaries: [HTTPBound], provenanceKnown: Bool
  init(flow f: Flow) {
    failure = if case .failed(let r) = f.state { r } else { nil }
    provenanceKnown = f.provenance.isKnown
    incompleteBoundaries = HTTPBound.allCases.filter { f.messages[$0].map { [.partiallySent, .failed].contains($0.transferState) || [.truncated, .incomplete, .unavailable].contains($0.bodyState) } ?? false }
    let t = f.note?.trimmedLines
    note = t?.isEmpty == false && t != failure?.trimmedLines ? t : nil
  }
}
enum SSLIndicator {
  case none, decrypted, tunnel
  var symbolName: String? { self == .decrypted ? "lock.open" : self == .tunnel ? "lock" : nil }
}
enum FlowIndicators {
  static func dotTone(of f: Flow) -> BadgeTone { switch f.state { case .completed: .success case .inProgress: .pending case .failed: .failure case .tunnel: .neutral } }
  static func appName(of f: Flow) -> String { f.client?.name ?? f.provenance.tools.repeatRun.map { tr("repeat.flow.appName", $0.index) } ?? (f.provenance.isCompose ? tr("compose.flow.appName") : "") }
  static func appSymbolName(of f: Flow) -> String? { f.client != nil ? nil : f.provenance.isRepeat ? "repeat" : f.provenance.isCompose ? "paperplane" : nil }
  static func ssl(of f: Flow) -> SSLIndicator { f.method == "CONNECT" ? .tunnel : f.scheme == "https" ? .decrypted : .none }
}
enum FlowTableLayout { static func urlWidth(viewport v: Double, fixedColumns f: Double, spacing s: Double) -> Double { max(120, floor(v - f - s)) } }
enum Formatting {
  struct TimeKey: Hashable { var u24, full: Bool, tz: TimeZone, loc: Locale }
  static let timeCache = OSAllocatedUnfairLock(uncheckedState: [TimeKey: DateFormatter]())
  static let sizeBox = OSAllocatedUnfairLock<ByteCountFormatter>(uncheckedState: {
    let f = ByteCountFormatter()
    (f.countStyle, f.isAdaptive) = (.memory, false)
    return f
  }())
  static func time(_ d: Date, use24Hour u24: Bool, full: Bool, timeZone tz: TimeZone = .current, locale loc: Locale = L10n.locale) -> String {
    let k = TimeKey(u24: u24, full: full, tz: tz, loc: loc)
    return timeCache.withLockUnchecked { cache in
      let f = cache[k] ?? {
        let df = DateFormatter()
        (df.locale, df.calendar, df.timeZone) = (loc, Calendar(identifier: .gregorian), tz)
        df.dateFormat = (full ? "yyyy-MM-dd " : "") + (u24 ? "HH:mm:ss.SSS" : "h:mm:ss.SSS a") + (full ? " xxx" : "")
        cache[k] = df
        return df
      }()
      return f.string(from: d)
    }
  }
  static func size(_ bytes: Int?) -> String { bytes.flatMap { n in n > 0 ? sizeBox.withLockUnchecked { $0.string(fromByteCount: Int64(n)) } : nil } ?? "–" }
  static func rate(_ bps: Double, locale loc: Locale = L10n.locale) -> String {
    let kb = max(bps, 0) / 1024, rnd: (Double) -> Double = { $0 < 10 ? ($0 * 10).rounded() / 10 : $0.rounded() }
    let fmt: (Double) -> String = {
      let r = rnd($0)
      return r == r.rounded() ? String(Int(r)) : String(format: "%.1f", locale: loc, r)
    }
    return rnd(kb) < 1024 ? fmt(kb) + " KB/s" : fmt(kb / 1024) + " MB/s"
  }
  static func duration(_ s: TimeInterval?, locale loc: Locale = L10n.locale) -> String { s.map { $0 < 1 ? "\(Int(($0 * 1000).rounded())) ms" : String(format: "%.2f s", locale: loc, $0) } ?? "–" }
  static func certificateDate(_ d: Date, timeZone tz: TimeZone = .current, locale loc: Locale = L10n.locale) -> String {
    let f = DateFormatter()
    (f.locale, f.calendar, f.timeZone) = (loc, Calendar(identifier: .gregorian), tz)
    f.setLocalizedDateFormatFromTemplate("yyyyMMMMdEEEE HHmmss ZZZZZ")
    return f.string(from: d)
  }
  static func selectedRows(selected s: Int, total t: Int) -> String { tr("statusBar.selectedRows", s, t) }
  static func moreFilters(_ c: Int) -> String { tr("quickFilterBar.moreFiltersCount", c) }
  static func deletionLimits(maxFlows mf: Int, maxSpilledBytes ms: Int) -> String {
    tr("advancedPane.deletionLimits", mf, mf.formatted(.number.locale(L10n.locale)), ms, ByteCountFormatter.string(fromByteCount: Int64(ms), countStyle: .binary))
  }
}
enum HTTPTransportPresentation {
  static func summary(_ t: HTTPTransportMetadata) -> String { tr("httpTransport.summary", leg(t.downstreamRequest, t.downstreamResponse, t.downstreamStreamID), leg(t.upstreamRequest, t.upstreamResponse, t.upstreamStreamID)) }
  static func capabilityDescription() -> String { tr("httpTransport.capabilityDescription") }
  static func leg(_ rq: HTTPWireVersion?, _ rs: HTTPWireVersion?, _ sid: Int?) -> String {
    let u = tr("httpTransport.unknown"), b = rq == rs ? (rq?.rawValue ?? u) : tr("httpTransport.requestResponse", rq?.rawValue ?? u, rs?.rawValue ?? u)
    return b + (sid.map { tr("httpTransport.stream", String($0)) } ?? "")
  }
}
enum QuickFilterChip: CaseIterable {
  case all, http, https, websocket, json, form, xml, javascript, css, graphql, document, media, other
  static let titles: [Self: String] = [.http: "HTTP", .https: "HTTPS", .websocket: "WebSocket", .json: "JSON", .xml: "XML", .javascript: "JS", .css: "CSS", .graphql: "GraphQL"]
  static let kinds: [Self: Set<ContentKind>] = [
    .json: [.json], .form: [.form], .xml: [.xml], .javascript: [.javascript], .css: [.css], .graphql: [.graphql], .document: [.html], .media: [.image, .font, .media], .other: [.text, .other],
  ]
  var title: String { self == .all ? tr("common.all") : Self.titles[self] ?? tr("quickFilter.\(self)") }
  var flowProtocol: FlowProtocol? { self == .http ? .http : self == .https ? .https : self == .websocket ? .websocket : nil }
  var contentKinds: Set<ContentKind> { Self.kinds[self] ?? [] }
}
enum QuickFilter {
  static func moreFilterCount(_ f: FlowFilter) -> Int { f.methods.count + f.statusClasses.count + (f.hasMark ? 1 : 0) + (f.rulesModified ? 1 : 0) + (f.commentContains.isEmpty ? 0 : 1) }
  static func showRuleMatches(ids: [Int], in f: inout FlowFilter) { f.ids = Set(ids) }
  static func clearRuleMatches(_ f: inout FlowFilter) { f.ids = nil }
  static func ruleMatchesTitle(_ f: FlowFilter) -> String? { f.ids.map { tr("quickFilterBar.ruleMatches", $0.count) } }
  static func clearAnnotationFilters(_ f: inout FlowFilter) { (f.hasMark, f.rulesModified, f.commentContains) = (false, false, "") }
  static func apply(_ sel: Set<QuickFilterChip>, to f: inout FlowFilter) {
    (f.protocols, f.contentKinds) = sel.contains(.all) ? ([], []) : (Set(sel.compactMap(\.flowProtocol)), sel.reduce(into: []) { $0.formUnion($1.contentKinds) })
  }
  static func toggling(_ chip: QuickFilterChip, in sel: Set<QuickFilterChip>) -> Set<QuickFilterChip> {
    guard chip != .all else { return [.all] }
    var r = sel.subtracting([.all])
    if r.remove(chip) == nil { r.insert(chip) }
    return r.isEmpty ? [.all] : r
  }
  static func selection(from f: FlowFilter) -> Set<QuickFilterChip> {
    f.protocols.isEmpty && f.contentKinds.isEmpty ? [.all] : Set(QuickFilterChip.allCases.filter {
      $0.flowProtocol.map(f.protocols.contains) ?? (!$0.contentKinds.isEmpty && $0.contentKinds.isSubset(of: f.contentKinds))
    })
  }
}
enum RawMessage {
  static let textLimit = 2 * 1024 * 1024
  static func rm(_ k: String) -> String { tr("rawMessage.\(k)") }
  static func request(_ f: Flow, boundary b: HTTPBound? = nil) -> String {
    if let b {
      guard let s = f.messages[b], let t = s.target else { return rm("boundaryUnavailable") }
      return render(s, "\(t.method) \(t.pathAndQuery) \(s.wireVersion?.rawValue ?? "HTTP/?")")
    }
    return fmt("\(f.method) \(f.path) \(f.transport.downstreamRequest?.rawValue ?? "HTTP/?")", f.requestHeaders,
      f.requestBody.map { b in (b.size, { try b.load(maxBytes: $0) }) }, f.requestBodyTruncated ? rm("captureTruncated") : nil, f.transport.downstreamRequest, f.requestTrailers)
  }
  static func response(_ f: Flow, boundary b: HTTPBound? = nil) -> String {
    if let b {
      guard let s = f.messages[b], let st = s.status else { return rm("boundaryUnavailable") }
      return render(s, "\(s.wireVersion?.rawValue ?? "HTTP/?") \(st)\(s.reason?.nilIfEmpty.map { " " + $0 } ?? "")")
    }
    guard let st = f.statusCode else { return rm("responsePending") }
    return fmt("\(f.transport.upstreamResponse?.rawValue ?? "HTTP/?") \(st)\(f.statusReason?.nilIfEmpty.map { " " + $0 } ?? "")", f.responseHeaders,
      f.responseBody.map { b in (b.size, { try b.load(maxBytes: $0) }) }, f.responseBodyTruncated ? rm("captureTruncated") : nil, f.transport.upstreamResponse, f.responseTrailers)
  }
  static func render(_ s: HTTPMessageSnapshot, _ start: String) -> String {
    let note: String? = switch s.bodyState {
    case .complete: nil case .pending: rm("bodyPending") case .truncated: rm("captureTruncated") case .incomplete: rm("bodyIncomplete") case .unavailable: rm("bodyUnavailable")
    }
    return fmt(start, s.headers, s.body.map { b in (b.count, { try b.load(maxBytes: $0) }) }, note, s.wireVersion, s.trailers)
  }
  static func fmt(_ start: String, _ hs: [HdrField], _ body: (size: Int, load: (Int) throws -> (data: Data, isTruncated: Bool))?, _ note: String?, _ ver: HTTPWireVersion?, _ trls: [HdrField]) -> String {
    var r = ([start] + hs.map { "\($0.name): \($0.value)" }).joined(separator: "\r\n") + "\r\n\r\n"
    if let body {
      do {
        let ld = try body.load(textLimit + 4), cap = ld.isTruncated || ld.data.count > textLimit, d = Data(ld.data.prefix(textLimit)), ct = hs.value(for: "content-type")
        let txt = (0...(cap ? min(3, d.count) : 0)).lazy.compactMap { b -> String? in
          guard let s = TextDecoding.string(from: Data(d.dropLast(b)), contentType: ct), !s.unicodeScalars.contains(where: { $0.value < 32 && ![9, 10, 13].contains($0.value) }) else { return nil }
          return s
        }.first
        r += txt.map { $0 + (cap ? rm("displayTruncated") : "") } ?? tr("rawMessage.binaryBody", body.size)
      } catch { r += tr("rawMessage.bodyReadFailed", error.localizedDescription) }
    }
    if let note { r += note }
    if ver == .http2 { r = "<\(tr("httpTransport.reconstructed"))>\r\n\r\n" + r }
    if !trls.isEmpty { r += "\r\n\r\n<\(tr("httpTransport.capturedTrailers"))>\r\n" + trls.map { "\($0.name): \($0.value)" }.joined(separator: "\r\n") }
    return r
  }
}
struct RawMessagePresentationKey: Equatable {
  let id: Int, flags: [Bool], boundary: HTTPBound?, ver: HTTPWireVersion?, bState: HTTPBodyState?, tState: HTTPTransferState?, strs: [String?], hdrs: [[HdrField]], ints: [UInt64?]
  init(flow f: Flow, isRequest rq: Bool, boundary b: HTTPBound? = nil) {
    (id, boundary) = (f.id, b)
    if let b {
      let s = f.messages[b]
      (flags, ver, bState, tState) = ([rq, s != nil, s.map { $0.bodyState != .complete } ?? false], s?.wireVersion, s?.bodyState, s?.transferState)
      (strs, hdrs, ints) = ([s?.target?.method, s?.target?.pathAndQuery, s?.reason], [s?.headers ?? [], s?.trailers ?? []], [s?.body.map { UInt64($0.count) }, s?.status.map { UInt64($0) }, s?.observedBytes])
    } else {
      (flags, ver, bState, tState) = ([rq, true, rq ? f.requestBodyTruncated : f.responseBodyTruncated], rq ? f.transport.downstreamRequest : f.transport.upstreamResponse, nil, nil)
      (strs, hdrs) = ([rq ? f.method : nil, rq ? f.path : nil, rq ? nil : f.statusReason], rq ? [f.requestHeaders, f.requestTrailers] : [f.responseHeaders, f.responseTrailers])
      ints = [(rq ? f.requestBody?.size : f.responseBody?.size).map(UInt64.init), rq ? nil : f.statusCode.map(UInt64.init), nil]
    }
  }
}
enum ReplayBlockReason: String, Error, CaseIterable {
  case bodyOnDisk, bodyTooLarge, bodyTruncated, bodyIncomplete
  var localizationKey: String { "replay.blocked.\(rawValue)" }
  var localizedDescription: String { tr(localizationKey) }
}
enum ReplayEligibility {
  static let inlineLimit = 1_048_576
  static func evaluate(flow f: Flow) -> Result<Void, ReplayBlockReason> {
    if let r = f.messages[.downstreamRequest] { return isOnDisk(r.body?.ref) ? .failure(.bodyOnDisk) : checkBoundary(r, limit: inlineLimit).map { _ in () } }
    return isOnDisk(f.requestBody) ? .failure(.bodyOnDisk) : checkLegacy(f, limit: inlineLimit).map { _ in () }
  }
  static func isOnDisk(_ b: BodyRef?) -> Bool { switch b { case .file: true case .managed(let h): h.isOnDisk case .memory, nil: false } }
  static func checkBoundary(_ m: HTTPMessageSnapshot, limit: Int) -> Result<HTTPBodySlice?, ReplayBlockReason> {
    if m.bodyState == .truncated { return .failure(.bodyTruncated) }
    if m.observedBytes > UInt64(limit) || (m.body?.count ?? 0) > limit { return .failure(.bodyTooLarge) }
    guard m.bodyState == .complete, m.transferState == .finished else { return .failure(.bodyIncomplete) }
    guard let b = m.body else { return m.observedBytes == 0 ? .success(nil) : .failure(.bodyIncomplete) }
    return b.offset <= b.ref.size && b.count <= b.ref.size - b.offset && UInt64(b.count) == m.observedBytes ? .success(b) : .failure(.bodyIncomplete)
  }
  static func checkLegacy(_ f: Flow, limit: Int) -> Result<HTTPBodySlice?, ReplayBlockReason> {
    if f.requestBodyTruncated { return .failure(.bodyTruncated) }
    if f.bytesSent > limit || (f.requestBody?.size ?? 0) > limit { return .failure(.bodyTooLarge) }
    guard f.state == .completed, f.bytesSent >= 0, (f.requestBody?.size ?? 0) == f.bytesSent else { return .failure(.bodyIncomplete) }
    return .success(f.requestBody.map { .init(ref: $0, offset: 0, count: $0.size) })
  }
}
