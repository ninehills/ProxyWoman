import Foundation
import MCPWire

private typealias S = MCPShared
private enum Red {
  static func words(_ s: String) -> [String] { s.split(separator: " ").map(String.init) }
  static let R = MCPRedactor.redactedValue, rB = Array(R.utf8), qRB = Array("\"\(R)\"".utf8), ws: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0D]
  static let fields = Set(words("token accesstoken idtoken refreshtoken apikey key secret password passwd pwd sig signature code session sessionid auth subscriptionkey ocpapimsubscriptionkey sid"))
  static let hdrs = Set(words("authorization proxyauthorization cookie setcookie xapikey xauthtoken xcsrftoken xamzsecuritytoken"))
  static let frags = words("token secret password passwd apikey signature credential authorization privatekey accesskey sessionid sessid")
  static let urlH = Set(words("location referer referrer content-location link refresh"))
  static let urlOK = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
  static func u8(_ s: some Collection<UInt8>) -> String { String(decoding: s, as: UTF8.self) }
  static func skip(_ b: [UInt8], _ i: Int, _ ok: (UInt8) -> Bool) -> Int {
    var j = i
    while j < b.count, ok(b[j]) { j += 1 }
    return j
  }
  static func mime(_ ct: String) -> String { S.trim(S.spl(ct, ";", 1)[0]).lowercased() }
  static func hasQ(_ s: String) -> Bool { s.contains("=") && (s.contains("?") || s.contains("#")) }
  static func isNm(_ c: UInt8) -> Bool { (48...57).contains(c) || (97...122).contains(c | 32) || [0x5F, 0x3A, 0x2E, 0x2D].contains(c) }
  static func decS(_ s: ArraySlice<UInt8>) -> String? { try? JSONDecoder().decode(String.self, from: Data(s)) }
  static func strEnd(_ b: [UInt8], _ s: Int) -> Int {
    var j = s + 1
    while j < b.count { if b[j] == 0x5C { j += 2 } else if b[j] == 0x22 { return j + 1 } else { j += 1 } }
    return b.count
  }
  static func valEnd(_ b: [UInt8], _ s: Int) -> Int {
    guard s < b.count else { return s }
    if b[s] == 0x22 { return strEnd(b, s) }
    guard b[s] == 0x7B || b[s] == 0x5B else { return skip(b, s) { !ws.contains($0) && ![0x2C, 0x7D, 0x5D].contains($0) } }
    var j = s, d = 0
    while j < b.count {
      if b[j] == 0x22 { j = strEnd(b, j) }
      else {
        (d, j) = (d + ((b[j] == 0x7B || b[j] == 0x5B) ? 1 : ((b[j] == 0x7D || b[j] == 0x5D) ? -1 : 0)), j + 1)
        if d == 0 { return j }
      }
    }
    return b.count
  }
  static func closeIdx(_ b: [UInt8], _ name: String, _ start: Int) -> Int {
    let op = Array("<\(name)".lowercased().utf8), cl = Array("</\(name)".lowercased().utf8)
    func hit(_ n: [UInt8], _ j: Int) -> Bool {
      j + n.count <= b.count && (j + n.count == b.count || !isNm(b[j + n.count])) && zip(b[j..<(j + n.count)], n).allSatisfy { ($0 >= 65 && $0 <= 90 ? $0 + 32 : $0) == $1 }
    }
    var d = 1, j = start
    while j < b.count {
      if b[j] == 0x3C, hit(cl, j) {
        d -= 1
        if d == 0 { return j }
      } else if b[j] == 0x3C, hit(op, j) {
        let e = skip(b, j + op.count) { $0 != 0x3E && $0 != 0x3C }
        if e < b.count, b[e] == 0x3E, b[e - 1] != 0x2F { d += 1 }
        j = e
        continue
      }
      j += 1
    }
    return b.count
  }
}

struct MCPRedactor: Sendable {
  static let redactedValue = "[REDACTED]", maxBodyBytes = 1 << 20
  static let textKinds: Set<ContentKind> = [.json, .html, .xml, .javascript, .css, .form, .graphql, .text]
  let isEnabled: Bool
  private let pats: [String]
  init(_ s: MCPRedactionSettings) { (isEnabled, pats) = (s.enabled, Red.frags + s.normalizedExtraNames().map(Self.normalize).filter { !$0.isEmpty }) }

