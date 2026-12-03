import FlowStore
import Foundation
import Localization
import RulesEngine
import Testing
@testable import AppCore

@MainActor @Suite(.productionChinese) struct RulesModelAndOutlineTests {
    @Test func loadRetryResetConflictAndRebase() async {
        let store = MockRuleStore()
        await store.setLoadError(RuleRepositoryError.unavailable(.migrationFailed))
        let model = RulesEditorModel(client: await store.client(), limits: RulesLimits())
        await model.load()
        #expect(model.loadState == .unavailable(.migrationFailed) && model.offersMigrationRetry && !model.offersReset)

        await store.setLoadError(RuleRepositoryError.unavailable(.unsupportedSchema))
        await model.retryMigration()
        #expect(model.loadState == .unavailable(.unsupportedSchema) && !model.offersReset)

        await store.setLoadError(RuleRepositoryError.unavailable(.corrupt))
        let corrupt = RulesEditorModel(client: await store.client(), limits: RulesLimits())
        await corrupt.load()
        #expect(corrupt.offersReset)
        #expect(await corrupt.resetUnavailableConfiguration() && corrupt.didReset && corrupt.lastBackupName == "rules.bak" && corrupt.loadState == .loaded)
        corrupt.dismissResetNotice()
        #expect(!corrupt.didReset && corrupt.lastBackupName == nil)

        await store.setLoadError(nil)
        let r1 = makeRule(name: "A")
        await store.setSnapshot(RuleSnapshot(revision: 2, groups: [], rules: [r1]))
        let live = RulesEditorModel(client: await store.client(), limits: RulesLimits())
        async let a: Void = live.load()
        async let b: Void = live.load()
        _ = await (a, b)
        #expect(live.loadState == .loaded && live.rules.count == 1)

        await store.setSnapshot(RuleSnapshot(revision: 9, groups: [], rules: [r1, makeRule(name: "B")]))
        #expect(await live.setEnabled(id: r1.id, enabled: false) == false)
        #expect(live.error == .conflict && live.conflict?.revision == 9)
        live.rebaseOnLatest()
        #expect(live.conflict == nil && live.revision == 9 && live.rules.count == 2)
    }

    @Test func treeMutationsNotesAndPriorityInvariant() async {
        let store = MockRuleStore()
        let model = RulesEditorModel(client: await store.client(), limits: RulesLimits(), liveBreakpoints: false)
        await model.load()

        let g1 = await model.addGroup(name: "G1", inParent: nil)
        let gID = try! #require(g1)
        #expect(await model.renameGroup(id: gID, name: "Renamed"))
        #expect(await model.setGroupEnabled(id: gID, enabled: false))
        #expect(model.groups.first?.name == "Renamed" && model.groups.first?.enabled == false)

        let r1 = makeRule(name: "First")
        let r2 = makeRule(name: "Second")
        #expect(await model.commitNewRule(r1, inParent: gID))
        #expect(await model.commitNewRule(r2, inParent: gID))
        #expect(model.tree.siblings(ofParent: gID) == [r2.id, r1.id])
        #expect(await model.setEnabled(id: r1.id, enabled: false))
        #expect(model.tree.siblings(ofParent: gID) == [r2.id, r1.id])

        #expect(await model.moveItem(r1.id, by: -1))
        #expect(model.tree.siblings(ofParent: gID) == [r1.id, r2.id])
        #expect(await model.setNote(ruleID: r1.id, note: "  hello  "))
        #expect(model.rules.first { $0.id == r1.id }?.note == "hello")
        #expect(await model.setNote(ruleID: r1.id, note: "   "))
        #expect(model.rules.first { $0.id == r1.id }?.note == nil)

        var multi = makeRule(name: "Multi")
        multi.actions.append(RuleAction(.hide))
        #expect(await model.commitNewRule(multi, inParent: nil))
        #expect(model.isReadOnly(multi.id))
        #expect(await model.setNote(ruleID: multi.id, note: "nope") == false)
        #expect(await model.duplicateItem(multi.id))
        #expect(model.rules.filter { $0.actions.count == 2 }.count == 2)

        let bp = makeRule(name: "BP", action: .breakpoint(direction: .request, mode: .headers))
        #expect(await model.commitNewRule(bp, inParent: nil) == false && model.error == .breakpointsUnavailable)

        #expect(await model.deleteItems([gID]))
        #expect(model.groups.isEmpty && !model.rules.contains { $0.groupID == gID })
    }

