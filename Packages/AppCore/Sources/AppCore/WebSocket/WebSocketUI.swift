import FlowStore
import Foundation
import Observation
import Viewers

@MainActor @Observable public final class WebSocketViewModel {
    public let token: WebSocketSessionToken
    public let store: FlowStore
    public private(set) var page: [WebSocketEventMetadata] = []
    public private(set) var summary: WebSocketSummary?
    public private(set) var selectedID: UInt64?
    public private(set) var prepared: WebSocketPreparedPayload?
    public private(set) var unavailable = false
    public private(set) var pending = false
    public var autoFollow = true {
        didSet {
            guard oldValue && !autoFollow else { return }
            loadSerial &+= 1
            pageTask?.cancel()
            if followScanInFlight {
                followScanInFlight = false
                let anchor = pageStart
                Task { [weak self] in await self?.load(after: anchor) }
            }
        }
    }
    public private(set) var generation: UInt64 = 0
    public private(set) var revision: UInt64 = 0
    public private(set) var nextCursor: UInt64?
    public private(set) var directions: Set<WebSocketDirection> = [.clientToServer, .serverToClient]
    public private(set) var kinds: Set<WebSocketEventKind> = [.text, .binary, .ping, .pong, .close, .opaqueFrame, .diagnostic]
    public private(set) var payloadKind: WebSocketPayloadKind = .application
    public private(set) var attemptBinaryUTF8 = false
    public var selectedEvent: WebSocketEventMetadata? { page.first { $0.id == selectedID } }
    public var isCancelled: Bool { cancelled }
    @ObservationIgnored var beforePreparation: (@Sendable () async -> Void)?
    @ObservationIgnored var beforeFollowYield: (@Sendable () async -> Void)?
    @ObservationIgnored private(set) var performedLoads = 0
    @ObservationIgnored private var followScanInFlight = false
    @ObservationIgnored private var updatesTask: Task<Void, Never>?
    @ObservationIgnored private var pageTask: Task<Void, Never>?
    @ObservationIgnored private var preparationTask: Task<Void, Never>?
    @ObservationIgnored private var loadSerial: UInt64 = 0
    @ObservationIgnored private var selectionSerial: UInt64 = 0
    @ObservationIgnored private var pageStart: UInt64?
    @ObservationIgnored private var cancelled = false
    public init(store: FlowStore, hub: WebSocketInvalidationHub, token: WebSocketSessionToken) {
        (self.store, self.token) = (store, token)
        let updates = hub.updates()
        updatesTask = Task { [weak self] in
            for await update in updates {
                guard !Task.isCancelled, let self else { break }
                if !self.isCurrent(update) { await self.load(after: self.autoFollow ? nil : self.pageStart) }
            }
        }
    }
    public func load(after: UInt64?) async {
        guard !cancelled else { return }
        if !autoFollow { pageStart = after }
        loadSerial &+= 1
        var serial = loadSerial
        pageTask?.cancel()
        let requested = serial
        pageTask = Task { [weak self] in await self?.performLoad(after: after, serial: requested) }
        await pageTask?.value
        while !cancelled && serial != loadSerial {
            serial = loadSerial
            await pageTask?.value
        }
    }
    private func isCurrent(_ update: WebSocketInvalidation) -> Bool {
        guard performedLoads > 0, update.generation == generation else { return false }
        let current = store.webSocketSummary(token: token)
        return current?.revision == summary?.revision && (current == nil) == (summary == nil)
    }
    private func performLoad(after: UInt64?, serial: UInt64) async {
        performedLoads += 1
        if autoFollow && after == nil { await performFollowLoad(serial: serial) } else { await performAnchoredLoad(after: after, serial: serial) }
    }
    private func performFollowLoad(serial: UInt64) async {
        followScanInFlight = true
        defer { if serial == loadSerial { followScanInFlight = false } }
        var (rows, before, newest, reachedStart): ([WebSocketEventMetadata], UInt64?, WebSocketPage?, Bool) = ([], nil, nil, false)
        while true {
            guard !cancelled, !Task.isCancelled, serial == loadSerial else { return }
            guard let snap = store.webSocketPage(token: token, before: before, limit: 200) else {
                publishUnavailable()
                return
            }
            if newest == nil { newest = snap }
            rows.insert(contentsOf: snap.rows.filter { directions.contains($0.direction) && kinds.contains($0.kind) }, at: 0)
            if rows.count > 200 { rows.removeFirst(rows.count - 200) }
            guard rows.count < 200, let next = snap.nextCursor, next != before else {
                reachedStart = rows.count < 200
                break
            }
            before = next
            await beforeFollowYield?()
            await Task.yield()
        }
        guard !cancelled, serial == loadSerial, let newest else { return }
        publish(rows, from: newest, windowStart: reachedStart ? nil : rows.first.map { $0.id - 1 }, nextCursor: newest.rows.last?.id)
    }
    private func performAnchoredLoad(after: UInt64?, serial: UInt64) async {
        var (cursor, rows, latest): (UInt64?, [WebSocketEventMetadata], WebSocketPage?) = (after, [], nil)
        while true {
            guard !cancelled, !Task.isCancelled, serial == loadSerial else { return }
            guard let snap = store.webSocketPage(token: token, after: cursor, limit: 200 - rows.count) else {
                publishUnavailable()
                return
            }
            latest = snap
            rows += snap.rows.filter { directions.contains($0.direction) && kinds.contains($0.kind) }
            guard let next = snap.nextCursor, next != cursor, rows.count < 200 else {
                cursor = snap.nextCursor ?? cursor
                break
            }
            cursor = next
            await Task.yield()
        }
        guard !cancelled, serial == loadSerial, let latest else { return }
        publish(rows, from: latest, windowStart: after, nextCursor: cursor)
    }
    private func publishUnavailable() {
        preparationTask?.cancel()
        (page, summary, unavailable, pending, prepared) = ([], nil, true, false, nil)
    }
    private func publish(_ rows: [WebSocketEventMetadata], from latest: WebSocketPage, windowStart: UInt64?, nextCursor cursor: UInt64?) {
        (pageStart, page, summary, generation, revision, nextCursor) = (windowStart, rows, latest.summary, latest.generation, latest.revision, cursor)
        if let selectedID {
            if rows.contains(where: { $0.id == selectedID }) {
                prepareSelection()
            } else {
                preparationTask?.cancel()
                (prepared, pending, unavailable) = (nil, false, latest.firstAvailableEventID.map { selectedID < $0 } ?? rows.isEmpty)
            }
        }
    }
    public func select(eventID: UInt64?) {
        selectedID = eventID
        prepareSelection()
    }
    public func setPayload(kind: WebSocketPayloadKind, attemptBinaryUTF8: Bool) {
        (payloadKind, self.attemptBinaryUTF8) = (kind, attemptBinaryUTF8)
        prepareSelection()
    }
    private func prepareSelection() {
        selectionSerial &+= 1
        let serial = selectionSerial
        preparationTask?.cancel()
        (preparationTask, prepared, unavailable, pending) = (nil, nil, false, false)
        guard let row = selectedEvent else { return }
        let kind = payloadKind
        guard let snap = store.webSocketPayloadChunk(token: token, eventID: row.id, kind: kind, offset: 0, maxBytes: 262_144, expectedRevision: row.revision) else {
            (pending, unavailable) = (!row.isCaptureTerminal, row.isCaptureTerminal)
            return
        }
        let (attempt, hook) = (attemptBinaryUTF8, beforePreparation)
        preparationTask = Task { [weak self] in
            await hook?()
            let value = await WebSocketPreparedPayload.prepare(snapshot: snap, event: row, kind: kind, attemptBinaryUTF8: attempt)
            guard !Task.isCancelled, let self, !self.cancelled, self.selectionSerial == serial, self.selectedID == row.id, self.payloadKind == kind else { return }
            guard self.store.webSocketPayloadChunk(token: self.token, eventID: row.id, kind: kind, offset: 0, maxBytes: 0, expectedRevision: row.revision) != nil else {
                self.unavailable = true
                return
            }
            self.prepared = value
        }
    }
    func waitForPreparation() async { await preparationTask?.value }
    public func userDidScroll() { autoFollow = false }
    public func setFilters(directions: Set<WebSocketDirection>, kinds: Set<WebSocketEventKind>) {
        preparationTask?.cancel()
        (self.directions, self.kinds, pageStart, prepared) = (directions, kinds, nil, nil)
    }
    public func validatedPreview() -> WebSocketPreparedPayload? {
        guard let row = selectedEvent, let prepared,
            store.webSocketPayloadChunk(token: token, eventID: row.id, kind: payloadKind, offset: 0, maxBytes: 0, expectedRevision: row.revision) != nil
        else {
            (unavailable, self.prepared) = (true, nil)
            return nil
        }
        return prepared
    }
    public func cancel() {
        cancelled = true
        loadSerial &+= 1
        selectionSerial &+= 1
        updatesTask?.cancel()
        pageTask?.cancel()
        preparationTask?.cancel()
        (updatesTask, pageTask, preparationTask, page, prepared) = (nil, nil, nil, [], nil)
    }
    deinit {
        updatesTask?.cancel()
        pageTask?.cancel()
        preparationTask?.cancel()
    }
}

