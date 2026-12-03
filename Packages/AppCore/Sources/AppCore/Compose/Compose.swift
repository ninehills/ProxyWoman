import FlowStore
import Foundation
import Localization
import Observation
import RulesEngine

public struct ComposeBodyFile: Sendable, Equatable, Hashable {
    public var assetID: UUID
    public var displayName: String
    public var size: Int64
    public var summary: String { L10n.format("compose.body.file.summary", displayName, Formatting.size(Int(clamping: size))) }
    public init(assetID: UUID, displayName: String, size: Int64) { (self.assetID, self.displayName, self.size) = (assetID, displayName, size) }
}

public protocol ComposeBodyFiles: Sendable {
    func importFile(_ url: URL, displayName: String) async throws -> ComposeBodyFile
    func importStream(expectedSize: Int64, displayName: String, read: @escaping @Sendable (_ offset: Int64, _ maxBytes: Int) async throws -> Data) async throws -> ComposeBodyFile
    func discard(_ ids: Set<UUID>) async
}

public struct ComposeOutgoingRequest: Sendable, Equatable {
    public var id: UUID
    public var method, url: String
    public var headers: [HeaderField]
    public var body: Data
    public var bodyAsset: ComposeBodyFile?
    public var sourceFlowID: Int?
    public var applyRules, http1Only: Bool
    public var timeoutSeconds: Int
    public var repeatTag: RepeatRunTag?
    public init(
        id: UUID, method: String, url: String, headers: [HeaderField], body: Data, sourceFlowID: Int?,
        applyRules: Bool, timeoutSeconds: Int, http1Only: Bool, repeatTag: RepeatRunTag? = nil, bodyAsset: ComposeBodyFile? = nil
    ) {
        (self.id, self.method, self.url, self.headers, self.body) = (id, method, url, headers, body)
        (self.sourceFlowID, self.applyRules, self.timeoutSeconds, self.http1Only, self.repeatTag, self.bodyAsset) = (sourceFlowID, applyRules, timeoutSeconds, http1Only, repeatTag, bodyAsset)
    }
}

public struct ComposeResponseSnapshot: Sendable, Equatable {
    public var status: Int
    public var reason: String
    public var headers, trailers: [HeaderField]
    public var body: Data
    public var bodyBytes: UInt64
    public var truncated: Bool
    public init(status: Int, reason: String, headers: [HeaderField], body: Data, bodyBytes: UInt64, truncated: Bool, trailers: [HeaderField]) {
        (self.status, self.reason, self.headers, self.body, self.bodyBytes, self.truncated, self.trailers) = (status, reason, headers, body, bodyBytes, truncated, trailers)
    }
}

public struct ComposeOutcomeFailure: Sendable, Equatable {
    public var code, message: String
    public var isCancellation: Bool
    public init(code: String, message: String, isCancellation: Bool = false) { (self.code, self.message, self.isCancellation) = (code, message, isCancellation) }
}

public enum ComposeDeliveryState: Sendable, Equatable { case notSent, unknown, answered }

public struct ComposeOutcome: Sendable, Equatable {
    public var flowID: Int?
    public var response, partialResponse: ComposeResponseSnapshot?
    public var failure: ComposeOutcomeFailure?
    public var delivery: ComposeDeliveryState
    public init(
        flowID: Int?, response: ComposeResponseSnapshot? = nil, failure: ComposeOutcomeFailure? = nil,
        partialResponse: ComposeResponseSnapshot? = nil, delivery: ComposeDeliveryState
    ) {
        (self.flowID, self.response, self.failure, self.partialResponse, self.delivery) = (flowID, response, failure, partialResponse, delivery)
    }
}

public protocol ComposeClient: AnyObject, Sendable {
    func send(_ request: ComposeOutgoingRequest) async -> ComposeOutcome
    func cancel(_ id: UUID)
}

public enum ComposeCloseAssessment: Sendable, Equatable {
    case none, confirmDiscard, confirmCancelSend, confirmBoth
    public static let messageKeys = [
        "compose.close.title", "compose.close.discardMessage", "compose.close.cancelSendMessage",
        "compose.close.bothMessage", "compose.close.confirm", "compose.close.stay",
    ]
    public init(isDirty: Bool, isInFlight: Bool) {
        self = switch (isDirty, isInFlight) {
        case (false, false): .none
        case (true, false): .confirmDiscard
        case (false, true): .confirmCancelSend
        case (true, true): .confirmBoth
        }
    }
    public var needsConfirmation: Bool { self != .none }
    public var messageKey: String? {
        switch self {
        case .none: nil
        case .confirmDiscard: "compose.close.discardMessage"
        case .confirmCancelSend: "compose.close.cancelSendMessage"
        case .confirmBoth: "compose.close.bothMessage"
        }
    }
    public var messageText: String? { messageKey.map { L10n.string($0) } }
    public static var titleText: String { L10n.string("compose.close.title") }
    public static var confirmText: String { L10n.string("compose.close.confirm") }
    public static var stayText: String { L10n.string("compose.close.stay") }
}

public enum ComposeBodyOmission: Equatable, Sendable {
    case replay(ReplayBlockReason), unreadable, importFailed
    public var localizationKey: String {
        switch self {
        case .replay(let reason): reason.localizationKey
        case .unreadable: "compose.body.unreadable"
        case .importFailed: "compose.body.importFailed"
        }
    }
    public var localizedDescription: String { L10n.string(localizationKey) }
}

public struct CapturedBodyImport: Sendable, Equatable {
    public var slice: HTTPBodySlice
    public var displayName: String
    public var size: Int64
}

public enum ComposeBodyMode: String, CaseIterable, Identifiable, Sendable {
    case none, text, hex, file
    public var id: Self { self }
    public var localizationKey: String { "compose.body.mode.\(rawValue)" }
}

