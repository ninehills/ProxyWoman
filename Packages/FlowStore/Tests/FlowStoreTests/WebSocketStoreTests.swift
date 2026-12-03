import Foundation
import Testing
import os
@testable import ProxyWomanCore

func wsStore(_ limits: WebSocketLimits = .init(), maxFlows: Int = 1000) -> FlowStore {
    FlowStore(bodyDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("WS-\(UUID().uuidString)"), maxFlows: maxFlows, webSocketLimits: limits)
}

func wsSession(_ store: FlowStore, handshake: WebSocketHandshake = .init(), content: Bool = true) throws -> WebSocketSessionToken {
    let id = store.begin { makeFlow(id: $0, host: "ws.test", path: "/ws") }
    return try #require(store.beginWebSocket(flowID: id, handshake: handshake, contentAllowed: content))
}

func wsPublish(
    _ store: FlowStore, _ token: WebSocketSessionToken, id: UInt64, bytes: Data = Data(), wire: Data? = nil,
    complete: Bool = true, direction: WebSocketDirection = .clientToServer, edit: (inout WebSocketEventMetadata) -> Void = { _ in }
) throws -> StoreAcceptance {
    let stamp = try #require(store.webSocketCaptureStamp(token: token))
    var meta = WebSocketEventMetadata(id: id, order: .init(ingressSequence: stamp.ingressSequence, offset: 0), direction: direction, kind: .text)
    meta.completedAt = complete ? Date() : nil
    meta.decodedBytes = UInt64(bytes.count)
    meta.wirePayloadBytes = UInt64(wire?.count ?? 0)
    meta.utf8 = .valid
    edit(&meta)
    func makePayload(_ data: Data?, _ kind: WebSocketPayloadKind) throws -> WebSocketOwnedPayload? {
        guard let data else { return nil }
        let acc = try #require(store.makeWebSocketAccumulator(token: token, eventID: id, epoch: stamp.epoch, kind: kind))
        #expect(acc.append(data, expectedEpoch: stamp.epoch))
        return acc.take(kind: kind, complete: meta.completedAt != nil, truncated: meta.integrity == .captureTruncated)
    }
    return store.publishWebSocket(
        .init(metadata: meta, stamp: stamp, application: try makePayload(bytes, .application), wirePayload: try makePayload(wire, .wirePayload)),
        token: token, captureEpoch: stamp.epoch)
}

