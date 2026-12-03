import CWebSocketZlib
import FlowStore
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
@testable import ProxyCore
import RulesEngine
import Testing

private func gzipData(_ input: Data) -> Data {
    var stream = z_stream()
    deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
    defer { deflateEnd(&stream) }
    var out = Data()
    input.withUnsafeBytes { src in
        stream.next_in = UnsafeMutablePointer(mutating: src.baseAddress?.assumingMemoryBound(to: UInt8.self))
        stream.avail_in = UInt32(input.count)
        repeat {
            var buf = [UInt8](repeating: 0, count: 4096)
            _ = buf.withUnsafeMutableBufferPointer { dst in
                stream.next_out = dst.baseAddress
                stream.avail_out = UInt32(dst.count)
                return deflate(&stream, Z_FINISH)
            }
            out.append(contentsOf: buf.prefix(4096 - Int(stream.avail_out)))
        } while stream.avail_out == 0
    }
    return out
}

@Suite struct RulesAndBodyTests {
    @Test func mapLocalDirectoryRemoteGeneratedStatusHeadersDelayCloseAndAnnotations() async throws {
        let originA = try await TestOrigin.start()
        let originB = try await TestOrigin.start()
        let tmp = try makeTempDir("rules-assets")
        let assets = ManagedAssetStore(directory: tmp.appendingPathComponent("assets"), limits: RulesLimits(), budgets: OwnedFileBudgets(limits: RulesLimits()))
        let localFile = tmp.appendingPathComponent("local.txt")
        try Data("mapped-local".utf8).write(to: localFile)
        let asset = try await assets.importFile(localFile, displayName: "local.txt")
        let siteDir = tmp.appendingPathComponent("site", isDirectory: true)
        try FileManager.default.createDirectory(at: siteDir, withIntermediateDirectories: true)
        try Data("dir-index".utf8).write(to: siteDir.appendingPathComponent("index.html"))
        let bookmark = try siteDir.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)

        let rules = [
            makeRule(name: "map-local", order: 0, rows: [.init(field: .path, op: .equals, value: "/local")],
                     actions: [.returnFile(MapLocalAction(assetID: asset.id, status: 200, headers: [.init(name: "Content-Type", value: "text/plain")]))]),
            makeRule(name: "map-dir", order: 1, rows: [.init(field: .path, op: .startsWith, value: "/dir/")],
                     actions: [.returnDirectory(MapLocalDirectoryAction(bookmark: bookmark, displayName: "site", servesIndex: true, missing: .network), pathPrefix: "/dir/")]),
            makeRule(name: "map-remote", order: 2, rows: [.init(field: .path, op: .equals, value: "/remote")],
                     actions: [.mapRemote(MapRemoteAction(targetScheme: "http", targetHost: "127.0.0.1", targetPort: originB.port, path: .replace("/echo"), preserveCredentials: false))]),
            makeRule(name: "handwritten", order: 3, rows: [.init(field: .path, op: .equals, value: "/hand")],
                     actions: [.returnHandwritten(HandwrittenResponse(text: "HTTP/1.1 202 Accepted\r\nContent-Type: text/plain\r\n\r\nhand-body"))]),
            makeRule(name: "preset", order: 4, rows: [.init(field: .path, op: .equals, value: "/preset")],
                     actions: [.returnPreset(PresetResponse(preset: .notFound404, body: "nope"))]),
            makeRule(name: "edits", order: 5, rows: [.init(field: .path, op: .equals, value: "/edits")], actions: [
                .editHeaders(direction: .request, operations: [.set(name: "X-Req", value: "1")]),
                .modifyQuery(QueryEditAction(operations: [.set(name: "q", value: "2")])),
                .editCookies(direction: .request, operations: [.set(name: "sid", value: "abc")]),
                .editHeaders(direction: .response, operations: [.set(name: "X-Res", value: "ok")]),
                .rewriteStatus(RewriteStatusAction(status: 201, reason: "Custom")),
                .mark(MarkAction(background: "#112233")),
                .comment(CommentAction(mode: .set, text: "tagged")),
                .delay(milliseconds: 20),
            ]),
            makeRule(name: "close-fin", order: 6, rows: [.init(field: .path, op: .equals, value: "/close-rule")], actions: [.closeConnection(.graceful)]),
            makeRule(name: "comp-rule", order: 7, rows: [.init(field: .sessionState, op: .equals, value: "completed"), .init(field: .path, op: .equals, value: "/hello")],
                     actions: [.comment(CommentAction(mode: .set, text: "done-hook"))]),
        ]
        let proxy = try await TestProxy.start(rules: rules, assets: assets)
        defer {
            Task {
                await proxy.stop()
                await originA.stop()
                await originB.stop()
                try? FileManager.default.removeItem(at: tmp)
            }
        }

