import Foundation
import Testing
@testable import ProxyWomanCore

@Suite struct CoreRulesTests {
  @Test func limitsSnapshotAndValidation() throws {
    let lim = Lim()
    func vs(_ s: RSnap) throws { try s.validateStructure(limits: lim) }
    #expect(lim.ruleCount == 500 && lim.groupDepth == 3 && lim.conditionBodyBytes == 52_428_800)
    let gR = RGrp(name: "R"), gO = RGrp(name: "O", enabled: false, order: 1), gC = RGrp(name: "C", parentID: gR.id)
    let rA = rule(name: "A", gid: gC.id, ord: 1, acts: [.hide]), rB = rule(name: "B", gid: gR.id, ord: 1, acts: [.delay(milliseconds: 10)])
    let snap = sn([rule(name: "T", ord: 2, acts: [.hide]), rB, rA, rule(name: "C", gid: gO.id, acts: [.hide])], [gR, gC, gO], rev: 3)
    try vs(snap)
    #expect(snap.evaluationOrder.map(\.name) == ["A", "B", "T"] && snap.canHideAtRequestPoint && !sn([rB]).canHideAtRequestPoint)
    let c1 = UUID(), c2 = UUID()
    #expect(throws: ValErr(code: .groupCycle, field: .group)) { try vs(sn([], [RGrp(id: c1, name: "1", parentID: c2), RGrp(id: c2, name: "2", parentID: c1)])) }
    var deep: [RGrp] = [], par: UUID?
    for i in 0...lim.groupDepth {
      let g = RGrp(name: "g\(i)", parentID: par)
      deep.append(g)
      par = g.id
    }
    #expect(throws: ValErr.self) { try vs(sn([], deep)) }
    #expect(throws: ValErr.self) { try vs(sn([rule(gid: UUID(), acts: [.hide])])) }
    let bad3: [(CFld, ROp, String)] = [
      (.host, .greaterThan, "1"), (.statusCode, .equals, "abc"), (.statusCode, .inRange, "500-200"),
      (.requestDate, .equals, "bad"), (.host, .regex, "[bad"), (.host, .regex, "(a+)+$"), (.scheme, .equals, "ftp"),
    ]
    let bad4: [(CFld, ROp, String, String)] = [(.url, .equals, "x", "e"), (.certificate, .equals, "x", ""), (.certificate, .equals, "x", "bad"), (.clientApp, .equals, "x", "bad")]
    for r in bad3.map({ row($0.0, $0.1, $0.2) }) + bad4.map({ row($0.0, $0.1, $0.2, $0.3) }) {
      #expect(throws: ValErr.self) { try rule(rows: [r], acts: [.hide]).validate() }
    }
    let badActs: [[AKind]] = [
      [], [.rewriteStatus(.init(status: 101))], [.mark(.init(background: "bad"))],
      [.delay(milliseconds: -1)], [.returnPreset(.init(preset: .found302))], [.returnConnectTunnel, .delay(milliseconds: 10)],
    ]
    for a in badActs { #expect(throws: ValErr.self) { try rule(acts: a).validate() } }
    #expect(throws: ValErr.self) { try rule(rows: [row(.statusCode, .equals, "200")], acts: [.returnConnectTunnel]).validate() }
    let w = RuleValidation.executionWarnings(rule(rows: [row(.statusCode, .equals, "200")], acts: [setH(.request, "X-A", "1"), .hide, .delay(milliseconds: 5)]))
    #expect(w[0]?.contains(.requestActionVisibleOnly) == true && w[2]?.contains(.afterFinalAction) == true)
  }

  @Test func legacyMigrationAndCodable() throws {
    let m = RMat(scheme: "https", hostPattern: tWild, port: 443, method: "GET", path: .prefix("/api/"))
    #expect(m.matches(tgt("a.ex.test", path: "/api/x"), status: nil) && !m.matches(tgt("a.ex.test", path: "/o"), status: nil))
    #expect(throws: ValErr.self) { try RMat(path: .regex("[bad")).validate() }
    func lr(_ n: String, _ o: Int, _ mat: RMat, _ a: LegacyRuleAction) -> LegRule { LegRule(id: UUID(), name: n, enabled: true, order: o, matcher: mat, action: a) }
    let hA: LegacyRuleAction = .editHeaders(direction: .request, operations: [.set(name: "X", value: "1")])
    let v2 = Rule(migrating: lr("old", 0, m, hA))
    try v2.validate()
    #expect(v2.simple != nil && v2.oldEditorForm != nil)
    #expect(Rule(id: UUID(), name: "m", enabled: true, order: 0, matcher: m, annotation: .mark(.init(background: "#FF0000"))).simpleAnnotation != nil)
    let pairs = MigAnalyze.report(for: [
      lr("1", 0, RMat(hostPattern: tWild), .mapLocal(.init(assetID: UUID(), headers: []))),
      lr("2", 1, RMat(hostPattern: tHost), hA),
      lr("3", 2, RMat(hostPattern: tHost, path: .prefix("/a")), .mapRemote(.init(targetScheme: "https", targetHost: tHost, targetPort: 443, path: .replace("/b")))),
      lr("4", 3, RMat(hostPattern: tHost, path: .prefix("/b")), hA),
    ]).pairs
    #expect(pairs.contains { $0.changeClass == .finalAction } && pairs.contains { $0.changeClass == .laterSeesEarlier })
    let id = UUID()
    let v1 = """
    {"schemaVersion":1,"revision":2,"rules":[{"id":"\(id)","name":"r","enabled":true,"order":0,\
    "matcher":{"hostPattern":"\(tHost)","path":{"prefix":{"_0":"/v1"}}},"action":{"editHeaders":{"direction":"request","operations":[{"set":{"name":"X","value":"1"}}]}}}],"assets":[]}
    """
    if case .migrated(let cfg, _, _) = try RStore.read(d(v1), Lim()) {
      #expect(cfg.revision == 3 && cfg.rules.count == 1 && cfg.rules[0].conditions.rows.contains { $0.field == .host && $0.value == tHost })
    } else { fail() }
    let full = rule(id: id, name: "f", rows: [row(.host, .equals, tHost), row(.requestHeader, .contains, "v", "X-K", ncs: false)], acts: [
      .editHeaders(direction: .request, operations: [.set(name: "X-A", value: "1", nameCaseSensitive: false), .regex(name: "X-B", pattern: "a", replacement: "b", caseSensitive: false)]),
      .modifyURL(.init(mode: .findReplace, find: "/a", replacement: "/b")),
      .modifyQuery(.init(operations: [.set(name: "k", value: "v"), .remove(name: "d")])),
      .editCookies(direction: .response, operations: [.appendToValue(name: "sid", text: ";S")]),
      .rewriteBody(direction: .response, .init(find: "a", replacement: "b", operation: .streamReplace, streamJSONPath: "$.a")),
      .mark(.init(background: "#112233", foreground: "#FFFFFF")), .comment(.init(mode: .append, text: "ok")),
    ])
    let b1 = try toJSON(full), round = try JSONDecoder().decode(Rule.self, from: b1)
    #expect(round == full)
    #expect(try toJSON(round) == b1)
  }

  @Test func patternsConditionsAndMagicStrings() throws {
    let al = RxAl(), zc: @Sendable () -> Duration = { .zero }
    func hp(_ p: String, _ h: String) -> Bool { HostPattern.matches(p, host: h) }
    func wc(_ p: String) throws -> Wildcard { try Wildcard(p) }
    #expect(hp(tWild, "a.b.ex.test") && !hp(tWild, "ex.test") && hp("[::1]", "::1") && HostPattern.normalizedUserPattern("") == nil)
    #expect(try wc("a*c?e").matches("abbbcXe") && wc("a\\*b").matches("a*b") && !wc("a\\*b").matches("axb"))
    let w = try wc(String(repeating: "*a", count: 10) + "b").matchSteps(String(repeating: "a", count: 200))
    #expect(!w.matched && w.steps < 5_000 && RegexComplexity.isRisky("(a+)+$") && RegexComplexity.isRisky("([a-z]*)+b") && !RegexComplexity.isRisky("^[a-z0-9_-]+$"))
    let pc = PCache(budget: RxBudget(maxDur: .milliseconds(2), lim: 2, clock: zc), capacity: 2)
    let p = try pc.regex("^foo(\\d+)$", .whole, true)
    func pm(_ s: String, _ t: Duration = .seconds(1)) -> RxRes { p.matches(s, RxAl(total: t, clock: zc)) }
    #expect(pm("FOO42") == .matched && pm("bar") == .noMatch && pm("foo1", .zero) == .timedOut)
    _ = try pc.regex("a", .find, false)
    _ = try pc.regex("b", .find, false)
    #expect(pc.count == 2)
    func rp(_ pat: String) throws -> RxPat { try RxPat(pat, mode: .find, caseInsensitive: false, budget: RxBudget(maxDur: .seconds(1))) }
    let fnd = try rp("(\\w+)=(\\d+)"), star = try rp("x*")
    #expect(fnd.replace("a=1 b=2", "$2:$1", al) == .replaced("1:a 2:b") && fnd.replace("ab", "----", al, 10) == .noMatch)
    #expect(star.replace("ab", "-", al, 4) == .tooLong && star.replace("ab", "-", al, 5) == .replaced("-a-b-"))
    let bp = try pc.bodyPat(BAct(find: "foo", replacement: "X", syntax: .text, caseSensitive: false)), src = "FOO bar foo"
    #expect(bp.bodyReplace(src, "X", .first) == .replaced("X bar foo") && bp.bodyReplace(src, "X", .all) == .replaced("X bar X"))
    let cert = CertificateSummary(
      subject: "CN=\(tHost)", issuer: "CN=CA", serialNumber: "1", sha256Fingerprint: "AA", notBefore: t0, notAfter: t0,
      subjectCommonName: tHost, subjectOrganization: "E", subjectAlternativeNames: [tHost, tWild], publicKey: "R", signature: "S", isTrusted: true)
    let facts = Facts(
      clientIP: "127.0.0.1", remoteIP: "93.184.216.34", clientHTTPVersion: .http2, upstreamHTTPVersion: .http1_1,
      clientTLSVersion: "TLSv1.3", upstreamTLSVersion: "TLSv1.2", certificate: cert, app: .known(.init(pid: 42, name: "curl", executablePath: "/bin/c")),
      requestStartedAt: t0, timeZone: TimeZone(secondsFromGMT: 0)!, comment: "dbg", rulesModified: true)
    let inp = CInp(
      target: tgt(path: "/api/v1?p=2&t=a"),
      requestHeaders: [HF("X-T", "s"), HF("Cookie", "sid=a; th=d"), HF("Accept", "text/event-stream"), HF("Content-Length", "12")],
      response: (201, [ct("text/event-stream; charset=utf-8"), HF("Set-Cookie", "sid=z; Path=/")]),
      facts: facts, completion: .init(state: .completed, durationMilliseconds: 350, responseWireBytes: 4096),
      requestBody: .text("hello world"), responseBody: .text("{\"ok\":true}"))
    let h3: [(CFld, ROp, String)] = [
      (.allSessions, .equals, ""), (.url, .contains, "/api/v1"), (.host, .equals, "API.EX.TEST"), (.path, .startsWith, "/api"),
      (.queryString, .contains, "p=2"), (.scheme, .equals, "https"), (.port, .equals, "443"), (.method, .equals, "GET"),
      (.requestBodySize, .inRange, "10-20"), (.requestBody, .contains, "world"), (.statusCode, .inRange, "200-299"),
      (.responseBody, .regex, #""ok"\s*:\s*true"#), (.appProtocol, .equals, "sse"), (.clientIP, .equals, "127.0.0.1"),
      (.remoteIP, .startsWith, "93.184"), (.clientHTTPVersion, .equals, "HTTP/2"), (.clientTLSVersion, .equals, "TLSv1.3"),
      (.comment, .contains, "dbg"), (.rulesModified, .equals, "true"), (.durationMs, .greaterThan, "200"),
      (.responseBodySize, .equals, "4096"), (.sessionState, .equals, "closed"),
    ]
    let h4: [(CFld, ROp, String, String)] = [
      (.queryParam, .equals, "2", "p"), (.requestCookie, .equals, "d", "th"), (.responseHeader, .startsWith, "text/event-stream", "Content-Type"),
      (.responseCookie, .equals, "z", "sid"), (.certificate, .equals, tHost, "subjectCommonName"),
      (.certificate, .contains, tWild, "subjectAlternativeName"), (.clientApp, .equals, "curl", "name"), (.clientApp, .equals, "42", "pid"),
    ]
    let cc = PCache()
    func ev(_ r: RRow, _ m: RCG.Mode = .all, _ i: CInp = inp) -> CondVerdict { evalConds(RCG(mode: m, rows: [r]), i, al, cc) }
    for r in h3.map({ row($0.0, $0.1, $0.2) }) + h4.map({ row($0.0, $0.1, $0.2, $0.3) }) { #expect(ev(r).result == .matched) }
    #expect(ev(row(.requestHeader, .equals, "s", "x-t", ncs: false)).result == .matched && ev(row(.requestHeader, .exists, "", "x-t", ncs: true)).result == .noMatch)
    #expect(ev(row(.method, .equals, "DELETE"), .none).result == .matched)
    var unk = inp
    unk.facts.app = .unknown
    let uv = ev(row(.clientApp, .equals, "curl"), .all, unk)
    #expect(uv.result == .noMatch && uv.notes.contains(.appUnknown))
    func mc(_ s: String) -> MagicCond? { MagicCond.parse(s) }
    #expect(mc("EXACT:https://\(tHost)/a")?.test == .exact("https://\(tHost)/a") && mc("NOT:admin")?.test == .notContains("admin"))
    #expect(mc("REGEX:^https://.*\\.ex\\.test")?.usesRegex == true && mc("METHOD:POST HEADER:X-A=1") == MagicCond(method: "POST", test: .header(name: "X-A", value: "1")))
    let ms = MagicStringAction.resolve
    let mCases: [(String, AKind)] = [
      ("*reset", .closeConnection(.reset)), ("*bpu", .breakpoint(direction: .request, mode: .headers)),
      ("*delay:250", .delay(milliseconds: 250)), ("200_FiddlerGif.dat", .returnPreset(.init(preset: .gif200))),
      ("*redir:https://b.test/x", .returnPreset(.init(preset: .temporaryRedirect307, location: "https://b.test/x"))),
    ]
    for (s, exp) in mCases { #expect(try ms(s).get() == exp) }
    if case .success(.mapRemote(let r)) = ms("https://stg.ex.test:8443/v2") { #expect(r.targetHost == "stg.ex.test" && r.targetPort == 8443) }
    else { fail() }
    #expect(ms("*badCmd") == .failure(.unrecognized))
    let exp = rule(acts: [.magicString("*delay:100")]).expandingMagicStrings()
    #expect(exp.actions.count == 1 && exp.actions[0].kind == .delay(milliseconds: 100))
  }
}
