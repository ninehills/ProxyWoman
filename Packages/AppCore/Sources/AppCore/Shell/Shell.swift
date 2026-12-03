import FlowStore
import Foundation
import Localization
import Observation

public enum FlowDisplayOrder {
    public static func pausedFirst(_ visible: [Flow], paused: [Int]) -> [Flow] {
        guard !paused.isEmpty else { return visible }
        var rank: [Int: Int] = [:]
        for id in paused where rank[id] == nil { rank[id] = rank.count }
        var top: [Flow?] = Array(repeating: nil, count: rank.count)
        var rest: [Flow] = []
        rest.reserveCapacity(visible.count)
        for flow in visible {
            if let index = rank[flow.id], top[index] == nil { top[index] = flow } else { rest.append(flow) }
        }
        return top.compactMap { $0 } + rest
    }
}

public struct OverviewRow: Equatable, Sendable {
    public var title, value: String
    public var tone: BadgeTone?
    public init(title: String, value: String, tone: BadgeTone? = nil) { (self.title, self.value, self.tone) = (title, value, tone) }
}

public struct OverviewSection: Equatable, Sendable, Identifiable {
    public enum Kind: Sendable { case summary, timing, sizes, connection, rules }
    public var kind: Kind
    public var title: String
    public var rows: [OverviewRow]
    public var id: Kind { kind }
}

public enum FlowOverviewPresentation {
    public static func sections(
        for flow: Flow, ruleName: (UUID) -> String?, use24Hour: Bool = true, localizer: Localizer = L10n.localizer, cardIndex: OutcomeCardIndex? = nil
    ) -> [OverviewSection] {
        let none = localizer.string("overview.none")
        func row(_ key: String, _ value: String?, _ tone: BadgeTone? = nil) -> OverviewRow {
            OverviewRow(title: localizer.string(key), value: value?.nilIfEmpty ?? none, tone: tone)
        }
        let status: OverviewRow = switch flow.state {
        case .failed(let reason): row("overview.status", reason, .failure)
        case .inProgress: row("overview.status", localizer.string("overview.status.inProgress"), .pending)
        case .completed, .tunnel: row("overview.status", flow.statusCode.map(String.init))
        }
        let tls: String? = flow.method == "CONNECT" ? localizer.string("overview.tls.tunnel") : (flow.scheme == "https" ? localizer.string("overview.tls.decrypted") : nil)
        var result = [
            OverviewSection(kind: .summary, title: localizer.string("overview.section.summary"), rows: [
                row("overview.url", flow.url), row("overview.method", flow.method), status, row("overview.app", flow.client?.name),
            ]),
            OverviewSection(kind: .timing, title: localizer.string("overview.section.timing"), rows: [
                row("overview.started", Formatting.time(flow.startedAt, use24Hour: use24Hour, full: true)),
                row("overview.completed", flow.completedAt.map { Formatting.time($0, use24Hour: use24Hour, full: true) }),
                row("overview.duration", flow.completedAt.map { Formatting.duration($0.timeIntervalSince(flow.startedAt), locale: localizer.locale) }),
            ]),
            OverviewSection(kind: .sizes, title: localizer.string("overview.section.sizes"), rows: [
                row("overview.sent", Formatting.size(flow.bytesSent)), row("overview.received", Formatting.size(flow.bytesReceived)),
            ]),
            OverviewSection(kind: .connection, title: localizer.string("overview.section.connection"), rows: [
                row("overview.clientIP", flow.clientIP), row("overview.remoteIP", flow.remoteIP),
                row("overview.protocol", HTTPTransportPresentation.summary(flow.transport, localizer: localizer)), row("overview.tls", tls),
            ]),
        ]
        if let matches = flow.provenance.ruleMatches {
            let lines = RulePresentation.resultLines(matches, ruleName: ruleName, localizer: localizer, cardIndex: cardIndex)
            result.append(OverviewSection(kind: .rules, title: localizer.string("overview.section.rules"), rows: lines.map { OverviewRow(title: "", value: $0.text, tone: $0.tone == .attention ? .pending : .success) }))
        }
        return result
    }
}

public enum InspectorTab: String, Codable, CaseIterable, Sendable, Identifiable {
    case overview, requestDetails, rules
    public var id: Self { self }
    public var titleKey: String { "inspector.tab.\(rawValue)" }
    public var icon: String { self == .overview ? "chart.bar.doc.horizontal" : (self == .requestDetails ? "doc.text.magnifyingglass" : "bolt") }
}

