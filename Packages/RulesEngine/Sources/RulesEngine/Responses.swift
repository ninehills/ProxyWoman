import FlowStore
import Foundation

public enum CloseMode: String, Codable, Sendable, CaseIterable { case graceful, reset }

public struct GeneratedResponse: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case handwritten, preset(PresetResponse.Preset) }
    public var status: Int
    public var reason: String
    public var headers: [HeaderField]
    public var body: Data
    public var kind: Kind

    public init(status: Int, reason: String, headers: [HeaderField], body: Data, kind: Kind) {
        (self.status, self.reason, self.headers, self.body, self.kind) = (status, reason, headers, body, kind)
    }

    public var clientHeaders: [HeaderField] {
        let isCL: (HeaderField) -> Bool = { $0.name.lowercased() == "content-length" }
        if (100..<200).contains(status) || status == 204 { return headers.filter { !isCL($0) } }
        let len = String(body.count)
        guard let first = headers.firstIndex(where: isCL) else { return headers + [HeaderField(name: "Content-Length", value: len)] }
        return headers.enumerated().compactMap { $0 == first ? HeaderField(name: $1.name, value: len) : (isCL($1) ? nil : $1) }
    }

    private static let reasons: [Int: String] = [
        200: "OK", 201: "Created", 202: "Accepted", 203: "Non-Authoritative Information", 204: "No Content",
        205: "Reset Content", 206: "Partial Content", 300: "Multiple Choices", 301: "Moved Permanently", 302: "Found",
        303: "See Other", 304: "Not Modified", 307: "Temporary Redirect", 308: "Permanent Redirect",
        400: "Bad Request", 401: "Unauthorized", 402: "Payment Required", 403: "Forbidden", 404: "Not Found",
        405: "Method Not Allowed", 406: "Not Acceptable", 407: "Proxy Authentication Required", 408: "Request Timeout",
        409: "Conflict", 410: "Gone", 411: "Length Required", 412: "Precondition Failed", 413: "Content Too Large",
        414: "URI Too Long", 415: "Unsupported Media Type", 416: "Range Not Satisfiable", 417: "Expectation Failed",
        418: "I'm a teapot", 421: "Misdirected Request", 422: "Unprocessable Content", 425: "Too Early",
        426: "Upgrade Required", 428: "Precondition Required", 429: "Too Many Requests",
        431: "Request Header Fields Too Large", 451: "Unavailable For Legal Reasons",
        500: "Internal Server Error", 501: "Not Implemented", 502: "Bad Gateway", 503: "Service Unavailable",
        504: "Gateway Timeout", 505: "HTTP Version Not Supported",
    ]
    static func standardReason(for status: Int) -> String { reasons[status] ?? "" }
}

public struct HandwrittenResponse: Codable, Sendable, Equatable, Hashable {
    public var text: String
    public init(text: String) { self.text = text }
}

public enum HandwrittenResponseError: Error, Equatable, Sendable {
    case empty, tooLarge, invalidStatusLine, unsupportedVersion, invalidStatus
    case invalidHeader(line: Int), forbiddenHeader(name: String), bodyNotAllowed
}

public enum HandwrittenResponseWarning: Sendable, Equatable { case contentLengthCorrected, contentLengthAdded }

extension HandwrittenResponse {
    private static let forbidden: Set<String> = ["transfer-encoding", "connection", "keep-alive", "proxy-connection", "te", "trailer", "upgrade"]

