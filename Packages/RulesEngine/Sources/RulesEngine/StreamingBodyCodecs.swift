import CBodyCodec
import Compression
import FlowStore
import Foundation

public enum BodyContentCodec {
    public enum Failure: Error, Sendable, Equatable { case unsupported(String), corrupt, tooLarge }
    static let defaultMaxLayers = 3

    public static func decode(_ data: Data, contentEncoding: String?, maxOutputBytes: Int) throws -> Data {
        let codings = realCodings(contentEncoding)
        for coding in codings where !["gzip", "deflate", "br"].contains(coding) { throw Failure.unsupported(coding) }
        guard codings.count <= defaultMaxLayers else { throw Failure.corrupt }
        guard !codings.isEmpty, !data.isEmpty else { return data }
        let dec = try StreamingBodyDecompressor(contentEncoding: contentEncoding, maxOutputBytes: maxOutputBytes, maxLayers: defaultMaxLayers)
        var out = Data()
        out.reserveCapacity(min(data.count * 2, max(0, maxOutputBytes)))
        let append: (UnsafeBufferPointer<UInt8>) -> Bool = { chunk in
            if let base = chunk.baseAddress, !chunk.isEmpty { out.append(base, count: chunk.count) }
            return false
        }
        try data.withUnsafeBytes { _ = try dec.feed($0.bindMemory(to: UInt8.self), sink: append) }
        try dec.finish(sink: append)
        return out
    }

    public static func hasRealEncoding(_ contentEncoding: String?) -> Bool { !realCodings(contentEncoding).isEmpty }

    static func realCodings(_ contentEncoding: String?) -> [String] {
        (contentEncoding ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty && $0 != "identity" }.map { $0 == "x-gzip" ? "gzip" : $0 }
    }
}

public final class StreamingBodyDecompressor {
    public let maxOutputBytes: Int
    public private(set) var totalOutputBytes = 0
    public private(set) var earlyStopped = false
    private let stages: [DecompressionStage]

    public init(contentEncoding: String?, maxOutputBytes: Int, maxLayers: Int = 3) throws {
        let cap = max(0, maxOutputBytes)
        self.maxOutputBytes = cap
        let codings = BodyContentCodec.realCodings(contentEncoding)
        for coding in codings where !["gzip", "deflate", "br"].contains(coding) { throw BodyContentCodec.Failure.unsupported(coding) }
        guard codings.count <= max(0, maxLayers) else { throw BodyContentCodec.Failure.corrupt }
        self.stages = try codings.reversed().map { coding in
            switch coding {
            case "gzip": try ZlibStage(isDeflate: false, maxOutputBytes: cap)
            case "deflate": try ZlibStage(isDeflate: true, maxOutputBytes: cap)
            case "br": try BrotliStage(maxOutputBytes: cap)
            default: throw BodyContentCodec.Failure.unsupported(coding)
            }
        }
    }

