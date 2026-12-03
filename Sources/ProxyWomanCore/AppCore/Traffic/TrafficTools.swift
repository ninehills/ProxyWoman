import AppKit
import Foundation
import Localization
import Observation

typealias TPErr = TrafficPolicyError
private func ttr(_ k: String) -> String { tr("traffic.\(k)") }
private func ttr(_ k: String, _ a: CVarArg...) -> String { L10n.localizer.format("traffic.\(k)", arguments: a) }

@MainActor @Observable final class TrafficToolsModel {
  private(set) var policy: TrafficPolicy
  @ObservationIgnored let io: (p: TrafficPolicyProvider, persist: @MainActor (TrafficPolicy) -> Void)
  init(provider p: TrafficPolicyProvider, initial: TrafficPolicy, persist: @escaping @MainActor (TrafficPolicy) -> Void) {
    var s = initial
    (s.noCaching, s.conditions.enabled) = (false, false)
    (io, policy) = ((p, persist), s)
    p.publish(s)
  }
  func setAllowEnabled(_ on: Bool) { apply { $0.allowEnabled = on } }
  func setBlockEnabled(_ on: Bool) { apply { $0.blockEnabled = on } }
  func setBlockMode(_ m: BlockDisplayMode) { apply { $0.blockMode = m } }
  func setNoCaching(_ on: Bool) { apply { $0.noCaching = on } }
  func setConditionsEnabled(_ on: Bool) { apply { $0.conditions.enabled = on } }
  func setGlobalCondition(_ s: NetworkSelection?) { apply { $0.conditions.global = s } }
  static func kp(_ l: TPErr.List) -> WritableKeyPath<TrafficPolicy, [TrafficFilterEntry]>? { l == .allow ? \.allowEntries : l == .block ? \.blockEntries : nil }
  @discardableResult func addAllow(host: String, port: Int?, syntax: PatternSyntax = .literal) -> Result<TrafficFilterEntry, TPErr> {
    addEntry(.allow, host, .init(port: port), syntax)
  }
  @discardableResult func addBlock(host: String, port: Int?, scheme: String?, method: String?, pathPrefix: String?, syntax: PatternSyntax = .literal) -> Result<TrafficFilterEntry, TPErr> {
    addEntry(.block, host, .init(scheme: scheme?.trimmedLines.nilIfEmpty, port: port, method: method?.trimmedLines.nilIfEmpty, path: pathPrefix?.trimmedLines.nilIfEmpty.map(PathMatch.prefix) ?? .any), syntax)
  }
  func setEntrySyntax(_ id: UUID, list: TPErr.List, to syntax: PatternSyntax) -> TPErr? {
    guard let kp = Self.kp(list), let i = policy[keyPath: kp].idx(id) else { return .init(list: list, index: nil, code: .unsupportedField) }
    let r = apply { p in
      p[keyPath: kp][i].matcher.hostSyntax = syntax
      if syntax == .literal, let h = p[keyPath: kp][i].matcher.hostPattern, let n = HostPattern.normalizedUserPattern(h) { p[keyPath: kp][i].matcher.hostPattern = n }
    }
    return if case .failure(let e) = r { e } else { nil }
  }
  func setEntryEnabled(_ id: UUID, enabled: Bool) { setEntriesEnabled([id], enabled: enabled) }
  func setEntriesEnabled(_ ids: Set<UUID>, enabled: Bool) {
    apply { p in
      for i in p.allowEntries.indices where ids.contains(p.allowEntries[i].id) { p.allowEntries[i].enabled = enabled }
      for i in p.blockEntries.indices where ids.contains(p.blockEntries[i].id) { p.blockEntries[i].enabled = enabled }
    }
  }
  func removeEntries(_ ids: Set<UUID>) {
    apply { p in
      p.allowEntries.removeAll { ids.contains($0.id) }
      p.blockEntries.removeAll { ids.contains($0.id) }
    }
  }
  func clearEntries(in list: TPErr.List) { if let kp = Self.kp(list) { apply { $0[keyPath: kp] = [] } } }
  @discardableResult func addHostCondition(host: String, port: Int?, selection: NetworkSelection) -> Result<HostNetworkRule, TPErr> {
    guard let pat = HostPattern.normalizedUserPattern(host) else { return .failure(.init(list: .hostRules, index: policy.conditions.hostRules.count, code: .invalidHostPattern)) }
    let r = HostNetworkRule(hostPattern: pat, port: port, selection: selection)
    return apply { $0.conditions.hostRules.append(r) }.map { r }
  }
  func setHostCondition(_ id: UUID, enabled: Bool) { setHostConditions([id], enabled: enabled) }
  func removeHostCondition(_ id: UUID) { removeHostConditions([id]) }
  func removeHostConditions(_ ids: Set<UUID>) { apply { $0.conditions.hostRules.removeAll { ids.contains($0.id) } } }
  func clearHostConditions() { apply { $0.conditions.hostRules = [] } }
  func setHostConditions(_ ids: Set<UUID>, enabled: Bool) {
    apply { p in for i in p.conditions.hostRules.indices where ids.contains(p.conditions.hostRules[i].id) { p.conditions.hostRules[i].enabled = enabled } }
  }
  var badges: [TrafficBadge] {
    [
      policy.noCaching ? .noCaching : nil,
      policy.allowActive ? .allowList(policy.allowEntries.filter(\.enabled).count) : nil,
      policy.blockActive ? .blockList(policy.blockEntries.filter(\.enabled).count) : nil,
      policy.conditions.isActive ? .conditions(policy.conditions.global.map(TrafficPresentation.label(of:)) ?? TrafficPresentation.hostRulesLabel) : nil,
    ].compactMap { $0 }
  }
  var allowListIsInertHint: Bool { policy.allowEnabled && !policy.allowActive }
  func addEntry(_ list: TPErr.List, _ host: String, _ matcher: RuleMatcher, _ syntax: PatternSyntax) -> Result<TrafficFilterEntry, TPErr> {
    guard let kp = Self.kp(list) else { return .failure(.init(list: list, index: nil, code: .unsupportedField)) }
    guard let pat = syntax == .literal ? HostPattern.normalizedUserPattern(host) : host.trimmedLines.nilIfEmpty else { return .failure(.init(list: list, index: policy[keyPath: kp].count, code: .invalidHostPattern)) }
    var m = matcher
    (m.hostPattern, m.hostSyntax) = (pat, syntax)
    let e = TrafficFilterEntry(matcher: m)
    return apply { $0[keyPath: kp].append(e) }.map { e }
  }
  @discardableResult func apply(_ edit: (inout TrafficPolicy) -> Void) -> Result<Void, TPErr> {
    var next = policy
    edit(&next)
    guard next != policy else { return .success(()) }
    do { try next.validate() } catch let e as TPErr { return .failure(e) } catch { return .failure(.init(list: .global, index: nil, code: .unsupportedField)) }
    policy = next
    io.p.publish(next)
    io.persist(next)
    return .success(())
  }
}
enum TrafficPresentation {
  static func title(of p: NetworkPreset) -> String { ttr("preset.\(p.rawValue)") }
  static func message(for e: TPErr) -> String { ttr("error.\(e.code.rawValue)") }
  static var hostRulesLabel: String { ttr("conditions.hostRules") }
  static func summary(of p: NetworkProfile) -> String {
    let k = p.downloadKbps == nil ? (p.uploadKbps == nil ? "profile.summary.bothUnlimited" : "profile.summary.downloadUnlimited")
      : (p.uploadKbps == nil ? "profile.summary.uploadUnlimited" : "profile.summary")
    return ttr(k, p.downloadKbps ?? 0, p.uploadKbps ?? 0, p.latencyMs, p.lossPercent)
  }
  static func hostTitle(of m: RuleMatcher) -> String { tagged(m.hostPattern ?? "*", m.hostSyntax) }
  static func pathTitle(of p: PathMatch) -> String {
    switch p { case .any: ttr("field.any") case .prefix(let t), .exact(let t): t case .wildcard(let t): tagged(t, .wildcard) case .regex(let t): tagged(t, .regex) }
  }
  static func tagged(_ t: String, _ s: PatternSyntax) -> String { s == .literal ? t : rtr("summary.withSyntax", t, rtr(s == .wildcard ? "summary.syntaxWildcard" : "summary.syntaxRegex")) }
  static func provenanceLines(for t: TrafficToolsProvenance) -> [String] {
    [
      t.blockedByEntry != nil ? ttr("provenance.blocked") : nil,
      t.noCaching ? ttr("provenance.noCaching") : nil,
      t.networkCondition.map { tag in
        let n = tag == "custom" ? ttr("provenance.customProfile") : tag.hasPrefix("preset.") ? (NetworkPreset(rawValue: String(tag.dropFirst(7))).map(title(of:)) ?? tag) : tag
        return ttr("provenance.throttled", n)
      },
    ].compactMap { $0 }
  }
  static func label(of s: NetworkSelection) -> String { switch s { case .preset(let p): title(of: p) case .custom(let p): summary(of: p) } }
}
enum TrafficBadge: Equatable, Identifiable {
  case noCaching, allowList(Int), blockList(Int), conditions(String)
  var id: String { switch self { case .noCaching: "noCaching" case .allowList: "allowList" case .blockList: "blockList" case .conditions: "conditions" } }
  var title: String {
    switch self {
    case .noCaching: ttr("badge.noCaching") case .allowList(let n): ttr("badge.allowList", n)
    case .blockList(let n): ttr("badge.blockList", n) case .conditions(let l): ttr("badge.conditions", l)
    }
  }
  var help: String { ttr("badge.\(id).help") }
  var tab: TrafficToolsTab? { switch self { case .noCaching: nil case .allowList: .allow case .blockList: .block case .conditions: .conditions } }
}
enum TrafficToolsTab: String, CaseIterable, Identifiable {
  case allow, block, conditions
  var id: String { rawValue }
  var title: String { ttr("tab.\(rawValue)") }
}
@MainActor @Observable final class TrafficToolsNavigation { var tab: TrafficToolsTab = .allow }
struct NetworkProfileDraft: Equatable {
  static let bandwidthRange = 1...1_000_000, latencyRange = 0...10_000, lossRange = 0.0...100.0
  var downloadText = "", uploadText = "", latencyText = "0", lossText = "0"
  init(downloadText: String = "", uploadText: String = "", latencyText: String = "0", lossText: String = "0") {
    (self.downloadText, self.uploadText, self.latencyText, self.lossText) = (downloadText, uploadText, latencyText, lossText)
  }
  init(_ p: NetworkProfile) {
    (downloadText, uploadText, latencyText) = (p.downloadKbps.map(String.init) ?? "", p.uploadKbps.map(String.init) ?? "", String(p.latencyMs))
    lossText = p.lossPercent == p.lossPercent.rounded() ? String(Int(p.lossPercent)) : String(p.lossPercent)
  }
  var profile: NetworkProfile? {
    guard let dn = bw(downloadText), let up = bw(uploadText), let lat = Int(latencyText.trimmedLines), let lo = Double(lossText.trimmedLines.replacingOccurrences(of: ",", with: ".")), lo.isFinite else { return nil }
    return .init(downloadKbps: dn, uploadKbps: up, latencyMs: min(max(lat, 0), 10_000), lossPercent: min(max(lo, 0), 100))
  }
  var clamped: Self { profile.map(Self.init) ?? self }
  func bw(_ t: String) -> Int?? {
    let s = t.trimmedLines
    return s.isEmpty ? .some(nil) : Int(s).map { .some(min(max($0, 1), 1_000_000)) }
  }
}
enum ToolTableCommand: CaseIterable {
  case new, edit, delete, duplicate, toggleEnabled
  var title: String { tr(self == .toggleEnabled ? "toolWindow.command.toggle" : "toolWindow.command.\(self)") }
  var shortcutText: String { switch self { case .new: "⌘N" case .edit: "⌘↩" case .delete: "⌘⌫" case .duplicate: "⌘D" case .toggleEnabled: tr("toolWindow.key.space") } }
}
struct ToolKeyPress: Equatable { var keyCode: UInt16, characters: String, modifiers: NSEvent.ModifierFlags, isRepeat = false }
@MainActor struct ToolTableActions {
  var new, edit, delete, duplicate, toggleEnabled: (@MainActor () -> Void)?
  @discardableResult func handle(_ k: ToolKeyPress) -> Bool {
    let mods = k.modifiers.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
    let cmd: ToolTableCommand? = mods == .command
      ? ((k.keyCode == 36 || k.keyCode == 76) ? .edit : (k.keyCode == 51 || k.keyCode == 117) ? .delete : k.characters.low == "n" ? .new : k.characters.low == "d" ? .duplicate : nil)
      : (mods.isEmpty && k.keyCode == 49 ? .toggleEnabled : nil)
    let act: (@MainActor () -> Void)? = switch cmd { case .new: new case .edit: edit case .delete: delete case .duplicate: duplicate case .toggleEnabled: toggleEnabled case nil: nil }
    guard let act else { return false }
    if !k.isRepeat { act() }
    return true
  }
}
enum ToolShortcutLegend {
  static func text(for cmds: [ToolTableCommand]) -> String {
    ToolTableCommand.allCases.filter(cmds.contains).map { tr("toolWindow.legend.entry", $0.title, $0.shortcutText) }.joined(separator: tr("toolWindow.legend.separator"))
  }
}
enum ToolSelectionToggle { static func targetEnabled(for s: [Bool]) -> Bool? { s.isEmpty ? nil : !s.allSatisfy { $0 } } }
struct ToolListFilter: Equatable {
  var onlyEnabled = false, query = ""
  var isActive: Bool { onlyEnabled || !query.trimmedLines.isEmpty }
  func includes(enabled: Bool, fields: [String]) -> Bool {
    (!onlyEnabled || enabled) && (query.trimmedLines.isEmpty || fields.contains { $0.range(of: query.trimmedLines, options: [.caseInsensitive, .diacriticInsensitive]) != nil })
  }
}
