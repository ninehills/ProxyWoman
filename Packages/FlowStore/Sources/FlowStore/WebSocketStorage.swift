import Foundation
import os

struct WebSocketEventLog: Sendable {
    private struct Entry: Sendable {
        let order: WebSocketOrder
        let id: UInt64
    }
    private var rows: [UInt64: WebSocketStoredEvent] = [:]
    private var ids: [UInt64] = []
    private var head = 0
    private var terminal: [Entry] = []

    var count: Int { rows.count }
    var firstID: UInt64? { head < ids.count ? ids[head] : nil }
    var keys: [UInt64] { ids[head...].filter { rows[$0] != nil } }
    var values: [WebSocketStoredEvent] { ids[head...].compactMap { rows[$0] } }

    subscript(id: UInt64) -> WebSocketStoredEvent? {
        get { rows[id] }
        set {
            guard let newValue else {
                remove(id)
                return
            }
            let old = rows.updateValue(newValue, forKey: id)
            if old == nil {
                precondition(ids.last.map { id > $0 } ?? true, "WebSocket event IDs must ascend")
                ids.append(id)
            }
            if newValue.metadata.isCaptureTerminal && old?.metadata.isCaptureTerminal != true {
                push(Entry(order: newValue.metadata.order, id: id))
            }
        }
    }

    func forEachAscending(after: UInt64?, _ body: (WebSocketStoredEvent) -> Bool) {
        var i = after.map { lowerBound(greaterThan: $0) } ?? head
        while i < ids.count {
            if let row = rows[ids[i]], !body(row) { return }
            i += 1
        }
    }

    func forEachDescending(before: UInt64?, _ body: (WebSocketStoredEvent) -> Bool) {
        var i = (before.map { lowerBound(greaterThan: $0 == 0 ? 0 : $0 - 1) } ?? ids.count) - 1
        while i >= head {
            if let row = rows[ids[i]], !body(row) { return }
            i -= 1
        }
    }

    mutating func oldestTerminal(excluding: UInt64?, examined: inout UInt64) -> WebSocketStoredEvent? {
        var setAside: [Entry] = []
        defer { setAside.forEach { push($0) } }
        while let top = terminal.first {
            examined &+= 1
            guard let row = rows[top.id], row.metadata.isCaptureTerminal, row.metadata.order == top.order else {
                popTop()
                continue
            }
            if top.id == excluding {
                setAside.append(top)
                popTop()
                continue
            }
            return row
        }
        return nil
    }