    public func parse(limits: RulesLimits = RulesLimits()) -> Result<(response: GeneratedResponse, warnings: [HandwrittenResponseWarning]), HandwrittenResponseError> {
        let bytes = Array(text.utf8)
        if bytes.isEmpty { return .failure(.empty) }
        if bytes.count > limits.handwrittenResponseBytes { return .failure(.tooLarge) }
        var pos = 0, lineNo = 0
        func nextLine() -> ArraySlice<UInt8>? {
            guard pos < bytes.count else { return nil }
            let start = pos
            while pos < bytes.count, bytes[pos] != 0x0A { pos += 1 }
            let end = pos
            (pos, lineNo) = (min(pos + 1, bytes.count), lineNo + 1)
            let line = bytes[start..<end]
            return line.last == 0x0D ? line.dropLast() : line
        }
        guard let statusLine = nextLine() else { return .failure(.empty) }
        guard statusLine.starts(with: Array("HTTP/".utf8)) else { return .failure(.invalidStatusLine) }
        let verEnd = statusLine.firstIndex(of: 0x20) ?? statusLine.endIndex
        guard statusLine[statusLine.startIndex..<verEnd].elementsEqual(Array("HTTP/1.1".utf8)) else { return .failure(.unsupportedVersion) }
        let codeStart = verEnd + 1, after = codeStart + 3
        guard verEnd < statusLine.endIndex, after <= statusLine.endIndex else { return .failure(.invalidStatusLine) }
        let digits = statusLine[codeStart..<after]
        guard digits.allSatisfy({ (48...57).contains($0) }), after == statusLine.endIndex || statusLine[after] == 0x20 else { return .failure(.invalidStatusLine) }
        let status = digits.reduce(0) { $0 * 10 + Int($1 - 48) }
        guard (200...599).contains(status) else { return .failure(.invalidStatus) }
        let reasonText = ByteText.trimmed(ByteText.string(after < statusLine.endIndex ? statusLine[(after + 1)...] : statusLine[statusLine.endIndex...]))
        guard HTTPMutationValidator.isValidValue(reasonText) else { return .failure(.invalidStatusLine) }

        var headers: [HeaderField] = [], body = Data()
        while let line = nextLine() {
            if line.isEmpty {
                body = Data(bytes[pos...])
                break
            }
            guard let colon = line.firstIndex(of: 0x3A) else { return .failure(.invalidHeader(line: lineNo)) }
            let name = ByteText.string(line[..<colon]), value = ByteText.trimmed(ByteText.string(line[(colon + 1)...]))
            guard HTTPMutationValidator.isToken(name), HTTPMutationValidator.isValidValue(value) else { return .failure(.invalidHeader(line: lineNo)) }
            if Self.forbidden.contains(ByteText.asciiLowercased(name)) { return .failure(.forbiddenHeader(name: name)) }
            headers.append(HeaderField(name: name, value: value))
        }
        let bodyless = status == 204 || status == 304
        if bodyless, !body.isEmpty { return .failure(.bodyNotAllowed) }
        if status == 204, headers.contains(where: { bytesEqual(ByteText.asciiLowercased($0.name), "content-length") }) { return .failure(.bodyNotAllowed) }

        var warnings: [HandwrittenResponseWarning] = []
        if !bodyless {
            let actual = String(body.count)
            let hits = headers.indices.filter { bytesEqual(ByteText.asciiLowercased(headers[$0].name), "content-length") }
            if let first = hits.first {
                if hits.count > 1 || !bytesEqual(headers[first].value, actual) {
                    warnings.append(.contentLengthCorrected)
                    headers[first].value = actual
                    for i in hits.dropFirst().reversed() { headers.remove(at: i) }
                }
            } else {
                warnings.append(.contentLengthAdded)
                headers.append(HeaderField(name: "Content-Length", value: actual))
            }
        }
        return .success((GeneratedResponse(status: status, reason: reasonText.isEmpty ? GeneratedResponse.standardReason(for: status) : reasonText, headers: headers, body: body, kind: .handwritten), warnings))
    }
}

public struct PresetResponse: Codable, Sendable, Equatable, Hashable {
    public enum Preset: String, Codable, Sendable, CaseIterable {
        case emptyHTML200, gif200, noContent204
        case movedPermanently301, found302, seeOther303, notModified304, temporaryRedirect307, permanentRedirect308
        case badRequest400, unauthorized401, forbidden403, notFound404, proxyAuthRequired407, tooManyRequests429
        case internalError500, serviceUnavailable503, transparentPixel200, digestAuth401, unreachable502
    }
    public enum BuildError: Error, Equatable, Sendable { case locationRequired, invalidLocation, invalidField }

    public var preset: Preset
    public var body: String?
    public var location: String?
    public var challenge: String?
    public init(preset: Preset, body: String? = nil, location: String? = nil, challenge: String? = nil) {
        (self.preset, self.body, self.location, self.challenge) = (preset, body, location, challenge)
    }

