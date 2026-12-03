import Foundation
import os

struct WebSocketStore: Sendable {
    var sessions: [Int: WebSocketStoredSession] = [:]
    var generation: UInt64 = 0, epoch: UInt64 = 0, recordingRevision: UInt64 = 0
    var revision: UInt64 = 0, lifecycleRevision: UInt64 = 0, ingressSequence: UInt64 = 0, evictionExamined: UInt64 = 0
    var enabled = true, exportOrdinalsExhausted = false
    var retainedEventCount = 0
    var exportConsumers: [UUID: WebSocketExportCore] = [:]
    var newlyInvalidatedExports: [WebSocketExportCore] = []
    var subscriber: PeriodicSubscriber<WebSocketInvalidation>?
    var lastNotifiedRevision: UInt64?

    func session(_ token: WebSocketSessionToken) -> WebSocketStoredSession? {
        sessions[token.flowID].flatMap { $0.token == token ? $0 : nil }
    }

    func admitContent(
        token: WebSocketSessionToken, captureEpoch: UInt64, stamp: WebSocketCaptureStamp,
        direction: WebSocketDirection, expectedIngress: UInt64? = nil
    ) -> StoreAcceptance {
        guard let session = session(token) else { return .revoked }
        guard enabled && captureEpoch == epoch && stamp.enabled
            && (expectedIngress == nil || (stamp.epoch == captureEpoch && expectedIngress == stamp.ingressSequence)) else {
            return .recordingPausedOrEpochChanged
        }
        return session.content && session.summary.lifecycle == .open && session.summary[direction].capture.admitsContent
            ? .accepted : .captureBudgetExhausted
    }

    mutating func changed(_ session: WebSocketStoredSession? = nil) {
        var overflow = false
        wsSaturatingAdd(&revision, 1, lowerBound: &overflow)
        if revision == .max {
            exportOrdinalsExhausted = true
            for core in exportConsumers.values { invalidateExport(core, .ordinalExhausted) }
        }
        if let session {
            session.summary.revision = revision
            session.summary.lowerBound = session.summary.lowerBound || overflow
        }
    }

    mutating func terminateRows(
        in session: WebSocketStoredSession, where match: (WebSocketStoredEvent) -> Bool,
        livePayloadReason: WebSocketExportReason? = nil, _ edit: (inout WebSocketStoredEvent, UInt64) -> Void
    ) {
        for id in session.events.keys {
            guard var row = session.events[id], match(row) else { continue }
            if let livePayloadReason, row.payloads.values.contains(where: { $0.cell.copyBytes(offset: 0, maxBytes: 0) != nil }) {
                invalidateExportRow(row, token: session.token, reason: livePayloadReason)
            }
            invalidateExportRow(row, token: session.token, reason: .changedAfterCutoff)
            row.lastChangeOrdinal = revision
            if row.firstCaptureTerminalOrdinal == nil { row.firstCaptureTerminalOrdinal = revision }
            edit(&row, revision)
            session.events[id] = row
        }
    }

    mutating func markExportRevocations(_ cells: [WebSocketPayloadAccumulator]) {
        for cell in cells {
            guard let session = session(cell.token), var row = session.events[cell.eventID],
                  row.payloads[cell.kind]?.cell === cell, cell.copyBytes(offset: 0, maxBytes: 0) != nil else { continue }
            let bit: UInt8 = cell.kind == .application ? 1 : 2
            guard row.pendingExportRevocations & bit == 0 else { continue }
            invalidateExportRow(row, token: cell.token, reason: .payloadUnavailable)
            changed(session)
            row.lastChangeOrdinal = revision
            row.pendingExportRevocations |= bit
            session.events[cell.eventID] = row
        }
    }

    func completeExportRevocation(_ cell: WebSocketPayloadAccumulator) {
        guard let session = session(cell.token), var row = session.events[cell.eventID],
              row.payloads[cell.kind]?.cell === cell, cell.copyBytes(offset: 0, maxBytes: 0) == nil else { return }
        row.pendingExportRevocations &= ~(cell.kind == .application ? 1 : 2)
        session.events[cell.eventID] = row
    }

    func exportCutoff(_ token: WebSocketSessionToken) -> WebSocketExportCutoff? {
        guard !exportOrdinalsExhausted, let session = session(token) else { return nil }
        let eligible = session.events.values.reduce(UInt64(0)) { $0 + ($1.metadata.isCaptureTerminal ? 1 : 0) }
        let retained = UInt64(session.events.count)
        return WebSocketExportCutoff(
            token: token, revision: revision, eventID: session.highestEventID,
            retainedAtCutoff: retained, eligibleAtCutoff: eligible, omittedAtCutoff: retained - eligible,
            firstAvailableEventID: session.summary.firstAvailableEventID, priorEvictionObserved: session.evictedThrough != nil)
    }
}

