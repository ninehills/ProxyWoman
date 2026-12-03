import AppKit
import Compression
import Foundation
import Localization
import SwiftUI

public struct DecodedBody: Sendable, Equatable {
    public var data: Data
    public var encoding, error: String?
}

public enum BodyDecoder {
    public static let outputLimit = 100 * 1024 * 1024
    private enum Failure: Error { case unsupported(String), corrupt(String), tooLarge }

    public static func decode(_ data: Data, contentEncoding: String?, maxOutputBytes: Int = outputLimit) -> DecodedBody {
        let codings = (contentEncoding ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty && $0 != "identity" }
        guard !codings.isEmpty else { return DecodedBody(data: data) }
        var cur = data, applied: [String] = []
        do {
            for raw in codings.reversed() {
                let name = raw == "x-gzip" ? "gzip" : raw
                cur = try decodeOne(cur, coding: name, limit: maxOutputBytes)
                applied.insert(name, at: 0)
            }
            return DecodedBody(data: cur, encoding: applied.joined(separator: ", "))
        } catch let f as Failure {
            let msg = switch f {
            case .unsupported(let n): L10n.format("bodyDecoder.unsupportedEncoding", n)
            case .corrupt(let n): L10n.format("bodyDecoder.corruptEncoding", n)
            case .tooLarge: L10n.string("bodyDecoder.outputLimit")
            }
            return DecodedBody(data: data, error: msg)
        } catch { return DecodedBody(data: data, error: L10n.string("bodyDecoder.decodeFailed")) }
    }

    private static func decodeOne(_ data: Data, coding: String, limit: Int) throws -> Data {
        switch coding {
        case "gzip":
            guard let start = gzipStart(data) else { throw Failure.corrupt(coding) }
            return try inflate(data.dropFirst(start), algorithm: COMPRESSION_ZLIB, name: coding, limit: limit)
        case "deflate":
            let zlib = data.count >= 2 && Int(data[data.startIndex]) & 0x0f == 8 && ((Int(data[data.startIndex]) << 8) | Int(data[data.startIndex + 1])) % 31 == 0
            return try inflate(zlib ? data.dropFirst(2) : data[...], algorithm: COMPRESSION_ZLIB, name: coding, limit: limit)
        case "br": return try inflate(data[...], algorithm: COMPRESSION_BROTLI, name: coding, limit: limit)
        default: throw Failure.unsupported(coding)
        }
    }

    private static func gzipStart(_ data: Data) -> Int? {
        let b = [UInt8](data)
        guard b.count >= 18, b[0] == 0x1f, b[1] == 0x8b, b[2] == 8 else { return nil }
        let f = b[3]
        var pos = 10
        if f & 0x04 != 0 {
            guard pos + 2 <= b.count else { return nil }
            pos += 2 + Int(b[pos]) + (Int(b[pos + 1]) << 8)
        }
        for bit: UInt8 in [0x08, 0x10] where f & bit != 0 {
            guard let z = b[min(pos, b.count)...].firstIndex(of: 0) else { return nil }
            pos = z + 1
        }
        if f & 0x02 != 0 { pos += 2 }
        return pos < b.count ? pos : nil
    }

    private static func inflate(_ input: Data.SubSequence, algorithm: compression_algorithm, name: String, limit: Int) throws -> Data {
        guard !input.isEmpty else { throw Failure.corrupt(name) }
        let chunk = 65_536
        return try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: chunk) { dstBuf in
            let dst = dstBuf.baseAddress!
            var s = compression_stream(dst_ptr: dst, dst_size: 0, src_ptr: UnsafePointer(dst), src_size: 0, state: nil)
            guard compression_stream_init(&s, COMPRESSION_STREAM_DECODE, algorithm) == COMPRESSION_STATUS_OK else { throw Failure.corrupt(name) }
            defer { compression_stream_destroy(&s) }
            var out = Data()
            try input.withUnsafeBytes { raw in
                (s.src_ptr, s.src_size) = (raw.bindMemory(to: UInt8.self).baseAddress!, raw.count)
                while true {
                    (s.dst_ptr, s.dst_size) = (dst, chunk)
                    let before = s.src_size, status = compression_stream_process(&s, Int32(COMPRESSION_STREAM_FINALIZE.rawValue)), produced = chunk - s.dst_size
                    if produced > 0 {
                        guard out.count + produced <= limit else { throw Failure.tooLarge }
                        out.append(dst, count: produced)
                    }
                    if status == COMPRESSION_STATUS_END { return }
                    guard status == COMPRESSION_STATUS_OK, produced > 0 || s.src_size != before else { throw Failure.corrupt(name) }
                }
            }
            return out
        }
    }
}

