import Foundation
import os

final class BodyMemoryBudget: Sendable {
    private let limit: Int
    private let used = OSAllocatedUnfairLock(initialState: 0)
    init(limit: Int) { self.limit = max(0, limit) }
    var usedBytes: Int { used.withLock { $0 } }
    func reserve(_ bytes: Int) -> Bool {
        guard bytes >= 0 else { return false }
        return used.withLock { used in
            guard bytes <= limit - used else { return false }
            used += bytes
            return true
        }
    }
    func release(_ bytes: Int) {
        used.withLock { used in
            precondition(bytes >= 0 && bytes <= used, "Cannot release unreserved body memory")
            used -= bytes
        }
    }
}

public final class BodyCapture: @unchecked Sendable {
    public static let spillThreshold = 1_048_576
    public static let defaultMaxCapturedBytes = 50 * 1_048_576

    private let directory: URL
    private let maxCapturedBytes: Int
    private let budget: BodyMemoryBudget?
    private let registry: HTTPBodyRegistry
    private var ownedID: HTTPBodyID?
    private var memory = Data()
    var file: (url: URL, handle: FileHandle)?
    private var fileSize = 0
    private(set) var isTruncated = false
    private var finished = false

    init(directory: URL, maxCapturedBytes: Int = BodyCapture.defaultMaxCapturedBytes, budget: BodyMemoryBudget? = nil, registry: HTTPBodyRegistry = HTTPBodyRegistry()) {
        self.registry = registry
        self.directory = directory
        self.maxCapturedBytes = max(0, maxCapturedBytes)
        self.budget = budget
    }

    deinit {
        budget?.release(memory.count)
        guard !finished, let file else { return }
        try? file.handle.close()
        abandonSpill()
    }

    public func append(_ bytes: some Sequence<UInt8>) {
        guard !finished, !isTruncated else { return }
        var chunk = Data(bytes)
        guard !chunk.isEmpty else { return }
        let room = maxCapturedBytes - (file == nil ? memory.count : fileSize)
        if chunk.count > room {
            chunk = chunk.prefix(room)
            isTruncated = true
            guard !chunk.isEmpty else { return }
        }
        if file != nil {
            write(chunk)
        } else if memory.count + chunk.count > Self.spillThreshold || budget?.reserve(chunk.count) == false {
            if spill(buffered: memory) {
                releaseMemory()
                write(chunk)
            } else { isTruncated = true }
        } else { memory.append(chunk) }
    }

    public func finish() -> (body: BodyRef?, truncated: Bool) {
        guard !finished else { return (nil, isTruncated) }
        finished = true
        if let file {
            try? file.handle.close()
            self.file = nil
            if fileSize > 0, let id = ownedID, let handle = registry.seal(id, size: fileSize) {
                ownedID = nil
                return (.managed(handle), isTruncated)
            }
            abandonSpill()
            return (nil, isTruncated)
        }
        let body: BodyRef? = memory.isEmpty ? nil : .managed(registry.registerMemory(memory))
        releaseMemory()
        return (body, isTruncated)
    }

    private func releaseMemory() {
        let count = memory.count
        memory = Data()
        budget?.release(count)
    }

    private func spill(buffered: Data) -> Bool {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for _ in 0..<8 {
                let url = directory.appendingPathComponent("\(UUID().uuidString).body")
                let fd = url.path.withCString { Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600) }
                if fd >= 0 {
                    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                    file = (url, handle)
                    ownedID = registry.registerCreatedFile(url)
                    if write(buffered) { return true }
                    try? handle.close()
                    file = nil
                    fileSize = 0
                    abandonSpill()
                    return false
                }
                guard errno == EEXIST else { break }
            }
            return false
        } catch { return false }
    }

    private func abandonSpill() {
        guard let id = ownedID else { return }
        ownedID = nil
        HTTPBodyRegistry.discard(registry.abandonProducer(id))
    }

    @discardableResult
    private func write(_ chunk: Data) -> Bool {
        guard let file else { return false }
        do {
            try file.handle.write(contentsOf: chunk)
            fileSize += chunk.count
            return true
        } catch {
            isTruncated = true
            return false
        }
    }
}

public struct HTTPBodyID: Hashable, Sendable { let rawValue = UUID() }

