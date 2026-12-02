import Foundation

/// A dot-and-bracket path into each JSON frame of a streaming response, locating the string fields
/// whose text should be concatenated across frames, rewritten by regex, and written back in place.
///
/// Supported syntax:
/// - Property names separated by `.` (`response.candidates[].content.parts[].text`, `delta.text`)
/// - Array wildcards `[]` or `[*]` (every element of the array)
/// - Array indices `[0]`, `[1]`, ... (non-negative integer index)
/// - Optional leading `$` (`$.choices[].delta.content`, `$[0].text`)
public struct StreamJSONPath: Sendable, Equatable, Hashable {
    public enum Segment: Sendable, Equatable, Hashable {
        case key(String)
        case index(Int)
        case wildcard
    }

    public static let maxBytes = BodyRewriteAction.maxFindBytes
    public static let maxSegments = 32

    public let segments: [Segment]

    public init(segments: [Segment]) {
        self.segments = segments
    }

    /// Parses a user-supplied JSON field path, returning `nil` when empty, over the size/depth caps,
    /// or syntactically invalid.
    public static func parse(_ raw: String) -> StreamJSONPath? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxBytes else { return nil }
        let scalars = Array(trimmed.unicodeScalars)
        var i = 0
        var segments: [Segment] = []

        if scalars[i] == "$" {
            i += 1
            guard i < scalars.count else { return nil }
            if scalars[i] == "." {
                i += 1
                guard i < scalars.count, scalars[i] != ".", scalars[i] != "[" else { return nil }
            } else if scalars[i] != "[" {
                return nil
            }
        }

        while i < scalars.count {
            if scalars[i] == "[" {
                i += 1
                let start = i
                while i < scalars.count, scalars[i] != "]" { i += 1 }
                guard i < scalars.count else { return nil }
                let inside = String(String.UnicodeScalarView(scalars[start..<i]))
                i += 1  // consume ']'
                if inside.isEmpty || inside == "*" {
                    segments.append(.wildcard)
                } else if inside.unicodeScalars.allSatisfy({ $0 >= "0" && $0 <= "9" }), let idx = Int(inside) {
                    segments.append(.index(idx))
                } else {
                    return nil
                }
                if i < scalars.count {
                    if scalars[i] == "." {
                        i += 1
                        guard i < scalars.count, scalars[i] != ".", scalars[i] != "[" else { return nil }
                    } else if scalars[i] != "[" {
                        return nil
                    }
                }
            } else {
                let start = i
                while i < scalars.count, scalars[i] != ".", scalars[i] != "[" {
                    let s = scalars[i]
                    if s == "]" || s.value < 0x20 || CharacterSet.whitespacesAndNewlines.contains(s) {
                        return nil
                    }
                    i += 1
                }
                guard i > start else { return nil }
                segments.append(.key(String(String.UnicodeScalarView(scalars[start..<i]))))
                if i < scalars.count, scalars[i] == "." {
                    i += 1
                    guard i < scalars.count, scalars[i] != ".", scalars[i] != "[" else { return nil }
                }
            }
            if segments.count > maxSegments { return nil }
        }

        guard !segments.isEmpty else { return nil }
        return StreamJSONPath(segments: segments)
    }
}

/// Reassembles text fragments extracted from a JSON field across SSE / NDJSON / JSON stream frames,
/// runs regex replacement on the concatenated text, and splices only the modified JSON string
/// literals back into their original frames while leaving every other byte untouched.
enum StreamJSONRewriter {
    enum Outcome: Sendable, Equatable {
        case replaced(String)
        case noMatch
        case timedOut
        case disabled
        case inputTooLong
    }

    /// Runs a `.streamReplace` action on decoded body `text`. Returns `.disabled` if the action's
    /// JSON path or regex is invalid/disabled.
    static func apply(
        _ action: BodyRewriteAction, to text: String, contentType: String?,
        maxOutputBytes: Int, cache: PatternCache, countsStrikes: Bool = true
    ) -> Outcome {
        guard let rawPath = action.streamJSONPath, let path = StreamJSONPath.parse(rawPath) else {
            return .disabled
        }
        let pattern: BodySearchPattern
        do {
            pattern = try cache.bodyPattern(action)
        } catch {
            return .disabled
        }

        let format = StreamFormat.detect(contentType: contentType, text: text)
        let document = StreamDocument.parse(text, format: format, path: path)
        guard !document.slots.isEmpty else { return .noMatch }

        let fullText = document.slots.map(\.decoded).joined()
        let matchResult = pattern.matches(
            in: fullText, with: action.replacement, scope: action.scope,
            maxOutputUnits: maxOutputBytes, countsStrikes: countsStrikes)
        let matches: [BodySearchPattern.TextMatch]
        switch matchResult {
        case .matched(let found): matches = found
        case .noMatch: return .noMatch
        case .timedOut: return .timedOut
        case .disabled: return .disabled
        case .inputTooLong: return .inputTooLong
        }

        let updatedTexts = Self.distribute(matches: matches, across: document.slots, fullText: fullText)
        guard let rendered = document.render(updatedTexts: updatedTexts, maxOutputBytes: maxOutputBytes) else {
            return .inputTooLong
        }
        return .replaced(rendered)
    }

