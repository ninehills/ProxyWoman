@testable import ProxyWomanCore
import Foundation
import MCPWire
import os
import Testing

@Suite(.serialized) struct MCPSocketAndSecurityTests {
    private func makeTempDir() throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp/pw-s-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    private func makeServer(dir: URL, creates: Bool = true, configure: (inout MCPSocketServer.Configuration) -> Void = { _ in }, peerCheck: @escaping @Sendable (Int32) -> Bool = MCPSocketServer.peerIsCurrentUser, makeToken: @escaping @Sendable () throws -> String = MCPToken.generate, session: @escaping @Sendable () -> MCPSession) -> MCPSocketServer {
        var cfg = MCPSocketServer.Configuration(directory: dir, createsDirectory: creates)
        configure(&cfg)
        return MCPSocketServer(configuration: cfg, makeSession: session, peerCheck: peerCheck, makeToken: makeToken)
    }

    @Test func socketServerSecurityHardeningAndLifecycle() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = MCPAppInfo(name: "ProxyWoman", version: "1.0")
        let runner = MCPToolRunner(tools: [], policy: MCPPolicyProvider(makeMCPSettings()), audit: MCPAuditLog())
        let makeSess: @Sendable () -> MCPSession = { MCPSession(runner: runner, app: app) }

        #expect(throws: MCPSocketServer.StartFailure.pathTooLong) { try makeServer(dir: URL(fileURLWithPath: "/tmp/" + String(repeating: "a", count: 100)), session: makeSess).start() }
        #expect(throws: MCPSocketServer.StartFailure.directoryUnsafe) { try makeServer(dir: dir.appendingPathComponent("missing"), creates: false, session: makeSess).start() }
        chmod(dir.path, 0o770)
        #expect(throws: MCPSocketServer.StartFailure.directoryUnsafe) { try makeServer(dir: dir, creates: false, session: makeSess).start() }
        let sym = dir.appendingPathComponent("sym")
        try FileManager.default.createSymbolicLink(at: sym, withDestinationURL: dir)
        #expect(throws: MCPSocketServer.StartFailure.directoryUnsafe) { try makeServer(dir: sym, creates: true, session: makeSess).start() }
        chmod(dir.path, 0o755)

        let stale = dir.appendingPathComponent(".\(MCPPaths.handshakeFileName).old.tmp")
        try Data("stale".utf8).write(to: stale)
        let umaskBefore = MCPSocketServer.currentUmask()
        let srv = makeServer(dir: dir, creates: false, configure: {
            $0.maxConnections = 2
            $0.helloTimeout = .milliseconds(250)
        }, session: makeSess)
        try srv.start()
        defer { srv.stop() }
        #expect(srv.isRunning && MCPSocketServer.currentUmask() == umaskBefore && !FileManager.default.fileExists(atPath: stale.path))
        #expect(throws: MCPSocketServer.StartFailure.alreadyRunning) { try makeServer(dir: dir, creates: false, session: makeSess).start() }

        let sockPath = MCPPaths.socketURL(in: dir).path, dl = { DispatchTime.now().uptimeNanoseconds + 1_500_000_000 }
        func isEOF(_ fd: Int32) -> Bool {
            if case .failure(.eof) = UnixSocket.readTimedLine(fd: fd, maxLineBytes: 128, deadlineUptimeNs: dl()) { true } else { false }
        }
        let badHello = try UnixSocket.connect(path: sockPath)
        _ = UnixSocket.writeAll(badHello, Data("garbage\n".utf8))
        let slow = try UnixSocket.connect(path: sockPath)
        #expect(isEOF(badHello) && isEOF(slow))
        for fd in [badHello, slow] { close(fd) }

