import Foundation
import os

private typealias US = UnixSocket
private typealias Out = JSONRPCOutbound
private typealias R = StdioRelay
private let lf = Data([0x0A])
private func pfd(_ fd: Int32) -> pollfd { .init(fd: fd, events: Int16(POLLIN), revents: 0) }

public struct StdioRelay: Sendable {
  public static let appUnavailableMessage = "ProxyWoman is not running, or MCP is not enabled in ProxyWoman Settings."
  public static let connectionClosedMessage = "ProxyWoman closed the connection."
  public static let clientName = "proxywoman-mcp", maxInputLineBytes = 1 << 20
  let hsURL: URL, input, output, helloMs, drainMs: Int32
  let log: @Sendable (String) -> Void, connect: @Sendable (String) throws -> Int32
  public init(
    handshakeURL: URL, input: Int32, output: Int32, log: @escaping @Sendable (String) -> Void,
    connect: @escaping @Sendable (String) throws -> Int32 = UnixSocket.connect(path:), helloTimeoutMilliseconds: Int32 = 3000, drainTimeoutMilliseconds: Int32 = 5000
  ) {
    (hsURL, self.input, self.output, self.log, self.connect, helloMs, drainMs) = (handshakeURL, input, output, log, connect, helloTimeoutMilliseconds, drainTimeoutMilliseconds)
  }
  public func run() -> Int32 { RelaySession(self).run() }
}

