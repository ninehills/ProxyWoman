import AppCore
import AppKit
import FlowStore
import Foundation
import Localization
import Observation
import ProxyCore
import RulesEngine
import SwiftUI
import UniformTypeIdentifiers
import Viewers

@MainActor @Observable final class FlowListModel {
    var filter = FlowFilter() {
        didSet {
            guard filter != state.filter else { return }
            state.setFilter(filter)
            revision &+= 1
        }
    }
    var selectedID: Int?
    var pausedFlowIDs: [Int] = [] { didSet { if pausedFlowIDs != oldValue { revision &+= 1 } } }
    var autoSelectsLatest = false { didSet { if autoSelectsLatest, !oldValue { selectLatest() } } }
    private(set) var hostGroups: [GroupCount] = []
    private(set) var appGroups: [GroupCount] = []
    private(set) var sourceTally = SourceBarTally()
    private(set) var revision = 0
    @ObservationIgnored private var state = FlowListState()
    @ObservationIgnored private var displayedCache: (revision: Int, rows: [Flow])?
    @ObservationIgnored private let store: FlowStore
    @ObservationIgnored private var appPaths: [String: String] = [:]
    @ObservationIgnored private(set) var clearConfirmation: FlowClearConfirmation!

    init(store: FlowStore, breakpoints: (any BreakpointClient)? = nil) {
        self.store = store
        let changes = store.changes()
        Task { [weak self] in for await change in changes { self?.apply(change) } }
        clearConfirmation = FlowClearConfirmation(client: breakpoints) { [weak self] in
            self?.selectedID = nil
            self?.filter.scope = .all
            self?.store.clear()
        }
    }
    var collection: FlowCollection { read { $0.collection } }
    var visible: [Flow] { read { $0.visible } }
    var hiddenCount: Int { read { $0.hiddenCount } }
    var selectedFlow: Flow? { selectedID.flatMap { shownFlow(id: $0) } }
    var quickFilterSelection: Set<QuickFilterChip> { QuickFilter.selection(from: filter) }
    private var showsHiddenFlows: Bool { filter.source == .hidden || filter.includeHidden }
    var displayed: [Flow] {
        _ = revision
        guard !pausedFlowIDs.isEmpty else { return state.visible }
        if let cache = displayedCache, cache.revision == revision { return cache.rows }
        let rows = FlowDisplayOrder.pausedFirst(state.visible, paused: pausedFlowIDs)
        displayedCache = (revision, rows)
        return rows
    }
    func displayedRow(ofID id: Int) -> Int? {
        let rows = displayed
        guard !pausedFlowIDs.isEmpty else { return rows.index(ofID: id) }
        var seen = Set<Int>()
        let top = pausedFlowIDs.filter { state.visible.index(ofID: $0) != nil && seen.insert($0).inserted }
        if let row = top.firstIndex(of: id) { return row }
        guard let index = state.visible.index(ofID: id) else { return nil }
        return index - top.filter { $0 < id }.count + top.count
    }
    func shownFlow(id: Int) -> Flow? { collection.flow(id: id).flatMap { $0.isHidden && !showsHiddenFlows ? nil : $0 } }
    func hostGroups(ofApp app: String) -> [GroupCount] { read { $0.hostGroups(ofApp: app) } }
    func executablePath(ofApp app: String) -> String? { appPaths[app] }
    func requestClear() { Task { await clearConfirmation.request() } }
    func toggleQuickFilter(_ chip: QuickFilterChip) { editFilter { QuickFilter.apply(QuickFilter.toggling(chip, in: quickFilterSelection), to: &$0) } }
    func showRuleMatches(ids: [Int]) { editFilter { QuickFilter.showRuleMatches(ids: ids, in: &$0) } }
    func clearRuleMatches() { editFilter { QuickFilter.clearRuleMatches(&$0) } }
    func selectEarliestPaused(of ids: [Int]) { if let first = ids.first, first != selectedID { selectedID = first } }
    func apply(_ change: FlowChange) {
        var tally = sourceTally
        tally.apply(change, previous: { state.collection.flow(id: $0) })
        if tally != sourceTally { sourceTally = tally }
        state.apply(change)
        for flow in change.upserted where flow.client?.executablePath != nil {
            if let c = flow.client, appPaths[c.name] == nil { appPaths[c.name] = c.executablePath }
        }
        if let id = selectedID, let flow = state.collection.flow(id: id) {
            if flow.isHidden && !showsHiddenFlows { selectedID = nil }
        } else if selectedID != nil { selectedID = nil }
        revision &+= 1
        if state.filter != filter { filter = state.filter }
        if state.hostGroups != hostGroups { hostGroups = state.hostGroups }
        if state.appGroups != appGroups { appGroups = state.appGroups }
        if autoSelectsLatest { selectLatest() }
    }
    private func selectLatest() { if let latest = state.visible.last?.id, latest != selectedID { selectedID = latest } }
    private func read<T>(_ body: (FlowListState) -> T) -> T {
        _ = revision
        return body(state)
    }
    private func editFilter(_ mutate: (inout FlowFilter) -> Void) {
        var f = filter
        mutate(&f)
        filter = f
    }
}

struct MainWindowCommandTarget {
    let flowList: FlowListModel
    let exportHAR, copyCurl, focusSidebarFilter: () -> Void
}
struct RulesWindowCommandTarget {
    let canDeleteSelection: Bool
    let deleteSelection: () -> Void
}
private struct RulesWindowCommandKey: FocusedValueKey { typealias Value = RulesWindowCommandTarget }
private struct MainWindowCommandKey: FocusedValueKey { typealias Value = MainWindowCommandTarget }
extension FocusedValues {
    var rulesWindowCommands: RulesWindowCommandTarget? { get { self[RulesWindowCommandKey.self] } set { self[RulesWindowCommandKey.self] = newValue } }
    var mainWindowCommands: MainWindowCommandTarget? { get { self[MainWindowCommandKey.self] } set { self[MainWindowCommandKey.self] = newValue } }
}

extension KeyboardShortcut {
    init(_ s: ShellShortcut) {
        let pairs: [(Bool, EventModifiers)] = [(s.command, .command), (s.shift, .shift), (s.option, .option), (s.control, .control)]
        self.init(s.key == "\r" ? .return : KeyEquivalent(s.key), modifiers: pairs.reduce(into: EventModifiers()) { if $1.0 { $0.insert($1.1) } })
    }
}
extension View { func shellShortcut(_ command: ShellCommand) -> some View { keyboardShortcut(ShellShortcuts.shortcut(for: command).map(KeyboardShortcut.init)) } }

struct AppCommands: Commands {
    let appModel: AppModel
    let flowList: FlowListModel
    @FocusedValue(\.mainWindowCommands) private var mainWindow
    @FocusedValue(\.rulesWindowCommands) private var rulesWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    var body: some Commands {
        CommandGroup(replacing: .appInfo) { Button(Lf("appCommands.about", AppInfo.name)) { NSApp.orderFrontStandardAboutPanel(nil) } }
        CommandGroup(replacing: .appTermination) { Button(Lf("appCommands.quitNamed", AppInfo.name)) { NSApp.terminate(nil) }.shellShortcut(.quit) }
        CommandGroup(replacing: .newItem) {
            Button(L("compose.command.newRequest")) {
                appModel.composeWorkspace.newBlankTab()
                showPage(.compose)
            }.shellShortcut(.newRequest)
            Divider()
            Button(L("appCommands.importHAR")) {
                appModel.importHAR()
                showPage(.traffic)
            }.shellShortcut(.importHAR)
            Button(L("appCommands.exportHAR")) { mainWindow?.exportHAR() }.shellShortcut(.exportHAR).disabled(mainWindow?.flowList.visible.isEmpty != false)
        }
        CommandGroup(after: .pasteboard) {
            Button(L("appCommands.copyCurl")) { mainWindow?.copyCurl() }.shellShortcut(.copyCurl).disabled(mainWindow?.flowList.selectedFlow.map { $0.method != "CONNECT" } != true)
            Divider()
            Button(L("repeat.entry.menu")) { if let flow = mainWindow?.flowList.selectedFlow { appModel.beginRepeat(flow: flow) } }
                .shellShortcut(.repeatRequest).disabled(mainWindow == nil || !appModel.canRepeat(flow: mainWindow?.flowList.selectedFlow))
            Button(L("rules.mock.menu")) {
                if let flow = mainWindow?.flowList.selectedFlow { appModel.saveResponseAsMock(flow: flow, openRules: openRules, openEditor: { openWindow(id: ProxyWomanApp.ruleEditorWindowID) }) }
            }.shellShortcut(.saveAsMock).disabled(mainWindow == nil || !appModel.canSaveResponseAsMock(flow: mainWindow?.flowList.selectedFlow))
            Divider()
            Button(L("rules.action.delete")) { rulesWindow?.deleteSelection() }.disabled(rulesWindow?.canDeleteSelection != true)
            Divider()
            Button(L("appCommands.clear")) { mainWindow?.flowList.requestClear() }.shellShortcut(.clear).disabled(mainWindow == nil)
        }
        CommandGroup(before: .toolbar) {
            Button(L("appCommands.showTraffic")) { showPage(.traffic) }.shellShortcut(.showTraffic)
            Button(L("appCommands.showCompose")) { showPage(.compose) }.shellShortcut(.showCompose)
            Divider()
            Button(L("appCommands.filter")) { mainWindow?.focusSidebarFilter() }.shellShortcut(.focusFilter).disabled(mainWindow == nil)
            Toggle(L("appCommands.autoSelectLatest"), isOn: bind({ mainWindow?.flowList.autoSelectsLatest ?? false }, { mainWindow?.flowList.autoSelectsLatest = $0 })).disabled(mainWindow == nil)
            Button(L(appModel.shell.inspector.sourceBarVisible ? "appCommands.hideSidebar" : "appCommands.showSidebar")) { appModel.shell.setSourceBarVisible(!appModel.shell.inspector.sourceBarVisible) }
                .shellShortcut(.toggleSourceBar).disabled(mainWindow == nil)
            Button(L(appModel.shell.inspector.isCollapsed ? "inspector.toggle.show" : "inspector.toggle.hide")) { appModel.shell.toggleCollapsed() }
                .shellShortcut(.toggleInspector).disabled(mainWindow == nil)
            choicePicker(L("appCommands.detailLayout"),
                         selection: bind({ appModel.settings.preferences.contentLayout }, { if mainWindow != nil { appModel.settings.preferences.contentLayout = $0 } }),
                         options: [(.vertical, L("appCommands.verticalLayout")), (.horizontal, L("appCommands.horizontalLayout"))]).disabled(mainWindow == nil)
            Divider()
        }
        CommandMenu(L("appCommands.tools")) {
            let tools = appModel.trafficTools, cond = tools.policy.conditions
            Button(L(appModel.isRecording ? "appCommands.pauseRecording" : "appCommands.startRecording")) { appModel.setRecording(!appModel.isRecording) }.shellShortcut(.record)
            Toggle(L("appCommands.systemProxy"), isOn: bind({ appModel.isSystemProxyEnabled }, { if appModel.requestSystemProxy($0) { MainWindowLocator.bringToFront(openWindow: openWindow) } }))
                .shellShortcut(.systemProxy).disabled(appModel.listeningPort == nil && !appModel.isSystemProxyEnabled)
            Divider()
            Button(L("rules.command.open"), action: openRules).shellShortcut(.showRules)
            Button(L("rules.action.new")) {
                appModel.ruleEditorSession.openNew(inGroup: nil)
                openWindow(id: ProxyWomanApp.ruleEditorWindowID)
            }.disabled(!appModel.rulesEditor.canMutate)
            Toggle(L("rules.globalSwitch.toggle"), isOn: bind({ appModel.rulesSwitch.isOn }, { appModel.rulesSwitch.setOn($0) }))
            Button(L("breakpoints.command.open")) {
                MainWindowLocator.bringToFront(openWindow: openWindow)
                flowList.selectEarliestPaused(of: appModel.breakpointQueue.pausedFlowIDs)
                appModel.shell.focusRequestDetails()
            }.shellShortcut(.showBreakpoints)
            Divider()
            Toggle(L("traffic.noCaching.menu"), isOn: bind({ tools.policy.noCaching }, { tools.setNoCaching($0) })).shellShortcut(.noCaching)
            Menu(L("traffic.conditions.menu")) {
                Toggle(L("traffic.conditions.off"), isOn: bind({ !cond.enabled }, { _ in tools.setConditionsEnabled(false) }))
                Divider()
                ForEach(NetworkPreset.allCases, id: \.self) { preset in
                    Toggle(TrafficPresentation.title(of: preset), isOn: bind({ cond.enabled && cond.global == .preset(preset) }, { _ in
                        tools.setGlobalCondition(.preset(preset))
                        tools.setConditionsEnabled(true)
                    }))
                }
                Divider()
                Button(L("traffic.conditions.custom")) { trafficControl(.conditions) }
            }
            Button(TrafficToolsTab.allow.title) { trafficControl(.allow) }.shellShortcut(.allowList)
            Button(TrafficToolsTab.block.title) { trafficControl(.block) }.shellShortcut(.blockList)
            Button(L("traffic.command.conditionsWindow")) { trafficControl(.conditions) }.shellShortcut(.networkConditions)
            Divider()
            settingsButton("appCommands.sslListAction", appModel.prepareHTTPSSettings)
            settingsButton("appCommands.advancedProxyAction", appModel.prepareAdvancedProxySettings)
        }
        CommandMenu(L("appCommands.certificate")) {
            settingsButton("appCommands.installCertificateAction", appModel.prepareCertificateSettings)
            settingsButton("appCommands.installOnPhoneAction", appModel.prepareAdvancedProxySettings)
            Button(L("appCommands.installOnSimulatorAction"), action: appModel.installCertificateOnSimulators)
            Button(L("appCommands.exportCertificateAction"), action: appModel.exportCertificate)
            Button(L("appCommands.showInFinder"), action: appModel.revealCertificate)
            Divider()
            Button(L("appCommands.removeTrustAction"), action: appModel.confirmAndRemoveCertificateTrust).disabled(!appModel.isCATrusted)
        }
    }
    private func settingsButton(_ key: String, _ prepare: @escaping () -> Void) -> some View {
        Button(L(key)) {
            prepare()
            openSettings()
        }
    }
    private func openRules() {
        appModel.shell.showRules()
        MainWindowLocator.bringToFront(openWindow: openWindow)
    }
    private func showPage(_ page: ShellPage) {
        appModel.shell.page = page
        MainWindowLocator.bringToFront(openWindow: openWindow)
    }
    private func trafficControl(_ tab: TrafficToolsTab) {
        appModel.prepareTrafficControl(tab)
        openSettings()
    }
}

