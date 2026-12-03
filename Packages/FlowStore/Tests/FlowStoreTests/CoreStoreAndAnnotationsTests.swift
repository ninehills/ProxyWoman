import Foundation
import Testing
import os
@testable import ProxyWomanCore

struct TestEnv {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("FS-\(UUID().uuidString)", isDirectory: true)
    let store: FlowStore
    init(maxFlows: Int = 100_000, maxSpilled: Int = 2 * 1024 * 1024 * 1024, maxCaptured: Int = BodyCapture.defaultMaxCapturedBytes,
         maxResident: Int = FlowStore.defaultMaxResidentBodyBytes, maxActive: Int = FlowStore.defaultMaxActiveBodyBytes) {
        store = FlowStore(bodyDirectory: dir, batchInterval: .milliseconds(25), maxFlows: maxFlows, maxSpilledBytes: maxSpilled,
                          maxCapturedBodyBytes: maxCaptured, maxResidentBodyBytes: maxResident, maxActiveBodyBytes: maxActive)
    }
    func cleanUp() { try? FileManager.default.removeItem(at: dir) }
}

func makeFlow(
    id: Int = 1, scheme: String = "https", method: String = "GET", host: String = "a.test",
    port: Int = 443, path: String = "/x", headers: [HeaderField] = [], status: Int? = 200,
    state: FlowState = .completed, reqBody: BodyRef? = nil, respBody: BodyRef? = nil, hidden: Bool = false
) -> Flow {
    var f = Flow(id: id, scheme: scheme, method: method, host: host, port: port, path: path, requestHeaders: headers)
    f.statusCode = status
    f.state = state
    f.requestBody = reqBody
    f.responseBody = respBody
    f.isHidden = hidden
    return f
}

final class BatchRecorder: Sendable {
    private let lock = OSAllocatedUnfairLock<[FlowChange]>(initialState: [])
    private let task: Task<Void, Never>
    init(_ stream: AsyncStream<FlowChange>) {
        let lock = self.lock
        task = Task { for await c in stream { lock.withLock { $0.append(c) } } }
    }
    var received: [FlowChange] { lock.withLock { $0 } }
    func wait(until check: @Sendable ([FlowChange]) -> Bool) async -> Bool {
        let end = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < end {
            if check(received) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return check(received)
    }
    func stop() { task.cancel() }
}

@Suite struct CoreStoreAndAnnotationsTests {
    @Test func lifecycleBatchingResyncClearAndConcurrency() async throws {
        let env = TestEnv()
        defer { env.cleanUp() }
        let id1 = env.store.begin { makeFlow(id: $0, host: "one.test", path: "/a") }, id2 = env.store.begin { makeFlow(id: $0, scheme: "http", method: "CONNECT", host: "two.test", port: 8443, path: "") }
        #expect(id1 == 1 && id2 == 2 && env.store.flowCount == 2 && env.store.update(id1) { $0.statusCode = 204 } && !env.store.update(999) { $0.statusCode = 500 })
        #expect(env.store.flow(id1)?.url == "https://one.test/a" && env.store.flow(id2)?.url == "two.test:8443")
        var timed = makeFlow(id: 1)
        timed.completedAt = timed.startedAt.addingTimeInterval(1.5)
        #expect(timed.duration == 1.5 && [HeaderField(name: "X-Key", value: "v")].value(for: "x-key") == "v")
        let rec1 = BatchRecorder(env.store.changes())
        #expect(await rec1.wait { $0.flatMap(\.upserted).map(\.id) == [1, 2] })
        let rec2 = BatchRecorder(env.store.changes())
        #expect(await rec2.wait { $0.flatMap(\.upserted).map(\.id) == [1, 2] })
        rec1.stop()
        let removedFlag = OSAllocatedUnfairLock(initialState: 0)
        #expect(env.store.registerFlowRemoval(flowID: id1) { removedFlag.withLock { $0 += 1 } } && !env.store.registerFlowRemoval(flowID: 999) {})
        let borrowed = env.dir.appendingPathComponent("ext.bin")
        try FileManager.default.createDirectory(at: env.dir, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: borrowed)
        env.store.update(id1) { $0.responseBody = .file(borrowed, size: 4) }
        env.store.clear()
        #expect(env.store.flowCount == 0 && removedFlag.withLock { $0 } == 1 && FileManager.default.fileExists(atPath: borrowed.path))
        let id3 = env.store.begin { makeFlow(id: $0) }
        #expect(await rec2.wait { $0.contains { $0.cleared && $0.upserted.map(\.id).contains(id3) } })
        rec2.stop()
        await withTaskGroup(of: Void.self) { g in
            for i in 0..<24 { g.addTask { _ = env.store.begin { makeFlow(id: $0, path: "/\(i)") } } }
        }
        let ids = env.store.allFlows().map(\.id)
        #expect(ids == ids.sorted() && ids.count == 25)
    }

