import FlowStore
import Foundation

public enum BreakpointPauseMode: String, Sendable, Equatable, Hashable, Codable { case headers, fullBody }
public enum RemotePathPolicy: Sendable, Equatable, Hashable, Codable { case preserve, replace(String) }
public enum MissingFilePolicy: String, Sendable, Equatable, Hashable, Codable { case notFound, network }

public struct MapRemoteAction: Sendable, Equatable, Hashable, Codable {
    public var targetScheme: String
    public var targetHost: String
    public var targetPort: Int
    public var path: RemotePathPolicy
    public var preserveCredentials: Bool

    public init(targetScheme: String, targetHost: String, targetPort: Int, path: RemotePathPolicy, preserveCredentials: Bool = false) {
        (self.targetScheme, self.targetHost, self.targetPort, self.path, self.preserveCredentials) = (targetScheme, targetHost, targetPort, path, preserveCredentials)
    }

    public func target(applyingTo original: HTTPMessageTarget) -> HTTPMessageTarget {
        let pq = if case .replace(let rep) = path { rep } else { original.pathAndQuery }
        return HTTPMessageTarget(scheme: targetScheme.lowercased(), host: normalizedHost, port: targetPort, method: original.method, pathAndQuery: pq)
    }

    func hasSameOrigin(as other: MapRemoteAction) -> Bool {
        targetScheme.lowercased() == other.targetScheme.lowercased() && normalizedHost == other.normalizedHost && targetPort == other.targetPort
    }

    private var normalizedHost: String {
        var host = Substring(targetHost)
        if host.hasPrefix("["), host.hasSuffix("]") { host = host.dropFirst().dropLast() }
        return host.lowercased()
    }
}

public struct MapLocalAction: Sendable, Equatable, Hashable, Codable {
    public var assetID: UUID
    public var status: Int
    public var headers: [HeaderField]
    public init(assetID: UUID, status: Int = 200, headers: [HeaderField]) { (self.assetID, self.status, self.headers) = (assetID, status, headers) }
}

public struct MapLocalDirectoryAction: Sendable, Equatable, Hashable, Codable {
    public static let maxBookmarkBytes = 65_536
    public var bookmark: Data
    public var displayName: String
    public var servesIndex: Bool
    public var missing: MissingFilePolicy
    public var headers: [HeaderField]
    public init(bookmark: Data, displayName: String, servesIndex: Bool = true, missing: MissingFilePolicy = .notFound, headers: [HeaderField] = []) {
        (self.bookmark, self.displayName, self.servesIndex, self.missing, self.headers) = (bookmark, displayName, servesIndex, missing, headers)
    }
}

public enum LegacyRuleAction: Sendable, Equatable, Hashable, Codable {
    case mapLocal(MapLocalAction), mapLocalDirectory(MapLocalDirectoryAction), mapRemote(MapRemoteAction)
    case editHeaders(direction: HTTPMessageDirection, operations: [HeaderEdit])
    case breakpoint(direction: HTTPMessageDirection, mode: BreakpointPauseMode)
    case rewriteBody(direction: HTTPMessageDirection, BodyRewriteAction), rewriteStatus(RewriteStatusAction)

    public var direction: HTTPMessageDirection {
        switch self {
        case .mapLocal, .mapLocalDirectory, .mapRemote: .request
        case .rewriteStatus: .response
        case .editHeaders(let d, _), .breakpoint(let d, _), .rewriteBody(let d, _): d
        }
    }
}

public struct LegacyRule: Sendable, Equatable, Hashable, Codable, Identifiable {
    public var id: UUID
    public var name: String
    public var enabled: Bool
    public var order: Int
    public var matcher: RuleMatcher
    public var action: LegacyRuleAction
    public init(id: UUID, name: String, enabled: Bool, order: Int, matcher: RuleMatcher, action: LegacyRuleAction) {
        (self.id, self.name, self.enabled, self.order, self.matcher, self.action) = (id, name, enabled, order, matcher, action)
    }
}

public struct LegacyRuleSnapshot: Sendable, Equatable, Codable {
    public var schemaVersion: Int
    public var revision: UInt64
    public var rules: [LegacyRule]
    public init(schemaVersion: Int = 1, revision: UInt64, rules: [LegacyRule]) { (self.schemaVersion, self.revision, self.rules) = (schemaVersion, revision, rules) }
    var orderedEnabledRules: [LegacyRule] {
        rules.enumerated().filter(\.element.enabled).sorted { ($0.element.order, $0.offset) < ($1.element.order, $1.offset) }.map(\.element)
    }
}