struct MenuBarContent: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    var body: some View {
        Text(AppInfo.name)
        Text(model.listeningPort.map { Lf("menuBarContent.listeningPort", String($0)) } ?? L("mainToolbar.proxyStopped"))
        Divider()
        Button(L(model.isRecording ? "appCommands.pauseRecording" : "appCommands.startRecording")) { model.setRecording(!model.isRecording) }
        Toggle(L("appCommands.systemProxy"), isOn: bind({ model.isSystemProxyEnabled }, { if model.requestSystemProxy($0) { MainWindowLocator.bringToFront(openWindow: openWindow) } }))
            .disabled(model.listeningPort == nil && !model.isSystemProxyEnabled)
        Divider()
        Button(L("menuBarContent.openMainWindow")) { MainWindowLocator.bringToFront(openWindow: openWindow) }
        Button(L("appCommands.settings")) {
            openSettings()
            NSApp.activate()
        }
        Divider()
        Button(Lf("appCommands.quitNamed", AppInfo.name)) { NSApp.terminate(nil) }
    }
}

struct FlowTableStyle: Equatable {
    var fontSize: Int
    var monospaced, zebraRows, use24HourTime, fullTimeFormat, showsCommentColumn: Bool
    var truncation: TruncationStyle
    init(_ p: Preferences) {
        (fontSize, monospaced, zebraRows, truncation, use24HourTime, fullTimeFormat, showsCommentColumn) =
            (p.fontSize, p.monospaced, p.zebraRows, p.truncation, p.use24HourTime, p.fullTimeFormat, p.showCommentColumn)
    }
}

struct FlowTableView: NSViewRepresentable {
    let model: FlowListModel
    let appModel: AppModel
    let revision: Int
    let style: FlowTableStyle
    @Binding var selectedID: Int?
    var onDoubleClick: (Int) -> Void = { _ in }
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    func makeCoordinator() -> Coordinator { Coordinator(model: model, appModel: appModel, selectedID: $selectedID) }
    func makeNSView(context: Context) -> NSScrollView {
        let table = NSTableView(), scroll = NSScrollView()
        (table.style, table.intercellSpacing, table.allowsMultipleSelection, table.allowsEmptySelection, table.allowsColumnReordering, table.columnAutoresizingStyle) =
            (.fullWidth, NSSize(width: 3, height: 2), false, true, false, .noColumnAutoresizing)
        Column.defaultColumns.forEach { table.addTableColumn($0.makeTableColumn()) }
        (table.dataSource, table.delegate, table.target, table.action, table.doubleAction) =
            (context.coordinator, context.coordinator, context.coordinator, #selector(Coordinator.rowClicked(_:)), #selector(Coordinator.rowDoubleClicked(_:)))
        for isHeader in [false, true] {
            let m = NSMenu()
            (m.autoenablesItems, m.delegate) = (false, context.coordinator)
            if isHeader { table.headerView?.menu = m } else { table.menu = m }
        }
        (scroll.documentView, scroll.hasVerticalScroller, scroll.hasHorizontalScroller, scroll.autohidesScrollers) = (table, true, true, true)
        context.coordinator.tableView = table
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.clipViewDidResize(_:)), name: NSView.frameDidChangeNotification, object: scroll.contentView)
        return scroll
    }
    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let c = context.coordinator, openWin = openWindow, openSet = openSettings, app = appModel
        (c.selectedID, c.onDoubleClick, c.openRuleEditor) = ($selectedID, onDoubleClick, { openWin(id: ProxyWomanApp.ruleEditorWindowID) })
        c.openRules = {
            app.shell.showRules()
            MainWindowLocator.bringToFront(openWindow: openWin)
        }
        c.openCompose = {
            app.openCompose($0, isReplay: $1)
            MainWindowLocator.bringToFront(openWindow: openWin)
        }
        c.openTrafficTools = {
            app.prepareTrafficControl($0)
            openSet()
        }
        c.update(revision: revision, style: style, selectedID: selectedID)
    }
    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) { coordinator.releaseColorPanel() }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        var selectedID: Binding<Int?>
        var onDoubleClick: (Int) -> Void = { _ in }
        weak var tableView: NSTableView?
        var openRules, openRuleEditor: (() -> Void)?
        var openCompose: ((ComposeDraft, Bool) -> Void)?
        var openTrafficTools: ((TrafficToolsTab) -> Void)?
        private let model: FlowListModel
        private let appModel: AppModel
        private var revision: Int?
        private var style: FlowTableStyle?
        private var metrics = FlowTableMetrics(fontSize: 12, monospaced: true, generation: 0)
        private var urlLineBreakMode: NSLineBreakMode = .byTruncatingTail
        private var rowCount = 0
        private var isUpdating = false, isFittingColumns = false, columnFitScheduled = false
        private var customColorFlowID, colorPanelToken: Int?
        private var colorPanelCloseObserver: NSObjectProtocol?

        init(model: FlowListModel, appModel: AppModel, selectedID: Binding<Int?>) {
            (self.model, self.appModel, self.selectedID) = (model, appModel, selectedID)
            super.init()
            NotificationCenter.default.addObserver(self, selector: #selector(iconDidLoad(_:)), name: AppIconCache.didLoadIcon, object: nil)
        }
        deinit { if let token = colorPanelToken { Task { @MainActor in ColorPanelOwnership.shared.release(token) } } }

        func update(revision: Int, style: FlowTableStyle, selectedID: Int?) {
            guard let tableView else { return }
            isUpdating = true
            defer { isUpdating = false }
            let styleChanged = style != self.style
            if styleChanged { apply(style, to: tableView) }
            guard revision != self.revision || styleChanged else {
                if selectedID != flow(at: tableView.selectedRow)?.id {
                    select(selectedID, in: tableView)
                    if tableView.selectedRow >= 0 { tableView.scrollRowToVisible(tableView.selectedRow) }
                }
                return
            }
            let wasAtBottom = tableView.enclosingScrollView.map { $0.contentView.documentVisibleRect.maxY >= tableView.bounds.height - tableView.rowHeight } ?? true
            (self.revision, rowCount) = (revision, model.displayed.count)
            tableView.reloadData()
            scheduleColumnFit()
            select(selectedID, in: tableView)
            if rowCount > 0, model.autoSelectsLatest || wasAtBottom {
                tableView.scrollRowToVisible(model.autoSelectsLatest && tableView.selectedRow >= 0 ? tableView.selectedRow : rowCount - 1)
            }
        }
        private func apply(_ style: FlowTableStyle, to tableView: NSTableView) {
            let prev = self.style
            self.style = style
            if prev?.fontSize != style.fontSize || prev?.monospaced != style.monospaced {
                metrics = FlowTableMetrics(fontSize: style.fontSize, monospaced: style.monospaced, generation: metrics.generation + 1)
                tableView.rowHeight = metrics.rowHeight
            }
            urlLineBreakMode = switch style.truncation { case .head: .byTruncatingHead case .middle: .byTruncatingMiddle case .tail: .byTruncatingTail }
            tableView.usesAlternatingRowBackgroundColors = style.zebraRows
            if prev?.showsCommentColumn != style.showsCommentColumn {
                let existing = tableView.tableColumn(withIdentifier: Column.comment.identifier)
                if style.showsCommentColumn, existing == nil { tableView.addTableColumn(Column.comment.makeTableColumn()) }
                if !style.showsCommentColumn, let existing { tableView.removeTableColumn(existing) }
                scheduleColumnFit()
            }
            if prev == nil || prev?.fontSize != style.fontSize || prev?.monospaced != style.monospaced || prev?.use24HourTime != style.use24HourTime || prev?.fullTimeFormat != style.fullTimeFormat {
                if let col = tableView.tableColumn(withIdentifier: Column.time.identifier) {
                    let sample = Formatting.time(Date(timeIntervalSince1970: 1_791_000_000), use24Hour: style.use24HourTime, full: style.fullTimeFormat)
                    col.width = ceil((sample as NSString).size(withAttributes: [.font: metrics.numberFont]).width) + 14
                }
                scheduleColumnFit()
            }
        }
        private func flow(at row: Int) -> Flow? {
            let rows = model.displayed
            return row >= 0 && row < min(rowCount, rows.count) ? rows[row] : nil
        }
        private func select(_ id: Int?, in tableView: NSTableView) {
            if let id, let row = model.displayedRow(ofID: id), row < rowCount { tableView.selectRowIndexes([row], byExtendingSelection: false) }
            else { tableView.deselectAll(nil) }
        }
        @objc func clipViewDidResize(_ notification: Notification) { scheduleColumnFit() }
        func tableViewColumnDidResize(_ notification: Notification) { scheduleColumnFit() }
        private func scheduleColumnFit() {
            guard !isFittingColumns, !columnFitScheduled else { return }
            columnFitScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.columnFitScheduled = false
                if let table = self.tableView { self.fitURLColumn(in: table) }
            }
        }
        private func fitURLColumn(in table: NSTableView) {
            guard !isFittingColumns, let clip = table.enclosingScrollView?.contentView, clip.bounds.width > 0,
                  let url = table.tableColumn(withIdentifier: Column.url.identifier) else { return }
            isFittingColumns = true
            defer { isFittingColumns = false }
            let fixed = table.tableColumns.filter { $0 !== url }.reduce(0) { $0 + $1.width }
            let spacing = max(0, table.rect(ofColumn: table.numberOfColumns - 1).maxX - table.tableColumns.reduce(0) { $0 + $1.width })
            let width = FlowTableLayout.urlWidth(viewport: clip.bounds.width, fixedColumns: fixed, spacing: spacing)
            if abs(url.width - width) > 0.5 {
                url.width = width
                table.tile()
            }
            let fitted = max(clip.bounds.width, table.rect(ofColumn: table.numberOfColumns - 1).maxX)
            if abs(table.frame.width - fitted) > 0.5 { table.setFrameSize(NSSize(width: fitted, height: table.frame.height)) }
        }
        @objc private func iconDidLoad(_ notification: Notification) {
            guard let tableView, rowCount > 0 else { return }
            let col = tableView.column(withIdentifier: Column.app.identifier), rows = tableView.rows(in: tableView.visibleRect)
            if col >= 0, rows.length > 0 { tableView.reloadData(forRowIndexes: IndexSet(integersIn: rows.location..<(rows.location + rows.length)), columnIndexes: [col]) }
        }
        func numberOfRows(in tableView: NSTableView) -> Int { rowCount }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn, let col = Column(rawValue: tableColumn.identifier.rawValue), let flow = flow(at: row), let style else { return nil }
            let reused = tableView.makeView(withIdentifier: col.identifier, owner: self)
            switch col {
            case .dot, .ssl:
                let cell = reused as? FlowSymbolCell ?? FlowSymbolCell(identifier: col.identifier, pointSize: col == .dot ? 8 : nil)
                if col == .dot { cell.show(symbol: "circle.fill", tint: Palette.text(for: FlowIndicators.dotTone(of: flow)), a11y: nil) }
                else {
                    let ind = FlowIndicators.ssl(of: flow)
                    cell.show(symbol: ind.symbolName, tint: ind == .decrypted ? Palette.success : .secondaryLabelColor, a11y: L(ind == .tunnel ? "common.tunnel" : "flowTableCells.decrypted"))
                }
                return cell
            case .method, .status:
                let cell = reused as? FlowBadgeCell ?? FlowBadgeCell(identifier: col.identifier)
                let badge = col == .method ? StatusBadge(text: flow.method, tone: .neutral) : StatusBadge.of(flow)
                cell.configure(text: badge.text, tone: badge.tone, font: metrics.badgeFont)
                return cell
            default:
                let cell = reused as? FlowTextCell ?? FlowTextCell(identifier: col.identifier, hasImage: col == .app)
                cell.style(font: col.isNumeric ? metrics.numberFont : metrics.textFont, lineBreakMode: col == .url ? urlLineBreakMode : .byTruncatingTail, metrics: metrics)
                if col == .id, model.pausedFlowIDs.contains(flow.id) {
                    let att = NSTextAttachment()
                    att.image = NSImage(systemSymbolName: "pause.circle.fill", accessibilityDescription: L("breakpoints.row.paused"))?.withSymbolConfiguration(.init(paletteColors: [Palette.pending]))
                    let text = NSMutableAttributedString(attachment: att)
                    text.append(NSAttributedString(string: " \(flow.id)", attributes: [.font: metrics.numberFont, .foregroundColor: NSColor.labelColor]))
                    cell.textField?.attributedStringValue = text
                    cell.textField?.setAccessibilityLabel(Lf("breakpoints.row.pausedA11y", L("breakpoints.row.paused"), flow.id))
                } else {
                    cell.textField?.setAccessibilityLabel(nil)
                    cell.textField?.stringValue = switch col {
                    case .id: String(flow.id) case .url: flow.url case .app: FlowIndicators.appName(of: flow)
                    case .time: Formatting.time(flow.startedAt, use24Hour: style.use24HourTime, full: style.fullTimeFormat)
                    case .duration: Formatting.duration(flow.duration) case .request: Formatting.size(flow.bytesSent)
                    case .response: Formatting.size(flow.bytesReceived) case .comment: flow.comment ?? ""
                    case .dot, .method, .status, .ssl: ""
                    }
                }
                cell.markForeground = col == .url ? flow.displayMark.flatMap(MarkPalette.foreground) : nil
                if col == .app {
                    cell.imageView?.image = FlowIndicators.appSymbolName(of: flow).flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: FlowIndicators.appName(of: flow)) }
                        ?? AppIconCache.shared.icon(forExecutable: flow.client?.executablePath)
                }
                return cell
            }
        }
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let rv = tableView.makeView(withIdentifier: MarkedRowView.identifier, owner: self) as? MarkedRowView ?? MarkedRowView(reusable: true), f = flow(at: row)
            rv.apply(f, isPaused: f.map { model.pausedFlowIDs.contains($0.id) } ?? false)
            return rv
        }
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isUpdating, let tableView else { return }
            (model.autoSelectsLatest, selectedID.wrappedValue) = (false, flow(at: tableView.selectedRow)?.id)
        }
        @objc func rowDoubleClicked(_ sender: NSTableView) { if let f = flow(at: sender.clickedRow) { onDoubleClick(f.id) } }
        @objc func rowClicked(_ sender: NSTableView) { if sender.clickedRow >= 0 { model.autoSelectsLatest = false } }
        private func latest(_ flow: Flow) -> Flow { model.collection.flow(id: flow.id) ?? flow }

        func menuNeedsUpdate(_ menu: NSMenu) {
            if menu === tableView?.headerView?.menu {
                ToolBarMenu.make([.init(title: L("traffic.column.comment"), state: appModel.settings.preferences.showCommentColumn ? .on : .off) { [weak self] in
                    self?.appModel.settings.preferences.showCommentColumn.toggle()
                }], into: menu)
                return
            }
            guard let row = tableView?.clickedRow, let flow = flow(at: row) else {
                menu.removeAllItems()
                return
            }
            let p = appModel.settings.preferences, manual = flow.manualMark, app = flow.client?.name
            let appPinned = app.map { p.isPinned(app: $0) } == true, hostPinned = p.isPinned(host: flow.host)
            let excluded = appModel.settings.decryption.hasActiveExactExclusion(for: flow.host)
            let editBlock = ComposeEntry.edit(flow), replayBlock = ComposeEntry.replay(flow)
            func act(_ title: String, on: Bool = true, tip: String? = nil, _ work: @escaping (Coordinator, Flow) -> Void) -> ToolBarMenuItem {
                .init(title: title, isEnabled: on, toolTip: tip) { [weak self] in if let self { work(self, self.latest(flow)) } }
            }
            var items: [ToolBarMenuItem] = [
                .init(title: L("flowTableView.copyURL")) { copyToPasteboard(flow.url) },
                act(L("appCommands.copyCurl"), on: flow.method != "CONNECT") { me, _ in
                    let port = me.appModel.listeningPort ?? me.appModel.settings.port
                    copyToPasteboard(CurlExporter.command(for: flow, options: CurlOptions(proxy: p.copyAddsProxy ? "http://\(me.appModel.listenHost):\(port)" : nil, preserveOriginalHeaders: p.copyPreservesOriginalHeaders)))
                },
                .init(title: L("flowMenu.mark"), children: MarkPalette.presets.map { preset in
                    let img = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { r in
                        MarkPalette.swatch(forHex: preset.lightHex).setFill()
                        NSBezierPath(ovalIn: r.insetBy(dx: 1, dy: 1)).fill()
                        return true
                    }
                    return ToolBarMenuItem(title: L(preset.localizationKey), image: img, state: manual?.background.uppercased() == preset.lightHex ? .on : .off) { [weak self] in
                        if let self { self.appModel.flowAnnotations.mark(preset, flowID: self.latest(flow).id) }
                    }
                } + [.separator, act(L("flowMenu.mark.custom")) { $0.openColorPanel(for: $1) },
                     act(L("flowMenu.mark.clear"), on: manual != nil) { $0.appModel.flowAnnotations.clearMark(flowID: $1.id) }]),
                act(L(flow.comment != nil ? "flowMenu.comment.edit" : "flowMenu.comment.add")) { me, f in
                    switch CommentPrompt.run(current: f.comment) {
                    case .save(let t): me.appModel.flowAnnotations.setComment(t, flowID: f.id)
                    case .clear: me.appModel.flowAnnotations.setComment(nil, flowID: f.id)
                    case .cancel: break
                    }
                },
                .separator,
                act(L("compose.entry.edit"), on: editBlock == nil, tip: editBlock?.localizedDescription) { me, f in
                    if let d = me.appModel.composeDraft(flow: f, variant: .original) { me.openCompose?(d, false) }
                },
            ]
            if editBlock == nil, ComposeEntry.effectiveAvailable(flow) {
                items.append(act(L("compose.edit.variant.effective"), on: ComposeEntry.edit(flow, variant: .effective) == nil) { me, f in
                    if let d = me.appModel.composeDraft(flow: f, variant: .effective) { me.openCompose?(d, false) }
                })
            }
            items += [
                act(L("compose.entry.replay"), on: replayBlock == nil, tip: replayBlock?.localizedDescription ?? L("compose.entry.replay.help")) { me, f in
                    if ComposeEntry.replay(f) == nil { me.openCompose?(ComposeDraft(from: f), true) }
                },
                act(L("repeat.entry.menu"), on: appModel.canRepeat(flow: flow), tip: replayBlock?.localizedDescription) { $0.appModel.beginRepeat(flow: $1) },
            ]
            var seen: Set<String> = []
            for r in [editBlock, replayBlock].compactMap({ $0?.localizedDescription }) where seen.insert(r).inserted { items.append(.note(r)) }
            items += [
                .separator,
                act(L(appPinned ? "flowTableView.unpinApp" : "flowTableView.pinApp"), on: app != nil) { me, _ in if let app { me.appModel.settings.preferences.setPinned(!appPinned, app: app) } },
                act(L(hostPinned ? "flowTableView.unpinHost" : "flowTableView.pinHost")) { me, _ in me.appModel.settings.preferences.setPinned(!hostPinned, host: flow.host) },
                .separator,
                act(L("traffic.flowMenu.blockHost")) { $0.applyTrafficTool($1, kind: .block) },
                act(L("traffic.flowMenu.captureOnlyHost")) { $0.applyTrafficTool($1, kind: .allow) },
                .init(title: L("traffic.flowMenu.throttleHost"), children: NetworkPreset.allCases.map { preset in
                    act(TrafficPresentation.title(of: preset)) { $0.applyTrafficTool($1, kind: .throttle(preset)) }
                }),
                .separator,
                act(L(excluded ? "sidebarView.enableHostDecryption" : "sidebarView.disableHostDecryption")) { me, _ in me.appModel.setDecryption(excluded: !excluded, for: flow.host) },
                .separator,
                act(L("rules.flowMenu.newRule"), on: flow.method != "CONNECT" && appModel.rulesEditor.canMutate) { me, _ in
                    me.appModel.ruleEditorSession.openSeed(RuleEditorDraft.fromFlow(flow, kind: RuleKind.kindForNewDraft(selected: nil)))
                    me.openRuleEditor?()
                },
                act(L("rules.mock.menu"), on: appModel.canSaveResponseAsMock(flow: flow), tip: appModel.responseMockBlockReason(flow: flow)) { me, f in
                    let r = me.openRules, e = me.openRuleEditor
                    me.appModel.saveResponseAsMock(flow: f, openRules: { r?() }, openEditor: { e?() })
                },
                act(L("flowMenu.execute"), on: flow.state != .inProgress) { me, f in
                    if f.state != .inProgress { me.appModel.executeNow(rules: [], selectedIDs: [f.id], visibleIDs: me.model.visible.map(\.id), scope: .selected) }
                },
            ]
            ToolBarMenu.make(items, into: menu)
        }
        private func openColorPanel(for flow: Flow) {
            if let obs = colorPanelCloseObserver { NotificationCenter.default.removeObserver(obs) }
            (customColorFlowID, colorPanelCloseObserver, colorPanelToken) = (flow.id, nil, ColorPanelOwnership.shared.claim())
            let panel = NSColorPanel.shared
            panel.setTarget(self)
            panel.setAction(#selector(customColorChanged(_:)))
            panel.showsAlpha = false
            if let hex = flow.manualMark?.background, hex.count == 7, hex.first == "#", let v = Int(hex.dropFirst(), radix: 16) {
                panel.color = NSColor(srgbRed: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
            }
            colorPanelCloseObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: panel, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.releaseColorPanel() }
            }
            panel.orderFront(nil)
        }
        func releaseColorPanel() {
            if let obs = colorPanelCloseObserver { NotificationCenter.default.removeObserver(obs) }
            (colorPanelCloseObserver, customColorFlowID) = (nil, nil)
            if let token = colorPanelToken {
                colorPanelToken = nil
                ColorPanelOwnership.shared.release(token)
            }
        }
        @objc private func customColorChanged(_ sender: NSColorPanel) {
            guard let id = customColorFlowID, let hex = MarkPalette.hex(from: sender.color),
                  model.collection.flow(id: id)?.manualMark?.background.uppercased() != hex else { return }
            appModel.flowAnnotations.markCustom(hex: hex, flowID: id)
        }
        private enum TrafficAction { case block, allow, throttle(NetworkPreset) }
        private func applyTrafficTool(_ f: Flow, kind: TrafficAction) {
            let tools = appModel.trafficTools, norm = HostPattern.normalizedUserPattern(f.host)
            func report(_ e: TrafficPolicyError) { AppPanel.alert(title: L("traffic.flowMenu.failedTitle"), message: TrafficPresentation.message(for: e), buttons: [L("common.close")]) }
            switch kind {
            case .block, .allow:
                let isAllow = if case .allow = kind { true } else { false }
                let existing = norm.flatMap { p in (isAllow ? tools.policy.allowEntries : tools.policy.blockEntries).first { $0.matcher == RuleMatcher(hostPattern: p) } }
                if let e = existing { tools.setEntryEnabled(e.id, enabled: true) }
                else {
                    let res = isAllow ? tools.addAllow(host: f.host, port: nil).map { _ in () }
                        : tools.addBlock(host: f.host, port: nil, scheme: nil, method: nil, pathPrefix: nil).map { _ in () }
                    if case .failure(let err) = res {
                        report(err)
                        return
                    }
                }
                if isAllow {
                    tools.setAllowEnabled(true)
                    openTrafficTools?(.allow)
                } else { tools.setBlockEnabled(true) }
            case .throttle(let preset):
                if let norm { tools.policy.conditions.hostRules.filter { $0.hostPattern == norm && $0.port == nil }.forEach { tools.removeHostCondition($0.id) } }
                if case .failure(let err) = tools.addHostCondition(host: f.host, port: nil, selection: .preset(preset)) { report(err) }
                else { tools.setConditionsEnabled(true) }
            }
        }
    }

    enum Column: String, CaseIterable {
        case dot, id, url, app, method, status, time, duration, request, response, ssl, comment
        static var defaultColumns: [Column] { allCases.filter { $0 != .comment } }
        private var spec: (w: CGFloat, min: CGFloat, titleW: Bool, num: Bool, key: String, l10n: Bool) {
            switch self {
            case .dot: (16, 16, false, false, "", false) case .id: (42, 36, false, true, "#", false)
            case .url: (360, 120, false, false, "URL", false) case .app: (112, 36, true, false, "sidebarView.apps", true)
            case .method: (66, 36, true, false, "quickFilterBar.method", true) case .status: (56, 36, true, false, "quickFilterBar.status", true)
            case .time: (100, 36, true, true, "flowTableView.time", true) case .duration: (66, 36, true, true, "flowTableView.duration", true)
            case .request: (66, 36, true, true, "common.request", true) case .response: (70, 36, true, true, "common.response", true)
            case .ssl: (30, 18, false, false, "SSL", false) case .comment: (160, 60, true, false, "traffic.column.comment", true)
            }
        }
        var width: CGFloat { spec.w }
        var minWidth: CGFloat { spec.min }
        var widthFollowsTitle: Bool { spec.titleW }
        var isNumeric: Bool { spec.num }
        var identifier: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier(rawValue) }
        var title: String { title(in: L10n.localizer) }
        func title(in localizer: Localizer) -> String { spec.l10n ? localizer.string(spec.key) : spec.key }
        func headerWidth(in localizer: Localizer) -> CGFloat { widthFollowsTitle ? TableHeaderMetrics.columnWidth(minimum: width, title: title(in: localizer)) : width }
        @MainActor func makeTableColumn() -> NSTableColumn {
            let col = NSTableColumn(identifier: identifier)
            (col.title, col.width, col.minWidth, col.resizingMask) = (title, headerWidth(in: L10n.localizer), minWidth, .userResizingMask)
            return col
        }
    }
}

