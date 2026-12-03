import CBodyCodec
import Compression
import Foundation

/// Single-pass streaming HTTP `Content-Encoding` decompressor supporting `identity`, `gzip` /
/// `x-gzip`, `deflate` (both zlib-wrapped with optional Adler-32 trailer and raw deflate), `br`,
/// and stacked encodings (applied last-first, up to `maxLayers`).
///
/// Each stage runs in O(1) memory (64 KiB output buffer) and enforces `maxOutputBytes`.
public final class StreamingBodyDecompressor {
    public let maxOutputBytes: Int
    public private(set) var totalOutputBytes: Int = 0
    public private(set) var earlyStopped: Bool = false

    private let stages: [any DecompressionStage]

    public init(contentEncoding: String?, maxOutputBytes: Int, maxLayers: Int = 3) throws {
        self.maxOutputBytes = max(0, maxOutputBytes)
        let codings = BodyContentCodec.realCodings(contentEncoding)
        for coding in codings where !["gzip", "deflate", "br"].contains(coding) {
            throw BodyContentCodec.Failure.unsupported(coding)
        }
        guard codings.count <= max(0, maxLayers) else {
            throw BodyContentCodec.Failure.corrupt
        }
        var built: [any DecompressionStage] = []
        built.reserveCapacity(codings.count)
        for coding in codings.reversed() {
            switch coding {
            case "gzip":
                built.append(try GzipStage(maxOutputBytes: self.maxOutputBytes))
            case "deflate":
                built.append(DeflateStage(maxOutputBytes: self.maxOutputBytes))
            case "br":
                built.append(try BrotliStage(maxOutputBytes: self.maxOutputBytes))
            default:
                throw BodyContentCodec.Failure.unsupported(coding)
            }
        }
        self.stages = built
    }

    /// Feeds raw bytes into the pipeline and invokes `sink` with decompressed chunks.
    /// Returns `true` if `sink` requested an early stop.
    @discardableResult
    public func feed(
        _ bytes: UnsafeBufferPointer<UInt8>,
        sink: (UnsafeBufferPointer<UInt8>) throws -> Bool
    ) throws -> Bool {
        if earlyStopped { return true }
        guard !bytes.isEmpty else { return false }
        if stages.isEmpty {
            let next = totalOutputBytes + bytes.count
            guard next <= maxOutputBytes else { throw BodyContentCodec.Failure.tooLarge }
            totalOutputBytes = next
            if try sink(bytes) {
                earlyStopped = true
                return true
            }
            return false
        }
        let stopped = try feedStage(0, bytes: bytes) { output in
            self.totalOutputBytes += output.count
            return try sink(output)
        }
        if stopped { earlyStopped = true }
        return stopped
    }

