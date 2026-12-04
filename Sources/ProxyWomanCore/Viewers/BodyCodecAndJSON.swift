import Compression
import Foundation
import Localization
import SwiftUI
struct DecodedBody: Sendable, Equatable { var data: Data, encoding: String? = nil, error: String? = nil }
enum BodyDecoder {
  static let outputLimit = 100 * 1024 * 1024
  enum E: Error { case bad(String), cor(String), big }
  static func decode(_ data: Data, contentEncoding: String?, maxOutputBytes: Int = outputLimit) -> DecodedBody {
    let cs = (contentEncoding ?? "").split(separator: ",").map { String($0).trm.lowercased() }.filter { !$0.isEmpty && $0 != "identity" }
    guard !cs.isEmpty else { return .init(data: data) }
    var cur = data, used: [String] = []
    do { for raw in cs.reversed() { let n = raw == "x-gzip" ? "gzip" : raw, src: Data.SubSequence, alg: compression_algorithm
        switch n {
        case "gzip": guard let i = gzStart([UInt8](cur)) else { throw E.cor(n) }
          (src, alg) = (cur.dropFirst(i), COMPRESSION_ZLIB)
        case "deflate": let s = cur.startIndex, z = cur.count >= 2 && cur[s] & 15 == 8 && ((Int(cur[s]) << 8) | Int(cur[s + 1])) % 31 == 0
          (src, alg) = (z ? cur.dropFirst(2) : cur[...], COMPRESSION_ZLIB)
        case "br": (src, alg) = (cur[...], COMPRESSION_BROTLI)
        default: throw E.bad(n) }
        cur = try inflate(src, alg, n, maxOutputBytes)
        used.insert(n, at: 0) }
      return .init(data: cur, encoding: used.join(", "))
    } catch let e as E { let m = switch e { case .bad(let n): Lf("bodyDecoder.unsupportedEncoding", n) case .cor(let n): Lf("bodyDecoder.corruptEncoding", n) case .big: L("bodyDecoder.outputLimit") }
      return .init(data: data, error: m)
    } catch { return .init(data: data, error: L("bodyDecoder.decodeFailed")) } }
  static func gzStart(_ b: [UInt8]) -> Int? { guard b.count >= 18, b[0] == 31, b[1] == 139, b[2] == 8 else { return nil }
    let f = b[3]
    var i = 10
    if f & 4 != 0 { guard i + 2 <= b.count else { return nil }
      i += 2 + Int(b[i]) + (Int(b[i + 1]) << 8) }
    for bit: UInt8 in [8, 16] where f & bit != 0 { guard let z = b[min(i, b.count)...].firstIndex(of: 0) else { return nil }
      i = z + 1 }
    if f & 2 != 0 { i += 2 }
    return i < b.count ? i : nil }
  static func inflate(_ src: Data.SubSequence, _ alg: compression_algorithm, _ name: String, _ lim: Int) throws -> Data { guard !src.isEmpty else { throw E.cor(name) }
    return try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 65_536) { buf in let dst = buf.baseAddress!
      var s = compression_stream(dst_ptr: dst, dst_size: 0, src_ptr: dst, src_size: 0, state: nil), out = Data()
      guard compression_stream_init(&s, COMPRESSION_STREAM_DECODE, alg) == COMPRESSION_STATUS_OK else { throw E.cor(name) }
      defer { compression_stream_destroy(&s) }
      try src.withUnsafeBytes { raw in (s.src_ptr, s.src_size) = (raw.bindMemory(to: UInt8.self).baseAddress!, raw.count)
        while true { (s.dst_ptr, s.dst_size) = (dst, 65_536)
          let prev = s.src_size, st = compression_stream_process(&s, Int32(COMPRESSION_STREAM_FINALIZE.rawValue)), n = 65_536 - s.dst_size
          if n > 0 { guard out.count + n <= lim else { throw E.big }
            out.append(dst, count: n) }
          if st == COMPRESSION_STATUS_END { return }
          guard st == COMPRESSION_STATUS_OK, n > 0 || s.src_size != prev else { throw E.cor(name) } } }
      return out } }
}
enum TextDecoding {
  static let gbk: Set<String> = ["gbk", "gb2312", "gb_2312", "x-gbk", "gb_2312-80"]
  static func string(from d: Data, contentType: String?) -> String? { if d.isEmpty { return "" }
    for p in (contentType ?? "").split(separator: ";").dropFirst() { let kv = p.split(separator: "=", maxSplits: 1)
      if kv.count == 2, String(kv[0]).trm.lowercased() == "charset", let name = kv[1].trimmingCharacters(in: CharacterSet.whitespaces.union(.init(charactersIn: "\"'"))).nilIfEmpty {
        let cf = gbk.contains(name.lowercased()) ? CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue) : CFStringConvertIANACharSetNameToEncoding(name as CFString)
        if cf != kCFStringEncodingInvalidId { let enc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
          if enc != .utf8, let s = String(data: d, encoding: enc) { return s } }
        break } }
    return String(data: d.starts(with: [0xef, 0xbb, 0xbf]) ? d.dropFirst(3) : d[...], encoding: .utf8) }
}
enum HexDump {
  static let hex = Array("0123456789abcdef")
  static func format(_ d: Data, bytesPerLine: Int = 16, maxBytes: Int = 1_048_576, localizer: Localizer = l10n) -> String { guard !d.isEmpty else { return "" }
    let n = max(1, bytesPerLine), bs = [UInt8](d.prefix(max(0, maxBytes))), w = n * 3 - 1
    var out = stride(from: 0, to: bs.count, by: n).map { o -> String in let c = bs[o..<min(o + n, bs.count)], hx = c.map { "\(hex[Int($0 >> 4)])\(hex[Int($0 & 15)])" }.join(" ")
      return String(format: "%08x  ", o) + hx + String(repeating: " ", count: w - hx.count) + "  |" + String(c.map { (32...126).contains($0) ? Character(UnicodeScalar($0)) : "." }) + "|" }
    if d.count > bs.count { out.append(localizer.format("hexDump.truncated", arguments: [d.count])) }
    return out.join("\n") }
}
struct DecodedJWT: Equatable, Sendable, Identifiable {
  var source, token, header, payload: String, algorithm: String?, issuedAt, notBefore, expiresAt: Date?
  var id: String { source + "\0" + token }
  func isExpired(now: Date = Date()) -> Bool { expiresAt.map { $0 <= now } ?? false }
}
enum JWTDecoder {
  nonisolated(unsafe) static let rx = /eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*/
  static func decode(_ token: String, source: String) -> DecodedJWT? { let p = token.split(separator: ".", omittingEmptySubsequences: false)
    func b64(_ s: Substring) -> [String: Any]? { let n = String(s.map { $0 == "-" ? "+" : $0 == "_" ? "/" : $0 })
      return Data(base64Encoded: n + String(repeating: "=", count: (4 - n.count % 4) % 4)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } }
    guard p.count == 3, let h = b64(p[0]), let pl = b64(p[1]) else { return nil }
    let dt: (Any?) -> Date? = { ($0 as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) } }
    let fmt: ([String: Any]) -> String = { (try? JSONSerialization.data(withJSONObject: $0, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])).map { String(decoding: $0, as: UTF8.self) } ?? "{}" }
    return .init(source: source, token: token, header: fmt(h), payload: fmt(pl), algorithm: h["alg"] as? String, issuedAt: dt(pl["iat"]), notBefore: dt(pl["nbf"]), expiresAt: dt(pl["exp"])) }
  static func find(in values: [(source: String, value: String)]) -> [DecodedJWT] { var seen = Set<String>()
    return values.flatMap { s, v in v.matches(of: rx).compactMap { let t = String($0.output)
      return seen.insert(t).inserted ? decode(t, source: s) : nil } } }
}
public indirect enum JSONNode: Sendable, Equatable {
  case object([(key: String, value: JSONNode)]), array([JSONNode]), string(String), number(String), bool(Bool), null
  static let esc: [Unicode.Scalar: String] = ["\"": "\\\"", "\\": "\\\\", "\n": "\\n", "\r": "\\r", "\t": "\\t", "\u{08}": "\\b", "\u{0C}": "\\f"]
  public static func == (l: JSONNode, r: JSONNode) -> Bool { var q = [(l, r)]
    while let (a, b) = q.popLast() {
      switch (a, b) {
      case (.object(let x), .object(let y)) where x.count == y.count: for (p, t) in zip(x, y) { guard p.key == t.key else { return false }
          q.append((p.value, t.value)) }
      case (.array(let x), .array(let y)) where x.count == y.count: q.append(contentsOf: zip(x, y))
      case (.string(let x), .string(let y)) where x == y, (.number(let x), .number(let y)) where x == y: break
      case (.bool(let x), .bool(let y)) where x == y: break
      case (.null, .null): break
      default: return false } }
    return true }
  func prettyPrinted(indent: Int = 2) -> String { let step = max(indent, 0), pad: (Int) -> String = { String(repeating: " ", count: step * $0) }
    var out = "", st: [(JSONNode, Int)] = []
    func escStr(_ s: String) { out += "\""
      for c in s.unicodeScalars { out += Self.esc[c] ?? (c.value < 32 ? String(format: "\\u%04x", c.value) : String(c)) }
      out += "\"" }
    func emit(_ n: JSONNode) {
      switch n {
      case .null: out += "null" case .bool(let b): out += b ? "true" : "false"
      case .number(let r): out += r case .string(let s): escStr(s)
      case .array(let a): out += a.isEmpty ? "[]" : "["
        if !a.isEmpty { st.append((n, 0)) }
      case .object(let m): out += m.isEmpty ? "{}" : "{"
        if !m.isEmpty { st.append((n, 0)) } } }
    emit(self)
    while let (n, i) = st.last { let sep = (i == 0 ? "\n" : ",\n") + pad(st.count)
      switch n {
      case .array(let a) where i < a.count: st[st.count - 1].1 += 1
        out += sep
        emit(a[i])
      case .object(let m) where i < m.count: st[st.count - 1].1 += 1
        out += sep
        escStr(m[i].key)
        out += ": "
        emit(m[i].value)
      default: st.removeLast()
        out += "\n" + pad(st.count) + ({ if case .array = n { "]" } else { "}" } }()) } }
    return out }
}
struct JSONParseError: Error, Equatable { var offset: Int, message: String }
enum JSONParser {
  static let maxDepth = 512
  static func parse(_ data: Data) throws(JSONParseError) -> JSONNode { var p = Parser(b: [UInt8](data))
    return try p.doc() }
}
struct Parser {
  typealias E = JSONParseError
  static let esc: [UInt8: UInt8] = [34: 34, 92: 92, 47: 47, 98: 8, 102: 12, 110: 10, 114: 13, 116: 9]
  struct F { var obj: Bool, arr: [JSONNode] = [], mem: [(key: String, value: JSONNode)] = [], key = "" }
  let b: [UInt8]
  var i = 0
  var cur: UInt8? { i < b.count ? b[i] : nil }
  func e(_ m: String, _ at: Int? = nil) -> E { .init(offset: at ?? i, message: m) }
  mutating func ws() { while let c = cur, [32, 9, 10, 13].contains(c) { i += 1 } }
  mutating func digs() throws(E) { guard let c = cur, (48...57).contains(c) else { throw e("N") }
    while let c = cur, (48...57).contains(c) { i += 1 } }
  mutating func doc() throws(E) -> JSONNode { if b.starts(with: [0xEF, 0xBB, 0xBF]) { i = 3 }
    let v = try val()
    ws()
    if cur != nil { throw e("T") }
    return v }
  mutating func val() throws(E) -> JSONNode { var st: [F] = []
    while true { ws()
      guard let c = cur else { throw e("E") }
      var done: JSONNode
      switch c {
      case 123, 91: let obj = c == 123
        if st.count >= JSONParser.maxDepth { throw e("D") }
        i += 1
        ws()
        guard let nx = cur else { throw e("E") }
        if nx == (obj ? 125 : 93) { i += 1
          done = obj ? .object([]) : .array([]) }
        else { st.append(F(obj: obj, key: obj ? try key() : ""))
          continue }
      case 34: done = .string(try str())
      case 116: done = try lit("true", .bool(true))
      case 102: done = try lit("false", .bool(false))
      case 110: done = try lit("null", .null)
      case 45, 48...57: done = .number(try num())
      default: throw e("U") }
      loop: while !st.isEmpty { let k = st.count - 1, obj = st[k].obj
        if obj { st[k].mem.append((st[k].key, done)) } else { st[k].arr.append(done) }
        ws()
        guard let nx = cur else { throw e("E") }
        if nx == 44 { i += 1
          if obj { ws()
            st[k].key = try key() }
          break loop }
        guard nx == (obj ? 125 : 93) else { throw e("X") }
        i += 1
        let f = st.removeLast()
        done = obj ? .object(f.mem) : .array(f.arr) }
      if st.isEmpty { return done } } }
  mutating func key() throws(E) -> String { guard cur == 34 else { throw e("K") }
    let k = try str()
    ws()
    guard cur == 58 else { throw e(":") }
    i += 1
    return k }
  mutating func lit(_ s: StaticString, _ n: JSONNode) throws(E) -> JSONNode { let at = i
    for c in s.description.utf8 { guard cur == c else { throw e("L", cur != nil ? i : at) }
      i += 1 }
    return n }
  mutating func num() throws(E) -> String { let s = i
    if cur == 45 { i += 1 }
    guard let c = cur, (48...57).contains(c) else { throw e("N") }
    if c == 48 { i += 1 } else { try digs() }
    if cur == 46 { i += 1
      try digs() }
    if cur == 101 || cur == 69 { i += 1
      if cur == 43 || cur == 45 { i += 1 }
      try digs() }
    return String(decoding: b[s..<i], as: UTF8.self) }
  mutating func str() throws(E) -> String { let s = i
    i += 1
    var buf: [UInt8] = []
    while let c = cur {
      if c == 34 { i += 1
        guard let v = String(bytes: buf, encoding: .utf8) else { throw e("U8", s) }
        return v }
      if c == 92 { try escSeq(&buf) } else if c < 32 { throw e("C") } else { buf.append(c)
        i += 1 } }
    throw e("S", s) }
  mutating func escSeq(_ buf: inout [UInt8]) throws(E) { let s = i
    i += 1
    guard let c = cur else { throw e("E") }
    i += 1
    if let m = Self.esc[c] { buf.append(m)
      return }
    guard c == 117 else { throw e("E", s) }
    var u = try hex4()
    if (0xD800...0xDBFF).contains(u) { guard i + 1 < b.count, b[i] == 92, b[i + 1] == 117 else { throw e("SR", s) }
      i += 2
      let lo = try hex4()
      guard (0xDC00...0xDFFF).contains(lo) else { throw e("SR", s) }
      u = 0x10000 + ((u - 0xD800) << 10) + (lo - 0xDC00)
    } else if (0xDC00...0xDFFF).contains(u) { throw e("SR", s) }
    buf.append(contentsOf: String(Unicode.Scalar(u)!).utf8) }
  mutating func hex4() throws(E) -> UInt32 { guard i + 4 <= b.count, let s = String(bytes: b[i..<(i + 4)], encoding: .ascii), s.allSatisfy(\.isHexDigit), let v = UInt32(s, radix: 16) else { throw e("H") }
    i += 4
    return v }
}
struct JSONTreeItem: Identifiable, Sendable {
  static let summaryLimit = 1000
  let id: String, key: String?, index: Int?, value: JSONNode
  var label: String? { key ?? index.map { "[\($0)]" } }
  var copyText: String { if case .string(let s) = value { s } else { value.prettyPrinted() } }
  static func roots(for n: JSONNode) -> JSONKids { let r = Self(id: "", key: nil, index: nil, value: n)
    return r.children ?? JSONKids(s: .one(r)) }
  var children: JSONKids? { switch value { case .object(let m) where !m.isEmpty: JSONKids(s: .obj(m, id + ".")) case .array(let a) where !a.isEmpty: JSONKids(s: .arr(a, id + ".")) default: nil } }
  var summary: String { let n = Self.summaryLimit
    return switch value {
    case .object(let m): m.isEmpty ? "{}" : "{\(m.count)}"
    case .array(let a): a.isEmpty ? "[]" : "[\(a.count)]"
    case .string(let s): s.utf8.count > n && s.count > n ? String(JSONNode.string(String(s.prefix(n))).prettyPrinted().dropLast()) + "…" : value.prettyPrinted()
    case .number(let r): r.count > n ? String(r.prefix(n)) + "…" : r
    case .bool, .null: value.prettyPrinted() } }
}
struct JSONKids: RandomAccessCollection, Sendable {
  enum S: Sendable { case obj([(key: String, value: JSONNode)], String), arr([JSONNode], String), one(JSONTreeItem) }
  let s: S
  var startIndex: Int { 0 }
  var endIndex: Int { switch s { case .obj(let m, _): m.count case .arr(let a, _): a.count case .one: 1 } }
  subscript(i: Int) -> JSONTreeItem {
    switch s {
    case .obj(let m, let p): .init(id: p + "\(i)", key: m[i].key, index: nil, value: m[i].value)
    case .arr(let a, let p): .init(id: p + "\(i)", key: nil, index: i, value: a[i])
    case .one(let x): x } }
}
struct JSONTreeView: View {
  let roots: JSONKids
  var style = ViewerStyle()
  var body: some View { List(roots, children: \.children) { it in
      let c: Color = switch it.value { case .string: .green case .number: .blue case .bool: .orange case .null: .secondary case .object, .array: .primary }
      hBox(4) { if let l = it.label { Text(l + ":").sec }
        Text(it.summary).col(c).line1 }.font(style.font).contextMenu { lBtn("common.copyValue") { pbCopy(it.copyText) } } }.listStyle(.inset) }
}
