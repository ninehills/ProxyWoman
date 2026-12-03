import CertKit
import FlowStore
import Foundation
import NIOCore
import NIOHTTP1
import NIOHTTP2
import NIOPosix
import NIOSSL
import os
@testable import ProxyCore
import RulesEngine
import Testing

@Suite struct TLSAndHTTP2Tests {
    @Test func httpsMITMNonTLSSniffIPLiteralAndHTTP2Multiplexing() async throws {
        let origin = try await TestOrigin.start(tlsHost: "127.0.0.1", alpn: ["h2", "http/1.1"])
        let proxy = try await TestProxy.start(trustRoots: origin.trustRoots)
        defer {
            Task {
                await proxy.stop()
                await origin.stop()
            }
        }

        // HTTPS MITM over HTTP/1.1 to IP literal SAN (127.0.0.1)
        let c1 = try await RawClient.connect(port: proxy.port)
        try await c1.send("CONNECT 127.0.0.1:\(origin.port) HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\n\r\n")
        #expect((try await c1.receive(until: "\r\n\r\n")).contains("200 Connection Established"))
        try await c1.startTLS(trustRoots: proxy.caTrustRoots, serverName: nil)
        try await c1.send("GET /hello HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\n\r\n")
        let r1 = try await c1.readHTTPResponse()
        #expect(r1.status == 200 && r1.body == "hello")
        await c1.close()

        // HTTP/2 downstream + upstream ALPN, multiplexing, trailers, invalid authority, clean NO_ERROR close
        let h2 = try await H2Client.connectThroughProxy(proxyPort: proxy.port, targetHost: "127.0.0.1", targetPort: origin.port, trustRoots: proxy.caTrustRoots)
        #expect(h2.selected == .http2)
        async let a = h2.request(path: "/hello", authority: "127.0.0.1:\(origin.port)")
        async let b = h2.request(path: "/trailers", authority: "127.0.0.1:\(origin.port)")
        async let c = h2.request(method: "POST", path: "/echo", authority: "127.0.0.1:\(origin.port)", body: "h2-body")
        let (ra, rb, rc) = try await (a, b, c)
        #expect(ra.status == 200 && ra.body == "hello")
        #expect(rb.status == 200 && rb.body == "with-trailers" && rb.trailers?.first(name: "x-done") == "yes")
        #expect(rc.status == 200 && rc.body == "h2-body")
        #expect(origin.negotiated.contains(.http2))

        let misdirected = try await h2.request(path: "/hello", authority: "other.example:443")
        #expect(misdirected.status == 421)
        let badPath = try await h2.request(path: "bad-path", authority: "127.0.0.1:\(origin.port)")
        #expect(badPath.status == 400)
        let earlyReset = try await h2.request(method: "POST", path: "/reject-h2", authority: "127.0.0.1:\(origin.port)", body: "big")
        #expect(earlyReset.status == 413 && earlyReset.body == "rejected")
        await h2.stop()

        try await waitUntil("tls flow info") { proxy.store.allFlows().contains { $0.transport.downstreamTLSVersion != nil && $0.upstreamCertificate != nil } }

        // Non-TLS CONNECT raw-relay fallback
        let rawOrigin = try await TestOrigin.start()
        defer { Task { await rawOrigin.stop() } }
        let raw = try await RawClient.connect(port: proxy.port)
        try await raw.send("CONNECT 127.0.0.1:\(rawOrigin.port) HTTP/1.1\r\nHost: 127.0.0.1:\(rawOrigin.port)\r\n\r\n")
        #expect((try await raw.receive(until: "\r\n\r\n")).contains("200 Connection Established"))
        try await raw.send("GET /hello HTTP/1.1\r\nHost: 127.0.0.1:\(rawOrigin.port)\r\n\r\n")
        let plain = try await raw.readHTTPResponse()
        #expect(plain.status == 200 && plain.body == "hello")
        await raw.close()
    }