public struct RuleValidationError: Error, Equatable, Sendable {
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
    public var code: Code
    public var field: Field
    public var mutation: HTTPMutationError?
    public init(code: Code, field: Field, mutation: HTTPMutationError? = nil) { (self.code, self.field, self.mutation) = (code, field, mutation) }
}

public enum PathMatch: Sendable, Equatable, Hashable, Codable { case any, exact(String), prefix(String), wildcard(String), regex(String) }
public enum RuleMatchResult: Sendable, Equatable { case matched, noMatch, patternTimedOut, patternDisabled }

public struct RuleMatcher: Sendable, Equatable, Hashable, Codable {
    public var scheme: String?
    public var hostPattern: String?
    public var port: Int?
    public var method: String?
    public var path: PathMatch
    public var statusRange: ClosedRange<Int>?
    public var hostSyntax: PatternSyntax
    static let maxRegexHostBytes = 255

    public init(scheme: String? = nil, hostPattern: String? = nil, port: Int? = nil, method: String? = nil, path: PathMatch = .any, statusRange: ClosedRange<Int>? = nil, hostSyntax: PatternSyntax = .literal) {
        (self.scheme, self.hostPattern, self.port, self.method, self.path, self.statusRange, self.hostSyntax) = (scheme, hostPattern, port, method, path, statusRange, hostSyntax)
    }