    @discardableResult
    public func feed(_ bytes: UnsafeBufferPointer<UInt8>, sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws -> Bool {
        if earlyStopped { return true }
        guard !bytes.isEmpty else { return false }
        if stages.isEmpty {
            guard totalOutputBytes + bytes.count <= maxOutputBytes else { throw BodyContentCodec.Failure.tooLarge }
            totalOutputBytes += bytes.count
            if try sink(bytes) { earlyStopped = true }
            return earlyStopped
        }
        if try feedStage(0, bytes: bytes, finalSink: {
            self.totalOutputBytes += $0.count
            return try sink($0)
        }) { earlyStopped = true }
        return earlyStopped
    }

    public func finish(sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws {
        guard !earlyStopped, !stages.isEmpty else { return }
        for idx in stages.indices {
            let stopped = try stages[idx].finish { out in
                if idx + 1 < self.stages.count {
                    return try self.feedStage(idx + 1, bytes: out) {
                        self.totalOutputBytes += $0.count
                        return try sink($0)
                    }
                }
                self.totalOutputBytes += out.count
                return try sink(out)
            }
            if stopped {
                earlyStopped = true
                return
            }
        }
    }

    private func feedStage(_ index: Int, bytes: UnsafeBufferPointer<UInt8>, finalSink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws -> Bool {
        index + 1 == stages.count
            ? try stages[index].feed(bytes, sink: finalSink)
            : try stages[index].feed(bytes) { try self.feedStage(index + 1, bytes: $0, finalSink: finalSink) }
    }
}

private class DecompressionStage {
    static let chunkBytes = 64 * 1024
    let maxOutputBytes: Int
    let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: DecompressionStage.chunkBytes)
    var totalIn = 0, totalOut = 0, finished = false

    init(maxOutputBytes: Int) throws { self.maxOutputBytes = maxOutputBytes }
    deinit { outBuf.deallocate() }

    func emit(_ produced: Int, sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws -> Bool {
        guard produced > 0 else { return false }
        guard totalOut + produced <= maxOutputBytes else { throw BodyContentCodec.Failure.tooLarge }
        totalOut += produced
        return try sink(UnsafeBufferPointer(start: outBuf, count: produced))
    }

    func feed(_ bytes: UnsafeBufferPointer<UInt8>, sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws -> Bool { false }
    func finish(sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws -> Bool { false }
}

private final class ZlibStage: DecompressionStage {
    private let isDeflate: Bool
    private var stream: OpaquePointer?, header: [UInt8] = [], headerDecided: Bool, zlibWrapped = false, adler: UInt32 = 1, trailer: [UInt8] = []

    init(isDeflate: Bool, maxOutputBytes: Int) throws {
        (self.isDeflate, self.headerDecided) = (isDeflate, !isDeflate)
        try super.init(maxOutputBytes: maxOutputBytes)
        if !isDeflate {
            var status: Int32 = 0
            guard let s = pw_zlib_create(0, &status), status == Z_OK else { throw BodyContentCodec.Failure.corrupt }
            stream = s
        }
    }

    deinit { if let stream { pw_zlib_destroy(stream) } }

    override func feed(_ bytes: UnsafeBufferPointer<UInt8>, sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws -> Bool {
        guard !bytes.isEmpty, let base = bytes.baseAddress else { return false }
        totalIn += bytes.count
        var offset = 0
        if !headerDecided {
            while header.count < 2 && offset < bytes.count {
                header.append(base[offset])
                offset += 1
            }
            if header.count < 2 { return false }
            headerDecided = true
            let b0 = Int(header[0]), b1 = Int(header[1])
            zlibWrapped = (b0 & 0x0f == 8) && (((b0 << 8) | b1) % 31 == 0)
            var status: Int32 = 0
            guard let s = pw_zlib_create(2, &status), status == Z_OK else { throw BodyContentCodec.Failure.corrupt }
            stream = s
            if !zlibWrapped, try header.withUnsafeBufferPointer({ try inflate($0.baseAddress, count: 2, finishing: false, sink: sink) }) { return true }
        }
        return offset < bytes.count ? try inflate(base + offset, count: bytes.count - offset, finishing: false, sink: sink) : false
    }

    override func finish(sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws -> Bool {
        guard totalIn > 0 else { return false }
        guard headerDecided, stream != nil else { throw BodyContentCodec.Failure.corrupt }
        if !finished, try inflate(nil, count: 0, finishing: true, sink: sink) { return true }
        if isDeflate && zlibWrapped {
            if trailer.isEmpty { return false }
            guard trailer.count == 4, trailer.reduce(UInt32(0), { ($0 << 8) | UInt32($1) }) == adler else { throw BodyContentCodec.Failure.corrupt }
        } else if !trailer.isEmpty { throw BodyContentCodec.Failure.corrupt }
        return false
    }

    private func appendTrailer(_ ptr: UnsafePointer<UInt8>, count: Int) throws {
        guard isDeflate, zlibWrapped, trailer.count + count <= 4 else { throw BodyContentCodec.Failure.corrupt }
        trailer.append(contentsOf: UnsafeBufferPointer(start: ptr, count: count))
    }

    private func inflate(_ base: UnsafePointer<UInt8>?, count: Int, finishing: Bool, sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws -> Bool {
        if finished {
            if let base, count > 0 { try appendTrailer(base, count: count) }
            return false
        }
        guard let stream else { throw BodyContentCodec.Failure.corrupt }
        var offset = 0
        while true {
            var consumed = 0, produced = 0
            let rc = pw_zlib_inflate(stream, (base != nil && offset < count) ? base! + offset : nil, count - offset, &consumed, outBuf, Self.chunkBytes, &produced)
            offset += consumed
            if produced > 0 {
                if zlibWrapped { adler = pw_zlib_adler32(adler, outBuf, produced) }
                if try emit(produced, sink: sink) { return true }
            }
            if rc == Z_STREAM_END {
                finished = true
                if let base, offset < count { try appendTrailer(base + offset, count: count - offset) }
                return false
            }
            if rc == Z_OK {
                if offset < count || produced == Self.chunkBytes { continue }
                if finishing { throw BodyContentCodec.Failure.corrupt }
                return false
            }
            if !finishing && rc == Z_BUF_ERROR && !(offset < count && consumed == 0 && produced == 0) { return false }
            throw BodyContentCodec.Failure.corrupt
        }
    }
}

private final class BrotliStage: DecompressionStage {
    private let streamPtr = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)

    override init(maxOutputBytes: Int) throws {
        try super.init(maxOutputBytes: maxOutputBytes)
        streamPtr.initialize(to: compression_stream(dst_ptr: outBuf, dst_size: 0, src_ptr: UnsafePointer(outBuf), src_size: 0, state: nil))
        guard compression_stream_init(streamPtr, COMPRESSION_STREAM_DECODE, COMPRESSION_BROTLI) == COMPRESSION_STATUS_OK else {
            streamPtr.deallocate()
            throw BodyContentCodec.Failure.corrupt
        }
    }

    deinit {
        compression_stream_destroy(streamPtr)
        streamPtr.deallocate()
    }

    override func feed(_ bytes: UnsafeBufferPointer<UInt8>, sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws -> Bool {
        guard !bytes.isEmpty, let base = bytes.baseAddress else { return false }
        totalIn += bytes.count
        if finished { throw BodyContentCodec.Failure.corrupt }
        return try process(src: base, count: bytes.count, finalize: false, sink: sink)
    }

    override func finish(sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws -> Bool {
        guard totalIn > 0, !finished else { return false }
        return try process(src: UnsafePointer(outBuf), count: 0, finalize: true, sink: sink)
    }

    private func process(src: UnsafePointer<UInt8>, count: Int, finalize: Bool, sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws -> Bool {
        (streamPtr.pointee.src_ptr, streamPtr.pointee.src_size) = (src, count)
        let flags: Int32 = finalize ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
        while true {
            (streamPtr.pointee.dst_ptr, streamPtr.pointee.dst_size) = (outBuf, Self.chunkBytes)
            let before = streamPtr.pointee.src_size, status = compression_stream_process(streamPtr, flags)
            let produced = Self.chunkBytes - streamPtr.pointee.dst_size
            if try emit(produced, sink: sink) { return true }
            if status == COMPRESSION_STATUS_END {
                finished = true
                guard finalize || streamPtr.pointee.src_size == 0 else { throw BodyContentCodec.Failure.corrupt }
                return false
            }
            guard status == COMPRESSION_STATUS_OK else { throw BodyContentCodec.Failure.corrupt }
            if produced == 0 && (finalize || streamPtr.pointee.src_size == before) {
                if !finalize && before == 0 { return false }
                throw BodyContentCodec.Failure.corrupt
            }
        }
    }
}

public enum BodyTextCodec {
    public enum Failure: Error, Sendable, Equatable { case unsupportedCharset, invalidBytes, unencodable }

    private static let textTypes: Set<String> = [
        "application/json", "application/xml", "application/javascript", "application/x-javascript",
        "application/ecmascript", "application/x-www-form-urlencoded", "application/graphql", "image/svg+xml",
    ]
    static let textStreamingTypes: Set<String> = [
        "text/event-stream", "application/x-ndjson", "application/stream+json", "application/ndjson", "application/jsonl",
    ]

    public static func isTextLike(contentType: String?, allowStreaming: Bool = false) -> Bool {
        guard let type = mediaType(contentType), !type.isEmpty else { return false }
        if type == "multipart/x-mixed-replace" || type.hasPrefix("application/grpc") { return false }
        if textStreamingTypes.contains(type) { return allowStreaming }
        return type.hasPrefix("text/") || textTypes.contains(type) || (type.hasPrefix("application/") && (type.hasSuffix("+json") || type.hasSuffix("+xml")))
    }

    public static func encoding(contentType: String?) -> String.Encoding? {
        switch StreamingTextDecoder.parseCharset(contentType: contentType) {
        case .utf8: .utf8
        case .ascii: .ascii
        case .isoLatin1: .isoLatin1
        case .utf16Auto: .utf16
        case .utf16LE: .utf16LittleEndian
        case .utf16BE: .utf16BigEndian
        case .gb18030, nil: nil
        }
    }

    public static func resolvedEncoding(_ encoding: String.Encoding, for data: Data) -> String.Encoding {
        encoding == .utf16 ? (data.starts(with: [0xff, 0xfe]) ? .utf16LittleEndian : .utf16BigEndian) : encoding
    }

    public static func decode(_ data: Data, as encoding: String.Encoding) throws -> String {
        switch encoding {
        case .utf8:
            let text = String(decoding: data, as: UTF8.self)
            guard text.utf8.elementsEqual(data) else { throw Failure.invalidBytes }
            return text
        case .ascii:
            guard !data.contains(where: { $0 >= 0x80 }) else { throw Failure.invalidBytes }
            return String(decoding: data, as: UTF8.self)
        case .isoLatin1: return String(decoding: data.map(UInt16.init), as: UTF16.self)
        case .utf16, .utf16LittleEndian, .utf16BigEndian:
            guard data.count.isMultiple(of: 2) else { throw Failure.invalidBytes }
            let le = resolvedEncoding(encoding, for: data) == .utf16LittleEndian
            let units = stride(from: data.startIndex, to: data.endIndex, by: 2).map { i -> UInt16 in
                le ? (UInt16(data[i]) | (UInt16(data[i + 1]) << 8)) : ((UInt16(data[i]) << 8) | UInt16(data[i + 1]))
            }
            let text = String(decoding: units, as: UTF16.self)
            guard text.utf16.elementsEqual(units) else { throw Failure.invalidBytes }
            return text
        default: throw Failure.unsupportedCharset
        }
    }

    public static func encode(_ text: String, as encoding: String.Encoding) throws -> Data {
        switch encoding {
        case .utf8: return Data(text.utf8)
        case .ascii:
            guard !text.utf8.contains(where: { $0 >= 0x80 }) else { throw Failure.unencodable }
            return Data(text.utf8)
        case .isoLatin1:
            return Data(try text.unicodeScalars.map { s in
                guard s.value <= 0xff else { throw Failure.unencodable }
                return UInt8(s.value)
            })
        case .utf16, .utf16LittleEndian, .utf16BigEndian:
            let le = encoding == .utf16LittleEndian || (encoding == .utf16 && text.unicodeScalars.first == "\u{feff}")
            return Data(text.utf16.flatMap { u -> [UInt8] in le ? [UInt8(u & 0xff), UInt8(u >> 8)] : [UInt8(u >> 8), UInt8(u & 0xff)] })
        default: throw Failure.unsupportedCharset
        }
    }

    static func mediaType(_ contentType: String?) -> String? {
        contentType?.split(separator: ";", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces).lowercased()
    }
}

final class StreamingTextDecoder {
    enum Charset: Sendable, Equatable {
        case utf8, ascii, isoLatin1, utf16Auto, utf16LE, utf16BE, gb18030
        var isReadOnly: Bool { self == .gb18030 }
        var isZeroCopyUTF8OrASCII: Bool { self == .utf8 || self == .ascii }
    }

    static let gb18030Encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
    private static let bufCap = 64 * 1024

    let charset: Charset
    var isReadOnlyCharset: Bool { charset.isReadOnly }
    private var carry: [UInt8] = [], utf16LE: Bool?, utf16High: UInt16?, outBuf: [UInt8] = []

    static func parseCharset(contentType: String?) -> Charset? {
        guard let contentType else { return .utf8 }
        for param in contentType.split(separator: ";", omittingEmptySubsequences: false).dropFirst() {
            let pair = param.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, pair[0].trimmingCharacters(in: .whitespaces).lowercased() == "charset" else { continue }
            switch pair[1].trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'")).lowercased() {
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
        guard let parsed = Self.parseCharset(contentType: contentType) else { throw BodyTextCodec.Failure.unsupportedCharset }
        (charset, utf16LE) = (parsed, parsed == .utf16LE ? true : (parsed == .utf16BE ? false : nil))
        if !parsed.isZeroCopyUTF8OrASCII { outBuf.reserveCapacity(Self.bufCap) }
    }

    @discardableResult
    func feed(_ bytes: UnsafeBufferPointer<UInt8>, sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws -> Bool {
        guard !bytes.isEmpty, let base = bytes.baseAddress else { return false }
        switch charset {
        case .utf8: return try feedUTF8(base, count: bytes.count, sink: sink)
        case .ascii:
            if bytes.contains(where: { $0 >= 0x80 }) { throw BodyTextCodec.Failure.invalidBytes }
            return try sink(bytes)
        case .isoLatin1:
            for b in bytes {
                if b < 0x80 { outBuf.append(b) } else { outBuf.append(contentsOf: [0xC0 | (b >> 6), 0x80 | (b & 0x3F)]) }
                if outBuf.count >= Self.bufCap - 4, try flushOut(sink) { return true }
            }
            return try flushOut(sink)
        case .utf16Auto, .utf16LE, .utf16BE: return try feedUTF16(base, count: bytes.count, sink: sink)
        case .gb18030: return try feedGB18030(base, count: bytes.count, sink: sink)
        }
    }

    func finish(sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws {
        switch charset {
        case .utf8: guard carry.isEmpty else { throw BodyTextCodec.Failure.invalidBytes }
        case .ascii: break
        case .isoLatin1: _ = try flushOut(sink)
        case .utf16Auto, .utf16LE, .utf16BE:
            guard carry.isEmpty, utf16High == nil else { throw BodyTextCodec.Failure.invalidBytes }
            _ = try flushOut(sink)
        case .gb18030:
            if !carry.isEmpty {
                let left = carry
                carry.removeAll(keepingCapacity: true)
                _ = try emitGB(Data(left), sink: sink)
            }
        }
    }

    private func utf8SeqLen(_ b: UInt8) -> Int {
        b < 0x80 ? 1 : (0xC2...0xDF).contains(b) ? 2 : (0xE0...0xEF).contains(b) ? 3 : (0xF0...0xF4).contains(b) ? 4 : 0
    }

    private func validateUTF8(_ slice: UnsafeBufferPointer<UInt8>) throws {
        guard String(decoding: slice, as: UTF8.self).utf8.elementsEqual(slice) else { throw BodyTextCodec.Failure.invalidBytes }
    }

    private func feedUTF8(_ base: UnsafePointer<UInt8>, count: Int, sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws -> Bool {
        var offset = 0
        if !carry.isEmpty {
            let need = utf8SeqLen(carry[0])
            while carry.count < need && offset < count {
                carry.append(base[offset])
                offset += 1
            }
            if carry.count < need { return false }
            let piece = carry
            carry.removeAll(keepingCapacity: true)
            let stopped = try piece.withUnsafeBufferPointer { buf -> Bool in
                try validateUTF8(buf)
                return try sink(buf)
            }
            if stopped { return true }
        }
        guard offset < count else { return false }
        var splitEnd = count, back = count - 1
        while back >= offset && (base[back] & 0xC0) == 0x80 && count - back < 4 { back -= 1 }
        if back >= offset {
            let need = utf8SeqLen(base[back])
            if need > 1 && count - back < need {
                splitEnd = back
                carry.append(contentsOf: UnsafeBufferPointer(start: base + back, count: count - back))
            }
        }
        guard splitEnd > offset else { return false }
        let body = UnsafeBufferPointer(start: base + offset, count: splitEnd - offset)
        try validateUTF8(body)
        return try sink(body)
    }

    private func feedUTF16(_ base: UnsafePointer<UInt8>, count: Int, sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws -> Bool {
        var i = 0
        if let pending = carry.first {
            carry.removeAll(keepingCapacity: true)
            try consumeUTF16Pair(pending, base[0])
            i = 1
            if outBuf.count >= Self.bufCap - 8, try flushOut(sink) { return true }
        }
        while i + 1 < count {
            try consumeUTF16Pair(base[i], base[i + 1])
            i += 2
            if outBuf.count >= Self.bufCap - 8, try flushOut(sink) { return true }
        }
        if i < count { carry.append(base[i]) }
        return try flushOut(sink)
    }

    private func consumeUTF16Pair(_ b0: UInt8, _ b1: UInt8) throws {
        let le = utf16LE ?? (b0 == 0xFF && b1 == 0xFE)
        utf16LE = le
        let unit: UInt16 = le ? (UInt16(b0) | (UInt16(b1) << 8)) : ((UInt16(b0) << 8) | UInt16(b1))
        if let high = utf16High {
            guard (0xDC00...0xDFFF).contains(unit) else { throw BodyTextCodec.Failure.invalidBytes }
            utf16High = nil
            outBuf.append(contentsOf: Unicode.Scalar(0x10000 + ((UInt32(high - 0xD800) << 10) | UInt32(unit - 0xDC00)))!.utf8)
        } else if (0xD800...0xDBFF).contains(unit) { utf16High = unit }
        else if (0xDC00...0xDFFF).contains(unit) { throw BodyTextCodec.Failure.invalidBytes }
        else { outBuf.append(contentsOf: Unicode.Scalar(UInt32(unit))!.utf8) }
    }

    private func feedGB18030(_ base: UnsafePointer<UInt8>, count: Int, sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws -> Bool {
        var offset = 0
        if !carry.isEmpty {
            while offset < count {
                carry.append(base[offset])
                offset += 1
                if gbCompleteLen(carry) == carry.count || carry.count >= 4 {
                    let piece = carry
                    carry.removeAll(keepingCapacity: true)
                    if try emitGB(Data(piece), sink: sink) { return true }
                    break
                }
            }
            if !carry.isEmpty { return false }
        }
        while offset < count {
            let sliceEnd = min(count, offset + Self.bufCap)
            let slice = UnsafeBufferPointer(start: base + offset, count: sliceEnd - offset), complete = gbCompleteLen(slice)
            if complete > 0, try emitGB(Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base + offset), count: complete, deallocator: .none), sink: sink) { return true }
            offset += complete
            let rem = slice.count - complete
            if rem > 0 {
                if sliceEnd == count {
                    carry.append(contentsOf: UnsafeBufferPointer(start: base + offset, count: rem))
                    break
                } else if complete == 0 {
                    let step = min(4, count - offset)
                    _ = try emitGB(Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base + offset), count: step, deallocator: .none), sink: sink)
                    offset += step
                }
            }
        }
        return false
    }

    private func gbCompleteLen<C: RandomAccessCollection>(_ bytes: C) -> Int where C.Element == UInt8, C.Index == Int {
        var state = 0, last = 0
        for i in 0..<bytes.count {
            let b = bytes[i]
            if (state == 0 || state == 2) && (0x81...0xFE).contains(b) { state += 1 }
            else if state == 1 && (0x30...0x39).contains(b) { state = 2 }
            else { (state, last) = (0, i + 1) }
        }
        return last
    }

    private func emitGB(_ data: Data, sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws -> Bool {
        guard let text = String(data: data, encoding: Self.gb18030Encoding) else { throw BodyTextCodec.Failure.invalidBytes }
        return try TextComparison.withUTF8Bytes(text) { $0.isEmpty ? false : try sink($0) }
    }

    private func flushOut(_ sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws -> Bool {
        guard !outBuf.isEmpty else { return false }
        let stopped = try outBuf.withUnsafeBufferPointer(sink)
        outBuf.removeAll(keepingCapacity: true)
        return stopped
    }
}

public enum BodyPeek: Sendable, Equatable {
    case notCollected, empty, text(String), readOnlyText(String), evaluated(BodyPredicateReport), skipped(RuleOutcomeCode)

    public static func decode(_ data: Data, headers: [HeaderField], limits: RulesLimits = RulesLimits()) -> BodyPeek {
        guard !data.isEmpty else { return .empty }
        let ct = headers.values(for: "content-type").first
        guard BodyTextCodec.isTextLike(contentType: ct) else { return .skipped(.bodySkippedNotText) }
        do {
            let decomp = try StreamingBodyDecompressor(contentEncoding: headers.values(for: "content-encoding").first, maxOutputBytes: limits.conditionBodyBytes)
            let dec = try StreamingTextDecoder(contentType: ct)
            var out = Data()
            let append: (UnsafeBufferPointer<UInt8>) -> Bool = { chunk in
                if let b = chunk.baseAddress, !chunk.isEmpty { out.append(b, count: chunk.count) }
                return false
            }
            try data.withUnsafeBytes { _ = try decomp.feed($0.bindMemory(to: UInt8.self)) { try dec.feed($0, sink: append) } }
            try decomp.finish { try dec.feed($0, sink: append) }
            try dec.finish(sink: append)
            guard !out.isEmpty else { return .empty }
            let text = String(decoding: out, as: UTF8.self)
            return dec.isReadOnlyCharset ? .readOnlyText(text) : .text(text)
        } catch BodyContentCodec.Failure.tooLarge { return .skipped(.bodyTooLarge) }
        catch { return .skipped(.bodySkippedNotText) }
    }

    func applying(_ steps: [BodyRewriteStep], contentType: String? = nil, limits: RulesLimits, cache: PatternCache) -> BodyPeek {
        guard case .text(var text) = self, !steps.isEmpty else { return self }
        for step in steps {
            switch BodyRewriter.applyStep(step.action, to: text, contentType: contentType, maxBytes: limits.conditionBodyBytes, cache: cache, countsStrikes: false) {
            case .replaced(let r): text = r
            case .noMatch: break
            case .inputTooLong: return .skipped(.bodyTooLarge)
            case .timedOut, .disabled: return .skipped(.bodySkippedNotText)
            }
        }
        return .text(text)
    }
}

public enum BodyPeekPlan: Sendable, Equatable { case collect, empty, skip(RuleOutcomeCode) }

package enum BodyPeekRules {
    package static func classify(headers: [HeaderField], knownLength: Int?, isHeadOrNoBody: Bool, limits: RulesLimits) -> BodyPeekPlan {
        let len = knownLength ?? declaredLength(headers)
        if isHeadOrNoBody || len == 0 { return .empty }
        let ct = headers.values(for: "content-type").first
        if let type = BodyTextCodec.mediaType(ct), BodyTextCodec.textStreamingTypes.contains(type) || type == "multipart/x-mixed-replace" || type.hasPrefix("application/grpc") {
            return .skip(.bodySkippedStreaming)
        }
        if let len, len > limits.conditionBodyBytes { return .skip(.bodyTooLarge) }
        return BodyTextCodec.isTextLike(contentType: ct) ? .collect : .skip(.bodySkippedNotText)
    }

    private static func declaredLength(_ headers: [HeaderField]) -> Int? {
        guard headers.values(for: "transfer-encoding").isEmpty,
            let v = headers.values(for: "content-length").first?.trimmingCharacters(in: .whitespaces),
            !v.isEmpty, v.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(v) ?? .max
    }
}

extension RuleOutcomeCode {
    public static let bodyTooLarge = RuleOutcomeCode(rawValue: "bodyTooLarge")!
    public static let bodySkippedOnDisk = RuleOutcomeCode(rawValue: "bodySkippedOnDisk")!
    public static let bodySkippedStreaming = RuleOutcomeCode(rawValue: "bodySkippedStreaming")!
}
