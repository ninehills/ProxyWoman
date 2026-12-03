import Foundation
import os

public struct FlowChange: Sendable {
    public var cleared: Bool
    public var removed: [Int]
    public var upserted: [Flow]
    public init(cleared: Bool, removed: [Int] = [], upserted: [Flow]) { (self.cleared, self.removed, self.upserted) = (cleared, removed, upserted) }
}
public struct FlowChangeStamp: Sendable, Equatable { public let flows, webSocketLifecycle: UInt64 }

struct PeriodicSubscriber<Element: Sendable>: Sendable {
    let id: UUID, continuation: AsyncStream<Element>.Continuation, task: Task<Void, Never>, charge: WebSocketCharge?
    func finish() {
        task.cancel()
        continuation.finish()
    }
}

public final class FlowStore: Sendable {
    public static let defaultMaxFlows = 100_000, defaultMaxSpilledBytes = 2 * 1024 * 1024 * 1024
    public static let defaultMaxResidentBodyBytes = 128 * 1_048_576, defaultMaxActiveBodyBytes = 32 * 1_048_576
    struct State {
        var webSockets = WebSocketStore(), nextID = 1, lowestID = 1, spilledBytes = 0, residentBodyBytes = 0, hiddenCount = 0
        var flows: [Int: Flow] = [:], removalActions: [Int: [@Sendable () -> Void]] = [:]
        var pending: Set<Int> = [], held: Set<Int> = [], removed: [Int] = [], cleared = false
        var subscriber: PeriodicSubscriber<FlowChange>?, mutationCount: UInt64 = 0
    }
    private let bodyDirectory: URL, batchInterval: Duration, maxFlows, maxSpilledBytes, maxCapturedBodyBytes, maxResidentBodyBytes: Int, activeBodyBudget: BodyMemoryBudget
    let bodies = HTTPBodyRegistry(), state = OSAllocatedUnfairLock(initialState: State())
    public let webSocketLimits: WebSocketLimits
    public let webSocketBudget: WebSocketMemoryBudget
    public init(
        bodyDirectory: URL, batchInterval: Duration = .milliseconds(100),
        maxFlows: Int = FlowStore.defaultMaxFlows, maxSpilledBytes: Int = FlowStore.defaultMaxSpilledBytes,
        maxCapturedBodyBytes: Int = BodyCapture.defaultMaxCapturedBytes,
        maxResidentBodyBytes: Int = FlowStore.defaultMaxResidentBodyBytes,
        maxActiveBodyBytes: Int = FlowStore.defaultMaxActiveBodyBytes,
        webSocketLimits: WebSocketLimits = .init()
    ) {
        (self.webSocketLimits, self.webSocketBudget, self.bodyDirectory, self.batchInterval) =
            (webSocketLimits, WebSocketMemoryBudget(limits: webSocketLimits), bodyDirectory, batchInterval)
        (self.maxFlows, self.maxSpilledBytes, self.maxCapturedBodyBytes, self.maxResidentBodyBytes, self.activeBodyBudget) =
            (max(0, maxFlows), max(0, maxSpilledBytes), maxCapturedBodyBytes, max(0, maxResidentBodyBytes), BodyMemoryBudget(limit: maxActiveBodyBytes))
    }
    deinit {
        let (sessions, wsSub, sub) = state.withLock { s in
            let sessions = Array(s.webSockets.sessions.values)
            sessions.forEach { s.webSockets.invalidateExportToken($0.token) }
            s.webSockets.sessions.removeAll()
            return (sessions, s.webSockets.subscriber, s.subscriber)
        }
        sessions.forEach { $0.cancel() }
        wsSub?.finish()
        sub?.finish()
    }

