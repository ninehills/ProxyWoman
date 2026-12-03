import FlowStore
import Foundation
import Localization
import Observation
import os
import RulesEngine

public struct ExecuteRequest: Sendable, Equatable {
    public var rules: ExecuteRuleScope
    public var selectedIDs, filteredIDs: [Int]
    public init(rules: ExecuteRuleScope, selectedIDs: [Int] = [], filteredIDs: [Int] = []) {
        (self.rules, self.selectedIDs, self.filteredIDs) = (rules, selectedIDs, filteredIDs)
    }
}

public enum ExecuteFlowScope: Sendable, Equatable { case selected, filtered, all }

public struct ExecuteSummary: Sendable, Equatable {
    public struct RuleLine: Sendable, Equatable {
        public var ruleID: UUID
        public var flows: Int
    }
    public var runID: UUID
    public var rules: [RuleLine] = []
    public var considered = 0, matchedFlows = 0, modifiedFlows = 0, hiddenFlows = 0, annotatedFlows = 0
    public var skippedInProgress = 0, skippedHidden = 0, notApplicableActions = 0, vanished = 0
    public var wasCancelled = false
}

public struct ExecuteDetailBanner: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case modified, recordOnly }
    public var kind: Kind
    public var canCompare: Bool
    public static func of(_ flow: Flow) -> ExecuteDetailBanner? {
        guard flow.execute != nil else { return nil }
        let modified = flow.executeOverlay.map { !$0.isEmpty } ?? false
        return ExecuteDetailBanner(kind: modified ? .modified : .recordOnly, canCompare: modified)
    }
}

public struct ExecuteRunBanner: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case running(done: Int, total: Int), finished(runID: UUID, considered: Int, modified: Int), cancelled(runID: UUID, considered: Int, modified: Int)
    }
    public var state: State
    public var canUndo: Bool
    public var canShowDetails: Bool { if case .running = state { false } else { true } }
    public static func of(phase: ExecuteRunner.Phase, canUndo: Bool, dismissedRunID: UUID?) -> ExecuteRunBanner? {
        switch phase {
        case .idle: nil
        case .running(let done, let total): ExecuteRunBanner(state: .running(done: done, total: total), canUndo: false)
        case .finished(let s):
            s.runID == dismissedRunID ? nil : ExecuteRunBanner(
                state: s.wasCancelled ? .cancelled(runID: s.runID, considered: s.considered, modified: s.modifiedFlows)
                    : .finished(runID: s.runID, considered: s.considered, modified: s.modifiedFlows),
                canUndo: canUndo)
        }
    }
    public func text(localizer: Localizer = L10n.localizer) -> String {
        switch state {
        case .running(let done, let total): localizer.format("execute.runBanner.running", arguments: [done, total])
        case .finished(_, let considered, let modified): localizer.format("execute.runBanner.finished", arguments: [considered, modified])
        case .cancelled(_, let considered, let modified): localizer.format("execute.runBanner.cancelled", arguments: [considered, modified])
        }
    }
}

public enum ExecuteNotStartedReason: Equatable, Sendable {
    case running, noRules, noFlows
    public static func of(phase: ExecuteRunner.Phase, ruleCount: Int, flowCount: Int) -> ExecuteNotStartedReason? {
        if case .running = phase { return .running }
        return ruleCount == 0 ? .noRules : (flowCount == 0 ? .noFlows : nil)
    }
    public func text(localizer: Localizer = L10n.localizer) -> String {
        switch self {
        case .running: localizer.string("execute.runNow.busy")
        case .noRules: localizer.string("execute.runNow.noRules")
        case .noFlows: localizer.string("execute.runNow.noFlows")
        }
    }
}

public enum ExecuteSummaryPresentation {
    public static func lines(_ summary: ExecuteSummary, ruleName: (UUID) -> String?, localizer: Localizer = L10n.localizer) -> [String] {
        var out: [String] = summary.wasCancelled ? [localizer.string("rules.execute.summary.cancelled")] : []
        out += summary.rules.map { localizer.format("rules.execute.summary.rule", arguments: [RulePresentation.resolvedRuleName($0.ruleID, ruleName: ruleName, localizer: localizer), $0.flows]) }
        let metrics = [
            (summary.modifiedFlows, "rules.execute.summary.modified"), (summary.hiddenFlows, "rules.execute.summary.hidden"),
            (summary.annotatedFlows, "rules.execute.summary.annotated"), (summary.skippedInProgress, "rules.execute.summary.skippedInProgress"),
            (summary.notApplicableActions, "rules.execute.summary.notApplicable"), (summary.vanished, "rules.execute.summary.vanished"),
        ]
        return out + metrics.compactMap { $0.0 > 0 ? localizer.format($0.1, arguments: [$0.0]) : nil }
    }
    public static func resultLines(of flow: Flow, ruleName: (UUID) -> String?, localizer: Localizer = L10n.localizer, cardIndex: OutcomeCardIndex? = nil) -> [RuleResultLine] {
        flow.execute.map { RulePresentation.resultLines($0.matches, ruleName: ruleName, localizer: localizer, cardIndex: cardIndex) } ?? []
    }
}

