import Foundation

public struct HeaderField: Sendable, Hashable, Codable {
    public var name, value: String
    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

extension Array where Element == HeaderField {
    public func value(for name: String) -> String? {
        first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
    public func values(for name: String) -> [String] {
        filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
    }
}

public struct ClientApp: Sendable, Hashable {
    public var pid: Int32
    public var name: String
    public var executablePath: String?
    public init(pid: Int32, name: String, executablePath: String? = nil) {
        self.pid = pid
        self.name = name
        self.executablePath = executablePath
    }
}

public enum FlowState: Sendable, Equatable { case inProgress, completed, failed(String), tunnel }

public enum BodyRef: Sendable, Equatable {
    case memory(Data), file(URL, size: Int), managed(HTTPBodyHandle)

    public var size: Int {
        switch self {
        case .memory(let data): data.count
        case .file(_, let size): size
        case .managed(let handle): handle.size
        }
    }

    public func load() throws -> Data {
        if case .file(let url, _) = self { return try Data(contentsOf: url) }
        return try load(offset: 0, maxBytes: size)
    }

    public func load(offset: Int, maxBytes: Int) throws -> Data {
        let start = max(0, offset), wanted = max(0, min(maxBytes, size - start))
        guard wanted > 0 else { return Data() }
        switch self {
        case .memory(let data): return Data(data[(data.startIndex + start)..<(data.startIndex + start + wanted)])
        case .file(let url, _):
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(start))
            return try handle.read(upToCount: wanted) ?? Data()
        case .managed(let handle): return try handle.load(offset: start, maxBytes: wanted)
        }
    }

    public func load(maxBytes: Int) throws -> (data: Data, isTruncated: Bool) {
        let limit = max(0, maxBytes)
        guard case .file(let url, _) = self else { return (try load(offset: 0, maxBytes: limit), size > limit) }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: limit) ?? Data()
        let more = data.count == limit ? !(try handle.read(upToCount: 1) ?? Data()).isEmpty : false
        return (data, more)
    }
}

public struct CertificateSummary: Sendable, Equatable, Hashable {
    public var subject, issuer, serialNumber, sha256Fingerprint: String
    public var notBefore, notAfter: Date
    public var version: Int?
    public var sha1Fingerprint, issuerCommonName, issuerOrganization, issuerCountry: String
    public var subjectCommonName, subjectOrganization, subjectCountry, publicKey, signature: String
    public var subjectAlternativeNames: [String]
    public var isTrusted: Bool?
    public init(
        subject: String, issuer: String, serialNumber: String, sha256Fingerprint: String,
        notBefore: Date, notAfter: Date, version: Int? = nil, sha1Fingerprint: String = "",
        issuerCommonName: String = "", issuerOrganization: String = "", issuerCountry: String = "",
        subjectCommonName: String = "", subjectOrganization: String = "", subjectCountry: String = "",
        subjectAlternativeNames: [String] = [], publicKey: String = "", signature: String = "", isTrusted: Bool? = nil
    ) {
        self.subject = subject
        self.issuer = issuer
        self.serialNumber = serialNumber
        self.sha256Fingerprint = sha256Fingerprint
        self.notBefore = notBefore
        self.notAfter = notAfter
        self.version = version
        self.sha1Fingerprint = sha1Fingerprint
        self.issuerCommonName = issuerCommonName
        self.issuerOrganization = issuerOrganization
        self.issuerCountry = issuerCountry
        self.subjectCommonName = subjectCommonName
        self.subjectOrganization = subjectOrganization
        self.subjectCountry = subjectCountry
        self.subjectAlternativeNames = subjectAlternativeNames
        self.publicKey = publicKey
        self.signature = signature
        self.isTrusted = isTrusted
    }
}

public struct ExecuteOverlay: Sendable, Equatable {
    public var request, response: HTTPMessageSnapshot?
    public var responseIsLocal: Bool
    public init(request: HTTPMessageSnapshot? = nil, response: HTTPMessageSnapshot? = nil, responseIsLocal: Bool = false) {
        self.request = request
        self.response = response
        self.responseIsLocal = responseIsLocal
    }
    public var isEmpty: Bool { request == nil && response == nil }
}

public struct ExecuteFieldValues: Sendable, Equatable {
    public var ruleMark: FlowMark?
    public var comment: String?
    public var isHidden: Bool
    public init(ruleMark: FlowMark? = nil, comment: String? = nil, isHidden: Bool = false) {
        self.ruleMark = ruleMark
        self.comment = comment
        self.isHidden = isHidden
    }
}

