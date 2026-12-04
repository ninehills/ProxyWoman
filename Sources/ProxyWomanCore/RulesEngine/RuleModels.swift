import Foundation
import os

typealias RLock<T> = OSAllocatedUnfairLock<T>
typealias Head = HTTPMessageHead
typealias Target = HTTPMessageTarget
typealias RDir = HTTPMessageDirection
typealias MutVal = HTTPMutationValidator
typealias MutErr = HTTPMutationError
typealias RCode = RuleOutcomeCode
typealias MSum = RuleMatchSummary
typealias Lim = RulesLimits
typealias PCache = PatternCache
typealias RxAl = RegexAllowance
typealias HF = HeaderField
typealias RO = RuleOutcome
typealias MRes = MatchRes
typealias RRow = ConditionRow
typealias CFld = ConditionField
typealias ROp = ConditionOperator
typealias RCG = ConditionGroup
typealias RMat = RuleMatcher
typealias RxPat = RegexPattern
typealias RxRes = RegexMatchResult
typealias Facts = ExchangeFacts
typealias FileID = RegularFileIdentity
typealias BAct = BodyRewriteAction
typealias BStep = BodyRewriteStep
typealias GenResp = GeneratedResponse
typealias TPol = TrafficPolicy
typealias ReqDec = RequestRuleDecision
typealias ResDec = ResponseRuleDecision
typealias DirRes = DirectoryResolution
typealias CInp = ConditionInput
typealias REAct = RuleAction
typealias AKind = ActionKind
typealias RSnap = RuleSnapshot
typealias RGrp = RuleGroup
typealias MAsset = ManagedAsset
typealias OFErr = OwnedFileError
typealias OFBud = OwnedFileBudgets
typealias OFRun = OwnedFileRunner
typealias BPeek = BodyPeek
typealias BPlan = BodyMatchPlan
typealias BCodec = BodyContentCodec
typealias TCodec = BodyTextCodec
typealias ValErr = RuleValidationError
typealias EvPt = EvaluationPoint
typealias FAnn = FlowAnnotation
typealias MRem = MapRemoteAction
typealias MLoc = MapLocalAction
typealias MDir = MapLocalDirectoryAction
extension RLock where State: Sendable { init(_ v: State) { self.init(initialState: v) } }
func req(_ ok: Bool, _ err: @autoclosure () -> any Error) throws { if !ok { throw err() } }
func chkCancel() throws { try Task.checkCancellation() }
func toJSON<T: Encodable>(_ v: T, sorted: Bool = true) throws -> Data {
  let e = JSONEncoder()
  if sorted { e.outputFormatting = [.sortedKeys] }
  return try e.encode(v)
}
func isDigit(_ b: UInt8) -> Bool { b >= 48 && b <= 57 }
func isAlpha(_ b: UInt8) -> Bool { (b >= 65 && b <= 90) || (b >= 97 && b <= 122) }
@inline(__always) func asciiLo(_ b: UInt8) -> UInt8 { (b >= 65 && b <= 90) ? (b | 32) : b }
@inline(__always) func withU8<R>(_ s: String, _ body: (U8Buf) throws -> R) rethrows -> R {
  if let r = try s.utf8.withContiguousStorageIfAvailable(body) { return r }
  var c = s
  return try c.withUTF8(body)
}
@inline(__always) func isASCII(_ s: String) -> Bool { withU8(s) { !$0.contains { $0 >= 0x80 } } }
@inline(__always) func asciiLoBytes(_ s: String) -> [UInt8] { withU8(s) { $0.map(asciiLo) } }
func wholeU8<C: Collection>(_ b: C, _ maxD: Int = 18) -> Int? where C.Element == UInt8 {
  !b.isEmpty && b.count <= maxD && b.allSatisfy(isDigit) ? b.reduce(0) { $0 * 10 + Int($1 - 48) } : nil
}
func wholeNum(_ s: String) -> Int? { wholeU8(s.utf8) }
func u8Str<C: Collection>(_ b: C) -> String where C.Element == UInt8 { String(decoding: b, as: UTF8.self) }
func dict<K: Hashable, V>(_ xs: [(K, V)]) -> [K: V] { Dictionary(uniqueKeysWithValues: xs) }
extension Data { func withU8<R>(_ f: (U8Buf) throws -> R) rethrows -> R { try withUnsafeBytes { try f($0.bindMemory(to: UInt8.self)) } } }
extension StringProtocol {
  var trimWS: String { trimmingCharacters(in: .whitespaces) }
  var trimAll: String { trimmingCharacters(in: .whitespacesAndNewlines) }
  var lo: String { lowercased() }
  var u8n: Int { utf8.count }
  var unbracket: String { hasPrefix("[") && hasSuffix("]") ? String(dropFirst().dropLast()) : String(self) }
  func splits(_ c: Character, _ max: Int = .max) -> [Self.SubSequence] { split(separator: c, maxSplits: max, omittingEmptySubsequences: false) }
}
extension Sequence {
  func indexBy<K: Hashable>(_ key: (Element) -> K) -> [K: Element] { Dictionary(map { (key($0), $0) }, uniquingKeysWith: { a, _ in a }) }
}
extension Array {
  func mapMut(_ f: (Int, inout Element) throws -> Void) rethrows -> Self {
    var out = self
    for i in out.indices { try f(i, &out[i]) }
    return out
  }
}
extension Array where Element == HF { func hdr(_ n: String) -> String? { values(for: n).first } }
extension HF { init(_ n: String, _ v: String) { self.init(name: n, value: v) } }
extension RO { init(_ id: UUID, _ c: RCode, _ i: Int? = nil) { self.init(ruleID: id, code: c, actionIndex: i) } }
extension Head {
  func withHeaders(_ hs: [HF]) -> Self {
    switch self {
    case .request(let t, _): .request(t, headers: hs)
    case .response(let s, let r, _): .response(status: s, reason: r, headers: hs)
    }
  }
}
extension KeyedDecodingContainer {
  func dec<T: Decodable>(_ k: Key) throws -> T { try decode(T.self, forKey: k) }
  func maybe<T: Decodable>(_ k: Key) throws -> T? { try decodeIfPresent(T.self, forKey: k) }
  func dOpt<T: Decodable>(_ k: Key, _ def: T) throws -> T { try decodeIfPresent(T.self, forKey: k) ?? def }
}
extension KeyedEncodingContainer {
  mutating func enc<T: Encodable>(_ v: T, _ k: Key) throws { try encode(v, forKey: k) }
  mutating func encOpt<T: Encodable>(_ v: T?, _ k: Key) throws { try encodeIfPresent(v, forKey: k) }
}
public struct RulesLimits: Sendable, Equatable {
  var configBytes = 8_388_608, fieldBytes = 8_192, ticketCount = 64, ticketsPerContext = 8, ticketSeconds = 120
  var breakpointBodyBytes = 52_428_800, breakpointSpoolBytes = 268_435_456, editorBodyBytes = 8_388_608, editorMemoryBytes = 33_554_432
  var ioChunkBytes = 65_536, ioBufferBytes = 4_194_304, assetFileBytes = 536_870_912, assetStoreBytes = 2_147_483_648
  var composeBodyBytes = 536_870_912, composeSpoolBytes = 1_073_741_824, composeSends = 10, minimumFreeDiskBytes = 268_435_456
  var headerBytes = 65_536, headerFields = 256, rewriteBodyBytes = 8_388_608, rewriteSeconds = 30, rewriteTotalSeconds = 600
  var ruleActions = 16, ruleConditionRows = 32, ruleCount = 500, groupDepth = 3, migrationNoticePairs = 2_000
  var markTextBytes = 256, commentBytes = 4_096, conditionBodyBytes = 52_428_800, conditionBodyTotalSeconds = 60
  var handwrittenResponseBytes = 65_536, delayMillisecondsMax = 60_000, packFileBytes = 134_217_728, packExpandedBytes = 268_435_456
  var packAssetBytes = 67_108_864, packEntries = 600, packManifestBytes = 65_536, packGroups = 500, bodyScanMemoryBytes = 16_777_216
  public init(minimumFreeDiskBytes: Int = 268_435_456, groupDepth: Int = 3) { (self.minimumFreeDiskBytes, self.groupDepth) = (minimumFreeDiskBytes, groupDepth) }
}
public enum EvaluationPoint: Int, Comparable, Codable, Sendable {
  case connect = 0, request, response, completion
  public static func < (l: Self, r: Self) -> Bool { l.rawValue < r.rawValue }
}
public enum ConditionField: String, Codable, Sendable, CaseIterable, Hashable {
  case allSessions, scheme, host, port, method, pathAndQuery, statusCode
  case url, path, queryString, queryParam, requestHeader, responseHeader, requestCookie, responseCookie
  case requestBody, responseBody, requestBodySize, responseBodySize, sessionState, durationMs, requestTime
  case requestDate, clientHTTPVersion, upstreamHTTPVersion, clientTLSVersion, upstreamTLSVersion, certificate
  case clientIP, remoteIP, clientApp, appProtocol, rulesModified, comment, cookie, tlsVersion, magicString
  var knowPoint: EvPt {
    switch self {
    case .allSessions, .url, .scheme, .host, .port, .method, .requestTime, .requestDate, .clientIP, .clientApp, .rulesModified, .comment: .connect
    case .statusCode, .responseHeader, .responseCookie, .responseBody, .upstreamHTTPVersion, .upstreamTLSVersion, .certificate, .remoteIP, .cookie, .tlsVersion: .response
    case .responseBodySize, .sessionState, .durationMs: .completion
    default: .request
    }
  }
}
public enum ConditionOperator: String, Codable, Sendable, CaseIterable, Hashable {
  case equals, startsWith, inRange, hostPattern, wildcard, regexWhole
  case notEquals, contains, notContains, endsWith, isEmpty, isNotEmpty, regex
  case greaterThan, greaterOrEqual, lessThan, lessOrEqual, before, after, exists, doesNotExist, afterOrEqual, beforeOrEqual
}
public struct ConditionRow: Codable, Sendable, Hashable {
  var field: CFld, name: String? = nil, op: ROp, value = "", caseSensitive = false, nameCaseSensitive: Bool? = nil
  var nameCS: Bool { nameCaseSensitive ?? field.legacyNameCaseSensitive }
}
public enum Occurrence: Codable, Sendable, Hashable { case any, times(ClosedRange<Int>) }
public struct ConditionGroup: Codable, Sendable, Hashable {
  public enum Mode: String, Codable, Sendable, CaseIterable { case all, any, none }
  var mode: Mode, occurrence: Occurrence, rows: [RRow]
  public init(mode: Mode = .all, occurrence: Occurrence = .any, rows: [ConditionRow] = []) { (self.mode, self.occurrence, self.rows) = (mode, occurrence, rows) }
  func evaluate(_ inp: CInp, allowance al: RxAl, cache c: PCache = .shared, limits lim: Lim = Lim()) -> CondVerdict { evalConds(self, inp, al, c, lim) }
}
public enum ActionKind: Codable, Sendable, Hashable {
  case returnFile(MapLocalAction), returnDirectory(MapLocalDirectoryAction, pathPrefix: String), mapRemote(MapRemoteAction)
  case editHeaders(direction: HTTPMessageDirection, operations: [HeaderEdit])
  case breakpoint(direction: HTTPMessageDirection, mode: BreakpointPauseMode)
  case rewriteBody(direction: HTTPMessageDirection, BodyRewriteAction), rewriteStatus(RewriteStatusAction)
  case mark(MarkAction), comment(CommentAction), hide, modifyURL(URLEditAction), modifyQuery(QueryEditAction)
  case editCookies(direction: HTTPMessageDirection, operations: [CookieEdit]), delay(milliseconds: Int)
  case returnHandwritten(HandwrittenResponse), returnPreset(PresetResponse), closeConnection(CloseMode)
  case returnConnectTunnel, noDecrypt, magicString(String)
  private var res: Self { if case .magicString(let t) = self { MagicStringAction.effectiveKind(t) } else { self } }
  var direction: RDir? {
    switch res {
    case .returnDirectory, .mapRemote, .modifyURL, .modifyQuery, .returnConnectTunnel, .noDecrypt: .request
    case .rewriteStatus: .response
    case .editHeaders(let d, _), .breakpoint(let d, _), .rewriteBody(let d, _), .editCookies(let d, _): d
    default: nil
    }
  }
  var isIntrinsicallyFinal: Bool {
    if case .magicString(let t) = self, MagicStringAction.isExit(t) { return true }
    return switch res {
    case .returnFile, .returnDirectory, .hide, .returnHandwritten, .returnPreset, .closeConnection, .returnConnectTunnel, .noDecrypt: true
    default: false
    }
  }
  var isAnnotation: Bool { switch res { case .mark, .comment, .hide: true default: false } }
  var isConnectOnly: Bool { res == .noDecrypt || res == .returnConnectTunnel }
  var canRunAtConnect: Bool { switch res { case .mark, .comment, .hide, .noDecrypt, .returnConnectTunnel, .closeConnection: true default: false } }
}
public struct RuleAction: Codable, Sendable, Hashable {
  var kind: AKind, isFinal: Bool
  init(_ kind: AKind, isFinal: Bool = false) { (self.kind, self.isFinal) = (kind, isFinal) }
  var isFinalEffective: Bool { isFinal || kind.isIntrinsicallyFinal }
}
extension RCode {
  init(_ r: String) { self = Self(rawValue: r)! }
  static let finalStop = Self("finalStop"), skippedAfterFinal = Self("skippedAfterFinal")
  static let occurrenceSkipped = Self("occurrenceSkipped"), responseAlreadyLocal = Self("responseAlreadyLocal")
  static let patternTimedOut = Self("patternTimedOut"), patternDisabled = Self("patternDisabled")
  static let unknownSize = Self("unknownSize"), appUnknown = Self("appUnknown"), notApplicableOffline = Self("notApplicableOffline")
}
public struct RuleGroup: Identifiable, Codable, Sendable, Hashable {
  public var id = UUID()
  var name: String, enabled = true, parentID: UUID? = nil, order = 0
}
public struct Rule: Identifiable, Codable, Sendable, Hashable {
  public var id = UUID()
  var name: String, enabled = true, groupID: UUID? = nil, order = 0, conditions = RCG(), actions: [REAct], note: String? = nil
}
public enum MigrationChangeClass: Int, Codable, Sendable { case finalAction = 1, laterSeesEarlier = 2, sequentialRewrite = 3 }
public struct MigrationPair: Codable, Sendable, Hashable { var changeClass: MigrationChangeClass, higherRuleID: UUID, lowerRuleID: UUID }
public struct MigrationReport: Codable, Sendable, Equatable {
  var pairs: [MigrationPair]
  var isEmpty: Bool { pairs.isEmpty }
}
public struct MigrationNotice: Codable, Sendable, Equatable {
  var report: MigrationReport, migratedFromSchema: Int, acknowledged = false, omittedPairCount = 0
}
extension MigrationNotice {
  private enum CodingKeys: String, CodingKey { case report, migratedFromSchema, acknowledged, omittedPairCount }
  public init(from d: any Decoder) throws {
    let c = try d.container(keyedBy: CodingKeys.self)
    (report, migratedFromSchema, acknowledged, omittedPairCount) = (try c.dec(.report), try c.dec(.migratedFromSchema), try c.dec(.acknowledged), try c.dOpt(.omittedPairCount, 0))
  }
}
struct SnapReqs: Equatable {
  var requestBody = false, responseBody = false, clientApp = false, completion = false, connect = false, connectClientApp = false
  var isEmpty: Bool { !requestBody && !responseBody && !clientApp && !completion && !connect }
}
public struct RuleSnapshot: Codable, Sendable, Equatable {
  struct Cache: Equatable {
    struct S { var order: [Rule]?, canHide: Bool?, reqs: SnapReqs?, reqP: BPlan?, resP: BPlan? }
    private let lock = RLock(S())
    func get<T: Sendable>(_ kp: WritableKeyPath<S, T?> & Sendable, _ make: () -> T) -> T {
      if let v = lock.withLock({ $0[keyPath: kp] }) { return v }
      let v = make()
      lock.withLock { if $0[keyPath: kp] == nil { $0[keyPath: kp] = v } }
      return v
    }
    static func == (l: Self, r: Self) -> Bool { true }
  }
  var schemaVersion = 4, revision: UInt64
  var groups: [RGrp] = [] { didSet { cache = Cache() } }
  var rules: [Rule] { didSet { cache = Cache() } }
  var templatesInstalled = false, migrationNotice: MigrationNotice?, templatesVersion: Int?, templatesGroupID: UUID?
  private var cache = Cache()
  private enum CodingKeys: String, CodingKey { case schemaVersion, revision, groups, rules, templatesInstalled, migrationNotice, templatesVersion, templatesGroupID }
  init(revision: UInt64, groups: [RGrp] = [], rules: [Rule], templatesInstalled: Bool = false, migrationNotice: MigrationNotice? = nil, templatesVersion: Int? = nil, templatesGroupID: UUID? = nil) {
    (self.revision, self.groups, self.rules, self.templatesInstalled, self.migrationNotice, self.templatesVersion, self.templatesGroupID) = (
      revision, groups, rules, templatesInstalled, migrationNotice, templatesVersion, templatesGroupID)
  }
  var evaluationOrder: [Rule] { cache.get(\.order, buildOrder) }
  var canHideAtRequestPoint: Bool { cache.get(\.canHide) { evaluationOrder.contains { $0.conditions.judgmentPoint < .response && $0.actions.contains { $0.kind == .hide } } } }
  var requirements: SnapReqs {
    cache.get(\.reqs) {
      var r = SnapReqs()
      for rule in evaluationOrder {
        if rule.atConnect { (r.connect, r.connectClientApp) = (true, r.connectClientApp || rule.conditions.rows.contains { $0.field == .clientApp }) }
        if rule.isConnectOnlyRule { continue }
        for row in rule.conditions.rows {
          if row.field == .requestBody { r.requestBody = true }
          else if row.field == .responseBody { r.responseBody = true }
          else if row.field == .clientApp { r.clientApp = true }
        }
        if rule.conditions.judgmentPoint == .completion { r.completion = true }
      }
      return r
    }
  }
  func bodyMatchPlan(for d: RDir) -> BPlan { cache.get(d == .request ? \.reqP : \.resP) { BPlan(rules: evaluationOrder, direction: d) } }
  private func buildOrder() -> [Rule] {
    enum N { case r(Rule), g(RGrp) }
    var byP: [UUID?: [(Int, Int, Int, N)]] = [:], out: [Rule] = [], seen = Set<UUID>()
    for (i, r) in rules.enumerated() where r.enabled { byP[r.groupID, default: []].append((r.order, 0, i, .r(r))) }
    for (i, g) in groups.enumerated() where g.enabled { byP[g.parentID, default: []].append((g.order, 1, i, .g(g))) }
    func walk(_ p: UUID?) {
      for (_, _, _, n) in (byP[p] ?? []).sorted(by: { ($0.0, $0.1, $0.2) < ($1.0, $1.1, $1.2) }) {
        if case .r(let r) = n { out.append(r.expandingMagicStrings()) }
        else if case .g(let g) = n, seen.insert(g.id).inserted { walk(g.id) }
      }
    }
    walk(nil)
    return out
  }
}
final class RuleHitCounter: Sendable {
  private let st = RLock((ex: [UUID: Int](), conn: [UUID: Int]()))
  @discardableResult func recordHit(_ id: UUID) -> Int {
    st.withLock {
      $0.ex[id, default: 0] += 1
      return $0.ex[id]!
    }
  }
  @discardableResult func recordConnectHit(_ id: UUID) -> Int {
    st.withLock {
      $0.conn[id, default: 0] += 1
      return $0.conn[id]!
    }
  }
  func count(_ id: UUID) -> Int { st.withLock { $0.ex[id] ?? 0 } }
  func reset(_ id: UUID) { st.withLock { ($0.ex[id], $0.conn[id]) = (nil, nil) } }
  func snapshot() -> [UUID: Int] { st.withLock(\.ex) }
}
private func warmSnap(_ s: RSnap) -> Bool {
  _ = s.evaluationOrder
  let q = s.requirements
  if q.requestBody { _ = s.bodyMatchPlan(for: .request) }
  if q.responseBody { _ = s.bodyMatchPlan(for: .response) }
  return q.connect
}
public final class RuleSnapshotProvider: Sendable {
  private let st: RLock<(snap: RSnap, on: Bool, conn: Bool)>
  let patternCache: PCache, hits = RuleHitCounter()
  init(_ initial: RSnap = RSnap(revision: 0, rules: []), patternCache: PCache = .shared) {
    (st, self.patternCache) = (RLock((initial, true, warmSnap(initial))), patternCache)
  }
  func current() -> RSnap { st.withLock(\.snap) }
  var isEnabled: Bool { st.withLock(\.on) }
  func setEnabled(_ on: Bool) { st.withLock { $0.on = on } }
  func active() -> RSnap? { st.withLock { $0.on ? $0.snap : nil } }
  func activeAtConnect() -> RSnap? { st.withLock { $0.on && $0.conn ? $0.snap : nil } }
  func publish(_ snap: RSnap) {
    let prev = current().rules.indexBy(\.id), next = snap.rules.indexBy(\.id)
    for r in snap.rules where r.enabled {
      if let old = prev[r.id], old.enabled, !old.patsDiffer(from: r) { continue }
      r.prepPats(in: patternCache)
    }
    for (id, r) in prev where !(next[id]?.sameNoOrd(as: r) ?? false) { hits.reset(id) }
    let conn = warmSnap(snap)
    st.withLock { ($0.snap, $0.conn) = (snap, conn) }
  }
}
extension Rule {
  fileprivate func sameNoOrd(as o: Self) -> Bool {
    var m = o
    (m.order, m.groupID) = (order, groupID)
    return self == m
  }
  fileprivate func patsDiffer(from o: Self) -> Bool {
    func rws(_ r: Self) -> [BAct] { r.actions.compactMap { if case .rewriteBody(_, let rw) = $0.kind, rw.hasPat { rw } else { nil } } }
    return conditions != o.conditions || editRxs != o.editRxs || rws(self) != rws(o)
  }
}
enum RuleRoute: Equatable {
  case original, remote(MRem), local(MLoc), localDirectory(DirectoryRoute), generated(GenResp), close(CloseMode, ruleID: UUID)
}
struct DirectoryRoute: Equatable { var action: MDir, subpath: DirSubpath, method: String }
struct RequestRuleDecision: Equatable {
  var effectiveHead: Head, route: RuleRoute, breakpoint: BreakpointPauseMode? = nil, matches: MSum
  var bodyRewrites: [BStep] = [], rulesModified = false, carry: RuleCarry? = nil, annotations: [FAnn] = [], delayMilliseconds = 0
}
struct RespRep: Equatable {
  enum Kind: Equatable { case file(MLoc), generated(GenResp), close(CloseMode) }
  var kind: Kind, ruleID: UUID, actionIndex: Int?
  init(_ k: Kind, _ id: UUID, _ idx: Int?) { (kind, ruleID, actionIndex) = (k, id, idx) }
  var route: RuleRoute? { if case .file(let a) = kind { .local(a) } else if case .generated(let r) = kind { .generated(r) } else { nil } }
}
struct RespCarry: Equatable {
  var finalStop: RuleCarry.FinalStop?
  var status: Int, headers: [HF], body: BPeek = .notCollected
  static func from(_ h: Head) -> Self { .init(finalStop: nil, status: { if case .response(let c, _, _) = h { c } else { 0 } }(), headers: h.headers) }
}
struct ResponseRuleDecision: Equatable {
  var effectiveHead: Head, breakpoint: BreakpointPauseMode?, matches: MSum
  var bodyRewrites: [BStep] = [], statusRewrite: Int? = nil, statusReason: String? = nil, rulesModified = false
  var annotations: [FAnn] = [], recordedRequestActions: [RecordedRequestAction] = []
  var replacement: RespRep? = nil, delayMilliseconds = 0, carry: RespCarry
}
struct CompletionRuleDecision: Equatable { var matches: MSum, annotations: [FAnn] = [] }
struct RuleEvaluationError: Error, Equatable {
  let mutation: MutErr, matches: MSum
  var annotations: [FAnn] = []
}
enum ConnTool { case decrypt, tunnel }
struct ConnDec: Equatable {
  enum Disposition: Equatable { case proceed, noDecrypt, close(CloseMode, ruleID: UUID) }
  var disposition: Disposition = .proceed
  var matches: MSum, annotations: [FAnn] = [], finalStop: RuleCarry.FinalStop? = nil
}
struct ExchangeFacts: Equatable {
  enum AppLookup: Equatable { case known(ClientApp), unknown, notApplicable }
  var clientIP: String? = nil, remoteIP: String? = nil, clientHTTPVersion: HTTPWireVersion? = nil, upstreamHTTPVersion: HTTPWireVersion? = nil
  var clientTLSVersion: String? = nil, upstreamTLSVersion: String? = nil, certificate: CertificateSummary? = nil
  var app: AppLookup = .notApplicable, requestStartedAt: Date = .now, timeZone: TimeZone = .current
  var comment: String? = nil, rulesModified = false, isPausedAtBreakpoint = false
}
struct CompletionFacts: Equatable {
  enum SessionState: String { case completed, failed, tunnel }
  var state: SessionState, durationMilliseconds: Int, responseWireBytes: Int? = nil
}
struct ConditionInput {
  var target: Target, requestHeaders: [HF] = [], response: (status: Int, headers: [HF])? = nil
  var facts = Facts(), completion: CompletionFacts? = nil, requestBody: BPeek = .notCollected, responseBody: BPeek = .notCollected, bRxLim: Duration? = nil
}
struct CondVerdict: Equatable { var result: MRes, notes: [RCode] = [] }
