import Foundation
import os

public enum PatternSyntax: String, Sendable, Equatable, Hashable, Codable, CaseIterable { case literal, wildcard, regex }
public enum PatternError: Error, Sendable, Equatable { case empty, tooLong, invalidEscape, invalidRegex, regexTooComplex }

public enum HostPattern {
    private static let hostChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-_")

    public static func matches(_ pattern: String, host: String) -> Bool {
        let p = normalize(pattern)
        if p.isEmpty { return false }
        if p == "*" { return true }
        let h = normalize(host)
        return p.hasPrefix("*.") ? (h.count > p.count - 1 && h.hasSuffix(p.dropFirst())) : h == p
    }

    public static func normalizedUserPattern(_ input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "*" { return "*" }
        let p = normalize(trimmed)
        if p.contains(":") {
            var addr = in6_addr()
            return inet_pton(AF_INET6, p, &addr) == 1 ? p : nil
        }
        let name = p.hasPrefix("*.") ? p.dropFirst(2) : Substring(p)
        return name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0.unicodeScalars.allSatisfy(hostChars.contains) } ? p : nil
    }

    public static func normalize(_ host: String) -> String {
        var h = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if h.hasPrefix("["), h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
        if h.hasSuffix(".") { h.removeLast() }
        return h
    }
}

public struct WildcardPattern: Sendable, Equatable {
    public static let maxPatternBytes = 1024, maxInputScalars = 8192
    private enum Token: Sendable, Equatable { case scalar(UInt32), any, star }
    private let tokens: [Token]

    public init(_ pattern: String) throws {
        guard !pattern.isEmpty else { throw PatternError.empty }
        guard pattern.utf8.count <= Self.maxPatternBytes else { throw PatternError.tooLong }
        var tokens: [Token] = [], it = pattern.unicodeScalars.makeIterator()
        while let s = it.next() {
            switch s {
            case "*": if tokens.last != .star { tokens.append(.star) }
            case "?": tokens.append(.any)
            case "\\":
                guard let esc = it.next(), esc == "*" || esc == "?" || esc == "\\" else { throw PatternError.invalidEscape }
                tokens.append(.scalar(esc.value))
            default: tokens.append(.scalar(s.value))
            }
        }
        self.tokens = tokens
    }

    public func matches(_ text: String) -> Bool { matchWithSteps(text).matched }

    package func matchWithSteps(_ text: String) -> (matched: Bool, steps: Int) {
        let input = Array(text.unicodeScalars.lazy.prefix(Self.maxInputScalars + 1).map(\.value))
        guard input.count <= Self.maxInputScalars else { return (false, 0) }
        var steps = 0, t = 0, p = 0, starToken = -1, starInput = 0
        while t < input.count {
            steps += 1
            if p < tokens.count {
                switch tokens[p] {
                case .star:
                    (starToken, starInput, p) = (p, t, p + 1)
                    continue
                case .any:
                    (t, p) = (t + 1, p + 1)
                    continue
                case .scalar(let v) where v == input[t]:
                    (t, p) = (t + 1, p + 1)
                    continue
                case .scalar: break
                }
            }
            guard starToken >= 0 else { return (false, steps) }
            starInput += 1
            (t, p) = (starInput, starToken + 1)
        }
        while p < tokens.count, tokens[p] == .star { (steps, p) = (steps + 1, p + 1) }
        return (p == tokens.count, steps)
    }
}

public struct RegexBudget: Sendable {
    public var maxDuration: Duration
    public var maxStrikes: Int { didSet { maxStrikes = max(1, maxStrikes) } }
    public var clock: @Sendable () -> Duration
    public static let standard = RegexBudget()
    private static let origin = ContinuousClock.now
    public static let monotonicNow: @Sendable () -> Duration = { RegexBudget.origin.duration(to: ContinuousClock.now) }

    public init(maxDuration: Duration = .milliseconds(2), maxStrikes: Int = 3, clock: @escaping @Sendable () -> Duration = RegexBudget.monotonicNow) {
        (self.maxDuration, self.maxStrikes, self.clock) = (maxDuration, max(1, maxStrikes), clock)
    }
}

public final class RegexAllowance: Sendable {
    private let total: Duration
    private let clock: @Sendable () -> Duration
    private let used = OSAllocatedUnfairLock(initialState: Duration.zero)

