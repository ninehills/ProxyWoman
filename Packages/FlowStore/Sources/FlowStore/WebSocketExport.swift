import Foundation
import os

public enum WebSocketExportStatus: String, Sendable { case complete, partial, cancelled }

public enum WebSocketExportReason: String, Sendable, Encodable {
    case activeAtCutoff, changedAfterCutoff, evicted, payloadUnavailable, unprocessed
    case cancelled, tokenInvalidated, ordinalExhausted, invalidPolicy, consumerLimit, metadataBudget, io
    var cancels: Bool { self == .cancelled || self == .tokenInvalidated || self == .ordinalExhausted }
}

public struct WebSocketExportEvidence: Sendable, Equatable, Encodable {
    public let cause: WebSocketExportReason
    public let firstID: UInt64
    public var lastID, count: UInt64
}

public struct WebSocketExportUnknown: Sendable, Equatable, Encodable {
    public let cause: WebSocketExportReason
    public let unknownIDCount: UInt64
}

public struct WebSocketExportResult: Sendable {
    public let status: WebSocketExportStatus
    let cutoff: WebSocketExportCutoff
    public let exported, omittedAtCutoff, missing: UInt64
    public let trailerWritten, lowerBound, rangesComplete: Bool
    public let evidence: [WebSocketExportEvidence]
    public let unknown: [WebSocketExportUnknown]
}

public struct WebSocketExportFailure: Error, Sendable {
    public let reason: WebSocketExportReason
    public let progress: WebSocketExportResult?
    public let underlying: (any Error)?
    init(_ reason: WebSocketExportReason, progress: WebSocketExportResult? = nil, underlying: (any Error)? = nil) {
        self.reason = reason
        self.progress = progress
        self.underlying = underlying
    }
}

public struct WebSocketPayloadSaveResult: Sendable {
    public let retainedBytes: Int
    public let complete, truncated: Bool
}

struct WebSocketExportSelection: Sendable {
    let eventID, expectedRevision: UInt64
    let kind: WebSocketPayloadKind
}

final class WebSocketExportCore: @unchecked Sendable {
    let selected: WebSocketExportSelection?
    let id = UUID()
    let gate = NSLock()
    let cutoff: WebSocketExportCutoff
    let summary: WebSocketSummary
    private let charges: [WebSocketCharge]
    var reason: WebSocketExportReason?
    var committedThrough: UInt64 = 0, exported: UInt64 = 0, initialUnknown: UInt64 = 0
    var initial: [WebSocketExportEvidence] = [], final: [WebSocketExportEvidence] = []
    var finalUnknown: [WebSocketExportReason: UInt64] = [:]

    var pendingMask: UInt8 { selected.map { $0.kind == .application ? 1 : 2 } ?? 3 }

    init(cutoff: WebSocketExportCutoff, session: WebSocketStoredSession, charge: WebSocketCharge, selected: WebSocketExportSelection?) {
        self.selected = selected
        self.cutoff = cutoff
        self.summary = session.summary
        self.charges = [charge, session.handshakeCharge, session.terminalCharge] + Array(session.diagnosticCharges.values)
    }

    func includes(_ event: WebSocketStoredEvent) -> Bool {
        selected.map { event.metadata.id == $0.eventID } ?? (event.metadata.id > committedThrough && event.exportEligible(cutoff))
    }

    func invalidate(_ next: WebSocketExportReason, id: UInt64? = nil) {
        if reason == nil || (next.cancels && reason?.cancels != true) { reason = next }
        guard let id, !final.contains(where: { $0.firstID <= id && id <= $0.lastID }) else { return }
        if !Self.insertRange(id: id, cause: next, into: &final) { finalUnknown[next, default: 0] += 1 }
    }

    static func insertRange(id: UInt64, cause: WebSocketExportReason, into ranges: inout [WebSocketExportEvidence]) -> Bool {
        let i = ranges.firstIndex { $0.firstID > id } ?? ranges.count
        let left = i > 0 && ranges[i - 1].cause == cause && ranges[i - 1].lastID < .max && ranges[i - 1].lastID + 1 == id
        let right = i < ranges.count && ranges[i].cause == cause && id < .max && id + 1 == ranges[i].firstID
        if left {
            ranges[i - 1].lastID = right ? ranges[i].lastID : id
            ranges[i - 1].count += 1 + (right ? ranges[i].count : 0)
            if right { ranges.remove(at: i) }
        } else if right {
            ranges[i] = WebSocketExportEvidence(cause: cause, firstID: id, lastID: ranges[i].lastID, count: ranges[i].count + 1)
        } else {
            guard ranges.count < 32 else { return false }
            ranges.insert(WebSocketExportEvidence(cause: cause, firstID: id, lastID: id, count: 1), at: i)
        }
        return true
    }
}

