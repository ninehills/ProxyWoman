import FlowStore
import Foundation
import os

public struct TrafficFilterEntry: Sendable, Equatable, Hashable, Codable, Identifiable {
    public var id: UUID
    public var enabled: Bool
    public var matcher: RuleMatcher
    public init(id: UUID = UUID(), enabled: Bool = true, matcher: RuleMatcher) { (self.id, self.enabled, self.matcher) = (id, enabled, matcher) }
}

public enum BlockDisplayMode: String, Sendable, Equatable, Codable, CaseIterable { case show, hide }

public struct TrafficPolicyError: Error, Equatable, Sendable {
    public enum List: Sendable, Equatable { case allow, block, hostRules, global }
    public enum Code: String, Sendable, Equatable {
        case invalidHostPattern, invalidPort, invalidMethod, invalidPath, invalidScheme
        case unsupportedField, tooManyEntries, invalidProfile, duplicateID, invalidPattern
    }
    public var list: List
    public var index: Int?
    public var code: Code
    public init(list: List, index: Int?, code: Code) { (self.list, self.index, self.code) = (list, index, code) }
}

public struct TrafficAdmission: Sendable, Equatable {
    public enum Action: Sendable, Equatable { case forward, block(entryID: UUID) }
    public var action: Action
    public var records: Bool
    public var appliesRules: Bool
    public var appliesNoCaching: Bool
    public init(action: Action, records: Bool, appliesRules: Bool, appliesNoCaching: Bool) {
        (self.action, self.records, self.appliesRules, self.appliesNoCaching) = (action, records, appliesRules, appliesNoCaching)
    }
    public static let unchanged = TrafficAdmission(action: .forward, records: true, appliesRules: true, appliesNoCaching: false)
}

public struct TrafficPolicy: Sendable, Equatable, Codable {
    public static let maxEntries = 256
    public var allowEnabled = false
    public var allowEntries: [TrafficFilterEntry] = []
    public var blockEnabled = false
    public var blockMode: BlockDisplayMode = .show
    public var blockEntries: [TrafficFilterEntry] = []
    public var noCaching = false
    public var conditions = NetworkConditions()
    public init() {}

