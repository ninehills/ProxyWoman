import Foundation

/// Conservatively extracts the longest mandatory literal substring (length >= 2) guaranteed to
/// appear in every match of an ICU regular expression.
///
/// Zero false negatives by construction: returns `nil` whenever top-level alternation, inline
/// flags, lookarounds, backreferences, or unusual escapes could invalidate a required literal.
enum RegexLiteralExtractor {
    static func extractRequiredLiteral(from pattern: String) -> String? {
        guard !pattern.isEmpty else { return nil }
        let scalars = Array(pattern.unicodeScalars)
        let count = scalars.count

        var best: String?
        var bestBytes = 0
        var current: [Unicode.Scalar] = []

        func flush() {
            if current.count >= 2 {
                let candidate = String(String.UnicodeScalarView(current))
                let bytes = candidate.utf8.count
                if bytes >= 2 && bytes > bestBytes {
                    best = candidate
                    bestBytes = bytes
                }
            }
            current.removeAll(keepingCapacity: true)
        }

        enum QuantifierKind {
            case none
            case optional(endIndex: Int)      // ?, *, {0}, {0,n}, {0,}
            case oneOrMore(endIndex: Int)     // +, {m}, {m,}, {m,n} with m >= 1
            case invalid
        }

        func parseQuantifier(startingAt idx: Int) -> QuantifierKind {
            guard idx < count else { return .none }
            let c = scalars[idx]
            switch c {
            case "?", "*":
                var end = idx + 1
                if end < count && (scalars[end] == "?" || scalars[end] == "+") { end += 1 }
                return .optional(endIndex: end)
            case "+":
                var end = idx + 1
                if end < count && (scalars[end] == "?" || scalars[end] == "+") { end += 1 }
                return .oneOrMore(endIndex: end)
            case "{":
                var j = idx + 1
                var minVal = 0
                var digits = 0
                while j < count && scalars[j].value >= 0x30 && scalars[j].value <= 0x39 {
                    if digits < 9 {
                        minVal = minVal * 10 + Int(scalars[j].value - 0x30)
                    }
                    digits += 1
                    j += 1
                }
                guard digits > 0, j < count else { return .invalid }
                if scalars[j] == "," {
                    j += 1
                    while j < count && scalars[j].value >= 0x30 && scalars[j].value <= 0x39 {
                        j += 1
                    }
                }
                guard j < count && scalars[j] == "}" else { return .invalid }
                var end = j + 1
                if end < count && (scalars[end] == "?" || scalars[end] == "+") { end += 1 }
                return minVal == 0 ? .optional(endIndex: end) : .oneOrMore(endIndex: end)
            default:
                return .none
            }
        }

        func decodeSafeEscape(_ next: Unicode.Scalar) -> Unicode.Scalar? {
            switch next {
            case "\"", "/", ".", "-", "_", ":", "[", "]", "(", ")", "{", "}", "\\",
                "+", "*", "?", "^", "$", "|", "=", "!", ",", ";", "'", "@", "#", "%", "&", "~", "`", "<", ">", " ":
                return next
            case "t": return "\t"
            case "n": return "\n"
            case "r": return "\r"
            default:
                return nil
            }
        }

        func isSimpleNonLiteralEscape(_ next: Unicode.Scalar) -> Bool {
            switch next {
            case "d", "D", "w", "W", "s", "S", "b", "B", "A", "z", "Z", "G", "f", "v", "a", "e", "R", "X":
                return true
            default:
                return false
            }
        }

        var depth = 0
        var i = 0

        while i < count {
            let c = scalars[i]

            if c == "\\" {
                guard i + 1 < count else { return nil }
                let next = scalars[i + 1]
                // Backreferences (\1..\9, \k, \g) or quote mode (\Q) or property/hex escapes -> conservative nil.
                if (next.value >= 0x31 && next.value <= 0x39)
                    || next == "k" || next == "g" || next == "Q"
                    || next == "p" || next == "P" || next == "N"
                    || next == "x" || next == "u" || next == "U" || next == "c" || next == "0"
                {
                    return nil
                }
                if depth == 0 {
                    if let literal = decodeSafeEscape(next) {
                        switch parseQuantifier(startingAt: i + 2) {
                        case .none:
                            current.append(literal)
                            i += 2
                        case .optional(let end):
                            flush()
                            i = end
                        case .oneOrMore(let end):
                            current.append(literal)
                            flush()
                            current.append(literal)
                            i = end
                        case .invalid:
                            return nil
                        }
                    } else if isSimpleNonLiteralEscape(next) {
                        flush()
                        switch parseQuantifier(startingAt: i + 2) {
                        case .none: i += 2
                        case .optional(let end), .oneOrMore(let end): i = end
                        case .invalid: return nil
                        }
                    } else {
                        return nil
                    }
                } else {
                    i += 2
                }
                continue
            }

            if c == "[" {
                if depth == 0 { flush() }
                i += 1
                if i < count && scalars[i] == "^" { i += 1 }
                if i < count && scalars[i] == "]" { i += 1 } // leading `]` is literal
                var closed = false
                while i < count {
                    let ch = scalars[i]
                    if ch == "\\" {
                        guard i + 1 < count else { return nil }
                        i += 2
                        continue
                    }
                    if ch == "[" {
                        // Nested character class (e.g., POSIX `[:digit:]` or ICU set operations) -> conservative nil.
                        return nil
                    }
                    if ch == "]" {
                        i += 1
                        closed = true
                        break
                    }
                    i += 1
                }
                guard closed else { return nil }
                if depth == 0 {
                    switch parseQuantifier(startingAt: i) {
                    case .none: break
                    case .optional(let end), .oneOrMore(let end): i = end
                    case .invalid: return nil
                    }
                }
                continue
            }

            if c == "(" {
                if depth == 0 { flush() }
                if i + 1 < count && scalars[i + 1] == "?" {
                    // Only allow plain non-capturing group `(?:`. Inline flags (`(?i)`), lookarounds (`(?=`, `(?!`, `(?<=`, `(?<!`), etc. bail conservatively.
                    guard i + 2 < count && scalars[i + 2] == ":" else { return nil }
                    depth += 1
                    i += 3
                } else {
                    depth += 1
                    i += 1
                }
                continue
            }

            if c == ")" {
                guard depth > 0 else { return nil }
                depth -= 1
                i += 1
                if depth == 0 {
                    switch parseQuantifier(startingAt: i) {
                    case .none: break
                    case .optional(let end), .oneOrMore(let end): i = end
                    case .invalid: return nil
                    }
                }
                continue
            }

            if c == "|" {
                if depth == 0 {
                    // Top-level alternation: neither branch is guaranteed in every match.
                    return nil
                }
                i += 1
                continue
            }

            if depth > 0 {
                i += 1
                continue
            }

            // Depth == 0
            switch c {
            case ".", "^", "$":
                flush()
                switch parseQuantifier(startingAt: i + 1) {
                case .none: i += 1
                case .optional(let end), .oneOrMore(let end): i = end
                case .invalid: return nil
                }
            case "*", "+", "?", "{", "}", "]":
                // Unexpected unescaped meta/quantifier at top level.
                return nil
            default:
                switch parseQuantifier(startingAt: i + 1) {
                case .none:
                    current.append(c)
                    i += 1
                case .optional(let end):
                    flush()
                    i = end
                case .oneOrMore(let end):
                    current.append(c)
                    flush()
                    current.append(c)
                    i = end
                case .invalid:
                    return nil
                }
            }
        }

        guard depth == 0 else { return nil }
        flush()
        return best
    }
}