@MainActor private struct FlowTableMetrics {
    let textFont, numberFont, badgeFont: NSFont
    let rowHeight, iconSize: CGFloat
    let generation: Int
    init(fontSize: Int, monospaced: Bool, generation: Int) {
        let size = CGFloat(fontSize)
        textFont = monospaced ? .monospacedSystemFont(ofSize: size, weight: .regular) : .systemFont(ofSize: size)
        numberFont = monospaced ? textFont : .monospacedDigitSystemFont(ofSize: size, weight: .regular)
        badgeFont = .monospacedSystemFont(ofSize: max(size - 1, 9), weight: .medium)
        let lh = ceil(textFont.ascender - textFont.descender + textFont.leading)
        (rowHeight, iconSize, self.generation) = (lh + 7, min(lh + 2, lh + 3), generation)
    }
}

private final class FlowTextCell: NSTableCellView {
    private var generation = -1
    private var iconWidth: NSLayoutConstraint?
    var markForeground: NSColor? { didSet { applyTextColor() } }
    override var backgroundStyle: NSView.BackgroundStyle { didSet { if backgroundStyle != oldValue { applyTextColor() } } }
    private func applyTextColor() { textField?.textColor = backgroundStyle == .emphasized ? .labelColor : markForeground ?? .labelColor }
    init(identifier: NSUserInterfaceItemIdentifier, hasImage: Bool) {
        super.init(frame: .zero)
        self.identifier = identifier
        let field = NSTextField(labelWithString: "")
        (field.usesSingleLineMode, field.maximumNumberOfLines, field.translatesAutoresizingMaskIntoConstraints) = (true, 1, false)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(field)
        textField = field
        var c = [field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2), field.centerYAnchor.constraint(equalTo: centerYAnchor)]
        if hasImage {
            let img = NSImageView()
            (img.imageScaling, img.translatesAutoresizingMaskIntoConstraints) = (.scaleProportionallyUpOrDown, false)
            addSubview(img)
            imageView = img
            let size = img.widthAnchor.constraint(equalToConstant: 16)
            iconWidth = size
            c += [img.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2), img.centerYAnchor.constraint(equalTo: centerYAnchor),
                  size, img.heightAnchor.constraint(equalTo: img.widthAnchor), field.leadingAnchor.constraint(equalTo: img.trailingAnchor, constant: 5)]
        } else { c.append(field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2)) }
        NSLayoutConstraint.activate(c)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    func style(font: NSFont, lineBreakMode: NSLineBreakMode, metrics: FlowTableMetrics) {
        guard generation != metrics.generation || textField?.lineBreakMode != lineBreakMode else { return }
        generation = metrics.generation
        if let field = textField { (field.font, field.lineBreakMode) = (font, lineBreakMode) }
        iconWidth?.constant = metrics.iconSize
    }
}

private final class FlowBadgeCell: NSTableCellView {
    private var text = "", textColor: NSColor = .labelColor, fillColor: NSColor = .clear, font: NSFont = .systemFont(ofSize: NSFont.smallSystemFontSize)
    override var backgroundStyle: NSView.BackgroundStyle { didSet { if backgroundStyle != oldValue { needsDisplay = true } } }
    convenience init(identifier: NSUserInterfaceItemIdentifier) {
        self.init(frame: .zero)
        self.identifier = identifier
    }
    func configure(text: String, tone: BadgeTone, font: NSFont) {
        let tc = Palette.text(for: tone), fc = Palette.badgeFill(for: tone)
        guard text != self.text || tc != textColor || fc != fillColor || font != self.font else { return }
        (self.text, textColor, fillColor, self.font) = (text, tc, fc, font)
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        guard !text.isEmpty else { return }
        let emph = backgroundStyle == .emphasized
        let label = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: emph ? NSColor.alternateSelectedControlTextColor : textColor])
        let sz = label.size(), h = ceil(sz.height) + 2, w = min(ceil(sz.width) + 12, bounds.width - 4)
        let badge = NSRect(x: 2, y: floor(bounds.midY - h / 2), width: w, height: h)
        (emph ? NSColor.alternateSelectedControlTextColor.withAlphaComponent(0.2) : fillColor).setFill()
        NSBezierPath(roundedRect: badge, xRadius: 4, yRadius: 4).fill()
        label.draw(with: NSRect(x: badge.minX + 6, y: badge.minY + 1, width: badge.width - 12, height: ceil(sz.height)), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}

