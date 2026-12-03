import Darwin
import FlowStore
import Foundation
import NIOCore
import NIOPosix
import os
import RulesEngine

public struct ExactBodySource: Sendable {
    public let size: Int64, trailers: [HeaderField]
    let lease: OwnedFileLease
    public func read(offset: Int64, maxBytes: Int) async throws -> Data { try await lease.read(offset: offset, maxBytes: min(maxBytes, 65_536)) }
    public func cancel() { lease.cancel() }
}

final class SpoolDirectoryOwner: Sendable {
    static let markerName = ".proxywoman-spool-owner"
    private let descriptor: OSAllocatedUnfairLock<Int32>
    private init(descriptor: Int32) { self.descriptor = .init(initialState: descriptor) }
    static func acquire(directory: URL, createMissing: Bool) throws -> SpoolDirectoryOwner {
        let dirFD = try openDirectory(directory, createMissing: createMissing)
        defer { close(dirFD) }
        let fd = openat(dirFD, markerName, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw OwnedFileError(.ioFailure, errno: errno) }
        do {
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw OwnedFileError(.ioFailure, errno: errno) }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_mode & 0o777 == 0o600, info.st_nlink == 1 else { throw OwnedFileError(.notRegularFile) }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw OwnedFileError(.ioFailure, errno: errno) }
            return SpoolDirectoryOwner(descriptor: fd)
        } catch {
            close(fd)
            throw error
        }
    }
    private static func openDirectory(_ directory: URL, createMissing: Bool) throws -> Int32 {
        let parts = directory.pathComponents
        guard parts.first == "/", parts.count > 1, parts.dropFirst().allSatisfy({ $0 != "." && $0 != ".." }) else { throw OwnedFileError(.invalidName) }
        var fd = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw OwnedFileError(.ioFailure, errno: errno) }
        do {
            var names = Array(parts.dropFirst())
            let systemVar = try names.first == "var" && isSystemVarAlias(rootFD: fd)
            if systemVar { names.replaceSubrange(0...0, with: ["private", "var"]) }
            for (i, name) in names.enumerated() {
                var child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if child < 0, errno == ENOENT, createMissing, !(systemVar && i < 2) {
                    if mkdirat(fd, name, 0o700) != 0, errno != EEXIST { throw OwnedFileError(.ioFailure, errno: errno) }
                    child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                }
                guard child >= 0 else { throw OwnedFileError(.ioFailure, errno: errno) }
                close(fd)
                fd = child
                var info = stat()
                guard fstat(fd, &info) == 0 else { throw OwnedFileError(.ioFailure, errno: errno) }
                guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() || info.st_uid == 0 else { throw OwnedFileError(.notRegularFile) }
                if systemVar && i < 2 && info.st_uid != 0 { throw OwnedFileError(.notRegularFile) }
                if i == names.count - 1, (info.st_uid != getuid() || info.st_mode & 0o777 != 0o700) { throw OwnedFileError(.notRegularFile) }
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }
    private static func isSystemVarAlias(rootFD: Int32) throws -> Bool {
        var info = stat()
        guard fstatat(rootFD, "var", &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw OwnedFileError(.ioFailure, errno: errno) }
        guard info.st_mode & S_IFMT == S_IFLNK else { return false }
        guard info.st_uid == 0 else { throw OwnedFileError(.notRegularFile) }
        var bytes = [UInt8](repeating: 0, count: 256)
        let n = bytes.withUnsafeMutableBytes { readlinkat(rootFD, "var", $0.baseAddress!, $0.count) }
        guard n > 0, n < bytes.count else { throw OwnedFileError(.notRegularFile) }
        let target = String(decoding: bytes.prefix(n), as: UTF8.self)
        guard target == "private/var" || target == "/private/var" else { throw OwnedFileError(.notRegularFile) }
        return true
    }
    func release() {
        let fd = descriptor.withLock { v -> Int32 in
            defer { v = -1 }
            return v
        }
        if fd >= 0 { close(fd) }
    }
}

