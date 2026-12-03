import Foundation
@testable import MCPWire
import os
import Testing

private typealias US = UnixSocket
private typealias HF = HandshakeFile
private typealias JV = JSONValue
private var fm: FileManager { .default }
private let lf = Data([0x0A])
private func d(_ s: String) -> Data { Data(s.utf8) }
private func jr(_ s: String) -> Data { d(#"{"jsonrpc":"2.0",\#(s)}"#) }
private func tmpU() -> URL { URL(fileURLWithPath: "/tmp/pw-\(UUID().uuidString.prefix(6))") }
private func bindSock(_ sp: String) throws -> Int32 {
  let s = socket(AF_UNIX, SOCK_STREAM, 0)
  var a = try US.address(for: sp)
  precondition(s >= 0 && US.withAddress(&a) { Darwin.bind(s, $0, $1) } == 0 && listen(s, 4) == 0)
  return s
}
private func rl(_ fd: Int32, _ m: Int = 4096, _ ms: UInt64 = 2000) -> Result<(line: Data, leftover: Data), US.LineReadError> {
  US.readTimedLine(fd: fd, maxLineBytes: m, deadlineUptimeNs: DispatchTime.now().uptimeNanoseconds + ms * 1_000_000)
}

@Suite struct WireAndTransportTests {
  @Test func codecRPCFramerHandshakeAndSocket() throws {
    let v: JV = ["n": 1, "d": 1.5, "b": true, "s": "a/b", "z": nil, "a": [1]], enc = try v.encoded()
    #expect(try !enc.contains(0x0A) && JV.parse(enc) == v && v["n"]?.intValue == 1 && v["d"]?.intValue == nil)
    #expect(throws: Error.self) { _ = try JV.double(.infinity).encoded() }
    #expect(throws: JV.ParseError.tooDeep) { _ = try JV.parse(d(String(repeating: "[", count: 65) + String(repeating: "]", count: 65))) }
    for (raw, exp): (Data, JSONRPCInbound) in [
      (jr(#""id":7,"method":"p","params":{"a":1}"#), .request(id: .int(7), method: "p", params: ["a": 1])),
      (jr(#""method":"n""#), .notification(method: "n", params: nil)), (d("{"), .invalid(id: nil, .parseError())),
      (d(#"{"jsonrpc":"1.0","id":1,"method":"m"}"#), .invalid(id: .int(1), .invalidRequest())),
    ] { #expect(JSONRPCInbound.parse(line: raw) == exp) }
    let eD = JSONRPCOutbound.error(id: nil, .init(code: -32000, message: "a\nb", data: ["k": "v"]))
    #expect(try JV.parse(JSONRPCOutbound.result(id: .int(3), ["ok": true]))["result"]?["ok"] == true)
    #expect(try JV.parse(JSONRPCOutbound.result(id: .int(3), .double(.nan)))["error"]?["code"] == -32603)
    #expect(try !eD.contains(0x0A) && JV.parse(eD)["error"]?["data"]?["k"] == "v")
    var f = LineFramer(maxLineBytes: 5)
    #expect(f.append(d("ab")) == [] && f.append(d("c\r\n\n12345\n1234567")) == [.line(d("abc")), .line(d("12345")), .tooLong] && f.append(d("x\nok\n")) == [.line(d("ok"))])
    let t1 = try MCPToken.generate(), t2 = try MCPToken.generate(), hi = MCPHello(token: t1, client: "c", protocolVersion: 1)
    #expect(t1.count == 64 && t1 != t2 && MCPToken.constantTimeEqual(t1, t1) && !MCPToken.constantTimeEqual(t1, t2) && MCPHello.parse(line: hi.line()) == hi)
    let dir = tmpU(), fp = MCPPaths.handshakeURL(in: dir), sym = dir.appending(path: "s")
    defer { try? fm.removeItem(at: dir) }
    func badHF(_ e: HF.Failure, _ u: URL = fp) { #expect(throws: e) { _ = try HF.read(at: u) } }
    badHF(.missing)
    let hs = MCPHandshake(version: 1, pid: getpid(), socketPath: MCPPaths.socketURL(in: dir).path, token: t1, startedAt: Date(timeIntervalSince1970: 1_700_000_000))
    try HF.write(hs, to: fp)
    var st = stat()
    #expect(try lstat(fp.path, &st) == 0 && st.st_mode & 0o777 == 0o600 && HF.read(at: fp) == hs)
    try fm.createSymbolicLink(at: sym, withDestinationURL: fp)
    badHF(.malformed, sym)
    chmod(fp.path, 0o644)
    badHF(.tooPermissive)
    chmod(fp.path, 0o600)
    for (body, err) in [(d(#"{"version":9,"pid":1,"socketPath":"/tmp/x","token":"\#(t1)","startedAt":"2026-01-01T00:00:00Z"}"#), HF.Failure.unsupportedVersion), (Data(repeating: 0x20, count: 5000), .tooLarge)] {
      try body.write(to: fp)
      badHF(err)
    }
    HF.remove(at: fp)
    for (p, e) in [(String(repeating: "a", count: 104), US.Failure.pathTooLong), ("/tmp/a\0b", .connectFailed(EINVAL))] { #expect(throws: e) { _ = try US.address(for: p) } }
    let sp = tmpU().path + ".s", srv = try bindSock(sp), cli = try US.connect(path: sp), acc = Darwin.accept(srv, nil, nil)
    defer {
      [cli, acc, srv].forEach { close($0) }
      unlink(sp)
    }
    #expect(acc >= 0 && US.writeAll(cli, d("hi\r\nrest")))
    if case .success(let p) = rl(acc, 32) { #expect(p.line == d("hi") && p.leftover == d("rest")) } else { Issue.record("l") }
    if case .failure(.timedOut) = rl(acc, 32, 30) {} else { Issue.record("t") }
  }
}

@Suite(.serialized) struct StdioRelayTests {
  @Test func relayLifecycle() throws {
    func spawn(_ drain: Int32 = 500, _ body: (URL, String, (Data) -> Void, () throws -> JV, () -> Void, Int32) throws -> Void) throws -> Int32 {
      let dir = tmpU(), hs = MCPPaths.handshakeURL(in: dir), sp = MCPPaths.socketURL(in: dir).path
      try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      defer { try? fm.removeItem(at: dir) }
      var ip: [Int32] = [0, 0], op: [Int32] = [0, 0], rx = Data(), closed = false
      precondition(pipe(&ip) == 0 && pipe(&op) == 0)
      let done = DispatchSemaphore(value: 0), rc = OSAllocatedUnfairLock<Int32?>(initialState: nil)
      let r = StdioRelay(handshakeURL: hs, input: ip[0], output: op[1], log: { _ in }, helloTimeoutMilliseconds: 500, drainTimeoutMilliseconds: drain)
      Thread {
        rc.withLock { $0 = r.run() }
        done.signal()
      }.start()
      func read() throws -> JV {
        if let nl = rx.firstIndex(of: 0x0A) {
          defer { rx = Data(rx[rx.index(after: nl)...]) }
          return try JV.parse(Data(rx[..<nl]))
        }
        guard case .success(let p) = rl(op[0], 2_000_000) else { throw US.LineReadError.timedOut }
        defer { rx = p.leftover }
        return try JV.parse(rx + p.line)
      }
      func closeIn() {
        guard !closed else { return }
        closed = true
        close(ip[1])
      }
      try body(hs, sp, { _ = US.writeAll(ip[1], $0 + lf) }, read, closeIn, op[0])
      closeIn()
      _ = done.wait(timeout: .now() + 5)
      [ip[0], op[1], op[0]].forEach { close($0) }
      return rc.withLock { $0 } ?? -1
    }
    let ping: (Int) -> Data = { jr(#""id":\#($0),"method":"ping""#) }
    let r1 = try spawn { _, _, send, read, _, _ in
      for m in [jr(#""method":"n""#), ping(1), Data(repeating: 0x78, count: StdioRelay.maxInputLineBytes + 2)] { send(m) }
      let a = try read(), b = try read()
      #expect(a["error"]?["code"] == -32000 && b["error"]?["code"] == -32600)
    }
    let r2 = try spawn(1500) { hs, sp, send, read, closeIn, _ in
      let tok = try MCPToken.generate(), srv = try bindSock(sp)
      try HF.write(.init(version: 1, pid: getpid(), socketPath: sp, token: tok, startedAt: Date()), to: hs)
      Thread {
        for idx in 0..<3 {
          let fd = Darwin.accept(srv, nil, nil)
          guard fd >= 0 else { break }
          if case .success(let p) = rl(fd), MCPHello.parse(line: p.line)?.token == tok {
            _ = US.writeAll(fd, d(idx == 0 ? "{\"ok\":false}\n" : "{\"ok\":true}\n"))
            if idx > 0, case .success(let r) = rl(fd), let id = (try? JV.parse(r.line))?["id"]?.intValue {
              if idx == 2 { Thread.sleep(forTimeInterval: 0.05) }
              _ = US.writeAll(fd, JSONRPCOutbound.result(id: .int(id), ["t": .int(idx)]) + lf)
              if idx == 1 { _ = rl(fd) }
            }
          }
          close(fd)
        }
        close(srv)
      }.start()
      for (id, err, v): (Int, Bool, JV) in [(1, true, -32000), (2, false, 1), (3, true, -32000), (4, false, 2)] {
        send(ping(id))
        if id == 4 { closeIn() }
        let r = try read()
        #expect(err ? r["error"]?["code"] == v : r["result"]?["t"] == v)
      }
    }
    let r3 = try spawn { _, _, send, _, _, oR in
      close(oR)
      send(ping(1))
    }
    #expect(r1 == 0 && r2 == 0 && r3 == 1)
  }
}