    /// Flushes and validates end-of-stream across every stage.
    /// Callers that stopped early (`earlyStopped == true`) may skip `finish`.
    public func finish(sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws {
        if earlyStopped || stages.isEmpty { return }
        for index in stages.indices {
            let stopped = try stages[index].finish { output in
                if index + 1 < self.stages.count {
                    return try self.feedStage(index + 1, bytes: output) { finalOut in
                        self.totalOutputBytes += finalOut.count
                        return try sink(finalOut)
                    }
                }
                self.totalOutputBytes += output.count
                return try sink(output)
            }
            if stopped {
                earlyStopped = true
                return
            }
        }
    }

    private func feedStage(
        _ index: Int,
        bytes: UnsafeBufferPointer<UInt8>,
        finalSink: (UnsafeBufferPointer<UInt8>) throws -> Bool
    ) throws -> Bool {
        if index + 1 == stages.count {
            return try stages[index].feed(bytes, sink: finalSink)
        }
        return try stages[index].feed(bytes) { nextBytes in
            try self.feedStage(index + 1, bytes: nextBytes, finalSink: finalSink)
        }
    }
}

private protocol DecompressionStage: AnyObject {
    func feed(_ bytes: UnsafeBufferPointer<UInt8>, sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws -> Bool
    func finish(sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws -> Bool
}

private let stageOutputChunkBytes = 64 * 1024

// MARK: - Gzip (single-pass libz 15+16)

private final class GzipStage: DecompressionStage {
    private let maxOutputBytes: Int
    private let stream: OpaquePointer
    private let outBuf: UnsafeMutablePointer<UInt8>
    private var totalInputBytes = 0
    private var totalOutputBytes = 0
    private var finished = false

    init(maxOutputBytes: Int) throws {
        self.maxOutputBytes = maxOutputBytes
        var status: Int32 = 0
        guard let s = pw_zlib_create(0, &status), status == Z_OK else {
            throw BodyContentCodec.Failure.corrupt
        }
        self.stream = s
        self.outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: stageOutputChunkBytes)
    }

    deinit {
        pw_zlib_destroy(stream)
        outBuf.deallocate()
    }

    func feed(_ bytes: UnsafeBufferPointer<UInt8>, sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws -> Bool {
        guard !bytes.isEmpty, let base = bytes.baseAddress else { return false }
        totalInputBytes += bytes.count
        if finished { throw BodyContentCodec.Failure.corrupt }

        var offset = 0
        while true {
            var consumed = 0
            var produced = 0
            let inPtr: UnsafePointer<UInt8>? = offset < bytes.count ? base + offset : nil
            let inLen = bytes.count - offset
            let rc = pw_zlib_inflate(stream, inPtr, inLen, &consumed, outBuf, stageOutputChunkBytes, &produced)
            offset += consumed
            if produced > 0 {
                let next = totalOutputBytes + produced
                guard next <= maxOutputBytes else { throw BodyContentCodec.Failure.tooLarge }
                totalOutputBytes = next
                if try sink(UnsafeBufferPointer(start: outBuf, count: produced)) {
                    return true
                }
            }
            if rc == Z_STREAM_END {
                finished = true
                guard offset == bytes.count else { throw BodyContentCodec.Failure.corrupt }
                return false
            } else if rc == Z_OK {
                if offset < bytes.count || produced == stageOutputChunkBytes { continue }
                return false
            } else if rc == Z_BUF_ERROR {
                if offset < bytes.count && consumed == 0 && produced == 0 {
                    throw BodyContentCodec.Failure.corrupt
                }
                return false
            } else {
                throw BodyContentCodec.Failure.corrupt
            }
        }
    }

    func finish(sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws -> Bool {
        if totalInputBytes == 0 || finished { return false }
        while true {
            var consumed = 0
            var produced = 0
            let rc = pw_zlib_inflate(stream, nil, 0, &consumed, outBuf, stageOutputChunkBytes, &produced)
            if produced > 0 {
                let next = totalOutputBytes + produced
                guard next <= maxOutputBytes else { throw BodyContentCodec.Failure.tooLarge }
                totalOutputBytes = next
                if try sink(UnsafeBufferPointer(start: outBuf, count: produced)) {
                    return true
                }
            }
            if rc == Z_STREAM_END {
                finished = true
                return false
            } else if rc == Z_OK && produced == stageOutputChunkBytes {
                continue
            } else {
                throw BodyContentCodec.Failure.corrupt
            }
        }
    }
}

// MARK: - Deflate (zlib-wrapped with optional Adler-32 OR raw deflate)

private final class DeflateStage: DecompressionStage {
    private let maxOutputBytes: Int
    private var stream: OpaquePointer?
    private let outBuf: UnsafeMutablePointer<UInt8>
    private var totalInputBytes = 0
    private var totalOutputBytes = 0
    private var finished = false

    private var header0: UInt8 = 0
    private var header1: UInt8 = 0
    private var headerCount = 0
    private var headerDecided = false
    private var zlibWrapped = false
    private var runningAdler: UInt32 = 1

    private var trailer0: UInt8 = 0
    private var trailer1: UInt8 = 0
    private var trailer2: UInt8 = 0
    private var trailer3: UInt8 = 0
    private var trailerCount = 0

    init(maxOutputBytes: Int) {
        self.maxOutputBytes = maxOutputBytes
        self.outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: stageOutputChunkBytes)
    }

    deinit {
        if let stream { pw_zlib_destroy(stream) }
        outBuf.deallocate()
    }

    func feed(_ bytes: UnsafeBufferPointer<UInt8>, sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws -> Bool {
        guard !bytes.isEmpty, let base = bytes.baseAddress else { return false }
        totalInputBytes += bytes.count
        var sliceStart = 0

        if !headerDecided {
            while headerCount < 2 && sliceStart < bytes.count {
                if headerCount == 0 { header0 = base[sliceStart] } else { header1 = base[sliceStart] }
                headerCount += 1
                sliceStart += 1
            }
            if headerCount < 2 { return false }
            headerDecided = true
            let b0 = Int(header0)
            let b1 = Int(header1)
            zlibWrapped = (b0 & 0x0f == 8) && (((b0 << 8) | b1) % 31 == 0)

            var status: Int32 = 0
            guard let s = pw_zlib_create(2, &status), status == Z_OK else {
                throw BodyContentCodec.Failure.corrupt
            }
            stream = s

            if !zlibWrapped {
                let headerBytes: [UInt8] = [header0, header1]
                let stopped = try headerBytes.withUnsafeBufferPointer { buf in
                    try inflateRaw(buf.baseAddress!, count: 2, sink: sink)
                }
                if stopped { return true }
            }
        }

        if sliceStart < bytes.count {
            return try inflateRaw(base + sliceStart, count: bytes.count - sliceStart, sink: sink)
        }
        return false
    }

    func finish(sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws -> Bool {
        if totalInputBytes == 0 { return false }
        guard headerDecided, let stream else { throw BodyContentCodec.Failure.corrupt }
        if !finished {
            while true {
                var consumed = 0
                var produced = 0
                let rc = pw_zlib_inflate(stream, nil, 0, &consumed, outBuf, stageOutputChunkBytes, &produced)
                if produced > 0 {
                    let next = totalOutputBytes + produced
                    guard next <= maxOutputBytes else { throw BodyContentCodec.Failure.tooLarge }
                    totalOutputBytes = next
                    if zlibWrapped {
                        runningAdler = pw_zlib_adler32(runningAdler, outBuf, produced)
                    }
                    if try sink(UnsafeBufferPointer(start: outBuf, count: produced)) {
                        return true
                    }
                }
                if rc == Z_STREAM_END {
                    finished = true
                    break
                } else if rc == Z_OK && produced == stageOutputChunkBytes {
                    continue
                } else {
                    throw BodyContentCodec.Failure.corrupt
                }
            }
        }
        if zlibWrapped {
            if trailerCount == 0 { return false }
            guard trailerCount == 4 else { throw BodyContentCodec.Failure.corrupt }
            let expected = (UInt32(trailer0) << 24) | (UInt32(trailer1) << 16)
                | (UInt32(trailer2) << 8) | UInt32(trailer3)
            guard expected == runningAdler else { throw BodyContentCodec.Failure.corrupt }
            return false
        } else {
            guard trailerCount == 0 else { throw BodyContentCodec.Failure.corrupt }
            return false
        }
    }

    private func appendTrailer(_ ptr: UnsafePointer<UInt8>, count: Int) throws {
        guard zlibWrapped, trailerCount + count <= 4 else { throw BodyContentCodec.Failure.corrupt }
        for i in 0..<count {
            let b = ptr[i]
            switch trailerCount {
            case 0: trailer0 = b
            case 1: trailer1 = b
            case 2: trailer2 = b
            case 3: trailer3 = b
            default: throw BodyContentCodec.Failure.corrupt
            }
            trailerCount += 1
        }
    }

    private func inflateRaw(
        _ base: UnsafePointer<UInt8>,
        count: Int,
        sink: (UnsafeBufferPointer<UInt8>) throws -> Bool
    ) throws -> Bool {
        if finished {
            try appendTrailer(base, count: count)
            return false
        }
        guard let stream else { throw BodyContentCodec.Failure.corrupt }
        var offset = 0
        while true {
            var consumed = 0
            var produced = 0
            let inPtr: UnsafePointer<UInt8>? = offset < count ? base + offset : nil
            let inLen = count - offset
            let rc = pw_zlib_inflate(stream, inPtr, inLen, &consumed, outBuf, stageOutputChunkBytes, &produced)
            offset += consumed
            if produced > 0 {
                let next = totalOutputBytes + produced
                guard next <= maxOutputBytes else { throw BodyContentCodec.Failure.tooLarge }
                totalOutputBytes = next
                if zlibWrapped {
                    runningAdler = pw_zlib_adler32(runningAdler, outBuf, produced)
                }
                if try sink(UnsafeBufferPointer(start: outBuf, count: produced)) {
                    return true
                }
            }
            if rc == Z_STREAM_END {
                finished = true
                let remaining = count - offset
                if remaining > 0 {
                    try appendTrailer(base + offset, count: remaining)
                }
                return false
            } else if rc == Z_OK {
                if offset < count || produced == stageOutputChunkBytes { continue }
                return false
            } else if rc == Z_BUF_ERROR {
                if offset < count && consumed == 0 && produced == 0 {
                    throw BodyContentCodec.Failure.corrupt
                }
                return false
            } else {
                throw BodyContentCodec.Failure.corrupt
            }
        }
    }
}

// MARK: - Brotli (single-pass Apple Compression)

private final class BrotliStage: DecompressionStage {
    private let maxOutputBytes: Int
    private let streamPtr: UnsafeMutablePointer<compression_stream>
    private let outBuf: UnsafeMutablePointer<UInt8>
    private var totalInputBytes = 0
    private var totalOutputBytes = 0
    private var finished = false

    init(maxOutputBytes: Int) throws {
        self.maxOutputBytes = maxOutputBytes
        self.outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: stageOutputChunkBytes)
        self.streamPtr = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        self.streamPtr.initialize(
            to: compression_stream(
                dst_ptr: outBuf, dst_size: 0, src_ptr: UnsafePointer(outBuf), src_size: 0, state: nil))
        guard compression_stream_init(streamPtr, COMPRESSION_STREAM_DECODE, COMPRESSION_BROTLI) == COMPRESSION_STATUS_OK else {
            streamPtr.deallocate()
            outBuf.deallocate()
            throw BodyContentCodec.Failure.corrupt
        }
    }

    deinit {
        compression_stream_destroy(streamPtr)
        streamPtr.deallocate()
        outBuf.deallocate()
    }

    func feed(_ bytes: UnsafeBufferPointer<UInt8>, sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws -> Bool {
        guard !bytes.isEmpty, let base = bytes.baseAddress else { return false }
        totalInputBytes += bytes.count
        if finished { throw BodyContentCodec.Failure.corrupt }

        streamPtr.pointee.src_ptr = base
        streamPtr.pointee.src_size = bytes.count
        while true {
            streamPtr.pointee.dst_ptr = outBuf
            streamPtr.pointee.dst_size = stageOutputChunkBytes
            let srcBefore = streamPtr.pointee.src_size
            let status = compression_stream_process(streamPtr, 0)
            let produced = stageOutputChunkBytes - streamPtr.pointee.dst_size
            if produced > 0 {
                let next = totalOutputBytes + produced
                guard next <= maxOutputBytes else { throw BodyContentCodec.Failure.tooLarge }
                totalOutputBytes = next
                if try sink(UnsafeBufferPointer(start: outBuf, count: produced)) {
                    return true
                }
            }
            switch status {
            case COMPRESSION_STATUS_END:
                finished = true
                guard streamPtr.pointee.src_size == 0 else { throw BodyContentCodec.Failure.corrupt }
                return false
            case COMPRESSION_STATUS_OK:
                if produced == 0 && streamPtr.pointee.src_size == srcBefore {
                    if srcBefore == 0 { return false }
                    throw BodyContentCodec.Failure.corrupt
                }
            default:
                throw BodyContentCodec.Failure.corrupt
            }
        }
    }

    func finish(sink: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws -> Bool {
        if totalInputBytes == 0 || finished { return false }
        streamPtr.pointee.src_ptr = UnsafePointer(outBuf)
        streamPtr.pointee.src_size = 0
        while true {
            streamPtr.pointee.dst_ptr = outBuf
            streamPtr.pointee.dst_size = stageOutputChunkBytes
            let status = compression_stream_process(streamPtr, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
            let produced = stageOutputChunkBytes - streamPtr.pointee.dst_size
            if produced > 0 {
                let next = totalOutputBytes + produced
                guard next <= maxOutputBytes else { throw BodyContentCodec.Failure.tooLarge }
                totalOutputBytes = next
                if try sink(UnsafeBufferPointer(start: outBuf, count: produced)) {
                    return true
                }
            }
            switch status {
            case COMPRESSION_STATUS_END:
                finished = true
                return false
            case COMPRESSION_STATUS_OK:
                if produced == 0 { throw BodyContentCodec.Failure.corrupt }
            default:
                throw BodyContentCodec.Failure.corrupt
            }
        }
    }
}