final class BreakpointBodyRuntime: Sendable {
    let directory: URL, budgets: OwnedFileBudgets, limits: RulesLimits
    private struct State { var accepting = true, pins = 0, conditionBodyBytes: Int, waiters: [CheckedContinuation<Void, Never>] = [] }
    private let state: OSAllocatedUnfairLock<State>
    init(directory: URL = FileManager.default.temporaryDirectory.appendingPathComponent("ProxyWoman-Breakpoints-" + UUID().uuidString),
         budgets: OwnedFileBudgets, limits: RulesLimits) {
        (self.directory, self.budgets, self.limits) = (directory, budgets, limits)
        self.state = .init(initialState: State(conditionBodyBytes: max(0, limits.conditionBodyBytes)))
    }
    var effectiveLimits: RulesLimits {
        var copy = limits
        copy.conditionBodyBytes = state.withLock { $0.conditionBodyBytes }
        return copy
    }
    func updateConditionBodyBytes(_ bytes: Int) { state.withLock { $0.conditionBodyBytes = max(0, bytes) } }
    func makeIO(eventLoop: EventLoop, pool: NIOThreadPool) -> BodyFileIO {
        BodyFileIO(directory: directory, eventLoop: eventLoop, budgets: budgets, limits: limits, threadPool: pool, runtime: self)
    }
    func beginRun() {
        state.withLock {
            precondition($0.pins == 0)
            $0.accepting = true
        }
    }
    func pin() throws -> Pin {
        try state.withLock { s in
            guard s.accepting else { throw OwnedFileError(.cancelled) }
            s.pins += 1
        }
        return Pin(owner: self)
    }
    func drain() async {
        await withCheckedContinuation { cont in
            let ready = state.withLock { s -> Bool in
                s.accepting = false
                if s.pins == 0 { return true }
                s.waiters.append(cont)
                return false
            }
            if ready { cont.resume() }
        }
    }
    private func release() {
        state.withLock { s -> [CheckedContinuation<Void, Never>] in
            precondition(s.pins > 0)
            s.pins -= 1
            guard s.pins == 0 else { return [] }
            defer { s.waiters.removeAll() }
            return s.waiters
        }.forEach { $0.resume() }
    }
    final class Pin: Sendable {
        private let owner: BreakpointBodyRuntime, released = OSAllocatedUnfairLock(initialState: false)
        init(owner: BreakpointBodyRuntime) { self.owner = owner }
        deinit { release() }
        func release() {
            if released.withLock({ v in
                defer { v = true }
                return !v
            }) { owner.release() }
        }
    }
}