    @Test func connectRulesDecryptionPolicyPinningAndUpstreamProxy() async throws {
        let origin = try await TestOrigin.start(tlsHost: "127.0.0.1")
        let noDecryptRule = makeRule(name: "nod", rows: [.init(field: .host, op: .equals, value: "127.0.0.1")], actions: [.noDecrypt])
        let proxy = try await TestProxy.start(trustRoots: origin.trustRoots, rules: [noDecryptRule])
        defer {
            Task {
                await proxy.stop()
                await origin.stop()
            }
        }

        // With noDecrypt CONNECT rule, origin's own cert (not proxy CA) is presented
        let c1 = try await RawClient.connect(port: proxy.port)
        try await c1.send("CONNECT 127.0.0.1:\(origin.port) HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\n\r\n")
        #expect((try await c1.receive(until: "\r\n\r\n")).contains("200 Connection Established"))
        try await c1.startTLS(trustRoots: origin.trustRoots!, serverName: nil)
        try await c1.send("GET /hello HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\n\r\n")
        #expect((try await c1.readHTTPResponse()).body == "hello")
        await c1.close()

        // CONNECT close rule
        let closeProxy = try await TestProxy.start(rules: [makeRule(name: "drop", actions: [.closeConnection(.reset)])])
        defer { Task { await closeProxy.stop() } }
        let c2 = try await RawClient.connect(port: closeProxy.port)
        try await c2.send("CONNECT 127.0.0.1:\(origin.port) HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\n\r\n")
        try await c2.waitUntilClosed()
        await c2.close()

        // Upstream CONNECT proxy chaining (proxyA -> proxyB -> plainOrigin)
        let plainOrigin = try await TestOrigin.start()
        let upstreamProxy = try await TestProxy.start()
        var chainedCfg = ProxyConfiguration()
        chainedCfg.port = 0
        var up = UpstreamProxy(host: "127.0.0.1", port: upstreamProxy.port, bypass: [])
        up.alwaysBypassLoopback = false
        chainedCfg.upstreamProxy = up
        let chained = try await TestProxy.start(configuration: chainedCfg)
        defer {
            Task {
                await chained.stop()
                await upstreamProxy.stop()
                await plainOrigin.stop()
            }
        }
        let c3 = try await RawClient.connect(port: chained.port)
        try await c3.send("GET http://127.0.0.1:\(plainOrigin.port)/hello HTTP/1.1\r\nHost: 127.0.0.1:\(plainOrigin.port)\r\n\r\n")
        #expect((try await c3.readHTTPResponse()).body == "hello")
        await c3.close()
        try await waitUntil("upstream tunnel") { upstreamProxy.store.allFlows().contains { $0.method == "CONNECT" } }

        // Stale HTTP/1.1 keep-alive retry (socket 1 drops silently on reused request -> proxy retries on fresh socket 2)
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let flakyOrigin = try await TestOrigin.start { _, _, _ in
            let n = attempts.withLock {
                $0 += 1
                return $0
            }
            if n == 2 { return OriginReply(dropSilently: true) }
            return OriginReply(headers: [("Content-Type", "text/plain")], body: Data("ok-\(n)".utf8))
        }
        let retryProxy = try await TestProxy.start()
        defer {
            Task {
                await retryProxy.stop()
                await flakyOrigin.stop()
            }
        }
        let c4 = try await RawClient.connect(port: retryProxy.port)
        try await c4.send("GET http://127.0.0.1:\(flakyOrigin.port)/1 HTTP/1.1\r\nHost: 127.0.0.1:\(flakyOrigin.port)\r\n\r\n")
        #expect((try await c4.readHTTPResponse()).body == "ok-1")
        try await c4.send("GET http://127.0.0.1:\(flakyOrigin.port)/2 HTTP/1.1\r\nHost: 127.0.0.1:\(flakyOrigin.port)\r\n\r\n")
        #expect((try await c4.readHTTPResponse()).body == "ok-3" && flakyOrigin.connections == 2)
        await c4.close()
    }

    @Test func decryptionPolicyBypassPinningAndEndpointHelpers() throws {
        var dec = DecryptionPolicy(enabled: true, excludedHosts: ["pin.example.com", "*.bank.test"], disabledExcludedHosts: ["pin.example.com"])
        #expect(dec.shouldDecrypt("pin.example.com") && !dec.shouldDecrypt("api.bank.test") && !dec.hasActiveExactExclusion(for: "pin.example.com"))
        let reg = PassthroughRegistry(hosts: ["api.bank.test"])
        #expect(reg.contains("API.BANK.TEST"))
        dec.enableDecryption(for: "api.bank.test", passthrough: reg)
        #expect(dec.shouldDecrypt("api.bank.test") && !reg.contains("api.bank.test"))

        let tracker = PinningFailureTracker(window: 30, capacity: 2)
        #expect(tracker.recordFailure(host: "a.test", evidence: .certificateRejected, now: 1))
        #expect(!tracker.recordFailure(host: "b.test", evidence: .interrupted, now: 10))
        #expect(tracker.recordFailure(host: "b.test", evidence: .interrupted, now: 20))
        #expect(!tracker.recordFailure(host: "c.test", evidence: .unrelated, now: 25))
        #expect(TLSInterception.pinningEvidence(for: NIOSSLError.uncleanShutdown, hasClientHello: true) == .interrupted)
        #expect(TLSInterception.pinningEvidence(for: NIOSSLError.uncleanShutdown, hasClientHello: false) == .unrelated)
        #expect(TLSInterception.certificateFailureReason(NIOSSLExtraError.failedToValidateHostname) != nil)

        let bypass = UpstreamProxy(host: "10.0.0.1", port: 8080, bypass: ["10.0.0.0/8", "<local>", "*.corp.test", "::1"])
        #expect(bypass.shouldBypass("127.0.0.1") && bypass.shouldBypass("localhost") && bypass.shouldBypass("10.2.3.4"))
        #expect(bypass.shouldBypass("intranet") && bypass.shouldBypass("app.corp.test") && !bypass.shouldBypass("example.com"))

        #expect(HTTP2StreamMetadataHandler.sameEndpoint("[::1]:443", "[0:0::1]", defaultPort: 443))
        #expect(!HTTP2StreamMetadataHandler.sameEndpoint("a.com:443", "a.com:8443", defaultPort: 443))
        #expect(!HTTP2StreamMetadataHandler.sameEndpoint("bad/host", "bad/host", defaultPort: 443))
        #expect(isCleanUpstreamStreamClose(NIOHTTP2Errors.streamClosed(streamID: 1, errorCode: .noError)))
        #expect(!isCleanUpstreamStreamClose(NIOHTTP2Errors.streamClosed(streamID: 1, errorCode: .cancel)))
    }
}
