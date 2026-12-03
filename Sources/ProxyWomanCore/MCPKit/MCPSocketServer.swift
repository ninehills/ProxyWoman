import Foundation
import MCPWire
import os

private typealias US = UnixSocket
private typealias Lock<T> = OSAllocatedUnfairLock<T>
private typealias FID = (dev_t, ino_t)
private typealias SF = MCPSocketServer.StartFailure
private let umaskLock = NSLock(), stgPfx = ".mcpb.", stgName = "s", hsPfx = "." + MCPPaths.handshakeFileName + ".", hsSfx = ".tmp"

private func pfd(_ fd: Int32) -> pollfd { .init(fd: fd, events: Int16(POLLIN), revents: 0) }
private func fid(_ i: stat) -> FID { (i.st_dev, i.st_ino) }
private func st(_ p: String) -> stat? {
  var i = stat()
  return lstat(p, &i) == 0 ? i : nil
}
private func owned(_ i: stat, _ ty: mode_t, _ m: mode_t = 0, _ exp: mode_t = 0) -> Bool { i.st_mode & S_IFMT == ty && i.st_uid == geteuid() && i.st_mode & m == exp }
@discardableResult
private func rmSame(_ p: String, _ id: FID?) -> Bool {
  guard let id else { return false }
  guard let i = st(p) else { return errno == ENOENT }
  return fid(i) == id && (unlink(p) == 0 || errno == ENOENT)
}
private func rmHS(_ p: String, _ id: FID?, _ tok: String) {
  if let id { rmSame(p, id) } else if let h = try? HandshakeFile.read(at: URL(fileURLWithPath: p)), MCPToken.constantTimeEqual(h.token, tok) { unlink(p) }
}
private func prepDir(_ dir: URL, _ creates: Bool) throws(SF) -> mode_t {
  let p = dir.path
  if st(p) == nil {
    if errno != ENOENT { throw .directoryFailed(errno) }
    if !creates { throw .directoryUnsafe }
    let par = dir.deletingLastPathComponent()
    if !par.path.isEmpty && par.path != "/" { try? FileManager.default.createDirectory(at: par, withIntermediateDirectories: true) }
    if mkdir(p, 0o700) != 0 && errno != EEXIST { throw .directoryFailed(errno) }
  }
  let fd = open(p, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
  guard fd >= 0 else { throw [ELOOP, ENOTDIR, ENOENT].contains(errno) ? .directoryUnsafe : .directoryFailed(errno) }
  defer { close(fd) }
  var i = stat()
  guard fstat(fd, &i) == 0 else { throw .directoryFailed(errno) }
  guard owned(i, S_IFDIR, 0o022) else { throw .directoryUnsafe }
  if creates && i.st_mode & 0o7777 != 0o700 {
    guard fchmod(fd, 0o700) == 0 else { throw .directoryFailed(errno) }
    guard fstat(fd, &i) == 0, i.st_mode & 0o7777 == 0o700 else { throw .directoryUnsafe }
  }
  return i.st_mode & 0o7777
}
private func clearAndSweep(_ sp: String, _ dir: String) throws(SF) {
  if let i = st(sp) {
    guard owned(i, S_IFSOCK) else { throw .directoryUnsafe }
    do {
      close(try US.connect(path: sp))
      throw SF.alreadyRunning
    } catch US.Failure.connectFailed(let c) {
      if c == EAGAIN || c == ETIMEDOUT { throw .alreadyRunning }
      if c != ECONNREFUSED && c != ENOENT { throw .bindFailed(c) }
    } catch US.Failure.pathTooLong { throw .pathTooLong }
    catch let f as SF { throw f }
    catch { throw .bindFailed(EIO) }
    guard rmSame(sp, fid(i)) else { throw .directoryUnsafe }
  } else if errno != ENOENT { throw .directoryFailed(errno) }
  for n in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] {
    let p = "\(dir)/\(n)"
    guard let i = st(p), i.st_uid == geteuid() else { continue }
    if n.hasPrefix(hsPfx), n.hasSuffix(hsSfx), n.count > hsPfx.count + hsSfx.count, i.st_mode & S_IFMT == S_IFREG { unlink(p) }
    else if n.hasPrefix(stgPfx), i.st_mode & S_IFMT == S_IFDIR {
      if let s = st("\(p)/\(stgName)"), owned(s, S_IFSOCK) { unlink("\(p)/\(stgName)") }
      rmdir(p)
    }
  }
}
private func bindSock(_ sp: String, _ dir: String, _ useStg: Bool) throws(SF) -> (Int32, Int32, Int32, FID) {
  var stg: String?, bp = sp, clP: String?, clID: FID?, keep = false
  if useStg {
    var tpl = Array("\(dir)/\(stgPfx)XXXXXX".utf8CString)
    guard let c = mkdtemp(&tpl) else { throw .bindFailed(errno) }
    let s = String(cString: c)
    (stg, bp) = (s, "\(s)/\(stgName)")
  }
  defer {
    if !keep, let p = clP { rmSame(p, clID ?? st(p).map(fid)) }
    if let stg {
      unlink("\(stg)/\(stgName)")
      rmdir(stg)
    }
  }
  if let stg, !(st(stg).map { owned($0, S_IFDIR, 0o077) } ?? false) { throw .directoryUnsafe }
  var addr: sockaddr_un
  do { addr = try US.address(for: bp) } catch { throw .pathTooLong }
  let fd = socket(AF_UNIX, SOCK_STREAM, 0)
  guard fd >= 0 else { throw .bindFailed(errno) }
  defer { if !keep { close(fd) } }
  guard US.configureFD(fd, nonblock: true) else { throw .bindFailed(errno) }
  let err: Int32 = umaskLock.withLock {
    let prev = umask(0o077), rc = US.withAddress(&addr) { Darwin.bind(fd, $0, $1) }, e = rc == 0 ? 0 : errno
    umask(prev)
    return e
  }
  guard err == 0 else { throw .bindFailed(err) }
  if stg == nil { clP = bp }
  guard fchmodat(AT_FDCWD, bp, 0o600, AT_SYMLINK_NOFOLLOW) == 0, let bnd = st(bp), owned(bnd, S_IFSOCK, 0o7777, 0o600) else { throw .directoryUnsafe }
  let id = fid(bnd)
  clID = id
  guard listen(fd, 8) == 0 else { throw .bindFailed(errno) }
  if stg != nil {
    guard renamex_np(bp, sp, UInt32(RENAME_EXCL)) == 0 else { throw .bindFailed(errno) }
    clP = sp
  }
  guard let fin = st(sp), owned(fin, S_IFSOCK, 0o7777, 0o600), fid(fin) == id else { throw .directoryUnsafe }
  guard let w = US.makeWakePipe() else { throw .bindFailed(errno) }
  keep = true
  return (fd, w.read, w.write, id)
}

