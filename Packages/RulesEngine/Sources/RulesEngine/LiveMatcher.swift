import FlowStore
import Foundation

public struct LiveMatchReport: Sendable, Equatable {
    public var matchedIDs: [Int]
    public var scanned: Int
    public var skippedInProgress: Int
    public var skippedLargeBodies: Int
    public var skipped: Int { skippedInProgress + skippedLargeBodies }

    public init(matchedIDs: [Int] = [], scanned: Int = 0, skippedInProgress: Int = 0, skippedLargeBodies: Int = 0) {
        (self.matchedIDs, self.scanned, self.skippedInProgress, self.skippedLargeBodies) = (matchedIDs, scanned, skippedInProgress, skippedLargeBodies)
    }
}

public enum LiveMatcher {
    static let cancellationStride = 64

    public static func evaluate(
        _ conditions: ConditionGroup, over flows: [Flow], facts timeZone: TimeZone = .current,
        limits: RulesLimits = RulesLimits(), cache: PatternCache = PatternCache(),
        openWebSocketFlowIDs: Set<Int> = [], isCancelled: @Sendable () -> Bool = { false }
    ) -> LiveMatchReport {
        evaluateSlice(
            conditions, over: flows[...], requestPlan: BodyMatchPlan(group: conditions, field: .requestBody),
            responsePlan: BodyMatchPlan(group: conditions, field: .responseBody), timeZone: timeZone,
            limits: limits, cache: cache, openWebSocketFlowIDs: openWebSocketFlowIDs, isCancelled: isCancelled)
    }

    public static func evaluateConcurrent(
        _ conditions: ConditionGroup, over flows: [Flow], facts timeZone: TimeZone = .current,
        limits: RulesLimits = RulesLimits(), cache: PatternCache = PatternCache(),
        openWebSocketFlowIDs: Set<Int> = [], maxConcurrency: Int = min(4, max(1, ProcessInfo.processInfo.activeProcessorCount))
    ) async -> LiveMatchReport {
        guard !flows.isEmpty else { return LiveMatchReport() }
        let reqPlan = BodyMatchPlan(group: conditions, field: .requestBody), respPlan = BodyMatchPlan(group: conditions, field: .responseBody)
        let workers = max(1, min(maxConcurrency, flows.count))
        if workers == 1 || flows.count <= cancellationStride {
            return evaluateSlice(conditions, over: flows[...], requestPlan: reqPlan, responsePlan: respPlan, timeZone: timeZone, limits: limits, cache: cache, openWebSocketFlowIDs: openWebSocketFlowIDs, isCancelled: { Task.isCancelled })
        }
        let targetChunks = min(flows.count, max(workers, workers * 4)), chunkSize = max(cancellationStride, (flows.count + targetChunks - 1) / targetChunks)
        let ranges = stride(from: 0, to: flows.count, by: chunkSize).map { $0..<min(flows.count, $0 + chunkSize) }
        var partials = [LiveMatchReport?](repeating: nil, count: ranges.count)
        await withTaskGroup(of: (Int, LiveMatchReport).self) { group in
            var next = 0
            func launch() {
                guard next < ranges.count else { return }
                let idx = next, range = ranges[idx]
                next += 1
                group.addTask {
                    (idx, evaluateSlice(conditions, over: flows[range], requestPlan: reqPlan, responsePlan: respPlan, timeZone: timeZone, limits: limits, cache: cache, openWebSocketFlowIDs: openWebSocketFlowIDs, isCancelled: { Task.isCancelled }))
                }
            }
            for _ in 0..<min(workers, ranges.count) { launch() }
            while let (idx, sub) = await group.next() {
                partials[idx] = sub
                if !Task.isCancelled { launch() }
            }
        }
        return partials.compactMap { $0 }.reduce(LiveMatchReport()) { acc, p in
            LiveMatchReport(
                matchedIDs: acc.matchedIDs + p.matchedIDs, scanned: acc.scanned + p.scanned,
                skippedInProgress: acc.skippedInProgress + p.skippedInProgress, skippedLargeBodies: acc.skippedLargeBodies + p.skippedLargeBodies)
        }
    }

    private static func evaluateSlice(
        _ conditions: ConditionGroup, over flows: ArraySlice<Flow>, requestPlan: BodyMatchPlan, responsePlan: BodyMatchPlan,
        timeZone: TimeZone, limits: RulesLimits, cache: PatternCache, openWebSocketFlowIDs: Set<Int>, isCancelled: @Sendable () -> Bool
    ) -> LiveMatchReport {
        var report = LiveMatchReport(), idx = 0
        let needReq = !requestPlan.isEmpty || conditions.rows.contains { $0.field == .requestBody }
        let needResp = !responsePlan.isEmpty || conditions.rows.contains { $0.field == .responseBody }
        for flow in flows {
            if idx > 0, idx % cancellationStride == 0, isCancelled() { break }
            (idx, report.scanned) = (idx + 1, report.scanned + 1)
            if flow.state == .tunnel { continue }
            var orig = FlowOriginals.inFlight(flow, timeZone: timeZone)
            if openWebSocketFlowIDs.contains(flow.id) { orig.isFinished = false }
            guard let target = orig.request.target else {
                report.skippedInProgress += 1
                continue
            }
            let respHead = orig.response.flatMap { r in r.status.map { ($0, r.headers) } }, completion = orig.isFinished ? orig.completion : nil
            if needReq || needResp, !ConditionEvaluator.mayMatch(conditions, ConditionInput(target: target, requestHeaders: orig.request.headers, response: respHead, facts: orig.facts, completion: completion), cache: cache, through: .completion) { continue }
            var reqBody = BodyPeek.notCollected, respBody = BodyPeek.notCollected
            if needReq {
                reqBody = orig.request.body.evaluate(headers: orig.request.headers, plan: requestPlan, allowDisk: true, limits: limits, cache: cache, materializeWithinRewriteCap: false, allowEarlyExit: true, isCancelled: isCancelled)
                if isCancelled() { break }
            }
            if needResp, let resp = orig.response {
                respBody = resp.body.evaluate(headers: resp.headers, plan: responsePlan, allowDisk: true, limits: limits, cache: cache, materializeWithinRewriteCap: false, allowEarlyExit: true, isCancelled: isCancelled)
                if isCancelled() { break }
            }
            if [reqBody, respBody].contains(where: {
                if case .skipped(let c) = $0 { [.bodySkippedOnDisk, .bodyTooLarge, .bodySkippedUnavailable].contains(c) || (c == .bodySkippedStreaming && orig.isFinished) } else { false }
            }) { report.skippedLargeBodies += 1 }
            let input = ConditionInput(target: target, requestHeaders: orig.request.headers, response: respHead, facts: orig.facts, completion: completion, requestBody: reqBody, responseBody: respBody)
            if ConditionEvaluator.evaluate(conditions, input, allowance: RegexAllowance(), cache: cache, limits: limits).result == .matched { report.matchedIDs.append(flow.id) }
        }
        return report
    }
}
