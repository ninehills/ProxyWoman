import Foundation
import os

final class BodyMemoryBudget: Sendable {
    private let limit: Int, used = OSAllocatedUnfairLock(initialState: 0)
    init(limit: Int) { self.limit = max(0, limit) }
    var usedBytes: Int { used.withLock { $0 } }
    func reserve(_ bytes: Int) -> Bool {
        bytes >= 0 && used.withLock { u in
            guard bytes <= limit - u else { return false }
            u += bytes
            return true
        }
    }
    func release(_ bytes: Int) {
        used.withLock { u in
            precondition(bytes >= 0 && bytes <= u, "Cannot release unreserved body memory")
            u -= bytes
        }
    }
}

public final class BodyCapture: @unchecked Sendable {
    public static let spillThreshold = 1_048_576, defaultMaxCapturedBytes = 50 * 1_048_576
    private let directory: URL, maxCapturedBytes: Int, budget: BodyMemoryBudget?, registry: HTTPBodyRegistry
    private var ownedID: HTTPBodyID?, memory = Data(), file: FileHandle?, fileSize = 0, finished = false
    private(set) var isTruncated = false
    init(directory: URL, maxCapturedBytes: Int = BodyCapture.defaultMaxCapturedBytes, budget: BodyMemoryBudget? = nil, registry: HTTPBodyRegistry = HTTPBodyRegistry()) {
        (self.registry, self.directory, self.maxCapturedBytes, self.budget) = (registry, directory, max(0, maxCapturedBytes), budget)
    }
    deinit {
        releaseMemory()
        if !finished { closeFile(abandon: true) }
    }
    public func append(_ bytes: some Sequence<UInt8>) {
        guard !finished, !isTruncated else { return }
        var chunk = Data(bytes)
        let room = maxCapturedBytes - (file == nil ? memory.count : fileSize)
        if chunk.count > room { (chunk, isTruncated) = (chunk.prefix(room), true) }
        guard !chunk.isEmpty else { return }
        if file != nil { write(chunk) }
        else if memory.count + chunk.count > Self.spillThreshold || budget?.reserve(chunk.count) == false {
            if spill() { write(chunk) }
        } else { memory.append(chunk) }
    }
    public func finish() -> (body: BodyRef?, truncated: Bool) {
        guard !finished else { return (nil, isTruncated) }
        finished = true
        if file != nil {
            closeFile(abandon: false)
            if fileSize > 0, let id = ownedID, let handle = registry.seal(id, size: fileSize) {
                ownedID = nil
                return (.managed(handle), isTruncated)
            }
            closeFile(abandon: true)
            return (nil, isTruncated)
        }
        defer { releaseMemory() }
        return (memory.isEmpty ? nil : .managed(registry.registerMemory(memory)), isTruncated)
    }
    private func releaseMemory() {
        let count = memory.count
        memory = Data()
        budget?.release(count)
    }
    private func closeFile(abandon: Bool) {
        try? file?.close()
        file = nil
        if abandon, let id = ownedID {
            ownedID = nil
            HTTPBodyRegistry.discard(registry.abandonProducer(id))
        }
    }
    private func spill() -> Bool {
        if (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil {
            for _ in 0..<8 {
                let url = directory.appendingPathComponent("\(UUID().uuidString).body")
                let fd = url.path.withCString { Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600) }
                if fd >= 0 {
                    (file, ownedID) = (FileHandle(fileDescriptor: fd, closeOnDealloc: true), registry.registerCreatedFile(url))
                    if write(memory) {
                        releaseMemory()
                        return true
                    }
                    fileSize = 0
                    closeFile(abandon: true)
                    return false
                }
                guard errno == EEXIST else { break }
            }
        }
        isTruncated = true
        return false
    }
    @discardableResult
    private func write(_ chunk: Data) -> Bool {
        guard let file, (try? file.write(contentsOf: chunk)) != nil else {
            isTruncated = true
            return false
        }
        fileSize += chunk.count
        return true
    }
}

