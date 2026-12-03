import Foundation

enum HandwrittenCounter {
  static func bytes(_ t: String) -> Int { t.utf8.count }
  static func isOver(_ t: String, limit l: Int) -> Bool { t.utf8.count > l }
}
extension BodyRewriteOperation { var titleKey: String { "rules.bodyOperation.\(rawValue)" } }
extension ActionType.Side { var titleKey: String { self == .none ? "rules.side.neither" : "rules.side.\(self)" } }
struct ActionMenuItem: Equatable, Identifiable {
  var type: ActType, direction: ConditionDirection, reason: ActType.Reason?
  var id: String { type.id }
  var isAvailable: Bool { reason == nil }
}
struct ActionMenuSection: Equatable, Identifiable {
  var index: Int, items: [ActionMenuItem]
  var id: Int { index }
}
enum ActionMenuPresentation {
  static let defaultNewType = ActType.mark
  static let rawGroups: [[ActType]] = [
    [.mark], [.modifyURL, .modifyQuery, .rewriteStatus], [.rewriteRequestBody, .rewriteResponseBody],
    [.editRequestHeaders, .editResponseHeaders], [.editRequestCookies, .editResponseCookies],
    [.requestBreakpoint, .responseBreakpoint], [.returnFile, .returnHandwritten, .returnPreset, .returnConnectTunnel],
    [.hide, .noDecrypt], [.closeConnectionGraceful, .closeConnectionReset], [.delay], [.comment], [.magicString],
  ]
  static func sections(availability av: (ActType) -> ActType.Availability) -> [ActionMenuSection] {
    rawGroups.enumerated().map { i, g in
      .init(index: i, items: g.map { t in .init(type: t, direction: t.direction, reason: { if case .unavailable(let x) = av(t) { x } else { nil } }()) })
    }
  }
}
enum RuleBuilderPresentation {
  struct StopProcessing: Equatable { var isOn, isLocked: Bool, reasonKey: String? = nil }
  static func stopProcessing(for a: ActDraft) -> StopProcessing { a.isIntrinsicallyFinal ? .init(isOn: true, isLocked: true, reasonKey: "rules.builder.stop.lockedReason") : .init(isOn: a.isFinal, isLocked: false) }
  static func stopProcessingHintKey(for a: ActDraft) -> String { a.isIntrinsicallyFinal ? "rules.builder.stop.lockedReason" : "rules.builder.stop.help" }
  static func canSave(hasDocument d: Bool, isBusy b: Bool, isImporting i: Bool) -> Bool { d && !b && !i }
}
struct ActionModeItem: Equatable { var id, title: String, isLegacy: Bool }
enum ActionFindControl: Equatable { case none, singleLine(suggestions: Bool), multiLine }
enum ActionValueControl: Equatable { case none, line(placeholder: String), bigEditor, multiLine, multiLineReplace(placeholder: String) }
enum ActionKeyControl: Equatable { case none, autocomplete(placeholder: String) }
struct BodyEditorLanguage: Equatable, Identifiable {
  var id, title: String
  static let ids = ["plaintext", "json", "css", "xml", "html", "typescript"]
  static func all() -> [Self] { ids.map { .init(id: $0, title: rtr("action.language.\($0)")) } }
  static func entryID(forStored s: String?) -> String { s == "javascript" ? "typescript" : s.flatMap { ids.contains($0) ? $0 : nil } ?? "plaintext" }
}
struct PredefinedResponseItem: Equatable, Identifiable {
  var preset: PresetResponse.Preset, title: String, isLegacy: Bool
  var id: String { preset.rawValue }
}
struct ActionEditorDescriptor: Equatable {
  var type: ActType, keyControl: ActionKeyControl, showsKeyCase, keyCaseOn, showsValueCase: Bool
  var modes: [ActionModeItem], selectedMode, selectedLanguage, legacyNoteKey: String?
  var find: ActionFindControl, value: ActionValueControl, languages: [BodyEditorLanguage], maxValueCharacters: Int?
  var presetGroups: [[PredefinedResponseItem]], showsPresetLocation, showsPresetChallenge, showsPresetBody, showsMarkText: Bool
  var backgroundChoices, foregroundChoices: [MarkColorChoice]
  var showsBodyScope, showsStreamJSONPath, showsIncludeLocalResponses, showsURLPreserveCredentials: Bool
  let magicPath: String?
  var offersReturnFile: Bool { magicPath.map { ActDraft.isExistingRegularFile(atPath: $0) } ?? false }
  var hint: String
  var showsValue: Bool { value != .none }
  static let presets: [PresetResponse.Preset] = [
    .emptyHTML200, .gif200, .transparentPixel200, .noContent204, .found302, .seeOther303, .notModified304, .temporaryRedirect307,
    .unauthorized401, .digestAuth401, .forbidden403, .notFound404, .proxyAuthRequired407, .unreachable502,
  ]
  init(draft d: ActDraft) {
    let (t, m) = (d.type, d.modeID), k = m.flatMap { Self.modeKind(t, $0) }, isB = d.isBody, isP = t == .returnPreset, isM = t == .mark
    (type, hint, showsKeyCase, keyCaseOn, selectedMode) = (t, tr(t.hintKey), Self.hasKey(t), d.keyCaseOn ?? false, m)
    modes = Self.modes(t, cur: m)
    keyControl = showsKeyCase ? .autocomplete(placeholder: rtr("action.key.all")) : .none
    find = (k == .findReplace || k == .regex || k == .streamReplace) ? ((k == .regex || k == .streamReplace || isB) ? .multiLine : .singleLine(suggestions: true)) : .none
    showsValueCase = find != .none
    value = Self.value(t, k, isBody: isB)
    let big = value == .bigEditor
    (languages, selectedLanguage) = (big ? BodyEditorLanguage.all() : [], big ? BodyEditorLanguage.entryID(forStored: d.body.editorLanguage) : nil)
    maxValueCharacters = t == .rewriteStatus ? RewriteStatusAction.maxTextCharacters : nil
    presetGroups = isP ? Self.presetGroups(including: d.preset) : []
    (showsPresetLocation, showsPresetChallenge, showsPresetBody) = (isP && PresetResponse(preset: d.preset).requiresLocation, isP && !d.presetChallenge.isEmpty, isP && !d.presetBody.isEmpty)
    backgroundChoices = isM ? MarkColorCatalog.choices(including: d.mark.backgroundChoice) : []
    foregroundChoices = isM ? MarkColorCatalog.choices(including: d.mark.foregroundChoice) : []
    showsMarkText = isM && !d.mark.text.isEmpty
    legacyNoteKey = (t == .requestBreakpoint || t == .responseBreakpoint) && d.breakpointMode != .headers ? "rules.action.legacy.fullBody" : nil
    (showsBodyScope, showsStreamJSONPath) = (value != .none && isB && d.body.scope != .all, t == .rewriteResponseBody && k == .streamReplace)
    (showsIncludeLocalResponses, showsURLPreserveCredentials) = (t == .rewriteStatus && d.status.includeLocalResponses, t == .modifyURL && d.url.preserveCredentials)
    magicPath = d.isLocalFilePathText ? d.magicStringExpandedPath : nil
  }
  enum ModeKind { case set, findReplace, regex, streamReplace, addIfMissing, appendToValue, remove, legacy }
  static func hasKey(_ t: ActType) -> Bool { [.editRequestHeaders, .editResponseHeaders, .editRequestCookies, .editResponseCookies, .modifyQuery].contains(t) }
  static func presetGroups(including cur: PresetResponse.Preset) -> [[PredefinedResponseItem]] {
    var out: [[PredefinedResponseItem]] = []
    for p in presets {
      let it = PredefinedResponseItem(preset: p, title: tr(p.titleKey), isLegacy: false)
      if out.last?.first?.title.first == it.title.first { out[out.count - 1].append(it) } else { out.append([it]) }
    }
    if !presets.contains(cur) { out.append([.init(preset: cur, title: rtr("editor3.legacyOption", tr(cur.titleKey)), isLegacy: true)]) }
    return out
  }
  static func modeKind(_ t: ActType, _ id: String) -> ModeKind? {
    switch (t, id) {
    case (_, "set"), (_, "setValue"): .set case (_, "findReplace"): .findReplace case (_, "regex"): .regex
    case (_, "streamReplace"): .streamReplace case (_, "addIfMissing"): .addIfMissing case (.modifyURL, "append"), (.comment, "append"), (_, "appendToValue"): .appendToValue
    case (_, "remove"), (_, "clear"): .remove case (.editRequestHeaders, "append"), (.editResponseHeaders, "append"), (.modifyQuery, "add"): .legacy
    default: nil
    }
  }
  static func modes(_ t: ActType, cur: String?) -> [ActionModeItem] {
    func it(_ id: String, _ k: String, legacy: Bool = false) -> ActionModeItem {
      let s = tr(k)
      return .init(id: id, title: legacy ? rtr("editor3.legacyOption", s) : s, isLegacy: legacy)
    }
    func keyed(_ pre: String, legacy: KeyedMethod?) -> [ActionModeItem] {
      KeyedMethod.standard.map { it($0.rawValue, "\(pre).\($0.rawValue)") } + (legacy.flatMap { cur == $0.rawValue ? [it($0.rawValue, "\(pre).\($0.rawValue)", legacy: true)] : nil } ?? [])
    }
    return switch t {
    case .modifyQuery: keyed("rules.queryMethod", legacy: .add) case .editRequestHeaders, .editResponseHeaders: keyed("rules.headerMethod", legacy: .append)
    case .editRequestCookies, .editResponseCookies: keyed("rules.cookieMethod", legacy: nil)
    case .comment: [CommentAction.Mode.set, .findReplace, .regex, .addIfMissing, .append, .clear].map { it($0.rawValue, $0.localizationKey) }
    case .rewriteRequestBody: [BodyMode.setValue, .findReplace, .regex, .remove].map { it($0.rawValue, $0.titleKey) }
    case .rewriteResponseBody: BodyMode.allCases.map { it($0.rawValue, $0.titleKey) }
    case .modifyURL: [URLEditAction.Mode.set, .findReplace, .regex, .append].map { it($0.rawValue, $0.titleKey) }
    default: []
    }
  }
  static func value(_ t: ActType, _ k: ModeKind?, isBody: Bool) -> ActionValueControl {
    func ph(_ s: String) -> String { rtr("action.placeholder.\(s)") }
    if t == .rewriteStatus { return .line(placeholder: ph("status")) }
    if t == .delay { return .line(placeholder: ph("milliseconds")) }
    if t == .magicString { return .multiLine }
    guard let k, k != .remove, t == .modifyURL || t == .comment || isBody || hasKey(t) else { return .none }
    if isBody, k == .set || k == .findReplace { return .bigEditor }
    return switch k {
    case .streamReplace: .multiLineReplace(placeholder: ph("replaceWith")) case .findReplace, .regex: .line(placeholder: ph("replaceWith"))
    case .appendToValue: .line(placeholder: ph("append")) default: .line(placeholder: ph("set"))
    }
  }
}
extension ActionDraft {
  var modeID: String? {
    switch type {
    case .modifyURL: url.mode.rawValue case .modifyQuery, .editRequestHeaders, .editResponseHeaders, .editRequestCookies, .editResponseCookies: keyed.op.rawValue
    case .rewriteRequestBody, .rewriteResponseBody: body.mode.rawValue case .comment: comment.mode.rawValue default: nil
    }
  }
  mutating func setMode(_ id: String) {
    switch type {
    case .modifyURL: if let m = URLEditAction.Mode(rawValue: id) { url.mode = m }
    case .modifyQuery: if let m = KeyedMethod(rawValue: id), m != .append { keyed.op = m }
    case .editRequestHeaders, .editResponseHeaders: if let m = KeyedMethod(rawValue: id), m != .add { keyed.op = m }
    case .editRequestCookies, .editResponseCookies: if let m = KeyedMethod(rawValue: id), !m.isLegacy { keyed.op = m }
    case .rewriteRequestBody: if let m = BodyMode(rawValue: id), m != .streamReplace { body.mode = m }
    case .rewriteResponseBody: if let m = BodyMode(rawValue: id) { body.mode = m }
    case .comment: if let m = CommentAction.Mode(rawValue: id) { comment.mode = m }
    default: break
    }
  }
  var isIntrinsicallyFinal: Bool {
    guard type == .magicString else { return type.isIntrinsicallyFinal }
    if MagicStringAction.isExit(magicText) { return true }
    return if case .success(let k) = MagicStringAction.resolve(magicText) { k.isIntrinsicallyFinal } else { false }
  }
  mutating func setEditorLanguage(_ id: String) { body.editorLanguage = id == "plaintext" ? nil : id }
  var isLocalFilePathText: Bool { if type == .magicString, case .failure(.localFilePath) = MagicStringAction.resolve(magicText.trimmedLines) { true } else { false } }
  func magicStringFileURL(fileManager fm: FileManager = .default) -> URL? {
    guard isLocalFilePathText, let p = magicStringExpandedPath, Self.isExistingRegularFile(atPath: p, fileManager: fm) else { return nil }
    return URL(fileURLWithPath: p)
  }
  var magicStringExpandedPath: String? { type == .magicString ? (magicText.trimmedLines as NSString).expandingTildeInPath : nil }
  static func isExistingRegularFile(atPath p: String, fileManager fm: FileManager = .default) -> Bool {
    var isDir: ObjCBool = false
    return fm.fileExists(atPath: p, isDirectory: &isDir) && !isDir.boolValue
  }
}
