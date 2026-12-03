import Foundation
import os

public struct WebSocketLimits: Sendable, Equatable, Encodable {
    public var decodedPrefixBytes = 1_048_576, wirePrefixBytes = 65_536, messageWireBytes = 16_777_216, messageExpandedBytes = 4_194_304
    public var messageFrames = 4_096, fragmentDescriptors = 64, sessionEvents = 10_000, sessionPayloadBytes = 8_388_608, storeEvents = 100_000
    public var retainedBytes = 33_554_432, observingSessions = 128, sessionMailboxBytes = 262_144, mailboxBytes = 8_388_608
    public var workingBytes = 8_388_608, nativeBytes = 16_777_216, metadataBytes = 16_777_216
    public var quantumBytes = 32_768, quantumFrames = 64, quantumNativeOperations = 64, sessionFramesPerSecond = 4_096
    public var sessionExpandedPerSecond = 16_777_216, storeExpandedPerSecond = 67_108_864, sessionNativePerSecond = 4_096, storeNativePerSecond = 16_384
    public var pageRows = 200, readerPayloadBytes = 262_144
    public init() {}
}

public enum WebSocketMemoryCategory: String, Codable, Sendable, CaseIterable { case retained, working, mailbox, native, metadata }
public enum WebSocketDirection: String, Codable, Sendable, CaseIterable { case clientToServer, serverToClient }
public enum WebSocketPayloadKind: String, Codable, Sendable, CaseIterable {
    case application, wirePayload
    var revocationBit: UInt8 { self == .application ? 1 : 2 }
}
public enum WebSocketHandshakeStatus: String, Codable, Sendable { case verified, invalid, negotiationUnverified, opaqueExtension }
public enum WebSocketLifecycle: String, Codable, Sendable { case open, transportClosed, transportEndedWithoutClose }
public enum WebSocketEventKind: String, Codable, Sendable { case text, binary, ping, pong, close, opaqueFrame, diagnostic }
public enum WebSocketIntegrity: String, Codable, Sendable { case transportComplete, captureTruncated, incompleteTransport, invalid, opaque, partialPaused, observationStopped }
public enum WebSocketUTF8Status: String, Codable, Sendable { case unverified, valid, invalid }
public enum StoreAcceptance: String, Codable, Sendable { case accepted, revoked, recordingPausedOrEpochChanged, captureBudgetExhausted }
public enum WebSocketCaptureState: String, Codable, Sendable {
    case observing, metadataOnly, paused, resumePendingBoundary, contentStoppedUntilReconnect, opaquePausedUntilReconnect
    var admitsContent: Bool { self == .observing || self == .resumePendingBoundary }
}

public struct WebSocketReservation: ~Copyable, Sendable {
    let owner: WebSocketCharge
    public var category: WebSocketMemoryCategory { owner.category }
    public var bytes: Int { owner.bytes }
    init(_ owner: WebSocketCharge) { self.owner = owner }
    public consuming func release() {}
    consuming func consumeOwner() -> WebSocketCharge { owner }
}
final class WebSocketCharge: @unchecked Sendable {
    let budget: WebSocketMemoryBudget, category: WebSocketMemoryCategory
    var bytes: Int
    init(budget: WebSocketMemoryBudget, category: WebSocketMemoryCategory, bytes: Int) { (self.budget, self.category, self.bytes) = (budget, category, bytes) }
    func absorb(_ other: WebSocketCharge) {
        precondition(budget === other.budget && category == other.category)
        (bytes, other.bytes) = (bytes + other.bytes, 0)
    }
    deinit { if bytes > 0 { budget.release(category: category, bytes: bytes) } }
}