    private enum CodingKeys: String, CodingKey { case scheme, hostPattern, port, method, path, statusRange, hostSyntax }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        scheme = try c.decodeIfPresent(String.self, forKey: .scheme)
        hostPattern = try c.decodeIfPresent(String.self, forKey: .hostPattern)
        port = try c.decodeIfPresent(Int.self, forKey: .port)
        method = try c.decodeIfPresent(String.self, forKey: .method)
        path = try c.decode(PathMatch.self, forKey: .path)
        statusRange = try c.decodeIfPresent(ClosedRange<Int>.self, forKey: .statusRange)
        hostSyntax = try c.decodeIfPresent(PatternSyntax.self, forKey: .hostSyntax) ?? .literal
    }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(scheme, forKey: .scheme)
        try c.encodeIfPresent(hostPattern, forKey: .hostPattern)
        try c.encodeIfPresent(port, forKey: .port)
        try c.encodeIfPresent(method, forKey: .method)
        try c.encode(path, forKey: .path)
        try c.encodeIfPresent(statusRange, forKey: .statusRange)
        if hostSyntax != .literal { try c.encode(hostSyntax, forKey: .hostSyntax) }
    }

    public var usesAdvancedSyntax: Bool {
        if hostSyntax != .literal { return true }
        switch path {
        case .wildcard, .regex: return true
        default: return false
        }
    }

    public func matches(_ target: HTTPMessageTarget, status: Int?, cache: PatternCache = .shared) -> Bool { evaluate(target, status: status, cache: cache) == .matched }

    public func evaluate(_ target: HTTPMessageTarget, status: Int?, cache: PatternCache = .shared) -> RuleMatchResult {
        if let scheme, scheme.lowercased() != target.scheme.lowercased() { return .noMatch }
        if let port, port != target.port { return .noMatch }
        if let method, method != target.method { return .noMatch }
        if let statusRange, !(status.map(statusRange.contains) ?? false) { return .noMatch }
        if let hostPattern {
            let host = hostAccepts(hostPattern, host: target.host, cache: cache)
            if host != .matched { return host }
        }
        switch path {
        case .any: return .matched
        case .exact(let v): return target.pathAndQuery.utf8.elementsEqual(v.utf8) ? .matched : .noMatch
        case .prefix(let v): return target.pathAndQuery.utf8.starts(with: v.utf8) ? .matched : .noMatch
        case .wildcard(let v): return (try? cache.wildcard(v))?.matches(target.pathAndQuery) == true ? .matched : .noMatch
        case .regex(let v): return (try? cache.regex(v, caseInsensitive: false)).map { Self.result(of: $0.matches(target.pathAndQuery)) } ?? .noMatch
        }
    }

    public func hasDisabledPattern(in cache: PatternCache = .shared) -> Bool {
        if hostSyntax == .regex, let hostPattern, cache.isRegexDisabled(hostPattern, caseInsensitive: true) { return true }
        if case .regex(let v) = path, cache.isRegexDisabled(v, caseInsensitive: false) { return true }
        return false
    }

    public func preparePatterns(in cache: PatternCache = .shared) {
        if let hostPattern {
            if hostSyntax == .wildcard { _ = try? cache.wildcard(Self.wildcardHostPattern(hostPattern)) }
            else if hostSyntax == .regex { try? cache.prepareRegex(hostPattern, caseInsensitive: true) }
        }
        if case .wildcard(let v) = path { _ = try? cache.wildcard(v) }
        else if case .regex(let v) = path { try? cache.prepareRegex(v, caseInsensitive: false) }
    }

    private func hostAccepts(_ pattern: String, host: String, cache: PatternCache) -> RuleMatchResult {
        switch hostSyntax {
        case .literal: return Self.hostMatches(pattern, host: host) ? .matched : .noMatch
        case .wildcard: return (try? cache.wildcard(Self.wildcardHostPattern(pattern)))?.matches(Self.wildcardHostPattern(host)) == true ? .matched : .noMatch
        case .regex:
            let norm = Self.wildcardHostPattern(host)
            guard norm.utf8.count <= Self.maxRegexHostBytes, let c = try? cache.regex(pattern, caseInsensitive: true) else { return .noMatch }
            return Self.result(of: c.matches(norm))
        }
    }

    private static func result(of r: RegexMatchResult) -> RuleMatchResult {
        r == .matched ? .matched : r == .timedOut ? .patternTimedOut : r == .disabled ? .patternDisabled : .noMatch
    }
    static func wildcardHostPattern(_ p: String) -> String {
        let n = HostPattern.normalize(p)
        return canonicalIPv6(n) ?? n
    }
    static func hostMatches(_ pattern: String, host: String) -> Bool {
        HostPattern.matches(wildcardHostPattern(pattern), host: wildcardHostPattern(host))
    }
    static func canonicalIPv6(_ text: String) -> String? {
        guard text.contains(":") else { return nil }
        var addr = in6_addr()
        guard inet_pton(AF_INET6, text, &addr) == 1 else { return nil }
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &addr, &buf, socklen_t(buf.count)) != nil else { return nil }
        return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    var migratedRows: [ConditionRow] {
        var rows: [ConditionRow] = []
        if let scheme { rows.append(ConditionRow(field: .scheme, op: .equals, value: scheme)) }
        if let hostPattern { rows.append(ConditionRow(field: .host, op: hostSyntax == .literal ? .hostPattern : hostSyntax == .wildcard ? .wildcard : .regexWhole, value: hostPattern)) }
        if let port { rows.append(ConditionRow(field: .port, op: .equals, value: String(port))) }
        if let method { rows.append(ConditionRow(field: .method, op: .equals, value: method, caseSensitive: true)) }
        switch path {
        case .any: break
        case .exact(let v): rows.append(ConditionRow(field: .pathAndQuery, op: .equals, value: v, caseSensitive: true))
        case .prefix(let v): rows.append(ConditionRow(field: .pathAndQuery, op: .startsWith, value: v, caseSensitive: true))
        case .wildcard(let v): rows.append(ConditionRow(field: .pathAndQuery, op: .wildcard, value: v, caseSensitive: true))
        case .regex(let v): rows.append(ConditionRow(field: .pathAndQuery, op: .regexWhole, value: v, caseSensitive: true))
        }
        if let statusRange { rows.append(ConditionRow(field: .statusCode, op: .inRange, value: "\(statusRange.lowerBound)-\(statusRange.upperBound)")) }
        return rows
    }
}

extension ConditionRow {
    enum LegacyReading: Equatable { case matcher(RuleMatcher), unsupported, unreadableValue }

