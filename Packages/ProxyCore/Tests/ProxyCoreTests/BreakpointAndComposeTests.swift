import FlowStore
import Foundation
import NIOCore
import NIOHTTP1
import os
@testable import ProxyCore
import RulesEngine
import Testing

private final class MutableClock: BreakpointClock {
    private let current: OSAllocatedUnfairLock<NIODeadline>
    init(_ start: NIODeadline = .now()) { current = .init(initialState: start) }
    var now: NIODeadline { current.withLock { $0 } }
    func advance(by amount: TimeAmount) { current.withLock { $0 = $0 + amount } }
}

@Suite struct BreakpointAndComposeTests {
    @Test func requestResponseHeaderAndFullBodyBreakpointsAndRevocation() async throws {
        let origin = try await TestOrigin.start { head, body, _ in
            if head.method == .POST { return OriginReply(headers: [("Content-Type", "text/plain")], body: body) }
            return TestOrigin.defaultResponder(head, body, nil)
        }
        let clock = MutableClock()
        let coord = BreakpointCoordinator(clock: clock)
        let rules = [
            makeRule(name: "req-bp", rows: [.init(field: .path, op: .equals, value: "/bp-req")], actions: [.breakpoint(direction: .request, mode: .headers)]),
            makeRule(name: "full-bp", rows: [.init(field: .path, op: .equals, value: "/bp-full")], actions: [.breakpoint(direction: .request, mode: .fullBody)]),
            makeRule(name: "res-bp", rows: [.init(field: .path, op: .equals, value: "/bp-res")], actions: [.breakpoint(direction: .response, mode: .fullBody)]),
        ]
        let proxy = try await TestProxy.start(rules: rules, breakpoints: coord)
        defer {
            Task {
                await proxy.stop()
                await origin.stop()
            }
        }

        // 1) Request header breakpoint -> collectBody -> preview -> replace(Data) -> continue
        let c1 = try await RawClient.connect(port: proxy.port)
        try await c1.send("POST http://127.0.0.1:\(origin.port)/bp-req HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\nContent-Length: 4\r\n\r\norig")
        try await waitUntil("req ticket") { coord.snapshot().contains { $0.direction == .request && $0.state == .pausedHeaders } }
        let t1 = try #require(coord.snapshot().first { $0.direction == .request })
        #expect(await coord.perform(.collectBody(token: t1.token)) == .accepted)
        try await waitUntil("body paused") { coord.snapshot().first { $0.token == t1.token }?.state == .pausedBody }
        let preview = try await coord.bodyPreview(token: t1.token, offset: 0, maxBytes: 16)
        #expect(String(decoding: preview, as: UTF8.self) == "orig")
        guard case .request(let editedTarget, var editedHeaders) = t1.effectiveHead else {
            Issue.record("expected request head")
            return
        }
        editedHeaders.append(.init(name: "X-BP", value: "yes"))
        let res1 = await coord.perform(.continue(token: t1.token, edit: BreakpointEdit(head: .request(editedTarget, headers: editedHeaders), body: .replace(Data("replaced!".utf8)))))
        #expect(res1 == .accepted)
        let r1 = try await c1.readHTTPResponse()
        #expect(r1.status == 200 && r1.body == "replaced!" && origin.requests.last?.head.headers.first(name: "x-bp") == "yes")
        await c1.close()

        // 2) Full-body breakpoint with replaceBodyFromFile (byte-identical check)
        let tmpDir = try makeTempDir("bp-file")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let repURL = tmpDir.appendingPathComponent("rep.txt")
        try Data("same".utf8).write(to: repURL)
        let c2 = try await RawClient.connect(port: proxy.port)
        try await c2.send("POST http://127.0.0.1:\(origin.port)/bp-full HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\nContent-Length: 4\r\n\r\nsame")
        try await waitUntil("full ticket") { coord.snapshot().contains { $0.state == .pausedBody } }
        let t2 = try #require(coord.snapshot().first { $0.state == .pausedBody })
        let imported = try await coord.replaceBodyFromFile(token: t2.token, url: repURL)
        #expect(await coord.perform(.continue(token: t2.token, edit: BreakpointEdit(head: t2.effectiveHead, body: .replaceSource(imported)))) == .accepted)
        let r2 = try await c2.readHTTPResponse()
        #expect(r2.status == 200 && r2.body == "same")
        await c2.close()

        // 3) Response full-body breakpoint -> rewrite status & body
        let c3 = try await RawClient.connect(port: proxy.port)
        try await c3.send("GET http://127.0.0.1:\(origin.port)/bp-res HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\n\r\n")
        try await waitUntil("res ticket") { coord.snapshot().contains { $0.direction == .response && $0.state == .pausedBody } }
        let t3 = try #require(coord.snapshot().first { $0.direction == .response })
        let editedRes = HTTPMessageHead.response(status: 201, reason: "Created", headers: [.init(name: "Content-Type", value: "text/plain"), .init(name: "X-Res-BP", value: "1")])
        #expect(await coord.perform(.continue(token: t3.token, edit: BreakpointEdit(head: editedRes, body: .replace(Data("edited-res".utf8))))) == .accepted)
        let r3 = try await c3.readHTTPResponse()
        #expect(r3.status == 201 && r3.body == "edited-res" && r3.head.contains("X-Res-BP: 1"))
        await c3.close()

        // 4) Cancel & flow-clear revocation + disable admission bypass
        let c4 = try await RawClient.connect(port: proxy.port)
        try await c4.send("GET http://127.0.0.1:\(origin.port)/bp-req HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\n\r\n")
        try await waitUntil("cancel ticket") { !coord.snapshot().isEmpty }
        let t4 = try #require(coord.snapshot().first)
        #expect(await coord.perform(.cancel(token: t4.token)) == .accepted)
        #expect((try await c4.readHTTPResponse()).status == 502)
        await c4.close()

        let c5 = try await RawClient.connect(port: proxy.port)
        try await c5.send("GET http://127.0.0.1:\(origin.port)/bp-req HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\n\r\n")
        try await waitUntil("revoke ticket") { !coord.snapshot().isEmpty }
        proxy.store.clear()
        #expect((try await c5.readHTTPResponse()).status == 502)
        await c5.close()

        let c5b = try await RawClient.connect(port: proxy.port)
        try await c5b.send("GET http://127.0.0.1:\(origin.port)/bp-req HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\n\r\n")
        try await waitUntil("expire ticket") { !coord.snapshot().isEmpty }
        let tExp = try #require(coord.snapshot().first)
        clock.advance(by: .seconds(Int64(coord.limits.ticketSeconds + 5)))
        #expect(await coord.perform(.continue(token: tExp.token, edit: BreakpointEdit(head: tExp.effectiveHead))) == .expired)
        #expect((try await c5b.readHTTPResponse()).status == 504)
        await c5b.close()

        coord.setAdmissionEnabled(false, existing: .cancel)
        let c6 = try await RawClient.connect(port: proxy.port)
        try await c6.send("GET http://127.0.0.1:\(origin.port)/bp-req HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\n\r\n")
        #expect((try await c6.readHTTPResponse()).status == 200)
        await c6.close()
    }

