import Darwin
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix

struct ExactBodySource: Sendable, Cancelable {
  let size: Int64, trailers: [HFld], lease: OwnedFileLease
  func read(offset: Int64, maxBytes: Int) async throws -> Data { try await lease.read(offset: offset, maxBytes: min(maxBytes, 65_536)) }
  func cancel() { lease.cancel() }
}
struct BodyCont {
  let source: BodySrc, original: MHead, descriptor: HTTPBodyDescriptor, bytesChanged: Bool, version: WireVer
  var ignoredBodyEdit = false
}
private func ownedErr(_ e: Error) -> FSErr { (e as? FSErr) ?? .init(.ioFailure) }
private func ioErr() -> FSErr { .init(.ioFailure, errno: errno) }
final class SpoolDirectoryOwner: Sendable {
  static let markerName = ".proxywoman-spool-owner"
  private let fdBox: PLock<Int32>
  private init(_ fd: Int32) { fdBox = .init(initialState: fd) }
  static func acquire(directory: URL, createMissing: Bool) throws -> SpoolDirectoryOwner {
    let dirFD = try openDir(directory, createMissing)
    defer { close(dirFD) }
    let fd = openat(dirFD, markerName, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw ioErr() }
    var ok = false, st = stat()
    defer { if !ok { close(fd) } }
    guard fstat(fd, &st) == 0 else { throw ioErr() }
    guard st.st_mode & S_IFMT == S_IFREG, st.st_uid == getuid(), st.st_mode & 0o777 == 0o600, st.st_nlink == 1 else { throw FSErr(.notRegularFile) }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw ioErr() }
    ok = true
    return SpoolDirectoryOwner(fd)
  }
  private static func openDir(_ dir: URL, _ create: Bool) throws -> Int32 {
    let parts = dir.pathComponents, flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    guard parts.first == "/", parts.count > 1, parts.dropFirst().allSatisfy({ $0 != "." && $0 != ".." }) else { throw FSErr(.invalidName) }
    var fd = open("/", flags), ok = false, st = stat(), sysVar = false, names = Array(parts.dropFirst())
    guard fd >= 0 else { throw ioErr() }
    defer { if !ok { close(fd) } }
    if names.first == "var" {
      guard fstatat(fd, "var", &st, AT_SYMLINK_NOFOLLOW) == 0 else { throw ioErr() }
      if st.st_mode & S_IFMT == S_IFLNK {
        var buf = [UInt8](repeating: 0, count: 256)
        let n = buf.withUnsafeMutableBytes { readlinkat(fd, "var", $0.baseAddress!, $0.count) }
        guard st.st_uid == 0, n > 0, n < buf.count, ["private/var", "/private/var"].contains(String(decoding: buf.prefix(n), as: UTF8.self)) else { throw FSErr(.notRegularFile) }
        (names[0...0], sysVar) = (["private", "var"], true)
      }
    }
    for (i, name) in names.enumerated() {
      var child = openat(fd, name, flags)
      if child < 0, errno == ENOENT, create, !(sysVar && i < 2) {
        if mkdirat(fd, name, 0o700) != 0, errno != EEXIST { throw ioErr() }
        child = openat(fd, name, flags)
      }
      guard child >= 0 else { throw ioErr() }
      close(fd)
      fd = child
      guard fstat(fd, &st) == 0 else { throw ioErr() }
      guard st.st_mode & S_IFMT == S_IFDIR, st.st_uid == getuid() || st.st_uid == 0, !(sysVar && i < 2 && st.st_uid != 0), i != names.count - 1 || (st.st_uid == getuid() && st.st_mode & 0o777 == 0o700) else { throw FSErr(.notRegularFile) }
    }
    ok = true
    return fd
  }
  func release() {
    let fd = fdBox.swap(-1)
    if fd >= 0 { close(fd) }
  }
}
final class BreakpointBodyRuntime: Sendable {
  let directory: URL, budgets: OFB, limits: PxLim
  private let state: PLock<(acc: Bool, pins: Int, cond: Int, ws: [Waiter<Void>])>
  init(directory: URL = PxFM.default.temporaryDirectory.appendingPathComponent("ProxyWoman-Breakpoints-" + UUID().uuidString), budgets: OFB, limits: PxLim) {
    (self.directory, self.budgets, self.limits, state) = (directory, budgets, limits, .init(initialState: (true, 0, max(0, limits.conditionBodyBytes), [])))
  }
  var effectiveLimits: PxLim {
    var c = limits
    c.conditionBodyBytes = state.withLock { $0.cond }
    return c
  }
  func updateConditionBodyBytes(_ n: Int) { state.withLock { $0.cond = max(0, n) } }
  func makeIO(_ loop: EL, _ pool: NIOThreadPool) -> BodyFileIO { .init(directory, loop, budgets, limits, pool, self) }
  func beginRun() { state.withLock {
    precondition($0.pins == 0)
    $0.acc = true
  } }
  func pin() throws -> Pin {
    try state.withLock {
      guard $0.acc else { throw FSErr(.cancelled) }
      $0.pins += 1
      return Pin(self)
    }
  }
  func drain() async {
    await waitDrain(state) { s, c in
      s.acc = false
      if s.pins == 0 { return true }
      s.ws.append(c)
      return false
    }
  }
  private func release() {
    state.withLock { s -> [Waiter<Void>] in
      precondition(s.pins > 0)
      s.pins -= 1
      return s.pins == 0 ? s.ws.popAll() : []
    }.forEach { $0.resume() }
  }
  final class Pin: Sendable {
    private let owner: BodyRT, rel = PLock(initialState: false)
    init(_ o: BodyRT) { owner = o }
    deinit { release() }
    func release() { if !rel.swap(true) { owner.release() } }
  }
}
final class BodyFileIO: Sendable {
  let loop: EL, dir: URL, budgets: OFB, limits: PxLim, pool: NIOThreadPool, runner: OwnedFileRunner, impRunner: OwnedFileRunner, rt: BodyRT?
  init(_ dir: URL, _ loop: EL, _ budgets: OFB, _ limits: PxLim, _ pool: NIOThreadPool, _ rt: BodyRT? = nil) {
    (self.rt, self.dir, self.loop, self.budgets, self.limits, self.pool) = (rt, dir, loop, budgets, limits, pool)
    (impRunner, runner) = (OwnedFileRunners.serialQueue(label: "proxywoman.body-import"), { work in pool.submit { work($0 == .active) } })
  }
  func reserve(_ cat: OwnedFileBudgetCategory = .breakpoint, _ n: Int64) throws -> (OFRes, BodyRT.Pin?) {
    let pin = try rt?.pin()
    do { return (try budgets.reserve(category: cat, bytes: n), pin) } catch {
      pin?.release()
      throw error
    }
  }
  func importFile(_ src: URL, limit: Int64) async throws -> BodySrc {
    let pin = try rt?.pin()
    var moved = false
    defer { if !moved { pin?.release() } }
    let id = try await OwnedFiles.run(on: impRunner) { try RegularFileCopy.inspect(src) }
    guard id.size <= min(limit, Int64(limits.breakpointBodyBytes)) else { throw FSErr(.fileTooLarge) }
    let res = try budgets.reserve(category: .breakpoint, bytes: id.size), fid = UUID(), dir = self.dir, stop = PLock(initialState: false)
    defer { if !moved { res.release() } }
    let copy = RegularFileCopy(source: src, directory: dir, tempName: Self.temp(fid), finalName: Self.final(fid), chunkBytes: limits.ioChunkBytes, budgets: budgets, isCancelled: { stop.withLock { $0 } })
    let fd = try await withTaskCancellationHandler {
      try await OwnedFiles.run(on: impRunner) {
        try copy.run(expected: id)
        return try Self.openPub(fid, dir).descriptor
      }
    } onCancel: { stop.withLock { $0 = true } }
    moved = true
    return source(fid, id.size, [], fd, res, pin)
  }
  func write(_ data: Data) throws -> (fut: Future<BodySrc>, cancel: () -> Void) {
    let sz = Int64(data.count)
    guard sz <= Int64(limits.breakpointBodyBytes) else { throw FSErr(.fileTooLarge) }
    let (res, pin) = try reserve(.breakpoint, sz), id = UUID(), dir = self.dir, step = max(1, min(65_536, limits.ioChunkBytes)), bs = budgets, stop = PLock(initialState: false), p = loop.makePromise(of: BodySrc.self)
    run {
      try Self.publish(id, nil, sz, dir) { fd in
        try Self.writeChunks(data, step, dir, bs, { stop.withLock { $0 } }) { fd }
        guard !stop.withLock({ $0 }) else { throw FSErr(.cancelled) }
      }
    }.whenComplete { [self] out in
      if case .success(let fd) = out, !stop.withLock({ $0 }) { return p.succeed(source(id, sz, [], fd, res, pin)) }
      if case .success(let fd) = out { release(Self.final(id), fd: fd, res: res, pin: pin) } else {
        res.release()
        pin?.release()
      }
      p.fail(out.err.map(ownedErr) ?? FSErr(.cancelled))
    }
    return (p.futureResult, { stop.withLock { $0 = true } })
  }
  func prepareRun() async throws -> SpoolDirectoryOwner {
    try await OwnedFiles.run(on: runner) { [dir] in
      let o = try SpoolDirectoryOwner.acquire(directory: dir, createMissing: true)
      OwnedFiles.sweep(dir) { OwnedFiles.isUUIDName($0, prefix: ".spool-") || OwnedFiles.isUUIDName($0, suffix: ".body") }
      return o
    }
  }
  func source(_ id: UUID, _ sz: Int64, _ ts: [HFld], _ fd: Int32, _ res: OFRes, _ pin: BodyRT.Pin? = nil) -> BodySrc {
    BodySrc(size: sz, trailers: ts, lease: OwnedFileLease(id: id, size: sz, descriptor: fd, chunkBytes: limits.ioChunkBytes, budgets: budgets, runner: runner, onRelease: { [self] in release(Self.final(id), res: res, pin: pin) }))
  }
  func release(_ name: String, fd: Int32? = nil, res: OFRes, pin: BodyRT.Pin?) {
    let dir = self.dir
    runner { _ in
      if let fd { close(fd) }
      OwnedFiles.unlinkOwned(name, in: dir)
      res.release()
      pin?.release()
    }
  }
  func run<T: Sendable>(_ body: @escaping @Sendable () throws -> T) -> Future<T> { pool.runIfActive(eventLoop: loop, body) }
  static func writeChunks(_ data: Data, _ step: Int, _ dir: URL, _ bs: OFB, _ stop: () -> Bool, _ getFD: () throws -> Int32) throws {
    var off = 0
    while off < data.count {
      guard !stop() else { throw FSErr(.cancelled) }
      let fd = try getFD(), n = min(data.count - off, step)
      try bs.ensureFreeDisk(in: dir, adding: Int64(n))
      try data[(data.startIndex + off)..<(data.startIndex + off + n)].withUnsafeBytes { try OwnedFiles.writeAll(fd, $0) }
      off += n
    }
  }
  static func publish(_ id: UUID, _ existingFD: Int32?, _ sz: Int64, _ dir: URL, _ write: ((Int32) throws -> Void)? = nil) throws -> Int32 {
    let fd = try existingFD ?? {
      try OwnedFiles.preparePrivateDirectory(dir)
      return try OwnedFiles.createExclusive(temp(id), in: dir)
    }()
    var pub = false
    defer {
      close(fd)
      if !pub { OwnedFiles.unlinkOwned(temp(id), in: dir) }
    }
    try write?(fd)
    try OwnedFiles.sync(fd)
    try OwnedFiles.rename(temp(id), to: final(id), in: dir)
    pub = true
    let opened = try openPub(id, dir)
    guard opened.identity.size == sz else {
      close(opened.descriptor)
      OwnedFiles.unlinkOwned(final(id), in: dir)
      throw FSErr(.lengthMismatch)
    }
    return opened.descriptor
  }
  private static func openPub(_ id: UUID, _ dir: URL) throws -> (descriptor: Int32, identity: RegularFileIdentity) {
    do { return try OwnedFiles.openOwned(final(id), in: dir) } catch {
      OwnedFiles.unlinkOwned(final(id), in: dir)
      throw error
    }
  }
  static func temp(_ id: UUID) -> String { ".spool-" + id.uuidString }
  static func final(_ id: UUID) -> String { id.uuidString + ".body" }
}
final class BodySpool: @unchecked Sendable, Cancelable {
  private let io: BodyFileIO, exp: Int64?, lim: Int64, step: Int, id = UUID()
  private let res: OFRes, pin: BodyRT.Pin?, stop = PLock(initialState: false), fdBox = PLock<Int32?>(initialState: nil)
  private var tail: Future<Void>, err: FSErr?, finishing = false, finished = false, cleaned = false, staged = 0, ops = 0
  private(set) var received: Int64 = 0
  var canRead: Bool { err == nil && !finishing && !finished && ops == 0 }
  init(_ expected: Int64?, io: BodyFileIO) throws {
    (self.io, exp, lim, step, tail) = (io, expected, Int64(io.limits.breakpointBodyBytes), max(1, min(65_536, io.limits.ioChunkBytes)), io.loop.ok)
    if let expected {
      guard expected >= 0 else { throw FSErr(.lengthMismatch) }
      guard expected <= lim else { throw FSErr(.fileTooLarge) }
    }
    (res, pin) = try io.reserve(.breakpoint, expected ?? 0)
  }
  deinit { if !finished { cleanup(false) } }
  func append(_ bs: Buf) -> Future<Void> {
    guard err == nil, !finishing, !finished else { return io.loop.fail(err ?? .init(.cancelled)) }
    let n = bs.len, next = received + Int64(n)
    if let exp, next > exp { return fail(.init(.lengthMismatch)) }
    guard next <= lim else { return fail(.init(.fileTooLarge)) }
    guard n <= 1_048_576 - step - staged else { return fail(.init(.capacityExceeded)) }
    guard n > 0 else { return io.loop.ok }
    let ioRes: OFRes
    do {
      ioRes = try io.budgets.reserve(category: .io, bytes: Int64(n))
      if exp == nil { try res.extend(by: Int64(n)) }
    } catch { return fail(ownedErr(error)) }
    let data = Data(bs.view), (id, dir, bsB, step, fdBox, stop) = (self.id, io.dir, io.budgets, self.step, self.fdBox, self.stop)
    (received, staged, ops) = (next, staged + n, ops + 1)
    let fut = tail.flatMap { [io] _ in
      io.run {
        try BodyFileIO.writeChunks(data, step, dir, bsB, { stop.withLock { $0 } }) {
          if let cur = fdBox.withLock({ $0 }) { return cur }
          try OwnedFiles.preparePrivateDirectory(dir)
          let fd = try OwnedFiles.createExclusive(BodyFileIO.temp(id), in: dir)
          fdBox.withLock { $0 = fd }
          return fd
        }
      }
    }
    let p = io.loop.makePromise(of: Void.self)
    tail = fut.recover { _ in () }
    fut.onLoop { [self] out in
      ioRes.release()
      (staged, ops) = (staged - n, ops - 1)
      if let e = out.err, err == nil { err = ownedErr(e) }
      if let e = err {
        cleanupIfIdle()
        p.fail(e)
      } else { p.succeed(()) }
    }
    return p.futureResult
  }
  func finish(_ ts: [HFld], prefix: Bool = false) -> Future<BodySrc> {
    guard err == nil, !finishing, !finished else { return io.loop.fail(err ?? .init(.cancelled)) }
    if !prefix, let exp, received != exp { return fail(.init(.lengthMismatch)) }
    finishing = true
    let (id, dir, sz, fdBox, stop) = (self.id, io.dir, received, self.fdBox, self.stop), p = io.loop.makePromise(of: BodySrc.self)
    tail.flatMap { [io] _ in
      io.run {
        guard !stop.withLock({ $0 }) else { throw FSErr(.cancelled) }
        return try BodyFileIO.publish(id, fdBox.swap(nil), sz, dir)
      }
    }.onLoop { [self] out in
      finishing = false
      if case .success(let fd) = out, err == nil, !stop.withLock({ $0 }) {
        finished = true
        return p.succeed(io.source(id, sz, ts, fd, res, pin))
      }
      if let e = out.err, err == nil { err = ownedErr(e) }
      if case .success(let fd) = out {
        close(fd)
        cleanup(true)
      } else { cleanup(false) }
      p.fail(err ?? .init(.cancelled))
    }
    return p.futureResult
  }
  func cancel() {
    stop.withLock { $0 = true }
    guard io.loop.inEventLoop else { return io.loop.execute { self.cancel() } }
    if !finished {
      err = err ?? .init(.cancelled)
      cleanupIfIdle()
    }
  }
  private func fail<T>(_ e: FSErr) -> Future<T> {
    stop.withLock { $0 = true }
    err = err ?? e
    cleanupIfIdle()
    return io.loop.fail(e)
  }
  private func cleanupIfIdle() { if ops == 0 && !finishing { cleanup(false) } }
  private func cleanup(_ final: Bool) {
    guard !cleaned else { return }
    cleaned = true
    io.release(final ? BodyFileIO.final(id) : BodyFileIO.temp(id), fd: fdBox.swap(nil), res: res, pin: pin)
  }
}
extension OwnedBodyData {
  func nextChunk(offset: Int64, step: Int, on loop: EL, _ done: @escaping (Result<Data, Error>) -> Void) -> Task<Void, Never>? {
    switch self {
    case .bytes(let d):
      let s = d.startIndex + Int(offset)
      done(.success(Data(d[s..<min(d.endIndex, s + step)])))
      return nil
    case .file(let l):
      return loop.runTask({
        let b = try await retryingCapacity { try await l.read(offset: offset, maxBytes: step) }
        guard !b.isEmpty, Int64(b.count) <= l.size - offset else { throw FSErr(.shortRead) }
        return b
      }, done)
    }
  }
}
func retryingCapacity<T>(_ work: () async throws -> T) async throws -> T {
  let dl = NIODeadline.now() + .seconds(2)
  while true {
    do { return try await work() }
    catch let e as FSErr where e.code == .capacityExceeded && NIODeadline.now() < dl { try await Task.sleep(for: .milliseconds(10)) }
  }
}
func readAllExactBody(_ src: BodySrc) async throws -> Data {
  var out = Data(capacity: Int(src.size))
  while Int64(out.count) < src.size {
    try Task.checkCancellation()
    let c = try await src.read(offset: Int64(out.count), maxBytes: 65_536)
    guard !c.isEmpty else { throw FSErr(.shortRead) }
    out.append(c)
  }
  return out
}
enum BodyTailPart: Sendable { case body(Buf), end([HFld]) }
enum BodyPeekCompletion: Sendable { case complete(BodySrc, BodyPeek), prefix(source: BodySrc?, tail: [BodyTailPart], peek: BodyPeek) }
enum BodyFail: Error, Equatable { case tooLarge, timedOut, unavailable, cancelled }
struct WeakRef<T: AnyObject>: @unchecked Sendable { weak var value: T? }
class BodyGate {
  weak var host: HTTPExchange?
  let loop: EL, dir: PDir
  var spool: BodySpool?, receivedEnd = false
  private let idleS: Int64, totS: Int64
  private var idleT: Scheduled<Void>?, totT: Scheduled<Void>?, onTO: (() -> Void)?
  var isCollecting: Bool { false }
  var isAppending: Bool { isCollecting }
  var canRead: Bool { isCollecting && !receivedEnd && spool?.canRead == true }
  init(_ host: HTTPExchange, _ dir: PDir, _ spool: BodySpool? = nil, _ idle: Int = 0, _ tot: Int = 0) {
    (self.host, loop, self.dir, self.spool, idleS, totS) = (host, host.loop, dir, spool, Int64(min(max(idle, 1), 86_400)), Int64(min(max(tot, 1), 86_400)))
  }
  func start() {}
  func startDeadlines(_ cb: @escaping () -> Void) {
    guard onTO == nil else { return }
    onTO = cb
    armIdle()
    totT = loop.after(.seconds(totS), self) { $0.fireTO(false) }
  }
  private func fireTO(_ idle: Bool) {
    if idle { idleT = nil } else { totT = nil }
    onTO?()
  }
  private func armIdle() {
    idleT.stop()
    idleT = loop.after(.seconds(idleS), self) { $0.fireTO(true) }
  }
  func cancelDeadlines() {
    onTO = nil
    idleT.stop()
    totT.stop()
  }
  func cancelSpool() {
    cancelDeadlines()
    spool.stop()
  }
  @discardableResult func append(_ bs: Buf) -> Future<Void> {
    guard isAppending, !receivedEnd, let spool else { return loop.fail(FSErr(.cancelled)) }
    if onTO != nil, idleT != nil, bs.len > 0 { armIdle() }
    let fut = spool.append(bs)
    fut.onLoop(self) { s, r in
      guard s.isAppending else { return }
      if let e = r.err { s.bodyFailed(e, op: nil) } else { s.host?.gateChanged() }
    }
    host?.gateChanged()
    return fut
  }
  func finishSpool(_ ts: [HFld], prefix: Bool = false, _ ok: @escaping () -> Bool, _ onErr: @escaping (Error) -> Void, _ onOK: @escaping (BodySrc) -> Void) {
    spool?.finish(ts, prefix: prefix).onLoop { [weak self] r in
      guard ok() else { return r.cancelSuccess() }
      self?.spool = nil
      if case .success(let s) = r { onOK(s) } else if let e = r.err { onErr(e) }
    }
  }
  func finishBody(_ ts: [HFld]) {}
  func bodyFailed(_ e: Error, op: UUID?) {}
  func abandon() {}
  static func mapError(_ e: Error) -> BodyFail { (e as? FSErr)?.code == .fileTooLarge ? .tooLarge : .unavailable }
}
final class ScanPump {
  static let budgetBytes: Int64 = 262_144
  private let stopped = PLock(initialState: false)
  private var cont: AsyncStream<Data>.Continuation?, task: Task<Void, Never>?
  var hasCont: Bool { cont != nil }
  init(
    _ loop: EL, _ hs: [HFld], _ plan: BodyMatchPlan, _ lim: PxLim, _ cache: PatCache, _ mat: Bool, _ early: Bool, _ res: OFRes?,
    onChunk: (@Sendable (Data) -> Void)? = nil, onOut: ((StreamingBodyEvaluator.FeedOutcome, Int) -> Void)? = nil, onFin: @escaping (BodyPeek) -> Void) {
    let (stream, c) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded), own = Bound(WeakRef(value: self), eventLoop: loop), cbs = Bound((onOut, onFin), eventLoop: loop), flag = stopped, per = onOut != nil
    cont = c
    task = Task {
      defer { res?.release() }
      let eval = StreamingBodyEvaluator(headers: hs, plan: plan, limits: lim, cache: cache, materializeWithinRewriteCap: mat, allowEarlyExit: early), stop: () -> Bool = { flag.withLock { $0 } }
      var done: BodyPeek?
      for await d in stream {
        onChunk?(d)
        let out = eval.feed(d, isCancelled: stop)
        if per { loop.execute { if own.value.value != nil { cbs.value.0?(out, d.count) } } }
        else if case .needMore = out { continue }
        else {
          done = switch out {
          case .overflowTooLarge: .skipped(.bodyTooLarge)
          case .earlyDecided(let p): p
          case .failed(let c): .skipped(c)
          case .needMore: nil
          }
          break
        }
      }
      let fin = done ?? eval.finish(isCancelled: stop)
      res?.release()
      loop.execute {
        own.value.value?.task = nil
        cbs.value.1(fin)
      }
    }
  }
  func yield(_ d: Data) -> Bool { cont.map { if case .terminated = $0.yield(d) { false } else { true } } ?? false }
  func finishInput() { cont.pop()?.finish() }
  func cancel() {
    finishInput()
    stopped.withLock { $0 = true }
    task?.cancel()
  }
}
final class BodyTap: Cancelable {
  private let lim: PxLim, maxQ: Int, onDone: (BodyPeek) -> Void, q = PLock(initialState: 0)
  private var scan: ScanPump?, raw: Int64 = 0, finReq = false, settled = false, cancelled = false
  var isSettled: Bool { settled }
  init(_ loop: EL, _ budgets: OFB?, _ hs: [HFld], _ plan: BodyMatchPlan, _ lim: PxLim, _ cache: PatCache, _ early: Bool = true, _ maxQ: Int = 4 * 1_048_576, _ onDone: @escaping (BodyPeek) -> Void) {
    (self.lim, self.maxQ, self.onDone) = (lim, max(1, maxQ), onDone)
    let res: OFRes?
    do { res = try budgets?.reserve(category: .bodyScan, bytes: ScanPump.budgetBytes) } catch {
      loop.onLoop { [weak self] in self?.settle(.skipped(.bodySkippedUnavailable)) }
      return
    }
    let qBox = q
    scan = ScanPump(loop, hs, plan, lim, cache, false, early, res, onChunk: { d in qBox.withLock { $0 = max(0, $0 - d.count) } }, onFin: { [weak self] in self?.settle($0) })
  }
  func tap(_ bs: Buf) {
    let n = bs.len, limQ = maxQ
    guard !settled, !finReq, !cancelled, n > 0 else { return }
    guard let scan, scan.hasCont else { return settle(.skipped(.bodySkippedUnavailable)) }
    guard raw + Int64(n) <= Int64(lim.conditionBodyBytes) else { return settle(.skipped(.bodyTooLarge)) }
    guard q.withLock({ v in
      guard v + n <= limQ else { return false }
      v += n
      return true
    }) else { return settle(.skipped(.bodySkippedBusy)) }
    raw += Int64(n)
    _ = scan.yield(Data(bs.view))
  }
  func finish() {
    guard !settled, !finReq, !cancelled else { return }
    finReq = true
    if scan == nil { settle(.skipped(.bodySkippedUnavailable)) } else if raw == 0 { settle(.empty) } else { scan?.finishInput() }
  }
  func cancel() {
    guard !cancelled else { return }
    (cancelled, settled) = (true, true)
    scan?.cancel()
  }
  private func settle(_ p: BodyPeek) {
    guard !settled, !cancelled else { return }
    settled = true
    scan?.cancel()
    onDone(p)
  }
}
final class BodyPeeker: BodyGate {
  private enum Phase { case col, drain, fin, done }
  private let cap: Int64, exp: Int64?, early: Bool, onOK: (BodyPeekCompletion) -> Void, onFail: (BodyFail) -> Void
  private var ph = Phase.col, scan: ScanPump?, finSrc: BodySrc?, sStop = false, qC = 0, qB = 0, term: BodyPeek?, pend: BodyPeek?, tail: [BodyTailPart] = []
  private(set) var received: Int64 = 0
  override var isCollecting: Bool { ph == .col || ph == .drain }
  override var isAppending: Bool { ph == .col }
  override var canRead: Bool { ph == .col && !receivedEnd && spool?.canRead == true && qC < 2 && qB < 131_072 }
  init(_ host: HTTPExchange, _ io: BodyFileIO, _ lim: PxLim, _ exp: Int64?, _ hs: [HFld], _ dir: PDir, _ plan: BodyMatchPlan, _ mat: Bool, _ early: Bool, _ onOK: @escaping (BodyPeekCompletion) -> Void, _ onFail: @escaping (BodyFail) -> Void) throws {
    let cap = min(Int64(lim.conditionBodyBytes), Int64(io.limits.breakpointBodyBytes))
    if let exp {
      guard exp >= 0 else { throw BodyFail.unavailable }
      guard exp <= cap else { throw BodyFail.tooLarge }
    }
    let res = try io.budgets.reserve(category: .bodyScan, bytes: ScanPump.budgetBytes), sp: BodySpool
    do { sp = try BodySpool(exp, io: io) } catch {
      res.release()
      throw error
    }
    (self.cap, self.exp, self.early, self.onOK, self.onFail) = (cap, exp, early, onOK, onFail)
    super.init(host, dir, sp, lim.rewriteSeconds, lim.conditionBodyTotalSeconds)
    scan = ScanPump(loop, hs, plan, lim, host.cache, mat, early, res, onOut: { [weak self] out, n in
      guard let self else { return }
      (qC, qB) = (max(0, qC - 1), max(0, qB - n))
      guard ph == .col, !sStop else { return }
      switch out {
      case .needMore: self.host?.gateChanged()
      case .overflowTooLarge: beginDrain(.skipped(.bodyTooLarge))
      case .earlyDecided(let p): early ? beginDrain(p) : setTerm(p)
      case .failed(let c): (early || exp == nil) ? beginDrain(.skipped(c)) : setTerm(.skipped(c))
      }
    }, onFin: { [weak self] p in
      guard let self else { return }
      sStop = true
      if ph == .fin, pend == nil {
        pend = p
        tryComplete()
      }
    })
  }
  override func start() {
    guard ph == .col else { return }
    startDeadlines { [weak self] in if self?.ph == .col { self?.fail(.timedOut) } }
    host?.gateChanged()
  }
  @discardableResult override func append(_ bs: Buf) -> Future<Void> {
    guard isCollecting, !receivedEnd else { return loop.fail(FSErr(.cancelled)) }
    let n = Int64(bs.len)
    received += n
    if let exp, received > exp {
      fail(.tooLarge)
      return loop.fail(FSErr(.fileTooLarge))
    }
    if ph == .drain || received > cap {
      if n > 0 { tail.append(.body(bs.copy)) }
      if ph == .col { beginDrain(.skipped(.bodyTooLarge)) }
      return loop.ok
    }
    if n > 0, !sStop, scan?.yield(Data(bs.view)) == true { (qC, qB) = (qC + 1, qB + Int(n)) }
    return super.append(bs)
  }
  override func finishBody(_ ts: [HFld]) {
    guard isCollecting, !receivedEnd else { return }
    receivedEnd = true
    if ph == .drain { return tail.append(.end(ts)) }
    guard spool != nil else { return }
    ph = .fin
    cancelDeadlines()
    host?.gateChanged()
    guard ph == .fin else { return }
    finishSpool(ts, { [weak self] in self?.ph == .fin }, { [weak self] in self?.fail(Self.mapError($0)) }) { [weak self] s in
      self?.finSrc = s
      self?.tryComplete()
    }
    if let p = term ?? (received == 0 ? .empty : (scan?.hasCont == true ? nil : .skipped(.bodySkippedUnavailable))) {
      (pend, sStop) = (p, true)
      scan?.cancel()
      tryComplete()
    } else { scan?.finishInput() }
  }
  override func bodyFailed(_ e: Error, op: UUID?) { if isCollecting { fail(Self.mapError(e)) } }
  override func abandon() { if ph != .done { resolve() } }
  private func setTerm(_ p: BodyPeek) {
    (term, sStop) = (p, true)
    scan?.cancel()
    host?.gateChanged()
  }
  private func beginDrain(_ p: BodyPeek) {
    guard ph == .col else { return }
    (ph, pend, sStop) = (.drain, p, true)
    cancelDeadlines()
    scan?.cancel()
    host?.gateChanged()
    guard ph == .drain else { return }
    func done(_ s: BodySrc?) {
      guard ph == .drain, let p = pend else { return s?.cancel() ?? () }
      let t = tail.popAll()
      resolve()
      onOK(.prefix(source: s, tail: t, peek: p))
    }
    guard (spool?.received ?? 0) > 0 else {
      cancelSpool()
      return loop.onLoop { [weak self] in if self != nil { done(nil) } }
    }
    finishSpool([], prefix: true, { [weak self] in self?.ph == .drain && self?.pend != nil }, { [weak self] in self?.fail(Self.mapError($0)) }) { [weak self] s in if self != nil { done(s) } else { s.cancel() } }
  }
  private func tryComplete() {
    guard ph == .fin, let s = finSrc, let p = pend else { return }
    (finSrc, pend) = (nil, nil)
    resolve()
    onOK(.complete(s, p))
  }
  private func fail(_ f: BodyFail) {
    guard ph != .done else { return }
    resolve()
    onFail(f)
  }
  private func resolve() {
    (ph, sStop, pend) = (.done, true, nil)
    cancelSpool()
    finSrc.stop()
    tail.removeAll()
    scan?.cancel()
  }
}
final class BodyRewriteGate: BodyGate {
  private enum Phase { case col, xform, write, done }
  private let io: BodyFileIO, lim: PxLim, cache: PatCache, head: MHead, srcVer: WireVer
  let steps: [BodyRewriteStep]
  private let onOK: (BodyCont, [ROut]) -> Void, onFail: (BodyFail, [ROut]) -> Void
  private var ph = Phase.col, col: BodySrc?, rx: Int64 = 0, xTask: Task<Void, Never>?, cancelRep: (() -> Void)?
  override var isCollecting: Bool { ph == .col }
  init(
    _ host: HTTPExchange, _ io: BodyFileIO, _ dir: PDir, _ steps: [BodyRewriteStep], _ head: MHead, _ exp: Int64?, _ ver: WireVer, _ col: BodySrc?,
    _ onOK: @escaping (BodyCont, [ROut]) -> Void, _ onFail: @escaping (BodyFail, [ROut]) -> Void) throws {
    if let len = col?.size ?? exp, len > Int64(io.limits.rewriteBodyBytes) { throw BodyFail.tooLarge }
    (self.io, lim, cache, self.steps, self.head, srcVer, self.onOK, self.onFail) = (io, io.limits, host.cache, steps, head, ver, onOK, onFail)
    super.init(host, dir, col == nil ? try BodySpool(exp, io: io) : nil, io.limits.rewriteSeconds, io.limits.rewriteTotalSeconds)
    if let col { (self.col, rx, receivedEnd, ph) = (col, col.size, true, .xform) }
  }
  override func start() {
    if ph == .xform, xTask == nil, let col {
      host?.gateChanged()
      if ph == .xform { beginTransform(col) }
    } else if ph == .col {
      startDeadlines { [weak self] in if self?.ph == .col { self?.fail(.timedOut) } }
      host?.gateChanged()
    }
  }
  @discardableResult override func append(_ bs: Buf) -> Future<Void> {
    guard isCollecting, !receivedEnd else { return loop.fail(FSErr(.cancelled)) }
    let n = Int64(bs.len)
    guard rx + n <= Int64(lim.rewriteBodyBytes) else {
      fail(.tooLarge)
      return loop.fail(FSErr(.fileTooLarge))
    }
    rx += n
    return super.append(bs)
  }
  override func finishBody(_ ts: [HFld]) {
    guard isCollecting, !receivedEnd, spool != nil else { return }
    receivedEnd = true
    finishSpool(ts, { [weak self] in self?.ph == .col }, { [weak self] in self?.bodyFailed($0, op: nil) }) { [weak self] s in
      guard let self else { return s.cancel() }
      cancelDeadlines()
      (col, ph) = (s, .xform)
      host?.gateChanged()
      if ph == .xform { beginTransform(s) }
    }
    host?.gateChanged()
  }
  override func bodyFailed(_ e: Error, op: UUID?) { if isCollecting { fail(Self.mapError(e)) } }
  override func abandon() { if ph != .done { resolve() } }
  private func beginTransform(_ src: BodySrc) {
    let (b, ov) = encChoice == .removeEncoding ? src.size.addingReportingOverflow(2 * Int64(lim.rewriteBodyBytes)) : src.size.multipliedReportingOverflow(by: 3)
    guard !ov, let res = try? io.budgets.reserve(category: .editor, bytes: b) else { return complete(nil, skipped(.bodySkippedBusy)) }
    let (steps, lim, cache) = (self.steps, self.lim, self.cache), ct = head.headers.values(for: "content-type").first, encs = head.headers.values(for: "content-encoding"), ce = encs.isEmpty ? nil : encs.joined(separator: ", ")
    xTask = loop.runTask({ try await BodyRewriter.apply(steps: steps, to: try await readAllExactBody(src), contentType: ct, contentEncoding: ce, limits: lim, cache: cache) }) { [weak self] out in
      guard let self, ph == .xform else { return res.release() }
      xTask = nil
      func fallback(_ os: [ROut]? = nil) {
        res.release()
        complete(nil, os ?? skipped(.bodySkippedUnavailable))
      }
      if case .success(.rewritten(let d, let os)) = out, let w = try? io.write(d) {
        (cancelRep, ph) = (w.cancel, .write)
        return w.fut.onLoop { [weak self] r in
          guard let self, ph == .write else {
            res.release()
            return r.cancelSuccess()
          }
          cancelRep = nil
          if case .success(let s) = r {
            res.release()
            complete(s, os)
          } else { fallback() }
        }
      }
      if case .success(.unchanged(let os)) = out { fallback(os) } else { fallback() }
    }
  }
  private func skipped(_ c: RuleOutcomeCode) -> [ROut] { steps.map { .init(ruleID: $0.ruleID, code: c, actionIndex: $0.actionIndex) } }
  private var encChoice: BodyEncodingChoice { head.headers.contains { $0.name.lwr == "content-encoding" && BodyContentCodec.hasRealEncoding($0.value) } ? .removeEncoding : .unchanged }
  private func complete(_ rw: BodySrc?, _ os: [ROut]) {
    guard let orig = col.pop() else { return rw?.cancel() ?? () }
    let chg = rw != nil, src = rw ?? orig
    if chg { orig.cancel() }
    resolve()
    onOK(.init(source: src, original: head, descriptor: .init(length: src.size, complete: true, changed: chg, encodingChoice: chg ? encChoice : .unchanged, trailers: orig.trailers), bytesChanged: chg, version: srcVer), os)
  }
  private func fail(_ f: BodyFail) {
    guard ph != .done else { return }
    resolve()
    onFail(f, skipped(.rejected))
  }
  private func resolve() {
    ph = .done
    cancelSpool()
    xTask.stop()
    col.stop()
    cancelRep.pop()?()
  }
}
struct BreakpointTicketID: Hashable, Sendable { var raw = UUID() }
struct BreakpointCommandToken: Hashable, Sendable { let ticketID: BreakpointTicketID, generation: UInt64, revision: UInt64 }
enum BreakpointTicketState: Sendable { case pausedHeaders, collectingBody, pausedBody, forwarding, cancelled, expired, failed }
enum BreakpointRouteKind: Sendable { case network, local }
enum BreakpointBodyUnavailableReason: Sendable { case knownLengthTooLarge }
enum BreakpointBodyEdit: Sendable { case unchanged, replace(Data), replaceSource(BodySrc) }
enum BreakpointCommandResult: Sendable, Equatable { case accepted, expired, invalid, unsupported }
enum BreakpointEndReason: Sendable { case cancelled, expired }
enum ExistingBreakpointPolicy: Sendable { case keep, cancel }
enum BreakpointReservationError: Error { case capacity }
protocol BreakpointClock: Sendable { var now: NIODeadline { get } }
struct SystemBreakpointClock: BreakpointClock { var now: NIODeadline { .now() } }
struct BreakpointTicket: Sendable {
  let token: BreakpointCommandToken, contextID: UUID, flowID: Int?, direction: PDir, originalHead: MHead
  var effectiveHead: MHead
  let routeKind: BreakpointRouteKind, source: Prov.Source, mode: BreakpointPauseMode
  var state: BreakpointTicketState
  let matchedAt: NIODeadline, deadline: NIODeadline, matches: RuleMatchSummary
  var bodyLength: Int64? = nil, bodyUnavailable: BreakpointBodyUnavailableReason? = nil
}
struct BreakpointEdit: Sendable {
  var head: MHead, body: BreakpointBodyEdit? = nil, bodyEncodingChoice: BodyEncodingChoice = .unchanged
  var editorReservation: OFRes? = nil, editorPin: BodyRT.Pin? = nil
}
enum BreakpointCommand: Sendable {
  case `continue`(token: BreakpointCommandToken, edit: BreakpointEdit)
  case cancel(token: BreakpointCommandToken), collectBody(token: BreakpointCommandToken)
  var token: BreakpointCommandToken { switch self { case .continue(let t, _), .cancel(let t), .collectBody(let t): t } }
}
typealias BPTk = BreakpointCommandToken
typealias BPRes = BreakpointCommandResult
final class BreakpointCoordinator: Sendable {
  typealias Reply = @Sendable (BPRes) -> Void
  enum Delivery: Sendable { case command(BreakpointCommand, op: UUID), end(BreakpointEndReason) }
  private struct Pending: Sendable { let id: UUID, isCancel: Bool, reply: Reply }
  private struct Entry: Sendable {
    var t: BPTicket
    let deliver: @Sendable (Delivery) -> Void
    var pend: Pending? = nil, body: BodySrc? = nil, io: BodyFileIO? = nil, imp: BodySrc? = nil
    func finish(_ res: BPRes, _ end: BreakpointEndReason? = nil) {
      body?.cancel()
      imp?.cancel()
      pend?.reply(res)
      if let end { deliver(.end(end)) }
    }
  }
  private struct State: Sendable {
    var es: [BreakpointTicketID: Entry] = [:], obs: [UUID: AsyncStream<UInt64>.Continuation] = [:], rev: UInt64 = 0, adm = true, stopped = false
    func match(_ tok: BPTk) -> Entry? { es[tok.ticketID].flatMap { $0.t.token == tok ? $0 : nil } }
    mutating func changed() {
      rev &+= 1
      obs.values.forEach { $0.yield(rev) }
    }
    mutating func remove(_ id: BreakpointTicketID) -> Entry? {
      guard let e = es.pop(id) else { return nil }
      changed()
      return e
    }
    mutating func swapImp(_ tok: BPTk, _ src: BodySrc?, _ paused: Bool) -> (Bool, BodySrc?) {
      guard var e = match(tok), !paused || e.t.state == .pausedBody else { return (false, nil) }
      let old = e.imp
      e.imp = src
      es[tok.ticketID] = e
      return (true, old)
    }
  }
  private let state = PLock(initialState: State())
  let clock: any BreakpointClock, limits: PxLim
  init(clock: any BreakpointClock = SystemBreakpointClock(), limits: PxLim = PxLim()) { (self.clock, self.limits) = (clock, limits) }
  func validatePauseMode(_ m: BreakpointPauseMode, bodySupported: Bool = false) throws {
    if m == .fullBody, !bodySupported { try state.withLock { if $0.adm { throw RuleFailure.unsupported("fullBodyBreakpoint") } } }
  }
  @discardableResult func reserve(_ t: BPTicket, _ deliver: @escaping @Sendable (Delivery) -> Void) throws -> BPTk? {
    try state.withLock { s in
      guard !s.stopped else { throw BreakpointReservationError.capacity }
      guard s.adm else { return nil }
      try MVal.validateBreakpointHeadBudget(t.originalHead, limits: limits)
      try MVal.validateBreakpointHeadBudget(t.effectiveHead, limits: limits)
      guard s.es[t.token.ticketID] == nil, s.es.count < limits.ticketCount, s.es.values.filter({ $0.t.contextID == t.contextID }).count < limits.ticketsPerContext else { throw BreakpointReservationError.capacity }
      s.es[t.token.ticketID] = Entry(t: t, deliver: deliver)
      s.changed()
      return t.token
    }
  }
  func perform(_ cmd: BreakpointCommand) async -> BPRes { await withCheckedContinuation { c in perform(cmd) { c.resume(returning: $0) } } }
  func perform(_ cmd: BreakpointCommand, reply: @escaping Reply) {
    let op = UUID()
    let (e, imm, adm, sup) = state.withLock { s -> (Entry?, BPRes?, BreakpointCommand?, Pending?) in
      var out = cmd
      guard var e = s.match(cmd.token) else { return (nil, .invalid, nil, nil) }
      if clock.now >= e.t.deadline { return (s.remove(cmd.token.ticketID), .expired, nil, nil) }
      let isCancel: Bool = if case .cancel = cmd { true } else { false }
      let ok: Bool = switch cmd {
      case .cancel: e.pend?.isCancel != true
      case .collectBody: e.pend == nil && e.t.state == .pausedHeaders
      case .continue: e.pend == nil && (e.t.state == .pausedHeaders || e.t.state == .pausedBody)
      }
      guard ok else { return (nil, .invalid, nil, nil) }
      if case .continue(let tok, var edit) = cmd, case .replace(let d) = edit.body {
        guard e.t.state == .pausedBody, d.count <= limits.editorBodyBytes, let io = e.io, let (res, pin) = try? io.reserve(.editor, Int64(d.count)) else { return (nil, .invalid, nil, nil) }
        (edit.editorReservation, edit.editorPin) = (res, pin)
        out = .continue(token: tok, edit: edit)
      }
      let old = e.pend
      e.pend = Pending(id: op, isCancel: isCancel, reply: reply)
      s.es[cmd.token.ticketID] = e
      return (e, nil, out, old)
    }
    if let imm {
      e?.finish(imm, .expired)
      return reply(imm)
    }
    sup?.reply(.invalid)
    e?.deliver(.command(adm!, op: op))
  }
  func isPending(_ tok: BPTk, _ op: UUID) -> Bool { state.withLock { $0.match(tok)?.pend?.id == op } }
  func complete(_ tok: BPTk, _ op: UUID, _ result: BPRes, _ retain: Bool = false) -> Bool {
    let (exp, p, r) = state.withLock { s -> (Entry?, Pending?, BPRes) in
      guard var e = s.match(tok), let p = e.pend, p.id == op else { return (nil, nil, result) }
      if clock.now >= e.t.deadline { return (s.remove(tok.ticketID), nil, .expired) }
      if result == .invalid || result == .unsupported || retain {
        e.pend = nil
        s.es[tok.ticketID] = e
      } else { _ = s.remove(tok.ticketID) }
      return (nil, p, result)
    }
    exp?.finish(r, .expired)
    p?.reply(r)
    return p != nil && exp == nil
  }
  func claimBodyFailure(_ tok: BPTk, _ op: UUID?) -> BPRes? {
    guard let (e, r) = state.withLock({ s -> (Entry, BPRes)? in
      guard let e = s.match(tok) else { return nil }
      let exp = clock.now >= e.t.deadline
      guard exp || (e.pend?.isCancel != true && (op.map { e.pend?.id == $0 } ?? (e.t.state == .collectingBody))) else { return nil }
      return (s.remove(tok.ticketID)!, exp ? .expired : .invalid)
    }) else { return nil }
    e.finish(r)
    return r
  }
  func claimExpiry(_ tok: BPTk) -> Bool { drop(tok, .expired) { clock.now >= $0.t.deadline } }
  func remove(_ tok: BPTk, _ res: BPRes = .invalid) { _ = drop(tok, res) { _ in true } }
  private func drop(_ tok: BPTk, _ res: BPRes, _ pred: @Sendable (Entry) -> Bool) -> Bool {
    guard let r = state.withLock({ s in s.match(tok).flatMap { pred($0) ? s.remove(tok.ticketID) : nil } }) else { return false }
    r.finish(res)
    return true
  }
  private func updateLive(_ tok: BPTk, when pred: @Sendable (Entry) -> Bool = { _ in true }, _ fn: @Sendable (inout Entry) -> Void) -> Bool {
    state.withLock { s in
      guard var e = s.match(tok), e.pend?.isCancel != true, clock.now < e.t.deadline, pred(e) else { return false }
      fn(&e)
      s.es[tok.ticketID] = e
      s.changed()
      return true
    }
  }
  func collecting(_ tok: BPTk, _ io: BodyFileIO) -> Bool { updateLive(tok) { ($0.t.state, $0.io) = (.collectingBody, io) } }
  func bodyReady(_ tok: BPTk, _ src: BodySrc) -> Bool {
    let ok = updateLive(tok, when: { $0.t.state == .collectingBody }) { ($0.body, $0.t.bodyLength, $0.t.state) = (src, src.size, .pausedBody) }
    if !ok { src.cancel() }
    return ok
  }
  func bodyUnavailable(_ tok: BPTk, _ r: BreakpointBodyUnavailableReason) { _ = updateLive(tok) { $0.t.bodyUnavailable = r } }
  private func pausedEntry(_ tok: BPTk) -> Entry? { state.withLock { s in s.match(tok).flatMap { $0.t.state == .pausedBody ? $0 : nil } } }
  func bodyPreview(token: BPTk, offset: Int64, maxBytes: Int) async throws -> Data {
    guard let src = pausedEntry(token)?.body else { throw FSErr(.cancelled) }
    let bs = try await src.read(offset: offset, maxBytes: min(65_536, max(0, maxBytes)))
    guard state.withLock({ $0.match(token) != nil }) else { throw FSErr(.cancelled) }
    return bs
  }
  func replaceBodyFromFile(token: BPTk, url: URL) async throws -> BodySrc {
    guard let io = pausedEntry(token)?.io else { throw FSErr(.cancelled) }
    let src = try await io.importFile(url, limit: Int64(limits.breakpointBodyBytes)), (ok, old) = state.withLock { $0.swapImp(token, src, true) }
    old?.cancel()
    if ok { return src }
    src.cancel()
    throw FSErr(.cancelled)
  }
  func releaseImported(_ tok: BPTk, preserving id: UUID? = nil) {
    let (_, src) = state.withLock { $0.swapImp(tok, nil, false) }
    if src?.lease.id != id { src?.cancel() }
  }
  func ownsReplacement(_ src: BodySrc, _ tok: BPTk) -> Bool { state.withLock { $0.match(tok)?.imp?.lease.id == src.lease.id } }
  func snapshot() -> [BPTicket] { state.withLock { $0.es.values.map(\.t) } }
  func changes() -> AsyncStream<UInt64> {
    let id = UUID()
    return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { cont in
      state.withLock { s in
        s.obs[id] = cont
        cont.yield(s.rev)
      }
      cont.onTermination = { [weak self] _ in _ = self?.state.withLock { $0.obs.pop(id) } }
    }
  }
  func revoke(flowIDs: Set<Int>, reason: BreakpointEndReason) { end({ $0.flowID.map(flowIDs.contains) ?? false }, reason) }
  func setAdmissionEnabled(_ on: Bool, existing: ExistingBreakpointPolicy) { end({ _ in existing == .cancel }, .cancelled) { $0.adm = on } }
  func beginRun() { state.withLock { $0.stopped = false } }
  func shutdown() { end({ _ in true }, .cancelled) { $0.stopped = true } }
  private func end(_ pred: @Sendable (BPTicket) -> Bool, _ r: BreakpointEndReason, _ upd: @Sendable (inout State) -> Void = { _ in }) {
    state.withLock { s -> [Entry] in
      upd(&s)
      let hit = s.es.values.filter { pred($0.t) }
      hit.forEach { s.es.pop($0.t.token.ticketID) }
      if !hit.isEmpty { s.changed() }
      return hit
    }.forEach { $0.finish(r == .expired ? .expired : .invalid, r) }
  }
}
final class BreakpointGate: BodyGate {
  enum Continuation { case request(RuleCont), response(ResHead, (ResHead) -> Void) }
  private struct BadEdit: Error {}
  private let coord: BPCoord, io: BodyFileIO?, srcVer: WireVer, method: String
  private var paused = false, done = false, col = false, t: BPTicket?, cont: Continuation?, timer: Scheduled<Void>?
  private var cancelRep: (() -> Void)?, body: BodySrc?, chk: BodySrc?, comp: Task<Void, Never>?
  override var isCollecting: Bool { col && !done }
  init(_ host: HTTPExchange, _ coord: BPCoord, _ dir: PDir, _ ver: WireVer, _ method: String) {
    (self.coord, io, srcVer, self.method) = (coord, host.bodyIO, ver, method)
    super.init(host, dir)
  }
  @discardableResult func pause(_ tk: BPTicket, _ c: Continuation) throws -> Bool {
    let own = Bound(self, eventLoop: loop)
    guard try coord.reserve(tk, { [loop] d in loop.execute { own.value.receive(d) } }) != nil else { return false }
    (t, cont, paused, timer) = (tk, c, true, loop.at(tk.deadline, self) { $0.expire() })
    host?.bpPaused(true)
    if tk.mode == .fullBody { _ = try startCol() }
    return true
  }
  private func startCol() throws -> BPRes {
    guard let t, let io else { throw RuleFailure.unsupported("fullBodyBreakpoint") }
    let fs = Hdrs(fields: t.originalHead.headers), exps = dir == .request ? fs["expect"] : []
    guard HTTPExchange.expect100(exps) else { throw RuleFailure.unsupported("fullBodyExpect") }
    if let pre = host?.takePeek(dir) {
      guard pre.size <= Int64(coord.limits.breakpointBodyBytes) else {
        pre.cancel()
        coord.bodyUnavailable(t.token, .knownLengthTooLarge)
        return .unsupported
      }
      guard coord.collecting(t.token, io), coord.bodyReady(t.token, pre) else {
        pre.cancel()
        if coord.clock.now >= t.deadline { expire() }
        return .invalid
      }
      (body, col, receivedEnd) = (pre, false, true)
      host?.gateChanged()
      return .accepted
    }
    var exp = fs.clInt64
    if case .response(let st, _, _) = t.originalHead, !HTTPWire.bodyAllowed(.init(rawValue: method), .init(statusCode: st)) { exp = 0 }
    if dir == .request, srcVer != .http2, exp == nil, !fs.hasTE { exp = 0 }
    if let exp, exp > Int64(coord.limits.breakpointBodyBytes) {
      coord.bodyUnavailable(t.token, .knownLengthTooLarge)
      return .unsupported
    }
    let sp = try BodySpool(exp, io: io)
    guard coord.collecting(t.token, io) else {
      sp.cancel()
      return .invalid
    }
    (spool, col) = (sp, true)
    if !exps.isEmpty { host?.send100() }
    host?.gateChanged()
    return .accepted
  }
  override func finishBody(_ ts: [HFld]) {
    guard isCollecting, !receivedEnd, spool != nil else { return }
    receivedEnd = true
    finishSpool(ts, { [weak self] in self?.done == false && self?.t != nil }, { [weak self] in self?.bodyFailed($0) }) { [weak self] s in
      guard let self, let t else { return s.cancel() }
      guard coord.clock.now < t.deadline else {
        s.cancel()
        return expire()
      }
      guard coord.bodyReady(t.token, s) else {
        if coord.clock.now >= t.deadline { expire() }
        return
      }
      (body, col) = (s, false)
      host?.gateChanged()
    }
    host?.gateChanged()
  }
  private func receive(_ d: BPCoord.Delivery) {
    guard !done, let t, cont != nil else { return }
    switch d {
    case .end(let r): applyEnd(r)
    case .command(let cmd, let op):
      guard cmd.token == t.token, coord.isPending(t.token, op) else { return }
      guard coord.clock.now < t.deadline else { return expire() }
      switch cmd {
      case .continue(_, let edit): handleCont(edit, t, op)
      case .cancel:
        coord.releaseImported(t.token)
        if coord.complete(t.token, op, .accepted) { applyEnd(.cancelled) }
      case .collectBody:
        do { _ = coord.complete(t.token, op, try startCol(), true) }
        catch is RuleFailure { _ = coord.complete(t.token, op, .unsupported, true) }
        catch { bodyFailed(error, op: op) }
      }
    }
  }
  private func handleCont(_ edit: BreakpointEdit, _ t: BPTicket, _ op: UUID) {
    do {
      try MVal.validateBreakpointHeadBudget(edit.head, limits: coord.limits)
      guard !col else { throw BadEdit() }
      guard let body else {
        if let b = edit.body, case .unchanged = b {} else if edit.body != nil { throw BadEdit() }
        try MVal.validateEdit(original: t.effectiveHead, edited: edit.head, body: .init(length: nil, complete: false, changed: false), upgradeCandidate: MVal.isUpgradeCandidate(t.originalHead.headers), limits: coord.limits)
        return accept(edit, nil, nil, op)
      }
      let chg: Bool = if case .replace = edit.body { true } else if case .replaceSource = edit.body { true } else { false }
      if dir == .request, t.routeKind == .local, chg { throw BadEdit() }
      let len: Int64
      switch edit.body {
      case .replace(let d):
        guard d.count <= coord.limits.editorBodyBytes else { throw BadEdit() }
        len = Int64(d.count)
      case .replaceSource(let s):
        guard coord.ownsReplacement(s, t.token), s.size <= Int64(coord.limits.breakpointBodyBytes) else { throw BadEdit() }
        len = s.size
      default: len = body.size
      }
      let desc = HTTPBodyDescriptor(length: len, complete: true, changed: chg, encodingChoice: edit.bodyEncodingChoice, trailers: body.trailers)
      let plan = try HTTPWire.plan(orig: t.effectiveHead, edited: edit.head, body: desc, src: srcVer, dst: srcVer, method: method, limits: coord.limits)
      if case .replace(let d) = edit.body, plan.bodyAllowed {
        guard let io else { throw BadEdit() }
        let (fut, cancel) = try io.write(d)
        cancelRep = cancel
        fut.onLoop { [weak self] r in
          guard let self, !done, let cur = self.t, coord.isPending(cur.token, op) else { return r.cancelSuccess() }
          cancelRep = nil
          if case .success(let s) = r { accept(edit, s, desc, op) } else if let e = r.err { bodyFailed(e, op: op) }
        }
      } else {
        let src: BodySrc = if case .replaceSource(let r) = edit.body, plan.bodyAllowed { r } else { body }
        var sel = desc
        if !plan.bodyAllowed { (sel.length, sel.changed) = (src.size, false) }
        accept(edit, src, sel, op, ignored: chg && !plan.bodyAllowed)
      }
    } catch { _ = coord.complete(t.token, op, .invalid) }
  }
  private func accept(_ edit: BreakpointEdit, _ src: BodySrc?, _ desc: HTTPBodyDescriptor?, _ op: UUID, bytesChanged: Bool? = nil, ignored: Bool = false) {
    guard let t, let cont, !done, coord.isPending(t.token, op) else { return src?.cancel() ?? () }
    guard coord.clock.now < t.deadline else {
      src?.cancel()
      return expire()
    }
    if bytesChanged == nil, desc?.changed == true, let src, let orig = body, src.size == orig.size, src.lease.id != orig.lease.id, let io { return compareBytes(orig, src, edit, desc, t, op, io, ignored) }
    let release: () -> Void
    do {
      switch cont {
      case .response(var h, let res):
        guard case .response(let st, let rsn, let fs) = edit.head else { throw BadEdit() }
        (h.status, h.headers) = (Status(statusCode: st, reasonPhrase: rsn ?? ""), Hdrs(fields: fs))
        release = { res(h) }
      case .request(let req):
        guard case .request(let ed, let fs) = edit.head, case .request(let paused, _) = t.effectiveHead else { throw BadEdit() }
        let next: RuleCont
        if case .network = req {
          let sens: Set<String> = ["authorization", "cookie", "origin", "referer"]
          let exp = fs.filter { f in sens.contains(f.name.lwr) && !t.effectiveHead.headers.contains { $0.name.lwr == f.name.lwr && $0.value == f.value } }
          next = .network(head: .request(ed, headers: RequestRouting.sanitizedHeaders(fs, from: paused, to: ed, preserveCredentials: false, explicitCredentialFields: exp)), body: src)
        } else {
          guard ed == paused else { throw BadEdit() }
          next = req
        }
        release = { [weak host] in host?.runCont(next) }
      }
    } catch { return _ = coord.complete(t.token, op, .invalid) }
    coord.releaseImported(t.token, preserving: src?.lease.id)
    guard coord.complete(t.token, op, .accepted) else { return src?.cancel() ?? () }
    if let src, let desc { host?.acceptBody(.init(source: src, original: t.effectiveHead, descriptor: desc, bytesChanged: desc.changed && bytesChanged != false, version: srcVer, ignoredBodyEdit: ignored), dir) }
    finish(src)
    release()
  }
  private func compareBytes(_ orig: BodySrc, _ src: BodySrc, _ edit: BreakpointEdit, _ desc: HTTPBodyDescriptor?, _ t: BPTicket, _ op: UUID, _ io: BodyFileIO, _ ignored: Bool) {
    chk = src
    comp = loop.runTask({
      var off: Int64 = 0
      while off < src.size {
        try Task.checkCancellation()
        let n = min(65_536, max(1, io.limits.ioChunkBytes), Int(src.size - off)), res = try io.budgets.reserve(category: .io, bytes: Int64(n) * 2)
        defer { res.release() }
        let a = try await orig.read(offset: off, maxBytes: n), b = try await src.read(offset: off, maxBytes: n)
        if a != b { return true }
        guard !a.isEmpty else { throw FSErr(.shortRead) }
        off += Int64(a.count)
      }
      return false
    }) { [weak self] r in
      guard let self, !done else { return src.cancel() }
      (chk, comp) = (nil, nil)
      switch r {
      case .failure(let e as FSErr) where e.code == .operationInFlight || e.code == .capacityExceeded:
        if !coord.ownsReplacement(src, t.token) { src.cancel() }
        _ = coord.complete(t.token, op, .invalid)
      case .failure(let e):
        src.cancel()
        bodyFailed(e, op: op)
      case .success(let chg): accept(edit, src, desc, op, bytesChanged: chg, ignored: ignored)
      }
    }
  }
  override func bodyFailed(_ e: Error, op: UUID? = nil) {
    guard !done, let t, let res = coord.claimBodyFailure(t.token, op) else { return }
    if res == .expired { applyEnd(.expired) } else {
      finish()
      host?.failBody(e, dir)
    }
  }
  private func expire() { if !done, let t, coord.claimExpiry(t.token) { applyEnd(.expired) } }
  private func applyEnd(_ r: BreakpointEndReason) {
    guard !done, t != nil else { return }
    finish()
    host?.bpFailed(r)
  }
  private func finish(_ src: BodySrc? = nil) {
    (done, cont, t) = (true, nil, nil)
    cancelSpool()
    cancelRep.pop()?()
    comp.stop()
    chk.stop()
    if let b = body.pop(), b.lease.id != src?.lease.id { b.cancel() }
    timer.stop()
    if paused {
      paused = false
      host?.bpPaused(false)
    }
  }
  override func abandon() {
    guard !done else { return }
    if let t { coord.remove(t.token) }
    finish()
  }
}
