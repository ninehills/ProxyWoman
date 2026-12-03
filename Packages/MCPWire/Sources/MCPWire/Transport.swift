import Foundation
import Security

private func posixErr(_ c: Int32 = errno) -> POSIXError { .init(.init(rawValue: c) ?? .EIO) }
private func pfd(_ fd: Int32, _ ev: Int32) -> pollfd { .init(fd: fd, events: Int16(ev), revents: 0) }

public struct LineFramer: Sendable {
  public enum Event: Sendable, Equatable { case line(Data), tooLong }
  private let lim: Int
  private var buf = Data(), drop = false
  public init(maxLineBytes: Int) { lim = max(0, maxLineBytes) }
  public mutating func append(_ data: Data) -> [Event] {
    var out: [Event] = [], i = data.startIndex
    while i < data.endIndex {
      let nl = data[i...].firstIndex(of: 0x0A), ch = data[i..<(nl ?? data.endIndex)]
      i = nl.map { data.index(after: $0) } ?? data.endIndex
      if drop { drop = nl == nil }
      else if buf.count + ch.count > lim + 1 {
        out.append(.tooLong)
        (buf, drop) = (Data(), nl == nil)
      } else {
        buf.append(ch)
        if nl != nil {
          let l = buf.last == 0x0D ? buf.dropLast() : buf[...]
          if l.count > lim { out.append(.tooLong) } else if !l.isEmpty { out.append(.line(Data(l))) }
          buf.removeAll(keepingCapacity: true)
        }
      }
    }
    return out
  }
}

public enum MCPToken {
  public enum Failure: Error, Equatable { case randomSourceUnavailable(Int32) }
  public static func generate() throws -> String {
    var b = [UInt8](repeating: 0, count: 32)
    let st = b.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
    guard st == errSecSuccess else { throw Failure.randomSourceUnavailable(st) }
    return b.map { String(format: "%02x", $0) }.joined()
  }
  public static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
    let l = Array(a.utf8), r = Array(b.utf8)
    return l.count == r.count && zip(l, r).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
  }
}

public struct MCPHello: Codable, Equatable, Sendable {
  public var token, client: String, protocolVersion: Int
  private struct Env: Decodable { var hello: MCPHello }
  public init(token: String, client: String, protocolVersion: Int) { (self.token, self.client, self.protocolVersion) = (token, client, protocolVersion) }
  public func line() -> Data { (try? JSONValue.object(["hello": ["token": .string(token), "client": .string(client), "protocolVersion": .int(protocolVersion)]]).encoded()) ?? Data() }
  public static func parse(line: Data) -> Self? { try? JSONDecoder().decode(Env.self, from: line).hello }
}

public struct MCPHandshake: Codable, Equatable, Sendable {
  public static let currentVersion = 1
  public var version: Int, pid: Int32, socketPath, token: String, startedAt: Date
  public init(version: Int, pid: Int32, socketPath: String, token: String, startedAt: Date) { (self.version, self.pid, self.socketPath, self.token, self.startedAt) = (version, pid, socketPath, token, startedAt) }
}

public enum MCPPaths {
  public static let handshakeFileName = "mcp-handshake.json", socketFileName = "mcp.sock", maxSocketPathBytes = 103
}
public extension MCPPaths {
  static func standardDirectory(applicationSupport: URL, appName: String) -> URL { applicationSupport.appendingPathComponent(appName, isDirectory: true).appendingPathComponent("MCP", isDirectory: true) }
  static func isolatedDirectory(root: URL) -> URL { root }
  static func handshakeURL(in dir: URL) -> URL { dir.appendingPathComponent(handshakeFileName, isDirectory: false) }
  static func socketURL(in dir: URL) -> URL { dir.appendingPathComponent(socketFileName, isDirectory: false) }
  static func fitsSocketPath(_ u: URL) -> Bool { u.path.utf8.count <= maxSocketPathBytes && u.withUnsafeFileSystemRepresentation { $0.map { strlen($0) } ?? .max } <= maxSocketPathBytes }
}

public enum HandshakeFile {
  public enum Failure: Error, Equatable { case missing, notOwnedByUser, tooPermissive, tooLarge, malformed, unsupportedVersion }
  public static func write(_ hs: MCPHandshake, to url: URL) throws {
    let dir = url.deletingLastPathComponent(), fm = FileManager.default
    if !fm.fileExists(atPath: dir.path) {
      try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      guard chmod(dir.path, 0o700) == 0 else { throw posixErr() }
    }
    let enc = JSONEncoder()
    (enc.outputFormatting, enc.dateEncodingStrategy) = ([.sortedKeys, .withoutEscapingSlashes], .iso8601)
    let pay = try enc.encode(hs), tmp = dir.appendingPathComponent(".\(MCPPaths.handshakeFileName).\(UUID().uuidString).tmp")
    let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw posixErr() }
    var ok = false
    defer { if !ok { unlink(tmp.path) } }
    guard fchmod(fd, 0o600) == 0, UnixSocket.writeAll(fd, pay), fsync(fd) == 0 else {
      let c = errno
      close(fd)
      throw posixErr(c)
    }
    guard close(fd) == 0, rename(tmp.path, url.path) == 0 else { throw posixErr() }
    ok = true
  }
  public static func read(at url: URL) throws -> MCPHandshake {
    typealias F = Failure
    let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw switch errno { case ENOENT, ENOTDIR: F.missing case EACCES, EPERM: F.notOwnedByUser default: F.malformed } }
    defer { close(fd) }
    var st = stat()
    guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { throw F.malformed }
    if st.st_uid != geteuid() { throw F.notOwnedByUser }
    if st.st_mode & 0o077 != 0 { throw F.tooPermissive }
    if st.st_size > 4096 { throw F.tooLarge }
    var data = Data(), ch = [UInt8](repeating: 0, count: 1024)
    while data.count <= 4096 {
      let n = UnixSocket.readRetry(fd, into: &ch, maxCount: 1024)
      if n < 0 { throw F.malformed }
      if n == 0 { break }
      data.append(ch, count: n)
    }
    if data.count > 4096 { throw F.tooLarge }
    guard let ver = (try? JSONValue.parse(data))?["version"]?.intValue else { throw F.malformed }
    if ver != MCPHandshake.currentVersion { throw F.unsupportedVersion }
    let dec = JSONDecoder()
    dec.dateDecodingStrategy = .iso8601
    guard let h = try? dec.decode(MCPHandshake.self, from: data), h.token.utf8.count == 64, h.token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw F.malformed }
    return h
  }
  public static func remove(at url: URL) { unlink(url.path) }
}