public struct InspectorLayout: Codable, Equatable, Sendable {
    public static let widthRange = Double(ShellStyle.inspectorWidthRange.lowerBound)...Double(ShellStyle.inspectorWidthRange.upperBound)
    public static let defaultWidth = Double(ShellStyle.inspectorDefaultWidth)
    public var width: Double = InspectorLayout.defaultWidth { didSet { width = Self.clamped(width) } }
    public var isCollapsed = false
    public var tab: InspectorTab = .requestDetails
    public var sourceBarVisible = true
    public init() {}
    static func clamped(_ value: Double) -> Double { value.isFinite ? min(max(value, widthRange.lowerBound), widthRange.upperBound) : defaultWidth }
    private enum CodingKeys: String, CodingKey { case width, isCollapsed, tab, sourceBarVisible }
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let v = try c.decodeIfPresent(Double.self, forKey: .width) { width = Self.clamped(v) }
        isCollapsed = try c.decodeIfPresent(Bool.self, forKey: .isCollapsed) ?? isCollapsed
        if let raw = try c.decodeIfPresent(String.self, forKey: .tab), let known = InspectorTab(rawValue: raw) { tab = known }
        sourceBarVisible = try c.decodeIfPresent(Bool.self, forKey: .sourceBarVisible) ?? sourceBarVisible
    }
}

public enum InspectorTabStripPolicy {
    public static func showsTitle(selected: Bool) -> Bool { selected }
    public static func toggleLabelKey(isCollapsed: Bool) -> String { isCollapsed ? "inspector.toggle.show" : "inspector.toggle.hide" }
    public static let iconTabWidth: Double = 34
}

public enum ShellPage: String, CaseIterable, Sendable, Identifiable {
    case traffic, compose
    public var id: Self { self }
    public var titleKey: String { "shell.page.\(rawValue)" }
    public var icon: String { self == .traffic ? "eye" : "paperplane" }
}

@MainActor @Observable public final class MainShellModel {
    public var page: ShellPage = .traffic
    public private(set) var inspector: InspectorLayout
    public var dismissedExecuteRunID: UUID?
    @ObservationIgnored private let persist: @MainActor (InspectorLayout) -> Void
    public init(inspector: InspectorLayout, persist: @escaping @MainActor (InspectorLayout) -> Void) { (self.inspector, self.persist) = (inspector, persist) }
    public func selectTab(_ tab: InspectorTab) { update { ($0.tab, $0.isCollapsed) = (tab, false) } }
    public func setCollapsed(_ collapsed: Bool) { update { $0.isCollapsed = collapsed } }
    public func toggleCollapsed() { setCollapsed(!inspector.isCollapsed) }
    public func setSourceBarVisible(_ visible: Bool) { update { $0.sourceBarVisible = visible } }
    public func focusRequestDetails() {
        page = .traffic
        selectTab(.requestDetails)
    }
    public func showRules() {
        page = .traffic
        selectTab(.rules)
    }
    public func setWidth(_ width: Double) {
        let clamped = InspectorLayout.clamped(width)
        if abs(clamped - inspector.width) >= 1 { update { $0.width = clamped } }
    }
    private func update(_ change: (inout InspectorLayout) -> Void) {
        var next = inspector
        change(&next)
        guard next != inspector else { return }
        inspector = next
        persist(next)
    }
}

public enum ShellCommand: CaseIterable, Hashable, Sendable {
    case showTraffic, showCompose, newRequest, showRules, showBreakpoints, toggleInspector, toggleSourceBar
    case focusFilter, record, clear, importHAR, exportHAR, copyCurl, repeatRequest, saveAsMock, systemProxy
    case noCaching, allowList, blockList, networkConditions, settings, quit
}

public struct ShellShortcut: Equatable, Hashable, Sendable {
    public var key: Character
    public var command, shift, option, control: Bool
    public init(key: Character, command: Bool = true, shift: Bool = false, option: Bool = false, control: Bool = false) {
        (self.key, self.command, self.shift, self.option, self.control) = (key, command, shift, option, control)
    }
}

