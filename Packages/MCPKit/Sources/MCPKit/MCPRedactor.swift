import FlowStore
import Foundation
import Viewers

public struct MCPRedactor: Sendable {
    public static let redactedValue = "[REDACTED]"
    static let maxBodyBytes = 1 << 20, maxURLNesting = 2
    static let textKinds: Set<ContentKind> = [.json, .html, .xml, .javascript, .css, .form, .graphql, .text]

    private static let fieldNames: Set<String> = [
        "token", "accesstoken", "idtoken", "refreshtoken", "apikey", "key", "secret", "password", "passwd", "pwd",
        "sig", "signature", "code", "session", "sessionid", "auth", "subscriptionkey", "ocpapimsubscriptionkey", "sid",
    ]
    private static let headerOnlyNames: Set<String> = [
        "authorization", "proxyauthorization", "cookie", "setcookie", "xapikey", "xauthtoken", "xcsrftoken", "xamzsecuritytoken",
    ]
    private static let fragments = [
        "token", "secret", "password", "passwd", "apikey", "signature", "credential", "authorization",
        "privatekey", "accesskey", "sessionid", "sessid",
    ]
    private static let urlHeaders: Set<String> = ["location", "referer", "referrer", "content-location", "link", "refresh"]
    private static let urlUnreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    private static let wsBytes: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0D]

    private let enabled: Bool, extras: [String]
    public var isEnabled: Bool { enabled }

    public init(_ settings: MCPRedactionSettings) {
        (enabled, extras) = (settings.enabled, settings.normalizedExtraNames().map(Self.normalize).filter { !$0.isEmpty })
    }

    public func headers(_ headers: [HeaderField]) -> [HeaderField] {
        guard enabled else { return headers }
        return headers.map { f in
            if isSensitiveHeader(f.name) { return HeaderField(name: f.name, value: Self.redactedValue) }
            let low = f.name.lowercased()
            if low == "link" { return HeaderField(name: f.name, value: f.value.replacing(/<([^>]*)(>|$)/) { "<\(redactURL(String($0.output.1), depth: 0))\($0.output.2)" }) }
            return Self.urlHeaders.contains(low) ? HeaderField(name: f.name, value: redactURL(f.value, depth: 0)) : f
        }
    }

    public func conditionValue(field: String, name: String?, value: String) -> String {
        guard enabled else { return value }
        return switch field {
        case "requestHeader", "responseHeader": headers([HeaderField(name: name ?? "", value: value)])[0].value
        case "requestCookie", "responseCookie": value.isEmpty ? value : Self.redactedValue
        case "queryString": redactPairs(value, depth: 0, lines: false)
        case "queryParam": name.map(isSensitiveField) == true ? Self.redactedValue : value
        default: value
        }
    }

    public func url(_ url: String) -> String { enabled ? redactURL(url, depth: 0) : url }

    public func bodyText(_ text: String, contentType: String?) -> String {
        guard enabled else { return text }
        let mime = contentType.map(Self.mimeEssence) ?? "", kind = ContentKind.classify(contentType: contentType)
        var out = text
        if mime == "application/x-www-form-urlencoded" {
            out = redactPairs(out, depth: 0, lines: true)
        } else if let first = out.first(where: { !$0.isWhitespace }), first != "<" {
            if "{[".contains(first) {
                if (try? JSONSerialization.jsonObject(with: Data(out.utf8), options: [.fragmentsAllowed])) == nil { out = redactPairs(out, depth: 0, lines: true, ampersand: false) }
            } else if out.contains("=") { out = redactEmbeddedURLs(redactPairs(out, depth: 0, lines: true)) }
        }
        out = redactJSON(out)
        if mime.hasPrefix("multipart/") { out = redactMultipart(out) }
        if kind == .html || kind == .xml || out.first(where: { !$0.isWhitespace }) == "<" { out = redactMarkup(out) }
        return out
    }

    public func flow(_ flow: Flow) -> Flow {
        guard enabled else { return flow }
        var copy = flow
        (copy.path, copy.requestHeaders, copy.responseHeaders, copy.requestTrailers, copy.responseTrailers)
            = (url(flow.path), headers(flow.requestHeaders), headers(flow.responseHeaders), headers(flow.requestTrailers), headers(flow.responseTrailers))
        (copy.requestBody, copy.responseBody, copy.note, copy.messages)
            = (flow.requestBody.flatMap { redactedBody($0, headers: flow.requestHeaders) }, flow.responseBody.flatMap { redactedBody($0, headers: flow.responseHeaders) }, flow.note.map { redactURL($0, depth: 0) }, [:])
        if case .failed(let reason) = flow.state { copy.state = .failed(redactURL(reason, depth: 0)) }
        return copy
    }

    public func summary(_ text: String, limit: Int) -> String {
        let red = enabled ? redactJSON(text) : text
        return limit <= 0 ? "" : (red.count > limit ? String(red.prefix(limit - 1)) + "…" : red)
    }

    static func normalize(_ name: String) -> String {
        String(String.UnicodeScalarView(name.lowercased().unicodeScalars.filter { !"-_[]. \t\r\n+%".unicodeScalars.contains($0) }))
    }
    private func isSensitiveField(_ name: String) -> Bool {
        let n = Self.normalize(name)
        return !n.isEmpty && (Self.fieldNames.contains(n) || Self.fragments.contains { n.contains($0) } || extras.contains { n.contains($0) })
    }
    private func isSensitiveHeader(_ name: String) -> Bool {
        let n = Self.normalize(name)
        return Self.headerOnlyNames.contains(n) || n.contains("cookie") || isSensitiveField(name)
    }
    private static func mimeEssence(_ ct: String) -> String { ct.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)[0].trimmingCharacters(in: .whitespaces).lowercased() }
    static func contentEncodings(in headers: [HeaderField]) -> [String] {
        headers.values(for: "content-encoding").flatMap { $0.split(separator: ",") }.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty && $0 != "identity" }
    }

    static func decodeTextPrefix(_ data: Data, contentType: String?, mayEndMidCharacter: Bool) -> String? {
        if let text = TextDecoding.string(from: data, contentType: contentType) { return text }
        guard mayEndMidCharacter else { return nil }
        for drop in 1...3 where data.count > drop { if let text = TextDecoding.string(from: data.dropLast(drop), contentType: contentType) { return text } }
        return nil
    }

    func exposableContentType(headers: [HeaderField], size: Int) -> String? {
        guard size <= Self.maxBodyBytes, Self.contentEncodings(in: headers).isEmpty, let ct = headers.value(for: "content-type"),
            Self.textKinds.contains(ContentKind.classify(contentType: ct)), !Self.mimeEssence(ct).hasPrefix("multipart/")
        else { return nil }
        return ct
    }

    func redactedBodyText(prefix data: Data, headers: [HeaderField], size: Int) -> String? {
        guard data.count <= Self.maxBodyBytes, let ct = exposableContentType(headers: headers, size: size),
            let text = Self.decodeTextPrefix(data, contentType: ct, mayEndMidCharacter: data.count < size)
        else { return nil }
        return bodyText(text, contentType: ct)
    }

    private func redactedBody(_ body: BodyRef, headers: [HeaderField]) -> BodyRef? {
        guard let ct = exposableContentType(headers: headers, size: body.size), let data = try? body.load(),
            data.count <= Self.maxBodyBytes, let text = Self.decodeTextPrefix(data, contentType: ct, mayEndMidCharacter: data.count < body.size)
        else { return nil }
        let red = bodyText(text, contentType: ct)
        return red == text ? body : .memory(Data(red.utf8))
    }

    private func redactURL(_ url: String, depth: Int) -> String {
        let parts = url.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false), head = parts[0]
        var res = head.firstIndex(of: "?").map { String(head[...$0]) + redactPairs(String(head[head.index(after: $0)...]), depth: depth, lines: false) } ?? String(head)
        if parts.count == 2 {
            let frag = parts[1]
            res += "#" + (frag.firstIndex(of: "?").map { redactPairs(String(frag[..<$0]), depth: depth, lines: false) + "?" + redactPairs(String(frag[frag.index(after: $0)...]), depth: depth, lines: false) }
                ?? redactPairs(String(frag), depth: depth, lines: false))
        }
        return res
    }

    private func redactPairs(_ text: String, depth: Int, lines: Bool, ampersand: Bool = true) -> String {
        text.replacing(ampersand ? (lines ? /[^&\r\n]+/ : /[^&]+/) : /[^\r\n]+/) { match in
            let seg = match.output
            guard let eq = seg.firstIndex(of: "=") else { return String(seg) }
            let key = seg[..<eq]
            if isSensitiveField(String(key)) || isSensitiveField(Self.lenientDecode(key.replacingOccurrences(of: "+", with: " "))) { return "\(key)=\(Self.redactedValue)" }
            let val = String(seg[seg.index(after: eq)...])
            guard depth < Self.maxURLNesting, val.contains("%") || val.contains("?") else { return String(seg) }
            let inner = Self.lenientDecode(val), low = inner.lowercased()
            guard inner.contains("?"), low.hasPrefix("http://") || low.hasPrefix("https://") || inner.hasPrefix("/") else { return String(seg) }
            let scrubbed = redactURL(inner, depth: depth + 1)
            return scrubbed == inner ? String(seg) : "\(key)=\(scrubbed.addingPercentEncoding(withAllowedCharacters: Self.urlUnreserved) ?? scrubbed)"
        }
    }

    static func lenientDecode(_ text: String) -> String {
        let bytes = Array(text.utf8)
        var out: [UInt8] = [], i = 0
        out.reserveCapacity(bytes.count)
        func hex(_ b: UInt8) -> UInt8? { b >= 48 && b <= 57 ? b - 48 : (b >= 65 && b <= 70 ? b - 55 : (b >= 97 && b <= 102 ? b - 87 : nil)) }
        while i < bytes.count {
            if bytes[i] == 0x25, i + 2 < bytes.count, let hi = hex(bytes[i + 1]), let lo = hex(bytes[i + 2]) {
                out.append(hi << 4 | lo)
                i += 3
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func mayHoldQuery(_ s: String) -> Bool { s.contains("=") && (s.contains("?") || s.contains("#")) }
    private static func skipWS(_ bytes: [UInt8], from idx: Int) -> Int {
        var j = idx
        while j < bytes.count, wsBytes.contains(bytes[j]) { j += 1 }
        return j
    }
    private static func decodeJSONString(_ slice: ArraySlice<UInt8>) -> String? {
        try? JSONDecoder().decode(String.self, from: Data(slice))
    }

    private func redactEmbeddedURLs(_ text: String) -> String {
        guard Self.mayHoldQuery(text) else { return text }
        return text.replacing(/[^\s"<>]+/) { match in
            let tok = String(match.output)
            guard Self.mayHoldQuery(tok) else { return tok }
            guard tok.contains("&amp;") else { return redactURL(tok, depth: 0) }
            let plain = tok.replacingOccurrences(of: "&amp;", with: "&"), red = redactURL(plain, depth: 0)
            return red == plain ? tok : red.replacingOccurrences(of: "&", with: "&amp;")
        }
    }

    private func redactJSON(_ text: String) -> String {
        let bytes = Array(text.utf8)
        var out: [UInt8] = [], i = 0
        out.reserveCapacity(bytes.count)
        while i < bytes.count {
            guard bytes[i] == 0x22 else {
                out.append(bytes[i])
                i += 1
                continue
            }
            let end = Self.stringEnd(bytes, from: i), closed = end - i >= 2 && bytes[end - 1] == 0x22
            let colon = closed ? Self.skipWS(bytes, from: end) : bytes.count
            guard closed, colon < bytes.count, bytes[colon] == 0x3A else {
                let inner = bytes[(i + 1)..<(end - (closed ? 1 : 0))]
                var replaced: [UInt8]?
                if inner.contains(0x3D) || inner.contains(0x5C) {
                    let dec = (inner.contains(0x5C) && closed) ? Self.decodeJSONString(bytes[i..<end]) : nil
                    let str = dec ?? String(decoding: inner, as: UTF8.self)
                    if Self.mayHoldQuery(str) {
                        let red = redactEmbeddedURLs(str)
                        if red != str {
                            if dec != nil {
                                let enc = JSONEncoder()
                                enc.outputFormatting = [.withoutEscapingSlashes]
                                replaced = (try? enc.encode(red)).map(Array.init)
                            }
                            replaced = replaced ?? ([0x22] + Array(red.utf8) + (closed ? [0x22] : []))
                        }
                    }
                }
                out.append(contentsOf: replaced ?? Array(bytes[i..<end]))
                i = end
                continue
            }
            out.append(contentsOf: bytes[i..<end])
            let rawKey = bytes[(i + 1)..<(end - 1)]
            let key = (rawKey.contains(0x5C) ? Self.decodeJSONString(bytes[i..<end]) : nil) ?? String(decoding: rawKey, as: UTF8.self)
            guard isSensitiveField(key) else {
                i = end
                continue
            }
            let vs = Self.skipWS(bytes, from: colon + 1), ve = Self.valueEnd(bytes, from: vs)
            out.append(contentsOf: bytes[end..<vs])
            if ve > vs { out.append(contentsOf: Array("\"\(Self.redactedValue)\"".utf8)) }
            i = max(ve, vs)
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func valueEnd(_ bytes: [UInt8], from start: Int) -> Int {
        guard start < bytes.count else { return start }
        if bytes[start] == 0x22 { return stringEnd(bytes, from: start) }
        var j = start
        if bytes[start] == 0x7B || bytes[start] == 0x5B {
            var depth = 0
            while j < bytes.count {
                if bytes[j] == 0x22 { j = stringEnd(bytes, from: j) }
                else {
                    if bytes[j] == 0x7B || bytes[j] == 0x5B { depth += 1 }
                    else if bytes[j] == 0x7D || bytes[j] == 0x5D {
                        depth -= 1
                        if depth == 0 { return j + 1 }
                    }
                    j += 1
                }
            }
            return bytes.count
        }
        while j < bytes.count, !wsBytes.contains(bytes[j]), ![0x2C, 0x7D, 0x5D].contains(bytes[j]) { j += 1 }
        return j
    }

    private static func stringEnd(_ bytes: [UInt8], from start: Int) -> Int {
        var j = start + 1
        while j < bytes.count {
            if bytes[j] == 0x5C { j += 2 } else if bytes[j] == 0x22 { return j + 1 } else { j += 1 }
        }
        return bytes.count
    }

    private static func isNameChar(_ b: UInt8) -> Bool {
        (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || [0x5F, 0x3A, 0x2E, 0x2D].contains(b)
    }

    private func redactMarkup(_ text: String) -> String {
        let bytes = Array(text.utf8)
        var out: [UInt8] = [], i = 0, runStart = 0
        out.reserveCapacity(bytes.count)
        func flush(_ end: Int) {
            guard runStart < end else { return }
            let run = bytes[runStart..<end]
            out.append(contentsOf: run.contains(0x3D) ? Array(redactEmbeddedURLs(String(decoding: run, as: UTF8.self)).utf8) : Array(run))
        }
        while i < bytes.count {
            guard bytes[i] == 0x3C, i + 1 < bytes.count, Self.isNameChar(bytes[i + 1]), bytes[i + 1] != 0x2D else {
                i += 1
                continue
            }
            flush(i)
            var nameEnd = i + 1
            while nameEnd < bytes.count, Self.isNameChar(bytes[nameEnd]) { nameEnd += 1 }
            let qualified = String(decoding: bytes[(i + 1)..<nameEnd], as: UTF8.self)
            let local = qualified.split(separator: ":").last.map(String.init) ?? qualified
            var tagEnd = nameEnd
            while tagEnd < bytes.count, bytes[tagEnd] != 0x3E, bytes[tagEnd] != 0x3C { tagEnd += 1 }
            let selfClosing = tagEnd < bytes.count && bytes[tagEnd] == 0x3E && tagEnd > nameEnd && bytes[tagEnd - 1] == 0x2F
            let attrs = bytes[nameEnd..<(selfClosing ? tagEnd - 1 : tagEnd)]
            out.append(contentsOf: bytes[i..<nameEnd])
            out.append(contentsOf: attrs.contains(0x3D) ? Array(redactAttributes(String(decoding: attrs, as: UTF8.self)).utf8) : Array(attrs))
            if selfClosing { out.append(0x2F) }
            guard tagEnd < bytes.count else {
                runStart = bytes.count
                break
            }
            guard bytes[tagEnd] == 0x3E else {
                (i, runStart) = (tagEnd, tagEnd)
                continue
            }
            out.append(0x3E)
            (i, runStart) = (tagEnd + 1, tagEnd + 1)
            if !selfClosing, isSensitiveField(local) {
                let closeStart = Self.indexOfMatchingClose(bytes, name: qualified, from: i)
                if closeStart > i { out.append(contentsOf: Array(Self.redactedValue.utf8)) }
                (i, runStart) = (closeStart, closeStart)
            }
        }
        flush(bytes.count)
        return String(decoding: out, as: UTF8.self)
    }

    private static func indexOfMatchingClose(_ bytes: [UInt8], name: String, from start: Int) -> Int {
        let open = Array("<\(name)".lowercased().utf8), close = Array("</\(name)".lowercased().utf8)
        func matches(_ needle: [UInt8], at j: Int) -> Bool {
            j + needle.count <= bytes.count
                && (j + needle.count == bytes.count || !isNameChar(bytes[j + needle.count]))
                && zip(bytes[j..<(j + needle.count)], needle).allSatisfy { ($0 >= 65 && $0 <= 90 ? $0 + 32 : $0) == $1 }
        }
        var depth = 1, j = start
        while j < bytes.count {
            if bytes[j] == 0x3C {
                if matches(close, at: j) {
                    depth -= 1
                    if depth == 0 { return j }
                } else if matches(open, at: j) {
                    var end = j + open.count
                    while end < bytes.count, bytes[end] != 0x3E, bytes[end] != 0x3C { end += 1 }
                    if end < bytes.count, bytes[end] == 0x3E, bytes[end - 1] != 0x2F { depth += 1 }
                    j = end
                    continue
                }
            }
            j += 1
        }
        return bytes.count
    }

    private func redactAttributes(_ raw: String) -> String {
        let attrRegex = /([^\s=\/]+)(?:\s*=\s*(?:"([^"]*)"?|'([^']*)'?|([^\s]*)))?/
        let namesSensitive = raw.matches(of: attrRegex).contains { m in
            let name = String(m.output.1).lowercased(), val = m.output.2 ?? m.output.3 ?? m.output.4
            return (name == "name" || name == "id") && val.map { isSensitiveField(String($0)) } == true
        }
        return raw.replacing(attrRegex) { m in
            let name = String(m.output.1), low = name.lowercased()
            guard let valSub = m.output.2 ?? m.output.3 ?? m.output.4 else { return String(m.output.0) }
            let val = String(valSub), rep: String
            if isSensitiveField(name) || (namesSensitive && (low == "value" || low == "content")) { rep = Self.redactedValue }
            else if val.contains("=") {
                let red = redactEmbeddedURLs(val)
                guard red != val else { return String(m.output.0) }
                rep = red
            } else { return String(m.output.0) }
            return String(m.output.0[m.output.0.startIndex..<valSub.startIndex]) + rep + String(m.output.0[valSub.endIndex..<m.output.0.endIndex])
        }
    }

    private func redactMultipart(_ text: String) -> String {
        var out: [String] = [], sensitive = false, inBody = false, emitted = false
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix("--") {
                (sensitive, inBody) = (false, false)
                out.append(line)
            } else if !inBody {
                let low = line.lowercased()
                if low.hasPrefix("content-disposition"), let r = low.range(of: " name=") ?? low.range(of: ";name=") {
                    let rest = low[r.upperBound...].drop(while: { $0 == "\"" })
                    sensitive = sensitive || isSensitiveField(String(rest.prefix { !["\"", ";", "\r"].contains($0) }))
                }
                if line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { (inBody, emitted) = (true, false) }
                out.append(line)
            } else if sensitive {
                if !emitted {
                    out.append(Self.redactedValue + (line.hasSuffix("\r") ? "\r" : ""))
                    emitted = true
                }
            } else { out.append(line) }
        }
        return out.joined(separator: "\n")
    }
}
