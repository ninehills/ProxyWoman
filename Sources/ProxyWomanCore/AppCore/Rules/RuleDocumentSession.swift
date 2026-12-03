import Foundation
import Observation

enum RuleDocumentField: Hashable { case name, group, conditions, conditionRow(UUID), occurrence, actions, action(UUID, ActField) }
enum RuleDocumentConfirmation {
  case everySessionFinal
  var titleKey: String { "rules.warning.everySessionFinal.title" }
  var messageKey: String { "rules.warning.everySessionFinal.message" }
}
extension ActionWarning {
  var localizationKey: String { "rules.warning." + (self == .contentLengthCorrected ? "contentLengthCorrected" : self == .hideCutsLowerRules ? "hideIsFinal" : "markTextColorNeedsBackground") }
}
struct RuleDocumentValidation: Equatable {
  var rule: Rule? = nil, issues: [RuleDocumentField: DraftIss] = [:], cardStates: [UUID: ActionCardState] = [:], warnings: [UUID: [ActionWarning]] = [:]
  var confirmations: [RuleDocumentConfirmation] = [], notices: [UUID: [ActionCardNotice]] = [:], banner: ActionBanner? = nil
}
struct RuleDocument: Equatable, Identifiable {
  var id = UUID(), name = "", note = "", enabled = true, groupID: UUID? = nil, order = 0, conditions = ConditionsDraft(), actions: [ActDraft] = []
  var displayName: String { RulePresentation.displayName(name) }
  var judgmentPoint: EvaluationPoint { conditions.judgmentPoint }
  var canRemoveAction: Bool { actions.count > 1 }
  static let connFields: Set<CField> = [.allSessions, .url, .scheme, .host, .port, .clientIP, .clientApp]
  var conditionsAreConnectOnly: Bool { judgmentPoint == .connect && conditions.rows.allSatisfy { Self.connFields.contains($0.row.field) } }
  var matchesAll: Bool { conditions.rows.isEmpty || (conditions.mode != .none && conditions.rows.allSatisfy { $0.row.field == .allSessions }) }
  init(newIn groupID: UUID?) { self.groupID = groupID }
  init(startingIn groupID: UUID?) {
    self.groupID = groupID
    conditions.addRow()
    actions = [ActDraft(type: .mark)]
  }
  init(rule r: Rule) {
    (id, name, enabled, groupID, note, order) = (r.id, r.name, r.enabled, r.groupID, r.note ?? "", r.order)
    (conditions, actions) = (ConditionsDraft(group: r.conditions), r.actions.flatMap(ActDraft.cards(for:)))
  }
  func availability(of t: ActType, replacing id: UUID?) -> ActType.Availability {
    t.availability(of: t.traits, at: judgmentPoint, conditionsAreConnectOnly: conditionsAreConnectOnly, siblings: actions.filter { $0.id != id }.map(\.traits))
  }
  func validate(limits l: RLim) -> RuleDocumentValidation {
    var iss: [RuleDocumentField: DraftIss] = [:], warns: [UUID: [ActionWarning]] = [:]
    if (try? Rule(name: name, actions: [RAct(.hide)]).validate(limits: l)) == nil { iss[.name] = .fieldTooLong }
    for (rid, i) in conditions.validate(limits: l) { iss[rid == ConditionsDraft.groupIssueID ? .conditions : .conditionRow(rid)] = i }
    if let i = conditions.occurrence.issue { iss[.occurrence] = i }
    let res = actions.map { c -> ActionBuildResult in
      let r = c.build(limits: l)
      r.issues.forEach { iss[.action(c.id, $0.key)] = $0.value }
      if !r.warnings.isEmpty { warns[c.id] = r.warnings }
      return r
    }
    if actions.isEmpty { iss[.actions] = .noActions } else if pieces(l, merging: true).count > l.ruleActions { iss[.actions] = .tooManyActions }
    let pt = judgmentPoint, an = cardAnalysis(res)
    var states: [UUID: ActionCardState] = [:], notices: [UUID: [ActionCardNotice]] = [:]
    for (i, c) in actions.enumerated() {
      states[c.id] = an.states[i]
      if !an.notices[i].isEmpty { notices[c.id] = an.notices[i] }
      if case .blocked(let r) = an.states[i] { iss[.action(c.id, .type)] = Self.issue(r) }
      if c.isFinal, pt >= .response, c.type != .hide { iss[.action(c.id, .final)] = .finalActionAtLaterPoint }
    }
    let confs: [RuleDocumentConfirmation] = matchesAll && an.states.contains(.final) ? [.everySessionFinal] : []
    var rule: Rule?
    if iss.isEmpty, let g = conditions.conditionGroup(), let asm = assemble(res, l) {
      let cand = Rule(id: id, name: name, enabled: enabled, groupID: groupID, order: order, conditions: g, actions: asm.0, note: note.nilIfEmpty)
      do {
        try cand.validate(limits: l)
        rule = cand
      } catch let e as RuleValidationError { iss[field(e, asm.1)] = DraftIss(e, document: true) }
      catch { iss[.name] = .headerInvalid }
    }
    return .init(rule: rule, issues: iss, cardStates: states, warnings: warns, confirmations: confs, notices: notices, banner: an.banner)
  }
  func pieces(_ l: RLim, merging: Bool) -> [(range: Range<Int>, restored: RAct?)] {
    var out: [(Range<Int>, RAct?)] = [], i = 0
    while i < actions.count {
      if let o = actions[i].split, o.index == 0, i + o.count <= actions.count,
        (0..<o.count).allSatisfy({ k in
          let c = actions[i + k]
          return c.split?.group == o.group && c.split?.index == k && c.split?.count == o.count && c.isUntouched(limits: l) && c.isFinal == c.baseline?.original.isFinal
        }), actions[i + o.count - 1].isFinal == o.original.isFinal
      {
        out.append((i..<(i + o.count), o.original))
        i += o.count
        continue
      }
      if merging, let last = out.last, last.1 == nil, let a = actions[last.0.upperBound - 1].split, let b = actions[i].split,
        a.group == b.group, actions[last.0.upperBound - 1].type == actions[i].type, !actions[last.0.upperBound - 1].isFinal, ActionEditorDescriptor.hasKey(actions[i].type)
      { out[out.count - 1].0 = last.0.lowerBound..<(i + 1) } else { out.append((i..<(i + 1), nil)) }
      i += 1
    }
    return out
  }
  func plan(limits l: RLim = .init()) -> [(range: Range<Int>, restored: RAct?)] {
    let p = pieces(l, merging: false)
    return p.count > l.ruleActions ? pieces(l, merging: true) : p
  }
  func assemble(_ res: [ActionBuildResult], _ l: RLim) -> ([RAct], [Int])? {
    guard res.count == actions.count else { return nil }
    var built: [RAct] = [], owners: [Int] = []
    for p in plan(limits: l) {
      if let o = p.restored { built.append(o) } else {
        let cs = p.range.compactMap { res[$0].action }
        guard cs.count == p.range.count, var m = cs.first else { return nil }
        for n in cs.dropFirst() {
          guard let k = m.kind.appendingEdits(of: n.kind) else { return nil }
          m = RAct(k, isFinal: n.isFinal)
        }
        built.append(m)
      }
      owners.append(p.range.lowerBound)
    }
    return (built, owners)
  }
  func liveCardReport(limits l: RLim = .init()) -> (analysis: ActionCardAnalysis, buildWarnings: [[ActionWarning]]) {
    let r = actions.map { $0.build(limits: l) }
    return (cardAnalysis(r), r.map(\.warnings))
  }
  func cardAnalysis(_ res: [ActionBuildResult]) -> ActionCardAnalysis {
    let probe = Rule(name: "", conditions: .init(mode: conditions.mode, rows: conditions.rows.map(\.row)), actions: zip(actions, res).map { $1.action ?? $0.standInAction() })
    return ActionCardAnalysis.analyze(rule: probe, types: actions.map(\.type), conditionsAreConnectOnly: conditionsAreConnectOnly)
  }
  static func issue(_ r: ActType.Reason) -> DraftIss {
    switch r {
    case .requestSideAtResponsePoint: .actionNotAllowedAtResponsePoint case .onlyAnnotationAtCompletion: .actionNotAllowedAtCompletionPoint
    case .needsConnectPointConditions: .connectActionCondition case .connectOnlyMixed: .connectActionMixed
    }
  }
  func field(_ e: RuleValidationError, _ own: [Int]) -> RuleDocumentField {
    switch e.field {
    case .name: .name case .group: .group case .conditionRow(let i): conditions.rows.indices.contains(i) ? .conditionRow(conditions.rows[i].id) : .conditions
    case .action(let i): own.indices.contains(i) && actions.indices.contains(own[i]) ? .action(actions[own[i]].id, .type) : .actions
    case .conditions, .scheme, .hostPattern, .port, .method, .path, .statusRange: .conditions default: .actions
    }
  }
  mutating func addAction(_ t: ActType, after id: UUID? = nil) {
    var c = ActDraft(type: t)
    c.defaultKeyCaseOff()
    if let id, let i = actions.idx(id) { actions.insert(c, at: i + 1) } else { actions.append(c) }
  }
  mutating func duplicateAction(_ id: UUID) { if let i = actions.idx(id) { actions.insert(actions[i].detachedCopy(), at: i + 1) } }
  mutating func removeAction(_ id: UUID) { if canRemoveAction { actions.removeAll { $0.id == id } } }
  mutating func moveAction(_ id: UUID, by d: Int) {
    guard let i = actions.idx(id) else { return }
    let t = min(max(i + d, 0), actions.count - 1)
    if t != i { actions.insert(actions.remove(at: i), at: t) }
  }
  mutating func changeType(of id: UUID, to t: ActType) { if let i = actions.idx(id) { actions[i].setType(t) } }
  static func fromFlow(_ f: Flow, kind: RuleKind = .mapLocal) -> RuleDocument { RuleEditorDraft.fromFlow(f, kind: kind).document }
}
@MainActor @Observable final class RuleEditorSession {
  enum PendingSwitch: Equatable { case rule(UUID), new(inGroup: UUID?), seed(RuleEditorDraft) }
  enum PendingChoice { case save, discard, cancel }
  enum CloseDecision: Equatable { case closeNow, askSave(name: String), askDiscardOnly }
  enum SaveResult: Equatable { case saved, invalid, needsConfirmation([RuleDocumentConfirmation]), failed(RulesEditorError), busy }
  struct IO {
    let model: RulesEditorModel
    var baseRule: Rule? = nil, imports: Set<UUID> = [], assets: [UUID: ManagedAsset] = [:], sugTypes: [UUID: HdrRow] = [:], cleanup: Task<Void, Never>? = nil
  }
  private(set) var document: RuleDocument?
  private(set) var isNew = false
  private(set) var isBusy = false
  private(set) var validation: RuleDocumentValidation?
  private(set) var pendingSwitch: PendingSwitch?
  private(set) var importState: RulesEditorModel.ImportState = .idle
  var baseline: RuleDocument?
  @ObservationIgnored var io: IO
  init(model: RulesEditorModel) { io = .init(model: model) }
  var m: RulesEditorModel { io.model }
  var limits: RLim { m.limits }
  var liveBreakpoints: Bool { m.liveBreakpoints }
  var reusableAssets: [ManagedAsset] { m.reusableAssets }
  var groups: [RuleGroup] { m.groups }
  var modelRevision: UInt64 { m.revision }
  var isDirty: Bool { document != nil && document != baseline }
  var hasExternalChange: Bool {
    guard !isNew, let b = io.baseRule, let s = m.rule(b.id) else { return false }
    return Self.content(s) != Self.content(b)
  }
  static func content(_ r: Rule) -> Rule {
    var x = r
    (x.enabled, x.order, x.groupID) = (true, 0, nil)
    return x
  }
  func openRule(_ id: UUID) {
    reconcile()
    if document?.id != id, m.rule(id) != nil { req(.rule(id)) }
  }
  func openNew(inGroup g: UUID?) {
    reconcile()
    req(.new(inGroup: g))
  }
  func openSeed(_ d: RuleEditorDraft) {
    reconcile()
    req(.seed(d))
  }
  func req(_ t: PendingSwitch) {
    guard !isBusy else { return discardSeed(t) }
    if document != nil, isDirty {
      if let old = pendingSwitch { discardSeed(old) }
      pendingSwitch = t
      return
    }
    perform(t)
  }
  func loadRule(_ r: Rule) {
    var o = RuleDocument(rule: r), miss: Set<UUID> = []
    for i in o.actions.indices {
      guard let ph = o.actions[i].file.asset, ph.displayName.isEmpty, ph.size == 0 else { continue }
      if let real = m.knownAssets[ph.id] ?? io.assets[ph.id] { o.actions[i].file.asset = real } else { miss.insert(ph.id) }
    }
    (document, baseline, io.baseRule, isNew, validation) = (o, o, r, false, nil)
    fetch(miss, for: o.id)
  }
  func perform(_ t: PendingSwitch) {
    guard !isBusy else { return }
    if case .rule(let id) = t, m.rule(id) == nil { return (pendingSwitch = nil) }
    close()
    switch t {
    case .rule(let id): if let r = m.rule(id) { loadRule(r) }
    case .new(let g):
      let o = RuleDocument(startingIn: g.flatMap { m.hasGroup($0) ? $0 : nil })
      (document, baseline, isNew) = (o, o, true)
    case .seed(let d):
      var o = d.document
      o.groupID = nil
      (document, baseline, isNew) = (o, o, true)
      if let a = d.mockAsset, !m.rules.referencedAssetIDs.contains(a.id) {
        io.imports.insert(a.id)
        io.assets[a.id] = a
      }
    }
  }
  func resolvePendingSwitch(_ c: PendingChoice) async {
    guard let t = pendingSwitch else { return }
    switch c {
    case .cancel:
      pendingSwitch = nil
      discardSeed(t)
    case .discard: perform(t)
    case .save:
      if isDirty { guard await save() == .saved, pendingSwitch == t else { return } }
      perform(t)
    }
  }
  func discardSeed(_ t: PendingSwitch) {
    guard case .seed(let d) = t, let a = d.mockAsset, !io.imports.contains(a.id),
      !m.rules.referencedAssetIDs.contains(a.id), document?.actions.contains(where: { $0.file.asset?.id == a.id }) != true else { return }
    scheduleDiscard([a.id])
  }
  func closeDecision() -> CloseDecision {
    reconcile()
    guard var cur = document, isDirty else { return .closeNow }
    if cur.name.trimmedLines.isEmpty { cur.name = RuleEditorWindowPresentation.autoName() }
    return cur.validate(limits: m.limits).rule == nil ? .askDiscardOnly : .askSave(name: cur.name)
  }
  func discard() { if !isBusy { close() } }
  func close() {
    scheduleDiscard(io.imports.subtracting(m.rules.referencedAssetIDs))
    (io.imports, io.assets, io.sugTypes, io.baseRule) = ([], [:], [:], nil)
    (document, baseline, isNew, validation, pendingSwitch, importState) = (nil, nil, false, nil, nil, .idle)
  }
  func reconcile() {
    guard var cur = document, m.loadState == .loaded else { return }
    if isNew {
      guard !m.hasGroup(cur.groupID) else { return }
      (cur.groupID, document) = (nil, cur)
      baseline?.groupID = nil
      return
    }
    guard let saved = m.rule(cur.id) else {
      if !m.hasGroup(cur.groupID) { cur.groupID = nil }
      return ((isNew, baseline, io.baseRule, document) = (true, nil, nil, cur))
    }
    guard var base = baseline, var old = io.baseRule else { return }
    if saved.enabled != old.enabled { (cur.enabled, base.enabled, old.enabled) = (saved.enabled, saved.enabled, saved.enabled) }
    if saved.order != old.order { (cur.order, base.order, old.order) = (saved.order, saved.order, saved.order) }
    if saved.groupID != old.groupID {
      if cur.groupID == base.groupID { cur.groupID = saved.groupID }
      (base.groupID, old.groupID) = (saved.groupID, saved.groupID)
    }
    if !m.hasGroup(cur.groupID) { cur.groupID = saved.groupID }
    (document, baseline, io.baseRule) = (cur, base, old)
  }
  func keepMyVersion() {
    reconcile()
    if let id = document?.id, let s = m.rule(id) { io.baseRule = s }
  }
  func reloadSaved() {
    reconcile()
    if let id = document?.id, let s = m.rule(id) { loadRule(s) }
  }
  func update(_ edit: (inout RuleDocument) -> Void) {
    reconcile()
    guard !isBusy, var ch = document else { return }
    let id = ch.id
    edit(&ch)
    ch.id = id
    document = ch
    if validation != nil { validation = ch.validate(limits: m.limits) }
  }
  @discardableResult func save(confirmed: Bool = false) async -> SaveResult {
    reconcile()
    guard !isBusy, importState != .importing else { return .busy }
    guard var sv = document else { return .invalid }
    if hasExternalChange { return .failed(.conflict) }
    if sv.name.trimmedLines.isEmpty { sv.name = RuleEditorWindowPresentation.autoName() }
    let v = sv.validate(limits: m.limits)
    guard var r = v.rule else { return (validation = v, .invalid).1 }
    if validation != nil { validation = v }
    if !confirmed, !v.confirmations.isEmpty { return .needsConfirmation(v.confirmations) }
    if isNew {
      if m.tree.allIDs.contains(sv.id) || !m.hasGroup(sv.groupID) { return .failed(.invalidRule) }
      if m.rules.count >= m.limits.ruleCount { return .failed(.configurationTooLarge) }
    }
    guard m.loadState == .loaded else { return .failed(.notLoaded) }
    guard m.conflict == nil else { return .failed(.conflict) }
    guard m.canMutate else { return .busy }
    if r.enabled, r.containsBreakpoint, !m.liveBreakpoints { (r.enabled, sv.enabled) = (false, false) }
    isBusy = true
    defer { isBusy = false }
    m.error = nil
    let ok = isNew ? await m.commitNewRule(r, inParent: r.groupID) : await m.commitEditedRule(r)
    guard ok, let st = m.rule(r.id) else { return .failed(m.error ?? (m.conflict != nil ? .conflict : .invalidRule)) }
    guard document?.id == sv.id else { return .saved }
    (sv.order, sv.groupID, sv.enabled) = (st.order, st.groupID, st.enabled)
    (document, baseline, io.baseRule, isNew, validation) = (sv, sv, st, false, nil)
    let unused = io.imports.subtracting(m.rules.referencedAssetIDs.union(Self.heldAssets(sv)))
    io.imports.subtract(unused)
    scheduleDiscard(unused)
    return .saved
  }
  @discardableResult func runImp<T>(
    _ id: UUID, work: () async throws -> T, onErr: (any Error) -> RulesEditorModel.ImportState,
    onStale: (T) -> Void = { _ in }, apply: (T, inout ActDraft, inout RuleDocument) -> Void
  ) async -> Bool {
    reconcile()
    guard let docID = document?.id, document?.actions.idx(id) != nil, !isBusy, importState != .importing else { return false }
    importState = .importing
    let val: T
    do { val = try await work() } catch { return (importState = onErr(error), false).1 }
    guard document?.id == docID, var ch = document, let i = ch.actions.idx(id) else {
      importState = .idle
      onStale(val)
      return false
    }
    var c = ch.actions[i]
    apply(val, &c, &ch)
    ch.actions[i] = c
    (document, importState) = (ch, .idle)
    if validation != nil { validation = ch.validate(limits: m.limits) }
    return true
  }
  func importFile(_ u: URL, forAction id: UUID) async { _ = await importFileOK(u, id) }
  func importFileOK(_ u: URL, _ id: UUID) async -> Bool {
    await runImp(id, work: { try await m.importManagedFile(from: u) },
      onErr: { e in
        let c = (e as? OwnedFileError)?.code ?? .ioFailure
        return (c == .cancelled || e is CancellationError) ? .idle : .failed(.importFailed(c))
      },
      onStale: { scheduleDiscard([$0.id]) }) { asset, c, ch in
      let prev = c.file.asset
      c.file.asset = asset
      suggestCT(u.lastPathComponent, in: &c)
      io.imports.insert(asset.id)
      io.assets[asset.id] = asset
      if let prev, prev.id != asset.id, io.imports.contains(prev.id), !Self.heldAssets(ch).contains(prev.id), !m.rules.referencedAssetIDs.contains(prev.id) {
        io.imports.remove(prev.id)
        scheduleDiscard([prev.id])
      }
    }
  }
  func convertMagicStringToReturnFile(forAction id: UUID) async {
    reconcile()
    guard let c = document?.actions.byID(id), let u = c.magicStringFileURL(), await importFileOK(u, id) else { return }
    update { $0.changeType(of: id, to: .returnFile) }
  }
  func chooseDirectory(_ u: URL, forAction id: UUID) async {
    await runImp(id, work: { try await m.makeDirectoryBookmark(for: u) }, onErr: { _ in .failed(.directoryFailed) }) { bm, c, _ in
      (c.directory.bookmark, c.directory.displayName) = (bm, u.lastPathComponent)
    }
  }
  func suggestCT(_ name: String, in c: inout ActDraft) {
    let t = RulesEditorModel.contentType(for: name)
    if let s = io.sugTypes[c.id], let i = c.file.headers.firstIndex(of: s) {
      c.file.headers[i].value = t
      io.sugTypes[c.id] = c.file.headers[i]
    } else if !c.file.headers.contains(where: { eqCI($0.name, "Content-Type") }) {
      let row = HdrRow(name: "Content-Type", value: t)
      c.file.headers.insert(row, at: 0)
      io.sugTypes[c.id] = row
    }
  }
  static func heldAssets(_ d: RuleDocument) -> Set<UUID> { Set(d.actions.flatMap { [$0.file.asset?.id].compactMap { $0 } + Array($0.referencedAssetIDs()) }) }
  func fetch(_ ids: Set<UUID>, for docID: UUID) {
    guard !ids.isEmpty else { return }
    let lookup = m.client.asset
    Task { @MainActor in
      for id in ids {
        guard let a = await lookup(id), document?.id == docID else { continue }
        io.assets[id] = a
        for kp in [\RuleEditorSession.document, \.baseline] {
          guard var ch = self[keyPath: kp] else { continue }
          for i in ch.actions.indices where ch.actions[i].file.asset?.id == id { ch.actions[i].file.asset = a }
          self[keyPath: kp] = ch
        }
      }
    }
  }
  func scheduleDiscard(_ ids: Set<UUID>) {
    guard !ids.isEmpty else { return }
    let (prev, mod) = (io.cleanup, m)
    io.cleanup = Task { @MainActor in
      await prev?.value
      await mod.discardManagedAssets(ids)
    }
  }
  func settled() async { await io.cleanup?.value }
}
