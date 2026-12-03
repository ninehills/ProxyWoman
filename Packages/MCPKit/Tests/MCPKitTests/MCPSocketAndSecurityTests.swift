import Foundation
import MCPWire
@testable import ProxyWomanCore
import Testing

private typealias US = UnixSocket
private typealias SF = MCPSocketServer.StartFailure

@Suite(.serialized) struct MCPSocketAndSecurityTests {
  @Test func socketHardeningEndToEndAndBoundaries() throws {
    func tmp() throws -> URL {
      let u = URL(fileURLWithPath: "/tmp/pw-\(UUID().uuidString.prefix(6))")
      try fm.createDirectory(at: u, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      return u
    }
    func srv(
      _ u: URL, cr: Bool = true, to: Duration = .seconds(3), peer: (@Sendable (Int32) -> Bool)? = nil,
      tok: (@Sendable () throws -> String)? = nil, _ sess: @escaping @Sendable () -> MCPSession
    ) -> MCPSocketServer {
      .init(configuration: .init(directory: u, createsDirectory: cr, maxConnections: 2, helloTimeout: to), makeSession: sess, peerCheck: peer ?? MCPSocketServer.peerIsCurrentUser, makeToken: tok ?? MCPToken.generate)
    }
    func rl(_ fd: Int32, _ m: Int = 256, _ ms: UInt64 = 1500) -> Result<(line: Data, leftover: Data), US.LineReadError> {
      US.readTimedLine(fd: fd, maxLineBytes: m, deadlineUptimeNs: DispatchTime.now().uptimeNanoseconds + ms * 1_000_000)
    }
    let dir = try tmp(), empty = MCPToolRunner(tools: [], policy: MCPPolicyProvider(mkCfg()), audit: MCPAuditLog()), mk: @Sendable () -> MCPSession = { MCPSession(runner: empty, app: tApp) }
    defer { try? fm.removeItem(at: dir) }
    let hi: (String, String) -> Data = { MCPHello(token: $0, client: "t", protocolVersion: 1).line() + d("\n" + $1) }
    let eof: (Int32) -> Bool = { if case .failure(.eof) = rl($0, 128) { true } else { false } }
    #expect(throws: SF.pathTooLong) { try srv(URL(fileURLWithPath: "/tmp/" + String(repeating: "a", count: 100)), mk).start() }
    chmod(dir.path, 0o770)
    let sym = dir.p("sym")
    try fm.createSymbolicLink(at: sym, withDestinationURL: dir)
    for (u, cr) in [(dir.p("m"), false), (dir, false), (sym, true)] { #expect(throws: SF.directoryUnsafe) { try srv(u, cr: cr, mk).start() } }
    chmod(dir.path, 0o755)
    let stale = dir.p(".\(MCPPaths.handshakeFileName).old.tmp"), um0 = MCPSocketServer.currentUmask(), s1 = srv(dir, cr: false, to: .milliseconds(250), mk)
    try d("s").write(to: stale)
    try s1.start()
    defer { s1.stop() }
    #expect(s1.isRunning && MCPSocketServer.currentUmask() == um0 && !fm.fileExists(atPath: stale.path))
    #expect(throws: SF.alreadyRunning) { try srv(dir, cr: false, mk).start() }
    let sp = MCPPaths.socketURL(in: dir).path, bad = try US.connect(path: sp), slow = try US.connect(path: sp)
    _ = US.writeAll(bad, d("bad\n"))
    #expect(eof(bad) && eof(slow))
    [bad, slow].forEach { close($0) }
    let good = try US.connect(path: sp)
    defer { close(good) }
    #expect(US.writeAll(good, hi(s1.token, "") + jr(#""id":1,"method":"ping""#) + d("\n")))
    if case .success(let a) = rl(good) {
      #expect(a.line == d(#"{"ok":true}"#))
      if a.leftover.isEmpty, case .success(let p) = rl(good) { #expect((try? JV.parse(p.line))?["result"] == [:]) }
    } else { Issue.record("ack") }

    let bpD = try tmp(), tfD = try tmp(), bp = srv(bpD, peer: { _ in false }, mk), tf = srv(tfD, tok: { throw MCPToken.Failure.randomSourceUnavailable(-1) }, mk)
    defer { [bpD, tfD].forEach { try? fm.removeItem(at: $0) } }
    try bp.start()
    let c = try US.connect(path: MCPPaths.socketURL(in: bpD).path)
    _ = US.writeAll(c, hi(bp.token, ""))
    #expect(eof(c) && !MCPSocketServer.peerIsCurrentUser(-1))
    close(c)
    bp.stop()
    #expect(throws: SF.tokenFailed) { try tf.start() }

    let e2e = try tmp(), store = mkStore(), pol = MCPPolicyProvider(mkCfg())
    let fid = store.addF("GET", "/a?token=E_SEC", rh: [hf("Authorization", "Bearer E_AUTH")], sh: jH, sb: d(#"{"api_key":"E_BODY","ok":true}"#))
    let rn = mkRun(store, FakeEnv(), pol), s2 = srv(e2e) { MCPSession(runner: rn, app: tApp) }
    try s2.start()
    var ip: [Int32] = [0, 0], op: [Int32] = [0, 0]
    precondition(pipe(&ip) == 0 && pipe(&op) == 0)
    let done = DispatchSemaphore(value: 0), relay = StdioRelay(handshakeURL: MCPPaths.handshakeURL(in: e2e), input: ip[0], output: op[1], log: { _ in }, drainTimeoutMilliseconds: 1000)
    Thread {
      _ = relay.run()
      done.signal()
    }.start()
    defer {
      close(ip[1])
      _ = done.wait(timeout: .now() + 5)
      [ip[0], op[1], op[0]].forEach { close($0) }
      s2.stop()
      try? fm.removeItem(at: e2e)
    }
    func call(_ id: Int, _ m: String, _ p: JV? = nil) throws -> (JV, String) {
      let msg: JObj = ["jsonrpc": "2.0", "id": .int(id), "method": .string(m), "params": p].compactMapValues { $0 }
      _ = US.writeAll(ip[1], try JV.object(msg).encoded() + d("\n"))
      guard case .success(let r) = rl(op[0], 2_000_000, 5000) else { throw MCPToolError(code: "io", message: "io") }
      return (try JV.parse(r.line), String(decoding: r.line, as: UTF8.self))
    }
    func tc(_ id: Int, _ n: String, _ a: JV) throws -> (JV, String) { try call(id, "tools/call", ["name": .string(n), "arguments": a]) }
    #expect(try call(1, "initialize", ["protocolVersion": "2025-11-25"]).0["result"]?["serverInfo"]?["name"] == "proxywoman" && call(2, "tools/list").0["result"]?["tools"]?.a?.count == 11)
    for (i, (n, a)) in [("list_flows", JV.object([:])), ("get_flow", ["id": .int(fid)]), ("export_flow_curl", ["id": .int(fid)]), ("export_har", ["include_bodies": true])].enumerated() {
      let (_, line) = try tc(10 + i, n, a)
      #expect(["E_SEC", "E_AUTH", "E_BODY"].allSatisfy { !line.contains($0) })
    }
    let sr: JV = ["enabled": false]
    #expect(try tc(20, "set_recording", sr).0["result"]?["isError"] == true)
    pol.update(mkCfg([.setRecording]))
    #expect(try tc(21, "set_recording", sr).0["result"]?["isError"] == false)

    let root = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { u, _ in u.deletingLastPathComponent() }
    let forbid = ["ProxyCore", "CertKit", "SystemProxy", "NIO"], wireOK: Set<String> = ["Foundation", "Darwin", "MCPWire", "os", "Security"]
    let badW = ["AF_INET", "INADDR", "Process(", "posix_spawn", "NSTask", "networksetup", "SecTrust"]
    let impRe = /(?m)^[ \t]*(?:(?:@testable|public|internal|package|private)[ \t]+)?import[ \t]+(?:[a-z]+[ \t]+)?([A-Za-z_]\w*)/
    for tgt in ["Packages/MCPWire/Sources", "Packages/MCPHelper/Sources", "Sources/ProxyWomanCore/MCPKit", "Sources/ProxyWomanCore/AppCore"] {
      let u = root.p(tgt), list = (fm.enumerator(atPath: u.path)?.compactMap { $0 as? String } ?? []).filter { $0.hasSuffix(".swift") }
      #expect(!list.isEmpty)
      for rel in list {
        let t = try String(contentsOf: u.p(rel), encoding: .utf8)
        for m in t.matches(of: impRe).map({ String($0.output.1) }) { #expect(!forbid.contains(where: m.hasPrefix) && (tgt.hasPrefix("Sources/") || wireOK.contains(m))) }
        if !tgt.hasSuffix("AppCore") { #expect(badW.allSatisfy { !t.contains($0) }) }
        if tgt.hasSuffix("MCPKit") { #expect(!t.contains(/\b(store|flows)\.flow(s)?\b/)) }
      }
    }
  }
}
