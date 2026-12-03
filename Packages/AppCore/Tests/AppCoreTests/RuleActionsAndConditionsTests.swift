import FlowStore
import Foundation
import Localization
import RulesEngine
import Testing
@testable import AppCore

@Suite(.productionChinese) struct RuleActionsAndConditionsTests {
    @Test func actionTypesCatalogAvailabilityAndDrafts() {
        #expect(ActionCatalog.menuGroups.flatMap { $0 }.count == ActionType.allCases.count - ActionCatalog.legacyOnlyTypes.count)
        #expect(Set(ActionType.allCases.map(\.titleKey)).count == ActionType.allCases.count)
        for type in ActionType.allCases {
            #expect(!L10n.string(type.titleKey).isEmpty && !L10n.string(type.hintKey).isEmpty)
        }
        #expect(ActionType.editResponseHeaders.availability(at: .completion, conditionsAreConnectOnly: false, siblings: []) == .unavailable(.onlyAnnotationAtCompletion))
        #expect(ActionType.noDecrypt.availability(at: .request, conditionsAreConnectOnly: false, siblings: []) == .unavailable(.needsConnectPointConditions))
        #expect(ActionType.noDecrypt.availability(at: .connect, conditionsAreConnectOnly: true, siblings: []) == .available)
        #expect(ActionType.noDecrypt.availability(at: .connect, conditionsAreConnectOnly: true, siblings: [.mapRemote]) == .unavailable(.connectOnlyMixed))

        var hdr = ActionDraft(type: .editRequestHeaders)
        hdr.keyText = "X-Test"
        hdr.valueText = "val"
        #expect(hdr.keyText == "X-Test" && hdr.valueText == "val")
        hdr.setMode("findReplace")
        hdr.findText = "a"
        hdr.valueText = "b"
        hdr.setKeyCase(true)
        #expect(hdr.keyCaseOn == true && hdr.findText == "a" && hdr.valueText == "b")
        let hdrDesc = ActionEditorDescriptor(draft: hdr)
        #expect(hdrDesc.showsKey && hdrDesc.showsValue && hdrDesc.showsValueCase && hdrDesc.modes.count == 6)
        #expect(hdr.build(limits: RulesLimits()).action != nil)

        var body = ActionDraft(type: .rewriteResponseBody)
        body.setMode("streamReplace")
        body.body.streamJSONPath = "$.x"
        body.findText = "old"
        body.valueText = "new"
        body.setEditorLanguage("json")
        let bodyDesc = ActionEditorDescriptor(draft: body)
        #expect(bodyDesc.showsStreamJSONPath && body.body.editorLanguage == "json")
        #expect(body.build(limits: RulesLimits()).action != nil)

        var url = ActionDraft(type: .modifyURL)
        url.setMode("set")
        url.valueText = "https://b.test/p"
        #expect(url.build(limits: RulesLimits()).action != nil)

        var delay = ActionDraft(type: .delay)
        delay.delayText = "250"
        #expect(delay.build(limits: RulesLimits()).action != nil)
        delay.delayText = "-1"
        #expect(delay.build(limits: RulesLimits()).issues[.delay] == .invalidDelay)

        var status = ActionDraft(type: .rewriteStatus)
        status.status.status = "418"
        #expect(status.build(limits: RulesLimits()).action != nil)

        var preset = ActionDraft(type: .returnPreset)
        preset.preset = .found302
        preset.presetLocation = ""
        #expect(preset.build(limits: RulesLimits()).issues[.presetLocation] == .presetNeedsLocation)
        preset.presetLocation = "https://b.test/"
        #expect(preset.build(limits: RulesLimits()).action != nil)

        var hw = ActionDraft(type: .returnHandwritten)
        hw.handwrittenText = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\nhi"
        #expect(HandwrittenCounter.bytes(hw.handwrittenText) > 0 && hw.build(limits: RulesLimits()).action != nil)

        var magic = ActionDraft(type: .magicString)
        magic.magicText = "*exit"
        #expect(magic.isIntrinsicallyFinal && RuleBuilderPresentation.stopProcessing(for: magic).isLocked)
        #expect(RuleBuilderPresentation.matchCountLine(0)?.tone == .failure)
        #expect(RuleBuilderPresentation.matchCountLine(3)?.tone == .success)
        #expect(ActionMenuPresentation.sections(availability: { _ in .available }).count == ActionCatalog.menuGroups.count)
    }

