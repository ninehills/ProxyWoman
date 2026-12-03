import Foundation

/// Foundation-only `Content-Encoding` decoding with an output cap, backed by single-pass
/// `CBodyCodec` (libz) for `gzip`/`deflate` and Apple `Compression` for `br`.
public enum BodyContentCodec {
    public enum Failure: Error, Sendable, Equatable {
        case unsupported(String)
        case corrupt
        case tooLarge
    }

    static let defaultMaxLayers = 3

    /// Decodes `data` through every coding in `contentEncoding`, last one applied first.
    /// Empty or `identity` encodings return `data` as is, and so does empty input. Every stage
    /// stops with `.tooLarge` once its output passes `maxOutputBytes`.
    public static func decode(_ data: Data, contentEncoding: String?, maxOutputBytes: Int) throws -> Data {
        let codings = realCodings(contentEncoding)
        for coding in codings where !["gzip", "deflate", "br"].contains(coding) {
            throw Failure.unsupported(coding)
        }
        guard codings.count <= defaultMaxLayers else {
            throw Failure.corrupt
        }
        guard !codings.isEmpty, !data.isEmpty else {
            return data
        }
        let decompressor = try StreamingBodyDecompressor(
            contentEncoding: contentEncoding, maxOutputBytes: maxOutputBytes, maxLayers: defaultMaxLayers)
        var output = Data()
        output.reserveCapacity(min(data.count * 2, max(0, maxOutputBytes)))
        try data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            _ = try decompressor.feed(bytes) { chunk in
                if let base = chunk.baseAddress, !chunk.isEmpty {
                    output.append(base, count: chunk.count)
                }
                return false
            }
        }
        try decompressor.finish { chunk in
            if let base = chunk.baseAddress, !chunk.isEmpty {
                output.append(base, count: chunk.count)
            }
            return false
        }
        return output
    }

    /// True when the header names a coding other than `identity`.
    public static func hasRealEncoding(_ contentEncoding: String?) -> Bool {
        !realCodings(contentEncoding).isEmpty
    }

    static func realCodings(_ contentEncoding: String?) -> [String] {
        (contentEncoding ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty && $0 != "identity" }
            .map { $0 == "x-gzip" ? "gzip" : $0 }
    }
}
