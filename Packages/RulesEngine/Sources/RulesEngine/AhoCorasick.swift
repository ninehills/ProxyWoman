import Foundation

/// Immutable, `Sendable` Aho-Corasick multi-pattern automaton for streaming byte streams.
///
/// Supports arbitrary pattern counts (including > 64 and 1-byte patterns) and both case-sensitive
/// and ASCII case-insensitive matching with zero chunk overlap required.
///
/// Uses a flat 256-entry transition table DFA when the trie has at most `flatStateLimit` states
/// (O(1) single table lookup per byte with ASCII case-folding baked into the transitions), and
/// falls back to a compact failure-link automaton for very large pattern sets to bound memory.
final class AhoCorasickDFA: Sendable {
    private static let flatStateLimit = 4096

    let patternCount: Int
    let caseInsensitive: Bool
    let patternLengths: [Int]

    private enum Automaton: Sendable {
        case flat(transitions: [Int32])
        case sparse(edgeOffsets: [Int32], edgeBytes: [UInt8], edgeTargets: [Int32], fail: [Int32])
    }

    private let automaton: Automaton
    private let outputOffsets: [Int32]
    private let outputPatternIDs: [Int32]

    init(patterns: [[UInt8]], caseInsensitive: Bool) {
        self.patternCount = patterns.count
        self.caseInsensitive = caseInsensitive
        self.patternLengths = patterns.map(\.count)

        // Build trie using per-state sorted edge lists first so we know exact state count.
        var trieEdges: [[(byte: UInt8, next: Int32)]] = [[]]
        var rawOutputs: [[Int32]] = [[]]

        for (pid, pattern) in patterns.enumerated() {
            guard !pattern.isEmpty else { continue }
            var state = 0
            for rawByte in pattern {
                let b = caseInsensitive ? TextComparison.asciiLower(rawByte) : rawByte
                if let existing = trieEdges[state].first(where: { $0.byte == b }) {
                    state = Int(existing.next)
                } else {
                    let next = Int32(trieEdges.count)
                    trieEdges[state].append((b, next))
                    trieEdges.append([])
                    rawOutputs.append([])
                    state = Int(next)
                }
            }
            rawOutputs[state].append(Int32(pid))
        }

        let stateCount = trieEdges.count

        if stateCount <= Self.flatStateLimit {
            var transitions = [Int32](repeating: -1, count: stateCount * 256)
            for s in 0..<stateCount {
                let rowBase = s * 256
                for (b, next) in trieEdges[s] {
                    transitions[rowBase + Int(b)] = next
                }
            }

            var fail = [Int32](repeating: 0, count: stateCount)
            var queue: [Int] = []
            queue.reserveCapacity(stateCount)

            // Root transitions: missing edges stay at state 0.
            for b in 0..<256 {
                let next = transitions[b]
                if next >= 0 {
                    fail[Int(next)] = 0
                    queue.append(Int(next))
                } else {
                    transitions[b] = 0
                }
            }

            var head = 0
            while head < queue.count {
                let u = queue[head]
                head += 1
                let f = Int(fail[u])
                if !rawOutputs[f].isEmpty {
                    rawOutputs[u].append(contentsOf: rawOutputs[f])
                }
                let uBase = u * 256
                let fBase = f * 256
                for b in 0..<256 {
                    let v = transitions[uBase + b]
                    if v >= 0 {
                        fail[Int(v)] = transitions[fBase + b]
                        queue.append(Int(v))
                    } else {
                        transitions[uBase + b] = transitions[fBase + b]
                    }
                }
            }

            if caseInsensitive {
                // Bake ASCII uppercase -> lowercase directly into the DFA table for branchless scanning.
                for s in 0..<stateCount {
                    let base = s * 256
                    for upper in 0x41...0x5A {
                        transitions[base + upper] = transitions[base + (upper | 0x20)]
                    }
                }
            }

            self.automaton = .flat(transitions: transitions)
        } else {
            // Compact sparse failure-link automaton for very large pattern sets.
            for s in 0..<stateCount {
                trieEdges[s].sort { $0.byte < $1.byte }
            }
            var edgeOffsets = [Int32](repeating: 0, count: stateCount + 1)
            var totalEdges = 0
            for s in 0..<stateCount {
                edgeOffsets[s] = Int32(totalEdges)
                totalEdges += trieEdges[s].count
            }
            edgeOffsets[stateCount] = Int32(totalEdges)

            var edgeBytes = [UInt8](repeating: 0, count: totalEdges)
            var edgeTargets = [Int32](repeating: 0, count: totalEdges)
            var idx = 0
            for s in 0..<stateCount {
                for (b, next) in trieEdges[s] {
                    edgeBytes[idx] = b
                    edgeTargets[idx] = next
                    idx += 1
                }
            }

            func sparseChild(of s: Int, byte: UInt8) -> Int32 {
                var lo = Int(edgeOffsets[s])
                var hi = Int(edgeOffsets[s + 1]) - 1
                while lo <= hi {
                    let mid = (lo + hi) >> 1
                    let mb = edgeBytes[mid]
                    if mb == byte { return edgeTargets[mid] }
                    if mb < byte { lo = mid + 1 } else { hi = mid - 1 }
                }
                return -1
            }

            var fail = [Int32](repeating: 0, count: stateCount)
            var queue: [Int] = []
            queue.reserveCapacity(stateCount)

            for i in Int(edgeOffsets[0])..<Int(edgeOffsets[1]) {
                let child = Int(edgeTargets[i])
                fail[child] = 0
                queue.append(child)
            }

            var head = 0
            while head < queue.count {
                let u = queue[head]
                head += 1
                let f = Int(fail[u])
                if !rawOutputs[f].isEmpty {
                    rawOutputs[u].append(contentsOf: rawOutputs[f])
                }
                for i in Int(edgeOffsets[u])..<Int(edgeOffsets[u + 1]) {
                    let b = edgeBytes[i]
                    let v = Int(edgeTargets[i])
                    var k = f
                    while true {
                        let next = sparseChild(of: k, byte: b)
                        if next >= 0 {
                            fail[v] = next
                            break
                        }
                        if k == 0 {
                            fail[v] = 0
                            break
                        }
                        k = Int(fail[k])
                    }
                    queue.append(v)
                }
            }

            self.automaton = .sparse(
                edgeOffsets: edgeOffsets, edgeBytes: edgeBytes, edgeTargets: edgeTargets, fail: fail)
        }

        // Flatten outputs into CSR layout.
        var outOffsets = [Int32](repeating: 0, count: stateCount + 1)
        var outIDs: [Int32] = []
        for s in 0..<stateCount {
            outOffsets[s] = Int32(outIDs.count)
            outIDs.append(contentsOf: rawOutputs[s])
        }
        outOffsets[stateCount] = Int32(outIDs.count)
        self.outputOffsets = outOffsets
        self.outputPatternIDs = outIDs
    }

