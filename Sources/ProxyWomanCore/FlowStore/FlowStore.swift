import Foundation
import os
typealias Lock<T> = OSAllocatedUnfairLock<T>
typealias OID = ObjectIdentifier
public struct FlowChange: Sendable { var cleared: Bool, removed: [Int] = [], upserted: [Flow] }
struct FlowChangeStamp: Equatable { let flows, webSocketLifecycle: UInt64 }
struct Sub<T: Sendable>: Sendable {
  let id: UUID, cont: AsyncStream<T>.Continuation, task: Task<Void, Never>, charge: WSCharge?
  func finish() {
    task.cancel()
    cont.finish()
  }
}
struct Drain {
  var rev: [WSAcc] = [], sess: [WSSession] = [], keep: [any Sendable] = [], pre: [@Sendable () -> Void] = [], post: [@Sendable () -> Void] = [], rec: [URL] = []
  mutating func add(_ p: some Sequence<WSPayload>, _ x: (any Sendable)? = nil) {
    rev += p.map(\.cell)
    keep += p.map { $0 as any Sendable } + (x.map { [$0] } ?? [])
  }
}
public final class FlowStore: Sendable {
  static let defaultMaxFlows = 100_000, defaultMaxSpilledBytes = 2_147_483_648, defaultMaxResidentBodyBytes = 134_217_728, defaultMaxActiveBodyBytes = 33_554_432
  struct State {
    var ws = WSStore(), nid = 1, lo = 1, sp = 0, res = 0, hid = 0, clr = false, mut: UInt64 = 0
    var flows: [Int: Flow] = [:], onRm: [Int: [@Sendable () -> Void]] = [:], pend: Set<Int> = [], held: Set<Int> = [], rem: [Int] = [], sub: Sub<FlowChange>?
  }
  let dir: URL, iv: Duration, mF, mS, mC, mR: Int, bgt: BodyBudget
  let bodies = BodyStore(), state = Lock(initialState: State()), webSocketLimits: WSLim, webSocketBudget: WSBudget
  var wsLim: WSLim { webSocketLimits }
  init(bodyDirectory bd: URL, batchInterval bi: Duration = .milliseconds(100), maxFlows mf: Int = defaultMaxFlows, maxSpilledBytes ms: Int = defaultMaxSpilledBytes,
    maxCapturedBodyBytes mc: Int = BodyCapture.defaultMaxCapturedBytes, maxResidentBodyBytes mr: Int = defaultMaxResidentBodyBytes,
    maxActiveBodyBytes ma: Int = defaultMaxActiveBodyBytes, webSocketLimits wl: WSLim = .init()) {
    (webSocketLimits, webSocketBudget, dir, iv) = (wl, WSBudget(limits: wl), bd, bi)
    (mF, mS, mC, mR, bgt) = (max(0, mf), max(0, ms), mc, max(0, mr), BodyBudget(limit: ma))
  }
  deinit {
    let (ss, wsSub, sub) = state.withLock { s in
      let all = Array(s.ws.ss.values)
      all.forEach { s.ws.inv($0.tok, nil, .tokenInvalidated) }
      s.ws.ss = [:]
      return (all, s.ws.sub, s.sub)
    }
    ss.forEach { $0.cancel() }
    wsSub?.finish()
    sub?.finish()
  }
  func wsLock<T>(_ body: (inout State) throws -> T) rethrows -> (T, [WSExporter]) { try state.withLockUnchecked { s in
    assert(s.ws.inv.isEmpty)
    let v = try body(&s), inv = s.ws.inv
    s.ws.inv = []
    return (v, inv)
  } }
  func drain(_ inv: [WSExporter], _ w: Drain, _ inc: Bool = false) {
    w.pre.forEach { $0() }
    var seen = Set<OID>()
    for ex in inv + (inc ? ws { $0.exp.values.filter { $0.why != nil } } : []) where seen.insert(OID(ex)).inserted { ex.gate.withLock {} }
    w.sess.forEach { $0.cancel() }
    w.rev.forEach { $0.forceRevoke() }
    w.post.forEach { $0() }
    w.rec.forEach(BodyStore.discard)
    guard !w.rev.isEmpty else { return }
    ws { st in
      for c in w.rev {
        guard let s = st.sess(c.tok) else { continue }
        if let r = s.ev[c.eid], r.pl[c.kind]?.cell === c, !c.isLive { s.ev[c.eid]?.pRev &= ~c.kind.bit }
        s.accs[OID(c)] = nil
      }
    }
  }
  @discardableResult func runDrain<T>(_ inc: Bool = false, _ body: (inout State, inout Drain) -> T) -> T {
    var w = Drain()
    let (r, inv) = wsLock { s -> T in
      let v = body(&s, &w)
      s.ws.markRev(w.rev)
      return v
    }
    drain(inv, w, inc)
    return r
  }
  func commit(_ f: inout Flow, _ old: Flow?, _ dp: Bool, _ s: inout State, _ o: inout Drain) {
    let fid = f.id
    func keep(_ b: BodyRef?) -> BodyRef? { b.flatMap { acct($0, fid, true, &s).ok ? $0 : nil } }
    func slice(_ sn: inout MsgSnap?) { if let sl = sn?.body, !acct(sl.ref, fid, true, &s).ok { (sn!.body, sn!.bodyState) = (nil, .unavailable) } }
    (f.requestBody, f.responseBody) = (keep(f.requestBody), keep(f.responseBody))
    for b in f.messages.keys { slice(&f.messages[b]) }
    if f.executeOverlay != nil { for k in [\ExecuteOverlay.request, \.response] { slice(&f.executeOverlay![keyPath: k]) } }
    (s.flows[fid], s.mut) = (f, s.mut &+ 1)
    s.hid += (f.isHidden ? 1 : 0) - (old?.isHidden == true ? 1 : 0)
    if let old {
      o.rec += dropBodies(old, &s)
      if f.state != .inProgress { s.held.remove(fid) }
    } else if dp { s.held.insert(fid) }
    if !s.held.contains(fid) { s.pend.insert(fid) }
    while !s.flows.isEmpty, s.flows.count > mF || s.sp > mS || s.res > mR {
      let id = s.lo
      s.lo += 1
      guard let ev = s.flows.removeValue(forKey: id) else { continue }
      if ev.isHidden { s.hid -= 1 }
      o.pre += s.onRm.removeValue(forKey: id) ?? []
      o.rec += dropBodies(ev, &s)
      s.pend.remove(id)
      s.held.remove(id)
      s.rem.append(id)
      if let ws = s.ws.ss.removeValue(forKey: id) {
        s.ws.evN -= ws.ev.rows.count
        s.ws.inv(ws.tok, nil, .tokenInvalidated)
        o.sess.append(ws)
        s.ws.changed()
      }
    }
  }
  @discardableResult func begin(deferringPublication dp: Bool = false, _ make: (Int) -> Flow) -> Int { runDrain { s, o in
    let id = s.nid
    s.nid += 1
    var f = make(id)
    precondition(f.id == id)
    commit(&f, nil, dp, &s, &o)
    return id
  } }
  @discardableResult func update(_ id: Int, _ mutate: (inout Flow) -> Void) -> Bool { runDrain { s, o in
    guard var f = s.flows[id] else {
      var tmp = Flow(id: id, scheme: "", method: "", host: "", port: 0, path: "")
      mutate(&tmp)
      o.rec += Self.refs(tmp).compactMap { if case .managed(let h) = $0, h.registry === bodies { bodies.release(h.id).1 } else { nil } }
      return false
    }
    let old = f
    mutate(&f)
    commit(&f, old, false, &s, &o)
    return true
  } }
  func publish(_ id: Int) { state.withLock { if $0.held.remove(id) != nil, $0.flows[id] != nil { $0.pend.insert(id) } } }
  func registerFlowRemoval(flowID fid: Int, action a: @escaping @Sendable () -> Void) -> Bool { state.withLock { s in
    guard s.flows[fid] != nil else { return false }
    s.onRm[fid, default: []].append(a)
    return true
  } }
  func flow(_ id: Int) -> Flow? { state.withLock { $0.flows[id] } }
  func allFlows() -> [Flow] { state.withLock { Array($0.flows.values) }.sorted { $0.id < $1.id } }
  var flowCount: Int { state.withLock { $0.flows.count } }
  func visibleFlow(_ id: Int) -> Flow? { state.withLock { $0.flows[id].flatMap { $0.isHidden ? nil : $0 } } }
  func visibleFlows() -> [Flow] { state.withLock { $0.flows.values.filter { !$0.isHidden } }.sorted { $0.id < $1.id } }
  var visibleFlowCount: Int { state.withLock { $0.flows.count - $0.hid } }
  var changeStamp: FlowChangeStamp { state.withLock { FlowChangeStamp(flows: $0.mut, webSocketLifecycle: $0.ws.lRev) } }
  func openWebSocketFlowIDs() -> Set<Int> { state.withLock { Set($0.ws.ss.compactMap { $0.value.sum.lifecycle == .open ? $0.key : nil }) } }
  func visibleFlowIDs() -> [Int] { state.withLock { s in (s.lo..<s.nid).filter { s.flows[$0]?.isHidden == false } } }
  func setComment(_ t: String?, for id: Int) { update(id) { $0.comment = Flow.limitedComment(t) } }
  func setManualMark(_ mark: FlowMark?, for id: Int) {
    var m = mark
    m?.source = .manual
    update(id) { $0.manualMark = m }
  }
  func recentFlows(limit lim: Int, includeHidden inc: Bool = false) -> [Flow] { lim > 0 ? state.withLock { s in
    let fs = s.flows
    return Array(stride(from: s.nid - 1, through: s.lo, by: -1).lazy.compactMap { fs[$0] }.filter { inc || !$0.isHidden }.prefix(lim).reversed())
  } : [] }
  func clear() { runDrain(true) { s, o in
    o.rec += s.flows.values.flatMap { dropBodies($0, &s) }
    o.sess += s.ws.ss.values
    o.pre += s.onRm.values.flatMap { $0 }
    o.sess.forEach { s.ws.inv($0.tok, nil, .tokenInvalidated) }
    (s.flows, s.pend, s.held, s.rem, s.onRm) = ([:], [], [], [], [:])
    (s.lo, s.sp, s.res, s.hid, s.clr, s.mut) = (s.nid, 0, 0, 0, true, s.mut &+ 1)
    (s.ws.ss, s.ws.evN) = ([:], 0)
    satAdd(&s.ws.gen, 1)
    s.ws.changed()
  } }
  func makeBodyCapture() -> BodyCapture { BodyCapture(directory: dir, maxCapturedBytes: mC, budget: bgt, registry: bodies) }
  func acquireBody(_ b: BodyRef) throws -> BodyLease { try b.openReadLease() }
  func makeManagedBody(_ d: Data) -> BodyRef { .managed(bodies.registerMemory(d)) }
  func bodyOwnershipSnapshot() -> BodyStore.OwnershipSnapshot { bodies.snapshot() }
  func stream<T: Sendable>(_ slot: WritableKeyPath<State, Sub<T>?> & Sendable, _ dur: Duration, _ buf: AsyncStream<T>.Continuation.BufferingPolicy,
    _ chg: WSCharge?, _ install: @Sendable (inout State) -> Void, _ poll: @escaping @Sendable (inout State, UUID) -> T?) -> AsyncStream<T> {
    let (st, ct) = AsyncStream<T>.makeStream(bufferingPolicy: buf), id = UUID()
    let t = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: dur)
        guard !Task.isCancelled, let self else { return }
        if let x = self.state.withLock({ poll(&$0, id) }) { ct.yield(x) }
      }
    }
    let sub = Sub(id: id, cont: ct, task: t, charge: chg)
    state.withLock { s -> Sub<T>? in
      defer { s[keyPath: slot] = sub }
      install(&s)
      return s[keyPath: slot]
    }?.finish()
    ct.onTermination = { [weak self] _ in
      t.cancel()
      _ = self?.state.withLock { s -> Sub<T>? in
        guard s[keyPath: slot]?.id == id else { return nil }
        defer { s[keyPath: slot] = nil }
        return s[keyPath: slot]
      }
    }
    return st
  }
  func changes() -> AsyncStream<FlowChange> { stream(\.sub, iv, .unbounded, nil, { $0.pend.formUnion(Set($0.flows.keys).subtracting($0.held)) }) { s, id in
    guard s.sub?.id == id, s.clr || !s.pend.isEmpty || !s.rem.isEmpty else { return nil }
    let c = FlowChange(cleared: s.clr, removed: s.rem, upserted: s.pend.sorted().compactMap { s.flows[$0] })
    (s.pend, s.rem, s.clr) = ([], [], false)
    return c
  } }
  static func refs(_ f: Flow) -> [BodyRef] { [f.requestBody, f.responseBody, f.executeOverlay?.request?.body?.ref, f.executeOverlay?.response?.body?.ref].compactMap { $0 } + f.messages.values.compactMap { $0.body?.ref } }
  func acct(_ b: BodyRef, _ id: Int, _ add: Bool, _ s: inout State) -> (ok: Bool, url: URL?) {
    func bump(_ disk: Bool, _ n: Int) { if disk { s.sp += add ? n : -n } else { s.res += add ? n : -n } }
    switch b {
    case .memory(let d): bump(false, d.count)
    case .file(_, let sz): bump(true, sz)
    case .managed(let h) where add:
      guard let first = bodies.retain(h, id) else { return (false, nil) }
      if first { bump(h.isOnDisk, h.size) }
    case .managed(let h):
      let (unref, u) = h.registry === bodies ? bodies.release(h.id, fid: id) : (false, nil)
      if unref { bump(h.isOnDisk, h.size) }
      return (true, u)
    }
    return (true, nil)
  }
  func dropBodies(_ f: Flow, _ s: inout State) -> [URL] { Self.refs(f).compactMap { acct($0, f.id, false, &s).url } }
}
