import Dispatch
import FlowStore
import Foundation
import NIOCore
import NIOEmbedded
import NIOPosix
import os
import Testing
@testable import ProxyCore
@testable import RulesEngine

/// The request peek gate on its own, like `ExchangeBodyRewriterTests`: a thread-safe test loop whose
/// time only moves when the test advances it, a real file pool and private spool files.
private final class PeekerFixture: Sendable {
    let loop = NIOAsyncTestingEventLoop()
    let pool = NIOThreadPool(numberOfThreads: 2)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("pw-peek-\(UUID().uuidString)")
    let limits: RulesLimits
    let budgets: OwnedFileBudgets
    let io: BodyFileIO
    let events = PeekerEvents()
    var directory: URL { root.appendingPathComponent("spool") }

    init(limits: RulesLimits = RulesLimits(minimumFreeDiskBytes: 0)) {
        pool.start()
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.limits = limits
        budgets = OwnedFileBudgets(limits: limits, freeDiskBytes: { _ in Int64.max / 2 })
        io = BodyFileIO(directory: root.appendingPathComponent("spool"), eventLoop: loop, budgets: budgets,
                        limits: limits, threadPool: pool, hooks: BodyFileIOHooks())
    }

    func close() async throws {
        try? await pool.shutdownGracefully()
        await loop.shutdownGracefully()
        try? FileManager.default.removeItem(at: root)
    }

    var files: [String] { (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] }