public struct ExecuteDiffReport: Equatable, Sendable {
    public struct Line: Equatable, Sendable { public var text: String }
    public var request: [Line] = []
    public var response: [Line] = []
    public var isEmpty: Bool { request.isEmpty && response.isEmpty }
}

public enum ExecuteDiff {
    static let valueLimit = 200
    static let contentCompareBytes = 1 << 20
    public static func compare(_ flow: Flow, localizer: Localizer = L10n.localizer) -> ExecuteDiffReport {
        guard let overlay = flow.executeOverlay, !overlay.isEmpty, let originals = FlowOriginals.of(flow) else { return ExecuteDiffReport() }
        var report = ExecuteDiffReport()
        if let after = overlay.request { report.request = lines(before: originals.request, after: after, localizer: localizer) }
        if let after = overlay.response {
            let lead: [ExecuteDiffReport.Line] = overlay.responseIsLocal && originals.response != nil ? [.init(text: localizer.string("executeDiff.response.replaced"))] : []
            report.response = lead + lines(before: originals.response, after: after, localizer: localizer)
        }
        return report
    }
    private static func lines(before: FlowOriginals.Message?, after: HTTPMessageSnapshot, localizer: Localizer) -> [ExecuteDiffReport.Line] {
        var out: [String] = []
        if let was = before?.target, let now = after.target, was.url != now.url || was.method != now.method {
            out.append(localizer.format("executeDiff.target", arguments: [was.url, now.url]))
        }
        if let was = before?.status, let now = after.status, was != now {
            out.append(localizer.format("executeDiff.status", arguments: [was, now]))
        }
        out += headerLines(before: before?.headers ?? [], after: after.headers, localizer: localizer)
        let (wasBody, nowSize) = (before?.body ?? FlowOriginals.Body(), after.body?.count ?? 0)
        let wasSize = wasBody.size
        let bodyChanged: Bool = if wasSize != nowSize { true }
            else if wasSize == 0 || sameBytes(wasBody, after.body) { false }
            else if let slice = after.body, let old = try? wasBody.load(maxBytes: contentCompareBytes), let new = try? slice.load(maxBytes: contentCompareBytes).data { old != new }
            else { false }
        if bodyChanged { out.append(localizer.format("executeDiff.body.changed", arguments: [wasSize, nowSize])) }
        return out.map(ExecuteDiffReport.Line.init)
    }
    private static func grouped(_ headers: [HeaderField]) -> (order: [String], fields: [String: (name: String, values: [String])]) {
        var (order, fields): ([String], [String: (name: String, values: [String])]) = ([], [:])
        for h in headers {
            let key = h.name.lowercased()
            if fields[key] == nil {
                order.append(key)
                fields[key] = (h.name, [h.value])
            } else { fields[key]?.values.append(h.value) }
        }
        return (order, fields)
    }
    private static func headerLines(before: [HeaderField], after: [HeaderField], localizer: Localizer) -> [String] {
        let (was, now) = (grouped(before), grouped(after))
        let short: ([String]) -> String = { String($0.joined(separator: ", ").prefix(valueLimit)) }
        var (removed, changed, added): ([String], [String], [String]) = ([], [], [])
        for key in was.order {
            guard let old = was.fields[key] else { continue }
            guard let new = now.fields[key] else {
                removed.append(localizer.format("executeDiff.header.removed", arguments: [old.name, short(old.values)]))
                continue
            }
            if old.values != new.values { changed.append(localizer.format("executeDiff.header.changed", arguments: [new.name, short(old.values), short(new.values)])) }
        }
        for key in now.order where was.fields[key] == nil {
            if let new = now.fields[key] { added.append(localizer.format("executeDiff.header.added", arguments: [new.name, short(new.values)])) }
        }
        return removed + changed + added
    }
    private static func sameBytes(_ before: FlowOriginals.Body, _ after: HTTPBodySlice?) -> Bool {
        guard let after else { return false }
        if let slice = before.slice { return slice == after }
        return before.legacy.map { after.offset == 0 && after.ref == $0 } ?? false
    }
}

