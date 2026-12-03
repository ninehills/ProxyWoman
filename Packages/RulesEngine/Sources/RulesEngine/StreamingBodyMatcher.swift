import CBodyCodec
import FlowStore
import Foundation

public struct BodyPredicateKey: Hashable, Sendable {
    public enum Operation: String, Hashable, Sendable { case contains, equals, startsWith, endsWith, isEmpty, regex }
    public var op: Operation
    public var value: String
    public var caseSensitive: Bool

    public init(op: Operation, value: String = "", caseSensitive: Bool = false) {
        (self.op, self.value, self.caseSensitive) = (op, op == .isEmpty ? "" : value, op == .isEmpty ? true : caseSensitive)
    }

    public init?(row: ConditionRow) {
        switch row.op {
        case .contains, .notContains: self.init(op: .contains, value: row.value, caseSensitive: row.caseSensitive)
        case .equals, .notEquals: self.init(op: .equals, value: row.value, caseSensitive: row.caseSensitive)
        case .startsWith: self.init(op: .startsWith, value: row.value, caseSensitive: row.caseSensitive)
        case .endsWith: self.init(op: .endsWith, value: row.value, caseSensitive: row.caseSensitive)
        case .isEmpty, .isNotEmpty: self.init(op: .isEmpty)
        case .regex: self.init(op: .regex, value: row.value, caseSensitive: row.caseSensitive)
        default: return nil
        }
    }
}

public enum BodyPredicateResult: Sendable, Equatable { case matched, noMatch, timedOut, disabled, unreadable }

public struct BodyPredicateReport: Sendable, Equatable {
    public var results: [BodyPredicateKey: BodyPredicateResult]
    public var isReadOnlyCharset: Bool
    public var totalDecodedBytes: Int
    public init(results: [BodyPredicateKey: BodyPredicateResult] = [:], isReadOnlyCharset: Bool = false, totalDecodedBytes: Int = 0) {
        (self.results, self.isReadOnlyCharset, self.totalDecodedBytes) = (results, isReadOnlyCharset, totalDecodedBytes)
    }
}

public struct BodyMatchPlan: Sendable, Equatable {
    struct LiteralSpec: Sendable {
        let idx: Int
        let bytes: [UInt8]
        let ciFlag: Int32
    }

    public let predicates: [BodyPredicateKey]
    public let hasUpstreamRewriteRule: Bool
    public var isEmpty: Bool { predicates.isEmpty }
    public var canEarlyExitOnAllContains: Bool { !predicates.isEmpty && predicates.allSatisfy { $0.op == .contains } }

    let trivialIndices: [Int], emptyIndices: [Int], startsIndices: [Int], endsIndices: [Int], equalsIndices: [Int]
    let maxHeadBytes: Int, maxTailBytes: Int, maxEqualsBytes: Int, requiredOverlapBytes: Int, needsSlidingWindow: Bool
    let simdContains: [LiteralSpec], nonASCIICIContains: [(idx: Int, loweredUTF8: [UInt8])], regexIndices: [Int]

    public init(rules: [Rule], direction: HTTPMessageDirection) {
        let targetField: ConditionField = direction == .request ? .requestBody : .responseBody
        var seen = Set<BodyPredicateKey>(), collected: [BodyPredicateKey] = [], sawRewrite = false, sawLater = false, upstream = false
        for rule in rules where !rule.isConnectOnlyRule {
            let rows = rule.conditions.rows.filter { $0.field == targetField }, jp = rule.conditions.judgmentPoint
            if !rows.isEmpty {
                if sawRewrite { upstream = true }
                if (direction == .request && jp >= .response) || (direction == .response && jp == .completion) { sawLater = true }
                for row in rows { if let key = BodyPredicateKey(row: row), seen.insert(key).inserted { collected.append(key) } }
            }
            if ((direction == .request && jp < .response) || (direction == .response && jp <= .response)),
                rule.actions.contains(where: { if case .rewriteBody(let d, _) = $0.kind { d == direction } else { false } }) { sawRewrite = true }
        }
        self.init(predicates: collected, hasUpstreamRewriteRule: upstream || (sawLater && sawRewrite))
    }

    public init(group: ConditionGroup, field: ConditionField) {
        self.init(predicates: group.rows.filter { $0.field == field }.compactMap(BodyPredicateKey.init), hasUpstreamRewriteRule: false)
    }

