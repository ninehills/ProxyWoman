import FlowStore
import Foundation
import Testing

@testable import RulesEngine

@Suite struct HTTPEditingAndResponsesTests {
    @Test func headerQueryCookieAndURLEditing() throws {
        let cache = PatternCache()
        // HeaderEdit: all 7 operations, guarded headers, case sensitivity
        let baseHeaders = [
            HeaderField(name: "X-Keep", value: "foo"),
            HeaderField(name: "X-Multi", value: "1"),
            HeaderField(name: "X-Multi", value: "2"),
            HeaderField(name: "Host", value: "api.example.com"),
        ]
        let edited = baseHeaders.applying([
            .set(name: "X-Multi", value: "solo"),
            .addIfMissing(name: "X-New", value: "hi"),
            .addIfMissing(name: "X-Keep", value: "ignored"),
            .appendToValue(name: "X-Keep", text: "-bar"),
            .findReplace(name: "X-Keep", find: "foo", replacement: "FOO", caseSensitive: true),
            .regex(name: "X-Keep", pattern: "^FOO", replacement: "pre-FOO", caseSensitive: true),
            .remove(name: "X-New"),
        ], allowance: RegexAllowance(), cache: cache)
        #expect(edited.headers.first(where: { $0.name == "X-Keep" })?.value == "pre-FOO-bar")
        #expect(edited.headers.values(for: "X-Multi") == ["solo"])
        #expect(edited.headers.values(for: "X-New").isEmpty)

        // QueryEditing: set/add/remove/appendToValue and empty-name wildcard
        let q = QueryEditing.apply([
            .set(name: "a", value: "1"),
            .add(name: "a", value: "2"),
            .appendToValue(name: "a", text: "x"),
            .remove(name: "drop"),
        ], to: "/p?drop=9&keep=ok", allowance: RegexAllowance(), cache: cache)
        #expect(q.pathAndQuery == "/p?keep=ok&a=1x&a=2x")
        let cleared = QueryEditing.apply([.remove(name: "")], to: "/p?a=1&&b=2", allowance: RegexAllowance(), cache: cache)
        #expect(cleared.pathAndQuery == "/p")

        // CookieEditing: request Cookie collapse vs response Set-Cookie attribute preservation
        let reqCookies = CookieEditing.applyToRequest([
            .set(name: "sid", value: "new"),
            .addIfMissing(name: "extra", value: "1"),
            .remove(name: "old"),
        ], headers: [HeaderField(name: "Cookie", value: "sid=old; old=x")], allowance: RegexAllowance(), cache: cache)
        #expect(reqCookies.headers.values(for: "Cookie") == ["sid=new; extra=1"])

        let resCookies = CookieEditing.applyToResponse([
            .set(name: "sid", value: "v2"),
            .appendToValue(name: "sid", text: "b"),
        ], headers: [HeaderField(name: "Set-Cookie", value: "sid=v1; Path=/; HttpOnly")], allowance: RegexAllowance(), cache: cache)
        #expect(resCookies.headers.values(for: "Set-Cookie") == ["sid=v2b; Path=/; HttpOnly"])

        // URLEditing: set, append, findReplace, regex
        let t = TestSupport.target(path: "/v1/users?x=1")
        let u1 = try URLEditing.apply(URLEditAction(mode: .findReplace, find: "/v1/", replacement: "/v2/"), to: t, allowance: RegexAllowance(), cache: cache).get()
        #expect(u1.pathAndQuery == "/v2/users?x=1")
        let u2 = try URLEditing.apply(URLEditAction(mode: .set, replacement: "http://[::1]:8080/home"), to: t, allowance: RegexAllowance(), cache: cache).get()
        #expect(u2.scheme == "http" && u2.host == "[::1]" && u2.port == 8080 && u2.pathAndQuery == "/home")

        // MarkAction, CommentAction, RewriteStatusAction
        #expect(MarkAction(background: "#FF00AA").flowMark(ruleID: UUID(), ruleName: "r")?.background == "#FF00AA")
        #expect(MarkAction.isNoColorChoice(MarkAction.unchangedColor))
        #expect(CommentAction(mode: .append, text: "b").applying(to: "a") == "a b")
        #expect(CommentAction(mode: .addIfMissing, text: "a").applying(to: nil) == "a")
        #expect(CommentAction(mode: .clear).applying(to: "x") == nil)
        #expect(RewriteStatusAction.parse("404 Not Found") == RewriteStatusAction(status: 404, reason: "Not Found"))
    }