final class WebSocketStoredSession: @unchecked Sendable {
    enum Phase: Sendable { case pending, active, completed, retiring }
    let token: WebSocketSessionToken
    var summary: WebSocketSummary
    let metadata, handshakeCharge, terminalCharge: WebSocketCharge
    var scratch: WebSocketCharge?
    var content: Bool
    var ended: Set<WebSocketDirection> = []
    var events = WebSocketEventLog()
    var accumulators: [ObjectIdentifier: (cell: WebSocketPayloadAccumulator, phase: Phase)] = [:]
    var cancellation: (@Sendable () -> Void)?
    var diagnosticCharges: [WebSocketDirection: WebSocketCharge] = [:]
    var terminalDiagnosticDirection: WebSocketDirection?
    var highestEventID: UInt64 = 0
    var evictedThrough: UInt64?
    var payloadBytes = 0

    init(
        token: WebSocketSessionToken, handshake: WebSocketHandshake, metadata: WebSocketCharge,
        handshakeCharge: WebSocketCharge, terminal: WebSocketCharge, scratch: WebSocketCharge?, content: Bool
    ) {
        self.token = token
        self.summary = WebSocketSummary(handshake: handshake)
        self.metadata = metadata
        self.handshakeCharge = handshakeCharge
        self.terminalCharge = terminal
        self.scratch = scratch
        self.content = content
        if !content {
            summary.clientToServer.capture = .metadataOnly
            summary.serverToClient.capture = .metadataOnly
        }
    }

    func register(_ cell: WebSocketPayloadAccumulator) -> Bool {
        guard !accumulators.values.contains(where: { $0.phase == .pending && $0.cell.eventID == cell.eventID && $0.cell.kind == cell.kind }) else { return false }
        accumulators[ObjectIdentifier(cell)] = (cell, .pending)
        return true
    }
    func mark(_ payloads: [WebSocketPayloadKind: WebSocketStoredPayload], phase: Phase) {
        for p in payloads.values {
            let id = ObjectIdentifier(p.cell)
            if phase == .completed { accumulators.removeValue(forKey: id) }
            else { accumulators[id] = (p.cell, phase) }
        }
    }
    func unregister(_ cell: WebSocketPayloadAccumulator) { accumulators.removeValue(forKey: ObjectIdentifier(cell)) }
    func cancel() {
        accumulators.values.forEach { $0.cell.forceRevoke() }
        events.values.flatMap(\.payloads.values).forEach { $0.cell.forceRevoke() }
        cancellation?()
    }
}

struct WebSocketStoredEvent: Sendable {
    var metadata: WebSocketEventMetadata
    var lastChangeOrdinal: UInt64
    var firstCaptureTerminalOrdinal: UInt64?
    var pendingExportRevocations: UInt8 = 0
    let epoch: UInt64
    var payloads: [WebSocketPayloadKind: WebSocketStoredPayload]
    let charge: WebSocketCharge
    var payloadBytes: Int { payloads.values.reduce(0) { $0 + $1.count } }
    func exportEligible(_ cutoff: WebSocketExportCutoff) -> Bool {
        metadata.id <= cutoff.eventID && metadata.isCaptureTerminal
            && firstCaptureTerminalOrdinal.map { $0 <= cutoff.revision } == true && lastChangeOrdinal <= cutoff.revision
    }
}

struct WebSocketCleanup {
    var revocations: [WebSocketPayloadAccumulator] = []
    var keepAlive: [any Sendable] = []
    var actions: [@Sendable () -> Void] = []
    mutating func add(event: WebSocketStoredEvent) {
        revocations += event.payloads.values.map(\.cell)
        keepAlive.append(event)
    }
    mutating func add(payloads: some Sequence<WebSocketStoredPayload>) {
        for p in payloads {
            revocations.append(p.cell)
            keepAlive.append(p)
        }
    }
    func run() {
        revocations.forEach { $0.forceRevoke() }
        actions.forEach { $0() }
    }
}

