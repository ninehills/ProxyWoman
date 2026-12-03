import FlowStore
import Foundation
import os

public struct RulesLimits: Sendable, Equatable {
    public var configBytes: Int
    public var fieldBytes: Int
    public var recordedMatches: Int
    public var ticketCount: Int
    public var ticketsPerContext: Int
    public var ticketSeconds: Int
    public var breakpointBodyBytes: Int
    public var breakpointSpoolBytes: Int
    public var editorBodyBytes: Int
    public var editorMemoryBytes: Int
    public var ioChunkBytes: Int
    public var ioBufferBytes: Int
    public var assetFileBytes: Int
    public var assetStoreBytes: Int
    public var composeBodyBytes: Int
    public var composeSpoolBytes: Int
    public var composeSends: Int
    public var minimumFreeDiskBytes: Int
    public var headerBytes: Int
    public var headerFields: Int
    public var rewriteBodyBytes: Int
    public var rewriteSeconds: Int
    public var rewriteTotalSeconds: Int
    public var ruleActions: Int
    public var ruleConditionRows: Int
    public var ruleCount: Int
    public var groupDepth: Int
    public var migrationNoticePairs: Int
    public var markTextBytes: Int
    public var commentBytes: Int
    public var conditionBodyBytes: Int
    public var conditionBodyTotalSeconds: Int
    public var bodyScanMemoryBytes: Int
    public var handwrittenResponseBytes: Int
    public var delayMillisecondsMax: Int
    public var packFileBytes: Int
    public var packExpandedBytes: Int
    public var packAssetBytes: Int
    public var packEntries: Int
    public var packManifestBytes: Int
    public var packGroups: Int

    public init(
        configBytes: Int = 8_388_608, fieldBytes: Int = 8_192, recordedMatches: Int = 256,
        ticketCount: Int = 64, ticketsPerContext: Int = 8, ticketSeconds: Int = 120,
        breakpointBodyBytes: Int = 52_428_800, breakpointSpoolBytes: Int = 268_435_456,
        editorBodyBytes: Int = 8_388_608, editorMemoryBytes: Int = 33_554_432,
        ioChunkBytes: Int = 65_536, ioBufferBytes: Int = 4_194_304,
        assetFileBytes: Int = 536_870_912, assetStoreBytes: Int = 2_147_483_648,
        composeBodyBytes: Int = 536_870_912, composeSpoolBytes: Int = 1_073_741_824, composeSends: Int = 10,
        minimumFreeDiskBytes: Int = 268_435_456, headerBytes: Int = 65_536, headerFields: Int = 256,
        rewriteBodyBytes: Int = 8_388_608, rewriteSeconds: Int = 30, rewriteTotalSeconds: Int = 600,
        ruleActions: Int = 16, ruleConditionRows: Int = 32, ruleCount: Int = 500, groupDepth: Int = 3,
        migrationNoticePairs: Int = 2_000, markTextBytes: Int = 256, commentBytes: Int = 4_096,
        conditionBodyBytes: Int = 52_428_800, conditionBodyTotalSeconds: Int = 60,
        handwrittenResponseBytes: Int = 65_536, delayMillisecondsMax: Int = 60_000,
        packFileBytes: Int = 134_217_728, packExpandedBytes: Int = 268_435_456,
        packAssetBytes: Int = 67_108_864, packEntries: Int = 600, packManifestBytes: Int = 65_536,
        packGroups: Int = 500, bodyScanMemoryBytes: Int = 16_777_216
    ) {
        (self.configBytes, self.fieldBytes, self.recordedMatches, self.ticketCount, self.ticketsPerContext, self.ticketSeconds) = (
            configBytes, fieldBytes, recordedMatches, ticketCount, ticketsPerContext, ticketSeconds)
        (self.breakpointBodyBytes, self.breakpointSpoolBytes, self.editorBodyBytes, self.editorMemoryBytes, self.ioChunkBytes, self.ioBufferBytes) = (
            breakpointBodyBytes, breakpointSpoolBytes, editorBodyBytes, editorMemoryBytes, ioChunkBytes, ioBufferBytes)
        (self.assetFileBytes, self.assetStoreBytes, self.composeBodyBytes, self.composeSpoolBytes, self.composeSends, self.minimumFreeDiskBytes) = (
            assetFileBytes, assetStoreBytes, composeBodyBytes, composeSpoolBytes, composeSends, minimumFreeDiskBytes)
        (self.headerBytes, self.headerFields, self.rewriteBodyBytes, self.rewriteSeconds, self.rewriteTotalSeconds, self.ruleActions) = (
            headerBytes, headerFields, rewriteBodyBytes, rewriteSeconds, rewriteTotalSeconds, ruleActions)
        (self.ruleConditionRows, self.ruleCount, self.groupDepth, self.migrationNoticePairs, self.markTextBytes, self.commentBytes) = (
            ruleConditionRows, ruleCount, groupDepth, migrationNoticePairs, markTextBytes, commentBytes)
        (self.conditionBodyBytes, self.conditionBodyTotalSeconds, self.bodyScanMemoryBytes, self.handwrittenResponseBytes, self.delayMillisecondsMax) = (
            conditionBodyBytes, conditionBodyTotalSeconds, bodyScanMemoryBytes, handwrittenResponseBytes, delayMillisecondsMax)
        (self.packFileBytes, self.packExpandedBytes, self.packAssetBytes, self.packEntries, self.packManifestBytes, self.packGroups) = (
            packFileBytes, packExpandedBytes, packAssetBytes, packEntries, packManifestBytes, packGroups)
    }
}

