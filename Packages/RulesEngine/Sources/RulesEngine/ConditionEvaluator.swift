import CBodyCodec
import FlowStore
import Foundation

public enum ConditionSide: Sendable { case request, response, both, neither }
public enum ConditionFieldGroup: Sendable, CaseIterable { case common, request, response, connection, afterCompletion, other }
public enum ConditionValueKind: Sendable, Equatable { case none, text, number, date, bool, choice([String]) }
public enum CertificateFieldKind: String, Sendable, Equatable { case validity, number, date, text }
public enum CertificateFieldValue: Sendable, Equatable { case text(String), number(Int), date(Date), bool(Bool), unknown }

private func caseInsensitiveEnum<E: CaseIterable & RawRepresentable>(_ key: String, as _: E.Type) -> E? where E.RawValue == String {
    let lo = key.lowercased()
    return E.allCases.first { $0.rawValue.lowercased() == lo }
}

public enum CertificateField: String, CaseIterable, Sendable {
    case friendlyName, version, serialNumber, expirationDate, validity, issueDate
    case signature, publicKey, sha1Fingerprint, sha256Fingerprint
    case issuerCommonName, issuerCountry, issuerOrganization
    case subjectCommonName, subjectAlternativeName, subjectCountry, subjectOrganization

    public static let `default`: CertificateField = .friendlyName
    public init?(conditionKey: String) {
        guard let hit = caseInsensitiveEnum(conditionKey, as: Self.self) else { return nil }
        self = hit
    }

    public var group: Int {
        switch self {
        case .friendlyName, .version, .serialNumber: 0
        case .expirationDate, .validity, .issueDate: 1
        case .signature, .publicKey, .sha1Fingerprint, .sha256Fingerprint: 2
        case .issuerCommonName, .issuerCountry, .issuerOrganization: 3
        case .subjectCommonName, .subjectAlternativeName, .subjectCountry, .subjectOrganization: 4
        }
    }

    public var valueKind: CertificateFieldKind {
        self == .validity ? .validity : self == .version ? .number : (self == .expirationDate || self == .issueDate) ? .date : .text
    }

    public func value(in cert: CertificateSummary, now: Date) -> CertificateFieldValue {
        switch self {
        case .friendlyName: .text("")
        case .version: cert.version.map(CertificateFieldValue.number) ?? .unknown
        case .serialNumber: .text(cert.serialNumber)
        case .expirationDate: .date(cert.notAfter)
        case .validity: .bool(cert.isTrusted != false && cert.notBefore <= now && now <= cert.notAfter)
        case .issueDate: .date(cert.notBefore)
        case .signature: cert.signature.isEmpty ? .unknown : .text(cert.signature)
        case .publicKey: cert.publicKey.isEmpty ? .unknown : .text(cert.publicKey)
        case .sha1Fingerprint: cert.sha1Fingerprint.isEmpty ? .unknown : .text(cert.sha1Fingerprint)
        case .sha256Fingerprint: .text(cert.sha256Fingerprint)
        case .issuerCommonName: .text(cert.issuerCommonName)
        case .issuerCountry: .text(cert.issuerCountry)
        case .issuerOrganization: .text(cert.issuerOrganization)
        case .subjectCommonName: .text(cert.subjectCommonName)
        case .subjectAlternativeName: .text(cert.subjectAlternativeNames.joined(separator: ", "))
        case .subjectCountry: .text(cert.subjectCountry)
        case .subjectOrganization: .text(cert.subjectOrganization)
        }
    }

    public func textCandidates(in cert: CertificateSummary) -> [String] {
        guard valueKind == .text else { return [] }
        if self == .subjectAlternativeName { return cert.subjectAlternativeNames }
        if case .text(let t) = value(in: cert, now: .distantPast) { return [t] }
        return []
    }
}

public enum LegacyCertificateKey: String, CaseIterable, Sendable {
    case subject, issuer, serialNumber, sha256Fingerprint, notBefore, notAfter

    public init?(conditionKey: String) {
        guard let hit = caseInsensitiveEnum(conditionKey, as: Self.self) else { return nil }
        self = hit
    }

    public var field: CertificateField? {
        switch self {
        case .subject, .issuer: nil
        case .serialNumber: .serialNumber
        case .sha256Fingerprint: .sha256Fingerprint
        case .notBefore: .issueDate
        case .notAfter: .expirationDate
        }
    }

    public func text(in cert: CertificateSummary) -> String {
        switch self {
        case .subject: cert.subject
        case .issuer: cert.issuer
        case .serialNumber: cert.serialNumber
        case .sha256Fingerprint: cert.sha256Fingerprint
        case .notBefore: cert.notBefore.formatted(.iso8601)
        case .notAfter: cert.notAfter.formatted(.iso8601)
        }
    }
}

extension ConditionField {
    public static let legacySessionStates = ["completed", "failed", "tunnel"]
    private static let keyFields: Set<ConditionField> = [.requestHeader, .responseHeader, .requestCookie, .responseCookie, .cookie]
    private static let numericFields: Set<ConditionField> = [.port, .statusCode, .requestBodySize, .responseBodySize, .durationMs]

