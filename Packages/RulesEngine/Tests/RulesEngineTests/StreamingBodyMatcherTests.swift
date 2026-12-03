import FlowStore
import Foundation
import Testing

@testable import RulesEngine

private func header(_ name: String, _ value: String) -> HeaderField { HeaderField(name: name, value: value) }

private func makeFlow(
    id: Int,
    host: String = "a.test",
    path: String = "/api",
    status: Int = 200,
    requestHeaders: [HeaderField] = [],
    requestBody: BodyRef? = nil,
    responseHeaders: [HeaderField] = [header("Content-Type", "text/plain")],
    responseBody: BodyRef? = nil,
    responseState: HTTPBodyState = .complete
) -> Flow {
    let epoch = Date(timeIntervalSince1970: 1_700_000_000)
    var flow = Flow(id: id, startedAt: epoch, scheme: "https", method: "POST", host: host, port: 443, path: path)
    let target = HTTPMessageTarget(scheme: "https", host: host, port: 443, method: "POST", pathAndQuery: path)
    flow.messages[.downstreamRequest] = HTTPMessageSnapshot(
        boundary: .downstreamRequest,
        head: .request(target, headers: requestHeaders),
        body: requestBody.map { HTTPBodySlice(ref: $0, offset: 0, count: $0.size) },
        bodyState: .complete,
        observedBytes: UInt64(requestBody?.size ?? 0),
        transferState: .finished
    )
    flow.messages[.upstreamResponse] = HTTPMessageSnapshot(
        boundary: .upstreamResponse,
        head: .response(status: status, reason: "OK", headers: responseHeaders),
        body: responseBody.map { HTTPBodySlice(ref: $0, offset: 0, count: $0.size) },
        bodyState: responseState,
        observedBytes: UInt64(responseBody?.size ?? 0),
        transferState: .finished
    )
    flow.statusCode = status
    flow.state = .completed
    flow.completedAt = epoch.addingTimeInterval(0.1)
    return flow
}

private func makeSpilledBody(in directory: URL, bytes: Data) throws -> BodyRef {
    let store = FlowStore(bodyDirectory: directory)
    let capture = store.makeBodyCapture()
    let chunkSize = 256 * 1024
    var offset = 0
    while offset < bytes.count {
        let end = min(bytes.count, offset + chunkSize)
        capture.append(Array(bytes[offset..<end]))
        offset = end
    }
    return try #require(capture.finish().body)
}

private func feedInChunks(_ data: Data, chunkSize: Int, into decompressor: StreamingBodyDecompressor) throws -> Data {
    var output = Data()
    try data.withUnsafeBytes { raw in
        let bytes = raw.bindMemory(to: UInt8.self)
        guard let base = bytes.baseAddress else { return }
        var offset = 0
        while offset < bytes.count {
            let len = min(chunkSize, bytes.count - offset)
            let slice = UnsafeBufferPointer(start: base + offset, count: len)
            let stopped = try decompressor.feed(slice) { out in
                if let outBase = out.baseAddress, !out.isEmpty {
                    output.append(outBase, count: out.count)
                }
                return false
            }
            if stopped { break }
            offset += len
        }
    }
    if !decompressor.earlyStopped {
        try decompressor.finish { out in
            if let outBase = out.baseAddress, !out.isEmpty {
                output.append(outBase, count: out.count)
            }
            return false
        }
    }
    return output
}

private func decodeStreamingText(_ data: Data, contentType: String?, chunkSize: Int) throws -> (text: String, isReadOnly: Bool) {
    let decoder = try StreamingTextDecoder(contentType: contentType)
    var out = Data()
    try data.withUnsafeBytes { raw in
        let bytes = raw.bindMemory(to: UInt8.self)
        guard let base = bytes.baseAddress else { return }
        var offset = 0
        while offset < bytes.count {
            let len = min(chunkSize, bytes.count - offset)
            let slice = UnsafeBufferPointer(start: base + offset, count: len)
            _ = try decoder.feed(slice) { utf8 in
                if let p = utf8.baseAddress, !utf8.isEmpty { out.append(p, count: utf8.count) }
                return false
            }
            offset += len
        }
    }
    try decoder.finish { utf8 in
        if let p = utf8.baseAddress, !utf8.isEmpty { out.append(p, count: utf8.count) }
        return false
    }
    return (String(decoding: out, as: UTF8.self), decoder.isReadOnlyCharset)
}

@Suite("StreamingBodyMatcher")
struct StreamingBodyMatcherTests {
    // MARK: - Limits & Budgets

