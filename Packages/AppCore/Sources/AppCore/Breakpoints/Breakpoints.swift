import FlowStore
import Foundation
import Observation
import RulesEngine
import Viewers

public struct BreakpointTicketToken: Hashable, Sendable {
    public var id: UUID
    public var generation, revision: UInt64
    public init(id: UUID, generation: UInt64, revision: UInt64) { (self.id, self.generation, self.revision) = (id, generation, revision) }
}

public enum BreakpointTicketPhase: String, Sendable, Equatable {
    case pausedHeaders, collectingBody, pausedBody, forwarding, ended
}

public struct BreakpointTicketSnapshot: Sendable, Identifiable, Equatable {
    public var token: BreakpointTicketToken
    public var flowID: Int?
    public var direction: HTTPMessageDirection
    public var originalHead, effectiveHead: HTTPMessageHead
    public var isLocalRoute, isCompose, bodyTooLargeToCollect: Bool
    public var mode: BreakpointPauseMode
    public var phase: BreakpointTicketPhase
    public var matchedAt, deadline: Date
    public var matchedRuleIDs: [UUID]
    public var matchedRuleCount: Int
    public var bodyLength: Int64?
    public var id: UUID { token.id }
    public var requestTarget: HTTPMessageTarget? { if case .request(let t, _) = effectiveHead { t } else { nil } }
    public var status: Int? { if case .response(let s, _, _) = effectiveHead { s } else { nil } }
    public init(
        token: BreakpointTicketToken, flowID: Int?, direction: HTTPMessageDirection, originalHead: HTTPMessageHead,
        effectiveHead: HTTPMessageHead, isLocalRoute: Bool, isCompose: Bool, mode: BreakpointPauseMode,
        phase: BreakpointTicketPhase, matchedAt: Date, deadline: Date, matchedRuleIDs: [UUID], matchedRuleCount: Int,
        bodyLength: Int64?, bodyTooLargeToCollect: Bool
    ) {
        (self.token, self.flowID, self.direction, self.originalHead, self.effectiveHead) = (token, flowID, direction, originalHead, effectiveHead)
        (self.isLocalRoute, self.isCompose, self.mode, self.phase, self.matchedAt, self.deadline) = (isLocalRoute, isCompose, mode, phase, matchedAt, deadline)
        (self.matchedRuleIDs, self.matchedRuleCount, self.bodyLength, self.bodyTooLargeToCollect) = (matchedRuleIDs, matchedRuleCount, bodyLength, bodyTooLargeToCollect)
    }
}

public struct BreakpointImportedBody: Sendable, Equatable {
    public var id: UUID
    public var size: Int64
    public var fileName: String
    public init(id: UUID, size: Int64, fileName: String) { (self.id, self.size, self.fileName) = (id, size, fileName) }
}

public enum BreakpointBodyReplacement: Sendable, Equatable { case unchanged, replace(Data), file(BreakpointImportedBody) }

public struct BreakpointClientEdit: Sendable, Equatable {
    public var head: HTTPMessageHead
    public var body: BreakpointBodyReplacement
    public var encodingChoice: BodyEncodingChoice
}

public enum BreakpointClientCommand: Sendable, Equatable {
    case `continue`(BreakpointTicketToken, BreakpointClientEdit)
    case cancel(BreakpointTicketToken)
    case collectBody(BreakpointTicketToken)
}

public enum BreakpointClientResult: Sendable, Equatable { case accepted, expired, invalid, unsupported }

public struct BreakpointBodyPreview: Sendable, Equatable {
    public var data: Data
    public var totalLength: Int64
    public init(data: Data, totalLength: Int64) { (self.data, self.totalLength) = (data, totalLength) }
}

public protocol BreakpointClient: Sendable {
    func tickets() async -> [BreakpointTicketSnapshot]
    func changes() -> AsyncStream<UInt64>
    func loadBody(_ token: BreakpointTicketToken, maxBytes: Int) async throws -> BreakpointBodyPreview
    func perform(_ command: BreakpointClientCommand) async -> BreakpointClientResult
    func replaceBodyFromFile(_ token: BreakpointTicketToken, url: URL) async throws -> BreakpointImportedBody
    func setAdmission(enabled: Bool, cancelExisting: Bool) async
    func cancelTickets(forFlows flowIDs: Set<Int>) async
}

