import Foundation

public struct FlowCollection: Sendable {
    public private(set) var flows: [Flow] = []
    public init() {}
    public mutating func apply(_ change: FlowChange) {
        if change.cleared { flows.removeAll() }
        flows.removeFlows(withIDs: change.removed)
        for flow in change.upserted {
            let index = flows.insertionIndex(forID: flow.id)
            if index < flows.count, flows[index].id == flow.id { flows[index] = flow } else { flows.insert(flow, at: index) }
        }
    }
    public func flow(id: Int) -> Flow? { flows.index(ofID: id).map { flows[$0] } }
}

extension Array where Element == Flow {
    public func insertionIndex(forID id: Int) -> Int {
        var low = 0, high = count
        while low < high {
            let mid = (low + high) / 2
            if self[mid].id < id { low = mid + 1 } else { high = mid }
        }
        return low
    }
    public mutating func removeFlows(withIDs ids: [Int]) {
        guard let lowest = ids.min(), let highest = ids.max() else { return }
        let range = insertionIndex(forID: lowest)..<insertionIndex(forID: highest + 1)
        guard !range.isEmpty else { return }
        let removed = Set(ids)
        replaceSubrange(range, with: self[range].filter { !removed.contains($0.id) })
    }
    public func index(ofID id: Int) -> Int? {
        let index = insertionIndex(forID: id)
        return index < count && self[index].id == id ? index : nil
    }
}

public struct GroupCount: Sendable, Hashable {
    public var name: String
    public var count: Int
    public init(name: String, count: Int) {
        self.name = name
        self.count = count
    }
}

public enum FlowGrouping {
    public static let unknownApp = "未知"
    static func appName(of flow: Flow) -> String { flow.client?.name ?? unknownApp }
    public static func hosts(_ flows: [Flow]) -> [GroupCount] { counts(flows.lazy.map(\.host)) }
    public static func apps(_ flows: [Flow]) -> [GroupCount] { counts(flows.lazy.map(appName(of:))) }
    public static func hosts(_ flows: [Flow], ofApp app: String) -> [GroupCount] {
        counts(flows.lazy.filter { appName(of: $0) == app }.map(\.host))
    }
    static func groups(from tally: [String: Int]) -> [GroupCount] {
        tally.map { GroupCount(name: $0.key, count: $0.value) }.sorted { $0.name < $1.name }
    }
    private static func counts(_ names: some Sequence<String>) -> [GroupCount] {
        var tally: [String: Int] = [:]
        for name in names { tally[name, default: 0] += 1 }
        return groups(from: tally)
    }
}

public struct FlowListState: Sendable {
    public private(set) var collection = FlowCollection()
    public private(set) var filter = FlowFilter()
    public private(set) var hostGroups: [GroupCount] = [], appGroups: [GroupCount] = []
    public private(set) var hiddenCount = 0
    private var filtered: [Flow] = []
    private var hostTally: [String: Int] = [:], appTally: [String: Int] = [:]
    private var appHostTally: [String: [String: Int]] = [:]

    public init() {}
    public var visible: [Flow] { maintainsFiltered ? filtered : collection.flows }
    public func hostGroups(ofApp app: String) -> [GroupCount] { appHostTally[app].map(FlowGrouping.groups(from:)) ?? [] }

    private struct TallyKey: Equatable {
        var host, app: String
        init?(_ flow: Flow) {
            guard !flow.isHidden else { return nil }
            host = flow.host
            app = FlowGrouping.appName(of: flow)
        }
    }

    public mutating func apply(_ change: FlowChange) {
        let wasMaintaining = maintainsFiltered
        if change.cleared {
            collection.apply(FlowChange(cleared: true, upserted: []))
            filtered.removeAll()
            hostTally.removeAll()
            appTally.removeAll()
            appHostTally.removeAll()
            hiddenCount = 0
        }
        var groupsChanged = change.cleared
        if !change.removed.isEmpty {
            for id in change.removed {
                guard let old = collection.flow(id: id) else { continue }
                if let key = TallyKey(old) {
                    adjustTally(key, delta: -1)
                    groupsChanged = true
                } else { hiddenCount -= 1 }
            }
            collection.apply(FlowChange(cleared: false, removed: change.removed, upserted: []))
            if wasMaintaining { filtered.removeFlows(withIDs: change.removed) }
        }
        for flow in change.upserted {
            let old = collection.flow(id: flow.id), oldKey = old.flatMap(TallyKey.init), key = TallyKey(flow)
            if oldKey != key {
                if let oldKey { adjustTally(oldKey, delta: -1) }
                if let key { adjustTally(key, delta: 1) }
                groupsChanged = true
            }
            if old?.isHidden == true { hiddenCount -= 1 }
            if flow.isHidden { hiddenCount += 1 }
            collection.apply(FlowChange(cleared: false, upserted: [flow]))
        }
        if groupsChanged {
            hostGroups = FlowGrouping.groups(from: hostTally)
            appGroups = FlowGrouping.groups(from: appTally)
        }
        if !scopeExists {
            var next = filter
            next.scope = .all
            setFilter(next)
        } else if maintainsFiltered {
            if wasMaintaining { for flow in change.upserted { refilter(flow) } }
            else { filtered = collection.flows.filter(filter.matches) }
        } else if wasMaintaining { filtered = [] }
    }

    public mutating func setFilter(_ filter: FlowFilter) {
        guard filter != self.filter else { return }
        self.filter = filter
        filtered = maintainsFiltered ? collection.flows.filter(filter.matches) : []
    }

    private var maintainsFiltered: Bool { filter != FlowFilter() || hiddenCount > 0 }
    private var scopeExists: Bool {
        switch filter.scope {
        case .all: true
        case .host(let host): hostTally[host] != nil
        case .app(let name): appTally[name] != nil
        case .appHost(let app, let host): appHostTally[app]?[host] != nil
        }
    }
    private mutating func adjustTally(_ key: TallyKey, delta: Int) {
        Self.adjust(&hostTally, key.host, delta)
        Self.adjust(&appTally, key.app, delta)
        var hosts = appHostTally[key.app, default: [:]]
        Self.adjust(&hosts, key.host, delta)
        appHostTally[key.app] = hosts.isEmpty ? nil : hosts
    }
    private mutating func refilter(_ flow: Flow) {
        let index = filtered.insertionIndex(forID: flow.id)
        let isPresent = index < filtered.count && filtered[index].id == flow.id
        switch (isPresent, filter.matches(flow)) {
        case (true, true): filtered[index] = flow
        case (true, false): filtered.remove(at: index)
        case (false, true): filtered.insert(flow, at: index)
        case (false, false): break
        }
    }
    private static func adjust(_ tally: inout [String: Int], _ name: String, _ delta: Int) {
        let next = tally[name, default: 0] + delta
        tally[name] = next > 0 ? next : nil
    }
}