@MainActor @Observable public final class WebSocketInvalidationHub {
    public private(set) var revision: UInt64 = 0
    public private(set) var generation: UInt64 = 0
    public private(set) var sourceSubscriptionCount = 0
    public private(set) var subscriberCount = 0
    @ObservationIgnored private var continuations: [UUID: AsyncStream<WebSocketInvalidation>.Continuation] = [:]
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var stopped = false
    public init(store: FlowStore) {
        let source = store.webSocketChanges()
        sourceSubscriptionCount = 1
        task = Task { [weak self] in
            for await update in source {
                guard !Task.isCancelled, let self else { break }
                (self.revision, self.generation) = (update.revision, update.generation)
                self.continuations.values.forEach { $0.yield(update) }
            }
        }
    }
    public func updates() -> AsyncStream<WebSocketInvalidation> {
        let (id, (stream, continuation)) = (UUID(), AsyncStream<WebSocketInvalidation>.makeStream(bufferingPolicy: .bufferingNewest(1)))
        if stopped {
            continuation.finish()
            return stream
        }
        continuations[id] = continuation
        subscriberCount = continuations.count
        continuation.onTermination = { [weak self] _ in Task { @MainActor in self?.removeSubscriber(id) } }
        return stream
    }
    public func stop() {
        task?.cancel()
        continuations.values.forEach { $0.finish() }
        continuations.removeAll()
        (stopped, task, sourceSubscriptionCount, subscriberCount) = (true, nil, 0, 0)
    }
    private func removeSubscriber(_ id: UUID) {
        continuations.removeValue(forKey: id)
        subscriberCount = continuations.count
    }
    deinit { task?.cancel() }
}