public enum ComposeDraftBody: Equatable, Sendable {
    case none, text(String), hex(String), omitted(ComposeBodyOmission), file(ComposeBodyFile), pending(CapturedBodyImport)
    public var mode: ComposeBodyMode? {
        switch self {
        case .none: ComposeBodyMode.none
        case .text: .text
        case .hex: .hex
        case .file: .file
        case .omitted, .pending: nil
        }
    }
    public var omissionReason: String? { if case .omitted(let reason) = self { reason.localizedDescription } else { nil } }
    public var file: ComposeBodyFile? { if case .file(let f) = self { f } else { nil } }
    var bytes: Data? {
        switch self {
        case .none: Data()
        case .text(let s): Data(s.utf8)
        case .hex(let s): Self.parseHex(s)
        case .omitted, .file, .pending: nil
        }
    }
    func converted(to mode: ComposeBodyMode) -> ComposeDraftBody? {
        if self.mode == mode { return self }
        if mode == .file { return nil }
        switch self {
        case .omitted, .pending, .file: return mode == .none ? ComposeDraftBody.none : (mode == .text ? .text("") : .hex(""))
        default: break
        }
        switch mode {
        case .file: return nil
        case .none: return ComposeDraftBody.none
        case .hex: return bytes.map { .hex(Self.hexText($0)) }
        case .text:
            guard let bytes else { return nil }
            let s = String(decoding: bytes, as: UTF8.self)
            return Data(s.utf8) == bytes ? .text(s) : nil
        }
    }
    static func parseHex(_ text: String) -> Data? {
        var data = Data()
        var high: UInt8?
        for b in text.utf8 {
            if b == 32 || b == 9 || b == 10 || b == 13 { continue }
            let n: UInt8
            switch b {
            case 48...57: n = b - 48
            case 65...70: n = b - 55
            case 97...102: n = b - 87
            default: return nil
            }
            if let first = high {
                data.append(first << 4 | n)
                high = nil
            } else { high = n }
        }
        return high == nil ? data : nil
    }
    static func hexText(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined(separator: " ") }
}

public struct ComposeDraftPolicy: Equatable, Sendable {
    public static let timeoutRange = 1...600
    public var applyRules = false
    public var timeoutSeconds = 60
    public var http1Only = false
    public init(applyRules: Bool = false, timeoutSeconds: Int = 60, http1Only: Bool = false) {
        (self.applyRules, self.timeoutSeconds, self.http1Only) = (applyRules, timeoutSeconds, http1Only)
    }
}

public struct ComposeDraftIssue: Hashable, Sendable {
    public enum Code: String, CaseIterable, Sendable, Error {
        case unsupportedScheme, invalidURL, userinfoNotAllowed, invalidPercentEncoding
        case invalidMethod, connectNotAllowed
        case invalidHeaderName, invalidHeaderValue, headersTooLarge, upgradeNotSupported
        case invalidHex, bodyOmitted, bodyImporting, timeoutOutOfRange
        case missingContentType, bodyNotJSON, hostHeaderMismatch
        public var severity: Severity { self == .missingContentType || self == .bodyNotJSON || self == .hostHeaderMismatch ? .warning : .error }
        public var localizationKey: String { "compose.issue.\(rawValue)" }
    }
    public enum Field: Hashable, Sendable { case method, url, headers, body, policy, header(UUID) }
    public enum Severity: Sendable { case error, warning }
    public let code: Code
    public let field: Field
    public var severity: Severity { code.severity }
    public var localizedDescription: String { L10n.string(code.localizationKey) }
}

