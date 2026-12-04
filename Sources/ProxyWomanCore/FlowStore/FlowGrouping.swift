import Foundation
struct FlowCollection {
  var flows: [Flow] = []
  mutating func apply(_ c: FlowChange) {
    if c.cleared { flows.removeAll() }
    flows.removeFlows(withIDs: c.removed)
    c.upserted.forEach { upsert($0) }
  }
  mutating func upsert(_ f: Flow) {
    let i = flows.insertionIndex(forID: f.id)
    if i < flows.count && flows[i].id == f.id { flows[i] = f } else { flows.insert(f, at: i) }
  }
  func flow(id: Int) -> Flow? { flows.index(ofID: id).map { flows[$0] } }
}
extension [Flow] {
  func insertionIndex(forID id: Int) -> Int { bsearch(0, count) { self[$0].id < id } }
  mutating func removeFlows(withIDs ids: [Int]) {
    guard let lo = ids.min(), let hi = ids.max() else { return }
    let r = insertionIndex(forID: lo)..<insertionIndex(forID: hi + 1), rm = Set(ids)
    if !r.isEmpty { replaceSubrange(r, with: self[r].filter { !rm.contains($0.id) }) }
  }
  func index(ofID id: Int) -> Int? { { $0 < count && self[$0].id == id ? $0 : nil }(insertionIndex(forID: id)) }
}
public struct GroupCount: Sendable, Hashable { var name: String, count: Int }
enum FlowGrouping {
  static let unknownApp = "未知"
  static func appName(of f: Flow) -> String { f.client?.name ?? unknownApp }
  static func hosts(_ fs: [Flow]) -> [GroupCount] { counts(fs.lazy.map(\.host)) }
  static func apps(_ fs: [Flow]) -> [GroupCount] { counts(fs.lazy.map(appName(of:))) }
  static func hosts(_ fs: [Flow], ofApp a: String) -> [GroupCount] { counts(fs.lazy.filter { appName(of: $0) == a }.map(\.host)) }
  static func groups(from t: [String: Int]) -> [GroupCount] { t.map { GroupCount(name: $0.key, count: $0.value) }.sorted { $0.name < $1.name } }
  static func counts(_ ns: some Sequence<String>) -> [GroupCount] { groups(from: ns.reduce(into: [:]) { $0[$1, default: 0] += 1 }) }
}
struct FlowListState {
  var collection = FlowCollection(), filter = FlowFilter(), hostGroups: [GroupCount] = [], appGroups: [GroupCount] = [], hiddenCount = 0
  var filt: [Flow] = [], ht: [String: Int] = [:], at: [String: Int] = [:], aht: [String: [String: Int]] = [:]
  var visible: [Flow] { active ? filt : collection.flows }
  func hostGroups(ofApp a: String) -> [GroupCount] { aht[a].map(FlowGrouping.groups(from:)) ?? [] }
  static func key(_ f: Flow) -> (h: String, a: String)? { f.isHidden ? nil : (f.host, FlowGrouping.appName(of: f)) }
  mutating func apply(_ c: FlowChange) {
    let had = active
    if c.cleared { (collection.flows, filt, ht, at, aht, hiddenCount) = ([], [], [:], [:], [:], 0) }
    var dirty = c.cleared || !c.removed.isEmpty
    for id in c.removed {
      guard let old = collection.flow(id: id) else { continue }
      if let k = Self.key(old) { bump(k, -1) } else { hiddenCount -= 1 }
    }
    collection.flows.removeFlows(withIDs: c.removed)
    if had { filt.removeFlows(withIDs: c.removed) }
    for f in c.upserted {
      let old = collection.flow(id: f.id), ok = old.flatMap(Self.key), k = Self.key(f)
      if ok?.h != k?.h || ok?.a != k?.a {
        if let ok { bump(ok, -1) }
        if let k { bump(k, 1) }
        dirty = true
      }
      hiddenCount += (f.isHidden ? 1 : 0) - (old?.isHidden == true ? 1 : 0)
      collection.upsert(f)
    }
    if dirty { (hostGroups, appGroups) = (FlowGrouping.groups(from: ht), FlowGrouping.groups(from: at)) }
    if !scopeOK {
      filter.scope = .all
      filt = active ? collection.flows.filter(filter.matches) : []
    } else if active { if had { c.upserted.forEach { refilter($0) } } else { filt = collection.flows.filter(filter.matches) } }
    else if had { filt = [] }
  }
  mutating func setFilter(_ f: FlowFilter) {
    guard f != filter else { return }
    filter = f
    filt = active ? collection.flows.filter(filter.matches) : []
  }
  var active: Bool { filter != FlowFilter() || hiddenCount > 0 }
  var scopeOK: Bool { switch filter.scope { case .all: true case .host(let h): ht[h] != nil case .app(let a): at[a] != nil case .appHost(let a, let h): aht[a]?[h] != nil } }
  mutating func bump(_ k: (h: String, a: String), _ d: Int) {
    func add(_ m: inout [String: Int], _ n: String) { m[n] = m[n, default: 0] + d > 0 ? m[n, default: 0] + d : nil }
    add(&ht, k.h)
    add(&at, k.a)
    add(&aht[k.a, default: [:]], k.h)
    if aht[k.a]?.isEmpty == true { aht[k.a] = nil }
  }
  mutating func refilter(_ f: Flow) {
    let i = filt.insertionIndex(forID: f.id), has = i < filt.count && filt[i].id == f.id
    switch (has, filter.matches(f)) { case (true, true): filt[i] = f case (true, false): filt.remove(at: i) case (false, true): filt.insert(f, at: i) case (false, false): break }
  }
}
