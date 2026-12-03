import Foundation
@testable import MCPWire
import Testing

@Suite struct WireAndTransportTests {
    @Test func jsonValueCodecDepthAndAccessors() throws {
        let nested: JSONValue = ["n": 1, "d": 1.5, "b": true, "s": "a/b", "z": nil, "arr": [1, "x"]]
        let data = try nested.encoded()
        #expect(!data.contains(0x0A))
        #expect(String(decoding: data, as: UTF8.self).contains(#""a/b""#))
        let parsed = try JSONValue.parse(data)
        #expect(parsed == nested)
        #expect(parsed["n"]?.intValue == 1 && parsed["n"]?.boolValue == nil && parsed["d"]?.intValue == nil)
        #expect(parsed["b"]?.boolValue == true && parsed["s"]?.stringValue == "a/b" && parsed["arr"]?.arrayValue?.count == 2)
        #expect(throws: Error.self) { _ = try JSONValue.double(.infinity).encoded() }
        #expect(throws: Error.self) { _ = try JSONValue.parse(Data(#"{} trailing"#.utf8)) }
        let ok = Data((String(repeating: "[", count: JSONValue.maxDepth) + String(repeating: "]", count: JSONValue.maxDepth)).utf8)
        #expect((try? JSONValue.parse(ok)) != nil)
        let deep = Data((String(repeating: "[", count: JSONValue.maxDepth + 1) + String(repeating: "]", count: JSONValue.maxDepth + 1)).utf8)
        #expect(throws: JSONValue.ParseError.tooDeep) { _ = try JSONValue.parse(deep) }
    }