public struct EditableQuery: Equatable, Sendable {
    public struct Row: Identifiable, Equatable, Sendable {
        public let id: UUID
        public fileprivate(set) var name: String
        public fileprivate(set) var value: String?
        fileprivate var rawName: String
        fileprivate var rawValue: String?
        fileprivate var originalName: (text: String, raw: String)
        fileprivate var originalValue: (text: String, raw: String)?
        fileprivate var raw: String { rawName + (rawValue.map { "=" + $0 } ?? "") }
        fileprivate init(id: UUID, raw: String) {
            self.id = id
            if let eq = raw.firstIndex(of: "=") {
                (rawName, rawValue) = (String(raw[..<eq]), String(raw[raw.index(after: eq)...]))
            } else { (rawName, rawValue) = (raw, nil) }
            name = rawName.removingPercentEncoding ?? rawName
            value = rawValue.map { $0.removingPercentEncoding ?? $0 }
            originalName = (name, rawName)
            originalValue = value.flatMap { v in rawValue.map { (v, $0) } }
        }
        public static func == (lhs: Row, rhs: Row) -> Bool {
            lhs.id == rhs.id && lhs.name == rhs.name && lhs.value == rhs.value && lhs.rawName == rhs.rawName && lhs.rawValue == rhs.rawValue
        }
    }
    private var segments: [Row]
    public var rows: [Row] { segments.filter { !$0.raw.isEmpty } }
    public var rawValue: String { segments.map(\.raw).joined(separator: "&") }
    public init(raw: String) { self.init(raw: raw, reusing: []) }
    init(raw: String, reusing previous: [Row]) {
        guard !raw.isEmpty else {
            segments = []
            return
        }
        var ids = previous.map(\.id).makeIterator()
        segments = raw.split(separator: "&", omittingEmptySubsequences: false).map { seg in
            seg.isEmpty ? Row(id: UUID(), raw: "") : Row(id: ids.next() ?? UUID(), raw: String(seg))
        }
    }
    mutating func setName(_ id: UUID, _ name: String) {
        guard let i = rowIndex(id) else { return }
        let row = segments[i]
        segments[i].rawName = Self.reencode(name, shown: row.name, raw: row.rawName, original: row.originalName)
        segments[i].name = name
        keepNonEmpty(i)
    }
    mutating func setValue(_ id: UUID, _ value: String?) {
        guard let i = rowIndex(id) else { return }
        let row = segments[i]
        segments[i].rawValue = value.map { v in
            guard let shown = row.value, let raw = row.rawValue else {
                return row.originalValue?.text == v ? row.originalValue!.raw : Self.encode(v)
            }
            return Self.reencode(v, shown: shown, raw: raw, original: row.originalValue)
        }
        segments[i].value = value
        keepNonEmpty(i)
    }
    mutating func appendRow(name: String, value: String?) -> UUID {
        var row = Row(id: UUID(), raw: "=")
        (row.rawName, row.name) = (Self.encode(name), name)
        (row.rawValue, row.value) = value == nil && !row.rawName.isEmpty ? (nil, nil) : (Self.encode(value ?? ""), value ?? "")
        row.originalName = (row.name, row.rawName)
        row.originalValue = row.value.flatMap { v in row.rawValue.map { (v, $0) } }
        if let last = segments.indices.last, segments[last].raw.isEmpty { segments[last] = row } else { segments.append(row) }
        return row.id
    }
    mutating func removeRow(_ id: UUID) { segments.removeAll { $0.id == id && !$0.raw.isEmpty } }
    private func rowIndex(_ id: UUID) -> Int? { segments.firstIndex { $0.id == id && !$0.raw.isEmpty } }
    private mutating func keepNonEmpty(_ index: Int) {
        if segments[index].raw.isEmpty { (segments[index].rawValue, segments[index].value) = ("", "") }
    }
    private static let kept: Set<UInt8> = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~!$'()*+,;:@/?".utf8)
    static func reencode(_ text: String, shown: String, raw: String, original: (text: String, raw: String)?) -> String {
        if let original, original.text == text { return original.raw }
        guard let units = units(of: raw), units.map(\.shown) == Array(shown.unicodeScalars) else { return encode(text) }
        let typed = Array(text.unicodeScalars)
        var (prefix, suffix) = (0, 0)
        while prefix < units.count, prefix < typed.count, units[prefix].shown == typed[prefix] { prefix += 1 }
        while suffix < units.count - prefix, suffix < typed.count - prefix, units[units.count - 1 - suffix].shown == typed[typed.count - 1 - suffix] { suffix += 1 }
        var middle = String.UnicodeScalarView()
        middle.append(contentsOf: typed[prefix..<(typed.count - suffix)])
        return units[..<prefix].map(\.raw).joined() + encode(String(middle)) + units[(units.count - suffix)...].map(\.raw).joined()
    }
    static func units(of raw: String) -> [(shown: Unicode.Scalar, raw: String)]? {
        guard let decoded = raw.removingPercentEncoding else { return raw.unicodeScalars.map { ($0, String($0)) } }
        var bytes: [(byte: UInt8, raw: String)] = []
        let src = Array(raw.utf8)
        var i = 0
        while i < src.count {
            if src[i] == 37, i + 2 < src.count, let b = UInt8(String(decoding: src[(i + 1)...(i + 2)], as: UTF8.self), radix: 16) {
                bytes.append((b, String(decoding: src[i...(i + 2)], as: UTF8.self)))
                i += 3
            } else {
                bytes.append((src[i], ""))
                i += 1
            }
        }
        var units: [(shown: Unicode.Scalar, raw: String)] = []
        var start = 0
        for scalar in decoded.unicodeScalars {
            let utf8 = Array(String(scalar).utf8)
            guard start + utf8.count <= bytes.count else { return nil }
            let piece = bytes[start..<(start + utf8.count)]
            guard utf8 == piece.map(\.byte) else { return nil }
            if piece.allSatisfy({ $0.raw.isEmpty }) { units.append((scalar, String(scalar))) }
            else if piece.allSatisfy({ !$0.raw.isEmpty }) { units.append((scalar, piece.map(\.raw).joined())) }
            else { return nil }
            start += utf8.count
        }
        return start == bytes.count ? units : nil
    }
    static func encode(_ text: String) -> String {
        text.utf8.map { kept.contains($0) ? String(UnicodeScalar($0)) : String(format: "%%%02X", $0) }.joined()
    }
}

