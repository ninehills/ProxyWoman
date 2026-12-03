import FlowStore
import Foundation
import Localization
import Observation
import RulesEngine
import UniformTypeIdentifiers
import os

private let packLog = Logger(subsystem: "ProxyWoman", category: "RulesPack")

public struct RulesRepositoryClient: Sendable {
    public var load: @Sendable () async throws -> RuleSnapshot
    public var save: @Sendable (_ groups: [RuleGroup], _ rules: [Rule], _ expectedRevision: UInt64) async throws -> RuleSnapshot
    public var reset: @Sendable () async throws -> RuleConfigurationReset
    public var importFile: @Sendable (_ source: URL, _ displayName: String) async throws -> ManagedAsset
    public var discardImports: @Sendable (Set<UUID>) async -> Void
    public var asset: @Sendable (UUID) async -> ManagedAsset?
    public var importStream: @Sendable (_ expectedSize: Int64, _ displayName: String, _ read: @escaping @Sendable (_ offset: Int64, _ maxBytes: Int) async throws -> Data) async throws -> ManagedAsset
    public var published: @Sendable () -> RuleSnapshot
    public var acknowledgeNotice: @Sendable () async throws -> RuleSnapshot
    public var installTemplates: @Sendable (_ set: DefaultTemplateSet, _ legacy: LegacyTemplateTexts?, _ expectedRevision: UInt64) async throws -> RuleSnapshot
    public static func live(repository: RuleRepository, assets: ManagedAssetStore) -> Self {
        Self(
            load: { try await repository.load() },
            save: { try await repository.save(groups: $0, rules: $1, expectedRevision: $2) },
            reset: { try await repository.resetUnreadableConfiguration() },
            importFile: { try await assets.importFile($0, displayName: $1) },
            discardImports: { await assets.discardImports($0) },
            asset: { await assets.asset($0) },
            importStream: { try await assets.importStream(expectedSize: $0, displayName: $1, read: $2) },
            published: { repository.provider.current() },
            acknowledgeNotice: { try await repository.acknowledgeMigrationNotice() },
            installTemplates: { try await repository.installDefaultTemplates($0, legacy: $1, expectedRevision: $2) })
    }
}

public struct ScopedFileAccess: Sendable {
    public var start: @Sendable (URL) -> Bool
    public var stop: @Sendable (URL) -> Void
    public static let securityScoped = ScopedFileAccess(start: { $0.startAccessingSecurityScopedResource() }, stop: { $0.stopAccessingSecurityScopedResource() })
    public func withAccess<T: Sendable>(to url: URL, _ body: @Sendable () async throws -> T) async throws -> T {
        let started = start(url)
        defer { if started { stop(url) } }
        return try await body()
    }
}

public struct DirectoryBookmarking: Sendable {
    public var make: @Sendable (_ directory: URL) throws -> Data
    public static let live = DirectoryBookmarking(make: { try DirectoryBookmark.make(for: $0) })
}

