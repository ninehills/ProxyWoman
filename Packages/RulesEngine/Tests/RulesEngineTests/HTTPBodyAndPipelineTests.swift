import Compression
import Foundation
import Testing
@testable import ProxyWomanCore

@Suite struct HTTPBodyAndPipelineTests {
  @Test func httpEditingValidationAndResponses() throws {
    let pc = PCache(), al = RxAl(), cl = "Content-Length"
    let eh = [HF("X-K", "foo"), HF("X-M", "1"), HF("X-M", "2"), HF("Host", tHost)].applying([
      .set(name: "X-M", value: "solo"), .addIfMissing(name: "X-N", value: "hi"), .addIfMissing(name: "X-K", value: "ign"),
      .appendToValue(name: "X-K", text: "-bar"), .findReplace(name: "X-K", find: "foo", replacement: "FOO", caseSensitive: true),
      .regex(name: "X-K", pattern: "^FOO", replacement: "pre-FOO", caseSensitive: true), .remove(name: "X-N"),
    ], al, pc).headers
    #expect(eh.hdr("X-K") == "pre-FOO-bar" && eh.vs("X-M") == ["solo"] && eh.vs("X-N").isEmpty)
    func qe(_ ops: [QueryEdit], _ p: String) -> String { QueryEditing.apply(ops, p, al, pc).pathAndQuery }
    #expect(qe([.set(name: "a", value: "1"), .add(name: "a", value: "2"), .appendToValue(name: "a", text: "x"), .remove(name: "drop")], "/p?drop=9&keep=ok") == "/p?keep=ok&a=1x&a=2x")
    #expect(qe([.remove(name: "")], "/p?a=1&&b=2") == "/p")
    func ce(_ ops: [CookieEdit], _ hs: [HF], _ set: Bool) -> [HF] { CookieEditing.apply(ops, hs, set, al, pc).headers }
    #expect(ce([.set(name: "sid", value: "new"), .addIfMissing(name: "ex", value: "1"), .remove(name: "old")], [HF("Cookie", "sid=old; old=x")], false).vs("Cookie") == ["sid=new; ex=1"])
    #expect(ce([.set(name: "sid", value: "v2"), .appendToValue(name: "sid", text: "b")], [HF("Set-Cookie", "sid=v1; Path=/; HttpOnly")], true).vs("Set-Cookie") == ["sid=v2b; Path=/; HttpOnly"])
    let t = tgt(path: "/v1/u?x=1")
    func ue(_ a: URLEditAction) throws -> Target { try URLEditing.apply(a, t, al, pc).get() }
    #expect(try ue(.init(mode: .findReplace, find: "/v1/", replacement: "/v2/")).pathAndQuery == "/v2/u?x=1")
    let u2 = try ue(.init(mode: .set, replacement: "http://[::1]:8080/home"))
    #expect(u2.scheme == "http" && u2.host == "[::1]" && u2.port == 8080 && u2.pathAndQuery == "/home")
    #expect(MarkAction(background: "#FF00AA").flowMark(ruleID: UUID(), ruleName: "r")?.background == "#FF00AA" && MarkAction.isNoColorChoice(MarkAction.unchangedColor))
    func cm(_ m: CommentAction.Mode, _ s: String = "", _ to: String?) -> String? { CommentAction(mode: m, text: s).applying(to: to) }
    #expect(cm(.append, "b", "a") == "a b" && cm(.addIfMissing, "a", nil) == "a" && cm(.clear, "", "x") == nil)
    #expect(RewriteStatusAction.parse("404 Not Found") == RewriteStatusAction(status: 404, reason: "Not Found"))
    let orig = [HF("Host", tHost), HF("Connection", "X-Hop"), HF("X-Hop", "1")], wsH = [HF("Connection", "Upgrade"), HF("Upgrade", "websocket")]
    func chk(_ op: HeaderEdit, _ hs: [HF], _ c: MutErr.Code, _ n: String) { #expect(throws: MutErr(code: c, field: .header(name: n))) { try MutVal.chkEdits([op], hs) } }
    chk(.set(name: "Host", value: "bad"), orig, .protectedHeader, "Host")
    chk(.remove(name: "X-Hop"), orig, .nominatedHeader, "X-Hop")
    #expect(MutVal.isUpgradeCandidate(wsH))
    chk(.set(name: "Sec-WebSocket-Key", value: "x"), wsH, .protectedHeader, "Sec-WebSocket-Key")
    let encH = res(200, [HF("Content-Encoding", "gzip"), HF("ETag", "\"1\""), HF(cl, "10")])
    func nm(_ c: BodyEncodingChoice = .unchanged) throws -> [HF] { try MutVal.normalize(head: encH, body: .init(length: 5, complete: true, changed: true, encodingChoice: c)).head.headers }
    #expect(throws: MutErr(code: .encodingChoiceRequired, field: .contentEncoding)) { _ = try nm() }
    #expect(try nm(.removeEncoding).isEmpty)
    let auth = HF("Authorization", "Bearer s"), keep = HF("X-T", "1")
    func san(_ p: Bool) -> [HF] { RequestRouting.sanitizedHeaders([auth, keep], from: tgt("a.ex.test"), to: tgt("b.ex.test"), preserveCredentials: p) }
    #expect(san(false) == [keep] && san(true) == [auth, keep])
    let nc = try NoCaching.apply([HF("ETag", "1")], direction: .response, status: 200, upgradeCandidate: false)
    #expect(nc.vs("ETag").isEmpty && nc.vs("Cache-Control") == ["no-cache, no-store"])
    func hw(_ s: String, _ st: String = "200 OK") -> Result<(response: GenResp, warnings: [HWWarning]), HWError> { HandwrittenResponse(text: "HTTP/1.1 \(st)\r\n\(s)").parse() }
    let p1 = try hw("Content-Type: text/plain\r\n\r\nhello").get()
    #expect(p1.response.status == 200 && p1.response.body == d("hello") && p1.warnings == [.clAdded] && p1.response.clientHeaders.vs(cl) == ["5"])
    let p2 = try hw("\(cl): 999\r\n\r\nhi").get()
    #expect(p2.warnings == [.contentLengthCorrected] && p2.response.headers.vs(cl) == ["2"])
    if case .failure(.forbHeader(name: "Transfer-Encoding")) = hw("Transfer-Encoding: chunked\r\n\r\n") {} else { fail() }
    if case .failure(.noBody) = hw("\r\nbody", "204 No Content") {} else { fail() }
    for p in PresetResponse.Preset.allCases {
      var r = PresetResponse(preset: p)
      if r.requiresLocation { r.location = "https://ex.test/" }
      #expect((200...599).contains(try r.build().get().status))
    }
    let rme = ResponseMockExtractor.self
    let mock = try rme.extract(from: flow(resH: [ct("application/json"), HF("Transfer-Encoding", "chunked")], resB: d("{}"))).get()
    #expect(mock.status == 200 && mock.size == 2 && mock.headers.map(\.name) == ["Content-Type"] && rme.extract(from: flow(m: "CONNECT", st: .tunnel)) == .failure(.tunnel))
    for (f, e) in [("a.JS", "text/javascript; charset=utf-8"), ("p.png", "image/png"), ("x.xyz", MIMETypes.fallback)] { #expect(MIMETypes.contentType(forFileName: f) == e) }
  }

  @Test func codecsStreamingAndBodyRewriter() async throws {
    typealias BF = BCodec.Failure
    let pay = d(String(repeating: "pw-codec-0123456789\n", count: 160)), gz = gzip(pay), def = cmp(pay, COMPRESSION_ZLIB), br = cmp(pay, COMPRESSION_BROTLI)
    func dec(_ x: Data, _ enc: String, _ cap: Int = 16_384) throws -> Data { try BCodec.decode(x, contentEncoding: enc, maxOutputBytes: cap) }
    for (data, enc) in [(gz, "gzip"), (def, "deflate"), (br, "br"), (gzip(br), "br, gzip")] { #expect(try dec(data, enc) == pay) }
    let dc = try BodyDecomp("gzip", 16_384)
    var out = Data()
    try feedB(gz) { _ = try dc.feed($0) { addB(&out, $0) } }
    try dc.finish { addB(&out, $0) }
    #expect(out == pay)
    #expect(throws: BF.tooLarge) { _ = try dec(gz, "gzip", 64) }
    #expect(throws: BF.unsupported("zstd")) { _ = try dec(pay, "zstd") }
    #expect(throws: BF.corrupt) { _ = try dec(Data([0x1F, 0x8B, 0x08, 0xFF, 0]), "gzip") }
    let text = "Hello 🌍 café", txtCT = "text/plain; charset=utf-8"
    #expect(BPeek.decode(text.data(using: .utf16LittleEndian)!, [ct("text/plain; charset=utf-16le")]) == .text(text))
    let gbEnc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(0x0632))
    #expect(BPeek.decode(try #require("中文测试".data(using: gbEnc)), [ct("text/plain; charset=gb18030")]) == .readOnlyText("中文测试"))
    let td = try TxtDec(txtCT)
    var col = Data()
    try feedB(d(text)) { _ = try td.feed($0) { addB(&col, $0) } }
    try td.finish { addB(&col, $0) }
    #expect(u8Str(col) == text)
    let lim = Lim()
    func cls(_ hs: [HF], _ len: Int? = nil, _ noB: Bool = false) -> PeekPlan { BodyPeekRules.classify(headers: hs, knownLength: len, isHeadOrNoBody: noB, limits: lim) }
    #expect(cls([ct("image/png")], 100) == .skip(.bodySkippedNotText) && cls([ct("application/json")], 10, true) == .empty)
    #expect(cls([ct("text/plain"), HF("Content-Length", "99999999999999999999")]) == .skip(.bodyTooLarge))
    let hs = [ct(txtCT)]
    func bp(_ op: BPred.Operation, _ v: String = "", _ cs: Bool = false) -> BPred { BPred(op: op, value: v, caseSensitive: cs) }
    func sEv(_ ps: [BPred], _ early: Bool = false) -> StreamingBodyEvaluator { StreamingBodyEvaluator(headers: hs, plan: BPlan(preds: ps), allowEarlyExit: early) }
    let kC = bp(.contains, "NEED"), kU = bp(.contains, "CAFÉ"), kS = bp(.startsWith, "H-", true), kE = bp(.endsWith, "-T", true)
    let kEq = bp(.equals, "short", true), kEm = bp(.isEmpty), kRx = bp(.regex, #"u_\d{4}"#, true)
    let ev = sEv([kC, kU, kS, kE, kEq, kEm, kRx])
    #expect(ev.feed(d("H-" + String(repeating: "x", count: 70_000) + "ne")) == .needMore)
    #expect(ev.feed(d("ed café u_9042" + String(repeating: "y", count: 10_000) + "-T")) == .needMore)
    if case .evaluated(let rep) = ev.finish() {
      let rs = rep.results
      #expect([kC, kU, kS, kE, kRx].allSatisfy { rs[$0] == .matched } && rs[kEq] == .noMatch && rs[kEm] == .noMatch)
    } else { fail() }
    let kBoom = bp(.contains, "boom", true), kFin = bp(.contains, "FIN_MARK", true)
    if case .earlyDecided(.evaluated(let r)) = sEv([kBoom], true).feed(d("a boom b")) { #expect(r.results[kBoom] == .matched) } else { fail() }
    let bEv = sEv([kFin]), blk = Data(repeating: 97, count: 262_144)
    for _ in 0..<48 { #expect(bEv.feed(blk) == .needMore) }
    #expect(bEv.feed(d("FIN_MARK")) == .needMore)
    if case .evaluated(let r) = bEv.finish() { #expect(r.results[kFin] == .matched && r.decodedN > 12 * 1024 * 1024) } else { fail() }
    let id = UUID(), pc = PCache()
    func ba(_ f: String, _ r: String, _ s: BodyFindSyntax = .text, _ op: BodyRewriteOperation = .findReplace, _ p: String? = nil) -> BAct {
      BAct(find: f, replacement: r, syntax: s, operation: op, streamJSONPath: p)
    }
    func sr(_ f: String, _ r: String, _ p: String) -> BAct { ba(f, r, .text, .streamReplace, p) }
    func rw(_ acts: [BAct], _ data: Data, ct: String = "text/plain", ce: String? = nil) async throws -> BodyRewriteResult {
      try await BodyRewriter.apply(steps: acts.map { BStep(ruleID: id, action: $0) }, to: data, contentType: ct, contentEncoding: ce, limits: lim, cache: pc)
    }
    if case .rewritten(let b, let os) = try await rw([ba("foo", "bar"), ba("\\d+", "N", .regex)], gzip(d("foo 123 foo")), ct: txtCT, ce: "gzip") {
      #expect(u8Str(b) == "bar N bar" && os.allSatisfy { $0.code == .applied })
    } else { fail() }
    if case .rewritten(let b, _) = try await rw([ba("", "", .text, .clear)], d("hi")) { #expect(b.isEmpty) } else { fail() }
    func jp(_ s: String) -> [JSONPath.Segment]? { JSONPath.parse(s)?.segments }
    #expect(jp("$.c[0].d.t") == [.key("c"), .index(0), .key("d"), .key("t")] && jp("$.a[*].n") == [.key("a"), .wildcard, .key("n")] && jp("$.a[bad]") == nil)
    let sse = "data: {\"c\":[{\"d\":{\"t\":\"hel\"}}]}\n\ndata: {\"c\":[{\"d\":{\"t\":\"lo world\"}}]}\n\ndata: [DONE]\n\n"
    if case .rewritten(let b, _) = try await rw([sr("hello", "HI", "$.c[0].d.t")], d(sse), ct: "text/event-stream") {
      let s = u8Str(b)
      #expect(s.contains("\"HI\"") && s.contains("\" world\"") && s.contains("[DONE]"))
    } else { fail() }
    if case .rewritten(let b, _) = try await rw([sr("beta", "BETA", "$.m")], d("{\"m\":\"alpha\"}\n{\"m\":\"beta\"}\n"), ct: "application/x-ndjson") {
      #expect(u8Str(b).contains("\"BETA\""))
    } else { fail() }
  }

  @Test func ruleEvaluatorPipelineAndBodyNeeds() throws {
    let ev = RuleEvaluator.self
    func pr(_ p: PresetResponse.Preset, _ b: String? = nil) -> AKind { .returnPreset(.init(preset: p, body: b)) }
    func reqE(_ s: RSnap, _ h: Head = req(), _ ht: RuleHitCounter? = nil) throws -> ReqDec { try ev.request(h, snapshot: s, hits: ht) }
    let clsR = rule(name: "c", rows: [row(.host, .equals, "drop.ex.test")], acts: [.closeConnection(.reset)])
    let sC = sn([rule(name: "t", rows: [row(.host, .equals, "pin.ex.test")], acts: [.noDecrypt]), clsR])
    func conn(_ h: String) -> ConnDec.Disposition { ev.connect(target: tgt(h, m: "CONNECT", path: "/"), snapshot: sC, tool: .decrypt).disposition }
    #expect(conn("pin.ex.test") == .noDecrypt && conn("drop.ex.test") == .close(.reset, ruleID: clsR.id))
    let both = rule(name: "both", occ: .times(1...1), rows: [row(.path, .startsWith, "/v1")], acts: [
      setH(.request, "X-Req", "1"), .modifyQuery(.init(operations: [.set(name: "env", value: "dev")])),
      setH(.response, "X-Res", "2"), .rewriteStatus(.init(status: 202, reason: "Accepted")),
      .delay(milliseconds: 200), .comment(.init(mode: .append, text: "seen")),
    ])
    let snap = sn([both, rule(name: "slow", ord: 1, rows: [row(.durationMs, .greaterThan, "100")], acts: [.mark(.init(background: "#FF0000"))])], rev: 2)
    let hits = RuleHitCounter(), q1 = try reqE(snap, req(), hits)
    #expect(q1.effectiveHead.headers.vs("X-Req") == ["1"] && q1.delayMilliseconds == 200 && q1.carry?.pending.count == 1)
    if case .remote(let r) = q1.route { #expect(r.target(applyingTo: tgt()).pathAndQuery == "/v1/items?env=dev") } else { fail() }
    #expect(try reqE(snap, req(), hits).effectiveHead.headers.vs("X-Req").isEmpty)
    let r1 = try ev.response(res(), after: q1, snapshot: snap, hits: hits)
    #expect(r1.effectiveHead.headers.vs("X-Res") == ["2"] && r1.statusRewrite == 202 && r1.statusReason == "Accepted")
    let c1 = ev.completion(after: q1, response: r1, snapshot: snap, facts: Facts(), completion: .init(state: .completed, durationMilliseconds: 500, responseWireBytes: 100), hits: hits)
    #expect(c1.annotations.contains { if case .mark = $0 { true } else { false } })
    let locSnap = sn([rule(ord: 0, acts: [pr(.notFound404, "nope")]), rule(ord: 1, acts: [setH(.request, "X-A", "1")])])
    let ld = try reqE(locSnap)
    if case .generated(let g) = ld.route {
      #expect(g.status == 404 && g.body == d("nope") && ld.matches.outcomes.contains { $0.code == .finalStop } && ld.effectiveHead.headers.vs("X-A").isEmpty)
    } else { fail() }
    let upg = try reqE(sn([rule(acts: [.breakpoint(direction: .request, mode: .headers), pr(.notFound404)])]), req([HF("Connection", "Upgrade"), HF("Upgrade", "websocket")]))
    #expect(upg.breakpoint == nil && upg.route == .original && upg.matches.outcomes.filter { $0.code == .unsupportedUpgradeAction }.count == 2)
    let repSnap = sn([rule(rows: [row(.statusCode, .equals, "500")], acts: [setH(.request, "X-L", "1"), pr(.emptyHTML200, "fb")])])
    let repRes = try ev.response(res(500), after: try reqE(repSnap), snapshot: repSnap)
    #expect(repRes.recordedRequestActions.count == 1 && repRes.replacement != nil)
    let prov = RuleSnapshotProvider()
    prov.publish(locSnap)
    #expect(prov.current().revision == 1)
    prov.setEnabled(false)
    #expect(!prov.isEnabled)
    let need = ev.assessRequestBodyNeed(req(), snapshot: sn([rule(rows: [row(.requestBody, .contains, "sec")], acts: [setH(.request, "X-F", "1")])]), facts: Facts())
    #expect(need.needsBody && need.requiresPreForwardHold && need.allowsEarlyDecision)
  }
}