    private func mutateFlows<T>(includeInvalid: Bool = false, _ body: (inout State, inout [WebSocketStoredSession], inout [@Sendable () -> Void], inout [URL]) -> T) -> T {
        var revoked: [WebSocketStoredSession] = [], actions: [@Sendable () -> Void] = [], reclaims: [URL] = []
        let (result, invalidated) = mutateWebSocketState { body(&$0, &revoked, &actions, &reclaims) }
        actions.forEach { $0() }
        drainWebSocketExports(invalidated, includeInvalid: includeInvalid)
        revoked.forEach { $0.cancel() }
        HTTPBodyRegistry.discard(reclaims)
        return result
    }
    @discardableResult
    public func begin(deferringPublication: Bool = false, _ make: (Int) -> Flow) -> Int {
        mutateFlows { s, revoked, actions, reclaims in
            let id = s.nextID
            s.nextID += 1
            var flow = make(id)
            precondition(flow.id == id, "begin(_:) must return a Flow with the id it was given")
            retainBodies(of: &flow, in: &s)
            (s.flows[id], s.mutationCount) = (flow, s.mutationCount &+ 1)
            if flow.isHidden { s.hiddenCount += 1 }
            if deferringPublication { s.held.insert(id) } else { s.pending.insert(id) }
            reclaims += evict(&s, revoked: &revoked, actions: &actions)
            return id
        }
    }
    @discardableResult
    public func update(_ id: Int, _ mutate: (inout Flow) -> Void) -> Bool {
        mutateFlows { s, revoked, actions, reclaims in
            guard var flow = s.flows[id] else {
                var scratch = Flow(id: id, scheme: "", method: "", host: "", port: 0, path: "")
                mutate(&scratch)
                reclaims += Self.bodies(of: scratch).compactMap { if case .managed(let h) = $0, h.registry === bodies { bodies.abandonProducer(h.id) } else { nil } }
                return false
            }
            let old = flow
            mutate(&flow)
            retainBodies(of: &flow, in: &s)
            (s.flows[id], s.mutationCount) = (flow, s.mutationCount &+ 1)
            if old.isHidden != flow.isHidden { s.hiddenCount += flow.isHidden ? 1 : -1 }
            reclaims += releaseBodies(of: old, in: &s)
            if s.held.contains(id), flow.state != .inProgress { s.held.remove(id) }
            if !s.held.contains(id) { s.pending.insert(id) }
            reclaims += evict(&s, revoked: &revoked, actions: &actions)
            return true
        }
    }

