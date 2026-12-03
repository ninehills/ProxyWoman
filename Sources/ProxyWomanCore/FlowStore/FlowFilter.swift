import Foundation
enum StatusClass: String, CaseIterable {
  case informational, success, redirect, clientError, serverError, failed
  static func of(_ f: Flow) -> StatusClass? { if let c = f.statusCode { (100..<600).contains(c) ? allCases[c / 100 - 1] : nil } else if case .failed = f.state { .failed } else { nil } }
}
public enum FlowProtocol: String, CaseIterable, Sendable {
  case http, https, websocket
  static func of(_ f: Flow, webSocketSummary ws: WSSum? = nil) -> FlowProtocol {
    func eq(_ a: some StringProtocol, _ b: String) -> Bool { a.utf8.allSatisfy { $0 < 128 } && a.caseInsensitiveCompare(b) == .orderedSame }
    func has(_ n: String, _ t: String) -> Bool { f.requestHeaders.filter { eq($0.name, n) }.flatMap { $0.value.split(separator: ",") }.contains { eq($0.trimmingCharacters(in: CharacterSet(charactersIn: " \t")), t) } }
    return ws != nil || (f.method == "GET" && has("Upgrade", "websocket") && has("Connection", "upgrade")) ? .websocket : (f.scheme == "https" || f.method == "CONNECT") ? .https : .http
  }
}
public enum FlowScope: Sendable, Hashable { case all, host(String), app(String), appHost(app: String, host: String) }
public enum FlowSourceFilter: Sendable, Hashable { case any, marked, hidden, undecrypted }
public struct FlowFilter: Sendable, Equatable {
  var text = "", commentContains = "", methods: Set<String> = [], statusClasses: Set<StatusClass> = [], contentKinds: Set<ContentKind> = []
  var protocols: Set<FlowProtocol> = [], scope: FlowScope = .all, hasMark = false, rulesModified = false, includeHidden = false, ids: Set<Int>? = nil, source: FlowSourceFilter = .any
  func matches(_ f: Flow) -> Bool {
    if f.isHidden && !includeHidden && source != .hidden { return false }
    let ok = switch source { case .any: true case .marked: f.displayMark != nil case .hidden: f.isHidden case .undecrypted: f.method == "CONNECT" }
    let q = text.trimNL, cq = commentContains.trimNL
    guard ok, ids?.contains(f.id) ?? true, q.isEmpty || f.url.localizedCaseInsensitiveContains(q), methods.isEmpty || methods.contains(f.method),
      statusClasses.isEmpty || StatusClass.of(f).map(statusClasses.contains) == true, protocols.isEmpty || protocols.contains(FlowProtocol.of(f)),
      contentKinds.isEmpty || ContentKind.matches(f, anyOf: contentKinds), !hasMark || f.displayMark != nil,
      !rulesModified || f.provenance.rulesModified || f.executeOverlay != nil, cq.isEmpty || f.comment?.localizedCaseInsensitiveContains(cq) == true else { return false }
    return switch scope { case .all: true case .host(let h): f.host == h case .app(let a): FlowGrouping.appName(of: f) == a case .appHost(let a, let h): f.host == h && FlowGrouping.appName(of: f) == a }
  }
}
enum ContentKind: String, CaseIterable {
  case json, html, xml, javascript, css, form, graphql, image, font, media, text, other
  static func classify(contentType ct: String?) -> ContentKind { classify(mime(ct)) }
  static func classify(_ p: (String, String)?) -> ContentKind {
    guard let (t, s) = p else { return .other }
    return t == "image" ? .image : (t == "font" || s.hasPrefix("font-") || s.hasPrefix("x-font-") || s == "vnd.ms-fontobject") ? .font : (t == "video" || t == "audio") ? .media
      : isForm(t, s) ? .form : (t == "application" && s == "graphql") ? .graphql : (s == "json" || s.hasSuffix("+json")) ? .json : (s == "html" || s == "xhtml+xml") ? .html
      : (s == "xml" || s.hasSuffix("+xml")) ? .xml : (s == "javascript" || s == "x-javascript" || s == "ecmascript") ? .javascript : t == "text" ? (s == "css" ? .css : .text) : .other
  }
  static func matches(_ f: Flow, anyOf ks: Set<ContentKind>) -> Bool {
    let rs = mime(f.responseHeaders.value(for: "content-type"))
    if ks.contains(classify(rs)) { return true }
    guard ks.contains(.form) || ks.contains(.graphql) else { return false }
    let rq = mime(f.requestHeaders.value(for: "content-type"))
    return (ks.contains(.form) && (rs.map(isForm) == true || rq.map(isForm) == true))
      || (ks.contains(.graphql) && (rs.map(isGQL) == true || rq.map(isGQL) == true || f.path.prefix(while: { $0 != "?" && $0 != "#" }).lc.hasSuffix("/graphql")))
  }
  static func mime(_ ct: String?) -> (String, String)? {
    guard let raw = ct?.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first else { return nil }
    let p = raw.trim.lc.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
    return p.count == 2 ? (String(p[0]), String(p[1])) : nil
  }
  static func isForm(_ t: String, _ s: String) -> Bool { (t == "application" && s == "x-www-form-urlencoded") || (t == "multipart" && s == "form-data") }
  static func isGQL(_ t: String, _ s: String) -> Bool { t == "application" && (s == "graphql" || s == "graphql-response+json") }
}
struct NameValue: Hashable, Codable { var name, value: String }
struct ResponseCookie: Hashable { var name, value: String, attributes: [String] }
enum MessageParsing {
  static func queryItems(path: String) -> [NameValue] {
    guard let q = path.firstIndex(of: "?") else { return [] }
    let t = path[path.index(after: q)...]
    return (t.firstIndex(of: "#").map { t[..<$0] } ?? t).split(separator: "&").map { pair($0) }.map { NameValue(name: decode($0.0), value: decode($0.1)) }
  }
  static func requestCookies(_ h: [Hdr]) -> [NameValue] { h.values(for: "cookie").flatMap { $0.split(separator: ";") }.compactMap { cookie($0.drop { $0 == " " || $0 == "\t" }).map { NameValue(name: $0.0, value: $0.1) } } }
  static func responseCookies(_ h: [Hdr]) -> [ResponseCookie] {
    h.values(for: "set-cookie").compactMap { raw in
      let ps = raw.split(separator: ";", omittingEmptySubsequences: false).map(\.trim)
      return ps.first.flatMap { cookie(Substring($0)) }.map { ResponseCookie(name: $0.0, value: $0.1, attributes: ps.dropFirst().filter { !$0.isEmpty }) }
    }
  }
  static func cookie(_ raw: Substring) -> (String, String)? {
    let (n, v) = pair(raw), nm = n.trim
    return nm.isEmpty ? nil : (nm, v.trim)
  }
  static func pair(_ s: Substring) -> (Substring, Substring) { s.firstIndex(of: "=").map { (s[..<$0], s[s.index(after: $0)...]) } ?? (s, "") }
  static func decode(_ s: Substring) -> String { { $0.removingPercentEncoding ?? $0 }(s.replacingOccurrences(of: "+", with: " ")) }
}