    @Test func upgradeNoticeTemplatesAndRelocalize() async {
        let r1 = makeRule(name: "High")
        let r2 = makeRule(name: "Low")
        let pair = MigrationPair(changeClass: .finalAction, higherRuleID: r1.id, lowerRuleID: r2.id)
        let notice = MigrationNotice(report: MigrationReport(pairs: [pair, pair]), migratedFromSchema: 1, acknowledged: false, omittedPairCount: 2)
        let store = MockRuleStore(rules: [r1, r2], notice: notice)
        await store.setInstallConflicts(1)
        let model = RulesEditorModel(client: await store.client(), limits: RulesLimits())
        await model.load()

        #expect(model.hasUpgradeNotice && model.hasUnreadUpgradeNotice && model.showsUpgradeNotice)
        let presented = try! #require(model.upgradeNotice)
        #expect(presented.sections.count == 1 && presented.sections[0].items.count == 1 && presented.omittedText() != nil)
        await model.acknowledgeUpgradeNotice()
        #expect(!model.hasUnreadUpgradeNotice && !model.showsUpgradeNotice)
        model.reopenUpgradeNotice()
        #expect(model.showsUpgradeNotice)

        let en = DefaultTemplatePresentation(localizer: enLocalizer())
        let zh = DefaultTemplatePresentation()
        await model.installTemplatesIfNeeded(presentation: en)
        let countAfterInstall = model.rules.count
        #expect(countAfterInstall > 2)
        await model.installTemplatesIfNeeded(presentation: en)
        #expect(model.rules.count == countAfterInstall)
        await model.relocalizeTemplates(current: zh, others: [en])
        #expect(model.groups.contains { $0.name == zh.groupName(.root) })
    }

    @Test func mockDraftAndRulePackImportExport() async throws {
        let store = MockRuleStore()
        let model = RulesEditorModel(client: await store.client(), limits: RulesLimits())
        await model.load()

        let flow = makeFlow(headers: [HeaderField(name: "X-A", value: "1")], responseHeaders: [HeaderField(name: "Content-Type", value: "application/json")], responseBody: Data("{\"ok\":true}".utf8))
        let blocked = makeFlow(method: "CONNECT", state: .tunnel)
        #expect(await model.beginMockDraft(from: blocked, acquireBody: nil) != nil)
        #expect(await model.beginMockDraft(from: flow, acquireBody: { ref in makeMemoryLease(try ref.load()) }) == nil)
        #expect(model.draft?.mapLocal.asset?.size == 11)
        #expect(await model.save())
        #expect(model.rules.count == 1)

        var delivered: RuleEditorDraft?
        #expect(await model.beginMockDraft(from: flow, acquireBody: { ref in makeMemoryLease(try ref.load()) }, deliver: { delivered = $0 }) == nil)
        #expect(delivered?.mapLocal.asset != nil)

        _ = await model.commitNewRule(makeRule(name: "ExportMe"), inParent: nil)
        let limits = RulesLimits()
        let assets = ManagedAssetStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("pw-pack-\(UUID().uuidString)"), limits: limits, budgets: OwnedFileBudgets(limits: limits))
        let packClient = RulePackClient.live(assets: assets, limits: limits, appVersion: "1.0")
        let exported = try await model.exportPack(ids: nil, client: packClient)
        #expect(exported.ruleCount == 1 && !exported.data.isEmpty)

        let importer = RulePackImporter(model: model, client: packClient)
        await importer.begin(file: URL(fileURLWithPath: "/tmp/legacy.farx"))
        #expect(importer.phase == .failed(.farxUnsupported))
        importer.dismiss()
        #expect(importer.phase == .idle)
        await importer.begin(file: URL(fileURLWithPath: "/tmp/missing-\(UUID().uuidString).pwrule"))
        if case .failed = importer.phase {} else { Issue.record("expected failed phase") }
        importer.cancel()
        #expect(importer.phase == .idle)