public final class WebSocketMemoryBudget: Sendable {
    private let caps: [WebSocketMemoryCategory: Int], used = OSAllocatedUnfairLock(initialState: [WebSocketMemoryCategory: Int]())
    public init(limits: WebSocketLimits = .init()) {
        caps = [.retained: max(0, limits.retainedBytes), .working: max(0, limits.workingBytes),
                .mailbox: max(0, limits.mailboxBytes), .native: max(0, limits.nativeBytes), .metadata: max(0, limits.metadataBytes)]
    }
    public func usedBytes(category: WebSocketMemoryCategory) -> Int { used.withLock { $0[category, default: 0] } }
    public func reserve(category: WebSocketMemoryCategory, bytes: Int) -> WebSocketReservation? {
        guard bytes >= 0, used.withLock({ u -> Bool in
            let cur = u[category, default: 0]
            guard bytes <= caps[category, default: 0] - cur else { return false }
            u[category] = cur + bytes
            return true
        }) else { return nil }
        return WebSocketReservation(WebSocketCharge(budget: self, category: category, bytes: bytes))
    }
    fileprivate func release(category: WebSocketMemoryCategory, bytes: Int) {
        used.withLock { u in
            precondition(bytes >= 0 && bytes <= u[category, default: 0])
            u[category, default: 0] -= bytes
        }
    }
    public func reserveHandshakeMetadata(headCount: Int, headerFieldCount: Int, scalarStringCount: Int, containerCount: Int, utf8Bytes: Int) -> WebSocketReservation? {
        Self.handshakeCost(headCount: headCount, headerFieldCount: headerFieldCount, scalarStringCount: scalarStringCount, containerCount: containerCount, utf8Bytes: utf8Bytes).flatMap { reserve(category: .metadata, bytes: $0) }
    }
    static func handshakeCost(headCount: Int, headerFieldCount: Int, scalarStringCount: Int, containerCount: Int, utf8Bytes: Int) -> Int? {
        var total = 0
        for (count, unit) in [(headCount, 512), (headerFieldCount, 128), (scalarStringCount, 64), (containerCount, 64), (utf8Bytes, 2)] {
            let (cost, ov1) = count.multipliedReportingOverflow(by: unit), (sum, ov2) = total.addingReportingOverflow(cost)
            guard count >= 0, !ov1, !ov2 else { return nil }
            total = sum
        }
        let (rounded, ov) = total.addingReportingOverflow(63)
        return ov ? nil : rounded / 64 * 64
    }
    public func transferToRetained(_ payload: consuming WebSocketOwnedPayload) -> WebSocketOwnedPayload? {
        if payload.cell.transferToRetained(using: self) { return payload }
        payload.cell.forceRevoke()
        return nil
    }
}