public final class MCPSocketServer: Sendable {
  struct Configuration: Sendable {
    var directory: URL, createsDirectory: Bool
    var maxConnections = 8, maxLineBytes = 1 << 20, helloTimeout: Duration = .seconds(3)
  }
  public enum StartFailure: Error, Equatable { case pathTooLong, directoryUnsafe, directoryFailed(Int32), bindFailed(Int32), tokenFailed, alreadyRunning, handshakeFailed(Int32) }
  static let ack = Data("{\"ok\":true}\n".utf8)
  let configuration: Configuration, makeSession: @Sendable () -> MCPSession, peerCheck: @Sendable (Int32) -> Bool
  private let makeToken: @Sendable () throws -> String, life = NSLock()
  private let runs = Lock(initialState: (active: Run?.none, stopping: [Run]()))

  init(configuration: Configuration, makeSession: @escaping @Sendable () -> MCPSession, peerCheck: @escaping @Sendable (Int32) -> Bool = MCPSocketServer.peerIsCurrentUser, makeToken: @escaping @Sendable () throws -> String = MCPToken.generate) {
    (self.configuration, self.makeSession, self.peerCheck, self.makeToken) = (configuration, makeSession, peerCheck, makeToken)
  }
  deinit {
    beginStop()
    let p = runs.withLock { $0.stopping }
    if !p.isEmpty { DispatchQueue.global(qos: .utility).async { p.forEach { $0.threads.wait() } } }
  }
  private var activeRun: Run? { runs.withLock { $0.active } }
  private func retire(_ r: Run) { runs.withLock { ($0.active, $0.stopping) = (nil, $0.stopping + [r]) } }
  var isRunning: Bool { activeRun.map { !$0.isDown } ?? false }
  var token: String { activeRun.flatMap { $0.isDown ? nil : $0.token } ?? "" }
  static func peerIsCurrentUser(_ fd: Int32) -> Bool {
    var u: uid_t = 0, g: gid_t = 0
    return getpeereid(fd, &u, &g) == 0 && u == geteuid()
  }
  static func currentUmask() -> mode_t {
    umaskLock.withLock {
      let m = umask(0o022)
      umask(m)
      return m
    }
  }
  func start() throws {
    try life.withLock {
      if let r = activeRun {
        guard r.isDown else { throw SF.alreadyRunning }
        retire(r)
      }
      let dir = configuration.directory, sURL = MCPPaths.socketURL(in: dir), sp = sURL.path, hURL = MCPPaths.handshakeURL(in: dir)
      guard MCPPaths.fitsSocketPath(sURL) else { throw SF.pathTooLong }
      let mode = try prepDir(dir, configuration.createsDirectory)
      try clearAndSweep(sp, dir.path)
      let (fd, wR, wW, sID) = try bindSock(sp, dir.path, mode & 0o077 != 0)
      var pub = false
      defer {
        if !pub {
          [fd, wR, wW].forEach { close($0) }
          rmSame(sp, sID)
        }
      }
      let tok: String
      do { tok = try makeToken() } catch { throw SF.tokenFailed }
      let hID: FID?
      do {
        try HandshakeFile.write(.init(version: 1, pid: getpid(), socketPath: sp, token: tok, startedAt: Date()), to: hURL)
        hID = st(hURL.path).map(fid)
      } catch {
        rmHS(hURL.path, nil, tok)
        throw SF.handshakeFailed((error as? POSIXError)?.code.rawValue ?? EIO)
      }
      let run = Run(self, tok, (fd, wR, wW), (sp, sID, hURL.path, hID))
      run.spawn("ProxyWoman.MCP.accept") { run.acceptLoop() }
      runs.withLock { $0.active = run }
      pub = true
    }
  }
  func beginStop() {
    life.withLock {
      guard let r = activeRun else { return }
      retire(r)
      r.down(wake: true)
    }
  }
  func waitUntilStopped() {
    let list = runs.withLock { $0.stopping }
    list.forEach { $0.threads.wait() }
    runs.withLock { s in s.stopping.removeAll { r in list.contains { $0 === r } } }
  }
  func stop() {
    beginStop()
    waitUntilStopped()
  }
}

