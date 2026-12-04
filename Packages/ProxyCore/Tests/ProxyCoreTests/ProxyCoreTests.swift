@testable import ProxyWomanCore
import Foundation
import NIOCore
import NIOEmbedded
import NIOHTTP1
import NIOHTTP2
import NIOPosix
import NIOSSL
import os
import Testing

private typealias CFC = ComposeFailureCode
private final class MutableClock: BreakpointClock {
  private let cur: PLock<NIODeadline>
  init(_ s: NIODeadline = .now()) { cur = .init(initialState: s) }
  var now: NIODeadline { cur.withLock { $0 } }
  func advance(_ d: TimeAmount) { cur.withLock { $0 = $0 + d } }
}

@Suite struct ProxyCoreTests {
  @Test func http1ForwardLocalEndpointsExpect413AndPortFallback() async throws {
    let o = try await TestOrigin.start(), p = try await TestProxy.start(), c = try await RawClient.connect(p.port)
    defer { stopAll(c, p, o) }

    let r1 = try await c.req(o.port, "/hello")
    try await c.sendReq(o.port, "/echo", m: "POST", extra: "Transfer-Encoding: chunked\r\nTrailer: X-Req\r\n")
    try await c.send("5\r\nhello\r\n0\r\nX-Req: ok\r\n\r\n")
    let r2 = try await c.readHTTP(), r3 = try await c.req(o.port, "/trailers")
    #expect(r1.st == 200 && r1.body == "hello" && r2.st == 200 && r2.body == "hello" && o.conns == 1)
    #expect(o.reqs.first { $0.h.uri == "/echo" }?.t?.first(name: "x-req") == "ok" && r3.st == 200 && r3.body == "with-trailers")
    try await c.send("GET http://\(lo):\(o.port)/a HTTP/1.1\r\nHost: \(lo):\(o.port)\r\n\r\nGET http://\(lo):\(o.port)/b HTTP/1.1\r\nHost: \(lo):\(o.port)\r\n\r\n")
    let p1 = try await c.readHTTP(), p2 = try await c.readHTTP()
    #expect(p1.body == "ok:/a" && p2.body == "ok:/b")

    for (raw, ok): (String, (HTTPResp) -> Bool) in [
      ("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n", { $0.st == 200 && !$0.body.isEmpty }),
      ("GET http://proxywoman.cert/ HTTP/1.1\r\nHost: proxywoman.cert\r\n\r\n", { $0.st == 200 && $0.body.contains("BEGIN CERTIFICATE") }),
      ("GET /cert HTTP/1.1\r\nHost: localhost\r\n\r\n", { $0.st == 200 && $0.body == p.ca.rootCertificatePEM }),
    ] {
      try await c.send(raw)
      #expect(ok(try await c.readHTTP()))
    }
    try await c.send("GET ftp://example.com/a HTTP/1.1\r\nHost: example.com\r\nConnection: close\r\n\r\n")
    #expect((try await c.readHTTP()).st == 400)
    try await c.waitClosed()

    let tot = p.srv.trafficTotals()
    #expect(tot.bytesUp > 0 && tot.bytesDown > 0)
    try await waitUntil { p.store.allFlows().count >= 5 }
    p.srv.updateConfiguration { $0.recordingEnabled = false }
    let before = p.store.allFlows().count, r10 = try await p.once(o.port, "/hello", ver: "1.0")
    #expect(r10.st == 200 && r10.body == "hello" && p.store.allFlows().count == before)
    p.srv.updateConfiguration { $0.recordingEnabled = true }

    let c1 = try await RawClient.connect(p.port)
    try await c1.sendReq(o.port, "/echo", m: "POST", extra: "Expect: 100-continue\r\nContent-Length: 4\r\n")
    #expect((try await c1.recv(until: "\r\n\r\n")).contains("100 Continue"))
    try await c1.send("ping")
    let cr = try await c1.readHTTP()
    await c1.stop()
    #expect(cr.st == 200 && cr.body == "ping")

    let c2 = try await RawClient.connect(p.port)
    try await c2.sendReq(o.port, "/early413", m: "POST", extra: "Content-Length: 10000\r\n")
    try await c2.send("partial")
    let er = try await c2.readHTTP()
    await c2.stop()
    #expect(er.st == 413 && er.body == "too large")

    var occ = ProxyConfiguration()
    (occ.port, occ.portFallbackCount) = (p.port, 32)
    let fb = try await TestProxy.start(cfg: occ)
    #expect(fb.port > p.port && fb.port <= p.port + 32)
    await fb.stop()
    occ.portFallbackCount = 0
    await #expect(throws: ProxyServerError.portUnavailable) { _ = try await TestProxy.start(cfg: occ) }
  }