    public var side: ConditionSide {
        switch self {
        case .allSessions, .durationMs, .rulesModified, .comment, .sessionState: .neither
        case .url, .scheme, .host, .port, .method, .path, .appProtocol, .cookie, .tlsVersion, .magicString: .both
        case .statusCode, .responseHeader, .responseCookie, .responseBody, .responseBodySize, .upstreamHTTPVersion,
            .upstreamTLSVersion, .certificate, .remoteIP: .response
        default: .request
        }
    }

    public var group: ConditionFieldGroup {
        switch self {
        case .allSessions, .url, .scheme, .host, .port, .method, .path, .statusCode: .common
        case .queryString, .pathAndQuery, .queryParam, .requestHeader, .requestCookie, .requestBody, .requestBodySize,
            .requestTime, .requestDate, .cookie: .request
        case .responseHeader, .responseCookie, .responseBody: .response
        case .responseBodySize, .sessionState, .durationMs: .afterCompletion
        case .rulesModified, .comment, .magicString: .other
        default: .connection
        }
    }

    public var takesName: Bool { Self.keyFields.contains(self) || self == .queryParam || self == .certificate || self == .clientApp }
    public var nameIsOptional: Bool { Self.keyFields.contains(self) || self == .clientApp }
    public var hasKeyCaseOption: Bool { Self.keyFields.contains(self) }
    public var legacyNameCaseSensitive: Bool { self == .requestCookie || self == .responseCookie }
    public var isLegacyField: Bool { [.allSessions, .scheme, .host, .port, .method, .pathAndQuery, .statusCode].contains(self) }

    public func valueKind(name: String?) -> ConditionValueKind {
        if Self.numericFields.contains(self) { return .number }
        switch self {
        case .allSessions: return .none
        case .scheme: return .choice(["https", "http"])
        case .clientApp: return name == "pid" ? .number : .text
        case .requestDate: return .date
        case .rulesModified: return .bool
        case .sessionState: return .choice(["opened", "closed", "paused"])
        case .appProtocol: return .choice(["http", "websocket", "rpc", "grpc", "sse", "socketio"])
        case .certificate:
            switch name.flatMap(CertificateField.init(conditionKey:))?.valueKind {
            case .validity?: return .choice(["valid", "invalid"])
            case .number?: return .number
            case .date?: return .date
            case .text?, nil: return .text
            }
        default: return .text
        }
    }

    func acceptedChoices(name: String?) -> [String] {
        if self == .clientHTTPVersion || self == .upstreamHTTPVersion { return ["h1", "h2"] }
        if self == .sessionState { return ["opened", "closed", "paused"] + Self.legacySessionStates }
        if case .choice(let offered) = valueKind(name: name) { return offered }
        return []
    }

    public static func allowedNames(for field: ConditionField) -> [String]? {
        if field == .clientApp { return ["name", "path", "pid"] }
        guard field == .certificate else { return nil }
        return CertificateField.allCases.map(\.rawValue)
            + LegacyCertificateKey.allCases.map(\.rawValue).filter { CertificateField(conditionKey: $0) == nil }
    }
}

extension ConditionOperator {
    public var isLegacyOnly: Bool { self == .hostPattern || self == .wildcard || self == .regexWhole }
    private static let textSet: [[ConditionOperator]] = [[.equals, .notEquals], [.contains, .notContains], [.startsWith, .endsWith], [.isEmpty, .isNotEmpty], [.regex]]
    private static let kvSet: [[ConditionOperator]] = [[.equals, .notEquals], [.contains, .notContains], [.startsWith, .endsWith], [.isEmpty, .isNotEmpty], [.exists, .doesNotExist], [.regex]]
    private static let numSet: [[ConditionOperator]] = [[.equals, .notEquals], [.greaterOrEqual, .greaterThan], [.lessOrEqual, .lessThan], [.isEmpty, .isNotEmpty], [.regex]]
    private static let dateSet: [[ConditionOperator]] = [[.equals, .notEquals], [.afterOrEqual, .after], [.beforeOrEqual, .before], [.isEmpty, .isNotEmpty]]

    public static func fiddlerOperators(for field: ConditionField, name: String?) -> [[ConditionOperator]] {
        if field == .allSessions || field == .magicString { return [] }
        if field.hasKeyCaseOption { return kvSet }
        switch field.valueKind(name: name) {
        case .none: return []
        case .choice, .bool: return [[.equals]]
        case .number: return numSet
        case .date: return dateSet
        case .text: return textSet
        }
    }

    public static func defaultOperator(for field: ConditionField, name: String?) -> ConditionOperator {
        fiddlerOperators(for: field, name: name).joined().contains(.contains) || field == .magicString ? .contains : .equals
    }

