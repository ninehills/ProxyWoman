import CertKit
import FlowStore
import Foundation
import Localization
import MCPKit
import MCPWire
import os
import ProxyCore
import RulesEngine
import Testing
@testable import AppCore
@testable import ProxyWoman

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)), .productionChinese) struct ProxyBreakpointClientBridgeTests {
    @Test func editContinueClearCancelAndReplaceBodyFromFile() async throws {
        #expect(AppModel.breakpointsAreLive)
        let bp = Rule(id: UUID(), name: "p", enabled: true, order: 0, matcher: RuleMatcher(), action: .breakpoint(direction: .request, mode: .headers))
        try await withBridge(rules: [bp]) { h, o in
            let client = ProxyBreakpointClient(coordinator: h.coordinator), m = BreakpointQueueModel(client: client), auth = "127.0.0.1:\(o.port)"
            m.start()
            let t1 = Task { try await sendRawHTTP(port: h.proxyPort, "GET http://\(auth)/x?a=1 HTTP/1.1\r\nHost: \(auth)\r\nX-Probe: orig\r\nConnection: close\r\n\r\n") }
            try await pollUntil("bp1") { m.pendingCount == 1 }
            let tk = try #require(m.tickets.first)
            #expect(tk.phase == .pausedHeaders && (110...120).contains(BreakpointCountdown.remainingSeconds(until: tk.deadline, now: Date())))
            m.select(tk.id)
            let ed = try #require(m.selectedEditor)
            ed.url = "http://\(auth)/y?a=1&a=1"
            ed.headers[try #require(ed.headers.firstIndex { $0.name == "X-Probe" })].value = "edited"
            await m.continueSelected()
            let r1 = String(decoding: try await t1.value, as: UTF8.self)
            #expect(r1.hasSuffix("origin-ok") && o.requests.first?.uri == "/y?a=1&a=1" && o.requests.first?.headers.filter { $0.name.lowercased() == "x-probe" }.map(\.value) == ["edited"])
            try await pollUntil("end1") { m.pendingCount == 0 }

            let t2 = Task { try await sendRawHTTP(port: h.proxyPort, "GET http://\(auth)/clr HTTP/1.1\r\nHost: \(auth)\r\nConnection: close\r\n\r\n") }
            try await pollUntil("bp2") { m.pendingCount == 1 }
            var clears = 0
            let conf = FlowClearConfirmation(client: client) { clears += 1
                h.store.clear() }
            await conf.request()
            await conf.confirm()
            let r2 = String(decoding: try await t2.value, as: UTF8.self)
            #expect(clears == 1 && r2.hasPrefix("HTTP/1.1 502") && o.requests.count == 1)
        }
        let full = Rule(id: UUID(), name: "b", enabled: true, order: 0, matcher: RuleMatcher(), action: .breakpoint(direction: .request, mode: .fullBody))
        try await withBridge(rules: [full]) { h, o in
            let m = BreakpointQueueModel(client: ProxyBreakpointClient(coordinator: h.coordinator)), file = h.root.appendingPathComponent("r.bin"), rep = Array("replaced from a file".utf8), auth = "127.0.0.1:\(o.port)"
            try Data(rep).write(to: file)
            m.start()
            let t = Task { try await sendRawHTTP(port: h.proxyPort, "POST http://\(auth)/up HTTP/1.1\r\nHost: \(auth)\r\nContent-Length: 8\r\nConnection: close\r\n\r\noriginal") }
            try await pollUntil("bp3") { m.tickets.first?.phase == .pausedBody }
            m.select(try #require(m.tickets.first?.id))
            await m.selectedEditor?.replaceBody(from: file)
            #expect(m.selectedEditor?.replacementFile?.size == Int64(rep.count))
            await m.continueSelected()
            #expect(String(decoding: try await t.value, as: UTF8.self).hasPrefix("HTTP/1.1 200") && o.bodies == [rep])
        }
    }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)), .productionChinese) struct ProxyComposeClientBridgeTests {
    @Test func queryBytesRepeatProvenanceCancelAndStoppedServer() async throws {
        try await withBridge { h, o in
            let client = ProxyComposeClient(service: h.server.compose), m = ComposeViewModel(draft: ComposeDraft(method: "GET", url: "http://127.0.0.1:\(o.port)/p/%2F?a=1&a=2&b=%2F&c=+&flag&e=&x=%2f&#frag"), client: client)
            await m.send()
            #expect(o.requests.last?.uri == "/p/%2F?a=1&a=2&b=%2F&c=+&flag&e=&x=%2f&" && m.result?.response?.status == 200 && h.store.allFlows().first { $0.id == m.result?.flowID }?.provenance.isCompose == true)
            m.draft.setURL("http://127.0.0.1:\(o.port)/q?n=é&keep=%2f+x&edit=1")
            m.draft.setQueryValue(try #require(m.draft.query.rows.last?.id), "a b")
            await m.send()
            #expect(o.requests.last?.uri == "/q?n=%C3%A9&keep=%2f+x&edit=a%20b")

            let tag = RepeatRunTag(runID: UUID(), index: 4, total: 6)
            func req(_ url: String, rules: Bool = false, tag: RepeatRunTag? = nil) -> ComposeOutgoingRequest {
                ComposeOutgoingRequest(id: UUID(), method: "GET", url: url, headers: [], body: Data(), sourceFlowID: nil, applyRules: rules, timeoutSeconds: 30, http1Only: false, repeatTag: tag)
            }
            let r1 = await client.send(req("http://127.0.0.1:\(o.port)/r", tag: tag)), r2 = await client.send(req("http://127.0.0.1:\(o.port)/r", rules: true))
            let f1 = try #require(h.store.allFlows().first { $0.id == r1.flowID }), f2 = try #require(h.store.allFlows().first { $0.id == r2.flowID })
            let cancelled = await Task { withUnsafeCurrentTask { $0?.cancel() }
                return await client.send(req("http://127.0.0.1:\(o.port)/c")) }.value
            let bad = await client.send(req("http://[bad"))
            #expect(f1.provenance.tools.repeatRun == tag && f1.provenance.rulesDisabled && !f2.provenance.rulesDisabled && cancelled.failure?.isCancellation == true && bad.failure?.isCancellation == false)

            await h.stop()
            let stopped = ComposeViewModel(draft: ComposeDraft(method: "GET", url: "http://127.0.0.1:\(o.port)/x"), client: client)
            await stopped.send()
            #expect(stopped.phase == .failed && stopped.result?.flowID == nil && stopped.result?.failureMessage?.isEmpty == false)
        }
    }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .productionChinese) struct ResponseMockRoundTripTests {
    nonisolated private static let gz: [UInt8] = [31, 139, 8, 0, 0, 0, 0, 0, 2, 255, 203, 72, 205, 201, 201, 87, 40, 207, 47, 202, 73, 209, 81, 200, 0, 115, 10, 138, 242, 43, 42, 129, 66, 185, 137, 121, 122, 80, 161, 81, 249, 81, 249, 81, 249, 81, 249, 225, 39, 15, 0, 19, 48, 193, 185, 0, 5, 0, 0]
    nonisolated private static let big: [UInt8] = (0..<3 * 1_048_576).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ ($0 >> 8)) }
    nonisolated private static let trunc: [UInt8] = (0..<200 * 1_024).map { UInt8(truncatingIfNeeded: $0 &* 7) }

    @Test func gzipSpooledTruncatedMapLocalAndExactMatch() async throws {
        func parseReply(_ b: [UInt8]) throws -> (status: Int, headers: [String], body: [UInt8]) {
            let sep = Array("\r\n\r\n".utf8), end = try #require(b.indices.first { b[$0...].starts(with: sep) })
            let lines = String(decoding: b[..<end], as: UTF8.self).components(separatedBy: "\r\n")
            let hs = lines.dropFirst().compactMap { l -> String? in guard let c = l.firstIndex(of: ":") else { return nil }
                return l[..<c].lowercased() + ": " + l[l.index(after: c)...].trimmingCharacters(in: .whitespaces) }
            return (Int(lines[0].split(separator: " ")[1]) ?? 0, hs, Array(b[(end + 4)...]))
        }
        func runRig(maxBytes: Int = BodyCapture.defaultMaxCapturedBytes, _ fn: (BridgeHarness, RuleRepository, ManagedAssetStore, LoopbackOrigin, OSAllocatedUnfairLock<[Int]>) async throws -> Void) async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("pw-m-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root.appendingPathComponent("cfg"), withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let lim = RulesLimits(minimumFreeDiskBytes: 0), assets = ManagedAssetStore(directory: root.appendingPathComponent("a"), limits: lim, budgets: OwnedFileBudgets(limits: lim))
            let repo = RuleRepository(directory: root.appendingPathComponent("cfg"), assets: assets, limits: lim), probe = OSAllocatedUnfairLock<[Int]>(initialState: [])
            _ = try await repo.load()
            try await withBridge(maxBody: maxBytes, repo: (repo, assets), responder: { _, uri, seq in
                switch uri.prefix(while: { $0 != "?" }) {
                case "/gzip": ([("Content-Type", "application/json"), ("Content-Encoding", "gzip"), ("Set-Cookie", "a=1"), ("Set-Cookie", "b=2")], Self.gz)
                case "/big": ([("Content-Type", "application/octet-stream")], Self.big)
                case "/trunc": ([("Content-Type", "application/octet-stream")], Self.trunc)
                default: ([("Content-Type", "text/plain")], Array("origin-\(seq)".utf8))
                }
            }) { h, o in try await fn(h, repo, assets, o, probe) }
        }
        func fetch(_ h: BridgeHarness, _ o: LoopbackOrigin, _ m: String, _ t: String) async throws -> (status: Int, headers: [String], body: [UInt8]) {
            let auth = "127.0.0.1:\(o.port)"
            return try parseReply(try await sendRawHTTP(port: h.proxyPort, "\(m) http://\(auth)\(t) HTTP/1.1\r\nHost: \(auth)\r\n" + (m == "POST" ? "Content-Length: 0\r\n" : "") + "Connection: close\r\n\r\n"))
        }
        func seed(_ h: BridgeHarness, _ repo: RuleRepository, _ assets: ManagedAssetStore, _ probe: OSAllocatedUnfairLock<[Int]>, path: String) async throws -> (RulesEditorModel, RuleEditorSession, MockBlockReason?) {
            try await pollUntil(path) { h.store.allFlows().contains { $0.path == path && $0.state == .completed } }
            var cl = RulesRepositoryClient.live(repository: repo, assets: assets)
            let real = cl.importStream
            cl.importStream = { sz, n, rd in try await real(sz, n) { off, _ in let d = try await rd(off, 4 * 1_048_576)
                probe.withLock { $0.append(d.count) }
                return d } }
            let m = RulesEditorModel(client: cl, limits: RulesLimits(minimumFreeDiskBytes: 0))
            await m.load()
            let s = RuleEditorSession(model: m), f = try #require(h.store.allFlows().first { $0.path == path })
            return (m, s, await m.beginMockDraft(from: f, acquireBody: { try h.store.acquireBody($0) }, deliver: { s.openSeed($0) }))
        }
        try await runRig { h, repo, assets, o, probe in
            let r1 = try await fetch(h, o, "GET", "/gzip?v=1"), (_, s1, b1) = try await seed(h, repo, assets, probe, path: "/gzip?v=1")
            let sv1 = await s1.save(), r2 = try await fetch(h, o, "GET", "/gzip?v=1")
            #expect(b1 == nil && r1.body == Self.gz && s1.document?.actions.first?.file.asset?.size == Int64(Self.gz.count) && sv1 == .saved)
            #expect(o.connections == 1 && r2.body == Self.gz && r2.headers.contains("content-encoding: gzip") && r2.headers.filter { $0.hasPrefix("set-cookie:") }.count == 2)

            _ = try await fetch(h, o, "GET", "/big")
            probe.withLock { $0.removeAll() }
            let (_, s2, b2) = try await seed(h, repo, assets, probe, path: "/big")
            if case .managed(let hnd) = h.store.allFlows().first(where: { $0.path == "/big" })?.messages[.downstreamResponse]?.body?.ref { #expect(hnd.isOnDisk) }
            let reads = probe.withLock { $0 }.filter { $0 > 0 }, sv2 = await s2.save(), rb2 = try await fetch(h, o, "GET", "/big")
            #expect(b2 == nil && reads.allSatisfy { $0 <= 65_536 } && reads.reduce(0, +) == Self.big.count && sv2 == .saved && rb2.body == Self.big && o.requests.count == 2)

            let src = h.root.appendingPathComponent("loc.txt")
            try Data("local source".utf8).write(to: src)
            let origA = try await assets.importFile(src, displayName: "loc.txt"), locRule = Rule(id: UUID(), name: "loc", enabled: true, order: 0, matcher: RuleMatcher(method: "GET", path: .exact("/local?q=1")), action: .mapLocal(MapLocalAction(assetID: origA.id, status: 203, headers: [])))
            _ = try await repo.save(groups: [], rules: repo.provider.current().rules + [locRule], expectedRevision: repo.provider.current().revision)
            _ = try await fetch(h, o, "GET", "/local?q=1")
            let (m3, s3, b3) = try await seed(h, repo, assets, probe, path: "/local?q=1")
            let cpA = try #require(s3.document?.actions.first?.file.asset), delOk = await m3.delete(id: locRule.id)
            s3.reconcile()
            let sv3 = await s3.save(), locR = try await fetch(h, o, "GET", "/local?q=1")
            #expect(b3 == nil && cpA.id != origA.id && delOk && sv3 == .saved && locR.status == 203)

            let i1 = try await fetch(h, o, "GET", "/item?a=1&b=2"), (_, s4, b4) = try await seed(h, repo, assets, probe, path: "/item?a=1&b=2")
            let sv4 = await s4.save(), c0 = o.requests.count, i2 = try await fetch(h, o, "GET", "/item?a=1&b=2")
            #expect(b4 == nil && sv4 == .saved && i2.body == i1.body && o.requests.count == c0)
            for (meth, tgt) in [("POST", "/item?a=1&b=2"), ("HEAD", "/item?a=1&b=2"), ("GET", "/item?a=1"), ("GET", "/item?b=2&a=1"), ("GET", "/Item?a=1&b=2")] {
                let n = o.requests.count
                _ = try await fetch(h, o, meth, tgt)
                #expect(o.requests.count == n + 1)
            }
        }
        try await runRig(maxBytes: 65_536) { h, repo, assets, o, probe in
            _ = try await fetch(h, o, "GET", "/trunc")
            let (_, s, reason) = try await seed(h, repo, assets, probe, path: "/trunc")
            #expect(reason == .bodyTruncated && reason?.localizedDescription == L10n.string("rules.mock.blocked.bodyTruncated") && s.document == nil && probe.withLock { $0 }.isEmpty)
        }
    }
}

