import Foundation
import Testing
import os

@testable import FlowStore

private func makeFlow(_ id: Int) -> Flow {
    Flow(id: id, scheme: "https", method: "POST", host: "example.com", port: 443, path: "/stream/\(id)")
}

private func exists(_ url: URL) -> Bool {
    FileManager.default.fileExists(atPath: url.path)
}

private func makePatternData(count: Int, seed: UInt8 = 0) -> Data {
    var bytes = [UInt8](repeating: 0, count: count)
    for i in 0..<count {
        bytes[i] = UInt8((i &* 31 &+ Int(seed)) & 0xFF)
    }
    return Data(bytes)
}

private func captureBody(_ store: FlowStore, data: Data) throws -> BodyRef {
    let capture = store.makeBodyCapture()
    capture.append(data)
    return try #require(capture.finish().body)
}

private func writeTempFile(in directory: URL, data: Data, name: String = "\(UUID().uuidString).bin") throws -> URL {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent(name)
    try data.write(to: url)
    return url
}

private struct SentinelError: Error, Equatable {}

@Suite struct HTTPBodyStreamingReadTests {
    // MARK: - BodyRef.openReadLease()

    @Test func openReadLeaseCoversMemoryFileAndManagedBodies() throws {
        let env = TestEnvironment()
        defer { env.cleanUp() }
        let store = env.store

        // 1. Borrowed .memory (including non-zero startIndex Data slice and empty Data)
        let full = Data([10, 20, 30, 40, 50, 60])
        let sliced = full[2..<5]
        #expect(sliced.startIndex == 2)
        let memoryLease = try BodyRef.memory(sliced).openReadLease()
        defer { memoryLease.cancel() }
        #expect(memoryLease.size == 3)
        #expect(try memoryLease.readChunkSync(offset: 0, maxBytes: 10) == Data([30, 40, 50]))
        let mappedSlice = try memoryLease.withMappedBytes(offset: 1, count: 2) { Data($0) }
        #expect(mappedSlice == Data([40, 50]))

        let emptyMemoryLease = try BodyRef.memory(Data()).openReadLease()
        defer { emptyMemoryLease.cancel() }
        #expect(emptyMemoryLease.size == 0)
        #expect(try emptyMemoryLease.readChunkSync(offset: 0, maxBytes: 16).isEmpty)
        #expect(try emptyMemoryLease.withMappedBytes { $0.count } == 0)

        // 2. Borrowed .file (exact size, prefix size, empty file; never deleted on cancel)
        let fileBytes = makePatternData(count: 1024, seed: 7)
        let fileURL = try writeTempFile(in: env.directory, data: fileBytes)
        let fileLease = try BodyRef.file(fileURL, size: 1024).openReadLease()
        #expect(fileLease.size == 1024)
        #expect(try fileLease.withMappedBytes { Data($0) } == fileBytes)
        fileLease.cancel()
        #expect(exists(fileURL))

        let prefixFileLease = try BodyRef.file(fileURL, size: 128).openReadLease()
        defer { prefixFileLease.cancel() }
        #expect(prefixFileLease.size == 128)
        #expect(try prefixFileLease.withMappedBytes { Data($0) } == fileBytes.prefix(128))

        let emptyFileURL = try writeTempFile(in: env.directory, data: Data())
        let emptyFileLease = try BodyRef.file(emptyFileURL, size: 0).openReadLease()
        defer { emptyFileLease.cancel() }
        #expect(emptyFileLease.size == 0)
        #expect(try emptyFileLease.withMappedBytes { $0.count } == 0)
        #expect(try emptyFileLease.readChunkSync(offset: 0, maxBytes: 10).isEmpty)

        // 3. Managed in-memory via BodyCapture
        let smallPayload = makePatternData(count: 4096, seed: 3)
        let managedMemRef = try captureBody(store, data: smallPayload)
        guard case .managed(let memHandle) = managedMemRef else {
            Issue.record("expected managed handle for in-memory capture")
            return
        }
        #expect(!memHandle.isOnDisk)
        let memFlowID = store.begin(makeFlow)
        store.update(memFlowID) { $0.requestBody = managedMemRef }
        let managedMemLease = try managedMemRef.openReadLease()
        defer { managedMemLease.cancel() }
        #expect(managedMemLease.size == smallPayload.count)
        #expect(try managedMemLease.withMappedBytes { Data($0) } == smallPayload)

        // 4. Managed spilled-to-disk via BodyCapture
        let spillSize = BodyCapture.spillThreshold + 4096
        let spillPayload = makePatternData(count: spillSize, seed: 11)
        let spilledRef = try captureBody(store, data: spillPayload)
        guard case .managed(let diskHandle) = spilledRef else {
            Issue.record("expected managed handle for spilled capture")
            return
        }
        #expect(diskHandle.isOnDisk)
        let diskFlowID = store.begin(makeFlow)
        store.update(diskFlowID) { $0.responseBody = spilledRef }
        let spilledLease = try spilledRef.openReadLease()
        defer { spilledLease.cancel() }
        #expect(spilledLease.size == spillSize)
        #expect(try spilledLease.withMappedBytes { Data($0) } == spillPayload)
    }