@MainActor @Observable public final class WebSocketDetailModelSlot {
    public private(set) var model: WebSocketViewModel?
    public init() {}
    @discardableResult public func activate(store: FlowStore, hub: WebSocketInvalidationHub, token: WebSocketSessionToken) -> WebSocketViewModel {
        if let model, !model.isCancelled, model.token == token { return model }
        model?.cancel()
        let fresh = WebSocketViewModel(store: store, hub: hub, token: token)
        model = fresh
        return fresh
    }
    public func deactivate() {
        model?.cancel()
        model = nil
    }
    public static func observesInvalidations(_ flow: Flow) -> Bool { flow.statusCode == 101 || FlowProtocol.of(flow) == .websocket }
}

extension WebSocketDirection { public var localizationKey: String { "webSocket.direction.\(rawValue)" } }
extension WebSocketEventKind { public var localizationKey: String { "webSocket.kind.\(rawValue)" } }
extension WebSocketLifecycle { public var localizationKey: String { "webSocket.lifecycle.\(rawValue)" } }
extension WebSocketCaptureState { public var localizationKey: String { "webSocket.capture.\(rawValue)" } }
extension WebSocketIntegrity { public var localizationKey: String { "webSocket.status.\(rawValue)" } }
extension WebSocketPreparedStatus { public var localizationKey: String { "webSocket.status.\(rawValue)" } }
extension WebSocketPayloadDisplayMode { public var localizationKey: String { "webSocket.mode.\(rawValue)" } }
extension WebSocketExportStatus { public var localizationKey: String { "webSocket.export.\(rawValue)" } }
extension WebSocketExportReason { public var localizationKey: String { "webSocket.error.\(rawValue)" } }
extension WebSocketHandshakeStatus { public var localizationKey: String { "webSocket.assessment.\(rawValue)" } }