    private mutating func remove(_ id: UInt64) {
        guard rows.removeValue(forKey: id) != nil else { return }
        while head < ids.count, rows[ids[head]] == nil { head += 1 }
        while let last = ids.last, ids.count > head, rows[last] == nil { ids.removeLast() }
        if head == ids.count {
            ids.removeAll(keepingCapacity: true)
            head = 0
        }
        let holes = ids.count - head - rows.count
        if (head > 64 && head > ids.count / 2) || (holes > 64 && holes > rows.count) {
            ids = ids[head...].filter { rows[$0] != nil }
            head = 0
        }
        if terminal.count > 2 * rows.count + 64 {
            terminal = []
            for id in ids[head...] where rows[id]?.metadata.isCaptureTerminal == true {
                push(Entry(order: rows[id]!.metadata.order, id: id))
            }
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
    private static func precedes(_ a: Entry, _ b: Entry) -> Bool { a.order < b.order || (a.order == b.order && a.id < b.id) }

    private mutating func push(_ entry: Entry) {
        terminal.append(entry)
        var child = terminal.count - 1
        while child > 0 {
            let parent = (child - 1) / 2
            guard Self.precedes(terminal[child], terminal[parent]) else { break }
            terminal.swapAt(child, parent)
            child = parent
        }
    }

    private mutating func popTop() {
        let last = terminal.removeLast()
        guard !terminal.isEmpty else { return }
        terminal[0] = last
        var parent = 0
        while true {
            let left = 2 * parent + 1, right = left + 1
            var best = parent
            if left < terminal.count && Self.precedes(terminal[left], terminal[best]) { best = left }
            if right < terminal.count && Self.precedes(terminal[right], terminal[best]) { best = right }
            if best == parent { return }
            terminal.swapAt(parent, best)
            parent = best
        }
    }
}

public struct WebSocketOwnedPayload: ~Copyable, Sendable {
    let cell: WebSocketPayloadAccumulator
    public let kind: WebSocketPayloadKind
    public let complete, truncated: Bool
    private var revokesOnDeinit = true
    init(cell: WebSocketPayloadAccumulator, kind: WebSocketPayloadKind, complete: Bool, truncated: Bool) {
        self.cell = cell
        self.kind = kind
        self.complete = complete
        self.truncated = truncated
    }
    deinit { if revokesOnDeinit { cell.forceRevoke() } }
    consuming func prepared() -> WebSocketStoredPayload? {
        guard let count = cell.handoffToStore() else { return nil }
        revokesOnDeinit = false
        return WebSocketStoredPayload(cell: cell, count: count, complete: complete, truncated: truncated)
    }
}

public final class WebSocketPayloadAccumulator: Sendable {
    private struct State {
        var bytes = Data()
        var charge: WebSocketCharge?
        var revoked = false, sealed = false, storeOwned = false, truncated = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    let token: WebSocketSessionToken
    let eventID, epoch: UInt64
    let kind: WebSocketPayloadKind
    private let limit: Int
    private let budget: WebSocketMemoryBudget
    private let metadata: WebSocketCharge

    init(
        token: WebSocketSessionToken, eventID: UInt64, epoch: UInt64, kind: WebSocketPayloadKind,
        limit: Int, budget: WebSocketMemoryBudget, metadata: WebSocketCharge
    ) {
        self.token = token
        self.eventID = eventID
        self.epoch = epoch
        self.kind = kind
        self.limit = max(0, limit)
        self.budget = budget
        self.metadata = metadata
    }

    public func append(_ bytes: Data, expectedEpoch: UInt64) -> Bool {
        guard expectedEpoch == epoch,
              let count = state.withLock({ !$0.revoked && !$0.sealed ? min(bytes.count, limit - $0.bytes.count) : nil }),
              let charge = budget.reserve(category: .working, bytes: count)?.consumeOwner() else { return false }
        return state.withLockUnchecked { state in
            guard !state.revoked && !state.sealed, min(count, limit - state.bytes.count) == count else { return false }
            state.bytes.append(contentsOf: bytes.prefix(count))
            if let prev = state.charge { prev.absorb(charge) } else { state.charge = charge }
            state.truncated = state.truncated || count < bytes.count
            return true
        }
    }

    public func take(kind: WebSocketPayloadKind, complete: Bool, truncated: Bool) -> WebSocketOwnedPayload? {
        state.withLock { state -> Bool? in
            guard !state.revoked && !state.sealed && kind == self.kind else { return nil }
            state.sealed = true
            return state.truncated || truncated
        }.map { WebSocketOwnedPayload(cell: self, kind: kind, complete: complete, truncated: $0) }
    }

    public func revoke() { revoke(producerOnly: true) }
    func forceRevoke() { revoke(producerOnly: false) }
    private func revoke(producerOnly: Bool) {
        state.withLock { state in
            guard !producerOnly || !state.storeOwned else { return }
            state.revoked = true
            state.bytes = Data()
            state.charge = nil
        }
    }

    func transferToRetained(using budget: WebSocketMemoryBudget) -> Bool {
        guard budget === self.budget,
              let (count, already) = state.withLock({ $0.sealed && !$0.revoked ? ($0.bytes.count, $0.charge?.category == .retained) : nil }) else { return false }
        if already { return true }
        guard let dest = budget.reserve(category: .retained, bytes: count)?.consumeOwner() else { return false }
        return state.withLockUnchecked { state in
            guard !state.revoked else { return false }
            state.charge = dest
            return true
        }
    }

    var retainedRequirement: Int { state.withLock { $0.revoked || $0.charge?.category == .retained ? 0 : $0.bytes.count } }
    var retainedCount: Int { state.withLock { $0.revoked ? 0 : $0.bytes.count } }
    func handoffToStore() -> Int? {
        state.withLock { state in
            guard state.sealed && !state.revoked && !state.storeOwned && state.charge?.category == .retained else { return nil }
            state.storeOwned = true
            return state.bytes.count
        }
    }
    func copyBytes(offset: Int, maxBytes: Int) -> (bytes: Data, total: Int)? {
        state.withLock { state in
            guard !state.revoked && offset >= 0 && offset <= state.bytes.count else { return nil }
            let count = min(maxBytes, state.bytes.count - offset)
            let bytes = state.bytes.withUnsafeBytes { count == 0 ? Data() : Data(bytes: $0.baseAddress!.advanced(by: offset), count: count) }
            return (bytes, state.bytes.count)
        }
    }
}

struct WebSocketStoredPayload: Sendable {
    let cell: WebSocketPayloadAccumulator
    let count: Int
    let complete, truncated: Bool
}

public struct WebSocketEventBatch: ~Copyable, Sendable {
    public var metadata: WebSocketEventMetadata
    public let stamp: WebSocketCaptureStamp
    var application, wirePayload: WebSocketOwnedPayload?
    public init(
        metadata: WebSocketEventMetadata, stamp: WebSocketCaptureStamp,
        application: consuming WebSocketOwnedPayload? = nil, wirePayload: consuming WebSocketOwnedPayload? = nil
    ) {
        self.metadata = metadata
        self.stamp = stamp
        self.application = application
        self.wirePayload = wirePayload
    }
}
