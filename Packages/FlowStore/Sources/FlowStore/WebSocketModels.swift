import Foundation
import os

public struct WebSocketLimits: Sendable, Equatable, Encodable {
    public var decodedPrefixBytes = 1_048_576, wirePrefixBytes = 65_536
    public var messageWireBytes = 16_777_216, messageExpandedBytes = 4_194_304
    public var messageFrames = 4_096, fragmentDescriptors = 64
    public var sessionEvents = 10_000, sessionPayloadBytes = 8_388_608, storeEvents = 100_000
    public var retainedBytes = 33_554_432, observingSessions = 128
    public var sessionMailboxBytes = 262_144, mailboxBytes = 8_388_608
    public var workingBytes = 8_388_608, nativeBytes = 16_777_216, metadataBytes = 16_777_216
    public var quantumBytes = 32_768, quantumFrames = 64, quantumNativeOperations = 64
    public var sessionFramesPerSecond = 4_096, sessionExpandedPerSecond = 16_777_216
    public var storeExpandedPerSecond = 67_108_864, sessionNativePerSecond = 4_096, storeNativePerSecond = 16_384
    public var pageRows = 200, readerPayloadBytes = 262_144
    public init() {}
}

public enum WebSocketMemoryCategory: String, Codable, Sendable, CaseIterable { case retained, working, mailbox, native, metadata }

public struct WebSocketReservation: ~Copyable, Sendable {
    let owner: WebSocketCharge
    public var category: WebSocketMemoryCategory { owner.category }
    public var bytes: Int { owner.bytes }
    init(_ owner: WebSocketCharge) { self.owner = owner }
    public consuming func release() {}
    consuming func consumeOwner() -> WebSocketCharge { owner }
}

final class WebSocketCharge: @unchecked Sendable {
    let budget: WebSocketMemoryBudget
    let category: WebSocketMemoryCategory
    var bytes: Int
    init(budget: WebSocketMemoryBudget, category: WebSocketMemoryCategory, bytes: Int) {
        self.budget = budget
        self.category = category
        self.bytes = bytes
    }
    func absorb(_ other: WebSocketCharge) {
        precondition(budget === other.budget && category == other.category)
        bytes += other.bytes
        other.bytes = 0
    }
    deinit { if bytes > 0 { budget.release(category: category, bytes: bytes) } }
}

public final class WebSocketMemoryBudget: Sendable {
    private let caps: [WebSocketMemoryCategory: Int]
    private let used = OSAllocatedUnfairLock(initialState: [WebSocketMemoryCategory: Int]())

    public init(limits: WebSocketLimits = .init()) {
        caps = [
            .retained: max(0, limits.retainedBytes), .working: max(0, limits.workingBytes),
            .mailbox: max(0, limits.mailboxBytes), .native: max(0, limits.nativeBytes), .metadata: max(0, limits.metadataBytes)
        ]
    }
    public func usedBytes(category: WebSocketMemoryCategory) -> Int { used.withLock { $0[category, default: 0] } }
    public func reserve(category: WebSocketMemoryCategory, bytes: Int) -> WebSocketReservation? {
        guard bytes >= 0 else { return nil }
        let ok = used.withLock { used -> Bool in
            let count = used[category, default: 0]
            guard bytes <= caps[category, default: 0] - count else { return false }
            used[category] = count + bytes
            return true
        }
        return ok ? WebSocketReservation(WebSocketCharge(budget: self, category: category, bytes: bytes)) : nil
    }
    fileprivate func release(category: WebSocketMemoryCategory, bytes: Int) {
        used.withLock { used in
            precondition(bytes >= 0 && bytes <= used[category, default: 0])
            used[category, default: 0] -= bytes
        }
    }
    public func reserveHandshakeMetadata(
        headCount: Int, headerFieldCount: Int, scalarStringCount: Int, containerCount: Int, utf8Bytes: Int
    ) -> WebSocketReservation? {
        Self.handshakeCost(
            headCount: headCount, headerFieldCount: headerFieldCount,
            scalarStringCount: scalarStringCount, containerCount: containerCount, utf8Bytes: utf8Bytes
        ).flatMap { reserve(category: .metadata, bytes: $0) }
    }
    static func handshakeCost(
        headCount: Int, headerFieldCount: Int, scalarStringCount: Int, containerCount: Int, utf8Bytes: Int
    ) -> Int? {
        var total = 0
        for (count, unit) in [(headCount, 512), (headerFieldCount, 128), (scalarStringCount, 64), (containerCount, 64), (utf8Bytes, 2)] {
            guard count >= 0 else { return nil }
            let (cost, overflow) = count.multipliedReportingOverflow(by: unit)
            let (sum, overflow2) = total.addingReportingOverflow(cost)
            guard !overflow && !overflow2 else { return nil }
            total = sum
        }
        let (rounded, overflow) = total.addingReportingOverflow(63)
        return overflow ? nil : rounded / 64 * 64
    }
    public func transferToRetained(_ payload: consuming WebSocketOwnedPayload) -> WebSocketOwnedPayload? {
        guard payload.cell.transferToRetained(using: self) else {
            payload.cell.forceRevoke()
            return nil
        }
        return payload
    }
}

public enum WebSocketDirection: String, Codable, Sendable, CaseIterable { case clientToServer, serverToClient }
public enum WebSocketPayloadKind: String, Codable, Sendable, CaseIterable { case application, wirePayload }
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

public struct WebSocketSessionToken: Sendable, Hashable, Codable {
    public let flowID: Int
    public let sessionID: UUID
    public let generation: UInt64
}

