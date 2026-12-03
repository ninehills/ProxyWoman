import CBodyCodec
import Foundation

/// Text comparisons of a condition row (everything but `regex`). A missing value is the empty
/// string; the caller decides that.
enum TextComparison {
    static func test(_ op: ConditionOperator, actual: String, expected: String, caseSensitive: Bool) -> Bool {
        switch op {
        case .isEmpty: return actual.isEmpty
        case .isNotEmpty: return !actual.isEmpty
        case .equals: return equals(actual, expected, caseSensitive: caseSensitive)
        case .notEquals: return !equals(actual, expected, caseSensitive: caseSensitive)
        case .contains: return contains(actual, expected, caseSensitive: caseSensitive)
        case .notContains: return !contains(actual, expected, caseSensitive: caseSensitive)
        case .startsWith: return startsWith(actual, expected, caseSensitive: caseSensitive)
        case .endsWith: return endsWith(actual, expected, caseSensitive: caseSensitive)
        default: return false
        }
    }

    @inline(__always)
    static func asciiLower(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte
    }

    @inline(__always)
    static func isASCII(_ string: String) -> Bool {
        withUTF8Bytes(string) { buf in
            for i in 0..<buf.count where buf[i] >= 0x80 { return false }
            return true
        }
    }

    @inline(__always)
    static func asciiLowercasedBytes(_ string: String) -> [UInt8] {
        withUTF8Bytes(string) { buf in
            var out = [UInt8](repeating: 0, count: buf.count)
            for i in 0..<buf.count {
                out[i] = asciiLower(buf[i])
            }
            return out
        }
    }

    @inline(__always)
    static func withUTF8Bytes<R>(_ string: String, _ body: (UnsafeBufferPointer<UInt8>) throws -> R) rethrows -> R {
        if let result = try string.utf8.withContiguousStorageIfAvailable(body) {
            return result
        }
        var copy = string
        return try copy.withUTF8(body)
    }

    private static func contains(_ actual: String, _ expected: String, caseSensitive: Bool) -> Bool {
        if expected.isEmpty { return true }
        if caseSensitive {
            return withUTF8Bytes(actual) { h in
                withUTF8Bytes(expected) { n in
                    guard n.count <= h.count else { return false }
                    return pw_simd_find(h.baseAddress, h.count, n.baseAddress, n.count, 0) >= 0
                }
            }
        }
        if isASCII(expected) {
            let lowered = asciiLowercasedBytes(expected)
            return withUTF8Bytes(actual) { h in
                guard lowered.count <= h.count else { return false }
                return lowered.withUnsafeBufferPointer { n in
                    pw_simd_find(h.baseAddress, h.count, n.baseAddress, n.count, 1) >= 0
                }
            }
        }
        // `lowercased()` does not depend on the locale.
        let lowActual = actual.lowercased()
        let lowExpected = expected.lowercased()
        return withUTF8Bytes(lowActual) { h in
            withUTF8Bytes(lowExpected) { n in
                guard n.count <= h.count else { return false }
                return pw_simd_find(h.baseAddress, h.count, n.baseAddress, n.count, 0) >= 0
            }
        }
    }

    private static func equals(_ actual: String, _ expected: String, caseSensitive: Bool) -> Bool {
        if caseSensitive {
            return withUTF8Bytes(actual) { left in
                withUTF8Bytes(expected) { right in
                    guard left.count == right.count else { return false }
                    if left.isEmpty { return true }
                    return memcmp(left.baseAddress!, right.baseAddress!, left.count) == 0
                }
            }
        }
        if isASCII(expected) && isASCII(actual) {
            return withUTF8Bytes(actual) { left in
                withUTF8Bytes(expected) { right in
                    guard left.count == right.count else { return false }
                    for i in 0..<left.count {
                        if asciiLower(left[i]) != asciiLower(right[i]) { return false }
                    }
                    return true
                }
            }
        }
        return actual.lowercased().utf8.elementsEqual(expected.lowercased().utf8)
    }

