import FlowStore
import Foundation

public enum BodyEncodingChoice: Sendable, Equatable, Hashable, Codable { case unchanged, retainEncodedBytes, removeEncoding }

public struct HTTPBodyDescriptor: Sendable, Equatable {
    public var length: Int64?
    public var complete: Bool
    public var changed: Bool
    public var encodingChoice: BodyEncodingChoice
    public var trailers: [HeaderField]

    public init(length: Int64?, complete: Bool, changed: Bool, encodingChoice: BodyEncodingChoice = .unchanged, trailers: [HeaderField] = []) {
        (self.length, self.complete, self.changed, self.encodingChoice, self.trailers) = (length, complete, changed, encodingChoice, trailers)
    }
}

public struct HTTPMutationError: Error, Equatable, Sendable {
    public enum Code: String, Sendable, Equatable {
        case invalidHeaderName, invalidHeaderValue, protectedHeader, nominatedHeader, headerBlockTooLarge, tooManyHeaderFields
        case invalidMethod, connectNotAllowed, invalidScheme, invalidHost, userinfoNotAllowed, fragmentNotAllowed
        case invalidPort, invalidPath, invalidStatus, invalidReason, invalidContentLength, invalidFraming, bodyIncomplete, encodingChoiceRequired, messageKindMismatch
    }
    public enum Field: Sendable, Equatable {
        case message, method, scheme, host, port, path, status, reason, headers, trailers, body, contentLength, contentEncoding
        case header(name: String), headerValue(name: String), trailer(name: String)
    }
    public var code: Code
    public var field: Field
    public init(code: Code, field: Field) { (self.code, self.field) = (code, field) }
}

public enum HTTPMutationValidator {
    public struct NormalizedMessage: Sendable, Equatable {
        public var head: HTTPMessageHead
        public var trailers: [HeaderField]
    }

    private static let protectedNames: Set<String> = [
        "host", "connection", "proxy-connection", "keep-alive", "upgrade", "te", "transfer-encoding", "content-length", "trailer", "expect",
    ]
    private static let integrityFields: Set<String> = ["content-md5", "digest", "content-digest", "repr-digest"]

    private static func isStaticProtected(_ lo: String, upgrade: Bool) -> Bool {
        lo.hasPrefix(":") || protectedNames.contains(lo) || lo.hasPrefix("proxy-") || (upgrade && lo.hasPrefix("sec-websocket-"))
    }

    public static func validateEdits(_ operations: [HeaderEdit], originalHeaders: [HeaderField], upgradeCandidate: Bool = false) throws {
        let nom = connectionTokens(originalHeaders), upg = upgradeCandidate || isUpgradeCandidate(originalHeaders)
        for op in operations {
            let name = op.name
            if name.isEmpty {
                if case .append = op { throw HTTPMutationError(code: .invalidHeaderName, field: .header(name: name)) }
                if case .addIfMissing = op { throw HTTPMutationError(code: .invalidHeaderName, field: .header(name: name)) }
            } else {
                let lo = name.lowercased(), f = HTTPMutationError.Field.header(name: name)
                if lo.hasPrefix(":") { throw HTTPMutationError(code: .protectedHeader, field: f) }
                guard isToken(name) else { throw HTTPMutationError(code: .invalidHeaderName, field: f) }
                if isStaticProtected(lo, upgrade: upg) { throw HTTPMutationError(code: .protectedHeader, field: f) }
                if nom.contains(lo) { throw HTTPMutationError(code: .nominatedHeader, field: f) }
            }
            if let v = op.value, !isValidValue(v) { throw HTTPMutationError(code: .invalidHeaderValue, field: .headerValue(name: name)) }
        }
    }

    public static func validateEdit(
        original: HTTPMessageHead, edited: HTTPMessageHead, body: HTTPBodyDescriptor,
        upgradeCandidate: Bool = false, limits: RulesLimits = RulesLimits()
    ) throws {
        switch (original, edited) {
        case (.request, .request), (.response, .response): break
        default: throw HTTPMutationError(code: .messageKindMismatch, field: .message)
        }
        let nom = connectionTokens(original.headers), upg = upgradeCandidate || isUpgradeCandidate(original.headers)
        var checked = Set<String>()
        for field in original.headers + edited.headers {
            let lo = field.name.lowercased()
            guard (isStaticProtected(lo, upgrade: upg) || nom.contains(lo)), checked.insert(lo).inserted else { continue }
            guard original.headers.values(for: lo) == edited.headers.values(for: lo) else {
                let spelled = edited.headers.first { $0.name.lowercased() == lo }?.name ?? field.name
                let code: HTTPMutationError.Code = (nom.contains(lo) && !isStaticProtected(lo, upgrade: upg)) ? .nominatedHeader : .protectedHeader
                throw HTTPMutationError(code: code, field: .header(name: spelled))
            }
        }
        try validate(head: edited, body: body, limits: limits)
    }