    public init(total: Duration = .milliseconds(8), clock: @escaping @Sendable () -> Duration = RegexBudget.monotonicNow) {
        (self.total, self.clock) = (total, clock)
    }
    public var remaining: Duration { used.withLock { Swift.max(total - $0, .zero) } }
    func now() -> Duration { clock() }
    func consume(_ elapsed: Duration) { if elapsed > .zero { used.withLock { $0 += elapsed } } }
}

public enum RegexMatchResult: Sendable, Equatable { case matched, noMatch, timedOut, inputTooLong, disabled }

public final class RegexBreaker: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (strikes: 0, tripped: false))
    private let onTrip: (@Sendable () -> Void)?

    public init() { onTrip = nil }
    init(onTrip: @escaping @Sendable () -> Void) { self.onTrip = onTrip }
    public var count: Int { state.withLock(\.strikes) }
    func isOpen(limit: Int) -> Bool { state.withLock { $0.strikes >= limit } }

    func recordTimeout(limit: Int) {
        let tripped = state.withLock { s -> Bool in
            s.strikes += 1
            if s.strikes >= limit { s.tripped = true }
            return s.strikes == limit
        }
        if tripped { onTrip?() }
    }

    func recordCompletion() { state.withLock { if !$0.tripped && $0.strikes != 0 { $0.strikes = 0 } } }
    public func reset() { state.withLock { $0 = (0, false) } }
}

public enum RegexComplexity {
    public static func isRisky(_ pattern: String) -> Bool {
        let chars = Array(pattern.unicodeScalars)
        var groups: [Bool] = [], i = 0
        func unbounded(at idx: Int) -> Int? {
            guard idx < chars.count else { return nil }
            if chars[idx] == "+" || chars[idx] == "*" { return 1 }
            guard chars[idx] == "{" else { return nil }
            var j = idx + 1, digits = 0
            while j < chars.count, ("0"..."9").contains(chars[j]) { (j, digits) = (j + 1, digits + 1) }
            guard digits > 0, j < chars.count, chars[j] == "," else { return nil }
            j += 1
            while j < chars.count, ("0"..."9").contains(chars[j]) { j += 1 }
            return (j < chars.count && chars[j] == "}" && chars[j - 1] == ",") ? j - idx + 1 : nil
        }
        while i < chars.count {
            switch chars[i] {
            case "\\":
                i += 2
                continue
            case "[":
                i += 1
                if i < chars.count, chars[i] == "^" { i += 1 }
                if i < chars.count, chars[i] == "]" { i += 1 }
                while i < chars.count, chars[i] != "]" { i += chars[i] == "\\" ? 2 : 1 }
                i += 1
                continue
            case "(": groups.append(false)
            case ")":
                guard let inner = groups.popLast() else { break }
                let q = unbounded(at: i + 1) != nil
                if q && inner { return true }
                if (inner || q), !groups.isEmpty { groups[groups.count - 1] = true }
            default:
                if let len = unbounded(at: i) {
                    if !groups.isEmpty { groups[groups.count - 1] = true }
                    i += len
                    continue
                }
            }
            i += 1
        }
        return false
    }
}

private func compileRegex(_ pattern: String, maxBytes: Int, caseInsensitive: Bool, checkRisk: Bool = true, wrapWhole: Bool = false) throws -> NSRegularExpression {
    guard !pattern.isEmpty else { throw PatternError.empty }
    guard pattern.utf8.count <= maxBytes else { throw PatternError.tooLong }
    if checkRisk, RegexComplexity.isRisky(pattern) { throw PatternError.regexTooComplex }
    let opts: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
    guard let bare = try? NSRegularExpression(pattern: pattern, options: opts) else { throw PatternError.invalidRegex }
    guard wrapWhole else { return bare }
    guard let anchored = try? NSRegularExpression(pattern: "\\A(?:" + pattern + ")\\z", options: opts) else { throw PatternError.invalidRegex }
    return anchored
}