    public init(predicates rawPredicates: [BodyPredicateKey], hasUpstreamRewriteRule: Bool = false) {
        var seen = Set<BodyPredicateKey>()
        let deduped = rawPredicates.filter { seen.insert($0).inserted }
        (self.predicates, self.hasUpstreamRewriteRule) = (deduped, hasUpstreamRewriteRule)
        var trivial: [Int] = [], empties: [Int] = [], starts: [Int] = [], ends: [Int] = [], equals: [Int] = []
        var simd: [LiteralSpec] = [], nonASCII: [(Int, [UInt8])] = [], regexes: [Int] = []
        var maxHead = 0, maxTail = 0, maxEq = 0, overlap = 0
        func win(_ v: String, _ cs: Bool) -> Int { cs || TextComparison.isASCII(v) ? v.utf8.count : max(v.lowercased().utf8.count * 4 + 16, 64) }
        for (idx, k) in deduped.enumerated() {
            switch k.op {
            case .isEmpty: empties.append(idx)
            case .startsWith:
                if k.value.isEmpty { trivial.append(idx) } else {
                    starts.append(idx)
                    maxHead = max(maxHead, win(k.value, k.caseSensitive))
                }
            case .endsWith:
                if k.value.isEmpty { trivial.append(idx) } else {
                    ends.append(idx)
                    maxTail = max(maxTail, win(k.value, k.caseSensitive))
                }
            case .equals:
                if k.value.isEmpty { empties.append(idx) } else {
                    equals.append(idx)
                    maxEq = max(maxEq, win(k.value, k.caseSensitive))
                }
            case .contains:
                if k.value.isEmpty { trivial.append(idx) }
                else if k.caseSensitive || TextComparison.isASCII(k.value) {
                    let b = k.caseSensitive ? Array(k.value.utf8) : TextComparison.asciiLowercasedBytes(k.value)
                    simd.append(LiteralSpec(idx: idx, bytes: b, ciFlag: k.caseSensitive ? 0 : 1))
                    overlap = max(overlap, max(0, b.count - 1))
                } else {
                    let b = Array(k.value.lowercased().utf8)
                    nonASCII.append((idx, b))
                    overlap = max(overlap, max(b.count * 4 + 16, 64))
                }
            case .regex:
                regexes.append(idx)
                overlap = max(overlap, 4096)
            }
        }
        (self.trivialIndices, self.emptyIndices, self.startsIndices, self.endsIndices, self.equalsIndices) = (trivial, empties, starts, ends, equals)
        (self.maxHeadBytes, self.maxTailBytes, self.maxEqualsBytes, self.requiredOverlapBytes) = (maxHead, maxTail, maxEq, overlap)
        (self.simdContains, self.nonASCIICIContains, self.regexIndices) = (simd, nonASCII, regexes)
        self.needsSlidingWindow = !simd.isEmpty || !nonASCII.isEmpty || !regexes.isEmpty
    }

    public static func == (lhs: BodyMatchPlan, rhs: BodyMatchPlan) -> Bool {
        lhs.predicates == rhs.predicates && lhs.hasUpstreamRewriteRule == rhs.hasUpstreamRewriteRule
    }
}

public final class StreamingBodyEvaluator {
    public enum FeedOutcome: Sendable, Equatable { case needMore, earlyDecided(BodyPeek), overflowTooLarge, failed(RuleOutcomeCode) }
    private struct RegexState {
        var pattern: RegexPattern?
        var deadline: Duration?
        var ran = false
        var countsStrikes = true
    }
    private static let scanBlockBytes = 65_536

    private let headers: [HeaderField], plan: BodyMatchPlan, limits: RulesLimits, cache: PatternCache
    private let allowEarlyExit: Bool, bodyRegexLimit: Duration?
    private var materializing: Bool, materializedBytes = Data(), initialized = false
    private var decompressor: StreamingBodyDecompressor?, textDecoder: StreamingTextDecoder?, isReadOnlyCharset = false
    private var totalRawBytes = 0, totalDecompressedBytes = 0, totalDecodedBytes = 0
    private var terminalFailure: RuleOutcomeCode?, earlyDecidedPeek: BodyPeek?, cancelled = false, finished = false
    private var outcomes: [BodyPredicateResult?], undecidedCount: Int
    private var prefixBuf: [UInt8] = [], headSettled = false, equalsOverflowed = false, tailBuf: [UInt8] = []
    private var regexStates: [RegexState], regexPrepared = false
    private var window: [UInt8] = [], windowOffset = 0, scannedUpTo = 0

