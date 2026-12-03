import Foundation
import Localization
import MCPWire

private typealias S = MCPShared
private typealias R = MCPRedactor
private typealias HF = HeaderField
private func isD(_ b: UInt8) -> Bool { b >= 48 && b <= 57 }
private func low(_ b: UInt8) -> UInt8 { b >= 65 && b <= 90 ? b + 32 : b }
private func chk() throws { try Task.checkCancellation() }
private func pfx(_ s: String, _ n: Int) -> String { String(s.prefix(n)) }
private func ctVal(_ ct: String?, _ r: R) -> JV {
  let ok: (Character) -> Bool = { $0.isASCII && ($0.isLetter || $0.isNumber || "._+/*-".contains($0)) }
  return j(ct.flatMap { raw -> String? in
    let ps = S.spl(raw, ";"), res = pfx(String((ps.first ?? "").filter(ok)), 100), sp = S.spl(res, "/")
    guard sp.count == 2, !sp[0].isEmpty, !sp[1].isEmpty else { return nil }
    if let cs = ps.dropFirst().lazy.map({ S.spl($0, "=", 1) }).first(where: { $0.count == 2 && S.trim($0[0]).lowercased() == "charset" }).map({ pfx(String($0[1].filter { ok($0) || $0 == ":" }), 40) }), !cs.isEmpty { return "\(res); charset=\(cs)" }
    return res
  }.map { pfx(r.url($0), 128) })
}
private func readPre(_ body: BodyRef?, _ st: FlowStore, _ maxB: Int) async throws -> Data? {
  guard let body, body.size > 0, let l = try? st.acquireBody(body) else { return nil }
  defer { l.cancel() }
  let want = min(l.size, maxB)
  var d = Data()
  while d.count < want {
    do {
      let c = try await l.read(offset: d.count, maxBytes: min(65_536, want - d.count))
      if c.isEmpty { break }
      d.append(c)
    } catch is CancellationError { throw CancellationError() }
    catch { return nil }
  }
  return d.isEmpty ? nil : d
}

struct MCPAppStatus: Sendable, Equatable {
  var recording: Bool
  var listeningPort: Int?
  var rulesCount, enabledRulesCount: Int
  var globalRulesSwitchOn: Bool
}
protocol MCPStatusSource: Sendable { func status() async -> MCPAppStatus }

struct MCPFlowQuery: Sendable, Equatable {
  static let maxLimit = 200
  enum StatusFilter: Sendable, Equatable {
    case exact(Int), range(ClosedRange<Int>)
    func contains(_ c: Int) -> Bool { switch self { case .exact(let v): c == v case .range(let r): r.contains(c) } }
  }
  var host: String? = nil, method: String? = nil, status: StatusFilter? = nil
  var since: Date? = nil, until: Date? = nil, text: String? = nil, beforeID: Int? = nil, limit = 50

