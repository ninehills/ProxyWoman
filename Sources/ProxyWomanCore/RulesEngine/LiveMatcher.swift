import Foundation

public struct LiveMatchReport: Sendable, Equatable {
  var matchedIDs: [Int] = [], scanned = 0, skippedInProgress = 0, skippedLargeBodies = 0
  var skipped: Int { skippedInProgress + skippedLargeBodies }
}
enum LiveMatcher {
  static let cStride = 64
  static func evaluate(
    _ cond: RCG, over flows: [Flow], facts tz: TimeZone = .current, limits lim: Lim = Lim(),
    cache c: PCache = PCache(), openWebSocketFlowIDs ws: Set<Int> = [], isCancelled isC: @Sendable () -> Bool = { false }
  ) -> LiveMatchReport {
    slice(cond, flows[...], .init(group: cond, field: .requestBody), .init(group: cond, field: .responseBody), tz, lim, c, ws, isC)
  }
  static func evaluateConcurrent(
    _ cond: RCG, over flows: [Flow], facts tz: TimeZone = .current, limits lim: Lim = Lim(),
    cache c: PCache = PCache(), openWebSocketFlowIDs ws: Set<Int> = [],
    maxConcurrency: Int = min(4, max(1, ProcessInfo.processInfo.activeProcessorCount))
  ) async -> LiveMatchReport {
    guard !flows.isEmpty else { return LiveMatchReport() }
    let rPlan = BPlan(group: cond, field: .requestBody), sPlan = BPlan(group: cond, field: .responseBody), workers = max(1, min(maxConcurrency, flows.count))
    if workers == 1 || flows.count <= cStride { return slice(cond, flows[...], rPlan, sPlan, tz, lim, c, ws) { Task.isCancelled } }
    let chunks = min(flows.count, max(workers, workers * 4)), sz = max(cStride, (flows.count + chunks - 1) / chunks)
    let ranges = stride(from: 0, to: flows.count, by: sz).map { $0..<min(flows.count, $0 + sz) }
    var parts = [LiveMatchReport?](repeating: nil, count: ranges.count)
    await withTaskGroup(of: (Int, LiveMatchReport).self) { g in
      var nxt = 0
      func launch() {
        guard nxt < ranges.count else { return }
        let idx = nxt, r = ranges[idx]
        nxt += 1
        g.addTask { (idx, slice(cond, flows[r], rPlan, sPlan, tz, lim, c, ws) { Task.isCancelled }) }
      }
      for _ in 0..<min(workers, ranges.count) { launch() }
      while let (idx, sub) = await g.next() {
        parts[idx] = sub
        if !Task.isCancelled { launch() }
      }
    }
    return parts.compactMap { $0 }.reduce(LiveMatchReport()) {
      .init(matchedIDs: $0.matchedIDs + $1.matchedIDs, scanned: $0.scanned + $1.scanned,
        skippedInProgress: $0.skippedInProgress + $1.skippedInProgress, skippedLargeBodies: $0.skippedLargeBodies + $1.skippedLargeBodies)
    }
  }
}
private func slice(
  _ cond: RCG, _ flows: ArraySlice<Flow>, _ rPlan: BPlan, _ sPlan: BPlan,
  _ tz: TimeZone, _ lim: Lim, _ c: PCache, _ ws: Set<Int>, _ isC: @Sendable () -> Bool
) -> LiveMatchReport {
  var rep = LiveMatchReport(), idx = 0
  let needR = !rPlan.isEmpty || cond.rows.contains { $0.field == .requestBody }, needS = !sPlan.isEmpty || cond.rows.contains { $0.field == .responseBody }
  for flow in flows {
    if idx > 0, idx % LiveMatcher.cStride == 0, isC() { break }
    (idx, rep.scanned) = (idx + 1, rep.scanned + 1)
    if flow.state == .tunnel { continue }
    var orig = FlowOriginals.inFlight(flow, timeZone: tz)
    if ws.contains(flow.id) { orig.isFinished = false }
    let req = orig.request
    guard let tgt = req.target else {
      rep.skippedInProgress += 1
      continue
    }
    let rHead = orig.response.flatMap { r in r.status.map { ($0, r.headers) } }, comp = orig.isFinished ? orig.completion : nil
    if needR || needS, !mayMatchConds(cond, .init(target: tgt, requestHeaders: req.headers, response: rHead, facts: orig.facts, completion: comp), c, .completion) { continue }
    var reqB = BPeek.notCollected, resB = BPeek.notCollected
    if needR {
      reqB = req.body.eval(req.headers, rPlan, true, lim, c, mat: false, early: true, isC)
      if isC() { break }
    }
    if needS, let resp = orig.response {
      resB = resp.body.eval(resp.headers, sPlan, true, lim, c, mat: false, early: true, isC)
      if isC() { break }
    }
    if [reqB, resB].contains(where: { if case .skipped(let u) = $0 { [.bodySkippedOnDisk, .bodyTooLarge, .bodySkippedUnavailable].contains(u) || (u == .bodySkippedStreaming && orig.isFinished) } else { false } }) { rep.skippedLargeBodies += 1 }
    let inp = CInp(target: tgt, requestHeaders: req.headers, response: rHead, facts: orig.facts, completion: comp, requestBody: reqB, responseBody: resB)
    if evalConds(cond, inp, RxAl(), c, lim).result == .matched { rep.matchedIDs.append(flow.id) }
  }
  return rep
}