    public init(
        headers: [HeaderField], plan: BodyMatchPlan, limits: RulesLimits = RulesLimits(),
        cache: PatternCache = .shared, materializeWithinRewriteCap: Bool = false,
        allowEarlyExit: Bool = false, bodyRegexLimit: Duration? = nil
    ) {
        (self.headers, self.plan, self.limits, self.cache) = (headers, plan, limits, cache)
        (self.materializing, self.allowEarlyExit, self.bodyRegexLimit) = (materializeWithinRewriteCap, allowEarlyExit, bodyRegexLimit)
        (self.outcomes, self.undecidedCount) = ([BodyPredicateResult?](repeating: nil, count: plan.predicates.count), plan.predicates.count)
        self.regexStates = [RegexState](repeating: RegexState(), count: plan.regexIndices.count)
        if plan.needsSlidingWindow { self.window.reserveCapacity(Self.scanBlockBytes + plan.requiredOverlapBytes) }
    }

    public func feed(_ data: Data, isCancelled: () -> Bool = { false }) -> FeedOutcome {
        data.withUnsafeBytes { feed($0.bindMemory(to: UInt8.self), isCancelled: isCancelled) }
    }

    public func feed(_ bytes: UnsafeBufferPointer<UInt8>, isCancelled: () -> Bool = { false }) -> FeedOutcome {
        if cancelled || isCancelled() {
            cancelled = true
            return .earlyDecided(.notCollected)
        }
        if let peek = earlyDecidedPeek { return .earlyDecided(peek) }
        if let fail = terminalFailure { return fail == .bodyTooLarge ? .overflowTooLarge : .failed(fail) }
        guard !bytes.isEmpty else { return .needMore }
        if !initialized {
            if let fail = initPipeline() {
                terminalFailure = fail
                return fail == .bodyTooLarge ? .overflowTooLarge : .failed(fail)
            }
            initialized = true
        }
        totalRawBytes += bytes.count
        guard let decompressor, let textDecoder else {
            terminalFailure = .bodySkippedNotText
            return .failed(.bodySkippedNotText)
        }
        if let fail = runDecoding({
            _ = try decompressor.feed(bytes) { try self.pumpDecompressed($0, textDecoder: textDecoder, isCancelled: isCancelled) }
        }) { return fail == .bodyTooLarge ? .overflowTooLarge : .failed(fail) }
        if cancelled { return .earlyDecided(.notCollected) }
        if let peek = earlyDecidedPeek {
            dropBuffers()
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
        if let fail = terminalFailure { return .skipped(fail) }
        if finished { return .empty }
        finished = true
        guard totalRawBytes > 0, let decompressor, let textDecoder else { return .empty }
        if let fail = runDecoding({
            try decompressor.finish { try self.pumpDecompressed($0, textDecoder: textDecoder, isCancelled: isCancelled) }
            guard !self.cancelled, self.earlyDecidedPeek == nil else { return }
            try textDecoder.finish { utf8 in
                if isCancelled() {
                    self.cancelled = true
                    return true
                }
                return self.processUTF8(utf8)
            }
        }) { return .skipped(fail) }
        if cancelled || isCancelled() { return .notCollected }
        if let peek = earlyDecidedPeek {
            dropBuffers()
            return peek
        }
        guard totalDecodedBytes > 0 else { return .empty }
        if materializing {
            let text = String(decoding: materializedBytes, as: UTF8.self)
            dropBuffers()
            return isReadOnlyCharset ? .readOnlyText(text) : .text(text)
        }
        finalizeAtEOF(isCancelled: isCancelled)
        if cancelled || isCancelled() { return .notCollected }
        let report = buildReport()
        dropBuffers()
        return .evaluated(report)
    }

    private func pumpDecompressed(_ dec: UnsafeBufferPointer<UInt8>, textDecoder: StreamingTextDecoder, isCancelled: () -> Bool) throws -> Bool {
        if isCancelled() {
            cancelled = true
            return true
        }
        totalDecompressedBytes += dec.count
        return try textDecoder.feed(dec) { utf8 in
            if isCancelled() {
                self.cancelled = true
                return true
            }
            return self.processUTF8(utf8)
        }
    }

    private func runDecoding(_ body: () throws -> Void) -> RuleOutcomeCode? {
        do {
            try body()
            return nil
        } catch BodyContentCodec.Failure.tooLarge {
            terminalFailure = .bodyTooLarge
            dropBuffers()
            return .bodyTooLarge
        } catch {
            terminalFailure = .bodySkippedNotText
            dropBuffers()
            return .bodySkippedNotText
        }
    }

    public static func evaluate(
        lease: HTTPBodyReadLease, offset: Int, count: Int, headers: [HeaderField], plan: BodyMatchPlan,
        limits: RulesLimits = RulesLimits(), cache: PatternCache = .shared,
        materializeWithinRewriteCap: Bool = false, allowEarlyExit: Bool = true,
        isCancelled: @Sendable () -> Bool = { false }
    ) -> BodyPeek {
        guard count > 0 else { return .empty }
        guard count <= limits.conditionBodyBytes else { return .skipped(.bodyTooLarge) }
        if isCancelled() { return .notCollected }
        let ct = headers.values(for: "content-type").first
        guard BodyTextCodec.isTextLike(contentType: ct), let charset = StreamingTextDecoder.parseCharset(contentType: ct) else { return .skipped(.bodySkippedNotText) }
        let evaluator = StreamingBodyEvaluator(
            headers: headers, plan: plan, limits: limits, cache: cache,
            materializeWithinRewriteCap: materializeWithinRewriteCap, allowEarlyExit: allowEarlyExit)
        if !BodyContentCodec.hasRealEncoding(headers.values(for: "content-encoding").first), charset.isZeroCopyUTF8OrASCII, !materializeWithinRewriteCap {
            return (try? lease.withMappedBytes(offset: offset, count: count) { evaluator.feedAll($0, isCancelled: isCancelled) }) ?? .skipped(.bodySkippedUnavailable)
        }
        var readOffset = offset, end = offset + count
        while readOffset < end {
            if isCancelled() { return .notCollected }
            guard let chunk = try? lease.readChunkSync(offset: readOffset, maxBytes: min(scanBlockBytes, end - readOffset)), !chunk.isEmpty else {
                return .skipped(.bodySkippedUnavailable)
            }
            readOffset += chunk.count
            if let done = unwrapOutcome(evaluator.feed(chunk, isCancelled: isCancelled)) { return done }
        }
        return evaluator.finish(isCancelled: isCancelled)
    }

    public static func evaluate(
        data: Data, headers: [HeaderField], plan: BodyMatchPlan, limits: RulesLimits = RulesLimits(),
        cache: PatternCache = .shared, materializeWithinRewriteCap: Bool = false, allowEarlyExit: Bool = true
    ) -> BodyPeek {
        guard !data.isEmpty else { return .empty }
        guard data.count <= limits.conditionBodyBytes else { return .skipped(.bodyTooLarge) }
        let evaluator = StreamingBodyEvaluator(
            headers: headers, plan: plan, limits: limits, cache: cache,
            materializeWithinRewriteCap: materializeWithinRewriteCap, allowEarlyExit: allowEarlyExit)
        return data.withUnsafeBytes { evaluator.feedAll($0.bindMemory(to: UInt8.self), isCancelled: { false }) }
    }

    private func feedAll(_ bytes: UnsafeBufferPointer<UInt8>, isCancelled: () -> Bool) -> BodyPeek {
        guard let base = bytes.baseAddress, !bytes.isEmpty else { return .empty }
        var pos = 0
        while pos < bytes.count {
            if isCancelled() { return .notCollected }
            let len = min(Self.scanBlockBytes, bytes.count - pos)
            if let done = Self.unwrapOutcome(feed(UnsafeBufferPointer(start: base + pos, count: len), isCancelled: isCancelled)) { return done }
            pos += len
        }
        return finish(isCancelled: isCancelled)
    }

    private static func unwrapOutcome(_ o: FeedOutcome) -> BodyPeek? {
        switch o {
        case .needMore: nil
        case .earlyDecided(let peek): peek
        case .overflowTooLarge: .skipped(.bodyTooLarge)
        case .failed(let code): .skipped(code)
        }
    }

    private func initPipeline() -> RuleOutcomeCode? {
        let ct = headers.values(for: "content-type").first
        guard BodyTextCodec.isTextLike(contentType: ct) else { return .bodySkippedNotText }
        do {
            decompressor = try StreamingBodyDecompressor(contentEncoding: headers.values(for: "content-encoding").first, maxOutputBytes: limits.conditionBodyBytes)
            let dec = try StreamingTextDecoder(contentType: ct)
            (textDecoder, isReadOnlyCharset) = (dec, dec.isReadOnlyCharset)
            return nil
        } catch BodyContentCodec.Failure.tooLarge { return .bodyTooLarge }
        catch { return .bodySkippedNotText }
    }

    private func processUTF8(_ chunk: UnsafeBufferPointer<UInt8>) -> Bool {
        guard !chunk.isEmpty, let base = chunk.baseAddress else { return false }
        if totalDecodedBytes == 0 {
            for idx in plan.emptyIndices { decide(idx, .noMatch) }
            for idx in plan.trivialIndices { decide(idx, .matched) }
            if !regexPrepared {
                regexPrepared = true
                for (i, pIdx) in plan.regexIndices.enumerated() {
                    let k = plan.predicates[pIdx]
                    do {
                        let compiled = try cache.bodyRegex(k.value, caseInsensitive: !k.caseSensitive)
                        regexStates[i].pattern = compiled
                        if compiled.isDisabled { decide(pIdx, .disabled) }
                    } catch { decide(pIdx, .unreadable) }
                }
            }
        }
        totalDecodedBytes += chunk.count
        if materializing {
            if totalDecompressedBytes <= limits.rewriteBodyBytes, materializedBytes.count + chunk.count <= limits.rewriteBodyBytes {
                materializedBytes.append(base, count: chunk.count)
            } else { (materializing, materializedBytes) = (false, Data()) }
        }
        let needHead = !plan.startsIndices.isEmpty && !headSettled
        let needEq = !plan.equalsIndices.isEmpty && !equalsOverflowed
        if needEq && totalDecodedBytes > plan.maxEqualsBytes {
            equalsOverflowed = true
            for idx in plan.equalsIndices { decide(idx, .noMatch) }
        }
        let keepPrefix = max(needHead ? plan.maxHeadBytes : 0, (!plan.equalsIndices.isEmpty && !equalsOverflowed) ? plan.maxEqualsBytes : 0)
        if keepPrefix > 0 {
            let need = keepPrefix - prefixBuf.count
            if need > 0 {
                var take = min(chunk.count, need)
                while take < chunk.count && (base[take] & 0xC0) == 0x80 { take += 1 }
                prefixBuf.append(contentsOf: UnsafeBufferPointer(start: base, count: take))
            }
            if needHead && prefixBuf.count >= plan.maxHeadBytes {
                headSettled = true
                settle(plan.startsIndices, op: .startsWith, bytes: prefixBuf)
                if plan.equalsIndices.isEmpty || equalsOverflowed { prefixBuf = [] }
            }
        } else if !prefixBuf.isEmpty { prefixBuf = [] }

        if plan.maxTailBytes > 0 {
            let keep = plan.maxTailBytes
            if chunk.count >= keep {
                var start = chunk.count - keep
                while start > 0 && (base[start] & 0xC0) == 0x80 { start -= 1 }
                tailBuf.removeAll(keepingCapacity: true)
                tailBuf.append(contentsOf: UnsafeBufferPointer(start: base + start, count: chunk.count - start))
            } else {
                tailBuf.append(contentsOf: chunk)
                if tailBuf.count > keep * 2 + 64 {
                    var start = tailBuf.count - keep
                    while start > 0 && (tailBuf[start] & 0xC0) == 0x80 { start -= 1 }
                    tailBuf.removeFirst(start)
                }
            }
        }

        if plan.needsSlidingWindow {
            let maxWin = Self.scanBlockBytes + plan.requiredOverlapBytes
            var off = 0
            while off < chunk.count {
                var take = min(chunk.count - off, max(4, maxWin - window.count))
                if off + take < chunk.count {
                    while take > 0 && (base[off + take] & 0xC0) == 0x80 { take -= 1 }
                    if take == 0 { take = min(4, chunk.count - off) }
                }
                window.append(contentsOf: UnsafeBufferPointer(start: base + off, count: take))
                off += take
                scanLiterals()
                if checkEarlyExit() { return true }
                if window.count >= maxWin {
                    scanRegexAndNonASCII(isEOF: false)
                    if checkEarlyExit() { return true }
                    shiftWindow()
                }
            }
        }
        return checkEarlyExit()
    }

    private func settle(_ indices: [Int], op: ConditionOperator, bytes: [UInt8]) {
        let text = String(decoding: bytes, as: UTF8.self)
        for idx in indices where outcomes[idx] == nil {
            let k = plan.predicates[idx]
            decide(idx, TextComparison.test(op, actual: text, expected: k.value, caseSensitive: k.caseSensitive) ? .matched : .noMatch)
        }
    }

    private func scanLiterals() {
        let wLen = window.count
        guard wLen > scannedUpTo else { return }
        let prev = scannedUpTo
        scannedUpTo = wLen
        window.withUnsafeBufferPointer { wb in
            guard let wBase = wb.baseAddress else { return }
            for spec in plan.simdContains where outcomes[spec.idx] == nil {
                let start = max(0, prev - max(0, spec.bytes.count - 1))
                guard start + spec.bytes.count <= wLen else { continue }
                let hit = spec.bytes.withUnsafeBufferPointer { pb in pb.baseAddress.map { Int(pw_simd_find(wBase + start, wLen - start, $0, pb.count, spec.ciFlag)) } ?? -1 }
                if hit >= 0 { decide(spec.idx, .matched) }
            }
        }
    }

    private func scanRegexAndNonASCII(isEOF: Bool) {
        guard !window.isEmpty else { return }
        for (rIdx, pIdx) in plan.regexIndices.enumerated() where outcomes[pIdx] == nil {
            guard let pattern = regexStates[rIdx].pattern else {
                decide(pIdx, .unreadable)
                continue
            }
            let checkBefore = regexStates[rIdx].deadline != nil
            if regexStates[rIdx].deadline == nil {
                let budget = pattern.bodyBudget, capped = bodyRegexLimit.map { $0 < budget.maxDuration } ?? false
                regexStates[rIdx].deadline = budget.clock() + (capped ? bodyRegexLimit! : budget.maxDuration)
                regexStates[rIdx].countsStrikes = !capped
            }
            regexStates[rIdx].ran = true
            let lead = windowOffset != 0, trail = !isEOF, sliceText = String(decoding: window, as: UTF8.self)
            let searchText = (lead ? "\u{0000}" : "") + sliceText + (trail ? "\u{0000}" : "")
            switch pattern.matchesBodyWindow(
                searchText, searchRange: NSRange(location: lead ? 1 : 0, length: sliceText.utf16.count), withoutAnchoringBounds: lead || trail,
                deadline: regexStates[rIdx].deadline!, countsStrikes: regexStates[rIdx].countsStrikes, checkDeadlineBeforeRun: checkBefore)
            {
            case .matched: decide(pIdx, .matched)
            case .noMatch, .inputTooLong: break
            case .timedOut: decide(pIdx, .timedOut)
            case .disabled: decide(pIdx, .disabled)
            }
        }
        if plan.nonASCIICIContains.contains(where: { outcomes[$0.idx] == nil }) {
            let lowered = String(decoding: window, as: UTF8.self).lowercased()
            TextComparison.withUTF8Bytes(lowered) { hb in
                guard let hBase = hb.baseAddress else { return }
                for (pIdx, needle) in plan.nonASCIICIContains where outcomes[pIdx] == nil && needle.count <= hb.count {
                    if (needle.withUnsafeBufferPointer { nb in nb.baseAddress.map { Int(pw_simd_find(hBase, hb.count, $0, nb.count, 0)) } ?? -1 }) >= 0 { decide(pIdx, .matched) }
                }
            }
        }
    }

    private func shiftWindow() {
        guard window.count > plan.requiredOverlapBytes else { return }
        var drop = window.count - plan.requiredOverlapBytes
        while drop > 0 && (window[drop] & 0xC0) == 0x80 { drop -= 1 }
        guard drop > 0 else { return }
        window.removeFirst(drop)
        (windowOffset, scannedUpTo) = (windowOffset + drop, max(0, scannedUpTo - drop))
    }

    private func finalizeAtEOF(isCancelled: () -> Bool) {
        if !plan.startsIndices.isEmpty, !headSettled {
            headSettled = true
            settle(plan.startsIndices, op: .startsWith, bytes: prefixBuf)
        }
        if !plan.equalsIndices.isEmpty, !equalsOverflowed { settle(plan.equalsIndices, op: .equals, bytes: prefixBuf) }
        if !plan.endsIndices.isEmpty { settle(plan.endsIndices, op: .endsWith, bytes: tailBuf) }
        if plan.needsSlidingWindow {
            if isCancelled() {
                cancelled = true
                return
            }
            scanLiterals()
            if isCancelled() {
                cancelled = true
                return
            }
            scanRegexAndNonASCII(isEOF: true)
        }
        for (i, pIdx) in plan.regexIndices.enumerated() where outcomes[pIdx] == nil {
            if regexStates[i].ran { regexStates[i].pattern?.recordBodyCompletion() }
            decide(pIdx, .noMatch)
        }
        for idx in outcomes.indices where outcomes[idx] == nil { outcomes[idx] = .noMatch }
        undecidedCount = 0
    }

    private func decide(_ idx: Int, _ result: BodyPredicateResult) {
        if outcomes[idx] == nil { (outcomes[idx], undecidedCount) = (result, undecidedCount - 1) }
    }

    private func checkEarlyExit() -> Bool {
        guard allowEarlyExit && !materializing && !plan.isEmpty && totalDecodedBytes > 0 && undecidedCount == 0 else { return false }
        earlyDecidedPeek = .evaluated(buildReport())
        return true
    }

    private func buildReport() -> BodyPredicateReport {
        BodyPredicateReport(
            results: Dictionary(uniqueKeysWithValues: plan.predicates.enumerated().map { ($1, outcomes[$0] ?? .noMatch) }),
            isReadOnlyCharset: isReadOnlyCharset, totalDecodedBytes: totalDecodedBytes)
    }

    private func dropBuffers() { (materializedBytes, window, prefixBuf, tailBuf) = (Data(), [], [], []) }
}

public struct BodyNeedAssessment: Sendable, Equatable {
    public var needsBody: Bool
    public var requiresPreForwardHold: Bool
    public var needsMaterializedText: Bool
    public var allowsEarlyDecision: Bool
    public init(needsBody: Bool = false, requiresPreForwardHold: Bool = false, needsMaterializedText: Bool = false, allowsEarlyDecision: Bool = false) {
        (self.needsBody, self.requiresPreForwardHold, self.needsMaterializedText, self.allowsEarlyDecision) = (needsBody, requiresPreForwardHold, needsMaterializedText, allowsEarlyDecision)
    }
    public static let none = BodyNeedAssessment()
}

extension RuleEvaluator {
    public static func requestMayNeedBody(_ original: HTTPMessageHead, snapshot: RuleSnapshot, facts: ExchangeFacts, cache: PatternCache = .shared) -> Bool {
        assessRequestBodyNeed(original, snapshot: snapshot, facts: facts, cache: cache).needsBody
    }
    public static func assessRequestBodyNeed(_ original: HTTPMessageHead, snapshot: RuleSnapshot, facts: ExchangeFacts, cache: PatternCache = .shared) -> BodyNeedAssessment {
        guard case .request(let target, let headers) = original else { return .none }
        return assessBodyNeed(direction: .request, input: ConditionInput(target: target, requestHeaders: headers, facts: facts), rules: snapshot.evaluationOrder, pending: [:], cache: cache)
    }
    public static func responseMayNeedBody(_ original: HTTPMessageHead, after request: RequestRuleDecision, snapshot: RuleSnapshot, facts: ExchangeFacts, cache: PatternCache = .shared) -> Bool {
        assessResponseBodyNeed(original, after: request, snapshot: snapshot, facts: facts, cache: cache).needsBody
    }
    public static func assessResponseBodyNeed(_ original: HTTPMessageHead, after request: RequestRuleDecision, snapshot: RuleSnapshot, facts: ExchangeFacts, cache: PatternCache = .shared) -> BodyNeedAssessment {
        guard case .response(let status, _, let headers) = original else { return .none }
        let rules = snapshot.evaluationOrder
        guard let carry = carry(of: request, revision: snapshot.revision, rules: rules) else { return .none }
        var entering = facts
        entering.rulesModified = facts.rulesModified || request.rulesModified
        let input = ConditionInput(target: carry.target, requestHeaders: carry.requestHeaders, response: (status, headers), facts: entering, requestBody: carry.requestBody)
        let pending = Dictionary(carry.pending.map { ($0.position, $0) }, uniquingKeysWith: { first, _ in first })
        return assessBodyNeed(direction: .response, input: input, rules: rules, pending: pending, cache: cache)
    }