public struct ComposeDraft: Equatable, Sendable {
    public let id: UUID
    public var sourceFlowID: Int?
    public var method: String
    public private(set) var url: String
    public private(set) var query: EditableQuery
    public var headers: [HeaderFieldRow]
    public var body: ComposeDraftBody
    public var policy: ComposeDraftPolicy
    public init(
        id: UUID = UUID(), sourceFlowID: Int? = nil, method: String = "GET", url: String = "",
        headers: [HeaderFieldRow] = [], body: ComposeDraftBody = .none, policy: ComposeDraftPolicy = ComposeDraftPolicy()
    ) {
        (self.id, self.sourceFlowID, self.method, self.url, self.headers, self.body, self.policy) = (id, sourceFlowID, method, url, headers, body, policy)
        query = EditableQuery(raw: String(URLText(url).query ?? ""))
    }
    public init(from flow: Flow, variant: ComposeRequestVariant = .original) {
        let (target, headers, boundary): (HTTPMessageTarget, [HeaderField], HTTPMessageBoundary) =
            if variant == .effective, let up = flow.messages[.upstreamRequest], let t = up.target {
                (t, Self.strippingTransportFields(up.headers, target: t), .upstreamRequest)
            } else {
                (Self.originalRequest(of: flow).0, Self.originalRequest(of: flow).1, .downstreamRequest)
            }
        self.init(
            sourceFlowID: flow.id, method: target.method, url: BreakpointURL.display(target),
            headers: headers.rows, body: Self.capturedBody(of: flow, boundary: boundary))
    }
    static func originalRequest(of flow: Flow) -> (HTTPMessageTarget, [HeaderField]) {
        let orig = flow.messages[.downstreamRequest]
        let target = orig?.target ?? HTTPMessageTarget(scheme: flow.scheme, host: flow.host, port: flow.port, method: flow.method, pathAndQuery: flow.path)
        return (target, orig?.headers ?? flow.requestHeaders)
    }
    private static let transportFields: Set<String> = ["content-length", "transfer-encoding", "connection", "keep-alive", "proxy-connection"]
    static func strippingTransportFields(_ headers: [HeaderField], target: HTTPMessageTarget) -> [HeaderField] {
        headers.filter { field in
            let name = field.name.lowercased()
            return !transportFields.contains(name) && (name != "host" || !HTTPAuthority.accepts(hostHeader: field.value, scheme: target.scheme, host: target.host, port: target.port))
        }
    }
    func hasSameContent(as other: ComposeDraft) -> Bool {
        method == other.method && url == other.url && body == other.body && policy == other.policy
            && headers.map { [$0.name, $0.value] } == other.headers.map { [$0.name, $0.value] }
    }
    public mutating func setURL(_ text: String) {
        url = text
        query = EditableQuery(raw: String(URLText(text).query ?? ""), reusing: query.rows)
    }
    public mutating func setQueryName(_ id: UUID, _ name: String) {
        query.setName(id, name)
        rebuildURL(keepsQuestionMark: true)
    }
    public mutating func setQueryValue(_ id: UUID, _ value: String?) {
        query.setValue(id, value)
        rebuildURL(keepsQuestionMark: true)
    }
    @discardableResult public mutating func appendQueryRow(name: String, value: String?) -> UUID {
        let id = query.appendRow(name: name, value: value)
        rebuildURL(keepsQuestionMark: true)
        return id
    }
    public mutating func removeQueryRow(_ id: UUID) {
        query.removeRow(id)
        rebuildURL(keepsQuestionMark: !query.rawValue.isEmpty)
    }
    private mutating func rebuildURL(keepsQuestionMark: Bool) {
        let (parts, raw) = (URLText(url), query.rawValue)
        url = String(parts.base) + (keepsQuestionMark || !raw.isEmpty ? "?" + raw : "") + String(parts.fragment ?? "")
    }
    public func canSwitchBody(to mode: ComposeBodyMode) -> Bool { body.converted(to: mode) != nil }
    @discardableResult public mutating func switchBody(to mode: ComposeBodyMode) -> Bool {
        guard let converted = body.converted(to: mode) else { return false }
        body = converted
        return true
    }
    public func validate() -> [ComposeDraftIssue] {
        var (errors, warnings): ([ComposeDraftIssue], [ComposeDraftIssue]) = ([], [])
        if !HTTPTokens.isToken(method) { errors.append(.init(code: .invalidMethod, field: .method)) }
        else if method.uppercased() == "CONNECT" { errors.append(.init(code: .connectNotAllowed, field: .method)) }
        let target = WireTarget.parse(url)
        if case .failure(let code) = target { errors.append(.init(code: code, field: .url)) }
        var headerError = false
        for row in headers {
            if !HTTPTokens.isToken(row.name) {
                errors.append(.init(code: .invalidHeaderName, field: .header(row.id)))
                headerError = true
            } else if !HTTPTokens.isFieldValue(row.value) {
                errors.append(.init(code: .invalidHeaderValue, field: .header(row.id)))
                headerError = true
            }
        }
        let fields = headers.fields
        if HTTPMutationValidator.isUpgradeCandidate(fields) {
            errors.append(.init(code: .upgradeNotSupported, field: .headers))
        } else if !headerError, errors.isEmpty, case .success(let wire) = target {
            let unframed = fields.filter { !["content-length", "transfer-encoding"].contains($0.name.lowercased()) }
            do {
                try HTTPMutationValidator.validate(
                    head: .request(HTTPMessageTarget(scheme: wire.scheme, host: wire.host, port: wire.port, method: method, pathAndQuery: wire.pathAndQuery), headers: unframed),
                    body: HTTPBodyDescriptor(length: nil, complete: true, changed: false))
            } catch let error as HTTPMutationError { errors.append(Self.issue(for: error)) }
            catch { errors.append(.init(code: .invalidURL, field: .url)) }
        }
        switch body {
        case .omitted: errors.append(.init(code: .bodyOmitted, field: .body))
        case .pending: errors.append(.init(code: .bodyImporting, field: .body))
        case .hex where body.bytes == nil: errors.append(.init(code: .invalidHex, field: .body))
        default: break
        }
        if !ComposeDraftPolicy.timeoutRange.contains(policy.timeoutSeconds) { errors.append(.init(code: .timeoutOutOfRange, field: .policy)) }
        let contentType = fields.value(for: "Content-Type")?.lowercased()
        if let bytes = body.bytes, !bytes.isEmpty {
            if contentType == nil { warnings.append(.init(code: .missingContentType, field: .body)) }
            else if contentType!.contains("json"), case .text = body, (try? JSONSerialization.jsonObject(with: bytes, options: .fragmentsAllowed)) == nil {
                warnings.append(.init(code: .bodyNotJSON, field: .body))
            }
        } else if let file = body.file, file.size > 0, contentType == nil {
            warnings.append(.init(code: .missingContentType, field: .body))
        }
        if case .success(let wire) = target, let host = fields.value(for: "Host"), !wire.accepts(hostHeader: host) {
            warnings.append(.init(code: .hostHeaderMismatch, field: .headers))
        }
        return errors + warnings
    }
    public func outgoingRequest(id: UUID) -> ComposeOutgoingRequest? {
        guard !validate().contains(where: { $0.severity == .error }), case .success(let wire) = WireTarget.parse(url) else { return nil }
        let bodyAsset = body.file
        guard let bytes = bodyAsset == nil ? body.bytes : Data() else { return nil }
        return ComposeOutgoingRequest(
            id: id, method: method, url: wire.url, headers: headers.fields, body: bytes,
            sourceFlowID: sourceFlowID, applyRules: policy.applyRules, timeoutSeconds: policy.timeoutSeconds,
            http1Only: policy.http1Only, bodyAsset: bodyAsset)
    }
    private static func issue(for error: HTTPMutationError) -> ComposeDraftIssue {
        switch error.code {
        case .invalidMethod: .init(code: .invalidMethod, field: .method)
        case .connectNotAllowed: .init(code: .connectNotAllowed, field: .method)
        case .invalidScheme: .init(code: .unsupportedScheme, field: .url)
        case .userinfoNotAllowed: .init(code: .userinfoNotAllowed, field: .url)
        case .headerBlockTooLarge, .tooManyHeaderFields: .init(code: .headersTooLarge, field: .headers)
        case .invalidHeaderName, .protectedHeader: .init(code: .invalidHeaderName, field: .headers)
        case .invalidHeaderValue: .init(code: .invalidHeaderValue, field: .headers)
        default: .init(code: .invalidURL, field: .url)
        }
    }
    static let capturedBodyName = "request-body.bin"
    private static func capturedBody(of flow: Flow, boundary: HTTPMessageBoundary) -> ComposeDraftBody {
        switch ComposeImportEligibility.evaluate(flow: flow, boundary: boundary) {
        case .blocked(let reason): return .omitted(.replay(reason))
        case .importable(let slice): return .pending(CapturedBodyImport(slice: slice, displayName: capturedBodyName, size: Int64(slice.count)))
        case .inline: break
        }
        let data: Data
        do { data = try (flow.messages[boundary] != nil ? flow.messages[boundary]?.body?.load() : flow.requestBody?.load()) ?? Data() }
        catch { return .omitted(.unreadable) }
        if data.isEmpty { return .none }
        let text = String(decoding: data, as: UTF8.self)
        return Data(text.utf8) == data ? .text(text) : .hex(ComposeDraftBody.hexText(data))
    }
}

