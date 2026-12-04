import Foundation

enum RuleTpl: String, CaseIterable, Hashable {
  case simulate404, simulate500, simulate429, addCORSHeaders, disableCaching, delay2Seconds, markDomain
  case httpToHttps, recordAllPOST, blockAnalytics, breakpointPUT, stripAuthorization, forceStatus200
  case hideNoise, closeConnection
}
public struct LegacyTemplateTexts: Sendable, Equatable {
  var groupName: String, names: [RuleTpl: String], notes: [RuleTpl: String]
  init(groupName: String, name: (RuleTpl) -> String, note: (RuleTpl) -> String) {
    (self.groupName, names, notes) = (groupName, dict(RuleTpl.allCases.map { ($0, name($0)) }), dict(RuleTpl.allCases.map { ($0, note($0)) }))
  }
}
private func tRow(_ f: CFld, _ op: ROp = .contains, _ v: String = "", _ nm: String? = nil, cs: Bool = false, ncs: Bool? = nil) -> RRow {
  .init(field: f, name: nm, op: op, value: v, caseSensitive: cs, nameCaseSensitive: ncs)
}
private func tEH(_ d: RDir, _ ops: [HeaderEdit]) -> REAct { .init(.editHeaders(direction: d, operations: ops)) }
private func tHS(_ d: RDir, _ k: String, _ v: String) -> REAct { tEH(d, [.set(name: k, value: v, nameCaseSensitive: false)]) }
private func tHR(_ d: RDir, _ k: String) -> REAct { tEH(d, [.remove(name: k, nameCaseSensitive: false)]) }
enum TplCatalog {
  static func rule(_ t: RuleTpl, name: String, note: String, id: UUID = UUID(), order: Int = 0, groupID: UUID? = nil) -> Rule {
    let (rows, acts) = tplSpec(t)
    return .init(id: id, name: name, enabled: false, groupID: groupID, order: order, conditions: .init(rows: rows), actions: acts, note: note)
  }
  static func untouchedLegacyGroupIDs(groups: [RGrp], rules: [Rule], texts: LegacyTemplateTexts) -> [UUID] {
    groups.filter { g in
      guard g.parentID == nil, !g.enabled, g.name == texts.groupName, !groups.contains(where: { $0.parentID == g.id }) else { return false }
      let inside = rules.filter { $0.groupID == g.id }.sorted { $0.order < $1.order }
      return inside.count == RuleTpl.allCases.count && zip(RuleTpl.allCases.enumerated(), inside).allSatisfy { p, r in
        r == rule(p.element, name: texts.names[p.element] ?? "", note: texts.notes[p.element] ?? "", id: r.id, order: p.offset, groupID: g.id)
      }
    }.map(\.id)
  }
}
private func tplSpec(_ t: RuleTpl) -> ([RRow], [REAct]) {
  func pre(_ p: PresetResponse.Preset) -> [REAct] { [.init(.returnPreset(.init(preset: p)))] }
  func h(_ s: String) -> [RRow] { [tRow(.host, .contains, s)] }
  let blue = MarkAction(background: "#0A84FF"), ex = h("example.com"), exU = [tRow(.url, .contains, "/example")]
  return switch t {
  case .simulate404: (exU, pre(.notFound404))
  case .simulate500: (exU, pre(.internalError500))
  case .simulate429: (exU, pre(.tooManyRequests429))
  case .blockAnalytics: (h("analytics.example.com"), pre(.forbidden403))
  case .addCORSHeaders: (ex, [tEH(.response, [("Origin", "*"), ("Methods", "GET, POST, PUT, DELETE, OPTIONS"), ("Headers", "*")].map { .set(name: "Access-Control-Allow-" + $0, value: $1) })])
  case .disableCaching: ([], [tEH(.request, NoCaching.requestEdits), tEH(.response, NoCaching.responseEdits)])
  case .delay2Seconds: (ex, [.init(.delay(milliseconds: 2000))])
  case .markDomain: (ex, [.init(.mark(blue))])
  case .httpToHttps: ([tRow(.scheme, .equals, "http")], [.init(.modifyURL(.init(mode: .findReplace, find: "http://", replacement: "https://")))])
  case .recordAllPOST: ([tRow(.method, .equals, "POST")], [.init(.mark(blue)), .init(.comment(.init(mode: .append, text: "POST")))])
  case .breakpointPUT: ([tRow(.method, .equals, "PUT")], [.init(.breakpoint(direction: .request, mode: .headers))])
  case .stripAuthorization: (ex, [tEH(.request, [.remove(name: "Authorization")])])
  case .forceStatus200: ([tRow(.statusCode, .inRange, "400-499")], [.init(.rewriteStatus(.init(status: 200)))])
  case .hideNoise: (h("telemetry.example.com"), [.init(.hide)])
  case .closeConnection: (h("closed.example.com"), [.init(.closeConnection(.graceful))])
  }
}
public enum DefaultTemplateGroupKey: Int, Sendable, CaseIterable {
  case root, allowBlock, filters, mapTraffic, mapLocalManual, mapLocalFile, modifyTraffic, tooling, uiMarks
}
public enum DefaultTemplateRuleKey: Int, Sendable, CaseIterable {
  case allowOnlyProcesses, allowOnlyHosts, blockProcesses, blockHosts
  case hideConnectTunnels, hideProcesses, hideHosts, showOnlyProcesses, showOnlyHosts, showOnlyLocalhost
  case hideConnectsOfBlockedProcesses
  case mapRemoteLocalhost, mapRemoteURL, redirect307
  case manualReturnConnect, manualReturnResponse, fileReturnConnect, fileReturnResponse
  case insertHTMLRegex, insertHTML, modifyImageEndpoint
  case userAgentChromeMac, userAgentChromeWindows, bypassCORS, noCaching, blockCookies
  case markLongLivingSessions, markScriptsAndJSON
}
struct TplAsset: Equatable { var placeholderID: UUID, displayName: String, data: Data }
public struct DefaultTemplateSet: Sendable, Equatable { var version: Int, rootGroupID: UUID, groups: [RGrp], rules: [Rule], assets: [TplAsset] }
private typealias GK = DefaultTemplateGroupKey
private typealias DSpec = (g: GK, p: Int, on: Bool, c: RCG, a: [REAct])
private let defGSpecs: [(String, GK?, Int, Bool)] = [
  ("E5D57F79-22A5-43CF-810D-B25D57CA71A6", nil, 1, false), ("5B00A932-24C8-4AB5-86B0-B3C56B062CBF", .root, 1, true),
  ("E181ADF1-6110-4C9B-AAA2-D85DE99BB44F", .root, 2, true), ("EF9B63E4-28A5-42C0-8AC9-EEDA8EDF6301", .root, 3, true),
  ("BF383E69-3C96-4825-A426-7D78A9A0DB56", .mapTraffic, 1, false), ("6DD50549-6F02-4008-9450-032894E3B259", .mapTraffic, 2, false),
  ("2439D240-8B9D-403F-B767-A081BF4770CB", .root, 4, true), ("904E9D3D-F2B2-4A86-9028-7931DFE1EB0E", .root, 5, true),
  ("5EA2FD52-E731-408A-BF40-4EC57589A942", .root, 6, true),
]
public enum DefaultTemplateCatalog {
  static let currentVersion = 1, exampleFileID = UUID(uuidString: "D7E1A0FF-0000-4000-8000-000000000001")!
  static let logoDataURI = "data:image/svg+xml,%3Csvg%20xmlns%3D%27http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg%27%20width%3D%2748%27%20height%3D%2748%27%3E"
    + "%3Crect%20width%3D%2748%27%20height%3D%2748%27%20rx%3D%278%27%20fill%3D%27%23336cdc%27%2F%3E%3C%2Fsvg%3E"
  static var exampleResponse: HandwrittenResponse {
    let html = "<!doctype html>\r\n<html>\r\n<head>\r\n    <meta charset=\"utf-8\" />\r\n    <title>Example Page</title>\r\n    <style type=\"text/css\">\r\n"
      + "    body { font-family: -apple-system, system-ui, sans-serif; margin: 15vh auto; max-width: 36em; padding: 0 1em; }\r\n    </style>\r\n</head>\r\n"
      + "<body>\r\n    <h1>Example Page</h1>\r\n    <p>This response was written by a rule instead of coming from the server.</p>\r\n</body>\r\n</html>\r\n"
    return .init(text: "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=UTF-8\r\nCache-Control: no-store\r\nContent-Length: \(html.u8n)\r\n\r\n" + html)
  }
  static func groupID(_ k: DefaultTemplateGroupKey) -> UUID { UUID(uuidString: defGSpecs[k.rawValue].0)! }
  static func ruleID(_ k: DefaultTemplateRuleKey) -> UUID { UUID(uuidString: String(format: "D7E1A000-0000-4000-8000-%012lX", k.rawValue + 1))! }
  static func build(groupName: (DefaultTemplateGroupKey) -> String, ruleName: (DefaultTemplateRuleKey) -> String) -> DefaultTemplateSet {
    let groups = GK.allCases.map { k -> RGrp in
      let s = defGSpecs[k.rawValue]
      return .init(id: groupID(k), name: groupName(k), enabled: s.3, parentID: s.1.map(groupID), order: s.2 - 1)
    }
    let rules = DefaultTemplateRuleKey.allCases.map { k -> (Int, Int, Rule) in
      let s = defSpec(k)
      return (s.g.rawValue, s.p, .init(id: ruleID(k), name: ruleName(k), enabled: s.on, groupID: groupID(s.g), order: s.p - 1, conditions: s.c, actions: s.a))
    }.sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map(\.2)
    return .init(version: currentVersion, rootGroupID: groupID(.root), groups: groups, rules: rules,
      assets: [.init(placeholderID: exampleFileID, displayName: "example.dat", data: Data("Example file body served by a template rule.\n".utf8))])
  }
}
private func defSpec(_ k: DefaultTemplateRuleKey) -> DSpec {
  func r(_ f: CFld, _ op: ROp = .contains, _ v: String = "", _ nm: String? = nil, cs: Bool = false) -> RRow { tRow(f, op, v, nm, cs: cs, ncs: f.hasKeyCaseOption ? false : nil) }
  func s(_ g: GK, _ p: Int, on: Bool = false, m: RCG.Mode = .all, _ rows: [RRow], _ acts: [REAct]) -> DSpec { (g, p, on, .init(mode: m, rows: rows), acts) }
  func rwB(_ f: String, _ rep: String, _ syn: BodyFindSyntax = .regex, _ lang: String? = nil) -> REAct { .init(.rewriteBody(direction: .response, .init(find: f, replacement: rep, syntax: syn, caseSensitive: false, editorLanguage: lang))) }
  func mURL(_ m: URLEditAction.Mode, _ rep: String, _ f: String = "") -> REAct { .init(.modifyURL(.init(mode: m, find: f, replacement: rep))) }
  func ua(_ os: String, _ plat: String) -> [REAct] {
    let val = "Mozilla/5.0 (\(os)) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/123.0.0.0 Safari/537.36"
    let js = #"$1!function e(t,r){if(navigator.__defineGetter__?navigator.__defineGetter__("userAgent",function(){return r}):"#
      + #"Object.defineProperty&&Object.defineProperty(navigator,"userAgent",{get:function(){return r}}),t.navigator.userAgent!==r){"#
      + #"var n={get:function(){return r}};try{Object.defineProperty(t.navigator,"userAgent",n)}catch(i){"#
      + #"t.navigator=Object.create(navigator,{userAgent:n})}}}(window,""# + val + #"");"#
    return [tHS(.request, "user-agent", val), tHS(.request, "sec-ch-ua-platform", "\"\(plat)\""), rwB(#"(<script(?:(?!src).)*?>)"#, js, .regex, "html")]
  }
  let cApp = [r(.clientApp, .regex, #"com\.apple\.webkit|chrome|msedge"#)], cUrl = [r(.url, .regex, #"google\.com|example\.com"#)]
  let every = RCG(rows: [.init(field: .allSessions, op: .equals)]), rst: [REAct] = [.init(.closeConnection(.reset))], hd: [REAct] = [.init(.hide)]
  let exU = r(.url, .contains, "example.com"), exC = r(.url, .contains, "example.com", cs: true), nC = r(.method, .notContains, "CONNECT"), isC = r(.method, .contains, "CONNECT")
  func tl(_ p: Int, _ a: [REAct]) -> DSpec { (.tooling, p, false, every, a) }
  let logo = DefaultTemplateCatalog.logoDataURI
  return switch k {
  case .allowOnlyProcesses: s(.allowBlock, 1, m: .none, cApp, rst)
  case .allowOnlyHosts: s(.allowBlock, 2, m: .none, cUrl, rst)
  case .blockProcesses: s(.allowBlock, 3, cApp, rst)
  case .blockHosts: s(.allowBlock, 4, cUrl, rst)
  case .hideConnectTunnels: s(.filters, 1, [isC], hd)
  case .hideProcesses: s(.filters, 2, cApp, hd)
  case .showOnlyProcesses: s(.filters, 3, m: .none, cApp, hd)
  case .showOnlyHosts: s(.filters, 4, m: .none, cUrl, hd)
  case .hideHosts: s(.filters, 5, cUrl, hd)
  case .hideConnectsOfBlockedProcesses: s(.filters, 6, [r(.clientApp, .regex, "teams|ms teams|msteams|microsoftteams|microsoft teams"), isC], hd)
  case .showOnlyLocalhost: s(.filters, 7, m: .none, ["localhost", "127.0.0.1"].map { r(.host, .contains, $0) }, hd)
  case .mapRemoteLocalhost: s(.mapTraffic, 3, [exU], [mURL(.regex, "http://localhost:4000/$2", "(.*example.com/)(.*)")])
  case .mapRemoteURL: s(.mapTraffic, 4, [exU], [mURL(.set, "https://www.google.com")])
  case .redirect307:
    s(.mapTraffic, 5, [r(.method, .equals, "GET"), r(.url, .regex, #"^(example\.com|www\.example\.com|http:\/\/example.com|https:\/\/example.com|http:\/\/www.example.com)"#)],
      [.init(.rewriteStatus(.init(status: 307, reason: "Internal Redirect"))), tHS(.response, "Location", "https://www.example.com")])
  case .manualReturnConnect: s(.mapLocalManual, 1, on: true, [exU], [.init(.returnConnectTunnel)])
  case .manualReturnResponse: s(.mapLocalManual, 2, on: true, [exU, nC], [.init(.returnHandwritten(DefaultTemplateCatalog.exampleResponse))])
  case .fileReturnConnect: s(.mapLocalFile, 1, on: true, [exC], [.init(.returnConnectTunnel)])
  case .fileReturnResponse: s(.mapLocalFile, 2, on: true, [exC, nC], [.init(.returnFile(.init(assetID: DefaultTemplateCatalog.exampleFileID, headers: [])))])
  case .insertHTMLRegex: s(.modifyTraffic, 1, [exU], [rwB(#"<div[\n\r\s\S]*?<h1>"#, "<div><img src=\"\(logo)\"><h1>")])
  case .insertHTML: s(.modifyTraffic, 2, [exU], [rwB("<h1>Example Domain</h1>", "<img src=\"\(logo)\">\n<h1>Example Domain</h1>", .text, "html")])
  case .modifyImageEndpoint: s(.modifyTraffic, 3, [r(.url, .contains, "googlelogo", cs: true), r(.method, .equals, "GET")], [mURL(.set, "https://www.gstatic.com/ac/cb/youtube_logo_v2.svg")])
  case .userAgentChromeMac: tl(4, ua("Macintosh; Intel Mac OS X 10_14_6", "Mac"))
  case .userAgentChromeWindows: tl(5, ua("Windows NT 10.0; WOW64", "Windows"))
  case .bypassCORS: tl(2, [("Origin", "*"), ("Methods", "*"), ("Credentials", "true"), ("Headers", "*")].map { tHS(.response, "Access-Control-Allow-" + $0, $1) })
  case .noCaching: tl(1,
    [tHR(.request, "if-modified-since"), tHR(.request, "if-none-match"), tHS(.request, "pragma", "no-cache"), tHS(.request, "cache-control", "no-cache"),
     tHS(.response, "expires", "0"), tHR(.response, "last-modified"), tHR(.response, "etag"), tHS(.response, "cache-control", "no-cache")])
  case .blockCookies: tl(3, [tHR(.request, "Cookie"), tHR(.response, "Set-Cookie")])
  case .markLongLivingSessions: s(.uiMarks, 1, m: .any, ["websocket", "rpc", "grpc", "sse", "socketio"].map { r(.appProtocol, .equals, $0) }, [.init(.mark(.init(background: "#FF19FFFF")))])
  case .markScriptsAndJSON: s(.uiMarks, 2, m: .any, [r(.responseHeader, .regex, "javascript|json", "Content-Type"), r(.method, .contains, "GET")], [.init(.mark(.init(background: "#03FFFFFF")))])
  }
}
