import AppKit
import Darwin
import Foundation
import Localization
import MCPWire
@testable import ProxyWomanCore
import SwiftUI
import Testing

typealias IM = InMemorySettingsStorage
var fm: FileManager { .default }
let jEnc = JSONEncoder(), saL = socklen_t(MemoryLayout<sockaddr_in>.size)
extension URL { func sub(_ p: String) -> URL { appendingPathComponent(p) } }
func D(_ s: String) -> Data { Data(s.utf8) }
func U(_ b: [UInt8]) -> String { String(decoding: b, as: UTF8.self) }
func tmpD(_ p: String) -> URL { fm.temporaryDirectory.sub("pw-\(p)-\(UUID().uuidString)") }
func mkD(_ u: URL) throws { try fm.createDirectory(at: u, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
struct Tmo: Error {}
@MainActor func poll(_ ok: () -> Bool) async throws { let end = ContinuousClock.now + .seconds(10)
  while !ok() { guard ContinuousClock.now < end else { throw Tmo() }
    try await Task.sleep(for: .milliseconds(15)) } }
func sa(_ p: UInt16) -> sockaddr_in { .init(sin_len: UInt8(saL), sin_family: sa_family_t(AF_INET), sin_port: p.bigEndian, sin_addr: .init(s_addr: inet_addr("127.0.0.1")), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0)) }
func tmo(_ fd: Int32, _ s: Int, _ us: Int32 = 0) { var tv = timeval(tv_sec: s, tv_usec: us)
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size)) }
func wrAll(_ fd: Int32, _ bs: [UInt8]) -> Bool { var s = 0
  while s < bs.count { let n = bs.withUnsafeBytes { write(fd, $0.baseAddress! + s, bs.count - s) }
    if n <= 0 { if n < 0 && errno == EINTR { continue } else { return false } }
    s += n }
  return true }
func bindSock() throws -> (Int32, Int) { let fd = socket(AF_INET, SOCK_STREAM, 0)
  var one: Int32 = 1, a = sa(0), l = saL
  setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, 4)
  guard fd >= 0, withUnsafeMutablePointer(to: &a, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, l) == 0 && listen(fd, 16) == 0 && getsockname(fd, $0, &l) == 0 } }) else {
    if fd >= 0 { close(fd) }
    throw Tmo() }
  return (fd, Int(UInt16(bigEndian: a.sin_port))) }
func freePort() throws -> Int { let (fd, p) = try bindSock()
  close(fd)
  return p }
final class RecRun: CommandRunner { let rec = UILock<[[String]]>(initialState: [])
  func networksetup(_ a: [String]) throws(CommandError) -> String { rec.withLock { $0.append(a) }
    return "" }
  func networksetupPrivileged(_ c: [[String]]) throws(CommandError) { rec.withLock { $0.append(contentsOf: c) } } }
final class TrustRec: Sendable { let c = UILock(initialState: 0)
  var ops: TrustOperations { .init(isTrusted: { [c] _ in c.withLock { $0 += 1 }
    return false }, install: { [c] _ in c.withLock { $0 += 1 } }, remove: { [c] _ in c.withLock { $0 += 1 } }) } }
@MainActor func isoRT(_ b: URL, extra: [String] = [], run: RecRun = .init(), tr: TrustRec = .init()) throws -> AppRuntime {
  let r = b.sub("r"), h = r.sub("h")
  try mkD(h)
  chmod(r.path, 0o700)
  return try AppRuntime.resolve(arguments: ["/app", IsolatedLaunch.rootArgument, r.path] + extra, environment: ["CFFIXED_USER_HOME": h.path],
    bundleIdentifier: "dev.pwapp.mac.t", temporaryDirectories: [b], home: h, commandRunner: run, trust: tr.ops) }