    /// Maps non-overlapping regex matches on the concatenated `fullText` back to each slot's span:
    /// unmatched characters stay in their original slot, matched characters are removed from every
    /// slot they spanned, and each replacement is inserted into the slot owning the match's start.
    private static func distribute(
        matches: [BodySearchPattern.TextMatch], across slots: [StreamDocument.Slot], fullText: String
    ) -> [String] {
        let source = Array(fullText.utf16)
        let totalLength = source.count
        let slotCount = slots.count
        var spans: [(start: Int, end: Int)] = []
        spans.reserveCapacity(slotCount)
        var offset = 0
        for slot in slots {
            let len = slot.decoded.utf16.count
            spans.append((offset, offset + len))
            offset += len
        }

        // Assign each match to the slot owning its start offset (first slot containing `location`,
        // or the last slot for a zero-length match at the very end of `fullText`).
        var owners = [Int](repeating: slotCount - 1, count: matches.count)
        var slotHint = 0
        for (mi, match) in matches.enumerated() {
            if match.location < totalLength {
                while slotHint < slotCount, spans[slotHint].end <= match.location { slotHint += 1 }
                owners[mi] = min(slotHint, slotCount - 1)
            } else {
                owners[mi] = slotCount - 1
            }
        }

        var result = [String]()
        result.reserveCapacity(slotCount)
        var firstActive = 0
        for si in 0..<slotCount {
            let span = spans[si]
            while firstActive < matches.count {
                let m = matches[firstActive]
                let mEnd = m.location + m.length
                // Keep matches that still overlap `span` or are owned by `si` or a later slot.
                if owners[firstActive] < si && mEnd <= span.start {
                    firstActive += 1
                } else {
                    break
                }
            }

            var cursor = span.start
            var out: [UInt16] = []
            var touched = false
            var mi = firstActive
            while mi < matches.count {
                let m = matches[mi]
                let mStart = m.location
                let mEnd = m.location + m.length
                let owner = owners[mi]
                if owner > si && mStart >= span.end { break }
                if owner == si {
                    touched = true
                    if mStart > cursor { out.append(contentsOf: source[cursor..<mStart]) }
                    out.append(contentsOf: m.replacement.utf16)
                    cursor = max(cursor, min(span.end, mEnd))
                } else if mStart < span.start && mEnd > span.start {
                    touched = true
                    cursor = max(cursor, min(span.end, mEnd))
                }
                mi += 1
            }
            if touched {
                if cursor < span.end { out.append(contentsOf: source[cursor..<span.end]) }
                result.append(String(decoding: out, as: UTF16.self))
            } else {
                result.append(slots[si].decoded)
            }
        }
        return result
    }
}

// MARK: - Stream framing & surgical writeback

private enum StreamFormat {
    case sse
    case ndjson
    case singleJSON

    static func detect(contentType: String?, text: String) -> StreamFormat {
        let type = contentType?.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        if type == "text/event-stream" { return .sse }
        if type == "application/x-ndjson" || type == "application/stream+json"
            || type == "application/ndjson" || type == "application/jsonl"
        {
            return .ndjson
        }
        if type == "application/json" || (type.hasPrefix("application/") && type.hasSuffix("+json")) {
            return .singleJSON
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            return trimmed.contains("\n") && !isCompleteJSON(trimmed) ? .ndjson : .singleJSON
        }
        if text.contains("data:") { return .sse }
        return .ndjson
    }

    private static func isCompleteJSON(_ text: String) -> Bool {
        var scanner = JSONPathScanner(bytes: Array(text.utf8))
        return scanner.validateSingleValue()
    }
}

private struct StreamDocument {
    struct Line {
        var content: String
        var newline: String
    }