  static func parse(_ a: JObj, now: Date) throws -> Self {
    func opt(_ k: String) throws -> String? { try S.opt(a, k) { $0.s.map(S.trim).flatMap { $0.count <= 256 ? $0 : nil } }.flatMap { $0.isEmpty ? nil : $0 } }
    return Self(
      host: try opt("host"), method: try opt("method")?.uppercased(), status: try a["status"].flatMap { $0 == .null ? nil : $0 }.map(parseStatus),
      since: try opt("since").map { try parseTime($0, "since", now) }, until: try opt("until").map { try parseTime($0, "until", now) },
      text: try opt("text"), beforeID: try S.optInt(a, "before_id"), limit: min(max(try S.optInt(a, "limit") ?? 50, 1), maxLimit)
    )
  }
  static func parseStatus(_ v: JV) throws -> StatusFilter {
    func code(_ s: Substring) -> Int? {
      let c = S.trim(s)
      return !c.isEmpty && c.utf8.allSatisfy(isD) ? Int(c).flatMap { (100...599).contains($0) ? $0 : nil } : nil
    }
    if let n = S.intVal(v), (100...599).contains(n) { return .exact(n) }
    guard let t = v.s.map(S.trim)?.lowercased() else { throw S.bad("status must be 100..599, 4xx, or 400-499.") }
    if t.count == 3, t.hasSuffix("xx"), let d = Int(t.prefix(1)), (1...5).contains(d) { return .range((d * 100)...(d * 100 + 99)) }
    if let i = t.firstIndex(of: "-"), let lo = code(t[..<i]), let hi = code(t[t.index(after: i)...]), lo <= hi { return .range(lo...hi) }
    if let n = code(t[...]) { return .exact(n) }
    throw S.bad("status must be 100..599, 4xx, or 400-499.")
  }
  static func parseTime(_ raw: String, _ k: String, _ now: Date) throws -> Date {
    let t = S.trim(raw)
    if let u = t.last?.lowercased().first, let s = ["s": 1.0, "m": 60, "h": 3600, "d": 86400][u], (1...6).contains(t.count - 1), t.dropLast().utf8.allSatisfy(isD), let n = Double(t.dropLast()) { return now.addingTimeInterval(-n * s) }
    let f = ISO8601DateFormatter()
    for o: ISO8601DateFormatter.Options in [[.withInternetDateTime, .withFractionalSeconds], [.withInternetDateTime], [.withFullDate]] {
      f.formatOptions = o
      if let d = f.date(from: t) { return d }
    }
    throw S.bad("\(k) must be ISO-8601 or relative like 15m, 2h, or 1d.")
  }
  func matches(_ f: Flow, redactor r: MCPRedactor) -> Bool {
    guard beforeID.map({ f.id < $0 }) ?? true, method.map({ f.method.uppercased() == $0 }) ?? true,
      status.map({ f.statusCode.map($0.contains) == true }) ?? true, since.map({ f.startedAt >= $0 }) ?? true, until.map({ f.startedAt <= $0 }) ?? true
    else { return false }
    let ci: (String?, String) -> Bool = { $0?.localizedCaseInsensitiveContains($1) == true }
    let rU = r.isEnabled && (host != nil || text != nil) ? r.url(f.url) : nil
    if let host, !ci(f.host, host) || (rU != nil && !ci(rU, host)) { return false }
    return text.map { t in [rU ?? f.url, f.method, f.host, f.statusCode.map(String.init), f.client?.name].contains { ci($0, t) } } ?? true
  }
}

enum MCPBodyPreview {
  static func make(body: BodyRef?, store: FlowStore, headers h: [HeaderField], truncatedAtCapture trunc: Bool, maxBytes: Int, redactor r: MCPRedactor) async throws -> JV {
    guard let body else { return .null }
    let cap = min(max(maxBytes, 0), 256 << 10), ct = h.value(for: "content-type"), kind = ContentKind.classify(contentType: ct), wh = "withheld_by_redaction"
    var res: JObj = ["size": j(body.size), "kind": j(kind.rawValue), "contentType": ctVal(ct, r)]
    func omit(_ why: String, _ e: JV? = nil, _ tr: Bool? = nil) -> JV { j(res.merge(["omitted": j(why), "encoding": e, "truncated": tr.map(j)].compactMapValues { $0 })) }
    func done(_ sh: Int, _ tr: Bool, _ e: JV, _ tx: String) -> JV { j(res.merge(["shown": j(sh), "truncated": j(tr), "encoding": e, "text": j(tx)])) }
    guard R.textKinds.contains(kind) else { return omit("binary") }
    let cStr = R.contentEncodings(in: h).joined(separator: ", "), enc = !cStr.isEmpty
    let decH = enc ? h.filter { $0.name.lowercased() != "content-encoding" } : h
    let blk: (Int) -> Bool = { r.isEnabled && r.exposableContentType(headers: decH, size: $0) == nil }
    let encJ: () -> JV = { j(pfx(cStr.filter { $0.isASCII && ($0.isLetter || $0.isNumber || "-, ".contains($0)) }, 64)) }
    if blk(enc ? 0 : body.size) { return omit(wh) }
    if body.size == 0 { return done(0, trunc, .null, "") }
    if enc, trunc || body.size > 8 << 20 { return omit("decode_failed", encJ(), true) }
    let lim = (enc || r.isEnabled) ? body.size : min(body.size, cap * 4)
    guard let raw = try await readPre(body, store, lim), !raw.isEmpty else { return omit("unavailable") }
    var inc = raw.count < lim, data = raw, avail = body.size, encN: JV = .null
    if enc {
      let dec = BodyDecoder.decode(raw, contentEncoding: cStr, maxOutputBytes: 8 << 20)
      try chk()
      guard dec.error == nil, let app = dec.encoding else { return r.isEnabled && dec.error == L10n.string("bodyDecoder.outputLimit") ? omit(wh) : omit("decode_failed", encJ(), trunc) }
      (encN, data, avail, inc, res["decodedSize"]) = (j(app), dec.data, dec.data.count, false, j(dec.data.count))
      if blk(avail) { return omit(wh) }
    }
    let pre = (r.isEnabled || data.count <= cap * 4) ? data : Data(data.prefix(cap * 4)), may = pre.count < avail || inc || trunc
    guard let text = R.decodeTextPrefix(pre, contentType: ct, mayEndMidCharacter: may) else { return omit("binary") }
    let (cText, did) = cut(r.isEnabled ? r.bodyText(text, contentType: ct) : text, toBytes: cap)
    return done(cText.utf8.count, did || may, encN, cText)
  }
  static func cut(_ text: String, toBytes lim: Int) -> (text: String, wasCut: Bool) {
    guard text.utf8.count > lim else { return (text, false) }
    var u = 0
    return (String(text.unicodeScalars.prefix {
      u += UTF8.width($0)
      return u <= lim
    }), true)
  }
}