extension WebSocketStore {
    mutating func invalidateExport(_ core: WebSocketExportCore, _ reason: WebSocketExportReason, id: UInt64? = nil) {
        let fresh = core.reason == nil
        core.invalidate(reason, id: id)
        if fresh { newlyInvalidatedExports.append(core) }
    }
    mutating func invalidateExportRow(_ event: WebSocketStoredEvent, token: WebSocketSessionToken, reason: WebSocketExportReason) {
        for core in exportConsumers.values where core.cutoff.token == token && core.includes(event) {
            invalidateExport(core, reason, id: event.metadata.id)
        }
    }
    mutating func invalidateExportToken(_ token: WebSocketSessionToken) {
        for core in exportConsumers.values where core.cutoff.token == token { invalidateExport(core, .tokenInvalidated) }
    }
    mutating func takeNewlyInvalidatedExports() -> [WebSocketExportCore] {
        defer { newlyInvalidatedExports.removeAll() }
        return newlyInvalidatedExports
    }
}

extension FlowStore {
    func mutateWebSocketState<T>(_ body: (inout State) throws -> T) rethrows -> (T, [WebSocketExportCore]) {
        try state.withLockUnchecked { state in
            assert(state.webSockets.newlyInvalidatedExports.isEmpty, "leaked export drain set")
            return (try body(&state), state.webSockets.takeNewlyInvalidatedExports())
        }
    }

    func drainWebSocketExports(_ cores: [WebSocketExportCore], includeInvalid: Bool = false) {
        var targets = cores
        if includeInvalid {
            let invalid = state.withLock { $0.webSockets.exportConsumers.values.filter { $0.reason != nil } }
            var seen = Set<ObjectIdentifier>()
            targets = (cores + invalid).filter { seen.insert(ObjectIdentifier($0)).inserted }
        }
        guard !targets.isEmpty else { return }
        for core in targets {
            core.gate.lock()
            core.gate.unlock()
        }
    }

    func beginWebSocketExport(
        token: WebSocketSessionToken, selected: WebSocketExportSelection? = nil
    ) throws -> (core: WebSocketExportCore, selectedRow: WebSocketExportRow?) {
        guard webSocketLimits.pageRows > 0 && webSocketLimits.readerPayloadBytes > 0 else { throw WebSocketExportFailure(.invalidPolicy) }
        guard let charge = webSocketBudget.reserve(category: .metadata, bytes: 8192)?.consumeOwner() else { throw WebSocketExportFailure(.metadataBudget) }
        let rowCharge: WebSocketCharge?
        if selected != nil {
            guard let c = webSocketBudget.reserve(category: .metadata, bytes: 128)?.consumeOwner() else { throw WebSocketExportFailure(.metadataBudget) }
            rowCharge = c
        } else {
            rowCharge = nil
        }
        return try state.withLock { state in
            guard state.webSockets.exportConsumers.count < 8 else { throw WebSocketExportFailure(.consumerLimit) }
            guard !state.webSockets.exportOrdinalsExhausted, let session = state.webSockets.session(token) else {
                throw WebSocketExportFailure(state.webSockets.exportOrdinalsExhausted ? .ordinalExhausted : .tokenInvalidated)
            }
            let cutoff: WebSocketExportCutoff
            var selectedRow: WebSocketExportRow?
            if let sel = selected {
                guard let row = session.events[sel.eventID] else { throw WebSocketExportFailure(.evicted) }
                guard row.metadata.isCaptureTerminal else { throw WebSocketExportFailure(.activeAtCutoff) }
                guard row.metadata.revision == sel.expectedRevision else { throw WebSocketExportFailure(.changedAfterCutoff) }
                let mask: UInt8 = sel.kind == .application ? 1 : 2
                guard row.pendingExportRevocations & mask == 0,
                      row.payloads[sel.kind]?.cell.copyBytes(offset: 0, maxBytes: 0) != nil else { throw WebSocketExportFailure(.payloadUnavailable) }
                cutoff = WebSocketExportCutoff(
                    token: token, revision: state.webSockets.revision, eventID: sel.eventID, retainedAtCutoff: 1,
                    eligibleAtCutoff: 1, omittedAtCutoff: 0, firstAvailableEventID: sel.eventID, priorEvictionObserved: false)
                guard row.exportEligible(cutoff) else { throw WebSocketExportFailure(.changedAfterCutoff) }
                selectedRow = WebSocketExportRow(row, cutoff: cutoff, pageCharge: rowCharge!)
            } else {
                cutoff = state.webSockets.exportCutoff(token)!
                guard !session.events.values.contains(where: { $0.exportEligible(cutoff) && $0.pendingExportRevocations != 0 }) else {
                    throw WebSocketExportFailure(.payloadUnavailable)
                }
            }
            let core = WebSocketExportCore(cutoff: cutoff, session: session, charge: charge, selected: selected)
            if selected == nil {
                session.events.forEachAscending(after: nil) { row in
                    guard !row.metadata.isCaptureTerminal else { return true }
                    if !WebSocketExportCore.insertRange(id: row.metadata.id, cause: .activeAtCutoff, into: &core.initial) {
                        core.initialUnknown = cutoff.omittedAtCutoff - core.initial.reduce(0) { $0 + $1.count }
                        return false
                    }
                    return true
                }
            }
            state.webSockets.exportConsumers[core.id] = core
            return (core, selectedRow)
        }
    }

