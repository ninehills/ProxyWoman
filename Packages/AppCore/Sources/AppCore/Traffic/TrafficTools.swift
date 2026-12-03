import AppKit
import FlowStore
import Foundation
import Localization
import Observation
import RulesEngine

@MainActor @Observable public final class TrafficToolsModel {
    public private(set) var policy: TrafficPolicy
    @ObservationIgnored private let provider: TrafficPolicyProvider
    @ObservationIgnored private let persist: @MainActor (TrafficPolicy) -> Void
    public init(provider: TrafficPolicyProvider, initial: TrafficPolicy, persist: @escaping @MainActor (TrafficPolicy) -> Void) {
        var start = initial
        (start.noCaching, start.conditions.enabled) = (false, false)
        (self.provider, self.persist, policy) = (provider, persist, start)
        provider.publish(start)
    }
    public func setAllowEnabled(_ on: Bool) { apply { $0.allowEnabled = on } }
    public func setBlockEnabled(_ on: Bool) { apply { $0.blockEnabled = on } }
    public func setBlockMode(_ mode: BlockDisplayMode) { apply { $0.blockMode = mode } }
    public func setNoCaching(_ on: Bool) { apply { $0.noCaching = on } }
    public func setConditionsEnabled(_ on: Bool) { apply { $0.conditions.enabled = on } }
    public func setGlobalCondition(_ selection: NetworkSelection?) { apply { $0.conditions.global = selection } }
    private static func listKeyPath(_ list: TrafficPolicyError.List) -> WritableKeyPath<TrafficPolicy, [TrafficFilterEntry]>? {
        list == .allow ? \.allowEntries : (list == .block ? \.blockEntries : nil)
    }
    @discardableResult public func addAllow(host: String, port: Int?, syntax: PatternSyntax = .literal) -> Result<TrafficFilterEntry, TrafficPolicyError> {
        addEntry(to: .allow, host: host, matcher: RuleMatcher(port: port), syntax: syntax)
    }
    @discardableResult public func addBlock(
        host: String, port: Int?, scheme: String?, method: String?, pathPrefix: String?, syntax: PatternSyntax = .literal
    ) -> Result<TrafficFilterEntry, TrafficPolicyError> {
        let matcher = RuleMatcher(scheme: scheme?.trimmedLines.nilIfEmpty, port: port, method: method?.trimmedLines.nilIfEmpty, path: pathPrefix?.trimmedLines.nilIfEmpty.map(PathMatch.prefix) ?? .any)
        return addEntry(to: .block, host: host, matcher: matcher, syntax: syntax)
    }
    public func setEntrySyntax(_ id: UUID, list: TrafficPolicyError.List, to syntax: PatternSyntax) -> TrafficPolicyError? {
        guard let kp = Self.listKeyPath(list), let index = policy[keyPath: kp].firstIndex(where: { $0.id == id }) else {
            return TrafficPolicyError(list: list, index: nil, code: .unsupportedField)
        }
        let result = apply { p in
            p[keyPath: kp][index].matcher.hostSyntax = syntax
            if syntax == .literal, let host = p[keyPath: kp][index].matcher.hostPattern, let norm = HostPattern.normalizedUserPattern(host) {
                p[keyPath: kp][index].matcher.hostPattern = norm
            }
        }
        return if case .failure(let error) = result { error } else { nil }
    }
    public func setEntryEnabled(_ id: UUID, enabled: Bool) { setEntriesEnabled([id], enabled: enabled) }
    public func setEntriesEnabled(_ ids: Set<UUID>, enabled: Bool) {
        apply { p in
            for i in p.allowEntries.indices where ids.contains(p.allowEntries[i].id) { p.allowEntries[i].enabled = enabled }
            for i in p.blockEntries.indices where ids.contains(p.blockEntries[i].id) { p.blockEntries[i].enabled = enabled }
        }
    }
    public func removeEntries(_ ids: Set<UUID>) {
        apply { p in
            p.allowEntries.removeAll { ids.contains($0.id) }
            p.blockEntries.removeAll { ids.contains($0.id) }
        }
    }
    public func clearEntries(in list: TrafficPolicyError.List) {
        if let kp = Self.listKeyPath(list) { apply { $0[keyPath: kp] = [] } }
    }
    @discardableResult public func addHostCondition(host: String, port: Int?, selection: NetworkSelection) -> Result<HostNetworkRule, TrafficPolicyError> {
        guard let pattern = HostPattern.normalizedUserPattern(host) else {
            return .failure(TrafficPolicyError(list: .hostRules, index: policy.conditions.hostRules.count, code: .invalidHostPattern))
        }
        let rule = HostNetworkRule(hostPattern: pattern, port: port, selection: selection)
        return apply { $0.conditions.hostRules.append(rule) }.map { rule }
    }
    public func setHostCondition(_ id: UUID, enabled: Bool) { setHostConditions([id], enabled: enabled) }
    public func removeHostCondition(_ id: UUID) { removeHostConditions([id]) }
    public func removeHostConditions(_ ids: Set<UUID>) { apply { $0.conditions.hostRules.removeAll { ids.contains($0.id) } } }
    public func clearHostConditions() { apply { $0.conditions.hostRules = [] } }
    public func setHostConditions(_ ids: Set<UUID>, enabled: Bool) {
        apply { p in
            for i in p.conditions.hostRules.indices where ids.contains(p.conditions.hostRules[i].id) { p.conditions.hostRules[i].enabled = enabled }
        }
    }
    public var badges: [TrafficBadge] {
        var result: [TrafficBadge] = []
        if policy.noCaching { result.append(.noCaching) }
        if policy.allowActive { result.append(.allowList(policy.allowEntries.filter(\.enabled).count)) }
        if policy.blockActive { result.append(.blockList(policy.blockEntries.filter(\.enabled).count)) }
        if policy.conditions.isActive {
            result.append(.conditions(policy.conditions.global.map(TrafficPresentation.label(of:)) ?? TrafficPresentation.hostRulesLabel))
        }
        return result
    }
    public var allowListIsInertHint: Bool { policy.allowEnabled && !policy.allowActive }
    private func addEntry(to list: TrafficPolicyError.List, host: String, matcher: RuleMatcher, syntax: PatternSyntax) -> Result<TrafficFilterEntry, TrafficPolicyError> {
        guard let kp = Self.listKeyPath(list) else { return .failure(TrafficPolicyError(list: list, index: nil, code: .unsupportedField)) }
        let pattern = syntax == .literal ? HostPattern.normalizedUserPattern(host) : host.trimmedLines.nilIfEmpty
        guard let pattern else { return .failure(TrafficPolicyError(list: list, index: policy[keyPath: kp].count, code: .invalidHostPattern)) }
        var matcher = matcher
        (matcher.hostPattern, matcher.hostSyntax) = (pattern, syntax)
        let entry = TrafficFilterEntry(matcher: matcher)
        return apply { $0[keyPath: kp].append(entry) }.map { entry }
    }
    @discardableResult private func apply(_ change: (inout TrafficPolicy) -> Void) -> Result<Void, TrafficPolicyError> {
        var next = policy
        change(&next)
        guard next != policy else { return .success(()) }
        do { try next.validate() }
        catch let error as TrafficPolicyError { return .failure(error) }
        catch { return .failure(TrafficPolicyError(list: .global, index: nil, code: .unsupportedField)) }
        policy = next
        provider.publish(next)
        persist(next)
        return .success(())
    }
}