@MainActor public final class HTTPEditorMemoryBudget {
    public let totalBytes: Int
    public let perEditorBytes: Int
    public private(set) var reservedBytes = 0
    public private(set) var peakReservedBytes = 0
    public init(totalBytes: Int, perEditorBytes: Int) { (self.totalBytes, self.perEditorBytes) = (max(0, totalBytes), max(0, perEditorBytes)) }
    public convenience init(limits: RulesLimits) { self.init(totalBytes: limits.editorMemoryBytes, perEditorBytes: limits.editorBodyBytes) }
    public func reserve(bytes: Int) -> HTTPEditorReservation? { reserveMore(bytes) ? HTTPEditorReservation(budget: self, bytes: bytes) : nil }
    fileprivate func reserveMore(_ bytes: Int) -> Bool {
        guard bytes >= 0, bytes <= totalBytes - reservedBytes else { return false }
        reservedBytes += bytes
        peakReservedBytes = max(peakReservedBytes, reservedBytes)
        return true
    }
    fileprivate func give(back bytes: Int) { reservedBytes -= bytes }
}

@MainActor public final class HTTPEditorReservation {
    private weak var budget: HTTPEditorMemoryBudget?
    public private(set) var bytes: Int
    fileprivate init(budget: HTTPEditorMemoryBudget, bytes: Int) { (self.budget, self.bytes) = (budget, bytes) }
    public func grow(by extra: Int) -> Bool {
        guard let budget, extra >= 0, budget.reserveMore(extra) else { return false }
        bytes += extra
        return true
    }
    public func shrink(to count: Int) {
        guard let budget, count >= 0, count < bytes else { return }
        budget.give(back: bytes - count)
        bytes = count
    }
    public func release() {
        budget?.give(back: bytes)
        (budget, bytes) = (nil, 0)
    }
}

public enum HTTPBoundarySelection: String, Sendable, CaseIterable, Identifiable {
    case decoded, raw
    public var id: String { rawValue }
    public var localizationKey: String { "breakpoints.body.\(rawValue)" }
}

public enum BreakpointBodyContent: Equatable, Sendable {
    case streaming, collecting, tooLargeToCollect, loading, text
    case readOnlyText(truncated: Bool), hex(Data, truncated: Bool)
    case budgetExhausted, loadFailed
    public var messageKey: String? {
        switch self {
        case .streaming: "breakpoints.body.streaming"
        case .collecting: "breakpoints.body.collecting"
        case .tooLargeToCollect: "breakpoints.body.tooLargeToCollect"
        case .loading: "breakpoints.body.loading"
        case .text: nil
        case .readOnlyText: "breakpoints.body.readOnlyTooLarge"
        case .hex: "breakpoints.body.hexReadOnly"
        case .budgetExhausted: "breakpoints.body.budgetExhausted"
        case .loadFailed: "breakpoints.body.loadFailed"
        }
    }
    public static let messageKeys = [
        "breakpoints.body.streaming", "breakpoints.body.collecting", "breakpoints.body.tooLargeToCollect",
        "breakpoints.body.loading", "breakpoints.body.readOnlyTooLarge", "breakpoints.body.hexReadOnly",
        "breakpoints.body.budgetExhausted", "breakpoints.body.loadFailed", "breakpoints.body.decodedNotice",
    ]
}

public enum BreakpointEditorField: Hashable, Sendable {
    case method, url, status, reason, headers, body, message, header(UUID)
}