    var legacyReading: LegacyReading {
        switch field {
        case .allSessions: return .matcher(RuleMatcher())
        case .scheme: return op == .equals && !caseSensitive ? .matcher(RuleMatcher(scheme: value)) : .unsupported
        case .host:
            guard !caseSensitive else { return .unsupported }
            return op == .hostPattern ? .matcher(RuleMatcher(hostPattern: value, hostSyntax: .literal))
                : op == .wildcard ? .matcher(RuleMatcher(hostPattern: value, hostSyntax: .wildcard))
                : op == .regexWhole ? .matcher(RuleMatcher(hostPattern: value, hostSyntax: .regex)) : .unsupported
        case .port:
            guard op == .equals else { return .unsupported }
            return Self.wholeNumber(value.utf8[...]).map { .matcher(RuleMatcher(port: $0)) } ?? .unreadableValue
        case .method: return op == .equals && caseSensitive ? .matcher(RuleMatcher(method: value)) : .unsupported
        case .pathAndQuery:
            guard caseSensitive else { return .unsupported }
            return op == .equals ? .matcher(RuleMatcher(path: .exact(value)))
                : op == .startsWith ? .matcher(RuleMatcher(path: .prefix(value)))
                : op == .wildcard ? .matcher(RuleMatcher(path: .wildcard(value)))
                : op == .regexWhole ? .matcher(RuleMatcher(path: .regex(value))) : .unsupported
        case .statusCode:
            guard op == .inRange else { return .unsupported }
            let b = value.utf8
            if let dash = b.firstIndex(of: 0x2D), let lo = Self.wholeNumber(b[..<dash]), let hi = Self.wholeNumber(b[b.index(after: dash)...]), lo <= hi {
                return .matcher(RuleMatcher(statusRange: lo...hi))
            }
            return .unreadableValue
        default: return .unsupported
        }
    }

    public var legacyMatcher: RuleMatcher? { if case .matcher(let m) = legacyReading { m } else { nil } }

    private static func wholeNumber(_ d: Substring.UTF8View) -> Int? {
        guard !d.isEmpty, d.count <= 9, d.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
        return d.reduce(0) { $0 * 10 + Int($1 - 0x30) }
    }
}

extension ConditionGroup {
    public var judgmentPoint: EvaluationPoint { rows.reduce(.connect) { max($0, $1.knowablePoint) } }

    public func evaluate(_ target: HTTPMessageTarget, status: Int?, cache: PatternCache = .shared) -> RuleMatchResult {
        guard !rows.isEmpty else { return .matched }
        for regexPass in [false, true] {
            for row in rows where (row.op == .regexWhole) == regexPass {
                guard let matcher = row.legacyMatcher else { return .noMatch }
                switch matcher.evaluate(target, status: status, cache: cache) {
                case .matched:
                    if mode == .any { return .matched }
                    if mode == .none { return .noMatch }
                case .noMatch: if mode == .all { return .noMatch }
                case let err: return err
                }
            }
        }
        return mode == .any ? .noMatch : .matched
    }

    fileprivate var fixedFieldMatcher: RuleMatcher? {
        var merged = RuleMatcher(), seen = Set<ConditionField>()
        for row in rows {
            guard seen.insert(row.field).inserted, let s = row.legacyMatcher else { return nil }
            switch row.field {
            case .scheme: merged.scheme = s.scheme
            case .host: (merged.hostPattern, merged.hostSyntax) = (s.hostPattern, s.hostSyntax)
            case .port: merged.port = s.port
            case .method: merged.method = s.method
            case .pathAndQuery: merged.path = s.path
            case .statusCode: merged.statusRange = s.statusRange
            default: return nil
            }
        }
        return merged
    }
}

public struct SimpleRule: Sendable, Equatable {
    public var matcher: RuleMatcher
    public var action: LegacyRuleAction
    public var mode: ConditionGroup.Mode
    public init(matcher: RuleMatcher, action: LegacyRuleAction, mode: ConditionGroup.Mode) { (self.matcher, self.action, self.mode) = (matcher, action, mode) }
}

extension ActionKind {
    init(migrating action: LegacyRuleAction, matcher: RuleMatcher) {
        switch action {
        case .mapLocal(let f): self = .returnFile(f)
        case .mapLocalDirectory(let d):
            let p = if case .prefix(let pre) = matcher.path { pre } else { "" }
            self = .returnDirectory(d, pathPrefix: p)
        case .mapRemote(let r): self = .mapRemote(r)
        case .editHeaders(let d, let ops): self = .editHeaders(direction: d, operations: ops)
        case .breakpoint(let d, let m): self = .breakpoint(direction: d, mode: m)
        case .rewriteBody(let d, let rw): self = .rewriteBody(direction: d, rw)
        case .rewriteStatus(let rw): self = .rewriteStatus(rw)
        }
    }

