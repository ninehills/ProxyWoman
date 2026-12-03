import Foundation
import Testing
import os
@testable import ProxyWomanCore

private enum ExportFault: Error, Sendable, Hashable { case write, truncate, seek, close }

private final class ExportTestSink: WebSocketExportSink, Sendable {
    let file: WebSocketFileSink
    let stats = OSAllocatedUnfairLock(initialState: (writes: 0, maxWrite: 0, closes: 0))
    let failOn: Set<ExportFault>
    let failWrite: Int
    let onWrite: (@Sendable (Int, Int) -> Void)?
    init(_ url: URL, failOn: Set<ExportFault> = [], failWrite: Int = 2, onWrite: (@Sendable (Int, Int) -> Void)? = nil) throws {
        self.file = try WebSocketFileSink(url: url)
        self.failOn = failOn
        self.failWrite = failWrite
        self.onWrite = onWrite
    }
    func write(_ bytes: Data) throws {
        let idx = stats.withLock { s -> Int in
            s.writes += 1
            s.maxWrite = max(s.maxWrite, bytes.count)
            return s.writes
        }
        onWrite?(idx, bytes.count)
        if failOn.contains(.write) && idx == failWrite {
            try file.write(Data(bytes.prefix(5)))
            throw ExportFault.write
        }
        try file.write(bytes)
    }
    func truncate(at offset: UInt64) throws { try check(.truncate) { try file.truncate(at: offset) } }
    func seek(to offset: UInt64) throws { try check(.seek) { try file.seek(to: offset) } }
    func close() throws {
        stats.withLock { $0.closes += 1 }
        try file.close()
        if failOn.contains(.close) { throw ExportFault.close }
    }
    private func check(_ f: ExportFault, _ op: () throws -> Void) throws {
        if failOn.contains(f) { throw f }
        try op()
    }
}

