import Foundation
import MCPWire
import os

public final class MCPSocketServer: Sendable {
    public struct Configuration: Sendable {
        public var directory: URL, createsDirectory: Bool
        public var maxConnections = 8, maxLineBytes = 1_048_576
        public var helloTimeout: Duration = .seconds(3)
        public init(directory: URL, createsDirectory: Bool) { (self.directory, self.createsDirectory) = (directory, createsDirectory) }
    }

    public enum StartFailure: Error, Equatable {
        case pathTooLong, directoryUnsafe, directoryFailed(Int32), bindFailed(Int32), tokenFailed, alreadyRunning, handshakeFailed(Int32)
    }

    static let acknowledgement = Data(#"{"ok":true}"#.utf8) + Data([0x0A])
    static let helloProtocolVersion = 1, maxHelloBytes = 4096, listenBacklog: Int32 = 8, bindUmask: mode_t = 0o077
    static let oversizeLineMessage = "Request line exceeds the size limit.", stagingPrefix = ".mcpb.", stagedSocketName = "s"
    static let handshakeTempPrefix = "." + MCPPaths.handshakeFileName + ".", handshakeTempSuffix = ".tmp"
    private static let umaskLock = NSLock()

    let configuration: Configuration, calls: SocketCalls
    let makeSession: @Sendable () -> MCPSession, peerCheck: @Sendable (Int32) -> Bool
    private let makeToken: @Sendable () throws -> String, lifecycle = NSLock()
    private let current = OSAllocatedUnfairLock<ServerRun?>(initialState: nil), stopping = OSAllocatedUnfairLock<[ServerRun]>(initialState: [])

    public convenience init(configuration: Configuration, makeSession: @escaping @Sendable () -> MCPSession) {
        self.init(configuration: configuration, makeSession: makeSession, peerCheck: Self.peerIsCurrentUser)
    }

    init(
        configuration: Configuration, makeSession: @escaping @Sendable () -> MCPSession,
        peerCheck: @escaping @Sendable (Int32) -> Bool, makeToken: @escaping @Sendable () throws -> String = MCPToken.generate, calls: SocketCalls = SocketCalls()
    ) {
        (self.configuration, self.makeSession, self.peerCheck, self.makeToken, self.calls) = (configuration, makeSession, peerCheck, makeToken, calls)
    }

    deinit {
        beginStop()
        let runs = stopping.withLock { $0 }
        if !runs.isEmpty { DispatchQueue.global(qos: .utility).async { runs.forEach { $0.threads.wait() } } }
    }

    static func peerIsCurrentUser(_ fd: Int32) -> Bool {
        var uid: uid_t = 0, gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 && uid == geteuid()
    }

    public var isRunning: Bool { current.withLock { $0 }.map { !$0.isShutDown } ?? false }
    public var connectionCount: Int { current.withLock { $0 }?.count ?? 0 }
    var token: String { current.withLock { $0 }.flatMap { $0.isShutDown ? nil : $0.token } ?? "" }
    func waitForConnectionCount(_ expected: Int, timeout: Duration) -> Bool { current.withLock { $0 }?.waitForCount(expected, timeout: timeout) ?? (expected == 0) }

    static func currentUmask() -> mode_t {
        umaskLock.lock()
        defer { umaskLock.unlock() }
        let mask = umask(0o022)
        umask(mask)
        return mask
    }

    public func start() throws {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        if let active = current.withLock({ $0 }) {
            guard active.isShutDown else { throw StartFailure.alreadyRunning }
            retire(active)
        }
        let dir = configuration.directory, socketURL = MCPPaths.socketURL(in: dir), socketPath = socketURL.path, handshakeURL = MCPPaths.handshakeURL(in: dir)
        guard MCPPaths.fitsSocketPath(socketURL) else { throw StartFailure.pathTooLong }
        let dirMode = try Self.prepareDirectory(dir, creates: configuration.createsDirectory)
        try Self.clearSocketPath(socketPath, connect: calls.connect)
        Self.sweepLeftovers(in: dir.path)
        let listener = try Self.bindListening(socketPath: socketPath, directory: dir.path, othersCanTraverse: dirMode & 0o077 != 0, bind: calls.bind)
        var published = false
        defer {
            if !published {
                listener.close()
                Self.removeIfSame(socketPath, listener.socketIdentity)
            }
        }
        let token: String
        do { token = try makeToken() } catch { throw StartFailure.tokenFailed }
        let handshakeID: FileIdentity?
        do {
            try HandshakeFile.write(MCPHandshake(version: MCPHandshake.currentVersion, pid: getpid(), socketPath: socketPath, token: token, startedAt: Date()), to: handshakeURL)
            handshakeID = FileIdentity(path: handshakeURL.path)
        } catch {
            Self.removeHandshake(at: handshakeURL.path, identity: nil, token: token)
            throw StartFailure.handshakeFailed((error as? POSIXError)?.code.rawValue ?? EIO)
        }
        let run = ServerRun(token: token, cfg: configuration, makeSession: makeSession, peerCheck: peerCheck, accept: calls.accept, listener: listener, pub: (socketPath, listener.socketIdentity, handshakeURL.path, handshakeID))
        run.spawn("ProxyWoman.MCP.accept") { run.acceptLoop() }
        current.withLock { $0 = run }
        published = true
    }

    public func beginStop() {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        guard let active = current.withLock({ $0 }) else { return }
        retire(active)
        active.listener.wake()
        active.shutDown()
    }

    public func waitUntilStopped() {
        let runs = stopping.withLock { $0 }
        runs.forEach { $0.threads.wait() }
        stopping.withLock { list in list.removeAll { run in runs.contains { $0 === run } } }
    }

    public func stop() {
        beginStop()
        waitUntilStopped()
    }

    private func retire(_ active: ServerRun) {
        current.withLock { $0 = nil }
        stopping.withLock { $0.append(active) }
    }

    private static func prepareDirectory(_ directory: URL, creates: Bool) throws -> mode_t {
        let path = directory.path
        var info = stat()
        if lstat(path, &info) != 0 {
            guard errno == ENOENT else { throw StartFailure.directoryFailed(errno) }
            guard creates else { throw StartFailure.directoryUnsafe }
            var missing: [String] = [], ancestor = directory.deletingLastPathComponent()
            while ancestor.path != "/", !ancestor.path.isEmpty, lstatInfo(ancestor.path) == nil, errno == ENOENT {
                missing.append(ancestor.path)
                ancestor = ancestor.deletingLastPathComponent()
            }
            for p in missing.reversed() where mkdir(p, 0o777) != 0 && errno != EEXIST { throw StartFailure.directoryFailed(errno) }
            if mkdir(path, 0o700) != 0 && errno != EEXIST { throw StartFailure.directoryFailed(errno) }
        }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw [ELOOP, ENOTDIR, ENOENT].contains(errno) ? StartFailure.directoryUnsafe : StartFailure.directoryFailed(errno) }
        defer { close(fd) }
        guard fstat(fd, &info) == 0 else { throw StartFailure.directoryFailed(errno) }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else { throw StartFailure.directoryUnsafe }
        if creates && info.st_mode & 0o7777 != 0o700 {
            guard fchmod(fd, 0o700) == 0 else { throw StartFailure.directoryFailed(errno) }
            guard fstat(fd, &info) == 0, info.st_mode & 0o7777 == 0o700 else { throw StartFailure.directoryUnsafe }
        }
        return info.st_mode & 0o7777
    }