extension WebSocketHandshake {
    func reservation(in budget: WebSocketMemoryBudget) -> WebSocketReservation? {
        guard diagnostics.count <= 8 && diagnostics.allSatisfy(\.bounded) else { return nil }
        let extra = [requestURI, selectedProtocol].compactMap { $0 } + offeredProtocols + offeredExtensions + selectedExtensions
            + diagnostics.flatMap { [$0.code] + ($0.detail.map { [$0] } ?? []) }
        var bytes = 0
        for s in [requestMethod, version, assessment.rawValue] + extra + (requestHeaders + responseHeaders).flatMap({ [$0.name, $0.value] }) {
            let (sum, ov) = bytes.addingReportingOverflow(s.utf8.count)
            if ov { return nil }
            bytes = sum
        }
        let (fields, ov) = requestHeaders.count.addingReportingOverflow(responseHeaders.count)
        return ov ? nil : budget.reserveHandshakeMetadata(
            headCount: 2, headerFieldCount: fields, scalarStringCount: 3 + extra.count, containerCount: 6, utf8Bytes: bytes)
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

struct WebSocketExportCutoff: Sendable, Equatable {
    let token: WebSocketSessionToken
    let revision, eventID, retainedAtCutoff, eligibleAtCutoff, omittedAtCutoff: UInt64
    let firstAvailableEventID: UInt64?
    let priorEvictionObserved: Bool
}

enum WebSocketExportQualification: String, Sendable { case eligible, activeAtCutoff, changedAfterCutoff }

struct WebSocketExportRow: Sendable {
    let metadata: WebSocketEventMetadata
    let changeOrdinal: UInt64
    let payloads: [WebSocketPayloadKind: (id: ObjectIdentifier, available: Bool)]
    private let eventCharge, pageCharge: WebSocketCharge
    var id: UInt64 { metadata.id }
    let qualification: WebSocketExportQualification

    init(_ row: WebSocketStoredEvent, cutoff: WebSocketExportCutoff, pageCharge: WebSocketCharge) {
        metadata = row.metadata
        changeOrdinal = row.lastChangeOrdinal
        eventCharge = row.charge
        self.pageCharge = pageCharge
        let q: WebSocketExportQualification = (row.firstCaptureTerminalOrdinal == nil || row.firstCaptureTerminalOrdinal! > cutoff.revision)
            ? .activeAtCutoff : (row.lastChangeOrdinal > cutoff.revision ? .changedAfterCutoff : .eligible)
        qualification = q
        payloads = Dictionary(uniqueKeysWithValues: WebSocketPayloadKind.allCases.compactMap { kind in
            guard let p = row.payloads[kind] else { return nil }
            let bit: UInt8 = kind == .application ? 1 : 2
            let avail = q == .eligible && row.pendingExportRevocations & bit == 0 && p.cell.copyBytes(offset: 0, maxBytes: 0) != nil
            return (kind, (ObjectIdentifier(p.cell), avail))
        })
    }
}

extension FlowStore {
    private func finishWebSocketCleanup(_ cleanup: WebSocketCleanup, invalidated: [WebSocketExportCore], includeInvalid: Bool = false) {
        drainWebSocketExports(invalidated, includeInvalid: includeInvalid)
        let cells = cleanup.revocations
        cleanup.run()
        state.withLockUnchecked { state in
            for cell in cells {
                state.webSockets.completeExportRevocation(cell)
                state.webSockets.session(cell.token)?.unregister(cell)
            }
        }
    }

    public func beginWebSocket(flowID: Int, handshake: WebSocketHandshake, contentAllowed: Bool = true) -> WebSocketSessionToken? {
        guard let hc = handshake.reservation(in: webSocketBudget)?.consumeOwner(),
              let mc = webSocketBudget.reserve(category: .metadata, bytes: 2048)?.consumeOwner(),
              let tc = webSocketBudget.reserve(category: .metadata, bytes: 512)?.consumeOwner() else { return nil }
        let cap = max(0, webSocketLimits.observingSessions)
        let wantContent = state.withLockUnchecked { contentAllowed && $0.webSockets.sessions.values.filter(\.content).count < cap }
        let scratch = wantContent ? webSocketBudget.reserve(category: .working, bytes: 32_768)?.consumeOwner() : nil
        let (token, invalidated) = mutateWebSocketState { state -> WebSocketSessionToken? in
            guard state.flows[flowID] != nil && state.webSockets.sessions[flowID] == nil else { return nil }
            let content = wantContent && scratch != nil && state.webSockets.sessions.values.filter(\.content).count < cap
            let token = WebSocketSessionToken(flowID: flowID, sessionID: UUID(), generation: state.webSockets.generation)
            let session = WebSocketStoredSession(token: token, handshake: handshake, metadata: mc, handshakeCharge: hc, terminal: tc, scratch: content ? scratch : nil, content: content)
            if content && !state.webSockets.enabled {
                let c: WebSocketCaptureState = handshake.assessment == .opaqueExtension ? .opaquePausedUntilReconnect : .paused
                session.summary.clientToServer.capture = c
                session.summary.serverToClient.capture = c
            }
            state.webSockets.sessions[flowID] = session
            state.webSockets.changed(session)
            state.webSockets.lifecycleRevision &+= 1
            return token
        }
        drainWebSocketExports(invalidated)
        return token
    }

    public func takeWebSocketScratchReservation(token: WebSocketSessionToken) -> WebSocketReservation? {
        state.withLockUnchecked { state -> WebSocketCharge? in
            guard let s = state.webSockets.session(token) else { return nil }
            defer { s.scratch = nil }
            return s.scratch
        }.map(WebSocketReservation.init)
    }

    public func webSocketRecordingState() -> WebSocketRecordingState {
        state.withLockUnchecked { WebSocketRecordingState(enabled: $0.webSockets.enabled, epoch: $0.webSockets.epoch, revision: $0.webSockets.recordingRevision) }
    }

    public func webSocketCaptureStamp(token: WebSocketSessionToken) -> WebSocketCaptureStamp? {
        state.withLockUnchecked { state in
            guard let s = state.webSockets.session(token), s.summary.lifecycle == .open else { return nil }
            guard state.webSockets.ingressSequence < .max else {
                s.summary.lowerBound = true
                return nil
            }
            state.webSockets.ingressSequence += 1
            return WebSocketCaptureStamp(epoch: state.webSockets.epoch, enabled: state.webSockets.enabled, ingressSequence: state.webSockets.ingressSequence)
        }
    }

    public func makeWebSocketAccumulator(
        token: WebSocketSessionToken, eventID: UInt64, epoch: UInt64, kind: WebSocketPayloadKind
    ) -> WebSocketPayloadAccumulator? {
        guard let charge = webSocketBudget.reserve(category: .metadata, bytes: 512)?.consumeOwner() else { return nil }
        let handle = WebSocketPayloadAccumulator(
            token: token, eventID: eventID, epoch: epoch, kind: kind,
            limit: kind == .application ? webSocketLimits.decodedPrefixBytes : webSocketLimits.wirePrefixBytes,
            budget: webSocketBudget, metadata: charge)
        let ok = state.withLockUnchecked { state in
            guard let s = state.webSockets.session(token), s.content, s.summary.lifecycle == .open,
                  state.webSockets.enabled && epoch == state.webSockets.epoch,
                  s.events[eventID] != nil || eventID > s.highestEventID else { return false }
            return s.register(handle)
        }
        if !ok { handle.forceRevoke() }
        return ok ? handle : nil
    }

    public func setWebSocketRecording(enabled: Bool, revision: UInt64) {
        var cleanup = WebSocketCleanup()
        let ((), invalidated) = mutateWebSocketState { state -> Void in
            guard revision > state.webSockets.recordingRevision else { return }
            state.webSockets.recordingRevision = revision
            guard enabled != state.webSockets.enabled else { return }
            state.webSockets.enabled = enabled && state.webSockets.epoch < .max
            if state.webSockets.epoch < .max { state.webSockets.epoch += 1 }
            let now = Date()
            for session in state.webSockets.sessions.values {
                state.webSockets.changed(session)
                if !state.webSockets.enabled { cleanup.revocations += session.accumulators.values.map(\.cell) }
                guard session.summary.lifecycle == .open else { continue }
                for d in WebSocketDirection.allCases {
                    let old = session.summary[d].capture
                    if old == .contentStoppedUntilReconnect || old == .opaquePausedUntilReconnect || old == .metadataOnly { continue }
                    session.summary[d].capture = !state.webSockets.enabled
                        ? (session.summary.handshake.assessment == .opaqueExtension ? .opaquePausedUntilReconnect : .paused) : .resumePendingBoundary
                }
                if !state.webSockets.enabled {
                    state.webSockets.terminateRows(in: session, where: { $0.metadata.completedAt == nil }, livePayloadReason: .payloadUnavailable) { event, rev in
                        cleanup.add(payloads: event.payloads.values)
                        session.payloadBytes -= event.payloadBytes
                        event.payloads.removeAll()
                        event.metadata.retainedBytes = 0
                        event.metadata.integrity = .partialPaused
                        event.metadata.revision = rev
                    }
                    if session.summary.pausedIntervals.currentStartedAt == nil {
                        session.summary.pausedIntervals.currentStartedAt = now
                        session.summary.pausedIntervals.firstStartedAt = session.summary.pausedIntervals.firstStartedAt ?? now
                        session.summary.addPausedIntervalCount()
                    }
                } else {
                    session.summary.pausedIntervals.currentStartedAt = nil
                    session.summary.pausedIntervals.lastEndedAt = now
                }
                state.webSockets.changed(session)
            }
            state.webSockets.changed()
            state.webSockets.markExportRevocations(cleanup.revocations)
        }
        finishWebSocketCleanup(cleanup, invalidated: invalidated, includeInvalid: true)
    }

    public func registerWebSocketCancellation(token: WebSocketSessionToken, action: @escaping @Sendable () -> Void) -> Bool {
        let accepted = state.withLockUnchecked { state in
            guard let s = state.webSockets.session(token), s.content, s.cancellation == nil, s.summary.lifecycle == .open else { return false }
            s.cancellation = action
            return true
        }
        if !accepted { action() }
        return accepted
    }

    public func publishWebSocket(_ batch: consuming WebSocketEventBatch, token: WebSocketSessionToken, captureEpoch: UInt64) -> StoreAcceptance {
        publishWebSocket(batch, token: token, captureEpoch: captureEpoch, barrier: nil)
    }

    enum WebSocketPublicationStage: Sendable { case prepared, accepted }

    func publishWebSocket(
        _ batch: consuming WebSocketEventBatch, token: WebSocketSessionToken, captureEpoch: UInt64,
        barrier: (@Sendable (WebSocketPublicationStage) -> Void)?
    ) -> StoreAcceptance {
        let metadata = batch.metadata, stamp = batch.stamp, application = batch.application, wire = batch.wirePayload
        let appCell = Self.cell(of: application), wireCell = Self.cell(of: wire)
        var cleanup = WebSocketCleanup(), accepted = false, invalidated: [WebSocketExportCore] = []
        defer {
            if !accepted { cleanup.revocations += [appCell, wireCell].compactMap { $0 } }
            finishWebSocketCleanup(cleanup, invalidated: invalidated)
        }
        let preliminary = state.withLockUnchecked {
            $0.webSockets.admitContent(token: token, captureEpoch: captureEpoch, stamp: stamp, direction: metadata.direction, expectedIngress: metadata.order.ingressSequence)
        }
        guard preliminary == .accepted else { return preliminary }
        let (fc, ov1) = metadata.fragments.count.multipliedReportingOverflow(by: 64)
        let (bc, ov2) = 512.addingReportingOverflow(fc)
        let (count, ov3) = (appCell?.retainedCount ?? 0).addingReportingOverflow(wireCell?.retainedCount ?? 0)
        let (required, ov4) = (appCell?.retainedRequirement ?? 0).addingReportingOverflow(wireCell?.retainedRequirement ?? 0)
        guard !ov1 && !ov2 && !ov3 && !ov4, metadata.id > 0, metadata.fragments.count <= max(0, webSocketLimits.fragmentDescriptors),
              metadata.diagnostics.count <= 8, metadata.diagnostics.allSatisfy(\.bounded),
              count <= max(0, webSocketLimits.sessionPayloadBytes) else { return .captureBudgetExhausted }
        let metadataCost = bc + metadata.diagnostics.reduce(0) { $0 + $1.metadataCost }
        func evictWhile(_ sessionOnly: Bool, incoming: Int = 0, _ needs: () -> Bool) -> Bool {
            while needs() {
                guard evictWebSocketCompleted(token: token, excluding: metadata.id, sessionOnly: sessionOnly, incomingBytes: incoming, epoch: captureEpoch) else { return false }
            }
            return true
        }
        var charge: WebSocketCharge?
        guard evictWhile(true, incoming: count, {
            !state.withLockUnchecked { s in s.webSockets.session(token).map { roomForWebSocket(s.webSockets, session: $0, id: metadata.id, bytes: count) } ?? false }
        }), evictWhile(false, {
            if let c = webSocketBudget.reserve(category: .metadata, bytes: metadataCost)?.consumeOwner() {
                charge = c
                return false
            }
            return true
        }), evictWhile(false, { required > max(0, webSocketLimits.retainedBytes) - webSocketBudget.usedBytes(category: .retained) }) else {
            return .captureBudgetExhausted
        }
        let prepApp = prepareWebSocketPayload(application, kind: .application, token: token, eventID: metadata.id, epoch: captureEpoch)
        let prepWire = prepareWebSocketPayload(wire, kind: .wirePayload, token: token, eventID: metadata.id, epoch: captureEpoch)
        guard prepApp.valid && prepWire.valid else { return .captureBudgetExhausted }
        var payloads: [WebSocketPayloadKind: WebSocketStoredPayload] = [:]
        if let v = prepApp.payload { payloads[.application] = v }
        if let v = prepWire.payload { payloads[.wirePayload] = v }
        barrier?(.prepared)
        let (result, newlyInvalidated) = mutateWebSocketState { state -> StoreAcceptance in
            let admission = state.webSockets.admitContent(token: token, captureEpoch: captureEpoch, stamp: stamp, direction: metadata.direction)
            guard admission == .accepted, let session = state.webSockets.session(token) else { return admission }
            guard roomForWebSocket(state.webSockets, session: session, id: metadata.id, bytes: count) else { return .captureBudgetExhausted }
            if let old = session.events[metadata.id] {
                guard old.epoch == captureEpoch && old.metadata.order == metadata.order && old.metadata.direction == metadata.direction,
                      !old.metadata.isCaptureTerminal else { return .recordingPausedOrEpochChanged }
                session.mark(old.payloads, phase: .retiring)
                cleanup.add(event: old)
                session.payloadBytes -= old.payloadBytes
            } else if metadata.id <= session.highestEventID { return .revoked }
            else { state.webSockets.retainedEventCount += 1 }
            var row = metadata
            state.webSockets.changed(session)
            row.revision = state.webSockets.revision
            row.retainedBytes = UInt64(count)
            session.events[metadata.id] = WebSocketStoredEvent(
                metadata: row, lastChangeOrdinal: state.webSockets.revision,
                firstCaptureTerminalOrdinal: row.isCaptureTerminal ? state.webSockets.revision : nil,
                epoch: captureEpoch, payloads: payloads, charge: charge!)
            session.highestEventID = max(session.highestEventID, metadata.id)
            session.payloadBytes += count
            session.summary.firstAvailableEventID = session.events.firstID
            session.summary[metadata.direction].capture = .observing
            session.mark(payloads, phase: row.completedAt != nil ? .completed : .active)
            state.webSockets.markExportRevocations(cleanup.revocations)
            return .accepted
        }
        invalidated = newlyInvalidated
        accepted = result == .accepted
        if accepted { barrier?(.accepted) }
        return result
    }

    private static func cell(of payload: borrowing WebSocketOwnedPayload?) -> WebSocketPayloadAccumulator? {
        switch payload {
        case .some(let value): value.cell
        case .none: nil
        }
    }
    private func prepareWebSocketPayload(
        _ payload: consuming WebSocketOwnedPayload?, kind: WebSocketPayloadKind, token: WebSocketSessionToken, eventID: UInt64, epoch: UInt64
    ) -> (valid: Bool, payload: WebSocketStoredPayload?) {
        guard let payload else { return (true, nil) }
        guard payload.kind == kind && payload.cell.token == token && payload.cell.eventID == eventID && payload.cell.epoch == epoch,
              let stored = webSocketBudget.transferToRetained(payload)?.prepared() else { return (false, nil) }
        return (true, stored)
    }
    private func roomForWebSocket(_ ws: WebSocketStore, session: WebSocketStoredSession, id: UInt64, bytes: Int) -> Bool {
        let existing = session.events[id], add = existing == nil ? 1 : 0
        return session.events.count <= max(0, webSocketLimits.sessionEvents) - add
            && ws.retainedEventCount <= max(0, webSocketLimits.storeEvents) - add
            && bytes <= max(0, webSocketLimits.sessionPayloadBytes) - (session.payloadBytes - (existing?.payloadBytes ?? 0))
    }

    private func evictWebSocketCompleted(
        token: WebSocketSessionToken, excluding: UInt64, sessionOnly: Bool, incomingBytes: Int = 0, epoch: UInt64
    ) -> Bool {
        let (removed, invalidated) = mutateWebSocketState { state -> WebSocketStoredEvent? in
            guard let target = state.webSockets.session(token), state.webSockets.enabled, state.webSockets.epoch == epoch else { return nil }
            let existing = target.events[excluding]
            let local = target.events.count > max(0, webSocketLimits.sessionEvents) - (existing == nil ? 1 : 0)
                || incomingBytes > max(0, webSocketLimits.sessionPayloadBytes) - (target.payloadBytes - (existing?.payloadBytes ?? 0))
            var candidate: (WebSocketStoredSession, WebSocketStoredEvent)?, examined: UInt64 = 0
            for session in (sessionOnly && local ? [target] : Array(state.webSockets.sessions.values)) {
                examined &+= 1
                guard let event = session.events.oldestTerminal(excluding: session === target ? excluding : nil, examined: &examined) else { continue }
                if candidate == nil || event.metadata.order < candidate!.1.metadata.order { candidate = (session, event) }
            }
            state.webSockets.evictionExamined &+= examined
            guard let (session, event) = candidate else { return nil }
            state.webSockets.invalidateExportRow(event, token: session.token, reason: .evicted)
            session.mark(event.payloads, phase: .retiring)
            session.events[event.metadata.id] = nil
            session.payloadBytes -= event.payloadBytes
            state.webSockets.retainedEventCount -= 1
            session.evictedThrough = max(session.evictedThrough ?? 0, event.metadata.id)
            session.summary.addDroppedEvents(1, direction: event.metadata.direction)
            session.summary.firstAvailableEventID = session.events.firstID
            state.webSockets.changed(session)
            return event
        }
        if let removed {
            var cleanup = WebSocketCleanup()
            cleanup.add(event: removed)
            finishWebSocketCleanup(cleanup, invalidated: invalidated)
        }
        return removed != nil
    }

    public func recordWebSocketState(_ update: WebSocketMetadataOnlyUpdate, token: WebSocketSessionToken) {
        var candidate: WebSocketCharge?
        if case .capture(_, _, let d?) = update {
            guard d.bounded else { return }
            candidate = webSocketBudget.reserve(category: .metadata, bytes: d.metadataCost)?.consumeOwner()
        }
        var cleanup = WebSocketCleanup()
        let ((), invalidated) = mutateWebSocketState { state -> Void in
            guard let session = state.webSockets.session(token) else { return }
            state.webSockets.changed(session)
            switch update {
            case .capture(let direction, let capture, let diagnostic):
                let current = session.summary[direction].capture
                if current == .contentStoppedUntilReconnect || current == .opaquePausedUntilReconnect { return }
                if capture.admitsContent && (!state.webSockets.enabled || !current.admitsContent) { return }
                session.summary[direction].capture = capture
                if capture == .contentStoppedUntilReconnect || capture == .opaquePausedUntilReconnect {
                    abandonWebSocketRows(session, direction: direction, ws: &state.webSockets)
                }
                if let old = session.diagnosticCharges.removeValue(forKey: direction) { cleanup.keepAlive.append(old) }
                session.summary[direction].diagnostic = nil
                if let candidate {
                    session.diagnosticCharges[direction] = candidate
                    session.summary[direction].diagnostic = diagnostic
                } else if let diagnostic, session.terminalDiagnosticDirection == nil {
                    session.terminalDiagnosticDirection = direction
                    session.summary[direction].diagnostic = WebSocketDiagnostic(code: diagnostic.code)
                }
            case .observedBytes(let direction, let wire, let application, let lowerBound):
                var dir = session.summary[direction]
                wsSaturatingAdd(&dir.wireBytes, wire, lowerBound: &session.summary.lowerBound)
                wsSaturatingAdd(&dir.applicationBytes, application, lowerBound: &session.summary.lowerBound)
                session.summary[direction] = dir
                session.summary.lowerBound = session.summary.lowerBound || lowerBound
            case .pausedInterval(let start, let end):
                if session.summary.pausedIntervals.currentStartedAt == nil && end == nil { session.summary.addPausedIntervalCount() }
                session.summary.pausedIntervals.firstStartedAt = session.summary.pausedIntervals.firstStartedAt ?? start
                session.summary.pausedIntervals.currentStartedAt = end == nil ? start : nil
                session.summary.pausedIntervals.lastEndedAt = end ?? session.summary.pausedIntervals.lastEndedAt
            case .droppedEvents(let direction, let count): session.summary.addDroppedEvents(count, direction: direction)
            case .closeCode(let direction, let code): session.summary[direction].closeCode = code
            case .closeFrame(let direction, let code):
                session.summary[direction].completedClose = true
                session.summary[direction].closeCode = code
            }
            state.webSockets.changed(session)
            state.webSockets.markExportRevocations(cleanup.revocations)
        }
        finishWebSocketCleanup(cleanup, invalidated: invalidated)
    }

    private func retireObservation(of session: WebSocketStoredSession, invokeCancellation: Bool, into cleanup: inout WebSocketCleanup) {
        session.content = false
        cleanup.revocations += session.accumulators.values.filter { $0.phase != .active }.map(\.cell)
        if let s = session.scratch {
            cleanup.keepAlive.append(s)
            session.scratch = nil
        }
        if let action = session.cancellation {
            session.cancellation = nil
            if invokeCancellation { cleanup.actions.append(action) } else { cleanup.keepAlive.append(action) }
        }
    }

    public func releaseWebSocketObservation(token: WebSocketSessionToken) {
        var cleanup = WebSocketCleanup()
        let ((), invalidated) = mutateWebSocketState { state -> Void in
            guard let session = state.webSockets.session(token), session.content else { return }
            state.webSockets.changed(session)
            retireObservation(of: session, invokeCancellation: false, into: &cleanup)
            for d in WebSocketDirection.allCases {
                abandonWebSocketRows(session, direction: d, ws: &state.webSockets)
                if session.summary[d].capture.admitsContent || session.summary[d].capture == .paused {
                    session.summary[d].capture = .contentStoppedUntilReconnect
                }
            }
            state.webSockets.changed(session)
            state.webSockets.markExportRevocations(cleanup.revocations)
        }
        finishWebSocketCleanup(cleanup, invalidated: invalidated)
    }

    private func abandonWebSocketRows(_ session: WebSocketStoredSession, direction: WebSocketDirection, ws: inout WebSocketStore) {
        ws.terminateRows(in: session, where: { $0.metadata.direction == direction && !$0.metadata.isCaptureTerminal }) { row, _ in
            row.metadata.captureAbandoned = true
            if row.metadata.integrity == .transportComplete || row.metadata.integrity == .captureTruncated {
                row.metadata.integrity = .observationStopped
            }
            row.metadata.revision = row.metadata.revision == .max ? .max : row.metadata.revision + 1
        }
    }

    public func endWebSocket(token: WebSocketSessionToken, transport: WebSocketTransportEnd) {
        var cleanup = WebSocketCleanup()
        let ((), invalidated) = mutateWebSocketState { state -> Void in
            guard let session = state.webSockets.session(token), session.ended.insert(transport.direction).inserted else { return }
            state.webSockets.changed(session)
            session.summary[transport.direction].capture = .contentStoppedUntilReconnect
            state.webSockets.terminateRows(in: session, where: { $0.metadata.direction == transport.direction && !$0.metadata.isCaptureTerminal }) { event, rev in
                event.metadata.completedAt = transport.at
                event.metadata.monotonicEnd = transport.monotonic
                if event.metadata.integrity != .partialPaused { event.metadata.integrity = .incompleteTransport }
                event.metadata.revision = rev == .max ? .max : rev + 1
                session.mark(event.payloads, phase: .completed)
            }
            if session.ended.count == 2 {
                session.summary.closedAt = transport.at
                session.summary.lifecycle = session.summary.clientToServer.completedClose && session.summary.serverToClient.completedClose
                    ? .transportClosed : .transportEndedWithoutClose
                state.webSockets.lifecycleRevision &+= 1
                retireObservation(of: session, invokeCancellation: true, into: &cleanup)
            }
            state.webSockets.changed(session)
            state.webSockets.markExportRevocations(cleanup.revocations)
        }
        finishWebSocketCleanup(cleanup, invalidated: invalidated)
    }

    public func webSocketToken(flowID: Int) -> WebSocketSessionToken? { state.withLock { $0.webSockets.sessions[flowID]?.token } }
    public func webSocketSummary(token: WebSocketSessionToken) -> WebSocketSummary? { state.withLock { $0.webSockets.session(token)?.summary } }
    public func webSocketIsCurrent(token: WebSocketSessionToken, revision: UInt64) -> Bool {
        state.withLock { $0.webSockets.session(token) != nil && $0.webSockets.revision == revision }
    }
    public func webSocketPage(token: WebSocketSessionToken, after: UInt64?, limit: Int) -> WebSocketPage? {
        webSocketPage(token: token, cursor: after, limit: limit, descending: false)
    }
    public func webSocketPage(token: WebSocketSessionToken, before: UInt64?, limit: Int) -> WebSocketPage? {
        webSocketPage(token: token, cursor: before, limit: limit, descending: true)
    }

    private func webSocketPage(token: WebSocketSessionToken, cursor: UInt64?, limit: Int, descending: Bool) -> WebSocketPage? {
        let count = max(0, min(limit, min(200, webSocketLimits.pageRows)))
        return state.withLock { state in
            guard let session = state.webSockets.session(token) else { return nil }
            var rows: [WebSocketEventMetadata] = []
            if count > 0 {
                let collect: (WebSocketStoredEvent) -> Bool = {
                    rows.append($0.metadata)
                    return rows.count < count
                }
                if descending {
                    session.events.forEachDescending(before: cursor, collect)
                    rows.reverse()
                } else {
                    session.events.forEachAscending(after: cursor, collect)
                }
            }
            let missing = descending
                ? (session.evictedThrough.map { e in (rows.first?.id ?? cursor).map { e < $0 } ?? true } ?? false)
                : (session.evictedThrough.map { cursor == nil || cursor! < $0 } ?? false)
            return WebSocketPage(
                rows: rows, summary: session.summary, generation: state.webSockets.generation,
                revision: state.webSockets.revision, firstAvailableEventID: session.summary.firstAvailableEventID,
                nextCursor: descending ? rows.first?.id : rows.last?.id, missingBeforeCursor: missing)
        }
    }

    public func webSocketPayload(token: WebSocketSessionToken, eventID: UInt64, kind: WebSocketPayloadKind, maxBytes: Int) -> WebSocketPayloadSnapshot? {
        payloadSnapshot(token: token, eventID: eventID, kind: kind, offset: 0, maxBytes: maxBytes, expectedRevision: nil)
    }
    public func webSocketPayloadChunk(
        token: WebSocketSessionToken, eventID: UInt64, kind: WebSocketPayloadKind, offset: Int, maxBytes: Int, expectedRevision: UInt64
    ) -> WebSocketPayloadSnapshot? {
        payloadSnapshot(token: token, eventID: eventID, kind: kind, offset: offset, maxBytes: maxBytes, expectedRevision: expectedRevision)
    }
    private func payloadSnapshot(
        token: WebSocketSessionToken, eventID: UInt64, kind: WebSocketPayloadKind, offset: Int, maxBytes: Int, expectedRevision: UInt64?
    ) -> WebSocketPayloadSnapshot? {
        let limit = max(0, min(maxBytes, min(262_144, webSocketLimits.readerPayloadBytes)))
        guard offset >= 0 else { return nil }
        return state.withLock { state in
            guard let event = state.webSockets.session(token)?.events[eventID],
                  expectedRevision == nil || event.metadata.revision == expectedRevision,
                  let payload = event.payloads[kind], let copied = payload.cell.copyBytes(offset: offset, maxBytes: limit) else { return nil }
            return WebSocketPayloadSnapshot(
                bytes: copied.bytes, token: token, eventID: eventID, revision: event.metadata.revision,
                totalRetainedBytes: copied.total, offset: offset, complete: payload.complete, truncated: payload.truncated, utf8: event.metadata.utf8)
        }
    }

    public func webSocketChanges() -> AsyncStream<WebSocketInvalidation> {
        guard let charge = webSocketBudget.reserve(category: .metadata, bytes: 128)?.consumeOwner() else {
            return AsyncStream { $0.finish() }
        }
        return makePeriodicStream(
            slot: \.webSockets.subscriber, interval: .milliseconds(100), buffering: .bufferingNewest(1),
            charge: charge, onInstall: { $0.webSockets.lastNotifiedRevision = nil }
        ) { state, id in
            guard state.webSockets.subscriber?.id == id, state.webSockets.lastNotifiedRevision != state.webSockets.revision else { return nil }
            state.webSockets.lastNotifiedRevision = state.webSockets.revision
            return WebSocketInvalidation(generation: state.webSockets.generation, revision: state.webSockets.revision)
        }
    }

    func webSocketExportPage(cutoff: WebSocketExportCutoff, after: UInt64?, limit: Int) -> (rows: [WebSocketExportRow], nextCursor: UInt64?, finished: Bool)? {
        let count = max(0, min(limit, min(200, webSocketLimits.pageRows)))
        guard count > 0, let charge = webSocketBudget.reserve(category: .metadata, bytes: count * 128)?.consumeOwner() else { return nil }
        return state.withLock { state in
            guard !state.webSockets.exportOrdinalsExhausted, let session = state.webSockets.session(cutoff.token) else { return nil }
            var rows: [WebSocketExportRow] = [], examined = 0
            session.events.forEachAscending(after: after) { row in
                guard row.metadata.id <= cutoff.eventID else { return false }
                examined += 1
                if rows.count < count { rows.append(WebSocketExportRow(row, cutoff: cutoff, pageCharge: charge)) }
                return examined <= count
            }
            return (rows, rows.last?.id, examined <= count)
        }
    }
}
