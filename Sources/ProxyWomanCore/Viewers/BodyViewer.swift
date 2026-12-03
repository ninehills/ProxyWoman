import AppKit
import Foundation
import ImageIO
import Localization
import SwiftUI

public struct ViewerStyle: Equatable, Sendable {
    public var fontSize: Double
    public var monospaced, wrapsLines, showsInvisibles: Bool
    public init(fontSize: Double = 12, monospaced: Bool = true, wrapsLines: Bool = true, showsInvisibles: Bool = false) {
        (self.fontSize, self.monospaced, self.wrapsLines, self.showsInvisibles) = (fontSize, monospaced, wrapsLines, showsInvisibles)
    }
    var font: Font { .system(size: fontSize, design: monospaced ? .monospaced : .default) }
    var nsFont: NSFont { monospaced ? .monospacedSystemFont(ofSize: fontSize, weight: .regular) : .systemFont(ofSize: fontSize) }
}

enum ViewerBodyMode: String, CaseIterable, Identifiable, Sendable {
    case json, text, hex, image
    var id: Self { self }
    var title: String {
        switch self {
        case .json: L10n.string("bodyContent.jsonMode")
        case .text: L10n.string("common.raw")
        case .hex: L10n.string("bodyContent.hexMode")
        case .image: L10n.string("bodyContent.image")
        }
    }
}

struct PreviewImage: Sendable {
    var cgImage: CGImage
    var pixelWidth, pixelHeight: Int
    func dimensionsDescription(localizer: Localizer = L10n.localizer) -> String {
        localizer.format("imagePreview.pixelDimensions", arguments: [pixelWidth, pixelHeight])
    }
}

struct BodyKey: Equatable, Sendable {
    var count: Int
    var contentType, contentEncoding: String?
    var isTruncated, isCaptureTruncated: Bool
}

struct BodyContent: Sendable {
    static let textLimit = 2 * 1024 * 1024, jsonLimit = 10 * 1024 * 1024, imageMaxPixelSize = 4096
    var data: Data
    var isTruncated = false, isTextTruncated = false
    var decodeError, text: String?
    var json: JSONNode?
    var jsonRoots: JSONChildren?
    var image: PreviewImage?
    var modes: [ViewerBodyMode] { (json != nil ? [.json] : []) + [.text, .hex] + (image != nil ? [.image] : []) }
    var defaultMode: ViewerBodyMode { image != nil ? .image : json != nil ? .json : text != nil ? .text : .hex }

    static func truncationNotice(displayTruncated: Bool, captureTruncated: Bool, recordedBytes: Int, isEncoded: Bool, localizer: Localizer = L10n.localizer) -> String? {
        if displayTruncated {
            return localizer.format(isEncoded ? "bodyContent.encodedDisplayLimit" : "bodyContent.displayLimit", arguments: [BodyView.displayLimit / 1024 / 1024])
        }
        guard captureTruncated else { return nil }
        return localizer.format(isEncoded ? "bodyContent.encodedCaptureLimit" : "bodyContent.captureLimit",
                                arguments: [recordedBytes, ByteCountFormatter.string(fromByteCount: Int64(recordedBytes), countStyle: .file)])
    }

    static func make(data raw: Data, contentType: String?, contentEncoding: String?, isTruncated: Bool = false) -> BodyContent {
        guard !Task.isCancelled else { return BodyContent(data: raw) }
        guard !raw.isEmpty else { return BodyContent(data: raw, text: "") }
        guard !isTruncated else {
            var c = BodyContent(data: raw, isTruncated: true)
            (c.text, c.isTextTruncated) = decodeText(raw, contentType: contentType)
            return c
        }
        let dec = BodyDecoder.decode(raw, contentEncoding: contentEncoding)
        var c = BodyContent(data: dec.data, decodeError: dec.error)
        guard !Task.isCancelled else { return c }
        if dec.data.count <= jsonLimit, let node = try? JSONParser.parse(dec.data) {
            guard !Task.isCancelled else { return c }
            c.jsonRoots = JSONTreeItem.roots(for: node)
            if case .object = node { c.json = node } else if case .array = node { c.json = node }
        }
        guard !Task.isCancelled else { return c }
        (c.text, c.isTextTruncated) = c.json.map { truncateUTF8($0.prettyPrinted()) } ?? decodeText(dec.data, contentType: contentType)
        guard !Task.isCancelled else { return c }
        c.image = previewImage(from: dec.data)
        return c
    }

