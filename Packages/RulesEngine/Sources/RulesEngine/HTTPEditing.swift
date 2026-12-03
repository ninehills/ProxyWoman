import FlowStore
import Foundation

func bytesEqual(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }
func bytesEqual(_ a: [String], _ b: [String]) -> Bool { a.count == b.count && zip(a, b).allSatisfy(bytesEqual) }

enum ByteText {
    static func string(_ bytes: ArraySlice<UInt8>) -> String { String(decoding: bytes, as: UTF8.self) }
    static func split(_ text: String, _ sep: UInt8) -> [String] { Array(text.utf8).split(separator: sep, omittingEmptySubsequences: false).map(string) }
    static func partition(_ text: String, _ sep: UInt8, last: Bool = false) -> (before: String, after: String)? {
        let b = Array(text.utf8)
        guard let i = last ? b.lastIndex(of: sep) : b.firstIndex(of: sep) else { return nil }
        return (string(b[..<i]), string(b[(i + 1)...]))
    }
    static func trimmed(_ text: String) -> String {
        var b = Array(text.utf8)[...]
        while let f = b.first, f == 32 || f == 9 { b = b.dropFirst() }
        while let l = b.last, l == 32 || l == 9 { b = b.dropLast() }
        return string(b)
    }
    static func asciiLowercased(_ text: String) -> String { String(decoding: text.utf8.map(TextComparison.asciiLower), as: UTF8.self) }
    static func sameName(_ a: String, _ b: String, exact: Bool) -> Bool { exact ? bytesEqual(a, b) : bytesEqual(asciiLowercased(a), asciiLowercased(b)) }
}

enum LiteralReplace {
    static func apply(_ text: String, find: String, replacement: String, caseSensitive: Bool) -> String {
        find.isEmpty ? text : text.replacingOccurrences(of: find, with: replacement, options: caseSensitive ? [.literal] : [.literal, .caseInsensitive])
    }
}

enum KVOp {
    case set(String, String), add(String, String), addIfMissing(String, String), remove(String)
    case appendToValue(String, String), findReplace(String?, String, String, Bool), regex(String?, String, String, Bool)

    var name: String {
        switch self {
        case .set(let n, _), .add(let n, _), .addIfMissing(let n, _), .remove(let n), .appendToValue(let n, _): n
        case .findReplace(let n, _, _, _), .regex(let n, _, _, _): n ?? ""
        }
    }
    var value: String? {
        switch self {
        case .set(_, let v), .add(_, let v), .addIfMissing(_, let v), .appendToValue(_, let v),
            .findReplace(_, _, let v, _), .regex(_, _, let v, _): v
        case .remove: nil
        }
    }
    var editRegex: EditRegex? { if case .regex(_, let p, _, let cs) = self { EditRegex(pattern: p, caseInsensitive: !cs) } else { nil } }
}