private func collectMatches(
    _ expression: NSRegularExpression, in text: String, template: String, expandTemplate: Bool,
    firstOnly: Bool, maxOutputUnits: Int, deadline: Duration, clock: @Sendable () -> Duration,
    checkCancel: Bool
) -> (matches: [BodySearchPattern.TextMatch], timedOut: Bool, cancelled: Bool, tooLong: Bool) {
    let sourceCount = text.utf16.count
    var found: [BodySearchPattern.TextMatch] = [], outUnits = 0, cursor = 0, count = 0
    var timedOut = false, cancelled = false, tooLong = false
    expression.enumerateMatches(in: text, options: [.reportProgress], range: NSRange(location: 0, length: sourceCount)) { res, flags, stop in
        if let res {
            let r = res.range, out = expandTemplate ? expression.replacementString(for: res, in: text, offset: 0, template: template) : template
            outUnits += (r.location - cursor) + out.utf16.count
            found.append(.init(location: r.location, length: r.length, replacement: out))
            (cursor, count) = (r.location + r.length, count + 1)
            if outUnits > maxOutputUnits { (tooLong, stop.pointee) = (true, true) }
            else if firstOnly { stop.pointee = true }
            else if checkCancel, Task.isCancelled { (cancelled, stop.pointee) = (true, true) }
            else if count.isMultiple(of: 256), clock() > deadline { (timedOut, stop.pointee) = (true, true) }
        } else if flags.contains(.progress) {
            if checkCancel, Task.isCancelled { (cancelled, stop.pointee) = (true, true) }
            else if clock() > deadline { (timedOut, stop.pointee) = (true, true) }
        }
    }
    if !timedOut && !cancelled && !tooLong && outUnits + (sourceCount - cursor) > maxOutputUnits { tooLong = true }
    return (found, timedOut, cancelled, tooLong)
}

private func applyMatches(_ matches: [BodySearchPattern.TextMatch], to text: String) -> String {
    let source = Array(text.utf16)
    var output: [UInt16] = [], cursor = 0
    for m in matches {
        output.append(contentsOf: source[cursor..<m.location])
        output.append(contentsOf: m.replacement.utf16)
        cursor = m.location + m.length
    }
    output.append(contentsOf: source[cursor...])
    return String(decoding: output, as: UTF16.self)
}

public final class RegexPattern: Sendable {
    public static let maxPatternBytes = 1024, maxInputBytes = 8192
    static let maxOutputBytes = 65_536
    public enum Mode: Sendable, Hashable { case whole, find }
    public enum ReplaceResult: Sendable, Equatable { case replaced(String), noMatch, timedOut, inputTooLong, disabled }

    private let expression: NSRegularExpression
    private let mode: Mode
    private let budget: RegexBudget
    private let breaker: RegexBreaker

    public convenience init(_ pattern: String, caseInsensitive: Bool, budget: RegexBudget = .standard, breaker: RegexBreaker = RegexBreaker()) throws {
        try self.init(pattern, mode: .whole, caseInsensitive: caseInsensitive, budget: budget, breaker: breaker)
    }

    public init(_ pattern: String, mode: Mode, caseInsensitive: Bool, budget: RegexBudget = .standard, breaker: RegexBreaker = RegexBreaker()) throws {
        self.expression = try compileRegex(pattern, maxBytes: Self.maxPatternBytes, caseInsensitive: caseInsensitive, wrapWhole: mode == .whole)
        (self.mode, self.budget, self.breaker) = (mode, budget, breaker)
    }

    public var isDisabled: Bool { breaker.isOpen(limit: budget.maxStrikes) }
    public func resetStrikes() { breaker.reset() }
    package var timeoutCount: Int { breaker.count }
    var bodyBudget: RegexBudget { budget }
    func recordBodyCompletion() { breaker.recordCompletion() }

    public func matches(_ text: String) -> RegexMatchResult { run(text, limit: budget.maxDuration, allowanceBound: false) }

    func matchesBody(_ text: String, maxInputBytes: Int, maxDuration: Duration? = nil) -> RegexMatchResult {
        let capped = maxDuration.map { $0 < budget.maxDuration } ?? false
        return run(text, limit: capped ? maxDuration! : budget.maxDuration, allowanceBound: capped, inputCap: maxInputBytes)
    }

    public func matches(_ text: String, allowance: RegexAllowance) -> RegexMatchResult {
        guard text.utf8.count <= Self.maxInputBytes else { return .inputTooLong }
        guard !isDisabled else { return .disabled }
        let rem = allowance.remaining
        guard rem > .zero else { return .timedOut }
        let limited = rem < budget.maxDuration, started = allowance.now()
        let result = run(text, limit: limited ? rem : budget.maxDuration, allowanceBound: limited)
        allowance.consume(allowance.now() - started)
        return result
    }

