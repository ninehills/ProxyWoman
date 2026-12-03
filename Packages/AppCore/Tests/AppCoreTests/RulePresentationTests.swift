import FlowStore
import Foundation
import Localization
import RulesEngine
import Testing
@testable import AppCore

@Suite(.productionChinese) struct RulePresentationTests {
    @Test func ruleKindsAndSummariesInChineseAndEnglish() {
        #expect(RuleKind.allCases.map(\.rawValue) == [
            "mapLocal", "mapLocalDirectory", "mapRemote", "editHeaders", "breakpoint",
            "rewriteBody", "rewriteStatus", "mark", "comment", "hide",
        ])
        for kind in RuleKind.allCases {
            #expect(!kind.title.isEmpty && !kind.systemImage.isEmpty)
        }
        #expect(RuleKind.editHeaders.hasDirection && !RuleKind.mapLocal.hasDirection && RuleKind.hide.isAnnotation)
        #expect(RuleDraftWarning.methodCase("get").message().contains("get"))

        let assetID = UUID()
        let en = enLocalizer()
        let samples: [ActionKind] = [
            .modifyURL(URLEditAction(mode: .set, find: "", replacement: "https://b.test/x", caseSensitive: false)),
            .modifyURL(URLEditAction(mode: .findReplace, find: "a", replacement: "b", caseSensitive: false)),
            .modifyURL(URLEditAction(mode: .regex, find: "a+", replacement: "b", caseSensitive: false)),
            .modifyURL(URLEditAction(mode: .append, find: "", replacement: "?k=1", caseSensitive: false)),
            .modifyQuery(QueryEditAction(operations: [.set(name: "a", value: "1")])),
            .editCookies(direction: .request, operations: [.remove(name: "sid")]),
            .delay(milliseconds: 250),
            .returnHandwritten(HandwrittenResponse(text: "HTTP/1.1 201 Created\r\n\r\n")),
            .returnPreset(PresetResponse(preset: .notFound404)),
            .closeConnection(.reset),
            .returnConnectTunnel,
            .magicString("EXIT"),
            .noDecrypt,
            .rewriteBody(direction: .response, BodyRewriteAction(find: "", replacement: "", syntax: .text, caseSensitive: false, operation: .clear)),
            .rewriteBody(direction: .response, BodyRewriteAction(find: "", replacement: "hi", syntax: .text, caseSensitive: false, operation: .setValue)),
            .rewriteBody(direction: .response, BodyRewriteAction(find: "a", replacement: "b", syntax: .text, caseSensitive: false, operation: .streamReplace, streamJSONPath: "$.d")),
        ]
        for kind in samples {
            #expect(RulePresentation.actionSummary(of: kind) != nil)
            #expect(RulePresentation.actionSummary(of: kind, localizer: en) != nil)
        }

        let longRule = makeRule(name: "Long", action: .rewriteBody(direction: .response, BodyRewriteAction(find: String(repeating: "x", count: 60), replacement: "y")))
        #expect(RulePresentation.actionSummary(of: longRule, assetName: { _ in nil }).contains("…"))

        let fileRule = makeRule(name: "", action: .returnFile(MapLocalAction(assetID: assetID, status: 200, headers: [])))
        #expect(RulePresentation.actionSummary(of: fileRule, assetName: { $0 == assetID ? "a.json" : nil }).contains("a.json"))
        #expect(RulePresentation.displayName("  ") == L10n.string("rules.list.unnamed"))
        #expect(RulePresentation.searchFields(of: fileRule, assetName: { _ in "a.json" }).count == 4)
    }

    @Test func outcomeAndResultLinesDeduplicateAndUseCardIndex() {
        let id = UUID()
        let missing = UUID()
        let summary = RuleMatchSummary(revision: 1, ruleIDs: [id], total: 6, outcomes: [
            RuleOutcome(ruleID: id, code: .applied, actionIndex: 0),
            RuleOutcome(ruleID: id, code: .applied, actionIndex: 0),
            RuleOutcome(ruleID: id, code: .finalStop, actionIndex: 1),
            RuleOutcome(ruleID: id, code: .notApplicableOffline),
            RuleOutcome(ruleID: id, code: .rejected),
            RuleOutcome(ruleID: missing, code: .patternTimedOut),
        ])
        let results = RulePresentation.resultLines(summary, ruleName: { $0 == id ? "R1" : nil }, cardIndex: { _, idx, _ in idx + 2 })
        #expect(results.count == 5 && results[0].tone == RuleResultLine.Tone.applied && results[0].text.contains("3"))
        #expect(results[1].tone == RuleResultLine.Tone.attention && results[1].text.contains("4"))
        #expect(RulePresentation.patternProblemLines(summary, ruleName: { _ in nil }).count == 1)
        #expect(RulePresentation.outcomeLines(nil, ruleName: { _ in nil }).isEmpty)

        let card = RuleCardPresentation.card(for: makeRule(name: "R1"), hits: 4, isReadOnly: false, assetName: { _ in nil })
        #expect(card.hitBadge?.contains("4") == true && card.helpText.contains("\n"))
        let grp = RuleCardPresentation.group(RuleGroup(name: "", enabled: true, parentID: nil, order: 0), counts: (1, 3))
        #expect(grp.title == L10n.string("rules.list.unnamed") && grp.countText.contains("1") && grp.countText.contains("3"))
    }

    @Test func markColorsOccurrenceUpgradeAndPackPresentation() {
        #expect(MarkColorCatalog.entries.count == 28)
        var mark = MarkDraft()
        mark.setBackground(.entry("yellowTransparent"))
        #expect(mark.backgroundChoice == .entry("yellowTransparent") && MarkColorCatalog.opacity(of: mark.backgroundChoice) < 1)
        mark.setForeground(.custom("#112233"))
        #expect(mark.foregroundChoice == .custom("#112233") && MarkColorCatalog.choices(including: .custom("#112233")).contains(.custom("#112233")))
        mark.setForeground(.unchanged)
        #expect(mark.foreground == nil)

        var occ = OccurrenceDraft(.times(2...5))
        #expect(occ.preservedLegacyRange == 2...5 && occ.occurrence == .times(2...5))
        occ.setCountText("abc")
        #expect(occ.issue == .notANumber)
        occ.setCountText("0")
        #expect(occ.issue == .invalidConditionValue)
        occ.setSpecific(false)
        #expect(occ.occurrence == .any)

        let packErrors: [RulePackError] = [
            .newerVersion(9), .tooLarge(limit: 1024), .assetTooLarge(limit: 512),
            .invalidRule(index: 0), .tooManyRules(have: 10, limit: 5), .farxUnsupported, .notAPack, .saveFailed,
        ]
        #expect(Set(packErrors.map { RulePackPresentation.message($0) }).count == packErrors.count)
        #expect(RulePackPresentation.message(.invalidRule(index: 0)).contains("1"))
        #expect(RulePackPresentation.groupName(forFile: "sample.pwrule").contains("sample"))
        let preview = RulePackPresentation.build(wrapperName: "W", rules: 2, groups: 1, fileBytes: [100], lifted: 1, breakpoints: 1, ignored: 1, fileName: "a.pwrule", localizer: L10n.localizer)
        #expect(preview.lines.count == 3 && preview.warnings.count == 3)
        let skipped = RulePackPresentation.skippedLines([SkippedRule(ruleID: UUID(), name: "D", reason: .directoryMapping), SkippedRule(ruleID: UUID(), name: "A", reason: .assetTooLarge)])
        #expect(skipped.count == 2)
        #expect(UpgradeNoticePresentation.make(notice: nil, ruleName: { _ in nil }) == nil)
    }
}