public enum TextDecoding {
    private static let gbkAliases: Set<String> = ["gbk", "gb2312", "gb_2312", "x-gbk", "gb_2312-80"]
    private static let quoteTrim = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"'"))

    public static func string(from data: Data, contentType: String?) -> String? {
        if data.isEmpty { return "" }
        if let name = (contentType ?? "").split(separator: ";").dropFirst().compactMap({ part -> String? in
            let kv = part.split(separator: "=", maxSplits: 1)
            guard kv.count == 2, kv[0].trimmingCharacters(in: .whitespaces).lowercased() == "charset" else { return nil }
            let v = kv[1].trimmingCharacters(in: quoteTrim)
            return v.isEmpty ? nil : v
        }).first {
            let cf = gbkAliases.contains(name.lowercased()) ? CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue) : CFStringConvertIANACharSetNameToEncoding(name as CFString)
            if cf != kCFStringEncodingInvalidId {
                let enc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
                if enc != .utf8, let s = String(data: data, encoding: enc) { return s }
            }
        }
        return String(data: data.starts(with: [0xef, 0xbb, 0xbf]) ? data.dropFirst(3) : data[...], encoding: .utf8)
    }
}

public enum HexDump {
    private static let digits = Array("0123456789abcdef")

    public static func format(_ data: Data, bytesPerLine: Int = 16, maxBytes: Int = 1_048_576, localizer: Localizer = L10n.localizer) -> String {
        guard !data.isEmpty else { return "" }
        let n = max(1, bytesPerLine), bytes = Array(data.prefix(max(0, maxBytes))), hexW = n * 3 - 1
        var lines = stride(from: 0, to: bytes.count, by: n).map { off -> String in
            let chunk = bytes[off..<min(off + n, bytes.count)], addr = String(off, radix: 16)
            let hex = chunk.map { "\(digits[Int($0 >> 4)])\(digits[Int($0 & 0x0f)])" }.joined(separator: " ")
            let ascii = String(chunk.map { (0x20...0x7e).contains($0) ? Character(UnicodeScalar($0)) : "." })
            return String(repeating: "0", count: max(0, 8 - addr.count)) + addr + "  " + hex + String(repeating: " ", count: hexW - hex.count) + "  |" + ascii + "|"
        }
        if data.count > bytes.count { lines.append(localizer.format("hexDump.truncated", arguments: [data.count])) }
        return lines.joined(separator: "\n")
    }
}

public struct DecodedJWT: Equatable, Sendable, Identifiable {
    public var source, token, header, payload: String
    public var algorithm: String?
    public var issuedAt, notBefore, expiresAt: Date?
    public var id: String { source + "\u{0}" + token }
    public func isExpired(now: Date = Date()) -> Bool { expiresAt.map { $0 <= now } ?? false }
}

public enum JWTDecoder {
    nonisolated(unsafe) private static let candidate = /eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*/

    public static func decode(_ token: String, source: String) -> DecodedJWT? {
        let p = token.split(separator: ".", omittingEmptySubsequences: false)
        func b64(_ part: Substring) -> [String: Any]? {
            let s = part.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            return Data(base64Encoded: s + String(repeating: "=", count: (4 - s.count % 4) % 4)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }
        guard p.count == 3, let h = b64(p[0]), let pl = b64(p[1]) else { return nil }
        let date: (Any?) -> Date? = { ($0 as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) } }
        let pretty: ([String: Any]) -> String = { (try? JSONSerialization.data(withJSONObject: $0, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])).map { String(decoding: $0, as: UTF8.self) } ?? "{}" }
        return DecodedJWT(source: source, token: token, header: pretty(h), payload: pretty(pl), algorithm: h["alg"] as? String,
                          issuedAt: date(pl["iat"]), notBefore: date(pl["nbf"]), expiresAt: date(pl["exp"]))
    }

    public static func find(in values: [(source: String, value: String)]) -> [DecodedJWT] {
        var seen = Set<String>()
        return values.flatMap { src, val in
            val.matches(of: candidate).compactMap { m in
                let t = String(m.output)
                return seen.insert(t).inserted ? decode(t, source: src) : nil
            }
        }
    }
}

