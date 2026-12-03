import Foundation
import os

public struct FlowChange: Sendable {
    public var cleared: Bool
    public var removed: [Int]
    public var upserted: [Flow]
    public init(cleared: Bool, removed: [Int] = [], upserted: [Flow]) {
        self.cleared = cleared
        self.removed = removed
        self.upserted = upserted
    }
}

public struct FlowChangeStamp: Sendable, Equatable { public let flows, webSocketLifecycle: UInt64 }

struct PeriodicSubscriber<Element: Sendable>: Sendable {
    let id: UUID
    let continuation: AsyncStream<Element>.Continuation
    let task: Task<Void, Never>
    let charge: WebSocketCharge?
    func finish() {
        task.cancel()
        continuation.finish()
    }
}

public final class FlowStore: Sendable {
    public static let defaultMaxFlows = 100_000
    public static let defaultMaxSpilledBytes = 2 * 1024 * 1024 * 1024
    public static let defaultMaxResidentBodyBytes = 128 * 1_048_576
    public static let defaultMaxActiveBodyBytes = 32 * 1_048_576

    struct State {
        var webSockets = WebSocketStore()
        var nextID = 1, lowestID = 1, spilledBytes = 0, residentBodyBytes = 0, hiddenCount = 0
        var flows: [Int: Flow] = [:]
        var removalActions: [Int: [@Sendable () -> Void]] = [:]
        var pending: Set<Int> = [], held: Set<Int> = []
        var removed: [Int] = []
        var cleared = false
        var subscriber: PeriodicSubscriber<FlowChange>?
        var mutationCount: UInt64 = 0
    }

