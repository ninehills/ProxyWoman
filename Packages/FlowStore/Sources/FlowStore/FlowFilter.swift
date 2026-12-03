import Foundation

public enum StatusClass: String, CaseIterable, Sendable {
    case informational, success, redirect, clientError, serverError, failed
    public static func of(_ flow: Flow) -> StatusClass? {
        if let code = flow.statusCode {
            return switch code {
            case 100..<200: .informational
            case 200..<300: .success
            case 300..<400: .redirect
            case 400..<500: .clientError
            case 500..<600: .serverError
            default: nil
            }
        }
        if case .failed = flow.state { return .failed }
        return nil
    }
}

public enum FlowProtocol: String, CaseIterable, Sendable {
    case http, https, websocket
    public static func of(_ flow: Flow) -> FlowProtocol { of(flow, webSocketSummary: nil) }
    public static func of(_ flow: Flow, webSocketSummary: WebSocketSummary?) -> FlowProtocol {
        func containsToken(_ name: String, _ token: String) -> Bool {
            flow.requestHeaders
                .filter { $0.name.utf8.allSatisfy { $0 < 128 } && $0.name.caseInsensitiveCompare(name) == .orderedSame }
                .flatMap { $0.value.split(separator: ",") }
                .contains {
                    let candidate = $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
                    return candidate.utf8.allSatisfy { $0 < 128 } && candidate.caseInsensitiveCompare(token) == .orderedSame
                }
        }
        if webSocketSummary != nil || (flow.method == "GET" && containsToken("Upgrade", "websocket") && containsToken("Connection", "upgrade")) {
            return .websocket
        }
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
        switch source {
        case .any: break
        case .marked: if flow.displayMark == nil { return false }
        case .hidden: if !flow.isHidden { return false }
        case .undecrypted: if flow.method != "CONNECT" { return false }
        }
        if let ids, !ids.contains(flow.id) { return false }
        let needle = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !needle.isEmpty && !flow.url.localizedCaseInsensitiveContains(needle) { return false }
        if !methods.isEmpty && !methods.contains(flow.method) { return false }
        if !statusClasses.isEmpty, StatusClass.of(flow).map({ statusClasses.contains($0) }) != true { return false }
        if !protocols.isEmpty && !protocols.contains(FlowProtocol.of(flow)) { return false }
        if !contentKinds.isEmpty && !ContentKind.matches(flow, anyOf: contentKinds) { return false }
        if hasMark && flow.displayMark == nil { return false }
        if rulesModified && !(flow.provenance.rulesModified || flow.executeOverlay != nil) { return false }
        let commentNeedle = commentContains.trimmingCharacters(in: .whitespacesAndNewlines)
        if !commentNeedle.isEmpty, flow.comment?.localizedCaseInsensitiveContains(commentNeedle) != true { return false }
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

    public static func classify(contentType: String?) -> ContentKind {
        guard let (type, subtype) = mime(of: contentType) else { return .other }
        if type == "image" { return .image }
        if type == "font" || subtype.hasPrefix("font-") || subtype.hasPrefix("x-font-") || subtype == "vnd.ms-fontobject" { return .font }
        if type == "video" || type == "audio" { return .media }
        if isForm(type: type, subtype: subtype) { return .form }
        if type == "application" && subtype == "graphql" { return .graphql }
        if subtype == "json" || subtype.hasSuffix("+json") { return .json }
        if subtype == "html" || subtype == "xhtml+xml" { return .html }
        if subtype == "xml" || subtype.hasSuffix("+xml") { return .xml }
        if subtype == "javascript" || subtype == "x-javascript" || subtype == "ecmascript" { return .javascript }
        if type == "text" && subtype == "css" { return .css }
        return type == "text" ? .text : .other
    }

    static func matches(_ flow: Flow, anyOf kinds: Set<ContentKind>) -> Bool {
        let responseType = flow.responseHeaders.value(for: "content-type")
        if kinds.contains(classify(contentType: responseType)) { return true }
        let needsForm = kinds.contains(.form), needsGraphQL = kinds.contains(.graphql)
        guard needsForm || needsGraphQL else { return false }
        let requestType = flow.requestHeaders.value(for: "content-type")
        if needsForm, mime(of: responseType).map(isForm) == true || mime(of: requestType).map(isForm) == true { return true }
        if needsGraphQL {
            if mime(of: responseType).map(isGraphQL) == true || mime(of: requestType).map(isGraphQL) == true { return true }
            if flow.path.prefix(while: { $0 != "?" && $0 != "#" }).lowercased().hasSuffix("/graphql") { return true }
        }
        return false
    }

    private static func mime(of contentType: String?) -> (type: String, subtype: String)? {
        guard let contentType else { return nil }
        let parts = contentType.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)[0]
            .trimmingCharacters(in: .whitespaces).lowercased()
            .split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        return parts.count == 2 ? (String(parts[0]), String(parts[1])) : nil
    }
    private static func isForm(type: String, subtype: String) -> Bool {
        (type == "application" && subtype == "x-www-form-urlencoded") || (type == "multipart" && subtype == "form-data")
    }
    private static func isGraphQL(type: String, subtype: String) -> Bool {
        type == "application" && (subtype == "graphql" || subtype == "graphql-response+json")
    }
}

public struct NameValue: Sendable, Hashable {
    public var name, value: String
    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

public struct ResponseCookie: Sendable, Hashable {
    public var name, value: String
    public var attributes: [String]
    public init(name: String, value: String, attributes: [String]) {
        self.name = name
        self.value = value
        self.attributes = attributes
    }
}

public enum MessageParsing {
    public static func queryItems(path: String) -> [NameValue] {
        guard let q = path.firstIndex(of: "?") else { return [] }
        var query = path[path.index(after: q)...]
        if let hash = query.firstIndex(of: "#") { query = query[..<hash] }
        return query.split(separator: "&").map { pair in
            let (name, value) = splitPair(pair)
            return NameValue(name: decodeComponent(name), value: decodeComponent(value))
        }
    }
    public static func requestCookies(_ headers: [HeaderField]) -> [NameValue] {
        headers.values(for: "cookie").flatMap { header in
            header.split(separator: ";").compactMap { part -> NameValue? in
                let (name, value) = splitPair(part.drop { $0 == " " || $0 == "\t" })
                let trimmed = name.trimmingCharacters(in: .whitespaces)
                return trimmed.isEmpty ? nil : NameValue(name: trimmed, value: value.trimmingCharacters(in: .whitespaces))
            }
        }
    }
    public static func responseCookies(_ headers: [HeaderField]) -> [ResponseCookie] {
        headers.values(for: "set-cookie").compactMap { header in
            let parts = header.split(separator: ";", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard let first = parts.first else { return nil }
            let (name, value) = splitPair(Substring(first))
            let trimmed = name.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? nil : ResponseCookie(name: trimmed, value: value.trimmingCharacters(in: .whitespaces), attributes: parts.dropFirst().filter { !$0.isEmpty })
        }
    }
    private static func splitPair(_ pair: Substring) -> (Substring, Substring) {
        guard let eq = pair.firstIndex(of: "=") else { return (pair, "") }
        return (pair[..<eq], pair[pair.index(after: eq)...])
    }
    private static func decodeComponent(_ component: Substring) -> String {
        let spaced = component.replacingOccurrences(of: "+", with: " ")
        return spaced.removingPercentEncoding ?? spaced
    }
}
