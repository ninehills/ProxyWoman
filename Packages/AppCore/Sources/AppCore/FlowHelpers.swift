import FlowStore
import Foundation
import Localization
import os
import RulesEngine
import Viewers

public struct FlowAnnotationCommands {
    private let store: FlowStore
    public init(store: FlowStore) { self.store = store }
    public func mark(_ preset: MarkPreset, flowID: Int) { if let mark = FlowMark(background: preset.lightHex, source: .manual) { store.setManualMark(mark, for: flowID) } }
    @discardableResult public func markCustom(hex: String, flowID: Int) -> Bool {
        guard let mark = FlowMark(background: hex, source: .manual) else { return false }
        store.setManualMark(mark, for: flowID)
        return true
    }
    public func clearMark(flowID: Int) { store.setManualMark(nil, for: flowID) }
    public func setComment(_ text: String?, flowID: Int) { store.setComment(text, for: flowID) }
}

public enum FlowAnnotationPresentation {
    public static func colourName(forHex hex: String, localizer: Localizer = L10n.localizer) -> String {
        localizer.string(MarkPalette.preset(forHex: hex)?.localizationKey ?? "mark.color.custom")
    }
    public static func markLine(_ mark: FlowMark, localizer: Localizer = L10n.localizer) -> String {
        localizer.format("flowAnnotation.mark.line", arguments: [mark.text ?? colourName(forHex: mark.background, localizer: localizer)])
    }
    public static func markSourceLine(_ mark: FlowMark, localizer: Localizer = L10n.localizer) -> String {
        switch mark.source {
        case .rule(_, let name): localizer.format("flowAnnotation.mark.sourceRule", arguments: [name])
        case .manual: localizer.string("flowAnnotation.mark.sourceManual")
        case .execute(_, _, let name): localizer.format("flowAnnotation.mark.sourceExecute", arguments: [name])
        }
    }
    public static func commentLine(_ comment: String, localizer: Localizer = L10n.localizer) -> String {
        localizer.format("flowAnnotation.comment.line", arguments: [comment])
    }
    public static func tooltip(for flow: Flow, localizer: Localizer = L10n.localizer) -> String? {
        var lines: [String] = []
        if let mark = flow.displayMark { lines += [markLine(mark, localizer: localizer), markSourceLine(mark, localizer: localizer)] }
        if let comment = flow.comment { lines.append(commentLine(comment, localizer: localizer)) }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}

public struct FlowDiagnostics: Sendable, Equatable {
    public let failure: String?
    public let note: String?
    public let incompleteBoundaries: [HTTPMessageBoundary]
    public let provenanceKnown: Bool
    public init(flow: Flow) {
        failure = if case .failed(let reason) = flow.state { reason } else { nil }
        provenanceKnown = flow.provenance.isKnown
        incompleteBoundaries = HTTPMessageBoundary.allCases.filter { boundary in
            guard let snap = flow.messages[boundary] else { return false }
            return snap.transferState == .partiallySent || snap.transferState == .failed
                || snap.bodyState == .truncated || snap.bodyState == .incomplete || snap.bodyState == .unavailable
        }
        let trimmed = flow.note?.trimmedLines
        note = trimmed?.isEmpty == false && trimmed != failure?.trimmedLines ? trimmed : nil
    }
}

public enum SSLIndicator: Sendable {
    case none, decrypted, tunnel
    public var symbolName: String? {
        switch self {
        case .none: nil
        case .decrypted: "lock.open"
        case .tunnel: "lock"
        }
    }
}

public enum FlowIndicators {
    public static func dotTone(of flow: Flow) -> BadgeTone {
        switch flow.state {
        case .completed: .success
        case .inProgress: .pending
        case .failed: .failure
        case .tunnel: .neutral
        }
    }
    public static func appName(of flow: Flow) -> String {
        if let client = flow.client { return client.name }
        if let run = flow.provenance.tools.repeatRun { return L10n.format("repeat.flow.appName", run.index) }
        return flow.provenance.isCompose ? L10n.string("compose.flow.appName") : ""
    }
    public static func appSymbolName(of flow: Flow) -> String? {
        guard flow.client == nil else { return nil }
        return flow.provenance.isRepeat ? "repeat" : (flow.provenance.isCompose ? "paperplane" : nil)
    }
    public static func ssl(of flow: Flow) -> SSLIndicator { flow.method == "CONNECT" ? .tunnel : (flow.scheme == "https" ? .decrypted : .none) }
}

public enum FlowTableLayout {
    public static func urlWidth(viewport: Double, fixedColumns: Double, spacing: Double) -> Double { max(120, floor(viewport - fixedColumns - spacing)) }
}

public enum Formatting {
    private static let placeholder = "–"
    private struct TimeKey: Hashable {
        var use24Hour: Bool
        var full: Bool
        var timeZone: TimeZone
        var locale: Locale
    }
    private static let timeCache = OSAllocatedUnfairLock(uncheckedState: [TimeKey: DateFormatter]())
    private static let sizeBox = OSAllocatedUnfairLock<ByteCountFormatter>(uncheckedState: {
        let f = ByteCountFormatter()
        (f.countStyle, f.isAdaptive) = (.memory, false)
        return f
    }())
    public static func time(_ date: Date, use24Hour: Bool, full: Bool, timeZone: TimeZone = .current, locale: Locale = L10n.locale) -> String {
        let key = TimeKey(use24Hour: use24Hour, full: full, timeZone: timeZone, locale: locale)
        return timeCache.withLockUnchecked { cache in
            let f = cache[key] ?? {
                let d = DateFormatter()
                (d.locale, d.calendar, d.timeZone) = (locale, Calendar(identifier: .gregorian), timeZone)
                d.dateFormat = (full ? "yyyy-MM-dd " : "") + (use24Hour ? "HH:mm:ss.SSS" : "h:mm:ss.SSS a") + (full ? " xxx" : "")
                cache[key] = d
                return d
            }()
            return f.string(from: date)
        }
    }
    public static func size(_ bytes: Int?) -> String {
        guard let bytes, bytes > 0 else { return placeholder }
        return sizeBox.withLockUnchecked { $0.string(fromByteCount: Int64(bytes)) }
    }
    public static func rate(_ bytesPerSecond: Double, locale: Locale = L10n.locale) -> String {
        let kb = max(bytesPerSecond, 0) / 1024
        let round: (Double) -> Double = { $0 < 10 ? ($0 * 10).rounded() / 10 : $0.rounded() }
        let fmt: (Double) -> String = { v in
            let r = round(v)
            return r == r.rounded() ? String(Int(r)) : String(format: "%.1f", locale: locale, r)
        }
        return round(kb) < 1024 ? fmt(kb) + " KB/s" : fmt(kb / 1024) + " MB/s"
    }
    public static func duration(_ seconds: TimeInterval?, locale: Locale = L10n.locale) -> String {
        guard let seconds else { return placeholder }
        return seconds < 1 ? "\(Int((seconds * 1000).rounded())) ms" : String(format: "%.2f s", locale: locale, seconds)
    }
    public static func certificateDate(_ date: Date, timeZone: TimeZone = .current, locale: Locale = L10n.locale) -> String {
        let f = DateFormatter()
        (f.locale, f.calendar, f.timeZone) = (locale, Calendar(identifier: .gregorian), timeZone)
        f.setLocalizedDateFormatFromTemplate("yyyyMMMMdEEEE HHmmss ZZZZZ")
        return f.string(from: date)
    }
    public static func selectedRows(selected: Int, total: Int, localizer: Localizer = L10n.localizer) -> String { localizer.format("statusBar.selectedRows", arguments: [selected, total]) }
    public static func moreFilters(_ count: Int, localizer: Localizer = L10n.localizer) -> String { localizer.format("quickFilterBar.moreFiltersCount", arguments: [count]) }
    public static func deletionLimits(maxFlows: Int, maxSpilledBytes: Int, localizer: Localizer = L10n.localizer) -> String {
        localizer.format("advancedPane.deletionLimits", arguments: [
            maxFlows, maxFlows.formatted(.number.locale(localizer.locale)),
            maxSpilledBytes, ByteCountFormatter.string(fromByteCount: Int64(maxSpilledBytes), countStyle: .binary),
        ])
    }
}

public enum HTTPTransportPresentation {
    public static func summary(_ transport: HTTPTransportMetadata, localizer: Localizer = L10n.localizer) -> String {
        let client = leg(transport.downstreamRequest, transport.downstreamResponse, transport.downstreamStreamID, localizer)
        let upstream = leg(transport.upstreamRequest, transport.upstreamResponse, transport.upstreamStreamID, localizer)
        return localizer.format("httpTransport.summary", arguments: [client, upstream])
    }
    public static func capabilityDescription(localizer: Localizer = L10n.localizer) -> String { localizer.string("httpTransport.capabilityDescription") }
    private static func leg(_ request: HTTPWireVersion?, _ response: HTTPWireVersion?, _ streamID: Int?, _ localizer: Localizer) -> String {
        let unknown = localizer.string("httpTransport.unknown")
        var text = request == response ? (request?.rawValue ?? unknown) : localizer.format("httpTransport.requestResponse", arguments: [request?.rawValue ?? unknown, response?.rawValue ?? unknown])
        if let streamID { text += localizer.format("httpTransport.stream", arguments: [String(streamID)]) }
        return text
    }
}

public enum QuickFilterChip: CaseIterable, Hashable, Sendable {
    case all, http, https, websocket, json, form, xml, javascript, css, graphql, document, media, other
    public var title: String {
        switch self {
        case .all: L10n.string("common.all")
        case .http: "HTTP"
        case .https: "HTTPS"
        case .websocket: "WebSocket"
        case .json: "JSON"
        case .form: L10n.string("quickFilter.form")
        case .xml: "XML"
        case .javascript: "JS"
        case .css: "CSS"
        case .graphql: "GraphQL"
        case .document: L10n.string("quickFilter.document")
        case .media: L10n.string("quickFilter.media")
        case .other: L10n.string("quickFilter.other")
        }
    }
    var flowProtocol: FlowProtocol? {
        switch self {
        case .http: .http
        case .https: .https
        case .websocket: .websocket
        default: nil
        }
    }
    var contentKinds: Set<ContentKind> {
        switch self {
        case .json: [.json]
        case .form: [.form]
        case .xml: [.xml]
        case .javascript: [.javascript]
        case .css: [.css]
        case .graphql: [.graphql]
        case .document: [.html]
        case .media: [.image, .font, .media]
        case .other: [.text, .other]
        case .all, .http, .https, .websocket: []
        }
    }
}

public enum QuickFilter {
    public static func moreFilterCount(_ filter: FlowFilter) -> Int {
        filter.methods.count + filter.statusClasses.count + (filter.hasMark ? 1 : 0) + (filter.rulesModified ? 1 : 0) + (filter.commentContains.isEmpty ? 0 : 1)
    }
    public static func showRuleMatches(ids: [Int], in filter: inout FlowFilter) { filter.ids = Set(ids) }
    public static func clearRuleMatches(_ filter: inout FlowFilter) { filter.ids = nil }
    public static func ruleMatchesTitle(_ filter: FlowFilter, localizer: Localizer = L10n.localizer) -> String? {
        filter.ids.map { localizer.format("quickFilterBar.ruleMatches", arguments: [$0.count]) }
    }
    public static func clearAnnotationFilters(_ filter: inout FlowFilter) {
        (filter.hasMark, filter.rulesModified, filter.commentContains) = (false, false, "")
    }
    public static func apply(_ selected: Set<QuickFilterChip>, to filter: inout FlowFilter) {
        if selected.contains(.all) {
            (filter.protocols, filter.contentKinds) = ([], [])
            return
        }
        filter.protocols = Set(selected.compactMap(\.flowProtocol))
        filter.contentKinds = selected.reduce(into: []) { $0.formUnion($1.contentKinds) }
    }
    public static func toggling(_ chip: QuickFilterChip, in selection: Set<QuickFilterChip>) -> Set<QuickFilterChip> {
        guard chip != .all else { return [.all] }
        var result = selection.subtracting([.all])
        if result.remove(chip) == nil { result.insert(chip) }
        return result.isEmpty ? [.all] : result
    }
    public static func selection(from filter: FlowFilter) -> Set<QuickFilterChip> {
        if filter.protocols.isEmpty && filter.contentKinds.isEmpty { return [.all] }
        return Set(QuickFilterChip.allCases.filter { chip in
            if let proto = chip.flowProtocol { return filter.protocols.contains(proto) }
            let kinds = chip.contentKinds
            return !kinds.isEmpty && kinds.isSubset(of: filter.contentKinds)
        })
    }
}

public enum RawMessage {
    private static let textLimit = 2 * 1024 * 1024
    public static func request(_ flow: Flow, boundary: HTTPMessageBoundary? = nil, localizer: Localizer = L10n.localizer) -> String {
        if let boundary {
            guard let snap = flow.messages[boundary], let target = snap.target else { return localizer.string("rawMessage.boundaryUnavailable") }
            return render(snap, start: "\(target.method) \(target.pathAndQuery) \(snap.wireVersion?.rawValue ?? "HTTP/?")", localizer: localizer)
        }
        return formatMessage(
            start: "\(flow.method) \(flow.path) \(flow.transport.downstreamRequest?.rawValue ?? "HTTP/?")",
            headers: flow.requestHeaders, body: flow.requestBody.map { .ref($0) },
            note: flow.requestBodyTruncated ? localizer.string("rawMessage.captureTruncated") : nil,
            version: flow.transport.downstreamRequest, trailers: flow.requestTrailers, localizer: localizer)
    }
    public static func response(_ flow: Flow, boundary: HTTPMessageBoundary? = nil, localizer: Localizer = L10n.localizer) -> String {
        if let boundary {
            guard let snap = flow.messages[boundary], let status = snap.status else { return localizer.string("rawMessage.boundaryUnavailable") }
            return render(snap, start: "\(snap.wireVersion?.rawValue ?? "HTTP/?") \(status)\(snap.reason?.nilIfEmpty.map { " " + $0 } ?? "")", localizer: localizer)
        }
        guard let status = flow.statusCode else { return localizer.string("rawMessage.responsePending") }
        return formatMessage(
            start: "\(flow.transport.upstreamResponse?.rawValue ?? "HTTP/?") \(status)\(flow.statusReason?.nilIfEmpty.map { " " + $0 } ?? "")",
            headers: flow.responseHeaders, body: flow.responseBody.map { .ref($0) },
            note: flow.responseBodyTruncated ? localizer.string("rawMessage.captureTruncated") : nil,
            version: flow.transport.upstreamResponse, trailers: flow.responseTrailers, localizer: localizer)
    }
    private enum BodySource {
        case ref(BodyRef), slice(HTTPBodySlice)
        var size: Int {
            switch self {
            case .ref(let r): r.size
            case .slice(let s): s.count
            }
        }
        func load(maxBytes: Int) throws -> (data: Data, isTruncated: Bool) {
            switch self {
            case .ref(let r): try r.load(maxBytes: maxBytes)
            case .slice(let s): try s.load(maxBytes: maxBytes)
            }
        }
    }
    private static func render(_ snap: HTTPMessageSnapshot, start: String, localizer: Localizer) -> String {
        let noteKey: String? = switch snap.bodyState {
        case .complete: nil
        case .pending: "rawMessage.bodyPending"
        case .truncated: "rawMessage.captureTruncated"
        case .incomplete: "rawMessage.bodyIncomplete"
        case .unavailable: "rawMessage.bodyUnavailable"
        }
        return formatMessage(start: start, headers: snap.headers, body: snap.body.map { .slice($0) }, note: noteKey.map { localizer.string($0) }, version: snap.wireVersion, trailers: snap.trailers, localizer: localizer)
    }
    private static func formatMessage(
        start: String, headers: [HeaderField], body: BodySource?, note: String?, version: HTTPWireVersion?, trailers: [HeaderField], localizer: Localizer
    ) -> String {
        var result = ([start] + headers.map { "\($0.name): \($0.value)" }).joined(separator: "\r\n") + "\r\n\r\n"
        if let body {
            do {
                let loaded = try body.load(maxBytes: textLimit + 4)
                let capped = loaded.isTruncated || loaded.data.count > textLimit
                let data = Data(loaded.data.prefix(textLimit))
                let contentType = headers.value(for: "content-type")
                let text = (0...(capped ? min(3, data.count) : 0)).lazy.compactMap { backoff -> String? in
                    guard let decoded = TextDecoding.string(from: Data(data.dropLast(backoff)), contentType: contentType),
                        !decoded.unicodeScalars.contains(where: { $0.value < 32 && ![9, 10, 13].contains($0.value) })
                    else { return nil }
                    return decoded
                }.first
                result += text.map { $0 + (capped ? localizer.string("rawMessage.displayTruncated") : "") }
                    ?? localizer.format("rawMessage.binaryBody", arguments: [body.size])
            } catch { result += localizer.format("rawMessage.bodyReadFailed", arguments: [error.localizedDescription]) }
        }
        if let note { result += note }
        if version == .http2 { result = "<\(localizer.string("httpTransport.reconstructed"))>\r\n\r\n" + result }
        if !trailers.isEmpty { result += "\r\n\r\n<\(localizer.string("httpTransport.capturedTrailers"))>\r\n" + trailers.map { "\($0.name): \($0.value)" }.joined(separator: "\r\n") }
        return result
    }
}

public struct RawMessagePresentationKey: Equatable, Sendable {
    private let id: Int
    private let isRequest, truncated, present: Bool
    private let boundary: HTTPMessageBoundary?
    private let method, path, reason: String?
    private let version: HTTPWireVersion?
    private let headers, trailers: [HeaderField]
    private let size, status: Int?
    private let bodyState: HTTPBodyState?
    private let observedBytes: UInt64?
    private let transferState: HTTPTransferState?
    public init(flow: Flow, isRequest: Bool, boundary: HTTPMessageBoundary? = nil) {
        (id, self.isRequest, self.boundary) = (flow.id, isRequest, boundary)
        if let boundary {
            let s = flow.messages[boundary]
            (present, method, path, version) = (s != nil, s?.target?.method, s?.target?.pathAndQuery, s?.wireVersion)
            (headers, trailers, size, truncated) = (s?.headers ?? [], s?.trailers ?? [], s?.body?.count, s.map { $0.bodyState != .complete } ?? false)
            (status, reason, bodyState, observedBytes, transferState) = (s?.status, s?.reason, s?.bodyState, s?.observedBytes, s?.transferState)
            return
        }
        (present, bodyState, observedBytes, transferState) = (true, nil, nil, nil)
        (method, path, version) = (isRequest ? flow.method : nil, isRequest ? flow.path : nil, isRequest ? flow.transport.downstreamRequest : flow.transport.upstreamResponse)
        (headers, trailers, size, truncated) = isRequest
            ? (flow.requestHeaders, flow.requestTrailers, flow.requestBody?.size, flow.requestBodyTruncated)
            : (flow.responseHeaders, flow.responseTrailers, flow.responseBody?.size, flow.responseBodyTruncated)
        (status, reason) = isRequest ? (nil, nil) : (flow.statusCode, flow.statusReason)
    }
}

public enum ReplayBlockReason: String, Error, Sendable, CaseIterable {
    case bodyOnDisk, bodyTooLarge, bodyTruncated, bodyIncomplete
    public var localizationKey: String { "replay.blocked.\(rawValue)" }
    public var localizedDescription: String { L10n.string(localizationKey) }
}

public enum ReplayEligibility {
    public static func evaluate(flow: Flow) -> Result<Void, ReplayBlockReason> {
        let limit = ComposeImportEligibility.inlineLimit
        if let req = flow.messages[.downstreamRequest] {
            return isOnDisk(req.body?.ref) ? .failure(.bodyOnDisk) : checkBoundary(req, limit: limit).map { _ in () }
        }
        return isOnDisk(flow.requestBody) ? .failure(.bodyOnDisk) : checkLegacy(flow, limit: limit).map { _ in () }
    }
    static func isOnDisk(_ body: BodyRef?) -> Bool {
        switch body {
        case .file: true
        case .managed(let handle): handle.isOnDisk
        case .memory, nil: false
        }
    }
    static func checkBoundary(_ message: HTTPMessageSnapshot, limit: Int) -> Result<HTTPBodySlice?, ReplayBlockReason> {
        if message.bodyState == .truncated { return .failure(.bodyTruncated) }
        if message.observedBytes > UInt64(limit) || (message.body?.count ?? 0) > limit { return .failure(.bodyTooLarge) }
        guard message.bodyState == .complete, message.transferState == .finished else { return .failure(.bodyIncomplete) }
        guard let body = message.body else { return message.observedBytes == 0 ? .success(nil) : .failure(.bodyIncomplete) }
        guard body.offset <= body.ref.size, body.count <= body.ref.size - body.offset, UInt64(body.count) == message.observedBytes else { return .failure(.bodyIncomplete) }
        return .success(body)
    }
    static func checkLegacy(_ flow: Flow, limit: Int) -> Result<HTTPBodySlice?, ReplayBlockReason> {
        if flow.requestBodyTruncated { return .failure(.bodyTruncated) }
        if flow.bytesSent > limit || (flow.requestBody?.size ?? 0) > limit { return .failure(.bodyTooLarge) }
        guard flow.state == .completed, flow.bytesSent >= 0, (flow.requestBody?.size ?? 0) == flow.bytesSent else { return .failure(.bodyIncomplete) }
        return .success(flow.requestBody.map { HTTPBodySlice(ref: $0, offset: 0, count: $0.size) })
    }
}

public enum ComposeImportEligibility: Sendable, Equatable {
    case inline, importable(HTTPBodySlice), blocked(ReplayBlockReason)
    static let inlineLimit = 1_048_576
    public static func evaluate(flow: Flow, boundary: HTTPMessageBoundary) -> ComposeImportEligibility {
        let maxBytes = RulesLimits().assetFileBytes
        let result: Result<HTTPBodySlice?, ReplayBlockReason>
        if let message = flow.messages[boundary] { result = ReplayEligibility.checkBoundary(message, limit: maxBytes) }
        else if boundary == .downstreamRequest { result = ReplayEligibility.checkLegacy(flow, limit: maxBytes) }
        else { return .blocked(.bodyIncomplete) }
        return switch result {
        case .failure(let reason): .blocked(reason)
        case .success(nil): .inline
        case .success(let slice?): !ReplayEligibility.isOnDisk(slice.ref) && slice.count <= inlineLimit ? .inline : .importable(slice)
        }
    }
}