    private let bodyDirectory: URL
    private let batchInterval: Duration
    private let maxFlows, maxSpilledBytes, maxCapturedBodyBytes, maxResidentBodyBytes: Int
    private let activeBodyBudget: BodyMemoryBudget
    let bodies = HTTPBodyRegistry()
    let state = OSAllocatedUnfairLock(initialState: State())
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
        self.webSocketLimits = webSocketLimits
        self.webSocketBudget = WebSocketMemoryBudget(limits: webSocketLimits)
        self.bodyDirectory = bodyDirectory
        self.batchInterval = batchInterval
        self.maxFlows = max(0, maxFlows)
        self.maxSpilledBytes = max(0, maxSpilledBytes)
        self.maxCapturedBodyBytes = maxCapturedBodyBytes
        self.maxResidentBodyBytes = max(0, maxResidentBodyBytes)
        self.activeBodyBudget = BodyMemoryBudget(limit: maxActiveBodyBytes)
    }

    deinit {
        let old = state.withLock { state in
            let sessions = Array(state.webSockets.sessions.values)
            sessions.forEach { state.webSockets.invalidateExportToken($0.token) }
            state.webSockets.sessions.removeAll()
            return (sessions, state.webSockets.subscriber, state.subscriber)
        }
        old.0.forEach { $0.cancel() }
        old.1?.finish()
        old.2?.continuation.finish()
    }

    @discardableResult
    public func begin(deferringPublication: Bool = false, _ make: (Int) -> Flow) -> Int {
        var revoked: [WebSocketStoredSession] = [], removalActions: [@Sendable () -> Void] = []
        let ((id, evictedFiles), invalidated) = mutateWebSocketState { state in
            let id = state.nextID
            state.nextID += 1
            var flow = make(id)
            precondition(flow.id == id, "begin(_:) must return a Flow with the id it was given")
            retainBodies(of: &flow, in: &state)
            state.flows[id] = flow
            state.mutationCount &+= 1
            if flow.isHidden { state.hiddenCount += 1 }
            if deferringPublication { state.held.insert(id) } else { state.pending.insert(id) }
            return (id, evict(&state, revoked: &revoked, removalActions: &removalActions))
        }
        finishMutation(removalActions: removalActions, invalidated: invalidated, revoked: revoked, reclaims: evictedFiles)
        return id
    }

    @discardableResult
    public func update(_ id: Int, _ mutate: (inout Flow) -> Void) -> Bool {
        var found = true, revoked: [WebSocketStoredSession] = [], removalActions: [@Sendable () -> Void] = []
        let (reclaims, invalidated) = mutateWebSocketState { state -> [URL] in
            guard var flow = state.flows[id] else {
                found = false
                var scratch = Flow(id: id, scheme: "", method: "", host: "", port: 0, path: "")
                mutate(&scratch)
                return abandonRejectedBodies(of: scratch)
            }
            let old = flow
            mutate(&flow)
            retainBodies(of: &flow, in: &state)
            state.flows[id] = flow
            state.mutationCount &+= 1
            if old.isHidden != flow.isHidden { state.hiddenCount += flow.isHidden ? 1 : -1 }
            let reclaims = releaseBodies(of: old, in: &state)
            if state.held.contains(id), flow.state != .inProgress { state.held.remove(id) }
            if !state.held.contains(id) { state.pending.insert(id) }
            return reclaims + evict(&state, revoked: &revoked, removalActions: &removalActions)
        }
        finishMutation(removalActions: removalActions, invalidated: invalidated, revoked: revoked, reclaims: reclaims)
        return found
    }

    public func publish(_ id: Int) {
        state.withLock { if $0.held.remove(id) != nil, $0.flows[id] != nil { $0.pending.insert(id) } }
    }

    public func registerFlowRemoval(flowID: Int, action: @escaping @Sendable () -> Void) -> Bool {
        state.withLock { state in
            guard state.flows[flowID] != nil else { return false }
            state.removalActions[flowID, default: []].append(action)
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
        return state.withLock { state -> [Flow] in
            var result: [Flow] = [], id = state.nextID - 1
            result.reserveCapacity(min(limit, state.flows.count))
            while id >= state.lowestID, result.count < limit {
                if let flow = state.flows[id], includeHidden || !flow.isHidden { result.append(flow) }
                id -= 1
            }
            return result
        }.reversed()
    }

    public func clear() {
        let ((files, revoked, actions), invalidated) = mutateWebSocketState { state in
            let files = state.flows.values.flatMap { releaseBodies(of: $0, in: &state) }
            state.flows.removeAll()
            state.mutationCount &+= 1
            state.lowestID = state.nextID
            state.spilledBytes = 0
            state.residentBodyBytes = 0
            state.hiddenCount = 0
            state.pending.removeAll()
            state.held.removeAll()
            state.removed.removeAll()
            state.cleared = true
            let revoked = Array(state.webSockets.sessions.values)
            revoked.forEach { state.webSockets.invalidateExportToken($0.token) }
            state.webSockets.sessions.removeAll()
            state.webSockets.retainedEventCount = 0
            if state.webSockets.generation < .max { state.webSockets.generation += 1 }
            state.webSockets.changed()
            let actions = state.removalActions.values.flatMap { $0 }
            state.removalActions.removeAll()
            return (files, revoked, actions)
        }
        finishMutation(removalActions: actions, invalidated: invalidated, revoked: revoked, reclaims: files, includeInvalid: true)
    }

    public func makeBodyCapture() -> BodyCapture {
        BodyCapture(directory: bodyDirectory, maxCapturedBytes: maxCapturedBodyBytes, budget: activeBodyBudget, registry: bodies)
    }
    public func acquireBody(_ body: BodyRef) throws -> HTTPBodyReadLease { try body.openReadLease() }
    public func makeManagedBody(_ data: Data) -> BodyRef { .managed(bodies.registerMemory(data)) }
    func bodyOwnershipSnapshot() -> HTTPBodyRegistry.OwnershipSnapshot { bodies.snapshot() }

    func makePeriodicStream<T: Sendable>(
        slot: WritableKeyPath<State, PeriodicSubscriber<T>?> & Sendable,
        interval: Duration, buffering: AsyncStream<T>.Continuation.BufferingPolicy = .unbounded,
        charge: WebSocketCharge? = nil, onInstall: @Sendable (inout State) -> Void = { _ in },
        poll: @escaping @Sendable (inout State, UUID) -> T?
    ) -> AsyncStream<T> {
        let (stream, continuation) = AsyncStream<T>.makeStream(bufferingPolicy: buffering)
        let id = UUID()
        let task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                if let item = self.state.withLock({ poll(&$0, id) }) { continuation.yield(item) }
            }
        }
        let sub = PeriodicSubscriber(id: id, continuation: continuation, task: task, charge: charge)
        let prev = state.withLock { s -> PeriodicSubscriber<T>? in
            let old = s[keyPath: slot]
            s[keyPath: slot] = sub
            onInstall(&s)
            return old
        }
        prev?.finish()
        continuation.onTermination = { [weak self] _ in
            task.cancel()
            let removed = self?.state.withLock { s -> PeriodicSubscriber<T>? in
                guard s[keyPath: slot]?.id == id else { return nil }
                defer { s[keyPath: slot] = nil }
                return s[keyPath: slot]
            }
            withExtendedLifetime(removed) {}
        }
        return stream
    }

    public func changes() -> AsyncStream<FlowChange> {
        makePeriodicStream(slot: \.subscriber, interval: batchInterval, onInstall: {
            $0.pending.formUnion(Set($0.flows.keys).subtracting($0.held))
        }) { state, id in
            guard state.subscriber?.id == id, state.cleared || !state.pending.isEmpty || !state.removed.isEmpty else { return nil }
            let change = FlowChange(cleared: state.cleared, removed: state.removed, upserted: state.pending.sorted().compactMap { state.flows[$0] })
            state.pending.removeAll()
            state.removed.removeAll()
            state.cleared = false
            return change
        }
    }

    private func finishMutation(
        removalActions: [@Sendable () -> Void], invalidated: [WebSocketExportCore],
        revoked: [WebSocketStoredSession], reclaims: [URL], includeInvalid: Bool = false
    ) {
        removalActions.forEach { $0() }
        drainWebSocketExports(invalidated, includeInvalid: includeInvalid)
        revoked.forEach { $0.cancel() }
        HTTPBodyRegistry.discard(reclaims)
    }

    private func evict(
        _ state: inout State, revoked: inout [WebSocketStoredSession], removalActions: inout [@Sendable () -> Void]
    ) -> [URL] {
        var files: [URL] = []
        while !state.flows.isEmpty,
              state.flows.count > maxFlows || state.spilledBytes > maxSpilledBytes || state.residentBodyBytes > maxResidentBodyBytes {
            let id = state.lowestID
            state.lowestID += 1
            guard let flow = state.flows.removeValue(forKey: id) else { continue }
            if flow.isHidden { state.hiddenCount -= 1 }
            removalActions += state.removalActions.removeValue(forKey: id) ?? []
            files += releaseBodies(of: flow, in: &state)
            state.pending.remove(id)
            state.held.remove(id)
            state.removed.append(id)
            if let session = state.webSockets.sessions.removeValue(forKey: id) {
                state.webSockets.retainedEventCount -= session.events.count
                state.webSockets.invalidateExportToken(session.token)
                revoked.append(session)
                state.webSockets.changed()
            }
        }
        return files
    }

    private static func bodies(of flow: Flow) -> [BodyRef] {
        [flow.requestBody, flow.responseBody].compactMap { $0 }
            + flow.messages.values.compactMap { $0.body?.ref }
            + [flow.executeOverlay?.request?.body?.ref, flow.executeOverlay?.response?.body?.ref].compactMap { $0 }
    }

    private func retainBodies(of flow: inout Flow, in state: inout State) {
        let id = flow.id
        flow.requestBody = retained(flow.requestBody, flowID: id, in: &state)
        flow.responseBody = retained(flow.responseBody, flowID: id, in: &state)
        for boundary in flow.messages.keys { retainSlice(of: &flow.messages[boundary], flowID: id, in: &state) }
        if flow.executeOverlay != nil {
            retainSlice(of: &flow.executeOverlay!.request, flowID: id, in: &state)
            retainSlice(of: &flow.executeOverlay!.response, flowID: id, in: &state)
        }
    }

    private func retainSlice(of snapshot: inout HTTPMessageSnapshot?, flowID: Int, in state: inout State) {
        guard let slice = snapshot?.body, retained(slice.ref, flowID: flowID, in: &state) == nil else { return }
        snapshot?.body = nil
        snapshot?.bodyState = .unavailable
    }

    private func retained(_ body: BodyRef?, flowID: Int, in state: inout State) -> BodyRef? {
        guard let body else { return nil }
        switch body {
        case .memory(let data): state.residentBodyBytes += data.count
        case .file(_, let size): state.spilledBytes += size
        case .managed(let handle):
            switch bodies.retainForFlow(handle, flowID: flowID) {
            case .rejected: return nil
            case .first: if handle.isOnDisk { state.spilledBytes += handle.size } else { state.residentBodyBytes += handle.size }
            case .alias: break
            }
        }
        return body
    }

    private func releaseBodies(of flow: Flow, in state: inout State) -> [URL] {
        var reclaims: [URL] = []
        for body in Self.bodies(of: flow) {
            switch body {
            case .memory(let data): state.residentBodyBytes -= data.count
            case .file(_, let size): state.spilledBytes -= size
            case .managed(let handle):
                let (unreferenced, reclaim) = bodies.releaseForFlow(handle, flowID: flow.id)
                if let reclaim { reclaims.append(reclaim) }
                guard unreferenced else { continue }
                if handle.isOnDisk { state.spilledBytes -= handle.size } else { state.residentBodyBytes -= handle.size }
            }
        }
        return reclaims
    }

    private func abandonRejectedBodies(of flow: Flow) -> [URL] {
        Self.bodies(of: flow).compactMap { body -> URL? in
            guard case .managed(let handle) = body, handle.registry === bodies else { return nil }
            return bodies.abandonProducer(handle.id)
        }
    }
}
