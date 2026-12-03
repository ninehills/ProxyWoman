import CertKit
import FlowStore
import Foundation
import NIOCore
import NIOEmbedded
import NIOHTTP1
import NIOPosix
@testable import ProxyCore
import Testing

@Suite struct HTTPProxyAndTransportTests {
    @Test func http1ForwardKeepAliveChunkedTrailersPipeliningAndLocalEndpoints() async throws {
        let origin = try await TestOrigin.start()
        let proxy = try await TestProxy.start()
        defer {
            Task {
                await proxy.stop()
                await origin.stop()
            }
        }
        let client = try await RawClient.connect(port: proxy.port)
        defer { Task { await client.close() } }

        try await client.send("GET http://127.0.0.1:\(origin.port)/hello HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\n\r\n")
        let r1 = try await client.readHTTPResponse()
        #expect(r1.status == 200 && r1.body == "hello")

        try await client.send("POST http://127.0.0.1:\(origin.port)/echo HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\nTransfer-Encoding: chunked\r\nTrailer: X-Req\r\n\r\n5\r\nhello\r\n0\r\nX-Req: ok\r\n\r\n")
        let r2 = try await client.readHTTPResponse()
        #expect(r2.status == 200 && r2.body == "hello" && origin.connections == 1)
        #expect(origin.requests.last?.trailers?.first(name: "x-req") == "ok")

        try await client.send("GET http://127.0.0.1:\(origin.port)/trailers HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\n\r\n")
        let r3 = try await client.readHTTPResponse()
        #expect(r3.status == 200 && r3.body == "with-trailers")

        try await client.send("GET http://127.0.0.1:\(origin.port)/a HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\n\r\nGET http://127.0.0.1:\(origin.port)/b HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\n\r\n")
        let p1 = try await client.readHTTPResponse(), p2 = try await client.readHTTPResponse()
        #expect(p1.body == "ok:/a" && p2.body == "ok:/b")

        try await client.send("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
        let statusPage = try await client.readHTTPResponse()
        #expect(statusPage.status == 200 && !statusPage.body.isEmpty)

        try await client.send("GET http://proxywoman.cert/ HTTP/1.1\r\nHost: proxywoman.cert\r\n\r\n")
        let certResp = try await client.readHTTPResponse()
        #expect(certResp.status == 200 && certResp.body.contains("BEGIN CERTIFICATE"))

        try await client.send("GET /cert HTTP/1.1\r\nHost: localhost\r\n\r\n")
        let certPathResp = try await client.readHTTPResponse()
        #expect(certPathResp.status == 200 && certPathResp.body == proxy.ca.rootCertificatePEM)

        try await client.send("GET ftp://example.com/a HTTP/1.1\r\nHost: example.com\r\nConnection: close\r\n\r\n")
        let badResp = try await client.readHTTPResponse()
        #expect(badResp.status == 400)
        try await client.waitUntilClosed()

        let totals = proxy.server.trafficTotals()
        #expect(totals.bytesUp > 0 && totals.bytesDown > 0)
        try await waitUntil("flows recorded") { proxy.store.allFlows().count >= 5 }

        proxy.server.updateConfiguration { $0.recordingEnabled = false }
        let beforePause = proxy.store.allFlows().count
        let c2 = try await RawClient.connect(port: proxy.port)
        try await c2.send("GET http://127.0.0.1:\(origin.port)/hello HTTP/1.0\r\nHost: 127.0.0.1:\(origin.port)\r\n\r\n")
        let r10 = try await c2.readHTTPResponse()
        #expect(r10.status == 200 && r10.body == "hello")
        await c2.close()
        #expect(proxy.store.allFlows().count == beforePause)
        proxy.server.updateConfiguration { $0.recordingEnabled = true }
    }

    @Test func early413AndExpect100ContinueAndPortFallback() async throws {
        let origin = try await TestOrigin.start()
        let proxy = try await TestProxy.start()
        defer {
            Task {
                await proxy.stop()
                await origin.stop()
            }
        }

        let c1 = try await RawClient.connect(port: proxy.port)
        try await c1.send("POST http://127.0.0.1:\(origin.port)/echo HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\nExpect: 100-continue\r\nContent-Length: 4\r\n\r\n")
        let interim = try await c1.receive(until: "\r\n\r\n")
        #expect(interim.contains("100 Continue"))
        try await c1.send("ping")
        let contResp = try await c1.readHTTPResponse()
        #expect(contResp.status == 200 && contResp.body == "ping")
        await c1.close()

        let c2 = try await RawClient.connect(port: proxy.port)
        try await c2.send("POST http://127.0.0.1:\(origin.port)/early413 HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\nContent-Length: 10000\r\n\r\npartial")
        let early = try await c2.readHTTPResponse()
        #expect(early.status == 413 && early.body == "too large")
        await c2.close()

        var occupied = ProxyConfiguration()
        occupied.port = proxy.port
        occupied.portFallbackCount = 32
        let fallbackProxy = try await TestProxy.start(configuration: occupied)
        #expect(fallbackProxy.port > proxy.port && fallbackProxy.port <= proxy.port + 32)
        await fallbackProxy.stop()

        var exhausted = ProxyConfiguration()
        exhausted.port = proxy.port
        exhausted.portFallbackCount = 0
        await #expect(throws: ProxyServerError.portUnavailable) {
            _ = try await TestProxy.start(configuration: exhausted)
        }
    }