private enum KVEngine {
    static func apply<Item>(
        _ ops: [(op: KVOp, exact: Bool)], to items: inout [Item],
        name: (Item) -> String, value: (Item) -> String?, isProtected: (Item) -> Bool = { _ in false },
        skipEmptyOnSetAll: (Item) -> Bool = { _ in false }, sameItems: ([Item], [Item]) -> Bool = { _, _ in true },
        collapse: Bool = true, preserveNameOnSet: Bool = false, make: (String, String) -> Item, setValue: (Item, String) -> Item,
        allowance: RegexAllowance, cache: PatternCache
    ) -> (lookups: Int, touched: Int, problem: RuleOutcomeCode?) {
        var lookups = 0, touched = 0, problem: RuleOutcomeCode?
        func selects(_ item: Item, _ key: String?, exact: Bool) -> Bool {
            guard !isProtected(item) && !skipEmptyOnSetAll(item) else { return false }
            return key.map { $0.isEmpty || ByteText.sameName(name(item), $0, exact: exact) } ?? true
        }
        func rewrite(_ key: String?, exact: Bool, countAlways: Bool = false, _ tx: (String) -> String) {
            for i in items.indices where selects(items[i], key, exact: exact) {
                guard let v = value(items[i]) else { continue }
                let rep = tx(v)
                if countAlways || !bytesEqual(rep, v) {
                    items[i] = setValue(items[i], rep)
                    touched += 1
                }
            }
        }
        for (op, exact) in ops {
            switch op {
            case .set(let n, let v) where n.isEmpty:
                for i in items.indices where !isProtected(items[i]) && !skipEmptyOnSetAll(items[i]) {
                    if value(items[i]).map({ !bytesEqual($0, v) }) ?? true { items[i] = setValue(items[i], v) }
                }
            case .remove(let n) where n.isEmpty: items.removeAll { !isProtected($0) }
            case .addIfMissing(let n, _) where n.isEmpty, .add(let n, _) where n.isEmpty: continue
            case .set(let n, let v):
                let before = items, hits = items.indices.filter { ByteText.sameName(name(items[$0]), n, exact: exact) }
                if let first = hits.first {
                    if collapse {
                        if preserveNameOnSet {
                            if value(items[first]).map({ !bytesEqual($0, v) }) ?? true { items[first] = setValue(items[first], v) }
                        } else { items[first] = make(n, v) }
                        for i in hits.dropFirst().reversed() { items.remove(at: i) }
                    } else {
                        for i in hits where value(items[i]).map({ !bytesEqual($0, v) }) ?? true { items[i] = setValue(items[i], v) }
                    }
                } else { items.append(make(n, v)) }
                if !sameItems(items, before) { touched += 1 }
            case .add(let n, let v):
                items.append(make(n, v))
                touched += 1
            case .addIfMissing(let n, let v):
                if !items.contains(where: { ByteText.sameName(name($0), n, exact: exact) }) { items.append(make(n, v)) }
            case .remove(let n):
                let before = items
                items.removeAll { ByteText.sameName(name($0), n, exact: exact) }
                if !sameItems(items, before) { touched += 1 }
            case .appendToValue(let n, let t):
                lookups += 1
                rewrite(n, exact: exact, countAlways: true) { $0 + t }
            case .findReplace(let n, let f, let r, let cs):
                lookups += 1
                rewrite(n, exact: exact) { LiteralReplace.apply($0, find: f, replacement: r, caseSensitive: cs) }
            case .regex(let n, let p, let r, let cs):
                lookups += 1
                guard let compiled = try? cache.regex(p, mode: .find, caseInsensitive: !cs) else { continue }
                var found: RuleOutcomeCode?
                rewrite(n, exact: exact) { cur in
                    switch compiled.replacingMatches(in: cur, template: r, allowance: allowance) {
                    case .replaced(let text): return text
                    case .noMatch, .inputTooLong: return cur
                    case .timedOut:
                        found = found ?? .patternTimedOut
                        return cur
                    case .disabled:
                        found = found ?? .patternDisabled
                        return cur
                    }
                }
                problem = problem ?? found
            }
        }
        return (lookups, touched, problem)
    }
}

public enum HeaderEdit: Sendable, Equatable, Hashable, Codable {
    case set(name: String, value: String, nameCaseSensitive: Bool? = nil)
    case append(name: String, value: String, nameCaseSensitive: Bool? = nil)
    case remove(name: String, nameCaseSensitive: Bool? = nil)
    case addIfMissing(name: String, value: String, nameCaseSensitive: Bool? = nil)
    case appendToValue(name: String, text: String, nameCaseSensitive: Bool? = nil)
    case findReplace(name: String, find: String, replacement: String, caseSensitive: Bool, nameCaseSensitive: Bool? = nil)
    case regex(name: String, pattern: String, replacement: String, caseSensitive: Bool, nameCaseSensitive: Bool? = nil)