        let good = try UnixSocket.connect(path: sockPath)
        defer { close(good) }
        #expect(UnixSocket.writeAll(good, MCPHello(token: srv.token, client: "t", protocolVersion: 1).line() + Data("\n{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}\n".utf8)))
        if case .success(let ack) = UnixSocket.readTimedLine(fd: good, maxLineBytes: 256, deadlineUptimeNs: dl()) {
            #expect(ack.line == Data(#"{"ok":true}"#.utf8))
            if ack.leftover.isEmpty, case .success(let p) = UnixSocket.readTimedLine(fd: good, maxLineBytes: 256, deadlineUptimeNs: dl()) {
                #expect((try? JSONValue.parse(p.line))?["result"] == [:])
            }
        } else { Issue.record("Expected hello ack") }

        let badPeer = makeServer(dir: try makeTempDir(), peerCheck: { _ in false }, session: makeSess)
        try badPeer.start()
        defer {
            badPeer.stop()
            try? FileManager.default.removeItem(at: badPeer.configuration.directory)
        }
        let c = try UnixSocket.connect(path: MCPPaths.socketURL(in: badPeer.configuration.directory).path)
        _ = UnixSocket.writeAll(c, MCPHello(token: badPeer.token, client: "t", protocolVersion: 1).line() + Data([0x0A]))
        #expect(isEOF(c) && !MCPSocketServer.peerIsCurrentUser(-1))
        close(c)