public enum RulesEditorError: Equatable, Sendable {
    case conflict, unavailable(RuleConfigurationProblem), notLoaded, loadFailed, invalidRule, unknownAsset
    case configurationTooLarge, revisionExhausted
    case storage(OwnedFileError.Code), backupFailed(OwnedFileError.Code), importFailed(OwnedFileError.Code)
    case directoryFailed, breakpointsUnavailable
    private static let importCodes: Set<OwnedFileError.Code> = [.notRegularFile, .fileTooLarge, .capacityExceeded, .insufficientDiskSpace, .sourceChanged]
    public var localizationKey: String {
        switch self {
        case .conflict, .notLoaded, .loadFailed, .invalidRule, .unknownAsset, .configurationTooLarge, .revisionExhausted, .breakpointsUnavailable:
            "rules.error.\(self)"
        case .directoryFailed: "rules.error.directory"
        case .unavailable(let p): "rules.error.unavailable.\(p.rawValue)"
        case .storage(let c): c == .insufficientDiskSpace ? "rules.error.storage.diskFull" : "rules.error.storage"
        case .backupFailed(.insufficientDiskSpace): "rules.error.backup.diskFull"
        case .backupFailed(.notRegularFile): "rules.error.backup.notRegularFile"
        case .backupFailed: "rules.error.backup"
        case .importFailed(let c): Self.importCodes.contains(c) ? "rules.error.import.\(c.rawValue)" : "rules.error.import"
        }
    }
    public func message(localizer: Localizer = L10n.localizer) -> String { localizer.string(localizationKey) }
    init(_ error: any Error) {
        switch error {
        case let error as RuleRepositoryError:
            self = switch error {
            case .conflict: .conflict
            case .unavailable(let p): .unavailable(p)
            case .notLoaded: .notLoaded
            case .invalidRule: .invalidRule
            case .unknownAsset: .unknownAsset
            case .configurationTooLarge: .configurationTooLarge
            case .revisionExhausted: .revisionExhausted
            case .storage(let e): .storage(e.code)
            case .configurationReadable: .loadFailed
            case .backupFailed(let e): .backupFailed(e.code)
            }
        case let error as OwnedFileError: self = error.code == .unknownAsset ? .unknownAsset : .storage(error.code)
        default: self = .loadFailed
        }
    }
}

public enum ExternalRuleOutcome: Equatable, Sendable {
    case saved(id: UUID, enabled: Bool, revision: UInt64), invalid([RuleDraftField: RuleDraftIssue])
    case notFound, busy, beingEdited, ruleIsEnabled, conflict, breakpointsUnavailable
}