    public var name: String { kvOp.name }
    public var value: String? { kvOp.value }
    public var nameCaseSensitive: Bool? {
        switch self {
        case .set(_, _, let f), .append(_, _, let f), .remove(_, let f), .addIfMissing(_, _, let f),
            .appendToValue(_, _, let f), .findReplace(_, _, _, _, let f), .regex(_, _, _, _, let f): f
        }
    }
    public var matchesNameExactly: Bool { nameCaseSensitive == true }
    var isLegacyMethod: Bool {
        switch self {
        case .set, .append, .remove: nameCaseSensitive == nil
        default: false
        }
    }
    var kvOp: KVOp {
        switch self {
        case .set(let n, let v, _): .set(n, v)
        case .append(let n, let v, _): .add(n, v)
        case .remove(let n, _): .remove(n)
        case .addIfMissing(let n, let v, _): .addIfMissing(n, v)
        case .appendToValue(let n, let t, _): .appendToValue(n, t)
        case .findReplace(let n, let f, let r, let c, _): .findReplace(n, f, r, c)
        case .regex(let n, let p, let r, let c, _): .regex(n, p, r, c)
        }
    }
    public func settingNameCaseSensitive(_ flag: Bool?) -> HeaderEdit {
        switch self {
        case .set(let n, let v, _): .set(name: n, value: v, nameCaseSensitive: flag)
        case .append(let n, let v, _): .append(name: n, value: v, nameCaseSensitive: flag)
        case .remove(let n, _): .remove(name: n, nameCaseSensitive: flag)
        case .addIfMissing(let n, let v, _): .addIfMissing(name: n, value: v, nameCaseSensitive: flag)
        case .appendToValue(let n, let t, _): .appendToValue(name: n, text: t, nameCaseSensitive: flag)
        case .findReplace(let n, let f, let r, let c, _): .findReplace(name: n, find: f, replacement: r, caseSensitive: c, nameCaseSensitive: flag)
        case .regex(let n, let p, let r, let c, _): .regex(name: n, pattern: p, replacement: r, caseSensitive: c, nameCaseSensitive: flag)
        }
    }
}

struct HeaderEditResult: Equatable {
    var headers: [HeaderField]
    var changed: Bool
    var matchedNothing: Bool
    var patternProblem: RuleOutcomeCode?
}

extension Array where Element == HeaderField {
    private static func sameHeaders(_ a: [HeaderField], _ b: [HeaderField]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { bytesEqual($0.name, $1.name) && bytesEqual($0.value, $1.value) }
    }

    public func applying(_ operations: [HeaderEdit]) -> [HeaderField] {
        var fields = self
        for op in operations {
            let match: (HeaderField, String) -> Bool = { op.matchesNameExactly ? bytesEqual($0.name, $1) : $0.name.caseInsensitiveCompare($1) == .orderedSame }
            switch op {
            case .append(let n, let v, _): fields.append(HeaderField(name: n, value: v))
            case .remove(let n, _): fields.removeAll { match($0, n) }
            case .set(let n, let v, _):
                let hits = fields.indices.filter { match(fields[$0], n) }
                guard let first = hits.first else {
                    fields.append(HeaderField(name: n, value: v))
                    continue
                }
                fields[first] = HeaderField(name: n, value: v)
                for i in hits.dropFirst().reversed() { fields.remove(at: i) }
            default: continue
            }
        }
        return fields
    }

    func applying(_ operations: [HeaderEdit], allowance: RegexAllowance, cache: PatternCache) -> HeaderEditResult {
        var fields = self
        let isGuarded = HTTPMutationValidator.guardedFieldCheck(for: self)
        let res = KVEngine.apply(
            operations.map { ($0.kvOp, $0.matchesNameExactly) }, to: &fields,
            name: \.name, value: \.value, isProtected: { isGuarded($0.name) }, sameItems: Self.sameHeaders,
            make: { HeaderField(name: $0, value: $1) }, setValue: { HeaderField(name: $0.name, value: $1) },
            allowance: allowance, cache: cache)
        return HeaderEditResult(headers: fields, changed: !Self.sameHeaders(fields, self), matchedNothing: res.lookups > 0 && res.touched == 0, patternProblem: res.problem)
    }
}

public enum QueryEdit: Codable, Sendable, Equatable, Hashable {
    case set(name: String, value: String, nameCaseSensitive: Bool? = nil)
    case add(name: String, value: String, nameCaseSensitive: Bool? = nil)
    case remove(name: String, nameCaseSensitive: Bool? = nil)
    case findReplace(name: String?, find: String, replacement: String, caseSensitive: Bool, nameCaseSensitive: Bool? = nil)
    case regex(name: String?, pattern: String, replacement: String, caseSensitive: Bool, nameCaseSensitive: Bool? = nil)
    case addIfMissing(name: String, value: String, nameCaseSensitive: Bool? = nil)
    case appendToValue(name: String, text: String, nameCaseSensitive: Bool? = nil)

