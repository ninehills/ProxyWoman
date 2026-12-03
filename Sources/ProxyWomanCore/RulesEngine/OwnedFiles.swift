import Darwin
import Foundation
import os

public struct OwnedFileError: Error, Equatable, Sendable {
    public enum Code: String, Sendable, Equatable {
        case notRegularFile, sourceChanged, shortRead, fileTooLarge, capacityExceeded, insufficientDiskSpace
        case ioFailure, cancelled, unknownAsset, assetUnavailable, operationInFlight, chunkTooLarge, lengthMismatch, invalidName
    }
    public var code: Code
    public var errno: Int32?
    public init(_ code: Code, errno: Int32? = nil) { (self.code, self.errno) = (code, errno) }
    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.code == rhs.code }
}

package typealias OwnedFileRunner = @Sendable (@escaping @Sendable (_ active: Bool) -> Void) -> Void

package enum OwnedFileRunners {
    package static func serialQueue(label: String) -> OwnedFileRunner {
        let queue = DispatchQueue(label: label, qos: .utility)
        return { work in queue.async { work(true) } }
    }
}

package struct RegularFileIdentity: Sendable, Equatable {
    var device: Int32
    var inode: UInt64
    package var size: Int64
    var modifiedSeconds: Int
    var modifiedNanoseconds: Int
}

