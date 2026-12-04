import Foundation
struct WSStore {
  var ss: [Int: WSSession] = [:], exp: [UUID: WSExporter] = [:], inv: [WSExporter] = []
  var gen: UInt64 = 0, ep: UInt64 = 0, rRev: UInt64 = 0, rev: UInt64 = 0, lRev: UInt64 = 0, ing: UInt64 = 0, evExam: UInt64 = 0
  var on = true, full = false, evN = 0, sub: Sub<WebSocketInvalidation>?, lastRev: UInt64?
  func sess(_ tok: WSToken) -> WSSession? { ss[tok.flowID].flatMap { $0.tok == tok ? $0 : nil } }
  func admit(_ tok: WSToken, _ ep: UInt64, _ st: WSStamp, _ d: WSDir, _ x: UInt64? = nil) -> StoreAcceptance {
    guard let s = sess(tok) else { return .revoked }
    guard on && ep == self.ep && st.enabled && (x == nil || (st.epoch == ep && x == st.ingressSequence)) else { return .recordingPausedOrEpochChanged }
    return s.ok && s.sum.lifecycle == .open && s.sum[d].capture.admitsContent ? .accepted : .captureBudgetExhausted
  }
  mutating func changed(_ s: WSSession? = nil) {
    let ov = satAdd(&rev, 1)
    if rev == .max {
      full = true
      exp.values.forEach { inv($0, .ordinalExhausted) }
    }
    if let s { (s.sum.revision, s.sum.lowerBound) = (rev, s.sum.lowerBound || ov) }
  }
  mutating func term(_ s: WSSession, _ d: WSDir? = nil, _ lr: WSReason? = nil, _ edit: (inout WSEvent, UInt64) -> Void) {
    for id in s.ev.keys {
      guard var r = s.ev[id], d.map({ r.meta.direction == $0 && !r.meta.isCaptureTerminal }) ?? (r.meta.completedAt == nil) else { continue }
      if let lr, r.pl.values.contains(where: \.cell.isLive) { inv(s.tok, r, lr) }
      inv(s.tok, r, .changedAfterCutoff)
      (r.cOrd, r.tOrd) = (rev, r.tOrd ?? rev)
      edit(&r, rev)
      s.ev[id] = r
    }
  }
  mutating func abandon(_ s: WSSession, _ d: WSDir) {
    term(s, d) { r, _ in
      r.meta.captureAbandoned = true
      satAdd(&r.meta.revision, 1)
      if r.meta.integrity == .transportComplete || r.meta.integrity == .captureTruncated { r.meta.integrity = .observationStopped }
    }
  }
  mutating func markRev(_ cs: [WSAcc]) {
    for c in cs {
      guard let s = sess(c.tok), var r = s.ev[c.eid], r.pl[c.kind]?.cell === c, c.isLive, r.pRev & c.kind.bit == 0 else { continue }
      inv(c.tok, r, .payloadUnavailable)
      changed(s)
      (r.cOrd, r.pRev) = (rev, r.pRev | c.kind.bit)
      s.ev[c.eid] = r
    }
  }
  mutating func inv(_ ex: WSExporter, _ r: WSReason, _ id: UInt64? = nil) {
    if ex.why == nil { inv.append(ex) }
    ex.inv(r, id)
  }
  mutating func inv(_ tok: WSToken, _ ev: WSEvent?, _ r: WSReason) {
    for ex in exp.values where ex.tok == tok && (ev.map(ex.has) ?? true) { inv(ex, r, ev?.meta.id) }
  }
}
final class WSSession: @unchecked Sendable {
  let tok: WSToken, meta, hsC, tC: WSCharge
  var sum: WSSum, scr: WSCharge?, ok: Bool, ended: Set<WSDir> = [], ev = WSEventLog()
  var accs: [OID: (cell: WSAcc, active: Bool)] = [:], onEnd: (@Sendable () -> Void)?
  var dC: [WSDir: WSCharge] = [:], tD: WSDir?, mID: UInt64 = 0, evM: UInt64?, sz = 0
  init(_ tok: WSToken, _ hs: WSHS, _ m: WSCharge, _ h: WSCharge, _ t: WSCharge, _ sc: WSCharge?, _ ok: Bool, _ on: Bool) {
    (self.tok, sum, meta, hsC, tC, scr, self.ok) = (tok, WSSum(handshake: hs), m, h, t, sc, ok)
    if let c: WebSocketCaptureState = !ok ? .metadataOnly : (!on ? sum.pauseCapture : nil) { (sum.clientToServer.capture, sum.serverToClient.capture) = (c, c) }
  }
  func mark(_ pl: [WSKind: WSPayload], _ a: Bool?) { for p in pl.values { accs[OID(p.cell)] = a.map { (p.cell, $0) } } }
  func cancel() {
    (accs.values.map(\.cell) + ev.rows.values.flatMap(\.pl.values).map(\.cell)).forEach { $0.forceRevoke() }
    onEnd?()
  }
}
struct WSEvent {
  var meta: WSMeta, cOrd: UInt64, tOrd: UInt64?, pRev: UInt8 = 0, ep: UInt64, chg: WSCharge, pl: [WSKind: WSPayload]
  var bytes: Int { pl.values.reduce(0) { $0 + $1.count } }
  func ineligible(_ rev: UInt64) -> WSReason? { meta.isCaptureTerminal && (tOrd.map { $0 <= rev } ?? false) ? (cOrd <= rev ? nil : .changedAfterCutoff) : .activeAtCutoff }
  func eligible(_ rev: UInt64, _ maxID: UInt64) -> Bool { meta.id <= maxID && ineligible(rev) == nil }
}
public struct WebSocketInvalidation: Sendable, Equatable { let generation, revision: UInt64 }
struct WebSocketPage { let rows: [WSMeta], summary: WSSum, generation, revision: UInt64, firstAvailableEventID, nextCursor: UInt64?, missingBeforeCursor: Bool }
public struct WebSocketPayloadSnapshot: Sendable, Equatable { let bytes: Data, token: WSToken, eventID, revision: UInt64, totalRetainedBytes, offset: Int, complete, truncated: Bool, utf8: WSUTF8Status }
extension FlowStore {
  func wsMeta(_ n: Int) -> WSCharge? { webSocketBudget.res(.metadata, n) }
  func ws<T>(_ body: (inout WSStore) throws -> T) rethrows -> T { try state.withLockUnchecked { try body(&$0.ws) } }
  func wsSess(_ tok: WSToken, _ ok: (WSSession) -> Bool = { _ in true }, _ body: (inout WSStore, WSSession, inout Drain) -> Bool) { runDrain { st, w in
    guard let s = st.ws.sess(tok), ok(s) else { return }
    st.ws.changed(s)
    if body(&st.ws, s, &w) { st.ws.changed(s) }
  } }
  func beginWebSocket(flowID fid: Int, handshake hs: WSHS, contentAllowed allow: Bool = true) -> WSToken? {
    let bgt = webSocketBudget
    guard let hc = hs.res(bgt), let mc = wsMeta(2048), let tc = wsMeta(512) else { return nil }
    let cap = max(0, wsLim.observingSessions), want = ws { allow && $0.ss.values.filter(\.ok).count < cap }
    let sc = want ? bgt.res(.working, 32_768) : nil
    return runDrain { s, _ -> WSToken? in
      guard s.flows[fid] != nil && s.ws.ss[fid] == nil else { return nil }
      let ok = want && sc != nil && s.ws.ss.values.filter(\.ok).count < cap, tok = WSToken(flowID: fid, sessionID: UUID(), generation: s.ws.gen)
      let ss = WSSession(tok, hs, mc, hc, tc, ok ? sc : nil, ok, s.ws.on)
      (s.ws.ss[fid], s.ws.lRev) = (ss, s.ws.lRev &+ 1)
      s.ws.changed(ss)
      return tok
    }
  }
  func takeWebSocketScratchReservation(token tok: WSToken) -> WSRes? { ws { w -> WSCharge? in
    guard let s = w.sess(tok), let sc = s.scr else { return nil }
    s.scr = nil
    return sc
  }.map { WSRes(owner: $0) } }
  func webSocketRecordingState() -> WSRecordingState { ws { WSRecordingState(enabled: $0.on, epoch: $0.ep, revision: $0.rRev) } }
  func webSocketCaptureStamp(token tok: WSToken) -> WSStamp? { ws { w in
    guard let s = w.sess(tok), s.sum.lifecycle == .open else { return nil }
    if w.ing == .max {
      s.sum.lowerBound = true
      return nil
    }
    w.ing += 1
    return WSStamp(epoch: w.ep, enabled: w.on, ingressSequence: w.ing)
  } }
  func makeWebSocketAccumulator(token tok: WSToken, eventID eid: UInt64, epoch ep: UInt64, kind k: WSKind) -> WSAcc? {
    guard let m = wsMeta(512) else { return nil }
    let acc = WSAcc(tok, eid, ep, k, k == .application ? wsLim.decodedPrefixBytes : wsLim.wirePrefixBytes, webSocketBudget, m)
    return ws { w in
      guard let s = w.sess(tok), s.ok, s.sum.lifecycle == .open, w.on && ep == w.ep, s.ev[eid] != nil || eid > s.mID,
        !s.accs.values.contains(where: { !$0.active && $0.cell.eid == eid && $0.cell.kind == k }) else { return false }
      s.accs[OID(acc)] = (acc, false)
      return true
    } ? acc : nil
  }
  func setWebSocketRecording(enabled en: Bool, revision r: UInt64) { runDrain(true) { st, c in
    guard r > st.ws.rRev else { return }
    st.ws.rRev = r
    guard en != st.ws.on else { return }
    let on = en && st.ws.ep < .max
    st.ws.on = on
    satAdd(&st.ws.ep, 1)
    let now = Date()
    for s in st.ws.ss.values {
      st.ws.changed(s)
      if !on { c.rev += s.accs.values.map(\.cell) }
      guard s.sum.lifecycle == .open else { continue }
      for d in WSDir.allCases where !s.sum[d].capture.isStopped && s.sum[d].capture != .metadataOnly { s.sum[d].capture = on ? .resumePendingBoundary : s.sum.pauseCapture }
      if !on {
        st.ws.term(s, nil, .payloadUnavailable) { ev, rev in
          c.add(ev.pl.values)
          (s.sz, ev.pl, ev.meta.retainedBytes, ev.meta.integrity, ev.meta.revision) = (s.sz - ev.bytes, [:], 0, .partialPaused, rev)
        }
        if s.sum.pausedIntervals.currentStartedAt == nil { s.sum.pause(now, nil) }
      } else { s.sum.pause(nil, now) }
      st.ws.changed(s)
    }
    st.ws.changed()
  } }
  func registerWebSocketCancellation(token tok: WSToken, action fn: @escaping @Sendable () -> Void) -> Bool {
    let ok = ws { w in
      guard let s = w.sess(tok), s.ok, s.onEnd == nil, s.sum.lifecycle == .open else { return false }
      s.onEnd = fn
      return true
    }
    if !ok { fn() }
    return ok
  }
  enum WSPubStage { case prepared, accepted }
  static func cell(_ p: borrowing WSOwned?) -> WSAcc? { switch p { case .some(let v): v.cell case .none: nil } }
  func publishWebSocket(_ batch: consuming WebSocketEventBatch, token tok: WSToken, captureEpoch ep: UInt64, barrier: (@Sendable (WSPubStage) -> Void)? = nil) -> StoreAcceptance {
    let m = batch.metadata, id = m.id, dir = m.direction, st = batch.stamp, app = batch.application, wire = batch.wirePayload, lim = wsLim, bgt = webSocketBudget
    let aCell = Self.cell(app), wCell = Self.cell(wire), maxPB = max(0, lim.sessionPayloadBytes)
    var c = Drain(), acc = false, inv: [WSExporter] = []
    defer {
      if !acc { c.rev += [aCell, wCell].compactMap { $0 } }
      drain(inv, c)
    }
    let pre = ws { $0.admit(tok, ep, st, dir, m.order.ingressSequence) }
    guard pre == .accepted else { return pre }
    let ac = aCell?.counts ?? (0, 0), wc = wCell?.counts ?? (0, 0)
    guard let fc = mulOv(m.fragments.count, 64), let bc = addOv(512, fc), let cnt = addOv(ac.0, wc.0), let req = addOv(ac.1, wc.1),
      id > 0, m.fragments.count <= max(0, lim.fragmentDescriptors), m.diagnostics.count <= 8, m.diagnostics.allSatisfy(\.bounded), cnt <= maxPB else { return .captureBudgetExhausted }
    let mc = bc + m.diagnostics.reduce(0) { $0 + $1.metaCost }
    func room(_ w: WSStore?, _ s: WSSession) -> Bool {
      let ex = s.ev[id], add = ex == nil ? 1 : 0
      return s.ev.rows.count <= max(0, lim.sessionEvents) - add && cnt <= maxPB - (s.sz - (ex?.bytes ?? 0)) && (w.map { $0.evN <= max(0, lim.storeEvents) - add } ?? true)
    }
    func evict(_ so: Bool, _ need: () -> Bool) -> Bool {
      while need() {
        guard runDrain(false, { st, w -> Bool in
          guard let tgt = st.ws.sess(tok), st.ws.on, st.ws.ep == ep else { return false }
          var vic: (WSSession, WSEvent)?, ex: UInt64 = 0
          for s in (so && !room(nil, tgt)) ? [tgt] : Array(st.ws.ss.values) {
            ex &+= 1
            if let ev = s.ev.oldest(s === tgt ? id : nil, &ex), vic == nil || ev.meta.order < vic!.1.meta.order { vic = (s, ev) }
          }
          st.ws.evExam &+= ex
          guard let (s, ev) = vic else { return false }
          let em = ev.meta
          st.ws.inv(s.tok, ev, .evicted)
          s.mark(ev.pl, false)
          s.ev[em.id] = nil
          (s.sz, st.ws.evN, s.evM, s.sum.firstAvailableEventID) = (s.sz - ev.bytes, st.ws.evN - 1, max(s.evM ?? 0, em.id), s.ev.firstID)
          s.sum.addDropped(1, em.direction)
          st.ws.changed(s)
          w.add(ev.pl.values, ev)
          return true
        }) else { return false }
      }
      return true
    }
    var chg: WSCharge?, pl: [WSKind: WSPayload] = [:]
    guard evict(true, { !ws { w in w.sess(tok).map { room(w, $0) } ?? false } }),
      evict(false, {
        chg = wsMeta(mc)
        return chg == nil
      }),
      evict(false, { req > max(0, lim.retainedBytes) - bgt.usedBytes(category: .retained) }) else { return .captureBudgetExhausted }
    func prep(_ p: consuming WSOwned?, _ k: WSKind) -> Bool {
      guard let p else { return true }
      guard p.kind == k && p.cell.tok == tok && p.cell.eid == id && p.cell.ep == ep, let x = bgt.transferToRetained(p)?.prepared() else { return false }
      pl[k] = x
      return true
    }
    guard prep(app, .application), prep(wire, .wirePayload) else { return .captureBudgetExhausted }
    barrier?(.prepared)
    let (res, newly) = wsLock { s -> StoreAcceptance in
      let adm = s.ws.admit(tok, ep, st, dir)
      guard adm == .accepted, let ss = s.ws.sess(tok) else { return adm }
      guard room(s.ws, ss) else { return .captureBudgetExhausted }
      if let old = ss.ev[id] {
        guard old.ep == ep && old.meta.order == m.order && old.meta.direction == dir && !old.meta.isCaptureTerminal else { return .recordingPausedOrEpochChanged }
        ss.mark(old.pl, false)
        c.add(old.pl.values, old)
        ss.sz -= old.bytes
      } else if id <= ss.mID { return .revoked }
      else { s.ws.evN += 1 }
      var r = m
      s.ws.changed(ss)
      let rev = s.ws.rev
      (r.revision, r.retainedBytes) = (rev, UInt64(cnt))
      ss.ev[id] = WSEvent(meta: r, cOrd: rev, tOrd: r.isCaptureTerminal ? rev : nil, ep: ep, chg: chg!, pl: pl)
      (ss.mID, ss.sz, ss.sum.firstAvailableEventID, ss.sum[dir].capture) = (max(ss.mID, id), ss.sz + cnt, ss.ev.firstID, .observing)
      ss.mark(pl, r.completedAt != nil ? nil : true)
      s.ws.markRev(c.rev)
      return .accepted
    }
    (inv, acc) = (newly, res == .accepted)
    if acc { barrier?(.accepted) }
    return res
  }
  func recordWebSocketState(_ upd: WSStateUpdate, token tok: WSToken) {
    var cand: WSCharge?
    if case .capture(_, _, let d?) = upd {
      guard d.bounded else { return }
      cand = wsMeta(d.metaCost)
    }
    wsSess(tok) { w, s, c in
      switch upd {
      case .capture(let dir, let cap, let diag):
        guard !s.sum[dir].capture.isStopped, !cap.admitsContent || (w.on && s.sum[dir].capture.admitsContent) else { return false }
        s.sum[dir].capture = cap
        if cap.isStopped { w.abandon(s, dir) }
        if let old = s.dC.removeValue(forKey: dir) { c.keep.append(old) }
        (s.sum[dir].diagnostic, s.dC[dir], s.tD) = cand != nil ? (diag, cand, s.tD) : (diag != nil && s.tD == nil ? (WSDiag(code: diag!.code), nil, dir) : (nil, nil, s.tD))
      case .observedBytes(let dir, let wire, let app, let lb):
        let o1 = satAdd(&s.sum[dir].wireBytes, wire), o2 = satAdd(&s.sum[dir].applicationBytes, app)
        if lb || o1 || o2 { s.sum.lowerBound = true }
      case .pausedInterval(let st, let en): s.sum.pause(st, en)
      case .droppedEvents(let dir, let n): s.sum.addDropped(n, dir)
      case .closeCode(let dir, let code): s.sum[dir].closeCode = code
      case .closeFrame(let dir, let code): (s.sum[dir].completedClose, s.sum[dir].closeCode) = (true, code)
      }
      return true
    }
  }
  func retire(_ s: WSSession, _ ic: Bool, _ c: inout Drain) {
    (s.ok, c.rev) = (false, c.rev + s.accs.values.filter { !$0.active }.map(\.cell))
    if let sc = s.scr { c.keep.append(sc) }
    if let fn = s.onEnd { if ic { c.post.append(fn) } else { c.keep.append(fn) } }
    (s.scr, s.onEnd) = (nil, nil)
  }
  func releaseWebSocketObservation(token tok: WSToken) { wsSess(tok, \.ok) { w, s, c in
    retire(s, false, &c)
    for d in WSDir.allCases {
      w.abandon(s, d)
      if s.sum[d].capture.admitsContent || s.sum[d].capture == .paused { s.sum[d].capture = .contentStoppedUntilReconnect }
    }
    return true
  } }
  func endWebSocket(token tok: WSToken, transport tr: WebSocketTransportEnd) { wsSess(tok, { $0.ended.insert(tr.direction).inserted }) { w, s, c in
    let d = tr.direction
    s.sum[d].capture = .contentStoppedUntilReconnect
    w.term(s, d) { ev, rev in
      (ev.meta.completedAt, ev.meta.monotonicEnd, ev.meta.revision) = (tr.at, tr.monotonic, rev == .max ? .max : rev + 1)
      if ev.meta.integrity != .partialPaused { ev.meta.integrity = .incompleteTransport }
      s.mark(ev.pl, nil)
    }
    if s.ended.count == 2 {
      let both = s.sum.clientToServer.completedClose && s.sum.serverToClient.completedClose
      (s.sum.closedAt, s.sum.lifecycle, w.lRev) = (tr.at, both ? .transportClosed : .transportEndedWithoutClose, w.lRev &+ 1)
      retire(s, true, &c)
    }
    return true
  } }
  func webSocketToken(flowID fid: Int) -> WSToken? { ws { $0.ss[fid]?.tok } }
  func webSocketSummary(token tok: WSToken) -> WSSum? { ws { $0.sess(tok)?.sum } }
  func webSocketHARSummary(token tok: WSToken) -> WebSocketHARSummary? { ws { $0.sess(tok).map {
    let s = $0.sum
    var o: FSJObj = ["schemaVersion": 1, "messagesIncluded": false, "token": tok, "lifecycle": s.lifecycle, "lowerBound": s.lowerBound,
      "openedAt": s.openedAt, "closedAt": s.closedAt, "pausedIntervals": s.pausedIntervals, "limits": wsLim, "wireByteDomain": wsWireDom, "applicationByteDomain": wsAppDom]
    for (p, x) in [("client", s.clientToServer), ("server", s.serverToClient)] {
      o.d.merge(jo(["\(p)Capture": x.capture, "\(p)WireBytes": x.wireBytes, "\(p)ApplicationBytes": x.applicationBytes,
        "\(p)DroppedEvents": x.droppedEvents, "\(p)CompletedClose": x.completedClose, "\(p)CloseCode": x.closeCode]).d) { _, b in b }
    }
    return o
  } } }
  func webSocketPage(token tok: WSToken, after c: UInt64?, limit l: Int) -> WebSocketPage? { wsPage(tok, c, l, false) }
  func webSocketPage(token tok: WSToken, before c: UInt64?, limit l: Int) -> WebSocketPage? { wsPage(tok, c, l, true) }
  func wsPage(_ tok: WSToken, _ cur: UInt64?, _ lim: Int, _ desc: Bool) -> WebSocketPage? {
    let cap = max(0, min(lim, min(200, wsLim.pageRows)))
    return ws { w in
      guard let s = w.sess(tok) else { return nil }
      let rows = s.ev.slice(cur, desc, cap).map(\.meta)
      let miss = s.evM.map { e in desc ? ((rows.first?.id ?? cur).map { e < $0 } ?? true) : (cur.map { $0 < e } ?? true) } ?? false
      return WebSocketPage(rows: rows, summary: s.sum, generation: w.gen, revision: w.rev, firstAvailableEventID: s.sum.firstAvailableEventID, nextCursor: desc ? rows.first?.id : rows.last?.id, missingBeforeCursor: miss)
    }
  }
  func webSocketPayload(token tok: WSToken, eventID eid: UInt64, kind k: WSKind, maxBytes m: Int) -> WSPaySnap? { wsPayload(tok, eid, k, 0, m, nil) }
  func webSocketPayloadChunk(token tok: WSToken, eventID eid: UInt64, kind k: WSKind, offset o: Int, maxBytes m: Int, expectedRevision r: UInt64) -> WSPaySnap? { wsPayload(tok, eid, k, o, m, r) }
  func wsPayload(_ tok: WSToken, _ id: UInt64, _ k: WSKind, _ o: Int, _ m: Int, _ expRev: UInt64?) -> WSPaySnap? {
    let lim = max(0, min(m, min(262_144, wsLim.readerPayloadBytes)))
    return o >= 0 ? ws { w in
      guard let ev = w.sess(tok)?.ev[id], expRev == nil || ev.meta.revision == expRev, let pl = ev.pl[k], let cp = pl.cell.copy(o, lim) else { return nil }
      return WSPaySnap(bytes: cp.bytes, token: tok, eventID: id, revision: ev.meta.revision, totalRetainedBytes: cp.total, offset: o, complete: pl.complete, truncated: pl.truncated, utf8: ev.meta.utf8)
    } : nil
  }
  func webSocketChanges() -> AsyncStream<WebSocketInvalidation> {
    guard let chg = wsMeta(128) else { return AsyncStream { $0.finish() } }
    return stream(\.ws.sub, .milliseconds(100), .bufferingNewest(1), chg, { $0.ws.lastRev = nil }) { s, id in
      guard s.ws.sub?.id == id, s.ws.lastRev != s.ws.rev else { return nil }
      s.ws.lastRev = s.ws.rev
      return WebSocketInvalidation(generation: s.ws.gen, revision: s.ws.rev)
    }
  }
}