    public var nameCaseSensitive: Bool? {
        switch self {
        case .set(_, _, let f), .add(_, _, let f), .addIfMissing(_, _, let f), .appendToValue(_, _, let f),
            .remove(_, let f), .findReplace(_, _, _, _, let f), .regex(_, _, _, _, let f): f
        }
    }
    public var matchesNameExactly: Bool { nameCaseSensitive != false }
    var kvOp: KVOp {
        switch self {
        case .set(let n, let v, _): .set(n, v)
        case .add(let n, let v, _): .add(n, v)
        case .addIfMissing(let n, let v, _): .addIfMissing(n, v)
        case .appendToValue(let n, let t, _): .appendToValue(n, t)
        case .remove(let n, _): .remove(n)
        case .findReplace(let n, let f, let r, let c, _): .findReplace(n, f, r, c)
        case .regex(let n, let p, let r, let c, _): .regex(n, p, r, c)
        }
    }
    public func settingNameCaseSensitive(_ flag: Bool?) -> QueryEdit {
        switch self {
        case .set(let n, let v, _): .set(name: n, value: v, nameCaseSensitive: flag)
        case .add(let n, let v, _): .add(name: n, value: v, nameCaseSensitive: flag)
        case .addIfMissing(let n, let v, _): .addIfMissing(name: n, value: v, nameCaseSensitive: flag)
        case .appendToValue(let n, let t, _): .appendToValue(name: n, text: t, nameCaseSensitive: flag)
        case .remove(let n, _): .remove(name: n, nameCaseSensitive: flag)
        case .findReplace(let n, let f, let r, let c, _): .findReplace(name: n, find: f, replacement: r, caseSensitive: c, nameCaseSensitive: flag)
        case .regex(let n, let p, let r, let c, _): .regex(name: n, pattern: p, replacement: r, caseSensitive: c, nameCaseSensitive: flag)
        }
    }
}

public struct QueryEditAction: Codable, Sendable, Equatable, Hashable {
    public var operations: [QueryEdit]
    public init(operations: [QueryEdit]) { self.operations = operations }
}

enum QueryEditing {
    struct Edited: Equatable {
        var pathAndQuery: String
        var patternProblem: RuleOutcomeCode?
    }

    static func apply(_ edits: [QueryEdit], to pq: String) -> String { apply(edits, to: pq, allowance: RegexAllowance(), cache: .shared).pathAndQuery }
    static func isValidComponent(_ text: String) -> Bool { text.utf8.allSatisfy { $0 > 32 && $0 < 127 && $0 != 35 } }

    static func apply(_ edits: [QueryEdit], to pathAndQuery: String, allowance: RegexAllowance, cache: PatternCache) -> Edited {
        guard pathAndQuery != "*" else { return Edited(pathAndQuery: pathAndQuery) }
        let (path, initSegs): (String, [String]) = ByteText.partition(pathAndQuery, 63).map {
            ($0.before, $0.after.isEmpty ? [] : ByteText.split($0.after, 38))
        } ?? (pathAndQuery, [])
        var segments = initSegs
        func split(_ s: String) -> (String, String?) { ByteText.partition(s, 61).map { ($0.before, $0.after) } ?? (s, nil) }
        let res = KVEngine.apply(
            edits.map { ($0.kvOp, $0.matchesNameExactly) }, to: &segments,
            name: { split($0).0 }, value: { split($0).1 }, skipEmptyOnSetAll: \.isEmpty,
            make: { $0 + "=" + $1 }, setValue: { split($0).0 + "=" + $1 }, allowance: allowance, cache: cache)
        guard !bytesEqual(segments, initSegs) else { return Edited(pathAndQuery: pathAndQuery, patternProblem: res.problem) }
        return Edited(pathAndQuery: segments.isEmpty ? path : path + "?" + segments.joined(separator: "&"), patternProblem: res.problem)
    }
}

public enum CookieEdit: Codable, Sendable, Equatable, Hashable {
    case set(name: String, value: String, nameCaseSensitive: Bool? = nil)
    case addIfMissing(name: String, value: String, nameCaseSensitive: Bool? = nil)
    case remove(name: String, nameCaseSensitive: Bool? = nil)
    case findReplace(name: String?, find: String, replacement: String, caseSensitive: Bool, nameCaseSensitive: Bool? = nil)
    case regex(name: String?, pattern: String, replacement: String, caseSensitive: Bool, nameCaseSensitive: Bool? = nil)
    case appendToValue(name: String, text: String, nameCaseSensitive: Bool? = nil)