    /// Steps the automaton through `bytes` with zero overlap required.
    ///
    /// - Parameters:
    ///   - state: Current automaton state (start at `0`, carried across chunks).
    ///   - bytes: Decoded byte slice to scan.
    ///   - done: Per-pattern completion flags (patterns with `done[pid] == true` are skipped).
    ///   - remainingCount: Number of `false` entries remaining in `done`.
    ///   - stopOnFirst: When `onMatch == nil`, stops immediately after the first match.
    ///   - onMatch: Optional callback receiving `(patternID, endOffset)` where `endOffset` is the
    ///     exclusive byte offset in `bytes` where the pattern ended. Return values:
    ///     - `0` = continue
    ///     - `1` = mark `patternID` done
    ///     - `2` = abort scan immediately
    /// - Returns: `true` if scan stopped early (`remainingCount == 0`, `stopOnFirst`, or callback returned `2`).
    @discardableResult
    func step(
        state: inout Int,
        bytes: UnsafeBufferPointer<UInt8>,
        done: inout [Bool],
        remainingCount: inout Int,
        stopOnFirst: Bool = false,
        onMatch: ((_ patternID: Int, _ endOffset: Int) -> Int32)? = nil
    ) -> Bool {
        guard remainingCount > 0, !bytes.isEmpty, let base = bytes.baseAddress else {
            return remainingCount == 0
        }
        let count = bytes.count
        var s = state
        defer { state = s }

        switch automaton {
        case .flat(let transitions):
            return transitions.withUnsafeBufferPointer { transPtr in
                outputOffsets.withUnsafeBufferPointer { outOffPtr in
                    outputPatternIDs.withUnsafeBufferPointer { outIDPtr in
                        guard let trans = transPtr.baseAddress,
                              let outOff = outOffPtr.baseAddress else { return false }
                        let outIDs = outIDPtr.baseAddress
                        for i in 0..<count {
                            s = Int(trans[(s &<< 8) &+ Int(base[i])])
                            let oStart = Int(outOff[s])
                            let oEnd = Int(outOff[s &+ 1])
                            if oStart != oEnd, let outIDs {
                                for k in oStart..<oEnd {
                                    let pid = Int(outIDs[k])
                                    if done[pid] { continue }
                                    if let onMatch {
                                        let action = onMatch(pid, i &+ 1)
                                        if action == 2 { return true }
                                        if action == 1 {
                                            done[pid] = true
                                            remainingCount &-= 1
                                            if remainingCount == 0 { return true }
                                        }
                                    } else {
                                        done[pid] = true
                                        remainingCount &-= 1
                                        if stopOnFirst || remainingCount == 0 { return true }
                                    }
                                }
                            }
                        }
                        return false
                    }
                }
            }

        case .sparse(let edgeOffsets, let edgeBytes, let edgeTargets, let fail):
            return edgeOffsets.withUnsafeBufferPointer { eoPtr in
                edgeBytes.withUnsafeBufferPointer { ebPtr in
                    edgeTargets.withUnsafeBufferPointer { etPtr in
                        fail.withUnsafeBufferPointer { fPtr in
                            outputOffsets.withUnsafeBufferPointer { outOffPtr in
                                outputPatternIDs.withUnsafeBufferPointer { outIDPtr in
                                    guard let eo = eoPtr.baseAddress,
                                          let eb = ebPtr.baseAddress,
                                          let et = etPtr.baseAddress,
                                          let fl = fPtr.baseAddress,
                                          let outOff = outOffPtr.baseAddress else { return false }
                                    let outIDs = outIDPtr.baseAddress
                                    for i in 0..<count {
                                        let rawB = base[i]
                                        let b = caseInsensitive ? TextComparison.asciiLower(rawB) : rawB
                                        while true {
                                            var lo = Int(eo[s])
                                            var hi = Int(eo[s &+ 1]) &- 1
                                            var found: Int32 = -1
                                            while lo <= hi {
                                                let mid = (lo &+ hi) >> 1
                                                let mb = eb[mid]
                                                if mb == b {
                                                    found = et[mid]
                                                    break
                                                }
                                                if mb < b { lo = mid &+ 1 } else { hi = mid &- 1 }
                                            }
                                            if found >= 0 {
                                                s = Int(found)
                                                break
                                            }
                                            if s == 0 { break }
                                            s = Int(fl[s])
                                        }
                                        let oStart = Int(outOff[s])
                                        let oEnd = Int(outOff[s &+ 1])
                                        if oStart != oEnd, let outIDs {
                                            for k in oStart..<oEnd {
                                                let pid = Int(outIDs[k])
                                                if done[pid] { continue }
                                                if let onMatch {
                                                    let action = onMatch(pid, i &+ 1)
                                                    if action == 2 { return true }
                                                    if action == 1 {
                                                        done[pid] = true
                                                        remainingCount &-= 1
                                                        if remainingCount == 0 { return true }
                                                    }
                                                } else {
                                                    done[pid] = true
                                                    remainingCount &-= 1
                                                    if stopOnFirst || remainingCount == 0 { return true }
                                                }
                                            }
                                        }
                                    }
                                    return false
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
