import FlowStore
import Foundation

public enum RuleTemplate: String, CaseIterable, Sendable, Hashable {
    case simulate404, simulate500, simulate429, addCORSHeaders, disableCaching, delay2Seconds, markDomain
    case httpToHttps, recordAllPOST, blockAnalytics, breakpointPUT, stripAuthorization, forceStatus200
    case hideNoise, closeConnection
}

public struct LegacyTemplateTexts: Sendable, Equatable {
    public var groupName: String
    public var names: [RuleTemplate: String]
    public var notes: [RuleTemplate: String]
    public init(groupName: String, name: (RuleTemplate) -> String, note: (RuleTemplate) -> String) {
        self.groupName = groupName
        self.names = Dictionary(uniqueKeysWithValues: RuleTemplate.allCases.map { ($0, name($0)) })
        self.notes = Dictionary(uniqueKeysWithValues: RuleTemplate.allCases.map { ($0, note($0)) })
    }
}

public enum RuleTemplateCatalog {
    public static func rule(_ template: RuleTemplate, name: String, note: String, id: UUID = UUID(), order: Int = 0, groupID: UUID? = nil) -> Rule {
        let (rows, acts) = spec(for: template)
        return Rule(id: id, name: name, enabled: false, groupID: groupID, order: order, conditions: ConditionGroup(rows: rows), actions: acts, note: note)
    }

    static func untouchedLegacyGroupIDs(groups: [RuleGroup], rules: [Rule], texts: LegacyTemplateTexts) -> [UUID] {
        groups.filter { group in
            guard group.parentID == nil, !group.enabled, group.name == texts.groupName, !groups.contains(where: { $0.parentID == group.id }) else { return false }
            let inside = rules.filter { $0.groupID == group.id }.sorted { $0.order < $1.order }
            guard inside.count == RuleTemplate.allCases.count else { return false }
            return zip(RuleTemplate.allCases.enumerated(), inside).allSatisfy { pair, rule in
                rule == self.rule(pair.element, name: texts.names[pair.element] ?? "", note: texts.notes[pair.element] ?? "", id: rule.id, order: pair.offset, groupID: group.id)
            }
        }.map(\.id)
    }

    private static func spec(for t: RuleTemplate) -> ([ConditionRow], [RuleAction]) {
        func r(_ f: ConditionField, _ op: ConditionOperator, _ v: String) -> [ConditionRow] { [ConditionRow(field: f, op: op, value: v)] }
        let blue = "#0A84FF"
        switch t {
        case .simulate404: return (r(.url, .contains, "/example"), [RuleAction(.returnPreset(.init(preset: .notFound404)))])
        case .simulate500: return (r(.url, .contains, "/example"), [RuleAction(.returnPreset(.init(preset: .internalError500)))])
        case .simulate429: return (r(.url, .contains, "/example"), [RuleAction(.returnPreset(.init(preset: .tooManyRequests429)))])
        case .blockAnalytics: return (r(.host, .contains, "analytics.example.com"), [RuleAction(.returnPreset(.init(preset: .forbidden403)))])
        case .addCORSHeaders:
            return (r(.host, .contains, "example.com"), [RuleAction(.editHeaders(direction: .response, operations: [
                .set(name: "Access-Control-Allow-Origin", value: "*"),
                .set(name: "Access-Control-Allow-Methods", value: "GET, POST, PUT, DELETE, OPTIONS"),
                .set(name: "Access-Control-Allow-Headers", value: "*"),
            ]))])
        case .disableCaching:
            return ([], [RuleAction(.editHeaders(direction: .request, operations: NoCaching.requestEdits)), RuleAction(.editHeaders(direction: .response, operations: NoCaching.responseEdits))])
        case .delay2Seconds: return (r(.host, .contains, "example.com"), [RuleAction(.delay(milliseconds: 2000))])
        case .markDomain: return (r(.host, .contains, "example.com"), [RuleAction(.mark(MarkAction(background: blue)))])
        case .httpToHttps: return (r(.scheme, .equals, "http"), [RuleAction(.modifyURL(URLEditAction(mode: .findReplace, find: "http://", replacement: "https://")))])
        case .recordAllPOST: return (r(.method, .equals, "POST"), [RuleAction(.mark(MarkAction(background: blue))), RuleAction(.comment(CommentAction(mode: .append, text: "POST")))])
        case .breakpointPUT: return (r(.method, .equals, "PUT"), [RuleAction(.breakpoint(direction: .request, mode: .headers))])
        case .stripAuthorization: return (r(.host, .contains, "example.com"), [RuleAction(.editHeaders(direction: .request, operations: [.remove(name: "Authorization")]))])
        case .forceStatus200: return (r(.statusCode, .inRange, "400-499"), [RuleAction(.rewriteStatus(RewriteStatusAction(status: 200, includeLocalResponses: false)))])
        case .hideNoise: return (r(.host, .contains, "telemetry.example.com"), [RuleAction(.hide)])
        case .closeConnection: return (r(.host, .contains, "closed.example.com"), [RuleAction(.closeConnection(.graceful))])
        }
    }
}