    private static func decodeText(_ data: Data, contentType: String?) -> (String?, Bool) {
        guard data.count > textLimit else { return (TextDecoding.string(from: data, contentType: contentType), false) }
        for b in 0..<4 { if let t = TextDecoding.string(from: data.prefix(textLimit - b), contentType: contentType) { return (t, true) } }
        return (nil, false)
    }

    private static func truncateUTF8(_ text: String) -> (String, Bool) {
        let u = text.utf8
        guard u.count > textLimit else { return (text, false) }
        var end = u.index(u.startIndex, offsetBy: textLimit)
        while end > u.startIndex, UTF8.isContinuation(u[end]) { end = u.index(before: end) }
        return (String(text[..<end]), true)
    }

    private static func previewImage(from data: Data) -> PreviewImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(src) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: min(imageMaxPixelSize, max(w, h)),
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary).map { PreviewImage(cgImage: $0, pixelWidth: w, pixelHeight: h) }
    }
}

public struct PreparedBody: Sendable {
    let content: BodyContent
    let key: BodyKey
    public var hasJSONTree: Bool { content.decodeError == nil && content.jsonRoots != nil }
    public static func prepare(data: Data, contentType: String?, contentEncoding: String?, isTruncated: Bool = false, isCaptureTruncated: Bool = false) throws -> PreparedBody {
        try Task.checkCancellation()
        let content = BodyContent.make(data: data, contentType: contentType, contentEncoding: contentEncoding, isTruncated: isTruncated || isCaptureTruncated)
        try Task.checkCancellation()
        return PreparedBody(content: content, key: BodyKey(count: data.count, contentType: contentType, contentEncoding: contentEncoding,
                                                           isTruncated: isTruncated, isCaptureTruncated: isCaptureTruncated))
    }
}

public struct BodyView: View, Equatable {
    nonisolated public static let displayLimit = 100 * 1024 * 1024
    private let data: Data
    private let key: BodyKey
    private let style: ViewerStyle
    private let treeOnly: Bool
    private let prepared: PreparedBody?
    @State private var content: BodyContent?
    @State private var mode: ViewerBodyMode = .text
    @State private var generation = 0

    public init(data: Data, contentType: String?, contentEncoding: String?, isTruncated: Bool = false,
                isCaptureTruncated: Bool = false, style: ViewerStyle = .init(), treeOnly: Bool = false) {
        (self.data, self.prepared, self.style, self.treeOnly) = (data, nil, style, treeOnly)
        self.key = BodyKey(count: data.count, contentType: contentType, contentEncoding: contentEncoding, isTruncated: isTruncated, isCaptureTruncated: isCaptureTruncated)
    }

    public init(prepared: PreparedBody, style: ViewerStyle = .init(), treeOnly: Bool = false) {
        (self.data, self.prepared, self.style, self.treeOnly, self.key) = (Data(), prepared, style, treeOnly, prepared.key)
    }

    nonisolated public static func == (lhs: BodyView, rhs: BodyView) -> Bool { lhs.key == rhs.key && lhs.style == rhs.style && lhs.treeOnly == rhs.treeOnly }