    private static func clearSocketPath(_ path: String, connect: @Sendable (String) throws -> Int32) throws {
        guard let info = lstatInfo(path) else {
            if errno == ENOENT { return }
            throw StartFailure.directoryFailed(errno)
        }
        guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid() else { throw StartFailure.directoryUnsafe }
        do {
            close(try connect(path))
            throw StartFailure.alreadyRunning
        } catch let f as UnixSocket.Failure {
            switch f {
            case .connectFailed(ECONNREFUSED), .connectFailed(ENOENT): break
            case .connectFailed(EAGAIN), .connectFailed(ETIMEDOUT): throw StartFailure.alreadyRunning
            case .connectFailed(let c), .bindFailed(let c), .listenFailed(let c): throw StartFailure.bindFailed(c)
            case .pathTooLong: throw StartFailure.pathTooLong
            }
        } catch let f as StartFailure { throw f }
        catch { throw StartFailure.bindFailed(EIO) }
        guard removeIfSame(path, FileIdentity(info)) else { throw StartFailure.directoryUnsafe }
    }

    private static func sweepLeftovers(in directory: String) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [] {
            let path = directory + "/" + name
            guard let info = lstatInfo(path), info.st_uid == geteuid() else { continue }
            if name.hasPrefix(handshakeTempPrefix), name.hasSuffix(handshakeTempSuffix), name.count > handshakeTempPrefix.count + handshakeTempSuffix.count, info.st_mode & S_IFMT == S_IFREG {
                unlink(path)
            } else if name.hasPrefix(stagingPrefix), info.st_mode & S_IFMT == S_IFDIR {
                let inner = path + "/" + stagedSocketName
                if let i = lstatInfo(inner), i.st_mode & S_IFMT == S_IFSOCK, i.st_uid == geteuid() { unlink(inner) }
                rmdir(path)
            }
        }
    }

    private static func bindListening(socketPath: String, directory: String, othersCanTraverse: Bool, bind: @Sendable (Int32, sockaddr_un) -> Int32) throws -> SocketListener {
        var stagingDir: String?, bindPath = socketPath
        if othersCanTraverse {
            var tpl = Array((directory + "/" + stagingPrefix + "XXXXXX").utf8CString)
            guard let created = mkdtemp(&tpl) else { throw StartFailure.bindFailed(errno) }
            let staging = String(cString: created)
            (stagingDir, bindPath) = (staging, staging + "/" + stagedSocketName)
        }
        defer {
            if let stagingDir {
                unlink(stagingDir + "/" + stagedSocketName)
                rmdir(stagingDir)
            }
        }
        if let stagingDir {
            guard let info = lstatInfo(stagingDir), info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else { throw StartFailure.directoryUnsafe }
        }
        let address: sockaddr_un
        do { address = try UnixSocket.address(for: bindPath) } catch { throw StartFailure.pathTooLong }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw StartFailure.bindFailed(errno) }
        var keep = false
        defer { if !keep { close(fd) } }
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else { throw StartFailure.bindFailed(errno) }
        umaskLock.lock()
        let prev = umask(bindUmask), bindError = bind(fd, address)
        umask(prev)
        umaskLock.unlock()
        guard bindError == 0 else { throw StartFailure.bindFailed(bindError) }
        guard fchmodat(AT_FDCWD, bindPath, 0o600, AT_SYMLINK_NOFOLLOW) == 0, let boundInfo = lstatInfo(bindPath), isPrivateSocket(boundInfo) else {
            if stagingDir == nil { removeIfSame(bindPath, lstatInfo(bindPath).map(FileIdentity.init)) }
            throw StartFailure.directoryUnsafe
        }
        let id = FileIdentity(boundInfo)
        guard listen(fd, listenBacklog) == 0 else {
            let code = errno
            if stagingDir == nil { removeIfSame(bindPath, id) }
            throw StartFailure.bindFailed(code)
        }
        if stagingDir != nil, renamex_np(bindPath, socketPath, UInt32(RENAME_EXCL)) != 0 { throw StartFailure.bindFailed(errno) }
        guard let finalInfo = lstatInfo(socketPath), isPrivateSocket(finalInfo), FileIdentity(finalInfo) == id else {
            removeIfSame(socketPath, id)
            throw StartFailure.directoryUnsafe
        }
        guard let wake = UnixSocket.makeWakePipe() else {
            let code = errno
            removeIfSame(socketPath, id)
            throw StartFailure.bindFailed(code)
        }
        keep = true
        return SocketListener(fd: fd, wakeRead: wake.read, wakeWrite: wake.write, socketIdentity: id)
    }

    private static func isPrivateSocket(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFSOCK && info.st_uid == geteuid() && info.st_mode & 0o7777 == 0o600
    }

    @discardableResult
    fileprivate static func removeIfSame(_ path: String, _ id: FileIdentity?) -> Bool {
        guard let id else { return false }
        guard let info = lstatInfo(path) else { return errno == ENOENT }
        return FileIdentity(info) == id && (unlink(path) == 0 || errno == ENOENT)
    }

    fileprivate static func removeHandshake(at path: String, identity: FileIdentity?, token: String) {
        if let identity { removeIfSame(path, identity) }
        else if let h = try? HandshakeFile.read(at: URL(fileURLWithPath: path)), MCPToken.constantTimeEqual(h.token, token) { unlink(path) }
    }

    fileprivate static func lstatInfo(_ path: String) -> stat? {
        var info = stat()
        return lstat(path, &info) == 0 ? info : nil
    }
}

