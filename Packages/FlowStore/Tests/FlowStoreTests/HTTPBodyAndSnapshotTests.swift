import Foundation
import Testing
import os
@testable import ProxyWomanCore

@Suite struct HTTPBodyAndSnapshotTests {
    @Test func captureSpillCapAndMemoryBudget() throws {
        let env = TestEnv(maxCaptured: 12, maxActive: 8)
        defer { env.cleanUp() }
        let c1 = env.store.makeBodyCapture(), c2 = env.store.makeBodyCapture()
        c1.append(Data("123456".utf8))
        c2.append(Data("abcdefghij".utf8))
        let (r1, t1) = c1.finish(), (r2, t2) = c2.finish()
        #expect(!t1 && !t2 && r1?.size == 6 && r2?.size == 10 && c1.finish().body == nil)
        if case .managed(let h1) = r1, case .managed(let h2) = r2 { #expect(!h1.isOnDisk && h2.isOnDisk) }
        else { Issue.record("Expected managed handles") }
        let cap = env.store.makeBodyCapture()
        cap.append(Data(repeating: 65, count: 20))
        let (capped, truncated) = cap.finish()
        #expect(truncated && capped?.size == 12 && env.store.makeBodyCapture().finish().body == nil)

        let blockedDir = env.dir.appendingPathComponent("file-not-dir")
        try FileManager.default.createDirectory(at: env.dir, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: blockedDir)
        let bad = BodyCapture(directory: blockedDir, maxCapturedBytes: 100, budget: BodyMemoryBudget(limit: 4))
        bad.append(Data("1234".utf8))
        bad.append(Data("5678".utf8))
        let (partial, badTrunc) = bad.finish()
        #expect(try badTrunc && partial?.load() == Data("1234".utf8))

        let budget = BodyMemoryBudget(limit: 100)
        #expect(budget.reserve(100) && !budget.reserve(1))
        budget.release(100)
        #expect(budget.usedBytes == 0 && BodyMemoryBudget(limit: 0).reserve(0) && !BodyMemoryBudget(limit: -1).reserve(1))
        let ext = env.dir.appendingPathComponent("ref.bin")
        try Data("abcdef".utf8).write(to: ext)
        #expect(try BodyRef.memory(Data("hello".utf8)).load(maxBytes: 3) == (Data("hel".utf8), true))
        #expect(try BodyRef.file(ext, size: 6).load(maxBytes: 4) == (Data("abcd".utf8), true))
        #expect(throws: Error.self) { try BodyRef.file(env.dir.appendingPathComponent("nope"), size: 1).load() }
    }

    @Test func registryOwnershipAliasingBorrowingAndSafeUnlink() throws {
        let env = TestEnv(maxSpilled: 20, maxResident: 20), other = TestEnv()
        defer {
            env.cleanUp()
            other.cleanUp()
        }
        let shared = env.store.makeManagedBody(Data(repeating: 3, count: 10))
        let f1 = env.store.begin { makeFlow(id: $0, reqBody: shared) }
        _ = env.store.begin { makeFlow(id: $0, respBody: shared) }
        #expect(env.store.bodyOwnershipSnapshot().retainedBodies == 1 && env.store.bodyOwnershipSnapshot().retainedMemoryBytes == 10)

        let cap = BodyCapture(directory: env.dir, budget: BodyMemoryBudget(limit: 0), registry: env.store.bodies)
        cap.append(Data("diskdata".utf8))
        let diskRef = try #require(cap.finish().body)
        guard case .managed(let dh) = diskRef, let diskURL = env.store.bodies.fileURL(for: dh) else {
            Issue.record("Expected spilled managed body")
            return
        }
        #expect((try FileManager.default.attributesOfItem(atPath: diskURL.path)[.posixPermissions] as? Int) == 0o600)
        env.store.update(f1) { $0.responseBody = diskRef }
        let lease = try env.store.acquireBody(diskRef)
        env.store.clear()
        #expect(FileManager.default.fileExists(atPath: diskURL.path))
        #expect(throws: HTTPBodyError.revoked) { _ = try lease.readChunkSync(offset: 0, maxBytes: 4) }
        lease.cancel()
        #expect(!FileManager.default.fileExists(atPath: diskURL.path))
        let f3 = env.store.begin { makeFlow(id: $0, reqBody: other.store.makeManagedBody(Data("x".utf8))) }
        #expect(env.store.flow(f3)?.requestBody == nil && env.store.bodyOwnershipSnapshot() == .init())

        var unaccepted: BodyRef? = {
            let c = BodyCapture(directory: env.dir, budget: BodyMemoryBudget(limit: 0), registry: env.store.bodies)
            c.append(Data("drop".utf8))
            return c.finish().body
        }()
        let dropURL = unaccepted.flatMap { if case .managed(let h) = $0 { env.store.bodies.fileURL(for: h) } else { nil } }
        unaccepted = nil
        if let dropURL { #expect(!FileManager.default.fileExists(atPath: dropURL.path)) }
    }

    @Test func streamingReadLeaseMappedBytesAndSnapshots() async throws {
        let env = TestEnv()
        defer { env.cleanUp() }
        let payload = Data((0..<70_000).map { UInt8($0 % 251) })
        let cap = BodyCapture(directory: env.dir, budget: BodyMemoryBudget(limit: 0), registry: env.store.bodies)
        cap.append(payload)
        let ref = try #require(cap.finish().body)
        _ = env.store.begin { makeFlow(id: $0, respBody: ref) }
        let lease = try ref.openReadLease()
        var assembled = Data()
        while assembled.count < lease.size {
            let chunk = try await lease.read(offset: assembled.count, maxBytes: 100_000)
            #expect(chunk.count <= HTTPBodyReadLease.maxReadBytes)
            assembled.append(chunk)
        }
        #expect(try assembled == payload && lease.withMappedBytes(offset: 10, count: 16) { Data($0) } == payload[10..<26] && lease.withMappedBytes(offset: 0, count: 0) { $0.count } == 0)
        #expect(throws: HTTPBodyError.invalidRange) { _ = try lease.readChunkSync(offset: -1, maxBytes: 1) }
        #expect((try lease.withMappedBytes(offset: 0, count: 8) { buf -> Data in
            lease.cancel()
            return Data(buf)
        }) == payload.prefix(8))
        #expect(throws: HTTPBodyError.cancelled) { _ = try lease.readChunkSync(offset: 0, maxBytes: 1) }

