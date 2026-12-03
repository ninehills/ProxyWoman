import FlowStore
import Foundation
@testable import MCPKit
import MCPWire
import Testing

@Suite struct MCPFlowToolsTests {
    @Test func flowQueryParsingMatchingAndRedaction() throws {
        let now = Date(timeIntervalSince1970: 1_700_001_000)
        let q = try MCPFlowQuery.parse(["host": "example.com", "method": "post", "status": "4xx", "since": "15m", "limit": 999], now: now)
        #expect(q.method == "POST" && q.status == .range(400...499) && q.limit == MCPFlowQuery.maxLimit)
        #expect(try MCPFlowQuery.parse(["status": "200-204"], now: now).status == .range(200...204))
        #expect(try MCPFlowQuery.parse(["status": 404], now: now).status == .exact(404))
        #expect(throws: MCPToolError.self) { _ = try MCPFlowQuery.parse(["status": "999"], now: now) }
        #expect(throws: MCPToolError.self) { _ = try MCPFlowQuery.parse(["since": "not-a-date"], now: now) }

        let flow = makeTestFlow(id: 5, method: "POST", host: "api.example.com", path: "/x?token=SECRET_TOK", status: 403, startedAt: now.addingTimeInterval(-60))
        let red = MCPRedactor(MCPRedactionSettings(enabled: true))
        #expect(q.matches(flow, redactor: red))
        #expect(!MCPFlowQuery(text: "SECRET_TOK").matches(flow, redactor: red))
        #expect(MCPFlowQuery(text: "SECRET_TOK").matches(flow, redactor: MCPRedactor(MCPRedactionSettings(enabled: false))))
    }

    @Test func bodyPreviewHandlesTextBinaryGzipAndRedaction() async throws {
        let store = makeTestStore(), red = MCPRedactor(MCPRedactionSettings(enabled: true)), plain = MCPRedactor(MCPRedactionSettings(enabled: false))
        let jsonBody = BodyRef.memory(Data(#"{"token":"S1","msg":"hello 世界"}"#.utf8))
        let p = try await MCPBodyPreview.make(body: jsonBody, store: store, headers: [HeaderField(name: "Content-Type", value: "application/json")], truncatedAtCapture: false, maxBytes: 1024, redactor: red)
        #expect(p["text"]?.stringValue?.contains("S1") == false && p["text"]?.stringValue?.contains("hello 世界") == true)
        let (cut, wasCut) = MCPBodyPreview.cut("a🦊b", toBytes: 3)
        #expect(cut == "a" && wasCut)

        let bin = try await MCPBodyPreview.make(body: .memory(Data([0, 1, 2])), store: store, headers: [HeaderField(name: "Content-Type", value: "image/png")], truncatedAtCapture: false, maxBytes: 1024, redactor: plain)
        #expect(bin["omitted"] == "binary")

        let gz = Data(base64Encoded: "H4sIAAAAAAAC/6tWKsnPTs1TslJQ8lBS0lHKK80BsoqVagF2gO3/FgAAAA==")!
        let gzPrev = try await MCPBodyPreview.make(body: .memory(gz), store: store, headers: [HeaderField(name: "Content-Type", value: "application/json"), HeaderField(name: "Content-Encoding", value: "gzip")], truncatedAtCapture: false, maxBytes: 1024, redactor: red)
        #expect(gzPrev["encoding"] == "gzip" && gzPrev["text"]?.stringValue?.contains("[REDACTED]") == true)

        let multi = try await MCPBodyPreview.make(body: .memory(Data("--b\r\n\r\nx".utf8)), store: store, headers: [HeaderField(name: "Content-Type", value: "multipart/form-data; boundary=b")], truncatedAtCapture: false, maxBytes: 1024, redactor: red)
        #expect(multi["omitted"] == "withheld_by_redaction")
    }

    @Test func statusListSearchGetCurlHarAndHiddenFlows() async throws {
        let store = makeTestStore(), now = Date(timeIntervalSince1970: 1_700_000_100)
        let ctx = MCPToolContext(settings: makeMCPSettings(), redactor: MCPRedactor(MCPRedactionSettings(enabled: true)), now: now)
        let f1 = store.addTestFlow(method: "POST", path: "/a?api_key=K1", status: 201, reqHeaders: [HeaderField(name: "Authorization", value: "Bearer X"), HeaderField(name: "Content-Type", value: "application/json")], resHeaders: [HeaderField(name: "Content-Type", value: "application/json")], reqBody: Data(#"{"password":"PW1","item":"alpha"}"#.utf8), resBody: Data(#"{"ok":"needle-hit"}"#.utf8), startedAt: now)
        let fHidden = store.addTestFlow(path: "/secret-hidden", resHeaders: [HeaderField(name: "Content-Type", value: "text/plain")], resBody: Data("needle-hit".utf8), startedAt: now, hidden: true)
        let fTunnel = store.addTestFlow(method: "CONNECT", path: "", status: 200, startedAt: now, state: .tunnel)

        let st = try await GetStatusTool(app: MCPAppInfo(name: "ProxyWoman", version: "1.0"), flows: store, status: StubStatus(value: MCPAppStatus(recording: true, listeningPort: 9090, rulesCount: 2, enabledRulesCount: 1, globalRulesSwitchOn: true))).call([:], context: ctx)
        #expect(st["flowCount"] == 2 && st["listeningPort"] == 9090)
        let list = try await ListFlowsTool(store: store).call([:], context: ctx)
        let listedIDs = list["flows"]?.arrayValue?.compactMap { $0["id"]?.intValue } ?? []
        #expect(listedIDs == [fTunnel, f1] && !listedIDs.contains(fHidden) && list["flows"]?.arrayValue?.last?["url"]?.stringValue?.contains("K1") == false)
        let searchTool = SearchFlowsTool(store: store, scanLimit: 10)
        #expect(searchTool.definition.description.contains("redaction") && searchTool.definition.inputSchema["properties"]?["body_contains"]?["description"]?.stringValue?.contains("bytes") == true)
        #expect(try await searchTool.call(["body_contains": "needle-hit"], context: ctx)["flows"]?.arrayValue?.map { $0["id"] } == [.int(f1)])
        #expect(try await searchTool.call(["body_contains": "PW1"], context: ctx)["flows"]?.arrayValue?.isEmpty == true)
        let detail = try await GetFlowTool(store: store).call(["id": .int(f1)], context: ctx)
        #expect(detail["untrusted"] == true && detail["response"]?["body"]?["text"]?.stringValue?.contains("needle-hit") == true && detail["request"]?["body"]?["text"]?.stringValue?.contains("PW1") == false)
        await #expect(throws: MCPToolError.self) { _ = try await GetFlowTool(store: store).call(["id": .int(fHidden)], context: ctx) }
        let cmd = try #require(try await ExportFlowCurlTool(store: store).call(["id": .int(f1)], context: ctx)["command"]?.stringValue)
        #expect(cmd.contains("curl") && !cmd.contains("Bearer X") && !cmd.contains("K1") && !cmd.contains("PW1"))
        let harTool = ExportHARTool(store: store, app: MCPAppInfo(name: "ProxyWoman", version: "1.0"))
        await #expect(throws: MCPToolError.self) { _ = try await harTool.call(["ids": [.int(f1)], "host": "example.com"], context: ctx) }
        let har = try await harTool.call(["include_bodies": true], context: ctx), harDoc = try #require(har["har"]?.stringValue)
        #expect(har["entries"] == 1 && har["bodiesIncluded"] == true && !harDoc.contains("K1") && !harDoc.contains("PW1") && !harDoc.contains("secret-hidden"))
    }
}