  func headers(_ hdrs: [HeaderField]) -> [HeaderField] {
    guard isEnabled else { return hdrs }
    return hdrs.map { f in
      let n = Self.normalize(f.name), lo = f.name.lowercased()
      let v: String? = (Red.hdrs.contains(n) || n.contains("cookie") || isSens(f.name)) ? Red.R
        : (lo == "link" ? f.value.replacing(/<([^>]*)(>|$)/) { "<\(redactURL(String($0.output.1), 0))\($0.output.2)" } : (Red.urlH.contains(lo) ? redactURL(f.value, 0) : nil))
      return v.map { HeaderField(name: f.name, value: $0) } ?? f
    }
  }
  func conditionValue(field: String, name: String?, value: String) -> String {
    guard isEnabled else { return value }
    return switch field {
    case "requestHeader", "responseHeader": headers([HeaderField(name: name ?? "", value: value)])[0].value
    case "requestCookie", "responseCookie": value.isEmpty ? value : Red.R
    case "queryString": redactPairs(value, 0, lines: false)
    case "queryParam": name.map(isSens) == true ? Red.R : value
    default: value
    }
  }
  func url(_ u: String) -> String { isEnabled ? redactURL(u, 0) : u }
  func bodyText(_ text: String, contentType ct: String?) -> String {
    guard isEnabled else { return text }
    let m = ct.map(Red.mime) ?? "", k = ContentKind.classify(contentType: ct)
    var out = text
    if m == "application/x-www-form-urlencoded" { out = redactPairs(out, 0, lines: true) }
    else if let c = out.first(where: { !$0.isWhitespace }), c != "<" {
      if "{[".contains(c) {
        if (try? JSONSerialization.jsonObject(with: Data(out.utf8), options: [.fragmentsAllowed])) == nil { out = redactPairs(out, 0, lines: true, amp: false) }
      } else if out.contains("=") { out = redactURLs(redactPairs(out, 0, lines: true)) }
    }
    out = redactJSON(out)
    if m.hasPrefix("multipart/") { out = redactMultipart(out) }
    return (k == .html || k == .xml || out.first(where: { !$0.isWhitespace }) == "<") ? redactMarkup(out) : out
  }
  func flow(_ f: Flow) -> Flow {
    guard isEnabled else { return f }
    func rb(_ b: BodyRef?, _ h: [HeaderField]) -> BodyRef? {
      guard let b, let d = try? b.load(), let r = redactedBodyText(prefix: d, headers: h, size: b.size) else { return nil }
      return r.utf8.elementsEqual(d) ? b : .memory(Data(r.utf8))
    }
    var c = f
    (c.path, c.requestHeaders, c.responseHeaders, c.requestTrailers, c.responseTrailers) = (url(f.path), headers(f.requestHeaders), headers(f.responseHeaders), headers(f.requestTrailers), headers(f.responseTrailers))
    (c.requestBody, c.responseBody, c.note, c.messages) = (rb(f.requestBody, f.requestHeaders), rb(f.responseBody, f.responseHeaders), f.note.map { redactURL($0, 0) }, [:])
    if case .failed(let r) = f.state { c.state = .failed(redactURL(r, 0)) }
    return c
  }
  func summary(_ text: String, limit: Int) -> String {
    let r = isEnabled ? redactJSON(text) : text
    return limit <= 0 ? "" : (r.count > limit ? String(r.prefix(limit - 1)) + "…" : r)
  }
  static func normalize(_ name: String) -> String { String(name.lowercased().unicodeScalars.filter { !"-_[]. \t\r\n+%".unicodeScalars.contains($0) }) }
  static func contentEncodings(in h: [HeaderField]) -> [String] { h.values(for: "content-encoding").flatMap { $0.split(separator: ",") }.map { S.trim($0).lowercased() }.filter { !$0.isEmpty && $0 != "identity" } }
  static func decodeTextPrefix(_ data: Data, contentType ct: String?, mayEndMidCharacter mid: Bool) -> String? {
    (0...(mid ? 3 : 0)).lazy.filter { $0 == 0 || data.count > $0 }.compactMap { TextDecoding.string(from: $0 == 0 ? data : data.dropLast($0), contentType: ct) }.first
  }
  func exposableContentType(headers h: [HeaderField], size: Int) -> String? {
    guard size <= Self.maxBodyBytes, Self.contentEncodings(in: h).isEmpty, let ct = h.value(for: "content-type"), Self.textKinds.contains(ContentKind.classify(contentType: ct)), !Red.mime(ct).hasPrefix("multipart/") else { return nil }
    return ct
  }
  func redactedBodyText(prefix d: Data, headers h: [HeaderField], size: Int) -> String? {
    guard d.count <= Self.maxBodyBytes, let ct = exposableContentType(headers: h, size: size), let t = Self.decodeTextPrefix(d, contentType: ct, mayEndMidCharacter: d.count < size) else { return nil }
    return bodyText(t, contentType: ct)
  }
  static func lenientDecode(_ text: String) -> String {
    let b = Array(text.utf8)
    var out: [UInt8] = [], i = 0
    out.reserveCapacity(b.count)
    func hx(_ c: UInt8) -> UInt8? { (48...57).contains(c) ? c - 48 : ((97...102).contains(c | 32) ? (c | 32) - 87 : nil) }
    while i < b.count {
      let (byte, step) = (b[i] == 0x25 && i + 2 < b.count ? hx(b[i + 1]).flatMap { hi in hx(b[i + 2]).map { (hi << 4 | $0, 3) } } : nil) ?? (b[i], 1)
      out.append(byte)
      i += step
    }
    return Red.u8(out)
  }
}