    func finishWebSocketExport(_ core: WebSocketExportCore) {
        core.gate.lock()
        let removed = state.withLock { state -> WebSocketExportCore? in
            core.invalidate(.cancelled)
            return state.webSockets.exportConsumers.removeValue(forKey: core.id)
        }
        core.gate.unlock()
        withExtendedLifetime(removed) {}
    }

    func revokeWebSocketExport(_ core: WebSocketExportCore, reason: WebSocketExportReason) {
        state.withLock { _ in core.invalidate(reason) }
        core.gate.lock()
        core.gate.unlock()
    }

    func validateWebSocketExport(_ core: WebSocketExportCore, row: WebSocketExportRow? = nil, commit: Bool = false) throws {
        try state.withLock { state in
            guard state.webSockets.exportConsumers[core.id] === core,
                  let session = state.webSockets.session(core.cutoff.token) else { throw WebSocketExportFailure(.tokenInvalidated) }
            if let reason = core.reason { throw WebSocketExportFailure(reason) }
            guard let row else { return }
            guard let event = session.events[row.id], event.exportEligible(core.cutoff),
                  event.metadata.revision == row.metadata.revision, event.lastChangeOrdinal == row.changeOrdinal,
                  event.pendingExportRevocations & core.pendingMask == 0 else {
                core.invalidate(.changedAfterCutoff, id: row.id)
                throw WebSocketExportFailure(.changedAfterCutoff)
            }
            for kind in WebSocketPayloadKind.allCases where core.selected == nil || core.selected?.kind == kind {
                let expected = row.payloads[kind], payload = event.payloads[kind]
                guard payload.map({ ObjectIdentifier($0.cell) }) == expected?.id,
                      (payload?.cell.copyBytes(offset: 0, maxBytes: 0) != nil) == (expected?.available ?? false) else {
                    core.invalidate(.payloadUnavailable, id: row.id)
                    throw WebSocketExportFailure(.payloadUnavailable)
                }
            }
            if commit {
                core.exported += 1
                core.committedThrough = row.id
            }
        }
    }

