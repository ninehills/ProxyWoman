import AppKit
import FlowStore
import Foundation
import Localization
import RulesEngine
import Testing
@testable import AppCore

@MainActor @Suite(.productionChinese) struct ExecuteAndTrafficToolsTests {
    @Test func executeRunnerScopesUndoDiffAndBanners() async throws {
        let store = makeStore()
        let id1 = store.begin { makeFlow(id: $0, host: "a.test", path: "/one", headers: [HeaderField(name: "X-Old", value: "1")], responseHeaders: [HeaderField(name: "Content-Type", value: "text/plain")], responseBody: Data("hello".utf8)) }
        _ = store.begin {
            var f = makeFlow(id: $0, host: "b.test", path: "/two")
            f.isHidden = true
            return f
        }
        let id3 = store.begin { makeFlow(id: $0, host: "a.test", path: "/three", state: .inProgress) }

        let rule = makeRule(name: "Rewrite", host: "a.test", action: .rewriteBody(direction: .response, BodyRewriteAction(find: "hello", replacement: "world")))
        let snap = RuleSnapshot(revision: 1, groups: [], rules: [rule])
        let limits = RulesLimits()
        let assets = ManagedAssetStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("pw-assets-\(UUID().uuidString)"), limits: limits, budgets: OwnedFileBudgets(limits: limits))
        let runner = ExecuteRunner(store: store, snapshot: { snap }, environment: { ExecuteEnvironment(assets: assets, makeBody: { .memory($0) }) })

        let req = ExecuteRequest(rules: .allEnabled, selectedIDs: [], filteredIDs: [id1, id3])
        runner.prepare(req)
        #expect(runner.flowScope == .filtered && runner.ruleCount == 1 && runner.flowCount(for: .filtered) == 2 && runner.flowCount(for: .all) == 2 && runner.canStart)

        let task = try #require(runner.runNow(req, scope: .filtered))
        await task.value
        guard case .finished(let summary) = runner.phase else {
            Issue.record("expected finished")
            return
        }
        #expect(summary.considered == 2 && summary.modifiedFlows == 1 && summary.skippedInProgress == 1 && runner.canUndoLastRun)
        #expect(ExecuteRunBanner.of(phase: runner.phase, canUndo: true, dismissedRunID: nil)?.canShowDetails == true)
        #expect(ExecuteRunBanner.of(phase: runner.phase, canUndo: true, dismissedRunID: summary.runID) == nil)
        #expect(ExecuteNotStartedReason.of(phase: .idle, ruleCount: 0, flowCount: 1) == .noRules)
        #expect(ExecuteNotStartedReason.of(phase: .idle, ruleCount: 1, flowCount: 0) == .noFlows)
        #expect(!ExecuteSummaryPresentation.lines(summary, ruleName: { _ in "Rewrite" }).isEmpty)

        let updated = try #require(store.flow(id1))
        #expect(ExecuteDetailBanner.of(updated)?.kind == .modified)
        let diff = ExecuteDiff.compare(updated)
        #expect(!diff.isEmpty && !diff.response.isEmpty)
        #expect(!ExecuteSummaryPresentation.resultLines(of: updated, ruleName: { _ in "Rewrite" }).isEmpty)

        #expect(runner.undoLastRun() == 1 && !runner.canUndoLastRun)
        #expect(store.flow(id1)?.executeOverlay == nil)
    }

    @Test func trafficToolsModelBulkConditionsBadgesAndShortcuts() throws {
        var initial = TrafficPolicy()
        initial.noCaching = true
        initial.conditions.enabled = true
        let provider = TrafficPolicyProvider()
        var persistCount = 0
        let model = TrafficToolsModel(provider: provider, initial: initial, persist: { _ in persistCount += 1 })
        #expect(!model.policy.noCaching && !model.policy.conditions.enabled)

        let a1 = try model.addAllow(host: "API.Example.com", port: nil).get()
        let a2 = try model.addAllow(host: "b.example.com", port: 8080).get()
        #expect(a1.matcher.hostPattern == "api.example.com")
        if case .failure = model.addAllow(host: "   ", port: nil) {} else { Issue.record("expected invalid host") }

        let b1 = try model.addBlock(host: "ads.test", port: nil, scheme: "https", method: "GET", pathPrefix: "/ad").get()
        model.setAllowEnabled(true)
        model.setBlockEnabled(true)
        model.setNoCaching(true)
        let h1 = try model.addHostCondition(host: "slow.test", port: nil, selection: .preset(.wifi)).get()
        model.setConditionsEnabled(true)
        #expect(model.badges.map(\.id) == ["noCaching", "allowList", "blockList", "conditions"])
        #expect(model.badges.compactMap(\.tab) == [.allow, .block, .conditions])

        let beforeBulk = persistCount
        model.setEntriesEnabled([a1.id, a2.id], enabled: false)
        #expect(persistCount == beforeBulk + 1 && model.allowListIsInertHint)
        model.removeEntries([a1.id, a2.id])
        #expect(model.policy.allowEntries.isEmpty && model.policy.blockEntries.count == 1)
        model.clearEntries(in: .block)
        #expect(model.policy.blockEntries.isEmpty)
        model.setHostConditions([h1.id], enabled: false)
        model.removeHostConditions([h1.id])
        #expect(model.policy.conditions.hostRules.isEmpty)

        var prov = TrafficToolsProvenance()
        prov.blockedByEntry = b1.id
        prov.noCaching = true
        prov.networkCondition = "preset.wifi"
        #expect(TrafficPresentation.provenanceLines(for: prov).count == 3)
        #expect(TrafficPresentation.message(for: TrafficPolicyError(list: .allow, index: 0, code: .invalidHostPattern)).isEmpty == false)

        var draft = NetworkProfileDraft(downloadText: "9999999", uploadText: "", latencyText: "-5", lossText: "150")
        let prof = try #require(draft.profile)
        #expect(prof.downloadKbps == 1_000_000 && prof.uploadKbps == nil && prof.latencyMs == 0 && prof.lossPercent == 100)
        draft.latencyText = "nope"
        #expect(draft.profile == nil)

        var fired = 0
        let actions = ToolTableActions(new: { fired += 1 }, toggleEnabled: { fired += 10 })
        #expect(actions.handle(ToolKeyPress(keyCode: 45, characters: "n", modifiers: [.command, .capsLock])))
        #expect(actions.handle(ToolKeyPress(keyCode: 45, characters: "n", modifiers: .command, isRepeat: true)))
        #expect(actions.handle(ToolKeyPress(keyCode: 49, characters: " ", modifiers: [])))
        #expect(!actions.handle(ToolKeyPress(keyCode: 36, characters: "\r", modifiers: .command)))
        #expect(fired == 11)
        #expect(!ToolShortcutLegend.text(for: [.toggleEnabled, .new]).isEmpty)
        #expect(ToolSelectionToggle.targetEnabled(for: [true, true]) == false && ToolSelectionToggle.targetEnabled(for: [true, false]) == true)
        let filter = ToolListFilter(onlyEnabled: true, query: "café")
        #expect(filter.isActive && filter.includes(enabled: true, fields: ["Cafe"]) && !filter.includes(enabled: false, fields: ["Cafe"]))
    }
}