    struct Slot {
        var fragmentIndex: Int
        /// Byte range of the JSON string literal (including surrounding quotes) inside `fragment.jsonBytes`.
        var byteRange: Range<Int>
        var decoded: String
    }

    enum FragmentKind {
        /// Single JSON document (the whole body).
        case wholeDocument
        /// One line in NDJSON.
        case singleLine(lineIndex: Int, prefix: String)
        /// Multiple `data:` lines belonging to one SSE event.
        case multiDataEvent(lineIndices: [Int], lineEnding: String)
    }

    struct Fragment {
        var kind: FragmentKind
        var jsonBytes: [UInt8]
        var slotIndices: [Int]
    }

    var lines: [Line]
    var wholeText: String
    var fragments: [Fragment]
    var slots: [Slot]

    static func parse(_ text: String, format: StreamFormat, path: StreamJSONPath) -> StreamDocument {
        switch format {
        case .singleJSON:
            let bytes = Array(text.utf8)
            guard let located = JSONPathScanner.locate(in: bytes, path: path), !located.isEmpty else {
                return StreamDocument(lines: [], wholeText: text, fragments: [], slots: [])
            }
            var slots: [Slot] = []
            slots.reserveCapacity(located.count)
            for item in located {
                slots.append(Slot(fragmentIndex: 0, byteRange: item.range, decoded: item.decoded))
            }
            let fragment = Fragment(kind: .wholeDocument, jsonBytes: bytes, slotIndices: Array(0..<slots.count))
            return StreamDocument(lines: [], wholeText: text, fragments: [fragment], slots: slots)

        case .ndjson:
            let lines = splitLines(text)
            var fragments: [Fragment] = []
            var slots: [Slot] = []
            for (index, line) in lines.enumerated() where !line.content.trimmingCharacters(in: .whitespaces).isEmpty {
                let bytes = Array(line.content.utf8)
                guard let located = JSONPathScanner.locate(in: bytes, path: path), !located.isEmpty else { continue }
                let fi = fragments.count
                let start = slots.count
                for item in located {
                    slots.append(Slot(fragmentIndex: fi, byteRange: item.range, decoded: item.decoded))
                }
                fragments.append(
                    Fragment(kind: .singleLine(lineIndex: index, prefix: ""), jsonBytes: bytes, slotIndices: Array(start..<slots.count)))
            }
            return StreamDocument(lines: lines, wholeText: text, fragments: fragments, slots: slots)

        case .sse:
            let lines = splitLines(text)
            var fragments: [Fragment] = []
            var slots: [Slot] = []
            var eventStart = 0

            func processEvent(_ range: Range<Int>) {
                var dataLines: [(index: Int, prefix: String, payload: String)] = []
                for idx in range {
                    let content = lines[idx].content
                    guard content.hasPrefix("data:") else { continue }
                    let afterColon = content.index(content.startIndex, offsetBy: 5)
                    if afterColon < content.endIndex, content[afterColon] == " " {
                        let start = content.index(after: afterColon)
                        dataLines.append((idx, "data: ", String(content[start...])))
                    } else {
                        dataLines.append((idx, "data:", String(content[afterColon...])))
                    }
                }
                guard !dataLines.isEmpty else { return }
                if dataLines.count == 1 {
                    let item = dataLines[0]
                    let bytes = Array(item.payload.utf8)
                    guard let located = JSONPathScanner.locate(in: bytes, path: path), !located.isEmpty else { return }
                    let fi = fragments.count
                    let start = slots.count
                    for found in located {
                        slots.append(Slot(fragmentIndex: fi, byteRange: found.range, decoded: found.decoded))
                    }
                    fragments.append(
                        Fragment(
                            kind: .singleLine(lineIndex: item.index, prefix: item.prefix),
                            jsonBytes: bytes, slotIndices: Array(start..<slots.count)))
                } else {
                    let joined = dataLines.map(\.payload).joined(separator: "\n")
                    let bytes = Array(joined.utf8)
                    guard let located = JSONPathScanner.locate(in: bytes, path: path), !located.isEmpty else { return }
                    let fi = fragments.count
                    let start = slots.count
                    for found in located {
                        slots.append(Slot(fragmentIndex: fi, byteRange: found.range, decoded: found.decoded))
                    }
                    let ending = lines[dataLines[0].index].newline.isEmpty ? "\n" : lines[dataLines[0].index].newline
                    fragments.append(
                        Fragment(
                            kind: .multiDataEvent(lineIndices: dataLines.map(\.index), lineEnding: ending),
                            jsonBytes: bytes, slotIndices: Array(start..<slots.count)))
                }
            }

            for idx in 0..<lines.count where lines[idx].content.isEmpty {
                if idx > eventStart { processEvent(eventStart..<idx) }
                eventStart = idx + 1
            }
            if eventStart < lines.count { processEvent(eventStart..<lines.count) }
            return StreamDocument(lines: lines, wholeText: text, fragments: fragments, slots: slots)
        }
    }

