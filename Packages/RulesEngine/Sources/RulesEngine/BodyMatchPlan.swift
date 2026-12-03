import FlowStore
import Foundation

/// Canonical key for a deduplicated body condition predicate.
///
/// Negated operators normalize to their positive counterparts (`notContains` -> `contains`,
/// `notEquals` -> `equals`, `isNotEmpty` -> `isEmpty`) so each predicate is evaluated once
/// and negated in O(1) by `ConditionEvaluator`.
public struct BodyPredicateKey: Hashable, Sendable {
    public enum Operation: String, Hashable, Sendable {
        case contains
        case equals
        case startsWith
        case endsWith
        case isEmpty
        case regex
    }

    public var op: Operation
    public var value: String
    public var caseSensitive: Bool

    public init(op: Operation, value: String = "", caseSensitive: Bool = false) {
        self.op = op
        self.value = op == .isEmpty ? "" : value
        self.caseSensitive = op == .isEmpty ? true : caseSensitive
    }

    public init?(row: ConditionRow) {
        switch row.op {
        case .contains, .notContains:
            self.init(op: .contains, value: row.value, caseSensitive: row.caseSensitive)
        case .equals, .notEquals:
            self.init(op: .equals, value: row.value, caseSensitive: row.caseSensitive)
        case .startsWith:
            self.init(op: .startsWith, value: row.value, caseSensitive: row.caseSensitive)
        case .endsWith:
            self.init(op: .endsWith, value: row.value, caseSensitive: row.caseSensitive)
        case .isEmpty, .isNotEmpty:
            self.init(op: .isEmpty)
        case .regex:
            self.init(op: .regex, value: row.value, caseSensitive: row.caseSensitive)
        default:
            return nil
        }
    }
}

/// Result of evaluating a single `BodyPredicateKey` over a message body.
public enum BodyPredicateResult: Sendable, Equatable {
    case matched
    case noMatch
    case timedOut
    case disabled
    case unreadable
}

/// Compact result table produced by `StreamingBodyEvaluator` without retaining body text in memory.
public struct BodyPredicateReport: Sendable, Equatable {
    public var results: [BodyPredicateKey: BodyPredicateResult]
    public var isReadOnlyCharset: Bool
    public var totalDecodedBytes: Int

    public init(
        results: [BodyPredicateKey: BodyPredicateResult] = [:],
        isReadOnlyCharset: Bool = false,
        totalDecodedBytes: Int = 0
    ) {
        self.results = results
        self.isReadOnlyCharset = isReadOnlyCharset
        self.totalDecodedBytes = totalDecodedBytes
    }
}

/// Precompiled, immutable multi-pattern matching plan for all body predicates of a snapshot
/// direction or condition group.
public struct BodyMatchPlan: Sendable, Equatable {
    struct BytePrefixSpec: Sendable {
        let predicateIdx: Int
        let bytes: [UInt8]
        let caseSensitive: Bool
    }

    struct UnicodeCISpec: Sendable {
        let predicateIdx: Int
        let loweredValue: String
        let loweredUTF8: [UInt8]
        let maxInputWindowBytes: Int
    }

    struct PatternBinding: Sendable {
        let patternBytes: [UInt8]
        let containsPredicateIdx: Int?
        let regexSpecIndices: [Int]
    }

    enum MultiPatternEngine: Sendable {
        case none
        case singleSIMD(pattern: [UInt8], binding: PatternBinding, caseInsensitive: Bool)
        case teddy(matcher: NeonTeddyMatcher, bindings: [PatternBinding])
        case ahoCorasick(dfa: AhoCorasickDFA, bindings: [PatternBinding])

        var hasRegexBindings: Bool {
            switch self {
            case .none: return false
            case .singleSIMD(_, let binding, _): return !binding.regexSpecIndices.isEmpty
            case .teddy(_, let bindings), .ahoCorasick(_, let bindings):
                return bindings.contains { !$0.regexSpecIndices.isEmpty }
            }
        }