    @Test func conditionsCatalogDescriptorsSuggestionsAndLiveMatch() async throws {
        #expect(ConditionFieldCatalog.menuGroups.count == 15 && ConditionFieldCatalog.menuSections.count == 3)
        #expect(ConditionFieldCatalog.deprecatedFields == [.sessionState, .cookie, .tlsVersion])
        #expect(ConditionFieldCatalog.isLegacyOnly(field: .port, name: nil) && !ConditionFieldCatalog.isLegacyOnly(field: .host, name: nil))

        var draft = ConditionsDraft()
        draft.addRow()
        #expect(draft.rows.count == 1 && !draft.canRemoveRows)
        draft.rows[0].setField(.scheme)
        #expect(draft.rows[0].row.op == .equals && draft.rows[0].row.value == "https")
        draft.rows[0].setField(.certificate)
        #expect(draft.rows[0].row.name == CertificateField.default.rawValue)
        draft.rows[0].setName(CertificateField.validity.rawValue)
        #expect(!ConditionFieldCatalog.showsValue(field: .certificate, name: draft.rows[0].row.name, op: .equals))
        #expect(CertificateValidity.decode(op: .equals, value: "valid") == true && CertificateValidity.decode(op: .equals, value: "invalid") == false)
        draft.rows[0].setField(.requestDate)
        let date = try #require(ConditionDate.date(from: "2026-05-09"))
        #expect(ConditionDate.string(from: date) == "2026-05-09" && ConditionDate.display("2026-05-09") == "05/09/2026")
        #expect(ConditionDate.date(from: "2026-02-31") == nil)

        draft.addRow(after: draft.rows[0].id)
        draft.rows[1].setField(.statusCode)
        #expect(draft.judgmentPoint == .response && draft.canRemoveRows)
        let desc = draft.rows[1].descriptor()
        #expect(desc.valueControl != .none && !desc.showsValueCase)
        #expect(!ConditionPresentation.summary(draft.conditionGroup() ?? ConditionGroup(mode: .all, rows: [])).isEmpty)

        let f1 = makeFlow(id: 1, host: "b.test", headers: [HeaderField(name: "X-One", value: "1"), HeaderField(name: "Cookie", value: "sid=abc")], responseHeaders: [HeaderField(name: "Set-Cookie", value: "r=9; Path=/")])
        let f2 = makeFlow(id: 2, host: "a.test", headers: [HeaderField(name: "X-Two", value: "2")])
        let f3 = makeFlow(id: 3, host: "a.test")
        #expect(ConditionSuggestions.values(field: .host, name: nil, in: [f1, f2, f3], limit: 2) == ["a.test", "b.test"])
        #expect(ConditionSuggestions.values(field: .requestHeader, name: nil, role: .names, in: [f1, f2], limit: 5).contains("X-One"))
        #expect(ConditionSuggestions.values(field: .requestCookie, name: "sid", in: [f1], limit: 5) == ["abc"])
        #expect(ConditionSuggestions.matching(["alpha", "beta", "gamma"], typed: "a", limit: 2) == ["alpha", "beta"])

        let flowStore = makeStore()
        _ = flowStore.begin { makeFlow(id: $0, host: "b.test") }
        _ = flowStore.begin { makeFlow(id: $0, host: "a.test") }
        let service = LiveMatchService(debounce: .zero, sleep: { _ in })
        let cond = ConditionGroup(mode: .all, rows: [ConditionRow(field: .host, op: .equals, value: "a.test")])
        let report = try await service.count(cond, store: flowStore).value
        #expect(report.matchedIDs.count == 1)

        var seen: [Int] = []
        let stream = service.updates(cond, store: flowStore, interval: .zero)
        for await r in stream {
            seen.append(r.matchedIDs.count)
            if seen.count == 1 { _ = flowStore.begin { makeFlow(id: $0, host: "a.test") } } else { break }
        }
        #expect(seen == [1, 2])
    }
}