public enum DefaultTemplateGroupKey: Int, CaseIterable, Sendable {
    case root, allowBlock, filters, mapTraffic, mapLocalManual, mapLocalFile, modifyTraffic, tooling, uiMarks
}

public enum DefaultTemplateRuleKey: Int, CaseIterable, Sendable {
    case allowOnlyProcesses, allowOnlyHosts, blockProcesses, blockHosts
    case hideConnectTunnels, hideProcesses, hideHosts, showOnlyProcesses, showOnlyHosts, showOnlyLocalhost
    case hideConnectsOfBlockedProcesses
    case mapRemoteLocalhost, mapRemoteURL, redirect307
    case manualReturnConnect, manualReturnResponse, fileReturnConnect, fileReturnResponse
    case insertHTMLRegex, insertHTML, modifyImageEndpoint
    case userAgentChromeMac, userAgentChromeWindows, bypassCORS, noCaching, blockCookies
    case markLongLivingSessions, markScriptsAndJSON
}

public struct DefaultTemplateAsset: Sendable, Equatable {
    public var placeholderID: UUID
    public var displayName: String
    public var data: Data
    public init(placeholderID: UUID, displayName: String, data: Data) { (self.placeholderID, self.displayName, self.data) = (placeholderID, displayName, data) }
}

public struct DefaultTemplateSet: Sendable, Equatable {
    public var version: Int
    public var rootGroupID: UUID
    public var groups: [RuleGroup]
    public var rules: [Rule]
    public var assets: [DefaultTemplateAsset]
    public init(version: Int, rootGroupID: UUID, groups: [RuleGroup], rules: [Rule], assets: [DefaultTemplateAsset]) {
        (self.version, self.rootGroupID, self.groups, self.rules, self.assets) = (version, rootGroupID, groups, rules, assets)
    }
}

public enum DefaultTemplateCatalog {
    public static let currentVersion = 1
    public static let exampleFilePlaceholderID = UUID(uuidString: "D7E1A0FF-0000-4000-8000-000000000001")!

    private static let groupSpecs: [(id: String, parent: DefaultTemplateGroupKey?, priority: Int, enabled: Bool)] = [
        ("E5D57F79-22A5-43CF-810D-B25D57CA71A6", nil, 1, false),
        ("5B00A932-24C8-4AB5-86B0-B3C56B062CBF", .root, 1, true),
        ("E181ADF1-6110-4C9B-AAA2-D85DE99BB44F", .root, 2, true),
        ("EF9B63E4-28A5-42C0-8AC9-EEDA8EDF6301", .root, 3, true),
        ("BF383E69-3C96-4825-A426-7D78A9A0DB56", .mapTraffic, 1, false),
        ("6DD50549-6F02-4008-9450-032894E3B259", .mapTraffic, 2, false),
        ("2439D240-8B9D-403F-B767-A081BF4770CB", .root, 4, true),
        ("904E9D3D-F2B2-4A86-9028-7931DFE1EB0E", .root, 5, true),
        ("5EA2FD52-E731-408A-BF40-4EC57589A942", .root, 6, true),
    ]

    public static func groupID(_ key: DefaultTemplateGroupKey) -> UUID { UUID(uuidString: groupSpecs[key.rawValue].id)! }
    public static func ruleID(_ key: DefaultTemplateRuleKey) -> UUID { UUID(uuidString: String(format: "D7E1A000-0000-4000-8000-%012lX", key.rawValue + 1))! }