        let client = try await RawClient.connect(port: proxy.port)
        defer { Task { await client.close() } }
        try await client.send("GET http://127.0.0.1:\(originA.port)/local HTTP/1.1\r\nHost: 127.0.0.1:\(originA.port)\r\n\r\n")
        #expect((try await client.readHTTPResponse()).body == "mapped-local")

        try await client.send("GET http://127.0.0.1:\(originA.port)/dir/ HTTP/1.1\r\nHost: 127.0.0.1:\(originA.port)\r\n\r\n")
        #expect((try await client.readHTTPResponse()).body == "dir-index")

        // Missing file falls back to network
        try await client.send("GET http://127.0.0.1:\(originA.port)/dir/missing.txt HTTP/1.1\r\nHost: 127.0.0.1:\(originA.port)\r\n\r\n")
        #expect((try await client.readHTTPResponse()).body == "ok:/dir/missing.txt")

        // Map Remote strips Authorization cross-origin
        try await client.send("POST http://127.0.0.1:\(originA.port)/remote HTTP/1.1\r\nHost: 127.0.0.1:\(originA.port)\r\nAuthorization: Bearer secret\r\nContent-Length: 2\r\n\r\nhi")
        #expect((try await client.readHTTPResponse()).body == "hi")
        #expect(originB.requests.last?.head.headers["authorization"].isEmpty == true)

        try await client.send("GET http://127.0.0.1:\(originA.port)/hand HTTP/1.1\r\nHost: 127.0.0.1:\(originA.port)\r\n\r\n")
        let hand = try await client.readHTTPResponse()
        #expect(hand.status == 202 && hand.body == "hand-body")

        try await client.send("GET http://127.0.0.1:\(originA.port)/preset HTTP/1.1\r\nHost: 127.0.0.1:\(originA.port)\r\n\r\n")
        let preset = try await client.readHTTPResponse()
        #expect(preset.status == 404 && preset.body == "nope")

        try await client.send("GET http://127.0.0.1:\(originA.port)/edits HTTP/1.1\r\nHost: 127.0.0.1:\(originA.port)\r\n\r\n")
        let ed = try await client.readHTTPResponse()
        #expect(ed.status == 201 && ed.head.contains("Custom") && ed.head.contains("X-Res: ok"))
        #expect(originA.requests.last?.head.uri == "/edits?q=2" && originA.requests.last?.head.headers.first(name: "x-req") == "1")
        #expect(originA.requests.last?.head.headers.first(name: "cookie")?.contains("sid=abc") == true)

        try await client.send("GET http://127.0.0.1:\(originA.port)/hello HTTP/1.1\r\nHost: 127.0.0.1:\(originA.port)\r\n\r\n")
        #expect((try await client.readHTTPResponse()).body == "hello")
        try await waitUntil("annotations & completion") {
            proxy.store.allFlows().contains { $0.path == "/edits" && $0.comment == "tagged" && $0.ruleMark?.background == "#112233" }
                && proxy.store.allFlows().contains { $0.path == "/hello" && $0.comment == "done-hook" }
        }