public struct HTTPBodyHandle: Sendable, Equatable {
    public let id: HTTPBodyID
    public let size: Int
    public let isOnDisk: Bool
    let registry: HTTPBodyRegistry
    private let producer: HTTPBodyProducerClaim

    init(id: HTTPBodyID, size: Int, isOnDisk: Bool, registry: HTTPBodyRegistry) {
        self.id = id
        self.size = size
        self.isOnDisk = isOnDisk
        self.registry = registry
        self.producer = HTTPBodyProducerClaim(registry: registry, id: id)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id && lhs.registry === rhs.registry }

    func load(offset: Int, maxBytes: Int) throws -> Data {
        let lease = try registry.acquire(self)
        defer { lease.cancel() }
        let wanted = max(0, min(maxBytes, size - offset))
        var data = Data()
        data.reserveCapacity(wanted)
        while data.count < wanted {
            let chunk = try lease.readChunkSync(offset: offset + data.count, maxBytes: wanted - data.count)
            guard !chunk.isEmpty else { throw HTTPBodyError.unreadable }
            data.append(chunk)
        }
        return data
    }
}

final class HTTPBodyProducerClaim: Sendable {
    let registry: HTTPBodyRegistry
    let id: HTTPBodyID
    init(registry: HTTPBodyRegistry, id: HTTPBodyID) {
        self.registry = registry
        self.id = id
    }
    deinit { HTTPBodyRegistry.discard(registry.abandonProducer(id)) }
}

public enum HTTPBodyError: Error, Equatable {
    case revoked, cancelled, invalidRange, unreadable
    public var isRevoked: Bool { self == .revoked }
}

final class HTTPBodyRegistry: Sendable {
    enum RetainOutcome: Equatable { case rejected, first, alias }
    enum Storage { case memory(Data), file(URL) }
    struct OwnershipSnapshot: Equatable {
        var retainedBodies = 0, retainedMemoryBytes = 0, retainedDiskBytes = 0, producerClaims = 0, readers = 0, cells = 0
    }
    private struct Cell {
        var storage: Storage
        var size: Int
        var flowReferences: [Int: Int] = [:]
        var producerClaim = true
        var readers = 0
        var isLive: Bool { producerClaim || !flowReferences.isEmpty }
    }

    private let cells = OSAllocatedUnfairLock(initialState: [HTTPBodyID: Cell]())
    let readHook = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