    public func publish(_ id: Int) { state.withLock { if $0.held.remove(id) != nil, $0.flows[id] != nil { $0.pending.insert(id) } } }
    public func registerFlowRemoval(flowID: Int, action: @escaping @Sendable () -> Void) -> Bool {
        state.withLock { s in
            guard s.flows[flowID] != nil else { return false }
            s.removalActions[flowID, default: []].append(action)
            return true
        }
    }
    public func flow(_ id: Int) -> Flow? { state.withLock { $0.flows[id] } }
    public func allFlows() -> [Flow] { state.withLock { Array($0.flows.values) }.sorted { $0.id < $1.id } }
    public var flowCount: Int { state.withLock { $0.flows.count } }
    public func visibleFlow(_ id: Int) -> Flow? { state.withLock { $0.flows[id].flatMap { $0.isHidden ? nil : $0 } } }
    public func visibleFlows() -> [Flow] { state.withLock { $0.flows.values.filter { !$0.isHidden } }.sorted { $0.id < $1.id } }
    public var visibleFlowCount: Int { state.withLock { $0.flows.count - $0.hiddenCount } }
    public var changeStamp: FlowChangeStamp { state.withLock { FlowChangeStamp(flows: $0.mutationCount, webSocketLifecycle: $0.webSockets.lifecycleRevision) } }
    public func openWebSocketFlowIDs() -> Set<Int> { state.withLock { Set($0.webSockets.sessions.compactMap { $0.value.summary.lifecycle == .open ? $0.key : nil }) } }
    public func visibleFlowIDs() -> [Int] { state.withLock { s in (s.lowestID..<s.nextID).filter { s.flows[$0].map { !$0.isHidden } ?? false } } }
    public func setComment(_ text: String?, for id: Int) { update(id) { $0.comment = Flow.limitedComment(text) } }
    public func setManualMark(_ mark: FlowMark?, for id: Int) {
        var stored = mark
        stored?.source = .manual
        update(id) { $0.manualMark = stored }
    }
    public func recentFlows(limit: Int, includeHidden: Bool = false) -> [Flow] {
        guard limit > 0 else { return [] }
        return state.withLock { s -> [Flow] in
            var result: [Flow] = [], id = s.nextID - 1
            while id >= s.lowestID, result.count < limit {
                if let f = s.flows[id], includeHidden || !f.isHidden { result.append(f) }
                id -= 1
            }
            return result
        }.reversed()
    }
    public func clear() {
        mutateFlows(includeInvalid: true) { s, revoked, actions, reclaims in
            reclaims += s.flows.values.flatMap { releaseBodies(of: $0, in: &s) }
            revoked += s.webSockets.sessions.values
            actions += s.removalActions.values.flatMap { $0 }
            revoked.forEach { s.webSockets.invalidateExportToken($0.token) }
            (s.flows, s.pending, s.held, s.removed, s.removalActions) = ([:], [], [], [], [:])
            (s.lowestID, s.spilledBytes, s.residentBodyBytes, s.hiddenCount, s.cleared, s.mutationCount) = (s.nextID, 0, 0, 0, true, s.mutationCount &+ 1)
            (s.webSockets.sessions, s.webSockets.retainedEventCount) = ([:], 0)
            if s.webSockets.generation < .max { s.webSockets.generation += 1 }
            s.webSockets.changed()
        }
    }
    public func makeBodyCapture() -> BodyCapture { BodyCapture(directory: bodyDirectory, maxCapturedBytes: maxCapturedBodyBytes, budget: activeBodyBudget, registry: bodies) }
    public func acquireBody(_ body: BodyRef) throws -> HTTPBodyReadLease { try body.openReadLease() }
    public func makeManagedBody(_ data: Data) -> BodyRef { .managed(bodies.registerMemory(data)) }
    func bodyOwnershipSnapshot() -> HTTPBodyRegistry.OwnershipSnapshot { bodies.snapshot() }
    func makePeriodicStream<T: Sendable>(
        slot: WritableKeyPath<State, PeriodicSubscriber<T>?> & Sendable, interval: Duration, buffering: AsyncStream<T>.Continuation.BufferingPolicy = .unbounded,
        charge: WebSocketCharge? = nil, onInstall: @Sendable (inout State) -> Void = { _ in }, poll: @escaping @Sendable (inout State, UUID) -> T?
    ) -> AsyncStream<T> {
        let (stream, cont) = AsyncStream<T>.makeStream(bufferingPolicy: buffering), id = UUID()
        let task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                if let item = self.state.withLock({ poll(&$0, id) }) { cont.yield(item) }
            }
        }
        let sub = PeriodicSubscriber(id: id, continuation: cont, task: task, charge: charge)
        state.withLock { s -> PeriodicSubscriber<T>? in
            let prev = s[keyPath: slot]
            s[keyPath: slot] = sub
            onInstall(&s)
            return prev
        }?.finish()
        cont.onTermination = { [weak self] _ in
            task.cancel()
            let old = self?.state.withLock { s -> PeriodicSubscriber<T>? in
                guard s[keyPath: slot]?.id == id else { return nil }
                defer { s[keyPath: slot] = nil }
                return s[keyPath: slot]
            }
            withExtendedLifetime(old) {}
        }
        return stream
    }
    public func changes() -> AsyncStream<FlowChange> {
        makePeriodicStream(slot: \.subscriber, interval: batchInterval, onInstall: { $0.pending.formUnion(Set($0.flows.keys).subtracting($0.held)) }) { s, id in
            guard s.subscriber?.id == id, s.cleared || !s.pending.isEmpty || !s.removed.isEmpty else { return nil }
            let change = FlowChange(cleared: s.cleared, removed: s.removed, upserted: s.pending.sorted().compactMap { s.flows[$0] })
            (s.pending, s.removed, s.cleared) = ([], [], false)
            return change
        }
    }

    private func evict(_ s: inout State, revoked: inout [WebSocketStoredSession], actions: inout [@Sendable () -> Void]) -> [URL] {
        var files: [URL] = []
        while !s.flows.isEmpty, s.flows.count > maxFlows || s.spilledBytes > maxSpilledBytes || s.residentBodyBytes > maxResidentBodyBytes {
            let id = s.lowestID
            s.lowestID += 1
            guard let flow = s.flows.removeValue(forKey: id) else { continue }
            if flow.isHidden { s.hiddenCount -= 1 }
            actions += s.removalActions.removeValue(forKey: id) ?? []
            files += releaseBodies(of: flow, in: &s)
            s.pending.remove(id)
            s.held.remove(id)
            s.removed.append(id)
            if let ws = s.webSockets.sessions.removeValue(forKey: id) {
                s.webSockets.retainedEventCount -= ws.events.count
                s.webSockets.invalidateExportToken(ws.token)
                revoked.append(ws)
                s.webSockets.changed()
            }
        }
        return files
    }
    private static func bodies(of flow: Flow) -> [BodyRef] {
        [flow.requestBody, flow.responseBody].compactMap { $0 } + flow.messages.values.compactMap { $0.body?.ref }
            + [flow.executeOverlay?.request?.body?.ref, flow.executeOverlay?.response?.body?.ref].compactMap { $0 }
    }
    private static func adjustBytes(_ s: inout State, onDisk: Bool, _ delta: Int) { if onDisk { s.spilledBytes += delta } else { s.residentBodyBytes += delta } }
    private func retainBodies(of flow: inout Flow, in s: inout State) {
        let id = flow.id
        (flow.requestBody, flow.responseBody) = (retained(flow.requestBody, flowID: id, in: &s), retained(flow.responseBody, flowID: id, in: &s))
        for b in flow.messages.keys { retainSlice(of: &flow.messages[b], flowID: id, in: &s) }
        if flow.executeOverlay != nil {
            retainSlice(of: &flow.executeOverlay!.request, flowID: id, in: &s)
            retainSlice(of: &flow.executeOverlay!.response, flowID: id, in: &s)
        }
    }
    private func retainSlice(of snap: inout HTTPMessageSnapshot?, flowID: Int, in s: inout State) {
        guard let slice = snap?.body, retained(slice.ref, flowID: flowID, in: &s) == nil else { return }
        (snap!.body, snap!.bodyState) = (nil, .unavailable)
    }
    private func retained(_ body: BodyRef?, flowID: Int, in s: inout State) -> BodyRef? {
        guard let body else { return nil }
        switch body {
        case .memory(let d): Self.adjustBytes(&s, onDisk: false, d.count)
        case .file(_, let size): Self.adjustBytes(&s, onDisk: true, size)
        case .managed(let h):
            let out = bodies.retainForFlow(h, flowID: flowID)
            guard out != .rejected else { return nil }
            if out == .first { Self.adjustBytes(&s, onDisk: h.isOnDisk, h.size) }
        }
        return body
    }
    private func releaseBodies(of flow: Flow, in s: inout State) -> [URL] {
        Self.bodies(of: flow).compactMap { body in
            switch body {
            case .memory(let d): Self.adjustBytes(&s, onDisk: false, -d.count)
            case .file(_, let size): Self.adjustBytes(&s, onDisk: true, -size)
            case .managed(let h):
                let (unref, reclaim) = bodies.releaseForFlow(h, flowID: flow.id)
                if unref { Self.adjustBytes(&s, onDisk: h.isOnDisk, -h.size) }
                return reclaim
            }
            return nil
        }
    }
}