private final class MCPProbe: Sendable {
    private let fd: Int32, buf = OSAllocatedUnfairLock(initialState: Data())
    init(path: String) throws { fd = try UnixSocket.connect(path: path)
        var tv = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size)) }
    deinit { close(fd) }
    func send(_ s: String) { _ = UnixSocket.writeAll(fd, Data((s + "\n").utf8)) }
    func hello(_ tok: String) async -> String? { _ = UnixSocket.writeAll(fd, MCPHello(token: tok, client: "t", protocolVersion: 1).line() + Data([0x0A]))
        return await readLine() }
    func readLine() async -> String? {
        await Task.detached { [fd, buf] () -> String? in
            var chunk = [UInt8](repeating: 0, count: 65_536)
            while true {
                if let line = buf.withLock({ d -> String? in guard let nl = d.firstIndex(of: 0x0A) else { return nil }
                    let s = String(decoding: d[..<nl], as: UTF8.self)
                    d = Data(d[d.index(after: nl)...])
                    return s }) { return line }
                let n = Darwin.read(fd, &chunk, chunk.count)
                if n <= 0 { if n < 0 && errno == EINTR { continue }
                    return nil }
                let part = Data(chunk[0..<n])
                buf.withLock { $0.append(part) }
            }
        }.value
    }
}

