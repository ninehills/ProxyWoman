import Foundation
import Localization
import Observation

struct RuleResultLine: Equatable {
  enum Tone { case applied, attention }
  var text: String, tone: Tone
}
typealias OutcomeCardIndex = (UUID, Int, RuleOutcomeCode) -> Int?

enum RulePresentation {
  static let outcomeCodes: Set<RuleOutcomeCode> = [
    .patternTimedOut, .patternDisabled, .bodyNoMatch, .bodySkippedTooLarge, .bodySkippedNotText, .bodySkippedUndecodable,
    .bodySkippedBreakpoint, .bodySkippedLocalRoute, .bodySkippedNoBody, .bodySkippedUnavailable, .bodySkippedBusy,
    .bodySkippedAborted, .unknownSize, .appUnknown, .bodyTooLarge, .bodySkippedOnDisk, .bodySkippedStreaming,
    .statusSkippedLocal, .finalStop, .skippedAfterFinal, .occurrenceSkipped, .skippedByTool, .delayCapped, .editNoMatch,
    .notApplicableOffline, .requestActionVisibleOnly, .requestActionSkippedAtResponse, .responseAlreadyLocal, .rejected, .unsupportedUpgradeAction,
  ]
  static let actOuts: Set<RuleOutcomeCode> = [.finalStop, .skippedAfterFinal, .requestActionVisibleOnly, .requestActionSkippedAtResponse, .responseAlreadyLocal]
  static func matcherURL(_ m: RuleMatcher) -> String {
    let p = switch m.path { case .any: "/*" case .exact(let v), .wildcard(let v), .regex(let v): v case .prefix(let v): v + "*" }
    return (m.method.map { $0 + " " } ?? "") + (m.scheme ?? "*") + "://" + (m.hostPattern ?? "*") + (m.port.map { ":\($0)" } ?? "") + p
  }
  static func resolvedRuleName(_ id: UUID, ruleName: (UUID) -> String?) -> String { ruleName(id).map(displayName) ?? tr("ruleOutcome.unknownRule") }
  static func matchSummary(_ m: RuleMatcher) -> String {
    if m == RuleMatcher() { return rtr("summary.anyRequest") }
    let base = matcherURL(m), s = m.statusRange.map { rtr("summary.withStatus", base, $0.lowerBound, $0.upperBound) } ?? base
    let lbl: String? = switch (m.hostSyntax, m.path) { case (.wildcard, _), (.literal, .wildcard): rtr("summary.syntaxWildcard") case (.regex, _), (.literal, .regex): rtr("summary.syntaxRegex") default: nil }
    return lbl.map { rtr("summary.withSyntax", s, $0) } ?? s
  }
  static func matchSummary(of r: Rule) -> String {
    let f: (RuleMatcher, CMode)
    switch r.oldEditorForm {
    case .legacy(let s): f = (s.matcher, s.mode) case .annotation(let a): f = (a.matcher, a.mode)
    case nil: return r.conditions.rows.contains { if case .current = $0.evaluationPath { true } else { false } } ? ConditionPresentation.summary(r.conditions) : rtr("summary.conditionsCount", r.conditions.rows.count)
    }
    let s = matchSummary(f.0)
    return f.0 == RuleMatcher() || f.1 == .all ? s : rtr(f.1 == .any ? "summary.modeAny" : "summary.modeNone", s)
  }
  static func actionSummary(of r: Rule, assetName: (UUID) -> String?) -> String {
    guard r.actions.count == 1, let only = r.actions.first else { return rtr("summary.multiAction", r.actions.count) }
    func s(_ k: String) -> String { rtr("actionSummary.\(k)") }
    func f(_ k: String, _ a: CVarArg...) -> String { L10n.localizer.format("rules.actionSummary.\(k)", arguments: a) }
    return switch only.kind {
    case .returnFile(let a): f("mapLocal", assetName(a.assetID) ?? s("assetUnknown"), a.status) case .returnDirectory(let a, _): f("mapLocalDirectory", a.displayName)
    case .mapRemote(let a): f("mapRemote", "\(a.targetScheme)://\(a.targetHost):\(a.targetPort)" + ({ if case .replace(let p) = a.path { p } else { "" } }()))
    case .editHeaders(let d, let o): f("editHeaders.\(d.rawValue)", o.count) case .breakpoint(let d, let m): s("\(m == .fullBody ? "breakpointFullBody" : "breakpoint").\(d.rawValue)")
    case .rewriteStatus(let r): f("rewriteStatus", r.status)
    case .mark(let m): m.text.map { f("markText", FlowAnnotationPresentation.colourName(forHex: m.background), short($0)) } ?? f("mark", FlowAnnotationPresentation.colourName(forHex: m.background))
    case .comment(let c):
      c.mode == .clear ? s("comment.clear") : c.mode == .findReplace || c.mode == .regex
        ? f("comment.findReplace", short(c.text), short(c.replacement)) : f("comment.\(c.mode == .append ? "append" : "set")", short(c.text))
    case .hide: s("hide")
    case .modifyURL(let e):
      e.mode == .findReplace ? f("modifyURL.findReplace", short(e.find), short(e.replacement)) : f("modifyURL.\(e.mode.rawValue)", short(e.mode == .regex ? e.find : e.replacement))
    case .modifyQuery(let e): f("modifyQuery", e.operations.count) case .editCookies(let d, let o): f("editCookies.\(d.rawValue)", o.count)
    case .delay(let ms): f("delay", ms)
    case .returnHandwritten(let r): f("returnHandwritten", r.text.prefix { $0 != "\r" && $0 != "\n" }.split(separator: " ").dropFirst().first.flatMap { Int($0) } ?? 0)
    case .returnPreset(let r): f("returnPreset", tr(r.preset.titleKey)) case .closeConnection(let m): s("closeConnection.\(m == .graceful ? "graceful" : "reset")")
    case .returnConnectTunnel: s("returnConnectTunnel") case .magicString(let t): f("magicString", short(t)) case .noDecrypt: s("noDecrypt")
    case .rewriteBody(let d, let r):
      switch r.operation {
      case .findReplace: f("rewriteBody.\(d.rawValue)", short(r.find), short(r.replacement))
      case .setValue: f("rewriteBody.setValue", short(r.replacement)) case .clear: s("rewriteBody.clear")
      case .streamReplace: f("rewriteBody.streamReplace", short(r.streamJSONPath ?? ""), short(r.find), short(r.replacement))
      }
    }
  }
  static func searchFields(of r: Rule, assetName: (UUID) -> String?) -> [String] {
    [displayName(r.name), tr(RuleKind(r)?.localizationKey ?? "rules.kind.multiple"), matchSummary(of: r), actionSummary(of: r, assetName: assetName)]
  }
  static func short(_ s: String) -> String { s.count > 40 ? String(s.prefix(40)) + "…" : s }
  static func displayName(_ n: String) -> String { n.trimmed.isEmpty ? rtr("list.unnamed") : n }
  static func resultLines(_ m: RuleMatchSummary?, ruleName: (UUID) -> String?, cardIndex: OutcomeCardIndex? = nil) -> [RuleResultLine] {
    var seen: Set<RuleOutcome> = []
    return (m?.outcomes ?? []).compactMap { o in
      guard seen.insert(o).inserted else { return nil }
      let n = resolvedRuleName(o.ruleID, ruleName: ruleName)
      if o.code == .applied { return .init(text: o.actionIndex.map { tr("ruleOutcome.appliedAction", n, (cardIndex?(o.ruleID, $0, o.code) ?? $0) + 1) } ?? tr("ruleOutcome.applied", n), tone: .applied) }
      guard outcomeCodes.contains(o.code) else { return nil }
      let k = "ruleOutcome.\(o.code.rawValue)"
      return .init(text: actOuts.contains(o.code) ? tr(k, n, (cardIndex?(o.ruleID, o.actionIndex ?? 0, o.code) ?? (o.actionIndex ?? 0)) + 1) : tr(k, n), tone: .attention)
    }
  }
}
enum RuleEditorWindowPresentation {
  struct ClosePrompt: Equatable { var message, detail: String, canSave: Bool, saveTitle, discardTitle, cancelTitle: String }
  static func windowTitle(isNew: Bool) -> String { rtr("editor2.title.\(isNew ? "new" : "edit")") }
  static func autoName() -> String { rtr("builder.autoName") }
  static func headerModeTitle(_ m: CMode) -> String { rtr("builder.header.mode.\(m.rawValue)") }
  static func closePrompt(_ d: RuleEditorSession.CloseDecision) -> ClosePrompt? {
    let (msg, canSave): (String, Bool)
    switch d {
    case .closeNow: return nil
    case .askSave(let n): (msg, canSave) = (rtr("editor2.close.saveMessage", n.count <= 24 ? n : String(n.prefix(24)) + "…"), true)
    case .askDiscardOnly: (msg, canSave) = (rtr("editor2.close.invalidMessage"), false)
    }
    return .init(message: msg, detail: rtr("editor2.close.detail"), canSave: canSave,
      saveTitle: rtr("editor2.pending.save"), discardTitle: rtr("editor2.close.dontSave"), cancelTitle: rtr("editor2.pending.cancel"))
  }
  static func failureMessage(_ r: RuleEditorSession.SaveResult) -> String? {
    switch r {
    case .saved, .needsConfirmation: nil case .busy: rtr("editor2.busy") case .invalid: rtr("editor2.fixIssues")
    case .failed(.conflict): rtr("editor2.conflictInRulesWindow") case .failed(let e): e.message()
    }
  }
}
struct ConditionChoice: Equatable { var value, title: String, isLegacy = false }
enum ConditionRowPresentation {
  static func hint(field f: CField, name n: String?, op: COp) -> String? {
    switch (op == .inRange, f.valueKind(name: n) == .date) {
    case (true, true): rtr("editor2.hint.dateRange") case (true, false): rtr("editor2.hint.range") case (false, true): rtr("editor2.hint.date") case (false, false): nil
    }
  }
  static func nameTitle(field f: CField, name n: String) -> String {
    f == .certificate ? CertificateFieldPresentation.title(key: n) : (f == .clientApp && ["name", "path", "pid"].contains(n) ? rtr("condition.clientApp.\(n)") : n)
  }
  static func isReadOnly(_ r: ConditionRowDraft) -> Bool { r.isLegacyShape }
}
struct UpgradeNoticeItem: Equatable, Identifiable { var id: String, changeClass: MigrationChangeClass, higherID, lowerID: UUID, higherName, lowerName: String }
struct UpgradeNoticeSection: Equatable { var changeClass: MigrationChangeClass, titleKey, bodyKey: String, items: [UpgradeNoticeItem] }
struct UpgradeNoticePresentation: Equatable {
  var sections: [UpgradeNoticeSection], omittedPairCount = 0
  var showsAdvice: Bool { !sections.isEmpty }
  static func make(notice n: MigrationNotice?, ruleName: (UUID) -> String?) -> Self? {
    guard let n, n.listsAffectedRules else { return nil }
    var names: [UUID: String] = [:], byC: [MigrationChangeClass: [UpgradeNoticeItem]] = [:], seen = Set<MigrationPair>()
    func nm(_ id: UUID) -> String {
      if let k = names[id] { return k }
      let r = RulePresentation.resolvedRuleName(id, ruleName: ruleName)
      names[id] = r
      return r
    }
    for p in n.report.pairs where seen.insert(p).inserted {
      byC[p.changeClass, default: []].append(.init(id: "\(p.changeClass.rawValue):\(p.higherRuleID.uuidString):\(p.lowerRuleID.uuidString)",
        changeClass: p.changeClass, higherID: p.higherRuleID, lowerID: p.lowerRuleID, higherName: nm(p.higherRuleID), lowerName: nm(p.lowerRuleID)))
    }
    let secs = byC.keys.sorted { $0.rawValue < $1.rawValue }.map { c in
      let k = c == .finalAction ? "class1" : c == .laterSeesEarlier ? "class2" : "class3"
      return UpgradeNoticeSection(changeClass: c, titleKey: "rules.upgrade.\(k).title", bodyKey: "rules.upgrade.\(k).body", items: byC[c] ?? [])
    }
    return .init(sections: secs, omittedPairCount: max(0, n.omittedPairCount))
  }
  func pairText(_ i: UpgradeNoticeItem) -> String { rtr("upgrade.pair", i.higherName, i.lowerName) }
  func introText() -> String { sections.isEmpty ? rtr("upgrade.introUnlisted", omittedPairCount) : rtr("upgrade.intro") }
  func omittedText() -> String? { omittedPairCount > 0 && !sections.isEmpty ? rtr("upgrade.omitted", omittedPairCount) : nil }
}
extension MigrationNotice { var listsAffectedRules: Bool { !report.isEmpty || omittedPairCount > 0 } }
struct DefaultTemplatePresentation: Sendable {
  let gNames: [DefaultTemplateGroupKey: String], rNames: [DefaultTemplateRuleKey: String], legacy: LegacyTemplateTexts
  init(localizer l: Localizer = L10n.localizer) {
    gNames = Dictionary(uniqueKeysWithValues: DefaultTemplateGroupKey.allCases.map { ($0, l.string("rules.defaultTemplate.group.\($0)")) })
    rNames = Dictionary(uniqueKeysWithValues: DefaultTemplateRuleKey.allCases.map { ($0, l.string("rules.defaultTemplate.rule.\($0)")) })
    legacy = .init(groupName: l.string("rules.template.group"), name: { l.string("rules.template.\($0.rawValue).name") }, note: { l.string("rules.template.\($0.rawValue).note") })
  }
  func groupName(_ k: DefaultTemplateGroupKey) -> String { gNames[k] ?? "" }
  func ruleName(_ k: DefaultTemplateRuleKey) -> String { rNames[k] ?? "" }
  func templateSet() -> DefaultTemplateSet { DefaultTemplateCatalog.build(groupName: groupName, ruleName: ruleName) }
}
struct RulePackClient: Sendable {
  var read: @Sendable (URL) async throws -> RulePackPreview
  var export: @Sendable (Set<UUID>?, [RuleGroup], [Rule]) async throws -> RulePackExport
  var write: @Sendable (Data, URL) async throws -> Void
  static func live(assets: ManagedAssetStore, limits l: RLim, appVersion v: String) -> Self {
    .init(
      read: { u in
        try await runDetached {
          do { return try RulePackReader.inspect(fileAt: u, limits: l) } catch let e as RulePackError { throw e } catch { throw RulePackError.readFailed }
        }
      },
      export: { try await RulePackExporter.export(groups: $1, rules: $2, selection: $0, assets: assets, limits: l, appVersion: v, now: Date()) },
      write: { d, u in try await runDetached { try d.write(to: u, options: .atomic) } })
  }
}
enum RulePackPresentation {
  struct Preview: Equatable { var fileName, groupName, note: String, lines, warnings: [String] }
  static func preview(plan p: RulePackImportPlan, fileName: String) -> Preview {
    let fb = p.assets.map(\.size)
    let ls = [rtr("import.summary.rules", p.importedRuleCount), rtr("import.summary.groups", p.importedGroupCount)]
      + (fb.isEmpty ? [] : [rtr("import.summary.files", fb.count, byteCount(fb.reduce(0, +)))])
    let ws = [(p.liftedGroupCount, "lifted"), (p.breakpointRuleCount, "breakpointsDisabled"), (p.ignoredAssetCount, "ignoredFiles")]
      .compactMap { $0.0 > 0 ? rtr("import.warning.\($0.1)", $0.0) : nil }
    return .init(fileName: fileName, groupName: p.wrapper.name, note: rtr("import.note.newGroup", p.wrapper.name), lines: ls, warnings: ws)
  }
  static func message(_ e: RulePackError) -> String {
    switch e {
    case .newerVersion(let s): rtr("pack.error.newerVersion", s) case .tooLarge(let l): rtr("pack.error.tooLarge", byteCount(Int64(l)))
    case .assetTooLarge(let l): rtr("pack.error.assetTooLarge", byteCount(Int64(l))) case .invalidRule(let i): rtr("pack.error.invalidRule", i + 1)
    case .tooManyRules(let h, let l): rtr("pack.error.tooManyRules", h, l) case .farxUnsupported: rtr("import.error.farxUnsupported") default: rtr("pack.error.\(e)")
    }
  }
  static func finished(rules r: Int, groups g: Int) -> String { rtr("import.done", r, g) }
  static func exported(rules r: Int, groups g: Int) -> String { rtr("export.done", r, g) }
  static func skippedTitle(count c: Int) -> String { rtr("export.skipped.title", c) }
  static func skippedLines(_ skipped: [SkippedRule]) -> [String] {
    skipped.map { r in
      let k = r.reason == .directoryMapping ? "directory" : r.reason == .assetUnavailable ? "assetUnavailable" : r.reason == .assetTooLarge ? "assetTooLarge" : "noteTooLong"
      return rtr("export.skipped.\(k)", trunc(r.name))
    }
  }
  static func trunc(_ s: String) -> String {
    var (kept, n) = ("", 0)
    for ch in s {
      let sz = ch.utf8.count
      if n + sz > 80 { break }
      kept.append(ch)
      n += sz
    }
    return kept
  }
  static func groupName(forFile f: String) -> String {
    let base = (f as NSString).deletingPathExtension
    return rtr("import.groupName", trunc(base.isEmpty ? f : base))
  }
  static func byteCount(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}
@MainActor @Observable final class RulePackImporter {
  enum Phase: Equatable {
    case idle, reading(fileName: String), preview(RulePackPresentation.Preview), importing(done: Int, total: Int)
    case finished(rules: Int, groups: Int, wrapperID: UUID), failed(RulePackError)
  }
  struct IO {
    let model: RulesEditorModel, client: RulePackClient
    var gen = 0, fileName = "", committing = false, loaded: RulePackPreview? = nil
    var readTask: Task<RulePackPreview, any Error>? = nil, copyTask: Task<ManagedAsset, any Error>? = nil
  }
  private(set) var phase: Phase = .idle
  @ObservationIgnored var io: IO
  init(model: RulesEditorModel, client: RulePackClient) { io = .init(model: model, client: client) }
  func begin(file u: URL) async {
    guard phase == .idle, io.model.canMutate else { return }
    io.fileName = u.lastPathComponent
    guard u.pathExtension.low != "farx" else { return (phase = .failed(.farxUnsupported)) }
    io.gen += 1
    let (mine, acc, pc) = (io.gen, io.model.fileAccess, io.client)
    phase = .reading(fileName: io.fileName)
    let t = Task.detached(priority: .userInitiated) { try await acc.withAccess(to: u) { try await pc.read(u) } }
    io.readTask = t
    do {
      let p = try await withTaskCancellationHandler { try await t.value } onCancel: { t.cancel() }
      guard mine == io.gen else { return }
      let plan = try await makePlan(p)
      guard mine == io.gen else { return }
      (io.loaded, phase) = (p, .preview(RulePackPresentation.preview(plan: plan, fileName: io.fileName)))
    } catch { if mine == io.gen { phase = .failed(packError(error)) } }
    io.readTask = nil
  }
  func confirm() async {
    guard case .preview = phase, let prev = io.loaded, io.model.canMutate else { return }
    io.gen += 1
    let mine = io.gen
    io.model.isBusy = true
    defer { io.model.endBusy() }
    var imp: [UUID: UUID] = [:]
    func disc() async { await io.model.discardManagedAssets(Set(imp.values)) }
    let plan: RulePackImportPlan
    do {
      plan = try await makePlan(prev)
      guard mine == io.gen else { return }
      phase = .importing(done: 0, total: plan.assets.count)
      for (i, a) in plan.assets.enumerated() {
        guard mine == io.gen else { throw CancellationError() }
        imp[a.newID] = try await copy(a, from: prev).id
        guard mine == io.gen else { throw CancellationError() }
        phase = .importing(done: i + 1, total: plan.assets.count)
      }
    } catch {
      await disc()
      if mine == io.gen { phase = .failed(packError(error)) }
      return
    }
    var final = plan
    for i in final.rules.indices {
      for j in final.rules[i].actions.indices {
        if case .returnFile(var l) = final.rules[i].actions[j].kind, let id = imp[l.assetID] {
          l.assetID = id
          final.rules[i].actions[j].kind = .returnFile(l)
        }
      }
    }
    guard mine == io.gen else { return await disc() }
    io.committing = true
    let saved = await io.model.commitImport(final)
    io.committing = false
    if saved { (io.loaded, phase) = (nil, .finished(rules: plan.importedRuleCount, groups: plan.importedGroupCount, wrapperID: plan.wrapper.id)) }
    else {
      await disc()
      phase = .failed(.saveFailed)
    }
  }
  func cancel() {
    guard !io.committing else { return }
    io.gen += 1
    io.readTask?.cancel()
    io.copyTask?.cancel()
    (io.loaded, phase) = (nil, .idle)
  }
  func dismiss() { if case .finished = phase { (io.loaded, phase) = (nil, .idle) } else if case .failed = phase { (io.loaded, phase) = (nil, .idle) } }
  func makePlan(_ p: RulePackPreview) async throws -> RulePackImportPlan {
    let m = io.model, snap = RuleSnapshot(revision: m.revision, groups: m.groups, rules: m.rules)
    let (w, lim, live) = (RulePackPresentation.groupName(forFile: io.fileName), m.limits, m.liveBreakpoints)
    return try await runDetached { try RulePackTransform.plan(p, into: snap, wrapperName: w, limits: lim, breakpointsLive: live) }
  }
  func copy(_ a: RulePackImportPlan.PlannedAsset, from p: RulePackPreview) async throws -> ManagedAsset {
    guard let e = p.assets.first(where: { $0.id == a.oldID }) else { throw RulePackError.missingAsset }
    let (name, sz, repo) = (a.displayName.isEmpty ? rtr("import.defaultAssetName") : a.displayName, a.size, io.model.client)
    let t = Task.detached(priority: .userInitiated) { () -> ManagedAsset in
      let d = try p.assetData(e)
      guard Int64(d.count) == sz else { throw RulePackError.assetMismatch }
      return try await repo.importStream(sz, name) { off, maxB in
        try Task.checkCancellation()
        let s = d.startIndex + Int(off)
        return d.subdata(in: s..<min(d.endIndex, s + maxB))
      }
    }
    io.copyTask = t
    defer { io.copyTask = nil }
    return try await withTaskCancellationHandler { try await t.value } onCancel: { t.cancel() }
  }
  func packError(_ e: any Error) -> RulePackError {
    switch e {
    case let e as RulePackError: e case is CancellationError: .cancelled
    case let e as ZipError: RulePackError(e, limits: io.model.limits) case is OwnedFileError: .saveFailed default: .readFailed
    }
  }
}