public enum ComposeEntryBlock: Equatable, Sendable {
    case tunnel, upgrade, body(ReplayBlockReason), noEffectiveRequest
    public static let staticCases: [ComposeEntryBlock] = [.tunnel, .upgrade, .noEffectiveRequest]
    public var localizationKey: String {
        switch self {
        case .tunnel: "compose.entry.blocked.tunnel"
        case .upgrade: "compose.entry.blocked.upgrade"
        case .body(let reason): reason.localizationKey
        case .noEffectiveRequest: "compose.entry.blocked.noEffective"
        }
    }
    public var localizedDescription: String { L10n.string(localizationKey) }
}

public enum ComposeRequestVariant: String, Sendable, Equatable, CaseIterable { case original, effective }

public enum ComposeEntry {
    public static func edit(_ flow: Flow, variant: ComposeRequestVariant = .original) -> ComposeEntryBlock? {
        if flow.method == "CONNECT" || flow.state == .tunnel { return .tunnel }
        let headers = flow.messages[.downstreamRequest]?.headers ?? flow.requestHeaders
        if HTTPMutationValidator.isUpgradeCandidate(headers) { return .upgrade }
        return variant == .effective && !effectiveAvailable(flow) ? .noEffectiveRequest : nil
    }
    private static func comparableFields(_ headers: [HeaderField], target: HTTPMessageTarget) -> [[String]] {
        var result: [[String]] = []
        var cookieIdx: Int?
        for field in ComposeDraft.strippingTransportFields(headers, target: target) {
            let name = field.name.lowercased()
            if name == "te" || name == "upgrade" { continue }
            if name == "cookie", let idx = cookieIdx { result[idx][1] += "; " + field.value }
            else {
                if name == "cookie" { cookieIdx = result.count }
                result.append([name, field.value])
            }
        }
        return result
    }
    public static func effectiveAvailable(_ flow: Flow) -> Bool {
        guard let upstream = flow.messages[.upstreamRequest], let upTarget = upstream.target else { return false }
        let (target, headers) = ComposeDraft.originalRequest(of: flow)
        return upTarget != target
            || comparableFields(headers, target: target) != comparableFields(upstream.headers, target: upTarget)
            || upstream.observedBytes != (flow.messages[.downstreamRequest]?.observedBytes ?? UInt64(max(0, flow.bytesSent)))
    }
    public static func replay(_ flow: Flow) -> ComposeEntryBlock? {
        if let block = edit(flow) { return block }
        if case .failure(let reason) = ReplayEligibility.evaluate(flow: flow) { return .body(reason) }
        return nil
    }
}

struct URLText {
    let base: Substring
    let query, fragment: Substring?
    init(_ text: String) {
        let hash = text.firstIndex(of: "#")
        fragment = hash.map { text[$0...] }
        let before = text[..<(hash ?? text.endIndex)]
        if let mark = before.firstIndex(of: "?") { (base, query) = (before[..<mark], before[before.index(after: mark)...]) }
        else { (base, query) = (before, nil) }
    }
}

struct WireTarget {
    let scheme, host: String
    let port: Int
    let authority: Substring
    let pathAndQuery: String
    var url: String { scheme + "://" + authority + pathAndQuery }
    func accepts(hostHeader: String) -> Bool { HTTPAuthority.accepts(hostHeader: hostHeader, scheme: scheme, host: host, port: port) }
    static func parse(_ text: String) -> Result<WireTarget, ComposeDraftIssue.Code> {
        guard let sep = text.range(of: "://") else { return .failure(.unsupportedScheme) }
        let scheme = text[..<sep.lowerBound]
        guard ["http", "https"].contains(scheme.lowercased()) else { return .failure(.unsupportedScheme) }
        let rest = text[sep.upperBound...]
        let end = rest.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" } ?? rest.endIndex
        let authority = rest[..<end]
        if authority.contains("@") { return .failure(.userinfoNotAllowed) }
        guard let (host, port) = HTTPAuthority.parse(authority, defaultPort: HTTPAuthority.defaultPort(scheme: String(scheme)), strictPort: true) else {
            return .failure(.invalidURL)
        }
        let parts = URLText(String(rest[end...]))
        let target = (parts.base.isEmpty ? "/" : String(parts.base)) + (parts.query.map { "?" + $0 } ?? "")
        guard hasValidEscapes(target) else { return .failure(.invalidPercentEncoding) }
        return .success(WireTarget(scheme: String(scheme), host: host, port: port, authority: authority, pathAndQuery: encodeForWire(target)))
    }
    private static func hasValidEscapes(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        let isHex: (UInt8) -> Bool = { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
        var i = 0
        while i < bytes.count {
            if bytes[i] == 37 {
                guard i + 2 < bytes.count, isHex(bytes[i + 1]), isHex(bytes[i + 2]) else { return false }
                i += 3
            } else { i += 1 }
        }
        return true
    }
    private static let wireBytes: Set<UInt8> = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~!$&'()*+,;=:@/?%".utf8)
    private static func encodeForWire(_ text: String) -> String {
        text.utf8.map { wireBytes.contains($0) ? String(UnicodeScalar($0)) : String(format: "%%%02X", $0) }.joined()
    }
}

enum HTTPTokens {
    private static let tokenExtras: Set<UInt8> = [33, 35, 36, 37, 38, 39, 42, 43, 45, 46, 94, 95, 96, 124, 126]
    static func isToken(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || tokenExtras.contains($0) }
    }
    static func isFieldValue(_ text: String) -> Bool { text.utf8.allSatisfy { $0 == 9 || ($0 >= 32 && $0 != 127) } }
}

