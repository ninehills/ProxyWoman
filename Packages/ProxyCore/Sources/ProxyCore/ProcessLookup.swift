import Darwin
import FlowStore
import NIOCore
import NIOPosix
import os

public struct ProcessLookup: Sendable {
    public var lookup: @Sendable (_ clientPort: Int, _ proxyPort: Int) -> ClientApp?
    public var lookupAll: @Sendable (_ clientPorts: Set<Int>, _ proxyPort: Int) -> [Int: ClientApp]
    public init(lookup: @escaping @Sendable (_ clientPort: Int, _ proxyPort: Int) -> ClientApp?) {
        self.lookup = lookup
        self.lookupAll = { ports, proxy in Dictionary(uniqueKeysWithValues: ports.compactMap { p in lookup(p, proxy).map { (p, $0) } }) }
    }
    public init(lookup: @escaping @Sendable (_ clientPort: Int, _ proxyPort: Int) -> ClientApp?,
                lookupAll: @escaping @Sendable (_ clientPorts: Set<Int>, _ proxyPort: Int) -> [Int: ClientApp]) {
        (self.lookup, self.lookupAll) = (lookup, lookupAll)
    }
    public static let live = ProcessLookup(lookup: { liveLookupAll([$0], $1)[$0] }, lookupAll: liveLookupAll)
    public static let none = ProcessLookup(lookup: { _, _ in nil }, lookupAll: { _, _ in [:] })
    @Sendable private static func liveLookupAll(_ clientPorts: Set<Int>, _ proxyPort: Int) -> [Int: ClientApp] {
        guard let foreign = UInt16(exactly: proxyPort) else { return [:] }
        let locals = Set(clientPorts.compactMap { UInt16(exactly: $0) })
        guard !locals.isEmpty else { return [:] }
        return Dictionary(uniqueKeysWithValues: LibprocScanner.findOwners(localPorts: locals, foreignPort: foreign).map { (Int($0.key), $0.value) })
    }
    public static func appName(fromExecutablePath path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        for suffix in [".app", ".xpc"] {
            if let match = parts.first(where: { $0.count > suffix.count && $0.hasSuffix(suffix) }) { return String(match.dropLast(suffix.count)) }
        }
        return parts.last.map(String.init) ?? path
    }
}

private enum LibprocScanner {
    static func findOwners(localPorts: Set<UInt16>, foreignPort: UInt16) -> [UInt16: ClientApp] {
        var owners: [UInt16: ClientApp] = [:], fds: [proc_fdinfo] = [], info = socket_fdinfo()
        let pidCount = Int(proc_listallpids(nil, 0))
        guard pidCount > 0 else { return owners }
        var pids = [pid_t](repeating: 0, count: pidCount + 64)
        let filled = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride)))
        guard filled > 0 else { return owners }
        let fdStride = MemoryLayout<proc_fdinfo>.stride, sockSize = Int32(MemoryLayout<socket_fdinfo>.stride)
        for pid in pids[0..<min(filled, pids.count)] where pid > 0 {
            let needed = Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0))
            guard needed > 0 else { continue }
            let cap = needed / fdStride + 8
            if fds.count < cap { fds = [proc_fdinfo](repeating: proc_fdinfo(), count: cap) }
            let bytes = Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * fdStride)))
            guard bytes > 0 else { continue }
            for i in 0..<min(bytes / fdStride, fds.count) where fds[i].proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
                guard proc_pidfdinfo(pid, fds[i].proc_fd, PROC_PIDFDSOCKETINFO, &info, sockSize) == sockSize else { continue }
                let soi = info.psi
                guard soi.soi_kind == SOCKINFO_TCP, soi.soi_family == AF_INET || soi.soi_family == AF_INET6 else { continue }
                let tcp = soi.soi_proto.pri_tcp.tcpsi_ini, local = UInt16(truncatingIfNeeded: tcp.insi_lport).bigEndian
                guard UInt16(truncatingIfNeeded: tcp.insi_fport).bigEndian == foreignPort, localPorts.contains(local), owners[local] == nil else { continue }
                owners[local] = makeClientApp(pid: pid)
                if owners.count == localPorts.count { return owners }
            }
        }
        return owners
    }
    private static func makeClientApp(pid: pid_t) -> ClientApp {
        var buf = [CChar](repeating: 0, count: 4096)
        func decode() -> String { String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) }
        if proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 {
            let path = decode()
            return ClientApp(pid: pid, name: ProcessLookup.appName(fromExecutablePath: path), executablePath: path)
        }
        return ClientApp(pid: pid, name: proc_name(pid, &buf, UInt32(buf.count)) > 0 ? decode() : "pid \(pid)", executablePath: nil)
    }
}

final class ClientLookupBatcher: Sendable {
    private struct Waiter: Sendable { var clientPort: Int, proxyPort: Int, promise: EventLoopPromise<ClientApp?> }
    private let processLookup: ProcessLookup, threadPool: NIOThreadPool
    private let state = OSAllocatedUnfairLock(initialState: (waiting: [Waiter](), scanning: false))
    init(processLookup: ProcessLookup, threadPool: NIOThreadPool) { (self.processLookup, self.threadPool) = (processLookup, threadPool) }
    func lookup(clientPort: Int, proxyPort: Int, on eventLoop: EventLoop) -> EventLoopFuture<ClientApp?> {
        let promise = eventLoop.makePromise(of: ClientApp?.self)
        let startScan = state.withLock { s -> Bool in
            s.waiting.append(Waiter(clientPort: clientPort, proxyPort: proxyPort, promise: promise))
            guard !s.scanning else { return false }
            s.scanning = true
            return true
        }
        if startScan {
            threadPool.submit { workState in
                while let batch = self.state.withLock({ s -> [Waiter]? in
                    guard !s.waiting.isEmpty else {
                        s.scanning = false
                        return nil
                    }
                    defer { s.waiting.removeAll() }
                    return s.waiting
                }) {
                    if case .active = workState {
                        for (proxyPort, waiters) in Dictionary(grouping: batch, by: \.proxyPort) {
                            let owners = self.processLookup.lookupAll(Set(waiters.map(\.clientPort)), proxyPort)
                            waiters.forEach { $0.promise.succeed(owners[$0.clientPort]) }
                        }
                    } else { batch.forEach { $0.promise.succeed(nil) } }
                }
            }
        }
        return promise.futureResult
    }
}
