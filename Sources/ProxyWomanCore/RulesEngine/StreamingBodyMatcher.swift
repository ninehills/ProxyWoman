import CBodyCodec
import Foundation

struct BPred: Hashable {
  enum Operation: String, Hashable { case contains, equals, startsWith, endsWith, isEmpty, regex }
  var op: Operation, value: String, caseSensitive: Bool
  init(op: Operation, value: String = "", caseSensitive: Bool = false) {
    (self.op, self.value, self.caseSensitive) = (op, op == .isEmpty ? "" : value, op == .isEmpty ? true : caseSensitive)
  }
  init?(row: RRow) {
    let op: Operation? = switch row.op {
    case .contains, .notContains: .contains
    case .equals, .notEquals: .equals
    case .startsWith: .startsWith
    case .endsWith: .endsWith
    case .isEmpty, .isNotEmpty: .isEmpty
    case .regex: .regex
    default: nil
    }
    guard let op else { return nil }
    self.init(op: op, value: row.value, caseSensitive: row.caseSensitive)
  }
}
enum PredRes: Equatable { case matched, noMatch, timedOut, disabled, unreadable }
struct PredRep: Equatable { var results: [BPred: PredRes] = [:], readOnlyCS = false, decodedN = 0 }
private func rwBody(_ r: Rule, _ d: RDir) -> Bool { r.actions.contains { if case .rewriteBody(let x, _) = $0.kind { x == d } else { false } } }
private func isLater(_ d: RDir, _ jp: EvPt) -> Bool { (d == .request && jp >= .response) || (d == .response && jp == .completion) }
private func atOrPre(_ d: RDir, _ jp: EvPt) -> Bool { (d == .request && jp < .response) || (d == .response && jp <= .response) }
private func simdHit(_ hay: UnsafePointer<UInt8>, _ hLen: Int, _ needle: [UInt8], _ ci: Int32) -> Bool {
  needle.withUnsafeBufferPointer { nb in nb.baseAddress.map { pw_simd_find(hay, hLen, $0, nb.count, ci) >= 0 } ?? false }
}
private func backUTF8<C: RandomAccessCollection>(_ b: C, _ from: Int) -> Int where C.Element == UInt8, C.Index == Int {
  var i = from
  while i > 0 && (b[i] & 0xC0) == 0x80 { i -= 1 }
  return i
}
private let scanBlk = 65_536
struct BodyMatchPlan: Equatable {
  let preds: [BPred], hasRW: Bool
  var isEmpty: Bool { preds.isEmpty }
  var trivial: [Int] = [], empties: [Int] = [], starts: [Int] = [], ends: [Int] = [], equals: [Int] = []
  var maxHead = 0, maxTail = 0, maxEq = 0, overlap = 0
  var simd: [(idx: Int, bytes: [UInt8], ci: Int32)] = [], nonASCII: [(idx: Int, bytes: [UInt8])] = [], regexes: [Int] = []
  var needsWin: Bool { !simd.isEmpty || !nonASCII.isEmpty || !regexes.isEmpty }
  init(rules: [Rule], direction d: RDir) {
    let field: CFld = d == .request ? .requestBody : .responseBody
    var seen = Set<BPred>(), col: [BPred] = [], sawRW = false, sawLater = false, up = false
    for r in rules where !r.isConnectOnlyRule {
      let rows = r.conditions.rows.filter { $0.field == field }, jp = r.conditions.judgmentPoint
      if !rows.isEmpty {
        (up, sawLater) = (up || sawRW, sawLater || isLater(d, jp))
        col += rows.compactMap(BPred.init).filter { seen.insert($0).inserted }
      }
      if atOrPre(d, jp), rwBody(r, d) { sawRW = true }
    }
    self.init(preds: col, hasRW: up || (sawLater && sawRW))
  }
  init(group: RCG, field: CFld) { self.init(preds: group.rows.filter { $0.field == field }.compactMap(BPred.init)) }
  init(preds raw: [BPred], hasRW: Bool = false) {
    var seen = Set<BPred>()
    let dedup = raw.filter { seen.insert($0).inserted }
    (preds, self.hasRW) = (dedup, hasRW)
    func win(_ k: BPred) -> Int { k.caseSensitive || isASCII(k.value) ? k.value.u8n : max(k.value.lo.u8n * 4 + 16, 64) }
    for (i, k) in dedup.enumerated() {
      switch k.op {
      case .isEmpty: empties.append(i)
      case .startsWith: if k.value.isEmpty { trivial.append(i) } else { starts.append(i) }
      case .endsWith: if k.value.isEmpty { trivial.append(i) } else { ends.append(i) }
      case .equals: if k.value.isEmpty { empties.append(i) } else { equals.append(i) }
      case .contains:
        if k.value.isEmpty { trivial.append(i) }
        else if k.caseSensitive || isASCII(k.value) {
          let b = k.caseSensitive ? Array(k.value.utf8) : asciiLoBytes(k.value)
          simd.append((i, b, k.caseSensitive ? 0 : 1))
          overlap = max(overlap, max(0, b.count - 1))
        } else {
          let b = Array(k.value.lo.utf8)
          nonASCII.append((i, b))
          overlap = max(overlap, max(b.count * 4 + 16, 64))
        }
      case .regex:
        regexes.append(i)
        overlap = max(overlap, 4096)
      }
    }
    maxHead = starts.map { win(dedup[$0]) }.max() ?? 0
    maxTail = ends.map { win(dedup[$0]) }.max() ?? 0
    maxEq = equals.map { win(dedup[$0]) }.max() ?? 0
  }
  static func == (l: Self, r: Self) -> Bool { l.preds == r.preds && l.hasRW == r.hasRW }
}
final class StreamingBodyEvaluator {
  enum FeedOutcome: Equatable { case needMore, earlyDecided(BPeek), overflowTooLarge, failed(RCode) }
  private let hs: [HF], plan: BPlan, lim: Lim, cache: PCache, earlyExit: Bool, rxLim: Duration?
  private var mat: Bool, matB = Data(), decomp: BodyDecomp?, tDec: TxtDec?, ro = false
  private var rawN = 0, decN = 0, outN = 0, fail: RCode?, early: BPeek?, canc = false, done = false
  private var res: [PredRes?], left: Int, preBuf: [UInt8] = [], tailBuf: [UInt8] = []
  private var rx: [(pat: RxPat?, dl: Duration?, ran: Bool, strikes: Bool)] = [], win: [UInt8] = [], wOff = 0, scanned = 0
  init(
    headers: [HF], plan: BPlan, limits: Lim = Lim(), cache: PCache = .shared,
    materializeWithinRewriteCap mat: Bool = false, allowEarlyExit earlyExit: Bool = false, bRxLim rxLim: Duration? = nil
  ) {
    (hs, self.plan, lim, self.cache, self.mat, self.earlyExit, self.rxLim) = (headers, plan, limits, cache, mat, earlyExit, rxLim)
    (res, left) = ([PredRes?](repeating: nil, count: plan.preds.count), plan.preds.count)
    if plan.needsWin { win.reserveCapacity(scanBlk + plan.overlap) }
  }
  private func clear() { (matB, win, preBuf, tailBuf) = (Data(), [], [], []) }
  private func isCanc(_ isC: () -> Bool) -> Bool {
    if !canc && isC() { canc = true }
    return canc
  }
  private func fErr(_ c: RCode) -> FeedOutcome { c == .bodyTooLarge ? .overflowTooLarge : .failed(c) }
  func feed(_ data: Data, isCancelled: () -> Bool = { false }) -> FeedOutcome { data.withU8 { feed($0, isCancelled: isCancelled) } }
  func feed(_ b: U8Buf, isCancelled isC: () -> Bool = { false }) -> FeedOutcome {
    if isCanc(isC) { return .earlyDecided(.notCollected) }
    if let p = early { return .earlyDecided(p) }
    if let f = fail { return fErr(f) }
    guard !b.isEmpty else { return .needMore }
    if decomp == nil {
      let ct = hs.hdr("content-type")
      let err: RCode? = TCodec.isText(ct) ? runDec {
        self.decomp = try BodyDecomp(self.hs.hdr("content-encoding"), self.lim.conditionBodyBytes)
        let d = try TxtDec(ct)
        (self.tDec, self.ro) = (d, d.isReadOnly)
      } : .bodySkippedNotText
      if let err {
        fail = err
        return fErr(err)
      }
    }
    rawN += b.count
    if let f = runDec({ _ = try decomp!.feed(b) { try self.pump($0, self.tDec!, isC) } }) { return fErr(f) }
    if canc { return .earlyDecided(.notCollected) }
    if let p = early {
      clear()
      return .earlyDecided(p)
    }
    return .needMore
  }
  func finish(isCancelled isC: () -> Bool = { false }) -> BPeek {
    if isCanc(isC) { return .notCollected }
    if let p = early { return p }
    if let f = fail { return .skipped(f) }
    if done { return .empty }
    done = true
    guard rawN > 0, let decomp, let tDec else { return .empty }
    if let f = runDec({
      try decomp.finish { try self.pump($0, tDec, isC) }
      if !self.canc, self.early == nil { try tDec.finish { self.handleUTF8($0, isC) } }
    }) { return .skipped(f) }
    if isCanc(isC) { return .notCollected }
    defer { clear() }
    if let p = early { return p }
    guard outN > 0 else { return .empty }
    if mat { return ro ? .readOnlyText(u8Str(matB)) : .text(u8Str(matB)) }
    endEOF(isC)
    return isCanc(isC) ? .notCollected : .evaluated(buildRep())
  }
  static func eval(
    _ lease: HTTPBodyReadLease, _ off0: Int, _ cnt: Int, _ hs: [HF], _ plan: BPlan, _ lim: Lim = Lim(),
    _ c: PCache = .shared, _ mat: Bool = false, _ early: Bool = true, _ isC: @Sendable () -> Bool = { false }
  ) -> BPeek {
    guard cnt > 0 else { return .empty }
    guard cnt <= lim.conditionBodyBytes else { return .skipped(.bodyTooLarge) }
    if isC() { return .notCollected }
    let ct = hs.hdr("content-type")
    guard TCodec.isText(ct), let cs = TxtDec.cs(ct) else { return .skipped(.bodySkippedNotText) }
    let ev = Self(headers: hs, plan: plan, limits: lim, cache: c, materializeWithinRewriteCap: mat, allowEarlyExit: early)
    if !BCodec.hasRealEncoding(hs.hdr("content-encoding")), cs.zeroCopy, !mat {
      return (try? lease.withMappedBytes(offset: off0, count: cnt) { ev.feedAll($0, isC) }) ?? .skipped(.bodySkippedUnavailable)
    }
    var off = off0, end = off0 + cnt
    while off < end {
      if isC() { return .notCollected }
      guard let ch = try? lease.readChunkSync(offset: off, maxBytes: min(scanBlk, end - off)), !ch.isEmpty else { return .skipped(.bodySkippedUnavailable) }
      off += ch.count
      if let d = ev.doneFrom(ev.feed(ch, isCancelled: isC)) { return d }
    }
    return ev.finish(isCancelled: isC)
  }
  static func eval(_ data: Data, _ hs: [HF], _ plan: BPlan, _ lim: Lim = Lim(), _ c: PCache = .shared, _ mat: Bool = false, _ early: Bool = true) -> BPeek {
    guard !data.isEmpty else { return .empty }
    guard data.count <= lim.conditionBodyBytes else { return .skipped(.bodyTooLarge) }
    let ev = Self(headers: hs, plan: plan, limits: lim, cache: c, materializeWithinRewriteCap: mat, allowEarlyExit: early)
    return data.withU8 { ev.feedAll($0) { false } }
  }
  private func feedAll(_ b: U8Buf, _ isC: () -> Bool) -> BPeek {
    guard let base = b.baseAddress, !b.isEmpty else { return .empty }
    var pos = 0
    while pos < b.count {
      if isC() { return .notCollected }
      let n = min(scanBlk, b.count - pos)
      if let d = doneFrom(feed(U8Buf(start: base + pos, count: n), isCancelled: isC)) { return d }
      pos += n
    }
    return finish(isCancelled: isC)
  }
  private func doneFrom(_ o: FeedOutcome) -> BPeek? {
    switch o {
    case .needMore: nil
    case .earlyDecided(let p): p
    case .overflowTooLarge: .skipped(.bodyTooLarge)
    case .failed(let c): .skipped(c)
    }
  }
  private func pump(_ dec: U8Buf, _ td: TxtDec, _ isC: () -> Bool) throws -> Bool {
    if isCanc(isC) { return true }
    decN += dec.count
    return try td.feed(dec) { self.handleUTF8($0, isC) }
  }
  private func handleUTF8(_ chunk: U8Buf, _ isC: () -> Bool) -> Bool {
    if isCanc(isC) { return true }
    let n = chunk.count, p = plan
    guard n > 0, let base = chunk.baseAddress else { return false }
    if outN == 0 {
      for i in p.empties { decide(i, .noMatch) }
      for i in p.trivial { decide(i, .matched) }
      if rx.isEmpty && !p.regexes.isEmpty {
        rx = p.regexes.map { pi in
          let k = p.preds[pi]
          guard let c = try? cache.bodyRegex(k.value, !k.caseSensitive) else {
            decide(pi, .unreadable)
            return (nil, nil, false, true)
          }
          if c.isDisabled { decide(pi, .disabled) }
          return (c, nil, false, true)
        }
      }
    }
    outN += n
    if mat {
      if decN <= lim.rewriteBodyBytes, matB.count + n <= lim.rewriteBodyBytes { matB.append(base, count: n) }
      else { (mat, matB) = (false, Data()) }
    }
    let needH = p.starts.contains { res[$0] == nil }
    var needEq = p.equals.contains { res[$0] == nil }
    if needEq && outN > p.maxEq {
      for i in p.equals { decide(i, .noMatch) }
      needEq = false
    }
    let keepPre = max(needH ? p.maxHead : 0, needEq ? p.maxEq : 0)
    if keepPre > 0 {
      if keepPre > preBuf.count {
        var take = min(n, keepPre - preBuf.count)
        while take < n && (base[take] & 0xC0) == 0x80 { take += 1 }
        preBuf += U8Buf(start: base, count: take)
      }
      if needH && preBuf.count >= p.maxHead {
        settle(p.starts, .startsWith, preBuf)
        if !needEq { preBuf = [] }
      }
    } else if !preBuf.isEmpty { preBuf = [] }
    if p.maxTail > 0 {
      let k = p.maxTail
      if n >= k {
        let s = backUTF8(chunk, n - k)
        tailBuf.removeAll(keepingCapacity: true)
        tailBuf += U8Buf(start: base + s, count: n - s)
      } else {
        tailBuf += chunk
        if tailBuf.count > k * 2 + 64 { tailBuf.removeFirst(backUTF8(tailBuf, tailBuf.count - k)) }
      }
    }
    if p.needsWin {
      let maxW = scanBlk + p.overlap
      var off = 0
      while off < n {
        var take = min(n - off, max(4, maxW - win.count))
        if off + take < n {
          while take > 0 && (base[off + take] & 0xC0) == 0x80 { take -= 1 }
          if take == 0 { take = min(4, n - off) }
        }
        win += U8Buf(start: base + off, count: take)
        off += take
        scanLit()
        if chkEarly() { return true }
        if win.count >= maxW {
          scanSlow(false)
          if chkEarly() { return true }
          if win.count > p.overlap {
            let drop = backUTF8(win, win.count - p.overlap)
            if drop > 0 {
              win.removeFirst(drop)
              (wOff, scanned) = (wOff + drop, max(0, scanned - drop))
            }
          }
        }
      }
    }
    return chkEarly()
  }
  private func runDec(_ body: () throws -> Void) -> RCode? {
    do {
      try body()
      return nil
    } catch {
      let c: RCode = (error as? BCodec.Failure) == .tooLarge ? .bodyTooLarge : .bodySkippedNotText
      fail = c
      clear()
      return c
    }
  }
  private func settle(_ idxs: [Int], _ op: ROp, _ bytes: [UInt8]) {
    let t = u8Str(bytes)
    for i in idxs where res[i] == nil {
      let k = plan.preds[i]
      decide(i, textCmp(op, t, k.value, k.caseSensitive) ? .matched : .noMatch)
    }
  }
  private func scanLit() {
    guard win.count > scanned else { return }
    let prev = scanned
    scanned = win.count
    win.withUnsafeBufferPointer { wb in
      guard let wBase = wb.baseAddress else { return }
      for (idx, bytes, ci) in plan.simd where res[idx] == nil {
        let s = max(0, prev - max(0, bytes.count - 1))
        if s + bytes.count <= wb.count, simdHit(wBase + s, wb.count - s, bytes, ci) { decide(idx, .matched) }
      }
    }
  }
  private func scanSlow(_ isEOF: Bool) {
    guard !win.isEmpty else { return }
    let p = plan
    for (ri, pi) in p.regexes.enumerated() where res[pi] == nil {
      guard let pat = rx[ri].pat else {
        decide(pi, .unreadable)
        continue
      }
      let chk = rx[ri].dl != nil
      if !chk {
        let b = pat.bBudget, cap = rxLim.map { $0 < b.maxDur } ?? false
        (rx[ri].dl, rx[ri].strikes) = (b.clock() + (cap ? rxLim! : b.maxDur), !cap)
      }
      rx[ri].ran = true
      let lead = wOff != 0, trail = !isEOF, slice = u8Str(win)
      let r = pat.matchWindow((lead ? "\u{0000}" : "") + slice + (trail ? "\u{0000}" : ""),
        NSRange(location: lead ? 1 : 0, length: slice.utf16.count), lead || trail, rx[ri].dl!, rx[ri].strikes, chk)
      if let m: PredRes = r == .matched ? .matched : r == .timedOut ? .timedOut : r == .disabled ? .disabled : nil { decide(pi, m) }
    }
    if p.nonASCII.contains(where: { res[$0.idx] == nil }) {
      withU8(u8Str(win).lo) { hb in
        guard let hBase = hb.baseAddress else { return }
        for (pi, n) in p.nonASCII where res[pi] == nil && n.count <= hb.count && simdHit(hBase, hb.count, n, 0) { decide(pi, .matched) }
      }
    }
  }
  private func endEOF(_ isC: () -> Bool) {
    let p = plan
    if p.starts.contains(where: { res[$0] == nil }) { settle(p.starts, .startsWith, preBuf) }
    if p.equals.contains(where: { res[$0] == nil }) { settle(p.equals, .equals, preBuf) }
    if !p.ends.isEmpty { settle(p.ends, .endsWith, tailBuf) }
    if p.needsWin {
      if isCanc(isC) { return }
      scanLit()
      if isCanc(isC) { return }
      scanSlow(true)
    }
    for (i, pi) in p.regexes.enumerated() where res[pi] == nil {
      if rx[i].ran { rx[i].pat?.bodyDone() }
      decide(pi, .noMatch)
    }
    for i in res.indices where res[i] == nil { res[i] = .noMatch }
    left = 0
  }
  private func decide(_ i: Int, _ r: PredRes) { if res[i] == nil { (res[i], left) = (r, left - 1) } }
  private func chkEarly() -> Bool {
    guard earlyExit && !mat && !plan.isEmpty && outN > 0 && left == 0 else { return false }
    early = .evaluated(buildRep())
    return true
  }
  private func buildRep() -> PredRep {
    .init(results: dict(plan.preds.enumerated().map { ($1, res[$0] ?? .noMatch) }), readOnlyCS: ro, decodedN: outN)
  }
}
struct BodyNeedAssessment: Equatable {
  var needsBody = false, requiresPreForwardHold = false, needsMaterializedText = false, allowsEarlyDecision = false
  static let none = Self()
}
extension RuleEvaluator {
  static func assessRequestBodyNeed(_ orig: Head, snapshot snap: RSnap, facts: Facts, cache c: PCache = .shared) -> BodyNeedAssessment {
    guard case .request(let t, let hs) = orig else { return .none }
    return bodyNeed(.request, .init(target: t, requestHeaders: hs, facts: facts), snap.evaluationOrder, [:], c)
  }
  static func assessResponseBodyNeed(_ orig: Head, after req: ReqDec, snapshot snap: RSnap, facts: Facts, cache c: PCache = .shared) -> BodyNeedAssessment {
    guard case .response(let s, _, let hs) = orig else { return .none }
    let rules = snap.evaluationOrder
    guard let carry = carry(of: req, revision: snap.revision, rules: rules) else { return .none }
    var f = facts
    f.rulesModified = facts.rulesModified || req.rulesModified
    return bodyNeed(.response, .init(target: carry.target, requestHeaders: carry.requestHeaders, response: (s, hs), facts: f, requestBody: carry.requestBody), rules, carry.pending.indexBy(\.position), c)
  }
}
private func bodyNeed(_ d: RDir, _ inp: CInp, _ rules: [Rule], _ pend: [Int: RuleCarry.PendingRule], _ c: PCache) -> BodyNeedAssessment {
  let field: CFld = d == .request ? .requestBody : .responseBody, thru: EvPt = d == .request ? .request : .response
  var need = false, hold = false, mat = false, early = true, chg = false, sawRW = false, sawLater = false
  for (pos, rule) in rules.enumerated() where !rule.isConnectOnlyRule {
    let cs = rule.conditions, acts = rule.actions
    if let e = pend[pos] {
      if e.actIdxs.contains(where: { if case .rewriteBody(let x, _) = acts[$0].kind { x == d } else { false } }) { sawRW = true }
      chg = true
      continue
    }
    guard chg || mayMatchConds(cs, inp, c, thru) else { continue }
    let jp = cs.judgmentPoint, bRows = cs.rows.filter { $0.field == field }
    if !bRows.isEmpty {
      (need, mat, sawLater, hold) = (true, mat || sawRW, sawLater || isLater(d, jp), hold || needsHold(rule, d, pos, rules))
      if bRows.contains(where: { $0.op == .endsWith || $0.op == .notContains })
        || acts.contains(where: { switch $0.kind { case .rewriteBody(let x, _), .breakpoint(let x, _): x == d default: false } }) { early = false }
    }
    if atOrPre(d, jp), rwBody(rule, d) { sawRW = true }
    if !chg, acts.contains(where: { switch $0.kind { case .editHeaders, .returnFile, .returnDirectory, .mapRemote, .rewriteStatus, .comment: true default: false } }) { chg = true }
  }
  guard need else { return .none }
  if sawLater && sawRW { mat = true }
  return .init(needsBody: true, requiresPreForwardHold: hold, needsMaterializedText: mat, allowsEarlyDecision: mat ? false : early)
}
private func needsHold(_ rule: Rule, _ d: RDir, _ pos: Int, _ rules: [Rule]) -> Bool {
  let jp = rule.conditions.judgmentPoint
  guard jp != .completion else { return false }
  var writesC = false, hasF = false
  for a in rule.actions where !a.kind.isConnectOnly {
    switch a.kind {
    case .mark: hasF = hasF || a.isFinalEffective
    case .comment: (writesC, hasF) = (true, hasF || a.isFinalEffective)
    case .hide:
      if d == .request && jp < .response { return true }
      hasF = true
    default: return true
    }
  }
  let tail = rules[(pos + 1)...]
  if hasF, d == .request ? !tail.isEmpty : tail.contains(where: { !$0.isConnectOnlyRule && $0.conditions.judgmentPoint == .response && $0.actions.contains { !$0.kind.isAnnotation && !$0.kind.isConnectOnly } }) { return true }
  return writesC && tail.contains { (d == .request || (!$0.isConnectOnlyRule && $0.conditions.judgmentPoint == .response)) && $0.conditions.rows.contains { $0.field == .comment } }
}
