import FlowStore
import Foundation
import Localization
import MCPKit
import MCPWire
import RulesEngine
import Testing
@testable import AppCore

@MainActor @Suite(.productionChinese) struct MCPRulesAdapterTests {
    @Test func createListUpdateEnableAndValidationGuards() async {
        let store = MockRuleStore()
        let editor = RulesEditorModel(client: await store.client(), limits: RulesLimits(), liveBreakpoints: false)
        let adapter = MCPRulesAdapter(editor: editor, globalSwitchOn: { true })

        let createSpec = MCPRuleSpec(
            name: "MarkAPI",
            match: ["host": .string("api.test"), "path_prefix": .string("/v1")],
            action: ["type": .string("mark"), "color": .string("#FFEC1A4D"), "text": .string("api")])
        let created = await adapter.create(createSpec, enable: false)
        guard case .saved(let id, let enabled, _) = created else {
            Issue.record("expected saved, got \(created)")
            return
        }
        #expect(!enabled)
        #expect(await adapter.list(includeDisabled: false).rules.isEmpty)
        #expect(await adapter.list(includeDisabled: true).rules.count == 1)

        let multiSpec = MCPRuleSpec(
            name: "MultiR4",
            match: nil,
            action: nil,
            actions: [
                ["type": .string("modify_url"), "mode": .string("append"), "replacement": .string("?x=1")],
                ["type": .string("edit_headers"), "direction": .string("request"), "operations": .array([.object(["op": .string("set"), "name": .string("X-M"), "value": .string("1")])])],
            ],
            conditions: MCPConditionsSpec(mode: "all", rows: [MCPConditionRowSpec(field: "host", name: nil, op: "equals", value: "b.test", caseSensitive: false)]))
        guard case .saved(let multiID, _, _) = await adapter.create(multiSpec, enable: true) else {
            Issue.record("expected multi-action saved")
            return
        }
        #expect(await adapter.list(includeDisabled: false).rules.count == 1)

        let conflictSpec = MCPRuleSpec(name: "Bad", match: ["host": .string("a.test")], action: ["type": .string("mark")], conditions: MCPConditionsSpec(mode: "all", rows: []))
        if case .invalid(let issues) = await adapter.create(conflictSpec, enable: false) {
            #expect(issues.contains { $0.field == "conditions" && $0.issue == "conflicts_with_match" })
        } else { Issue.record("expected conflict invalid") }

        let badType = MCPRuleSpec(name: "Bad", match: [:], action: ["type": .string("map_local")])
        if case .invalid(let issues) = await adapter.create(badType, enable: false) {
            #expect(issues.contains { $0.field == "action.type" })
        } else { Issue.record("expected map_local refusal") }

        let updated = await adapter.update(id: id, MCPRuleSpec(name: "Renamed", match: nil, action: nil), enable: true, allowEnabledRule: false)
        guard case .saved(_, let nowEnabled, _) = updated else {
            Issue.record("expected update saved")
            return
        }
        #expect(nowEnabled)

        let refusedEnabled = await adapter.update(id: id, MCPRuleSpec(name: "Blocked", match: nil, action: nil), enable: nil, allowEnabledRule: false)
        #expect(refusedEnabled == .ruleIsEnabled)

        let multiRefused = await adapter.update(id: multiID, MCPRuleSpec(name: nil, match: ["host": .string("c.test")], action: nil), enable: nil, allowEnabledRule: true)
        if case .invalid = multiRefused {} else { Issue.record("expected multi-action match refusal") }

        let bp = makeRule(name: "BP", enabled: false, action: .breakpoint(direction: .request, mode: .headers))
        _ = await editor.commitNewRule(bp, inParent: nil)
        if case .invalid(let issues) = await adapter.setEnabled(id: bp.id, true) {
            #expect(issues.contains { $0.issue == "breakpoint_unavailable" })
        } else { Issue.record("expected breakpoint_unavailable") }

        let hideRule = makeRule(name: "Hide", enabled: false, action: .hide)
        _ = await editor.commitNewRule(hideRule, inParent: nil)
        if case .invalid = await adapter.update(id: hideRule.id, MCPRuleSpec(name: nil, match: ["host": .string("x.test")], action: nil), enable: nil, allowEnabledRule: true) {} else {
            Issue.record("expected hide match refusal")
        }

        if case .saved(_, let off, _) = await adapter.setEnabled(id: id, false) { #expect(!off) } else { Issue.record("expected setEnabled false") }
        #expect(await adapter.setEnabled(id: UUID(), true) == .notFound)
    }

    @Test func activityModelConfigSnippetsAndPresentation() async throws {
        let log = MCPAuditLog()
        log.record(MCPAuditEntry(client: "test", tool: "list_rules", arguments: "", outcome: .ok, durationMs: 1))
        let activity = MCPActivityModel(log: log)
        #expect(activity.entries.count == 1)
        let task = Task { await activity.start() }
        await Task.yield()
        log.record(MCPAuditEntry(client: "test", tool: "create_rule", arguments: "", outcome: .denied(.disabled), durationMs: 2))
        try await Task.sleep(for: .milliseconds(20))
        #expect(activity.entries.count == 2)
        activity.clear()
        #expect(activity.entries.isEmpty)
        task.cancel()
        await task.value

        for client in MCPConfigSnippets.Client.allCases {
            let text = MCPConfigSnippets.snippet(for: client, helperPath: "/Applications/Proxy's/proxywoman-mcp", handshakePath: "/tmp/hs.json")
            #expect(text.contains("proxywoman"))
            if client == .claudeCode {
                #expect(text.contains("'\\''") && text.contains("--handshake"))
            } else {
                let obj = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
                #expect((obj?["mcpServers"] as? [String: Any])?["proxywoman"] != nil)
            }
        }
        #expect(MCPConfigSnippets.helperURL(executableURL: URL(fileURLWithPath: "/app/ProxyWoman")).path == "/app/proxywoman-mcp")

        let failures: [MCPSocketServer.StartFailure] = [
            .pathTooLong, .directoryUnsafe, .directoryFailed(1), .bindFailed(2), .tokenFailed, .alreadyRunning, .handshakeFailed(3),
        ]
        for f in failures { #expect(!MCPPresentation.failureText(f, appName: "PW").isEmpty) }
        let outcomes: [MCPCallOutcome] = [.ok, .denied(.disabled), .denied(.permission(tool: "create_rule")), .denied(.enablingNotAllowed), .invalidArguments, .failed(code: "boom")]
        for o in outcomes { #expect(!MCPPresentation.outcomeText(o).isEmpty) }
    }
}
