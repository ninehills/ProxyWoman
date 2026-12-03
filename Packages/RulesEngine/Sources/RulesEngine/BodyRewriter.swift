import FlowStore
import Foundation

public enum BodyFindSyntax: String, Sendable, Equatable, Hashable, Codable, CaseIterable { case text, regex }
public enum BodyReplaceScope: String, Sendable, Equatable, Hashable, Codable, CaseIterable { case all, first }
public enum BodyRewriteOperation: String, Sendable, Equatable, Hashable, Codable, CaseIterable { case findReplace, setValue, clear, streamReplace }

public struct BodyRewriteAction: Sendable, Equatable, Hashable, Codable {
    public static let maxFindBytes = 1024
    public var find: String
    public var replacement: String
    public var syntax: BodyFindSyntax
    public var caseSensitive: Bool
    public var scope: BodyReplaceScope
    public var operation: BodyRewriteOperation
    public var editorLanguage: String?
    public var streamJSONPath: String?

    public init(
        find: String, replacement: String, syntax: BodyFindSyntax = .text, caseSensitive: Bool = true,
        scope: BodyReplaceScope = .all, operation: BodyRewriteOperation = .findReplace,
        editorLanguage: String? = nil, streamJSONPath: String? = nil
    ) {
        (self.find, self.replacement, self.syntax, self.caseSensitive, self.scope, self.operation, self.editorLanguage, self.streamJSONPath) = (
            find, replacement, syntax, caseSensitive, scope, operation, editorLanguage, streamJSONPath)
    }

    private enum CodingKeys: String, CodingKey { case find, replacement, syntax, caseSensitive, scope, operation, editorLanguage, streamJSONPath }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        find = try c.decode(String.self, forKey: .find)
        replacement = try c.decode(String.self, forKey: .replacement)
        syntax = try c.decode(BodyFindSyntax.self, forKey: .syntax)
        caseSensitive = try c.decode(Bool.self, forKey: .caseSensitive)
        scope = try c.decode(BodyReplaceScope.self, forKey: .scope)
        operation = try c.decodeIfPresent(BodyRewriteOperation.self, forKey: .operation) ?? .findReplace
        editorLanguage = try c.decodeIfPresent(String.self, forKey: .editorLanguage)
        streamJSONPath = try c.decodeIfPresent(String.self, forKey: .streamJSONPath)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(find, forKey: .find)
        try c.encode(replacement, forKey: .replacement)
        try c.encode(syntax, forKey: .syntax)
        try c.encode(caseSensitive, forKey: .caseSensitive)
        try c.encode(scope, forKey: .scope)
        if operation != .findReplace { try c.encode(operation, forKey: .operation) }
        try c.encodeIfPresent(editorLanguage, forKey: .editorLanguage)
        if operation == .streamReplace { try c.encodeIfPresent(streamJSONPath, forKey: .streamJSONPath) }
    }

    public var usesPattern: Bool { operation == .findReplace || operation == .streamReplace }
    public var allowsStreaming: Bool { operation == .streamReplace }
    public var effectiveSyntax: BodyFindSyntax { operation == .streamReplace ? .regex : syntax }
    var wholeText: String? { operation == .setValue ? replacement : (operation == .clear ? "" : nil) }
}

public struct BodyRewriteStep: Sendable, Equatable {
    public var ruleID: UUID
    public var actionIndex: Int?
    public var action: BodyRewriteAction
    public init(ruleID: UUID, actionIndex: Int? = nil, action: BodyRewriteAction) { (self.ruleID, self.actionIndex, self.action) = (ruleID, actionIndex, action) }
}

