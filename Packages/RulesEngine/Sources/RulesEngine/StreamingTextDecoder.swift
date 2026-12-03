import Foundation

/// Incremental, strict streaming charset decoder emitting valid UTF-8 byte slices.
///
/// Supports every `BodyTextCodec` charset (`utf-8`, `us-ascii`, `iso-8859-1`, `utf-16`, `utf-16le`,
/// `utf-16be`) plus read-only condition charsets (`gbk`, `gb2312`, `gb18030`, `x-gbk`).
/// - UTF-8 and US-ASCII take a zero-copy fast path with incremental validation.
/// - Other charsets transcode into a reusable 64 KiB UTF-8 buffer, carrying partial multi-byte
///   sequences across chunk boundaries.
/// - UTF-16 preserves any leading BOM as U+FEFF, matching `BodyTextCodec.decode`.
final class StreamingTextDecoder {
    enum Charset: Sendable, Equatable {
        case utf8
        case ascii
        case isoLatin1
        case utf16Auto
        case utf16LE
        case utf16BE
        case gb18030

        var isReadOnly: Bool { self == .gb18030 }
        var isZeroCopyUTF8OrASCII: Bool { self == .utf8 || self == .ascii }
    }

    let charset: Charset
    var isReadOnlyCharset: Bool { charset.isReadOnly }

    private static let transcodeBufferCapacity = 64 * 1024

    // UTF-8 incremental carry (0...3 bytes of an incomplete scalar).
    private var utf8Carry: (UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0)
    private var utf8CarryCount = 0

    // UTF-16 state.
    private var utf16LittleEndian: Bool?
    private var utf16PendingByte: UInt8?
    private var utf16PendingHighSurrogate: UInt16?

    // GB18030 incremental carry (0...3 bytes of an incomplete multi-byte character).
    private var gbCarry: [UInt8] = []

    // Reusable UTF-8 output buffer for transcoding charsets.
    private var outBuf: [UInt8] = []