public enum ShellShortcuts {
    private static let table: [ShellCommand: ShellShortcut] = [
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
    public static func shortcut(for command: ShellCommand) -> ShellShortcut? { table[command] }
}

public enum SourceBarItem: Hashable, Sendable {
    case all, pinned, pinnedApp(String), pinnedHost(String), apps, app(String), appHost(app: String, host: String)
    case hosts, host(String), marked, hidden, undecrypted, undecryptedHost(String)
    public static func appDisplayName(_ name: String, localizer: Localizer = L10n.localizer) -> String {
        name == FlowGrouping.unknownApp ? localizer.string("sourceBar.unknownApp") : name
    }
    public var scope: FlowScope {
        switch self {
        case .app(let name), .pinnedApp(let name): .app(name)
        case .appHost(let app, let host): .appHost(app: app, host: host)
        case .host(let host), .undecryptedHost(let host), .pinnedHost(let host): .host(host)
        case .all, .pinned, .apps, .hosts, .marked, .hidden, .undecrypted: .all
        }
    }
    public var source: FlowSourceFilter {
        switch self {
        case .marked: .marked
        case .hidden: .hidden
        case .undecrypted, .undecryptedHost: .undecrypted
        default: .any
        }
    }
    public func apply(to filter: inout FlowFilter) { (filter.scope, filter.source) = (scope, source) }
    public static func item(for filter: FlowFilter) -> SourceBarItem {
        switch filter.source {
        case .marked: .marked
        case .hidden: .hidden
        case .undecrypted: if case .host(let host) = filter.scope { .undecryptedHost(host) } else { .undecrypted }
        case .any:
            switch filter.scope {
            case .all: .all
            case .app(let name): .app(name)
            case .host(let host): .host(host)
            case .appHost(let app, let host): .appHost(app: app, host: host)
            }
        }
    }
}

public struct SourceBarTally: Equatable, Sendable {
    public private(set) var allCount = 0
    public private(set) var markedCount = 0
    public private(set) var hiddenCount = 0
    public private(set) var undecryptedCount = 0
    private var undecryptedByHost: [String: Int] = [:]
    public var undecryptedHosts: [GroupCount] { undecryptedByHost.map { GroupCount(name: $0.key, count: $0.value) }.sorted { $0.name < $1.name } }
    public init() {}
    public mutating func apply(_ change: FlowChange, previous: (Int) -> Flow?) {
        if change.cleared { self = SourceBarTally() }
        var latest: [Int: Flow?] = [:]
        func current(_ id: Int) -> Flow? { latest[id] ?? (change.cleared ? nil : previous(id)) }
        for id in change.removed {
            if let old = current(id) { count(old, by: -1) }
            latest[id] = .some(nil)
        }
        for flow in change.upserted {
            if let old = current(flow.id) { count(old, by: -1) }
            count(flow, by: 1)
            latest[flow.id] = .some(flow)
        }
    }
    public static func recount(_ flows: [Flow]) -> SourceBarTally {
        var tally = SourceBarTally()
        for flow in flows { tally.count(flow, by: 1) }
        return tally
    }
    private mutating func count(_ flow: Flow, by delta: Int) {
        if flow.isHidden {
            hiddenCount += delta
            return
        }
        allCount += delta
        if flow.displayMark != nil { markedCount += delta }
        if flow.method == "CONNECT" {
            undecryptedCount += delta
            let v = (undecryptedByHost[flow.host] ?? 0) + delta
            undecryptedByHost[flow.host] = v > 0 ? v : nil
        }
    }
}

public struct SidebarNavigationRow<ID: Hashable> {
    public let id: ID
    public let parent: ID?
    public let canExpand, isExpanded, isEnabled: Bool
    public init(id: ID, parent: ID? = nil, canExpand: Bool = false, isExpanded: Bool = false, isEnabled: Bool = true) {
        (self.id, self.parent, self.canExpand, self.isExpanded, self.isEnabled) = (id, parent, canExpand, isExpanded, isEnabled)
    }
}

public enum SidebarNavigation {
    public enum Direction { case up, down, left, right, activate }
    public enum Action<ID: Hashable>: Equatable { case select(ID), expand(ID, Bool) }
    public static func action<ID>(_ direction: Direction, selected: ID?, rows: [SidebarNavigationRow<ID>]) -> Action<ID>? {
        let index = rows.firstIndex { $0.id == selected }
        switch direction {
        case .down: return rows.dropFirst(index.map { $0 + 1 } ?? 0).first(where: \.isEnabled).map { .select($0.id) }
        case .up: return rows.prefix(index ?? rows.count).reversed().first(where: \.isEnabled).map { .select($0.id) }
        case .left, .right, .activate:
            guard let index, rows[index].isEnabled else { return nil }
            let row = rows[index]
            if direction == .activate { return .select(row.id) }
            if direction == .left {
                return row.canExpand && row.isExpanded ? .expand(row.id, false) : rows.first { $0.id == row.parent && $0.isEnabled }.map { .select($0.id) }
            }
            guard row.canExpand else { return nil }
            return !row.isExpanded ? .expand(row.id, true) : rows.dropFirst(index + 1).first { $0.parent == row.id && $0.isEnabled }.map { .select($0.id) }
        }
    }
}

public enum SettingsPage: String, CaseIterable, Identifiable {
    case general, appearance, privacy, trafficControl, https, tools, mcp, advanced
    public var id: Self { self }
    public var icon: String {
        switch self {
        case .general: "gearshape"
        case .appearance: "paintbrush"
        case .privacy: "hand.raised"
        case .trafficControl: "network"
        case .https: "lock.shield"
        case .tools: "hammer"
        case .mcp: "sparkles"
        case .advanced: "slider.horizontal.3"
        }
    }
    public var title: String { title(using: L10n.localizer) }
    public func title(using localizer: Localizer) -> String { localizer.string("settings.page.\(rawValue).title") }
    public func keywords(using localizer: Localizer) -> String { localizer.string("settings.page.\(rawValue).keywords") }
    public func matches(_ query: String, using localizer: Localizer = L10n.localizer) -> Bool {
        query.isEmpty || (title(using: localizer) + " " + keywords(using: localizer)).range(of: query, options: [.caseInsensitive, .diacriticInsensitive], locale: localizer.locale) != nil
    }
}