public enum BreakpointEditIssue: String, CaseIterable, Sendable {
    case invalidMethod, invalidURL, invalidStatus, invalidReason, invalidHeader, protectedHeader
    case headerBlockTooLarge, invalidFraming, encodingChoiceRequired, bodyTooLarge
    case decodedEditNotShown, replacementFileUnavailable, rejected
    public var localizationKey: String { "breakpoints.issue.\(rawValue)" }
    init(_ code: HTTPMutationError.Code) {
        self = switch code {
        case .invalidHeaderName, .invalidHeaderValue: .invalidHeader
        case .protectedHeader, .nominatedHeader: .protectedHeader
        case .headerBlockTooLarge, .tooManyHeaderFields: .headerBlockTooLarge
        case .invalidMethod, .connectNotAllowed: .invalidMethod
        case .invalidScheme, .invalidHost, .userinfoNotAllowed, .fragmentNotAllowed, .invalidPort, .invalidPath: .invalidURL
        case .invalidStatus: .invalidStatus
        case .invalidReason: .invalidReason
        case .invalidContentLength, .invalidFraming: .invalidFraming
        case .encodingChoiceRequired: .encodingChoiceRequired
        case .bodyIncomplete, .messageKindMismatch: .rejected
        }
    }
}

@MainActor @Observable public final class BreakpointEditorModel: Identifiable {
    public let id: UUID
    public private(set) var ticket: BreakpointTicketSnapshot
    public var method: String
    public var url: String
    public var status: String
    public var reason: String
    public var headers: [HeaderFieldRow]
    public var bodyText = ""
    public var boundary: HTTPBoundarySelection = .decoded
    public private(set) var body: BreakpointBodyContent
    public private(set) var fieldErrors: [BreakpointEditorField: BreakpointEditIssue] = [:]
    public private(set) var isEncoded = false
    public private(set) var replacementFile: BreakpointImportedBody?
    public private(set) var isImportingFile = false
    public let limits: RulesLimits
    @ObservationIgnored private let client: any BreakpointClient
    @ObservationIgnored private let budget: HTTPEditorMemoryBudget
    @ObservationIgnored private var reservation: HTTPEditorReservation?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var originalText: String?
    @ObservationIgnored private var rawBody: Data?
    @ObservationIgnored private var rawTruncated = false
    @ObservationIgnored private var initialHead: HTTPMessageHead
    @ObservationIgnored private var initialLine: [String] = []
    @ObservationIgnored private(set) var isClosed = false
    public init(ticket: BreakpointTicketSnapshot, client: any BreakpointClient, budget: HTTPEditorMemoryBudget, limits: RulesLimits = RulesLimits()) {
        (id, self.ticket, self.client, self.budget, self.limits, initialHead) = (ticket.id, ticket, client, budget, limits, ticket.effectiveHead)
        switch ticket.effectiveHead {
        case .request(let target, _): (method, url, status, reason) = (target.method, BreakpointURL.display(target), "", "")
        case .response(let code, let phrase, _): (method, url, status, reason) = ("", "", String(code), phrase ?? "")
        }
        headers = ticket.effectiveHead.headers.rows
        body = Self.unloadedContent(for: ticket)
        initialLine = [method, url, status, reason]
    }
    public var canEditTarget: Bool { ticket.direction == .request && !ticket.isLocalRoute }
    public var canEditBody: Bool { body == .text && (!isEncoded || boundary == .decoded) && replacementFile == nil }
    private var hasTextEdit: Bool { if case .text = body, let orig = originalText { bodyText != orig } else { false } }
    public var hasHiddenDecodedEdit: Bool { isEncoded && boundary == .raw && hasTextEdit }
    public var canReplaceBodyFromFile: Bool { ticket.phase == .pausedBody && !(ticket.direction == .request && ticket.isLocalRoute) && !isClosed }
    public var displayedBody: BreakpointBodyContent { isEncoded && boundary == .raw ? (rawBody.map { .hex($0, truncated: rawTruncated) } ?? body) : body }
    public var isDirty: Bool { hasTextEdit || replacementFile != nil || [method, url, status, reason] != initialLine || currentHeadFields() != initialHead.headers }
    public var canCollectBody: Bool { ticket.phase == .pausedHeaders && !ticket.bodyTooLargeToCollect }
    public var reservedBytes: Int { reservation?.bytes ?? 0 }
    public func replaceBody(from url: URL, access: ScopedFileAccess = .securityScoped) async {
        guard canReplaceBodyFromFile, !isImportingFile else { return }
        (isImportingFile, fieldErrors[.body]) = (true, nil)
        let (client, token) = (self.client, ticket.token)
        let imported = try? await access.withAccess(to: url) { try await client.replaceBodyFromFile(token, url: url) }
        isImportingFile = false
        guard !isClosed else { return }
        if let imported { replacementFile = imported } else { fieldErrors[.body] = .replacementFileUnavailable }
    }
    func update(_ snapshot: BreakpointTicketSnapshot) {
        guard snapshot.id == id, !isClosed else { return }
        let phaseChanged = snapshot.phase != ticket.phase
        ticket = snapshot
        if phaseChanged, loadTask == nil, reservation == nil { body = Self.unloadedContent(for: snapshot) }
    }
    public func loadBodyIfNeeded() async {
        if let loadTask {
            await loadTask.value
            return
        }
        guard !isClosed, ticket.phase == .pausedBody else { return }
        let task = Task { @MainActor in await self.performLoad() }
        loadTask = task
        await task.value
        if loadTask == task, body == .budgetExhausted || body == .loadFailed { loadTask = nil }
    }
    public func close() {
        (isClosed, rawBody) = (true, nil)
        releaseReservation()
    }
    public func revert() {
        let fresh = BreakpointEditorModel(ticket: ticket, client: client, budget: budget, limits: limits)
        (method, url, status, reason, headers, replacementFile, fieldErrors) = (fresh.method, fresh.url, fresh.status, fresh.reason, fresh.headers, nil, [:])
        if let originalText, case .text = body { bodyText = originalText }
    }
    func continueCommand() -> BreakpointClientCommand? {
        fieldErrors = [:]
        let fields = currentHeadFields()
        let head: HTTPMessageHead
        switch ticket.effectiveHead {
        case .request(let paused, _):
            var target = paused
            if canEditTarget {
                guard let parsed = BreakpointURL.parse(url, method: method.trimmed) else {
                    fieldErrors[.url] = .invalidURL
                    return nil
                }
                target = parsed
            }
            head = .request(target, headers: fields)
        case .response:
            guard let code = Int(status.trimmed) else {
                fieldErrors[.status] = .invalidStatus
                return nil
            }
            head = .response(status: code, reason: reason.nilIfEmpty, headers: fields)
        }
        var (replacement, choice) = (BreakpointBodyReplacement.unchanged, BodyEncodingChoice.unchanged)
        if let replacementFile {
            (replacement, choice) = (.file(replacementFile), Self.realEncoding(in: ticket.effectiveHead.headers) == nil ? .unchanged : .removeEncoding)
        } else if hasHiddenDecodedEdit {
            fieldErrors[.body] = .decodedEditNotShown
            return nil
        } else if hasTextEdit {
            let data = Data(bodyText.utf8)
            guard data.count <= budget.perEditorBytes, data.count <= limits.editorBodyBytes else {
                fieldErrors[.body] = .bodyTooLarge
                return nil
            }
            (replacement, choice) = (.replace(data), isEncoded ? .removeEncoding : .unchanged)
        }
        do {
            if ticket.phase == .pausedBody {
                let length: Int64? = switch replacement {
                case .unchanged: ticket.bodyLength
                case .replace(let data): Int64(data.count)
                case .file(let file): file.size
                }
                let descriptor = HTTPBodyDescriptor(length: length, complete: true, changed: replacement != .unchanged, encodingChoice: choice)
                let reconciled = Self.replacingFraming(head, with: ticket.effectiveHead.headers)
                try HTTPMutationValidator.validateEdit(original: ticket.effectiveHead, edited: reconciled, body: descriptor, limits: limits)
                _ = try HTTPMutationValidator.normalize(head: reconciled, body: descriptor, limits: limits)
            } else {
                try HTTPMutationValidator.validateEdit(
                    original: ticket.effectiveHead, edited: head, body: HTTPBodyDescriptor(length: nil, complete: false, changed: false),
                    upgradeCandidate: HTTPMutationValidator.isUpgradeCandidate(ticket.originalHead.headers), limits: limits)
            }
        } catch let error as HTTPMutationError {
            fieldErrors[field(for: error.field)] = BreakpointEditIssue(error.code)
            return nil
        } catch {
            fieldErrors[.message] = .rejected
            return nil
        }
        return .continue(ticket.token, BreakpointClientEdit(head: head, body: replacement, encodingChoice: choice))
    }
    func markRejected() { fieldErrors = [.message: .rejected] }
    private func performLoad() async {
        let wanted = Int(min(max(0, ticket.bodyLength ?? 0), Int64(budget.perEditorBytes)))
        guard let reservation = budget.reserve(bytes: wanted) else {
            body = .budgetExhausted
            return
        }
        (self.reservation, body) = (reservation, .loading)
        let preview: BreakpointBodyPreview
        do { preview = try await client.loadBody(ticket.token, maxBytes: wanted) } catch {
            releaseReservation()
            if !isClosed { body = .loadFailed }
            return
        }
        guard !isClosed else {
            releaseReservation()
            return
        }
        let raw = preview.data.count > wanted ? preview.data.prefix(wanted) : preview.data
        reservation.shrink(to: raw.count)
        let (truncated, utf8) = (Int64(raw.count) < preview.totalLength, Self.isUTF8Compatible(ticket.effectiveHead.headers))
        if let encoding = Self.realEncoding(in: ticket.effectiveHead.headers) {
            (isEncoded, rawBody, rawTruncated, body) = (true, raw, truncated, .hex(raw, truncated: truncated))
            guard !truncated, utf8 else { return }
            let cap = min(budget.perEditorBytes, budget.totalBytes - budget.reservedBytes)
            guard cap > 0, reservation.grow(by: cap) else { return }
            let decoded = await Task.detached(priority: .userInitiated) { () -> (count: Int, text: String?) in
                let r = BodyDecoder.decode(raw, contentEncoding: encoding, maxOutputBytes: cap)
                return r.error == nil ? (r.data.count, Self.text(r.data)) : (0, nil)
            }.value
            guard !isClosed else { return }
            guard let text = decoded.text else {
                reservation.shrink(to: raw.count)
                return
            }
            reservation.shrink(to: raw.count + decoded.count)
            setText(text)
        } else if utf8, let text = Self.text(raw, allowingCutSequence: truncated) {
            if truncated { (bodyText, body) = (text, .readOnlyText(truncated: true)) } else { setText(text) }
        } else { body = .hex(raw, truncated: truncated) }
    }
    private func setText(_ text: String) { (originalText, bodyText, body) = (text, text, .text) }
    private func releaseReservation() {
        reservation?.release()
        reservation = nil
    }
    private func currentHeadFields() -> [HeaderField] { headers.filter { !($0.name.isEmpty && $0.value.isEmpty) }.fields }
    private func field(for field: HTTPMutationError.Field) -> BreakpointEditorField {
        switch field {
        case .method: canEditTarget ? .method : .message
        case .scheme, .host, .port, .path: canEditTarget ? .url : .message
        case .status: .status
        case .reason: .reason
        case .header(let name), .headerValue(let name):
            headers.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }).map { .header($0.id) } ?? .headers
        case .headers, .contentLength: .headers
        case .body, .trailers, .contentEncoding: .body
        case .message, .trailer: .message
        }
    }
    private static func unloadedContent(for ticket: BreakpointTicketSnapshot) -> BreakpointBodyContent {
        switch ticket.phase {
        case .collectingBody: .collecting
        case .pausedBody: .loading
        default: ticket.bodyTooLargeToCollect ? .tooLargeToCollect : .streaming
        }
    }
    private static func realEncoding(in headers: [HeaderField]) -> String? {
        let joined = headers.filter { $0.name.caseInsensitiveCompare("Content-Encoding") == .orderedSame }.map(\.value).joined(separator: ",")
        let real = joined.split(separator: ",").map { String($0).trimmed.lowercased() }.filter { !$0.isEmpty && $0 != "identity" }
        return real.isEmpty ? nil : joined
    }
    private static func isUTF8Compatible(_ headers: [HeaderField]) -> Bool {
        let trimChars = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"'"))
        for field in headers where field.name.caseInsensitiveCompare("Content-Type") == .orderedSame {
            for param in field.value.split(separator: ";").dropFirst() {
                let pair = param.split(separator: "=", maxSplits: 1)
                guard pair.count == 2, String(pair[0]).trimmed.lowercased() == "charset" else { continue }
                let charset = pair[1].trimmingCharacters(in: trimChars).lowercased()
                if charset != "utf-8" && charset != "utf8" { return false }
            }
        }
        return true
    }
    nonisolated private static func text(_ data: Data, allowingCutSequence: Bool = false) -> String? {
        guard !data.contains(0) else { return nil }
        if let text = String(data: data, encoding: .utf8) { return text }
        guard allowingCutSequence else { return nil }
        return (1...3).lazy.filter { data.count > $0 }.compactMap { String(data: data.dropLast($0), encoding: .utf8) }.first
    }
    private static func replacingFraming(_ head: HTTPMessageHead, with fields: [HeaderField]) -> HTTPMessageHead {
        let names: Set<String> = ["content-length", "transfer-encoding", "trailer"]
        let headers = head.headers.filter { !names.contains($0.name.lowercased()) } + fields.filter { names.contains($0.name.lowercased()) }
        return switch head {
        case .request(let target, _): .request(target, headers: headers)
        case .response(let status, let reason, _): .response(status: status, reason: reason, headers: headers)
        }
    }
}