public enum TrafficPresentation {
    private static let errorCodes: [TrafficPolicyError.Code] = [
        .invalidHostPattern, .invalidPort, .invalidMethod, .invalidPath, .invalidScheme,
        .unsupportedField, .tooManyEntries, .invalidProfile, .duplicateID, .invalidPattern,
    ]
    public static let messageKeys: [String] =
        NetworkPreset.allCases.map { "traffic.preset.\($0.rawValue)" }
        + errorCodes.map { "traffic.error.\($0.rawValue)" }
        + [
            "traffic.badge.noCaching", "traffic.badge.noCaching.help", "traffic.badge.allowList", "traffic.badge.allowList.help",
            "traffic.badge.blockList", "traffic.badge.blockList.help", "traffic.badge.conditions", "traffic.badge.conditions.help",
            "traffic.profile.summary", "traffic.profile.summary.downloadUnlimited", "traffic.profile.summary.uploadUnlimited", "traffic.profile.summary.bothUnlimited",
            "traffic.conditions.hostRules", "traffic.provenance.blocked", "traffic.provenance.noCaching", "traffic.provenance.throttled", "traffic.provenance.customProfile",
        ]
    public static func title(of preset: NetworkPreset) -> String { L10n.string("traffic.preset.\(preset.rawValue)") }
    public static func message(for error: TrafficPolicyError) -> String { L10n.string("traffic.error.\(error.code.rawValue)") }
    public static var hostRulesLabel: String { L10n.string("traffic.conditions.hostRules") }
    public static func summary(of profile: NetworkProfile, localizer: Localizer = L10n.localizer) -> String {
        let key: String = switch (profile.downloadKbps, profile.uploadKbps) {
        case (nil, nil): "traffic.profile.summary.bothUnlimited"
        case (nil, _): "traffic.profile.summary.downloadUnlimited"
        case (_, nil): "traffic.profile.summary.uploadUnlimited"
        default: "traffic.profile.summary"
        }
        return localizer.format(key, arguments: [profile.downloadKbps ?? 0, profile.uploadKbps ?? 0, profile.latencyMs, profile.lossPercent])
    }
    public static func hostTitle(of matcher: RuleMatcher, localizer: Localizer = L10n.localizer) -> String {
        tagged(matcher.hostPattern ?? "*", syntax: matcher.hostSyntax, localizer: localizer)
    }
    public static func pathTitle(of path: PathMatch, localizer: Localizer = L10n.localizer) -> String {
        switch path {
        case .any: localizer.string("traffic.field.any")
        case .prefix(let text), .exact(let text): text
        case .wildcard(let text): tagged(text, syntax: .wildcard, localizer: localizer)
        case .regex(let text): tagged(text, syntax: .regex, localizer: localizer)
        }
    }
    private static func tagged(_ text: String, syntax: PatternSyntax, localizer: Localizer) -> String {
        switch syntax {
        case .literal: text
        case .wildcard: localizer.format("rules.summary.withSyntax", arguments: [text, localizer.string("rules.summary.syntaxWildcard")])
        case .regex: localizer.format("rules.summary.withSyntax", arguments: [text, localizer.string("rules.summary.syntaxRegex")])
        }
    }
    public static func provenanceLines(for tools: TrafficToolsProvenance) -> [String] {
        var lines: [String] = []
        if tools.blockedByEntry != nil { lines.append(L10n.string("traffic.provenance.blocked")) }
        if tools.noCaching { lines.append(L10n.string("traffic.provenance.noCaching")) }
        if let tag = tools.networkCondition {
            let name = tag == "custom" ? L10n.string("traffic.provenance.customProfile")
                : (tag.hasPrefix("preset.") ? NetworkPreset(rawValue: String(tag.dropFirst(7))).map(title(of:)) ?? tag : tag)
            lines.append(L10n.format("traffic.provenance.throttled", name))
        }
        return lines
    }
    public static func label(of selection: NetworkSelection) -> String {
        switch selection {
        case .preset(let preset): title(of: preset)
        case .custom(let profile): summary(of: profile)
        }
    }
}