    fileprivate var legacyAction: LegacyRuleAction? {
        switch self {
        case .returnFile(let f): .mapLocal(f)
        case .returnDirectory(let d, _): .mapLocalDirectory(d)
        case .mapRemote(let r): .mapRemote(r)
        case .editHeaders(let d, let ops): ops.allSatisfy(\.isLegacyMethod) ? .editHeaders(direction: d, operations: ops) : nil
        case .breakpoint(let d, let m): .breakpoint(direction: d, mode: m)
        case .rewriteBody(let d, let rw): rw.operation == .findReplace ? .rewriteBody(direction: d, rw) : nil
        case .rewriteStatus(let rw): .rewriteStatus(rw)
        default: nil
        }
    }
}

extension Rule {
    public init(migrating legacy: LegacyRule) {
        self.init(
            id: legacy.id, name: legacy.name, enabled: legacy.enabled, groupID: nil, order: legacy.order,
            conditions: ConditionGroup(mode: .all, occurrence: .any, rows: legacy.matcher.migratedRows),
            actions: [RuleAction(ActionKind(migrating: legacy.action, matcher: legacy.matcher), isFinal: false)], note: nil)
    }
    public init(id: UUID, name: String, enabled: Bool, order: Int, matcher: RuleMatcher, action: LegacyRuleAction) {
        self.init(migrating: LegacyRule(id: id, name: name, enabled: enabled, order: order, matcher: matcher, action: action))
    }
    public var simple: SimpleRule? {
        guard actions.count == 1, let only = actions.first, !only.isFinal, conditions.occurrence == .any, let m = conditions.fixedFieldMatcher else { return nil }
        if case .returnDirectory(_, let p) = only.kind, m.path != .prefix(p) { return nil }
        return only.kind.legacyAction.map { SimpleRule(matcher: m, action: $0, mode: conditions.mode) }
    }
    public init(id: UUID, name: String, enabled: Bool, order: Int, matcher: RuleMatcher, annotation: ActionKind) {
        precondition(annotation.isAnnotation, "annotation must be a mark, comment or hide action")
        self.init(id: id, name: name, enabled: enabled, groupID: nil, order: order, conditions: ConditionGroup(rows: matcher.migratedRows), actions: [RuleAction(annotation)], note: nil)
    }
    public var simpleAnnotation: SimpleAnnotationRule? {
        guard actions.count == 1, let only = actions.first, only.kind.isAnnotation, !only.isFinal,
            conditions.occurrence == .any, let m = conditions.fixedFieldMatcher else { return nil }
        return SimpleAnnotationRule(matcher: m, kind: only.kind, mode: conditions.mode)
    }
    public var oldEditorForm: OldEditorForm? { simple.map(OldEditorForm.legacy) ?? simpleAnnotation.map(OldEditorForm.annotation) }
}

public enum MigrationAnalyzer {
    public static func report(for rules: [LegacyRule]) -> MigrationReport {
        var pairs: [MigrationPair] = []
        forEachPair(in: rules) { pairs.append($0) }
        return MigrationReport(pairs: pairs)
    }

    package static func forEachPair(in rules: [LegacyRule], _ body: (MigrationPair) -> Void) {
        let enabled = rules.filter(\.enabled)
        for (pos, hi) in enabled.enumerated() where canChangeLower(hi) {
            for lo in enabled[(pos + 1)...] {
                if stopsLower(hi, lo) { body(MigrationPair(changeClass: .finalAction, higherRuleID: hi.id, lowerRuleID: lo.id)) }
                if readsChange(hi, lo) { body(MigrationPair(changeClass: .laterSeesEarlier, higherRuleID: hi.id, lowerRuleID: lo.id)) }
                if sequential(hi, lo) { body(MigrationPair(changeClass: .sequentialRewrite, higherRuleID: hi.id, lowerRuleID: lo.id)) }
            }
        }
    }

