import FlowStore
import Foundation
import Testing

@testable import RulesEngine

@Suite("BodyRewriteOperation")
struct BodyRewriteOperationTests {
    private let r1 = UUID(), r2 = UUID()

    private func step(_ id: UUID, _ action: BodyRewriteAction) -> BodyRewriteStep { BodyRewriteStep(ruleID: id, action: action) }
    private func set(_ text: String) -> BodyRewriteAction { BodyRewriteAction(find: "", replacement: text, operation: .setValue) }
    private var clear: BodyRewriteAction { BodyRewriteAction(find: "", replacement: "", operation: .clear) }
    private func replace(_ find: String, _ with: String) -> BodyRewriteAction { BodyRewriteAction(find: find, replacement: with) }

    private func apply(
        _ steps: [BodyRewriteStep], _ body: Data, type: String? = "text/plain", encoding: String? = nil,
        limits: RulesLimits = RulesLimits()
    ) async throws -> BodyRewriteResult {
        try await BodyRewriter.apply(
            steps: steps, to: body, contentType: type, contentEncoding: encoding, limits: limits, cache: PatternCache())
    }

    private func rewritten(_ result: BodyRewriteResult) -> (String, [RuleOutcome])? {
        guard case .rewritten(let data, let outcomes) = result else { return nil }
        return (String(decoding: data, as: UTF8.self), outcomes)
    }

    private func outcome(_ id: UUID, _ code: RuleOutcomeCode) -> RuleOutcome { RuleOutcome(ruleID: id, code: code) }

