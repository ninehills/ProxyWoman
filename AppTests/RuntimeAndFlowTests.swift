import AppKit
import Darwin
import Foundation
import Localization
@testable import ProxyWomanCore
import SwiftUI
import Testing

@MainActor @Suite(.serialized, .timeLimit(.minutes(2))) struct RuntimeAndFlowTests {
  init() { L10n.pinLanguageForTesting("zh-Hans") }

  @Test func runtimeRestartRetrySettingsAndBanner() async throws {
    let run = RecRun(), tr = TrustRec(), std = UILock(initialState: false), no = URL(fileURLWithPath: "/no"), ra = IsolatedLaunch.rootArgument
    func stp(_ a: [String], _ env: [String: String] = [:], _ td: [URL] = [], _ h: URL = no) -> AppRuntime.Startup {
      AppRuntime.startup(arguments: a, environment: env, bundleIdentifier: appBundleID, temporaryDirectories: td, home: h, commandRunner: run, trust: tr.ops) }
    if case .run(let rt) = stp(["/app", "-port", "9091"]) {
      #expect(rt.isolated == nil && (rt.systemProxyRunner as? RecRun) === run && ObjectIdentifier(rt.settingsStorage) == ObjectIdentifier(UserDefaults.standard)) } else { Issue.record("norm") }
    #expect(throws: IsolatedLaunch.Rejection.notAbsolute) { _ = try AppRuntime.resolve(arguments: ["/app", ra, "rel"], environment: [:], bundleIdentifier: "dev.pwapp.mac.t", temporaryDirectories: [], home: no,
      standardLayout: { std.withLock { $0 = true }
        return .standard(appName: appName) }, commandRunner: run, trust: tr.ops) }
    let base = tmpD("iso"), rD = base.sub("r"), hD = rD.sub("h")
    try mkD(hD)
    defer { try? fm.removeItem(at: base) }
    if case .refuse(let r) = stp(["/app", ra, rD.path], ["CFFIXED_USER_HOME": hD.path], [base], hD) {
      #expect(r.exitCode == 64 && r.rejection == .officialBundleIdentifier && r.message == Lf("isolatedMode.rejected", r.rejection.rawValue)) } else { Issue.record("ref") }
    let rt = try isoRT(base, run: run, tr: tr), o = try Origin()
    var sv = Preferences()
    sv.conditionBodyLimitMiB = 8
    rt.settingsStorage.set(try jEnc.encode(sv), forKey: "preferences")
    try mkD(rt.layout.rules)
    struct Stored: Encodable { var schemaVersion = 4, revision: UInt64 = 3, groups: [RuleGroup] = [], rules: [Rule], assets: [ManagedAsset] = [], templatesInstalled = false, migrationNotice: MigrationNotice? }
    let mn0 = MigrationNotice(report: .init(pairs: [.init(changeClass: .finalAction, higherRuleID: UUID(), lowerRuleID: UUID())]), migratedFromSchema: 3, acknowledged: false)
    let r0 = Rule(id: UUID(), name: "A", enabled: true, order: 0, matcher: .init(hostPattern: "a.test"), action: .rewriteStatus(.init(status: 500)))
    try jEnc.encode(Stored(rules: [r0], migrationNotice: mn0)).write(to: rt.layout.rules.sub("rules.json"))
    let m = AM(runtime: rt)
    await m.launch()
    await m.rulesEditor.load()
    let p = try #require(m.listeningPort), r1 = U(try await http(p, o.port, "/iso")), nxt = try freePort()
    #expect(m.mcp.status == .off && m.listenHost == "127.0.0.1" && m.upstreamProxyDescription == L("appModel.direct") && r1.hasSuffix("ok"))
    try await poll { m.store.allFlows().contains { $0.path == "/iso" } }
    m.settings.port = 23_456
    #expect(rt.settingsStorage.integer(forKey: "port") == 23_456 && !m.requestSystemProxy(true) && m.lastError == L("isolatedMode.systemProxyUnavailable"))
    await m.installCertificate()
    #expect(m.lastError == L("isolatedMode.trustUnavailable") && !m.isCATrusted && m.currentRulesLimits.conditionBodyBytes == 8 * 1_048_576 && m.showsRulesUpgradeBanner)
    m.setConditionBodyLimitMiB(999)
    #expect(m.settings.preferences.conditionBodyLimitMiB == 50)
    m.setConditionBodyLimitMiB(0)
    m.dismissRulesUpgradeBanner()
    #expect(m.settings.preferences.conditionBodyLimitMiB == 1 && !m.showsRulesUpgradeBanner && rt.settingsStorage.bool(forKey: "rulesUpgradeBannerDismissed"))
    func cf(_ id: Int, _ mt: String) -> Flow { var f = Flow(id: id, scheme: "https", method: mt, host: "a.test", port: 443, path: mt == "CONNECT" ? "" : "/i")
      f.state = .completed
      return f }
    var post = cf(1, "POST"), get = cf(2, "GET"), tun = cf(3, "CONNECT")
    let tgt = HTTPMessageTarget(scheme: "https", host: "a.test", port: 443, method: "GET", pathAndQuery: "/i")
    get.messages = [.downstreamRequest: .init(boundary: .downstreamRequest, head: .request(tgt, headers: []), bodyState: .complete, transferState: .finished),
      .downstreamResponse: .init(boundary: .downstreamResponse, head: .response(status: 200, reason: nil, headers: []), bodyState: .complete, transferState: .finished)]
    m.beginRepeat(flow: tun)
    #expect(!m.canRepeat(flow: tun) && m.pendingRepeat == nil && m.responseMockBlockReason(flow: tun) != nil)
    m.beginRepeat(flow: post)
    let rp = try #require(m.pendingRepeat)
    m.beginRepeat(flow: get)
    let rg = try #require(m.pendingRepeat)
    #expect(rp.model.requiresConfirmation && !rp.model.canStart && rg.id != rp.id && rg.model.canStart && m.canSaveResponseAsMock(flow: get) && !m.canSaveResponseAsMock(flow: nil))
    let del = AppDelegate(model: m, flowList: FLM(store: m.store, breakpoints: m.breakpointClient))
    var ev: [String] = []
    let rl = AppRelauncher { ev.append("r")
      return { ev.append("c") } }
    m.restart(using: rl) { ev.append("t")
      #expect(m.isRestarting && del.applicationShouldTerminate(NSApplication.shared) == .terminateNow) }
    #expect(ev == ["r", "t"] && !m.isRestarting)
    ev = []
    m.restart(using: rl) { ev.append("t") }
    #expect(ev == ["r", "t", "c"])
    m.restart(using: .init { throw AppRelauncher.Failure.notAnAppBundle(path: "/x") }) {}
    #expect(m.lastError == "无法重新启动：当前不是从应用程序包运行（位置：/x）")
    await m.setPort(nxt)
    #expect(m.listeningPort == nxt)
    m.shutdown()
    await o.stop()
    #expect(run.rec.withLock { $0 }.isEmpty && tr.c.withLock { $0 } == 0 && !std.withLock { $0 } && fm.fileExists(atPath: rt.layout.certificateAuthority.sub("root-ca.pem").path))

    let t0 = Date(timeIntervalSince1970: 1_800_000_000), st = IM(), s = AppSettings(defaults: st)
    s.markResumeSystemProxyAfterRestart(true, now: t0)
    #expect(s.takeResumeSystemProxyAfterRestart(now: t0 + 3) && !s.takeResumeSystemProxyAfterRestart(now: t0 + 4))
    s.markResumeSystemProxyAfterRestart(true, now: t0)
    #expect(!s.takeResumeSystemProxyAfterRestart(now: t0 + AppSettings.restartResumeWindow + 1))
    #expect(AM.shouldEnableSystemProxyAtLaunch(autoOverride: true, resumeAfterRestart: false, isListening: true, isEnabled: false))
    #expect(!AM.shouldEnableSystemProxyAtLaunch(autoOverride: false, resumeAfterRestart: true, isListening: true, isEnabled: true))
    let bad = "a'b\";$(id)", oa = AppRelauncher.openArguments(bundlePath: "/A.app", environment: ["CFFIXED_USER_HOME": "/r/h"], launchArguments: [bad])
    #expect(oa == ["-n", "--env", "CFFIXED_USER_HOME=/r/h", "/A.app", "--args", bad] && AppRelauncher.helperArguments(pid: 9, openArguments: oa).dropFirst(4) == oa[...])
    #expect(AppRelauncher.script.contains("kill -0") && AppRelauncher.script.contains("/usr/bin/open"))

    #expect(AM.startFailureMessage(.portUnavailable, ports: 9090...9090, retryingIn: .seconds(4), timedOut: false) == "端口 9090 已被占用，4 秒后重试…")
    #expect(AM.startFailureMessage(.portUnavailable, ports: 9090...9099, retryingIn: nil, timedOut: true) == "端口 9090–9099 持续被占用（已重试 10 分钟），已放弃启动。")
    #expect(AM.retryableStartFailure(ProxyServerError.portUnavailable) == .portUnavailable && AM.retryableStartFailure(OwnedFileError(.ioFailure, errno: EWOULDBLOCK)) == .spoolBusy)
    #expect(AM.retryableStartFailure(OwnedFileError(.ioFailure, errno: EACCES)) == nil)
    let (fd1, p1) = try bindSock(), (fd2, p2) = try bindSock(), pb = tmpD("pr")
    defer { close(fd2)
      try? fm.removeItem(at: pb) }
    func mdl(_ t: String, _ p: Int, _ a: Int, _ b: Int, _ c: Int) throws -> AM {
      .init(runtime: try isoRT(pb.sub(t), extra: [IsolatedLaunch.portArgument, "\(p)"]), portBindRetryPolicy: .init(initialDelay: .milliseconds(a), maxDelay: .milliseconds(b), maxTotalDuration: .milliseconds(c))) }
    let m1 = try mdl("1", p1, 30, 80, 5_000)
    await m1.launch()
    #expect(m1.listeningPort == nil && m1.isRetryingPortBind)
    close(fd1)
    try await poll { m1.listeningPort == p1 && !m1.isRetryingPortBind }
    m1.shutdown()
    let m2 = try mdl("2", p2, 25, 50, 100)
    await m2.launch()
    try await poll { !m2.isRetryingPortBind }
    #expect(m2.listeningPort == nil && m2.portError?.contains("\(p2)") == true)
    m2.shutdown()
    let m3 = try mdl("3", p2, 5_000, 10_000, 60_000), fp = try freePort()
    await m3.launch()
    await m3.setPort(fp)
    #expect(m3.listeningPort == fp && !m3.isRetryingPortBind)
    m3.shutdown()

    var smp = TrafficPolicy(), adv = TrafficPolicy(), mcp = MCPSettings(), pr = Preferences()
    smp.allowEnabled = true
    adv.blockEntries = [.init(matcher: .init(hostPattern: #"ads\..*"#, hostSyntax: .regex))]
    mcp.enabled = true
    (s.trafficPolicy, s.mcp) = (adv, mcp)
    let nw = D(#"{"schemaVersion":3,"policy":{"future":true}}"#), fst = IM()
    fst.set(nw, forKey: "trafficPolicy.extended")
    fst.set(try jEnc.encode(smp), forKey: "trafficPolicy")
    AppSettings(defaults: fst).trafficPolicy = adv
    #expect(AppSettings(defaults: st).trafficPolicy == adv && fst.data(forKey: "trafficPolicy.extended") == nw && AppSettings(defaults: st).mcp == mcp)
    let cl = ProxyEndpoint(enabled: true, host: "127.0.0.1", port: 7897), orig = [Snap(service: "Wi-Fi", web: cl, secureWeb: cl, bypassDomains: ["*.local"])]
    (pr.upstreamMode, pr.manualUpstream) = (.manual, .init(host: " 10.0.0.2 ", port: 3128, bypass: ["i.test"]))
    let man = AM.upstreamProxy(for: pr, original: orig, ownPorts: 9090...9090)
    #expect(AM.upstreamProxy(for: Preferences(), original: orig, ownPorts: 9090...9090)?.port == 7897 && man == .init(host: "10.0.0.2", port: 3128, bypass: ["i.test"]))
    #expect(AM.upstreamDescription(man, preferences: pr, originalKnown: true) == "10.0.0.2:3128（手动设置）" && AM.upstreamDescription(nil, preferences: pr, originalKnown: true) == "手动上游代理未填写完整，当前直连")
    pr.upstreamMode = .direct
    #expect(AM.upstreamProxy(for: pr, original: orig, ownPorts: 9090...9090) == nil)
  }

  @Test func flowListTableWidgetsAndRuleEditorChrome() async throws {
    func fl(_ id: Int, _ m: String = "GET", hid: Bool = false) -> Flow { var f = Flow(id: id, scheme: "https", method: m, host: "example.com", port: 443, path: m == "CONNECT" ? "" : "/\(id)")
      f.isHidden = hid
      return f }
    let m = FLM(store: .init(bodyDirectory: tmpD("fl")))
    m.apply(.init(cleared: false, upserted: [fl(1), fl(2, hid: true), fl(3), fl(4, "CONNECT")]))
    #expect(m.visible.map(\.id) == [1, 3, 4] && m.shownFlow(id: 2) == nil && m.hiddenCount == 1 && m.sourceTally.undecryptedCount == 1)
    (m.selectedID, m.autoSelectsLatest) = (1, true)
    m.apply(.init(cleared: false, upserted: [fl(1, hid: true), fl(5)]))
    #expect(m.selectedID == 5)
    m.pausedFlowIDs = [4, 3, 4, 99]
    let rev = m.revision, rs = m.displayed.map(\.id)
    m.pausedFlowIDs = [4, 3, 4, 99]
    #expect(rs == [4, 3, 5] && m.revision == rev && (1...6).allSatisfy { m.displayedRow(ofID: $0) == rs.firstIndex(of: $0) })
    m.selectEarliestPaused(of: [3, 4])
    m.showRuleMatches(ids: [3, 5])
    #expect(m.selectedID == 3 && m.visible.map(\.id) == [3, 5])
    m.clearRuleMatches()
    var pr = Preferences()
    let hs = FlowTableStyle(pr)
    pr.showCommentColumn = true
    #expect(m.filter.ids == nil && hs != FlowTableStyle(pr) && FlowTableStyle(pr).showsCommentColumn)

    let zh = Localizer(bundle: L10n.bundle, preferredLanguages: ["zh-Hans"]), en = Localizer(bundle: L10n.bundle, preferredLanguages: ["en"])
    for c in FlowTableView.Column.allCases { #expect(c.headerWidth(in: zh) == c.width && c.makeTableColumn().width == c.width)
      #expect(c.widthFollowsTitle ? c.headerWidth(in: en) >= c.width && TextMeasure.width(c.title(in: en), size: 12) + 24 <= c.headerWidth(in: en) : c.headerWidth(in: en) == c.width) }
    var mkf = fl(1)
    let rv = MarkedRowView()
    (mkf.comment, mkf.manualMark) = ("c", .init(background: "#FF3B30", source: .manual))
    rv.apply(mkf)
    #expect(rv.markFill != nil && rv.toolTip == FAP.tooltip(for: mkf))
    rv.apply(nil)
    var clr = 0
    let own = ColorPanelOwnership { clr += 1 }, a = own.claim(), b = own.claim(), rc = NSRect(x: 5, y: 7, width: 24, height: 20)
    #expect(rv.markFill == nil && !own.release(a) && own.release(b) && clr == 1 && !own.release(b))
    #expect(MainWindowLocator.isMainWindowIdentifier("main-1") && !MainWindowLocator.isMainWindowIdentifier("mainx") && MainWindowLocator.isReusable(isVisible: true, isMiniaturized: false))
    #expect(!MainWindowLocator.isReusable(isVisible: false, isMiniaturized: false))
    #expect(ToolBarMenuAnchor.popUpLocation(in: rc, isFlipped: true) == .init(x: 5, y: 27) && ToolBarMenuAnchor.popUpLocation(in: rc, isFlipped: false) == .init(x: 5, y: 7))
    let res = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().sub("App/Resources"), emptyD = tmpD("mbi")
    try mkD(emptyD)
    defer { try? fm.removeItem(at: emptyD) }
    let bOk = try #require(Bundle(path: res.path)), bNo = try #require(Bundle(path: emptyD.path)), img = try #require(MenuBarIconImage.templateImage(bundle: bOk))
    #expect(MenuBarIconImage.templateImage(bundle: bNo) == nil && img.isTemplate && img.representations.map(\.pixelsWide).sorted() == [18, 36])

    final class Box { var t = "https://a.test/" }
    let box = Box(), (h1, w1) = host(BreakpointFieldRow(title: "URL", text: Bind(get: { box.t }, set: { box.t = $0 }), monospaced: true), 520, 120)
    let f1 = try #require(views(NSTextField.self, h1).filter(\.isEditable).first)
    #expect(f1.isEnabled && f1.isBezeled && w1.makeFirstResponder(f1))
    let ed = try #require(f1.currentEditor())
    ed.selectedRange = .init(location: ed.string.count, length: 0)
    ed.insertText("x")
    struct HH: View { @State var r = HeaderFieldRow(name: "X-A", value: "1")
      var body: some View { BreakpointHeaderEditRow(row: $r) {} } }
    #expect(box.t == "https://a.test/x" && views(NSTextField.self, host(BreakpointFieldRow(title: "M", text: .constant("m"), isEditable: false)).0).first { $0.stringValue == "m" }?.isEnabled == false)
    #expect(views(NSTextField.self, host(HH()).0).filter(\.isEditable).map(\.stringValue) == ["X-A", "1"])

    func ke(_ c: UInt16, _ ch: String, _ m: NSEvent.ModifierFlags, _ wn: Int = 0) -> NSEvent {
      .keyEvent(with: .keyDown, location: .zero, modifierFlags: m, timestamp: 0, windowNumber: wn, context: nil, characters: ch, charactersIgnoringModifiers: ch, isARepeat: false, keyCode: c)! }
    let win = mkW(600, 300), ct = NSView(frame: win.frame), tbl = NSTV(), oth = NSTV(), fld = NSTextField(string: "a"), anc = ToolTableKeyMonitorView()
    win.contentView = ct
    let s1 = NSScrollView(frame: .init(x: 0, y: 40, width: 280, height: 250)), s2 = NSScrollView(frame: .init(x: 300, y: 40, width: 280, height: 250))
    for (sc, tv) in [(s1, tbl), (s2, oth)] { tv.addTableColumn(.init(identifier: .init("c")))
      sc.documentView = tv
      ct.addSubview(sc) }
    (fld.frame, anc.frame) = (.init(x: 10, y: 5, width: 200, height: 24), s1.frame)
    ct.addSubview(fld)
    ct.addSubview(anc, positioned: .below, relativeTo: s1)
    var log: [String] = []
    anc.actions = .init(new: { log.append("n") }, edit: { log.append("e") }, delete: { log.append("d") }, duplicate: { log.append("dup") }, toggleEnabled: { log.append("t") })
    let ks = [(45, "n", NSEvent.ModifierFlags.command), (36, "\r", .command), (51, "\u{7f}", .command), (2, "d", .command), (49, " ", [])].map { ToolKeyPress(ke(UInt16($0.0), $0.1, $0.2)) }
    #expect(win.makeFirstResponder(tbl) && ks.allSatisfy { anc.route($0, from: win) } && log == ["n", "e", "d", "dup", "t"])
    #expect(win.makeFirstResponder(fld) && !anc.route(ks[0], from: win) && win.makeFirstResponder(oth) && !anc.route(ks[0], from: win))

    struct SB: View { @State var en: Bool
      @State var flt: ToolListFilter
      let rm, more: Bool
      var body: some View { ToolWindowSkeleton(enableTitle: "E", isEnabled: $en, description: "d", order: "o", legend: [.new], actions: .init(new: {}), top: { EmptyView() }, content: { List { Text("r") } },
        bottom: { ToolWindowBottomBar(removeLabel: "R", canRemove: rm, remove: {}, helpParagraphs: ["a"], filter: $flt, showsMore: more, add: { ToolBarAddButton(label: "A", action: {}) }, more: { Button("C") {} }) }) } }
    for e in [false, true] {
      let h = host(SB(en: e, flt: .init(onlyEnabled: e), rm: e, more: e), 700, 360).0
      let bs = views(NSButton.self, h).sorted { $0.convert($0.bounds, to: h).minX < $1.convert($0.bounds, to: h).minX }
      let bxs = bs.filter { $0.frame.width <= 20 && $0.frame.height <= 20 && abs($0.frame.width - ToolBarSymbol.target) > 1 }
      let syms = bs.filter { !($0 is NSPopUpButton) && $0.frame.width <= 40 && $0.frame.height >= 20 }
      #expect(bxs.count == 2 && bxs.allSatisfy { $0.state == (e ? .on : .off) } && syms.count == 3 && syms.map(\.isEnabled) == [true, e, true])
      if e { #expect(bs.compactMap { $0 as? NSPopUpButton }.first?.title == L("toolWindow.bar.more")) } else { #expect(bs.allSatisfy { !($0 is NSPopUpButton) }) } }
    var ran: [String] = []
    let mn = ToolBarMenu.make([.init(title: "M", systemImage: "doc") { ran.append("m") }, .init(title: "B", systemImage: nil) { ran.append("b") }])
    mn.performActionForItem(at: 1)
    mn.performActionForItem(at: 0)
    #expect(mn.items.map { $0.image != nil } == [true, false] && ran == ["b", "m"])

    @MainActor final class Log { var d = 0, s = 0, p = 0, gate: CheckedContinuation<Void, Never>? }
    @MainActor final class Orig: NSObject, NSWindowDelegate { var mv = 0
      func windowDidMove(_ n: Notification) { mv += 1 }
      func windowShouldClose(_ s: NSWin) -> Bool { false } }
    func inst(_ d: RES.CloseDecision, _ ans: RuleEditorCloseGuard.Answer?, _ lg: Log, _ w: NSWin = mkW(d: false), hold: Bool = false) -> RuleEditorCloseGuard {
      RuleEditorCloseGuard.install(on: w, decide: { d }, discard: { lg.d += 1 }, requestSave: { lg.s += 1
        if hold { await withCheckedContinuation { lg.gate = $0 } } }, ask: { _, _, rep in lg.p += 1
        if let ans { rep(ans) } }, requiresVisibleWindow: false)! }
    let l1 = Log(), g1 = inst(.closeNow, nil, l1)
    g1.requestClose()
    #expect(l1.d == 1 && !g1.isActive)
    let l2 = Log(), g2 = inst(.askSave(name: "x"), .save, l2, hold: true)
    g2.requestClose()
    while l2.gate == nil { await Task.yield() }
    g2.requestClose()
    #expect(l2.s == 1 && l2.p == 1 && g2.asking)
    l2.gate?.resume()
    while g2.asking { await Task.yield() }
    let orig = Orig(), w4 = mkW(d: false), btn = try #require(w4.standardWindowButton(.closeButton)), (ot, oa) = (btn.target, btn.action), l4 = Log()
    w4.delegate = orig
    let g4 = inst(.askSave(name: "x"), .cancel, l4, w4)
    nc.post(name: NSWin.didMoveNotification, object: w4)
    btn.performClick(nil)
    w4.performClose(nil)
    #expect(w4.delegate === orig && g4.handleKeyDown(ke(13, "w", .command, w4.windowNumber)) == nil && orig.mv == 1 && l4.p == 3)
    w4.close()
    let bef = RuleEditorCloseGuard.activeMonitorCount
    autoreleasepool { _ = inst(.closeNow, nil, Log(), mkW()) }
    let (a1, ans1) = RuleEditorCloseGuard.makeAlert(REWP.closePrompt(.askSave(name: "x"))!), (a2, ans2) = RuleEditorCloseGuard.makeAlert(REWP.closePrompt(.askDiscardOnly)!)
    #expect(btn.target === ot && btn.action == oa && RuleEditorCloseGuard.installed(on: w4) == nil && RuleEditorCloseGuard.activeMonitorCount == bef)
    #expect(ans1 == [.save, .dontSave, .cancel] && a1.buttons[1].keyEquivalent == "d" && ans2 == [.dontSave, .cancel] && a2.buttons[0].keyEquivalent == "\r")
    let wc = mkW(), w4c = mkW()
    var logs: [String] = []
    let k4 = Chrome.ChromeKeeper(window: w4c, log: { logs.append($0) })
    #expect(Chrome.apply(to: wc) && !Chrome.apply(to: wc) && Chrome.isIntact(wc))
    for _ in 0..<5 { w4c.titleVisibility = .visible
      nc.post(name: NSWin.didUpdateNotification, object: w4c)
      try await Task.sleep(for: .milliseconds(15)) }
    #expect(k4.repairCount == 3 && k4.gaveUp && logs.contains { $0.contains("giving up") })
    withExtendedLifetime((orig, k4)) {}
  }
}