private final class FlowSymbolCell: NSTableCellView {
    private static var images: [String: NSImage] = [:]
    init(identifier: NSUserInterfaceItemIdentifier, pointSize: CGFloat?) {
        super.init(frame: .zero)
        self.identifier = identifier
        let img = NSImageView()
        (img.translatesAutoresizingMaskIntoConstraints, img.symbolConfiguration) = (false, pointSize.map { .init(pointSize: $0, weight: .regular) } ?? .init(scale: .small))
        addSubview(img)
        imageView = img
        NSLayoutConstraint.activate([img.centerXAnchor.constraint(equalTo: centerXAnchor), img.centerYAnchor.constraint(equalTo: centerYAnchor)])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    func show(symbol: String?, tint: NSColor, a11y: String?) {
        imageView?.image = symbol.flatMap { name in
            if let cached = Self.images[name] { return cached }
            let created = NSImage(systemSymbolName: name, accessibilityDescription: a11y)
            Self.images[name] = created
            return created
        }
        imageView?.contentTintColor = tint
    }
}

final class MarkedRowView: NSTableRowView {
    static let identifier = NSUserInterfaceItemIdentifier("MarkedRowView")
    var markFill: NSColor? { didSet { if markFill != oldValue { needsDisplay = true } } }
    var isPaused = false { didSet { if isPaused != oldValue { needsDisplay = true } } }
    convenience init(reusable: Bool) {
        self.init(frame: .zero)
        if reusable { identifier = Self.identifier }
    }
    func apply(_ flow: Flow?, isPaused: Bool = false) {
        (markFill, self.isPaused, toolTip) = (flow?.displayMark.map { MarkPalette.rowBackground(for: $0) }, isPaused, flow.flatMap { FlowAnnotationPresentation.tooltip(for: $0) })
    }
    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        if let fill = isPaused ? ShellStyle.nsColor(.paused) : markFill {
            fill.setFill()
            dirtyRect.fill(using: .sourceOver)
        }
    }
}

struct MainWindow: View {
    let appModel: AppModel
    @Bindable var flowList: FlowListModel
    @Environment(\.openSettings) private var openSettings
    @FocusState private var isSidebarFilterFocused: Bool
    @FocusState private var isToolbarSearchFocused: Bool
    @State private var detailsRunID: UUID?
    @State private var monitor = ResourceMonitor()

    var body: some View {
        let shell = appModel.shell
        HStack(spacing: 0) {
            iconRail(shell)
            if shell.page == .compose { ComposePage(appModel: appModel, flowList: flowList) }
            else {
                if shell.inspector.sourceBarVisible {
                    SourceBarView(appModel: appModel, flowList: flowList, searchFocus: $isSidebarFilterFocused).frame(width: ShellStyle.sourceBarWidth).background(ShellStyle.color(.sidebar))
                    Divider()
                }
                trafficPage
            }
        }
        .frame(minWidth: 1040, minHeight: 520)
        .toolbar {
            ToolbarItem(placement: .principal) { proxyStatus }
            ToolbarItemGroup(placement: .primaryAction) {
                Button(L("rules.toolbar.title"), systemImage: "list.bullet.rectangle.portrait") { appModel.shell.showRules() }.help(L("rules.toolbar.help"))
                let count = appModel.breakpointQueue.pendingCount, label = count > 0 ? Lf("breakpoints.toolbar.pending", count) : L("breakpoints.toolbar.title")
                Button {
                    if let first = appModel.breakpointQueue.pausedFlowIDs.first { flowList.selectedID = first }
                    appModel.shell.focusRequestDetails()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: count > 0 ? "pause.circle.fill" : "pause.circle")
                        if count > 0 {
                            Text(verbatim: "\(count)").font(.caption.monospacedDigit().weight(.semibold)).padding(.horizontal, 5)
                                .foregroundStyle(Palette.textColor(for: .pending)).background(Capsule().fill(Palette.badgeFillColor(for: .pending)))
                        }
                    }
                }.labeled(label, help: count > 0 ? label : L("breakpoints.toolbar.help"))
            }
        }
        .onChange(of: appModel.breakpointQueue.pausedFlowIDs, initial: true) {
            flowList.pausedFlowIDs = appModel.breakpointQueue.pausedFlowIDs
            appModel.breakpointQueue.selectFlow(flowList.selectedID)
        }
        .onChange(of: flowList.selectedID) { appModel.breakpointQueue.selectFlow(flowList.selectedID) }
        .focusedSceneValue(\.mainWindowCommands, MainWindowCommandTarget(flowList: flowList, exportHAR: exportHAR, copyCurl: copyCurl, focusSidebarFilter: focusSidebarFilter))
        .alert(L("breakpoints.clear.title"), isPresented: bindPresent({ flowList.clearConfirmation.pausedTicketCount != nil })) {
            Button(L("breakpoints.clear.confirm"), role: .destructive) { Task { await flowList.clearConfirmation.confirm() } }
            Button(L("common.cancel"), role: .cancel) { flowList.clearConfirmation.dismiss() }
        } message: { Text(Lf("breakpoints.clear.message", flowList.clearConfirmation.pausedTicketCount ?? 0)) }
        .alert(L("mainWindow.systemProxyQuestion"), isPresented: Bindable(appModel).isConfirmingSystemProxy) {
            Button(L("mainWindow.installCertificate")) {
                appModel.confirmSystemProxy(.installCertificate)
                openSettings()
            }
            Button(L("mainWindow.enableAnyway")) { appModel.confirmSystemProxy(.enableAnyway) }
            Button(L("common.cancel"), role: .cancel) { appModel.confirmSystemProxy(.cancel) }
        } message: { Text(L("mainWindow.trustWarning")) }
        .sheet(item: Bindable(appModel).pendingRepeat) { RepeatSheet(model: $0.model) }
    }
    private func iconRail(_ shell: MainShellModel) -> some View {
        func btn(_ symbol: String, _ label: String, _ help: String, _ selected: Bool, action: @escaping () -> Void) -> some View {
            Button(action: action) {
                Image(systemName: symbol).font(.system(size: 16)).foregroundStyle(selected ? ShellStyle.color(.accent) : ShellStyle.color(.textSecondary))
                    .frame(width: 32, height: 32).background(RoundedRectangle(cornerRadius: ShellStyle.cornerRadius).fill(selected ? ShellStyle.color(.accentSoft) : .clear))
                    .contentShape(RoundedRectangle(cornerRadius: ShellStyle.cornerRadius))
            }.buttonStyle(.plain).labeled(label, help: help).accessibilityAddTraits(selected ? .isSelected : [])
        }
        return VStack(spacing: 4) {
            ForEach(ShellPage.allCases) { p in btn(p.icon, L(p.titleKey), L(p == .traffic ? "shell.rail.help.traffic" : "shell.rail.help.compose"), shell.page == p) { shell.page = p } }
            Spacer(minLength: 0)
            btn("gearshape", L("shell.rail.settings"), L("shell.rail.settings"), false) { openSettings() }
        }.padding(.vertical, 8).frame(width: ShellStyle.railWidth).frame(maxHeight: .infinity)
            .background(ShellStyle.color(.sidebar)).hairline(.trailing).accessibilityElement(children: .contain).accessibilityLabel(L("shell.rail.label"))
    }
    private var proxyStatus: some View {
        let port = appModel.listeningPort, isPaused = port != nil && !appModel.isRecording
        let dot = port == nil ? (appModel.isStarting ? Palette.neutralColor : appModel.isRetryingPortBind ? Palette.pendingColor : Palette.failureColor)
            : (isPaused ? Palette.neutralColor : Palette.successColor)
        return HStack(spacing: 6) {
            Circle().fill(dot).frame(width: 8, height: 8)
            if let port, !isPaused {
                let text = Lf("mainToolbar.listening", AppInfo.name, "\(appModel.listenHost):\(port)")
                Text(text).help(text)
            } else {
                Text(AppInfo.name).fontWeight(.semibold)
                Text("·").foregroundStyle(.tertiary)
                if port != nil { Text(L("mainToolbar.recordingPaused")) }
                else if appModel.isStarting { Text(L("mainToolbar.starting")).foregroundStyle(.secondary) }
                else {
                    let reason = appModel.portError ?? L("mainToolbar.proxyStopped")
                    Text(reason).truncationMode(.tail).help(reason)
                }
            }
        }.font(.callout).lineLimit(1).foregroundStyle(isPaused ? .secondary : .primary).padding(.horizontal, 12).frame(minWidth: 240, maxWidth: 420)
    }
    private var trafficPage: some View {
        VStack(spacing: 0) {
            if let msg = appModel.lastError { dismissibleBanner(symbol: "exclamationmark.triangle.fill", tint: .yellow, background: .yellow.opacity(0.15), message: msg, dismiss: appModel.dismissError) }
            if let msg = appModel.lastNotice { dismissibleBanner(symbol: "info.circle.fill", tint: .blue, message: msg, dismiss: appModel.dismissNotice) }
            if !appModel.isCATrusted {
                appBanner(symbol: "lock.trianglebadge.exclamationmark", tint: .orange) {
                    Text(Lf("mainWindow.certificateRequired", AppInfo.name)).frame(maxWidth: .infinity, alignment: .leading)
                    Button(L("mainWindow.installCertificate")) {
                        appModel.prepareCertificateSettings()
                        openSettings()
                    }
                }
            }
            if appModel.showsRulesUpgradeBanner {
                appBanner(symbol: "arrow.triangle.2.circlepath", tint: .accentColor) {
                    Text(L("rules.upgrade.banner")).frame(maxWidth: .infinity, alignment: .leading)
                    Button(L("rules.upgrade.banner.open")) { appModel.shell.showRules() }
                    Button(L("rules.upgrade.banner.dismiss"), systemImage: "xmark", action: appModel.dismissRulesUpgradeBanner).labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
            executeRunBanner
            TrafficTabAndToolbar(appModel: appModel, flowList: flowList, exportHAR: exportHAR, searchFocus: $isToolbarSearchFocused)
            InspectorSplit(shell: appModel.shell, layout: appModel.settings.preferences.contentLayout) {
                FlowTableView(model: flowList, appModel: appModel, revision: flowList.revision, style: FlowTableStyle(appModel.settings.preferences),
                              selectedID: $flowList.selectedID, onDoubleClick: { _ in appModel.shell.focusRequestDetails() })
            } trailing: { InspectorPane(appModel: appModel, flowList: flowList) }
            statusBar
        }.frame(minWidth: 820)
    }
    @ViewBuilder private var executeRunBanner: some View {
        let runner = appModel.executeRunner
        if let banner = ExecuteRunBanner.of(phase: runner.phase, canUndo: runner.canUndoLastRun, dismissedRunID: appModel.shell.dismissedExecuteRunID) {
            let symbol = switch banner.state { case .running: "play.circle.fill" case .finished: "checkmark.circle.fill" case .cancelled: "stop.circle.fill" }
            let currentID: UUID? = switch banner.state { case .running: nil case .finished(let id, _, _), .cancelled(let id, _, _): id }
            appBanner(symbol: symbol, tint: ShellStyle.color(.accent), background: ShellStyle.color(.accentSoft)) {
                Text(banner.text()).frame(maxWidth: .infinity, alignment: .leading).accessibilityAddTraits(.updatesFrequently)
                if case .running = banner.state { Button(L("execute.runBanner.stop")) { runner.cancel() } }
                else {
                    if banner.canUndo { Button(L("execute.runBanner.undo")) { runner.undoLastRun() } }
                    if banner.canShowDetails { Button(L("execute.runBanner.details")) { detailsRunID = currentID } }
                    Button(L("execute.runBanner.dismiss"), systemImage: "xmark") { if let currentID { appModel.shell.dismissedExecuteRunID = currentID } }.labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
            .accessibilityElement(children: .contain)
            .sheet(isPresented: bindPresent({ if case .finished(let s) = runner.phase { detailsRunID == s.runID } else { false } }, dismiss: { detailsRunID = nil })) {
                if case .finished(let summary) = runner.phase {
                    let names = Dictionary(appModel.rulesEditor.rules.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
                    linesReportSheet(title: L("execute.summary.title"), lines: ExecuteSummaryPresentation.lines(summary) { names[$0] },
                                     closeTitle: L("execute.runBanner.dismiss"), width: nil, maxScrollHeight: nil, secondaryLines: false, cancelShortcut: true) { detailsRunID = nil }
                        .frame(minWidth: 420, minHeight: 300)
                }
            }
        }
    }
    private var statusBar: some View {
        let selectedCount = (flowList.selectedID.flatMap { flowList.visible.index(ofID: $0) } != nil) ? 1 : 0
        return HStack(spacing: 12) {
            HStack(spacing: 8) {
                ForEach(appModel.trafficTools.badges) { badge in
                    let label = Text(badge.title).font(.caption.weight(.medium)).lineLimit(1).padding(.horizontal, 6).padding(.vertical, 2)
                        .foregroundStyle(Palette.pendingColor).background(Capsule().fill(Palette.pendingColor.opacity(0.15)))
                    if let tab = badge.tab {
                        Button {
                            appModel.prepareTrafficControl(tab)
                            openSettings()
                        } label: { label }.buttonStyle(.plain).help(badge.help + "\n" + L("traffic.status.openHint"))
                    } else { label.help(badge.help) }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 10) {
                Text(Lf("statusBar.count", flowList.visible.count))
                if selectedCount > 0 { Text(Lf("statusBar.selected", selectedCount)) }
            }.monospacedDigit().fixedSize()
            HStack(spacing: 10) {
                if appModel.settings.preferences.showResourceUsage {
                    Text("· \(Formatting.size(monitor.residentBytes)) ↑ \(Formatting.rate(monitor.rate.up)) ↓ \(Formatting.rate(monitor.rate.down))")
                        .monospacedDigit().fixedSize().help(L("statusBar.resourceUsageHelp")).task { await monitor.run { appModel.trafficTotals() } }
                }
                systemProxyToggle(appModel, showStatusDot: true)
            }.frame(maxWidth: .infinity, alignment: .trailing)
        }.font(.system(size: 11)).foregroundStyle(ShellStyle.color(.textSecondary)).lineLimit(1)
            .padding(.horizontal, 10).frame(height: 24).background(ShellStyle.color(.toolbar)).hairline(.top)
    }
    private func focusSidebarFilter() {
        appModel.shell.setSourceBarVisible(true)
        Task { @MainActor in
            await Task.yield()
            isSidebarFilterFocused = true
        }
    }
    private func copyCurl() {
        guard let flow = flowList.selectedFlow, flow.method != "CONNECT" else { return }
        let p = appModel.settings.preferences, port = appModel.listeningPort ?? appModel.settings.port
        copyToPasteboard(CurlExporter.command(for: flow, options: CurlOptions(proxy: p.copyAddsProxy ? "http://\(appModel.listenHost):\(port)" : nil, preserveOriginalHeaders: p.copyPreservesOriginalHeaders)))
    }
    private func exportHAR() {
        appModel.dismissNotice()
        let flows = flowList.visible, store = appModel.store, hiddenCount = flowList.filter.includeHidden ? 0 : flowList.hiddenCount
        guard !flows.isEmpty, let url = AppPanel.saveModal(types: [UTType(filenameExtension: "har") ?? .json], name: "\(AppInfo.name)-\(formatDate(.now, format: "yyyyMMdd-HHmmss", posix: true)).har") else { return }
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    let data = try HARExporter.export(flows, creatorName: AppInfo.name, creatorVersion: AppInfo.version,
                                                      webSocketSummaryForFlow: { flow in store.webSocketToken(flowID: flow.id).flatMap { store.webSocketHARSummary(token: $0) } }) { body, enc in
                        let d = BodyDecoder.decode(body, contentEncoding: enc)
                        return d.error == nil && d.encoding != nil ? d.data : nil
                    }
                    try data.write(to: url, options: .atomic)
                }.value
                if hiddenCount > 0 { appModel.showNotice(Lf("mainWindow.exportExcludedHidden", hiddenCount)) }
            } catch { appModel.showError(Lf("mainWindow.exportHARFailed", error.localizedDescription)) }
        }
    }
}

@MainActor private func systemProxyToggle(_ appModel: AppModel, showStatusDot: Bool = false) -> some View {
    let isOn = appModel.isSystemProxyEnabled
    let toggle = Toggle(L("trafficToolbar.systemProxy"), isOn: bind({ isOn }, { appModel.requestSystemProxy($0) }))
        .toggleStyle(CapsuleSwitchStyle()).labelsHidden().accessibilityLabel(L("trafficToolbar.systemProxy"))
    return HStack(spacing: 6) {
        if showStatusDot {
            Button { appModel.requestSystemProxy(!isOn) } label: {
                HStack(spacing: 6) {
                    Circle().fill(isOn ? ShellStyle.color(.success) : ShellStyle.color(.textSecondary)).frame(width: 6, height: 6)
                    Text(L(isOn ? "statusBar.proxyTakenOver" : "statusBar.proxyNotTakenOver"))
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityHidden(true)
            toggle
        } else {
            toggle
            Text(L("trafficToolbar.systemProxy")).font(.system(size: 12)).foregroundStyle(ShellStyle.color(.textSecondary)).lineLimit(1).fixedSize()
        }
    }.disabled(appModel.listeningPort == nil && !isOn).fixedSize().help(L(isOn ? "statusBar.restoreProxyHelp" : "statusBar.enableProxyHelp"))
}

private struct SourceBarView: View {
    private struct Row: Identifiable {
        enum Icon { case symbol(String), app(String) }
        enum MenuKind { case app(String), host(String) }
        let id: SourceBarItem
        var parent: SourceBarItem? = nil, depth = 0
        let title: String
        let icon: Icon
        var count: Int? = nil, canExpand = false, isEnabled = true
        var menu: MenuKind? = nil
    }
    private struct UIState {
        var selection: SourceBarItem?
        var expanded: Set<SourceBarItem> = [.pinned]
        var searchText = ""
    }
    let appModel: AppModel
    let flowList: FlowListModel
    var searchFocus: FocusState<Bool>.Binding
    @State private var ui = UIState()
    @FocusState private var isSourceBarFocused: Bool

    var body: some View {
        let rows = buildRows()
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    Text(L("sourceBar.title")).font(.system(size: 12, weight: .semibold)).foregroundStyle(ShellStyle.color(.textSecondary))
                        .padding(.top, 10).padding(.bottom, 4).padding(.horizontal, 6).accessibilityAddTraits(.isHeader)
                    ForEach(rows) { rowView($0) }
                }.padding(.horizontal, 6).padding(.bottom, 10)
            }
            .focusable().focusEffectDisabled().focused($isSourceBarFocused)
            .onMoveCommand { dir in
                let d: SidebarNavigation.Direction? = switch dir { case .up: .up case .down: .down case .left: .left case .right: .right @unknown default: nil }
                if let d { navigate(d, rows) }
            }
            .onKeyPress(keys: [.return, .space]) { _ in
                navigate(.activate, rows)
                return .handled
            }
            .onChange(of: selectedItem) { _, item in proxy.scrollTo(item) }
        }.safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider()
                TextField(L("appCommands.filter"), text: $ui.searchText, prompt: Text(L("sidebarView.filterShortcut")))
                    .focused(searchFocus).textFieldStyle(.roundedBorder).controlSize(.small).padding(.horizontal, 10).padding(.vertical, 7)
            }
        }
    }
    private func buildRows() -> [Row] {
        let tally = flowList.sourceTally, p = appModel.settings.preferences
        func hostRow(_ id: SourceBarItem, parent: SourceBarItem, depth: Int = 1, _ host: String, count: Int, enabled: Bool = true) -> Row {
            Row(id: id, parent: parent, depth: depth, title: host, icon: .symbol("globe"), count: count, isEnabled: enabled, menu: .host(host))
        }
        var rows: [Row] = [
            Row(id: .all, title: L("sourceBar.all"), icon: .symbol("tray.full"), count: tally.allCount),
            Row(id: .pinned, title: L("sidebarView.pinned"), icon: .symbol("pin"), canExpand: true),
        ]
        if ui.expanded.contains(.pinned) {
            rows += p.pinnedApps.filter(matches).map { n in
                let c = flowList.appGroups.first { $0.name == n }?.count ?? 0
                return Row(id: .pinnedApp(n), parent: .pinned, depth: 1, title: SourceBarItem.appDisplayName(n), icon: .app(n), count: c, isEnabled: c > 0, menu: .app(n))
            }
            rows += p.pinnedHosts.filter(matches).map { h in
                let c = flowList.hostGroups.first { $0.name == h }?.count ?? 0
                return hostRow(.pinnedHost(h), parent: .pinned, h, count: c, enabled: c > 0)
            }
        }
        rows.append(Row(id: .apps, title: L("sidebarView.apps"), icon: .symbol("square.grid.2x2"), count: flowList.appGroups.count, canExpand: true))
        if ui.expanded.contains(.apps) {
            for app in flowList.appGroups where matches(app.name) {
                let item = SourceBarItem.app(app.name)
                rows.append(Row(id: item, parent: .apps, depth: 1, title: SourceBarItem.appDisplayName(app.name), icon: .app(app.name), count: app.count, canExpand: true, menu: .app(app.name)))
                if ui.expanded.contains(item) { rows += flowList.hostGroups(ofApp: app.name).map { hostRow(.appHost(app: app.name, host: $0.name), parent: item, depth: 2, $0.name, count: $0.count) } }
            }
        }
        rows.append(Row(id: .hosts, title: L("sidebarView.domains"), icon: .symbol("globe"), count: flowList.hostGroups.count, canExpand: true))
        if ui.expanded.contains(.hosts) { rows += flowList.hostGroups.filter { matches($0.name) }.map { hostRow(.host($0.name), parent: .hosts, $0.name, count: $0.count) } }
        rows += [
            Row(id: .marked, title: L("sourceBar.marked"), icon: .symbol("flag"), count: tally.markedCount),
            Row(id: .hidden, title: L("sourceBar.hidden"), icon: .symbol("eye.slash"), count: tally.hiddenCount),
            Row(id: .undecrypted, title: L("sourceBar.undecrypted"), icon: .symbol("lock.open"), count: tally.undecryptedCount, canExpand: true),
        ]
        if ui.expanded.contains(.undecrypted) { rows += tally.undecryptedHosts.filter { matches($0.name) }.map { hostRow(.undecryptedHost($0.name), parent: .undecrypted, $0.name, count: $0.count) } }
        return rows
    }
    private func rowView(_ row: Row) -> some View {
        let isSelected = selectedItem == row.id, isExpanded = ui.expanded.contains(row.id)
        return HStack(spacing: 2) {
            if row.canExpand {
                Button { if ui.expanded.contains(row.id) { ui.expanded.remove(row.id) } else { ui.expanded.insert(row.id) } } label: {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right").font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(ShellStyle.color(.textSecondary)).frame(width: 14, height: ShellStyle.rowHeight).contentShape(Rectangle())
                }.buttonStyle(.plain).focusable(false).accessibilityLabel(row.title)
            } else { Color.clear.frame(width: 14, height: 1) }
            Button {
                select(row.id)
                isSourceBarFocused = true
            } label: {
                HStack(spacing: 5) {
                    switch row.icon {
                    case .symbol(let name): Image(systemName: name).frame(width: 16).foregroundStyle(ShellStyle.color(.textSecondary))
                    case .app(let name): Image(nsImage: AppIconCache.shared.icon(forExecutable: flowList.executablePath(ofApp: name))).resizable().frame(width: 16, height: 16)
                    }
                    Text(row.title).lineLimit(1)
                    Spacer(minLength: 4)
                    if let count = row.count { Text(count, format: .number).monospacedDigit().foregroundStyle(ShellStyle.color(.textSecondary)) }
                }.font(.system(size: 12, weight: isSelected ? .medium : .regular)).foregroundStyle(ShellStyle.color(.textPrimary))
                    .padding(.horizontal, 6).frame(minHeight: ShellStyle.rowHeight).contentShape(Rectangle())
                    .background(isSelected ? ShellStyle.color(.selection) : .clear, in: RoundedRectangle(cornerRadius: ShellStyle.cornerRadius))
            }
            .buttonStyle(.plain).focusable(false).disabled(!row.isEnabled)
            .labeled(row.count.map { Lf("sourceBar.count.accessibility", row.title, $0) } ?? row.title, help: row.title)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }.padding(.leading, CGFloat(row.depth) * 14).id(row.id).contextMenu {
            if let menu = row.menu {
                switch menu {
                case .app(let name):
                    let pinned = appModel.settings.preferences.isPinned(app: name)
                    Button(L(pinned ? "sidebarView.unpin" : "sidebarView.pin")) { appModel.settings.preferences.setPinned(!pinned, app: name) }
                case .host(let host):
                    let pinned = appModel.settings.preferences.isPinned(host: host), excluded = appModel.settings.decryption.hasActiveExactExclusion(for: host)
                    Button(L(pinned ? "sidebarView.unpin" : "sidebarView.pin")) { appModel.settings.preferences.setPinned(!pinned, host: host) }
                    Button(L(excluded ? "sidebarView.enableHostDecryption" : "sidebarView.disableHostDecryption")) { appModel.setDecryption(excluded: !excluded, for: host) }
                }
            }
        }
    }
    private var selectedItem: SourceBarItem {
        let f = flowList.filter
        return ui.selection.flatMap { $0.scope == f.scope && $0.source == f.source ? $0 : nil } ?? SourceBarItem.item(for: f)
    }
    private func select(_ item: SourceBarItem) {
        ui.selection = item
        var f = flowList.filter
        item.apply(to: &f)
        flowList.filter = f
    }
    private func navigate(_ direction: SidebarNavigation.Direction, _ rows: [Row]) {
        let navRows = rows.map { SidebarNavigationRow(id: $0.id, parent: $0.parent, canExpand: $0.canExpand, isExpanded: ui.expanded.contains($0.id), isEnabled: $0.isEnabled) }
        guard let action = SidebarNavigation.action(direction, selected: selectedItem, rows: navRows) else { return }
        switch action {
        case .select(let item): select(item)
        case .expand(let item, let on): if on { ui.expanded.insert(item) } else { ui.expanded.remove(item) }
        }
    }
    private func matches(_ name: String) -> Bool {
        let needle = ui.searchText.trimmingCharacters(in: .whitespaces)
        return needle.isEmpty || name.localizedCaseInsensitiveContains(needle) || SourceBarItem.appDisplayName(name).localizedCaseInsensitiveContains(needle)
    }
}