    private enum CodingKeys: String, CodingKey { case allowEnabled, allowEntries, blockEnabled, blockMode, blockEntries, noCaching, conditions }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        allowEnabled = try c.decodeIfPresent(Bool.self, forKey: .allowEnabled) ?? false
        allowEntries = try c.decodeIfPresent([TrafficFilterEntry].self, forKey: .allowEntries) ?? []
        blockEnabled = try c.decodeIfPresent(Bool.self, forKey: .blockEnabled) ?? false
        blockMode = try c.decodeIfPresent(BlockDisplayMode.self, forKey: .blockMode) ?? .show
        blockEntries = try c.decodeIfPresent([TrafficFilterEntry].self, forKey: .blockEntries) ?? []
        noCaching = try c.decodeIfPresent(Bool.self, forKey: .noCaching) ?? false
        conditions = try c.decodeIfPresent(NetworkConditions.self, forKey: .conditions) ?? NetworkConditions()
    }

    public var allowActive: Bool { allowEnabled && allowEntries.contains(where: \.enabled) }
    public var blockActive: Bool { blockEnabled && blockEntries.contains(where: \.enabled) }
    public var affectsExchanges: Bool { allowActive || blockActive || noCaching }
    public var hasAdvancedEntries: Bool { (allowEntries + blockEntries).contains { $0.matcher.usesAdvancedSyntax } }
    public var literalSubset: TrafficPolicy {
        var sub = self
        (sub.allowEntries, sub.blockEntries) = (allowEntries.filter { !$0.matcher.usesAdvancedSyntax }, blockEntries.filter { !$0.matcher.usesAdvancedSyntax })
        return sub
    }

    public func validate() throws {
        var seen = Set<UUID>()
        func checkID(_ id: UUID, _ list: TrafficPolicyError.List, _ index: Int) throws {
            guard seen.insert(id).inserted else { throw TrafficPolicyError(list: list, index: index, code: .duplicateID) }
        }
        try Self.validateEntries(allowEntries, list: .allow, checkID: checkID)
        try Self.validateEntries(blockEntries, list: .block, checkID: checkID)
        if let g = conditions.global, g.profile.problem != nil { throw TrafficPolicyError(list: .global, index: nil, code: .invalidProfile) }
        guard conditions.hostRules.count <= Self.maxEntries else { throw TrafficPolicyError(list: .hostRules, index: nil, code: .tooManyEntries) }
        let cap = RulesLimits().fieldBytes
        for (i, r) in conditions.hostRules.enumerated() {
            try checkID(r.id, .hostRules, i)
            guard r.hostPattern.utf8.count <= cap, HostPattern.normalizedUserPattern(r.hostPattern) != nil else { throw TrafficPolicyError(list: .hostRules, index: i, code: .invalidHostPattern) }
            if let port = r.port, !(1...65_535).contains(port) { throw TrafficPolicyError(list: .hostRules, index: i, code: .invalidPort) }
            if r.selection.profile.problem != nil { throw TrafficPolicyError(list: .hostRules, index: i, code: .invalidProfile) }
        }
    }

    private static func validateEntries(_ entries: [TrafficFilterEntry], list: TrafficPolicyError.List, checkID: (UUID, TrafficPolicyError.List, Int) throws -> Void) throws {
        guard entries.count <= maxEntries else { throw TrafficPolicyError(list: list, index: nil, code: .tooManyEntries) }
        for (i, entry) in entries.enumerated() {
            try checkID(entry.id, list, i)
            let m = entry.matcher
            if m.statusRange != nil || (list == .allow && (m.scheme != nil || m.method != nil || m.path != .any)) {
                throw TrafficPolicyError(list: list, index: i, code: .unsupportedField)
            }
            do { try m.validate() } catch let e as RuleValidationError { throw TrafficPolicyError(list: list, index: i, code: code(for: e)) }
        }
    }

    private static func code(for e: RuleValidationError) -> TrafficPolicyError.Code {
        switch e.code {
        case .invalidScheme: .invalidScheme
        case .invalidHostPattern: .invalidHostPattern
        case .invalidPort: .invalidPort
        case .invalidMethod: .invalidMethod
        case .invalidPath: .invalidPath
        case .invalidWildcard, .invalidRegex, .regexTooComplex: .invalidPattern
        case .fieldTooLong: e.field == .method ? .invalidMethod : e.field == .path ? .invalidPath : e.field == .scheme ? .invalidScheme : .invalidHostPattern
        default: .unsupportedField
        }
    }

    public func admission(request target: HTTPMessageTarget, explicitSend: Bool) -> TrafficAdmission {
        decide(target, explicitSend: explicitSend, hostOnly: false)
    }
    public func admission(connectHost host: String, port: Int) -> TrafficAdmission {
        decide(HTTPMessageTarget(scheme: "https", host: host, port: port, method: "CONNECT", pathAndQuery: "/"), explicitSend: false, hostOnly: true)
    }

    private func decide(_ target: HTTPMessageTarget, explicitSend: Bool, hostOnly: Bool) -> TrafficAdmission {
        let blocked = blockActive ? blockEntries.first { e in
            guard e.enabled else { return false }
            if hostOnly {
                let m = e.matcher
                guard m.method == nil, m.path == .any, m.statusRange == nil, m.scheme.map({ $0.lowercased() == "https" }) ?? true else { return false }
            }
            return e.matcher.matches(target, status: nil)
        } : nil
        let allowed = !allowActive || explicitSend || allowEntries.contains { $0.enabled && $0.matcher.matches(target, status: nil) }
        if let blocked { return TrafficAdmission(action: .block(entryID: blocked.id), records: (blockMode == .show || explicitSend) && allowed, appliesRules: false, appliesNoCaching: false) }
        return allowed
            ? TrafficAdmission(action: .forward, records: true, appliesRules: true, appliesNoCaching: noCaching)
            : TrafficAdmission(action: .forward, records: false, appliesRules: false, appliesNoCaching: false)
    }
}

public enum TrafficPolicyStorage {
    public static let schemaVersion = 2
    public struct Loaded: Sendable, Equatable {
        public var policy: TrafficPolicy
        public var keepsExtended: Bool
        public init(policy: TrafficPolicy, keepsExtended: Bool) { (self.policy, self.keepsExtended) = (policy, keepsExtended) }
    }
    public struct Encoded: Sendable, Equatable {
        public var legacy: Data?
        public var extended: Data?
    }
    private struct Wrapper: Codable {
        var schemaVersion: Int
        var policy: TrafficPolicy
    }
    private struct VersionOnly: Decodable { var schemaVersion: Int }

    public static func encode(_ policy: TrafficPolicy) -> Encoded {
        let legacy = try? JSONEncoder().encode(policy.literalSubset)
        guard policy.hasAdvancedEntries else { return Encoded(legacy: legacy, extended: nil) }
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return Encoded(legacy: legacy, extended: try? enc.encode(Wrapper(schemaVersion: schemaVersion, policy: policy)))
    }

