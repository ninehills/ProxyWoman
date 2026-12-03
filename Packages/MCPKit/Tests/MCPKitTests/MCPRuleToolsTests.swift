import Foundation
@testable import ProxyWomanCore
import MCPWire
import Testing

@Suite struct MCPRuleToolsTests {
    @Test func listRulesRedactsSanitizesAndDescribesContract() async throws {
        let rules = FakeRules(), rid = UUID(), gid = UUID()
        let summary = MCPRuleSummary(
            id: rid, name: "Auth https://x/?token=S1", enabled: true, order: 0, type: "multiple", direction: nil,
            match: ["host": "a.test", "nan": .double(.nan)], summary: "2 actions", mode: "any",
            actions: [
                MCPRuleActionSummary(type: "edit_cookies", direction: "request", isFinal: false, fields: ["operations": [["op": "set", "name": "sid", "value": "COOKIE_S"]]]),
                MCPRuleActionSummary(type: "modify_url", direction: "request", isFinal: false, fields: ["mode": "regex", "find": "FIND_S", "replacement": "REP_S"]),
            ],
            groupID: gid,
            conditions: ["mode": "all", "rows": [["field": "requestHeader", "name": "Authorization", "op": "equals", "value": "Bearer S2"]]])
        await rules.configure(listing: MCPRuleListing(revision: 7, globalSwitchOn: true, rules: [summary]))
        let tool = ListRulesTool(rules: rules)
        for word in ["mode", "multiple", "actions", "group_id", "none"] { #expect(tool.definition.description.contains(word)) }
        let ctx = MCPToolContext(settings: makeMCPSettings(), redactor: MCPRedactor(MCPRedactionSettings(enabled: true)), now: Date())
        let out = try await tool.call([:], context: ctx)
        let text = String(decoding: try out.encoded(), as: UTF8.self)
        for secret in ["S1", "S2", "COOKIE_S", "FIND_S", "REP_S"] { #expect(!text.contains(secret), Comment(rawValue: secret)) }
        #expect(out["revision"] == 7 && out["rules"]?.arrayValue?.first?["group_id"] == .string(gid.uuidString))
        #expect(out["rules"]?.arrayValue?.first?["match"]?["nan"] == 0)
    }

    @Test func createUpdateEnableAndRecordingToolsEnforceValidationAndGates() async throws {
        let rules = FakeRules(), rec = FakeRecording(), rid = UUID()
        let create = CreateRuleTool(rules: rules), update = UpdateRuleTool(rules: rules), toggle = SetRuleEnabledTool(rules: rules), recTool = SetRecordingTool(recording: rec)
        for phrase in ["never clears", "null", "empty string", "Renaming and enabling or disabling are allowed", "unsupported_type", "contains_non_creatable_action", "modify_url, modify_query or edit_cookies"] {
            #expect(update.definition.description.contains(phrase), Comment(rawValue: phrase))
        }
        #expect(create.definition.inputSchema["properties"]?["action"]?["properties"]?["operations"]?["items"]?["required"]?.arrayValue?.compactMap(\.stringValue) == ["op"])

        let ctxNoEnable = MCPToolContext(settings: makeMCPSettings([.createRule, .updateRule, .setRuleEnabled, .setRecording], allowEnabling: false), redactor: MCPRedactor(MCPRedactionSettings()), now: Date())
        let ctxEnable = MCPToolContext(settings: makeMCPSettings([.createRule, .updateRule, .setRuleEnabled, .setRecording], allowEnabling: true), redactor: MCPRedactor(MCPRedactionSettings()), now: Date())

        let saved = try await create.call([
            "name": "Rewrite",
            "conditions": ["mode": "all", "rows": [["field": "host", "op": "equals", "value": "api.test"]]],
            "actions": [
                ["type": "modify_query", "operations": [["op": "set", "name": "v", "value": "2"]]],
                ["type": "edit_cookies", "direction": "request", "operations": [["op": "add_if_missing", "name": "c", "value": "1"]]],
            ],
        ], context: ctxNoEnable)
        let created = await rules.creates.count
        #expect(saved["enabled"] == false && created == 1)

        for badArgs: [String: JSONValue] in [
            ["name": "EnableMe", "match": [:], "action": ["type": "rewrite_status", "status": 503], "enable": true],
            ["name": "Bad", "match": [:], "conditions": ["rows": []], "action": ["type": "rewrite_status", "status": 503]],
            ["name": "Legacy", "conditions": ["rows": [["field": "host", "op": "hostPattern", "value": "*.test"]]], "action": ["type": "mark", "color": "red"]],
            ["name": "ReadOnly", "match": [:], "action": ["type": "map_local"]],
        ] {
            await #expect(throws: MCPToolError.self) { _ = try await create.call(badArgs, context: ctxNoEnable) }
        }
        await #expect(throws: MCPToolError.self) { _ = try await update.call(["id": .string(rid.uuidString), "match": [:]], context: ctxNoEnable) }

        await rules.configure(update: .invalid([MCPRuleIssue(field: "actions", issue: "contains_non_creatable_action")]))
        do {
            _ = try await update.call(["id": .string(rid.uuidString), "name": "Renamed"], context: ctxNoEnable)
            Issue.record("Expected rule_invalid")
        } catch let e as MCPToolError {
            #expect(e.code == "rule_invalid" && e.message.contains("only be edited in ProxyWoman"))
        }

        for (outcome, code) in [(MCPRuleWriteOutcome.notFound, "not_found"), (.busy, "busy"), (.beingEdited, "rule_being_edited"), (.ruleIsEnabled, "rule_is_enabled"), (.conflict, "conflict")] {
            await rules.configure(update: outcome)
            await #expect(throws: MCPToolError.self) { _ = try await update.call(["id": .string(rid.uuidString), "name": "X"], context: ctxNoEnable) }
            do { _ = try await update.call(["id": .string(rid.uuidString), "name": "X"], context: ctxNoEnable) }
            catch let e as MCPToolError { #expect(e.code == code) }
        }

        await #expect(throws: MCPToolError.self) { _ = try await toggle.call(["id": .string(rid.uuidString), "enabled": true], context: ctxNoEnable) }
        await rules.configure(enable: .saved(id: rid, enabled: false, revision: 5))
        #expect(try await toggle.call(["id": .string(rid.uuidString), "enabled": false], context: ctxNoEnable)["enabled"] == false)
        await rules.configure(enable: .saved(id: rid, enabled: true, revision: 6))
        #expect(try await toggle.call(["id": .string(rid.uuidString), "enabled": true], context: ctxEnable)["enabled"] == true)
        #expect(try await recTool.call(["enabled": false], context: ctxNoEnable)["recording"] == false)
    }
}