public struct ExecuteRecord: Sendable, Equatable {
    public var runID: UUID
    public var executedAt: Date
    public var matches: RuleMatchSummary
    public var baseline, written: ExecuteFieldValues
    public init(runID: UUID, executedAt: Date, matches: RuleMatchSummary, baseline: ExecuteFieldValues, written: ExecuteFieldValues) {
        self.runID = runID
        self.executedAt = executedAt
        self.matches = matches
        self.baseline = baseline
        self.written = written
    }
}

public struct Flow: Identifiable, Sendable, Equatable {
    public let id: Int
    public var startedAt: Date
    public var completedAt: Date? = nil
    public var scheme, method, host, path: String
    public var port: Int
    public var transport: HTTPTransportMetadata = .init()
    public var requestTrailers: [HeaderField] = [], responseTrailers: [HeaderField] = []
    public var requestHeaders: [HeaderField], responseHeaders: [HeaderField] = []
    public var requestBody: BodyRef? = nil, responseBody: BodyRef? = nil
    public var requestBodyTruncated = false, responseBodyTruncated = false, isHidden = false, isPausedAtBreakpoint = false
    public var statusCode: Int? = nil
    public var statusReason: String? = nil, note: String? = nil, comment: String? = nil, clientIP: String? = nil, remoteIP: String? = nil
    public var state: FlowState = .inProgress
    public var client: ClientApp? = nil
    public var bytesSent = 0, bytesReceived = 0
    public var messages: [HTTPMessageBoundary: HTTPMessageSnapshot] = [:]
    public var provenance: FlowProvenance = .unknown
    public var ruleMark: FlowMark? = nil, manualMark: FlowMark? = nil
    public var upstreamCertificate: CertificateSummary? = nil
    public var executeOverlay: ExecuteOverlay? = nil
    public var execute: ExecuteRecord? = nil

    public init(
        id: Int, startedAt: Date = .now, scheme: String, method: String,
        host: String, port: Int, path: String, requestHeaders: [HeaderField] = []
    ) {
        self.id = id
        self.startedAt = startedAt
        self.scheme = scheme
        self.method = method
        self.host = host
        self.port = port
        self.path = path
        self.requestHeaders = requestHeaders
    }

    public func clientVisibleMessage(_ direction: HTTPMessageDirection) -> HTTPMessageSnapshot? {
        let boundary: HTTPMessageBoundary = switch (provenance.isCompose, direction) {
        case (true, .request): .composeSubmitted
        case (true, .response): .composeDelivered
        case (false, .request): .downstreamRequest
        case (false, .response): .downstreamResponse
        }
        return messages[boundary]
    }

    public var url: String {
        if method == "CONNECT" { return "\(host):\(port)" }
        let isDefaultPort = (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
        return "\(scheme)://\(host)\(isDefaultPort ? "" : ":\(port)")\(path)"
    }

    public var duration: TimeInterval? { completedAt.map { $0.timeIntervalSince(startedAt) } }

    public func viewingExecuteOverlay() -> Flow {
        guard let overlay = executeOverlay, !overlay.isEmpty else { return self }
        var copy = self
        let hasBoundaries = !messages.isEmpty
        func putBoundary(_ snapshot: HTTPMessageSnapshot, _ boundary: HTTPMessageBoundary) {
            guard hasBoundaries else { return }
            var shown = snapshot
            shown.boundary = boundary
            copy.messages[boundary] = shown
        }
        if let request = overlay.request {
            if let t = request.target {
                copy.scheme = t.scheme
                copy.method = t.method
                copy.host = t.host
                copy.port = t.port
                copy.path = t.pathAndQuery
            }
            copy.requestHeaders = request.headers
            copy.requestTrailers = request.trailers
            copy.requestBody = request.body?.ref
            copy.requestBodyTruncated = request.bodyState == .truncated
            putBoundary(request, provenance.isCompose ? .composeSubmitted : .downstreamRequest)
        }
        if let response = overlay.response {
            copy.statusCode = response.status
            copy.statusReason = response.reason
            copy.responseHeaders = response.headers
            copy.responseTrailers = response.trailers
            copy.responseBody = response.body?.ref
            copy.responseBodyTruncated = response.bodyState == .truncated
            putBoundary(response, provenance.isCompose ? .composeDelivered : .downstreamResponse)
        }
        return copy
    }
}