public enum EvaluationPoint: Int, Comparable, Codable, Sendable {
    case connect = 0, request, response, completion
    public static func < (lhs: EvaluationPoint, rhs: EvaluationPoint) -> Bool { lhs.rawValue < rhs.rawValue }
}

public enum ConditionField: String, Codable, Sendable, CaseIterable, Hashable {
    case allSessions, scheme, host, port, method, pathAndQuery, statusCode
    case url, path, queryString, queryParam, requestHeader, responseHeader, requestCookie, responseCookie
    case requestBody, responseBody, requestBodySize, responseBodySize, sessionState, durationMs, requestTime
    case requestDate, clientHTTPVersion, upstreamHTTPVersion, clientTLSVersion, upstreamTLSVersion, certificate
    case clientIP, remoteIP, clientApp, appProtocol, rulesModified, comment, cookie, tlsVersion, magicString

    public var knowablePoint: EvaluationPoint {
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

public struct ConditionRow: Codable, Sendable, Equatable, Hashable {
    public var field: ConditionField
    public var name: String?
    public var op: ConditionOperator
    public var value: String
    public var caseSensitive: Bool
    public var nameCaseSensitive: Bool?
    public init(field: ConditionField, name: String? = nil, op: ConditionOperator, value: String = "", caseSensitive: Bool = false, nameCaseSensitive: Bool? = nil) {
        (self.field, self.name, self.op, self.value, self.caseSensitive, self.nameCaseSensitive) = (field, name, op, value, caseSensitive, nameCaseSensitive)
    }
    public var effectiveNameCaseSensitive: Bool { nameCaseSensitive ?? field.legacyNameCaseSensitive }
}

public enum Occurrence: Codable, Sendable, Equatable, Hashable { case any, times(ClosedRange<Int>) }

public struct ConditionGroup: Codable, Sendable, Equatable, Hashable {
    public enum Mode: String, Codable, Sendable, CaseIterable { case all, any, none }
    public var mode: Mode
    public var occurrence: Occurrence
    public var rows: [ConditionRow]
    public init(mode: Mode = .all, occurrence: Occurrence = .any, rows: [ConditionRow] = []) { (self.mode, self.occurrence, self.rows) = (mode, occurrence, rows) }
    public func evaluate(_ input: ConditionInput, allowance: RegexAllowance, cache: PatternCache = .shared, limits: RulesLimits = RulesLimits()) -> ConditionVerdict {
        ConditionEvaluator.evaluate(self, input, allowance: allowance, cache: cache, limits: limits)
    }
}

public enum ActionKind: Codable, Sendable, Equatable, Hashable {
    case returnFile(MapLocalAction), returnDirectory(MapLocalDirectoryAction, pathPrefix: String), mapRemote(MapRemoteAction)
    case editHeaders(direction: HTTPMessageDirection, operations: [HeaderEdit])
    case breakpoint(direction: HTTPMessageDirection, mode: BreakpointPauseMode)
    case rewriteBody(direction: HTTPMessageDirection, BodyRewriteAction), rewriteStatus(RewriteStatusAction)
    case mark(MarkAction), comment(CommentAction), hide, modifyURL(URLEditAction), modifyQuery(QueryEditAction)
    case editCookies(direction: HTTPMessageDirection, operations: [CookieEdit]), delay(milliseconds: Int)
    case returnHandwritten(HandwrittenResponse), returnPreset(PresetResponse), closeConnection(CloseMode)
    case returnConnectTunnel, noDecrypt, magicString(String)

    public var direction: HTTPMessageDirection? {
        switch self {
        case .magicString(let t): MagicStringAction.effectiveKind(t).direction
        case .returnDirectory, .mapRemote, .modifyURL, .modifyQuery, .returnConnectTunnel, .noDecrypt: .request
        case .rewriteStatus: .response
        case .editHeaders(let d, _), .breakpoint(let d, _), .rewriteBody(let d, _), .editCookies(let d, _): d
        default: nil
        }
    }
    public var isIntrinsicallyFinal: Bool {
        switch self {
        case .magicString(let t): MagicStringAction.isExit(t) || MagicStringAction.effectiveKind(t).isIntrinsicallyFinal
        case .returnFile, .returnDirectory, .hide, .returnHandwritten, .returnPreset, .closeConnection, .returnConnectTunnel, .noDecrypt: true
        default: false
        }
    }
    public var isAnnotation: Bool {
        switch self {
        case .magicString(let t): MagicStringAction.effectiveKind(t).isAnnotation
        case .mark, .comment, .hide: true
        default: false
        }
    }
    public var runsAtResponsePoint: Bool {
        switch self {
        case .magicString(let t): MagicStringAction.effectiveKind(t).runsAtResponsePoint
        case .returnFile, .returnHandwritten, .returnPreset, .closeConnection, .delay: true
        default: false
        }
    }
    public var isConnectOnly: Bool {
        switch self {
        case .magicString(let t): MagicStringAction.effectiveKind(t).isConnectOnly
        case .noDecrypt, .returnConnectTunnel: true
        default: false
        }
    }
    public var canRunAtConnect: Bool {
        switch self {
        case .magicString(let t): MagicStringAction.effectiveKind(t).canRunAtConnect
        case .closeConnection, .mark, .comment, .hide, .noDecrypt, .returnConnectTunnel: true
        default: false
        }
    }
}

public struct RuleAction: Codable, Sendable, Equatable, Hashable {
    public var kind: ActionKind
    public var isFinal: Bool
    public init(_ kind: ActionKind, isFinal: Bool = false) { (self.kind, self.isFinal) = (kind, isFinal) }
    public var isFinalEffective: Bool { isFinal || kind.isIntrinsicallyFinal }
}

extension RuleOutcomeCode {
    public static let finalStop = RuleOutcomeCode(rawValue: "finalStop")!
    public static let skippedAfterFinal = RuleOutcomeCode(rawValue: "skippedAfterFinal")!
    public static let occurrenceSkipped = RuleOutcomeCode(rawValue: "occurrenceSkipped")!
}

public struct RuleGroup: Identifiable, Codable, Sendable, Equatable, Hashable {
    public var id: UUID
    public var name: String
    public var enabled: Bool
    public var parentID: UUID?
    public var order: Int
    public init(id: UUID = UUID(), name: String, enabled: Bool = true, parentID: UUID? = nil, order: Int = 0) {
        (self.id, self.name, self.enabled, self.parentID, self.order) = (id, name, enabled, parentID, order)
    }
}

public struct Rule: Identifiable, Codable, Sendable, Equatable, Hashable {
    public var id: UUID
    public var name: String
    public var enabled: Bool
    public var groupID: UUID?
    public var order: Int
    public var conditions: ConditionGroup
    public var actions: [RuleAction]
    public var note: String?
    public init(id: UUID = UUID(), name: String, enabled: Bool = true, groupID: UUID? = nil, order: Int = 0, conditions: ConditionGroup = ConditionGroup(), actions: [RuleAction], note: String? = nil) {
        (self.id, self.name, self.enabled, self.groupID, self.order, self.conditions, self.actions, self.note) = (id, name, enabled, groupID, order, conditions, actions, note)
    }
}

public enum MigrationChangeClass: Int, Codable, Sendable { case finalAction = 1, laterSeesEarlier = 2, sequentialRewrite = 3 }

public struct MigrationPair: Codable, Sendable, Equatable, Hashable {
    public var changeClass: MigrationChangeClass
    public var higherRuleID: UUID
    public var lowerRuleID: UUID
    public init(changeClass: MigrationChangeClass, higherRuleID: UUID, lowerRuleID: UUID) { (self.changeClass, self.higherRuleID, self.lowerRuleID) = (changeClass, higherRuleID, lowerRuleID) }
}

public struct MigrationReport: Codable, Sendable, Equatable {
    public var pairs: [MigrationPair]
    public var isEmpty: Bool { pairs.isEmpty }
    public init(pairs: [MigrationPair]) { self.pairs = pairs }
}

public struct MigrationNotice: Codable, Sendable, Equatable {
    public var report: MigrationReport
    public var migratedFromSchema: Int
    public var acknowledged: Bool
    public var omittedPairCount: Int
    public init(report: MigrationReport, migratedFromSchema: Int, acknowledged: Bool = false, omittedPairCount: Int = 0) {
        (self.report, self.migratedFromSchema, self.acknowledged, self.omittedPairCount) = (report, migratedFromSchema, acknowledged, omittedPairCount)
    }
    private enum CodingKeys: String, CodingKey { case report, migratedFromSchema, acknowledged, omittedPairCount }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        report = try c.decode(MigrationReport.self, forKey: .report)
        migratedFromSchema = try c.decode(Int.self, forKey: .migratedFromSchema)
        acknowledged = try c.decode(Bool.self, forKey: .acknowledged)
        omittedPairCount = try c.decodeIfPresent(Int.self, forKey: .omittedPairCount) ?? 0
    }
}

public struct SnapshotRequirements: Sendable, Equatable {
    public var requestBody = false
    public var responseBody = false
    public var clientApp = false
    public var completion = false
    public var connect = false
    public var connectClientApp = false
    public var isEmpty: Bool { !requestBody && !responseBody && !clientApp && !completion && !connect }
}

public struct RuleSnapshot: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var revision: UInt64
    public var groups: [RuleGroup] { didSet { orderCache = EvaluationOrderCache() } }
    public var rules: [Rule] { didSet { orderCache = EvaluationOrderCache() } }
    public var templatesInstalled: Bool
    public var migrationNotice: MigrationNotice?
    public var templatesVersion: Int?
    public var templatesGroupID: UUID?
    private(set) var orderCache = EvaluationOrderCache()
    private enum CodingKeys: String, CodingKey { case schemaVersion, revision, groups, rules, templatesInstalled, migrationNotice, templatesVersion, templatesGroupID }