public struct HTTPBodyID: Hashable, Sendable { let rawValue = UUID() }
public enum HTTPBodyError: Error, Equatable {
    case revoked, cancelled, invalidRange, unreadable
    public var isRevoked: Bool { self == .revoked }
}
public struct HTTPBodyHandle: Sendable, Equatable {
    public let id: HTTPBodyID
    public let size: Int
    public let isOnDisk: Bool
    let registry: HTTPBodyRegistry
    private let producer: HTTPBodyProducerClaim
    init(id: HTTPBodyID, size: Int, isOnDisk: Bool, registry: HTTPBodyRegistry) {
        (self.id, self.size, self.isOnDisk, self.registry, self.producer) = (id, size, isOnDisk, registry, HTTPBodyProducerClaim(registry: registry, id: id))
    }
    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id && lhs.registry === rhs.registry }
    func load(offset: Int, maxBytes: Int) throws -> Data {
        let lease = try registry.acquire(self), wanted = max(0, min(maxBytes, size - offset))
        defer { lease.cancel() }
        var data = Data(capacity: wanted)
        while data.count < wanted {
            let chunk = try lease.readChunkSync(offset: offset + data.count, maxBytes: wanted - data.count)
            guard !chunk.isEmpty else { throw HTTPBodyError.unreadable }
            data.append(chunk)
        }
        return data
    }
}
final class HTTPBodyProducerClaim: Sendable {
    let registry: HTTPBodyRegistry, id: HTTPBodyID
    init(registry: HTTPBodyRegistry, id: HTTPBodyID) { (self.registry, self.id) = (registry, id) }
    deinit { HTTPBodyRegistry.discard(registry.abandonProducer(id)) }
}

