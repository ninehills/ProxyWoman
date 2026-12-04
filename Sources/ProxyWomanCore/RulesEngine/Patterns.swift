import Foundation
import os

private let maxPatB = 1024, maxInB = 8192
private func pOk(_ c: Bool, _ e: PatErr) throws { if !c { throw e } }
public enum PatternSyntax: String, Sendable, Hashable, Codable, CaseIterable { case literal, wildcard, regex }
enum PatErr: Error, Equatable { case empty, tooLong, invalidEscape, invalidRegex, regexTooComplex }
public enum HostPattern {
  private static let hostChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-_")
  static func matches(_ pattern: String, host: String) -> Bool {
    let p = normalize(pattern)
    if p.isEmpty { return false }
    if p == "*" { return true }
    let h = normalize(host)
    return p.hasPrefix("*.") ? (h.count > p.count - 1 && h.hasSuffix(p.dropFirst())) : h == p
  }
  static func normalizedUserPattern(_ input: String) -> String? {
    let tr = input.trimAll
    if tr == "*" { return "*" }
    let p = normalize(tr)
    if p.contains(":") {
      var addr = in6_addr()
      return inet_pton(AF_INET6, p, &addr) == 1 ? p : nil
    }
    let name = p.hasPrefix("*.") ? p.dropFirst(2) : Substring(p)
    return name.splits(".").allSatisfy { !$0.isEmpty && $0.unicodeScalars.allSatisfy(hostChars.contains) } ? p : nil
  }
  static func normalize(_ host: String) -> String {
    var h = host.trimAll.lo.unbracket
    if h.hasSuffix(".") { h.removeLast() }
    return h
  }
}
struct Wildcard: Equatable {
  static let maxScalars = 8192
  private enum Tok: Equatable { case sc(UInt32), any, star }
  private let toks: [Tok]
  init(_ pat: String) throws {
    try pOk(!pat.isEmpty, .empty)
    try pOk(pat.u8n <= maxPatB, .tooLong)
    var ts: [Tok] = [], it = pat.unicodeScalars.makeIterator()
    while let s = it.next() {
      switch s {
      case "*": if ts.last != .star { ts.append(.star) }
      case "?": ts.append(.any)
      case "\\":
        guard let esc = it.next(), esc == "*" || esc == "?" || esc == "\\" else { throw PatErr.invalidEscape }
        ts.append(.sc(esc.value))
      default: ts.append(.sc(s.value))
      }
    }
    toks = ts
  }
  func matches(_ text: String) -> Bool { matchSteps(text).matched }
  func matchSteps(_ text: String) -> (matched: Bool, steps: Int) {
    let inp = Array(text.unicodeScalars.lazy.prefix(Self.maxScalars + 1).map(\.value)), n = inp.count, m = toks.count
    guard n <= Self.maxScalars else { return (false, 0) }
    var steps = 0, t = 0, p = 0, sTok = -1, sInp = 0
    while t < n {
      steps += 1
      if p < m, toks[p] == .star { (sTok, sInp, p) = (p, t, p + 1) }
      else if p < m, toks[p] == .any || toks[p] == .sc(inp[t]) { (t, p) = (t + 1, p + 1) }
      else if sTok >= 0 { (sInp, t, p) = (sInp + 1, sInp + 1, sTok + 1) }
      else { return (false, steps) }
    }
    while p < m, toks[p] == .star { (steps, p) = (steps + 1, p + 1) }
    return (p == m, steps)
  }
}
struct RxBudget {
  var maxDur: Duration
  var lim: Int { didSet { lim = max(1, lim) } }
  var clock: @Sendable () -> Duration
  static let standard = Self()
  private static let origin = ContinuousClock.now
  static let monotonicNow: @Sendable () -> Duration = { origin.duration(to: ContinuousClock.now) }
  init(maxDur: Duration = .milliseconds(2), lim: Int = 3, clock: @escaping @Sendable () -> Duration = Self.monotonicNow) {
    (self.maxDur, self.lim, self.clock) = (maxDur, max(1, lim), clock)
  }
}
final class RegexAllowance: Sendable {
  private let total: Duration, clock: @Sendable () -> Duration, used = RLock(Duration.zero)
  init(total: Duration = .milliseconds(8), clock: @escaping @Sendable () -> Duration = RxBudget.monotonicNow) { (self.total, self.clock) = (total, clock) }
  var remaining: Duration { used.withLock { max(total - $0, .zero) } }
  func now() -> Duration { clock() }
  func consume(_ dt: Duration) { if dt > .zero { used.withLock { $0 += dt } } }
}
enum RegexMatchResult: Equatable { case matched, noMatch, timedOut, tooLong, disabled }
final class Breaker: Sendable {
  private let st = RLock((strikes: 0, tripped: false)), onTrip: (@Sendable () -> Void)?
  init(onTrip: (@Sendable () -> Void)? = nil) { self.onTrip = onTrip }
  var count: Int { st.withLock(\.strikes) }
  func isOpen(_ lim: Int) -> Bool { st.withLock { $0.strikes >= lim } }
  func timeout(_ lim: Int) {
    if st.withLock({ s -> Bool in
      s.strikes += 1
      if s.strikes >= lim { s.tripped = true }
      return s.strikes == lim
    }) { onTrip?() }
  }
  func done() { st.withLock { if !$0.tripped && $0.strikes != 0 { $0.strikes = 0 } } }
  func reset() { st.withLock { $0 = (0, false) } }
}
enum RegexComplexity {
  static func isRisky(_ pattern: String) -> Bool {
    let cs = Array(pattern.unicodeScalars), n = cs.count
    var gs: [Bool] = [], i = 0
    func unb(_ idx: Int) -> Int? {
      guard idx < n else { return nil }
      if cs[idx] == "+" || cs[idx] == "*" { return 1 }
      guard cs[idx] == "{" else { return nil }
      var j = idx + 1, d = 0
      while j < n, ("0"..."9").contains(cs[j]) { (j, d) = (j + 1, d + 1) }
      guard d > 0, j < n, cs[j] == "," else { return nil }
      j += 1
      while j < n, ("0"..."9").contains(cs[j]) { j += 1 }
      return (j < n && cs[j] == "}" && cs[j - 1] == ",") ? j - idx + 1 : nil
    }
    while i < n {
      switch cs[i] {
      case "\\": i += 2
      case "[":
        i += 1
        if i < n, cs[i] == "^" { i += 1 }
        if i < n, cs[i] == "]" { i += 1 }
        while i < n, cs[i] != "]" { i += cs[i] == "\\" ? 2 : 1 }
        i += 1
      case "(":
        gs.append(false)
        i += 1
      case ")":
        if let inner = gs.popLast() {
          let q = unb(i + 1) != nil
          if q && inner { return true }
          if (inner || q), !gs.isEmpty { gs[gs.count - 1] = true }
        }
        i += 1
      default:
        if let len = unb(i) {
          if !gs.isEmpty { gs[gs.count - 1] = true }
          i += len
        } else { i += 1 }
      }
    }
    return false
  }
}
final class RegexPattern: Sendable {
  static let maxOutputBytes = 65_536
  enum Mode: Hashable { case whole, find, literal }
  struct TMatch: Equatable { var location: Int, length: Int, replacement: String }
  enum FindRes: Equatable { case matched([TMatch]), noMatch, timedOut, disabled, tooLong }
  enum RepRes: Equatable { case replaced(String), noMatch, timedOut, tooLong, disabled }
  private let expr: NSRegularExpression, mode: Mode, budget: RxBudget, brk: Breaker
  init(_ pat: String, mode: Mode = .whole, caseInsensitive: Bool, budget: RxBudget = .standard, breaker: Breaker = Breaker()) throws {
    try pOk(!pat.isEmpty, .empty)
    try pOk(pat.u8n <= maxPatB, .tooLong)
    try pOk(mode == .literal || !RegexComplexity.isRisky(pat), .regexTooComplex)
    let opts: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
    let raw = mode == .literal ? NSRegularExpression.escapedPattern(for: pat) : pat
    guard let bare = try? NSRegularExpression(pattern: raw, options: opts) else { throw PatErr.invalidRegex }
    if mode == .whole {
      guard let anch = try? NSRegularExpression(pattern: "\\A(?:" + raw + ")\\z", options: opts) else { throw PatErr.invalidRegex }
      expr = anch
    } else { expr = bare }
    (self.mode, self.budget, brk) = (mode, budget, breaker)
  }
  var isDisabled: Bool { brk.isOpen(budget.lim) }
  var bBudget: RxBudget { budget }
  func resetBrk() { brk.reset() }
  func bodyDone() { brk.done() }
  func matches(_ t: String) -> RxRes { run(t, budget.maxDur, false) }
  func matchesBody(_ t: String, _ maxInB: Int, _ maxDur: Duration? = nil) -> RxRes {
    let cap = maxDur.map { $0 < budget.maxDur } ?? false
    return run(t, cap ? maxDur! : budget.maxDur, cap, maxInB)
  }
  func matches(_ t: String, _ al: RxAl) -> RxRes { withAl(t, al, .tooLong, .disabled, .timedOut) { run(t, $0, $1) } }
  func matchWindow(_ t: String, _ range: NSRange, _ noAnc: Bool, _ dl: Duration, _ strikes: Bool, _ preChk: Bool) -> RxRes {
    guard !isDisabled else { return .disabled }
    if preChk, budget.clock() > dl { return timed(strikes) }
    let (hit, to) = probe(t, noAnc ? [.reportProgress, .withoutAnchoringBounds] : [.reportProgress], range, dl)
    if hit {
      brk.done()
      return .matched
    }
    return to ? timed(strikes) : .noMatch
  }
  func replace(_ t: String, _ tpl: String, _ al: RxAl, _ cap: Int = 65_536) -> RepRes {
    guard mode == .find else { return .noMatch }
    return withAl(t, al, .tooLong, .disabled, .timedOut) { lim, bounded in
      let r = collect(t, tpl, false, cap, budget.clock() + lim, false)
      if r.to {
        if !bounded { brk.timeout(budget.lim) }
        return .timedOut
      }
      brk.done()
      if r.big { return .tooLong }
      guard !r.ms.isEmpty else { return .noMatch }
      let rep = applyMatches(r.ms, t)
      return rep.u8n > cap ? .tooLong : .replaced(rep)
    }
  }
  func bodyMatches(_ t: String, _ rep: String, _ scope: BodyReplaceScope, _ cap: Int = .max, _ strikes: Bool = true) -> FindRes {
    guard !isDisabled else { return .disabled }
    guard !Task.isCancelled else { return .noMatch }
    let r = collect(t, rep, scope == .first, cap, budget.clock() + budget.maxDur, true)
    if r.canc { return .noMatch }
    if r.to {
      if strikes { brk.timeout(budget.lim) }
      return .timedOut
    }
    if strikes { brk.done() }
    return r.big ? .tooLong : r.ms.isEmpty ? .noMatch : .matched(r.ms)
  }
  func bodyReplace(_ t: String, _ rep: String, _ scope: BodyReplaceScope, _ cap: Int = .max, _ strikes: Bool = true) -> RepRes {
    switch bodyMatches(t, rep, scope, cap, strikes) {
    case .noMatch: .noMatch
    case .timedOut: .timedOut
    case .disabled: .disabled
    case .tooLong: .tooLong
    case .matched(let ms): .replaced(applyMatches(ms, t))
    }
  }
  private func timed(_ strikes: Bool) -> RxRes {
    if strikes { brk.timeout(budget.lim) }
    return .timedOut
  }
  private func withAl<T>(_ t: String, _ al: RxAl, _ big: T, _ dis: T, _ to: T, _ body: (Duration, Bool) -> T) -> T {
    guard t.u8n <= maxInB else { return big }
    guard !isDisabled else { return dis }
    let rem = al.remaining
    guard rem > .zero else { return to }
    let lim = rem < budget.maxDur, st = al.now(), r = body(lim ? rem : budget.maxDur, lim)
    al.consume(al.now() - st)
    return r
  }
  private func run(_ t: String, _ limit: Duration, _ alBound: Bool, _ inCap: Int = 8192) -> RxRes {
    guard t.u8n <= inCap else { return .tooLong }
    guard !isDisabled else { return .disabled }
    let (hit, to) = probe(t, mode == .whole ? [.reportProgress, .anchored] : [.reportProgress], NSRange(t.startIndex..., in: t), budget.clock() + limit)
    if hit || !to {
      brk.done()
      return hit ? .matched : .noMatch
    }
    return timed(!alBound)
  }
  private func probe(_ t: String, _ opts: NSRegularExpression.MatchingOptions, _ range: NSRange, _ dl: Duration) -> (Bool, Bool) {
    var hit = false, to = false
    let clk = budget.clock
    expr.enumerateMatches(in: t, options: opts, range: range) { res, fl, stop in
      if res != nil { (hit, stop.pointee) = (true, true) }
      else if fl.contains(.progress), !to, clk() > dl { (to, stop.pointee) = (true, true) }
    }
    return (hit, to)
  }
  private func collect(_ text: String, _ tpl: String, _ first: Bool, _ maxOut: Int, _ dl: Duration, _ chkCanc: Bool) -> (ms: [TMatch], to: Bool, canc: Bool, big: Bool) {
    let len = text.utf16.count, exp = mode != .literal, clk = budget.clock
    var found: [TMatch] = [], outN = 0, cur = 0, n = 0, to = false, canc = false, big = false
    expr.enumerateMatches(in: text, options: [.reportProgress], range: NSRange(location: 0, length: len)) { res, fl, stop in
      if let res {
        let r = res.range, out = exp ? expr.replacementString(for: res, in: text, offset: 0, template: tpl) : tpl
        outN += (r.location - cur) + out.utf16.count
        found.append(.init(location: r.location, length: r.length, replacement: out))
        (cur, n) = (r.location + r.length, n + 1)
        if outN > maxOut { (big, stop.pointee) = (true, true) }
        else if first { stop.pointee = true }
        else if chkCanc, Task.isCancelled { (canc, stop.pointee) = (true, true) }
        else if n.isMultiple(of: 256), clk() > dl { (to, stop.pointee) = (true, true) }
      } else if fl.contains(.progress) {
        if chkCanc, Task.isCancelled { (canc, stop.pointee) = (true, true) }
        else if clk() > dl { (to, stop.pointee) = (true, true) }
      }
    }
    return (found, to, canc, big || (!to && !canc && outN + (len - cur) > maxOut))
  }
  private func applyMatches(_ ms: [TMatch], _ text: String) -> String {
    let src = Array(text.utf16)
    var out: [UInt16] = [], cur = 0
    for m in ms {
      out += src[cur..<m.location]
      out += m.replacement.utf16
      cur = m.location + m.length
    }
    return String(decoding: out + src[cur...], as: UTF16.self)
  }
}
private let patLog = Logger(subsystem: "ProxyWoman", category: "RulesEngine")
public final class PatternCache: Sendable {
  public static let shared = PatternCache()
  private struct Key: Hashable { let s: String, tag: UInt8 }
  private struct Table<K: Hashable & Sendable, V: Sendable> {
    private var es: [K: (v: V, t: UInt64)] = [:], clk: UInt64 = 0
    var count: Int { es.count }
    func peek(_ k: K) -> V? { es[k]?.v }
    mutating func get(_ k: K) -> V? {
      guard var e = es[k] else { return nil }
      (clk, e.t) = (clk + 1, clk + 1)
      es[k] = e
      return e.v
    }
    mutating func put(_ v: V, _ k: K, _ cap: Int, _ exp: (V) -> Bool = { _ in true }) -> V {
      if let ex = get(k) { return ex }
      if es.count >= cap, let vKey = (es.filter { exp($0.value.v) }.min { $0.value.t < $1.value.t } ?? es.min { $0.value.t < $1.value.t })?.key { es[vKey] = nil }
      clk += 1
      es[k] = (v, clk)
      return v
    }
  }
  private struct S {
    var wc = Table<String, Wildcard>(), rx = Table<Key, RxPat>(), brk = Table<Key, Breaker>()
    var bd = Table<Key, RxPat>(), bBrk = Table<Key, Breaker>()
  }
  private let cap: Int, brkCap: Int, budget: RxBudget
  let bBudget: RxBudget
  private let st = RLock(S()), obs = RLock<[@Sendable () -> Void]>([])
  init(budget: RxBudget = .standard, bBudget: RxBudget = RxBudget(maxDur: .seconds(5)), capacity: Int = 256, breakerCapacity: Int? = nil) {
    (self.budget, self.bBudget, cap, brkCap) = (budget, bBudget, max(1, capacity), max(1, breakerCapacity ?? max(1024, capacity * 4)))
  }
  private func key(_ s: String, _ hi: Bool, _ lo: Bool) -> Key { .init(s: s, tag: (hi ? 2 : 0) | (lo ? 1 : 0)) }
  private func cached<K: Hashable & Sendable, V: Sendable>(_ kp: WritableKeyPath<S, Table<K, V>> & Sendable, _ k: K, _ build: () throws -> V) rethrows -> V {
    if let hit = st.withLock({ $0[keyPath: kp].get(k) }) { return hit }
    let v = try build()
    return st.withLock { $0[keyPath: kp].put(v, k, cap) }
  }
  private func brk(_ kp: WritableKeyPath<S, Table<Key, Breaker>> & Sendable, _ k: Key) -> Breaker {
    st.withLock { $0[keyPath: kp].put(Breaker { [weak self] in self?.patternDisabled(k.s) }, k, brkCap, { $0.count == 0 }) }
  }
  func wildcard(_ p: String) throws -> Wildcard { try cached(\.wc, p) { try Wildcard(p) } }
  func regex(_ p: String, _ mode: RxPat.Mode = .whole, _ ci: Bool) throws -> RxPat {
    let k = key(p, mode != .whole, ci)
    return try cached(\.rx, k) { try RxPat(p, mode: mode, caseInsensitive: ci, budget: budget, breaker: brk(\.brk, k)) }
  }
  func prepRegex(_ p: String, _ mode: RxPat.Mode = .whole, _ ci: Bool) throws {
    _ = try regex(p, mode, ci)
    resetBrk(p, mode, ci)
  }
  func resetBrk(_ p: String, _ mode: RxPat.Mode = .whole, _ ci: Bool) { st.withLock { $0.brk.peek(key(p, mode != .whole, ci)) }?.reset() }
  func rxDisabled(_ p: String, _ mode: RxPat.Mode = .whole, _ ci: Bool) -> Bool { st.withLock { $0.brk.peek(key(p, mode != .whole, ci)) }?.isOpen(budget.lim) ?? false }
  func bodyPat(_ a: BAct) throws -> RxPat { try body(a.find, a.effSyntax == .regex, a.caseSensitive) }
  func bodyRegex(_ p: String, _ ci: Bool) throws -> RxPat { try body(p, true, !ci) }
  private func body(_ p: String, _ isRx: Bool, _ cs: Bool) throws -> RxPat {
    let k = key(p, isRx, cs)
    return try cached(\.bd, k) { try RxPat(p, mode: isRx ? .find : .literal, caseInsensitive: !cs, budget: bBudget, breaker: brk(\.bBrk, k)) }
  }
  func prepBody(_ a: BAct) throws {
    _ = try bodyPat(a)
    st.withLock { $0.bBrk.peek(key(a.find, a.effSyntax == .regex, a.caseSensitive)) }?.reset()
  }
  func addDisableObserver(_ h: @escaping @Sendable () -> Void) { obs.withLock { $0.append(h) } }
  var count: Int { st.withLock { $0.wc.count + $0.rx.count } }
  private func patternDisabled(_ p: String) {
    patLog.notice("regular expression switched off after consecutive timeouts: \(p, privacy: .private(mask: .hash))")
    for h in obs.withLock({ $0 }) { h() }
  }
}