    package static func validateBodyEdit(original: HTTPMessageHead, edited: HTTPMessageHead, body: HTTPBodyDescriptor, limits: RulesLimits) throws {
        try validateBreakpointHeadBudget(edited, limits: limits)
        let framing: Set<String> = ["content-length", "transfer-encoding", "trailer"]
        let fields = edited.headers.filter { !framing.contains($0.name.lowercased()) } + original.headers.filter { framing.contains($0.name.lowercased()) }
        let reconciled: HTTPMessageHead = switch edited {
        case .request(let t, _): .request(t, headers: fields)
        case .response(let s, let r, _): .response(status: s, reason: r, headers: fields)
        }
        try validateEdit(original: original, edited: reconciled, body: body, limits: limits)
    }

    public static func validate(head: HTTPMessageHead, body: HTTPBodyDescriptor, limits: RulesLimits = RulesLimits()) throws {
        switch head {
        case .request(let target, _):
            guard isToken(target.method) else { throw HTTPMutationError(code: .invalidMethod, field: .method) }
            if target.method.uppercased() == "CONNECT" { throw HTTPMutationError(code: .connectNotAllowed, field: .method) }
            guard ["http", "https"].contains(target.scheme.lowercased()) else { throw HTTPMutationError(code: .invalidScheme, field: .scheme) }
            if let err = hostError(target.host) { throw err }
            guard (1...65_535).contains(target.port) else { throw HTTPMutationError(code: .invalidPort, field: .port) }
            if let err = pathError(target.pathAndQuery, method: target.method) { throw err }
        case .response(let status, let reason, _):
            guard (200...599).contains(status) else { throw HTTPMutationError(code: .invalidStatus, field: .status) }
            if let reason, !isValidValue(reason) { throw HTTPMutationError(code: .invalidReason, field: .reason) }
        }
        try validateBlock(head.headers, trailers: false, limits: limits)
        for f in head.headers where f.name.lowercased() == "connection" {
            for item in f.value.split(separator: ",", omittingEmptySubsequences: false) where !isToken(item.trimmingCharacters(in: .whitespaces)) {
                throw HTTPMutationError(code: .invalidHeaderValue, field: .headerValue(name: f.name))
            }
        }
        let lengths = head.headers.values(for: "Content-Length").flatMap {
            $0.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        }
        for len in lengths where len.isEmpty || !len.utf8.allSatisfy({ (48...57).contains($0) }) || UInt64(len) == nil || len != lengths.first {
            throw HTTPMutationError(code: .invalidContentLength, field: .contentLength)
        }
        if !lengths.isEmpty, !head.headers.values(for: "Transfer-Encoding").isEmpty { throw HTTPMutationError(code: .invalidFraming, field: .contentLength) }
        if let length = body.length, length < 0 { throw HTTPMutationError(code: .invalidContentLength, field: .body) }
        if body.changed, !body.complete { throw HTTPMutationError(code: .bodyIncomplete, field: .body) }
        try validateBlock(body.trailers, trailers: true, limits: limits)
    }

    package static func validateBreakpointHeadBudget(_ head: HTTPMessageHead, limits: RulesLimits = RulesLimits()) throws {
        var bytes = 0
        let meta: [String] = switch head {
        case .request(let t, _): [t.scheme, t.host, String(t.port), t.method, t.pathAndQuery]
        case .response(let s, let r, _): [String(s), r ?? ""]
        }
        for v in meta { try chargeBytes(v.utf8.count, to: &bytes, limit: limits.headerBytes, field: .headers) }
        try validateBlock(head.headers, trailers: false, limits: limits, initialBytes: bytes)
    }

