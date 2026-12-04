import Foundation

struct FlowOriginals {
  struct Body {
    var slice: HTTPBodySlice? = nil, legacy: BodyRef? = nil, state: HTTPBodyState = .complete, legTrunc = false
    var size: Int { slice?.count ?? legacy?.size ?? 0 }
    func load(maxBytes: Int) throws -> Data { try slice?.load(maxBytes: maxBytes).data ?? legacy?.load(maxBytes: maxBytes).data ?? Data() }
    func eval(_ hs: [HF], _ plan: BPlan, _ allowDisk: Bool, _ lim: Lim, _ c: PCache = .shared, mat: Bool = false, early: Bool = true, _ isC: @Sendable () -> Bool = { false }) -> BPeek {
      let ref: BodyRef, cnt: Int
      if let slice {
        guard state == .complete else { return .skipped(state == .truncated ? .bodyTooLarge : .bodySkippedStreaming) }
        (ref, cnt) = (slice.ref, slice.count)
      } else if let legacy {
        if legTrunc { return .skipped(.bodyTooLarge) }
        (ref, cnt) = (legacy, legacy.size)
      } else { return state == .complete ? .empty : .skipped(.bodySkippedStreaming) }
      guard cnt > 0 else { return .empty }
      if !allowDisk {
        if case .file = ref { return .skipped(.bodySkippedOnDisk) }
        if case .managed(let h) = ref, h.isOnDisk { return .skipped(.bodySkippedOnDisk) }
      }
      guard cnt <= lim.conditionBodyBytes else { return .skipped(.bodyTooLarge) }
      let lease: HTTPBodyReadLease, off: Int, take: Int
      do {
        if let slice { (lease, off, take) = try slice.openReadLease() }
        else { (lease, off, take) = (try ref.openReadLease(), 0, min(max(0, cnt), ref.size)) }
      } catch { return .skipped(.bodySkippedUnavailable) }
      defer { lease.cancel() }
      return StreamingBodyEvaluator.eval(lease, off, min(take, lease.size - off), hs, plan, lim, c, mat, early, isC)
    }
    func readAllData(_ lim: Lim) throws -> Data {
      guard let (ref, start, count) = slice.map({ ($0.ref, $0.offset, $0.count) }) ?? legacy.map({ ($0, 0, $0.size) }) else { return Data() }
      let chunk = max(1, min(65_536, lim.ioChunkBytes))
      var buf = Data(capacity: count)
      while buf.count < count {
        try chkCancel()
        let nxt = try ref.load(offset: start + buf.count, maxBytes: min(chunk, count - buf.count))
        try req(!nxt.isEmpty, CocoaError(.fileReadCorruptFile))
        buf.append(nxt)
      }
      return buf
    }
  }
  struct Message {
    var head: Head, body: Body
    var headers: [HF] { head.headers }
    var target: Target? { if case .request(let t, _) = head { t } else { nil } }
    var status: Int? { if case .response(let s, _, _) = head { s } else { nil } }
  }
  var request: Message, response: Message? = nil, facts: Facts, completion: CompletionFacts
  var isFinished = true, isTunnel: Bool, hadOrigin: Bool
  static func of(_ flow: Flow, timeZone: TimeZone = .current) -> Self? { flow.state == .inProgress ? nil : inFlight(flow, timeZone: timeZone) }
  static func inFlight(_ f: Flow, timeZone tz: TimeZone = .current) -> Self {
    let st: CompletionFacts.SessionState = if case .failed = f.state { .failed } else if f.state == .tunnel { .tunnel } else { .completed }
    let ms = f.messages, leg = ms.isEmpty, comp = f.provenance.isCompose, tr = f.transport
    let reqS = comp ? ms[.composeSubmitted] : ms[.downstreamRequest], respS = comp ? ms[.composeDelivered] : (ms[.upstreamResponse] ?? ms[.generatedResponse])
    let tgt = reqS?.target ?? Target(scheme: f.scheme, host: f.host, port: f.port, method: f.method, pathAndQuery: f.path)
    let reqM = Message(head: .request(tgt, headers: reqS?.headers ?? f.requestHeaders),
      body: .init(slice: reqS?.body, legacy: reqS == nil ? f.requestBody : nil, state: reqS?.bodyState ?? (reqS == nil && f.state == .inProgress && f.requestBody == nil ? .pending : .complete), legTrunc: f.requestBodyTruncated))
    let resp: Message? = f.state == .tunnel ? nil
      : respS.flatMap { $0.status == nil ? nil : .init(head: $0.head, body: .init(slice: $0.body, state: $0.bodyState, legTrunc: f.responseBodyTruncated)) }
      ?? (leg ? f.statusCode.map { .init(head: .response(status: $0, reason: nil, headers: f.responseHeaders), body: .init(legacy: f.responseBody, legTrunc: f.responseBodyTruncated)) } : nil)
    let hadOrg = leg ? f.statusCode != nil : ms[.upstreamResponse] != nil
    let facts = Facts(
      clientIP: f.clientIP, remoteIP: f.remoteIP, clientHTTPVersion: tr.downstreamRequest, upstreamHTTPVersion: tr.upstreamRequest ?? tr.upstreamResponse,
      clientTLSVersion: tr.downstreamTLSVersion, upstreamTLSVersion: tr.upstreamTLSVersion, certificate: f.upstreamCertificate,
      app: f.client.map(Facts.AppLookup.known) ?? (comp ? .notApplicable : .unknown),
      requestStartedAt: f.startedAt, timeZone: tz, comment: f.comment, rulesModified: f.provenance.rulesModified, isPausedAtBreakpoint: f.isPausedAtBreakpoint)
    let dur = f.completedAt.map { Int(($0.timeIntervalSince(f.startedAt) * 1000).rounded()) } ?? 0
    return .init(request: reqM, response: resp, facts: facts,
      completion: .init(state: st, durationMilliseconds: dur, responseWireBytes: hadOrg ? f.bytesReceived : nil),
      isFinished: f.state != .inProgress, isTunnel: f.state == .tunnel, hadOrigin: hadOrg)
  }
}
public enum ExecuteRuleScope: Sendable, Equatable { case allEnabled, items(Set<UUID>) }
enum ExecuteRuleSet {
  static func snapshot(from snap: RSnap, scope: ExecuteRuleScope) -> RSnap {
    guard case .items(let chosen) = scope else { return snap }
    let ps = snap.groups.indexBy(\.id)
    func below(_ start: UUID?) -> Bool {
      var cur = start, seen = Set<UUID>()
      while let id = cur, seen.insert(id).inserted {
        if chosen.contains(id) { return true }
        cur = ps[id]?.parentID
      }
      return false
    }
    var d = snap
    d.groups = snap.groups.mapMut { _, c in c.enabled = true }
    d.rules = snap.rules.mapMut { _, c in c.enabled = chosen.contains(c.id) || below(c.groupID) }
    return d
  }
  static func ruleCount(in snap: RSnap, scope: ExecuteRuleScope) -> Int { snapshot(from: snap, scope: scope).evaluationOrder.count }
}
struct ExecuteFlowResult: Equatable {
  enum Skip: Equatable { case inProgress, hidden }
  var flowID: Int, skipped: Skip? = nil, matches: MSum? = nil, annotations: [FAnn] = [], overlay: ExecuteOverlay? = nil, notApplicableActions = 0
}
enum ExecuteWriter {
  static func baseline(of f: Flow) -> ExecuteFieldValues {
    let cur = ExecuteFieldValues(ruleMark: f.ruleMark, comment: f.comment, isHidden: f.isHidden)
    guard let r = f.execute else { return cur }
    return .init(ruleMark: cur.ruleMark == r.written.ruleMark ? r.baseline.ruleMark : cur.ruleMark,
      comment: cur.comment == r.written.comment ? r.baseline.comment : cur.comment,
      isHidden: cur.isHidden == r.written.isHidden ? r.baseline.isHidden : cur.isHidden)
  }
  static func apply(_ res: ExecuteFlowResult, runID: UUID, at date: Date = .now, to flow: inout Flow) {
    guard res.skipped == nil else { return }
    if res.matches == nil && res.annotations.isEmpty && res.overlay == nil {
      if flow.execute != nil { clearExec(&flow) }
      return
    }
    let base = baseline(of: flow)
    var v = base
    for ann in res.annotations {
      switch ann {
      case .mark(var m):
        if case .rule(let id, let name) = m.source { m.source = .execute(runID: runID, ruleID: id, ruleName: name) }
        v.ruleMark = m
      case .resetMark(let bg, let fg): v.ruleMark = FlowMark.reset(v.ruleMark, background: bg, foreground: fg)
      case .comment(let c): v.comment = c.applying(to: v.comment)
      case .hide: v.isHidden = true
      }
    }
    (flow.ruleMark, flow.comment, flow.isHidden, flow.executeOverlay) = (v.ruleMark, v.comment, v.isHidden, res.overlay)
    flow.execute = ExecuteRecord(runID: runID, executedAt: date, matches: res.matches ?? MSum(revision: 0, ruleIDs: [], total: 0), baseline: base, written: v)
  }
  @discardableResult
  static func undo(_ flow: inout Flow, onlyRun: UUID? = nil) -> Bool {
    guard let rec = flow.execute, onlyRun == nil || rec.runID == onlyRun else { return false }
    clearExec(&flow)
    return true
  }
}
private func clearExec(_ flow: inout Flow) {
  let b = ExecuteWriter.baseline(of: flow)
  (flow.ruleMark, flow.comment, flow.isHidden, flow.executeOverlay, flow.execute) = (b.ruleMark, b.comment, b.isHidden, nil, nil)
}
public struct ExecuteEnvironment: Sendable {
  var assets: ManagedAssetStore, limits = Lim(), cache = PCache(), timeZone = TimeZone.current
  var makeBody: @Sendable (Data) -> BodyRef, makeAllowance: @Sendable () -> RxAl = { RxAl() }
}
private typealias LocalResp = (status: Int, reason: String?, headers: [HF], body: Data)
private func lHead(_ l: LocalResp) -> Head { .response(status: l.status, reason: l.reason, headers: l.headers) }
private enum LocalRes { case resp(LocalResp), network, rejected(UUID, Int?) }
private enum ExBodySrc {
  case captured(FlowOriginals.Body), bytes(Data)
  var isOrig: Bool { if case .captured = self { true } else { false } }
}
private typealias Planned = (head: Head, body: ExBodySrc)
enum ExecuteEngine {
  static func prepare(_ snap: RSnap, cache: PCache) {
    for r in snap.evaluationOrder { r.prepPats(in: cache) }
    let q = snap.requirements
    if q.requestBody { _ = snap.bodyMatchPlan(for: .request) }
    if q.responseBody { _ = snap.bodyMatchPlan(for: .response) }
  }
  static func run(_ flow: Flow, snapshot snap: RSnap, environment env: ExecuteEnvironment) async throws -> ExecuteFlowResult {
    try chkCancel()
    guard flow.state != .inProgress, let orig = FlowOriginals.of(flow, timeZone: env.timeZone) else { return .init(flowID: flow.id, skipped: .inProgress) }
    guard !flow.isHidden else { return .init(flowID: flow.id, skipped: .hidden) }
    var entering = orig.facts
    entering.comment = ExecuteWriter.baseline(of: flow).comment
    let al = env.makeAllowance(), byID = snap.rules.indexBy(\.id), lim = env.limits, cache = env.cache
    let reqs = snap.requirements, rHead = orig.request.head, rHs = orig.request.headers
    var sums: [MSum?] = [], anns: [FAnn] = []
    func add(_ a: [FAnn], _ m: MSum?) {
      anns += a
      sums.append(m)
    }
    func factsNow() -> Facts {
      var f = entering
      f.comment = anns.reduce(entering.comment) { c, a in if case .comment(let act) = a { act.applying(to: c) } else { c } }
      return f
    }
    func finish(_ ov: ExecuteOverlay? = nil, _ settled: [RO] = [], _ steps: [BStep] = []) -> ExecuteFlowResult {
      guard var merged = mergeSums(sums, snap.revision) else { return .init(flowID: flow.id, annotations: anns, overlay: ov) }
      if !steps.isEmpty { merged = settleOuts(merged, settled, steps) }
      let (rel, cnt) = relabelOff(merged, byID)
      return .init(flowID: flow.id, matches: rel, annotations: anns, overlay: ov, notApplicableActions: cnt)
    }
    func peekBody(_ b: FlowOriginals.Body, _ hs: [HF], _ d: RDir) -> BPeek {
      let p = snap.bodyMatchPlan(for: d)
      return b.eval(hs, p, true, lim, cache, mat: p.hasRW, early: !p.hasRW) { Task.isCancelled }
    }
    if orig.isTunnel || orig.request.target?.method.uppercased() == "CONNECT" {
      let t = Target(scheme: "https", host: flow.host, port: flow.port, method: "CONNECT", pathAndQuery: "")
      let dec = RuleEvaluator.connect(target: t, snapshot: snap, tool: connectTool(flow, byID), hits: nil, facts: entering, allowance: al, limits: lim, cache: cache)
      add(dec.annotations, dec.matches)
      return finish()
    }
    let reqPeek = reqs.requestBody ? peekBody(orig.request.body, rHs, .request) : .notCollected
    try chkCancel()
    func finishRej(_ a: [FAnn] = [], _ m: MSum? = nil) -> ExecuteFlowResult {
      add(a, m)
      let comp = RuleEvaluator.completion(afterRejectedRequest: rHead, snapshot: snap, facts: factsNow(), completion: orig.completion, hits: nil, allowance: al, limits: lim, cache: cache)
      add(comp.annotations, comp.matches)
      return finish()
    }
    var reqDec: ReqDec
    do { reqDec = try RuleEvaluator.request(rHead, snapshot: snap, hits: nil, facts: entering, allowance: al, limits: lim, cache: cache, requestBody: reqPeek, offline: true) }
    catch let rej as RuleEvaluationError { return finishRej(rej.annotations, rej.matches) }
    catch is MutErr { return finishRej() }
    anns += reqDec.annotations
    try chkCancel()
    var respHead: Head?, respPeek = BPeek.notCollected, isLoc = false, locResp: LocalResp?
    func useOrigResp() {
      guard let o = orig.response else { return }
      respHead = o.head
      if reqs.responseBody { respPeek = peekBody(o.body, o.headers, .response) }
    }
    switch reqDec.route {
    case .original, .remote: useOrigResp()
    case .local, .localDirectory, .generated:
      switch try await resolveLocal(reqDec.route, reqDec, snap, env) {
      case .resp(let l):
        (locResp, respHead, isLoc) = (l, lHead(l), true)
        if reqs.responseBody {
          let p = snap.bodyMatchPlan(for: .response)
          respPeek = l.body.count <= lim.conditionBodyBytes ? StreamingBodyEvaluator.eval(l.body, l.headers, p, lim, cache, p.hasRW, !p.hasRW) : .skipped(.bodyTooLarge)
        }
      case .network:
        reqDec.route = reqDec.carry?.remote.map(RuleRoute.remote) ?? .original
        useOrigResp()
      case .rejected(let rid, let idx): reqDec.matches = rejectOut(reqDec.matches, rid, idx)
      }
    case .close: break
    }
    try chkCancel()
    sums.append(reqDec.matches)
    var resp: ResDec?
    if let respHead {
      do {
        var dec = try RuleEvaluator.response(
          respHead, after: reqDec, snapshot: snap, requestWasUpgradeCandidate: MutVal.isUpgradeCandidate(rHs),
          isLocalResponse: isLoc, hits: nil, facts: factsNow(), allowance: al, limits: lim, cache: cache, responseBody: respPeek, offline: true)
        if let route = dec.replacement?.route {
          var shim = reqDec
          shim.carry?.finalStop = dec.carry.finalStop
          switch try await resolveLocal(route, shim, snap, env) {
          case .resp(let l): (locResp, dec.effectiveHead) = (l, lHead(l))
          case .rejected(let rid, let idx): dec.matches = rejectOut(dec.matches, rid, idx)
          case .network: break
          }
        }
        resp = dec
        add(dec.annotations, dec.matches)
      } catch let rej as RuleEvaluationError { add(rej.annotations, rej.matches) }
      catch is MutErr {}
    }
    let comp = RuleEvaluator.completion(after: reqDec, response: resp, snapshot: snap, facts: factsNow(), completion: orig.completion, hits: nil, allowance: al, limits: lim, cache: cache)
    add(comp.annotations, comp.matches)
    try chkCancel()
    var settled: [RO] = [], pReq: Planned?, pResp: Planned?
    func applyRW(_ steps: [BStep], _ head: Head, _ src: ExBodySrc) async throws -> Planned {
      let rw = try await rewriteBody(steps, head, src, env)
      settled += rw.1
      return rw.0 ?? (head, src)
    }
    do {
      guard let origT = orig.request.target else { throw mutErr(.invalidPath, .path) }
      var tgt = origT, hs = reqDec.effectiveHead.headers
      let pres: Bool? = if case .original = reqDec.route { false } else if case .remote(let r) = reqDec.route { r.preserveCredentials } else { nil }
      if let pres {
        tgt = try RequestRouting.target(original: origT, decision: reqDec)
        hs = RequestRouting.sanitizedHeaders(hs, from: origT, to: tgt, preserveCredentials: pres)
      }
      let plan = try await applyRW(reqDec.bodyRewrites, .request(tgt, headers: hs), .captured(orig.request.body))
      if plan.head != rHead || !plan.body.isOrig { pReq = plan }
    } catch is MutErr { settled += reqDec.bodyRewrites.map { RO($0.ruleID, .rejected, $0.actionIndex) } }
    if let rec = resp?.recordedRequestActions, !rec.isEmpty {
      let plan = pReq ?? (rHead, .captured(orig.request.body))
      let ed = RecordedRequestEditing.apply(rec, to: plan.head, allowance: env.makeAllowance(), cache: cache, limits: lim)
      if ed != plan.head { pReq = (ed, plan.body) }
    }
    try chkCancel()
    if let resp {
      let src: ExBodySrc = locResp.map { .bytes($0.body) } ?? orig.response.map { .captured($0.body) } ?? .bytes(Data())
      var head = resp.effectiveHead
      if case .response(let s, nil, let h) = head, resp.statusRewrite != nil || locResp != nil { head = .response(status: s, reason: GenResp.reasonText(for: s), headers: h) }
      var plan = try await applyRW(resp.bodyRewrites, head, src)
      if locResp != nil, case .bytes(let b) = plan.body, case .response(let s, let r, let h) = plan.head {
        plan.head = .response(status: s, reason: r, headers: withLen(h, s, b.count, stripTE: true))
      }
      if locResp != nil || plan.head != orig.response?.head || !plan.body.isOrig { pResp = plan }
    }
    try chkCancel()
    let ov = ExecuteOverlay(request: pReq.map { snapOf($0, .upstreamRequest, env) }, response: pResp.map { snapOf($0, .downstreamResponse, env) }, responseIsLocal: pResp != nil && locResp != nil)
    return finish(ov.isEmpty ? nil : ov, settled, reqDec.bodyRewrites + (resp?.bodyRewrites ?? []))
  }
}
private func kindOf(_ o: RO, _ byID: [UUID: Rule]) -> AKind? {
  guard o.code == .applied, let r = byID[o.ruleID] else { return nil }
  let i = o.actionIndex ?? (r.actions.count == 1 ? 0 : -1)
  return r.actions.indices.contains(i) ? r.actions[i].expanded().kind : nil
}
private func connectTool(_ f: Flow, _ byID: [UUID: Rule]) -> ConnTool {
  (f.provenance.ruleMatches?.outcomes ?? []).contains {
    switch kindOf($0, byID) {
    case .noDecrypt, .returnConnectTunnel, .closeConnection: true
    default: false
    }
  } ? .decrypt : .tunnel
}
private func relabelOff(_ sum: MSum, _ byID: [UUID: Rule]) -> (MSum, Int) {
  var cnt = 0, res = sum
  res.outcomes = sum.outcomes.compactMap { o -> RO? in
    guard o.code != .delayCapped else { return nil }
    var m = o
    switch kindOf(o, byID) {
    case .closeConnection, .returnConnectTunnel, .noDecrypt, .breakpoint, .delay: (m.code, cnt) = (.notApplicableOffline, cnt + 1)
    default: break
    }
    return m
  }
  return (res, cnt)
}
private func mergeSums(_ sums: [MSum?], _ rev: UInt64) -> MSum? {
  var acc: MSum?
  for case let nxt? in sums where nxt.hasRecords {
    if let cur = acc {
      let listed = Set(cur.ruleIDs), added = nxt.ruleIDs.filter { !listed.contains($0) }
      acc = .init(revision: rev, ruleIDs: cur.ruleIDs + added, total: cur.total + nxt.total - (nxt.ruleIDs.count - added.count), omitted: cur.omitted + nxt.omitted, outcomes: cur.outcomes + nxt.outcomes)
    } else { acc = .init(revision: rev, ruleIDs: nxt.ruleIDs, total: nxt.total, omitted: nxt.omitted, outcomes: nxt.outcomes) }
  }
  return acc
}
private func withLen(_ hs: [HF], _ s: Int, _ len: Int, stripTE: Bool = false) -> [HF] {
  let kept = hs.filter { $0.name.lo != "content-length" && (!stripTE || $0.name.lo != "transfer-encoding") }
  return (100..<200).contains(s) || s == 204 ? kept : kept + [HF("Content-Length", String(len))]
}
private func resolveLocal(_ route: RuleRoute, _ dec: ReqDec, _ snap: RSnap, _ env: ExecuteEnvironment) async throws -> LocalRes {
  let lim = env.limits
  func reject() -> LocalRes {
    let rules = snap.evaluationOrder
    guard let stop = dec.carry?.finalStop, rules.indices.contains(stop.position) else { return .rejected(UUID(), nil) }
    let r = rules[stop.position]
    return .rejected(r.id, r.actions.count > 1 ? stop.actionIndex : nil)
  }
  func serve(_ lease: OwnedFileLease, _ s: Int, _ hs: [HF]) async throws -> LocalRes {
    guard let body = try await lease.readAll(lim.rewriteBodyBytes, lim.ioChunkBytes),
      (try? MutVal.validate(head: .response(status: s, reason: nil, headers: hs), body: .init(length: Int64(body.count), complete: true, changed: false), limits: lim)) != nil
    else { return reject() }
    return .resp((s, nil, withLen(hs, s, body.count), body))
  }
  return switch route {
  case .generated(let g): .resp((g.status, g.reason, withLen(g.headers, g.status, g.body.count), g.body))
  case .local(let act): try await {
    let lease = try? await env.assets.lease(act.assetID)
    try chkCancel()
    if let lease { return try await serve(lease, act.status, act.headers) }
    return reject()
  }()
  case .localDirectory(let dir): try await {
    let res = await env.assets.directoryResolver().resolve(dir)
    try chkCancel()
    return switch res {
    case .file(let lease, let ct): try await serve(lease, 200, (dir.action.headers.hdr("content-type") == nil ? [HF("Content-Type", ct)] : []) + dir.action.headers)
    case .notFound where dir.action.missing == .network, .methodNotAllowed where dir.action.missing == .network: .network
    case .notFound, .unsafe: .resp((404, nil, withLen([HF("X-ProxyWoman-Map-Local", "not-found")], 404, 0), Data()))
    case .methodNotAllowed: .resp((405, nil, withLen([HF("Allow", "GET, HEAD"), HF("X-ProxyWoman-Map-Local", "method-not-allowed")], 405, 0), Data()))
    case .unavailable: reject()
    }
  }()
  case .original, .remote, .close: .network
  }
}
private func rejectOut(_ sum: MSum, _ rid: UUID, _ idx: Int?) -> MSum {
  var s = sum
  if let i = s.outcomes.firstIndex(where: { $0.ruleID == rid && $0.actionIndex == idx && $0.code == .applied }) { s.outcomes[i].code = .rejected }
  return s
}
private func rewriteBody(_ steps: [BStep], _ head: Head, _ src: ExBodySrc, _ env: ExecuteEnvironment) async throws -> (Planned?, [RO]) {
  guard !steps.isEmpty else { return (nil, []) }
  func skip(_ c: RCode) -> (Planned?, [RO]) { (nil, steps.map { RO($0.ruleID, c, $0.actionIndex) }) }
  let lim = env.limits, data: Data
  switch src {
  case .bytes(let b): data = b
  case .captured(let body):
    guard body.state == .complete, !body.legTrunc, body.size <= lim.rewriteBodyBytes else { return skip(.bodySkippedTooLarge) }
    do { data = try body.readAllData(lim) }
    catch is CancellationError { throw CancellationError() }
    catch { return skip(.bodySkippedUnavailable) }
  }
  let hs = head.headers, encs = hs.values(for: "content-encoding")
  switch try await BodyRewriter.apply(steps: steps, to: data, contentType: hs.hdr("content-type"), contentEncoding: encs.isEmpty ? nil : encs.joined(separator: ", "), limits: lim, cache: env.cache) {
  case .unchanged(let o): return (nil, o)
  case .rewritten(let bytes, let o):
    let enc = hs.contains { $0.name.lo == "content-encoding" && BCodec.hasRealEncoding($0.value) }
    let desc = HTTPBodyDescriptor(length: Int64(bytes.count), complete: true, changed: true, encodingChoice: enc ? .removeEncoding : .unchanged)
    guard let norm = try? MutVal.normalize(head: head, body: desc, limits: lim).head else { return skip(.rejected) }
    return ((norm.withHeaders(norm.headers + [HF("Content-Length", String(bytes.count))]), .bytes(bytes)), o)
  }
}
private func snapOf(_ p: Planned, _ bnd: HTTPMessageBoundary, _ env: ExecuteEnvironment) -> HTTPMessageSnapshot {
  let (slice, state): (HTTPBodySlice?, HTTPBodyState) = switch p.body {
  case .bytes(let b): (b.isEmpty ? nil : .init(ref: env.makeBody(b), offset: 0, count: b.count), .complete)
  case .captured(let b): (b.slice ?? b.legacy.map { .init(ref: $0, offset: 0, count: $0.size) }, b.legTrunc ? .truncated : b.state)
  }
  return .init(boundary: bnd, head: p.head, wireVersion: nil, body: slice, bodyState: state, observedBytes: UInt64(slice?.count ?? 0), transferState: .finished)
}
private func settleOuts(_ sum: MSum, _ outs: [RO], _ steps: [BStep]) -> MSum {
  struct K: Hashable { var id: UUID, idx: Int? }
  let exp = Set(steps.map { K(id: $0.ruleID, idx: $0.actionIndex) })
  var done = Set<K>(), rec = sum.outcomes
  for o in outs {
    let k = K(id: o.ruleID, idx: o.actionIndex)
    if let i = rec.firstIndex(where: { $0.ruleID == o.ruleID && $0.actionIndex == o.actionIndex && $0.code == .applied && !done.contains(k) }) {
      rec[i].code = o.code
      done.insert(k)
    }
  }
  for i in rec.indices where rec[i].code == .applied {
    let k = K(id: rec[i].ruleID, idx: rec[i].actionIndex)
    if exp.contains(k), !done.contains(k) { rec[i].code = .bodySkippedAborted }
  }
  var out = sum
  out.outcomes = rec
  return out
}