private final class RelaySession: @unchecked Sendable {
  private struct Unavail: Error { let msg: String }
  private final class Link: @unchecked Sendable {
    let fd: Int32, done = DispatchSemaphore(value: 0)
    init(_ fd: Int32) { self.fd = fd }
    deinit { close(fd) }
    func stop() { shutdown(fd, SHUT_RDWR) }
  }
  private let cfg: R, cond = NSCondition(), outSt = OSAllocatedUnfairLock(initialState: (broken: false, done: false))
  private var link, lastLink: Link?, pending: [JSONRPCID] = [], wR: Int32 = -1, wW: Int32 = -1
  init(_ c: R) { cfg = c }
  private var broken: Bool { outSt.withLock { $0.broken } }
  func run() -> Int32 {
    _ = fcntl(cfg.output, F_SETNOSIGPIPE, 1)
    guard let w = US.makeWakePipe() else { return 1 }
    (wR, wW) = w
    defer {
      outSt.withLock { $0.done = true }
      [w.read, w.write].forEach { close($0) }
    }
    var fr = LineFramer(maxLineBytes: R.maxInputLineBytes), buf = [UInt8](repeating: 0, count: 65_536), st: Int32 = 0
    loop: while !broken {
      var fds = [pfd(cfg.input), pfd(wR)]
      let r = poll(&fds, 2, -1)
      if r < 0 {
        if errno == EINTR { continue }
        st = 1
        break
      }
      if fds[1].revents != 0 {
        var s = [UInt8](repeating: 0, count: 64)
        while US.readRetry(wR, into: &s, maxCount: 64) > 0 {}
        continue
      }
      guard fds[0].revents != 0 else { continue }
      let n = US.readRetry(cfg.input, into: &buf, maxCount: 65_536)
      if n <= 0 {
        if n < 0 && errno == EAGAIN { continue }
        if n < 0 { st = 1 }
        break
      }
      for ev in fr.append(Data(buf[0..<n])) {
        if case .line(let l) = ev { process(l) } else { _ = writeOut(Out.error(id: nil, .invalidRequest("Line >1 MiB"))) }
        if broken { break loop }
      }
    }
    if !broken {
      let dl = Date(timeIntervalSinceNow: TimeInterval(cfg.drainMs) / 1000)
      cond.withLock { while link != nil && !pending.isEmpty { if !cond.wait(until: dl) { return } } }
    }
    let (cur, last) = cond.withLock { () -> (Link?, Link?) in
      defer { (link, pending) = (nil, []) }
      return (link, lastLink)
    }
    cur?.stop()
    _ = last?.done.wait(timeout: .now() + 2)
    return broken ? 1 : st
  }
  private func process(_ line: Data) {
    var p = JSONRPCInbound.parse(line: line)
    if case .invalid = p, let o = try? JSONValue.parse(line), o.objectValue != nil, o["method"] == nil, o["result"] != nil || o["error"] != nil { p = .notification(method: "", params: nil) }
    let id: JSONRPCID? = switch p { case .request(let r, _, _): r case .invalid(let i, _): i case .notification: nil }
    func reply(_ msg: String) {
      switch p {
      case .request(let i, _, _): _ = writeOut(Out.error(id: i, .appUnavailable(msg)))
      case .invalid(let i, let e): _ = writeOut(Out.error(id: i, e))
      case .notification: cfg.log("drop")
      }
    }
    for _ in 0..<2 {
      let lnk: Link
      do { lnk = try cond.withLock { link } ?? connectNew() }
      catch let e as Unavail { return reply(e.msg) }
      catch { return reply(R.appUnavailableMessage) }
      guard cond.withLock({
        guard link === lnk else { return false }
        if let id { pending.append(id) }
        return true
      }) else { continue }
      if US.writeAll(lnk.fd, line + lf) { return }
      if !cond.withLock({
        guard let id else { return true }
        guard let i = pending.firstIndex(of: id) else { return false }
        pending.remove(at: i)
        cond.broadcast()
        return true
      }) { return }
      retire(lnk, R.connectionClosedMessage)
    }
    reply(R.appUnavailableMessage)
  }
  private func retire(_ lnk: Link, _ msg: String) {
    guard let orphans: [JSONRPCID] = cond.withLock({
      guard link === lnk else { return nil }
      defer { cond.broadcast() }
      defer { (link, pending) = (nil, []) }
      return pending
    }) else { return }
    lnk.stop()
    orphans.forEach { _ = writeOut(Out.error(id: $0, .appUnavailable(msg))) }
  }
  private func writeOut(_ line: Data) -> Bool {
    outSt.withLock { s in
      guard !s.broken, !s.done else { return false }
      if US.writeAll(cfg.output, line + lf) { return true }
      s.broken = true
      var b: UInt8 = 1
      _ = write(wW, &b, 1)
      return false
    }
  }
  private func connectNew() throws(Unavail) -> Link {
    let base = R.appUnavailableMessage
    func fail(_ l: String, _ u: String? = nil) -> Unavail {
      cfg.log(l)
      return Unavail(msg: u ?? base)
    }
    let hs: MCPHandshake
    do { hs = try HandshakeFile.read(at: cfg.hsURL) }
    catch let f as HandshakeFile.Failure { throw fail("hs:\(f)", f == .missing ? base : "\(base) (\(f))") }
    catch { throw fail("hs:\(error)") }
    let fd: Int32
    do { fd = try cfg.connect(hs.socketPath) } catch { throw fail("conn:\(error)") }
    US.configureFD(fd, noSigPipe: true)
    let lnk = Link(fd)
    guard US.writeAll(fd, MCPHello(token: hs.token, client: R.clientName, protocolVersion: 1).line() + lf) else { throw fail("hello w") }
    let dl = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, cfg.helloMs)) * 1_000_000
    guard case .success(let p) = US.readTimedLine(fd: fd, maxLineBytes: 4096, deadlineUptimeNs: dl), (try? JSONValue.parse(p.line))?["ok"]?.boolValue == true else { throw fail("hello") }
    cond.withLock { (link, lastLink) = (lnk, lnk) }
    let t = Thread { [self] in readSocket(lnk, p.leftover) }
    t.name = "proxywoman-mcp.socket-reader"
    t.start()
    return lnk
  }
  private func readSocket(_ lnk: Link, _ initD: Data) {
    var fr = LineFramer(maxLineBytes: 8 << 20), buf = [UInt8](repeating: 0, count: 65_536), chunk = initD
    loop: while true {
      for ev in fr.append(chunk) {
        guard case .line(let l) = ev else { break loop }
        if cond.withLock({ !pending.isEmpty }), let v = try? JSONValue.parse(l), v["method"] == nil, let id = JSONRPCID.from(v["id"]) {
          cond.withLock {
            guard link === lnk, let i = pending.firstIndex(of: id) else { return }
            pending.remove(at: i)
            cond.broadcast()
          }
        }
        if !writeOut(l) { break loop }
      }
      let n = US.readRetry(lnk.fd, into: &buf, maxCount: 65_536)
      if n <= 0 { break }
      chunk = Data(buf[0..<n])
    }
    retire(lnk, R.connectionClosedMessage)
    lnk.done.signal()
  }
}