public enum BreakpointURL {
    public static func display(_ target: HTTPMessageTarget) -> String {
        HTTPAuthority.origin(scheme: target.scheme, host: target.host, port: target.port) + target.pathAndQuery
    }
    public static func parse(_ text: String, method: String) -> HTTPMessageTarget? {
        let trimmed = text.trimmed
        guard let sep = trimmed.range(of: "://") else { return nil }
        let scheme = trimmed[..<sep.lowerBound].lowercased()
        guard !scheme.isEmpty else { return nil }
        let rest = trimmed[sep.upperBound...]
        let end = rest.firstIndex { $0 == "/" || $0 == "?" } ?? rest.endIndex
        guard let (host, port) = HTTPAuthority.parse(rest[..<end], defaultPort: HTTPAuthority.defaultPort(scheme: scheme), strictPort: false) else { return nil }
        let tail = String(rest[end...])
        let pathAndQuery = tail.isEmpty ? "/" : (tail.hasPrefix("?") ? "/" + tail : tail)
        return HTTPMessageTarget(scheme: scheme, host: host, port: port, method: method, pathAndQuery: pathAndQuery)
    }
}

public enum BreakpointNotice: Equatable, Sendable {
    case ended(draftDiscarded: Bool), expired, bodyUnavailable, actionRejected
    public var localizationKey: String {
        switch self {
        case .ended(let discarded): discarded ? "breakpoints.notice.endedDraftDiscarded" : "breakpoints.notice.ended"
        case .expired: "breakpoints.notice.expired"
        case .bodyUnavailable: "breakpoints.notice.bodyUnavailable"
        case .actionRejected: "breakpoints.notice.actionRejected"
        }
    }
}