        var maxPatternLength: Int {
            switch self {
            case .none: return 0
            case .singleSIMD(let pattern, _, _): return pattern.count
            case .teddy(let matcher, _): return matcher.maxPatternLength
            case .ahoCorasick(let dfa, _): return dfa.patternLengths.max() ?? 0
            }
        }

        var needsWindow: Bool {
            switch self {
            case .none: return false
            case .singleSIMD, .teddy: return true
            case .ahoCorasick: return hasRegexBindings
            }
        }
    }

    struct RegexSpec: Sendable {
        let predicateIdx: Int
        let pattern: String
        let caseSensitive: Bool
        let anchorByteLength: Int?
    }

    public let predicates: [BodyPredicateKey]
    /// True when an enabled rule above a body-reading rule can rewrite this direction's body
    /// (Spec 5.5.5), requiring text materialization while the body stays within `rewriteBodyBytes`.
    public let hasUpstreamRewriteRule: Bool

    public var isEmpty: Bool { predicates.isEmpty }

    public var canEarlyExitOnAllContains: Bool {
        !predicates.isEmpty && predicates.allSatisfy { $0.op == .contains }
    }

    let trivialMatchIndices: [Int]
    let emptyCheckIndices: [Int]

    let byteStartsWith: [BytePrefixSpec]
    let unicodeCIStartsWith: [UnicodeCISpec]
    let maxUnicodeCIStartsWithBytes: Int

    let byteEndsWith: [BytePrefixSpec]
    let unicodeCIEndsWith: [UnicodeCISpec]
    let maxEndsWithTailBytes: Int

    let byteEquals: [BytePrefixSpec]
    let unicodeCIEquals: [UnicodeCISpec]
    let maxUnicodeCIEqualsBytes: Int

    let csEngine: MultiPatternEngine
    let ciEngine: MultiPatternEngine
    let nonASCIICIContains: [UnicodeCISpec]

    let regexSpecs: [RegexSpec]
    let unanchoredRegexIndices: [Int]

    let requiredOverlapBytes: Int
    let needsSlidingWindow: Bool

    public init(rules: [Rule], direction: HTTPMessageDirection) {
        let targetField: ConditionField = (direction == .request) ? .requestBody : .responseBody
        var seen = Set<BodyPredicateKey>()
        var collected: [BodyPredicateKey] = []

        var sawRewrite = false
        var sawAnyRewrite = false
        var sawLaterPointReader = false
        var upstreamRewrite = false

        for rule in rules where !rule.isConnectOnlyRule {
            let readsBody = rule.conditions.rows.contains { $0.field == targetField }
            if readsBody {
                if sawRewrite { upstreamRewrite = true }
                if direction == .request && rule.conditions.judgmentPoint >= .response {
                    sawLaterPointReader = true
                } else if direction == .response && rule.conditions.judgmentPoint == .completion {
                    sawLaterPointReader = true
                }
                for row in rule.conditions.rows where row.field == targetField {
                    if let key = BodyPredicateKey(row: row), seen.insert(key).inserted {
                        collected.append(key)
                    }
                }
            }
            let rewritesThisDirection = rule.actions.contains { action in
                if case .rewriteBody(let actionDir, _) = action.kind, actionDir == direction {
                    return true
                }
                return false
            }
            if rewritesThisDirection {
                let runsAtThisOrEarlierPoint =
                    (direction == .request && rule.conditions.judgmentPoint < .response)
                    || (direction == .response && rule.conditions.judgmentPoint <= .response)
                if runsAtThisOrEarlierPoint {
                    sawRewrite = true
                    sawAnyRewrite = true
                }
            }
        }
        if sawLaterPointReader && sawAnyRewrite {
            upstreamRewrite = true
        }
        self.init(predicates: collected, hasUpstreamRewriteRule: upstreamRewrite)
    }