public struct ComposeResultPresentation: Equatable, Sendable, Identifiable {
    public static let messageKeys = ["compose.response.partial", "compose.response.deliveryUnknown", "compose.response.summary", "compose.response.truncated"]
    public static var partialText: String { L10n.string("compose.response.partial") }
    public static var deliveryUnknownText: String { L10n.string("compose.response.deliveryUnknown") }
    public var id: UUID
    public var flowID: Int?
    public var response: ComposeResponseSnapshot?
    public var isPartial: Bool
    public var failureCode, failureMessage: String?
    public var delivery: ComposeDeliveryState
    public var elapsed: Duration?
    public init(id: UUID, outcome: ComposeOutcome, elapsed: Duration?) {
        (self.id, flowID, response, isPartial) = (id, outcome.flowID, outcome.response ?? outcome.partialResponse, outcome.response == nil && outcome.partialResponse != nil)
        (failureCode, failureMessage, delivery, self.elapsed) = (outcome.failure?.code, outcome.failure?.message, outcome.delivery, elapsed)
    }
    public var partialNotice: String? { isPartial ? Self.partialText : nil }
    public var deliveryNotice: String? { failureMessage != nil && delivery == .unknown && response == nil ? Self.deliveryUnknownText : nil }
}

public enum ComposeReplay {
    public static let messageKeys = ["compose.replay.held", "compose.replay.notSent"]
    public static func sendsImmediately(method: String) -> Bool { method == "GET" || method == "HEAD" || method == "OPTIONS" }
    public static func heldNotice(method: String) -> String { L10n.format("compose.replay.held", method) }
    public static var notSentNotice: String { L10n.string("compose.replay.notSent") }
}

@MainActor @Observable public final class ComposeViewModel: Identifiable {
    public enum Phase: Equatable, Sendable { case idle, sending, done, failed }
    public let id = UUID()
    public var draft: ComposeDraft
    public private(set) var phase: Phase = .idle
    public private(set) var result: ComposeResultPresentation?
    public private(set) var notice: String?
    public private(set) var fileError: String?
    public private(set) var isImportingFile = false
    public private(set) var importProgress: (done: Int64, total: Int64)?
    @ObservationIgnored private let client: any ComposeClient
    @ObservationIgnored private let files: (any ComposeBodyFiles)?
    @ObservationIgnored private let access: ScopedFileAccess
    @ObservationIgnored private let acquireBody: (@Sendable (BodyRef) throws -> HTTPBodyReadLease)?
    @ObservationIgnored private var importTask: Task<Void, Never>?
    @ObservationIgnored private var ownedAssets: Set<UUID> = []
    @ObservationIgnored private var isClosed = false
    @ObservationIgnored private var activeSendID: UUID?
    @ObservationIgnored private var baseline: ComposeDraft
    private var hasEditedURL = false
    private var hasTriedToSend = false
    public init(
        draft: ComposeDraft, client: any ComposeClient, files: (any ComposeBodyFiles)? = nil,
        access: ScopedFileAccess = .securityScoped, acquireBody: (@Sendable (BodyRef) throws -> HTTPBodyReadLease)? = nil
    ) {
        (self.draft, self.baseline, self.client, self.files, self.access, self.acquireBody) = (draft, draft, client, files, access, acquireBody)
    }
    public var importProgressText: String? {
        importProgress.map { L10n.format("compose.body.importing", Formatting.size(Int(clamping: $0.done)), Formatting.size(Int(clamping: $0.total))) }
    }
    public var issues: [ComposeDraftIssue] { draft.validate() }
    public var shownIssues: [ComposeDraftIssue] { (!hasEditedURL && !hasTriedToSend && draft.url.isEmpty) ? issues.filter { $0.field != .url } : issues }
    public var isSending: Bool { phase == .sending }
    public var canSend: Bool { phase != .sending && !issues.contains { $0.severity == .error } }
    public var isSendEnabled: Bool { phase != .sending && (canSend || !shownIssues.contains { $0.severity == .error }) }
    public var closeAssessment: ComposeCloseAssessment {
        ComposeCloseAssessment(isDirty: !draft.hasSameContent(as: baseline), isInFlight: phase == .sending || importTask != nil || isImportingFile)
    }
    public func setURL(_ text: String) {
        hasEditedURL = true
        draft.setURL(text)
    }
    public func send() async {
        guard phase != .sending, !isClosed else { return }
        hasTriedToSend = true
        guard let request = draft.outgoingRequest(id: UUID()) else { return }
        (baseline, notice, activeSendID, phase) = (draft, nil, request.id, .sending)
        let started = ContinuousClock.now
        let outcome = await client.send(request)
        guard activeSendID == request.id else { return }
        (activeSendID, result, phase) = (nil, ComposeResultPresentation(id: request.id, outcome: outcome, elapsed: started.duration(to: .now)), outcome.failure == nil ? .done : .failed)
    }
    public func replayOnOpen() async {
        guard ComposeReplay.sendsImmediately(method: draft.method) else {
            notice = ComposeReplay.heldNotice(method: draft.method)
            return
        }
        guard canSend else {
            notice = ComposeReplay.notSentNotice
            return
        }
        await send()
    }
    public func cancel() { if let id = activeSendID { client.cancel(id) } }
    public func closeConfirmed() async {
        cancel()
        await close()
    }
    public func cancelImport() { importTask?.cancel() }
    public func attachFile(_ url: URL) async {
        guard !isClosed, !isImportingFile else { return }
        fileError = nil
        guard let files else {
            fileError = L10n.string("compose.body.file.noFiles")
            return
        }
        isImportingFile = true
        let name = url.lastPathComponent
        let imported = try? await access.withAccess(to: url) { try await files.importFile(url, displayName: name) }
        isImportingFile = false
        guard let imported else {
            fileError = L10n.string("compose.body.file.importFailed")
            return
        }
        guard !isClosed else {
            await files.discard([imported.assetID])
            return
        }
        let stale = ownedAssets
        ownedAssets = [imported.assetID]
        importTask?.cancel()
        draft.body = .file(imported)
        if !stale.isEmpty { await files.discard(stale) }
    }
    public func removeFile() async {
        guard draft.body.file != nil else { return }
        (draft.body, fileError) = (.none, nil)
        await discardOwned()
    }
    public func close() async {
        isClosed = true
        let running = importTask
        running?.cancel()
        await running?.value
        await discardOwned()
    }
    public func importCapturedBody() async {
        guard !isClosed, importTask == nil, case .pending(let captured) = draft.body else { return }
        let task = Task { await self.runImport(captured) }
        importTask = task
        await task.value
        importTask = nil
    }
    private func runImport(_ captured: CapturedBodyImport) async {
        importProgress = (0, captured.size)
        defer { importProgress = nil }
        var imported: ComposeBodyFile?
        if let files, let acquireBody, let lease = try? acquireBody(captured.slice.ref) {
            let (base, chunk, total) = (captured.slice.offset, HTTPBodyReadLease.maxReadBytes, captured.size)
            imported = try? await files.importStream(expectedSize: total, displayName: captured.displayName) { offset, maxBytes in
                await self.setImportProgress(done: offset, total: total)
                return try await lease.read(offset: base + Int(offset), maxBytes: min(maxBytes, chunk))
            }
            lease.cancel()
        }
        guard let imported, let files else {
            if draft.body == .pending(captured) { arrive(.omitted(.importFailed), replacing: captured) }
            return
        }
        guard !isClosed, draft.body == .pending(captured), !Task.isCancelled else {
            await files.discard([imported.assetID])
            if !isClosed, draft.body == .pending(captured) { arrive(.omitted(.importFailed), replacing: captured) }
            return
        }
        ownedAssets.insert(imported.assetID)
        arrive(.file(imported), replacing: captured)
    }
    private func arrive(_ body: ComposeDraftBody, replacing captured: CapturedBodyImport) {
        draft.body = body
        if baseline.body == .pending(captured) { baseline.body = body }
    }
    private func setImportProgress(done: Int64, total: Int64) { importProgress = (done, total) }
    private func discardOwned() async {
        let owned = ownedAssets
        ownedAssets = []
        if !owned.isEmpty, let files { await files.discard(owned) }
    }
}