public enum BreakpointEnded: Equatable, Sendable { case timedOut, aborted }

public enum BreakpointCountdown {
    public static let warningSeconds = 10
    public static func remainingSeconds(until deadline: Date, now: Date) -> Int {
        let interval = deadline.timeIntervalSince(now)
        return interval > 0 ? Int(interval.rounded(.up)) : 0
    }
    public static func isWarning(remainingSeconds: Int) -> Bool { remainingSeconds <= warningSeconds }
}

@MainActor @Observable public final class BreakpointQueueModel {
    public private(set) var tickets: [BreakpointTicketSnapshot] = []
    public private(set) var selectedID: UUID?
    public private(set) var notice: BreakpointNotice?
    public private(set) var isPerforming = false
    public private(set) var admissionEnabled = true
    public private(set) var isConfirmingAdmissionOff = false
    @ObservationIgnored private var viewedFlowID: Int?
    private var endedByFlow: [Int: BreakpointEnded] = [:]
    @ObservationIgnored private var endedOrder: [Int] = []
    static let endedLimit = 64
    public let budget: HTTPEditorMemoryBudget
    public let limits: RulesLimits
    @ObservationIgnored private let client: any BreakpointClient
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var editors: [UUID: BreakpointEditorModel] = [:]
    @ObservationIgnored private var subscription: Task<Void, Never>?
    @ObservationIgnored private var refreshGeneration = 0
    @ObservationIgnored private var performingID: UUID?
    @ObservationIgnored var refreshObserver: (@MainActor () -> Void)?
    public init(client: any BreakpointClient, limits: RulesLimits = RulesLimits(), now: @escaping @Sendable () -> Date = Date.init) {
        (self.client, self.limits, self.now, budget) = (client, limits, now, HTTPEditorMemoryBudget(limits: limits))
    }
    public var pendingCount: Int { tickets.count }
    public var pausedFlowIDs: [Int] {
        var seen = Set<Int>()
        return tickets.compactMap(\.flowID).filter { seen.insert($0).inserted }
    }
    public func ticket(forFlow id: Int) -> BreakpointTicketSnapshot? { tickets.first { $0.flowID == id } }
    public func selectFlow(_ id: Int?) {
        select(id.flatMap { ticket(forFlow: $0)?.id })
        viewedFlowID = id
    }
    public func ended(forFlow id: Int) -> BreakpointEnded? { endedByFlow[id] }
    public func acknowledgeEnded(forFlow id: Int) {
        endedByFlow[id] = nil
        endedOrder.removeAll { $0 == id }
    }
    public var selectedEditor: BreakpointEditorModel? { selectedID.flatMap { editors[$0] } }
    public func editor(for id: UUID) -> BreakpointEditorModel? { editors[id] }
    public func dismissNotice() { notice = nil }
    public func cancelAdmissionOff() { isConfirmingAdmissionOff = false }
    private func recordEnded(_ ticket: BreakpointTicketSnapshot, _ reason: BreakpointEnded) {
        guard let flow = ticket.flowID else { return }
        acknowledgeEnded(forFlow: flow)
        endedByFlow[flow] = reason
        endedOrder.append(flow)
        if endedOrder.count > Self.endedLimit { endedByFlow[endedOrder.removeFirst()] = nil }
    }
    public func start() {
        guard subscription == nil else { return }
        let changes = client.changes()
        subscription = Task { [weak self] in
            for await _ in changes {
                guard let self else { return }
                await self.refresh()
            }
        }
    }
    public func refresh() async {
        refreshGeneration += 1
        let gen = refreshGeneration
        let read = await client.tickets()
        guard gen == refreshGeneration else { return }
        let latest = read.sorted { ($0.matchedAt, $0.id.uuidString) < ($1.matchedAt, $1.id.uuidString) }
        let (previous, current) = (Set(tickets.map(\.id)), Set(latest.map(\.id)))
        tickets = latest
        let time = now()
        for ticket in editors.values.map(\.ticket).filter({ !current.contains($0.id) && $0.id != performingID })
            .sorted(by: { ($0.matchedAt, $0.id.uuidString) < ($1.matchedAt, $1.id.uuidString) })
        {
            recordEnded(ticket, time >= ticket.deadline ? .timedOut : .aborted)
        }
        for flow in latest.compactMap(\.flowID) where endedByFlow[flow] != nil { acknowledgeEnded(forFlow: flow) }
        var (discarded, selectedEnded) = (false, false)
        for (id, editor) in editors where !current.contains(id) && id != performingID {
            if editor.isDirty { discarded = true }
            editor.close()
            editors[id] = nil
        }
        if let selectedID, !current.contains(selectedID), selectedID != performingID { (selectedEnded, self.selectedID) = (true, nil) }
        if selectedEnded || discarded { notice = .ended(draftDiscarded: discarded) }
        for ticket in latest { editors[ticket.id]?.update(ticket) }
        if let editor = selectedEditor, editor.ticket.phase == .pausedBody { Task { await editor.loadBodyIfNeeded() } }
        if let viewed = viewedFlowID, let next = ticket(forFlow: viewed), !previous.contains(next.id), selectedID != next.id {
            select(next.id)
            viewedFlowID = viewed
        }
        refreshObserver?()
    }
    public func select(_ id: UUID?) {
        guard let id, let ticket = tickets.first(where: { $0.id == id }) else {
            (selectedID, viewedFlowID) = (nil, nil)
            return
        }
        viewedFlowID = ticket.flowID
        let editor = editors[id] ?? BreakpointEditorModel(ticket: ticket, client: client, budget: budget, limits: limits)
        (editors[id], selectedID) = (editor, id)
        if ticket.phase == .pausedBody { Task { await editor.loadBodyIfNeeded() } }
    }
    private func performOnSelected(_ command: (BreakpointEditorModel) -> BreakpointClientCommand?, handle: (BreakpointEditorModel, BreakpointClientResult) -> Void) async {
        guard !isPerforming, let editor = selectedEditor, let cmd = command(editor) else { return }
        (isPerforming, performingID) = (true, editor.id)
        let result = await client.perform(cmd)
        (performingID, isPerforming) = (nil, false)
        handle(editor, result)
        await refresh()
    }
    public func continueSelected() async {
        await performOnSelected({ $0.isImportingFile ? nil : $0.continueCommand() }) { editor, result in
            switch result {
            case .accepted: finish(editor, notice: nil)
            case .expired: finish(editor, notice: .expired)
            case .invalid, .unsupported: editor.markRejected()
            }
        }
    }
    public func cancelSelected() async {
        await performOnSelected({ .cancel($0.ticket.token) }) { editor, result in
            switch result {
            case .accepted: finish(editor, notice: nil)
            case .expired: finish(editor, notice: .expired)
            case .invalid, .unsupported: notice = .actionRejected
            }
        }
    }
    public func collectBodySelected() async {
        await performOnSelected({ $0.canCollectBody ? .collectBody($0.ticket.token) : nil }) { editor, result in
            switch result {
            case .accepted: break
            case .expired: finish(editor, notice: .expired)
            case .unsupported: notice = .bodyUnavailable
            case .invalid: notice = .actionRejected
            }
        }
    }
    private func finish(_ editor: BreakpointEditorModel, notice: BreakpointNotice?) {
        if notice == .expired { recordEnded(editor.ticket, .timedOut) }
        editor.close()
        editors[editor.id] = nil
        if selectedID == editor.id { selectedID = nil }
        if let notice { self.notice = notice }
    }
    public func setAdmissionEnabled(_ enabled: Bool) async {
        if enabled {
            isConfirmingAdmissionOff = false
            await client.setAdmission(enabled: true, cancelExisting: false)
            admissionEnabled = true
            return
        }
        guard admissionEnabled else { return }
        if await client.tickets().isEmpty {
            await client.setAdmission(enabled: false, cancelExisting: false)
            admissionEnabled = false
        } else { isConfirmingAdmissionOff = true }
    }
    public func resolveAdmissionOff(cancelExisting: Bool) async {
        guard isConfirmingAdmissionOff else { return }
        isConfirmingAdmissionOff = false
        await client.setAdmission(enabled: false, cancelExisting: cancelExisting)
        admissionEnabled = false
        await refresh()
    }
}

@MainActor @Observable public final class FlowClearConfirmation {
    public private(set) var pausedTicketCount: Int?
    @ObservationIgnored private let client: (any BreakpointClient)?
    @ObservationIgnored private let clear: @MainActor () -> Void
    public init(client: (any BreakpointClient)?, clear: @escaping @MainActor () -> Void) { (self.client, self.clear) = (client, clear) }
    public func request() async {
        guard let client else {
            clear()
            return
        }
        let count = await client.tickets().filter { $0.flowID != nil }.count
        if count == 0 {
            pausedTicketCount = nil
            clear()
        } else { pausedTicketCount = count }
    }
    public func confirm() async {
        guard pausedTicketCount != nil else { return }
        pausedTicketCount = nil
        if let client {
            let flows = Set(await client.tickets().compactMap(\.flowID))
            if !flows.isEmpty { await client.cancelTickets(forFlows: flows) }
        }
        clear()
    }
    public func dismiss() { pausedTicketCount = nil }
}