    func registerCreatedFile(_ url: URL) -> HTTPBodyID {
        let id = HTTPBodyID()
        cells.withLock { $0[id] = Cell(storage: .file(url), size: 0) }
        return id
    }
    func registerMemory(_ data: Data) -> HTTPBodyHandle {
        let id = HTTPBodyID()
        cells.withLock { $0[id] = Cell(storage: .memory(data), size: data.count) }
        return HTTPBodyHandle(id: id, size: data.count, isOnDisk: false, registry: self)
    }
    func seal(_ id: HTTPBodyID, size: Int) -> HTTPBodyHandle? {
        let ok = cells.withLock { cells -> Bool in
            guard cells[id] != nil else { return false }
            cells[id]?.size = size
            return true
        }
        return ok ? HTTPBodyHandle(id: id, size: size, isOnDisk: true, registry: self) : nil
    }
    func abandonProducer(_ id: HTTPBodyID) -> URL? {
        cells.withLock { cells in
            guard var cell = cells[id], cell.producerClaim else { return nil }
            cell.producerClaim = false
            cells[id] = cell
            return Self.settle(id, &cells)
        }
    }
    func retainForFlow(_ handle: HTTPBodyHandle, flowID: Int) -> RetainOutcome {
        guard handle.registry === self else { return .rejected }
        return cells.withLock { cells in
            guard var cell = cells[handle.id], cell.isLive else { return .rejected }
            let outcome: RetainOutcome = cell.flowReferences.isEmpty ? .first : .alias
            cell.flowReferences[flowID, default: 0] += 1
            cell.producerClaim = false
            cells[handle.id] = cell
            return outcome
        }
    }
    func releaseForFlow(_ handle: HTTPBodyHandle, flowID: Int) -> (unreferenced: Bool, reclaim: URL?) {
        guard handle.registry === self else { return (false, nil) }
        return cells.withLock { cells in
            guard var cell = cells[handle.id], let count = cell.flowReferences[flowID], count > 0 else { return (false, nil) }
            cell.flowReferences[flowID] = count > 1 ? count - 1 : nil
            cells[handle.id] = cell
            return (cell.flowReferences.isEmpty, Self.settle(handle.id, &cells))
        }
    }
    func acquire(_ handle: HTTPBodyHandle) throws -> HTTPBodyReadLease {
        guard handle.registry === self else { throw HTTPBodyError.revoked }
        let (storage, size): (Storage, Int) = try cells.withLock { cells in
            guard var cell = cells[handle.id], cell.isLive else { throw HTTPBodyError.revoked }
            cell.readers += 1
            cells[handle.id] = cell
            return (cell.storage, cell.size)
        }
        switch storage {
        case .memory(let data): return HTTPBodyReadLease(size: size, source: .memory(data), owner: (self, handle.id))
        case .file(let url):
            do { return HTTPBodyReadLease(size: size, source: .file(try HTTPBodyReadLease.openBorrowedFile(url)), owner: (self, handle.id)) }
            catch {
                Self.discard(releaseReader(handle.id))
                throw error
            }
        }
    }
    func isLive(_ id: HTTPBodyID) -> Bool { cells.withLock { $0[id]?.isLive ?? false } }
    func releaseReader(_ id: HTTPBodyID) -> URL? {
        cells.withLock { cells in
            guard var cell = cells[id], cell.readers > 0 else { return nil }
            cell.readers -= 1
            cells[id] = cell
            return Self.settle(id, &cells)
        }
    }
    func snapshot() -> OwnershipSnapshot {
        cells.withLock { cells in
            var result = OwnershipSnapshot(cells: cells.count)
            for cell in cells.values {
                if !cell.flowReferences.isEmpty {
                    result.retainedBodies += 1
                    if case .memory = cell.storage { result.retainedMemoryBytes += cell.size } else { result.retainedDiskBytes += cell.size }
                }
                if cell.producerClaim { result.producerClaims += 1 }
                result.readers += cell.readers
            }
            return result
        }
    }
    func fileURL(for handle: HTTPBodyHandle) -> URL? {
        cells.withLock { if case .file(let url)? = $0[handle.id]?.storage { url } else { nil } }
    }
    private static func settle(_ id: HTTPBodyID, _ cells: inout [HTTPBodyID: Cell]) -> URL? {
        guard let cell = cells[id], !cell.isLive, cell.readers == 0 else { return nil }
        cells[id] = nil
        if case .file(let url) = cell.storage { return url }
        return nil
    }
    static func discard(_ url: URL?) { if let url { _ = url.path.withCString { Darwin.unlink($0) } } }
    static func discard(_ urls: [URL]) { urls.forEach { discard($0) } }
}

public final class HTTPBodyReadLease: Sendable {
    public static let maxReadBytes = 65_536
    enum Source: Sendable { case memory(Data), file(Int32) }
    private struct State { var cancelled = false, closed = false, inFlight = 0 }

    public let size: Int
    private let source: Source
    private let owner: (registry: HTTPBodyRegistry, id: HTTPBodyID)?
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let queue = DispatchQueue(label: "proxywoman.body-read")

    init(size: Int, source: Source, owner: (registry: HTTPBodyRegistry, id: HTTPBodyID)?) {
        self.size = size
        self.source = source
        self.owner = owner
    }
    deinit { finish() }

    public func read(offset: Int, maxBytes: Int) async throws -> Data {
        try Task.checkCancellation()
        try state.withLock { try ensureLive($0) }
        return try await withCheckedThrowingContinuation { cont in
            queue.async { cont.resume(with: Result { try self.readChunkSync(offset: offset, maxBytes: maxBytes) }) }
        }
    }

    public func readChunkSync(offset: Int, maxBytes: Int) throws -> Data {
        try withInFlightRead(offset: offset) {
            let count = min(max(0, maxBytes), Self.maxReadBytes, size - offset)
            guard count > 0 else { return Data() }
            switch source {
            case .memory(let data): return Data(data[(data.startIndex + offset)..<(data.startIndex + offset + count)])
            case .file(let fd): return try Self.pread(fd, offset: offset, count: count)
            }
        }
    }

