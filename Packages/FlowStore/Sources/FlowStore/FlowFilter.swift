import Foundation

public enum StatusClass: String, CaseIterable, Sendable {
    case informational, success, redirect, clientError, serverError, failed
    public static func of(_ flow: Flow) -> StatusClass? {
        if let code = flow.statusCode { return (100..<600).contains(code) ? allCases[code / 100 - 1] : nil }
        return if case .failed = flow.state { .failed } else { nil }
    }
}

public enum FlowProtocol: String, CaseIterable, Sendable {
    case http, https, websocket
    public static func of(_ flow: Flow, webSocketSummary: WebSocketSummary? = nil) -> FlowProtocol {
        func asciiEqual(_ a: some StringProtocol, _ b: String) -> Bool { a.utf8.allSatisfy { $0 < 128 } && a.caseInsensitiveCompare(b) == .orderedSame }
        func hasToken(_ name: String, _ token: String) -> Bool {
            flow.requestHeaders.filter { asciiEqual($0.name, name) }.flatMap { $0.value.split(separator: ",") }
                .contains { asciiEqual($0.trimmingCharacters(in: CharacterSet(charactersIn: " \t")), token) }
        }
        if webSocketSummary != nil || (flow.method == "GET" && hasToken("Upgrade", "websocket") && hasToken("Connection", "upgrade")) { return .websocket }
        return (flow.scheme == "https" || flow.method == "CONNECT") ? .https : .http
    }
}

public enum FlowScope: Sendable, Hashable { case all, host(String), app(String), appHost(app: String, host: String) }
public enum FlowSourceFilter: Sendable, Hashable { case any, marked, hidden, undecrypted }

public struct FlowFilter: Sendable, Equatable {
    public var text = "", commentContains = ""
    public var methods: Set<String> = []
    public var statusClasses: Set<StatusClass> = []
    public var contentKinds: Set<ContentKind> = []
    public var protocols: Set<FlowProtocol> = []
    public var scope: FlowScope = .all
    public var hasMark = false, rulesModified = false, includeHidden = false
    public var ids: Set<Int>? = nil
    public var source: FlowSourceFilter = .any
    public init() {}

    public func matches(_ flow: Flow) -> Bool {
        if flow.isHidden && !includeHidden && source != .hidden { return false }
        let sourceOK = switch source {
        case .any: true
        case .marked: flow.displayMark != nil
        case .hidden: flow.isHidden
        case .undecrypted: flow.method == "CONNECT"
        }
        let needle = text.trimmingCharacters(in: .whitespacesAndNewlines), commentNeedle = commentContains.trimmingCharacters(in: .whitespacesAndNewlines)
        guard sourceOK, ids?.contains(flow.id) ?? true,
              needle.isEmpty || flow.url.localizedCaseInsensitiveContains(needle),
              methods.isEmpty || methods.contains(flow.method),
              statusClasses.isEmpty || StatusClass.of(flow).map(statusClasses.contains) == true,
              protocols.isEmpty || protocols.contains(FlowProtocol.of(flow)),
              contentKinds.isEmpty || ContentKind.matches(flow, anyOf: contentKinds),
              !hasMark || flow.displayMark != nil, !rulesModified || flow.provenance.rulesModified || flow.executeOverlay != nil,
              commentNeedle.isEmpty || flow.comment?.localizedCaseInsensitiveContains(commentNeedle) == true else { return false }
        return switch scope {
        case .all: true
        case .host(let host): flow.host == host
        case .app(let name): FlowGrouping.appName(of: flow) == name
        case .appHost(let app, let host): flow.host == host && FlowGrouping.appName(of: flow) == app
        }
    }
}