    public static func allowed(for field: ConditionField, name: String?) -> [ConditionOperator] {
        let cur = fiddlerOperators(for: field, name: name).flatMap { $0 }
        if cur.isEmpty { return field == .magicString ? [.contains] : [] }
        let legacy: [ConditionOperator] = switch field.valueKind(name: name) {
        case .none: []
        case .text: [.equals, .notEquals, .contains, .notContains, .startsWith, .endsWith, .isEmpty, .isNotEmpty, .regex]
        case .number: [.equals, .notEquals, .greaterThan, .greaterOrEqual, .lessThan, .lessOrEqual, .inRange] + (field == .statusCode ? [.contains, .startsWith, .regex] : [])
        case .date: [.equals, .notEquals, .before, .after, .inRange]
        case .bool, .choice: [.equals, .notEquals]
        }
        return cur + legacy.filter { !cur.contains($0) }
    }

    public static func isLegacyForField(_ op: ConditionOperator, field: ConditionField, name: String?) -> Bool {
        let cur = fiddlerOperators(for: field, name: name).flatMap { $0 }
        return !cur.isEmpty && !cur.contains(op) && allowed(for: field, name: name).contains(op)
    }
}

extension ConditionRow {
    var runsMagicStringRegex: Bool { field == .magicString && MagicStringCondition.parse(value)?.usesRegex == true }

    public var knowablePoint: EvaluationPoint {
        if field == .appProtocol, value.lowercased() == "sse" { return .response }
        if field == .sessionState { return ["opened", "paused"].contains(value.lowercased()) ? .request : .completion }
        return field.knowablePoint
    }

    public enum EvaluationPath: Sendable, Equatable { case legacy(RuleMatcher), current }
    public var evaluationPath: EvaluationPath { if case .matcher(let m) = legacyReading { .legacy(m) } else { .current } }
}

enum ConditionValues {
    static func wholeNumber(_ text: String) -> Int? {
        let b = text.utf8
        guard !b.isEmpty, b.count <= 18, b.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
        return b.reduce(0) { $0 * 10 + Int($1 - 0x30) }
    }

    static func numberRange(_ text: String) -> ClosedRange<Int>? {
        let p = text.split(separator: "-", omittingEmptySubsequences: false)
        guard p.count == 2, let lo = wholeNumber(String(p[0])), let hi = wholeNumber(String(p[1])), lo <= hi else { return nil }
        return lo...hi
    }

    static func day(_ text: String, timeZone: TimeZone) -> DateInterval? {
        let b = Array(text.utf8)
        guard b.count == 10, b[4] == 0x2D, b[7] == 0x2D,
            let y = wholeNumber(String(decoding: b[0..<4], as: UTF8.self)),
            let m = wholeNumber(String(decoding: b[5..<7], as: UTF8.self)),
            let d = wholeNumber(String(decoding: b[8..<10], as: UTF8.self)), y >= 1
        else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let comps = DateComponents(year: y, month: m, day: d)
        guard let start = cal.date(from: comps), cal.dateComponents([.year, .month, .day], from: start) == comps,
            let end = cal.date(byAdding: .day, value: 1, to: start)
        else { return nil }
        return DateInterval(start: start, end: end)
    }

    static func dayRange(_ text: String, timeZone: TimeZone) -> DateInterval? {
        let p = text.components(separatedBy: "..")
        guard p.count == 2, let a = day(p[0], timeZone: timeZone), let b = day(p[1], timeZone: timeZone), a.start <= b.start else { return nil }
        return DateInterval(start: a.start, end: b.end)
    }
}