    func render(updatedTexts: [String], maxOutputBytes: Int) -> String? {
        if fragments.count == 1, case .wholeDocument = fragments[0].kind {
            guard let patched = splice(fragment: fragments[0], updatedTexts: updatedTexts, maxBytes: maxOutputBytes) else {
                return nil
            }
            return patched ?? wholeText
        }

        var outputLines = lines.map { $0.content + $0.newline }
        var totalBytes = outputLines.reduce(0) { $0 + $1.utf8.count }
        for fragment in fragments {
            guard let patched = splice(fragment: fragment, updatedTexts: updatedTexts, maxBytes: maxOutputBytes) else {
                return nil
            }
            guard let patched else { continue }
            switch fragment.kind {
            case .wholeDocument:
                break
            case .singleLine(let lineIndex, let prefix):
                let replacement = prefix + patched + lines[lineIndex].newline
                totalBytes += replacement.utf8.count - outputLines[lineIndex].utf8.count
                guard totalBytes <= maxOutputBytes else { return nil }
                outputLines[lineIndex] = replacement
            case .multiDataEvent(let lineIndices, let lineEnding):
                let rebuilt = patched.split(separator: "\n", omittingEmptySubsequences: false)
                    .map { "data: \($0)\(lineEnding)" }.joined()
                let oldBytes = lineIndices.reduce(0) { $0 + outputLines[$1].utf8.count }
                totalBytes += rebuilt.utf8.count - oldBytes
                guard totalBytes <= maxOutputBytes else { return nil }
                outputLines[lineIndices[0]] = rebuilt
                for extra in lineIndices.dropFirst() { outputLines[extra] = "" }
            }
        }
        return outputLines.joined()
    }

    /// Returns `nil` when output exceeds `maxBytes`, `.some(nil)` when no slot in `fragment` changed,
    /// or `.some(patchedString)` when at least one slot changed.
    private func splice(fragment: Fragment, updatedTexts: [String], maxBytes: Int) -> String?? {
        var edits: [(range: Range<Int>, replacement: [UInt8])] = []
        var delta = 0
        for slotIndex in fragment.slotIndices {
            let slot = slots[slotIndex]
            let updated = updatedTexts[slotIndex]
            guard updated != slot.decoded else { continue }
            let encoded = JSONStringEncoder.encode(updated)
            delta += encoded.count - slot.byteRange.count
            edits.append((slot.byteRange, encoded))
        }
        guard !edits.isEmpty else { return .some(nil) }
        guard fragment.jsonBytes.count + delta <= maxBytes else { return nil }
        var bytes = fragment.jsonBytes
        for edit in edits.reversed() {
            bytes.replaceSubrange(edit.range, with: edit.replacement)
        }
        return .some(String(decoding: bytes, as: UTF8.self))
    }

    private static func splitLines(_ text: String) -> [Line] {
        var lines: [Line] = []
        var start = text.startIndex
        var i = start
        while i < text.endIndex {
            let c = text[i]
            if c == "\r\n" || c == "\n" || c == "\r" {
                let next = text.index(after: i)
                lines.append(Line(content: String(text[start..<i]), newline: String(text[i..<next])))
                start = next
                i = next
            } else {
                i = text.index(after: i)
            }
        }
        if start < text.endIndex {
            lines.append(Line(content: String(text[start..<text.endIndex]), newline: ""))
        }
        return lines
    }
}

// MARK: - Strict RFC 8259 JSON string slot scanner & encoder

private struct JSONPathScanner {
    struct LocatedSlot {
        var range: Range<Int>
        var decoded: String
    }

    private static let maxDepth = 128

    private let bytes: [UInt8]
    private var pos = 0

    init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    static func locate(in bytes: [UInt8], path: StreamJSONPath) -> [LocatedSlot]? {
        var scanner = JSONPathScanner(bytes: bytes)
        var slots: [LocatedSlot] = []
        scanner.skipWhitespace()
        guard scanner.pos < bytes.count else { return nil }
        guard scanner.visit(segments: path.segments, index: 0, depth: 0, out: &slots) else { return nil }
        scanner.skipWhitespace()
        guard scanner.pos == bytes.count else { return nil }
        return slots
    }

