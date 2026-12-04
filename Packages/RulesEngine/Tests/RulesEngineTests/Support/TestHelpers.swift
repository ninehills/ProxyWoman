import Compression
import Foundation
import Testing
@testable import ProxyWomanCore

var fm: FileManager { .default }
let tHost = "api.ex.test", tWild = "*.ex.test", t0 = Date(timeIntervalSince1970: 1_700_000_000)
func d(_ s: String) -> Data { Data(s.utf8) }
func ct(_ v: String) -> HF { HF("Content-Type", v) }
func fail() { Issue.record() }
extension URL { func sub(_ p: String) -> URL { appendingPathComponent(p) } }
extension [HF] { func vs(_ n: String) -> [String] { values(for: n) } }
extension Data {
  mutating func u16(_ xs: UInt16...) { for x in xs { self += [UInt8(truncatingIfNeeded: x), UInt8(truncatingIfNeeded: x >> 8)] } }
  mutating func u32(_ xs: UInt32...) { for x in xs { u16(UInt16(truncatingIfNeeded: x), UInt16(truncatingIfNeeded: x >> 16)) } }
}
func mkd(_ u: URL) throws { try fm.createDirectory(at: u, withIntermediateDirectories: true) }
func tmpD(_ p: String = "pw") throws -> URL {
  let u = fm.temporaryDirectory.sub("\(p)-\(UUID().uuidString)")
  try mkd(u)
  return u
}
func rm(_ u: URL) { try? fm.removeItem(at: u) }
func wr(_ data: Data, _ u: URL) throws {
  try mkd(u.deletingLastPathComponent())
  try data.write(to: u, options: .atomic)
}
func mkLim(_ f: (inout Lim) -> Void) -> Lim {
  var l = Lim()
  f(&l)
  return l
}
func bud(_ l: Lim = Lim()) -> OFBud { OFBud(limits: l, freeDiskBytes: { _ in 1 << 40 }) }
func assets(_ u: URL, _ l: Lim = Lim(), _ b: OFBud? = nil) -> ManagedAssetStore { ManagedAssetStore(directory: u, limits: l, budgets: b ?? bud(l)) }
func repo(_ u: URL, _ l: Lim = Lim()) -> RuleRepository { RuleRepository(directory: u, assets: assets(u.sub("a"), l), limits: l) }
func dSet() -> DefaultTemplateSet { DefaultTemplateCatalog.build(groupName: { "\($0)" }, ruleName: { "\($0)" }) }
func tgt(_ h: String = tHost, m: String = "GET", path: String = "/v1/items") -> Target { Target(scheme: "https", host: h, port: 443, method: m, pathAndQuery: path) }
func req(_ hs: [HF] = []) -> Head { .request(tgt(), headers: hs) }
func res(_ st: Int = 200, _ hs: [HF] = []) -> Head { .response(status: st, reason: "OK", headers: hs) }
func row(_ f: CFld, _ op: ROp, _ v: String = "", _ n: String? = nil, ncs: Bool? = nil) -> RRow { RRow(field: f, name: n, op: op, value: v, nameCaseSensitive: ncs) }
func setH(_ dir: RDir = .request, _ n: String, _ v: String) -> AKind { .editHeaders(direction: dir, operations: [.set(name: n, value: v)]) }
func rule(
  id: UUID = UUID(), name: String = "r", gid: UUID? = nil, ord: Int = 0, occ: Occurrence = .any,
  rows: [RRow] = [RRow(field: .allSessions, op: .equals)], acts: [AKind]
) -> Rule {
  Rule(id: id, name: name, groupID: gid, order: ord, conditions: RCG(occurrence: occ, rows: rows), actions: acts.map { REAct($0) })
}
func sn(_ rs: [Rule], _ gs: [RGrp] = [], rev: UInt64 = 1) -> RSnap { RSnap(revision: rev, groups: gs, rules: rs) }
func flow(id: Int = 1, m: String = "GET", st: FlowState = .completed, code: Int? = 200, resH: [HF] = [], resB: Data = Data(), resRef: BodyRef? = nil) -> Flow {
  typealias MB = HTTPMessageBoundary
  func ms(_ b: MB, _ h: Head, _ s: HTTPBodySlice?, _ n: Int) -> HTTPMessageSnapshot { .init(boundary: b, head: h, body: s, bodyState: .complete, observedBytes: UInt64(n), transferState: .finished) }
  let sR = resRef ?? (resB.isEmpty ? nil : BodyRef.memory(resB)), sz = sR?.size ?? 0, sS = sR.map { HTTPBodySlice(ref: $0, offset: 0, count: $0.size) }
  var msgs: [MB: HTTPMessageSnapshot] = [.downstreamRequest: ms(.downstreamRequest, .request(tgt(m: m), headers: []), nil, 0)]
  if let code {
    let rh = res(code, resH)
    for b in [MB.upstreamResponse, .downstreamResponse] { msgs[b] = ms(b, rh, sS, sz) }
  }
  var f = Flow(id: id, startedAt: t0, scheme: "https", method: m, host: tHost, port: 443, path: "/v1/items", requestHeaders: [])
  (f.completedAt, f.statusCode, f.state, f.responseHeaders) = (st == .inProgress ? nil : t0.addingTimeInterval(0.05), code, st, resH)
  (f.responseBody, f.bytesReceived, f.messages) = (sR, sz, msgs)
  return f
}
func addB(_ dst: inout Data, _ src: UnsafeBufferPointer<UInt8>) -> Bool {
  dst += src
  return false
}
func feedB(_ x: Data, _ f: (UnsafeBufferPointer<UInt8>) throws -> Void) throws { for b in x { try [b].withUnsafeBufferPointer(f) } }
func gzip(_ x: Data) -> Data {
  var o = Data([0x1F, 0x8B, 0x08, 0, 0, 0, 0, 0, 0, 0xFF]) + cmp(x, COMPRESSION_ZLIB)
  o.u32(ZipArchive.crc32(x), UInt32(truncatingIfNeeded: x.count))
  return o
}
func cmp(_ x: Data, _ a: compression_algorithm) -> Data {
  let cap = max(x.count + 1024, 1024)
  var buf = [UInt8](repeating: 0, count: cap)
  let n = x.withU8 { s in buf.withUnsafeMutableBufferPointer { compression_encode_buffer($0.baseAddress!, cap, s.baseAddress ?? UnsafePointer<UInt8>(bitPattern: 1)!, x.count, nil, a) } }
  return Data(buf[0..<n])
}