enum TextComparison {
    @inline(__always) static func asciiLower(_ byte: UInt8) -> UInt8 { (byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte }
    @inline(__always) static func isASCII(_ s: String) -> Bool { withUTF8Bytes(s) { !$0.contains(where: { $0 >= 0x80 }) } }
    @inline(__always) static func asciiLowercasedBytes(_ s: String) -> [UInt8] { withUTF8Bytes(s) { $0.map(asciiLower) } }

    @inline(__always)
    static func withUTF8Bytes<R>(_ s: String, _ body: (UnsafeBufferPointer<UInt8>) throws -> R) rethrows -> R {
        if let r = try s.utf8.withContiguousStorageIfAvailable(body) { return r }
        var copy = s
        return try copy.withUTF8(body)
    }

    static func test(_ op: ConditionOperator, actual: String, expected: String, caseSensitive: Bool) -> Bool {
        switch op {
        case .isEmpty: actual.isEmpty
        case .isNotEmpty: !actual.isEmpty
        case .equals: equals(actual, expected, cs: caseSensitive)
        case .notEquals: !equals(actual, expected, cs: caseSensitive)
        case .contains: contains(actual, expected, cs: caseSensitive)
        case .notContains: !contains(actual, expected, cs: caseSensitive)
        case .startsWith: affix(actual, expected, end: false, cs: caseSensitive)
        case .endsWith: affix(actual, expected, end: true, cs: caseSensitive)
        default: false
        }
    }

    private static func contains(_ a: String, _ e: String, cs: Bool) -> Bool {
        if e.isEmpty { return true }
        if !cs && isASCII(e) {
            let n = asciiLowercasedBytes(e)
            return withUTF8Bytes(a) { h in n.count <= h.count && n.withUnsafeBufferPointer { pw_simd_find(h.baseAddress, h.count, $0.baseAddress, $0.count, 1) >= 0 } }
        }
        let hs = cs ? a : a.lowercased(), ns = cs ? e : e.lowercased()
        return withUTF8Bytes(hs) { h in withUTF8Bytes(ns) { n in n.count <= h.count && pw_simd_find(h.baseAddress, h.count, n.baseAddress, n.count, 0) >= 0 } }
    }

    private static func equals(_ a: String, _ e: String, cs: Bool) -> Bool {
        cs ? a.utf8.elementsEqual(e.utf8) : a.lowercased().utf8.elementsEqual(e.lowercased().utf8)
    }

    private static func affix(_ a: String, _ e: String, end: Bool, cs: Bool) -> Bool {
        if e.isEmpty { return true }
        let l = Array((cs ? a : a.lowercased()).utf8), r = Array((cs ? e : e.lowercased()).utf8)
        guard r.count <= l.count else { return false }
        return end ? l[(l.count - r.count)...].elementsEqual(r) : l.prefix(r.count).elementsEqual(r)
    }
}

enum NumberComparison {
    static func test(_ op: ConditionOperator, actual: Int, expected: String) -> Bool? {
        if op == .inRange { return ConditionValues.numberRange(expected).map { $0.contains(actual) } }
        guard let n = ConditionValues.wholeNumber(expected) else { return nil }
        switch op {
        case .equals: return actual == n
        case .notEquals: return actual != n
        case .greaterThan: return actual > n
        case .greaterOrEqual: return actual >= n
        case .lessThan: return actual < n
        case .lessOrEqual: return actual <= n
        default: return nil
        }
    }
}

enum DateComparison {
    static func test(_ op: ConditionOperator, actual: Date, expected: String, timeZone: TimeZone) -> Bool? {
        if op == .inRange { return ConditionValues.dayRange(expected, timeZone: timeZone).map { actual >= $0.start && actual < $0.end } }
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

enum MessageFields {
    static func header(_ name: String, in headers: [HeaderField]) -> String? { headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value }
    static func cookie(_ name: String, inRequestHeaders headers: [HeaderField]) -> String? { cookieValues(name, inRequestHeaders: headers, nameCaseSensitive: true).first }
    static func setCookie(_ name: String, inResponseHeaders headers: [HeaderField]) -> String? { setCookieValues(name, inResponseHeaders: headers, nameCaseSensitive: true).first }
    private static func namesMatch(_ a: String, _ w: String?, cs: Bool) -> Bool { w.map { cs ? a == $0 : a.caseInsensitiveCompare($0) == .orderedSame } ?? true }

    static func headerValues(_ name: String?, in headers: [HeaderField], nameCaseSensitive: Bool) -> [String] {
        headers.filter { namesMatch($0.name, name, cs: nameCaseSensitive) }.map(\.value)
    }

    private static func pairValue(_ pair: Substring, name: String?, cs: Bool) -> String? {
        let t = pair.drop { $0 == " " || $0 == "\t" }
        guard let eq = t.firstIndex(of: "="), namesMatch(String(t[..<eq]), name, cs: cs) else { return nil }
        return String(t[t.index(after: eq)...])
    }

    static func cookieValues(_ name: String?, inRequestHeaders headers: [HeaderField], nameCaseSensitive: Bool) -> [String] {
        headers.filter { $0.name.caseInsensitiveCompare("Cookie") == .orderedSame }
            .flatMap { $0.value.split(separator: ";").compactMap { pairValue($0, name: name, cs: nameCaseSensitive) } }
    }

    static func setCookieValues(_ name: String?, inResponseHeaders headers: [HeaderField], nameCaseSensitive: Bool) -> [String] {
        headers.filter { $0.name.caseInsensitiveCompare("Set-Cookie") == .orderedSame }.compactMap {
            $0.value.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first.flatMap { pairValue($0, name: name, cs: nameCaseSensitive) }
        }
    }

    static func queryParam(_ name: String, inPathAndQuery pq: String) -> String? {
        for pair in queryString(of: pq).split(separator: "&", omittingEmptySubsequences: true) {
            let p = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false), k = String(p[0])
            guard (k.removingPercentEncoding ?? k) == name else { continue }
            return p.count == 2 ? (String(p[1]).removingPercentEncoding ?? String(p[1])) : ""
        }
        return nil
    }

    static func path(of pq: String) -> String { String(pq[..<(pq.firstIndex(where: { $0 == "?" || $0 == "#" }) ?? pq.endIndex)]) }
    static func queryString(of pq: String) -> String {
        guard let q = pq.firstIndex(of: "?") else { return "" }
        let rest = pq[pq.index(after: q)...]
        return String(rest[..<(rest.firstIndex(of: "#") ?? rest.endIndex)])
    }

    static func appProtocol(requestHeaders: [HeaderField], target: HTTPMessageTarget, responseHeaders: [HeaderField]?) -> String {
        func hasTok(_ h: String, _ tok: String) -> Bool {
            requestHeaders.contains { $0.name.caseInsensitiveCompare(h) == .orderedSame && $0.value.split(separator: ",").contains { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t")).caseInsensitiveCompare(tok) == .orderedSame } }
        }
        if hasTok("Upgrade", "websocket") && hasTok("Connection", "upgrade") { return "websocket" }
        if path(of: target.pathAndQuery).hasPrefix("/socket.io/") { return "socketio" }
        if header("Content-Type", in: requestHeaders)?.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("application/grpc") == true { return "grpc" }
        if isRPC(requestHeaders: requestHeaders, responseHeaders: responseHeaders) { return "rpc" }
        if let rh = responseHeaders, BodyTextCodec.mediaType(header("Content-Type", in: rh)) == "text/event-stream" { return "sse" }
        return "http"
    }

    static func isRPC(requestHeaders: [HeaderField], responseHeaders: [HeaderField]?) -> Bool {
        if header("Connect-Protocol-Version", in: requestHeaders) != nil || header("SOAPAction", in: requestHeaders) != nil { return true }
        let rpcTypes: Set<String> = ["application/json-rpc", "application/x-thrift", "application/x-protobuf", "application/protobuf", "application/soap+xml"]
        return [requestHeaders, responseHeaders ?? []].contains { hs in
            guard let m = BodyTextCodec.mediaType(header("Content-Type", in: hs)) else { return false }
            return rpcTypes.contains(m) || m.hasPrefix("application/vnd.apache.thrift.") || m.hasPrefix("application/connect+")
        }
    }

    static func httpVersionLabel(_ v: HTTPWireVersion) -> String { v == .http2 ? "h2" : "h1" }
    static func httpVersionText(_ v: HTTPWireVersion) -> String { v == .http1_0 ? "HTTP/1.0" : v == .http1_1 ? "HTTP/1.1" : "HTTP/2" }
}

public struct MagicStringCondition: Sendable, Equatable {
    public enum Test: Sendable, Equatable { case all, contains(String), exact(String), notContains(String), regex(String), header(name: String, value: String?) }
    public var method: String?
    public var test: Test
    public init(method: String? = nil, test: Test) { (self.method, self.test) = (method, test) }
    public var usesRegex: Bool { if case .regex = test { true } else { false } }
    public var regexPattern: String? { if case .regex(let p) = test { p } else { nil } }

    public static func parse(_ written: String) -> MagicStringCondition? {
        let text = written.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        func strip(_ kw: String, from s: Substring) -> Substring? {
            guard s.utf8.count >= kw.utf8.count, s.utf8.prefix(kw.utf8.count).elementsEqual(kw.utf8, by: { TextComparison.asciiLower($0) == TextComparison.asciiLower($1) }) else { return nil }
            return Substring(s.utf8.dropFirst(kw.utf8.count))
        }
        var rest = Substring(text), method: String?
        if let after = strip("METHOD:", from: rest) {
            let name = after.prefix { $0 != " " }
            guard !name.isEmpty, name.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || $0 == 0x2D || $0 == 0x5F || $0 == 0x2E }) else { return nil }
            method = name.uppercased()
            rest = after.dropFirst(name.count).drop { $0 == " " }
            if rest.isEmpty { return MagicStringCondition(method: method, test: .all) }
        }
        let test: Test?
        if rest == "*" { test = .all }
        else if let a = strip("EXACT:", from: rest) { test = a.isEmpty ? nil : .exact(String(a)) }
        else if let a = strip("NOT:", from: rest) { test = a.isEmpty ? nil : .notContains(String(a)) }
        else if let a = strip("REGEX:", from: rest) { test = a.isEmpty ? nil : .regex(String(a)) }
        else if let a = strip("HEADER:", from: rest) {
            if let eq = a.firstIndex(of: "=") { test = eq == a.startIndex ? nil : .header(name: String(a[..<eq]), value: String(a[a.index(after: eq)...])) }
            else { test = a.isEmpty ? nil : .header(name: String(a), value: nil) }
        } else { test = rest.isEmpty ? nil : .contains(String(rest)) }
        return test.map { MagicStringCondition(method: method, test: $0) }
    }
}

enum ConditionEvaluator {
    private enum RowResult { case matched, noMatch, unknown(RuleOutcomeCode?), problem(RuleMatchResult), unreadable }
    private enum FieldValue { case text(String), number(Int), date(Date), bool(Bool), choice(String), multi([String], present: Bool), unknown(RuleOutcomeCode?), unreadable }