  @Test func translationFramerReplayTargetAndProcessLookup() async throws {
    let t80 = ReqTarget(host: "example.com", port: 80, originForm: "/up", defaultPort: 80)
    #expect(ReqTarget(absoluteForm: "http://user:pass@example.com:8080/a?b=1#frag") == ReqTarget(host: "example.com", port: 8080, originForm: "/a?b=1", defaultPort: 80))
    #expect(ReqTarget(authorityForm: "[::1]:443")?.authority == "[::1]:443" && ReqTarget(authorityForm: "example.com") == nil && ReqTarget(absoluteForm: "https://example.com/") == nil)

    var req = ReqHead(version: .http1_1, method: .POST, uri: "/up",
      headers: Hdrs([("Host", "example.com"), ("Connection", "keep-alive, x-hop"), ("X-Hop", "drop"), ("Cookie", "a=1"), ("Cookie", "b=2"), ("Transfer-Encoding", "gzip, chunked")]))
    let h1 = try HTTPWire.request(req, target: t80, src: .http1_1, dst: .http1_1, end: false)
    #expect(h1.headers["x-hop"].isEmpty && h1.headers["cookie"] == ["a=1; b=2"] && h1.headers["transfer-encoding"] == ["gzip, chunked"])
    #expect(throws: WireError.unsupportedTransferCoding) { _ = try HTTPWire.request(req, target: t80, src: .http1_1, dst: .http2, end: false) }
    req.headers = Hdrs([("Host", "example.com"), ("TE", "trailers")])
    let h2 = try HTTPWire.request(req, target: .init(host: "example.com", port: 443, originForm: "/up", defaultPort: 443), src: .http1_1, dst: .http2, end: false)
    #expect(h2.version == .http2 && h2.headers["te"] == ["trailers"])

    do {
      let emb = EmbeddedChannel(handler: HTTP1Framer<ResHead>())
      try emb.writeOutbound(SrvRes.head(.init(version: .http1_1, status: .ok, headers: Hdrs([("Transfer-Encoding", "gzip, chunked")]))))
      try emb.writeOutbound(SrvRes.body(.byteBuffer(Buf(string: "abc"))))
      try emb.writeOutbound(SrvRes.end(Hdrs([("X-T", "1")])))
      var n = 0
      while (try emb.readOutbound() as SrvRes?) != nil { n += 1 }
      _ = try emb.finish()
      let r10 = try HTTPWire.response(.init(version: .http1_0, status: .ok, headers: Hdrs([("Content-Length", "3")])), method: .GET, src: .http1_0, dst: .http1_0, end: false)
      #expect(n >= 5 && r10.headers.first(name: "connection") == "close")
    }

    var rep = RequestReplayBuffer(head: .init(version: .http1_1, method: .GET, uri: "/r"))
    rep.append(.body(.byteBuffer(Buf(string: "hi"))))
    rep.append(.end(nil))
    #expect(rep.replayParts?.count == 3 && RequestReplayBuffer(head: .init(version: .http1_1, method: .POST, uri: "/p")).replayParts == nil)
    #expect(ProcessLookup.appName(fromExecutablePath: "/Applications/Safari.app/Contents/MacOS/Safari") == "Safari" && ProcessLookup.appName(fromExecutablePath: "/usr/bin/curl") == "curl")

    let pool = NIOThreadPool(numberOfThreads: 1)
    pool.start()
    defer { Task { try? await pool.shutdownGracefully() } }
    let batcher = ClientLookupBatcher(processLookup: .init { p, _ in ClientApp(pid: pid_t(p), name: "App\(p)", executablePath: nil) }, threadPool: pool)
    #expect((try await batcher.lookup(clientPort: 1234, proxyPort: 9090, on: testGroup.next()).get())?.name == "App1234")
  }