public enum TrafficBadge: Equatable, Sendable, Identifiable {
    case noCaching, allowList(Int), blockList(Int), conditions(String)
    public var id: String {
        switch self {
        case .noCaching: "noCaching"
        case .allowList: "allowList"
        case .blockList: "blockList"
        case .conditions: "conditions"
        }
    }
    public var title: String {
        switch self {
        case .noCaching: L10n.string("traffic.badge.noCaching")
        case .allowList(let count): L10n.format("traffic.badge.allowList", count)
        case .blockList(let count): L10n.format("traffic.badge.blockList", count)
        case .conditions(let label): L10n.format("traffic.badge.conditions", label)
        }
    }
    public var help: String { L10n.string("traffic.badge.\(id).help") }
    public var tab: TrafficToolsTab? {
        switch self {
        case .noCaching: nil
        case .allowList: .allow
        case .blockList: .block
        case .conditions: .conditions
        }
    }
}

public enum TrafficToolsTab: String, CaseIterable, Identifiable, Sendable {
    case allow, block, conditions
    public var id: String { rawValue }
    public var title: String { L10n.string("traffic.tab.\(rawValue)") }
}

@MainActor @Observable public final class TrafficToolsNavigation {
    public var tab: TrafficToolsTab = .allow
    public init() {}
}

public struct NetworkProfileDraft: Equatable, Sendable {
    public static let bandwidthRange = 1...1_000_000, latencyRange = 0...10_000, lossRange = 0.0...100.0
    public var downloadText, uploadText, latencyText, lossText: String
    public init(downloadText: String = "", uploadText: String = "", latencyText: String = "0", lossText: String = "0") {
        (self.downloadText, self.uploadText, self.latencyText, self.lossText) = (downloadText, uploadText, latencyText, lossText)
    }
    public init(_ profile: NetworkProfile) {
        downloadText = profile.downloadKbps.map(String.init) ?? ""
        uploadText = profile.uploadKbps.map(String.init) ?? ""
        latencyText = String(profile.latencyMs)
        lossText = profile.lossPercent == profile.lossPercent.rounded() ? String(Int(profile.lossPercent)) : String(profile.lossPercent)
    }
    public var profile: NetworkProfile? {
        guard let down = parseBandwidth(downloadText), let up = parseBandwidth(uploadText),
            let latency = Int(latencyText.trimmedLines),
            let loss = Double(lossText.trimmedLines.replacingOccurrences(of: ",", with: ".")), loss.isFinite
        else { return nil }
        return NetworkProfile(
            downloadKbps: down, uploadKbps: up,
            latencyMs: min(max(latency, Self.latencyRange.lowerBound), Self.latencyRange.upperBound),
            lossPercent: min(max(loss, Self.lossRange.lowerBound), Self.lossRange.upperBound))
    }
    public var clamped: NetworkProfileDraft { profile.map(NetworkProfileDraft.init) ?? self }
    private func parseBandwidth(_ text: String) -> Int?? {
        let trimmed = text.trimmedLines
        if trimmed.isEmpty { return .some(nil) }
        return Int(trimmed).map { .some(min(max($0, Self.bandwidthRange.lowerBound), Self.bandwidthRange.upperBound)) }
    }
}

