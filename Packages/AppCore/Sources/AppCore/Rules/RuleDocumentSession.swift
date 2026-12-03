import FlowStore
import Foundation
import Localization
import Observation
import RulesEngine

public enum RuleDocumentField: Hashable, Sendable {
    case name, group, conditions, conditionRow(UUID), occurrence, actions, action(UUID, ActionField)
}

public enum RuleDocumentConfirmation: Equatable, Sendable {
    case everySessionFinal
    public var titleKey: String { "rules.warning.everySessionFinal.title" }
    public var messageKey: String { "rules.warning.everySessionFinal.message" }
}

extension ActionWarning {
    public var localizationKey: String {
        switch self {
        case .contentLengthCorrected: "rules.warning.contentLengthCorrected"
        case .hideCutsLowerRules: "rules.warning.hideIsFinal"
        case .markTextColorNeedsBackground: "rules.warning.markTextColorNeedsBackground"
        }
    }
}

public struct RuleDocumentValidation: Equatable, Sendable {
    public var rule: Rule?
    public var issues: [RuleDocumentField: RuleDraftIssue] = [:]
    public var cardStates: [UUID: ActionCardState] = [:]
    public var warnings: [UUID: [ActionWarning]] = [:]
    public var confirmations: [RuleDocumentConfirmation] = []
    public var notices: [UUID: [ActionCardNotice]] = [:]
    public var banner: ActionBanner?
}