    public static func normalize(head: HTTPMessageHead, body: HTTPBodyDescriptor, limits: RulesLimits = RulesLimits()) throws -> NormalizedMessage {
        guard body.changed else {
            try validate(head: head, body: body, limits: limits)
            return NormalizedMessage(head: head, trailers: body.trailers)
        }
        let hasEnc = head.headers.contains { $0.name.lowercased() == "content-encoding" && BodyContentCodec.hasRealEncoding($0.value) }
        if hasEnc, body.encodingChoice == .unchanged { throw HTTPMutationError(code: .encodingChoiceRequired, field: .contentEncoding) }
        var dropped = integrityFields.union(["trailer", "content-length", "transfer-encoding"])
        if case .response = head { dropped.insert("etag") }
        if body.encodingChoice == .removeEncoding { dropped.insert("content-encoding") }
        let headers = head.headers.filter { !dropped.contains($0.name.lowercased()) }
        let normalized: HTTPMessageHead = switch head {
        case .request(let t, _): .request(t, headers: headers)
        case .response(let s, let r, _): .response(status: s, reason: r, headers: headers)
        }
        var settled = body
        settled.trailers = []
        try validate(head: normalized, body: settled, limits: limits)
        return NormalizedMessage(head: normalized, trailers: [])
    }

    public static func normalizeEdited(head: HTTPMessageHead, body: HTTPBodyDescriptor, limits: RulesLimits = RulesLimits()) throws -> HTTPMessageHead {
        try normalize(head: head, body: body, limits: limits).head
    }

    public static func isUpgradeCandidate(_ headers: [HeaderField]) -> Bool {
        connectionTokens(headers).contains("upgrade") && !headers.values(for: "Upgrade").isEmpty
    }

    package static func guardedFieldCheck(for headers: [HeaderField]) -> (String) -> Bool {
        let nom = connectionTokens(headers), upg = isUpgradeCandidate(headers)
        return {
            let lo = $0.lowercased()
            return isStaticProtected(lo, upgrade: upg) || nom.contains(lo)
        }
    }

    static func isToken(_ text: String) -> Bool { !text.isEmpty && text.utf8.allSatisfy(isTokenByte) }
    static func isTokenByte(_ b: UInt8) -> Bool {
        (48...57).contains(b) || (65...90).contains(b) || (97...122).contains(b)
            || [33, 35, 36, 37, 38, 39, 42, 43, 45, 46, 94, 95, 96, 124, 126].contains(b)
    }
    static func isValidValue(_ text: String) -> Bool { text.utf8.allSatisfy { $0 == 9 || ($0 >= 32 && $0 != 127) } }

    static func validateBlock(_ fields: [HeaderField], trailers: Bool, limits: RulesLimits, initialBytes: Int = 0) throws {
        var bytes = initialBytes, count = 0
        let blockField: HTTPMutationError.Field = trailers ? .trailers : .headers
        for field in fields {
            func fail(_ code: HTTPMutationError.Code, value: Bool = false) -> HTTPMutationError {
                HTTPMutationError(code: code, field: trailers ? .trailer(name: field.name) : (value ? .headerValue(name: field.name) : .header(name: field.name)))
            }
            if field.name.hasPrefix(":") { throw fail(.protectedHeader) }
            guard isToken(field.name) else { throw fail(.invalidHeaderName) }
            guard isValidValue(field.value) else { throw fail(.invalidHeaderValue, value: true) }
            if trailers, protectedNames.contains(field.name.lowercased()) || field.name.lowercased().hasPrefix("proxy-") { throw fail(.protectedHeader) }
            let next = count.addingReportingOverflow(1)
            guard !next.overflow, next.partialValue <= limits.headerFields else { throw HTTPMutationError(code: .tooManyHeaderFields, field: blockField) }
            count = next.partialValue
            try chargeBytes(field.name.utf8.count, to: &bytes, limit: limits.headerBytes, field: blockField)
            try chargeBytes(field.value.utf8.count, to: &bytes, limit: limits.headerBytes, field: blockField)
            try chargeBytes(32, to: &bytes, limit: limits.headerBytes, field: blockField)
        }
    }

    private static func chargeBytes(_ amount: Int, to bytes: inout Int, limit: Int, field: HTTPMutationError.Field) throws {
        let next = bytes.addingReportingOverflow(amount)
        guard !next.overflow, next.partialValue <= limit else { throw HTTPMutationError(code: .headerBlockTooLarge, field: field) }
        bytes = next.partialValue
    }

