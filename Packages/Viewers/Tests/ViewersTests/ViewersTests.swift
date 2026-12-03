import AppKit
import Compression
import FlowStore
import Foundation
import Localization
import os
import SwiftUI
import Testing
@testable import Viewers

struct ProductionChineseTrait: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }
    func provideScope(for test: Test, testCase: Test.Case?, performing fn: @Sendable () async throws -> Void) async throws {
        L10n.pinLanguageForTesting("zh-Hans")
        try await fn()
    }
}
extension Trait where Self == ProductionChineseTrait { static var productionChinese: Self { Self() } }

func compressData(_ input: Data, _ alg: compression_algorithm) -> Data {
    var out = [UInt8](repeating: 0, count: input.count + 1024)
    let n = input.withUnsafeBytes { compression_encode_buffer(&out, out.count, $0.bindMemory(to: UInt8.self).baseAddress!, input.count, nil, alg) }
    return Data(out[0..<n])
}

@Suite(.productionChinese) struct ViewerCoreTests {
    @Test func codecsHexJWTAndJSONParser() throws {
        let gz = Data([0x1f, 0x8b, 0x08, 0, 0, 0, 0, 0, 0, 3, 0xcb, 0x48, 0xcd, 0xc9, 0xc9, 7, 0, 0x86, 0xa6, 0x10, 0x36, 5, 0, 0, 0])
        let hello = Data("hello".utf8), plain = Data("hello hello hello".utf8)
        let rawDef = compressData(plain, COMPRESSION_ZLIB), br = compressData(plain, COMPRESSION_BROTLI)
        let fname = Data([0x1f, 0x8b, 8, 8, 0, 0, 0, 0, 0, 3, 0x61, 0]) + gz.suffix(from: 10)
        #expect(BodyDecoder.decode(gz, contentEncoding: "  X-GZip ") == DecodedBody(data: hello, encoding: "gzip", error: nil))
        #expect(BodyDecoder.decode(fname, contentEncoding: "gzip").data == hello && BodyDecoder.decode(br, contentEncoding: "br").data == plain)
        #expect(BodyDecoder.decode(Data([0x78, 0x9c]) + rawDef + Data([0, 0, 0, 0]), contentEncoding: "deflate").data == plain && BodyDecoder.decode(rawDef, contentEncoding: "deflate").data == plain)
        #expect(BodyDecoder.decode(compressData(gz, COMPRESSION_BROTLI), contentEncoding: "gzip, br").data == hello)
        for enc in [nil, "", " identity "] { #expect(BodyDecoder.decode(hello, contentEncoding: enc) == DecodedBody(data: hello, encoding: nil, error: nil)) }
        var bad = gz
        bad.replaceSubrange(10..<14, with: [0xff, 0xff, 0xff, 0xff])
        #expect(BodyDecoder.decode(bad, contentEncoding: "gzip").error == "解压失败（gzip）" && BodyDecoder.decode(gz, contentEncoding: "zstd, gzip").error == "暂不支持的压缩格式：zstd")
        let big = compressData(Data(repeating: 0x7a, count: 300_000), COMPRESSION_ZLIB)
        #expect(BodyDecoder.decode(big, contentEncoding: "deflate", maxOutputBytes: 100_000).error != nil && BodyDecoder.decode(big, contentEncoding: "deflate", maxOutputBytes: 300_000).error == nil)
        #expect(BodyDecoder.decode(compressData(Data(count: 101 * 1024 * 1024), COMPRESSION_ZLIB), contentEncoding: "deflate").error == "解压后超过 100 MB，已停止")

        let gbk = "中文".data(using: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))))!
        #expect(TextDecoding.string(from: gbk, contentType: "text/plain; charset=gbk") == "中文" && TextDecoding.string(from: gbk, contentType: "text/plain; charset=\"GB2312\"") == "中文")
        #expect(TextDecoding.string(from: Data([0xff, 0xfe, 0xfd, 0x80, 0x81]), contentType: nil) == nil && TextDecoding.string(from: Data([0xef, 0xbb, 0xbf]) + Data("hi".utf8), contentType: "text/plain") == "hi")
        #expect(TextDecoding.string(from: Data([0xe9]), contentType: "text/html; Charset=ISO-8859-1") == "é" && TextDecoding.string(from: Data("é".utf8), contentType: "text/plain; charset=us-ascii") == "é")
        #expect(HexDump.format(Data()) == "" && HexDump.format(Data("0123456789abcdef".utf8)) == "00000000  30 31 32 33 34 35 36 37 38 39 61 62 63 64 65 66  |0123456789abcdef|")
        #expect(HexDump.format(Data(repeating: 0x41, count: 32), maxBytes: 16).split(separator: "\n").last == "…（已截断，共 32 字节）")

        let tok = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiI0MiIsIm5hbWUiOiJBZGEiLCJpYXQiOjE3MDAwMDAwMDAsImV4cCI6MTcwMDAwMzYwMH0.c2lnbmF0dXJl"
        let jwt = try #require(JWTDecoder.decode(tok, source: "Authorization"))
        #expect(jwt.algorithm == "HS256" && jwt.payload.contains("\"name\" : \"Ada\"") && jwt.isExpired(now: Date(timeIntervalSince1970: 1_700_003_600)) && !jwt.isExpired(now: Date(timeIntervalSince1970: 1_700_000_001)))
        #expect(JWTDecoder.find(in: [("Auth", "Bearer \(tok)"), ("Cookie", tok)]).map(\.source) == ["Auth"] && JWTDecoder.find(in: [("H", "abc.def.ghi")]).isEmpty)
        #expect(JWTDecoder.decode("eyJhbGciOiJub25lIn0.eyJhIjoxfQ.", source: "X")?.algorithm == "none")

        func parse(_ s: String) throws(JSONParseError) -> JSONNode { try JSONParser.parse(Data(s.utf8)) }
        if case .object(let kv) = try parse(#"{"b":1,"a":2,"b":[1.0e10,-0,12345678901234567890]}"#) { #expect(kv.map(\.key) == ["b", "a", "b"]) } else { Issue.record("expected object") }
        #expect(try parse(#"{"a":1,"b":2}"#) != parse(#"{"b":2,"a":1}"#) && JSONParser.parse(Data([0xEF, 0xBB, 0xBF]) + Data("[1]".utf8)) == .array([.number("1")]))
        let rt = try parse(#"{"b":[1,2.5e3,"é😀\"\\\b\f\r\t\n\u0000",null,{"q":[]}],"a":false}"#)
        #expect(try parse(rt.prettyPrinted()) == rt && parse("[1]").prettyPrinted(indent: 4) == "[\n    1\n]")
        for b in ["", "01", "1.", ".5", "1e+", "NaN", "[1,]", "{\"a\":1,}", "{a:1}", "tru", "{} x", #""\x""#, #""\u12G4""#, #""\ud83d""#, #""\ude00""#] { #expect(throws: JSONParseError.self) { try parse(b) } }
        #expect(#expect(throws: JSONParseError.self) { try parse("{\"a\":}") }?.offset == 5)
        _ = try parse(String(repeating: "[", count: 512) + String(repeating: "]", count: 512))
        #expect(throws: JSONParseError.self) { try parse(String(repeating: "[", count: 513) + String(repeating: "]", count: 513)) }
        let ok = OSAllocatedUnfairLock(initialState: false), done = DispatchSemaphore(value: 0)
        let t = Thread {
            let d = String(repeating: #"{"a":"#, count: 512) + "null" + String(repeating: "}", count: 512)
            if let a = try? JSONParser.parse(Data(d.utf8)), let b = try? JSONParser.parse(Data(d.utf8)), a == b, a.prettyPrinted().utf8.count > 512 { ok.withLock { $0 = true } }
            done.signal()
        }
        t.stackSize = 512 * 1024
        t.start()
        done.wait()
        let t0 = ContinuousClock.now
        if case .array(let arr) = try parse("[" + (0..<100_000).map(String.init).joined(separator: ",") + "]") { #expect(arr.count == 100_000 && ContinuousClock.now - t0 < .seconds(2)) }
        #expect(ok.withLock { $0 })
    }
}

@MainActor @Suite(.productionChinese) struct ViewerUITests {
    @Test func bodyContentRawWrapAndWebSocketPrepared() async throws {
        let json = Data(#"{"z":1,"a":{"m":[true,null]},"b":"x"}"#.utf8)
        let c = BodyContent.make(data: compressData(json, COMPRESSION_ZLIB), contentType: "application/json", contentEncoding: "deflate")
        #expect(c.data == json && c.defaultMode == .json && c.modes == [.json, .text, .hex] && c.jsonRoots?.map(\.label) == ["z", "a", "b"] && BodyMode.allCases.map(\.title) == ["JSON", "原文", "Hex", "图片"])
        for s in ["true", "42", "\"hi\"", "null"] { #expect(BodyContent.make(data: Data(s.utf8), contentType: "application/json", contentEncoding: nil).jsonRoots?.first?.summary == s) }
        #expect(try PreparedBody.prepare(data: Data("42".utf8), contentType: "application/json", contentEncoding: nil).hasJSONTree && !PreparedBody.prepare(data: Data("42".utf8), contentType: nil, contentEncoding: nil, isCaptureTruncated: true).hasJSONTree)
        await #expect(throws: CancellationError.self) { _ = try await Task.detached { withUnsafeCurrentTask { $0?.cancel() }
            return try PreparedBody.prepare(data: Data("42".utf8), contentType: nil, contentEncoding: nil) }.value }
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let png = rep.representation(using: .png, properties: [:])!
        #expect(BodyContent.make(data: png, contentType: "image/png", contentEncoding: nil).image?.pixelWidth == 2 && BodyContent.make(data: png, contentType: "image/png", contentEncoding: nil, isTruncated: true).image == nil)
        #expect(BodyContent.make(data: Data(String(repeating: "中", count: BodyContent.textLimit / 3 + 10).utf8), contentType: "text/plain", contentEncoding: nil).isTextTruncated)
        #expect(BodyContent.make(data: Data([0xff, 0xfe, 0, 0xc3, 0x28, 0x80]), contentType: "application/octet-stream", contentEncoding: nil).defaultMode == .hex)
        #expect(BodyContent.truncationNotice(displayTruncated: true, captureTruncated: false, recordedBytes: 1, isEncoded: true) == "正文过大，仅显示前 100 MB（未解压）")
        let roots = JSONTreeItem.roots(for: try JSONParser.parse(Data(#"{"s":"a\"b","n":1.50,"o":{},"a":[1]}"#.utf8)))
        #expect(roots[0].copyText == "a\"b" && roots[1].copyText == "1.50" && roots[2].children == nil && roots[3].children?.first?.label == "[0]")
        #expect(BodyView(data: json, contentType: nil, contentEncoding: nil) != BodyView(data: json, contentType: nil, contentEncoding: nil, style: ViewerStyle(fontSize: 16)))

        let body = "{\"w\": \"" + String(repeating: "wrap-marker 中文 50% ", count: 40) + "\"}"
        let host = NSHostingView(rootView: RawTextView(text: body, style: ViewerStyle(fontSize: 18, monospaced: true, wrapsLines: false, showsInvisibles: true)))
        host.frame = NSRect(x: 0, y: 0, width: 414, height: 300)
        host.layoutSubtreeIfNeeded()
        func find<T: NSView>(_ type: T.Type, in v: NSView) -> T? { (v as? T) ?? v.subviews.lazy.compactMap { find(type, in: $0) }.first }
        func lines(_ tv: NSTextView) throws -> Int {
            let lm = try #require(tv.layoutManager), tc = try #require(tv.textContainer)
            lm.ensureLayout(for: tc)
            var n = 0
            lm.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: lm.numberOfGlyphs)) { _, _, _, _, _ in n += 1 }
            return n
        }
        let scroll = try #require(find(NSScrollView.self, in: host)), tv = try #require(scroll.documentView as? NSTextView)
        #expect(try lines(tv) == 1 && scroll.hasHorizontalScroller)
        tv.setSelectedRange(NSRange(location: 5, length: 10))
        host.rootView = RawTextView(text: body, style: ViewerStyle(fontSize: 18, monospaced: true, wrapsLines: true, showsInvisibles: true))
        host.layoutSubtreeIfNeeded()
        #expect(try lines(tv) > 1 && !scroll.hasHorizontalScroller && tv.selectedRange() == NSRange(location: 5, length: 10) && tv.layoutManager?.showsInvisibleCharacters == true)

        func ws(_ bytes: Data, integrity: WebSocketIntegrity = .transportComplete, ab: Bool = false, kind: WebSocketPayloadKind = .application) async throws -> WebSocketPreparedPayload {
            let store = FlowStore(bodyDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
            let fid = store.begin { Flow(id: $0, scheme: "http", method: "GET", host: "synthetic.test", port: 80, path: "/ws") }
            let tok = try #require(store.beginWebSocket(flowID: fid, handshake: .init())), stamp = try #require(store.webSocketCaptureStamp(token: tok))
            var row = WebSocketEventMetadata(id: 1, order: .init(ingressSequence: stamp.ingressSequence, offset: 0), direction: .clientToServer, kind: .text)
            row.completedAt = ab ? nil : Date()
            row.captureAbandoned = ab
            row.integrity = integrity
            row.utf8 = .valid
            row.decodedBytes = UInt64(bytes.count)
            let cell = try #require(store.makeWebSocketAccumulator(token: tok, eventID: 1, epoch: stamp.epoch, kind: kind))
            #expect(cell.append(bytes, expectedEpoch: stamp.epoch))
            let pl = cell.take(kind: kind, complete: !ab, truncated: integrity == .captureTruncated)
            let batch = kind == .application ? WebSocketEventBatch(metadata: row, stamp: stamp, application: pl) : WebSocketEventBatch(metadata: row, stamp: stamp, wirePayload: pl)
            #expect(store.publishWebSocket(batch, token: tok, captureEpoch: stamp.epoch) == .accepted)
            return await WebSocketPreparedPayload.prepare(snapshot: try #require(store.webSocketPayload(token: tok, eventID: 1, kind: kind, maxBytes: 262_144)),
                                                          event: try #require(store.webSocketPage(token: tok, after: nil, limit: 1)?.rows.first), kind: kind, attemptBinaryUTF8: kind == .wirePayload)
        }
        let cut = try await ws(Data([0x61, 0xE4, 0xB8]), integrity: .captureTruncated), wire = try await ws(Data("{}".utf8), kind: .wirePayload)
        let big = try await ws(Data(repeating: 97, count: 300_000), ab: true), ok = try await ws(Data("{}".utf8))
        #expect(cut.text == "a" && cut.status == .truncated && wire.text == "{}" && wire.json == nil && big.displayTruncated && big.status == .incomplete && ok.json != nil)
    }
}