        let packSrc = try String(contentsOfFile: "Packages/AppCore/Sources/AppCore/Rules/RulePresentationAndPack.swift", encoding: .utf8)
        for forbidden in ["Process(", "URLSession", "NWConnection"] { #expect(!packSrc.contains(forbidden)) }
    }

    @Test func treeOutlineCommandsDropMenuHitsSwitchAndTabState() {
        let g1 = RuleGroup(name: "G1", enabled: true, parentID: nil, order: 0)
        let g2 = RuleGroup(name: "G2", enabled: true, parentID: g1.id, order: 0)
        let r1 = makeRule(name: "Alpha", enabled: true, order: 0, groupID: g2.id)
        let r2 = makeRule(name: "Beta", enabled: false, order: 1, groupID: nil)
        var tree = RuleTree(groups: [g1, g2], rules: [r1, r2])
        #expect(tree.depth(ofGroup: g2.id) == 2 && tree.subtreeCounts(of: g1.id) == (1, 1))
        #expect(tree.canMove([g1.id], toParent: g2.id, at: 0, limits: RulesLimits()) == .intoSelf)
        #expect(tree.canMove([g1.id], toParent: nil, at: 0, limits: RulesLimits(groupDepth: 1)) == .tooDeep)

        let outline = RuleOutline(tree: tree, expanded: [g1.id], onlyEnabled: false, query: "", searchFields: { [$0.name] })
        #expect(outline.rows.map(\.id) == [g1.id, g2.id, r2.id])
        let filtered = RuleOutline(tree: tree, expanded: [], onlyEnabled: true, query: "Alpha", searchFields: { [$0.name] })
        #expect(filtered.isFiltered && filtered.rows.map(\.id) == [g1.id, g2.id, r1.id])

        let cache = RuleOutlineCache()
        var builds = 0
        let key = RuleOutlineCache.Key(revision: 1, expanded: [g1.id], onlyEnabled: false, query: "")
        _ = cache.outline(for: key) {
            builds += 1
            return outline
        }
        _ = cache.outline(for: key) {
            builds += 1
            return outline
        }
        #expect(builds == 1)

        let avail = RuleOutlineCommands.availability(selection: [r2.id], tree: tree, canMutate: true, liveBreakpoints: false)
        #expect(avail.canDuplicate && avail.canDelete && avail.canOpen && avail.canMoveUp && !avail.canMoveDown)
        #expect(RuleOutlineCommands.newItemParent(selection: [g1.id], tree: tree) == g1.id)
        #expect(RuleOutlineCommands.newItemParent(selection: [r1.id], tree: tree) == g2.id)

        let dropTarget = RuleOutlineDrop.target(proposedItem: g1.id, childIndex: -1, moving: [r2.id], tree: tree)
        #expect(dropTarget?.parent == g1.id && RuleOutlineDrop.ids(fromPasteboardStrings: [RuleOutlineDrop.pasteboardString(r2.id)]) == [r2.id])
        let menu = RuleRowMenu.entries(for: r2.id, tree: tree, canMutate: true, isReadOnly: true)
        #expect(menu.first { $0.item == .duplicate }?.isEnabled == true && menu.first { $0.item == .delete }?.isEnabled == false)

        let hits = RuleHitsModel(count: { $0 == r1.id ? 5 : 2 }, reset: { _ in })
        hits.refresh(ids: [r1.id, r2.id])
        #expect(hits.total(for: g1.id, in: tree) == 5)
        hits.clearAll(ids: [r1.id, r2.id])
        #expect(hits.counts[r1.id] == 0)

        let provider = RuleSnapshotProvider()
        var persisted: [Bool] = []
        let sw = GlobalRulesSwitch(provider: provider, initial: false, persist: { persisted.append($0) })
        #expect(!sw.isOn && !provider.isEnabled)
        sw.toggle()
        #expect(sw.isOn && persisted == [true])

        let tab = RulesTabState()
        tab.selection = [r1.id, UUID()]
        tab.pendingDeletion = [UUID()]
        tab.prune(to: tree)
        #expect(tab.selection == [r1.id] && tab.pendingDeletion == nil)
        #expect(tree.move([r2.id], toParent: g1.id, at: 0, limits: RulesLimits()) == .allowed)
    }
}