@MainActor @Observable public final class ExecuteRunner {
    public enum Phase: Equatable, Sendable { case idle, running(done: Int, total: Int), finished(ExecuteSummary) }
    public private(set) var phase: Phase = .idle
    public private(set) var request: ExecuteRequest?
    public var flowScope: ExecuteFlowScope = .selected
    public private(set) var lastRun: (runID: UUID, flowIDs: [Int])?
    @ObservationIgnored private let store: FlowStore
    @ObservationIgnored private let snapshot: @Sendable () -> RuleSnapshot
    @ObservationIgnored private let environment: @Sendable () -> ExecuteEnvironment
    @ObservationIgnored private let batchSize: Int
    @ObservationIgnored private let afterFlow: (@Sendable (Int) async -> Void)?
    @ObservationIgnored private var preparedRules: RuleSnapshot?
    @ObservationIgnored private var frozen: Frozen?
    @ObservationIgnored private var cancelFlag = OSAllocatedUnfairLock(initialState: false)
    @ObservationIgnored var beforeWrite: (@Sendable (Int) async -> Void)?
    @ObservationIgnored private var worker: Task<Tally, Never>?
    public init(
        store: FlowStore, snapshot: @escaping @Sendable () -> RuleSnapshot, environment: @escaping @Sendable () -> ExecuteEnvironment,
        batchSize: Int = 64, afterFlow: (@Sendable (Int) async -> Void)? = nil
    ) {
        (self.store, self.snapshot, self.environment, self.batchSize, self.afterFlow) = (store, snapshot, environment, max(1, batchSize), afterFlow)
    }
    public func prepare(_ request: ExecuteRequest) {
        guard !isRunning else { return }
        (self.request, preparedRules, flowScope, phase) = (request, snapshot(), request.selectedIDs.isEmpty ? .filtered : .selected, .idle)
    }
    public var ruleCount: Int {
        guard let request, let preparedRules else { return 0 }
        return ExecuteRuleSet.ruleCount(in: preparedRules, scope: request.rules)
    }
    public func flowCount(for scope: ExecuteFlowScope) -> Int {
        guard let request else { return 0 }
        return switch scope {
        case .selected: request.selectedIDs.count
        case .filtered: request.filteredIDs.count
        case .all: store.visibleFlowCount
        }
    }
    public var canStart: Bool { ruleCount > 0 && flowCount(for: flowScope) > 0 && !isRunning }
    private var isRunning: Bool { if case .running = phase { true } else { false } }
    @discardableResult public func start() -> Task<Void, Never>? { freeze() ? Task { @MainActor [self] in await run() } : nil }
    @discardableResult public func runNow(_ request: ExecuteRequest, scope: ExecuteFlowScope) -> Task<Void, Never>? {
        guard !isRunning else { return nil }
        let previous = phase
        prepare(request)
        flowScope = scope
        if canStart { return start() }
        phase = previous
        return nil
    }
    public func run() async {
        if frozen == nil, !freeze() { return }
        guard let frozen else { return }
        self.frozen = nil
        let (store, batchSize, afterFlow, beforeWrite, total) = (self.store, self.batchSize, self.afterFlow, self.beforeWrite, frozen.ids.count)
        let report: @Sendable @MainActor (Int) -> Void = { [weak self] done in
            if case .running = self?.phase { self?.phase = .running(done: done, total: total) }
        }
        let worker = Task.detached(priority: .userInitiated) {
            await Self.execute(frozen, store: store, batchSize: batchSize, afterFlow: afterFlow, beforeWrite: beforeWrite, progress: report)
        }
        self.worker = worker
        let tally = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        self.worker = nil
        var summary = tally.summary
        summary.rules = frozen.snapshot.evaluationOrder.map { .init(ruleID: $0.id, flows: tally.lineCounts[$0.id] ?? 0) }
        let owned = tally.writtenIDs.filter { store.flow($0)?.execute?.runID == frozen.runID }
        (lastRun, phase) = (owned.isEmpty ? nil : (frozen.runID, owned), .finished(summary))
    }
    public func cancel() {
        guard isRunning else { return }
        cancelFlag.withLock { $0 = true }
        worker?.cancel()
    }
    private func freeze() -> Bool {
        guard let request, !isRunning else { return false }
        let rules = ExecuteRuleSet.snapshot(from: snapshot(), scope: request.rules)
        let ids: [Int] = switch flowScope {
        case .selected: request.selectedIDs
        case .filtered: request.filteredIDs
        case .all: store.visibleFlowIDs()
        }
        guard !rules.evaluationOrder.isEmpty, !ids.isEmpty else { return false }
        cancelFlag = OSAllocatedUnfairLock(initialState: false)
        frozen = Frozen(runID: UUID(), snapshot: rules, environment: environment(), ids: ids, flag: cancelFlag)
        phase = .running(done: 0, total: ids.count)
        return true
    }
    public var canUndoLastRun: Bool {
        guard let lastRun, !isRunning else { return false }
        return lastRun.flowIDs.contains { store.flow($0)?.execute?.runID == lastRun.runID }
    }
    @discardableResult public func undoLastRun() -> Int {
        guard let lastRun, !isRunning else { return 0 }
        var undone = 0
        for id in lastRun.flowIDs {
            var changed = false
            store.update(id) { changed = ExecuteWriter.undo(&$0, onlyRun: lastRun.runID) }
            if changed { undone += 1 }
        }
        self.lastRun = nil
        return undone
    }
    @discardableResult public func undoFlow(_ id: Int) -> Bool {
        guard !isRunning else { return false }
        var changed = false
        store.update(id) { changed = ExecuteWriter.undo(&$0) }
        if changed, let lastRun {
            let rest = lastRun.flowIDs.filter { $0 != id }
            self.lastRun = rest.isEmpty ? nil : (lastRun.runID, rest)
        }
        return changed
    }
    private struct Frozen: Sendable {
        var runID: UUID
        var snapshot: RuleSnapshot
        var environment: ExecuteEnvironment
        var ids: [Int]
        var flag: OSAllocatedUnfairLock<Bool>
    }
    private struct Tally: Sendable {
        var summary: ExecuteSummary
        var lineCounts: [UUID: Int] = [:]
        var writtenIDs: [Int] = []
    }
    private nonisolated static func execute(
        _ run: Frozen, store: FlowStore, batchSize: Int, afterFlow: (@Sendable (Int) async -> Void)?,
        beforeWrite: (@Sendable (Int) async -> Void)?, progress: @escaping @Sendable @MainActor (Int) -> Void
    ) async -> Tally {
        var tally = Tally(summary: ExecuteSummary(runID: run.runID))
        ExecuteEngine.prepare(run.snapshot, cache: run.environment.cache)
        var done = 0
        for id in run.ids {
            if run.flag.withLock({ $0 }) || Task.isCancelled {
                tally.summary.wasCancelled = true
                break
            }
            guard await process(id, run: run, store: store, beforeWrite: beforeWrite, tally: &tally) else { break }
            done += 1
            if done % batchSize == 0 || done == run.ids.count { await progress(done) }
            await afterFlow?(id)
        }
        return tally
    }
    private nonisolated static func process(
        _ id: Int, run: Frozen, store: FlowStore, beforeWrite: (@Sendable (Int) async -> Void)?, tally: inout Tally
    ) async -> Bool {
        guard let flow = store.flow(id) else {
            tally.summary.vanished += 1
            return true
        }
        let result: ExecuteFlowResult
        do { result = try await ExecuteEngine.run(flow, snapshot: run.snapshot, environment: run.environment) } catch {
            tally.summary.wasCancelled = true
            return false
        }
        tally.summary.considered += 1
        if case .inProgress = result.skipped {
            tally.summary.skippedInProgress += 1
            return true
        }
        if case .hidden = result.skipped {
            tally.summary.skippedHidden += 1
            return true
        }
        await beforeWrite?(id)
        var record: ExecuteRecord?
        let found = store.update(id) { stored in
            ExecuteWriter.apply(result, runID: run.runID, to: &stored)
            record = stored.execute
        }
        if !found {
            tally.summary.vanished += 1
            return true
        }
        if let ids = result.matches?.ruleIDs, !ids.isEmpty {
            tally.summary.matchedFlows += 1
            for ruleID in Set(ids) { tally.lineCounts[ruleID, default: 0] += 1 }
        }
        tally.summary.notApplicableActions += result.notApplicableActions
        if result.overlay != nil { tally.summary.modifiedFlows += 1 }
        if let record, record.runID == run.runID {
            tally.writtenIDs.append(id)
            if record.written.isHidden && !record.baseline.isHidden { tally.summary.hiddenFlows += 1 }
            if record.written.ruleMark != record.baseline.ruleMark || record.written.comment != record.baseline.comment { tally.summary.annotatedFlows += 1 }
        }
        return true
    }
}