private struct TrafficTabAndToolbar: View {
    private enum TrafficTab: Int, Identifiable {
        case all
        var id: Self { self }
    }
    private static let chipGroups: [[QuickFilterChip]] = [[.all, .http, .https, .websocket], [.json, .form, .xml, .javascript, .css, .graphql, .document, .media, .other]]
    private static let methods = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]
    private static let statusClasses: [StatusClass] = [.success, .redirect, .clientError, .serverError, .failed]
    let appModel: AppModel
    @Bindable var flowList: FlowListModel
    let exportHAR: () -> Void
    var searchFocus: FocusState<Bool>.Binding
    @State private var isFilterOpen = false
    @State private var isEditingComment = false

    var body: some View {
        let isRec = appModel.isRecording, recLabel = L(isRec ? "appCommands.pauseRecording" : "mainToolbar.resumeRecording")
        VStack(spacing: 0) {
            ShellTabStrip(tabs: [TrafficTab.all], selection: .constant(.all), title: { _ in L("trafficTab.all") }, icon: { _ in nil },
                          trailing: AnyView(squareBtn("sidebar.right", label: L(InspectorTabStripPolicy.toggleLabelKey(isCollapsed: appModel.shell.inspector.isCollapsed))) { appModel.shell.toggleCollapsed() }))
            HStack(spacing: 8) {
                squareBtn(isRec ? "pause.fill" : "record.circle", label: recLabel, help: isRec ? L("mainToolbar.pauseHelp") : recLabel,
                          tint: ShellStyle.color(isRec ? .textPrimary : .failure)) { appModel.setRecording(!isRec) }
                Button { isFilterOpen.toggle() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "line.3.horizontal.decrease")
                        Text(L("trafficToolbar.filter"))
                        if activeFilterCount > 0 { Text("\(activeFilterCount)").monospacedDigit().foregroundStyle(Color.accentColor) }
                        Image(systemName: "chevron.down").imageScale(.small)
                    }.foregroundStyle(activeFilterCount > 0 ? Color.accentColor : ShellStyle.color(.textPrimary))
                }
                .buttonStyle(OutlineButtonStyle()).accessibilityLabel(L("trafficToolbar.filter")).accessibilityValue(activeFilterCount > 0 ? "\(activeFilterCount)" : "")
                .popover(isPresented: $isFilterOpen, arrowEdge: .bottom) { filterPopover }
                if let title = QuickFilter.ruleMatchesTitle(flowList.filter) {
                    Button { flowList.clearRuleMatches() } label: {
                        HStack(spacing: 4) {
                            Text(title)
                            Image(systemName: "xmark.circle.fill")
                        }.padding(.horizontal, 7).padding(.vertical, 2).background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 5)).contentShape(Rectangle())
                    }.buttonStyle(.plain).labeled(L("quickFilterBar.clearRuleMatches"))
                }
                Spacer(minLength: 8)
                systemProxyToggle(appModel)
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass").imageScale(.small).foregroundStyle(ShellStyle.color(.textSecondary)).accessibilityHidden(true)
                    TextField(L("trafficToolbar.search"), text: $flowList.filter.text, prompt: Text(L("trafficToolbar.search")))
                        .textFieldStyle(.plain).font(.system(size: 12)).focused(searchFocus).accessibilityLabel(L("trafficToolbar.search"))
                }.borderedBox(height: ShellStyle.iconButtonSide, hPad: 6).frame(width: 200)
                iconMenu("trash", label: L("trafficToolbar.clear"), help: L("mainToolbar.clearHelp")) { Button(L("trafficToolbar.clearAll")) { flowList.requestClear() } }
                iconMenu("ellipsis", label: L("trafficToolbar.more")) {
                    Toggle(L("appCommands.autoSelectLatest"), isOn: $flowList.autoSelectsLatest)
                    Button(L("appCommands.exportHAR"), action: exportHAR)
                    Divider()
                    choicePicker(L("appCommands.detailLayout"),
                                 selection: bind({ appModel.settings.preferences.contentLayout }, { appModel.settings.preferences.contentLayout = $0 }),
                                 options: [(.vertical, L("appCommands.verticalLayout")), (.horizontal, L("appCommands.horizontalLayout"))]).pickerStyle(.inline)
                    Toggle(L("trafficToolbar.showComments"), isOn: bind({ appModel.settings.preferences.showCommentColumn }, { appModel.settings.preferences.showCommentColumn = $0 }))
                }
            }
            .padding(.horizontal, 10).frame(height: 36).background(ShellStyle.color(.toolbar)).hairline(.bottom)
            .background { Button("") { searchFocus.wrappedValue = true }.keyboardShortcut("f", modifiers: .command).opacity(0).accessibilityHidden(true).allowsHitTesting(false) }
        }
    }
    private var filterPopover: some View {
        let sel = flowList.quickFilterSelection, active = QuickFilter.moreFilterCount(flowList.filter)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Self.chipGroups.indices, id: \.self) { idx in
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 60), spacing: 2, alignment: .leading)], spacing: 2) {
                            ForEach(Self.chipGroups[idx], id: \.self) { chip in
                                let isOn = sel.contains(chip)
                                Button { flowList.toggleQuickFilter(chip) } label: {
                                    Text(chip.title).foregroundStyle(isOn ? Color(nsColor: .windowBackgroundColor) : .primary)
                                        .padding(.horizontal, 7).padding(.vertical, 2).background(isOn ? Color.primary : .clear, in: RoundedRectangle(cornerRadius: 5)).contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                }
                Menu {
                    Section(L("quickFilterBar.method")) { ForEach(Self.methods, id: \.self) { Toggle($0, isOn: bindMember($0, in: $flowList.filter.methods)) } }
                    Section(L("quickFilterBar.status")) { ForEach(Self.statusClasses, id: \.self) { Toggle($0.title(), isOn: bindMember($0, in: $flowList.filter.statusClasses)) } }
                    Section(L("quickFilterBar.annotations")) {
                        Toggle(L("quickFilterBar.hasMark"), isOn: $flowList.filter.hasMark)
                        Toggle(L("quickFilterBar.rulesModified"), isOn: $flowList.filter.rulesModified)
                        Button(L("quickFilterBar.commentContains")) { isEditingComment = true }
                    }
                    if active > 0 {
                        Divider()
                        if !flowList.filter.methods.isEmpty || !flowList.filter.statusClasses.isEmpty {
                            Button(L("quickFilterBar.clearMethodStatus")) { (flowList.filter.methods, flowList.filter.statusClasses) = ([], []) }
                        }
                        if flowList.filter.hasMark || flowList.filter.rulesModified || !flowList.filter.commentContains.isEmpty {
                            Button(L("quickFilterBar.clearAnnotations")) { QuickFilter.clearAnnotationFilters(&flowList.filter) }
                        }
                    }
                } label: { Label(active > 0 ? Formatting.moreFilters(active) : L("quickFilterBar.moreFilters"), systemImage: active > 0 ? "line.3.horizontal.decrease.circle.fill" : "ellipsis") }
                    .labelStyle(.iconOnly).iconMenuStyle().help(L("quickFilterBar.moreFiltersHelp"))
                    .popover(isPresented: $isEditingComment) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(L("quickFilterBar.commentPopoverTitle"))
                            TextField("", text: $flowList.filter.commentContains).accessibilityLabel(L("quickFilterBar.commentPopoverTitle"))
                                .textFieldStyle(.roundedBorder).frame(width: 220).onSubmit { isEditingComment = false }
                        }.padding(12)
                    }
            }.font(.callout)
            Divider()
            Toggle(L("trafficToolbar.filter.showHidden"), isOn: $flowList.filter.includeHidden)
        }.padding(12).frame(width: 380)
    }
    private var activeFilterCount: Int {
        let f = flowList.filter
        return [!f.methods.isEmpty, !f.statusClasses.isEmpty, !f.contentKinds.isEmpty, !f.protocols.isEmpty,
                f.hasMark, f.rulesModified, !f.commentContains.trimmingCharacters(in: .whitespaces).isEmpty, f.includeHidden, f.ids != nil].filter { $0 }.count
    }
}

