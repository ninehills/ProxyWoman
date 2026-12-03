import FlowStore
import Foundation
import Testing

@testable import RulesEngine

@Suite struct StreamingBodyAndRewriterTests {
    @Test func contentCodecsAndStreamingDecompression() throws {
        let payload = Data(String(repeating: "proxywoman-body-codec-check-1234567890\n", count: 80).utf8)
        let gz = TestSupport.gzip(payload)
        let def = TestSupport.rawDeflate(payload)
        let br = TestSupport.brotli(payload)

        #expect(try BodyContentCodec.decode(gz, contentEncoding: "gzip", maxOutputBytes: 16_384) == payload)
        #expect(try BodyContentCodec.decode(def, contentEncoding: "deflate", maxOutputBytes: 16_384) == payload)
        #expect(try BodyContentCodec.decode(br, contentEncoding: "br", maxOutputBytes: 16_384) == payload)
        #expect(try BodyContentCodec.decode(TestSupport.gzip(br), contentEncoding: "br, gzip", maxOutputBytes: 16_384) == payload)

        // 1-byte streaming chunks & output cap enforcement (sink returns false to continue)
        let dec = try StreamingBodyDecompressor(contentEncoding: "gzip", maxOutputBytes: 16_384)
        var out = Data()
        for b in gz {
            _ = try [b].withUnsafeBufferPointer {
                try dec.feed($0) { chunk in
                    out.append(contentsOf: chunk)
                    return false
                }
            }
        }
        try dec.finish { chunk in
            out.append(contentsOf: chunk)
            return false
        }
        #expect(out == payload)

        #expect(throws: BodyContentCodec.Failure.tooLarge) {
            _ = try BodyContentCodec.decode(gz, contentEncoding: "gzip", maxOutputBytes: 64)
        }
        #expect(throws: BodyContentCodec.Failure.unsupported("zstd")) {
            _ = try BodyContentCodec.decode(payload, contentEncoding: "zstd", maxOutputBytes: 16_384)
        }
        #expect(throws: BodyContentCodec.Failure.corrupt) {
            _ = try BodyContentCodec.decode(Data([0x1F, 0x8B, 0x08, 0xFF, 0x00]), contentEncoding: "gzip", maxOutputBytes: 16_384)
        }
    }

    @Test func textCodecsAndBodyPeekRules() throws {
        // UTF-8, UTF-16LE, GB18030 read-only streaming
        let text = "Hello 🌍 café"
        let utf16 = text.data(using: .utf16LittleEndian)!
        let peek16 = BodyPeek.decode(utf16, headers: [HeaderField(name: "Content-Type", value: "text/plain; charset=utf-16le")])
        #expect(peek16 == .text(text))

        let gbData = try #require("中文测试".data(using: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))))
        let peekGB = BodyPeek.decode(gbData, headers: [HeaderField(name: "Content-Type", value: "text/plain; charset=gb18030")])
        #expect(peekGB == .readOnlyText("中文测试"))

        // Streaming chunk-boundary UTF-8 decoding
        let decoder = try StreamingTextDecoder(contentType: "text/plain; charset=utf-8")
        var collected = Data()
        for b in Data(text.utf8) {
            _ = try [b].withUnsafeBufferPointer {
                try decoder.feed($0) { chunk in
                    collected.append(contentsOf: chunk)
                    return false
                }
            }
        }
        try decoder.finish { chunk in
            collected.append(contentsOf: chunk)
            return false
        }
        #expect(String(decoding: collected, as: UTF8.self) == text)

        // BodyPeekRules: binary skip, huge Content-Length overflow -> bodyTooLarge
        let limits = RulesLimits()
        #expect(BodyPeekRules.classify(headers: [HeaderField(name: "Content-Type", value: "image/png")], knownLength: 100, isHeadOrNoBody: false, limits: limits) == .skip(.bodySkippedNotText))
        #expect(BodyPeekRules.classify(headers: [HeaderField(name: "Content-Type", value: "text/plain"), HeaderField(name: "Content-Length", value: "99999999999999999999")], knownLength: nil, isHeadOrNoBody: false, limits: limits) == .skip(.bodyTooLarge))
        #expect(BodyPeekRules.classify(headers: [HeaderField(name: "Content-Type", value: "application/json")], knownLength: 10, isHeadOrNoBody: true, limits: limits) == .empty)
    }

    @Test func streamingBodyEvaluatorAllOpsAndLargeStream() throws {
        let headers = [HeaderField(name: "Content-Type", value: "text/plain; charset=utf-8")]
        let kContains = BodyPredicateKey(op: .contains, value: "NEEDLE", caseSensitive: false)
        let kUnicodeCI = BodyPredicateKey(op: .contains, value: "CAFÉ", caseSensitive: false)
        let kStarts = BodyPredicateKey(op: .startsWith, value: "HEAD-", caseSensitive: true)
        let kEnds = BodyPredicateKey(op: .endsWith, value: "-TAIL", caseSensitive: true)
        let kEquals = BodyPredicateKey(op: .equals, value: "short", caseSensitive: true)
        let kEmpty = BodyPredicateKey(op: .isEmpty)
        let kRegex = BodyPredicateKey(op: .regex, value: #"user_\d{4}"#, caseSensitive: true)
        let plan = BodyMatchPlan(predicates: [kContains, kUnicodeCI, kStarts, kEnds, kEquals, kEmpty, kRegex])

        // Stream chunks across window boundaries
        let eval = StreamingBodyEvaluator(headers: headers, plan: plan)
        let chunkA = Data(("HEAD-" + String(repeating: "x", count: 70_000) + "nee").utf8)
        let chunkB = Data(("dle café user_9042" + String(repeating: "y", count: 10_000) + "-TAIL").utf8)
        #expect(eval.feed(chunkA) == .needMore)
        #expect(eval.feed(chunkB) == .needMore)
        guard case .evaluated(let report) = eval.finish() else {
            Issue.record("expected evaluated report")
            return
        }
        #expect(report.results[kContains] == .matched)
        #expect(report.results[kUnicodeCI] == .matched)
        #expect(report.results[kStarts] == .matched)
        #expect(report.results[kEnds] == .matched)
        #expect(report.results[kEquals] == .noMatch)
        #expect(report.results[kEmpty] == .noMatch)
        #expect(report.results[kRegex] == .matched)

        // Early exit on all-contains plan & 50 MiB bounded scan cap
        let earlyPlan = BodyMatchPlan(predicates: [BodyPredicateKey(op: .contains, value: "boom", caseSensitive: true)])
        let earlyEval = StreamingBodyEvaluator(headers: headers, plan: earlyPlan, allowEarlyExit: true)
        if case .earlyDecided(.evaluated(let r)) = earlyEval.feed(Data("abc boom def".utf8)) {
            #expect(r.results[earlyPlan.predicates[0]] == .matched)
        } else { Issue.record("expected earlyDecided") }

        // Stream 12 MiB in 256 KiB blocks with needle near end (O(1) memory)
        let bigPlan = BodyMatchPlan(predicates: [BodyPredicateKey(op: .contains, value: "FINAL_MARKER", caseSensitive: true)])
        let bigEval = StreamingBodyEvaluator(headers: headers, plan: bigPlan)
        let block = Data(repeating: UInt8(ascii: "a"), count: 256 * 1024)
        for _ in 0..<48 { #expect(bigEval.feed(block) == .needMore) }
        #expect(bigEval.feed(Data("FINAL_MARKER".utf8)) == .needMore)
        guard case .evaluated(let bigReport) = bigEval.finish() else {
            Issue.record("expected big evaluated report")
            return
        }
        #expect(bigReport.results[bigPlan.predicates[0]] == .matched && bigReport.totalDecodedBytes > 12 * 1024 * 1024)
    }

    @Test func bodyRewriterAndStreamJSONRewriter() async throws {
        let limits = RulesLimits()
        let cache = PatternCache()
        let id = UUID()

        // Find/replace, setValue, clear, and gzip input decode
        let res = try await BodyRewriter.apply(
            steps: [
                BodyRewriteStep(ruleID: id, action: BodyRewriteAction(find: "foo", replacement: "bar")),
                BodyRewriteStep(ruleID: id, action: BodyRewriteAction(find: "\\d+", replacement: "N", syntax: .regex)),
            ],
            to: TestSupport.gzip(Data("foo 123 foo".utf8)),
            contentType: "text/plain; charset=utf-8", contentEncoding: "gzip", limits: limits, cache: cache
        )
        guard case .rewritten(let bytes, let outcomes) = res else {
            Issue.record("expected rewritten")
            return
        }
        #expect(String(decoding: bytes, as: UTF8.self) == "bar N bar")
        #expect(outcomes.allSatisfy { $0.code == .applied })

        let cleared = try await BodyRewriter.apply(
            steps: [BodyRewriteStep(ruleID: id, action: BodyRewriteAction(find: "", replacement: "", operation: .clear))],
            to: Data("hello".utf8), contentType: "text/plain", contentEncoding: nil, limits: limits, cache: cache
        )
        guard case .rewritten(let empty, _) = cleared else {
            Issue.record("expected cleared")
            return
        }
        #expect(empty.isEmpty)

        // StreamJSONPath parsing & StreamJSONRewriter (SSE + NDJSON + single JSON)
        #expect(StreamJSONPath.parse("$.choices[0].delta.content")?.segments == [.key("choices"), .index(0), .key("delta"), .key("content")])
        #expect(StreamJSONPath.parse("$.items[*].name")?.segments == [.key("items"), .wildcard, .key("name")])
        #expect(StreamJSONPath.parse("$.a[bad]") == nil)

        let sse = "data: {\"choices\":[{\"delta\":{\"content\":\"hel\"}}]}\n\ndata: {\"choices\":[{\"delta\":{\"content\":\"lo world\"}}]}\n\ndata: [DONE]\n\n"
        let sseStep = BodyRewriteStep(
            ruleID: id,
            action: BodyRewriteAction(find: "hello", replacement: "HI", operation: .streamReplace, streamJSONPath: "$.choices[0].delta.content"))
        let sseRes = try await BodyRewriter.apply(
            steps: [sseStep], to: Data(sse.utf8), contentType: "text/event-stream", contentEncoding: nil, limits: limits, cache: cache)
        guard case .rewritten(let sseOut, _) = sseRes else {
            Issue.record("expected sse rewrite")
            return
        }
        let sseText = String(decoding: sseOut, as: UTF8.self)
        #expect(sseText.contains("\"HI\"") && sseText.contains("\" world\"") && sseText.contains("[DONE]"))

        let ndjson = "{\"msg\":\"alpha\"}\n{\"msg\":\"beta\"}\n"
        let ndStep = BodyRewriteStep(
            ruleID: id,
            action: BodyRewriteAction(find: "beta", replacement: "BETA", operation: .streamReplace, streamJSONPath: "$.msg"))
        let ndRes = try await BodyRewriter.apply(
            steps: [ndStep], to: Data(ndjson.utf8), contentType: "application/x-ndjson", contentEncoding: nil, limits: limits, cache: cache)
        guard case .rewritten(let ndOut, _) = ndRes else {
            Issue.record("expected ndjson rewrite")
            return
        }
        #expect(String(decoding: ndOut, as: UTF8.self).contains("\"BETA\""))
    }
}