    public var nameCaseSensitive: Bool? {
        switch self {
        case .set(_, _, let f), .addIfMissing(_, _, let f), .appendToValue(_, _, let f), .remove(_, let f),
            .findReplace(_, _, _, _, let f), .regex(_, _, _, _, let f): f
        }
    }
    public var matchesNameExactly: Bool { nameCaseSensitive != false }
    var kvOp: KVOp {
        switch self {
        case .set(let n, let v, _): .set(n, v)
        case .addIfMissing(let n, let v, _): .addIfMissing(n, v)
        case .appendToValue(let n, let t, _): .appendToValue(n, t)
        case .remove(let n, _): .remove(n)
        case .findReplace(let n, let f, let r, let c, _): .findReplace(n, f, r, c)
        case .regex(let n, let p, let r, let c, _): .regex(n, p, r, c)
        }
    }
    public func settingNameCaseSensitive(_ flag: Bool?) -> CookieEdit {
        switch self {
        case .set(let n, let v, _): .set(name: n, value: v, nameCaseSensitive: flag)
        case .addIfMissing(let n, let v, _): .addIfMissing(name: n, value: v, nameCaseSensitive: flag)
        case .appendToValue(let n, let t, _): .appendToValue(name: n, text: t, nameCaseSensitive: flag)
        case .remove(let n, _): .remove(name: n, nameCaseSensitive: flag)
        case .findReplace(let n, let f, let r, let c, _): .findReplace(name: n, find: f, replacement: r, caseSensitive: c, nameCaseSensitive: flag)
        case .regex(let n, let p, let r, let c, _): .regex(name: n, pattern: p, replacement: r, caseSensitive: c, nameCaseSensitive: flag)
        }
    }
}

struct CookieEditResult: Equatable {
    var headers: [HeaderField]
    var patternProblem: RuleOutcomeCode?
}

enum CookieEditing {
    private struct Cookie: Equatable {
        var raw: String
        var origin: Int?
        var parts: (pair: String, attrs: String) { ByteText.partition(raw, 59).map { ($0.before, ";" + $0.after) } ?? (raw, "") }
        var name: String { ByteText.trimmed(ByteText.partition(parts.pair, 61)?.before ?? parts.pair) }
        var value: String? { ByteText.partition(parts.pair, 61).map { ByteText.trimmed($0.after) } }
        func replacingValue(_ new: String) -> Cookie { Cookie(raw: name + "=" + new + parts.attrs, origin: origin) }
    }

    static func applyToRequest(_ edits: [CookieEdit], headers: [HeaderField], allowance: RegexAllowance, cache: PatternCache) -> CookieEditResult {
        let pos = headers.indices.filter { bytesEqual(ByteText.asciiLowercased(headers[$0].name), "cookie") }
        var cookies = pos.flatMap { i in
            ByteText.split(headers[i].value, 59).compactMap { p -> Cookie? in
                let t = ByteText.trimmed(p)
                return t.isEmpty ? nil : Cookie(raw: t, origin: i)
            }
        }
        let orig = cookies, problem = applyEdits(edits, to: &cookies, collapse: true, allowance: allowance, cache: cache)
        guard !bytesEqual(cookies.map(\.raw), orig.map(\.raw)) else { return CookieEditResult(headers: headers, patternProblem: problem) }
        let joined = cookies.map(\.raw).joined(separator: "; ")
        var res = headers.enumerated().compactMap { i, f -> HeaderField? in !pos.contains(i) ? f : (i == pos.first && !cookies.isEmpty ? HeaderField(name: f.name, value: joined) : nil) }
        if pos.isEmpty { res.append(HeaderField(name: "Cookie", value: joined)) }
        return CookieEditResult(headers: res, patternProblem: problem)
    }

    static func applyToResponse(_ edits: [CookieEdit], headers: [HeaderField], allowance: RegexAllowance, cache: PatternCache) -> CookieEditResult {
        let pos = headers.indices.filter { bytesEqual(ByteText.asciiLowercased(headers[$0].name), "set-cookie") }
        var cookies = pos.map { Cookie(raw: headers[$0].value, origin: $0) }
        let orig = cookies, problem = applyEdits(edits, to: &cookies, collapse: false, allowance: allowance, cache: cache)
        guard !(cookies.count == orig.count && cookies.indices.allSatisfy { cookies[$0].origin == orig[$0].origin && bytesEqual(cookies[$0].raw, orig[$0].raw) }) else {
            return CookieEditResult(headers: headers, patternProblem: problem)
        }
        let surv = Dictionary(uniqueKeysWithValues: cookies.compactMap { c in c.origin.map { ($0, c) } })
        let res = headers.enumerated().compactMap { i, f -> HeaderField? in !pos.contains(i) ? f : surv[i].map { HeaderField(name: f.name, value: $0.raw) } }
            + cookies.filter { $0.origin == nil }.map { HeaderField(name: "Set-Cookie", value: $0.raw) }
        return CookieEditResult(headers: res, patternProblem: problem)
    }

