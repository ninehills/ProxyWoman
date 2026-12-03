import Foundation
import os

struct WebSocketStore: Sendable {
    var sessions: [Int: WebSocketStoredSession] = [:]
    var generation: UInt64 = 0, epoch: UInt64 = 0, recordingRevision: UInt64 = 0, revision: UInt64 = 0, lifecycleRevision: UInt64 = 0, ingressSequence: UInt64 = 0, evictionExamined: UInt64 = 0
    var enabled = true, exportOrdinalsExhausted = false, retainedEventCount = 0
    var exportConsumers: [UUID: WebSocketExportCore] = [:], newlyInvalidatedExports: [WebSocketExportCore] = []
    var subscriber: PeriodicSubscriber<WebSocketInvalidation>?, lastNotifiedRevision: UInt64?

    func session(_ token: WebSocketSessionToken) -> WebSocketStoredSession? { sessions[token.flowID].flatMap { $0.token == token ? $0 : nil } }
    func admitContent(token: WebSocketSessionToken, captureEpoch: UInt64, stamp: WebSocketCaptureStamp, direction: WebSocketDirection, expectedIngress: UInt64? = nil) -> StoreAcceptance {
        guard let session = session(token) else { return .revoked }
        guard enabled && captureEpoch == epoch && stamp.enabled && (expectedIngress == nil || (stamp.epoch == captureEpoch && expectedIngress == stamp.ingressSequence)) else { return .recordingPausedOrEpochChanged }
        return session.content && session.summary.lifecycle == .open && session.summary[direction].capture.admitsContent ? .accepted : .captureBudgetExhausted
    }
    mutating func changed(_ session: WebSocketStoredSession? = nil) {
        var overflow = false
        wsSaturatingAdd(&revision, 1, lowerBound: &overflow)
        if revision == .max {
            exportOrdinalsExhausted = true
            exportConsumers.values.forEach { invalidateExport($0, .ordinalExhausted) }
        }
        if let session { (session.summary.revision, session.summary.lowerBound) = (revision, session.summary.lowerBound || overflow) }
    }
    mutating func terminateRows(in session: WebSocketStoredSession, where match: (WebSocketStoredEvent) -> Bool, livePayloadReason: WebSocketExportReason? = nil, _ edit: (inout WebSocketStoredEvent, UInt64) -> Void) {
        for id in session.events.keys {
            guard var row = session.events[id], match(row) else { continue }
            if let r = livePayloadReason, row.payloads.values.contains(where: \.cell.isLive) { invalidateExportRow(row, token: session.token, reason: r) }
            invalidateExportRow(row, token: session.token, reason: .changedAfterCutoff)
            (row.lastChangeOrdinal, row.firstCaptureTerminalOrdinal) = (revision, row.firstCaptureTerminalOrdinal ?? revision)
            edit(&row, revision)
            session.events[id] = row
        }
    }
    mutating func markExportRevocations(_ cells: [WebSocketPayloadAccumulator]) {
        for cell in cells {
            guard let session = session(cell.token), var row = session.events[cell.eventID],
                  row.payloads[cell.kind]?.cell === cell, cell.isLive, row.pendingExportRevocations & cell.kind.revocationBit == 0 else { continue }
            invalidateExportRow(row, token: cell.token, reason: .payloadUnavailable)
            changed(session)
            (row.lastChangeOrdinal, row.pendingExportRevocations) = (revision, row.pendingExportRevocations | cell.kind.revocationBit)
            session.events[cell.eventID] = row
        }
    }
    func completeExportRevocation(_ cell: WebSocketPayloadAccumulator) {
        guard let session = session(cell.token), var row = session.events[cell.eventID], row.payloads[cell.kind]?.cell === cell, !cell.isLive else { return }
        row.pendingExportRevocations &= ~cell.kind.revocationBit
        session.events[cell.eventID] = row
    }
    mutating func invalidateExport(_ core: WebSocketExportCore, _ reason: WebSocketExportReason, id: UInt64? = nil) {
        let fresh = core.reason == nil
        core.invalidate(reason, id: id)
        if fresh { newlyInvalidatedExports.append(core) }
    }
    mutating func invalidateExportRow(_ event: WebSocketStoredEvent, token: WebSocketSessionToken, reason: WebSocketExportReason) {
        for core in exportConsumers.values where core.cutoff.token == token && core.includes(event) { invalidateExport(core, reason, id: event.metadata.id) }
    }
    mutating func invalidateExportToken(_ token: WebSocketSessionToken) {
        for core in exportConsumers.values where core.cutoff.token == token { invalidateExport(core, .tokenInvalidated) }
    }
}