    static func evaluate(_ group: ConditionGroup, _ input: ConditionInput, allowance: RegexAllowance, cache: PatternCache, limits: RulesLimits = RulesLimits()) -> ConditionVerdict {
        guard !group.rows.isEmpty else { return ConditionVerdict(result: .matched) }
        var notes: [RuleOutcomeCode] = []
        for expensivePass in [false, true] {
            for row in group.rows where isExpensive(row) == expensivePass {
                switch evaluate(row, input, allowance: allowance, cache: cache, limits: limits) {
                case .unreadable: return ConditionVerdict(result: .noMatch, notes: notes)
                case .problem(let p): return ConditionVerdict(result: p, notes: notes)
                case .matched:
                    if group.mode == .any { return ConditionVerdict(result: .matched) }
                    if group.mode == .none { return ConditionVerdict(result: .noMatch, notes: notes) }
                case .noMatch: if group.mode == .all { return ConditionVerdict(result: .noMatch, notes: notes) }
                case .unknown(let code):
                    if let code, !notes.contains(code) { notes.append(code) }
                    if group.mode != .any { return ConditionVerdict(result: .noMatch, notes: notes) }
                }
            }
        }
        return ConditionVerdict(result: group.mode == .any ? .noMatch : .matched, notes: notes)
    }

