import FlowStore
import Foundation
import NIOCore
import NIOEmbedded
import NIOHTTP1
import os
@testable import ProxyCore
import RulesEngine
import Testing

@Suite struct TrafficToolsAndRecordingTests {
    @Test func allowBlockListsNoCachingAndOfflineCondition() async throws {
        let origin = try await TestOrigin.start { head, _, _ in
            OriginReply(headers: [
                ("Content-Type", "text/plain"), ("Cache-Control", "max-age=3600"), ("ETag", "\"v1\""),
                ("X-Saw-IfNoneMatch", head.headers.first(name: "if-none-match") ?? "none"),
            ], body: Data("ok".utf8))
        }
        var policy = TrafficPolicy()
        policy.noCaching = true
        policy.blockEnabled = true
        policy.blockMode = .show
        policy.blockEntries = [TrafficFilterEntry(matcher: RuleMatcher(path: .exact("/blocked")))]
        let proxy = try await TestProxy.start(traffic: policy)
        defer {
            Task {
                await proxy.stop()
                await origin.stop()
            }
        }

        let client = try await RawClient.connect(port: proxy.port)
        defer { Task { await client.close() } }
        try await client.send("GET http://127.0.0.1:\(origin.port)/hello HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\nIf-None-Match: \"v1\"\r\n\r\n")
        let nc = try await client.readHTTPResponse()
        #expect(nc.status == 200 && nc.head.contains("X-Saw-IfNoneMatch: none") && !nc.head.lowercased().contains("etag:"))

        try await client.send("GET http://127.0.0.1:\(origin.port)/blocked HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\n\r\n")
        let blk = try await client.readHTTPResponse()
        #expect(blk.status == 403)
        try await waitUntil("blocked flow recorded") { proxy.store.allFlows().contains { $0.path == "/blocked" && $0.provenance.tools.blockedByEntry != nil } }

        // Switch policy live to offline condition
        var offline = policy
        offline.conditions.enabled = true
        offline.conditions.global = .preset(.offline)
        _ = proxy.traffic?.publish(offline)
        let c2 = try await RawClient.connect(port: proxy.port)
        try await c2.send("GET http://127.0.0.1:\(origin.port)/hello HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\n\r\n")
        #expect((try await c2.readHTTPResponse()).status == 502)
        await c2.close()
    }

    @Test func connectionPacerThrottlingLatencyOfflineAndAutoReadHold() throws {
        var policy = TrafficPolicy()
        policy.conditions.enabled = true
        policy.conditions.global = .custom(NetworkProfile(downloadKbps: nil, uploadKbps: nil, latencyMs: 50, lossPercent: 0))
        let provider = TrafficPolicyProvider(policy)
        let clockState = OSAllocatedUnfairLock<Duration>(initialState: .zero)
        let pacer = ConnectionPacer(direction: .download, traffic: provider, clock: { clockState.withLock { $0 } }, random: { 1.0 })
        let channel = EmbeddedChannel(handler: pacer)
        pacer.bind(host: "example.com", port: 443)

        try channel.writeInbound(ByteBuffer(string: "hello"))
        #expect(try channel.readInbound(as: ByteBuffer.self) == nil && pacer.queuedBytes == 5)
        clockState.withLock { $0 = .milliseconds(60) }
        channel.embeddedEventLoop.advanceTime(by: .milliseconds(60))
        let delivered = try channel.readInbound(as: ByteBuffer.self)
        #expect(delivered.map { String(buffer: $0) } == "hello" && pacer.queuedBytes == 0)

        // Backpressure autoRead hold
        try channel.writeInbound(ByteBuffer(repeating: 0x41, count: ConnectionPacer.maxQueuedBytes))
        #expect(pacer.holdsAutoRead(true))

        // Live policy switch to offline closes channel on next read
        var off = policy
        off.conditions.global = .preset(.offline)
        _ = provider.publish(off)
        try channel.writeInbound(ByteBuffer(string: "x"))
        #expect(!channel.isActive)
        _ = try? channel.finish()
    }

    @Test func flowRecorderBoundariesProvenanceAndTunnelRecorder() throws {
        let dir = try makeTempDir("recorder")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FlowStore(bodyDirectory: dir, maxFlows: 50)
        let loop = EmbeddedEventLoop()
        defer { try? loop.syncShutdownGracefully() }

        let rec = FlowRecorder(
            store: store, scheme: "https", method: "POST", host: "2001:db8::1", port: 443, path: "/v1",
            requestHeaders: HTTPHeaders([("Host", "[2001:db8::1]")]), client: ClientApp(pid: 42, name: "curl", executablePath: "/usr/bin/curl"),
            eventLoop: loop, transport: .init(downstreamRequest: .http2, downstreamStreamID: 1))
        rec.recordRequestBody(ByteBuffer(string: "req"))
        rec.finishRequest()
        rec.recordUpstreamWrite(.head(HTTPRequestHead(version: .http1_1, method: .POST, uri: "/v1")), version: .http1_1, streamID: nil, succeeded: true)
        rec.recordUpstreamWrite(.body(.byteBuffer(ByteBuffer(string: "req"))), version: .http1_1, streamID: nil, succeeded: true)
        rec.recordUpstreamWrite(.end(nil), version: .http1_1, streamID: nil, succeeded: true)
        rec.recordResponseHead(HTTPResponseHead(version: .http1_1, status: .ok, headers: HTTPHeaders([("Content-Type", "text/plain")])))
        rec.recordResponseBody(ByteBuffer(string: "res"))
        rec.recordDownstreamWrite(.head(HTTPResponseHead(version: .http2, status: .ok)), bodyStream: nil, succeeded: true)
        rec.recordDownstreamWrite(.body(.byteBuffer(ByteBuffer(string: "res"))), bodyStream: rec.responseStream, succeeded: true)
        rec.recordDownstreamWrite(.end(nil), bodyStream: nil, succeeded: true)
        rec.complete()

        let flow = try #require(store.flow(rec.id))
        #expect(flow.host == "[2001:db8::1]" && flow.statusCode == 200 && flow.bytesSent == 3 && flow.bytesReceived == 3)
        #expect(flow.messages[.downstreamRequest]?.bodyState == .complete && flow.messages[.upstreamRequest]?.bodyState == .complete)
        #expect(flow.messages[.upstreamResponse]?.bodyState == .complete && flow.messages[.downstreamResponse]?.bodyState == .complete)

        let tunnel = TunnelRecorder(store: store, host: "example.com", port: 443, client: nil, eventLoop: loop)
        tunnel.addSent(10)
        tunnel.addReceived(20)
        tunnel.close()
        let tFlow = try #require(store.allFlows().first { $0.method == "CONNECT" })
        #expect(tFlow.bytesSent == 10 && tFlow.bytesReceived == 20 && tFlow.completedAt != nil)
    }
}
