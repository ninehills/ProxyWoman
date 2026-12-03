import CBodyCodec
import Foundation

/// Immutable, `Sendable` wrapper around `CBodyCodec.PWTeddy` (2-byte NEON Slim Teddy, 8 buckets).
///
/// Owns both the contiguous immutable pattern byte arena and the heap-allocated `PWTeddy` table
/// so all internal C pointers remain valid for the matcher's lifetime. Supports 1...64 patterns
/// each of byte length >= 2, in case-sensitive or ASCII case-insensitive mode.
final class NeonTeddyMatcher: @unchecked Sendable {
    let patternCount: Int
    let caseInsensitive: Bool
    let maxPatternLength: Int
    let patternLengths: [Int]

    private let arena: UnsafeMutablePointer<UInt8>
    private let arenaBytes: Int
    private let teddyPtr: UnsafeMutablePointer<PWTeddy>

    init(patterns: [[UInt8]], caseInsensitive: Bool) {
        precondition(!patterns.isEmpty && patterns.count <= 64, "NeonTeddyMatcher requires 1...64 patterns")
        precondition(patterns.allSatisfy { $0.count >= 2 }, "NeonTeddyMatcher requires every pattern length >= 2")

        self.patternCount = patterns.count
        self.caseInsensitive = caseInsensitive
        self.patternLengths = patterns.map(\.count)
        self.maxPatternLength = patterns.reduce(0) { max($0, $1.count) }

        let totalBytes = max(1, patterns.reduce(0) { $0 + $1.count })
        let arena = UnsafeMutablePointer<UInt8>.allocate(capacity: totalBytes)
        self.arena = arena
        self.arenaBytes = totalBytes

        let teddyPtr = UnsafeMutablePointer<PWTeddy>.allocate(capacity: 1)
        teddyPtr.initialize(to: PWTeddy())
        self.teddyPtr = teddyPtr

        teddyPtr.pointee.case_insensitive = caseInsensitive ? 1 : 0
        teddyPtr.pointee.pattern_count = UInt32(patterns.count)

        var bucketLists = [[UInt32]](repeating: [], count: 8)
        var lo0 = [UInt8](repeating: 0, count: 16)
        var hi0 = [UInt8](repeating: 0, count: 16)
        var lo1 = [UInt8](repeating: 0, count: 16)
        var hi1 = [UInt8](repeating: 0, count: 16)

        var arenaOffset = 0
        withUnsafeMutableBytes(of: &teddyPtr.pointee.patterns) { patRaw in
            withUnsafeMutableBytes(of: &teddyPtr.pointee.pattern_lens) { lenRaw in
                let patPtrs = patRaw.bindMemory(to: UnsafePointer<UInt8>?.self)
                let patLens = lenRaw.bindMemory(to: Int.self)
                for (pid, pattern) in patterns.enumerated() {
                    let dst = arena + arenaOffset
                    if caseInsensitive {
                        for i in 0..<pattern.count {
                            dst[i] = TextComparison.asciiLower(pattern[i])
                        }
                    } else {
                        pattern.withUnsafeBufferPointer { src in
                            if let base = src.baseAddress {
                                dst.update(from: base, count: pattern.count)
                            }
                        }
                    }
                    patPtrs[pid] = UnsafePointer(dst)
                    patLens[pid] = pattern.count
                    arenaOffset += pattern.count

                    let bucket = pid & 7
                    bucketLists[bucket].append(UInt32(pid))
                    let bit = UInt8(1 << bucket)
                    let b0 = dst[0]
                    let b1 = dst[1]
                    lo0[Int(b0 & 0x0F)] |= bit
                    hi0[Int(b0 >> 4)] |= bit
                    lo1[Int(b1 & 0x0F)] |= bit
                    hi1[Int(b1 >> 4)] |= bit
                }
            }
        }

        withUnsafeMutableBytes(of: &teddyPtr.pointee.lo0) { dst in
            lo0.withUnsafeBytes { dst.copyMemory(from: $0) }
        }
        withUnsafeMutableBytes(of: &teddyPtr.pointee.hi0) { dst in
            hi0.withUnsafeBytes { dst.copyMemory(from: $0) }
        }
        withUnsafeMutableBytes(of: &teddyPtr.pointee.lo1) { dst in
            lo1.withUnsafeBytes { dst.copyMemory(from: $0) }
        }
        withUnsafeMutableBytes(of: &teddyPtr.pointee.hi1) { dst in
            hi1.withUnsafeBytes { dst.copyMemory(from: $0) }
        }

        withUnsafeMutableBytes(of: &teddyPtr.pointee.bucket_offsets) { offRaw in
            withUnsafeMutableBytes(of: &teddyPtr.pointee.bucket_pattern_ids) { idRaw in
                let offsets = offRaw.bindMemory(to: UInt32.self)
                let ids = idRaw.bindMemory(to: UInt32.self)
                var cursor: UInt32 = 0
                for b in 0..<8 {
                    offsets[b] = cursor
                    for pid in bucketLists[b] {
                        ids[Int(cursor)] = pid
                        cursor += 1
                    }
                }
                offsets[8] = cursor
            }
        }
    }

    deinit {
        teddyPtr.deinitialize(count: 1)
        teddyPtr.deallocate()
        arena.deallocate()
    }

    /// Scans `bytes` updating `doneMask` in place (fastest path, no callback overhead).
    func scan(
        _ bytes: UnsafeBufferPointer<UInt8>,
        doneMask: inout UInt64,
        stopOnFirst: Bool = false
    ) {
        guard let base = bytes.baseAddress, bytes.count >= 2 else { return }
        pw_teddy_scan(teddyPtr, base, bytes.count, &doneMask, stopOnFirst ? 1 : 0, nil, nil)
    }

    /// Scans `bytes` invoking `onMatch(patternID, position)` on each match of an undone pattern.
    /// Callback return values:
    /// - `0`: continue scanning
    /// - `1`: mark `patternID` done (skip future hits)
    /// - `2`: abort entire scan immediately
    func scan(
        _ bytes: UnsafeBufferPointer<UInt8>,
        doneMask: inout UInt64,
        stopOnFirst: Bool = false,
        onMatch: (_ patternID: Int, _ position: Int) -> Int32
    ) {
        guard let base = bytes.baseAddress, bytes.count >= 2 else { return }
        withoutActuallyEscaping(onMatch) { escapingCallback in
            var context = CallbackContext(callback: escapingCallback)
            withUnsafeMutablePointer(to: &context) { ctxPtr in
                pw_teddy_scan(
                    teddyPtr,
                    base,
                    bytes.count,
                    &doneMask,
                    stopOnFirst ? 1 : 0,
                    teddyCallbackTrampoline,
                    ctxPtr
                )
            }
        }
    }
}

private struct CallbackContext {
    var callback: (_ patternID: Int, _ position: Int) -> Int32
}

private func teddyCallbackTrampoline(
    _ patternID: UInt32,
    _ pos: Int,
    _ ctx: UnsafeMutableRawPointer?
) -> Int32 {
    guard let ctx else { return 0 }
    let typed = ctx.assumingMemoryBound(to: CallbackContext.self)
    return typed.pointee.callback(Int(patternID), pos)
}