public struct RuleDocument: Equatable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var enabled: Bool
    public var groupID: UUID?
    public var note: String
    public var order: Int
    public var conditions: ConditionsDraft
    public var actions: [ActionDraft]
    public var displayName: String { RulePresentation.displayName(name) }
    public var judgmentPoint: EvaluationPoint { conditions.judgmentPoint }
    public var canRemoveAction: Bool { actions.count > 1 }
    private static let connectFields: Set<ConditionField> = [.allSessions, .url, .scheme, .host, .port, .clientIP, .clientApp]
    public var conditionsAreConnectOnly: Bool { judgmentPoint == .connect && conditions.rows.allSatisfy { Self.connectFields.contains($0.row.field) } }
    private var matchesEverySession: Bool { conditions.rows.isEmpty || (conditions.mode != .none && conditions.rows.allSatisfy { $0.row.field == .allSessions }) }
    public init(newIn groupID: UUID?) {
        (id, name, enabled, self.groupID, note, order, conditions, actions) = (UUID(), "", true, groupID, "", 0, ConditionsDraft(), [])
    }
    public init(startingIn groupID: UUID?) {
        self.init(newIn: groupID)
        conditions.addRow()
        actions = [ActionDraft(type: .mark)]
    }
    public init(rule: Rule) {
        (id, name, enabled, groupID, note, order) = (rule.id, rule.name, rule.enabled, rule.groupID, rule.note ?? "", rule.order)
        conditions = ConditionsDraft(group: rule.conditions)
        actions = rule.actions.flatMap(ActionDraft.cards(for:))
    }
    public func availability(of type: ActionType, replacing id: UUID?) -> ActionType.Availability {
        type.availability(of: type.traits, at: judgmentPoint, conditionsAreConnectOnly: conditionsAreConnectOnly, siblings: actions.filter { $0.id != id }.map(\.traits))
    }
    public func validate(limits: RulesLimits) -> RuleDocumentValidation {
        var issues: [RuleDocumentField: RuleDraftIssue] = [:]
        var warnings: [UUID: [ActionWarning]] = [:]
        if (try? Rule(name: name, actions: [RuleAction(.hide)]).validate(limits: limits)) == nil { issues[.name] = .fieldTooLong }
        for (rowID, issue) in conditions.validate(limits: limits) {
            issues[rowID == ConditionsDraft.groupIssueID ? .conditions : .conditionRow(rowID)] = issue
        }
        if let issue = conditions.occurrenceIssue() { issues[.occurrence] = issue }
        let results = actions.map { card -> ActionBuildResult in
            let r = card.build(limits: limits)
            for (field, issue) in r.issues { issues[.action(card.id, field)] = issue }
            if !r.warnings.isEmpty { warnings[card.id] = r.warnings }
            return r
        }
        if actions.isEmpty { issues[.actions] = .noActions }
        else if assembledActionCount(limits: limits) > limits.ruleActions { issues[.actions] = .tooManyActions }
        let point = judgmentPoint
        let analysis = cardAnalysis(results: results, limits: limits)
        var cardStates: [UUID: ActionCardState] = [:]
        var notices: [UUID: [ActionCardNotice]] = [:]
        for (index, card) in actions.enumerated() {
            let state = analysis.states[index]
            cardStates[card.id] = state
            if !analysis.notices[index].isEmpty { notices[card.id] = analysis.notices[index] }
            if case .blocked(let reason) = state { issues[.action(card.id, .type)] = Self.issue(of: reason) }
            if card.isFinal, point >= .response, card.type != .hide { issues[.action(card.id, .final)] = .finalActionAtLaterPoint }
        }
        let confirmations: [RuleDocumentConfirmation] = matchesEverySession && analysis.states.contains(.final) ? [.everySessionFinal] : []
        var rule: Rule?
        if issues.isEmpty, let group = conditions.conditionGroup(), let assembled = assemble(results, limits: limits) {
            let candidate = Rule(id: id, name: name, enabled: enabled, groupID: groupID, order: order, conditions: group, actions: assembled.actions, note: note.nilIfEmpty)
            do {
                try candidate.validate(limits: limits)
                rule = candidate
            } catch let error as RuleValidationError {
                issues[field(of: error, owners: assembled.owners)] = RuleDraftIssue(documentError: error)
            } catch {
                issues[.name] = .headerInvalid
            }
        }
        return RuleDocumentValidation(rule: rule, issues: issues, cardStates: cardStates, warnings: warnings, confirmations: confirmations, notices: notices, banner: analysis.banner)
    }
    private struct Piece {
        var range: Range<Int>
        var restored: RuleAction?
    }
    private func pieces(limits: RulesLimits, merging: Bool) -> [Piece] {
        var pieces: [Piece] = []
        var index = 0
        while index < actions.count {
            if let origin = actions[index].split, origin.index == 0, index + origin.count <= actions.count,
                (0..<origin.count).allSatisfy({ share in
                    let c = actions[index + share]
                    return c.split?.group == origin.group && c.split?.index == share && c.split?.count == origin.count
                        && c.isUntouched(limits: limits) && c.isFinal == c.baseline?.original.isFinal
                }),
                actions[index + origin.count - 1].isFinal == origin.original.isFinal
            {
                pieces.append(Piece(range: index..<index + origin.count, restored: origin.original))
                index += origin.count
                continue
            }
            if merging, let last = pieces.last, last.restored == nil, canMerge(actions[last.range.upperBound - 1], actions[index]) {
                pieces[pieces.count - 1].range = last.range.lowerBound..<index + 1
            } else {
                pieces.append(Piece(range: index..<index + 1, restored: nil))
            }
            index += 1
        }
        return pieces
    }
    private func canMerge(_ a: ActionDraft, _ b: ActionDraft) -> Bool {
        guard let sa = a.split, let sb = b.split, sa.group == sb.group, a.type == b.type, !a.isFinal else { return false }
        return ActionEditorDescriptor.hasKey(a.type)
    }
    private func plan(limits: RulesLimits) -> [Piece] {
        let plain = pieces(limits: limits, merging: false)
        return plain.count > limits.ruleActions ? pieces(limits: limits, merging: true) : plain
    }
    func assembledActionCount(limits: RulesLimits) -> Int { pieces(limits: limits, merging: true).count }
    func assemble(_ results: [ActionBuildResult], limits: RulesLimits = RulesLimits()) -> (actions: [RuleAction], owners: [Int])? {
        guard results.count == actions.count else { return nil }
        var built: [RuleAction] = []
        var owners: [Int] = []
        for piece in plan(limits: limits) {
            if let original = piece.restored {
                built.append(original)
            } else {
                let cards = piece.range.compactMap { results[$0].action }
                guard cards.count == piece.range.count, var merged = cards.first else { return nil }
                for next in cards.dropFirst() {
                    guard let kind = merged.kind.appendingEdits(of: next.kind) else { return nil }
                    merged = RuleAction(kind, isFinal: next.isFinal)
                }
                built.append(merged)
            }
            owners.append(piece.range.lowerBound)
        }
        return (built, owners)
    }
    public func storedActionOwners(limits: RulesLimits = RulesLimits()) -> [Int] { plan(limits: limits).map(\.range.lowerBound) }
    public func storedActionLastCards(limits: RulesLimits = RulesLimits()) -> [Int] { plan(limits: limits).map { $0.range.upperBound - 1 } }
    public func cardIndex(forStoredAction index: Int, limits: RulesLimits = RulesLimits()) -> Int? {
        let owners = storedActionOwners(limits: limits)
        return owners.indices.contains(index) ? owners[index] : nil
    }
    public func cardAnalysis(limits: RulesLimits = RulesLimits()) -> ActionCardAnalysis.Result {
        cardAnalysis(results: actions.map { $0.build(limits: limits) }, limits: limits)
    }
    public func liveCardReport(limits: RulesLimits = RulesLimits()) -> (analysis: ActionCardAnalysis.Result, buildWarnings: [[ActionWarning]]) {
        let results = actions.map { $0.build(limits: limits) }
        return (cardAnalysis(results: results, limits: limits), results.map(\.warnings))
    }
    private func cardAnalysis(results: [ActionBuildResult], limits: RulesLimits) -> ActionCardAnalysis.Result {
        let probes = zip(actions, results).map { $1.action ?? $0.standInAction() }
        let probe = Rule(name: "", conditions: ConditionGroup(mode: conditions.mode, rows: conditions.rows.map(\.row)), actions: probes)
        return ActionCardAnalysis.analyze(rule: probe, types: actions.map(\.type), conditionsAreConnectOnly: conditionsAreConnectOnly)
    }
    private static func issue(of reason: ActionType.Reason) -> RuleDraftIssue {
        switch reason {
        case .requestSideAtResponsePoint: .actionNotAllowedAtResponsePoint
        case .onlyAnnotationAtCompletion: .actionNotAllowedAtCompletionPoint
        case .needsConnectPointConditions: .connectActionCondition
        case .connectOnlyMixed: .connectActionMixed
        }
    }
    private func field(of error: RuleValidationError, owners: [Int]) -> RuleDocumentField {
        switch error.field {
        case .name: .name
        case .group: .group
        case .conditionRow(let i): conditions.rows.indices.contains(i) ? .conditionRow(conditions.rows[i].id) : .conditions
        case .action(let i): owners.indices.contains(i) && actions.indices.contains(owners[i]) ? .action(actions[owners[i]].id, .type) : .actions
        case .conditions, .scheme, .hostPattern, .port, .method, .path, .statusRange: .conditions
        default: .actions
        }
    }
    public mutating func addAction(_ type: ActionType, after id: UUID? = nil) {
        var card = ActionDraft(type: type)
        card.defaultKeyCaseOff()
        if let id, let i = actions.firstIndex(where: { $0.id == id }) { actions.insert(card, at: i + 1) } else { actions.append(card) }
    }
    public mutating func duplicateAction(_ id: UUID) {
        if let i = actions.firstIndex(where: { $0.id == id }) { actions.insert(actions[i].detachedCopy(), at: i + 1) }
    }
    public mutating func removeAction(_ id: UUID) {
        if canRemoveAction { actions.removeAll { $0.id == id } }
    }
    public mutating func moveAction(_ id: UUID, by delta: Int) {
        guard let i = actions.firstIndex(where: { $0.id == id }) else { return }
        let target = min(max(i + delta, 0), actions.count - 1)
        if target != i { actions.insert(actions.remove(at: i), at: target) }
    }
    public mutating func changeType(of id: UUID, to type: ActionType) {
        if let i = actions.firstIndex(where: { $0.id == id }) { actions[i].setType(type) }
    }
    public static func fromFlow(_ flow: Flow, kind: RuleKind = .mapLocal) -> RuleDocument {
        seed(from: RuleEditorDraft.fromFlow(flow, kind: kind), limits: RulesLimits())
    }
    public static func seed(from draft: RuleEditorDraft, limits: RulesLimits) -> RuleDocument {
        var document = RuleDocument(newIn: nil)
        (document.id, document.name, document.enabled) = (draft.id, draft.name, draft.enabled)
        document.conditions = ConditionsDraft(group: draft.lenientConditions)
        var card = ActionDraft(type: draft.actionType)
        card.remote = draft.mapRemote
        card.file = draft.mapLocal
        card.directory = draft.mapLocalDirectory
        if draft.match.pathMode == .prefix, !draft.match.path.isEmpty { card.directoryPrefix = draft.match.path }
        (card.status, card.breakpointMode, card.mark, card.comment) = (draft.rewriteStatus, draft.breakpointMode, draft.mark, draft.comment)
        document.actions = [card]
        return document
    }
}

