import Foundation
import MCPWire
@testable import ProxyWomanCore
import Testing

final class FakeEnv: MCPStatusSource, MCPRulesAccess, MCPRecordingControl, @unchecked Sendable {
  var l = MCPRuleListing(revision: 1, globalSwitchOn: true, rules: []), c = 0
  var o = MCPRuleWriteOutcome.saved(id: UUID(), enabled: false, revision: 3)
  func status() async -> MCPAppStatus { .init(recording: true, listeningPort: 9090, rulesCount: 1, enabledRulesCount: 1, globalRulesSwitchOn: true) }
  func list(includeDisabled: Bool) async -> MCPRuleListing { l }
  func create(_ s: MCPRuleSpec, enable: Bool) async -> MCPRuleWriteOutcome {
    c += 1
    return .saved(id: UUID(), enabled: false, revision: 2)
  }
  func update(id: UUID, _ s: MCPRuleSpec, enable: Bool?, allowEnabledRule: Bool) async -> MCPRuleWriteOutcome { o }
  func setEnabled(id: UUID, _ on: Bool) async -> MCPRuleWriteOutcome { o }
  func setRecording(_ on: Bool) async -> Bool { on }
}
var fm: FileManager { .default }
let tApp = MCPAppInfo(name: "ProxyWoman", version: "1.0"), tRed = MCPRedactor(.init()), tPl = MCPRedactor(.init(enabled: false)), jH = [hf("Content-Type", "application/json")]
typealias HF = HeaderField
extension URL { func p(_ s: String) -> URL { appending(path: s) } }
func d(_ s: String) -> Data { Data(s.utf8) }
func jr(_ s: String) -> Data { d(#"{"jsonrpc":"2.0",\#(s)}"#) }
func hf(_ n: String, _ v: String) -> HF { .init(name: n, value: v) }
func mkStore() -> FlowStore { .init(bodyDirectory: fm.temporaryDirectory.p("pw-\(UUID().uuidString.prefix(6))")) }
func mkCfg(_ w: Set<MCPWriteTool> = [], en: Bool = false, ex: [String] = []) -> MCPSettings { .init(enabled: true, allowEnablingRules: en, writeTools: w, redaction: .init(enabled: true, extraNames: ex)) }
func mkCtx(_ w: Set<MCPWriteTool> = [], en: Bool = false, now: Date = Date()) -> MCPToolContext { .init(settings: mkCfg(w, en: en), redactor: tRed, now: now) }
func mkRun(_ s: FlowStore = mkStore(), _ env: FakeEnv = FakeEnv(), _ pol: MCPPolicyProvider = MCPPolicyProvider(mkCfg())) -> MCPToolRunner {
  .init(tools: MCPToolSet.make(app: tApp, store: s, status: env, rules: env, recording: env), policy: pol, audit: MCPAuditLog())
}
extension FlowStore {
  @discardableResult
  func addF(_ m: String = "GET", _ p: String = "/v1", rh: [HF] = [], sh: [HF] = [], rb: Data? = nil, sb: Data? = nil, hid: Bool = false) -> Int {
    let id = begin { Flow(id: $0, startedAt: Date(), scheme: "https", method: m, host: "a.test", port: 443, path: p) }
    update(id) {
      ($0.statusCode, $0.state, $0.isHidden, $0.requestHeaders, $0.responseHeaders) = (200, .completed, hid, rh, sh)
      ($0.requestBody, $0.responseBody) = (rb.map(makeManagedBody), sb.map(makeManagedBody))
    }
    return id
  }
}

@Suite struct MCPCoreAndRedactorTests {
  @Test func coreAndRedactor() async throws {
    var s = mkCfg([.setRecording, .createRule], en: true, ex: [" X-C ", "x-c", ""])
    let dec = JSONDecoder(), lo = try dec.decode(MCPSettings.self, from: d(#"{"enabled":true,"writeTools":["create_rule","x",4]}"#))
    #expect(s.redaction.normalizedExtraNames() == ["x-c"])
    #expect(try dec.decode(MCPSettings.self, from: JSONEncoder().encode(s)) == s)
    #expect(lo.writeTools == [.createRule])
    let pol = MCPPolicyProvider(mkCfg()), rn = mkRun(mkStore(), FakeEnv(), pol)
    func errC(_ n: String, _ a: JV?) async throws -> String? {
      let txt = try #require(await rn.call(name: n, arguments: a, client: "c")["content"]?.a?.first?["text"]?.s)
      return try JV.parse(d(txt))["error"]?["code"]?.s
    }
    let e1 = try await errC("get_status", [1]), e2 = try await errC("x", [:])
    s.enabled = false
    pol.update(s)
    let e3 = try await errC("get_status", [:])
    pol.update(mkCfg())
    let se = MCPSession(runner: rn, app: tApp), nR = await se.handle(line: jr(#""method":"n""#))
    let bR = try JV.parse(try #require(await se.handle(line: jr(#""id":2,"method":"x""#))))
    #expect(rn.listTools().first { $0["name"] == "create_rule" }?["description"]?.s?.hasPrefix(MCPToolRunner.disabledWritePrefix) == true)
    #expect(e1 == "invalid_arguments" && e2 == "not_found" && e3 == "permission_denied")
    #expect(nR == nil && bR["error"]?["code"] == -32601)
    let on = MCPRedactor(.init(enabled: true, extraNames: ["X-S"])), R = MCPRedactor.redactedValue
    let bt: (String, String) -> String = { on.bodyText($0, contentType: $1) }
    let hdrs = [hf("Authorization", "B"), hf("X-S", "s"), hf("Location", "https://a/#?code=x"), hf("Link", "<https://a/?api_key=k>"), hf("X", "1")]
    #expect(on.headers(hdrs).map(\.value) == [R, R, "https://a/#?code=\(R)", "<https://a/?api_key=\(R)>", "1"])
    #expect(!on.url("https://a/?u=https%3A%2F%2Fb%2F%3Ftoken%3DZ").contains("Z"))
    #expect(tPl.url("https://a/?token=K") == "https://a/?token=K" && on.conditionValue(field: "requestCookie", name: "sid", value: "1") == R)
    #expect(bt(#"{"token":"t","u":"https://x/?sig=Z"}"#, "application/json") == #"{"token":"\#(R)","u":"https://x/?sig=\#(R)"}"#)
    #expect(bt("a=1&pwd=p", "application/x-www-form-urlencoded") == "a=1&pwd=\(R)")
    #expect(bt("<a href=/c?sig=B><input name=token value=V><secret>T</secret>", "text/html") == "<a href=/c?sig=\(R)><input name=token value=\(R)><secret>\(R)</secret>")
    #expect(!bt("--b\r\nContent-Disposition: form-data; name=\"pwd\"\r\n\r\nZZ\r\n--b--", "multipart/form-data; boundary=b").contains("ZZ"))
    var out = ""
    let dt = ContinuousClock().measure { out = bt(String(repeating: "<a ", count: 80_000) + "<password>ZZ</password>", "text/html") }
    #expect(!out.contains("ZZ") && dt < .seconds(5))
  }
}

@Suite struct MCPFlowToolsTests {
  @Test func flowTools() async throws {
    let now = Date(), st = mkStore()
    let q = try MCPFlowQuery.parse(["host": "a.test", "method": "post", "status": "4xx", "since": "15m", "limit": 999], now: now)
    var fl = Flow(id: 5, startedAt: now.addingTimeInterval(-60), scheme: "https", method: "POST", host: "a.test", port: 443, path: "/x?token=ZZZ")
    (fl.statusCode, fl.state) = (403, .completed)
    #expect(q.method == "POST" && q.status == .range(400...499) && q.limit == 200 && q.matches(fl, redactor: tRed))
    #expect(!MCPFlowQuery(text: "ZZZ").matches(fl, redactor: tRed) && MCPFlowQuery(text: "ZZZ").matches(fl, redactor: tPl))
    #expect(throws: MCPToolError.self) { _ = try MCPFlowQuery.parse(["status": "999"], now: now) }
    func pv(_ b: Data, _ h: [HF], _ r: MCPRedactor = tRed) async throws -> JV {
      try await MCPBodyPreview.make(body: .memory(b), store: st, headers: h, truncatedAtCapture: false, maxBytes: 1024, redactor: r)
    }
    let jP = try await pv(d(#"{"token":"S1"}"#), jH), bP = try await pv(Data([0, 1]), [hf("Content-Type", "image/png")], tPl)
    let mP = try await pv(d("--b\r\n\r\nx"), [hf("Content-Type", "multipart/form-data; boundary=b")])
    let gP = try await pv(Data(base64Encoded: "H4sIAAAAAAAC/6tWKsnPTs1TslJQ8lBS0lHKK80BsoqVagF2gO3/FgAAAA==")!, jH + [hf("Content-Encoding", "gzip")])
    #expect(jP["text"]?.s?.contains("S1") == false && MCPBodyPreview.cut("a🦊b", toBytes: 3) == ("a", true))
    #expect(bP["omitted"] == "binary" && mP["omitted"] == "withheld_by_redaction")
    #expect(gP["encoding"] == "gzip" && gP["text"]?.s?.contains("[REDACTED]") == true)
    let ctx = mkCtx(now: now), f1 = st.addF("POST", "/a", rh: jH, sh: jH, rb: d(#"{"password":"PW1"}"#), sb: d(#"{"ok":"hit"}"#))
    let fH = st.addF("/hid", sh: jH, sb: d("hit"), hid: true)
    let ts = Dictionary(uniqueKeysWithValues: MCPFlowTools.make(app: tApp, store: st, status: FakeEnv(), searchScanLimit: 10).map { ($0.definition.name, $0) })
    func go(_ n: String, _ a: JObj = [:]) async throws -> JV { try await ts[n]!.call(a, context: ctx) }
    let gs = try await go("get_status"), lf = try await go("list_flows"), sd = ts["search_flows"]!.definition
    let hit = try await go("search_flows", ["body_contains": "hit"]), miss = try await go("search_flows", ["body_contains": "PW1"])
    #expect(gs["flowCount"] == 1 && lf["flows"]?.a?.compactMap { $0["id"]?.i } == [f1])
    #expect(sd.description.contains("redaction") && sd.inputSchema["properties"]?["body_contains"]?["description"]?.s?.contains("bytes") == true)
    #expect(hit["flows"]?.a?.map { $0["id"] } == [.int(f1)] && miss["flows"]?.a?.isEmpty == true)
    for (n, a): (String, JObj) in [("get_flow", ["id": .int(fH)]), ("export_har", ["ids": [.int(f1)], "host": "x"])] {
      await #expect(throws: MCPToolError.self) { _ = try await go(n, a) }
    }
  }
}

@Suite struct MCPRuleToolsTests {
  @Test func ruleTools() async throws {
    let rs = FakeEnv(), rid = UUID(), gid = UUID(), rS = JV.string(rid.uuidString)
    let acts: [MCPRuleActionSummary] = [
      .init(type: "edit_cookies", direction: "request", isFinal: false, fields: ["operations": [["op": "set", "name": "sid", "value": "Z3"]]]),
      .init(type: "modify_url", direction: "request", isFinal: false, fields: ["mode": "regex", "find": "Z4", "replacement": "Z5"]),
    ]
    let conds: JV = ["mode": "all", "rows": [["field": "requestHeader", "name": "Authorization", "op": "equals", "value": "Z2"]]]
    rs.l = .init(revision: 7, globalSwitchOn: true, rules: [
      .init(
        id: rid, name: "https://x/?token=Z1", enabled: true, order: 0, type: "multiple", direction: nil,
        match: ["host": "a.test", "nan": .double(.nan)], summary: "2", mode: "any", actions: acts, groupID: gid, conditions: conds
      ),
    ])
    let ts = Dictionary(uniqueKeysWithValues: MCPRuleTools.make(rules: rs, recording: rs).map { ($0.definition.name, $0) })
    let w = Set(MCPWriteTool.allCases), c0 = mkCtx(w), c1 = mkCtx(w, en: true)
    func go(_ n: String, _ a: JObj = [:], _ c: MCPToolContext? = nil) async throws -> JV { try await ts[n]!.call(a, context: c ?? c0) }
    func def(_ n: String) -> MCPToolDefinition { ts[n]!.definition }
    #expect(["mode", "multiple", "actions", "group_id", "none"].allSatisfy(def("list_rules").description.contains))
    let upNeed = ["never clears", "null", "empty string", "Renaming and enabling or disabling are allowed", "unsupported_type", "contains_non_creatable_action", "modify_url, modify_query or edit_cookies"]
    #expect(upNeed.allSatisfy(def("update_rule").description.contains))
    #expect(def("create_rule").inputSchema["properties"]?["action"]?["properties"]?["operations"]?["items"]?["required"]?.a?.compactMap(\.s) == ["op"])
    let ls = try await go("list_rules"), txt = String(decoding: try ls.encoded(), as: UTF8.self)
    let crArgs: JObj = [
      "name": "R", "conditions": ["mode": "all", "rows": [["field": "host", "op": "equals", "value": "a.test"]]],
      "actions": [["type": "modify_query", "operations": [["op": "set", "name": "v", "value": "2"]]]],
    ]
    let sv = try await go("create_rule", crArgs)
    #expect(["Z1", "Z2", "Z3", "Z4", "Z5"].allSatisfy { !txt.contains($0) })
    #expect(ls["rules"]?.a?.first?["group_id"] == .string(gid.uuidString) && ls["rules"]?.a?.first?["match"]?["nan"] == 0)
    #expect(sv["enabled"] == false && rs.c == 1)
    let badCalls: [(String, JObj)] = [
      ("create_rule", ["name": "E", "match": [:], "action": ["type": "mark"], "enable": true]),
      ("create_rule", ["name": "RO", "match": [:], "action": ["type": "map_local"]]),
      ("update_rule", ["id": rS, "match": [:]]), ("set_rule_enabled", ["id": rS, "enabled": true]),
    ]
    for (n, a) in badCalls { await #expect(throws: MCPToolError.self) { _ = try await go(n, a) } }
    for (o, code) in [(MCPRuleWriteOutcome.invalid([.init(field: "actions", issue: "contains_non_creatable_action")]), "rule_invalid"), (.notFound, "not_found"), (.ruleIsEnabled, "rule_is_enabled")] {
      rs.o = o
      let e = await #expect(throws: MCPToolError.self) { _ = try await go("update_rule", ["id": rS, "name": "X"]) }
      #expect(e?.code == code && (code != "rule_invalid" || e?.message.contains("only be edited in ProxyWoman") == true))
    }
    rs.o = .saved(id: rid, enabled: true, revision: 6)
    let eR = try await go("set_rule_enabled", ["id": rS, "enabled": true], c1), rR = try await go("set_recording", ["enabled": false])
    #expect(eR["enabled"] == true && rR["recording"] == false)
  }
}