public enum UnixSocket {
  public enum Failure: Error, Equatable { case pathTooLong, connectFailed(Int32), bindFailed(Int32) }
  public enum LineReadError: Error, Equatable, Sendable { case tooLong, timedOut, eof, pollFailed(Int32), readFailed(Int32) }
}
public extension UnixSocket {
  static func address(for path: String) throws -> sockaddr_un {
    let b = Array(path.utf8)
    if b.count > MCPPaths.maxSocketPathBytes { throw Failure.pathTooLong }
    if b.contains(0) { throw Failure.connectFailed(EINVAL) }
    var a = sockaddr_un()
    (a.sun_family, a.sun_len) = (sa_family_t(AF_UNIX), UInt8(MemoryLayout<sockaddr_un>.size))
    withUnsafeMutableBytes(of: &a.sun_path) { $0.copyBytes(from: b + [0]) }
    return a
  }
  static func withAddress(_ a: inout sockaddr_un, _ fn: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
    withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { fn($0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
  }
  @discardableResult
  static func configureFD(_ fd: Int32, nonblock: Bool? = nil, noSigPipe: Bool = false) -> Bool {
    var on: Int32 = 1
    let fl = nonblock.map { fcntl(fd, F_SETFL, $0 ? (fcntl(fd, F_GETFL) | O_NONBLOCK) : (fcntl(fd, F_GETFL) & ~O_NONBLOCK)) == 0 } ?? true
    return fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 && fl && (!noSigPipe || setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0)
  }
  static func connect(path: String) throws -> Int32 {
    var a = try address(for: path)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw Failure.connectFailed(errno) }
    if configureFD(fd, noSigPipe: true), withAddress(&a, { Darwin.connect(fd, $0, $1) }) == 0 { return fd }
    let e = errno
    close(fd)
    throw Failure.connectFailed(e)
  }
  static func makeWakePipe() -> (read: Int32, write: Int32)? {
    var fds: [Int32] = [-1, -1]
    guard pipe(&fds) == 0 else { return nil }
    fds.forEach { configureFD($0, nonblock: true) }
    return (fds[0], fds[1])
  }
  static func readRetry(_ fd: Int32, into buf: inout [UInt8], maxCount: Int) -> Int {
    while true {
      let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, maxCount) }
      if n >= 0 || errno != EINTR { return n }
    }
  }
  static func readTimedLine(fd: Int32, maxLineBytes: Int, deadlineUptimeNs: UInt64) -> Result<(line: Data, leftover: Data), LineReadError> {
    let lim = maxLineBytes + 1
    var rx = Data(), buf = [UInt8](repeating: 0, count: lim)
    while true {
      if let nl = rx.firstIndex(of: 0x0A) {
        let raw = rx[..<nl], l = raw.last == 0x0D ? raw.dropLast() : raw
        return l.count <= maxLineBytes ? .success((Data(l), Data(rx[rx.index(after: nl)...]))) : .failure(.tooLong)
      }
      if rx.count >= lim { return .failure(.tooLong) }
      let now = DispatchTime.now().uptimeNanoseconds
      if now >= deadlineUptimeNs { return .failure(.timedOut) }
      var p = pfd(fd, POLLIN)
      let r = poll(&p, 1, max(1, Int32(min((deadlineUptimeNs - now) / 1_000_000 + 1, UInt64(Int32.max)))))
      if r < 0 { if errno == EINTR { continue } else { return .failure(.pollFailed(errno)) } }
      if r == 0 { continue }
      let n = readRetry(fd, into: &buf, maxCount: lim - rx.count)
      if n < 0 { if errno == EAGAIN { continue } else { return .failure(.readFailed(errno)) } }
      if n == 0 { return .failure(.eof) }
      rx.append(contentsOf: buf[0..<n])
    }
  }
  static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { raw in
      guard let base = raw.baseAddress else { return true }
      var off = 0
      while off < raw.count {
        let n = Darwin.write(fd, base + off, raw.count - off)
        if n > 0 { off += n }
        else if n < 0 && errno == EINTR { continue }
        else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
          var p = pfd(fd, POLLOUT)
          if poll(&p, 1, -1) < 0 && errno != EINTR { return false }
        } else { return false }
      }
      return true
    }
  }
}