private extension RuleEditorDraft {
    var lenientConditions: ConditionGroup {
        var m = RuleMatcher()
        m.scheme = match.scheme == .any ? nil : match.scheme.rawValue
        let host = match.host.trimmed
        (m.hostPattern, m.hostSyntax) = (host.nilIfEmpty, host.isEmpty ? .literal : match.syntax)
        m.port = Int(match.port.trimmed)
        m.method = match.method.trimmed.nilIfEmpty
        m.path = switch (match.syntax, match.pathMode, match.path.isEmpty) {
        case (_, _, true), (.literal, .any, _): .any
        case (.literal, .exact, false): .exact(match.path)
        case (.literal, .prefix, false): .prefix(match.path)
        case (.wildcard, _, false): .wildcard(match.path)
        case (.regex, _, false): .regex(match.path)
        }
        if let lo = Int(match.statusLower.trimmed), let hi = Int(match.statusUpper.trimmed), lo <= hi { m.statusRange = lo...hi }
        var group = Rule(id: id, name: "", enabled: true, order: 0, matcher: m, annotation: .hide).conditions
        group.mode = matchMode
        return group
    }
    var actionType: ActionType {
        switch kind {
        case .mapLocal: .returnFile
        case .mapLocalDirectory: .returnDirectory
        case .mapRemote: .mapRemote
        case .editHeaders: effectiveDirection == .request ? .editRequestHeaders : .editResponseHeaders
        case .breakpoint: effectiveDirection == .request ? .requestBreakpoint : .responseBreakpoint
        case .rewriteBody: effectiveDirection == .request ? .rewriteRequestBody : .rewriteResponseBody
        case .rewriteStatus: .rewriteStatus
        case .mark: .mark
        case .comment: .comment
        case .hide: .hide
        }
    }
}