public indirect enum JSONNode: Sendable, Equatable {
    case object([(key: String, value: JSONNode)]), array([JSONNode]), string(String), number(String), bool(Bool), null
    private static let escapedChars: [Unicode.Scalar: String] = ["\"": "\\\"", "\\": "\\\\", "\n": "\\n", "\r": "\\r", "\t": "\\t", "\u{08}": "\\b", "\u{0C}": "\\f"]

    public static func == (lhs: JSONNode, rhs: JSONNode) -> Bool {
        var q = [(lhs, rhs)]
        while let (l, r) = q.popLast() {
            switch (l, r) {
            case (.object(let lm), .object(let rm)) where lm.count == rm.count:
                for (a, b) in zip(lm, rm) {
                    guard a.key == b.key else { return false }
                    q.append((a.value, b.value))
                }
            case (.array(let la), .array(let ra)) where la.count == ra.count: q.append(contentsOf: zip(la, ra))
            case (.string(let a), .string(let b)) where a == b: break
            case (.number(let a), .number(let b)) where a == b: break
            case (.bool(let a), .bool(let b)) where a == b: break
            case (.null, .null): break
            default: return false
            }
        }
        return true
    }

    func prettyPrinted(indent: Int = 2) -> String {
        let step = max(indent, 0), pad: (Int) -> String = { String(repeating: " ", count: step * $0) }
        var out = "", stack: [(node: JSONNode, next: Int)] = []
        func open(_ n: JSONNode) {
            switch n {
            case .null: out += "null"
            case .bool(let b): out += b ? "true" : "false"
            case .number(let raw): out += raw
            case .string(let s): Self.writeEscaped(s, to: &out)
            case .array(let a):
                out += a.isEmpty ? "[]" : "["
                if !a.isEmpty { stack.append((n, 0)) }
            case .object(let m):
                out += m.isEmpty ? "{}" : "{"
                if !m.isEmpty { stack.append((n, 0)) }
            }
        }
        open(self)
        while let top = stack.last {
            let i = top.next
            switch top.node {
            case .array(let a) where i < a.count:
                stack[stack.count - 1].next += 1
                out += (i == 0 ? "\n" : ",\n") + pad(stack.count)
                open(a[i])
            case .object(let m) where i < m.count:
                stack[stack.count - 1].next += 1
                out += (i == 0 ? "\n" : ",\n") + pad(stack.count)
                Self.writeEscaped(m[i].key, to: &out)
                out += ": "
                open(m[i].value)
            case .array:
                stack.removeLast()
                out += "\n" + pad(stack.count) + "]"
            case .object:
                stack.removeLast()
                out += "\n" + pad(stack.count) + "}"
            default: stack.removeLast()
            }
        }
        return out
    }

    private static func writeEscaped(_ s: String, to out: inout String) {
        out += "\""
        for sc in s.unicodeScalars {
            if let m = escapedChars[sc] { out += m }
            else if sc.value < 0x20 {
                let h = String(sc.value, radix: 16)
                out += "\\u" + String(repeating: "0", count: 4 - h.count) + h
            } else { out.unicodeScalars.append(sc) }
        }
        out += "\""
    }
}

struct JSONParseError: Error, Equatable {
    var offset: Int
    var message: String
}

enum JSONParser {
    static let maxDepth = 512
    static func parse(_ data: Data) throws(JSONParseError) -> JSONNode {
        var p = Parser(bytes: [UInt8](data))
        return try p.parseDocument()
    }
}

private struct Parser {
    private static let escapes: [UInt8: UInt8] = [0x22: 0x22, 0x5C: 0x5C, 0x2F: 0x2F, 0x62: 0x08, 0x66: 0x0C, 0x6E: 0x0A, 0x72: 0x0D, 0x74: 0x09]
    private struct Frame {
        var isObject: Bool
        var items: [JSONNode] = []
        var members: [(key: String, value: JSONNode)] = []
        var key = ""
    }
    let bytes: [UInt8]
    var pos = 0

    mutating func parseDocument() throws(JSONParseError) -> JSONNode {
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { pos = 3 }
        let value = try parseValue()
        skipWS()
        if pos < bytes.count { throw fail("Unexpected trailing content") }
        return value
    }