private struct InspectorSplit<Leading: View, Trailing: View>: View {
    private struct UIState { var cursorPushed = false, hovering = false, dragging = false }
    let shell: MainShellModel
    let layout: ContentLayout
    @ViewBuilder let leading: Leading
    @ViewBuilder let trailing: Trailing
    @GestureState private var dragOffset: CGFloat = 0
    @State private var ui = UIState()

    var body: some View {
        if shell.inspector.isCollapsed { leading }
        else if layout == .vertical {
            VSplitView {
                leading.frame(minHeight: 120)
                trailing.frame(minHeight: 200)
            }
        } else {
            GeometryReader { geo in
                HStack(spacing: 0) {
                    leading.frame(maxWidth: .infinity)
                    Rectangle().fill(ShellStyle.color(.separator)).frame(width: 1).padding(.horizontal, 2).contentShape(Rectangle())
                        .onHover {
                            ui.hovering = $0
                            setCursor($0 || ui.dragging)
                        }
                        .onDisappear {
                            (ui.dragging, ui.hovering) = (false, false)
                            setCursor(false)
                        }
                        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .updating($dragOffset) { v, s, _ in s = v.translation.width }
                            .onChanged { _ in
                                ui.dragging = true
                                setCursor(true)
                            }
                            .onEnded { v in
                                ui.dragging = false
                                setCursor(ui.hovering)
                                shell.setWidth(Double(clampedWidth(total: geo.size.width, offset: v.translation.width)))
                            })
                        .accessibilityHidden(true)
                    trailing.frame(width: clampedWidth(total: geo.size.width, offset: dragOffset))
                }
            }
        }
    }
    private func clampedWidth(total: CGFloat, offset: CGFloat) -> CGFloat {
        let r = ShellStyle.inspectorWidthRange
        return min(max(CGFloat(shell.inspector.width) - offset, r.lowerBound), max(r.lowerBound, min(r.upperBound, total - 360)))
    }
    private func setCursor(_ active: Bool) {
        guard active != ui.cursorPushed else { return }
        if active { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
        ui.cursorPushed = active
    }
}

private struct InspectorPane: View {
    let appModel: AppModel
    let flowList: FlowListModel
    @Environment(\.openWindow) private var openWindow
    private static let tabs: [InspectorTab] = [.overview, .requestDetails, .rules]
    private func displayed(_ tab: InspectorTab) -> InspectorTab { Self.tabs.contains(tab) ? tab : .overview }
    var body: some View {
        let rules = appModel.rulesSwitch
        VStack(spacing: 0) {
            ShellTabStrip(
                tabs: Self.tabs, selection: bind({ displayed(appModel.shell.inspector.tab) }, { appModel.shell.selectTab($0) }),
                title: { L($0.titleKey) }, icon: { $0.icon },
                accessory: { $0 == .rules ? AnyView(Toggle(L("rules.tab.switch"), isOn: bind({ rules.isOn }, { rules.setOn($0) })).toggleStyle(CapsuleSwitchStyle()).labelsHidden().labeled(L("rules.tab.switch"))) : nil },
                iconOnlyWhenUnselected: true)
            switch displayed(appModel.shell.inspector.tab) {
            case .rules: RulesTab(appModel: appModel, flowList: flowList) { openWindow(id: ProxyWomanApp.ruleEditorWindowID) }
            case .overview:
                if let flow = flowList.selectedFlow { overviewTab(flow) } else { Text(L("inspector.empty")).placeholderText() }
            case .requestDetails:
                if let flow = flowList.selectedFlow {
                    let queue = appModel.breakpointQueue
                    if let ticket = queue.ticket(forFlow: flow.id), let editor = queue.editor(for: ticket.id) {
                        BreakpointInspector(queue: queue, editor: editor, flowList: flowList, rules: appModel.rulesEditor).id(editor.id)
                    } else if let ended = queue.ended(forFlow: flow.id) {
                        VStack(spacing: 0) {
                            dismissibleBanner(symbol: "exclamationmark.circle.fill", tint: Palette.pendingColor,
                                              message: L(ended == .timedOut ? "breakpoints.inspector.ended.timedOut" : "breakpoints.inspector.ended.aborted")) {
                                queue.acknowledgeEnded(forFlow: flow.id)
                            }
                            FlowDetailView(flow: flow, appModel: appModel)
                        }
                    } else { FlowDetailView(flow: flow, appModel: appModel) }
                } else { Text(L("inspector.empty")).placeholderText() }
            }
        }.background(ShellStyle.color(.content))
    }
    private func overviewTab(_ flow: Flow) -> some View {
        let sections = FlowOverviewPresentation.sections(for: flow, ruleName: { id in appModel.rulesEditor.rules.first { $0.id == id }?.name },
                                                         use24Hour: appModel.settings.preferences.use24HourTime, cardIndex: { appModel.rulesEditor.outcomeCardIndex(rule: $0, stored: $1, code: $2) })
        return vScroll(spacing: 14) {
            ForEach(sections) { sec in
                VStack(alignment: .leading, spacing: 6) {
                    Text(sec.title).font(.subheadline.weight(.semibold)).foregroundStyle(ShellStyle.color(.textSecondary))
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(sec.rows.enumerated()), id: \.offset) { _, row in
                            let tone: Color = switch row.tone {
                            case .failure: ShellStyle.color(.failure) case .success: Palette.successColor case .pending: Palette.pendingColor case .neutral, nil: ShellStyle.color(.textPrimary)
                            }
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                if !row.title.isEmpty { Text(row.title).foregroundStyle(ShellStyle.color(.textSecondary)).frame(width: 84, alignment: .trailing) }
                                Text(row.value).foregroundStyle(tone).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            }.font(.callout).accessibilityElement(children: .combine)
                        }
                    }
                }
            }
        }.padding(12)
    }
}

extension Preferences {
    var viewerStyle: ViewerStyle { ViewerStyle(fontSize: Double(fontSize), monospaced: monospaced, wrapsLines: wordWrap, showsInvisibles: showInvisibles) }
}

struct FlowDetailView: View {
    let flow: Flow?
    let appModel: AppModel
    var body: some View {
        if let flow { FlowDetailContent(flow: flow, appModel: appModel).id(flow.id) }
        else { Text(L("flowDetailView.selectRequest")).placeholderText() }
    }
}

private struct FlowDetailContent: View {
    private struct UIState {
        var modifiedMode = false, confirmsWildcard = false
        var comparing: Flow?
        var diffReport: ExecuteDiffReport?
    }
    let flow: Flow
    let appModel: AppModel
    @State private var ui = UIState()

