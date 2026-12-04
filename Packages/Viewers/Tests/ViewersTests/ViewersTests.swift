import AppKit
import Compression
import Foundation
import Localization
@testable import ProxyWomanCore
import SwiftUI
import Testing

private func D(_ s: String) -> Data { Data(s.utf8) }
private func cmp(_ b: Data, _ a: compression_algorithm = COMPRESSION_ZLIB) -> Data {
  var o = [UInt8](repeating: 0, count: b.count + 1024)
  return Data(o[0..<b.withUnsafeBytes { compression_encode_buffer(&o, o.count, $0.bindMemory(to: UInt8.self).baseAddress!, b.count, nil, a) }])
}

@Suite(.serialized) struct ViewersTests {
  init() { L10n.pinLanguageForTesting("zh-Hans") }

  @Test func codecsHexJWTAndJSONParser() throws {
    let bd = BodyDecoder.decode, hi = D("hello"), def = cmp(hi), br = cmp(hi, COMPRESSION_BROTLI)
    let gz = Data([31, 139, 8, 0, 0, 0, 0, 0, 0, 3, 203, 72, 205, 201, 201, 7, 0, 134, 166, 16, 54, 5, 0, 0, 0])
    let fn = Data([31, 139, 8, 8, 0, 0, 0, 0, 0, 3, 97, 0]) + gz.suffix(from: 10)
    #expect(bd(gz, " X-GZip ", 1_000) == .init(data: hi, encoding: "gzip", error: nil) && bd(hi, " identity ", 1_000) == .init(data: hi, encoding: nil, error: nil))
    for (b, e) in [(fn, "gzip"), (br, "br"), (cmp(gz, COMPRESSION_BROTLI), "gzip, br"), (Data([0x78, 0x9c]) + def + Data(count: 4), "deflate"), (def, "deflate")] { #expect(bd(b, e, 1_000).data == hi) }
    var bad = gz
    bad[10] ^= 0xff
    let big = cmp(Data(repeating: 122, count: 10_000))
    #expect(bd(bad, "gzip", 1_000).error == "解压失败（gzip）" && bd(gz, "zstd, gzip", 1_000).error == "暂不支持的压缩格式：zstd")
    #expect(bd(big, "deflate", 5_000).error != nil && bd(big, "deflate", 10_000).error == nil && BodyDecoder.outputLimit == 104_857_600)
    for (b, ct, w) in [(Data([0xD6, 0xD0, 0xCE, 0xC4]), "text/plain; charset=gbk", "中文"), (Data([255, 254, 253, 128]), nil, nil),
      (Data([0xef, 0xbb, 0xbf]) + D("hi"), "text/plain", "hi"), (Data([0xe9]), "text/html; Charset=ISO-8859-1", "é")] as [(Data, String?, String?)] { #expect(TextDecoding.string(from: b, contentType: ct) == w) }
    #expect(HexDump.format(Data()) == "" && HexDump.format(D("0123456789abcdef")).contains("|0123456789abcdef|") && HexDump.format(Data(repeating: 65, count: 32), maxBytes: 16).hasSuffix("…（已截断，共 32 字节）"))
    let tok = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiI0MiIsIm5hbWUiOiJBZGEiLCJpYXQiOjE3MDAwMDAwMDAsImV4cCI6MTcwMDAwMzYwMH0.c2lnbmF0dXJl"
    let jwt = try #require(JWTDecoder.decode(tok, source: "A"))
    #expect(jwt.algorithm == "HS256" && jwt.payload.contains("\"Ada\"") && jwt.isExpired(now: .init(timeIntervalSince1970: 1_700_003_600)) && !jwt.isExpired(now: .init(timeIntervalSince1970: 1_700_000_001)))
    #expect(JWTDecoder.decode("eyJhbGciOiJub25lIn0.eyJhIjoxfQ.", source: "X")?.algorithm == "none" && JWTDecoder.find(in: [("A", "Bearer \(tok)"), ("C", tok), ("H", "a.b.c")]).map(\.source) == ["A"])
    func pj(_ s: String) throws(JSONParseError) -> JSONNode { try JSONParser.parse(D(s)) }
    func rep(_ s: String, _ n: Int) -> String { String(repeating: s, count: n) }
    if case .object(let kv) = try pj(#"{"b":1,"a":2,"b":[1e10,-0]}"#) { #expect(kv.map(\.key) == ["b", "a", "b"]) } else { Issue.record("obj") }
    let rt = try pj(#"{"b":[1,2.5e3,"é😀\"\\\b\f\r\t\n\u0000",null,{}],"a":false}"#), jb = try JSONParser.parse(Data([0xef, 0xbb, 0xbf]) + D("[1]"))
    #expect(try pj(#"{"a":1,"b":2}"#) != pj(#"{"b":2,"a":1}"#) && jb == .array([.number("1")]) && (try pj(rt.prettyPrinted())) == rt && (try pj("[1]").prettyPrinted(indent: 4)) == "[\n    1\n]")
    for b in ["", "01", "[1,]", "{a:1}", "{} x", #""\x""#, #""\ud83d""#] { #expect(throws: JSONParseError.self) { try pj(b) } }
    #expect(#expect(throws: JSONParseError.self) { try pj("{\"a\":}") }?.offset == 5)
    _ = try pj(rep("[", 512) + rep("]", 512))
    #expect(throws: JSONParseError.self) { try pj(rep("[", 513) + rep("]", 513)) }
    let ok = UILock(initialState: false), done = DispatchSemaphore(value: 0), deep = D(rep(#"{"a":"#, 512) + "null" + rep("}", 512))
    let th = Thread { if let a = try? JSONParser.parse(deep), a.prettyPrinted().utf8.count > 512 { ok.withLock { $0 = true } }
      done.signal() }
    th.stackSize = 512 * 1024
    th.start()
    done.wait()
    if case .array(let arr) = try pj("[" + (0..<10_000).map(String.init).join(",") + "]") { #expect(arr.count == 10_000) }
    #expect(ok.withLock { $0 })
  }

  @MainActor @Test func bodyContentRawWrapAndWebSocketPrepared() async throws {
    func bc(_ d: Data, _ ct: String? = nil, _ e: String? = nil, tr: Bool = false) -> BodyContent { .make(data: d, contentType: ct, contentEncoding: e, isTruncated: tr) }
    func pb(_ ct: String? = nil, tr: Bool = false) throws -> PreparedBody { try .prepare(data: D("42"), contentType: ct, contentEncoding: nil, isCaptureTruncated: tr) }
    let js = D(#"{"z":1,"a":{"m":[true,null]},"b":"x"}"#), c = bc(cmp(js), "application/json", "deflate")
    #expect(c.data == js && c.defaultMode == .json && c.modes == [.json, .text, .hex] && c.jsonRoots?.map(\.label) == ["z", "a", "b"])
    #expect(ViewerBodyMode.allCases.map(\.title) == ["JSON", "原文", "Hex", "图片"] && bc(D("42"), "application/json").jsonRoots?.first?.summary == "42")
    #expect(try pb("application/json").hasJSONTree && !pb(tr: true).hasJSONTree)
    await #expect(throws: CancellationError.self) { _ = try await Task.detached { withUnsafeCurrentTask { $0?.cancel() }
      return try PreparedBody.prepare(data: D("42"), contentType: nil, contentEncoding: nil) }.value }
    let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
    #expect(bc(png, "image/png").image?.pixelWidth == 1 && bc(png, "image/png", tr: true).image == nil)
    #expect(bc(D(String(repeating: "中", count: BodyContent.textLimit / 3 + 10)), "text/plain").isTextTruncated && bc(Data([255, 254, 0, 195]), "application/octet-stream").defaultMode == .hex)
    #expect(BodyContent.truncationNotice(displayTruncated: true, captureTruncated: false, recordedBytes: 1, isEncoded: true) == "正文过大，仅显示前 100 MB（未解压）")
    let rs = JSONTreeItem.roots(for: try JSONParser.parse(D(#"{"s":"a\"b","n":1.50,"o":{},"a":[1]}"#)))
    #expect(rs[0].copyText == "a\"b" && rs[1].copyText == "1.50" && rs[2].children == nil && rs[3].children?.first?.label == "[0]")
    #expect(BodyView(data: js, contentType: nil, contentEncoding: nil) != BodyView(data: js, contentType: nil, contentEncoding: nil, style: .init(fontSize: 16)))
    func rv(_ w: Bool) -> RawTextView { .init(text: String(repeating: "wrap 中文 50% ", count: 40), style: .init(fontSize: 18, monospaced: true, wrapsLines: w, showsInvisibles: true)) }
    let hv = NSHostingView(rootView: rv(false))
    hv.frame = .init(x: 0, y: 0, width: 414, height: 300)
    hv.layoutSubtreeIfNeeded()
    func find<T: NSView>(_ t: T.Type, _ v: NSView) -> T? { (v as? T) ?? v.subviews.lazy.compactMap { find(t, $0) }.first }
    func lns(_ tv: NSTextView) throws -> Int { let lm = try #require(tv.layoutManager)
      lm.ensureLayout(for: try #require(tv.textContainer))
      var n = 0
      lm.enumerateLineFragments(forGlyphRange: .init(location: 0, length: lm.numberOfGlyphs)) { _, _, _, _, _ in n += 1 }
      return n }
    let sc = try #require(find(NSScrollView.self, hv)), tv = try #require(sc.documentView as? NSTextView), l0 = try lns(tv)
    tv.setSelectedRange(.init(location: 5, length: 10))
    hv.rootView = rv(true)
    hv.layoutSubtreeIfNeeded()
    let l1 = try lns(tv)
    #expect(l0 == 1 && l1 > 1 && !sc.hasHorizontalScroller && tv.selectedRange() == .init(location: 5, length: 10) && tv.layoutManager?.showsInvisibleCharacters == true)
    let st = FlowStore(bodyDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    let fid = st.begin { .init(id: $0, scheme: "http", method: "GET", host: "s.test", port: 80, path: "/ws") }
    let tok = try #require(st.beginWebSocket(flowID: fid, handshake: .init())), sp = try #require(st.webSocketCaptureStamp(token: tok))
    var eid: UInt64 = 0
    func ws(_ b: Data, _ ig: WebSocketIntegrity = .transportComplete, ab: Bool = false, k: WebSocketPayloadKind = .application) async throws -> WebSocketPreparedPayload {
      eid += 1
      var r = WebSocketEventMetadata(id: eid, order: .init(ingressSequence: sp.ingressSequence, offset: UInt32(eid)), direction: .clientToServer, kind: .text)
      (r.completedAt, r.captureAbandoned, r.integrity, r.utf8, r.decodedBytes) = (ab ? nil : Date(), ab, ig, .valid, UInt64(b.count))
      let cl = try #require(st.makeWebSocketAccumulator(token: tok, eventID: eid, epoch: sp.epoch, kind: k))
      _ = cl.append(b, expectedEpoch: sp.epoch)
      let pl = cl.take(kind: k, complete: !ab, truncated: ig == .captureTruncated)
      _ = st.publishWebSocket(k == .application ? .init(metadata: r, stamp: sp, application: pl) : .init(metadata: r, stamp: sp, wirePayload: pl), token: tok, captureEpoch: sp.epoch)
      let ev = try #require(st.webSocketPage(token: tok, after: nil, limit: 10)?.rows.last)
      return await WebSocketPreparedPayload.prepare(snapshot: try #require(st.webSocketPayload(token: tok, eventID: eid, kind: k, maxBytes: 262_144)), event: ev, kind: k, attemptBinaryUTF8: k == .wirePayload) }
    let cut = try await ws(Data([0x61, 0xE4, 0xB8]), .captureTruncated), wire = try await ws(D("{}"), k: .wirePayload)
    let big = try await ws(Data(repeating: 97, count: 300_000), ab: true), ok = try await ws(D("{}"))
    #expect(cut.text == "a" && cut.status == .truncated && wire.text == "{}" && wire.json == nil && big.displayTruncated && big.status == .incomplete && ok.json != nil)
  }
}
