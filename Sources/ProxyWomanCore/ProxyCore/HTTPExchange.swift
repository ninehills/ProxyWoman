import Darwin
import Foundation
import Localization
import NIOCore
import NIOHTTP1

enum RetryPolicy { case existingProxyPolicy, never }
struct ExecPolicy { var rulesEnabled = true, retry: RetryPolicy = .existingProxyPolicy, rejectsListener = false, recordsWhilePaused = false, virtualClient = false, http1Only = false }
enum RuleCont { case network(head: MHead, body: BodySrc?), local(MapLocalAction), localDirectory(DirectoryRoute), generated(GeneratedResponse), close(ProxyWomanCore.CloseMode, ruleName: String) }
struct RuleFailure: Error, Equatable {
  let code: FailCode, message: String
  static func rejected(_ e: HTTPMutationError) -> Self { .init(code: .ruleRejected, message: L10n.format("proxyLocalFailure.ruleRejected", e.code.rawValue)) }
  static func unsupported(_ a: String) -> Self { .init(code: .ruleActionUnsupported, message: L10n.format("proxyLocalFailure.ruleActionUnsupported", a)) }
  static func selfTarget(_ a: String) -> Self { .init(code: .ruleSelfTarget, message: L10n.format("proxyLocalFailure.ruleSelfTarget", a)) }
}
enum EffectiveRoute {
  static func target(_ t: HTTPMessageTarget) -> ReqTarget { .init(host: t.host, port: t.port, originForm: t.pathAndQuery, defaultPort: t.scheme.lwr == "https" ? 443 : 80) }
  static func resolve(_ t: ReqTarget, scheme: String, upgrade: Bool, remapped: Bool, listeners: ListenerEndpoints?, http1Only: Bool = false) throws -> UpRoute {
    if remapped, listeners?.containsLiteral(host: t.host, port: t.port) == true { throw ProxySelfTargetError(authority: t.authority) }
    return UpRoute(scheme: scheme, host: t.host, port: t.port, policy: upgrade ? .http1OnlyUpgrade : (http1Only ? .http1Only : .automatic), rejectsListener: remapped)
  }
}
final class RuleSession {
  private struct AKey: Hashable { let id: UUID, idx: Int? }
  let snap: RuleSnapshot, origReq: MHead, origTarget: HTTPMessageTarget, allow = RegexAllowance()
  private weak var conn: OutboundConn?
  private let hits: RuleHitCounter?, upCand: Bool, cliVer: WireVer?, virt: Bool, cmtFn: () -> String?, t0 = Date(), limFn: () -> PxLim, cache: PatCache
  private var upInfo = FlowConnInfo(), upVer: WireVer?, resMs: RuleMatchSummary?, settled: Set<AKey> = []
  private(set) var prov: Prov, reqDec: RequestRuleDecision?, resDec: ResponseRuleDecision?
  private var tasks: [UUID: Task<Void, Never>] = [:], resLocal = false
  private var evalReq: Set<UUID> = [], evalRes: Set<UUID> = [], topMark: (pt: Int, pos: Int)?, reqCmt: String??, anns: [FlowAnn] = []
  private lazy var byID = Dictionary(snap.evaluationOrder.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
  private lazy var posByID = Dictionary(snap.evaluationOrder.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
  private lazy var readsCmt = snap.evaluationOrder.contains { $0.conditions.rows.contains { $0.field == .comment } }
  init(_ snap: RuleSnapshot, _ hits: RuleHitCounter?, _ orig: MHead, _ prov: Prov, _ conn: OutboundConn?, _ cliVer: WireVer?, _ virt: Bool, _ cmt: @escaping () -> String?, _ lim: @escaping () -> PxLim, _ cache: PatCache) {
    guard case .request(let t, let hs) = orig else { preconditionFailure() }
    (self.snap, self.hits, origReq, origTarget, self.prov, self.conn, self.cliVer, self.virt, cmtFn, limFn, self.cache, upCand) = (snap, hits, orig, t, prov, conn, cliVer, virt, cmt, lim, cache, MVal.isUpgradeCandidate(hs))
  }
  func recordUpstream(_ l: UpLease) -> FlowConnInfo {
    (upInfo, upVer) = (ConnInfo.upstream(of: l), l.version)
    return upInfo
  }
  func facts(_ mod: Bool = false) -> ExchangeFacts {
    let app: ExchangeFacts.AppLookup = snap.requirements.clientApp ? (virt ? .notApplicable : (conn?.knownClient.map(ExchangeFacts.AppLookup.known) ?? .unknown)) : .notApplicable
    return .init(
      clientIP: conn?.clientIP, remoteIP: upInfo.remoteIP, clientHTTPVersion: cliVer, upstreamHTTPVersion: upVer,
      clientTLSVersion: conn?.downstreamTLSVersion, upstreamTLSVersion: upInfo.upstreamTLSVersion,
      certificate: upInfo.upstreamCertificate, app: app, requestStartedAt: t0,
      comment: readsCmt ? reqCmt ?? cmtFn() : nil, rulesModified: prov.rulesModified || mod)
  }
  func drainAnns() -> [FlowAnn] { anns.popAll() }
  func ruleName(_ id: UUID) -> String { byID[id]?.name ?? id.uuidString }
  func cancelAsync() {
    tasks.values.forEach { $0.cancel() }
    tasks = [:]
  }
  private func reqWork(_ p: BodyPeek, _ lim: PxLim, _ c: PatCache, _ f: ExchangeFacts) -> @Sendable () throws -> RequestRuleDecision {
    { [origReq, snap, hits, allow] in try RuleEvaluator.request(origReq, snapshot: snap, hits: hits, facts: f, allowance: allow, limits: lim, cache: c, requestBody: p) }
  }
  private func resWork(_ o: MHead, _ loc: Bool, _ p: BodyPeek, _ lim: PxLim, _ c: PatCache) throws -> @Sendable () throws -> ResponseRuleDecision {
    guard let r = reqDec else { preconditionFailure() }
    guard resMs == nil else { throw RuleFailure.unsupported("repeatedResponse") }
    resLocal = loc
    return { [snap, upCand, hits, allow, f = facts()] in
      try RuleEvaluator.response(o, after: r, snapshot: snap, requestWasUpgradeCandidate: upCand,
        isLocalResponse: loc, hits: hits, facts: f, allowance: allow, limits: lim, cache: c, responseBody: p)
    }
  }
  func prepReq(_ lim: PxLim) throws -> RequestRuleDecision {
    precondition(reqDec == nil)
    let f = facts()
    return try commitReq(f, reqWork(.notCollected, lim, cache, f))
  }
  func prepReqAsync(_ p: BodyPeek, _ lim: PxLim, _ c: PatCache, _ loop: EL) -> Future<RequestRuleDecision> {
    precondition(reqDec == nil)
    let f = facts()
    return runBG(loop, reqWork(p, lim, c, f)) { try self.commitReq(f, $0) }
  }
  func prepRes(_ o: MHead, _ loc: Bool, _ lim: PxLim) throws -> ResponseRuleDecision { try commitRes(try resWork(o, loc, .notCollected, lim, cache)) }
  func prepResAsync(_ o: MHead, _ loc: Bool, _ lim: PxLim, _ c: PatCache, _ b: BodyPeek, _ loop: EL) -> Future<ResponseRuleDecision> {
    do { return runBG(loop, try resWork(o, loc, b, lim, c)) { try self.commitRes($0) } } catch { return loop.fail(error) }
  }
  private func runBG<T: Sendable, U: Sendable>(_ loop: EL, _ work: @escaping @Sendable () throws -> T, _ done: @escaping (() throws -> T) throws -> U) -> Future<U> {
    let tid = UUID(), p = loop.makePromise(of: U.self)
    tasks[tid] = loop.runTask({
      try Task.checkCancellation()
      return try work()
    }) { [weak self] r in
      self?.tasks.pop(tid)
      p.completeWith(Result { try done { try r.get() } })
    }
    return p.futureResult
  }
  private func commit<T>(_ pt: Int, _ eval: () throws -> T, _ onErr: (RuleEvaluationError) -> Void, _ apply: (T) -> Void) throws -> T {
    do {
      let d = try eval()
      apply(d)
      return d
    } catch let e as RuleEvaluationError {
      recordMarks(e.annotations, pt)
      anns += e.annotations
      onErr(e)
      throw RuleFailure.rejected(e.mutation)
    } catch let e as HTTPMutationError { throw RuleFailure.rejected(e) }
  }
  private func finishCommit(_ pt: Int, _ list: [FlowAnn], _ ms: RuleMatchSummary, _ mod: Bool, _ seen: inout Set<UUID>) {
    seen.formUnion(ms.ruleIDs + ms.outcomes.map(\.ruleID))
    recordMarks(list, pt)
    anns += list
    if mod { prov.rulesModified = true }
  }
  private func commitReq(_ f: ExchangeFacts, _ eval: () throws -> RequestRuleDecision) throws -> RequestRuleDecision {
    try commit(0, eval, { if $0.matches.hasRecords { prov.ruleMatches = $0.matches } }) { d in
      reqDec = d
      finishCommit(0, d.annotations, d.matches, d.rulesModified, &evalReq)
      if readsCmt { reqCmt = Self.cmt(f.comment, d.annotations) }
      if d.matches.hasRecords { prov.ruleMatches = d.matches }
    }
  }
  private func commitRes(_ eval: () throws -> ResponseRuleDecision) throws -> ResponseRuleDecision {
    try commit(1, eval, {
      resMs = $0.matches
      merge($0.matches)
    }) { d in
      (resDec, resMs) = (d, d.matches)
      finishCommit(1, d.annotations, d.matches, d.rulesModified, &evalRes)
      merge(d.matches)
    }
  }
  func reqBodyNeed(_ c: PatCache) -> BodyNeedAssessment { snap.requirements.requestBody ? RuleEvaluator.assessRequestBodyNeed(origReq, snapshot: snap, facts: facts(), cache: c) : .none }
  func resBodyNeed(_ o: MHead, _ c: PatCache) -> BodyNeedAssessment { snap.requirements.responseBody ? reqDec.map { RuleEvaluator.assessResponseBodyNeed(o, after: $0, snapshot: snap, facts: facts(), cache: c) } ?? .none : .none }
  private func defCands(_ stop: Int, _ seen: Set<UUID>, _ pred: (Rule) -> Bool) -> [Rule] {
    Array(snap.evaluationOrder.prefix(stop).filter { r in !(!r.actions.isEmpty && r.actions.allSatisfy(\.kind.isConnectOnly)) && !seen.contains(r.id) && r.actions.allSatisfy { $0.kind.isAnnotation || $0.kind.isConnectOnly } && pred(r) })
  }
  private func defSnap(_ rs: [Rule]) -> RuleSnapshot {
    .init(revision: snap.revision, rules: rs.enumerated().map { i, r in
      var c = r
      (c.groupID, c.order) = (nil, i)
      return c
    })
  }
  func defReqBody(_ peek: BodyPeek, _ lim: PxLim, _ cache: PatCache, _ loop: EL) -> Future<Void> {
    guard reqDec?.carry != nil else { return loop.ok }
    reqDec?.carry?.requestBody = peek
    let req = reqDec!, carry = req.carry!, cs = defCands(carry.finalStop?.position ?? snap.evaluationOrder.count, evalReq) { $0.conditions.judgmentPoint < .response && $0.conditions.rows.contains { $0.field == .requestBody } }
    guard !cs.isEmpty else { return resDec != nil ? defRes(lim, cache, loop) : loop.ok }
    evalReq.formUnion(cs.map(\.id))
    let s = defSnap(cs), head = MHead.request(carry.target, headers: carry.requestHeaders), f = facts(req.rulesModified), (h, a) = (hits, allow)
    return runBG(loop, { try RuleEvaluator.request(head, snapshot: s, hits: h, facts: f, allowance: a, limits: lim, cache: cache, requestBody: peek) }) { [self] get in
      guard let d = try? get() else { return }
      if readsCmt { reqCmt = Self.cmt(f.comment, d.annotations) }
      anns += filterDef(d.annotations, 0)
      merge(d.matches)
    }.assumeIsolated().flatMap { [self] in resDec != nil ? defRes(lim, cache, loop) : loop.ok }.nonisolated()
  }
  func defResBody(_ peek: BodyPeek, _ lim: PxLim, _ cache: PatCache, _ loop: EL) -> Future<Void> {
    guard resDec != nil else { return loop.ok }
    resDec?.carry.body = peek
    return defRes(lim, cache, loop)
  }
  private func defRes(_ lim: PxLim, _ cache: PatCache, _ loop: EL) -> Future<Void> {
    guard let req = reqDec, let rc = req.carry, let res = resDec, res.replacement == nil else { return loop.ok }
    let hasReq = rc.requestBody != .notCollected, hasRes = res.carry.body != .notCollected
    guard hasReq || hasRes else { return loop.ok }
    let stop = [rc.finalStop?.position, res.carry.finalStop?.position].compactMap { $0 }.min() ?? snap.evaluationOrder.count
    let cs = defCands(stop, evalRes) { r in
      guard r.conditions.judgmentPoint == .response else { return false }
      let rr = r.conditions.rows.contains { $0.field == .requestBody }, rs = r.conditions.rows.contains { $0.field == .responseBody }
      return (rr || rs) && (!rr || hasReq) && (!rs || hasRes)
    }
    guard !cs.isEmpty else { return loop.ok }
    evalRes.formUnion(cs.map(\.id))
    let s = defSnap(cs)
    var syn = req
    (syn.breakpoint, syn.bodyRewrites, syn.annotations, syn.delayMilliseconds) = (nil, [], [], 0)
    (syn.rulesModified, syn.matches) = (req.rulesModified || res.rulesModified, .init(revision: snap.revision, ruleIDs: [], total: 0))
    syn.carry = .init(target: rc.target, pending: [], finalStop: nil, remote: rc.remote, requestHeaders: rc.requestHeaders, requestBody: rc.requestBody)
    let (cReq, eRes, rBody, up, loc, h, a, f) = (syn, res.effectiveHead, res.carry.body, upCand, resLocal, hits, allow, facts(req.rulesModified || res.rulesModified))
    return runBG(loop, { try RuleEvaluator.response(eRes, after: cReq, snapshot: s, requestWasUpgradeCandidate: up, isLocalResponse: loc, hits: h, facts: f, allowance: a, limits: lim, cache: cache, responseBody: rBody) }) { [self] get in
      guard let d = try? get() else { return }
      anns += filterDef(d.annotations, 1)
      merge(d.matches)
    }
  }
  private func recordMarks(_ list: [FlowAnn], _ pt: Int) {
    for case .mark(let m) in list { if case .rule(let id, _) = m.source, let pos = posByID[id], topMark.map({ (pt, pos) > $0 }) ?? true { topMark = (pt, pos) } }
  }
  private func filterDef(_ list: [FlowAnn], _ pt: Int) -> [FlowAnn] {
    list.filter {
      if case .mark(let m) = $0, case .rule(let id, _) = m.source, let pos = posByID[id] {
        guard topMark.map({ (pt, pos) >= $0 }) ?? true else { return false }
        topMark = (pt, pos)
        return true
      }
      if case .resetMark = $0 { return topMark.map { pt >= $0.pt } ?? true }
      return true
    }
  }
  func continuation(_ d: RequestRuleDecision) throws -> RuleCont {
    switch d.route {
    case .local(let l): return .local(l)
    case .localDirectory(let r): return .localDirectory(r)
    case .generated(let r): return .generated(r)
    case .close(let m, let id): return .close(m, ruleName: ruleName(id))
    case .original, .remote: break
    }
    var t = origTarget, pres = false
    if case .remote(let r) = d.route {
      if case .preserve = r.path, origTarget.pathAndQuery == "*" { throw RuleFailure.rejected(.init(code: .invalidPath, field: .path)) }
      (t, pres) = (r.target(applyingTo: origTarget), r.preserveCredentials)
      do { try MVal.validate(head: .request(t, headers: []), body: .init(length: nil, complete: true, changed: false)) } catch let e as HTTPMutationError { throw RuleFailure.rejected(e) }
    }
    return .network(head: .request(t, headers: RequestRouting.sanitizedHeaders(d.effectiveHead.headers, from: origTarget, to: t, preserveCredentials: pres)), body: nil)
  }
  func netFallback() throws -> RuleCont {
    guard var d = reqDec else { preconditionFailure() }
    d.route = d.carry?.remote.map(RuleRoute.remote) ?? .original
    return try continuation(d)
  }
  var dirRuleID: UUID? {
    guard let d = reqDec, case .localDirectory = d.route else { return nil }
    return d.matches.outcomes.first { $0.code == .applied && (action($0).map { if case .returnDirectory = $0 { true } else { false } } ?? false) }?.ruleID
  }
  private func setOutcomes(_ os: [ROut], _ s: RuleMatchSummary) { prov.ruleMatches = .init(revision: s.revision, ruleIDs: s.ruleIDs, total: s.total, omitted: s.omitted, outcomes: os) }
  func addBodyOutcomes(_ cs: [RuleOutcomeCode], _ dir: PDir) {
    guard let ms = dir == .request ? reqDec?.matches : resMs, let s = prov.ruleMatches else { return }
    let hits = ms.outcomes.filter { $0.code == .applied && (action($0).map { if case .breakpoint(let side, _) = $0 { side == dir } else { false } } ?? false) }
    setOutcomes(s.outcomes + hits.flatMap { bp in cs.map { ROut(ruleID: bp.ruleID, code: $0, actionIndex: bp.actionIndex) } }, s)
  }
  func addRWOutcomes(_ os: [ROut], _ dir: PDir) {
    guard let s = prov.ruleMatches else { return }
    let exp = Set(((dir == .request ? reqDec?.bodyRewrites : resDec?.bodyRewrites) ?? []).map { AKey(id: $0.ruleID, idx: $0.actionIndex) })
    var rec = s.outcomes
    for o in os {
      let k = AKey(id: o.ruleID, idx: o.actionIndex)
      guard exp.contains(k), settled.insert(k).inserted else { continue }
      if o.code == .applied { prov.rulesModified = true }
      if let i = rec.firstIndex(where: { $0.code == .applied && AKey(id: $0.ruleID, idx: $0.actionIndex) == k }) { rec[i] = o }
    }
    setOutcomes(rec, s)
  }
  func completion(_ st: CompletionFacts.SessionState, _ ms: Int, _ wire: Int?) -> ([FlowAnn], Prov?) {
    var out = drainAnns(), f = facts()
    if readsCmt { f.comment = Self.cmt(cmtFn(), out) }
    let comp = CompletionFacts(state: st, durationMilliseconds: ms, responseWireBytes: wire), lim = limFn()
    let d: CompletionRuleDecision = if let r = reqDec { RuleEvaluator.completion(after: r, response: resDec, snapshot: snap, facts: f, completion: comp, hits: hits, allowance: allow, limits: lim, cache: cache) }
    else { RuleEvaluator.completion(afterRejectedRequest: origReq, snapshot: snap, facts: f, completion: comp, hits: hits, allowance: allow, limits: lim, cache: cache) }
    out += d.annotations
    guard d.matches.hasRecords else { return (out, nil) }
    merge(d.matches)
    return (out, prov)
  }
  private func merge(_ inc: RuleMatchSummary) {
    guard inc.hasRecords else { return }
    let ex = prov.ruleMatches, listed = Set(ex?.ruleIDs ?? []), add = inc.ruleIDs.filter { !listed.contains($0) }
    prov.ruleMatches = .init(revision: snap.revision, ruleIDs: (ex?.ruleIDs ?? []) + add, total: (ex?.total ?? 0) + inc.total - (inc.ruleIDs.count - add.count), omitted: (ex?.omitted ?? 0) + inc.omitted, outcomes: (ex?.outcomes ?? []) + inc.outcomes)
  }
  private func action(_ o: ROut) -> ActionKind? {
    guard let r = byID[o.ruleID] else { return nil }
    let i = o.actionIndex ?? (r.actions.count == 1 ? 0 : -1)
    return r.actions.indices.contains(i) ? r.actions[i].kind : nil
  }
  private static func cmt(_ c: String?, _ list: [FlowAnn]) -> String? { list.reduce(c) { cur, a in if case .comment(let x) = a { x.applying(to: cur) } else { cur } } }
}
typealias MBnd = HTTPMessageBoundary
struct MessageBoundaryState {
  var head: MHead, ver: WireVer?, sid: Int?, ts: [HFld] = [], stream: UUID? = nil, acc: UInt64 = 0, tx: HTTPTransferState, fin = false, ok = false
  func snapshot(_ b: MBnd, _ streams: [UUID: (cap: BodyCapture?, fin: (ref: BodyRef?, trunc: Bool)?)]) -> HTTPMessageSnapshot {
    let f = stream.flatMap { streams[$0]?.fin }, closed = stream == nil || f != nil, n = closed ? f?.ref.map { min(Int(clamping: acc), $0.size) } ?? 0 : 0
    let st: HTTPBodyState = !fin ? .pending : (ok && acc == 0 ? .complete : (!closed ? .pending : (!ok ? .incomplete : (UInt64(n) == acc ? .complete : (n > 0 ? .truncated : .unavailable)))))
    return .init(boundary: b, head: head, trailers: ts, wireVersion: ver, streamID: sid, body: n > 0 ? f?.ref.map { HTTPBodySlice(ref: $0, offset: 0, count: n) } : nil, bodyState: st, observedBytes: acc, transferState: tx)
  }
}
final class FlowRecorder {
  static let publishInterval: TimeAmount = .milliseconds(250)
  let id: Int, requestStream: UUID, responseStream: UUID, clientReq: MBnd, clientRes: MBnd
  private let store: FlowStore, loop: EL, transport: HTTPTransportMetadata, t0 = Date.now
  private var streams: [UUID: (cap: BodyCapture?, fin: (ref: BodyRef?, trunc: Bool)?)] = [:], bounds: [MBnd: MessageBoundaryState] = [:]
  private var dirty: Set<MBnd> = [], pending: [(inout Flow) -> Void] = [], prov = Prov.passive, origin: (sc: String, h: String, p: Int)
  private var sent = 0, recv = 0, origDisc = false, genStream: UUID?, pubTask: Scheduled<Void>?
  var completionHook: ((CompletionFacts.SessionState, Int, Int?) -> ([FlowAnn], Prov?))?
  private(set) var isFinished = false
  init(
    store: FlowStore, scheme: String, method: String, host: String, port: Int, path: String, requestHeaders: Hdrs, client: ClientApp?,
    eventLoop: EL, transport: HTTPTransportMetadata = .init(), virtualClient: Bool = false, holdPublication: Bool = false) {
    let t = t0, cr: MBnd = virtualClient ? .composeSubmitted : .downstreamRequest, hs = requestHeaders.fields, h = host.lwr.bracketedHost, rs = UUID()
    let mt = HTTPMessageTarget(scheme: scheme, host: h, port: port, method: method, pathAndQuery: path)
    let orig = MessageBoundaryState(head: .request(mt, headers: hs), ver: transport.downstreamRequest, sid: transport.downstreamStreamID, stream: rs, tx: .observed), snap = orig.snapshot(cr, [:])
    (clientReq, clientRes, self.store, loop, self.transport, origin, requestStream, responseStream) = (cr, virtualClient ? .composeDelivered : .downstreamResponse, store, eventLoop, transport, (scheme, h, port), rs, UUID())
    id = store.begin(deferringPublication: holdPublication) { id in
      var f = Flow(id: id, scheme: scheme, method: method, host: h, port: port, path: path, requestHeaders: hs)
      (f.startedAt, f.client, f.transport, f.provenance, f.messages[cr]) = (t, client, transport, .passive, snap)
      return f
    }
    (bounds[cr], streams[requestStream], streams[responseStream]) = (orig, (store.makeBodyCapture(), nil), (store.makeBodyCapture(), nil))
  }
  func apply(_ anns: [FlowAnn]) { if !anns.isEmpty { store.update(id) { Self.apply(anns, &$0) } } }
  fileprivate static func apply(_ anns: [FlowAnn], _ f: inout Flow) {
    for a in anns {
      switch a {
      case .mark(let m): f.ruleMark = m
      case .resetMark(let bg, let fg): f.ruleMark = FlowMark.reset(f.ruleMark, background: bg, foreground: fg)
      case .comment(let c): f.comment = c.applying(to: f.comment)
      case .hide: f.isHidden = true
      }
    }
  }
  func applyRecorded(_ acts: [RecordedRequestAction], _ a: RegexAllowance, _ c: PatCache, _ lim: PxLim) {
    guard !acts.isEmpty else { return }
    store.update(id) { f in
      let mt = HTTPMessageTarget(scheme: f.scheme, host: f.host, port: f.port, method: f.method, pathAndQuery: f.path)
      guard case .request(let e, let hs) = RecordedRequestEditing.apply(acts, to: .request(mt, headers: f.requestHeaders), allowance: a, cache: c, limits: lim) else { return }
      (f.scheme, f.host, f.port, f.method, f.path, f.requestHeaders) = (e.scheme, e.host, e.port, e.method, e.pathAndQuery, hs)
    }
  }
  func publish() { store.publish(id) }
  func setClient(_ c: ClientApp) { commit { $0.client = c } }
  func setPaused(_ p: Bool) { commit { $0.isPausedAtBreakpoint = p } }
  var comment: String? { store.flow(id)?.comment }
  func setOrigin(_ sc: String, _ h: String, _ p: Int) { origin = (sc, h.lwr.bracketedHost, p) }
  func capture(_ b: Buf, stream s: UUID) { streams[s]?.cap?.append(b.view) }
  func endMsg(_ b: MBnd, _ ts: [HFld], _ ok: Bool) { if endBound(b, ts, ok) { commit() } }
  func complete(trailers: Hdrs? = nil, note: String? = nil) { finish(.completed, trailers, note) }
  func fail(_ r: String) {
    endReq(complete: false)
    finish(.failed(r), nil, nil)
  }
  func setConnInfo(_ i: FlowConnInfo) {
    guard !i.isEmpty else { return }
    commit { f in
      (f.clientIP, f.remoteIP, f.upstreamCertificate) = (i.clientIP ?? f.clientIP, i.remoteIP ?? f.remoteIP, i.upstreamCertificate ?? f.upstreamCertificate)
      (f.transport.downstreamTLSVersion, f.transport.upstreamTLSVersion) = (i.downstreamTLSVersion ?? f.transport.downstreamTLSVersion, i.upstreamTLSVersion ?? f.transport.upstreamTLSVersion)
    }
  }
  func makeStream() -> UUID {
    let s = UUID()
    streams[s] = (store.makeBodyCapture(), nil)
    return s
  }
  func observe(_ b: MBnd, _ s: UUID, _ n: Int) {
    guard n > 0, var st = bounds[b], !st.fin else { return }
    if st.stream != s { (st.stream, st.acc) = (s, 0) }
    st.acc += UInt64(n)
    bounds[b] = st
    dirty.insert(b)
    if pubTask == nil {
      pubTask = loop.after(Self.publishInterval) { [self] in
        pubTask = nil
        let (s, r) = (sent, recv)
        commit { ($0.bytesSent, $0.bytesReceived) = (s, r) }
      }
    }
  }
  private func mergeProv(_ v: Prov) -> Prov {
    var m = v
    (m.generatedResponse, m.tools) = (m.generatedResponse ?? prov.generatedResponse, prov.tools.merging(m.tools))
    prov = m
    return m
  }
  private func commitProv() {
    let v = prov
    commit { $0.provenance = v }
  }
  func setProv(_ v: Prov) {
    _ = mergeProv(v)
    commitProv()
  }
  func mergeTools(_ fn: (inout TrafficToolsProvenance) -> Void) {
    fn(&prov.tools)
    commitProv()
  }
  @discardableResult func genResponse(_ st: Status, _ hs: Hdrs, _ body: Buf?, _ assetID: UUID? = nil) -> UUID {
    let s = beginGen(st, hs, assetID, UInt64(body?.len ?? 0))
    if let body { genBody(body, s) }
    endGen(s, true)
    return s
  }
  func beginGen(_ st: Status, _ hs: Hdrs, _ assetID: UUID?, _ len: UInt64, _ proj: Bool = false) -> UUID {
    let s = makeStream()
    if assetID != nil || proj { genStream = s }
    startBound(.response(status: Int(st.code), reason: st.reasonPhrase, headers: hs.fields), .generatedResponse, nil, nil, .observed, s)
    prov.generatedResponse = .init(assetID: assetID, size: len)
    commitProv()
    return s
  }
  func genBody(_ b: Buf, _ s: UUID) {
    recordCap(b, s, .generatedResponse)
    if genStream == s { recv += b.len }
  }
  func endGen(_ s: UUID, _ ok: Bool) { closeEnd(s, .generatedResponse, ok) }
  private func writeBody(_ b: MBnd, _ s: UUID?, _ n: Int, _ ok: Bool) { if ok { if let s { observe(b, s, n) } } else { endMsg(b, [], false) } }
  func onUpWrite(_ p: CliReq, _ ver: WireVer?, _ sid: Int?, _ ok: Bool, _ s: UUID? = nil) {
    switch p {
    case .head(let h):
      startBound(.request(.init(scheme: origin.sc, host: origin.h, port: origin.p, method: h.method.rawValue, pathAndQuery: h.uri), headers: h.headers.fields), .upstreamRequest, ver, sid, ok ? nil : .partiallySent)
      commit()
    case .body(let b): writeBody(.upstreamRequest, s ?? requestStream, b.readableBytes, ok)
    case .end(let ts): endMsg(.upstreamRequest, ts?.fields ?? [], ok)
    }
  }
  func onDownWrite(_ p: SrvRes, _ s: UUID?, _ ok: Bool) {
    switch p {
    case .head(let h):
      startBound(.response(status: Int(h.status.code), reason: h.status.reasonPhrase, headers: h.headers.fields), clientRes, clientRes == .composeDelivered ? nil : WireVer(h.version), transport.downstreamStreamID, ok ? nil : .partiallySent)
      commit()
      if ok, h.status == .switchingProtocols { endMsg(clientRes, [], true) }
    case .body(let b): writeBody(clientRes, s, b.readableBytes, ok)
    case .end(let ts): endMsg(clientRes, ts?.fields ?? [], ok)
    }
  }
  func endStream(_ s: UUID) {
    closeStream(s)
    commit()
  }
  func discardOrigRes() {
    guard !isFinished, !origDisc else { return }
    (origDisc, recv) = (true, 0)
    closeEnd(responseStream, .upstreamResponse, false) { ($0.statusCode, $0.statusReason, $0.responseHeaders, $0.responseBody, $0.responseBodyTruncated, $0.bytesReceived) = (nil, nil, [], nil, false, 0) }
  }
  func reqBody(_ b: Buf) {
    guard streams[requestStream]?.cap != nil else { return }
    sent += b.len
    recordCap(b, requestStream, clientReq)
  }
  func endReq(trailers: Hdrs? = nil, complete: Bool = true) {
    guard streams[requestStream]?.cap != nil else { return }
    let (body, trunc) = closeStream(requestStream), fs = trailers?.fields ?? [], s = sent
    _ = endBound(clientReq, fs, complete)
    commit { ($0.requestTrailers, $0.requestBody, $0.requestBodyTruncated, $0.bytesSent) = (fs, body, trunc, s) }
  }
  func resHead(_ h: ResHead, ver: WireVer? = nil, sid: Int? = nil) {
    guard !isFinished else { return }
    let hs = h.headers.fields, v = ver ?? WireVer(h.version)
    startBound(.response(status: Int(h.status.code), reason: h.status.reasonPhrase, headers: hs), .upstreamResponse, v, sid, .observed, responseStream)
    commit { ($0.transport.upstreamResponse, $0.statusCode, $0.statusReason, $0.responseHeaders) = (v, Int(h.status.code), h.status.reasonPhrase, hs) }
  }
  func resBody(_ b: Buf) {
    guard !isFinished, streams[responseStream]?.cap != nil else { return }
    recv += b.len
    recordCap(b, responseStream, .upstreamResponse)
  }
  private func recordCap(_ b: Buf, _ s: UUID, _ bound: MBnd) {
    capture(b, stream: s)
    observe(bound, s, b.len)
  }
  fileprivate func closeEnd(_ s: UUID, _ b: MBnd, _ ok: Bool, _ ts: [HFld] = [], _ edit: ((inout Flow) -> Void)? = nil) {
    closeStream(s)
    _ = endBound(b, ts, ok)
    commit(edit)
  }
  private func startBound(_ head: MHead, _ b: MBnd, _ ver: WireVer?, _ sid: Int?, _ tx: HTTPTransferState?, _ s: UUID? = nil) {
    let st = tx ?? (b.isReceived ? .observed : .acceptedByWriter)
    bounds[b] = .init(head: head, ver: ver, sid: sid, stream: s, tx: st)
    dirty.insert(b)
    guard st != .partiallySent, st != .failed else { return }
    if b == .upstreamRequest { pending.append { ($0.transport.upstreamRequest, $0.transport.upstreamStreamID) = (ver, sid) } }
    else if b == .downstreamResponse { pending.append { $0.transport.downstreamResponse = ver } }
  }
  @discardableResult private func endBound(_ b: MBnd, _ ts: [HFld], _ ok: Bool) -> Bool {
    guard var st = bounds[b], !st.fin else { return false }
    (st.ts, st.fin, st.ok, st.tx) = (ts, true, ok, ok ? .finished : (b.isReceived ? .failed : .partiallySent))
    bounds[b] = st
    dirty.insert(b)
    return true
  }
  @discardableResult private func closeStream(_ sid: UUID) -> (BodyRef?, Bool) {
    guard var s = streams[sid] else { return (nil, false) }
    if let f = s.fin { return (f.ref, f.trunc) }
    let res = s.cap?.finish() ?? (nil, false)
    (s.cap, s.fin, streams[sid]) = (nil, res, (nil, res))
    for (b, st) in bounds where st.stream == sid { dirty.insert(b) }
    return res
  }
  private func commit(_ edit: ((inout Flow) -> Void)? = nil) {
    let chg = dirty.map { ($0, bounds[$0]?.snapshot($0, streams)) }, extra = pending.popAll()
    dirty.removeAll()
    guard edit != nil || !chg.isEmpty || !extra.isEmpty else { return }
    store.update(id) { f in
      extra.forEach { $0(&f) }
      edit?(&f)
      for case (let b, let snap?) in chg { f.messages[b] = snap }
    }
  }
  private func finish(_ state: FlowState, _ trailers: Hdrs?, _ note: String?) {
    guard !isFinished else { return }
    isFinished = true
    pubTask.stop()
    let failed: Bool = if case .failed = state { true } else { false }, loc = bounds[.upstreamResponse] == nil || origDisc
    let bid = origDisc ? genStream : (loc ? (genStream ?? responseStream) : responseStream), (body, trunc) = bid.map { closeStream($0) } ?? (nil, false)
    let gen = loc && genStream != nil ? bounds[.generatedResponse]?.head : nil, fs = trailers?.fields ?? []
    _ = endBound(.upstreamResponse, fs, !failed)
    if failed {
      streams.keys.forEach { _ = closeStream($0) }
      bounds.keys.forEach { _ = endBound($0, [], false) }
    }
    let rec = recv, now = Date.now
    var anns: [FlowAnn] = [], p: Prov?
    if let hook = completionHook.pop() {
      (anns, p) = hook(failed ? .failed : .completed, Int((now.timeIntervalSince(t0) * 1000).rounded()), loc ? nil : rec)
      p = p.map(mergeProv)
    }
    commit { f in
      if case .response(let st, let rsn, let hs) = gen { (f.statusCode, f.statusReason, f.responseHeaders) = (st, rsn, hs) }
      (f.responseTrailers, f.responseBody, f.responseBodyTruncated, f.bytesReceived, f.state, f.completedAt, f.isPausedAtBreakpoint) = (fs, body, trunc, rec, state, now, false)
      if let note { f.note = note }
      Self.apply(anns, &f)
      if let p { f.provenance = p }
    }
  }
}
final class TunnelRecorder {
  private let id: Int, store: FlowStore, loop: EL
  private var sent = 0, recv = 0, pubTask: Scheduled<Void>?, done = false
  init(store: FlowStore, host: String, port: Int, client: ClientApp?, eventLoop: EL, holdPublication: Bool = false) { (self.store, loop, id) = (store, eventLoop, Self.begin(store, host, port, client, .tunnel, hold: holdPublication)) }
  @discardableResult static func recordFailure(store: FlowStore, host: String, port: Int, client: ClientApp?, reason: String, note: String?, provenance: Prov = .unknown, annotations: [FlowAnn] = []) -> Int {
    begin(store, host, port, client, .failed(reason)) {
      ($0.completedAt, $0.note, $0.provenance) = ($0.startedAt, note, provenance)
      FlowRecorder.apply(annotations, &$0)
    }
  }
  private static func begin(_ store: FlowStore, _ host: String, _ port: Int, _ client: ClientApp?, _ st: FlowState, hold: Bool = false, _ edit: (inout Flow) -> Void = { _ in }) -> Int {
    store.begin(deferringPublication: hold) { id in
      var f = Flow(id: id, scheme: "https", method: "CONNECT", host: host.lwr.bracketedHost, port: port, path: "")
      (f.state, f.client) = (st, client)
      edit(&f)
      return f
    }
  }
  func setClient(_ c: ClientApp) { store.update(id) { $0.client = c } }
  func apply(_ anns: [FlowAnn], _ prov: Prov) {
    store.update(id) {
      $0.provenance = prov
      FlowRecorder.apply(anns, &$0)
    }
  }
  func add(_ n: Int, sent isSent: Bool) {
    if isSent { sent += n } else { recv += n }
    guard !done, pubTask == nil else { return }
    pubTask = loop.after(FlowRecorder.publishInterval) { [self] in
      pubTask = nil
      pub()
    }
  }
  func finish(_ err: String? = nil) {
    guard !done else { return }
    done = true
    pubTask.stop()
    pub(true, err)
  }
  private func pub(_ end: Bool = false, _ err: String? = nil) {
    let (s, r) = (sent, recv)
    store.update(id) {
      ($0.bytesSent, $0.bytesReceived) = (s, r)
      if end { $0.completedAt = .now }
      if let err { $0.state = .failed(err) }
    }
  }
}
enum ComposeHTTPVersion: Sendable, Equatable { case automatic, http1Only }
enum ComposeBody: Sendable, Equatable { case none, bytes(Data), asset(UUID) }
enum ComposeDelivery: Sendable, Equatable { case notSent, unknown, answered }
struct ComposePolicy: Sendable, Equatable {
  static let timeoutRange: ClosedRange<Duration> = .seconds(1)...(.seconds(600))
  var applyRules = false, timeout: Duration = .seconds(60), httpVersion: ComposeHTTPVersion = .automatic
}
struct ComposeRequest: Sendable {
  var id = UUID()
  var method: String, url: URL
  var headers: [HFld] = [], body: ComposeBody = .none, sourceFlowID: Int? = nil, policy = ComposePolicy(), repeatTag: RepeatRunTag? = nil
}
struct ComposeResponse: Sendable, Equatable { let status: Int, reason: String, headers: [HFld], body: Data, bodyBytes: UInt64, truncated: Bool, trailers: [HFld] }
enum ComposeFailureCode: String, Sendable, CaseIterable {
  case busy = "compose.busy", shutdown = "compose.shutdown", cancelled = "compose.cancelled", invalidRequest = "compose.invalidRequest"
  case bodyUnavailable = "compose.bodyUnavailable", responseIncomplete = "compose.responseIncomplete", timeout = "compose.timeout"
}
struct ComposeFailure: Error, Sendable, Equatable {
  let code: String, message: String, detail: String?
  init(code: String, message: String, detail: String? = nil) { (self.code, self.message, self.detail) = (code, message, detail) }
  init(_ code: ComposeFailureCode, argument: String? = nil, detail: String? = nil) {
    let msg: String = switch code {
    case .invalidRequest: L10n.format("compose.failure.invalidRequest", argument ?? "")
    case .timeout: L10n.format("compose.failure.timeout", argument ?? "", argument == "1" ? 1 : 2)
    default: L10n.string("compose.failure.\(code.rawValue.dropFirst(8))")
    }
    self.init(code: code.rawValue, message: msg, detail: detail)
  }
  static func invalid(_ d: String) -> Self { Self(.invalidRequest, argument: d, detail: d) }
  static func seconds(_ d: Duration) -> String {
    let (s, a) = d.components
    return a == 0 ? String(s) : String(format: "%.3f", Double(s) + Double(a) / 1e18).replacingOccurrences(of: #"\.?0+$"#, with: "", options: .regularExpression)
  }
}
struct ComposeResult: Sendable {
  let flowID: Int?, response: ComposeResponse?, failure: ComposeFailure?, partialResponse: ComposeResponse?, delivery: ComposeDelivery
  init(flowID: Int?, response: ComposeResponse?, failure: ComposeFailure?, partialResponse: ComposeResponse? = nil, delivery: ComposeDelivery = .notSent) {
    (self.flowID, self.response, self.failure, self.partialResponse, self.delivery) = (flowID, response, failure, failure == nil ? nil : partialResponse, delivery)
  }
}
final class ComposeService: Sendable {
  struct Limits: Sendable, Equatable {
    var concurrentSends, queuedSends, responseBodyBytes, requestBodyBytes: Int
    init(concurrentSends: Int = 10, queuedSends: Int = 16, responseBodyBytes: Int = 8_388_608, requestBodyBytes: Int = 536_870_912) {
      (self.concurrentSends, self.queuedSends, self.responseBodyBytes, self.requestBodyBytes) = (max(1, concurrentSends), max(0, queuedSends), max(0, responseBodyBytes), max(0, requestBodyBytes))
    }
    init(_ l: PxLim) { self.init(concurrentSends: l.composeSends, responseBodyBytes: l.editorBodyBytes, requestBodyBytes: l.composeBodyBytes) }
  }
  struct Runtime: Sendable { let loops: EventLoopGroup, environment: @Sendable () -> ProxyEnv }
  private struct Prep: Sendable { let req: ComposeRequest, sc: String, method: String, target: ReqTarget, hs: [HFld], adm = UUID() }
  private struct Act {
    let adm: UUID, cont: Waiter<ComposeResult>
    var stop: ComposeFailureCode? = nil, ctx: Bound<ComposeConn>? = nil
  }
  private struct State {
    var acc = false, rt: Runtime? = nil, act: [UUID: Act] = [:], q: [(p: Prep, c: Waiter<ComposeResult>)] = [], drained: [Waiter<Void>] = []
  }
  private struct BadReq: Error { let code: String }
  private let limits: Limits, state = PLock(initialState: State())
  init(limits: Limits) { self.limits = limits }
  func send(_ req: ComposeRequest) async -> ComposeResult {
    let p: Prep
    do { p = try prepare(req) } catch { return Self.err(.invalid((error as? HTTPMutationError)?.code.rawValue ?? (error as? BadReq)?.code ?? "invalidRequest")) }
    let adm = p.adm
    return await withTaskCancellationHandler { await withCheckedContinuation { admit(p, $0) } } onCancel: { cancel(req.id, admission: adm) }
  }
  @discardableResult func cancel(_ id: UUID, admission: UUID? = nil) -> Bool {
    let (ok, qc, ctx) = state.withLock { s -> (Bool, Waiter<ComposeResult>?, Bound<ComposeConn>?) in
      if let i = s.q.firstIndex(where: { $0.p.req.id == id && (admission == nil || $0.p.adm == admission) }) { return (true, s.q.remove(at: i).c, nil) }
      guard let e = s.act[id], admission == nil || e.adm == admission else { return (false, nil, nil) }
      if e.stop == nil { s.act[id]?.stop = .cancelled }
      return (true, nil, e.ctx)
    }
    qc?.resume(returning: Self.err(.init(.cancelled)))
    if let ctx { ctx.eventLoop.execute { ctx.value.cancel(.init(.cancelled)) } }
    return ok
  }
  func beginRun(_ rt: Runtime) { state.withLock { ($0.rt, $0.acc) = (rt, true) } }
  func stopAdmission() { state.withLock { $0.acc = false } }
  func shutdown() async {
    let (q, run) = state.withLock { s -> ([(Prep, Waiter<ComposeResult>)], [Bound<ComposeConn>]) in
      (s.acc, s.rt) = (false, nil)
      for id in s.act.keys where s.act[id]?.stop == nil { s.act[id]?.stop = .shutdown }
      return (s.q.popAll(), s.act.values.compactMap { $0.stop == .shutdown ? $0.ctx : nil })
    }
    q.forEach { $0.1.resume(returning: Self.err(.init(.shutdown))) }
    run.forEach { c in c.eventLoop.execute { c.value.cancel(.init(.shutdown)) } }
    await waitDrain(state) { s, c in
      if s.act.isEmpty { return true }
      s.drained.append(c)
      return false
    }
  }
  private func admit(_ p: Prep, _ cont: Waiter<ComposeResult>) {
    let id = p.req.id
    let act: (@Sendable () -> Void)? = state.withLock { s in
      if Task.isCancelled { return { cont.resume(returning: Self.err(.init(.cancelled))) } }
      guard s.acc, let rt = s.rt else { return { cont.resume(returning: Self.err(.init(code: FailCode.serviceUnavailable.rawValue, message: L10n.format("proxyLocalFailure.serviceUnavailable", L10n.string("compose.notRunning"))))) } }
      guard s.act[id] == nil, !s.q.contains(where: { $0.p.req.id == id }) else { return { cont.resume(returning: Self.err(.invalid("duplicateSend"))) } }
      if s.act.count < limits.concurrentSends {
        s.act[id] = Act(adm: p.adm, cont: cont)
        return { self.start(p, rt) }
      }
      guard s.q.count < limits.queuedSends else { return { cont.resume(returning: Self.err(.init(.busy))) } }
      s.q.append((p, cont))
      return nil
    }
    act?()
  }
  private func start(_ p: Prep, _ rt: Runtime) {
    let loop = rt.loops.next(), env = rt.environment(), dl = NIODeadline.now() + .nanoseconds(p.req.policy.timeout.nanoseconds)
    guard case .asset(let aid) = p.req.body else { return loop.execute { self.launch(p, nil, loop, env, dl) } }
    Task { [self] in
      guard let l = try? await env.assets?.lease(aid) else { return complete(p.req.id, Self.err(.init(.bodyUnavailable))) }
      guard l.size <= Int64(limits.requestBodyBytes) else {
        l.cancel()
        return complete(p.req.id, Self.err(.invalid("bodyTooLarge")))
      }
      loop.execute { self.launch(p, l, loop, env, dl) }
    }
  }
  private func launch(_ p: Prep, _ lease: OwnedFileLease?, _ loop: EL, _ env: ProxyEnv, _ dl: NIODeadline) {
    let id = p.req.id, body: OwnedBodyData = if case .bytes(let d) = p.req.body { .bytes(d) } else if let lease { .file(lease) } else { .bytes(Data()) }
    let ctx = ComposeConn(id, loop, env, limits.responseBodyBytes, body), bound = Bound(ctx, eventLoop: loop)
    ctx.completion.onLoopSuccess { [self] in complete(id, $0) }
    if let st = state.withLock({ s -> ComposeFailureCode? in
      guard let e = s.act[id] else { return .cancelled }
      if let stop = e.stop { return stop }
      s.act[id]?.ctx = bound
      return nil
    }) { return ctx.cancel(.init(st)) }
    let req = p.req, pol = req.policy
    let ep = ExecPolicy(rulesEnabled: pol.applyRules, retry: .never, rejectsListener: true, recordsWhilePaused: true, virtualClient: true, http1Only: pol.httpVersion == .http1Only)
    let pv = Prov(source: .compose(sendID: req.id, sourceFlowID: req.sourceFlowID, sourceBoundary: nil), rulesDisabled: !pol.applyRules, tools: .init(repeatRun: req.repeatTag))
    ctx.start(ReqHead(version: .http1_1, method: HTTPMethod(rawValue: p.method), uri: p.target.originForm, headers: Hdrs(fields: Self.framed(p.hs, body.size))), p.target, p.sc, ep, pv, dl, .init(.timeout, argument: ComposeFailure.seconds(pol.timeout)))
  }
  private func complete(_ id: UUID, _ res: ComposeResult) {
    let (cont, next, rt, drained, stopping) = state.withLock { s in
      let e = s.act.pop(id), stopping = e != nil && !s.acc
      var next: [Prep] = []
      while s.acc, s.rt != nil, s.act.count < limits.concurrentSends, !s.q.isEmpty {
        let q = s.q.removeFirst()
        s.act[q.p.req.id] = Act(adm: q.p.adm, cont: q.c)
        next.append(q.p)
      }
      return (e?.cont, next, s.rt, s.act.isEmpty ? s.drained.popAll() : [], stopping)
    }
    cont?.resume(returning: stopping && res.failure?.code == FailCode.breakpointCancelled.rawValue ? ComposeResult(flowID: res.flowID, response: nil, failure: .init(.shutdown), partialResponse: res.partialResponse, delivery: res.delivery) : res)
    if let rt { next.forEach { start($0, rt) } }
    drained.forEach { $0.resume() }
  }
  private func prepare(_ req: ComposeRequest) throws -> Prep {
    guard let c = URLComponents(url: req.url, resolvingAgainstBaseURL: false), let sc = c.scheme?.lwr, sc == "http" || sc == "https" else { throw HTTPMutationError(code: .invalidScheme, field: .scheme) }
    if c.user != nil || c.password != nil { throw HTTPMutationError(code: .userinfoNotAllowed, field: .host) }
    var host = Substring(c.percentEncodedHost ?? "")
    if host.hasPrefix("["), host.hasSuffix("]") { host = host.dropFirst().dropLast() }
    let dp = sc == "https" ? 443 : 80, port = c.port ?? dp, path = (c.percentEncodedPath.isEmpty ? "/" : c.percentEncodedPath) + (c.percentEncodedQuery.map { "?" + $0 } ?? "")
    let len: Int64? = if case .bytes(let d) = req.body { Int64(d.count) } else if case .none = req.body { 0 } else { nil }
    let mt = HTTPMessageTarget(scheme: sc, host: String(host), port: port, method: req.method, pathAndQuery: path)
    try MVal.validate(head: .request(mt, headers: req.headers.filter { !["content-length", "transfer-encoding"].contains($0.name.lwr) }), body: .init(length: len, complete: true, changed: false))
    if MVal.isUpgradeCandidate(req.headers) { throw BadReq(code: "upgradeNotSupported") }
    if !ComposePolicy.timeoutRange.contains(req.policy.timeout) { throw BadReq(code: "timeoutOutOfRange") }
    if let len, len > Int64(limits.requestBodyBytes) { throw BadReq(code: "bodyTooLarge") }
    return Prep(req: req, sc: sc, method: req.method, target: ReqTarget(host: String(host), port: port, originForm: path, defaultPort: dp), hs: req.headers)
  }
  private static func framed(_ hs: [HFld], _ len: Int64) -> [HFld] {
    var seen = false
    let out = hs.compactMap { f -> HFld? in
      let l = f.name.lwr
      if l == "transfer-encoding" { return nil }
      if l == "content-length" {
        guard !seen else { return nil }
        seen = true
        return HFld(name: f.name, value: String(len))
      }
      return f
    }
    return !seen && len > 0 ? out + [.init(name: "Content-Length", value: String(len))] : out
  }
  private static func err(_ f: ComposeFailure) -> ComposeResult { .init(flowID: nil, response: nil, failure: f) }
}
final class ComposeConn: OutboundConn, DownstreamWriter {
  private enum Term { case fin, abort }
  let eventLoop: EL, version: WireVer = .http1_1
  var isWritable: Bool { term == nil }
  var isActive: Bool { term == nil }
  var completion: Future<ComposeResult> { promise.futureResult }
  private let resLim: Int, promise: Promise<ComposeResult>
  private var body: OwnedBodyData, off: Int64 = 0, rxB: UInt64 = 0, tGen: UInt64 = 0
  private var bEnd = false, reading = false, feeding = false, didStart = false, pClosed = false, done = false, trunc = false, ended = false, pauses = 0
  private var dl: NIODeadline?, rem: TimeAmount?, tTask: Scheduled<Void>?, rTask: Task<Void, Never>?
  private var ex: HTTPExchange?, started: HTTPExchange?, term: Term?, fail: ComposeFailure?, tFail: ComposeFailure?, head: ResHead?, trailers: Hdrs?, col = Buf()
  init(_ id: UUID, _ loop: EL, _ env: ProxyEnv, _ resLim: Int, _ body: OwnedBodyData) {
    (eventLoop, self.resLim, self.body, promise) = (loop, max(0, resLim), body, loop.makePromise())
    super.init(contextID: id, eventLoop: loop, environment: env, limits: .init())
  }
  func start(_ head: ReqHead, _ target: ReqTarget, _ sc: String, _ pol: ExecPolicy, _ prov: Prov, _ dl: NIODeadline? = nil, _ tFail: ComposeFailure? = nil) {
    precondition(!didStart)
    guard term == nil else { return }
    if let dl, let tFail {
      self.tFail = tFail
      armTO(dl)
    }
    let e = HTTPExchange(head, target, sc, self, self, .init(), pol: pol, prov: prov)
    (didStart, started) = (true, e)
    guard term == nil else { return }
    e.execute()
    pumpBody()
  }
  func cancel(_ f: ComposeFailure) {
    guard term == nil else { return }
    if ended, ex?.dropUpload() == true, term != nil { return }
    fail = fail ?? f
    ex?.cancel(reason: f.message)
    if term == nil { end(.abort) }
  }
  private func armTO(_ d: NIODeadline) {
    (dl, tGen) = (d, tGen &+ 1)
    let g = tGen
    tTask = eventLoop.at(d, self) {
      guard $0.tGen == g, let f = $0.tFail else { return }
      $0.tTask = nil
      $0.cancel(f)
    }
  }
  override func breakpointPauseChanged(_ paused: Bool) {
    guard term == nil else { return }
    if paused {
      pauses += 1
      guard pauses == 1, let d = dl.pop() else { return }
      tTask.stop()
      (rem, tGen) = (max(.zero, d - .now()), tGen &+ 1)
    } else if pauses > 0 {
      pauses -= 1
      if pauses == 0, let r = rem.pop() { armTO(.now() + r) }
    }
  }
  func flush() {}
  func finish(keepAlive: Bool, after: Future<Void>?, discardUpload: Bool) { end(.fin) }
  func abort(_ error: Error) { end(.abort) }
  override func register(_ e: HTTPExchange, streamID: Int?) -> Bool {
    guard term == nil, ex == nil, !didStart else { return false }
    ex = e
    return true
  }
  override func unregister(_ e: HTTPExchange) {
    guard ex === e else { return }
    ex = nil
    eventLoop.onLoop { [self] in if term == nil { end(.abort) } }
  }
  func write(_ part: SrvRes) -> Future<Void> {
    guard term == nil else { return eventLoop.fail(TxError.closed) }
    switch part {
    case .head(let r): if !r.status.isInterim, head == nil { head = r }
    case .body(.byteBuffer(let b)):
      let n = b.len, room = max(0, resLim - col.len)
      rxB += UInt64(n)
      if room > 0, var s = b.getSlice(at: b.readerIndex, length: min(room, n)) { col.writeBuffer(&s) }
      if n > room { trunc = true }
    case .body(.fileRegion(let r)): (rxB, trunc) = (rxB + UInt64(r.readableBytes), true)
    case .end(let fs):
      (trailers, ended) = (fs, true)
      if !bEnd { eventLoop.onLoop { [self] in if term == nil { ex?.dropUpload() } } }
    }
    return eventLoop.ok
  }
  func setReading(_ on: Bool) {
    let res = on && !reading
    reading = on
    if res { eventLoop.onLoop { self.pumpBody() } }
  }
  private func pumpBody() {
    guard !feeding else { return }
    feeding = true
    defer { feeding = false }
    while term == nil, !ended, let e = ex, !bEnd, rTask == nil {
      guard off < body.size else {
        bEnd = true
        releaseBody()
        e.receiveRequest(.end(nil))
        continue
      }
      guard reading else { return }
      rTask = body.nextChunk(offset: off, step: 65_536, on: eventLoop) { [self] r in
        rTask = nil
        guard term == nil, let e = ex else {
          releaseBody()
          return finishIfSettled()
        }
        guard case .success(let d) = r else { return cancel(.init(.bodyUnavailable)) }
        off += Int64(d.count)
        e.receiveRequest(.body(Buf(bytes: d)))
        pumpBody()
      }
    }
  }
  private func releaseBody() {
    guard rTask == nil else { return }
    body.cancel()
    body = .bytes(Data())
  }
  private func end(_ how: Term) {
    guard term == nil else { return }
    (term, reading, dl, rem, tGen) = (how, false, nil, nil, tGen &+ 1)
    rTask?.cancel()
    tTask.stop()
    releaseBody()
    upstreamPool.shutdown(error: nil).onLoop { [self] _ in
      pClosed = true
      finishIfSettled()
    }
    finishIfSettled()
  }
  private func finishIfSettled() {
    guard let term, pClosed, rTask == nil, !done else { return }
    done = true
    let fid = started?.flowID, lf = started?.locFail, del: ComposeDelivery = started?.upHeadRx == true ? .answered : (started?.upReqSent == true ? .unknown : .notSent)
    func delivered(_ full: Bool) -> ComposeResponse? {
      head.flatMap {
        $0.status == .switchingProtocols ? nil : ComposeResponse(
          status: Int($0.status.code), reason: $0.status.reasonPhrase,
          headers: $0.headers.fields.filter { $0.name.lwr != "transfer-encoding" },
          body: Data(col.view), bodyBytes: rxB, truncated: trunc, trailers: full ? trailers?.fields ?? [] : [])
      }
    }
    let part = lf == nil ? delivered(false) : nil
    let out: ComposeResult = if let fail { .init(flowID: fid, response: nil, failure: fail, partialResponse: part, delivery: del) }
    else if let c = lf { .init(flowID: fid, response: nil, failure: .init(code: c.rawValue, message: started?.locFailMsg ?? ""), delivery: del) }
    else if term == .fin, ended, let res = delivered(true) { .init(flowID: fid, response: res, failure: nil, delivery: del) }
    else { .init(flowID: fid, response: nil, failure: .init(.responseIncomplete), partialResponse: part, delivery: del) }
    (started, ex, body, head, trailers, col) = (nil, nil, .bytes(Data()), nil, nil, Buf())
    promise.succeed(out)
  }
}
final class HTTPExchange {
  private final class Transfer {
    var src: BodySrc?, exact: BodyCont?, stream: UUID?, plan: FramingPlan?
    var tail: [BodyTailPart] = [], off: Int64 = 0, busy = false, wr: Future<Void>?, task: Task<Void, Never>?
    var isPrefix: Bool { exact == nil }
    var prefixEnd: Bool { tail.contains { if case .end = $0 { true } else { false } } }
    init(_ src: BodySrc?, _ exact: BodyCont? = nil, _ stream: UUID? = nil, _ tail: [BodyTailPart] = []) { (self.src, self.exact, self.stream, self.tail) = (src, exact, stream, tail) }
    func release() {
      task.stop()
      if let s = src.pop() { if let wr { wr.whenComplete { _ in s.cancel() } } else { s.cancel() } }
    }
  }
  private final class Side {
    var delayed = false, dTimer: Scheduled<Void>?, peeked = false, peekSrc: BodySrc?, peekVer: WireVer = .http1_1
    var xfer: Transfer?, tap: BodyTap?, def: BodyPeek?, pendB = 0
    func arm(_ ms: Int, _ loop: EL, _ f: @escaping () -> Void) { (delayed, dTimer) = (true, loop.after(.milliseconds(Int64(ms)), self) {
      $0.dTimer = nil
      f()
    }) }
    func drop(_ all: Bool = false, tap: Bool = false) {
      peekSrc.stop()
      xfer.pop()?.release()
      if all || tap {
        self.tap.stop()
        def = nil
      }
      if all { dTimer.stop() }
    }
  }
  let reqHead: ReqHead, target: ReqTarget, dn: DownstreamWriter, conn: OutboundConn, upgrade: Bool, adm: TrafficAdmission, endStream: Bool
  private let scheme: String, pol: ExecPolicy, req = Side(), res = Side()
  private(set) var rules: RuleSession?, effM: HTTPMethod?, locFail: FailCode?, locFailMsg: String?, upReqSent = false, upHeadRx = false
  private(set) var rec: FlowRecorder?, reqDone = false, resStageOn = false, done = false, attempt = 0, lease: UpLease?
  private var effT: ReqTarget?, route: UpRoute?, resStage: (ResHead, @escaping (ResHead) -> Void) throws -> Void = { $1($0) }
  private var pend: [CliReq] = [], resPend: [CliRes] = [], pendDef = 0, dnWr = 0
  private var gate: BodyGate?, pendComp: (ts: Hdrs?, req: Bool, fin: () -> Void)?, keepSelf: HTTPExchange?, colTs: Hdrs?, resTs: Hdrs?, lastProv: Prov?, pendWS: WSPendingHandshake?
  lazy var bodyIO: BodyFileIO? = env.bodyRuntime.flatMap { rt in env.fileIOPool.map { rt.makeIO(loop, $0) } }
  var loop: EL { dn.eventLoop }
  var cache: PatCache { env.rules?.patternCache ?? .shared }
  var flowID: Int? { rec?.id }
  private var env: ProxyEnv { conn.env }
  private var lim: PxLim { env.bodyRuntime?.effectiveLimits ?? PxLim() }
  private var dnVer: WireVer { dn.version == .http2 ? .http2 : (reqHead.version == .http1_0 ? .http1_0 : .http1_1) }
  private var ka: Bool, reqB: Bool, resB = false, upDrop = false, resDone = false, locClaim = false, locBusy = false, locHead = false, anyRes = false, loc100 = false
  private var upg = false, upReuse = true, fwd = true, resRep = false, waitWr = false, resEndQ = false, remBound = false, reqTapFed = false, locColEnd = false, locColOK = true
  private var reqCh = false, resBodyOK = true, resCh = false
  private var locBody: OwnedBodyData?, locOff: Int64 = 0, locGen: UUID?, dirTask: Task<Void, Never>?, locTask: Task<Void, Never>?
  private var upTimer: Scheduled<Void>?, acq: UpTicket?, replay: RequestReplayBuffer?, lastWr: Future<Void>?, upDst: WireVer?, dnDst: WireVer?
  private func side(_ d: PDir) -> Side { d == .request ? req : res }
  private func live(_ g: Int) -> Bool { !done && attempt == g }
  private func ver(_ v: HTTPVersion) -> WireVer { WireVer(v) ?? .http1_1 }
  private func resMsg(_ h: ResHead) -> MHead { .response(status: Int(h.status.code), reason: h.status.reasonPhrase, headers: h.headers.fields) }
  func takePeek(_ d: PDir) -> BodySrc? { side(d).peekSrc.pop() }
  func bpPaused(_ p: Bool) {
    conn.breakpointPauseChanged(p)
    rec?.setPaused(p)
  }
  func bpFailed(_ r: BreakpointEndReason) {
    let c: FailCode = r == .expired ? .breakpointTimeout : .breakpointCancelled
    fail(r == .expired ? .gatewayTimeout : .badGateway, c, FailText.breakpoint(c))
  }
  func reqReadDone() {
    reqB = false
    lease?.flush()
  }
  func resReadDone() {
    resB = false
    dn.flush()
  }
  init(_ clientHead: ReqHead, _ target: ReqTarget, _ scheme: String, _ dn: DownstreamWriter, _ conn: OutboundConn, _ tx: HTTPTransportMetadata, end: Bool = false, batch: Bool = false, pol: ExecPolicy = .init(), prov: Prov = .passive) {
    (reqB, self.pol, endStream) = (batch, pol, end)
    var h = clientHead
    h.uri = target.originForm
    h.headers.drop("proxy-connection")
    if !h.headers.contains(name: "host") { h.headers.add("Host", target.hostHeader) }
    (reqHead, self.target, self.dn, self.conn, self.scheme) = (h, target, dn, conn, scheme)
    let tp = conn.env.traffic?.current(), up = h.headers.isUpgrade, mt = HTTPMessageTarget(scheme: scheme, host: target.host, port: target.port, method: h.method.rawValue, pathAndQuery: target.originForm)
    adm = tp.flatMap { $0.affectsExchanges ? $0.admission(request: mt, explicitSend: pol.virtualClient) : nil } ?? .unchanged
    (upgrade, ka) = (up, (dn.version == .http2 || clientHead.isKeepAlive) && !up)
    guard conn.register(self, streamID: tx.downstreamStreamID) else {
      cancel(reason: L10n.string("proxyFailure.clientDisconnected"))
      return
    }
    let rp = pol.rulesEnabled && adm.appliesRules ? env.rules : nil, pub = rp?.active()
    let store = pol.recordsWhilePaused ? env.recording.store : env.recording.activeStore
    rec = adm.records ? store.map {
      FlowRecorder(store: $0, scheme: scheme, method: h.method.rawValue, host: target.host, port: target.port, path: target.originForm,
        requestHeaders: clientHead.headers, client: conn.knownClient, eventLoop: loop, transport: tx,
        virtualClient: pol.virtualClient, holdPublication: pub?.canHideAtRequestPoint == true)
    } : nil
    conn.bindShaping(host: target.host, port: target.port)
    if prov != .passive { lastProv = prov }
    if let rec {
      if prov != .passive { rec.setProv(prov) }
      if case .block(let id) = adm.action { rec.mergeTools { $0.blockedByEntry = id } }
      if let r = tp?.conditions.resolve(host: target.host, port: target.port) { rec.mergeTools { $0.networkCondition = r.label } }
      conn.onClient(rec.setClient)
      rec.setConnInfo(.init(clientIP: conn.clientIP, downstreamTLSVersion: conn.downstreamTLSVersion))
      pendWS = WSPendingHandshake(request: clientHead, budget: env.recording.store.webSocketBudget)
    }
    if let rp, let pub {
      let rt = env.bodyRuntime, sess = RuleSession(pub, rp.hits, .request(mt, headers: h.headers.fields), prov, conn, dn.version, pol.virtualClient, { [weak rec] in rec?.comment }, { rt?.effectiveLimits ?? PxLim() }, rp.patternCache)
      rules = sess
      if pub.requirements.completion { rec?.completionHook = sess.completion }
    }
    conn.whenForwardingAllowed { [weak self] in
      self?.flushPend()
      self?.syncRead()
    }
  }
  private func activateGate(_ g: BodyGate, _ dir: PDir, _ exps: [String] = []) {
    gate = g
    g.start()
    if dir == .request {
      if gate === g, !exps.isEmpty { send100() }
      syncRead()
    } else { lease?.setReading(g.canRead) }
  }
  private func planExact(_ d: PDir, _ edited: MHead, _ dst: WireVer, _ method: String) throws -> FramingPlan? {
    guard let t = side(d).xfer, let ex = t.exact else { return nil }
    let plan = try HTTPWire.plan(orig: ex.original, edited: edited, body: ex.descriptor, src: ex.version, dst: dst, method: method)
    t.plan = plan
    if let rules {
      var os = plan.outcomes
      if d == .response, ex.ignoredBodyEdit, !os.contains(.breakpointBodyIgnored) { os.append(.breakpointBodyIgnored) }
      rules.addBodyOutcomes(os, d)
      syncProv()
    }
    return plan
  }
  func execute(decided: Result<RequestRuleDecision, Error>? = nil) {
    if let rules, !done, rules.snap.requirements.clientApp, !pol.virtualClient, !conn.forwardingAllowed { return conn.whenForwardingAllowed { [weak self] in self?.execute() } }
    let blocked: Bool = if case .block = adm.action { true } else { false }
    if decided == nil, let rules, !done, !upgrade, !req.peeked, !blocked, rules.snap.requirements.requestBody {
      let a = rules.reqBodyNeed(cache)
      if a.needsBody {
        let w = reqHead.headers, v = ver(reqHead.version)
        (req.peeked, req.peekVer) = (true, v)
        if startPeek(.request, w, v, v == .http2 ? endStream : !(w.hasTE || w.hasCL), a, { [weak self] peek in
          guard let self, let r = self.rules else { return }
          let rc = rec
          r.prepReqAsync(peek, lim, cache, loop).onLoop { [weak self] out in if let self, !done { execute(decided: out) } else { rc?.publish() } }
        }) { return }
      }
    }
    defer { rec?.publish() }
    if blocked, !done { return fail(.forbidden, .blockedByList, FailText.blocked(target.authority)) }
    guard let rules, !done else { return dispatch(reqHead, target) }
    let cont: RuleCont
    do {
      defer { syncProv() }
      let d = try decided?.get() ?? rules.prepReq(lim)
      if let tap = req.tap, !reqTapFed {
        reqTapFed = true
        for case .body(.byteBuffer(let b)) in pend { tap.tap(b) }
        if reqDone { tap.finish() }
        if let p = req.def.pop() { tapSettled(p, .request) }
      }
      if d.delayMilliseconds > 0, !req.delayed, !done { return req.arm(d.delayMilliseconds, loop) { [weak self] in if let self, !done { execute(decided: .success(d)) } } }
      let v = ver(reqHead.version)
      if let mode = d.breakpoint {
        guard let coord = env.breakpoints else { throw RuleFailure.unsupported("requestBreakpoint") }
        try coord.validatePauseMode(mode, bodySupported: bodyIO != nil)
      }
      cont = try rules.continuation(d)
      if let mode = d.breakpoint, let coord = env.breakpoints {
        let (head, kind): (MHead, BreakpointRouteKind) = if case .network(let eff, _) = cont { (eff, .network) } else { (d.effectiveHead, .local) }
        if try installBP(coord, .request, mode, kind, rules.origReq, head, d.matches, v, reqHead.method.rawValue, .request(cont), { self.runCont(cont) }) { syncRead() }
        return
      }
      if !d.bodyRewrites.isEmpty, case .network(let eff, _) = cont {
        let w = reqHead.headers, len = w.clInt64, exps = w["expect"], framed = v == .http2 ? !endStream : (w.hasTE || (len ?? 0) > 0)
        if !framed || !Self.expect100(exps) { skipRW(d.bodyRewrites, framed ? .bodySkippedUnavailable : .bodySkippedNoBody, .request) }
        else if startRW(.request, d.bodyRewrites, eff, v != .http2 && w.hasTE ? nil : len, v, exps, { self.runCont(cont) }) { return }
      }
    } catch { return failRule(error) }
    runCont(cont)
  }
  private func installBP(
    _ coord: BPCoord, _ dir: PDir, _ mode: BreakpointPauseMode, _ kind: BreakpointRouteKind, _ orig: MHead, _ eff: MHead,
    _ ms: RuleMatchSummary, _ ver: WireVer, _ method: String, _ cont: BreakpointGate.Continuation, _ onBypass: () -> Void) throws -> Bool {
    guard let rules else { return false }
    let now = coord.clock.now, tok = BPTk(ticketID: .init(), generation: 0, revision: rules.snap.revision)
    let t = BPTicket(token: tok, contextID: conn.contextID, flowID: rec?.id, direction: dir, originalHead: orig, effectiveHead: eff,
      routeKind: kind, source: rules.prov.source, mode: mode, state: .pausedHeaders,
      matchedAt: now, deadline: now + .seconds(Int64(coord.limits.ticketSeconds)), matches: ms)
    let g = BreakpointGate(self, coord, dir, ver, method)
    gate = g
    do {
      guard try g.pause(t, cont) else {
        gate = nil
        onBypass()
        return false
      }
      if dir == .response { lease?.setReading(g.canRead) }
      if let id = rec?.id {
        let alive: Bool
        if remBound { alive = env.recording.store.flow(id) != nil } else {
          remBound = true
          alive = env.recording.store.registerFlowRemoval(flowID: id) { [weak coord] in coord?.revoke(flowIDs: [id], reason: .cancelled) }
        }
        if !alive { coord.revoke(flowIDs: [id], reason: .cancelled) }
      }
      return true
    } catch {
      g.abandon()
      if let m = error as? HTTPMutationError { throw RuleFailure.rejected(m) }
      if error is RuleFailure { throw error }
      if let e = error as? FSErr { failBody(e, dir) } else { fail(.serviceUnavailable, .breakpointCapacity, FailText.breakpoint(.breakpointCapacity)) }
      return false
    }
  }
  private func startRW(_ dir: PDir, _ steps: [BodyRewriteStep], _ eff: MHead, _ exp: Int64?, _ ver: WireVer, _ exps: [String] = [], _ onDone: @escaping () -> Void) -> Bool {
    guard rules != nil else { return false }
    let s = side(dir)
    if s.xfer?.isPrefix == true { return skipRW(steps, .bodySkippedTooLarge, dir) }
    guard let io = bodyIO else { return skipRW(steps, .bodySkippedUnavailable, dir) }
    let gen = attempt
    do {
      let rw = try BodyRewriteGate(self, io, dir, steps, eff, exp, ver, s.peekSrc, { [weak self] cont, os in
        guard let self, live(gen), let rules else { return cont.source.cancel() }
        if (gate as? BodyRewriteGate)?.dir == dir { gate = nil }
        acceptBody(cont, dir)
        rules.addRWOutcomes(os, dir)
        syncProv()
        onDone()
      }, { [weak self] f, os in
        guard let self, live(gen) else { return }
        rules?.addRWOutcomes(os, dir)
        syncProv()
        let (code, st): (FailCode, Status) = f == .tooLarge ? (.rewriteBodyTooLarge, dir == .request ? .payloadTooLarge : .badGateway) : (f == .timedOut ? (.rewriteBodyTimeout, .gatewayTimeout) : (.rewriteBodyUnavailable, .badGateway))
        fail(st, code, FailText.rewrite(code, lim.rewriteBodyBytes / 1_048_576))
      })
      s.peekSrc = nil
      activateGate(rw, dir, exps)
      return true
    } catch { return skipRW(steps, (error as? BodyFail) == .tooLarge ? .bodySkippedTooLarge : .bodySkippedUnavailable, dir) }
  }
  @discardableResult private func skipRW(_ steps: [BodyRewriteStep], _ c: RuleOutcomeCode, _ dir: PDir) -> Bool {
    if let rules {
      rules.addRWOutcomes(steps.map { .init(ruleID: $0.ruleID, code: c, actionIndex: $0.actionIndex) }, dir)
      if dir == .response || c == .bodySkippedAborted { syncProv() }
    }
    return false
  }
  func runCont(_ cont: RuleCont) {
    guard let rules, !done else { return }
    switch cont {
    case .local(let a): if let assets = env.assets { startAsset(a, assets) } else { failRule(RuleFailure.unsupported("mapLocal")) }
    case .localDirectory(let r): startDir(r)
    case .generated(let r): startLocal(.response(status: r.status, reason: r.reason, headers: r.headers), .bytes(r.body), gen: true)
    case .close(let m, let name): if claimLocal() { cancel(reason: FailText.ruleClosed(name), closing: m) }
    case .network(.response, _): preconditionFailure()
    case .network(.request(let eff, let fs), _):
      let rem = eff != rules.origTarget
      var h = reqHead
      (h.method, h.uri, h.headers) = (HTTPMethod(rawValue: eff.method), eff.pathAndQuery, Hdrs(fields: fs))
      adoptPeek(.request(eff, headers: fs), .request)
      dispatch(h, rem ? EffectiveRoute.target(eff) : target, eff.scheme, rem, req.xfer == nil) { [weak self] head, resume in try self?.applyResRules(head, false, resume: resume) }
    }
  }
  private func applyResRules(_ orig: ResHead, _ isLocal: Bool, decided: Result<ResponseRuleDecision, Error>? = nil, resume: @escaping (ResHead) -> Void) throws {
    guard let rules else { return resume(orig) }
    if resRep {
      locColOK = HTTPWire.bodyAllowed(reqHead.method, orig.status)
      return resume(orig)
    }
    let head = resMsg(orig), gen = attempt
    if decided == nil, !done {
      let a: BodyNeedAssessment = rules.snap.requirements.responseBody && !upgrade && orig.status != .switchingProtocols ? rules.resBodyNeed(head, cache) : .none
      let needsReq: Bool = if req.peeked, let b = rules.reqDec?.carry?.requestBody { switch b { case .text, .readOnlyText, .empty: true default: false } } else { false }
      if a.needsBody || needsReq {
        res.peeked = a.needsBody
        let eval: (BodyPeek) -> Void = { [weak self] peek in
          guard let self, let r = self.rules else { return }
          lease?.setReading(false)
          r.prepResAsync(head, isLocal, lim, cache, peek, loop).onLoop(self) { s, out in
            guard s.live(gen), s.resStageOn else { return }
            do { try s.applyResRules(orig, isLocal, decided: out, resume: resume) } catch { s.failRule(error, .responseUntranslatable) }
          }
        }
        if a.needsBody, startPeek(.response, orig.headers, ver(orig.version), !HTTPWire.bodyAllowed(effM ?? reqHead.method, orig.status), a, eval) { return }
        if !a.needsBody || needsReq { return eval(.notCollected) }
      }
    }
    defer { syncProv() }
    let r = try decided?.get() ?? rules.prepRes(head, isLocal, lim)
    if let p = res.def.pop() { tapSettled(p, .response) }
    if gate is BodyPeeker { gate = nil }
    if !res.delayed {
      if !r.recordedRequestActions.isEmpty { rec?.applyRecorded(r.recordedRequestActions, rules.allow, cache, lim) }
      if r.delayMilliseconds > 0, !done {
        lease?.setReading(false)
        return res.arm(r.delayMilliseconds, loop) { [weak self] in
          guard let self, live(gen), resStageOn else { return }
          do { try applyResRules(orig, isLocal, decided: .success(r), resume: resume) } catch { failRule(error, .responseUntranslatable) }
        }
      }
    }
    if let rep = r.replacement {
      if case .close(let m) = rep.kind { return cancel(reason: FailText.ruleClosed(rules.ruleName(rep.ruleID)), closing: m) }
      guard !done else { return }
      (resRep, resB) = (true, false)
      rec?.discardOrigRes()
      res.drop(tap: true)
      if case .generated(let g) = rep.kind { startLocal(.response(status: g.status, reason: g.reason, headers: g.headers), .bytes(g.body), gen: true) }
      else if case .file(let a) = rep.kind { if let assets = env.assets { startAsset(a, assets) } else { failRule(RuleFailure.unsupported("mapLocal")) } }
      return
    }
    let wrapped: (ResHead) -> Void = res.peekSrc == nil ? resume : { [weak self] s in
      self?.adoptPeek(r.effectiveHead, .response)
      resume(s)
    }
    var staged = orig
    staged.headers = Hdrs(fields: r.effectiveHead.headers)
    if let c = r.statusRewrite { staged.status = r.statusReason.map { .custom(code: UInt(c), reasonPhrase: $0) } ?? Status(statusCode: c) }
    if isLocal { locColOK = HTTPWire.bodyAllowed(reqHead.method, staged.status) }
    let rm = effM ?? reqHead.method, v = ver(orig.version)
    guard let mode = r.breakpoint else {
      if r.bodyRewrites.isEmpty || !startRW(.response, r.bodyRewrites, r.effectiveHead, HTTPWire.bodyAllowed(rm, orig.status) ? orig.headers.clInt64 : 0, v, [], { wrapped(staged) }) { wrapped(staged) }
      return
    }
    guard let coord = env.breakpoints else { throw RuleFailure.unsupported("responseBreakpoint") }
    _ = try installBP(coord, .response, mode, isLocal ? .local : .network, head, r.effectiveHead, r.matches, v, rm.rawValue, .response(staged, wrapped)) { wrapped(staged) }
  }
  private func dropGate() {
    if let rw = gate as? BodyRewriteGate { skipRW(rw.steps, .bodySkippedAborted, rw.dir) }
    gate.pop()?.abandon()
  }
  private func syncProv() {
    guard let rules else { return }
    rec?.apply(rules.drainAnns())
    let p = rules.prov
    guard let m = p.ruleMatches, m.total > 0 || !m.outcomes.isEmpty, p != lastProv, let rec else { return }
    rec.setProv(p)
    lastProv = p
  }
  private func startPeek(_ dir: PDir, _ hs: Hdrs, _ v: WireVer, _ noBody: Bool, _ a: BodyNeedAssessment, _ onRes: @escaping (BodyPeek) -> Void) -> Bool {
    guard let rules else { return false }
    let lim = self.lim, s = side(dir)
    switch BodyPeekRules.classify(headers: hs.fields, knownLength: nil, isHeadOrNoBody: noBody, limits: lim) {
    case .empty:
      onRes(.empty)
      return true
    case .skip(let c):
      onRes(.skipped(c))
      return true
    case .collect: break
    }
    let plan = rules.snap.bodyMatchPlan(for: dir), gen = attempt
    if !a.requiresPreForwardHold && !a.needsMaterializedText {
      if s.tap == nil { s.tap = BodyTap(loop, env.bodyRuntime?.budgets, hs.fields, plan, lim, cache, a.allowsEarlyDecision) { [weak self] p in if let self, attempt == gen { tapSettled(p, dir) } } }
      return false
    }
    let hasCons = rules.snap.evaluationOrder.contains { r in
      !r.actions.isEmpty && !r.actions.allSatisfy(\.kind.isConnectOnly) && r.actions.contains {
        if case .breakpoint(let sd, _) = $0.kind { sd == dir } else if case .rewriteBody(let sd, _) = $0.kind { sd == dir } else { false }
      }
    }
    let exps = dir == .request ? hs["expect"] : []
    guard (dir == .response || Self.expect100(exps)), let io = bodyIO else {
      onRes(.skipped(.bodySkippedUnavailable))
      return true
    }
    s.peekVer = v
    func skip() {
      if dir == .request { syncRead() }
      onRes(.skipped(.bodySkippedUnavailable))
    }
    do {
      let pk = try BodyPeeker(self, io, lim, hs.hasTE ? nil : hs.clInt64.flatMap { $0 >= 0 ? $0 : nil }, hs.fields, dir, plan, a.needsMaterializedText, a.allowsEarlyDecision && !hasCons, { [weak self] c in
        guard let self, live(gen) else {
          if case .complete(let src, _) = c { src.cancel() } else if case .prefix(let src, _, _) = c { src?.cancel() }
          if dir == .request { self?.rec?.publish() }
          return
        }
        if case .complete(let src, let pk) = c {
          if dir == .request, gate is BodyPeeker { gate = nil }
          s.peekSrc = src
          onRes(pk)
        } else if case .prefix(let src, let t, let pk) = c {
          if gate is BodyPeeker { gate = nil }
          if src != nil || !t.isEmpty { s.xfer = Transfer(src, nil, nil, t) }
          if dir == .request { syncRead() }
          onRes(pk)
        }
      }, { [weak self] f in
        guard let self, live(gen) else { return }
        let taken = (gate as? BodyPeeker)?.received ?? 0
        if gate is BodyPeeker, dir == .request || taken == 0 { gate = nil }
        guard taken > 0 else { return skip() }
        let code: FailCode = dir == .request ? (f == .timedOut ? .peekBodyTimeout : .peekBodyUnavailable) : (f == .timedOut ? .peekResponseBodyTimeout : .peekResponseBodyUnavailable)
        fail(f == .timedOut ? .gatewayTimeout : .badGateway, code, FailText.peek(code))
        if dir == .request { rec?.publish() }
      })
      activateGate(pk, dir, exps)
    } catch { skip() }
    return true
  }
  private func tapSettled(_ p: BodyPeek, _ dir: PDir) {
    side(dir).tap = nil
    guard !done, let rules else { return tryEndComp() }
    guard (dir == .request ? rules.reqDec != nil : rules.resDec != nil) else { return side(dir).def = p }
    pendDef += 1
    (dir == .request ? rules.defReqBody(p, lim, cache, loop) : rules.defResBody(p, lim, cache, loop)).onLoop(self) { s, _ in
      s.pendDef -= 1
      if !s.done { s.syncProv() }
      s.tryEndComp()
    }
  }
  private func hasTap(_ reqInc: Bool) -> Bool { pendDef > 0 || res.tap?.isSettled == false || (reqInc && req.tap?.isSettled == false) }
  private func adoptPeek(_ h: MHead, _ dir: PDir) {
    let s = side(dir)
    guard let src = s.peekSrc.pop() else { return }
    guard !done, s.xfer?.exact == nil else { return src.cancel() }
    acceptBody(.init(source: src, original: h, descriptor: .init(length: src.size, complete: true, changed: false, trailers: src.trailers), bytesChanged: false, version: s.peekVer), dir)
  }
  private func dispatch(_ inHead: ReqHead, _ t: ReqTarget, _ sc: String? = nil, _ rem: Bool = false, _ allowReplay: Bool = true, _ stage: ((ResHead, @escaping (ResHead) -> Void) throws -> Void)? = nil) {
    precondition(route == nil && effT == nil)
    var h = inHead, st = stage ?? { $1($0) }
    (effT, effM) = (t, h.method)
    let rsc = sc ?? scheme
    do {
      if adm.appliesNoCaching, !MVal.isUpgradeCandidate(h.headers.fields) {
        func nc(_ fs: [HFld], _ dir: PDir, _ status: Int? = nil) throws -> Hdrs {
          do { return Hdrs(fields: try NoCaching.apply(fs, direction: dir, status: status, upgradeCandidate: false)) } catch let e as HTTPMutationError { throw RuleFailure.rejected(e) }
        }
        h.headers = try nc(h.headers.fields, .request)
        let inner = st
        st = { resH, resume in
          var ed = resH
          ed.headers = try nc(resH.headers.fields, .response, Int(resH.status.code))
          try inner(ed, resume)
        }
        rec?.mergeTools { $0.noCaching = true }
      }
      route = try EffectiveRoute.resolve(t, scheme: rsc, upgrade: upgrade, remapped: rem || pol.rejectsListener, listeners: env.listeners, http1Only: pol.http1Only)
    } catch { return failRule(error) }
    resStage = st
    guard !done, fwd else { return }
    if rem { rec?.setOrigin(rsc, t.host, t.port) }
    if allowReplay, !loc100, pol.retry == .existingProxyPolicy {
      var buf = RequestReplayBuffer(head: h)
      pend.forEach { buf.append($0) }
      replay = buf
    }
    pushReq(.head(h))
    guard !done, fwd else { return }
    pend.insert(pend.removeLast(), at: 0)
    acquire(false)
  }
  private func routeReq(_ part: CliReq) {
    if let g = gate, g.dir == .request, g.isCollecting {
      if case .body(.byteBuffer(let b)) = part { g.append(b) } else if case .end(let t) = part { g.finishBody(t?.fields ?? []) }
    } else if let t = req.xfer, t.isPrefix {
      if case .body(.byteBuffer(let b)) = part, b.len > 0 { t.tail.append(.body(b.copy)) } else if case .end(let fs) = part { t.tail.append(.end(fs?.fields ?? [])) }
    } else if fwd { send(part) }
  }
  private func routeRes(_ part: CliRes, _ allowGate: Bool, _ finTap: Bool) {
    let col = allowGate && gate?.dir == .response && gate?.isCollecting == true
    if col || res.xfer?.isPrefix == true {
      switch part {
      case .body(let b): if col { gate?.append(b) } else if b.len > 0 { res.xfer?.tail.append(.body(b.copy)) }
      case .end(let ts):
        let fs = ts?.fields ?? []
        colTs = ts
        rec?.closeEnd(rec!.responseStream, .upstreamResponse, true, fs)
        if finTap { res.tap?.finish() }
        if col { gate?.finishBody(fs) } else { res.xfer?.tail.append(.end(fs)) }
      case .head: failBody(FSErr(.lengthMismatch), .response)
      }
      return
    }
    if finTap, case .end = part { res.tap?.finish() }
    if resStageOn {
      guard !resEndQ else { return }
      switch part {
      case .head: fail(.badGateway, .responseUntranslatable, Dialer.describe(WireError.invalidFraming))
      case .body(let b) where b.len > 0: if resvPend(b.len, .response) { resPend.append(.body(b.copy)) }
      case .end(let fs) where resvPend(max(1, fs?.estimatedBytes ?? 0), .response):
        resPend.append(part)
        resEndQ = true
      default: break
      }
    } else if let lease { deliver(part, lease) }
  }
  func receiveRequest(_ part: SrvReq, batched: Bool = false) {
    guard !done else { return }
    if batched { reqB = true }
    switch part {
    case .head: assertionFailure()
    case .body(let b):
      rec?.reqBody(b)
      if reqTapFed { req.tap?.tap(b) }
      routeReq(.body(.byteBuffer(b)))
    case .end(let ts):
      guard !reqDone else { return }
      reqDone = true
      rec?.endReq(trailers: ts)
      if reqTapFed { req.tap?.finish() }
      routeReq(.end(ts))
      finishIfDone()
    }
    syncRead()
  }
  private func acquire(_ fresh: Bool) {
    guard !done, fwd, let route else { return }
    let gen = attempt, a = conn.upstreamPool.acquire(route: route, forceFresh: fresh, sink: UpstreamSink(ex: self, att: gen))
    acq = a
    a.futureResult.onLoop { [weak self] r in
      guard let self, live(gen) else {
        if case .success(let l) = r { l.release(reusable: false) }
        return
      }
      acq = nil
      if case .success(let l) = r {
        lease = l
        l.setReading(dn.isWritable)
        flushPend()
        syncRead()
      } else if let e = r.err { upstreamClosed(error: e, attempt: gen) }
    }
  }
  private func send(_ part: CliReq) {
    if upDrop { return }
    replay?.append(part)
    if let lease, conn.forwardingAllowed {
      writeUp(part, lease)
      if !reqB || part.isEnd { lease.flush() }
    } else { pushReq(part) }
  }
  private func resvPend(_ n: Int, _ dir: PDir) -> Bool {
    guard n <= conn.limits.pendingBytesPerExchange - (req.pendB + res.pendB), conn.reservePendingBytes(n) else {
      let r = Dialer.describe(TxError.pendingBytesExceeded)
      fail(.badGateway, .pendingBytesExceeded, FailText.unreachable((effT ?? target).authority, r), r)
      return false
    }
    side(dir).pendB += n
    return true
  }
  private func dropPend(_ dir: PDir) {
    if dir == .request { pend.removeAll() } else { (resPend, resEndQ) = ([], false) }
    conn.releasePendingBytes(side(dir).pendB)
    side(dir).pendB = 0
  }
  private func pushReq(_ part: CliReq) {
    let (n, owned): (Int, CliReq) = switch part {
    case .head(let h): (h.uri.utf8.count + h.method.rawValue.utf8.count + h.headers.estimatedBytes, part)
    case .body(.byteBuffer(let b)): (b.len, .body(.byteBuffer(b.copy)))
    case .body(.fileRegion(let r)): (r.readableBytes, part)
    case .end(let t): (t?.estimatedBytes ?? 0, part)
    }
    if case .body(.byteBuffer(let b)) = part, b.len == 0 { return }
    if resvPend(n, .request) { pend.append(owned) }
  }
  private func flushPend() {
    guard !done, conn.forwardingAllowed, let lease else { return }
    if !pend.isEmpty {
      let ps = pend
      dropPend(.request)
      for p in ps {
        guard !done, self.lease === lease else { return }
        writeUp(p, lease)
      }
      if !reqB || ps.contains(where: \.isEnd) { lease.flush() }
    }
    pump(.request)
  }
  @discardableResult private func writeUp(_ part: CliReq, _ lease: UpLease) -> Future<Void> {
    let tx: CliReq
    do {
      switch part {
      case .head(let h):
        guard let src = WireVer(h.version), let et = effT else { throw WireError.invalidFraming }
        let dst = lease.version == .http2 ? .http2 : (src == .http2 ? lease.version : src)
        let ed = MHead.request(.init(scheme: route?.scheme ?? scheme, host: et.host, port: et.port, method: h.method.rawValue, pathAndQuery: h.uri), headers: h.headers.fields)
        var out = try HTTPWire.request(h, target: et, src: src, dst: dst, end: endStream, plan: try planExact(.request, ed, dst, h.method.rawValue))
        if loc100 { out.headers.drop("expect") }
        (upDst, reqCh, tx) = (dst, try HTTPWire.codings(out.headers).last == "chunked", .head(out))
      case .body: tx = part
      case .end(let fs):
        let dst = upDst ?? lease.version
        tx = .end(try fs.flatMap { try HTTPWire.trailers($0, dst: dst, allowed: dst == .http2 || reqCh) })
      }
    } catch {
      fail(.badGateway, .requestUntranslatable, Dialer.describe(error))
      return loop.fail(error)
    }
    let gen = attempt, v = upDst, rc = rec, stream = req.xfer?.stream, fut = lease.write(tx)
    fut.onLoop { [weak self, weak lease] out in
      if (self?.attempt ?? gen) == gen {
        let ok = (try? out.get()) != nil
        rc?.onUpWrite(tx, v, lease?.streamID.map(Int.init), ok, stream)
        if ok, case .head = tx { self?.upReqSent = true }
      }
      guard let self, let e = out.err, let lease, live(gen), !resDone, self.lease === lease else { return }
      if isCleanUpstreamStreamClose(e) { upDrop = true } else { lease.cancel(error: e) }
    }
    return fut
  }
  private func writeDn(_ part: SrvRes, _ stream: UUID? = nil, _ records: Bool = true) -> Future<Void> {
    guard !done else { return loop.fail(TxError.closed) }
    dnWr += 1
    let gen = attempt, fut = dn.write(part), rc = records ? rec : nil
    fut.onLoop { [weak self] out in
      rc?.onDownWrite(part, stream, (try? out.get()) != nil)
      guard let self else { return }
      dnWr -= 1
      if live(gen) { if let e = out.err { cancel(reason: Dialer.describe(e)) } else { onDelivered() } }
    }
    if !resB || part.isEnd || !reqDone { dn.flush() }
    return fut
  }
  func send100() {
    guard !done, !loc100 else { return }
    (loc100, anyRes, replay) = (true, true, nil)
    lastWr = writeDn(.head(.init(version: dn.version == .http2 ? .http2 : reqHead.version, status: .continue)), nil, false)
    dn.flush()
  }
  func receiveResponse(_ part: CliRes, attempt: Int, batched: Bool = false) {
    guard live(attempt), !resDone, lease != nil else { return }
    if batched { resB = true }
    if case .body(let b) = part {
      rec?.resBody(b)
      res.tap?.tap(b)
    }
    routeRes(part, resStageOn, true)
  }
  private func deliver(_ part: CliRes, _ lease: UpLease) {
    switch part {
    case .head(let upH):
      (anyRes, replay) = (true, nil)
      let end = lease.responseHeaders?.endStream ?? false
      if upH.status.isInterim {
        if !loc100 || upH.status != .continue { writeResHead(upH, upH, true, end, lease) }
        return
      }
      rec?.resHead(upH, sid: lease.streamID.map(Int.init))
      rec?.setConnInfo(rules?.recordUpstream(lease) ?? ConnInfo.upstream(of: lease))
      (upHeadRx, resStageOn) = (true, true)
      let gen = attempt
      do {
        try resStage(upH) { [weak self] staged in
          guard let self, live(gen), resStageOn else { return }
          resStageOn = false
          writeResHead(staged, upH, false, end, lease)
          if res.xfer != nil { pump(.response) } else {
            let ps = resPend
            dropPend(.response)
            for p in ps {
              guard !done, let l = self.lease else { break }
              deliver(p, l)
            }
          }
          if !done { self.lease?.setReading(res.xfer == nil && dn.isWritable) }
        }
      } catch { failRule(error, .responseUntranslatable) }
    case .body(let b):
      if resBodyOK { lastWr = writeDn(.body(.byteBuffer(b)), rec?.responseStream) }
      if !dn.isWritable { lease.setReading(false) }
    case .end(let ts):
      if upg {
        dn.flush()
        guard !done else { return }
        let p = pendWS.take(), wsObs: WSHandle? = if let p, let rec, let c = env.webSockets, dn.supportsUpgrade { p.begin(flowID: rec.id, coordinator: c, eventLoop: loop) } else { nil }
        rec?.complete(trailers: ts, note: ProxyHandler.upgradeNote)
        self.lease = nil
        resetActive(true)
        return dn.upgrade(lease: lease, observation: wsObs)
      }
      do {
        let dst = dnDst ?? dn.version
        lastWr = writeDn(.end(try ts.flatMap { try HTTPWire.trailers($0, dst: dst, allowed: resBodyOK && (dst == .http2 || resCh)) }))
      } catch { return lease.cancel(error: error) }
      guard !done else { return }
      resDone = true
      if reqDone {
        (waitWr, resTs) = (true, ts)
        onDelivered()
      } else {
        (self.lease, replay, fwd) = (nil, nil, false)
        lease.release(reusable: false)
        dropPend(.request)
        res.tap?.finish()
        finishEarly(ts, ka)
      }
    }
  }
  private func txResHead(_ h: ResHead, _ src: WireVer, _ dst: WireVer, _ end: Bool, _ bodyLen: UInt64?, _ interim: Bool) throws -> ResHead {
    try HTTPWire.response(h, method: reqHead.method, src: src, dst: dst, end: end, bodyLen: bodyLen, plan: interim ? nil : try planExact(.response, resMsg(h), dst, reqHead.method.rawValue))
  }
  private func writeResHead(_ h: ResHead, _ upH: ResHead, _ interim: Bool, _ end: Bool, _ lease: UpLease) {
    guard !done else { return }
    if !interim { if upH.status == .switchingProtocols { pendWS?.captureResponse(h) } else { pendWS = nil } }
    let tx: ResHead
    do {
      guard let src = WireVer(upH.version) else { throw WireError.invalidFraming }
      let dst: WireVer = dn.version == .http2 ? .http2 : (reqHead.version == .http1_0 ? .http1_0 : (src == .http2 ? dn.version : src))
      let rm = effM ?? reqHead.method, upOK = HTTPWire.bodyAllowed(rm, upH.status), dnOK = HTTPWire.bodyAllowed(reqHead.method, h.status)
      tx = try txResHead(h, src, dst, end, !interim && !upOK && dnOK ? 0 : nil, interim)
      if !interim { (dnDst, resBodyOK, resCh) = (dst, dnOK && upOK, try HTTPWire.codings(tx.headers).last == "chunked") }
    } catch { return fail(.badGateway, .responseUntranslatable, Dialer.describe(error)) }
    if interim { return lastWr = writeDn(.head(tx), nil, false) }
    if upH.status == .switchingProtocols { upg = true } else {
      ka = ka && (dn.version == .http2 || tx.isKeepAlive)
      upReuse = lease.channel.isActive && HTTPWire.isPersistent(upH, effM ?? reqHead.method)
    }
    lastWr = writeDn(.head(tx), nil, dn.isAttached)
  }
  func upstreamClosed(error: Error?, attempt: Int) {
    guard live(attempt), !resDone else { return }
    if ((resStageOn && (resEndQ || gate?.receivedEnd == true || res.peekSrc != nil)) || res.xfer?.prefixEnd == true), error == nil { return upReuse = false }
    if resStageOn, gate?.isCollecting == true { return failBody(error ?? FSErr(.lengthMismatch), .response) }
    if let s = error as? ProxySelfTargetError { return failRule(RuleFailure.selfTarget(s.authority)) }
    let old = lease.pop()
    let (reason, tlsFail): (String, Bool) = if error is TLSHandshakeTimeout { (ProxyHandler.upstreamHandshakeTimeout, true) }
    else if let c = error.flatMap(TLSInterception.certificateFailureReason) { (L10n.format("proxyFailure.upstreamCertificateFailed", c), true) }
    else { (error.map(Dialer.describe) ?? L10n.string("proxyFailure.upstreamClosedEarly"), false) }
    if anyRes { abortAfterHead(reason, error ?? TxError.closed, false) }
    else if (old?.version == .http1_0 || old?.version == .http1_1), old?.wasReused == true, self.attempt == 0, reqDone, dn.isActive, Self.isRetryableTransportFailure(error), let parts = replay.pop()?.replayParts {
      self.attempt = 1
      dropPend(.request)
      pend = parts
      old?.cancel(error: nil)
      acquire(true)
    } else if tlsFail { fail(.badGateway, .upstreamTLSFailed, reason) }
    else { fail(.badGateway, .upstreamUnreachable, FailText.unreachable((effT ?? target).authority, reason), reason) }
  }
  private func failAndReset(_ reason: String) {
    rec?.fail(reason)
    if let rc = rec { lastWr?.onLoop { _ in rc.endMsg(rc.clientRes, [], false) } }
    resetActive(true)
  }
  private func abortAfterHead(_ reason: String, _ error: Error, _ discard: Bool) {
    failAndReset(reason)
    ka = false
    if dn.supportsUpgrade {
      dn.flush()
      dn.finish(keepAlive: false, after: lastWr, discardUpload: discard)
    } else { dn.abort(error) }
  }
  static func isRetryableTransportFailure(_ e: Error?) -> Bool {
    guard let e else { return true }
    if let c = e as? ChannelError { return c == .eof || c == .ioOnClosedChannel || c == .outputClosed }
    return (e as? IOError).map { $0.errnoCode == ECONNRESET || $0.errnoCode == EPIPE } ?? false
  }
  func upWritable(_ writable: Bool, attempt: Int) {
    guard live(attempt) else { return }
    pump(.request)
    syncRead()
  }
  func downWritable(_ writable: Bool) {
    guard !done else { return }
    lease?.setReading(resStageOn && gate?.dir == .response && gate?.isCollecting == true ? gate!.canRead : (writable && !resStageOn && res.xfer == nil))
    guard writable else { return }
    readLocal()
    pump(.response)
  }
  private func syncRead() {
    guard !done else { return }
    dn.setReading(gate?.dir == .request && gate?.isCollecting == true ? gate!.canRead : (req.xfer?.isPrefix == true ? false : (!fwd || reqDone || (conn.forwardingAllowed && lease?.isWritable == true))))
  }
  func gateChanged() {
    guard !done, let g = gate else { return }
    if g.isCollecting {
      if g.dir == .request, !pend.isEmpty {
        let ps = pend
        dropPend(.request)
        ps.forEach(routeReq)
      } else if g.dir == .response, !resPend.isEmpty {
        let ps = resPend
        dropPend(.response)
        ps.forEach { routeRes($0, gate === g, false) }
      }
    }
    syncRead()
    if g.dir == .response {
      lease?.setReading(g.canRead)
      if g.canRead { readLocal() }
    }
  }
  func failBody(_ e: Error, _ dir: PDir) {
    if let g = gate, g.dir == dir, g.isCollecting { return g.bodyFailed(e, op: nil) }
    let large = (e as? FSErr)?.code == .fileTooLarge, code: FailCode = large ? .breakpointBodyTooLarge : .breakpointBodyUnavailable
    fail(large && dir == .request ? .payloadTooLarge : .badGateway, code, FailText.breakpoint(code))
  }
  func acceptBody(_ body: BodyCont, _ dir: PDir) {
    side(dir).xfer = Transfer(body.source, body, body.bytesChanged ? rec?.makeStream() : (dir == .request ? rec?.requestStream : (locGen ?? rec?.responseStream)))
    dropPend(dir)
  }
  private func pump(_ dir: PDir) {
    let s = side(dir)
    guard !done, let t = s.xfer, !t.busy else { return }
    let ready = dir == .request
      ? ((!t.isPrefix || (fwd && !upDrop)) && conn.forwardingAllowed && lease?.isWritable == true && upDst != nil)
      : (!resStageOn && dn.isWritable && dnDst != nil && !(t.isPrefix && locBody != nil && (!locHead || locBusy)))
    guard ready else { return }
    func endRes(_ ts: Hdrs?) { if let lease { deliver(.end(ts), lease) } else { endLocal() } }
    if let body = t.exact {
      guard t.off == body.source.size || t.plan?.bodyAllowed == false else { return pumpRead(body.source, t, dir, t.stream, body.bytesChanged) }
      t.busy = true
      let ts = t.plan.map { Hdrs(fields: $0.trailers) }, stream = t.stream
      if dir == .request, let lease {
        let w = writeUp(.end(ts), lease)
        lease.flush()
        t.wr = w
        w.onLoop { [weak self] _ in
          if let stream { self?.rec?.endStream(stream) }
          body.source.cancel()
          self?.req.xfer = nil
        }
      } else if dir == .response {
        if let stream { rec?.endStream(stream) }
        endRes(ts)
        t.wr = lastWr
      }
      return
    }
    if dir == .response, !resBodyOK {
      let tail = t.tail
      res.xfer.pop()?.release()
      if case .end(let ts)? = tail.first(where: { if case .end = $0 { true } else { false } }) { endRes(ts.isEmpty ? nil : Hdrs(fields: ts)) }
      else if locBody != nil { endLocal() } else if !done { lease?.setReading(dn.isWritable) }
      return
    }
    if let src = t.src, t.off < src.size { return pumpRead(src, t, dir, dir == .response ? (locGen ?? rec?.responseStream) : nil, false) }
    let (tail, ended) = (t.tail, t.prefixEnd), al = dir == .response ? lease : nil
    s.xfer.pop()?.release()
    for p in tail {
      guard !done, dir == .request ? fwd : (al == nil || lease === al) else { return }
      if case .body(let b) = p, b.len > 0 {
        if dir == .request { send(.body(.byteBuffer(b))) } else if let al { deliver(.body(b), al) } else if locBody != nil { lastWr = writeDn(.body(.byteBuffer(b)), locGen) }
      } else if case .end(let ts) = p {
        let hs = ts.isEmpty ? nil : Hdrs(fields: ts)
        if dir == .request { send(.end(hs)) } else if let al { deliver(.end(hs), al) }
      }
    }
    if dir == .request {
      if !tail.isEmpty { lease?.flush() }
      syncRead()
    } else if al != nil || locBody != nil {
      if !tail.isEmpty { dn.flush() }
      if let al { if !done && !resDone { al.setReading(dn.isWritable) } } else if ended || locColEnd { endLocal() } else { readLocal() }
    }
  }
  private func pumpRead(_ src: BodySrc, _ t: Transfer, _ dir: PDir, _ stream: UUID?, _ cap: Bool) {
    guard let io = bodyIO else { return failBody(FSErr(.cancelled), dir) }
    let n = min(65_536, src.size - t.off), off = t.off, s = side(dir), chg: OFRes
    do { chg = try io.budgets.reserve(category: .io, bytes: 2 * n) } catch { return failBody(error, dir) }
    t.busy = true
    t.task = loop.runTask({ try await src.read(offset: off, maxBytes: Int(n)) }) { [weak self] r in
      guard let self, !done, s.xfer === t else {
        chg.release()
        return src.cancel()
      }
      t.task = nil
      guard case .success(let data) = r, !data.isEmpty else {
        chg.release()
        return failBody(r.err ?? FSErr(.shortRead), dir)
      }
      let b = Buf(bytes: data)
      if cap, let stream { rec?.capture(b, stream: stream) }
      let wf: Future<Void>
      if dir == .request {
        guard let lease, (!t.isPrefix || (fwd && !upDrop)) else {
          chg.release()
          return t.isPrefix ? (t.busy = false) : src.cancel()
        }
        wf = writeUp(.body(.byteBuffer(b)), lease)
        lease.flush()
      } else {
        wf = writeDn(.body(.byteBuffer(b)), stream)
        lastWr = wf
        dn.flush()
      }
      (t.off, t.wr) = (t.off + Int64(data.count), wf)
      wf.onLoop { [weak self] out in
        chg.release()
        guard let self, !done, s.xfer === t else { return src.cancel() }
        (t.busy, t.wr) = (false, nil)
        if case .success = out { pump(dir) }
      }
    }
  }
  private func failRule(_ err: Error, _ def: FailCode = .requestUntranslatable) {
    if let f = err as? RuleFailure { fail(.badGateway, f.code, f.message) }
    else if let s = err as? ProxySelfTargetError { failRule(RuleFailure.selfTarget(s.authority)) }
    else { fail(.badGateway, def, Dialer.describe(err)) }
  }
  private func fail(_ status: Status, _ code: FailCode, _ msg: String, _ reason: String? = nil, claim: Bool = true) {
    if claim {
      if locClaim, locBody != nil, !locHead, !done {
        dropGate()
        resStageOn = false
        dropPend(.response)
        dropLocal()
      } else if !claimLocal() { return }
    }
    req.tap.stop()
    res.tap.stop()
    (req.def, res.def, locFail, locFailMsg, resDone) = (nil, nil, code, msg, true)
    let page = FailText.page(env.configuration.productName, msg)
    guard dn.isAttached else {
      rec?.fail(reason ?? msg)
      return resetActive(true)
    }
    let bytes = Buf(string: page), dst = dnVer
    var hs = Hdrs([("Content-Type", "text/plain; charset=utf-8")] + (status.hasEntityBody ? [("Content-Length", String(bytes.len))] : []))
    applyConn(&hs, dst)
    (dnDst, resCh, resBodyOK) = (dst, false, HTTPWire.bodyAllowed(reqHead.method, status))
    let gen = rec?.genResponse(status, hs, bytes)
    rec?.fail(reason ?? msg)
    _ = writeDn(.head(ResHead(version: dst.http, status: status, headers: hs)))
    if resBodyOK, bytes.len > 0 { _ = writeDn(.body(.byteBuffer(bytes)), gen) }
    lastWr = writeDn(.end(nil))
    finishIfDone()
    if !reqDone { armUploadDrop() }
    syncRead()
  }
  private func applyConn(_ hs: inout Hdrs, _ dst: WireVer) {
    guard dst != .http2 else { return }
    if !ka { hs.set("Connection", "close") } else if dst == .http1_0 { hs.set("Connection", "keep-alive") }
  }
  private func resetActive(_ markDone: Bool) {
    dropGate()
    rules?.cancelAsync()
    dirTask.stop()
    dropPend(.response)
    dropPend(.request)
    (resStageOn, replay) = (false, nil)
    if markDone {
      req.drop(true)
      res.drop(true)
      upTimer.stop()
      dropLocal()
      rec?.endMsg(.upstreamRequest, [], false)
      pendWS = nil
      (pendComp, keepSelf, resTs, done, waitWr) = (nil, nil, nil, true, false)
      conn.unregister(self)
    } else {
      req.drop()
      res.drop(tap: true)
      (fwd, locClaim) = (false, true)
      lease.pop()?.release(reusable: false)
      acq.stop()
    }
  }
  private func claimLocal() -> Bool {
    guard !done, !resDone, !locClaim else { return false }
    resetActive(false)
    return true
  }
  private func startDir(_ route: DirectoryRoute) {
    guard let resolver = env.directories else { return failRule(RuleFailure.unsupported("mapLocalDirectory")) }
    let gen = attempt
    var t: Task<Void, Never>?
    t = loop.runTask({ await resolver.resolve(route) }) { [weak self] res in
      guard case .success(let r) = res else { return }
      guard let self, live(gen), !locClaim, dirTask == t else { return { if case .file(let l, _) = r { l.cancel() } }() }
      dirTask = nil
      switch r {
      case .file(let l, let ct): startLocal(.response(status: 200, reason: nil, headers: (route.action.headers.contains { $0.name.lwr == "content-type" } ? [] : [.init(name: "Content-Type", value: ct)]) + route.action.headers), .file(l))
      case .notFound where route.action.missing == .network, .methodNotAllowed where route.action.missing == .network:
        if let rules { do { runCont(try rules.netFallback()) } catch { failRule(error) } }
      case .notFound, .unsafe: startLocal(.response(status: 404, reason: nil, headers: [.init(name: "X-ProxyWoman-Map-Local", value: "not-found")]), .bytes(Data()))
      case .methodNotAllowed: startLocal(.response(status: 405, reason: nil, headers: [.init(name: "Allow", value: "GET, HEAD"), .init(name: "X-ProxyWoman-Map-Local", value: "method-not-allowed")]), .bytes(Data()))
      case .unavailable: fail(.badGateway, .ruleLocalAssetUnavailable, FailText.assetUnavailable())
      }
    }
    dirTask = t
    syncRead()
  }
  private func startAsset(_ a: MapLocalAction, _ assets: ManagedAssetStore) {
    guard claimLocal() else { return }
    locBusy = true
    let gen = attempt
    locTask = loop.runTask({ try await retryingCapacity { try await assets.lease(a.assetID) } }) { [weak self] r in
      guard let self, live(gen), locTask != nil else { return r.cancelSuccess() }
      (locTask, locBusy) = (nil, false)
      if case .success(let l) = r { startLocal(.response(status: a.status, reason: nil, headers: a.headers), .file(l), assetID: a.assetID, claim: false) }
      else if let e = r.err { localFail(e) }
    }
    syncRead()
  }
  private func startLocal(_ head: MHead, _ body: OwnedBodyData, assetID: UUID? = nil, gen isGen: Bool = false, claim: Bool = true) {
    if claim, !claimLocal() { return body.cancel() }
    (locBody, locOff) = (body, 0)
    let len = body.size, gen = attempt
    do {
      try MVal.validate(head: head, body: .init(length: len, complete: true, changed: false), limits: lim)
      guard case .response(let st, let rsn, let fs) = head else { preconditionFailure() }
      var orig = ResHead(version: .http1_1, status: .init(statusCode: st, reasonPhrase: rsn ?? ""), headers: Hdrs(fields: fs))
      if orig.status.hasEntityBody { orig.headers.set("Content-Length", String(len)) }
      (locColOK, locGen, resStageOn) = (HTTPWire.bodyAllowed(reqHead.method, orig.status), rec?.beginGen(orig.status, orig.headers, assetID ?? rules?.dirRuleID, UInt64(len), isGen), true)
      try applyResRules(orig, true) { [weak self] staged in
        guard let self, live(gen), locBody != nil, resStageOn else { return }
        resStageOn = false
        do {
          let dst = dnVer
          var h = try txResHead(staged, .http1_1, dst, false, UInt64(len), false)
          applyConn(&h.headers, dst)
          guard dn.isAttached else { return cancel(reason: FailText.assetUnavailable()) }
          (dnDst, resBodyOK, resCh, anyRes, locHead, locBusy) = (dst, HTTPWire.bodyAllowed(reqHead.method, h.status), false, true, true, true)
          let w = writeDn(.head(h))
          lastWr = w
          w.onLoopSuccess(self) { s, _ in
            guard s.live(gen), s.locBody != nil else { return }
            s.locBusy = false
            if s.res.xfer != nil { s.pump(.response) } else if s.resBodyOK { s.readLocal() } else { s.endLocal() }
          }
        } catch { localFail(error) }
      }
    } catch { localFail(error) }
    if claim { syncRead() }
  }
  private func readLocal() {
    let col = gate?.dir == .response && gate?.isCollecting == true
    guard !done, !resDone, (col || (!resStageOn && locHead)), let lb = locBody, (!col || gate?.canRead == true), !locColEnd, res.xfer == nil, res.peekSrc == nil, !locBusy, dn.isWritable else { return }
    guard locOff < lb.size, !(col && !locColOK) else {
      res.tap?.finish()
      if col {
        locColEnd = true
        gate?.finishBody([])
      } else { endLocal() }
      return
    }
    let step = min(65_536, max(1, lim.ioChunkBytes)), gen = attempt, isBytes: Bool = if case .bytes = lb { true } else { false }
    if !isBytes { locBusy = true }
    if let t = lb.nextChunk(offset: locOff, step: step, on: loop, { [weak self] r in
      guard let self, live(gen), locBody != nil else { return }
      (locTask, locBusy) = (nil, false)
      guard case .success(let d) = r else { return localFail(r.err!) }
      locOff += Int64(d.count)
      let b = Buf(bytes: d)
      if let s = locGen { rec?.genBody(b, s) }
      res.tap?.tap(b)
      if col { return _ = gate?.append(b) }
      locBusy = true
      let w = writeDn(.body(.byteBuffer(b)), locGen)
      lastWr = w
      w.onLoopSuccess(self) { s, _ in
        guard s.live(gen), s.locBody != nil else { return }
        s.locBusy = false
        if isBytes { s.loop.onLoop { [weak s] in s?.readLocal() } } else { s.readLocal() }
      }
    }) { locTask = t }
  }
  private func endLocal() {
    guard !done, !resDone else { return }
    res.tap?.finish()
    lastWr = writeDn(.end(nil))
    guard !done else { return }
    (resDone, waitWr) = (true, true)
    onDelivered()
  }
  private func localFail(_ err: Error) {
    guard !done, locClaim else { return }
    guard !locHead else { return abortAfterHead(FailText.assetUnavailable(), err, !reqDone) }
    dropLocal()
    let f = err as? RuleFailure
    fail(.badGateway, f?.code ?? .ruleLocalAssetUnavailable, f?.message ?? FailText.assetUnavailable(), claim: false)
  }
  private func dropLocal() {
    locTask.stop()
    locBody.stop()
    locBusy = false
  }
  private func closeDn(_ discard: Bool) {
    resetActive(true)
    dn.finish(keepAlive: ka, after: lastWr, discardUpload: discard)
  }
  private func endRec(_ ts: Hdrs?, _ reqInc: Bool, _ discard: Bool, _ imm: Bool) {
    if hasTap(reqInc) {
      (pendComp, keepSelf) = ((ts, reqInc, { [weak self] in if imm { self?.resetActive(true) } else { self?.finishIfDone() } }), self)
      if imm { dn.finish(keepAlive: ka, after: lastWr, discardUpload: discard) }
      return tryEndComp()
    }
    rec?.complete(trailers: ts)
    if imm { closeDn(discard) } else { finishIfDone() }
  }
  private func finishEarly(_ ts: Hdrs?, _ keepOpen: Bool) {
    if keepOpen {
      armUploadDrop()
      syncRead()
    } else {
      req.drop(tap: true)
      rec?.endReq(complete: false)
    }
    endRec(ts, false, !keepOpen, !keepOpen)
  }
  private func onDelivered() {
    guard !done, waitWr, dnWr == 0 else { return }
    let isLocal = locBody != nil
    guard isLocal || lease != nil else { return }
    waitWr = false
    res.xfer.pop()?.release()
    res.tap?.finish()
    if reqDone { req.tap?.finish() }
    if isLocal {
      if let s = locGen { rec?.endGen(s, true) }
      dropLocal()
      if reqDone { endRec(nil, true, false, true) } else { finishEarly(nil, dn.version == .http2) }
    } else if let lease = lease.pop() {
      lease.release(reusable: upReuse)
      endRec(colTs ?? resTs.pop(), reqDone, false, hasTap(reqDone))
    }
  }
  private func tryEndComp() {
    guard !done, let p = pendComp, !hasTap(p.req) else { return }
    pendComp = nil
    rec?.complete(trailers: p.ts)
    p.fin()
    if !done { keepSelf = nil }
  }
  private func armUploadDrop() {
    guard dn.version == .http2, upTimer == nil, !done else { return }
    upTimer = loop.after(conn.limits.drainTimeout, self) {
      guard !$0.done else { return }
      $0.rec?.endReq(complete: false)
      $0.resetActive(true)
      $0.dn.abort(TxError.cancelled)
    }
  }
  @discardableResult func dropUpload() -> Bool {
    guard !done, resDone, !reqDone, !fwd, !upg, !waitWr, dnWr == 0, pendComp == nil else { return false }
    rec?.endReq(complete: false)
    closeDn(true)
    return true
  }
  private func finishIfDone() { if !done, reqDone, resDone, !waitWr, pendComp == nil { closeDn(false) } }
  func cancel(reason: String, closing: ProxyWomanCore.CloseMode? = nil) {
    guard !done else { return }
    if pendComp != nil, closing == nil { return conn.unregister(self) }
    if closing != nil { (locFail, locFailMsg) = (.ruleClosed, reason) }
    failAndReset(reason)
    acq.stop()
    lease.pop()?.release(reusable: false)
    if let closing { dn.closeConnection(closing) } else { dn.abort(TxError.cancelled) }
  }
  static func expect100(_ exps: [String]) -> Bool { exps.allSatisfy { $0.splitAll(",").allSatisfy { $0.trimmed.lwr == "100-continue" } } }
}
private extension HTTPPart { var isEnd: Bool { if case .end = self { true } else { false } } }