    @Test func limitsAndBodyScanBudgetDefaults() throws {
        let limits = RulesLimits()
        #expect(limits.conditionBodyBytes == 52_428_800)
        #expect(limits.bodyScanMemoryBytes == 16_777_216)

        let tight = RulesLimits(bodyScanMemoryBytes: 1024)
        let budgets = OwnedFileBudgets(limits: tight, freeDiskBytes: { _ in 1_000_000_000 })
        let res = try budgets.reserve(category: .bodyScan, bytes: 1024)
        #expect(throws: OwnedFileError.self) {
            _ = try budgets.reserve(category: .bodyScan, bytes: 1)
        }
        res.release()
        let res2 = try budgets.reserve(category: .bodyScan, bytes: 512)
        #expect(res2.bytes == 512)
        res2.release()
    }

    // MARK: - StreamingBodyDecompressor

    @Test func streamingDecompressorHandlesAllCodingsAndTinyChunks() throws {
        let plain = Data(String(repeating: "streaming payload chunk check 0123456789\n", count: 3000).utf8)
        let cases: [(String?, Data)] = [
            (nil, plain),
            ("identity", plain),
            ("gzip", TestCompression.gzip(plain)),
            ("x-gzip", TestCompression.gzip(plain)),
            ("deflate", TestCompression.zlibWrapped(plain)),
            ("deflate", Data([0x78, 0x9c]) + TestCompression.rawDeflate(plain)), // omitted Adler-32
            ("deflate", TestCompression.rawDeflate(plain)),
            ("br", TestCompression.brotli(plain)),
            ("gzip, br", TestCompression.brotli(TestCompression.gzip(plain))),
            ("deflate, gzip, br", TestCompression.brotli(TestCompression.gzip(TestCompression.zlibWrapped(plain)))),
        ]
        for (encoding, wire) in cases {
            for chunkSize in [13, 4096, 65_536] {
                let dec = try StreamingBodyDecompressor(contentEncoding: encoding, maxOutputBytes: plain.count)
                let out = try feedInChunks(wire, chunkSize: chunkSize, into: dec)
                #expect(out == plain, "encoding=\(encoding ?? "nil") chunk=\(chunkSize)")
            }
        }
    }

    @Test func streamingDecompressorEnforcesErrorsAndBombCap() throws {
        let plain = Data("hello world hello world".utf8)

        // > maxLayers rejected
        #expect(throws: BodyContentCodec.Failure.corrupt) {
            _ = try StreamingBodyDecompressor(contentEncoding: "gzip, deflate, br, gzip", maxOutputBytes: 1024)
        }
        // Unknown coding
        #expect(throws: BodyContentCodec.Failure.unsupported("zstd")) {
            _ = try StreamingBodyDecompressor(contentEncoding: "zstd", maxOutputBytes: 1024)
        }
        // Multi-member gzip
        let multi = TestCompression.gzip(Data("one".utf8)) + TestCompression.gzip(Data("two".utf8))
        #expect(throws: BodyContentCodec.Failure.corrupt) {
            let dec = try StreamingBodyDecompressor(contentEncoding: "gzip", maxOutputBytes: 1024)
            _ = try feedInChunks(multi, chunkSize: 7, into: dec)
        }
        // Bad Adler-32 in zlib-wrapped deflate (even split 1 byte at a time)
        let badAdler = Data([0x78, 0x9c]) + TestCompression.rawDeflate(plain) + Data([0, 0, 0, 1])
        #expect(throws: BodyContentCodec.Failure.corrupt) {
            let dec = try StreamingBodyDecompressor(contentEncoding: "deflate", maxOutputBytes: 1024)
            _ = try feedInChunks(badAdler, chunkSize: 1, into: dec)
        }
        // Truncated gzip
        let truncated = Data(TestCompression.gzip(plain).dropLast(4))
        #expect(throws: BodyContentCodec.Failure.corrupt) {
            let dec = try StreamingBodyDecompressor(contentEncoding: "gzip", maxOutputBytes: 1024)
            _ = try feedInChunks(truncated, chunkSize: 5, into: dec)
        }
        // Bomb cap
        let bomb = TestCompression.gzip(Data(count: 256 * 1024))
        #expect(throws: BodyContentCodec.Failure.tooLarge) {
            let dec = try StreamingBodyDecompressor(contentEncoding: "gzip", maxOutputBytes: 64 * 1024)
            _ = try feedInChunks(bomb, chunkSize: 256, into: dec)
        }
        // Early stop stops immediately without needing finish
        let dec = try StreamingBodyDecompressor(contentEncoding: "gzip", maxOutputBytes: 512 * 1024)
        let stopped = try bomb.withUnsafeBytes { raw -> Bool in
            try dec.feed(raw.bindMemory(to: UInt8.self)) { _ in true }
        }
        #expect(stopped)
        #expect(dec.earlyStopped)
    }

    // MARK: - StreamingTextDecoder

    @Test func streamingTextDecoderHandlesMultiByteBoundarySplits() throws {
        // Place a 3-byte CJK scalar (\u{4E2D}) and 4-byte emoji (\u{1F680}) directly across byte 65536.
        let prefix = String(repeating: "a", count: 65_535)
        let utf8Sample = prefix + "\u{4E2D}\u{6587}\u{1F680}" + String(repeating: "b", count: 100)
        let utf8Data = Data(utf8Sample.utf8)
        for chunkSize in [1, 7, 65_536] {
            let res = try decodeStreamingText(utf8Data, contentType: "text/plain; charset=utf-8", chunkSize: chunkSize)
            #expect(res.text == utf8Sample)
            #expect(!res.isReadOnly)
        }

        // Strict UTF-8 validation rejects invalid sequences & truncated trailing scalar.
        let invalidUTF8: [Data] = [
            Data([0x80]),
            Data([0xC0, 0xAF]),             // overlong 2-byte
            Data([0xE0, 0x80, 0xAF]),       // overlong 3-byte
            Data([0xED, 0xA0, 0x80]),       // surrogate U+D800
            Data([0xF0, 0x80, 0x80, 0xAF]), // overlong 4-byte
            Data([0xF4, 0x90, 0x80, 0x80]), // > U+10FFFF
            Data([0xE4, 0xB8]),             // truncated 3-byte at EOF
        ]
        for bad in invalidUTF8 {
            #expect(throws: BodyTextCodec.Failure.invalidBytes) {
                _ = try decodeStreamingText(bad, contentType: "text/plain; charset=utf-8", chunkSize: 1)
            }
        }

        // US-ASCII
        let asciiData = Data("plain ascii 0123".utf8)
        #expect(try decodeStreamingText(asciiData, contentType: "text/plain; charset=us-ascii", chunkSize: 3).text == "plain ascii 0123")
        #expect(throws: BodyTextCodec.Failure.invalidBytes) {
            _ = try decodeStreamingText(Data([0x41, 0x80]), contentType: "text/plain; charset=ascii", chunkSize: 1)
        }

        // ISO-8859-1
        let latinBytes = Data((0...255).map { UInt8($0) })
        let expectedLatin = try BodyTextCodec.decode(latinBytes, as: .isoLatin1)
        #expect(try decodeStreamingText(latinBytes, contentType: "text/plain; charset=iso-8859-1", chunkSize: 19).text == expectedLatin)

        // UTF-16LE / UTF-16BE / UTF-16 BOM auto-detect (BOM U+FEFF preserved, surrogate split across chunk).
        let utf16Text = "\u{FEFF}Hello \u{1F680} \u{4E2D}"
        let leData = try BodyTextCodec.encode(utf16Text, as: .utf16LittleEndian)
        let beData = try BodyTextCodec.encode(utf16Text, as: .utf16BigEndian)
        for chunkSize in [1, 3, 5] {
            #expect(try decodeStreamingText(leData, contentType: "text/plain; charset=utf-16", chunkSize: chunkSize).text == utf16Text)
            #expect(try decodeStreamingText(beData, contentType: "text/plain; charset=utf-16", chunkSize: chunkSize).text == utf16Text)
            #expect(try decodeStreamingText(leData, contentType: "text/plain; charset=utf-16le", chunkSize: chunkSize).text == utf16Text)
            #expect(try decodeStreamingText(beData, contentType: "text/plain; charset=utf-16be", chunkSize: chunkSize).text == utf16Text)
        }
        // Odd byte count and lone surrogate fail strictly.
        #expect(throws: BodyTextCodec.Failure.invalidBytes) {
            _ = try decodeStreamingText(Data([0x41, 0x00, 0x42]), contentType: "text/plain; charset=utf-16le", chunkSize: 2)
        }
        #expect(throws: BodyTextCodec.Failure.invalidBytes) {
            _ = try decodeStreamingText(Data([0x00, 0xD8, 0x41, 0x00]), contentType: "text/plain; charset=utf-16le", chunkSize: 1)
        }

        // GBK / GB18030 read-only charset across 64 KiB boundary & 1-byte chunks (including 4-byte GB18030 emoji!).
        let gbEncoding = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let gbText = String(repeating: "x", count: 65_535) + "\u{4F60}\u{597D}\u{4E16}\u{754C}\u{1F680}" + "end"
        let gbData = try #require(gbText.data(using: gbEncoding))
        for chunkSize in [1, 17, 65_536] {
            let res = try decodeStreamingText(gbData, contentType: "text/html; charset=gb18030", chunkSize: chunkSize)
            #expect(res.text == gbText)
            #expect(res.isReadOnly)
        }
    }

    // MARK: - All 9 Operators Across 64 KiB Boundaries

    @Test func allNineOperatorsMatchAcrossChunkBoundaries() {
        let boundaryPrefix = "HEAD_TOKEN:" + String(repeating: "x", count: 65_520)
        let boundaryNeedle = "BOUNDARY_MiXeD_TOKEN"
        let nonASCII = "\u{00DC}BER_MATCH"
        let body = boundaryPrefix + boundaryNeedle + "_" + nonASCII + String(repeating: "y", count: 1000) + ":TAIL_END"
        let data = Data(body.utf8)
        let headers = [header("Content-Type", "text/plain; charset=utf-8")]

        let rows: [ConditionRow] = [
            ConditionRow(field: .responseBody, op: .contains, value: boundaryNeedle, caseSensitive: true),
            ConditionRow(field: .responseBody, op: .contains, value: "boundary_mixed_token", caseSensitive: false),
            ConditionRow(field: .responseBody, op: .contains, value: "boundary_mixed_token", caseSensitive: true),
            ConditionRow(field: .responseBody, op: .notContains, value: "ABSENT_TOKEN", caseSensitive: false),
            ConditionRow(field: .responseBody, op: .notContains, value: boundaryNeedle, caseSensitive: true),
            ConditionRow(field: .responseBody, op: .contains, value: "\u{00FC}ber_match", caseSensitive: false),
            ConditionRow(field: .responseBody, op: .startsWith, value: "head_token:", caseSensitive: false),
            ConditionRow(field: .responseBody, op: .startsWith, value: "head_token:", caseSensitive: true),
            ConditionRow(field: .responseBody, op: .endsWith, value: ":tail_end", caseSensitive: false),
            ConditionRow(field: .responseBody, op: .endsWith, value: ":TAIL_END", caseSensitive: true),
            ConditionRow(field: .responseBody, op: .equals, value: "short", caseSensitive: false),
            ConditionRow(field: .responseBody, op: .notEquals, value: "short", caseSensitive: false),
            ConditionRow(field: .responseBody, op: .isEmpty),
            ConditionRow(field: .responseBody, op: .isNotEmpty),
            ConditionRow(field: .responseBody, op: .regex, value: "BOUNDARY_[A-Za-z]+_TOKEN", caseSensitive: true),
            ConditionRow(field: .responseBody, op: .regex, value: ":TAIL_END$", caseSensitive: true),
        ]

        let plan = BodyMatchPlan(group: ConditionGroup(mode: .any, rows: rows), field: .responseBody)
        let evaluator = StreamingBodyEvaluator(headers: headers, plan: plan, allowEarlyExit: false)
        // Feed in 16 KiB chunks so boundaryNeedle spans the 64 KiB boundary.
        var offset = 0
        while offset < data.count {
            let end = min(data.count, offset + 16_384)
            #expect(evaluator.feed(Data(data[offset..<end])) == .needMore)
            offset = end
        }
        let streamedPeek = evaluator.finish()
        guard case .evaluated = streamedPeek else {
            Issue.record("expected .evaluated, got \(streamedPeek)")
            return
        }

        let target = HTTPMessageTarget(scheme: "https", host: "a.test", port: 443, method: "GET", pathAndQuery: "/")
        let streamedInput = ConditionInput(target: target, response: (200, headers), responseBody: streamedPeek)
        let scalarInput = ConditionInput(target: target, response: (200, headers), responseBody: .text(body))
        let cache = PatternCache(budget: RegexBudget(clock: { .zero }))

        for row in rows {
            let group = ConditionGroup(mode: .all, rows: [row])
            let streamedVerdict = group.evaluate(streamedInput, allowance: RegexAllowance(), cache: cache)
            let scalarVerdict = group.evaluate(scalarInput, allowance: RegexAllowance(), cache: cache)
            #expect(streamedVerdict == scalarVerdict, "mismatch for \(row.op) value=\(row.value) cs=\(row.caseSensitive)")
        }

        // Exact equality check on short body (CS & CI & non-ASCII CI).
        let eqBody = "\u{00DC}ber"
        let eqRows = [
            ConditionRow(field: .requestBody, op: .equals, value: "\u{00FC}ber", caseSensitive: false),
            ConditionRow(field: .requestBody, op: .equals, value: "\u{00DC}ber", caseSensitive: true),
            ConditionRow(field: .requestBody, op: .equals, value: "other", caseSensitive: false),
        ]
        let eqPlan = BodyMatchPlan(group: ConditionGroup(rows: eqRows), field: .requestBody)
        let eqPeek = StreamingBodyEvaluator.evaluate(data: Data(eqBody.utf8), headers: headers, plan: eqPlan, allowEarlyExit: false)
        let eqStreamInput = ConditionInput(target: target, requestBody: eqPeek)
        let eqScalarInput = ConditionInput(target: target, requestBody: .text(eqBody))
        for row in eqRows {
            #expect(
                ConditionGroup(rows: [row]).evaluate(eqStreamInput, allowance: RegexAllowance(), cache: cache)
                    == ConditionGroup(rows: [row]).evaluate(eqScalarInput, allowance: RegexAllowance(), cache: cache))
        }
    }

    // MARK: - NeonTeddy & AhoCorasick Multi-Pattern Equivalence

    @Test func neonTeddyMultiPatternMatchesScalarEvaluation() {
        // 25 CS + 25 ASCII-CI patterns -> both select NeonTeddyMatcher (2...64, len >= 2).
        var rows: [ConditionRow] = []
        for i in 0..<25 {
            rows.append(ConditionRow(field: .responseBody, op: .contains, value: "CS_PAT_\(String(format: "%02d", i))", caseSensitive: true))
            rows.append(ConditionRow(field: .responseBody, op: .contains, value: "ci_pat_\(String(format: "%02d", i))", caseSensitive: false))
        }
        let plan = BodyMatchPlan(group: ConditionGroup(rows: rows), field: .responseBody)

        // Embed even-indexed CS patterns and odd-indexed CI patterns (mixed case!) across chunk boundaries.
        var payload = String(repeating: ".", count: 65_530)
        for i in stride(from: 0, to: 25, by: 2) {
            payload += "CS_PAT_\(String(format: "%02d", i))" + String(repeating: "-", count: 100)
        }
        for i in stride(from: 1, to: 25, by: 2) {
            payload += "Ci_PaT_\(String(format: "%02d", i))" + String(repeating: "_", count: 100)
        }
        let headers = [header("Content-Type", "text/plain")]
        let peek = StreamingBodyEvaluator.evaluate(data: Data(payload.utf8), headers: headers, plan: plan, allowEarlyExit: false)

        let target = HTTPMessageTarget(scheme: "https", host: "a.test", port: 443, method: "GET", pathAndQuery: "/")
        let sIn = ConditionInput(target: target, response: (200, headers), responseBody: peek)
        let refIn = ConditionInput(target: target, response: (200, headers), responseBody: .text(payload))
        for row in rows {
            let got = ConditionGroup(rows: [row]).evaluate(sIn, allowance: RegexAllowance())
            let want = ConditionGroup(rows: [row]).evaluate(refIn, allowance: RegexAllowance())
            #expect(got == want, "\(row.value) cs=\(row.caseSensitive)")
        }
    }

    @Test func ahoCorasickHandlesOver64PatternsAndSingleBytePatterns() {
        // 75 CS patterns (> 64 -> AhoCorasickDFA) + 3 CI patterns including 1-byte "z" (-> AhoCorasickDFA).
        var rows: [ConditionRow] = []
        for i in 0..<75 {
            rows.append(ConditionRow(field: .responseBody, op: .contains, value: "AC_\(i)_KEY", caseSensitive: true))
        }
        rows.append(ConditionRow(field: .responseBody, op: .contains, value: "z", caseSensitive: false))
        rows.append(ConditionRow(field: .responseBody, op: .contains, value: "bc", caseSensitive: false))
        rows.append(ConditionRow(field: .responseBody, op: .contains, value: "abcd", caseSensitive: false))

        let plan = BodyMatchPlan(group: ConditionGroup(rows: rows), field: .responseBody)
        var payload = String(repeating: "0", count: 65_532)
        for i in [0, 17, 42, 64, 74] {
            payload += "AC_\(i)_KEY" + String(repeating: "1", count: 17)
        }
        payload += "AbCd_Z"

        let headers = [header("Content-Type", "text/plain")]
        let evaluator = StreamingBodyEvaluator(headers: headers, plan: plan, allowEarlyExit: false)
        let data = Data(payload.utf8)
        // Feed in odd 13-byte chunks across the boundary.
        var off = 0
        while off < data.count {
            let end = min(data.count, off + 13)
            _ = evaluator.feed(Data(data[off..<end]))
            off = end
        }
        let peek = evaluator.finish()

        let target = HTTPMessageTarget(scheme: "https", host: "a.test", port: 443, method: "GET", pathAndQuery: "/")
        let sIn = ConditionInput(target: target, response: (200, headers), responseBody: peek)
        let refIn = ConditionInput(target: target, response: (200, headers), responseBody: .text(payload))
        for row in rows {
            #expect(
                ConditionGroup(rows: [row]).evaluate(sIn, allowance: RegexAllowance())
                    == ConditionGroup(rows: [row]).evaluate(refIn, allowance: RegexAllowance()),
                "\(row.value)")
        }
    }

    // MARK: - RegexLiteralExtractor & Prefiltered / Unanchored / Anchored Regexes

    @Test func regexLiteralExtractorIsConservativeAndAccurate() {
        #expect(RegexLiteralExtractor.extractRequiredLiteral(from: "\"vip\"\\s*:\\s*true") == "\"vip\"")
        #expect(RegexLiteralExtractor.extractRequiredLiteral(from: "foo\\.bar\\d+") == "foo.bar")
        #expect(RegexLiteralExtractor.extractRequiredLiteral(from: "ab+cd") == "bcd")
        #expect(RegexLiteralExtractor.extractRequiredLiteral(from: "abc?def") == "def")
        #expect(RegexLiteralExtractor.extractRequiredLiteral(from: "(foo|bar)baz") == "baz")
        #expect(RegexLiteralExtractor.extractRequiredLiteral(from: "ab{0,3}cd") == "cd")
        #expect(RegexLiteralExtractor.extractRequiredLiteral(from: "needle$") == "needle")
        #expect(RegexLiteralExtractor.extractRequiredLiteral(from: "^header:") == "header:")
        // Must return nil when no literal is guaranteed in every match.
        #expect(RegexLiteralExtractor.extractRequiredLiteral(from: "foo|bar") == nil)
        #expect(RegexLiteralExtractor.extractRequiredLiteral(from: "(?i)foobar") == nil)
        #expect(RegexLiteralExtractor.extractRequiredLiteral(from: "foo(?=bar)") == nil)
        #expect(RegexLiteralExtractor.extractRequiredLiteral(from: "(foo)\\1bar") == nil)
        #expect(RegexLiteralExtractor.extractRequiredLiteral(from: "a?b?") == nil)
        #expect(RegexLiteralExtractor.extractRequiredLiteral(from: "\\d{4}-\\d{2}") == nil)
    }

    @Test func prefilteredUnanchoredAndAnchoredRegexesAcrossWindowBoundaries() {
        let decoys = String(repeating: "\"vip\": false; ", count: 5_000) // ~70 KiB of decoys
        // Place real prefiltered hit right across chunk 1/2 boundary, unanchored hit after, and end anchor at EOF.
        let body = "START_MARK " + decoys + "\"vip\"  :  true " + String(repeating: "m", count: 70_000)
            + "beta9876 " + "START_MARK_FAKE " + "END_ANCHOR"
        let headers = [header("Content-Type", "text/plain")]

        let rows = [
            ConditionRow(field: .responseBody, op: .regex, value: "\"vip\"\\s*:\\s*true", caseSensitive: true),
            ConditionRow(field: .responseBody, op: .regex, value: "alpha\\d+|beta\\d+", caseSensitive: true),
            ConditionRow(field: .responseBody, op: .regex, value: "^START_MARK", caseSensitive: true),
            ConditionRow(field: .responseBody, op: .regex, value: "^START_MARK_FAKE", caseSensitive: true),
            ConditionRow(field: .responseBody, op: .regex, value: "END_ANCHOR$", caseSensitive: true),
            ConditionRow(field: .responseBody, op: .regex, value: "START_MARK$", caseSensitive: true),
            ConditionRow(field: .responseBody, op: .regex, value: "(invalid[", caseSensitive: true),
        ]

        let plan = BodyMatchPlan(group: ConditionGroup(rows: rows), field: .responseBody)
        let cache = PatternCache(budget: RegexBudget(clock: { .zero }))
        let peek = StreamingBodyEvaluator.evaluate(
            data: Data(body.utf8), headers: headers, plan: plan, cache: cache, allowEarlyExit: false)

        let target = HTTPMessageTarget(scheme: "https", host: "a.test", port: 443, method: "GET", pathAndQuery: "/")
        let sIn = ConditionInput(target: target, response: (200, headers), responseBody: peek)
        let refIn = ConditionInput(target: target, response: (200, headers), responseBody: .text(body))

        for row in rows {
            let got = ConditionGroup(rows: [row]).evaluate(sIn, allowance: RegexAllowance(), cache: cache)
            let want = ConditionGroup(rows: [row]).evaluate(refIn, allowance: RegexAllowance(), cache: cache)
            #expect(got == want, "regex mismatch for \(row.value)")
        }
    }

    @Test func streamingRegexRespectsBodyBudgetAndCircuitBreaker() {
        let clock = StepClock()
        let cache = PatternCache(budget: RegexBudget(clock: { .zero }), bodyBudget: clock.budget)
        let slowRow = ConditionRow(field: .responseBody, op: .regex, value: "(a|aa)+c", caseSensitive: true)
        let plan = BodyMatchPlan(group: ConditionGroup(rows: [slowRow]), field: .responseBody)
        let slowData = Data((String(repeating: "a", count: 60) + "b").utf8)
        let headers = [header("Content-Type", "text/plain")]
        let target = HTTPMessageTarget(scheme: "https", host: "a.test", port: 443, method: "GET", pathAndQuery: "/")

        for _ in 0..<3 {
            let peek = StreamingBodyEvaluator.evaluate(data: slowData, headers: headers, plan: plan, cache: cache, allowEarlyExit: false)
            let verdict = ConditionGroup(rows: [slowRow]).evaluate(
                ConditionInput(target: target, response: (200, headers), responseBody: peek),
                allowance: RegexAllowance(), cache: cache)
            #expect(verdict.result == .patternTimedOut)
        }
        let disabledPeek = StreamingBodyEvaluator.evaluate(data: slowData, headers: headers, plan: plan, cache: cache, allowEarlyExit: false)
        let disabledVerdict = ConditionGroup(rows: [slowRow]).evaluate(
            ConditionInput(target: target, response: (200, headers), responseBody: disabledPeek),
            allowance: RegexAllowance(), cache: cache)
        #expect(disabledVerdict.result == .patternDisabled)
    }

    // MARK: - Spec 5.5.5 Materialization & Early Exit

    @Test func spec555MaterializesWithinRewriteCapAndDropsAboveCap() async throws {
        let limits = RulesLimits(rewriteBodyBytes: 64, conditionBodyBytes: 4096)
        let markID = UUID()
        let rules = [
            Rule(
                name: "rewrite",
                order: 0,
                conditions: ConditionGroup(),
                actions: [RuleAction(.rewriteBody(direction: .response, BodyRewriteAction(find: "old", replacement: "new")))]
            ),
            Rule(
                id: markID,
                name: "match-rewritten",
                order: 1,
                conditions: ConditionGroup(rows: [ConditionRow(field: .responseBody, op: .contains, value: "new")]),
                actions: [RuleAction(.mark(MarkAction(background: "#FF3B30")))]
            ),
            Rule(
                name: "match-original",
                order: 2,
                conditions: ConditionGroup(rows: [ConditionRow(field: .responseBody, op: .contains, value: "old")]),
                actions: [RuleAction(.comment(CommentAction(mode: .set, text: "orig")))]
            ),
        ]
        let snapshot = RuleSnapshot(revision: 1, rules: rules)
        let plan = snapshot.bodyMatchPlan(for: .response)
        #expect(plan.hasUpstreamRewriteRule)

        let headers = [header("Content-Type", "text/plain")]

        // 1. Body <= rewriteBodyBytes (64 B): materializes `.text`, later rule sees rewritten `"new"`.
        let smallBody = Data("hello old world".utf8)
        let smallPeek = StreamingBodyEvaluator.evaluate(
            data: smallBody, headers: headers, plan: plan, limits: limits,
            materializeWithinRewriteCap: true, allowEarlyExit: false)
        #expect(smallPeek == .text("hello old world"))

        let target = HTTPMessageTarget(scheme: "https", host: "a.test", port: 443, method: "GET", pathAndQuery: "/")
        let p1 = try RuleEvaluator.request(.request(target, headers: []), snapshot: snapshot, limits: limits)
        let p2Small = try RuleEvaluator.response(
            .response(status: 200, reason: "OK", headers: headers), after: p1, snapshot: snapshot,
            limits: limits, responseBody: smallPeek)
        #expect(p2Small.matches.ruleIDs.contains(markID))

        // 2. Body > rewriteBodyBytes (64 B) but <= conditionBodyBytes (4096 B): drops buffer, finishes as `.evaluated`.
        let largeBody = Data((String(repeating: "x", count: 200) + "old" + String(repeating: "y", count: 200)).utf8)
        let largePeek = StreamingBodyEvaluator.evaluate(
            data: largeBody, headers: headers, plan: plan, limits: limits,
            materializeWithinRewriteCap: true, allowEarlyExit: false)
        guard case .evaluated(let report) = largePeek else {
            Issue.record("expected .evaluated when exceeding rewriteBodyBytes, got \(largePeek)")
            return
        }
        #expect(report.results[BodyPredicateKey(op: .contains, value: "old", caseSensitive: false)] == .matched)
        #expect(report.results[BodyPredicateKey(op: .contains, value: "new", caseSensitive: false)] == .noMatch)
    }

    @Test func earlyExitStopsOnFirstChunkHit() {
        let row = ConditionRow(field: .responseBody, op: .contains, value: "EARLY_HIT", caseSensitive: true)
        let plan = BodyMatchPlan(group: ConditionGroup(rows: [row]), field: .responseBody)
        let headers = [header("Content-Type", "text/plain")]
        let evaluator = StreamingBodyEvaluator(headers: headers, plan: plan, allowEarlyExit: true)

        let chunk1 = Data("prefix EARLY_HIT suffix".utf8)
        let outcome = evaluator.feed(chunk1)
        guard case .earlyDecided(.evaluated(let report)) = outcome else {
            Issue.record("expected earlyDecided on chunk 1, got \(outcome)")
            return
        }
        #expect(report.results[BodyPredicateKey(op: .contains, value: "EARLY_HIT", caseSensitive: true)] == .matched)
        // finish() returns the exact same early-decided peek without failing on unfed trailing data.
        #expect(evaluator.finish() == .evaluated(report))
    }

    // MARK: - BodyNeedAssessment

    @Test func bodyNeedAssessmentDistinguishesObservationHoldMaterializationAndEarlyExit() throws {
        let reqHead = HTTPMessageHead.request(
            HTTPMessageTarget(scheme: "https", host: "a.test", port: 443, method: "POST", pathAndQuery: "/api"),
            headers: [header("Content-Type", "application/json")])
        let respHead = HTTPMessageHead.response(status: 200, reason: "OK", headers: [header("Content-Type", "application/json")])
        let mark = RuleAction(.mark(MarkAction(background: "#FF3B30")))
        let hide = RuleAction(.hide)
        let close = RuleAction(.closeConnection(.reset))

        // Pure mark observation on contains -> no pre-forward hold, early decision allowed.
        let observeSnap = RuleSnapshot(revision: 1, rules: [
            Rule(name: "obs", conditions: ConditionGroup(rows: [
                ConditionRow(field: .requestBody, op: .contains, value: "vip"),
            ]), actions: [mark])
        ])
        let obsAssess = RuleEvaluator.assessRequestBodyNeed(reqHead, snapshot: observeSnap, facts: ExchangeFacts())
        #expect(obsAssess == BodyNeedAssessment(
            needsBody: true, requiresPreForwardHold: false, needsMaterializedText: false, allowsEarlyDecision: true))

        // Request-point `.hide` requires pre-forward hold (publication hold).
        let hideSnap = RuleSnapshot(revision: 1, rules: [
            Rule(name: "hide", conditions: ConditionGroup(rows: [
                ConditionRow(field: .requestBody, op: .contains, value: "secret"),
            ]), actions: [hide])
        ])
        let hideAssess = RuleEvaluator.assessRequestBodyNeed(reqHead, snapshot: hideSnap, facts: ExchangeFacts())
        #expect(hideAssess.needsBody && hideAssess.requiresPreForwardHold && hideAssess.allowsEarlyDecision)

        // Transport action + endsWith -> requiresPreForwardHold, disallows early decision.
        let blockSnap = RuleSnapshot(revision: 1, rules: [
            Rule(name: "block", conditions: ConditionGroup(rows: [
                ConditionRow(field: .requestBody, op: .endsWith, value: "END"),
            ]), actions: [close])
        ])
        let blockAssess = RuleEvaluator.assessRequestBodyNeed(reqHead, snapshot: blockSnap, facts: ExchangeFacts())
        #expect(blockAssess == BodyNeedAssessment(
            needsBody: true, requiresPreForwardHold: true, needsMaterializedText: false, allowsEarlyDecision: false))

        // Upstream response rewrite before response body reader -> needsMaterializedText == true, allowsEarlyDecision == false.
        let rewriteSnap = RuleSnapshot(revision: 1, rules: [
            Rule(name: "rw", order: 0, conditions: ConditionGroup(), actions: [
                RuleAction(.rewriteBody(direction: .response, BodyRewriteAction(find: "a", replacement: "b")))
            ]),
            Rule(name: "read", order: 1, conditions: ConditionGroup(rows: [
                ConditionRow(field: .responseBody, op: .contains, value: "b")
            ]), actions: [mark]),
        ])
        let p1 = try RuleEvaluator.request(reqHead, snapshot: rewriteSnap)
        let respAssess = RuleEvaluator.assessResponseBodyNeed(respHead, after: p1, snapshot: rewriteSnap, facts: ExchangeFacts())
        #expect(respAssess == BodyNeedAssessment(
            needsBody: true, requiresPreForwardHold: false, needsMaterializedText: true, allowsEarlyDecision: false))
    }

    // MARK: - RuleEvaluator.completion with .evaluated & custom limits

    @Test func completionEvaluatesPrecomputedBodyReportAndHonorsLimits() throws {
        let ruleID = UUID()
        let snapshot = RuleSnapshot(revision: 3, rules: [
            Rule(
                id: ruleID,
                name: "complete-body",
                conditions: ConditionGroup(rows: [
                    ConditionRow(field: .responseBody, op: .contains, value: "needle", caseSensitive: true),
                    ConditionRow(field: .durationMs, op: .greaterOrEqual, value: "10"),
                ]),
                actions: [RuleAction(.mark(MarkAction(background: "#007AFF")))]
            )
        ])
        let plan = snapshot.bodyMatchPlan(for: .response)
        let headers = [header("Content-Type", "text/plain")]
        let respPeek = StreamingBodyEvaluator.evaluate(
            data: Data("some needle here".utf8), headers: headers, plan: plan, allowEarlyExit: true)
        guard case .evaluated = respPeek else {
            Issue.record("expected .evaluated")
            return
        }
        let target = HTTPMessageTarget(scheme: "https", host: "a.test", port: 443, method: "GET", pathAndQuery: "/")
        let customLimits = RulesLimits(conditionBodyBytes: 128)
        let p1 = try RuleEvaluator.request(.request(target, headers: []), snapshot: snapshot, limits: customLimits)
        let p2 = try RuleEvaluator.response(
            .response(status: 200, reason: "OK", headers: headers), after: p1, snapshot: snapshot,
            limits: customLimits, responseBody: respPeek)
        let p3 = RuleEvaluator.completion(
            after: p1, response: p2, snapshot: snapshot, facts: ExchangeFacts(),
            completion: CompletionFacts(state: .completed, durationMilliseconds: 25, responseWireBytes: 16),
            limits: customLimits)
        #expect(p3.matches.ruleIDs == [ruleID])
        #expect(p3.annotations.count == 1)
    }

    // MARK: - LiveMatcher Disk-Streaming, Head-Pruning & Concurrency

    @Test func liveMatcherStreamsSpilledRawAndGzipBodiesAndMatchesConcurrently() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pw-stream-live-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1.4 MiB raw spilled body with needle near the end.
        let rawPayload = Data((String(repeating: "a", count: 1_400_000) + "NEEDLE_RAW_END").utf8)
        let rawRef = try makeSpilledBody(in: dir, bytes: rawPayload)
        if case .managed(let handle) = rawRef { #expect(handle.isOnDisk) }

        // 1.4 MiB gzip-compressed spilled body (use noisy data so even compressed > 1 MiB -> spilled to disk!).
        var gzipPlain = noisyText(bytes: 1_500_000, seed: 99)
        gzipPlain.append(Data("NEEDLE_GZIP_TAIL".utf8))
        let gzipWire = TestCompression.gzip(gzipPlain)
        #expect(gzipWire.count > 1_048_576, "fixture must spill to disk")
        let gzipRef = try makeSpilledBody(in: dir, bytes: gzipWire)
        if case .managed(let handle) = gzipRef { #expect(handle.isOnDisk) }

        // Pruned flow whose file does not even exist on disk: head condition rules it out before opening file!
        let missingURL = dir.appendingPathComponent("does-not-exist.bin")
        let prunedFlow = makeFlow(
            id: 1, host: "other.test",
            responseHeaders: [header("Content-Type", "text/plain")],
            responseBody: .file(missingURL, size: 2_000_000))
        let rawFlow = makeFlow(
            id: 2, host: "match.test",
            responseHeaders: [header("Content-Type", "text/plain")],
            responseBody: rawRef)
        let gzipFlow = makeFlow(
            id: 3, host: "match.test",
            responseHeaders: [header("Content-Type", "text/plain"), header("Content-Encoding", "gzip")],
            responseBody: gzipRef)
        let truncatedFlow = makeFlow(
            id: 4, host: "match.test",
            responseHeaders: [header("Content-Type", "text/plain")],
            responseBody: .memory(Data("NEEDLE".utf8)),
            responseState: .truncated)

        // Build > 100 flows so `evaluateConcurrent` exercises multi-worker chunking & deterministic order.
        var flows: [Flow] = [prunedFlow, rawFlow, gzipFlow, truncatedFlow]
        for id in 5...150 {
            let matches = (id % 10 == 0)
            let body = matches ? Data("hit NEEDLE_RAW_END".utf8) : Data("miss".utf8)
            flows.append(makeFlow(id: id, host: "match.test", responseBody: .memory(body)))
        }

        let conditions = ConditionGroup(mode: .all, rows: [
            ConditionRow(field: .host, op: .equals, value: "match.test"),
            ConditionRow(field: .responseBody, op: .regex, value: "NEEDLE_(RAW_END|GZIP_TAIL)", caseSensitive: true),
        ])

        let syncReport = LiveMatcher.evaluate(conditions, over: flows)
        let asyncReport = await LiveMatcher.evaluateConcurrent(conditions, over: flows, maxConcurrency: 4)

        let expectedIDs = [2, 3] + stride(from: 10, through: 150, by: 10)
        #expect(syncReport.matchedIDs == expectedIDs)
        #expect(syncReport.scanned == flows.count)
        // Only flow 4 (truncated) was skipped; flow 1 was head-pruned before reading its missing file!
        #expect(syncReport.skippedLargeBodies == 1)
        #expect(asyncReport == syncReport)
    }

    @Test func revokedLeaseReportsBodySkippedUnavailable() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pw-revoke-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FlowStore(bodyDirectory: dir)
        let capture = store.makeBodyCapture()
        capture.append(Array(repeating: UInt8(ascii: "a"), count: 100))
        let body = try #require(capture.finish().body)
        let lease = try body.openReadLease()
        lease.cancel()

        let plan = BodyMatchPlan(
            group: ConditionGroup(rows: [ConditionRow(field: .responseBody, op: .contains, value: "a")]),
            field: .responseBody)
        let peek = StreamingBodyEvaluator.evaluate(
            lease: lease, offset: 0, count: 100, headers: [header("Content-Type", "text/plain")], plan: plan)
        #expect(peek == .skipped(.bodySkippedUnavailable))
    }
}