final class BodyFileIO: Sendable {
    let eventLoop: EventLoop, directory: URL, budgets: OwnedFileBudgets, limits: RulesLimits
    let pool: NIOThreadPool, runner: OwnedFileRunner, importRunner: OwnedFileRunner, runtime: BreakpointBodyRuntime?
    init(directory: URL, eventLoop: EventLoop, budgets: OwnedFileBudgets, limits: RulesLimits, threadPool: NIOThreadPool, runtime: BreakpointBodyRuntime? = nil) {
        (self.runtime, self.directory, self.eventLoop, self.budgets, self.limits, self.pool) = (runtime, directory, eventLoop, budgets, limits, threadPool)
        (self.importRunner, self.runner) = (OwnedFileRunners.serialQueue(label: "proxywoman.body-import"), { work in threadPool.submit { work($0 == .active) } })
    }
    func reserveBreakpoint(bytes: Int64) throws -> (reservation: OwnedFileReservation, pin: BreakpointBodyRuntime.Pin?) {
        let pin = try runtime?.pin()
        do { return (try budgets.reserve(category: .breakpoint, bytes: bytes), pin) }
        catch {
            pin?.release()
            throw error
        }
    }
    func importRegularFile(source: URL, limit: Int64) async throws -> ExactBodySource {
        let pin = try runtime?.pin()
        var transferred = false
        defer { if !transferred { pin?.release() } }
        let identity = try await OwnedFiles.run(on: importRunner) { try RegularFileCopy.inspect(source) }
        guard identity.size <= min(limit, Int64(limits.breakpointBodyBytes)) else { throw OwnedFileError(.fileTooLarge) }
        let reservation = try budgets.reserve(category: .breakpoint, bytes: identity.size)
        let id = UUID(), dir = directory, cancelled = OSAllocatedUnfairLock(initialState: false)
        let copy = RegularFileCopy(source: source, directory: dir, tempName: Self.tempName(id), finalName: Self.finalName(id),
                                   chunkBytes: limits.ioChunkBytes, budgets: budgets, isCancelled: { cancelled.withLock { $0 } })
        let opened: (descriptor: Int32, identity: RegularFileIdentity)
        do {
            opened = try await withTaskCancellationHandler {
                try await OwnedFiles.run(on: importRunner) {
                    try copy.run(expected: identity)
                    return try Self.openPublished(id: id, in: dir)
                }
            } onCancel: { cancelled.withLock { $0 = true } }
        } catch {
            reservation.release()
            throw error
        }
        transferred = true
        return makeSource(id: id, size: identity.size, trailers: [], descriptor: opened.descriptor, reservation: reservation, pin: pin)
    }
    func writeSpool(data: Data) throws -> (future: EventLoopFuture<ExactBodySource>, cancel: () -> Void) {
        let size = Int64(data.count)
        guard size <= Int64(limits.breakpointBodyBytes) else { throw OwnedFileError(.fileTooLarge) }
        let (reservation, pin) = try reserveBreakpoint(bytes: size)
        let id = UUID(), dir = directory, step = max(1, min(65_536, limits.ioChunkBytes)), budgets = self.budgets
        let cancelled = OSAllocatedUnfairLock(initialState: false), promise = eventLoop.makePromise(of: ExactBodySource.self)
        run { () throws -> Int32 in
            try Self.publishTemp(id: id, existingFD: nil, size: size, in: dir) { fd in
                try Self.writeChunked(data: data, chunkBytes: step, in: dir, budgets: budgets, isCancelled: { cancelled.withLock { $0 } }) { fd }
                guard !cancelled.withLock({ $0 }) else { throw OwnedFileError(.cancelled) }
            }
        }.whenComplete { result in
            switch result {
            case .success(let fd) where !cancelled.withLock({ $0 }):
                promise.succeed(self.makeSource(id: id, size: size, trailers: [], descriptor: fd, reservation: reservation, pin: pin))
            case .success(let fd):
                self.releaseFile(Self.finalName(id), fd: fd, reservation: reservation, pin: pin)
                promise.fail(OwnedFileError(.cancelled))
            case .failure(let error):
                reservation.release()
                pin?.release()
                promise.fail((error as? OwnedFileError) ?? OwnedFileError(.ioFailure))
            }
        }
        return (promise.futureResult, { cancelled.withLock { $0 = true } })
    }
    func prepareRun() async throws -> SpoolDirectoryOwner {
        let dir = self.directory
        return try await OwnedFiles.run(on: runner) {
            let owner = try SpoolDirectoryOwner.acquire(directory: dir, createMissing: true)
            OwnedFiles.sweep(dir) { OwnedFiles.isUUIDName($0, prefix: ".spool-") || OwnedFiles.isUUIDName($0, suffix: ".body") }
            return owner
        }
    }
    func makeSource(id: UUID, size: Int64, trailers: [HeaderField], descriptor: Int32,
                    reservation: OwnedFileReservation, pin: BreakpointBodyRuntime.Pin? = nil) -> ExactBodySource {
        ExactBodySource(size: size, trailers: trailers, lease: OwnedFileLease(
            id: id, size: size, descriptor: descriptor, chunkBytes: limits.ioChunkBytes, budgets: budgets, runner: runner,
            onRelease: { [self] in self.releaseFile(Self.finalName(id), reservation: reservation, pin: pin) }))
    }
    func releaseFile(_ name: String, fd: Int32? = nil, reservation: OwnedFileReservation, pin: BreakpointBodyRuntime.Pin?) {
        let dir = directory
        runner { _ in
            if let fd { close(fd) }
            OwnedFiles.unlinkOwned(name, in: dir)
            reservation.release()
            pin?.release()
        }
    }
    func run<T: Sendable>(_ body: @escaping @Sendable () throws -> T) -> EventLoopFuture<T> { pool.runIfActive(eventLoop: eventLoop, body) }
    static func writeChunked(data: Data, chunkBytes: Int, in dir: URL, budgets: OwnedFileBudgets,
                             isCancelled: () -> Bool, getFD: () throws -> Int32) throws {
        var offset = 0
        while offset < data.count {
            guard !isCancelled() else { throw OwnedFileError(.cancelled) }
            let fd = try getFD(), count = min(data.count - offset, chunkBytes)
            try budgets.ensureFreeDisk(in: dir, adding: Int64(count))
            try data[(data.startIndex + offset)..<(data.startIndex + offset + count)].withUnsafeBytes { try OwnedFiles.writeAll(fd, $0) }
            offset += count
        }
    }
    static func publishTemp(id: UUID, existingFD: Int32?, size: Int64, in dir: URL, write: ((Int32) throws -> Void)? = nil) throws -> Int32 {
        let fd: Int32
        if let existingFD { fd = existingFD } else {
            try OwnedFiles.preparePrivateDirectory(dir)
            fd = try OwnedFiles.createExclusive(tempName(id), in: dir)
        }
        var published = false
        defer {
            close(fd)
            if !published { OwnedFiles.unlinkOwned(tempName(id), in: dir) }
        }
        try write?(fd)
        try OwnedFiles.sync(fd)
        try OwnedFiles.rename(tempName(id), to: finalName(id), in: dir)
        published = true
        let opened = try openPublished(id: id, in: dir)
        guard opened.identity.size == size else {
            close(opened.descriptor)
            OwnedFiles.unlinkOwned(finalName(id), in: dir)
            throw OwnedFileError(.lengthMismatch)
        }
        return opened.descriptor
    }
    private static func openPublished(id: UUID, in dir: URL) throws -> (descriptor: Int32, identity: RegularFileIdentity) {
        do { return try OwnedFiles.openOwned(finalName(id), in: dir) }
        catch {
            OwnedFiles.unlinkOwned(finalName(id), in: dir)
            throw error
        }
    }
    static func tempName(_ id: UUID) -> String { ".spool-" + id.uuidString }
    static func finalName(_ id: UUID) -> String { id.uuidString + ".body" }
}

