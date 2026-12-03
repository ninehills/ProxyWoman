import CBodyCodec
import FlowStore
import Foundation

/// Constant-memory streaming body evaluator supporting decompression, charset decoding,
/// multi-pattern substring matching (`pw_simd_find` / `NeonTeddyMatcher` / `AhoCorasickDFA`),
/// literal-prefiltered and bounded-window ICU regex matching, early exit, and Spec 5.5.5
/// conditional text materialization.
public final class StreamingBodyEvaluator {
    public enum FeedOutcome: Sendable, Equatable {
        case needMore
        case earlyDecided(BodyPeek)
        case overflowTooLarge
        case failed(RuleOutcomeCode)
    }

    private struct PendingEdgeHit {
        var regexIdx: Int
        var hitStreamOffset: Int
        var anchorLen: Int
    }

    private static let scanBlockBytes = 65_536
    private static let localRegexHalfWindow = 2_048

    private let headers: [HeaderField]
    private let plan: BodyMatchPlan
    private let limits: RulesLimits
    private let cache: PatternCache
    private let allowEarlyExit: Bool
    private let bodyRegexLimit: Duration?

    // Spec 5.5.5 conditional materialization (buffers UTF-8 plaintext only while <= rewriteBodyBytes).
    private var materializing: Bool
    private var materializedBytes = Data()

    // Lazy pipeline state (initialized on first non-empty chunk so empty bodies return .empty).
    private var initialized = false
    private var decompressor: StreamingBodyDecompressor?
    private var textDecoder: StreamingTextDecoder?
    private var isReadOnlyCharset = false
    private var totalRawBytes = 0
    private var totalDecompressedBytes = 0
    private var totalDecodedBytes = 0

    // Terminal state flags.
    private var terminalFailure: RuleOutcomeCode?
    private var earlyDecidedPeek: BodyPeek?
    private var cancelled = false
    private var finished = false

    // Per-predicate evaluation state indexed by `plan.predicates`.
    private var outcomes: [BodyPredicateResult?]
    private var undecidedCount: Int

    // Non-window streaming predicate buffers.
    private var unicodeCIStartsWithBuf: [UInt8] = []
    private var unicodeCIStartsWithSettled = false
    private var unicodeCIEqualsBuf: [UInt8] = []
    private var unicodeCIEqualsOverflowed = false
    private var endsWithTail: [UInt8] = []

    // Multi-pattern engine state.
    private var csDoneMask: UInt64 = 0
    private var ciDoneMask: UInt64 = 0
    private var csACState = 0
    private var csACDone: [Bool] = []
    private var csACRemaining = 0
    private var ciACState = 0
    private var ciACDone: [Bool] = []
    private var ciACRemaining = 0

    // Regex state indexed by `plan.regexSpecs`.
    private var regexCompiled: [RegexPattern?]
    private var regexPrepared = false
    private var regexDeadline: [Duration?]
    private var regexRanWindow: [Bool]
    private var regexCountsStrikes: [Bool]

    // Reusable 64 KiB + overlap UTF-8 sliding window (only allocated when `plan.needsSlidingWindow`).
    private var window: [UInt8] = []
    private var windowStreamOffset = 0
    private var scannedCSUpTo = 0
    private var scannedCIUpTo = 0
    private var pendingEdgeHits: [PendingEdgeHit] = []

    public init(
        headers: [HeaderField],
        plan: BodyMatchPlan,
        limits: RulesLimits = RulesLimits(),
        cache: PatternCache = .shared,
        materializeWithinRewriteCap: Bool = false,
        allowEarlyExit: Bool = false,
        bodyRegexLimit: Duration? = nil
    ) {
        self.headers = headers
        self.plan = plan
        self.limits = limits
        self.cache = cache
        self.materializing = materializeWithinRewriteCap
        self.allowEarlyExit = allowEarlyExit
        self.bodyRegexLimit = bodyRegexLimit

        self.outcomes = [BodyPredicateResult?](repeating: nil, count: plan.predicates.count)
        self.undecidedCount = plan.predicates.count

        let regexCount = plan.regexSpecs.count
        self.regexCompiled = [RegexPattern?](repeating: nil, count: regexCount)
        self.regexDeadline = [Duration?](repeating: nil, count: regexCount)
        self.regexRanWindow = [Bool](repeating: false, count: regexCount)
        self.regexCountsStrikes = [Bool](repeating: true, count: regexCount)

        if case .ahoCorasick(let dfa, _) = plan.csEngine {
            self.csACDone = [Bool](repeating: false, count: dfa.patternCount)
            self.csACRemaining = dfa.patternCount
        }
        if case .ahoCorasick(let dfa, _) = plan.ciEngine {
            self.ciACDone = [Bool](repeating: false, count: dfa.patternCount)
            self.ciACRemaining = dfa.patternCount
        }
        if plan.needsSlidingWindow {
            self.window.reserveCapacity(Self.scanBlockBytes + plan.requiredOverlapBytes)
        }
        if plan.maxEndsWithTailBytes > 0 {
            self.endsWithTail.reserveCapacity(min(plan.maxEndsWithTailBytes * 2 + 64, 16_384))
        }
    }

    public func feed(_ data: Data, isCancelled: () -> Bool = { false }) -> FeedOutcome {
        data.withUnsafeBytes { raw in
            feed(raw.bindMemory(to: UInt8.self), isCancelled: isCancelled)
        }
    }

