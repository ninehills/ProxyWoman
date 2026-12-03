import Foundation
import Observation
import os

struct ExecuteRequest: Equatable { var rules: ExecuteRuleScope, selectedIDs: [Int] = [], filteredIDs: [Int] = [] }
enum ExecuteFlowScope { case selected, filtered, all }
struct ExecuteSummary: Equatable {
  struct RuleLine: Equatable { var ruleID: UUID, flows: Int }
  var runID: UUID, rules: [RuleLine] = [], considered = 0, matchedFlows = 0, modifiedFlows = 0, hiddenFlows = 0, annotatedFlows = 0
  var skippedInProgress = 0, skippedHidden = 0, notApplicableActions = 0, vanished = 0, wasCancelled = false
}
struct ExecuteDetailBanner: Equatable {
  enum Kind { case modified, recordOnly }
  var kind: Kind, canCompare: Bool
  static func of(_ f: Flow) -> Self? {
    guard f.execute != nil else { return nil }
    let mod = f.executeOverlay.map { !$0.isEmpty } ?? false
    return .init(kind: mod ? .modified : .recordOnly, canCompare: mod)
  }
}
struct ExecuteRunBanner: Equatable {
  enum State: Equatable { case running(done: Int, total: Int), finished(runID: UUID, considered: Int, modified: Int), cancelled(runID: UUID, considered: Int, modified: Int) }
  var state: State, canUndo: Bool
  var canShowDetails: Bool { if case .running = state { false } else { true } }
  static func of(phase: ExecuteRunner.Phase, canUndo: Bool, dismissedRunID: UUID?) -> Self? {
    switch phase {
    case .idle: nil case .running(let d, let t): .init(state: .running(done: d, total: t), canUndo: false)
    case .finished(let s):
      s.runID == dismissedRunID ? nil : .init(
        state: s.wasCancelled ? .cancelled(runID: s.runID, considered: s.considered, modified: s.modifiedFlows) : .finished(runID: s.runID, considered: s.considered, modified: s.modifiedFlows),
        canUndo: canUndo)
    }
  }
  func text() -> String {
    switch state {
    case .running(let d, let t): tr("execute.runBanner.running", d, t) case .finished(_, let c, let m): tr("execute.runBanner.finished", c, m)
    case .cancelled(_, let c, let m): tr("execute.runBanner.cancelled", c, m)
    }
  }
}
enum ExecuteNotStartedReason {
  case running, noRules, noFlows
  static func of(phase: ExecuteRunner.Phase, ruleCount r: Int, flowCount f: Int) -> Self? {
    if case .running = phase { return .running }
    return r == 0 ? .noRules : f == 0 ? .noFlows : nil
  }
  func text() -> String { tr("execute.runNow." + (self == .running ? "busy" : self == .noRules ? "noRules" : "noFlows")) }
}
enum ExecuteSummaryPresentation {
  static func lines(_ s: ExecuteSummary, ruleName: (UUID) -> String?) -> [String] {
    (s.wasCancelled ? [rtr("execute.summary.cancelled")] : [])
      + s.rules.map { rtr("execute.summary.rule", RulePresentation.resolvedRuleName($0.ruleID, ruleName: ruleName), $0.flows) }
      + [(s.modifiedFlows, "modified"), (s.hiddenFlows, "hidden"), (s.annotatedFlows, "annotated"), (s.skippedInProgress, "skippedInProgress"), (s.notApplicableActions, "notApplicable"), (s.vanished, "vanished")]
        .compactMap { $0.0 > 0 ? rtr("execute.summary.\($0.1)", $0.0) : nil }
  }
  static func resultLines(of f: Flow, ruleName: (UUID) -> String?, cardIndex: OutcomeCardIndex? = nil) -> [RuleResultLine] {
    f.execute.map { RulePresentation.resultLines($0.matches, ruleName: ruleName, cardIndex: cardIndex) } ?? []
  }
}
struct ExecuteDiffReport: Equatable {
  struct Line: Equatable { var text: String }
  var request: [Line] = [], response: [Line] = []
  var isEmpty: Bool { request.isEmpty && response.isEmpty }
}
enum ExecuteDiff {
  static func compare(_ f: Flow) -> ExecuteDiffReport {
    guard let ov = f.executeOverlay, !ov.isEmpty, let orig = FlowOriginals.of(f) else { return .init() }
    let lead: [ExecuteDiffReport.Line] = ov.responseIsLocal && orig.response != nil ? [.init(text: tr("executeDiff.response.replaced"))] : []
    return .init(request: ov.request.map { lines(orig.request, $0) } ?? [], response: ov.response.map { lead + lines(orig.response, $0) } ?? [])
  }
  static func lines(_ before: FlowOriginals.Message?, _ after: HTTPMessageSnapshot) -> [ExecuteDiffReport.Line] {
    var out: [String] = []
    if let w = before?.target, let n = after.target, w.url != n.url || w.method != n.method { out.append(tr("executeDiff.target", w.url, n.url)) }
    if let w = before?.status, let n = after.status, w != n { out.append(tr("executeDiff.status", w, n)) }
    out += headerLines(before?.headers ?? [], after.headers)
    let (wb, nSz) = (before?.body ?? .init(), after.body?.count ?? 0), wSz = wb.size
    let same = after.body.map { s in wb.slice.map { $0 == s } ?? wb.legacy.map { s.offset == 0 && s.ref == $0 } ?? false } ?? false
    if wSz != nSz || (wSz != 0 && !same && (after.body.flatMap { s in (try? wb.load(maxBytes: 1 << 20)).flatMap { o in (try? s.load(maxBytes: 1 << 20).data).map { o != $0 } } } ?? false)) {
      out.append(tr("executeDiff.body.changed", wSz, nSz))
    }
    return out.map(ExecuteDiffReport.Line.init)
  }
  static func grouped(_ hs: [HdrField]) -> ([String], [String: (String, [String])]) {
    var ord: [String] = [], map: [String: (String, [String])] = [:]
    for h in hs {
      let k = h.name.low
      if map[k] == nil {
        ord.append(k)
        map[k] = (h.name, [h.value])
      } else { map[k]?.1.append(h.value) }
    }
    return (ord, map)
  }
  static func headerLines(_ before: [HdrField], _ after: [HdrField]) -> [String] {
    let (was, now) = (grouped(before), grouped(after)), short: ([String]) -> String = { String($0.joined(separator: ", ").prefix(200)) }
    var (rem, chg, add): ([String], [String], [String]) = ([], [], [])
    for k in was.0 {
      guard let old = was.1[k] else { continue }
      guard let new = now.1[k] else {
        rem.append(tr("executeDiff.header.removed", old.0, short(old.1)))
        continue
      }
      if old.1 != new.1 { chg.append(tr("executeDiff.header.changed", new.0, short(old.1), short(new.1))) }
    }
    for k in now.0 where was.1[k] == nil { if let new = now.1[k] { add.append(tr("executeDiff.header.added", new.0, short(new.1))) } }
    return rem + chg + add
  }
}
@MainActor @Observable final class ExecuteRunner {
  enum Phase: Equatable { case idle, running(done: Int, total: Int), finished(ExecuteSummary) }
  struct IO {
    let store: FlowStore, snapshot: @Sendable () -> RuleSnapshot, env: @Sendable () -> ExecuteEnvironment, batchSize: Int, afterFlow: (@Sendable (Int) async -> Void)?
    var prep: RuleSnapshot? = nil, frozen: Frozen? = nil, flag = OSAllocatedUnfairLock(initialState: false), worker: Task<Tally, Never>? = nil
  }
  private(set) var phase: Phase = .idle
  private(set) var request: ExecuteRequest?
  var flowScope: ExecuteFlowScope = .selected
  private(set) var lastRun: (runID: UUID, flowIDs: [Int])?
  @ObservationIgnored var beforeWrite: (@Sendable (Int) async -> Void)?
  @ObservationIgnored var io: IO
  init(store: FlowStore, snapshot: @escaping @Sendable () -> RuleSnapshot, environment: @escaping @Sendable () -> ExecuteEnvironment, batchSize: Int = 64, afterFlow: (@Sendable (Int) async -> Void)? = nil) {
    io = .init(store: store, snapshot: snapshot, env: environment, batchSize: max(1, batchSize), afterFlow: afterFlow)
  }
  func prepare(_ r: ExecuteRequest) {
    guard !isRunning else { return }
    (request, io.prep, flowScope, phase) = (r, io.snapshot(), r.selectedIDs.isEmpty ? .filtered : .selected, .idle)
  }
  var ruleCount: Int { request.flatMap { r in io.prep.map { ExecuteRuleSet.ruleCount(in: $0, scope: r.rules) } } ?? 0 }
  func flowCount(for s: ExecuteFlowScope) -> Int {
    guard let r = request else { return 0 }
    return s == .selected ? r.selectedIDs.count : s == .filtered ? r.filteredIDs.count : io.store.visibleFlowCount
  }
  var canStart: Bool { ruleCount > 0 && flowCount(for: flowScope) > 0 && !isRunning }
  var isRunning: Bool { if case .running = phase { true } else { false } }
  @discardableResult func start() -> Task<Void, Never>? { freeze() ? Task { @MainActor [self] in await run() } : nil }
  @discardableResult func runNow(_ r: ExecuteRequest, scope: ExecuteFlowScope) -> Task<Void, Never>? {
    guard !isRunning else { return nil }
    let prev = phase
    prepare(r)
    flowScope = scope
    if canStart { return start() }
    phase = prev
    return nil
  }
  func run() async {
    if io.frozen == nil, !freeze() { return }
    guard let f = io.frozen else { return }
    io.frozen = nil
    let (st, bs, af, bw, tot) = (io.store, io.batchSize, io.afterFlow, beforeWrite, f.ids.count)
    let rep: @Sendable @MainActor (Int) -> Void = { [weak self] d in if case .running = self?.phase { self?.phase = .running(done: d, total: tot) } }
    let w = Task.detached(priority: .userInitiated) { await Self.exec(f, st, bs, af, bw, rep) }
    io.worker = w
    let tally = await withTaskCancellationHandler { await w.value } onCancel: { w.cancel() }
    io.worker = nil
    var s = tally.sum
    s.rules = f.snap.evaluationOrder.map { .init(ruleID: $0.id, flows: tally.lines[$0.id] ?? 0) }
    let owned = tally.written.filter { st.flow($0)?.execute?.runID == f.runID }
    (lastRun, phase) = (owned.isEmpty ? nil : (f.runID, owned), .finished(s))
  }
  func cancel() {
    guard isRunning else { return }
    io.flag.withLock { $0 = true }
    io.worker?.cancel()
  }
  func freeze() -> Bool {
    guard let r = request, !isRunning else { return false }
    let rules = ExecuteRuleSet.snapshot(from: io.snapshot(), scope: r.rules)
    let ids = flowScope == .selected ? r.selectedIDs : flowScope == .filtered ? r.filteredIDs : io.store.visibleFlowIDs()
    guard !rules.evaluationOrder.isEmpty, !ids.isEmpty else { return false }
    io.flag = OSAllocatedUnfairLock(initialState: false)
    io.frozen = .init(runID: UUID(), snap: rules, env: io.env(), ids: ids, flag: io.flag)
    phase = .running(done: 0, total: ids.count)
    return true
  }
  var canUndoLastRun: Bool { lastRun.map { lr in !isRunning && lr.flowIDs.contains { io.store.flow($0)?.execute?.runID == lr.runID } } ?? false }
  @discardableResult func undoLastRun() -> Int {
    guard let lr = lastRun, !isRunning else { return 0 }
    var n = 0
    for id in lr.flowIDs {
      var ch = false
      io.store.update(id) { ch = ExecuteWriter.undo(&$0, onlyRun: lr.runID) }
      if ch { n += 1 }
    }
    lastRun = nil
    return n
  }
  @discardableResult func undoFlow(_ id: Int) -> Bool {
    guard !isRunning else { return false }
    var ch = false
    io.store.update(id) { ch = ExecuteWriter.undo(&$0) }
    if ch, let lr = lastRun {
      let rest = lr.flowIDs.filter { $0 != id }
      lastRun = rest.isEmpty ? nil : (lr.runID, rest)
    }
    return ch
  }
  struct Frozen { var runID: UUID, snap: RuleSnapshot, env: ExecuteEnvironment, ids: [Int], flag: OSAllocatedUnfairLock<Bool> }
  struct Tally { var sum: ExecuteSummary, lines: [UUID: Int] = [:], written: [Int] = [] }
  nonisolated static func exec(_ r: Frozen, _ st: FlowStore, _ bs: Int, _ af: (@Sendable (Int) async -> Void)?, _ bw: (@Sendable (Int) async -> Void)?, _ prog: @escaping @Sendable @MainActor (Int) -> Void) async -> Tally {
    var t = Tally(sum: .init(runID: r.runID)), done = 0
    ExecuteEngine.prepare(r.snap, cache: r.env.cache)
    for id in r.ids {
      if r.flag.withLock({ $0 }) || Task.isCancelled {
        t.sum.wasCancelled = true
        break
      }
      guard await proc(id, r, st, bw, &t) else { break }
      done += 1
      if done % bs == 0 || done == r.ids.count { await prog(done) }
      await af?(id)
    }
    return t
  }
  nonisolated static func proc(_ id: Int, _ r: Frozen, _ st: FlowStore, _ bw: (@Sendable (Int) async -> Void)?, _ t: inout Tally) async -> Bool {
    guard let f = st.flow(id) else { return (t.sum.vanished += 1, true).1 }
    let res: ExecuteFlowResult
    do { res = try await ExecuteEngine.run(f, snapshot: r.snap, environment: r.env) } catch { return (t.sum.wasCancelled = true, false).1 }
    t.sum.considered += 1
    if case .inProgress = res.skipped { return (t.sum.skippedInProgress += 1, true).1 }
    if case .hidden = res.skipped { return (t.sum.skippedHidden += 1, true).1 }
    await bw?(id)
    var rec: ExecuteRecord?
    let updated = st.update(id) {
      ExecuteWriter.apply(res, runID: r.runID, to: &$0)
      rec = $0.execute
    }
    guard updated else { return (t.sum.vanished += 1, true).1 }
    if let ids = res.matches?.ruleIDs, !ids.isEmpty {
      t.sum.matchedFlows += 1
      for rid in Set(ids) { t.lines[rid, default: 0] += 1 }
    }
    t.sum.notApplicableActions += res.notApplicableActions
    if res.overlay != nil { t.sum.modifiedFlows += 1 }
    if let rec, rec.runID == r.runID {
      t.written.append(id)
      if rec.written.isHidden && !rec.baseline.isHidden { t.sum.hiddenFlows += 1 }
      if rec.written.ruleMark != rec.baseline.ruleMark || rec.written.comment != rec.baseline.comment { t.sum.annotatedFlows += 1 }
    }
    return true
  }
}