    func onLoop<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        let result = try await loop.executeInContext(body)
        await loop.run()
        return result
    }

    func make(length: Int64, direction: HTTPMessageDirection = .request, headers: [HeaderField] = [HeaderField(name: "Content-Type", value: "application/json")],
              decode: @escaping @Sendable (Data, [HeaderField], RulesLimits) -> BodyPeek = ExchangeBodyPeeker.standardDecode)
        async throws -> NIOLoopBound<ExchangeBodyPeeker>
    {
        let events = self.events, io = self.io, limits = self.limits, loop = self.loop
        return try await onLoop {
            let peeker = try ExchangeBodyPeeker(
                loop: loop, io: io, limits: limits, expectedLength: length, headers: headers, direction: direction, decode: decode,
                changed: { events.changed() },
                completed: { events.completed($0, $1) },
                failed: { events.failed($0) })
            return NIOLoopBound(peeker, eventLoop: loop)
        }
    }

    func makeStreaming(
        expectedLength: Int64?,
        direction: HTTPMessageDirection = .request,
        headers: [HeaderField] = [HeaderField(name: "Content-Type", value: "text/plain")],
        plan: BodyMatchPlan,
        cache: PatternCache = .shared,
        materializeWithinRewriteCap: Bool = false,
        allowEarlyExit: Bool = false
    ) async throws -> NIOLoopBound<ExchangeBodyPeeker> {
        let events = self.events, io = self.io, limits = self.limits, loop = self.loop
        return try await onLoop {
            let peeker = try ExchangeBodyPeeker(
                loop: loop, io: io, limits: limits, expectedLength: expectedLength, headers: headers,
                direction: direction, plan: plan, cache: cache,
                materializeWithinRewriteCap: materializeWithinRewriteCap, allowEarlyExit: allowEarlyExit,
                changed: { events.changed() },
                completed: { events.streamingCompleted($0) },
                failed: { events.failed($0) })
            return NIOLoopBound(peeker, eventLoop: loop)
        }
    }

    func feed(_ gate: NIOLoopBound<ExchangeBodyPeeker>, _ chunks: [String], end: Bool = true) async throws {
        try await onLoop {
            for chunk in chunks { gate.value.append(ByteBuffer(string: chunk)) }
            if end { gate.value.finishBody(trailers: []) }
        }
    }

    func waitReleased() async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while budgets.snapshot().reservedBytes != 0 || !files.isEmpty {
            await loop.run()
            if budgets.snapshot().reservedBytes == 0 && files.isEmpty { return }
            guard ContinuousClock.now < deadline else {
                throw WaitTimeout(description: "budgets \(budgets.snapshot()) and files \(files) released")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// Every callback the gate made. Lock-protected; the gate calls it on its loop.
private final class PeekerEvents: Sendable {
    struct State: Sendable {
        var changes = 0
        var completions: [(ExactBodySource, BodyPeek)] = []
        var streamingCompletions: [BodyPeekCompletion] = []
        var failures: [BodyRewriteFailure] = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    var snapshot: State { state.withLock { $0 } }
    func changed() { state.withLock { $0.changes += 1 } }
    func completed(_ source: ExactBodySource, _ peek: BodyPeek) { state.withLock { $0.completions.append((source, peek)) } }
    func streamingCompleted(_ completion: BodyPeekCompletion) { state.withLock { $0.streamingCompletions.append(completion) } }
    func failed(_ failure: BodyRewriteFailure) { state.withLock { $0.failures.append(failure) } }

    func completion() async throws -> (ExactBodySource, BodyPeek) {
        try await waitUntil("a completion; \(snapshot.failures)") { !snapshot.completions.isEmpty }
        return snapshot.completions[0]
    }
    func streamingCompletion(on loop: NIOAsyncTestingEventLoop) async throws -> BodyPeekCompletion {
        let deadline = ContinuousClock.now + .seconds(5)
        while snapshot.streamingCompletions.isEmpty {
            await loop.run()
            if !snapshot.streamingCompletions.isEmpty { break }
            guard ContinuousClock.now < deadline else {
                throw WaitTimeout(description: "a streaming completion; failures: \(snapshot.failures)")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        return snapshot.streamingCompletions[0]
    }
    func failure() async throws -> BodyRewriteFailure {
        try await waitUntil("a failure; \(snapshot.completions.count) completions") { !snapshot.failures.isEmpty }
        return snapshot.failures[0]
    }
}

private func readAll(_ source: ExactBodySource) async throws -> String {
    var data = Data()
    while true {
        let chunk = try await source.read(offset: Int64(data.count), maxBytes: 65_536)
        if chunk.isEmpty { return String(decoding: data, as: UTF8.self) }
        data.append(chunk)
    }
}

@Suite(.serialized, .timeLimit(.minutes(2)), .productionChinese) struct ExchangeBodyPeekerTests {
    @Test func responseDirectionPeekCollectsAndHandsOnTheBody() async throws {
        let fixture = PeekerFixture()
        let gate = try await fixture.make(length: 5, direction: .response)
        #expect(try await fixture.onLoop { gate.value.direction } == .response)
        try await fixture.onLoop { gate.value.start() }
        try await fixture.feed(gate, ["hel", "lo"])
        let (source, peek) = try await fixture.events.completion()
        #expect(peek == .text("hello"))
        #expect(try await readAll(source) == "hello")
        source.cancel()
        try await fixture.waitReleased()
        try await fixture.close()
    }

    @Test func collectsTheBodyAndHandsItOnUntouched() async throws {
        let f = PeekerFixture()
        let body = #"{"vip":true,"name":"x"}"#
        let gate = try await f.make(length: Int64(body.utf8.count))
        try await f.onLoop { gate.value.start() }
        #expect(try await f.onLoop {
            gate.value.isCollecting && gate.value.direction == .request && gate.value.timerCount == 1 && gate.value.canRead
        })
        try await f.feed(gate, [String(body.prefix(5)), String(body.dropFirst(5))])
        let (source, peek) = try await f.events.completion()
        #expect(peek == .text(body))
        #expect(source.size == Int64(body.utf8.count))
        #expect(try await readAll(source) == body)
        #expect(try await f.onLoop {
            !gate.value.isCollecting && gate.value.timerCount == 0 && gate.value.receivedEnd && gate.value.received == 23
        })
        #expect(f.events.snapshot.failures.isEmpty)
        // The decode memory is returned once the peek is handed on; only the collected body stays.
        try await waitUntil("decode memory returned") { f.budgets.snapshot().bytes[.editor] == nil }
        source.cancel()
        try await f.waitReleased()
        try await f.close()
    }

    @Test func idleDeadlineFailsWithoutLeakingTheSpool() async throws {
        let f = PeekerFixture(limits: RulesLimits(minimumFreeDiskBytes: 0, rewriteSeconds: 30))
        let gate = try await f.make(length: 10)
        try await f.onLoop { gate.value.start() }
        try await f.feed(gate, ["abc"], end: false)
        try await waitUntil("bytes spooled") { (f.budgets.snapshot().bytes[.breakpoint] ?? 0) > 0 }
        await f.loop.advanceTime(by: .seconds(29))
        #expect(f.events.snapshot.failures.isEmpty)
        await f.loop.advanceTime(by: .seconds(2))
        #expect(try await f.events.failure() == .timedOut)
        #expect(try await f.onLoop { gate.value.timerCount == 0 && !gate.value.isCollecting && gate.value.received == 3 })
        try await f.waitReleased()
        #expect(f.events.snapshot.completions.isEmpty)
        try await f.close()
    }

    @Test func overallDeadlineFails() async throws {
        // The peek's own overall cap (60 s by default), not the rewriter's 600 s.
        #expect(RulesLimits().conditionBodyTotalSeconds == 60)
        let f = PeekerFixture(limits: RulesLimits(minimumFreeDiskBytes: 0, rewriteSeconds: 30, conditionBodyTotalSeconds: 50))
        let gate = try await f.make(length: 100)
        try await f.onLoop { gate.value.start() }
        // A steady trickle never trips the idle deadline, but the overall cap still ends it.
        for _ in 0..<2 {
            try await f.feed(gate, ["a"], end: false)
            await f.loop.advanceTime(by: .seconds(20))
        }
        #expect(f.events.snapshot.failures.isEmpty)
        try await f.feed(gate, ["a"], end: false)
        await f.loop.advanceTime(by: .seconds(11))
        #expect(try await f.events.failure() == .timedOut)
        #expect(try await f.onLoop { gate.value.timerCount == 0 && gate.value.overallTimerCount == 0 })
        try await f.waitReleased()
        try await f.close()
    }

    @Test func abandonReleasesBudgetAndFile() async throws {
        let f = PeekerFixture()
        let gate = try await f.make(length: 20)
        try await f.onLoop { gate.value.start() }
        try await f.feed(gate, ["aaaa", "bbbb"], end: false)
        try await waitUntil("bytes spooled") { (f.budgets.snapshot().bytes[.breakpoint] ?? 0) > 0 }
        try await f.onLoop { gate.value.abandon() }
        #expect(try await f.onLoop { !gate.value.isCollecting && !gate.value.canRead && gate.value.timerCount == 0 })
        try await f.waitReleased()
        // Nothing fires after an abandon, not even for a late END.
        try await f.onLoop { gate.value.finishBody(trailers: []) }
        #expect(f.events.snapshot.completions.isEmpty && f.events.snapshot.failures.isEmpty)
        try await f.close()
    }

    @Test func abandonWhileDecodingReleasesTheCollectedBody() async throws {
        let f = PeekerFixture()
        let entered = OSAllocatedUnfairLock(initialState: false)
        let release = DispatchSemaphore(value: 0)
        let gate = try await f.make(length: 5, decode: { data, headers, limits in
            entered.withLock { $0 = true }
            // Bounded, so a broken test fails instead of hanging.
            _ = release.wait(timeout: .now() + 10)
            return ExchangeBodyPeeker.standardDecode(data, headers, limits)
        })
        try await f.onLoop { gate.value.start() }
        try await f.feed(gate, ["hello"])
        try await waitUntil("decode entered") { entered.withLock { $0 } }
        try await f.onLoop { gate.value.abandon() }
        release.signal()
        try await f.waitReleased()
        #expect(f.events.snapshot.completions.isEmpty && f.events.snapshot.failures.isEmpty)
        try await f.close()
    }

    @Test func knownLengthOverTheCapIsNeverCreated() async throws {
        let limits = RulesLimits(minimumFreeDiskBytes: 0)
        let over = limits.conditionBodyBytes + 1
        let headers = [HeaderField(name: "Content-Type", value: "application/json"), HeaderField(name: "Content-Length", value: "\(over)")]
        #expect(BodyPeekRules.classify(headers: headers, knownLength: nil, isHeadOrNoBody: false, limits: limits) == .skip(.bodyTooLarge))
        let f = PeekerFixture(limits: limits)
        let events = f.events, io = f.io, loop = f.loop
        let refused = try await f.onLoop { () -> Bool in
            do {
                _ = try ExchangeBodyPeeker(loop: loop, io: io, limits: limits, expectedLength: Int64(over), headers: headers,
                                           changed: { events.changed() }, completed: { events.completed($0, $1) },
                                           failed: { events.failed($0) })
                return false
            } catch BodyRewriteFailure.tooLarge { return true }
        }
        #expect(refused)
        #expect(f.budgets.snapshot().reservedBytes == 0 && f.files.isEmpty)
        try await f.close()
    }

    @Test func peekIsDecodedOffTheLoop() async throws {
        let f = PeekerFixture()
        let onLoop = OSAllocatedUnfairLock(initialState: [Bool]())
        let loop = f.loop
        let gate = try await f.make(length: 5, decode: { data, headers, limits in
            onLoop.withLock { $0.append(loop.inEventLoop) }
            return ExchangeBodyPeeker.standardDecode(data, headers, limits)
        })
        try await f.onLoop { gate.value.start() }
        try await f.feed(gate, ["hello"])
        let (source, peek) = try await f.events.completion()
        #expect(peek == .text("hello"))
        #expect(onLoop.withLock { $0 } == [false])
        source.cancel()
        try await f.waitReleased()
        try await f.close()
    }

    @Test func busyDecodeMemoryStillHandsTheBodyOnAsUnknown() async throws {
        // Too little editor memory for the decode: the peek is unknown, the collected body still continues.
        let f = PeekerFixture(limits: RulesLimits(editorMemoryBytes: 1024, minimumFreeDiskBytes: 0))
        let gate = try await f.make(length: 5)
        try await f.onLoop { gate.value.start() }
        try await f.feed(gate, ["hello"])
        let (source, peek) = try await f.events.completion()
        #expect(peek == .skipped(.bodySkippedUnavailable))
        #expect(try await readAll(source) == "hello")
        source.cancel()
        try await f.waitReleased()
        try await f.close()
    }

    @Test func gzipBodyIsDecodedForThePeekButHandedOnCompressed() async throws {
        let f = PeekerFixture()
        let gzipHello: [UInt8] = [31, 139, 8, 0, 0, 0, 0, 0, 0, 3, 203, 72, 205, 201, 201, 7, 0, 134, 166, 16, 54, 5, 0, 0, 0]
        let headers = [HeaderField(name: "Content-Type", value: "text/plain"), HeaderField(name: "Content-Encoding", value: "gzip")]
        let gate = try await f.make(length: Int64(gzipHello.count), headers: headers)
        try await f.onLoop {
            gate.value.start()
            gate.value.append(ByteBuffer(bytes: gzipHello))
            gate.value.finishBody(trailers: [])
        }
        let (source, peek) = try await f.events.completion()
        #expect(peek == .text("hello"))
        var data = Data()
        while Int64(data.count) < source.size { data.append(try await source.read(offset: Int64(data.count), maxBytes: 65_536)) }
        #expect(data == Data(gzipHello))
        source.cancel()
        try await f.waitReleased()
        try await f.close()
    }

    // MARK: Streaming plan mode

    @Test func streamingPlanMatchesAcross64KiBBoundary() async throws {
        let f = PeekerFixture()
        let key = BodyPredicateKey(op: .contains, value: "CROSS_BOUNDARY_NEEDLE", caseSensitive: true)
        let plan = BodyMatchPlan(predicates: [key])
        let prefix = String(repeating: "a", count: 65_530)
        let suffix = String(repeating: "b", count: 8_192)
        let full = prefix + "CROSS_BOUNDARY_NEEDLE" + suffix
        let gate = try await f.makeStreaming(expectedLength: Int64(full.utf8.count), plan: plan, allowEarlyExit: false)
        try await f.onLoop { gate.value.start() }
        // Split right across the 65,536-byte boundary.
        let splitIdx = full.index(full.startIndex, offsetBy: 65_536)
        try await f.feed(gate, [String(full[..<splitIdx]), String(full[splitIdx...])])
        let completion = try await f.events.streamingCompletion(on: f.loop)
        guard case .complete(let source, let peek) = completion else {
            Issue.record("expected .complete, got \(completion)")
            try await f.close()
            return
        }
        guard case .evaluated(let report) = peek else {
            Issue.record("expected .evaluated, got \(peek)")
            source.cancel()
            try await f.close()
            return
        }
        #expect(report.results[key] == .matched)
        #expect(try await readAll(source) == full)
        #expect(f.events.snapshot.failures.isEmpty)
        source.cancel()
        try await f.waitReleased()
        try await f.close()
    }

    @Test func streamingUnknownLengthCompletesNormally() async throws {
        let f = PeekerFixture()
        let key = BodyPredicateKey(op: .contains, value: "vip-chunk", caseSensitive: false)
        let plan = BodyMatchPlan(predicates: [key])
        let gate = try await f.makeStreaming(expectedLength: nil, plan: plan, allowEarlyExit: false)
        try await f.onLoop { gate.value.start() }
        try await f.feed(gate, ["alpha-", "VIP-CHUNK-", "omega"])
        let completion = try await f.events.streamingCompletion(on: f.loop)
        guard case .complete(let source, let peek) = completion else {
            Issue.record("expected .complete, got \(completion)")
            try await f.close()
            return
        }
        guard case .evaluated(let report) = peek else {
            Issue.record("expected .evaluated, got \(peek)")
            source.cancel()
            try await f.close()
            return
        }
        #expect(report.results[key] == .matched)
        #expect(try await readAll(source) == "alpha-VIP-CHUNK-omega")
        source.cancel()
        try await f.waitReleased()
        try await f.close()
    }

    @Test func streamingUnknownLengthOverflowSpillsPrefixWithoutFailure() async throws {
        let limits = RulesLimits(minimumFreeDiskBytes: 0, conditionBodyBytes: 4096)
        let f = PeekerFixture(limits: limits)
        let key = BodyPredicateKey(op: .contains, value: "never-present", caseSensitive: true)
        let plan = BodyMatchPlan(predicates: [key])
        let gate = try await f.makeStreaming(expectedLength: nil, plan: plan, allowEarlyExit: true)
        try await f.onLoop { gate.value.start() }
        let chunks = (0..<8).map { i in String(repeating: Character(UnicodeScalar(65 + i)!), count: 2048) }
        let expected = chunks.joined()
        try await f.feed(gate, chunks)
        let completion = try await f.events.streamingCompletion(on: f.loop)
        guard case .prefix(let source, let tail, let peek) = completion else {
            Issue.record("expected .prefix, got \(completion)")
            try await f.close()
            return
        }
        #expect(peek == .skipped(.bodyTooLarge))
        #expect(f.events.snapshot.failures.isEmpty)
        var reassembled = ""
        if let source {
            #expect(source.size == 4096)
            reassembled += try await readAll(source)
        }
        var sawEnd = false
        for part in tail {
            switch part {
            case .body(let buf): reassembled += String(buffer: buf)
            case .end: sawEnd = true
            }
        }
        #expect(sawEnd)
        #expect(reassembled == expected)
        source?.cancel()
        try await f.waitReleased()
        try await f.close()
    }

    @Test func streamingEarlyDecisionSpillsPrefixBeforeEnd() async throws {
        let f = PeekerFixture()
        let key = BodyPredicateKey(op: .contains, value: "vip", caseSensitive: false)
        let plan = BodyMatchPlan(predicates: [key])
        let gate = try await f.makeStreaming(expectedLength: nil, plan: plan, allowEarlyExit: true)
        try await f.onLoop { gate.value.start() }
        // Feed first chunk WITHOUT calling finishBody: early decision should emit .prefix immediately.
        try await f.feed(gate, ["hello vip "], end: false)
        let completion = try await f.events.streamingCompletion(on: f.loop)
        guard case .prefix(let source, let tail, let peek) = completion else {
            Issue.record("expected .prefix, got \(completion)")
            try await f.close()
            return
        }
        guard case .evaluated(let report) = peek else {
            Issue.record("expected .evaluated, got \(peek)")
            source?.cancel()
            try await f.close()
            return
        }
        #expect(report.results[key] == .matched)
        var reassembled = ""
        if let source { reassembled += try await readAll(source) }
        for part in tail {
            if case .body(let buf) = part { reassembled += String(buffer: buf) }
        }
        #expect(reassembled == "hello vip ")
        #expect(f.events.snapshot.failures.isEmpty)
        source?.cancel()
        try await f.waitReleased()
        try await f.close()
    }

    @Test func streamingBodyScanBudgetReservedAndExhaustionDegradesCleanly() async throws {
        // Part A: active streaming peeker reserves exactly 256 KiB in .bodyScan and releases on abandon.
        let f = PeekerFixture()
        let key = BodyPredicateKey(op: .contains, value: "vip", caseSensitive: true)
        let plan = BodyMatchPlan(predicates: [key])
        let gate = try await f.makeStreaming(expectedLength: 10, plan: plan, allowEarlyExit: false)
        #expect(f.budgets.snapshot().bytes[.bodyScan] == ExchangeBodyPeeker.scanBudgetBytes)
        try await f.onLoop { gate.value.abandon() }
        try await f.waitReleased()
        try await f.close()

        // Part B: when .bodyScan budget is too small, start() degrades cleanly without spooling or failing.
        let tight = PeekerFixture(limits: RulesLimits(minimumFreeDiskBytes: 0, bodyScanMemoryBytes: 1024))
        let degraded = try await tight.makeStreaming(expectedLength: 10, plan: plan, allowEarlyExit: true)
        #expect(tight.budgets.snapshot().reservedBytes == 0)
        try await tight.onLoop { degraded.value.start() }
        let completion = try await tight.events.streamingCompletion(on: tight.loop)
        guard case .prefix(let source, let tail, let peek) = completion else {
            Issue.record("expected degraded .prefix, got \(completion)")
            try await tight.close()
            return
        }
        #expect(source == nil && tail.isEmpty)
        #expect(peek == .skipped(.bodySkippedUnavailable))
        #expect(tight.events.snapshot.failures.isEmpty)
        try await tight.waitReleased()
        try await tight.close()
    }
}
