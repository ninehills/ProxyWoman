import Foundation
import os

private typealias TPE = TrafficPolicyError
public struct TrafficFilterEntry: Sendable, Hashable, Codable, Identifiable {
  public var id = UUID()
  var enabled = true
  var matcher: RMat
}
public enum BlockDisplayMode: String, Sendable, Codable, CaseIterable { case show, hide }
public struct TrafficPolicyError: Sendable, Error, Equatable {
  public enum List: Sendable, Equatable { case allow, block, hostRules, global }
  public enum Code: String, Sendable, Equatable {
    case invalidHostPattern, invalidPort, invalidMethod, invalidPath, invalidScheme
    case unsupportedField, tooManyEntries, invalidProfile, duplicateID, invalidPattern
  }
  var list: List, index: Int? = nil, code: Code
}
struct TrafficAdmission: Equatable {
  enum Action: Equatable { case forward, block(entryID: UUID) }
  var action: Action, records: Bool, appliesRules: Bool, appliesNoCaching: Bool
  static let unchanged = Self(action: .forward, records: true, appliesRules: true, appliesNoCaching: false)
}
public struct TrafficPolicy: Sendable, Equatable, Codable {
  static let maxEntries = 256
  var allowEnabled = false, allowEntries: [TrafficFilterEntry] = [], blockEnabled = false
  var blockMode: BlockDisplayMode = .show, blockEntries: [TrafficFilterEntry] = [], noCaching = false, conditions = NetworkConditions()
  var allowActive: Bool { allowEnabled && allowEntries.contains(where: \.enabled) }
  var blockActive: Bool { blockEnabled && blockEntries.contains(where: \.enabled) }
  var affectsExchanges: Bool { allowActive || blockActive || noCaching }
  var hasAdvancedEntries: Bool { (allowEntries + blockEntries).contains { $0.matcher.isAdvanced } }
  var literalSubset: Self {
    var sub = self
    (sub.allowEntries, sub.blockEntries) = (allowEntries.filter { !$0.matcher.isAdvanced }, blockEntries.filter { !$0.matcher.isAdvanced })
    return sub
  }
  func validate() throws {
    var seen = Set<UUID>()
    func chk(_ ok: Bool, _ l: TPE.List, _ i: Int? = nil, _ c: TPE.Code) throws { if !ok { throw TPE(list: l, index: i, code: c) } }
    func chkID(_ id: UUID, _ l: TPE.List, _ i: Int) throws { try chk(seen.insert(id).inserted, l, i, .duplicateID) }
    try valEntries(allowEntries, .allow, chkID)
    try valEntries(blockEntries, .block, chkID)
    try chk(conditions.global?.profile.problem == nil, .global, nil, .invalidProfile)
    let hr = conditions.hostRules, cap = Lim().fieldBytes
    try chk(hr.count <= Self.maxEntries, .hostRules, nil, .tooManyEntries)
    for (i, r) in hr.enumerated() {
      try chkID(r.id, .hostRules, i)
      try chk(r.hostPattern.u8n <= cap && HostPattern.normalizedUserPattern(r.hostPattern) != nil, .hostRules, i, .invalidHostPattern)
      if let p = r.port { try chk((1...65_535).contains(p), .hostRules, i, .invalidPort) }
      try chk(r.selection.profile.problem == nil, .hostRules, i, .invalidProfile)
    }
  }
  func admission(request target: Target, explicitSend: Bool) -> TrafficAdmission { decide(target, explicitSend, false) }
  func admission(connectHost host: String, port: Int) -> TrafficAdmission { decide(.init(scheme: "https", host: host, port: port, method: "CONNECT", pathAndQuery: "/"), false, true) }
  private func decide(_ t: Target, _ exp: Bool, _ hostOnly: Bool) -> TrafficAdmission {
    let blocked = blockActive ? blockEntries.first { e in
      let m = e.matcher
      return e.enabled && (!hostOnly || (m.method == nil && m.path == .any && m.statusRange == nil && (m.scheme?.lo ?? "https") == "https")) && m.matches(t, status: nil)
    } : nil
    let allowed = !allowActive || exp || allowEntries.contains { $0.enabled && $0.matcher.matches(t, status: nil) }
    return blocked.map { .init(action: .block(entryID: $0.id), records: (blockMode == .show || exp) && allowed, appliesRules: false, appliesNoCaching: false) }
      ?? .init(action: .forward, records: allowed, appliesRules: allowed, appliesNoCaching: allowed && noCaching)
  }
}
private func valEntries(_ es: [TrafficFilterEntry], _ list: TPE.List, _ chkID: (UUID, TPE.List, Int) throws -> Void) throws {
  try req(es.count <= TPol.maxEntries, TPE(list: list, code: .tooManyEntries))
  for (i, e) in es.enumerated() {
    try chkID(e.id, list, i)
    let m = e.matcher
    try req(m.statusRange == nil && (list != .allow || (m.scheme == nil && m.method == nil && m.path == .any)), TPE(list: list, index: i, code: .unsupportedField))
    do { try m.validate() } catch let err as ValErr {
      let c: TPE.Code = switch err.code {
      case .invalidScheme: .invalidScheme
      case .invalidHostPattern: .invalidHostPattern
      case .invalidPort: .invalidPort
      case .invalidMethod: .invalidMethod
      case .invalidPath: .invalidPath
      case .invalidWildcard, .invalidRegex, .regexTooComplex: .invalidPattern
      case .fieldTooLong: err.field == .method ? .invalidMethod : err.field == .path ? .invalidPath : err.field == .scheme ? .invalidScheme : .invalidHostPattern
      default: .unsupportedField
      }
      throw TPE(list: list, index: i, code: c)
    }
  }
}
extension TrafficPolicy {
  private enum CodingKeys: String, CodingKey { case allowEnabled, allowEntries, blockEnabled, blockMode, blockEntries, noCaching, conditions }
  public init(from d: any Decoder) throws {
    let c = try d.container(keyedBy: CodingKeys.self)
    (allowEnabled, allowEntries, blockEnabled, blockMode) = (try c.dOpt(.allowEnabled, false), try c.dOpt(.allowEntries, []), try c.dOpt(.blockEnabled, false), try c.dOpt(.blockMode, .show))
    (blockEntries, noCaching, conditions) = (try c.dOpt(.blockEntries, []), try c.dOpt(.noCaching, false), try c.dOpt(.conditions, NetworkConditions()))
  }
}
enum TrafficPolicyStorage {
  static let schemaVersion = 2
  struct Loaded: Equatable { var policy: TrafficPolicy, keepsExtended: Bool }
  struct Encoded: Equatable { var legacy: Data?, extended: Data? }
  private struct Wrap: Codable { var schemaVersion: Int, policy: TPol }
  private struct Ver: Decodable { var schemaVersion: Int }
  static func encode(_ p: TPol) -> Encoded {
    .init(legacy: try? toJSON(p.literalSubset, sorted: false), extended: p.hasAdvancedEntries ? (try? toJSON(Wrap(schemaVersion: schemaVersion, policy: p))) : nil)
  }
  static func load(legacy: Data?, extended: Data?) -> Loaded {
    func mk(_ p: TPol, _ k: Bool = false) -> Loaded { .init(policy: p, keepsExtended: k) }
    let d = JSONDecoder(), leg = legacy.flatMap { (try? d.decode(TPol.self, from: $0)).flatMap { (try? $0.validate()) != nil ? $0 : nil } }
    guard let extended else { return mk(leg ?? TPol()) }
    if let v = try? d.decode(Ver.self, from: extended), v.schemaVersion > schemaVersion { return mk(leg ?? TPol(), true) }
    guard let w = try? d.decode(Wrap.self, from: extended), w.schemaVersion >= 1, (try? w.policy.validate()) != nil else { return mk(leg ?? TPol()) }
    let full = w.policy
    guard let leg, leg != TPol(), leg != full.literalSubset else { return mk(full) }
    var m = leg
    m.allowEntries += full.allowEntries.filter { $0.matcher.isAdvanced }
    m.blockEntries += full.blockEntries.filter { $0.matcher.isAdvanced }
    return mk((try? m.validate()) != nil ? m : leg)
  }
}
public final class TrafficPolicyProvider: Sendable {
  private let st: RLock<(policy: TPol, rev: UInt64)>, cache: PCache
  init(_ initial: TPol = TPol(), patternCache: PCache = .shared) { (st, cache) = (RLock((initial, 1)), patternCache) }
  func current() -> TPol { st.withLock(\.policy) }
  var revision: UInt64 { st.withLock(\.rev) }
  @discardableResult
  func publish(_ next: TPol) -> UInt64 {
    let prev = current()
    for (old, new) in [(prev.allowEntries, next.allowEntries), (prev.blockEntries, next.blockEntries)] {
      let known = old.indexBy(\.id)
      for e in new where e.enabled && !(known[e.id]?.enabled == true && known[e.id]?.matcher == e.matcher) { e.matcher.prepPats(in: cache) }
    }
    return st.withLock { s in
      (s.policy, s.rev) = (next, s.rev + 1)
      return s.rev
    }
  }
}
enum NetProfProb: String, Equatable { case downloadOutOfRange, uploadOutOfRange, latencyOutOfRange, lossOutOfRange }
public struct NetworkProfile: Sendable, Hashable, Codable {
  var downloadKbps: Int? = nil, uploadKbps: Int? = nil, latencyMs: Int = 0, lossPercent: Double = 0
  var isOffline: Bool { lossPercent >= 100 }
  var problem: NetProfProb? {
    if let d = downloadKbps, !(1...1_000_000).contains(d) { return .downloadOutOfRange }
    if let u = uploadKbps, !(1...1_000_000).contains(u) { return .uploadOutOfRange }
    return !(0...10_000).contains(latencyMs) ? .latencyOutOfRange : !(0.0...100.0).contains(lossPercent) ? .lossOutOfRange : nil
  }
}
extension NetworkProfile {
  private enum CodingKeys: String, CodingKey { case downloadKbps, uploadKbps, latencyMs, lossPercent }
  public init(from d: any Decoder) throws {
    let c = try d.container(keyedBy: CodingKeys.self)
    (downloadKbps, uploadKbps, latencyMs, lossPercent) = (try c.maybe(.downloadKbps), try c.maybe(.uploadKbps), try c.dOpt(.latencyMs, 0), try c.dOpt(.lossPercent, 0))
  }
}
private let presetTbl: [NetworkPreset: (Int?, Int?, Int, Double)] = [
  .offline: (nil, nil, 0, 100), .veryBad: (500, 500, 500, 10), .slow: (5000, 5000, 100, 1),
  .medium: (10000, 10000, 50, 0), .edge: (240, 200, 400, 0), .threeG: (780, 300, 100, 0),
  .lte: (40000, 8000, 50, 0), .wifi: (30000, 20000, 10, 0), .wifiAC: (200000, 80000, 5, 0),
]
public enum NetworkPreset: String, Sendable, Hashable, Codable, CaseIterable {
  case offline, veryBad, slow, medium, edge, threeG, lte, wifi, wifiAC
  var profile: NetworkProfile {
    let t = presetTbl[self]!
    return .init(downloadKbps: t.0, uploadKbps: t.1, latencyMs: t.2, lossPercent: t.3)
  }
}
public enum NetworkSelection: Sendable, Hashable, Codable {
  case preset(NetworkPreset), custom(NetworkProfile)
  var profile: NetworkProfile { if case .preset(let p) = self { p.profile } else if case .custom(let p) = self { p } else { NetworkProfile() } }
  var label: String { if case .preset(let p) = self { "preset.\(p.rawValue)" } else { "custom" } }
}
public struct HostNetworkRule: Sendable, Hashable, Codable, Identifiable {
  public var id = UUID()
  var enabled = true
  var hostPattern: String
  var port: Int? = nil
  var selection: NetworkSelection
}
struct ResolvedCond: Equatable {
  var selection: NetworkSelection, ruleID: UUID? = nil
  var profile: NetworkProfile { selection.profile }
  var label: String { selection.label }
}
struct NetworkConditions: Equatable, Codable {
  var enabled = false, global: NetworkSelection? = nil, hostRules: [HostNetworkRule] = []
  var isActive: Bool { enabled && (global != nil || hostRules.contains(where: \.enabled)) }
  func resolve(host: String, port: Int) -> ResolvedCond? {
    guard enabled else { return nil }
    let t = Target(scheme: "https", host: host, port: port, method: "GET", pathAndQuery: "/")
    if let r = hostRules.first(where: { $0.enabled && RMat(hostPattern: $0.hostPattern, port: $0.port).matches(t, status: nil) }) { return .init(selection: r.selection, ruleID: r.id) }
    return global.map { .init(selection: $0, ruleID: nil) }
  }
}
extension NetworkConditions {
  private enum CodingKeys: String, CodingKey { case enabled, global, hostRules }
  init(from d: any Decoder) throws {
    let c = try d.container(keyedBy: CodingKeys.self)
    (enabled, global, hostRules) = (try c.dOpt(.enabled, false), try c.maybe(.global), try c.dOpt(.hostRules, []))
  }
}
struct TrafficShaper {
  struct Config: Equatable {
    var bytesPerSecond: Int? = nil
    var latency: Duration, lossPercent: Double
  }
  private(set) var config: Config
  private var freeAt = Duration.zero, lastDue = Duration.zero
  init(_ config: Config) { self.config = config }
  mutating func reconfigure(_ config: Config) { self.config = config }
  mutating func delay(forChunkOf bytes: Int, at now: Duration, lossDraw: Double) -> Duration {
    let st = max(freeAt, now), c = config
    freeAt = c.bytesPerSecond.flatMap { $0 > 0 && bytes > 0 ? st + .nanoseconds((Int64(bytes) * 1_000_000_000) / Int64($0)) : nil } ?? st
    var due = freeAt + c.latency
    if c.lossPercent > 0, lossDraw < 1 - pow(1 - min(c.lossPercent / 100, 1), Double(max(1, (bytes + 1447) / 1448))) {
      due += min(.seconds(3), max(.milliseconds(200), c.latency * 4))
    }
    lastDue = max(due, lastDue)
    return lastDue - now
  }
}