    @Test func defaultOperationIsNotEncoded() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = String(decoding: try encoder.encode(BodyRewriteAction(find: "a", replacement: "b")), as: UTF8.self)
        #expect(json == #"{"caseSensitive":true,"find":"a","replacement":"b","scope":"all","syntax":"text"}"#)
        let set = String(decoding: try encoder.encode(self.set("x")), as: UTF8.self)
        #expect(set.contains(#""operation":"setValue""#))
    }

    @Test func missingOperationDecodesAsFindReplace() throws {
        let json = #"{"caseSensitive":true,"find":"a","replacement":"b","scope":"all","syntax":"text"}"#
        let decoded = try JSONDecoder().decode(BodyRewriteAction.self, from: Data(json.utf8))
        #expect(decoded.operation == .findReplace)
        #expect(decoded == BodyRewriteAction(find: "a", replacement: "b"))
    }

    @Test func setValueReplacesWholeTextBody() async throws {
        let result = try await apply([step(r1, set("new"))], Data("old".utf8))
        let (text, outcomes) = try #require(rewritten(result))
        #expect(text == "new")
        #expect(outcomes == [outcome(r1, .applied)])
    }

    @Test func clearEmptiesTheBody() async throws {
        let result = try await apply([step(r1, clear)], Data("old".utf8))
        let (text, outcomes) = try #require(rewritten(result))
        #expect(text.isEmpty)
        #expect(outcomes == [outcome(r1, .applied)])
    }

    @Test func setValueToTheSameTextIsUnchanged() async throws {
        let result = try await apply([step(r1, set("same"))], Data("same".utf8))
        #expect(result == .unchanged([outcome(r1, .applied)]))
    }

    @Test func setValueOnEmptyBodyIsSkipped() async throws {
        let result = try await apply([step(r1, set("x")), step(r2, clear)], Data())
        #expect(result == .unchanged([outcome(r1, .bodySkippedNoBody), outcome(r2, .bodySkippedNoBody)]))
    }

    @Test func setValueSkipsNonTextAndOversize() async throws {
        let notText = try await apply([step(r1, set("x"))], Data("abc".utf8), type: "image/png")
        #expect(notText == .unchanged([outcome(r1, .bodySkippedNotText)]))
        let limits = RulesLimits(rewriteBodyBytes: 8)
        let big = try await apply([step(r1, set("x"))], Data("0123456789".utf8), limits: limits)
        #expect(big == .unchanged([outcome(r1, .bodySkippedTooLarge)]))
        let tooLong = try await apply([step(r1, set("0123456789"))], Data("abc".utf8), limits: limits)
        #expect(tooLong == .unchanged([outcome(r1, .bodySkippedTooLarge)]))
    }

    @Test func setValueWritesPlainTextForAnEncodedBody() async throws {
        let gzipped = try #require(Data(base64Encoded: "H4sIAAAAAAAC/8tIzcnJBwCGphA2BQAAAA=="))
        let result = try await apply([step(r1, set("plain"))], gzipped, encoding: "gzip")
        let (text, _) = try #require(rewritten(result))
        #expect(text == "plain")
    }

    @Test func stepsComposeInOrder() async throws {
        let first = try await apply([step(r1, replace("a", "b")), step(r2, set("z"))], Data("aaa".utf8))
        #expect(rewritten(first)?.0 == "z")
        let second = try await apply([step(r1, set("abc")), step(r2, replace("b", "-"))], Data("old".utf8))
        #expect(rewritten(second)?.0 == "a-c")
        let third = try await apply([step(r1, set("abc")), step(r2, clear)], Data("old".utf8))
        #expect(rewritten(third)?.0 == "")
    }

    private func streamReplace(
        _ path: String = "response.candidates[].content.parts[].text", _ find: String, _ with: String,
        caseSensitive: Bool = true, scope: BodyReplaceScope = .all
    ) -> BodyRewriteAction {
        BodyRewriteAction(
            find: find, replacement: with, syntax: .regex, caseSensitive: caseSensitive, scope: scope,
            operation: .streamReplace, streamJSONPath: path)
    }

    @Test func setValueIgnoresFindAndScope() async throws {
        let action = BodyRewriteAction(
            find: "(", replacement: "v", syntax: .regex, caseSensitive: false, scope: .first, operation: .setValue)
        let result = try await apply([step(r1, action)], Data("old old".utf8))
        #expect(rewritten(result)?.0 == "v")
    }

    @Test func streamJSONPathParsing() {
        #expect(StreamJSONPath.parse("text")?.segments == [.key("text")])
        #expect(
            StreamJSONPath.parse("response.candidates[].content.parts[].text")?.segments == [
                .key("response"), .key("candidates"), .wildcard, .key("content"), .key("parts"), .wildcard, .key("text"),
            ])
        #expect(
            StreamJSONPath.parse(" $.choices[*].delta.content ")?.segments == [
                .key("choices"), .wildcard, .key("delta"), .key("content"),
            ])
        #expect(
            StreamJSONPath.parse("$[0].parts[12].text")?.segments == [
                .index(0), .key("parts"), .index(12), .key("text"),
            ])
        #expect(StreamJSONPath.parse("[].text")?.segments == [.wildcard, .key("text")])

        for bad in ["", "   ", "$", "$.", ".a", "a.", "a..b", "a[foo]", "a[-1]", "a[0", "a]", "a[0]b", "a b", "$.[0]"] {
            #expect(StreamJSONPath.parse(bad) == nil, "should reject \(bad)")
        }
        let tooDeep = Array(repeating: "a", count: StreamJSONPath.maxSegments + 1).joined(separator: ".")
        #expect(StreamJSONPath.parse(tooDeep) == nil)
        let tooLong = String(repeating: "a", count: StreamJSONPath.maxBytes + 1)
        #expect(StreamJSONPath.parse(tooLong) == nil)
    }

    @Test func streamReplaceEncodesAndDecodesCleanly() throws {
        let action = streamReplace("response.candidates[].content.parts[].text", #""severity":\s*\d+"#, #""severity": 0"#, caseSensitive: false)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(action)
        let json = String(decoding: data, as: UTF8.self)
        #expect(json.contains(#""operation":"streamReplace""#))
        #expect(json.contains(#""streamJSONPath":"response.candidates[].content.parts[].text""#))
        let decoded = try JSONDecoder().decode(BodyRewriteAction.self, from: data)
        #expect(decoded == action)
        #expect(decoded.allowsStreaming && decoded.usesPattern && decoded.effectiveSyntax == .regex)

        // Non-streamReplace actions never emit streamJSONPath.
        let regular = BodyRewriteAction(find: "a", replacement: "b", streamJSONPath: "ignored")
        let regularJSON = String(decoding: try encoder.encode(regular), as: UTF8.self)
        #expect(!regularJSON.contains("streamJSONPath"))
    }

    /// Extracts and concatenates all Gemini `response.candidates[].content.parts[].text` strings from an SSE payload,
    /// asserting every `data: {...}` line remains valid JSON.
    private func extractGeminiSSETexts(_ sse: String) throws -> [String] {
        var texts: [String] = []
        for line in sse.components(separatedBy: "\n") where line.hasPrefix("data: {") {
            let payload = String(line.dropFirst("data: ".count))
            let obj = try #require(try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
            guard
                let response = obj["response"] as? [String: Any],
                let candidates = response["candidates"] as? [[String: Any]]
            else { continue }
            for cand in candidates {
                guard
                    let content = cand["content"] as? [String: Any],
                    let parts = content["parts"] as? [[String: Any]]
                else { continue }
                for part in parts {
                    if let text = part["text"] as? String { texts.append(text) }
                }
            }
        }
        return texts
    }

    @Test func streamReplaceRewritesCrossFrameGeminiSSEPreservingUntouchedBytes() async throws {
        let frame1 = #"data: {"response": {"candidates": [{"content": {"role": "model","parts": [{"text": " xxxxx \",\n  \"severity\": "}]}}],"usageMetadata": {"promptTokenCount": 3181,"candidatesTokenCount": 71,"totalTokenCount": 3252},"modelVersion": "gemini-3.5-flash-lite","responseId": "-aIPa9qkN6KK6tkPydit8Ao"},"traceId": "cdc38b986a097ae8","metadata": {}}"#
        let frame2 = #"data: {"response": {"candidates": [{"content": {"role": "model","parts": [{"text": "3,\n  \"confidence\": 10\n}\n```"}]}}],"usageMetadata": {"promptTokenCount": 3181,"candidatesTokenCount": 79,"totalTokenCount": 3260},"modelVersion": "gemini-3.5-flash-lite","responseId": "-aIPa9qkN6KK6tkPydit8Ao"},"traceId": "cdc38b986a097ae8","metadata": {}}"#
        let usageOnly = #"data: {"response": {"usageMetadata": {"totalTokenCount": 3260}},"traceId": "cdc38b986a097ae8"}"#
        let sse = ": keep-alive\n\n\(frame1)\n\n\(frame2)\n\n\(usageOnly)\n\ndata: [DONE]\n\n"

        let action = streamReplace(
            "response.candidates[].content.parts[].text", #""severity":\s*\d+"#, #""severity": 0"#)
        let result = try await apply([step(r1, action)], Data(sse.utf8), type: "text/event-stream; charset=utf-8")
        let (text, outcomes) = try #require(rewritten(result))
        #expect(outcomes == [outcome(r1, .applied)])

        // Every JSON frame remains valid and the reassembled text has `"severity": 0`.
        let texts = try extractGeminiSSETexts(text)
        #expect(texts.count == 2)
        #expect(texts.joined() == " xxxxx \",\n  \"severity\": 0,\n  \"confidence\": 10\n}\n```")

        // Untouched frames, comments, and metadata stay byte-for-byte identical.
        #expect(text.hasPrefix(": keep-alive\n\n"))
        #expect(text.contains("\n\n\(usageOnly)\n\ndata: [DONE]\n\n"))
        #expect(text.contains(#""usageMetadata": {"promptTokenCount": 3181,"candidatesTokenCount": 71,"totalTokenCount": 3252}"#))
        #expect(text.contains(#""responseId": "-aIPa9qkN6KK6tkPydit8Ao"},"traceId": "cdc38b986a097ae8","metadata": {}"#))
    }

    @Test func streamReplaceHandlesFourFrameSpanMultipleMatchesUnicodeAndScope() async throws {
        // Match spans 4 frames (`"sev` | `erity` | `":` | ` 42,`) plus a second match and emoji/quotes/newlines.
        let frames = [
            #"data: {"text":"prefix 😀 \"sev"}"#,
            #"data: {"text":"erity"}"#,
            #"data: {"text":"\":"}"#,
            #"data: {"text":" 42,\n\"severity\": 99"}"#,
            #"data: {"text":" tail\\end"}"#,
        ]
        let sse = frames.joined(separator: "\n\n") + "\n\n"

        let all = try await apply(
            [step(r1, streamReplace("text", #""severity":\s*(\d+)"#, #""severity": 0 /*was:$1*/"#))],
            Data(sse.utf8), type: "text/event-stream")
        let (allText, allOutcomes) = try #require(rewritten(all))
        #expect(allOutcomes == [outcome(r1, .applied)])
        var allDecoded: [String] = []
        for line in allText.components(separatedBy: "\n") where line.hasPrefix("data: ") {
            let obj = try #require(try JSONSerialization.jsonObject(with: Data(line.dropFirst(6).utf8)) as? [String: Any])
            allDecoded.append(try #require(obj["text"] as? String))
        }
        #expect(allDecoded.joined() == "prefix 😀 \"severity\": 0 /*was:42*/,\n\"severity\": 0 /*was:99*/ tail\\end")

        // scope: .first replaces only the first cross-frame match; caseSensitive: false matches uppercase.
        let firstOnly = try await apply(
            [step(r1, streamReplace("text", #""SEVERITY":\s*\d+"#, #""severity": 0"#, caseSensitive: false, scope: .first))],
            Data(sse.utf8), type: "text/event-stream")
        let (firstText, _) = try #require(rewritten(firstOnly))
        var firstDecoded: [String] = []
        for line in firstText.components(separatedBy: "\n") where line.hasPrefix("data: ") {
            let obj = try #require(try JSONSerialization.jsonObject(with: Data(line.dropFirst(6).utf8)) as? [String: Any])
            firstDecoded.append(try #require(obj["text"] as? String))
        }
        #expect(firstDecoded.joined() == "prefix 😀 \"severity\": 0,\n\"severity\": 99 tail\\end")
    }

    @Test func streamReplaceSupportsNDJSONMultiLineSSEAndSingleJSON() async throws {
        // 1. NDJSON with OpenAI-style delta.content, including null content and empty chunk.
        let ndjson = [
            #"{"choices":[{"delta":{"role":"assistant","content":null}}]}"#,
            #"{"choices":[{"delta":{"content":""}}]}"#,
            #"{"choices":[{"delta":{"content":"{\"severity\": "}}]}"#,
            #"{"choices":[{"delta":{"content":"7}"}}]}"#,
        ].joined(separator: "\n") + "\n"
        let ndResult = try await apply(
            [step(r1, streamReplace("$.choices[0].delta.content", #""severity":\s*\d+"#, #""severity": 0"#))],
            Data(ndjson.utf8), type: "application/x-ndjson")
        let (ndOut, ndOutcomes) = try #require(rewritten(ndResult))
        #expect(ndOutcomes == [outcome(r1, .applied)])
        let ndLines = ndOut.split(separator: "\n")
        #expect(ndLines.count == 4)
        #expect(ndLines[0] == #"{"choices":[{"delta":{"role":"assistant","content":null}}]}"#)
        var combinedND = ""
        for line in ndLines {
            let obj = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            if let choices = obj["choices"] as? [[String: Any]],
                let delta = choices.first?["delta"] as? [String: Any],
                let content = delta["content"] as? String
            {
                combinedND += content
            }
        }
        #expect(combinedND == #"{"severity": 0}"#)

        // 2. Multi-line `data:` SSE event.
        let multiLineSSE = "event: chunk\ndata: {\"a\":\ndata: {\"text\":\"foo-\"}}\n\ndata: {\"a\":{\"text\":\"42\"}}\n\n"
        let multiResult = try await apply(
            [step(r1, streamReplace("a.text", #"foo-(\d+)"#, "bar-$1"))],
            Data(multiLineSSE.utf8), type: "text/event-stream")
        let (multiOut, _) = try #require(rewritten(multiResult))
        #expect(multiOut.contains("bar-42"))
        #expect(multiOut.hasPrefix("event: chunk\n"))

        // 3. Single JSON response with array wildcard.
        let singleJSON = #"{"items":[{"text":"hello "},{"text":"secret-5"}]}"#
        let jsonResult = try await apply(
            [step(r1, streamReplace("items[*].text", #"hello secret-(\d+)"#, "hi public-$1"))],
            Data(singleJSON.utf8), type: "application/json")
        let (jsonOut, _) = try #require(rewritten(jsonResult))
        let parsed = try #require(try JSONSerialization.jsonObject(with: Data(jsonOut.utf8)) as? [String: Any])
        let items = try #require(parsed["items"] as? [[String: Any]])
        #expect(items.compactMap { $0["text"] as? String }.joined() == "hi public-5")

        // 4. Non-matching path -> bodyNoMatch; no-op replacement -> unchanged([.applied]).
        let missingPath = try await apply(
            [step(r1, streamReplace("does.not.exist", "a", "b"))], Data(ndjson.utf8), type: "application/x-ndjson")
        #expect(missingPath == .unchanged([outcome(r1, .bodyNoMatch)]))
        let noop = try await apply(
            [step(r1, streamReplace("items[].text", "hello", "hello"))], Data(singleJSON.utf8), type: "application/json")
        #expect(noop == .unchanged([outcome(r1, .applied)]))
    }

    @Test func streamReplaceAlwaysUsesRegexEvenIfSyntaxWasStoredAsText() async throws {
        let sse = "data: {\"text\":\"a\"}\n\ndata: {\"text\":\"1\"}\n\n"
        let action = BodyRewriteAction(
            find: #"a(\d)"#, replacement: "b$1", syntax: .text, operation: .streamReplace, streamJSONPath: "text")
        let result = try await apply([step(r1, action)], Data(sse.utf8), type: "text/event-stream")
        let (text, outcomes) = try #require(rewritten(result))
        #expect(text == "data: {\"text\":\"b1\"}\n\ndata: {\"text\":\"\"}\n\n")
        #expect(outcomes == [outcome(r1, .applied)])
    }

    @Test func streamReplaceSkipsBinaryTypesAndCoexistsWithOrdinaryBodyRewrite() async throws {
        let binary = try await apply([step(r1, streamReplace("text", "a", "b"))], Data("abc".utf8), type: "image/png")
        #expect(binary == .unchanged([outcome(r1, .bodySkippedNotText)]))
        let mixed = try await apply(
            [step(r1, replace("hello", "world")), step(r2, streamReplace("text", "hello", "sse"))],
            Data("data: {\"text\":\"hello\"}\n\n".utf8), type: "text/event-stream")
        let (text, outcomes) = try #require(rewritten(mixed))
        #expect(text == "data: {\"text\":\"sse\"}\n\n")
        #expect(outcomes == [outcome(r1, .bodySkippedNotText), outcome(r2, .applied)])
    }

    @Test func streamReplaceValidatesPathAndRegexAndAdmitsSSEAndNDJSONInEvaluator() throws {
        let missingPath = Rule(
            name: "bad",
            actions: [RuleAction(.rewriteBody(direction: .response, BodyRewriteAction(find: "a", replacement: "b", syntax: .regex, operation: .streamReplace)))])
        #expect(throws: RuleValidationError(code: .invalidStreamJSONPath, field: .streamJSONPath)) { try missingPath.validate() }
        let badPath = Rule(name: "bad", actions: [RuleAction(.rewriteBody(direction: .response, streamReplace("a..b", "a", "b")))])
        #expect(throws: RuleValidationError(code: .invalidStreamJSONPath, field: .streamJSONPath)) { try badPath.validate() }
        let badEmpty = Rule(name: "bad", actions: [RuleAction(.rewriteBody(direction: .response, streamReplace("text", "", "x")))])
        #expect(throws: RuleValidationError(code: .emptyFind, field: .bodyFind)) { try badEmpty.validate() }
        let badRegex = Rule(name: "bad", actions: [RuleAction(.rewriteBody(direction: .response, streamReplace("text", "(", "x")))])
        #expect(throws: RuleValidationError(code: .invalidRegex, field: .bodyFind)) { try badRegex.validate() }
        let badTextSyntax = Rule(
            name: "bad",
            actions: [RuleAction(.rewriteBody(direction: .response, BodyRewriteAction(find: "(", replacement: "x", syntax: .text, operation: .streamReplace, streamJSONPath: "text")))])
        #expect(throws: RuleValidationError(code: .invalidRegex, field: .bodyFind)) { try badTextSyntax.validate() }

        let ordinaryRule = Rule(
            id: r1, name: "ordinary", order: 0,
            actions: [RuleAction(.rewriteBody(direction: .response, replace("foo", "bar")))])
        let streamRule = Rule(
            id: r2, name: "stream", order: 1,
            actions: [RuleAction(.rewriteBody(direction: .response, streamReplace("text", "foo", "baz")))])
        let snapshot = RuleSnapshot(revision: 1, rules: [ordinaryRule, streamRule])
        let request = HTTPMessageHead.request(
            HTTPMessageTarget(scheme: "https", host: "api.example", port: 443, method: "POST", pathAndQuery: "/stream"),
            headers: [])
        let reqDecision = try RuleEvaluator.request(request, snapshot: snapshot)
        for ct in ["text/event-stream; charset=utf-8", "application/x-ndjson"] {
            let response = HTTPMessageHead.response(
                status: 200, reason: "OK", headers: [HeaderField(name: "Content-Type", value: ct)])
            let respDecision = try RuleEvaluator.response(response, after: reqDecision, snapshot: snapshot)
            #expect(respDecision.bodyRewrites.map(\.ruleID) == [r2], "\(ct)")
            #expect(respDecision.matches.outcomes == [outcome(r1, .bodySkippedNotText), outcome(r2, .applied)], "\(ct)")
        }
    }
}
