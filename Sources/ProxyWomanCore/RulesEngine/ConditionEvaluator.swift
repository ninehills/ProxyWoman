import CBodyCodec
import Foundation

public enum ConditionSide: Sendable { case request, response, both, neither }
public enum ConditionFieldGroup: Sendable, CaseIterable { case common, request, response, connection, afterCompletion, other }
enum CondValKind: Equatable { case none, text, number, date, bool, choice([String]) }
enum CertFldKind { case text, number, date, validity }
private func ciEq(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }
private func greg(_ tz: TimeZone) -> Calendar {
  var c = Calendar(identifier: .gregorian)
  c.timeZone = tz
  return c
}
extension CaseIterable where Self: RawRepresentable, RawValue == String {
  fileprivate init?(ciKey k: String) {
    let l = k.lo
    guard let h = Self.allCases.first(where: { $0.rawValue.lo == l }) else { return nil }
    self = h
  }
}
public enum CertificateField: String, CaseIterable, Sendable {
  case friendlyName, version, serialNumber, expirationDate, validity, issueDate
  case signature, publicKey, sha1Fingerprint, sha256Fingerprint
  case issuerCommonName, issuerCountry, issuerOrganization
  case subjectCommonName, subjectAlternativeName, subjectCountry, subjectOrganization
  static let `default`: Self = .friendlyName
  init?(conditionKey k: String) { self.init(ciKey: k) }
  var group: Int { [3, 6, 10, 13].count { $0 <= Self.allCases.firstIndex(of: self)! } }
  var valueKind: CertFldKind { self == .validity ? .validity : self == .version ? .number : (self == .expirationDate || self == .issueDate) ? .date : .text }
}
public enum LegacyCertificateKey: String, Sendable, CaseIterable {
  case subject, issuer, serialNumber, sha256Fingerprint, notBefore, notAfter
  init?(conditionKey k: String) { self.init(ciKey: k) }
}
private let kF: Set<CFld> = [.requestHeader, .responseHeader, .requestCookie, .responseCookie, .cookie]
private let nF: Set<CFld> = [.port, .statusCode, .requestBodySize, .responseBodySize, .durationMs]
private let eqOps: [ROp] = [.equals, .notEquals], empOps: [ROp] = [.isEmpty, .isNotEmpty]
private let bTxtOps: [[ROp]] = [eqOps, [.contains, .notContains], [.startsWith, .endsWith], empOps]
extension CFld {
  static let legacySessionStates = ["completed", "failed", "tunnel"]
  var side: ConditionSide {
    switch self {
    case .allSessions, .durationMs, .rulesModified, .comment, .sessionState: .neither
    case .url, .scheme, .host, .port, .method, .path, .appProtocol, .cookie, .tlsVersion, .magicString: .both
    case .statusCode, .responseHeader, .responseCookie, .responseBody, .responseBodySize, .upstreamHTTPVersion, .upstreamTLSVersion, .certificate, .remoteIP: .response
    default: .request
    }
  }
  var group: ConditionFieldGroup {
    switch self {
    case .allSessions, .url, .scheme, .host, .port, .method, .path, .statusCode: .common
    case .queryString, .pathAndQuery, .queryParam, .requestHeader, .requestCookie, .requestBody, .requestBodySize, .requestTime, .requestDate, .cookie: .request
    case .responseHeader, .responseCookie, .responseBody: .response
    case .responseBodySize, .sessionState, .durationMs: .afterCompletion
    case .rulesModified, .comment, .magicString: .other
    default: .connection
    }
  }
  var takesName: Bool { kF.contains(self) || self == .queryParam || self == .certificate || self == .clientApp }
  var optName: Bool { kF.contains(self) || self == .clientApp }
  var hasKeyCaseOption: Bool { kF.contains(self) }
  var legacyNameCaseSensitive: Bool { self == .requestCookie || self == .responseCookie }
  var isLegacyField: Bool { [.allSessions, .scheme, .host, .port, .method, .pathAndQuery, .statusCode].contains(self) }
  func valueKind(name: String?) -> CondValKind {
    if nF.contains(self) { return .number }
    return switch self {
    case .allSessions: .none
    case .scheme: .choice(["https", "http"])
    case .clientApp: name == "pid" ? .number : .text
    case .requestDate: .date
    case .rulesModified: .bool
    case .sessionState: .choice(["opened", "closed", "paused"])
    case .appProtocol: .choice(["http", "websocket", "rpc", "grpc", "sse", "socketio"])
    case .certificate:
      switch name.flatMap(CertificateField.init(conditionKey:))?.valueKind {
      case .validity: .choice(["valid", "invalid"])
      case .number: .number
      case .date: .date
      default: .text
      }
    default: .text
    }
  }
  func choices(name: String?) -> [String] {
    if self == .clientHTTPVersion || self == .upstreamHTTPVersion { return ["h1", "h2"] }
    if self == .sessionState { return ["opened", "closed", "paused"] + Self.legacySessionStates }
    return if case .choice(let c) = valueKind(name: name) { c } else { [] }
  }
  static func allowedNames(for f: Self) -> [String]? {
    if f == .clientApp { return ["name", "path", "pid"] }
    return f == .certificate ? CertificateField.allCases.map(\.rawValue) + ["subject", "issuer", "notBefore", "notAfter"] : nil
  }
}
extension ROp {
  var isLegacyOnly: Bool { self == .hostPattern || self == .wildcard || self == .regexWhole }
  static func fiddlerOperators(for f: CFld, name: String?) -> [[Self]] {
    if f == .allSessions || f == .magicString { return [] }
    if f.hasKeyCaseOption { return bTxtOps + [[.exists, .doesNotExist], [.regex]] }
    return switch f.valueKind(name: name) {
    case .none: []
    case .choice, .bool: [[.equals]]
    case .number: [eqOps, [.greaterOrEqual, .greaterThan], [.lessOrEqual, .lessThan], empOps, [.regex]]
    case .date: [eqOps, [.afterOrEqual, .after], [.beforeOrEqual, .before], empOps]
    case .text: bTxtOps + [[.regex]]
    }
  }
  static func defaultOperator(for f: CFld, name: String?) -> Self { fiddlerOperators(for: f, name: name).joined().contains(.contains) || f == .magicString ? .contains : .equals }
  static func allowed(for f: CFld, name: String?) -> [Self] {
    let cur = fiddlerOperators(for: f, name: name).flatMap { $0 }
    if cur.isEmpty { return f == .magicString ? [.contains] : [] }
    return switch f.valueKind(name: name) {
    case .none, .text: cur
    case .number: cur + (f == .statusCode ? [.inRange, .contains, .startsWith] : [.inRange])
    case .date: cur + [.inRange]
    case .bool, .choice: cur + [.notEquals]
    }
  }
}
extension RRow {
  var magicRx: Bool { field == .magicString && MagicCond.parse(value)?.usesRegex == true }
  var knowPoint: EvPt {
    if field == .appProtocol, value.lo == "sse" { return .response }
    if field == .sessionState { return ["opened", "paused"].contains(value.lo) ? .request : .completion }
    return field.knowPoint
  }
  enum EvaluationPath: Equatable { case legacy(RuleMatcher), current }
  var evaluationPath: EvaluationPath { if case .matcher(let m) = legRead { .legacy(m) } else { .current } }
}
func numRange(_ s: String) -> ClosedRange<Int>? {
  let p = s.splits("-")
  guard p.count == 2, let a = wholeU8(p[0].utf8), let b = wholeU8(p[1].utf8), a <= b else { return nil }
  return a...b
}
func parseDay(_ s: String, _ tz: TimeZone) -> DateInterval? {
  let b = Array(s.utf8)
  guard b.count == 10, b[4] == 45, b[7] == 45, let y = wholeU8(b[0..<4]), let m = wholeU8(b[5..<7]), let d = wholeU8(b[8..<10]), y >= 1 else { return nil }
  let cal = greg(tz), cp = DateComponents(year: y, month: m, day: d)
  guard let st = cal.date(from: cp), cal.dateComponents([.year, .month, .day], from: st) == cp, let en = cal.date(byAdding: .day, value: 1, to: st) else { return nil }
  return .init(start: st, end: en)
}
func parseDayRange(_ s: String, _ tz: TimeZone) -> DateInterval? {
  let p = s.components(separatedBy: "..")
  guard p.count == 2, let a = parseDay(p[0], tz), let b = parseDay(p[1], tz), a.start <= b.start else { return nil }
  return .init(start: a.start, end: b.end)
}
func textCmp(_ op: ROp, _ a: String, _ e: String, _ cs: Bool) -> Bool {
  switch op {
  case .isEmpty: a.isEmpty
  case .isNotEmpty: !a.isEmpty
  case .contains, .notContains: {
    let hit: Bool
    if e.isEmpty { hit = true }
    else if !cs && isASCII(e) {
      let n = asciiLoBytes(e)
      hit = withU8(a) { h in n.count <= h.count && n.withUnsafeBufferPointer { pw_simd_find(h.baseAddress, h.count, $0.baseAddress, $0.count, 1) >= 0 } }
    } else {
      hit = withU8(cs ? a : a.lo) { h in withU8(cs ? e : e.lo) { n in n.count <= h.count && pw_simd_find(h.baseAddress, h.count, n.baseAddress, n.count, 0) >= 0 } }
    }
    return op == .contains ? hit : !hit
  }()
  case .equals, .notEquals, .startsWith, .endsWith: {
    let l = (cs ? a : a.lo).utf8, r = (cs ? e : e.lo).utf8
    return op == .equals ? l.elementsEqual(r) : op == .notEquals ? !l.elementsEqual(r)
      : r.isEmpty || (r.count <= l.count && (op == .startsWith ? l.prefix(r.count).elementsEqual(r) : l.suffix(r.count).elementsEqual(r)))
  }()
  default: false
  }
}
private func nameMatch(_ a: String, _ w: String?, _ cs: Bool) -> Bool { w.map { cs ? a == $0 : ciEq(a, $0) } ?? true }
private func hdrVals(_ n: String?, _ hs: [HF], _ cs: Bool = false) -> [String] { hs.filter { nameMatch($0.name, n, cs) }.map(\.value) }
private func pairVal(_ p: Substring, _ n: String?, _ cs: Bool) -> String? {
  let t = p.drop { $0 == " " || $0 == "\t" }
  guard let eq = t.firstIndex(of: "="), nameMatch(String(t[..<eq]), n, cs) else { return nil }
  return String(t[t.index(after: eq)...])
}
private func cookieVals(_ n: String?, _ hs: [HF], _ isSet: Bool, _ cs: Bool) -> [String] {
  hs.filter { ciEq($0.name, isSet ? "Set-Cookie" : "Cookie") }.flatMap { f -> [String] in
    isSet ? f.value.splits(";", 1).first.flatMap { pairVal($0, n, cs) }.map { [$0] } ?? []
      : f.value.split(separator: ";").compactMap { pairVal($0, n, cs) }
  }
}
private func pathQuery(_ pq: String) -> (String, String) {
  let nf = pq[..<(pq.firstIndex(of: "#") ?? pq.endIndex)]
  return nf.firstIndex(of: "?").map { (String(nf[..<$0]), String(nf[nf.index(after: $0)...])) } ?? (String(nf), "")
}
private func queryParam(_ n: String, _ pq: String) -> String? {
  for pair in pathQuery(pq).1.split(separator: "&") {
    let p = pair.splits("=", 1), k = String(p[0])
    if (k.removingPercentEncoding ?? k) == n { return p.count == 2 ? (String(p[1]).removingPercentEncoding ?? String(p[1])) : "" }
  }
  return nil
}
private func appProto(_ req: [HF], _ t: Target, _ res: [HF]?) -> String {
  func has(_ h: String, _ tok: String) -> Bool { req.contains { ciEq($0.name, h) && $0.value.split(separator: ",").contains { ciEq($0.trimWS, tok) } } }
  func ct(_ hs: [HF]) -> String? { TCodec.media(hdrVals("Content-Type", hs).first) }
  if has("Upgrade", "websocket") && has("Connection", "upgrade") { return "websocket" }
  if pathQuery(t.pathAndQuery).0.hasPrefix("/socket.io/") { return "socketio" }
  if hdrVals("Content-Type", req).first?.trimWS.lo.hasPrefix("application/grpc") == true { return "grpc" }
  let rpc: Set<String> = ["application/json-rpc", "application/x-thrift", "application/x-protobuf", "application/protobuf", "application/soap+xml"]
  if hdrVals("Connect-Protocol-Version", req).first != nil || hdrVals("SOAPAction", req).first != nil
    || [req, res ?? []].contains(where: { ct($0).map { rpc.contains($0) || $0.hasPrefix("application/vnd.apache.thrift.") || $0.hasPrefix("application/connect+") } == true })
  { return "rpc" }
  return res.flatMap(ct) == "text/event-stream" ? "sse" : "http"
}
struct MagicCond: Equatable {
  enum Test: Equatable { case all, contains(String), exact(String), notContains(String), regex(String), header(name: String, value: String?) }
  let method: String?, test: Test
  var usesRegex: Bool { if case .regex = test { true } else { false } }
  var regexPattern: String? { if case .regex(let p) = test { p } else { nil } }
  static func parse(_ written: String) -> Self? {
    let text = written.trimAll
    guard !text.isEmpty else { return nil }
    func strip(_ kw: String, _ s: Substring) -> Substring? {
      s.u8n >= kw.u8n && s.utf8.prefix(kw.u8n).elementsEqual(kw.utf8, by: { asciiLo($0) == asciiLo($1) }) ? Substring(s.utf8.dropFirst(kw.u8n)) : nil
    }
    func ne(_ s: Substring, _ f: (String) -> Test) -> Test? { s.isEmpty ? nil : f(String(s)) }
    var rest = Substring(text), method: String?
    if let after = strip("METHOD:", rest) {
      let nm = after.prefix { $0 != " " }
      guard !nm.isEmpty, nm.utf8.allSatisfy({ isDigit($0) || isAlpha($0) || $0 == 45 || $0 == 95 || $0 == 46 }) else { return nil }
      (method, rest) = (nm.uppercased(), after.dropFirst(nm.count).drop { $0 == " " })
      if rest.isEmpty { return Self(method: method, test: .all) }
    }
    let test: Test?
    if rest == "*" { test = .all }
    else if let a = strip("EXACT:", rest) { test = ne(a, Test.exact) }
    else if let a = strip("NOT:", rest) { test = ne(a, Test.notContains) }
    else if let a = strip("REGEX:", rest) { test = ne(a, Test.regex) }
    else if let a = strip("HEADER:", rest) {
      if let eq = a.firstIndex(of: "=") { test = eq == a.startIndex ? nil : .header(name: String(a[..<eq]), value: String(a[a.index(after: eq)...])) }
      else { test = ne(a) { .header(name: $0, value: nil) } }
    } else { test = ne(rest, Test.contains) }
    return test.map { Self(method: method, test: $0) }
  }
}
private enum RRes { case ok, no, unk(RCode?), prob(MRes), bad }
private enum FVal { case t(String), n(Int), d(Date), ch(String, [String]), m([String], Bool), unk(RCode?), bad }
func evalConds(_ g: RCG, _ inp: CInp, _ al: RxAl, _ c: PCache, _ lim: Lim = Lim()) -> CondVerdict {
  guard !g.rows.isEmpty else { return .init(result: .matched) }
  var notes: [RCode] = []
  func v(_ r: MRes, _ ns: [RCode]? = nil) -> CondVerdict { .init(result: r, notes: ns ?? notes) }
  for exp in [false, true] {
    for r in g.rows where isExp(r) == exp {
      switch evalRow(r, inp, al, c, lim) {
      case .bad: return v(.noMatch)
      case .prob(let p): return v(p)
      case .ok: if g.mode != .all { return v(g.mode == .any ? .matched : .noMatch, g.mode == .any ? [] : notes) }
      case .no: if g.mode == .all { return v(.noMatch) }
      case .unk(let u):
        if let u, !notes.contains(u) { notes.append(u) }
        if g.mode != .any { return v(.noMatch) }
      }
    }
  }
  return v(g.mode == .any ? .noMatch : .matched)
}
func mayMatchConds(_ g: RCG, _ inp: CInp, _ c: PCache, _ pt: EvPt = .request) -> Bool {
  guard !g.rows.isEmpty else { return true }
  var poss = false
  for r in g.rows {
    var ok: Bool?
    if !isExp(r), r.knowPoint <= pt {
      switch evalRow(r, inp, RxAl(), c, Lim()) {
      case .ok: ok = true
      case .no: ok = false
      default: break
      }
    }
    switch (g.mode, ok) {
    case (.all, false?), (.none, true?): return false
    case (.any, true?), (.any, nil): poss = true
    default: break
    }
  }
  return g.mode != .any || poss
}
func declaredLen(_ hs: [HF]) -> Int? { hs.values(for: "transfer-encoding").isEmpty ? hs.hdr("content-length").flatMap { wholeNum($0.trimWS) } : nil }
func fmtTime(_ date: Date, _ tz: TimeZone) -> String {
  let ms = ((date.timeIntervalSince1970 * 1_000_000).rounded() / 1000).rounded(.down), s = (ms / 1000).rounded(.down)
  let p = greg(tz).dateComponents([.hour, .minute, .second], from: Date(timeIntervalSince1970: s))
  return String(format: "%02d:%02d:%02d.%03d", p.hour ?? 0, p.minute ?? 0, p.second ?? 0, Int(ms - s * 1000))
}
private func isExp(_ r: RRow) -> Bool { r.op == .regex || r.op == .regexWhole || r.field == .requestBody || r.field == .responseBody || r.magicRx }
private func ans(_ b: Bool?) -> RRes { b.map { $0 ? .ok : .no } ?? .bad }
private func multi(_ v: [String]) -> FVal { .m(v.isEmpty ? [""] : v, !v.isEmpty) }
private func mapRx(_ r: RxRes) -> RRes { r == .matched ? .ok : r == .timedOut ? .prob(.patternTimedOut) : r == .disabled ? .prob(.patternDisabled) : .no }
private func cmpText(_ r: RRow, _ t: String, _ al: RxAl, _ c: PCache) -> RRes {
  guard r.op == .regex else { return ans(textCmp(r.op, t, r.value, r.caseSensitive)) }
  return (try? c.regex(r.value, .find, !r.caseSensitive)).map { mapRx($0.matches(t, al)) } ?? .bad
}
private func cmpOrd<T: Comparable>(_ op: ROp, _ a: T, _ lo: T, _ hi: T, hiInc: Bool = true) -> Bool? {
  let inside = a >= lo && (hiInc ? a <= hi : a < hi)
  return switch op {
  case .equals: inside
  case .notEquals: !inside
  case .lessThan, .before: a < lo
  case .lessOrEqual, .beforeOrEqual: hiInc ? a <= hi : a < hi
  case .greaterThan, .after: hiInc ? a > hi : a >= hi
  case .greaterOrEqual, .afterOrEqual: a >= lo
  default: nil
  }
}
private func certVal(_ nm: String, _ c: CertificateSummary, _ now: Date) -> FVal {
  func ne(_ s: String) -> FVal { s.isEmpty ? .unk(nil) : .t(s) }
  if let f = CertificateField(conditionKey: nm) {
    return switch f {
    case .friendlyName: .t("")
    case .version: c.version.map(FVal.n) ?? .unk(nil)
    case .serialNumber: .t(c.serialNumber)
    case .expirationDate: .d(c.notAfter)
    case .validity: .ch((c.isTrusted != false && c.notBefore <= now && now <= c.notAfter) ? "valid" : "invalid", ["valid", "invalid"])
    case .issueDate: .d(c.notBefore)
    case .signature: ne(c.signature)
    case .publicKey: ne(c.publicKey)
    case .sha1Fingerprint: ne(c.sha1Fingerprint)
    case .sha256Fingerprint: .t(c.sha256Fingerprint)
    case .issuerCommonName: .t(c.issuerCommonName)
    case .issuerCountry: .t(c.issuerCountry)
    case .issuerOrganization: .t(c.issuerOrganization)
    case .subjectCommonName: .t(c.subjectCommonName)
    case .subjectAlternativeName: multi(c.subjectAlternativeNames)
    case .subjectCountry: .t(c.subjectCountry)
    case .subjectOrganization: .t(c.subjectOrganization)
    }
  }
  return switch nm.lo {
  case "subject": .t(c.subject)
  case "issuer": .t(c.issuer)
  case "notbefore": .t(c.notBefore.formatted(.iso8601))
  case "notafter": .t(c.notAfter.formatted(.iso8601))
  default: .bad
  }
}
private func evalRow(_ r: RRow, _ inp: CInp, _ al: RxAl, _ c: PCache, _ lim: Lim) -> RRes {
  if r.neverMatches { return .bad }
  if case .legacy(let m) = r.evaluationPath {
    let res = m.evaluate(inp.target, status: inp.response?.status, cache: c)
    return res == .matched ? .ok : res == .noMatch ? .no : .prob(res)
  }
  let f = r.field, op = r.op
  if f == .magicString {
    guard let mc = MagicCond.parse(r.value) else { return .bad }
    if let m = mc.method, inp.target.method.uppercased() != m { return .no }
    let u = inp.target.url
    return switch mc.test {
    case .all: .ok
    case .contains(let t): ans(textCmp(.contains, u, t, false))
    case .exact(let t): ans(textCmp(.equals, u, t, true))
    case .notContains(let t): ans(textCmp(.notContains, u, t, false))
    case .regex(let p): cmpText(.init(field: .url, op: .regex, value: p), u, al, c)
    case .header(let n, let v):
      ans(v.map { w in hdrVals(n, inp.requestHeaders).contains { textCmp(.contains, $0, w, false) } } ?? !hdrVals(n, inp.requestHeaders).isEmpty)
    }
  }
  let nm = (r.name?.isEmpty ?? true) ? nil : r.name, isBody = f == .requestBody || f == .responseBody
  guard ROp.allowed(for: f, name: nm).contains(op) else { return .bad }
  if isBody, case .evaluated(let rep) = (f == .requestBody ? inp.requestBody : inp.responseBody) {
    guard let k = BPred(row: r) else { return .bad }
    guard let res = rep.results[k] else { return .unk(nil) }
    let neg = op == .notContains || op == .notEquals || op == .isNotEmpty
    return res == .matched ? (neg ? .no : .ok) : res == .noMatch ? (neg ? .ok : .no)
      : res == .timedOut ? .prob(.patternTimedOut) : res == .disabled ? .prob(.patternDisabled) : .bad
  }
  let val = fieldVal(r, nm, inp), isEmp = op == .isEmpty || op == .isNotEmpty
  if isEmp, case .number = f.valueKind(name: nm) {
    return switch val {
    case .unk(let u) where u != .appUnknown: ans(op == .isEmpty)
    case .unk(let u): .unk(u)
    case .bad: .bad
    default: ans(op != .isEmpty)
    }
  }
  switch val {
  case .unk(let u): return .unk(u)
  case .bad: return .bad
  case .m(let vs, let present):
    if op == .exists || op == .doesNotExist { return ans(op == .exists ? present : !present) }
    var pos = r
    if op == .notEquals { pos.op = .equals } else if op == .notContains { pos.op = .contains }
    for t in vs {
      switch cmpText(pos, t, al, c) {
      case .ok: return ans(pos.op == op)
      case .no: continue
      case let o: return o
      }
    }
    return ans(pos.op != op)
  case .t(let t):
    if isBody, op == .regex {
      return (try? c.bodyRegex(r.value, !r.caseSensitive)).map { mapRx($0.matchesBody(t, lim.conditionBodyBytes, inp.bRxLim)) } ?? .bad
    }
    return cmpText(r, t, al, c)
  case .n(let n):
    return [.contains, .startsWith, .regex].contains(op) ? cmpText(r, String(n), al, c)
      : ans(op == .inRange ? numRange(r.value).map { $0.contains(n) } : wholeNum(r.value).flatMap { cmpOrd(op, n, $0, $0) })
  case .d(let d):
    return isEmp ? ans(op != .isEmpty)
      : ans(op == .inRange ? parseDayRange(r.value, inp.facts.timeZone).map { d >= $0.start && d < $0.end } : parseDay(r.value, inp.facts.timeZone).flatMap { cmpOrd(op, d, $0.start, $0.end, hiInc: false) })
  case .ch(let actual, let allowed):
    let e = r.value.lo
    return allowed.contains(e) ? ans(op == .equals ? (actual.lo == e) : (op == .notEquals ? (actual.lo != e) : nil)) : .bad
  }
}
private func fieldVal(_ r: RRow, _ nm: String?, _ inp: CInp) -> FVal {
  let t = inp.target, f = inp.facts, cs = r.nameCS, rh = inp.requestHeaders
  func opt(_ s: String?) -> FVal { s.map(FVal.t) ?? .unk(nil) }
  func ch(_ s: String) -> FVal { .ch(s, r.field.choices(name: nm)) }
  func respH(_ fn: ([HF]) -> FVal) -> FVal { inp.response.map { fn($0.headers) } ?? .unk(nil) }
  func ck(_ hs: [HF], _ isSet: Bool) -> [String] { cookieVals(nm, hs, isSet, cs) }
  func peek(_ p: BPeek) -> FVal {
    switch p {
    case .notCollected, .evaluated: .unk(nil)
    case .empty: .t("")
    case .text(let s), .readOnlyText(let s): .t(s)
    case .skipped(let u): .unk(u)
    }
  }
  func httpVer(_ v: HTTPWireVersion?) -> FVal {
    guard let v else { return .unk(nil) }
    return ["h1", "h2"].contains(r.value.lo) && (r.op == .equals || r.op == .notEquals) ? ch(v == .http2 ? "h2" : "h1")
      : .t(v == .http1_0 ? "HTTP/1.0" : v == .http1_1 ? "HTTP/1.1" : "HTTP/2")
  }
  return switch r.field {
  case .allSessions, .magicString: .bad
  case .url: .t(t.url)
  case .host: .t(RMat.wildHost(t.host))
  case .port: .n(t.port)
  case .scheme: ch(t.scheme)
  case .method: .t(t.method)
  case .path: .t(pathQuery(t.pathAndQuery).0)
  case .queryString: .t(pathQuery(t.pathAndQuery).1)
  case .pathAndQuery: .t(t.pathAndQuery)
  case .queryParam: nm.map { .t(queryParam($0, t.pathAndQuery) ?? "") } ?? .bad
  case .requestHeader: multi(hdrVals(nm, rh, cs))
  case .requestCookie: multi(ck(rh, false))
  case .responseHeader: respH { multi(hdrVals(nm, $0, cs)) }
  case .responseCookie: respH { multi(ck($0, true)) }
  case .cookie: respH { multi(ck(rh, false) + ck($0, true)) }
  case .tlsVersion: [f.clientTLSVersion, f.upstreamTLSVersion].compactMap { $0 }.nilIfEmpty.map { .m($0, true) } ?? .unk(nil)
  case .statusCode: inp.response.map { .n($0.status) } ?? .unk(nil)
  case .requestBodySize: declaredLen(rh).map(FVal.n) ?? .unk(.unknownSize)
  case .clientHTTPVersion: httpVer(f.clientHTTPVersion)
  case .upstreamHTTPVersion: httpVer(f.upstreamHTTPVersion)
  case .clientTLSVersion: opt(f.clientTLSVersion)
  case .upstreamTLSVersion: opt(f.upstreamTLSVersion)
  case .clientIP: opt(f.clientIP)
  case .remoteIP: opt(f.remoteIP)
  case .certificate: nm.map { k in f.certificate.map { certVal(k, $0, f.requestStartedAt) } ?? .unk(nil) } ?? .bad
  case .clientApp:
    switch f.app {
    case .unknown: .unk(.appUnknown)
    case .notApplicable: .unk(nil)
    case .known(let a): nm == nil ? .t("\(a.name):\(a.pid)") : nm == "name" ? .t(a.name) : nm == "path" ? .t(a.executablePath ?? "") : nm == "pid" ? .n(Int(a.pid)) : .bad
    }
  case .requestTime: .t(fmtTime(f.requestStartedAt, f.timeZone))
  case .requestDate: .d(f.requestStartedAt)
  case .appProtocol: (inp.response == nil && r.value.lo == "sse") ? .unk(nil) : ch(appProto(rh, t, inp.response?.headers))
  case .rulesModified: .ch(f.rulesModified ? "true" : "false", ["true", "false"])
  case .comment: .t(f.comment ?? "")
  case .sessionState: CFld.legacySessionStates.contains(r.value.lo) ? (inp.completion.map { ch($0.state.rawValue) } ?? .unk(nil)) : ch(inp.completion != nil ? "closed" : (f.isPausedAtBreakpoint ? "paused" : "opened"))
  case .durationMs: inp.completion.map { .n($0.durationMilliseconds) } ?? .unk(nil)
  case .responseBodySize: inp.completion.map { $0.responseWireBytes.map(FVal.n) ?? .unk(.unknownSize) } ?? .unk(nil)
  case .requestBody: peek(inp.requestBody)
  case .responseBody: peek(inp.responseBody)
  }
}
extension Array { fileprivate var nilIfEmpty: Self? { isEmpty ? nil : self } }
enum ConditionFieldText {
  static func requestTime(_ date: Date, timeZone: TimeZone = .current) -> String { fmtTime(date, timeZone) }
  static func declaredRequestLength(_ hs: [HF]) -> Int? { declaredLen(hs) }
}