    func webSocketExportProgress(_ core: WebSocketExportCore, trailer: Bool, io: Bool = false) -> WebSocketExportResult {
        state.withLock { _ in
            let missing = core.cutoff.eligibleAtCutoff - core.exported
            var evidence: [WebSocketExportEvidence] = [], unknownCounts = core.finalUnknown
            if core.initialUnknown > 0 { unknownCounts[.activeAtCutoff] = core.initialUnknown }
            let knownMissing = core.final.reduce(UInt64(0)) { $0 + $1.count } + core.finalUnknown.values.reduce(0, +)
            if missing > knownMissing { unknownCounts[.unprocessed] = missing - knownMissing }
            for r in core.initial + core.final {
                if evidence.count < 32 { evidence.append(r) } else { unknownCounts[r.cause, default: 0] += r.count }
            }
            while evidence.count + unknownCounts.count > 32, let removed = evidence.popLast() {
                unknownCounts[removed.cause, default: 0] += removed.count
            }
            let unknown = unknownCounts.keys.sorted { $0.rawValue < $1.rawValue }.map { WebSocketExportUnknown(cause: $0, unknownIDCount: unknownCounts[$0]!) }
            let status: WebSocketExportStatus = core.reason?.cancels == true ? .cancelled
                : (io || missing > 0 || core.cutoff.omittedAtCutoff > 0 || core.cutoff.priorEvictionObserved || core.reason != nil ? .partial : .complete)
            return WebSocketExportResult(
                status: status, cutoff: core.cutoff, exported: core.exported, omittedAtCutoff: core.cutoff.omittedAtCutoff,
                missing: missing, trailerWritten: trailer, lowerBound: false, rangesComplete: unknown.isEmpty,
                evidence: evidence, unknown: unknown)
        }
    }
}

protocol WebSocketExportSink: Sendable {
    func write(_ bytes: Data) throws
    func truncate(at offset: UInt64) throws
    func seek(to offset: UInt64) throws
    func close() throws
}

struct WebSocketFileSink: WebSocketExportSink {
    let handle: FileHandle
    init(url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        handle = try FileHandle(forWritingTo: url)
    }
    func write(_ bytes: Data) throws { try handle.write(contentsOf: bytes) }
    func truncate(at offset: UInt64) throws { try handle.truncate(atOffset: offset) }
    func seek(to offset: UInt64) throws { try handle.seek(toOffset: offset) }
    func close() throws { try handle.close() }
}

enum WebSocketExportStage: Sendable { case manifest, metadata, application, wirePayload, text, newline, end, read(Int), page(Int), written(Int) }
typealias WebSocketExportProbe = @Sendable (WebSocketExportStage) -> Void

private func runExport<R>(
    store: FlowStore, token: WebSocketSessionToken, selected: WebSocketExportSelection? = nil,
    url: URL? = nil, sink providedSink: (any WebSocketExportSink)? = nil, probe: WebSocketExportProbe? = nil,
    body: (WebSocketJSONLWriter, WebSocketExportRow?) async throws -> R
) async throws -> R {
    let (core, selectedRow): (WebSocketExportCore, WebSocketExportRow?)
    do { (core, selectedRow) = try store.beginWebSocketExport(token: token, selected: selected) } catch {
        try? providedSink?.close()
        throw error
    }
    let sink: any WebSocketExportSink
    if let providedSink {
        sink = providedSink
    } else {
        do { sink = try WebSocketFileSink(url: url!) } catch {
            let progress = store.webSocketExportProgress(core, trailer: false, io: true)
            store.finishWebSocketExport(core)
            throw WebSocketExportFailure(.io, progress: progress, underlying: error)
        }
    }
    let writer = WebSocketJSONLWriter(store: store, core: core, sink: sink, probe: probe)
    return try await withTaskCancellationHandler {
        defer { store.finishWebSocketExport(core) }
        return try await body(writer, selectedRow)
    } onCancel: { store.revokeWebSocketExport(core, reason: .cancelled) }
}

public enum WebSocketJSONLExporter {
    public static func export(store: FlowStore, token: WebSocketSessionToken, to url: URL) async throws -> WebSocketExportResult {
        try await runExport(store: store, token: token, url: url) { writer, _ in try await writer.run() }
    }
    static func export(store: FlowStore, token: WebSocketSessionToken, sink: any WebSocketExportSink, probe: WebSocketExportProbe? = nil) async throws -> WebSocketExportResult {
        try await runExport(store: store, token: token, sink: sink, probe: probe) { writer, _ in try await writer.run() }
    }
}