struct SocketCalls: Sendable {
    var connect: @Sendable (String) throws -> Int32 = UnixSocket.connect(path:)
    var bind: @Sendable (Int32, sockaddr_un) -> Int32 = { fd, addr in
        var a = addr
        return withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } } == 0 ? 0 : errno
    }
    var accept: @Sendable (Int32) -> (fd: Int32, error: Int32) = {
        let fd = Darwin.accept($0, nil, nil)
        return fd >= 0 ? (fd, 0) : (-1, errno)
    }
}

private struct FileIdentity: Equatable, Sendable {
    var device: dev_t, inode: ino_t
    init(_ info: stat) { (device, inode) = (info.st_dev, info.st_ino) }
    init?(path: String) {
        guard let info = MCPSocketServer.lstatInfo(path) else { return nil }
        self.init(info)
    }
}

private final class SocketListener: Sendable {
    let fd, wakeRead: Int32, socketIdentity: FileIdentity
    private let wakeWrite: Int32, closed = OSAllocatedUnfairLock(initialState: false)
    init(fd: Int32, wakeRead: Int32, wakeWrite: Int32, socketIdentity: FileIdentity) { (self.fd, self.wakeRead, self.wakeWrite, self.socketIdentity) = (fd, wakeRead, wakeWrite, socketIdentity) }
    deinit { close() }
    func wake() {
        closed.withLock { c in
            guard !c else { return }
            var b: UInt8 = 1
            _ = Darwin.write(wakeWrite, &b, 1)
        }
    }
    func close() {
        closed.withLock { c in
            guard !c else { return }
            c = true
            for f in [fd, wakeRead, wakeWrite] { Darwin.close(f) }
        }
    }
}

