import FlowStore
import Foundation

/// What a live count found over the captured flows (D21).
public struct LiveMatchReport: Sendable, Equatable {
    public var matchedIDs: [Int]
    /// The flows looked at, including those that were skipped.
    public var scanned: Int
    /// Always 0 now: sessions in flight are judged on what has arrived (kept for the report's shape).
    public var skippedInProgress: Int
    /// Flows with a body the count could not read (over the cap, cut short, or unavailable); a body
    /// row of the conditions was unknown for them.
    public var skippedLargeBodies: Int

    /// Total skipped flows (`skippedInProgress + skippedLargeBodies`).
    public var skipped: Int { skippedInProgress + skippedLargeBodies }

    public init(matchedIDs: [Int] = [], scanned: Int = 0, skippedInProgress: Int = 0, skippedLargeBodies: Int = 0) {
        self.matchedIDs = matchedIDs
        self.scanned = scanned
        self.skippedInProgress = skippedInProgress
        self.skippedLargeBodies = skippedLargeBodies
    }
}

/// Counts the captured flows a condition group would have matched (spec 6.2, D21). It runs the same
/// `ConditionEvaluator` as live traffic over the original messages of each flow, streaming spilled
/// bodies from disk in constant memory after pruning on cheap head/metadata rows. Synchronous and
/// pure; the caller keeps it off the main actor and cancels it through `isCancelled`.
public enum LiveMatcher {
    /// How many flows are judged between two looks at `isCancelled`.
    static let cancellationStride = 64

    /// `flows` are already `recentFlows` (hidden ones excluded). Tunnels are not judged; `occurrence`
    /// is ignored. A flow whose regular expression runs out of time does not match.
    /// `openWebSocketFlowIDs` are flows whose upgraded WebSocket session is still open: their 101
    /// exchange is over but the session is not, so they read as unfinished (state "opened"; duration
    /// and response size unknown).
    public static func evaluate(
        _ conditions: ConditionGroup, over flows: [Flow], facts timeZone: TimeZone = .current,
        limits: RulesLimits = RulesLimits(), cache: PatternCache = PatternCache(),
        openWebSocketFlowIDs: Set<Int> = [],
        isCancelled: @Sendable () -> Bool = { false }
    ) -> LiveMatchReport {
        let requestPlan = BodyMatchPlan(group: conditions, field: .requestBody)
        let responsePlan = BodyMatchPlan(group: conditions, field: .responseBody)
        return evaluateSlice(
            conditions, over: flows[...], requestPlan: requestPlan, responsePlan: responsePlan,
            timeZone: timeZone, limits: limits, cache: cache, openWebSocketFlowIDs: openWebSocketFlowIDs,
            isCancelled: isCancelled)
    }

    /// Concurrent bounded-worker variant of `evaluate` over `flows`, sharing precompiled body match
    /// plans across workers, preserving deterministic `matchedIDs` order, and honoring `Task.isCancelled`.
    public static func evaluateConcurrent(
        _ conditions: ConditionGroup,
        over flows: [Flow],
        facts timeZone: TimeZone = .current,
        limits: RulesLimits = RulesLimits(),
        cache: PatternCache = PatternCache(),
        openWebSocketFlowIDs: Set<Int> = [],
        maxConcurrency: Int = min(4, max(1, ProcessInfo.processInfo.activeProcessorCount))
    ) async -> LiveMatchReport {
        guard !flows.isEmpty else { return LiveMatchReport() }
        let requestPlan = BodyMatchPlan(group: conditions, field: .requestBody)
        let responsePlan = BodyMatchPlan(group: conditions, field: .responseBody)
        let workers = max(1, min(maxConcurrency, flows.count))

        if workers == 1 || flows.count <= cancellationStride {
            return evaluateSlice(
                conditions, over: flows[...], requestPlan: requestPlan, responsePlan: responsePlan,
                timeZone: timeZone, limits: limits, cache: cache, openWebSocketFlowIDs: openWebSocketFlowIDs,
                isCancelled: { Task.isCancelled })
        }

        // Partition into fine-grained contiguous ranges for balanced parallel scanning.
        let targetChunks = min(flows.count, max(workers, workers * 4))
        let chunkSize = max(cancellationStride, (flows.count + targetChunks - 1) / targetChunks)
        var ranges: [Range<Int>] = []
        var cursor = 0
        while cursor < flows.count {
            let end = min(flows.count, cursor + chunkSize)
            ranges.append(cursor..<end)
            cursor = end
        }

        var partialReports = [LiveMatchReport?](repeating: nil, count: ranges.count)
        await withTaskGroup(of: (Int, LiveMatchReport).self) { group in
            var nextChunk = 0
            for _ in 0..<min(workers, ranges.count) {
                let idx = nextChunk
                let range = ranges[idx]
                nextChunk += 1
                group.addTask {
                    let sub = evaluateSlice(
                        conditions, over: flows[range], requestPlan: requestPlan, responsePlan: responsePlan,
                        timeZone: timeZone, limits: limits, cache: cache, openWebSocketFlowIDs: openWebSocketFlowIDs,
                        isCancelled: { Task.isCancelled })
                    return (idx, sub)
                }
            }
            while let (idx, sub) = await group.next() {
                partialReports[idx] = sub
                if !Task.isCancelled, nextChunk < ranges.count {
                    let launchIdx = nextChunk
                    let range = ranges[launchIdx]
                    nextChunk += 1
                    group.addTask {
                        let nextSub = evaluateSlice(
                            conditions, over: flows[range], requestPlan: requestPlan, responsePlan: responsePlan,
                            timeZone: timeZone, limits: limits, cache: cache, openWebSocketFlowIDs: openWebSocketFlowIDs,
                            isCancelled: { Task.isCancelled })
                        return (launchIdx, nextSub)
                    }
                }
            }
        }

        var merged = LiveMatchReport()
        for partial in partialReports {
            guard let partial else { continue }
            merged.matchedIDs.append(contentsOf: partial.matchedIDs)
            merged.scanned += partial.scanned
            merged.skippedInProgress += partial.skippedInProgress
            merged.skippedLargeBodies += partial.skippedLargeBodies
        }
        return merged
    }