    mutating func validateSingleValue() -> Bool {
        skipWhitespace()
        guard pos < bytes.count, skipValue(depth: 0) else { return false }
        skipWhitespace()
        return pos == bytes.count
    }

    private mutating func visit(
        segments: [StreamJSONPath.Segment], index: Int, depth: Int, out: inout [LocatedSlot]
    ) -> Bool {
        guard depth <= Self.maxDepth else { return false }
        skipWhitespace()
        guard pos < bytes.count else { return false }

        if index == segments.count {
            if bytes[pos] == 0x22 {  // '"'
                guard let range = scanString(), let decoded = Self.decodeString(bytes[range]) else { return false }
                out.append(LocatedSlot(range: range, decoded: decoded))
                return true
            }
            return skipValue(depth: depth)
        }

        switch (bytes[pos], segments[index]) {
        case (0x7B, .key(let wanted)):  // '{'
            pos += 1
            skipWhitespace()
            if pos < bytes.count, bytes[pos] == 0x7D { pos += 1; return true }
            while true {
                skipWhitespace()
                guard let keyRange = scanString(), let key = Self.decodeString(bytes[keyRange]) else { return false }
                skipWhitespace()
                guard pos < bytes.count, bytes[pos] == 0x3A else { return false }  // ':'
                pos += 1
                if key == wanted {
                    guard visit(segments: segments, index: index + 1, depth: depth + 1, out: &out) else { return false }
                } else {
                    guard skipValue(depth: depth + 1) else { return false }
                }
                skipWhitespace()
                guard pos < bytes.count else { return false }
                if bytes[pos] == 0x2C {  // ','
                    pos += 1
                } else if bytes[pos] == 0x7D {  // '}'
                    pos += 1
                    return true
                } else {
                    return false
                }
            }

        case (0x5B, .wildcard):  // '['
            pos += 1
            skipWhitespace()
            if pos < bytes.count, bytes[pos] == 0x5D { pos += 1; return true }
            while true {
                guard visit(segments: segments, index: index + 1, depth: depth + 1, out: &out) else { return false }
                skipWhitespace()
                guard pos < bytes.count else { return false }
                if bytes[pos] == 0x2C {
                    pos += 1
                } else if bytes[pos] == 0x5D {
                    pos += 1
                    return true
                } else {
                    return false
                }
            }

        case (0x5B, .index(let wanted)):  // '['
            pos += 1
            skipWhitespace()
            if pos < bytes.count, bytes[pos] == 0x5D { pos += 1; return true }
            var element = 0
            while true {
                if element == wanted {
                    guard visit(segments: segments, index: index + 1, depth: depth + 1, out: &out) else { return false }
                } else {
                    guard skipValue(depth: depth + 1) else { return false }
                }
                element += 1
                skipWhitespace()
                guard pos < bytes.count else { return false }
                if bytes[pos] == 0x2C {
                    pos += 1
                } else if bytes[pos] == 0x5D {
                    pos += 1
                    return true
                } else {
                    return false
                }
            }

        default:
            return skipValue(depth: depth)
        }
    }

    private mutating func skipValue(depth: Int) -> Bool {
        guard depth <= Self.maxDepth else { return false }
        skipWhitespace()
        guard pos < bytes.count else { return false }
        switch bytes[pos] {
        case 0x22:  // '"'
            return scanString() != nil
        case 0x7B:  // '{'
            pos += 1
            skipWhitespace()
            if pos < bytes.count, bytes[pos] == 0x7D { pos += 1; return true }
            while true {
                skipWhitespace()
                guard scanString() != nil else { return false }
                skipWhitespace()
                guard pos < bytes.count, bytes[pos] == 0x3A else { return false }
                pos += 1
                guard skipValue(depth: depth + 1) else { return false }
                skipWhitespace()
                guard pos < bytes.count else { return false }
                if bytes[pos] == 0x2C { pos += 1 }
                else if bytes[pos] == 0x7D { pos += 1; return true }
                else { return false }
            }
        case 0x5B:  // '['
            pos += 1
            skipWhitespace()
            if pos < bytes.count, bytes[pos] == 0x5D { pos += 1; return true }
            while true {
                guard skipValue(depth: depth + 1) else { return false }
                skipWhitespace()
                guard pos < bytes.count else { return false }
                if bytes[pos] == 0x2C { pos += 1 }
                else if bytes[pos] == 0x5D { pos += 1; return true }
                else { return false }
            }
        case 0x74:  // true
            return consumeLiteral([0x74, 0x72, 0x75, 0x65])
        case 0x66:  // false
            return consumeLiteral([0x66, 0x61, 0x6C, 0x73, 0x65])
        case 0x6E:  // null
            return consumeLiteral([0x6E, 0x75, 0x6C, 0x6C])
        case 0x2D, 0x30...0x39:  // number
            return skipNumber()
        default:
            return false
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
            if b == 0x5C {  // '\'
                pos += 1
                guard pos < bytes.count else { return nil }
                let esc = bytes[pos]
                if esc == 0x75 {  // 'u'
                    guard pos + 4 < bytes.count else { return nil }
                    for k in 1...4 where !Self.isHex(bytes[pos + k]) { return nil }
                    pos += 5
                } else if esc == 0x22 || esc == 0x5C || esc == 0x2F || esc == 0x62 || esc == 0x66
                    || esc == 0x6E || esc == 0x72 || esc == 0x74
                {
                    pos += 1
                } else {
                    return nil
                }
            } else if b < 0x20 {
                return nil
            } else {
                pos += 1
            }
        }
        return nil
    }