    private static func startsWith(_ actual: String, _ expected: String, caseSensitive: Bool) -> Bool {
        if expected.isEmpty { return true }
        if caseSensitive {
            return withUTF8Bytes(actual) { left in
                withUTF8Bytes(expected) { right in
                    guard right.count <= left.count else { return false }
                    return memcmp(left.baseAddress!, right.baseAddress!, right.count) == 0
                }
            }
        }
        if isASCII(expected) {
            let fastResult: Bool? = withUTF8Bytes(actual) { left in
                withUTF8Bytes(expected) { right in
                    guard right.count <= left.count else {
                        // A non-ASCII byte could expand when lowercased; only short-circuit if all ASCII.
                        for i in 0..<left.count where left[i] >= 0x80 { return nil }
                        return false
                    }
                    for i in 0..<right.count {
                        let b = left[i]
                        if b >= 0x80 { return nil }
                        if asciiLower(b) != asciiLower(right[i]) { return false }
                    }
                    return true
                }
            }
            if let fastResult { return fastResult }
        }
        return actual.lowercased().utf8.starts(with: expected.lowercased().utf8)
    }

    private static func endsWith(_ actual: String, _ expected: String, caseSensitive: Bool) -> Bool {
        if expected.isEmpty { return true }
        if caseSensitive {
            return withUTF8Bytes(actual) { left in
                withUTF8Bytes(expected) { right in
                    guard right.count <= left.count else { return false }
                    return memcmp(left.baseAddress! + (left.count - right.count), right.baseAddress!, right.count) == 0
                }
            }
        }
        if isASCII(expected) {
            let fastResult: Bool? = withUTF8Bytes(actual) { left in
                withUTF8Bytes(expected) { right in
                    guard right.count <= left.count else {
                        for i in 0..<left.count where left[i] >= 0x80 { return nil }
                        return false
                    }
                    let offset = left.count - right.count
                    for i in 0..<right.count {
                        let b = left[offset + i]
                        if b >= 0x80 { return nil }
                        if asciiLower(b) != asciiLower(right[i]) { return false }
                    }
                    return true
                }
            }
            if let fastResult { return fastResult }
        }
        let left = Array(actual.lowercased().utf8)
        let right = Array(expected.lowercased().utf8)
        guard right.count <= left.count else { return false }
        return left[(left.count - right.count)...].elementsEqual(right)
    }
}

enum NumberComparison {
    /// `nil` when `expected` cannot be read for this operator (or the operator is not numeric).
    static func test(_ op: ConditionOperator, actual: Int, expected: String) -> Bool? {
        if op == .inRange { return ConditionValues.numberRange(expected).map { $0.contains(actual) } }
        guard let number = ConditionValues.wholeNumber(expected) else { return nil }
        switch op {
        case .equals: return actual == number
        case .notEquals: return actual != number
        case .greaterThan: return actual > number
        case .greaterOrEqual: return actual >= number
        case .lessThan: return actual < number
        case .lessOrEqual: return actual <= number
        default: return nil
        }
    }
}

enum DateComparison {
    /// Days are local days in `timeZone`. `nil` when `expected` cannot be read for this operator.
    static func test(_ op: ConditionOperator, actual: Date, expected: String, timeZone: TimeZone) -> Bool? {
        if op == .inRange {
            guard let span = ConditionValues.dayRange(expected, timeZone: timeZone) else { return nil }
            return actual >= span.start && actual < span.end
        }
        guard let span = ConditionValues.day(expected, timeZone: timeZone) else { return nil }
        let inDay = actual >= span.start && actual < span.end
        switch op {
        case .equals: return inDay
        case .notEquals: return !inDay
        case .before: return actual < span.start
        case .after: return actual >= span.end
        case .beforeOrEqual: return actual < span.end
        case .afterOrEqual: return actual >= span.start
        default: return nil
        }
    }
}