    private func fail(_ msg: String, at offset: Int? = nil) -> JSONParseError { .init(offset: offset ?? pos, message: msg) }
    private func isDigit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }
    private mutating func skipWS() { while pos < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[pos]) { pos += 1 } }
    private mutating func consumeDigits() throws(JSONParseError) {
        guard pos < bytes.count, isDigit(bytes[pos]) else { throw fail("Invalid number") }
        while pos < bytes.count, isDigit(bytes[pos]) { pos += 1 }
    }

    private mutating func parseValue() throws(JSONParseError) -> JSONNode {
        var stack: [Frame] = []
        while true {
            skipWS()
            guard pos < bytes.count else { throw fail("Unexpected end of input") }
            var completed: JSONNode
            switch bytes[pos] {
            case 0x7B, 0x5B:
                let isObj = bytes[pos] == 0x7B
                if stack.count >= JSONParser.maxDepth { throw fail("Exceeds maximum nesting depth of \(JSONParser.maxDepth)") }
                pos += 1
                skipWS()
                guard pos < bytes.count else { throw fail("Unexpected end of input") }
                if bytes[pos] == (isObj ? 0x7D : 0x5D) {
                    pos += 1
                    completed = isObj ? .object([]) : .array([])
                } else {
                    stack.append(Frame(isObject: isObj, key: isObj ? try parseKeyAndColon() : ""))
                    continue
                }
            case 0x22: completed = .string(try parseString())
            case 0x74: completed = try expect([0x74, 0x72, 0x75, 0x65], .bool(true))
            case 0x66: completed = try expect([0x66, 0x61, 0x6C, 0x73, 0x65], .bool(false))
            case 0x6E: completed = try expect([0x6E, 0x75, 0x6C, 0x6C], .null)
            case 0x2D, 0x30...0x39: completed = .number(try parseNumber())
            default: throw fail("Unexpected character")
            }
            attach: while !stack.isEmpty {
                let last = stack.count - 1, isObj = stack[last].isObject
                if isObj { stack[last].members.append((stack[last].key, completed)) } else { stack[last].items.append(completed) }
                skipWS()
                guard pos < bytes.count else { throw fail("Unexpected end of input") }
                if bytes[pos] == 0x2C {
                    pos += 1
                    if isObj {
                        skipWS()
                        stack[last].key = try parseKeyAndColon()
                    }
                    break attach
                }
                guard bytes[pos] == (isObj ? 0x7D : 0x5D) else { throw fail("Expected ',' or closing delimiter") }
                pos += 1
                let frame = stack.removeLast()
                completed = isObj ? .object(frame.members) : .array(frame.items)
            }
            if stack.isEmpty { return completed }
        }
    }

    private mutating func parseKeyAndColon() throws(JSONParseError) -> String {
        guard pos < bytes.count, bytes[pos] == 0x22 else { throw fail("Expected string key") }
        let key = try parseString()
        skipWS()
        guard pos < bytes.count, bytes[pos] == 0x3A else { throw fail("Expected ':' after key") }
        pos += 1
        return key
    }

    private mutating func expect(_ lit: [UInt8], _ node: JSONNode) throws(JSONParseError) -> JSONNode {
        let start = pos
        for b in lit {
            guard pos < bytes.count, bytes[pos] == b else { throw fail("Invalid literal", at: pos < bytes.count ? pos : start) }
            pos += 1
        }
        return node
    }

    private mutating func parseNumber() throws(JSONParseError) -> String {
        let start = pos
        if bytes[pos] == 0x2D { pos += 1 }
        guard pos < bytes.count, isDigit(bytes[pos]) else { throw fail("Invalid number") }
        if bytes[pos] == 0x30 { pos += 1 } else { try consumeDigits() }
        if pos < bytes.count, bytes[pos] == 0x2E {
            pos += 1
            try consumeDigits()
        }
        if pos < bytes.count, bytes[pos] == 0x65 || bytes[pos] == 0x45 {
            pos += 1
            if pos < bytes.count, bytes[pos] == 0x2B || bytes[pos] == 0x2D { pos += 1 }
            try consumeDigits()
        }
        return String(decoding: bytes[start..<pos], as: UTF8.self)
    }

    private mutating func parseString() throws(JSONParseError) -> String {
        let start = pos
        pos += 1
        var buf: [UInt8] = []
        while pos < bytes.count {
            let b = bytes[pos]
            if b == 0x22 {
                pos += 1
                guard let s = String(bytes: buf, encoding: .utf8) else { throw fail("Invalid UTF-8", at: start) }
                return s
            } else if b == 0x5C { try parseEscape(into: &buf) }
            else if b < 0x20 { throw fail("Unescaped control character") }
            else {
                buf.append(b)
                pos += 1
            }
        }
        throw fail("Unterminated string", at: start)
    }

    private mutating func parseEscape(into buf: inout [UInt8]) throws(JSONParseError) {
        let escStart = pos
        pos += 1
        guard pos < bytes.count else { throw fail("Unterminated string") }
        let c = bytes[pos]
        pos += 1
        if let mapped = Self.escapes[c] {
            buf.append(mapped)
            return
        }
        guard c == 0x75 else { throw fail("Invalid escape", at: escStart) }
        var code = try parseHex4()
        if (0xD800...0xDBFF).contains(code) {
            guard pos + 1 < bytes.count, bytes[pos] == 0x5C, bytes[pos + 1] == 0x75 else { throw fail("Unpaired high surrogate", at: escStart) }
            pos += 2
            let low = try parseHex4()
            guard (0xDC00...0xDFFF).contains(low) else { throw fail("Invalid low surrogate", at: escStart) }
            code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
        } else if (0xDC00...0xDFFF).contains(code) { throw fail("Unpaired low surrogate", at: escStart) }
        buf.append(contentsOf: String(Unicode.Scalar(code)!).utf8)
    }

    private mutating func parseHex4() throws(JSONParseError) -> UInt32 {
        guard pos + 4 <= bytes.count, let s = String(bytes: bytes[pos..<(pos + 4)], encoding: .ascii),
              s.allSatisfy(\.isHexDigit), let v = UInt32(s, radix: 16) else { throw fail("Invalid \\u escape") }
        pos += 4
        return v
    }
}

