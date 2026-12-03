import FlowStore
import Foundation
import Testing

@testable import RulesEngine

@Suite struct ExecuteAndLiveMatcherTests {
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    private static func executeSources() throws -> [(path: String, text: String)] {
        var found: [(String, String)] = []
        let dirs = ["Packages/RulesEngine/Sources/RulesEngine/Execute", "Packages/AppCore/Sources/AppCore/Execute"]
        for (idx, rel) in dirs.enumerated() {
            let url = repoRoot.appendingPathComponent(rel)
            if idx == 1, !FileManager.default.fileExists(atPath: url.path) { continue }
            let en = try #require(FileManager.default.enumerator(atPath: url.path), "\(rel) is missing")
            for case let name as String in en where name.hasSuffix(".swift") {
                found.append((rel + "/" + name, try String(contentsOf: url.appendingPathComponent(name), encoding: .utf8)))
            }
        }
        return found
    }

    @Test func executeSourcesRemainOfflineAndHitCounterFree() throws {
        let files = try Self.executeSources()
        #expect(files.contains { $0.path.hasPrefix("Packages/RulesEngine/Sources/RulesEngine/Execute/") && $0.path.hasSuffix("ExecuteEngine.swift") })
        let forbidden = try NSRegularExpression(pattern: "NWConnection|URLSession|NIO|ProxyCore|ProxyServer|UpstreamConnector|Socket")
        let evalCall = try NSRegularExpression(pattern: #"RuleEvaluator\s*\.\s*(connect|request|response|completion)\s*\("#)
        var calls = 0
        for (path, text) in files {
            #expect(forbidden.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) == nil, "\(path) names network type")
            #expect(!text.contains("RuleHitCounter") && !text.contains("recordHit"), "\(path) touches hit counters")
            let ns = text as NSString
            for m in evalCall.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                calls += 1
                var depth = 1
                var idx = text.index(text.startIndex, offsetBy: m.range.upperBound)
                let start = idx
                while idx < text.endIndex, depth > 0 {
                    if text[idx] == "(" { depth += 1 } else if text[idx] == ")" { depth -= 1 }
                    if depth > 0 { idx = text.index(after: idx) }
                }
                #expect(String(text[start..<idx]).contains("hits: nil"), "\(path) missing hits: nil")
            }
        }
        #expect(calls >= 4)
    }

    @Test func executeEngineApplyUndoAndOverlay() async throws {
        let dir = try TestSupport.makeTempDir("exec")
        defer { TestSupport.removeTree(dir) }
        let limits = RulesLimits()
        let assets = ManagedAssetStore(directory: dir, limits: limits, budgets: TestSupport.ampleBudgets(limits: limits))
        let env = ExecuteEnvironment(assets: assets, limits: limits, makeBody: { BodyRef.memory($0) })

        let r1 = TestSupport.makeRule(
            name: "rewrite", order: 0,
            rows: [ConditionRow(field: .host, op: .equals, value: "api.example.com")],
            actions: [
                .init(.editHeaders(direction: .request, operations: [.set(name: "X-Exec", value: "yes")])),
                .init(.rewriteStatus(RewriteStatusAction(status: 201))),
                .init(.rewriteBody(direction: .response, BodyRewriteAction(find: "old", replacement: "new"))),
                .init(.mark(MarkAction(background: "#22AA44"))),
                .init(.comment(CommentAction(mode: .append, text: "exec"))),
                .init(.breakpoint(direction: .request, mode: .headers)),
            ])
        let snap = RuleSnapshot(revision: 1, rules: [r1])
        let scoped = ExecuteRuleSet.snapshot(from: snap, scope: .items([r1.id]))
        #expect(ExecuteRuleSet.ruleCount(in: snap, scope: .allEnabled) == 1 && scoped.rules.count == 1)

        var flow = TestSupport.makeFlow(
            responseHeaders: [HeaderField(name: "Content-Type", value: "text/plain")],
            responseBody: Data("old payload".utf8))
        let result = try await ExecuteEngine.run(flow, snapshot: snap, environment: env)
        #expect(result.skipped == nil && result.notApplicableActions == 1)
        #expect(result.overlay?.response?.status == 201)
        #expect(result.overlay?.request?.headers.values(for: "X-Exec") == ["yes"])

        let runID = UUID()
        ExecuteWriter.apply(result, runID: runID, to: &flow)
        #expect(flow.executeOverlay?.response?.status == 201 && flow.comment == "exec" && flow.ruleMark?.background == "#22AA44")
        #expect(ExecuteWriter.undo(&flow, onlyRun: runID))
        #expect(flow.executeOverlay == nil && flow.comment == nil && flow.ruleMark == nil)

        // In-progress flows are skipped
        let inflight = TestSupport.makeFlow(id: 2, state: .inProgress)
        let skipped = try await ExecuteEngine.run(inflight, snapshot: snap, environment: env)
        #expect(skipped.skipped == ExecuteFlowResult.Skip.inProgress)
    }

    @Test func liveMatcherSyncConcurrentAndSpilledGzipBody() async throws {
        let dir = try TestSupport.makeTempDir("livematch")
        defer { TestSupport.removeTree(dir) }
        let spillURL = dir.appendingPathComponent("body.gz")
        let gz = TestSupport.gzip(Data("prefix-secret-token-suffix".utf8))
        try TestSupport.writeFile(gz, to: spillURL)
        let ref = BodyRef.file(spillURL, size: gz.count)

        var f1 = TestSupport.makeFlow(
            id: 10,
            responseHeaders: [
                HeaderField(name: "Content-Type", value: "text/plain"),
                HeaderField(name: "Content-Encoding", value: "gzip"),
            ])
        f1.responseBody = ref
        f1.messages[.upstreamResponse] = HTTPMessageSnapshot(
            boundary: .upstreamResponse,
            head: .response(status: 200, reason: "OK", headers: f1.responseHeaders),
            body: HTTPBodySlice(ref: ref, offset: 0, count: ref.size),
            bodyState: .complete, observedBytes: UInt64(gz.count), transferState: .finished)
        f1.messages[.downstreamResponse] = HTTPMessageSnapshot(
            boundary: .downstreamResponse,
            head: .response(status: 200, reason: "OK", headers: f1.responseHeaders),
            body: HTTPBodySlice(ref: ref, offset: 0, count: ref.size),
            bodyState: .complete, observedBytes: UInt64(gz.count), transferState: .finished)
        let f2 = TestSupport.makeFlow(id: 11, state: .inProgress, status: nil)

        let group = ConditionGroup(rows: [ConditionRow(field: .responseBody, op: .contains, value: "secret-token")])
        let report = await LiveMatcher.evaluateConcurrent(group, over: [f1, f2])
        #expect(report.matchedIDs == [10] && report.scanned == 2 && report.skippedLargeBodies == 0)
    }
}
