import AppKit
import Localization
import Observation
import SwiftUI
import UniformTypeIdentifiers
typealias FI = FlowIndicators
typealias FAP = FlowAnnotationPresentation
typealias MP = MessageParsing
typealias SB = SourceBarItem
typealias QF = QuickFilter
typealias CE = ComposeEntry
typealias MKP = MarkPalette
private typealias TP = TrafficPresentation
@MainActor func copyCurl(_ f: Flow, _ app: AM) {
  let p = app.prefs, port = app.listeningPort ?? app.settings.port
  pbCopy(CurlExporter.command(for: f, options: CurlOptions(proxy: p.copyAddsProxy ? "http://\(app.listenHost):\(port)" : nil, preserveOriginalHeaders: p.copyPreservesOriginalHeaders))) }
@MainActor func editComment(_ f: Flow, _ ann: FlowAnnotationCommands) {
  let a = NSAlert(), tf = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
  (a.messageText, a.informativeText, tf.stringValue, a.accessoryView, a.window.initialFirstResponder) = (L("comment.prompt.title"), L("comment.prompt.message"), f.comment ?? "", tf, tf)
  tf.setAccessibilityLabel(a.messageText)
  (["comment.prompt.save", "common.cancel"] + (f.comment != nil ? ["comment.prompt.clear"] : [])).forEach { a.addButton(withTitle: L($0)) }
  switch a.runModal() {
  case .alertFirstButtonReturn: ann.setComment(tf.stringValue, flowID: f.id)
  case .alertThirdButtonReturn where f.comment != nil: ann.setComment(nil, flowID: f.id)
  default: break } }
