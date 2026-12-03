import Foundation
import Testing
@testable import ProxyWomanCore

@Suite struct FilterGroupingAndParsingTests {
    @Test(arguments: [
        ("application/json; charset=utf-8" as String?, ContentKind.json), ("application/problem+json", .json),
        ("text/html", .html), ("application/xhtml+xml", .html), ("application/atom+xml", .xml),
        ("text/javascript", .javascript), ("text/css", .css), ("application/x-www-form-urlencoded", .form),
        ("multipart/form-data; boundary=x", .form), ("application/graphql", .graphql),
        ("image/png", .image), ("font/woff2", .font), ("application/x-font-ttf", .font),
        ("video/mp4", .media), ("text/plain", .text), ("application/octet-stream", .other), (nil, .other)
    ])
    func classifyContentKind(mime: String?, expected: ContentKind) {
        #expect(ContentKind.classify(contentType: mime) == expected)
    }

    @Test(arguments: [
        (101 as Int?, FlowState.completed, StatusClass.informational as StatusClass?), (204, .completed, .success),
        (302, .completed, .redirect), (404, .completed, .clientError), (503, .completed, .serverError),
        (nil, .failed("boom"), .failed), (nil, .inProgress, nil)
    ])
    func statusClassClassification(code: Int?, state: FlowState, expected: StatusClass?) {
        #expect(StatusClass.of(makeFlow(status: code, state: state)) == expected)
    }

    @Test func protocolsFiltersAndSources() {
        #expect(FlowProtocol.allCases == [.http, .https, .websocket])
        #expect(FlowProtocol.of(makeFlow(scheme: "http", port: 80)) == .http)
        #expect(FlowProtocol.of(makeFlow(scheme: "http", method: "CONNECT", port: 443)) == .https)
        let ws = makeFlow(headers: [HeaderField(name: "Connection", value: "keep-alive, Upgrade"), HeaderField(name: "Upgrade", value: "WebSocket")])
        let nonASCII = makeFlow(headers: [HeaderField(name: "Upgrade", value: "webſocket"), HeaderField(name: "Connection", value: "upgrade")])
        #expect(FlowProtocol.of(ws) == .websocket && FlowProtocol.of(nonASCII) == .https)
        #expect(FlowProtocol.of(makeFlow(), webSocketSummary: WebSocketSummary(handshake: .init())) == .websocket)

        var f = makeFlow(id: 7, method: "POST", host: "api.test", path: "/v1/graphql?op=1",
                         headers: [HeaderField(name: "Content-Type", value: "application/x-www-form-urlencoded")])
        f.responseHeaders = [HeaderField(name: "Content-Type", value: "application/graphql-response+json")]
        f.ruleMark = FlowMark(background: "#00ff00", source: .manual)
        f.provenance.rulesModified = true
        f.comment = "Check Token"
        f.client = ClientApp(pid: 9, name: "curl")

        var filter = FlowFilter()
        filter.text = "API.TEST"
        filter.methods = ["POST"]
        filter.statusClasses = [.success]
        filter.protocols = [.https]
        filter.contentKinds = [.graphql]
        filter.hasMark = true
        filter.rulesModified = true
        filter.commentContains = " token "
        filter.ids = [7]
        filter.scope = .appHost(app: "curl", host: "api.test")
        #expect(filter.matches(f))
        for kind in [ContentKind.form, .json] {
            filter.contentKinds = [kind]
            #expect(filter.matches(f))
        }
        filter.ids = []
        #expect(!filter.matches(f))
        let hidden = makeFlow(id: 8, method: "CONNECT", hidden: true)
        #expect(!FlowFilter().matches(hidden))
        var sf = FlowFilter()
        sf.source = .hidden
        #expect(sf.matches(hidden) && !sf.matches(f))
        sf.source = .marked
        #expect(sf.matches(f) && !sf.matches(hidden))
        sf.source = .undecrypted
        sf.includeHidden = true
        #expect(sf.matches(hidden) && !sf.matches(f))
    }

    @Test func collectionGroupingListStateAndParsing() {
        #expect(FlowGrouping.unknownApp == "未知")
        var state = FlowListState()
        var a = makeFlow(id: 2, host: "a.test")
        a.client = ClientApp(pid: 1, name: "Safari")
        var b = makeFlow(id: 1, host: "b.test")
        let h = makeFlow(id: 3, host: "h.test", hidden: true)
        state.apply(FlowChange(cleared: false, upserted: [a, b, h]))
        #expect(state.collection.flows.map(\.id) == [1, 2, 3] && state.visible.map(\.id) == [1, 2] && state.hiddenCount == 1)
        #expect(state.hostGroups == [GroupCount(name: "a.test", count: 1), GroupCount(name: "b.test", count: 1)])
        #expect(state.appGroups == [GroupCount(name: "Safari", count: 1), GroupCount(name: "未知", count: 1)])
        #expect(state.hostGroups(ofApp: "Safari") == [GroupCount(name: "a.test", count: 1)])

        var scoped = FlowFilter()
        scoped.scope = .appHost(app: "Safari", host: "a.test")
        state.setFilter(scoped)
        #expect(state.visible.map(\.id) == [2])
        a.isHidden = true
        state.apply(FlowChange(cleared: false, upserted: [a]))
        #expect(state.filter.scope == .all && state.hiddenCount == 2 && state.visible.map(\.id) == [1])
        var inc = FlowFilter()
        inc.includeHidden = true
        state.setFilter(inc)
        #expect(state.visible.map(\.id) == [1, 2, 3])
        state.apply(FlowChange(cleared: false, removed: [1, 3, 999], upserted: []))
        #expect(state.collection.flows.map(\.id) == [2] && state.hiddenCount == 1)
        b.client = ClientApp(pid: 2, name: "curl")
        state.apply(FlowChange(cleared: true, upserted: [b]))
        #expect(state.visible.map(\.id) == [1] && state.hiddenCount == 0 && state.collection.flow(id: 1) == b)

        #expect(MessageParsing.queryItems(path: "/p?a=1+2&b=x%2Fy&flag#frag") == [
            NameValue(name: "a", value: "1 2"), NameValue(name: "b", value: "x/y"), NameValue(name: "flag", value: "")
        ] && MessageParsing.queryItems(path: "/none").isEmpty)
        #expect(MessageParsing.requestCookies([HeaderField(name: "Cookie", value: "a=1=2; b=3")]) == [NameValue(name: "a", value: "1=2"), NameValue(name: "b", value: "3")])
        #expect(MessageParsing.responseCookies([HeaderField(name: "Set-Cookie", value: "sid=abc; Path=/; HttpOnly; ")]) == [ResponseCookie(name: "sid", value: "abc", attributes: ["Path=/", "HttpOnly"])])
    }
}