func http(_ p: Int, _ op: Int, _ path: String, _ m: String = "GET", hdr: String = "", body: String = "") async throws -> [UInt8] {
  let cl = !body.isEmpty || m == "POST" ? "Content-Length: \(body.utf8.count)\r\n" : ""
  let raw = Array("\(m) http://127.0.0.1:\(op)\(path) HTTP/1.1\r\nHost: 127.0.0.1:\(op)\r\n\(hdr)\(cl)Connection: close\r\n\r\n\(body)".utf8)
  return try await withCheckedThrowingContinuation { cont in
    DispatchQueue.global(qos: .userInitiated).async {
      let fd = socket(AF_INET, SOCK_STREAM, 0)
      defer { if fd >= 0 { close(fd) } }
      tmo(fd, 15)
      var a = sa(UInt16(p)), out: [UInt8] = [], buf = [UInt8](repeating: 0, count: 65_536)
      guard fd >= 0, withUnsafePointer(to: &a, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, saL) } }) == 0, wrAll(fd, raw) else { return cont.resume(throwing: Tmo()) }
      while true { let n = read(fd, &buf, buf.count)
        if n > 0 { out += buf[0..<n] } else if n == 0 { return cont.resume(returning: out) } else if errno != EINTR { return cont.resume(throwing: Tmo()) } } } } }
final class Origin: Sendable {
  typealias Resp = @Sendable (String) -> ([(String, String)], [UInt8])
  let lfd: Int32, port: Int, st = UILock<[(u: String, h: String, b: [UInt8])]>(initialState: []), stopSt = UILock<(stopped: Bool, done: Bool, waiters: [CheckedContinuation<Void, Never>])>(initialState: (false, false, []))
  var reqs: [(u: String, h: String, b: [UInt8])] { st.withLock { $0 } }
  init(_ resp: @escaping Resp = { _ in ([], Array("ok".utf8)) }) throws { (lfd, port) = try bindSock()
    tmo(lfd, 0, 50_000)
    let fd = lfd, st = self.st, stopSt = self.stopSt
    DispatchQueue.global(qos: .userInitiated).async { let sep: [UInt8] = [13, 10, 13, 10]
      defer { let ws = stopSt.withLock { s -> [CheckedContinuation<Void, Never>] in s.done = true
          let w = s.waiters
          s.waiters = []
          return w }
        ws.forEach { $0.resume() } }
      while !stopSt.withLock({ $0.stopped }) { let c = accept(fd, nil, nil)
        if c < 0 { if errno == EWOULDBLOCK || errno == EAGAIN || errno == EINTR { continue } else { break } }
        var one: Int32 = 1, d: [UInt8] = [], b = [UInt8](repeating: 0, count: 65_536), e: Int?
        setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
        tmo(c, 5)
        while e == nil, case let n = read(c, &b, b.count), n > 0 { d += b[0..<n]
          e = d.indices.first { d[$0...].starts(with: sep) } }
        if let e { let rawH = U(Array(d[..<e])), lns = rawH.components(separatedBy: "\r\n"), p0 = lns[0].split(separator: " "), u = p0.count > 1 ? String(p0[1]) : "/"
          let cl = lns.dropFirst().first { $0.lowercased().hasPrefix("content-length:") }.flatMap { Int(String($0.split(separator: ":").last ?? "").trm) } ?? 0
          var body = Array(d[(e + 4)...])
          while body.count < cl, case let n = read(c, &b, b.count), n > 0 { body += b[0..<n] }
          let fin = Array(body.prefix(cl))
          st.withLock { $0.append((u, rawH, fin)) }
          let (ex, rb) = resp(u), hd = "HTTP/1.1 200 OK\r\n" + (ex + [("Content-Length", "\(rb.count)"), ("Connection", "close")]).map { "\($0.0): \($0.1)\r\n" }.join() + "\r\n"
          _ = wrAll(c, Array(hd.utf8) + rb) }
        close(c) } } }
  func stop() async {
    let alreadyDone = stopSt.withLock { s -> Bool in s.stopped = true
      return s.done }
    shutdown(lfd, SHUT_RDWR)
    close(lfd)
    guard !alreadyDone else { return }
    await withCheckedContinuation { cont in
      let resumeNow = stopSt.withLock { s -> Bool in
        if s.done { return true }
        s.waiters.append(cont)
        return false }
      if resumeNow { cont.resume() } } }
}
struct Rig { let root: URL, store: FlowStore, coord: BreakpointCoordinator, srv: ProxyServer, port: Int }
@MainActor func mkEd(_ r: URL) async throws -> (RuleRepository, ManagedAssetStore, RulesEditorModel) {
  try mkD(r.sub("c"))
  let lim = RulesLimits(minimumFreeDiskBytes: 0), ast = ManagedAssetStore(directory: r.sub("a"), limits: lim, budgets: .init(limits: lim))
  let repo = RuleRepository(directory: r.sub("c"), assets: ast, limits: lim), ed = RulesEditorModel(repository: repo, assets: ast, limits: lim)
  await ed.load()
  return (repo, ast, ed) }