struct ZipE {
  var n: [UInt8], d: Data, m: UInt16 = 0, fl: UInt16 = 0, crc: UInt32? = nil, ext: UInt32 = 0, by: UInt16 = 20
  init(_ name: String, _ data: Data, m: UInt16 = 0) { (n, d, self.m) = (Array(name.utf8), data, m) }
}
func mkZip(_ es: [ZipE]) -> Data {
  var o = Data(), cd = Data()
  let z = ZipArchive.self
  for e in es {
    let off = UInt32(o.count), pay = e.m == 8 ? cmp(e.d, COMPRESSION_ZLIB) : e.d
    let crc = e.crc ?? z.crc32(e.d), cs = UInt32(pay.count), sz = UInt32(e.d.count)
    o.u32(z.localSig)
    o.u16(20, e.fl, e.m, 0, 33)
    o.u32(crc, cs, sz)
    o.u16(UInt16(e.n.count), 0)
    o += e.n + pay
    cd.u32(z.cdSig)
    cd.u16(e.by, 20, e.fl, e.m, 0, 33)
    cd.u32(crc, cs, sz)
    cd.u16(UInt16(e.n.count), 0, 0, 0, 0)
    cd.u32(e.ext, off)
    cd += e.n
  }
  let off = UInt32(o.count), c = UInt16(es.count)
  o += cd
  o.u32(z.endSig)
  o.u16(0, 0, c, c)
  o.u32(UInt32(cd.count), off)
  o.u16(0)
  return o
}