    @Test func limitsEvictByCountSpilledResidentAndActiveBudget() async throws {
        let env = TestEnv(maxFlows: 2, maxSpilled: 10, maxResident: 8, maxActive: 4)
        defer { env.cleanUp() }
        let rec = BatchRecorder(env.store.changes())
        defer { rec.stop() }
        for _ in 0..<3 { _ = env.store.begin { makeFlow(id: $0) } }
        let evictedReached = await rec.wait { $0.flatMap(\.removed).contains(1) }
        #expect(env.store.allFlows().map(\.id) == [2, 3] && evictedReached)
        let r1 = env.store.begin { makeFlow(id: $0, reqBody: .memory(Data(repeating: 1, count: 6))) }
        let r2 = env.store.begin { makeFlow(id: $0, respBody: .memory(Data(repeating: 2, count: 6))) }
        #expect(env.store.flow(r1) == nil && env.store.flow(r2) != nil)
        let late = env.store.makeBodyCapture()
        late.append(Data(repeating: 9, count: 8))
        let lateRef = try #require(late.finish().body)
        let lateURL: URL? = if case .managed(let h) = lateRef { env.store.bodies.fileURL(for: h) } else { nil }
        #expect(lateURL != nil && !env.store.update(r1) { $0.requestBody = lateRef })
        if let lateURL { #expect(!FileManager.default.fileExists(atPath: lateURL.path)) }
    }

    @Test func deferredPublicationHiddenRecentAndChangeStamp() async throws {
        let env = TestEnv()
        defer { env.cleanUp() }
        let rec = BatchRecorder(env.store.changes())
        defer { rec.stop() }
        let s0 = env.store.changeStamp
        let held = env.store.begin(deferringPublication: true) { makeFlow(id: $0, state: .inProgress) }
        #expect(env.store.flow(held) != nil && env.store.changeStamp != s0)
        try? await Task.sleep(for: .milliseconds(60))
        #expect(rec.received.isEmpty)
        env.store.publish(held)
        #expect(await rec.wait { $0.flatMap(\.upserted).map(\.id) == [held] })
        let h2 = env.store.begin(deferringPublication: true) { makeFlow(id: $0, state: .inProgress) }
        env.store.update(h2) { $0.state = .completed }
        #expect(await rec.wait { $0.flatMap(\.upserted).map(\.id).contains(h2) })
        let hid = env.store.begin { makeFlow(id: $0, hidden: true) }
        #expect(env.store.visibleFlowCount == 2 && env.store.visibleFlow(hid) == nil && env.store.visibleFlowIDs() == [held, h2])
        #expect(env.store.recentFlows(limit: 2).map(\.id) == [held, h2] && env.store.recentFlows(limit: 2, includeHidden: true).map(\.id) == [h2, hid] && env.store.recentFlows(limit: 0).isEmpty)
        env.store.setManualMark(FlowMark(background: "112233", source: .rule(id: UUID(), name: "r")), for: held)
        env.store.setComment("  hi  ", for: held)
        #expect(env.store.flow(held)?.manualMark?.source == .manual && env.store.flow(held)?.comment == "  hi  ")
        env.store.setComment("   ", for: held)
        let beforeWS = env.store.changeStamp
        let tok = try #require(env.store.beginWebSocket(flowID: held, handshake: WebSocketHandshake()))
        #expect(env.store.flow(held)?.comment == nil && env.store.changeStamp.webSocketLifecycle != beforeWS.webSocketLifecycle && env.store.openWebSocketFlowIDs() == [held])
        env.store.endWebSocket(token: tok, transport: .init(direction: .clientToServer, at: Date(), monotonic: 1))
        env.store.endWebSocket(token: tok, transport: .init(direction: .serverToClient, at: Date(), monotonic: 2))
        #expect(env.store.openWebSocketFlowIDs().isEmpty)
    }

    @Test func marksProvenanceAndExecuteOverlay() throws {
        #expect(FlowMark.normalizedHex("aabbcc") == "#AABBCC" && FlowMark.normalizedHex("#11223344") == "#11223344" && FlowMark(background: "bad", source: .manual) == nil)
        let mark = try #require(FlowMark(background: "#123456", foreground: "#ffffff", text: String(repeating: "é", count: 200), source: .manual))
        #expect((mark.text?.utf8.count ?? 0) <= FlowMark.maxTextBytes && FlowMark.reset(mark, background: false, foreground: true)?.foreground == nil && FlowMark.reset(mark, background: true, foreground: false) == nil)
        #expect(Flow.limitedComment(String(repeating: "漢", count: 2000))!.utf8.count <= Flow.maxCommentBytes)
        let outcome = RuleOutcome(ruleID: UUID(), code: .applied, actionIndex: 2)
        #expect(try JSONDecoder().decode(RuleOutcome.self, from: try JSONEncoder().encode(outcome)) == outcome)
        #expect(try JSONDecoder().decode(RuleOutcome.self, from: Data("{\"ruleID\":\"\(outcome.ruleID.uuidString)\",\"code\":\"applied\"}".utf8)).actionIndex == nil)
        let merged = TrafficToolsProvenance(noCaching: true, networkCondition: "3G").merging(.init(networkCondition: "LTE", repeatRun: .init(runID: UUID(), index: 1, total: 3)))
        #expect(merged.noCaching && merged.networkCondition == "LTE" && FlowProvenance(tools: merged).isRepeat)

        let env = TestEnv(maxResident: 16), other = TestEnv()
        defer {
            env.cleanUp()
            other.cleanUp()
        }
        let ownBody = env.store.makeManagedBody(Data(repeating: 7, count: 10)), foreignBody = other.store.makeManagedBody(Data(repeating: 8, count: 4))
        let target = HTTPMessageTarget(scheme: "https", host: "new.test", port: 443, method: "POST", pathAndQuery: "/ov")
        let reqSnap = HTTPMessageSnapshot(boundary: .downstreamRequest, head: .request(target, headers: [HeaderField(name: "X", value: "1")]), body: HTTPBodySlice(ref: ownBody, offset: 0, count: 10), bodyState: .complete)
        let respSnap = HTTPMessageSnapshot(boundary: .downstreamResponse, head: .response(status: 202, reason: "Acc", headers: []), body: HTTPBodySlice(ref: foreignBody, offset: 0, count: 4), bodyState: .complete)
        let fid = env.store.begin { id in
            var f = makeFlow(id: id)
            f.messages[.downstreamRequest] = reqSnap
            f.executeOverlay = ExecuteOverlay(request: reqSnap, response: respSnap)
            return f
        }
        let stored = try #require(env.store.flow(fid))
        let projected = stored.viewingExecuteOverlay()
        #expect(stored.executeOverlay?.response?.body == nil && stored.executeOverlay?.response?.bodyState == .unavailable)
        #expect(projected.host == "new.test" && projected.method == "POST" && projected.statusCode == 202 && env.store.bodyOwnershipSnapshot().retainedMemoryBytes == 10)
        env.store.clear()
        #expect(env.store.bodyOwnershipSnapshot() == .init())
    }
}