private struct FixedMCPStatus: MCPStatusSource { func status() async -> MCPAppStatus { MCPAppStatus(recording: true, listeningPort: 9090, rulesCount: 0, enabledRulesCount: 0, globalRulesSwitchOn: true) } }
private final class RecSwitch: MCPRecordingControl {
    private let c = OSAllocatedUnfairLock<[Bool]>(initialState: [])
    var requested: [Bool] { c.withLock { $0 } }
    func setRecording(_ on: Bool) async -> Bool { c.withLock { $0.append(on) }
        return on }
}

@MainActor private func makeMCPRig(dir: URL? = nil, creates: Bool = true, store: FlowStore? = nil, exec: URL? = nil, beforeStart: (@MainActor (MCPSettings) -> Void)? = nil) async throws -> (root: URL, dir: URL, ed: RulesEditorModel, rec: RecSwitch, ctrl: MCPController) {
    let root = URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent("mcc-\(UUID().uuidString.prefix(8).lowercased())", isDirectory: true)
    try FileManager.default.createDirectory(at: root.appendingPathComponent("w/c"), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    chmod(root.path, 0o700)
    let lim = RulesLimits(minimumFreeDiskBytes: 0), assets = ManagedAssetStore(directory: root.appendingPathComponent("w/a"), limits: lim, budgets: OwnedFileBudgets(limits: lim))
    let ed = RulesEditorModel(repository: RuleRepository(directory: root.appendingPathComponent("w/c"), assets: assets, limits: lim), assets: assets, limits: lim)
    await ed.load()
    let rec = RecSwitch(), target = dir ?? root.appendingPathComponent("MCP", isDirectory: true)
    let ctrl = MCPController(directory: target, createsDirectory: creates, app: MCPAppInfo(name: "ProxyWoman", version: "9.9"),
                             store: store ?? FlowStore(bodyDirectory: root.appendingPathComponent("w/b")),
                             rules: MCPRulesAdapter(editor: ed, globalSwitchOn: { true }), recording: rec, statusSource: FixedMCPStatus(), executableURL: exec, beforeStart: beforeStart)
    return (root, target, ed, rec, ctrl)
}

@MainActor @Suite(.productionChinese, .serialized, .timeLimit(.minutes(1))) struct MCPControllerTests {
    @Test func lifecyclePermissionsIsolationTerminationAndBridges() async throws {
        func mode(_ p: String) -> mode_t? { var st = stat()
            return lstat(p, &st) == 0 ? st.st_mode & 0o7777 : nil }
        func en(_ w: Set<MCPWriteTool> = []) -> MCPSettings { var s = MCPSettings()
            s.enabled = true
            s.writeTools = w
            return s }
        let seen = OSAllocatedUnfairLock<[MCPSettings]>(initialState: []), rig = try await makeMCPRig(beforeStart: { s in seen.withLock { $0.append(s) } })
        defer { try? FileManager.default.removeItem(at: rig.root) }
        #expect(rig.ctrl.status == .off && mode(rig.dir.path) == nil)
        rig.ctrl.apply(en())
        let sock = MCPPaths.socketURL(in: rig.dir).path, hs1 = try HandshakeFile.read(at: MCPPaths.handshakeURL(in: rig.dir)), probe = try MCPProbe(path: hs1.socketPath), hi = await probe.hello(hs1.token)
        #expect(rig.ctrl.status == .listening && mode(rig.dir.path) == 0o700 && mode(sock) == 0o600 && rig.ctrl.handshakePath == nil && seen.withLock { $0 } == [en()] && hi == #"{"ok":true}"#)
        let call = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_rule","arguments":{"name":"Local API","match":{"scheme":"https","host":"api.test"},"action":{"type":"map_remote","target_scheme":"http","target_host":"localhost","target_port":3000}}}}"#
        probe.send(call)
        #expect((await probe.readLine())?.contains("permission_denied") == true && rig.ed.rules.isEmpty)
        rig.ctrl.apply(en([.createRule, .setRecording]))
        probe.send(call)
        #expect((await probe.readLine())?.contains("\"isError\":true") == false && rig.ed.rules.count == 1 && !rig.ed.rules[0].enabled)
        probe.send(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"set_recording","arguments":{"enabled":false}}}"#)
        #expect(await probe.readLine() != nil && rig.rec.requested == [false] && rig.ctrl.audit.snapshot().map(\.outcome) == [.ok, .ok, .denied(.permission(tool: "create_rule"))])
        let done = DispatchSemaphore(value: 0), ctrl = rig.ctrl
        func waitSem(_ s: DispatchSemaphore) -> Bool { s.wait(timeout: .now() + 10) == .success }
        DispatchQueue.global().async { ctrl.beginStopForTermination()
            done.signal() }
        let waited = waitSem(done), eof = await probe.readLine()
        #expect(waited && mode(sock) == nil && eof == nil)
        await rig.ctrl.waitUntilStopped()
        rig.ctrl.apply(en())
        #expect((try HandshakeFile.read(at: MCPPaths.handshakeURL(in: rig.dir))).token != hs1.token)
        rig.ctrl.shutdown()
        await rig.ctrl.waitUntilStopped()

        let rLong = try await makeMCPRig(dir: rig.root.appendingPathComponent(String(repeating: "x", count: 100), isDirectory: true))
        defer { try? FileManager.default.removeItem(at: rLong.root) }
        rLong.ctrl.apply(en([.createRule]))
        #expect(rLong.ctrl.status == .failed(.pathTooLong) && MCPPresentation.failureText(.pathTooLong, appName: "ProxyWoman").contains("隔离目录路径太长"))
        let miss = rig.root.appendingPathComponent("miss", isDirectory: true), rIso = try await makeMCPRig(dir: miss, creates: false, exec: URL(fileURLWithPath: "/Applications/ProxyWoman.app/Contents/MacOS/ProxyWoman"))
        defer { try? FileManager.default.removeItem(at: rIso.root) }
        rIso.ctrl.apply(en())
        #expect(rIso.ctrl.status == .failed(.directoryUnsafe) && rIso.ctrl.helperPath == "/Applications/ProxyWoman.app/Contents/MacOS/proxywoman-mcp")
        try FileManager.default.createDirectory(at: miss, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(miss.path, 0o700)
        rIso.ctrl.apply(en())
        #expect(rIso.ctrl.status == .listening)
        rIso.ctrl.shutdown()
        await rIso.ctrl.waitUntilStopped()

        let ord = OSAllocatedUnfairLock<[String]>(initialState: [])
        AppModel.runTerminationSequence(stopMCP: { ord.withLock { $0.append("m") } }, restoreSystemProxy: { ord.withLock { $0.append("p") } }, exit: { ord.withLock { $0.append("e") } })
        #expect(ord.withLock { $0 } == ["p", "m", "e"])
        ord.withLock { $0.removeAll() }
        AppModel.runShutdownSequence(restoreSystemProxy: { ord.withLock { $0.append("p") } }, stopMCP: { ord.withLock { $0.append("m") } }, stopWebSockets: { ord.withLock { $0.append("w") } }, stopServer: { ord.withLock { $0.append("s") } })
        #expect(ord.withLock { $0 } == ["p", "m", "w", "s"] && MCPPane.extraNames(from: "X-Session-Id, Foo，  bar ,,FOO") == ["x-session-id", "foo", "bar"])
    }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(2)), .productionChinese) struct MCPByteIdentityTests {
    @Test func proxyBytesIdenticalOffVsOnAndMCPOffCreatesNothing() async throws {
        try await withBridge { h, o in
            let rig = try await makeMCPRig(store: h.store)
            defer { try? FileManager.default.removeItem(at: rig.root) }
            let body = "mcp-byte-identity-body", auth = "127.0.0.1:\(o.port)"
            let raw = "POST http://\(auth)/id?x=1 HTTP/1.1\r\nHost: \(auth)\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            let off = try await sendRawHTTP(port: h.proxyPort, raw)
            var perm = MCPSettings()
            perm.writeTools = [.createRule]
            rig.ctrl.apply(perm)
            #expect(rig.ctrl.status == .off && !FileManager.default.fileExists(atPath: rig.dir.path))
            var onSet = MCPSettings()
            onSet.enabled = true
            rig.ctrl.apply(onSet)
            let hs = try HandshakeFile.read(at: MCPPaths.handshakeURL(in: rig.dir)), probe = try MCPProbe(path: hs.socketPath)
            #expect(await probe.hello(hs.token) == #"{"ok":true}"#)
            probe.send(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_flows","arguments":{}}}"#)
            #expect((await probe.readLine())?.contains("flows") == true)
            let on = try await sendRawHTTP(port: h.proxyPort, raw)
            #expect(on == off && o.requests.count == 2 && o.bodies[0] == o.bodies[1] && o.connections == 2)
            rig.ctrl.shutdown()
            await rig.ctrl.waitUntilStopped()
        }
    }
}