    private static let gb18030Encoding: String.Encoding = {
        let cf = CFStringEncodings.GB_18030_2000.rawValue
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(cf)))
    }()

    static func parseCharset(contentType: String?) -> Charset? {
        guard let contentType else { return .utf8 }
        let parameters = contentType.split(separator: ";", omittingEmptySubsequences: false).dropFirst()
        for parameter in parameters {
            let pair = parameter.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2,
                pair[0].trimmingCharacters(in: .whitespaces).lowercased() == "charset"
            else {
                continue
            }
            let name = pair[1]
                .trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                .trimmingCharacters(in: .whitespaces)
                .lowercased()
            switch name {
            case "utf-8", "utf8": return .utf8
            case "us-ascii", "ascii": return .ascii
            case "iso-8859-1", "iso8859-1", "iso_8859-1", "latin1": return .isoLatin1
            case "utf-16": return .utf16Auto
            case "utf-16le": return .utf16LE
            case "utf-16be": return .utf16BE
            case "gbk", "gb2312", "gb18030", "x-gbk": return .gb18030
            default: return nil
            }
        }
        return .utf8
    }

    init(contentType: String?) throws {
        guard let parsed = Self.parseCharset(contentType: contentType) else {
            throw BodyTextCodec.Failure.unsupportedCharset
        }
        self.charset = parsed
        switch parsed {
        case .utf16LE:
            self.utf16LittleEndian = true
        case .utf16BE:
            self.utf16LittleEndian = false
        case .utf16Auto:
            self.utf16LittleEndian = nil
        case .isoLatin1, .gb18030, .utf8, .ascii:
            break
        }
        if !parsed.isZeroCopyUTF8OrASCII {
            self.outBuf.reserveCapacity(Self.transcodeBufferCapacity)
        }
    }

    /// Feeds decoded (decompressed) bytes and emits valid UTF-8 chunks to `sink`.
    /// Returns `true` if `sink` requested early stop.
    @discardableResult
    func feed(
        _ bytes: UnsafeBufferPointer<UInt8>,
        sink: (UnsafeBufferPointer<UInt8>) throws -> Bool
    ) throws -> Bool {
        guard !bytes.isEmpty else { return false }
        switch charset {
        case .utf8:
            return try feedUTF8(bytes, sink: sink)
        case .ascii:
            return try feedASCII(bytes, sink: sink)
        case .isoLatin1:
            return try feedISOLatin1(bytes, sink: sink)
        case .utf16Auto, .utf16LE, .utf16BE:
            return try feedUTF16(bytes, sink: sink)
        case .gb18030:
            return try feedGB18030(bytes, sink: sink)
        }
    }

    /// Validates that no truncated multi-byte sequence or lone surrogate remains at EOF.
    func finish(sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws {
        switch charset {
        case .utf8:
            guard utf8CarryCount == 0 else { throw BodyTextCodec.Failure.invalidBytes }
        case .ascii:
            break
        case .isoLatin1:
            _ = try flushOutBuf(sink: sink)
        case .utf16Auto, .utf16LE, .utf16BE:
            guard utf16PendingByte == nil, utf16PendingHighSurrogate == nil else {
                throw BodyTextCodec.Failure.invalidBytes
            }
            _ = try flushOutBuf(sink: sink)
        case .gb18030:
            if !gbCarry.isEmpty {
                // Any leftover bytes at EOF must form valid complete character(s); partial sequences fail.
                let leftover = gbCarry
                gbCarry.removeAll(keepingCapacity: true)
                _ = try emitGB18030Chunk(leftover, sink: sink)
            }
        }
    }

    // MARK: - ASCII (zero-copy fast path)

    private func feedASCII(
        _ bytes: UnsafeBufferPointer<UInt8>,
        sink: (UnsafeBufferPointer<UInt8>) throws -> Bool
    ) throws -> Bool {
        guard let base = bytes.baseAddress else { return false }
        let count = bytes.count
        var i = 0
        let raw = UnsafeRawPointer(base)
        while i + 8 <= count {
            let word = raw.loadUnaligned(fromByteOffset: i, as: UInt64.self)
            if (word & 0x8080_8080_8080_8080) != 0 {
                throw BodyTextCodec.Failure.invalidBytes
            }
            i += 8
        }
        while i < count {
            if base[i] >= 0x80 { throw BodyTextCodec.Failure.invalidBytes }
            i += 1
        }
        return try sink(bytes)
    }

    // MARK: - UTF-8 (zero-copy fast path with incremental RFC 3629 validation)

    private func feedUTF8(
        _ bytes: UnsafeBufferPointer<UInt8>,
        sink: (UnsafeBufferPointer<UInt8>) throws -> Bool
    ) throws -> Bool {
        guard let base = bytes.baseAddress else { return false }
        let count = bytes.count
        var offset = 0

        // 1. Complete any carried multi-byte scalar from previous chunk.
        if utf8CarryCount > 0 {
            let expected = utf8ExpectedLength(utf8Carry.0)
            while utf8CarryCount < expected && offset < count {
                let b = base[offset]
                try validateUTF8Continuation(lead: utf8Carry.0, position: utf8CarryCount, byte: b)
                setUTF8Carry(utf8CarryCount, b)
                utf8CarryCount += 1
                offset += 1
            }
            if utf8CarryCount < expected {
                return false
            }
            let emitted: [UInt8]
            switch expected {
            case 2: emitted = [utf8Carry.0, utf8Carry.1]
            case 3: emitted = [utf8Carry.0, utf8Carry.1, utf8Carry.2]
            case 4: emitted = [utf8Carry.0, utf8Carry.1, utf8Carry.2, utf8Carry.3]
            default: throw BodyTextCodec.Failure.invalidBytes
            }
            utf8CarryCount = 0
            let stopped = try emitted.withUnsafeBufferPointer { try sink($0) }
            if stopped { return true }
        }

        guard offset < count else { return false }

        // 2. Validate remaining slice in place, carrying at most 3 trailing bytes if incomplete.
        var i = offset
        let raw = UnsafeRawPointer(base)
        while i < count {
            // Fast 8-byte ASCII stride.
            while i + 8 <= count {
                let word = raw.loadUnaligned(fromByteOffset: i, as: UInt64.self)
                if (word & 0x8080_8080_8080_8080) != 0 { break }
                i += 8
            }
            if i >= count { break }

            let b0 = base[i]
            if b0 < 0x80 {
                i += 1
                continue
            }
            let seqLen = utf8ExpectedLength(b0)
            guard seqLen >= 2 else { throw BodyTextCodec.Failure.invalidBytes }

            let remaining = count - i
            if remaining < seqLen {
                // Validate whatever prefix bytes are present before carrying.
                for pos in 1..<remaining {
                    try validateUTF8Continuation(lead: b0, position: pos, byte: base[i + pos])
                }
                // Emit valid zero-copy slice before `i`.
                if i > offset {
                    let validSlice = UnsafeBufferPointer(start: base + offset, count: i - offset)
                    if try sink(validSlice) { return true }
                }
                for pos in 0..<remaining {
                    setUTF8Carry(pos, base[i + pos])
                }
                utf8CarryCount = remaining
                return false
            }

            // Full multi-byte scalar inside this chunk.
            try validateUTF8Continuation(lead: b0, position: 1, byte: base[i + 1])
            if seqLen >= 3 {
                guard (base[i + 2] & 0xC0) == 0x80 else { throw BodyTextCodec.Failure.invalidBytes }
            }
            if seqLen == 4 {
                guard (base[i + 3] & 0xC0) == 0x80 else { throw BodyTextCodec.Failure.invalidBytes }
            }
            i += seqLen
        }

        let validSlice = UnsafeBufferPointer(start: base + offset, count: count - offset)
        return try sink(validSlice)
    }

    @inline(__always)
    private func utf8ExpectedLength(_ b0: UInt8) -> Int {
        if b0 < 0x80 { return 1 }
        if b0 >= 0xC2 && b0 <= 0xDF { return 2 }
        if b0 >= 0xE0 && b0 <= 0xEF { return 3 }
        if b0 >= 0xF0 && b0 <= 0xF4 { return 4 }
        return 0
    }

    @inline(__always)
    private func validateUTF8Continuation(lead: UInt8, position: Int, byte: UInt8) throws {
        if position == 1 {
            switch lead {
            case 0xE0:
                guard byte >= 0xA0 && byte <= 0xBF else { throw BodyTextCodec.Failure.invalidBytes }
            case 0xED:
                guard byte >= 0x80 && byte <= 0x9F else { throw BodyTextCodec.Failure.invalidBytes }
            case 0xF0:
                guard byte >= 0x90 && byte <= 0xBF else { throw BodyTextCodec.Failure.invalidBytes }
            case 0xF4:
                guard byte >= 0x80 && byte <= 0x8F else { throw BodyTextCodec.Failure.invalidBytes }
            default:
                guard (byte & 0xC0) == 0x80 else { throw BodyTextCodec.Failure.invalidBytes }
            }
        } else {
            guard (byte & 0xC0) == 0x80 else { throw BodyTextCodec.Failure.invalidBytes }
        }
    }

    @inline(__always)
    private func setUTF8Carry(_ index: Int, _ byte: UInt8) {
        switch index {
        case 0: utf8Carry.0 = byte
        case 1: utf8Carry.1 = byte
        case 2: utf8Carry.2 = byte
        default: utf8Carry.3 = byte
        }
    }

    // MARK: - ISO-8859-1

    private func feedISOLatin1(
        _ bytes: UnsafeBufferPointer<UInt8>,
        sink: (UnsafeBufferPointer<UInt8>) throws -> Bool
    ) throws -> Bool {
        guard let base = bytes.baseAddress else { return false }
        for i in 0..<bytes.count {
            let b = base[i]
            if b < 0x80 {
                outBuf.append(b)
            } else {
                outBuf.append(0xC0 | (b >> 6))
                outBuf.append(0x80 | (b & 0x3F))
            }
            if outBuf.count >= Self.transcodeBufferCapacity - 4 {
                if try flushOutBuf(sink: sink) { return true }
            }
        }
        return try flushOutBuf(sink: sink)
    }

    // MARK: - UTF-16 (LE / BE / BOM auto-detect, BOM preserved as U+FEFF)

    private func feedUTF16(
        _ bytes: UnsafeBufferPointer<UInt8>,
        sink: (UnsafeBufferPointer<UInt8>) throws -> Bool
    ) throws -> Bool {
        guard let base = bytes.baseAddress else { return false }
        var i = 0
        let count = bytes.count

        if let pending = utf16PendingByte {
            let b1 = base[0]
            utf16PendingByte = nil
            i = 1
            try consumeUTF16Pair(pending, b1)
            if outBuf.count >= Self.transcodeBufferCapacity - 8 {
                if try flushOutBuf(sink: sink) { return true }
            }
        }

        while i + 1 < count {
            try consumeUTF16Pair(base[i], base[i + 1])
            i += 2
            if outBuf.count >= Self.transcodeBufferCapacity - 8 {
                if try flushOutBuf(sink: sink) { return true }
            }
        }

        if i < count {
            utf16PendingByte = base[i]
        }

        return try flushOutBuf(sink: sink)
    }

    @inline(__always)
    private func consumeUTF16Pair(_ b0: UInt8, _ b1: UInt8) throws {
        let littleEndian: Bool
        if let resolved = utf16LittleEndian {
            littleEndian = resolved
        } else {
            littleEndian = (b0 == 0xFF && b1 == 0xFE)
            utf16LittleEndian = littleEndian
        }
        let unit: UInt16 = littleEndian
            ? (UInt16(b0) | (UInt16(b1) << 8))
            : ((UInt16(b0) << 8) | UInt16(b1))

        if let high = utf16PendingHighSurrogate {
            guard unit >= 0xDC00 && unit <= 0xDFFF else {
                throw BodyTextCodec.Failure.invalidBytes
            }
            utf16PendingHighSurrogate = nil
            let scalar: UInt32 = 0x10000 + ((UInt32(high - 0xD800) << 10) | UInt32(unit - 0xDC00))
            appendScalarUTF8(scalar)
        } else if unit >= 0xD800 && unit <= 0xDBFF {
            utf16PendingHighSurrogate = unit
        } else if unit >= 0xDC00 && unit <= 0xDFFF {
            throw BodyTextCodec.Failure.invalidBytes
        } else {
            appendScalarUTF8(UInt32(unit))
        }
    }

    @inline(__always)
    private func appendScalarUTF8(_ v: UInt32) {
        if v < 0x80 {
            outBuf.append(UInt8(v))
        } else if v < 0x800 {
            outBuf.append(UInt8(0xC0 | (v >> 6)))
            outBuf.append(UInt8(0x80 | (v & 0x3F)))
        } else if v < 0x10000 {
            outBuf.append(UInt8(0xE0 | (v >> 12)))
            outBuf.append(UInt8(0x80 | ((v >> 6) & 0x3F)))
            outBuf.append(UInt8(0x80 | (v & 0x3F)))
        } else {
            outBuf.append(UInt8(0xF0 | (v >> 18)))
            outBuf.append(UInt8(0x80 | ((v >> 12) & 0x3F)))
            outBuf.append(UInt8(0x80 | ((v >> 6) & 0x3F)))
            outBuf.append(UInt8(0x80 | (v & 0x3F)))
        }
    }

    // MARK: - GBK / GB2312 / GB18030

    private func feedGB18030(
        _ bytes: UnsafeBufferPointer<UInt8>,
        sink: (UnsafeBufferPointer<UInt8>) throws -> Bool
    ) throws -> Bool {
        guard let base = bytes.baseAddress else { return false }
        var offset = 0
        let count = bytes.count

        // Complete any partial GB18030 character carried from the previous chunk.
        if !gbCarry.isEmpty {
            while offset < count {
                gbCarry.append(base[offset])
                offset += 1
                let completeLen = gb18030CompletePrefixLength(gbCarry)
                if completeLen == gbCarry.count {
                    let piece = gbCarry
                    gbCarry.removeAll(keepingCapacity: true)
                    if try emitGB18030Chunk(piece, sink: sink) { return true }
                    break
                } else if gbCarry.count >= 4 {
                    // Invalid 4-byte sequence; let CFString reject it immediately.
                    let piece = gbCarry
                    gbCarry.removeAll(keepingCapacity: true)
                    if try emitGB18030Chunk(piece, sink: sink) { return true }
                    break
                }
            }
            if !gbCarry.isEmpty {
                return false
            }
        }

        // Process remaining bytes in bounded 64 KiB slices aligned to GB18030 character boundaries.
        while offset < count {
            let sliceEnd = min(count, offset + Self.transcodeBufferCapacity)
            let slice = UnsafeBufferPointer(start: base + offset, count: sliceEnd - offset)
            let completeLen = gb18030CompletePrefixLength(slice)
            if completeLen > 0 {
                let completeData = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base + offset), count: completeLen, deallocator: .none)
                if try emitGB18030Data(completeData, sink: sink) { return true }
            }
            let trailingCount = slice.count - completeLen
            offset += completeLen
            if trailingCount > 0 {
                if sliceEnd == count {
                    // At end of this input chunk: carry the trailing 1...3 bytes to the next chunk.
                    for j in 0..<trailingCount {
                        gbCarry.append(base[offset + j])
                    }
                    break
                } else {
                    // Internal 64 KiB boundary inside a large chunk: pull the remaining 1...3 bytes into the next slice.
                    // Ensure forward progress if completeLen == 0 (invalid byte sequence at slice start).
                    if completeLen == 0 {
                        let invalidSlice = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base + offset), count: min(4, count - offset), deallocator: .none)
                        _ = try emitGB18030Data(invalidSlice, sink: sink)
                        offset += min(4, count - offset)
                    }
                }
            }
        }
        return false
    }

    /// Walks GB18030 byte structure and returns the byte offset of the end of the last complete
    /// character (leaving 0...3 bytes of a trailing partial 2-byte or 4-byte character).
    private func gb18030CompletePrefixLength<C: RandomAccessCollection>(_ bytes: C) -> Int where C.Element == UInt8, C.Index == Int {
        var state = 0
        var lastComplete = 0
        let count = bytes.count
        var i = 0
        while i < count {
            let b = bytes[i]
            switch state {
            case 0:
                if b >= 0x81 && b <= 0xFE {
                    state = 1
                } else {
                    // ASCII (0x00...0x7F) or single-byte extension/invalid byte (0x80, 0xFF).
                    lastComplete = i + 1
                }
            case 1:
                if (b >= 0x40 && b <= 0x7E) || (b >= 0x80 && b <= 0xFE) {
                    // Complete 2-byte character.
                    state = 0
                    lastComplete = i + 1
                } else if b >= 0x30 && b <= 0x39 {
                    // 4-byte GB18030 sequence.
                    state = 2
                } else {
                    // Invalid sequence; mark complete so CFString rejects it immediately.
                    state = 0
                    lastComplete = i + 1
                }
            case 2:
                if b >= 0x81 && b <= 0xFE {
                    state = 3
                } else {
                    state = 0
                    lastComplete = i + 1
                }
            default: // state 3
                state = 0
                lastComplete = i + 1
            }
            i += 1
        }
        return lastComplete
    }

    private func emitGB18030Chunk(_ bytes: [UInt8], sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws -> Bool {
        try emitGB18030Data(Data(bytes), sink: sink)
    }

    private func emitGB18030Data(_ data: Data, sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws -> Bool {
        guard let decoded = String(data: data, encoding: Self.gb18030Encoding) else {
            throw BodyTextCodec.Failure.invalidBytes
        }
        return try TextComparison.withUTF8Bytes(decoded) { utf8 in
            guard !utf8.isEmpty else { return false }
            return try sink(utf8)
        }
    }

    // MARK: - Helpers

    private func flushOutBuf(sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws -> Bool {
        guard !outBuf.isEmpty else { return false }
        let stopped = try outBuf.withUnsafeBufferPointer { try sink($0) }
        outBuf.removeAll(keepingCapacity: true)
        return stopped
    }
}
