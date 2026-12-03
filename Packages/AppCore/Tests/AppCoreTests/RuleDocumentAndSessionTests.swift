import FlowStore
import Foundation
import Localization
import RulesEngine
import Testing
@testable import AppCore

@MainActor @Suite(.productionChinese) struct RuleDocumentAndSessionTests {
    @Test func documentValidationRoundTripSplitMergeAndSeed() {
        let empty = RuleDocument(newIn: nil)
        #expect(empty.validate(limits: RulesLimits()).issues[.actions] == .noActions)

        let start = RuleDocument(startingIn: nil)
        #expect(start.conditions.rows.count == 1 && start.actions.count == 1 && start.actions[0].type == .mark)

        var doc = RuleDocument(startingIn: nil)
        doc.name = "FinalAll"
        doc.conditions = ConditionsDraft(group: ConditionGroup(mode: .all, rows: [ConditionRow(field: .allSessions, op: .equals, value: "")]))
        doc.actions = [ActionDraft(type: .hide)]
        let valid = doc.validate(limits: RulesLimits())
        #expect(valid.rule != nil && valid.confirmations == [.everySessionFinal])

        var responseDoc = RuleDocument(startingIn: nil)
        responseDoc.conditions = ConditionsDraft(group: ConditionGroup(mode: .all, rows: [ConditionRow(field: .statusCode, op: .equals, value: "200")]))
        var finalMark = ActionDraft(type: .mark)
        finalMark.isFinal = true
        responseDoc.actions = [ActionDraft(type: .mapRemote), finalMark]
        let respVal = responseDoc.validate(limits: RulesLimits())
        #expect(respVal.cardStates[responseDoc.actions[0].id] == .requestSkippedAtResponse)
        #expect(respVal.issues[.action(responseDoc.actions[1].id, .final)] == .finalActionAtLaterPoint)

        let multiOps: [HeaderEdit] = (0..<20).map { .set(name: "X-\($0)", value: "v\($0)") }
        let multiRule = makeRule(name: "ManyHeaders", action: .editHeaders(direction: .request, operations: multiOps))
        var splitDoc = RuleDocument(rule: multiRule)
        #expect(splitDoc.actions.count == 20)
        #expect(splitDoc.validate(limits: RulesLimits()).rule?.actions == multiRule.actions)
        splitDoc.actions[0].valueText = "changed"
        let merged = splitDoc.validate(limits: RulesLimits()).rule
        #expect(merged?.actions.count == 1)

        let numbering = RuleCardNumbering()
        #expect(numbering.index(rule: multiRule, revision: 1, stored: 0, code: .applied) == 0)
        #expect(numbering.index(rule: multiRule, revision: 1, stored: 0, code: .finalStop) == 19)
        #expect(numbering.builds == 1)
        _ = numbering.index(rule: multiRule, revision: 2, stored: 0, code: .applied)
        #expect(numbering.builds == 2)

        let seeded = RuleDocument.fromFlow(makeFlow(path: "/api/a/b?x=1"), kind: .mapLocalDirectory)
        #expect(seeded.actions[0].type == .returnDirectory && seeded.actions[0].directoryPrefix == "/api/a/")
        let err = RuleValidationError(code: .actionNotAllowedAtJudgmentPoint, field: .action(index: 0))
        #expect(RuleDraftIssue(documentError: err) == .actionNotAllowedAtResponsePoint)
        #expect(RuleDraftIssue(err) == .statusRangeNotAllowed)
    }

    @Test func sessionLifecycleSwitchReconcileImportAndClosePrompt() async {
        let g1 = RuleGroup(name: "G1", enabled: true, parentID: nil, order: 0)
        let r1 = makeRule(name: "One", order: 0, groupID: g1.id)
        let r2 = makeRule(name: "Two", order: 1, groupID: g1.id)
        let store = MockRuleStore(groups: [g1], rules: [r1, r2])
        let model = RulesEditorModel(client: await store.client(), limits: RulesLimits(), fileAccess: ScopedFileAccess(start: { _ in true }, stop: { _ in }), directoryBookmarking: DirectoryBookmarking(make: { _ in Data([1, 2, 3]) }))
        await model.load()

        let session = RuleEditorSession(model: model)
        session.openRule(r1.id)
        #expect(!session.isDirty && session.closeDecision() == .closeNow)
        session.update { $0.name = "OneEdited" }
        #expect(session.isDirty)
        if case .askSave(let name) = session.closeDecision() { #expect(name == "OneEdited") } else { Issue.record("expected askSave") }

        session.openRule(r2.id)
        #expect(session.pendingSwitch == .rule(r2.id))
        await session.resolvePendingSwitch(.cancel)
        #expect(session.pendingSwitch == nil && session.document?.id == r1.id)

        session.openRule(r2.id)
        await session.resolvePendingSwitch(.save)
        #expect(session.document?.id == r2.id && model.rules.first { $0.id == r1.id }?.name == "OneEdited")

        session.openNew(inGroup: g1.id)
        session.update { $0.actions = [ActionDraft(type: .returnFile)] }
        #expect(session.closeDecision() == .askDiscardOnly)
        let cardID = session.document!.actions[0].id
        await session.importFile(URL(fileURLWithPath: "/tmp/test.json"), forAction: cardID)
        #expect(session.document?.actions[0].file.asset?.displayName == "test.json")
        #expect(session.document?.actions[0].file.headers.first?.value == "application/json")
        #expect(await session.save() == .saved && !session.isNew)

        session.update {
            $0.actions = [ActionDraft(type: .returnDirectory)]
            $0.actions[0].directoryPrefix = "/static/"
        }
        await session.chooseDirectory(URL(fileURLWithPath: "/tmp/www"), forAction: session.document!.actions[0].id)
        #expect(session.document?.actions[0].directory.displayName == "www")

        let demoFile = FileManager.default.temporaryDirectory.appendingPathComponent("pw-magic-\(UUID().uuidString).txt")
        FileManager.default.createFile(atPath: demoFile.path, contents: Data("hi".utf8))
        defer { try? FileManager.default.removeItem(at: demoFile) }
        session.update {
            $0.actions = [ActionDraft(type: .magicString)]
            $0.actions[0].magicText = demoFile.path
        }
        await session.convertMagicStringToReturnFile(forAction: session.document!.actions[0].id)
        #expect(session.document?.actions[0].type == .returnFile)

        let savedR2 = model.rules.first { $0.id == r2.id }!
        session.discard()
        session.openRule(r2.id)
        var changedExternally = savedR2
        changedExternally.name = "ExternalName"
        _ = await model.commitEditedRule(changedExternally)
        #expect(session.hasExternalChange)
        #expect(await session.save() == .failed(.conflict))
        session.keepMyVersion()
        #expect(!session.hasExternalChange)
        session.reloadSaved()
        #expect(session.document?.name == "ExternalName")

        let longPrompt = RuleEditorWindowPresentation.closePrompt(.askSave(name: String(repeating: "a", count: 30)))
        #expect(longPrompt?.canSave == true && longPrompt?.message.contains("…") == true)
        #expect(RuleEditorWindowPresentation.closePrompt(.closeNow) == nil)
        #expect(RuleEditorWindowPresentation.windowTitle(isNew: true) != RuleEditorWindowPresentation.windowTitle(isNew: false))
        #expect(RuleEditorWindowPresentation.failureMessage(.failed(.conflict)) != nil)
        session.discard()
        await session.settled()
        #expect(session.document == nil)
    }
}
