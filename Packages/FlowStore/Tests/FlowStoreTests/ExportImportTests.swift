import Foundation
import Testing
@testable import ProxyWomanCore

@Suite struct ExportImportTests {
    @Test func harExportAnnotationsBoundariesAndWebSocketSummary() throws {
        let env = TestEnv()
        defer { env.cleanUp() }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        var flow = Flow(id: 1, startedAt: start, scheme: "https", method: "POST", host: "api.test", port: 8443, path: "/v1/x?k=v",
                        requestHeaders: [HeaderField(name: "Content-Type", value: "application/json"), HeaderField(name: "Cookie", value: "c=1")])
        flow.requestBody = .memory(Data("{\"a\":1}".utf8))
        flow.statusCode = 200
        flow.statusReason = "OK"
        flow.responseHeaders = [
            HeaderField(name: "Content-Type", value: "text/plain"), HeaderField(name: "Content-Encoding", value: "gzip"),
            HeaderField(name: "Set-Cookie", value: "s=2; HttpOnly")
        ]
        flow.responseBody = .memory(Data("COMPRESSED".utf8))
        flow.completedAt = start.addingTimeInterval(0.25)
        flow.state = .completed
        flow.transport = HTTPTransportMetadata(downstreamRequest: .http2, downstreamResponse: .http2, upstreamRequest: .http1_1, upstreamResponse: .http1_1, downstreamStreamID: 3, upstreamStreamID: 5)
        flow.requestTrailers = [HeaderField(name: "X-T", value: "1")]
        flow.responseTrailers = [HeaderField(name: "X-R", value: "2")]
        let ruleID = UUID()
        flow.provenance = FlowProvenance(
            source: .passive,
            ruleMatches: RuleMatchSummary(revision: 2, ruleIDs: [ruleID], total: 1, outcomes: [RuleOutcome(ruleID: ruleID, code: .applied, actionIndex: 0)]),
            generatedResponse: GeneratedResponseSource(assetID: UUID(), size: 12),
            tools: TrafficToolsProvenance(noCaching: true, networkCondition: "3G"), rulesModified: true)
        flow.ruleMark = FlowMark(background: "#00ff00", source: .rule(id: ruleID, name: "RuleA"))
        flow.manualMark = FlowMark(background: "#ff0000", foreground: "#ffffff", text: "hot", source: .manual)
        flow.comment = "note"
        flow.execute = ExecuteRecord(runID: UUID(), executedAt: start, matches: RuleMatchSummary(revision: 1, ruleIDs: [ruleID], total: 1), baseline: .init(), written: .init())
        let missing = BodyRef.file(env.dir.appendingPathComponent("gone.bin"), size: 5)
        let target = HTTPMessageTarget(scheme: "https", host: "api.test", port: 8443, method: "POST", pathAndQuery: "/v1/x?k=v")
        flow.messages[.downstreamRequest] = HTTPMessageSnapshot(
            boundary: .downstreamRequest, head: .request(target, headers: flow.requestHeaders), wireVersion: .http2,
            body: HTTPBodySlice(ref: missing, offset: 0, count: 5), bodyState: .complete, observedBytes: 5)
        flow.messages[.downstreamResponse] = HTTPMessageSnapshot(
            boundary: .downstreamResponse, head: .response(status: 200, reason: "OK", headers: flow.responseHeaders),
            wireVersion: .http2, body: HTTPBodySlice(ref: flow.responseBody!, offset: 0, count: 10), bodyState: .complete, observedBytes: 10)
        flow.executeOverlay = ExecuteOverlay(response: HTTPMessageSnapshot(boundary: .downstreamResponse, head: .response(status: 418, reason: "Tea", headers: [])))

        let connect = makeFlow(id: 2, method: "CONNECT", state: .tunnel)
        let hidden = makeFlow(id: 3, host: "hid.test", hidden: true)
        let fid = env.store.begin { _ in flow }
        let wsToken = try #require(env.store.beginWebSocket(flowID: fid, handshake: WebSocketHandshake()))
        let wsSummary = env.store.webSocketHARSummary(token: wsToken)
        let data = try HARExporter.export(
            [flow, connect, hidden], creatorName: "PW", creatorVersion: "1.0",
            webSocketSummaryForFlow: { $0.id == 1 ? wsSummary : nil }, includeHidden: false
        ) { raw, enc in enc == "gzip" ? Data("UNCOMPRESSED-BODY".utf8) : raw }
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let entries = try #require((root["log"] as? [String: Any])?["entries"] as? [[String: Any]])
        #expect(entries.count == 1)
        let e = entries[0], req = try #require(e["request"] as? [String: Any]), resp = try #require(e["response"] as? [String: Any])
        let content = try #require(resp["content"] as? [String: Any]), pw = try #require(e["_proxywoman"] as? [String: Any])
        let outcomes = try #require((pw["provenance"] as? [String: Any])?["ruleOutcomes"] as? [[String: Any]])
        #expect((req["postData"] as? [String: Any])?["comment"] as? String == "body unreadable")
        #expect(resp["status"] as? Int == 200 && content["text"] as? String == "UNCOMPRESSED-BODY" && content["compression"] as? Int == -7)
        #expect(outcomes.first?["actionIndex"] == nil && (pw["mark"] as? [String: Any])?["source"] as? String == "manual")
        #expect((pw["boundaries"] as? [String: [String: Any]])?["downstreamRequest"]?["bodyReadFailed"] as? Bool == true)
        #expect((e["_proxywomanWebSocket"] as? [String: Any])?["messagesIncluded"] as? Bool == false && e["comment"] as? String == "note")
        let withHidden = try HARExporter.export([flow, connect, hidden], creatorName: "PW", creatorVersion: "1.0", includeHidden: true)
        let hiddenEntries = ((try JSONSerialization.jsonObject(with: withHidden) as? [String: Any])?["log"] as? [String: Any])?["entries"] as? [[String: Any]]
        #expect(hiddenEntries?.count == 2)
        env.store.clear()
        #expect(env.store.webSocketHARSummary(token: wsToken) == nil)
    }

