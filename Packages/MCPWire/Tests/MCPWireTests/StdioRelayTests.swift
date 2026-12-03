import Foundation
@testable import MCPWire
import os
import Testing

@Suite(.serialized) struct StdioRelayTests {
    private final class Harness: @unchecked Sendable {
        let dir: URL, handshakeURL: URL, socketPath: String
        let stdinW, stdinR, stdoutW, stdoutR: Int32
        let done = DispatchSemaphore(value: 0), exitCode = OSAllocatedUnfairLock<Int32?>(initialState: nil)

        init(helloTimeoutMs: Int32 = 500, drainTimeoutMs: Int32 = 500) throws {
            dir = URL(fileURLWithPath: "/tmp/pw-r-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            (handshakeURL, socketPath) = (MCPPaths.handshakeURL(in: dir), MCPPaths.socketURL(in: dir).path)
            var inP: [Int32] = [0, 0], outP: [Int32] = [0, 0]
            precondition(pipe(&inP) == 0 && pipe(&outP) == 0)
            (stdinR, stdinW, stdoutR, stdoutW) = (inP[0], inP[1], outP[0], outP[1])
            let relay = StdioRelay(handshakeURL: handshakeURL, input: stdinR, output: stdoutW, log: { _ in }, helloTimeoutMilliseconds: helloTimeoutMs, drainTimeoutMilliseconds: drainTimeoutMs)
            let code = exitCode, sem = done
            Thread {
                let r = relay.run()
                code.withLock { $0 = r }
                sem.signal()
            }.start()
        }
        func send(_ s: String) { _ = UnixSocket.writeAll(stdinW, Data((s + "\n").utf8)) }
        func readJSON(timeoutMs: UInt64 = 2000) throws -> JSONValue {
            guard case .success(let p) = UnixSocket.readTimedLine(fd: stdoutR, maxLineBytes: 2_000_000, deadlineUptimeNs: DispatchTime.now().uptimeNanoseconds + timeoutMs * 1_000_000) else { throw UnixSocket.LineReadError.timedOut }
            return try JSONValue.parse(p.line)
        }
        func finish(closeIn: Bool = true) -> Int32 {
            if closeIn { close(stdinW) }
            _ = done.wait(timeout: .now() + 5)
            for fd in [stdinR, stdoutW, stdoutR] { close(fd) }
            try? FileManager.default.removeItem(at: dir)
            return exitCode.withLock { $0 } ?? -1
        }
    }
    private func startMockServer(at path: String, acceptCount: Int = 1, handler: @escaping @Sendable (Int32, Int) -> Void) throws {
        unlink(path)
        let srv = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = try UnixSocket.address(for: path)
        let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(srv, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        precondition(ok == 0 && listen(srv, 4) == 0)
        Thread {
            for idx in 0..<acceptCount {
                let fd = Darwin.accept(srv, nil, nil)
                guard fd >= 0 else { break }
                handler(fd, idx)
                close(fd)
            }
            close(srv)
        }.start()
    }

    @Test func appDownOverlongRefusalBrokenStdoutAndReconnectDrain() throws {
        #expect(try Harness().finish() == 0)
        let down = try Harness()
        down.send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        down.send(#"{"jsonrpc":"2.0","id":9,"result":{}}"#)
        down.send(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#)
        let r1 = try down.readJSON()
        #expect(r1["id"] == 1 && r1["error"]?["code"] == -32000)
        down.send(String(repeating: "x", count: StdioRelay.maxInputLineBytes + 2))
        #expect(try down.readJSON()["error"]?["code"] == -32600 && down.finish() == 0)

        let token = try MCPToken.generate(), h = try Harness(helloTimeoutMs: 500, drainTimeoutMs: 1500)
        try HandshakeFile.write(MCPHandshake(version: 1, pid: getpid(), socketPath: h.socketPath, token: token, startedAt: Date()), to: h.handshakeURL)
        try startMockServer(at: h.socketPath, acceptCount: 3) { fd, idx in
            let dl = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
            guard case .success(let p) = UnixSocket.readTimedLine(fd: fd, maxLineBytes: 4096, deadlineUptimeNs: dl), MCPHello.parse(line: p.line)?.token == token else { return }
            if idx == 0 {
                _ = UnixSocket.writeAll(fd, Data("{\"ok\":false}\n".utf8))
                return
            }
            _ = UnixSocket.writeAll(fd, Data("{\"ok\":true}\n".utf8))
            var framer = LineFramer(maxLineBytes: 65536), pending = p.leftover
            func nextID() -> Int? {
                while true {
                    for ev in framer.append(pending) {
                        pending = Data()
                        if case .line(let l) = ev { return (try? JSONValue.parse(l))?["id"]?.intValue }
                    }
                    pending = Data()
                    var buf = [UInt8](repeating: 0, count: 4096)
                    let n = UnixSocket.readRetry(fd, into: &buf, maxCount: buf.count)
                    if n <= 0 { return nil }
                    pending = Data(buf[0..<n])
                }
            }
            if let id = nextID() {
                if idx == 2 { Thread.sleep(forTimeInterval: 0.05) }
                _ = UnixSocket.writeAll(fd, JSONRPCOutbound.result(id: .int(id), ["turn": .int(idx)]) + Data([0x0A]))
            }
            if idx == 1 { _ = nextID() }
        }
        h.send(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#)
        #expect(try h.readJSON()["error"]?["code"] == -32000)
        h.send(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#)
        #expect(try h.readJSON()["result"]?["turn"] == 1)
        h.send(#"{"jsonrpc":"2.0","id":3,"method":"ping"}"#)
        #expect(try h.readJSON()["error"]?["code"] == -32000)
        h.send(#"{"jsonrpc":"2.0","id":4,"method":"ping"}"#)
        close(h.stdinW)
        let a4 = try h.readJSON()
        #expect(a4["id"] == 4 && a4["result"]?["turn"] == 2 && h.finish(closeIn: false) == 0)

        let broken = try Harness()
        close(broken.stdoutR)
        broken.send(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#)
        #expect(broken.finish() == 1)
    }
}