        let lease2 = try ref.openReadLease(), cleared = OSAllocatedUnfairLock(initialState: false)
        env.store.bodies.readHook.withLock { $0 = {
            if cleared.withLock({ v -> Bool in
                defer { v = true }
                return !v
            }) { env.store.clear() }
        } }
        #expect((try lease2.withMappedBytes(offset: 0, count: 32) { Data($0) }) == payload.prefix(32))
        env.store.bodies.readHook.withLock { $0 = nil }
        lease2.cancel()
        let ext = env.dir.appendingPathComponent("trunc.bin")
        try Data("0123456789".utf8).write(to: ext)
        let fLease = try BodyRef.file(ext, size: 10).openReadLease()
        try Data("012".utf8).write(to: ext)
        #expect(throws: HTTPBodyError.unreadable) { _ = try fLease.withMappedBytes { $0.count } }
        fLease.cancel()
        let slice = HTTPBodySlice(ref: env.store.makeManagedBody(Data("0123456789".utf8)), offset: 2, count: 5)
        let (sl, off, cnt) = try slice.openReadLease()
        #expect(try off == 2 && cnt == 5 && sl.readChunkSync(offset: off, maxBytes: cnt) == Data("23456".utf8) && slice.load(maxBytes: 3) == (Data("234".utf8), true))
        sl.cancel()
        var flow = makeFlow(id: 1)
        let snap = HTTPMessageSnapshot(boundary: .composeDelivered, head: .response(status: 200, reason: "OK", headers: []), bodyState: .complete)
        flow.provenance = FlowProvenance(source: .compose(sendID: UUID(), sourceFlowID: nil, sourceBoundary: nil))
        flow.messages[.composeDelivered] = snap
        let summary = RuleMatchSummary(revision: 1, ruleIDs: (0..<300).map { _ in UUID() }, total: 300)
        #expect(flow.clientVisibleMessage(.response) == snap && flow.clientVisibleMessage(.request) == nil && RuleOutcomeCode(rawValue: "valid1") != nil && RuleOutcomeCode(rawValue: "1bad") == nil && HTTPMessageBoundary.allCases.count == 7 && summary.ruleIDs.count == 256 && summary.omitted == 44)
    }
}