@MainActor @Observable public final class RuleEditorSession {
    public enum PendingSwitch: Equatable, Sendable { case rule(UUID), new(inGroup: UUID?), seed(RuleEditorDraft) }
    public enum PendingChoice: Sendable { case save, discard, cancel }
    public enum CloseDecision: Equatable, Sendable { case closeNow, askSave(name: String), askDiscardOnly }
    public enum SaveResult: Equatable, Sendable { case saved, invalid, needsConfirmation([RuleDocumentConfirmation]), failed(RulesEditorError), busy }
    public private(set) var document: RuleDocument?
    public private(set) var isNew = false
    public private(set) var validation: RuleDocumentValidation?
    public private(set) var pendingSwitch: PendingSwitch?
    public private(set) var importState: RulesEditorModel.ImportState = .idle
    public private(set) var isBusy = false
    @ObservationIgnored private let model: RulesEditorModel
    private var baseline: RuleDocument?
    @ObservationIgnored private var baselineRule: Rule?
    @ObservationIgnored private var sessionImports: Set<UUID> = []
    @ObservationIgnored private var sessionAssets: [UUID: ManagedAsset] = [:]
    @ObservationIgnored private var suggestedTypes: [UUID: HeaderFieldRow] = [:]
    @ObservationIgnored private var cleanup: Task<Void, Never>?
    public init(model: RulesEditorModel) { self.model = model }
    public var limits: RulesLimits { model.limits }
    public var liveBreakpoints: Bool { model.liveBreakpoints }
    public var reusableAssets: [ManagedAsset] { model.reusableAssets }
    public var groups: [RuleGroup] { model.groups }
    public var modelRevision: UInt64 { model.revision }
    public var isDirty: Bool { document != nil && document != baseline }
    public var hasExternalChange: Bool {
        guard !isNew, let baselineRule, let saved = model.rules.first(where: { $0.id == baselineRule.id }) else { return false }
        return Self.content(of: saved) != Self.content(of: baselineRule)
    }
    private static func content(of rule: Rule) -> Rule {
        var r = rule
        (r.enabled, r.order, r.groupID) = (true, 0, nil)
        return r
    }
    public func openRule(_ id: UUID) {
        reconcile()
        if document?.id != id, model.rules.contains(where: { $0.id == id }) { request(.rule(id)) }
    }
    public func openNew(inGroup groupID: UUID?) {
        reconcile()
        request(.new(inGroup: groupID))
    }
    public func openNew(from flow: Flow) { openSeed(RuleEditorDraft.fromFlow(flow, kind: RuleKind.kindForNewDraft(selected: nil))) }
    public func openSeed(_ draft: RuleEditorDraft) {
        reconcile()
        request(.seed(draft))
    }
    private func request(_ target: PendingSwitch) {
        guard !isBusy else {
            discardSeedAsset(of: target)
            return
        }
        if document != nil, isDirty {
            if let old = pendingSwitch { discardSeedAsset(of: old) }
            pendingSwitch = target
            return
        }
        perform(target)
    }
    private func loadRule(_ rule: Rule) {
        var opened = RuleDocument(rule: rule)
        let missing = resolveAssets(in: &opened)
        (document, baseline, baselineRule, isNew, validation) = (opened, opened, rule, false, nil)
        fetch(missing, for: opened.id)
    }
    private func perform(_ target: PendingSwitch) {
        guard !isBusy else { return }
        if case .rule(let id) = target, !model.rules.contains(where: { $0.id == id }) {
            pendingSwitch = nil
            return
        }
        close()
        switch target {
        case .rule(let id):
            if let rule = model.rules.first(where: { $0.id == id }) { loadRule(rule) }
        case .new(let groupID):
            let opened = RuleDocument(startingIn: groupID.flatMap { g in model.groups.contains { $0.id == g } ? g : nil })
            (document, baseline, isNew) = (opened, opened, true)
        case .seed(let draft):
            var opened = RuleDocument.seed(from: draft, limits: model.limits)
            opened.groupID = nil
            (document, baseline, isNew) = (opened, opened, true)
            if let asset = draft.mapLocal.asset, opened.actions.contains(where: { $0.file.asset?.id == asset.id }),
                !model.rules.referencedAssetIDs.contains(asset.id)
            {
                sessionImports.insert(asset.id)
                sessionAssets[asset.id] = asset
            }
        }
    }
    public func resolvePendingSwitch(_ choice: PendingChoice) async {
        guard let target = pendingSwitch else { return }
        switch choice {
        case .cancel:
            pendingSwitch = nil
            discardSeedAsset(of: target)
        case .discard: perform(target)
        case .save:
            if isDirty { guard await save() == .saved, pendingSwitch == target else { return } }
            perform(target)
        }
    }
    private func discardSeedAsset(of target: PendingSwitch) {
        guard case .seed(let draft) = target, let asset = draft.mapLocal.asset, !sessionImports.contains(asset.id),
            !model.rules.referencedAssetIDs.contains(asset.id),
            document?.actions.contains(where: { $0.file.asset?.id == asset.id }) != true
        else { return }
        scheduleDiscard([asset.id])
    }
    public func closeDecision() -> CloseDecision {
        reconcile()
        guard var current = document, isDirty else { return .closeNow }
        if current.name.trimmedLines.isEmpty { current.name = RuleEditorWindowPresentation.autoName() }
        return current.validate(limits: model.limits).rule == nil ? .askDiscardOnly : .askSave(name: current.name)
    }
    public func discard() { if !isBusy { close() } }
    private func close() {
        scheduleDiscard(sessionImports.subtracting(model.rules.referencedAssetIDs))
        (sessionImports, sessionAssets, suggestedTypes) = ([], [:], [:])
        (document, baseline, baselineRule, isNew, validation, pendingSwitch, importState) = (nil, nil, nil, false, nil, nil, .idle)
    }
    public func reconcile() {
        guard var current = document, model.loadState == .loaded else { return }
        let groupExists = { (id: UUID?) in id == nil || self.model.groups.contains { $0.id == id } }
        if isNew {
            guard !groupExists(current.groupID) else { return }
            current.groupID = nil
            baseline?.groupID = nil
            document = current
            return
        }
        guard let saved = model.rules.first(where: { $0.id == current.id }) else {
            if !groupExists(current.groupID) { current.groupID = nil }
            (isNew, baseline, baselineRule, document) = (true, nil, nil, current)
            return
        }
        guard var base = baseline, var old = baselineRule else { return }
        if saved.enabled != old.enabled { (current.enabled, base.enabled, old.enabled) = (saved.enabled, saved.enabled, saved.enabled) }
        if saved.order != old.order { (current.order, base.order, old.order) = (saved.order, saved.order, saved.order) }
        if saved.groupID != old.groupID {
            if current.groupID == base.groupID { current.groupID = saved.groupID }
            (base.groupID, old.groupID) = (saved.groupID, saved.groupID)
        }
        if !groupExists(current.groupID) { current.groupID = saved.groupID }
        (document, baseline, baselineRule) = (current, base, old)
    }
    public func keepMyVersion() {
        reconcile()
        if let saved = model.rules.first(where: { $0.id == document?.id }) { baselineRule = saved }
    }
    public func reloadSaved() {
        reconcile()
        if let saved = model.rules.first(where: { $0.id == document?.id }) { loadRule(saved) }
    }
    public func update(_ edit: (inout RuleDocument) -> Void) {
        reconcile()
        guard !isBusy, var changed = document else { return }
        let id = changed.id
        edit(&changed)
        changed.id = id
        document = changed
        if validation != nil { validation = changed.validate(limits: model.limits) }
    }
    @discardableResult public func save(confirmed: Bool = false) async -> SaveResult {
        reconcile()
        guard !isBusy, importState != .importing else { return .busy }
        guard var saving = document else { return .invalid }
        if hasExternalChange { return .failed(.conflict) }
        if saving.name.trimmedLines.isEmpty { saving.name = RuleEditorWindowPresentation.autoName() }
        let verdict = saving.validate(limits: model.limits)
        guard var rule = verdict.rule else {
            validation = verdict
            return .invalid
        }
        if validation != nil { validation = verdict }
        if !confirmed, !verdict.confirmations.isEmpty { return .needsConfirmation(verdict.confirmations) }
        if isNew {
            if model.rules.contains(where: { $0.id == saving.id }) || model.groups.contains(where: { $0.id == saving.id }) { return .failed(.invalidRule) }
            if let group = saving.groupID, !model.groups.contains(where: { $0.id == group }) { return .failed(.invalidRule) }
            if model.rules.count >= model.limits.ruleCount { return .failed(.configurationTooLarge) }
        }
        guard model.loadState == .loaded else { return .failed(.notLoaded) }
        guard model.conflict == nil else { return .failed(.conflict) }
        guard model.canMutate else { return .busy }
        if rule.enabled, rule.containsBreakpoint, !model.liveBreakpoints { (rule.enabled, saving.enabled) = (false, false) }
        isBusy = true
        defer { isBusy = false }
        model.error = nil
        let written = isNew ? await model.commitNewRule(rule, inParent: rule.groupID) : await model.commitEditedRule(rule)
        guard written, let stored = model.rules.first(where: { $0.id == rule.id }) else {
            return .failed(model.error ?? (model.conflict != nil ? .conflict : .invalidRule))
        }
        guard document?.id == saving.id else { return .saved }
        (saving.order, saving.groupID, saving.enabled) = (stored.order, stored.groupID, stored.enabled)
        (document, baseline, baselineRule, isNew, validation) = (saving, saving, stored, false, nil)
        let unused = sessionImports.subtracting(model.rules.referencedAssetIDs.union(Self.heldAssets(in: saving)))
        sessionImports.subtract(unused)
        scheduleDiscard(unused)
        return .saved
    }
    @discardableResult private func runActionImport<T>(
        forAction id: UUID, work: () async throws -> T, onError: (any Error) -> RulesEditorModel.ImportState,
        onStale: (T) -> Void = { _ in }, apply: (T, inout ActionDraft, inout RuleDocument) -> Void
    ) async -> Bool {
        reconcile()
        guard let docID = document?.id, document?.actions.contains(where: { $0.id == id }) == true, !isBusy, importState != .importing else { return false }
        importState = .importing
        let value: T
        do { value = try await work() } catch {
            importState = onError(error)
            return false
        }
        guard document?.id == docID, var changed = document, let index = changed.actions.firstIndex(where: { $0.id == id }) else {
            importState = .idle
            onStale(value)
            return false
        }
        var card = changed.actions[index]
        apply(value, &card, &changed)
        changed.actions[index] = card
        (document, importState) = (changed, .idle)
        if validation != nil { validation = changed.validate(limits: model.limits) }
        return true
    }
    public func importFile(_ url: URL, forAction id: UUID) async { _ = await importFileReportingSuccess(url, forAction: id) }
    private func importFileReportingSuccess(_ url: URL, forAction id: UUID) async -> Bool {
        await runActionImport(
            forAction: id,
            work: { try await model.importManagedFile(from: url) },
            onError: { error in
                let code = (error as? OwnedFileError)?.code ?? .ioFailure
                return (code == .cancelled || error is CancellationError) ? .idle : .failed(.importFailed(code))
            },
            onStale: { scheduleDiscard([$0.id]) }
        ) { asset, card, changed in
            let previous = card.file.asset
            card.file.asset = asset
            suggestContentType(for: url.lastPathComponent, in: &card)
            sessionImports.insert(asset.id)
            sessionAssets[asset.id] = asset
            if let previous, previous.id != asset.id, sessionImports.contains(previous.id),
                !Self.heldAssets(in: changed).contains(previous.id), !model.rules.referencedAssetIDs.contains(previous.id)
            {
                sessionImports.remove(previous.id)
                scheduleDiscard([previous.id])
            }
        }
    }
    public func convertMagicStringToReturnFile(forAction id: UUID) async {
        reconcile()
        guard let card = document?.actions.first(where: { $0.id == id }), let url = card.magicStringFileURL(),
            await importFileReportingSuccess(url, forAction: id)
        else { return }
        update { $0.changeType(of: id, to: .returnFile) }
    }
    public func chooseDirectory(_ url: URL, forAction id: UUID) async {
        await runActionImport(
            forAction: id,
            work: { try await model.makeDirectoryBookmark(for: url) },
            onError: { _ in .failed(.directoryFailed) }
        ) { bookmark, card, _ in
            card.directory.bookmark = bookmark
            card.directory.displayName = url.lastPathComponent
        }
    }
    private func suggestContentType(for name: String, in card: inout ActionDraft) {
        let type = RulesEditorModel.contentType(for: name)
        if let suggested = suggestedTypes[card.id], let index = card.file.headers.firstIndex(of: suggested) {
            card.file.headers[index].value = type
            suggestedTypes[card.id] = card.file.headers[index]
        } else if !card.file.headers.contains(where: { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }) {
            let row = HeaderFieldRow(name: "Content-Type", value: type)
            card.file.headers.insert(row, at: 0)
            suggestedTypes[card.id] = row
        }
    }
    private static func heldAssets(in document: RuleDocument) -> Set<UUID> {
        Set(document.actions.flatMap { [$0.file.asset?.id].compactMap { $0 } + Array($0.referencedAssetIDs()) })
    }
    private func resolveAssets(in document: inout RuleDocument) -> Set<UUID> {
        var missing: Set<UUID> = []
        for i in document.actions.indices {
            guard let ph = document.actions[i].file.asset, ph.displayName.isEmpty, ph.size == 0 else { continue }
            if let real = model.knownAssets[ph.id] ?? sessionAssets[ph.id] { document.actions[i].file.asset = real } else { missing.insert(ph.id) }
        }
        return missing
    }
    private func fetch(_ ids: Set<UUID>, for documentID: UUID) {
        guard !ids.isEmpty else { return }
        let lookup = model.client.asset
        Task { @MainActor in
            for id in ids {
                guard let asset = await lookup(id), document?.id == documentID else { continue }
                sessionAssets[id] = asset
                func apply(_ target: inout RuleDocument?) {
                    guard var changed = target else { return }
                    for i in changed.actions.indices where changed.actions[i].file.asset?.id == id { changed.actions[i].file.asset = asset }
                    target = changed
                }
                apply(&document)
                apply(&baseline)
            }
        }
    }
    private func scheduleDiscard(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let (previous, model) = (cleanup, self.model)
        cleanup = Task { @MainActor in
            await previous?.value
            await model.discardManagedAssets(ids)
        }
    }
    func settled() async { await cleanup?.value }
}

@MainActor public final class RuleCardNumbering {
    private struct Entry {
        var revision: UInt64
        var firstCards: [Int]
        var lastCards: [Int]
    }
    private static let stopCodes: Set<RuleOutcomeCode> = [.finalStop, .skippedAfterFinal]
    private var entries: [UUID: Entry] = [:]
    private var latestRevision: UInt64 = 0
    var cachedRuleCount: Int { entries.count }
    private(set) var builds = 0
    public init() {}
    public func index(rule: Rule?, revision: UInt64, stored: Int, code: RuleOutcomeCode) -> Int? {
        if revision > latestRevision {
            latestRevision = revision
            entries = entries.filter { $0.value.revision == revision }
        }
        guard let rule else { return nil }
        let entry: Entry
        if let cached = entries[rule.id], cached.revision == revision {
            entry = cached
        } else {
            let doc = RuleDocument(rule: rule)
            builds += 1
            entry = Entry(revision: revision, firstCards: doc.storedActionOwners(), lastCards: doc.storedActionLastCards())
            entries[rule.id] = entry
        }
        let cards = Self.stopCodes.contains(code) ? entry.lastCards : entry.firstCards
        return cards.indices.contains(stored) ? cards[stored] : nil
    }
}
