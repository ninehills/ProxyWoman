import AppKit
import CoreImage
import Darwin
import Localization
import SwiftUI
import UniformTypeIdentifiers
private typealias TP = TrafficPresentation
func fmtDate(_ d: Date, _ fmt: String, posix: Bool = false) -> String {
  let f = DateFormatter()
  f.locale = posix ? Locale(identifier: "en_US_POSIX") : L10n.locale
  if posix { f.dateFormat = fmt } else { f.setLocalizedDateFormatFromTemplate(fmt) }
  return f.string(from: d)
}
func cString(_ b: [CChar]) -> String { String(decoding: b.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) }
func linesOf(_ s: String) -> [String] { s.split(whereSeparator: \.isNewline).map { String($0).trm }.filter { !$0.isEmpty } }
struct PickItem: Identifiable {
  var id, title: String, on: Bool, leg = false
  init(_ id: String, _ title: String, _ on: Bool, leg: Bool = false) { (self.id, self.title, self.on, self.leg) = (id, title, on, leg) }
}
extension View {
  func line(_ e: Alignment, _ c: Color = sc(.separator)) -> some View { let v = e == .leading || e == .trailing
    return overlay(alignment: e) { c.frame(width: v ? 1 : nil, height: v ? nil : 1) } }
  var surf: some View { surf(sc(.content)) }
  func surf(_ f: Color, _ b: Color = sc(.separator), r: CG = SS.cornerRadius, lw: CG = 1) -> some View { bgRR(f, r).rim(b, lw, r) }
  func fBox(minH: CG? = nil, h: CG? = nil, hP: CG = 8, vP: CG = 0, bad: Bool = false) -> some View { pad(hP, vP).frame(minHeight: minH, alignment: .topLeading).frame(height: h).surf(sc(.content), bad ? .fail : sc(.separator)) }
  var iconMenu: some View { mLess.menuIndicator(.hidden) }
  var spin: some View { ProgressView().sm }
  func spin(_ k: String) -> some View { ProgressView().sm.aL(k) }
  func eachI<T>(_ xs: [T], @ViewBuilder _ r: @escaping (Int, T) -> some View) -> some View { ForEach(Array(xs.enumerated()), id: \.offset) { r($0.offset, $0.element) } }
  func cap(_ s: String, _ f: Font = .caption, _ c: Color = .secondary) -> some View { Text(s).font(f).col(c).wrap }
  func lCap(_ k: String, _ f: Font = .caption, _ c: Color = .secondary) -> some View { cap(L(k), f, c) }
  func icLbl(_ s: String, _ sym: String, _ c: Color, _ f: Font? = nil) -> some View { Label(s, systemImage: sym).font(f).col(c).wrap }
  func warnMsg(_ s: String, err: Bool = false, _ f: Font? = .caption) -> some View { icLbl(s, err ? Sym.err : Sym.warn, err ? .fail : .pend, f) }
  func iconAct(_ sym: String, _ k: String, _ a: @escaping Act) -> some View { Button(L(k), systemImage: sym, action: a).labelStyle(.iconOnly).bLess }
  func lFld(_ k: String, _ t: Bind<String>, _ p: String? = nil) -> some View { TextField(L(k), text: t, prompt: p.map { lTxt($0) }) }
  func lSec(_ k: String, @ViewBuilder _ c: () -> some View) -> some View { Section(L(k), content: c) }
  func segK<T: Hashable>(_ k: String, _ sel: Bind<T>, _ opts: [(T, String)]) -> some View { pickK(k, sel, opts, hide: true).pSeg }
  func vScr(_ s: CG = 8, @ViewBuilder _ c: () -> some View) -> some View { ScrollView { vCol(s, c).wide } }
  func outBtn(_ k: String, _ ic: String? = nil, h: CG = bH, pri: Bool = false, _ a: @escaping Act) -> some View { Button(action: a) { if let ic { lLbl(k, ic) } else { lTxt(k) } }.buttonStyle(BtnStyle(pri ? .primary : .outline, h)) }
  func sqBtn(_ sym: String, _ l: String, help: String? = nil, side: CG = icSide, tint: Color? = nil, del: Bool = false, _ a: @escaping Act) -> some View {
    Button(action: a) { sf(sym).col(tint ?? sc(del ? .failure : .textPrimary)) }.buttonStyle(BtnStyle(del ? .delSq : .icSq, del ? bH : side)).lbl(l, help: help) }
  func sqMenu(_ sym: String, _ l: String, side: CG = bH, @ViewBuilder _ c: () -> some View) -> some View { Menu(content: c) { sf(sym) }.menuStyle(.button).buttonStyle(BtnStyle(.icSq, side)).menuIndicator(.hidden).fix.lbl(l) }
  func icMenu(_ sym: String, _ l: String, help: String? = nil, @ViewBuilder _ c: () -> some View) -> some View { Menu(content: c) { sf(sym) }.iconMenu.lbl(l, help: help) }
  @ViewBuilder func sBox(_ k: String? = nil, _ s: CG = 8, pad p: CG = 12, @ViewBuilder _ c: () -> some View) -> some View { let inner = vCol(s, c).pad(p).wide
    if let k { GroupBox(L(k)) { inner } } else { GroupBox { inner } } }
  func sheetBox(_ t: String, _ f: Font = .headline, w: CG? = nil, pad: CG = 20, sp s: CG = 12, @ViewBuilder _ b: () -> some View, @ViewBuilder act: () -> some View) -> some View { vCol(s) { Text(t).font(f)
      b()
      HStack { sp
        act() } }.pad(pad).frame(width: w) }
  func kvRow(_ nk: String, _ vk: String, _ rk: String, _ n: Bind<String>, _ v: Bind<String>, ph: String? = nil, maxW: CG = 220, rnd: Bool = false, a11y: Bool = false, _ rm: @escaping Act) -> some View {
    @ViewBuilder func fld(_ l: String, _ t: Bind<String>, _ p: String?) -> some View { let b = TextField(l, text: t, prompt: p.map(Text.init)).noLbl, s = Group { if rnd { b.rnd } else { b } }
      if a11y { s.a11y(l) } else { s } }
    return hBox(6) { fld(L(nk), n, nil).maxW(maxW)
      fld(L(vk), v, ph)
      iconAct("minus.circle", rk, rm) } }
  func codeBox(_ t: Bind<String>, _ f: Font = .system(size: 12, design: .monospaced), minH: CG = 120, maxH: CG? = nil, ph: String? = nil, bad: Bool = false, a11y: String = "") -> some View {
    TextEditor(text: t).font(f).scrollContentBackground(.hidden).autocorrectionDisabled().frame(minHeight: minH, maxHeight: maxH).padH(-3)
      .overlay(alignment: .topLeading) { if let ph, t.wrappedValue.isEmpty { Text(ph).muted.pad(5, 8).noHit } }.fBox(minH: minH, vP: 4, bad: bad).a11y(a11y) }
  func popRow(_ t: String, sel: Bool, dim: Bool = false, h: CG = 26, trail: String? = nil, _ act: @escaping Act, @ViewBuilder _ lead: () -> some View) -> some View { pBtn(act) { hBox { lead()
      Text(t).fnt.line1
      sp(8)
      if let trail { sf(trail).fCap.sec }
      if sel { sf("checkmark").fnt(11) } }.fg(dim ? .textSecondary : .textPrimary).padH(6).h(h).bgRR(sel ? sc(.selection) : .clear).hit } }
  func banner(_ sym: String, _ tint: Color, bg: Color? = nil, @ViewBuilder _ c: () -> some View) -> some View { vBox { hBase { sf(sym).col(tint)
      c() }.pad(12, 8).bg(bg ?? tint.opacity(0.12))
      div } }
  func xBanner(_ sym: String, _ tint: Color, bg: Color? = nil, _ msg: String, _ dismiss: @escaping Act) -> some View { banner(sym, tint, bg: bg) { Text(msg).copy.wide
      iconAct("xmark", "common.close", dismiss) } }
  func clearBtn(_ a: @escaping Act) -> some View { pBtn(a) { sf("xmark").fnt(10, .semibold) }.muted.lblK("rules.builder.clearValue") }
  func caseBtn(_ on: Bool, _ hk: String, _ a: @escaping Act) -> some View { pBtn(a) { Text(verbatim: "Aa").fnt(11, .medium).fg(on ? .accent : .textSecondary) }.lblK(hk).aSel(on) }
  func emptyMsg(_ msg: String, hint: Bool = true) -> some View { vBox(6) { Text(msg)
      if hint { lTxt("toolWindow.empty.hint") } }.align(.center).sec.pad(24).noHit }
  func dropLbl(_ t: String, tag: String? = nil, @ViewBuilder _ lead: () -> some View = { EmptyView() }) -> some View { hBox(6) { lead()
      Text(t).fnt.fg(.textPrimary).line1.help(t)
      if let tag { Text(tag).fnt(10).pad(5, 1).pill(Pal.neutralBadgeFillColor).muted.line1.fix }
      sp(4)
      sf(Sym.down).fnt(11, .medium).muted.noA11y }.wide.fBox(h: bH).contentShape(rr()) }
  func dropMenu(_ l: String, _ t: String, @ViewBuilder _ c: () -> some View) -> some View { Menu(content: c) { dropLbl(t) }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).a11y(l).aVal(t) }
  func dropPick<V: Hashable>(_ l: String, _ opts: [(V, String)], _ sel: Bind<V>) -> some View {
    dropMenu(l, opts.first { $0.0 == sel.wrappedValue }?.1 ?? "") { Picker(l, selection: sel) { eachI(opts) { Text($1.1).tag($1.0) } }.pickerStyle(.inline).noLbl } }
  func menuPick(_ l: String, fb: String = "", _ gs: [[PickItem]], _ pick: @escaping (String) -> Void) -> some View { dropMenu(l, gs.joined().first(where: \.on)?.title ?? fb) { eachI(gs) { i, g in if i > 0 { div }
      ForEach(g) { it in Toggle(isOn: bind({ it.on }, { _ in pick(it.id) })) { Text(it.leg ? Lf("rules.editor3.legacyOption", it.title) : it.title) } } } } }
  func sRow(_ k: String, @ViewBuilder _ c: () -> some View) -> some View { hTop(16) { Text(k.isEmpty ? " " : L(k)).sec.w(sTitleW, .trailing).pad(.top, 3)
      vCol(6, c).wide } }
}
private let sTitleW = SettingsMetrics.titleColumnWidth()
struct BtnStyle: ButtonStyle {
  enum Kind { case outline, primary, icSq, delSq }
  @Environment(\.isEnabled) var on
  let k: Kind, sz: CG
  init(_ k: Kind, _ s: CG = icSide) { (self.k, sz) = (k, s) }
  func makeBody(configuration c: Configuration) -> some View { let pri = k == .primary, del = k == .delSq, sq = k == .icSq || del, p = c.isPressed
    let fill: Color = switch k { case .primary: sc(.accent).opacity(p ? 0.8 : 1) case .delSq: sc(p ? .failureSoftPressed : .failureSoft) case .outline, .icSq: sc(p ? .selection : .content) }
    return c.label.fnt(del ? 13 : 12, pri ? .medium : .regular).col(pri ? .white : sc(del ? .failure : .textPrimary)).padH(sq ? 0 : (pri ? 10 : 8)).frame(width: sq ? sz : nil, height: sq ? sz : nil).frame(minHeight: sq ? nil : sz)
      .surf(fill, pri ? .clear : sc(del ? .failureBorder : .separator)).opacity(on ? 1 : 0.5).contentShape(rr()) }
}
struct CapSwitch: ToggleStyle {
  @Environment(\.isEnabled) var on
  func makeBody(configuration c: Configuration) -> some View { pBtn({ c.isOn.toggle() }) { ZStack(alignment: c.isOn ? .trailing : .leading) { Capsule().fill(sc(c.isOn ? .accent : .separator))
      Circle().fill(.white).pad(2) }.sz(28, 16).animation(.easeOut(duration: 0.12), value: c.isOn) }.opacity(on ? 1 : 0.5).accessibilityRepresentation { Toggle(isOn: c.$isOn) { c.label } } }
}
struct TabStrip<Tab: Hashable>: View {
  let tabs: [Tab]
  @Binding var sel: Tab
  let title: (Tab) -> String
  var icon: (Tab) -> String? = { _ in nil }, acc: (Tab) -> AnyView? = { _ in nil }, iconOnly = false, maxW: CG? = nil, after: AnyView? = nil, trail: AnyView? = nil
  var body: some View { hBox(0) { forEach(tabs) { t in let on = t == sel, ex = acc(t), sym = icon(t), ico = iconOnly && sym != nil && !InspectorTabStripPolicy.showsTitle(selected: on), tl = title(t)
      hBox(0) { pBtn({ sel = t }) { hBox(4) { if let sym { sf(sym).icoSm.noA11y }
          if !ico { Text(tl).line1.frame(maxWidth: maxW, alignment: .leading) } }.pad(.leading, ico ? 0 : 10).pad(.trailing, ico ? 0 : (ex == nil ? 10 : 4))
          .frame(width: ico ? CG(InspectorTabStripPolicy.iconTabWidth) : nil, height: 30).hit.lbl(tl) }.aSel(on)
        if let ex { ex.pad(.trailing, 8) }
      }.fnt(12, on ? .medium : .regular).fg(on ? .textPrimary : .textSecondary).bg(on ? sc(.content) : .clear).overlay(alignment: .bottom) { if on { sc(.accent).h(SS.tabUnderline) } } }
      if let after { after }
      sp(0)
      if let trail { trail.pad(.trailing, 6) } }.bg(.toolbar).line(.bottom) }
}
extension ToolKeyPress { init(_ e: NSEvent) { self.init(keyCode: e.keyCode, characters: e.charactersIgnoringModifiers ?? "", modifiers: e.modifierFlags, isRepeat: e.isARepeat) } }
struct ToolTableKeyMonitor: NSViewRepresentable {
  let actions: ToolTableActions
  func makeNSView(context c: Context) -> ToolTableKeyMonitorView { let v = ToolTableKeyMonitorView()
    v.actions = actions
    return v }
  func updateNSView(_ v: ToolTableKeyMonitorView, context c: Context) { v.actions = actions }
  static func dismantleNSView(_ v: ToolTableKeyMonitorView, coordinator: ()) { v.rmMon() }
}
final class ToolTableKeyMonitorView: NSView {
  var actions = ToolTableActions(), mon: Any?
  override func viewDidMoveToWindow() { super.viewDidMoveToWindow()
    rmMon()
    if window != nil { mon = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in MainActor.assumeIsolated { self?.route(ToolKeyPress(e), from: e.window) ?? false } ? nil : e } } }
  func rmMon() { if let mon { NSEvent.removeMonitor(mon) }
    mon = nil }
  func route(_ p: ToolKeyPress, from w: NSWin?) -> Bool { guard let w, w === window, let tv = w.firstResponder as? NSTV, tv.window === w else { return false }
    let h = tv.enclosingScrollView ?? tv
    return h.convert(h.bounds, to: nil).insetBy(dx: -1, dy: -1).contains(convert(NSPoint(x: bounds.midX, y: bounds.midY), to: nil)) && actions.handle(p) }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override var acceptsFirstResponder: Bool { false }
}
enum ToolBarSymbol {
  static let target: CG = 24
  @MainActor static func image(_ n: String) -> some View { Image(systemName: n).sq(target).hit }
}
struct ToolBarAddButton: View {
  let label: String, action: Act
  var body: some View { Button(action: action) { ToolBarSymbol.image("plus") }.lbl(label) }
}
struct ToolWindowSkeleton<Top: View, Content: View, Bottom: View>: View {
  let enableTitle: String
  @Binding var isEnabled: Bool
  let description, order: String, legend: [ToolTableCommand], actions: ToolTableActions
  @ViewBuilder let top: Top, content: Content, bottom: Bottom
  var body: some View { let txt = ToolShortcutLegend.text(for: legend)
    vCol { vCol(4) { Toggle(enableTitle, isOn: $isEnabled).chk
      Text(description).fontWeight(.medium).wrap
      cap(order, .callout) }.wide
      top
      content.background(ToolTableKeyMonitor(actions: actions))
      Text(txt).fCap.sec.line1.help(txt)
      bottom }.pad(12) }
}
struct ToolWindowBottomBar<Add: View, More: View>: View {
  let removeLabel: String, canRemove: Bool, remove: Act, helpParagraphs: [String]
  @Binding var filter: ToolListFilter
  var showsMore = true
  @ViewBuilder let add: Add, more: More
  @State var ui = (filt: false, help: false)
  @FocusState var foc: Bool
  var body: some View { let fl = L("toolWindow.bar.filter"), ml = L("toolWindow.bar.more")
    vCol(6) { if ui.filt { TextField(fl, text: $filter.query, prompt: lTxt("toolWindow.bar.filterPrompt")).rnd.noLbl.focused($foc).a11y(fl) }
      hBox { hBox(4) { add
        Button(action: remove) { ToolBarSymbol.image("minus") }.lbl(removeLabel).off(!canRemove)
        Button { ui.help.toggle() } label: { ToolBarSymbol.image("questionmark.circle") }.lblK("toolWindow.bar.help").pop($ui.help, edge: .top) { vCol { forEach(helpParagraphs) { Text($0).wrap } }.w(320, .leading).pad(14) } }.bLess
        sp(8)
        lTog("toolWindow.bar.onlyEnabled", $filter.onlyEnabled).chk
        Toggle(isOn: $ui.filt) { Label(fl, systemImage: "line.3.horizontal.decrease.circle") }.toggleStyle(.button).sm.a11y(fl)
        if showsMore { Menu { more } label: { Text(ml) }.mLess.a11y(ml) } }
    }.wrap.layoutPriority(1).onCh(ui.filt) { if $0 { foc = true } else { filter.query = "" } } }
}
struct BreakpointFieldRow: View {
  let title: String
  @Binding var text: String
  var monospaced = false, isEditable = true
  var body: some View { LabeledContent { TextField(title, text: $text).noLbl.rnd.font(monospaced ? .body.monospaced() : .body).off(!isEditable).a11y(title) } label: { Text(title).noA11y } }
}
struct BreakpointHeaderEditRow: View {
  @Binding var row: HeaderFieldRow
  let remove: Act
  var body: some View { kvRow("breakpoints.editor.headerName", "breakpoints.editor.headerValue", "breakpoints.editor.removeHeader", $row.name, $row.value, maxW: 200, rnd: true, a11y: true, remove) }
}
struct BPInspector: View {
  let q: BreakpointQueueModel
  @Bindable var ed: BreakpointEditorModel
  let flows: FLM, rules: RulesEditorModel
  var body: some View { let tk = ed.ticket, req = tk.direction == .request, busy = q.isPerforming, off = busy || q.selectedID != ed.id
    vBox { if let n = q.notice { banner("exclamationmark.circle.fill", .pend) { lTxt(n.localizationKey).wide
        lBtn("breakpoints.notice.dismiss") { q.dismissNotice() } } }
      hBox(10) { sf("pause.circle.fill").col(.pend).noA11y
        lTxt(req ? "breakpoints.inspector.paused.request" : "breakpoints.inspector.paused.response").semi
        TimelineView(.periodic(from: .now, by: 1)) { ctx in let s = BreakpointCountdown.remainingSeconds(until: tk.deadline, now: ctx.date)
          lTxt("breakpoints.list.remaining", s).mDig.fCall.col(BreakpointCountdown.isWarning(remainingSeconds: s) ? .fail : Pal.neutralColor) }
        sp
        if busy { spin }
        if ed.canCollectBody { aBtn("breakpoints.action.collectBody") { await q.collectBodySelected() }.off(off) }
        aBtn("breakpoints.action.abort", .destructive) { await q.cancelSelected() }.off(off)
        aBtn("breakpoints.action.continue") { await q.continueSelected() }.key(.return).off(off || ed.isImportingFile) }.pad(12, 8)
      div
      Form { lSec(req ? "breakpoints.list.request" : "breakpoints.list.response") { if req { fld("breakpoints.editor.method", $ed.method, .method, edit: ed.canEditTarget)
            fld("breakpoints.editor.url", $ed.url, .url, mono: true, edit: ed.canEditTarget)
            if tk.isLocalRoute { lCap("breakpoints.editor.localRoute") }
          } else { if let u = tk.requestTarget.map(BreakpointURL.display) ?? tk.flowID.flatMap({ flows.collection.flow(id: $0)?.url }) { LabeledContent(L("breakpoints.editor.url")) { Text(verbatim: u).copy.line1(.middle) } }
            fld("breakpoints.editor.status", $ed.status, .status)
            fld("breakpoints.editor.reason", $ed.reason, .reason) }
          if tk.flowID == nil { lCap("breakpoints.editor.unrecorded") }
          let ns = tk.matchedRuleIDs.compactMap { rules.rules.item($0).map { RulePresentation.displayName($0.name) } }
          cap(ns.isEmpty ? Lf("breakpoints.editor.matchedRuleCount", tk.matchedRuleCount) : Lf("breakpoints.editor.matchedRules", ns.join(L("breakpoints.editor.nameSeparator")))) }
        lSec("breakpoints.editor.headers") { ForEach($ed.headers) { $r in let id = r.id
            BreakpointHeaderEditRow(row: $r) { ed.headers.rm(id) }
            issue(.header(id)) }
          Button(L("breakpoints.editor.addHeader"), systemImage: "plus") { ed.headers.append(.init(name: "", value: "")) }
          issue(.headers) }
        lSec("breakpoints.editor.body") { bodySec } }.formStyle(.grouped).off(busy)
      div
      hBox(10) { issue(.message)
        sp
        if busy { spin }
        lBtn("breakpoints.action.revert") { ed.revert() }.off(!ed.isDirty || busy) }.pad(16, 10) } }
  @ViewBuilder var bodySec: some View { if ed.isEncoded { pick("breakpoints.body.boundary", $ed.boundary, HTTPBoundarySelection.allCases.map { ($0, L($0.localizationKey)) }).pSeg
      if ed.canEditBody { lCap("breakpoints.body.decodedNotice") } }
    let c = ed.displayedBody
    switch c {
    case .text where ed.canEditBody: TextEditor(text: $ed.bodyText).mono.minH(160)
    case .readOnlyText(let tr): RawTextView(text: ed.bodyText, isTruncated: tr).minH(160)
    case .hex(let d, _): HexView(data: d, style: ViewerStyle()).minH(160)
    default: EmptyView() }
    if ed.replacementFile == nil, let k = c.messageKey { let l = ed.limits, m: String = switch c {
      case .tooLargeToCollect: Lf(k, Fmt.size(l.breakpointBodyBytes))
      case .readOnlyText: Lf(k, Fmt.size(Int(clamping: ed.ticket.bodyLength ?? 0)), Fmt.size(l.editorBodyBytes))
      case .budgetExhausted: Lf(k, Fmt.size(l.editorMemoryBytes))
      default: L(k) }
      cap(m) }
    if ed.hasHiddenDecodedEdit { lCap("breakpoints.body.hiddenDecodedEdit") }
    if let f = ed.replacementFile { cap(Lf("breakpoints.body.replacementFile", f.fileName, Fmt.size(Int(clamping: f.size)))) }
    if ed.isImportingFile { hBox(6) { spin
      lCap("breakpoints.body.importing") } }
    if ed.canReplaceBodyFromFile { aBtn("breakpoints.action.replaceFromFile") { if let u = await Panel.run(Panel.open()) { await ed.replaceBody(from: u) } }.off(q.isPerforming || ed.isImportingFile) }
    issue(.body) }
  @ViewBuilder func fld(_ k: String, _ t: Bind<String>, _ f: BreakpointEditorField, mono: Bool = false, edit: Bool = true) -> some View { BreakpointFieldRow(title: L(k), text: t, monospaced: mono, isEditable: edit)
    issue(f) }
  @ViewBuilder func issue(_ f: BreakpointEditorField) -> some View { if let e = ed.fieldErrors[f] { lCap(e.localizationKey, .caption, .fail) } }
}
struct ComposeView: View {
  let app: AM, flows: FLM
  @State var closeText = ""
  var body: some View { let ws = app.compose, tit: (ComposeViewModel) -> String = { ComposeWorkspaceModel.title(of: $0) }, msg = ws.pendingClose.flatMap { ws.tabs.item($0)?.closeAssessment.messageText }
    hBox(0) { vCol(0) { lTxt("compose.page.drafts").fnt(12, .semibold).muted.padH(10).h(30)
        if ws.parked.isEmpty { lCap("compose.page.drafts.empty", .caption, sc(.textSecondary)).pad(10, 4) }
        else { vScr(0) { ForEach(ws.parked) { e in let t = tit(e.model)
          hBox(4) { pBtn({ ws.reopen(e.id) }) { Text(t).line1(.middle).wide.h(SS.rowHeight).hit }.a11y(t)
            pBtn({ Task { await ws.discardParked(e.id) } }) { sf("trash").icoSm.sq(icSide).hit }.muted.lblK("compose.page.deleteDraft")
          }.fnt(12).pad(.leading, 10).pad(.trailing, 4) } } }
        sp(0) }.w(SS.sourceBarWidth + 30).bg(.sidebar)
      div
      vBox { let addBtn = pBtn({ ws.newBlankTab() }) { sf("plus").sq(30).hit }.muted.lblK("compose.page.newTab")
        TabStrip(tabs: ws.tabs.map(\.id), sel: bind({ ws.selectedID ?? UUID() }, { ws.selectedID = $0 }), title: { ws.tabs.item($0).map(tit) ?? "" },
          acc: { id in AnyView(pBtn({ Task { await ws.requestClose(id) } }) { sf("xmark").icoSm.sq(18).hit }.lblK("compose.page.closeTab")) }, maxW: 220, after: AnyView(addBtn))
        if let m = ws.selected { ComposeEditor(m: m, app: app, flows: flows).id(m.id) }
        else { vBox(12) { sf("paperplane").fnt(28).muted.noA11y
          lTxt("compose.page.empty").muted
          lBtn("compose.page.newTab") { ws.newBlankTab() } }.fill } }.bg(.content)
    }.frame(minWidth: 820).onDisappear { ws.cancelPendingClose() }.onChange(of: msg, initial: true) { _, t in if let t { closeText = t } }.alert(ComposeCloseAssessment.titleText, isPresented: bindOn({ ws.pendingClose != nil })) {
        aBtn("compose.close.saveDraft") { await ws.resolveClose(.saveDraft) }
        aBtn("compose.close.discard", .destructive) { await ws.resolveClose(.discard) }
        aBtn("common.cancel", .cancel) { await ws.resolveClose(.cancel) }
      } message: { Text(closeText) } }
}
struct ComposeEditor: View {
  enum Tab: Int { case query, headers, body, options }
  static let methods = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]
  @Bindable var m: ComposeViewModel
  let app: AM, flows: FLM
  @Environment(\.openWindow) var ow
  @State var ui = (tab: Tab.query, hdrs: false, pick: false)
  var body: some View { VSplitView { vBox { hBox { hBox(0) { lFld("compose.method", $m.draft.method).noLbl.mono.w(92)
            Menu { forEach(Self.methods) { k in Button(k) { m.draft.method = k } } } label: { sf(Sym.down) }.mLess.lblK("compose.method.menu") }
          lFld("compose.url", bind({ m.draft.url }, { m.setURL($0) }), "compose.url.placeholder").noLbl.mono
          if m.isSending { spin
            lBtn("compose.cancel", .cancel) { m.cancel() }.escKey }
          else { aBtn("compose.send") { await m.send() }.key(.return).buttonStyle(.borderedProminent).off(!m.isSendEnabled) }
        }.padH(12).pad(.top, 12).pad(.bottom, 6)
        if let n = m.notice { icLbl(n, "info.circle.fill", .pend).wide.padH(12).pad(.bottom, 4) }
        issues(m.shownIssues)
        segK("compose.sections.accessibility", $ui.tab, [(.query, "compose.tab.query"), (.headers, "compose.tab.headers"), (.body, "compose.tab.body"), (.options, "compose.tab.options")]).pad(12, 8)
        div
        tabBody.fill }.minH(260)
      respPane.minH(200) } }
  @ViewBuilder var tabBody: some View { let d = m.draft
    switch ui.tab {
    case .query:
      let rows = d.query.rows, qr = { m.draft.query.rows.item($0) }
      listForm(rows.isEmpty, "compose.query.empty", "compose.query.add", "compose.query.help", { m.draft.appendQueryRow(name: "", value: "") }) { ForEach(rows) { r in
          kvRow("compose.query.name", "compose.query.value", "compose.query.remove", bind({ qr(r.id)?.name ?? "" }, { if $0 != qr(r.id)?.name { m.draft.setQueryName(r.id, $0) } }),
            bind({ qr(r.id)?.value ?? "" }, { let cur = qr(r.id)?.value, v: String? = cur == nil && $0.isEmpty ? nil : $0
              if v != cur { m.draft.setQueryValue(r.id, v) } }), ph: r.value == nil ? L("compose.query.noEquals") : nil) { m.draft.removeQueryRow(r.id) }.mono } }
    case .headers:
      let all = m.issues
      listForm(d.headers.isEmpty, "compose.headers.empty", "compose.headers.add", "compose.headers.framingHelp", { m.draft.headers.append(.init(name: "", value: "")) }) { ForEach($m.draft.headers) { $r in
          kvRow("compose.headers.name", "compose.headers.value", "compose.headers.remove", $r.name, $r.value) { m.draft.headers.rm(r.id) }.mono
          issues(all.filter { $0.field == .header(r.id) }) } }
    case .body: bodyTab
    case .options: Form { Section { lTog("compose.options.applyRules", $m.draft.policy.applyRules)
        lCap("compose.options.applyRules.help") }
      Section { TextField(L("compose.options.timeout"), value: $m.draft.policy.timeoutSeconds, format: .number).maxW(260)
        lCap("compose.options.timeout.help")
        pickK("compose.options.httpVersion", $m.draft.policy.http1Only, [(false, "compose.options.httpVersion.automatic"), (true, "compose.options.httpVersion.http1")]) }
      Section { lCap("compose.options.notice") } }.formStyle(.grouped) } }
  @ViewBuilder func issues(_ xs: [ComposeDraftIssue]) -> some View { if !xs.isEmpty { vCol(2) { eachI(xs) { warnMsg($1.localizedDescription, err: $1.severity == .error) } }.wide.padH(12).pad(.bottom, 4) } }
  func listForm(_ empty: Bool, _ ek: String, _ ak: String, _ fk: String, _ add: @escaping Act, @ViewBuilder _ rows: () -> some View) -> some View { Form { Section { if empty { lCap(ek) }
      rows()
      Button(L(ak), systemImage: "plus", action: add) } footer: { lCap(fk) } }.formStyle(.grouped) }
  var bodyTab: some View { let d = m.draft
    return vCol { Picker(L("compose.body.mode"), selection: bind({ d.body.mode }, { mode in guard let mode else { return }
        if mode == .file { if d.body.mode != .file { ui.pick = true } } else { m.draft.switchBody(to: mode) }
      })) { ForEach(ComposeBodyMode.allCases) { k in lTxt(k.localizationKey).tag(Optional(k)).selectionDisabled(k != .file && !d.canSwitchBody(to: k)) } }.pSeg.fix
      if let r = d.body.omissionReason { warnMsg(Lf("compose.body.omitted", r), nil) }
      if let e = m.fileError { warnMsg(e, err: true, nil) }
      switch d.body {
      case .text, .hex:
        let hex = if case .hex = d.body { true } else { false }
        TextEditor(text: bind({ switch m.draft.body { case .text(let s), .hex(let s): s default: "" } }, { m.draft.body = hex ? .hex($0) : .text($0) })).mono
        if hex { lCap("compose.body.hexHelp")
          if !d.canSwitchBody(to: .text) { lCap("compose.body.textUnavailable") } }
      case .pending:
        hBox { spin
          Text(m.importProgressText ?? "").mono
          sp
          lBtn("compose.body.importCancel") { m.cancelImport() } }
        sp
      default:
        if case .file(let f) = d.body { hBox { sf("doc")
            Text(f.summary).mono.copy
            sp
            if m.isImportingFile { spin }
            lBtn("compose.body.file.replace") { ui.pick = true }.off(m.isImportingFile)
            aBtn("compose.body.file.remove", .destructive) { await m.removeFile() } }
        } else { lBtn("compose.body.file.choose") { ui.pick = true }.off(m.isImportingFile) }
        lCap("compose.body.file.hint")
        sp }
    }.pad(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .fileImporter(isPresented: $ui.pick, allowedContentTypes: [.data], allowsMultipleSelection: false) { if case .success(let us) = $0, let u = us.first { Task { await m.attachFile(u) } } } }
  var respPane: some View { vCol(0) { hBox(10) { lTxt("compose.response.title").fHead
        if m.isSending { spin
          lTxt("compose.state.sending").sec }
        sp
        if let fid = m.result?.flowID { if flows.shownFlow(id: fid) != nil { lBtn("compose.flowLink") { (app.shell.page, flows.autoSelectsLatest) = (.traffic, false)
              if !flows.visible.contains(where: { $0.id == fid }) { flows.filter = FlowFilter() }
              flows.selectedID = fid
              toMain(ow) }.buttonStyle(.link)
          } else { lTxt("compose.flowLink.cleared").sec } } }.pad(12, 8)
      div
      if let res = m.result { vCol(6) { if let r = res.response { let sec = res.elapsed.map { Double($0.components.seconds) + Double($0.components.attoseconds) / 1e18 }
            hBox(10) { Text(verbatim: "\(r.status) \(r.reason)").mono.semi.col(r.status < 400 ? .ok : .fail)
              lTxt("compose.response.summary", Fmt.duration(sec), Fmt.size(Int(clamping: r.bodyBytes))).sec.mDig } }
          if let s = res.partialNotice { warnMsg(s, nil) }
          if let s = res.failureMessage { warnMsg(s, err: true, nil) }
          if let s = res.deliveryNotice { icLbl(s, "questionmark.circle.fill", .pend) } }.pad(12, 8)
        if let r = res.response { segK("compose.response.title", $ui.hdrs, [(true, "compose.response.headers"), (false, "compose.response.body")]).fix.padH(12).pad(.bottom, 6)
          div
          let st = app.prefs.viewerStyle
          if ui.hdrs { NVTable(rows: (r.headers + r.trailers).map { NameValue(name: $0.name, value: $0.value) }, style: st) }
          else { vCol(0) { if r.truncated { lTxt("compose.response.truncated", Fmt.size(r.body.count), Fmt.size(Int(clamping: r.bodyBytes))).fCap.sec.pad(12, 4) }
            BodyView(data: r.body, contentType: r.headers.value(for: "Content-Type"), contentEncoding: r.headers.value(for: "Content-Encoding"), isCaptureTruncated: r.truncated || res.isPartial, style: st).equatable().id(res.id) } } }
      } else { lTxt("compose.response.placeholder").sec.fill } }.bg(Color(nsColor: .textBackgroundColor)) }
}
struct RepeatSheet: View {
  @Bindable var m: RepeatRunModel
  @Environment(\.dismiss) var dismiss
  var body: some View { let ready = m.phase == .ready
    sheetBox(L("repeat.sheet.title"), .title2.bold(), w: 520, pad: 24, sp: 14) { Text("\(m.draft.method) \(m.draft.url)").mono(.callout).sec.lineLimit(2).truncationMode(.middle).copy
      Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) { row("repeat.sheet.count", .count, \.count)
        row("repeat.sheet.concurrency", .concurrency, \.concurrency)
        row("repeat.sheet.interval", .interval, \.intervalMilliseconds, step: 100)
        GridRow { Color.clear.sq(0)
          bTog("repeat.sheet.applyRules", { m.options.applyRules }, { m.options.applyRules = $0 }) } }.off(!ready)
      if m.requiresConfirmation { Toggle(Lf("repeat.safety.confirm", m.options.count), isOn: $m.confirmedUnsafe).off(!ready) }
      if !ready { let p = m.progress
        vCol(4) { ProgressView(value: Double(p.finished), total: Double(max(p.total, 1)))
          lTxt("repeat.sheet.progress", p.started, p.total, p.succeeded, p.failed, p.cancelled).fCall.mDig } }
      if !m.failures.isEmpty { vCol(4) { lTxt("repeat.sheet.failures", RepeatRunModel.failureLimit).fHead
        vScr(3) { eachI(m.failures) { _, f in cap(f.index > 0 ? Lf("repeat.sheet.failureRow", f.index, f.message, f.code) : Lf("repeat.sheet.failureRunRow", f.message, f.code), .caption, .fail).copy } }.frame(maxHeight: 120) } }
      lCap("repeat.sheet.resultsHint")
    } act: { lBtn("repeat.sheet.close") { dismiss() }.escKey
      lBtn("repeat.sheet.cancel") { m.cancel() }.off(m.phase != .running)
      aBtn("repeat.sheet.start") { await m.start() }.defKey.off(!m.canStart) }.onDisappear { m.cancel() } }
  @ViewBuilder func row(_ k: String, _ f: RepeatField, _ kp: KeyPath<RepeatOptions, Int>, step: Int = 1) -> some View { let l = L(k), rg = f.range
    GridRow { Text(l)
      hBox(6) { TextField(l, text: bind({ m.text(of: f) }, { m.setText($0, of: f) })).rnd.align(.trailing).w(80).noLbl
        Stepper(l, value: bind({ min(max(m.options[keyPath: kp], rg.lowerBound), rg.upperBound) }, { m.setText("\($0)", of: f) }), in: rg, step: step).noLbl } }
    if let msg = m.message(of: f) { GridRow { Color.clear.sq(0)
      cap(msg, .caption, .fail) } } }
}
struct ToolTab: View {
  enum GC: Hashable { case none, pre(NetworkPreset), custom
    init(_ s: NetworkSelection?) { self = switch s { case nil: .none case .preset(let p): .pre(p) case .custom: .custom } } }
  struct Row: Identifiable { let id: UUID, en: Bool, host, extra: String, port: Int?, method: String?, entry: TrafficFilterEntry? }
  struct UI {
    var sel: Set<UUID> = [], host = "", port = "", met = "", path = "", syn = PatternSyntax.literal
    var pre = NetworkPreset.threeG, drf = NetworkProfileDraft(NetworkPreset.medium.profile), err: String?, flt = ToolListFilter(), clr = false }
  static let anyK = "traffic.field.any"
  let m: TrafficToolsModel, health: PatternHealthMonitor, tab: TrafficToolsTab
  @State var ui = UI()
  @FocusState var hostFoc: Bool
  var cond: Bool { tab == .conditions }
  var allow: Bool { tab == .allow }
  var blk: Bool { tab == .block }
  var list: TrafficPolicyError.List { switch tab { case .allow: .allow case .block: .block case .conditions: .hostRules } }
  func portStr(_ p: Int?) -> String { p.map(String.init) ?? L(Self.anyK) }
  func mWarn(_ s: String) -> String? { let t = s.trmL
    return t.contains(where: \.isLowercase) ? RuleDraftWarning.methodCase(t).message() : nil }
  func colW(_ min: CG, _ t: String) -> CG { TableHeaderMetrics.columnWidth(minimum: min, title: t) }
  var body: some View { let pol = m.policy, ks: (String, String, String, String) = switch tab {
    case .allow: ("traffic.allow.title", "traffic.allow.hint", "traffic.allow.order", "traffic.allow.empty")
    case .block: ("traffic.block.title", "traffic.block.hint", "traffic.block.order", "traffic.block.empty")
    case .conditions: ("traffic.conditions.enable", "traffic.conditions.hint", "traffic.conditions.order", "traffic.conditions.hostRulesEmpty") }
    let rows: [Row] = cond
      ? pol.conditions.hostRules.map { .init(id: $0.id, en: $0.enabled, host: $0.hostPattern, extra: TP.label(of: $0.selection), port: $0.port, method: nil, entry: nil) }
      : (allow ? pol.allowEntries : pol.blockEntries).map { .init(id: $0.id, en: $0.enabled, host: TP.hostTitle(of: $0.matcher), extra: TP.pathTitle(of: $0.matcher.path), port: $0.matcher.port, method: $0.matcher.method, entry: $0) }
    let vis = rows.filter { ui.flt.includes(enabled: $0.en, fields: [$0.host, portStr($0.port), $0.method ?? "", $0.extra]) }
    let ch = ui.sel.intersection(vis.map(\.id)), has = !ch.isEmpty, tgt = ToolSelectionToggle.targetEnabled(for: rows.filter { ch.contains($0.id) }.map(\.en))
    let rm: MAct = { if cond { m.removeHostConditions(ch) } else { m.removeEntries(ch) }
      ui.sel = [] }
    var act = ToolTableActions(new: { hostFoc = true })
    if has { (act.delete, act.toggleEnabled) = (rm, { if let tgt { if cond { m.setHostConditions(ch, enabled: tgt) } else { m.setEntriesEnabled(ch, enabled: tgt) } } }) }
    let en = bind({ allow ? m.policy.allowEnabled : blk ? m.policy.blockEnabled : m.policy.conditions.enabled }, { if allow { m.setAllowEnabled($0) } else if blk { m.setBlockEnabled($0) } else { m.setConditionsEnabled($0) } })
    return ToolWindowSkeleton(enableTitle: L(ks.0), isEnabled: en, description: L(ks.1), order: L(ks.2), legend: [.new, .delete, .toggleEnabled], actions: act, top: { topView }, content: {
      tableView(vis).alternatingRowBackgrounds(.enabled).onDeleteCommand { if has { rm() } }.overlay { if rows.isEmpty { emptyMsg(L(ks.3)) } else if vis.isEmpty { emptyMsg(L("toolWindow.noMatches"), hint: false) } }
    }, bottom: { ToolWindowBottomBar(removeLabel: L("traffic.action.remove"), canRemove: has, remove: rm, helpParagraphs: [L(ks.1), L(ks.2)], filter: $ui.flt,
        add: { ToolBarAddButton(label: L("traffic.action.add")) { hostFoc = true } },
        more: { lBtn("toolWindow.bar.clearAll", .destructive) { ui.clr = true }.off(rows.isEmpty) }).confirmationDialog(L("toolWindow.bar.clearAllTitle"), isPresented: $ui.clr) {
          lBtn("toolWindow.bar.clearAllConfirm", .destructive) { if cond { m.clearHostConditions() } else { m.clearEntries(in: list) }
            ui.sel = [] }
          cancelBtn } message: { lTxt("toolWindow.bar.clearAllMessage") }
      hBase { TextField(L("traffic.field.host"), text: $ui.host, prompt: Text((!cond ? ui.syn.hint() : nil) ?? L("traffic.field.hostPrompt"))).focused($hostFoc).onSubmit(addItem)
        if !cond { let s = L("traffic.field.syntax")
          Picker(s, selection: $ui.syn) { eachI(PatternSyntax.allCases) { Text($1.title()).tag($1) } }.pickerStyle(.menu).fix.help(s) }
        lFld("traffic.field.port", $ui.port, Self.anyK).w(allow ? 90 : 70).onSubmit(addItem)
        if blk { lFld("traffic.field.method", $ui.met, Self.anyK).w(90).onSubmit(addItem)
          TextField(L("traffic.field.pathPrefix"), text: $ui.path, prompt: Text(verbatim: "/api")).onSubmit(addItem) }
        else if cond { pick("traffic.field.selection", $ui.pre, NetworkPreset.allCases.map { ($0, TP.title(of: $0)) }, hide: true).fix }
        lBtn("traffic.action.add", addItem) }
      if blk, let w = mWarn(ui.met) { icLbl(w, Sym.warnOut, .pend, .caption) }
      if let e = ui.err { warnMsg(e, err: true) }
      if blk { lCap("traffic.block.pathHint", .callout).wide }
    }).onAppear { if cond, case .custom(let p) = pol.conditions.global { ui.drf = NetworkProfileDraft(p) } } }
  @ViewBuilder func tableView(_ vis: [Row]) -> some View { let ml = L("traffic.field.method")
    switch tab {
    case .allow: Table(vis, selection: $ui.sel) { baseCols }
    case .block: Table(vis, selection: $ui.sel) { baseCols
      TableColumn(ml) { r in let w = r.method.flatMap(mWarn)
        Text(r.method ?? L(Self.anyK)).col(w == nil ? .primary : .pend).help(w ?? "") }.width(colW(80, ml))
      TableColumn(L("traffic.field.pathPrefix")) { Text($0.extra).mono } }
    case .conditions: Table(vis, selection: $ui.sel) { baseCols
      TableColumn(L("traffic.field.selection")) { Text($0.extra).line1 } }.minH(90) } }
  @TableColumnBuilder<Row, Never> var baseCols: some TableColumnContent<Row, Never> { let el = L("traffic.field.enabled"), pl = L("traffic.field.port")
    TableColumn(el) { r in Toggle(el, isOn: bind({ r.en }, { if cond { m.setHostCondition(r.id, enabled: $0) } else { m.setEntryEnabled(r.id, enabled: $0) } })).noLbl.chk }.width(colW(52, el))
    TableColumn(L("traffic.field.host")) { r in if let e = r.entry { vCol(2) { hBox(4) { Text(r.host).mono
          icMenu("chevron.up.chevron.down", L("traffic.field.syntax")) { forEach(PatternSyntax.allCases) { s in Button { ui.err = m.setEntrySyntax(e.id, list: list, to: s).map(TP.message) } label: {
              if s == e.matcher.hostSyntax { Label(s.title(), systemImage: "checkmark") } else { Text(s.title()) } } } }.aVal(e.matcher.hostSyntax.title()) }
        if e.enabled && health.isDisabled(e.matcher) { lLbl("pattern.disabled.badge", Sym.warn).fCap.col(.pend).help(L("pattern.disabled.help.entry")) } }
      } else { Text(r.host).mono } }
    TableColumn(pl) { Text(portStr($0.port)) }.width(colW(allow ? 80 : 70, pl)) }
  @ViewBuilder var topView: some View { switch tab {
    case .allow: if m.allowListIsInertHint { lCap("traffic.allow.inertHint", .callout, .pend).wide }
    case .block: pickK("traffic.block.mode", bind({ m.policy.blockMode }, { m.setBlockMode($0) }), [(.show, "traffic.block.modeShow"), (.hide, "traffic.block.modeHide")]).pickerStyle(.radioGroup).horizontalRadioGroupLayout()
    case .conditions:
      let g = m.policy.conditions.global, ch = GC(g)
      Picker(L("traffic.conditions.global"), selection: bind({ ch }, { selectGlobal($0) })) { lTxt("traffic.conditions.globalNone").tag(GC.none)
        forEach(NetworkPreset.allCases) { Text(TP.title(of: $0)).tag(GC.pre($0)) }
        div
        lTxt("traffic.conditions.custom").tag(GC.custom) }.maxW(420)
      if let g { Text(TP.summary(of: g.profile)).fCall.mDig.sec }
      if ch == .custom { hBase { pField("traffic.field.download", $ui.drf.downloadText, true)
        pField("traffic.field.upload", $ui.drf.uploadText, true)
        pField("traffic.field.latency", $ui.drf.latencyText, false)
        pField("traffic.field.loss", $ui.drf.lossText, false)
        lBtn("traffic.action.apply", applyCustom).off(ui.drf.profile.map { NetworkSelection.custom($0) == g } ?? true) } }
      div
      lTxt("traffic.conditions.hostRules").fHead } }
  func pField(_ k: String, _ t: Bind<String>, _ unlim: Bool) -> some View { let l = L(k)
    return vCol(2) { Text(l).fCap.sec
      TextField(l, text: t, prompt: unlim ? lTxt("traffic.conditions.unlimited") : nil).noLbl.align(.trailing).w(100).onSubmit(applyCustom) } }
  func selectGlobal(_ c: GC) { switch c {
    case .none: m.setGlobalCondition(nil)
    case .pre(let p): m.setGlobalCondition(.preset(p))
    case .custom: if case .custom(let p) = m.policy.conditions.global { ui.drf = NetworkProfileDraft(p) }
      if let p = ui.drf.profile { m.setGlobalCondition(.custom(p)) } } }
  func applyCustom() { guard let p = ui.drf.profile else { return }
    ui.drf = ui.drf.clamped
    m.setGlobalCondition(.custom(p)) }
  func fail<T>(_ r: Result<T, TrafficPolicyError>) -> TrafficPolicyError? { if case .failure(let e) = r { e } else { nil } }
  func addItem() { let pt = ui.port.trmL, p: Int?
    if pt.isEmpty { p = nil } else if let n = Int(pt) { p = n } else { ui.err = TP.message(for: .init(list: list, index: nil, code: .invalidPort))
      return }
    let err = switch tab {
    case .allow: fail(m.addAllow(host: ui.host, port: p, syntax: ui.syn))
    case .block: fail(m.addBlock(host: ui.host, port: p, scheme: nil, method: ui.met, pathPrefix: ui.path, syntax: ui.syn))
    case .conditions: fail(m.addHostCondition(host: ui.host, port: p, selection: .preset(ui.pre))) }
    if let err { ui.err = TP.message(for: err) } else { (ui.host, ui.port, ui.met, ui.path, ui.err) = ("", "", "", "", nil) } }
}
struct SettingsWindow: View {
  struct UI {
    var q = "", hist: [SettingsPage] = [.general], idx = 0, tr = false, cp = false
    var lang = LanguagePreference.standard.choice, rst = false, cb = false, rg = false, hi = false
    var auto = false, add = false, byp = false, hlp = false, cl = false, flt = "", pat = "", bt = "", sel, err: String? }
  static let sideW = SettingsMetrics.sidebarWidth()
  static let hostName: String = { var b = [CChar](repeating: 0, count: Int(MAXHOSTNAMELEN) + 1)
    let n = gethostname(&b, b.count) == 0 ? cString(b) : ""
    return n.isEmpty ? L("certificateBlock.localMachine") : n }()
  @Bindable var app: AM
  @State var ui = UI()
  @FocusState var sslFoc: Bool
  var pol: DecryptionPolicy { app.settings.decryption }
  var sslHosts: [String] { (ui.auto ? app.settings.passthrough.sorted() : pol.excludedHosts).filter { ui.flt.isEmpty || $0.localizedCaseInsensitiveContains(ui.flt) } }
  func norm(_ s: String) -> String? { HostPattern.normalizedUserPattern(s) }
  func same(_ a: String, _ b: String) -> Bool { norm(a) == norm(b) }
  var body: some View { hBox(0) { vCol(12) { lFld("settingsWindow.searchSettings", $ui.q).rnd.pad([.horizontal, .top], 12).aL("settingsWindow.searchSettingsHelp")
        List(selection: $app.page) { lSec("sidebarView.apps") { rows([.general, .appearance, .privacy, .trafficControl, .https]) }
          lSec("settingsWindow.integration") { rows([.tools, .mcp]) }
          lSec("settingsWindow.advanced") { rows([.advanced]) } }.listStyle(.sidebar) }.w(Self.sideW).background(.regularMaterial)
      div
      content
    }.toolbar { ToolbarItemGroup(placement: .navigation) { Button { nav(-1) } label: { sf("chevron.left") }.off(ui.idx == 0).lblK("settingsWindow.back").aID("settings.back")
        Button { nav(1) } label: { sf(Sym.right) }.off(ui.idx + 1 >= ui.hist.count).lblK("settingsWindow.forward").aID("settings.forward") }
      ToolbarItem(placement: .principal) { Text(app.page.title).fHead }
    }.frame(minWidth: 830, idealWidth: 980, minHeight: 660, idealHeight: 760).onAppear { if ui.hist[ui.idx] != app.page { (ui.hist, ui.idx) = ([app.page], 0) } }.onCh(app.page) { p in if ui.tr { ui.tr = false
          return }
        guard ui.hist[ui.idx] != p else { return }
        ui.hist = Array(ui.hist.prefix(ui.idx + 1)) + [p]
        ui.idx = ui.hist.count - 1
      }.sheet($app.advProxy) { AdvProxySheet(app: app) } }
  @ViewBuilder var content: some View { switch app.page {
    case .trafficControl:
      @Bindable var nav = app.tNav
      vBox { pick("traffic.window.title", $nav.tab, TrafficToolsTab.allCases.map { ($0, $0.title) }, hide: true).pSeg.pad(12)
        div
        ToolTab(m: app.traffic, health: app.health, tab: nav.tab).id(nav.tab) }.fill
    case .https:
      vCol(0) { sslPane
        lCap("settings.https.undecryptedHint").pad([.horizontal, .bottom], 20) }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    default:
      ScrollViewReader { rd in ScrollView { pageBody.pad(24).wide }.onCh(app.certHi) { ui.q = ""
            withAnimation { rd.scrollTo("certificate", anchor: .center) } }.onAppear { if app.certHi != nil { rd.scrollTo("certificate", anchor: .center) } } } } }
  @ViewBuilder var pageBody: some View {
    @Bindable var s = app.settings
    let p = $s.preferences
    switch app.page {
    case .general:
      vCol(16) { sRow("generalPane.contentLayoutLabel") { pickK("generalPane.contentLayout", p.contentLayout, [(.vertical, "generalPane.vertical"), (.horizontal, "generalPane.horizontal")], hide: true).pickerStyle(.radioGroup)
          lCap("generalPane.contentLayoutHelp") }
        sRow("generalPane.menuBarLabel") { Toggle(Lf("generalPane.menuBarIcon", appName), isOn: p.showMenuBarIcon) }
        sRow("generalPane.truncationLabel") { pickK("generalPane.truncation", p.truncation, [(.head, "generalPane.head"), (.middle, "generalPane.middle"), (.tail, "generalPane.tail")], hide: true).w(120) }
        div
        sRow("advancedProxySheet.portLabel") { PortEditor(app: app) }
        sRow("") { vCol(9) { lTog("generalPane.autoSystemProxy", p.autoOverrideSystemProxyAtLaunch)
          cap(Lf("generalPane.autoSystemProxyHelp", appName))
          lTog("generalPane.autoRecording", p.autoStartRecordingAtLaunch)
          lCap("generalPane.autoRecordingHelp")
          lLbl("httpTransport.capabilityTitle", "network")
          cap(HTTPTransportPresentation.capabilityDescription())
          lBtn("appCommands.advancedProxyAction") { app.advProxy = true } } }
        div
        sRow("generalPane.behaviorLabel") { lTog("generalPane.alertOnQuit", p.alertOnQuit) }
        sRow("generalPane.languageLabel") { pick("generalPane.language", $ui.lang, LanguageChoice.allCases.map { ($0, $0.nativeName ?? L("generalPane.languageChoice.system")) }, hide: true).fix.onCh(ui.lang) { c in
            LanguagePreference.standard.choice = c
            ui.rst = c.changesLanguage(from: l10n.languageCode, systemLanguages: LanguagePreference.systemLanguages, bundle: L10n.bundle) } }
        div
        certBlock.id("certificate")
      }.lAlert("generalPane.languageRestart.title", $ui.rst, "generalPane.languageRestart.message", appName) { lBtn("generalPane.languageRestart.restartNow") { app.restart(using: .system) { NSApp.terminate(nil) } }
        lBtn("generalPane.languageRestart.later", .cancel) {} }
    case .appearance: appearancePane(p)
    case .privacy:
      sRow("privacyPane.dataCollectionLabel") { lTxt("privacyPane.noDataCollection").fHead
        cap(Lf("privacyPane.privacyExplanation", appName), .body)
        if let u = appRepoURL { Link(L("privacyPane.sourceCode"), destination: u) } }
    case .tools:
      sBox("messagePane.copy", 14) { sRow("toolsPane.copyFormatLabel") { pick("toolsPane.copyFormat", p.copyFormat, [(.curl, "cURL")], hide: true).w(110) }
        Toggle(Lf("toolsPane.copyProxy", appName), isOn: p.copyAddsProxy)
        lTog("toolsPane.preserveHeaders", p.copyPreservesOriginalHeaders)
        lCap("toolsPane.preserveHeadersHelp") }
    case .mcp: MCPPane(settings: s, mcp: app.mcp)
    case .advanced: advancedPane
    case .trafficControl, .https: EmptyView() } }
  var certBlock: some View { let meta = try? CertificateMetadata(pemEncoded: app.ca.rootCertificatePEM), trusted = app.isCATrusted, cert = app.caStore.certificateURL, hi = ui.hi
    let name = meta.map { Lf("certificateBlock.name", $0.commonName, Self.hostName, $0.serialNumberPrefix) } ?? Lf("certificateBlock.fallbackName", appName, Self.hostName)
    return hTop(14) { sf("person.text.rectangle.fill").fnt(44).col(.accentColor)
      vCol(7) { Text(name).fCall.fontWeight(.medium).copy
        if let meta { lTxt("certificateBlock.validFrom", Fmt.certificateDate(meta.validFrom))
          lTxt("certificateBlock.validUntil", Fmt.certificateDate(meta.validUntil)) }
        else { lTxt("certificateBlock.metadataFailed").col(.red) }
        lLbl(trusted ? "certificateBlock.trusted" : "certificateBlock.untrusted", trusted ? "checkmark.seal.fill" : Sym.warn).col(trusted ? .green : .orange)
        HStack { lBtn("certificateBlock.installAndTrust", installCert).buttonStyle(.borderedProminent).off(ui.cb || trusted)
          if ui.cb { spin }
          lBtn("certificateBlock.regenerate") { ui.rg = true }.off(trusted)
          Menu(L("sslProxyingList.more")) { lBtn("certificateBlock.installOnMac", installCert).off(ui.cb || trusted)
            lBtn("appCommands.showInFinder") { NSWorkspace.shared.activateFileViewerSelecting([cert]) }
            lBtn("certificateBlock.copyPath") { pbCopy(cert.path) }
            lBtn("certificateBlock.exportAction", app.expCert)
            div
            lBtn("appCommands.removeTrustAction", app.rmTrust).off(!trusted) }.fix }
        lTxt(trusted ? "certificateBlock.regenerateTrustedHelp" : "certificateBlock.installHelp").sec
        if let e = app.lastError { Text(e).col(.red).copy } }.fCap.wide
    }.pad(14).surf(hi ? Color.accentColor.opacity(0.12) : .ctrlBg, hi ? .accentColor : .secondary.opacity(0.2), r: 8, lw: hi ? 2 : 1).onAppear { app.chkTrust() }.task(id: app.certHi) { guard app.certHi != nil else { return }
        ui.hi = true
        do { try await Task.sleep(for: .seconds(4)) } catch { return }
        withAnimation { ui.hi = false } }.lAlert("certificateBlock.regenerateTitle", $ui.rg, "certificateBlock.regenerateMessage", appName) {
        lBtn("certificateBlock.regenerateConfirm", .destructive) { app.regenCert(.system) { NSApp.terminate(nil) } }
        lBtn("certificateBlock.cancel", .cancel) {} } }
  func installCert() { guard !ui.cb else { return }
    ui.cb = true
    Task { await app.installCertificate()
      ui.cb = false } }
  func appearancePane(_ p: Bind<Preferences>) -> some View {
    let themes: [(ThemeMode, String)] = [(.system, "appearancePane.systemTheme"), (.light, "appearancePane.lightTheme"), (.dark, "appearancePane.darkTheme")], ac = Color.accentColor
    return vCol(18) { sBox("appearancePane.interface", 12) { sRow("appearancePane.fontSizeLabel") { pick("appearancePane.fontSize", p.fontSize, Preferences.fontSizeRange.map { ($0, "\($0)") }, hide: true).w(90) }
        sRow("") { lTog("appearancePane.monospaced", p.monospaced)
          lCap("appearancePane.fontHelp") }
        sRow("appearancePane.bodyTabsLabel") { lTog("appearancePane.wordWrap", p.wordWrap)
          lTog("appearancePane.showInvisibles", p.showInvisibles) }
        sRow("appearancePane.otherLabel") { lTog("appearancePane.zebraRows", p.zebraRows)
          lTog("appearancePane.showResourceUsage", p.showResourceUsage)
          lCap("appearancePane.resourceUsageHelp") } }
      sBox("appearancePane.timeFormat", 10) { lTog("appearancePane.use24Hour", p.use24HourTime)
        lTog("appearancePane.fullTime", p.fullTimeFormat)
        lCap("appearancePane.fullTimeHelp") }
      GroupBox(L("appearancePane.theme")) { hBox(12) { ForEach(themes, id: \.0) { t, k in let on = p.wrappedValue.theme == t, n = L(k)
          pBtn({ p.wrappedValue.theme = t }) { vBox(8) { ZStack { hBox(0) { Color(nsColor: t == .dark ? .darkGray : .white)
                Color(nsColor: t == .light ? .white : .darkGray) }
                hBox(5) { rr(3).fill(ac.opacity(0.4)).w(24)
                  vBox(5) { forEach([0, 1, 2, 3]) { _ in Capsule().fill(ac.opacity(0.5)).h(3) } } }.pad(10) }.h(62).clipShape(rr(5))
              HStack { Text(n)
                sp(0)
                if on { sf(Sym.ok).col(ac) } }.fCall
            }.pad(8).surf(on ? ac.opacity(0.1) : .clear, on ? ac : .secondary.opacity(0.3), r: 8) }.a11y(n).aSel(on) } }.pad(10) }
      lBtn("advancedProxySheet.resetDefaults") { let d = Preferences()
        (p.wrappedValue.theme, p.wrappedValue.fontSize) = (d.theme, d.fontSize)
        for kp: WritableKeyPath<Preferences, Bool> in [\.monospaced, \.wordWrap, \.showInvisibles, \.zebraRows, \.showResourceUsage, \.use24HourTime, \.fullTimeFormat] { p.wrappedValue[keyPath: kp] = d[keyPath: kp] } } } }
  var advancedPane: some View { let cur = app.prefs.conditionBodyLimitMiB, pre = Preferences.conditionBodyLimitMiBPresets, opts = pre.contains(cur) ? pre : (pre + [cur]).sorted()
    let cmd = TerminalProxyCommand.exportLine(host: app.listenHost, port: app.listeningPort ?? app.settings.port), limL = L("advancedPane.conditionBodyLimit")
    return vCol(20) { sBox("appCommands.systemProxy", 12) { sRow("advancedPane.setupLabel") { lTxt("advancedPane.setupHelp")
          Text(app.proxyOn ? Lf("advancedPane.proxyOwned", appName) : L("advancedPane.proxyUnowned"))
          cap(Lf("advancedPane.originalProxy", app.upstreamProxyDescription)).copy }
        lTog("advancedPane.restoreProxy", .constant(true)).off(true)
        lCap("advancedPane.restoreProxyExplanation") }
      div
      sRow("advancedPane.recordingLabel") { lTog("advancedPane.deleteOldFlows", .constant(true)).off(true)
        cap(Fmt.deletionLimits(maxFlows: FlowStore.defaultMaxFlows, maxSpilledBytes: FlowStore.defaultMaxSpilledBytes))
        lCap("advancedPane.deletionLimitsHelp")
        lBtn("advancedPane.editAction") {}.off(true) }
      sRow("advancedPane.ruleBodyLimitLabel") { hBox { Text(limL)
          Picker(limL, selection: bind({ cur }, { app.setConditionBodyLimitMiB($0) })) { eachI(opts) { lTxt("advancedPane.conditionBodyLimitOption", $1).tag($1) } }.noLbl.fix }
        lCap("advancedPane.conditionBodyLimitHelp") }
      sRow("advancedPane.terminalLabel") { lBtn(ui.cp ? "advancedPane.copied" : "advancedPane.copyTerminalProxy") { pbCopy(cmd)
          ui.cp = true }
        Text(cmd).mono(.caption).copy.wrap
        lCap("advancedPane.terminalProxyHelp") } }.onCh(cmd) { ui.cp = false } }
  var sslPane: some View { let hosts = sslHosts
    return vCol(12) { bTog("flowDetailView.enableDecryption", { pol.enabled }, { v in updSSL { $0.enabled = v } })
      lCap("sslProxyingList.sslListHelp")
      sBox(nil, 10, pad: 6) { segK("sslProxyingList.list", $ui.auto, [(false, "sslProxyingList.exclusions"), (true, "sslProxyingList.automaticPassthrough")])
        lCap(ui.auto ? "sslProxyingList.automaticPassthroughHelp" : "sslProxyingList.exclusionsHelp")
        lFld("sslProxyingList.filterShortcut", $ui.flt).rnd.focused($sslFoc)
        lTxt("sslProxyingList.name").font(.caption.bold()).sec
        List(selection: $ui.sel) { forEach(hosts) { h in Toggle(h, isOn: bind({ ui.auto || !pol.disabledExcludedHosts.contains { same($0, h) } }, { sslSet($0, h) })).mono.tag(h) } }
          .listStyle(.inset).minH(210).overlay { if hosts.isEmpty { lTxt("sslProxyingList.noHosts").sec.noHit } }
        HStack { Button { ui.add = true } label: { sf("plus") }.lblK("sslProxyingList.addExclusion").off(ui.auto)
          Button { if let s = ui.sel { sslRm(s) } } label: { sf("minus") }.off(ui.sel == nil || !hosts.contains(ui.sel ?? "")).lblK("sslProxyingList.removeSelection")
          sp
          Menu(L("sslProxyingList.more")) { lBtn("sslProxyingList.clearAllAction", .destructive) { ui.cl = true }.off(ui.auto ? app.settings.passthrough.isEmpty : pol.excludedHosts.isEmpty) }.fix } }
      HStack { lBtn("sslProxyingList.bypassSettings") { (ui.bt, ui.byp) = (app.prefs.systemBypassDomains.join("\n"), true) }
        sp
        Button { ui.hlp = true } label: { sf("questionmark.circle") }.bLess.lblK("sslProxyingList.sslHelp") }
    }.pad(20).frame(minWidth: 500, minHeight: 480).onCh(ui.auto) { ui.sel = nil }.background { lBtn("appCommands.filter") { sslFoc = true }.key("f").hidden() }.sheet($ui.add) {
        sheetBox(L("sslProxyingList.addExclusion"), w: 400, pad: 24, sp: 14) { lFld("sslProxyingList.patternPlaceholder", $ui.pat).onSubmit(sslAdd)
          if let e = ui.err { cap(e, .caption, .red) }
        } act: { lBtn("common.cancel") { ui.add = false }
          lBtn("sslProxyingList.add", sslAdd).defKey } }.sheet($ui.byp) { sheetBox(L("bypass.title"), .title2.bold(), w: 480, pad: 24) { lCap("bypass.intro", .body)
          codeBox($ui.bt, .callout.monospaced(), minH: 160, maxH: 160)
          lCap("bypass.syntax")
          if app.proxyOn { lCap("bypass.reapply", .caption, .orange) }
        } act: { lBtn("certificateBlock.cancel", .cancel) { ui.byp = false }.escKey
          lBtn("upstream.apply") { (app.prefs.systemBypassDomains, ui.byp) = (linesOf(ui.bt), false) }.defKey } }.lAlert("sslProxyingList.clearListQuestion", $ui.cl, "sslProxyingList.clearListHelp") { cancelBtn
        lBtn("sslProxyingList.clearAll", .destructive, sslClear) }.lAlert("sslProxyingList.sslHelp", $ui.hlp, "sslProxyingList.sslHelpMessage") { lBtn("advancedProxySheet.ok", .cancel) {} } }
  func updSSL(_ fn: (inout DecryptionPolicy) -> Void) { var u = pol
    fn(&u)
    app.setDec(u) }
  func sslSet(_ on: Bool, _ h: String) { if ui.auto { if !on { app.pt.remove(h) }
      return }
    updSSL { u in u.disabledExcludedHosts.removeAll { same($0, h) }
      if !on { u.disabledExcludedHosts.append(h) } } }
  func sslAdd() { guard let h = norm(ui.pat) else { ui.err = L("sslProxyingList.invalidPattern")
      return }
    updSSL { if !$0.excludedHosts.contains(where: { norm($0) == h }) { $0.excludedHosts.append(h) } }
    (ui.pat, ui.err, ui.add, ui.sel) = ("", nil, false, h) }
  func sslRm(_ h: String) { if ui.auto { app.pt.remove(h) } else { updSSL { u in u.excludedHosts.removeAll { $0 == h }
      u.disabledExcludedHosts.removeAll { same($0, h) } } }
    ui.sel = nil }
  func sslClear() { if ui.auto { app.pt.hosts.forEach { app.pt.remove($0) } } else { updSSL { ($0.excludedHosts, $0.disabledExcludedHosts) = ([], []) } }
    ui.sel = nil }
  func rows(_ ps: [SettingsPage]) -> some View { ForEach(ps.filter { $0.matches(ui.q) }) { Label($0.title, systemImage: $0.icon).tag($0) } }
  func nav(_ d: Int) { let n = ui.idx + d
    if ui.hist.indices.contains(n) { (ui.tr, ui.idx, app.page) = (true, n, ui.hist[n]) } }
}
struct PortEditor: View {
  let app: AM
  @State var ui = (text: "", busy: false)
  var port: Int? { Int(ui.text.trmL) }
  var valid: Bool { port.map { (1...65535).contains($0) } ?? false }
  var body: some View { vCol(5) { HStack { lFld("generalPane.port", $ui.text).w(80).onSubmit(apply)
        lBtn("common.apply", apply).off(!valid || ui.busy)
        if ui.busy { spin } }
      if !ui.text.isEmpty && !valid { lCap("appModel.invalidPort", .caption, .red) }
      cap(app.listeningPort.map { Lf("generalPane.currentListener", app.listenHost, "\($0)") } ?? L(app.isRetryingPortBind ? "mainToolbar.starting" : "mainToolbar.proxyStopped"))
      if let e = app.portError { cap(e, .caption, app.isRetryingPortBind ? .pend : .red) }
    }.onAppear { ui.text = "\(app.settings.port)" }.onCh(app.settings.port) { ui.text = "\(app.settings.port)" } }
  func apply() { guard valid, !ui.busy, let port else { return }
    ui.busy = true
    Task { await app.setPort(port)
      ui.busy = false } }
}
struct MCPPane: View {
  @Bindable var settings: AppSettings
  var mcp: MCPController
  @State var ui = (cli: MCPConfigSnippets.Client.claudeDesktop, ex: "", cp: false)
  @FocusState var ed: Bool
  static func extraNames(from text: String) -> [String] { MCPRedactionSettings(extraNames: text.split(whereSeparator: { $0 == "," || $0 == "，" }).map(String.init)).normalizedExtraNames() }
  var body: some View { let cfg = settings.mcp, snip = MCPConfigSnippets.snippet(for: ui.cli, helperPath: mcp.helperPath, handshakePath: mcp.handshakePath)
    let st: (String, Color) = switch mcp.status {
    case .off: (L("mcpPane.status.off"), .secondary) case .listening: (L("mcpPane.status.listening"), .green)
    case .unavailableInThisBuild: (L("mcpPane.status.unavailable"), .red) case .failed(let f): (MCPPresentation.failureText(f, appName: appName), .red) }
    let clients: [(MCPConfigSnippets.Client, String, String)] = [
      (.claudeDesktop, "mcpPane.client.claudeDesktop", "mcpPane.connect.hint.claudeDesktop"), (.claudeCode, "mcpPane.client.claudeCode", "mcpPane.connect.hint.claudeCode"),
      (.cursor, "mcpPane.client.cursor", "mcpPane.connect.hint.cursor")]
    let writes: [(String, MCPWriteTool)] = [("mcpPane.write.createRule", .createRule), ("mcpPane.write.updateRule", .updateRule), ("mcpPane.write.setRuleEnabled", .setRuleEnabled), ("mcpPane.write.setRecording", .setRecording)]
    vCol(16) { sBox { lTog("mcpPane.enable", bindKP(\.enabled)).aID("mcp.enable")
        lCap("mcpPane.enableHelp")
        hBase(6) { lTxt("mcpPane.status.label").sec
          Text(st.0).col(st.1).wrap.aID("mcp.status") } }
      sBox("mcpPane.connect.title") { segK("mcpPane.connect.clientPicker", $ui.cli, clients.map { ($0.0, $0.1) })
        lCap(clients.first { $0.0 == ui.cli }!.2)
        Text(snip).mono(.caption).copy.pad(8).wide.bgRR(.quaternary.opacity(0.5), 6).aL("mcpPane.connect.snippetLabel").aID("mcp.snippet")
        HStack { lBtn(ui.cp ? "mcpPane.connect.copied" : "mcpPane.connect.copy") { pbCopy(snip)
          ui.cp = true }.aID("mcp.copy")
          cap(Lf("mcpPane.connect.requiresRunning", appName)) } }.onCh(ui.cli) { ui.cp = false }
      sBox("mcpPane.write.title") { lCap("mcpPane.write.intro")
        ForEach(writes, id: \.1) { k, t in lTog(k, bind({ cfg.writeTools.contains(t) }, { on in upd { if on { $0.writeTools.insert(t) } else { $0.writeTools.remove(t) } } })) }
        div
        lTog("mcpPane.write.allowEnabling", bindKP(\.allowEnablingRules))
        icLbl(L("mcpPane.write.allowEnablingWarning"), Sym.warnOut, .orange, .caption) }
      sBox("mcpPane.privacy.title") { let exL = L("mcpPane.privacy.extraNames")
        lTog("mcpPane.privacy.redact", bindKP(\.redaction.enabled))
        if cfg.redaction.enabled { lCap("mcpPane.privacy.redactOnHelp") } else { icLbl(L("mcpPane.privacy.redactOffWarning"), Sym.warnOut, .orange, .caption) }
        HStack { Text(exL).sec
          lFld("mcpPane.privacy.extraNamesPlaceholder", $ui.ex).rnd.focused($ed).onSubmit(saveEx).onCh(ed) { if !$0 { saveEx() } }.a11y(exL) }
        lCap("mcpPane.privacy.extraNamesHelp") }
      sBox { let es = mcp.activity.entries
        HStack { lTxt("mcpPane.activity.title").fHead
          sp
          lBtn("mcpPane.activity.clear") { mcp.activity.clear() }.off(es.isEmpty).aID("mcp.clearActivity") }
        if es.isEmpty { lCap("mcpPane.activity.empty") }
        else { Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
          GridRow { forEach(["mcpPane.activity.column.time", "mcpPane.activity.column.client", "mcpPane.activity.column.tool", "mcpPane.activity.column.result", "mcpPane.activity.column.duration"]) { lTxt($0) } }.fCap.sec
          div.gridCellColumns(5)
          ForEach(es) { e in GridRow { Text(e.at, style: .time)
            Text(e.client ?? L("mcpPane.activity.unknownClient")).line1
            Text(e.tool).line1.mono
            Text(MCPPresentation.outcomeText(e.outcome)).lineLimit(2).wrap
            lTxt("mcpPane.activity.milliseconds", e.durationMs).mDig.sec }.fCall } } } }
    }.onAppear { ui.ex = cfg.redaction.extraNames.join(", ") }.onDisappear { saveEx() }.task { await mcp.activity.start() } }
  func saveEx() { let n = Self.extraNames(from: ui.ex)
    upd { $0.redaction.extraNames = n }
    ui.ex = n.join(", ") }
  func upd(_ fn: (inout MCPSettings) -> Void) { var n = settings.mcp
    fn(&n)
    guard n != settings.mcp else { return }
    settings.mcp = n
    mcp.apply(n) }
  func bindKP(_ kp: WritableKeyPath<MCPSettings, Bool>) -> Bind<Bool> { bind({ settings.mcp[keyPath: kp] }, { v in upd { $0[keyPath: kp] = v } }) }
}
struct AdvProxySheet: View {
  let app: AM
  @Environment(\.dismiss) var dismiss
  @Environment(\.openWindow) var ow
  @State var ui = (up: false, ip: L("advancedProxySheet.noIPv4"))
  var body: some View {
    @Bindable var s = app.settings
    let on = app.proxyOn, rows: [(String, String)] = [
      ("advancedProxySheet.localIP", ui.ip), ("advancedProxySheet.proxyPort", app.listeningPort.map(String.init) ?? L("advancedProxySheet.notRunning")),
      ("advancedProxySheet.recording", L(app.recording ? "advancedProxySheet.on" : "advancedProxySheet.off")),
      ("httpTransport.capabilityTitle", HTTPTransportPresentation.capabilityDescription()), ("advancedProxySheet.upstreamProxy", app.upstreamProxyDescription)]
    vBox { ScrollView { vCol(18) { lTxt("advancedProxySheet.advancedProxy").font(.title2.bold())
        sRow("advancedProxySheet.runningStatus") { sBox(nil, 10) { lLbl(on ? "advancedProxySheet.proxyEnabled" : "advancedProxySheet.proxyDisabled", on ? Sym.ok : "circle").col(on ? .green : .secondary)
            vCol { ForEach(rows, id: \.0) { k, v in hBase(20) { lTxt(k).sec.w(150, .leading).wrap
              Text(v).wrap.wide } } }.fCall.copy }
          lBtn(on ? "advancedProxySheet.disableProxy" : "advancedProxySheet.enableProxy") { if app.requestSystemProxy(!on) { dismiss()
            toMain(ow) } }.off(app.listeningPort == nil && !on) }
        div
        sRow("advancedProxySheet.portLabel") { PortEditor(app: app) }
        sRow("") { lTog("advancedProxySheet.autoPort", $s.preferences.autoSelectAvailablePort)
          lCap("advancedProxySheet.autoPortHelp") }
        div
        sRow("advancedProxySheet.advancedLabel") { bTog("advancedProxySheet.lanDevices", { s.preferences.allowLANDevices }, { v in Task { await app.setAllowLAN(v) } }).off(app.iso != nil)
          lCap(s.preferences.allowLANDevices ? "advancedProxySheet.lanHelp" : "advancedProxySheet.localOnlyHelp")
          if s.preferences.allowLANDevices { deviceBox(Self.localIP(), app.listeningPort ?? s.port) }
          HStack { lBtn("advancedProxySheet.resetDefaults") { s.preferences.autoSelectAvailablePort = false
              Task { await app.setAllowLAN(false)
                await app.setPort(defaultPort) } }
            lBtn("advancedProxySheet.upstreamSettings") { ui.up = true } } } }.pad(24).wrap }.frame(maxHeight: 560)
      div
      HStack { sp
        lBtn("advancedProxySheet.done") { dismiss() }.defKey }.pad(24, 14)
    }.w(600).onAppear { ui.ip = Self.localIP() ?? L("advancedProxySheet.noIPv4") }.sheet($ui.up) { UpProxySheet(app: app) } }
  func deviceBox(_ addr: String?, _ port: Int) -> some View { GroupBox { if let addr { let link = "http://\(addr):\(port)\(CertificateDownload.path)"
        hTop(14) { vCol { lTxt("advancedProxySheet.deviceSetupTitle").fHead
            lTxt("advancedProxySheet.deviceStep1", addr, "\(port)")
            hBase { lTxt("advancedProxySheet.deviceStep2", link)
              lBtn("advancedProxySheet.copyAddress") { pbCopy(link) }.sm }
            lTxt("advancedProxySheet.deviceStep3").sec }.fCall.copy.wrap
          if let img = Self.qr(link) { Image(nsImage: img).interpolation(.none).resizable().sq(120).a11y(link) } }.pad(6)
      } else { lTxt("advancedProxySheet.deviceNoNetwork").sec.wide } } }
  static func qr(_ s: String) -> NSImage? {
    guard let out = CIFilter(name: "CIQRCodeGenerator", parameters: ["inputMessage": Data(s.utf8), "inputCorrectionLevel": "M"])?.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
    let rep = NSCIImageRep(ciImage: out), img = NSImage(size: rep.size)
    img.addRepresentation(rep)
    return img }
  static func localIP() -> String? { var ifaces: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaces) == 0 else { return nil }
    defer { freeifaddrs(ifaces) }
    var cur = ifaces
    while let it = cur { let i = it.pointee
      cur = i.ifa_next
      guard let a = i.ifa_addr, a.pointee.sa_family == UInt8(AF_INET), i.ifa_flags & UInt32(IFF_LOOPBACK) == 0, i.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
      var b = [CChar](repeating: 0, count: Int(NI_MAXHOST))
      if getnameinfo(a, socklen_t(a.pointee.sa_len), &b, socklen_t(b.count), nil, 0, NI_NUMERICHOST) == 0 { return cString(b) } }
    return nil }
}
struct UpProxySheet: View {
  let app: AM
  @Environment(\.dismiss) var dismiss
  @State var ui = (mode: UpstreamMode.automatic, host: "", port: "", bypass: "")
  var manual: ManualUpstream { ManualUpstream(host: ui.host.trm, port: Int(ui.port.trm) ?? 0, bypass: linesOf(ui.bypass)) }
  var body: some View { let man = ui.mode == .manual
    sheetBox(L("upstream.title"), .title2.bold(), w: 520, pad: 24, sp: 14) { lTxt("upstream.intro").sec
      pickK("", $ui.mode, [(.automatic, "upstream.mode.automatic"), (.manual, "upstream.mode.manual"), (.direct, "upstream.mode.direct")], hide: true).pickerStyle(.radioGroup)
      if ui.mode == .automatic { lCap("upstream.mode.automaticHelp") }
      if man { Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) { GridRow { lTxt("upstream.host")
            TextField("127.0.0.1", text: $ui.host).rnd.w(260) }
          GridRow { lTxt("upstream.port")
            TextField("7890", text: $ui.port).rnd.w(90) }
          GridRow(alignment: .top) { lTxt("upstream.bypass")
            vCol(4) { codeBox($ui.bypass, .callout.monospaced(), minH: 70, maxH: 70).w(260)
              lCap("upstream.bypassHelp").w(260, .leading) } } } }
      lCap("upstream.limitations")
      lTxt("upstream.current", app.upstreamProxyDescription).fCap.copy
    } act: { lBtn("certificateBlock.cancel", .cancel) { dismiss() }.escKey
      lBtn("upstream.apply") { app.prefs.upstreamMode = ui.mode
        if man { app.prefs.manualUpstream = manual }
        app.applyUpstream()
        dismiss() }.defKey.off(man && !manual.isUsable)
    }.onAppear { let p = app.prefs
      ui = (p.upstreamMode, p.manualUpstream.host, "\(p.manualUpstream.port)", p.manualUpstream.bypass.join("\n")) } }
}