public enum ToolTableCommand: CaseIterable, Sendable, Hashable {
    case new, edit, delete, duplicate, toggleEnabled
    public var titleKey: String { self == .toggleEnabled ? "toolWindow.command.toggle" : "toolWindow.command.\(self)" }
    public var title: String { L10n.string(titleKey) }
    public var shortcutText: String {
        switch self {
        case .new: "⌘N"
        case .edit: "⌘↩"
        case .delete: "⌘⌫"
        case .duplicate: "⌘D"
        case .toggleEnabled: L10n.string("toolWindow.key.space")
        }
    }
}

public struct ToolKeyPress: Sendable, Equatable {
    public var keyCode: UInt16
    public var characters: String
    public var modifiers: NSEvent.ModifierFlags
    public var isRepeat: Bool
    public init(keyCode: UInt16, characters: String, modifiers: NSEvent.ModifierFlags, isRepeat: Bool = false) {
        (self.keyCode, self.characters, self.modifiers, self.isRepeat) = (keyCode, characters, modifiers, isRepeat)
    }
}

public enum ToolTableShortcuts {
    public static func command(for key: ToolKeyPress) -> ToolTableCommand? {
        guard !key.isRepeat else { return nil }
        let mods = key.modifiers.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        if mods == .command {
            if key.keyCode == 36 || key.keyCode == 76 { return .edit }
            if key.keyCode == 51 || key.keyCode == 117 { return .delete }
            return key.characters.lowercased() == "n" ? .new : (key.characters.lowercased() == "d" ? .duplicate : nil)
        }
        return mods.isEmpty && key.keyCode == 49 ? .toggleEnabled : nil
    }
}

@MainActor public struct ToolTableActions {
    public var new, edit, delete, duplicate, toggleEnabled: (@MainActor () -> Void)?
    public init(
        new: (@MainActor () -> Void)? = nil, edit: (@MainActor () -> Void)? = nil, delete: (@MainActor () -> Void)? = nil,
        duplicate: (@MainActor () -> Void)? = nil, toggleEnabled: (@MainActor () -> Void)? = nil
    ) {
        (self.new, self.edit, self.delete, self.duplicate, self.toggleEnabled) = (new, edit, delete, duplicate, toggleEnabled)
    }
    @discardableResult public func handle(_ key: ToolKeyPress) -> Bool {
        var first = key
        first.isRepeat = false
        let action: (@MainActor () -> Void)? = switch ToolTableShortcuts.command(for: first) {
        case .new: new
        case .edit: edit
        case .delete: delete
        case .duplicate: duplicate
        case .toggleEnabled: toggleEnabled
        case nil: nil
        }
        guard let action else { return false }
        if !key.isRepeat { action() }
        return true
    }
}

public enum ToolShortcutLegend {
    public static func text(for commands: [ToolTableCommand]) -> String {
        ToolTableCommand.allCases.filter(commands.contains).map { L10n.format("toolWindow.legend.entry", $0.title, $0.shortcutText) }.joined(separator: L10n.string("toolWindow.legend.separator"))
    }
}

public enum ToolSelectionToggle {
    public static func targetEnabled(for states: [Bool]) -> Bool? { states.isEmpty ? nil : !states.allSatisfy { $0 } }
}

public struct ToolListFilter: Equatable, Sendable {
    public var onlyEnabled: Bool
    public var query: String
    public init(onlyEnabled: Bool = false, query: String = "") { (self.onlyEnabled, self.query) = (onlyEnabled, query) }
    public var isActive: Bool { onlyEnabled || !query.trimmedLines.isEmpty }
    public func includes(enabled: Bool, fields: [String]) -> Bool {
        if onlyEnabled && !enabled { return false }
        let q = query.trimmedLines
        return q.isEmpty || fields.contains { $0.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }
}
