import Foundation
import Security

public struct LineFramer: Sendable {
    public enum Event: Sendable, Equatable { case line(Data), tooLong }
    private let maxLineBytes: Int
    private var buffer = Data(), discarding = false
    public init(maxLineBytes: Int) { self.maxLineBytes = max(0, maxLineBytes) }

    public mutating func append(_ data: Data) -> [Event] {
        var events: [Event] = [], start = data.startIndex
        let limit = maxLineBytes + 1
        while start < data.endIndex {
            let nl = data[start...].firstIndex(of: 0x0A)
            let chunk = data[start..<(nl ?? data.endIndex)]
            start = nl.map { data.index(after: $0) } ?? data.endIndex
            if discarding {
                if nl != nil { discarding = false }
                continue
            }
            if buffer.count + chunk.count > limit {
                events.append(.tooLong)
                buffer.removeAll()
                if nl == nil { discarding = true }
                continue
            }
            buffer.append(chunk)
            guard nl != nil else { continue }
            var line = buffer
            buffer.removeAll(keepingCapacity: true)
            if line.last == 0x0D { line.removeLast() }
            if line.count > maxLineBytes { events.append(.tooLong) } else if !line.isEmpty { events.append(.line(Data(line))) }
        }
        return events
    }
}

public enum MCPToken {
    public enum Failure: Error, Equatable { case randomSourceUnavailable(Int32) }
    public static func generate() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw Failure.randomSourceUnavailable(status) }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
    public static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let lhs = Array(a.utf8), rhs = Array(b.utf8)
        return lhs.count == rhs.count && zip(lhs, rhs).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

public struct MCPHello: Codable, Equatable, Sendable {
    public var token, client: String, protocolVersion: Int
    private struct Envelope: Decodable { var hello: MCPHello }
    public init(token: String, client: String, protocolVersion: Int) { (self.token, self.client, self.protocolVersion) = (token, client, protocolVersion) }
    public func line() -> Data { (try? JSONValue.object(["hello": ["token": .string(token), "client": .string(client), "protocolVersion": .int(protocolVersion)]]).encoded()) ?? Data() }
    public static func parse(line: Data) -> MCPHello? { try? JSONDecoder().decode(Envelope.self, from: line).hello }
}

public struct MCPHandshake: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public var version: Int, pid: Int32, socketPath, token: String, startedAt: Date
    public init(version: Int, pid: Int32, socketPath: String, token: String, startedAt: Date) {
        (self.version, self.pid, self.socketPath, self.token, self.startedAt) = (version, pid, socketPath, token, startedAt)
    }
}

public enum MCPPaths {
    public static let handshakeFileName = "mcp-handshake.json", socketFileName = "mcp.sock", maxSocketPathBytes = 103
    public static func standardDirectory(applicationSupport: URL, appName: String) -> URL {
        applicationSupport.appendingPathComponent(appName, isDirectory: true).appendingPathComponent("MCP", isDirectory: true)
    }
    public static func isolatedDirectory(root: URL) -> URL { root }
    public static func handshakeURL(in directory: URL) -> URL { directory.appendingPathComponent(handshakeFileName, isDirectory: false) }
    public static func socketURL(in directory: URL) -> URL { directory.appendingPathComponent(socketFileName, isDirectory: false) }
    public static func fitsSocketPath(_ url: URL) -> Bool {
        url.path.utf8.count <= maxSocketPathBytes && url.withUnsafeFileSystemRepresentation { $0.map { strlen($0) } ?? Int.max } <= maxSocketPathBytes
    }
}

public enum HandshakeFile {
    public enum Failure: Error, Equatable { case missing, notOwnedByUser, tooPermissive, tooLarge, malformed, unsupportedVersion }
    static let maxFileBytes = 4096
    private static func posix(_ code: Int32 = errno) -> POSIXError { POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }

    public static func write(_ handshake: MCPHandshake, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        var isDir: ObjCBool = false
        if !FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard chmod(dir.path, 0o700) == 0 else { throw posix() }
        }
        let enc = JSONEncoder()
        (enc.outputFormatting, enc.dateEncodingStrategy) = ([.sortedKeys, .withoutEscapingSlashes], .iso8601)
        let payload = try enc.encode(handshake), temp = dir.appendingPathComponent(".\(MCPPaths.handshakeFileName).\(UUID().uuidString).tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posix() }
        var committed = false
        defer { if !committed { unlink(temp.path) } }
        guard fchmod(fd, 0o600) == 0, UnixSocket.writeAll(fd, payload), fsync(fd) == 0 else {
            let code = errno
            close(fd)
            throw posix(code)
        }
        guard close(fd) == 0, rename(temp.path, url.path) == 0 else { throw posix() }
        committed = true
    }

