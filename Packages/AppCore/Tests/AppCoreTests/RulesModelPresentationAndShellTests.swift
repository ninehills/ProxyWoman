import AppKit
@testable import ProxyWomanCore
import Foundation
import Localization
import os
import Testing

@MainActor @Suite(.productionChinese) struct RulesModelPresentationAndShellTests {
  @Test func rulesModelTemplatesPackAndOutline() async throws {
    let store = MockRuleStore(), lim = RLim()
    store.st.withLock { $0.loadErr = RuleRepositoryError.unavailable(.corrupt) }
    let c = makeModel(store)
    await c.load()
    let didRst = await c.resetUnavailableConfiguration()
    #expect(didRst && c.didReset && c.lastBackupName == "rules.bak" && c.loadState == .loaded)
    store.st.withLock { $0.loadErr = nil }
    let rA = makeRule("A")
    store.st.withLock { $0.snap = .init(revision: 2, groups: [], rules: [rA]) }
    let live = makeModel(store)
    await live.load()
    store.st.withLock { $0.snap = .init(revision: 9, groups: [], rules: [rA, makeRule("B")]) }
    let enFail = await live.setEnabled(id: rA.id, enabled: false)
    live.rebaseOnLatest()
    #expect(!enFail && live.conflict == nil && live.rules.count == 2)

    let m2 = makeModel()
    await m2.load()
    let gID = try #require(await m2.addGroup(name: "G1", inParent: nil)), r1 = makeRule("1")
    let opsOK = [
      await m2.renameGroup(id: gID, name: "R"), await m2.setGroupEnabled(id: gID, enabled: false),
      await m2.commitNewRule(r1, inParent: gID), await m2.setNote(ruleID: r1.id, note: " hi "), await m2.duplicateItem(r1.id),
    ]
    let bpFail = await m2.commitNewRule(makeRule("BP", action: .breakpoint(direction: .request, mode: .headers)), inParent: nil)
    #expect(opsOK.allSatisfy { $0 } && !bpFail && m2.error == .breakpointsUnavailable)
    let delOK = await m2.deleteItems([gID])
    #expect(delOK && m2.groups.isEmpty)

    let hi = makeRule("H"), lo = makeRule("L"), pair = MigrationPair(changeClass: .finalAction, higherRuleID: hi.id, lowerRuleID: lo.id)
    let ns = MockRuleStore(rules: [hi, lo], notice: .init(report: .init(pairs: [pair, pair]), migratedFromSchema: 1, acknowledged: false, omittedPairCount: 2))
    ns.st.withLock { $0.conflicts = 1 }
    let nm = makeModel(ns)
    await nm.load()
    let up = try #require(nm.upgradeNotice)
    await nm.acknowledgeUpgradeNotice()
    nm.reopenUpgradeNotice()
    let en = DefaultTemplatePresentation(localizer: Localizer(bundle: L10n.bundle, preferredLanguages: ["en"])), zh = DefaultTemplatePresentation()
    await nm.installTemplatesIfNeeded(presentation: en)
    await nm.relocalizeTemplates(current: zh, others: [en])
    #expect(up.sections.count == 1 && up.omittedText() != nil && nm.showsUpgradeNotice && nm.groups.contains { $0.name == zh.groupName(.root) })

    let pc = RulePackClient.live(assets: makeAssets(lim), limits: lim, appVersion: "1.0")
    let exp = try await nm.exportPack(ids: nil, client: pc), imp = RulePackImporter(model: nm, client: pc)
    await imp.begin(file: fURL("/tmp/old.farx"))
    let packSrc = try String(contentsOfFile: "Sources/ProxyWomanCore/AppCore/Rules/RulePresentationAndPack.swift", encoding: .utf8)
    #expect(exp.ruleCount >= 2 && imp.phase == .failed(.farxUnsupported) && ["Process(", "URLSession", "NWConnection"].allSatisfy { !packSrc.contains($0) })

    let g1 = makeGroup("G1"), g2 = makeGroup("G2", parent: g1.id), ra = makeRule("Alpha", group: g2.id), rb = makeRule("Beta", on: false, order: 1)
    var tree = RuleTree(groups: [g1, g2], rules: [ra, rb])
    let ol = RuleOutline(tree: tree, expanded: [g1.id], onlyEnabled: false, query: "", searchFields: { [$0.name] })
    let cache = RuleOutlineCache(), key = RuleOutlineCache.Key(revision: 1, expanded: [g1.id], onlyEnabled: false, query: "")
    var builds = 0
    for _ in 0..<2 {
      _ = cache.outline(for: key) {
        builds += 1
        return ol
      }
    }
    let hits = RuleHitsModel(count: { $0 == ra.id ? 5 : 2 }, reset: { _ in }), sw = GlobalRulesSwitch(provider: RuleSnapshotProvider(), initial: false, persist: { _ in }), tab = RulesTabState()
    hits.refresh(ids: [ra.id, rb.id])
    sw.toggle()
    tab.selection = [ra.id, UUID()]
    tab.prune(to: tree)
    #expect(tree.depth(ofGroup: g2.id) == 2 && tree.canMove([g1.id], toParent: g2.id, at: 0, limits: lim) == .intoSelf && ol.rows.map(\.id) == [g1.id, g2.id, rb.id] && builds == 1)
    #expect(RuleOutlineCommands.availability(selection: [rb.id], tree: tree, canMutate: true, liveBreakpoints: false).canMoveUp)
    #expect(RuleOutlineDrop.target(proposedItem: g1.id, childIndex: -1, moving: [rb.id], tree: tree)?.parent == g1.id)
    #expect(hits.total(for: g1.id, in: tree) == 5 && sw.isOn && tab.selection == [ra.id] && tree.move([rb.id], toParent: g1.id, at: 0, limits: lim) == .allowed)
  }