        let closer = try await RawClient.connect(port: proxy.port)
        try await closer.send("GET http://127.0.0.1:\(originA.port)/close-rule HTTP/1.1\r\nHost: 127.0.0.1:\(originA.port)\r\n\r\n")
        try await closer.waitUntilClosed()
        await closer.close()
    }

    @Test func bodyConditionsZeroHoldTapHoldingPeekRewritesGzipAndSpoolLock() async throws {
        let gzBody = gzipData(Data("{\"token\":\"old-secret\"}".utf8))
        let origin = try await TestOrigin.start { head, body, _ in
            if head.uri == "/gzip" { return OriginReply(headers: [("Content-Type", "application/json"), ("Content-Encoding", "gzip")], body: gzBody) }
            return TestOrigin.defaultResponder(head, body, nil)
        }
        let rules = [
            // Zero-hold StreamingBodyTap (annotation-only on requestBody)
            makeRule(name: "tap-req", order: 0, rows: [.init(field: .requestBody, op: .contains, value: "needle")],
                     actions: [.comment(CommentAction(mode: .set, text: "tap-hit"))]),
            // Holding ExchangeBodyPeeker (status rewrite conditioned on requestBody)
            makeRule(name: "peek-req", order: 1, rows: [.init(field: .path, op: .equals, value: "/echo"), .init(field: .requestBody, op: .contains, value: "trigger")],
                     actions: [.editHeaders(direction: .response, operations: [.set(name: "X-Peeked", value: "1")])]),
            // Request body rewrite
            makeRule(name: "rw-req", order: 2, rows: [.init(field: .path, op: .equals, value: "/echo")],
                     actions: [.rewriteBody(direction: .request, BodyRewriteAction(find: "foo", replacement: "bar"))]),
            // Response body rewrite over gzip (must decompress & remove Content-Encoding)
            makeRule(name: "rw-gz", order: 3, rows: [.init(field: .path, op: .equals, value: "/gzip")],
                     actions: [.rewriteBody(direction: .response, BodyRewriteAction(find: "old-secret", replacement: "redacted"))]),
        ]
        let proxy = try await TestProxy.start(rules: rules)
        defer {
            Task {
                await proxy.stop()
                await origin.stop()
            }
        }

        let client = try await RawClient.connect(port: proxy.port)
        defer { Task { await client.close() } }
        try await client.send("POST http://127.0.0.1:\(origin.port)/echo HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\nContent-Type: text/plain\r\nContent-Length: 18\r\n\r\nneedle trigger foo")
        let r1 = try await client.readHTTPResponse()
        #expect(r1.status == 200 && r1.body == "needle trigger bar" && r1.head.contains("X-Peeked: 1"))
        try await waitUntil("tap annotation") { proxy.store.allFlows().contains { $0.comment == "tap-hit" } }

        try await client.send("GET http://127.0.0.1:\(origin.port)/gzip HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\n\r\n")
        let r2 = try await client.readHTTPResponse()
        #expect(r2.status == 200 && r2.body == "{\"token\":\"redacted\"}" && !r2.head.lowercased().contains("content-encoding:"))

        // Live updateConditionBodyBytes + SpoolDirectoryOwner exclusive lock & sweep + ExactBodySpool
        proxy.server.updateConditionBodyBytes(32_768)
        let spoolDir = try makeTempDir("spool-lock").appendingPathComponent("owned")
        let owner = try SpoolDirectoryOwner.acquire(directory: spoolDir, createMissing: true)
        #expect(throws: OwnedFileError.self) { _ = try SpoolDirectoryOwner.acquire(directory: spoolDir, createMissing: false) }
        owner.release()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1), pool = NIOThreadPool(numberOfThreads: 1)
        pool.start()
        defer {
            Task {
                try? await pool.shutdownGracefully()
                try? await group.shutdownGracefully()
                try? FileManager.default.removeItem(at: spoolDir.deletingLastPathComponent())
            }
        }
        let loop = group.next(), io = BodyFileIO(directory: spoolDir, eventLoop: loop, budgets: OwnedFileBudgets(limits: RulesLimits()), limits: RulesLimits(), threadPool: pool)
        let source: ExactBodySource = try await loop.flatSubmit {
            do {
                let spool = try ExactBodySpool(expectedLength: 5, io: io)
                return spool.append(ByteBuffer(string: "hello")).flatMap { spool.finish(trailers: [.init(name: "x-t", value: "v")]) }
            } catch { return loop.makeFailedFuture(error) }
        }.get()
        let readBack = try await readAllExactBody(source)
        #expect(String(decoding: readBack, as: UTF8.self) == "hello" && source.trailers.first?.name == "x-t")
        source.cancel()
    }
}