    static func mayMatch(_ group: ConditionGroup, _ input: ConditionInput, cache: PatternCache, through point: EvaluationPoint = .request) -> Bool {
        guard !group.rows.isEmpty else { return true }
        var possible = false
        for row in group.rows {
            let answer: Bool?
            if row.field == .requestBody || row.field == .responseBody || row.op == .regex || row.op == .regexWhole
                || row.runsMagicStringRegex || row.knowablePoint > point { answer = nil }
            else {
                switch evaluate(row, input, allowance: RegexAllowance(), cache: cache, limits: RulesLimits()) {
                case .matched: answer = true
                case .noMatch: answer = false
                default: answer = nil
                }
            }
            switch (group.mode, answer) {
            case (.all, false?), (.none, true?): return false
            case (.any, true?), (.any, nil): possible = true
            default: break
            }
        }
        return group.mode != .any || possible
    }

    private static func isExpensive(_ r: ConditionRow) -> Bool {
        r.op == .regex || r.op == .regexWhole || r.field == .requestBody || r.field == .responseBody || r.runsMagicStringRegex
    }

    private static func evaluate(_ row: ConditionRow, _ input: ConditionInput, allowance: RegexAllowance, cache: PatternCache, limits: RulesLimits) -> RowResult {
        if row.isLegacyNeverMatching { return .unreadable }
        if case .legacy(let m) = row.evaluationPath {
            switch m.evaluate(input.target, status: input.response?.status, cache: cache) {
            case .matched: return .matched
            case .noMatch: return .noMatch
            case let p: return .problem(p)
            }
        }
        if row.field == .magicString { return magicString(row, input, allowance: allowance, cache: cache) }
        let name = (row.name?.isEmpty ?? true) ? nil : row.name
        guard ConditionOperator.allowed(for: row.field, name: name).contains(row.op) else { return .unreadable }
        if row.field == .requestBody || row.field == .responseBody,
            case .evaluated(let report) = (row.field == .requestBody ? input.requestBody : input.responseBody)
        {
            return evalPrecomputedBody(row, report: report)
        }
        let val = value(of: row, name: name, input)
        if (row.op == .isEmpty || row.op == .isNotEmpty), case .number = row.field.valueKind(name: name) {
            switch val {
            case .unknown(let c) where c != .appUnknown: return row.op == .isEmpty ? .matched : .noMatch
            case .unknown(let c): return .unknown(c)
            case .unreadable: return .unreadable
            default: return row.op == .isEmpty ? .noMatch : .matched
            }
        }
        switch val {
        case .unknown(let c): return .unknown(c)
        case .unreadable: return .unreadable
        case .multi(let vals, let present): return compareMulti(row, values: vals, present: present, allowance: allowance, cache: cache)
        case .text(let text):
            if (row.field == .requestBody || row.field == .responseBody), row.op == .regex {
                guard let pat = try? cache.bodyRegex(row.value, caseInsensitive: !row.caseSensitive) else { return .unreadable }
                return mapRegex(pat.matchesBody(text, maxInputBytes: limits.conditionBodyBytes, maxDuration: input.bodyRegexLimit))
            }
            return compare(row, text: text, allowance: allowance, cache: cache)
        case .number(let n):
            if [.contains, .startsWith, .regex].contains(row.op) { return compare(row, text: String(n), allowance: allowance, cache: cache) }
            return answer(NumberComparison.test(row.op, actual: n, expected: row.value))
        case .date(let d):
            return row.op == .isEmpty ? .noMatch : row.op == .isNotEmpty ? .matched : answer(DateComparison.test(row.op, actual: d, expected: row.value, timeZone: input.facts.timeZone))
        case .bool(let b):
            guard let exp = row.value.lowercased() == "true" ? true : (row.value.lowercased() == "false" ? false : nil) else { return .unreadable }
            return answer(row.op == .equals ? (b == exp) : (row.op == .notEquals ? (b != exp) : nil))
        case .choice(let actual):
            let exp = row.value.lowercased()
            guard row.field.acceptedChoices(name: name).contains(exp) else { return .unreadable }
            return answer(row.op == .equals ? (actual.lowercased() == exp) : (row.op == .notEquals ? (actual.lowercased() != exp) : nil))
        }
    }