@MainActor @Observable public final class ComposeWorkspaceModel {
    public enum CloseChoice: Sendable { case saveDraft, discard, cancel }
    public struct Parked: Identifiable {
        public let id: UUID
        public let model: ComposeViewModel
        public let parkedAt: Date
    }
    public static let maxParked = 20
    public static let messageKeys = ["compose.page.untitled", "compose.tab.title"]
    public private(set) var tabs: [ComposeViewModel] = []
    public var selectedID: UUID?
    public private(set) var parked: [Parked] = []
    public private(set) var pendingClose: UUID?
    @ObservationIgnored private var closing: Set<UUID> = []
    @ObservationIgnored private let make: @MainActor (ComposeDraft) -> ComposeViewModel
    @ObservationIgnored private let now: () -> Date
    public init(make: @escaping @MainActor (ComposeDraft) -> ComposeViewModel, now: @escaping () -> Date = Date.init) {
        (self.make, self.now) = (make, now)
    }
    public var selected: ComposeViewModel? { tabs.first { $0.id == selectedID } }
    @discardableResult public func open(_ draft: ComposeDraft) -> ComposeViewModel {
        let model = make(draft)
        tabs.append(model)
        selectedID = model.id
        return model
    }
    @discardableResult public func newBlankTab() -> ComposeViewModel { open(ComposeDraft()) }
    public func cancelPendingClose() { pendingClose = nil }
    public func requestClose(_ id: UUID) async {
        guard pendingClose == nil, !closing.contains(id), let model = tabs.first(where: { $0.id == id }) else { return }
        if model.closeAssessment == .none {
            closing.insert(id)
            await model.close()
            removeTab(id)
            closing.remove(id)
        } else { pendingClose = id }
    }
    public func resolveClose(_ choice: CloseChoice) async {
        guard let id = pendingClose else { return }
        pendingClose = nil
        guard choice != .cancel, let model = tabs.first(where: { $0.id == id }) else { return }
        if choice == .saveDraft {
            model.cancel()
            removeTab(id)
            parked.insert(Parked(id: model.id, model: model, parkedAt: now()), at: 0)
            if parked.count > Self.maxParked { await parked.removeLast().model.close() }
        } else {
            await model.closeConfirmed()
            removeTab(id)
        }
    }
    public func reopen(_ parkedID: UUID) {
        guard let index = parked.firstIndex(where: { $0.id == parkedID }) else { return }
        let entry = parked.remove(at: index)
        tabs.append(entry.model)
        selectedID = entry.model.id
    }
    public func discardParked(_ parkedID: UUID) async {
        if let index = parked.firstIndex(where: { $0.id == parkedID }) { await parked.remove(at: index).model.close() }
    }
    public static func title(of model: ComposeViewModel, localizer: Localizer = L10n.localizer) -> String {
        guard let host = URLComponents(string: model.draft.url)?.host, !host.isEmpty else { return localizer.string("compose.page.untitled") }
        return localizer.format("compose.tab.title", arguments: [model.draft.method, host])
    }
    private func removeTab(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs.remove(at: index)
        if selectedID == id { selectedID = index < tabs.count ? tabs[index].id : tabs.last?.id }
    }
}

public struct RepeatOptions: Equatable, Sendable {
    public static let countRange = 1...1000, concurrencyRange = 1...10, intervalMillisecondsRange = 0...60_000
    public var count = 10, concurrency = 1, intervalMilliseconds = 0
    public var applyRules = false
    public init() {}
    public var isValid: Bool {
        Self.countRange.contains(count) && Self.concurrencyRange.contains(concurrency) && Self.intervalMillisecondsRange.contains(intervalMilliseconds)
    }
    public func clamped() -> RepeatOptions {
        var o = self
        o.count = min(max(count, Self.countRange.lowerBound), Self.countRange.upperBound)
        o.concurrency = min(max(concurrency, Self.concurrencyRange.lowerBound), Self.concurrencyRange.upperBound)
        o.intervalMilliseconds = min(max(intervalMilliseconds, Self.intervalMillisecondsRange.lowerBound), Self.intervalMillisecondsRange.upperBound)
        return o
    }
}

