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
    init(_ reason: WebSocketExportReason, progress: WebSocketExportResult? = nil, underlying: (any Error)? = nil) { (self.reason, self.progress, self.underlying) = (reason, progress, underlying) }
}
public struct WebSocketPayloadSaveResult: Sendable {
    public let retainedBytes: Int
    public let complete, truncated: Bool
}
struct WebSocketExportCutoff: Sendable, Equatable {
    let token: WebSocketSessionToken, revision, eventID, retainedAtCutoff, eligibleAtCutoff, omittedAtCutoff: UInt64, firstAvailableEventID: UInt64?, priorEvictionObserved: Bool
}
enum WebSocketExportQualification: String, Sendable { case eligible, activeAtCutoff, changedAfterCutoff }
struct WebSocketExportRow: Sendable {
    let metadata: WebSocketEventMetadata, changeOrdinal: UInt64, qualification: WebSocketExportQualification, payloads: [WebSocketPayloadKind: (id: ObjectIdentifier, available: Bool)]
    private let eventCharge: WebSocketCharge, pageCharge: WebSocketCharge?
    var id: UInt64 { metadata.id }
    init(_ row: WebSocketStoredEvent, cutoff: WebSocketExportCutoff, pageCharge: WebSocketCharge? = nil) {
        let q = row.qualification(for: cutoff)
        (metadata, changeOrdinal, eventCharge, self.pageCharge, qualification) = (row.metadata, row.lastChangeOrdinal, row.charge, pageCharge, q)
        payloads = row.payloads.mapValues { (ObjectIdentifier($0.cell), q == .eligible && row.pendingExportRevocations & $0.cell.kind.revocationBit == 0 && $0.cell.isLive) }
    }
}

final class WebSocketExportCore: @unchecked Sendable {
    let selected: (eventID: UInt64, kind: WebSocketPayloadKind)?, id = UUID(), gate = NSLock(), cutoff: WebSocketExportCutoff, summary: WebSocketSummary
    private let charges: [WebSocketCharge]
    var reason: WebSocketExportReason?, committedThrough: UInt64 = 0, exported: UInt64 = 0, initialUnknown: UInt64 = 0
    var initial: [WebSocketExportEvidence] = [], final: [WebSocketExportEvidence] = [], finalUnknown: [WebSocketExportReason: UInt64] = [:]
    var pendingMask: UInt8 { selected?.kind.revocationBit ?? 3 }
    init(cutoff: WebSocketExportCutoff, session: WebSocketStoredSession, charge: WebSocketCharge, selected: (UInt64, WebSocketPayloadKind)?) {
        (self.selected, self.cutoff, self.summary, self.charges) = (selected, cutoff, session.summary, [charge, session.handshakeCharge, session.terminalCharge] + Array(session.diagnosticCharges.values))
    }
    func includes(_ event: WebSocketStoredEvent) -> Bool { selected.map { event.metadata.id == $0.eventID } ?? (event.metadata.id > committedThrough && event.exportEligible(cutoff)) }
    func invalidate(_ next: WebSocketExportReason, id: UInt64? = nil) {
        if reason == nil || (next.cancels && reason?.cancels != true) { reason = next }
        guard let id, !final.contains(where: { $0.firstID <= id && id <= $0.lastID }) else { return }
        if !Self.insertRange(id: id, cause: next, into: &final) { finalUnknown[next, default: 0] += 1 }
    }
    static func insertRange(id: UInt64, cause: WebSocketExportReason, into r: inout [WebSocketExportEvidence]) -> Bool {
        let i = r.firstIndex { $0.firstID > id } ?? r.count
        let l = i > 0 && r[i - 1].cause == cause && r[i - 1].lastID < .max && r[i - 1].lastID + 1 == id
        let rt = i < r.count && r[i].cause == cause && id < .max && id + 1 == r[i].firstID
        if l {
            (r[i - 1].lastID, r[i - 1].count) = (rt ? r[i].lastID : id, r[i - 1].count + 1 + (rt ? r[i].count : 0))
            if rt { r.remove(at: i) }
        } else if rt { r[i] = .init(cause: cause, firstID: id, lastID: r[i].lastID, count: r[i].count + 1) }
        else if r.count < 32 { r.insert(.init(cause: cause, firstID: id, lastID: id, count: 1), at: i) }
        else { return false }
        return true
    }
}

