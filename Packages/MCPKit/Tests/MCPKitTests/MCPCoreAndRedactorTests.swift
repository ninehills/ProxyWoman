import FlowStore
import Foundation
@testable import MCPKit
import MCPWire
import Testing

struct StubStatus: MCPStatusSource {
    var value: MCPAppStatus
    func status() async -> MCPAppStatus { value }
}

actor FakeRules: MCPRulesAccess {
    var listing = MCPRuleListing(revision: 1, globalSwitchOn: true, rules: [])
    var nextCreate: MCPRuleWriteOutcome = .saved(id: UUID(), enabled: false, revision: 2)
    var nextUpdate: MCPRuleWriteOutcome = .saved(id: UUID(), enabled: false, revision: 3)
    var nextEnable: MCPRuleWriteOutcome = .saved(id: UUID(), enabled: true, revision: 4)
    var creates: [(MCPRuleSpec, Bool)] = [], updates: [(UUID, MCPRuleSpec, Bool?, Bool)] = [], enables: [(UUID, Bool)] = []
    func configure(listing: MCPRuleListing? = nil, create: MCPRuleWriteOutcome? = nil, update: MCPRuleWriteOutcome? = nil, enable: MCPRuleWriteOutcome? = nil) {
        (self.listing, self.nextCreate, self.nextUpdate, self.nextEnable) = (listing ?? self.listing, create ?? nextCreate, update ?? nextUpdate, enable ?? nextEnable)
    }
    func list(includeDisabled: Bool) async -> MCPRuleListing { listing }
    func create(_ spec: MCPRuleSpec, enable: Bool) async -> MCPRuleWriteOutcome {
        creates.append((spec, enable))
        return nextCreate
    }
    func update(id: UUID, _ spec: MCPRuleSpec, enable: Bool?, allowEnabledRule: Bool) async -> MCPRuleWriteOutcome {
        updates.append((id, spec, enable, allowEnabledRule))
        return nextUpdate
    }
    func setEnabled(id: UUID, _ enabled: Bool) async -> MCPRuleWriteOutcome {
        enables.append((id, enabled))
        return nextEnable
    }
}
actor FakeRecording: MCPRecordingControl {
    var calls: [Bool] = []
    func setRecording(_ on: Bool) async -> Bool {
        calls.append(on)
        return on
    }
}
func makeTestStore() -> FlowStore { FlowStore(bodyDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("pw-fs-\(UUID().uuidString.prefix(8))")) }
func makeMCPSettings(_ writes: Set<MCPWriteTool> = [], allowEnabling: Bool = false, redaction: Bool = true, extras: [String] = []) -> MCPSettings {
    var s = MCPSettings()
    (s.enabled, s.writeTools, s.allowEnablingRules, s.redaction) = (true, writes, allowEnabling, MCPRedactionSettings(enabled: redaction, extraNames: extras))
    return s
}
func decodeToolReply(_ reply: JSONValue) throws -> (isError: Bool, body: JSONValue) {
    (reply["isError"]?.boolValue == true, try JSONValue.parse(Data((try #require(reply["content"]?.arrayValue?.first?["text"]?.stringValue)).utf8)))
}
func makeTestFlow(id: Int = 0, method: String = "GET", host: String = "api.example.com", path: String = "/v1/items", status: Int? = 200, reqHeaders: [HeaderField] = [], resHeaders: [HeaderField] = [], reqBody: Data? = nil, resBody: Data? = nil, startedAt: Date = Date(timeIntervalSince1970: 1_700_000_000), state: FlowState = .completed) -> Flow {
    var f = Flow(id: id, startedAt: startedAt, scheme: "https", method: method, host: host, port: 443, path: path)
    (f.statusCode, f.state, f.requestHeaders, f.responseHeaders) = (status, state, reqHeaders, resHeaders)
    (f.requestBody, f.responseBody, f.bytesSent, f.bytesReceived) = (reqBody.map { .memory($0) }, resBody.map { .memory($0) }, reqBody?.count ?? 0, resBody?.count ?? 0)
    return f
}
extension FlowStore {
    @discardableResult
    func addTestFlow(method: String = "GET", host: String = "api.example.com", path: String = "/v1/items", status: Int? = 200, reqHeaders: [HeaderField] = [], resHeaders: [HeaderField] = [], reqBody: Data? = nil, resBody: Data? = nil, startedAt: Date = Date(timeIntervalSince1970: 1_700_000_000), state: FlowState = .completed, hidden: Bool = false) -> Int {
        let id = begin { Flow(id: $0, startedAt: startedAt, scheme: "https", method: method, host: host, port: 443, path: path) }
        update(id) { f in
            (f.statusCode, f.state, f.isHidden, f.requestHeaders, f.responseHeaders) = (status, state, hidden, reqHeaders, resHeaders)
            (f.requestBody, f.responseBody, f.bytesSent, f.bytesReceived) = (reqBody.map(makeManagedBody), resBody.map(makeManagedBody), reqBody?.count ?? 0, resBody?.count ?? 0)
        }
        return id
    }
}

@Suite struct MCPCoreAndRedactorTests {
    @Test func settingsAuditLogRunnerAndSession() async throws {
        var s = makeMCPSettings([.setRecording, .createRule], allowEnabling: true, extras: [" X-Custom ", "x-custom", "", String(repeating: "a", count: 65)])
        #expect(s.redaction.normalizedExtraNames() == ["x-custom"])
        #expect(try JSONDecoder().decode(MCPSettings.self, from: try JSONEncoder().encode(s)) == s)
        let lossy = try JSONDecoder().decode(MCPSettings.self, from: Data(#"{"enabled":true,"writeTools":["create_rule","future_tool",42]}"#.utf8))
        #expect(lossy.enabled && lossy.writeTools == [.createRule])
        let audit = MCPAuditLog(), stream = audit.changes()
        for i in 0..<(MCPAuditLog.capacity + 5) { audit.record(MCPAuditEntry(client: "c", tool: "t\(i)", arguments: "{}", outcome: .ok, durationMs: 1)) }
        #expect(audit.snapshot().count == MCPAuditLog.capacity && audit.snapshot().first?.tool == "t\(MCPAuditLog.capacity + 4)")
        var iter = stream.makeAsyncIterator()
        _ = await iter.next()
        audit.clear()
        #expect(audit.snapshot().isEmpty)
        let policy = MCPPolicyProvider(makeMCPSettings([]))
        let tools = MCPToolSet.make(app: MCPAppInfo(name: "ProxyWoman", version: "1.0"), store: makeTestStore(), status: StubStatus(value: MCPAppStatus(recording: true, listeningPort: 9090, rulesCount: 1, enabledRulesCount: 1, globalRulesSwitchOn: true)), rules: FakeRules(), recording: FakeRecording())
        let runner = MCPToolRunner(tools: tools, policy: policy, audit: audit), listed = runner.listTools()
        #expect(tools.count == 11 && listed.count == 11)
        let createDef = try #require(listed.first { $0["name"] == "create_rule" })
        #expect(createDef["description"]?.stringValue?.hasPrefix(MCPToolRunner.disabledWritePrefix) == true && createDef["annotations"]?["readOnlyHint"] == false)
        #expect(try decodeToolReply(await runner.call(name: "set_recording", arguments: ["enabled": false], client: "cli")).body["error"]?["code"] == "permission_denied")
        #expect(try decodeToolReply(await runner.call(name: "get_status", arguments: [1], client: nil)).body["error"]?["code"] == "invalid_arguments")
        #expect(try decodeToolReply(await runner.call(name: "nope", arguments: [:], client: nil)).body["error"]?["code"] == "not_found")
        s.enabled = false
        policy.update(s)
        #expect(try decodeToolReply(await runner.call(name: "get_status", arguments: [:], client: nil)).body["error"]?["code"] == "permission_denied")
        policy.update(makeMCPSettings([]))
        let session = MCPSession(runner: runner, app: MCPAppInfo(name: "ProxyWoman", version: "1.0"))
        func rpc(_ json: String) async throws -> JSONValue { try JSONValue.parse(try #require(await session.handle(line: Data(json.utf8)))) }
        #expect(try await rpc(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","clientInfo":{"name":"Claude\nCode","version":"2"}}}"#)["result"]?["protocolVersion"] == "2025-03-26")
        #expect(try await rpc(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#)["result"] == [:])
        #expect(await session.handle(line: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)) == nil)
        #expect(try await rpc(#"{"jsonrpc":"2.0","id":3,"method":"bogus"}"#)["error"]?["code"] == -32601)
    }

    @Test func redactorCoversHeadersURLsJSONHTMLMultipartAndLinearDoS() {
        let on = MCPRedactor(MCPRedactionSettings(enabled: true, extraNames: ["X-Secret-Tag"])), off = MCPRedactor(MCPRedactionSettings(enabled: false)), R = MCPRedactor.redactedValue
        let hdrs = on.headers([
            HeaderField(name: "Authorization", value: "Bearer abc"), HeaderField(name: "X-Secret-Tag", value: "s1"),
            HeaderField(name: "Location", value: "https://app/#/cb?code=abc&state=1"),
            HeaderField(name: "Link", value: "<https://api/next?api_key=k&p=2>; rel=\"next\""),
            HeaderField(name: "Content-Type", value: "application/json"),
        ])
        #expect(hdrs.map(\.value) == [R, R, "https://app/#/cb?code=\(R)&state=1", "<https://api/next?api_key=\(R)&p=2>; rel=\"next\"", "application/json"])
        #expect(!on.url("https://a.test/cb?next=https%3A%2F%2Fb.test%2F%3Ftoken%3DSECRET%26ok%3D1").contains("SECRET") && off.url("https://a.test/?token=KEEP") == "https://a.test/?token=KEEP")
        #expect(on.bodyText(#"{"access_token":"t1","ok":"v","url":"https://x/?sig=S1"}"#, contentType: "application/json") == #"{"access_token":"\#(R)","ok":"v","url":"https://x/?sig=\#(R)"}"#)
        #expect(on.bodyText("user=bob&password=pw", contentType: "application/x-www-form-urlencoded") == "user=bob&password=\(R)")
        #expect(on.bodyText("<a href=/cb?sig=BARE>go</a><input name=\"csrf_token\" value=\"V1\"/><token>T1</token>", contentType: "text/html") == "<a href=/cb?sig=\(R)>go</a><input name=\"csrf_token\" value=\"\(R)\"/><token>\(R)</token>")
        #expect(!on.bodyText("--b\r\nContent-Disposition: form-data; name=\"password\"\r\n\r\nmy-pw\r\n--b--", contentType: "multipart/form-data; boundary=b").contains("my-pw"))
        #expect(on.conditionValue(field: "requestCookie", name: "sid", value: "123") == R && on.conditionValue(field: "queryParam", name: "api_key", value: "k") == R)
        var out = ""
        let elapsed = ContinuousClock().measure { out = on.bodyText(String(repeating: "<a ", count: 80_000) + "<password>pw</password>", contentType: "text/html") }
        #expect(!out.contains(">pw<") && elapsed < .seconds(5))
    }
}
