import Foundation

struct RuleTree: Equatable {
  var groups: [RuleGroup], rules: [Rule]
  enum MoveVerdict { case allowed, intoSelf, tooDeep, tooManyRules, unknownTarget }
  enum Child: Equatable, Identifiable {
    case rule(UUID), group(UUID)
    var id: UUID { switch self { case .rule(let id), .group(let id): id } }
  }
  var allIDs: Set<UUID> { Set(rules.map(\.id)).union(groups.map(\.id)) }
  func rule(_ id: UUID) -> Rule? { rules.byID(id) }
  func group(_ id: UUID) -> RuleGroup? { groups.byID(id) }
  func isGroup(_ id: UUID) -> Bool { group(id) != nil }
  func children(of p: UUID?) -> [Child] {
    var ls = rules.enumerated().compactMap { $1.groupID == p ? ($1.order, false, $0, Child.rule($1.id)) : nil }
      + groups.enumerated().compactMap { $1.parentID == p ? ($1.order, true, $0, Child.group($1.id)) : nil }
    ls.sort { $0.0 != $1.0 ? $0.0 < $1.0 : ($0.1 != $1.1 ? !$0.1 : $0.2 < $1.2) }
    return ls.map(\.3)
  }
  func siblings(ofParent p: UUID?) -> [UUID] { children(of: p).map(\.id) }
  func parent(of id: UUID) -> UUID?? { group(id).map { .some($0.parentID) } ?? rule(id).map(\.groupID) }
  func ancestors(_ start: UUID?) -> [UUID] {
    var (out, nxt, s): ([UUID], UUID?, Int) = ([], start, 0)
    while let c = nxt, let g = group(c), s <= groups.count {
      out.append(c)
      (nxt, s) = (g.parentID, s + 1)
    }
    return out
  }
  func depth(ofGroup id: UUID) -> Int { ancestors(id).count }
  func isAnc(in ts: Set<UUID>, _ start: UUID?) -> Bool { ancestors(start).contains(where: ts.contains) }
  func height(_ id: UUID, _ s: Int = 0) -> Int { s <= groups.count ? 1 + (groups.filter { $0.parentID == id }.map { height($0.id, s + 1) }.max() ?? 0) : 1 }
  func subtree(_ id: UUID) -> (rules: [UUID], groups: [UUID]) {
    var (rs, gs, q, seen): ([UUID], [UUID], [UUID], Set<UUID>) = ([], [], [id], [])
    while let c = q.popLast() {
      guard seen.insert(c).inserted, group(c) != nil else { continue }
      gs.append(c)
      rs += rules.filter { $0.groupID == c }.map(\.id)
      q += groups.filter { $0.parentID == c }.map(\.id)
    }
    return (rs, gs)
  }
  func ruleIDs(inGroup id: UUID) -> [UUID] { subtree(id).rules }
  func subtreeCounts(of id: UUID) -> (enabled: Int, total: Int) {
    let ids = Set(ruleIDs(inGroup: id)), f = rules.filter { ids.contains($0.id) }
    return (f.filter(\.enabled).count, f.count)
  }
  func normalized() -> Self {
    var copy = self, slots: [UUID?: [Int]] = [:]
    for (i, r) in rules.enumerated() { slots[r.groupID, default: []].append(i) }
    let byID = Dictionary(rules.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    for (p, idxs) in slots {
      let seq = children(of: p).compactMap { if case .rule(let id) = $0 { byID[id] } else { nil } }
      if seq.count == idxs.count { for (i, r) in zip(idxs, seq) { copy.rules[i] = r } }
    }
    return copy
  }
  func effective(_ ids: [UUID]) -> [UUID] {
    var (ord, seen): ([UUID], Set<UUID>) = ([], [])
    func walk(_ p: UUID?) {
      for c in children(of: p) where seen.insert(c.id).inserted {
        ord.append(c.id)
        if case .group(let id) = c { walk(id) }
      }
    }
    walk(nil)
    let sel = Set(ids), pos = Dictionary(ord.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
    return sel.filter { pos[$0] != nil && parent(of: $0).map { !isAnc(in: sel, $0) } == true }.sorted { pos[$0]! < pos[$1]! }
  }
  func canMove(_ ids: [UUID], toParent p: UUID?, at idx: Int, limits l: RLim) -> MoveVerdict {
    guard !ids.isEmpty, ids.allSatisfy({ parent(of: $0) != nil }), p == nil || group(p!) != nil else { return .unknownTarget }
    let base = p.map { depth(ofGroup: $0) } ?? 0
    for id in effective(ids) where isGroup(id) {
      if isAnc(in: [id], p) { return .intoSelf }
      if base + height(id) > l.groupDepth { return .tooDeep }
    }
    return .allowed
  }
  @discardableResult mutating func move(_ ids: [UUID], toParent p: UUID?, at idx: Int, limits l: RLim) -> MoveVerdict {
    let v = canMove(ids, toParent: p, at: idx, limits: l)
    guard v == .allowed else { return v }
    let mv = effective(ids), mvS = Set(mv), aff: [UUID?] = [p] + mv.compactMap { parent(of: $0) }
    var target = children(of: p).filter { !mvS.contains($0.id) }
    let moved: [Child] = mv.map { isGroup($0) ? .group($0) : .rule($0) }
    target.insert(contentsOf: moved, at: min(max(idx, 0), target.count))
    for c in moved { set(c, parent: p) }
    var done = Set<UUID?>()
    for old in aff where done.insert(old).inserted { renumber(old, using: old == p ? target : children(of: old)) }
    return .allowed
  }
  mutating func set(_ c: Child, parent: UUID?? = nil, order: Int? = nil) {
    switch c {
    case .rule(let id):
      guard let i = rules.idx(id) else { return }
      if let parent { rules[i].groupID = parent }
      if let order { rules[i].order = order }
    case .group(let id):
      guard let i = groups.idx(id) else { return }
      if let parent { groups[i].parentID = parent }
      if let order { groups[i].order = order }
    }
  }
  mutating func renumber(_ p: UUID?, using seq: [Child]) { for (n, c) in seq.enumerated() { set(c, order: n) } }
  mutating func place(_ c: Child, in p: UUID?, at idx: Int) {
    var seq = children(of: p)
    seq.insert(c, at: min(max(idx, 0), seq.count))
    renumber(p, using: seq)
  }
  @discardableResult mutating func moveStep(_ id: UUID, by d: Int) -> Bool {
    guard d != 0, let p = parent(of: id) else { return false }
    var seq = children(of: p)
    guard let i = seq.idx(id), seq.indices.contains(i + d) else { return false }
    seq.insert(seq.remove(at: i), at: i + d)
    renumber(p, using: seq)
    return true
  }
  mutating func insertRule(_ r: Rule, inParent p: UUID?, at idx: Int) {
    var copy = r
    copy.groupID = p
    rules.append(copy)
    place(.rule(copy.id), in: p, at: idx)
  }
  mutating func addGroup(name: String, inParent p: UUID?, at idx: Int, limits l: RLim) -> UUID? {
    guard p == nil || group(p!) != nil, (p.map { depth(ofGroup: $0) } ?? 0) + 1 <= l.groupDepth else { return nil }
    let g = RuleGroup(name: name, enabled: true, parentID: p, order: 0)
    groups.append(g)
    place(.group(g.id), in: p, at: idx)
    return g.id
  }
  func duplicating(_ id: UUID, limits l: RLim) -> (tree: Self, newID: UUID)? {
    guard let pid = parent(of: id) else { return nil }
    var copy = self
    let newID: UUID
    if var d = rule(id) {
      guard rules.count + 1 <= l.ruleCount else { return nil }
      d.id = UUID()
      newID = d.id
      copy.rules.append(d)
    } else if let orig = group(id) {
      let inside = subtree(id)
      guard rules.count + inside.rules.count <= l.ruleCount else { return nil }
      let map = Dictionary(uniqueKeysWithValues: inside.groups.map { ($0, UUID()) })
      for old in inside.groups {
        guard var d = group(old) else { continue }
        d.id = map[old]!
        if old != id, let p = d.parentID { d.parentID = map[p] }
        copy.groups.append(d)
      }
      for rid in inside.rules {
        guard var d = rule(rid) else { continue }
        (d.id, d.groupID) = (UUID(), d.groupID.flatMap { map[$0] })
        copy.rules.append(d)
      }
      newID = map[orig.id]!
    } else { return nil }
    var seq = children(of: pid)
    seq.insert(isGroup(id) ? .group(newID) : .rule(newID), at: (seq.idx(id) ?? seq.count - 1) + 1)
    copy.renumber(pid, using: seq)
    return (copy, newID)
  }
  func removing(_ ids: [UUID]) -> (tree: Self, removedRules: Int, removedGroups: Int) {
    var (rs, gs, aff): (Set<UUID>, Set<UUID>, [UUID?]) = ([], [], [])
    for id in effective(ids) {
      if let o = parent(of: id) { aff.append(o) }
      if isGroup(id) {
        let sub = subtree(id)
        rs.formUnion(sub.rules)
        gs.formUnion(sub.groups)
      } else { rs.insert(id) }
    }
    var res = self
    res.rules.removeAll { rs.contains($0.id) }
    res.groups.removeAll { gs.contains($0.id) }
    var done = Set<UUID?>()
    for p in aff where done.insert(p).inserted && (p.map { !gs.contains($0) } ?? true) { res.renumber(p, using: res.children(of: p)) }
    return (res, rs.count, gs.count)
  }
}
struct RuleOutlineRow: Identifiable, Equatable {
  enum Item: Equatable { case group(RuleGroup), rule(Rule) }
  var item: Item, depth: Int
  var parentID: UUID?
  var isExpandable: Bool
  var counts: (enabled: Int, total: Int)?
  var id: UUID { switch item { case .group(let g): g.id case .rule(let r): r.id } }
  static func == (l: Self, r: Self) -> Bool {
    l.item == r.item && l.depth == r.depth && l.parentID == r.parentID && l.isExpandable == r.isExpandable && l.counts?.enabled == r.counts?.enabled && l.counts?.total == r.counts?.total
  }
}
struct RuleOutline: Equatable {
  var rows: [RuleOutlineRow], isFiltered: Bool
  init(tree: RuleTree, expanded: Set<UUID>, onlyEnabled: Bool, query: String, searchFields: (Rule) -> [String]) {
    let q = query.trimmedLines, filt = onlyEnabled || !q.isEmpty
    isFiltered = filt
    func rShown(_ r: Rule) -> Bool { (!onlyEnabled || r.enabled) && (q.isEmpty || searchFields(r).contains { $0.localizedCaseInsensitiveContains(q) }) }
    let byID = Dictionary(tree.groups.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    var shown: [UUID: Bool] = [:], rs: [RuleOutlineRow] = [], vis = Set<UUID>()
    func gShown(_ id: UUID, _ s: Int = 0) -> Bool {
      if let k = shown[id] { return k }
      guard s <= tree.groups.count, let g = byID[id] else { return false }
      let r = !filt || (!q.isEmpty && g.name.localizedCaseInsensitiveContains(q) && (!onlyEnabled || g.enabled))
        || tree.rules.contains { $0.groupID == id && rShown($0) } || tree.groups.contains { $0.parentID == id && gShown($0.id, s + 1) }
      shown[id] = r
      return r
    }
    func walk(_ p: UUID?, _ d: Int) {
      for id in tree.siblings(ofParent: p) where vis.insert(id).inserted {
        if let g = byID[id] {
          guard gShown(id) else { continue }
          rs.append(.init(item: .group(g), depth: d, parentID: p, isExpandable: true, counts: tree.subtreeCounts(of: id)))
          if filt || expanded.contains(id) { walk(id, d + 1) }
        } else if let r = tree.rule(id), rShown(r) { rs.append(.init(item: .rule(r), depth: d, parentID: p, isExpandable: false, counts: nil)) }
      }
    }
    walk(nil, 0)
    rows = rs
  }
}
@MainActor final class RuleOutlineCache {
  struct Key: Equatable { var revision: UInt64, expanded: Set<UUID>, onlyEnabled: Bool, query: String }
  var last: (key: Key, outline: RuleOutline)?
  func outline(for k: Key, build: () -> RuleOutline) -> RuleOutline {
    if let last, last.key == k { return last.outline }
    let o = build()
    last = (k, o)
    return o
  }
}
enum RuleOutlineCommands {
  static func availability(selection sel: [UUID], tree t: RuleTree, canMutate: Bool, liveBreakpoints: Bool) -> (canDuplicate: Bool, canDelete: Bool, canToggle: Bool, canOpen: Bool, canMoveUp: Bool, canMoveDown: Bool) {
    let ids = knownSelection(sel, tree: t)
    guard canMutate, !ids.isEmpty else { return (false, false, false, false, false, false) }
    let one = ids.count == 1 ? ids[0] : nil
    var (up, down) = (false, false)
    if let one, let p = t.parent(of: one), let i = t.siblings(ofParent: p).firstIndex(of: one) { (up, down) = (i > 0, i < t.siblings(ofParent: p).count - 1) }
    let blk = toggleTarget(selection: ids, tree: t) && !liveBreakpoints && ids.contains { t.rule($0).map { !$0.enabled && $0.containsBreakpoint } ?? false }
    return (one != nil, true, !blk, one.map { t.rule($0) != nil } ?? false, up, down)
  }
  static func canCreate(canMutate: Bool) -> Bool { canMutate }
  static func knownSelection(_ sel: [UUID], tree t: RuleTree) -> [UUID] {
    var seen = Set<UUID>()
    let p = t.allIDs
    return sel.filter { p.contains($0) && seen.insert($0).inserted }
  }
  static func toggleTarget(selection sel: [UUID], tree t: RuleTree) -> Bool { knownSelection(sel, tree: t).contains { (t.rule($0)?.enabled ?? t.group($0)?.enabled) == false } }
  static func newItemParent(selection sel: [UUID], tree t: RuleTree) -> UUID? {
    let ids = knownSelection(sel, tree: t)
    return ids.count == 1 ? RuleRowMenu.newItemParent(for: ids[0], tree: t) : nil
  }
}
enum RuleOutlineDrop {
  static let pasteboardType = "com.proxywoman.rules.items"
  struct Target: Equatable {
    var parent: UUID?
    var tableIndex, insertionIndex: Int
  }
  static func pasteboardString(_ id: UUID) -> String { id.uuidString }
  static func ids(fromPasteboardStrings ss: [String]) -> [UUID] { ss.compactMap(UUID.init(uuidString:)) }
  static func target(proposedItem item: UUID?, childIndex ci: Int, moving: [UUID], tree t: RuleTree) -> Target? {
    guard !moving.isEmpty else { return nil }
    var (p, slot): (UUID?, Int) = (nil, ci)
    if let item {
      if t.group(item) != nil {
        p = item
        if slot < 0 { slot = t.siblings(ofParent: item).count }
      } else if let r = t.rule(item) {
        p = r.groupID
        slot = (t.siblings(ofParent: p).firstIndex(of: item) ?? -1) + 1
      } else { return nil }
    } else if slot < 0 { slot = t.siblings(ofParent: nil).count }
    let sibs = t.siblings(ofParent: p), mvS = Set(moving)
    slot = min(max(slot, 0), sibs.count)
    return .init(parent: p, tableIndex: slot, insertionIndex: slot - sibs.prefix(slot).filter(mvS.contains).count)
  }
  static func verdict(proposedItem item: UUID?, childIndex ci: Int, moving: [UUID], tree t: RuleTree, limits l: RLim) -> RuleTree.MoveVerdict {
    target(proposedItem: item, childIndex: ci, moving: moving, tree: t).map { t.canMove(moving, toParent: $0.parent, at: $0.insertionIndex, limits: l) } ?? .unknownTarget
  }
}
enum RuleOutlinePresentation {
  static func actionText(of r: Rule, assetName: (UUID) -> String?) -> String {
    guard r.actions.count > 1, let f = r.actions.first else { return RulePresentation.actionSummary(of: r, assetName: assetName) }
    var head = r
    head.actions = [f]
    return rtr("outline.moreActions", RulePresentation.actionSummary(of: head, assetName: assetName), r.actions.count)
  }
  static func deleteQuestion(for ids: [UUID], tree t: RuleTree) -> String? {
    let rem = t.removing(ids)
    guard rem.removedRules + rem.removedGroups > 0 else { return nil }
    let chosen = Array(Set(ids.filter(t.allIDs.contains)))
    if chosen.count == 1, let id = chosen.first {
      if let r = t.rule(id) { return rtr("outline.delete.rule", RulePresentation.displayName(r.name)) }
      if let g = t.group(id) { return rtr("outline.delete.group", g.name, rem.removedRules) }
    }
    return rtr("outline.delete.multiple", chosen.count, rem.removedRules)
  }
}
enum RuleRowMenuItem: String, CaseIterable {
  case moveUp, moveDown, addGroup, addRule, duplicate, rename, editNote, delete
  var titleKey: String { "rules.row.\(rawValue)" }
}
struct RuleRowMenuEntry: Equatable { var item: RuleRowMenuItem, isEnabled: Bool }
enum RuleRowMenu {
  static func entries(for id: UUID, tree t: RuleTree, canMutate: Bool, isReadOnly: Bool) -> [RuleRowMenuEntry] {
    let r = t.rule(id), g = r == nil ? t.group(id) : nil
    guard r != nil || g != nil else { return [] }
    let sibs = t.siblings(ofParent: r?.groupID ?? g?.parentID), idx = sibs.firstIndex(of: id)
    let items: [RuleRowMenuItem] = [.moveUp, .moveDown, .addGroup, .addRule, .duplicate, r != nil ? .editNote : .rename, .delete]
    return items.map { it in
      let on = it == .duplicate ? canMutate : it == .moveUp ? (canMutate && !isReadOnly && (idx ?? 0) > 0)
        : it == .moveDown ? (canMutate && !isReadOnly && idx.map { $0 < sibs.count - 1 } == true) : (canMutate && !isReadOnly)
      return .init(item: it, isEnabled: on)
    }
  }
  static func newItemParent(for id: UUID, tree t: RuleTree) -> UUID? { t.rule(id)?.groupID ?? (t.group(id) != nil ? id : nil) }
}
struct RuleCard: Equatable {
  var title, summary: String
  var hitBadge: String?
  var isEnabled, isReadOnly: Bool
  var helpText: String { [summary, hitBadge].compactMap { $0 }.joined(separator: "\n") }
}
struct GroupCard: Equatable { var title, countText: String, isEnabled: Bool }
enum RuleCardPresentation {
  static func card(for r: Rule, hits: Int, isReadOnly: Bool, assetName: (UUID) -> String?) -> RuleCard {
    .init(title: RulePresentation.displayName(r.name), summary: rtr("card.summary", RulePresentation.matchSummary(of: r), RuleOutlinePresentation.actionText(of: r, assetName: assetName)),
      hitBadge: hits > 0 ? rtr("card.hits", hits) : nil, isEnabled: r.enabled, isReadOnly: isReadOnly)
  }
  static func group(_ g: RuleGroup, counts: (enabled: Int, total: Int)) -> GroupCard {
    .init(title: RulePresentation.displayName(g.name), countText: rtr("card.groupCount", counts.enabled, counts.total), isEnabled: g.enabled)
  }
}