    @Test func jsonRPCInboundAndOutbound() throws {
        #expect(JSONRPCInbound.parse(line: Data(#"{"jsonrpc":"2.0","id":7,"method":"ping","params":{"a":1}}"#.utf8)) == .request(id: .int(7), method: "ping", params: ["a": 1]))
        #expect(JSONRPCInbound.parse(line: Data(#"{"jsonrpc":"2.0","id":"s","method":"m"}"#.utf8)) == .request(id: .string("s"), method: "m", params: nil))
        #expect(JSONRPCInbound.parse(line: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)) == .notification(method: "notifications/initialized", params: nil))
        #expect(JSONRPCInbound.parse(line: Data("{bad".utf8)) == .invalid(id: nil, .parseError()))
        for bad in [#"{"jsonrpc":"1.0","id":1,"method":"m"}"#, #"{"jsonrpc":"2.0","id":1}"#, #"{"jsonrpc":"2.0","id":1,"method":"m","params":42}"#] {
            if case .invalid(.int(1), let e) = JSONRPCInbound.parse(line: Data(bad.utf8)) { #expect(e.code == -32600) }
            else { Issue.record("Expected id 1") }
        }
        for badNoID in [#"[{"jsonrpc":"2.0","id":1,"method":"m"}]"#, #"{"jsonrpc":"2.0","id":true,"method":"m"}"#] {
            if case .invalid(nil, let e) = JSONRPCInbound.parse(line: Data(badNoID.utf8)) { #expect(e.code == -32600) }
            else { Issue.record("Expected nil id") }
        }
        #expect(JSONRPCInbound.parse(line: Data(repeating: 0x20, count: JSONRPCInbound.maxMessageBytes + 1)) == .invalid(id: nil, .invalidRequest()))
        let res = try JSONValue.parse(JSONRPCOutbound.result(id: .int(3), ["ok": true]))
        #expect(res["id"] == 3 && res["result"]?["ok"] == true)
        let fb = try JSONValue.parse(JSONRPCOutbound.result(id: .int(3), .double(.nan)))
        #expect(fb["error"]?["code"] == -32603)
        let errData = JSONRPCOutbound.error(id: nil, JSONRPCError(code: -32000, message: "down\nnow", data: ["k": "v"]))
        #expect(!errData.contains(0x0A))
        let err = try JSONValue.parse(errData)
        #expect(err["id"] == .null && err["error"]?["data"]?["k"] == "v")
    }

    @Test func lineFramerTokenHelloAndHandshake() throws {
        var f = LineFramer(maxLineBytes: 5)
        #expect(f.append(Data("ab".utf8)) == [] && f.append(Data("c\r\n\n12345\n1234567".utf8)) == [.line(Data("abc".utf8)), .line(Data("12345".utf8)), .tooLong])
        #expect(f.append(Data("still-discarded\nok\n".utf8)) == [.line(Data("ok".utf8))])
        let t1 = try MCPToken.generate(), t2 = try MCPToken.generate()
        #expect(t1.count == 64 && t1 != t2 && t1.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) })
        #expect(MCPToken.constantTimeEqual(t1, t1) && !MCPToken.constantTimeEqual(t1, t2) && !MCPToken.constantTimeEqual("a", "ab"))
        let hello = MCPHello(token: t1, client: "c", protocolVersion: 1), hline = hello.line()
        #expect(!hline.contains(0x0A) && MCPHello.parse(line: hline) == hello && MCPHello.parse(line: Data("{}".utf8)) == nil)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pw-hw-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = MCPPaths.handshakeURL(in: dir)
        #expect(throws: HandshakeFile.Failure.missing) { _ = try HandshakeFile.read(at: file) }
        let hs = MCPHandshake(version: 1, pid: getpid(), socketPath: MCPPaths.socketURL(in: dir).path, token: t1, startedAt: Date(timeIntervalSince1970: 1_700_000_000))
        try HandshakeFile.write(hs, to: file)
        var st = stat()
        #expect(lstat(file.path, &st) == 0 && st.st_mode & 0o777 == 0o600)
        #expect(try HandshakeFile.read(at: file) == hs)
        chmod(file.path, 0o644)
        #expect(throws: HandshakeFile.Failure.tooPermissive) { _ = try HandshakeFile.read(at: file) }
        chmod(file.path, 0o600)
        let link = dir.appendingPathComponent("sym.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(throws: HandshakeFile.Failure.malformed) { _ = try HandshakeFile.read(at: link) }
        try Data(#"{"version":99,"pid":1,"socketPath":"/tmp/x","token":"\#(t1)","startedAt":"2026-01-01T00:00:00Z"}"#.utf8).write(to: file)
        #expect(throws: HandshakeFile.Failure.unsupportedVersion) { _ = try HandshakeFile.read(at: file) }
        try Data(repeating: 0x20, count: 5000).write(to: file)
        #expect(throws: HandshakeFile.Failure.tooLarge) { _ = try HandshakeFile.read(at: file) }
        HandshakeFile.remove(at: file)
        #expect(throws: HandshakeFile.Failure.missing) { _ = try HandshakeFile.read(at: file) }
    }

    @Test func unixSocketConnectWriteAndTimedLine() throws {
        #expect(throws: UnixSocket.Failure.pathTooLong) { _ = try UnixSocket.address(for: String(repeating: "a", count: MCPPaths.maxSocketPathBytes + 1)) }
        #expect(throws: UnixSocket.Failure.connectFailed(EINVAL)) { _ = try UnixSocket.address(for: "/tmp/a\0b") }
        let sockPath = "/tmp/pw-u-\(UUID().uuidString.prefix(8)).sock"
        defer { unlink(sockPath) }
        let srv = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(srv) }
        var addr = try UnixSocket.address(for: sockPath)
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(srv, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        #expect(bound == 0 && listen(srv, 4) == 0)
        let cli = try UnixSocket.connect(path: sockPath)
        defer { close(cli) }
        let acc = Darwin.accept(srv, nil, nil)
        defer { close(acc) }
        #expect(acc >= 0 && UnixSocket.writeAll(cli, Data("hi\r\nrest".utf8)))
        let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
        let read = UnixSocket.readTimedLine(fd: acc, maxLineBytes: 32, deadlineUptimeNs: deadline)
        if case .success(let pair) = read { #expect(pair.line == Data("hi".utf8) && pair.leftover == Data("rest".utf8)) }
        else { Issue.record("Expected timed line, got \(read)") }
        if case .failure(.timedOut) = UnixSocket.readTimedLine(fd: acc, maxLineBytes: 32, deadlineUptimeNs: DispatchTime.now().uptimeNanoseconds + 30_000_000) {}
        else { Issue.record("Expected timeout") }
    }
}
