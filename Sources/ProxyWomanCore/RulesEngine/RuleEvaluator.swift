import Foundation

struct RuleCarry: Equatable {
  struct PendingRule: Equatable { var position: Int, ruleID: UUID, actIdxs: [Int] }
  struct FinalStop: Equatable { var position: Int, actionIndex: Int }
  var target: Target, pending: [PendingRule] = [], finalStop: FinalStop? = nil, remote: MRem? = nil
  var requestHeaders: [HF] = [], requestBody: BPeek = .notCollected
}
struct EditCtx { var allowance = RxAl(), cache = PCache.shared, limits = Lim() }
extension Rule {
  var atConnect: Bool { conditions.judgmentPoint == .connect && actions.contains { $0.kind.canRunAtConnect } }
  var isConnectOnlyRule: Bool { !actions.isEmpty && actions.allSatisfy { $0.kind.isConnectOnly } }
}
private func emptySum(_ rev: UInt64) -> MSum { .init(revision: rev, ruleIDs: [], total: 0) }
enum RuleEvaluator {
  enum TargetEdit { case failed(RCode?), unchanged, moved(MRem) }
  static func request(
    _ orig: Head, snapshot snap: RSnap, hits: RuleHitCounter? = nil, facts: Facts = Facts(),
    allowance al: RxAl = RxAl(), limits lim: Lim = Lim(), cache c: PCache = .shared,
    requestBody reqBody: BPeek = .notCollected, offline off: Bool = false
  ) throws -> ReqDec {
    guard case .request(let origT, let origH) = orig else { throw mutErr(.messageKindMismatch, .message) }
    let upg = MutVal.isUpgradeCandidate(origH), rules = snap.evaluationOrder, ctx = EditCtx(allowance: al, cache: c, limits: lim)
    var run = EvalRun(.request, origH, upg, rules.count - 1, facts, ctx, reqBody, off: off)
    var target = origT, route = RuleRoute.original, rem: MRem?, pending: [RuleCarry.PendingRule] = []
    func applyRem(_ r: MRem) {
      let nxt = rem.map { $0.followed(by: r) } ?? r
      (rem, route, target) = (nxt, .remote(nxt), r.target(applyingTo: target))
    }
    do {
      for (pos, rule) in rules.enumerated() where run.stop == nil {
        guard !rule.isConnectOnlyRule, rule.conditions.judgmentPoint < .response,
          run.matched(rule, { .init(target: target, requestHeaders: $0.hs, facts: $0.facts, requestBody: $0.peek) }),
          run.occurs(rule, hits, pos) else { continue }
        let wait = try run.perform(rule, pos, Array(rule.actions.indices)) { kind, _ in
          switch kind {
          case .closeConnection(let m): route = .close(m, ruleID: rule.id)
          case .returnFile, .returnDirectory, .mapRemote, .modifyURL, .modifyQuery, .returnHandwritten, .returnPreset:
            if upg { return upgErr }
            switch kind {
            case .returnFile(let f): route = .local(f)
            case .returnDirectory(let d, let pre):
              route = .localDirectory(.init(action: d, subpath: (pre.hasPrefix("/") && pre.hasSuffix("/")) ? DirSubpath.resolve(pathAndQuery: target.pathAndQuery, prefix: pre) : .unsafe, method: target.method))
            case .mapRemote(let r): applyRem(r)
            case .modifyURL, .modifyQuery:
              switch try editedTarget(kind, from: target, ctx) {
              case .failed(let e): return e
              case .unchanged: break
              case .moved(let r): applyRem(r)
              }
            case .returnHandwritten, .returnPreset: route = .generated(try genResp(kind, lim))
            default: break
            }
          default: return nil
          }
          return .applied
        }
        if !wait.isEmpty { pending.append(.init(position: pos, ruleID: rule.id, actIdxs: wait)) }
      }
      let local = if case .original = route { false } else if case .remote = route { false } else { true }
      let rw = try run.settle(nil, local)
      return .init(
        effectiveHead: .request(origT, headers: run.hs), route: route, breakpoint: run.bp,
        matches: run.summary(snap.revision), bodyRewrites: rw, rulesModified: run.mod,
        carry: .init(target: target, pending: pending, finalStop: run.stop, remote: rem, requestHeaders: run.hs, requestBody: run.settlePeek()),
        annotations: run.anns, delayMilliseconds: run.dMs)
    } catch let m as MutErr { throw run.failure(m, snap.revision) }
  }
  static func response(
    _ orig: Head, after req: ReqDec, snapshot snap: RSnap, requestWasUpgradeCandidate reqUpg: Bool = false,
    isLocalResponse isLoc: Bool = false, hits: RuleHitCounter? = nil, facts: Facts = Facts(),
    allowance al: RxAl = RxAl(), limits lim: Lim = Lim(), cache c: PCache = .shared,
    responseBody respBody: BPeek = .notCollected, offline off: Bool = false, onMismatch onMis: (String) -> Void = { assertionFailure($0) }
  ) throws -> ResDec {
    guard case .response(let origS, let reason, let origH) = orig else { throw mutErr(.messageKindMismatch, .message) }
    let rules = snap.evaluationOrder
    guard let carry = carry(of: req, revision: snap.revision, rules: rules) else {
      onMis("response decision mismatch")
      return .init(effectiveHead: orig, breakpoint: nil, matches: emptySum(snap.revision), carry: .from(orig))
    }
    let upg = reqUpg || origS == 101 || MutVal.isUpgradeCandidate(origH), stop = carry.finalStop, reach = min(stop?.position ?? rules.count - 1, rules.count - 1)
    var entering = facts
    entering.rulesModified = facts.rulesModified || req.rulesModified
    var run = EvalRun(.response, origH, upg, reach, entering, .init(allowance: al, cache: c, limits: lim), respBody, off: off, recReq: true)
    let pending = carry.pending.indexBy(\.position)
    var status = origS, statusRW: Int?, statusReason: String?, rep: RespRep?
    do {
      for (pos, rule) in rules.enumerated() where run.stop == nil && pos <= reach {
        let indices: [Int]
        if let e = pending[pos] {
          indices = e.actIdxs.filter { idx in stop.map { $0.position != pos || idx < $0.actionIndex } ?? true }
        } else if !rule.isConnectOnlyRule, rule.conditions.judgmentPoint == .response, pos != stop?.position,
          run.matched(rule, { .init(target: carry.target, requestHeaders: carry.requestHeaders, response: (status, $0.hs), facts: $0.facts, requestBody: carry.requestBody, responseBody: $0.peek) }),
          run.occurs(rule, hits, pos)
        { indices = Array(rule.actions.indices) } else { continue }
        _ = try run.perform(rule, pos, indices) { kind, lbl in
          switch kind {
          case .closeConnection(let m): rep = .init(.close(m), rule.id, lbl)
          case .rewriteStatus(let rw):
            if upg { return upgErr }
            if isLoc && !rw.includeLocalResponses { return .statusSkippedLocal }
            (status, statusRW, statusReason) = (rw.status, rw.status, rw.reason)
          case .returnFile, .returnHandwritten, .returnPreset:
            if upg { return upgErr }
            if isLoc { return .responseAlreadyLocal }
            rep = .init(try { if case .returnFile(let f) = kind { .file(f) } else { .generated(try genResp(kind, lim)) } }(), rule.id, lbl)
          default: return nil
          }
          return .applied
        }
      }
      if rep != nil { run.bp = nil }
      let rw = try run.settle((status, carry.target.method), rep != nil), body = run.settlePeek(), fs = run.stop ?? stop
      let rc: RespCarry = switch rep?.kind {
      case .generated(let g): .init(finalStop: fs, status: g.status, headers: g.clientHeaders, body: BPeek.decode(g.body, g.headers, lim))
      case .file(let f): .init(finalStop: fs, status: f.status, headers: f.headers)
      case .close, nil: .init(finalStop: fs, status: status, headers: run.hs, body: body)
      }
      return .init(
        effectiveHead: .response(status: status, reason: statusRW == nil ? reason : statusReason, headers: run.hs),
        breakpoint: run.bp, matches: run.summary(snap.revision), bodyRewrites: rw,
        statusRewrite: statusRW, statusReason: statusReason, rulesModified: run.mod,
        annotations: run.anns, recordedRequestActions: run.rActs, replacement: rep, delayMilliseconds: run.dMs, carry: rc)
    } catch let m as MutErr { throw run.failure(m, snap.revision) }
  }
  static func completion(
    afterRejectedRequest orig: Head, snapshot snap: RSnap, facts: Facts, completion comp: CompletionFacts,
    hits: RuleHitCounter? = nil, allowance al: RxAl = RxAl(), limits lim: Lim = Lim(), cache c: PCache = .shared
  ) -> CompletionRuleDecision {
    guard case .request(let t, let hs) = orig else {
      assertionFailure("a request head")
      return .init(matches: emptySum(snap.revision))
    }
    let dec = ReqDec(effectiveHead: orig, route: .original, matches: emptySum(snap.revision), carry: .init(target: t, requestHeaders: hs))
    return completion(after: dec, response: nil, snapshot: snap, facts: facts, completion: comp, hits: hits, allowance: al, limits: lim, cache: c)
  }
  static func completion(
    after req: ReqDec, response resp: ResDec?, snapshot snap: RSnap, facts: Facts, completion comp: CompletionFacts,
    hits: RuleHitCounter? = nil, allowance al: RxAl = RxAl(), limits lim: Lim = Lim(), cache c: PCache = .shared,
    onMismatch onMis: (String) -> Void = { assertionFailure($0) }
  ) -> CompletionRuleDecision {
    let rules = snap.evaluationOrder
    guard let carry = carry(of: req, revision: snap.revision, rules: rules), resp.map({ $0.matches.revision == snap.revision }) ?? true else {
      onMis("completion decision mismatch")
      return .init(matches: emptySum(snap.revision))
    }
    let end = min([carry.finalStop?.position, resp?.carry.finalStop?.position].compactMap { $0 }.min() ?? rules.count, rules.count)
    var entering = facts
    entering.rulesModified = facts.rulesModified || req.rulesModified || (resp?.rulesModified ?? false)
    var run = EvalRun(.response, [], false, end - 1, entering, .init(allowance: al, cache: c, limits: lim))
    let rHead = resp.map { (status: $0.carry.status, headers: $0.carry.headers) }
    for (pos, rule) in rules.enumerated() where run.stop == nil && pos < end {
      guard !rule.isConnectOnlyRule, rule.conditions.judgmentPoint == .completion,
        run.matched(rule, {
          .init(target: carry.target, requestHeaders: carry.requestHeaders, response: rHead, facts: $0.facts,
            completion: comp, requestBody: carry.requestBody, responseBody: resp?.carry.body ?? .notCollected, bRxLim: .milliseconds(2))
        }), run.occurs(rule, hits, pos) else { continue }
      _ = try? run.perform(rule, pos, rule.actions.indices.filter { rule.actions[$0].kind.isAnnotation }) { _, _ in nil }
    }
    return .init(matches: run.summary(snap.revision), annotations: run.anns)
  }
  static func connect(
    target: Target, snapshot snap: RSnap, tool: ConnTool, hits: RuleHitCounter? = nil,
    facts: Facts = Facts(), allowance al: RxAl = RxAl(), limits lim: Lim = Lim(), cache c: PCache = .shared
  ) -> ConnDec {
    let rules = snap.evaluationOrder, lastPos = rules.lastIndex(where: \.atConnect) ?? -1
    var run = EvalRun(.request, [], false, lastPos, facts, .init(allowance: al, cache: c, limits: lim), conn: true), disp = ConnDec.Disposition.proceed
    for (pos, rule) in rules.enumerated() where run.stop == nil {
      guard rule.atConnect, run.matched(rule, { .init(target: target, facts: $0.facts) }) else { continue }
      let idxs = rule.actions.indices.filter { rule.actions[$0].kind.canRunAtConnect }
      guard (tool == .tunnel && idxs.allSatisfy { rule.actions[$0].kind.isConnectOnly }) || run.occurs(rule, hits, pos, isConn: true) else { continue }
      _ = try? run.perform(rule, pos, idxs) { kind, _ in
        switch kind {
        case .closeConnection(let m): disp = .close(m, ruleID: rule.id)
        case .noDecrypt: if tool == .tunnel { return .skippedByTool } else { disp = .noDecrypt }
        case .returnConnectTunnel: if tool == .tunnel { return .skippedByTool }
        default: return nil
        }
        return .applied
      }
    }
    return .init(disposition: disp, matches: run.summary(snap.revision), annotations: run.anns, finalStop: run.stop)
  }
  static func carry(of req: ReqDec, revision: UInt64, rules: [Rule]) -> RuleCarry? {
    guard let c = req.carry, req.matches.revision == revision else { return nil }
    return c.pending.allSatisfy { e in rules.indices.contains(e.position) && rules[e.position].id == e.ruleID && e.actIdxs.allSatisfy(rules[e.position].actions.indices.contains) } ? c : nil
  }
  static func editedTarget(_ kind: AKind, from target: Target, _ ctx: EditCtx) throws -> TargetEdit {
    let edited: Target, preserve: Bool
    switch kind {
    case .modifyURL(let a):
      preserve = a.preserveCredentials
      switch URLEditing.apply(a, target, ctx.allowance, ctx.cache, ctx.limits) {
      case .success(let moved): edited = moved
      case .failure(.badRes): throw mutErr(.invalidPath, .path)
      case .failure(.patternTimedOut): return .failed(.patternTimedOut)
      case .failure(.patternDisabled): return .failed(.patternDisabled)
      case .failure(.tooBig): return .failed(nil)
      }
    case .modifyQuery(let a):
      preserve = false
      let res = QueryEditing.apply(a.operations, target.pathAndQuery, ctx.allowance, ctx.cache)
      if let p = res.patErr { return .failed(p) }
      var c = target
      c.pathAndQuery = res.pathAndQuery
      edited = c
    default: return .unchanged
    }
    let rem = MRem(targetScheme: edited.scheme, targetHost: edited.host, targetPort: edited.port, path: .replace(edited.pathAndQuery), preserveCredentials: preserve)
    return rem.target(applyingTo: target) == target ? .unchanged : .moved(rem)
  }
}
private let upgErr = RCode.unsupportedUpgradeAction
private func genResp(_ kind: AKind, _ lim: Lim) throws -> GenResp {
  func m(_ c: MutErr.Code, _ f: MutErr.Field) -> MutErr { mutErr(c, f) }
  switch kind {
  case .returnHandwritten(let hw):
    switch hw.parse(limits: lim) {
    case .success(let p): return p.response
    case .failure(.empty), .failure(.badStatusLine), .failure(.unsupportedVersion), .failure(.invalidStatus): throw m(.invalidStatus, .status)
    case .failure(.invalidHeader): throw m(.invalidHeaderName, .headers)
    case .failure(.forbHeader(let n)): throw m(.protectedHeader, .header(name: n))
    case .failure(.tooLarge), .failure(.noBody): throw m(.invalidFraming, .body)
    }
  case .returnPreset(let p):
    switch p.build() {
    case .success(let r): return r
    case .failure(.needLoc), .failure(.badLoc): throw m(.invalidHeaderValue, .headerValue(name: "Location"))
    case .failure(.badField): throw m(.invalidHeaderValue, .headers)
    }
  default: fatalError()
  }
}
private struct EvalRun {
  let dir: RDir, orig: [HF], upg: Bool, endPos: Int, base: Facts
  var ctx: EditCtx, hs: [HF], bp: BreakpointPauseMode?, off: Bool, recReq: Bool, conn: Bool
  var outs: [RO] = [], ids: [UUID] = [], lPos: Int?, probs: [RO] = []
  var bCands: [(step: BStep, idx: Int)] = [], peek: BPeek, pDone = 0
  var edits: Set<RO> = [], fEdit: (RO, Int)?, stop: RuleCarry.FinalStop?
  var mod = false, anns: [FAnn] = [], comm: String?, dMs = 0, dCap = false, rActs: [RecordedRequestAction] = []
  init(_ dir: RDir, _ hs: [HF], _ upg: Bool, _ endPos: Int, _ facts: Facts, _ ctx: EditCtx = EditCtx(), _ peek: BPeek = .notCollected, off: Bool = false, recReq: Bool = false, conn: Bool = false) {
    (self.dir, orig, self.upg, self.endPos, base, self.ctx) = (dir, hs, upg, endPos, facts, ctx)
    (self.hs, comm, self.peek, self.off, self.recReq, self.conn) = (hs, facts.comment, peek, off, recReq, conn)
  }
  var facts: Facts {
    var f = base
    (f.rulesModified, f.comment) = (f.rulesModified || mod, comm)
    return f
  }
  mutating func rec(_ o: RO, _ pos: Int) {
    if lPos != pos { (ids, lPos) = (ids + [o.ruleID], pos) }
    outs.append(o)
  }
  mutating func settlePeek() -> BPeek {
    if pDone < bCands.count {
      peek = peek.applying(bCands[pDone...].map(\.step), hs.hdr("content-type"), ctx.limits, ctx.cache)
      pDone = bCands.count
    }
    return peek
  }
  mutating func matched(_ rule: Rule, _ input: (EvalRun) -> CInp) -> Bool {
    _ = settlePeek()
    guard !rule.conditions.rows.isEmpty else { return true }
    let v = rule.conditions.evaluate(input(self), allowance: ctx.allowance, cache: ctx.cache, limits: ctx.limits)
    if v.result == .matched { return true }
    if v.result == .patternTimedOut || v.result == .patternDisabled { probs.append(RO(rule.id, v.result == .patternTimedOut ? .patternTimedOut : .patternDisabled)) }
    probs += v.notes.map { RO(rule.id, $0) }
    return false
  }
  mutating func occurs(_ rule: Rule, _ hits: RuleHitCounter?, _ pos: Int, isConn: Bool = false) -> Bool {
    guard let hits else { return true }
    let n = isConn ? hits.recordConnectHit(rule.id) : hits.recordHit(rule.id)
    guard case .times(let range) = rule.conditions.occurrence, !range.contains(n) else { return true }
    rec(RO(rule.id, .occurrenceSkipped), pos)
    return false
  }
  mutating func perform(_ rule: Rule, _ pos: Int, _ indices: [Int], _ pointAction: (AKind, Int?) throws -> RCode?) throws -> [Int] {
    let multi = rule.actions.count > 1
    var wait: [Int] = []
    for (k, i) in indices.enumerated() {
      let a = rule.actions[i], ak = a.kind, lbl = multi ? i : nil
      func out(_ c: RCode, _ idx: Int? = lbl) -> RO { RO(rule.id, c, idx) }
      if !conn && ak.isConnectOnly { continue }
      if stop != nil {
        rec(out(.skippedAfterFinal, i), pos)
        continue
      }
      guard ak.direction == dir || ak.direction == nil else {
        if dir == .request { wait.append(i) }
        if recReq, ak.direction == .request {
          let ok = RecordedRequestEditing.appliesToRecord(ak)
          if ok { rActs.append(.init(ruleID: rule.id, actionIndex: i, kind: ak)) }
          rec(out(ok ? .requestActionVisibleOnly : .requestActionSkippedAtResponse), pos)
        }
        continue
      }
      var code = RCode.applied, canEnd = true
      switch ak {
      case .editHeaders(_, let ops):
        fEdit = (out(.rejected), pos)
        try MutVal.chkEdits(ops, orig, upg)
        fEdit = nil
        let res = hs.applying(ops, ctx.allowance, ctx.cache)
        hs = res.headers
        if let p = res.patErr { probs.append(out(p)) }
        if res.changed || ops.contains(where: \.isLegacyOp) { mod = true }
        code = res.matchedNothing && res.patErr == nil ? .editNoMatch : .applied
        edits.insert(out(code))
      case .breakpoint(_, let m):
        if upg { code = upgErr }
        else if !off { bp = (bp == .fullBody || m == .fullBody) ? .fullBody : .headers }
      case .rewriteBody(_, let b):
        bCands.append((.init(ruleID: rule.id, actionIndex: lbl, action: b), outs.count))
        canEnd = !upg
      case .mark(let m):
        if let fm = m.flowMark(ruleID: rule.id, ruleName: rule.name) { anns.append(.mark(fm)) }
        else if let rst = m.resetColor { anns.append(.resetMark(background: rst.background, foreground: rst.foreground)) }
        else if !MarkAction.isNoColorChoice(m.background) { continue }
      case .comment(let c):
        if !MagicStringAction.isInert(c) {
          anns.append(.comment(c))
          comm = c.applying(to: comm)
        }
      case .hide: anns.append(.hide)
      case .editCookies(_, let ops):
        let res = CookieEditing.apply(ops, hs, dir == .response, ctx.allowance, ctx.cache)
        (hs, mod) = (res.headers, true)
        if let p = res.patErr { probs.append(out(p)) }
        edits.insert(out(.applied))
      case .delay(let ms):
        let cap = ctx.limits.delayMillisecondsMax, (sum, ov) = dMs.addingReportingOverflow(max(ms, 0))
        if ov || sum > cap {
          dMs = cap
          if !dCap {
            dCap = true
            probs.append(out(.delayCapped))
          }
        } else { dMs = sum }
      default:
        switch ak {
        case .modifyURL, .modifyQuery, .returnHandwritten, .returnPreset: fEdit = (out(.rejected), pos)
        default: break
        }
        let r = try pointAction(ak, lbl)
        fEdit = nil
        guard let c = r else { continue }
        code = c
        if code == .applied, case .closeConnection = ak {} else if code == .applied { mod = true }
      }
      rec(out(code), pos)
      if a.isFinalEffective, code == .applied, canEnd {
        stop = .init(position: pos, actionIndex: i)
        if k < indices.count - 1 || pos < endPos { rec(out(.finalStop, i), pos) }
      }
    }
    return wait
  }
  mutating func settle(_ resp: (status: Int, method: String)?, _ localRoute: Bool) throws -> [BStep] {
    var steps: [BStep] = []
    if !bCands.isEmpty {
      let lim = ctx.limits
      let lens = hs.values(for: "content-length").map(\.trimWS).filter { !$0.isEmpty && $0.utf8.allSatisfy(isDigit) }
      let msgSkip: RCode? = upg ? upgErr
        : bp != nil ? .bodySkippedBreakpoint
        : localRoute ? .bodySkippedLocalRoute
        : (resp.map { $0.method.uppercased() == "HEAD" || (100...199).contains($0.status) || $0.status == 204 || $0.status == 304 || lens.first.flatMap(Int.init) == 0 } == true ? .bodySkippedNoBody : nil)
      let ct = hs.hdr("content-type"), tooLarge = lens.contains { Int($0).map { $0 > lim.rewriteBodyBytes } ?? true }
      for c in bCands {
        if let skip = msgSkip ?? (!TCodec.isText(ct, c.step.action.canStream) ? .bodySkippedNotText : (tooLarge ? .bodySkippedTooLarge : nil)) {
          outs[c.idx] = RO(c.step.ruleID, skip, c.step.actionIndex)
        } else { steps.append(c.step) }
      }
    }
    if hs != orig { try MutVal.chkBlock(hs, false, ctx.limits) }
    return steps
  }
  func summary(_ rev: UInt64) -> MSum { .init(revision: rev, ruleIDs: ids, total: ids.count, outcomes: outs + probs) }
  func failure(_ m: MutErr, _ rev: UInt64) -> RuleEvaluationError {
    var copy = self
    if let f = fEdit { copy.rec(f.0, f.1) }
    else { copy.outs = copy.outs.map { edits.contains($0) ? RO($0.ruleID, .rejected, $0.actionIndex) : $0 } }
    return .init(mutation: m, matches: copy.summary(rev), annotations: anns)
  }
}
extension MapRemoteAction {
  fileprivate func followed(by later: Self) -> Self {
    let p: RemotePathPolicy = if case .replace = later.path { later.path } else { path }
    return Self(targetScheme: later.targetScheme, targetHost: later.targetHost, targetPort: later.targetPort, path: p, preserveCredentials: preserveCredentials && (later.preserveCredentials || sameOrig(as: later)))
  }
}