    public func feed(_ bytes: UnsafeBufferPointer<UInt8>, isCancelled: () -> Bool = { false }) -> FeedOutcome {
        if cancelled || isCancelled() {
            cancelled = true
            return .earlyDecided(.notCollected)
        }
        if let peek = earlyDecidedPeek { return .earlyDecided(peek) }
        if let failure = terminalFailure {
            return failure == .bodyTooLarge ? .overflowTooLarge : .failed(failure)
        }
        guard !bytes.isEmpty else { return .needMore }

        if !initialized {
            if let failCode = initializePipeline() {
                terminalFailure = failCode
                return failCode == .bodyTooLarge ? .overflowTooLarge : .failed(failCode)
            }
            initialized = true
        }

        totalRawBytes += bytes.count
        guard let decompressor, let textDecoder else {
            terminalFailure = .bodySkippedNotText
            return .failed(.bodySkippedNotText)
        }

        do {
            _ = try decompressor.feed(bytes) { decompressed in
                if isCancelled() {
                    self.cancelled = true
                    return true
                }
                self.totalDecompressedBytes += decompressed.count
                return try textDecoder.feed(decompressed) { utf8 in
                    if isCancelled() {
                        self.cancelled = true
                        return true
                    }
                    return self.processDecodedUTF8(utf8)
                }
            }
        } catch BodyContentCodec.Failure.tooLarge {
            terminalFailure = .bodyTooLarge
            dropTemporaryBuffers()
            return .overflowTooLarge
        } catch {
            terminalFailure = .bodySkippedNotText
            dropTemporaryBuffers()
            return .failed(.bodySkippedNotText)
        }

        if cancelled { return .earlyDecided(.notCollected) }
        if let peek = earlyDecidedPeek {
            dropTemporaryBuffers()
            return .earlyDecided(peek)
        }
        return .needMore
    }

    public func finish(isCancelled: () -> Bool = { false }) -> BodyPeek {
        if cancelled || isCancelled() {
            cancelled = true
            return .notCollected
        }
        if let peek = earlyDecidedPeek { return peek }
        if let failure = terminalFailure { return .skipped(failure) }
        if finished { return .empty }
        finished = true

        guard totalRawBytes > 0, let decompressor, let textDecoder else {
            return .empty
        }

        do {
            try decompressor.finish { decompressed in
                if isCancelled() {
                    self.cancelled = true
                    return true
                }
                self.totalDecompressedBytes += decompressed.count
                return try textDecoder.feed(decompressed) { utf8 in
                    if isCancelled() {
                        self.cancelled = true
                        return true
                    }
                    return self.processDecodedUTF8(utf8)
                }
            }
            if cancelled { return .notCollected }
            if let peek = earlyDecidedPeek {
                dropTemporaryBuffers()
                return peek
            }
            try textDecoder.finish { utf8 in
                if isCancelled() {
                    self.cancelled = true
                    return true
                }
                return self.processDecodedUTF8(utf8)
            }
        } catch BodyContentCodec.Failure.tooLarge {
            terminalFailure = .bodyTooLarge
            dropTemporaryBuffers()
            return .skipped(.bodyTooLarge)
        } catch {
            terminalFailure = .bodySkippedNotText
            dropTemporaryBuffers()
            return .skipped(.bodySkippedNotText)
        }

        if cancelled || isCancelled() { return .notCollected }
        if let peek = earlyDecidedPeek {
            dropTemporaryBuffers()
            return peek
        }

        guard totalDecodedBytes > 0 else { return .empty }

        if materializing {
            let text = String(decoding: materializedBytes, as: UTF8.self)
            dropTemporaryBuffers()
            return isReadOnlyCharset ? .readOnlyText(text) : .text(text)
        }

        finalizeAtEOF(isCancelled: isCancelled)
        if cancelled || isCancelled() { return .notCollected }

        let report = buildReport()
        dropTemporaryBuffers()
        return .evaluated(report)
    }

    // MARK: - One-Shot Conveniences