extension RuleOutcomeCode {
    public static let bodyNoMatch = RuleOutcomeCode(rawValue: "bodyNoMatch")!
    public static let bodySkippedTooLarge = RuleOutcomeCode(rawValue: "bodySkippedTooLarge")!
    public static let bodySkippedNotText = RuleOutcomeCode(rawValue: "bodySkippedNotText")!
    public static let bodySkippedUndecodable = RuleOutcomeCode(rawValue: "bodySkippedUndecodable")!
    public static let bodySkippedBreakpoint = RuleOutcomeCode(rawValue: "bodySkippedBreakpoint")!
    public static let bodySkippedLocalRoute = RuleOutcomeCode(rawValue: "bodySkippedLocalRoute")!
    public static let bodySkippedNoBody = RuleOutcomeCode(rawValue: "bodySkippedNoBody")!
    public static let bodySkippedUnavailable = RuleOutcomeCode(rawValue: "bodySkippedUnavailable")!
    public static let bodySkippedBusy = RuleOutcomeCode(rawValue: "bodySkippedBusy")!
    public static let bodySkippedAborted = RuleOutcomeCode(rawValue: "bodySkippedAborted")!
    public static let statusSkippedLocal = RuleOutcomeCode(rawValue: "statusSkippedLocal")!
}

public enum BodyRewriteResult: Sendable, Equatable { case rewritten(Data, [RuleOutcome]), unchanged([RuleOutcome]) }

public enum BodyRewriter {
    enum StepOutcome: Equatable { case replaced(String), noMatch, timedOut, disabled, inputTooLong }

    static func applyStep(_ action: BodyRewriteAction, to text: String, contentType: String?, maxBytes: Int, cache: PatternCache, countsStrikes: Bool = true) -> StepOutcome {
        if let whole = action.wholeText { return whole.utf8.count <= maxBytes ? .replaced(whole) : .inputTooLong }
        if action.operation == .streamReplace { return StreamJSONRewriter.apply(action, to: text, contentType: contentType, maxOutputBytes: maxBytes, cache: cache, countsStrikes: countsStrikes) }
        guard let pattern = try? cache.bodyPattern(action) else { return .disabled }
        switch pattern.replace(in: text, with: action.replacement, scope: action.scope, maxOutputUnits: maxBytes, countsStrikes: countsStrikes) {
        case .replaced(let r, _): return .replaced(r)
        case .noMatch: return .noMatch
        case .timedOut: return .timedOut
        case .disabled: return .disabled
        case .inputTooLong: return .inputTooLong
        }
    }