    @Test func openReadLeaseRejectsMissingDirectoryAndTruncatedBorrowedFiles() throws {
        let env = TestEnvironment()
        defer { env.cleanUp() }

        let missingURL = env.directory.appendingPathComponent("does-not-exist.body")
        #expect(throws: HTTPBodyError.unreadable) {
            _ = try BodyRef.file(missingURL, size: 10).openReadLease()
        }

        try FileManager.default.createDirectory(at: env.directory, withIntermediateDirectories: true)
        #expect(throws: HTTPBodyError.unreadable) {
            _ = try BodyRef.file(env.directory, size: 0).openReadLease()
        }

        let shortURL = try writeTempFile(in: env.directory, data: Data([1, 2, 3, 4]))
        #expect(throws: HTTPBodyError.unreadable) {
            _ = try BodyRef.file(shortURL, size: 5).openReadLease()
        }
    }

    // MARK: - HTTPBodyReadLease.readChunkSync

    @Test func readChunkSyncIteratesAcross64KiBBoundaryAndExactEOF() throws {
        let env = TestEnvironment()
        defer { env.cleanUp() }
        let store = env.store

        // Test non-multiple > 64 KiB on in-memory managed body
        let memSize = HTTPBodyReadLease.maxReadBytes * 3 + 1_234
        let memPayload = makePatternData(count: memSize, seed: 2)
        let memRef = store.makeManagedBody(memPayload)
        let memFlow = store.begin(makeFlow)
        store.update(memFlow) { $0.requestBody = memRef }

        let memLease = try memRef.openReadLease()
        defer { memLease.cancel() }

        var collected = Data()
        var chunkSizes: [Int] = []
        var offset = 0
        while true {
            let chunk = try memLease.readChunkSync(offset: offset, maxBytes: 1_000_000)
            if chunk.isEmpty { break }
            chunkSizes.append(chunk.count)
            collected.append(chunk)
            offset += chunk.count
        }
        #expect(collected == memPayload)
        #expect(chunkSizes == [65_536, 65_536, 65_536, 1_234])
        #expect(offset == memSize)
        #expect(try memLease.readChunkSync(offset: memSize, maxBytes: 64).isEmpty)
        #expect(try memLease.readChunkSync(offset: 0, maxBytes: 0).isEmpty)
        #expect(try memLease.readChunkSync(offset: 0, maxBytes: -10).isEmpty)
        #expect(throws: HTTPBodyError.invalidRange) { _ = try memLease.readChunkSync(offset: -1, maxBytes: 1) }
        #expect(throws: HTTPBodyError.invalidRange) { _ = try memLease.readChunkSync(offset: memSize + 1, maxBytes: 1) }

        // Test exact multiple of 64 KiB on spilled-to-disk body (17 * 65_536 = 1_114_112 > 1 MiB)
        let diskSize = HTTPBodyReadLease.maxReadBytes * 17
        let diskPayload = makePatternData(count: diskSize, seed: 5)
        let diskRef = try captureBody(store, data: diskPayload)
        let diskFlow = store.begin(makeFlow)
        store.update(diskFlow) { $0.responseBody = diskRef }

        let diskLease = try diskRef.openReadLease()
        defer { diskLease.cancel() }

        var diskCollected = Data()
        diskCollected.reserveCapacity(diskSize)
        var diskOffset = 0
        var iterations = 0
        while true {
            let chunk = try diskLease.readChunkSync(offset: diskOffset, maxBytes: HTTPBodyReadLease.maxReadBytes * 2)
            if chunk.isEmpty { break }
            #expect(chunk.count == HTTPBodyReadLease.maxReadBytes)
            diskCollected.append(chunk)
            diskOffset += chunk.count
            iterations += 1
        }
        #expect(iterations == 17)
        #expect(diskCollected == diskPayload)
        #expect(try diskLease.readChunkSync(offset: diskSize, maxBytes: 1).isEmpty)

        diskLease.cancel()
        #expect(throws: HTTPBodyError.cancelled) { _ = try diskLease.readChunkSync(offset: 0, maxBytes: 1) }
    }

    // MARK: - HTTPBodyReadLease.withMappedBytes

    @Test func withMappedBytesSupportsMemoryDiskSubRangesAndEmptySlices() throws {
        let env = TestEnvironment()
        defer { env.cleanUp() }
        let store = env.store

        let memPayload = makePatternData(count: 10_000, seed: 13)
        let memLease = try BodyRef.memory(memPayload).openReadLease()
        defer { memLease.cancel() }

        #expect(try memLease.withMappedBytes { Data($0) } == memPayload)
        #expect(try memLease.withMappedBytes(offset: 123, count: 456) { Data($0) } == memPayload[123..<(123 + 456)])
        #expect(try memLease.withMappedBytes(offset: 9_900, count: 500) { Data($0) } == memPayload[9_900..<10_000])
        let emptyMemSlice = try memLease.withMappedBytes(offset: 500, count: 0) { ($0.baseAddress == nil, $0.count) }
        #expect(emptyMemSlice.0)
        #expect(emptyMemSlice.1 == 0)
        #expect(try memLease.withMappedBytes(offset: 500, count: -5) { $0.count } == 0)
        #expect(try memLease.withMappedBytes(offset: 10_000, count: 100) { $0.count } == 0)
        #expect(throws: HTTPBodyError.invalidRange) { _ = try memLease.withMappedBytes(offset: -1) { $0.count } }
        #expect(throws: HTTPBodyError.invalidRange) { _ = try memLease.withMappedBytes(offset: 10_001) { $0.count } }

        // Spilled disk body
        let spillSize = BodyCapture.spillThreshold + 8_192
        let spillPayload = makePatternData(count: spillSize, seed: 19)
        let spillRef = try captureBody(store, data: spillPayload)
        let flowID = store.begin(makeFlow)
        store.update(flowID) { $0.responseBody = spillRef }

        let spillLease = try spillRef.openReadLease()
        defer { spillLease.cancel() }

        #expect(try spillLease.withMappedBytes { Data($0) } == spillPayload)
        let midOffset = 70_001 // intentionally unaligned to page boundary
        let midCount = 131_073
        let midSlice = try spillLease.withMappedBytes(offset: midOffset, count: midCount) { Data($0) }
        #expect(midSlice == spillPayload[midOffset..<(midOffset + midCount)])

        let tailSlice = try spillLease.withMappedBytes(offset: spillSize - 50, count: 999) { Data($0) }
        #expect(tailSlice == spillPayload[(spillSize - 50)..<spillSize])

        let emptySpillSlice = try spillLease.withMappedBytes(offset: 100, count: 0) { ($0.baseAddress == nil, $0.count) }
        #expect(emptySpillSlice.0)
        #expect(emptySpillSlice.1 == 0)
        #expect(try spillLease.withMappedBytes(offset: spillSize) { $0.count } == 0)
        #expect(throws: HTTPBodyError.invalidRange) { _ = try spillLease.withMappedBytes(offset: -1) { $0.count } }
        #expect(throws: HTTPBodyError.invalidRange) { _ = try spillLease.withMappedBytes(offset: spillSize + 1) { $0.count } }

        // Error thrown from body closure propagates and leaves lease clean
        #expect(throws: SentinelError()) {
            try spillLease.withMappedBytes(offset: 0, count: 64) { _ in throw SentinelError() }
        }
        #expect(try spillLease.withMappedBytes(offset: 0, count: 16) { Data($0) } == spillPayload.prefix(16))

        spillLease.cancel()
        #expect(throws: HTTPBodyError.cancelled) { _ = try spillLease.withMappedBytes { $0.count } }
    }

    @Test func withMappedBytesGuardsAgainstExternalTruncationWithoutSIGBUS() throws {
        let env = TestEnvironment()
        defer { env.cleanUp() }
        let store = env.store

        // 1. Borrowed file truncated after lease was opened
        let borrowedURL = try writeTempFile(in: env.directory, data: makePatternData(count: 16_384, seed: 1))
        let borrowedLease = try BodyRef.file(borrowedURL, size: 16_384).openReadLease()
        defer { borrowedLease.cancel() }

        let truncateHandle = try FileHandle(forWritingTo: borrowedURL)
        try truncateHandle.truncate(atOffset: 4_096)
        try truncateHandle.close()

        #expect(throws: HTTPBodyError.unreadable) {
            _ = try borrowedLease.withMappedBytes { Data($0) }
        }

        // 2. Managed spilled file truncated externally after lease was opened
        let spillSize = BodyCapture.spillThreshold + 4_096
        let spillRef = try captureBody(store, data: makePatternData(count: spillSize, seed: 4))
        let spillURL = try #require(store.spillURL(of: spillRef))
        let flowID = store.begin(makeFlow)
        store.update(flowID) { $0.requestBody = spillRef }

        let managedLease = try spillRef.openReadLease()
        defer { managedLease.cancel() }

        let managedTruncate = try FileHandle(forWritingTo: spillURL)
        try managedTruncate.truncate(atOffset: 1_024)
        try managedTruncate.close()

        #expect(throws: HTTPBodyError.unreadable) {
            _ = try managedLease.withMappedBytes { Data($0) }
        }
    }

    // MARK: - Revocation and Deferred Unlink

    @Test func clearAndEvictionRevokeSyncAndMappedReads() throws {
        let env = TestEnvironment(maxFlows: 1)
        defer { env.cleanUp() }
        let store = env.store

        // 1. Revocation via eviction (maxFlows == 1)
        let firstSize = BodyCapture.spillThreshold + 128
        let firstRef = try captureBody(store, data: makePatternData(count: firstSize, seed: 1))
        let firstURL = try #require(store.spillURL(of: firstRef))
        let firstID = store.begin(makeFlow)
        store.update(firstID) { $0.responseBody = firstRef }

        let firstLease = try firstRef.openReadLease()
        #expect(store.bodyOwnershipSnapshot().readers == 1)

        // Adding a second flow evicts the first flow.
        let secondRef = store.makeManagedBody(Data("second".utf8))
        let secondID = store.begin(makeFlow)
        store.update(secondID) { $0.responseBody = secondRef }
        #expect(store.flow(firstID) == nil)
        #expect(exists(firstURL), "open lease keeps evicted spill file alive until released")

        #expect(throws: HTTPBodyError.revoked) { _ = try firstLease.readChunkSync(offset: 0, maxBytes: 16) }
        #expect(throws: HTTPBodyError.revoked) { _ = try firstLease.withMappedBytes(offset: 0, count: 16) { $0.count } }
        #expect(throws: HTTPBodyError.revoked) { _ = try firstLease.withMappedBytes(offset: 0, count: 0) { $0.count } }
        #expect(throws: HTTPBodyError.revoked) { _ = try firstRef.openReadLease() }

        firstLease.cancel()
        #expect(!exists(firstURL))

        // 2. Revocation via clear()
        let secondLease = try secondRef.openReadLease()
        store.clear()
        #expect(throws: HTTPBodyError.revoked) { _ = try secondLease.readChunkSync(offset: 0, maxBytes: 6) }
        #expect(throws: HTTPBodyError.revoked) { _ = try secondLease.withMappedBytes { $0.count } }
        #expect(throws: HTTPBodyError.revoked) { _ = try secondRef.openReadLease() }
        secondLease.cancel()
        #expect(store.bodyOwnershipSnapshot() == .init())
    }

    @Test func inFlightWithMappedBytesCompletesSafelyAcrossClearAndDefersUnlink() throws {
        let env = TestEnvironment()
        defer { env.cleanUp() }
        let store = env.store

        let size = BodyCapture.spillThreshold + 2_048
        let payload = makePatternData(count: size, seed: 23)
        let ref = try captureBody(store, data: payload)
        let url = try #require(store.spillURL(of: ref))
        let flowID = store.begin(makeFlow)
        store.update(flowID) { $0.responseBody = ref }

        let lease = try ref.openReadLease()

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let resultBox = OSAllocatedUnfairLock<Result<Data, any Error>?>(initialState: nil)

        DispatchQueue(label: "streaming-tests.mapped-inflight").async {
            let outcome = Result<Data, any Error> {
                try lease.withMappedBytes(offset: 512, count: size - 1024) { buffer in
                    entered.signal()
                    _ = release.wait(timeout: .now() + 10)
                    return Data(buffer)
                }
            }
            resultBox.withLock { $0 = outcome }
            finished.signal()
        }

        try #require(entered.wait(timeout: .now() + 10) == .success)

        // Revoke the body while withMappedBytes is active inside its closure.
        store.clear()
        #expect(exists(url), "spill file must not be unlinked while mapped in-flight")
        #expect(throws: HTTPBodyError.revoked) { _ = try ref.openReadLease() }
        #expect(throws: HTTPBodyError.revoked) { _ = try lease.readChunkSync(offset: 0, maxBytes: 16) }
        #expect(throws: HTTPBodyError.revoked) { _ = try lease.withMappedBytes(offset: 0, count: 16) { $0.count } }

        // Allow the in-flight mapping to finish reading and return.
        release.signal()
        try #require(finished.wait(timeout: .now() + 10) == .success)

        let mappedData = try #require(resultBox.withLock { $0 }).get()
        #expect(mappedData == payload[512..<(size - 512)])
        #expect(exists(url), "lease still owns its reader slot until cancelled")

        lease.cancel()
        #expect(!exists(url), "spill file must be unlinked once lease is cancelled")
        #expect(store.bodyOwnershipSnapshot() == .init())
    }

    @Test func cancelDuringInFlightWithMappedBytesDefersCloseAndUnlinkUntilReturn() throws {
        let env = TestEnvironment()
        defer { env.cleanUp() }
        let store = env.store

        let size = BodyCapture.spillThreshold + 1_024
        let payload = makePatternData(count: size, seed: 29)
        let ref = try captureBody(store, data: payload)
        let url = try #require(store.spillURL(of: ref))
        let flowID = store.begin(makeFlow)
        store.update(flowID) { $0.requestBody = ref }

        let lease = try ref.openReadLease()

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let resultBox = OSAllocatedUnfairLock<Result<Data, any Error>?>(initialState: nil)

        DispatchQueue(label: "streaming-tests.mapped-cancel-inflight").async {
            let outcome = Result<Data, any Error> {
                try lease.withMappedBytes { buffer in
                    entered.signal()
                    _ = release.wait(timeout: .now() + 10)
                    return Data(buffer)
                }
            }
            resultBox.withLock { $0 = outcome }
            finished.signal()
        }

        try #require(entered.wait(timeout: .now() + 10) == .success)

        // Both clear the store AND cancel the lease while withMappedBytes is in flight.
        store.clear()
        lease.cancel()
        #expect(exists(url), "inFlight pin must prevent unlink before withMappedBytes returns")
        #expect(throws: HTTPBodyError.cancelled) { _ = try lease.readChunkSync(offset: 0, maxBytes: 1) }
        #expect(throws: HTTPBodyError.cancelled) { _ = try lease.withMappedBytes { $0.count } }

        release.signal()
        try #require(finished.wait(timeout: .now() + 10) == .success)

        let mappedData = try #require(resultBox.withLock { $0 }).get()
        #expect(mappedData == payload)
        #expect(!exists(url), "end() must close and unlink as soon as inFlight reaches zero")
        #expect(store.bodyOwnershipSnapshot() == .init())
    }

    @Test func reentrantCancelInsideWithMappedBytesDoesNotDeadlockOrUnlinkEarly() throws {
        let env = TestEnvironment()
        defer { env.cleanUp() }
        let store = env.store

        let size = BodyCapture.spillThreshold + 256
        let payload = makePatternData(count: size, seed: 41)
        let ref = try captureBody(store, data: payload)
        let url = try #require(store.spillURL(of: ref))
        let flowID = store.begin(makeFlow)
        store.update(flowID) { $0.responseBody = ref }

        let lease = try ref.openReadLease()
        var existedDuringBody = false
        let readBytes = try lease.withMappedBytes { buffer -> Data in
            store.clear()
            lease.cancel()
            existedDuringBody = exists(url)
            return Data(buffer)
        }
        #expect(existedDuringBody)
        #expect(readBytes == payload)
        #expect(!exists(url))
        #expect(store.bodyOwnershipSnapshot() == .init())
    }

    @Test func withMappedBytesInvokesReadHookBeforeMapping() throws {
        let env = TestEnvironment()
        defer { env.cleanUp() }
        let store = env.store

        let ref = store.makeManagedBody(Data("hook-check".utf8))
        let flowID = store.begin(makeFlow)
        store.update(flowID) { $0.requestBody = ref }
        let lease = try ref.openReadLease()
        defer { lease.cancel() }

        let hookFired = OSAllocatedUnfairLock(initialState: 0)
        store.bodies.readHook.withLock { $0 = { hookFired.withLock { $0 += 1 } } }
        defer { store.bodies.readHook.withLock { $0 = nil } }

        let bytes = try lease.withMappedBytes { Data($0) }
        #expect(bytes == Data("hook-check".utf8))
        #expect(hookFired.withLock { $0 } == 1)

        // Even an empty sub-range invokes readHook and checks availability.
        #expect(try lease.withMappedBytes(offset: 0, count: 0) { $0.count } == 0)
        #expect(hookFired.withLock { $0 } == 2)
    }

    // MARK: - HTTPBodySlice.openReadLease()

    @Test func bodySliceOpenReadLeaseClampsBoundsAndStreamsSubSlices() throws {
        let env = TestEnvironment()
        defer { env.cleanUp() }
        let store = env.store

        let spillSize = BodyCapture.spillThreshold + 4_096
        let payload = makePatternData(count: spillSize, seed: 37)
        let ref = try captureBody(store, data: payload)
        let flowID = store.begin(makeFlow)
        store.update(flowID) { $0.responseBody = ref }

        // 1. Exact interior sub-slice
        let interior = HTTPBodySlice(ref: ref, offset: 1_000, count: 150_000)
        let (lease1, offset1, count1) = try interior.openReadLease()
        defer { lease1.cancel() }
        #expect(offset1 == 1_000)
        #expect(count1 == 150_000)
        let mapped1 = try lease1.withMappedBytes(offset: offset1, count: count1) { Data($0) }
        #expect(mapped1 == payload[1_000..<151_000])

        // Stream the same slice via readChunkSync across 64 KiB boundary
        var streamed = Data()
        var cursor = 0
        while cursor < count1 {
            let chunk = try lease1.readChunkSync(offset: offset1 + cursor, maxBytes: count1 - cursor)
            #expect(!chunk.isEmpty)
            streamed.append(chunk)
            cursor += chunk.count
        }
        #expect(streamed == payload[1_000..<151_000])

        // 2. Truncated slice (count exceeds remaining body bytes)
        let truncated = HTTPBodySlice(ref: ref, offset: spillSize - 500, count: 10_000)
        let (lease2, offset2, count2) = try truncated.openReadLease()
        defer { lease2.cancel() }
        #expect(offset2 == spillSize - 500)
        #expect(count2 == 500)
        #expect(try lease2.withMappedBytes(offset: offset2, count: count2) { Data($0) } == payload[(spillSize - 500)..<spillSize])

        // 3. Offset past end of kept body clamps offset to lease.size and count to 0
        let pastEnd = HTTPBodySlice(ref: ref, offset: spillSize + 999, count: 500)
        let (lease3, offset3, count3) = try pastEnd.openReadLease()
        defer { lease3.cancel() }
        #expect(offset3 == spillSize)
        #expect(count3 == 0)
        #expect(try lease3.withMappedBytes(offset: offset3, count: count3) { $0.count } == 0)
        #expect(try lease3.readChunkSync(offset: offset3, maxBytes: count3).isEmpty)

        // 4. Empty slice
        let empty = HTTPBodySlice(ref: ref, offset: 42, count: 0)
        let (lease4, offset4, count4) = try empty.openReadLease()
        defer { lease4.cancel() }
        #expect(offset4 == 42)
        #expect(count4 == 0)
        #expect(try lease4.withMappedBytes(offset: offset4, count: count4) { $0.count } == 0)

        // 5. Revoked slice throws .revoked
        lease1.cancel()
        lease2.cancel()
        lease3.cancel()
        lease4.cancel()
        store.clear()
        #expect(throws: HTTPBodyError.revoked) { _ = try interior.openReadLease() }
        #expect(store.bodyOwnershipSnapshot() == .init())
    }
}