public enum WebSocketPayloadExporter {
    public static func save(
        store: FlowStore, token: WebSocketSessionToken, eventID: UInt64, kind: WebSocketPayloadKind, expectedRevision: UInt64, to url: URL
    ) async throws -> WebSocketPayloadSaveResult {
        try await runExport(store: store, token: token, selected: .init(eventID: eventID, expectedRevision: expectedRevision, kind: kind), url: url) { try await $0.runRaw($1!) }
    }
    static func save(
        store: FlowStore, token: WebSocketSessionToken, eventID: UInt64, kind: WebSocketPayloadKind, expectedRevision: UInt64,
        sink: any WebSocketExportSink, probe: WebSocketExportProbe? = nil
    ) async throws -> WebSocketPayloadSaveResult {
        try await runExport(store: store, token: token, selected: .init(eventID: eventID, expectedRevision: expectedRevision, kind: kind), sink: sink, probe: probe) { try await $0.runRaw($1!) }
    }
}

private final class WebSocketJSONLWriter {
    private weak var owner: FlowStore?
    private var store: FlowStore { owner! }
    let core: WebSocketExportCore
    let sink: any WebSocketExportSink
    let probe: WebSocketExportProbe?
    var buffer = Data()
    var offset: UInt64 = 0, lineStart: UInt64 = 0
    var row: WebSocketExportRow?
    var trailerWritten = false, revokedEndAttempted = false
    let encoder = makeISOJSONEncoder(outputFormatting: [.withoutEscapingSlashes])

    init(store: FlowStore, core: WebSocketExportCore, sink: any WebSocketExportSink, probe: WebSocketExportProbe?) {
        self.owner = store
        self.core = core
        self.sink = sink
        self.probe = probe
        buffer.reserveCapacity(32_768)
    }

    func check() throws {
        if Task.isCancelled {
            store.revokeWebSocketExport(core, reason: .cancelled)
            throw WebSocketExportFailure(.cancelled)
        }
    }
    func stage(_ value: WebSocketExportStage) throws {
        probe?(value)
        try check()
    }
    func validate() throws {
        try check()
        try core.gate.withLock { try store.validateWebSocketExport(core, row: row) }
    }
    func writeLocked(_ data: Data, commit: Bool = false) throws {
        try core.gate.withLock {
            try store.validateWebSocketExport(core, row: row)
            guard let count = UInt64(exactly: data.count) else { throw CocoaError(.fileWriteUnknown) }
            let (next, overflow) = offset.addingReportingOverflow(count)
            guard !overflow else { throw CocoaError(.fileWriteUnknown) }
            try sink.write(data)
            offset = next
            if commit {
                try store.validateWebSocketExport(core, row: row, commit: row != nil)
                lineStart = offset
            }
        }
    }

    func flush() throws {
        try check()
        guard !buffer.isEmpty else { return }
        try writeLocked(buffer)
        let written = buffer.count
        buffer.removeAll(keepingCapacity: true)
        try stage(.written(written))
    }

    func write(_ bytes: Data) throws {
        var cursor = bytes.startIndex
        while cursor < bytes.endIndex {
            if buffer.count == 32_768 { try flush() }
            let take = min(32_768 - buffer.count, bytes.endIndex - cursor)
            buffer.append(bytes[cursor..<(cursor + take)])
            cursor += take
        }
    }
    func write(_ value: String) throws { try write(Data(value.utf8)) }
    func emitJSON(_ value: some Encodable) throws { try write(try encoder.encode(value)) }

    func newline() throws {
        try flush()
        try stage(.newline)
        try writeLocked(Data([10]), commit: true)
    }

    private func diagJSON(_ d: WebSocketDiagnostic) -> [String: JSONBox] { jsonObj(("code", d.code), ("detail", NullBox(d.detail))) }
    private func dirJSON(_ d: WebSocketDirectionSummary) -> [String: JSONBox] {
        jsonObj(
            ("capture", d.capture), ("wireBytes", d.wireBytes), ("applicationBytes", d.applicationBytes),
            ("droppedEvents", d.droppedEvents), ("completedClose", d.completedClose),
            ("closeCode", NullBox(d.closeCode)), ("diagnostics", d.diagnostic.map { [diagJSON($0)] } ?? []))
    }