    public func withMappedBytes<T>(offset: Int = 0, count: Int? = nil, _ body: (UnsafeBufferPointer<UInt8>) throws -> T) throws -> T {
        try withInFlightRead(offset: offset) {
            let actualCount = min(max(0, count ?? (size - offset)), size - offset)
            guard actualCount > 0 else { return try body(UnsafeBufferPointer(start: nil, count: 0)) }
            switch source {
            case .memory(let data):
                return try data.withUnsafeBytes { raw in
                    guard offset + actualCount <= raw.count, let base = raw.baseAddress else { throw HTTPBodyError.unreadable }
                    return try body(UnsafeBufferPointer(start: base.assumingMemoryBound(to: UInt8.self) + offset, count: actualCount))
                }
            case .file(let fd):
                try Self.verifyReadableFileSize(fd, atLeast: size)
                guard let base = Darwin.mmap(nil, size, PROT_READ, MAP_PRIVATE, fd, 0), base != MAP_FAILED else { throw HTTPBodyError.unreadable }
                defer { _ = Darwin.munmap(base, size) }
                _ = Darwin.madvise(base, size, MADV_SEQUENTIAL)
                return try body(UnsafeBufferPointer(start: base.assumingMemoryBound(to: UInt8.self) + offset, count: actualCount))
            }
        }
    }

    public func cancel() {
        let shouldFinish = state.withLock { state -> Bool in
            state.cancelled = true
            return state.inFlight == 0 && !state.closed
        }
        if shouldFinish { finish() }
    }

    private func withInFlightRead<T>(offset: Int, _ body: () throws -> T) throws -> T {
        guard offset >= 0, offset <= size else { throw HTTPBodyError.invalidRange }
        try state.withLock { state in
            try ensureLive(state)
            state.inFlight += 1
        }
        defer {
            if state.withLock({ state in
                state.inFlight -= 1
                return state.cancelled && state.inFlight == 0 && !state.closed
            }) { finish() }
        }
        owner?.registry.readHook.withLock { $0 }?()
        return try body()
    }

    private func ensureLive(_ state: State) throws {
        guard !state.cancelled, !state.closed else { throw HTTPBodyError.cancelled }
        if let owner, !owner.registry.isLive(owner.id) { throw HTTPBodyError.revoked }
    }

    private func finish() {
        guard state.withLock({ state in
            defer { state.closed = true }
            return !state.closed
        }) else { return }
        if case .file(let fd) = source { Darwin.close(fd) }
        if let owner { HTTPBodyRegistry.discard(owner.registry.releaseReader(owner.id)) }
    }

    private static func pread(_ fd: Int32, offset: Int, count: Int) throws -> Data {
        var data = Data(count: count), done = 0
        while done < count {
            let n = data.withUnsafeMutableBytes { Darwin.pread(fd, $0.baseAddress! + done, count - done, off_t(offset + done)) }
            if n < 0 {
                if errno == EINTR { continue }
                throw HTTPBodyError.unreadable
            }
            if n == 0 { throw HTTPBodyError.unreadable }
            done += n
        }
        return data
    }

    static func openBorrowedFile(_ url: URL) throws -> Int32 {
        let fd = url.path.withCString { Darwin.open($0, O_RDONLY | O_CLOEXEC) }
        guard fd >= 0 else { throw HTTPBodyError.unreadable }
        return fd
    }

    static func verifyReadableFileSize(_ fd: Int32, atLeast requiredSize: Int) throws {
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size >= Int64(requiredSize) else {
            throw HTTPBodyError.unreadable
        }
    }
}

extension BodyRef {
    public func openReadLease() throws -> HTTPBodyReadLease {
        switch self {
        case .memory(let data): return HTTPBodyReadLease(size: data.count, source: .memory(data), owner: nil)
        case .file(let url, let size):
            let clamped = max(0, size), fd = try HTTPBodyReadLease.openBorrowedFile(url)
            do { try HTTPBodyReadLease.verifyReadableFileSize(fd, atLeast: clamped) } catch {
                Darwin.close(fd)
                throw error
            }
            return HTTPBodyReadLease(size: clamped, source: .file(fd), owner: nil)
        case .managed(let handle): return try handle.registry.acquire(handle)
        }
    }
}
