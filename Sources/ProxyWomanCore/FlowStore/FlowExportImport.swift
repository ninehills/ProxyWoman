import Foundation
struct JBox: Encodable {
  let v: any Encodable
  func encode(to e: Encoder) throws { try v.encode(to: e) }
}
struct FSJObj: Encodable, ExpressibleByDictionaryLiteral {
  var d: [String: JBox]
  init(dictionaryLiteral ps: (String, (any Encodable)?)...) { d = Dictionary(uniqueKeysWithValues: ps.compactMap { k, v in v.map { (k, JBox(v: $0)) } }) }
  func encode(to e: Encoder) throws { try d.encode(to: e) }
}
typealias WebSocketHARSummary = FSJObj
func jo(_ o: FSJObj) -> FSJObj { o }
func jn(_ v: (some Encodable)?) -> JBox { JBox(v: v) }
let utcISO = Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: TimeZone(secondsFromGMT: 0)!)
let wsWireDom = "observedDecryptedPostHTTPIncludingFrameAndMask", wsAppDom = "decodedTextBinaryExcludingControl"
func isoEnc(_ fmt: JSONEncoder.OutputFormatting = []) -> JSONEncoder {
  let e = JSONEncoder()
  (e.outputFormatting, e.dateEncodingStrategy) = (fmt, .custom {
    var c = $1.singleValueContainer()
    try c.encode(utcISO.format($0))
  })
  return e
}
enum HARExporter {
  static func export(_ fs: [Flow], creatorName cn: String, creatorVersion cv: String, webSocketSummaryForFlow ws: (Flow) -> WebSocketHARSummary? = { _ in nil },
    includeHidden inc: Bool = false, decodeBody dec: (_ data: Data, _ contentEncoding: String?) -> Data? = { _, _ in nil }) throws -> Data {
    let es = fs.filter { (inc || !$0.isHidden) && $0.method != "CONNECT" && $0.state != .tunnel }.map { entry($0, ws($0), dec) }
    return try isoEnc([.prettyPrinted, .sortedKeys]).encode(jo(["log": jo(["version": "1.2", "creator": jo(["name": cn, "version": cv]), "entries": es])]))
  }
  static func entry(_ f: Flow, _ ws: WebSocketHARSummary?, _ dec: (Data, String?) -> Data?) -> FSJObj {
    let tm = (f.duration ?? 0) * 1000, hs = !f.messages.isEmpty, bad = "body unreadable", tr = f.transport, mp = MessageParsing.self
    func ct(_ h: [Hdr]) -> String { h.value(for: "content-type") ?? "" }
    var un: Set<MsgBound> = []
    let rs = f.clientVisibleMessage(.request), ar = rs?.target != nil ? rs : nil, ss = f.clientVisibleMessage(.response)
    let t = ar?.target, rh = ar?.headers ?? f.requestHeaders, rb = body(ar?.body, ar == nil ? f.requestBody : nil)
    if let ar, rb.1 { un.insert(ar.boundary) }
    let post: FSJObj? = rb.0.isEmpty && !rb.1 ? nil : ["mimeType": ct(rh), "text": rb.0.utf8 ?? rb.0.base64EncodedString(), "comment": rb.1 ? bad : nil]
    let req: FSJObj = ["method": t?.method ?? f.method, "url": t?.url ?? f.url, "httpVersion": (ar != nil ? ar!.wireVersion : tr.downstreamRequest)?.rawValue ?? "",
      "cookies": mp.requestCookies(rh), "headers": rh, "queryString": mp.queryItems(path: t?.pathAndQuery ?? f.path),
      "postData": post, "headersSize": -1, "bodySize": ar.map { Int(clamping: $0.observedBytes) } ?? rb.0.count]
    let sh = hs ? (ss?.headers ?? []) : f.responseHeaders, sb = body(ss?.body, hs ? nil : f.responseBody)
    if sb.1, let ss { un.insert(ss.boundary) }
    let dc = sh.value(for: "content-encoding").flatMap { dec(sb.0, $0) }, bd = dc ?? sb.0, tx = bd.utf8
    let cnt: FSJObj = ["size": bd.count, "mimeType": ct(sh), "text": tx ?? bd.base64EncodedString(),
      "compression": dc.map { sb.0.count - $0.count }, "encoding": tx == nil ? "base64" : nil, "comment": sb.1 ? bad : nil]
    let resp: FSJObj = ["status": hs ? (ss?.status ?? 0) : (f.statusCode ?? 0), "statusText": hs ? (ss?.reason ?? "") : (f.statusReason ?? ""),
      "httpVersion": (hs ? ss?.wireVersion : tr.downstreamResponse)?.rawValue ?? "",
      "cookies": mp.responseCookies(sh).map { NameValue(name: $0.name, value: $0.value) }, "headers": sh, "content": cnt,
      "redirectURL": sh.value(for: "location") ?? "", "headersSize": -1, "bodySize": hs ? Int(clamping: ss?.observedBytes ?? 0) : sb.0.count]
    let bs: [String: FSJObj]? = hs ? Dictionary(uniqueKeysWithValues: f.messages.map { k, s in
      (k.rawValue, ["wireVersion": s.wireVersion, "streamID": s.streamID, "transferState": s.transferState, "bodyState": s.bodyState, "observedBytes": s.observedBytes,
        "bodyBytes": s.body?.count, "method": s.target?.method, "url": s.target?.url, "status": s.status, "trailers": s.trailers.isEmpty ? nil : s.trailers, "bodyReadFailed": un.contains(k) ? true : nil])
    }) : nil
    let ext: FSJObj = ["upstreamRequestVersion": tr.upstreamRequest, "upstreamResponseVersion": tr.upstreamResponse, "downstreamStreamID": tr.downstreamStreamID, "upstreamStreamID": tr.upstreamStreamID,
      "requestTrailers": f.requestTrailers, "responseTrailers": f.responseTrailers, "provenance": prov(f.provenance, f), "boundaries": bs, "mark": f.displayMark.map(mark)]
    return ["startedDateTime": utcISO.format(f.startedAt), "time": tm, "request": req, "response": resp, "cache": jo([:]),
      "timings": jo(["send": 0.0, "wait": tm, "receive": 0.0]), "_proxywoman": ext, "_proxywomanWebSocket": ws, "comment": f.comment]
  }
  static func mark(_ m: FlowMark) -> FSJObj {
    let (src, run, rid, rn): (String, UUID?, UUID?, String?) = switch m.source { case .manual: ("manual", nil, nil, nil) case .rule(let id, let n): ("rule", nil, id, n) case .execute(let r, let id, let n): ("execute", r, id, n) }
    return ["background": m.background, "foreground": m.foreground, "text": m.text, "source": src, "runID": run, "ruleID": rid, "ruleName": rn]
  }
  static func prov(_ v: FlowProvenance, _ f: Flow) -> FSJObj {
    let ex: FSJObj? = f.execute.map { ["runID": $0.runID, "ruleIDs": $0.matches.ruleIDs, "modified": f.executeOverlay != nil] }
    guard v.isKnown else { return ["known": false, "execute": ex] }
    let cp: (UUID, Int?, MsgBound?)? = if case .compose(let s, let id, let b) = v.source { (s, id, b) } else { nil }
    let m = v.ruleMatches, t = v.tools, r = t.repeatRun
    return ["known": true, "execute": ex, "rulesModified": v.rulesModified ? true : nil, "source": cp != nil ? "compose" : "passive", "virtualClient": cp != nil ? true : nil,
      "composeSendID": cp?.0, "composeSourceFlowID": cp?.1, "composeSourceBoundary": cp?.2, "ruleRevision": m?.revision, "ruleIDs": m?.ruleIDs,
      "ruleMatchTotal": m?.total, "ruleMatchOmitted": m?.omitted, "ruleOutcomes": m?.outcomes.map { jo(["ruleID": $0.ruleID, "code": $0.code]) },
      "generatedResponse": v.generatedResponse.map { jo(["assetID": $0.assetID, "size": $0.size]) }, "rulesDisabled": v.rulesDisabled ? true : nil,
      "trafficTools": t.isEmpty ? nil : jo(["blockedByEntry": t.blockedByEntry, "noCaching": t.noCaching ? true : nil, "networkCondition": t.networkCondition,
        "repeatRunID": r?.runID, "repeatIndex": r?.index, "repeatTotal": r?.total])]
  }
  static func body(_ sl: HTTPBodySlice?, _ ref: BodyRef?) -> (Data, Bool) { (try? sl.map { $0.count > 0 ? try $0.load() : Data() } ?? ref?.load() ?? Data()).map { ($0, false) } ?? (Data(), true) }
}
enum HARImporter {
  struct ImportError: Error, Equatable, LocalizedError {
    var message: String
    var errorDescription: String? { message }
  }
  struct Entry: Equatable {
    var startedAt: Date, duration: TimeInterval?, method, scheme, host, path: String, port: Int
    var requestHeaders, responseHeaders: [Hdr], requestBody, responseBody: Data?, statusCode: Int?, statusReason, comment: String?
  }
  static func parse(_ d: Data) throws -> [Entry] { do { return try JSONDecoder().decode(RF.self, from: d).log.entries.compactMap(row) } catch { throw ImportError(message: "not a HAR file (\(error.localizedDescription))") } }
  @discardableResult static func add(_ es: [Entry], to st: FlowStore) -> Int {
    for e in es {
      let t = e.startedAt, rq = e.requestBody, rs = e.responseBody, rb = rq.map(st.makeManagedBody), sb = rs.map(st.makeManagedBody)
      st.begin { Flow(id: $0, startedAt: t, scheme: e.scheme, method: e.method, host: e.host, port: e.port, path: e.path, requestHeaders: e.requestHeaders,
        completedAt: e.duration.map { t.addingTimeInterval($0) } ?? t, responseHeaders: e.responseHeaders, requestBody: rb, responseBody: sb,
        statusCode: e.statusCode, statusReason: e.statusReason, comment: e.comment, state: e.statusCode == nil ? .failed("no response in HAR") : .completed,
        bytesSent: rq?.count ?? 0, bytesReceived: rs?.count ?? 0) }
    }
    return es.count
  }
  static func row(_ r: RE) -> Entry? {
    let rq = r.request, rs = r.response
    guard let c = URLComponents(string: rq.url), let sc = c.scheme?.lc, sc == "http" || sc == "https", let h = c.host, !h.isEmpty else { return nil }
    func ne(_ s: String?) -> String? { s.flatMap { $0.isEmpty ? nil : $0 } }
    let ep = c.percentEncodedPath, p = (ep.isEmpty ? "/" : ep) + (c.percentEncodedQuery.map { "?\($0)" } ?? ""), st = rs?.status ?? 0
    return Entry(startedAt: (try? utcISO.parse(r.startedDateTime)) ?? (try? Date.ISO8601FormatStyle().parse(r.startedDateTime)) ?? Date(),
      duration: r.time.flatMap { $0 >= 0 ? $0 / 1000 : nil }, method: rq.method.uppercased(), scheme: sc, host: h, path: p, port: c.port ?? (sc == "https" ? 443 : 80),
      requestHeaders: filt(rq.headers), responseHeaders: filt(rs?.headers ?? []), requestBody: dec(rq.postData), responseBody: dec(rs?.content),
      statusCode: st > 0 ? st : nil, statusReason: ne(rs?.statusText), comment: ne(r.comment))
  }
  static func filt(_ f: [Hdr]) -> [Hdr] { f.filter { !$0.name.hasPrefix(":") && !["content-encoding", "transfer-encoding"].contains($0.name.lc) } }
  static func dec(_ c: RC?) -> Data? { c?.text.flatMap { $0.isEmpty ? nil : (c?.encoding?.lc == "base64" ? Data(base64Encoded: $0) : Data($0.utf8)) } }
  struct RF: Decodable { var log: RL }
  struct RL: Decodable { var entries: [RE] }
  struct RE: Decodable { var startedDateTime: String, time: Double?, request: RQ, response: RS?, comment: String? }
  struct RQ: Decodable { var method, url: String, headers: [Hdr], postData: RC? }
  struct RS: Decodable { var status: Int, statusText: String?, headers: [Hdr], content: RC? }
  struct RC: Decodable { var text, encoding: String? }
}
struct CurlOptions { var proxy: String? = nil, preserveOriginalHeaders = false }
enum CurlExporter {
  static func command(for f: Flow, options o: CurlOptions = .init()) -> String { render(f.method, f.url, f.host, f.port, f.requestHeaders, f.requestBody.flatMap { r in r.size > 0 ? body { try r.load() } : nil }, o) }
  static func command(for f: Flow, options o: CurlOptions = .init(), boundary b: MsgBound) -> String? {
    guard let s = f.messages[b], let t = s.target else { return nil }
    let bd: (String, Bool)? = s.bodyState != .complete ? omit("incomplete (\(s.bodyState.rawValue), recorded \(s.body?.count ?? 0) of \(s.observedBytes) bytes)") : s.body.flatMap { sl in sl.count > 0 ? body { try sl.load() } : nil }
    return render(t.method, t.url, t.host, t.port, s.headers, bd, o)
  }
  static func render(_ m: String, _ u: String, _ h: String, _ p: Int, _ hs: [Hdr], _ bd: (text: String, sends: Bool)?, _ o: CurlOptions) -> String {
    let um = m.uppercased(), h0 = h.lc, auth = [h0, "\(h0):\(p)"]
    var c = "\(um == "GET" ? (bd?.sends == true ? "curl -X GET" : "curl") : um == "HEAD" ? "curl -I" : "curl -X \(m)") \(q(u))"
    for f in hs where !((f.name.lc == "content-length" && !o.preserveOriginalHeaders) || (f.name.lc == "host" && auth.contains(f.value.lc))) { c += " \\\n  -H \(q("\(f.name): \(f.value)"))" }
    if let bd, bd.sends { c += bd.text }
    if let px = o.proxy { c += " \\\n  --proxy \(q(px))" }
    if let bd, !bd.sends { c += bd.text }
    return c
  }
  static func body(_ load: () throws -> Data) -> (String, Bool)? {
    guard let d = try? load() else { return omit("unreadable (the recording may have been cleared)") }
    return d.isEmpty ? nil : d.utf8.map { (" \\\n  --data-binary \(q($0))", true) } ?? omit("binary (\(d.count) bytes)")
  }
  static func omit(_ w: String) -> (String, Bool) { (" \\\n  # request body omitted: \(w)", false) }
  static func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