public enum ContentKind: String, CaseIterable, Sendable {
    case json, html, xml, javascript, css, form, graphql, image, font, media, text, other
    public static func classify(contentType: String?) -> ContentKind { classify(mime(of: contentType)) }
    private static func classify(_ pair: (String, String)?) -> ContentKind {
        guard let (type, sub) = pair else { return .other }
        if type == "image" { return .image }
        if type == "font" || sub.hasPrefix("font-") || sub.hasPrefix("x-font-") || sub == "vnd.ms-fontobject" { return .font }
        if type == "video" || type == "audio" { return .media }
        if isForm(type, sub) { return .form }
        if type == "application" && sub == "graphql" { return .graphql }
        if sub == "json" || sub.hasSuffix("+json") { return .json }
        if sub == "html" || sub == "xhtml+xml" { return .html }
        if sub == "xml" || sub.hasSuffix("+xml") { return .xml }
        if sub == "javascript" || sub == "x-javascript" || sub == "ecmascript" { return .javascript }
        return type == "text" ? (sub == "css" ? .css : .text) : .other
    }
    static func matches(_ flow: Flow, anyOf kinds: Set<ContentKind>) -> Bool {
        let resp = mime(of: flow.responseHeaders.value(for: "content-type"))
        if kinds.contains(classify(resp)) { return true }
        guard kinds.contains(.form) || kinds.contains(.graphql) else { return false }
        let req = mime(of: flow.requestHeaders.value(for: "content-type"))
        if kinds.contains(.form), resp.map(isForm) == true || req.map(isForm) == true { return true }
        return kinds.contains(.graphql) && (resp.map(isGraphQL) == true || req.map(isGraphQL) == true || flow.path.prefix(while: { $0 != "?" && $0 != "#" }).lowercased().hasSuffix("/graphql"))
    }
    private static func mime(of contentType: String?) -> (String, String)? {
        guard let raw = contentType?.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first else { return nil }
        let parts = raw.trimmingCharacters(in: .whitespaces).lowercased().split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        return parts.count == 2 ? (String(parts[0]), String(parts[1])) : nil
    }
    private static func isForm(_ t: String, _ s: String) -> Bool { (t == "application" && s == "x-www-form-urlencoded") || (t == "multipart" && s == "form-data") }
    private static func isGraphQL(_ t: String, _ s: String) -> Bool { t == "application" && (s == "graphql" || s == "graphql-response+json") }
}

public struct NameValue: Sendable, Hashable {
    public var name, value: String
    public init(name: String, value: String) { (self.name, self.value) = (name, value) }
}
public struct ResponseCookie: Sendable, Hashable {
    public var name, value: String
    public var attributes: [String]
}

public enum MessageParsing {
    public static func queryItems(path: String) -> [NameValue] {
        guard let q = path.firstIndex(of: "?") else { return [] }
        let tail = path[path.index(after: q)...], query = tail.firstIndex(of: "#").map { tail[..<$0] } ?? tail
        return query.split(separator: "&").map {
            let (n, v) = splitPair($0)
            return NameValue(name: decode(n), value: decode(v))
        }
    }
    public static func requestCookies(_ headers: [HeaderField]) -> [NameValue] {
        headers.values(for: "cookie").flatMap { $0.split(separator: ";") }.compactMap { cookiePair($0.drop { $0 == " " || $0 == "\t" }).map { NameValue(name: $0.0, value: $0.1) } }
    }
    public static func responseCookies(_ headers: [HeaderField]) -> [ResponseCookie] {
        headers.values(for: "set-cookie").compactMap { header in
            let parts = header.split(separator: ";", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard let first = parts.first, let (name, value) = cookiePair(Substring(first)) else { return nil }
            return ResponseCookie(name: name, value: value, attributes: parts.dropFirst().filter { !$0.isEmpty })
        }
    }
    private static func cookiePair(_ raw: Substring) -> (String, String)? {
        let (n, v) = splitPair(raw), name = n.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : (name, v.trimmingCharacters(in: .whitespaces))
    }
    private static func splitPair(_ pair: Substring) -> (Substring, Substring) { pair.firstIndex(of: "=").map { (pair[..<$0], pair[pair.index(after: $0)...]) } ?? (pair, "") }
    private static func decode(_ s: Substring) -> String {
        let spaced = s.replacingOccurrences(of: "+", with: " ")
        return spaced.removingPercentEncoding ?? spaced
    }
}