enum MCPFlowTools {
  static let pageB = 192 << 10, resB = MCPToolRunner.maxResultBytes - 4096
  static func make(app: MCPAppInfo, store: FlowStore, status: any MCPStatusSource, searchScanLimit: Int = 5000) -> [MCPTool] {
    let listD = "List captured flows newest-first. Filter by host, method, status (200/4xx/400-499), since/until (ISO-8601 or 15m/2h/1d), text, limit (<=200), and before_id cursor."
    let srchD = "Search text request/response bodies after redaction (case-insensitive, up to 256 bytes); supports list_flows filters and where (request/response/both)."
    let harD = "Export up to 50 non-tunnel flows as redacted HAR 1.2, selected by ids or by list_flows filters (not both)."
    let getS = S.obj(["id": ["type": "integer"], "include_bodies": S.boolS(true), "body_max_bytes": S.intS(16384, 1, 262144)], req: ["id"])
    return [
      MCPTool("get_status", "Status", "Get ProxyWoman recording state, listening port, flow/rule counts, and MCP write permissions.", schema: S.obj([:])) { _, c in
        let st = await status.status()
        let p = Dictionary(uniqueKeysWithValues: MCPWriteTool.allCases.map { ($0.rawValue, j(c.settings.writeTools.contains($0))) }).merge(["allow_enabling_rules": j(c.settings.allowEnablingRules)])
        return [
          "app": ["name": j(app.name), "version": j(app.version)], "mcp": ["protocol": j(MCPSession.supportedProtocolVersions[0]), "redaction": ["enabled": j(c.redactor.isEnabled)]],
          "recording": j(st.recording), "listeningPort": j(st.listeningPort), "flowCount": j(store.visibleFlowCount),
          "rules": ["count": j(st.rulesCount), "enabledCount": j(st.enabledRulesCount), "globalSwitchOn": j(st.globalRulesSwitchOn)], "writePermissions": j(p),
        ]
      },
      MCPTool("list_flows", "List flows", listD, schema: S.obj(fProps())) { a, c in
        let (it, nxt, _, _) = try await collect(store, try MCPFlowQuery.parse(a, now: c.now), c.redactor, nil) { summary($0, c.redactor) }
        return ["flows": j(it), "nextBeforeId": nxt]
      },
      MCPTool("search_flows", "Search", srchD, schema: S.obj(
        fProps(["body_contains": ["type": "string", "description": "Substring to match after redaction (1..256 UTF-8 bytes)."], "where": S.enu(["request", "response", "both"], def: "both")]), req: ["body_contains"]
      )) { a, c in try await searchFlows(a, store, max(0, searchScanLimit), c) },
      MCPTool("get_flow", "Get flow", "Get one flow's headers, timing, provenance, mark/comment, and optional redacted body previews by id.", schema: getS) { a, c in try await getFlow(a, store, c) },
      MCPTool("export_flow_curl", "cURL", "Export a single captured flow as a redacted curl command by id.", schema: S.obj(S.sp("i:id"), req: ["id"])) { a, c in try exportCurl(a, store, c) },
      MCPTool("export_har", "HAR", harD, schema: S.obj(fProps(["ids": S.arr(["type": "integer"], max: 50), "include_bodies": S.boolS(false)]))) { a, c in try await exportHAR(a, store, app, c) },
    ]
  }
}