    private static func assessBodyNeed(
        direction: HTTPMessageDirection, input: ConditionInput, rules: [Rule],
        pending: [Int: RuleCarry.PendingRule], cache: PatternCache
    ) -> BodyNeedAssessment {
        let field: ConditionField = direction == .request ? .requestBody : .responseBody, through: EvaluationPoint = direction == .request ? .request : .response
        var needsBody = false, hold = false, materialize = false, early = true, changed = false, sawRewrite = false, sawLater = false
        for (pos, rule) in rules.enumerated() where !rule.isConnectOnlyRule {
            if let entry = pending[pos] {
                if entry.actionIndices.contains(where: { if case .rewriteBody(let d, _) = rule.actions[$0].kind { d == direction } else { false } }) { sawRewrite = true }
                changed = true
                continue
            }
            guard changed || ConditionEvaluator.mayMatch(rule.conditions, input, cache: cache, through: through) else { continue }
            let jp = rule.conditions.judgmentPoint, bodyRows = rule.conditions.rows.filter { $0.field == field }
            if !bodyRows.isEmpty {
                needsBody = true
                if sawRewrite { materialize = true }
                if (direction == .request && jp >= .response) || (direction == .response && jp == .completion) { sawLater = true }
                if requiresPreForwardHold(rule, direction: direction, at: pos, in: rules) { hold = true }
                if bodyRows.contains(where: { $0.op == .endsWith || $0.op == .notContains })
                    || rule.actions.contains(where: {
                        switch $0.kind {
                        case .rewriteBody(let d, _), .breakpoint(let d, _): d == direction
                        default: false
                        }
                    })
                { early = false }
            }
            if ((direction == .request && jp < .response) || (direction == .response && jp == .response)),
                rule.actions.contains(where: { if case .rewriteBody(let d, _) = $0.kind { d == direction } else { false } }) { sawRewrite = true }
            if !changed, rule.actions.contains(where: {
                switch $0.kind {
                case .editHeaders, .returnFile, .returnDirectory, .mapRemote, .rewriteStatus, .comment: true
                default: false
                }
            }) { changed = true }
        }
        guard needsBody else { return .none }
        if sawLater && sawRewrite { materialize = true }
        return BodyNeedAssessment(needsBody: true, requiresPreForwardHold: hold, needsMaterializedText: materialize, allowsEarlyDecision: materialize ? false : early)
    }

    private static func requiresPreForwardHold(_ rule: Rule, direction: HTTPMessageDirection, at pos: Int, in rules: [Rule]) -> Bool {
        let jp = rule.conditions.judgmentPoint
        guard jp != .completion else { return false }
        var writesComment = false, hasFinal = false
        for action in rule.actions where !action.kind.isConnectOnly {
            switch action.kind {
            case .mark: if action.isFinalEffective { hasFinal = true }
            case .comment:
                writesComment = true
                if action.isFinalEffective { hasFinal = true }
            case .hide:
                if direction == .request && jp < .response { return true }
                hasFinal = true
            default: return true
            }
        }
        let tail = rules[(pos + 1)...]
        if hasFinal {
            if direction == .request { if !tail.isEmpty { return true } }
            else if tail.contains(where: { !$0.isConnectOnlyRule && $0.conditions.judgmentPoint == .response && $0.actions.contains { !$0.kind.isAnnotation && !$0.kind.isConnectOnly } }) { return true }
        }
        return writesComment && tail.contains { (direction == .request || (!$0.isConnectOnlyRule && $0.conditions.judgmentPoint == .response)) && $0.conditions.rows.contains { $0.field == .comment } }
    }
}
