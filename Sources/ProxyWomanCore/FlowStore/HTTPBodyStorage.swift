import Foundation
typealias BodyH = HTTPBodyHandle
final class BodyBudget: Sendable {
  let limit: Int, used = Lock(initialState: 0)
  init(limit l: Int) { limit = max(0, l) }
  var usedBytes: Int { used.withLock { $0 } }
  func reserve(_ n: Int) -> Bool { n >= 0 && used.withLock {
    guard n <= limit - $0 else { return false }
    $0 += n
    return true
  } }
  func release(_ n: Int) { used.withLock {
    precondition(n >= 0 && n <= $0)
    $0 -= n
  } }
}
final class BodyCapture: @unchecked Sendable {
  static let spillThreshold = 1_048_576, defaultMaxCapturedBytes = 50 * 1_048_576
  let dir: URL, cap: Int, bgt: BodyBudget?, reg: BodyStore
  var oid: UUID?, mem = Data(), file: FileHandle?, fSz = 0, done = false
  private(set) var isTruncated = false
  init(directory d: URL, maxCapturedBytes m: Int = defaultMaxCapturedBytes, budget b: BodyBudget? = nil, registry r: BodyStore = .init()) { (dir, cap, bgt, reg) = (d, max(0, m), b, r) }
  deinit {
    dropMem()
    if !done { abandon() }
  }
  func append(_ bytes: some Sequence<UInt8>) {
    guard !done, !isTruncated else { return }
    var ch = Data(bytes)
    let room = cap - (file == nil ? mem.count : fSz)
    if ch.count > room { (ch, isTruncated) = (ch.prefix(room), true) }
    guard !ch.isEmpty else { return }
    if file != nil { write(ch) }
    else if mem.count + ch.count > Self.spillThreshold || bgt?.reserve(ch.count) == false { if spill() { write(ch) } }
    else { mem.append(ch) }
  }
  func finish() -> (body: BodyRef?, truncated: Bool) {
    guard !done else { return (nil, isTruncated) }
    done = true
    defer { dropMem() }
    guard let f = file else { return (mem.isEmpty ? nil : .managed(reg.registerMemory(mem)), isTruncated) }
    try? f.close()
    file = nil
    if fSz > 0, let id = oid, let h = reg.seal(id, fSz) {
      oid = nil
      return (.managed(h), isTruncated)
    }
    abandon()
    return (nil, isTruncated)
  }
  func dropMem() {
    bgt?.release(mem.count)
    mem = Data()
  }
  func abandon() {
    try? file?.close()
    (file, fSz) = (nil, 0)
    guard let id = oid else { return }
    oid = nil
    BodyStore.discard(reg.release(id).1)
  }
  func spill() -> Bool {
    defer { if file == nil { isTruncated = true } }
    guard (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else { return false }
    for _ in 0..<8 {
      let u = dir.appendingPathComponent("\(UUID().uuidString).body"), fd = u.path.withCString { open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600) }
      if fd < 0 { if errno == EEXIST { continue } else { return false } }
      (file, oid) = (FileHandle(fileDescriptor: fd, closeOnDealloc: true), reg.insert(.file(u), 0))
      if write(mem) {
        dropMem()
        return true
      }
      abandon()
      return false
    }
    return false
  }
  @discardableResult func write(_ ch: Data) -> Bool {
    guard let file, (try? file.write(contentsOf: ch)) != nil else {
      isTruncated = true
      return false
    }
    fSz += ch.count
    return true
  }
}
enum BodyError: Error, Equatable { case revoked, cancelled, invalidRange, unreadable }
public struct HTTPBodyHandle: Sendable, Equatable {
  final class Claim: Sendable {
    let r: BodyStore, id: UUID
    init(_ r: BodyStore, _ id: UUID) { (self.r, self.id) = (r, id) }
    deinit { BodyStore.discard(r.release(id).1) }
  }
  let id: UUID, size: Int, isOnDisk: Bool, registry: BodyStore, claim: Claim
  init(_ id: UUID, _ s: Int, _ d: Bool, _ r: BodyStore) { (self.id, size, isOnDisk, registry, claim) = (id, s, d, r, Claim(r, id)) }
  public static func == (l: Self, r: Self) -> Bool { l.id == r.id && l.registry === r.registry }
  func load(offset o: Int, maxBytes m: Int) throws -> Data {
    let l = try registry.acquire(self), want = max(0, min(m, size - o))
    defer { l.cancel() }
    var out = Data(capacity: want)
    while out.count < want {
      let ch = try l.readChunkSync(offset: o + out.count, maxBytes: want - out.count)
      guard !ch.isEmpty else { throw BodyError.unreadable }
      out.append(ch)
    }
    return out
  }
}
final class BodyStore: Sendable {
  enum Storage { case memory(Data), file(URL) }
  struct OwnershipSnapshot: Equatable { var retainedBodies = 0, retainedMemoryBytes = 0, retainedDiskBytes = 0, producerClaims = 0, readers = 0, cells = 0 }
  struct Cell {
    var st: Storage, size: Int, refs: [Int: Int] = [:], prod = true, rd = 0
    var isLive: Bool { prod || !refs.isEmpty }
    var url: URL? { if case .file(let u) = st { u } else { nil } }
  }
  let cs = Lock(initialState: [UUID: Cell]()), readHook = Lock<(@Sendable () -> Void)?>(initialState: nil)
  func insert(_ st: Storage, _ sz: Int) -> UUID {
    let id = UUID()
    cs.withLock { $0[id] = Cell(st: st, size: sz) }
    return id
  }
  func registerMemory(_ d: Data) -> BodyH { BodyH(insert(.memory(d), d.count), d.count, false, self) }
  func seal(_ id: UUID, _ s: Int) -> BodyH? { cs.withLock { c in
    guard c[id] != nil else { return nil }
    c[id]!.size = s
    return BodyH(id, s, true, self)
  } }
  func release(_ id: UUID, fid: Int? = nil, rdr: Bool = false) -> (Bool, URL?) { cs.withLock { c in
    guard var e = c[id] else { return (false, nil) }
    var unref = false
    switch (fid, rdr) {
    case (let fid?, _):
      guard let n = e.refs[fid] else { return (false, nil) }
      (e.refs[fid], unref) = (n > 1 ? n - 1 : nil, n == 1 && e.refs.count == 1)
    case (nil, true) where e.rd > 0: e.rd -= 1
    case (nil, false) where e.prod: e.prod = false
    default: return (false, nil)
    }
    c[id] = e.isLive || e.rd > 0 ? e : nil
    return (unref, c[id] == nil ? e.url : nil)
  } }
  func retain(_ h: BodyH, _ fid: Int) -> Bool? { h.registry === self ? cs.withLock { c in
    guard var e = c[h.id], e.isLive else { return nil }
    let first = e.refs.isEmpty
    (e.refs[fid], e.prod) = (e.refs[fid, default: 0] + 1, false)
    c[h.id] = e
    return first
  } : nil }
  func acquire(_ h: BodyH) throws -> BodyLease {
    guard h.registry === self else { throw BodyError.revoked }
    let (st, sz): (Storage, Int) = try cs.withLock { c in
      guard let e = c[h.id], e.isLive else { throw BodyError.revoked }
      c[h.id]!.rd += 1
      return (e.st, e.size)
    }
    do {
      let src: BodyLease.Source = switch st { case .memory(let d): .memory(d) case .file(let u): .file(try BodyLease.openFD(u)) }
      return BodyLease(sz, src, (self, h.id))
    } catch {
      Self.discard(release(h.id, rdr: true).1)
      throw error
    }
  }
  func fileURL(for h: BodyH) -> URL? { cs.withLock { $0[h.id]?.url } }
  func snapshot() -> OwnershipSnapshot { cs.withLock { c in c.values.reduce(into: OwnershipSnapshot(cells: c.count)) { s, e in
    if !e.refs.isEmpty {
      s.retainedBodies += 1
      if case .memory = e.st { s.retainedMemoryBytes += e.size } else { s.retainedDiskBytes += e.size }
    }
    s.producerClaims += e.prod ? 1 : 0
    s.readers += e.rd
  } } }
  static func discard(_ u: URL?) { if let u { _ = u.path.withCString { unlink($0) } } }
}
public final class HTTPBodyReadLease: Sendable {
  static let maxReadBytes = 65_536
  enum Source { case memory(Data), file(Int32) }
  struct State { var canc = false, cls = false, act = 0 }
  let size: Int, src: Source, own: (reg: BodyStore, id: UUID)?
  let st = Lock(initialState: State()), q = DispatchQueue(label: "pw.body")
  init(_ s: Int, _ src: Source, _ o: (BodyStore, UUID)? = nil) { (size, self.src, own) = (s, src, o) }
  deinit { finish(0) }
  func cancel() { finish(1) }
  func read(offset o: Int, maxBytes m: Int) async throws -> Data {
    try Task.checkCancellation()
    try st.withLock(live)
    return try await withCheckedThrowingContinuation { c in q.async { c.resume(with: Result { try self.readChunkSync(offset: o, maxBytes: m) }) } }
  }
  func readChunkSync(offset o: Int, maxBytes m: Int) throws -> Data { try run(o) {
    let n = min(max(0, m), Self.maxReadBytes, size - o)
    guard n > 0 else { return Data() }
    switch src {
    case .memory(let d): return d.slice(o, n)
    case .file(let fd):
      var d = Data(count: n), done = 0
      while done < n {
        let r = d.withUnsafeMutableBytes { pread(fd, $0.baseAddress! + done, n - done, off_t(o + done)) }
        if r < 0 && errno == EINTR { continue }
        guard r > 0 else { throw BodyError.unreadable }
        done += r
      }
      return d
    }
  } }
  func withMappedBytes<T>(offset o: Int = 0, count cnt: Int? = nil, _ body: (UnsafeBufferPointer<UInt8>) throws -> T) throws -> T { try run(o) {
    let n = min(max(0, cnt ?? (size - o)), size - o)
    guard n > 0 else { return try body(.init(start: nil, count: 0)) }
    func call(_ p: UnsafeRawPointer) throws -> T { try body(.init(start: p.assumingMemoryBound(to: UInt8.self) + o, count: n)) }
    switch src {
    case .memory(let d):
      return try d.withUnsafeBytes {
        guard o + n <= $0.count, let b = $0.baseAddress else { throw BodyError.unreadable }
        return try call(b)
      }
    case .file(let fd):
      guard Self.okSize(fd, size), let b = mmap(nil, size, PROT_READ, MAP_PRIVATE, fd, 0), b != MAP_FAILED else { throw BodyError.unreadable }
      defer { _ = munmap(b, size) }
      _ = madvise(b, size, MADV_SEQUENTIAL)
      return try call(b)
    }
  } }
  func run<T>(_ o: Int, _ body: () throws -> T) throws -> T {
    guard o >= 0, o <= size else { throw BodyError.invalidRange }
    try st.withLock { s in
      try live(&s)
      s.act += 1
    }
    defer { finish(2) }
    own?.reg.readHook.withLock { $0 }?()
    return try body()
  }
  func live(_ s: inout State) throws {
    guard !s.canc, !s.cls else { throw BodyError.cancelled }
    if let o = own, !o.reg.cs.withLock({ $0[o.id]?.isLive == true }) { throw BodyError.revoked }
  }
  func finish(_ mode: Int) {
    guard st.withLock({ s in
      if mode == 1 { s.canc = true } else if mode == 2 { s.act -= 1 }
      guard !s.cls && (mode == 0 || (s.canc && s.act == 0)) else { return false }
      s.cls = true
      return true
    }) else { return }
    if case .file(let fd) = src { close(fd) }
    if let o = own { BodyStore.discard(o.reg.release(o.id, rdr: true).1) }
  }
  static func openFD(_ u: URL, _ m: Int? = nil) throws -> Int32 {
    let fd = u.path.withCString { open($0, O_RDONLY | O_CLOEXEC) }
    guard fd >= 0 else { throw BodyError.unreadable }
    if let m, !okSize(fd, m) {
      close(fd)
      throw BodyError.unreadable
    }
    return fd
  }
  static func okSize(_ fd: Int32, _ m: Int) -> Bool {
    var st = stat()
    return fstat(fd, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG && st.st_size >= Int64(m)
  }
}