func wsTm(_ d: Date) -> String { fmtDate(d, "yMMMdHHmmssSSSz") }
func wsCnt<I: BinaryInteger>(_ v: I) -> String { UInt64(max(0, Int64(clamping: v))).formatted(.number.locale(L10n.locale)) }
func wsB<I: BinaryInteger>(_ v: I) -> String { Lf("webSocket.byteCount", wsCnt(v), Int(clamping: v)) }
func wsAdd(_ a: UInt64, _ b: UInt64) -> UInt64 { a.addingReportingOverflow(b).overflow ? .max : a &+ b }
@MainActor @Observable final class FlowListModel {
  var filter = FlowFilter() { didSet { guard filter != box.st.filter else { return }
    box.st.setFilter(filter)
    revision &+= 1 } }
  var selectedID: Int?
  var pausedFlowIDs: [Int] = [] { didSet { if pausedFlowIDs != oldValue { revision &+= 1 } } }
  var autoSelectsLatest = false { didSet { if autoSelectsLatest, !oldValue { selectLatest() } } }
  var hostGroups: [GroupCount] = []
  var appGroups: [GroupCount] = []
  var sourceTally = SourceBarTally()
  var revision = 0
  struct Box { var st = FlowListState(), cache: (rev: Int, rows: [Flow])?, paths: [String: String] = [:] }
  @ObservationIgnored var box = Box()
  let store: FlowStore
  @ObservationIgnored var clearConf: FlowClearConfirmation!
  init(store: FlowStore, breakpoints: (any BreakpointClient)? = nil) { self.store = store
    let ch = store.changes()
    Task { [weak self] in for await c in ch { self?.apply(c) } }
    clearConf = FlowClearConfirmation(client: breakpoints) { [weak self] in guard let self else { return }
      (selectedID, filter.scope) = (nil, .all)
      store.clear() } }
  var st: FlowListState { _ = revision
    return box.st }
  var collection: FlowCollection { st.collection }
  var visible: [Flow] { st.visible }
  var hiddenCount: Int { st.hiddenCount }
  var selectedFlow: Flow? { selectedID.flatMap { shownFlow(id: $0) } }
  var quickSel: Set<QuickFilterChip> { QF.selection(from: filter) }
  var showsHidden: Bool { filter.source == .hidden || filter.includeHidden }
  var displayed: [Flow] { let vis = visible
    guard !pausedFlowIDs.isEmpty else { return vis }
    if let c = box.cache, c.rev == revision { return c.rows }
    let rows = FlowDisplayOrder.pausedFirst(vis, paused: pausedFlowIDs)
    box.cache = (revision, rows)
    return rows }
  func displayedRow(ofID id: Int) -> Int? { let rows = displayed
    guard !pausedFlowIDs.isEmpty else { return rows.index(ofID: id) }
    var seen = Set<Int>()
    let vis = box.st.visible, top = pausedFlowIDs.filter { vis.index(ofID: $0) != nil && seen.insert($0).inserted }
    return top.firstIndex(of: id) ?? vis.index(ofID: id).map { $0 - top.filter { $0 < id }.count + top.count } }
  func shownFlow(id: Int) -> Flow? { collection.flow(id: id).flatMap { $0.isHidden && !showsHidden ? nil : $0 } }
  func hostGroups(ofApp app: String) -> [GroupCount] { st.hostGroups(ofApp: app) }
  func execPath(_ app: String) -> String? { box.paths[app] }
  func reqClear() { Task { await clearConf.request() } }
  func toggleChip(_ chip: QuickFilterChip) { editF { QF.apply(QF.toggling(chip, in: quickSel), to: &$0) } }
  func showRuleMatches(ids: [Int]) { editF { QF.showRuleMatches(ids: ids, in: &$0) } }
  func clearRuleMatches() { editF { QF.clearRuleMatches(&$0) } }
  func selectEarliestPaused(of ids: [Int]) { if let f = ids.first, f != selectedID { selectedID = f } }
  func apply(_ c: FlowChange) { var t = sourceTally
    t.apply(c, previous: { box.st.collection.flow(id: $0) })
    if t != sourceTally { sourceTally = t }
    box.st.apply(c)
    for f in c.upserted { if let cl = f.client, let p = cl.executablePath, box.paths[cl.name] == nil { box.paths[cl.name] = p } }
    let s = box.st
    if let id = selectedID, let f = s.collection.flow(id: id) { if f.isHidden && !showsHidden { selectedID = nil } } else if selectedID != nil { selectedID = nil }
    revision &+= 1
    if s.filter != filter { filter = s.filter }
    if s.hostGroups != hostGroups { hostGroups = s.hostGroups }
    if s.appGroups != appGroups { appGroups = s.appGroups }
    if autoSelectsLatest { selectLatest() } }
  func selectLatest() { if let last = box.st.visible.last?.id, last != selectedID { selectedID = last } }
  func editF(_ fn: (inout FlowFilter) -> Void) { var f = filter
    fn(&f)
    filter = f }
}
struct MainCmds { let flows: FLM, exportHAR, copyCurl, focSide: Act }
struct RulesCmds { let canDel: Bool, del: Act }
struct RulesCmdKey: FocusedValueKey { typealias Value = RulesCmds }
struct MainCmdKey: FocusedValueKey { typealias Value = MainCmds }
extension FocusedValues {
  var rulesCmds: RulesCmds? { get { self[RulesCmdKey.self] } set { self[RulesCmdKey.self] = newValue } }
  var mainCmds: MainCmds? { get { self[MainCmdKey.self] } set { self[MainCmdKey.self] = newValue } }
}
extension KeyboardShortcut {
  init(_ s: ShellShortcut) { var m: EventModifiers = []
    if s.command { m.insert(.command) }
    if s.shift { m.insert(.shift) }
    if s.option { m.insert(.option) }
    if s.control { m.insert(.control) }
    self.init(s.key == "\r" ? .return : KeyEquivalent(s.key), modifiers: m) }
}
@MainActor func sysProxyCmd(_ app: AM, _ ow: OpenWindowAction) -> some View { bTog("appCommands.systemProxy", { app.proxyOn }, { if app.requestSystemProxy($0) { toMain(ow) } }).off(app.listeningPort == nil && !app.proxyOn)
}
@MainActor func quitBtn() -> some View { Button(Lf("appCommands.quitNamed", appName)) { NSApp.terminate(nil) } }
extension View {
  func shKey(_ c: ShellCommand) -> some View { keyboardShortcut(ShellShortcuts.shortcut(for: c).map(KeyboardShortcut.init)) }
  func sysProxyToggle(_ app: AM, dot: Bool = false) -> some View { let on = app.proxyOn, l = L("trafficToolbar.systemProxy"), tog = Toggle(l, isOn: bind({ on }, { app.requestSystemProxy($0) })).capSw.a11y(l)
    return hBox(6) { if dot { pBtn({ app.requestSystemProxy(!on) }) { hBox(6) { Circle().fill(sc(on ? .success : .textSecondary)).sq(6)
          lTxt(on ? "statusBar.proxyTakenOver" : "statusBar.proxyNotTakenOver") }.hit }.noA11y
        tog
      } else { tog
        Text(l).fnt(12).muted.line1.fix }
    }.off(app.listeningPort == nil && !on).fix.help(L(on ? "statusBar.restoreProxyHelp" : "statusBar.enableProxyHelp")) }
  func msgSplit(_ f: Flow, _ p: Preferences) -> some View { let ps = Group { MessagePane(flow: f, req: true, prefs: p).frame(minWidth: 280, minHeight: 130)
      MessagePane(flow: f, req: false, prefs: p).frame(minWidth: 280, minHeight: 130) }
    return GeometryReader { g in if g.size.width >= 680 { HSplitView { ps } } else { VSplitView { ps } } } }
}
struct AppCommands: Commands {
  let app: AM, flows: FLM
  @FocusedValue(\.mainCmds) var mw
  @FocusedValue(\.rulesCmds) var rw
  @Environment(\.openSettings) var os
  @Environment(\.openWindow) var ow
  var body: some Commands { let sh = app.shell, tools = app.traffic, cond = tools.policy.conditions
    CommandGroup(replacing: .appInfo) { Button(Lf("appCommands.about", appName)) { NSApp.orderFrontStandardAboutPanel(nil) } }
    CommandGroup(replacing: .appTermination) { quitBtn().shKey(.quit) }
    CommandGroup(replacing: .newItem) { cmd("compose.command.newRequest", .newRequest) { app.compose.newBlankTab()
        page(.compose) }
      div
      cmd("appCommands.importHAR", .importHAR) { app.importHAR()
        page(.traffic) }
      cmd("appCommands.exportHAR", .exportHAR, off: mw?.flows.visible.isEmpty != false) { mw?.exportHAR() } }
    CommandGroup(after: .pasteboard) { let sel = mw?.flows.selectedFlow, noMW = mw == nil
      cmd("appCommands.copyCurl", .copyCurl, off: sel?.method == nil || sel?.method == "CONNECT") { mw?.copyCurl() }
      div
      cmd("repeat.entry.menu", .repeatRequest, off: noMW || !app.canRepeat(flow: sel)) { if let sel { app.beginRepeat(flow: sel) } }
      cmd("rules.mock.menu", .saveAsMock, off: noMW || !app.canSaveResponseAsMock(flow: sel)) { if let sel { app.saveMock(sel, openRules, openEd) } }
      div
      lBtn("rules.action.delete") { rw?.del() }.off(rw?.canDel != true)
      div
      cmd("appCommands.clear", .clear, off: noMW) { mw?.flows.reqClear() } }
    CommandGroup(before: .toolbar) { let ins = sh.inspector, noMW = mw == nil
      cmd("appCommands.showTraffic", .showTraffic) { page(.traffic) }
      cmd("appCommands.showCompose", .showCompose) { page(.compose) }
      div
      cmd("appCommands.filter", .focusFilter, off: noMW) { mw?.focSide() }
      bTog("appCommands.autoSelectLatest", { mw?.flows.autoSelectsLatest ?? false }, { mw?.flows.autoSelectsLatest = $0 }).off(noMW)
      cmd(ins.sourceBarVisible ? "appCommands.hideSidebar" : "appCommands.showSidebar", .toggleSourceBar, off: noMW) { sh.setSourceBarVisible(!ins.sourceBarVisible) }
      cmd(ins.isCollapsed ? "inspector.toggle.show" : "inspector.toggle.hide", .toggleInspector, off: noMW) { sh.toggleCollapsed() }
      layoutPick(bind({ app.prefs.contentLayout }, { if !noMW { app.prefs.contentLayout = $0 } })).off(noMW)
      div }
    CommandMenu(L("appCommands.tools")) { cmd(app.recording ? "appCommands.pauseRecording" : "appCommands.startRecording", .record) { app.setRecording(!app.recording) }
      sysProxyCmd(app, ow).shKey(.systemProxy)
      div
      cmd("rules.command.open", .showRules, openRules)
      lBtn("rules.action.new") { app.rSes.openNew(inGroup: nil)
        openEd() }.off(!app.rulesEditor.canMutate)
      bTog("rules.globalSwitch.toggle", { app.rSw.isOn }, { app.rSw.setOn($0) })
      cmd("breakpoints.command.open", .showBreakpoints) { toMain(ow)
        flows.selectEarliestPaused(of: app.bpQ.pausedFlowIDs)
        sh.focusRequestDetails() }
      div
      bTog("traffic.noCaching.menu", { tools.policy.noCaching }, { tools.setNoCaching($0) }).shKey(.noCaching)
      Menu(L("traffic.conditions.menu")) { bTog("traffic.conditions.off", { !cond.enabled }, { _ in tools.setConditionsEnabled(false) })
        div
        forEach(NetworkPreset.allCases) { p in Toggle(TP.title(of: p), isOn: bind({ cond.enabled && cond.global == .preset(p) }, { _ in tools.setGlobalCondition(.preset(p))
          tools.setConditionsEnabled(true) })) }
        div
        lBtn("traffic.conditions.custom") { goTraffic(.conditions) } }
      Button(TrafficToolsTab.allow.title) { goTraffic(.allow) }.shKey(.allowList)
      Button(TrafficToolsTab.block.title) { goTraffic(.block) }.shKey(.blockList)
      cmd("traffic.command.conditionsWindow", .networkConditions) { goTraffic(.conditions) }
      div
      goSet("appCommands.sslListAction") { app.page = .https }
      goSet("appCommands.advancedProxyAction", openAdv) }
    CommandMenu(L("appCommands.certificate")) { goSet("appCommands.installCertificateAction", app.openCert)
      goSet("appCommands.installOnPhoneAction", openAdv)
      lBtn("appCommands.installOnSimulatorAction", app.simCert)
      lBtn("appCommands.exportCertificateAction", app.expCert)
      lBtn("appCommands.showInFinder") { NSWorkspace.shared.activateFileViewerSelecting([app.caStore.certificateURL]) }
      div
      lBtn("appCommands.removeTrustAction", app.rmTrust).off(!app.isCATrusted) } }
  func openAdv() { (app.page, app.advProxy) = (.general, true) }
  func openEd() { ow(id: ProxyWomanApp.ruleWinID) }
  func cmd(_ k: String, _ s: ShellCommand, off: Bool = false, _ a: @escaping Act) -> some View { lBtn(k, a).shKey(s).off(off) }
  func goSet(_ k: String, _ p: @escaping Act) -> some View { lBtn(k) { p()
    os() } }
  func openRules() { app.shell.showRules()
    toMain(ow) }
  func page(_ p: ShellPage) { app.shell.page = p
    toMain(ow) }
  func goTraffic(_ t: TrafficToolsTab) { app.goTraf(t)
    os() }
}
struct MenuBarContent: View {
  let app: AM
  @Environment(\.openWindow) var ow
  @Environment(\.openSettings) var os
  var body: some View { Text(appName)
    Text(app.listeningPort.map { Lf("menuBarContent.listeningPort", "\($0)") } ?? L("mainToolbar.proxyStopped"))
    div
    lBtn(app.recording ? "appCommands.pauseRecording" : "appCommands.startRecording") { app.setRecording(!app.recording) }
    sysProxyCmd(app, ow)
    div
    lBtn("menuBarContent.openMainWindow") { toMain(ow) }
    lBtn("appCommands.settings") { os()
      NSApp.activate() }
    div
    quitBtn() }
}
struct FlowTableStyle: Equatable {
  var fontSize: Int, monospaced, zebraRows, use24HourTime, fullTimeFormat, showsCommentColumn: Bool, truncation: TruncationStyle
  init(_ p: Preferences) {
    (fontSize, monospaced, zebraRows, truncation, use24HourTime, fullTimeFormat, showsCommentColumn) = (p.fontSize, p.monospaced, p.zebraRows, p.truncation, p.use24HourTime, p.fullTimeFormat, p.showCommentColumn) }
}
struct FlowTableView: NSViewRepresentable {
  let model: FLM, app: AM, revision: Int, style: FlowTableStyle
  @Binding var selectedID: Int?
  var onDbl: (Int) -> Void = { _ in }
  @Environment(\.openWindow) var ow
  @Environment(\.openSettings) var os
  func makeCoordinator() -> FlowCoord { FlowCoord(model: model, app: app, selectedID: $selectedID) }
  func makeNSView(context c: Context) -> NSScrollView { let tv = NSTV(), sc = NSScrollView(), c = c.coordinator
    (tv.style, tv.intercellSpacing, tv.allowsMultipleSelection, tv.allowsEmptySelection, tv.allowsColumnReordering, tv.columnAutoresizingStyle) = (.fullWidth, NSSize(width: 3, height: 2), false, true, false, .noColumnAutoresizing)
    Column.allCases.filter { $0 != .comment }.forEach { tv.addTableColumn($0.makeTableColumn()) }
    (tv.dataSource, tv.delegate, tv.target, tv.action, tv.doubleAction) = (c, c, c, #selector(FlowCoord.clicked(_:)), #selector(FlowCoord.dblClicked(_:)))
    for hdr in [false, true] { let m = NSMenu()
      (m.autoenablesItems, m.delegate) = (false, c)
      if hdr { tv.headerView?.menu = m } else { tv.menu = m } }
    (sc.documentView, sc.hasVerticalScroller, sc.hasHorizontalScroller, sc.autohidesScrollers, c.tv) = (tv, true, true, true, tv)
    sc.contentView.postsFrameChangedNotifications = true
    nc.addObserver(c, selector: #selector(FlowCoord.resized(_:)), name: NSView.frameDidChangeNotification, object: sc.contentView)
    return sc }
  func updateNSView(_ sc: NSScrollView, context c: Context) { let c = c.coordinator
    (c.selectedID, c.onDbl, c.ow, c.os) = ($selectedID, onDbl, ow, os)
    c.update(revision, style, selectedID) }
  static func dismantleNSView(_ sc: NSScrollView, coordinator: FlowCoord) { coordinator.relColor() }
  enum Column: String, CaseIterable {
    case dot, id, url, app, method, status, time, duration, request, response, ssl, comment
    var spec: (w: CG, min: CG, tw: Bool, num: Bool, k: String) { switch self {
      case .dot: (16, 16, false, false, "") case .id: (42, 36, false, true, "#")
      case .url: (360, 120, false, false, "URL") case .app: (112, 36, true, false, "sidebarView.apps")
      case .method: (66, 36, true, false, "quickFilterBar.method") case .status: (56, 36, true, false, "quickFilterBar.status")
      case .time: (100, 36, true, true, "flowTableView.time") case .duration: (66, 36, true, true, "flowTableView.duration")
      case .request: (66, 36, true, true, "common.request") case .response: (70, 36, true, true, "common.response")
      case .ssl: (30, 18, false, false, "SSL") case .comment: (160, 60, true, false, "traffic.column.comment") } }
    var id: UIID { .init(rawValue) }
    var width: CG { spec.w }
    var widthFollowsTitle: Bool { spec.tw }
    func title(in l: Localizer = l10n) -> String { spec.k.contains(".") ? l.string(spec.k) : spec.k }
    @MainActor func headerWidth(in l: Localizer = l10n) -> CG { widthFollowsTitle ? TableHeaderMetrics.columnWidth(minimum: width, title: title(in: l)) : width }
    @MainActor func makeTableColumn() -> NSTableColumn { let c = NSTableColumn(identifier: id)
      (c.title, c.width, c.minWidth, c.resizingMask) = (title(), headerWidth(), spec.min, .userResizingMask)
      return c } }
}
@MainActor final class FlowCoord: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
  typealias Col = FlowTableView.Column
  var selectedID: Bind<Int?>, onDbl: (Int) -> Void = { _ in }, ow: OpenWindowAction?, os: OpenSettingsAction?
  weak var tv: NSTV?
  let m: FLM, app: AM
  var rev: Int?, style: FlowTableStyle?, met = TableMetrics(12, true, 0), urlLB: NSLineBreakMode = .byTruncatingTail, rows = 0
  var busy = false, fitting = false, queued = false, cFID, cTok: Int?, cObs: NSObjectProtocol?
  init(model: FLM, app: AM, selectedID: Bind<Int?>) { (m, self.app, self.selectedID) = (model, app, selectedID)
    super.init()
    nc.addObserver(self, selector: #selector(iconLoaded(_:)), name: IconCache.didLoad, object: nil) }
  deinit { if let t = cTok { Task { @MainActor in ColorPanelOwnership.shared.release(t) } } }
  func col(_ tv: NSTV, _ c: Col) -> NSTableColumn? { tv.tableColumn(withIdentifier: c.id) }
  func update(_ rev: Int, _ st: FlowTableStyle, _ sel: Int?) { guard let tv else { return }
    busy = true
    defer { busy = false }
    let ch = st != style
    if ch { apply(st, tv) }
    guard rev != self.rev || ch else { if sel != flow(tv.selectedRow)?.id { select(sel, tv)
        if tv.selectedRow >= 0 { tv.scrollRowToVisible(tv.selectedRow) } }
      return }
    let atBot = tv.enclosingScrollView.map { $0.contentView.documentVisibleRect.maxY >= tv.bounds.height - tv.rowHeight } ?? true
    (self.rev, rows) = (rev, m.displayed.count)
    tv.reloadData()
    schedFit()
    select(sel, tv)
    if rows > 0, m.autoSelectsLatest || atBot { tv.scrollRowToVisible(m.autoSelectsLatest && tv.selectedRow >= 0 ? tv.selectedRow : rows - 1) } }
  func apply(_ s: FlowTableStyle, _ tv: NSTV) { let prev = style
    style = s
    let fc = prev?.fontSize != s.fontSize || prev?.monospaced != s.monospaced
    if fc { met = TableMetrics(s.fontSize, s.monospaced, met.gen + 1)
      tv.rowHeight = met.rowH }
    urlLB = switch s.truncation { case .head: .byTruncatingHead case .middle: .byTruncatingMiddle case .tail: .byTruncatingTail }
    tv.usesAlternatingRowBackgroundColors = s.zebraRows
    if prev?.showsCommentColumn != s.showsCommentColumn { let ex = col(tv, .comment)
      if s.showsCommentColumn, ex == nil { tv.addTableColumn(Col.comment.makeTableColumn()) }
      if !s.showsCommentColumn, let ex { tv.removeTableColumn(ex) }
      schedFit() }
    if prev == nil || fc || prev?.use24HourTime != s.use24HourTime || prev?.fullTimeFormat != s.fullTimeFormat { if let c = col(tv, .time) {
        c.width = ceil((Fmt.time(Date(timeIntervalSince1970: 1_791_000_000), use24Hour: s.use24HourTime, full: s.fullTimeFormat) as NSString).size(withAttributes: [.font: met.numF]).width) + 14 }
      schedFit() } }
  func flow(_ r: Int) -> Flow? { let xs = m.displayed
    return r >= 0 && r < min(rows, xs.count) ? xs[r] : nil }
  func select(_ id: Int?, _ tv: NSTV) { if let id, let r = m.displayedRow(ofID: id), r < rows { tv.selectRowIndexes([r], byExtendingSelection: false) } else { tv.deselectAll(nil) } }
  @objc func resized(_ n: Notification) { schedFit() }
  func tableViewColumnDidResize(_ n: Notification) { schedFit() }
  func schedFit() { guard !fitting, !queued else { return }
    queued = true
    DispatchQueue.main.async { [weak self] in guard let self else { return }
      queued = false
      if let tv { fitURL(tv) } } }
  func fitURL(_ tv: NSTV) { guard !fitting, let clip = tv.enclosingScrollView?.contentView, clip.bounds.width > 0, let url = col(tv, .url) else { return }
    fitting = true
    defer { fitting = false }
    let allW = tv.tableColumns.reduce(0) { $0 + $1.width }
    let w = FlowTableLayout.urlWidth(viewport: clip.bounds.width, fixedColumns: allW - url.width, spacing: max(0, tv.rect(ofColumn: tv.numberOfColumns - 1).maxX - allW))
    if abs(url.width - w) > 0.5 { url.width = w
      tv.tile() }
    let tot = max(clip.bounds.width, tv.rect(ofColumn: tv.numberOfColumns - 1).maxX)
    if abs(tv.frame.width - tot) > 0.5 { tv.setFrameSize(NSSize(width: tot, height: tv.frame.height)) } }
  @objc func iconLoaded(_ n: Notification) { guard let tv, rows > 0 else { return }
    let c = tv.column(withIdentifier: Col.app.id), vis = tv.rows(in: tv.visibleRect)
    if c >= 0, vis.length > 0 { tv.reloadData(forRowIndexes: IndexSet(integersIn: vis.location..<(vis.location + vis.length)), columnIndexes: [c]) } }
  func numberOfRows(in tv: NSTV) -> Int { rows }
  func tableView(_ tv: NSTV, viewFor tc: NSTableColumn?, row: Int) -> NSView? { guard let tc, let col = Col(rawValue: tc.identifier.rawValue), let f = flow(row), let style else { return nil }
    func reuse<V: NSView>(_ mk: () -> V) -> V { tv.makeView(withIdentifier: col.id, owner: self) as? V ?? mk() }
    switch col {
    case .dot, .ssl:
      let c = reuse { FlowSymbolCell(col.id, col == .dot ? 8 : nil) }
      if col == .dot { c.show("circle.fill", Pal.text(for: FI.dotTone(of: f)), nil) }
      else { let i = FI.ssl(of: f)
        c.show(i.symbolName, i == .decrypted ? Pal.success : .secondaryLabelColor, L(i == .tunnel ? "common.tunnel" : "flowTableCells.decrypted")) }
      return c
    case .method, .status:
      let c = reuse { FlowBadgeCell(col.id) }, b = col == .method ? nil : StatusBadge.of(f)
      c.configure(b?.text ?? f.method, b?.tone ?? .neutral, met.badgeF)
      return c
    default:
      let c = reuse { FlowTextCell(col.id, col == .app) }, tf = c.textField!
      c.style(col.spec.num ? met.numF : met.txtF, col == .url ? urlLB : .byTruncatingTail, met)
      if col == .id, m.pausedFlowIDs.contains(f.id) { let att = NSTextAttachment(), pl = L("breakpoints.row.paused")
        att.image = nsSym("pause.circle.fill", pl)?.withSymbolConfiguration(.init(paletteColors: [Pal.pending]))
        let t = NSMutableAttributedString(attachment: att)
        t.append(NSAttributedString(string: " \(f.id)", attributes: [.font: met.numF, .foregroundColor: NSColor.labelColor]))
        tf.attributedStringValue = t
        tf.setAccessibilityLabel(Lf("breakpoints.row.pausedA11y", pl, f.id))
      } else { tf.setAccessibilityLabel(nil)
        tf.stringValue = switch col {
        case .id: "\(f.id)" case .url: f.url case .app: FI.appName(of: f)
        case .time: Fmt.time(f.startedAt, use24Hour: style.use24HourTime, full: style.fullTimeFormat)
        case .duration: Fmt.duration(f.duration) case .request: Fmt.size(f.bytesSent)
        case .response: Fmt.size(f.bytesReceived) case .comment: f.comment ?? ""
        default: "" } }
      c.markFG = col == .url ? f.displayMark.flatMap(MKP.foreground) : nil
      if col == .app { c.imageView?.image = FI.appSymbolName(of: f).flatMap { nsSym($0, FI.appName(of: f)) } ?? IconCache.shared.icon(for: f.client?.executablePath) }
      return c } }
  func tableView(_ tv: NSTV, rowViewForRow row: Int) -> NSTableRowView? { let rv = tv.makeView(withIdentifier: MarkedRowView.identifier, owner: self) as? MarkedRowView ?? MarkedRowView(reusable: true), f = flow(row)
    rv.apply(f, isPaused: f.map { m.pausedFlowIDs.contains($0.id) } ?? false)
    return rv }
  func tableViewSelectionDidChange(_ n: Notification) { guard !busy, let tv else { return }
    (m.autoSelectsLatest, selectedID.wrappedValue) = (false, flow(tv.selectedRow)?.id) }
  @objc func dblClicked(_ s: NSTV) { if let f = flow(s.clickedRow) { onDbl(f.id) } }
  @objc func clicked(_ s: NSTV) { if s.clickedRow >= 0 { m.autoSelectsLatest = false } }
  func latest(_ f: Flow) -> Flow { m.collection.flow(id: f.id) ?? f }
  func openMain() { if let ow { toMain(ow) } }
  func openEd() { ow?(id: ProxyWomanApp.ruleWinID) }
  func openComp(_ d: ComposeDraft, _ replay: Bool) { app.openCompose(d, replay)
    openMain() }
  func menuNeedsUpdate(_ menu: NSMenu) { if menu === tv?.headerView?.menu {
      ToolBarMenu.make([.init(title: L("traffic.column.comment"), state: app.prefs.showCommentColumn ? .on : .off) { [weak self] in self?.app.prefs.showCommentColumn.toggle() }], into: menu)
      return }
    guard let row = tv?.clickedRow, let f = flow(row) else { menu.removeAllItems()
      return }
    let a = app, p = a.prefs, man = f.manualMark, cli = f.client?.name, appPin = cli.map { p.isPinned(app: $0) } == true, hostPin = p.isPinned(host: f.host)
    let excl = a.settings.decryption.hasActiveExactExclusion(for: f.host), eMsg = CE.edit(f)?.localizedDescription, rMsg = CE.replay(f)?.localizedDescription
    func act(_ k: String, img: NSImage? = nil, on: Bool = true, st: NSControl.StateValue = .off, tip: String? = nil, _ w: @escaping (FlowCoord, Flow) -> Void) -> ToolBarMenuItem {
      .init(title: L(k), image: img, isEnabled: on, state: st, toolTip: tip) { [weak self] in if let self { w(self, latest(f)) } } }
    func sub(_ k: String, _ cs: [ToolBarMenuItem]) -> ToolBarMenuItem { .init(title: L(k), children: cs) }
    func editAct(_ k: String, _ v: ComposeRequestVariant, on: Bool, tip: String? = nil) -> ToolBarMenuItem { act(k, on: on, tip: tip) { if CE.edit($1, variant: v) == nil { $0.openComp(ComposeDraft(from: $1, variant: v), false) } } }
    let marks = MKP.presets.map { pr in let img = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { r in MKP.swatch(forHex: pr.lightHex).setFill()
        NSBezierPath(ovalIn: r.insetBy(dx: 1, dy: 1)).fill()
        return true }
      return act(pr.localizationKey, img: img, st: man?.background.uppercased() == pr.lightHex ? .on : .off) { _, fl in a.ann.mark(pr, flowID: fl.id) }
    } + [.separator, act("flowMenu.mark.custom") { $0.pickCol($1) }, act("flowMenu.mark.clear", on: man != nil) { _, fl in a.ann.clearMark(flowID: fl.id) }]
    var items: [ToolBarMenuItem] = [
      act("flowTableView.copyURL") { _, _ in pbCopy(f.url) }, act("appCommands.copyCurl", on: f.method != "CONNECT") { _, fl in copyCurl(fl, a) }, sub("flowMenu.mark", marks),
      act(f.comment != nil ? "flowMenu.comment.edit" : "flowMenu.comment.add") { _, fl in editComment(fl, a.ann) }, .separator, editAct("compose.entry.edit", .original, on: eMsg == nil, tip: eMsg)]
    if eMsg == nil, CE.effectiveAvailable(f) { items.append(editAct("compose.edit.variant.effective", .effective, on: CE.edit(f, variant: .effective) == nil)) }
    items += [
      act("compose.entry.replay", on: rMsg == nil, tip: rMsg ?? L("compose.entry.replay.help")) { if CE.replay($1) == nil { $0.openComp(ComposeDraft(from: $1), true) } },
      act("repeat.entry.menu", on: a.canRepeat(flow: f), tip: rMsg) { _, fl in a.beginRepeat(flow: fl) }]
    var seen: Set<String> = []
    for r in [eMsg, rMsg].compactMap({ $0 }) where seen.insert(r).inserted { items.append(.note(r)) }
    items += [.separator, act(appPin ? "flowTableView.unpinApp" : "flowTableView.pinApp", on: cli != nil) { _, _ in if let cli { a.prefs.setPinned(!appPin, app: cli) } },
      act(hostPin ? "flowTableView.unpinHost" : "flowTableView.pinHost") { _, _ in a.prefs.setPinned(!hostPin, host: f.host) }, .separator, act("traffic.flowMenu.blockHost") { $0.doTraf($1, allow: false) },
      act("traffic.flowMenu.captureOnlyHost") { $0.doTraf($1, allow: true) },
      sub("traffic.flowMenu.throttleHost", NetworkPreset.allCases.map { pr in .init(title: TP.title(of: pr)) { [weak self] in if let self { doTraf(latest(f), throttle: pr) } } }), .separator,
      act(excl ? "sidebarView.enableHostDecryption" : "sidebarView.disableHostDecryption") { _, _ in a.setDec(!excl, f.host) }, .separator,
      act("rules.flowMenu.newRule", on: f.method != "CONNECT" && a.rulesEditor.canMutate) { me, _ in a.rSes.openSeed(RuleEditorDraft.fromFlow(f, kind: RuleKind.kindForNewDraft(selected: nil)))
        me.openEd() }, act("rules.mock.menu", on: a.canSaveResponseAsMock(flow: f), tip: a.responseMockBlockReason(flow: f)) { me, fl in a.saveMock(fl, { a.shell.showRules()
          me.openMain() }, { me.openEd() }) }, act("flowMenu.execute", on: f.state != .inProgress) { me, fl in if fl.state != .inProgress { a.executeNow([], [fl.id], me.m.visible.map(\.id), .selected) } }]
    ToolBarMenu.make(items, into: menu) }
  func pickCol(_ f: Flow) { if let o = cObs { nc.removeObserver(o) }
    (cFID, cObs, cTok) = (f.id, nil, ColorPanelOwnership.shared.claim())
    let p = NSColorPanel.shared
    p.setTarget(self)
    p.setAction(#selector(colChg(_:)))
    p.showsAlpha = false
    if let h = f.manualMark?.background, h.count == 7, h.first == "#", let v = Int(h.dropFirst(), radix: 16) { p.color = NSColor(srgbRed: CG((v >> 16) & 255) / 255, green: CG((v >> 8) & 255) / 255, blue: CG(v & 255) / 255, alpha: 1) }
    cObs = nc.addObserver(forName: NSWin.willCloseNotification, object: p, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.relColor() } }
    p.orderFront(nil) }
  func relColor() { if let o = cObs { nc.removeObserver(o) }
    (cObs, cFID) = (nil, nil)
    if let t = cTok { cTok = nil
      ColorPanelOwnership.shared.release(t) } }
  @objc func colChg(_ s: NSColorPanel) { guard let id = cFID, let h = MKP.hex(from: s.color), m.collection.flow(id: id)?.manualMark?.background.uppercased() != h else { return }
    app.ann.markCustom(hex: h, flowID: id) }
  func doTraf(_ f: Flow, allow: Bool = false, throttle: NetworkPreset? = nil) { let t = app.traffic, norm = HostPattern.normalizedUserPattern(f.host)
    func errAlert(_ e: TrafficPolicyError) { Panel.alert(L("traffic.flowMenu.failedTitle"), TP.message(for: e), .warning, [L("common.close")]) }
    if let pr = throttle { if let norm { t.policy.conditions.hostRules.filter { $0.hostPattern == norm && $0.port == nil }.forEach { t.removeHostCondition($0.id) } }
      if case .failure(let e) = t.addHostCondition(host: f.host, port: nil, selection: .preset(pr)) { errAlert(e) } else { t.setConditionsEnabled(true) }
      return }
    if let e = norm.flatMap({ p in (allow ? t.policy.allowEntries : t.policy.blockEntries).first { $0.matcher == RuleMatcher(hostPattern: p) } }) { t.setEntryEnabled(e.id, enabled: true) }
    else if case .failure(let e) = (allow ? t.addAllow(host: f.host, port: nil).map { _ in () } : t.addBlock(host: f.host, port: nil, scheme: nil, method: nil, pathPrefix: nil).map { _ in () }) { errAlert(e)
      return }
    if allow { t.setAllowEnabled(true)
      app.goTraf(.allow)
      os?() } else { t.setBlockEnabled(true) } }
}
@MainActor struct TableMetrics {
  let txtF, numF, badgeF: NSFont, rowH, iconSz: CG, gen: Int
  init(_ sz: Int, _ mono: Bool, _ gen: Int) { let s = CG(sz)
    txtF = mono ? .monospacedSystemFont(ofSize: s, weight: .regular) : .systemFont(ofSize: s)
    numF = mono ? txtF : .monospacedDigitSystemFont(ofSize: s, weight: .regular)
    badgeF = .monospacedSystemFont(ofSize: max(s - 1, 9), weight: .medium)
    let lh = ceil(txtF.ascender - txtF.descender + txtF.leading)
    (rowH, iconSz, self.gen) = (lh + 7, lh + 2, gen) }
}
final class FlowTextCell: NSTableCellView {
  var gen = -1, iconSz: CG = 16
  var markFG: NSColor? { didSet { syncCol() } }
  override var backgroundStyle: NSView.BackgroundStyle { didSet { if backgroundStyle != oldValue { syncCol() } } }
  func syncCol() { textField?.textColor = backgroundStyle == .emphasized ? .labelColor : markFG ?? .labelColor }
  convenience init(_ id: UIID, _ hasImg: Bool) { self.init(frame: .zero)
    identifier = id
    let f = NSTextField(labelWithString: "")
    (f.usesSingleLineMode, f.maximumNumberOfLines, textField) = (true, 1, f)
    addSubview(f)
    if hasImg { let im = NSImageView()
      (im.imageScaling, imageView) = (.scaleProportionallyUpOrDown, im)
      addSubview(im) } }
  override func layout() { super.layout()
    var x: CG = 2
    if let im = imageView { im.frame = NSRect(x: x, y: floor((bounds.height - iconSz) / 2), width: iconSz, height: iconSz)
      x += iconSz + 5 }
    if let f = textField { let h = ceil(f.intrinsicContentSize.height)
      f.frame = NSRect(x: x, y: floor((bounds.height - h) / 2), width: max(0, bounds.width - x - 2), height: h) } }
  func style(_ font: NSFont, _ lb: NSLineBreakMode, _ m: TableMetrics) { guard gen != m.gen || textField?.lineBreakMode != lb else { return }
    (gen, iconSz) = (m.gen, m.iconSz)
    if let f = textField { (f.font, f.lineBreakMode) = (font, lb) }
    needsLayout = true }
}
final class FlowBadgeCell: NSTableCellView {
  var text = "", tc: NSColor = .labelColor, fc: NSColor = .clear, font: NSFont = .systemFont(ofSize: NSFont.smallSystemFontSize)
  override var backgroundStyle: NSView.BackgroundStyle { didSet { if backgroundStyle != oldValue { needsDisplay = true } } }
  convenience init(_ id: UIID) { self.init(frame: .zero)
    identifier = id }
  func configure(_ t: String, _ tone: BadgeTone, _ f: NSFont) { let ntc = Pal.text(for: tone), nfc = Pal.badgeFill(for: tone)
    guard t != text || ntc != tc || nfc != fc || f != font else { return }
    (text, tc, fc, font) = (t, ntc, nfc, f)
    needsDisplay = true }
  override func draw(_ dirtyRect: NSRect) { guard !text.isEmpty else { return }
    let em = backgroundStyle == .emphasized, lbl = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: em ? NSColor.alternateSelectedControlTextColor : tc])
    let sz = lbl.size(), h = ceil(sz.height) + 2, w = min(ceil(sz.width) + 12, bounds.width - 4), b = NSRect(x: 2, y: floor(bounds.midY - h / 2), width: w, height: h)
    (em ? NSColor.alternateSelectedControlTextColor.withAlphaComponent(0.2) : fc).setFill()
    NSBezierPath(roundedRect: b, xRadius: 4, yRadius: 4).fill()
    lbl.draw(with: NSRect(x: b.minX + 6, y: b.minY + 1, width: b.width - 12, height: ceil(sz.height)), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]) }
}
final class FlowSymbolCell: NSTableCellView {
  convenience init(_ id: UIID, _ pt: CG?) { self.init(frame: .zero)
    identifier = id
    let im = NSImageView()
    (im.symbolConfiguration, im.imageAlignment, im.autoresizingMask, imageView) = (pt.map { .init(pointSize: $0, weight: .regular) } ?? .init(scale: .small), .alignCenter, [.width, .height], im)
    addSubview(im) }
  func show(_ sym: String?, _ tint: NSColor, _ a11y: String?) { if let iv = imageView { (iv.image, iv.contentTintColor) = (sym.flatMap { nsSym($0, a11y) }, tint) } }
}
final class MarkedRowView: NSTableRowView {
  static let identifier = UIID("MarkedRowView")
  var markFill: NSColor? { didSet { if markFill != oldValue { needsDisplay = true } } }
  var isPaused = false { didSet { if isPaused != oldValue { needsDisplay = true } } }
  convenience init(reusable: Bool) { self.init(frame: .zero)
    if reusable { identifier = Self.identifier } }
  func apply(_ flow: Flow?, isPaused: Bool = false) { (markFill, self.isPaused, toolTip) = (flow?.displayMark.map { MKP.rowBackground(for: $0) }, isPaused, flow.flatMap { FAP.tooltip(for: $0) }) }
  override func drawBackground(in r: NSRect) { super.drawBackground(in: r)
    if let f = isPaused ? SS.nsColor(.paused) : markFill { f.setFill()
      r.fill(using: .sourceOver) } }
}
struct MainWindow: View {
  static let insTabs: [InspectorTab] = [.overview, .requestDetails, .rules]
  static let chips: [[QuickFilterChip]] = [[.all, .http, .https, .websocket], [.json, .form, .xml, .javascript, .css, .graphql, .document, .media, .other]]
  static let methods = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]
  static let statuses: [StatusClass] = [.success, .redirect, .clientError, .serverError, .failed]
  let app: AM
  @Bindable var flows: FLM
  @Environment(\.openSettings) var os
  @Environment(\.openWindow) var ow
  @FocusState var sideFoc: Bool
  @FocusState var barFoc: Bool
  @GestureState var splitOff: CG = 0
  @State var ui = (runID: UUID?.none, cur: false, hov: false, drag: false, filt: false, cmt: false)
  @State var mon = ResourceMonitor()
  func shownTab(_ t: InspectorTab) -> InspectorTab { Self.insTabs.contains(t) ? t : .overview }
  func clampW(_ tot: CG, _ d: CG) -> CG { let r = SS.inspectorWidthRange
    return min(max(CG(app.shell.inspector.width) - d, r.lowerBound), max(r.lowerBound, min(r.upperBound, tot - 360))) }
  func setCur(_ on: Bool) { guard on != ui.cur else { return }
    if on { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
    ui.cur = on }
  var body: some View { let sh = app.shell, q = app.bpQ
    hBox(0) { rail(sh)
      if sh.page == .compose { ComposeView(app: app, flows: flows) }
      else { if sh.inspector.sourceBarVisible { SourceBar(app: app, flows: flows, foc: $sideFoc).w(SS.sourceBarWidth).bg(.sidebar)
          div }
        tPage }
    }.frame(minWidth: 1040, minHeight: 520).toolbar { ToolbarItem(placement: .principal) { pStat }
        ToolbarItemGroup(placement: .primaryAction) { Button(L("rules.toolbar.title"), systemImage: "list.bullet.rectangle.portrait") { sh.showRules() }.help(L("rules.toolbar.help"))
          let c = q.pendingCount, l = c > 0 ? Lf("breakpoints.toolbar.pending", c) : L("breakpoints.toolbar.title")
          Button { if let f = q.pausedFlowIDs.first { flows.selectedID = f }
            sh.focusRequestDetails() } label: { hBox(4) { sf(c > 0 ? "pause.circle.fill" : "pause.circle")
              if c > 0 { Text(verbatim: "\(c)").fCap.mDig.semi.padH(5).col(Pal.textColor(for: .pending)).pill(Pal.badgeFillColor(for: .pending)) } }
          }.lbl(l, help: c > 0 ? l : L("breakpoints.toolbar.help")) } }.onChange(of: q.pausedFlowIDs, initial: true) { flows.pausedFlowIDs = q.pausedFlowIDs
        q.selectFlow(flows.selectedID) }.onCh(flows.selectedID) { q.selectFlow(flows.selectedID) }
      .focusedSceneValue(\.mainCmds, MainCmds(flows: flows, exportHAR: expHAR, copyCurl: { if let f = flows.selectedFlow, f.method != "CONNECT" { copyCurl(f, app) } }, focSide: { sh.setSourceBarVisible(true)
        Task { await Task.yield()
          sideFoc = true } })).lAlert("breakpoints.clear.title", bindOn({ flows.clearConf.pausedTicketCount != nil }), "breakpoints.clear.message", flows.clearConf.pausedTicketCount ?? 0) {
        aBtn("breakpoints.clear.confirm", .destructive) { await flows.clearConf.confirm() }
        lBtn("common.cancel", .cancel) { flows.clearConf.dismiss() } }.lAlert("mainWindow.systemProxyQuestion", Bindable(app).askProxy, "mainWindow.trustWarning") { lBtn("mainWindow.installCertificate") { app.askProxy = false
          app.openCert()
          os() }
        lBtn("mainWindow.enableAnyway") { app.askProxy = false
          Task { await app.setSysProxy(true) } }
        lBtn("common.cancel", .cancel) { app.askProxy = false } }.sheet(item: Bindable(app).pendingRepeat) { RepeatSheet(m: $0.model) } }
  func rail(_ sh: MainShellModel) -> some View { func btn(_ sym: String, _ k: String, _ hk: String? = nil, _ sel: Bool, _ a: @escaping Act) -> some View {
      pBtn(a) { sf(sym).fnt(16).fg(sel ? .accent : .textSecondary).sq(32).bgRR(sel ? sc(.accentSoft) : .clear).contentShape(rr()) }.lbl(L(k), help: hk.map(L)).aSel(sel) }
    return vBox(4) { ForEach(ShellPage.allCases) { p in btn(p.icon, p.titleKey, p == .traffic ? "shell.rail.help.traffic" : "shell.rail.help.compose", sh.page == p) { sh.page = p } }
      sp(0)
      btn("gearshape", "shell.rail.settings", nil, false) { os() }
    }.pad(.vertical, 8).w(SS.railWidth).frame(maxHeight: .infinity).bg(.sidebar).line(.trailing).aBox.aL("shell.rail.label") }
  var pStat: some View { let port = app.listeningPort, paused = port != nil && !app.recording
    let dot: Color = port == nil ? (app.starting ? Pal.neutralColor : app.isRetryingPortBind ? .pend : .fail) : (paused ? Pal.neutralColor : .ok)
    return hBox(6) { Circle().fill(dot).sq(8)
      if let port, !paused { let t = Lf("mainToolbar.listening", appName, "\(app.listenHost):\(port)")
        Text(t).help(t) }
      else { Text(appName).semi
        Text("·").foregroundStyle(.tertiary)
        if port != nil { lTxt("mainToolbar.recordingPaused") } else if app.starting { lTxt("mainToolbar.starting").sec }
        else { let r = app.portError ?? L("mainToolbar.proxyStopped")
          Text(r).truncationMode(.tail).help(r) } }
    }.fCall.line1.col(paused ? .secondary : .primary).padH(12).frame(minWidth: 240, maxWidth: 420) }
  var tPage: some View { let sh = app.shell, table = FlowTableView(model: flows, app: app, revision: flows.revision, style: FlowTableStyle(app.prefs), selectedID: $flows.selectedID) { _ in sh.focusRequestDetails() }
    return vBox { if let m = app.lastError { xBanner(Sym.warn, .yellow, bg: .yellow.opacity(0.15), m) { app.lastError = nil } }
      if let m = app.notice { xBanner("info.circle.fill", .blue, m) { app.notice = nil } }
      if !app.isCATrusted { banner("lock.trianglebadge.exclamationmark", .orange) { lTxt("mainWindow.certificateRequired", appName).wide
        lBtn("mainWindow.installCertificate") { app.openCert()
          os() } } }
      if app.showsRulesUpgradeBanner { banner(Sym.sync, .accentColor) { lTxt("rules.upgrade.banner").wide
        lBtn("rules.upgrade.banner.open") { sh.showRules() }
        iconAct("xmark", "rules.upgrade.banner.dismiss", app.dismissRulesUpgradeBanner) } }
      exBan
      tBar
      if sh.inspector.isCollapsed { table }
      else if app.prefs.contentLayout == .vertical { VSplitView { table.minH(120)
        inspector.minH(200) } }
      else { GeometryReader { g in hBox(0) { table.maxW(.infinity)
        sc(.separator).w(1).padH(2).hit.onHover { ui.hov = $0
            setCur($0 || ui.drag) }.onDisappear { (ui.drag, ui.hov) = (false, false)
            setCur(false) }.gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global).updating($splitOff) { v, s, _ in s = v.translation.width }.onChanged { _ in ui.drag = true
              setCur(true) }.onEnded { v in ui.drag = false
              setCur(ui.hov)
              sh.setWidth(Double(clampW(g.size.width, v.translation.width))) }).noA11y
        inspector.w(clampW(g.size.width, splitOff)) } } }
      sBar }.frame(minWidth: 820) }
  var tBar: some View { let rec = app.recording, recLbl = L(rec ? "appCommands.pauseRecording" : "mainToolbar.resumeRecording"), fl = L("trafficToolbar.filter"), sl = L("trafficToolbar.search"), f = flows.filter
    let ac = [!f.methods.isEmpty, !f.statusClasses.isEmpty, !f.contentKinds.isEmpty, !f.protocols.isEmpty, f.hasMark, f.rulesModified, !f.commentContains.trm.isEmpty, f.includeHidden, f.ids != nil].filter { $0 }.count
    return vBox { TabStrip(tabs: [0], sel: .constant(0), title: { _ in L("trafficTab.all") },
        trail: AnyView(sqBtn("sidebar.right", L(InspectorTabStripPolicy.toggleLabelKey(isCollapsed: app.shell.inspector.isCollapsed))) { app.shell.toggleCollapsed() }))
      hBox { sqBtn(rec ? "pause.fill" : "record.circle", recLbl, help: rec ? L("mainToolbar.pauseHelp") : recLbl, tint: sc(rec ? .textPrimary : .failure)) { app.setRecording(!rec) }
        Button { ui.filt.toggle() } label: { hBox(4) { sf("line.3.horizontal.decrease")
            Text(fl)
            if ac > 0 { Text("\(ac)").mDig.col(.accentColor) }
            sf(Sym.down).icoSm }.col(ac > 0 ? .accentColor : sc(.textPrimary))
        }.buttonStyle(BtnStyle(.outline)).a11y(fl).aVal(ac > 0 ? "\(ac)" : "").pop($ui.filt) { fPop }
        if let t = QF.ruleMatchesTitle(f) { pBtn({ flows.clearRuleMatches() }) { hBox(4) { Text(t)
            sf("xmark.circle.fill") }.pad(7, 2).bgRR(Color.accentColor.opacity(0.18), 5).hit }.lblK("quickFilterBar.clearRuleMatches") }
        sp(8)
        sysProxyToggle(app)
        hBox(4) { sf("magnifyingglass").icoSm.muted.noA11y
          TextField(sl, text: $flows.filter.text, prompt: Text(sl)).flat.fnt(12).focused($barFoc).a11y(sl) }.fBox(h: icSide, hP: 6).w(200)
        icMenu("trash", L("trafficToolbar.clear"), help: L("mainToolbar.clearHelp")) { lBtn("trafficToolbar.clearAll") { flows.reqClear() } }
        icMenu("ellipsis", L("trafficToolbar.more")) { lTog("appCommands.autoSelectLatest", $flows.autoSelectsLatest)
          lBtn("appCommands.exportHAR", expHAR)
          div
          layoutPick(bind({ app.prefs.contentLayout }, { app.prefs.contentLayout = $0 })).pickerStyle(.inline)
          bTog("trafficToolbar.showComments", { app.prefs.showCommentColumn }, { app.prefs.showCommentColumn = $0 }) }
      }.padH(10).h(36).bg(.toolbar).line(.bottom).background { Button("") { barFoc = true }.key("f").opacity(0).noA11y.noHit } } }
  var fPop: some View { let sel = flows.quickSel, f = flows.filter, active = QF.moreFilterCount(f), cl = L("quickFilterBar.commentPopoverTitle")
    func mem<T: Hashable & Sendable>(_ x: T, _ b: Bind<Set<T>>) -> Bind<Bool> { bind({ b.wrappedValue.contains(x) }, { if $0 { b.wrappedValue.insert(x) } else { b.wrappedValue.remove(x) } }) }
    return vCol(10) { hTop { vCol(6) { eachI(Self.chips) { _, row in LazyVGrid(columns: [GridItem(.adaptive(minimum: 60), spacing: 2, alignment: .leading)], spacing: 2) { forEach(row) { c in let on = sel.contains(c)
              pBtn({ flows.toggleChip(c) }) { Text(c.title).col(on ? Color(nsColor: .windowBackgroundColor) : .primary).pad(7, 2).bgRR(on ? Color.primary : .clear, 5).hit } } } } }
        Menu { lSec("quickFilterBar.method") { forEach(Self.methods) { Toggle($0, isOn: mem($0, $flows.filter.methods)) } }
          lSec("quickFilterBar.status") { forEach(Self.statuses) { Toggle($0.title(), isOn: mem($0, $flows.filter.statusClasses)) } }
          lSec("quickFilterBar.annotations") { lTog("quickFilterBar.hasMark", $flows.filter.hasMark)
            lTog("quickFilterBar.rulesModified", $flows.filter.rulesModified)
            lBtn("quickFilterBar.commentContains") { ui.cmt = true } }
          if active > 0 { div
            if !f.methods.isEmpty || !f.statusClasses.isEmpty { lBtn("quickFilterBar.clearMethodStatus") { (flows.filter.methods, flows.filter.statusClasses) = ([], []) } }
            if f.hasMark || f.rulesModified || !f.commentContains.isEmpty { lBtn("quickFilterBar.clearAnnotations") { QF.clearAnnotationFilters(&flows.filter) } } }
        } label: { Label(active > 0 ? Fmt.moreFilters(active) : L("quickFilterBar.moreFilters"), systemImage: active > 0 ? "line.3.horizontal.decrease.circle.fill" : "ellipsis") }
          .labelStyle(.iconOnly).iconMenu.help(L("quickFilterBar.moreFiltersHelp")).pop($ui.cmt) { vCol { Text(cl)
            TextField("", text: $flows.filter.commentContains).a11y(cl).rnd.w(220).onSubmit { ui.cmt = false } }.pad(12) }
      }.fCall
      div
      lTog("trafficToolbar.filter.showHidden", $flows.filter.includeHidden) }.pad(12).w(380) }
  var inspector: some View { let sw = app.rSw, sl = L("rules.tab.switch"), tab = shownTab(app.shell.inspector.tab)
    return vBox { TabStrip(tabs: Self.insTabs, sel: bind({ tab }, { app.shell.selectTab($0) }), title: { L($0.titleKey) }, icon: { $0.icon },
        acc: { $0 == .rules ? AnyView(Toggle(sl, isOn: bind({ sw.isOn }, { sw.setOn($0) })).capSw.lbl(sl)) : nil }, iconOnly: true)
      switch tab {
      case .rules: RulesTab(app: app, flows: flows) { ow(id: ProxyWomanApp.ruleWinID) }
      case .overview: if let f = flows.selectedFlow { overview(f) } else { lTxt("inspector.empty").sec.fill }
      case .requestDetails:
        if let f = flows.selectedFlow { let q = app.bpQ
          if let t = q.ticket(forFlow: f.id), let ed = q.editor(for: t.id) { BPInspector(q: q, ed: ed, flows: flows, rules: app.rulesEditor).id(ed.id) }
          else if let end = q.ended(forFlow: f.id) {
            vBox { xBanner("exclamationmark.circle.fill", .pend, L(end == .timedOut ? "breakpoints.inspector.ended.timedOut" : "breakpoints.inspector.ended.aborted")) { q.acknowledgeEnded(forFlow: f.id) }
              FlowDetail(flow: f, app: app).id(f.id) }
          } else { FlowDetail(flow: f, app: app).id(f.id) }
        } else { lTxt("inspector.empty").sec.fill } }
    }.bg(.content) }
  func overview(_ f: Flow) -> some View { let secs = FlowOverviewPresentation.sections(for: f, ruleName: app.ruleName, use24Hour: app.prefs.use24HourTime, cardIndex: app.cardIdx)
    return vScr(14) { ForEach(secs) { sec in vCol(6) { Text(sec.title).font(.subheadline.weight(.semibold)).muted
      vCol(4) { eachI(sec.rows) { _, r in let tone: Color = switch r.tone { case .failure: sc(.failure) case .success: .ok case .pending: .pend case .neutral, nil: sc(.textPrimary) }
        hBase { if !r.title.isEmpty { Text(r.title).muted.w(84, .trailing) }
          Text(r.value).col(tone).copy.wide }.fCall.aMix } } } } }.pad(12) }
  @ViewBuilder var exBan: some View { let run = app.executeRunner
    if let b = ExecuteRunBanner.of(phase: run.phase, canUndo: run.canUndoLastRun, dismissedRunID: app.shell.dismissedExecuteRunID) {
      let sym = switch b.state { case .running: "play.circle.fill" case .finished: Sym.ok case .cancelled: "stop.circle.fill" }
      let curID: UUID? = switch b.state { case .running: nil case .finished(let id, _, _), .cancelled(let id, _, _): id }
      banner(sym, sc(.accent), bg: sc(.accentSoft)) { Text(b.text()).wide.accessibilityAddTraits(.updatesFrequently)
        if case .running = b.state { lBtn("execute.runBanner.stop") { run.cancel() } }
        else { if b.canUndo { lBtn("execute.runBanner.undo") { run.undoLastRun() } }
          if b.canShowDetails { lBtn("execute.runBanner.details") { ui.runID = curID } }
          iconAct("xmark", "execute.runBanner.dismiss") { if let curID { app.shell.dismissedExecuteRunID = curID } } }
      }.aBox.sheet(bindOn({ if case .finished(let s) = run.phase { ui.runID == s.runID } else { false } }, dismiss: { ui.runID = nil })) { if case .finished(let sum) = run.phase {
          sheetBox(L("execute.summary.title"), pad: 16) { vScr(3) { eachI(ExecuteSummaryPresentation.lines(sum, ruleName: app.ruleName)) { Text($1) } }.copy
          } act: { lBtn("execute.runBanner.dismiss") { ui.runID = nil }.escKey }.frame(minWidth: 420, minHeight: 300) } } } }
  var sBar: some View { hBox(12) { hBox { ForEach(app.traffic.badges) { b in let l = Text(b.title).fCap.fontWeight(.medium).line1.pad(6, 2).col(.pend).pill(Color.pend.opacity(0.15))
        if let tab = b.tab { pBtn({ app.goTraf(tab)
          os() }) { l }.help(b.help + "\n" + L("traffic.status.openHint")) } else { l.help(b.help) } } }.wide
      hBox(10) { lTxt("statusBar.count", flows.visible.count)
        if let id = flows.selectedID, flows.visible.index(ofID: id) != nil { lTxt("statusBar.selected", 1) } }.mDig.fix
      hBox(10) {
        if app.prefs.showResourceUsage { Text("· \(Fmt.size(mon.residentBytes)) ↑ \(Fmt.rate(mon.rate.up)) ↓ \(Fmt.rate(mon.rate.down))").mDig.fix
          .help(L("statusBar.resourceUsageHelp")).task { await mon.run { app.rt.srv.trafficTotals() } } }
        sysProxyToggle(app, dot: true) }.frame(maxWidth: .infinity, alignment: .trailing)
    }.fnt(11).muted.line1.padH(10).h(24).bg(.toolbar).line(.top) }
  func expHAR() { app.notice = nil
    let vis = flows.visible, st = app.store, hid = flows.filter.includeHidden ? 0 : flows.hiddenCount
    guard !vis.isEmpty, let u = Panel.modal(Panel.save([ut("har", .json)], "\(appName)-\(fmtDate(.now, "yyyyMMdd-HHmmss", posix: true)).har")) else { return }
    Task { do { try await bgTask {
        let d = try HARExporter.export(vis, creatorName: appName, creatorVersion: appVer, webSocketSummaryForFlow: { f in st.webSocketToken(flowID: f.id).flatMap { st.webSocketHARSummary(token: $0) } }) { body, enc in
          let r = BodyDecoder.decode(body, contentEncoding: enc)
          return r.error == nil && r.encoding != nil ? r.data : nil }
        try d.write(to: u, options: .atomic) }
      if hid > 0 { app.notice = Lf("mainWindow.exportExcludedHidden", hid) }
    } catch { app.lastError = Lf("mainWindow.exportHARFailed", error.msg) } } }
}
struct SourceBar: View {
  struct Row: Identifiable {
    enum Icon { case sym(String), app(String) }
    enum Menu { case app(String), host(String) }
    let id: SB, title: String, icon: Icon
    var count: Int? = nil, par: SB? = nil, dep = 0, exp = false, on = true, menu: Menu? = nil }
  let app: AM, flows: FLM
  var foc: FocusState<Bool>.Binding
  @State var ui = (sel: SB?.none, exp: Set<SB>([.pinned]), q: "")
  @FocusState var onFoc: Bool
  var body: some View { let rows = mkRows()
    ScrollViewReader { proxy in ScrollView { LazyVStack(alignment: .leading, spacing: 2) { lTxt("sourceBar.title").fnt(12, .semibold).muted.pad(.top, 10).pad(.bottom, 4).padH(6).accessibilityAddTraits(.isHeader)
        ForEach(rows) { rowV($0) } }.padH(6).pad(.bottom, 10)
      }.focusable().focusEffectDisabled().focused($onFoc).onMoveCommand { dir in let d: SidebarNavigation.Direction? = switch dir { case .up: .up case .down: .down case .left: .left case .right: .right @unknown default: nil }
        if let d { nav(d, rows) }
      }.onKeyPress(keys: [.return, .space]) { _ in nav(.activate, rows)
        return .handled }.onCh(cur) { proxy.scrollTo($0) }
    }.safeAreaInset(edge: .bottom, spacing: 0) { vBox { div
      lFld("appCommands.filter", $ui.q, "sidebarView.filterShortcut").focused(foc).rnd.sm.pad(10, 7) } } }
  func mkRows() -> [Row] { let t = flows.sourceTally, p = app.prefs, appG = flows.appGroups, hostG = flows.hostGroups, ex = ui.exp
    func r(_ id: SB, _ title: String, _ icon: Row.Icon, _ c: Int? = nil, _ par: SB? = nil, _ dep: Int = 0, exp: Bool = false, on: Bool = true, menu: Row.Menu? = nil) -> Row {
      Row(id: id, title: title, icon: icon, count: c, par: par, dep: dep, exp: exp, on: on, menu: menu) }
    func host(_ id: SB, _ par: SB, _ d: Int = 1, _ h: String, _ c: Int, on: Bool = true) -> Row { r(id, h, .sym("globe"), c, par, d, on: on, menu: .host(h)) }
    func cnt(_ gs: [GroupCount], _ n: String) -> Int { gs.first { $0.name == n }?.count ?? 0 }
    func hosts(_ xs: [GroupCount], _ par: SB, _ mk: (String) -> SB) -> [Row] { xs.filter { match($0.name) }.map { host(mk($0.name), par, 1, $0.name, $0.count) } }
    var rows = [r(.all, L("sourceBar.all"), .sym("tray.full"), t.allCount), r(.pinned, L("sidebarView.pinned"), .sym("pin"), exp: true)]
    if ex.contains(.pinned) { rows += p.pinnedApps.filter(match).map { let c = cnt(appG, $0)
        return r(.pinnedApp($0), SB.appDisplayName($0), .app($0), c, .pinned, 1, on: c > 0, menu: .app($0)) }
      rows += p.pinnedHosts.filter(match).map { let c = cnt(hostG, $0)
        return host(.pinnedHost($0), .pinned, 1, $0, c, on: c > 0) } }
    rows.append(r(.apps, L("sidebarView.apps"), .sym("square.grid.2x2"), appG.count, exp: true))
    if ex.contains(.apps) { for a in appG where match(a.name) { let it = SB.app(a.name)
        rows.append(r(it, SB.appDisplayName(a.name), .app(a.name), a.count, .apps, 1, exp: true, menu: .app(a.name)))
        if ex.contains(it) { rows += flows.hostGroups(ofApp: a.name).map { host(.appHost(app: a.name, host: $0.name), it, 2, $0.name, $0.count) } } } }
    rows.append(r(.hosts, L("sidebarView.domains"), .sym("globe"), hostG.count, exp: true))
    if ex.contains(.hosts) { rows += hosts(hostG, .hosts) { .host($0) } }
    rows += [r(.marked, L("sourceBar.marked"), .sym("flag"), t.markedCount), r(.hidden, L("sourceBar.hidden"), .sym("eye.slash"), t.hiddenCount),
      r(.undecrypted, L("sourceBar.undecrypted"), .sym("lock.open"), t.undecryptedCount, exp: true)]
    if ex.contains(.undecrypted) { rows += hosts(t.undecryptedHosts, .undecrypted) { .undecryptedHost($0) } }
    return rows }
  func rowV(_ r: Row) -> some View { let sel = cur == r.id, exp = ui.exp.contains(r.id)
    return hBox(2) { if r.exp { pBtn({ ui.exp.toggle(r.id) }) { sf(exp ? Sym.down : Sym.right).fnt(10, .semibold).muted.sz(14, SS.rowHeight).hit }.focusable(false).a11y(r.title) }
      else { Color.clear.sz(14, 1) }
      pBtn({ select(r.id)
        onFoc = true }) { hBox(5) { switch r.icon {
          case .sym(let n): sf(n).w(16).muted
          case .app(let n): Image(nsImage: IconCache.shared.icon(for: flows.execPath(n))).resizable().sq(16) }
          Text(r.title).line1
          sp(4)
          if let c = r.count { Text(c, format: .number).mDig.muted }
        }.fnt(12, sel ? .medium : .regular).fg(.textPrimary).padH(6).minH(SS.rowHeight).hit.bgRR(sel ? sc(.selection) : .clear)
      }.focusable(false).off(!r.on).lbl(r.count.map { Lf("sourceBar.count.accessibility", r.title, $0) } ?? r.title, help: r.title).aSel(sel)
    }.pad(.leading, CG(r.dep) * 14).id(r.id).contextMenu { if let m = r.menu { let p = app.prefs, pin = switch m { case .app(let n): p.isPinned(app: n) case .host(let h): p.isPinned(host: h) }
        lBtn(pin ? "sidebarView.unpin" : "sidebarView.pin") { switch m { case .app(let n): app.prefs.setPinned(!pin, app: n) case .host(let h): app.prefs.setPinned(!pin, host: h) } }
        if case .host(let h) = m { let ex = app.settings.decryption.hasActiveExactExclusion(for: h)
          lBtn(ex ? "sidebarView.enableHostDecryption" : "sidebarView.disableHostDecryption") { app.setDec(!ex, h) } } } } }
  var cur: SB { let f = flows.filter
    return ui.sel.flatMap { $0.scope == f.scope && $0.source == f.source ? $0 : nil } ?? SB.item(for: f) }
  func select(_ it: SB) { ui.sel = it
    flows.editF { it.apply(to: &$0) } }
  func nav(_ dir: SidebarNavigation.Direction, _ rows: [Row]) { let nav = rows.map { SidebarNavigationRow(id: $0.id, parent: $0.par, canExpand: $0.exp, isExpanded: ui.exp.contains($0.id), isEnabled: $0.on) }
    switch SidebarNavigation.action(dir, selected: cur, rows: nav) {
    case .select(let i): select(i)
    case .expand(let i, let on): if on { ui.exp.insert(i) } else { ui.exp.remove(i) }
    case nil: break } }
  func match(_ n: String) -> Bool { let q = ui.q.trm
    return q.isEmpty || n.localizedCaseInsensitiveContains(q) || SB.appDisplayName(n).localizedCaseInsensitiveContains(q) }
}
extension Preferences { var viewerStyle: ViewerStyle { ViewerStyle(fontSize: Double(fontSize), monospaced: monospaced, wrapsLines: wordWrap, showsInvisibles: showInvisibles) } }
struct FlowDetail: View {
  let flow: Flow, app: AM
  @State var ui = (mod: false, wild: false, cmp: Flow?.none, diff: ExecuteDiffReport?.none)
  var body: some View { let disp = ui.mod ? flow.viewingExecuteOverlay() : flow, run = if case .running = app.executeRunner.phase { true } else { false }
    let _ = WebSocketDetailModelSlot.observesInvalidations(flow) ? app.wsHub.revision : 0
    let tok = app.store.webSocketToken(flowID: flow.id), sum = tok.flatMap { app.store.webSocketSummary(token: $0) }
    vBox { summaryBar(sum)
      if let b = ExecuteDetailBanner.of(flow) { hBox(10) { sf("play.circle.fill").col(.accentColor)
          if b.kind == .modified { lTxt("flowDetail.execute.banner").fCall
            segK("", $ui.mod, [(false, "flowDetail.execute.viewOriginal"), (true, "flowDetail.execute.viewModified")]).fix.aL(ui.mod ? "flowDetail.execute.showingModified" : "flowDetail.execute.showingOriginal")
            if b.canCompare { lBtn("flowDetail.execute.compare") { ui.cmp = flow } }
          } else { lTxt("flowDetail.execute.bannerRecordOnly").fCall }
          sp(0)
          lBtn("flowDetail.execute.undo") { _ = app.executeRunner.undoFlow(flow.id) }.off(run)
        }.pad(10, 5).wide.bg(.accentColor.opacity(0.1)) }
      div
      if let tok, let sum, FlowProtocol.of(disp, webSocketSummary: sum) == .websocket { WSSessionView(flow: disp, app: app, token: tok, summary: sum).id(tok) }
      else if disp.method == "CONNECT" { tunnelInfo(disp) } else { msgSplit(disp, app.prefs) }
    }.sheet(bindOn({ ui.cmp != nil }, dismiss: { ui.cmp = nil })) { if let snap = ui.cmp { sheetBox(L("executeDiff.title"), pad: 16) { if let rep = ui.diff { if rep.isEmpty { lTxt("executeDiff.noChanges").sec }
            else { vScr(14) { diffSec("executeDiff.request", rep.request)
              diffSec("executeDiff.response", rep.response) } }
          } else { spin }
        } act: { lBtn("rules.execute.close") { ui.cmp = nil }.escKey }.frame(minWidth: 420, idealWidth: 520, minHeight: 200, idealHeight: 320).task(id: snap.id) { ui.diff = nil
          let r = await bgCancel { ExecuteDiff.compare(snap) }
          if !cancelled { ui.diff = r } } } } }
  @ViewBuilder func diffSec(_ k: String, _ xs: [ExecuteDiffReport.Line]) -> some View { if !xs.isEmpty { vCol(4) { lTxt(k).font(.subheadline.weight(.semibold))
      eachI(xs) { Text($1.text).fCall.copy } } } }
  func summaryBar(_ ws: WebSocketSummary?) -> some View { let f = flow, diag = FlowDiagnostics(flow: f), badge = StatusBadge.of(f)
    let res = RulePresentation.resultLines(f.provenance.ruleMatches, ruleName: app.ruleName, cardIndex: app.cardIdx)
    let path = f.path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
    let port = ((f.scheme == "https" && f.port == 443) || (f.scheme == "http" && f.port == 80)) ? "" : ":\(f.port)"
    let q = f.path.firstIndex(of: "?").map { String(f.path[$0...]) } ?? ""
    func pill(_ t: String, _ tone: BadgeTone) -> some View { Text(t).fontWeight(.medium).col(Pal.textColor(for: tone)).pad(7, 2).bgRR(Pal.badgeFillColor(for: tone), 4) }
    return vCol(6) { hBox { pill(f.method, .neutral)
        pill(f.statusCode.map { "\($0)" + (f.statusReason.map { " " + $0 } ?? "") } ?? badge.text, badge.tone)
        if let uri = ws?.handshake.requestURI { Text(uri).col(.accentColor).line1(.middle) }
        else { (Text(f.scheme + "://").foregroundColor(.secondary) + Text(f.host + port + path).foregroundColor(.accentColor) + Text(q).foregroundColor(.secondary)).line1(.middle) }
        sp(0) }
      if let ws { lTxt(ws.handshake.assessment.localizationKey)
        if ws.handshake.assessment == .invalid || ws.handshake.assessment == .negotiationUnverified { lTxt("webSocket.attempted") }
        eachI(ws.handshake.diagnostics) { lTxt("webSocket.diagnostic", $1.code) } }
      Text(HTTPTransportPresentation.summary(f.transport)).sec.wrap
      if let fl = diag.failure { Label(Lf("detailSummaryBar.failure", fl), systemImage: Sym.warn).col(.fail) }
      forEach(TP.provenanceLines(for: f.provenance.tools)) { Label($0, systemImage: "slider.horizontal.3").sec }
      if let m = f.displayMark { hBox(6) { Circle().fill(swatchCol(m.background)).sq(10)
        Text(FAP.markLine(m))
        Text(FAP.markSourceLine(m)).sec } }
      if let c = f.comment { Text(FAP.commentLine(c)) }
      hBox(10) { Menu(L("flowMenu.mark")) { eachI(MKP.presets) { _, p in lBtn(p.localizationKey) { app.ann.mark(p, flowID: f.id) } }
          div
          lBtn("flowMenu.mark.clear") { app.ann.clearMark(flowID: f.id) }.off(f.manualMark == nil) }.mLess
        lBtn(f.comment == nil ? "flowMenu.comment.add" : "flowMenu.comment.edit") { editComment(f, app.ann) }.bLess }
      if !res.isEmpty { lTxt("flowDetail.rules.title").fontWeight(.medium)
        eachI(res) { _, r in Label(r.text, systemImage: r.tone == .applied ? "checkmark" : Sym.warnOut).col(r.tone == .applied ? .secondary : .pend) } }
      if ws == nil, let n = diag.note { Label(n, systemImage: Sym.info).sec }
    }.fnt(12, mono: true).copy.pad(10, 7).wide.bg(.ctrlBg) }
  func tunnelInfo(_ f: Flow) -> some View { let h = f.host, pt = app.pt, dec = app.settings.decryption, excl = !dec.shouldDecrypt(h), match = dec.excludedHosts.filter { HostPattern.matches($0, host: h) }
    let fail = if case .failed = f.state { true } else { false }
    let rk = fail ? "flowDetailView.connectionFailed" : !dec.enabled ? "flowDetailView.decryptionDisabled" : excl ? "flowDetailView.excludedHost" : pt.contains(h) ? "flowDetailView.certificatePinning" : "flowDetailView.tunnelNoContent"
    func enable() { var p = app.settings.decryption
      p.enableDecryption(for: h, passthrough: pt)
      app.setDec(p) }
    return vBox(12) { sf(fail ? Sym.warn : "lock.fill").font(.largeTitle).col(fail ? .fail : .secondary)
      lTxt(fail ? "flowDetailView.httpsFailed" : "flowDetailView.httpsEncrypted").fHead
      lTxt(rk).sec
      if excl { lBtn(dec.enabled ? "flowDetailView.enableDecryptionForHost" : "flowDetailView.enableDecryption") { if match.contains(where: { $0.contains("*") }) { ui.wild = true } else { enable() } } }
      else if pt.contains(h) { lBtn("flowDetailView.removePassthrough") { pt.remove(h) } }
      lTxt(fail ? "flowDetailView.retryAfterChange" : "flowDetailView.tunnelCannotDecrypt").fCap.sec
    }.pad(20).fill.confirmationDialog(L("flowDetailView.removeRulesQuestion"), isPresented: $ui.wild) { lBtn("flowDetailView.removeAndDecrypt", enable) } message: { let lf = ListFormatter()
      lf.locale = L10n.locale
      return lTxt("flowDetailView.matchingRules", lf.string(from: match) ?? "") } }
}
struct WSSessionView: View {
  let flow: Flow, app: AM, token: WebSocketSessionToken
  @State var slot = WebSocketDetailModelSlot()
  @State var msgs: Bool
  init(flow: Flow, app: AM, token: WebSocketSessionToken, summary: WebSocketSummary) { (self.flow, self.app, self.token) = (flow, app, token)
    _msgs = State(initialValue: [.verified, .opaqueExtension].contains(summary.handshake.assessment)) }
  var body: some View { vBox { segK("", $msgs, [(false, "webSocket.handshake"), (true, "webSocket.messages")]).pad(6)
      if msgs { if let m = slot.model { WSPane(m: m).id(ObjectIdentifier(m)) } else { sp } } else { msgSplit(flow, app.prefs) }
    }.onAppear { slot.activate(store: app.store, hub: app.wsHub, token: token) }.onDisappear { slot.deactivate() } }
}
struct MessagePane: View {
  enum Tab: String, Identifiable {
    case headers, query, body, cookies, setCookie, raw, tree, jwt
    var id: Self { self }
    var key: String { switch self {
      case .headers: "messagePane.tab.headers" case .query: "messagePane.tab.query" case .body: "messagePane.tab.body" case .cookies: "messagePane.tab.cookies"
      case .setCookie: "messagePane.tab.setCookie" case .raw: "messagePane.tab.raw" case .tree: "messagePane.tab.tree" case .jwt: "messagePane.tab.jwt" } } }
  struct BKey: Hashable, Sendable { var id: Int, req: Bool, sz: Int?, ct, enc: String?, tr: Bool }
  struct Loaded: Sendable { var key: BKey, prep: PreparedBody?, err: String?
    var isJSON: Bool { prep?.hasJSONTree == true } }
  let flow: Flow, req: Bool, prefs: Preferences
  @State var ui = (tab: Tab.headers, loaded: Loaded?.none, raw: String?.none)
  var hdrs: [HeaderField] { req ? flow.requestHeaders : flow.responseHeaders }
  var ref: BodyRef? { req ? flow.requestBody : flow.responseBody }
  var jwts: [DecodedJWT] { var v = hdrs.map { ($0.name, $0.value) }
    if req { v += MP.requestCookies(hdrs).map { ("Cookie: \($0.name)", $0.value) } + MP.queryItems(path: flow.path).map { ("Query: \($0.name)", $0.value) } }
    return JWTDecoder.find(in: v) }
  var key: BKey { BKey(id: flow.id, req: req, sz: ref?.size, ct: hdrs.value(for: "content-type"), enc: hdrs.value(for: "content-encoding"), tr: req ? flow.requestBodyTruncated : flow.responseBodyTruncated) }
  var loadKey: BKey? { !req || ui.tab == .body ? key : nil }
  nonisolated static func rawMsg(_ f: Flow, _ r: Bool) -> String { r ? RawMessage.request(f) : RawMessage.response(f) }
  var body: some View { let title = L(req ? "common.request" : "common.response"), base: [Tab] = req ? [.headers, .query, .body, .cookies, .raw] : [.headers, .body, .setCookie, .raw, .tree]
    vBox { HStack { Text(title).fHead
        sp
        icMenu("ellipsis.circle", Lf("messagePane.sideActions", title)) { lBtn("messagePane.copyAll") { let f = flow, r = req
            Task { pbCopy(await bgTask { Self.rawMsg(f, r) }) } } } }.pad(10, 6)
      hBox(3) { ForEach(jwts.isEmpty ? base : base + [.jwt]) { it in let on = ui.tab == it
          pBtn({ ui.tab = it }) { lTxt(it.key).fnt(12, on ? .semibold : .regular).pad(8, 4).bgRR(on ? Color.primary.opacity(0.08) : .clear, 5) }
            .off(it == .tree && (ui.loaded?.key != key || ui.loaded?.isJSON != true)).aSel(on) }
        sp(0) }.padH(6).pad(.bottom, 5)
      div
      content.fill
    }.bg(Color(nsColor: .textBackgroundColor)).task(id: loadKey) { ui.loaded = nil
      guard let k = loadKey, let ref else { return }
      let res: Loaded
      do { res = try await bgCancel { try Task.checkCancellation()
        let b = try ref.load(maxBytes: BodyView.displayLimit)
        try Task.checkCancellation()
        return Loaded(key: k, prep: try PreparedBody.prepare(data: b.data, contentType: k.ct, contentEncoding: k.enc, isTruncated: b.isTruncated, isCaptureTruncated: k.tr), err: nil) }
      } catch is CancellationError { return }
      catch { res = Loaded(key: k, prep: nil, err: error.msg) }
      guard !cancelled, loadKey == k else { return }
      ui.loaded = res
      if ui.tab == .tree && !res.isJSON { ui.tab = .body } } }
  @ViewBuilder var content: some View { let st = prefs.viewerStyle
    switch ui.tab {
    case .headers: NVTable(rows: hdrs.map { NameValue(name: $0.name, value: $0.value) }, style: st)
    case .query: NVTable(rows: MP.queryItems(path: flow.path), style: st)
    case .cookies: NVTable(rows: MP.requestCookies(hdrs), style: st)
    case .setCookie: NVTable(rows: MP.responseCookies(hdrs).map { NameValue(name: $0.name, value: ([$0.value] + $0.attributes).join("; ")) }, style: st)
    case .raw: Group { if let raw = ui.raw { RawTextView(text: raw, style: st) } else { ProgressView() } }.task(id: RawMessagePresentationKey(flow: flow, isRequest: req)) { ui.raw = nil
        let f = flow, isR = req, r = await bgTask { Self.rawMsg(f, isR) }
        if !cancelled { ui.raw = r } }
    case .jwt: jwtView(st)
    case .body, .tree:
      if ref == nil { lTxt(flow.state == .inProgress && !req ? "messagePane.receiving" : "common.empty").sec }
      else if let l = ui.loaded, l.key == key { if let e = l.err { lTxt("messagePane.readFailed", e).sec } else if let p = l.prep { BodyView(prepared: p, style: st, treeOnly: ui.tab == .tree).equatable().id(key) }
      } else { ProgressView() } } }
  func jwtView(_ st: ViewerStyle) -> some View { let fmt = Date.FormatStyle(date: .numeric, time: .standard)
    func box(_ k: String, _ j: String) -> some View { vCol(3) { lTxt(k).fCap.semi.sec
      Text(j).fnt(st.fontSize, mono: st.monospaced).copy.wide.pad(6).bgRR(Color.primary.opacity(0.04), 4) } }
    return vScr(14) { lLbl("jwt.notVerified", Sym.info).fCap.sec
      ForEach(jwts) { tok in vCol(6) { HStack { Text(tok.source).fHead
            if let a = tok.algorithm { Text(a).fCap.sec }
            sp
            lBtn("jwt.copyToken") { pbCopy(tok.token) }.sm }
          vCol(2) { if let d = tok.issuedAt { lTxt("jwt.issuedAt", d.formatted(fmt)) }
            if let d = tok.notBefore { lTxt("jwt.notBefore", d.formatted(fmt)) }
            if let d = tok.expiresAt { let exp = tok.isExpired()
              lTxt(exp ? "jwt.expired" : "jwt.expiresAt", d.formatted(fmt)).col(exp ? .red : .primary) } }.fCap
          box("jwt.header", tok.header)
          box("jwt.payload", tok.payload) }
        div } }.pad(10) }
}
struct NVTable: View {
  let rows: [NameValue], style: ViewerStyle
  var body: some View { ScrollView { vBox { row(L("messagePane.key"), L("messagePane.value")).semi.bg(.ctrlBg)
      div
      eachI(rows) { i, it in row(it.name, it.value).bg(i.isMultiple(of: 2) ? .clear : Color.primary.opacity(0.025)).contextMenu { lBtn("messagePane.copy") { pbCopy("\(it.name): \(it.value)") }
          lBtn("common.copyValue") { pbCopy(it.value) } }
        div }
      if rows.isEmpty { lTxt("messagePane.none").sec.padding() } } }.fnt(style.fontSize, mono: style.monospaced).copy }
  func row(_ n: String, _ v: String) -> some View { hTop(12) { Text(n).w(140, .leading)
    Text(v).wide.wrap }.pad(10, 5).wide }
}
struct WSPane: View {
  @Bindable var m: WebSocketViewModel
  @State var ui = (mode: WebSocketPayloadDisplayMode.hex, res: String?.none, act: Task<Void, Never>?.none, busy: false, sum: false)
  var pageLine: Text { lTxt("webSocket.pageCount", wsCnt(m.page.count), wsCnt(200), m.page.count) }
  var body: some View { vBox { pBtn({ ui.sum.toggle() }) { HStack { sf(Sym.info)
        pageLine
        sp }.fCap.sec }.padH(6).pad(.top, 3).pop($ui.sum) { summary.w(580).pad(6) }
      HStack { Menu(L("webSocket.filters")) { fItems([WebSocketDirection.clientToServer, .serverToClient], \.localizationKey, m.directions) { m.setFilters(directions: $0, kinds: m.kinds) }
          div
          fItems([WebSocketEventKind.text, .binary, .ping, .pong, .close, .opaqueFrame, .diagnostic], \.localizationKey, m.kinds) { m.setFilters(directions: m.directions, kinds: $0) } }.fix
        lTog("webSocket.follow", $m.autoFollow).onCh(m.autoFollow) { if $0 { reload() } }
        lBtn("webSocket.firstPage") { m.autoFollow = false
          reload() }
        lBtn("webSocket.nextPage") { m.autoFollow = false
          Task { await m.load(after: m.nextCursor) } }.off(m.page.isEmpty)
        sp
        lBtn("webSocket.exportJSONL") { save(true) }.off(ui.busy || m.summary == nil) }.pad(6)
      GeometryReader { g in let th = max(65, min(140, g.size.height * 0.38))
        vBox { WSTable(m: m).h(th)
          div
          ScrollView { details(max(80, g.size.height - th - 105)) }.fill }.clipped() }
      if let r = ui.res { Text(r).fCap.copy.pad(6) }
      if ui.busy { HStack { spin
        lTxt("webSocket.saving")
        lBtn("webSocket.cancelSave") { ui.act?.cancel() } }.pad(6) }
    }.task { await m.load(after: nil) }.onCh(m.selectedID) { ui.mode = m.selectedEvent?.kind == .text && m.payloadKind == .application ? .text : .hex }.onDisappear { ui.act?.cancel() } }
  func fItems<T: Hashable>(_ all: [T], _ key: KeyPath<T, String>, _ cur: Set<T>, _ apply: @escaping (Set<T>) -> Void) -> some View { forEach(all) { it in bTog(it[keyPath: key], { cur.contains(it) }, { _ in var v = cur
      v.toggle(it)
      apply(v)
      reload() }) } }
  var summary: some View { vCol(3) { if let s = m.summary { let (c2s, s2c, lim) = (s.clientToServer, s.serverToClient, m.store.webSocketLimits), drops = wsAdd(c2s.droppedEvents, s2c.droppedEvents)
        lTxt(s.lifecycle.localizationKey)
        forEach([WebSocketDirection.clientToServer, .serverToClient]) { d in lTxt("webSocket.stateForDirection", L(d.localizationKey), L((d == .clientToServer ? c2s.capture : s2c.capture).localizationKey)) }
        lTxt("webSocket.interval", s.openedAt.map(wsTm) ?? L("webSocket.unknown"), s.closedAt.map(wsTm) ?? L("webSocket.ongoing"))
        lTxt("webSocket.counts", wsB(wsAdd(c2s.wireBytes, s2c.wireBytes)), wsB(wsAdd(c2s.applicationBytes, s2c.applicationBytes)), wsCnt(drops), Int(clamping: drops))
        lTxt("webSocket.limits", wsB(lim.decodedPrefixBytes), wsB(lim.wirePrefixBytes), wsB(min(262_144, lim.readerPayloadBytes)))
        Text(s.handshake.selectedExtensions.isEmpty ? L("webSocket.noExtensions") : Lf("webSocket.extensions", s.handshake.selectedExtensions.join(", ")))
        if s.lowerBound { lTxt("webSocket.lowerBound") } }
      pageLine }.fCap.sec.wide.pad(6) }
  func details(_ h: CG) -> some View { vBox(4) { HStack { pickK("", bind({ m.payloadKind }, { m.setPayload(kind: $0, attemptBinaryUTF8: false)
          ui.mode = .hex }), [(.application, "webSocket.payload.application"), (.wirePayload, "webSocket.payload.wirePayload")]).w(190)
        bTog("webSocket.binaryUTF8", { m.attemptBinaryUTF8 }, { m.setPayload(kind: m.payloadKind, attemptBinaryUTF8: $0) })
        pick("", $ui.mode, WebSocketPayloadDisplayMode.allCases.map { ($0, L($0.localizationKey)) }).pSeg.w(170)
        sp }
      if let r = m.selectedEvent { HStack { lTxt("webSocket.fragments", wsCnt(r.fragmentCount), wsCnt(r.fragments.count), Int(clamping: r.fragmentCount), r.fragments.count)
          if r.compressed { lTxt("webSocket.compressed") }
          if r.descriptorTruncated { lTxt("webSocket.fragmentOverflow") }
          if r.captureAbandoned { lTxt("webSocket.abandoned") } }.fCap.sec
        DisclosureGroup(L("webSocket.fragmentDetails")) { vScr(2) { eachI(r.fragments) { _, f in lTxt("webSocket.fragment", wsCnt(f.opcode), wsCnt(f.rsv), f.fin ? "1" : "0", f.masked ? "1" : "0", wsB(f.length), wsTm(f.observedAt)) }
            if let c = r.closeCode { lTxt("webSocket.closeCode", wsCnt(c)) }
            eachI(r.diagnostics) { lTxt("webSocket.diagnostic", $1.code) }
            if r.lowerBound { lTxt("webSocket.lowerBound") } }.h(90) }.fCap }
      HStack { lBtn("webSocket.copyTextPreview") { copy(false) }.off(m.prepared?.text == nil)
        lBtn("webSocket.copyHexPreview") { copy(true) }.off(m.prepared == nil)
        lBtn("webSocket.savePayload") { save(false) }.off(m.prepared == nil || ui.busy)
        sp
        if let p = m.prepared { lTxt(p.status.localizationKey).fCap } }
      Group { if m.unavailable { lTxt("webSocket.unavailable").sec.fill }
        else if m.pending { lTxt("webSocket.pending").sec.fill }
        else if let p = m.prepared { Group { switch ui.mode {
          case .text: if let t = p.text { RawTextView(text: t, isTruncated: p.displayTruncated) } else { lTxt("webSocket.noText") }
          case .hex: HexView(data: p.bytes).id(p.bytes)
          case .json: if let j = p.json { JSONTreeView(roots: JSONTreeItem.roots(for: j)) } else { lTxt("webSocket.noJSON") } } }.aL("webSocket.detailAccessibility")
        } else { lTxt("webSocket.selectMessage").sec.fill } }.h(h) }.pad(6) }
  func reload() { Task { await m.load(after: nil) } }
  func copy(_ hex: Bool) { let unav = L("webSocket.unavailable")
    guard let prev = m.validatedPreview() else { ui.res = unav
      return }
    guard let v = hex ? prev.bytes.map({ String(format: "%02X", $0) }).join(" ") : prev.text else { ui.res = L("webSocket.noText")
      return }
    guard m.validatedPreview() != nil else { ui.res = unav
      return }
    pbCopy(v)
    ui.res = L("webSocket.copied") }
  func save(_ jsonl: Bool) { let tok = m.token, row = m.selectedEvent, kind = m.payloadKind, store = m.store
    guard let u = Panel.modal(Panel.save(jsonl ? [ut("jsonl")] : [.data], L(jsonl ? "webSocket.defaultFileName.jsonl" : "webSocket.defaultFileName.payload"))) else { ui.res = L("webSocket.cancelled")
      return }
    ui.busy = true
    ui.act = Task { defer { (ui.busy, ui.act) = (false, nil) }
      do { if jsonl { let v = try await WebSocketJSONLExporter.export(store: store, token: tok, to: u)
          ui.res = Lf(v.status.localizationKey, wsCnt(v.exported), wsCnt(v.omittedAtCutoff), wsCnt(v.missing), Int(clamping: v.exported)) }
        else if let row { let v = try await WebSocketPayloadExporter.save(store: store, token: tok, eventID: row.id, kind: kind, expectedRevision: row.revision, to: u)
          ui.res = Lf(v.complete ? "webSocket.saveComplete" : "webSocket.savePrefix", wsB(v.retainedBytes)) }
        else { ui.res = L("webSocket.unavailable") }
      } catch let f as WebSocketExportFailure { ui.res = L(f.reason.localizationKey) }
      catch { ui.res = L("webSocket.error.io") } } }
}
struct WSTable: NSViewRepresentable {
  let m: WebSocketViewModel
  func makeCoordinator() -> WSListCoord { WSListCoord(m) }
  func makeNSView(context c: Context) -> NSScrollView { let tv = NSTV(), sc = WSScroll()
    (tv.style, tv.usesAlternatingRowBackgroundColors, tv.allowsMultipleSelection, tv.allowsEmptySelection) = (.fullWidth, true, false, true)
    tv.setAccessibilityLabel(L("webSocket.tableAccessibility"))
    let cols = [("direction", "webSocket.column.direction", 150.0), ("time", "webSocket.column.time", 200.0), ("type", "webSocket.column.type", 65.0),
      ("length", "webSocket.column.length", 90.0), ("preview", "webSocket.column.preview", 220.0), ("status", "webSocket.column.status", 130.0)]
    for (k, tk, w) in cols { let c = NSTableColumn(identifier: .init(k))
      (c.title, c.width) = (L(tk), w)
      tv.addTableColumn(c) }
    (tv.delegate, tv.dataSource, sc.documentView, sc.hasVerticalScroller, sc.hasHorizontalScroller, sc.onScroll) = (c.coordinator, c.coordinator, tv, true, true, { [weak m] in m?.userDidScroll() })
    return sc }
  func updateNSView(_ sc: NSScrollView, context c: Context) { _ = (m.page, m.selectedID, m.autoFollow)
    if let tv = sc.documentView as? NSTV { c.coordinator.update(tv) } }
}
@MainActor final class WSScroll: NSScrollView {
  var onScroll: Act?
  override func scrollWheel(with e: NSEvent) { onScroll?()
    super.scrollWheel(with: e) }
  override func mouseDown(with e: NSEvent) { onScroll?()
    super.mouseDown(with: e) }
}
@MainActor final class WSListCoord: NSObject, NSTableViewDataSource, NSTableViewDelegate {
  let m: WebSocketViewModel
  var busy = false, lastID: UInt64?
  init(_ m: WebSocketViewModel) { self.m = m }
  func update(_ tv: NSTV) { busy = true
    defer { busy = false }
    tv.reloadData()
    if let id = m.selectedID, let i = m.page.firstIndex(where: { $0.id == id }) { tv.selectRowIndexes([i], byExtendingSelection: false) } else { tv.deselectAll(nil) }
    if m.autoFollow && lastID != m.page.last?.id && !m.page.isEmpty { tv.scrollRowToVisible(m.page.count - 1) }
    lastID = m.page.last?.id }
  func numberOfRows(in tv: NSTV) -> Int { m.page.count }
  func tableViewSelectionDidChange(_ n: Notification) { guard !busy, let tv = n.object as? NSTV else { return }
    m.select(eventID: m.page.indices.contains(tv.selectedRow) ? m.page[tv.selectedRow].id : nil) }
  func tableView(_ tv: NSTV, viewFor col: NSTableColumn?, row idx: Int) -> NSView? { guard m.page.indices.contains(idx) else { return nil }
    let r = m.page[idx], k = col?.identifier.rawValue ?? ""
    let text: String = switch k {
    case "direction": L(r.direction.localizationKey) case "time": wsTm(r.firstObservedAt)
    case "type": L(r.kind.localizationKey) case "length": wsB(r.decodedBytes)
    case "status": L(r.isCaptureTerminal ? r.integrity.localizationKey : "webSocket.status.pending")
    default:
      m.store.webSocketPayloadChunk(token: m.token, eventID: r.id, kind: .application, offset: 0, maxBytes: 96, expectedRevision: r.revision).map { s in
        (r.kind == .text ? String(data: s.bytes, encoding: .utf8) : nil)?.replacingOccurrences(of: "\n", with: " ↵ ") ?? s.bytes.prefix(24).map { String(format: "%02X", $0) }.join(" ")
      } ?? L(r.isCaptureTerminal ? "webSocket.unavailable" : "webSocket.pending") }
    let f = NSTextField(labelWithString: text)
    (f.font, f.lineBreakMode, f.toolTip) = (.monospacedSystemFont(ofSize: 11, weight: .regular), .byTruncatingTail, text)
    f.setAccessibilityLabel(text)
    guard k == "direction" else { return f }
    let st = NSStackView(views: [NSImageView(image: nsSym(r.direction == .clientToServer ? "arrow.up" : "arrow.down", text)!), f])
    (st.orientation, st.alignment, st.spacing) = (.horizontal, .centerY, 3)
    return st }
}