    static func hostError(_ host: String) -> HTTPMutationError? {
        guard !host.isEmpty else { return HTTPMutationError(code: .invalidHost, field: .host) }
        if host.contains("@") { return HTTPMutationError(code: .userinfoNotAllowed, field: .host) }
        if host.contains("#") { return HTTPMutationError(code: .fragmentNotAllowed, field: .host) }
        if host.contains(":") || host.contains("[") {
            var lit = Substring(host)
            if lit.hasPrefix("["), lit.hasSuffix("]") { lit = lit.dropFirst().dropLast() }
            var addr = in6_addr()
            return inet_pton(AF_INET6, String(lit), &addr) == 1 ? nil : HTTPMutationError(code: .invalidHost, field: .host)
        }
        return host.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_" } ? nil : HTTPMutationError(code: .invalidHost, field: .host)
    }

    static func pathError(_ path: String, method: String) -> HTTPMutationError? {
        if method.uppercased() == "OPTIONS", path == "*" { return nil }
        if path.contains("#") { return HTTPMutationError(code: .fragmentNotAllowed, field: .path) }
        return path.hasPrefix("/") && !path.utf8.contains(where: { $0 <= 32 || $0 == 127 }) ? nil : HTTPMutationError(code: .invalidPath, field: .path)
    }

    private static func connectionTokens(_ headers: [HeaderField]) -> Set<String> {
        Set(headers.values(for: "Connection").flatMap { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() } }.filter { !$0.isEmpty })
    }
}

public enum RequestRouting {
    static func target(original: HTTPMessageTarget, decision: RequestRuleDecision) throws -> HTTPMessageTarget {
        guard case .remote(let remote) = decision.route else { return original }
        if case .preserve = remote.path, original.pathAndQuery == "*" { throw HTTPMutationError(code: .invalidPath, field: .path) }
        let target = remote.target(applyingTo: original)
        try HTTPMutationValidator.validate(head: .request(target, headers: []), body: HTTPBodyDescriptor(length: nil, complete: true, changed: false))
        return target
    }

    public static func sanitizedHeaders(
        _ headers: [HeaderField], from original: HTTPMessageTarget, to target: HTTPMessageTarget,
        preserveCredentials: Bool, explicitCredentialFields: [HeaderField] = []
    ) -> [HeaderField] {
        guard normalized(original) != normalized(target) else { return headers }
        let creds: Set<String> = ["authorization", "cookie", "origin", "referer"]
        var removed: Set<String> = ["host", "proxy-authorization"]
        if !sameOrigin(original, target), !preserveCredentials { removed.formUnion(creds) }
        return headers.filter { f in
            let n = f.name.lowercased()
            guard removed.contains(n) else { return true }
            return creds.contains(n) && explicitCredentialFields.contains { $0.name.lowercased() == n && $0.value == f.value }
        }
    }

    public static func sameOrigin(_ a: HTTPMessageTarget, _ b: HTTPMessageTarget) -> Bool {
        let a = normalized(a), b = normalized(b)
        return a.scheme == b.scheme && a.host == b.host && a.port == b.port
    }

    static func normalized(_ t: HTTPMessageTarget) -> HTTPMessageTarget {
        var h = Substring(t.host)
        if h.hasPrefix("["), h.hasSuffix("]") { h = h.dropFirst().dropLast() }
        return HTTPMessageTarget(scheme: t.scheme.lowercased(), host: h.lowercased(), port: t.port, method: t.method, pathAndQuery: t.pathAndQuery)
    }
}

public enum NoCaching {
    public static let requestEdits: [HeaderEdit] = [
        .remove(name: "If-None-Match"), .remove(name: "If-Modified-Since"),
        .set(name: "Cache-Control", value: "no-cache"), .set(name: "Pragma", value: "no-cache"),
    ]
    public static let responseEdits: [HeaderEdit] = [
        .remove(name: "ETag"), .remove(name: "Last-Modified"), .remove(name: "Expires"),
        .set(name: "Cache-Control", value: "no-cache, no-store"), .set(name: "Expires", value: "0"),
    ]

    public static func apply(
        _ headers: [HeaderField], direction: HTTPMessageDirection, status: Int? = nil,
        upgradeCandidate: Bool, limits: RulesLimits = RulesLimits()
    ) throws -> [HeaderField] {
        if upgradeCandidate || (direction == .response && status == 101) { return headers }
        let edits = direction == .request ? requestEdits : responseEdits
        try HTTPMutationValidator.validateEdits(edits, originalHeaders: headers, upgradeCandidate: false)
        let result = headers.applying(edits)
        try HTTPMutationValidator.validateBlock(result, trailers: false, limits: limits)
        return result
    }
}