private final class ServerConnection: Sendable {
    let id: Int, fd: Int32
    private let state = OSAllocatedUnfairLock(initialState: (closed: false, cancelled: false, call: Task<Void, Never>?.none))
    init(id: Int, fd: Int32) { (self.id, self.fd) = (id, fd) }
    deinit { close() }
    var isCancelled: Bool { state.withLock { $0.cancelled } }
    func cancel() {
        state.withLock { s -> Task<Void, Never>? in
            s.cancelled = true
            if !s.closed { shutdown(fd, SHUT_RDWR) }
            defer { s.call = nil }
            return s.call
        }?.cancel()
    }
    func begin(_ call: Task<Void, Never>) -> Bool {
        state.withLock { s in
            guard !s.cancelled else { return false }
            s.call = call
            return true
        }
    }
    func end() { state.withLock { $0.call = nil } }
    func close() {
        state.withLock { s in
            guard !s.closed else { return }
            s.closed = true
            shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }
}

private final class ServerRun: @unchecked Sendable {
    typealias Pub = (socketPath: String, socketID: FileIdentity, handshakePath: String, handshakeID: FileIdentity?)
    let token: String, cfg: MCPSocketServer.Configuration, listener: SocketListener, pub: Pub, threads = DispatchGroup()
    let makeSession: @Sendable () -> MCPSession, peerCheck: @Sendable (Int32) -> Bool, accept: @Sendable (Int32) -> (fd: Int32, error: Int32)
    private let cond = NSCondition()
    private var connections: [Int: ServerConnection] = [:], nextID = 0, accepting = true, shutDownStarted = false

    init(token: String, cfg: MCPSocketServer.Configuration, makeSession: @escaping @Sendable () -> MCPSession, peerCheck: @escaping @Sendable (Int32) -> Bool, accept: @escaping @Sendable (Int32) -> (fd: Int32, error: Int32), listener: SocketListener, pub: Pub) {
        (self.token, self.cfg, self.makeSession, self.peerCheck, self.accept, self.listener, self.pub) = (token, cfg, makeSession, peerCheck, accept, listener, pub)
    }

    func spawn(_ name: String, _ work: @escaping @Sendable () -> Void) {
        threads.enter()
        let thread = Thread { [threads] in
            work()
            threads.leave()
        }
        thread.name = name
        thread.start()
    }

    private func locked<T>(_ body: () -> T) -> T {
        cond.lock()
        defer { cond.unlock() }
        return body()
    }
    var count: Int { locked { connections.count } }
    var isShutDown: Bool { locked { shutDownStarted } }

    func waitForCount(_ expected: Int, timeout: Duration) -> Bool {
        let deadline = Date(timeIntervalSinceNow: Double(timeout / .milliseconds(1)) / 1000)
        return locked {
            while connections.count != expected { if !cond.wait(until: deadline) { return connections.count == expected } }
            return true
        }
    }