    @Test func composeServiceHTTP1HTTP2AssetRulesBreakpointTimeoutValidationAndLimits() async throws {
        let h2Origin = try await TestOrigin.start(tlsHost: "127.0.0.1", alpn: ["h2", "http/1.1"]) { head, body, _ in
            if head.uri == "/slow" { return OriginReply(headers: [("Content-Type", "text/plain")], body: Data("slow".utf8), delayMs: 2000) }
            return TestOrigin.defaultResponder(head, body, nil)
        }
        let tmp = try makeTempDir("compose-assets")
        let assets = ManagedAssetStore(directory: tmp.appendingPathComponent("assets"), limits: RulesLimits(), budgets: OwnedFileBudgets(limits: RulesLimits()))
        let srcFile = tmp.appendingPathComponent("payload.txt")
        try Data("from-asset-body".utf8).write(to: srcFile)
        let asset = try await assets.importFile(srcFile, displayName: "payload.txt")
        let coord = BreakpointCoordinator()
        let bpRule = makeRule(name: "compose-bp", rows: [.init(field: .path, op: .equals, value: "/bp-compose")], actions: [.breakpoint(direction: .request, mode: .headers)])
        let proxy = try await TestProxy.start(
            trustRoots: h2Origin.trustRoots, rules: [bpRule], breakpoints: coord, assets: assets,
            composeLimits: .init(concurrentSends: 1, queuedSends: 1, responseBodyBytes: 64, requestBodyBytes: 1024))
        defer {
            Task {
                await proxy.stop()
                await h2Origin.stop()
                try? FileManager.default.removeItem(at: tmp)
            }
        }

        // H2 automatic + bytes body
        let r1 = await proxy.server.compose.send(ComposeRequest(
            method: "POST", url: URL(string: "https://127.0.0.1:\(h2Origin.port)/echo")!,
            headers: [.init(name: "Content-Type", value: "text/plain")], body: .bytes(Data("compose-hi".utf8))))
        #expect(r1.failure == nil && r1.response?.status == 200 && r1.response?.body == Data("compose-hi".utf8) && r1.delivery == .answered && r1.flowID != nil)

        // HTTP/1.1 forced + managed asset body
        let r2 = await proxy.server.compose.send(ComposeRequest(
            method: "POST", url: URL(string: "https://127.0.0.1:\(h2Origin.port)/echo")!,
            body: .asset(asset.id), policy: .init(applyRules: false, timeout: .seconds(5), httpVersion: .http1Only)))
        #expect(r2.failure == nil && r2.response?.body == Data("from-asset-body".utf8))

        // Validation errors & self-target rejection
        let badScheme = await proxy.server.compose.send(ComposeRequest(method: "GET", url: URL(string: "ftp://127.0.0.1/a")!))
        #expect(badScheme.failure?.code == ComposeFailureCode.invalidRequest.rawValue)
        let badUpgrade = await proxy.server.compose.send(ComposeRequest(method: "GET", url: URL(string: "http://127.0.0.1:\(h2Origin.port)/")!, headers: [.init(name: "Upgrade", value: "websocket"), .init(name: "Connection", value: "Upgrade")]))
        #expect(badUpgrade.failure?.code == ComposeFailureCode.invalidRequest.rawValue)
        let selfTarget = await proxy.server.compose.send(ComposeRequest(method: "GET", url: URL(string: "http://127.0.0.1:\(proxy.port)/")!))
        #expect(selfTarget.failure?.code == HTTPLocalFailureCode.ruleSelfTarget.rawValue)

        // Concurrency + queue + busy + cancel queued/active
        let slowID = UUID(), queuedID = UUID()
        async let slowTask = proxy.server.compose.send(ComposeRequest(id: slowID, method: "GET", url: URL(string: "https://127.0.0.1:\(h2Origin.port)/slow")!, policy: .init(timeout: .seconds(5))))
        try await Task.sleep(for: .milliseconds(60))
        async let queuedTask = proxy.server.compose.send(ComposeRequest(id: queuedID, method: "GET", url: URL(string: "https://127.0.0.1:\(h2Origin.port)/slow")!, policy: .init(timeout: .seconds(5))))
        try await Task.sleep(for: .milliseconds(40))
        let busyRes = await proxy.server.compose.send(ComposeRequest(method: "GET", url: URL(string: "https://127.0.0.1:\(h2Origin.port)/hello")!))
        #expect(busyRes.failure?.code == ComposeFailureCode.busy.rawValue)
        #expect(proxy.server.compose.cancel(queuedID))
        #expect(proxy.server.compose.cancel(slowID))
        let (slowRes, queuedRes) = await (slowTask, queuedTask)
        #expect(slowRes.failure?.code == ComposeFailureCode.cancelled.rawValue)
        #expect(queuedRes.failure?.code == ComposeFailureCode.cancelled.rawValue)

        // Breakpoint pauses compose timeout clock
        let bpTask = Task {
            await proxy.server.compose.send(ComposeRequest(
                method: "GET", url: URL(string: "https://127.0.0.1:\(h2Origin.port)/bp-compose")!,
                policy: .init(applyRules: true, timeout: .seconds(1))))
        }
        try await waitUntil("compose bp ticket") { !coord.snapshot().isEmpty }
        try await Task.sleep(for: .milliseconds(1150))
        let bt = try #require(coord.snapshot().first)
        #expect(await coord.perform(.continue(token: bt.token, edit: BreakpointEdit(head: bt.effectiveHead))) == .accepted)
        let bpRes = await bpTask.value
        #expect(bpRes.failure == nil && bpRes.response?.status == 200)
    }
}