    public static func evaluate(
        lease: HTTPBodyReadLease,
        offset: Int,
        count: Int,
        headers: [HeaderField],
        plan: BodyMatchPlan,
        limits: RulesLimits = RulesLimits(),
        cache: PatternCache = .shared,
        materializeWithinRewriteCap: Bool = false,
        allowEarlyExit: Bool = true,
        isCancelled: @Sendable () -> Bool = { false }
    ) -> BodyPeek {
        guard count > 0 else { return .empty }
        guard count <= limits.conditionBodyBytes else { return .skipped(.bodyTooLarge) }
        if isCancelled() { return .notCollected }

        let contentType = headers.values(for: "content-type").first
        guard BodyTextCodec.isTextLike(contentType: contentType) else {
            return .skipped(.bodySkippedNotText)
        }
        let contentEncoding = headers.values(for: "content-encoding").first
        let charset = StreamingTextDecoder.parseCharset(contentType: contentType)
        guard let charset else {
            return .skipped(.bodySkippedNotText)
        }

        let evaluator = StreamingBodyEvaluator(
            headers: headers,
            plan: plan,
            limits: limits,
            cache: cache,
            materializeWithinRewriteCap: materializeWithinRewriteCap,
            allowEarlyExit: allowEarlyExit
        )

        // Fast zero-copy path: uncompressed + UTF-8/ASCII + no text materialization -> mmap direct slices.
        if !BodyContentCodec.hasRealEncoding(contentEncoding),
           charset.isZeroCopyUTF8OrASCII,
           !materializeWithinRewriteCap
        {
            do {
                return try lease.withMappedBytes(offset: offset, count: count) { mapped in
                    guard let base = mapped.baseAddress, !mapped.isEmpty else { return .empty }
                    var pos = 0
                    while pos < mapped.count {
                        if isCancelled() { return .notCollected }
                        let len = min(scanBlockBytes, mapped.count - pos)
                        let slice = UnsafeBufferPointer(start: base + pos, count: len)
                        switch evaluator.feed(slice, isCancelled: isCancelled) {
                        case .needMore:
                            pos += len
                        case .earlyDecided(let peek):
                            return peek
                        case .overflowTooLarge:
                            return .skipped(.bodyTooLarge)
                        case .failed(let code):
                            return .skipped(code)
                        }
                    }
                    return evaluator.finish(isCancelled: isCancelled)
                }
            } catch {
                return .skipped(.bodySkippedUnavailable)
            }
        }

        // Streaming chunked path: compressed, transcoded charset, or conditional materialization.
        var readOffset = offset
        let endOffset = offset + count
        while readOffset < endOffset {
            if isCancelled() { return .notCollected }
            let chunk: Data
            do {
                chunk = try lease.readChunkSync(offset: readOffset, maxBytes: min(scanBlockBytes, endOffset - readOffset))
            } catch {
                return .skipped(.bodySkippedUnavailable)
            }
            guard !chunk.isEmpty else { return .skipped(.bodySkippedUnavailable) }
            readOffset += chunk.count
            switch evaluator.feed(chunk, isCancelled: isCancelled) {
            case .needMore:
                break
            case .earlyDecided(let peek):
                return peek
            case .overflowTooLarge:
                return .skipped(.bodyTooLarge)
            case .failed(let code):
                return .skipped(code)
            }
        }
        return evaluator.finish(isCancelled: isCancelled)
    }