public struct WebSocketSessionToken: Sendable, Hashable, Codable {
    public let flowID: Int
    public let sessionID: UUID
    public let generation: UInt64
}
public struct WebSocketDiagnostic: Sendable, Equatable, Codable {
    public var code: String
    public var detail: String?
    public init(code: String, detail: String? = nil) { (self.code, self.detail) = (code, detail) }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(code, forKey: .code)
        try c.encode(detail, forKey: .detail)
    }
    var bounded: Bool { code.utf8.count <= 128 && (detail?.utf8.count ?? 0) <= 128 }
    var metadataCost: Int { 128 + 2 * (code.utf8.count + (detail?.utf8.count ?? 0)) }
}
public struct WebSocketHandshake: Sendable, Equatable, Codable {
    public var requestMethod, version: String
    public var requestURI, selectedProtocol: String?
    public var requestHeaders, responseHeaders: [HeaderField]
    public var responseStatus: Int
    public var offeredProtocols, offeredExtensions, selectedExtensions: [String]
    public var assessment: WebSocketHandshakeStatus
    public var diagnostics: [WebSocketDiagnostic]
    public init(
        requestMethod: String = "GET", version: String = "HTTP/1.1",
        requestHeaders: [HeaderField] = [], responseHeaders: [HeaderField] = [], responseStatus: Int = 101,
        offeredProtocols: [String] = [], selectedProtocol: String? = nil,
        offeredExtensions: [String] = [], selectedExtensions: [String] = [],
        assessment: WebSocketHandshakeStatus = .verified, diagnostics: [WebSocketDiagnostic] = [],
        requestURI: String? = nil
    ) {
        (self.requestURI, self.requestMethod, self.version, self.responseStatus, self.requestHeaders, self.responseHeaders) = (requestURI, requestMethod, version, responseStatus, requestHeaders, responseHeaders)
        (self.offeredProtocols, self.selectedProtocol, self.offeredExtensions, self.selectedExtensions, self.assessment, self.diagnostics) = (offeredProtocols, selectedProtocol, offeredExtensions, selectedExtensions, assessment, diagnostics)
    }
    func reservation(in budget: WebSocketMemoryBudget) -> WebSocketReservation? {
        guard diagnostics.count <= 8 && diagnostics.allSatisfy(\.bounded) else { return nil }
        let extra = [requestURI, selectedProtocol].compactMap { $0 } + offeredProtocols + offeredExtensions + selectedExtensions + diagnostics.flatMap { [$0.code] + ($0.detail.map { [$0] } ?? []) }
        var bytes = 0
        for s in [requestMethod, version, assessment.rawValue] + extra + (requestHeaders + responseHeaders).flatMap({ [$0.name, $0.value] }) {
            let (sum, ov) = bytes.addingReportingOverflow(s.utf8.count)
            guard !ov else { return nil }
            bytes = sum
        }
        let (fields, ov) = requestHeaders.count.addingReportingOverflow(responseHeaders.count)
        return ov ? nil : budget.reserveHandshakeMetadata(headCount: 2, headerFieldCount: fields, scalarStringCount: 3 + extra.count, containerCount: 6, utf8Bytes: bytes)
    }
}
public struct WebSocketDirectionSummary: Sendable, Equatable, Codable {
    public var capture: WebSocketCaptureState = .observing
    public var wireBytes: UInt64 = 0, applicationBytes: UInt64 = 0, droppedEvents: UInt64 = 0
    public var closeCode: UInt16? = nil
    public var completedClose = false
    public var diagnostic: WebSocketDiagnostic? = nil
}
public struct WebSocketPausedIntervals: Sendable, Equatable, Codable {
    public var firstStartedAt: Date? = nil, lastEndedAt: Date? = nil, currentStartedAt: Date? = nil
    public var totalCount: UInt64 = 0
}
public struct WebSocketSummary: Sendable, Equatable, Codable {
    public var handshake: WebSocketHandshake
    public var openedAt: Date? = Date(), closedAt: Date? = nil
    public var lifecycle: WebSocketLifecycle = .open
    public var clientToServer = WebSocketDirectionSummary(), serverToClient = WebSocketDirectionSummary()
    public var lowerBound = false
    public var firstAvailableEventID: UInt64? = nil
    public var pausedIntervals = WebSocketPausedIntervals()
    public var revision: UInt64 = 0
    subscript(_ d: WebSocketDirection) -> WebSocketDirectionSummary {
        get { d == .clientToServer ? clientToServer : serverToClient }
        set { if d == .clientToServer { clientToServer = newValue } else { serverToClient = newValue } }
    }
    mutating func addDroppedEvents(_ count: UInt64, direction: WebSocketDirection) {
        if direction == .clientToServer { wsSaturatingAdd(&clientToServer.droppedEvents, count, lowerBound: &lowerBound) }
        else { wsSaturatingAdd(&serverToClient.droppedEvents, count, lowerBound: &lowerBound) }
    }
    mutating func recordPausedInterval(start: Date?, end: Date?) {
        if let start {
            if pausedIntervals.currentStartedAt == nil && end == nil { wsSaturatingAdd(&pausedIntervals.totalCount, 1, lowerBound: &lowerBound) }
            (pausedIntervals.firstStartedAt, pausedIntervals.currentStartedAt) = (pausedIntervals.firstStartedAt ?? start, end == nil ? start : nil)
        } else { pausedIntervals.currentStartedAt = nil }
        if let end { pausedIntervals.lastEndedAt = end }
    }
}