final class ExactBodySpool: @unchecked Sendable {
    private let io: BodyFileIO, expectedLength: Int64?, limit: Int64, chunkBytes: Int, id = UUID()
    private let reservation: OwnedFileReservation, pin: BreakpointBodyRuntime.Pin?
    private let cancelled = OSAllocatedUnfairLock(initialState: false), fdBox = OSAllocatedUnfairLock<Int32?>(initialState: nil)
    private var tail: EventLoopFuture<Void>, terminalError: OwnedFileError?
    private var finishing = false, finished = false, cleaned = false, stagedBytes = 0, pendingOps = 0
    private(set) var receivedBytes: Int64 = 0
    var canRead: Bool { terminalError == nil && !finishing && !finished && pendingOps == 0 }
    init(expectedLength: Int64?, io: BodyFileIO) throws {
        (self.io, self.expectedLength, self.limit) = (io, expectedLength, Int64(io.limits.breakpointBodyBytes))
        (self.chunkBytes, self.tail) = (max(1, min(65_536, io.limits.ioChunkBytes)), io.eventLoop.makeSucceededVoidFuture())
        if let expectedLength {
            guard expectedLength >= 0 else { throw OwnedFileError(.lengthMismatch) }
            guard expectedLength <= limit else { throw OwnedFileError(.fileTooLarge) }
        }
        (self.reservation, self.pin) = try io.reserveBreakpoint(bytes: expectedLength ?? 0)
    }
    deinit { if !finished { cleanup(final: false) } }
    func append(_ bytes: ByteBuffer) -> EventLoopFuture<Void> {
        io.eventLoop.preconditionInEventLoop()
        guard terminalError == nil, !finishing, !finished else { return io.eventLoop.makeFailedFuture(terminalError ?? .init(.cancelled)) }
        let count = bytes.readableBytes, next = receivedBytes + Int64(count)
        if let expectedLength, next > expectedLength { return fail(.init(.lengthMismatch)) }
        guard next <= limit else { return fail(.init(.fileTooLarge)) }
        guard count <= 1_048_576 - chunkBytes - stagedBytes else { return fail(.init(.capacityExceeded)) }
        guard count > 0 else { return io.eventLoop.makeSucceededVoidFuture() }
        let ioRes: OwnedFileReservation
        do {
            ioRes = try io.budgets.reserve(category: .io, bytes: Int64(count))
            if expectedLength == nil { try reservation.extend(by: Int64(count)) }
        } catch { return fail((error as? OwnedFileError) ?? .init(.ioFailure)) }
        let data = Data(bytes.readableBytesView)
        (receivedBytes, stagedBytes, pendingOps) = (next, stagedBytes + count, pendingOps + 1)
        let id = self.id, dir = io.directory, budgets = io.budgets, step = chunkBytes, fdBox = self.fdBox, cancelled = self.cancelled
        let writeFuture = tail.flatMap { _ in
            self.io.run {
                try BodyFileIO.writeChunked(data: data, chunkBytes: step, in: dir, budgets: budgets, isCancelled: { cancelled.withLock { $0 } }) {
                    if let cur = fdBox.withLock({ $0 }) { return cur }
                    try OwnedFiles.preparePrivateDirectory(dir)
                    let fd = try OwnedFiles.createExclusive(BodyFileIO.tempName(id), in: dir)
                    fdBox.withLock { $0 = fd }
                    return fd
                }
            }
        }
        let promise = io.eventLoop.makePromise(of: Void.self)
        tail = writeFuture.recover { _ in () }
        writeFuture.assumeIsolated().whenComplete { result in
            ioRes.release()
            (self.stagedBytes, self.pendingOps) = (self.stagedBytes - count, self.pendingOps - 1)
            if case .failure(let error) = result, self.terminalError == nil { self.terminalError = (error as? OwnedFileError) ?? .init(.ioFailure) }
            if let err = self.terminalError {
                if self.pendingOps == 0 && !self.finishing { self.cleanup(final: false) }
                promise.fail(err)
            } else { promise.succeed(()) }
        }
        return promise.futureResult
    }
    func finish(trailers: [HeaderField], prefix: Bool = false) -> EventLoopFuture<ExactBodySource> {
        io.eventLoop.preconditionInEventLoop()
        guard terminalError == nil, !finishing, !finished else { return io.eventLoop.makeFailedFuture(terminalError ?? .init(.cancelled)) }
        if !prefix, let expectedLength, receivedBytes != expectedLength {
            let err = OwnedFileError(.lengthMismatch)
            _ = fail(err)
            return io.eventLoop.makeFailedFuture(err)
        }
        finishing = true
        let id = self.id, dir = io.directory, size = receivedBytes, fdBox = self.fdBox, cancelled = self.cancelled
        let promise = io.eventLoop.makePromise(of: ExactBodySource.self)
        tail.flatMap { _ in
            self.io.run { () throws -> Int32 in
                guard !cancelled.withLock({ $0 }) else { throw OwnedFileError(.cancelled) }
                let existing = fdBox.withLock { v -> Int32? in
                    defer { v = nil }
                    return v
                }
                return try BodyFileIO.publishTemp(id: id, existingFD: existing, size: size, in: dir)
            }
        }.assumeIsolated().whenComplete { result in
            self.finishing = false
            switch result {
            case .success(let fd) where self.terminalError == nil && !self.cancelled.withLock({ $0 }):
                self.finished = true
                promise.succeed(self.io.makeSource(id: id, size: size, trailers: trailers, descriptor: fd, reservation: self.reservation, pin: self.pin))
            case .success(let fd):
                close(fd)
                self.cleanup(final: true)
                promise.fail(self.terminalError ?? .init(.cancelled))
            case .failure(let error):
                let owned = (error as? OwnedFileError) ?? .init(.ioFailure)
                if self.terminalError == nil { self.terminalError = owned }
                self.cleanup(final: false)
                promise.fail(self.terminalError ?? owned)
            }
        }
        return promise.futureResult
    }
    func cancel() {
        cancelled.withLock { $0 = true }
        guard io.eventLoop.inEventLoop else { return io.eventLoop.execute { self.cancel() } }
        if terminalError == nil && !finished { terminalError = .init(.cancelled) }
        if pendingOps == 0 && !finishing && !finished { cleanup(final: false) }
    }
    private func fail(_ error: OwnedFileError) -> EventLoopFuture<Void> {
        cancelled.withLock { $0 = true }
        if terminalError == nil { terminalError = error }
        if pendingOps == 0 && !finishing { cleanup(final: false) }
        return io.eventLoop.makeFailedFuture(error)
    }
    private func cleanup(final: Bool) {
        guard !cleaned else { return }
        cleaned = true
        let fd = fdBox.withLock { v -> Int32? in
            defer { v = nil }
            return v
        }
        io.releaseFile(final ? BodyFileIO.finalName(id) : BodyFileIO.tempName(id), fd: fd, reservation: reservation, pin: pin)
    }
}