    private static func canChangeLower(_ r: LegacyRule) -> Bool {
        switch r.action {
        case .mapLocal, .mapLocalDirectory, .mapRemote, .rewriteStatus: true
        default: r.matcher.statusRange != nil
        }
    }
    private static func stopsLower(_ hi: LegacyRule, _ lo: LegacyRule) -> Bool {
        switch hi.action {
        case .mapLocal, .mapLocalDirectory: mayOverlap(hi.matcher, lo.matcher, ignoringStatus: true)
        default: false
        }
    }
    private static func readsChange(_ hi: LegacyRule, _ lo: LegacyRule) -> Bool {
        switch hi.action {
        case .mapRemote(let r): if mapRemoteAffects(r, from: hi.matcher, tested: lo.matcher) { return true }
        case .rewriteStatus: if lo.matcher.statusRange != nil, mayOverlap(hi.matcher, lo.matcher, ignoringStatus: true) { return true }
        default: break
        }
        if hi.matcher.statusRange != nil, case .mapRemote(let r) = lo.action { return mapRemoteAffects(r, from: lo.matcher, tested: hi.matcher) }
        return false
    }
    private static func sequential(_ hi: LegacyRule, _ lo: LegacyRule) -> Bool {
        switch (hi.action, lo.action) {
        case (.rewriteStatus, .rewriteStatus): mayOverlap(hi.matcher, lo.matcher, ignoringStatus: false)
        case (.mapRemote, .mapRemote), (.mapRemote, .mapLocal), (.mapRemote, .mapLocalDirectory): mayOverlap(hi.matcher, lo.matcher, ignoringStatus: true)
        default: false
        }
    }
    private static func mapRemoteAffects(_ remote: MapRemoteAction, from m: RuleMatcher, tested: RuleMatcher) -> Bool {
        let readsPath = if case .replace = remote.path { tested.path != .any } else { false }
        guard tested.scheme != nil || tested.hostPattern != nil || tested.port != nil || readsPath else { return false }
        var sent = RuleMatcher(scheme: remote.targetScheme, hostPattern: remote.targetHost, port: remote.targetPort, method: m.method, path: m.path)
        if case .replace(let rep) = remote.path { sent.path = .exact(rep) }
        return mayOverlap(tested, m, ignoringStatus: true) || mayOverlap(tested, sent, ignoringStatus: true)
    }

    package static func mayOverlap(_ a: RuleMatcher, _ b: RuleMatcher, ignoringStatus: Bool) -> Bool {
        if let x = a.scheme, let y = b.scheme, x.lowercased() != y.lowercased() { return false }
        if let x = a.port, let y = b.port, x != y { return false }
        if let x = a.method, let y = b.method, x != y { return false }
        if !ignoringStatus, let x = a.statusRange, let y = b.statusRange, !x.overlaps(y) { return false }
        if let x = a.hostPattern, let y = b.hostPattern, a.hostSyntax == .literal, b.hostSyntax == .literal, hostsDisjoint(x, y) { return false }
        return !pathsDisjoint(a.path, b.path)
    }

    private static func hostsDisjoint(_ first: String, _ second: String) -> Bool {
        enum Host { case any, exact(String), sub(String) }
        func parse(_ p: String) -> Host? {
            let n = HostPattern.normalize(p)
            if n == "*" { return .any }
            if n.hasPrefix("*.") {
                let s = String(n.dropFirst())
                return s.count > 1 && !s.contains("*") ? .sub(s) : nil
            }
            return !n.isEmpty && !n.contains("*") ? .exact(RuleMatcher.canonicalIPv6(n) ?? n) : nil
        }
        guard let l = parse(first), let r = parse(second) else { return false }
        switch (l, r) {
        case (.any, _), (_, .any): return false
        case (.exact(let a), .exact(let b)): return a != b
        case (.exact(let h), .sub(let s)), (.sub(let s), .exact(let h)): return !(h.count > s.count && h.hasSuffix(s))
        case (.sub(let a), .sub(let b)): return !(a.hasSuffix(b) || b.hasSuffix(a))
        }
    }

    private static func pathsDisjoint(_ a: PathMatch, _ b: PathMatch) -> Bool {
        switch (a, b) {
        case (.exact(let x), .exact(let y)): !x.utf8.elementsEqual(y.utf8)
        case (.exact(let x), .prefix(let p)), (.prefix(let p), .exact(let x)): !x.utf8.starts(with: p.utf8)
        case (.prefix(let x), .prefix(let y)): !(x.utf8.starts(with: y.utf8) || y.utf8.starts(with: x.utf8))
        default: false
        }
    }
}
