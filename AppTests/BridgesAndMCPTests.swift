import Foundation
import Localization
import MCPWire
@testable import ProxyWomanCore
import Testing

@MainActor @Suite(.serialized, .timeLimit(.minutes(2))) struct BridgesAndMCPTests {
  init() { L10n.pinLanguageForTesting("zh-Hans") }

  @Test func breakpointComposeMockAndMCP() async throws {
    #expect(AM.breakpointsAreLive)
    func bpr(_ p: String, _ m: BreakpointPauseMode) -> Rule { .init(id: UUID(), name: p, enabled: true, order: 0, matcher: .init(path: .prefix(p)), action: .breakpoint(direction: .request, mode: m)) }
    func en(_ w: Set<MCPWriteTool> = []) -> MCPSettings { var s = MCPSettings()
      (s.enabled, s.writeTools) = (true, w)
      return s }
    func rdHS(_ d: URL) throws -> MCPHandshake { try HandshakeFile.read(at: MCPPaths.handshakeURL(in: d)) }
    try await withBridge(rules: [bpr("/h", .headers), bpr("/u", .fullBody)]) { h, o in
      let cl = ProxyBreakpointClient(coordinator: h.coord), m = BreakpointQueueModel(client: cl), rep = Array("replaced".utf8), file = h.root.sub("r.bin")
      try Data(rep).write(to: file)
      m.start()
      let t1 = Task { try await http(h.port, o.port, "/h?a=1", hdr: "X-P: orig\r\n") }
      try await poll { m.pendingCount == 1 }
      let tk = try #require(m.tickets.first)
      #expect(tk.phase == .pausedHeaders && (110...120).contains(BreakpointCountdown.remainingSeconds(until: tk.deadline, now: Date())))
      m.select(tk.id)
      let ed = try #require(m.selectedEditor)
      ed.url = "http://127.0.0.1:\(o.port)/y?a=1&a=1"
      ed.headers[try #require(ed.headers.firstIndex { $0.name == "X-P" })].value = "edited"
      await m.continueSelected()
      let r1 = U(try await t1.value)
      #expect(r1.hasSuffix("ok") && o.reqs.first?.u == "/y?a=1&a=1" && o.reqs.first?.h.contains("edited") == true)
      try await poll { m.pendingCount == 0 }
      let t2 = Task { try await http(h.port, o.port, "/h2") }
      try await poll { m.pendingCount == 1 }
      var clr = 0
      let cf = FlowClearConfirmation(client: cl) { clr += 1
        h.store.clear() }
      await cf.request()
      await cf.confirm()
      let r2 = U(try await t2.value)
      #expect(clr == 1 && r2.hasPrefix("HTTP/1.1 502") && o.reqs.count == 1)
      let t3 = Task { try await http(h.port, o.port, "/u", "POST", body: "orig") }
      try await poll { m.tickets.first?.phase == .pausedBody }
      m.select(try #require(m.tickets.first?.id))
      await m.selectedEditor?.replaceBody(from: file)
      #expect(m.selectedEditor?.replacementFile?.size == Int64(rep.count))
      await m.continueSelected()
      let r3 = U(try await t3.value)
      #expect(r3.hasPrefix("HTTP/1.1 200") && o.reqs.last?.b == rep) }

    try await withBridge { h, o in
      let r = try await mcpRig(store: h.store), go = { try await http(h.port, o.port, "/id?x=1", "POST", hdr: "Content-Type: text/plain\r\n", body: "mcp-id") }
      defer { try? fm.removeItem(at: r.root) }
      let off = try await go()
      r.ctrl.apply(en())
      let hs = try rdHS(r.dir), p = try MCPProbe(hs.socketPath), hOk = await p.ask(MCPHello(token: hs.token, client: "t", protocolVersion: 1).line())
      let lf = await p.ask(D(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_flows","arguments":{}}}"#)), on = try await go()
      #expect(hOk == #"{"ok":true}"# && lf?.contains("flows") == true && on == off && o.reqs.count == 2 && o.reqs[0].b == o.reqs[1].b)
      r.ctrl.shutdown()
      await r.ctrl.waitUntilStopped()
      let cl = ProxyComposeClient(service: h.srv.compose), m = ComposeViewModel(draft: .init(method: "GET", url: "http://127.0.0.1:\(o.port)/p/%2F?a=1&b=+&flag#f"), client: cl)
      await m.send()
      #expect(o.reqs.last?.u == "/p/%2F?a=1&b=+&flag" && m.result?.response?.status == 200 && h.store.allFlows().first { $0.id == m.result?.flowID }?.provenance.isCompose == true)
      let tag = RepeatRunTag(runID: UUID(), index: 4, total: 6)
      func req(_ u: String, r: Bool = false, t: RepeatRunTag? = nil) -> ComposeOutgoingRequest {
        .init(id: UUID(), method: "GET", url: u, headers: [], body: Data(), sourceFlowID: nil, applyRules: r, timeoutSeconds: 30, http1Only: false, repeatTag: t) }
      let r1 = await cl.send(req("http://127.0.0.1:\(o.port)/r", t: tag)), r2 = await cl.send(req("http://127.0.0.1:\(o.port)/r", r: true))
      let f1 = try #require(h.store.allFlows().first { $0.id == r1.flowID }), f2 = try #require(h.store.allFlows().first { $0.id == r2.flowID })
      let canc = await Task { withUnsafeCurrentTask { $0?.cancel() }
        return await cl.send(req("http://127.0.0.1:\(o.port)/c")) }.value, bad = await cl.send(req("http://[bad"))
      #expect(f1.provenance.tools.repeatRun == tag && f1.provenance.rulesDisabled && !f2.provenance.rulesDisabled && canc.failure?.isCancellation == true && bad.failure?.isCancellation == false)
      try? await h.srv.stop()
      let st = ComposeViewModel(draft: .init(method: "GET", url: "http://127.0.0.1:\(o.port)/x"), client: cl)
      await st.send()
      #expect(st.phase == .failed && st.result?.flowID == nil && st.result?.failureMessage?.isEmpty == false) }

    let gz: [UInt8] = [31, 139, 8, 0, 0, 0, 0, 0, 0, 3, 203, 72, 205, 201, 201, 7, 0, 134, 166, 16, 54, 5, 0, 0, 0], trc = [UInt8](repeating: 7, count: 100_000)
    let mRoot = tmpD("m")
    defer { try? fm.removeItem(at: mRoot) }
    let (repo, ast, em) = try await mkEd(mRoot)
    try await withBridge(maxB: 65_536, repo: (repo, ast), resp: { $0.hasPrefix("/gz") ? ([("Content-Encoding", "gzip"), ("Set-Cookie", "a=1"), ("Set-Cookie", "b=2")], gz) : ([], trc) }) { h, o in
      let s = RES(model: em), b1 = try await http(h.port, o.port, "/gz?v=1")
      try await poll { h.store.allFlows().contains { $0.path == "/gz?v=1" && $0.state == .completed } }
      let f1 = try #require(h.store.allFlows().first { $0.path == "/gz?v=1" }), blk = await em.beginMockDraft(from: f1, acquireBody: { try h.store.acquireBody($0) }, deliver: { s.openSeed($0) })
      let sv = await s.save(), b2 = try await http(h.port, o.port, "/gz?v=1"), h2 = U(b2).lowercased()
      #expect(blk == nil && sv == .saved && o.reqs.count == 1 && b1.suffix(gz.count) == gz[...] && b2.suffix(gz.count) == gz[...] && h2.contains("content-encoding: gzip") && h2.contains("set-cookie: b=2"))
      let s2 = RES(model: em)
      _ = try await http(h.port, o.port, "/trc")
      try await poll { h.store.allFlows().contains { $0.path == "/trc" && $0.state == .completed } }
      let f2 = try #require(h.store.allFlows().first { $0.path == "/trc" }), rsn = await em.beginMockDraft(from: f2, acquireBody: { try h.store.acquireBody($0) }, deliver: { s2.openSeed($0) })
      #expect(rsn == .bodyTruncated && rsn?.localizedDescription == L("rules.mock.blocked.bodyTruncated") && s2.document == nil) }

    let seen = UILock<[MCPSettings]>(initialState: []), rig = try await mcpRig(before: { s in seen.withLock { $0.append(s) } })
    defer { try? fm.removeItem(at: rig.root) }
    #expect(rig.ctrl.status == .off && !fm.fileExists(atPath: rig.dir.path))
    rig.ctrl.apply(en())
    let hs1 = try rdHS(rig.dir), prb = try MCPProbe(hs1.socketPath), hi = await prb.ask(MCPHello(token: hs1.token, client: "t", protocolVersion: 1).line())
    #expect(rig.ctrl.status == .listening && rig.ctrl.handshakePath == nil && seen.withLock { $0 } == [en()] && hi == #"{"ok":true}"#)
    let ctrl = rig.ctrl
    await Task.detached { ctrl.beginStopForTermination() }.value
    let eof = await prb.rd()
    #expect(eof == nil)
    await rig.ctrl.waitUntilStopped()
    rig.ctrl.apply(en())
    #expect((try rdHS(rig.dir)).token != hs1.token)
    rig.ctrl.shutdown()
    await rig.ctrl.waitUntilStopped()
    let rL = try await mcpRig(dir: rig.root.sub(String(repeating: "x", count: 100)))
    defer { try? fm.removeItem(at: rL.root) }
    rL.ctrl.apply(en([.createRule]))
    #expect(rL.ctrl.status == .failed(.pathTooLong))
    let miss = rig.root.sub("miss"), rI = try await mcpRig(dir: miss, mk: false, exec: URL(fileURLWithPath: "/Applications/ProxyWoman.app/Contents/MacOS/ProxyWoman"))
    defer { try? fm.removeItem(at: rI.root) }
    rI.ctrl.apply(en())
    #expect(rI.ctrl.status == .failed(.directoryUnsafe) && rI.ctrl.helperPath == "/Applications/ProxyWoman.app/Contents/MacOS/proxywoman-mcp")
    try mkD(miss)
    chmod(miss.path, 0o700)
    rI.ctrl.apply(en())
    #expect(rI.ctrl.status == .listening)
    rI.ctrl.shutdown()
    await rI.ctrl.waitUntilStopped()
    let ord = UILock<[String]>(initialState: [])
    func push(_ s: String) -> @Sendable () -> Void { { ord.withLock { $0.append(s) } } }
    AM.runTerminationSequence(stopMCP: push("m"), restoreSystemProxy: push("p"), exit: push("e"))
    #expect(ord.withLock { $0 } == ["p", "m", "e"])
    ord.withLock { $0.removeAll() }
    AM.runShutdownSequence(restoreSystemProxy: push("p"), stopMCP: push("m"), stopWebSockets: push("w"), stopServer: push("s"))
    #expect(ord.withLock { $0 } == ["p", "m", "w", "s"] && MCPPane.extraNames(from: "X-Session-Id, Foo，  bar ,,FOO") == ["x-session-id", "foo", "bar"])
  }
}
