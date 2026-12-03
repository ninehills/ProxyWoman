import Foundation
import Localization
import Observation

enum FlowDisplayOrder {
  static func pausedFirst(_ vis: [Flow], paused: [Int]) -> [Flow] {
    guard !paused.isEmpty else { return vis }
    var rank: [Int: Int] = [:]
    for id in paused where rank[id] == nil { rank[id] = rank.count }
    var top: [Flow?] = Array(repeating: nil, count: rank.count), rest: [Flow] = []
    rest.reserveCapacity(vis.count)
    for f in vis { if let i = rank[f.id], top[i] == nil { top[i] = f } else { rest.append(f) } }
    return top.compactMap { $0 } + rest
  }
}
struct OverviewRow: Equatable { var title, value: String, tone: BadgeTone? = nil }
struct OverviewSection: Equatable, Identifiable {
  enum Kind { case summary, timing, sizes, connection, rules }
  var kind: Kind, title: String, rows: [OverviewRow]
  var id: Kind { kind }
}
enum FlowOverviewPresentation {
  static func sections(for f: Flow, ruleName: (UUID) -> String?, use24Hour u24: Bool = true, cardIndex: OutcomeCardIndex? = nil) -> [OverviewSection] {
    let none = tr("overview.none")
    func row(_ k: String, _ v: String?, _ tone: BadgeTone? = nil) -> OverviewRow { .init(title: tr("overview.\(k)"), value: v?.nilIfEmpty ?? none, tone: tone) }
    func sec(_ k: OverviewSection.Kind, _ rs: [OverviewRow]) -> OverviewSection { .init(kind: k, title: tr("overview.section.\(k)"), rows: rs) }
    let st: OverviewRow = switch f.state {
    case .failed(let r): row("status", r, .failure) case .inProgress: row("status", tr("overview.status.inProgress"), .pending)
    case .completed, .tunnel: row("status", f.statusCode.map(String.init))
    }
    let tls: String? = f.method == "CONNECT" ? tr("overview.tls.tunnel") : (f.scheme == "https" ? tr("overview.tls.decrypted") : nil)
    let tf: (Date) -> String = { Formatting.time($0, use24Hour: u24, full: true) }
    var out = [
      sec(.summary, [row("url", f.url), row("method", f.method), st, row("app", f.client?.name)]),
      sec(.timing, [row("started", tf(f.startedAt)), row("completed", f.completedAt.map(tf)), row("duration", f.completedAt.map { Formatting.duration($0.timeIntervalSince(f.startedAt)) })]),
      sec(.sizes, [row("sent", Formatting.size(f.bytesSent)), row("received", Formatting.size(f.bytesReceived))]),
      sec(.connection, [row("clientIP", f.clientIP), row("remoteIP", f.remoteIP), row("protocol", HTTPTransportPresentation.summary(f.transport)), row("tls", tls)]),
    ]
    if let m = f.provenance.ruleMatches {
      out.append(sec(.rules, RulePresentation.resultLines(m, ruleName: ruleName, cardIndex: cardIndex).map { .init(title: "", value: $0.text, tone: $0.tone == .attention ? .pending : .success) }))
    }
    return out
  }
}
enum InspectorTab: String, Codable, CaseIterable, Identifiable {
  case overview, requestDetails, rules
  var id: Self { self }
  var titleKey: String { "inspector.tab.\(rawValue)" }
  var icon: String { self == .overview ? "chart.bar.doc.horizontal" : self == .requestDetails ? "doc.text.magnifyingglass" : "bolt" }
}
struct InspectorLayout: Codable, Equatable {
  static let widthRange = Double(ShellStyle.inspectorWidthRange.lowerBound)...Double(ShellStyle.inspectorWidthRange.upperBound), defaultWidth = Double(ShellStyle.inspectorDefaultWidth)
  var width: Double = defaultWidth { didSet { width = Self.clamped(width) } }
  var isCollapsed = false, sourceBarVisible = true, tab: InspectorTab = .requestDetails
  init() {}
  static func clamped(_ v: Double) -> Double { v.isFinite ? min(max(v, widthRange.lowerBound), widthRange.upperBound) : defaultWidth }
  enum CodingKeys: String, CodingKey { case width, isCollapsed, tab, sourceBarVisible }
  init(from decoder: Decoder) throws {
    self.init()
    let c = try decoder.container(keyedBy: CodingKeys.self)
    if let v = try c.decodeIfPresent(Double.self, forKey: .width) { width = Self.clamped(v) }
    isCollapsed = try c.decodeIfPresent(Bool.self, forKey: .isCollapsed) ?? isCollapsed
    if let raw = try c.decodeIfPresent(String.self, forKey: .tab), let k = InspectorTab(rawValue: raw) { tab = k }
    sourceBarVisible = try c.decodeIfPresent(Bool.self, forKey: .sourceBarVisible) ?? sourceBarVisible
  }
}
enum InspectorTabStripPolicy {
  static func showsTitle(selected s: Bool) -> Bool { s }
  static func toggleLabelKey(isCollapsed c: Bool) -> String { c ? "inspector.toggle.show" : "inspector.toggle.hide" }
  static let iconTabWidth: Double = 34
}
enum ShellPage: String, CaseIterable, Identifiable {
  case traffic, compose
  var id: Self { self }
  var titleKey: String { "shell.page.\(rawValue)" }
  var icon: String { self == .traffic ? "eye" : "paperplane" }
}
@MainActor @Observable final class MainShellModel {
  var page: ShellPage = .traffic
  private(set) var inspector: InspectorLayout
  var dismissedExecuteRunID: UUID?
  @ObservationIgnored let persist: @MainActor (InspectorLayout) -> Void
  init(inspector: InspectorLayout, persist: @escaping @MainActor (InspectorLayout) -> Void) { (self.inspector, self.persist) = (inspector, persist) }
  func selectTab(_ tab: InspectorTab) { update { ($0.tab, $0.isCollapsed) = (tab, false) } }
  func toggleCollapsed() { update { $0.isCollapsed.toggle() } }
  func setSourceBarVisible(_ v: Bool) { update { $0.sourceBarVisible = v } }
  func focusRequestDetails() { (page = .traffic, selectTab(.requestDetails)).1 }
  func showRules() { (page = .traffic, selectTab(.rules)).1 }
  func setWidth(_ w: Double) {
    let c = InspectorLayout.clamped(w)
    if abs(c - inspector.width) >= 1 { update { $0.width = c } }
  }
  func update(_ ch: (inout InspectorLayout) -> Void) {
    var n = inspector
    ch(&n)
    guard n != inspector else { return }
    inspector = n
    persist(n)
  }
}
enum ShellCommand: CaseIterable {
  case showTraffic, showCompose, newRequest, showRules, showBreakpoints, toggleInspector, toggleSourceBar
  case focusFilter, record, clear, importHAR, exportHAR, copyCurl, repeatRequest, saveAsMock, systemProxy, noCaching, allowList, blockList, networkConditions, settings, quit
}
struct ShellShortcut: Hashable { var key: Character, command = true, shift = false, option = false, control = false }
enum ShellShortcuts {
  static let table: [ShellCommand: ShellShortcut] = [
    .showTraffic: .init(key: "1"), .showCompose: .init(key: "2"), .newRequest: .init(key: "n"),
    .showRules: .init(key: "r", option: true), .showBreakpoints: .init(key: "b", option: true),
    .toggleInspector: .init(key: "i", option: true), .toggleSourceBar: .init(key: "s", control: true),
    .focusFilter: .init(key: "f", option: true), .record: .init(key: "r"), .clear: .init(key: "k"),
    .importHAR: .init(key: "o"), .exportHAR: .init(key: "e", shift: true), .copyCurl: .init(key: "c", shift: true),
    .repeatRequest: .init(key: "r", shift: true), .saveAsMock: .init(key: "m", shift: true),
    .systemProxy: .init(key: "o", option: true), .noCaching: .init(key: "n", option: true),
    .allowList: .init(key: "]", option: true), .blockList: .init(key: "[", option: true),
    .networkConditions: .init(key: "j", shift: true), .settings: .init(key: ","), .quit: .init(key: "q"),
  ]
  static func shortcut(for c: ShellCommand) -> ShellShortcut? { table[c] }
}
enum SourceBarItem: Hashable {
  case all, pinned, pinnedApp(String), pinnedHost(String), apps, app(String), appHost(app: String, host: String)
  case hosts, host(String), marked, hidden, undecrypted, undecryptedHost(String)
  static func appDisplayName(_ n: String) -> String { n == FlowGrouping.unknownApp ? tr("sourceBar.unknownApp") : n }
  var scope: FlowScope {
    switch self {
    case .app(let n), .pinnedApp(let n): .app(n) case .appHost(let a, let h): .appHost(app: a, host: h)
    case .host(let h), .undecryptedHost(let h), .pinnedHost(let h): .host(h) default: .all
    }
  }
  var source: FlowSourceFilter { switch self { case .marked: .marked case .hidden: .hidden case .undecrypted, .undecryptedHost: .undecrypted default: .any } }
  func apply(to f: inout FlowFilter) { (f.scope, f.source) = (scope, source) }
  static func item(for f: FlowFilter) -> Self {
    switch f.source {
    case .marked: .marked case .hidden: .hidden
    case .undecrypted: if case .host(let h) = f.scope { .undecryptedHost(h) } else { .undecrypted }
    case .any: switch f.scope { case .all: .all case .app(let n): .app(n) case .host(let h): .host(h) case .appHost(let a, let h): .appHost(app: a, host: h) }
    }
  }
}
struct SourceBarTally: Equatable {
  private(set) var allCount = 0, markedCount = 0, hiddenCount = 0, undecryptedCount = 0
  var byHost: [String: Int] = [:]
  var undecryptedHosts: [GroupCount] { byHost.map { .init(name: $0.key, count: $0.value) }.sorted { $0.name < $1.name } }
  init() {}
  static func recount(_ fs: [Flow]) -> Self {
    var t = Self()
    fs.forEach { t.count($0, 1) }
    return t
  }
  mutating func apply(_ ch: FlowChange, previous: (Int) -> Flow?) {
    if ch.cleared { self = .init() }
    var latest: [Int: Flow?] = [:]
    func cur(_ id: Int) -> Flow? { latest[id] ?? (ch.cleared ? nil : previous(id)) }
    for id in ch.removed {
      if let old = cur(id) { count(old, -1) }
      latest[id] = .some(nil)
    }
    for f in ch.upserted {
      if let old = cur(f.id) { count(old, -1) }
      count(f, 1)
      latest[f.id] = .some(f)
    }
  }
  mutating func count(_ f: Flow, _ d: Int) {
    if f.isHidden { return (hiddenCount += d) }
    allCount += d
    if f.displayMark != nil { markedCount += d }
    if f.method == "CONNECT" {
      undecryptedCount += d
      let v = (byHost[f.host] ?? 0) + d
      byHost[f.host] = v > 0 ? v : nil
    }
  }
}
struct SidebarNavigationRow<ID: Hashable> { var id: ID, parent: ID? = nil, canExpand = false, isExpanded = false, isEnabled = true }
enum SidebarNavigation {
  enum Direction { case up, down, left, right, activate }
  enum Action<ID: Hashable>: Equatable { case select(ID), expand(ID, Bool) }
  static func action<ID>(_ dir: Direction, selected: ID?, rows: [SidebarNavigationRow<ID>]) -> Action<ID>? {
    let i = rows.firstIndex { $0.id == selected }
    if dir == .down { return rows.dropFirst(i.map { $0 + 1 } ?? 0).first(where: \.isEnabled).map { .select($0.id) } }
    if dir == .up { return rows.prefix(i ?? rows.count).reversed().first(where: \.isEnabled).map { .select($0.id) } }
    guard let i, rows[i].isEnabled else { return nil }
    let r = rows[i]
    if dir == .activate { return .select(r.id) }
    if dir == .left { return r.canExpand && r.isExpanded ? .expand(r.id, false) : rows.first { $0.id == r.parent && $0.isEnabled }.map { .select($0.id) } }
    guard r.canExpand else { return nil }
    return !r.isExpanded ? .expand(r.id, true) : rows.dropFirst(i + 1).first { $0.parent == r.id && $0.isEnabled }.map { .select($0.id) }
  }
}
enum SettingsPage: String, CaseIterable, Identifiable {
  case general, appearance, privacy, trafficControl, https, tools, mcp, advanced
  var id: Self { self }
  var icon: String {
    switch self {
    case .general: "gearshape" case .appearance: "paintbrush" case .privacy: "hand.raised" case .trafficControl: "network"
    case .https: "lock.shield" case .tools: "hammer" case .mcp: "sparkles" case .advanced: "slider.horizontal.3"
    }
  }
  var title: String { tr("settings.page.\(rawValue).title") }
  func matches(_ q: String) -> Bool {
    q.isEmpty || (title + " " + tr("settings.page.\(rawValue).keywords")).range(of: q, options: [.caseInsensitive, .diacriticInsensitive], locale: L10n.locale) != nil
  }
}