    public init(revision: UInt64, groups: [RuleGroup] = [], rules: [Rule], templatesInstalled: Bool = false, migrationNotice: MigrationNotice? = nil, templatesVersion: Int? = nil, templatesGroupID: UUID? = nil) {
        (self.schemaVersion, self.revision, self.groups, self.rules, self.templatesInstalled, self.migrationNotice, self.templatesVersion, self.templatesGroupID) = (
            4, revision, groups, rules, templatesInstalled, migrationNotice, templatesVersion, templatesGroupID)
    }

    public var evaluationOrder: [Rule] { orderCache.get(\.order, computeEvaluationOrder) }
    public var canHideAtRequestPoint: Bool { orderCache.get(\.canHide) { evaluationOrder.contains { $0.conditions.judgmentPoint < .response && $0.actions.contains { $0.kind == .hide } } } }

    public var requirements: SnapshotRequirements {
        orderCache.get(\.requirements) {
            var r = SnapshotRequirements()
            for rule in evaluationOrder {
                if rule.runsAtConnect {
                    r.connect = true
                    if rule.conditions.rows.contains(where: { $0.field == .clientApp }) { r.connectClientApp = true }
                }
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

    public func bodyMatchPlan(for direction: HTTPMessageDirection) -> BodyMatchPlan {
        orderCache.get(direction == .request ? \.requestBodyPlan : \.responseBodyPlan) { BodyMatchPlan(rules: evaluationOrder, direction: direction) }
    }

    private func computeEvaluationOrder() -> [Rule] {
        enum Node { case rule(Rule), group(RuleGroup) }
        typealias Entry = (order: Int, isGroup: Int, pos: Int, node: Node)
        var byParent: [UUID?: [Entry]] = [:]
        for (pos, r) in rules.enumerated() where r.enabled { byParent[r.groupID, default: []].append((r.order, 0, pos, .rule(r))) }
        for (pos, g) in groups.enumerated() where g.enabled { byParent[g.parentID, default: []].append((g.order, 1, pos, .group(g))) }
        func kids(_ p: UUID?) -> [Entry] { (byParent[p] ?? []).sorted { ($0.order, $0.isGroup, $0.pos) < ($1.order, $1.isGroup, $1.pos) } }
        var result: [Rule] = [], entered = Set<UUID>(), stack: [([Entry], Int)] = [(kids(nil), 0)]
        while let top = stack.indices.last {
            guard stack[top].1 < stack[top].0.count else {
                stack.removeLast()
                continue
            }
            let node = stack[top].0[stack[top].1].node
            stack[top].1 += 1
            switch node {
            case .rule(let r): result.append(r.expandingMagicStrings())
            case .group(let g): if entered.insert(g.id).inserted { stack.append((kids(g.id), 0)) }
            }
        }
        return result
    }
}

struct EvaluationOrderCache: Sendable, Equatable {
    struct State: Sendable {
        var order: [Rule]?
        var canHide: Bool?
        var requirements: SnapshotRequirements?
        var requestBodyPlan: BodyMatchPlan?
        var responseBodyPlan: BodyMatchPlan?
    }
    private let lock = OSAllocatedUnfairLock(initialState: State())
    func get<T: Sendable>(_ keyPath: WritableKeyPath<State, T?> & Sendable, _ compute: () -> T) -> T {
        if let cached = lock.withLock({ $0[keyPath: keyPath] }) { return cached }
        let computed = compute()
        lock.withLock { if $0[keyPath: keyPath] == nil { $0[keyPath: keyPath] = computed } }
        return computed
    }
    static func == (lhs: Self, rhs: Self) -> Bool { true }
}

public final class RuleHitCounter: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (exchange: [UUID: Int](), connect: [UUID: Int]()))
    public init() {}
    private func bump(_ id: UUID, connect: Bool) -> Int {
        state.withLock { s in
            if connect {
                let n = s.connect[id, default: 0] + 1
                s.connect[id] = n
                return n
            }
            let n = s.exchange[id, default: 0] + 1
            s.exchange[id] = n
            return n
        }
    }
    @discardableResult public func recordHit(_ id: UUID) -> Int { bump(id, connect: false) }
    public func count(_ id: UUID) -> Int { state.withLock { $0.exchange[id] ?? 0 } }
    @discardableResult public func recordConnectHit(_ id: UUID) -> Int { bump(id, connect: true) }
    public func connectCount(_ id: UUID) -> Int { state.withLock { $0.connect[id] ?? 0 } }
    public func reset(_ id: UUID) { state.withLock { ($0.exchange[id], $0.connect[id]) = (nil, nil) } }
    public func resetAll() { state.withLock { $0 = ([:], [:]) } }
    public func snapshot() -> [UUID: Int] { state.withLock(\.exchange) }
}

public final class RuleSnapshotProvider: Sendable {
    private struct State: Sendable {
        var snapshot: RuleSnapshot
        var enabled = true
        var connect: Bool
        var reads = ReadCounts()
    }
    package struct ReadCounts: Sendable, Equatable {
        package var active = 0
        package var connect = 0
        package init(active: Int = 0, connect: Int = 0) { (self.active, self.connect) = (active, connect) }
    }

