import AppKit
import Localization
import os
import SwiftUI
import UniformTypeIdentifiers
typealias RBM = RuleBuilderMetrics
typealias REWP = RuleEditorWindowPresentation
typealias RP = RulePresentation
typealias PKP = RulePackPresentation
typealias ROC = RuleOutlineCommands
typealias RBP = RuleBuilderPresentation
typealias RES = RuleEditorSession
typealias CP = ConditionPresentation
typealias CFC = ConditionFieldCatalog
typealias CRD = ConditionRowDraft
typealias AED = ActionEditorDescriptor
typealias MCC = MarkColorCatalog
typealias Chrome = RuleEditorWindowChrome
func dragItem(_ t: UTType, _ s: String) -> NSItemProvider {
  let p = NSItemProvider()
  p.registerDataRepresentation(forTypeIdentifier: t.identifier, visibility: .ownProcess) { $0(Data(s.utf8), nil)
    return nil }
  return p
}
func takeTextDrop(_ ps: [NSItemProvider], _ t: UTType, _ fn: @escaping @MainActor (String) -> Void) -> Bool { guard let p = ps.first(where: { $0.hasItemConformingToTypeIdentifier(t.identifier) }) else { return false }
  p.loadDataRepresentation(forTypeIdentifier: t.identifier) { d, _ in if let d, let s = String(data: d, encoding: .utf8) { Task { @MainActor in fn(s) } } }
  return true
}
extension View {
  func dropBind(_ id: UUID, _ tgt: Bind<UUID?>) -> Bind<Bool> { bind({ tgt.wrappedValue == id }, { if $0 { tgt.wrappedValue = id } else if tgt.wrappedValue == id { tgt.wrappedValue = nil } }) }
  func dirIcon(_ d: ConditionDirection, dim: Bool = false, sz: CG = 14) -> some View { sf(d.symbolName).fnt(sz).fg(d.token).opacity(dim ? 0.45 : 1).noA11y }
  @ViewBuilder func ruleIssue(_ s: RES, _ f: RuleDocumentField) -> some View { if let i = s.validation?.issues[f] { cap(i.message(limits: s.limits), .caption, .fail) } }
  func colScroll(@ViewBuilder _ c: () -> some View) -> some View { let b = c()
    return GeometryReader { p in ScrollView { vCol(0) { b }.wide.surf.frame(maxWidth: .infinity, minHeight: p.size.height, alignment: .topLeading) }.coordinateSpace(name: sugSp).environment(\.sugVH, p.size.height) } }
  func actField(_ k: String, _ t: Bind<String>, mono: Bool = false, multi: Bool = false) -> some View { let l = L(k)
    return Group { if multi { TextField(l, text: t, axis: .vertical).lineLimit(1...6).pad(.vertical, 5) } else { TextField(l, text: t) } }.flat.fnt(13, mono: mono).fBox(minH: bH).a11y(l) }
  func actMulti(_ ph: String, _ l: String, _ t: Bind<String>, @ViewBuilder _ trail: () -> some View) -> some View {
    hTop(6) { TextField(ph, text: t, axis: .vertical).lineLimit(3...10).flat.fnt(12, mono: true).autocorrectionDisabled().a11y(l)
      trail() }.fBox(minH: bH, vP: 6) }
  func actDrop<V: Hashable>(_ k: String, _ opts: [(V, String)], _ minW: CG, _ sel: Bind<V>) -> some View { let ls = opts.map { ($0.0, L($0.1)) }
    return dropPick(L(k), ls, sel).w(RBM.fixedChoiceWidth(minimum: minW, titles: ls.map(\.1))) }
}
struct RulesTab: View {
  struct NoteTgt: Identifiable, Equatable { let id: UUID, name, note: String }
  struct ExpRep: Identifiable {
    let id = UUID()
    let title: String, sum: String?, lines: [String] }
  struct UI { var rep: ExpRep?, panel = false, reset = false, undone: Int?, note = "" }
  let app: AM, flows: FLM, openEd: Act
  @State var cache = RuleOutlineCache()
  @State var ui = UI()
  var m: RulesEditorModel { app.rulesEditor }
  var st: RulesTabState { app.rTab }
  var runBusy: Bool { if case .running = app.executeRunner.phase { true } else { false } }
  var selPar: UUID? { ROC.newItemParent(selection: Array(st.selection), tree: m.tree) }
  static func canStop(_ p: RulePackImporter.Phase) -> Bool { switch p { case .reading, .preview: true case .importing(let d, let t): d < t default: false } }
  var body: some View { let tree = m.tree, saved = ROC.knownSelection(Array(st.selection), tree: tree), exp = Set(tree.groups.map(\.id))
    let outline = cache.outline(for: .init(revision: m.revision, expanded: exp, onlyEnabled: st.filter.onlyEnabled, query: st.filter.query)) {
      RuleOutline(tree: tree, expanded: exp, onlyEnabled: st.filter.onlyEnabled, query: st.filter.query) { RP.searchFields(of: $0, assetName: assetName) } }
    let noteTgt: Bind<NoteTgt?> = bind({ st.noteEditing.flatMap { id in m.rules.item(id).map { NoteTgt(id: id, name: RP.displayName($0.name), note: $0.note ?? "") } } }, { if $0 == nil { st.noteEditing = nil } })
    let nl = L("rules.note.title")
    vBox { banners
      ViewThatFits(in: .horizontal) { bar(saved, true, false)
        bar(saved, false, false)
        bar(saved, false, true) }.pad(8, 6).bg(.toolbar)
      hBox(6) { sf("magnifyingglass").muted.noA11y
        lFld("toolWindow.bar.filterPrompt", bind({ st.filter.query }, { st.filter.query = $0 })).flat.fnt(12).aL("toolWindow.bar.filter")
        if st.filter.isActive { pBtn({ st.filter = ToolListFilter() }) { sf("xmark.circle.fill").muted }.aL("common.close") }
      }.padH(10).h(26).bg(.content).line(.top)
      div
      RulesOutline(m: m, outline: outline, health: app.health, st: st, hits: app.rHits.counts, runBusy: runBusy, assetName: assetName, onOpen: { app.rSes.openRule($0)
          openEd() }, onNote: { st.noteEditing = $0 }, onRun: { runRules([$0]) }, onDel: { st.pendingDeletion = $0 },
        onNew: { newRule(selPar) }, onNewIn: newRule, onGrpIn: newGroup).overlay { empty(outline.rows.isEmpty) }
    }.bg(.sidebar).focusedSceneValue(\.rulesCmds, RulesCmds(canDel: !saved.isEmpty && m.canMutate, del: { st.pendingDeletion = saved })).task { await m.load() }.task { while !cancelled { app.rHits.refresh(ids: m.rules.map(\.id))
        try? await Task.sleep(for: .milliseconds(500)) } }.onCh(m.revision) { app.rSes.reconcile()
        st.prune(to: m.tree) }.sheet(bindOn({ app.pImp.phase != .idle }, dismiss: { let imp = app.pImp
        if Self.canStop(imp.phase) { imp.cancel() } else { imp.dismiss() } })) { impSheet }.sheet(item: $ui.rep) { r in sheetBox(r.title, w: 440) { if let sum = r.sum { Text(sum) }
          if !r.lines.isEmpty { vScr(4) { eachI(r.lines) { Text($1).sec } }.copy.frame(maxHeight: 220) }
        } act: { lBtn("common.close") { ui.rep = nil }.defKey } }.sheet(item: noteTgt) { t in sheetBox(nl, w: 380, pad: 16, sp: 10) { Text(t.name).muted.line1
          codeBox($ui.note, .system(size: 13), minH: 110, ph: L("rules.note.placeholder"), a11y: nl)
        } act: { outBtn("common.cancel", h: icSide) { st.noteEditing = nil }.escKey
          outBtn("rules.note.save", h: icSide, pri: true) { let s = ui.note
            st.noteEditing = nil
            Task { await m.setNote(ruleID: t.id, note: s) } }.defKey }.onAppear { ui.note = t.note } }.alert(st.pendingDeletion.flatMap { RuleOutlinePresentation.deleteQuestion(for: $0, tree: tree) } ?? "",
        isPresented: bindOn({ st.pendingDeletion != nil }, dismiss: { st.pendingDeletion = nil }), presenting: st.pendingDeletion) { ids in
        aBtn("rules.delete.confirm", .destructive) { if await m.deleteItems(ids) { st.selection.subtract(ids) }
          app.rSes.reconcile() }
        cancelBtn } message: { _ in lTxt("rules.delete.message") }
      .alert(ui.undone.map { Lf("rules.execute.undone", $0) } ?? "", isPresented: bindOn({ ui.undone != nil }, dismiss: { ui.undone = nil })) { lBtn("rules.execute.close", .cancel) {} } }
  var impSheet: some View { let imp = app.pImp, ph = imp.phase, done = if case .finished = ph { true } else if case .failed = ph { true } else { false }, tk = "rules.import.title"
    func closeBtn(_ then: @escaping Act) -> some View { lBtn("rules.import.close") { then()
      imp.dismiss() }.defKey }
    return sheetBox(L(tk), w: 440) { switch ph {
      case .idle: EmptyView()
      case .reading(let n): hBox { spin(tk)
        lTxt("rules.import.fileName", n) }
      case .preview(let p):
        lTxt("rules.import.fileName", p.fileName).sec
        Text(p.groupName).semi
        vCol(2) { eachI(p.lines) { Text($1) } }
        vCol(2) { eachI(p.warnings) { warnMsg($1, nil) } }
        cap(p.note, .callout)
      case .importing(let d, let t): ProgressView(value: Double(d), total: Double(max(t, 1))).aL(tk)
        lTxt("rules.import.working", d, t).mDig.sec
      case .finished(let r, let g, _): Label(PKP.finished(rules: r, groups: g), systemImage: Sym.ok).col(.ok)
      case .failed(let e): warnMsg(PKP.message(e), err: true, nil).copy }
    } act: { let cancel = lBtn("rules.import.cancel") { imp.cancel() }.escKey
      switch ph {
      case .idle: EmptyView()
      case .reading: cancel
      case .preview: cancel
        aBtn("rules.import.confirm") { await imp.confirm() }.defKey
      case .importing: if Self.canStop(ph) { cancel }
      case .finished(_, _, let id): closeBtn { st.selection = [id] }
      case .failed: closeBtn {} }
    }.interactiveDismissDisabled(!Self.canStop(ph) && !done) }
  @ViewBuilder var banners: some View { if !app.rSw.isOn { banner("bolt.slash", .pend) { lTxt("rules.globalSwitch.offNotice").wide.wrap
      lBtn("rules.globalSwitch.toggle") { app.rSw.setOn(true) } } }
    upNote
    if case .unavailable(let prob) = m.loadState { banner(Sym.err, .fail) { vCol(2) { lTxt("rules.corrupt.title").semi
          Text(RulesEditorError.unavailable(prob).message()).sec }
        sp(8)
        if m.offersMigrationRetry { aBtn("rules.error.migrationFailed.retry") { await m.retryMigration() }.off(m.isBusy) }
        if m.offersReset { lBtn("rules.corrupt.reset") { ui.reset = true }.off(m.isBusy) }
      }.confirmationDialog(L("rules.corrupt.confirmTitle"), isPresented: $ui.reset) { aBtn("rules.corrupt.confirm", .destructive) { await m.resetUnavailableConfiguration() }
        cancelBtn } message: { lTxt("rules.corrupt.confirmMessage") } }
    if m.conflict != nil { banner(Sym.sync, .pend) { Text(RulesEditorError.conflict.message()).wide
        lBtn("rules.conflict.discard") { m.discardChanges() }
        lBtn("rules.conflict.rebase") { m.rebaseOnLatest() }.defKey }
    } else if let e = m.error { xBanner(Sym.warn, .pend, e.message()) { m.dismissError() } }
    if let text = m.mockImportProgressText { banner("doc.on.doc", .accentColor) { Text(text).mDig.wide
        if let p = m.mockImportProgress, p.total > 0 { ProgressView(value: Double(p.done), total: Double(p.total)).w(120) } else { spin }
        lBtn("rules.mock.importCancel") { m.cancelMockImport() } } }
    if m.didReset { xBanner(Sym.ok, .ok, m.lastBackupName.map { Lf("rules.reset.done", $0) } ?? L("rules.reset.doneWithoutBackup")) { m.dismissResetNotice() } } }
  @ViewBuilder var upNote: some View { if let n = m.upgradeNotice { let existing = Set(m.rules.map(\.id))
      vBox { vCol { hBase { sf(Sym.sync).col(.accentColor)
          lTxt("rules.upgrade.title").fHead
          sp(8)
          aBtn("rules.upgrade.acknowledge") { await m.acknowledgeUpgradeNotice() }.off(!m.canAcknowledgeUpgradeNotice) }
        vScr(10) { cap(n.introText(), .body)
          ForEach(n.sections, id: \.changeClass) { sec in vCol(4) { lTxt(sec.titleKey).semi
            lCap(sec.bodyKey, .body)
            LazyVStack(alignment: .leading, spacing: 2) { ForEach(sec.items) { it in let ok = existing.contains(it.lowerID)
              pBtn({ st.selection = [it.lowerID] }) { Text(n.pairText(it)).align(.leading).wide }.col(ok ? .accentColor : .secondary).off(!ok) } } } }
          if let om = n.omittedText() { Text(om).wrap }
          if n.showsAdvice { lTxt("rules.upgrade.advice").wrap } }.frame(minHeight: 90, idealHeight: 170, maxHeight: 220)
      }.pad(12, 8).bg(.accentColor.opacity(0.08))
        div }
    } else if m.hasUpgradeNotice { vBox { HStack { sp(0)
      lBtn("rules.upgrade.reopen") { m.reopenUpgradeNotice() }.sm }.pad(12, 4)
      div } } }
  func bar(_ saved: [UUID], _ icons: Bool, _ folded: Bool) -> some View {
    let canM = m.canMutate, canRun = m.loadState == .loaded && !m.rules.isEmpty && !runBusy, canImp = canM && !ui.panel, canExp = !m.rules.isEmpty && !ui.panel, canDel = !saved.isEmpty && canM
    let runTitle = L(saved.isEmpty ? "rules.tab.runAll" : "rules.tab.runSelected"), doRun = { runRules(Set(saved)) }, doDel = { st.pendingDeletion = saved }
    @ViewBuilder func expBtns(_ on: Bool) -> some View { lBtn("rules.export.selected") { expRules(Set(saved)) }.off(saved.isEmpty || !on)
      lBtn("rules.export.all") { expRules(nil) }.off(!on) }
    func txtBtn(_ k: String, _ ic: String?, _ a: @escaping Act) -> some View { let l = L(k)
      return Button(action: a) { hBox(4) { if let ic { sf(ic).icoSm }
        Text(l).line1 }.fix }.buttonStyle(BtnStyle(.outline, bH)).off(!canM).help(l) }
    return hBox(6) { txtBtn("rules.tab.addRule", icons ? "plus" : nil) { newRule(selPar) }
      txtBtn("rules.tab.addGroup", icons ? "folder" : nil) { newGroup(selPar) }
      sp(4)
      if !folded { sqBtn("play", runTitle, side: bH, tint: sc(.accent), doRun).off(!canRun)
        sqBtn("square.and.arrow.down", L("rules.tab.import"), side: bH, impRules).off(!canImp)
        sqMenu("square.and.arrow.up", L("rules.tab.export")) { expBtns(true) }.off(!canExp)
        sqBtn("trash", L("rules.tab.deleteSelected"), side: bH, doDel).off(!canDel) }
      sqMenu("ellipsis", L("rules.row.more")) { if folded { Button(runTitle, action: doRun).off(!canRun)
          lBtn("rules.tab.import", impRules).off(!canImp)
          expBtns(canExp)
          lBtn("rules.tab.deleteSelected", doDel).off(!canDel)
          div }
        bTog("toolWindow.bar.onlyEnabled", { st.filter.onlyEnabled }, { st.filter.onlyEnabled = $0 })
        div
        lBtn("rules.outline.clearHits") { app.rHits.clearAll(ids: m.rules.map(\.id)) }.off(m.rules.isEmpty)
        lBtn("rules.outline.showUpgradeNotes") { m.reopenUpgradeNotice() }.off(!m.hasUpgradeNotice || m.showsUpgradeNotice)
        lBtn("rules.execute.undoLast") { ui.undone = app.executeRunner.undoLastRun() }.off(!app.executeRunner.canUndoLastRun) } } }
  @ViewBuilder func empty(_ filtered: Bool) -> some View { if m.loadState == .loading { ProgressView(L("rules.loading")) }
    else if m.loadState == .loaded, m.rules.isEmpty, m.groups.isEmpty { vBox(10) { lTxt("rules.tab.empty").fCall.muted.align(.center)
        outBtn("rules.tab.addRule", h: icSide, pri: true) { newRule(nil) }.off(!m.canMutate) }.pad(24)
    } else if m.loadState == .loaded, filtered { emptyMsg(L("toolWindow.noMatches"), hint: false) } }
  func assetName(_ id: UUID) -> String? { m.knownAssets[id]?.displayName }
  func newRule(_ p: UUID?) { app.rSes.openNew(inGroup: p)
    openEd() }
  func newGroup(_ p: UUID?) { Task { if let id = await m.addGroup(name: L("rules.outline.newGroupName"), inParent: p) { (st.selection, st.renaming) = ([id], id) } } }
  func runRules(_ items: Set<UUID>) { app.executeNow(items, flows.selectedID.map { [$0] } ?? [], flows.visible.map(\.id), .filtered) }
  func panel(_ open: @escaping () async -> URL?, _ then: @escaping (URL) async -> Void) { guard !ui.panel else { return }
    ui.panel = true
    Task { let u = await open()
      ui.panel = false
      if let u { await then(u) } } }
  func impRules() { panel({ await Panel.run(Panel.open(L("rules.import.title"), [ut("pwrules"), ut("farx")], aliases: true)) }) { await app.pImp.begin(file: $0) } }
  func expRules(_ ids: Set<UUID>?) { panel({ await Panel.run(Panel.save([ut("pwrules")], "\(appName)-Rules-\(fmtDate(.now, "yyyyMMdd", posix: true)).pwrules", L("rules.export.panelTitle"))) }) { u in
      do { let pack = try await m.exportPack(ids: ids, client: app.pCli)
        try await app.pCli.write(pack.data, u)
        let sum = PKP.exported(rules: pack.ruleCount, groups: pack.groupCount), skip = PKP.skippedLines(pack.skipped)
        ui.rep = ExpRep(title: pack.skipped.isEmpty ? sum : PKP.skippedTitle(count: pack.skipped.count), sum: pack.skipped.isEmpty ? nil : sum, lines: skip)
      } catch let e as RulePackError { ui.rep = ExpRep(title: PKP.message(e), sum: nil, lines: []) }
      catch { ui.rep = ExpRep(title: PKP.message(.saveFailed), sum: nil, lines: []) } } }
}
struct RulesOutline: View {
  static let dragType = UTType(exportedAs: RuleOutlineDrop.pasteboardType, conformingTo: .data)
  static let menuIcons: [RuleRowMenuItem: String] = [.moveUp: "arrow.up", .moveDown: "arrow.down", .addGroup: "folder.badge.plus", .addRule: "plus.rectangle",
    .duplicate: "plus.square.on.square", .rename: "pencil", .editNote: "note.text", .delete: "trash"]
  let m: RulesEditorModel, outline: RuleOutline, health: PatternHealthMonitor, st: RulesTabState, hits: [UUID: Int], runBusy: Bool
  let assetName: (UUID) -> String?, onOpen, onNote, onRun: (UUID) -> Void
  let onDel: ([UUID]) -> Void, onNew: MAct, onNewIn, onGrpIn: (UUID?) -> Void
  @State var ui = (ren: "", drop: UUID?.none)
  @FocusState var renFoc: Bool
  @FocusState var listFoc: Bool
  var body: some View { let rows = vis, hasKids = Set(outline.rows.compactMap(\.parentID)), dis = disAnc(rows)
    ScrollView { LazyVStack(alignment: .leading, spacing: 1) { ForEach(rows, id: \.id) { rowV($0, hasKids.contains($0.id), dis.contains($0.id), rows) } }.pad(4) }
      .focusable().focusEffectDisabled().focused($listFoc).onKeyPress(phases: .down) { key($0) ? .handled : .ignored }.aBox.aL("rules.outline.accessibility.table") }
  var vis: [RuleOutlineRow] { guard !outline.isFiltered, !st.collapsed.isEmpty else { return outline.rows }
    var hid: Set<UUID> = []
    return outline.rows.filter { r in if let pid = r.parentID, st.collapsed.contains(pid) || hid.contains(pid) { hid.insert(r.id)
      return false }
      return true } }
  func disAnc(_ rows: [RuleOutlineRow]) -> Set<UUID> { var dis: Set<UUID> = [], ins: Set<UUID> = []
    for r in rows { if let pid = r.parentID, dis.contains(pid) || ins.contains(pid) { ins.insert(r.id) }
      if case .group(let g) = r.item, !g.enabled { dis.insert(r.id) } }
    return ins }
  func rowV(_ row: RuleOutlineRow, _ hasKids: Bool, _ inDis: Bool, _ all: [RuleOutlineRow]) -> some View {
    let id = row.id, canM = m.canMutate, ro = m.isReadOnly(id), isGrp: Bool, name, title, sum: String, en: Bool, help, hitsA11y: String?
    var blocked = !canM, warn: String?
    switch row.item {
    case .group(let g): let p = RuleCardPresentation.group(g, counts: row.counts ?? (0, 0))
      (isGrp, name, en, title, sum, help, hitsA11y) = (true, RP.displayName(g.name), g.enabled, p.title, p.countText, nil, nil)
    case .rule(let r): let c = hits[id] ?? 0, p = RuleCardPresentation.card(for: r, hits: c, isReadOnly: ro, assetName: assetName)
      (isGrp, name, en, title, sum, help, hitsA11y) = (false, RP.displayName(r.name), r.enabled, p.title, p.summary, p.helpText, Lf("rules.outline.accessibility.hits", c))
      if r.containsBreakpoint, !m.liveBreakpoints, !r.enabled { blocked = true }
      if r.enabled, health.isDisabled(r) { warn = L("pattern.disabled.help.rule") } }
    if warn == nil, en, inDis { warn = L("rules.outline.groupOffWarning") }
    let sel = st.selection.contains(id), exp = outline.isFiltered || !st.collapsed.contains(id)
    let entries = RuleRowMenu.entries(for: id, tree: m.tree, canMutate: canM, isReadOnly: ro)
    return hBox(6) { if isGrp {
        pBtn({ st.collapsed.toggle(id) }) { sf(exp ? Sym.down : Sym.right).fnt(10, .semibold).muted.sz(16, 22).hit }.opacity(hasKids ? 1 : 0).off(!hasKids).a11y(Lf(exp ? "rules.row.collapse" : "rules.row.expand", name))
        sf("folder").fg(.accent).noA11y }
      if let w = warn { sf(Sym.warn).fnt(11).col(.pend).lbl(L("pattern.disabled.badge"), help: w) }
      if isGrp, st.renaming == id {
        TextField("", text: $ui.ren).flat.fnt(13, .medium).focused($renFoc).onAppear { (ui.ren, renFoc) = (name, true) }.onSubmit { ren(row, name) }.onCh(renFoc) { if !$0, st.renaming == id { ren(row, name) } }
      } else { Text(title).fnt(13, isGrp ? .medium : .regular).fg(en ? .textPrimary : .textSecondary).line1 }
      if !sum.isEmpty { Text(sum).fnt(12).muted.line1.accessibilityHint(hitsA11y ?? "") }
      sp(4)
      hBox(4) { pBtn({ onRun(id) }) { sf("play").fg(.accent).sq(22) }.off(runBusy).lblK(isGrp ? "rules.outline.run.group" : "rules.row.run")
        Toggle("", isOn: bind({ en }, { setEn(sel ? Array(st.selection) : [id], $0) })).capSw.off(blocked).lbl(Lf(isGrp ? "rules.outline.enableGroup" : "rules.list.enableRule", name))
        Menu { menu(entries, id, false) } label: { sf("ellipsis").muted.sq(22) }.iconMenu.off(entries.isEmpty).lblK("rules.row.more") }
    }.padH(6).h(26).bgRR(sc(sel ? .selection : .content), 4).rim(ui.drop == id ? sc(.accent) : .clear, 1.5, 4).pad(.leading, CG(row.depth) * 16).hit.help(help ?? "").onTapGesture(count: 2) {
        if !isGrp { if ROC.availability(selection: [id], tree: m.tree, canMutate: canM, liveBreakpoints: m.liveBreakpoints).canOpen { onOpen(id) } } else if canM { st.renaming = id } }.onTapGesture { listFoc = true
        let mods = NSEvent.modifierFlags
        if mods.contains(.command) { st.selection.toggle(id) }
        else if mods.contains(.shift), let anc = st.selection.first, let a = all.firstIndex(where: { $0.id == anc }), let b = all.firstIndex(where: { $0.id == id }) { st.selection = Set(all[min(a, b)...max(a, b)].map(\.id)) }
        else { st.selection = [id] } }.contextMenu { menu(entries, id, true) }.onDrag { canM && !outline.isFiltered ? dragItem(Self.dragType, RuleOutlineDrop.pasteboardString(id)) : NSItemProvider() }
      .onDrop(of: [Self.dragType], isTargeted: dropBind(id, $ui.drop)) { ps in guard canM, !outline.isFiltered else { return false }
        return takeTextDrop(ps, Self.dragType) { s in Task { let mv = RuleOutlineDrop.ids(fromPasteboardStrings: [s]), tree = m.tree
          guard !mv.isEmpty, let t = RuleOutlineDrop.target(proposedItem: isGrp ? id : row.parentID, childIndex: isGrp ? -1 : 0, moving: mv, tree: tree),
                tree.canMove(mv, toParent: t.parent, at: t.insertionIndex, limits: m.limits) == .allowed else { return }
          await m.moveItems(mv, toParent: t.parent, at: t.insertionIndex) } } } }
  @ViewBuilder func menu(_ entries: [RuleRowMenuEntry], _ id: UUID, _ selAware: Bool) -> some View { ForEach(entries, id: \.item) { e in Button { let p = RuleRowMenu.newItemParent(for: id, tree: m.tree)
        switch e.item {
        case .moveUp: Task { await m.moveItem(id, by: -1) }
        case .moveDown: Task { await m.moveItem(id, by: 1) }
        case .addGroup: onGrpIn(p)
        case .addRule: onNewIn(p)
        case .duplicate: Task { await m.duplicateItem(id) }
        case .rename: st.renaming = id
        case .editNote: onNote(id)
        case .delete: let sel = Array(st.selection)
          onDel(selAware && sel.contains(id) ? sel : [id]) }
      } label: { lLbl(e.item.titleKey, Self.menuIcons[e.item] ?? "circle") }.off(!e.isEnabled) } }
  func ren(_ row: RuleOutlineRow, _ orig: String) { st.renaming = nil
    let t = ui.ren.trmL
    if !t.isEmpty, t != orig, case .group(let g) = row.item { Task { await m.renameGroup(id: g.id, name: t) } } }
  func setEn(_ ids: [UUID], _ on: Bool) { let tree = m.tree
    Task { for id in ids { if let r = tree.rules.item(id), r.enabled != on { if await !m.setEnabled(id: id, enabled: on) { break } }
      else if let g = tree.groups.item(id), g.enabled != on { if await !m.setGroupEnabled(id: id, enabled: on) { break } } } } }
  func key(_ p: KeyPress) -> Bool { let ids = Array(st.selection), can = ROC.availability(selection: ids, tree: m.tree, canMutate: m.canMutate, liveBreakpoints: m.liveBreakpoints)
    var a = ToolTableActions()
    if ROC.canCreate(canMutate: m.canMutate) { a.new = onNew }
    if can.canOpen, let id = ids.first { a.edit = { onOpen(id) } }
    if can.canDelete { a.delete = { onDel(ids) } }
    if can.canDuplicate, let id = ids.first { a.duplicate = { Task { await m.duplicateItem(id) } } }
    if can.canToggle, !ids.isEmpty { a.toggleEnabled = { setEn(ids, ROC.toggleTarget(selection: ids, tree: m.tree)) } }
    var mods: NSEvent.ModifierFlags = []
    for (k, v): (EventModifiers, NSEvent.ModifierFlags) in [(.command, .command), (.shift, .shift), (.option, .option), (.control, .control)] where p.modifiers.contains(k) { mods.insert(v) }
    let code: UInt16 = p.key == .delete ? 51 : p.key == .deleteForward ? 117 : p.key == .return ? 36 : p.key == .space ? 49 : 0
    if mods.isEmpty, [51, 117].contains(code) { mods = .command }
    return a.handle(ToolKeyPress(keyCode: code, characters: p.characters, modifiers: mods, isRepeat: false)) }
}
struct RuleEditorWindow: View {
  enum AfterSave { case stay, close, cont }
  struct Conf { var items: [RuleDocumentConfirmation], after: AfterSave }
  struct Trig: Hashable { let group: ConditionGroup?, bodyBytes: Int }
  struct UI { var chrome: Chrome.ChromeKeeper?, asking = false, conf: Conf?, msg: String?, rep: LiveMatchReport?, drag: UUID?, drop: UUID?, end = false }
  @MainActor final class WeakWin { weak var v: NSWin? }
  static let minW = 1100 + 2 * RBM.conditionRowExtraWidth()
  static let actDrag = UTType(exportedAs: "com.proxywoman.rules.action-card", conformingTo: .data)
  let s: RES, store: FlowStore, flows: FLM
  var limits: () -> RulesLimits = { RulesLimits() }
  @Environment(\.openWindow) var ow
  @State var win = WeakWin()
  @State var svc = LiveMatchService()
  @State var ui = UI()
  @FocusState var nameFoc: Bool
  var body: some View { vBox { if let doc = s.document { vCol(4) { hBox { lTxt("rules.builder.nameRequiredLabel").fnt
            TextField(REWP.autoName(), text: bind({ s.document?.name ?? "" }, { v in s.update { $0.name = v } }))
              .flat.fnt.focused($nameFoc).fBox(h: bH).overlay { rr().strokeBorder(sc(.accent), lineWidth: nameFoc ? 1 : 0) }.w(260).aL("rules.builder.nameField.accessibility") }
          ruleIssue(s, .name)
        }.pad(.leading, Chrome.trafficLightsWidth).pad(.trailing, 12).pad(.top, 6).pad(.bottom, 10).wide
        if s.hasExternalChange { banner(Sym.sync, .pend) { lTxt("rules.editor2.external.message").wide
          lBtn("rules.editor2.external.keepMine") { s.keepMyVersion() }
          lBtn("rules.editor2.external.reload") { s.reloadSaved() } } }
        if let c = s.validation?.issues.count, c > 0 { hBox { sf(Sym.warn)
          lTxt("rules.builder.errorBanner", c).wide }.fCall.fg(.failure).pad(12, 8).bg(sc(.failure).opacity(0.12)).aMix }
        hTop(0) { condCol(doc).flexW(420)
          actCol(doc).flexW(420) }
        div
        hBox { sp
          if let m = ui.msg { cap(m, .caption, sc(.failure)).copy }
          outBtn("rules.builder.cancel") { closeWin(true) }.off(s.isBusy)
          aBtn("rules.builder.save") { await save(.stay) }.buttonStyle(BtnStyle(.primary, bH)).key("s").off(!RBP.canSave(hasDocument: true, isBusy: s.isBusy, isImporting: s.importState == .importing)) }.pad(12)
      } else { lTxt("rules.editor2.empty").sec.fill }
    }.frame(minWidth: Self.minW, minHeight: 640).background(sc(.content).ignoresSafeArea()).ignoresSafeArea(.container, edges: .top).navigationTitle(REWP.windowTitle(isNew: s.isNew))
      .background(WinReader { t in guard let t else { return }
        if win.v !== t { (ui.chrome, win.v) = (Chrome.keep(t), t) }
        RuleEditorCloseGuard.install(on: t, decide: { [s] in s.closeDecision() }, discard: { [s] in s.discard() }, requestSave: { await save(.close) }) })
      .onAppear { if !s.isNew { nameFoc = true } }.onCh(s.document?.id) { if !s.isNew { nameFoc = true } }.onCh(s.modelRevision) { s.reconcile() }.task(id: s.pendingSwitch) { ui.asking = s.pendingSwitch != nil }
      .lAlert("rules.editor2.pending.title", $ui.asking, "rules.editor2.pending.message") { aBtn("rules.editor2.pending.save") { await save(.cont) }
        aBtn("rules.editor2.pending.discard", .destructive) { await s.resolvePendingSwitch(.discard) }
        aBtn("rules.editor2.pending.cancel", .cancel) { await s.resolvePendingSwitch(.cancel) } }
      .confirmationDialog(ui.conf?.items.first.map { L($0.titleKey) } ?? "", isPresented: bindOn({ ui.conf != nil }, dismiss: dismissConf), titleVisibility: .visible, presenting: ui.conf) { asked in
        lBtn("rules.editor2.pending.save") { ui.conf = nil
          Task { await save(asked.after, confirmed: true) } }
        lBtn("rules.editor2.pending.cancel", .cancel, dismissConf)
      } message: { asked in Text(asked.items.first.map { L($0.messageKey) } ?? "") } }
  func condCol(_ doc: RuleDocument) -> some View { let c = doc.conditions, lim = limits(), group = c.conditionGroup(limits: s.limits), occ = s.document?.conditions.occurrence ?? c.occurrence
    let line = c.executionLine(), mLine = ConditionGroupPresentation.matchCountLine(count: ui.rep?.matchedIDs.count, groupIsValid: group != nil)
    return vCol(6) { lTxt("rules.builder.conditions").fHead
      colScroll { vCol(10) { hBox { lTxt("rules.builder.when").fnt
            dropPick(L("rules.editor2.mode.label"), [ConditionGroup.Mode.all, .any, .none].map { ($0, REWP.headerModeTitle($0)) }, bind({ s.document?.conditions.mode ?? c.mode }, { v in s.update { $0.conditions.mode = v } }))
            lTxt("rules.builder.header.then").fnt
            dropPick(L("rules.editor2.occurrence.label"), [false, true].map { ($0, ConditionEditorPresentation.title(specific: $0)) }, bind({ occ.isSpecific }, { v in s.update { $0.conditions.occurrence.setSpecific(v) } }))
            if c.occurrence.isSpecific { let cl = L("rules.editor2.occurrence.count")
              TextField(cl, text: bind({ occ.countText }, { v in s.update { $0.conditions.occurrence.setCountText(v) } })).flat.fnt.fBox(h: bH).flexW(60).a11y(cl)
                .help(occ.preservedLegacyRange.map { Lf("rules.editor2.occurrence.legacyHelp", $0.lowerBound, $0.upperBound) } ?? "") } }
          ruleIssue(s, .occurrence)
          hBox(6) { hBox(6) { dirIcon(line.direction)
            Text(line.text)
            sf(Sym.info).muted.lblK("rules.builder.matchedAt.help") }.aMix
            sp(8)
            outBtn("rules.builder.addCondition", "plus") { s.update { $0.conditions.addRow() } }.key("n", [.command, .shift]) }.fnt }.pad(10)
        ForEach(Array(c.rows.enumerated()), id: \.element.id) { idx, row in div
          CondRow(s: s, rowID: row.id, store: store, focVal: s.isNew && row.id == c.rows.first?.id).zIndex(Double(c.rows.count - idx)) }
        ruleIssue(s, .conditions).padH(10)
        if let text = c.deprecationText() { hTop { sf(Sym.warn).col(.pend).noA11y
          Text(text).fnt(12).fg(.textPrimary).wrap.wide }.pad(10).surf(sc(.paused), Color.pend.opacity(0.5)).aMix.padH(10).pad(.top, 4) }
        vCol(4) { hBox { Text(mLine?.text ?? L("rules.liveCount.counting")).fnt(12).fg(mLine?.tone == .failure ? .failure : .textSecondary)
            if let mLine, mLine.showsViewLink, let r = ui.rep { lBtn("rules.liveCount.view") { flows.showRuleMatches(ids: r.matchedIDs)
              toMain(ow) }.buttonStyle(.link).fnt(12) } }.frame(minHeight: 16, alignment: .leading)
          if group != nil, let r = ui.rep, r.skippedLargeBodies > 0 { cap(Lf("rules.liveCount.skippedLargeBodies", r.skippedLargeBodies)) } }.aBox.id(doc.id).pad(10) }
    }.padding(EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 8)).task(id: Trig(group: group, bodyBytes: lim.conditionBodyBytes)) { guard let group else { ui.rep = nil
          return }
        for await next in svc.updates(group, store: store, limits: lim) { ui.rep = next } } }
  func actCol(_ doc: RuleDocument) -> some View { let rep = doc.liveCardReport(limits: s.limits), an = rep.analysis, n = doc.actions.count
    return vCol(6) { lTxt("rules.builder.actions").fHead
      if let b = an.banner { let err = b == .errors, tint: Color = err ? .fail : .pend
        hTop(6) { sf(err ? Sym.err : Sym.warn).col(tint)
          lTxt(b.textKey).fnt.fg(.textPrimary).wrap
          sp(0) }.pad(10, 6).surf(tint.opacity(0.12), tint.opacity(0.5)).aMix }
      colScroll { HStack { sp
          outBtn("rules.builder.addAction", "plus") { s.update { $0.addAction(ActionMenuPresentation.defaultNewType) } }.key("a", [.command, .shift]) }.pad(10)
        div
        ForEach(Array(doc.actions.enumerated()), id: \.element.id) { idx, card in let st = an.states.indices.contains(idx) ? an.states[idx] : .active, ns = an.notices.indices.contains(idx) ? an.notices[idx] : []
          let bw = rep.buildWarnings.indices.contains(idx) ? rep.buildWarnings[idx] : []
          cardCell(card, idx, n, st, ns, bw).zIndex(Double(n - idx)) }
        Color.clear.h(28).overlay(alignment: .top) { if ui.end && ui.drag != nil { sc(.accent).h(2).padH(10) } }.hit
          .onDrop(of: [Self.actDrag], isTargeted: $ui.end) { takeActDrop($0) { src in if let from = s.document?.actions.pos(src) { s.update { $0.moveAction(src, by: n - 1 - from) } } } }.noA11y
        if s.validation?.issues[.actions] != nil { div
          ruleIssue(s, .actions).pad(10) } }
    }.padding(EdgeInsets(top: 12, leading: 8, bottom: 12, trailing: 12)).onDrop(of: [Self.actDrag], isTargeted: nil) { _ in endDrag()
      return false } }
  func cardCell(_ card: ActionDraft, _ idx: Int, _ count: Int, _ state: ActionCardState, _ notices: [ActionCardNotice], _ built: [ActionWarning]) -> some View { let id = card.id, tgt = ui.drop == id && ui.drag != nil && ui.drag != id
    let warns = s.validation?.warnings[id] ?? (s.validation == nil && [.hide, .returnHandwritten].contains(card.type) ? built : [])
    var issues: [ActionField: RuleDraftIssue] = [:]
    for (k, v) in s.validation?.issues ?? [:] { if case .action(id, let f) = k { issues[f] = v } }
    return ActCard(s: s, store: store, a: bind({ s.document?.actions.item(id) ?? card }, { new in s.update { doc in if let i = doc.actions.pos(id) { doc.actions[i] = new } } }),
      index: idx, count: count, state: state, notices: notices, warnings: warns, issues: issues, beginDrag: { ui.drag = id
        return dragItem(Self.actDrag, id.uuidString) }).pad(10).wide.rim(sc(tgt ? .accent : .separator), tgt ? 2 : 1).pad(10).onDrop(of: [Self.actDrag], isTargeted: dropBind(id, $ui.drop)) {
        takeActDrop($0) { src in guard src != id, let from = s.document?.actions.pos(src), let to = s.document?.actions.pos(id) else { return }
          s.update { $0.moveAction(src, by: to - from) } } } }
  func endDrag() { (ui.drag, ui.drop, ui.end) = (nil, nil, false) }
  func takeActDrop(_ ps: [NSItemProvider], _ move: @escaping (UUID) -> Void) -> Bool { endDrag()
    return takeTextDrop(ps, Self.actDrag) { if let id = UUID(uuidString: $0) { move(id) } } }
  func dismissConf() { guard let a = ui.conf else { return }
    ui.conf = nil
    if a.after == .cont { Task { await s.resolvePendingSwitch(.cancel) } } }
  func closeWin(_ discard: Bool) { guard let t = win.v else { return }
    if discard { s.discard() }
    ui.msg = nil
    t.close() }
  func save(_ after: AfterSave, confirmed: Bool = false) async { ui.msg = nil
    let r = await s.save(confirmed: confirmed)
    switch r {
    case .saved: if after == .close { closeWin(true) } else if after == .cont { await s.resolvePendingSwitch(.save) }
    case .needsConfirmation(let items): ui.conf = Conf(items: items, after: after)
    case .invalid, .failed, .busy: ui.msg = REWP.failureMessage(r)
      if after == .cont { await s.resolvePendingSwitch(.cancel) } } }
}
struct WinReader: NSViewRepresentable {
  let onWin: (NSWin?) -> Void
  func makeNSView(context c: Context) -> NSView { let v = NSView()
    Task { [weak v] in onWin(v?.window) }
    return v }
  func updateNSView(_ v: NSView, context c: Context) { Task { [weak v] in onWin(v?.window) } }
}
@MainActor enum RuleEditorWindowChrome {
  static let trafficLightsWidth: CG = 78, toolbarIdentifier = "rule-editor-chrome"
  static func makeToolbar() -> NSToolbar { let tb = NSToolbar(identifier: toolbarIdentifier)
    (tb.allowsUserCustomization, tb.autosavesConfiguration, tb.displayMode) = (false, false, .iconOnly)
    return tb }
  static func ours(_ w: NSWin) -> Bool { w.toolbar?.identifier == toolbarIdentifier }
  @discardableResult static func apply(to w: NSWin, toolbar cached: NSToolbar? = nil) -> Bool { guard !isIntact(w) else { return false }
    (w.titleVisibility, w.titlebarAppearsTransparent, w.titlebarSeparatorStyle) = (.hidden, true, .none)
    w.styleMask.insert(.fullSizeContentView)
    if w.toolbar == nil { w.toolbar = cached ?? makeToolbar() }
    if ours(w) { w.toolbar?.isVisible = true
      w.toolbarStyle = .unifiedCompact }
    return true }
  static func isIntact(_ w: NSWin) -> Bool { let tbOk = w.toolbar != nil && (!ours(w) || (w.toolbar?.isVisible == true && w.toolbarStyle == .unifiedCompact))
    return w.titleVisibility == .hidden && w.titlebarAppearsTransparent && w.styleMask.contains(.fullSizeContentView) && tbOk && w.titlebarSeparatorStyle == .none }
  static func keep(_ w: NSWin) -> ChromeKeeper { ChromeKeeper(window: w) }
  @MainActor final class ChromeKeeper: NSObject {
    static let notificationNames: [Notification.Name] = [NSWin.didUpdateNotification, NSWin.didBecomeKeyNotification, NSWin.didResignKeyNotification, NSWin.didResizeNotification, NSWin.didEndSheetNotification]
    static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? appName, category: "RuleEditorChrome")
    let toolbar = Chrome.makeToolbar(), log: (String) -> Void, now: () -> TimeInterval
    var busy = false, recent: [TimeInterval] = [], repairCount = 0, gaveUp = false
    init(window: NSWin, log: ((String) -> Void)? = nil, now: @escaping () -> TimeInterval = { pInfo.systemUptime }) { (self.now, self.log) = (now, log ?? { Self.logger.notice("\($0, privacy: .public)") })
      super.init()
      Chrome.apply(to: window, toolbar: toolbar)
      Self.notificationNames.forEach { nc.addObserver(self, selector: #selector(changed(_:)), name: $0, object: window) } }
    @objc func changed(_ n: Notification) { guard let w = n.object as? NSWin, !Chrome.isIntact(w), !busy, !gaveUp else { return }
      let t = now()
      recent.removeAll { t - $0 > 2 }
      guard recent.count < 3, repairCount < 20 else { gaveUp = true
        log("rule editor chrome: giving up after \(repairCount) repairs")
        return }
      (busy, repairCount) = (true, repairCount + 1)
      recent.append(t)
      Chrome.apply(to: w, toolbar: toolbar)
      log("rule editor chrome: repair \(repairCount) on \(n.name.rawValue)")
      Task { [weak self] in self?.busy = false } } }
}
final class CGMon: @unchecked Sendable {
  static let count = UILock(initialState: 0)
  let lock = NSLock()
  var raw: Any?
  init(_ h: @escaping (NSEvent) -> NSEvent?) { raw = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: h)
    if raw != nil { Self.count.withLock { $0 += 1 } } }
  func remove() { guard let t = lock.withLock({ defer { raw = nil }
      return raw }) else { return }
    NSEvent.removeMonitor(t)
    Self.count.withLock { $0 -= 1 } }
}
@MainActor final class RuleEditorCloseGuard: NSObject {
  enum Answer { case save, dontSave, cancel }
  typealias Ask = @MainActor (REWP.ClosePrompt, NSWin, @escaping (Answer) -> Void) -> Void
  weak var window: NSWin?, btn: NSButton?, oTgt: AnyObject?
  var oAct: Selector?, mon: CGMon?, decide: (() -> RES.CloseDecision)?, discard: Act?, reqSave: (() async -> Void)?, ask: Ask?, asking = false, isActive = true
  static var activeMonitorCount: Int { CGMon.count.withLock { $0 } }
  static var key: UnsafeRawPointer { unsafeBitCast(Selector(("proxywomanRuleEditorCloseGuard")), to: UnsafeRawPointer.self) }
  static func installed(on w: NSWin) -> RuleEditorCloseGuard? { (objc_getAssociatedObject(w, key) as? RuleEditorCloseGuard).flatMap { $0.isActive ? $0 : nil } }
  @discardableResult static func install(on w: NSWin, decide: @escaping () -> RES.CloseDecision, discard: @escaping Act,
    requestSave: @escaping () async -> Void, ask: @escaping Ask = RuleEditorCloseGuard.sheet, requiresVisibleWindow: Bool = true) -> RuleEditorCloseGuard? { if let ex = installed(on: w) { ex.retarget()
      return ex }
    if requiresVisibleWindow, !w.isVisible { return nil }
    let g = RuleEditorCloseGuard(window: w, decide: decide, discard: discard, requestSave: requestSave, ask: ask)
    objc_setAssociatedObject(w, key, g, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    return g }
  init(window: NSWin, decide: @escaping () -> RES.CloseDecision, discard: @escaping Act, requestSave: @escaping () async -> Void, ask: @escaping Ask) {
    (self.window, self.decide, self.discard, reqSave, self.ask) = (window, decide, discard, requestSave, ask)
    super.init()
    let box = UILock<CGMon?>(initialState: nil)
    let tok = CGMon { [weak self, box] e in guard let self else { box.withLock { $0 }?.remove()
        return e }
      nonisolated(unsafe) let ev = e
      return MainActor.assumeIsolated { self.swallows(ev) } ? nil : e }
    box.withLock { $0 = tok }
    mon = tok
    retarget()
    nc.addObserver(self, selector: #selector(willClose(_:)), name: NSWin.willCloseNotification, object: window) }
  deinit { mon?.remove() }
  func retarget() { guard let cur = window?.standardWindowButton(.closeButton), cur !== btn else { return }
    restoreBtn()
    (btn, oTgt, oAct, cur.target, cur.action) = (cur, cur.target, cur.action, self, #selector(closeReq(_:))) }
  func restoreBtn() { if let b = btn, b.target === self { (b.target, b.action) = (oTgt, oAct) }
    (btn, oTgt, oAct) = (nil, nil, nil) }
  @objc func closeReq(_ s: Any?) { requestClose() }
  @objc func willClose(_ n: Notification) { tearDown() }
  func handleKeyDown(_ e: NSEvent) -> NSEvent? { swallows(e) ? nil : e }
  func swallows(_ e: NSEvent) -> Bool {
    guard isActive, let window, e.window === window, e.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock) == .command, e.charactersIgnoringModifiers?.lowercased() == "w" else { return false }
    requestClose()
    return true }
  func requestClose() { guard isActive, !asking, let window, let decide, let discard, let ask else { return }
    guard let p = REWP.closePrompt(decide()) else { discard()
      withExtendedLifetime(self) { window.close() }
      return }
    asking = true
    ask(p, window) { [weak self] ans in guard let self else { return }
      switch ans {
      case .save: guard let rs = reqSave else { asking = false
          return }
        Task { [weak self] in await rs()
          self?.asking = false }
      case .dontSave: asking = false
        discard()
        withExtendedLifetime(self) { window.close() }
      case .cancel: asking = false } } }
  func tearDown() { guard isActive else { return }
    isActive = false
    restoreBtn()
    mon?.remove()
    mon = nil
    nc.removeObserver(self)
    (decide, discard, reqSave, ask, asking) = (nil, nil, nil, nil, false)
    withExtendedLifetime(self) { if let window { objc_setAssociatedObject(window, Self.key, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) } } }
  static func makeAlert(_ p: REWP.ClosePrompt) -> (NSAlert, [Answer]) { let a = NSAlert()
    (a.alertStyle, a.messageText, a.informativeText) = (.warning, p.message, p.detail)
    var ans: [Answer] = []
    if p.canSave { a.addButton(withTitle: p.saveTitle)
      ans.append(.save) }
    let disc = a.addButton(withTitle: p.discardTitle)
    ans.append(.dontSave)
    if p.canSave { (disc.keyEquivalent, disc.keyEquivalentModifierMask) = ("d", .command) } else { disc.keyEquivalent = "\r" }
    a.addButton(withTitle: p.cancelTitle).keyEquivalent = "\u{1b}"
    ans.append(.cancel)
    return (a, ans) }
  static func sheet(_ p: REWP.ClosePrompt, window: NSWin, answer: @escaping (Answer) -> Void) { let (a, ans) = makeAlert(p)
    a.beginSheetModal(for: window) { r in let i = r.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
      answer(ans.indices.contains(i) ? ans[i] : .cancel) } }
}
struct CondRow: View {
  static let fieldW = RBM.fieldColumnWidth(), opW = RBM.operatorColumnWidth(), listW = RBM.fieldListWidth()
  static let nameK = "rules.editor2.row.name", valK = "rules.editor2.row.value", legK = "rules.editor2.legacyTag"
  let s: RES, rowID: UUID, store: FlowStore
  var focVal = false
  @State var ui = (didFoc: false, fields: false)
  var row: CRD? { s.document?.conditions.rows.item(rowID) }
  var body: some View { if let row { content(row) } }
  func content(_ row: CRD) -> some View { vCol { if ConditionRowPresentation.isReadOnly(row) { hBox(6) { Text(CP.rowSummary(row.row)).wide.copy
          lTxt(Self.legK).fCap.pad(6, 2).pill(Pal.neutralBadgeFillColor).sec
          delBtn }.aBox
      } else { editable(row, row.descriptor()) }
      ruleIssue(s, .conditionRow(rowID))
    }.pad(12).aBox.onAppear { ui.didFoc = true } }
  func editable(_ r: CRD, _ d: ConditionRowDescriptor) -> some View { let cert = r.field == .certificate
    return vCol(cert ? 8 : 6) { hBox { fieldDrop(r)
        keyCtrl(r, d)
        opCtrl(r, d)
        if !cert { if d.showsValue { valCtrl(r, d) } else { sp(0) } }
        delBtn }.zIndex(1)
      if cert, d.showsValue { hBox { Color.clear.sz(Self.fieldW, 1)
        valCtrl(r, d) } }
      if d.showsValue, let hint = ConditionRowPresentation.hint(field: r.field, name: r.name.isEmpty ? nil : r.name, op: r.op) { cap(hint) } } }
  func fieldDrop(_ r: CRD) -> some View { let dir: ConditionDirection = CFC.menuFields.contains(r.field) ? CFC.direction(of: r.field) : r.field.side == .response ? .response : r.field.side == .both ? .both : .request
    let title = CP.fieldTitle(r.field)
    return pBtn({ ui.fields.toggle() }) { dropLbl(title, tag: r.isLegacyField ? L(Self.legK) : nil) { dirIcon(dir) } }
      .lbl(L("rules.editor2.row.field"), help: dir.title()).aVal(Lf("rules.editor3.fieldValue", title, dir.title())).w(Self.fieldW).pop($ui.fields) { ScrollViewReader { proxy in
          vScr(0) { eachI(CFC.menuSections) { idx, sec in Text(sec.kind.title()).fnt(11, .medium).muted.padH(6).pad(.top, idx == 0 ? 2 : 10).pad(.bottom, 3).accessibilityAddTraits(.isHeader)
            ForEach(sec.entries, id: \.field) { e in let rt = CP.fieldTitle(e.field), dep = e.isDeprecated
              popRow(rt, sel: e.field == r.field, dim: dep, h: 24, { ui.fields = false
                edit { $0.setField(e.field) } }) { dirIcon(e.direction, dim: dep) }
                .off(dep).lbl(dep ? Lf("rules.editor3.deprecatedLabel", rt) : rt, help: dep ? L("rules.editor3.deprecated.tag") : e.direction.title()).aVal(e.direction.title()).id(e.field) } }
          }.pad(4).onAppear { proxy.scrollTo(r.field, anchor: .center) } }.sz(Self.listW, 360) } }
  @ViewBuilder func opCtrl(_ r: CRD, _ d: ConditionRowDescriptor) -> some View { let opK = "rules.editor2.row.operator"
    switch d.operatorControl {
    case .none: EmptyView()
    case .fixed(let t): Text(t).fnt.h(bH).fix.aL(opK).aVal(t)
    case .menu(let gs):
      let items = gs.enumerated().map { gi, g in g.enumerated().map { i, it in PickItem("\(gi).\(i)", it.title, r.isSelected(it), leg: it.isLegacy) } }
      menuPick(L(opK), fb: CP.operatorTitle(r.op), items) { id in let p = id.split(separator: ".").compactMap { Int($0) }
        if p.count == 2, gs.indices.contains(p[0]), gs[p[0]].indices.contains(p[1]) { edit { $0.select(gs[p[0]][p[1]]) } } }.w(Self.opW) } }
  @ViewBuilder func keyCtrl(_ r: CRD, _ d: ConditionRowDescriptor) -> some View { let setN: (String) -> Void = { v in edit { $0.setName(v) } }
    switch d.keyControl {
    case .none: EmptyView()
    case .autocomplete(let ph, let sc): keyFld(r, ph, sc).frame(minWidth: 96, idealWidth: 132, maxWidth: 160)
    case .text(let ph): keyFld(r, ph, false).frame(minWidth: 80, idealWidth: 120, maxWidth: 140)
    case .choices(let cs): choiceDrop(Self.nameK, [cs], r.name, CertificateFieldPresentation.title(key: r.name), false, setN)
    case .certificate(let gs, let leg):
      choiceDrop(Self.nameK, gs + (leg.map { [[$0]] } ?? []), r.name.isEmpty ? CertificateField.default.rawValue : r.name, CertificateFieldPresentation.title(key: r.name), false, setN) } }
  func keyFld(_ r: CRD, _ ph: String, _ sc: Bool) -> some View { SugField(binding(r, \.name) { $0.setName($1) }, ph, L(Self.nameK), .forField(r.field, nil, store: store)) {
      if sc { caseBtn(r.nameCaseSensitive, "rules.editor3.key.caseSensitive") { edit { $0.nameCaseSensitive.toggle() } } } } }
  @ViewBuilder func valCtrl(_ r: CRD, _ d: ConditionRowDescriptor) -> some View { let setV: (String) -> Void = { v in edit { $0.value = v } }
    switch d.valueControl {
    case .none: EmptyView()
    case .text(let sug):
      SugField(binding(r, \.value) { $0.value = $1 }, d.placeholder ?? "", L(Self.valK), sug && r.op != .regex ? .forField(r.field, r.name, .values, store: store) : nil, foc: focVal && !ui.didFoc, clr: true) {
        if d.showsValueCase { caseBtn(r.caseSensitive, "rules.builder.caseSensitive") { edit { $0.caseSensitive.toggle() } } } }.flexW(80).layoutPriority(1)
    case .dropdown(let cs): choiceDrop(Self.valK, [cs], r.value, r.value, true, setV).layoutPriority(1)
    case .groupedDropdown(let gs): choiceDrop(Self.valK, gs, r.value, r.value, true, setV).layoutPriority(1)
    case .date: dateBox(r.value, d.placeholder ?? "").flexW(120).layoutPriority(1) } }
  func dateBox(_ val: String, _ ph: String) -> some View { hBox(6) { if let d = ConditionDate.date(from: val) { let l = L(Self.valK)
        DatePicker(l, selection: bind({ d }, { v in if v != d { edit { $0.setDate(v) } } }), displayedComponents: .date).noLbl.datePickerStyle(.field).environment(\.locale, Locale(identifier: "en_US")).a11y(l)
        sp(0)
      } else { pBtn({ edit { $0.setDate(Date()) } }) { HStack { Text(val.isEmpty ? ph : val).fnt.muted
        sp(0)
        sf("calendar").muted }.hit }.lblK("rules.editor3.date.choose") }
      if !val.isEmpty { clearBtn { edit { $0.value = "" } } } }.fBox(h: bH) }
  func choiceDrop(_ k: String, _ gs: [[ConditionChoice]], _ sel: String, _ fb: String, _ fold: Bool, _ set: @escaping (String) -> Void) -> some View {
    let leg = fold ? gs.flatMap { $0.filter(\.isLegacy) } : [], cur = fold ? sel.lowercased() : sel
    let grp = fold ? gs.map { $0.filter { !$0.isLegacy } }.filter { !$0.isEmpty } + (leg.isEmpty ? [] : [leg]) : gs
    return menuPick(L(k), fb: fb, grp.map { $0.map { PickItem($0.value, $0.title, (fold ? $0.value.lowercased() : $0.value) == cur, leg: $0.isLegacy) } }, set).flexW(120) }
  var delBtn: some View { sqBtn("trash", L("rules.builder.deleteCondition"), del: true) { s.update { $0.conditions.removeRow(rowID) } }.off(!(s.document?.conditions.canRemoveRows ?? false)) }
  func edit(_ fn: (inout CRD) -> Void) { s.update { doc in if let i = doc.conditions.rows.pos(rowID) { fn(&doc.conditions.rows[i]) } } }
  func binding(_ fb: CRD, _ kp: KeyPath<CRD, String>, _ set: @escaping (inout CRD, String) -> Void) -> Bind<String> { bind({ (row ?? fb)[keyPath: kp] }, { new in edit { set(&$0, new) } }) }
}
let sugSp = "suggestionViewport"
struct SugHeightKey: EnvironmentKey { static let defaultValue: CG? = nil }
extension EnvironmentValues { var sugVH: CG? { get { self[SugHeightKey.self] } set { self[SugHeightKey.self] = newValue } } }
struct SugBottomKey: PreferenceKey { static let defaultValue: CG = 0
  static func reduce(value: inout CG, nextValue: () -> CG) { value = nextValue() } }
struct SugSource: Sendable {
  var key: String, load: @Sendable () -> [String]
  static func forField(_ f: ConditionField, _ name: String?, _ role: ConditionSuggestions.Role = .names, store: FlowStore) -> Self { let k = (name?.isEmpty ?? true) ? nil : name
    return Self(key: "\(f)|\(k ?? "")|\(role)") { ConditionSuggestions.values(field: f, name: k, role: role, in: store.recentFlows(limit: 300), limit: 500) } }
  static func forAction(_ t: ActionType, _ name: String?, _ role: ConditionSuggestions.Role = .names, store: FlowStore) -> Self? { let f: ConditionField? = switch t {
    case .modifyURL: .url case .modifyQuery: .queryParam case .editRequestHeaders: .requestHeader
    case .editResponseHeaders: .responseHeader case .editRequestCookies: .requestCookie case .editResponseCookies: .responseCookie
    default: nil }
    return f.map { forField($0, name, role, store: store) } }
}
struct SugField<Trailing: View>: View {
  struct UI { var xs: [String] = [], hi: Int?, fil: String?, ov = false, bot: CG = 0 }
  @Binding var text: String
  let ph, a11y: String, src: SugSource?
  var foc = false, clr = false
  let trail: Trailing
  @FocusState var onFoc: Bool
  @State var ui = UI()
  @Environment(\.sugVH) var vh
  init(_ text: Bind<String>, _ ph: String, _ a11y: String, _ src: SugSource? = nil, foc: Bool = false, clr: Bool = false, @ViewBuilder _ trail: () -> Trailing) {
    (_text, self.ph, self.a11y, self.src, self.foc, self.clr, self.trail) = (text, ph, a11y, src, foc, clr, trail()) }
  var opensUp: Bool { guard !ui.xs.isEmpty, let vh else { return false }
    let below = vh - ui.bot
    return below < CG(ui.xs.count) * 26 + 8 && (ui.bot - bH) > below }
  var body: some View { hBox(6) { TextField(ph, text: $text).flat.fnt.focused($onFoc).a11y(a11y).onKeyPress { p in switch p.key {
        case .downArrow: guard let src else { return .ignored }
          if !ui.xs.isEmpty { ui.hi = ui.hi.map { min($0 + 1, ui.xs.count - 1) } ?? 0 } else { let cur = text
            Task { await load(src, cur) } }
        case .upArrow: guard !ui.xs.isEmpty else { return .ignored }
          ui.hi = ui.hi.map { max($0 - 1, 0) } ?? ui.xs.count - 1
        case .return: guard let h = ui.hi, ui.xs.indices.contains(h) else { return .ignored }
          fill(ui.xs[h])
        case .escape: guard !ui.xs.isEmpty else { return .ignored }
          close()
        default: return .ignored }
        return .handled }
      if clr, !text.isEmpty { clearBtn { text = "" } }
      trail
    }.fBox(h: bH).overlay { rr().strokeBorder(sc(.accent), lineWidth: onFoc ? 1 : 0).noHit }.background { GeometryReader { Color.clear.preference(key: SugBottomKey.self, value: $0.frame(in: .named(sugSp)).maxY) } }
      .onPreferenceChange(SugBottomKey.self) { ui.bot = $0 }.overlay(alignment: opensUp ? .bottomLeading : .topLeading) { if !ui.xs.isEmpty {
          vBox { eachI(ui.xs) { idx, c in pBtn({ fill(c) }) { Text(c).fnt.fg(.textPrimary).line1(.middle).padH(8).frame(maxWidth: .infinity, minHeight: 26, alignment: .leading).bg(ui.hi == idx ? sc(.selection) : .clear).hit
          }.onHover { if $0 { ui.hi = idx } } } }.pad(.vertical, 3).frame(minWidth: 160, alignment: .leading).surf.shadow(color: .black.opacity(0.18), radius: 6, y: 2).aBox.aL("rules.editor2.row.suggestions").onHover { ui.ov = $0
              if !$0, !onFoc { close() } }.offset(y: (bH + 2) * (opensUp ? -1 : 1)) } }.onAppear { if foc { Task { onFoc = true } } }.task(id: text) { if text != ui.fil { ui.fil = nil }
        guard let src, onFoc, ui.fil == nil else { close()
          return }
        try? await Task.sleep(for: .milliseconds(200))
        if !cancelled { await load(src, text) } }.onCh(onFoc) { if !$0, !ui.ov { close() } }.onCh(src?.key) { close() } }
  func load(_ src: SugSource, _ typed: String) async { let fn = src.load, cands = await Task.detached(priority: .utility) { fn() }.value
    if !cancelled, typed == text { (ui.xs, ui.hi) = (ConditionSuggestions.matching(cands, typed: typed, limit: 8), nil) } }
  func close() { if !ui.xs.isEmpty { ui.xs = [] }
    (ui.hi, ui.ov) = (nil, false) }
  func fill(_ c: String) { (ui.fil, text) = (c, c)
    close() }
}
extension SugField where Trailing == EmptyView {
  init(_ text: Bind<String>, _ ph: String, _ a11y: String, _ src: SugSource? = nil, foc: Bool = false, clr: Bool = false) { self.init(text, ph, a11y, src, foc: foc, clr: clr) { EmptyView() } }
}
struct ActCard: View {
  static let valK = "rules.headers.value", impK = "rules.mapLocal.importing", upK = "rules.list.moveUp", dnK = "rules.list.moveDown"
  struct UI { var t = false, n = false, h = false, sh = false, cv = false, of = false, mf = false, ex: ActionType.Reason?, imp: Task<Void, Never>?, ms: Int? }
  let s: RES, store: FlowStore
  @Binding var a: ActionDraft
  let index, count: Int, state: ActionCardState, notices: [ActionCardNotice], warnings: [ActionWarning], issues: [ActionField: RuleDraftIssue], beginDrag: () -> NSItemProvider
  @State var ui = UI()
  var impBusy: Bool { s.importState == .importing }
  func flbl(_ k: String) -> String { Lf("rules.card.fieldLabel", index + 1, L(k)) }
  func aTitle(_ a: ManagedAsset) -> String { a.displayName.isEmpty ? L("rules.mapLocal.unknownAsset") : a.displayName }
  func pickURL(files: Bool = true, dirs: Bool = false, _ fn: @escaping (URL) async -> Void) { Task { if let u = await Panel.run(Panel.open(files: files, dirs: dirs)) { await fn(u) } } }
  var body: some View { let d = AED(draft: a), blocked = if case .blocked = state { true } else { false }
    vCol(6) { vCol { header(d)
        vCol { if blocked, issues[.type] == nil, let k = state.explanationKey { lCap(k, .caption, .fail) }
          iss(.type)
          if a.isOpaque { lCap("rules.card.opaque") } else { params(d) }
          hintRow
          stopRow
          iss(.final) }.pad(.leading, 30)
      }.overlay { if blocked { rr(8).stroke(Color.fail, lineWidth: 1.5).pad(-6) } }.opacity(state == .unreachable ? 0.5 : 1)
      forEach(warnings) { icLbl(L($0.localizationKey), Sym.warnOut, .pend, .caption).pad(.leading, 30) }
    }.aBox.a11y(Lf("rules.card.number", index + 1)).accessibilityAction(named: lTxt(Self.upK)) { move(-1) }.accessibilityAction(named: lTxt(Self.dnK)) { move(1) }.contextMenu { moveBtns } }
  @ViewBuilder func iss(_ f: ActionField) -> some View { if let i = issues[f] { cap(i.message(limits: s.limits), .caption, .fail) } }
  @ViewBuilder func iss(_ fs: [ActionField?]) -> some View { forEach(fs.reduce(into: [ActionField]()) { r, f in if let f, !r.contains(f) { r.append(f) } }) { iss($0) } }
  @ViewBuilder func fIss(_ k: String, _ t: Bind<String>, _ f: ActionField, mono: Bool = true, multi: Bool = false) -> some View { actField(k, t, mono: mono, multi: multi)
    iss(f) }
  @ViewBuilder var impFail: some View { if case .failed(let e) = s.importState { cap(e.message(), .caption, .fail) } }
  func upd(_ op: (inout RuleDocument, UUID) -> Void) { let id = a.id
    s.update { op(&$0, id) } }
  func header(_ d: AED) -> some View { let circle = Text(verbatim: "\(index + 1)").fCap.semi.mDig.sq(22).overlay(Circle().strokeBorder(sc(.separator), lineWidth: 1)).a11y(Lf("rules.card.number", index + 1))
    func row(_ inline: Bool) -> some View { hBox { circle
      typeDrop
      if inline { keyFld(d).frame(minWidth: 100, idealWidth: 140, maxWidth: 170) }
      sp(0)
      controls } }
    return ViewThatFits(in: .horizontal) { row(true)
      vCol { row(false)
        keyFld(d).pad(.leading, 30) } }.zIndex(1) }
  var typeDrop: some View { let title = L(a.type.titleKey), dir = a.type.direction
    return pBtn({ (ui.ex, ui.t) = (nil, true) }) { dropLbl(title, tag: a.type.isLegacyOnly ? L(CondRow.legK) : nil) { dirIcon(dir) } }
      .frame(minWidth: 130, idealWidth: RBM.actionTypeIdealWidth(), maxWidth: 240).lbl(flbl("rules.card.type"), help: dir.title()).aVal(Lf("rules.editor3.fieldValue", title, dir.title())).pop($ui.t) {
        let avail: (ActionType) -> ActionType.Availability = { s.document?.availability(of: $0, replacing: a.id) ?? .available }
        vCol(0) { vScr(0) { ForEach(ActionMenuPresentation.sections(availability: avail)) { sec in if sec.index > 0 { div.pad(.vertical, 4) }
          ForEach(sec.items) { it in let t = L(it.type.titleKey), av = it.isAvailable
            popRow(t, sel: it.type == a.type, dim: !av, trail: av ? nil : "nosign", { if let r = it.reason { ui.ex = r } else { ui.t = false
                upd { $0.changeType(of: $1, to: it.type) } }
            }) { dirIcon(it.direction, dim: !av) }.a11y(av ? t : Lf("rules.card.menuItem.unavailable", t)).aVal(it.direction.title()) } } }.pad(6)
          if let ex = ui.ex { div
            lCap(ActionType.explanationKey(ex), .callout, .pend).pad(10) } }.sz(RBM.actionTypePickerWidth(), 440) } }
  @ViewBuilder func keyFld(_ d: AED) -> some View { if !a.isOpaque, case .autocomplete(let ph) = d.keyControl {
      SugField($a.keyText, ph, flbl("rules.headers.name"), .forAction(a.type, nil, store: store)) { if d.showsKeyCase { let on = d.keyCaseOn
          caseBtn(on, "rules.editor3.key.caseSensitive") { a.setKeyCase(!on) } } } } }
  var controls: some View { hBox(6) { if !notices.isEmpty { noticeBadge }
      sf("line.3.horizontal").fnt(12).muted.sz(18, bH).hit
        .onDrag(beginDrag) { lTxt("rules.card.dragPreview", index + 1, L(a.type.titleKey)).fnt.fBox(hP: 10, vP: 6) }.accessibilityElement().lbl(Lf("rules.card.dragHandle", index + 1))
      sqMenu("ellipsis", Lf("rules.card.more", index + 1)) { moveBtns }
      sqBtn("plus.square.on.square", L("rules.builder.duplicateAction"), side: bH) { upd { $0.duplicateAction($1) } }
      sqBtn("trash", L("rules.builder.deleteAction"), del: true) { upd { $0.removeAction($1) } }.off(!(s.document?.canRemoveAction ?? false)) } }
  var noticeBadge: some View { let err = notices.contains(where: \.isError), tint: Color = err ? .fail : .pend
    return pBtn({ ui.n = true }) { ZStack(alignment: .topTrailing) { sf(err ? Sym.err : Sym.warn).fnt(15).col(tint).sz(26, bH)
        Text(verbatim: "\(notices.count)").fnt(9, .bold).mDig.col(.white).padH(4).pill(tint).offset(x: 2, y: 3) }.hit
    }.lbl(Lf(err ? "rules.card.errorCount" : "rules.card.noticeCount", index + 1, notices.count), help: notices.map { L($0.textKey) }.join("\n"))
      .pop($ui.n) { vCol { eachI(notices) { _, n in let e = n.isError, kind = L(e ? "rules.card.noticeKind.error" : "rules.card.noticeKind.warning")
        hTop(6) { sf(e ? Sym.err : Sym.warn).col(e ? .fail : .pend)
          lTxt(n.textKey).fCall.wrap }.aMix.a11y(Lf("rules.card.noticeItem", kind, L(n.textKey))) } }.pad(12).w(340, .leading) } }
  @ViewBuilder var moveBtns: some View { lBtn(Self.upK) { move(-1) }.off(index == 0)
    lBtn(Self.dnK) { move(1) }.off(index >= count - 1) }
  func move(_ d: Int) { if index + d >= 0, index + d < count { upd { $0.moveAction($1, by: d) } } }
  var hintRow: some View { pBtn({ ui.h.toggle() }) { hTop(4) { sf(ui.h ? Sym.down : Sym.right).font(.caption2).sz(10, 14)
        lTxt(a.type.hintKey).fCap.lineLimit(ui.h ? nil : 1).align(.leading).fixedSize(horizontal: false, vertical: ui.h)
        sp(0) }.muted.pad(8, 4).bgRR(sc(.sidebar)).hit
    }.aL(a.type.hintKey).aVal(L(ui.h ? "rules.card.hint.expanded" : "rules.card.hint.collapsed")) }
  var stopRow: some View { let stop = RBP.stopProcessing(for: a), hk = RBP.stopProcessingHintKey(for: a)
    return hBox(6) { bTog("rules.builder.stop", { stop.isOn }, { a.isFinal = $0 }).chk.fnt.off(stop.isLocked)
      pBtn({ ui.sh.toggle() }) { sf(Sym.info).fnt(11).muted }.lblK(hk).pop($ui.sh) { lTxt(hk).fCall.wrap.pad(12).w(280, .leading) }
      sp(8)
      if let k = state.labelKey { lTxt(k).fCap.semi.pad(6, 1).pill(Color.pend.opacity(0.2)).col(state == .final ? .pend : .secondary) } } }
  @ViewBuilder func params(_ d: AED) -> some View { switch a.type {
    case .modifyURL, .modifyQuery, .editRequestHeaders, .editResponseHeaders, .editRequestCookies, .editResponseCookies, .rewriteRequestBody, .rewriteResponseBody, .rewriteStatus, .delay, .comment, .magicString: editForm(d)
    case .mapRemote: remForm
    case .requestBreakpoint, .responseBreakpoint: if let k = d.legacyNoteKey { lCap(k) }
      if !s.liveBreakpoints { icLbl(L("rules.breakpoint.unavailable"), Sym.info, .secondary, .caption) }
    case .returnFile: fileForm
    case .returnDirectory: dirForm
    case .returnHandwritten: hwForm
    case .returnPreset: presetForm(d)
    case .mark: markForm(d)
    case .closeConnectionGraceful, .closeConnectionReset, .returnConnectTunnel, .noDecrypt, .hide: EmptyView() } }
  func editForm(_ d: AED) -> some View { let fs = a.editFields, tp = a.type
    return vCol { if !d.modes.isEmpty { hBox { menuPick(flbl("rules.form.method"), [d.modes.map { PickItem($0.id, $0.title, $0.id == d.selectedMode) }]) { a.setMode($0) }.w(RBM.modeDropdownWidth(d))
        if case .singleLine(let sug) = d.find { findBox(d, sug, false) } } }
      if d.showsStreamJSONPath {
        SugField($a.body.streamJSONPath, L("rules.bodyOperation.streamReplace.jsonPathPlaceholder"), flbl("rules.bodyOperation.streamReplace.jsonPath"), clr: true).fnt(12, mono: true).autocorrectionDisabled().maxW(.infinity)
        iss(.bodyStreamJSONPath) }
      if d.find == .multiLine { findBox(d, false, true) }
      valCtrl(d)
      if d.showsBodyScope { actDrop("rules.rewriteBody.scope", [(.all, "rules.rewriteBody.scope.all"), (.first, "rules.rewriteBody.scope.first")], 190, $a.body.scope) }
      if d.showsIncludeLocalResponses { lTog("rules.rewriteStatus.includeLocal", $a.status.includeLocalResponses) }
      if d.showsURLPreserveCredentials { lTog("rules.mapRemote.credentials", $a.url.preserveCredentials) }
      iss([fs.key, fs.find, fs.value, fs.list])
      if tp == .delay { lCap("rules.delay.help") }
      if tp == .rewriteResponseBody, a.body.mode == .streamReplace { lCap("rules.bodyOperation.streamReplace.help") }
      if tp == .magicString { lCap("rules.magicString.help")
        if ui.of { outBtn("rules.action.convertToReturnFile", "doc.badge.arrow.up") { let id = a.id
          ui.cv = true
          Task { await s.convertMagicStringToReturnFile(forAction: id)
            ui.cv = false } }.off(ui.cv || impBusy) } }
    }.task(id: tp == .magicString ? a.valueText : "") { ui.of = tp == .magicString && d.offersReturnFile } }
  @ViewBuilder func findBox(_ d: AED, _ sug: Bool, _ multi: Bool) -> some View {
    let label = flbl("rules.rewriteBody.find"), ph = L("rules.rewriteBody.find"), tog = caseBtn(a.matchCase, "rules.builder.caseSensitive") { a.matchCase.toggle() }
    if multi { actMulti(ph, label, $a.findText) { if d.showsValueCase { tog } } }
    else { SugField($a.findText, ph, label, sug ? .forAction(a.type, a.keyText, .values, store: store) : nil, clr: true) { if d.showsValueCase { tog } }.flexW(80) } }
  @ViewBuilder func valCtrl(_ d: AED) -> some View { switch d.value {
    case .none: EmptyView()
    case .line(let ph): let k = a.type == .rewriteStatus ? "rules.rewriteStatus.status" : a.type == .delay ? "rules.delay.milliseconds" : Self.valK
      SugField($a.valueText, ph, flbl(k), clr: true).maxW(a.type == .delay ? 220 : .infinity)
    case .bigEditor: VStack(alignment: .trailing, spacing: 6) {
      menuPick(flbl("rules.action.language"), [d.languages.map { PickItem($0.id, $0.title, $0.id == d.selectedLanguage) }]) { a.setEditorLanguage($0) }.w(RBM.languageDropdownWidth(d))
      codeBox($a.valueText, minH: 140, maxH: 320, bad: issues[a.editFields.value ?? .bodyReplacement] != nil, a11y: flbl(Self.valK)) }
    case .multiLine, .multiLineReplace: let ph = if case .multiLineReplace(let p) = d.value { p } else { L("rules.magicString.placeholder") }
      actMulti(ph, flbl(Self.valK), $a.valueText) { if !a.valueText.isEmpty { clearBtn { a.valueText = "" } } } } }
  var remForm: some View { let r = a.remote
    return vCol { hBox { dropPick(L("rules.mapRemote.scheme"), [RuleTargetScheme.http, .https].map { ($0, $0.rawValue) }, $a.remote.targetScheme).w(100)
        actField("rules.mapRemote.host", $a.remote.targetHost)
        actField("rules.mapRemote.port", $a.remote.targetPort).w(80) }
      iss([.targetScheme, .targetHost, .targetPort])
      hBox { actDrop("rules.mapRemote.path", [(.preserve, "rules.mapRemote.preserve"), (.replace, "rules.mapRemote.replace")], 170, $a.remote.pathChoice)
        if r.pathChoice == .replace { actField("rules.mapRemote.replace", $a.remote.replacementPath, mono: true) } }
      iss(.targetPath)
      if let p = r.preview { LabeledContent(L("rules.mapRemote.preview")) { Text(r.pathChoice == .preserve ? Lf("rules.mapRemote.previewPreserving", p) : p).mono.copy } }
      lTog("rules.mapRemote.credentials", $a.remote.preserveCredentials)
      cap(Lf("rules.mapRemote.credentialsHelp", r.preview ?? r.targetHost))
      lCap("rules.mapRemote.firstMapWins") } }
  @ViewBuilder func hdrs(_ rows: Bind<[HeaderFieldRow]>) -> some View { lTxt("rules.mapLocal.headers").font(.subheadline)
    ForEach(rows) { $r in let id = r.id, idx = rows.wrappedValue.pos(id) ?? 0
      vCol(4) { hBox(6) { actField("rules.headers.name", $r.name, mono: true)
        actField(Self.valK, $r.value, mono: true)
        hBox(2) { iconAct("chevron.up", Self.upK) { rows.wrappedValue.swapAt(idx, idx - 1) }.off(idx == 0)
          iconAct(Sym.down, Self.dnK) { rows.wrappedValue.swapAt(idx, idx + 1) }.off(idx >= rows.wrappedValue.count - 1)
          iconAct("minus.circle", "rules.headers.removeRow") { rows.wrappedValue.rm(id) } } }
        iss(.headerRow(id)) } }
    outBtn("rules.mapLocal.addHeader", "plus") { rows.wrappedValue.append(.init(name: "", value: "")) } }
  var fileForm: some View { let extra = issues[.status] != nil || issues.keys.contains { if case .headerRow = $0 { true } else { false } }
    return vCol { hBox { if impBusy, ui.imp != nil { spin(Self.impK)
          lTxt(Self.impK).sec
          outBtn("rules.mapLocal.cancelImport") { ui.imp?.cancel() }
        } else { outBtn("rules.action.browse") { pickURL { importFile($0) } }.off(impBusy)
          if let ast = a.file.asset { sf("doc").muted.noA11y
            Text(aTitle(ast)).fnt.line1(.middle)
            sf(Sym.ok).fg(.success).lblK("rules.mapLocal.fileReady")
          } else { lTxt("rules.mapLocal.noFile").fnt.sec }
          sp(0) } }
      iss(.file)
      impFail
      DisclosureGroup(isExpanded: bind({ ui.mf || extra }, { ui.mf = $0 })) { vCol {
          if let ast = a.file.asset, ast.importedAt != .distantPast { cap(Lf("rules.mapLocal.assetDetails", Fmt.size(Int(ast.size)), fmtDate(ast.importedAt, "yyyyMMMd HHmm"))) }
          if !s.reusableAssets.isEmpty { Menu(L("rules.mapLocal.reuse")) { ForEach(s.reusableAssets) { ast in Button(aTitle(ast)) { a.file.asset = ast } } }.fix }
          lCap("rules.mapLocal.copyHelp")
          actField("rules.mapLocal.status", $a.file.status).maxW(160)
          iss(.status)
          hdrs($a.file.headers) }.pad(.top, 6)
      } label: { lTxt("rules.action.moreOptions").fnt }
    }.dropDestination(for: URL.self) { urls, _ in guard let u = urls.first(where: \.isFileURL), !impBusy else { return false }
      importFile(u)
      return true } }
  func importFile(_ url: URL) { let id = a.id
    ui.imp?.cancel()
    ui.imp = Task { guard !cancelled else { return }
      await s.importFile(url, forAction: id)
      ui.imp = nil } }
  @ViewBuilder var dirForm: some View {
    LabeledContent(L("rules.mapLocalDirectory.directory")) { if a.directory.bookmark != nil { Text(a.directory.displayName).line1(.middle) } else { lTxt("rules.mapLocalDirectory.noDirectory").sec } }
    iss(.directory)
    HStack { outBtn("rules.mapLocalDirectory.choose") { let id = a.id
      pickURL(files: false, dirs: true) { await s.chooseDirectory($0, forAction: id) } }.off(impBusy)
      if impBusy { spin(Self.impK) } }
    impFail
    lCap("rules.mapLocalDirectory.liveHelp")
    fIss("rules.returnDirectory.prefix", $a.directoryPrefix, .directoryPrefix)
    lCap("rules.mapLocalDirectory.prefixHelp")
    lTog("rules.mapLocalDirectory.servesIndex", $a.directory.servesIndex)
    actDrop("rules.mapLocalDirectory.missing", [(.notFound, MissingFilePolicy.notFound.titleKey), (.network, MissingFilePolicy.network.titleKey)], 220, $a.directory.missing)
    hdrs($a.directory.headers) }
  var hwForm: some View { let lim = s.limits.handwrittenResponseBytes, t = a.handwrittenText
    return vCol(6) { codeBox($a.handwrittenText, minH: 120, maxH: 280, bad: issues[.handwritten] != nil, a11y: flbl("rules.handwritten.label"))
      lTxt("rules.handwritten.counter", HandwrittenCounter.bytes(t), lim).fCap.mDig.col(HandwrittenCounter.isOver(t, limit: lim) ? .fail : .secondary)
      iss(.handwritten) } }
  func presetForm(_ d: AED) -> some View { let gs = d.presetGroups.map { $0.map { PickItem($0.id, $0.title, $0.preset == a.preset) } }, cur = L(a.preset.titleKey)
    return vCol { menuPick(flbl("rules.preset.label"), fb: cur, gs) { if let p = PresetResponse.Preset(rawValue: $0) { a.preset = p } }.w(RBM.presetDropdownWidth(d, current: cur))
      if d.showsPresetLocation { hBox { lTxt("rules.preset.location").fnt
        actField("rules.preset.location", $a.presetLocation, mono: true) }
        iss(.presetLocation) }
      if d.showsPresetChallenge { fIss("rules.preset.challenge", $a.presetChallenge, .presetChallenge) }
      if d.showsPresetBody { fIss("rules.preset.body", $a.presetBody, .presetBody, multi: true) } } }
  func markForm(_ d: AED) -> some View { let m = a.mark, sl = L("rules.builder.sampleText")
    let bg = markPicker(0, "rules.builder.background", d.backgroundChoices, m.backgroundChoice) { a.mark.setBackground($0) }
    let fg = markPicker(1, "rules.builder.textColor", d.foregroundChoices, m.foregroundChoice) { a.mark.setForeground($0) }
    func paint(_ c: MarkColorChoice, _ st: String?) -> Color? { [.unchanged, .themeDefault].contains(c) ? nil : st.map { swatchCol($0).opacity(MCC.opacity(of: c)) } }
    let sample = Text(m.text.isEmpty ? sl : m.text).fnt.line1.pad(8, 2).col(paint(m.foregroundChoice, m.foreground) ?? sc(.textPrimary)).bgRR(paint(m.backgroundChoice, m.background) ?? .clear, 3).a11y(sl)
    return vCol { ViewThatFits(in: .horizontal) { hBox { bg
        fg
        sp(8)
        sample }
        vCol { hBox { bg }
          hBox { fg }
          sample } }
      iss([.markColor, .markForeground])
      if d.showsMarkText { fIss("rules.mark.text", $a.mark.text, .markText, mono: false) } } }
  @ViewBuilder func markPicker(_ slot: Int, _ k: String, _ cs: [MarkColorChoice], _ sel: MarkColorChoice, _ choose: @escaping (MarkColorChoice) -> Void) -> some View { let t = MCC.title(of: sel)
    lTxt(k).fnt.fix
    pBtn({ ui.ms = ui.ms == slot ? nil : slot }) { dropLbl(t) { markSwatch(sel) } }.a11y(flbl(k)).aVal(t).w(RBM.markDropdownWidth())
      .pop(bind({ ui.ms == slot }, { if !$0, ui.ms == slot { ui.ms = nil } })) { vScr(0) { eachI(cs) { idx, c in if idx == 2 { div.pad(.vertical, 3) }
          let rt = MCC.title(of: c), on = c == sel
          popRow(rt, sel: on, { ui.ms = nil
            choose(c) }) { markSwatch(c) }.a11y(rt).aSel(on) } }.pad(4).sz(RBM.markListWidth(), 360) } }
  func markSwatch(_ c: MarkColorChoice, side: CG = 16) -> some View { Group { switch c {
      case .unchanged: ZStack { Color.white
        Path { p in p.addLines([.zero, CGPoint(x: 0, y: side), CGPoint(x: side, y: side)])
          p.closeSubpath() }.fill(.black) }
      case .themeDefault: sf("circle.lefthalf.filled").fnt(side - 2).muted
      case .entry(let id): if let e = MCC.entry(id: id) { swatchCol(e.stored).opacity(e.opacity) } else { Color.clear }
      case .custom(let hex): swatchCol(hex) }
    }.sq(side).clipShape(rr(3)).rim(sc(.separator), 1, 3).noA11y }
}