    public var body: some View {
        Group {
            if key.count == 0 { placeholder(L10n.string("common.empty")) }
            else if let c = prepared?.content ?? content {
                VStack(spacing: 0) {
                    if let t = BodyContent.truncationNotice(displayTruncated: key.isTruncated, captureTruncated: key.isCaptureTruncated,
                                                            recordedBytes: key.count, isEncoded: key.contentEncoding != nil) { notice(t) }
                    if let e = c.decodeError { notice(e) }
                    if !treeOnly {
                        HStack {
                            Picker(L10n.string("bodyView.mode"), selection: $mode) { ForEach(c.modes) { Text($0.title).tag($0) } }
                                .pickerStyle(.segmented).labelsHidden().fixedSize()
                            Spacer()
                            Text(ByteCountFormatter.string(fromByteCount: Int64(c.data.count), countStyle: .file)).font(.callout).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        Divider()
                    }
                    modeView(c).id(generation).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .task(id: key) {
            content = nil
            if let prepared {
                mode = prepared.content.defaultMode
                return
            }
            guard key.count > 0 else { return }
            let d = data, k = key
            let w = Task.detached(priority: .userInitiated) {
                try? PreparedBody.prepare(data: d, contentType: k.contentType, contentEncoding: k.contentEncoding,
                                          isTruncated: k.isTruncated, isCaptureTruncated: k.isCaptureTruncated).content
            }
            guard let res = await withTaskCancellationHandler(operation: { await w.value }, onCancel: { w.cancel() }), !Task.isCancelled else { return }
            (mode, content) = (res.defaultMode, res)
            generation &+= 1
        }
    }

    @ViewBuilder private func modeView(_ c: BodyContent) -> some View {
        switch treeOnly ? .json : mode {
        case .json:
            if let roots = c.jsonRoots { JSONTreeView(roots: roots, style: style) } else { placeholder(L10n.string("bodyView.invalidJSON")) }
        case .text:
            if let t = c.text { RawTextView(text: t, isTruncated: c.isTextTruncated, style: style) } else { placeholder(L10n.string("bodyView.undecodableText")) }
        case .hex: HexView(data: c.data, style: style)
        case .image:
            if let img = c.image {
                VStack(spacing: 6) {
                    Image(decorative: img.cgImage, scale: 1).resizable().aspectRatio(contentMode: .fit)
                        .frame(maxWidth: CGFloat(img.cgImage.width), maxHeight: CGFloat(img.cgImage.height))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Text(img.dimensionsDescription()).font(.callout).foregroundStyle(.secondary)
                }
                .padding(8)
            }
        }
    }

    @ViewBuilder private func notice(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8).padding(.vertical, 4)
        Divider()
    }
    private func placeholder(_ text: String) -> some View { Text(text).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity) }
}

public struct HexView: View {
    private let data: Data
    private let style: ViewerStyle
    @State private var dump: String?
    public init(data: Data, style: ViewerStyle = .init()) { (self.data, self.style) = (data, style) }
    public var body: some View {
        Group {
            if let dump { RawTextView(text: dump, wrapsLines: false, style: style) }
            else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .task(id: data.count) {
            let d = data
            let formatted = await Task.detached(priority: .userInitiated) { HexDump.format(d) }.value
            if !Task.isCancelled { dump = formatted }
        }
    }
}

public struct RawTextView: View {
    private let text: String
    private let isTruncated: Bool
    private let style: ViewerStyle
    public init(text: String, isTruncated: Bool = false, wrapsLines: Bool? = nil, style: ViewerStyle = .init()) {
        (self.text, self.isTruncated) = (text, isTruncated)
        var s = style
        if let wrapsLines { s.wrapsLines = wrapsLines }
        self.style = s
    }
    public var body: some View {
        VStack(spacing: 0) {
            if isTruncated {
                Text(L10n.string("rawTextView.textTruncated")).font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8).padding(.vertical, 4)
                Divider()
            }
            MonospacedTextView(text: text, style: style)
        }
    }
}

private struct MonospacedTextView: NSViewRepresentable {
    let text: String
    let style: ViewerStyle
    final class Coordinator {
        var text: String?
        var style: ViewerStyle?
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView(), tv = NSTextView(usingTextLayoutManager: false)
        (scroll.hasVerticalScroller, scroll.autohidesScrollers, scroll.documentView) = (true, true, tv)
        (tv.isVerticallyResizable, tv.autoresizingMask, tv.isEditable, tv.isSelectable, tv.isRichText) = (true, [.width], false, true, false)
        (tv.usesFindBar, tv.isIncrementalSearchingEnabled, tv.textColor, tv.backgroundColor, tv.textContainerInset) = (true, true, .textColor, .textBackgroundColor, NSSize(width: 4, height: 4))
        applyStyle(to: tv, in: scroll)
        tv.string = text
        (context.coordinator.text, context.coordinator.style) = (text, style)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let tv = scroll.documentView as? NSTextView else { return }
        if context.coordinator.style != style {
            applyStyle(to: tv, in: scroll)
            context.coordinator.style = style
        }
        if context.coordinator.text != text {
            (tv.string, context.coordinator.text) = (text, text)
            tv.scroll(.zero)
        }
    }

    private func applyStyle(to tv: NSTextView, in scroll: NSScrollView) {
        tv.font = style.nsFont
        tv.layoutManager?.showsInvisibleCharacters = style.showsInvisibles
        (scroll.hasHorizontalScroller, tv.isHorizontallyResizable) = (!style.wrapsLines, !style.wrapsLines)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.textContainer?.widthTracksTextView = style.wrapsLines
        tv.textContainer?.containerSize = NSSize(width: style.wrapsLines ? max(scroll.contentSize.width, 1) : .greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        if style.wrapsLines, scroll.contentSize.width > 0 { tv.setFrameSize(NSSize(width: scroll.contentSize.width, height: tv.frame.height)) }
    }
}

public enum WebSocketPreparedStatus: String, Sendable { case available, invalid, incomplete, truncated, opaque }
public enum WebSocketPayloadDisplayMode: String, CaseIterable, Sendable { case text, hex, json }

public struct WebSocketPreparedPayload: Sendable, Equatable {
    public let bytes: Data
    public let text: String?
    public let json: JSONNode?
    public let status: WebSocketPreparedStatus
    public let displayTruncated: Bool

    public static func prepare(snapshot: WebSocketPayloadSnapshot, event: WebSocketEventMetadata, kind: WebSocketPayloadKind = .application, attemptBinaryUTF8: Bool) async -> Self {
        let w = Task.detached(priority: .userInitiated) {
            let bytes = Data(snapshot.bytes.prefix(262_144))
            let displayTruncated = snapshot.offset != 0 || snapshot.totalRetainedBytes > bytes.count
            let truncated = snapshot.truncated || event.integrity == .captureTruncated || displayTruncated
            let incomplete = event.completedAt == nil || event.captureAbandoned || !snapshot.complete
                || [.incompleteTransport, .partialPaused, .observationStopped].contains(event.integrity)
            let opaque = event.kind == .opaqueFrame || event.integrity == .opaque
            var status: WebSocketPreparedStatus = opaque ? .opaque
                : event.integrity == .invalid || (kind == .application && event.utf8 == .invalid) ? .invalid
                : incomplete ? .incomplete : truncated ? .truncated : .available
            var text: String?
            if (kind == .wirePayload && attemptBinaryUTF8) || (!opaque && kind == .application && (event.kind == .text || attemptBinaryUTF8)) {
                text = String(data: bytes, encoding: .utf8)
                if text == nil, truncated || incomplete {
                    for dropped in 1...min(3, bytes.count) {
                        let tail = bytes.suffix(dropped)
                        guard let first = tail.first, (0xC2...0xF4).contains(first), tail.dropFirst().allSatisfy({ (0x80...0xBF).contains($0) }) else { continue }
                        if dropped < (first < 0xE0 ? 2 : first < 0xF0 ? 3 : 4), let valid = String(data: bytes.dropLast(dropped), encoding: .utf8) {
                            text = valid
                            break
                        }
                    }
                }
                if text == nil, !truncated, !incomplete { status = .invalid }
            }
            let eligible = kind == .application && event.kind == .text && event.utf8 == .valid
                && event.integrity == .transportComplete && !incomplete && !truncated && !event.lowerBound
                && snapshot.offset == 0 && event.decodedBytes == UInt64(bytes.count) && text != nil && !Task.isCancelled
            return Self(bytes: bytes, text: text, json: eligible ? try? JSONParser.parse(bytes) : nil, status: status, displayTruncated: displayTruncated)
        }
        return await withTaskCancellationHandler { await w.value } onCancel: { w.cancel() }
    }
}

public struct WebSocketPayloadView: View {
    private let prepared: WebSocketPreparedPayload
    private let mode: WebSocketPayloadDisplayMode
    public init(prepared: WebSocketPreparedPayload, mode: WebSocketPayloadDisplayMode) { (self.prepared, self.mode) = (prepared, mode) }
    public var body: some View {
        switch mode {
        case .text:
            if let t = prepared.text { RawTextView(text: t, isTruncated: prepared.displayTruncated) } else { Text(L10n.string("webSocket.noText")) }
        case .hex: HexView(data: prepared.bytes).id(prepared.bytes)
        case .json:
            if let j = prepared.json { JSONTreeView(roots: JSONTreeItem.roots(for: j)) } else { Text(L10n.string("webSocket.noJSON")) }
        }
    }
}