    public static func apply(steps: [BodyRewriteStep], to body: Data, contentType: String?, contentEncoding: String?, limits: RulesLimits, cache: PatternCache) async throws -> BodyRewriteResult {
        guard !steps.isEmpty else { return .unchanged([]) }
        try Task.checkCancellation()
        func skipped(_ code: RuleOutcomeCode) -> BodyRewriteResult { .unchanged(steps.map { RuleOutcome(ruleID: $0.ruleID, code: code, actionIndex: $0.actionIndex) }) }
        guard !body.isEmpty else { return skipped(.bodySkippedNoBody) }
        let eligible = steps.map { BodyTextCodec.isTextLike(contentType: contentType, allowStreaming: $0.action.allowsStreaming) }
        guard eligible.contains(true) else { return skipped(.bodySkippedNotText) }
        func skippedEligible(_ code: RuleOutcomeCode) -> BodyRewriteResult {
            .unchanged(zip(steps, eligible).map { RuleOutcome(ruleID: $0.ruleID, code: $1 ? code : .bodySkippedNotText, actionIndex: $0.actionIndex) })
        }
        guard body.count <= limits.rewriteBodyBytes else { return skippedEligible(.bodySkippedTooLarge) }
        let decoded: Data
        do { decoded = try BodyContentCodec.decode(body, contentEncoding: contentEncoding, maxOutputBytes: limits.rewriteBodyBytes) }
        catch BodyContentCodec.Failure.tooLarge { return skippedEligible(.bodySkippedTooLarge) }
        catch { return skippedEligible(.bodySkippedUndecodable) }
        guard let declared = BodyTextCodec.encoding(contentType: contentType) else { return skippedEligible(.bodySkippedUndecodable) }
        let encoding = BodyTextCodec.resolvedEncoding(declared, for: decoded)
        guard let original = try? BodyTextCodec.decode(decoded, as: encoding) else { return skippedEligible(.bodySkippedUndecodable) }

        var text = original, outcomes: [RuleOutcome] = []
        for (step, ok) in zip(steps, eligible) {
            try Task.checkCancellation()
            guard ok else {
                outcomes.append(RuleOutcome(ruleID: step.ruleID, code: .bodySkippedNotText, actionIndex: step.actionIndex))
                continue
            }
            let code: RuleOutcomeCode
            switch applyStep(step.action, to: text, contentType: contentType, maxBytes: limits.rewriteBodyBytes, cache: cache) {
            case .replaced(let r): (text, code) = (r, .applied)
            case .noMatch: code = .bodyNoMatch
            case .timedOut: code = .patternTimedOut
            case .disabled: code = .patternDisabled
            case .inputTooLong: return skippedEligible(.bodySkippedTooLarge)
            }
            try Task.checkCancellation()
            outcomes.append(RuleOutcome(ruleID: step.ruleID, code: code, actionIndex: step.actionIndex))
        }
        guard !text.utf16.elementsEqual(original.utf16) else { return .unchanged(outcomes) }
        guard let encoded = try? BodyTextCodec.encode(text, as: encoding) else { return skippedEligible(.bodySkippedUndecodable) }
        guard encoded.count <= limits.rewriteBodyBytes else { return skippedEligible(.bodySkippedTooLarge) }
        return encoded == decoded ? .unchanged(outcomes) : .rewritten(encoded, outcomes)
    }
}

public struct StreamJSONPath: Sendable, Equatable, Hashable {
    public enum Segment: Sendable, Equatable, Hashable { case key(String), index(Int), wildcard }
    public static let maxBytes = BodyRewriteAction.maxFindBytes, maxSegments = 32
    public let segments: [Segment]
    public init(segments: [Segment]) { self.segments = segments }

    public static func parse(_ raw: String) -> StreamJSONPath? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxBytes else { return nil }
        let s = Array(trimmed.unicodeScalars)
        var i = 0, segments: [Segment] = []
        func consumeDot() -> Bool {
            i += 1
            return i < s.count && s[i] != "." && s[i] != "["
        }
        if s[i] == "$" {
            i += 1
            guard i < s.count, (s[i] == "." ? consumeDot() : s[i] == "[") else { return nil }
        }
        while i < s.count {
            if s[i] == "[" {
                i += 1
                let start = i
                while i < s.count, s[i] != "]" { i += 1 }
                guard i < s.count else { return nil }
                let inside = String(String.UnicodeScalarView(s[start..<i]))
                i += 1
                if inside.isEmpty || inside == "*" { segments.append(.wildcard) }
                else if inside.unicodeScalars.allSatisfy({ $0 >= "0" && $0 <= "9" }), let idx = Int(inside) { segments.append(.index(idx)) }
                else { return nil }
                if i < s.count, !(s[i] == "." ? consumeDot() : s[i] == "[") { return nil }
            } else {
                let start = i
                while i < s.count, s[i] != ".", s[i] != "[" {
                    if s[i] == "]" || s[i].value < 0x20 || CharacterSet.whitespacesAndNewlines.contains(s[i]) { return nil }
                    i += 1
                }
                guard i > start else { return nil }
                segments.append(.key(String(String.UnicodeScalarView(s[start..<i]))))
                if i < s.count, s[i] == ".", !consumeDot() { return nil }
            }
            if segments.count > maxSegments { return nil }
        }
        return segments.isEmpty ? nil : StreamJSONPath(segments: segments)
    }
}