    var body: some View {
        let displayFlow = ui.modifiedMode ? flow.viewingExecuteOverlay() : flow
        let running = if case .running = appModel.executeRunner.phase { true } else { false }
        let _ = WebSocketDetailModelSlot.observesInvalidations(flow) ? appModel.webSocketHub.revision : 0
        let token = appModel.store.webSocketToken(flowID: flow.id), summary = token.flatMap { appModel.store.webSocketSummary(token: $0) }
        VStack(spacing: 0) {
            summaryBar(webSocketSummary: summary)
            if let banner = ExecuteDetailBanner.of(flow) {
                HStack(spacing: 10) {
                    Image(systemName: "play.circle.fill").foregroundStyle(Color.accentColor)
                    if banner.kind == .modified {
                        Text(L("flowDetail.execute.banner")).font(.callout)
                        segmentedPicker("", selection: $ui.modifiedMode, options: [(false, L("flowDetail.execute.viewOriginal")), (true, L("flowDetail.execute.viewModified"))])
                            .fixedSize().accessibilityLabel(L(ui.modifiedMode ? "flowDetail.execute.showingModified" : "flowDetail.execute.showingOriginal"))
                        if banner.canCompare { Button(L("flowDetail.execute.compare")) { ui.comparing = flow } }
                    } else { Text(L("flowDetail.execute.bannerRecordOnly")).font(.callout) }
                    Spacer(minLength: 0)
                    Button(L("flowDetail.execute.undo")) { _ = appModel.executeRunner.undoFlow(flow.id) }.disabled(running)
                }.padding(.horizontal, 10).padding(.vertical, 5).frame(maxWidth: .infinity, alignment: .leading).background(Color.accentColor.opacity(0.1))
            }
            Divider()
            if let token, let summary, FlowProtocol.of(displayFlow, webSocketSummary: summary) == .websocket {
                WebSocketSessionDetail(flow: displayFlow, appModel: appModel, token: token, summary: summary).id(token)
            } else if displayFlow.method == "CONNECT" { tunnelInfo(displayFlow) }
            else { messageSplit(displayFlow, preferences: appModel.settings.preferences) }
        }.sheet(isPresented: bindPresent({ ui.comparing != nil }, dismiss: { ui.comparing = nil })) {
            if let snap = ui.comparing {
                sheetBox(L("executeDiff.title"), padding: 16) {
                    if let report = ui.diffReport {
                        if report.isEmpty { Text(L("executeDiff.noChanges")).foregroundStyle(.secondary) }
                        else {
                            vScroll(spacing: 14) {
                                diffSection(L("executeDiff.request"), report.request)
                                diffSection(L("executeDiff.response"), report.response)
                            }
                        }
                    } else { ProgressView().controlSize(.small) }
                } actions: { Button(L("rules.execute.close")) { ui.comparing = nil }.keyboardShortcut(.cancelAction) }
                    .frame(minWidth: 420, idealWidth: 520, minHeight: 200, idealHeight: 320)
                    .task(id: snap.id) {
                        ui.diffReport = nil
                        let task = Task.detached(priority: .userInitiated) { ExecuteDiff.compare(snap) }
                        let res = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
                        if !Task.isCancelled { ui.diffReport = res }
                    }
            }
        }
    }
    @ViewBuilder private func diffSection(_ title: String, _ lines: [ExecuteDiffReport.Line]) -> some View {
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline.weight(.semibold))
                ForEach(Array(lines.enumerated()), id: \.offset) { Text($1.text).font(.callout).textSelection(.enabled) }
            }
        }
    }
    private func summaryBar(webSocketSummary ws: WebSocketSummary?) -> some View {
        let diag = FlowDiagnostics(flow: flow), badge = StatusBadge.of(flow)
        let results = RulePresentation.resultLines(flow.provenance.ruleMatches, ruleName: { id in appModel.rulesEditor.rules.first { $0.id == id }?.name },
                                                   cardIndex: { appModel.rulesEditor.outcomeCardIndex(rule: $0, stored: $1, code: $2) })
        let pathPart = flow.path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        let port = ((flow.scheme == "https" && flow.port == 443) || (flow.scheme == "http" && flow.port == 80)) ? "" : ":\(flow.port)"
        let query = flow.path.firstIndex(of: "?").map { String(flow.path[$0...]) } ?? ""
        func pill(_ text: String, _ tone: BadgeTone) -> some View {
            Text(text).fontWeight(.medium).foregroundStyle(Palette.textColor(for: tone))
                .padding(.horizontal, 7).padding(.vertical, 2).background(Palette.badgeFillColor(for: tone), in: RoundedRectangle(cornerRadius: 4))
        }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                pill(flow.method, .neutral)
                pill(flow.statusCode.map { "\($0)" + (flow.statusReason.map { " " + $0 } ?? "") } ?? badge.text, badge.tone)
                if let uri = ws?.handshake.requestURI { Text(uri).foregroundStyle(Color.accentColor).lineLimit(1).truncationMode(.middle).textSelection(.enabled) }
                else {
                    (Text(flow.scheme + "://").foregroundColor(.secondary) + Text(flow.host + port + pathPart).foregroundColor(.accentColor) + Text(query).foregroundColor(.secondary))
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                }
                Spacer(minLength: 0)
            }
            if let ws {
                Text(L(ws.handshake.assessment.localizationKey))
                if ws.handshake.assessment == .invalid || ws.handshake.assessment == .negotiationUnverified { Text(L("webSocket.attempted")) }
                ForEach(ws.handshake.diagnostics.indices, id: \.self) { Text(Lf("webSocket.diagnostic", ws.handshake.diagnostics[$0].code)) }
            }
            Text(HTTPTransportPresentation.summary(flow.transport)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            if let failure = diag.failure { Label(Lf("detailSummaryBar.failure", failure), systemImage: "exclamationmark.triangle.fill").foregroundStyle(Palette.failureColor).textSelection(.enabled) }
            ForEach(TrafficPresentation.provenanceLines(for: flow.provenance.tools), id: \.self) { Label($0, systemImage: "slider.horizontal.3").foregroundStyle(.secondary).textSelection(.enabled) }
            if let mark = flow.displayMark {
                HStack(spacing: 6) {
                    Circle().fill(Color(nsColor: MarkPalette.swatch(forHex: mark.background))).frame(width: 10, height: 10)
                    Text(FlowAnnotationPresentation.markLine(mark))
                    Text(FlowAnnotationPresentation.markSourceLine(mark)).foregroundStyle(.secondary)
                }.textSelection(.enabled)
            }
            if let comment = flow.comment { Text(FlowAnnotationPresentation.commentLine(comment)).textSelection(.enabled) }
            HStack(spacing: 10) {
                Menu(L("flowMenu.mark")) {
                    ForEach(MarkPalette.presets.indices, id: \.self) { i in Button(L(MarkPalette.presets[i].localizationKey)) { appModel.flowAnnotations.mark(MarkPalette.presets[i], flowID: flow.id) } }
                    Divider()
                    Button(L("flowMenu.mark.clear")) { appModel.flowAnnotations.clearMark(flowID: flow.id) }.disabled(flow.manualMark == nil)
                }.menuStyle(.borderlessButton).fixedSize()
                Button(L(flow.comment == nil ? "flowMenu.comment.add" : "flowMenu.comment.edit")) {
                    switch CommentPrompt.run(current: flow.comment) {
                    case .save(let text): appModel.flowAnnotations.setComment(text, flowID: flow.id)
                    case .clear: appModel.flowAnnotations.setComment(nil, flowID: flow.id)
                    case .cancel: break
                    }
                }.buttonStyle(.borderless)
            }
            if !results.isEmpty {
                Text(L("flowDetail.rules.title")).fontWeight(.medium)
                ForEach(results.indices, id: \.self) { i in
                    let r = results[i]
                    Label(r.text, systemImage: r.tone == .applied ? "checkmark" : "exclamationmark.triangle")
                        .foregroundStyle(r.tone == .applied ? Color.secondary : Palette.pendingColor).textSelection(.enabled)
                }
            }
            if ws == nil, let note = diag.note { Label(note, systemImage: "info.circle").foregroundStyle(.secondary).textSelection(.enabled) }
        }.font(.system(size: 12, design: .monospaced)).padding(.horizontal, 10).padding(.vertical, 7).frame(maxWidth: .infinity, alignment: .leading).background(Color(nsColor: .controlBackgroundColor))
    }
    private func tunnelInfo(_ flow: Flow) -> some View {
        let excluded = !appModel.settings.decryption.shouldDecrypt(flow.host), matching = appModel.settings.decryption.excludedHosts.filter { HostPattern.matches($0, host: flow.host) }
        let failed = if case .failed = flow.state { true } else { false }
        let reason = failed ? L("flowDetailView.connectionFailed")
            : !appModel.settings.decryption.enabled ? L("flowDetailView.decryptionDisabled")
            : excluded ? L("flowDetailView.excludedHost")
            : appModel.passthrough.contains(flow.host) ? L("flowDetailView.certificatePinning") : L("flowDetailView.tunnelNoContent")
        func enable() {
            var p = appModel.settings.decryption
            p.enableDecryption(for: flow.host, passthrough: appModel.passthrough)
            appModel.setDecryptionPolicy(p)
        }
        return VStack(spacing: 12) {
            Image(systemName: failed ? "exclamationmark.triangle.fill" : "lock.fill").font(.largeTitle).foregroundStyle(failed ? Palette.failureColor : .secondary)
            Text(L(failed ? "flowDetailView.httpsFailed" : "flowDetailView.httpsEncrypted")).font(.headline)
            Text(reason).foregroundStyle(.secondary)
            if excluded {
                Button(L(appModel.settings.decryption.enabled ? "flowDetailView.enableDecryptionForHost" : "flowDetailView.enableDecryption")) {
                    if matching.contains(where: { $0.contains("*") }) { ui.confirmsWildcard = true } else { enable() }
                }
            } else if appModel.passthrough.contains(flow.host) { Button(L("flowDetailView.removePassthrough")) { appModel.passthrough.remove(flow.host) } }
            Text(L(failed ? "flowDetailView.retryAfterChange" : "flowDetailView.tunnelCannotDecrypt")).font(.caption).foregroundStyle(.secondary)
        }
        .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
        .confirmationDialog(L("flowDetailView.removeRulesQuestion"), isPresented: $ui.confirmsWildcard) { Button(L("flowDetailView.removeAndDecrypt"), action: enable) } message: {
            let f = ListFormatter()
            f.locale = L10n.locale
            return Text(Lf("flowDetailView.matchingRules", f.string(from: matching) ?? ""))
        }
    }
}

@MainActor private func messageSplit(_ flow: Flow, preferences: Preferences) -> some View {
    let panes = Group {
        MessagePane(flow: flow, isRequest: true, preferences: preferences).frame(minWidth: 280, minHeight: 130)
        MessagePane(flow: flow, isRequest: false, preferences: preferences).frame(minWidth: 280, minHeight: 130)
    }
    return GeometryReader { geo in if geo.size.width >= 680 { HSplitView { panes } } else { VSplitView { panes } } }
}

private struct WebSocketSessionDetail: View {
    let flow: Flow
    let appModel: AppModel
    let token: WebSocketSessionToken
    @State private var slot = WebSocketDetailModelSlot()
    @State private var messages: Bool
    init(flow: Flow, appModel: AppModel, token: WebSocketSessionToken, summary: WebSocketSummary) {
        (self.flow, self.appModel, self.token) = (flow, appModel, token)
        _messages = State(initialValue: [.verified, .opaqueExtension].contains(summary.handshake.assessment))
    }
    var body: some View {
        VStack(spacing: 0) {
            segmentedPicker("", selection: $messages, options: [(false, L("webSocket.handshake")), (true, L("webSocket.messages"))]).padding(6)
            if messages {
                if let model = slot.model { WebSocketPane(model: model).id(ObjectIdentifier(model)) } else { Spacer() }
            } else { messageSplit(flow, preferences: appModel.settings.preferences) }
        }.onAppear { slot.activate(store: appModel.store, hub: appModel.webSocketHub, token: token) }.onDisappear { slot.deactivate() }
    }
}

private struct MessagePane: View {
    private enum Tab: String, Identifiable {
        case headers, query, body, cookies, setCookie, raw, tree, jwt
        var id: Self { self }
        static let keys: [Tab: String] = [
            .headers: "messagePane.tab.headers", .query: "messagePane.tab.query", .body: "messagePane.tab.body", .cookies: "messagePane.tab.cookies",
            .setCookie: "messagePane.tab.setCookie", .raw: "messagePane.tab.raw", .tree: "messagePane.tab.tree", .jwt: "messagePane.tab.jwt",
        ]
    }
    private struct BodyKey: Hashable, Sendable { var id: Int, isRequest: Bool, size: Int?, contentType, contentEncoding: String?, captureTruncated: Bool }
    private struct LoadedBody: Sendable {
        var key: BodyKey, prepared: PreparedBody?, error: String?
        var isJSON: Bool { prepared?.hasJSONTree == true }
    }
    let flow: Flow
    let isRequest: Bool
    let preferences: Preferences
    @State private var tab = Tab.headers
    @State private var loaded: LoadedBody?
    @State private var rawText: String?

    private var headers: [HeaderField] { isRequest ? flow.requestHeaders : flow.responseHeaders }
    private var ref: BodyRef? { isRequest ? flow.requestBody : flow.responseBody }
    private var jwts: [DecodedJWT] {
        var vals = headers.map { ($0.name, $0.value) }
        if isRequest {
            vals += MessageParsing.requestCookies(headers).map { ("Cookie: \($0.name)", $0.value) } + MessageParsing.queryItems(path: flow.path).map { ("Query: \($0.name)", $0.value) }
        }
        return JWTDecoder.find(in: vals)
    }
    private var key: BodyKey {
        BodyKey(id: flow.id, isRequest: isRequest, size: ref?.size, contentType: headers.value(for: "content-type"),
                contentEncoding: headers.value(for: "content-encoding"), captureTruncated: isRequest ? flow.requestBodyTruncated : flow.responseBodyTruncated)
    }
    private var loadKey: BodyKey? { !isRequest || tab == .body ? key : nil }
    var body: some View {
        let title = L(isRequest ? "common.request" : "common.response"), base: [Tab] = isRequest ? [.headers, .query, .body, .cookies, .raw] : [.headers, .body, .setCookie, .raw, .tree]
        VStack(spacing: 0) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                iconMenu("ellipsis.circle", label: Lf("messagePane.sideActions", title)) {
                    Button(L("messagePane.copyAll")) {
                        let f = flow, req = isRequest
                        Task { copyToPasteboard(await Task.detached(priority: .userInitiated) { req ? RawMessage.request(f) : RawMessage.response(f) }.value) }
                    }
                }
            }.padding(.horizontal, 10).padding(.vertical, 6)
            HStack(spacing: 3) {
                ForEach(jwts.isEmpty ? base : base + [.jwt]) { item in
                    Button { tab = item } label: {
                        Text(L(Tab.keys[item]!)).font(.system(size: 12, weight: tab == item ? .semibold : .regular)).padding(.horizontal, 8).padding(.vertical, 4)
                            .background(tab == item ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 5))
                    }.buttonStyle(.plain).disabled(item == .tree && (loaded?.key != key || loaded?.isJSON != true)).accessibilityAddTraits(tab == item ? .isSelected : [])
                }
                Spacer(minLength: 0)
            }.padding(.horizontal, 6).padding(.bottom, 5)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .task(id: loadKey) {
            loaded = nil
            guard let key = loadKey, let ref else { return }
            let worker = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                let body = try ref.load(maxBytes: BodyView.displayLimit)
                try Task.checkCancellation()
                return LoadedBody(key: key, prepared: try PreparedBody.prepare(data: body.data, contentType: key.contentType, contentEncoding: key.contentEncoding,
                                                                               isTruncated: body.isTruncated, isCaptureTruncated: key.captureTruncated), error: nil)
            }
            do {
                let res = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                guard !Task.isCancelled, loadKey == key else { return }
                loaded = res
                if tab == .tree && !res.isJSON { tab = .body }
            } catch is CancellationError { return }
            catch {
                guard !Task.isCancelled, loadKey == key else { return }
                loaded = LoadedBody(key: key, prepared: nil, error: error.localizedDescription)
                if tab == .tree { tab = .body }
            }
        }
    }
    @ViewBuilder private var content: some View {
        let style = preferences.viewerStyle
        switch tab {
        case .headers: NameValueTable(rows: headers.map { NameValue(name: $0.name, value: $0.value) }, style: style)
        case .query: NameValueTable(rows: MessageParsing.queryItems(path: flow.path), style: style)
        case .cookies: NameValueTable(rows: MessageParsing.requestCookies(headers), style: style)
        case .setCookie: NameValueTable(rows: MessageParsing.responseCookies(headers).map { NameValue(name: $0.name, value: ([$0.value] + $0.attributes).joined(separator: "; ")) }, style: style)
        case .raw:
            Group { if let rawText { RawTextView(text: rawText, style: style) } else { ProgressView() } }
                .task(id: RawMessagePresentationKey(flow: flow, isRequest: isRequest)) {
                    rawText = nil
                    let f = flow, req = isRequest
                    let res = await Task.detached(priority: .userInitiated) { req ? RawMessage.request(f) : RawMessage.response(f) }.value
                    if !Task.isCancelled { rawText = res }
                }
        case .jwt: jwtView(style)
        case .body, .tree:
            if ref == nil { Text(L(flow.state == .inProgress && !isRequest ? "messagePane.receiving" : "common.empty")).foregroundStyle(.secondary) }
            else if let loaded, loaded.key == key {
                if let error = loaded.error { Text(Lf("messagePane.readFailed", String(describing: error))).foregroundStyle(.secondary) }
                else if let prepared = loaded.prepared { BodyView(prepared: prepared, style: style, treeOnly: tab == .tree).equatable().id(key) }
            } else { ProgressView() }
        }
    }
    private func jwtView(_ style: ViewerStyle) -> some View {
        let fmt = Date.FormatStyle(date: .numeric, time: .standard)
        func box(_ title: String, _ json: String) -> some View {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Text(json).font(.system(size: style.fontSize, design: style.monospaced ? .monospaced : .default)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(6).background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 4))
            }
        }
        return vScroll(spacing: 14) {
            Label(L("jwt.notVerified"), systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
            ForEach(jwts) { token in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(token.source).font(.headline)
                        if let alg = token.algorithm { Text(alg).font(.caption).foregroundStyle(.secondary) }
                        Spacer()
                        Button(L("jwt.copyToken")) { copyToPasteboard(token.token) }.controlSize(.small)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        if let d = token.issuedAt { Text(Lf("jwt.issuedAt", d.formatted(fmt))) }
                        if let d = token.notBefore { Text(Lf("jwt.notBefore", d.formatted(fmt))) }
                        if let d = token.expiresAt { Text(Lf(token.isExpired() ? "jwt.expired" : "jwt.expiresAt", d.formatted(fmt))).foregroundStyle(token.isExpired() ? .red : .primary) }
                    }.font(.caption)
                    box(L("jwt.header"), token.header)
                    box(L("jwt.payload"), token.payload)
                }
                Divider()
            }
        }.padding(10)
    }
}

