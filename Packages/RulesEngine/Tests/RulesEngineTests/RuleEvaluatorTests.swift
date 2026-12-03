import FlowStore
import Foundation
import Testing

@testable import RulesEngine

@Suite struct RuleEvaluatorTests {
    @Test func connectRequestResponseAndCompletionPipeline() throws {
        let tunnelRule = TestSupport.makeRule(
            name: "tunnel", rows: [ConditionRow(field: .host, op: .equals, value: "pin.example.com")],
            actions: [.init(.noDecrypt)])
        let closeRule = TestSupport.makeRule(
            name: "close", rows: [ConditionRow(field: .host, op: .equals, value: "drop.example.com")],
            actions: [.init(.closeConnection(.reset))])
        let snapConnect = RuleSnapshot(revision: 1, rules: [tunnelRule, closeRule])
        let c1 = RuleEvaluator.connect(target: TestSupport.target(host: "pin.example.com", method: "CONNECT", path: "/"), snapshot: snapConnect, tool: .decrypt)
        #expect(c1.disposition == .noDecrypt)
        let c2 = RuleEvaluator.connect(target: TestSupport.target(host: "drop.example.com", method: "CONNECT", path: "/"), snapshot: snapConnect, tool: .decrypt)
        #expect(c2.disposition == .close(.reset, ruleID: closeRule.id))

        // Request -> Response -> Completion with pending actions, occurrence cap, delay capping, annotations
        let reqAndRes = TestSupport.makeRule(
            name: "both", order: 0, occurrence: .times(1...1),
            rows: [ConditionRow(field: .path, op: .startsWith, value: "/v1")],
            actions: [
                .init(.editHeaders(direction: .request, operations: [.set(name: "X-Req", value: "1")])),
                .init(.modifyQuery(QueryEditAction(operations: [.set(name: "env", value: "dev")]))),
                .init(.editHeaders(direction: .response, operations: [.set(name: "X-Res", value: "2")])),
                .init(.rewriteStatus(RewriteStatusAction(status: 202, reason: "Accepted"))),
                .init(.delay(milliseconds: 200)),
                .init(.comment(CommentAction(mode: .append, text: "seen"))),
            ])
        let compRule = TestSupport.makeRule(
            name: "slow", order: 1,
            rows: [ConditionRow(field: .durationMs, op: .greaterThan, value: "100")],
            actions: [.init(.mark(MarkAction(background: "#FF0000")))])
        let snap = RuleSnapshot(revision: 2, rules: [reqAndRes, compRule])
        let hits = RuleHitCounter()

        let reqDec = try RuleEvaluator.request(TestSupport.requestHead(), snapshot: snap, hits: hits)
        #expect(reqDec.effectiveHead.headers.values(for: "X-Req") == ["1"])
        if case .remote(let r) = reqDec.route { #expect(r.target(applyingTo: TestSupport.target()).pathAndQuery == "/v1/items?env=dev") }
        else { Issue.record("expected remote route from modifyQuery") }
        #expect(reqDec.delayMilliseconds == 200)
        #expect(reqDec.carry?.pending.count == 1)

        // Second request skips occurrence(.times(1)) rule
        let reqDec2 = try RuleEvaluator.request(TestSupport.requestHead(), snapshot: snap, hits: hits)
        #expect(reqDec2.effectiveHead.headers.values(for: "X-Req").isEmpty)

        // Response phase applies pending actions + records status rewrite & carry
        let resDec = try RuleEvaluator.response(TestSupport.responseHead(), after: reqDec, snapshot: snap, hits: hits)
        #expect(resDec.effectiveHead.headers.values(for: "X-Res") == ["2"])
        #expect(resDec.statusRewrite == 202 && resDec.statusReason == "Accepted")

        // Completion phase triggers duration rule
        let compDec = RuleEvaluator.completion(
            after: reqDec, response: resDec, snapshot: snap, facts: ExchangeFacts(),
            completion: CompletionFacts(state: .completed, durationMilliseconds: 500, responseWireBytes: 100),
            hits: hits)
        #expect(compDec.annotations.contains(where: { if case .mark = $0 { true } else { false } }))
    }

    @Test func finalStopLocalRoutesUpgradeRejectionsAndBodyNeeds() throws {
        // Local preset response stops subsequent rules with .finalStop / .skippedAfterFinal
        let localRule = TestSupport.makeRule(
            name: "local", order: 0,
            actions: [.init(.returnPreset(PresetResponse(preset: .notFound404, body: "nope")))])
        let afterRule = TestSupport.makeRule(
            name: "after", order: 1,
            actions: [.init(.editHeaders(direction: .request, operations: [.set(name: "X-After", value: "1")]))])
        let snap = RuleSnapshot(revision: 1, rules: [localRule, afterRule])
        let dec = try RuleEvaluator.request(TestSupport.requestHead(), snapshot: snap)
        guard case .generated(let gen) = dec.route else {
            Issue.record("expected generated route")
            return
        }
        #expect(gen.status == 404 && gen.body == Data("nope".utf8))
        #expect(dec.matches.outcomes.contains(where: { $0.code == .finalStop }))
        #expect(dec.effectiveHead.headers.values(for: "X-After").isEmpty)

        // Upgrade candidate rejects breakpoint / local routes / body rewrite cleanly
        let upgHead = TestSupport.requestHead(headers: [
            HeaderField(name: "Connection", value: "Upgrade"),
            HeaderField(name: "Upgrade", value: "websocket"),
        ])
        let upgRule = TestSupport.makeRule(actions: [
            .init(.breakpoint(direction: .request, mode: .headers)),
            .init(.returnPreset(PresetResponse(preset: .notFound404))),
        ])
        let upgDec = try RuleEvaluator.request(upgHead, snapshot: RuleSnapshot(revision: 1, rules: [upgRule]))
        #expect(upgDec.breakpoint == nil && upgDec.route == .original)
        #expect(upgDec.matches.outcomes.filter { $0.code == .unsupportedUpgradeAction }.count == 2)

        // Response-stage replacement & recordedRequestActions
        let repRule = TestSupport.makeRule(
            rows: [ConditionRow(field: .statusCode, op: .equals, value: "500")],
            actions: [
                .init(.editHeaders(direction: .request, operations: [.set(name: "X-Late", value: "1")])),
                .init(.returnPreset(PresetResponse(preset: .emptyHTML200, body: "fallback"))),
            ])
        let repSnap = RuleSnapshot(revision: 1, rules: [repRule])
        let baseReq = try RuleEvaluator.request(TestSupport.requestHead(), snapshot: repSnap)
        let repRes = try RuleEvaluator.response(TestSupport.responseHead(status: 500), after: baseReq, snapshot: repSnap)
        #expect(repRes.recordedRequestActions.count == 1)
        #expect(repRes.replacement != nil)

        // RuleSnapshotProvider publish & enable/disable
        let provider = RuleSnapshotProvider()
        provider.publish(snap)
        #expect(provider.current().revision == 1)
        provider.setEnabled(false)
        #expect(!provider.isEnabled)

        // BodyNeedAssessment distinguishes preForwardHold vs earlyDecision
        let bodyRule = TestSupport.makeRule(
            rows: [ConditionRow(field: .requestBody, op: .contains, value: "secret")],
            actions: [.init(.editHeaders(direction: .request, operations: [.set(name: "X-Found", value: "1")]))])
        let need = RuleEvaluator.assessRequestBodyNeed(
            TestSupport.requestHead(), snapshot: RuleSnapshot(revision: 1, rules: [bodyRule]), facts: ExchangeFacts())
        #expect(need.needsBody && need.requiresPreForwardHold && need.allowsEarlyDecision)
    }
}