    public static func read(at url: URL) throws -> MCPHandshake {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            throw switch errno { case ENOENT, ENOTDIR: Failure.missing case EACCES, EPERM: Failure.notOwnedByUser default: Failure.malformed }
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw Failure.malformed }
        guard info.st_uid == geteuid() else { throw Failure.notOwnedByUser }
        guard (info.st_mode & 0o077) == 0 else { throw Failure.tooPermissive }
        guard info.st_size <= off_t(maxFileBytes) else { throw Failure.tooLarge }
        var data = Data(), chunk = [UInt8](repeating: 0, count: 1024)
        while data.count <= maxFileBytes {
            let n = UnixSocket.readRetry(fd, into: &chunk, maxCount: chunk.count)
            if n < 0 { throw Failure.malformed }
            if n == 0 { break }
            data.append(chunk, count: n)
        }
        guard data.count <= maxFileBytes else { throw Failure.tooLarge }
        guard let version = (try? JSONValue.parse(data))?["version"]?.intValue else { throw Failure.malformed }
        guard version == MCPHandshake.currentVersion else { throw Failure.unsupportedVersion }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let h = try? dec.decode(MCPHandshake.self, from: data), h.token.utf8.count == 64,
            h.token.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) })
        else { throw Failure.malformed }
        return h
    }

    public static func remove(at url: URL) { unlink(url.path) }
}

public enum UnixSocket {
    public enum Failure: Error, Equatable { case pathTooLong, connectFailed(Int32), listenFailed(Int32), bindFailed(Int32) }
    public enum LineReadError: Error, Equatable, Sendable { case tooLong, timedOut, eof, pollFailed(Int32), readFailed(Int32) }

    public static func address(for path: String) throws -> sockaddr_un {
        let bytes = Array(path.utf8)
        guard bytes.count <= MCPPaths.maxSocketPathBytes else { throw Failure.pathTooLong }
        guard !bytes.contains(0) else { throw Failure.connectFailed(EINVAL) }
        var addr = sockaddr_un()
        (addr.sun_family, addr.sun_len) = (sa_family_t(AF_UNIX), UInt8(MemoryLayout<sockaddr_un>.size))
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            for (i, b) in bytes.enumerated() { dst[i] = b }
            dst[bytes.count] = 0
        }
        return addr
    }

    public static func connect(path: String) throws -> Int32 {
        var addr = try address(for: path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.connectFailed(errno) }
        var keep = false, on: Int32 = 1
        defer { if !keep { close(fd) } }
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0,
            withUnsafePointer(to: &addr, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0 } })
        else { throw Failure.connectFailed(errno) }
        keep = true
        return fd
    }

    public static func makeWakePipe() -> (read: Int32, write: Int32)? {
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { return nil }
        for fd in fds {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        }
        return (fds[0], fds[1])
    }

    public static func readRetry(_ fd: Int32, into buf: inout [UInt8], maxCount: Int) -> Int {
        while true {
            let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, maxCount) }
            if n < 0 && errno == EINTR { continue }
            return n
        }
    }

    public static func readTimedLine(fd: Int32, maxLineBytes: Int, deadlineUptimeNs: UInt64) -> Result<(line: Data, leftover: Data), LineReadError> {
        let limit = maxLineBytes + 1
        var received = Data(), buf = [UInt8](repeating: 0, count: limit)
        while true {
            if let nl = received.firstIndex(of: 0x0A) {
                var line = received[received.startIndex..<nl]
                if line.last == 0x0D { line = line.dropLast() }
                return line.count <= maxLineBytes ? .success((Data(line), Data(received[received.index(after: nl)...]))) : .failure(.tooLong)
            }
            guard received.count < limit else { return .failure(.tooLong) }
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadlineUptimeNs else { return .failure(.timedOut) }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, max(1, Int32(min((deadlineUptimeNs - now) / 1_000_000 + 1, UInt64(Int32.max)))))
            if ready < 0 { if errno == EINTR { continue } else { return .failure(.pollFailed(errno)) } }
            if ready == 0 { continue }
            let n = readRetry(fd, into: &buf, maxCount: limit - received.count)
            if n < 0 { if errno == EAGAIN { continue } else { return .failure(.readFailed(errno)) } }
            if n == 0 { return .failure(.eof) }
            received.append(contentsOf: buf[0..<n])
        }
    }

    public static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, base + off, raw.count - off)
                if n > 0 { off += n }
                else if n < 0 && errno == EINTR { continue }
                else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    if poll(&pfd, 1, -1) < 0 && errno != EINTR { return false }
                } else { return false }
            }
            return true
        }
    }
}