    public var requiresLocation: Bool { [.movedPermanently301, .found302, .seeOther303, .temporaryRedirect307, .permanentRedirect308].contains(preset) }
    public var acceptsBody: Bool { !requiresLocation && preset != .noContent204 && preset != .notModified304 }

    private static let gifBytes: [UInt8] = [
        0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 0x01, 0x00, 0x01, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00,
        0xFF, 0xFF, 0xFF, 0x21, 0xF9, 0x04, 0x01, 0x00, 0x00, 0x00, 0x00, 0x2C, 0x00, 0x00, 0x00, 0x00,
        0x01, 0x00, 0x01, 0x00, 0x00, 0x02, 0x02, 0x44, 0x01, 0x00, 0x3B,
    ]
    private static let digestChallenge = #"Digest realm="ProxyWoman", qop="auth", nonce="dcd98b7102dd2f0e8b11d0f600bfb0c093", opaque="5ccc069c403ebaf9f0171e9517f40e41""#
    private static let statusTable: [Preset: Int] = [
        .emptyHTML200: 200, .gif200: 200, .transparentPixel200: 200, .noContent204: 204, .movedPermanently301: 301,
        .found302: 302, .seeOther303: 303, .notModified304: 304, .temporaryRedirect307: 307, .permanentRedirect308: 308,
        .badRequest400: 400, .unauthorized401: 401, .digestAuth401: 401, .forbidden403: 403, .notFound404: 404,
        .proxyAuthRequired407: 407, .tooManyRequests429: 429, .internalError500: 500, .unreachable502: 502, .serviceUnavailable503: 503,
    ]

    public func build() -> Result<GeneratedResponse, BuildError> {
        var headers: [HeaderField] = [], body = Data()
        if requiresLocation {
            guard let location, !location.utf8.allSatisfy({ $0 == 0x20 || $0 == 0x09 }) else { return .failure(.locationRequired) }
            guard HTTPMutationValidator.isValidValue(location) else { return .failure(.invalidLocation) }
            headers = [HeaderField(name: "Location", value: location), HeaderField(name: "Content-Length", value: "0")]
        } else if !acceptsBody {
            if let t = self.body, !t.isEmpty { return .failure(.invalidField) }
        } else {
            let ct = preset == .emptyHTML200 ? "text/html; charset=utf-8" : (preset == .gif200 || preset == .transparentPixel200) ? "image/gif" : "text/plain; charset=utf-8"
            if let t = self.body, !t.isEmpty { body = Data(t.utf8) }
            else if preset == .gif200 || preset == .transparentPixel200 { body = Data(Self.gifBytes) }
            headers = [HeaderField(name: "Content-Type", value: ct), HeaderField(name: "Content-Length", value: String(body.count))]
            if preset == .transparentPixel200 { headers.append(HeaderField(name: "Cache-Control", value: "no-store")) }
            if [.unauthorized401, .digestAuth401, .proxyAuthRequired407].contains(preset) {
                let name = preset == .proxyAuthRequired407 ? "Proxy-Authenticate" : "WWW-Authenticate"
                var value = preset == .digestAuth401 ? Self.digestChallenge : #"Basic realm="ProxyWoman""#
                if let c = challenge, !c.isEmpty {
                    guard HTTPMutationValidator.isValidValue(c) else { return .failure(.invalidField) }
                    value = c
                }
                headers.append(HeaderField(name: name, value: value))
            }
        }
        let code = Self.statusTable[preset]!
        return .success(GeneratedResponse(status: code, reason: GeneratedResponse.standardReason(for: code), headers: headers, body: body, kind: .preset(preset)))
    }
}

public enum MockBlockReason: String, Error, Sendable, Equatable, CaseIterable {
    case tunnel, noResponse, upgrade, statusNotMockable, bodyTruncated, bodyIncomplete, bodyTooLarge
}

public struct ResponseMockSource: Sendable, Equatable {
    public var status: Int
    public var headers: [HeaderField]
    public var body: HTTPBodySlice?
    public var size: Int64
    public var displayName: String