public struct WebSocketOrder: Sendable, Equatable, Codable, Comparable {
    public var ingressSequence: UInt64
    public var offset: UInt32
    public init(ingressSequence: UInt64, offset: UInt32) { (self.ingressSequence, self.offset) = (ingressSequence, offset) }
    public static func < (lhs: Self, rhs: Self) -> Bool { (lhs.ingressSequence, lhs.offset) < (rhs.ingressSequence, rhs.offset) }
}
public struct WebSocketFragmentDescriptor: Sendable, Equatable, Codable {
    public var opcode, rsv: UInt8
    public var fin, masked: Bool
    public var length: UInt64
    public var observedAt: Date
    public init(opcode: UInt8, fin: Bool, rsv: UInt8, masked: Bool, length: UInt64, observedAt: Date) {
        (self.opcode, self.fin, self.rsv, self.masked, self.length, self.observedAt) = (opcode, fin, rsv, masked, length, observedAt)
    }
}
public struct WebSocketEventMetadata: Sendable, Equatable, Codable {
    public var id: UInt64
    public var order: WebSocketOrder
    public var direction: WebSocketDirection
    public var kind: WebSocketEventKind
    public var opcode: UInt8 = 1
    public var firstObservedAt = Date(), lastObservedAt = Date(), completedAt: Date? = nil
    public var monotonicStart: UInt64 = 0, monotonicEnd: UInt64 = 0, wirePayloadBytes: UInt64 = 0, decodedBytes: UInt64 = 0, retainedBytes: UInt64 = 0
    public var lowerBound = false, descriptorTruncated = false, compressed = false, captureAbandoned = false
    public var fragmentCount: UInt64 = 0, revision: UInt64 = 0
    public var fragments: [WebSocketFragmentDescriptor] = []
    public var integrity: WebSocketIntegrity = .transportComplete
    public var utf8: WebSocketUTF8Status = .unverified
    public var closeCode: UInt16? = nil
    public var diagnostics: [WebSocketDiagnostic] = []
    public var isCaptureTerminal: Bool { completedAt != nil || integrity == .partialPaused || captureAbandoned }
    var isExportComplete: Bool { completedAt != nil && !captureAbandoned && integrity == .transportComplete && !lowerBound }
    public init(id: UInt64, order: WebSocketOrder, direction: WebSocketDirection, kind: WebSocketEventKind) { (self.id, self.order, self.direction, self.kind) = (id, order, direction, kind) }
}
public struct WebSocketCaptureStamp: Sendable, Equatable, Codable {
    public let epoch, ingressSequence: UInt64
    public let enabled: Bool
    public init(epoch: UInt64, enabled: Bool, ingressSequence: UInt64) { (self.epoch, self.enabled, self.ingressSequence) = (epoch, enabled, ingressSequence) }
}
public struct WebSocketRecordingState: Sendable, Equatable, Codable {
    public let enabled: Bool
    public let epoch, revision: UInt64
}
public struct WebSocketTransportEnd: Sendable, Equatable, Codable {
    public let direction: WebSocketDirection
    public let at: Date
    public let monotonic: UInt64
    public init(direction: WebSocketDirection, at: Date, monotonic: UInt64) { (self.direction, self.at, self.monotonic) = (direction, at, monotonic) }
}
public enum WebSocketMetadataOnlyUpdate: Sendable {
    case capture(direction: WebSocketDirection, state: WebSocketCaptureState, diagnostic: WebSocketDiagnostic?)
    case observedBytes(direction: WebSocketDirection, wire: UInt64, application: UInt64, lowerBound: Bool)
    case pausedInterval(start: Date, end: Date?), droppedEvents(direction: WebSocketDirection, count: UInt64)
    case closeCode(direction: WebSocketDirection, code: UInt16), closeFrame(direction: WebSocketDirection, code: UInt16?)
}
func wsSaturatingAdd(_ value: inout UInt64, _ addition: UInt64, lowerBound: inout Bool) {
    let (sum, ov) = value.addingReportingOverflow(addition)
    (value, lowerBound) = (ov ? .max : sum, lowerBound || ov)
}

struct WebSocketEventLog: Sendable {
    private typealias Entry = (order: WebSocketOrder, id: UInt64)
    private var rows: [UInt64: WebSocketStoredEvent] = [:], ids: [UInt64] = [], head = 0, terminal: [Entry] = []
    var count: Int { rows.count }
    var firstID: UInt64? { head < ids.count ? ids[head] : nil }
    var keys: [UInt64] { ids[head...].filter { rows[$0] != nil } }
    var values: [WebSocketStoredEvent] { ids[head...].compactMap { rows[$0] } }