    public static func build(groupName: (DefaultTemplateGroupKey) -> String, ruleName: (DefaultTemplateRuleKey) -> String) -> DefaultTemplateSet {
        let groups = DefaultTemplateGroupKey.allCases.map { key -> RuleGroup in
            let s = groupSpecs[key.rawValue]
            return RuleGroup(id: groupID(key), name: groupName(key), enabled: s.enabled, parentID: s.parent.map(groupID), order: s.priority - 1)
        }
        let rules = DefaultTemplateRuleKey.allCases.map { key -> (Int, Int, Rule) in
            let s = DefaultTemplateRules.spec(key)
            return (s.group.rawValue, s.priority, Rule(id: ruleID(key), name: ruleName(key), enabled: s.enabled, groupID: groupID(s.group), order: s.priority - 1, conditions: s.conditions, actions: s.actions))
        }.sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map(\.2)
        return DefaultTemplateSet(
            version: currentVersion, rootGroupID: groupID(.root), groups: groups, rules: rules,
            assets: [DefaultTemplateAsset(placeholderID: exampleFilePlaceholderID, displayName: "example.dat", data: Data(DefaultTemplateRules.exampleFileText.utf8))])
    }
}

enum DefaultTemplateRules {
    struct Spec {
        var group: DefaultTemplateGroupKey
        var priority: Int
        var enabled = false
        var conditions: ConditionGroup
        var actions: [RuleAction]
    }

    private static let procPat = #"com\.apple\.webkit|chrome|msedge"#, hostPat = #"google\.com|example\.com"#
    private static let every = ConditionGroup(mode: .all, rows: [ConditionRow(field: .allSessions, op: .equals)])
    static let logoDataURI = "data:image/svg+xml,%3Csvg%20xmlns%3D%27http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg%27%20width%3D%2748%27%20height%3D%2748%27%3E%3Crect%20width%3D%2748%27%20height%3D%2748%27%20rx%3D%278%27%20fill%3D%27%23336cdc%27%2F%3E%3C%2Fsvg%3E"
    static let exampleFileText = "Example file body served by a template rule.\n"

    static var exampleResponse: HandwrittenResponse {
        let html = [
            "<!doctype html>", "<html>", "<head>", "    <meta charset=\"utf-8\" />", "    <title>Example Page</title>",
            "    <style type=\"text/css\">",
            "    body { font-family: -apple-system, system-ui, sans-serif; margin: 15vh auto; max-width: 36em; padding: 0 1em; }",
            "    </style>", "</head>", "<body>", "    <h1>Example Page</h1>",
            "    <p>This response was written by a rule instead of coming from the server.</p>", "</body>", "</html>", "",
        ].joined(separator: "\r\n")
        return HandwrittenResponse(text: "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=UTF-8\r\nCache-Control: no-store\r\nContent-Length: \(html.utf8.count)\r\n\r\n" + html)
    }

    private static func row(_ f: ConditionField, _ op: ConditionOperator = .contains, _ v: String = "", name: String? = nil, cs: Bool = false) -> ConditionRow {
        ConditionRow(field: f, name: name, op: op, value: v, caseSensitive: cs, nameCaseSensitive: f.hasKeyCaseOption ? false : nil)
    }
    private static func grp(_ m: ConditionGroup.Mode, _ rows: ConditionRow...) -> ConditionGroup { ConditionGroup(mode: m, rows: rows) }
    private static func hdr(_ d: HTTPMessageDirection, _ op: HeaderEdit) -> RuleAction { RuleAction(.editHeaders(direction: d, operations: [op])) }

