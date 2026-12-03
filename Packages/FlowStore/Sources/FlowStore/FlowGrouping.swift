import Foundation

public struct FlowCollection: Sendable {
    public private(set) var flows: [Flow] = []
    public init() {}
    public mutating func apply(_ change: FlowChange) {
        if change.cleared { flows.removeAll() }
        flows.removeFlows(withIDs: change.removed)
        change.upserted.forEach { upsert($0) }
    }
    mutating func upsert(_ flow: Flow) {
        let i = flows.insertionIndex(forID: flow.id)
        if i < flows.count && flows[i].id == flow.id { flows[i] = flow } else { flows.insert(flow, at: i) }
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
        guard let low = ids.min(), let high = ids.max() else { return }
        let range = insertionIndex(forID: low)..<insertionIndex(forID: high + 1)
        guard !range.isEmpty else { return }
        let removed = Set(ids)
        replaceSubrange(range, with: self[range].filter { !removed.contains($0.id) })
    }
    public func index(ofID id: Int) -> Int? {
        let i = insertionIndex(forID: id)
        return i < count && self[i].id == id ? i : nil
    }
}

public struct GroupCount: Sendable, Hashable {
    public var name: String
    public var count: Int
    public init(name: String, count: Int) { (self.name, self.count) = (name, count) }
}

public enum FlowGrouping {
    public static let unknownApp = "未知"
    static func appName(of flow: Flow) -> String { flow.client?.name ?? unknownApp }
    public static func hosts(_ flows: [Flow]) -> [GroupCount] { counts(flows.lazy.map(\.host)) }
    public static func apps(_ flows: [Flow]) -> [GroupCount] { counts(flows.lazy.map(appName(of:))) }
    public static func hosts(_ flows: [Flow], ofApp app: String) -> [GroupCount] { counts(flows.lazy.filter { appName(of: $0) == app }.map(\.host)) }
    static func groups(from tally: [String: Int]) -> [GroupCount] { tally.map { GroupCount(name: $0.key, count: $0.value) }.sorted { $0.name < $1.name } }
    private static func counts(_ names: some Sequence<String>) -> [GroupCount] { groups(from: names.reduce(into: [:]) { $0[$1, default: 0] += 1 }) }
}

public struct FlowListState: Sendable {
    public private(set) var collection = FlowCollection()
    public private(set) var filter = FlowFilter()
    public private(set) var hostGroups: [GroupCount] = [], appGroups: [GroupCount] = []
    public private(set) var hiddenCount = 0
    private var filtered: [Flow] = [], hostTally: [String: Int] = [:], appTally: [String: Int] = [:], appHostTally: [String: [String: Int]] = [:]
    public init() {}
    public var visible: [Flow] { maintainsFiltered ? filtered : collection.flows }
    public func hostGroups(ofApp app: String) -> [GroupCount] { appHostTally[app].map(FlowGrouping.groups(from:)) ?? [] }
    private static func tallyKey(_ flow: Flow) -> (host: String, app: String)? { flow.isHidden ? nil : (flow.host, FlowGrouping.appName(of: flow)) }
    public mutating func apply(_ change: FlowChange) {
        let wasMaintaining = maintainsFiltered
        if change.cleared {
            collection.apply(FlowChange(cleared: true, upserted: []))
            (filtered, hostTally, appTally, appHostTally, hiddenCount) = ([], [:], [:], [:], 0)
        }
        var groupsChanged = change.cleared
        if !change.removed.isEmpty {
            for id in change.removed {
                guard let old = collection.flow(id: id) else { continue }
                if let key = Self.tallyKey(old) {
                    adjustTally(key, delta: -1)
                    groupsChanged = true
                } else { hiddenCount -= 1 }
            }
            collection.apply(FlowChange(cleared: false, removed: change.removed, upserted: []))
            if wasMaintaining { filtered.removeFlows(withIDs: change.removed) }
        }
        for flow in change.upserted {
            let old = collection.flow(id: flow.id), oldKey = old.flatMap(Self.tallyKey), key = Self.tallyKey(flow)
            if oldKey?.host != key?.host || oldKey?.app != key?.app {
                if let oldKey { adjustTally(oldKey, delta: -1) }
                if let key { adjustTally(key, delta: 1) }
                groupsChanged = true
            }
            hiddenCount += (flow.isHidden ? 1 : 0) - (old?.isHidden == true ? 1 : 0)
            collection.upsert(flow)
        }
        if groupsChanged { (hostGroups, appGroups) = (FlowGrouping.groups(from: hostTally), FlowGrouping.groups(from: appTally)) }
        if !scopeExists {
            var next = filter
            next.scope = .all
            setFilter(next)
        } else if maintainsFiltered {
            if wasMaintaining { change.upserted.forEach { refilter($0) } } else { filtered = collection.flows.filter(filter.matches) }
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
        case .host(let h): hostTally[h] != nil
        case .app(let a): appTally[a] != nil
        case .appHost(let a, let h): appHostTally[a]?[h] != nil
        }
    }
    private mutating func adjustTally(_ key: (host: String, app: String), delta: Int) {
        func bump(_ dict: inout [String: Int], _ name: String) {
            let next = dict[name, default: 0] + delta
            dict[name] = next > 0 ? next : nil
        }
        bump(&hostTally, key.host)
        bump(&appTally, key.app)
        var hosts = appHostTally[key.app, default: [:]]
        bump(&hosts, key.host)
        appHostTally[key.app] = hosts.isEmpty ? nil : hosts
    }
    private mutating func refilter(_ flow: Flow) {
        let i = filtered.insertionIndex(forID: flow.id), present = i < filtered.count && filtered[i].id == flow.id
        switch (present, filter.matches(flow)) {
        case (true, true): filtered[i] = flow
        case (true, false): filtered.remove(at: i)
        case (false, true): filtered.insert(flow, at: i)
        case (false, false): break
        }
    }
}
