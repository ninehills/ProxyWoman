import CBodyCodec
import Compression
import Foundation

typealias U8Buf = UnsafeBufferPointer<UInt8>
typealias U8Sink = (U8Buf) throws -> Bool
private typealias CFail = BCodec.Failure
private typealias TFail = TCodec.Failure
private let codecBlk = 65_536
private func zc(_ ok: Bool, _ e: CFail = .corrupt) throws { if !ok { throw e } }
private func tc(_ ok: Bool, _ e: TFail = .badBytes) throws { if !ok { throw e } }
enum BodyContentCodec {
  public enum Failure: Error, Sendable, Equatable { case unsupported(String), corrupt, tooLarge }
  static func decode(_ d: Data, contentEncoding ce: String?, maxOutputBytes cap: Int) throws -> Data {
    let dec = try BodyDecomp(ce, cap)
    guard !d.isEmpty else { return d }
    return try drainData(min(d.count * 2, max(0, cap))) { try dec.drain(d, $0) }
  }
  static func hasRealEncoding(_ ce: String?) -> Bool { !codings(ce).isEmpty }
  static func codings(_ ce: String?) -> [String] {
    (ce ?? "").split(separator: ",").map { $0.trimWS.lo }.filter { !$0.isEmpty && $0 != "identity" }.map { $0 == "x-gzip" ? "gzip" : $0 }
  }
}
private func drainData(_ cap: Int = 0, _ body: (U8Sink) throws -> Void) throws -> Data {
  var out = Data(capacity: cap)
  try body { c in
    if let b = c.baseAddress, !c.isEmpty { out.append(b, count: c.count) }
    return false
  }
  return out
}
final class BodyDecomp {
  private let cap: Int, stages: [CodecStage]
  private var outN = 0, stopped = false
  init(_ ce: String?, _ cap: Int, layers: Int = 3) throws {
    let m = max(0, cap), cs = BCodec.codings(ce)
    self.cap = m
    for c in cs where !["gzip", "deflate", "br"].contains(c) { throw CFail.unsupported(c) }
    try zc(cs.count <= max(0, layers))
    stages = try cs.reversed().map { try CodecStage($0, m) }
  }
  func drain(_ d: Data, _ sink: U8Sink) throws {
    try d.withU8 { _ = try feed($0, sink) }
    try finish(sink)
  }
  @discardableResult
  func feed(_ b: U8Buf, _ sink: U8Sink) throws -> Bool {
    if stopped || b.isEmpty { return stopped }
    if stages.isEmpty {
      try zc(outN + b.count <= cap, .tooLarge)
      stopped = try emit(b, sink)
    } else { stopped = try push(0, b, sink) }
    return stopped
  }
  func finish(_ sink: U8Sink) throws {
    for i in stages.indices where !stopped {
      if try stages[i].finish({ try self.step(i + 1, $0, sink) }) { stopped = true }
    }
  }
  private func step(_ i: Int, _ b: U8Buf, _ sink: U8Sink) throws -> Bool { i == stages.count ? try emit(b, sink) : try push(i, b, sink) }
  private func emit(_ b: U8Buf, _ sink: U8Sink) throws -> Bool {
    outN += b.count
    return try sink(b)
  }
  private func push(_ i: Int, _ b: U8Buf, _ sink: U8Sink) throws -> Bool { try stages[i].feed(b) { try self.step(i + 1, $0, sink) } }
}
private final class CodecStage {
  private let cap: Int, isBr: Bool, isDef: Bool, buf = UnsafeMutablePointer<UInt8>.allocate(capacity: codecBlk)
  private var fed = false, outN = 0, done = false, zStr: OpaquePointer?, zHdr: [UInt8] = [], zWrap = false, adler: UInt32 = 1, trl: [UInt8] = []
  private var brStr: UnsafeMutablePointer<compression_stream>?
  init(_ coding: String, _ cap: Int) throws {
    (self.cap, isBr, isDef) = (cap, coding == "br", coding == "deflate")
    if isBr {
      let p = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
      p.initialize(to: .init(dst_ptr: buf, dst_size: 0, src_ptr: UnsafePointer(buf), src_size: 0, state: nil))
      guard compression_stream_init(p, COMPRESSION_STREAM_DECODE, COMPRESSION_BROTLI) == COMPRESSION_STATUS_OK else {
        p.deallocate()
        buf.deallocate()
        throw CFail.corrupt
      }
      brStr = p
    } else if !isDef {
      var st: Int32 = 0
      guard let s = pw_zlib_create(0, &st), st == Z_OK else {
        buf.deallocate()
        throw CFail.corrupt
      }
      zStr = s
    }
  }
  deinit {
    if let zStr { pw_zlib_destroy(zStr) }
    if let brStr {
      compression_stream_destroy(brStr)
      brStr.deallocate()
    }
    buf.deallocate()
  }
  private func emit(_ n: Int, _ sink: U8Sink) throws -> Bool {
    guard n > 0 else { return false }
    try zc(outN + n <= cap, .tooLarge)
    outN += n
    return try sink(U8Buf(start: buf, count: n))
  }
  func feed(_ b: U8Buf, _ sink: U8Sink) throws -> Bool {
    guard !b.isEmpty, let base = b.baseAddress else { return false }
    fed = true
    if isBr {
      try zc(!done)
      return try runBr(base, b.count, false, sink)
    }
    var off = 0
    if zStr == nil {
      off = min(2 - zHdr.count, b.count)
      zHdr += U8Buf(start: base, count: off)
      if zHdr.count < 2 { return false }
      zWrap = (Int(zHdr[0]) & 0x0f == 8) && (((Int(zHdr[0]) << 8) | Int(zHdr[1])) % 31 == 0)
      var st: Int32 = 0
      guard let s = pw_zlib_create(2, &st), st == Z_OK else { throw CFail.corrupt }
      zStr = s
      if !zWrap, try zHdr.withUnsafeBufferPointer({ try inflate($0.baseAddress, 2, false, sink) }) { return true }
    }
    return off < b.count ? try inflate(base + off, b.count - off, false, sink) : false
  }
  func finish(_ sink: U8Sink) throws -> Bool {
    guard fed else { return false }
    if isBr { return done ? false : try runBr(UnsafePointer(buf), 0, true, sink) }
    try zc(zStr != nil)
    if !done, try inflate(nil, 0, true, sink) { return true }
    try zc(isDef && zWrap ? (trl.isEmpty || (trl.count == 4 && trl.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } == adler)) : trl.isEmpty)
    return false
  }
  private func addTrl(_ p: UnsafePointer<UInt8>, _ n: Int) throws {
    try zc(isDef && zWrap && trl.count + n <= 4)
    trl += U8Buf(start: p, count: n)
  }
  private func inflate(_ base: UnsafePointer<UInt8>?, _ n: Int, _ fin: Bool, _ sink: U8Sink) throws -> Bool {
    if done {
      if let base, n > 0 { try addTrl(base, n) }
      return false
    }
    var off = 0
    while true {
      var cons = 0, prod = 0
      let rc = pw_zlib_inflate(zStr!, (base != nil && off < n) ? base! + off : nil, n - off, &cons, buf, codecBlk, &prod)
      off += cons
      if prod > 0 {
        if zWrap { adler = pw_zlib_adler32(adler, buf, prod) }
        if try emit(prod, sink) { return true }
      }
      if rc == Z_STREAM_END {
        done = true
        if let base, off < n { try addTrl(base + off, n - off) }
        return false
      }
      if rc == Z_OK, off < n || prod == codecBlk { continue }
      try zc(!fin && (rc == Z_OK || (rc == Z_BUF_ERROR && !(off < n && cons == 0 && prod == 0))))
      return false
    }
  }
  private func runBr(_ src: UnsafePointer<UInt8>, _ n: Int, _ fin: Bool, _ sink: U8Sink) throws -> Bool {
    let p = brStr!
    (p.pointee.src_ptr, p.pointee.src_size) = (src, n)
    let fl = fin ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
    while true {
      (p.pointee.dst_ptr, p.pointee.dst_size) = (buf, codecBlk)
      let bef = p.pointee.src_size, st = compression_stream_process(p, fl), prod = codecBlk - p.pointee.dst_size
      if try emit(prod, sink) { return true }
      if st == COMPRESSION_STATUS_END {
        done = true
        try zc(fin || p.pointee.src_size == 0)
        return false
      }
      try zc(st == COMPRESSION_STATUS_OK)
      if prod == 0 && (fin || p.pointee.src_size == bef) {
        try zc(!fin && bef == 0)
        return false
      }
    }
  }
}
private let textTypes: Set<String> = [
  "application/json", "application/xml", "application/javascript", "application/x-javascript",
  "application/ecmascript", "application/x-www-form-urlencoded", "application/graphql", "image/svg+xml",
]
enum BodyTextCodec {
  public enum Failure: Error, Sendable, Equatable { case badCharset, badBytes, cantEnc }
  static let streamCTs: Set<String> = ["text/event-stream", "application/x-ndjson", "application/stream+json", "application/ndjson", "application/jsonl"]
  static func isText(_ ct: String?, _ stream: Bool = false) -> Bool {
    guard let t = media(ct), !t.isEmpty, t != "multipart/x-mixed-replace", !t.hasPrefix("application/grpc") else { return false }
    if streamCTs.contains(t) { return stream }
    return t.hasPrefix("text/") || textTypes.contains(t) || (t.hasPrefix("application/") && (t.hasSuffix("+json") || t.hasSuffix("+xml")))
  }
  static func enc(_ ct: String?) -> String.Encoding? { TxtDec.cs(ct)?.enc }
  static func resolved(_ e: String.Encoding, _ d: Data) -> String.Encoding { e == .utf16 ? (d.starts(with: [0xff, 0xfe]) ? .utf16LittleEndian : .utf16BigEndian) : e }
  static func dec(_ d: Data, _ e: String.Encoding) throws -> String {
    let f = try effEnc(e, d.starts(with: [0xff, 0xfe]))
    if f == .utf16LittleEndian || f == .utf16BigEndian { try tc(d.count.isMultiple(of: 2)) }
    guard let s = String(data: d, encoding: f) else { throw TFail.badBytes }
    return s
  }
  static func enc(_ t: String, _ e: String.Encoding) throws -> Data {
    guard let d = t.data(using: try effEnc(e, t.unicodeScalars.first == "\u{feff}"), allowLossyConversion: false) else { throw TFail.cantEnc }
    return d
  }
  static func media(_ ct: String?) -> String? { ct?.split(separator: ";", maxSplits: 1).first?.trimWS.lo }
}
private func effEnc(_ e: String.Encoding, _ le: Bool) throws -> String.Encoding {
  switch e {
  case .utf8, .ascii, .isoLatin1, .utf16LittleEndian, .utf16BigEndian: e
  case .utf16: le ? .utf16LittleEndian : .utf16BigEndian
  default: throw TFail.badCharset
  }
}
private let gbEnc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
private let csMap: [String: TxtDec.Charset] = [
  "utf-8": .utf8, "utf8": .utf8, "us-ascii": .ascii, "ascii": .ascii, "iso-8859-1": .isoLatin1, "iso8859-1": .isoLatin1,
  "iso_8859-1": .isoLatin1, "latin1": .isoLatin1, "utf-16": .utf16Auto, "utf-16le": .utf16LE, "utf-16be": .utf16BE,
  "gbk": .gb18030, "gb2312": .gb18030, "gb18030": .gb18030, "x-gbk": .gb18030,
]
final class TxtDec {
  enum Charset: Equatable {
    case utf8, ascii, isoLatin1, utf16Auto, utf16LE, utf16BE, gb18030
    var zeroCopy: Bool { self == .utf8 || self == .ascii }
    var enc: String.Encoding? {
      switch self {
      case .utf8: .utf8
      case .ascii: .ascii
      case .isoLatin1: .isoLatin1
      case .utf16Auto: .utf16
      case .utf16LE: .utf16LittleEndian
      case .utf16BE: .utf16BigEndian
      case .gb18030: nil
      }
    }
  }
  let charset: Charset
  var isReadOnly: Bool { charset == .gb18030 }
  private var carry: [UInt8] = [], utf16LE: Bool?
  static func cs(_ ct: String?) -> Charset? {
    guard let ct else { return .utf8 }
    for param in ct.splits(";").dropFirst() {
      let p = param.splits("=", 1)
      if p.count == 2, p[0].trimWS.lo == "charset" { return csMap[p[1].trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'")).lo] }
    }
    return .utf8
  }
  init(_ ct: String?) throws {
    guard let p = Self.cs(ct) else { throw TFail.badCharset }
    (charset, utf16LE) = (p, p == .utf16LE ? true : (p == .utf16BE ? false : nil))
  }
  @discardableResult
  func feed(_ b: U8Buf, _ sink: U8Sink) throws -> Bool {
    guard !b.isEmpty, let base = b.baseAddress else { return false }
    return switch charset {
    case .ascii: try {
      try tc(!b.contains { $0 >= 0x80 })
      return try sink(b)
    }()
    case .isoLatin1: try emit(Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: b.count, deallocator: .none), .isoLatin1, sink)
    case .utf8: try feedUTF8(base, b.count, sink)
    case .utf16Auto, .utf16LE, .utf16BE: try feedUTF16(base, b.count, sink)
    case .gb18030: try feedGB(base, b.count, sink)
    }
  }
  func finish(_ sink: U8Sink) throws {
    guard !carry.isEmpty else { return }
    try tc(charset == .gb18030)
    let left = carry
    carry.removeAll(keepingCapacity: true)
    _ = try emit(Data(left), gbEnc, sink)
  }
  private func emit(_ d: Data, _ enc: String.Encoding, _ sink: U8Sink) throws -> Bool {
    guard !d.isEmpty else { return false }
    guard let t = String(data: d, encoding: enc) else { throw TFail.badBytes }
    return try withU8(t) { $0.isEmpty ? false : try sink($0) }
  }
  private func takeCarry(_ base: UnsafePointer<UInt8>, _ n: Int) -> [UInt8] {
    var src = carry
    carry.removeAll(keepingCapacity: true)
    src += U8Buf(start: base, count: n)
    return src
  }
  private func feedUTF8(_ base: UnsafePointer<UInt8>, _ n: Int, _ sink: U8Sink) throws -> Bool {
    func scan(_ ptr: UnsafePointer<UInt8>, _ len: Int) throws -> Bool {
      var end = len, back = len - 1
      while back >= 0 && (ptr[back] & 0xC0) == 0x80 && len - back < 4 { back -= 1 }
      if back >= 0 {
        let b0 = ptr[back], need = b0 < 0x80 ? 1 : (0xC2...0xDF).contains(b0) ? 2 : (0xE0...0xEF).contains(b0) ? 3 : (0xF0...0xF4).contains(b0) ? 4 : 0
        if need > 1 && len - back < need {
          end = back
          carry += U8Buf(start: ptr + back, count: len - back)
        }
      }
      guard end > 0 else { return false }
      let s = U8Buf(start: ptr, count: end)
      try tc(u8Str(s).utf8.elementsEqual(s))
      return try sink(s)
    }
    return carry.isEmpty ? try scan(base, n) : try takeCarry(base, n).withUnsafeBufferPointer { try scan($0.baseAddress!, $0.count) }
  }
  private func feedUTF16(_ base: UnsafePointer<UInt8>, _ n: Int, _ sink: U8Sink) throws -> Bool {
    let src = takeCarry(base, n)
    guard src.count >= 2 else {
      carry = src
      return false
    }
    let le = utf16LE ?? (src[0] == 0xFF && src[1] == 0xFE)
    utf16LE = le
    var cut = src.count & ~1
    if cut >= 2 {
      let lo = UInt16(src[cut - 2]), hi = UInt16(src[cut - 1])
      if (0xD800...0xDBFF).contains(le ? (lo | (hi << 8)) : ((lo << 8) | hi)) { cut -= 2 }
    }
    if cut < src.count { carry = Array(src[cut...]) }
    return cut > 0 ? try emit(Data(src[0..<cut]), le ? .utf16LittleEndian : .utf16BigEndian, sink) : false
  }
  private func feedGB(_ base: UnsafePointer<UInt8>, _ n: Int, _ sink: U8Sink) throws -> Bool {
    let src = takeCarry(base, n)
    var st = 0, last = 0
    for i in src.indices {
      let c = src[i]
      if (st == 0 || st == 2) && (0x81...0xFE).contains(c) { st += 1 }
      else if st == 1 && (0x30...0x39).contains(c) { st = 2 }
      else { (st, last) = (0, i + 1) }
    }
    if last < src.count { carry = Array(src[last...]) }
    return last > 0 ? try emit(Data(src[0..<last]), gbEnc, sink) : false
  }
}
enum BodyPeek: Equatable {
  case notCollected, empty, text(String), readOnlyText(String), evaluated(PredRep), skipped(RCode)
  static func decode(_ d: Data, _ hs: [HF], _ lim: Lim = Lim()) -> Self {
    guard !d.isEmpty else { return .empty }
    let ct = hs.hdr("content-type")
    guard TCodec.isText(ct) else { return .skipped(.bodySkippedNotText) }
    do {
      let dc = try BodyDecomp(hs.hdr("content-encoding"), lim.conditionBodyBytes), td = try TxtDec(ct)
      let out = try drainData { sink in
        try dc.drain(d) { try td.feed($0, sink) }
        try td.finish(sink)
      }
      guard !out.isEmpty else { return .empty }
      let t = u8Str(out)
      return td.isReadOnly ? .readOnlyText(t) : .text(t)
    } catch CFail.tooLarge { return .skipped(.bodyTooLarge) }
    catch { return .skipped(.bodySkippedNotText) }
  }
  func applying(_ steps: [BStep], _ ct: String? = nil, _ lim: Lim, _ c: PCache) -> Self {
    guard case .text(var t) = self, !steps.isEmpty else { return self }
    for s in steps {
      switch BodyRewriter.applyStep(s.action, t, ct, lim.conditionBodyBytes, c, strikes: false) {
      case .replaced(let r): t = r
      case .noMatch: break
      case .tooLong: return .skipped(.bodyTooLarge)
      case .timedOut, .disabled: return .skipped(.bodySkippedNotText)
      }
    }
    return .text(t)
  }
}
enum PeekPlan: Equatable { case collect, empty, skip(RCode) }
enum BodyPeekRules {
  static func classify(headers hs: [HF], knownLength: Int?, isHeadOrNoBody: Bool, limits lim: Lim) -> PeekPlan {
    let raw = hs.values(for: "transfer-encoding").isEmpty ? hs.hdr("content-length")?.trimWS : nil
    let len = knownLength ?? raw.flatMap { !$0.isEmpty && $0.utf8.allSatisfy(isDigit) ? (Int($0) ?? .max) : nil }
    if isHeadOrNoBody || len == 0 { return .empty }
    let ct = hs.hdr("content-type")
    if let t = TCodec.media(ct), TCodec.streamCTs.contains(t) || t == "multipart/x-mixed-replace" || t.hasPrefix("application/grpc") { return .skip(.bodySkippedStreaming) }
    if let len, len > lim.conditionBodyBytes { return .skip(.bodyTooLarge) }
    return TCodec.isText(ct) ? .collect : .skip(.bodySkippedNotText)
  }
}
extension RCode {
  static let bodyTooLarge = Self("bodyTooLarge"), bodySkippedOnDisk = Self("bodySkippedOnDisk"), bodySkippedStreaming = Self("bodySkippedStreaming")
}
