@testable import ProxyWomanCore
import Foundation
import Localization
import MCPWire
import Testing

@MainActor @Suite(.productionChinese) struct RulesWorkflowTests {
  @Test func actionsConditionsAndLiveMatch() async throws {
    #expect(ActionMenuPresentation.rawGroups.flatMap { $0 }.count == ActType.allCases.filter { !$0.isLegacyOnly }.count)
    #expect(ActType.allCases.allSatisfy { !L10n.string($0.titleKey).isEmpty && !L10n.string($0.hintKey).isEmpty })
    #expect(ActType.editResponseHeaders.availability(of: ActType.editResponseHeaders.traits, at: .completion, conditionsAreConnectOnly: false, siblings: []) == .unavailable(.onlyAnnotationAtCompletion))
    #expect(ActType.noDecrypt.availability(of: ActType.noDecrypt.traits, at: .connect, conditionsAreConnectOnly: true, siblings: [ActType.mapRemote.traits]) == .unavailable(.connectOnlyMixed))

    var hd = ActDraft(type: .editRequestHeaders), bd = ActDraft(type: .rewriteResponseBody), dl = ActDraft(type: .delay), pr = ActDraft(type: .returnPreset), mg = ActDraft(type: .magicString)
    hd.setMode("findReplace")
    (hd.keyText, hd.findText, hd.valueText) = ("X-T", "a", "b")
    hd.setKeyCase(true)
    bd.setMode("streamReplace")
    (bd.body.streamJSONPath, bd.findText, bd.valueText) = ("$.x", "o", "n")
    (dl.delayText, pr.preset, pr.presetLocation, mg.magicText) = ("-1", .found302, "", "*exit")
    #expect(hd.keyCaseOn == true && ActionEditorDescriptor(draft: hd).modes.count == 6 && ActionEditorDescriptor(draft: bd).showsStreamJSONPath)
    #expect(hd.build().action != nil && bd.build().action != nil && dl.build().issues[.delay] == .invalidDelay && pr.build().issues[.presetLocation] == .presetNeedsLocation)
    #expect(mg.isIntrinsicallyFinal && RuleBuilderPresentation.stopProcessing(for: mg).isLocked)

    var cd = ConditionsDraft()
    cd.addRow()
    cd.rows[0].setField(.scheme)
    #expect(ConditionFieldCatalog.menuSections.count == 3 && ConditionFieldCatalog.deprecatedFields == [.sessionState, .cookie, .tlsVersion] && cd.rows[0].row.value == "https")
    cd.rows[0].setField(.certificate)
    cd.rows[0].setName(CertificateField.validity.rawValue)
    #expect(!ConditionFieldCatalog.showsValue(field: .certificate, name: cd.rows[0].row.name, op: .equals))
    cd.addRow(after: cd.rows[0].id)
    cd.rows[1].setField(.statusCode)
    let dt = try #require(ConditionDate.date(from: "2026-05-09"))
    #expect(ConditionDate.string(from: dt) == "2026-05-09" && ConditionDate.display("2026-05-09") == "05/09/2026" && ConditionDate.date(from: "2026-02-31") == nil)
    #expect(cd.judgmentPoint == .response && !ConditionPresentation.summary(cd.conditionGroup() ?? .init()).isEmpty && ConditionGroupPresentation.matchCountLine(count: 0)?.tone == .failure)

    let f1 = makeFlow(id: 1, host: "b.test", headers: [hdr("Cookie", "sid=abc")]), f2 = makeFlow(id: 2), f3 = makeFlow(id: 3)
    #expect(ConditionSuggestions.values(field: .host, name: nil, in: [f1, f2, f3], limit: 2) == ["a.test", "b.test"])
    #expect(ConditionSuggestions.values(field: .requestCookie, name: "sid", in: [f1], limit: 5) == ["abc"] && ConditionSuggestions.matching(["alpha", "beta"], typed: "a", limit: 1) == ["alpha"])

    let fs = makeStore(), svc = LiveMatchService(debounce: .zero, sleep: { _ in }), cond = CGrp(mode: .all, rows: [.init(field: .host, op: .equals, value: "a.test")])
    _ = fs.begin { makeFlow(id: $0, host: "b.test") }
    _ = fs.begin { makeFlow(id: $0) }
    let cnt = try await svc.count(cond, store: fs).value.matchedIDs.count
    var seen: [Int] = []
    for await r in svc.updates(cond, store: fs, interval: .zero) {
      seen.append(r.matchedIDs.count)
      if seen.count == 1 { _ = fs.begin { makeFlow(id: $0) } } else { break }
    }
    #expect(cnt == 1 && seen == [1, 2])
  }

