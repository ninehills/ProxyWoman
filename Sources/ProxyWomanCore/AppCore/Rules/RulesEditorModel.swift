import Foundation
import Observation
import UniformTypeIdentifiers
import os
private let packLog = Logger(subsystem: "ProxyWoman", category: "RulesPack")
struct RulesRepositoryClient: Sendable {
  var load: @Sendable () async throws -> RuleSnapshot, save: @Sendable ([RuleGroup], [Rule], UInt64) async throws -> RuleSnapshot
  var reset: @Sendable () async throws -> RuleConfigurationReset, importFile: @Sendable (URL, String) async throws -> ManagedAsset
  var discardImports: @Sendable (Set<UUID>) async -> Void, asset: @Sendable (UUID) async -> ManagedAsset?
  var importStream: @Sendable (Int64, String, @escaping @Sendable (Int64, Int) async throws -> Data) async throws -> ManagedAsset
  var published: @Sendable () -> RuleSnapshot, acknowledgeNotice: @Sendable () async throws -> RuleSnapshot
  var installTemplates: @Sendable (DefaultTemplateSet, LegacyTemplateTexts?, UInt64) async throws -> RuleSnapshot
  static func live(repository r: RuleRepository, assets a: ManagedAssetStore) -> Self {
    .init(load: { try await r.load() }, save: { try await r.save(groups: $0, rules: $1, expectedRevision: $2) },
      reset: { try await r.resetUnreadableConfiguration() }, importFile: { try await a.importFile($0, displayName: $1) },
      discardImports: { await a.discardImports($0) }, asset: { await a.asset($0) },
      importStream: { try await a.importStream(expectedSize: $0, displayName: $1, read: $2) }, published: { r.provider.current() },
      acknowledgeNotice: { try await r.acknowledgeMigrationNotice() }, installTemplates: { try await r.installDefaultTemplates($0, legacy: $1, expectedRevision: $2) })
  }
}
struct ScopedFileAccess: Sendable {
  var start: @Sendable (URL) -> Bool, stop: @Sendable (URL) -> Void
  static let securityScoped = Self(start: { $0.startAccessingSecurityScopedResource() }, stop: { $0.stopAccessingSecurityScopedResource() })
  func withAccess<T: Sendable>(to u: URL, _ body: @Sendable () async throws -> T) async throws -> T {
    let s = start(u)
    defer { if s { stop(u) } }
    return try await body()
  }
}
struct DirectoryBookmarking: Sendable {
  var make: @Sendable (_ directory: URL) throws -> Data
  static let live = Self(make: { try DirectoryBookmark.make(for: $0) })
}
enum RulesEditorError: Equatable {
  case conflict, unavailable(RuleConfigurationProblem), notLoaded, loadFailed, invalidRule, unknownAsset
  case configurationTooLarge, revisionExhausted, directoryFailed, breakpointsUnavailable
  case storage(OwnedFileError.Code), backupFailed(OwnedFileError.Code), importFailed(OwnedFileError.Code)
  static let impCodes: Set<OwnedFileError.Code> = [.notRegularFile, .fileTooLarge, .capacityExceeded, .insufficientDiskSpace, .sourceChanged]
  var localizationKey: String {
    let tail = switch self {
    case .directoryFailed: "directory" case .unavailable(let p): "unavailable.\(p.rawValue)" case .storage(let c): c == .insufficientDiskSpace ? "storage.diskFull" : "storage"
    case .backupFailed(.insufficientDiskSpace): "backup.diskFull" case .backupFailed(.notRegularFile): "backup.notRegularFile"
    case .backupFailed: "backup" case .importFailed(let c): Self.impCodes.contains(c) ? "import.\(c.rawValue)" : "import" default: "\(self)"
    }
    return "rules.error.\(tail)"
  }
  func message() -> String { tr(localizationKey) }
  init(_ error: any Error) {
    switch error {
    case let e as RuleRepositoryError:
      self = switch e {
      case .conflict: .conflict case .unavailable(let p): .unavailable(p) case .notLoaded: .notLoaded
      case .invalidRule: .invalidRule case .unknownAsset: .unknownAsset case .configurationTooLarge: .configurationTooLarge
      case .revisionExhausted: .revisionExhausted case .storage(let f): .storage(f.code) case .configurationReadable: .loadFailed case .backupFailed(let f): .backupFailed(f.code)
      }
    case let e as OwnedFileError: self = e.code == .unknownAsset ? .unknownAsset : .storage(e.code) default: self = .loadFailed
    }
  }
}
enum ExternalRuleOutcome: Equatable { case saved(id: UUID, enabled: Bool, revision: UInt64), invalid(DraftIss), notFound, busy, beingEdited, ruleIsEnabled, conflict, breakpointsUnavailable }
@MainActor @Observable final class RulesEditorModel {
  enum LoadState: Equatable { case notLoaded, loading, loaded, unavailable(RuleConfigurationProblem), failed }
  enum ImportState: Equatable { case idle, importing, failed(RulesEditorError) }
  struct IO {
    var cardMap: [UUID: (rev: UInt64, first: [Int], last: [Int])] = [:], cardRev: UInt64 = 0, tplTried = false, impGen = 0
    var loadTask: Task<Void, Never>? = nil, impTask: Task<ManagedAsset, any Error>? = nil, waiters: [CheckedContinuation<Void, Never>] = []
  }
  private(set) var loadState: LoadState = .notLoaded
  private(set) var rules: [Rule] = []
  private(set) var groups: [RuleGroup] = []
  private(set) var revision: UInt64 = 0
  private(set) var migrationNotice: MigrationNotice?
  private(set) var isUpgradeNoticeReopened = false
  private(set) var didReset = false
  var error: RulesEditorError?
  private(set) var conflict: RuleSnapshot?
  var isBusy = false
  private(set) var importState: ImportState = .idle
  private(set) var mockImportProgress: (done: Int64, total: Int64)?
  private(set) var lastBackupName: String?
  private(set) var knownAssets: [UUID: ManagedAsset] = [:]
  let liveBreakpoints: Bool
  let limits: RLim
  @ObservationIgnored let client: RulesRepositoryClient
  @ObservationIgnored let fileAccess: ScopedFileAccess
  @ObservationIgnored let directoryBookmarking: DirectoryBookmarking
  @ObservationIgnored var isRuleBeingEdited: ((UUID) -> Bool)?
  @ObservationIgnored var io = IO()
  init(client: RulesRepositoryClient, limits: RLim, liveBreakpoints: Bool = false, fileAccess: ScopedFileAccess = .securityScoped, directoryBookmarking: DirectoryBookmarking = .live) {
    (self.client, self.limits, self.liveBreakpoints, self.fileAccess, self.directoryBookmarking) = (client, limits, liveBreakpoints, fileAccess, directoryBookmarking)
  }
  convenience init(repository: RuleRepository, assets: ManagedAssetStore, limits: RLim, liveBreakpoints: Bool = false, directoryBookmarking: DirectoryBookmarking = .live) {
    self.init(client: .live(repository: repository, assets: assets), limits: limits, liveBreakpoints: liveBreakpoints, directoryBookmarking: directoryBookmarking)
  }
  func rule(_ id: UUID) -> Rule? { rules.byID(id) }
  func ruleIdx(_ id: UUID) -> Int? { rules.idx(id) }
  func hasGroup(_ id: UUID?) -> Bool { id == nil || groups.idx(id!) != nil }
  var tree: RuleTree { .init(groups: groups, rules: rules) }
  var canMutate: Bool { loadState == .loaded && !isBusy && conflict == nil }
  var offersMigrationRetry: Bool { loadState == .unavailable(.migrationFailed) }
  var offersReset: Bool { if case .unavailable(let p) = loadState { p.allowsReset } else { false } }
  var hasUpgradeNotice: Bool { migrationNotice?.listsAffectedRules == true }
  var hasUnreadUpgradeNotice: Bool { hasUpgradeNotice && migrationNotice?.acknowledged == false }
  var showsUpgradeNotice: Bool { hasUnreadUpgradeNotice || (hasUpgradeNotice && isUpgradeNoticeReopened) }
  var canAcknowledgeUpgradeNotice: Bool { hasUpgradeNotice && (migrationNotice?.acknowledged == true || canMutate) }
  var upgradeNotice: UpgradeNoticePresentation? {
    guard showsUpgradeNotice else { return nil }
    let ns = Dictionary(rules.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
    return UpgradeNoticePresentation.make(notice: migrationNotice) { ns[$0] }
  }
  func isReadOnly(_ id: UUID) -> Bool { rule(id).map { $0.oldEditorForm == nil } ?? false }
  var mockImportProgressText: String? { mockImportProgress.map { rtr("mock.importing", Formatting.size(Int(clamping: $0.done)), Formatting.size(Int(clamping: $0.total))) } }
  var reusableAssets: [ManagedAsset] {
    let refs = rules.referencedAssetIDs
    return knownAssets.values.filter { refs.contains($0.id) }.sorted { ($0.importedAt, $0.id.uuidString) > ($1.importedAt, $1.id.uuidString) }
  }
  func outcomeCardIndex(rule id: UUID, stored: Int, code: RuleOutcomeCode) -> Int? {
    if revision > io.cardRev { (io.cardRev, io.cardMap) = (revision, io.cardMap.filter { $0.value.rev == revision }) }
    guard let r = rule(id) else { return nil }
    let e = io.cardMap[id].flatMap { $0.rev == revision ? $0 : nil } ?? {
      let p = RuleDocument(rule: r).plan(), built = (revision, p.map(\.range.lowerBound), p.map { $0.range.upperBound - 1 })
      io.cardMap[id] = built
      return built
    }()
    let cs = (code == .finalStop || code == .skippedAfterFinal) ? e.last : e.first
    return cs.indices.contains(stored) ? cs[stored] : nil
  }
  func fail(_ e: RulesEditorError) -> Bool {
    error = e
    return false
  }
  func withBusy<T>(_ body: () async -> T) async -> T {
    let held = isBusy
    isBusy = true
    defer { if !held { endBusy() } }
    return await body()
  }
  func load() async {
    if let t = io.loadTask { return await t.value }
    let t = Task { @MainActor in
      loadState = .loading
      do {
        apply(try await client.load())
        loadState = .loaded
        await refreshAssets()
      } catch RuleRepositoryError.unavailable(let p) {
        apply(client.published())
        loadState = .unavailable(p)
      } catch {
        apply(client.published())
        (loadState, self.error) = (.failed, .loadFailed)
      }
    }
    io.loadTask = t
    await t.value
  }
  func loadIfNeeded() async { await load() }
  func retryMigration() async {
    guard offersMigrationRetry, !isBusy else { return }
    (io.loadTask, error) = (nil, nil)
    await load()
  }
  @discardableResult func resetUnavailableConfiguration() async -> Bool {
    guard offersReset, !isBusy else { return false }
    return await withBusy {
      do {
        let r = try await client.reset()
        apply(r.snapshot)
        (lastBackupName, didReset, loadState, error) = (r.backupName, true, .loaded, nil)
        return true
      } catch { return fail(.init(error)) }
    }
  }
  func acknowledgeUpgradeNotice() async {
    guard let n = migrationNotice, n.listsAffectedRules else { return }
    if n.acknowledged { isUpgradeNoticeReopened = false }
    else if canMutate {
      await withBusy {
        do {
          migrationNotice = try await client.acknowledgeNotice().migrationNotice
          (isUpgradeNoticeReopened, error) = (false, nil)
        } catch { self.error = .init(error) }
      }
    }
  }
  func reopenUpgradeNotice() { if hasUpgradeNotice { isUpgradeNoticeReopened = true } }
  func discardChanges() {
    guard !isBusy else { return }
    rebaseOnLatest()
    error = nil
  }
  func rebaseOnLatest() {
    guard let conflict, !isBusy else { return }
    (self.conflict, error) = (nil, nil)
    apply(conflict)
    Task { await refreshAssets() }
  }
  func dismissError() { error = nil }
  func dismissResetNotice() { (lastBackupName, didReset) = (nil, false) }
  func beginMockDraft(from flow: Flow, acquireBody: BodyLeaseAcquirer?, deliver: (@MainActor (RuleEditorDraft) -> Void)? = nil) async -> MockBlockReason? {
    guard canMutate else { return nil }
    let src: ResponseMockSource
    switch ResponseMockExtractor.extract(from: flow, limits: limits) {
    case .failure(let r): return r
    case .success(let s): src = s
    }
    cancelMockImport()
    let (gen, c) = (io.impGen, client)
    (error, importState, mockImportProgress) = (nil, .importing, (0, src.size))
    let prog: @Sendable (Int64) async -> Void = { [weak self] in await self?.setMockProgress($0, src.size, gen) }
    let task = Task { () throws -> ManagedAsset in
      guard let body = src.body else { return try await c.importStream(0, src.displayName) { _, _ in Data() } }
      guard let acquireBody else { throw OwnedFileError(.ioFailure) }
      let l = try acquireBody(body.ref)
      defer { l.cancel() }
      return try await c.importStream(src.size, src.displayName) { off, maxB in
        await prog(off)
        let rem = Int64(body.count) - off
        guard off >= 0, rem > 0 else { return Data() }
        let n = Int(min(Int64(min(maxB, BodyLease.maxReadBytes)), rem))
        return n > 0 ? try await l.read(offset: body.offset + Int(off), maxBytes: n) : Data()
      }
    }
    io.impTask = task
    let res = await task.result
    while isBusy { await withCheckedContinuation { io.waiters.append($0) } }
    guard gen == io.impGen else {
      if case .success(let a) = res { await client.discardImports([a.id]) }
      return nil
    }
    (io.impTask, importState, mockImportProgress) = (nil, .idle, nil)
    switch res {
    case .success(let a):
      if let deliver {
        var d = RuleEditorDraft.fromFlow(flow, kind: .mapLocal)
        d.document.name = rtr("mock.draftName", d.document.name)
        d.document.actions[0].file = .init(asset: a, status: String(src.status), headers: src.headers.rows)
        deliver(d)
      } else { await client.discardImports([a.id]) }
    case .failure(let f): if (f as? OwnedFileError)?.code != .cancelled, !(f is CancellationError) { error = .importFailed((f as? OwnedFileError)?.code ?? .ioFailure) }
    }
    return nil
  }
  func cancelMockImport() {
    io.impGen += 1
    io.impTask?.cancel()
    (io.impTask, importState, mockImportProgress) = (nil, .idle, nil)
  }
  func setMockProgress(_ d: Int64, _ t: Int64, _ gen: Int) { if gen == io.impGen, importState == .importing { mockImportProgress = (d, t) } }
  static func contentType(for name: String) -> String { UTType(filenameExtension: (name as NSString).pathExtension)?.preferredMIMEType ?? "application/octet-stream" }
  @discardableResult func setEnabled(id: UUID, enabled: Bool) async -> Bool {
    guard canMutate, let i = ruleIdx(id) else { return false }
    if enabled, rules[i].containsBreakpoint, !liveBreakpoints { return fail(.breakpointsUnavailable) }
    var next = rules
    next[i].enabled = enabled
    return await commit(next)
  }
  @discardableResult func delete(id: UUID) async -> Bool { canMutate && ruleIdx(id) != nil ? await commit(rules.filter { $0.id != id }) : false }
  func validStruct(_ ng: [RuleGroup], _ nr: [Rule]) -> Bool {
    do {
      try RuleSnapshot(revision: revision, groups: ng, rules: nr).validateStructure(limits: limits, enforcingRuleCount: nr.count > max(limits.ruleCount, rules.count))
      return true
    } catch let f as RuleValidationError { return fail(f.code == .tooManyRules ? .configurationTooLarge : .invalidRule) }
    catch { return fail(.invalidRule) }
  }
  @discardableResult func apply(_ tree: RuleTree) async -> Bool {
    guard canMutate else { return false }
    let t = tree.normalized()
    return validStruct(t.groups, t.rules) ? await commit(t.rules, groups: t.groups) : false
  }
  func mutateTree(_ edit: (inout RuleTree) -> Bool) async -> Bool {
    var next = tree
    return canMutate && edit(&next) ? await apply(next) : false
  }
  @discardableResult func addGroup(name: String, inParent parent: UUID?) async -> UUID? {
    guard canMutate else { return nil }
    var next = tree
    guard let id = next.addGroup(name: name, inParent: parent, at: 0, limits: limits) else {
      error = .invalidRule
      return nil
    }
    return await apply(next) ? id : nil
  }
  @discardableResult func renameGroup(id: UUID, name: String) async -> Bool { await mutateGroup(id) { $0.name = name } }
  @discardableResult func setGroupEnabled(id: UUID, enabled: Bool) async -> Bool { await mutateGroup(id) { $0.enabled = enabled } }
  func mutateGroup(_ id: UUID, _ edit: (inout RuleGroup) -> Void) async -> Bool {
    await mutateTree { t in
      guard let i = t.groups.idx(id) else { return false }
      edit(&t.groups[i])
      return true
    }
  }
  @discardableResult func moveItems(_ ids: [UUID], toParent p: UUID?, at i: Int) async -> Bool { await mutateTree { $0.move(ids, toParent: p, at: i, limits: limits) == .allowed } }
  @discardableResult func moveItem(_ id: UUID, by d: Int) async -> Bool { await mutateTree { $0.moveStep(id, by: d) } }
  @discardableResult func duplicateItem(_ id: UUID) async -> Bool {
    guard canMutate else { return false }
    guard let c = tree.duplicating(id, limits: limits) else { return fail(.configurationTooLarge) }
    return await apply(c.tree)
  }
  @discardableResult func deleteItems(_ ids: [UUID]) async -> Bool {
    guard canMutate else { return false }
    let r = tree.removing(ids)
    return r.removedRules + r.removedGroups > 0 ? await apply(r.tree) : false
  }
  @discardableResult func commitNewRule(_ rule: Rule, inParent p: UUID?) async -> Bool {
    guard canMutate, !refusesBP(rule) else { return false }
    guard !tree.allIDs.contains(rule.id), hasGroup(p) else { return fail(.invalidRule) }
    return await mutateTree {
      $0.insertRule(rule, inParent: p, at: 0)
      return true
    }
  }
  @discardableResult func commitEditedRule(_ rule: Rule) async -> Bool {
    guard canMutate, let old = self.rule(rule.id), !refusesBP(rule) else { return false }
    guard hasGroup(rule.groupID) else { return fail(.invalidRule) }
    return await mutateTree { next in
      if old.groupID == rule.groupID, let i = next.rules.idx(rule.id) {
        var k = rule
        k.order = old.order
        next.rules[i] = k
      } else {
        next = next.removing([rule.id]).tree
        next.insertRule(rule, inParent: rule.groupID, at: 0)
      }
      return true
    }
  }
  @discardableResult func setNote(ruleID: UUID, note: String) async -> Bool {
    guard var r = rule(ruleID), !isReadOnly(ruleID) else { return false }
    r.note = note.trimNL.nilIfEmpty
    return await commitEditedRule(r)
  }
  func refusesBP(_ r: Rule) -> Bool { r.enabled && r.containsBreakpoint && !liveBreakpoints ? !fail(.breakpointsUnavailable) : false }
  func importManagedFile(from src: URL) async throws -> ManagedAsset {
    let (c, n) = (client, src.lastPathComponent)
    return try await fileAccess.withAccess(to: src) { try await c.importFile(src, n) }
  }
  func makeDirectoryBookmark(for u: URL) async throws -> Data {
    let bm = directoryBookmarking
    return try await fileAccess.withAccess(to: u) { try bm.make(u) }
  }
  func discardManagedAssets(_ ids: Set<UUID>) async { if !ids.isEmpty { await client.discardImports(ids) } }
  func exportPack(ids: Set<UUID>?, client pc: RulePackClient) async throws -> RulePackExport {
    guard loadState == .loaded else { throw RulePackError.nothingToExport }
    return try await pc.export(ids, groups, rules)
  }
  func commitImport(_ plan: RulePackImportPlan) async -> Bool {
    guard loadState == .loaded, conflict == nil else { return fail(loadState == .loaded ? .conflict : .notLoaded) }
    guard validStruct(plan.groups, plan.rules), await commit(plan.rules, groups: plan.groups) else { return false }
    await refreshAssets()
    return true
  }
  func installTemplatesIfNeeded(presentation p: DefaultTemplatePresentation = .init()) async {
    guard loadState == .loaded, canMutate, !io.tplTried else { return }
    io.tplTried = true
    let set = p.templateSet()
    guard (client.published().templatesVersion ?? 0) < set.version else { return }
    await withBusy {
      do {
        let inst: RuleSnapshot
        do { inst = try await client.installTemplates(set, p.legacy, revision) }
        catch RuleRepositoryError.conflict(let cur) {
          guard (cur.templatesVersion ?? 0) < set.version else { return apply(cur) }
          inst = try await client.installTemplates(set, p.legacy, cur.revision)
        }
        apply(inst)
        await refreshAssets()
      } catch { packLog.error("Template install skipped this launch: \(String(describing: type(of: error)), privacy: .public)") }
    }
  }
  func relocalizeTemplates(current cur: DefaultTemplatePresentation = .init(), others: [DefaultTemplatePresentation]) async {
    guard canMutate else { return }
    var ch = false
    @MainActor func reloc<T>(_ xs: [T], _ map: [UUID: (String, Set<String>)], _ id: (T) -> UUID, _ kp: WritableKeyPath<T, String>) -> [T] {
      var out = xs
      for i in out.indices {
        guard let (c, alt) = map[id(out[i])], out[i][keyPath: kp] != c, alt.contains(out[i][keyPath: kp]) else { continue }
        ch = true
        out[i][keyPath: kp] = c
      }
      return out
    }
    let gm = Dictionary(uniqueKeysWithValues: DefaultTemplateGroupKey.allCases.map { k in (DefaultTemplateCatalog.groupID(k), (cur.groupName(k), Set(others.map { $0.groupName(k) }))) })
    let rm = Dictionary(uniqueKeysWithValues: DefaultTemplateRuleKey.allCases.map { k in (DefaultTemplateCatalog.ruleID(k), (cur.ruleName(k), Set(others.map { $0.ruleName(k) }))) })
    let (ng, nr) = (reloc(groups, gm, \.id, \.name), reloc(rules, rm, \.id, \.name))
    if ch, !(await commit(nr, groups: ng)) { packLog.error("Template names were not relocalized this launch") }
  }
  @discardableResult func commitExternal(rule ext: Rule, isNew: Bool, allowEnabledRule allow: Bool) async -> ExternalRuleOutcome {
    guard canMutate else { return conflict != nil ? .conflict : .busy }
    let idx = ruleIdx(ext.id)
    if isNew, idx != nil { return .conflict }
    if !isNew {
      guard let i = idx else { return .notFound }
      if isRuleBeingEdited?(ext.id) == true { return .beingEdited }
      if rules[i].enabled && !allow { return .ruleIsEnabled }
    }
    var r = ext
    if r.containsBreakpoint, !liveBreakpoints { r.enabled = false }
    r.order = idx.map { rules[$0].order } ?? rules.count
    do { try r.validate(limits: limits) } catch let e as RuleValidationError { return .invalid(DraftIss(e)) } catch { return .invalid(.headerInvalid) }
    var next = rules
    if let idx {
      let s = rules[idx]
      (r.groupID, r.note, r.order) = (s.groupID, s.note, s.order)
      if let old = s.oldEditorForm, old == r.oldEditorForm { r.conditions = s.conditions }
      next[idx] = r
    } else { next.append(r) }
    return await commitExt(next, r.id)
  }
  @discardableResult func setEnabledExternal(id: UUID, enabled: Bool) async -> ExternalRuleOutcome {
    guard canMutate else { return conflict != nil ? .conflict : .busy }
    guard let i = ruleIdx(id) else { return .notFound }
    if isRuleBeingEdited?(id) == true { return .beingEdited }
    if enabled, rules[i].containsBreakpoint, !liveBreakpoints { return .breakpointsUnavailable }
    guard rules[i].enabled != enabled else { return savedOut(id) }
    var next = rules
    next[i].enabled = enabled
    return await commitExt(next, id)
  }
  func commitExt(_ next: [Rule], _ id: UUID) async -> ExternalRuleOutcome { await commit(next) ? savedOut(id) : (conflict != nil ? .conflict : .busy) }
  func savedOut(_ id: UUID) -> ExternalRuleOutcome { .saved(id: id, enabled: rule(id)?.enabled ?? false, revision: revision) }
  func endBusy() {
    isBusy = false
    let w = io.waiters
    io.waiters = []
    w.forEach { $0.resume() }
  }
  func commit(_ next: [Rule], groups ng: [RuleGroup]? = nil) async -> Bool {
    await withBusy {
      do {
        apply(try await client.save(ng ?? groups, ng == nil ? numbered(next) : next, revision))
        error = nil
        return true
      } catch RuleRepositoryError.conflict {
        conflict = client.published()
        return fail(.conflict)
      } catch { return fail(.init(error)) }
    }
  }
  func apply(_ s: RuleSnapshot) { (rules, groups, revision, migrationNotice) = (RuleTree(groups: s.groups, rules: s.rules).normalized().rules, s.groups, s.revision, s.migrationNotice) }
  func numbered(_ list: [Rule]) -> [Rule] {
    var r = list
    let saved = Set(rules.map(\.id))
    for p in Set(list.map(\.groupID)) {
      let idx = r.indices.filter { r[$0].groupID == p }, gn = groups.filter { $0.parentID == p }.map(\.order)
      if gn.isEmpty {
        for (pos, i) in idx.enumerated() { r[i].order = pos }
        continue
      }
      var ns = idx.filter { saved.contains(r[$0].id) }.map { r[$0].order }.sorted(), nxt = (ns + gn).max().map { $0 + 1 } ?? 0
      for i in idx { if saved.contains(r[i].id) { r[i].order = ns.removeFirst() } else { (r[i].order, nxt) = (nxt, nxt + 1) } }
    }
    return r
  }
  func refreshAssets() async { for id in rules.referencedAssetIDs where knownAssets[id] == nil { if let a = await client.asset(id) { knownAssets[id] = a } } }
}
extension Rule { var containsBreakpoint: Bool { actions.contains { if case .breakpoint = $0.kind { true } else { false } } } }
@MainActor @Observable final class GlobalRulesSwitch {
  private(set) var isOn: Bool
  @ObservationIgnored let io: (p: RuleSnapshotProvider, persist: @MainActor (Bool) -> Void)
  init(provider p: RuleSnapshotProvider, initial: Bool, persist: @escaping @MainActor (Bool) -> Void) {
    io = (p, persist)
    p.setEnabled(initial)
    isOn = p.isEnabled
  }
  func setOn(_ on: Bool) {
    let b = isOn
    io.p.setEnabled(on)
    refresh()
    if isOn != b { io.persist(isOn) }
  }
  func toggle() { setOn(!isOn) }
  func refresh() { isOn = io.p.isEnabled }
}
@MainActor @Observable final class RuleHitsModel {
  private(set) var counts: [UUID: Int] = [:]
  @ObservationIgnored let io: (count: @Sendable (UUID) -> Int, reset: @Sendable (UUID) -> Void)
  init(count: @escaping @Sendable (UUID) -> Int, reset: @escaping @Sendable (UUID) -> Void) { io = (count, reset) }
  func refresh(ids: [UUID]) {
    let n = Dictionary(uniqueKeysWithValues: ids.map { ($0, io.count($0)) })
    if n != counts { counts = n }
  }
  func total(for g: UUID, in t: RuleTree) -> Int { t.ruleIDs(inGroup: g).reduce(0) { $0 + (counts[$1] ?? 0) } }
  func clearAll(ids: [UUID]) {
    ids.forEach(io.reset)
    counts = Dictionary(uniqueKeysWithValues: ids.map { ($0, 0) })
  }
}
@MainActor @Observable final class PatternHealthMonitor {
  private(set) var revision = 0
  @ObservationIgnored let cache: PatternCache
  init(cache: PatternCache = .shared) {
    self.cache = cache
    cache.addDisableObserver { [weak self] in Task { @MainActor in self?.revision += 1 } }
  }
  func isDisabled(_ m: RuleMatcher) -> Bool {
    _ = revision
    return m.hasDisabledPattern(in: cache)
  }
  func isDisabled(_ r: Rule) -> Bool {
    _ = revision
    return r.conditions.rows.contains { $0.legacyMatcher?.hasDisabledPattern(in: cache) ?? false }
  }
}
@MainActor @Observable final class RulesTabState {
  var selection = Set<UUID>()
  var collapsed = Set<UUID>()
  var pendingDeletion: [UUID]?
  var noteEditing: UUID?
  var renaming: UUID?
  var filter = ToolListFilter()
  func prune(to t: RuleTree) {
    let known = t.allIDs
    selection.formIntersection(known)
    collapsed.formIntersection(known)
    pendingDeletion = pendingDeletion.flatMap { ids in
      let k = ids.filter(known.contains)
      return k.isEmpty ? nil : k
    }
    if let id = noteEditing, t.rule(id) == nil { noteEditing = nil }
    if let id = renaming, !known.contains(id) { renaming = nil }
  }
}
