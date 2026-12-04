import AppKit
import ImageIO
import Localization
import SwiftUI
private func fmtBytes(_ n: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file) }
struct ViewerStyle: Equatable, Sendable {
  var fontSize: Double = 12, monospaced = true, wrapsLines = true, showsInvisibles = false
  var font: Font { .system(size: fontSize, design: monospaced ? .monospaced : .default) }
  var nsFont: NSFont { monospaced ? .monospacedSystemFont(ofSize: fontSize, weight: .regular) : .systemFont(ofSize: fontSize) }
}
enum ViewerBodyMode: String, CaseIterable, Identifiable, Sendable {
  case json, text, hex, image
  var id: Self { self }
  var title: String { let k = switch self { case .json: "bodyContent.jsonMode" case .text: "common.raw" case .hex: "bodyContent.hexMode" case .image: "bodyContent.image" }
    return L(k) }
}
struct BodyKey: Equatable, Sendable { var count: Int, ct, enc: String?, tr, capTr: Bool }
struct BodyContent: Sendable {
  static let textLimit = 2 * 1024 * 1024, jsonLimit = 10 * 1024 * 1024, imageMaxPixelSize = 4096
  var data: Data, isTruncated = false, isTextTruncated = false, decodeError: String? = nil, text: String? = nil, json: JSONNode? = nil, jsonRoots: JSONKids? = nil, image: (cg: CGImage, pixelWidth: Int, h: Int)? = nil
  var modes: [ViewerBodyMode] { (json != nil ? [.json] : []) + [.text, .hex] + (image != nil ? [.image] : []) }
  var defaultMode: ViewerBodyMode { image != nil ? .image : json != nil ? .json : text != nil ? .text : .hex }
  static func truncationNotice(displayTruncated: Bool, captureTruncated: Bool, recordedBytes: Int, isEncoded: Bool, localizer: Localizer = l10n) -> String? {
    if displayTruncated { return localizer.format(isEncoded ? "bodyContent.encodedDisplayLimit" : "bodyContent.displayLimit", arguments: [BodyView.displayLimit / 1024 / 1024]) }
    return captureTruncated ? localizer.format(isEncoded ? "bodyContent.encodedCaptureLimit" : "bodyContent.captureLimit", arguments: [recordedBytes, fmtBytes(recordedBytes)]) : nil }
  static func make(data raw: Data, contentType: String?, contentEncoding: String?, isTruncated: Bool = false) -> BodyContent {
    guard !cancelled else { return Self(data: raw) }
    guard !raw.isEmpty else { return Self(data: raw, text: "") }
    if isTruncated { var c = Self(data: raw, isTruncated: true)
      (c.text, c.isTextTruncated) = decText(raw, contentType)
      return c }
    let dec = BodyDecoder.decode(raw, contentEncoding: contentEncoding)
    var c = Self(data: dec.data, decodeError: dec.error)
    guard !cancelled else { return c }
    if dec.data.count <= jsonLimit, let n = try? JSONParser.parse(dec.data) { guard !cancelled else { return c }
      c.jsonRoots = JSONTreeItem.roots(for: n)
      if case .object = n { c.json = n } else if case .array = n { c.json = n } }
    guard !cancelled else { return c }
    (c.text, c.isTextTruncated) = c.json.map { trimUTF8($0.prettyPrinted()) } ?? decText(dec.data, contentType)
    if !cancelled { c.image = mkImage(dec.data) }
    return c }
  static func decText(_ d: Data, _ ct: String?) -> (String?, Bool) { guard d.count > textLimit else { return (TextDecoding.string(from: d, contentType: ct), false) }
    for b in 0..<4 { if let t = TextDecoding.string(from: d.prefix(textLimit - b), contentType: ct) { return (t, true) } }
    return (nil, false) }
  static func trimUTF8(_ t: String) -> (String, Bool) { let u = t.utf8
    guard u.count > textLimit else { return (t, false) }
    var e = u.index(u.startIndex, offsetBy: textLimit)
    while e > u.startIndex, UTF8.isContinuation(u[e]) { e = u.index(before: e) }
    return (String(t[..<e]), true) }
  static func mkImage(_ d: Data) -> (CGImage, Int, Int)? {
    guard let s = CGImageSourceCreateWithData(d as CFData, nil), CGImageSourceGetCount(s) > 0, let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any],
      let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int else { return nil }
    let o: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: min(imageMaxPixelSize, max(w, h))]
    return CGImageSourceCreateThumbnailAtIndex(s, 0, o as CFDictionary).map { ($0, w, h) } }
}
struct PreparedBody: Sendable {
  let content: BodyContent, key: BodyKey
  var hasJSONTree: Bool { content.decodeError == nil && content.jsonRoots != nil }
  static func prepare(data: Data, contentType: String?, contentEncoding: String?, isTruncated: Bool = false, isCaptureTruncated: Bool = false) throws -> PreparedBody {
    try Task.checkCancellation()
    let c = BodyContent.make(data: data, contentType: contentType, contentEncoding: contentEncoding, isTruncated: isTruncated || isCaptureTruncated)
    try Task.checkCancellation()
    return Self(content: c, key: .init(count: data.count, ct: contentType, enc: contentEncoding, tr: isTruncated, capTr: isCaptureTruncated)) }
}
struct BodyView: View, Equatable {
  nonisolated static let displayLimit = 100 * 1024 * 1024
  let data: Data, key: BodyKey, style: ViewerStyle, treeOnly: Bool, prepared: PreparedBody?
  @State var ui = (c: BodyContent?.none, mode: ViewerBodyMode.text, gen: 0)
  init(data: Data, contentType: String?, contentEncoding: String?, isTruncated: Bool = false, isCaptureTruncated: Bool = false, style: ViewerStyle = .init(), treeOnly: Bool = false) {
    (self.data, prepared, self.style, self.treeOnly, key) = (data, nil, style, treeOnly, .init(count: data.count, ct: contentType, enc: contentEncoding, tr: isTruncated, capTr: isCaptureTruncated)) }
  init(prepared: PreparedBody, style: ViewerStyle = .init(), treeOnly: Bool = false) { (data, self.prepared, self.style, self.treeOnly, key) = (Data(), prepared, style, treeOnly, prepared.key) }
  nonisolated static func == (l: Self, r: Self) -> Bool { l.key == r.key && l.style == r.style && l.treeOnly == r.treeOnly }
  var body: some View { Group { if key.count == 0 { lTxt("common.empty").sec.fill }
      else if let c = prepared?.content ?? ui.c { vBox {
          if let t = BodyContent.truncationNotice(displayTruncated: key.tr, captureTruncated: key.capTr, recordedBytes: key.count, isEncoded: key.enc != nil) { notice(t) }
          if let e = c.decodeError { notice(e) }
          if !treeOnly { HStack { pick("bodyView.mode", $ui.mode, c.modes.map { ($0, $0.title) }, hide: true).pSeg.fix
              sp
              Text(fmtBytes(c.data.count)).fCall.sec }.pad(8, 4)
            div }
          modeView(c).id(ui.gen).fill }
      } else { ProgressView().fill }
    }.task(id: key) { ui.c = nil
      if let prepared { ui.mode = prepared.content.defaultMode
        return }
      guard key.count > 0 else { return }
      let d = data, k = key
      guard let res = await bgCancel({ try? PreparedBody.prepare(data: d, contentType: k.ct, contentEncoding: k.enc, isTruncated: k.tr, isCaptureTruncated: k.capTr).content }), !cancelled else { return }
      (ui.mode, ui.c) = (res.defaultMode, res)
      ui.gen &+= 1 } }
  @ViewBuilder func modeView(_ c: BodyContent) -> some View {
    switch treeOnly ? .json : ui.mode {
    case .json: if let r = c.jsonRoots { JSONTreeView(roots: r, style: style) } else { lTxt("bodyView.invalidJSON").sec.fill }
    case .text: if let t = c.text { RawTextView(text: t, isTruncated: c.isTextTruncated, style: style) } else { lTxt("bodyView.undecodableText").sec.fill }
    case .hex: HexView(data: c.data, style: style)
    case .image: if let im = c.image { vBox(6) { Image(decorative: im.cg, scale: 1).resizable().aspectRatio(contentMode: .fit).frame(maxWidth: CG(im.cg.width), maxHeight: CG(im.cg.height)).fill
        lTxt("imagePreview.pixelDimensions", im.pixelWidth, im.h).fCall.sec }.pad(8) } } }
  @ViewBuilder func notice(_ t: String) -> some View { Label(t, systemImage: Sym.warn).col(.orange).wide.pad(8, 4)
    div }
}
struct HexView: View {
  let data: Data
  var style = ViewerStyle()
  @State var dump: String?
  var body: some View { var st = style
    st.wrapsLines = false
    return Group { if let dump { RawTextView(text: dump, style: st) } else { ProgressView().fill } }.task(id: data.count) { let d = data, f = await bgTask { HexDump.format(d) }
      if !cancelled { dump = f } } }
}
struct RawTextView: View {
  let text: String
  var isTruncated = false, style = ViewerStyle()
  var body: some View { vBox { if isTruncated { lTxt("rawTextView.textTruncated").fCall.sec.wide.pad(8, 4)
        div }
      MonoTextView(text: text, style: style) } }
}
struct MonoTextView: NSViewRepresentable {
  let text: String, style: ViewerStyle
  final class C { var t: String?, s: ViewerStyle? }
  func makeCoordinator() -> C { C() }
  func makeNSView(context c: Context) -> NSScrollView { let sc = NSScrollView(), tv = NSTextView(usingTextLayoutManager: false)
    (sc.hasVerticalScroller, sc.autohidesScrollers, sc.documentView) = (true, true, tv)
    (tv.isVerticallyResizable, tv.autoresizingMask, tv.isEditable, tv.isSelectable, tv.isRichText) = (true, [.width], false, true, false)
    (tv.usesFindBar, tv.isIncrementalSearchingEnabled, tv.textColor, tv.backgroundColor, tv.textContainerInset) = (true, true, .textColor, .textBackgroundColor, NSSize(width: 4, height: 4))
    apply(tv, sc)
    (tv.string, c.coordinator.t, c.coordinator.s) = (text, text, style)
    return sc }
  func updateNSView(_ sc: NSScrollView, context c: Context) { guard let tv = sc.documentView as? NSTextView else { return }
    let co = c.coordinator
    if co.s != style { apply(tv, sc)
      co.s = style }
    if co.t != text { (tv.string, co.t) = (text, text)
      tv.scroll(.zero) } }
  func apply(_ tv: NSTextView, _ sc: NSScrollView) { let w = style.wrapsLines, big = CG.greatestFiniteMagnitude
    (tv.font, sc.hasHorizontalScroller, tv.isHorizontallyResizable, tv.maxSize) = (style.nsFont, !w, !w, NSSize(width: big, height: big))
    tv.layoutManager?.showsInvisibleCharacters = style.showsInvisibles
    tv.textContainer?.widthTracksTextView = w
    tv.textContainer?.containerSize = NSSize(width: w ? max(sc.contentSize.width, 1) : big, height: big)
    if w, sc.contentSize.width > 0 { tv.setFrameSize(NSSize(width: sc.contentSize.width, height: tv.frame.height)) } }
}
public enum WebSocketPreparedStatus: String, Sendable { case available, invalid, incomplete, truncated, opaque }
public enum WebSocketPayloadDisplayMode: String, CaseIterable, Sendable { case text, hex, json }
public struct WebSocketPreparedPayload: Sendable, Equatable {
  let bytes: Data, text: String?, json: JSONNode?, status: WebSocketPreparedStatus, displayTruncated: Bool
  static func prepare(snapshot sn: WebSocketPayloadSnapshot, event ev: WebSocketEventMetadata, kind: WebSocketPayloadKind = .application, attemptBinaryUTF8: Bool) async -> Self {
    await bgCancel { let bs = Data(sn.bytes.prefix(262_144)), dTr = sn.offset != 0 || sn.totalRetainedBytes > bs.count, int = ev.integrity
      let tr = sn.truncated || int == .captureTruncated || dTr, opq = ev.kind == .opaqueFrame || int == .opaque
      let inc = ev.completedAt == nil || ev.captureAbandoned || !sn.complete || [.incompleteTransport, .partialPaused, .observationStopped].contains(int)
      var st: WebSocketPreparedStatus = opq ? .opaque : int == .invalid || (kind == .application && ev.utf8 == .invalid) ? .invalid : inc ? .incomplete : tr ? .truncated : .available
      var txt: String?
      if (kind == .wirePayload && attemptBinaryUTF8) || (!opq && kind == .application && (ev.kind == .text || attemptBinaryUTF8)) { txt = String(data: bs, encoding: .utf8)
        if txt == nil, tr || inc { for d in 1...min(3, bs.count) { let tail = bs.suffix(d)
            guard let f = tail.first, (0xC2...0xF4).contains(f), tail.dropFirst().allSatisfy({ (0x80...0xBF).contains($0) }) else { continue }
            if d < (f < 0xE0 ? 2 : f < 0xF0 ? 3 : 4), let v = String(data: bs.dropLast(d), encoding: .utf8) { txt = v
              break } } }
        if txt == nil, !tr, !inc { st = .invalid } }
      let ok = kind == .application && ev.kind == .text && ev.utf8 == .valid && int == .transportComplete && !inc && !tr && !ev.lowerBound && sn.offset == 0 && ev.decodedBytes == UInt64(bs.count) && txt != nil && !cancelled
      return Self(bytes: bs, text: txt, json: ok ? try? JSONParser.parse(bs) : nil, status: st, displayTruncated: dTr) } }
}