    subscript(id: UInt64) -> WebSocketStoredEvent? {
        get { rows[id] }
        set {
            guard let newValue else { return remove(id) }
            let old = rows.updateValue(newValue, forKey: id)
            if old == nil {
                precondition(ids.last.map { id > $0 } ?? true, "WebSocket event IDs must ascend")
                ids.append(id)
            }
            if newValue.metadata.isCaptureTerminal && old?.metadata.isCaptureTerminal != true { push((newValue.metadata.order, id)) }
        }
    }
    func forEach(cursor: UInt64?, descending: Bool, _ body: (WebSocketStoredEvent) -> Bool) {
        var i = descending ? (cursor.map { lowerBound(greaterThan: $0 == 0 ? 0 : $0 - 1) } ?? ids.count) - 1 : (cursor.map { lowerBound(greaterThan: $0) } ?? head)
        while descending ? i >= head : i < ids.count {
            if let row = rows[ids[i]], !body(row) { return }
            i += descending ? -1 : 1
        }
    }
    mutating func oldestTerminal(excluding: UInt64?, examined: inout UInt64) -> WebSocketStoredEvent? {
        var aside: [Entry] = []
        defer { aside.forEach { push($0) } }
        while let top = terminal.first {
            examined &+= 1
            if let row = rows[top.id], row.metadata.isCaptureTerminal, row.metadata.order == top.order {
                if top.id != excluding { return row }
                aside.append(top)
            }
            popTop()
        }
        return nil
    }
    private mutating func remove(_ id: UInt64) {
        guard rows.removeValue(forKey: id) != nil else { return }
        while head < ids.count, rows[ids[head]] == nil { head += 1 }
        while let last = ids.last, ids.count > head, rows[last] == nil { ids.removeLast() }
        if head == ids.count { (ids, head) = ([], 0) }
        let holes = ids.count - head - rows.count
        if (head > 64 && head > ids.count / 2) || (holes > 64 && holes > rows.count) { (ids, head) = (ids[head...].filter { rows[$0] != nil }, 0) }
        if terminal.count > 2 * rows.count + 64 {
            terminal.removeAll()
            for id in ids[head...] where rows[id]?.metadata.isCaptureTerminal == true { push((rows[id]!.metadata.order, id)) }
        }
    }
    private func lowerBound(greaterThan value: UInt64) -> Int {
        var low = head, high = ids.count
        while low < high {
            let mid = (low + high) / 2
            if ids[mid] <= value { low = mid + 1 } else { high = mid }
        }
        return low
    }
    private static func lt(_ a: Entry, _ b: Entry) -> Bool { (a.order, a.id) < (b.order, b.id) }
    private mutating func push(_ entry: Entry) {
        terminal.append(entry)
        var c = terminal.count - 1
        while c > 0 && Self.lt(terminal[c], terminal[(c - 1) / 2]) {
            terminal.swapAt(c, (c - 1) / 2)
            c = (c - 1) / 2
        }
    }
    private mutating func popTop() {
        let last = terminal.removeLast()
        guard !terminal.isEmpty else { return }
        terminal[0] = last
        var p = 0
        while 2 * p + 1 < terminal.count {
            let l = 2 * p + 1, best = l + 1 < terminal.count && Self.lt(terminal[l + 1], terminal[l]) ? l + 1 : l
            guard Self.lt(terminal[best], terminal[p]) else { return }
            terminal.swapAt(p, best)
            p = best
        }
    }
}

public struct WebSocketOwnedPayload: ~Copyable, Sendable {
    let cell: WebSocketPayloadAccumulator
    public let kind: WebSocketPayloadKind
    public let complete, truncated: Bool
    private var revokesOnDeinit = true
    init(cell: WebSocketPayloadAccumulator, kind: WebSocketPayloadKind, complete: Bool, truncated: Bool) { (self.cell, self.kind, self.complete, self.truncated) = (cell, kind, complete, truncated) }
    deinit { if revokesOnDeinit { cell.forceRevoke() } }
    consuming func prepared() -> WebSocketStoredPayload? {
        guard let count = cell.handoffToStore() else { return nil }
        revokesOnDeinit = false
        return WebSocketStoredPayload(cell: cell, count: count, complete: complete, truncated: truncated)
    }
}