final class HTTPBodyRegistry: Sendable {
    enum RetainOutcome: Equatable { case rejected, first, alias }
    enum Storage { case memory(Data), file(URL) }
    struct OwnershipSnapshot: Equatable { var retainedBodies = 0, retainedMemoryBytes = 0, retainedDiskBytes = 0, producerClaims = 0, readers = 0, cells = 0 }
    private struct Cell {
        var storage: Storage, size: Int, flowReferences: [Int: Int] = [:], producerClaim = true, readers = 0
        var isLive: Bool { producerClaim || !flowReferences.isEmpty }
        var fileURL: URL? { if case .file(let url) = storage { url } else { nil } }
    }
    private let cells = OSAllocatedUnfairLock(initialState: [HTTPBodyID: Cell]())
    let readHook = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    private func insert(_ storage: Storage, size: Int) -> HTTPBodyID {
        let id = HTTPBodyID()
        cells.withLock { $0[id] = Cell(storage: storage, size: size) }
        return id
    }
    func registerCreatedFile(_ url: URL) -> HTTPBodyID { insert(.file(url), size: 0) }
    func registerMemory(_ data: Data) -> HTTPBodyHandle { HTTPBodyHandle(id: insert(.memory(data), size: data.count), size: data.count, isOnDisk: false, registry: self) }
    func seal(_ id: HTTPBodyID, size: Int) -> HTTPBodyHandle? {
        cells.withLock { c -> Bool in
            guard c[id] != nil else { return false }
            c[id]?.size = size
            return true
        } ? HTTPBodyHandle(id: id, size: size, isOnDisk: true, registry: self) : nil
    }
    private func release(_ id: HTTPBodyID, flowID: Int? = nil, reader: Bool = false) -> (Bool, URL?) {
        cells.withLock { c in
            guard var cell = c[id] else { return (false, nil) }
            var unref = false
            if let flowID {
                guard let n = cell.flowReferences[flowID], n > 0 else { return (false, nil) }
                cell.flowReferences[flowID] = n > 1 ? n - 1 : nil
                unref = cell.flowReferences.isEmpty
            } else if reader {
                guard cell.readers > 0 else { return (false, nil) }
                cell.readers -= 1
            } else {
                guard cell.producerClaim else { return (false, nil) }
                cell.producerClaim = false
            }
            let dead = !cell.isLive && cell.readers == 0
            c[id] = dead ? nil : cell
            return (unref, dead ? cell.fileURL : nil)
        }
    }
    func abandonProducer(_ id: HTTPBodyID) -> URL? { release(id).1 }
    func releaseReader(_ id: HTTPBodyID) -> URL? { release(id, reader: true).1 }
    func retainForFlow(_ handle: HTTPBodyHandle, flowID: Int) -> RetainOutcome {
        guard handle.registry === self else { return .rejected }
        return cells.withLock { c in
            guard var cell = c[handle.id], cell.isLive else { return .rejected }
            let out: RetainOutcome = cell.flowReferences.isEmpty ? .first : .alias
            (cell.flowReferences[flowID], cell.producerClaim) = (cell.flowReferences[flowID, default: 0] + 1, false)
            c[handle.id] = cell
            return out
        }
    }
    func releaseForFlow(_ handle: HTTPBodyHandle, flowID: Int) -> (unreferenced: Bool, reclaim: URL?) { handle.registry === self ? release(handle.id, flowID: flowID) : (false, nil) }
    func acquire(_ handle: HTTPBodyHandle) throws -> HTTPBodyReadLease {
        guard handle.registry === self else { throw HTTPBodyError.revoked }
        let (storage, size): (Storage, Int) = try cells.withLock { c in
            guard var cell = c[handle.id], cell.isLive else { throw HTTPBodyError.revoked }
            cell.readers += 1
            c[handle.id] = cell
            return (cell.storage, cell.size)
        }
        do {
            let src: HTTPBodyReadLease.Source = switch storage {
            case .memory(let data): .memory(data)
            case .file(let url): .file(try HTTPBodyReadLease.openBorrowedFile(url))
            }
            return HTTPBodyReadLease(size: size, source: src, owner: (self, handle.id))
        } catch {
            Self.discard(releaseReader(handle.id))
            throw error
        }
    }
    func isLive(_ id: HTTPBodyID) -> Bool { cells.withLock { $0[id]?.isLive ?? false } }
    func fileURL(for handle: HTTPBodyHandle) -> URL? { cells.withLock { $0[handle.id]?.fileURL } }
    func snapshot() -> OwnershipSnapshot {
        cells.withLock { c in
            c.values.reduce(into: OwnershipSnapshot(cells: c.count)) { s, cell in
                if !cell.flowReferences.isEmpty {
                    s.retainedBodies += 1
                    if case .memory = cell.storage { s.retainedMemoryBytes += cell.size } else { s.retainedDiskBytes += cell.size }
                }
                (s.producerClaims, s.readers) = (s.producerClaims + (cell.producerClaim ? 1 : 0), s.readers + cell.readers)
            }
        }
    }
    static func discard(_ url: URL?) { if let url { _ = url.path.withCString { Darwin.unlink($0) } } }
    static func discard(_ urls: [URL]) { urls.forEach { discard($0) } }
}

