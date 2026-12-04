import Foundation

public enum BodyFindSyntax: String, Sendable, Hashable, Codable, CaseIterable { case text, regex }
public enum BodyReplaceScope: String, Sendable, Hashable, Codable, CaseIterable { case all, first }
public enum BodyRewriteOperation: String, Sendable, Hashable, Codable, CaseIterable { case findReplace, setValue, clear, streamReplace }
public struct BodyRewriteAction: Sendable, Hashable {
  static let maxFindBytes = 1024
  var find: String, replacement: String, syntax: BodyFindSyntax = .text, caseSensitive = true, scope: BodyReplaceScope = .all
  var operation: BodyRewriteOperation = .findReplace, editorLanguage: String? = nil, streamJSONPath: String? = nil
  var hasPat: Bool { operation == .findReplace || operation == .streamReplace }
  var canStream: Bool { operation == .streamReplace }
  var effSyntax: BodyFindSyntax { operation == .streamReplace ? .regex : syntax }
}
extension BodyRewriteAction: Codable {
  private enum CodingKeys: String, CodingKey { case find, replacement, syntax, caseSensitive, scope, operation, editorLanguage, streamJSONPath }
  public init(from d: Decoder) throws {
    let c = try d.container(keyedBy: CodingKeys.self)
    (find, replacement, syntax, caseSensitive, scope) = (try c.dec(.find), try c.dec(.replacement), try c.dec(.syntax), try c.dec(.caseSensitive), try c.dec(.scope))
    (operation, editorLanguage, streamJSONPath) = (try c.dOpt(.operation, .findReplace), try c.maybe(.editorLanguage), try c.maybe(.streamJSONPath))
  }
  public func encode(to e: Encoder) throws {
    var c = e.container(keyedBy: CodingKeys.self)
    try c.enc(find, .find)
    try c.enc(replacement, .replacement)
    try c.enc(syntax, .syntax)
    try c.enc(caseSensitive, .caseSensitive)
    try c.enc(scope, .scope)
    if operation != .findReplace { try c.enc(operation, .operation) }
    try c.encOpt(editorLanguage, .editorLanguage)
    if operation == .streamReplace { try c.encOpt(streamJSONPath, .streamJSONPath) }
  }
}
struct BodyRewriteStep: Equatable { var ruleID: UUID, actionIndex: Int? = nil, action: BAct }
extension RCode {
  static let bodyNoMatch = Self("bodyNoMatch"), bodySkippedTooLarge = Self("bodySkippedTooLarge"), bodySkippedNotText = Self("bodySkippedNotText")
  static let bodySkippedUndecodable = Self("bodySkippedUndecodable"), bodySkippedBreakpoint = Self("bodySkippedBreakpoint")
  static let bodySkippedLocalRoute = Self("bodySkippedLocalRoute"), bodySkippedNoBody = Self("bodySkippedNoBody")
  static let bodySkippedUnavailable = Self("bodySkippedUnavailable"), bodySkippedBusy = Self("bodySkippedBusy")
  static let bodySkippedAborted = Self("bodySkippedAborted"), statusSkippedLocal = Self("statusSkippedLocal")
}
enum BodyRewriteResult: Equatable { case rewritten(Data, [RO]), unchanged([RO]) }
enum BodyRewriter {
  typealias StepOutcome = RxPat.RepRes
  static func applyStep(_ a: BAct, _ text: String, _ ct: String?, _ cap: Int, _ cache: PCache, strikes: Bool = true) -> StepOutcome {
    if a.operation == .setValue || a.operation == .clear {
      let w = a.operation == .setValue ? a.replacement : ""
      return w.u8n <= cap ? .replaced(w) : .tooLong
    }
    if a.operation == .streamReplace { return streamRW(a, text, ct, cap, cache, strikes) }
    return (try? cache.bodyPat(a))?.bodyReplace(text, a.replacement, a.scope, cap, strikes) ?? .disabled
  }
  static func apply(steps: [BStep], to body: Data, contentType ct: String?, contentEncoding ce: String?, limits lim: Lim, cache: PCache) async throws -> BodyRewriteResult {
    guard !steps.isEmpty else { return .unchanged([]) }
    try chkCancel()
    let ok = steps.map { TCodec.isText(ct, $0.action.canStream) }, cap = lim.rewriteBodyBytes
    func skip(_ c: RCode, all: Bool = false) -> BodyRewriteResult { .unchanged(zip(steps, ok).map { RO($0.ruleID, (all || $1) ? c : .bodySkippedNotText, $0.actionIndex) }) }
    guard !body.isEmpty else { return skip(.bodySkippedNoBody, all: true) }
    guard ok.contains(true) else { return skip(.bodySkippedNotText, all: true) }
    guard body.count <= cap else { return skip(.bodySkippedTooLarge) }
    let dec: Data
    do { dec = try BCodec.decode(body, contentEncoding: ce, maxOutputBytes: cap) }
    catch BCodec.Failure.tooLarge { return skip(.bodySkippedTooLarge) }
    catch { return skip(.bodySkippedUndecodable) }
    guard let decl = TCodec.enc(ct) else { return skip(.bodySkippedUndecodable) }
    let enc = TCodec.resolved(decl, dec)
    guard let orig = try? TCodec.dec(dec, enc) else { return skip(.bodySkippedUndecodable) }
    var text = orig, outs: [RO] = []
    for (s, elig) in zip(steps, ok) {
      try chkCancel()
      guard elig else {
        outs.append(RO(s.ruleID, .bodySkippedNotText, s.actionIndex))
        continue
      }
      let code: RCode
      switch applyStep(s.action, text, ct, cap, cache) {
      case .replaced(let r): (text, code) = (r, .applied)
      case .noMatch: code = .bodyNoMatch
      case .timedOut: code = .patternTimedOut
      case .disabled: code = .patternDisabled
      case .tooLong: return skip(.bodySkippedTooLarge)
      }
      try chkCancel()
      outs.append(RO(s.ruleID, code, s.actionIndex))
    }
    guard !text.utf16.elementsEqual(orig.utf16) else { return .unchanged(outs) }
    guard let out = try? TCodec.enc(text, enc) else { return skip(.bodySkippedUndecodable) }
    guard out.count <= cap else { return skip(.bodySkippedTooLarge) }
    return out == dec ? .unchanged(outs) : .rewritten(out, outs)
  }
}
struct JSONPath: Hashable {
  enum Segment: Hashable { case key(String), index(Int), wildcard }
  let segments: [Segment]
  static func parse(_ raw: String) -> Self? {
    let t = raw.trimAll
    guard !t.isEmpty, t.u8n <= BAct.maxFindBytes else { return nil }
    let s = Array(t.unicodeScalars), n = s.count
    var i = 0, segs: [Segment] = []
    func sub(_ r: Range<Int>) -> String { String(String.UnicodeScalarView(s[r])) }
    func dot() -> Bool {
      i += 1
      return i < n && s[i] != "." && s[i] != "["
    }
    if s[i] == "$" {
      i += 1
      guard i < n, s[i] == "." ? dot() : s[i] == "[" else { return nil }
    }
    while i < n {
      if s[i] == "[" {
        guard let end = s[(i + 1)...].firstIndex(of: "]") else { return nil }
        let inner = sub((i + 1)..<end)
        i = end + 1
        if inner.isEmpty || inner == "*" { segs.append(.wildcard) }
        else if let idx = wholeNum(inner) { segs.append(.index(idx)) }
        else { return nil }
        if i < n, !(s[i] == "." ? dot() : s[i] == "[") { return nil }
      } else {
        let st = i
        while i < n, s[i] != ".", s[i] != "[" {
          if s[i] == "]" || s[i].value < 0x20 || s[i].properties.isWhitespace { return nil }
          i += 1
        }
        guard i > st else { return nil }
        segs.append(.key(sub(st..<i)))
        if i < n, s[i] == ".", !dot() { return nil }
      }
      if segs.count > 32 { return nil }
    }
    return segs.isEmpty ? nil : Self(segments: segs)
  }
}
private enum FragKind { case whole, line(Int, String), multi([Int], String) }
private typealias Slot = (r: Range<Int>, s: String)
private typealias Frag = (kind: FragKind, b: [UInt8], slots: Range<Int>)
private func streamRW(_ a: BAct, _ text: String, _ ct: String?, _ cap: Int, _ cache: PCache, _ strikes: Bool) -> RxPat.RepRes {
  guard let rp = a.streamJSONPath, let path = JSONPath.parse(rp), let pat = try? cache.bodyPat(a) else { return .disabled }
  let mt = TCodec.media(ct) ?? "", tr = text.trimAll
  let isSSE = mt == "text/event-stream" || (mt.isEmpty && !tr.hasPrefix("{") && !tr.hasPrefix("[") && text.contains("data:"))
  let isSingle = !isSSE && (mt == "application/json" || (mt.hasPrefix("application/") && mt.hasSuffix("+json"))
    || (!TCodec.streamCTs.contains(mt) && (tr.hasPrefix("{") || tr.hasPrefix("[")) && (!tr.contains("\n") || (try? JSONSerialization.jsonObject(with: Data(tr.utf8))) != nil)))
  var frags: [Frag] = [], slots: [Slot] = [], lines: [(String, String)] = []
  func add(_ k: FragKind, _ b: [UInt8]) {
    guard let loc = locateJSON(b, path), !loc.isEmpty else { return }
    frags.append((k, b, slots.count..<(slots.count + loc.count)))
    slots += loc
  }
  if isSingle { add(.whole, Array(text.utf8)) }
  else {
    var st = text.startIndex
    for i in text.indices where text[i] == "\r\n" || text[i] == "\n" || text[i] == "\r" {
      let n = text.index(after: i)
      lines.append((String(text[st..<i]), String(text[i..<n])))
      st = n
    }
    if st < text.endIndex { lines.append((String(text[st...]), "")) }
    if !isSSE { for (i, l) in lines.enumerated() where !l.0.trimWS.isEmpty { add(.line(i, ""), Array(l.0.utf8)) } }
    else {
      var ev = 0
      func flush(_ r: Range<Int>) {
        let dl = r.compactMap { i -> (Int, String, String)? in
          let c = lines[i].0
          guard c.hasPrefix("data:") else { return nil }
          let rest = c.dropFirst(5)
          return rest.first == " " ? (i, "data: ", String(rest.dropFirst())) : (i, "data:", String(rest))
        }
        guard let f = dl.first else { return }
        if dl.count == 1 { add(.line(f.0, f.1), Array(f.2.utf8)) }
        else { add(.multi(dl.map(\.0), lines[f.0].1.isEmpty ? "\n" : lines[f.0].1), Array(dl.map(\.2).joined(separator: "\n").utf8)) }
      }
      for i in lines.indices where lines[i].0.isEmpty {
        if i > ev { flush(ev..<i) }
        ev = i + 1
      }
      if ev < lines.count { flush(ev..<lines.count) }
    }
  }
  guard !slots.isEmpty else { return .noMatch }
  let full = slots.map(\.s).joined(), ms: [RxPat.TMatch]
  switch pat.bodyMatches(full, a.replacement, a.scope, cap, strikes) {
  case .matched(let m): ms = m
  case .noMatch: return .noMatch
  case .timedOut: return .timedOut
  case .disabled: return .disabled
  case .tooLong: return .tooLong
  }
  let upd = distMatch(ms, slots, full), enc = JSONEncoder()
  enc.outputFormatting = .withoutEscapingSlashes
  func splice(_ f: Frag) -> String?? {
    var edits: [(Range<Int>, [UInt8])] = [], delta = 0
    for i in f.slots where upd[i] != slots[i].s {
      guard let j = try? enc.encode(upd[i]) else { return nil }
      let eb = Array(j), r = slots[i].r
      edits.append((r, eb))
      delta += eb.count - r.count
    }
    guard !edits.isEmpty else { return .some(nil) }
    guard f.b.count + delta <= cap else { return nil }
    var b = f.b
    for (r, rep) in edits.reversed() { b.replaceSubrange(r, with: rep) }
    return .some(u8Str(b))
  }
  if frags.count == 1, case .whole = frags[0].kind { return splice(frags[0]).map { .replaced($0 ?? text) } ?? .tooLong }
  var outL = lines.map { $0.0 + $0.1 }, tot = outL.reduce(0) { $0 + $1.u8n }
  for f in frags {
    guard let maybe = splice(f) else { return .tooLong }
    guard let patched = maybe else { continue }
    let (rep, idxs): (String, [Int]) = switch f.kind {
    case .whole: ("", [])
    case .line(let i, let pre): (pre + patched + lines[i].1, [i])
    case .multi(let xs, let end): (patched.splits("\n").map { "data: \($0)\(end)" }.joined(), xs)
    }
    guard !idxs.isEmpty else { continue }
    tot += rep.u8n - idxs.reduce(0) { $0 + outL[$1].u8n }
    guard tot <= cap else { return .tooLong }
    outL[idxs[0]] = rep
    for e in idxs.dropFirst() { outL[e] = "" }
  }
  return .replaced(outL.joined())
}
private func distMatch(_ ms: [RxPat.TMatch], _ slots: [Slot], _ full: String) -> [String] {
  let src = Array(full.utf16), cnt = slots.count
  var off = 0, spans = slots.map { s -> (Int, Int) in
    let lo = off
    off += s.s.utf16.count
    return (lo, off)
  }
  var ow = [Int](repeating: cnt - 1, count: ms.count), h = 0, first = 0
  for (i, m) in ms.enumerated() where m.location < src.count {
    while h < cnt, spans[h].1 <= m.location { h += 1 }
    ow[i] = min(h, cnt - 1)
  }
  return (0..<cnt).map { si in
    let (lo, hi) = spans[si]
    while first < ms.count, ow[first] < si && ms[first].location + ms[first].length <= lo { first += 1 }
    var cur = lo, out: [UInt16] = [], hit = false
    for mi in first..<ms.count {
      let m = ms[mi], a = m.location, b = a + m.length
      if ow[mi] > si && a >= hi { break }
      if ow[mi] == si {
        if a > cur { out += src[cur..<a] }
        out += m.replacement.utf16
        (hit, cur) = (true, max(cur, min(hi, b)))
      } else if a < lo && b > lo { (hit, cur) = (true, max(cur, min(hi, b))) }
    }
    return !hit ? slots[si].s : String(decoding: cur < hi ? out + src[cur..<hi] : out, as: UTF16.self)
  }
}
private func locateJSON(_ b: [UInt8], _ path: JSONPath) -> [Slot]? {
  let n = b.count
  guard n > 0, (try? JSONSerialization.jsonObject(with: Data(b), options: .fragmentsAllowed)) != nil else { return nil }
  var p = 0, out: [Slot] = []
  func ws() { while p < n, b[p] <= 32 { p += 1 } }
  func dec(_ r: Range<Int>) -> String? {
    let x = b[(r.lowerBound + 1)..<(r.upperBound - 1)]
    return x.contains(92) ? (try? JSONDecoder().decode(String.self, from: Data(b[r]))) : String(bytes: x, encoding: .utf8)
  }
  func str() -> Range<Int> {
    let s = p
    p += 1
    while b[p] != 34 { p += b[p] == 92 ? 2 : 1 }
    p += 1
    return s..<p
  }
  func walk(_ segs: [JSONPath.Segment]?, _ idx: Int, _ depth: Int) -> Bool {
    guard depth <= 128 else { return false }
    ws()
    if let segs, idx == segs.count {
      guard b[p] == 34 else { return walk(nil, 0, depth) }
      let r = str()
      guard let d = dec(r) else { return false }
      out.append((r, d))
      return true
    }
    switch b[p] {
    case 34: _ = str()
    case 123, 91:
      let obj = b[p] == 123, cl: UInt8 = obj ? 125 : 93
      p += 1
      ws()
      if b[p] == cl {
        p += 1
        return true
      }
      var el = 0
      while true {
        let hit: Bool
        if obj {
          ws()
          let kr = str()
          hit = dec(kr).map { segs?[idx] == .key($0) } ?? false
          ws()
          p += 1
        } else {
          hit = segs?[idx] == .wildcard || segs?[idx] == .index(el)
          el += 1
        }
        guard walk(hit ? segs : nil, idx + 1, depth + 1) else { return false }
        ws()
        let ch = b[p]
        p += 1
        if ch == cl { return true }
      }
    default: while p < n, b[p] > 32, b[p] != 44, b[p] != 93, b[p] != 125 { p += 1 }
    }
    return true
  }
  return walk(path.segments, 0, 0) ? out : nil
}