    private static func uaActions(ua: String, platform: String) -> [RuleAction] {
        let script = #"$1!function e(t,r){if(navigator.__defineGetter__?navigator.__defineGetter__("userAgent",function(){return r}):Object.defineProperty&&Object.defineProperty(navigator,"userAgent",{get:function(){return r}}),t.navigator.userAgent!==r){var n={get:function(){return r}};try{Object.defineProperty(t.navigator,"userAgent",n)}catch(i){t.navigator=Object.create(navigator,{userAgent:n})}}}(window,""# + ua + #"");"#
        return [
            hdr(.request, .set(name: "user-agent", value: ua, nameCaseSensitive: false)),
            hdr(.request, .set(name: "sec-ch-ua-platform", value: "\"\(platform)\"", nameCaseSensitive: false)),
            RuleAction(.rewriteBody(direction: .response, BodyRewriteAction(find: #"(<script(?:(?!src).)*?>)"#, replacement: script, syntax: .regex, caseSensitive: false, editorLanguage: "html"))),
        ]
    }

    static func spec(_ key: DefaultTemplateRuleKey) -> Spec {
        let reset = [RuleAction(.closeConnection(.reset))], hide = [RuleAction(.hide)]
        switch key {
        case .allowOnlyProcesses: return Spec(group: .allowBlock, priority: 1, conditions: grp(.none, row(.clientApp, .regex, procPat)), actions: reset)
        case .allowOnlyHosts: return Spec(group: .allowBlock, priority: 2, conditions: grp(.none, row(.url, .regex, hostPat)), actions: reset)
        case .blockProcesses: return Spec(group: .allowBlock, priority: 3, conditions: grp(.all, row(.clientApp, .regex, procPat)), actions: reset)
        case .blockHosts: return Spec(group: .allowBlock, priority: 4, conditions: grp(.all, row(.url, .regex, hostPat)), actions: reset)
        case .hideConnectTunnels: return Spec(group: .filters, priority: 1, conditions: grp(.all, row(.method, .contains, "CONNECT")), actions: hide)
        case .hideProcesses: return Spec(group: .filters, priority: 2, conditions: grp(.all, row(.clientApp, .regex, procPat)), actions: hide)
        case .showOnlyProcesses: return Spec(group: .filters, priority: 3, conditions: grp(.none, row(.clientApp, .regex, procPat)), actions: hide)
        case .showOnlyHosts: return Spec(group: .filters, priority: 4, conditions: grp(.none, row(.url, .regex, hostPat)), actions: hide)
        case .hideHosts: return Spec(group: .filters, priority: 5, conditions: grp(.all, row(.url, .regex, hostPat)), actions: hide)
        case .hideConnectsOfBlockedProcesses:
            return Spec(group: .filters, priority: 6, conditions: grp(.all, row(.clientApp, .regex, "teams|ms teams|msteams|microsoftteams|microsoft teams"), row(.method, .contains, "CONNECT")), actions: hide)
        case .showOnlyLocalhost:
            return Spec(group: .filters, priority: 7, conditions: grp(.none, row(.host, .contains, "localhost"), row(.host, .contains, "127.0.0.1")), actions: hide)
        case .mapRemoteLocalhost:
            return Spec(group: .mapTraffic, priority: 3, conditions: grp(.all, row(.url, .contains, "example.com")),
                actions: [RuleAction(.modifyURL(URLEditAction(mode: .regex, find: "(.*example.com/)(.*)", replacement: "http://localhost:4000/$2")))])
        case .mapRemoteURL:
            return Spec(group: .mapTraffic, priority: 4, conditions: grp(.all, row(.url, .contains, "example.com")),
                actions: [RuleAction(.modifyURL(URLEditAction(mode: .set, replacement: "https://www.google.com")))])
        case .redirect307:
            return Spec(group: .mapTraffic, priority: 5,
                conditions: grp(.all, row(.method, .equals, "GET"), row(.url, .regex, #"^(example\.com|www\.example\.com|http:\/\/example.com|https:\/\/example.com|http:\/\/www.example\.com)"#)),
                actions: [RuleAction(.rewriteStatus(RewriteStatusAction(status: 307, reason: "Internal Redirect"))), hdr(.response, .set(name: "Location", value: "https://www.example.com", nameCaseSensitive: false))])
        case .manualReturnConnect:
            return Spec(group: .mapLocalManual, priority: 1, enabled: true, conditions: grp(.all, row(.url, .contains, "example.com")), actions: [RuleAction(.returnConnectTunnel)])
        case .manualReturnResponse:
            return Spec(group: .mapLocalManual, priority: 2, enabled: true, conditions: grp(.all, row(.url, .contains, "example.com"), row(.method, .notContains, "CONNECT")), actions: [RuleAction(.returnHandwritten(exampleResponse))])
        case .fileReturnConnect:
            return Spec(group: .mapLocalFile, priority: 1, enabled: true, conditions: grp(.all, row(.url, .contains, "example.com", cs: true)), actions: [RuleAction(.returnConnectTunnel)])
        case .fileReturnResponse:
            return Spec(group: .mapLocalFile, priority: 2, enabled: true, conditions: grp(.all, row(.url, .contains, "example.com", cs: true), row(.method, .notContains, "CONNECT")),
                actions: [RuleAction(.returnFile(MapLocalAction(assetID: DefaultTemplateCatalog.exampleFilePlaceholderID, headers: [])))])
        case .insertHTMLRegex:
            return Spec(group: .modifyTraffic, priority: 1, conditions: grp(.all, row(.url, .contains, "example.com")),
                actions: [RuleAction(.rewriteBody(direction: .response, BodyRewriteAction(find: #"<div[\n\r\s\S]*?<h1>"#, replacement: "<div><img src=\"\(logoDataURI)\"><h1>", syntax: .regex, caseSensitive: false)))])
        case .insertHTML:
            return Spec(group: .modifyTraffic, priority: 2, conditions: grp(.all, row(.url, .contains, "example.com")),
                actions: [RuleAction(.rewriteBody(direction: .response, BodyRewriteAction(find: "<h1>Example Domain</h1>", replacement: "<img src=\"\(logoDataURI)\">\n<h1>Example Domain</h1>", syntax: .text, caseSensitive: false, editorLanguage: "html")))])
        case .modifyImageEndpoint:
            return Spec(group: .modifyTraffic, priority: 3, conditions: grp(.all, row(.url, .contains, "googlelogo", cs: true), row(.method, .equals, "GET")),
                actions: [RuleAction(.modifyURL(URLEditAction(mode: .set, replacement: "https://www.gstatic.com/ac/cb/youtube_logo_v2.svg")))])
        case .userAgentChromeMac:
            return Spec(group: .tooling, priority: 4, conditions: every, actions: uaActions(ua: "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_14_6) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/123.0.0.0 Safari/537.36", platform: "Mac"))
        case .userAgentChromeWindows:
            return Spec(group: .tooling, priority: 5, conditions: every, actions: uaActions(ua: "Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/123.0.0.0 Safari/537.36", platform: "Windows"))
        case .bypassCORS:
            return Spec(group: .tooling, priority: 2, conditions: every, actions: [
                ("Access-Control-Allow-Origin", "*"), ("Access-Control-Allow-Methods", "*"),
                ("Access-Control-Allow-Credentials", "true"), ("Access-Control-Allow-Headers", "*"),
            ].map { hdr(.response, .set(name: $0, value: $1, nameCaseSensitive: false)) })
        case .noCaching:
            return Spec(group: .tooling, priority: 1, conditions: every, actions: [
                hdr(.request, .remove(name: "if-modified-since", nameCaseSensitive: false)),
                hdr(.request, .remove(name: "if-none-match", nameCaseSensitive: false)),
                hdr(.request, .set(name: "pragma", value: "no-cache", nameCaseSensitive: false)),
                hdr(.request, .set(name: "cache-control", value: "no-cache", nameCaseSensitive: false)),
                hdr(.response, .set(name: "expires", value: "0", nameCaseSensitive: false)),
                hdr(.response, .remove(name: "last-modified", nameCaseSensitive: false)),
                hdr(.response, .remove(name: "etag", nameCaseSensitive: false)),
                hdr(.response, .set(name: "cache-control", value: "no-cache", nameCaseSensitive: false)),
            ])
        case .blockCookies:
            return Spec(group: .tooling, priority: 3, conditions: every, actions: [
                hdr(.request, .remove(name: "Cookie", nameCaseSensitive: false)),
                hdr(.response, .remove(name: "Set-Cookie", nameCaseSensitive: false)),
            ])
        case .markLongLivingSessions:
            return Spec(group: .uiMarks, priority: 1, conditions: ConditionGroup(mode: .any, rows: ["websocket", "rpc", "grpc", "sse", "socketio"].map { row(.appProtocol, .equals, $0) }),
                actions: [RuleAction(.mark(MarkAction(background: "#FF19FFFF")))])
        case .markScriptsAndJSON:
            return Spec(group: .uiMarks, priority: 2, conditions: grp(.any, row(.responseHeader, .regex, "javascript|json", name: "Content-Type"), row(.method, .contains, "GET")),
                actions: [RuleAction(.mark(MarkAction(background: "#03FFFFFF")))])
        }
    }
}
