import Foundation
import Localization
import RulesEngine

public struct RuleTree: Equatable, Sendable {
    public var groups: [RuleGroup]
    public var rules: [Rule]
    public enum MoveVerdict: Equatable, Sendable { case allowed, intoSelf, tooDeep, tooManyRules, unknownTarget }
    private enum Child: Equatable {
        case rule(UUID), group(UUID)
        var id: UUID {
            switch self {
            case .rule(let id), .group(let id): id
            }
        }
    }
    private func children(of parent: UUID?) -> [Child] {
        var entries: [(order: Int, isGroup: Bool, pos: Int, child: Child)] = []
        for (pos, r) in rules.enumerated() where r.groupID == parent { entries.append((r.order, false, pos, .rule(r.id))) }
        for (pos, g) in groups.enumerated() where g.parentID == parent { entries.append((g.order, true, pos, .group(g.id))) }
        entries.sort { $0.order != $1.order ? $0.order < $1.order : ($0.isGroup != $1.isGroup ? !$0.isGroup : $0.pos < $1.pos) }
        return entries.map(\.child)
    }
    public func siblings(ofParent parent: UUID?) -> [UUID] { children(of: parent).map(\.id) }
    private func group(_ id: UUID) -> RuleGroup? { groups.first { $0.id == id } }
    private func isGroup(_ id: UUID) -> Bool { groups.contains { $0.id == id } }
    func parent(of id: UUID) -> UUID?? {
        if let g = group(id) { return .some(g.parentID) }
        return rules.first(where: { $0.id == id }).map(\.groupID)
    }
    public func depth(ofGroup id: UUID) -> Int {
        var (depth, next, steps): (Int, UUID?, Int) = (0, id, 0)
        while let cur = next, let found = group(cur), steps <= groups.count {
            (depth, next, steps) = (depth + 1, found.parentID, steps + 1)
        }
        return depth
    }
    private func isSelfOrAncestor(in targets: Set<UUID>, startingAt start: UUID?) -> Bool {
        var (next, steps) = (start, 0)
        while let cur = next, steps <= groups.count {
            if targets.contains(cur) { return true }
            (next, steps) = (group(cur)?.parentID, steps + 1)
        }
        return false
    }
    private func height(ofGroup id: UUID, steps: Int = 0) -> Int {
        steps <= groups.count ? 1 + (groups.filter { $0.parentID == id }.map { height(ofGroup: $0.id, steps: steps + 1) }.max() ?? 0) : 1
    }
    private func subtree(ofGroup id: UUID) -> (rules: [UUID], groups: [UUID]) {
        var (ruleIDs, groupIDs, queue, seen): ([UUID], [UUID], [UUID], Set<UUID>) = ([], [], [id], [])
        while let cur = queue.popLast() {
            guard seen.insert(cur).inserted, group(cur) != nil else { continue }
            groupIDs.append(cur)
            ruleIDs += rules.filter { $0.groupID == cur }.map(\.id)
            queue += groups.filter { $0.parentID == cur }.map(\.id)
        }
        return (ruleIDs, groupIDs)
    }
    public func ruleIDs(inGroup id: UUID) -> [UUID] { subtree(ofGroup: id).rules }
    public func subtreeCounts(of groupID: UUID) -> (enabled: Int, total: Int) {
        let ids = Set(subtree(ofGroup: groupID).rules)
        let found = rules.filter { ids.contains($0.id) }
        return (found.filter(\.enabled).count, found.count)
    }
    public func normalized() -> RuleTree {
        var copy = self
        var slots: [UUID?: [Int]] = [:]
        for (i, r) in rules.enumerated() { slots[r.groupID, default: []].append(i) }
        let byID = Dictionary(rules.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (parent, indices) in slots {
            let seq = children(of: parent).compactMap { if case .rule(let id) = $0 { byID[id] } else { nil } }
            guard seq.count == indices.count else { continue }
            for (i, rule) in zip(indices, seq) { copy.rules[i] = rule }
        }
        return copy
    }
    private func displayOrder() -> [UUID] {
        var (result, seen): ([UUID], Set<UUID>) = ([], [])
        func walk(_ parent: UUID?) {
            for child in children(of: parent) where seen.insert(child.id).inserted {
                result.append(child.id)
                if case .group(let id) = child { walk(id) }
            }
        }
        walk(nil)
        return result
    }
    private func effectiveSelection(_ ids: [UUID]) -> [UUID] {
        let selected = Set(ids)
        let pos = Dictionary(displayOrder().enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return selected.filter { id in
            guard pos[id] != nil, let parentID = parent(of: id) else { return false }
            return !isSelfOrAncestor(in: selected, startingAt: parentID)
        }.sorted { pos[$0]! < pos[$1]! }
    }
    public func canMove(_ ids: [UUID], toParent parent: UUID?, at index: Int, limits: RulesLimits) -> MoveVerdict {
        guard !ids.isEmpty, ids.allSatisfy({ self.parent(of: $0) != nil }) else { return .unknownTarget }
        if let parent, group(parent) == nil { return .unknownTarget }
        let (moving, base) = (effectiveSelection(ids), parent.map { depth(ofGroup: $0) } ?? 0)
        for id in moving where isGroup(id) { if isSelfOrAncestor(in: [id], startingAt: parent) { return .intoSelf } }
        for id in moving where isGroup(id) { if base + height(ofGroup: id) > limits.groupDepth { return .tooDeep } }
        return .allowed
    }
    @discardableResult public mutating func move(_ ids: [UUID], toParent parent: UUID?, at index: Int, limits: RulesLimits) -> MoveVerdict {
        let verdict = canMove(ids, toParent: parent, at: index, limits: limits)
        guard verdict == .allowed else { return verdict }
        let moving = effectiveSelection(ids)
        let movingSet = Set(moving)
        let affected: [UUID?] = [parent] + moving.compactMap { self.parent(of: $0) }
        var target = children(of: parent).filter { !movingSet.contains($0.id) }
        let moved: [Child] = moving.map { isGroup($0) ? .group($0) : .rule($0) }
        target.insert(contentsOf: moved, at: min(max(index, 0), target.count))
        for child in moved {
            switch child {
            case .rule(let id): if let i = rules.firstIndex(where: { $0.id == id }) { rules[i].groupID = parent }
            case .group(let id): if let i = groups.firstIndex(where: { $0.id == id }) { groups[i].parentID = parent }
            }
        }
        var done = Set<UUID?>()
        for old in affected where done.insert(old).inserted { renumber(old, using: old == parent ? target : children(of: old)) }
        return .allowed
    }
    private mutating func renumber(_ parent: UUID?, using sequence: [Child]) {
        for (number, child) in sequence.enumerated() {
            switch child {
            case .rule(let id): if let i = rules.firstIndex(where: { $0.id == id }) { rules[i].order = number }
            case .group(let id): if let i = groups.firstIndex(where: { $0.id == id }) { groups[i].order = number }
            }
        }
    }
    @discardableResult public mutating func moveStep(_ id: UUID, by delta: Int) -> Bool {
        guard delta != 0, let parentID = parent(of: id) else { return false }
        var seq = children(of: parentID)
        guard let index = seq.firstIndex(where: { $0.id == id }), seq.indices.contains(index + delta) else { return false }
        seq.insert(seq.remove(at: index), at: index + delta)
        renumber(parentID, using: seq)
        return true
    }
    public mutating func insertRule(_ rule: Rule, inParent parent: UUID?, at index: Int) {
        var rule = rule
        rule.groupID = parent
        var seq = children(of: parent)
        rules.append(rule)
        seq.insert(.rule(rule.id), at: min(max(index, 0), seq.count))
        renumber(parent, using: seq)
    }
    public mutating func addGroup(name: String, inParent parent: UUID?, at index: Int, limits: RulesLimits) -> UUID? {
        if let parent, group(parent) == nil { return nil }
        guard (parent.map { depth(ofGroup: $0) } ?? 0) + 1 <= limits.groupDepth else { return nil }
        let new = RuleGroup(name: name, enabled: true, parentID: parent, order: 0)
        var seq = children(of: parent)
        groups.append(new)
        seq.insert(.group(new.id), at: min(max(index, 0), seq.count))
        renumber(parent, using: seq)
        return new.id
    }
    public func duplicating(_ id: UUID, limits: RulesLimits) -> (tree: RuleTree, newID: UUID)? {
        guard let parentID = parent(of: id) else { return nil }
        var copy = self
        let newID: UUID
        if let original = rules.first(where: { $0.id == id }) {
            guard rules.count + 1 <= limits.ruleCount else { return nil }
            var dup = original
            dup.id = UUID()
            newID = dup.id
            copy.rules.append(dup)
        } else if let original = group(id) {
            let inside = subtree(ofGroup: id)
            guard rules.count + inside.rules.count <= limits.ruleCount else { return nil }
            let mapping = Dictionary(uniqueKeysWithValues: inside.groups.map { ($0, UUID()) })
            for old in inside.groups {
                guard var dup = group(old) else { continue }
                dup.id = mapping[old]!
                if old != id, let parent = dup.parentID { dup.parentID = mapping[parent] }
                copy.groups.append(dup)
            }
            for ruleID in inside.rules {
                guard var dup = rules.first(where: { $0.id == ruleID }) else { continue }
                (dup.id, dup.groupID) = (UUID(), dup.groupID.flatMap { mapping[$0] })
                copy.rules.append(dup)
            }
            newID = mapping[original.id]!
        } else { return nil }
        var seq = children(of: parentID)
        seq.insert(isGroup(id) ? .group(newID) : .rule(newID), at: (seq.firstIndex { $0.id == id } ?? seq.count - 1) + 1)
        copy.renumber(parentID, using: seq)
        return (copy, newID)
    }
    public func removing(_ ids: [UUID]) -> (tree: RuleTree, removedRules: Int, removedGroups: Int) {
        let roots = effectiveSelection(ids)
        var (ruleIDs, groupIDs, affected): (Set<UUID>, Set<UUID>, [UUID?]) = ([], [], [])
        for id in roots {
            if let outer = parent(of: id) { affected.append(outer) }
            if isGroup(id) {
                let inside = subtree(ofGroup: id)
                ruleIDs.formUnion(inside.rules)
                groupIDs.formUnion(inside.groups)
            } else { ruleIDs.insert(id) }
        }
        var result = self
        result.rules.removeAll { ruleIDs.contains($0.id) }
        result.groups.removeAll { groupIDs.contains($0.id) }
        var done = Set<UUID?>()
        for parent in affected where done.insert(parent).inserted {
            if let parent, groupIDs.contains(parent) { continue }
            result.renumber(parent, using: result.children(of: parent))
        }
        return (result, ruleIDs.count, groupIDs.count)
    }
}

public struct RuleOutlineRow: Identifiable, Equatable, Sendable {
    public enum Item: Equatable, Sendable { case group(RuleGroup), rule(Rule) }
    public var item: Item
    public var depth: Int
    public var parentID: UUID?
    public var isExpandable: Bool
    public var counts: (enabled: Int, total: Int)?
    public var id: UUID {
        switch item {
        case .group(let g): g.id
        case .rule(let r): r.id
        }
    }
    public static func == (lhs: RuleOutlineRow, rhs: RuleOutlineRow) -> Bool {
        lhs.item == rhs.item && lhs.depth == rhs.depth && lhs.parentID == rhs.parentID
            && lhs.isExpandable == rhs.isExpandable && lhs.counts?.enabled == rhs.counts?.enabled && lhs.counts?.total == rhs.counts?.total
    }
}

public struct RuleOutline: Equatable, Sendable {
    public var rows: [RuleOutlineRow]
    public var isFiltered: Bool
    public init(tree: RuleTree, expanded: Set<UUID>, onlyEnabled: Bool, query: String, searchFields: (Rule) -> [String]) {
        let needle = query.trimmedLines
        let filtered = onlyEnabled || !needle.isEmpty
        isFiltered = filtered
        func ruleShown(_ rule: Rule) -> Bool {
            (!onlyEnabled || rule.enabled) && (needle.isEmpty || searchFields(rule).contains { $0.localizedCaseInsensitiveContains(needle) })
        }
        let groupsByID = Dictionary(tree.groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var shown: [UUID: Bool] = [:]
        func groupShown(_ id: UUID, steps: Int = 0) -> Bool {
            if let known = shown[id] { return known }
            guard steps <= tree.groups.count, let group = groupsByID[id] else { return false }
            let result = !filtered
                || (!needle.isEmpty && group.name.localizedCaseInsensitiveContains(needle) && (!onlyEnabled || group.enabled))
                || tree.rules.contains(where: { $0.groupID == id && ruleShown($0) })
                || tree.groups.contains(where: { $0.parentID == id && groupShown($0.id, steps: steps + 1) })
            shown[id] = result
            return result
        }
        var (rows, visited): ([RuleOutlineRow], Set<UUID>) = ([], [])
        func walk(_ parent: UUID?, depth: Int) {
            for id in tree.siblings(ofParent: parent) where visited.insert(id).inserted {
                if let group = groupsByID[id] {
                    guard groupShown(id) else { continue }
                    rows.append(RuleOutlineRow(item: .group(group), depth: depth, parentID: parent, isExpandable: true, counts: tree.subtreeCounts(of: id)))
                    if filtered || expanded.contains(id) { walk(id, depth: depth + 1) }
                } else if let rule = tree.rules.first(where: { $0.id == id }), ruleShown(rule) {
                    rows.append(RuleOutlineRow(item: .rule(rule), depth: depth, parentID: parent, isExpandable: false, counts: nil))
                }
            }
        }
        walk(nil, depth: 0)
        self.rows = rows
    }
}

@MainActor public final class RuleOutlineCache {
    public struct Key: Equatable, Sendable {
        public var revision: UInt64
        public var expanded: Set<UUID>
        public var onlyEnabled: Bool
        public var query: String
        public init(revision: UInt64, expanded: Set<UUID>, onlyEnabled: Bool, query: String) {
            (self.revision, self.expanded, self.onlyEnabled, self.query) = (revision, expanded, onlyEnabled, query)
        }
    }
    private var last: (key: Key, outline: RuleOutline)?
    public init() {}
    public func outline(for key: Key, build: () -> RuleOutline) -> RuleOutline {
        if let last, last.key == key { return last.outline }
        let outline = build()
        last = (key, outline)
        return outline
    }
}

public enum RuleOutlineCommands {
    public static func availability(
        selection: [UUID], tree: RuleTree, canMutate: Bool, liveBreakpoints: Bool
    ) -> (canDuplicate: Bool, canDelete: Bool, canToggle: Bool, canOpen: Bool, canMoveUp: Bool, canMoveDown: Bool) {
        let ids = knownSelection(selection, tree: tree)
        guard canMutate, !ids.isEmpty else { return (false, false, false, false, false, false) }
        let single = ids.count == 1 ? ids[0] : nil
        let isRule = single.map { id in tree.rules.contains { $0.id == id } } ?? false
        var (up, down) = (false, false)
        if let single, let parent = tree.parent(of: single), let index = tree.siblings(ofParent: parent).firstIndex(of: single) {
            (up, down) = (index > 0, index < tree.siblings(ofParent: parent).count - 1)
        }
        let blocked = toggleTarget(selection: ids, tree: tree) && !liveBreakpoints && ids.contains { id in
            tree.rules.first { $0.id == id }.map { !$0.enabled && $0.containsBreakpoint } ?? false
        }
        return (single != nil, true, !blocked, isRule, up, down)
    }
    public static func canCreate(canMutate: Bool) -> Bool { canMutate }
    public static func knownSelection(_ selection: [UUID], tree: RuleTree) -> [UUID] {
        var seen = Set<UUID>()
        let present = Set(tree.rules.map(\.id)).union(tree.groups.map(\.id))
        return selection.filter { present.contains($0) && seen.insert($0).inserted }
    }
    public static func toggleTarget(selection: [UUID], tree: RuleTree) -> Bool {
        knownSelection(selection, tree: tree).contains { id in
            tree.rules.first(where: { $0.id == id }).map { !$0.enabled } ?? tree.groups.first(where: { $0.id == id }).map { !$0.enabled } ?? false
        }
    }
    public static func newItemParent(selection: [UUID], tree: RuleTree) -> UUID? {
        let ids = knownSelection(selection, tree: tree)
        guard ids.count == 1 else { return nil }
        return tree.groups.contains { $0.id == ids[0] } ? ids[0] : tree.rules.first { $0.id == ids[0] }?.groupID
    }
}

public enum RuleOutlineDrop {
    public static let pasteboardType = "com.proxywoman.rules.items"
    public struct Target: Equatable, Sendable {
        public var parent: UUID?
        public var tableIndex: Int
        public var insertionIndex: Int
    }
    public static func pasteboardString(_ id: UUID) -> String { id.uuidString }
    public static func ids(fromPasteboardStrings strings: [String]) -> [UUID] { strings.compactMap(UUID.init(uuidString:)) }
    public static func target(proposedItem: UUID?, childIndex: Int, moving: [UUID], tree: RuleTree) -> Target? {
        guard !moving.isEmpty else { return nil }
        var (parent, slot): (UUID?, Int) = (nil, childIndex)
        if let proposedItem {
            if tree.groups.contains(where: { $0.id == proposedItem }) {
                parent = proposedItem
                if slot < 0 { slot = tree.siblings(ofParent: proposedItem).count }
            } else if let rule = tree.rules.first(where: { $0.id == proposedItem }) {
                parent = rule.groupID
                slot = (tree.siblings(ofParent: parent).firstIndex(of: proposedItem) ?? -1) + 1
            } else { return nil }
        } else if slot < 0 { slot = tree.siblings(ofParent: nil).count }
        let siblings = tree.siblings(ofParent: parent)
        slot = min(max(slot, 0), siblings.count)
        let movingSet = Set(moving)
        return Target(parent: parent, tableIndex: slot, insertionIndex: slot - siblings.prefix(slot).filter(movingSet.contains).count)
    }
    public static func verdict(proposedItem: UUID?, childIndex: Int, moving: [UUID], tree: RuleTree, limits: RulesLimits) -> RuleTree.MoveVerdict {
        guard let target = target(proposedItem: proposedItem, childIndex: childIndex, moving: moving, tree: tree) else { return .unknownTarget }
        return tree.canMove(moving, toParent: target.parent, at: target.insertionIndex, limits: limits)
    }
}

public enum RuleOutlinePresentation {
    public static func actionText(of rule: Rule, assetName: (UUID) -> String?, localizer: Localizer = L10n.localizer) -> String {
        guard rule.actions.count > 1, let first = rule.actions.first else {
            return RulePresentation.actionSummary(of: rule, assetName: assetName, localizer: localizer)
        }
        var head = rule
        head.actions = [first]
        return localizer.format("rules.outline.moreActions", arguments: [RulePresentation.actionSummary(of: head, assetName: assetName, localizer: localizer), rule.actions.count])
    }
    public static func dropMessage(_ verdict: RuleTree.MoveVerdict, localizer: Localizer = L10n.localizer) -> String? {
        switch verdict {
        case .allowed, .unknownTarget: nil
        case .intoSelf: localizer.string("rules.outline.drop.intoSelf")
        case .tooDeep: localizer.string("rules.outline.drop.tooDeep")
        case .tooManyRules: localizer.string("rules.outline.drop.limit")
        }
    }
    public static func deleteQuestion(for ids: [UUID], tree: RuleTree, localizer: Localizer = L10n.localizer) -> String? {
        let removal = tree.removing(ids)
        guard removal.removedRules + removal.removedGroups > 0 else { return nil }
        let present = Set(tree.rules.map(\.id)).union(tree.groups.map(\.id))
        let chosen = Array(Set(ids.filter(present.contains)))
        if chosen.count == 1, let id = chosen.first {
            if let rule = tree.rules.first(where: { $0.id == id }) {
                return localizer.format("rules.outline.delete.rule", arguments: [RulePresentation.displayName(rule.name, localizer: localizer)])
            }
            if let group = tree.groups.first(where: { $0.id == id }) {
                return localizer.format("rules.outline.delete.group", arguments: [group.name, removal.removedRules])
            }
        }
        return localizer.format("rules.outline.delete.multiple", arguments: [chosen.count, removal.removedRules])
    }
}

public enum RuleRowMenuItem: String, CaseIterable, Sendable {
    case moveUp, moveDown, addGroup, addRule, duplicate, rename, editNote, delete
    public var titleKey: String { "rules.row.\(rawValue)" }
}

public struct RuleRowMenuEntry: Equatable, Sendable {
    public var item: RuleRowMenuItem
    public var isEnabled: Bool
}

public enum RuleRowMenu {
    public static func entries(for id: UUID, tree: RuleTree, canMutate: Bool, isReadOnly: Bool) -> [RuleRowMenuEntry] {
        let rule = tree.rules.first { $0.id == id }
        let group = rule == nil ? tree.groups.first { $0.id == id } : nil
        guard rule != nil || group != nil else { return [] }
        let siblings = tree.siblings(ofParent: rule?.groupID ?? group?.parentID)
        let index = siblings.firstIndex(of: id)
        let items: [RuleRowMenuItem] = rule != nil ? [.moveUp, .moveDown, .addGroup, .addRule, .duplicate, .editNote, .delete] : [.moveUp, .moveDown, .addGroup, .addRule, .duplicate, .rename, .delete]
        return items.map { item in
            let enabled = switch item {
            case .duplicate: canMutate
            case .moveUp: canMutate && !isReadOnly && (index ?? 0) > 0
            case .moveDown: canMutate && !isReadOnly && index.map { $0 < siblings.count - 1 } == true
            default: canMutate && !isReadOnly
            }
            return RuleRowMenuEntry(item: item, isEnabled: enabled)
        }
    }
    public static func newItemParent(for id: UUID, tree: RuleTree) -> UUID? {
        tree.rules.first(where: { $0.id == id })?.groupID ?? (tree.groups.contains { $0.id == id } ? id : nil)
    }
}

public struct RuleCard: Equatable, Sendable {
    public var title, summary: String
    public var hitBadge: String?
    public var isEnabled, isReadOnly: Bool
    public var helpText: String { [summary, hitBadge].compactMap { $0 }.joined(separator: "\n") }
}

public struct GroupCard: Equatable, Sendable {
    public var title, countText: String
    public var isEnabled: Bool
}

public enum RuleCardPresentation {
    public static func card(for rule: Rule, hits: Int, isReadOnly: Bool, assetName: (UUID) -> String?, localizer: Localizer = L10n.localizer) -> RuleCard {
        RuleCard(
            title: RulePresentation.displayName(rule.name, localizer: localizer),
            summary: localizer.format("rules.card.summary", arguments: [RulePresentation.matchSummary(of: rule, localizer: localizer), RuleOutlinePresentation.actionText(of: rule, assetName: assetName, localizer: localizer)]),
            hitBadge: hits > 0 ? localizer.format("rules.card.hits", arguments: [hits]) : nil,
            isEnabled: rule.enabled, isReadOnly: isReadOnly)
    }
    public static func group(_ group: RuleGroup, counts: (enabled: Int, total: Int), localizer: Localizer = L10n.localizer) -> GroupCard {
        GroupCard(title: RulePresentation.displayName(group.name, localizer: localizer), countText: localizer.format("rules.card.groupCount", arguments: [counts.enabled, counts.total]), isEnabled: group.enabled)
    }
}