    func manifest() throws {
        try stage(.manifest)
        let cutoff = core.cutoff, summary = core.summary, h = summary.handshake
        let limitsData = try encoder.encode(store.webSocketLimits)
        let body = try encoder.encode(jsonObj(
            ("schemaVersion", 1), ("type", "manifest"),
            ("session", jsonObj(
                ("flowID", cutoff.token.flowID), ("sessionID", cutoff.token.sessionID.uuidString), ("generation", cutoff.token.generation),
                ("lifecycle", summary.lifecycle), ("openedAt", NullBox(summary.openedAt)), ("closedAt", NullBox(summary.closedAt)),
                ("lowerBound", summary.lowerBound), ("clientToServer", dirJSON(summary.clientToServer)), ("serverToClient", dirJSON(summary.serverToClient)),
                ("pausedIntervals", jsonObj(
                    ("totalCount", summary.pausedIntervals.totalCount), ("firstStartedAt", NullBox(summary.pausedIntervals.firstStartedAt)),
                    ("lastEndedAt", NullBox(summary.pausedIntervals.lastEndedAt)), ("currentStartedAt", NullBox(summary.pausedIntervals.currentStartedAt)))))),
            ("cutoff", jsonObj(
                ("revision", cutoff.revision), ("eventID", cutoff.eventID), ("firstAvailableEventID", NullBox(cutoff.firstAvailableEventID)),
                ("retainedAtCutoff", cutoff.retainedAtCutoff), ("eligibleAtCutoff", cutoff.eligibleAtCutoff),
                ("omittedAtCutoff", cutoff.omittedAtCutoff), ("priorEvictionObserved", cutoff.priorEvictionObserved))),
            ("omissionPolicy", "activeAtCutoffNeverAdded;missingIsEligibleMinusCommitted;noHistoricalSnapshot"),
            ("wireByteDomain", "observedDecryptedPostHTTPIncludingFrameAndMask"),
            ("applicationByteDomain", "decodedTextBinaryExcludingControl"),
            ("initialOmissions", core.initial), ("unknownOmittedIDCount", core.initialUnknown),
            ("handshake", jsonObj(
                ("requestMethod", h.requestMethod), ("version", h.version), ("requestURI", NullBox(h.requestURI)),
                ("responseStatus", h.responseStatus), ("assessment", h.assessment),
                ("requestHeaders", h.requestHeaders), ("responseHeaders", h.responseHeaders),
                ("offeredProtocols", h.offeredProtocols), ("selectedProtocol", NullBox(h.selectedProtocol)),
                ("offeredExtensions", h.offeredExtensions), ("selectedExtensions", h.selectedExtensions),
                ("diagnostics", h.diagnostics.map(diagJSON))))))
        try write(body.dropLast())
        try write(",\"limits\":")
        try write(limitsData.dropLast())
        try write(",\"effectivePageRows\":\(min(200, store.webSocketLimits.pageRows)),\"effectiveReaderPayloadBytes\":\(min(262_144, store.webSocketLimits.readerPayloadBytes)),\"writeBytes\":32768}}")
        try newline()
    }

    func event(_ descriptor: WebSocketExportRow) throws {
        row = descriptor
        defer { row = nil }
        try stage(.metadata)
        try validate()
        let v = descriptor.metadata
        let header = try encoder.encode(jsonObj(
            ("schemaVersion", 1), ("type", "event"), ("id", v.id), ("revision", v.revision), ("order", v.order),
            ("direction", v.direction), ("kind", v.kind), ("opcode", v.opcode),
            ("firstObservedAt", v.firstObservedAt), ("lastObservedAt", v.lastObservedAt), ("completedAt", NullBox(v.completedAt)),
            ("monotonicStart", v.monotonicStart), ("monotonicEnd", v.monotonicEnd),
            ("integrity", v.integrity), ("utf8", v.utf8), ("captureAbandoned", v.captureAbandoned),
            ("wirePayloadBytes", v.wirePayloadBytes), ("decodedBytes", v.decodedBytes), ("retainedBytes", v.retainedBytes),
            ("lowerBound", v.lowerBound), ("compressed", v.compressed), ("fragmentCount", v.fragmentCount),
            ("descriptorTruncated", v.descriptorTruncated), ("closeCode", NullBox(v.closeCode)),
            ("diagnostics", v.diagnostics.map(diagJSON)), ("fragments", v.fragments)))
        try write(header.dropLast())
        try write(",\"application\":")
        try payload(.application, descriptor: descriptor)
        try write(",\"wirePayload\":")
        try payload(.wirePayload, descriptor: descriptor)
        try optionalText(descriptor)
        try write("}")
        try newline()
    }