final class WebSocketStoredSession: @unchecked Sendable {
    enum Phase: Sendable { case pending, active, completed, retiring }
    let token: WebSocketSessionToken, metadata, handshakeCharge, terminalCharge: WebSocketCharge
    var summary: WebSocketSummary, scratch: WebSocketCharge?, content: Bool, ended: Set<WebSocketDirection> = [], events = WebSocketEventLog()
    var accumulators: [ObjectIdentifier: (cell: WebSocketPayloadAccumulator, phase: Phase)] = [:]
    var cancellation: (@Sendable () -> Void)?, diagnosticCharges: [WebSocketDirection: WebSocketCharge] = [:], terminalDiagnosticDirection: WebSocketDirection?
    var highestEventID: UInt64 = 0, evictedThrough: UInt64? = nil, payloadBytes = 0
    init(token: WebSocketSessionToken, handshake: WebSocketHandshake, metadata: WebSocketCharge, handshakeCharge: WebSocketCharge, terminal: WebSocketCharge, scratch: WebSocketCharge?, content: Bool) {
        (self.token, self.summary, self.metadata, self.handshakeCharge, self.terminalCharge, self.scratch, self.content) = (token, WebSocketSummary(handshake: handshake), metadata, handshakeCharge, terminal, scratch, content)
        if !content { (summary.clientToServer.capture, summary.serverToClient.capture) = (.metadataOnly, .metadataOnly) }
    }
    func register(_ cell: WebSocketPayloadAccumulator) -> Bool {
        guard !accumulators.values.contains(where: { $0.phase == .pending && $0.cell.eventID == cell.eventID && $0.cell.kind == cell.kind }) else { return false }
        accumulators[ObjectIdentifier(cell)] = (cell, .pending)
        return true
    }
    func mark(_ payloads: [WebSocketPayloadKind: WebSocketStoredPayload], phase: Phase) {
        for p in payloads.values { accumulators[ObjectIdentifier(p.cell)] = phase == .completed ? nil : (p.cell, phase) }
    }
    func cancel() {
        (accumulators.values.map(\.cell) + events.values.flatMap(\.payloads.values).map(\.cell)).forEach { $0.forceRevoke() }
        cancellation?()
    }
}

struct WebSocketStoredEvent: Sendable {
    var metadata: WebSocketEventMetadata, lastChangeOrdinal: UInt64, firstCaptureTerminalOrdinal: UInt64?, pendingExportRevocations: UInt8 = 0
    let epoch: UInt64, charge: WebSocketCharge
    var payloads: [WebSocketPayloadKind: WebSocketStoredPayload]
    var payloadBytes: Int { payloads.values.reduce(0) { $0 + $1.count } }
    func qualification(for cutoff: WebSocketExportCutoff) -> WebSocketExportQualification {
        guard metadata.isCaptureTerminal, let term = firstCaptureTerminalOrdinal, term <= cutoff.revision else { return .activeAtCutoff }
        return lastChangeOrdinal <= cutoff.revision ? .eligible : .changedAfterCutoff
    }
    func exportEligible(_ cutoff: WebSocketExportCutoff) -> Bool { metadata.id <= cutoff.eventID && qualification(for: cutoff) == .eligible }
}

struct WebSocketCleanup {
    var revocations: [WebSocketPayloadAccumulator] = [], keepAlive: [any Sendable] = [], actions: [@Sendable () -> Void] = []
    mutating func add(payloads: some Sequence<WebSocketStoredPayload>) {
        revocations += payloads.map(\.cell)
        keepAlive += payloads.map { $0 as any Sendable }
    }
}

public struct WebSocketInvalidation: Sendable, Equatable { public let generation, revision: UInt64 }
public struct WebSocketPage: Sendable {
    public let rows: [WebSocketEventMetadata]
    public let summary: WebSocketSummary
    public let generation, revision: UInt64
    public let firstAvailableEventID, nextCursor: UInt64?
    public let missingBeforeCursor: Bool
}
public struct WebSocketPayloadSnapshot: Sendable, Equatable {
    public let bytes: Data
    public let token: WebSocketSessionToken
    public let eventID, revision: UInt64
    public let totalRetainedBytes, offset: Int
    public let complete, truncated: Bool
    public let utf8: WebSocketUTF8Status
}