package enum OwnedFiles {
    package static func run<T: Sendable>(on runner: OwnedFileRunner, _ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            runner { active in
                guard active else { return cont.resume(throwing: OwnedFileError(.cancelled)) }
                cont.resume(with: Result { try body() })
            }
        }
    }

    package static func preparePrivateDirectory(_ directory: URL) throws {
        let path = directory.path
        if mkdir(path, 0o700) != 0, errno != EEXIST { throw OwnedFileError(.ioFailure, errno: errno) }
        var info = stat()
        guard lstat(path, &info) == 0 else { throw OwnedFileError(.ioFailure, errno: errno) }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { throw OwnedFileError(.notRegularFile) }
        if info.st_mode & 0o777 != 0o700, chmod(path, 0o700) != 0 { throw OwnedFileError(.ioFailure, errno: errno) }
    }

    package static func openRegularSource(_ url: URL) throws -> (descriptor: Int32, identity: RegularFileIdentity) {
        let fd = url.path.withCString { open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        guard fd >= 0 else { throw errno == ELOOP ? OwnedFileError(.notRegularFile) : OwnedFileError(.ioFailure, errno: errno) }
        do { return (fd, try identity(of: fd)) } catch {
            close(fd)
            throw error
        }
    }

    package static func identity(of descriptor: Int32) throws -> RegularFileIdentity {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw OwnedFileError(.ioFailure, errno: errno) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw OwnedFileError(.notRegularFile) }
        return RegularFileIdentity(
            device: info.st_dev, inode: info.st_ino, size: Int64(info.st_size),
            modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec)
    }

    package static func createExclusive(_ name: String, in directory: URL) throws -> Int32 {
        try checkName(name)
        let fd = directory.appendingPathComponent(name).path.withCString { open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600) }
        guard fd >= 0 else { throw OwnedFileError(.ioFailure, errno: errno) }
        return fd
    }

    package static func openOwned(_ name: String, in directory: URL) throws -> (descriptor: Int32, identity: RegularFileIdentity) {
        try checkName(name)
        return try openRegularSource(directory.appendingPathComponent(name))
    }

    package static func writeAll(_ descriptor: Int32, _ bytes: UnsafeRawBufferPointer) throws {
        var done = 0
        while done < bytes.count {
            let n = write(descriptor, bytes.baseAddress! + done, bytes.count - done)
            if n < 0 {
                if errno == EINTR { continue }
                throw OwnedFileError(errno == ENOSPC ? .insufficientDiskSpace : .ioFailure, errno: errno)
            }
            done += n
        }
    }

    package static func preadExact(_ descriptor: Int32, into buffer: UnsafeMutableRawBufferPointer, offset: Int64) throws {
        var done = 0
        while done < buffer.count {
            let n = pread(descriptor, buffer.baseAddress! + done, buffer.count - done, off_t(offset) + off_t(done))
            if n < 0 {
                if errno == EINTR { continue }
                throw OwnedFileError(.ioFailure, errno: errno)
            }
            if n == 0 { throw OwnedFileError(.shortRead) }
            done += n
        }
    }

    static func atomicWrite(
        tempName: String, finalName: String, in directory: URL,
        body: (Int32) throws -> Void, beforeSync: () throws -> Void = {}, beforeRename: () throws -> Void = {}
    ) throws {
        try preparePrivateDirectory(directory)
        let out = try createExclusive(tempName, in: directory)
        var published = false
        defer {
            close(out)
            if !published { unlinkOwned(tempName, in: directory) }
        }
        try body(out)
        try beforeSync()
        try sync(out, full: true)
        try beforeRename()
        try rename(tempName, to: finalName, in: directory)
        published = true
        try? syncDirectory(directory, full: true)
    }

    static func copyContents(
        from src: Int32, expected: RegularFileIdentity, to dst: Int32, in directory: URL,
        chunkBytes: Int, budgets: OwnedFileBudgets, isCancelled: () -> Bool = { false }, afterChunk: ((Int64) -> Void)? = nil
    ) throws {
        let chunk = max(1, chunkBytes), buf = UnsafeMutableRawBufferPointer.allocate(byteCount: chunk, alignment: 16)
        defer { buf.deallocate() }
        var copied: Int64 = 0
        while copied < expected.size {
            guard !isCancelled() else { throw OwnedFileError(.cancelled) }
            let count = Int(min(Int64(chunk), expected.size - copied))
            let res = try budgets.reserve(category: .io, bytes: Int64(count))
            defer { res.release() }
            try budgets.ensureFreeDisk(in: directory, adding: Int64(count))
            let slice = UnsafeMutableRawBufferPointer(rebasing: buf[0..<count])
            try preadExact(src, into: slice, offset: copied)
            try writeAll(dst, UnsafeRawBufferPointer(slice))
            copied += Int64(count)
            afterChunk?(copied)
        }
        var probe: UInt8 = 0
        guard pread(src, &probe, 1, off_t(copied)) == 0, try identity(of: src) == expected else { throw OwnedFileError(.sourceChanged) }
    }

    package static func sync(_ descriptor: Int32, full: Bool = false) throws {
        if full, fcntl(descriptor, F_FULLFSYNC) == 0 { return }
        guard fsync(descriptor) == 0 else { throw OwnedFileError(.ioFailure, errno: errno) }
    }

    package static func syncDirectory(_ directory: URL, full: Bool = false) throws {
        let fd = directory.path.withCString { open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        guard fd >= 0 else { throw OwnedFileError(.ioFailure, errno: errno) }
        defer { close(fd) }
        try sync(fd, full: full)
    }

    package static func isPrivateDirectory(_ directory: URL) -> Bool {
        var info = stat()
        return lstat(directory.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == getuid() && info.st_mode & 0o777 == 0o700
    }

    package static func sweep(_ directory: URL, keep: Set<String> = [], isOwnedName: (String) -> Bool) {
        guard isPrivateDirectory(directory), let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where !keep.contains(name) && isOwnedName(name) {
            var info = stat()
            if lstat(directory.appendingPathComponent(name).path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() {
                unlinkOwned(name, in: directory)
            }
        }
    }

    package static func isUUIDName(_ name: String, prefix: String = "", suffix: String = "") -> Bool {
        guard name.hasPrefix(prefix), name.hasSuffix(suffix), name.count > prefix.count + suffix.count else { return false }
        let stem = String(name.dropFirst(prefix.count).dropLast(suffix.count))
        return UUID(uuidString: stem)?.uuidString == stem
    }

    package static func rename(_ from: String, to: String, in directory: URL) throws {
        try checkName(from)
        try checkName(to)
        let rc = directory.appendingPathComponent(from).path.withCString { src in
            directory.appendingPathComponent(to).path.withCString { Darwin.rename(src, $0) }
        }
        guard rc == 0 else { throw OwnedFileError(.ioFailure, errno: errno) }
    }

    package static func unlinkOwned(_ name: String, in directory: URL) {
        guard (try? checkName(name)) != nil else { return }
        _ = directory.appendingPathComponent(name).path.withCString { unlink($0) }
    }

    private static func checkName(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", name.utf8.count <= 255,
            name.utf8.allSatisfy({ $0 == 45 || $0 == 95 || $0 == 46 || (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) })
        else { throw OwnedFileError(.invalidName) }
    }
}

package struct RegularFileCopy {
    package var source: URL, directory: URL, tempName: String, finalName: String, chunkBytes: Int
    package var budgets: OwnedFileBudgets, isCancelled: @Sendable () -> Bool, afterChunk: (@Sendable (Int64) -> Void)?

    package init(
        source: URL, directory: URL, tempName: String, finalName: String, chunkBytes: Int,
        budgets: OwnedFileBudgets, isCancelled: @escaping @Sendable () -> Bool, afterChunk: (@Sendable (Int64) -> Void)? = nil
    ) {
        (self.source, self.directory, self.tempName, self.finalName, self.chunkBytes, self.budgets, self.isCancelled, self.afterChunk) = (
            source, directory, tempName, finalName, chunkBytes, budgets, isCancelled, afterChunk)
    }

    package static func inspect(_ source: URL) throws -> RegularFileIdentity {
        let opened = try OwnedFiles.openRegularSource(source)
        close(opened.descriptor)
        return opened.identity
    }

    package func run(expected: RegularFileIdentity) throws {
        let opened = try OwnedFiles.openRegularSource(source)
        defer { close(opened.descriptor) }
        guard opened.identity == expected else { throw OwnedFileError(.sourceChanged) }
        try OwnedFiles.atomicWrite(tempName: tempName, finalName: finalName, in: directory, body: { out in
            try OwnedFiles.copyContents(from: opened.descriptor, expected: expected, to: out, in: directory, chunkBytes: chunkBytes, budgets: budgets, isCancelled: isCancelled, afterChunk: afterChunk)
            guard !isCancelled() else { throw OwnedFileError(.cancelled) }
        })
    }
}

public final class OwnedFileLease: Sendable {
    public let size: Int64, id: UUID
    private let descriptor: Int32, chunkBytes: Int, budgets: OwnedFileBudgets, runner: OwnedFileRunner, onRelease: @Sendable () -> Void
    private let state = OSAllocatedUnfairLock(initialState: (cancelled: false, closed: false, inFlight: false))

    package init(id: UUID, size: Int64, descriptor: Int32, chunkBytes: Int, budgets: OwnedFileBudgets, runner: @escaping OwnedFileRunner, onRelease: @escaping @Sendable () -> Void) {
        (self.id, self.size, self.descriptor, self.chunkBytes, self.budgets, self.runner, self.onRelease) = (
            id, size, descriptor, max(1, chunkBytes), budgets, runner, onRelease)
    }

    deinit { finish() }

    public func read(offset: Int64, maxBytes: Int) async throws -> Data {
        guard offset >= 0, offset <= size else { throw OwnedFileError(.ioFailure, errno: EINVAL) }
        let count = Int(min(Int64(max(0, min(maxBytes, chunkBytes))), size - offset))
        try state.withLock { s in
            guard !s.cancelled, !s.closed else { throw OwnedFileError(.cancelled) }
            guard !s.inFlight else { throw OwnedFileError(.operationInFlight) }
            s.inFlight = true
        }
        defer {
            if state.withLock({ s -> Bool in
                s.inFlight = false
                return s.cancelled && !s.closed
            }) { finish() }
        }
        guard count > 0 else { return Data() }
        let res = try budgets.reserve(category: .io, bytes: Int64(count))
        defer { res.release() }
        let fd = self.descriptor
        return try await OwnedFiles.run(on: runner) {
            var data = Data(count: count)
            try data.withUnsafeMutableBytes { try OwnedFiles.preadExact(fd, into: $0, offset: offset) }
            return data
        }
    }

    public func cancel() {
        if state.withLock({ s -> Bool in
            s.cancelled = true
            return !s.inFlight && !s.closed
        }) { finish() }
    }

    private func finish() {
        guard state.withLock({ s -> Bool in
            defer { s.closed = true }
            return !s.closed
        }) else { return }
        close(descriptor)
        onRelease()
    }
}

public enum OwnedFileBudgetCategory: String, Sendable, Hashable, CaseIterable { case asset, breakpoint, compose, io, editor, bodyScan }

public final class OwnedFileBudgets: Sendable {
    package struct Snapshot: Sendable, Equatable {
        package var bytes: [OwnedFileBudgetCategory: Int64]
        package var peak: [OwnedFileBudgetCategory: Int64]
        package var reservedBytes: Int64 { bytes.values.reduce(0, +) }
    }

    private let capacities: [OwnedFileBudgetCategory: Int64], minimumFreeDiskBytes: Int64, freeDiskBytes: @Sendable (URL) -> Int64?
    private let state = OSAllocatedUnfairLock(initialState: (bytes: [OwnedFileBudgetCategory: Int64](), peak: [OwnedFileBudgetCategory: Int64]()))

    public convenience init(limits: RulesLimits) { self.init(limits: limits, freeDiskBytes: Self.volumeFreeBytes) }

    package init(limits: RulesLimits, freeDiskBytes: @escaping @Sendable (URL) -> Int64?) {
        self.capacities = [
            .asset: Int64(max(0, limits.assetStoreBytes)), .breakpoint: Int64(max(0, limits.breakpointSpoolBytes)),
            .compose: Int64(max(0, limits.composeSpoolBytes)), .io: Int64(max(0, limits.ioBufferBytes)),
            .editor: Int64(max(0, limits.editorMemoryBytes)), .bodyScan: Int64(max(0, limits.bodyScanMemoryBytes)),
        ]
        (self.minimumFreeDiskBytes, self.freeDiskBytes) = (Int64(max(0, limits.minimumFreeDiskBytes)), freeDiskBytes)
    }

    public func reserve(category: OwnedFileBudgetCategory, bytes: Int64) throws -> OwnedFileReservation {
        try take(category, bytes)
        return OwnedFileReservation(budgets: self, category: category, bytes: bytes)
    }

    func reserveExisting(category: OwnedFileBudgetCategory, bytes: Int64) -> OwnedFileReservation {
        let clamped = max(0, bytes)
        state.withLock { s in
            let next = (s.bytes[category] ?? 0).addingReportingOverflow(clamped)
            s.bytes[category] = next.overflow ? .max : next.partialValue
            s.peak[category] = max(s.peak[category] ?? 0, s.bytes[category] ?? 0)
        }
        return OwnedFileReservation(budgets: self, category: category, bytes: clamped)
    }

    package func snapshot() -> Snapshot { state.withLock { Snapshot(bytes: $0.bytes.filter { $0.value != 0 }, peak: $0.peak) } }

    package func ensureFreeDisk(in directory: URL, adding bytes: Int64) throws {
        guard let free = freeDiskBytes(directory) else { throw OwnedFileError(.ioFailure) }
        let (after, overflow) = free.subtractingReportingOverflow(max(0, bytes))
        guard !overflow, after >= minimumFreeDiskBytes else { throw OwnedFileError(.insufficientDiskSpace) }
    }

    func take(_ category: OwnedFileBudgetCategory, _ bytes: Int64) throws {
        guard bytes >= 0 else { throw OwnedFileError(.capacityExceeded) }
        let cap = capacities[category] ?? 0
        try state.withLock { s in
            let (next, overflow) = (s.bytes[category] ?? 0).addingReportingOverflow(bytes)
            guard !overflow, next <= cap else { throw OwnedFileError(.capacityExceeded) }
            (s.bytes[category], s.peak[category]) = (next, max(s.peak[category] ?? 0, next))
        }
    }

    func give(_ category: OwnedFileBudgetCategory, _ bytes: Int64) {
        state.withLock { s in
            let cur = s.bytes[category] ?? 0
            precondition(bytes >= 0 && bytes <= cur, "owned file budget released more than reserved")
            s.bytes[category] = cur - bytes
        }
    }

    private static func volumeFreeBytes(_ dir: URL) -> Int64? {
        var info = statfs()
        guard dir.path.withCString({ statfs($0, &info) }) == 0 else { return nil }
        let (free, overflow) = Int64(info.f_bavail).multipliedReportingOverflow(by: Int64(info.f_bsize))
        return overflow ? .max : free
    }
}

public final class OwnedFileReservation: Sendable {
    public let category: OwnedFileBudgetCategory
    private let budgets: OwnedFileBudgets
    private let held: OSAllocatedUnfairLock<Int64?>

    init(budgets: OwnedFileBudgets, category: OwnedFileBudgetCategory, bytes: Int64) {
        (self.budgets, self.category, self.held) = (budgets, category, OSAllocatedUnfairLock(initialState: bytes))
    }

    deinit { release() }
    public var bytes: Int64 { held.withLock { $0 ?? 0 } }

    public func extend(by bytes: Int64) throws {
        try held.withLock { h in
            guard let cur = h else { throw OwnedFileError(.cancelled) }
            try budgets.take(category, bytes)
            h = cur + bytes
        }
    }

    public func release() {
        guard let bytes = held.withLock({ h -> Int64? in
            defer { h = nil }
            return h
        }) else { return }
        budgets.give(category, bytes)
    }
}

public struct ManagedAsset: Sendable, Equatable, Hashable, Codable, Identifiable {
    public var id: UUID
    public var size: Int64
    public var displayName: String
    public var importedAt: Date
    public init(id: UUID, size: Int64, displayName: String, importedAt: Date) {
        (self.id, self.size, self.displayName, self.importedAt) = (id, size, displayName, importedAt)
    }
}

public actor ManagedAssetStore {
    private struct Entry {
        var asset: ManagedAsset
        var reservation: OwnedFileReservation
        var leases = 0
        var draft: Bool
    }
    private static let assetSuffix = ".asset", tempPrefix = ".import-"

    private let directory: URL, limits: RulesLimits, budgets: OwnedFileBudgets
    nonisolated package var bodyBudgets: OwnedFileBudgets { budgets }
    private let runner: OwnedFileRunner, importRunner: OwnedFileRunner, afterChunk: (@Sendable (Int64) -> Void)?, mappedDirectories: MappedDirectoryResolver
    private var entries: [UUID: Entry] = [:], persisted: Set<UUID> = [], pending: [UUID: Set<UUID>] = [:]

    public init(directory: URL, limits: RulesLimits, budgets: OwnedFileBudgets) {
        self.init(directory: directory, limits: limits, budgets: budgets, afterChunk: nil)
    }

    package init(directory: URL, limits: RulesLimits, budgets: OwnedFileBudgets, afterChunk: (@Sendable (Int64) -> Void)?) {
        (self.directory, self.limits, self.budgets, self.afterChunk) = (directory, limits, budgets, afterChunk)
        self.runner = OwnedFileRunners.serialQueue(label: "proxywoman.managed-assets")
        self.importRunner = OwnedFileRunners.serialQueue(label: "proxywoman.managed-assets.import")
        self.mappedDirectories = MappedDirectoryResolver(limits: limits, budgets: budgets)
    }

    public nonisolated func directoryResolver() -> MappedDirectoryResolver { mappedDirectories }

    public func importFile(_ source: URL, displayName: String) async throws -> ManagedAsset {
        guard displayName.utf8.count <= limits.fieldBytes else { throw OwnedFileError(.invalidName) }
        let runner = self.importRunner
        let identity = try await OwnedFiles.run(on: runner) { try RegularFileCopy.inspect(source) }
        guard identity.size <= Int64(limits.assetFileBytes) else { throw OwnedFileError(.fileTooLarge) }
        let res = try budgets.reserve(category: .asset, bytes: identity.size)
        let id = UUID(), cancelled = OSAllocatedUnfairLock(initialState: false)
        let copy = RegularFileCopy(
            source: source, directory: directory, tempName: Self.tempPrefix + id.uuidString, finalName: Self.fileName(id),
            chunkBytes: limits.ioChunkBytes, budgets: budgets, isCancelled: { cancelled.withLock { $0 } }, afterChunk: afterChunk)
        do {
            try await withTaskCancellationHandler {
                try await OwnedFiles.run(on: runner) { try copy.run(expected: identity) }
            } onCancel: { cancelled.withLock { $0 = true } }
        } catch {
            res.release()
            throw error
        }
        return registerDraft(id: id, size: identity.size, displayName: displayName, reservation: res)
    }

    public func importStream(expectedSize: Int64, displayName: String, read: @escaping @Sendable (_ offset: Int64, _ maxBytes: Int) async throws -> Data) async throws -> ManagedAsset {
        guard displayName.utf8.count <= limits.fieldBytes else { throw OwnedFileError(.invalidName) }
        guard expectedSize >= 0 else { throw OwnedFileError(.lengthMismatch) }
        guard expectedSize <= Int64(limits.assetFileBytes) else { throw OwnedFileError(.fileTooLarge) }
        let res = try budgets.reserve(category: .asset, bytes: expectedSize)
        let id = UUID(), runner = self.importRunner, dir = self.directory, budgets = self.budgets, afterChunk = self.afterChunk
        let tempName = Self.tempPrefix + id.uuidString, finalName = Self.fileName(id), chunk = max(1, limits.ioChunkBytes)
        let output = OSAllocatedUnfairLock<Int32?>(initialState: nil)
        let takeFD: @Sendable () -> Int32? = {
            output.withLock { s -> Int32? in
                defer { s = nil }
                return s
            }
        }
        do {
            let fd = try await OwnedFiles.run(on: runner) {
                try OwnedFiles.preparePrivateDirectory(dir)
                let fd = try OwnedFiles.createExclusive(tempName, in: dir)
                output.withLock { $0 = fd }
                return fd
            }
            var copied: Int64 = 0
            while copied < expectedSize {
                if Task.isCancelled { throw OwnedFileError(.cancelled) }
                let wanted = Int(min(Int64(chunk), expectedSize - copied)), data = try await read(copied, wanted)
                if Task.isCancelled { throw OwnedFileError(.cancelled) }
                guard !data.isEmpty else { throw OwnedFileError(.shortRead) }
                guard data.count <= wanted else { throw OwnedFileError(.lengthMismatch) }
                let total = copied + Int64(data.count)
                try await OwnedFiles.run(on: runner) {
                    let ioRes = try budgets.reserve(category: .io, bytes: Int64(data.count))
                    defer { ioRes.release() }
                    try budgets.ensureFreeDisk(in: dir, adding: Int64(data.count))
                    try data.withUnsafeBytes { try OwnedFiles.writeAll(fd, $0) }
                    afterChunk?(total)
                }
                copied = total
            }
            if Task.isCancelled { throw OwnedFileError(.cancelled) }
            try await OwnedFiles.run(on: runner) {
                try OwnedFiles.sync(fd, full: true)
                if let open = takeFD() { close(open) }
                try OwnedFiles.rename(tempName, to: finalName, in: dir)
                try? OwnedFiles.syncDirectory(dir, full: true)
            }
        } catch {
            _ = try? await OwnedFiles.run(on: runner) {
                if let open = takeFD() { close(open) }
                OwnedFiles.unlinkOwned(tempName, in: dir)
            }
            res.release()
            throw error
        }
        return registerDraft(id: id, size: expectedSize, displayName: displayName, reservation: res)
    }

    private func registerDraft(id: UUID, size: Int64, displayName: String, reservation: OwnedFileReservation) -> ManagedAsset {
        let asset = ManagedAsset(id: id, size: size, displayName: displayName, importedAt: Date())
        entries[id] = Entry(asset: asset, reservation: reservation, draft: true)
        return asset
    }

    public func discardImports(_ ids: Set<UUID>) async {
        for id in ids where entries[id]?.draft == true {
            entries[id]?.draft = false
            await reclaimIfUnused(id)
        }
    }

    public func asset(_ id: UUID) -> ManagedAsset? { entries[id]?.asset }

    public func lease(_ id: UUID) async throws -> OwnedFileLease {
        guard entries[id] != nil else { throw OwnedFileError(.unknownAsset) }
        entries[id]?.leases += 1
        let name = Self.fileName(id), dir = self.directory, opened: (descriptor: Int32, identity: RegularFileIdentity)
        do { opened = try await OwnedFiles.run(on: runner) { try OwnedFiles.openOwned(name, in: dir) } } catch {
            await releaseLease(id)
            throw OwnedFileError(.assetUnavailable)
        }
        guard let size = entries[id]?.asset.size, opened.identity.size == size else {
            close(opened.descriptor)
            await releaseLease(id)
            throw OwnedFileError(.assetUnavailable)
        }
        return OwnedFileLease(id: id, size: size, descriptor: opened.descriptor, chunkBytes: limits.ioChunkBytes, budgets: budgets, runner: runner) { [weak self] in
            guard let self else { return }
            Task { await self.releaseLease(id) }
        }
    }

    public func prepareReferences(_ ids: Set<UUID>) async throws -> UUID {
        guard ids.allSatisfy({ entries[$0] != nil }) else { throw OwnedFileError(.unknownAsset) }
        let token = UUID()
        pending[token] = ids
        return token
    }

    public func commitReferences(_ token: UUID) async {
        guard let ids = pending.removeValue(forKey: token) else { return }
        let prev = persisted
        persisted = ids
        for id in ids { entries[id]?.draft = false }
        for id in prev.subtracting(ids) { await reclaimIfUnused(id) }
    }

    public func rollbackReferences(_ token: UUID) async {
        guard let ids = pending.removeValue(forKey: token) else { return }
        for id in ids { await reclaimIfUnused(id) }
    }

    func restorePersisted(_ assets: [ManagedAsset]) async {
        let dir = self.directory, names = assets.map { ($0, Self.fileName($0.id)) }
        let intact: Set<UUID> = (try? await OwnedFiles.run(on: runner) {
            Set(names.compactMap { item -> UUID? in
                guard let opened = try? OwnedFiles.openOwned(item.1, in: dir) else { return nil }
                close(opened.descriptor)
                return opened.identity.size == item.0.size ? item.0.id : nil
            })
        }) ?? []
        for a in assets where entries[a.id] == nil {
            entries[a.id] = Entry(asset: a, reservation: budgets.reserveExisting(category: .asset, bytes: intact.contains(a.id) ? a.size : 0), draft: false)
        }
        persisted = Set(assets.map(\.id))
    }

    func sweepOrphans() async {
        let known = Set(entries.keys.map(Self.fileName)), dir = self.directory
        _ = try? await OwnedFiles.run(on: runner) {
            OwnedFiles.sweep(dir, keep: known) { OwnedFiles.isUUIDName($0, suffix: Self.assetSuffix) || OwnedFiles.isUUIDName($0, prefix: Self.tempPrefix) }
        }
    }

    private func releaseLease(_ id: UUID) async {
        guard let n = entries[id]?.leases, n > 0 else { return }
        entries[id]?.leases = n - 1
        await reclaimIfUnused(id)
    }

    private func reclaimIfUnused(_ id: UUID) async {
        guard let e = entries[id], !e.draft, e.leases == 0, !persisted.contains(id), !pending.values.contains(where: { $0.contains(id) }) else { return }
        entries[id] = nil
        let name = Self.fileName(id), dir = self.directory
        _ = try? await OwnedFiles.run(on: runner) { OwnedFiles.unlinkOwned(name, in: dir) }
        e.reservation.release()
    }

    static func fileName(_ id: UUID) -> String { id.uuidString + assetSuffix }
}

public enum DirectorySubpath: Sendable, Equatable {
    case safe([String]), unsafe
    static let maxSegmentBytes = 255

    public static func resolve(pathAndQuery: String, prefix: String) -> DirectorySubpath {
        let path = Array(pathAndQuery.utf8), head = Array(prefix.utf8)
        guard path.starts(with: head) else { return .unsafe }
        var rest = path[head.count...]
        if let q = rest.firstIndex(of: 63) { rest = rest[..<q] }
        var segments: [String] = []
        for raw in rest.split(separator: 47, omittingEmptySubsequences: true) {
            guard let seg = decode(raw) else { return .unsafe }
            segments.append(seg)
        }
        return .safe(segments)
    }

    private static func decode(_ raw: ArraySlice<UInt8>) -> String? {
        func hex(_ b: UInt8) -> UInt8? { (48...57).contains(b) ? b - 48 : (97...102).contains(b) ? b - 87 : (65...70).contains(b) ? b - 55 : nil }
        var out: [UInt8] = [], i = raw.startIndex
        while i < raw.endIndex {
            if raw[i] == 37 {
                guard i + 2 < raw.endIndex, let hi = hex(raw[i + 1]), let lo = hex(raw[i + 2]) else { return nil }
                out.append((hi << 4) | lo)
                i += 3
            } else {
                out.append(raw[i])
                i += 1
            }
        }
        guard !out.isEmpty, out.count <= maxSegmentBytes, out.first != 46,
            !out.contains(where: { $0 < 0x20 || $0 == 0x7F || $0 == 47 || $0 == 92 }),
            let text = String(bytes: out, encoding: .utf8) else { return nil }
        return text
    }
}

public enum DirectoryResolution: Sendable { case file(OwnedFileLease, contentType: String), notFound, unsafe, methodNotAllowed, unavailable(OwnedFileError) }

public final class MappedDirectoryResolver: Sendable {
    private static let intermediateFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    private static let finalFlags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
    private static let missingErrors: Set<Int32> = [ENOENT, ENOTDIR, ELOOP, EACCES, EPERM, ENAMETOOLONG, EILSEQ, EISDIR, ENXIO, EOPNOTSUPP, ENODEV, EFTYPE]
    private let limits: RulesLimits, budgets: OwnedFileBudgets, runner: OwnedFileRunner

    package init(limits: RulesLimits, budgets: OwnedFileBudgets, runner: @escaping OwnedFileRunner = OwnedFileRunners.serialQueue(label: "proxywoman.map-directory")) {
        (self.limits, self.budgets, self.runner) = (limits, budgets, runner)
    }

    public func resolve(_ route: DirectoryRoute) async -> DirectoryResolution {
        switch Self.admit(route.subpath, method: route.method) {
        case .reject(let res): return res
        case .ok(let segs):
            let bookmark = route.action.bookmark, servesIndex = route.action.servesIndex
            return await onFileQueue { resolver in
                let root: URL
                do { root = try DirectoryBookmark.resolve(bookmark) }
                catch { return .unavailable(error as? OwnedFileError ?? OwnedFileError(.assetUnavailable)) }
                let scoped = root.startAccessingSecurityScopedResource()
                defer { if scoped { root.stopAccessingSecurityScopedResource() } }
                return resolver.walk(root: root, segments: segs, servesIndex: servesIndex)
            }
        }
    }

    package func resolve(root: URL, subpath: DirectorySubpath, method: String, servesIndex: Bool) async -> DirectoryResolution {
        switch Self.admit(subpath, method: method) {
        case .reject(let res): return res
        case .ok(let segs): return await onFileQueue { $0.walk(root: root, segments: segs, servesIndex: servesIndex) }
        }
    }

    private enum Admit { case ok([String]), reject(DirectoryResolution) }
    private static func admit(_ subpath: DirectorySubpath, method: String) -> Admit {
        guard case .safe(let segs) = subpath, segs.allSatisfy({ s in
            let b = s.utf8
            return !b.isEmpty && b.count <= DirectorySubpath.maxSegmentBytes && b.first != 46 && !b.contains(0) && !b.contains(47) && !b.contains(92)
        }) else { return .reject(.unsafe) }
        return (method == "GET" || method == "HEAD") ? .ok(segs) : .reject(.methodNotAllowed)
    }

    private func onFileQueue(_ body: @escaping @Sendable (MappedDirectoryResolver) -> DirectoryResolution) async -> DirectoryResolution {
        (try? await OwnedFiles.run(on: runner) { [self] in body(self) }) ?? .unavailable(OwnedFileError(.ioFailure))
    }

    private func walk(root: URL, segments: [String], servesIndex: Bool) -> DirectoryResolution {
        let rootFD = root.path.withCString { open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        guard rootFD >= 0 else { return .unavailable(OwnedFileError(.assetUnavailable, errno: errno)) }
        var cur = rootFD
        for (i, seg) in segments.enumerated() {
            let opened = Self.openChild(seg, of: cur, flags: i == segments.count - 1 ? Self.finalFlags : Self.intermediateFlags)
            close(cur)
            switch opened {
            case .ok(let next): cur = next
            case .fail(let res): return res
            }
        }
        return settle(cur, name: segments.last ?? "index.html", servesIndex: servesIndex)
    }

    private func settle(_ fd: Int32, name: String, servesIndex: Bool) -> DirectoryResolution {
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            let code = errno
            close(fd)
            return .unavailable(OwnedFileError(.ioFailure, errno: code))
        }
        switch info.st_mode & S_IFMT {
        case S_IFREG:
            guard info.st_size <= Int64(limits.assetFileBytes) else {
                close(fd)
                return .unavailable(OwnedFileError(.fileTooLarge))
            }
            return .file(OwnedFileLease(id: UUID(), size: Int64(info.st_size), descriptor: fd, chunkBytes: limits.ioChunkBytes, budgets: budgets, runner: runner, onRelease: {}), contentType: MIMETypes.contentType(forFileName: name))
        case S_IFDIR where servesIndex:
            let opened = Self.openChild("index.html", of: fd, flags: Self.finalFlags)
            close(fd)
            switch opened {
            case .ok(let idx): return settle(idx, name: "index.html", servesIndex: false)
            case .fail(let res): return res
            }
        default:
            close(fd)
            return .notFound
        }
    }

    private enum OpenChild { case ok(Int32), fail(DirectoryResolution) }
    private static func openChild(_ name: String, of dir: Int32, flags: Int32) -> OpenChild {
        while true {
            let fd = name.withCString { openat(dir, $0, flags) }
            if fd >= 0 { return .ok(fd) }
            let code = errno
            if code == EINTR { continue }
            return .fail(missingErrors.contains(code) ? .notFound : .unavailable(OwnedFileError(.ioFailure, errno: code)))
        }
    }
}

public enum DirectoryBookmark {
    public static func make(for directory: URL) throws -> Data {
        if let scoped = try? directory.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess], includingResourceValuesForKeys: nil, relativeTo: nil) { return scoped }
        do { return try directory.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) }
        catch { throw OwnedFileError(.assetUnavailable) }
    }

    public static func resolve(_ data: Data) throws -> URL {
        guard !data.isEmpty, data.count <= MapLocalDirectoryAction.maxBookmarkBytes else { throw OwnedFileError(.assetUnavailable) }
        func tryResolve(_ opts: URL.BookmarkResolutionOptions) -> URL? {
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: data, options: opts, relativeTo: nil, bookmarkDataIsStale: &stale), url.isFileURL else { return nil }
            return url
        }
        guard let url = tryResolve([.withSecurityScope, .withoutUI, .withoutMounting]) ?? tryResolve([.withoutUI, .withoutMounting]) else { throw OwnedFileError(.assetUnavailable) }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var info = stat()
        guard url.path.withCString({ stat($0, &info) }) == 0 else { throw OwnedFileError(.assetUnavailable, errno: errno) }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw OwnedFileError(.assetUnavailable) }
        return url
    }
}
