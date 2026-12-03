import Foundation
import os

public struct StdioRelay: Sendable {
    public static let appUnavailableMessage = "ProxyWoman is not running, or MCP is not enabled in ProxyWoman Settings."
    public static let connectionClosedMessage = "ProxyWoman closed the connection."
    public static let clientName = "proxywoman-mcp"
    public static let maxInputLineBytes = 1_048_576
    static let maxServerLineBytes = 8 * 1024 * 1024

    let handshakeURL: URL
    let input, output, helloTimeoutMilliseconds, drainTimeoutMilliseconds: Int32
    let log: @Sendable (String) -> Void
    let connect: @Sendable (String) throws -> Int32
    var forwardWrite: @Sendable (Int32, Data) -> Bool = UnixSocket.writeAll

    public init(
        handshakeURL: URL, input: Int32, output: Int32, log: @escaping @Sendable (String) -> Void,
        connect: @escaping @Sendable (String) throws -> Int32 = UnixSocket.connect(path:),
        helloTimeoutMilliseconds: Int32 = 3000, drainTimeoutMilliseconds: Int32 = 5000
    ) {
        (self.handshakeURL, self.input, self.output, self.log, self.connect, self.helloTimeoutMilliseconds, self.drainTimeoutMilliseconds)
            = (handshakeURL, input, output, log, connect, helloTimeoutMilliseconds, drainTimeoutMilliseconds)
    }
    public func run() -> Int32 { RelaySession(self).run() }
}

private final class RelayLink: @unchecked Sendable {
    let fd: Int32, finished = DispatchSemaphore(value: 0)
    init(fd: Int32) { self.fd = fd }
    deinit { close(fd) }
    func shutdownBoth() { shutdown(fd, SHUT_RDWR) }
}

private final class RelaySession: @unchecked Sendable {
    private struct Unavailable: Error { let message: String }
    private let cfg: StdioRelay, cond = NSCondition()
    private var link, lastLink: RelayLink?, pending: [JSONRPCID] = []
    private let outState = OSAllocatedUnfairLock(initialState: (broken: false, finished: false))
    private var wakeRead: Int32 = -1, wakeWrite: Int32 = -1

    init(_ cfg: StdioRelay) { self.cfg = cfg }
    private var isOutputBroken: Bool { outState.withLock { $0.broken } }
    private func withState<T>(_ body: () -> T) -> T {
        cond.lock()
        defer { cond.unlock() }
        return body()
    }