    private static func applyEdits(_ edits: [CookieEdit], to cookies: inout [Cookie], collapse: Bool, allowance: RegexAllowance, cache: PatternCache) -> RuleOutcomeCode? {
        KVEngine.apply(
            edits.map { ($0.kvOp, $0.matchesNameExactly) }, to: &cookies,
            name: \.name, value: \.value, collapse: collapse, preserveNameOnSet: true,
            make: { Cookie(raw: $0 + "=" + $1, origin: nil) }, setValue: { $0.replacingValue($1) },
            allowance: allowance, cache: cache).problem
    }
}

public struct URLEditAction: Codable, Sendable, Equatable, Hashable {
    public enum Mode: String, Codable, Sendable, CaseIterable { case set, findReplace, regex, append }
    public var mode: Mode
    public var find: String
    public var replacement: String
    public var caseSensitive: Bool
    public var preserveCredentials: Bool
    public init(mode: Mode, find: String = "", replacement: String = "", caseSensitive: Bool = false, preserveCredentials: Bool = false) {
        (self.mode, self.find, self.replacement, self.caseSensitive, self.preserveCredentials) = (mode, find, replacement, caseSensitive, preserveCredentials)
    }
}

enum URLEditFailure: Error, Equatable { case invalidResult, patternTimedOut, patternDisabled, inputTooLarge }

enum URLEditing {
    static func text(of target: HTTPMessageTarget) -> String { target.url }

    static func apply(_ action: URLEditAction, to target: HTTPMessageTarget, allowance: RegexAllowance, cache: PatternCache, limits: RulesLimits = RulesLimits()) -> Result<HTTPMessageTarget, URLEditFailure> {
        let cur = target.url, edited: String
        switch action.mode {
        case .set: edited = action.replacement
        case .append: edited = cur + action.replacement
        case .findReplace: edited = LiteralReplace.apply(cur, find: action.find, replacement: action.replacement, caseSensitive: action.caseSensitive)
        case .regex:
            guard let pat = try? cache.regex(action.find, mode: .find, caseInsensitive: !action.caseSensitive) else { return .failure(.invalidResult) }
            switch pat.replacingMatches(in: cur, template: action.replacement, allowance: allowance, outputLimit: limits.fieldBytes) {
            case .replaced(let t): edited = t
            case .noMatch: return .success(target)
            case .timedOut: return .failure(.patternTimedOut)
            case .disabled: return .failure(.patternDisabled)
            case .inputTooLong: return .failure(.inputTooLarge)
            }
        }
        if bytesEqual(edited, cur) { return .success(target) }
        guard edited.utf8.count <= limits.fieldBytes, let parsed = parse(edited, method: target.method) else { return .failure(.invalidResult) }
        return .success(parsed)
    }