@MainActor func withBridge(rules: [Rule] = [], maxB: Int = BodyCapture.defaultMaxCapturedBytes, repo: (RuleRepository, ManagedAssetStore)? = nil,
  resp: @escaping Origin.Resp = { _ in ([], Array("ok".utf8)) }, _ fn: (Rig, Origin) async throws -> Void) async throws {
  let o = try Origin(resp), r = tmpD("b")
  try mkD(r)
  let st = FlowStore(bodyDirectory: r.sub("B"), maxCapturedBodyBytes: maxB), bp = BreakpointCoordinator(limits: RulesLimits())
  var cfg = ProxyConfiguration()
  (cfg.port, cfg.portFallbackCount) = (0, 0)
  let srv = ProxyServer(configuration: cfg, certificateAuthority: try CertificateAuthority.generate(), store: st, passthrough: PassthroughRegistry(), processLookup: .none,
    rules: repo?.0.provider ?? RuleSnapshotProvider(.init(revision: 1, rules: rules)), assets: repo?.1, breakpoints: bp, breakpointSpoolDirectory: r.sub("S"))
  try await srv.start()
  let h = Rig(root: r, store: st, coord: bp, srv: srv, port: try #require(srv.boundPort))
  let done: () async -> Void = { try? await srv.stop()
    try? fm.removeItem(at: r)
    await o.stop() }
  do { try await fn(h, o) } catch { await done()
    throw error }
  await done() }
@MainActor func views<T: NSView>(_ t: T.Type, _ v: NSView) -> [T] { ((v as? T).map { [$0] } ?? []) + v.subviews.flatMap { views(t, $0) } }
@MainActor func mkW(_ w: CG = 400, _ h: CG = 300, d: Bool = true) -> NSWin {
  let win = NSWin(contentRect: .init(x: 0, y: 0, width: w, height: h), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: d)
  win.isReleasedWhenClosed = false
  return win }
@MainActor func host<V: View>(_ v: V, _ w: CG = 640, _ h: CG = 120) -> (NSHostingView<some View>, NSWin) {
  let hv = NSHostingView(rootView: v.frame(width: w, height: h)), win = mkW(w, h)
  win.contentView = hv
  hv.layoutSubtreeIfNeeded()
  return (hv, win) }
final class MCPProbe: Sendable { let fd: Int32
  init(_ p: String) throws { fd = try UnixSocket.connect(path: p)
    tmo(fd, 10) }
  deinit { close(fd) }
  func ask(_ d: Data) async -> String? { _ = UnixSocket.writeAll(fd, d + Data([10]))
    return await rd() }
  func rd() async -> String? { await withCheckedContinuation { cont in
    DispatchQueue.global(qos: .userInitiated).async { [fd] in var out: [UInt8] = [], b: UInt8 = 0
      while true { let n = read(fd, &b, 1)
        if n == 1 { if b == 10 { return cont.resume(returning: U(out)) } else { out.append(b) } }
        else if n < 0 && errno == EINTR { continue } else { return cont.resume(returning: out.isEmpty ? nil : U(out)) } } } } } }
struct FixStat: MCPStatusSource { func status() async -> MCPAppStatus { .init(recording: true, listeningPort: 9090, rulesCount: 0, enabledRulesCount: 0, globalRulesSwitchOn: true) } }
struct NoSw: MCPRecordingControl { func setRecording(_ on: Bool) async -> Bool { on } }
@MainActor func mcpRig(dir: URL? = nil, mk: Bool = true, store: FlowStore? = nil, exec: URL? = nil,
  before: (@MainActor (MCPSettings) -> Void)? = nil) async throws -> (root: URL, dir: URL, ctrl: MCPController) {
  let root = URL(fileURLWithPath: "/tmp", isDirectory: true).sub("m-\(UUID().uuidString.prefix(8).lowercased())")
  let (_, _, ed) = try await mkEd(root.sub("w"))
  chmod(root.path, 0o700)
  let tgt = dir ?? root.sub("M")
  return (root, tgt, MCPController(directory: tgt, createsDirectory: mk, app: .init(name: appName, version: "9.9"), store: store ?? .init(bodyDirectory: root.sub("w/b")),
    rules: .init(editor: ed, globalSwitchOn: { true }), recording: NoSw(), statusSource: FixStat(), executableURL: exec, beforeStart: before)) }