  @Test func documentSessionAndMCP() async throws {
    var doc = RuleDocument(startingIn: nil), rDoc = doc, fm = ActDraft(type: .mark)
    fm.isFinal = true
    (doc.name, doc.conditions, doc.actions) = ("All", .init(group: .init(mode: .all, rows: [.init(field: .allSessions, op: .equals, value: "")])), [.init(type: .hide)])
    (rDoc.conditions, rDoc.actions) = (.init(group: .init(mode: .all, rows: [.init(field: .statusCode, op: .equals, value: "200")])), [.init(type: .mapRemote), fm])
    let rv = rDoc.validate(limits: .init()), multi = makeRule("M", action: .editHeaders(direction: .request, operations: (0..<20).map { .set(name: "X-\($0)", value: "v\($0)") }))
    var split = RuleDocument(rule: multi)
    #expect(RuleDocument(newIn: nil).validate(limits: .init()).issues[.actions] == .noActions && doc.validate(limits: .init()).confirmations == [.everySessionFinal])
    #expect(rv.cardStates[rDoc.actions[0].id] == .requestSkippedAtResponse && rv.issues[.action(rDoc.actions[1].id, .final)] == .finalActionAtLaterPoint && split.actions.count == 20)
    split.actions[0].valueText = "c"
    let ve = RuleValidationError(code: .actionNotAllowedAtJudgmentPoint, field: .action(index: 0))
    let g1 = makeGroup("G1"), r1 = makeRule("One", order: 0, group: g1.id), r2 = makeRule("Two", order: 1, group: g1.id)
    let model = makeModel(MockRuleStore(groups: [g1], rules: [r1, r2, multi]))
    await model.load()
    #expect(split.validate(limits: .init()).rule?.actions.count == 1 && model.outcomeCardIndex(rule: multi.id, stored: 0, code: .finalStop) == 19)
    #expect(RuleDocument.fromFlow(makeFlow(path: "/api/a/b?x=1"), kind: .mapLocalDirectory).actions[0].directoryPrefix == "/api/a/" && DraftIss(ve, document: true) == .actionNotAllowedAtResponsePoint)
    let ses = RuleEditorSession(model: model)
    ses.openRule(r1.id)
    ses.update { $0.name = "OneEd" }
    ses.openRule(r2.id)
    await ses.resolvePendingSwitch(.save)
    #expect(ses.document?.id == r2.id && model.rule(r1.id)?.name == "OneEd")
    ses.openNew(inGroup: g1.id)
    ses.update { $0.actions = [.init(type: .returnFile)] }
    #expect(ses.closeDecision() == .askDiscardOnly)
    await ses.importFile(fURL("/tmp/t.json"), forAction: ses.document!.actions[0].id)
    let savedNew = await ses.save()
    #expect(savedNew == .saved && ses.document?.actions[0].file.headers.first?.value == "application/json")
    ses.discard()
    ses.openRule(r2.id)
    var ext = model.rule(r2.id)!
    ext.name = "Ext"
    _ = await model.commitEditedRule(ext)
    let conf = await ses.save()
    ses.reloadSaved()
    #expect(conf == .failed(.conflict) && ses.document?.name == "Ext" && RuleEditorWindowPresentation.closePrompt(.askSave(name: String(repeating: "a", count: 30)))?.message.contains("…") == true)
    ses.discard()

    let mcpEd = makeModel(), ad = MCPRulesAdapter(editor: mcpEd, globalSwitchOn: { true })
    let cSpec = MCPRuleSpec(name: "Mark", match: ["host": .string("a.test")], action: ["type": .string("mark"), "color": .string("#FFEC1A4D")])
    guard case .saved(let id, let en, _) = await ad.create(cSpec, enable: false) else { return fail("create") }
    let mActs: [[String: MCPVal]] = [
      ["type": .string("modify_url"), "mode": .string("append"), "replacement": .string("?x=1")],
      ["type": .string("edit_headers"), "direction": .string("request"), "operations": .array([.object(["op": .string("set"), "name": .string("X-M"), "value": .string("1")])])],
    ]
    let mCond = MCPConditionsSpec(mode: "all", rows: [.init(field: "host", name: nil, op: "equals", value: "b.test", caseSensitive: false)])
    guard case .saved(let mid, _, _) = await ad.create(.init(name: "Multi", match: nil, action: nil, actions: mActs, conditions: mCond), enable: true) else { return fail("multi") }
    let lOn = await ad.list(includeDisabled: false).rules.count, lAll = await ad.list(includeDisabled: true).rules.count
    guard case .saved(_, let nowOn, _) = await ad.update(id: id, .init(name: "Ren", match: nil, action: nil), enable: true, allowEnabledRule: false) else { return fail("upd") }
    let refEn = await ad.update(id: id, .init(name: "X", match: nil, action: nil), enable: nil, allowEnabledRule: false)
    let mRef = await ad.update(id: mid, .init(name: nil, match: ["host": .string("c")], action: nil), enable: nil, allowEnabledRule: true)
    #expect(!en && lOn == 1 && lAll == 2 && nowOn && refEn == .ruleIsEnabled)
    if case .invalid = mRef {} else { fail("mRef") }
    let log = MCPAuditLog()
    log.record(.init(client: "t", tool: "list_rules", arguments: "", outcome: .ok, durationMs: 1))
    let act = MCPActivityModel(log: log)
    act.clear()
    #expect(act.entries.isEmpty && MCPConfigSnippets.Client.allCases.allSatisfy { MCPConfigSnippets.snippet(for: $0, helperPath: "/App/P's/m", handshakePath: "/tmp/h").contains("proxywoman") })
    #expect(!MCPPresentation.failureText(.alreadyRunning, appName: "PW").isEmpty && !MCPPresentation.outcomeText(.denied(.permission(tool: "x"))).isEmpty)
  }
}