private func tempExportURL() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("ws-exp-\(UUID().uuidString).jsonl") }
private func parsedJSONL(_ url: URL) throws -> [[String: Any]] {
    try Data(contentsOf: url).split(separator: 10).map { try #require(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]) }
}

@Suite(.serialized) struct WebSocketExportTests {
    @Test func schemaCutoffOmissionsLargeManifestConsumerCapAndOrdinalLatch() async throws {
        let store = wsStore()
        let big = WebSocketHandshake(requestHeaders: [.init(name: "X-Dup", value: String(repeating: "😀", count: 10_000)), .init(name: "X-Dup", value: "2")], requestURI: "")
        let token = try wsSession(store, handshake: big)
        #expect(try wsPublish(store, token, id: 1) == .accepted)
        for i in UInt64(2)...70 where i % 2 == 0 { #expect(try wsPublish(store, token, id: i, complete: false) == .accepted) }
        #expect(try wsPublish(store, token, id: 100) == .accepted)
        let url = tempExportURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = try ExportTestSink(url), sawChunk = OSAllocatedUnfairLock(initialState: false)
        let res = try await WebSocketJSONLExporter.export(store: store, token: token, sink: sink) { stage in
            if case .written(let n) = stage, n == 32_768 { sawChunk.withLock { $0 = true } }
        }
        #expect(res.status == .partial && res.exported == 2 && res.omittedAtCutoff == 35 && res.missing == 0 && !res.rangesComplete && res.evidence.count <= 32 && sawChunk.withLock { $0 } && sink.stats.withLock { $0.maxWrite <= 32_768 })
        let lines = try parsedJSONL(url)
        #expect(lines.count == 4 && (lines[0]["handshake"] as? [String: Any])?["requestURI"] as? String == "" && (lines[1]["application"] as? [String: Any])?["data"] as? String == "" && (lines[1]["wirePayload"] as? [String: Any])?["unavailableReason"] as? String == "notCaptured")

        var cores: [WebSocketExportCore] = []
        for _ in 0..<8 { cores.append(try store.beginWebSocketExport(token: token).core) }
        #expect(throws: WebSocketExportFailure.self) { _ = try store.beginWebSocketExport(token: token) }
        store.clear()
        let fresh = try wsSession(store, content: false)
        #expect(throws: WebSocketExportFailure.self) { _ = try store.beginWebSocketExport(token: fresh) }
        store.finishWebSocketExport(cores.removeLast())
        store.finishWebSocketExport(try store.beginWebSocketExport(token: fresh).core)
        for c in cores { store.finishWebSocketExport(c) }
        store.state.withLock { $0.webSockets.revision = .max - 1 }
        _ = try wsSession(store, content: false)
        #expect(throws: WebSocketExportFailure.self) { _ = try store.beginWebSocketExport(token: fresh) }
    }

    @Test(arguments: [1, 2, 3, 7, 262_144])
    func base64StreamingAcrossChunkBoundaries(chunk: Int) async throws {
        var limits = WebSocketLimits()
        limits.readerPayloadBytes = chunk
        let store = wsStore(limits), token = try wsSession(store)
        let app = Data((0..<1003).map { UInt8($0 % 256) }), wire = Data([255, 0, 1, 7, 19])
        #expect(try wsPublish(store, token, id: 1, bytes: app, wire: wire) { row in
            row.kind = .binary
            row.compressed = true
        } == .accepted)
        let url = tempExportURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = try ExportTestSink(url), maxRead = OSAllocatedUnfairLock(initialState: 0)
        let res = try await WebSocketJSONLExporter.export(store: store, token: token, sink: sink) { stage in
            if case .read(let n) = stage { maxRead.withLock { $0 = max($0, n) } }
        }
        #expect(res.status == .complete && res.exported == 1 && maxRead.withLock { $0 } <= chunk && sink.stats.withLock { $0.maxWrite <= 32_768 })
        let row = try #require(try parsedJSONL(url).first { $0["type"] as? String == "event" })
        let a64 = try #require((row["application"] as? [String: Any])?["data"] as? String), w64 = try #require((row["wirePayload"] as? [String: Any])?["data"] as? String)
        #expect(Data(base64Encoded: a64) == app && Data(base64Encoded: w64) == wire && row["text"] == nil)
    }

    @Test(arguments: ["valid", "large", "truncated", "invalid", "opaque", "abandoned", "lowerBound", "malformed"])
    func optionalTextCompletenessMatrix(mode: String) async throws {
        let store = wsStore(), token = try wsSession(store)
        var bytes = Data(String(repeating: "a", count: mode == "large" ? 262_145 : 64).utf8)
        if mode == "malformed" { bytes[0] = 0xFF }
        #expect(try wsPublish(store, token, id: 1, bytes: bytes, complete: mode != "abandoned") { row in
            if mode == "truncated" { row.integrity = .captureTruncated }
            if mode == "invalid" { row.utf8 = .invalid }
            if mode == "opaque" { row.integrity = .opaque }
            if mode == "abandoned" { row.captureAbandoned = true }
            if mode == "lowerBound" { row.lowerBound = true }
        } == .accepted)
        let url = tempExportURL()
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try await WebSocketJSONLExporter.export(store: store, token: token, to: url)
        let row = try #require(try parsedJSONL(url).first { $0["type"] as? String == "event" })
        #expect((row["text"] != nil) == (mode == "valid"))
    }

    @Test(arguments: ["manifest", "metadata", "application", "newline", "end"])
    func clearAndCancellationRollbackWriteScalarEnd(stageName: String) async throws {
        for isCancel in [false, true] {
            let store = wsStore(), token = try wsSession(store)
            #expect(try wsPublish(store, token, id: 1, bytes: Data("hello".utf8)) == .accepted)
            let url = tempExportURL()
            defer { try? FileManager.default.removeItem(at: url) }
            let fired = OSAllocatedUnfairLock(initialState: false), sink = try ExportTestSink(url)
            let res = try await Task<WebSocketExportResult, any Error> {
                try await WebSocketJSONLExporter.export(store: store, token: token, sink: sink) { st in
                    guard "\(st)" == stageName else { return }
                    if fired.withLock({ v -> Bool in
                        defer { v = true }
                        return !v
                    }) { if isCancel { withUnsafeCurrentTask { $0?.cancel() } } else { store.clear() } }
                }
            }.value
            let end = try #require(try parsedJSONL(url).last)
            #expect(res.status == .cancelled && res.trailerWritten && end["rangesUnavailable"] as? Bool == true && end["reason"] as? String == (isCancel ? "cancelled" : "tokenInvalidated"))
        }
    }

    @Test func ioFaultsBarrierAndRawPayloadExporter() async throws {
        let store = wsStore(), token = try wsSession(store), payload = Data((0..<40_000).map { UInt8($0 % 251) })
        #expect(try wsPublish(store, token, id: 1, bytes: payload) == .accepted)
        let row = try #require(store.webSocketPage(token: token, after: nil, limit: 1)?.rows.first), url = tempExportURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let saveSink = try ExportTestSink(url)
        let saved = try await WebSocketPayloadExporter.save(store: store, token: token, eventID: 1, kind: .application, expectedRevision: row.revision, sink: saveSink)
        let savedBytes = try Data(contentsOf: url)
        #expect(saved.complete && !saved.truncated && saved.retainedBytes == payload.count && saveSink.stats.withLock { $0.maxWrite <= 32_768 } && savedBytes == payload)
        func expectIO(_ op: () async throws -> Void) async {
            do {
                try await op()
                Issue.record("Expected IO failure")
            } catch let e as WebSocketExportFailure { #expect(e.reason == .io) } catch { Issue.record("Wrong error \(error)") }
        }
        for faults in [Set([ExportFault.write]), [.write, .truncate], [.write, .seek], [.close]] {
            let fURL = tempExportURL()
            defer { try? FileManager.default.removeItem(at: fURL) }
            await expectIO { _ = try await WebSocketPayloadExporter.save(store: store, token: token, eventID: 1, kind: .application, expectedRevision: row.revision, sink: try ExportTestSink(fURL, failOn: faults)) }
            await expectIO { _ = try await WebSocketJSONLExporter.export(store: store, token: token, sink: try ExportTestSink(fURL, failOn: faults)) }
        }
        let rURL = tempExportURL(), entered = OSAllocatedUnfairLock(initialState: false), release = DispatchSemaphore(value: 0), removalFired = OSAllocatedUnfairLock(initialState: false)
        defer { try? FileManager.default.removeItem(at: rURL) }
        let blockingSink = try ExportTestSink(rURL) { idx, _ in
            guard idx == 1 else { return }
            entered.withLock { $0 = true }
            release.wait()
        }
        let expTask = Task.detached { try await WebSocketPayloadExporter.save(store: store, token: token, eventID: 1, kind: .application, expectedRevision: row.revision, sink: blockingSink) }
        func waitFlag(_ flag: OSAllocatedUnfairLock<Bool>) async -> Bool {
            let end = ContinuousClock.now + .seconds(2)
            while !flag.withLock({ $0 }) && ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(5)) }
            return flag.withLock { $0 }
        }
        #expect(await waitFlag(entered) && store.registerFlowRemoval(flowID: token.flowID) { removalFired.withLock { $0 = true } })
        let clearTask = Task.detached { store.clear() }
        #expect(await waitFlag(removalFired))
        release.signal()
        await clearTask.value
        do {
            _ = try await expTask.value
            Issue.record("Expected tokenInvalidated")
        } catch let e as WebSocketExportFailure { #expect(try e.reason == .tokenInvalidated && Data(contentsOf: rURL).isEmpty) }
    }
}