private enum StreamJSONRewriter {
    static func apply(_ action: BodyRewriteAction, to text: String, contentType: String?, maxOutputBytes: Int, cache: PatternCache, countsStrikes: Bool) -> BodyRewriter.StepOutcome {
        guard let rawPath = action.streamJSONPath, let path = StreamJSONPath.parse(rawPath), let pattern = try? cache.bodyPattern(action) else { return .disabled }
        let doc = StreamDocument.parse(text, format: detectFormat(contentType: contentType, text: text), path: path)
        guard !doc.slots.isEmpty else { return .noMatch }
        let fullText = doc.slots.map(\.decoded).joined(), matches: [BodySearchPattern.TextMatch]
        switch pattern.matches(in: fullText, with: action.replacement, scope: action.scope, maxOutputUnits: maxOutputBytes, countsStrikes: countsStrikes) {
        case .matched(let found): matches = found
        case .noMatch: return .noMatch
        case .timedOut: return .timedOut
        case .disabled: return .disabled
        case .inputTooLong: return .inputTooLong
        }
        return doc.render(updatedTexts: distribute(matches: matches, across: doc.slots, fullText: fullText), maxOutputBytes: maxOutputBytes).map(BodyRewriter.StepOutcome.replaced) ?? .inputTooLong
    }

    private static func detectFormat(contentType: String?, text: String) -> StreamDocument.Format {
        let type = BodyTextCodec.mediaType(contentType) ?? ""
        if type == "text/event-stream" { return .sse }
        if BodyTextCodec.textStreamingTypes.contains(type) { return .ndjson }
        if type == "application/json" || (type.hasPrefix("application/") && type.hasSuffix("+json")) { return .singleJSON }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            return trimmed.contains("\n") && (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) == nil ? .ndjson : .singleJSON
        }
        return text.contains("data:") ? .sse : .ndjson
    }

    private static func distribute(matches: [BodySearchPattern.TextMatch], across slots: [StreamDocument.Slot], fullText: String) -> [String] {
        let source = Array(fullText.utf16), count = slots.count
        var spans: [(start: Int, end: Int)] = [], offset = 0
        for slot in slots {
            let len = slot.decoded.utf16.count
            spans.append((offset, offset + len))
            offset += len
        }
        var owners = [Int](repeating: count - 1, count: matches.count), hint = 0
        for (mi, m) in matches.enumerated() where m.location < source.count {
            while hint < count, spans[hint].end <= m.location { hint += 1 }
            owners[mi] = min(hint, count - 1)
        }
        var result: [String] = [], firstActive = 0
        for si in 0..<count {
            let span = spans[si]
            while firstActive < matches.count, owners[firstActive] < si && matches[firstActive].location + matches[firstActive].length <= span.start { firstActive += 1 }
            var cursor = span.start, out: [UInt16] = [], touched = false
            for mi in firstActive..<matches.count {
                let m = matches[mi], mStart = m.location, mEnd = mStart + m.length, owner = owners[mi]
                if owner > si && mStart >= span.end { break }
                if owner == si {
                    touched = true
                    if mStart > cursor { out.append(contentsOf: source[cursor..<mStart]) }
                    out.append(contentsOf: m.replacement.utf16)
                    cursor = max(cursor, min(span.end, mEnd))
                } else if mStart < span.start && mEnd > span.start {
                    (touched, cursor) = (true, max(cursor, min(span.end, mEnd)))
                }
            }
            if touched {
                if cursor < span.end { out.append(contentsOf: source[cursor..<span.end]) }
                result.append(String(decoding: out, as: UTF16.self))
            } else { result.append(slots[si].decoded) }
        }
        return result
    }
}

private struct StreamDocument {
    enum Format { case sse, ndjson, singleJSON }
    enum FragmentKind { case wholeDocument, singleLine(Int, String), multiDataEvent([Int], String) }
    typealias Slot = (fragmentIndex: Int, byteRange: Range<Int>, decoded: String)
    typealias Fragment = (kind: FragmentKind, jsonBytes: [UInt8], slotIndices: [Int])

