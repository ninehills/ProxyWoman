import AppCore
import FlowStore
import Foundation
import RulesEngine
import Testing
@testable import ProxyWoman

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)), .productionChinese) struct ConditionBodyLimitTests {
    private func isolatedRuntime(in base: URL) throws -> AppRuntime {
        let root = base.appendingPathComponent("root", isDirectory: true)
        let home = root.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        return try AppRuntime.resolve(
            arguments: ["/app", IsolatedLaunch.rootArgument, root.path], environment: ["CFFIXED_USER_HOME": home.path],
            bundleIdentifier: "dev.pwapp.mac.t12a-copy", temporaryDirectories: [base], home: home,
            commandRunner: RecordingCommandRunner(), trust: TrustRecorder().operations)
    }

    @Test func startsWithPersistedConditionBodyLimitAndPropagatesUpdates() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("cond-limit-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let runtime = try isolatedRuntime(in: base)
        var saved = Preferences()
        saved.conditionBodyLimitMiB = 8
        runtime.settingsStorage.set(try JSONEncoder().encode(saved), forKey: "preferences")

        let model = AppModel(runtime: runtime)
        defer { model.shutdown() }

        #expect(model.settings.preferences.conditionBodyLimitMiB == 8)
        #expect(model.rulesLimits.conditionBodyBytes == 8 * 1_048_576)
        #expect(model.currentRulesLimits.conditionBodyBytes == 8 * 1_048_576)

        model.setConditionBodyLimitMiB(25)
        #expect(model.settings.preferences.conditionBodyLimitMiB == 25)
        #expect(model.currentRulesLimits.conditionBodyBytes == 25 * 1_048_576)
        let encoded = try #require(runtime.settingsStorage.data(forKey: "preferences"))
        let decoded = try JSONDecoder().decode(Preferences.self, from: encoded)
        #expect(decoded.conditionBodyLimitMiB == 25)

        model.setConditionBodyLimitMiB(999)
        #expect(model.settings.preferences.conditionBodyLimitMiB == 50)
        #expect(model.currentRulesLimits.conditionBodyBytes == 50 * 1_048_576)

        model.setConditionBodyLimitMiB(0)
        #expect(model.settings.preferences.conditionBodyLimitMiB == 1)
        #expect(model.currentRulesLimits.conditionBodyBytes == 1_048_576)
    }

    @Test func executeRunnerReadsLiveConditionBodyLimitAfterSettingsChange() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("cond-exec-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let runtime = try isolatedRuntime(in: base)
        let model = AppModel(runtime: runtime)
        defer { model.shutdown() }

        await model.rulesEditor.load()
        #expect(model.rulesEditor.loadState == .loaded)

        let bodyRule = Rule(
            name: "Body match",
            conditions: ConditionGroup(mode: .all, rows: [ConditionRow(field: .responseBody, op: .contains, value: "magic-needle")]),
            actions: [RuleAction(.comment(CommentAction(mode: .set, text: "hit")))])
        let committed = await model.rulesEditor.commitNewRule(bodyRule, inParent: nil)
        #expect(committed)

        let fileURL = base.appendingPathComponent("response-2mib.txt")
        let suffix = Data("magic-needle".utf8)
        var payload = Data(repeating: UInt8(ascii: "a"), count: 2 * 1_048_576 - suffix.count)
        payload.append(suffix)
        try payload.write(to: fileURL)

        let flowID = model.store.begin { id in
            var flow = Flow(id: id, startedAt: .now, scheme: "https", method: "GET", host: "a.test", port: 443, path: "/big")
            flow.state = .completed
            flow.statusCode = 200
            flow.completedAt = .now
            flow.responseHeaders = [HeaderField(name: "Content-Type", value: "text/plain")]
            flow.responseBody = .file(fileURL, size: payload.count)
            let target = HTTPMessageTarget(scheme: "https", host: "a.test", port: 443, method: "GET", pathAndQuery: "/big")
            flow.messages[.downstreamRequest] = HTTPMessageSnapshot(
                boundary: .downstreamRequest, head: .request(target, headers: []), body: nil,
                bodyState: .complete, observedBytes: 0, transferState: .finished)
            flow.messages[.upstreamResponse] = HTTPMessageSnapshot(
                boundary: .upstreamResponse,
                head: .response(status: 200, reason: nil, headers: [HeaderField(name: "Content-Type", value: "text/plain")]),
                body: HTTPBodySlice(ref: .file(fileURL, size: payload.count), offset: 0, count: payload.count),
                bodyState: .complete, observedBytes: UInt64(payload.count), transferState: .finished)
            return flow
        }

        let request = ExecuteRequest(rules: .allEnabled, selectedIDs: [flowID], filteredIDs: [flowID])

        // 1 MiB cap skips the 2 MiB body.
        model.setConditionBodyLimitMiB(1)
        let firstRun = try #require(model.executeRunner.runNow(request, scope: .selected))
        await firstRun.value
        #expect(model.store.flow(flowID)?.comment == nil)

        // Raising the cap to 8 MiB allows the next Execute run to match without restarting.
        model.setConditionBodyLimitMiB(8)
        let secondRun = try #require(model.executeRunner.runNow(request, scope: .selected))
        await secondRun.value
        #expect(model.store.flow(flowID)?.comment == "hit")
    }
}