    private let state: OSAllocatedUnfairLock<State>
    package let patternCache: PatternCache
    public let hits = RuleHitCounter()

    public init(_ initial: RuleSnapshot = RuleSnapshot(revision: 0, rules: []), patternCache: PatternCache = .shared) {
        (self.state, self.patternCache) = (OSAllocatedUnfairLock(initialState: State(snapshot: initial, connect: Self.warm(initial))), patternCache)
    }

    public func current() -> RuleSnapshot { state.withLock(\.snapshot) }
    package var readCounts: ReadCounts { state.withLock(\.reads) }
    public var isEnabled: Bool { state.withLock(\.enabled) }
    public func setEnabled(_ enabled: Bool) { state.withLock { $0.enabled = enabled } }

    public func active() -> RuleSnapshot? {
        state.withLock {
            #if DEBUG
            $0.reads.active += 1
            #endif
            return $0.enabled ? $0.snapshot : nil
        }
    }

    public func activeAtConnect() -> RuleSnapshot? {
        state.withLock {
            #if DEBUG
            $0.reads.connect += 1
            #endif
            return $0.enabled && $0.connect ? $0.snapshot : nil
        }
    }

    package func publish(_ snapshot: RuleSnapshot) {
        let prev = Dictionary(current().rules.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for rule in snapshot.rules where rule.enabled {
            if let old = prev[rule.id], old.enabled, !old.patternsDiffer(from: rule) { continue }
            rule.preparePatterns(in: patternCache)
        }
        let next = Dictionary(snapshot.rules.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (id, rule) in prev where !(next[id]?.isSameRule(as: rule) ?? false) { hits.reset(id) }
        let connect = Self.warm(snapshot)
        state.withLock { ($0.snapshot, $0.connect) = (snapshot, connect) }
    }

    private static func warm(_ snapshot: RuleSnapshot) -> Bool {
        _ = snapshot.evaluationOrder
        let reqs = snapshot.requirements
        if reqs.requestBody { _ = snapshot.bodyMatchPlan(for: .request) }
        if reqs.responseBody { _ = snapshot.bodyMatchPlan(for: .response) }
        return reqs.connect
    }
}

extension Rule {
    fileprivate func isSameRule(as other: Rule) -> Bool {
        var moved = other
        (moved.order, moved.groupID) = (order, groupID)
        return self == moved
    }
    fileprivate func patternsDiffer(from other: Rule) -> Bool {
        conditions != other.conditions || editRegexes != other.editRegexes
            || actions.compactMap { if case .rewriteBody(_, let rw) = $0.kind, rw.usesPattern { rw } else { nil } }
                != other.actions.compactMap { if case .rewriteBody(_, let rw) = $0.kind, rw.usesPattern { rw } else { nil } }
    }
}