struct NameValueTable: View {
    let rows: [NameValue]
    let style: ViewerStyle
    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                row(L("messagePane.key"), L("messagePane.value")).fontWeight(.semibold).background(Color(nsColor: .controlBackgroundColor))
                Divider()
                ForEach(Array(rows.enumerated()), id: \.offset) { idx, item in
                    row(item.name, item.value).background(idx.isMultiple(of: 2) ? .clear : Color.primary.opacity(0.025)).contextMenu {
                        Button(L("messagePane.copy")) { copyToPasteboard("\(item.name): \(item.value)") }
                        Button(L("common.copyValue")) { copyToPasteboard(item.value) }
                    }
                    Divider()
                }
                if rows.isEmpty { Text(L("messagePane.none")).foregroundStyle(.secondary).padding() }
            }
        }.font(.system(size: style.fontSize, design: style.monospaced ? .monospaced : .default)).textSelection(.enabled)
    }
    private func row(_ name: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(name).frame(width: 140, alignment: .leading)
            Text(value).frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
        }.padding(.horizontal, 10).padding(.vertical, 5).frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct WebSocketPane: View {
    private struct UIState {
        var mode: WebSocketPayloadDisplayMode = .hex
        var result: String?
        var action: Task<Void, Never>?
        var busy = false, showsSummary = false
    }
    @Bindable var model: WebSocketViewModel
    @State private var ui = UIState()

    var body: some View {
        VStack(spacing: 0) {
            Button { ui.showsSummary.toggle() } label: {
                HStack {
                    Image(systemName: "info.circle")
                    Text(Lf("webSocket.pageCount", Self.count(UInt64(model.page.count)), Self.count(200), model.page.count))
                    Spacer()
                }.font(.caption).foregroundStyle(.secondary)
            }.buttonStyle(.plain).padding(.horizontal, 6).padding(.top, 3).popover(isPresented: $ui.showsSummary) { summary.frame(width: 580).padding(6) }
            HStack {
                Menu(L("webSocket.filters")) {
                    filterItems([WebSocketDirection.clientToServer, .serverToClient], key: \.localizationKey, current: model.directions) { model.setFilters(directions: $0, kinds: model.kinds) }
                    Divider()
                    filterItems([WebSocketEventKind.text, .binary, .ping, .pong, .close, .opaqueFrame, .diagnostic], key: \.localizationKey, current: model.kinds) { model.setFilters(directions: model.directions, kinds: $0) }
                }.fixedSize()
                Toggle(L("webSocket.follow"), isOn: $model.autoFollow).onChange(of: model.autoFollow) { _, on in if on { reload() } }
                Button(L("webSocket.firstPage")) {
                    model.autoFollow = false
                    reload()
                }
                Button(L("webSocket.nextPage")) {
                    model.autoFollow = false
                    Task { await model.load(after: model.nextCursor) }
                }.disabled(model.page.isEmpty)
                Spacer()
                Button(L("webSocket.exportJSONL")) { save(jsonl: true) }.disabled(ui.busy || model.summary == nil)
            }.padding(6)
            GeometryReader { geo in
                let tableH = max(65, min(140, geo.size.height * 0.38))
                VStack(spacing: 0) {
                    WebSocketMessageTable(model: model).frame(height: tableH)
                    Divider()
                    ScrollView { details(payloadHeight: max(80, geo.size.height - tableH - 105)) }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }.clipped()
            }
            if let result = ui.result { Text(result).font(.caption).textSelection(.enabled).padding(6) }
            if ui.busy {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(L("webSocket.saving"))
                    Button(L("webSocket.cancelSave")) { ui.action?.cancel() }
                }.padding(6)
            }
        }
        .task { await model.load(after: nil) }
        .onChange(of: model.selectedID) { _, _ in ui.mode = model.selectedEvent?.kind == .text && model.payloadKind == .application ? .text : .hex }
        .onDisappear { ui.action?.cancel() }
    }
    private func filterItems<T: Hashable>(_ all: [T], key: KeyPath<T, String>, current: Set<T>, apply: @escaping @MainActor (Set<T>) -> Void) -> some View {
        ForEach(all, id: \.self) { item in
            Toggle(L(item[keyPath: key]), isOn: bind({ current.contains(item) }, { on in
                var v = current
                if on { v.insert(item) } else { v.remove(item) }
                apply(v)
                reload()
            }))
        }
    }
    private var summary: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let s = model.summary {
                Text(L(s.lifecycle.localizationKey))
                ForEach([WebSocketDirection.clientToServer, .serverToClient], id: \.self) { dir in
                    Text(Lf("webSocket.stateForDirection", L(dir.localizationKey), L((dir == .clientToServer ? s.clientToServer.capture : s.serverToClient.capture).localizationKey)))
                }
                Text(Lf("webSocket.interval", s.openedAt.map(Self.time) ?? L("webSocket.unknown"), s.closedAt.map(Self.time) ?? L("webSocket.ongoing")))
                let dropCount = Self.sumSat(s.clientToServer.droppedEvents, s.serverToClient.droppedEvents)
                Text(Lf("webSocket.counts", Self.bytes(Self.sumSat(s.clientToServer.wireBytes, s.serverToClient.wireBytes)),
                        Self.bytes(Self.sumSat(s.clientToServer.applicationBytes, s.serverToClient.applicationBytes)), Self.count(dropCount), Int(clamping: dropCount)))
                let lim = model.store.webSocketLimits
                Text(Lf("webSocket.limits", Self.bytes(UInt64(max(0, lim.decodedPrefixBytes))), Self.bytes(UInt64(max(0, lim.wirePrefixBytes))), Self.bytes(UInt64(max(0, min(262_144, lim.readerPayloadBytes))))))
                Text(s.handshake.selectedExtensions.isEmpty ? L("webSocket.noExtensions") : Lf("webSocket.extensions", s.handshake.selectedExtensions.joined(separator: ", ")))
                if s.lowerBound { Text(L("webSocket.lowerBound")) }
            }
            Text(Lf("webSocket.pageCount", Self.count(UInt64(model.page.count)), Self.count(200), model.page.count))
        }.font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(6)
    }
    private func details(payloadHeight: CGFloat) -> some View {
        VStack(spacing: 4) {
            HStack {
                choicePicker("", selection: bind({ model.payloadKind }, {
                    model.setPayload(kind: $0, attemptBinaryUTF8: false)
                    ui.mode = .hex
                }), options: [(.application, L("webSocket.payload.application")), (.wirePayload, L("webSocket.payload.wirePayload"))]).frame(width: 190)
                Toggle(L("webSocket.binaryUTF8"), isOn: bind({ model.attemptBinaryUTF8 }, { model.setPayload(kind: model.payloadKind, attemptBinaryUTF8: $0) }))
                choicePicker("", selection: $ui.mode, options: WebSocketPayloadDisplayMode.allCases.map { ($0, L($0.localizationKey)) }).pickerStyle(.segmented).frame(width: 170)
                Spacer()
            }
            if let row = model.selectedEvent {
                HStack {
                    Text(Lf("webSocket.fragments", Self.count(row.fragmentCount), Self.count(UInt64(row.fragments.count)), Int(clamping: row.fragmentCount), row.fragments.count))
                    if row.compressed { Text(L("webSocket.compressed")) }
                    if row.descriptorTruncated { Text(L("webSocket.fragmentOverflow")) }
                    if row.captureAbandoned { Text(L("webSocket.abandoned")) }
                }.font(.caption).foregroundStyle(.secondary)
                DisclosureGroup(L("webSocket.fragmentDetails")) {
                    vScroll(spacing: 2) {
                        ForEach(row.fragments.indices, id: \.self) { i in
                            let f = row.fragments[i]
                            Text(Lf("webSocket.fragment", Self.count(UInt64(f.opcode)), Self.count(UInt64(f.rsv)), f.fin ? "1" : "0", f.masked ? "1" : "0", Self.bytes(f.length), Self.time(f.observedAt)))
                        }
                        if let code = row.closeCode { Text(Lf("webSocket.closeCode", Self.count(UInt64(code)))) }
                        ForEach(row.diagnostics.indices, id: \.self) { Text(Lf("webSocket.diagnostic", row.diagnostics[$0].code)) }
                        if row.lowerBound { Text(L("webSocket.lowerBound")) }
                    }.frame(height: 90)
                }.font(.caption)
            }
            HStack {
                Button(L("webSocket.copyTextPreview")) { copy(hex: false) }.disabled(model.prepared?.text == nil)
                Button(L("webSocket.copyHexPreview")) { copy(hex: true) }.disabled(model.prepared == nil)
                Button(L("webSocket.savePayload")) { save(jsonl: false) }.disabled(model.prepared == nil || ui.busy)
                Spacer()
                if let prepared = model.prepared { Text(L(prepared.status.localizationKey)).font(.caption) }
            }
            Group {
                if model.unavailable { Text(L("webSocket.unavailable")).placeholderText() }
                else if model.pending { Text(L("webSocket.pending")).placeholderText() }
                else if let prepared = model.prepared { WebSocketPayloadView(prepared: prepared, mode: ui.mode).accessibilityLabel(L("webSocket.detailAccessibility")) }
                else { Text(L("webSocket.selectMessage")).placeholderText() }
            }.frame(height: payloadHeight)
        }.padding(6)
    }
    private func reload() { Task { await model.load(after: nil) } }
    private func copy(hex: Bool) {
        guard let preview = model.validatedPreview() else {
            ui.result = L("webSocket.unavailable")
            return
        }
        guard let value = hex ? preview.bytes.map({ String(format: "%02X", $0) }).joined(separator: " ") : preview.text else {
            ui.result = L("webSocket.noText")
            return
        }
        guard model.validatedPreview() != nil else {
            ui.result = L("webSocket.unavailable")
            return
        }
        copyToPasteboard(value)
        ui.result = L("webSocket.copied")
    }
    private func save(jsonl: Bool) {
        let token = model.token, row = model.selectedEvent, kind = model.payloadKind, store = model.store
        guard let url = AppPanel.saveModal(types: jsonl ? [UTType(filenameExtension: "jsonl") ?? .data] : [.data],
                                           name: L(jsonl ? "webSocket.defaultFileName.jsonl" : "webSocket.defaultFileName.payload")) else {
            ui.result = L("webSocket.cancelled")
            return
        }
        ui.busy = true
        ui.action = Task {
            defer { (ui.busy, ui.action) = (false, nil) }
            do {
                if jsonl {
                    let v = try await WebSocketJSONLExporter.export(store: store, token: token, to: url)
                    ui.result = Lf(v.status.localizationKey, Self.count(v.exported), Self.count(v.omittedAtCutoff), Self.count(v.missing), Int(clamping: v.exported))
                } else if let row {
                    let v = try await WebSocketPayloadExporter.save(store: store, token: token, eventID: row.id, kind: kind, expectedRevision: row.revision, to: url)
                    ui.result = Lf(v.complete ? "webSocket.saveComplete" : "webSocket.savePrefix", Self.bytes(UInt64(v.retainedBytes)))
                } else { ui.result = L("webSocket.unavailable") }
            } catch let f as WebSocketExportFailure { ui.result = L(f.reason.localizationKey) }
            catch { ui.result = L("webSocket.error.io") }
        }
    }
    static func time(_ date: Date) -> String { formatDate(date, format: "yMMMdHHmmssSSSz") }
    static func count(_ value: UInt64) -> String { value.formatted(.number.locale(L10n.locale)) }
    static func bytes(_ value: UInt64) -> String { Lf("webSocket.byteCount", count(value), Int(clamping: value)) }
    private static func sumSat(_ a: UInt64, _ b: UInt64) -> UInt64 { a.addingReportingOverflow(b).overflow ? .max : a &+ b }
}

private struct WebSocketMessageTable: NSViewRepresentable {
    let model: WebSocketViewModel
    func makeCoordinator() -> Coordinator { Coordinator(model: model) }
    func makeNSView(context: Context) -> NSScrollView {
        let table = NSTableView(), scroll = ScrollView()
        (table.style, table.usesAlternatingRowBackgroundColors, table.allowsMultipleSelection, table.allowsEmptySelection) = (.fullWidth, true, false, true)
        table.setAccessibilityLabel(L("webSocket.tableAccessibility"))
        for (key, titleKey, w) in [("direction", "webSocket.column.direction", 150.0), ("time", "webSocket.column.time", 200.0), ("type", "webSocket.column.type", 65.0),
                                   ("length", "webSocket.column.length", 90.0), ("preview", "webSocket.column.preview", 220.0), ("status", "webSocket.column.status", 130.0)] {
            let col = NSTableColumn(identifier: .init(key))
            (col.title, col.width) = (L(titleKey), w)
            table.addTableColumn(col)
        }
        (table.delegate, table.dataSource) = (context.coordinator, context.coordinator)
        (scroll.documentView, scroll.hasVerticalScroller, scroll.hasHorizontalScroller, scroll.onUserScroll) = (table, true, true, { [weak model] in model?.userDidScroll() })
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        _ = (model.page, model.selectedID, model.autoFollow)
        if let table = scroll.documentView as? NSTableView { context.coordinator.update(table) }
    }
    @MainActor final class ScrollView: NSScrollView {
        var onUserScroll: (() -> Void)?
        override func scrollWheel(with event: NSEvent) {
            onUserScroll?()
            super.scrollWheel(with: event)
        }
        override func mouseDown(with event: NSEvent) {
            onUserScroll?()
            super.mouseDown(with: event)
        }
    }
    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        let model: WebSocketViewModel
        var updating = false, lastID: UInt64?
        init(model: WebSocketViewModel) { self.model = model }
        func update(_ table: NSTableView) {
            updating = true
            defer { updating = false }
            table.reloadData()
            if let id = model.selectedID, let idx = model.page.firstIndex(where: { $0.id == id }) { table.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false) }
            else { table.deselectAll(nil) }
            if model.autoFollow && lastID != model.page.last?.id && !model.page.isEmpty { table.scrollRowToVisible(model.page.count - 1) }
            lastID = model.page.last?.id
        }
        func numberOfRows(in tableView: NSTableView) -> Int { model.page.count }
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let table = notification.object as? NSTableView else { return }
            model.select(eventID: model.page.indices.contains(table.selectedRow) ? model.page[table.selectedRow].id : nil)
        }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row index: Int) -> NSView? {
            guard model.page.indices.contains(index) else { return nil }
            let row = model.page[index], key = tableColumn?.identifier.rawValue ?? ""
            let text: String = switch key {
            case "direction": L(row.direction.localizationKey) case "time": WebSocketPane.time(row.firstObservedAt)
            case "type": L(row.kind.localizationKey) case "length": WebSocketPane.bytes(row.decodedBytes)
            case "status": L(row.isCaptureTerminal ? row.integrity.localizationKey : "webSocket.status.pending")
            default:
                model.store.webSocketPayloadChunk(token: model.token, eventID: row.id, kind: .application, offset: 0, maxBytes: 96, expectedRevision: row.revision).map { snap in
                    (row.kind == .text ? String(data: snap.bytes, encoding: .utf8) : nil)?.replacingOccurrences(of: "\n", with: " ↵ ")
                        ?? snap.bytes.prefix(24).map { String(format: "%02X", $0) }.joined(separator: " ")
                } ?? L(row.isCaptureTerminal ? "webSocket.unavailable" : "webSocket.pending")
            }
            let field = NSTextField(labelWithString: text)
            (field.font, field.lineBreakMode, field.toolTip) = (.monospacedSystemFont(ofSize: 11, weight: .regular), .byTruncatingTail, text)
            field.setAccessibilityLabel(text)
            guard key == "direction" else { return field }
            let img = NSImageView(image: NSImage(systemSymbolName: row.direction == .clientToServer ? "arrow.up" : "arrow.down", accessibilityDescription: text)!)
            let stack = NSStackView(views: [img, field])
            (stack.orientation, stack.alignment, stack.spacing) = (.horizontal, .centerY, 3)
            return stack
        }
    }
}