    private static func evaluateSlice(
        _ conditions: ConditionGroup,
        over flows: ArraySlice<Flow>,
        requestPlan: BodyMatchPlan,
        responsePlan: BodyMatchPlan,
        timeZone: TimeZone,
        limits: RulesLimits,
        cache: PatternCache,
        openWebSocketFlowIDs: Set<Int>,
        isCancelled: @Sendable () -> Bool
    ) -> LiveMatchReport {
        var report = LiveMatchReport()
        let needsRequestBody = !requestPlan.isEmpty || conditions.rows.contains { $0.field == .requestBody }
        let needsResponseBody = !responsePlan.isEmpty || conditions.rows.contains { $0.field == .responseBody }
        var localIndex = 0

        for flow in flows {
            if localIndex > 0, localIndex % cancellationStride == 0, isCancelled() { break }
            localIndex += 1
            report.scanned += 1
            if flow.state == .tunnel { continue }

            var originals = FlowOriginals.inFlight(flow, timeZone: timeZone)
            // The HTTP exchange of an upgrade ends with the 101; the session it opened is what is still going.
            if openWebSocketFlowIDs.contains(flow.id) { originals.isFinished = false }
            guard let target = originals.request.target else {
                report.skippedInProgress += 1
                continue
            }

            var responseHead: (status: Int, headers: [HeaderField])?
            if let message = originals.response, let status = message.status {
                responseHead = (status, message.headers)
            }
            let completion = originals.isFinished ? originals.completion : nil

            // Phase 1: head/metadata pruning before touching any body (memory or disk).
            let cheapInput = ConditionInput(
                target: target, requestHeaders: originals.request.headers, response: responseHead,
                facts: originals.facts, completion: completion)
            if needsRequestBody || needsResponseBody {
                guard ConditionEvaluator.mayMatch(conditions, cheapInput, cache: cache, through: .completion) else {
                    continue
                }
            }

            // Phase 2: stream required bodies (including spilled disk bodies) in constant memory.
            var requestBody = BodyPeek.notCollected
            var responseBody = BodyPeek.notCollected
            if needsRequestBody {
                requestBody = originals.request.body.evaluate(
                    headers: originals.request.headers, plan: requestPlan, allowDisk: true, limits: limits,
                    cache: cache, materializeWithinRewriteCap: false, allowEarlyExit: true, isCancelled: isCancelled)
                if isCancelled() { break }
            }
            if needsResponseBody, let response = originals.response {
                responseBody = response.body.evaluate(
                    headers: response.headers, plan: responsePlan, allowDisk: true, limits: limits,
                    cache: cache, materializeWithinRewriteCap: false, allowEarlyExit: true, isCancelled: isCancelled)
                if isCancelled() { break }
            }

            var skippedLargeBody = false
            for peek in [requestBody, responseBody] {
                if case .skipped(let code) = peek,
                   code == .bodySkippedOnDisk || code == .bodyTooLarge || code == .bodySkippedUnavailable
                    || (code == .bodySkippedStreaming && originals.isFinished)
                {
                    skippedLargeBody = true
                }
            }
            if skippedLargeBody { report.skippedLargeBodies += 1 }

            let input = ConditionInput(
                target: target, requestHeaders: originals.request.headers, response: responseHead,
                facts: originals.facts, completion: completion, requestBody: requestBody, responseBody: responseBody)
            let verdict = ConditionEvaluator.evaluate(
                conditions, input, allowance: RegexAllowance(), cache: cache, limits: limits)
            if verdict.result == .matched { report.matchedIDs.append(flow.id) }
        }
        return report
    }
}