        let tokenFail = makeServer(dir: try makeTempDir(), makeToken: { throw MCPToken.Failure.randomSourceUnavailable(-1) }, session: makeSess)
        defer { try? FileManager.default.removeItem(at: tokenFail.configuration.directory) }
        #expect(throws: MCPSocketServer.StartFailure.tokenFailed) { try tokenFail.start() }
        #expect(!FileManager.default.fileExists(atPath: MCPPaths.socketURL(in: tokenFail.configuration.directory).path))
    }

    @Test func endToEndRelayToSocketServerAndRedaction() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeTestStore(), policy = MCPPolicyProvider(makeMCPSettings()), app = MCPAppInfo(name: "ProxyWoman", version: "1.0")
        let flowID = store.addTestFlow(path: "/api?token=E2E_SECRET", reqHeaders: [HeaderField(name: "Authorization", value: "Bearer E2E_AUTH")], resHeaders: [HeaderField(name: "Content-Type", value: "application/json")], resBody: Data(#"{"api_key":"E2E_BODY","ok":true}"#.utf8))
        let runner = MCPToolRunner(tools: MCPToolSet.make(app: app, store: store, status: StubStatus(value: MCPAppStatus(recording: true, listeningPort: 9090, rulesCount: 0, enabledRulesCount: 0, globalRulesSwitchOn: true)), rules: FakeRules(), recording: FakeRecording()), policy: policy, audit: MCPAuditLog())
        let server = MCPSocketServer(configuration: MCPSocketServer.Configuration(directory: dir, createsDirectory: true), makeSession: { MCPSession(runner: runner, app: app) })
        try server.start()
        defer { server.stop() }

        var inP: [Int32] = [0, 0], outP: [Int32] = [0, 0]
        precondition(pipe(&inP) == 0 && pipe(&outP) == 0)
        let done = DispatchSemaphore(value: 0)
        let relay = StdioRelay(handshakeURL: MCPPaths.handshakeURL(in: dir), input: inP[0], output: outP[1], log: { _ in }, drainTimeoutMilliseconds: 1000)
        Thread {
            _ = relay.run()
            done.signal()
        }.start()
        defer {
            close(inP[1])
            _ = done.wait(timeout: .now() + 5)
            for fd in [inP[0], outP[1], outP[0]] { close(fd) }
        }
        func call(_ id: Int, _ method: String, _ params: JSONValue? = nil) throws -> (JSONValue, String) {
            var msg: [String: JSONValue] = ["jsonrpc": "2.0", "id": .int(id), "method": .string(method)]
            if let params { msg["params"] = params }
            _ = UnixSocket.writeAll(inP[1], try JSONValue.object(msg).encoded() + Data([0x0A]))
            let r = UnixSocket.readTimedLine(fd: outP[0], maxLineBytes: 2_000_000, deadlineUptimeNs: DispatchTime.now().uptimeNanoseconds + 5_000_000_000)
            guard case .success(let p) = r else { throw MCPToolError(code: "io", message: "\(r)") }
            return (try JSONValue.parse(p.line), String(decoding: p.line, as: UTF8.self))
        }
        #expect(try call(1, "initialize", ["protocolVersion": "2025-11-25"]).0["result"]?["serverInfo"]?["name"] == "proxywoman")
        #expect(try call(2, "tools/list").0["result"]?["tools"]?.arrayValue?.count == 11)
        for (i, pair) in [("list_flows", JSONValue.object([:])), ("get_flow", ["id": .int(flowID)]), ("export_flow_curl", ["id": .int(flowID)]), ("export_har", ["include_bodies": true])].enumerated() {
            let (_, line) = try call(10 + i, "tools/call", ["name": .string(pair.0), "arguments": pair.1])
            for secret in ["E2E_SECRET", "E2E_AUTH", "E2E_BODY"] { #expect(!line.contains(secret), "\(pair.0) leaked \(secret)") }
        }
        #expect(try call(20, "tools/call", ["name": "set_recording", "arguments": ["enabled": false]]).0["result"]?["isError"] == true)
        policy.update(makeMCPSettings([.setRecording]))
        #expect(try call(21, "tools/call", ["name": "set_recording", "arguments": ["enabled": false]]).0["result"]?["isError"] == false)
    }

    @Test func sourceImportAndStoreBoundaryInvariants() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let forbiddenImports = ["ProxyCore", "CertKit", "SystemProxy", "NIO"], wireAllowed: Set<String> = ["Foundation", "Darwin", "MCPWire", "os", "Security"]
        let forbiddenWords = ["AF_INET", "INADDR", "Process(", "posix_spawn", "NSTask", "networksetup", "SecTrust"]
        let importRe = try NSRegularExpression(pattern: #"^\s*(?:@testable\s+|public\s+|internal\s+|package\s+|private\s+)?import\s+(?:(?:struct|class|enum|protocol|func|var|let|typealias)\s+)?([A-Za-z_][A-Za-z0-9_]*)"#, options: .anchorsMatchLines)
        func swiftFiles(_ rel: String) throws -> [(path: String, text: String)] {
            let dir = root.appendingPathComponent(rel)
            guard let e = FileManager.default.enumerator(atPath: dir.path) else { return [] }
            return try e.compactMap { $0 as? String }.filter { $0.hasSuffix(".swift") }.sorted().map { ("\(rel)/\($0)", try String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8)) }
        }
        func imports(_ t: String) -> [String] { importRe.matches(in: t, range: NSRange(t.startIndex..., in: t)).map { (t as NSString).substring(with: $0.range(at: 1)) } }
        for (target, files) in try ["Packages/MCPWire/Sources", "Packages/MCPHelper/Sources", "Sources/ProxyWomanCore/MCPKit"].map({ ($0, try swiftFiles($0)) }) {
            #expect(!files.isEmpty)
            for f in files {
                for m in imports(f.text) { #expect(!forbiddenImports.contains(where: m.hasPrefix) && (target == "Sources/ProxyWomanCore/MCPKit" || wireAllowed.contains(m)), "\(f.path) imports \(m)") }
                for w in forbiddenWords { #expect(!f.text.contains(w), "\(f.path) contains \(w)") }
                if target == "Sources/ProxyWomanCore/MCPKit" { #expect(f.text.range(of: #"\b(store|flows)\.flow(s)?\b"#, options: .regularExpression) == nil, "\(f.path)") }
            }
        }
        for f in try swiftFiles("Sources/ProxyWomanCore/AppCore") {
            for m in imports(f.text) { #expect(!forbiddenImports.contains(where: m.hasPrefix), "\(f.path) imports \(m)") }
        }
    }
}