    private static func magicString(_ row: ConditionRow, _ input: ConditionInput, allowance: RegexAllowance, cache: PatternCache) -> RowResult {
        guard let c = MagicStringCondition.parse(row.value) else { return .unreadable }
        if let m = c.method, input.target.method.uppercased() != m { return .noMatch }
        let url = input.target.url
        switch c.test {
        case .all: return .matched
        case .contains(let t): return TextComparison.test(.contains, actual: url, expected: t, caseSensitive: false) ? .matched : .noMatch
        case .exact(let t): return TextComparison.test(.equals, actual: url, expected: t, caseSensitive: true) ? .matched : .noMatch
        case .notContains(let t): return TextComparison.test(.notContains, actual: url, expected: t, caseSensitive: false) ? .matched : .noMatch
        case .regex(let p): return compare(ConditionRow(field: .url, op: .regex, value: p), text: url, allowance: allowance, cache: cache)
        case .header(let n, let v):
            let vals = MessageFields.headerValues(n, in: input.requestHeaders, nameCaseSensitive: false)
            guard let v else { return vals.isEmpty ? .noMatch : .matched }
            return vals.contains { TextComparison.test(.contains, actual: $0, expected: v, caseSensitive: false) } ? .matched : .noMatch
        }
    }

    private static func compareMulti(_ row: ConditionRow, values: [String], present: Bool, allowance: RegexAllowance, cache: PatternCache) -> RowResult {
        if row.op == .exists { return present ? .matched : .noMatch }
        if row.op == .doesNotExist { return present ? .noMatch : .matched }
        var pos = row
        if row.op == .notEquals { pos.op = .equals } else if row.op == .notContains { pos.op = .contains }
        var any = false
        for text in values {
            switch compare(pos, text: text, allowance: allowance, cache: cache) {
            case .matched: any = true
            case .noMatch: break
            case let other: return other
            }
            if any { break }
        }
        return (pos.op == row.op ? any : !any) ? .matched : .noMatch
    }

    private static func compare(_ row: ConditionRow, text: String, allowance: RegexAllowance, cache: PatternCache) -> RowResult {
        guard row.op == .regex else { return TextComparison.test(row.op, actual: text, expected: row.value, caseSensitive: row.caseSensitive) ? .matched : .noMatch }
        guard let pat = try? cache.regex(row.value, mode: .find, caseInsensitive: !row.caseSensitive) else { return .unreadable }
        return mapRegex(pat.matches(text, allowance: allowance))
    }

    private static func mapRegex(_ r: RegexMatchResult) -> RowResult {
        switch r {
        case .matched: .matched
        case .noMatch, .inputTooLong: .noMatch
        case .timedOut: .problem(.patternTimedOut)
        case .disabled: .problem(.patternDisabled)
        }
    }

    private static func evalPrecomputedBody(_ row: ConditionRow, report: BodyPredicateReport) -> RowResult {
        guard let key = BodyPredicateKey(row: row) else { return .unreadable }
        guard let res = report.results[key] else { return .unknown(nil) }
        let neg = row.op == .notContains || row.op == .notEquals || row.op == .isNotEmpty
        switch res {
        case .matched: return neg ? .noMatch : .matched
        case .noMatch: return neg ? .matched : .noMatch
        case .timedOut: return .problem(.patternTimedOut)
        case .disabled: return .problem(.patternDisabled)
        case .unreadable: return .unreadable
        }
    }

    private static func answer(_ b: Bool?) -> RowResult { b.map { $0 ? .matched : .noMatch } ?? .unreadable }
    private static func multi(_ vals: [String]) -> FieldValue { .multi(vals.isEmpty ? [""] : vals, present: !vals.isEmpty) }

