import CBodyCodec
import Compression
import Foundation

private typealias PE = RulePackError
typealias RPM = RulePackManifest
typealias RPP = RulePackPreview
typealias RPIP = RulePackImportPlan
private typealias ZipRec = (m: UInt16, crc: UInt32, st: Int, comp: Int, sz: Int)
private let mName = "manifest.json", rName = "rules.json"
private func badScalar(_ s: Unicode.Scalar) -> Bool {
  switch s.properties.generalCategory {
  case .format, .lineSeparator, .paragraphSeparator, .control, .surrogate, .unassigned, .privateUse: true
  default: false
  }
}
private func mapZip<T>(_ lim: Lim = Lim(), _ body: () throws -> T) throws -> T {
  do { return try body() } catch let e as ZipError { throw PE(e, limits: lim) }
}
private func assetPath(_ id: UUID) -> String { "assets/" + id.uuidString.lo }
private func assetID(_ n: String) -> UUID? {
  guard n.hasPrefix("assets/"), let id = UUID(uuidString: String(n.dropFirst(7))), assetPath(id) == n else { return nil }
  return id
}
private func zOk(_ c: Bool, _ e: ZipError = .corrupt) throws { if !c { throw e } }
private func pOk(_ c: Bool, _ e: PE) throws { if !c { throw e } }
enum ZipError: Error, Equatable {
  case entTooBig, invalidName, notZip, tooLarge, tooManyEntries, expTooBig, entBig(String)
  case badName(String), dupName(String), encrypted(String), badMethod(String)
  case symlinkOrSpecial(String), zip64, corrupt, badCRC(String), badSize(String), overlap
}
extension Data {
  fileprivate mutating func le16(_ xs: UInt16...) { for x in xs { self += [UInt8(truncatingIfNeeded: x), UInt8(truncatingIfNeeded: x >> 8)] } }
  fileprivate mutating func le32(_ xs: UInt32...) { for x in xs { le16(UInt16(truncatingIfNeeded: x), UInt16(truncatingIfNeeded: x >> 16)) } }
}
struct ZipArchive {
  struct Entry: Equatable { let name: String, compSize: Int, size: Int }
  static let localSig: UInt32 = 0x0403_4b50, cdSig: UInt32 = 0x0201_4b50, endSig: UInt32 = 0x0605_4b50
  let entries: [Entry]
  private let data: Data, recs: [String: ZipRec]
  static func crc32(_ d: Data) -> UInt32 { d.withU8 { r in r.baseAddress.map { pw_zlib_crc32(0, $0, r.count) } ?? 0 } }
  static func okName(_ n: String) -> Bool {
    !n.isEmpty && n.u8n <= 255 && !n.hasPrefix("/") && !n.contains("\\")
      && !n.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F || (0x80...0x9F).contains($0.value) }
      && !n.splits("/").contains { $0.isEmpty || $0 == "." || $0 == ".." }
  }
  static func write(_ entries: [(String, Data)]) throws -> Data {
    try zOk(entries.count < Int(UInt16.max), .entTooBig)
    var seen = Set<[UInt8]>(), out = Data(), cd = Data()
    let cap = Int(UInt32.max - 1)
    for (name, d) in entries {
      try zOk(okName(name) && seen.insert(name.utf8.map(asciiLo)).inserted, .invalidName)
      try zOk(d.count <= cap && out.count <= cap, .entTooBig)
      var buf = [UInt8](repeating: 0, count: max(0, d.count - 1))
      let n = d.count > 1 ? d.withU8 { s in
        buf.withUnsafeMutableBufferPointer { compression_encode_buffer($0.baseAddress!, d.count - 1, s.baseAddress!, d.count, nil, COMPRESSION_ZLIB) }
      } : 0
      let (m, pay): (UInt16, Data) = n > 0 && n < d.count ? (8, Data(buf[0..<n])) : (0, d)
      let nm = Data(name.utf8), off = out.count, ver: UInt16 = m == 8 ? 20 : 10
      var h = Data()
      h.le16(ver, nm.contains { $0 >= 0x80 } ? 0x0800 : 0, m, 0, 0x0021)
      h.le32(crc32(d), UInt32(pay.count), UInt32(d.count))
      h.le16(UInt16(nm.count), 0)
      out.le32(localSig)
      out += h + nm + pay
      cd.le32(cdSig)
      cd.le16(ver)
      cd += h
      cd.le16(0, 0, 0)
      cd.le32(0, UInt32(off))
      cd += nm
    }
    let cdOff = out.count
    try zOk(cdOff + cd.count + 22 <= cap, .entTooBig)
    out += cd
    out.le32(endSig)
    out.le16(0, 0, UInt16(entries.count), UInt16(entries.count))
    out.le32(UInt32(cd.count), UInt32(cdOff))
    out.le16(0)
    return out
  }
  static func open(_ d: Data, limits lim: Lim, entLim: (String) -> Int) throws -> Self {
    try zOk(d.count <= lim.packFileBytes, .tooLarge)
    try zOk(d.count >= 22, .notZip)
    let (es, rs) = try withoutActuallyEscaping(entLim) { el in try d.withUnsafeBytes { try parseZip($0, lim, el) } }
    return Self(entries: es, data: d, recs: rs)
  }
  func contents(of name: String) throws -> Data {
    guard let r = recs[name] else { throw ZipError.corrupt }
    let st = data.startIndex + r.st, en = st + r.comp
    try zOk(st >= data.startIndex && en <= data.endIndex)
    let pay = data[st..<en], out: Data
    if r.m == 0 {
      try zOk(pay.count == r.sz, .badSize(name))
      out = Data(pay)
    } else if r.m == 8 {
      try zOk(r.sz >= 0, .badSize(name))
      try zOk(!pay.isEmpty)
      var buf = Data(count: r.sz + 1), prod = 0
      let rc = pay.withU8 { s in buf.withUnsafeMutableBytes { d in pw_zlib_inflate_raw(s.baseAddress, s.count, d.bindMemory(to: UInt8.self).baseAddress, r.sz + 1, &prod) } }
      try zOk(prod <= r.sz, .badSize(name))
      try zOk(rc == Z_STREAM_END)
      try zOk(prod == r.sz, .badSize(name))
      out = buf.prefix(r.sz)
    } else { throw ZipError.badMethod(name) }
    try zOk(Self.crc32(out) == r.crc, .badCRC(name))
    return out
  }
}
private func parseZip(_ b: UnsafeRawBufferPointer, _ lim: Lim, _ entLim: (String) -> Int) throws -> ([ZipArchive.Entry], [String: ZipRec]) {
  let cnt = b.count, end = cnt - 22
  func u16(_ o: Int) -> UInt16 { UInt16(b[o]) | (UInt16(b[o + 1]) << 8) }
  func u32(_ o: Int) -> UInt32 { UInt32(u16(o)) | (UInt32(u16(o + 2)) << 16) }
  func chkExtra(_ o0: Int, _ n: Int, _ nm: String) throws {
    var o = o0, hi = o0 + n
    try zOk(o >= 0 && n >= 0 && hi <= cnt)
    while o < hi {
      try zOk(o + 4 <= hi)
      let tag = u16(o), nxt = o + 4 + Int(u16(o + 2))
      try zOk(nxt <= hi)
      try zOk(tag != 0x0001, .zip64)
      try zOk(tag != 0x9901, .encrypted(nm))
      o = nxt
    }
  }
  try zOk(end >= 0, .notZip)
  var abut = 0, sigs = 0
  for p in max(0, end - 65535)...end where u32(p) == ZipArchive.endSig {
    sigs += 1
    if Int(u32(p + 16)) + Int(u32(p + 12)) == p { abut += 1 }
  }
  try zOk(sigs > 0, .notZip)
  try zOk(u32(end) == ZipArchive.endSig)
  let d = u16(end + 4), dd = u16(end + 6), cd = u16(end + 8), tot = u16(end + 10)
  let dSz = u32(end + 12), dOff = u32(end + 16), n = Int(tot), dStart = Int(dOff), dEnd = dStart + Int(dSz)
  try zOk(![d, dd, cd, tot].contains(.max) && dSz != .max && dOff != .max && !(end >= 20 && u32(end - 20) == 0x0706_4b50), .zip64)
  try zOk(u16(end + 20) == 0 && d == 0 && dd == 0 && cd == tot)
  try zOk(n <= lim.packEntries, .tooManyEntries)
  try zOk(dEnd == end && abut == 1 && n * 46 <= Int(dSz))
  var entries: [ZipArchive.Entry] = [], recs: [String: ZipRec] = [:], seen = Set<String>(), ranges: [(Int, Int)] = [], exp = 0, cur = dStart
  for _ in 0..<n {
    try zOk(cur + 46 <= dEnd && u32(cur) == ZipArchive.cdSig)
    let fl = u16(cur + 8), meth = u16(cur + 10), crc = u32(cur + 16), comp = u32(cur + 20), uncomp = u32(cur + 24)
    let nLen = Int(u16(cur + 28)), xLen = Int(u16(cur + 30)), cmLen = Int(u16(cur + 32)), disk = u16(cur + 34), ext = u32(cur + 38), locOff = u32(cur + 42)
    let nSt = cur + 46, xSt = nSt + nLen, nxt = xSt + xLen + cmLen
    try zOk(nxt <= dEnd)
    try zOk(comp != .max && uncomp != .max && locOff != .max && disk != .max, .zip64)
    let nB = b[nSt..<xSt]
    guard nB.allSatisfy({ $0 < 0x80 }) || fl & 0x0800 != 0, let name = String(bytes: nB, encoding: .utf8),
      Array(name.utf8).elementsEqual(nB), ZipArchive.okName(name), !name.unicodeScalars.contains(where: badScalar) else { throw ZipError.badName(u8Str(nB)) }
    try zOk(fl & 0x2041 == 0, .encrypted(name))
    try zOk(fl & ~UInt16(0x080E) == 0 && cmLen == 0 && disk == 0)
    try zOk(meth == 0 || meth == 8, .badMethod(name))
    try chkExtra(xSt, xLen, name)
    let ft = (ext >> 16) & 0o170000, cSz = Int(comp), sz = Int(uncomp), loc = Int(locOff), hEnd = loc + 30
    try zOk((ft == 0 || ft == 0o100000) && ext & 0x10 == 0, .symlinkOrSpecial(name))
    try zOk(sz <= max(0, entLim(name)), .entBig(name))
    try zOk(meth == 0 ? cSz == sz : sz <= cSz * 1032 + 1032, .badSize(name))
    try zOk(hEnd <= dStart, .overlap)
    try zOk(u32(loc) == ZipArchive.localSig)
    let lN = Int(u16(loc + 26)), lX = Int(u16(loc + 28)), dBeg = hEnd + lN + lX, dFin = dBeg + cSz
    try zOk(dFin <= dStart, .overlap)
    try zOk(u16(loc + 6) == fl && u16(loc + 8) == meth && lN == nLen && b[hEnd..<(hEnd + lN)].elementsEqual(nB))
    try chkExtra(hEnd + lN, lX, name)
    let lCRC = u32(loc + 14), lC = u32(loc + 18), lU = u32(loc + 22), metaOK = lCRC == crc && lC == comp && lU == uncomp
    var rEnd = dFin
    if fl & 0x0008 != 0 {
      let flds = (dFin + 4 <= dStart && u32(dFin) == 0x0807_4b50) ? dFin + 4 : dFin
      rEnd = flds + 12
      try zOk(rEnd <= dStart, .overlap)
      try zOk(u32(flds) == crc && u32(flds + 4) == comp && u32(flds + 8) == uncomp && (metaOK || (lCRC == 0 && lC == 0 && lU == 0)))
    } else { try zOk(metaOK) }
    cur = nxt
    try zOk(seen.insert(name.lo).inserted, .dupName(name))
    let (nextExp, ov) = exp.addingReportingOverflow(sz)
    try zOk(!ov && nextExp <= lim.packExpandedBytes, .expTooBig)
    (exp, recs[name]) = (nextExp, (meth, crc, dBeg, cSz, sz))
    entries.append(.init(name: name, compSize: cSz, size: sz))
    ranges.append((loc, rEnd))
  }
  try zOk(cur == dEnd)
  var at = 0
  for r in ranges.sorted(by: { $0.0 < $1.0 }) {
    try zOk(r.0 >= at, .overlap)
    try zOk(r.0 == at)
    at = r.1
  }
  try zOk(at == dStart)
  return (entries, recs)
}
public enum RulePackError: Error, Sendable, Equatable {
  case exportTooLarge, nothingToExport, notAPack, notThisFormat, newerVersion(Int), undecodableContent
  case tooLarge(limit: Int), tooManyEntries, expTooBig, assetTooLarge(limit: Int)
  case unsafeEntry, unexpectedEntry, duplicateEntry, encrypted, unsupportedCompression, symlink, corrupt
  case invalidRule(index: Int), invalidStructure, directoryMapping, missingAsset, assetMismatch
  case tooManyRules(have: Int, limit: Int), saveFailed, readFailed, cancelled, farxUnsupported
  init(_ z: ZipError, limits l: Lim = Lim()) {
    self = switch z {
    case .entTooBig: .exportTooLarge
    case .invalidName, .badName: .unsafeEntry
    case .notZip: .notAPack
    case .tooLarge, .zip64: .tooLarge(limit: l.packFileBytes)
    case .tooManyEntries: .tooManyEntries
    case .expTooBig: .expTooBig
    case .entBig(let n): n == mName ? .tooLarge(limit: l.packManifestBytes) : n == rName ? .tooLarge(limit: l.configBytes) : assetID(n) != nil ? .assetTooLarge(limit: l.packAssetBytes) : .unexpectedEntry
    case .dupName: .duplicateEntry
    case .encrypted: .encrypted
    case .badMethod: .unsupportedCompression
    case .symlinkOrSpecial: .symlink
    case .corrupt, .badCRC, .badSize, .overlap: .corrupt
    }
  }
}
struct RulePackManifest: Codable, Equatable {
  static let format = "proxywoman-rules", schemaVer = 1, rulesVer = 4
  var format = Self.format, schema = Self.schemaVer, rulesSchema = Self.rulesVer, app = "ProxyWoman"
  var appVersion, exportedAt: String
  var groupCount, ruleCount, assetCount: Int
}
private struct PackBody: Codable {
  struct Asset: Codable { var id: UUID, displayName: String, size: Int64 }
  var groups: [RGrp], rules: [Rule], assets: [Asset]
}
public struct RulePackPreview: Sendable {
  struct AssetEntry: Equatable { var id: UUID, displayName: String, size: Int64, entryName: String }
  var manifest: RPM, groups: [RGrp], rules: [Rule], assets: [AssetEntry], ignoredAssetCount: Int
  fileprivate let archive: ZipArchive?
  func assetData(_ e: AssetEntry) throws -> Data {
    guard let archive else { throw PE.missingAsset }
    let d = try mapZip { try archive.contents(of: e.entryName) }
    try pOk(Int64(d.count) == e.size, .assetMismatch)
    return d
  }
}
enum RulePackReader {
  static func inspect(fileAt url: URL, limits lim: Lim) throws -> RPP {
    try pOk(url.pathExtension.lo != "farx", .farxUnsupported)
    guard let a = try? FileManager.default.attributesOfItem(atPath: url.path), a[.type] as? FileAttributeType == .typeRegular, let sz = a[.size] as? NSNumber else { throw PE.readFailed }
    try pOk(sz.int64Value <= Int64(lim.packFileBytes), .tooLarge(limit: lim.packFileBytes))
    guard let d = try? Data(contentsOf: url) else { throw PE.readFailed }
    return try inspect(d, limits: lim)
  }
  static func inspect(_ data: Data, limits lim: Lim) throws -> RPP {
    struct Probe: Decodable { var format: String, schema: Int, rulesSchema: Int }
    let fb = lim.fieldBytes, ab = lim.packAssetBytes
    let arch = try mapZip(lim) { try ZipArchive.open(data, limits: lim) { $0 == mName ? lim.packManifestBytes : $0 == rName ? lim.configBytes : assetID($0) != nil ? ab : 0 } }
    let es = arch.entries, names = Set(es.map(\.name))
    try pOk(es.allSatisfy { $0.name == mName || $0.name == rName || assetID($0.name) != nil }, .unexpectedEntry)
    try pOk(names.count == es.count, .duplicateEntry)
    try pOk(names.contains(mName) && names.contains(rName), .notThisFormat)
    let mData = try mapZip(lim) { try arch.contents(of: mName) }, dec = JSONDecoder()
    guard let pr = try? dec.decode(Probe.self, from: mData), pr.format == RPM.format else { throw PE.notThisFormat }
    try pOk(pr.schema <= RPM.schemaVer, .newerVersion(pr.schema))
    try pOk(pr.rulesSchema <= RPM.rulesVer, .newerVersion(pr.rulesSchema))
    guard pr.schema == RPM.schemaVer, pr.rulesSchema == RPM.rulesVer, let man = try? dec.decode(RPM.self, from: mData) else { throw PE.notThisFormat }
    guard let ct = try? dec.decode(PackBody.self, from: try mapZip(lim) { try arch.contents(of: rName) }) else { throw PE.undecodableContent }
    try pOk(ct.rules.count <= lim.ruleCount, .tooManyRules(have: ct.rules.count, limit: lim.ruleCount))
    for (i, r) in ct.rules.enumerated() { try pOk((try? r.validate(limits: lim)) != nil && (r.note?.u8n ?? 0) <= fb, .invalidRule(index: i)) }
    var stLim = lim
    stLim.groupDepth = .max
    try pOk(ct.groups.count <= lim.packGroups && ct.groups.allSatisfy { $0.name.u8n <= fb }
      && (try? RSnap(revision: 0, groups: ct.groups, rules: ct.rules).chkStruct(stLim)) != nil, .invalidStructure)
    var ref = Set<UUID>(), recs: [UUID: PackBody.Asset] = [:]
    for a in ct.rules.flatMap(\.actions) {
      if case .returnDirectory = a.kind { throw PE.directoryMapping }
      if case .returnFile(let f) = a.kind { ref.insert(f.assetID) }
    }
    for r in ct.assets { try pOk(recs.updateValue(r, forKey: r.id) == nil, .invalidStructure) }
    let sizes = dict(es.map { ($0.name, $0.size) })
    try pOk(!names.contains { assetID($0).map { recs[$0] == nil } ?? false }, .unexpectedEntry)
    let assets: [RPP.AssetEntry] = try ref.sorted { $0.uuidString < $1.uuidString }.map { id in
      let nm = assetPath(id)
      guard let rec = recs[id], let sz = sizes[nm] else { throw PE.missingAsset }
      try pOk(rec.size == Int64(sz), .assetMismatch)
      try pOk(sz <= ab, .assetTooLarge(limit: ab))
      var out = String.UnicodeScalarView(), n = 0
      for s in rec.displayName.unicodeScalars where !badScalar(s) && s != "/" && s != "\\" {
        let w = String(s).u8n
        guard n + w <= fb else { break }
        out.append(s)
        n += w
      }
      return .init(id: id, displayName: String(out).trimWS, size: rec.size, entryName: nm)
    }
    return .init(manifest: man, groups: ct.groups, rules: ct.rules, assets: assets, ignoredAssetCount: recs.count - ref.count, archive: arch)
  }
}
public struct SkippedRule: Sendable, Equatable {
  public enum Reason: Sendable, Equatable { case directoryMapping, assetUnavailable, assetTooLarge, noteTooLong }
  var ruleID: UUID, name: String, reason: Reason
}
public struct RulePackExport: Sendable { var data: Data, skipped: [SkippedRule], ruleCount: Int, groupCount: Int }
enum RulePackExporter {
  static func export(groups gs: [RGrp], rules rs: [Rule], selection sel: Set<UUID>?, assets: ManagedAssetStore, limits lim: Lim, appVersion appVer: String, now: Date) async throws -> RulePackExport {
    func detach(_ l: [RGrp], _ known: Set<UUID>) -> [RGrp] { l.mapMut { _, g in if let p = g.parentID, !known.contains(p) { g.parentID = nil } } }
    let chG: [RGrp], chR: [Rule]
    if let sel {
      var kids: [UUID: [UUID]] = [:], inc = Set<UUID>(), stk = gs.map(\.id).filter(sel.contains)
      for g in gs { if let p = g.parentID { kids[p, default: []].append(g.id) } }
      while let id = stk.popLast() { if inc.insert(id).inserted { stk += kids[id] ?? [] } }
      (chG, chR) = (detach(gs.filter { inc.contains($0.id) }, inc), rs.filter { sel.contains($0.id) || ($0.groupID.map(inc.contains) ?? false) })
    } else { (chG, chR) = (detach(gs, Set(gs.map(\.id))), rs) }
    let expGIDs = Set(chG.map(\.id))
    try pOk(chG.allSatisfy { $0.name.u8n <= lim.fieldBytes }, .exportTooLarge)
    var skipped: [SkippedRule] = [], keptR: [Rule] = [], recs: [UUID: PackBody.Asset] = [:], pays: [UUID: Data] = [:], exp = 0
    for var r in chR {
      try chkCancel()
      var fail: SkippedRule.Reason? = r.actions.contains { if case .returnDirectory = $0.kind { true } else { false } } ? .directoryMapping
        : (r.note?.u8n ?? 0) > lim.fieldBytes ? .noteTooLong : nil
      var stage: [(UUID, PackBody.Asset, Data)] = [], sExp = exp
      for a in r.actions where fail == nil {
        guard case .returnFile(let f) = a.kind, pays[f.assetID] == nil, !stage.contains(where: { $0.0 == f.assetID }) else { continue }
        if let asset = await assets.asset(f.assetID) {
          if asset.size < 0 || asset.size > Int64(lim.packAssetBytes) { fail = .assetTooLarge }
          else {
            try pOk(sExp + Int(asset.size) <= lim.packExpandedBytes, .exportTooLarge)
            if let lease = try? await assets.lease(f.assetID), lease.size == asset.size, let d = try await lease.readAll(Int(asset.size), lim.ioChunkBytes) {
              stage.append((f.assetID, .init(id: f.assetID, displayName: asset.displayName, size: Int64(d.count)), d))
              sExp += d.count
            } else { fail = .assetUnavailable }
          }
        } else { fail = .assetUnavailable }
      }
      if let fail {
        skipped.append(.init(ruleID: r.id, name: r.name, reason: fail))
        continue
      }
      for (id, rec, d) in stage { (recs[id], pays[id]) = (rec, d) }
      exp = sExp
      if let gid = r.groupID, !expGIDs.contains(gid) { r.groupID = nil }
      keptR.append(r)
    }
    try pOk(!chG.isEmpty || !keptR.isEmpty, .nothingToExport)
    let ids = pays.keys.sorted { assetPath($0) < assetPath($1) }
    try pOk(2 + ids.count <= lim.packEntries, .exportTooLarge)
    let mData = try toJSON(RPM(rulesSchema: RStore.schemaVer, appVersion: appVer, exportedAt: now.formatted(.iso8601), groupCount: chG.count, ruleCount: keptR.count, assetCount: ids.count))
    let cData = try toJSON(PackBody(groups: chG, rules: keptR, assets: ids.map { recs[$0]! }))
    try pOk(exp + mData.count + cData.count <= lim.packExpandedBytes, .exportTooLarge)
    let data = try mapZip(lim) { try ZipArchive.write([(mName, mData), (rName, cData)] + ids.map { (assetPath($0), pays[$0]!) }) }
    try pOk(data.count <= lim.packFileBytes, .exportTooLarge)
    return .init(data: data, skipped: skipped, ruleCount: keptR.count, groupCount: chG.count)
  }
}
public struct RulePackImportPlan: Sendable, Equatable {
  public struct PlannedAsset: Sendable, Equatable { var newID: UUID, oldID: UUID, displayName: String, size: Int64, entryName: String }
  var wrapper: RGrp, groups: [RGrp], rules: [Rule], assets: [PlannedAsset]
  var importedRuleCount: Int, importedGroupCount: Int, liftedGroupCount: Int, breakpointRuleCount: Int, ignoredAssetCount: Int
}
enum RulePackTransform {
  static func plan(_ pv: RPP, into ex: RSnap, wrapperName wrapName: String, limits lim: Lim, breakpointsLive bpLive: Bool, idGenerator gen: () -> UUID = UUID.init) throws -> RPIP {
    let gs = pv.groups, rs = pv.rules, have = ex.rules.count + rs.count
    try pOk(have <= max(lim.ruleCount, ex.rules.count), .tooManyRules(have: have, limit: lim.ruleCount))
    var taken = Set(ex.groups.map(\.id)).union(ex.rules.map(\.id))
    func fresh() -> UUID {
      while true {
        let id = gen()
        if taken.insert(id).inserted { return id }
      }
    }
    let wrapID = fresh(), gMap = dict(gs.map { ($0.id, fresh()) }), rIDs = rs.map { _ in fresh() }
    let assets: [RPIP.PlannedAsset] = pv.assets.map { .init(newID: fresh(), oldID: $0.id, displayName: $0.displayName, size: $0.size, entryName: $0.entryName) }
    let aMap = dict(assets.map { ($0.oldID, $0.newID) }), maxD = lim.groupDepth - 1, oldG = gs.indexBy(\.id)
    try pOk(maxD >= 1 || gs.isEmpty, .invalidStructure)
    var effP: [UUID: UUID?] = [:], effD: [UUID: Int] = [:], lifted = 0
    func resolve(_ id: UUID, _ trail: Set<UUID>) throws {
      if effD[id] != nil { return }
      guard let g = oldG[id], !trail.contains(id) else { throw PE.invalidStructure }
      var p = g.parentID
      if let pid = p { try resolve(pid, trail.union([id])) }
      let orig = p
      while let pid = p, effD[pid]! >= maxD { p = effP[pid]! }
      if p != orig { lifted += 1 }
      (effP[id], effD[id]) = (p, (p.map { effD[$0]! } ?? 0) + 1)
    }
    for g in gs { try resolve(g.id, []) }
    var kids: [UUID?: [(o: Int, isG: Bool, i: Int, id: UUID)]] = [:], ord: [UUID: Int] = [:]
    for (i, g) in gs.enumerated() { kids[effP[g.id]!, default: []].append((g.order, true, i, g.id)) }
    for (i, r) in rs.enumerated() {
      if let g = r.groupID { try pOk(oldG[g] != nil, .invalidStructure) }
      kids[r.groupID, default: []].append((r.order, false, i, r.id))
    }
    for list in kids.values {
      for (pos, c) in list.sorted(by: { ($0.o, $0.i, $0.isG ? 1 : 0) < ($1.o, $1.i, $1.isG ? 1 : 0) }).enumerated() { ord[c.id] = pos }
    }
    let impG = gs.mapMut { _, g in (g.id, g.parentID, g.order) = (gMap[g.id]!, effP[g.id]!.map { gMap[$0]! } ?? wrapID, ord[g.id]!) }
    var bpCnt = 0
    let impR = try rs.mapMut { i, r in
      (r.id, r.groupID, r.order) = (rIDs[i], r.groupID.map { gMap[$0]! } ?? wrapID, ord[r.id]!)
      for j in r.actions.indices {
        if case .returnFile(var f) = r.actions[j].kind {
          guard let m = aMap[f.assetID] else { throw PE.missingAsset }
          f.assetID = m
          r.actions[j].kind = .returnFile(f)
        }
      }
      if !bpLive, r.enabled, r.actions.contains(where: { if case .breakpoint = $0.kind { true } else { false } }) { (r.enabled, bpCnt) = (false, bpCnt + 1) }
    }
    let wrapper = RGrp(id: wrapID, name: wrapName, enabled: false, parentID: nil, order: 0)
    let groups = ex.groups.mapMut { _, g in if g.parentID == nil { g.order += 1 } } + [wrapper] + impG
    let rules = ex.rules.mapMut { _, r in if r.groupID == nil { r.order += 1 } } + impR
    try pOk((try? RSnap(revision: ex.revision, groups: groups, rules: rules).chkStruct(lim)) != nil, .invalidStructure)
    return .init(wrapper: wrapper, groups: groups, rules: rules, assets: assets,
      importedRuleCount: rs.count, importedGroupCount: gs.count, liftedGroupCount: lifted, breakpointRuleCount: bpCnt, ignoredAssetCount: pv.ignoredAssetCount)
  }
}