    func matchesBodyWindow(
        _ text: String, searchRange: NSRange, withoutAnchoringBounds: Bool,
        deadline: Duration, countsStrikes: Bool, checkDeadlineBeforeRun: Bool
    ) -> RegexMatchResult {
        guard !isDisabled else { return .disabled }
        if checkDeadlineBeforeRun, budget.clock() > deadline {
            if countsStrikes { breaker.recordTimeout(limit: budget.maxStrikes) }
            return .timedOut
        }
        let opts: NSRegularExpression.MatchingOptions = withoutAnchoringBounds ? [.reportProgress, .withoutAnchoringBounds] : [.reportProgress]
        let (matched, timedOut) = probeMatch(in: text, options: opts, range: searchRange, deadline: deadline)
        if matched {
            breaker.recordCompletion()
            return .matched
        }
        if timedOut {
            if countsStrikes { breaker.recordTimeout(limit: budget.maxStrikes) }
            return .timedOut
        }
        return .noMatch
    }

    func replacingMatches(in text: String, template: String, allowance: RegexAllowance, outputLimit: Int = RegexPattern.maxOutputBytes) -> ReplaceResult {
        guard mode == .find else { return .noMatch }
        guard text.utf8.count <= Self.maxInputBytes else { return .inputTooLong }
        guard !isDisabled else { return .disabled }
        let rem = allowance.remaining
        guard rem > .zero else { return .timedOut }
        let limited = rem < budget.maxDuration, started = allowance.now(), clock = budget.clock
        let res = collectMatches(
            expression, in: text, template: template, expandTemplate: true, firstOnly: false,
            maxOutputUnits: outputLimit, deadline: clock() + (limited ? rem : budget.maxDuration), clock: clock, checkCancel: false)
        allowance.consume(allowance.now() - started)
        if res.timedOut {
            if !limited { breaker.recordTimeout(limit: budget.maxStrikes) }
            return .timedOut
        }
        breaker.recordCompletion()
        if res.tooLong { return .inputTooLong }
        guard !res.matches.isEmpty else { return .noMatch }
        let replaced = applyMatches(res.matches, to: text)
        return replaced.utf8.count > outputLimit ? .inputTooLong : .replaced(replaced)
    }

    private func run(_ text: String, limit: Duration, allowanceBound: Bool, inputCap: Int = RegexPattern.maxInputBytes) -> RegexMatchResult {
        guard text.utf8.count <= inputCap else { return .inputTooLong }
        guard !isDisabled else { return .disabled }
        let opts: NSRegularExpression.MatchingOptions = mode == .whole ? [.reportProgress, .anchored] : [.reportProgress]
        let (matched, timedOut) = probeMatch(in: text, options: opts, range: NSRange(text.startIndex..., in: text), deadline: budget.clock() + limit)
        if matched || !timedOut {
            breaker.recordCompletion()
            return matched ? .matched : .noMatch
        }
        if !allowanceBound { breaker.recordTimeout(limit: budget.maxStrikes) }
        return .timedOut
    }

    private func probeMatch(in text: String, options: NSRegularExpression.MatchingOptions, range: NSRange, deadline: Duration) -> (Bool, Bool) {
        var matched = false, timedOut = false
        let clock = budget.clock
        expression.enumerateMatches(in: text, options: options, range: range) { res, flags, stop in
            if res != nil { (matched, stop.pointee) = (true, true) }
            else if flags.contains(.progress), !timedOut, clock() > deadline { (timedOut, stop.pointee) = (true, true) }
        }
        return (matched, timedOut)
    }
}

public final class BodySearchPattern: Sendable {
    public enum ReplaceResult: Sendable, Equatable { case replaced(String, count: Int), noMatch, timedOut, disabled, inputTooLong }
    package struct TextMatch: Sendable, Equatable {
        package var location: Int
        package var length: Int
        package var replacement: String
    }
    package enum MatchResult: Sendable, Equatable { case matched([TextMatch]), noMatch, timedOut, disabled, inputTooLong }

    private let expression: NSRegularExpression
    private let isRegex: Bool
    private let budget: RegexBudget
    private let breaker: RegexBreaker

    init(find: String, syntax: BodyFindSyntax, caseSensitive: Bool, budget: RegexBudget, breaker: RegexBreaker) throws {
        guard !find.isEmpty else { throw PatternError.empty }
        guard find.utf8.count <= BodyRewriteAction.maxFindBytes else { throw PatternError.tooLong }
        if syntax == .regex, RegexComplexity.isRisky(find) { throw PatternError.regexTooComplex }
        let src = syntax == .regex ? find : NSRegularExpression.escapedPattern(for: find)
        self.expression = try compileRegex(src, maxBytes: .max, caseInsensitive: !caseSensitive, checkRisk: false)
        (self.isRegex, self.budget, self.breaker) = (syntax == .regex, budget, breaker)
    }