    var lines: [(content: String, newline: String)]
    var wholeText: String
    var fragments: [Fragment]
    var slots: [Slot]

    static func parse(_ text: String, format: Format, path: StreamJSONPath) -> StreamDocument {
        var fragments: [Fragment] = [], slots: [Slot] = []
        func add(_ kind: FragmentKind, _ bytes: [UInt8]) {
            guard let located = JSONPathScanner.locate(in: bytes, path: path), !located.isEmpty else { return }
            let fi = fragments.count, start = slots.count
            for item in located { slots.append((fi, item.range, item.decoded)) }
            fragments.append((kind, bytes, Array(start..<slots.count)))
        }
        if format == .singleJSON {
            add(.wholeDocument, Array(text.utf8))
            return StreamDocument(lines: [], wholeText: text, fragments: fragments, slots: slots)
        }
        let lines = splitLines(text)
        if format == .ndjson {
            for (idx, line) in lines.enumerated() where !line.content.trimmingCharacters(in: .whitespaces).isEmpty {
                add(.singleLine(idx, ""), Array(line.content.utf8))
            }
        } else {
            var eventStart = 0
            func processEvent(_ range: Range<Int>) {
                let dataLines = range.compactMap { idx -> (Int, String, String)? in
                    let c = lines[idx].content
                    guard c.hasPrefix("data:") else { return nil }
                    let after = c.index(c.startIndex, offsetBy: 5)
                    return after < c.endIndex && c[after] == " " ? (idx, "data: ", String(c[c.index(after: after)...])) : (idx, "data:", String(c[after...]))
                }
                guard let first = dataLines.first else { return }
                if dataLines.count == 1 { add(.singleLine(first.0, first.1), Array(first.2.utf8)) }
                else { add(.multiDataEvent(dataLines.map(\.0), lines[first.0].newline.isEmpty ? "\n" : lines[first.0].newline), Array(dataLines.map(\.2).joined(separator: "\n").utf8)) }
            }
            for idx in 0..<lines.count where lines[idx].content.isEmpty {
                if idx > eventStart { processEvent(eventStart..<idx) }
                eventStart = idx + 1
            }
            if eventStart < lines.count { processEvent(eventStart..<lines.count) }
        }
        return StreamDocument(lines: lines, wholeText: text, fragments: fragments, slots: slots)
    }

    func render(updatedTexts: [String], maxOutputBytes: Int) -> String? {
        if fragments.count == 1, case .wholeDocument = fragments[0].kind {
            guard let patched = splice(fragments[0], updatedTexts, maxBytes: maxOutputBytes) else { return nil }
            return patched ?? wholeText
        }
        var outputLines = lines.map { $0.content + $0.newline }, totalBytes = outputLines.reduce(0) { $0 + $1.utf8.count }
        for f in fragments {
            guard let maybePatched = splice(f, updatedTexts, maxBytes: maxOutputBytes) else { return nil }
            guard let patched = maybePatched else { continue }
            switch f.kind {
            case .wholeDocument: break
            case .singleLine(let idx, let prefix):
                let rep = prefix + patched + lines[idx].newline
                totalBytes += rep.utf8.count - outputLines[idx].utf8.count
                guard totalBytes <= maxOutputBytes else { return nil }
                outputLines[idx] = rep
            case .multiDataEvent(let indices, let ending):
                let rebuilt = patched.split(separator: "\n", omittingEmptySubsequences: false).map { "data: \($0)\(ending)" }.joined()
                totalBytes += rebuilt.utf8.count - indices.reduce(0) { $0 + outputLines[$1].utf8.count }
                guard totalBytes <= maxOutputBytes else { return nil }
                outputLines[indices[0]] = rebuilt
                for extra in indices.dropFirst() { outputLines[extra] = "" }
            }
        }
        return outputLines.joined()
    }