    public init(group: ConditionGroup, field: ConditionField) {
        var seen = Set<BodyPredicateKey>()
        var collected: [BodyPredicateKey] = []
        for row in group.rows where row.field == field {
            if let key = BodyPredicateKey(row: row), seen.insert(key).inserted {
                collected.append(key)
            }
        }
        self.init(predicates: collected, hasUpstreamRewriteRule: false)
    }

    public init(predicates rawPredicates: [BodyPredicateKey], hasUpstreamRewriteRule: Bool = false) {
        var seen = Set<BodyPredicateKey>()
        var deduped: [BodyPredicateKey] = []
        deduped.reserveCapacity(rawPredicates.count)
        for key in rawPredicates where seen.insert(key).inserted {
            deduped.append(key)
        }
        self.predicates = deduped
        self.hasUpstreamRewriteRule = hasUpstreamRewriteRule

        var trivialMatches: [Int] = []
        var emptyChecks: [Int] = []
        var byteStartsWith: [BytePrefixSpec] = []
        var unicodeCIStartsWith: [UnicodeCISpec] = []
        var byteEndsWith: [BytePrefixSpec] = []
        var unicodeCIEndsWith: [UnicodeCISpec] = []
        var byteEquals: [BytePrefixSpec] = []
        var unicodeCIEquals: [UnicodeCISpec] = []
        var nonASCIICIContains: [UnicodeCISpec] = []

        // Pattern maps keyed by byte array to deduplicate shared literals between contains & regex anchors.
        var csPatterns: [[UInt8]] = []
        var csPatternIndex: [[UInt8]: Int] = [:]
        var csContainsMap: [Int: Int] = [:]
        var csRegexMap: [Int: [Int]] = [:]

        var ciPatterns: [[UInt8]] = []
        var ciPatternIndex: [[UInt8]: Int] = [:]
        var ciContainsMap: [Int: Int] = [:]
        var ciRegexMap: [Int: [Int]] = [:]

        var regexSpecs: [RegexSpec] = []
        var unanchoredRegexIndices: [Int] = []

        func registerCSPattern(_ bytes: [UInt8]) -> Int {
            if let existing = csPatternIndex[bytes] { return existing }
            let idx = csPatterns.count
            csPatterns.append(bytes)
            csPatternIndex[bytes] = idx
            return idx
        }

        func registerCIPattern(_ loweredBytes: [UInt8]) -> Int {
            if let existing = ciPatternIndex[loweredBytes] { return existing }
            let idx = ciPatterns.count
            ciPatterns.append(loweredBytes)
            ciPatternIndex[loweredBytes] = idx
            return idx
        }

        for (idx, key) in deduped.enumerated() {
            switch key.op {
            case .isEmpty:
                emptyChecks.append(idx)

            case .startsWith:
                if key.value.isEmpty {
                    trivialMatches.append(idx)
                } else if key.caseSensitive {
                    byteStartsWith.append(BytePrefixSpec(predicateIdx: idx, bytes: Array(key.value.utf8), caseSensitive: true))
                } else if TextComparison.isASCII(key.value) {
                    byteStartsWith.append(
                        BytePrefixSpec(predicateIdx: idx, bytes: TextComparison.asciiLowercasedBytes(key.value), caseSensitive: false))
                } else {
                    let lowered = key.value.lowercased()
                    let loweredUTF8 = Array(lowered.utf8)
                    let window = max(loweredUTF8.count * 3 + 16, 64)
                    unicodeCIStartsWith.append(
                        UnicodeCISpec(predicateIdx: idx, loweredValue: lowered, loweredUTF8: loweredUTF8, maxInputWindowBytes: window))
                }

            case .endsWith:
                if key.value.isEmpty {
                    trivialMatches.append(idx)
                } else if key.caseSensitive {
                    byteEndsWith.append(BytePrefixSpec(predicateIdx: idx, bytes: Array(key.value.utf8), caseSensitive: true))
                } else if TextComparison.isASCII(key.value) {
                    byteEndsWith.append(
                        BytePrefixSpec(predicateIdx: idx, bytes: TextComparison.asciiLowercasedBytes(key.value), caseSensitive: false))
                } else {
                    let lowered = key.value.lowercased()
                    let loweredUTF8 = Array(lowered.utf8)
                    let window = max(loweredUTF8.count * 3 + 16, 64)
                    unicodeCIEndsWith.append(
                        UnicodeCISpec(predicateIdx: idx, loweredValue: lowered, loweredUTF8: loweredUTF8, maxInputWindowBytes: window))
                }

            case .equals:
                if key.value.isEmpty {
                    emptyChecks.append(idx)
                } else if key.caseSensitive {
                    byteEquals.append(BytePrefixSpec(predicateIdx: idx, bytes: Array(key.value.utf8), caseSensitive: true))
                } else if TextComparison.isASCII(key.value) {
                    byteEquals.append(
                        BytePrefixSpec(predicateIdx: idx, bytes: TextComparison.asciiLowercasedBytes(key.value), caseSensitive: false))
                } else {
                    let lowered = key.value.lowercased()
                    let loweredUTF8 = Array(lowered.utf8)
                    let window = max(loweredUTF8.count * 3 + 16, 64)
                    unicodeCIEquals.append(
                        UnicodeCISpec(predicateIdx: idx, loweredValue: lowered, loweredUTF8: loweredUTF8, maxInputWindowBytes: window))
                }

            case .contains:
                if key.value.isEmpty {
                    trivialMatches.append(idx)
                } else if key.caseSensitive {
                    let pid = registerCSPattern(Array(key.value.utf8))
                    csContainsMap[pid] = idx
                } else if TextComparison.isASCII(key.value) {
                    let pid = registerCIPattern(TextComparison.asciiLowercasedBytes(key.value))
                    ciContainsMap[pid] = idx
                } else {
                    let lowered = key.value.lowercased()
                    let loweredUTF8 = Array(lowered.utf8)
                    let window = max(loweredUTF8.count * 3 + 16, 64)
                    nonASCIICIContains.append(
                        UnicodeCISpec(predicateIdx: idx, loweredValue: lowered, loweredUTF8: loweredUTF8, maxInputWindowBytes: window))
                }

            case .regex:
                let regexIdx = regexSpecs.count
                if let literal = RegexLiteralExtractor.extractRequiredLiteral(from: key.value) {
                    if key.caseSensitive {
                        let bytes = Array(literal.utf8)
                        let pid = registerCSPattern(bytes)
                        csRegexMap[pid, default: []].append(regexIdx)
                        regexSpecs.append(
                            RegexSpec(predicateIdx: idx, pattern: key.value, caseSensitive: true, anchorByteLength: bytes.count))
                    } else if TextComparison.isASCII(literal) {
                        let bytes = TextComparison.asciiLowercasedBytes(literal)
                        let pid = registerCIPattern(bytes)
                        ciRegexMap[pid, default: []].append(regexIdx)
                        regexSpecs.append(
                            RegexSpec(predicateIdx: idx, pattern: key.value, caseSensitive: false, anchorByteLength: bytes.count))
                    } else {
                        // Non-ASCII case-insensitive literal: run bounded ICU window directly for full Unicode folding.
                        unanchoredRegexIndices.append(regexIdx)
                        regexSpecs.append(
                            RegexSpec(predicateIdx: idx, pattern: key.value, caseSensitive: false, anchorByteLength: nil))
                    }
                } else {
                    unanchoredRegexIndices.append(regexIdx)
                    regexSpecs.append(
                        RegexSpec(predicateIdx: idx, pattern: key.value, caseSensitive: key.caseSensitive, anchorByteLength: nil))
                }
            }
        }

        self.trivialMatchIndices = trivialMatches
        self.emptyCheckIndices = emptyChecks
        self.byteStartsWith = byteStartsWith
        self.unicodeCIStartsWith = unicodeCIStartsWith
        self.maxUnicodeCIStartsWithBytes = unicodeCIStartsWith.map(\.maxInputWindowBytes).max() ?? 0
        self.byteEndsWith = byteEndsWith
        self.unicodeCIEndsWith = unicodeCIEndsWith
        let maxByteEnds = byteEndsWith.map(\.bytes.count).max() ?? 0
        let maxUniEnds = unicodeCIEndsWith.map(\.maxInputWindowBytes).max() ?? 0
        self.maxEndsWithTailBytes = max(maxByteEnds, maxUniEnds)
        self.byteEquals = byteEquals
        self.unicodeCIEquals = unicodeCIEquals
        self.maxUnicodeCIEqualsBytes = unicodeCIEquals.map(\.maxInputWindowBytes).max() ?? 0
        self.nonASCIICIContains = nonASCIICIContains
        self.regexSpecs = regexSpecs
        self.unanchoredRegexIndices = unanchoredRegexIndices

        self.csEngine = Self.compileEngine(
            patterns: csPatterns, containsMap: csContainsMap, regexMap: csRegexMap, caseInsensitive: false)
        self.ciEngine = Self.compileEngine(
            patterns: ciPatterns, containsMap: ciContainsMap, regexMap: ciRegexMap, caseInsensitive: true)

        var overlap = 0
        if csEngine.needsWindow {
            overlap = max(overlap, max(0, csEngine.maxPatternLength - 1))
            if csEngine.hasRegexBindings {
                overlap = max(overlap, max(4096, csEngine.maxPatternLength + 2048))
            }
        }
        if ciEngine.needsWindow {
            overlap = max(overlap, max(0, ciEngine.maxPatternLength - 1))
            if ciEngine.hasRegexBindings {
                overlap = max(overlap, max(4096, ciEngine.maxPatternLength + 2048))
            }
        }
        if !unanchoredRegexIndices.isEmpty {
            overlap = max(overlap, 4096)
        }
        if let maxNonASCII = nonASCIICIContains.map(\.maxInputWindowBytes).max() {
            overlap = max(overlap, maxNonASCII)
        }
        self.requiredOverlapBytes = overlap
        self.needsSlidingWindow = csEngine.needsWindow || ciEngine.needsWindow
            || !unanchoredRegexIndices.isEmpty || !nonASCIICIContains.isEmpty
    }