    var isDisabled: Bool { breaker.isOpen(limit: budget.maxStrikes) }

    public func replace(in text: String, with replacement: String, scope: BodyReplaceScope, maxOutputUnits: Int = .max, countsStrikes: Bool = true) -> ReplaceResult {
        switch matches(in: text, with: replacement, scope: scope, maxOutputUnits: maxOutputUnits, countsStrikes: countsStrikes) {
        case .noMatch: .noMatch
        case .timedOut: .timedOut
        case .disabled: .disabled
        case .inputTooLong: .inputTooLong
        case .matched(let found): .replaced(applyMatches(found, to: text), count: found.count)
        }
    }

    package func matches(in text: String, with replacement: String, scope: BodyReplaceScope, maxOutputUnits: Int = .max, countsStrikes: Bool = true) -> MatchResult {
        guard !isDisabled else { return .disabled }
        guard !Task.isCancelled else { return .noMatch }
        let res = collectMatches(
            expression, in: text, template: replacement, expandTemplate: isRegex, firstOnly: scope == .first,
            maxOutputUnits: maxOutputUnits, deadline: budget.clock() + budget.maxDuration, clock: budget.clock, checkCancel: true)
        if res.cancelled { return .noMatch }
        if res.timedOut {
            if countsStrikes { breaker.recordTimeout(limit: budget.maxStrikes) }
            return .timedOut
        }
        if countsStrikes { breaker.recordCompletion() }
        if res.tooLong { return .inputTooLong }
        return res.matches.isEmpty ? .noMatch : .matched(res.matches)
    }
}

public final class PatternCache: Sendable {
    public static let shared = PatternCache()
    private static let log = Logger(subsystem: "ProxyWoman", category: "RulesEngine")

    private struct RegexKey: Hashable, Sendable {
        let pattern: String
        let mode: RegexPattern.Mode
        let caseInsensitive: Bool
    }
    private struct BodyKey: Hashable, Sendable {
        let find: String
        let syntax: BodyFindSyntax
        let caseSensitive: Bool
    }

    private struct Table<Key: Hashable & Sendable, Value: Sendable>: Sendable {
        private var entries: [Key: (value: Value, tick: UInt64)] = [:]
        private var clock: UInt64 = 0
        var count: Int { entries.count }
        func peek(_ key: Key) -> Value? { entries[key]?.value }
        mutating func lookup(_ key: Key) -> Value? {
            guard var e = entries[key] else { return nil }
            clock += 1
            e.tick = clock
            entries[key] = e
            return e.value
        }
        mutating func insert(_ value: Value, for key: Key, capacity: Int, expendable: (Value) -> Bool = { _ in true }) -> Value {
            if let existing = lookup(key) { return existing }
            if entries.count >= capacity {
                var oldest: (Key, UInt64)?, oldestExp: (Key, UInt64)?
                for (k, e) in entries {
                    if oldest.map({ e.tick < $0.1 }) ?? true { oldest = (k, e.tick) }
                    if expendable(e.value), oldestExp.map({ e.tick < $0.1 }) ?? true { oldestExp = (k, e.tick) }
                }
                if let victim = oldestExp?.0 ?? oldest?.0 { entries[victim] = nil }
            }
            clock += 1
            entries[key] = (value, clock)
            return value
        }
    }

    private struct State: Sendable {
        var wildcards = Table<String, WildcardPattern>()
        var regexes = Table<RegexKey, RegexPattern>()
        var breakers = Table<RegexKey, RegexBreaker>()
        var bodies = Table<BodyKey, BodySearchPattern>()
        var bodyBreakers = Table<BodyKey, RegexBreaker>()
        var bodyFinds = Table<BodyKey, RegexPattern>()
    }

    private let capacity: Int
    private let breakerCapacity: Int
    private let budget: RegexBudget
    let bodyBudget: RegexBudget
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let observers = OSAllocatedUnfairLock<[@Sendable () -> Void]>(initialState: [])

    public init(budget: RegexBudget = .standard, bodyBudget: RegexBudget = RegexBudget(maxDuration: .seconds(5)), capacity: Int = 256, breakerCapacity: Int? = nil) {
        (self.budget, self.bodyBudget, self.capacity) = (budget, bodyBudget, max(1, capacity))
        self.breakerCapacity = max(1, breakerCapacity ?? max(1024, capacity * 4))
    }

