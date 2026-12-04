import Darwin
import Foundation
import os

public struct OwnedFileError: Error, Equatable, Sendable {
  public enum Code: String, Sendable, Equatable {
    case notRegularFile, sourceChanged, shortRead, fileTooLarge, capacityExceeded, insufficientDiskSpace
    case ioFailure, cancelled, unknownAsset, assetUnavailable, operationInFlight, chunkTooLarge, lengthMismatch, invalidName
  }
  var code: Code, errno: Int32? = nil
  init(_ c: Code, errno e: Int32? = nil) { (code, errno) = (c, e) }
  public static func == (l: Self, r: Self) -> Bool { l.code == r.code }
}
private typealias OF = OwnedFiles
typealias BCat = BudgetCat
private let fRO = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, fDir = O_RDONLY | O_DIRECTORY | O_CLOEXEC
private func ofErr(_ c: OFErr.Code, _ e: Int32? = nil) -> OFErr { .init(c, errno: e) }
private func ioErr() -> OFErr { .init(.ioFailure, errno: errno) }
private func chk(_ ok: Bool, _ c: OFErr.Code, _ e: Int32? = nil) throws { if !ok { throw ofErr(c, e) } }
private func openFD(_ p: String, _ fl: Int32, _ m: mode_t? = nil, eloop: Bool = false) throws -> Int32 {
  let fd = p.withCString { c in m.map { open(c, fl, $0) } ?? open(c, fl) }
  guard fd >= 0 else { throw (eloop && errno == ELOOP) ? ofErr(.notRegularFile) : ioErr() }
  return fd
}
private func statOf(_ p: String, follow: Bool = false) -> stat? {
  var st = stat()
  return (follow ? p.withCString { stat($0, &st) } : p.withCString { lstat($0, &st) }) == 0 ? st : nil
}
func fStat(_ fd: Int32) -> stat? {
  var st = stat()
  return fstat(fd, &st) == 0 ? st : nil
}
func isOwned(_ st: stat, _ kind: mode_t) -> Bool { st.st_mode & S_IFMT == kind && st.st_uid == getuid() }
private func ioLoop(_ tot: Int, _ zero: OFErr.Code? = nil, _ step: (Int, Int) -> Int) throws {
  var done = 0
  while done < tot {
    let n = step(done, tot - done)
    if n < 0 {
      if errno == EINTR { continue }
      throw ofErr(zero == nil && errno == ENOSPC ? .insufficientDiskSpace : .ioFailure, errno)
    }
    if n == 0, let z = zero { throw ofErr(z) }
    done += n
  }
}
typealias OwnedFileRunner = @Sendable (@escaping @Sendable (_ active: Bool) -> Void) -> Void
enum OwnedFileRunners {
  static func serialQueue(label: String) -> OFRun {
    let q = DispatchQueue(label: label, qos: .utility)
    return { w in q.async { w(true) } }
  }
}
struct RegularFileIdentity: Equatable { var device: Int32, inode: UInt64, size: Int64, modifiedSeconds: Int, modifiedNanoseconds: Int }
struct RegularFileCopy: Sendable {
  var source: URL, directory: URL, tempName: String, finalName: String, chunkBytes: Int, budgets: OFBud, isCancelled: @Sendable () -> Bool
  static func inspect(_ u: URL) throws -> FileID {
    let o = try OF.openRegular(u)
    close(o.descriptor)
    return o.identity
  }
  func run(expected: FileID) throws {
    let o = try OF.openRegular(source)
    defer { close(o.descriptor) }
    try chk(o.identity == expected, .sourceChanged)
    try OF.atomicWrite(tempName, finalName, directory, { out in
      try OF.copyContents(o.descriptor, expected, out, directory, chunkBytes, budgets, isCancelled)
      try chk(!isCancelled(), .cancelled)
    })
  }
}
private func ofPath(_ n: String, _ d: URL) throws -> String {
  try chk(!n.isEmpty && n != "." && n != ".." && n.u8n <= 255 && n.utf8.allSatisfy { $0 == 45 || $0 == 95 || $0 == 46 || isDigit($0) || isAlpha($0) }, .invalidName)
  return d.appendingPathComponent(n).path
}
enum OwnedFiles {
  static func run<T: Sendable>(on r: OFRun, _ body: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { c in r { c.resume(with: $0 ? Result { try body() } : .failure(ofErr(.cancelled))) } }
  }
  static func preparePrivateDirectory(_ dir: URL) throws {
    let p = dir.path
    if mkdir(p, 0o700) != 0, errno != EEXIST { throw ioErr() }
    guard let st = statOf(p) else { throw ioErr() }
    try chk(isOwned(st, S_IFDIR), .notRegularFile)
    if st.st_mode & 0o777 != 0o700, chmod(p, 0o700) != 0 { throw ioErr() }
  }
  static func openRegular(_ u: URL) throws -> (descriptor: Int32, identity: FileID) {
    let fd = try openFD(u.path, fRO, eloop: true)
    do { return (fd, try identity(of: fd)) } catch {
      close(fd)
      throw error
    }
  }
  static func identity(of fd: Int32) throws -> FileID {
    guard let st = fStat(fd) else { throw ioErr() }
    try chk(st.st_mode & S_IFMT == S_IFREG, .notRegularFile)
    return .init(device: st.st_dev, inode: st.st_ino, size: Int64(st.st_size), modifiedSeconds: st.st_mtimespec.tv_sec, modifiedNanoseconds: st.st_mtimespec.tv_nsec)
  }
  static func createExclusive(_ n: String, in d: URL) throws -> Int32 { try openFD(try ofPath(n, d), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600) }
  static func openOwned(_ n: String, in d: URL) throws -> (descriptor: Int32, identity: FileID) { try openRegular(URL(fileURLWithPath: try ofPath(n, d))) }
  static func writeAll(_ fd: Int32, _ b: UnsafeRawBufferPointer) throws { try ioLoop(b.count) { write(fd, b.baseAddress! + $0, $1) } }
  static func preadExact(_ fd: Int32, _ b: UnsafeMutableRawBufferPointer, _ offset: Int64) throws { try ioLoop(b.count, .shortRead) { pread(fd, b.baseAddress! + $0, $1, off_t(offset) + off_t($0)) } }
  static func atomicWrite(_ tmp: String, _ fin: String, _ d: URL, _ body: (Int32) throws -> Void, _ preSync: () throws -> Void = {}, _ preRen: () throws -> Void = {}) throws {
    try preparePrivateDirectory(d)
    let out = try createExclusive(tmp, in: d)
    var ok = false
    defer {
      close(out)
      if !ok { unlinkOwned(tmp, in: d) }
    }
    try body(out)
    try preSync()
    try sync(out, full: true)
    try preRen()
    try rename(tmp, to: fin, in: d)
    ok = true
    try? syncDir(d, full: true)
  }
  static func copyContents(_ src: Int32, _ exp: FileID, _ dst: Int32, _ d: URL, _ chunk: Int, _ b: OFBud, _ isC: () -> Bool = { false }) throws {
    let step = max(1, chunk), buf = UnsafeMutableRawBufferPointer.allocate(byteCount: step, alignment: 16)
    defer { buf.deallocate() }
    var off: Int64 = 0
    while off < exp.size {
      try chk(!isC(), .cancelled)
      let n = Int(min(Int64(step), exp.size - off)), r = try b.resIO(n)
      defer { r.release() }
      try b.ensureFreeDisk(in: d, adding: Int64(n))
      let s = UnsafeMutableRawBufferPointer(rebasing: buf[0..<n])
      try preadExact(src, s, off)
      try writeAll(dst, UnsafeRawBufferPointer(s))
      off += Int64(n)
    }
    var probe: UInt8 = 0
    try chk(pread(src, &probe, 1, off_t(off)) == 0 && (try identity(of: src)) == exp, .sourceChanged)
  }
  static func sync(_ fd: Int32, full: Bool = false) throws { if !(full && fcntl(fd, F_FULLFSYNC) == 0) && fsync(fd) != 0 { throw ioErr() } }
  static func syncDir(_ d: URL, full: Bool = false) throws {
    let fd = try openFD(d.path, fDir)
    defer { close(fd) }
    try sync(fd, full: full)
  }
  static func sweep(_ d: URL, keep: Set<String> = [], isOwnedName: (String) -> Bool) {
    guard let ds = statOf(d.path), isOwned(ds, S_IFDIR), ds.st_mode & 0o777 == 0o700, let ns = try? FileManager.default.contentsOfDirectory(atPath: d.path) else { return }
    for n in ns where !keep.contains(n) && isOwnedName(n) {
      if let st = statOf(d.appendingPathComponent(n).path), isOwned(st, S_IFREG) { unlinkOwned(n, in: d) }
    }
  }
  static func isUUIDName(_ n: String, prefix: String = "", suffix: String = "") -> Bool {
    guard n.hasPrefix(prefix), n.hasSuffix(suffix), n.count > prefix.count + suffix.count else { return false }
    let s = String(n.dropFirst(prefix.count).dropLast(suffix.count))
    return UUID(uuidString: s)?.uuidString == s
  }
  static func rename(_ from: String, to: String, in d: URL) throws {
    let a = try ofPath(from, d), b = try ofPath(to, d)
    if a.withCString({ s in b.withCString { Darwin.rename(s, $0) } }) != 0 { throw ioErr() }
  }
  static func unlinkOwned(_ n: String, in d: URL) { if let p = try? ofPath(n, d) { _ = p.withCString { unlink($0) } } }
}
final class OwnedFileLease: Sendable {
  let size: Int64, id: UUID
  private let fd: Int32, chunk: Int, budgets: OFBud, runner: OFRun, onRel: @Sendable () -> Void
  private let st = RLock((canc: false, closed: false, busy: false))
  init(id: UUID, size: Int64, descriptor: Int32, chunkBytes: Int, budgets: OFBud, runner: @escaping OFRun, onRelease: @escaping @Sendable () -> Void = {}) {
    (self.id, self.size, fd, chunk, self.budgets, self.runner, onRel) = (id, size, descriptor, max(1, chunkBytes), budgets, runner, onRelease)
  }
  deinit { finish() }
  func read(offset: Int64, maxBytes: Int) async throws -> Data {
    try chk(offset >= 0 && offset <= size, .ioFailure, EINVAL)
    let n = Int(min(Int64(max(0, min(maxBytes, chunk))), size - offset))
    try st.withLock {
      try chk(!$0.canc && !$0.closed, .cancelled)
      try chk(!$0.busy, .operationInFlight)
      $0.busy = true
    }
    defer {
      if st.withLock({
        $0.busy = false
        return $0.canc && !$0.closed
      }) { finish() }
    }
    guard n > 0 else { return Data() }
    let res = try budgets.resIO(n), fd = self.fd
    defer { res.release() }
    return try await OF.run(on: runner) {
      var d = Data(count: n)
      try d.withUnsafeMutableBytes { try OF.preadExact(fd, $0, offset) }
      return d
    }
  }
  func readAll(_ cap: Int, _ chunkBytes: Int) async throws -> Data? {
    defer { cancel() }
    guard size <= Int64(cap) else { return nil }
    let step = max(1, min(chunkBytes, 65_536))
    var d = Data(capacity: Int(size))
    while Int64(d.count) < size {
      try chkCancel()
      guard let nxt = try? await read(offset: Int64(d.count), maxBytes: step), !nxt.isEmpty else {
        try chkCancel()
        return nil
      }
      d += nxt
      if d.count > cap { return nil }
    }
    return Int64(d.count) == size ? d : nil
  }
  func cancel() {
    if st.withLock({
      $0.canc = true
      return !$0.busy && !$0.closed
    }) { finish() }
  }
  private func finish() {
    guard st.withLock({ s in
      defer { s.closed = true }
      return !s.closed
    }) else { return }
    close(fd)
    onRel()
  }
}
enum BudgetCat: String, Hashable, CaseIterable { case asset, breakpoint, compose, io, editor, bodyScan }
public final class OwnedFileBudgets: Sendable {
  struct Snapshot: Equatable {
    var bytes: [BCat: Int64], peak: [BCat: Int64]
    var reservedBytes: Int64 { bytes.values.reduce(0, +) }
  }
  private let caps: [BCat: Int64], minFree: Int64, freeDisk: @Sendable (URL) -> Int64?
  private let st = RLock((b: [BCat: Int64](), p: [BCat: Int64]()))
  init(limits l: Lim, freeDiskBytes: @escaping @Sendable (URL) -> Int64? = volFree) {
    caps = [.asset: l.assetStoreBytes, .breakpoint: l.breakpointSpoolBytes, .compose: l.composeSpoolBytes, .io: l.ioBufferBytes, .editor: l.editorMemoryBytes, .bodyScan: l.bodyScanMemoryBytes].mapValues { Int64(max(0, $0)) }
    (minFree, freeDisk) = (Int64(max(0, l.minimumFreeDiskBytes)), freeDiskBytes)
  }
  func resIO(_ n: Int) throws -> OwnedFileReservation { try reserve(category: .io, bytes: Int64(n)) }
  func reserve(category c: BCat, bytes n: Int64) throws -> OwnedFileReservation {
    try bump(c, n, true)
    return .init(self, c, n)
  }
  func resExisting(category c: BCat, bytes b: Int64) -> OwnedFileReservation {
    let n = max(0, b)
    _ = try? bump(c, n, false)
    return .init(self, c, n)
  }
  func snapshot() -> Snapshot { st.withLock { .init(bytes: $0.b.filter { $0.value != 0 }, peak: $0.p) } }
  func ensureFreeDisk(in d: URL, adding n: Int64) throws {
    guard let free = freeDisk(d) else { throw ofErr(.ioFailure) }
    let (after, ov) = free.subtractingReportingOverflow(max(0, n))
    try chk(!ov && after >= minFree, .insufficientDiskSpace)
  }
  func bump(_ c: BCat, _ n: Int64, _ cap: Bool) throws {
    if cap { try chk(n >= 0, .capacityExceeded) }
    let lim = caps[c] ?? 0
    try st.withLock { s in
      let (nxt, ov) = (s.b[c] ?? 0).addingReportingOverflow(n)
      if cap { try chk(!ov && nxt <= lim, .capacityExceeded) }
      let v = ov ? .max : nxt
      (s.b[c], s.p[c]) = (v, max(s.p[c] ?? 0, v))
    }
  }
  func give(_ c: BCat, _ n: Int64) {
    st.withLock { s in
      let cur = s.b[c] ?? 0
      precondition(n >= 0 && n <= cur, "budget underflow")
      s.b[c] = cur - n
    }
  }
}
private func volFree(_ d: URL) -> Int64? {
  var info = statfs()
  guard d.path.withCString({ statfs($0, &info) }) == 0 else { return nil }
  let (free, ov) = Int64(info.f_bavail).multipliedReportingOverflow(by: Int64(info.f_bsize))
  return ov ? .max : free
}
final class OwnedFileReservation: Sendable {
  let category: BCat
  private let budgets: OFBud, held: RLock<Int64?>
  init(_ b: OFBud, _ c: BCat, _ n: Int64) { (budgets, category, held) = (b, c, RLock(n)) }
  deinit { release() }
  var bytes: Int64 { held.withLock { $0 ?? 0 } }
  func extend(by n: Int64) throws {
    try held.withLock { h in
      guard let cur = h else { throw ofErr(.cancelled) }
      try budgets.bump(category, n, true)
      h = cur + n
    }
  }
  func release() {
    guard let n = held.withLock({ h -> Int64? in
      defer { h = nil }
      return h
    }) else { return }
    budgets.give(category, n)
  }
}
public struct ManagedAsset: Sendable, Hashable, Codable, Identifiable {
  public var id: UUID
  var size: Int64, displayName: String, importedAt: Date
}
private let aExt = ".asset", aTmp = ".import-"
private func aFile(_ id: UUID) -> String { id.uuidString + aExt }
private func ofQ(_ s: String) -> OFRun { OwnedFileRunners.serialQueue(label: "proxywoman." + s) }
private func withSec<T>(_ u: URL, _ f: () throws -> T) rethrows -> T {
  let sc = u.startAccessingSecurityScopedResource()
  defer { if sc { u.stopAccessingSecurityScopedResource() } }
  return try f()
}
public actor ManagedAssetStore {
  private struct Entry { var asset: MAsset, res: OwnedFileReservation, leases = 0, draft: Bool }
  private let dir: URL, lim: Lim, budgets: OFBud, runner: OFRun, impRunner: OFRun, mappedDirs: MappedDirectoryResolver
  nonisolated var bodyBudgets: OFBud { budgets }
  private var entries: [UUID: Entry] = [:], persisted: Set<UUID> = [], pending: [UUID: Set<UUID>] = [:]
  init(directory: URL, limits: Lim, budgets: OFBud) {
    (dir, lim, self.budgets) = (directory, limits, budgets)
    (runner, impRunner, mappedDirs) = (ofQ("managed-assets"), ofQ("managed-assets.import"), MappedDirectoryResolver(limits: limits, budgets: budgets))
  }
  nonisolated func directoryResolver() -> MappedDirectoryResolver { mappedDirs }
  private func io<T: Sendable>(_ imp: Bool = false, _ f: @escaping @Sendable () throws -> T) async throws -> T { try await OF.run(on: imp ? impRunner : runner, f) }
  private func staged(_ sz: Int64, _ nm: String, _ work: (String, String) async throws -> Void) async throws -> MAsset {
    try chk(nm.u8n <= lim.fieldBytes, .invalidName)
    try chk(sz <= Int64(lim.assetFileBytes), .fileTooLarge)
    let res = try budgets.reserve(category: .asset, bytes: sz), id = UUID()
    do { try await work(aTmp + id.uuidString, aFile(id)) } catch {
      res.release()
      throw error
    }
    let a = MAsset(id: id, size: sz, displayName: nm, importedAt: Date())
    entries[id] = Entry(asset: a, res: res, draft: true)
    return a
  }
  func importFile(_ src: URL, displayName nm: String) async throws -> MAsset {
    let idn = try await io(true) { try RegularFileCopy.inspect(src) }
    return try await staged(idn.size, nm) { tmp, fin in
      let canc = RLock(false), copy = RegularFileCopy(source: src, directory: dir, tempName: tmp, finalName: fin, chunkBytes: lim.ioChunkBytes, budgets: budgets, isCancelled: { canc.withLock { $0 } })
      try await withTaskCancellationHandler { try await OF.run(on: impRunner) { try copy.run(expected: idn) } } onCancel: { canc.withLock { $0 = true } }
    }
  }
  func importStream(expectedSize sz: Int64, displayName nm: String, read: @escaping @Sendable (_ offset: Int64, _ maxBytes: Int) async throws -> Data) async throws -> MAsset {
    try chk(sz >= 0, .lengthMismatch)
    return try await staged(sz, nm) { tmp, fin in
      let ch = max(1, lim.ioChunkBytes)
      var fd: Int32 = -1
      func live() throws { try chk(!Task.isCancelled, .cancelled) }
      do {
        fd = try await io(true) { [dir] in
          try OF.preparePrivateDirectory(dir)
          return try OF.createExclusive(tmp, in: dir)
        }
        var off: Int64 = 0
        while off < sz {
          try live()
          let want = Int(min(Int64(ch), sz - off)), data = try await read(off, want), cur = fd
          try live()
          try chk(!data.isEmpty, .shortRead)
          try chk(data.count <= want, .lengthMismatch)
          try await io(true) { [dir, budgets] in
            let r = try budgets.resIO(data.count)
            defer { r.release() }
            try budgets.ensureFreeDisk(in: dir, adding: Int64(data.count))
            try data.withUnsafeBytes { try OF.writeAll(cur, $0) }
          }
          off += Int64(data.count)
        }
        try live()
        let cur = fd
        fd = -1
        try await io(true) { [dir] in
          defer { close(cur) }
          try OF.sync(cur, full: true)
          try OF.rename(tmp, to: fin, in: dir)
          try? OF.syncDir(dir, full: true)
        }
      } catch {
        let openFD = fd
        _ = try? await io(true) { [dir] in
          if openFD >= 0 { close(openFD) }
          OF.unlinkOwned(tmp, in: dir)
        }
        throw error
      }
    }
  }
  func discardImports(_ ids: Set<UUID>) async {
    for id in ids where entries[id]?.draft == true {
      entries[id]?.draft = false
      await reclaim(id)
    }
  }
  func asset(_ id: UUID) -> MAsset? { entries[id]?.asset }
  func lease(_ id: UUID) async throws -> OwnedFileLease {
    try chk(entries[id] != nil, .unknownAsset)
    entries[id]?.leases += 1
    let nm = aFile(id)
    if let o = try? await io(false, { [dir] in try OF.openOwned(nm, in: dir) }) {
      if let sz = entries[id]?.asset.size, o.identity.size == sz {
        return .init(id: id, size: sz, descriptor: o.descriptor, chunkBytes: lim.ioChunkBytes, budgets: budgets, runner: runner) { [weak self] in if let self { Task { await self.relLease(id) } } }
      }
      close(o.descriptor)
    }
    await relLease(id)
    throw ofErr(.assetUnavailable)
  }
  func prepareReferences(_ ids: Set<UUID>) async throws -> UUID {
    try chk(ids.allSatisfy { entries[$0] != nil }, .unknownAsset)
    let tok = UUID()
    pending[tok] = ids
    return tok
  }
  func commitReferences(_ tok: UUID) async {
    guard let ids = pending.removeValue(forKey: tok) else { return }
    let prev = persisted
    persisted = ids
    for id in ids { entries[id]?.draft = false }
    for id in prev.subtracting(ids) { await reclaim(id) }
  }
  func rollbackReferences(_ tok: UUID) async { if let ids = pending.removeValue(forKey: tok) { for id in ids { await reclaim(id) } } }
  func restorePersisted(_ assets: [MAsset]) async {
    let names = assets.map { ($0, aFile($0.id)) }
    let intact = (try? await io { [dir] in
      Set(names.compactMap { a, n -> UUID? in
        guard let o = try? OF.openOwned(n, in: dir) else { return nil }
        close(o.descriptor)
        return o.identity.size == a.size ? a.id : nil
      })
    }) ?? []
    for a in assets where entries[a.id] == nil { entries[a.id] = Entry(asset: a, res: budgets.resExisting(category: .asset, bytes: intact.contains(a.id) ? a.size : 0), draft: false) }
    persisted = Set(assets.map(\.id))
  }
  func sweepOrphans() async {
    let known = Set(entries.keys.map(aFile))
    _ = try? await io { [dir] in OF.sweep(dir, keep: known) { OF.isUUIDName($0, suffix: aExt) || OF.isUUIDName($0, prefix: aTmp) } }
  }
  private func relLease(_ id: UUID) async {
    guard let n = entries[id]?.leases, n > 0 else { return }
    entries[id]?.leases = n - 1
    await reclaim(id)
  }
  private func reclaim(_ id: UUID) async {
    guard let e = entries[id], !e.draft, e.leases == 0, !persisted.contains(id), !pending.values.contains(where: { $0.contains(id) }) else { return }
    entries[id] = nil
    let nm = aFile(id)
    _ = try? await io { [dir] in OF.unlinkOwned(nm, in: dir) }
    e.res.release()
  }
  static func fileName(_ id: UUID) -> String { aFile(id) }
}
private func isSafeSeg<C: Collection>(_ b: C) -> Bool where C.Element == UInt8 {
  !b.isEmpty && b.count <= 255 && b.first != 46 && !b.contains { $0 < 0x20 || $0 == 0x7F || $0 == 47 || $0 == 92 }
}
enum DirSubpath: Equatable {
  case safe([String]), unsafe
  static func resolve(pathAndQuery pq: String, prefix: String) -> Self {
    let path = Array(pq.utf8), head = Array(prefix.utf8)
    guard path.starts(with: head) else { return .unsafe }
    var rest = path[head.count...], segs: [String] = []
    if let q = rest.firstIndex(of: 63) { rest = rest[..<q] }
    for raw in rest.split(separator: 47, omittingEmptySubsequences: true) {
      guard let s = String(bytes: raw, encoding: .utf8)?.removingPercentEncoding, isSafeSeg(s.utf8) else { return .unsafe }
      segs.append(s)
    }
    return .safe(segs)
  }
}
enum DirectoryResolution { case file(OwnedFileLease, contentType: String), notFound, unsafe, methodNotAllowed, unavailable(OFErr) }
private let dirMiss: Set<Int32> = [ENOENT, ENOTDIR, ELOOP, EACCES, EPERM, ENAMETOOLONG, EILSEQ, EISDIR, ENXIO, EOPNOTSUPP, ENODEV, EFTYPE]
private func openChild(_ name: String, _ dir: Int32, _ flags: Int32) -> (Int32?, DirRes?) {
  while true {
    let fd = name.withCString { openat(dir, $0, flags) }
    if fd >= 0 { return (fd, nil) }
    if errno == EINTR { continue }
    return (nil, dirMiss.contains(errno) ? .notFound : .unavailable(ioErr()))
  }
}
final class MappedDirectoryResolver: Sendable {
  private let lim: Lim, budgets: OFBud, runner: OFRun
  init(limits: Lim, budgets: OFBud, runner: @escaping OFRun = ofQ("map-directory")) {
    (lim, self.budgets, self.runner) = (limits, budgets, runner)
  }
  func resolve(_ route: DirectoryRoute) async -> DirRes {
    await admit(route.subpath, route.method) { segs in
      let root: URL
      do { root = try DirectoryBookmark.resolve(route.action.bookmark) }
      catch { return .unavailable(error as? OFErr ?? ofErr(.assetUnavailable)) }
      return withSec(root) { self.walk(root, segs, route.action.servesIndex) }
    }
  }
  func resolve(root: URL, subpath: DirSubpath, method: String, servesIndex: Bool) async -> DirRes {
    await admit(subpath, method) { self.walk(root, $0, servesIndex) }
  }
  private func admit(_ sub: DirSubpath, _ method: String, _ work: @escaping @Sendable ([String]) -> DirRes) async -> DirRes {
    guard case .safe(let segs) = sub, segs.allSatisfy({ isSafeSeg($0.utf8) }) else { return .unsafe }
    guard method == "GET" || method == "HEAD" else { return .methodNotAllowed }
    return (try? await OF.run(on: runner) { work(segs) }) ?? .unavailable(ofErr(.ioFailure))
  }
  private func walk(_ root: URL, _ segs: [String], _ idx: Bool) -> DirRes {
    guard var cur = try? openFD(root.path, fDir) else { return .unavailable(ofErr(.assetUnavailable, errno)) }
    for (i, seg) in segs.enumerated() {
      let nxt = openChild(seg, cur, i == segs.count - 1 ? fRO : fDir | O_NOFOLLOW)
      close(cur)
      guard let fd = nxt.0 else { return nxt.1! }
      cur = fd
    }
    return settle(cur, segs.last ?? "index.html", idx)
  }
  private func settle(_ fd: Int32, _ name: String, _ idx: Bool) -> DirRes {
    var keep = false
    defer { if !keep { close(fd) } }
    guard let st = fStat(fd) else { return .unavailable(ioErr()) }
    switch st.st_mode & S_IFMT {
    case S_IFREG:
      guard st.st_size <= Int64(lim.assetFileBytes) else { return .unavailable(ofErr(.fileTooLarge)) }
      keep = true
      return .file(.init(id: UUID(), size: Int64(st.st_size), descriptor: fd, chunkBytes: lim.ioChunkBytes, budgets: budgets, runner: runner), contentType: MIMETypes.contentType(forFileName: name))
    case S_IFDIR where idx:
      let nxt = openChild("index.html", fd, fRO)
      return nxt.0.map { settle($0, "index.html", false) } ?? nxt.1!
    default: return .notFound
    }
  }
}
public enum DirectoryBookmark {
  static func make(for dir: URL) throws -> Data {
    func mk(_ o: URL.BookmarkCreationOptions) throws -> Data { try dir.bookmarkData(options: o, includingResourceValuesForKeys: nil, relativeTo: nil) }
    if let s = try? mk([.withSecurityScope, .securityScopeAllowOnlyReadAccess]) { return s }
    do { return try mk([]) } catch { throw ofErr(.assetUnavailable) }
  }
  static func resolve(_ data: Data) throws -> URL {
    try chk(!data.isEmpty && data.count <= MDir.maxBookmarkBytes, .assetUnavailable)
    func res(_ o: URL.BookmarkResolutionOptions) -> URL? {
      var stale = false
      guard let u = try? URL(resolvingBookmarkData: data, options: o, relativeTo: nil, bookmarkDataIsStale: &stale), u.isFileURL else { return nil }
      return u
    }
    guard let url = res([.withSecurityScope, .withoutUI, .withoutMounting]) ?? res([.withoutUI, .withoutMounting]) else { throw ofErr(.assetUnavailable) }
    return try withSec(url) {
      guard let st = statOf(url.path, follow: true) else { throw ofErr(.assetUnavailable, errno) }
      try chk(st.st_mode & S_IFMT == S_IFDIR, .assetUnavailable)
      return url
    }
  }
}