    public static func load(legacy: Data?, extended: Data?) -> Loaded {
        let leg = legacy.flatMap { (try? JSONDecoder().decode(TrafficPolicy.self, from: $0)).flatMap { (try? $0.validate()) != nil ? $0 : nil } }
        guard let extended else { return Loaded(policy: leg ?? TrafficPolicy(), keepsExtended: false) }
        if let v = try? JSONDecoder().decode(VersionOnly.self, from: extended), v.schemaVersion > schemaVersion {
            return Loaded(policy: leg ?? TrafficPolicy(), keepsExtended: true)
        }
        guard let w = try? JSONDecoder().decode(Wrapper.self, from: extended), w.schemaVersion >= 1, (try? w.policy.validate()) != nil else {
            return Loaded(policy: leg ?? TrafficPolicy(), keepsExtended: false)
        }
        let full = w.policy
        guard let leg, leg != TrafficPolicy(), leg != full.literalSubset else { return Loaded(policy: full, keepsExtended: false) }
        var merged = leg
        merged.allowEntries += full.allowEntries.filter { $0.matcher.usesAdvancedSyntax }
        merged.blockEntries += full.blockEntries.filter { $0.matcher.usesAdvancedSyntax }
        return Loaded(policy: (try? merged.validate()) != nil ? merged : leg, keepsExtended: false)
    }
}

public final class TrafficPolicyProvider: Sendable {
    private let state: OSAllocatedUnfairLock<(policy: TrafficPolicy, revision: UInt64)>
    private let patternCache: PatternCache

    public init(_ initial: TrafficPolicy = TrafficPolicy(), patternCache: PatternCache = .shared) {
        (self.state, self.patternCache) = (OSAllocatedUnfairLock(initialState: (initial, 1)), patternCache)
    }
    public func current() -> TrafficPolicy { state.withLock(\.policy) }
    public var revision: UInt64 { state.withLock(\.revision) }

    @discardableResult
    public func publish(_ next: TrafficPolicy) -> UInt64 {
        let prev = current()
        for (old, new) in [(prev.allowEntries, next.allowEntries), (prev.blockEntries, next.blockEntries)] {
            let known = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for e in new where e.enabled {
                if let k = known[e.id], k.enabled, k.matcher == e.matcher { continue }
                e.matcher.preparePatterns(in: patternCache)
            }
        }
        return state.withLock { s in
            (s.policy, s.revision) = (next, s.revision + 1)
            return s.revision
        }
    }
}

public enum NetworkProfileProblem: String, Sendable, Equatable { case downloadOutOfRange, uploadOutOfRange, latencyOutOfRange, lossOutOfRange }

public struct NetworkProfile: Sendable, Equatable, Hashable, Codable {
    public var downloadKbps: Int?
    public var uploadKbps: Int?
    public var latencyMs: Int
    public var lossPercent: Double

    public init(downloadKbps: Int?, uploadKbps: Int?, latencyMs: Int, lossPercent: Double) {
        (self.downloadKbps, self.uploadKbps, self.latencyMs, self.lossPercent) = (downloadKbps, uploadKbps, latencyMs, lossPercent)
    }
    public var isOffline: Bool { lossPercent >= 100 }
    public var problem: NetworkProfileProblem? {
        if let d = downloadKbps, !(1...1_000_000).contains(d) { return .downloadOutOfRange }
        if let u = uploadKbps, !(1...1_000_000).contains(u) { return .uploadOutOfRange }
        return !(0...10_000).contains(latencyMs) ? .latencyOutOfRange : !(0.0...100.0).contains(lossPercent) ? .lossOutOfRange : nil
    }
    private enum CodingKeys: String, CodingKey { case downloadKbps, uploadKbps, latencyMs, lossPercent }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        downloadKbps = try c.decodeIfPresent(Int.self, forKey: .downloadKbps)
        uploadKbps = try c.decodeIfPresent(Int.self, forKey: .uploadKbps)
        latencyMs = try c.decodeIfPresent(Int.self, forKey: .latencyMs) ?? 0
        lossPercent = try c.decodeIfPresent(Double.self, forKey: .lossPercent) ?? 0
    }
}