    static func parse(_ text: String, method: String) -> HTTPMessageTarget? {
        let b = Array(text.utf8)
        guard !b.contains(35), let sep = (0..<max(b.count - 2, 0)).first(where: { b[$0] == 58 && b[$0 + 1] == 47 && b[$0 + 2] == 47 }) else { return nil }
        let scheme = ByteText.asciiLowercased(ByteText.string(b[..<sep]))
        guard scheme == "http" || scheme == "https" else { return nil }
        let rest = Array(b[(sep + 3)...]), authEnd = rest.firstIndex { $0 == 47 || $0 == 63 } ?? rest.count
        let auth = Array(rest[..<authEnd])
        var tail = Array(rest[authEnd...])
        if tail.first != 47 { tail.insert(47, at: 0) }
        guard !auth.contains(64) else { return nil }
        var host = auth[...], portBytes: ArraySlice<UInt8>?
        if auth.first == 91 {
            guard let close = auth.firstIndex(of: 93) else { return nil }
            host = auth[...close]
            let after = auth[(close + 1)...]
            if !after.isEmpty {
                guard after.first == 58 else { return nil }
                portBytes = after.dropFirst()
            }
        } else if let colon = auth.lastIndex(of: 58) { (host, portBytes) = (auth[..<colon], auth[(colon + 1)...]) }
        var port = scheme == "https" ? 443 : 80
        if let pb = portBytes {
            guard !pb.isEmpty, pb.count <= 5, pb.allSatisfy({ (48...57).contains($0) }),
                let v = Int(ByteText.string(pb)), (1...65_535).contains(v) else { return nil }
            port = v
        }
        let lowered = ByteText.asciiLowercased(ByteText.string(host)), pq = ByteText.string(tail[...])
        guard HTTPMutationValidator.hostError(lowered) == nil, HTTPMutationValidator.pathError(pq, method: method) == nil else { return nil }
        return HTTPMessageTarget(scheme: scheme, host: lowered, port: port, method: method, pathAndQuery: pq)
    }
}

public struct RewriteStatusAction: Sendable, Equatable, Hashable, Codable {
    public static let maxTextCharacters = 200
    public var status: Int
    public var includeLocalResponses: Bool
    public var reason: String?
    public init(status: Int, includeLocalResponses: Bool = false, reason: String? = nil) {
        (self.status, self.includeLocalResponses, self.reason) = (status, includeLocalResponses, reason.flatMap { $0.isEmpty ? nil : $0 })
    }
    private enum CodingKeys: String, CodingKey { case status, includeLocalResponses, reason }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        (status, includeLocalResponses) = (try c.decode(Int.self, forKey: .status), try c.decode(Bool.self, forKey: .includeLocalResponses))
        reason = try c.decodeIfPresent(String.self, forKey: .reason).flatMap { $0.isEmpty ? nil : $0 }
    }
    public var text: String { reason.flatMap { $0.isEmpty ? nil : "\(status) \($0)" } ?? String(status) }

    public static func parse(_ text: String, includeLocalResponses: Bool = false) -> RewriteStatusAction? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard trimmed.count <= maxTextCharacters else { return nil }
        let b = Array(trimmed.utf8), digits = b.prefix { (48...57).contains($0) }
        guard digits.count == 3, let s = Int(String(decoding: digits, as: UTF8.self)), (200...599).contains(s) else { return nil }
        let rest = b.dropFirst(3)
        if rest.isEmpty { return RewriteStatusAction(status: s, includeLocalResponses: includeLocalResponses) }
        guard rest.first == 32 || rest.first == 9 else { return nil }
        let phrase = String(decoding: rest, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        return HTTPMutationValidator.isValidValue(phrase) ? RewriteStatusAction(status: s, includeLocalResponses: includeLocalResponses, reason: phrase.isEmpty ? nil : phrase) : nil
    }
}

public struct MarkAction: Codable, Sendable, Equatable, Hashable {
    public static let unchangedColor = "", defaultColor = "default"
    public var background: String
    public var foreground: String?
    public var text: String?
    public init(background: String, foreground: String? = nil, text: String? = nil) {
        (self.background, self.foreground, self.text) = (background, foreground, text)
    }
    public static func isNoColorChoice(_ color: String) -> Bool { color == unchangedColor || color == defaultColor }
    public var colorReset: (background: Bool, foreground: Bool)? {
        background == Self.defaultColor ? (true, true) : (background == Self.unchangedColor && foreground == Self.defaultColor ? (false, true) : nil)
    }
    public func flowMark(ruleID: UUID, ruleName: String) -> FlowMark? {
        FlowMark(background: background, foreground: foreground.flatMap { Self.isNoColorChoice($0) ? nil : $0 }, text: text, source: .rule(id: ruleID, name: ruleName))
    }
}