    @Test func httpMutationValidatorRoutingAndNoCaching() throws {
        let orig = [HeaderField(name: "Host", value: "api.example.com"), HeaderField(name: "Connection", value: "X-Hop"), HeaderField(name: "X-Hop", value: "1")]
        #expect(throws: HTTPMutationError(code: .protectedHeader, field: .header(name: "Host"))) {
            try HTTPMutationValidator.validateEdits([.set(name: "Host", value: "evil.test")], originalHeaders: orig)
        }
        #expect(throws: HTTPMutationError(code: .nominatedHeader, field: .header(name: "X-Hop"))) {
            try HTTPMutationValidator.validateEdits([.remove(name: "X-Hop")], originalHeaders: orig)
        }
        let wsHeaders = [HeaderField(name: "Connection", value: "Upgrade"), HeaderField(name: "Upgrade", value: "websocket")]
        #expect(HTTPMutationValidator.isUpgradeCandidate(wsHeaders))
        #expect(throws: HTTPMutationError(code: .protectedHeader, field: .header(name: "Sec-WebSocket-Key"))) {
            try HTTPMutationValidator.validateEdits([.set(name: "Sec-WebSocket-Key", value: "x")], originalHeaders: wsHeaders)
        }

        // Normalize strips framing & integrity headers, enforces encodingChoice
        let encHead = TestSupport.responseHead(headers: [
            HeaderField(name: "Content-Encoding", value: "gzip"),
            HeaderField(name: "ETag", value: "\"1\""),
            HeaderField(name: "Content-Length", value: "10"),
        ])
        #expect(throws: HTTPMutationError(code: .encodingChoiceRequired, field: .contentEncoding)) {
            _ = try HTTPMutationValidator.normalize(head: encHead, body: HTTPBodyDescriptor(length: 5, complete: true, changed: true, encodingChoice: .unchanged))
        }
        let norm = try HTTPMutationValidator.normalize(head: encHead, body: HTTPBodyDescriptor(length: 5, complete: true, changed: true, encodingChoice: .removeEncoding))
        #expect(norm.head.headers.isEmpty)

        // Cross-origin RequestRouting strips credentials unless preserveCredentials or explicit
        let from = TestSupport.target(host: "a.example.com")
        let to = TestSupport.target(host: "b.example.com")
        let auth = HeaderField(name: "Authorization", value: "Bearer s")
        let keep = HeaderField(name: "X-Trace", value: "1")
        #expect(RequestRouting.sanitizedHeaders([auth, keep], from: from, to: to, preserveCredentials: false) == [keep])
        #expect(RequestRouting.sanitizedHeaders([auth, keep], from: from, to: to, preserveCredentials: true) == [auth, keep])

        // NoCaching
        let nc = try NoCaching.apply([HeaderField(name: "ETag", value: "1")], direction: .response, status: 200, upgradeCandidate: false)
        #expect(nc.values(for: "ETag").isEmpty && nc.values(for: "Cache-Control") == ["no-cache, no-store"])
    }

    @Test func handwrittenPresetMockExtractorAndMIMETypes() throws {
        // HandwrittenResponse: valid, warnings, forbidden header, 204 bodyNotAllowed
        let raw = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\nhello"
        let parsed = try HandwrittenResponse(text: raw).parse().get()
        #expect(parsed.response.status == 200 && parsed.response.body == Data("hello".utf8) && parsed.warnings == [.contentLengthAdded])
        #expect(parsed.response.clientHeaders.values(for: "Content-Length") == ["5"])

        let badCL = "HTTP/1.1 200 OK\r\nContent-Length: 999\r\n\r\nhi"
        let fixed = try HandwrittenResponse(text: badCL).parse().get()
        #expect(fixed.warnings == [.contentLengthCorrected] && fixed.response.headers.values(for: "Content-Length") == ["2"])

        if case .failure(.forbiddenHeader(name: "Transfer-Encoding")) = HandwrittenResponse(text: "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n").parse() {}
        else { Issue.record("expected forbiddenHeader") }
        if case .failure(.bodyNotAllowed) = HandwrittenResponse(text: "HTTP/1.1 204 No Content\r\n\r\nbody").parse() {}
        else { Issue.record("expected bodyNotAllowed") }

        // Every PresetResponse builds cleanly (with location for redirects)
        for preset in PresetResponse.Preset.allCases {
            let req = PresetResponse(preset: preset, location: PresetResponse(preset: preset).requiresLocation ? "https://example.com/" : nil)
            let gen = try req.build().get()
            #expect((200...599).contains(gen.status))
        }

        // ResponseMockExtractor & MIMETypes
        let flow = TestSupport.makeFlow(responseHeaders: [
            HeaderField(name: "Content-Type", value: "application/json"),
            HeaderField(name: "Transfer-Encoding", value: "chunked"),
        ], responseBody: Data("{}".utf8))
        let mock = try ResponseMockExtractor.extract(from: flow).get()
        #expect(mock.status == 200 && mock.size == 2 && mock.headers.map(\.name) == ["Content-Type"])

        let tunnel = TestSupport.makeFlow(method: "CONNECT", state: .tunnel)
        #expect(ResponseMockExtractor.extract(from: tunnel) == .failure(.tunnel))

        #expect(MIMETypes.contentType(forFileName: "app.JS") == "text/javascript; charset=utf-8")
        #expect(MIMETypes.contentType(forFileName: "photo.png") == "image/png")
        #expect(MIMETypes.contentType(forFileName: "unknown.xyz") == MIMETypes.fallback)
    }
}
