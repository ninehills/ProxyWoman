import FlowStore
import Foundation
import Testing

@testable import RulesEngine

@Suite struct ModelsValidationMigrationTests {
    @Test func rulesLimitsDefaultsAndSnapshotOrdering() throws {
        let limits = RulesLimits()
        #expect(limits.ruleCount == 500 && limits.groupDepth == 3 && limits.conditionBodyBytes == 52_428_800)

        let gRoot = RuleGroup(name: "Root", enabled: true, order: 0)
        let gChild = RuleGroup(name: "Child", enabled: true, parentID: gRoot.id, order: 0)
        let gOff = RuleGroup(name: "Off", enabled: false, order: 1)
        let rA = TestSupport.makeRule(name: "A", groupID: gChild.id, order: 1, actions: [.init(.hide)])
        let rB = TestSupport.makeRule(name: "B", groupID: gRoot.id, order: 1, actions: [.init(.delay(milliseconds: 10))])
        let rC = TestSupport.makeRule(name: "C", groupID: gOff.id, order: 0, actions: [.init(.hide)])
        let rTop = TestSupport.makeRule(name: "Top", groupID: nil, order: 2, actions: [.init(.hide)])
        let snap = RuleSnapshot(revision: 3, groups: [gRoot, gChild, gOff], rules: [rTop, rB, rA, rC])
        try snap.validateStructure(limits: limits)
        #expect(snap.evaluationOrder.map(\.name) == ["A", "B", "Top"])
        #expect(snap.canHideAtRequestPoint)
        #expect(!RuleSnapshot(revision: 1, rules: [rB]).canHideAtRequestPoint)

        // Cycle, depth, duplicate ID, missing group
        let c1 = UUID(), c2 = UUID()
        let cyc = RuleSnapshot(revision: 1, groups: [
            RuleGroup(id: c1, name: "1", parentID: c2), RuleGroup(id: c2, name: "2", parentID: c1),
        ], rules: [])
        #expect(throws: RuleValidationError(code: .groupCycle, field: .group)) { try cyc.validateStructure(limits: limits) }

        var deepGroups: [RuleGroup] = []
        var parent: UUID?
        for i in 0..<(limits.groupDepth + 1) {
            let g = RuleGroup(name: "g\(i)", parentID: parent)
            deepGroups.append(g)
            parent = g.id
        }
        #expect(throws: RuleValidationError.self) { try RuleSnapshot(revision: 1, groups: deepGroups, rules: []).validateStructure(limits: limits) }
        #expect(throws: RuleValidationError.self) {
            try RuleSnapshot(revision: 1, groups: [], rules: [TestSupport.makeRule(groupID: UUID(), actions: [.init(.hide)])]).validateStructure(limits: limits)
        }
    }

    @Test func ruleValidationCatchesInvalidConditionsAndActions() throws {
        let limits = RulesLimits()
        let badRows: [ConditionRow] = [
            ConditionRow(field: .host, op: .greaterThan, value: "1"),
            ConditionRow(field: .url, name: "extra", op: .equals, value: "x"),
            ConditionRow(field: .certificate, name: "", op: .equals, value: "x"),
            ConditionRow(field: .certificate, name: "unknownCertField", op: .equals, value: "x"),
            ConditionRow(field: .clientApp, name: "bogusKey", op: .equals, value: "x"),
            ConditionRow(field: .statusCode, op: .equals, value: "abc"),
            ConditionRow(field: .statusCode, op: .inRange, value: "500-200"),
            ConditionRow(field: .requestDate, op: .equals, value: "not-a-date"),
            ConditionRow(field: .host, op: .regex, value: "[unclosed"),
            ConditionRow(field: .host, op: .regex, value: "(a+)+$"),
            ConditionRow(field: .scheme, op: .equals, value: "ftp"),
        ]
        for row in badRows {
            let rule = TestSupport.makeRule(rows: [row], actions: [.init(.hide)])
            #expect(throws: RuleValidationError.self) { try rule.validate(limits: limits) }
        }

        // Actions validation: empty actions, invalid port/status/color/delay/handwritten/preset/connect mixing
        #expect(throws: RuleValidationError.self) {
            try TestSupport.makeRule(actions: []).validate(limits: limits)
        }
        #expect(throws: RuleValidationError.self) {
            try TestSupport.makeRule(actions: [.init(.rewriteStatus(RewriteStatusAction(status: 101)))]).validate(limits: limits)
        }
        #expect(throws: RuleValidationError.self) {
            try TestSupport.makeRule(actions: [.init(.mark(MarkAction(background: "not-hex")))]).validate(limits: limits)
        }
        #expect(throws: RuleValidationError.self) {
            try TestSupport.makeRule(actions: [.init(.delay(milliseconds: -1))]).validate(limits: limits)
        }
        #expect(throws: RuleValidationError.self) {
            try TestSupport.makeRule(actions: [.init(.returnPreset(PresetResponse(preset: .found302, location: nil)))]).validate(limits: limits)
        }
        #expect(throws: RuleValidationError.self) {
            try TestSupport.makeRule(
                rows: [ConditionRow(field: .statusCode, op: .equals, value: "200")],
                actions: [.init(.returnConnectTunnel)]
            ).validate(limits: limits)
        }
        #expect(throws: RuleValidationError.self) {
            try TestSupport.makeRule(actions: [.init(.returnConnectTunnel), .init(.delay(milliseconds: 10))]).validate(limits: limits)
        }

        // Execution warnings: response condition + request action, action after final
        let warnRule = TestSupport.makeRule(
            rows: [ConditionRow(field: .statusCode, op: .equals, value: "200")],
            actions: [.init(.editHeaders(direction: .request, operations: [.set(name: "X-A", value: "1")])), .init(.hide), .init(.delay(milliseconds: 5))]
        )
        let warns = RuleValidation.executionWarnings(warnRule)
        #expect(warns[0]?.contains(.requestActionVisibleOnly) == true)
        #expect(warns[2]?.contains(.afterFinalAction) == true)
    }

    @Test func legacyRuleMatcherSimpleRulesAndMigrationAnalyzer() throws {
        let m = RuleMatcher(scheme: "https", hostPattern: "*.example.com", port: 443, method: "GET", path: .prefix("/api/"))
        #expect(m.matches(TestSupport.target(host: "a.example.com", path: "/api/x"), status: nil))
        #expect(!m.matches(TestSupport.target(host: "a.example.com", path: "/other"), status: nil))
        #expect(throws: RuleValidationError.self) { try RuleMatcher(path: .regex("[bad")).validate() }

        // Legacy V1 conversions & round-trips
        let leg = LegacyRule(
            id: UUID(), name: "old", enabled: true, order: 0, matcher: m,
            action: .editHeaders(direction: .request, operations: [.set(name: "X-Old", value: "1")]))
        let v2 = Rule(migrating: leg)
        try v2.validate()
        #expect(v2.simple != nil)
        #expect(Rule(id: UUID(), name: "m", enabled: true, order: 0, matcher: m, annotation: .mark(MarkAction(background: "#FF0000"))).simpleAnnotation != nil)
        #expect(v2.oldEditorForm != nil)

        // MigrationAnalyzer detects final-action shadowing and later-sees-earlier rewrite overlap
        let r1 = LegacyRule(id: UUID(), name: "first", enabled: true, order: 0, matcher: RuleMatcher(hostPattern: "*.example.com"), action: .mapLocal(MapLocalAction(assetID: UUID(), headers: [])))
        let r2 = LegacyRule(id: UUID(), name: "second", enabled: true, order: 1, matcher: RuleMatcher(hostPattern: "api.example.com"), action: .editHeaders(direction: .request, operations: [.set(name: "X-A", value: "1")]))
        let r3 = LegacyRule(id: UUID(), name: "rw", enabled: true, order: 2, matcher: RuleMatcher(hostPattern: "api.example.com", path: .prefix("/a")), action: .mapRemote(MapRemoteAction(targetScheme: "https", targetHost: "api.example.com", targetPort: 443, path: .replace("/b"))))
        let r4 = LegacyRule(id: UUID(), name: "after", enabled: true, order: 3, matcher: RuleMatcher(hostPattern: "api.example.com", path: .prefix("/b")), action: .editHeaders(direction: .request, operations: [.set(name: "X-B", value: "1")]))
        let findings = MigrationAnalyzer.report(for: [r1, r2, r3, r4]).pairs
        #expect(findings.contains(where: { $0.changeClass == .finalAction }))
        #expect(findings.contains(where: { $0.changeClass == .laterSeesEarlier }))
    }

    @Test func inlineSchemaAndCodableCompatibility() throws {
        // Inline schema v1 JSON decodes via RuleStorage.read and migrates to current rules
        let id = UUID(uuidString: "00000000-0000-0000-0000-000000000010")!
        let v1JSON = """
        {"schemaVersion":1,"revision":2,"rules":[{"id":"\(id.uuidString)","name":"v1","enabled":true,"order":0,
        "matcher":{"hostPattern":"api.example.com","path":{"prefix":{"_0":"/v1"}}},"action":{"editHeaders":{"direction":"request","operations":[{"set":{"name":"X-V1","value":"1"}}]}}}],"assets":[]}
        """
        guard case .migrated(let cfg, _, _) = try RuleStorage.read(Data(v1JSON.utf8), limits: RulesLimits()) else {
            Issue.record("expected migrated schema v1")
            return
        }
        #expect(cfg.revision == 3 && cfg.rules.count == 1)
        #expect(cfg.rules[0].conditions.rows.contains(where: { $0.field == .host && $0.value == "api.example.com" }))

        // Inline R4–R7 action Codable round-trips with sorted keys (byte-stable)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        let rule = TestSupport.makeRule(
            id: id, name: "full",
            rows: [
                ConditionRow(field: .host, op: .equals, value: "api.example.com"),
                ConditionRow(field: .requestHeader, name: "X-Key", op: .contains, value: "v", nameCaseSensitive: false),
            ],
            actions: [
                .init(.editHeaders(direction: .request, operations: [
                    .set(name: "X-A", value: "1", nameCaseSensitive: false),
                    .regex(name: "X-B", pattern: "a", replacement: "b", caseSensitive: false),
                ])),
                .init(.modifyURL(URLEditAction(mode: .findReplace, find: "/v1", replacement: "/v2"))),
                .init(.modifyQuery(QueryEditAction(operations: [.set(name: "k", value: "v"), .remove(name: "drop")]))),
                .init(.editCookies(direction: .response, operations: [.appendToValue(name: "sid", text: "; Secure")])),
                .init(.rewriteBody(direction: .response, BodyRewriteAction(find: "a", replacement: "b", operation: .streamReplace, streamJSONPath: "$.a"))),
                .init(.mark(MarkAction(background: "#112233", foreground: "#FFFFFF"))),
                .init(.comment(CommentAction(mode: .append, text: "ok"))),
            ]
        )
        let bytes1 = try enc.encode(rule)
        let round = try JSONDecoder().decode(Rule.self, from: bytes1)
        #expect(round == rule)
        #expect(try enc.encode(round) == bytes1)
    }
}
