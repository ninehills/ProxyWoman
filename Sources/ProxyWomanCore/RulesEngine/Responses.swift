import Foundation

private let httpReasons: [Int: String] = [
  200: "OK", 201: "Created", 202: "Accepted", 203: "Non-Authoritative Information", 204: "No Content",
  205: "Reset Content", 206: "Partial Content", 300: "Multiple Choices", 301: "Moved Permanently", 302: "Found",
  303: "See Other", 304: "Not Modified", 307: "Temporary Redirect", 308: "Permanent Redirect",
  400: "Bad Request", 401: "Unauthorized", 402: "Payment Required", 403: "Forbidden", 404: "Not Found",
  405: "Method Not Allowed", 406: "Not Acceptable", 407: "Proxy Authentication Required", 408: "Request Timeout",
  409: "Conflict", 410: "Gone", 411: "Length Required", 412: "Precondition Failed", 413: "Content Too Large",
  414: "URI Too Long", 415: "Unsupported Media Type", 416: "Range Not Satisfiable", 417: "Expectation Failed",
  418: "I'm a teapot", 421: "Misdirected Request", 422: "Unprocessable Content", 425: "Too Early",
  426: "Upgrade Required", 428: "Precondition Required", 429: "Too Many Requests",
  431: "Request Header Fields Too Large", 451: "Unavailable For Legal Reasons",
  500: "Internal Server Error", 501: "Not Implemented", 502: "Bad Gateway", 503: "Service Unavailable",
  504: "Gateway Timeout", 505: "HTTP Version Not Supported",
]
private let hwForb: Set<String> = ["transfer-encoding", "connection", "keep-alive", "proxy-connection", "te", "trailer", "upgrade"]
private let gifBytes: [UInt8] = [71, 73, 70, 56, 57, 97, 1, 0, 1, 0, 128, 0, 0, 0, 0, 0, 255, 255, 255, 33, 249, 4, 1, 0, 0, 0, 0, 44, 0, 0, 0, 0, 1, 0, 1, 0, 0, 2, 2, 68, 1, 0, 59]
private let digestDef = #"Digest realm="ProxyWoman", qop="auth", nonce="dcd98b7102dd2f0e8b11d0f600bfb0c093", opaque="5ccc069c403ebaf9f0171e9517f40e41""#
private let mockDrop: Set<String> = ["connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "proxy-connection", "te", "trailer", "transfer-encoding", "upgrade", "content-length"]
private let mimeU8: [String: String] = [
  "html": "text/html", "htm": "text/html", "css": "text/css", "js": "text/javascript", "mjs": "text/javascript",
  "json": "application/json", "map": "application/json", "txt": "text/plain", "xml": "application/xml", "csv": "text/csv", "md": "text/markdown",
]
private let mimeRaw: [String: String] = [
  "svg": "image/svg+xml", "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif",
  "webp": "image/webp", "avif": "image/avif", "ico": "image/x-icon", "bmp": "image/bmp", "woff": "font/woff",
  "woff2": "font/woff2", "ttf": "font/ttf", "otf": "font/otf", "wasm": "application/wasm", "pdf": "application/pdf",
  "mp4": "video/mp4", "webm": "video/webm", "mp3": "audio/mpeg", "wav": "audio/wav", "zip": "application/zip",
]
public enum CloseMode: String, Sendable, Codable, CaseIterable { case graceful, reset }
struct GeneratedResponse: Equatable {
  enum Kind: Equatable { case handwritten, preset(PresetResponse.Preset) }
  var status: Int, reason: String, headers: [HF], body: Data, kind: Kind
  var clientHeaders: [HF] {
    let isCL: (HF) -> Bool = { $0.name.lo == "content-length" }
    if (100..<200).contains(status) || status == 204 { return headers.filter { !isCL($0) } }
    let len = String(body.count)
    guard let first = headers.firstIndex(where: isCL) else { return headers + [HF("Content-Length", len)] }
    return headers.enumerated().compactMap { $0 == first ? HF($1.name, len) : (isCL($1) ? nil : $1) }
  }
  static func reasonText(for status: Int) -> String { httpReasons[status] ?? "" }
}
public struct HandwrittenResponse: Sendable, Codable, Hashable { var text: String }
enum HWError: Error, Equatable {
  case empty, tooLarge, badStatusLine, unsupportedVersion, invalidStatus
  case invalidHeader(line: Int), forbHeader(name: String), noBody
}
enum HWWarning: Equatable { case contentLengthCorrected, clAdded }
extension HandwrittenResponse {
  func parse(limits lim: Lim = Lim()) -> Result<(response: GenResp, warnings: [HWWarning]), HWError> {
    typealias E = HWError
    do {
      let b = Array(text.utf8)
      try req(!b.isEmpty, E.empty)
      try req(b.count <= lim.handwrittenResponseBytes, E.tooLarge)
      var pos = 0, ln = 0
      func nextLine() -> ArraySlice<UInt8>? {
        guard pos < b.count else { return nil }
        let st = pos
        while pos < b.count, b[pos] != 10 { pos += 1 }
        let l = b[st..<pos]
        (pos, ln) = (min(pos + 1, b.count), ln + 1)
        return l.last == 13 ? l.dropLast() : l
      }
      guard let sl = nextLine() else { throw E.empty }
      try req(sl.starts(with: "HTTP/".utf8), E.badStatusLine)
      let vEnd = sl.firstIndex(of: 32) ?? sl.endIndex
      try req(sl[sl.startIndex..<vEnd].elementsEqual("HTTP/1.1".utf8), E.unsupportedVersion)
      let cs = vEnd + 1, after = cs + 3
      guard vEnd < sl.endIndex, after <= sl.endIndex, let status = wholeU8(sl[cs..<after], 3), after == sl.endIndex || sl[after] == 32 else { throw E.badStatusLine }
      try req((200...599).contains(status), E.invalidStatus)
      let reason = bTrim(u8Str(after < sl.endIndex ? sl[(after + 1)...] : sl[sl.endIndex...]))
      try req(MutVal.okVal(reason), E.badStatusLine)
      var hs: [HF] = [], body = Data()
      while let l = nextLine() {
        if l.isEmpty {
          body = Data(b[pos...])
          break
        }
        guard let col = l.firstIndex(of: 58) else { throw E.invalidHeader(line: ln) }
        let nm = u8Str(l[..<col]), val = bTrim(u8Str(l[(col + 1)...]))
        try req(MutVal.isToken(nm) && MutVal.okVal(val), E.invalidHeader(line: ln))
        try req(!hwForb.contains(bLow(nm)), E.forbHeader(name: nm))
        hs.append(HF(nm, val))
      }
      let bodyless = status == 204 || status == 304
      try req(!(bodyless && !body.isEmpty) && !(status == 204 && hs.contains { bLow($0.name) == "content-length" }), E.noBody)
      var warns: [HWWarning] = []
      if !bodyless {
        let act = String(body.count), hits = hs.indices.filter { bLow(hs[$0].name) == "content-length" }
        if let f = hits.first {
          if hits.count > 1 || !bEq(hs[f].value, act) {
            warns.append(.contentLengthCorrected)
            hs[f].value = act
            for i in hits.dropFirst().reversed() { hs.remove(at: i) }
          }
        } else {
          warns.append(.clAdded)
          hs.append(HF("Content-Length", act))
        }
      }
      return .success((.init(status: status, reason: reason.isEmpty ? GenResp.reasonText(for: status) : reason, headers: hs, body: body, kind: .handwritten), warns))
    } catch let e as E { return .failure(e) } catch { fatalError() }
  }
}
public struct PresetResponse: Sendable, Codable, Hashable {
  public enum Preset: String, Sendable, Codable, CaseIterable {
    case emptyHTML200, gif200, noContent204
    case movedPermanently301, found302, seeOther303, notModified304, temporaryRedirect307, permanentRedirect308
    case badRequest400, unauthorized401, forbidden403, notFound404, proxyAuthRequired407, tooManyRequests429
    case internalError500, serviceUnavailable503, transparentPixel200, digestAuth401, unreachable502
  }
  enum BuildError: Error, Equatable { case needLoc, badLoc, badField }
  var preset: Preset, body: String? = nil, location: String? = nil, challenge: String? = nil
  var requiresLocation: Bool { [.movedPermanently301, .found302, .seeOther303, .temporaryRedirect307, .permanentRedirect308].contains(preset) }
  var acceptsBody: Bool { !requiresLocation && preset != .noContent204 && preset != .notModified304 }
  func build() -> Result<GenResp, BuildError> {
    var hs: [HF] = [], b = Data()
    if requiresLocation {
      guard let location, !location.utf8.allSatisfy({ $0 == 32 || $0 == 9 }) else { return .failure(.needLoc) }
      guard MutVal.okVal(location) else { return .failure(.badLoc) }
      hs = [HF("Location", location), HF("Content-Length", "0")]
    } else if !acceptsBody {
      if let t = body, !t.isEmpty { return .failure(.badField) }
    } else {
      let isGif = preset == .gif200 || preset == .transparentPixel200
      let ct = preset == .emptyHTML200 ? "text/html; charset=utf-8" : isGif ? "image/gif" : "text/plain; charset=utf-8"
      if let t = body, !t.isEmpty { b = Data(t.utf8) } else if isGif { b = Data(gifBytes) }
      hs = [HF("Content-Type", ct), HF("Content-Length", String(b.count))]
      if preset == .transparentPixel200 { hs.append(HF("Cache-Control", "no-store")) }
      if [.unauthorized401, .digestAuth401, .proxyAuthRequired407].contains(preset) {
        var v = preset == .digestAuth401 ? digestDef : #"Basic realm="ProxyWoman""#
        if let c = challenge, !c.isEmpty {
          guard MutVal.okVal(c) else { return .failure(.badField) }
          v = c
        }
        hs.append(HF(preset == .proxyAuthRequired407 ? "Proxy-Authenticate" : "WWW-Authenticate", v))
      }
    }
    let code = Int(preset.rawValue.suffix(3))!
    return .success(.init(status: code, reason: GenResp.reasonText(for: code), headers: hs, body: b, kind: .preset(preset)))
  }
}
public enum MockBlockReason: String, Error, Sendable, Equatable, CaseIterable {
  case tunnel, noResponse, upgrade, statusNotMockable, bodyTruncated, bodyIncomplete, bodyTooLarge
}
struct ResponseMockSource: Equatable { var status: Int, headers: [HF], body: HTTPBodySlice?, size: Int64, displayName: String }
enum ResponseMockExtractor {
  static func extract(from flow: Flow, limits lim: Lim = Lim()) -> Result<ResponseMockSource, MockBlockReason> {
    typealias R = MockBlockReason
    do {
      try req(flow.method.uppercased() != "CONNECT" && flow.state != .tunnel, R.tunnel)
      let p: (Int, [HF], HTTPBodySlice?, HTTPBodyState, UInt64, HTTPTransferState)
      if let s = flow.messages[.downstreamResponse] ?? flow.messages[.generatedResponse] {
        guard let c = s.status else { throw R.noResponse }
        p = (c, s.headers, s.body, s.bodyState, s.observedBytes, s.transferState)
      } else if flow.messages.isEmpty, let c = flow.statusCode {
        p = (c, flow.responseHeaders, flow.responseBody.map { .init(ref: $0, offset: 0, count: $0.size) },
          flow.responseBodyTruncated ? .truncated : .complete, UInt64(max(0, flow.bytesReceived)), flow.state == .completed ? .finished : .failed)
      } else { throw R.noResponse }
      try req(p.0 != 101, R.upgrade)
      try req((200...599).contains(p.0), R.statusNotMockable)
      try req(p.3 != .truncated, R.bodyTruncated)
      let kept = Int64(p.2?.count ?? 0)
      try req(p.3 == .complete && p.5 == .finished && p.4 <= UInt64(Int64.max) && Int64(p.4) == kept, R.bodyIncomplete)
      try req(kept <= Int64(lim.assetFileBytes), R.bodyTooLarge)
      let hs = p.1.filter { !mockDrop.contains($0.name.lo) && (try? MutVal.chkEdits([.append(name: $0.name, value: $0.value)], p.1)) != nil }
      return .success(.init(status: p.0, headers: hs, body: kept > 0 ? p.2 : nil, size: kept, displayName: "response-body.bin"))
    } catch let r as R { return .failure(r) } catch { fatalError() }
  }
}
enum MIMETypes {
  static let fallback = "application/octet-stream"
  static func contentType(forFileName name: String) -> String {
    guard let dot = name.utf8.lastIndex(of: 46) else { return fallback }
    let ext = name.utf8[name.utf8.index(after: dot)...]
    guard !ext.isEmpty, ext.count <= 8, ext.allSatisfy({ $0 < 128 }) else { return fallback }
    let k = u8Str(ext.map(asciiLo))
    return mimeU8[k].map { $0 + "; charset=utf-8" } ?? mimeRaw[k] ?? fallback
  }
}