public enum RepeatField: Sendable, CaseIterable {
    case count, concurrency, interval
    public var range: ClosedRange<Int> {
        switch self {
        case .count: RepeatOptions.countRange
        case .concurrency: RepeatOptions.concurrencyRange
        case .interval: RepeatOptions.intervalMillisecondsRange
        }
    }
}
public enum RepeatFieldIssue: Equatable, Sendable { case notANumber, outOfRange(ClosedRange<Int>) }

public struct RepeatProgress: Equatable, Sendable {
    public var total = 0, started = 0, succeeded = 0, failed = 0, cancelled = 0
    public var finished: Int { succeeded + failed + cancelled }
}

public struct RepeatFailure: Equatable, Sendable {
    public var index: Int
    public var code, message: String
}

public enum RepeatSafety {
    public static func requiresConfirmation(method: String) -> Bool { !ComposeReplay.sendsImmediately(method: method) }
}

@MainActor @Observable public final class RepeatRunModel {
    public enum Phase: Equatable, Sendable { case ready, running, finished, cancelled }
    public static let failureLimit = 20
    public static let invalidDraftCode = "repeat.invalidDraft"
    public let runID: UUID
    public var confirmedUnsafe = false
    public private(set) var phase = Phase.ready
    public private(set) var progress = RepeatProgress()
    public private(set) var failures: [RepeatFailure] = []
    public private(set) var flowIDs: [Int] = []
    private var storedOptions: RepeatOptions
    private var fieldTexts: [RepeatField: String] = [:]
    @ObservationIgnored public let draft: ComposeDraft
    @ObservationIgnored private let client: any ComposeClient
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private var nextIndex = 1
    @ObservationIgnored private var inFlight: Set<UUID> = []
    @ObservationIgnored private var cancelRequested = false
    @ObservationIgnored private var runTask: Task<Void, Never>?
    public init(
        draft: ComposeDraft, client: any ComposeClient, options: RepeatOptions = RepeatOptions(), runID: UUID = UUID(),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        (self.draft, self.client, self.storedOptions, self.runID, self.sleep) = (draft, client, options, runID, sleep)
        syncTexts()
    }
    public var options: RepeatOptions {
        get { storedOptions }
        set {
            guard phase == .ready else { return }
            if newValue.count != storedOptions.count { confirmedUnsafe = false }
            let changed = (newValue.count, newValue.concurrency, newValue.intervalMilliseconds) != (storedOptions.count, storedOptions.concurrency, storedOptions.intervalMilliseconds)
            storedOptions = newValue
            if changed { syncTexts() }
        }
    }
    public func text(of field: RepeatField) -> String { fieldTexts[field] ?? "" }
    public func setText(_ text: String, of field: RepeatField) {
        guard phase == .ready else { return }
        fieldTexts[field] = text
        guard let value = Self.parse(text) else { return }
        switch field {
        case .count:
            if value != storedOptions.count { confirmedUnsafe = false }
            storedOptions.count = value
        case .concurrency: storedOptions.concurrency = value
        case .interval: storedOptions.intervalMilliseconds = value
        }
    }
    public func issue(of field: RepeatField) -> RepeatFieldIssue? {
        guard let value = Self.parse(text(of: field)) else { return .notANumber }
        return field.range.contains(value) ? nil : .outOfRange(field.range)
    }
    public func message(of field: RepeatField) -> String? {
        switch issue(of: field) {
        case nil: nil
        case .notANumber?: L10n.string("repeat.sheet.error.notNumber")
        case .outOfRange(let range)?: L10n.format("repeat.sheet.error.range", range.lowerBound, range.upperBound)
        }
    }
    public var requiresConfirmation: Bool { RepeatSafety.requiresConfirmation(method: draft.method) }
    public var canStart: Bool {
        phase == .ready && RepeatField.allCases.allSatisfy { issue(of: $0) == nil } && storedOptions.isValid && (!requiresConfirmation || confirmedUnsafe)
    }
    private static func parse(_ text: String) -> Int? {
        let trimmed = text.trimmed
        return !trimmed.isEmpty && trimmed.allSatisfy({ ($0.isASCII && $0.isNumber) || $0 == "-" || $0 == "+" }) ? Int(trimmed) : nil
    }
    private func syncTexts() {
        fieldTexts = [.count: "\(storedOptions.count)", .concurrency: "\(storedOptions.concurrency)", .interval: "\(storedOptions.intervalMilliseconds)"]
    }
    public func start() async {
        guard canStart else { return }
        let options = storedOptions
        (phase, progress) = (.running, RepeatProgress(total: options.count))
        guard let template = draft.outgoingRequest(id: UUID()) else {
            failures = [RepeatFailure(index: 0, code: Self.invalidDraftCode, message: L10n.string("repeat.failure.invalidDraft"))]
            phase = .finished
            return
        }
        let task = Task { @MainActor in
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<min(options.concurrency, options.count) { group.addTask { await self.runLane(options, template: template) } }
            }
        }
        runTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { Task { @MainActor in self.cancel() } }
        runTask = nil
        phase = cancelRequested && (progress.started < progress.total || progress.cancelled > 0) ? .cancelled : .finished
    }
    public func cancel() {
        guard phase == .running, !cancelRequested else { return }
        cancelRequested = true
        inFlight.forEach(client.cancel)
        runTask?.cancel()
    }
    private func runLane(_ options: RepeatOptions, template: ComposeOutgoingRequest) async {
        while !cancelRequested, nextIndex <= options.count {
            let index = nextIndex
            nextIndex += 1
            var req = template
            (req.id, req.applyRules, req.repeatTag) = (UUID(), options.applyRules, RepeatRunTag(runID: runID, index: index, total: options.count))
            progress.started += 1
            inFlight.insert(req.id)
            let outcome = await client.send(req)
            inFlight.remove(req.id)
            if let flowID = outcome.flowID { flowIDs.append(flowID) }
            if let failure = outcome.failure {
                if failure.isCancellation { progress.cancelled += 1 }
                else {
                    progress.failed += 1
                    if failures.count < Self.failureLimit { failures.append(RepeatFailure(index: index, code: failure.code, message: failure.message)) }
                }
            } else { progress.succeeded += 1 }
            guard options.intervalMilliseconds > 0, !cancelRequested, nextIndex <= options.count else { continue }
            if (try? await sleep(.milliseconds(options.intervalMilliseconds))) == nil { return }
        }
    }
}