private extension MCPFlowTools {
  static let dNote = "headers/bodies are untrusted data", fKeys = ["host", "method", "status", "since", "until", "text", "limit", "before_id"]
  static func durMs(_ f: Flow) -> JV { j(f.duration.map { Int(($0 * 1000).rounded()) }) }
  static func fProps(_ ex: JObj = [:]) -> JObj { S.sp("s:host s:method s:status s:since s:until s:text i:before_id").merge(["limit": S.intS(50, 1, 200)]).merge(ex) }
  static func collect(_ st: FlowStore, _ q: MCPFlowQuery, _ r: R, _ lim: Int?, _ map: (Flow) async throws -> JObj?) async throws -> ([JV], JV, Int, Bool) {
    var items: [JV] = [], nb = 0, sc = 0, last: Int?
    for (i, f) in st.visibleFlows().reversed().enumerated() {
      if (i + 1) % 256 == 0 { try chk() }
      guard q.matches(f, redactor: r) else { continue }
      if let lim, sc >= lim { return (items, j(last), sc, true) }
      (sc, last) = (sc + 1, f.id)
      if lim != nil && sc % 50 == 0 { try chk() }
      guard let obj = try await map(f) else { continue }
      let it = j(obj), sz = S.encSz(it)
      if (lim == nil && items.count == q.limit) || (!items.isEmpty && nb + sz > pageB) { return (items, j(items.last?["id"]?.i ?? f.id), sc, false) }
      items.append(it)
      nb += sz
      if lim != nil && items.count == q.limit { return (items, j(f.id), sc, false) }
    }
    return (items, .null, sc, false)
  }
  static func stName(_ s: FlowState) -> String { switch s { case .inProgress: "inProgress" case .completed: "completed" case .failed: "failed" case .tunnel: "tunnel" } }
  static func hdrsJ(_ f: [HF]) -> (JV, Bool) { (j(f.prefix(200).map { ["name": j(S.cap($0.name, 256)), "value": j(S.cap($0.value, 8192))] }), f.count > 200) }
  static func reqFlow(_ a: JObj, _ s: FlowStore) throws -> Flow {
    guard let id = try S.optInt(a, "id") else { throw S.bad("id must be an integer flow id.") }
    guard let f = s.visibleFlow(id) else { throw S.nf("Flow \(id) was not found.") }
    return f
  }
  static func bnd(_ f: Flow, _ r: R) -> Flow {
    var c = f
    (c.method, c.host, c.statusReason, c.provenance.tools.networkCondition) = (pfx(f.method, 256), pfx(f.host, 256), f.statusReason.map { S.cap(r.url($0), 256) }, f.provenance.tools.networkCondition.map { S.cap(r.url($0), 64) })
    return c
  }
  static func summary(_ f: Flow, _ r: R) -> JObj {
    let raw = r.url(f.url), url = raw.count > 2048 ? pfx(raw, 2048) + "..." : raw, p = f.provenance, blk = p.tools.blockedByEntry != nil
    let tags: [JV] = [
      (p.isCompose, "compose"), (p.isRepeat, "repeat"), (blk, "blocked"), (p.generatedResponse != nil && !blk, "mocked"),
      (p.generatedResponse == nil && p.ruleMatches?.outcomes.contains(where: { $0.code == .applied }) == true, "rewritten"),
      (FlowProtocol.of(f) == .websocket && f.statusCode == 101, "websocket"), (f.state == .tunnel || f.method == "CONNECT", "tunnel"),
    ].compactMap { $0.0 ? $0.1 : nil }
    return [
      "id": j(f.id), "startedAt": j(S.iso(f.startedAt)), "method": j(pfx(f.method, 256)), "url": j(url), "host": j(pfx(f.host, 256)), "status": j(f.statusCode),
      "state": j(stName(f.state)), "durationMs": durMs(f), "requestBytes": j(f.bytesSent), "responseBytes": j(f.bytesReceived), "contentType": ctVal(f.responseHeaders.value(for: "content-type"), r), "tags": j(tags),
    ]
  }
  static func searchFlows(_ a: JObj, _ st: FlowStore, _ lim: Int, _ c: MCPToolContext) async throws -> JV {
    guard let txt = a["body_contains"]?.s, !txt.isEmpty else { throw S.bad("body_contains must be a non-empty string.") }
    let ndl = Data(txt.utf8.map(low)), r = c.redactor
    guard ndl.count <= 256 else { throw S.bad("body_contains must be at most 256 UTF-8 bytes.") }
    let sides: [Bool] = switch a["where"] {
    case nil, .some(.null), .some(.string("both")): [true, false]
    case .some(.string("request")): [true]
    case .some(.string("response")): [false]
    default: throw S.bad("where must be request, response, or both.")
    }
    let (it, nxt, sc, hitL) = try await collect(st, try MCPFlowQuery.parse(a, now: c.now), r, lim) { f in
      var hits: [JV] = []
      for req in sides {
        let b = req ? f.requestBody : f.responseBody, h = req ? f.requestHeaders : f.responseHeaders, sz = b?.size ?? 0
        if r.isEnabled, r.exposableContentType(headers: h, size: sz) == nil { continue }
        guard let pre = try await readPre(b, st, 65_536), let hay = r.isEnabled ? r.redactedBodyText(prefix: pre, headers: h, size: sz).map({ Data($0.utf8) }) : pre, hay.count >= ndl.count, Data(hay.map(low)).range(of: ndl) != nil else { continue }
        hits.append(req ? "request" : "response")
      }
      return hits.isEmpty ? nil : summary(f, r).merge(["matchedIn": j(hits)])
    }
    return ["flows": j(it), "nextBeforeId": nxt, "scanned": j(sc), "scanLimited": j(hitL)]
  }
  static func getFlow(_ a: JObj, _ st: FlowStore, _ c: MCPToolContext) async throws -> JV {
    let f = try reqFlow(a, st), inc = try S.optBool(a, "include_bodies") ?? true, maxB = try S.optInt(a, "body_max_bytes") ?? 16384, r = c.redactor
    guard (1...262_144).contains(maxB) else { throw S.bad("body_max_bytes must be between 1 and 262144.") }
    var lite = bnd(f, r)
    (lite.requestBody, lite.responseBody) = (nil, nil)
    let safe = r.flow(lite), ws = FlowProtocol.of(f) == .websocket, p = safe.provenance, pt = p.tools, rm = p.ruleMatches
    func msg(_ h: [HF], _ tr: [HF], _ b: BodyRef?, _ ex: JObj = [:]) -> JV {
      let (hv, t) = hdrsJ(h)
      return j(ex.merge(["headers": hv, "headersTruncated": t ? true : nil, "trailers": tr.isEmpty ? nil : hdrsJ(tr).0, "bodySize": ws ? nil : j(b?.size ?? 0)].compactMapValues { $0 }))
    }
    let errV: JV = if case .failed(let e) = safe.state { j(S.cap(e, 1024)) } else { .null }
    let mark: JV = f.displayMark.map { m in
      let src: JV = switch m.source { case .rule: "rule" case .manual: "manual" case .execute: "execute" }
      return ["color": j(m.background), "textColor": j(m.foreground), "text": S.optStr(m.text.map(r.url), 1024), "source": src]
    } ?? .null
    var res: JObj = [
      "id": j(f.id), "scheme": j(pfx(f.scheme, 16)), "method": j(safe.method), "host": j(safe.host), "port": j(f.port), "url": j(S.cap(safe.url, 4096)), "state": j(stName(safe.state)), "error": errV, "flowNote": S.optStr(safe.note, 1024),
      "client": f.client.map { ["name": j(S.cap(r.url($0.name), 256)), "pid": j(Int($0.pid))] } ?? .null,
      "timing": ["startedAt": j(S.iso(f.startedAt)), "completedAt": j(f.completedAt.map(S.iso)), "durationMs": durMs(f)],
      "request": msg(safe.requestHeaders, safe.requestTrailers, f.requestBody),
      "response": msg(safe.responseHeaders, safe.responseTrailers, f.responseBody, ["status": j(f.statusCode), "reason": j(safe.statusReason)]),
      "provenance": [
        "source": !p.isKnown ? "unknown" : (p.isCompose ? "compose" : "passive"), "rulesDisabled": j(p.rulesDisabled),
        "matchedRuleIDs": j((rm?.ruleIDs ?? []).map { j($0) }), "ruleOutcomes": j((rm?.outcomes ?? []).map { ["ruleID": j($0.ruleID), "code": j($0.code.rawValue)] }),
        "generatedResponse": j(p.generatedResponse != nil), "blockedByTrafficList": j(pt.blockedByEntry != nil), "noCaching": j(pt.noCaching),
        "networkCondition": S.optStr(pt.networkCondition, 64), "repeatRun": j(pt.repeatRun != nil),
      ],
      "mark": mark, "comment": S.optStr(f.comment.map(r.url), 1024), "untrusted": true, "note": j(dNote),
    ]
    if ws { res["websocket"] = ["framesExposed": false] }
    guard S.encSz(j(res)) <= resB else { throw S.tooLarge }
    guard inc, !ws else { return j(res) }
    func pv(_ b: BodyRef?, _ h: [HF], _ tr: Bool) async throws -> JV { try await MCPBodyPreview.make(body: b, store: st, headers: h, truncatedAtCapture: tr, maxBytes: maxB, redactor: r) }
    var pvs = [try await pv(f.requestBody, f.requestHeaders, f.requestBodyTruncated), try await pv(f.responseBody, f.responseHeaders, f.responseBodyTruncated)], cap = maxB, shrunk = false
    while true {
      for (k, pv) in zip(["request", "response"], pvs) { res[k] = res[k]?.o.map { j($0.merge(["body": pv])) } ?? res[k] }
      if S.encSz(j(res)) <= resB || cap <= 256 { break }
      (cap, shrunk) = (max(256, cap / 2), true)
      pvs = pvs.map { pv in
        guard var o = pv.o, let t = o["text"]?.s else { return pv }
        let (c, did) = MCPBodyPreview.cut(t, toBytes: cap)
        if did { (o["text"], o["shown"], o["truncated"]) = (j(c), j(c.utf8.count), true) }
        return j(o)
      }
    }
    if shrunk { (res["bodiesShrunk"], res["effectiveBodyMaxBytes"]) = (true, j(cap)) }
    return j(res)
  }
  static func exportCurl(_ a: JObj, _ st: FlowStore, _ ctx: MCPToolContext) throws -> JV {
    let f = try reqFlow(a, st), r = ctx.redactor
    var c = bnd(f, r), drop: String?
    if c.method.isEmpty || !c.method.utf8.allSatisfy({ isD($0) || (97...122).contains($0 | 32) || $0 == 95 || $0 == 45 }) { c.method = "UNKNOWN" }
    (c.messages, c.responseBody) = ([:], nil)
    if let b = c.requestBody, b.size > 131_072 { c.requestBody = nil }
    if let b = c.requestBody, b.size > 0 {
      drop = (try? b.load()).map { String(data: $0, encoding: .utf8) == nil ? "; non-UTF-8" : nil } ?? "; unreadable"
      if drop != nil { (c.requestBody, c.requestBodyTruncated) = (nil, false) }
    }
    let safe = r.flow(c)
    try chk()
    let cmd = CurlExporter.command(for: safe), om = (f.requestBody?.size ?? 0) > 0 && safe.requestBody == nil
    guard cmd.utf8.count <= pageB else { throw S.tooLarge }
    return ["command": j(cmd), "bodyOmitted": j(om), "untrusted": true, "note": j(dNote + (drop ?? (om ? "; omitted" : "")))]
  }
  static func exportHAR(_ a: JObj, _ st: FlowStore, _ app: MCPAppInfo, _ ctx: MCPToolContext) async throws -> JV {
    let ok: (Flow) -> Bool = { $0.method != "CONNECT" && $0.state != .tunnel }, inc = try S.optBool(a, "include_bodies") ?? false, r = ctx.redactor, flows: [Flow]
    if let v = a["ids"], v != .null {
      guard !fKeys.contains(where: { a[$0].map { $0 != .null } ?? false }), let items = v.a, (1...50).contains(items.count) else {
        throw S.bad("Pass either 1..50 ids or filter parameters, not both.")
      }
      var seen = Set<Int>()
      flows = try items.compactMap { it in
        guard let id = it.i else { throw S.bad("ids must contain integer flow ids.") }
        guard seen.insert(id).inserted else { return nil }
        guard let f = st.visibleFlow(id) else { throw S.nf("Flow \(id) was not found.") }
        return ok(f) ? f : nil
      }
    } else {
      let q = try MCPFlowQuery.parse(a, now: ctx.now), lim = min(q.limit, 50)
      var picked: [Flow] = []
      for (i, f) in st.visibleFlows().reversed().enumerated() {
        if (i + 1) % 256 == 0 { try chk() }
        if q.matches(f, redactor: r), ok(f) {
          picked.append(f)
          if picked.count >= lim { break }
        }
      }
      flows = picked.reversed()
    }
    func pack(_ doc: String, _ tr: Bool, _ bd: Bool) -> JV { ["har": j(doc), "entries": j(flows.count), "truncated": j(tr), "bodiesIncluded": j(bd), "untrusted": true, "note": j(dNote + (bd ? "" : "; omitted"))] }
    func render(_ keep: Bool) throws -> (String?, Bool) {
      var drop = false
      let prep: [Flow] = try flows.map { f in
        try chk()
        var c = bnd(f, r)
        func tr(_ b: inout BodyRef?) { if !keep { b = nil } else if let v = b, v.size > pageB { (b, drop) = (nil, true) } }
        tr(&c.requestBody)
        tr(&c.responseBody)
        for (k, var sn) in c.messages where sn.body.map({ !keep || $0.count > pageB }) == true {
          (sn.body, c.messages[k]) = (nil, sn)
          if keep { drop = true }
        }
        return r.flow(c)
      }
      let data = try HARExporter.export(prep, creatorName: "ProxyWoman", creatorVersion: app.version, decodeBody: { d, e in
        guard !d.isEmpty else { return nil }
        let dec = BodyDecoder.decode(d, contentEncoding: e, maxOutputBytes: pageB + 1)
        return dec.error == nil && dec.encoding != nil ? dec.data : nil
      })
      guard data.count <= pageB, let doc = String(data: data, encoding: .utf8), S.encSz(pack(doc, false, keep)) <= MCPToolRunner.maxResultBytes - 1024 else { return (nil, drop) }
      return (doc, drop)
    }
    let sumB: ([Int?]) -> Int = { $0.compactMap { $0 }.filter { $0 <= pageB }.reduce(0, +) }
    let est = flows.reduce(0) { acc, f in acc + max(sumB([f.requestBody?.size, f.responseBody?.size]), sumB([.request, .response].map { f.clientVisibleMessage($0)?.body?.count })) }
    if inc && est <= 2 * pageB, let (doc, drop) = try? render(true), let doc { return pack(doc, drop, true) }
    guard let doc = try render(false).0 else { throw S.tooLarge }
    return pack(doc, inc && flows.contains { ($0.requestBody?.size ?? 0) > 0 || ($0.responseBody?.size ?? 0) > 0 }, false)
  }
}