    private mutating func skipNumber() -> Bool {
        if pos < bytes.count, bytes[pos] == 0x2D { pos += 1 }
        guard pos < bytes.count else { return false }
        if bytes[pos] == 0x30 {
            pos += 1
        } else if (0x31...0x39).contains(bytes[pos]) {
            pos += 1
            while pos < bytes.count, (0x30...0x39).contains(bytes[pos]) { pos += 1 }
        } else {
            return false
        }
        if pos < bytes.count, bytes[pos] == 0x2E {  // '.'
            pos += 1
            guard pos < bytes.count, (0x30...0x39).contains(bytes[pos]) else { return false }
            while pos < bytes.count, (0x30...0x39).contains(bytes[pos]) { pos += 1 }
        }
        if pos < bytes.count, bytes[pos] == 0x65 || bytes[pos] == 0x45 {  // 'e' / 'E'
            pos += 1
            if pos < bytes.count, bytes[pos] == 0x2B || bytes[pos] == 0x2D { pos += 1 }
            guard pos < bytes.count, (0x30...0x39).contains(bytes[pos]) else { return false }
            while pos < bytes.count, (0x30...0x39).contains(bytes[pos]) { pos += 1 }
        }
        return true
    }

    private mutating func consumeLiteral(_ expected: [UInt8]) -> Bool {
        guard pos + expected.count <= bytes.count else { return false }
        for offset in 0..<expected.count where bytes[pos + offset] != expected[offset] { return false }
        pos += expected.count
        return true
    }

    private mutating func skipWhitespace() {
        while pos < bytes.count {
            let b = bytes[pos]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { pos += 1 } else { break }
        }
    }

    private static func isHex(_ b: UInt8) -> Bool {
        (0x30...0x39).contains(b) || (0x41...0x46).contains(b) || (0x61...0x66).contains(b)
    }

    private static func decodeString(_ slice: ArraySlice<UInt8>) -> String? {
        guard slice.count >= 2 else { return nil }
        let inner = slice[(slice.index(after: slice.startIndex))..<(slice.index(before: slice.endIndex))]
        if !inner.contains(0x5C) {
            return String(bytes: inner, encoding: .utf8)
        }
        return try? JSONDecoder().decode(String.self, from: Data(slice))
    }
}

private enum JSONStringEncoder {
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    static func encode(_ text: String) -> [UInt8] {
        var out: [UInt8] = [0x22]
        out.reserveCapacity(text.utf8.count + 2)
        for byte in text.utf8 {
            switch byte {
            case 0x22: out.append(0x5C); out.append(0x22)  // \"
            case 0x5C: out.append(0x5C); out.append(0x5C)  // \\
            case 0x08: out.append(0x5C); out.append(0x62)  // \b
            case 0x0C: out.append(0x5C); out.append(0x66)  // \f
            case 0x0A: out.append(0x5C); out.append(0x6E)  // \n
            case 0x0D: out.append(0x5C); out.append(0x72)  // \r
            case 0x09: out.append(0x5C); out.append(0x74)  // \t
            case 0x00..<0x20:
                out.append(contentsOf: [0x5C, 0x75, 0x30, 0x30, hexDigits[Int(byte >> 4)], hexDigits[Int(byte & 0x0F)]])
            default:
                out.append(byte)
            }
        }
        out.append(0x22)
        return out
    }
}