    func read(_ kind: WebSocketPayloadKind, descriptor: WebSocketExportRow, offset: Int) throws -> WebSocketPayloadSnapshot {
        try validate()
        guard let snapshot = store.webSocketPayloadChunk(
            token: core.cutoff.token, eventID: descriptor.id, kind: kind, offset: offset,
            maxBytes: min(262_144, store.webSocketLimits.readerPayloadBytes), expectedRevision: descriptor.metadata.revision) else {
            store.revokeWebSocketExport(core, reason: .payloadUnavailable)
            throw WebSocketExportFailure(.payloadUnavailable)
        }
        try stage(.read(snapshot.bytes.count))
        return snapshot
    }

    func payload(_ kind: WebSocketPayloadKind, descriptor: WebSocketExportRow) throws {
        try stage(kind == .application ? .application : .wirePayload)
        let info = descriptor.payloads[kind]
        guard info?.available == true else {
            try emitJSON(jsonObj(("available", false), ("unavailableReason", info == nil ? "notCaptured" : "unavailableAtBinding")))
            return
        }
        var position = 0, remainder = Data()
        while true {
            let snapshot = try read(kind, descriptor: descriptor, offset: position)
            if position == 0 {
                try write("{\"available\":true,\"encoding\":\"base64\",\"retainedBytes\":\(snapshot.totalRetainedBytes),\"complete\":\(snapshot.complete),\"truncated\":\(snapshot.truncated),\"data\":\"")
            }
            let data = remainder.isEmpty ? snapshot.bytes : (remainder + snapshot.bytes)
            remainder.removeAll(keepingCapacity: true)
            var cursor = data.startIndex
            while data.endIndex - cursor >= 3 {
                let step = min((data.endIndex - cursor) / 3 * 3, 24_576)
                try write(data[cursor..<(cursor + step)].base64EncodedData())
                cursor += step
            }
            if cursor < data.endIndex { remainder.append(data[cursor..<data.endIndex]) }
            position += snapshot.bytes.count
            if position == snapshot.totalRetainedBytes { break }
            try check()
        }
        if !remainder.isEmpty { try write(remainder.base64EncodedData()) }
        try write("\"}")
    }

    func optionalText(_ descriptor: WebSocketExportRow) throws {
        let v = descriptor.metadata
        guard v.kind == .text, v.utf8 == .valid, v.integrity == .transportComplete,
              v.completedAt != nil, !v.captureAbandoned, !v.lowerBound,
              v.decodedBytes <= UInt64(min(262_144, store.webSocketLimits.readerPayloadBytes)),
              descriptor.payloads[.application]?.available == true else { return }
        let snapshot = try read(.application, descriptor: descriptor, offset: 0)
        guard snapshot.complete && !snapshot.truncated && UInt64(snapshot.totalRetainedBytes) == v.decodedBytes,
              snapshot.bytes.count == snapshot.totalRetainedBytes,
              let text = String(data: snapshot.bytes, encoding: .utf8) else { return }
        try stage(.text)
        try write(",\"text\":")
        try emitJSON(text)
    }

    func normalEnd() throws {
        try stage(.end)
        let r = store.webSocketExportProgress(core, trailer: false)
        try emitJSON(jsonObj(
            ("schemaVersion", 1), ("type", "end"), ("status", r.status.rawValue), ("exported", r.exported),
            ("omittedAtCutoff", r.omittedAtCutoff), ("missing", r.missing), ("lowerBound", r.lowerBound),
            ("rangesComplete", r.rangesComplete), ("evidence", r.evidence), ("unknown", r.unknown)))
        try newline()
        trailerWritten = true
    }

    func rollback() throws {
        buffer.removeAll(keepingCapacity: true)
        try core.gate.withLock {
            try sink.truncate(at: lineStart)
            try sink.seek(to: lineStart)
            offset = lineStart
        }
    }