    private static func compileEngine(
        patterns: [[UInt8]],
        containsMap: [Int: Int],
        regexMap: [Int: [Int]],
        caseInsensitive: Bool
    ) -> MultiPatternEngine {
        guard !patterns.isEmpty else { return .none }
        let bindings: [PatternBinding] = patterns.enumerated().map { pid, bytes in
            PatternBinding(
                patternBytes: bytes,
                containsPredicateIdx: containsMap[pid],
                regexSpecIndices: regexMap[pid] ?? []
            )
        }
        if patterns.count == 1 {
            return .singleSIMD(pattern: patterns[0], binding: bindings[0], caseInsensitive: caseInsensitive)
        }
        if patterns.count <= 64 && patterns.allSatisfy({ $0.count >= 2 }) {
            let teddy = NeonTeddyMatcher(patterns: patterns, caseInsensitive: caseInsensitive)
            return .teddy(matcher: teddy, bindings: bindings)
        }
        let dfa = AhoCorasickDFA(patterns: patterns, caseInsensitive: caseInsensitive)
        return .ahoCorasick(dfa: dfa, bindings: bindings)
    }

    public static func == (lhs: BodyMatchPlan, rhs: BodyMatchPlan) -> Bool {
        lhs.predicates == rhs.predicates && lhs.hasUpstreamRewriteRule == rhs.hasUpstreamRewriteRule
    }
}