public enum NetworkPreset: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case offline, veryBad, slow, medium, edge, threeG, lte, wifi, wifiAC
    private static let table: [Self: NetworkProfile] = [
        .offline: .init(downloadKbps: nil, uploadKbps: nil, latencyMs: 0, lossPercent: 100),
        .veryBad: .init(downloadKbps: 500, uploadKbps: 500, latencyMs: 500, lossPercent: 10),
        .slow: .init(downloadKbps: 5000, uploadKbps: 5000, latencyMs: 100, lossPercent: 1),
        .medium: .init(downloadKbps: 10000, uploadKbps: 10000, latencyMs: 50, lossPercent: 0),
        .edge: .init(downloadKbps: 240, uploadKbps: 200, latencyMs: 400, lossPercent: 0),
        .threeG: .init(downloadKbps: 780, uploadKbps: 300, latencyMs: 100, lossPercent: 0),
        .lte: .init(downloadKbps: 40000, uploadKbps: 8000, latencyMs: 50, lossPercent: 0),
        .wifi: .init(downloadKbps: 30000, uploadKbps: 20000, latencyMs: 10, lossPercent: 0),
        .wifiAC: .init(downloadKbps: 200000, uploadKbps: 80000, latencyMs: 5, lossPercent: 0),
    ]
    public var profile: NetworkProfile { Self.table[self]! }
}

public enum NetworkSelection: Sendable, Equatable, Hashable, Codable {
    case preset(NetworkPreset), custom(NetworkProfile)
    public var profile: NetworkProfile { if case .preset(let p) = self { p.profile } else if case .custom(let p) = self { p } else { fatalError() } }
    public var label: String { if case .preset(let p) = self { "preset.\(p.rawValue)" } else { "custom" } }
}

public struct HostNetworkRule: Sendable, Equatable, Hashable, Codable, Identifiable {
    public var id: UUID
    public var enabled: Bool
    public var hostPattern: String
    public var port: Int?
    public var selection: NetworkSelection
    public init(id: UUID = UUID(), enabled: Bool = true, hostPattern: String, port: Int? = nil, selection: NetworkSelection) {
        (self.id, self.enabled, self.hostPattern, self.port, self.selection) = (id, enabled, hostPattern, port, selection)
    }
}

public struct ResolvedCondition: Sendable, Equatable {
    public var selection: NetworkSelection
    public var ruleID: UUID?
    public var profile: NetworkProfile { selection.profile }
    public var label: String { selection.label }
}

public struct NetworkConditions: Sendable, Equatable, Codable {
    public var enabled = false
    public var global: NetworkSelection?
    public var hostRules: [HostNetworkRule] = []
    public init() {}

    private enum CodingKeys: String, CodingKey { case enabled, global, hostRules }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        global = try c.decodeIfPresent(NetworkSelection.self, forKey: .global)
        hostRules = try c.decodeIfPresent([HostNetworkRule].self, forKey: .hostRules) ?? []
    }

    public func resolve(host: String, port: Int) -> ResolvedCondition? {
        guard enabled else { return nil }
        let target = HTTPMessageTarget(scheme: "https", host: host, port: port, method: "GET", pathAndQuery: "/")
        if let rule = hostRules.first(where: { $0.enabled && RuleMatcher(hostPattern: $0.hostPattern, port: $0.port).matches(target, status: nil) }) {
            return ResolvedCondition(selection: rule.selection, ruleID: rule.id)
        }
        return global.map { ResolvedCondition(selection: $0, ruleID: nil) }
    }
    public var isActive: Bool { enabled && (global != nil || hostRules.contains(where: \.enabled)) }
}

public struct TrafficShaper: Sendable {
    public struct Config: Sendable, Equatable {
        public var bytesPerSecond: Int?
        public var latency: Duration
        public var lossPercent: Double
        public init(bytesPerSecond: Int?, latency: Duration, lossPercent: Double) { (self.bytesPerSecond, self.latency, self.lossPercent) = (bytesPerSecond, latency, lossPercent) }
    }
    public private(set) var config: Config
    private var freeAt = Duration.zero, lastDue = Duration.zero
    public init(_ config: Config) { self.config = config }
    public mutating func reconfigure(_ config: Config) { self.config = config }

    public mutating func delay(forChunkOf bytes: Int, at now: Duration, lossDraw: Double) -> Duration {
        let start = max(freeAt, now)
        freeAt = (config.bytesPerSecond.flatMap { $0 > 0 && bytes > 0 ? start + .nanoseconds((Int64(bytes) * 1_000_000_000) / Int64($0)) : nil }) ?? start
        var due = freeAt + config.latency
        if config.lossPercent > 0 {
            let prob = 1 - pow(1 - min(config.lossPercent / 100, 1), Double(max(1, (bytes + 1447) / 1448)))
            if lossDraw < prob { due += min(.seconds(3), max(.milliseconds(200), config.latency * 4)) }
        }
        lastDue = max(due, lastDue)
        return lastDue - now
    }
}
