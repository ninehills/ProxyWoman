import Foundation

public enum BreakpointPauseMode: String, Sendable, Hashable, Codable { case headers, fullBody }
public enum RemotePathPolicy: Sendable, Hashable, Codable { case preserve, replace(String) }
public enum MissingFilePolicy: String, Sendable, Hashable, Codable { case notFound, network }
public struct MapRemoteAction: Sendable, Hashable, Codable {
  var targetScheme: String, targetHost: String, targetPort: Int, path: RemotePathPolicy, preserveCredentials = false
  func target(applyingTo orig: Target) -> Target {
    let pq = if case .replace(let rep) = path { rep } else { orig.pathAndQuery }
    return .init(scheme: targetScheme.lo, host: targetHost.unbracket.lo, port: targetPort, method: orig.method, pathAndQuery: pq)
  }
  func sameOrig(as o: Self) -> Bool { targetScheme.lo == o.targetScheme.lo && targetHost.unbracket.lo == o.targetHost.unbracket.lo && targetPort == o.targetPort }
}
public struct MapLocalAction: Sendable, Hashable, Codable {
  var assetID: UUID
  var status = 200
  var headers: [HF]
}
public struct MapLocalDirectoryAction: Sendable, Hashable, Codable {
  static let maxBookmarkBytes = 65_536
  var bookmark: Data, displayName: String, servesIndex = true, missing: MissingFilePolicy = .notFound, headers: [HF] = []
}
public enum LegacyRuleAction: Sendable, Hashable, Codable {
  case mapLocal(MapLocalAction), mapLocalDirectory(MapLocalDirectoryAction), mapRemote(MapRemoteAction)
  case editHeaders(direction: HTTPMessageDirection, operations: [HeaderEdit])
  case breakpoint(direction: HTTPMessageDirection, mode: BreakpointPauseMode)
  case rewriteBody(direction: HTTPMessageDirection, BodyRewriteAction), rewriteStatus(RewriteStatusAction)
  var direction: RDir {
    switch self {
    case .mapLocal, .mapLocalDirectory, .mapRemote: .request
    case .rewriteStatus: .response
    case .editHeaders(let d, _), .breakpoint(let d, _), .rewriteBody(let d, _): d
    }
  }
}
struct LegRule: Hashable, Codable, Identifiable { var id: UUID, name: String, enabled: Bool, order: Int, matcher: RuleMatcher, action: LegacyRuleAction }
public struct RuleValidationError: Sendable, Error, Equatable {
  public enum Code: String, Sendable, Equatable {
    case fieldTooLong, invalidScheme, invalidHostPattern, invalidPort, invalidMethod, invalidPath
    case invalidStatusRange, statusRangeNotAllowed, invalidStatus, invalidTarget, invalidHeaderEdit
    case invalidWildcard, invalidRegex, regexTooComplex, invalidDirectory, directoryNeedsPrefix
    case emptyFind, findTooLong, invalidOperator, tooManyConditions, tooManyActions, noActions
    case actionNotAllowedAtJudgmentPoint, tooManyRules, groupTooDeep, unknownGroup, groupCycle, duplicateID
    case invalidMarkColor, markTextTooLong, emptyComment, emptyCommentFind, commentTooLong
    case conditionNameRequired, unexpectedConditionName, invalidConditionName, invalidConditionValue
    case actionNotAllowedAtCompletion, invalidURLEdit, invalidQueryEdit, invalidCookieEdit, emptyEditFind, invalidDelay
    case invalidHandwrittenResponse, handwrittenResponseTooLarge, presetNeedsLocation, invalidPresetField
    case invalidMagicString, connectActionCondition, connectActionMixed, invalidStreamJSONPath
  }
  public enum Field: Sendable, Equatable {
    case name, scheme, hostPattern, port, method, path, statusRange
    case mapStatus, mapHeaders, directory, targetScheme, targetHost, targetPort, targetPath
    case bodyFind, bodyReplacement, streamJSONPath, rewriteStatus, headerEdit(index: Int), action(index: Int)
    case conditions, group, markColor, markForeground, markText, commentText, commentFind, conditionRow(index: Int)
  }
  var code: Code, field: Field, mutation: MutErr? = nil
}
public enum PathMatch: Sendable, Hashable, Codable { case any, exact(String), prefix(String), wildcard(String), regex(String) }
enum MatchRes: Equatable { case matched, noMatch, patternTimedOut, patternDisabled }
public struct RuleMatcher: Sendable, Hashable, Codable {
  var scheme: String? = nil, hostPattern: String? = nil, port: Int? = nil, method: String? = nil
  var path: PathMatch = .any, statusRange: ClosedRange<Int>? = nil, hostSyntax: PatternSyntax = .literal
  static let maxRegexHostBytes = 255
  var isAdvanced: Bool { hostSyntax != .literal || { if case .wildcard = path { true } else if case .regex = path { true } else { false } }() }
  func matches(_ t: Target, status: Int?, cache: PCache = .shared) -> Bool { evaluate(t, status: status, cache: cache) == .matched }
  func evaluate(_ t: Target, status: Int?, cache c: PCache = .shared) -> MRes {
    if let scheme, scheme.lo != t.scheme.lo { return .noMatch }
    if let port, port != t.port { return .noMatch }
    if let method, method != t.method { return .noMatch }
    if let statusRange, !(status.map(statusRange.contains) ?? false) { return .noMatch }
    if let hp = hostPattern {
      let h = hostAccepts(hp, t.host, c)
      if h != .matched { return h }
    }
    let pq = t.pathAndQuery
    return switch path {
    case .any: .matched
    case .exact(let v): pq.utf8.elementsEqual(v.utf8) ? .matched : .noMatch
    case .prefix(let v): pq.utf8.starts(with: v.utf8) ? .matched : .noMatch
    case .wildcard(let v): (try? c.wildcard(v))?.matches(pq) == true ? .matched : .noMatch
    case .regex(let v): (try? c.regex(v, .whole, false)).map { mapRxM($0.matches(pq)) } ?? .noMatch
    }
  }
  func hasDisabledPattern(in c: PCache = .shared) -> Bool {
    (hostSyntax == .regex && hostPattern.map { c.rxDisabled($0, .whole, true) } == true)
      || { if case .regex(let v) = path { c.rxDisabled(v, .whole, false) } else { false } }()
  }
  func prepPats(in c: PCache = .shared) {
    if let hp = hostPattern {
      if hostSyntax == .wildcard { _ = try? c.wildcard(Self.wildHost(hp)) }
      else if hostSyntax == .regex { try? c.prepRegex(hp, .whole, true) }
    }
    if case .wildcard(let v) = path { _ = try? c.wildcard(v) }
    else if case .regex(let v) = path { try? c.prepRegex(v, .whole, false) }
  }
  private func hostAccepts(_ pat: String, _ host: String, _ c: PCache) -> MRes {
    switch hostSyntax {
    case .literal: Self.hostMatches(pat, host: host) ? .matched : .noMatch
    case .wildcard: (try? c.wildcard(Self.wildHost(pat)))?.matches(Self.wildHost(host)) == true ? .matched : .noMatch
    case .regex: {
      let n = Self.wildHost(host)
      guard n.u8n <= Self.maxRegexHostBytes, let rx = try? c.regex(pat, .whole, true) else { return .noMatch }
      return mapRxM(rx.matches(n))
    }()
    }
  }
  static func wildHost(_ p: String) -> String {
    let n = HostPattern.normalize(p)
    return canonIPv6(n) ?? n
  }
  static func hostMatches(_ pat: String, host: String) -> Bool { HostPattern.matches(wildHost(pat), host: wildHost(host)) }
  static func canonIPv6(_ text: String) -> String? {
    guard text.contains(":") else { return nil }
    var addr = in6_addr(), buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
    guard inet_pton(AF_INET6, text, &addr) == 1, inet_ntop(AF_INET6, &addr, &buf, socklen_t(buf.count)) != nil else { return nil }
    return u8Str(buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) })
  }
  var migRows: [RRow] {
    var rows: [RRow] = []
    func add(_ f: CFld, _ op: ROp, _ v: String, _ cs: Bool = false) { rows.append(.init(field: f, op: op, value: v, caseSensitive: cs)) }
    if let scheme { add(.scheme, .equals, scheme) }
    if let hp = hostPattern { add(.host, hostSyntax == .literal ? .hostPattern : hostSyntax == .wildcard ? .wildcard : .regexWhole, hp) }
    if let port { add(.port, .equals, String(port)) }
    if let method { add(.method, .equals, method, true) }
    switch path {
    case .any: break
    case .exact(let v): add(.pathAndQuery, .equals, v, true)
    case .prefix(let v): add(.pathAndQuery, .startsWith, v, true)
    case .wildcard(let v): add(.pathAndQuery, .wildcard, v, true)
    case .regex(let v): add(.pathAndQuery, .regexWhole, v, true)
    }
    if let sr = statusRange { add(.statusCode, .inRange, "\(sr.lowerBound)-\(sr.upperBound)") }
    return rows
  }
}
extension RuleMatcher {
  private enum CodingKeys: String, CodingKey { case scheme, hostPattern, port, method, path, statusRange, hostSyntax }
  public init(from d: any Decoder) throws {
    let c = try d.container(keyedBy: CodingKeys.self)
    (scheme, hostPattern, port, method) = (try c.maybe(.scheme), try c.maybe(.hostPattern), try c.maybe(.port), try c.maybe(.method))
    (path, statusRange, hostSyntax) = (try c.dec(.path), try c.maybe(.statusRange), try c.dOpt(.hostSyntax, .literal))
  }
  public func encode(to e: any Encoder) throws {
    var c = e.container(keyedBy: CodingKeys.self)
    try c.encOpt(scheme, .scheme)
    try c.encOpt(hostPattern, .hostPattern)
    try c.encOpt(port, .port)
    try c.encOpt(method, .method)
    try c.enc(path, .path)
    try c.encOpt(statusRange, .statusRange)
    if hostSyntax != .literal { try c.enc(hostSyntax, .hostSyntax) }
  }
}
extension RRow {
  enum LegRead: Equatable { case matcher(RuleMatcher), unsupported, badVal }
  var legRead: LegRead {
    switch field {
    case .allSessions: .matcher(RMat())
    case .scheme: op == .equals && !caseSensitive ? .matcher(.init(scheme: value)) : .unsupported
    case .host: caseSensitive ? .unsupported : op == .hostPattern ? .matcher(.init(hostPattern: value, hostSyntax: .literal))
      : op == .wildcard ? .matcher(.init(hostPattern: value, hostSyntax: .wildcard))
      : op == .regexWhole ? .matcher(.init(hostPattern: value, hostSyntax: .regex)) : .unsupported
    case .port: op != .equals ? .unsupported : wholeU8(value.utf8, 9).map { .matcher(.init(port: $0)) } ?? .badVal
    case .method: op == .equals && caseSensitive ? .matcher(.init(method: value)) : .unsupported
    case .pathAndQuery: !caseSensitive ? .unsupported : op == .equals ? .matcher(.init(path: .exact(value)))
      : op == .startsWith ? .matcher(.init(path: .prefix(value)))
      : op == .wildcard ? .matcher(.init(path: .wildcard(value)))
      : op == .regexWhole ? .matcher(.init(path: .regex(value))) : .unsupported
    case .statusCode: op != .inRange ? .unsupported : {
      let b = value.utf8
      return b.firstIndex(of: 45).flatMap { d in
        guard let lo = wholeU8(b[..<d], 9), let hi = wholeU8(b[b.index(after: d)...], 9), lo <= hi else { return nil }
        return .matcher(.init(statusRange: lo...hi))
      } ?? .badVal
    }()
    default: .unsupported
    }
  }
  var legacyMatcher: RMat? { if case .matcher(let m) = legRead { m } else { nil } }
}
extension ConditionGroup {
  var judgmentPoint: EvPt { rows.reduce(.connect) { max($0, $1.knowPoint) } }
  fileprivate var fixedMat: RMat? {
    var m = RMat(), seen = Set<CFld>()
    for r in rows {
      guard seen.insert(r.field).inserted, let s = r.legacyMatcher else { return nil }
      switch r.field {
      case .scheme: m.scheme = s.scheme
      case .host: (m.hostPattern, m.hostSyntax) = (s.hostPattern, s.hostSyntax)
      case .port: m.port = s.port
      case .method: m.method = s.method
      case .pathAndQuery: m.path = s.path
      case .statusCode: m.statusRange = s.statusRange
      default: return nil
      }
    }
    return m
  }
}
struct SimpleRule: Equatable { var matcher: RuleMatcher, action: LegacyRuleAction, mode: ConditionGroup.Mode }
extension AKind {
  init(migrating a: LegacyRuleAction, matcher m: RMat) {
    self = switch a {
    case .mapLocal(let f): .returnFile(f)
    case .mapLocalDirectory(let d): .returnDirectory(d, pathPrefix: { if case .prefix(let p) = m.path { p } else { "" } }())
    case .mapRemote(let r): .mapRemote(r)
    case .editHeaders(let d, let ops): .editHeaders(direction: d, operations: ops)
    case .breakpoint(let d, let bm): .breakpoint(direction: d, mode: bm)
    case .rewriteBody(let d, let rw): .rewriteBody(direction: d, rw)
    case .rewriteStatus(let rw): .rewriteStatus(rw)
    }
  }
  fileprivate var legAction: LegacyRuleAction? {
    switch self {
    case .returnFile(let f): .mapLocal(f)
    case .returnDirectory(let d, _): .mapLocalDirectory(d)
    case .mapRemote(let r): .mapRemote(r)
    case .editHeaders(let d, let ops): ops.allSatisfy(\.isLegacyOp) ? .editHeaders(direction: d, operations: ops) : nil
    case .breakpoint(let d, let m): .breakpoint(direction: d, mode: m)
    case .rewriteBody(let d, let rw): rw.operation == .findReplace ? .rewriteBody(direction: d, rw) : nil
    case .rewriteStatus(let rw): .rewriteStatus(rw)
    default: nil
    }
  }
}
extension Rule {
  init(migrating l: LegRule) {
    self.init(id: l.id, name: l.name, enabled: l.enabled, groupID: nil, order: l.order, conditions: .init(rows: l.matcher.migRows), actions: [.init(AKind(migrating: l.action, matcher: l.matcher))], note: nil)
  }
  init(id: UUID, name: String, enabled: Bool, order: Int, matcher: RMat, action: LegacyRuleAction) {
    self.init(migrating: .init(id: id, name: name, enabled: enabled, order: order, matcher: matcher, action: action))
  }
  init(id: UUID, name: String, enabled: Bool, order: Int, matcher: RMat, annotation: AKind) {
    precondition(annotation.isAnnotation, "annotation required")
    self.init(id: id, name: name, enabled: enabled, groupID: nil, order: order, conditions: .init(rows: matcher.migRows), actions: [.init(annotation)], note: nil)
  }
  private var asSingle: (REAct, RMat)? {
    guard actions.count == 1, let o = actions.first, !o.isFinal, conditions.occurrence == .any, let m = conditions.fixedMat else { return nil }
    return (o, m)
  }
  var simple: SimpleRule? {
    guard let (o, m) = asSingle else { return nil }
    if case .returnDirectory(_, let p) = o.kind, m.path != .prefix(p) { return nil }
    return o.kind.legAction.map { .init(matcher: m, action: $0, mode: conditions.mode) }
  }
  var simpleAnnotation: SimpleAnnRule? {
    guard let (o, m) = asSingle, o.kind.isAnnotation else { return nil }
    return .init(matcher: m, kind: o.kind, mode: conditions.mode)
  }
  var oldEditorForm: OldForm? { simple.map(OldForm.legacy) ?? simpleAnnotation.map(OldForm.annotation) }
}
private func mapRxM(_ r: RxRes) -> MRes { r == .matched ? .matched : r == .timedOut ? .patternTimedOut : r == .disabled ? .patternDisabled : .noMatch }
enum MigAnalyze {
  static func report(for rules: [LegRule]) -> MigrationReport {
    var pairs: [MigrationPair] = []
    eachPair(in: rules) { pairs.append($0) }
    return .init(pairs: pairs)
  }
  static func eachPair(in rules: [LegRule], _ body: (MigrationPair) -> Void) {
    let on = rules.filter(\.enabled)
    for (pos, hi) in on.enumerated() {
      let chg: Bool = switch hi.action {
      case .mapLocal, .mapLocalDirectory, .mapRemote, .rewriteStatus: true
      default: hi.matcher.statusRange != nil
      }
      guard chg else { continue }
      for lo in on[(pos + 1)...] {
        func emit(_ c: MigrationChangeClass) { body(.init(changeClass: c, higherRuleID: hi.id, lowerRuleID: lo.id)) }
        func ov(_ ign: Bool = true) -> Bool { mayOverlap(hi.matcher, lo.matcher, ign) }
        switch hi.action {
        case .mapLocal, .mapLocalDirectory: if ov() { emit(.finalAction) }
        default: break
        }
        if readsChg(hi, lo) { emit(.laterSeesEarlier) }
        switch (hi.action, lo.action) {
        case (.rewriteStatus, .rewriteStatus): if ov(false) { emit(.sequentialRewrite) }
        case (.mapRemote, .mapRemote), (.mapRemote, .mapLocal), (.mapRemote, .mapLocalDirectory): if ov() { emit(.sequentialRewrite) }
        default: break
        }
      }
    }
  }
  static func mayOverlap(_ a: RMat, _ b: RMat, _ ignS: Bool = true) -> Bool {
    if let x = a.scheme, let y = b.scheme, x.lo != y.lo { return false }
    if let x = a.port, let y = b.port, x != y { return false }
    if let x = a.method, let y = b.method, x != y { return false }
    if !ignS, let x = a.statusRange, let y = b.statusRange, !x.overlaps(y) { return false }
    if let x = a.hostPattern, let y = b.hostPattern, a.hostSyntax == .literal, b.hostSyntax == .literal, hostDisjoint(x, y) { return false }
    return switch (a.path, b.path) {
    case (.exact(let x), .exact(let y)): x.utf8.elementsEqual(y.utf8)
    case (.exact(let x), .prefix(let p)), (.prefix(let p), .exact(let x)): x.utf8.starts(with: p.utf8)
    case (.prefix(let x), .prefix(let y)): x.utf8.starts(with: y.utf8) || y.utf8.starts(with: x.utf8)
    default: true
    }
  }
}
private func readsChg(_ hi: LegRule, _ lo: LegRule) -> Bool {
  if case .mapRemote(let r) = hi.action, affects(r, hi.matcher, lo.matcher) { return true }
  if case .rewriteStatus = hi.action, lo.matcher.statusRange != nil, MigAnalyze.mayOverlap(hi.matcher, lo.matcher) { return true }
  if hi.matcher.statusRange != nil, case .mapRemote(let r) = lo.action { return affects(r, lo.matcher, hi.matcher) }
  return false
}
private func affects(_ r: MRem, _ m: RMat, _ t: RMat) -> Bool {
  let rp = if case .replace = r.path { t.path != .any } else { false }
  guard t.scheme != nil || t.hostPattern != nil || t.port != nil || rp else { return false }
  var sent = RMat(scheme: r.targetScheme, hostPattern: r.targetHost, port: r.targetPort, method: m.method, path: m.path)
  if case .replace(let rep) = r.path { sent.path = .exact(rep) }
  return MigAnalyze.mayOverlap(t, m) || MigAnalyze.mayOverlap(t, sent)
}
private func hostDisjoint(_ a: String, _ b: String) -> Bool {
  func parse(_ p: String) -> (sub: Bool, v: String)?? {
    let n = HostPattern.normalize(p)
    if n == "*" { return .some(nil) }
    if n.hasPrefix("*.") {
      let s = String(n.dropFirst())
      return s.count > 1 && !s.contains("*") ? (true, s) : nil
    }
    return !n.isEmpty && !n.contains("*") ? (false, RMat.canonIPv6(n) ?? n) : nil
  }
  guard let l = parse(a), let r = parse(b), let lv = l, let rv = r else { return false }
  return switch (lv.sub, rv.sub) {
  case (false, false): lv.v != rv.v
  case (true, true): !(lv.v.hasSuffix(rv.v) || rv.v.hasSuffix(lv.v))
  case (false, true): !(lv.v.count > rv.v.count && lv.v.hasSuffix(rv.v))
  case (true, false): !(rv.v.count > lv.v.count && rv.v.hasSuffix(lv.v))
  }
}