struct BreakpointBodyContinuation {
    let source: ExactBodySource, original: HTTPMessageHead, descriptor: HTTPBodyDescriptor, bytesChanged: Bool, version: HTTPWireVersion
    var ignoredBodyEdit = false
}

final class LocalResponseSource: Sendable {
    struct Prepared: Sendable { let head: HTTPMessageHead, length: Int64 }
    private struct State { var cancelled = false, inFlight = false, lease: OwnedFileLease? = nil, offset: Int64 = 0 }
    private enum Representation: Sendable {
        case asset(MapLocalAction, ManagedAssetStore), preResolved(status: Int, headers: [HeaderField], size: Int64)
        case empty(status: Int, headers: [HeaderField]), generated(GeneratedResponse)
    }
    private let state: OSAllocatedUnfairLock<State>, representation: Representation, limits: RulesLimits
    init(action: MapLocalAction, assets: ManagedAssetStore, limits: RulesLimits = .init()) { (state, representation, self.limits) = (.init(initialState: State()), .asset(action, assets), limits) }
    init(preResolved lease: OwnedFileLease, status: Int, headers: [HeaderField], limits: RulesLimits = .init()) { (state, representation, self.limits) = (.init(initialState: State(lease: lease)), .preResolved(status: status, headers: headers, size: lease.size), limits) }
    init(emptyStatus status: Int, headers: [HeaderField], limits: RulesLimits = .init()) { (state, representation, self.limits) = (.init(initialState: State()), .empty(status: status, headers: headers), limits) }
    init(generated response: GeneratedResponse, limits: RulesLimits = .init()) { (state, representation, self.limits) = (.init(initialState: State()), .generated(response), limits) }
    var isGenerated: Bool { if case .generated = representation { true } else { false } }
    deinit { cancel() }
    func prepare() async throws -> Prepared {
        try await runOperation {
            var leased: OwnedFileLease?
            let head: HTTPMessageHead, length: Int64
            switch representation {
            case .asset(let action, let assets):
                let lease = try await assets.lease(action.assetID)
                leased = lease
                (head, length) = (.response(status: action.status, reason: nil, headers: action.headers), lease.size)
            case .preResolved(let s, let h, let sz): (head, length) = (.response(status: s, reason: nil, headers: h), sz)
            case .empty(let s, let h): (head, length) = (.response(status: s, reason: nil, headers: h), 0)
            case .generated(let r): (head, length) = (.response(status: r.status, reason: r.reason, headers: r.headers), Int64(r.body.count))
            }
            do {
                try HTTPMutationValidator.validate(head: head, body: .init(length: length, complete: true, changed: false), limits: limits)
                let acquired = leased
                try state.withLock { s in
                    guard !s.cancelled else { throw OwnedFileError(.cancelled) }
                    if let lease = acquired {
                        guard s.lease == nil else { throw OwnedFileError(.operationInFlight) }
                        s.lease = lease
                    } else if case .preResolved = representation, s.lease == nil { throw OwnedFileError(.cancelled) }
                }
            } catch {
                leased?.cancel()
                throw error
            }
            return Prepared(head: head, length: length)
        }
    }
    func readNext() async throws -> Data? {
        try await runOperation {
            let chunkLimit = min(65_536, max(1, limits.ioChunkBytes))
            let slice: Data?
            switch representation {
            case .empty: return nil
            case .generated(let r):
                let offset = state.withLock { $0.offset }
                guard offset < Int64(r.body.count) else { return nil }
                let start = r.body.startIndex + Int(offset)
                slice = Data(r.body[start..<min(r.body.endIndex, start + chunkLimit)])
            case .asset, .preResolved:
                let (lease, offset) = try state.withLock { s -> (OwnedFileLease, Int64) in
                    guard let lease = s.lease else { throw OwnedFileError(.assetUnavailable) }
                    return (lease, s.offset)
                }
                guard offset < lease.size else { return nil }
                let bytes = try await lease.read(offset: offset, maxBytes: chunkLimit)
                guard !bytes.isEmpty, Int64(bytes.count) <= lease.size - offset else { throw OwnedFileError(.shortRead) }
                slice = bytes
            }
            guard let slice else { return nil }
            try state.withLock { s in
                guard !s.cancelled else { throw OwnedFileError(.cancelled) }
                s.offset += Int64(slice.count)
            }
            return slice
        }
    }
    func cancel() {
        let lease = state.withLock { s -> OwnedFileLease? in
            s.cancelled = true
            defer { s.lease = nil }
            return s.lease
        }
        lease?.cancel()
    }
    private func runOperation<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        try await withTaskCancellationHandler {
            try state.withLock { s in
                guard !s.cancelled else { throw OwnedFileError(.cancelled) }
                guard !s.inFlight else { throw OwnedFileError(.operationInFlight) }
                s.inFlight = true
            }
            defer { state.withLock { $0.inFlight = false } }
            try Task.checkCancellation()
            if state.withLock({ $0.cancelled }) { throw OwnedFileError(.cancelled) }
            return try await body()
        } onCancel: { self.cancel() }
    }
}

func retryingCapacity<T>(_ work: () async throws -> T) async throws -> T {
    let deadline = NIODeadline.now() + .seconds(2)
    while true {
        do { return try await work() }
        catch let error as OwnedFileError where error.code == .capacityExceeded && NIODeadline.now() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

func readAllExactBody(_ source: ExactBodySource) async throws -> Data {
    var body = Data()
    body.reserveCapacity(Int(source.size))
    while Int64(body.count) < source.size {
        try Task.checkCancellation()
        let chunk = try await source.read(offset: Int64(body.count), maxBytes: 65_536)
        guard !chunk.isEmpty else { throw OwnedFileError(.shortRead) }
        body.append(chunk)
    }
    return body
}