public struct CommentAction: Codable, Sendable, Equatable, Hashable {
    public enum Mode: String, Codable, Sendable, CaseIterable { case set, append, findReplace, clear, regex, addIfMissing }
    public var mode: Mode
    public var text: String
    public var replacement: String
    public var caseSensitive: Bool
    public init(mode: Mode = .append, text: String = "", replacement: String = "", caseSensitive: Bool = true) {
        (self.mode, self.text, self.replacement, self.caseSensitive) = (mode, text, replacement, caseSensitive)
    }
    private enum CodingKeys: String, CodingKey { case mode, text, replacement, caseSensitive }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        (mode, text, replacement) = (try c.decode(Mode.self, forKey: .mode), try c.decode(String.self, forKey: .text), try c.decode(String.self, forKey: .replacement))
        caseSensitive = try c.decodeIfPresent(Bool.self, forKey: .caseSensitive) ?? true
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(mode, forKey: .mode)
        try c.encode(text, forKey: .text)
        try c.encode(replacement, forKey: .replacement)
        if !caseSensitive { try c.encode(caseSensitive, forKey: .caseSensitive) }
    }
    public func applying(to existing: String?) -> String? { applying(to: existing, allowance: RegexAllowance(), cache: .shared) }
    func applying(to existing: String?, allowance: RegexAllowance, cache: PatternCache) -> String? {
        let cur = existing.flatMap { $0.isEmpty ? nil : $0 }
        switch mode {
        case .set: return Flow.limitedComment(text)
        case .append: return Flow.limitedComment(cur.map { $0 + " " + text } ?? text)
        case .addIfMissing: return Flow.limitedComment(cur ?? text)
        case .findReplace: return cur.flatMap { Flow.limitedComment(LiteralReplace.apply($0, find: text, replacement: replacement, caseSensitive: caseSensitive)) }
        case .regex:
            guard let cur else { return nil }
            guard !text.isEmpty, let compiled = try? cache.regex(text, mode: .find, caseInsensitive: !caseSensitive) else { return Flow.limitedComment(cur) }
            if case .replaced(let r) = compiled.replacingMatches(in: cur, template: replacement, allowance: allowance) { return Flow.limitedComment(r) }
            return Flow.limitedComment(cur)
        case .clear: return nil
        }
    }
}

public enum FlowAnnotation: Sendable, Equatable { case mark(FlowMark), resetMark(background: Bool, foreground: Bool), comment(CommentAction), hide }

public struct SimpleAnnotationRule: Sendable, Equatable {
    public var matcher: RuleMatcher
    public var kind: ActionKind
    public var mode: ConditionGroup.Mode
    public init(matcher: RuleMatcher, kind: ActionKind, mode: ConditionGroup.Mode) { (self.matcher, self.kind, self.mode) = (matcher, kind, mode) }
}

public enum OldEditorForm: Sendable, Equatable { case legacy(SimpleRule), annotation(SimpleAnnotationRule) }

extension RuleOutcomeCode {
    public static let requestActionVisibleOnly = RuleOutcomeCode(rawValue: "requestActionVisibleOnly")!
    public static let requestActionSkippedAtResponse = RuleOutcomeCode(rawValue: "requestActionSkippedAtResponse")!
}

public struct RecordedRequestAction: Sendable, Equatable {
    public var ruleID: UUID
    public var actionIndex: Int
    public var kind: ActionKind
    public init(ruleID: UUID, actionIndex: Int, kind: ActionKind) { (self.ruleID, self.actionIndex, self.kind) = (ruleID, actionIndex, kind) }
}

public enum RecordedRequestEditing {
    public static func appliesToRecord(_ kind: ActionKind) -> Bool {
        switch kind {
        case .editHeaders(.request, _), .editCookies(.request, _), .modifyURL, .modifyQuery: true
        default: false
        }
    }
    public static func apply(
        _ actions: [RecordedRequestAction], to head: HTTPMessageHead, allowance: RegexAllowance = RegexAllowance(),
        cache: PatternCache = .shared, limits: RulesLimits = RulesLimits()
    ) -> HTTPMessageHead {
        guard case .request(var target, var headers) = head, !actions.isEmpty else { return head }
        let ctx = EditContext(allowance: allowance, cache: cache, limits: limits)
        for action in actions {
            switch action.kind {
            case .editHeaders(.request, let ops): headers = headers.applying(ops, allowance: allowance, cache: cache).headers
            case .editCookies(.request, let ops): headers = CookieEditing.applyToRequest(ops, headers: headers, allowance: allowance, cache: cache).headers
            case .modifyURL, .modifyQuery:
                if case .moved(let remote)? = try? RuleEvaluator.editedTarget(action.kind, from: target, ctx) { target = remote.target(applyingTo: target) }
            default: continue
            }
        }
        return .request(target, headers: headers)
    }
}