struct JSONTreeItem: Identifiable, Sendable {
    static let summaryLimit = 1000
    let id: String
    let key: String?
    let index: Int?
    let value: JSONNode
    var label: String? { key ?? index.map { "[\($0)]" } }
    var copyText: String { if case .string(let s) = value { s } else { value.prettyPrinted() } }
    static func roots(for node: JSONNode) -> JSONChildren {
        let root = JSONTreeItem(id: "", key: nil, index: nil, value: node)
        return root.children ?? JSONChildren(storage: .single(root))
    }
    var children: JSONChildren? {
        switch value {
        case .object(let m) where !m.isEmpty: JSONChildren(storage: .members(m, idPrefix: id + "."))
        case .array(let a) where !a.isEmpty: JSONChildren(storage: .items(a, idPrefix: id + "."))
        default: nil
        }
    }
    var summary: String {
        switch value {
        case .object(let m): m.isEmpty ? "{}" : "{\(m.count)}"
        case .array(let a): a.isEmpty ? "[]" : "[\(a.count)]"
        case .string(let s):
            s.utf8.count > Self.summaryLimit && s.count > Self.summaryLimit
                ? String(JSONNode.string(String(s.prefix(Self.summaryLimit))).prettyPrinted().dropLast()) + "…"
                : value.prettyPrinted()
        case .number(let raw): raw.count > Self.summaryLimit ? String(raw.prefix(Self.summaryLimit)) + "…" : raw
        case .bool, .null: value.prettyPrinted()
        }
    }
}

struct JSONChildren: RandomAccessCollection, Sendable {
    enum Storage: Sendable {
        case members([(key: String, value: JSONNode)], idPrefix: String), items([JSONNode], idPrefix: String), single(JSONTreeItem)
    }
    let storage: Storage
    var startIndex: Int { 0 }
    var endIndex: Int { switch storage { case .members(let m, _): m.count case .items(let a, _): a.count case .single: 1 } }
    subscript(position: Int) -> JSONTreeItem {
        switch storage {
        case .members(let m, let p): return JSONTreeItem(id: p + "\(position)", key: m[position].key, index: nil, value: m[position].value)
        case .items(let a, let p): return JSONTreeItem(id: p + "\(position)", key: nil, index: position, value: a[position])
        case .single(let item):
            precondition(position == 0, "index out of range")
            return item
        }
    }
}

struct JSONTreeView: View {
    let roots: JSONChildren
    var style = ViewerStyle()
    var body: some View {
        List(roots, children: \.children) { item in
            let color: Color = switch item.value {
            case .string: .green case .number: .blue case .bool: .orange case .null: .secondary case .object, .array: .primary
            }
            HStack(spacing: 4) {
                if let label = item.label { Text(label + ":").foregroundStyle(.secondary) }
                Text(item.summary).foregroundStyle(color).lineLimit(1)
            }
            .font(style.font)
            .contextMenu {
                Button(L10n.string("common.copyValue")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(item.copyText, forType: .string)
                }
            }
        }
        .listStyle(.inset)
    }
}