@Suite struct WebSocketStoreTests {
    @Test func budgetIsolationHandshakeCostsSessionCapAndRelease() throws {
        var limits = WebSocketLimits()
        limits.retainedBytes = 8
        limits.workingBytes = 8
        let budget = WebSocketMemoryBudget(limits: limits)
        if let r1 = budget.reserve(category: .working, bytes: 8) {
            #expect(budget.reserve(category: .working, bytes: 1) == nil && budget.reserve(category: .retained, bytes: 8) != nil)
            r1.release()
        } else { Issue.record("reserve") }
        #expect(budget.usedBytes(category: .working) == 0 && WebSocketMemoryBudget.handshakeCost(headCount: -1, headerFieldCount: 0, scalarStringCount: 0, containerCount: 0, utf8Bytes: 0) == nil && WebSocketMemoryBudget.handshakeCost(headCount: 1, headerFieldCount: 0, scalarStringCount: 0, containerCount: 0, utf8Bytes: .max) == nil)
        var capLimits = WebSocketLimits()
        capLimits.observingSessions = 2
        let store = wsStore(capLimits), t1 = try wsSession(store), t2 = try wsSession(store), t3 = try wsSession(store)
        #expect(store.webSocketSummary(token: t3)?.clientToServer.capture == .metadataOnly)
        #expect(store.takeWebSocketScratchReservation(token: t1) != nil && store.takeWebSocketScratchReservation(token: t1) == nil && store.takeWebSocketScratchReservation(token: t3) == nil)
        let cancelled = OSAllocatedUnfairLock(initialState: 0)
        #expect(store.registerWebSocketCancellation(token: t2) { cancelled.withLock { $0 += 1 } })
        store.releaseWebSocketObservation(token: t2)
        #expect(cancelled.withLock { $0 } == 0 && store.webSocketSummary(token: t2)?.clientToServer.capture == .contentStoppedUntilReconnect)
        store.recordWebSocketState(.closeFrame(direction: .clientToServer, code: nil), token: t1)
        store.recordWebSocketState(.closeFrame(direction: .serverToClient, code: 1000), token: t1)
        store.endWebSocket(token: t1, transport: .init(direction: .clientToServer, at: Date(), monotonic: 1))
        store.endWebSocket(token: t1, transport: .init(direction: .serverToClient, at: Date(), monotonic: 2))
        let sum = try #require(store.webSocketSummary(token: t1))
        #expect(sum.lifecycle == .transportClosed && sum.clientToServer.completedClose && sum.clientToServer.closeCode == nil && sum.serverToClient.closeCode == 1000)
        let fid = store.begin { makeFlow(id: $0) }
        #expect(store.beginWebSocket(flowID: fid, handshake: WebSocketHandshake(diagnostics: [.init(code: String(repeating: "a", count: 129))])) == nil)
        store.clear()
        for cat in WebSocketMemoryCategory.allCases { #expect(store.webSocketBudget.usedBytes(category: cat) == 0) }
    }

    @Test(arguments: [false, true])
    func epochsPauseResumeRevocationAndHandoffRaces(completed: Bool) throws {
        var limits = WebSocketLimits()
        limits.sessionPayloadBytes = 4
        let store = wsStore(limits)
        let token = try wsSession(store)
        let stamp = try #require(store.webSocketCaptureStamp(token: token))
        let acc = try #require(store.makeWebSocketAccumulator(token: token, eventID: 1, epoch: stamp.epoch, kind: .application))
        #expect(acc.append(Data([1, 2, 3, 4]), expectedEpoch: stamp.epoch))
        var meta = WebSocketEventMetadata(id: 1, order: .init(ingressSequence: stamp.ingressSequence, offset: 0), direction: .clientToServer, kind: .text)
        meta.completedAt = completed ? Date() : nil
        #expect(store.publishWebSocket(.init(metadata: meta, stamp: stamp, application: acc.take(kind: .application, complete: completed, truncated: false)), token: token, captureEpoch: stamp.epoch) == .accepted)
        acc.revoke()
        #expect(store.webSocketPayload(token: token, eventID: 1, kind: .application, maxBytes: 4)?.bytes == Data([1, 2, 3, 4]))
        if !completed {
            #expect(try wsPublish(store, token, id: 2, bytes: Data([9, 9, 9, 9])) == .captureBudgetExhausted)
            store.setWebSocketRecording(enabled: false, revision: 1)
            let pausedRow = try #require(store.webSocketPage(token: token, after: nil, limit: 5)?.rows.first)
            #expect(pausedRow.integrity == .partialPaused && pausedRow.completedAt == nil && pausedRow.isCaptureTerminal && store.webSocketBudget.usedBytes(category: .retained) == 0)
            store.setWebSocketRecording(enabled: true, revision: 2)
            #expect(store.webSocketRecordingState().epoch == 2)
        }
        #expect(try wsPublish(store, token, id: 3, bytes: Data([5, 6, 7, 8])) == .accepted)

        let opaque = try wsSession(store, handshake: WebSocketHandshake(assessment: .opaqueExtension))
        store.setWebSocketRecording(enabled: false, revision: 3)
        store.setWebSocketRecording(enabled: true, revision: 4)
        store.recordWebSocketState(.capture(direction: .clientToServer, state: .observing, diagnostic: nil), token: opaque)
        #expect(store.webSocketSummary(token: opaque)?.clientToServer.capture == .opaquePausedUntilReconnect)

        let sRace = try #require(store.webSocketCaptureStamp(token: token)), aRace = try #require(store.makeWebSocketAccumulator(token: token, eventID: 10, epoch: sRace.epoch, kind: .application))
        #expect(aRace.append(Data("hi".utf8), expectedEpoch: sRace.epoch))
        let rMeta = WebSocketEventMetadata(id: 10, order: .init(ingressSequence: sRace.ingressSequence, offset: 0), direction: .clientToServer, kind: .text)
        let res = store.publishWebSocket(.init(metadata: rMeta, stamp: sRace, application: aRace.take(kind: .application, complete: true, truncated: false)), token: token, captureEpoch: sRace.epoch) { stage in
            if stage == .prepared { store.setWebSocketRecording(enabled: false, revision: 5) }
        }
        store.clear()
        #expect(res == .recordingPausedOrEpochChanged && store.webSocketBudget.usedBytes(category: .retained) == 0)
    }

    @Test func evictionComplexityPagingPayloadChunksAndInvalidationStream() async throws {
        var limits = WebSocketLimits()
        limits.sessionEvents = 32
        limits.storeEvents = 40
        limits.pageRows = 3
        let store = wsStore(limits)
        let t1 = try wsSession(store), t2 = try wsSession(store)
        let stream = store.webSocketChanges()
        let firstNote = Task<WebSocketInvalidation?, Never> {
            for await note in stream { return note }
            return nil
        }
        #expect(try wsPublish(store, t1, id: 1, bytes: Data("active".utf8), complete: false) == .accepted)
        for id in UInt64(2)...80 { #expect(try wsPublish(store, t1, id: id, bytes: Data("p\(id)".utf8)) == .accepted) }
        #expect(store.state.withLock { $0.webSockets.evictionExamined } < 600 && store.webSocketPage(token: t1, after: nil, limit: 10)?.rows.first?.id == 1)
        let asc = try #require(store.webSocketPage(token: t1, after: 55, limit: 10))
        let desc = try #require(store.webSocketPage(token: t1, before: 60, limit: 10))
        #expect(asc.rows.map(\.id) == [56, 57, 58] && desc.rows.map(\.id) == [57, 58, 59] && desc.missingBeforeCursor)
        let rev = try #require(desc.rows.last?.revision)
        let chunk = try #require(store.webSocketPayloadChunk(token: t1, eventID: 59, kind: .application, offset: 1, maxBytes: 1, expectedRevision: rev))
        #expect(chunk.bytes == Data("5".utf8) && chunk.totalRetainedBytes == 3)
        #expect(store.webSocketPayloadChunk(token: t1, eventID: 59, kind: .application, offset: 0, maxBytes: 1, expectedRevision: rev + 1) == nil)
        #expect(try wsPublish(store, t2, id: 1, bytes: Data("x".utf8)) == .accepted)
        let note = await firstNote.value
        #expect(note != nil)
        store.clear()
        #expect(store.webSocketPage(token: t1, after: nil, limit: 1) == nil)
    }
}