public final class WebSocketPayloadAccumulator: Sendable {
    private struct State { var bytes = Data(), charge: WebSocketCharge?, revoked = false, sealed = false, storeOwned = false, truncated = false }
    private let state = OSAllocatedUnfairLock(initialState: State())
    let token: WebSocketSessionToken, eventID, epoch: UInt64, kind: WebSocketPayloadKind
    private let limit: Int, budget: WebSocketMemoryBudget, metadata: WebSocketCharge
    init(token: WebSocketSessionToken, eventID: UInt64, epoch: UInt64, kind: WebSocketPayloadKind, limit: Int, budget: WebSocketMemoryBudget, metadata: WebSocketCharge) {
        (self.token, self.eventID, self.epoch, self.kind, self.limit, self.budget, self.metadata) = (token, eventID, epoch, kind, max(0, limit), budget, metadata)
    }
    public func append(_ bytes: Data, expectedEpoch: UInt64) -> Bool {
        guard expectedEpoch == epoch,
              let count = state.withLock({ !$0.revoked && !$0.sealed ? min(bytes.count, limit - $0.bytes.count) : nil }),
              let charge = budget.reserve(category: .working, bytes: count)?.consumeOwner() else { return false }
        return state.withLockUnchecked { s in
            guard !s.revoked && !s.sealed, min(count, limit - s.bytes.count) == count else { return false }
            s.bytes.append(contentsOf: bytes.prefix(count))
            if let prev = s.charge { prev.absorb(charge) } else { s.charge = charge }
            s.truncated = s.truncated || count < bytes.count
            return true
        }
    }
    public func take(kind: WebSocketPayloadKind, complete: Bool, truncated: Bool) -> WebSocketOwnedPayload? {
        state.withLock { s -> Bool? in
            guard !s.revoked && !s.sealed && kind == self.kind else { return nil }
            s.sealed = true
            return s.truncated || truncated
        }.map { WebSocketOwnedPayload(cell: self, kind: kind, complete: complete, truncated: $0) }
    }
    public func revoke() { revoke(producerOnly: true) }
    func forceRevoke() { revoke(producerOnly: false) }
    private func revoke(producerOnly: Bool) {
        state.withLock { s in if !producerOnly || !s.storeOwned { (s.revoked, s.bytes, s.charge) = (true, Data(), nil) } }
    }
    func transferToRetained(using budget: WebSocketMemoryBudget) -> Bool {
        guard budget === self.budget,
              let (count, already) = state.withLock({ $0.sealed && !$0.revoked ? ($0.bytes.count, $0.charge?.category == .retained) : nil }) else { return false }
        if already { return true }
        guard let dest = budget.reserve(category: .retained, bytes: count)?.consumeOwner() else { return false }
        return state.withLockUnchecked { s in
            guard !s.revoked else { return false }
            s.charge = dest
            return true
        }
    }
    var isLive: Bool { state.withLock { !$0.revoked } }
    var retainedRequirement: Int { state.withLock { $0.revoked || $0.charge?.category == .retained ? 0 : $0.bytes.count } }
    var retainedCount: Int { state.withLock { $0.revoked ? 0 : $0.bytes.count } }
    func handoffToStore() -> Int? {
        state.withLock { s in
            guard s.sealed && !s.revoked && !s.storeOwned && s.charge?.category == .retained else { return nil }
            s.storeOwned = true
            return s.bytes.count
        }
    }
    func copyBytes(offset: Int, maxBytes: Int) -> (bytes: Data, total: Int)? {
        state.withLock { s in
            guard !s.revoked && offset >= 0 && offset <= s.bytes.count else { return nil }
            let count = min(maxBytes, s.bytes.count - offset)
            return (s.bytes.withUnsafeBytes { count == 0 ? Data() : Data(bytes: $0.baseAddress!.advanced(by: offset), count: count) }, s.bytes.count)
        }
    }
}

struct WebSocketStoredPayload: Sendable { let cell: WebSocketPayloadAccumulator, count: Int, complete, truncated: Bool }
public struct WebSocketEventBatch: ~Copyable, Sendable {
    public var metadata: WebSocketEventMetadata
    public let stamp: WebSocketCaptureStamp
    var application, wirePayload: WebSocketOwnedPayload?
    public init(metadata: WebSocketEventMetadata, stamp: WebSocketCaptureStamp, application: consuming WebSocketOwnedPayload? = nil, wirePayload: consuming WebSocketOwnedPayload? = nil) {
        self.metadata = metadata
        self.stamp = stamp
        self.application = application
        self.wirePayload = wirePayload
    }
}