    func shutDown() {
        let open: [ServerConnection]? = locked {
            guard !shutDownStarted else { return nil }
            (shutDownStarted, accepting) = (true, false)
            return Array(connections.values)
        }
        guard let open else { return }
        MCPSocketServer.removeHandshake(at: pub.handshakePath, identity: pub.handshakeID, token: token)
        MCPSocketServer.removeIfSame(pub.socketPath, pub.socketID)
        open.forEach { $0.cancel() }
    }

    func acceptLoop() {
        var fatal = false
        while true {
            var fds = [pollfd(fd: listener.fd, events: Int16(POLLIN), revents: 0), pollfd(fd: listener.wakeRead, events: Int16(POLLIN), revents: 0)]
            let ready = poll(&fds, 2, -1)
            if ready < 0 {
                if errno == EINTR { continue }
                fatal = true
                break
            }
            if fds[1].revents != 0 { break }
            if fds[0].revents & Int16(POLLNVAL | POLLERR) != 0 {
                fatal = true
                break
            }
            guard fds[0].revents & Int16(POLLIN) != 0 else { continue }
            let accepted = accept(listener.fd)
            if accepted.fd < 0 {
                if [EINTR, EAGAIN, EWOULDBLOCK, ECONNABORTED].contains(accepted.error) { continue }
                if [EMFILE, ENFILE, ENOBUFS, ENOMEM].contains(accepted.error) {
                    var wake = pollfd(fd: listener.wakeRead, events: Int16(POLLIN), revents: 0)
                    if poll(&wake, 1, 100) > 0 { break }
                    continue
                }
                fatal = true
                break
            }
            admitAccepted(accepted.fd)
        }
        if fatal { shutDown() }
        listener.close()
    }

    private func admitAccepted(_ fd: Int32) {
        var on: Int32 = 1
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK) == 0,
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0,
            let conn: ServerConnection = locked({
                guard accepting, connections.count < cfg.maxConnections else { return nil }
                nextID += 1
                let c = ServerConnection(id: nextID, fd: fd)
                connections[nextID] = c
                cond.broadcast()
                return c
            })
        else {
            close(fd)
            return
        }
        let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ UInt64(max(0, Int64(cfg.helloTimeout / .nanoseconds(1))))
        spawn("ProxyWoman.MCP.connection") { [self] in serve(conn, helloDeadlineNs: deadlineNs) }
    }

    private func serve(_ conn: ServerConnection, helloDeadlineNs: UInt64) {
        defer {
            locked {
                connections[conn.id] = nil
                cond.broadcast()
            }
            conn.close()
        }
        guard peerCheck(conn.fd),
            case .success(let pair) = UnixSocket.readTimedLine(fd: conn.fd, maxLineBytes: MCPSocketServer.maxHelloBytes, deadlineUptimeNs: helloDeadlineNs),
            let hello = MCPHello.parse(line: pair.line), hello.protocolVersion == MCPSocketServer.helloProtocolVersion,
            MCPToken.constantTimeEqual(hello.token, token), UnixSocket.writeAll(conn.fd, MCPSocketServer.acknowledgement)
        else { return }
        let session = makeSession()
        var framer = LineFramer(maxLineBytes: cfg.maxLineBytes), buf = [UInt8](repeating: 0, count: 65_536)
        guard process(framer.append(pair.leftover), session: session, conn: conn) else { return }
        while true {
            let n = UnixSocket.readRetry(conn.fd, into: &buf, maxCount: buf.count)
            if n <= 0 || !process(framer.append(Data(buf[0..<n])), session: session, conn: conn) { return }
        }
    }

    private func process(_ events: [LineFramer.Event], session: MCPSession, conn: ServerConnection) -> Bool {
        for event in events {
            if conn.isCancelled { return false }
            let reply: Data?
            switch event {
            case .tooLong: reply = JSONRPCOutbound.error(id: nil, .invalidRequest(MCPSocketServer.oversizeLineMessage))
            case .line(let line):
                let answer = OSAllocatedUnfairLock<Data?>(initialState: nil), done = DispatchSemaphore(value: 0)
                let call = Task.detached {
                    let r = await session.handle(line: line)
                    answer.withLock { $0 = r }
                    done.signal()
                }
                if !conn.begin(call) { call.cancel() }
                done.wait()
                conn.end()
                reply = answer.withLock { $0 }
            }
            if let reply, !UnixSocket.writeAll(conn.fd, reply + Data([0x0A])) { return false }
        }
        return true
    }
}