extension FlowStore {
    func mutateWebSocketState<T>(_ body: (inout State) throws -> T) rethrows -> (T, [WebSocketExportCore]) {
        try state.withLockUnchecked { s in
            assert(s.webSockets.newlyInvalidatedExports.isEmpty, "leaked export drain set")
            let value = try body(&s), invalidated = s.webSockets.newlyInvalidatedExports
            s.webSockets.newlyInvalidatedExports.removeAll()
            return (value, invalidated)
        }
    }
    func drainWebSocketExports(_ cores: [WebSocketExportCore], includeInvalid: Bool = false) {
        let extra = includeInvalid ? state.withLock { $0.webSockets.exportConsumers.values.filter { $0.reason != nil } } : []
        var seen = Set<ObjectIdentifier>()
        for core in cores + extra where seen.insert(ObjectIdentifier(core)).inserted { core.gate.withLock {} }
    }
    func beginWebSocketExport(token: WebSocketSessionToken, selected: (eventID: UInt64, expectedRevision: UInt64, kind: WebSocketPayloadKind)? = nil) throws -> (core: WebSocketExportCore, selectedRow: WebSocketExportRow?) {
        guard webSocketLimits.pageRows > 0 && webSocketLimits.readerPayloadBytes > 0 else { throw WebSocketExportFailure(.invalidPolicy) }
        guard let charge = webSocketBudget.reserve(category: .metadata, bytes: selected == nil ? 8192 : 8320)?.consumeOwner() else { throw WebSocketExportFailure(.metadataBudget) }
        return try state.withLock { s in
            guard s.webSockets.exportConsumers.count < 8 else { throw WebSocketExportFailure(.consumerLimit) }
            guard !s.webSockets.exportOrdinalsExhausted, let session = s.webSockets.session(token) else { throw WebSocketExportFailure(s.webSockets.exportOrdinalsExhausted ? .ordinalExhausted : .tokenInvalidated) }
            let cutoff: WebSocketExportCutoff
            var selectedRow: WebSocketExportRow?
            if let sel = selected {
                guard let row = session.events[sel.eventID] else { throw WebSocketExportFailure(.evicted) }
                cutoff = WebSocketExportCutoff(token: token, revision: s.webSockets.revision, eventID: sel.eventID, retainedAtCutoff: 1, eligibleAtCutoff: 1, omittedAtCutoff: 0, firstAvailableEventID: sel.eventID, priorEvictionObserved: false)
                let bad: WebSocketExportReason? = !row.metadata.isCaptureTerminal ? .activeAtCutoff
                    : (row.metadata.revision != sel.expectedRevision || !row.exportEligible(cutoff)) ? .changedAfterCutoff
                    : (row.pendingExportRevocations & sel.kind.revocationBit != 0 || row.payloads[sel.kind]?.cell.isLive != true) ? .payloadUnavailable : nil
                if let bad { throw WebSocketExportFailure(bad) }
                selectedRow = WebSocketExportRow(row, cutoff: cutoff)
            } else {
                let eligible = session.events.values.reduce(UInt64(0)) { $0 + ($1.metadata.isCaptureTerminal ? 1 : 0) }, retained = UInt64(session.events.count)
                cutoff = WebSocketExportCutoff(
                    token: token, revision: s.webSockets.revision, eventID: session.highestEventID,
                    retainedAtCutoff: retained, eligibleAtCutoff: eligible, omittedAtCutoff: retained - eligible,
                    firstAvailableEventID: session.summary.firstAvailableEventID, priorEvictionObserved: session.evictedThrough != nil)
                guard !session.events.values.contains(where: { $0.exportEligible(cutoff) && $0.pendingExportRevocations != 0 }) else { throw WebSocketExportFailure(.payloadUnavailable) }
            }
            let core = WebSocketExportCore(cutoff: cutoff, session: session, charge: charge, selected: selected.map { ($0.eventID, $0.kind) })
            if selected == nil {
                session.events.forEach(cursor: nil, descending: false) { row in
                    guard !row.metadata.isCaptureTerminal else { return true }
                    if WebSocketExportCore.insertRange(id: row.metadata.id, cause: .activeAtCutoff, into: &core.initial) { return true }
                    core.initialUnknown = cutoff.omittedAtCutoff - core.initial.reduce(0) { $0 + $1.count }
                    return false
                }
            }
            s.webSockets.exportConsumers[core.id] = core
            return (core, selectedRow)
        }
    }
    func finishWebSocketExport(_ core: WebSocketExportCore) {
        let removed: WebSocketExportCore? = core.gate.withLock { state.withLock {
            core.invalidate(.cancelled)
            return $0.webSockets.exportConsumers.removeValue(forKey: core.id)
        } }
        withExtendedLifetime(removed) {}
    }
    func revokeWebSocketExport(_ core: WebSocketExportCore, reason: WebSocketExportReason) {
        state.withLock { _ in core.invalidate(reason) }
        core.gate.withLock {}
    }
    func validateWebSocketExport(_ core: WebSocketExportCore, row: WebSocketExportRow? = nil, commit: Bool = false) throws {
        try state.withLock { s in
            guard s.webSockets.exportConsumers[core.id] === core, let session = s.webSockets.session(core.cutoff.token) else { throw WebSocketExportFailure(.tokenInvalidated) }
            if let reason = core.reason { throw WebSocketExportFailure(reason) }
            guard let row else { return }
            func fail(_ r: WebSocketExportReason) throws -> Never {
                core.invalidate(r, id: row.id)
                throw WebSocketExportFailure(r)
            }
            guard let event = session.events[row.id], event.exportEligible(core.cutoff), event.metadata.revision == row.metadata.revision,
                  event.lastChangeOrdinal == row.changeOrdinal, event.pendingExportRevocations & core.pendingMask == 0 else { try fail(.changedAfterCutoff) }
            for kind in WebSocketPayloadKind.allCases where core.selected == nil || core.selected?.kind == kind {
                let expected = row.payloads[kind], payload = event.payloads[kind]
                guard payload.map({ ObjectIdentifier($0.cell) }) == expected?.id, (payload?.cell.isLive == true) == (expected?.available ?? false) else { try fail(.payloadUnavailable) }
            }
            if commit { (core.exported, core.committedThrough) = (core.exported + 1, row.id) }
        }
    }
    func webSocketExportPage(cutoff: WebSocketExportCutoff, after: UInt64?, limit: Int) -> (rows: [WebSocketExportRow], nextCursor: UInt64?, finished: Bool)? {
        let count = max(0, min(limit, min(200, webSocketLimits.pageRows)))
        guard count > 0, let charge = webSocketBudget.reserve(category: .metadata, bytes: count * 128)?.consumeOwner() else { return nil }
        return state.withLock { s in
            guard !s.webSockets.exportOrdinalsExhausted, let session = s.webSockets.session(cutoff.token) else { return nil }
            var rows: [WebSocketExportRow] = [], examined = 0
            session.events.forEach(cursor: after, descending: false) { row in
                guard row.metadata.id <= cutoff.eventID else { return false }
                examined += 1
                if rows.count < count { rows.append(WebSocketExportRow(row, cutoff: cutoff, pageCharge: charge)) }
                return examined <= count
            }
            return (rows, rows.last?.id, examined <= count)
        }
    }
    func webSocketExportProgress(_ core: WebSocketExportCore, trailer: Bool, io: Bool = false) -> WebSocketExportResult {
        state.withLock { _ in
            let missing = core.cutoff.eligibleAtCutoff - core.exported
            var evidence: [WebSocketExportEvidence] = [], unknownCounts = core.finalUnknown
            if core.initialUnknown > 0 { unknownCounts[.activeAtCutoff] = core.initialUnknown }
            let known = core.final.reduce(UInt64(0)) { $0 + $1.count } + core.finalUnknown.values.reduce(0, +)
            if missing > known { unknownCounts[.unprocessed] = missing - known }
            for r in core.initial + core.final { if evidence.count < 32 { evidence.append(r) } else { unknownCounts[r.cause, default: 0] += r.count } }
            while evidence.count + unknownCounts.count > 32, let r = evidence.popLast() { unknownCounts[r.cause, default: 0] += r.count }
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
enum WebSocketExportStage: Sendable { case manifest, metadata, application, wirePayload, text, newline, end, read(Int), written(Int) }
typealias WebSocketExportProbe = @Sendable (WebSocketExportStage) -> Void

public enum WebSocketJSONLExporter {
    public static func export(store: FlowStore, token: WebSocketSessionToken, to url: URL) async throws -> WebSocketExportResult {
        try await WebSocketJSONLWriter.runExport(store: store, token: token, url: url) { w, _ in try await w.run() }
    }
    static func export(
        store: FlowStore, token: WebSocketSessionToken, sink: any WebSocketExportSink, probe: WebSocketExportProbe? = nil
    ) async throws -> WebSocketExportResult {
        try await WebSocketJSONLWriter.runExport(store: store, token: token, sink: sink, probe: probe) { w, _ in try await w.run() }
    }
}
public enum WebSocketPayloadExporter {
    public static func save(
        store: FlowStore, token: WebSocketSessionToken, eventID: UInt64, kind: WebSocketPayloadKind,
        expectedRevision: UInt64, to url: URL
    ) async throws -> WebSocketPayloadSaveResult {
        try await WebSocketJSONLWriter.runExport(store: store, token: token, selected: (eventID, expectedRevision, kind), url: url) { try await $0.runRaw($1!) }
    }
    static func save(
        store: FlowStore, token: WebSocketSessionToken, eventID: UInt64, kind: WebSocketPayloadKind,
        expectedRevision: UInt64, sink: any WebSocketExportSink, probe: WebSocketExportProbe? = nil
    ) async throws -> WebSocketPayloadSaveResult {
        try await WebSocketJSONLWriter.runExport(store: store, token: token, selected: (eventID, expectedRevision, kind), sink: sink, probe: probe) { try await $0.runRaw($1!) }
    }
}

private final class WebSocketJSONLWriter {
    let store: FlowStore, core: WebSocketExportCore, sink: any WebSocketExportSink, probe: WebSocketExportProbe?
    let encoder = makeISOJSONEncoder(outputFormatting: [.withoutEscapingSlashes])
    var buffer = Data(capacity: 32_768), offset: UInt64 = 0, lineStart: UInt64 = 0
    var row: WebSocketExportRow?, trailerWritten = false, revokedEndAttempted = false
    var readerChunkLimit: Int { min(262_144, store.webSocketLimits.readerPayloadBytes) }
    init(store: FlowStore, core: WebSocketExportCore, sink: any WebSocketExportSink, probe: WebSocketExportProbe?) {
        (self.store, self.core, self.sink, self.probe) = (store, core, sink, probe)
    }
    static func runExport<R>(
        store: FlowStore, token: WebSocketSessionToken, selected: (UInt64, UInt64, WebSocketPayloadKind)? = nil,
        url: URL? = nil, sink provided: (any WebSocketExportSink)? = nil, probe: WebSocketExportProbe? = nil,
        body: (WebSocketJSONLWriter, WebSocketExportRow?) async throws -> R
    ) async throws -> R {
        let (core, selectedRow): (WebSocketExportCore, WebSocketExportRow?)
        do { (core, selectedRow) = try store.beginWebSocketExport(token: token, selected: selected) } catch {
            try? provided?.close()
            throw error
        }
        let sink: any WebSocketExportSink
        do { sink = try provided ?? WebSocketFileSink(url: url!) } catch {
            let progress = store.webSocketExportProgress(core, trailer: false, io: true)
            store.finishWebSocketExport(core)
            throw WebSocketExportFailure(.io, progress: progress, underlying: error)
        }
        return try await withTaskCancellationHandler {
            defer { store.finishWebSocketExport(core) }
            return try await body(WebSocketJSONLWriter(store: store, core: core, sink: sink, probe: probe), selectedRow)
        } onCancel: { store.revokeWebSocketExport(core, reason: .cancelled) }
    }
    func check() throws {
        guard Task.isCancelled else { return }
        store.revokeWebSocketExport(core, reason: .cancelled)
        throw WebSocketExportFailure(.cancelled)
    }
    func stage(_ v: WebSocketExportStage) throws {
        probe?(v)
        try check()
    }
    func validate() throws {
        try check()
        try core.gate.withLock { try store.validateWebSocketExport(core, row: row) }
    }
    func writeLocked(_ data: Data, commit: Bool = false) throws {
        try core.gate.withLock {
            try store.validateWebSocketExport(core, row: row)
            let (next, overflow) = offset.addingReportingOverflow(UInt64(data.count))
            guard !overflow else { throw CocoaError(.fileWriteUnknown) }
            try sink.write(data)
            offset = next
            guard commit else { return }
            try store.validateWebSocketExport(core, row: row, commit: row != nil)
            lineStart = offset
        }
    }
    func flush() throws {
        try check()
        guard !buffer.isEmpty else { return }
        try writeLocked(buffer)
        let n = buffer.count
        buffer.removeAll(keepingCapacity: true)
        try stage(.written(n))
    }
    func write(_ bytes: Data) throws {
        var i = bytes.startIndex
        while i < bytes.endIndex {
            if buffer.count == 32_768 { try flush() }
            let take = min(32_768 - buffer.count, bytes.endIndex - i)
            buffer.append(bytes[i..<(i + take)])
            i += take
        }
    }
    func write(_ s: String) throws { try write(Data(s.utf8)) }
    func writeOpenObject(_ value: some Encodable, nulls: [(String, Bool)] = [], suffix: String = "") throws {
        try write(Data(try encoder.encode(value).dropLast()))
        for (k, isNil) in nulls where isNil { try write(",\"\(k)\":null") }
        if !suffix.isEmpty { try write(suffix) }
    }
    func newline() throws {
        try flush()
        try stage(.newline)
        try writeLocked(Data([10]), commit: true)
    }
    func manifest() throws {
        try stage(.manifest)
        let c = core.cutoff, s = core.summary, h = s.handshake, p = s.pausedIntervals
        func dir(_ d: WebSocketDirectionSummary) -> [String: JSONBox] {
            jsonObj(
                ("capture", d.capture), ("wireBytes", d.wireBytes), ("applicationBytes", d.applicationBytes),
                ("droppedEvents", d.droppedEvents), ("completedClose", d.completedClose),
                ("closeCode", JSONBox.nullable(d.closeCode)), ("diagnostics", d.diagnostic.map { [$0] } ?? []))
        }
        let paused = jsonObj(
            ("totalCount", p.totalCount), ("firstStartedAt", JSONBox.nullable(p.firstStartedAt)),
            ("lastEndedAt", JSONBox.nullable(p.lastEndedAt)), ("currentStartedAt", JSONBox.nullable(p.currentStartedAt)))
        let session = jsonObj(
            ("flowID", c.token.flowID), ("sessionID", c.token.sessionID.uuidString), ("generation", c.token.generation),
            ("lifecycle", s.lifecycle), ("openedAt", JSONBox.nullable(s.openedAt)), ("closedAt", JSONBox.nullable(s.closedAt)),
            ("lowerBound", s.lowerBound), ("clientToServer", dir(s.clientToServer)),
            ("serverToClient", dir(s.serverToClient)), ("pausedIntervals", paused))
        let cutoff = jsonObj(
            ("revision", c.revision), ("eventID", c.eventID), ("firstAvailableEventID", JSONBox.nullable(c.firstAvailableEventID)),
            ("retainedAtCutoff", c.retainedAtCutoff), ("eligibleAtCutoff", c.eligibleAtCutoff),
            ("omittedAtCutoff", c.omittedAtCutoff), ("priorEvictionObserved", c.priorEvictionObserved))
        try writeOpenObject(jsonObj(
            ("schemaVersion", 1), ("type", "manifest"), ("session", session), ("cutoff", cutoff),
            ("omissionPolicy", "activeAtCutoffNeverAdded;missingIsEligibleMinusCommitted;noHistoricalSnapshot"),
            ("wireByteDomain", "observedDecryptedPostHTTPIncludingFrameAndMask"),
            ("applicationByteDomain", "decodedTextBinaryExcludingControl"),
            ("initialOmissions", core.initial), ("unknownOmittedIDCount", core.initialUnknown)), suffix: ",\"handshake\":")
        try writeOpenObject(h, nulls: [("requestURI", h.requestURI == nil), ("selectedProtocol", h.selectedProtocol == nil)], suffix: "},\"limits\":")
        try writeOpenObject(store.webSocketLimits, suffix: ",\"effectivePageRows\":\(min(200, store.webSocketLimits.pageRows)),\"effectiveReaderPayloadBytes\":\(readerChunkLimit),\"writeBytes\":32768}}")
        try newline()
    }
    func event(_ d: WebSocketExportRow) throws {
        row = d
        defer { row = nil }
        try stage(.metadata)
        try validate()
        let v = d.metadata
        try writeOpenObject(v, nulls: [("completedAt", v.completedAt == nil), ("closeCode", v.closeCode == nil)], suffix: ",\"schemaVersion\":1,\"type\":\"event\",\"application\":")
        try payload(.application, d)
        try write(",\"wirePayload\":")
        try payload(.wirePayload, d)
        if v.kind == .text, v.utf8 == .valid, v.isExportComplete, v.decodedBytes <= UInt64(readerChunkLimit), d.payloads[.application]?.available == true {
            let snap = try read(.application, d, offset: 0)
            if snap.complete && !snap.truncated && UInt64(snap.totalRetainedBytes) == v.decodedBytes && snap.bytes.count == snap.totalRetainedBytes, let text = String(data: snap.bytes, encoding: .utf8) {
                try stage(.text)
                try write(",\"text\":")
                try write(try encoder.encode(text))
            }
        }
        try write("}")
        try newline()
    }
    func read(_ kind: WebSocketPayloadKind, _ d: WebSocketExportRow, offset: Int) throws -> WebSocketPayloadSnapshot {
        try validate()
        guard let snap = store.webSocketPayloadChunk(token: core.cutoff.token, eventID: d.id, kind: kind, offset: offset, maxBytes: readerChunkLimit, expectedRevision: d.metadata.revision) else {
            store.revokeWebSocketExport(core, reason: .payloadUnavailable)
            throw WebSocketExportFailure(.payloadUnavailable)
        }
        try stage(.read(snap.bytes.count))
        return snap
    }
    func payload(_ kind: WebSocketPayloadKind, _ d: WebSocketExportRow) throws {
        try stage(kind == .application ? .application : .wirePayload)
        let info = d.payloads[kind]
        guard info?.available == true else { return try write(try encoder.encode(jsonObj(("available", false), ("unavailableReason", info == nil ? "notCaptured" : "unavailableAtBinding")))) }
        var pos = 0, rem = Data()
        while true {
            let snap = try read(kind, d, offset: pos)
            if pos == 0 { try write("{\"available\":true,\"encoding\":\"base64\",\"retainedBytes\":\(snap.totalRetainedBytes),\"complete\":\(snap.complete),\"truncated\":\(snap.truncated),\"data\":\"") }
            let data = rem.isEmpty ? snap.bytes : (rem + snap.bytes), full = (data.count / 3) * 3
            for off in stride(from: 0, to: full, by: 24_576) { try write(data[(data.startIndex + off)..<(data.startIndex + min(off + 24_576, full))].base64EncodedData()) }
            (rem, pos) = (Data(data[(data.startIndex + full)...]), pos + snap.bytes.count)
            if pos == snap.totalRetainedBytes { break }
            try check()
        }
        if !rem.isEmpty { try write(rem.base64EncodedData()) }
        try write("\"}")
    }
    func closeSink() -> (any Error)? {
        do { try core.gate.withLock { try sink.close() } } catch { return error }
        return nil
    }
    func abort(_ error: any Error, trailer: Bool, closed: Bool) -> (reason: WebSocketExportReason, underlying: (any Error)?) {
        let failure = error as? WebSocketExportFailure, reason = failure?.reason ?? .io
        store.revokeWebSocketExport(core, reason: reason)
        var ioError: (any Error)? = (failure == nil || reason == .io) ? (failure?.underlying ?? error) : nil
        do {
            buffer.removeAll(keepingCapacity: true)
            try core.gate.withLock {
                try sink.truncate(at: lineStart)
                try sink.seek(to: lineStart)
                offset = lineStart
            }
            if trailer && !revokedEndAttempted {
                revokedEndAttempted = true
                let r = store.webSocketExportProgress(core, trailer: false)
                let line = "{\"schemaVersion\":1,\"type\":\"end\",\"status\":\"\(r.status.rawValue)\",\"reason\":\"\(reason.rawValue)\","
                    + "\"exported\":\(r.exported),\"omittedAtCutoff\":\(r.omittedAtCutoff),\"missing\":\(r.missing),"
                    + "\"lowerBound\":\(r.lowerBound),\"rangesUnavailable\":true}\n"
                let bytes = Data(line.utf8)
                precondition(bytes.count <= 1024)
                try core.gate.withLock { try sink.write(bytes) }
                trailerWritten = true
            }
        } catch { if ioError == nil { ioError = error } }
        if !closed, let closeError = closeSink(), ioError == nil { ioError = closeError }
        return (reason, ioError)
    }
    private func drainPage(_ cursor: inout UInt64?) throws -> Bool {
        try validate()
        guard let page = store.webSocketExportPage(cutoff: core.cutoff, after: cursor, limit: 200) else {
            try validate()
            throw WebSocketExportFailure(.metadataBudget)
        }
        for d in page.rows {
            if d.qualification == .eligible { try event(d) }
            else if d.qualification == .changedAfterCutoff { throw WebSocketExportFailure(.changedAfterCutoff) }
        }
        cursor = page.nextCursor
        return page.finished
    }
    func run() async throws -> WebSocketExportResult {
        var primary: (any Error)?
        do {
            try manifest()
            var cursor: UInt64?
            while try !drainPage(&cursor) {
                await Task.yield()
                try check()
            }
            try stage(.end)
            let r = store.webSocketExportProgress(core, trailer: false)
            try write(try encoder.encode(jsonObj(
                ("schemaVersion", 1), ("type", "end"), ("status", r.status.rawValue), ("exported", r.exported),
                ("omittedAtCutoff", r.omittedAtCutoff), ("missing", r.missing), ("lowerBound", r.lowerBound),
                ("rangesComplete", r.rangesComplete), ("evidence", r.evidence), ("unknown", r.unknown))))
            try newline()
            (trailerWritten, primary) = (true, closeSink())
        } catch { primary = abort(error, trailer: true, closed: false).underlying }
        let result = store.webSocketExportProgress(core, trailer: trailerWritten, io: primary != nil)
        if let primary { throw WebSocketExportFailure(.io, progress: result, underlying: primary) }
        return result
    }
    func runRaw(_ selectedRow: WebSocketExportRow) async throws -> WebSocketPayloadSaveResult {
        row = selectedRow
        var closed = false
        let m = selectedRow.metadata
        do {
            guard let kind = core.selected?.kind else { throw WebSocketExportFailure(.invalidPolicy) }
            var pos = 0, result: WebSocketPayloadSaveResult?
            while true {
                let chunk = try read(kind, selectedRow, offset: pos)
                if result == nil {
                    result = WebSocketPayloadSaveResult(retainedBytes: chunk.totalRetainedBytes, complete: chunk.complete && !chunk.truncated && m.isExportComplete, truncated: chunk.truncated || m.integrity == .captureTruncated)
                }
                try write(chunk.bytes)
                try flush()
                pos += chunk.bytes.count
                if pos >= chunk.totalRetainedBytes { break }
                guard !chunk.bytes.isEmpty else { throw WebSocketExportFailure(.payloadUnavailable) }
                await Task.yield()
            }
            try check()
            try core.gate.withLock {
                try store.validateWebSocketExport(core, row: selectedRow, commit: true)
                closed = true
                try sink.close()
            }
            return result!
        } catch {
            let (reason, ioError) = abort(error, trailer: false, closed: closed)
            throw WebSocketExportFailure(ioError != nil ? .io : reason, progress: store.webSocketExportProgress(core, trailer: false, io: ioError != nil), underlying: ioError)
        }
    }
}