    private func splice(_ f: Fragment, _ updatedTexts: [String], maxBytes: Int) -> String?? {
        var edits: [(Range<Int>, [UInt8])] = [], delta = 0
        for idx in f.slotIndices where updatedTexts[idx] != slots[idx].decoded {
            let encoded = encodeJSONString(updatedTexts[idx])
            delta += encoded.count - slots[idx].byteRange.count
            edits.append((slots[idx].byteRange, encoded))
        }
        guard !edits.isEmpty else { return .some(nil) }
        guard f.jsonBytes.count + delta <= maxBytes else { return nil }
        var bytes = f.jsonBytes
        for (range, rep) in edits.reversed() { bytes.replaceSubrange(range, with: rep) }
        return .some(String(decoding: bytes, as: UTF8.self))
    }

    private static func splitLines(_ text: String) -> [(content: String, newline: String)] {
        var out: [(String, String)] = [], start = text.startIndex, i = start
        while i < text.endIndex {
            let next = text.index(after: i)
            if text[i] == "\r\n" || text[i] == "\n" || text[i] == "\r" {
                out.append((String(text[start..<i]), String(text[i..<next])))
                start = next
            }
            i = next
        }
        if start < text.endIndex { out.append((String(text[start..<text.endIndex]), "")) }
        return out
    }
}

private struct JSONPathScanner {
    private static let maxDepth = 128
    private let bytes: [UInt8]
    private var pos = 0

    static func locate(in bytes: [UInt8], path: StreamJSONPath) -> [(range: Range<Int>, decoded: String)]? {
        var s = JSONPathScanner(bytes: bytes), out: [(Range<Int>, String)] = []
        s.skipWS()
        guard s.pos < bytes.count, s.walk(segments: path.segments, index: 0, depth: 0, out: &out) else { return nil }
        s.skipWS()
        return s.pos == bytes.count ? out : nil
    }

    private mutating func walk(segments: [StreamJSONPath.Segment]?, index: Int, depth: Int, out: inout [(Range<Int>, String)]) -> Bool {
        guard depth <= Self.maxDepth else { return false }
        skipWS()
        guard pos < bytes.count else { return false }
        if let segments, index == segments.count {
            if bytes[pos] == 0x22 {
                guard let range = scanString(), let decoded = Self.decodeString(bytes[range]) else { return false }
                out.append((range, decoded))
                return true
            }
            return walk(segments: nil, index: 0, depth: depth, out: &out)
        }
        switch bytes[pos] {
        case 0x22: return scanString() != nil
        case 0x7B, 0x5B:
            let isObj = bytes[pos] == 0x7B, close: UInt8 = isObj ? 0x7D : 0x5D
            pos += 1
            skipWS()
            if pos < bytes.count, bytes[pos] == close {
                pos += 1
                return true
            }
            var elem = 0
            while true {
                let matched: Bool
                if isObj {
                    skipWS()
                    guard let kr = scanString() else { return false }
                    if case .key(let wanted) = segments?[index] {
                        guard let k = Self.decodeString(bytes[kr]) else { return false }
                        matched = k == wanted
                    } else { matched = false }
                    skipWS()
                    guard pos < bytes.count, bytes[pos] == 0x3A else { return false }
                    pos += 1
                } else {
                    switch segments?[index] {
                    case .wildcard: matched = true
                    case .index(let w): matched = elem == w
                    default: matched = false
                    }
                    elem += 1
                }
                guard walk(segments: matched ? segments : nil, index: index + 1, depth: depth + 1, out: &out) else { return false }
                skipWS()
                guard pos < bytes.count else { return false }
                if bytes[pos] == 0x2C { pos += 1 }
                else if bytes[pos] == close {
                    pos += 1
                    return true
                } else { return false }
            }
        case 0x74: return consume([0x74, 0x72, 0x75, 0x65])
        case 0x66: return consume([0x66, 0x61, 0x6C, 0x73, 0x65])
        case 0x6E: return consume([0x6E, 0x75, 0x6C, 0x6C])
        case 0x2D, 0x30...0x39: return skipNumber()
        default: return false
        }
    }