private final class Run: @unchecked Sendable {
  final class Conn: Sendable {
    let fd: Int32
    private let st = Lock(initialState: (closed: false, cancelled: false, call: Task<Void, Never>?.none))
    init(_ fd: Int32) { self.fd = fd }
    deinit { end(true) }
    var cancelled: Bool { st.withLock { $0.cancelled } }
    func end(_ closeFD: Bool) {
      st.withLock { s -> Task<Void, Never>? in
        if !closeFD { s.cancelled = true }
        if !s.closed {
          shutdown(fd, SHUT_RDWR)
          if closeFD {
            s.closed = true
            Darwin.close(fd)
          }
        }
        defer { if !closeFD { s.call = nil } }
        return closeFD ? nil : s.call
      }?.cancel()
    }
    func setCall(_ c: Task<Void, Never>?) -> Bool {
      st.withLock { s in
        guard c == nil || !s.cancelled else { return false }
        s.call = c
        return true
      }
    }
  }
  let srv: MCPSocketServer, token: String, fd, wR, wW: Int32, pub: (sock: String, sID: FID, hs: String, hID: FID?), threads = DispatchGroup()
  private let lock = Lock(initialState: (conns: [ObjectIdentifier: Conn](), acc: true, down: false, open: true))
  init(_ srv: MCPSocketServer, _ token: String, _ fds: (Int32, Int32, Int32), _ pub: (String, FID, String, FID?)) {
    (self.srv, self.token, fd, wR, wW, self.pub) = (srv, token, fds.0, fds.1, fds.2, pub)
  }
  deinit { closeListen() }
  var isDown: Bool { lock.withLock { $0.down } }
  private func closeListen() {
    lock.withLock {
      guard $0.open else { return }
      $0.open = false
      for d in [fd, wR, wW] { Darwin.close(d) }
    }
  }
  func spawn(_ name: String, _ work: @escaping @Sendable () -> Void) {
    threads.enter()
    let t = Thread { [threads] in
      work()
      threads.leave()
    }
    t.name = name
    t.start()
  }
  func down(wake: Bool = false) {
    let open: [Conn]? = lock.withLock { s in
      if wake && s.open {
        var b: UInt8 = 1
        _ = Darwin.write(wW, &b, 1)
      }
      guard !s.down else { return nil }
      (s.down, s.acc) = (true, false)
      return Array(s.conns.values)
    }
    guard let open else { return }
    rmHS(pub.hs, pub.hID, token)
    rmSame(pub.sock, pub.sID)
    open.forEach { $0.end(false) }
  }
  func acceptLoop() {
    defer { closeListen() }
    let cfg = srv.configuration
    while true {
      var fds = [pfd(fd), pfd(wR)]
      let r = poll(&fds, 2, -1)
      if r < 0 { if errno == EINTR { continue } else { return down() } }
      if fds[1].revents != 0 { return }
      if fds[0].revents & Int16(POLLNVAL | POLLERR) != 0 { return down() }
      guard fds[0].revents & Int16(POLLIN) != 0 else { continue }
      let cfd = Darwin.accept(fd, nil, nil)
      if cfd < 0 {
        if [EINTR, EAGAIN, EWOULDBLOCK, ECONNABORTED].contains(errno) { continue }
        if [EMFILE, ENFILE, ENOBUFS, ENOMEM].contains(errno) {
          var w = pfd(wR)
          if poll(&w, 1, 100) > 0 { return }
          continue
        }
        return down()
      }
      guard US.configureFD(cfd, nonblock: false, noSigPipe: true),
        let conn: Conn = lock.withLock({ s in
          guard s.acc, s.conns.count < cfg.maxConnections else { return nil }
          let c = Conn(cfd)
          s.conns[ObjectIdentifier(c)] = c
          return c
        })
      else {
        close(cfd)
        continue
      }
      let dl = DispatchTime.now().uptimeNanoseconds &+ UInt64(max(0, Int64(cfg.helloTimeout / .nanoseconds(1))))
      spawn("ProxyWoman.MCP.connection") { [self] in serve(conn, dl) }
    }
  }
  private func serve(_ c: Conn, _ helloDL: UInt64) {
    defer {
      lock.withLock { $0.conns[ObjectIdentifier(c)] = nil }
      c.end(true)
    }
    guard srv.peerCheck(c.fd), case .success(let pair) = US.readTimedLine(fd: c.fd, maxLineBytes: 4096, deadlineUptimeNs: helloDL),
      let h = MCPHello.parse(line: pair.line), h.protocolVersion == 1, MCPToken.constantTimeEqual(h.token, token), US.writeAll(c.fd, MCPSocketServer.ack)
    else { return }
    let sess = srv.makeSession()
    var fr = LineFramer(maxLineBytes: srv.configuration.maxLineBytes), buf = [UInt8](repeating: 0, count: 65_536), chunk = pair.leftover
    while true {
      for ev in fr.append(chunk) {
        if c.cancelled { return }
        let reply: Data?
        switch ev {
        case .tooLong: reply = JSONRPCOutbound.error(id: nil, .invalidRequest("Line limit"))
        case .line(let line):
          let ans = Lock<Data?>(initialState: nil), done = DispatchSemaphore(value: 0)
          let call = Task.detached {
            let r = await sess.handle(line: line)
            ans.withLock { $0 = r }
            done.signal()
          }
          if !c.setCall(call) { call.cancel() }
          done.wait()
          _ = c.setCall(nil)
          reply = ans.withLock { $0 }
        }
        if let reply, !US.writeAll(c.fd, reply + Data([0x0A])) { return }
      }
      let n = US.readRetry(c.fd, into: &buf, maxCount: 65_536)
      if n <= 0 { return }
      chunk = Data(buf[0..<n])
    }
  }
}
