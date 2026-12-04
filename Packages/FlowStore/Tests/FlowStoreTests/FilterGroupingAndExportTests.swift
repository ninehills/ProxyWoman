import Foundation
import Testing
@testable import ProxyWomanCore

@Suite struct FilterGroupingAndExportTests {
  @Test func filterGroupingAndParsing() {
    for (m, e) in [("a/b+json;c=1", .json), ("text/html", .html), ("application/graphql", .graphql), (nil, .other)] as [(String?, ContentKind)] { #expect(ContentKind.classify(contentType: m) == e) }
    let fp: ((inout Flow) -> Void) -> FlowProtocol = { .of(mk(1, "GET", "a.t", $0)) }
    #expect(StatusClass.of(mk { $0.statusCode = 204 }) == .success && StatusClass.of(mk { ($0.statusCode, $0.state) = (nil, .failed("x")) }) == .failed)
    #expect(fp { $0.scheme = "http" } == .http && fp { $0.requestHeaders = [h("Connection", "Upgrade"), h("Upgrade", "WebSocket")] } == .websocket)
    #expect(fp { $0.requestHeaders = [h("Upgrade", "webſocket"), h("Connection", "upgrade")] } == .https && FlowProtocol.of(mk(), webSocketSummary: .init(handshake: .init())) == .websocket)
    let f = mk(7, "POST") {
      ($0.responseHeaders, $0.ruleMark, $0.provenance.rulesModified, $0.comment, $0.client) = (
        [h("Content-Type", "application/graphql-response+json")], .init(background: "#00ff00", source: .manual), true, "T", .init(pid: 9, name: "c"))
    }
    let flt = FlowFilter(
      text: "A.T", commentContains: " t ", methods: ["POST"], contentKinds: [.graphql],
      scope: .appHost(app: "c", host: "a.t"), hasMark: true, rulesModified: true, ids: [7])
    let hid = mk(8, "CONNECT") { $0.isHidden = true }
    #expect(flt.matches(f) && FlowFilter(source: .hidden).matches(hid) && FlowFilter(source: .marked).matches(f))
    #expect(FlowFilter(includeHidden: true, source: .undecrypted).matches(hid) && FlowGrouping.unknownApp == "未知")
    var st = FlowListState(), a = mk(2) { $0.client = .init(pid: 1, name: "S") }, mp = MessageParsing.self
    st.apply(.init(cleared: false, upserted: [a, mk(1, "GET", "b.t"), hid]))
    st.setFilter(.init(scope: .appHost(app: "S", host: "a.t")))
    #expect(st.visible.map(\.id) == [2] && st.appGroups.map(\.name) == ["S", "未知"] && st.hostGroups(ofApp: "S").map(\.name) == ["a.t"])
    a.isHidden = true
    st.apply(.init(cleared: false, upserted: [a]))
    #expect(st.filter.scope == .all && st.visible.map(\.id) == [1] && mp.queryItems(path: "?a=1+2&b=%2F").map(\.value) == ["1 2", "/"])
    #expect(mp.requestCookies([h("Cookie", "a=1=2; b=3")]).map(\.value) == ["1=2", "3"] && mp.responseCookies([h("Set-Cookie", "s=a; HttpOnly")]).first?.attributes == ["HttpOnly"])
  }

  @Test func harAndCurl() throws {
    let e = Env(), s = e.s, u = UUID()
    let fl = mk(1, "POST") {
      $0.manualMark = .init(background: "#ff0000", source: .manual)
      $0.provenance = .init(ruleMatches: .init(revision: 1, ruleIDs: [u], total: 1, outcomes: [.init(ruleID: u, code: .applied, actionIndex: 0)]), rulesModified: true)
      $0.messages = [.downstreamRequest: rq(.downstreamRequest, .file(e.f("no"), size: 5)), .downstreamResponse: rs(200, [h("Content-Encoding", "gzip")], .memory(d("Z")))]
    }
    let fs = [fl, mk(2, "CONNECT") { $0.state = .tunnel }, mk(3) { $0.isHidden = true }], fid = s.begin { _ in fl }
    let wt = try #require(s.beginWebSocket(flowID: fid, handshake: WSHS())), ws = s.webSocketHARSummary(token: wt)
    let raw = try HARExporter.export(fs, creatorName: "P", creatorVersion: "1", webSocketSummaryForFlow: { _ in ws }) { $1 == "gzip" ? d("OK") : $0 }
    let es = try #require(jp(try jo(raw), "log.entries") as? [[String: Any]]), e0 = try #require(es.first), pw = e0["_proxywoman"]
    #expect(es.count == 1 && js(e0, "request.postData.comment") == "body unreadable" && js(e0, "response.content.text") == "OK" && js(pw, "mark.source") == "manual")
    #expect((jp(pw, "provenance.ruleOutcomes") as? [[String: Any]])?.first?["actionIndex"] == nil)
    #expect(jp(pw, "boundaries.downstreamRequest.bodyReadFailed") as? Bool == true)
    #expect(jp(e0, "_proxywomanWebSocket.messagesIncluded") as? Bool == false)
    s.clear()
    let hp = HARImporter.parse
    #expect(try HARImporter.add(hp(raw), to: s) == 1 && s.webSocketHARSummary(token: wt) == nil)
    let dt = #"{"log":{"entries":[{"startedDateTime":"0","request":{"method":"get","url":"http://e/","headers":[{"name":":a","value":""},{"name":"A","value":"1"}]},"#
      + #""response":{"status":200,"headers":[],"content":{"text":"AQID","encoding":"base64"}}},{"startedDateTime":"0","request":{"method":"GET","url":"wss://e/","headers":[]}}]}}"#
    let dte = try hp(d(dt))
    #expect(try s.allFlows().first?.responseBody?.load() == d("OK") && dte.count == 1 && dte[0].responseBody == Data([1, 2, 3]) && dte[0].requestHeaders.map(\.name) == ["A"])
    #expect(throws: HARImporter.ImportError.self) { _ = try hp(d("{}")) }
    var g = mk { ($0.scheme, $0.port, $0.path, $0.requestHeaders) = ("http", 80, "/p'1", [h("Host", "a.t"), h("Content-Length", "0")]) }
    let ce = CurlExporter.self, c = { ce.command(for: $0) }, c0 = c(g), c1 = ce.command(for: g, options: .init(proxy: "http://p:8", preserveOriginalHeaders: true))
    g.requestBody = .memory(d("a"))
    let cb = c(g)
    g.requestBody = .memory(Data([255, 254]))
    let w2 = mk(1, "POST") { $0.messages[.upstreamRequest] = rq(.upstreamRequest, nil, .truncated) }, cb2 = { ce.command(for: w2, boundary: $0) }
    #expect(c0.contains("curl 'http://a.t/p'\\''1'") && !c0.contains("Host:") && c1.contains("Content-Length") && c1.contains("--proxy 'http://p:8'"))
    #expect(cb.contains("-X GET") && cb.contains("--data-binary 'a'") && c(g).contains("binary") && c(mk(1, "HEAD")).contains(" -I "))
    #expect(cb2(.upstreamRequest)?.contains("incomplete") == true && cb2(.downstreamRequest) == nil)
  }
}