extension FlowStore {
    private func finishWebSocketCleanup(_ cleanup: WebSocketCleanup, invalidated: [WebSocketExportCore], includeInvalid: Bool = false) {
        drainWebSocketExports(invalidated, includeInvalid: includeInvalid)
        cleanup.revocations.forEach { $0.forceRevoke() }
        cleanup.actions.forEach { $0() }
        guard !cleanup.revocations.isEmpty else { return }
        state.withLockUnchecked { s in
            for cell in cleanup.revocations {
                s.webSockets.completeExportRevocation(cell)
                s.webSockets.session(cell.token)?.accumulators.removeValue(forKey: ObjectIdentifier(cell))
            }
        }
    }
    @discardableResult
    private func withWebSocketCleanup<T>(includeInvalid: Bool = false, _ body: (inout State, inout WebSocketCleanup) -> T) -> T {
        var cleanup = WebSocketCleanup()
        let (result, invalidated) = mutateWebSocketState { s -> T in
            let r = body(&s, &cleanup)
            s.webSockets.markExportRevocations(cleanup.revocations)
            return r
        }
        finishWebSocketCleanup(cleanup, invalidated: invalidated, includeInvalid: includeInvalid)
        return result
    }
    public func beginWebSocket(flowID: Int, handshake: WebSocketHandshake, contentAllowed: Bool = true) -> WebSocketSessionToken? {
        guard let hc = handshake.reservation(in: webSocketBudget)?.consumeOwner(),
              let mc = webSocketBudget.reserve(category: .metadata, bytes: 2048)?.consumeOwner(),
              let tc = webSocketBudget.reserve(category: .metadata, bytes: 512)?.consumeOwner() else { return nil }
        let cap = max(0, webSocketLimits.observingSessions), wantContent = state.withLockUnchecked { contentAllowed && $0.webSockets.sessions.values.filter(\.content).count < cap }
        let scratch = wantContent ? webSocketBudget.reserve(category: .working, bytes: 32_768)?.consumeOwner() : nil
        return withWebSocketCleanup { s, _ -> WebSocketSessionToken? in
            guard s.flows[flowID] != nil && s.webSockets.sessions[flowID] == nil else { return nil }
            let content = wantContent && scratch != nil && s.webSockets.sessions.values.filter(\.content).count < cap
            let token = WebSocketSessionToken(flowID: flowID, sessionID: UUID(), generation: s.webSockets.generation)
            let session = WebSocketStoredSession(token: token, handshake: handshake, metadata: mc, handshakeCharge: hc, terminal: tc, scratch: content ? scratch : nil, content: content)
            if content && !s.webSockets.enabled {
                let c: WebSocketCaptureState = handshake.assessment == .opaqueExtension ? .opaquePausedUntilReconnect : .paused
                (session.summary.clientToServer.capture, session.summary.serverToClient.capture) = (c, c)
            }
            (s.webSockets.sessions[flowID], s.webSockets.lifecycleRevision) = (session, s.webSockets.lifecycleRevision &+ 1)
            s.webSockets.changed(session)
            return token
        }
    }
    public func takeWebSocketScratchReservation(token: WebSocketSessionToken) -> WebSocketReservation? {
        state.withLockUnchecked { s -> WebSocketCharge? in
            guard let session = s.webSockets.session(token) else { return nil }
            defer { session.scratch = nil }
            return session.scratch
        }.map(WebSocketReservation.init)
    }
    public func webSocketRecordingState() -> WebSocketRecordingState { state.withLockUnchecked { WebSocketRecordingState(enabled: $0.webSockets.enabled, epoch: $0.webSockets.epoch, revision: $0.webSockets.recordingRevision) } }
    public func webSocketCaptureStamp(token: WebSocketSessionToken) -> WebSocketCaptureStamp? {
        state.withLockUnchecked { s in
            guard let session = s.webSockets.session(token), session.summary.lifecycle == .open else { return nil }
            guard s.webSockets.ingressSequence < .max else {
                session.summary.lowerBound = true
                return nil
            }
            s.webSockets.ingressSequence += 1
            return WebSocketCaptureStamp(epoch: s.webSockets.epoch, enabled: s.webSockets.enabled, ingressSequence: s.webSockets.ingressSequence)
        }
    }
    public func makeWebSocketAccumulator(token: WebSocketSessionToken, eventID: UInt64, epoch: UInt64, kind: WebSocketPayloadKind) -> WebSocketPayloadAccumulator? {
        guard let charge = webSocketBudget.reserve(category: .metadata, bytes: 512)?.consumeOwner() else { return nil }
        let handle = WebSocketPayloadAccumulator(token: token, eventID: eventID, epoch: epoch, kind: kind, limit: kind == .application ? webSocketLimits.decodedPrefixBytes : webSocketLimits.wirePrefixBytes, budget: webSocketBudget, metadata: charge)
        let ok = state.withLockUnchecked { s in
            guard let session = s.webSockets.session(token), session.content, session.summary.lifecycle == .open,
                  s.webSockets.enabled && epoch == s.webSockets.epoch, session.events[eventID] != nil || eventID > session.highestEventID else { return false }
            return session.register(handle)
        }
        if !ok { handle.forceRevoke() }
        return ok ? handle : nil
    }
    public func setWebSocketRecording(enabled: Bool, revision: UInt64) {
        withWebSocketCleanup(includeInvalid: true) { s, cleanup in
            guard revision > s.webSockets.recordingRevision else { return }
            s.webSockets.recordingRevision = revision
            guard enabled != s.webSockets.enabled else { return }
            s.webSockets.enabled = enabled && s.webSockets.epoch < .max
            if s.webSockets.epoch < .max { s.webSockets.epoch += 1 }
            let now = Date()
            for session in s.webSockets.sessions.values {
                s.webSockets.changed(session)
                if !s.webSockets.enabled { cleanup.revocations += session.accumulators.values.map(\.cell) }
                guard session.summary.lifecycle == .open else { continue }
                for d in WebSocketDirection.allCases {
                    let old = session.summary[d].capture
                    if old == .contentStoppedUntilReconnect || old == .opaquePausedUntilReconnect || old == .metadataOnly { continue }
                    session.summary[d].capture = !s.webSockets.enabled ? (session.summary.handshake.assessment == .opaqueExtension ? .opaquePausedUntilReconnect : .paused) : .resumePendingBoundary
                }
                if !s.webSockets.enabled {
                    s.webSockets.terminateRows(in: session, where: { $0.metadata.completedAt == nil }, livePayloadReason: .payloadUnavailable) { event, rev in
                        cleanup.add(payloads: event.payloads.values)
                        session.payloadBytes -= event.payloadBytes
                        event.payloads.removeAll()
                        (event.metadata.retainedBytes, event.metadata.integrity, event.metadata.revision) = (0, .partialPaused, rev)
                    }
                    if session.summary.pausedIntervals.currentStartedAt == nil { session.summary.recordPausedInterval(start: now, end: nil) }
                } else { session.summary.recordPausedInterval(start: nil, end: now) }
                s.webSockets.changed(session)
            }
            s.webSockets.changed()
        }
    }
    public func registerWebSocketCancellation(token: WebSocketSessionToken, action: @escaping @Sendable () -> Void) -> Bool {
        let ok = state.withLockUnchecked { s in
            guard let session = s.webSockets.session(token), session.content, session.cancellation == nil, session.summary.lifecycle == .open else { return false }
            session.cancellation = action
            return true
        }
        if !ok { action() }
        return ok
    }
    public func publishWebSocket(_ batch: consuming WebSocketEventBatch, token: WebSocketSessionToken, captureEpoch: UInt64) -> StoreAcceptance { publishWebSocket(batch, token: token, captureEpoch: captureEpoch, barrier: nil) }
    enum WebSocketPublicationStage: Sendable { case prepared, accepted }
    func publishWebSocket(_ batch: consuming WebSocketEventBatch, token: WebSocketSessionToken, captureEpoch: UInt64, barrier: (@Sendable (WebSocketPublicationStage) -> Void)?) -> StoreAcceptance {
        let metadata = batch.metadata, stamp = batch.stamp, application = batch.application, wire = batch.wirePayload
        let appCell = Self.cell(of: application), wireCell = Self.cell(of: wire)
        var cleanup = WebSocketCleanup(), accepted = false, invalidated: [WebSocketExportCore] = []
        defer {
            if !accepted { cleanup.revocations += [appCell, wireCell].compactMap { $0 } }
            finishWebSocketCleanup(cleanup, invalidated: invalidated)
        }
        let prelim = state.withLockUnchecked { $0.webSockets.admitContent(token: token, captureEpoch: captureEpoch, stamp: stamp, direction: metadata.direction, expectedIngress: metadata.order.ingressSequence) }
        guard prelim == .accepted else { return prelim }
        let (fc, ov1) = metadata.fragments.count.multipliedReportingOverflow(by: 64), (bc, ov2) = 512.addingReportingOverflow(fc)
        let (count, ov3) = (appCell?.retainedCount ?? 0).addingReportingOverflow(wireCell?.retainedCount ?? 0)
        let (required, ov4) = (appCell?.retainedRequirement ?? 0).addingReportingOverflow(wireCell?.retainedRequirement ?? 0)
        guard !ov1 && !ov2 && !ov3 && !ov4, metadata.id > 0, metadata.fragments.count <= max(0, webSocketLimits.fragmentDescriptors),
              metadata.diagnostics.count <= 8, metadata.diagnostics.allSatisfy(\.bounded), count <= max(0, webSocketLimits.sessionPayloadBytes) else { return .captureBudgetExhausted }
        let metaCost = bc + metadata.diagnostics.reduce(0) { $0 + $1.metadataCost }
        func evictWhile(_ sessionOnly: Bool, incoming: Int = 0, _ needs: () -> Bool) -> Bool {
            while needs() {
                guard evictWebSocketCompleted(token: token, excluding: metadata.id, sessionOnly: sessionOnly, incomingBytes: incoming, epoch: captureEpoch) else { return false }
            }
            return true
        }
        var charge: WebSocketCharge?
        guard evictWhile(true, incoming: count, { !state.withLockUnchecked { s in s.webSockets.session(token).map { roomForWebSocket(s.webSockets, session: $0, id: metadata.id, bytes: count) } ?? false } }),
              evictWhile(false, {
                  charge = webSocketBudget.reserve(category: .metadata, bytes: metaCost)?.consumeOwner()
                  return charge == nil
              }),
              evictWhile(false, { required > max(0, webSocketLimits.retainedBytes) - webSocketBudget.usedBytes(category: .retained) }) else { return .captureBudgetExhausted }
        var payloads: [WebSocketPayloadKind: WebSocketStoredPayload] = [:]
        guard prepareWebSocketPayload(application, kind: .application, token: token, eventID: metadata.id, epoch: captureEpoch, into: &payloads),
              prepareWebSocketPayload(wire, kind: .wirePayload, token: token, eventID: metadata.id, epoch: captureEpoch, into: &payloads) else { return .captureBudgetExhausted }
        barrier?(.prepared)
        let (result, newlyInvalidated) = mutateWebSocketState { s -> StoreAcceptance in
            let admission = s.webSockets.admitContent(token: token, captureEpoch: captureEpoch, stamp: stamp, direction: metadata.direction)
            guard admission == .accepted, let session = s.webSockets.session(token) else { return admission }
            guard roomForWebSocket(s.webSockets, session: session, id: metadata.id, bytes: count) else { return .captureBudgetExhausted }
            if let old = session.events[metadata.id] {
                guard old.epoch == captureEpoch && old.metadata.order == metadata.order && old.metadata.direction == metadata.direction && !old.metadata.isCaptureTerminal else { return .recordingPausedOrEpochChanged }
                session.mark(old.payloads, phase: .retiring)
                cleanup.add(payloads: old.payloads.values)
                cleanup.keepAlive.append(old)
                session.payloadBytes -= old.payloadBytes
            } else if metadata.id <= session.highestEventID { return .revoked }
            else { s.webSockets.retainedEventCount += 1 }
            var row = metadata
            s.webSockets.changed(session)
            (row.revision, row.retainedBytes) = (s.webSockets.revision, UInt64(count))
            session.events[metadata.id] = WebSocketStoredEvent(metadata: row, lastChangeOrdinal: s.webSockets.revision, firstCaptureTerminalOrdinal: row.isCaptureTerminal ? s.webSockets.revision : nil, epoch: captureEpoch, charge: charge!, payloads: payloads)
            (session.highestEventID, session.payloadBytes, session.summary.firstAvailableEventID, session.summary[metadata.direction].capture) = (max(session.highestEventID, metadata.id), session.payloadBytes + count, session.events.firstID, .observing)
            session.mark(payloads, phase: row.completedAt != nil ? .completed : .active)
            s.webSockets.markExportRevocations(cleanup.revocations)
            return .accepted
        }
        (invalidated, accepted) = (newlyInvalidated, result == .accepted)
        if accepted { barrier?(.accepted) }
        return result
    }
    private static func cell(of payload: borrowing WebSocketOwnedPayload?) -> WebSocketPayloadAccumulator? {
        switch payload {
        case .some(let v): v.cell
        case .none: nil
        }
    }
    private func prepareWebSocketPayload(_ payload: consuming WebSocketOwnedPayload?, kind: WebSocketPayloadKind, token: WebSocketSessionToken, eventID: UInt64, epoch: UInt64, into dict: inout [WebSocketPayloadKind: WebSocketStoredPayload]) -> Bool {
        guard let payload else { return true }
        guard payload.kind == kind && payload.cell.token == token && payload.cell.eventID == eventID && payload.cell.epoch == epoch,
              let stored = webSocketBudget.transferToRetained(payload)?.prepared() else { return false }
        dict[kind] = stored
        return true
    }
    private func roomForSession(_ session: WebSocketStoredSession, id: UInt64, bytes: Int) -> Bool {
        let existing = session.events[id]
        return session.events.count <= max(0, webSocketLimits.sessionEvents) - (existing == nil ? 1 : 0) && bytes <= max(0, webSocketLimits.sessionPayloadBytes) - (session.payloadBytes - (existing?.payloadBytes ?? 0))
    }
    private func roomForWebSocket(_ ws: WebSocketStore, session: WebSocketStoredSession, id: UInt64, bytes: Int) -> Bool {
        roomForSession(session, id: id, bytes: bytes) && ws.retainedEventCount <= max(0, webSocketLimits.storeEvents) - (session.events[id] == nil ? 1 : 0)
    }
    private func evictWebSocketCompleted(token: WebSocketSessionToken, excluding: UInt64, sessionOnly: Bool, incomingBytes: Int = 0, epoch: UInt64) -> Bool {
        withWebSocketCleanup { s, cleanup -> Bool in
            guard let target = s.webSockets.session(token), s.webSockets.enabled, s.webSockets.epoch == epoch else { return false }
            let candidates = (sessionOnly && !roomForSession(target, id: excluding, bytes: incomingBytes)) ? [target] : Array(s.webSockets.sessions.values)
            var victim: (WebSocketStoredSession, WebSocketStoredEvent)?, examined: UInt64 = 0
            for session in candidates {
                examined &+= 1
                guard let event = session.events.oldestTerminal(excluding: session === target ? excluding : nil, examined: &examined) else { continue }
                if victim == nil || event.metadata.order < victim!.1.metadata.order { victim = (session, event) }
            }
            s.webSockets.evictionExamined &+= examined
            guard let (session, event) = victim else { return false }
            s.webSockets.invalidateExportRow(event, token: session.token, reason: .evicted)
            session.mark(event.payloads, phase: .retiring)
            session.events[event.metadata.id] = nil
            (session.payloadBytes, s.webSockets.retainedEventCount, session.evictedThrough, session.summary.firstAvailableEventID) =
                (session.payloadBytes - event.payloadBytes, s.webSockets.retainedEventCount - 1, max(session.evictedThrough ?? 0, event.metadata.id), session.events.firstID)
            session.summary.addDroppedEvents(1, direction: event.metadata.direction)
            s.webSockets.changed(session)
            cleanup.add(payloads: event.payloads.values)
            cleanup.keepAlive.append(event)
            return true
        }
    }
    private func mutateWebSocketSession(_ token: WebSocketSessionToken, when ready: (WebSocketStoredSession) -> Bool = { _ in true }, _ body: (inout WebSocketStore, WebSocketStoredSession, inout WebSocketCleanup) -> Bool) {
        withWebSocketCleanup { s, cleanup in
            guard let session = s.webSockets.session(token), ready(session) else { return }
            s.webSockets.changed(session)
            if body(&s.webSockets, session, &cleanup) { s.webSockets.changed(session) }
        }
    }
    public func recordWebSocketState(_ update: WebSocketMetadataOnlyUpdate, token: WebSocketSessionToken) {
        var candidate: WebSocketCharge?
        if case .capture(_, _, let d?) = update {
            guard d.bounded else { return }
            candidate = webSocketBudget.reserve(category: .metadata, bytes: d.metadataCost)?.consumeOwner()
        }
        mutateWebSocketSession(token) { ws, session, cleanup in
            switch update {
            case .capture(let direction, let capture, let diagnostic):
                let cur = session.summary[direction].capture
                guard cur != .contentStoppedUntilReconnect && cur != .opaquePausedUntilReconnect, !capture.admitsContent || (ws.enabled && cur.admitsContent) else { return false }
                session.summary[direction].capture = capture
                if capture == .contentStoppedUntilReconnect || capture == .opaquePausedUntilReconnect { abandonWebSocketRows(session, direction: direction, ws: &ws) }
                if let old = session.diagnosticCharges.removeValue(forKey: direction) { cleanup.keepAlive.append(old) }
                session.summary[direction].diagnostic = nil
                if let candidate { (session.diagnosticCharges[direction], session.summary[direction].diagnostic) = (candidate, diagnostic) }
                else if let diagnostic, session.terminalDiagnosticDirection == nil { (session.terminalDiagnosticDirection, session.summary[direction].diagnostic) = (direction, WebSocketDiagnostic(code: diagnostic.code)) }
            case .observedBytes(let direction, let wire, let app, let lowerBound):
                var dir = session.summary[direction]
                wsSaturatingAdd(&dir.wireBytes, wire, lowerBound: &session.summary.lowerBound)
                wsSaturatingAdd(&dir.applicationBytes, app, lowerBound: &session.summary.lowerBound)
                (session.summary[direction], session.summary.lowerBound) = (dir, session.summary.lowerBound || lowerBound)
            case .pausedInterval(let start, let end): session.summary.recordPausedInterval(start: start, end: end)
            case .droppedEvents(let direction, let count): session.summary.addDroppedEvents(count, direction: direction)
            case .closeCode(let direction, let code): session.summary[direction].closeCode = code
            case .closeFrame(let direction, let code): (session.summary[direction].completedClose, session.summary[direction].closeCode) = (true, code)
            }
            return true
        }
    }
    private func retireObservation(of session: WebSocketStoredSession, invokeCancellation: Bool, into cleanup: inout WebSocketCleanup) {
        session.content = false
        cleanup.revocations += session.accumulators.values.filter { $0.phase != .active }.map(\.cell)
        if let s = session.scratch { cleanup.keepAlive.append(s) }
        session.scratch = nil
        if let action = session.cancellation {
            if invokeCancellation { cleanup.actions.append(action) } else { cleanup.keepAlive.append(action) }
            session.cancellation = nil
        }
    }
    public func releaseWebSocketObservation(token: WebSocketSessionToken) {
        mutateWebSocketSession(token, when: \.content) { ws, session, cleanup in
            retireObservation(of: session, invokeCancellation: false, into: &cleanup)
            for d in WebSocketDirection.allCases {
                abandonWebSocketRows(session, direction: d, ws: &ws)
                if session.summary[d].capture.admitsContent || session.summary[d].capture == .paused { session.summary[d].capture = .contentStoppedUntilReconnect }
            }
            return true
        }
    }
    private func abandonWebSocketRows(_ session: WebSocketStoredSession, direction: WebSocketDirection, ws: inout WebSocketStore) {
        ws.terminateRows(in: session, where: { $0.metadata.direction == direction && !$0.metadata.isCaptureTerminal }) { row, _ in
            row.metadata.captureAbandoned = true
            if row.metadata.integrity == .transportComplete || row.metadata.integrity == .captureTruncated { row.metadata.integrity = .observationStopped }
            row.metadata.revision = row.metadata.revision == .max ? .max : row.metadata.revision + 1
        }
    }
    public func endWebSocket(token: WebSocketSessionToken, transport: WebSocketTransportEnd) {
        mutateWebSocketSession(token, when: { $0.ended.insert(transport.direction).inserted }) { ws, session, cleanup in
            session.summary[transport.direction].capture = .contentStoppedUntilReconnect
            ws.terminateRows(in: session, where: { $0.metadata.direction == transport.direction && !$0.metadata.isCaptureTerminal }) { event, rev in
                (event.metadata.completedAt, event.metadata.monotonicEnd, event.metadata.revision) = (transport.at, transport.monotonic, rev == .max ? .max : rev + 1)
                if event.metadata.integrity != .partialPaused { event.metadata.integrity = .incompleteTransport }
                session.mark(event.payloads, phase: .completed)
            }
            if session.ended.count == 2 {
                let bothClosed = session.summary.clientToServer.completedClose && session.summary.serverToClient.completedClose
                (session.summary.closedAt, session.summary.lifecycle, ws.lifecycleRevision) =
                    (transport.at, bothClosed ? .transportClosed : .transportEndedWithoutClose, ws.lifecycleRevision &+ 1)
                retireObservation(of: session, invokeCancellation: true, into: &cleanup)
            }
            return true
        }
    }
    public func webSocketToken(flowID: Int) -> WebSocketSessionToken? { state.withLock { $0.webSockets.sessions[flowID]?.token } }
    public func webSocketSummary(token: WebSocketSessionToken) -> WebSocketSummary? { state.withLock { $0.webSockets.session(token)?.summary } }
    public func webSocketHARSummary(token: WebSocketSessionToken) -> WebSocketHARSummary? { state.withLock { $0.webSockets.session(token).map { WebSocketHARSummary(token: token, summary: $0.summary, limits: webSocketLimits) } } }
    public func webSocketPage(token: WebSocketSessionToken, after: UInt64?, limit: Int) -> WebSocketPage? { webSocketPage(token: token, cursor: after, limit: limit, descending: false) }
    public func webSocketPage(token: WebSocketSessionToken, before: UInt64?, limit: Int) -> WebSocketPage? { webSocketPage(token: token, cursor: before, limit: limit, descending: true) }
    private func webSocketPage(token: WebSocketSessionToken, cursor: UInt64?, limit: Int, descending: Bool) -> WebSocketPage? {
        let count = max(0, min(limit, min(200, webSocketLimits.pageRows)))
        return state.withLock { s in
            guard let session = s.webSockets.session(token) else { return nil }
            var rows: [WebSocketEventMetadata] = []
            if count > 0 {
                session.events.forEach(cursor: cursor, descending: descending) {
                    rows.append($0.metadata)
                    return rows.count < count
                }
                if descending { rows.reverse() }
            }
            let missing = descending ? (session.evictedThrough.map { e in (rows.first?.id ?? cursor).map { e < $0 } ?? true } ?? false) : (session.evictedThrough.map { cursor == nil || cursor! < $0 } ?? false)
            return WebSocketPage(
                rows: rows, summary: session.summary, generation: s.webSockets.generation, revision: s.webSockets.revision,
                firstAvailableEventID: session.summary.firstAvailableEventID,
                nextCursor: descending ? rows.first?.id : rows.last?.id, missingBeforeCursor: missing)
        }
    }
    public func webSocketPayload(token: WebSocketSessionToken, eventID: UInt64, kind: WebSocketPayloadKind, maxBytes: Int) -> WebSocketPayloadSnapshot? {
        payloadSnapshot(token: token, eventID: eventID, kind: kind, offset: 0, maxBytes: maxBytes, expectedRevision: nil)
    }
    public func webSocketPayloadChunk(
        token: WebSocketSessionToken, eventID: UInt64, kind: WebSocketPayloadKind,
        offset: Int, maxBytes: Int, expectedRevision: UInt64
    ) -> WebSocketPayloadSnapshot? {
        payloadSnapshot(token: token, eventID: eventID, kind: kind, offset: offset, maxBytes: maxBytes, expectedRevision: expectedRevision)
    }
    private func payloadSnapshot(
        token: WebSocketSessionToken, eventID: UInt64, kind: WebSocketPayloadKind,
        offset: Int, maxBytes: Int, expectedRevision: UInt64?
    ) -> WebSocketPayloadSnapshot? {
        let limit = max(0, min(maxBytes, min(262_144, webSocketLimits.readerPayloadBytes)))
        guard offset >= 0 else { return nil }
        return state.withLock { s in
            guard let event = s.webSockets.session(token)?.events[eventID], expectedRevision == nil || event.metadata.revision == expectedRevision,
                  let payload = event.payloads[kind], let copied = payload.cell.copyBytes(offset: offset, maxBytes: limit) else { return nil }
            return WebSocketPayloadSnapshot(
                bytes: copied.bytes, token: token, eventID: eventID, revision: event.metadata.revision,
                totalRetainedBytes: copied.total, offset: offset, complete: payload.complete,
                truncated: payload.truncated, utf8: event.metadata.utf8)
        }
    }
    public func webSocketChanges() -> AsyncStream<WebSocketInvalidation> {
        guard let charge = webSocketBudget.reserve(category: .metadata, bytes: 128)?.consumeOwner() else { return AsyncStream { $0.finish() } }
        return makePeriodicStream(slot: \.webSockets.subscriber, interval: .milliseconds(100), buffering: .bufferingNewest(1), charge: charge, onInstall: { $0.webSockets.lastNotifiedRevision = nil }) { s, id in
            guard s.webSockets.subscriber?.id == id, s.webSockets.lastNotifiedRevision != s.webSockets.revision else { return nil }
            s.webSockets.lastNotifiedRevision = s.webSockets.revision
            return WebSocketInvalidation(generation: s.webSockets.generation, revision: s.webSockets.revision)
        }
    }
}