public struct WebSocketDiagnostic: Sendable, Equatable, Codable {
    public var code: String
    public var detail: String?
    public init(code: String, detail: String? = nil) {
        self.code = code
        self.detail = detail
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
        requestMethod: String = "GET", version: String = "HTTP/1.1", requestHeaders: [HeaderField] = [],
        responseHeaders: [HeaderField] = [], responseStatus: Int = 101, offeredProtocols: [String] = [],
        selectedProtocol: String? = nil, offeredExtensions: [String] = [], selectedExtensions: [String] = [],
        assessment: WebSocketHandshakeStatus = .verified, diagnostics: [WebSocketDiagnostic] = [], requestURI: String? = nil
    ) {
        self.requestURI = requestURI
        self.requestMethod = requestMethod
        self.version = version
        self.requestHeaders = requestHeaders
        self.responseHeaders = responseHeaders
        self.responseStatus = responseStatus
        self.offeredProtocols = offeredProtocols
        self.selectedProtocol = selectedProtocol
        self.offeredExtensions = offeredExtensions
        self.selectedExtensions = selectedExtensions
        self.assessment = assessment
        self.diagnostics = diagnostics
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

    subscript(_ direction: WebSocketDirection) -> WebSocketDirectionSummary {
        get { direction == .clientToServer ? clientToServer : serverToClient }
        set { if direction == .clientToServer { clientToServer = newValue } else { serverToClient = newValue } }
    }
    mutating func addPausedIntervalCount() { wsSaturatingAdd(&pausedIntervals.totalCount, 1, lowerBound: &lowerBound) }
    mutating func addDroppedEvents(_ count: UInt64, direction: WebSocketDirection) {
        if direction == .clientToServer { wsSaturatingAdd(&clientToServer.droppedEvents, count, lowerBound: &lowerBound) }
        else { wsSaturatingAdd(&serverToClient.droppedEvents, count, lowerBound: &lowerBound) }
    }
}

public struct WebSocketOrder: Sendable, Equatable, Codable, Comparable {
    public var ingressSequence: UInt64
    public var offset: UInt32
    public init(ingressSequence: UInt64, offset: UInt32) {
        self.ingressSequence = ingressSequence
        self.offset = offset
    }
    public static func < (lhs: Self, rhs: Self) -> Bool { (lhs.ingressSequence, lhs.offset) < (rhs.ingressSequence, rhs.offset) }
}

public struct WebSocketFragmentDescriptor: Sendable, Equatable, Codable {
    public var opcode, rsv: UInt8
    public var fin, masked: Bool
    public var length: UInt64
    public var observedAt: Date
    public init(opcode: UInt8, fin: Bool, rsv: UInt8, masked: Bool, length: UInt64, observedAt: Date) {
        self.opcode = opcode
        self.fin = fin
        self.rsv = rsv
        self.masked = masked
        self.length = length
        self.observedAt = observedAt
    }
}

public struct WebSocketEventMetadata: Sendable, Equatable, Codable {
    public var id: UInt64
    public var order: WebSocketOrder
    public var direction: WebSocketDirection
    public var kind: WebSocketEventKind
    public var opcode: UInt8 = 1
    public var firstObservedAt = Date(), lastObservedAt = Date()
    public var completedAt: Date? = nil
    public var monotonicStart: UInt64 = 0, monotonicEnd: UInt64 = 0
    public var wirePayloadBytes: UInt64 = 0, decodedBytes: UInt64 = 0, retainedBytes: UInt64 = 0
    public var lowerBound = false, descriptorTruncated = false, compressed = false, captureAbandoned = false
    public var fragmentCount: UInt64 = 0, revision: UInt64 = 0
    public var fragments: [WebSocketFragmentDescriptor] = []
    public var integrity: WebSocketIntegrity = .transportComplete
    public var utf8: WebSocketUTF8Status = .unverified
    public var closeCode: UInt16? = nil
    public var diagnostics: [WebSocketDiagnostic] = []
    public var isCaptureTerminal: Bool { completedAt != nil || integrity == .partialPaused || captureAbandoned }
    public init(id: UInt64, order: WebSocketOrder, direction: WebSocketDirection, kind: WebSocketEventKind) {
        self.id = id
        self.order = order
        self.direction = direction
        self.kind = kind
    }
}

public struct WebSocketCaptureStamp: Sendable, Equatable, Codable {
    public let epoch, ingressSequence: UInt64
    public let enabled: Bool
    public init(epoch: UInt64, enabled: Bool, ingressSequence: UInt64) {
        self.epoch = epoch
        self.enabled = enabled
        self.ingressSequence = ingressSequence
    }
}

public struct WebSocketRecordingState: Sendable, Equatable, Codable {
    public let enabled: Bool
    public let epoch, revision: UInt64
}

public struct WebSocketTransportEnd: Sendable, Equatable, Codable {
    public let direction: WebSocketDirection
    public let at: Date
    public let monotonic: UInt64
    public init(direction: WebSocketDirection, at: Date, monotonic: UInt64) {
        self.direction = direction
        self.at = at
        self.monotonic = monotonic
    }
}

public enum WebSocketMetadataOnlyUpdate: Sendable {
    case capture(direction: WebSocketDirection, state: WebSocketCaptureState, diagnostic: WebSocketDiagnostic?)
    case observedBytes(direction: WebSocketDirection, wire: UInt64, application: UInt64, lowerBound: Bool)
    case pausedInterval(start: Date, end: Date?)
    case droppedEvents(direction: WebSocketDirection, count: UInt64)
    case closeCode(direction: WebSocketDirection, code: UInt16)
    case closeFrame(direction: WebSocketDirection, code: UInt16?)
}

func wsSaturatingAdd(_ value: inout UInt64, _ addition: UInt64, lowerBound: inout Bool) {
    let (sum, overflow) = value.addingReportingOverflow(addition)
    value = overflow ? .max : sum
    lowerBound = lowerBound || overflow
}