    @Test func translationFramerReplayTargetAndProcessLookup() async throws {
        #expect(RequestTarget(absoluteForm: "http://user:pass@example.com:8080/a?b=1#frag") == RequestTarget(host: "example.com", port: 8080, originForm: "/a?b=1", defaultPort: 80))
        #expect(RequestTarget(authorityForm: "[::1]:443")?.authority == "[::1]:443")
        #expect(RequestTarget(authorityForm: "example.com") == nil)
        #expect(RequestTarget(absoluteForm: "https://example.com/") == nil)

        var req = HTTPRequestHead(version: .http1_1, method: .POST, uri: "/up", headers: HTTPHeaders([
            ("Host", "example.com"), ("Connection", "keep-alive, x-hop"), ("X-Hop", "drop"),
            ("Cookie", "a=1"), ("Cookie", "b=2"), ("Transfer-Encoding", "gzip, chunked"),
        ]))
        let h1 = try HTTPMessageTranslation.request(req, target: .init(host: "example.com", port: 80, originForm: "/up", defaultPort: 80), source: .http1_1, destination: .http1_1, endStream: false)
        #expect(h1.headers["x-hop"].isEmpty && h1.headers["cookie"] == ["a=1; b=2"] && h1.headers["transfer-encoding"] == ["gzip, chunked"])
        #expect(throws: HTTPTranslationError.unsupportedTransferCoding) {
            _ = try HTTPMessageTranslation.request(req, target: .init(host: "example.com", port: 80, originForm: "/up", defaultPort: 80), source: .http1_1, destination: .http2, endStream: false)
        }

        req.headers = HTTPHeaders([("Host", "example.com"), ("TE", "trailers")])
        let h2 = try HTTPMessageTranslation.request(req, target: .init(host: "example.com", port: 443, originForm: "/up", defaultPort: 443), source: .http1_1, destination: .http2, endStream: false)
        #expect(h2.version == .http2 && h2.headers["te"] == ["trailers"])

        func verifyFramer() throws {
            let emb = EmbeddedChannel(handler: HTTP1TransferCodingFramer<HTTPResponseHead>())
            let head = HTTPResponseHead(version: .http1_1, status: .ok, headers: HTTPHeaders([("Transfer-Encoding", "gzip, chunked")]))
            try emb.writeOutbound(HTTPServerResponsePart.head(head))
            try emb.writeOutbound(HTTPServerResponsePart.body(.byteBuffer(ByteBuffer(string: "abc"))))
            try emb.writeOutbound(HTTPServerResponsePart.end(HTTPHeaders([("X-T", "1")])))
            var framed: [HTTPServerResponsePart] = []
            while let part: HTTPServerResponsePart = try emb.readOutbound() { framed.append(part) }
            #expect(framed.count >= 5)
            _ = try emb.finish()
        }
        try verifyFramer()

        let head10 = HTTPResponseHead(version: .http1_0, status: .ok, headers: HTTPHeaders([("Content-Length", "3")]))
        let translated10 = try HTTPMessageTranslation.response(head10, requestMethod: .GET, source: .http1_0, destination: .http1_0, endStream: false)
        #expect(translated10.headers.first(name: "connection") == "close")

        var replay = RequestReplayBuffer(head: HTTPRequestHead(version: .http1_1, method: .GET, uri: "/r"))
        replay.append(.body(.byteBuffer(ByteBuffer(string: "hi"))))
        replay.append(.end(nil))
        #expect(replay.replayParts?.count == 3)
        let postReplay = RequestReplayBuffer(head: HTTPRequestHead(version: .http1_1, method: .POST, uri: "/p"))
        #expect(postReplay.replayParts == nil)

        #expect(ProcessLookup.appName(fromExecutablePath: "/Applications/Safari.app/Contents/MacOS/Safari") == "Safari")
        #expect(ProcessLookup.appName(fromExecutablePath: "/usr/bin/curl") == "curl")
        let pool = NIOThreadPool(numberOfThreads: 1)
        pool.start()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer {
            Task {
                try? await pool.shutdownGracefully()
                try? await group.shutdownGracefully()
            }
        }
        let batcher = ClientLookupBatcher(processLookup: ProcessLookup(lookup: { p, _ in ClientApp(pid: pid_t(p), name: "App\(p)", executablePath: nil) }), threadPool: pool)
        let app = try await batcher.lookup(clientPort: 1234, proxyPort: 9090, on: group.next()).get()
        #expect(app?.name == "App1234")
    }
}