    public static func evaluate(
        data: Data,
        headers: [HeaderField],
        plan: BodyMatchPlan,
        limits: RulesLimits = RulesLimits(),
        cache: PatternCache = .shared,
        materializeWithinRewriteCap: Bool = false,
        allowEarlyExit: Bool = true
    ) -> BodyPeek {
        guard !data.isEmpty else { return .empty }
        guard data.count <= limits.conditionBodyBytes else { return .skipped(.bodyTooLarge) }

        let evaluator = StreamingBodyEvaluator(
            headers: headers,
            plan: plan,
            limits: limits,
            cache: cache,
            materializeWithinRewriteCap: materializeWithinRewriteCap,
            allowEarlyExit: allowEarlyExit
        )
        return data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard let base = bytes.baseAddress else { return .empty }
            var pos = 0
            while pos < bytes.count {
                let len = min(scanBlockBytes, bytes.count - pos)
                let slice = UnsafeBufferPointer(start: base + pos, count: len)
                switch evaluator.feed(slice) {
                case .needMore:
                    pos += len
                case .earlyDecided(let peek):
                    return peek
                case .overflowTooLarge:
                    return .skipped(.bodyTooLarge)
                case .failed(let code):
                    return .skipped(code)
                }
            }
            return evaluator.finish()
        }
    }

    // MARK: - Pipeline Initialization

    private func initializePipeline() -> RuleOutcomeCode? {
        let contentType = headers.values(for: "content-type").first
        guard BodyTextCodec.isTextLike(contentType: contentType) else {
            return .bodySkippedNotText
        }
        let contentEncoding = headers.values(for: "content-encoding").first
        do {
            self.decompressor = try StreamingBodyDecompressor(
                contentEncoding: contentEncoding, maxOutputBytes: limits.conditionBodyBytes)
        } catch BodyContentCodec.Failure.tooLarge {
            return .bodyTooLarge
        } catch {
            return .bodySkippedNotText
        }
        do {
            let decoder = try StreamingTextDecoder(contentType: contentType)
            self.textDecoder = decoder
            self.isReadOnlyCharset = decoder.isReadOnlyCharset
        } catch {
            return .bodySkippedNotText
        }
        return nil
    }

    // MARK: - Core Decoded UTF-8 Processing

    private func processDecodedUTF8(_ chunk: UnsafeBufferPointer<UInt8>) -> Bool {
        guard !chunk.isEmpty, let base = chunk.baseAddress else { return false }

        let chunkStart = totalDecodedBytes
        if chunkStart == 0 {
            for idx in plan.emptyCheckIndices { decide(idx, .noMatch) }
            for idx in plan.trivialMatchIndices { decide(idx, .matched) }
            prepareRegexesIfNeeded()
        }
        totalDecodedBytes += chunk.count

        // Spec 5.5.5 conditional text materialization.
        if materializing {
            if totalDecompressedBytes <= limits.rewriteBodyBytes,
               materializedBytes.count + chunk.count <= limits.rewriteBodyBytes
            {
                materializedBytes.append(base, count: chunk.count)
            } else {
                materializing = false
                materializedBytes = Data()
            }
        }

        // If we are still materializing (body <= rewriteBodyBytes), we can skip predicate work?
        // NO! Because if the body later crosses rewriteBodyBytes mid-stream, we must already have
        // exact streaming predicate states for the bytes seen so far (startsWith, equals, AC, etc.)!
        updateStartsWith(chunk, chunkStart: chunkStart)
        updateEquals(chunk, chunkStart: chunkStart)
        updateEndsWithTail(chunk)

        // Zero-window Aho-Corasick fast path (no regex bindings -> zero sliding window overhead).
        if case .ahoCorasick(let dfa, let bindings) = plan.csEngine, !plan.csEngine.needsWindow {
            stepPureAC(dfa: dfa, bindings: bindings, state: &csACState, done: &csACDone, remaining: &csACRemaining, chunk: chunk)
        }
        if case .ahoCorasick(let dfa, let bindings) = plan.ciEngine, !plan.ciEngine.needsWindow {
            stepPureAC(dfa: dfa, bindings: bindings, state: &ciACState, done: &ciACDone, remaining: &ciACRemaining, chunk: chunk)
        }

        if plan.needsSlidingWindow {
            let maxWindowBytes = Self.scanBlockBytes + plan.requiredOverlapBytes
            var off = 0
            while off < chunk.count {
                let room = maxWindowBytes - window.count
                var take = min(chunk.count - off, max(4, room))
                if off + take < chunk.count {
                    // Keep `window` aligned to complete UTF-8 scalars.
                    while take > 0 && (base[off + take] & 0xC0) == 0x80 {
                        take -= 1
                    }
                    if take == 0 {
                        take = min(4, chunk.count - off)
                    }
                }
                let sub = UnsafeBufferPointer(start: base + off, count: take)
                window.append(contentsOf: sub)
                off += take

                reverifyPendingEdgeHits(isEOF: false)
                scanWindowEngines()

                if canEarlyExitNow() {
                    earlyDecidedPeek = .evaluated(buildReport())
                    return true
                }

                if window.count >= maxWindowBytes {
                    scanWindowUnanchoredAndNonASCII(isEOF: false)
                    if canEarlyExitNow() {
                        earlyDecidedPeek = .evaluated(buildReport())
                        return true
                    }
                    shiftWindow()
                }
            }
        }

        if canEarlyExitNow() {
            earlyDecidedPeek = .evaluated(buildReport())
            return true
        }
        return false
    }

    // MARK: - Non-Window Predicates (startsWith / equals / endsWith)

    private func updateStartsWith(_ chunk: UnsafeBufferPointer<UInt8>, chunkStart: Int) {
        guard let base = chunk.baseAddress else { return }
        for spec in plan.byteStartsWith {
            guard outcomes[spec.predicateIdx] == nil else { continue }
            let targetLen = spec.bytes.count
            guard chunkStart < targetLen else { continue }
            let compareCount = min(chunk.count, targetLen - chunkStart)
            var matched = true
            if spec.caseSensitive {
                for i in 0..<compareCount {
                    if base[i] != spec.bytes[chunkStart + i] {
                        matched = false
                        break
                    }
                }
            } else {
                for i in 0..<compareCount {
                    if TextComparison.asciiLower(base[i]) != spec.bytes[chunkStart + i] {
                        matched = false
                        break
                    }
                }
            }
            if !matched {
                decide(spec.predicateIdx, .noMatch)
            } else if chunkStart + compareCount == targetLen {
                decide(spec.predicateIdx, .matched)
            }
        }

        if !plan.unicodeCIStartsWith.isEmpty, !unicodeCIStartsWithSettled {
            let cap = plan.maxUnicodeCIStartsWithBytes
            let needed = cap - unicodeCIStartsWithBuf.count
            if needed > 0 {
                let take = min(chunk.count, needed)
                unicodeCIStartsWithBuf.append(contentsOf: UnsafeBufferPointer(start: base, count: take))
                // Include any trailing UTF-8 continuation bytes so the prefix stays scalar-aligned.
                var extra = take
                while extra < chunk.count && (base[extra] & 0xC0) == 0x80 {
                    unicodeCIStartsWithBuf.append(base[extra])
                    extra += 1
                }
            }
            if unicodeCIStartsWithBuf.count >= cap {
                settleUnicodeCIStartsWith()
            }
        }
    }

    private func settleUnicodeCIStartsWith() {
        guard !unicodeCIStartsWithSettled else { return }
        unicodeCIStartsWithSettled = true
        let loweredPrefix = String(decoding: unicodeCIStartsWithBuf, as: UTF8.self).lowercased()
        let prefixUTF8 = Array(loweredPrefix.utf8)
        for spec in plan.unicodeCIStartsWith where outcomes[spec.predicateIdx] == nil {
            let matched = prefixUTF8.starts(with: spec.loweredUTF8)
            decide(spec.predicateIdx, matched ? .matched : .noMatch)
        }
        unicodeCIStartsWithBuf = []
    }

    private func updateEquals(_ chunk: UnsafeBufferPointer<UInt8>, chunkStart: Int) {
        guard let base = chunk.baseAddress else { return }
        for spec in plan.byteEquals {
            guard outcomes[spec.predicateIdx] == nil else { continue }
            let targetLen = spec.bytes.count
            if chunkStart + chunk.count > targetLen {
                decide(spec.predicateIdx, .noMatch)
                continue
            }
            var matched = true
            if spec.caseSensitive {
                for i in 0..<chunk.count {
                    if base[i] != spec.bytes[chunkStart + i] {
                        matched = false
                        break
                    }
                }
            } else {
                for i in 0..<chunk.count {
                    if TextComparison.asciiLower(base[i]) != spec.bytes[chunkStart + i] {
                        matched = false
                        break
                    }
                }
            }
            if !matched {
                decide(spec.predicateIdx, .noMatch)
            }
        }

        if !plan.unicodeCIEquals.isEmpty, !unicodeCIEqualsOverflowed {
            if totalDecodedBytes > plan.maxUnicodeCIEqualsBytes {
                unicodeCIEqualsOverflowed = true
                unicodeCIEqualsBuf = []
                for spec in plan.unicodeCIEquals {
                    decide(spec.predicateIdx, .noMatch)
                }
            } else {
                unicodeCIEqualsBuf.append(contentsOf: chunk)
            }
        }
    }

    private func updateEndsWithTail(_ chunk: UnsafeBufferPointer<UInt8>) {
        let keep = plan.maxEndsWithTailBytes
        guard keep > 0, let base = chunk.baseAddress else { return }
        let needsUTF8Align = !plan.unicodeCIEndsWith.isEmpty
        if chunk.count >= keep {
            var start = chunk.count - keep
            if needsUTF8Align {
                while start > 0 && (base[start] & 0xC0) == 0x80 { start -= 1 }
            }
            endsWithTail.removeAll(keepingCapacity: true)
            endsWithTail.append(contentsOf: UnsafeBufferPointer(start: base + start, count: chunk.count - start))
        } else {
            endsWithTail.append(contentsOf: chunk)
            if endsWithTail.count > keep * 2 + 64 {
                var start = endsWithTail.count - keep
                if needsUTF8Align {
                    while start > 0 && (endsWithTail[start] & 0xC0) == 0x80 { start -= 1 }
                }
                endsWithTail.removeFirst(start)
            }
        }
    }

    // MARK: - Multi-Pattern Engine Scanning

    private func stepPureAC(
        dfa: AhoCorasickDFA,
        bindings: [BodyMatchPlan.PatternBinding],
        state: inout Int,
        done: inout [Bool],
        remaining: inout Int,
        chunk: UnsafeBufferPointer<UInt8>
    ) {
        guard remaining > 0 else { return }
        _ = dfa.step(state: &state, bytes: chunk, done: &done, remainingCount: &remaining, stopOnFirst: false) { pid, _ in
            if let predIdx = bindings[pid].containsPredicateIdx {
                self.decide(predIdx, .matched)
            }
            if self.canEarlyExitNow() { return 2 }
            return 1
        }
    }

    private func scanWindowEngines() {
        if plan.csEngine.needsWindow {
            scanWindowEngine(
                plan.csEngine,
                doneMask: &csDoneMask,
                acState: &csACState,
                acDone: &csACDone,
                acRemaining: &csACRemaining,
                scannedUpTo: &scannedCSUpTo
            )
        }
        if plan.ciEngine.needsWindow, !canEarlyExitNow() {
            scanWindowEngine(
                plan.ciEngine,
                doneMask: &ciDoneMask,
                acState: &ciACState,
                acDone: &ciACDone,
                acRemaining: &ciACRemaining,
                scannedUpTo: &scannedCIUpTo
            )
        }
    }

    private func scanWindowEngine(
        _ engine: BodyMatchPlan.MultiPatternEngine,
        doneMask: inout UInt64,
        acState: inout Int,
        acDone: inout [Bool],
        acRemaining: inout Int,
        scannedUpTo: inout Int
    ) {
        let windowLen = window.count
        guard windowLen > scannedUpTo else { return }

        switch engine {
        case .none:
            scannedUpTo = windowLen

        case .singleSIMD(let pattern, let binding, let caseInsensitive):
            guard doneMask == 0 else {
                scannedUpTo = windowLen
                return
            }
            let scanStart = max(0, scannedUpTo - max(0, pattern.count - 1))
            let ciFlag: Int32 = caseInsensitive ? 1 : 0
            if binding.regexSpecIndices.isEmpty {
                let found: Int = window.withUnsafeBufferPointer { wBuf in
                    pattern.withUnsafeBufferPointer { pBuf in
                        guard let wBase = wBuf.baseAddress, let pBase = pBuf.baseAddress,
                              windowLen - scanStart >= pattern.count else { return -1 }
                        return Int(pw_simd_find(wBase + scanStart, windowLen - scanStart, pBase, pattern.count, ciFlag))
                    }
                }
                if found >= 0 {
                    if let predIdx = binding.containsPredicateIdx { decide(predIdx, .matched) }
                    doneMask = 1
                }
            } else {
                var pos = scanStart
                while pos + pattern.count <= windowLen {
                    let found: Int = window.withUnsafeBufferPointer { wBuf in
                        pattern.withUnsafeBufferPointer { pBuf in
                            guard let wBase = wBuf.baseAddress, let pBase = pBuf.baseAddress else { return -1 }
                            return Int(pw_simd_find(wBase + pos, windowLen - pos, pBase, pattern.count, ciFlag))
                        }
                    }
                    if found < 0 { break }
                    let hitPos = pos + found
                    let action = handlePatternHit(binding: binding, hitPosInWindow: hitPos, isEOF: false)
                    if action == 1 {
                        doneMask = 1
                        break
                    }
                    if action == 2 {
                        break
                    }
                    pos = hitPos + 1
                }
            }
            scannedUpTo = windowLen

        case .teddy(let matcher, let bindings):
            let allMask: UInt64 = matcher.patternCount >= 64 ? ~0 : ((1 &<< UInt64(matcher.patternCount)) &- 1)
            guard (doneMask & allMask) != allMask else {
                scannedUpTo = windowLen
                return
            }
            let scanStart = max(0, scannedUpTo - max(0, matcher.maxPatternLength - 1))
            guard windowLen - scanStart >= 2 else {
                scannedUpTo = windowLen
                return
            }
            if !engine.hasRegexBindings {
                let before = doneMask
                window.withUnsafeBufferPointer { wBuf in
                    guard let wBase = wBuf.baseAddress else { return }
                    let slice = UnsafeBufferPointer(start: wBase + scanStart, count: windowLen - scanStart)
                    matcher.scan(slice, doneMask: &doneMask, stopOnFirst: false)
                }
                var newlyMatched = doneMask & ~before
                while newlyMatched != 0 {
                    let pid = newlyMatched.trailingZeroBitCount
                    newlyMatched &= newlyMatched &- 1
                    if let predIdx = bindings[pid].containsPredicateIdx {
                        decide(predIdx, .matched)
                    }
                }
            } else {
                // Collect callback hits against the immutable window buffer via slice scan.
                // Note: `window` is never mutated during `matcher.scan`.
                let sliceCount = windowLen - scanStart
                var scanMask = doneMask
                window.withUnsafeBufferPointer { wBuf in
                    guard let wBase = wBuf.baseAddress else { return }
                    let slice = UnsafeBufferPointer(start: wBase + scanStart, count: sliceCount)
                    matcher.scan(slice, doneMask: &scanMask, stopOnFirst: false) { pid, relPos in
                        self.handlePatternHit(binding: bindings[pid], hitPosInWindow: scanStart + relPos, isEOF: false)
                    }
                }
                doneMask = scanMask
            }
            scannedUpTo = windowLen

        case .ahoCorasick(let dfa, let bindings):
            guard acRemaining > 0 else {
                scannedUpTo = windowLen
                return
            }
            let newStart = scannedUpTo
            let newCount = windowLen - newStart
            window.withUnsafeBufferPointer { wBuf in
                guard let wBase = wBuf.baseAddress else { return }
                let slice = UnsafeBufferPointer(start: wBase + newStart, count: newCount)
                _ = dfa.step(
                    state: &acState, bytes: slice, done: &acDone, remainingCount: &acRemaining, stopOnFirst: false
                ) { pid, relEnd in
                    let binding = bindings[pid]
                    let endPos = newStart + relEnd
                    let hitPos = max(0, endPos - binding.patternBytes.count)
                    return self.handlePatternHit(binding: binding, hitPosInWindow: hitPos, isEOF: false)
                }
            }
            scannedUpTo = windowLen
        }
    }

    /// Handles a multi-pattern match at `hitPosInWindow`.
    /// Returns: `0` = continue, `1` = mark pattern done, `2` = abort scan immediately.
    private func handlePatternHit(
        binding: BodyMatchPlan.PatternBinding,
        hitPosInWindow: Int,
        isEOF: Bool
    ) -> Int32 {
        if let predIdx = binding.containsPredicateIdx {
            decide(predIdx, .matched)
        }
        var allRegexesDecided = true
        let anchorLen = binding.patternBytes.count
        for regexIdx in binding.regexSpecIndices {
            let predIdx = plan.regexSpecs[regexIdx].predicateIdx
            if outcomes[predIdx] != nil { continue }
            evaluateLocalRegexHit(regexIdx: regexIdx, hitPosInWindow: hitPosInWindow, anchorLen: anchorLen, isEOF: isEOF)
            if outcomes[predIdx] == nil {
                allRegexesDecided = false
                if !isEOF && hitPosInWindow + anchorLen + Self.localRegexHalfWindow > window.count {
                    pendingEdgeHits.append(
                        PendingEdgeHit(
                            regexIdx: regexIdx,
                            hitStreamOffset: windowStreamOffset + hitPosInWindow,
                            anchorLen: anchorLen
                        ))
                }
            }
        }
        if canEarlyExitNow() { return 2 }
        return allRegexesDecided ? 1 : 0
    }

    private func reverifyPendingEdgeHits(isEOF: Bool) {
        guard !pendingEdgeHits.isEmpty else { return }
        var remaining: [PendingEdgeHit] = []
        remaining.reserveCapacity(pendingEdgeHits.count)
        for hit in pendingEdgeHits {
            let predIdx = plan.regexSpecs[hit.regexIdx].predicateIdx
            if outcomes[predIdx] != nil { continue }
            let hitPos = hit.hitStreamOffset - windowStreamOffset
            guard hitPos >= 0 && hitPos < window.count else { continue }
            if !isEOF && hitPos + hit.anchorLen + Self.localRegexHalfWindow > window.count {
                // Still near the right edge; test now if new bytes arrived, and keep pending for later.
                evaluateLocalRegexHit(regexIdx: hit.regexIdx, hitPosInWindow: hitPos, anchorLen: hit.anchorLen, isEOF: false)
                if outcomes[predIdx] == nil {
                    remaining.append(hit)
                }
            } else {
                evaluateLocalRegexHit(regexIdx: hit.regexIdx, hitPosInWindow: hitPos, anchorLen: hit.anchorLen, isEOF: isEOF)
            }
        }
        pendingEdgeHits = remaining
    }

    // MARK: - Windowed Regex & Non-ASCII CI Evaluation

    private func prepareRegexesIfNeeded() {
        guard !regexPrepared else { return }
        regexPrepared = true
        for (regexIdx, spec) in plan.regexSpecs.enumerated() {
            do {
                let compiled = try cache.bodyRegex(spec.pattern, caseInsensitive: !spec.caseSensitive)
                regexCompiled[regexIdx] = compiled
                if compiled.isDisabled {
                    decide(spec.predicateIdx, .disabled)
                }
            } catch {
                decide(spec.predicateIdx, .unreadable)
            }
        }
    }

    private func evaluateLocalRegexHit(regexIdx: Int, hitPosInWindow: Int, anchorLen: Int, isEOF: Bool) {
        var byteStart = max(0, hitPosInWindow - Self.localRegexHalfWindow)
        var byteEnd = min(window.count, hitPosInWindow + anchorLen + Self.localRegexHalfWindow)
        // Snap local slice outward to valid UTF-8 scalar boundaries.
        while byteStart > 0 && (window[byteStart] & 0xC0) == 0x80 { byteStart -= 1 }
        while byteEnd < window.count && (window[byteEnd] & 0xC0) == 0x80 { byteEnd += 1 }
        evaluateRegexSlice(regexIdx: regexIdx, byteStart: byteStart, byteEnd: byteEnd, isEOF: isEOF)
    }

    private func scanWindowUnanchoredAndNonASCII(isEOF: Bool) {
        if !plan.unanchoredRegexIndices.isEmpty, !window.isEmpty {
            for regexIdx in plan.unanchoredRegexIndices {
                let predIdx = plan.regexSpecs[regexIdx].predicateIdx
                if outcomes[predIdx] != nil { continue }
                evaluateRegexSlice(regexIdx: regexIdx, byteStart: 0, byteEnd: window.count, isEOF: isEOF)
            }
        }

        if !plan.nonASCIICIContains.isEmpty, !window.isEmpty {
            let hasUndecided = plan.nonASCIICIContains.contains { outcomes[$0.predicateIdx] == nil }
            if hasUndecided {
                let loweredWindow = String(decoding: window, as: UTF8.self).lowercased()
                TextComparison.withUTF8Bytes(loweredWindow) { hBuf in
                    guard let hBase = hBuf.baseAddress else { return }
                    for spec in plan.nonASCIICIContains where outcomes[spec.predicateIdx] == nil {
                        guard spec.loweredUTF8.count <= hBuf.count else { continue }
                        let found = spec.loweredUTF8.withUnsafeBufferPointer { nBuf -> Int in
                            guard let nBase = nBuf.baseAddress else { return -1 }
                            return Int(pw_simd_find(hBase, hBuf.count, nBase, nBuf.count, 0))
                        }
                        if found >= 0 {
                            decide(spec.predicateIdx, .matched)
                        }
                    }
                }
            }
        }
    }

    private func evaluateRegexSlice(regexIdx: Int, byteStart: Int, byteEnd: Int, isEOF: Bool) {
        let spec = plan.regexSpecs[regexIdx]
        guard outcomes[spec.predicateIdx] == nil else { return }
        guard let pattern = regexCompiled[regexIdx] else {
            decide(spec.predicateIdx, .unreadable)
            return
        }

        let deadline: Duration
        let countsStrikes: Bool
        let checkBefore: Bool
        if let existing = regexDeadline[regexIdx] {
            deadline = existing
            countsStrikes = regexCountsStrikes[regexIdx]
            checkBefore = true
        } else {
            let budget = pattern.bodyBudget
            let capped = bodyRegexLimit.map { $0 < budget.maxDuration } ?? false
            let limit = capped ? bodyRegexLimit! : budget.maxDuration
            countsStrikes = !capped
            deadline = budget.clock() + limit
            regexDeadline[regexIdx] = deadline
            regexCountsStrikes[regexIdx] = countsStrikes
            checkBefore = false
        }
        regexRanWindow[regexIdx] = true

        let touchesStart = (windowStreamOffset + byteStart == 0)
        let touchesEnd = isEOF && (byteEnd == window.count)
        let needsLeadSentinel = !touchesStart
        let needsTrailSentinel = !touchesEnd

        let sliceText = String(decoding: window[byteStart..<byteEnd], as: UTF8.self)
        let searchText: String
        let searchRange: NSRange
        let withoutAnchoringBounds: Bool

        if !needsLeadSentinel && !needsTrailSentinel {
            searchText = sliceText
            searchRange = NSRange(location: 0, length: sliceText.utf16.count)
            withoutAnchoringBounds = false
        } else {
            var wrapped = ""
            wrapped.reserveCapacity(sliceText.utf8.count + 2)
            if needsLeadSentinel { wrapped.append("\u{0000}") }
            wrapped.append(sliceText)
            if needsTrailSentinel { wrapped.append("\u{0000}") }
            searchText = wrapped
            searchRange = NSRange(location: needsLeadSentinel ? 1 : 0, length: sliceText.utf16.count)
            withoutAnchoringBounds = true
        }

        switch pattern.matchesBodyWindow(
            searchText,
            searchRange: searchRange,
            withoutAnchoringBounds: withoutAnchoringBounds,
            deadline: deadline,
            countsStrikes: countsStrikes,
            checkDeadlineBeforeRun: checkBefore
        ) {
        case .matched:
            decide(spec.predicateIdx, .matched)
        case .noMatch, .inputTooLong:
            break
        case .timedOut:
            decide(spec.predicateIdx, .timedOut)
        case .disabled:
            decide(spec.predicateIdx, .disabled)
        }
    }

    private func shiftWindow() {
        let keep = plan.requiredOverlapBytes
        guard window.count > keep else { return }
        var drop = window.count - keep
        // Snap kept overlap backward to a valid UTF-8 scalar boundary.
        while drop > 0 && (window[drop] & 0xC0) == 0x80 {
            drop -= 1
        }
        guard drop > 0 else { return }
        window.removeFirst(drop)
        windowStreamOffset += drop
        scannedCSUpTo = max(0, scannedCSUpTo - drop)
        scannedCIUpTo = max(0, scannedCIUpTo - drop)
    }

    // MARK: - Finalization

    private func finalizeAtEOF(isCancelled: () -> Bool) {
        if !plan.unicodeCIStartsWith.isEmpty, !unicodeCIStartsWithSettled {
            settleUnicodeCIStartsWith()
        }

        for spec in plan.byteEquals where outcomes[spec.predicateIdx] == nil {
            decide(spec.predicateIdx, totalDecodedBytes == spec.bytes.count ? .matched : .noMatch)
        }

        if !plan.unicodeCIEquals.isEmpty, !unicodeCIEqualsOverflowed {
            let loweredBody = String(decoding: unicodeCIEqualsBuf, as: UTF8.self).lowercased()
            let bodyUTF8 = Array(loweredBody.utf8)
            for spec in plan.unicodeCIEquals where outcomes[spec.predicateIdx] == nil {
                decide(spec.predicateIdx, bodyUTF8 == spec.loweredUTF8 ? .matched : .noMatch)
            }
        }

        if !plan.byteEndsWith.isEmpty || !plan.unicodeCIEndsWith.isEmpty {
            for spec in plan.byteEndsWith where outcomes[spec.predicateIdx] == nil {
                let targetLen = spec.bytes.count
                guard endsWithTail.count >= targetLen else {
                    decide(spec.predicateIdx, .noMatch)
                    continue
                }
                let start = endsWithTail.count - targetLen
                var matched = true
                if spec.caseSensitive {
                    for i in 0..<targetLen where endsWithTail[start + i] != spec.bytes[i] {
                        matched = false
                        break
                    }
                } else {
                    for i in 0..<targetLen where TextComparison.asciiLower(endsWithTail[start + i]) != spec.bytes[i] {
                        matched = false
                        break
                    }
                }
                decide(spec.predicateIdx, matched ? .matched : .noMatch)
            }

            if !plan.unicodeCIEndsWith.isEmpty {
                let loweredTail = String(decoding: endsWithTail, as: UTF8.self).lowercased()
                let tailUTF8 = Array(loweredTail.utf8)
                for spec in plan.unicodeCIEndsWith where outcomes[spec.predicateIdx] == nil {
                    let targetLen = spec.loweredUTF8.count
                    let matched = tailUTF8.count >= targetLen
                        && tailUTF8[(tailUTF8.count - targetLen)...].elementsEqual(spec.loweredUTF8)
                    decide(spec.predicateIdx, matched ? .matched : .noMatch)
                }
            }
        }

        if plan.needsSlidingWindow {
            if isCancelled() {
                cancelled = true
                return
            }
            reverifyPendingEdgeHits(isEOF: true)
            if isCancelled() {
                cancelled = true
                return
            }
            scanWindowUnanchoredAndNonASCII(isEOF: true)
        }

        // Complete breaker streaks for regexes that ran without timing out.
        for (regexIdx, spec) in plan.regexSpecs.enumerated() where outcomes[spec.predicateIdx] == nil {
            if regexRanWindow[regexIdx], let pattern = regexCompiled[regexIdx] {
                pattern.recordBodyCompletion()
            }
            decide(spec.predicateIdx, .noMatch)
        }

        // Any remaining undecided predicates (unmatched contains, short startsWith, etc.) are .noMatch.
        for idx in outcomes.indices where outcomes[idx] == nil {
            outcomes[idx] = .noMatch
        }
        undecidedCount = 0
    }

    // MARK: - Helpers

    @inline(__always)
    private func decide(_ idx: Int, _ result: BodyPredicateResult) {
        if outcomes[idx] == nil {
            outcomes[idx] = result
            undecidedCount -= 1
        }
    }

    @inline(__always)
    private func canEarlyExitNow() -> Bool {
        allowEarlyExit && !materializing && !plan.isEmpty && totalDecodedBytes > 0 && undecidedCount == 0
    }

    private func buildReport() -> BodyPredicateReport {
        var map: [BodyPredicateKey: BodyPredicateResult] = [:]
        map.reserveCapacity(plan.predicates.count)
        for (idx, key) in plan.predicates.enumerated() {
            map[key] = outcomes[idx] ?? .noMatch
        }
        return BodyPredicateReport(
            results: map,
            isReadOnlyCharset: isReadOnlyCharset,
            totalDecodedBytes: totalDecodedBytes
        )
    }

    private func dropTemporaryBuffers() {
        materializedBytes = Data()
        window = []
        endsWithTail = []
        unicodeCIStartsWithBuf = []
        unicodeCIEqualsBuf = []
        pendingEdgeHits = []
    }
}