  @Test func presentationWSInfraFlowHelpersAndShell() async throws {
    let aid = UUID(), id = UUID()
    let kinds: [ActKind] = [
      .modifyURL(.init(mode: .set, replacement: "https://b/x")), .delay(milliseconds: 50),
      .returnPreset(.init(preset: .notFound404)), .closeConnection(.reset), .magicString("EXIT"), .noDecrypt,
    ]
    #expect(kinds.allSatisfy { !RulePresentation.actionSummary(of: makeRule(action: $0), assetName: { _ in nil }).isEmpty })
    let sum = RuleMatchSummary(revision: 1, ruleIDs: [id], total: 2, outcomes: [.init(ruleID: id, code: .applied, actionIndex: 0), .init(ruleID: UUID(), code: .patternTimedOut)])
    let res = RulePresentation.resultLines(sum, ruleName: { $0 == id ? "R1" : nil }, cardIndex: { _, i, _ in i + 2 })
    var mark = MarkDraft(), occ = OccurrenceDraft(.times(2...5))
    mark.setBackground(.entry("yellowTransparent"))
    occ.setCountText("abc")
    #expect(RuleKind.allCases.count == 10)
    #expect(RulePresentation.actionSummary(of: makeRule(action: .returnFile(.init(assetID: aid, status: 200, headers: []))), assetName: { $0 == aid ? "a.json" : nil }).contains("a.json"))
    #expect(res.count == 2 && res[0].text.contains("3"))
    #expect(MarkColorCatalog.entries.count == 28 && occ.issue == .notANumber)
    #expect(RulePackPresentation.message(.invalidRule(index: 0)).contains("1"))

    let store = makeStore(), fid = store.begin { Flow(id: $0, scheme: "http", method: "GET", host: "ws.test", port: 80, path: "/ws") }, tok = try #require(store.beginWebSocket(flowID: fid, handshake: .init()))
    for i in 1...205 {
      let st = try #require(store.webSocketCaptureStamp(token: tok)), d = utf(String(i))
      var row = WebSocketEventMetadata(id: UInt64(i), order: .init(ingressSequence: st.ingressSequence, offset: 0), direction: .clientToServer, kind: i == 202 ? .ping : .text)
      (row.completedAt, row.utf8, row.decodedBytes) = (Date(), .valid, UInt64(d.count))
      let cell = try #require(store.makeWebSocketAccumulator(token: tok, eventID: UInt64(i), epoch: st.epoch, kind: .application))
      #expect(cell.append(d, expectedEpoch: st.epoch))
      let app = cell.take(kind: .application, complete: true, truncated: false)
      #expect(store.publishWebSocket(.init(metadata: row, stamp: st, application: app), token: tok, captureEpoch: st.epoch) == .accepted)
    }
    let hub = WebSocketInvalidationHub(store: store), slot = WebSocketDetailModelSlot()
    defer { hub.stop() }
    let vm = slot.activate(store: store, hub: hub, token: tok)
    await vm.load(after: nil)
    vm.select(eventID: 205)
    await vm.waitForPreparation()
    #expect(vm.page.count == 200 && vm.prepared?.text == "205" && vm.validatedPreview() != nil)
    vm.userDidScroll()
    vm.setFilters(directions: [.clientToServer, .serverToClient], kinds: [.ping])
    await vm.load(after: nil)
    #expect(vm.page.map(\.id) == [202])
    store.clear()
    await vm.load(after: nil)
    slot.deactivate()
    #expect(vm.unavailable && slot.model == nil && WebSocketDetailModelSlot.observesInvalidations(makeFlow(status: 101)))

    var prefs = Preferences(), meter = ThroughputMeter()
    (prefs.fontSize, prefs.conditionBodyLimitMiB) = (99, 999)
    prefs.setPinned(true, app: "Safari")
    let simJSON = "{\"devices\":{\"com.apple.CoreSimulator.SimRuntime.iOS-18-2\":[{\"udid\":\"U1\",\"name\":\"iPhone\",\"state\":\"Booted\"}]}}"
    let inst = SimulatorCertificateInstaller(run: { $0[1] == "list" ? (0, simJSON, "") : (0, "", "") })
    if case .installed(let devs) = try inst.install(certificate: fURL("/tmp/ca.pem")) { #expect(devs[0].runtime == "iOS 18.2") } else { fail("sim") }
    let dec = try JSONDecoder().decode(Preferences.self, from: try JSONEncoder().encode(prefs))
    #expect(AppBundlePath.outermostApp(ofExecutable: "/Apps/F.app/Contents/MacOS/F") == "/Apps/F.app" && prefs.fontSize == 18 && dec == prefs)
    #expect(!ProcessFileDescriptorLimit.candidateLimits(current: 256, hard: 16_384, maxFilesPerProc: 12_000, target: 16_384).isEmpty)
    #expect(meter.sample(up: 100, down: 200, at: 1) == .zero && meter.sample(up: 300, down: 600, at: 3) == .init(up: 100, down: 200))

    let s2 = makeStore(), id2 = s2.begin { makeFlow(id: $0, headers: [hdr("Content-Type", "text/plain")], body: utf("hi"), resBody: utf("ok")) }, cmds = FlowAnnotationCommands(store: s2)
    cmds.mark(MarkPalette.presets[0], flowID: id2)
    cmds.setComment("note", flowID: id2)
    var qf = FlowFilter(), h2 = makeFlow(headers: [hdr("X-A", "1")], body: utf("abc"))
    (h2.transport.downstreamRequest, h2.requestTrailers) = (.http2, [hdr("X-T", "9")])
    QuickFilter.apply(QuickFilter.toggling(.json, in: QuickFilter.toggling(.https, in: [.all])), to: &qf)
    let f1 = makeFlow(id: 1), f2 = makeFlow(id: 2), f3 = makeFlow(id: 3), shell = MainShellModel(inspector: .init(), persist: { _ in })
    shell.showRules()
    var tally = SourceBarTally()
    tally.apply(.init(cleared: false, removed: [], upserted: [f1, makeFlow(id: 9, method: "CONNECT", host: "t.test", state: .tunnel)]), previous: { _ in nil })
    let nav = [SidebarNavigationRow(id: "g", canExpand: true, isExpanded: false), .init(id: "c", parent: "g")]
    #expect(FlowAnnotationPresentation.tooltip(for: s2.flow(id2)!)?.contains("note") == true && Formatting.duration(0.25) == "250 ms" && QuickFilter.selection(from: qf) == [.https, .json])
    #expect(RawMessage.request(h2).contains("X-T: 9") && (try? ReplayEligibility.evaluate(flow: s2.flow(id2)!).get()) != nil && FlowDisplayOrder.pausedFirst([f1, f2, f3], paused: [3, 1]).map(\.id) == [3, 1, 2])
    #expect(FlowOverviewPresentation.sections(for: f1, ruleName: { _ in nil }).count == 4 && shell.inspector.tab == .rules)
    #expect(ShellCommand.allCases.compactMap(ShellShortcuts.shortcut(for:)).count == ShellCommand.allCases.count)
    #expect(tally.undecryptedCount == 1 && SidebarNavigation.action(.right, selected: "g", rows: nav) == .expand("g", true) && StatusBadge.of(makeFlow(status: 204)).tone == .success)
    #expect(MarkPalette.darkHex(forLightHex: "#123456").hasPrefix("#") && RuleBuilderMetrics.fieldColumnWidth() >= 170 && SettingsMetrics.sidebarWidth() >= 180)
  }
}