    func run() -> Int32 {
        _ = fcntl(cfg.output, F_SETNOSIGPIPE, 1)
        guard let wake = UnixSocket.makeWakePipe() else {
            cfg.log("cannot create wake pipe: errno \(errno)")
            return 1
        }
        (wakeRead, wakeWrite) = wake
        defer {
            outState.withLock { $0.finished = true }
            close(wake.read)
            close(wake.write)
        }
        var framer = LineFramer(maxLineBytes: StdioRelay.maxInputLineBytes), buf = [UInt8](repeating: 0, count: 65_536), status: Int32 = 0
        loop: while !isOutputBroken {
            var fds = [pollfd(fd: cfg.input, events: Int16(POLLIN), revents: 0), pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0)]
            let ready = poll(&fds, 2, -1)
            if ready < 0 {
                if errno == EINTR { continue }
                cfg.log("poll failed: errno \(errno)")
                status = 1
                break
            }
            if fds[1].revents != 0 {
                var scratch = [UInt8](repeating: 0, count: 64)
                while UnixSocket.readRetry(wakeRead, into: &scratch, maxCount: 64) > 0 {}
                continue
            }
            guard fds[0].revents != 0 else { continue }
            let n = UnixSocket.readRetry(cfg.input, into: &buf, maxCount: buf.count)
            if n < 0 {
                if errno == EAGAIN { continue }
                cfg.log("stdin read failed: errno \(errno)")
                status = 1
                break
            }
            if n == 0 { break }
            for event in framer.append(Data(buf[0..<n])) {
                switch event {
                case .tooLong:
                    cfg.log("dropped an input line longer than \(StdioRelay.maxInputLineBytes) bytes")
                    _ = writeOutput(JSONRPCOutbound.error(id: nil, .invalidRequest("Request line exceeds the 1 MiB limit.")))
                case .line(let line): process(line)
                }
                if isOutputBroken { break loop }
            }
        }
        if !isOutputBroken {
            let deadline = Date(timeIntervalSinceNow: TimeInterval(cfg.drainTimeoutMilliseconds) / 1000)
            withState {
                while link != nil && !pending.isEmpty {
                    if !cond.wait(until: deadline) {
                        cfg.log("gave up waiting for \(pending.count) unanswered request(s)")
                        return
                    }
                }
            }
        }
        let (cur, last) = withState { () -> (RelayLink?, RelayLink?) in
            let p = (link, lastLink)
            (link, pending) = (nil, [])
            return p
        }
        cur?.shutdownBoth()
        _ = last?.finished.wait(timeout: .now() + 2)
        return isOutputBroken ? 1 : status
    }

    private func process(_ line: Data) {
        var parsed = JSONRPCInbound.parse(line: line)
        if case .invalid = parsed, let obj = try? JSONValue.parse(line), obj.objectValue != nil, obj["method"] == nil, obj["result"] != nil || obj["error"] != nil {
            parsed = .notification(method: "", params: nil)
        }
        let id: JSONRPCID? = switch parsed { case .request(let r, _, _): r case .invalid(let i, _): i case .notification: nil }
        for _ in 0..<2 {
            let link: RelayLink
            do { link = try withState { self.link } ?? connectNew() }
            catch let err as Unavailable {
                replyUnavailable(parsed, message: err.message)
                return
            } catch {
                replyUnavailable(parsed, message: StdioRelay.appUnavailableMessage)
                return
            }
            guard withState({
                guard self.link === link else { return false }
                if let id { pending.append(id) }
                return true
            }) else { continue }
            if cfg.forwardWrite(link.fd, line + Data([0x0A])) { return }
            cfg.log("write to the ProxyWoman socket failed")
            let stillPending = withState {
                guard let id else { return true }
                guard let idx = pending.firstIndex(of: id) else { return false }
                pending.remove(at: idx)
                cond.broadcast()
                return true
            }
            guard stillPending else { return }
            retire(link, message: StdioRelay.connectionClosedMessage)
        }
        replyUnavailable(parsed, message: StdioRelay.appUnavailableMessage)
    }

    private func replyUnavailable(_ parsed: JSONRPCInbound, message: String) {
        switch parsed {
        case .request(let id, _, _): _ = writeOutput(JSONRPCOutbound.error(id: id, .appUnavailable(message)))
        case .invalid(let id, let err): _ = writeOutput(JSONRPCOutbound.error(id: id, err))
        case .notification: cfg.log("dropped a line that needs no reply: ProxyWoman unavailable")
        }
    }

    private func retire(_ link: RelayLink, message: String) {
        let orphaned: [JSONRPCID]? = withState {
            guard self.link === link else { return nil }
            let copy = pending
            (self.link, pending) = (nil, [])
            cond.broadcast()
            return copy
        }
        guard let orphaned else { return }
        link.shutdownBoth()
        orphaned.forEach { _ = writeOutput(JSONRPCOutbound.error(id: $0, .appUnavailable(message))) }
    }

    private func writeOutput(_ line: Data) -> Bool {
        outState.withLock { s in
            guard !s.broken, !s.finished else { return false }
            if UnixSocket.writeAll(cfg.output, line + Data([0x0A])) { return true }
            s.broken = true
            cfg.log("stdout is closed; stopping")
            var b: UInt8 = 1
            _ = write(wakeWrite, &b, 1)
            return false
        }
    }

    private func connectNew() throws(Unavailable) -> RelayLink {
        let base = StdioRelay.appUnavailableMessage
        func fail(_ logMsg: String, _ userMsg: String? = nil) -> Unavailable {
            cfg.log(logMsg)
            return Unavailable(message: userMsg ?? base)
        }
        let handshake: MCPHandshake
        do { handshake = try HandshakeFile.read(at: cfg.handshakeURL) }
        catch let f as HandshakeFile.Failure { throw fail("handshake file \(cfg.handshakeURL.path) rejected: \(f)", f == .missing ? base : "\(base) (handshake file: \(f))") }
        catch { throw fail("handshake file \(cfg.handshakeURL.path) unreadable: \(error)") }
        let fd: Int32
        do { fd = try cfg.connect(handshake.socketPath) }
        catch { throw fail("cannot connect to \(handshake.socketPath): \(error)") }
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let link = RelayLink(fd: fd)
        let hello = MCPHello(token: handshake.token, client: StdioRelay.clientName, protocolVersion: 1).line() + Data([0x0A])
        guard UnixSocket.writeAll(fd, hello) else { throw fail("cannot send hello to \(handshake.socketPath)") }
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, cfg.helloTimeoutMilliseconds)) * 1_000_000
        let leftover: Data
        switch UnixSocket.readTimedLine(fd: fd, maxLineBytes: 4096, deadlineUptimeNs: deadline) {
        case .success(let pair) where (try? JSONValue.parse(pair.line))?["ok"]?.boolValue == true: leftover = pair.leftover
        case .success: throw fail("the server refused the hello")
        case .failure(let err): throw fail("hello failed: \(err)")
        }
        withState { (self.link, lastLink) = (link, link) }
        let thread = Thread { [self] in readSocket(link, initial: leftover) }
        thread.name = "proxywoman-mcp.socket-reader"
        thread.start()
        return link
    }

    private func readSocket(_ link: RelayLink, initial: Data) {
        var framer = LineFramer(maxLineBytes: StdioRelay.maxServerLineBytes), healthy = deliver(framer.append(initial), from: link)
        var buf = [UInt8](repeating: 0, count: 65_536)
        while healthy {
            let n = UnixSocket.readRetry(link.fd, into: &buf, maxCount: buf.count)
            if n < 0 { cfg.log("socket read failed: errno \(errno)") }
            if n <= 0 { break }
            healthy = deliver(framer.append(Data(buf[0..<n])), from: link)
        }
        retire(link, message: StdioRelay.connectionClosedMessage)
        cfg.log("connection to ProxyWoman closed")
        link.finished.signal()
    }

    private func deliver(_ events: [LineFramer.Event], from link: RelayLink) -> Bool {
        for event in events {
            switch event {
            case .tooLong:
                cfg.log("dropping the connection: the server sent an oversized line")
                return false
            case .line(let line):
                if withState({ !pending.isEmpty }), let v = try? JSONValue.parse(line), v["method"] == nil {
                    let id: JSONRPCID? = switch v["id"] { case .int(let n): .int(n) case .string(let s): .string(s) default: nil }
                    if let id {
                        withState {
                            guard self.link === link, let idx = pending.firstIndex(of: id) else { return }
                            pending.remove(at: idx)
                            cond.broadcast()
                        }
                    }
                }
                if !writeOutput(line) { return false }
            }
        }
        return true
    }
}