    private static func value(of row: ConditionRow, name: String?, _ input: ConditionInput) -> FieldValue {
        let t = input.target, f = input.facts, cs = row.effectiveNameCaseSensitive
        switch row.field {
        case .allSessions, .magicString: return .unreadable
        case .url: return .text(t.url)
        case .host:
            let n = HostPattern.normalize(t.host)
            return .text(RuleMatcher.canonicalIPv6(n) ?? n)
        case .port: return .number(t.port)
        case .scheme: return .choice(t.scheme)
        case .method: return .text(t.method)
        case .path: return .text(MessageFields.path(of: t.pathAndQuery))
        case .queryString: return .text(MessageFields.queryString(of: t.pathAndQuery))
        case .pathAndQuery: return .text(t.pathAndQuery)
        case .queryParam: return name.map { .text(MessageFields.queryParam($0, inPathAndQuery: t.pathAndQuery) ?? "") } ?? .unreadable
        case .requestHeader: return multi(MessageFields.headerValues(name, in: input.requestHeaders, nameCaseSensitive: cs))
        case .requestCookie: return multi(MessageFields.cookieValues(name, inRequestHeaders: input.requestHeaders, nameCaseSensitive: cs))
        case .responseHeader: return input.response.map { multi(MessageFields.headerValues(name, in: $0.headers, nameCaseSensitive: cs)) } ?? .unknown(nil)
        case .responseCookie: return input.response.map { multi(MessageFields.setCookieValues(name, inResponseHeaders: $0.headers, nameCaseSensitive: cs)) } ?? .unknown(nil)
        case .cookie:
            guard let r = input.response else { return .unknown(nil) }
            return multi(MessageFields.cookieValues(name, inRequestHeaders: input.requestHeaders, nameCaseSensitive: cs)
                + MessageFields.setCookieValues(name, inResponseHeaders: r.headers, nameCaseSensitive: cs))
        case .tlsVersion:
            let known = [f.clientTLSVersion, f.upstreamTLSVersion].compactMap { $0 }
            return known.isEmpty ? .unknown(nil) : .multi(known, present: true)
        case .statusCode: return input.response.map { .number($0.status) } ?? .unknown(nil)
        case .requestBodySize: return declaredLength(input.requestHeaders).map(FieldValue.number) ?? .unknown(.unknownSize)
        case .clientHTTPVersion: return httpVersion(f.clientHTTPVersion, row: row)
        case .upstreamHTTPVersion: return httpVersion(f.upstreamHTTPVersion, row: row)
        case .clientTLSVersion: return f.clientTLSVersion.map(FieldValue.text) ?? .unknown(nil)
        case .upstreamTLSVersion: return f.upstreamTLSVersion.map(FieldValue.text) ?? .unknown(nil)
        case .clientIP: return f.clientIP.map(FieldValue.text) ?? .unknown(nil)
        case .remoteIP: return f.remoteIP.map(FieldValue.text) ?? .unknown(nil)
        case .certificate:
            guard let name else { return .unreadable }
            guard let cert = f.certificate else { return .unknown(nil) }
            if let legacy = LegacyCertificateKey(conditionKey: name) { return .text(legacy.text(in: cert)) }
            guard let item = CertificateField(conditionKey: name) else { return .unreadable }
            switch item.value(in: cert, now: f.requestStartedAt) {
            case .unknown: return .unknown(nil)
            case .number(let n): return .number(n)
            case .date(let d): return .date(d)
            case .bool(let ok): return .choice(ok ? "valid" : "invalid")
            case .text(let s): return item == .subjectAlternativeName ? multi(item.textCandidates(in: cert)) : .text(s)
            }
        case .clientApp:
            switch f.app {
            case .unknown: return .unknown(.appUnknown)
            case .notApplicable: return .unknown(nil)
            case .known(let app):
                guard let name else { return .text("\(app.name):\(app.pid)") }
                return name == "name" ? .text(app.name) : name == "path" ? .text(app.executablePath ?? "") : name == "pid" ? .number(Int(app.pid)) : .unreadable
            }
        case .requestTime: return .text(timeText(f.requestStartedAt, timeZone: f.timeZone))
        case .requestDate: return .date(f.requestStartedAt)
        case .appProtocol:
            if input.response == nil, row.value.lowercased() == "sse" { return .unknown(nil) }
            return .choice(MessageFields.appProtocol(requestHeaders: input.requestHeaders, target: t, responseHeaders: input.response?.headers))
        case .rulesModified: return .bool(f.rulesModified)
        case .comment: return .text(f.comment ?? "")
        case .sessionState:
            if ConditionField.legacySessionStates.contains(row.value.lowercased()) { return input.completion.map { .choice($0.state.rawValue) } ?? .unknown(nil) }
            return .choice(input.completion != nil ? "closed" : (f.isPausedAtBreakpoint ? "paused" : "opened"))
        case .durationMs: return input.completion.map { .number($0.durationMilliseconds) } ?? .unknown(nil)
        case .responseBodySize: return input.completion.map { $0.responseWireBytes.map(FieldValue.number) ?? .unknown(.unknownSize) } ?? .unknown(nil)
        case .requestBody: return peekValue(input.requestBody)
        case .responseBody: return peekValue(input.responseBody)
        }
    }

    private static func httpVersion(_ v: HTTPWireVersion?, row: ConditionRow) -> FieldValue {
        guard let v else { return .unknown(nil) }
        if ["h1", "h2"].contains(row.value.lowercased()), row.op == .equals || row.op == .notEquals { return .choice(MessageFields.httpVersionLabel(v)) }
        return .text(MessageFields.httpVersionText(v))
    }

    private static func peekValue(_ p: BodyPeek) -> FieldValue {
        switch p {
        case .notCollected, .evaluated: .unknown(nil)
        case .empty: .text("")
        case .text(let s), .readOnlyText(let s): .text(s)
        case .skipped(let c): .unknown(c)
        }
    }

    static func declaredLength(_ headers: [HeaderField]) -> Int? {
        guard headers.values(for: "transfer-encoding").isEmpty, let first = headers.values(for: "content-length").first else { return nil }
        return ConditionValues.wholeNumber(first.trimmingCharacters(in: CharacterSet(charactersIn: " \t")))
    }

    static func timeText(_ date: Date, timeZone: TimeZone) -> String {
        let millis = ((date.timeIntervalSince1970 * 1_000_000).rounded() / 1000).rounded(.down), seconds = (millis / 1000).rounded(.down)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let p = cal.dateComponents([.hour, .minute, .second], from: Date(timeIntervalSince1970: seconds))
        return String(format: "%02d:%02d:%02d.%03d", p.hour ?? 0, p.minute ?? 0, p.second ?? 0, Int(millis - seconds * 1000))
    }
}

public enum ConditionFieldText {
    public static func requestTime(_ date: Date, timeZone: TimeZone = .current) -> String { ConditionEvaluator.timeText(date, timeZone: timeZone) }
    public static func declaredRequestLength(_ headers: [HeaderField]) -> Int? { ConditionEvaluator.declaredLength(headers) }
}