private extension MCPRedactor {
  func isSens(_ name: String) -> Bool {
    let n = Self.normalize(name)
    return !n.isEmpty && (Red.fields.contains(n) || pats.contains(where: n.contains))
  }
  func redactURL(_ u: String, _ d: Int) -> String {
    let p = S.spl(u, "#", 1)
    func q(_ s: Substring, _ pre: Bool) -> String {
      let a = S.spl(s, "?", 1), h = pre ? redactPairs(String(a[0]), d, lines: false) : String(a[0])
      return a.count == 2 ? h + "?" + redactPairs(String(a[1]), d, lines: false) : h
    }
    return p.count == 2 ? q(p[0], false) + "#" + q(p[1], true) : q(p[0], false)
  }
  func redactPairs(_ text: String, _ d: Int, lines: Bool, amp: Bool = true) -> String {
    text.replacing(amp ? (lines ? /[^&\r\n]+/ : /[^&]+/) : /[^\r\n]+/) { m in
      let s = m.output
      guard let eq = s.firstIndex(of: "=") else { return String(s) }
      let k = s[..<eq]
      if isSens(String(k)) || isSens(Self.lenientDecode(k.replacingOccurrences(of: "+", with: " "))) { return "\(k)=\(Red.R)" }
      let v = String(s[s.index(after: eq)...])
      guard d < 2, v.contains("%") || v.contains("?") else { return String(s) }
      let inn = Self.lenientDecode(v), lo = inn.lowercased()
      guard inn.contains("?"), lo.hasPrefix("http://") || lo.hasPrefix("https://") || inn.hasPrefix("/") else { return String(s) }
      let r = redactURL(inn, d + 1)
      return r == inn ? String(s) : "\(k)=\(r.addingPercentEncoding(withAllowedCharacters: Red.urlOK) ?? r)"
    }
  }
  func redactURLs(_ text: String) -> String {
    guard Red.hasQ(text) else { return text }
    return text.replacing(/[^\s"<>]+/) { m in
      let t = String(m.output)
      guard Red.hasQ(t) else { return t }
      guard t.contains("&amp;") else { return redactURL(t, 0) }
      let pl = t.replacingOccurrences(of: "&amp;", with: "&"), r = redactURL(pl, 0)
      return r == pl ? t : r.replacingOccurrences(of: "&", with: "&amp;")
    }
  }
  func redactJSON(_ text: String) -> String {
    let b = Array(text.utf8)
    var out: [UInt8] = [], i = 0
    out.reserveCapacity(b.count)
    while i < b.count {
      let j = Red.skip(b, i) { $0 != 0x22 }
      out.append(contentsOf: b[i..<j])
      i = j
      if i >= b.count { break }
      let e = Red.strEnd(b, i), cl = e - i >= 2 && b[e - 1] == 0x22, col = cl ? Red.skip(b, e, Red.ws.contains) : b.count
      if cl, col < b.count, b[col] == 0x3A {
        out.append(contentsOf: b[i..<e])
        let raw = b[(i + 1)..<(e - 1)], key = (raw.contains(0x5C) ? Red.decS(b[i..<e]) : nil) ?? Red.u8(raw)
        if isSens(key) {
          let vs = Red.skip(b, col + 1, Red.ws.contains), ve = Red.valEnd(b, vs)
          out.append(contentsOf: b[e..<vs])
          if ve > vs { out.append(contentsOf: Red.qRB) }
          i = max(ve, vs)
        } else { i = e }
      } else {
        let inn = b[(i + 1)..<(e - (cl ? 1 : 0))], dec = (inn.contains(0x5C) && cl) ? Red.decS(b[i..<e]) : nil, s = dec ?? Red.u8(inn), r = (inn.contains(0x3D) || dec != nil) ? redactURLs(s) : s
        if r == s { out.append(contentsOf: b[i..<e]) }
        else if let enc = dec != nil ? (try? JV.string(r).encoded()) : nil { out.append(contentsOf: enc) }
        else { out.append(contentsOf: [0x22] + Array(r.utf8) + (cl ? [0x22] : [])) }
        i = e
      }
    }
    return Red.u8(out)
  }
  func redactMarkup(_ text: String) -> String {
    let b = Array(text.utf8)
    var out: [UInt8] = [], i = 0, run = 0
    out.reserveCapacity(b.count)
    func fl(_ e: Int) {
      guard run < e else { return }
      let s = b[run..<e]
      if s.contains(0x3D) { out.append(contentsOf: redactURLs(Red.u8(s)).utf8) } else { out.append(contentsOf: s) }
    }
    while i < b.count {
      if b[i] == 0x3C, i + 1 < b.count, Red.isNm(b[i + 1]), b[i + 1] != 0x2D {
        fl(i)
        let ne = Red.skip(b, i + 1, Red.isNm), q = Red.u8(b[(i + 1)..<ne]), te = Red.skip(b, ne) { $0 != 0x3E && $0 != 0x3C }
        let sc = te < b.count && b[te] == 0x3E && te > ne && b[te - 1] == 0x2F, at = b[ne..<(sc ? te - 1 : te)]
        out.append(contentsOf: b[i..<ne])
        if at.contains(0x3D) { out.append(contentsOf: redactAttrs(Red.u8(at)).utf8) } else { out.append(contentsOf: at) }
        if sc { out.append(0x2F) }
        if te == b.count || b[te] != 0x3E { (i, run) = (te, te) }
        else {
          out.append(0x3E)
          (i, run) = (te + 1, te + 1)
          if !sc, isSens(q.split(separator: ":").last.map(String.init) ?? q) {
            let cl = Red.closeIdx(b, q, i)
            if cl > i { out.append(contentsOf: Red.rB) }
            (i, run) = (cl, cl)
          }
        }
      } else { i += 1 }
    }
    fl(b.count)
    return Red.u8(out)
  }
  func redactAttrs(_ raw: String) -> String {
    let re = /([^\s=\/]+)(?:\s*=\s*(?:"([^"]*)"?|'([^']*)'?|([^\s]*)))?/
    let sens = raw.matches(of: re).contains {
      let k = String($0.output.1).lowercased()
      return (k == "name" || k == "id") && ($0.output.2 ?? $0.output.3 ?? $0.output.4).map { isSens(String($0)) } == true
    }
    return raw.replacing(re) { m in
      let k = String(m.output.1), lo = k.lowercased()
      guard let vs = m.output.2 ?? m.output.3 ?? m.output.4 else { return String(m.output.0) }
      let v = String(vs), r = (isSens(k) || (sens && (lo == "value" || lo == "content"))) ? Red.R : (v.contains("=") ? redactURLs(v) : v)
      return r == v ? String(m.output.0) : String(m.output.0[..<vs.startIndex]) + r + String(m.output.0[vs.endIndex...])
    }
  }
  func redactMultipart(_ text: String) -> String {
    var sens = false, bd = false, em = false
    return text.components(separatedBy: "\n").compactMap { line -> String? in
      if line.hasPrefix("--") {
        (sens, bd) = (false, false)
        return line
      }
      if !bd {
        let lo = line.lowercased()
        if lo.hasPrefix("content-disposition"), let r = lo.range(of: " name=") ?? lo.range(of: ";name=") {
          sens = sens || isSens(String(lo[r.upperBound...].drop(while: { $0 == "\"" }).prefix { !["\"", ";", "\r"].contains($0) }))
        }
        if S.trim(line).isEmpty { (bd, em) = (true, false) }
        return line
      }
      guard sens else { return line }
      guard !em else { return nil }
      em = true
      return Red.R + (line.hasSuffix("\r") ? "\r" : "")
    }.joined(separator: "\n")
  }
}