    func finishRevoked(_ reason: WebSocketExportReason) throws {
        guard !revokedEndAttempted else { return }
        revokedEndAttempted = true
        let r = store.webSocketExportProgress(core, trailer: false)
        let bytes = Data("{\"schemaVersion\":1,\"type\":\"end\",\"status\":\"\(r.status.rawValue)\",\"reason\":\"\(reason.rawValue)\",\"exported\":\(r.exported),\"omittedAtCutoff\":\(r.omittedAtCutoff),\"missing\":\(r.missing),\"lowerBound\":\(r.lowerBound),\"rangesUnavailable\":true}\n".utf8)
        precondition(bytes.count <= 1024)
        try core.gate.withLock { try sink.write(bytes) }
        trailerWritten = true
    }

    func closeSink() -> (any Error)? {
        do {
            try core.gate.withLock { try sink.close() }
            return nil
        } catch { return error }
    }

    func abort(_ error: any Error, trailer: Bool, closed: Bool) -> (reason: WebSocketExportReason, underlying: (any Error)?) {
        let failure = error as? WebSocketExportFailure, reason = failure?.reason ?? .io
        store.revokeWebSocketExport(core, reason: reason)
        var ioError: (any Error)? = (failure == nil || reason == .io) ? (failure?.underlying ?? error) : nil
        do {
            try rollback()
            if trailer { try finishRevoked(reason) }
        } catch { if ioError == nil { ioError = error } }
        if !closed, let closeError = closeSink(), ioError == nil { ioError = closeError }
        return (reason, ioError)
    }

    func run() async throws -> WebSocketExportResult {
        var primary: (any Error)?
        do {
            try manifest()
            var cursor: UInt64?
            while true {
                try validate()
                let finished: Bool = try {
                    guard let page = store.webSocketExportPage(cutoff: core.cutoff, after: cursor, limit: 200) else {
                        try validate()
                        throw WebSocketExportFailure(.metadataBudget)
                    }
                    try stage(.page(page.rows.count))
                    for descriptor in page.rows {
                        if descriptor.qualification == .eligible { try event(descriptor) }
                        else if descriptor.qualification == .changedAfterCutoff { throw WebSocketExportFailure(.changedAfterCutoff) }
                    }
                    cursor = page.nextCursor
                    return page.finished
                }()
                if finished { break }
                await Task.yield()
                try check()
            }
            try normalEnd()
            primary = closeSink()
        } catch {
            primary = abort(error, trailer: true, closed: false).underlying
        }
        let result = store.webSocketExportProgress(core, trailer: trailerWritten, io: primary != nil)
        if let primary { throw WebSocketExportFailure(.io, progress: result, underlying: primary) }
        return result
    }

    func runRaw(_ selectedRow: WebSocketExportRow) async throws -> WebSocketPayloadSaveResult {
        row = selectedRow
        var closed = false
        do {
            guard let kind = core.selected?.kind else { throw WebSocketExportFailure(.invalidPolicy) }
            var position = 0, result: WebSocketPayloadSaveResult?
            repeat {
                let chunk = try read(kind, descriptor: selectedRow, offset: position)
                if result == nil {
                    let complete = chunk.complete && !chunk.truncated && selectedRow.metadata.completedAt != nil
                        && !selectedRow.metadata.captureAbandoned && selectedRow.metadata.integrity == .transportComplete && !selectedRow.metadata.lowerBound
                    result = WebSocketPayloadSaveResult(
                        retainedBytes: chunk.totalRetainedBytes, complete: complete,
                        truncated: chunk.truncated || selectedRow.metadata.integrity == .captureTruncated)
                }
                try write(chunk.bytes)
                try flush()
                position += chunk.bytes.count
                if position >= chunk.totalRetainedBytes { break }
                guard !chunk.bytes.isEmpty else { throw WebSocketExportFailure(.payloadUnavailable) }
                await Task.yield()
            } while true
            try check()
            try core.gate.withLock {
                try store.validateWebSocketExport(core, row: selectedRow, commit: true)
                closed = true
                try sink.close()
            }
            return result!
        } catch {
            let (reason, ioError) = abort(error, trailer: false, closed: closed)
            let progress = store.webSocketExportProgress(core, trailer: false, io: ioError != nil)
            if let ioError { throw WebSocketExportFailure(.io, progress: progress, underlying: ioError) }
            throw WebSocketExportFailure(reason, progress: progress)
        }
    }
}