    private func cached<K: Hashable & Sendable, V: Sendable>(_ kp: WritableKeyPath<State, Table<K, V>> & Sendable, key: K, build: () throws -> V) rethrows -> V {
        if let hit = state.withLock({ $0[keyPath: kp].lookup(key) }) { return hit }
        let compiled = try build()
        return state.withLock { $0[keyPath: kp].insert(compiled, for: key, capacity: capacity) }
    }

    private func breaker<K: Hashable & Sendable>(_ kp: WritableKeyPath<State, Table<K, RegexBreaker>> & Sendable, key: K, label: String) -> RegexBreaker {
        state.withLock { $0[keyPath: kp].insert(RegexBreaker { [weak self] in self?.patternDisabled(label) }, for: key, capacity: breakerCapacity, expendable: { $0.count == 0 }) }
    }

    public func wildcard(_ pattern: String) throws -> WildcardPattern { try cached(\.wildcards, key: pattern) { try WildcardPattern(pattern) } }

    public func regex(_ pattern: String, mode: RegexPattern.Mode = .whole, caseInsensitive: Bool) throws -> RegexPattern {
        let key = RegexKey(pattern: pattern, mode: mode, caseInsensitive: caseInsensitive)
        return try cached(\.regexes, key: key) { try RegexPattern(pattern, mode: mode, caseInsensitive: caseInsensitive, budget: budget, breaker: breaker(\.breakers, key: key, label: pattern)) }
    }

    public func prepareRegex(_ pattern: String, mode: RegexPattern.Mode = .whole, caseInsensitive: Bool) throws {
        _ = try regex(pattern, mode: mode, caseInsensitive: caseInsensitive)
        resetStrikes(pattern, mode: mode, caseInsensitive: caseInsensitive)
    }

    public func resetStrikes(_ pattern: String, mode: RegexPattern.Mode = .whole, caseInsensitive: Bool) {
        state.withLock { $0.breakers.peek(RegexKey(pattern: pattern, mode: mode, caseInsensitive: caseInsensitive)) }?.reset()
    }

    public func isRegexDisabled(_ pattern: String, mode: RegexPattern.Mode = .whole, caseInsensitive: Bool) -> Bool {
        state.withLock { $0.breakers.peek(RegexKey(pattern: pattern, mode: mode, caseInsensitive: caseInsensitive)) }?.isOpen(limit: budget.maxStrikes) ?? false
    }

    public func bodyPattern(_ action: BodyRewriteAction) throws -> BodySearchPattern {
        let key = BodyKey(find: action.find, syntax: action.effectiveSyntax, caseSensitive: action.caseSensitive)
        return try cached(\.bodies, key: key) { try BodySearchPattern(find: action.find, syntax: action.effectiveSyntax, caseSensitive: action.caseSensitive, budget: bodyBudget, breaker: breaker(\.bodyBreakers, key: key, label: key.find)) }
    }

    func bodyRegex(_ pattern: String, caseInsensitive: Bool) throws -> RegexPattern {
        let key = BodyKey(find: pattern, syntax: .regex, caseSensitive: !caseInsensitive)
        return try cached(\.bodyFinds, key: key) { try RegexPattern(pattern, mode: .find, caseInsensitive: caseInsensitive, budget: bodyBudget, breaker: breaker(\.bodyBreakers, key: key, label: pattern)) }
    }

    public func prepareBodyPattern(_ action: BodyRewriteAction) throws {
        _ = try bodyPattern(action)
        state.withLock { $0.bodyBreakers.peek(BodyKey(find: action.find, syntax: action.effectiveSyntax, caseSensitive: action.caseSensitive)) }?.reset()
    }

    public func isBodyPatternDisabled(_ action: BodyRewriteAction) -> Bool {
        state.withLock { $0.bodyBreakers.peek(BodyKey(find: action.find, syntax: action.effectiveSyntax, caseSensitive: action.caseSensitive)) }?.isOpen(limit: bodyBudget.maxStrikes) ?? false
    }

    public func addDisableObserver(_ handler: @escaping @Sendable () -> Void) { observers.withLock { $0.append(handler) } }
    package var count: Int { state.withLock { $0.wildcards.count + $0.regexes.count } }

    private func patternDisabled(_ pattern: String) {
        Self.log.notice("regular expression switched off after consecutive timeouts: \(pattern, privacy: .private(mask: .hash))")
        for handler in observers.withLock({ $0 }) { handler() }
    }
}