public final class HTTPBodyReadLease: Sendable {
    public static let maxReadBytes = 65_536
    enum Source: Sendable { case memory(Data), file(Int32) }
    private struct State { var cancelled = false, closed = false, inFlight = 0 }
    public let size: Int
    private let source: Source, owner: (registry: HTTPBodyRegistry, id: HTTPBodyID)?
    private let state = OSAllocatedUnfairLock(initialState: State()), queue = DispatchQueue(label: "proxywoman.body-read")
    init(size: Int, source: Source, owner: (registry: HTTPBodyRegistry, id: HTTPBodyID)?) { (self.size, self.source, self.owner) = (size, source, owner) }
    deinit { closeIf { _ in true } }
    public func read(offset: Int, maxBytes: Int) async throws -> Data {
        try Task.checkCancellation()
        try state.withLock { try ensureLive($0) }
        return try await withCheckedThrowingContinuation { cont in queue.async { cont.resume(with: Result { try self.readChunkSync(offset: offset, maxBytes: maxBytes) }) } }
    }
    public func readChunkSync(offset: Int, maxBytes: Int) throws -> Data {
        try withInFlightRead(offset: offset) {
            let count = min(max(0, maxBytes), Self.maxReadBytes, size - offset)
            guard count > 0 else { return Data() }
            return switch source {
            case .memory(let data): Data(data[(data.startIndex + offset)..<(data.startIndex + offset + count)])
            case .file(let fd): try Self.pread(fd, offset: offset, count: count)
            }
        }
    }
    public func withMappedBytes<T>(offset: Int = 0, count: Int? = nil, _ body: (UnsafeBufferPointer<UInt8>) throws -> T) throws -> T {
        try withInFlightRead(offset: offset) {
            let n = min(max(0, count ?? (size - offset)), size - offset)
            guard n > 0 else { return try body(UnsafeBufferPointer(start: nil, count: 0)) }
            func invoke(_ base: UnsafeRawPointer) throws -> T { try body(UnsafeBufferPointer(start: base.assumingMemoryBound(to: UInt8.self) + offset, count: n)) }
            switch source {
            case .memory(let data):
                return try data.withUnsafeBytes { raw in
                    guard offset + n <= raw.count, let base = raw.baseAddress else { throw HTTPBodyError.unreadable }
                    return try invoke(base)
                }
            case .file(let fd):
                try Self.verifyReadableFileSize(fd, atLeast: size)
                guard let base = Darwin.mmap(nil, size, PROT_READ, MAP_PRIVATE, fd, 0), base != MAP_FAILED else { throw HTTPBodyError.unreadable }
                defer { _ = Darwin.munmap(base, size) }
                _ = Darwin.madvise(base, size, MADV_SEQUENTIAL)
                return try invoke(base)
            }
        }
    }
    public func cancel() {
        closeIf { s in
            s.cancelled = true
            return s.inFlight == 0
        }
    }
    private func withInFlightRead<T>(offset: Int, _ body: () throws -> T) throws -> T {
        guard offset >= 0, offset <= size else { throw HTTPBodyError.invalidRange }
        try state.withLock { s in
            try ensureLive(s)
            s.inFlight += 1
        }
        defer {
            closeIf { s in
                s.inFlight -= 1
                return s.cancelled && s.inFlight == 0
            }
        }
        owner?.registry.readHook.withLock { $0 }?()
        return try body()
    }
    private func ensureLive(_ s: State) throws {
        guard !s.cancelled, !s.closed else { throw HTTPBodyError.cancelled }
        if let owner, !owner.registry.isLive(owner.id) { throw HTTPBodyError.revoked }
    }
    private func closeIf(_ update: (inout State) -> Bool) {
        guard state.withLockUnchecked({ s in
            guard update(&s) && !s.closed else { return false }
            s.closed = true
            return true
        }) else { return }
        if case .file(let fd) = source { Darwin.close(fd) }
        if let owner { HTTPBodyRegistry.discard(owner.registry.releaseReader(owner.id)) }
    }
    private static func pread(_ fd: Int32, offset: Int, count: Int) throws -> Data {
        var data = Data(count: count), done = 0
        while done < count {
            let n = data.withUnsafeMutableBytes { Darwin.pread(fd, $0.baseAddress! + done, count - done, off_t(offset + done)) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw HTTPBodyError.unreadable }
            done += n
        }
        return data
    }
    static func openBorrowedFile(_ url: URL, minSize: Int? = nil) throws -> Int32 {
        let fd = url.path.withCString { Darwin.open($0, O_RDONLY | O_CLOEXEC) }
        guard fd >= 0 else { throw HTTPBodyError.unreadable }
        guard let minSize else { return fd }
        do { try verifyReadableFileSize(fd, atLeast: minSize) } catch {
            Darwin.close(fd)
            throw error
        }
        return fd
    }
    static func verifyReadableFileSize(_ fd: Int32, atLeast requiredSize: Int) throws {
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size >= Int64(requiredSize) else { throw HTTPBodyError.unreadable }
    }
}
