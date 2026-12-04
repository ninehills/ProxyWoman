import Foundation

func bEq(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }
func bEq(_ a: [String], _ b: [String]) -> Bool { a.count == b.count && zip(a, b).allSatisfy(bEq) }
func bSplit(_ t: String, _ sep: UInt8) -> [String] { Array(t.utf8).split(separator: sep, omittingEmptySubsequences: false).map(u8Str) }
func bPart(_ t: String, _ sep: UInt8) -> (String, String)? {
  let b = Array(t.utf8)
  return b.firstIndex(of: sep).map { (u8Str(b[..<$0]), u8Str(b[($0 + 1)...])) }
}
func bTrim(_ t: String) -> String { t.trimmingCharacters(in: CharacterSet(charactersIn: " \t")) }
func bLow(_ t: String) -> String { u8Str(t.utf8.map(asciiLo)) }
private func sameName(_ a: String, _ b: String, _ ex: Bool) -> Bool { ex ? bEq(a, b) : bEq(bLow(a), bLow(b)) }
private func litRep(_ t: String, _ f: String, _ r: String, _ cs: Bool) -> String {
  f.isEmpty ? t : t.replacingOccurrences(of: f, with: r, options: cs ? [.literal] : [.literal, .caseInsensitive])
}
struct KVOp {
  enum Kind: Equatable { case set, add, addIfMissing, remove, append, findReplace(Bool), regex(Bool) }
  var k: Kind, name: String, value: String? = nil, find: String? = nil, cs: Bool? = nil
  init(_ k: Kind, _ n: String?, _ v: String? = nil, _ f: String? = nil, cs: Bool? = nil) { (self.k, name, value, find, self.cs) = (k, n ?? "", v, f, cs) }
  var editRegex: EditRegex? { if case .regex(let c) = k, let f = find { .init(pattern: f, caseInsensitive: !c) } else { nil } }
  var rx: (String, Bool)? { if case .regex(let c) = k, let f = find { (f, c) } else { nil } }
  var allowEmpty: Bool { k != .add && k != .addIfMissing }
}
private func applyKV<Item>(
  _ ops: [KVOp], _ defEx: Bool, _ items: inout [Item], _ name: (Item) -> String, _ value: (Item) -> String?,
  prot: (Item) -> Bool = { _ in false }, skip: (Item) -> Bool = { _ in false }, same: ([Item], [Item]) -> Bool = { _, _ in true },
  collapse: Bool = true, keepName: Bool = false, _ make: (String, String) -> Item, _ setV: (Item, String) -> Item, _ al: RxAl, _ cache: PCache
) -> (lookups: Int, touched: Int, problem: RCode?) {
  var lookups = 0, touched = 0, problem: RCode?
  func diff(_ x: Item, _ v: String) -> Bool { value(x).map { !bEq($0, v) } ?? true }
  func rw(_ key: String, _ ex: Bool, all: Bool = false, _ tx: (String) -> String) {
    for i in items.indices where !prot(items[i]) && !skip(items[i]) && (key.isEmpty || sameName(name(items[i]), key, ex)) {
      guard let v = value(items[i]) else { continue }
      let rep = tx(v)
      if all || !bEq(rep, v) { (items[i], touched) = (setV(items[i], rep), touched + 1) }
    }
  }
  for op in ops {
    let n = op.name, v = op.value ?? "", ex = op.cs ?? defEx
    func hit(_ x: Item) -> Bool { sameName(name(x), n, ex) }
    switch op.k {
    case .set where n.isEmpty:
      for i in items.indices where !prot(items[i]) && !skip(items[i]) && diff(items[i], v) { items[i] = setV(items[i], v) }
    case .remove where n.isEmpty: items.removeAll { !prot($0) }
    case .addIfMissing where n.isEmpty, .add where n.isEmpty: continue
    case .set:
      let before = items, hits = items.indices.filter { hit(items[$0]) }
      if let f = hits.first {
        if collapse {
          if keepName { if diff(items[f], v) { items[f] = setV(items[f], v) } } else { items[f] = make(n, v) }
          for i in hits.dropFirst().reversed() { items.remove(at: i) }
        } else { for i in hits where diff(items[i], v) { items[i] = setV(items[i], v) } }
      } else { items.append(make(n, v)) }
      if !same(items, before) { touched += 1 }
    case .add:
      items.append(make(n, v))
      touched += 1
    case .addIfMissing: if !items.contains(where: hit) { items.append(make(n, v)) }
    case .remove:
      let before = items
      items.removeAll(where: hit)
      if !same(items, before) { touched += 1 }
    case .append:
      lookups += 1
      rw(n, ex, all: true) { $0 + v }
    case .findReplace(let cs):
      lookups += 1
      rw(n, ex) { litRep($0, op.find ?? "", v, cs) }
    case .regex(let cs):
      lookups += 1
      guard let pat = try? cache.regex(op.find ?? "", .find, !cs) else { continue }
      var found: RCode?
      rw(n, ex) { cur in
        switch pat.replace(cur, v, al) {
        case .replaced(let s): return s
        case .timedOut: found = found ?? .patternTimedOut
        case .disabled: found = found ?? .patternDisabled
        case .noMatch, .tooLong: break
        }
        return cur
      }
      problem = problem ?? found
    }
  }
  return (lookups, touched, problem)
}
public enum HeaderEdit: Sendable, Hashable, Codable {
  case set(name: String, value: String, nameCaseSensitive: Bool? = nil)
  case append(name: String, value: String, nameCaseSensitive: Bool? = nil)
  case remove(name: String, nameCaseSensitive: Bool? = nil)
  case addIfMissing(name: String, value: String, nameCaseSensitive: Bool? = nil)
  case appendToValue(name: String, text: String, nameCaseSensitive: Bool? = nil)
  case findReplace(name: String, find: String, replacement: String, caseSensitive: Bool, nameCaseSensitive: Bool? = nil)
  case regex(name: String, pattern: String, replacement: String, caseSensitive: Bool, nameCaseSensitive: Bool? = nil)
  var name: String { kvOp.name }
  var value: String? { kvOp.value }
  var nameCaseSensitive: Bool? { kvOp.cs }
  var kvOp: KVOp {
    switch self {
    case .set(let n, let v, let f): .init(.set, n, v, cs: f)
    case .append(let n, let v, let f): .init(.add, n, v, cs: f)
    case .remove(let n, let f): .init(.remove, n, cs: f)
    case .addIfMissing(let n, let v, let f): .init(.addIfMissing, n, v, cs: f)
    case .appendToValue(let n, let t, let f): .init(.append, n, t, cs: f)
    case .findReplace(let n, let f, let r, let c, let nc): .init(.findReplace(c), n, r, f, cs: nc)
    case .regex(let n, let p, let r, let c, let nc): .init(.regex(c), n, r, p, cs: nc)
    }
  }
  var isLegacyOp: Bool { [.set, .add, .remove].contains(kvOp.k) && kvOp.cs == nil }
}
private func sameHFs(_ a: [HF], _ b: [HF]) -> Bool { a.count == b.count && zip(a, b).allSatisfy { bEq($0.name, $1.name) && bEq($0.value, $1.value) } }
extension Array where Element == HF {
  func applying(_ ops: [HeaderEdit], _ al: RxAl, _ cache: PCache) -> (headers: [HF], changed: Bool, matchedNothing: Bool, patErr: RCode?) {
    var fs = self
    let g = MutVal.guardCheck(self), r = applyKV(ops.map(\.kvOp), false, &fs, \.name, \.value, prot: { g($0.name) }, same: sameHFs, { HF($0, $1) }, { HF($0.name, $1) }, al, cache)
    return (fs, !sameHFs(fs, self), r.lookups > 0 && r.touched == 0, r.problem)
  }
}
public enum QueryEdit: Sendable, Codable, Hashable {
  case set(name: String, value: String, nameCaseSensitive: Bool? = nil)
  case add(name: String, value: String, nameCaseSensitive: Bool? = nil)
  case remove(name: String, nameCaseSensitive: Bool? = nil)
  case findReplace(name: String?, find: String, replacement: String, caseSensitive: Bool, nameCaseSensitive: Bool? = nil)
  case regex(name: String?, pattern: String, replacement: String, caseSensitive: Bool, nameCaseSensitive: Bool? = nil)
  case addIfMissing(name: String, value: String, nameCaseSensitive: Bool? = nil)
  case appendToValue(name: String, text: String, nameCaseSensitive: Bool? = nil)
  var nameCaseSensitive: Bool? { kvOp.cs }
  var kvOp: KVOp {
    switch self {
    case .set(let n, let v, let f): .init(.set, n, v, cs: f)
    case .add(let n, let v, let f): .init(.add, n, v, cs: f)
    case .addIfMissing(let n, let v, let f): .init(.addIfMissing, n, v, cs: f)
    case .appendToValue(let n, let t, let f): .init(.append, n, t, cs: f)
    case .remove(let n, let f): .init(.remove, n, cs: f)
    case .findReplace(let n, let f, let r, let c, let nc): .init(.findReplace(c), n, r, f, cs: nc)
    case .regex(let n, let p, let r, let c, let nc): .init(.regex(c), n, r, p, cs: nc)
    }
  }
}
public struct QueryEditAction: Sendable, Codable, Hashable { var operations: [QueryEdit] }
enum QueryEditing {
  static func valid(_ t: String) -> Bool { t.utf8.allSatisfy { $0 > 32 && $0 < 127 && $0 != 35 } }
  static func apply(_ edits: [QueryEdit], _ pq: String, _ al: RxAl, _ cache: PCache) -> (pathAndQuery: String, patErr: RCode?) {
    guard pq != "*" else { return (pq, nil) }
    let (path, initS): (String, [String]) = bPart(pq, 63).map { ($0.0, $0.1.isEmpty ? [] : bSplit($0.1, 38)) } ?? (pq, [])
    var segs = initS
    func sp(_ s: String) -> (String, String?) { bPart(s, 61).map { ($0.0, $0.1) } ?? (s, nil) }
    let r = applyKV(edits.map(\.kvOp), true, &segs, { sp($0).0 }, { sp($0).1 }, skip: \.isEmpty, { $0 + "=" + $1 }, { sp($0).0 + "=" + $1 }, al, cache)
    return bEq(segs, initS) ? (pq, r.problem) : (segs.isEmpty ? path : path + "?" + segs.joined(separator: "&"), r.problem)
  }
}
public enum CookieEdit: Sendable, Codable, Hashable {
  case set(name: String, value: String, nameCaseSensitive: Bool? = nil)
  case addIfMissing(name: String, value: String, nameCaseSensitive: Bool? = nil)
  case remove(name: String, nameCaseSensitive: Bool? = nil)
  case findReplace(name: String?, find: String, replacement: String, caseSensitive: Bool, nameCaseSensitive: Bool? = nil)
  case regex(name: String?, pattern: String, replacement: String, caseSensitive: Bool, nameCaseSensitive: Bool? = nil)
  case appendToValue(name: String, text: String, nameCaseSensitive: Bool? = nil)
  var nameCaseSensitive: Bool? { kvOp.cs }
  var kvOp: KVOp {
    switch self {
    case .set(let n, let v, let f): .init(.set, n, v, cs: f)
    case .addIfMissing(let n, let v, let f): .init(.addIfMissing, n, v, cs: f)
    case .appendToValue(let n, let t, let f): .init(.append, n, t, cs: f)
    case .remove(let n, let f): .init(.remove, n, cs: f)
    case .findReplace(let n, let f, let r, let c, let nc): .init(.findReplace(c), n, r, f, cs: nc)
    case .regex(let n, let p, let r, let c, let nc): .init(.regex(c), n, r, p, cs: nc)
    }
  }
}
enum CookieEditing {
  private struct C: Equatable {
    var raw: String, origin: Int? = nil
    var parts: (pair: String, attrs: String) { bPart(raw, 59).map { ($0.0, ";" + $0.1) } ?? (raw, "") }
    var name: String { bTrim(bPart(parts.pair, 61)?.0 ?? parts.pair) }
    var value: String? { bPart(parts.pair, 61).map { bTrim($0.1) } }
  }
  static func apply(_ edits: [CookieEdit], _ hs: [HF], _ resp: Bool, _ al: RxAl, _ cache: PCache) -> (headers: [HF], patErr: RCode?) {
    let key = resp ? "set-cookie" : "cookie", pos = hs.indices.filter { bEq(bLow(hs[$0].name), key) }
    var cs: [C] = resp ? pos.map { C(raw: hs[$0].value, origin: $0) } : pos.flatMap { i in
      bSplit(hs[i].value, 59).compactMap {
        let t = bTrim($0)
        return t.isEmpty ? nil : C(raw: t, origin: i)
      }
    }
    let orig = cs, prob = applyKV(edits.map(\.kvOp), true, &cs, \.name, \.value, collapse: !resp, keepName: true, { C(raw: $0 + "=" + $1) }, { C(raw: $0.name + "=" + $1 + $0.parts.attrs, origin: $0.origin) }, al, cache).problem
    if resp {
      guard !(cs.count == orig.count && cs.indices.allSatisfy { cs[$0].origin == orig[$0].origin && bEq(cs[$0].raw, orig[$0].raw) }) else { return (hs, prob) }
      let surv = dict(cs.compactMap { c in c.origin.map { ($0, c) } })
      return (hs.enumerated().compactMap { i, f -> HF? in !pos.contains(i) ? f : surv[i].map { HF(f.name, $0.raw) } } + cs.filter { $0.origin == nil }.map { HF("Set-Cookie", $0.raw) }, prob)
    }
    guard !bEq(cs.map(\.raw), orig.map(\.raw)) else { return (hs, prob) }
    let joined = cs.map(\.raw).joined(separator: "; ")
    var res = hs.enumerated().compactMap { i, f -> HF? in !pos.contains(i) ? f : (i == pos.first && !cs.isEmpty ? HF(f.name, joined) : nil) }
    if pos.isEmpty { res.append(HF("Cookie", joined)) }
    return (res, prob)
  }
}
public struct URLEditAction: Sendable, Codable, Hashable {
  public enum Mode: String, Sendable, Codable, CaseIterable { case set, findReplace, regex, append }
  var mode: Mode, find = "", replacement = "", caseSensitive = false, preserveCredentials = false
}
enum URLEditErr: Error, Equatable { case badRes, patternTimedOut, patternDisabled, tooBig }
enum URLEditing {
  static func apply(_ a: URLEditAction, _ t: Target, _ al: RxAl, _ cache: PCache, _ lim: Lim = Lim()) -> Result<Target, URLEditErr> {
    let cur = t.url, ed: String
    switch a.mode {
    case .set: ed = a.replacement
    case .append: ed = cur + a.replacement
    case .findReplace: ed = litRep(cur, a.find, a.replacement, a.caseSensitive)
    case .regex:
      guard let pat = try? cache.regex(a.find, .find, !a.caseSensitive) else { return .failure(.badRes) }
      switch pat.replace(cur, a.replacement, al, lim.fieldBytes) {
      case .replaced(let s): ed = s
      case .noMatch: return .success(t)
      case .timedOut: return .failure(.patternTimedOut)
      case .disabled: return .failure(.patternDisabled)
      case .tooLong: return .failure(.tooBig)
      }
    }
    if bEq(ed, cur) { return .success(t) }
    guard ed.u8n <= lim.fieldBytes, let p = parse(ed, t.method) else { return .failure(.badRes) }
    return .success(p)
  }
  static func parse(_ text: String, _ method: String) -> Target? {
    guard !text.contains("#"), let r = text.range(of: "://") else { return nil }
    let sch = bLow(String(text[..<r.lowerBound]))
    guard sch == "http" || sch == "https" else { return nil }
    let rest = text[r.upperBound...], aEnd = rest.firstIndex { $0 == "/" || $0 == "?" } ?? rest.endIndex
    let auth = rest[..<aEnd], rawTail = rest[aEnd...]
    guard !auth.contains("@") else { return nil }
    let hostS: Substring, portS: Substring?
    if auth.first == "[" {
      guard let close = auth.firstIndex(of: "]") else { return nil }
      let after = auth[auth.index(after: close)...]
      guard after.isEmpty || after.first == ":" else { return nil }
      (hostS, portS) = (auth[...close], after.isEmpty ? nil : after.dropFirst())
    } else if let col = auth.lastIndex(of: ":") { (hostS, portS) = (auth[..<col], auth[auth.index(after: col)...]) }
    else { (hostS, portS) = (auth, nil) }
    var port = sch == "https" ? 443 : 80
    if let ps = portS {
      guard let v = wholeU8(ps.utf8, 5), (1...65_535).contains(v) else { return nil }
      port = v
    }
    let lo = bLow(String(hostS)), pq = rawTail.first == "/" ? String(rawTail) : "/" + rawTail
    guard MutVal.hostErr(lo) == nil, MutVal.pathErr(pq, method) == nil else { return nil }
    return .init(scheme: sch, host: lo, port: port, method: method, pathAndQuery: pq)
  }
}
public struct RewriteStatusAction: Sendable, Hashable, Codable {
  static let maxTextCharacters = 200
  var status: Int, includeLocalResponses: Bool, reason: String? = nil
  init(status: Int, includeLocalResponses: Bool = false, reason: String? = nil) {
    (self.status, self.includeLocalResponses, self.reason) = (status, includeLocalResponses, reason.flatMap { $0.isEmpty ? nil : $0 })
  }
  var text: String { reason.flatMap { $0.isEmpty ? nil : "\(status) \($0)" } ?? String(status) }
  static func parse(_ text: String, includeLocalResponses: Bool = false) -> Self? {
    let t = text.trimWS
    guard t.count <= maxTextCharacters else { return nil }
    let b = Array(t.utf8), d = b.prefix(while: isDigit)
    guard d.count == 3, let s = wholeU8(d), (200...599).contains(s) else { return nil }
    let rest = b.dropFirst(3)
    if rest.isEmpty { return .init(status: s, includeLocalResponses: includeLocalResponses) }
    guard rest.first == 32 || rest.first == 9 else { return nil }
    let ph = u8Str(rest).trimWS
    return MutVal.okVal(ph) ? .init(status: s, includeLocalResponses: includeLocalResponses, reason: ph.isEmpty ? nil : ph) : nil
  }
}
extension RewriteStatusAction {
  private enum CodingKeys: String, CodingKey { case status, includeLocalResponses, reason }
  public init(from d: Decoder) throws {
    let c = try d.container(keyedBy: CodingKeys.self)
    self.init(status: try c.dec(.status), includeLocalResponses: try c.dec(.includeLocalResponses), reason: try c.maybe(.reason))
  }
}
public struct MarkAction: Sendable, Codable, Hashable {
  static let unchangedColor = "", defaultColor = "default"
  var background: String, foreground: String? = nil, text: String? = nil
  static func isNoColorChoice(_ c: String) -> Bool { c == unchangedColor || c == defaultColor }
  var resetColor: (background: Bool, foreground: Bool)? {
    background == Self.defaultColor ? (true, true) : (background == Self.unchangedColor && foreground == Self.defaultColor ? (false, true) : nil)
  }
  func flowMark(ruleID: UUID, ruleName: String) -> FlowMark? {
    FlowMark(background: background, foreground: foreground.flatMap { Self.isNoColorChoice($0) ? nil : $0 }, text: text, source: .rule(id: ruleID, name: ruleName))
  }
}
public struct CommentAction: Codable, Sendable, Hashable {
  public enum Mode: String, Codable, Sendable, CaseIterable { case set, append, findReplace, clear, regex, addIfMissing }
  var mode: Mode = .append, text = "", replacement = "", caseSensitive = true
  func applying(to existing: String?, allowance al: RxAl = RxAl(), cache: PCache = .shared) -> String? {
    let cur = existing.flatMap { $0.isEmpty ? nil : $0 }, lim = Flow.limitedComment
    return switch mode {
    case .set: lim(text)
    case .append: lim(cur.map { $0 + " " + text } ?? text)
    case .addIfMissing: lim(cur ?? text)
    case .findReplace: cur.flatMap { lim(litRep($0, text, replacement, caseSensitive)) }
    case .regex: cur.flatMap { c in
      guard !text.isEmpty, let pat = try? cache.regex(text, .find, !caseSensitive),
        case .replaced(let r) = pat.replace(c, replacement, al) else { return lim(c) }
      return lim(r)
    }
    case .clear: nil
    }
  }
}
extension CommentAction {
  private enum CodingKeys: String, CodingKey { case mode, text, replacement, caseSensitive }
  public init(from d: Decoder) throws {
    let c = try d.container(keyedBy: CodingKeys.self)
    (mode, text, replacement, caseSensitive) = (try c.dec(.mode), try c.dec(.text), try c.dec(.replacement), try c.dOpt(.caseSensitive, true))
  }
  public func encode(to e: Encoder) throws {
    var c = e.container(keyedBy: CodingKeys.self)
    try c.enc(mode, .mode)
    try c.enc(text, .text)
    try c.enc(replacement, .replacement)
    if !caseSensitive { try c.enc(caseSensitive, .caseSensitive) }
  }
}
enum FlowAnnotation: Equatable { case mark(FlowMark), resetMark(background: Bool, foreground: Bool), comment(CommentAction), hide }
struct SimpleAnnRule: Equatable { var matcher: RuleMatcher, kind: AKind, mode: ConditionGroup.Mode }
enum OldForm: Equatable { case legacy(SimpleRule), annotation(SimpleAnnRule) }
extension RCode { static let requestActionVisibleOnly = Self("requestActionVisibleOnly"), requestActionSkippedAtResponse = Self("requestActionSkippedAtResponse") }
struct RecordedRequestAction: Equatable { var ruleID: UUID, actionIndex: Int, kind: AKind }
enum RecordedRequestEditing {
  static func appliesToRecord(_ kind: AKind) -> Bool {
    switch kind {
    case .editHeaders(.request, _), .editCookies(.request, _), .modifyURL, .modifyQuery: true
    default: false
    }
  }
  static func apply(_ actions: [RecordedRequestAction], to head: Head, allowance al: RxAl = RxAl(), cache: PCache = .shared, limits: Lim = Lim()) -> Head {
    guard case .request(var t, var hs) = head, !actions.isEmpty else { return head }
    let ctx = EditCtx(allowance: al, cache: cache, limits: limits)
    for a in actions {
      switch a.kind {
      case .editHeaders(.request, let ops): hs = hs.applying(ops, al, cache).headers
      case .editCookies(.request, let ops): hs = CookieEditing.apply(ops, hs, false, al, cache).headers
      case .modifyURL, .modifyQuery: if case .moved(let r)? = try? RuleEvaluator.editedTarget(a.kind, from: t, ctx) { t = r.target(applyingTo: t) }
      default: continue
      }
    }
    return .request(t, headers: hs)
  }
}
