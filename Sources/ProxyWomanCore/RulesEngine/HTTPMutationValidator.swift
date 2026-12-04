import Foundation

public enum BodyEncodingChoice: Sendable, Hashable, Codable { case unchanged, retainEncodedBytes, removeEncoding }
struct HTTPBodyDescriptor: Equatable {
  var length: Int64?
  var complete: Bool, changed: Bool, encodingChoice: BodyEncodingChoice = .unchanged, trailers: [HF] = []
}
public struct HTTPMutationError: Sendable, Error, Equatable {
  public enum Code: String, Sendable, Equatable {
    case invalidHeaderName, invalidHeaderValue, protectedHeader, nominatedHeader, headerBlockTooLarge, tooManyHeaderFields
    case invalidMethod, connectNotAllowed, invalidScheme, invalidHost, userinfoNotAllowed, fragmentNotAllowed
    case invalidPort, invalidPath, invalidStatus, invalidReason, invalidContentLength, invalidFraming, bodyIncomplete, encodingChoiceRequired, messageKindMismatch
  }
  public enum Field: Sendable, Equatable {
    case message, method, scheme, host, port, path, status, reason, headers, trailers, body, contentLength, contentEncoding
    case header(name: String), headerValue(name: String), trailer(name: String)
  }
  var code: Code, field: Field
}
func mutErr(_ c: MutErr.Code, _ f: MutErr.Field) -> MutErr { .init(code: c, field: f) }
private func chk(_ ok: Bool, _ c: MutErr.Code, _ f: MutErr.Field) throws { if !ok { throw mutErr(c, f) } }
private let protH: Set<String> = ["host", "connection", "proxy-connection", "keep-alive", "upgrade", "te", "transfer-encoding", "content-length", "trailer", "expect"]
private let integH: Set<String> = ["content-md5", "digest", "content-digest", "repr-digest"]
private let tokEx: Set<UInt8> = [33, 35, 36, 37, 38, 39, 42, 43, 45, 46, 94, 95, 96, 124, 126]
private func isProt(_ lo: String, _ upg: Bool) -> Bool { lo.hasPrefix(":") || protH.contains(lo) || lo.hasPrefix("proxy-") || (upg && lo.hasPrefix("sec-websocket-")) }
private func charge(_ n: Int, _ bytes: inout Int, _ lim: Int, _ f: MutErr.Field) throws {
  let (nxt, ov) = bytes.addingReportingOverflow(n)
  try chk(!ov && nxt <= lim, .headerBlockTooLarge, f)
  bytes = nxt
}
private func connTokens(_ hs: [HF]) -> Set<String> { Set(hs.values(for: "Connection").flatMap { $0.split(separator: ",").map { $0.trimWS.lo } }.filter { !$0.isEmpty }) }
enum HTTPMutationValidator {
  struct NormMsg: Equatable { var head: Head, trailers: [HF] }
  static func chkEdits(_ ops: [HeaderEdit], _ orig: [HF] = [], _ upg: Bool = false) throws {
    let nom = connTokens(orig), u = upg || isUpgradeCandidate(orig)
    for op in ops {
      let n = op.name
      if n.isEmpty {
        if case .append = op { throw mutErr(.invalidHeaderName, .header(name: n)) }
        if case .addIfMissing = op { throw mutErr(.invalidHeaderName, .header(name: n)) }
      } else {
        let lo = n.lo, f = MutErr.Field.header(name: n)
        try chk(!lo.hasPrefix(":"), .protectedHeader, f)
        try chk(isToken(n), .invalidHeaderName, f)
        try chk(!isProt(lo, u), .protectedHeader, f)
        try chk(!nom.contains(lo), .nominatedHeader, f)
      }
      if let v = op.value { try chk(okVal(v), .invalidHeaderValue, .headerValue(name: n)) }
    }
  }
  static func validateEdit(original orig: Head, edited ed: Head, body: HTTPBodyDescriptor, upgradeCandidate: Bool = false, limits lim: Lim = Lim()) throws {
    switch (orig, ed) {
    case (.request, .request), (.response, .response): break
    default: throw mutErr(.messageKindMismatch, .message)
    }
    let oh = orig.headers, eh = ed.headers, nom = connTokens(oh), upg = upgradeCandidate || isUpgradeCandidate(oh)
    var seen = Set<String>()
    for f in oh + eh {
      let lo = f.name.lo
      guard (isProt(lo, upg) || nom.contains(lo)), seen.insert(lo).inserted else { continue }
      guard oh.values(for: lo) == eh.values(for: lo) else {
        let sp = eh.first { $0.name.lo == lo }?.name ?? f.name
        throw mutErr((nom.contains(lo) && !isProt(lo, upg)) ? .nominatedHeader : .protectedHeader, .header(name: sp))
      }
    }
    try validate(head: ed, body: body, limits: lim)
  }
  static func validateBodyEdit(original orig: Head, edited ed: Head, body: HTTPBodyDescriptor, limits lim: Lim) throws {
    try validateBreakpointHeadBudget(ed, limits: lim)
    let fr: Set<String> = ["content-length", "transfer-encoding", "trailer"]
    try validateEdit(original: orig, edited: ed.withHeaders(ed.headers.filter { !fr.contains($0.name.lo) } + orig.headers.filter { fr.contains($0.name.lo) }), body: body, limits: lim)
  }
  static func validate(head: Head, body: HTTPBodyDescriptor, limits lim: Lim = Lim()) throws {
    let hs = head.headers
    switch head {
    case .request(let t, _):
      try chk(isToken(t.method), .invalidMethod, .method)
      try chk(t.method.uppercased() != "CONNECT", .connectNotAllowed, .method)
      try chk(["http", "https"].contains(t.scheme.lo), .invalidScheme, .scheme)
      if let e = hostErr(t.host) { throw e }
      try chk((1...65_535).contains(t.port), .invalidPort, .port)
      if let e = pathErr(t.pathAndQuery, t.method) { throw e }
    case .response(let s, let r, _):
      try chk((200...599).contains(s), .invalidStatus, .status)
      if let r { try chk(okVal(r), .invalidReason, .reason) }
    }
    try chkBlock(hs, false, lim)
    for f in hs where f.name.lo == "connection" {
      for x in f.value.splits(",") { try chk(isToken(x.trimWS), .invalidHeaderValue, .headerValue(name: f.name)) }
    }
    let lens = hs.values(for: "Content-Length").flatMap { $0.splits(",").map(\.trimWS) }
    for l in lens { try chk(!l.isEmpty && l.utf8.allSatisfy(isDigit) && UInt64(l) != nil && l == lens.first, .invalidContentLength, .contentLength) }
    try chk(lens.isEmpty || hs.values(for: "Transfer-Encoding").isEmpty, .invalidFraming, .contentLength)
    if let len = body.length { try chk(len >= 0, .invalidContentLength, .body) }
    try chk(!body.changed || body.complete, .bodyIncomplete, .body)
    try chkBlock(body.trailers, true, lim)
  }
  static func validateBreakpointHeadBudget(_ head: Head, limits lim: Lim = Lim()) throws {
    var n = 0
    let meta = switch head {
    case .request(let t, _): [t.scheme, t.host, String(t.port), t.method, t.pathAndQuery]
    case .response(let s, let r, _): [String(s), r ?? ""]
    }
    for v in meta { try charge(v.u8n, &n, lim.headerBytes, .headers) }
    try chkBlock(head.headers, false, lim, n)
  }
  static func normalize(head: Head, body: HTTPBodyDescriptor, limits lim: Lim = Lim()) throws -> NormMsg {
    guard body.changed else {
      try validate(head: head, body: body, limits: lim)
      return .init(head: head, trailers: body.trailers)
    }
    try chk(!(body.encodingChoice == .unchanged && head.headers.contains { $0.name.lo == "content-encoding" && BCodec.hasRealEncoding($0.value) }), .encodingChoiceRequired, .contentEncoding)
    var drop = integH.union(["trailer", "content-length", "transfer-encoding"])
    if case .response = head { drop.insert("etag") }
    if body.encodingChoice == .removeEncoding { drop.insert("content-encoding") }
    let norm = head.withHeaders(head.headers.filter { !drop.contains($0.name.lo) })
    var settled = body
    settled.trailers = []
    try validate(head: norm, body: settled, limits: lim)
    return .init(head: norm, trailers: [])
  }
  static func isUpgradeCandidate(_ hs: [HF]) -> Bool { connTokens(hs).contains("upgrade") && !hs.values(for: "Upgrade").isEmpty }
  static func guardCheck(_ hs: [HF]) -> (String) -> Bool {
    let nom = connTokens(hs), upg = isUpgradeCandidate(hs)
    return { isProt($0.lo, upg) || nom.contains($0.lo) }
  }
  static func isToken(_ t: String) -> Bool { !t.isEmpty && t.utf8.allSatisfy { isDigit($0) || isAlpha($0) || tokEx.contains($0) } }
  static func okVal(_ t: String) -> Bool { t.utf8.allSatisfy { $0 == 9 || ($0 >= 32 && $0 != 127) } }
  static func chkBlock(_ fs: [HF], _ trailers: Bool = false, _ lim: Lim, _ initB: Int = 0) throws {
    var bytes = initB, cnt = 0
    let bf: MutErr.Field = trailers ? .trailers : .headers
    for f in fs {
      func fErr(_ c: MutErr.Code, val: Bool = false) -> MutErr { mutErr(c, trailers ? .trailer(name: f.name) : (val ? .headerValue(name: f.name) : .header(name: f.name))) }
      try req(!f.name.hasPrefix(":"), fErr(.protectedHeader))
      try req(isToken(f.name), fErr(.invalidHeaderName))
      try req(okVal(f.value), fErr(.invalidHeaderValue, val: true))
      let lo = f.name.lo
      if trailers { try req(!protH.contains(lo) && !lo.hasPrefix("proxy-"), fErr(.protectedHeader)) }
      cnt += 1
      try chk(cnt <= lim.headerFields, .tooManyHeaderFields, bf)
      for sz in [f.name.u8n, f.value.u8n, 32] { try charge(sz, &bytes, lim.headerBytes, bf) }
    }
  }
  static func hostErr(_ host: String) -> MutErr? {
    guard !host.isEmpty else { return mutErr(.invalidHost, .host) }
    if host.contains("@") { return mutErr(.userinfoNotAllowed, .host) }
    if host.contains("#") { return mutErr(.fragmentNotAllowed, .host) }
    if host.contains(":") || host.contains("[") {
      var addr = in6_addr()
      return inet_pton(AF_INET6, host.unbracket, &addr) == 1 ? nil : mutErr(.invalidHost, .host)
    }
    return host.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_" } ? nil : mutErr(.invalidHost, .host)
  }
  static func pathErr(_ p: String, _ method: String) -> MutErr? {
    if method.uppercased() == "OPTIONS", p == "*" { return nil }
    if p.contains("#") { return mutErr(.fragmentNotAllowed, .path) }
    return p.hasPrefix("/") && !p.utf8.contains { $0 <= 32 || $0 == 127 } ? nil : mutErr(.invalidPath, .path)
  }
}
enum RequestRouting {
  static func target(original orig: Target, decision dec: ReqDec) throws -> Target {
    guard case .remote(let r) = dec.route else { return orig }
    if case .preserve = r.path { try chk(orig.pathAndQuery != "*", .invalidPath, .path) }
    let t = r.target(applyingTo: orig)
    try MutVal.validate(head: .request(t, headers: []), body: .init(length: nil, complete: true, changed: false))
    return t
  }
  static func sanitizedHeaders(_ hs: [HF], from orig: Target, to target: Target, preserveCredentials: Bool, explicitCredentialFields exp: [HF] = []) -> [HF] {
    let a = normalized(orig), b = normalized(target)
    guard a != b else { return hs }
    let creds: Set<String> = ["authorization", "cookie", "origin", "referer"]
    var drop: Set<String> = ["host", "proxy-authorization"]
    if !(a.scheme == b.scheme && a.host == b.host && a.port == b.port), !preserveCredentials { drop.formUnion(creds) }
    return hs.filter { f in
      let n = f.name.lo
      return !drop.contains(n) || (creds.contains(n) && exp.contains { $0.name.lo == n && $0.value == f.value })
    }
  }
  static func normalized(_ t: Target) -> Target { .init(scheme: t.scheme.lo, host: t.host.unbracket.lo, port: t.port, method: t.method, pathAndQuery: t.pathAndQuery) }
}
enum NoCaching {
  static let requestEdits: [HeaderEdit] = [.remove(name: "If-None-Match"), .remove(name: "If-Modified-Since"), .set(name: "Cache-Control", value: "no-cache"), .set(name: "Pragma", value: "no-cache")]
  static let responseEdits: [HeaderEdit] = [.remove(name: "ETag"), .remove(name: "Last-Modified"), .remove(name: "Expires"), .set(name: "Cache-Control", value: "no-cache, no-store"), .set(name: "Expires", value: "0")]
  static func apply(_ hs: [HF], direction d: RDir, status: Int? = nil, upgradeCandidate: Bool, limits lim: Lim = Lim()) throws -> [HF] {
    if upgradeCandidate || (d == .response && status == 101) { return hs }
    let edits = d == .request ? requestEdits : responseEdits
    try MutVal.chkEdits(edits, hs)
    let res = hs.applying(edits, RxAl(), .shared).headers
    try MutVal.chkBlock(res, false, lim)
    return res
  }
}