@MainActor @Observable public final class RulesEditorModel {
    public enum LoadState: Equatable, Sendable { case notLoaded, loading, loaded, unavailable(RuleConfigurationProblem), failed }
    public enum ImportState: Equatable, Sendable { case idle, importing, failed(RulesEditorError) }
    public private(set) var loadState: LoadState = .notLoaded
    public private(set) var rules: [Rule] = []
    public private(set) var groups: [RuleGroup] = []
    public private(set) var revision: UInt64 = 0
    public private(set) var migrationNotice: MigrationNotice?
    public private(set) var isUpgradeNoticeReopened = false
    public private(set) var draft: RuleEditorDraft?
    public internal(set) var error: RulesEditorError?
    public private(set) var conflict: RuleSnapshot?
    public internal(set) var isBusy = false
    public private(set) var importState: ImportState = .idle
    public private(set) var mockImportProgress: (done: Int64, total: Int64)?
    public private(set) var lastBackupName: String?
    public private(set) var didReset = false
    public private(set) var knownAssets: [UUID: ManagedAsset] = [:]
    public let liveBreakpoints: Bool
    public let limits: RulesLimits
    @ObservationIgnored let client: RulesRepositoryClient
    @ObservationIgnored let fileAccess: ScopedFileAccess
    @ObservationIgnored let directoryBookmarking: DirectoryBookmarking
    @ObservationIgnored private let cardNumbering = RuleCardNumbering()
    @ObservationIgnored var templateInstallAttempted = false
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var sessionImports: Set<UUID> = []
    @ObservationIgnored private var importGeneration = 0
    @ObservationIgnored private var importTask: Task<ManagedAsset, any Error>?
    @ObservationIgnored private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored var isRuleBeingEdited: ((UUID) -> Bool)?
    public init(
        client: RulesRepositoryClient, limits: RulesLimits, liveBreakpoints: Bool = false,
        fileAccess: ScopedFileAccess = .securityScoped, directoryBookmarking: DirectoryBookmarking = .live
    ) {
        self.client = client
        self.limits = limits
        self.liveBreakpoints = liveBreakpoints
        self.fileAccess = fileAccess
        self.directoryBookmarking = directoryBookmarking
    }
    public convenience init(
        repository: RuleRepository, assets: ManagedAssetStore, limits: RulesLimits, liveBreakpoints: Bool = false, directoryBookmarking: DirectoryBookmarking = .live
    ) {
        self.init(client: .live(repository: repository, assets: assets), limits: limits, liveBreakpoints: liveBreakpoints, directoryBookmarking: directoryBookmarking)
    }
    public var tree: RuleTree { RuleTree(groups: groups, rules: rules) }
    public var canMutate: Bool { loadState == .loaded && !isBusy && conflict == nil }
    public var offersMigrationRetry: Bool { loadState == .unavailable(.migrationFailed) }
    public var offersReset: Bool { if case .unavailable(let p) = loadState { p.allowsReset } else { false } }
    public var hasUpgradeNotice: Bool { migrationNotice?.listsAffectedRules == true }
    public var hasUnreadUpgradeNotice: Bool { hasUpgradeNotice && migrationNotice?.acknowledged == false }
    public var showsUpgradeNotice: Bool { hasUnreadUpgradeNotice || (hasUpgradeNotice && isUpgradeNoticeReopened) }
    public var canAcknowledgeUpgradeNotice: Bool { hasUpgradeNotice && (migrationNotice?.acknowledged == true || canMutate) }
    public var upgradeNotice: UpgradeNoticePresentation? {
        guard showsUpgradeNotice else { return nil }
        let names = Dictionary(rules.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        return UpgradeNoticePresentation.make(notice: migrationNotice, ruleName: { names[$0] })
    }
    public func isReadOnly(_ id: UUID) -> Bool { rules.first { $0.id == id }.map { $0.oldEditorForm == nil } ?? false }
    public var mockImportProgressText: String? {
        mockImportProgress.map { L10n.format("rules.mock.importing", Formatting.size(Int(clamping: $0.done)), Formatting.size(Int(clamping: $0.total))) }
    }
    public var reusableAssets: [ManagedAsset] {
        let referenced = rules.referencedAssetIDs
        return knownAssets.values.filter { referenced.contains($0.id) }.sorted { ($0.importedAt, $0.id.uuidString) > ($1.importedAt, $1.id.uuidString) }
    }
    public func outcomeCardIndex(rule id: UUID, stored: Int, code: RuleOutcomeCode) -> Int? {
        cardNumbering.index(rule: rules.first { $0.id == id }, revision: revision, stored: stored, code: code)
    }
    public func load() async {
        if let loadTask {
            await loadTask.value
            return
        }
        let task = Task { @MainActor in await self.performLoad() }
        loadTask = task
        await task.value
    }
    public func loadIfNeeded() async { await load() }
    public func retryMigration() async {
        guard offersMigrationRetry, !isBusy else { return }
        (loadTask, error) = (nil, nil)
        await load()
    }
    private func performLoad() async {
        loadState = .loading
        do {
            apply(try await client.load())
            loadState = .loaded
            await refreshAssets()
        } catch RuleRepositoryError.unavailable(let problem) {
            apply(client.published())
            loadState = .unavailable(problem)
        } catch {
            apply(client.published())
            (loadState, self.error) = (.failed, .loadFailed)
        }
    }
    @discardableResult public func resetUnavailableConfiguration() async -> Bool {
        guard offersReset, !isBusy else { return false }
        isBusy = true
        defer { endBusy() }
        do {
            let reset = try await client.reset()
            apply(reset.snapshot)
            (lastBackupName, didReset, loadState, error) = (reset.backupName, true, .loaded, nil)
            return true
        } catch {
            self.error = RulesEditorError(error)
            return false
        }
    }
    public func acknowledgeUpgradeNotice() async {
        guard let notice = migrationNotice, notice.listsAffectedRules else { return }
        if notice.acknowledged {
            isUpgradeNoticeReopened = false
            return
        }
        guard canMutate else { return }
        isBusy = true
        defer { endBusy() }
        do {
            migrationNotice = try await client.acknowledgeNotice().migrationNotice
            (isUpgradeNoticeReopened, error) = (false, nil)
        } catch {
            self.error = RulesEditorError(error)
        }
    }
    public func reopenUpgradeNotice() { if hasUpgradeNotice { isUpgradeNoticeReopened = true } }
    public func discardChanges() {
        guard !isBusy else { return }
        rebaseOnLatest()
        (error, draft) = (nil, nil)
        discardSessionImports()
    }
    public func rebaseOnLatest() {
        guard let conflict, !isBusy else { return }
        (self.conflict, error) = (nil, nil)
        apply(conflict)
        Task { await refreshAssets() }
    }
    public func dismissError() { error = nil }
    public func dismissResetNotice() { (lastBackupName, didReset) = (nil, false) }
    public func beginMockDraft(
        from flow: Flow, acquireBody: BodyLeaseAcquirer?, deliver: (@MainActor (RuleEditorDraft) -> Void)? = nil
    ) async -> MockBlockReason? {
        guard canMutate else { return nil }
        let source: ResponseMockSource
        switch ResponseMockExtractor.extract(from: flow, limits: limits) {
        case .failure(let reason): return reason
        case .success(let extracted): source = extracted
        }
        cancelMockImport()
        let generation = importGeneration
        (error, importState, mockImportProgress) = (nil, .importing, (0, source.size))
        let client = self.client
        let progress: @Sendable (Int64) async -> Void = { [weak self] done in await self?.setMockImportProgress(done: done, total: source.size, generation: generation) }
        let task = Task { () throws -> ManagedAsset in
            guard let body = source.body else { return try await client.importStream(0, source.displayName) { _, _ in Data() } }
            guard let acquireBody else { throw OwnedFileError(.ioFailure) }
            let lease = try acquireBody(body.ref)
            defer { lease.cancel() }
            return try await client.importStream(source.size, source.displayName, ResponseMockDraft.reader(lease: lease, slice: body, progress: progress))
        }
        importTask = task
        let result = await task.result
        if isBusy { await waitUntilIdle() }
        guard generation == importGeneration else {
            if case .success(let asset) = result { await client.discardImports([asset.id]) }
            return nil
        }
        (importTask, importState, mockImportProgress) = (nil, .idle, nil)
        switch result {
        case .success(let asset):
            let made = ResponseMockDraft.make(from: flow, source: source, asset: asset)
            if let deliver { deliver(made) }
            else {
                discardSessionImports()
                draft = made
                sessionImports.insert(asset.id)
            }
        case .failure(let failure):
            if (failure as? OwnedFileError)?.code != .cancelled, !(failure is CancellationError) {
                error = .importFailed((failure as? OwnedFileError)?.code ?? .ioFailure)
            }
        }
        return nil
    }
    public func cancelMockImport() {
        importGeneration += 1
        importTask?.cancel()
        (importTask, importState, mockImportProgress) = (nil, .idle, nil)
    }
    private func setMockImportProgress(done: Int64, total: Int64, generation: Int) {
        if generation == importGeneration, importState == .importing { mockImportProgress = (done, total) }
    }
    @discardableResult public func save() async -> Bool {
        guard canMutate, importState != .importing, let current = draft,
            var rule = RuleDocument.seed(from: current, limits: limits).validate(limits: limits).rule
        else { return false }
        if rule.containsBreakpoint, !liveBreakpoints { rule.enabled = false }
        var next = rules
        if let index = next.firstIndex(where: { $0.id == rule.id }) { next[index] = rule.replacing(next[index]) } else { next.append(rule) }
        guard await commit(next) else { return false }
        if let asset = current.mapLocal.asset { knownAssets[asset.id] = asset }
        discardSessionImports()
        return true
    }
    static func contentType(for name: String) -> String {
        UTType(filenameExtension: (name as NSString).pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    }
    @discardableResult public func setEnabled(id: UUID, enabled: Bool) async -> Bool {
        guard canMutate, let index = rules.firstIndex(where: { $0.id == id }) else { return false }
        if enabled, rules[index].containsBreakpoint, !liveBreakpoints {
            error = .breakpointsUnavailable
            return false
        }
        var next = rules
        next[index].enabled = enabled
        return await commit(next)
    }
    @discardableResult public func delete(id: UUID) async -> Bool {
        canMutate && rules.contains { $0.id == id } ? await commit(rules.filter { $0.id != id }) : false
    }
    private func validateStructure(groups nextGroups: [RuleGroup], rules nextRules: [Rule]) -> Bool {
        do {
            try RuleSnapshot(revision: revision, groups: nextGroups, rules: nextRules)
                .validateStructure(limits: limits, enforcingRuleCount: nextRules.count > max(limits.ruleCount, rules.count))
            return true
        } catch let failure as RuleValidationError {
            error = failure.code == .tooManyRules ? .configurationTooLarge : .invalidRule
            return false
        } catch {
            self.error = .invalidRule
            return false
        }
    }
    @discardableResult public func apply(_ tree: RuleTree) async -> Bool {
        guard canMutate else { return false }
        let tree = tree.normalized()
        return validateStructure(groups: tree.groups, rules: tree.rules) ? await commit(tree.rules, groups: tree.groups) : false
    }
    @discardableResult public func addGroup(name: String, inParent parent: UUID?) async -> UUID? {
        guard canMutate else { return nil }
        var next = tree
        guard let id = next.addGroup(name: name, inParent: parent, at: 0, limits: limits) else {
            error = .invalidRule
            return nil
        }
        return await apply(next) ? id : nil
    }
    private func mutateGroup(_ id: UUID, _ edit: (inout RuleGroup) -> Void) async -> Bool {
        var next = tree
        guard canMutate, let index = next.groups.firstIndex(where: { $0.id == id }) else { return false }
        edit(&next.groups[index])
        return await apply(next)
    }
    @discardableResult public func renameGroup(id: UUID, name: String) async -> Bool { await mutateGroup(id) { $0.name = name } }
    @discardableResult public func setGroupEnabled(id: UUID, enabled: Bool) async -> Bool { await mutateGroup(id) { $0.enabled = enabled } }
    @discardableResult public func moveItems(_ ids: [UUID], toParent: UUID?, at index: Int) async -> Bool {
        var next = tree
        return canMutate && next.move(ids, toParent: toParent, at: index, limits: limits) == .allowed ? await apply(next) : false
    }
    @discardableResult public func moveItem(_ id: UUID, by delta: Int) async -> Bool {
        var next = tree
        return canMutate && next.moveStep(id, by: delta) ? await apply(next) : false
    }
    @discardableResult public func duplicateItem(_ id: UUID) async -> Bool {
        guard canMutate else { return false }
        guard let copy = tree.duplicating(id, limits: limits) else {
            error = .configurationTooLarge
            return false
        }
        return await apply(copy.tree)
    }
    @discardableResult public func deleteItems(_ ids: [UUID]) async -> Bool {
        guard canMutate else { return false }
        let removal = tree.removing(ids)
        return removal.removedRules + removal.removedGroups > 0 ? await apply(removal.tree) : false
    }
    @discardableResult public func commitNewRule(_ rule: Rule, inParent parent: UUID?) async -> Bool {
        guard canMutate, !refusesBreakpoint(rule) else { return false }
        guard !rules.contains(where: { $0.id == rule.id }), !groups.contains(where: { $0.id == rule.id }),
            parent == nil || groups.contains(where: { $0.id == parent })
        else {
            error = .invalidRule
            return false
        }
        var next = tree
        next.insertRule(rule, inParent: parent, at: 0)
        return await apply(next)
    }
    @discardableResult public func commitEditedRule(_ rule: Rule) async -> Bool {
        guard canMutate, let old = rules.first(where: { $0.id == rule.id }), !refusesBreakpoint(rule) else { return false }
        guard rule.groupID == nil || groups.contains(where: { $0.id == rule.groupID }) else {
            error = .invalidRule
            return false
        }
        var next = tree
        if old.groupID == rule.groupID {
            var kept = rule
            kept.order = old.order
            guard let index = next.rules.firstIndex(where: { $0.id == rule.id }) else { return false }
            next.rules[index] = kept
        } else {
            next = next.removing([rule.id]).tree
            next.insertRule(rule, inParent: rule.groupID, at: 0)
        }
        return await apply(next)
    }
    @discardableResult public func setNote(ruleID: UUID, note: String) async -> Bool {
        guard var rule = rules.first(where: { $0.id == ruleID }), !isReadOnly(ruleID) else { return false }
        rule.note = note.trimmedLines.nilIfEmpty
        return await commitEditedRule(rule)
    }
    private func refusesBreakpoint(_ rule: Rule) -> Bool {
        guard rule.enabled, rule.containsBreakpoint, !liveBreakpoints else { return false }
        error = .breakpointsUnavailable
        return true
    }
    public func importManagedFile(from source: URL) async throws -> ManagedAsset {
        let (client, name) = (self.client, source.lastPathComponent)
        return try await fileAccess.withAccess(to: source) { try await client.importFile(source, name) }
    }
    public func makeDirectoryBookmark(for url: URL) async throws -> Data {
        let bookmarking = directoryBookmarking
        return try await fileAccess.withAccess(to: url) { try bookmarking.make(url) }
    }
    public func discardManagedAssets(_ ids: Set<UUID>) async { if !ids.isEmpty { await client.discardImports(ids) } }
    public func exportPack(ids: Set<UUID>?, client packClient: RulePackClient) async throws -> RulePackExport {
        guard loadState == .loaded else { throw RulePackError.nothingToExport }
        return try await packClient.export(ids, groups, rules)
    }
    func commitImport(_ plan: RulePackImportPlan) async -> Bool {
        guard loadState == .loaded, conflict == nil else {
            error = loadState == .loaded ? .conflict : .notLoaded
            return false
        }
        guard validateStructure(groups: plan.groups, rules: plan.rules), await commit(plan.rules, groups: plan.groups) else { return false }
        await refreshAssets()
        return true
    }
    public func installTemplatesIfNeeded(presentation: DefaultTemplatePresentation = DefaultTemplatePresentation()) async {
        guard loadState == .loaded, canMutate, !templateInstallAttempted else { return }
        templateInstallAttempted = true
        let set = presentation.templateSet()
        guard (client.published().templatesVersion ?? 0) < set.version else { return }
        isBusy = true
        defer { endBusy() }
        do {
            let installed: RuleSnapshot
            do { installed = try await client.installTemplates(set, presentation.legacy, revision) }
            catch RuleRepositoryError.conflict(let current) {
                if (current.templatesVersion ?? 0) >= set.version {
                    apply(current)
                    return
                }
                installed = try await client.installTemplates(set, presentation.legacy, current.revision)
            }
            apply(installed)
            await refreshAssets()
        } catch {
            packLog.error("Template install skipped this launch: \(String(describing: type(of: error)), privacy: .public)")
        }
    }
    public func relocalizeTemplates(current: DefaultTemplatePresentation = DefaultTemplatePresentation(), others: [DefaultTemplatePresentation]) async {
        guard canMutate else { return }
        var changed = false
        func relocalize<T>(_ items: [T], map: [UUID: (String, Set<String>)], id: (T) -> UUID, name: WritableKeyPath<T, String>) -> [T] {
            items.map { item in
                guard let (cur, alt) = map[id(item)], item[keyPath: name] != cur, alt.contains(item[keyPath: name]) else { return item }
                changed = true
                var copy = item
                copy[keyPath: name] = cur
                return copy
            }
        }
        let groupMap = Dictionary(uniqueKeysWithValues: DefaultTemplateGroupKey.allCases.map { k in (DefaultTemplateCatalog.groupID(k), (current.groupName(k), Set(others.map { $0.groupName(k) }))) })
        let ruleMap = Dictionary(uniqueKeysWithValues: DefaultTemplateRuleKey.allCases.map { k in (DefaultTemplateCatalog.ruleID(k), (current.ruleName(k), Set(others.map { $0.ruleName(k) }))) })
        let newGroups = relocalize(groups, map: groupMap, id: \.id, name: \.name)
        let newRules = relocalize(rules, map: ruleMap, id: \.id, name: \.name)
        if changed, !(await commit(newRules, groups: newGroups)) { packLog.error("Template names were not relocalized this launch") }
    }
    @discardableResult public func commitExternal(rule external: Rule, isNew: Bool, allowEnabledRule: Bool) async -> ExternalRuleOutcome {
        guard canMutate else { return conflict != nil ? .conflict : .busy }
        let index = rules.firstIndex { $0.id == external.id }
        switch (isNew, index) {
        case (true, .some): return .conflict
        case (false, .none): return .notFound
        case (false, .some(let i)):
            if isRuleBeingEdited?(external.id) == true { return .beingEdited }
            if rules[i].enabled && !allowEnabledRule { return .ruleIsEnabled }
        case (true, .none): break
        }
        var rule = external
        if rule.containsBreakpoint, !liveBreakpoints { rule.enabled = false }
        rule.order = index.map { rules[$0].order } ?? rules.count
        do { try rule.validate(limits: limits) }
        catch let err as RuleValidationError { return .invalid([.name: RuleDraftIssue(err)]) }
        catch { return .invalid([.name: .headerInvalid]) }
        var next = rules
        if let index {
            rule = rule.replacing(rules[index])
            next[index] = rule
        } else {
            next.append(rule)
        }
        return await commit(next) ? savedOutcome(for: rule.id) : (conflict != nil ? .conflict : .busy)
    }
    @discardableResult public func setEnabledExternal(id: UUID, enabled: Bool) async -> ExternalRuleOutcome {
        guard canMutate else { return conflict != nil ? .conflict : .busy }
        guard let index = rules.firstIndex(where: { $0.id == id }) else { return .notFound }
        if isRuleBeingEdited?(id) == true { return .beingEdited }
        if enabled, rules[index].containsBreakpoint, !liveBreakpoints { return .breakpointsUnavailable }
        guard rules[index].enabled != enabled else { return savedOutcome(for: id) }
        var next = rules
        next[index].enabled = enabled
        return await commit(next) ? savedOutcome(for: id) : (conflict != nil ? .conflict : .busy)
    }
    private func savedOutcome(for id: UUID) -> ExternalRuleOutcome { .saved(id: id, enabled: rules.first { $0.id == id }?.enabled ?? false, revision: revision) }
    func endBusy() {
        isBusy = false
        let waiters = idleWaiters
        idleWaiters = []
        waiters.forEach { $0.resume() }
    }
    private func waitUntilIdle() async { while isBusy { await withCheckedContinuation { idleWaiters.append($0) } } }
    func commit(_ next: [Rule], groups newGroups: [RuleGroup]? = nil) async -> Bool {
        let heldByCaller = isBusy
        isBusy = true
        defer { if !heldByCaller { endBusy() } }
        do {
            apply(try await client.save(newGroups ?? groups, newGroups == nil ? numbered(next) : next, revision))
            error = nil
            return true
        } catch RuleRepositoryError.conflict {
            (conflict, error) = (client.published(), .conflict)
            return false
        } catch {
            self.error = RulesEditorError(error)
            return false
        }
    }
    func apply(_ snapshot: RuleSnapshot) {
        rules = RuleTree(groups: snapshot.groups, rules: snapshot.rules).normalized().rules
        groups = snapshot.groups
        revision = snapshot.revision
        migrationNotice = snapshot.migrationNotice
    }
    private func numbered(_ rules: [Rule]) -> [Rule] {
        var result = rules
        let saved = Set(self.rules.map(\.id))
        for parent in Set(rules.map(\.groupID)) {
            let indices = result.indices.filter { result[$0].groupID == parent }
            let groupNumbers = groups.filter { $0.parentID == parent }.map(\.order)
            guard !groupNumbers.isEmpty else {
                for (position, index) in indices.enumerated() { result[index].order = position }
                continue
            }
            var numbers = indices.filter { saved.contains(result[$0].id) }.map { result[$0].order }.sorted()
            var next = (numbers + groupNumbers).max().map { $0 + 1 } ?? 0
            for index in indices {
                if saved.contains(result[index].id) { result[index].order = numbers.removeFirst() }
                else {
                    result[index].order = next
                    next += 1
                }
            }
        }
        return result
    }
    func refreshAssets() async {
        for id in rules.referencedAssetIDs where knownAssets[id] == nil {
            if let asset = await client.asset(id) { knownAssets[id] = asset }
        }
    }
    private func discardSessionImports() {
        let unused = sessionImports.subtracting(rules.referencedAssetIDs)
        sessionImports = []
        guard !unused.isEmpty else { return }
        let client = self.client
        Task { await client.discardImports(unused) }
    }
}

extension Rule {
    public var containsBreakpoint: Bool { actions.contains { if case .breakpoint = $0.kind { true } else { false } } }
    fileprivate func replacing(_ stored: Rule) -> Rule {
        var rule = self
        (rule.groupID, rule.note, rule.order) = (stored.groupID, stored.note, stored.order)
        if let old = stored.oldEditorForm, old == oldEditorForm { rule.conditions = stored.conditions }
        return rule
    }
}

@MainActor @Observable public final class GlobalRulesSwitch {
    public static let messageKeys = ["rules.globalSwitch.toggle", "rules.globalSwitch.onHelp", "rules.globalSwitch.offHelp", "rules.globalSwitch.offNotice"]
    public private(set) var isOn: Bool
    @ObservationIgnored private let provider: RuleSnapshotProvider
    @ObservationIgnored private let persist: @MainActor (Bool) -> Void
    public init(provider: RuleSnapshotProvider, initial: Bool, persist: @escaping @MainActor (Bool) -> Void) {
        self.provider = provider
        self.persist = persist
        provider.setEnabled(initial)
        isOn = provider.isEnabled
    }
    public func setOn(_ on: Bool) {
        let before = isOn
        provider.setEnabled(on)
        refresh()
        if isOn != before { persist(isOn) }
    }
    public func toggle() { setOn(!isOn) }
    public func refresh() { isOn = provider.isEnabled }
}

@MainActor @Observable public final class RuleHitsModel {
    public private(set) var counts: [UUID: Int] = [:]
    @ObservationIgnored private let count: @Sendable (UUID) -> Int
    @ObservationIgnored private let reset: @Sendable (UUID) -> Void
    public init(count: @escaping @Sendable (UUID) -> Int, reset: @escaping @Sendable (UUID) -> Void) {
        self.count = count
        self.reset = reset
    }
    public func refresh(ids: [UUID]) {
        let next = Dictionary(uniqueKeysWithValues: ids.map { ($0, count($0)) })
        if next != counts { counts = next }
    }
    public func total(for group: UUID, in tree: RuleTree) -> Int { tree.ruleIDs(inGroup: group).reduce(0) { $0 + (counts[$1] ?? 0) } }
    public func clearAll(ids: [UUID]) {
        ids.forEach(reset)
        counts = Dictionary(uniqueKeysWithValues: ids.map { ($0, 0) })
    }
}

@MainActor @Observable public final class PatternHealthMonitor {
    public private(set) var revision = 0
    @ObservationIgnored private let cache: PatternCache
    public init(cache: PatternCache = .shared) {
        self.cache = cache
        cache.addDisableObserver { [weak self] in Task { @MainActor in self?.revision += 1 } }
    }
    public func isDisabled(_ matcher: RuleMatcher) -> Bool {
        _ = revision
        return matcher.hasDisabledPattern(in: cache)
    }
    public func isDisabled(_ rule: Rule) -> Bool {
        _ = revision
        return rule.conditions.rows.contains { $0.legacyMatcher?.hasDisabledPattern(in: cache) ?? false }
    }
}

@MainActor @Observable public final class RulesTabState {
    public var selection = Set<UUID>()
    public var pendingDeletion: [UUID]?
    public var noteEditing: UUID?
    public var renaming: UUID?
    public var collapsed = Set<UUID>()
    public var filter = ToolListFilter()
    public init() {}
    public func prune(to tree: RuleTree) {
        let known = Set(tree.rules.map(\.id)).union(tree.groups.map(\.id))
        selection.formIntersection(known)
        collapsed.formIntersection(known)
        pendingDeletion = pendingDeletion.flatMap { $0.filter(known.contains).isEmpty ? nil : $0.filter(known.contains) }
        if let id = noteEditing, !tree.rules.contains(where: { $0.id == id }) { noteEditing = nil }
        if let id = renaming, !known.contains(id) { renaming = nil }
    }
}
