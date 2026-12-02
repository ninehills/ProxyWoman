import FlowStore
import Foundation
import Testing
@testable import ProxyCore
import RulesEngine

/// Rules 2.0 phase R5, end to end over real sockets: the new header edit methods change what the
/// origin and the client actually receive.
@Suite(.serialized, .timeLimit(.minutes(3)), .productionChinese) struct RuleHeaderBodyEditsIntegrationTests {
    private static func rule(_ name: String, _ port: Int, _ kind: ActionKind) -> Rule {
        Rule(
            name: name, conditions: ConditionGroup(rows: [ConditionRow(field: .port, op: .equals, value: String(port))]),
            actions: [RuleAction(kind)])
    }

    private static func fetch(_ fx: ProxyFixture, target: String, authority: String, headers: String = "") async throws -> String {
        let client = try await RawClient.connect(port: fx.proxyPort)
        do {
            try await client.send("GET http://\(authority)\(target) HTTP/1.1\r\nHost: \(authority)\r\n\(headers)Connection: close\r\n\r\n")
            try await client.waitUntilClosed()
            let text = String(decoding: client.remainingBytes(), as: UTF8.self)
            try await client.close()
            return text
        } catch { try? await client.close(); throw error }
    }

    @Test func headerFindReplaceReachesTheOrigin() async throws {
        let a = try await HTTP2TestOrigin.start(protocols: [], plaintext: true)
        do {
            let edits: [HeaderEdit] = [
                .findReplace(name: "X-Token", find: "SECRET", replacement: "masked", caseSensitive: false),
                .addIfMissing(name: "X-Added", value: "1"),
                .appendToValue(name: "X-Tail", text: "-end"),
            ]
            let rules = TestRules.provider([Self.rule("header", a.port, .editHeaders(direction: .request, operations: edits))])
            try await ProxyFixture.run(rules: rules) { fx in
                _ = try await Self.fetch(
                    fx, target: "/h", authority: "127.0.0.1:\(a.port)", headers: "X-Token: a-secret-b\r\nX-Tail: t\r\n")
                let seen = try #require(a.counts.requestHeaders.first)
                #expect(seen["x-token"] == ["a-masked-b"])
                #expect(seen["x-added"] == ["1"])
                #expect(seen["x-tail"] == ["t-end"])
                let flow = try await waitForFlow(fx.store) { $0.state == .completed }
                #expect(flow.provenance.ruleMatches?.outcomes.map(\.code) == [.applied])
            }
            try await a.stop()
        } catch { try? await a.stop(); throw error }
    }

    @Test func responseAppendToValueReachesTheClient() async throws {
        // The origin sets `a=1` and `b=2` (the fixture's default response).
        let a = try await HTTP2TestOrigin.start(protocols: [], plaintext: true)
        do {
            let edit = HeaderEdit.appendToValue(name: "Set-Cookie", text: "; Path=/x")
            let rules = TestRules.provider([Self.rule("append", a.port, .editHeaders(direction: .response, operations: [edit]))])
            try await ProxyFixture.run(rules: rules) { fx in
                let text = try await Self.fetch(fx, target: "/c", authority: "127.0.0.1:\(a.port)")
                let head = String(text.components(separatedBy: "\r\n\r\n")[0])
                let cookies = head.components(separatedBy: "\r\n").filter { $0.lowercased().hasPrefix("set-cookie:") }
                    .map { $0.drop { $0 != ":" }.dropFirst().trimmingCharacters(in: .whitespaces) }
                #expect(cookies == ["a=1; Path=/x", "b=2; Path=/x"], "\(head)")
            }
            try await a.stop()
        } catch { try? await a.stop(); throw error }
    }

    @Test func noMatchIsRecordedAndTrafficIsUntouched() async throws {
        let a = try await HTTP2TestOrigin.start(protocols: [], plaintext: true)
        do {
            let edit = HeaderEdit.regex(name: "X-Missing", pattern: "a", replacement: "b", caseSensitive: true)
            let rules = TestRules.provider([Self.rule("none", a.port, .editHeaders(direction: .request, operations: [edit]))])
            try await ProxyFixture.run(rules: rules) { fx in
                _ = try await Self.fetch(fx, target: "/n", authority: "127.0.0.1:\(a.port)", headers: "X-Keep: 1\r\n")
                #expect(a.counts.requestHeaders.first?["x-keep"] == ["1"])
                let flow = try await waitForFlow(fx.store) { $0.state == .completed }
                #expect(flow.provenance.ruleMatches?.outcomes.map(\.code) == [.editNoMatch])
            }
            try await a.stop()
        } catch { try? await a.stop(); throw error }
    }

    // MARK: body set-value and clear

    private static func bodyRule(_ name: String, _ port: Int, _ direction: HTTPMessageDirection, _ operation: BodyRewriteOperation, _ text: String) -> Rule {
        rule(name, port, .rewriteBody(direction: direction, BodyRewriteAction(find: "", replacement: text, operation: operation)))
    }

    @Test func bodySetValueReplacesTheRequestBody() async throws {
        let limits = RulesLimits(minimumFreeDiskBytes: 0)
        let runtime = BreakpointBodyRuntime(budgets: OwnedFileBudgets(limits: limits), limits: limits)
        let set = Rule(
            name: "set", conditions: ConditionGroup(),
            actions: [RuleAction(.rewriteBody(direction: .request, BodyRewriteAction(find: "", replacement: "replaced body", operation: .setValue)))])
        try await ProxyFixture.run(rules: TestRules.provider([set]), bodyRuntime: runtime) { fx in
            let authority = "127.0.0.1:\(fx.origin.port)"
            let client = try await RawClient.connect(port: fx.proxyPort)
            try await client.send(
                "POST http://\(authority)/b HTTP/1.1\r\nHost: \(authority)\r\nContent-Type: text/plain\r\nContent-Length: 3\r\nConnection: close\r\n\r\nold")
            try await client.waitUntilClosed()
            try await client.close()
            let received = try #require(fx.origin.receivedRequests.last)
            #expect(received.body == Array("replaced body".utf8))
            #expect(received.head.headers.first(name: "content-length") == "13")
            let flow = try await waitForFlow(fx.store) { $0.state == .completed }
            #expect(try flow.messages[.downstreamRequest]?.body?.load() == Data("old".utf8))
            #expect(try flow.messages[.upstreamRequest]?.body?.load() == Data("replaced body".utf8))
            #expect(flow.provenance.ruleMatches?.outcomes.map(\.code) == [.applied])
        }
    }

    @Test func bodyClearEmptiesTheResponseBody() async throws {
        let limits = RulesLimits(minimumFreeDiskBytes: 0)
        let runtime = BreakpointBodyRuntime(budgets: OwnedFileBudgets(limits: limits), limits: limits)
        try await withScriptedOrigin { origin in
            origin.route("/c", [.send(Array("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5\r\n\r\nhello".utf8))])
            let rules = TestRules.provider([Self.bodyRule("clear", origin.port, .response, .clear, "")])
            try await ProxyFixture.run(rules: rules, bodyRuntime: runtime) { fx in
                let text = try await Self.fetch(fx, target: "/c", authority: "127.0.0.1:\(origin.port)")
                let parts = text.components(separatedBy: "\r\n\r\n")
                #expect(parts.count == 2 && parts[1].isEmpty, "\(text)")
                #expect(parts[0].lowercased().contains("content-length: 0"), "\(text)")
                let flow = try await waitForFlow(fx.store) { $0.state == .completed }
                #expect(flow.provenance.ruleMatches?.outcomes.map(\.code) == [.applied])
            }
        }
    }

    // MARK: SSE stream replacement

    private static func chunk(_ text: String) -> [UInt8] {
        Array("\(String(text.utf8.count, radix: 16))\r\n\(text)\r\n".utf8)
    }

    @Test func streamReplaceBlocksUntilSSECompletesThenRewritesJSONFieldAcrossFrames() async throws {
        let limits = RulesLimits(minimumFreeDiskBytes: 0)
        let runtime = BreakpointBodyRuntime(budgets: OwnedFileBudgets(limits: limits), limits: limits)
        try await withScriptedOrigin { origin in
            let release = origin.makePromise()
            let head = Array("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nCache-Control: no-cache\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
            // `"severity":` ends frame 1 and `3` arrives in frame 2.
            let part1 = #"data: {"response":{"candidates":[{"content":{"role":"model","parts":[{"text":"{\"severity\":"}]}}],"responseId":"id-1"},"traceId":"t-1"}"# + "\n\n"
            let part2 = #"data: {"response":{"candidates":[{"content":{"role":"model","parts":[{"text":" 3,\"confidence\":10}"}]}}],"responseId":"id-1"},"traceId":"t-1"}"# + "\n\ndata: [DONE]\n\n"
            origin.route("/sse", [
                .send(head),
                .send(Self.chunk(part1)),
                .wait(release.futureResult),
                .send(Self.chunk(part2)),
                .send(Array("0\r\n\r\n".utf8)),
                .close,
            ])
            let action = BodyRewriteAction(
                find: #""severity":\s*\d+"#, replacement: #""severity": 0"#, syntax: .regex,
                operation: .streamReplace, streamJSONPath: "response.candidates[].content.parts[].text")
            let rules = TestRules.provider([Self.rule("sse-replace", origin.port, .rewriteBody(direction: .response, action))])
            try await ProxyFixture.run(rules: rules, bodyRuntime: runtime) { fx in
                let authority = "127.0.0.1:\(origin.port)"
                let client = try await RawClient.connect(port: fx.proxyPort)
                do {
                    try await client.send("GET http://\(authority)/sse HTTP/1.1\r\nHost: \(authority)\r\nConnection: close\r\n\r\n")
                    let deadline = ContinuousClock.now + .seconds(5)
                    while origin.requests.isEmpty, ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    #expect(!origin.requests.isEmpty)
                    try await Task.sleep(for: .milliseconds(80))
                    #expect(client.remainingBytes().isEmpty, "streamReplace must block until SSE finishes")

                    release.succeed(())
                    try await client.waitUntilClosed()
                    let text = String(decoding: client.remainingBytes(), as: UTF8.self)
                    try await client.close()

                    let parts = text.components(separatedBy: "\r\n\r\n")
                    #expect(parts.count >= 2, "\(text)")
                    let responseHead = parts[0]
                    let responseBody = parts.dropFirst().joined(separator: "\r\n\r\n")
                    let expectedBody =
                        #"data: {"response":{"candidates":[{"content":{"role":"model","parts":[{"text":"{\"severity\": 0"}]}}],"responseId":"id-1"},"traceId":"t-1"}"# + "\n\n"
                        + #"data: {"response":{"candidates":[{"content":{"role":"model","parts":[{"text":",\"confidence\":10}"}]}}],"responseId":"id-1"},"traceId":"t-1"}"# + "\n\ndata: [DONE]\n\n"
                    #expect(responseHead.lowercased().contains("content-type: text/event-stream; charset=utf-8"), "\(responseHead)")
                    #expect(responseHead.lowercased().contains("content-length: \(expectedBody.utf8.count)"), "\(responseHead)")
                    #expect(responseBody == expectedBody)

                    let flow = try await waitForFlow(fx.store) { $0.state == .completed }
                    #expect(try flow.messages[.upstreamResponse]?.body?.load() == Data((part1 + part2).utf8))
                    #expect(try flow.messages[.downstreamResponse]?.body?.load() == Data(expectedBody.utf8))
                    #expect(flow.provenance.ruleMatches?.outcomes.map(\.code) == [.applied])
                } catch {
                    release.succeed(())
                    try? await client.close()
                    throw error
                }
            }
        }
    }

    @Test func ordinaryBodyRewriteStillSkipsSSEWhileStreamReplaceApplies() async throws {
        let limits = RulesLimits(minimumFreeDiskBytes: 0)
        let runtime = BreakpointBodyRuntime(budgets: OwnedFileBudgets(limits: limits), limits: limits)
        try await withScriptedOrigin { origin in
            let sse = #"data: {"delta":{"text":"alp"}}"# + "\n\n" + #"data: {"delta":{"text":"ha-beta"}}"# + "\n\n"
            origin.route("/sse-close", [
                .send(Array("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n\(sse)".utf8)),
                .close,
            ])
            let ordinary = Self.rule(
                "ordinary", origin.port,
                .rewriteBody(direction: .response, BodyRewriteAction(find: "alp", replacement: "WRONG", syntax: .regex)))
            let stream = Self.rule(
                "stream", origin.port,
                .rewriteBody(
                    direction: .response,
                    BodyRewriteAction(
                        find: "alpha-beta", replacement: "merged", syntax: .regex,
                        operation: .streamReplace, streamJSONPath: "delta.text")))
            let rules = TestRules.provider([ordinary, stream])
            try await ProxyFixture.run(rules: rules, bodyRuntime: runtime) { fx in
                let text = try await Self.fetch(fx, target: "/sse-close", authority: "127.0.0.1:\(origin.port)")
                let parts = text.components(separatedBy: "\r\n\r\n")
                let body = parts.dropFirst().joined(separator: "\r\n\r\n")
                #expect(body == #"data: {"delta":{"text":"merged"}}"# + "\n\n" + #"data: {"delta":{"text":""}}"# + "\n\n", "\(text)")
                let flow = try await waitForFlow(fx.store) { $0.state == .completed }
                #expect(flow.provenance.ruleMatches?.outcomes.map(\.code) == [.bodySkippedNotText, .applied])
            }
        }
    }

    @Test func streamReplaceNoMatchForwardsOriginalSSE() async throws {
        let limits = RulesLimits(minimumFreeDiskBytes: 0)
        let runtime = BreakpointBodyRuntime(budgets: OwnedFileBudgets(limits: limits), limits: limits)
        try await withScriptedOrigin { origin in
            let sse = #"data: {"delta":{"text":"untouched"}}"# + "\n\n"
            origin.route("/sse-nomatch", [
                .send(Array("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)),
                .send(Self.chunk(sse)),
                .send(Array("0\r\n\r\n".utf8)),
                .close,
            ])
            let action = BodyRewriteAction(
                find: "does-not-exist", replacement: "x", syntax: .regex,
                operation: .streamReplace, streamJSONPath: "delta.text")
            let rules = TestRules.provider([Self.rule("nomatch", origin.port, .rewriteBody(direction: .response, action))])
            try await ProxyFixture.run(rules: rules, bodyRuntime: runtime) { fx in
                let text = try await Self.fetch(fx, target: "/sse-nomatch", authority: "127.0.0.1:\(origin.port)")
                #expect(text.contains(sse), "\(text)")
                let flow = try await waitForFlow(fx.store) { $0.state == .completed }
                #expect(flow.provenance.ruleMatches?.outcomes.map(\.code) == [.bodyNoMatch])
            }
        }
    }
}