  @Test func tlsMITMHttp2ConnectRulesUpstreamProxyRetryAndHelpers() async throws {
    let o = try await TestOrigin.start(tls: lo, alpn: ["h2", "http/1.1"]), rawO = try await TestOrigin.start()
    let p = try await TestProxy.start(trust: o.trust), upP = try await TestProxy.start(), retryP = try await TestProxy.start()
    let nodP = try await TestProxy.start(trust: o.trust, rules: [mkRule("nod", rows: [cond(.host, lo)], [.noDecrypt])])
    let closeP = try await TestProxy.start(rules: [mkRule("drop", [.closeConnection(.reset)])])
    var cfg = ProxyConfiguration()
    (cfg.port, cfg.upstreamProxy) = (0, UpstreamProxy(host: lo, port: upP.port, bypass: [], alwaysBypassLoopback: false))
    let chained = try await TestProxy.start(cfg: cfg), att = PLock(initialState: 0)
    let flaky = try await TestOrigin.start { _, _, _ in
      let n = att.withLock { v -> Int in
        v += 1
        return v
      }
      return n == 2 ? .init(drop: true) : .init(body: pData("ok-\(n)"))
    }
    defer { stopAll(p, nodP, closeP, chained, upP, retryP, o, rawO, flaky) }

    func tunGet(_ pp: Int, _ op: Int, tls trust: NIOSSLTrustRoots? = nil) async throws -> HTTPResp {
      let c = try await RawClient.connect(pp)
      #expect(try await c.tunnelOK(op))
      if let trust { try await c.tls(trust) }
      try await c.send("GET /hello HTTP/1.1\r\nHost: \(lo):\(op)\r\n\r\n")
      let r = try await c.readHTTP()
      await c.stop()
      return r
    }
    let r1 = try await tunGet(p.port, o.port, tls: p.trust), pl = try await tunGet(p.port, rawO.port), nr = try await tunGet(nodP.port, o.port, tls: o.trust!)
    #expect(r1.st == 200 && r1.body == "hello" && pl.st == 200 && pl.body == "hello" && nr.body == "hello")

    let h2 = try await RawClient.connect(p.port), auth = "\(lo):\(o.port)"
    #expect(try await h2.tunnelOK(o.port))
    let sel = try await h2.tls(p.trust, h2: true)
    async let a = h2.h2("/hello", auth: auth)
    async let b = h2.h2("/trailers", auth: auth)
    async let c = h2.h2("/echo", m: "POST", auth: auth, body: "h2-body")
    let (ra, rb, rc) = try await (a, b, c)
    let mis = try await h2.h2("/hello", auth: "other.example:443"), bad = try await h2.h2("bad-path", auth: auth), rej = try await h2.h2("/reject-h2", m: "POST", auth: auth, body: "big")
    await h2.stop()
    #expect(sel == .http2 && ra.st == 200 && ra.body == "hello" && rb.st == 200 && rb.body == "with-trailers" && rb.ts?.first(name: "x-done") == "yes")
    #expect(rc.st == 200 && rc.body == "h2-body" && o.neg.contains(.http2) && mis.st == 421 && bad.st == 400 && rej.st == 413 && rej.body == "rejected")
    try await waitUntil { p.store.allFlows().contains { $0.transport.downstreamTLSVersion != nil && $0.upstreamCertificate != nil } }

    let cl = try await RawClient.connect(closeP.port)
    try await cl.send("CONNECT \(lo):\(o.port) HTTP/1.1\r\nHost: \(lo):\(o.port)\r\n\r\n")
    try await cl.waitClosed()
    await cl.stop()

    #expect((try await chained.once(rawO.port, "/hello")).body == "hello")
    try await waitUntil { upP.store.allFlows().contains { $0.method == "CONNECT" } }

    let c4 = try await RawClient.connect(retryP.port), k1 = try await c4.req(flaky.port, "/1"), k2 = try await c4.req(flaky.port, "/2")
    await c4.stop()
    #expect(k1.body == "ok-1" && k2.body == "ok-3" && flaky.conns == 2)

    var dec = DecryptionPolicy(enabled: true, excludedHosts: ["pin.example.com", "*.bank.test"], disabledExcludedHosts: ["pin.example.com"])
    let reg = PassthroughRegistry(hosts: ["api.bank.test"]), tr = PinTracker(window: 30, capacity: 2), bp = UpstreamProxy(host: "10.0.0.1", port: 8080, bypass: ["10.0.0.0/8", "<local>", "*.corp.test", "::1"])
    #expect(dec.shouldDecrypt("pin.example.com") && !dec.shouldDecrypt("api.bank.test") && !dec.hasActiveExactExclusion(for: "pin.example.com") && reg.contains("API.BANK.TEST"))
    dec.enableDecryption(for: "api.bank.test", passthrough: reg)
    #expect(dec.shouldDecrypt("api.bank.test") && !reg.contains("api.bank.test"))
    let pinCases: [(String, PinEvidence, TimeInterval, Bool)] = [("a.test", .certificateRejected, 1, true), ("b.test", .interrupted, 10, false), ("b.test", .interrupted, 20, true), ("c.test", .unrelated, 25, false)]
    for (h, ev, t, exp) in pinCases { #expect(tr.recordFailure(host: h, evidence: ev, now: t) == exp) }
    #expect(TLSInterception.pinningEvidence(for: NIOSSLError.uncleanShutdown, hasClientHello: true) == .interrupted && TLSInterception.pinningEvidence(for: NIOSSLError.uncleanShutdown, hasClientHello: false) == .unrelated)
    #expect(TLSInterception.certificateFailureReason(NIOSSLExtraError.failedToValidateHostname) != nil)
    for (h, exp) in [(lo, true), ("localhost", true), ("10.2.3.4", true), ("intranet", true), ("app.corp.test", true), ("example.com", false)] { #expect(bp.shouldBypass(h) == exp) }
    for (a, b, exp) in [("[::1]:443", "[0:0::1]", true), ("a.com:443", "a.com:8443", false), ("bad/host", "bad/host", false)] { #expect(H2StreamMeta.sameEndpoint(a, b, defaultPort: 443) == exp) }
    #expect(isCleanUpstreamStreamClose(NIOHTTP2Errors.streamClosed(streamID: 1, errorCode: .noError)) && !isCleanUpstreamStreamClose(NIOHTTP2Errors.streamClosed(streamID: 1, errorCode: .cancel)))
  }

  @Test func webSocketUnitAndEndToEnd() async throws {
    let wsKey = "dGhlIHNhbXBsZSBub25jZQ=="
    func pair(m: HTTPMethod = .GET, acc: String? = nil, rp: String? = nil, sp: String? = nil, re: String? = nil, se: String? = nil) -> WSHandshakeCheck {
      let rq = Hdrs([("Host", "ws.test"), ("Upgrade", "websocket"), ("Connection", "Upgrade"), ("Sec-WebSocket-Key", wsKey), ("Sec-WebSocket-Version", "13")]
        + (rp.map { [("Sec-WebSocket-Protocol", $0)] } ?? []) + (re.map { [("Sec-WebSocket-Extensions", $0)] } ?? []))
      let rs = Hdrs([("Upgrade", "websocket"), ("Connection", "Upgrade"), ("Sec-WebSocket-Accept", acc ?? wsAccept(wsKey))]
        + (sp.map { [("Sec-WebSocket-Protocol", $0)] } ?? []) + (se.map { [("Sec-WebSocket-Extensions", $0)] } ?? []))
      return WSHandshakeCheck.evaluate(request: .init(version: .http1_1, method: m, uri: "/ws", headers: rq), response: .init(version: .http1_1, status: .switchingProtocols, headers: rs))
    }
    let ok = pair(rp: "chat, superchat", sp: "chat")
    let def = pair(re: "permessage-deflate; client_max_window_bits; server_max_window_bits=12", se: "permessage-deflate; client_no_context_takeover; server_max_window_bits=10")
    #expect(ok.handshake.assessment == .verified && ok.mode == .messages(nil) && ok.handshake.selectedProtocol == "chat")
    #expect(pair(acc: "bad").mode == .disabled && pair(m: .POST).mode == .disabled && pair(rp: "a", sp: "b").mode == .disabled)
    #expect(pair(se: "permessage-deflate").mode == .disabled && pair(re: "x-custom; mode=\"fast\"", se: "x-custom").mode == .opaqueFrames)
    if case .messages(let c?) = def.mode { #expect(def.handshake.assessment == .verified && c.client.noContextTakeover && c.server.windowBits == 10) } else { Issue.record("deflate") }
    #expect(throws: WSExtParser.ParseError.invalidSyntax) { _ = try WSExtParser.parse(["bad; x=\"unterminated"]) }

    var u = WSUTF8(), bu = WSUTF8(), out = Data()
    let u1 = u.feed(Data([0xE4, 0xB8])), u2 = u.feed(Data([0xAD])), bad = bu.feed(Data([0xC0, 0x80]))
    let b = WSB(), lim = WSWorkLimiter(limits: WSL(), budget: b, now: { 1_000_000_000 }), sid = UUID(), inf = try WSInflater(.init(), b, lim, UUID())
    #expect(u1 && u2 && u.finish() && !bad && lim.admit(sid, f: 1, exp: 64, ops: 1) == .allowed && lim.admit(sid, f: .max) == .stopSession)
    lim.remove(sid)
    let step = inf.feed(try wsDeflate("hello compressed websocket"), final: true, scratch: nil) { out.append($0) }
    inf.close()
    #expect(step.status == .messageComplete && String(decoding: out, as: UTF8.self) == "hello compressed websocket")

    let o = try await TestOrigin.start(), p = try await TestProxy.start()
    defer { stopAll(p, o) }
    func openWS(_ path: String, _ extra: String) async throws -> RawClient {
      let c = try await RawClient.connect(p.port)
      try await c.sendReq(o.port, path, extra: "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: \(wsKey)\r\nSec-WebSocket-Version: 13\r\n\(extra)")
      #expect((try await c.recv(until: "\r\n\r\n")).contains("101 Switching Protocols"))
      return c
    }
    let c1 = try await openWS("/ws", "Sec-WebSocket-Protocol: chat\r\n")
    let w1 = wsFrame(1, fin: false, pData("hel")) + wsFrame(0, pData("lo")) + wsFrame(9, pData("p")) + wsFrame(8, Data([0x03, 0xE8]) + pData("bye"))
    try await c1.send(w1)
    _ = try await c1.recv(w1.count)
    await c1.stop()

    func wsTok(_ path: String) -> WSTok? { p.store.allFlows().first(where: { $0.path == path }).flatMap { p.store.webSocketToken(flowID: $0.id) } }
    func wsTxt(_ t: WSTok, _ id: UInt64) -> String? { p.store.webSocketPayload(token: t, eventID: id, kind: .application, maxBytes: 64).map { String(decoding: $0.bytes, as: UTF8.self) } }
    try await waitUntil {
      guard let t = wsTok("/ws"), let rs = p.store.webSocketPage(token: t, after: nil, limit: 20)?.rows else { return false }
      return rs.contains { $0.kind == .text && $0.direction == .clientToServer && $0.fragmentCount == 2 } && rs.contains { $0.kind == .ping } && rs.contains { $0.kind == .close && $0.closeCode == 1000 }
    }
    let t1 = try #require(wsTok("/ws")), ev1 = try #require(p.store.webSocketPage(token: t1, after: nil, limit: 20)?.rows.first { $0.kind == .text })
    #expect(wsTxt(t1, ev1.id) == "hello")

    let c2 = try await openWS("/ws-deflate", "Sec-WebSocket-Extensions: permessage-deflate\r\n"), cf = wsFrame(1, rsv1: true, try wsDeflate("zlib-msg"))
    try await c2.send(cf)
    _ = try await c2.recv(cf.count)
    try await waitUntil { wsTok("/ws-deflate").flatMap { t in p.store.webSocketPage(token: t, after: nil, limit: 10)?.rows.first(where: \.compressed).flatMap { wsTxt(t, $0.id) } } == "zlib-msg" }
    p.srv.updateConfiguration { $0.recordingEnabled = false }
    let paused = wsFrame(1, pData("skip"))
    try await c2.send(paused)
    _ = try await c2.recv(paused.count)
    await c2.stop()
  }

  @Test func rulesBodyConditionsRewritesGzipAndSpool() async throws {
    let oA = try await TestOrigin.start(), oB = try await TestOrigin.start(), tmp = try tmpDir()
    let (assets, asset) = try await makeAsset(tmp, "l.txt", "mapped-local"), site = tmp.appendingPathComponent("site", isDirectory: true)
    try FileManager.default.createDirectory(at: site, withIntermediateDirectories: true)
    try pData("dir-index").write(to: site.appendingPathComponent("index.html"))
    let bm = try site.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    func setH(_ d: PDir, _ k: String, _ v: String) -> ActionKind { .editHeaders(direction: d, operations: [.set(name: k, value: v)]) }
    func cmt(_ s: String) -> ActionKind { .comment(.init(mode: .set, text: s)) }

    let rules = [
      eqPath("/local", [.returnFile(.init(assetID: asset.id, status: 200, headers: [hf("Content-Type", "text/plain")]))], ord: 0),
      mkRule("md", ord: 1, rows: [cond(.path, "/dir/", op: .startsWith)], [.returnDirectory(.init(bookmark: bm, displayName: "site", servesIndex: true, missing: .network), pathPrefix: "/dir/")]),
      eqPath("/remote", [.mapRemote(.init(targetScheme: "http", targetHost: lo, targetPort: oB.port, path: .replace("/echo"), preserveCredentials: false))], ord: 2),
      eqPath("/hand", [.returnHandwritten(.init(text: "HTTP/1.1 202 Accepted\r\nContent-Type: text/plain\r\n\r\nhand-body"))], ord: 3),
      eqPath("/preset", [.returnPreset(.init(preset: .notFound404, body: "nope"))], ord: 4),
      eqPath("/edits", [setH(.request, "X-Req", "1"), .modifyQuery(.init(operations: [.set(name: "q", value: "2")])), .editCookies(direction: .request, operations: [.set(name: "sid", value: "abc")]),
        setH(.response, "X-Res", "ok"), .rewriteStatus(.init(status: 201, reason: "Custom")), .mark(.init(background: "#112233")), cmt("tagged"), .delay(milliseconds: 20)], ord: 5),
      eqPath("/close-rule", [.closeConnection(.graceful)], ord: 6),
      mkRule("cp", ord: 7, rows: [cond(.sessionState, "completed"), cond(.path, "/hello")], [cmt("done-hook")]),
      mkRule("tap", ord: 8, rows: [cond(.requestBody, "needle", op: .contains)], [cmt("tap-hit")]),
      mkRule("pk", ord: 9, rows: [cond(.path, "/echo"), cond(.requestBody, "trigger", op: .contains)], [setH(.response, "X-Peeked", "1")]),
      eqPath("/echo", [.rewriteBody(direction: .request, .init(find: "foo", replacement: "bar"))], ord: 10),
      eqPath("/gzip", [.rewriteBody(direction: .response, .init(find: "old-secret", replacement: "redacted"))], ord: 11),
    ]
    let p = try await TestProxy.start(rules: rules, assets: assets), c = try await RawClient.connect(p.port)
    defer { stopAll(c, p, oA, oB, rm: [tmp]) }

    let rl = try await c.req(oA.port, "/local"), rd = try await c.req(oA.port, "/dir/"), rm = try await c.req(oA.port, "/dir/missing.txt")
    let rr = try await c.req(oA.port, "/remote", m: "POST", extra: "Authorization: Bearer secret\r\n", body: "hi")
    let rh = try await c.req(oA.port, "/hand"), rp = try await c.req(oA.port, "/preset"), re = try await c.req(oA.port, "/edits"), r0 = try await c.req(oA.port, "/hello")
    let rw1 = try await c.req(oA.port, "/echo", m: "POST", extra: "Content-Type: text/plain\r\n", body: "needle trigger foo"), rw2 = try await c.req(oA.port, "/gzip")
    let edReq = oA.reqs.first { $0.h.uri.hasPrefix("/edits") }?.h
    #expect(rl.body == "mapped-local" && rd.body == "dir-index" && rm.body == "ok:/dir/missing.txt" && rr.body == "hi" && oB.reqs.last?.h.headers["authorization"].isEmpty == true)
    #expect(rh.st == 202 && rh.body == "hand-body" && rp.st == 404 && rp.body == "nope" && re.st == 201 && re.head.contains("Custom") && re.head.contains("X-Res: ok") && r0.body == "hello")
    #expect(edReq?.uri == "/edits?q=2" && edReq?.headers.first(name: "x-req") == "1" && edReq?.headers.first(name: "cookie")?.contains("sid=abc") == true)
    #expect(rw1.st == 200 && rw1.body == "needle trigger bar" && rw1.head.contains("X-Peeked: 1") && rw2.st == 200 && rw2.body == #"{"token":"redacted"}"# && !rw2.head.lwr.contains("content-encoding:"))
    try await waitUntil {
      let fs = p.store.allFlows()
      return fs.contains { $0.path == "/edits" && $0.comment == "tagged" && $0.ruleMark?.background == "#112233" }
        && fs.contains { $0.path == "/hello" && $0.comment == "done-hook" } && fs.contains { $0.comment == "tap-hit" }
    }

    let cl = try await RawClient.connect(p.port)
    try await cl.sendReq(oA.port, "/close-rule")
    try await cl.waitClosed()
    await cl.stop()

    p.srv.updateConditionBodyBytes(32_768)
    let spoolDir = tmp.appendingPathComponent("owned"), owner = try SpoolDirectoryOwner.acquire(directory: spoolDir, createMissing: true)
    #expect(throws: FSErr.self) { _ = try SpoolDirectoryOwner.acquire(directory: spoolDir, createMissing: false) }
    owner.release()
    let pool = NIOThreadPool(numberOfThreads: 1)
    pool.start()
    defer { Task { try? await pool.shutdownGracefully() } }
    let loop = testGroup.next(), io = BodyFileIO(spoolDir, loop, OFB(limits: PxLim()), PxLim(), pool)
    let src: BodySrc = try await loop.flatSubmit {
      do {
        let sp = try BodySpool(5, io: io)
        return sp.append(Buf(string: "hello")).flatMap { sp.finish([hf("x-t", "v")]) }
      } catch { return loop.fail(error) }
    }.get()
    #expect(String(decoding: try await readAllExactBody(src), as: UTF8.self) == "hello" && src.trailers.first?.name == "x-t")
    src.cancel()
  }

  @Test func breakpointsComposeAndTrafficTools() async throws {
    let o = try await TestOrigin.start(), h2O = try await TestOrigin.start(tls: lo, alpn: ["h2", "http/1.1"]), clk = MutableClock(), coord = BPCoord(clock: clk), cCoord = BPCoord(), tmp = try tmpDir()
    let bpRules = [
      eqPath("/bp-req", [.breakpoint(direction: .request, mode: .headers)]),
      eqPath("/bp-full", [.breakpoint(direction: .request, mode: .fullBody)]),
      eqPath("/bp-res", [.breakpoint(direction: .response, mode: .fullBody)]),
    ]
    let p = try await TestProxy.start(rules: bpRules, bp: coord), (assets, asset) = try await makeAsset(tmp, "p.txt", "from-asset-body")
    let cLim = ComposeService.Limits(concurrentSends: 1, queuedSends: 1, responseBodyBytes: 64, requestBodyBytes: 1024)
    let cP = try await TestProxy.start(trust: h2O.trust, rules: [eqPath("/bp-compose", [.breakpoint(direction: .request, mode: .headers)])], bp: cCoord, assets: assets, compose: cLim)
    defer { stopAll(p, cP, o, h2O, rm: [tmp]) }

    func sendBP(_ path: String, m: String = "GET", body: String = "") async throws -> RawClient {
      let c = try await RawClient.connect(p.port)
      try await c.sendReq(o.port, path, m: m, body: body)
      try await waitUntil { !coord.snapshot().isEmpty }
      return c
    }
    func bpCont(_ t: BPTk, on c: BPCoord = coord, head: MHead, body: BreakpointBodyEdit? = nil) async -> BPRes { await c.perform(.continue(token: t, edit: .init(head: head, body: body))) }

    let c1 = try await sendBP("/bp-req", m: "POST", body: "orig"), t1 = try #require(coord.snapshot().first), col1 = await coord.perform(.collectBody(token: t1.token))
    try await waitUntil { coord.snapshot().first { $0.token == t1.token }?.state == .pausedBody }
    let prev = String(decoding: try await coord.bodyPreview(token: t1.token, offset: 0, maxBytes: 16), as: UTF8.self)
    guard case .request(let edT, var edH) = t1.effectiveHead else {
      Issue.record("req")
      return
    }
    edH.append(hf("X-BP", "yes"))
    let cont1 = await bpCont(t1.token, head: .request(edT, headers: edH), body: .replace(pData("replaced!"))), r1 = try await c1.readHTTP()
    await c1.stop()
    #expect(t1.state == .pausedHeaders && col1 == .accepted && prev == "orig" && cont1 == .accepted && r1.st == 200 && r1.body == "replaced!" && o.reqs.last?.h.headers.first(name: "x-bp") == "yes")

    let repURL = tmp.appendingPathComponent("rep.txt")
    try pData("same").write(to: repURL)
    let c2 = try await sendBP("/bp-full", m: "POST", body: "same")
    try await waitUntil { coord.snapshot().contains { $0.state == .pausedBody } }
    let t2 = try #require(coord.snapshot().first { $0.state == .pausedBody }), imp = try await coord.replaceBodyFromFile(token: t2.token, url: repURL)
    let cont2 = await bpCont(t2.token, head: t2.effectiveHead, body: .replaceSource(imp)), r2 = try await c2.readHTTP()
    await c2.stop()
    #expect(cont2 == .accepted && r2.st == 200 && r2.body == "same")

    let c3 = try await sendBP("/bp-res")
    try await waitUntil { coord.snapshot().contains { $0.direction == .response && $0.state == .pausedBody } }
    let t3 = try #require(coord.snapshot().first { $0.direction == .response })
    let cont3 = await bpCont(t3.token, head: .response(status: 201, reason: "Created", headers: [hf("Content-Type", "text/plain"), hf("X-Res-BP", "1")]), body: .replace(pData("edited-res"))), r3 = try await c3.readHTTP()
    await c3.stop()
    #expect(cont3 == .accepted && r3.st == 201 && r3.body == "edited-res" && r3.head.contains("X-Res-BP: 1"))

    let c4 = try await sendBP("/bp-req"), t4 = try #require(coord.snapshot().first), k4 = await coord.perform(.cancel(token: t4.token)), st4 = try await c4.readHTTP().st
    await c4.stop()
    let c5 = try await sendBP("/bp-req")
    p.store.clear()
    let st5 = try await c5.readHTTP().st
    await c5.stop()
    let c5b = try await sendBP("/bp-req"), tExp = try #require(coord.snapshot().first)
    clk.advance(.seconds(Int64(coord.limits.ticketSeconds + 5)))
    let kExp = await bpCont(tExp.token, head: tExp.effectiveHead), stExp = try await c5b.readHTTP().st
    await c5b.stop()
    coord.setAdmissionEnabled(false, existing: .cancel)
    let st6 = try await p.once(o.port, "/bp-req").st
    #expect(k4 == .accepted && st4 == 502 && st5 == 502 && kExp == .expired && stExp == 504 && st6 == 200)

    let comp = cP.srv.compose, base = "https://\(lo):\(h2O.port)"
    func cSend(_ url: String, m: String = "GET", hs: [HFld] = [], body: ComposeBody = .none, id: UUID = UUID(), pol: ComposePolicy = .init()) async -> ComposeResult {
      await comp.send(.init(id: id, method: m, url: URL(string: url)!, headers: hs, body: body, policy: pol))
    }
    let cr1 = await cSend("\(base)/echo", m: "POST", hs: [hf("Content-Type", "text/plain")], body: .bytes(pData("compose-hi")))
    let cr2 = await cSend("\(base)/echo", m: "POST", body: .asset(asset.id), pol: .init(applyRules: false, timeout: .seconds(5), httpVersion: .http1Only))
    let cBad1 = await cSend("ftp://\(lo)/a"), cSelf = await cSend("http://\(lo):\(cP.port)/"), cBad2 = await cSend("http://\(lo):\(h2O.port)/", hs: [hf("Upgrade", "websocket"), hf("Connection", "Upgrade")])
    #expect(cr1.failure == nil && cr1.response?.status == 200 && cr1.response?.body == pData("compose-hi") && cr1.delivery == .answered && cr1.flowID != nil)
    #expect(cr2.failure == nil && cr2.response?.body == pData("from-asset-body"))
    #expect(cBad1.failure?.code == CFC.invalidRequest.rawValue && cBad2.failure?.code == CFC.invalidRequest.rawValue && cSelf.failure?.code == FailCode.ruleSelfTarget.rawValue)

    let sID = UUID(), qID = UUID()
    async let sT = cSend("\(base)/slow", id: sID, pol: .init(timeout: .seconds(5)))
    try await Task.sleep(for: .milliseconds(60))
    async let qT = cSend("\(base)/slow", id: qID, pol: .init(timeout: .seconds(5)))
    try await Task.sleep(for: .milliseconds(40))
    let busy = await cSend("\(base)/hello"), cQ = comp.cancel(qID), cS = comp.cancel(sID), (sr, qr) = await (sT, qT)
    #expect(busy.failure?.code == CFC.busy.rawValue && cQ && cS && sr.failure?.code == CFC.cancelled.rawValue && qr.failure?.code == CFC.cancelled.rawValue)

    let bpT = Task { await cSend("\(base)/bp-compose", pol: .init(applyRules: true, timeout: .seconds(1))) }
    try await waitUntil { !cCoord.snapshot().isEmpty }
    try await Task.sleep(for: .milliseconds(1150))
    let bt = try #require(cCoord.snapshot().first), okBP = await bpCont(bt.token, on: cCoord, head: bt.effectiveHead), bpr = await bpT.value
    #expect(okBP == .accepted && bpr.failure == nil && bpr.response?.status == 200)

    var pol = TrafficPolicy()
    (pol.noCaching, pol.blockEnabled, pol.blockMode, pol.blockEntries) = (true, true, .show, [.init(matcher: RuleMatcher(path: .exact("/blocked")))])
    let tP = try await TestProxy.start(traffic: pol), tc = try await RawClient.connect(tP.port)
    defer { stopAll(tc, tP) }
    let nc = try await tc.req(o.port, "/cache", extra: "If-None-Match: \"v1\"\r\n"), blk = try await tc.req(o.port, "/blocked")
    #expect(nc.st == 200 && nc.head.contains("X-Inm: none") && !nc.head.lwr.contains("etag:") && blk.st == 403)
    try await waitUntil { tP.store.allFlows().contains { $0.path == "/blocked" && $0.provenance.tools.blockedByEntry != nil } }
    (pol.conditions.enabled, pol.conditions.global) = (true, .preset(.offline))
    _ = tP.traffic?.publish(pol)
    #expect((try await tP.once(o.port, "/hello")).st == 502)
  }

  @Test func pacerAndRecorders() throws {
    var pol = TrafficPolicy()
    (pol.conditions.enabled, pol.conditions.global) = (true, .custom(NetworkProfile(downloadKbps: nil, uploadKbps: nil, latencyMs: 50, lossPercent: 0)))
    let prov = TrafficPolicyProvider(pol), clk = PLock<Duration>(initialState: .zero)
    let pacer = Pacer(direction: .download, traffic: prov, clock: { clk.withLock { $0 } }, random: { 1.0 }), ch = EmbeddedChannel(handler: pacer)
    pacer.bind(host: "example.com", port: 443)
    try ch.writeInbound(Buf(string: "hello"))
    #expect(try ch.readInbound(as: Buf.self) == nil && pacer.queuedBytes == 5)
    clk.withLock { $0 = .milliseconds(60) }
    ch.embeddedEventLoop.advanceTime(by: .milliseconds(60))
    #expect(try ch.readInbound(as: Buf.self).map { String(buffer: $0) } == "hello" && pacer.queuedBytes == 0)
    try ch.writeInbound(Buf(repeating: 0x41, count: Pacer.maxQueuedBytes))
    #expect(pacer.holdsAutoRead(true))
    pol.conditions.global = .preset(.offline)
    _ = prov.publish(pol)
    try ch.writeInbound(Buf(string: "x"))
    #expect(!ch.isActive)
    _ = try? ch.finish()

    let dir = try tmpDir(), store = FlowStore(bodyDirectory: dir, maxFlows: 50), loop = EmbeddedEventLoop()
    defer {
      try? loop.syncShutdownGracefully()
      try? FileManager.default.removeItem(at: dir)
    }
    let rec = FlowRecorder(store: store, scheme: "https", method: "POST", host: "2001:db8::1", port: 443, path: "/v1",
      requestHeaders: Hdrs([("Host", "[2001:db8::1]")]), client: ClientApp(pid: 42, name: "curl", executablePath: "/usr/bin/curl"),
      eventLoop: loop, transport: .init(downstreamRequest: .http2, downstreamStreamID: 1))
    rec.reqBody(Buf(string: "req"))
    rec.endReq()
    for p: CliReq in [.head(.init(version: .http1_1, method: .POST, uri: "/v1")), .body(.byteBuffer(Buf(string: "req"))), .end(nil)] { rec.onUpWrite(p, .http1_1, nil, true) }
    rec.resHead(.init(version: .http1_1, status: .ok, headers: Hdrs([plainCT])))
    rec.resBody(Buf(string: "res"))
    for (p, s): (SrvRes, UUID?) in [(.head(.init(version: .http2, status: .ok)), nil), (.body(.byteBuffer(Buf(string: "res"))), rec.responseStream), (.end(nil), nil)] { rec.onDownWrite(p, s, true) }
    rec.complete()
    let f = try #require(store.flow(rec.id))
    #expect(f.host == "[2001:db8::1]" && f.statusCode == 200 && f.bytesSent == 3 && f.bytesReceived == 3)
    #expect([f.messages[.downstreamRequest], f.messages[.upstreamRequest], f.messages[.upstreamResponse], f.messages[.downstreamResponse]].allSatisfy { $0?.bodyState == .complete })

    let tun = TunnelRecorder(store: store, host: "example.com", port: 443, client: nil, eventLoop: loop)
    tun.add(10, sent: true)
    tun.add(20, sent: false)
    tun.finish()
    let tf = try #require(store.allFlows().first { $0.method == "CONNECT" })
    #expect(tf.bytesSent == 10 && tf.bytesReceived == 20 && tf.completedAt != nil)
  }
}