    @Test func harImportAndCurlExporter() throws {
        let env = TestEnv()
        defer { env.cleanUp() }
        var f = makeFlow(id: 1, method: "POST", host: "ex.test", port: 8443, path: "/p?q=1",
                         headers: [HeaderField(name: "Content-Type", value: "application/json")],
                         reqBody: .memory(Data("{\"k\":1}".utf8)), respBody: .memory(Data("ok".utf8)))
        f.comment = "saved"
        let parsed = try HARImporter.parse(try HARExporter.export([f], creatorName: "T", creatorVersion: "1"))
        #expect(HARImporter.add(parsed, to: env.store) == 1)
        let back = try #require(env.store.allFlows().first)
        #expect(try back.method == "POST" && back.port == 8443 && back.comment == "saved" && back.requestBody?.load() == Data("{\"k\":1}".utf8))

        let png = Data([0x89, 0x50, 0x4E, 0x47])
        let dt = """
        {"log":{"version":"1.2","entries":[
          {"startedDateTime":"2026-10-29T10:00:00Z","time":10,"request":{"method":"get","url":"http://e.com/i.png","headers":[{"name":":authority","value":"e.com"},{"name":"Accept","value":"*/*"}]},"response":{"status":200,"statusText":"","headers":[{"name":"Content-Encoding","value":"gzip"},{"name":"Content-Type","value":"image/png"}],"content":{"text":"\(png.base64EncodedString())","encoding":"base64"}}},
          {"startedDateTime":"2026-10-29T10:00:01Z","request":{"method":"GET","url":"wss://e.com/ws","headers":[]}},
          {"startedDateTime":"2026-10-29T10:00:02Z","request":{"method":"GET","url":"https://e.com/fail","headers":[]},"response":{"status":0,"headers":[]}}
        ]}}
        """
        let dtEntries = try HARImporter.parse(Data(dt.utf8))
        #expect(dtEntries.count == 2 && dtEntries[0].responseBody == png && dtEntries[0].requestHeaders.map(\.name) == ["Accept"] && dtEntries[1].statusCode == nil)
        #expect(throws: HARImporter.ImportError.self) { _ = try HARImporter.parse(Data("{}".utf8)) }

        var get = makeFlow(scheme: "http", method: "GET", host: "a.test", port: 80, path: "/p'1",
                           headers: [HeaderField(name: "Host", value: "a.test"), HeaderField(name: "X-Q", value: "a'b"), HeaderField(name: "Content-Length", value: "0")])
        let cmdGet = CurlExporter.command(for: get)
        #expect(cmdGet.contains("curl 'http://a.test/p'\\''1'") && !cmdGet.contains("Host:") && !cmdGet.contains("Content-Length"))
        #expect(CurlExporter.command(for: get, options: CurlOptions(proxy: "http://127.0.0.1:8888", preserveOriginalHeaders: true)).contains("Content-Length"))
        get.requestBody = .memory(Data("abc".utf8))
        #expect(CurlExporter.command(for: get).contains("-X GET") && CurlExporter.command(for: get).contains("--data-binary 'abc'"))
        get.requestBody = .memory(Data([0xFF, 0xFE]))
        let binCmd = CurlExporter.command(for: get, options: CurlOptions(proxy: "http://p:80"))
        #expect(!binCmd.contains("-X GET") && binCmd.contains("--proxy 'http://p:80'") && binCmd.contains("# request body omitted: binary"))
        #expect(CurlExporter.command(for: makeFlow(method: "HEAD")).contains(" -I "))

        let target = HTTPMessageTarget(scheme: "https", host: "b.test", port: 443, method: "POST", pathAndQuery: "/up")
        var withSnap = makeFlow(method: "POST")
        withSnap.messages[.upstreamRequest] = HTTPMessageSnapshot(boundary: .upstreamRequest, head: .request(target, headers: []), bodyState: .truncated, observedBytes: 10)
        #expect(CurlExporter.command(for: withSnap, boundary: .upstreamRequest)?.contains("# request body omitted: incomplete") == true)
        #expect(CurlExporter.command(for: withSnap, boundary: .downstreamRequest) == nil)
    }
}