    private mutating func scanString() -> Range<Int>? {
        guard pos < bytes.count, bytes[pos] == 0x22 else { return nil }
        let start = pos
        pos += 1
        while pos < bytes.count {
            let b = bytes[pos]
            if b == 0x22 {
                pos += 1
                return start..<pos
            }
            if b == 0x5C {
                pos += 1
                guard pos < bytes.count else { return nil }
                let esc = bytes[pos]
                if esc == 0x75 {
                    guard pos + 4 < bytes.count else { return nil }
                    for k in 1...4 where !((0x30...0x39).contains(bytes[pos + k]) || (0x41...0x46).contains(bytes[pos + k]) || (0x61...0x66).contains(bytes[pos + k])) { return nil }
                    pos += 5
                } else if [0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74].contains(esc) { pos += 1 }
                else { return nil }
            } else if b < 0x20 { return nil }
            else { pos += 1 }
        }
        return nil
    }

    private mutating func skipNumber() -> Bool {
        if pos < bytes.count, bytes[pos] == 0x2D { pos += 1 }
        guard pos < bytes.count else { return false }
        if bytes[pos] == 0x30 { pos += 1 }
        else if (0x31...0x39).contains(bytes[pos]) { while pos < bytes.count, (0x30...0x39).contains(bytes[pos]) { pos += 1 } }
        else { return false }
        if pos < bytes.count, bytes[pos] == 0x2E {
            pos += 1
            guard pos < bytes.count, (0x30...0x39).contains(bytes[pos]) else { return false }
            while pos < bytes.count, (0x30...0x39).contains(bytes[pos]) { pos += 1 }
        }
        if pos < bytes.count, bytes[pos] == 0x65 || bytes[pos] == 0x45 {
            pos += 1
            if pos < bytes.count, bytes[pos] == 0x2B || bytes[pos] == 0x2D { pos += 1 }
            guard pos < bytes.count, (0x30...0x39).contains(bytes[pos]) else { return false }
            while pos < bytes.count, (0x30...0x39).contains(bytes[pos]) { pos += 1 }
        }
        return true
    }

    private mutating func consume(_ expected: [UInt8]) -> Bool {
        guard pos + expected.count <= bytes.count, bytes[pos..<(pos + expected.count)].elementsEqual(expected) else { return false }
        pos += expected.count
        return true
    }

    private mutating func skipWS() { while pos < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[pos]) { pos += 1 } }

    private static func decodeString(_ slice: ArraySlice<UInt8>) -> String? {
        guard slice.count >= 2 else { return nil }
        let inner = slice[slice.index(after: slice.startIndex)..<slice.index(before: slice.endIndex)]
        return inner.contains(0x5C) ? (try? JSONDecoder().decode(String.self, from: Data(slice))) : String(bytes: inner, encoding: .utf8)
    }
}

private func encodeJSONString(_ text: String) -> [UInt8] {
    let hex: [UInt8] = Array("0123456789abcdef".utf8)
    let esc: [UInt8: UInt8] = [0x22: 0x22, 0x5C: 0x5C, 0x08: 0x62, 0x0C: 0x66, 0x0A: 0x6E, 0x0D: 0x72, 0x09: 0x74]
    var out: [UInt8] = [0x22]
    out.reserveCapacity(text.utf8.count + 2)
    for b in text.utf8 {
        if let mapped = esc[b] { out.append(contentsOf: [0x5C, mapped]) }
        else if b < 0x20 { out.append(contentsOf: [0x5C, 0x75, 0x30, 0x30, hex[Int(b >> 4)], hex[Int(b & 0x0F)]]) }
        else { out.append(b) }
    }
    out.append(0x22)
    return out
}