    public init(status: Int, headers: [HeaderField], body: HTTPBodySlice?, size: Int64, displayName: String) {
        (self.status, self.headers, self.body, self.size, self.displayName) = (status, headers, body, size, displayName)
    }
}

public enum ResponseMockExtractor {
    public static let droppedHeaderNames: Set<String> = [
        "connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "proxy-connection",
        "te", "trailer", "transfer-encoding", "upgrade", "content-length",
    ]
    static let assetDisplayName = "response-body.bin"

    public static func extract(from flow: Flow, limits: RulesLimits = RulesLimits()) -> Result<ResponseMockSource, MockBlockReason> {
        if flow.method.uppercased() == "CONNECT" || flow.state == .tunnel { return .failure(.tunnel) }
        let picked: (status: Int, headers: [HeaderField], body: HTTPBodySlice?, bodyState: HTTPBodyState, observed: UInt64, transfer: HTTPTransferState)
        if let snap = flow.messages[.downstreamResponse] ?? flow.messages[.generatedResponse] {
            guard let status = snap.status else { return .failure(.noResponse) }
            picked = (status, snap.headers, snap.body, snap.bodyState, snap.observedBytes, snap.transferState)
        } else if flow.messages.isEmpty, let status = flow.statusCode {
            picked = (status, flow.responseHeaders, flow.responseBody.map { HTTPBodySlice(ref: $0, offset: 0, count: $0.size) },
                flow.responseBodyTruncated ? .truncated : .complete, UInt64(max(0, flow.bytesReceived)), flow.state == .completed ? .finished : .failed)
        } else { return .failure(.noResponse) }

        if picked.status == 101 { return .failure(.upgrade) }
        guard (200...599).contains(picked.status) else { return .failure(.statusNotMockable) }
        if picked.bodyState == .truncated { return .failure(.bodyTruncated) }
        let kept = Int64(picked.body?.count ?? 0)
        guard picked.bodyState == .complete, picked.transfer == .finished, picked.observed <= UInt64(Int64.max), Int64(picked.observed) == kept else {
            return .failure(.bodyIncomplete)
        }
        guard kept <= Int64(limits.assetFileBytes) else { return .failure(.bodyTooLarge) }
        let headers = picked.headers.filter { f in
            !droppedHeaderNames.contains(f.name.lowercased())
                && (try? HTTPMutationValidator.validateEdits([.append(name: f.name, value: f.value)], originalHeaders: picked.headers)) != nil
        }
        return .success(ResponseMockSource(status: picked.status, headers: headers, body: kept > 0 ? picked.body : nil, size: kept, displayName: assetDisplayName))
    }
}

public enum MIMETypes {
    public static let fallback = "application/octet-stream"
    private static let utf8 = "; charset=utf-8"
    private static let table: [String: String] = [
        "html": "text/html" + utf8, "htm": "text/html" + utf8, "css": "text/css" + utf8,
        "js": "text/javascript" + utf8, "mjs": "text/javascript" + utf8, "json": "application/json" + utf8,
        "map": "application/json" + utf8, "txt": "text/plain" + utf8, "xml": "application/xml" + utf8,
        "csv": "text/csv" + utf8, "md": "text/markdown" + utf8, "svg": "image/svg+xml", "png": "image/png",
        "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif", "webp": "image/webp", "avif": "image/avif",
        "ico": "image/x-icon", "bmp": "image/bmp", "woff": "font/woff", "woff2": "font/woff2", "ttf": "font/ttf",
        "otf": "font/otf", "wasm": "application/wasm", "pdf": "application/pdf", "mp4": "video/mp4",
        "webm": "video/webm", "mp3": "audio/mpeg", "wav": "audio/wav", "zip": "application/zip",
    ]

    public static func contentType(forFileName name: String) -> String {
        guard let dot = name.utf8.lastIndex(of: UInt8(ascii: ".")) else { return fallback }
        let ext = name.utf8[name.utf8.index(after: dot)...]
        guard !ext.isEmpty, ext.count <= 8, ext.allSatisfy({ $0 < 0x80 }) else { return fallback }
        return table[String(decoding: ext.map(TextComparison.asciiLower), as: UTF8.self)] ?? fallback
    }
}
