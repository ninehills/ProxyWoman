import Foundation

enum ActionType: String, CaseIterable, Identifiable {
  case modifyURL, modifyQuery, editRequestHeaders, editRequestCookies, rewriteRequestBody, mapRemote, requestBreakpoint, delay
  case rewriteStatus, editResponseHeaders, editResponseCookies, rewriteResponseBody, responseBreakpoint, returnFile, returnDirectory, returnHandwritten, returnPreset
  case closeConnectionGraceful, closeConnectionReset, returnConnectTunnel, noDecrypt, hide, mark, comment, magicString
  enum Side { case request, response, both, none }
  enum Reason: String { case requestSideAtResponsePoint, onlyAnnotationAtCompletion, needsConnectPointConditions, connectOnlyMixed }
  enum Availability: Equatable { case available, unavailable(Reason) }
  struct Traits: Equatable { var isConnectOnly, canRunAtConnect, isAnnotation: Bool }
  var id: String { rawValue }
  var titleKey: String { "rules.actionType.\(rawValue)" }
  var hintKey: String { "rules.actionType.\(rawValue).hint" }
  static let resp: Set<Self> = [.rewriteStatus, .editResponseHeaders, .editResponseCookies, .rewriteResponseBody, .responseBreakpoint]
  static let both: Set<Self> = [.delay, .returnFile, .returnHandwritten, .returnPreset, .closeConnectionGraceful, .closeConnectionReset, .magicString]
  static let finals: Set<Self> = [.returnFile, .returnDirectory, .hide, .returnHandwritten, .returnPreset, .closeConnectionGraceful, .closeConnectionReset, .returnConnectTunnel, .noDecrypt]
  var side: Side { Self.resp.contains(self) ? .response : Self.both.contains(self) ? .both : isAnnotation ? .none : .request }
  var isIntrinsicallyFinal: Bool { Self.finals.contains(self) }
  var isConnectOnly: Bool { self == .noDecrypt || self == .returnConnectTunnel }
  var canRunAtConnect: Bool { isAnnotation || isConnectOnly || self == .closeConnectionGraceful || self == .closeConnectionReset }
  var isAnnotation: Bool { self == .hide || self == .mark || self == .comment }
  var traits: Traits { .init(isConnectOnly: isConnectOnly, canRunAtConnect: canRunAtConnect, isAnnotation: isAnnotation) }
  var direction: ConditionDirection { side == .request ? .request : side == .response ? .response : .both }
  var isLegacyOnly: Bool { self == .mapRemote || self == .returnDirectory }
  init?(_ kind: ActKind) {
    self = switch kind {
    case .modifyURL: .modifyURL case .modifyQuery: .modifyQuery case .mapRemote: .mapRemote case .delay: .delay
    case .rewriteStatus: .rewriteStatus case .returnFile: .returnFile case .returnDirectory: .returnDirectory
    case .returnHandwritten: .returnHandwritten case .returnPreset: .returnPreset case .returnConnectTunnel: .returnConnectTunnel
    case .noDecrypt: .noDecrypt case .hide: .hide case .mark: .mark case .comment: .comment case .magicString: .magicString
    case .editHeaders(let d, _): d == .request ? .editRequestHeaders : .editResponseHeaders case .editCookies(let d, _): d == .request ? .editRequestCookies : .editResponseCookies
    case .rewriteBody(let d, _): d == .request ? .rewriteRequestBody : .rewriteResponseBody case .breakpoint(let d, _): d == .request ? .requestBreakpoint : .responseBreakpoint
    case .closeConnection(let m): m == .graceful ? .closeConnectionGraceful : .closeConnectionReset
    }
  }
  func traits(of k: ActKind?) -> Traits {
    guard self == .magicString, case .magicString(let t)? = k, case .success(let r) = MagicStringAction.resolve(t) else { return traits }
    return .init(isConnectOnly: r.isConnectOnly, canRunAtConnect: r.canRunAtConnect, isAnnotation: r.isAnnotation)
  }
  func availability(of t: Traits, at pt: EvaluationPoint, conditionsAreConnectOnly cc: Bool, siblings s: [Traits]) -> Availability {
    if pt == .completion, !t.isAnnotation { return .unavailable(.onlyAnnotationAtCompletion) }
    if t.isConnectOnly, !cc { return .unavailable(.needsConnectPointConditions) }
    return (!t.canRunAtConnect && s.contains(where: \.isConnectOnly)) || (t.isConnectOnly && s.contains { !$0.canRunAtConnect }) ? .unavailable(.connectOnlyMixed) : .available
  }
  static func explanationKey(_ r: Reason) -> String { "rules.unavailable.\(r.rawValue)" }
}
enum ActionCardState: Equatable {
  case active, final, unreachable, requestVisibleOnly, requestSkippedAtResponse, blocked(ActType.Reason)
  var labelKey: String? { self == .final ? "rules.card.final" : self == .unreachable ? "rules.card.unreachable" : nil }
  var explanationKey: String? {
    switch self {
    case .active, .final: nil case .requestVisibleOnly: "rules.card.requestVisibleOnly"
    case .requestSkippedAtResponse: "rules.card.requestSkippedAtResponse" case .unreachable: "rules.card.afterFinal" case .blocked(let r): ActType.explanationKey(r)
    }
  }
}
struct ActionCardNotice: Hashable {
  var warning: ActionExecutionWarning, textKey: String
  var isError: Bool { warning.isError }
}
enum ActionBanner {
  case errors, warnings
  var textKey: String { self == .errors ? "rules.banner.actionsErrors" : "rules.banner.actionsWarnings" }
}
struct ActionCardAnalysis: Equatable {
  typealias Result = Self
  var states: [ActionCardState], notices: [[ActionCardNotice]], banner: ActionBanner?
  static func analyze(rule: Rule, types: [ActType], conditionsAreConnectOnly cc: Bool) -> Self {
    let (pt, found) = (rule.conditions.judgmentPoint, RuleValidation.executionWarnings(rule)), ts = zip(types, rule.actions).map { $0.traits(of: $1.kind) }
    var states: [ActionCardState] = [], notices: [[ActionCardNotice]] = []
    for (i, a) in rule.actions.enumerated() {
      let ws = found[i] ?? [], res: ActKind = if case .magicString(let t) = a.kind, case .success(let k) = MagicStringAction.resolve(t) { k } else { a.kind }
      notices.append(ws.map { .init(warning: $0, textKey: key($0, res)) })
      guard types.indices.contains(i) else {
        states.append(.active)
        continue
      }
      var sibs = ts
      sibs.remove(at: i)
      if case .unavailable(let r) = types[i].availability(of: ts[i], at: pt, conditionsAreConnectOnly: cc, siblings: sibs) { states.append(.blocked(r)) }
      else if ws.contains(.afterFinalAction) { states.append(.unreachable) }
      else if ws.contains(.requestActionVisibleOnly) { states.append(RecordedRequestEditing.appliesToRecord(res) ? .requestVisibleOnly : .requestSkippedAtResponse) }
      else {
        let ex = if case .magicString(let t) = a.kind { MagicStringAction.isExit(t) } else { false }
        states.append(ex || RAct(res, isFinal: a.isFinal).isFinalEffective ? .final : .active)
      }
    }
    let all = notices.joined()
    return .init(states: states, notices: notices, banner: all.contains(where: \.isError) ? .errors : all.isEmpty ? nil : .warnings)
  }
  static func key(_ w: ActionExecutionWarning, _ r: ActKind) -> String {
    switch w {
    case .requestActionVisibleOnly: RecordedRequestEditing.appliesToRecord(r) ? "rules.card.requestVisibleOnly" : "rules.card.requestSkippedAtResponse"
    case .matchPointUncertain: "rules.notice.matchPointUncertain" case .requestActionAfterResponseAction: "rules.notice.requestAfterResponse"
    case .noDecryptNeedsSimpleConditions: "rules.notice.noDecryptConditions" case .multipleManualResponses: "rules.notice.multipleManualResponses"
    case .afterFinalAction: "rules.card.afterFinal"
    }
  }
}
enum ActionField: Hashable {
  case urlFind, urlReplacement, queryRow(UUID), cookieRow(UUID), headerRow(UUID), bodyStreamJSONPath, bodyFind, bodyReplacement
  case targetScheme, targetHost, targetPort, targetPath, status, delay, magicString, handwritten, presetLocation, presetChallenge, presetBody, directory, file, directoryPrefix
  case markColor, markForeground, markText, commentText, commentFind, commentReplacement, type, final
}
enum ActionWarning { case contentLengthCorrected, hideCutsLowerRules, markTextColorNeedsBackground }
struct ActionBuildResult: Equatable { var action: RAct? = nil, issues: [ActField: DraftIss] = [:], warnings: [ActionWarning] = [] }
enum KeyedMethod: String {
  case set, findReplace, regex, addIfMissing, appendToValue, remove, append, add
  static let standard: [Self] = [.set, .findReplace, .regex, .addIfMissing, .appendToValue, .remove]
  var isLegacy: Bool { self == .append || self == .add }
  var allowsEmptyName: Bool { self != .addIfMissing && !isLegacy }
}
struct KeyedRow: Identifiable, Equatable {
  var id = UUID(), op = KeyedMethod.set, key = "", val = "", rep = "", cs = false, keyCS: Bool? = nil
  var isPristine: Bool { op == .set && key.isEmpty && val.isEmpty && rep.isEmpty && !cs && keyCS == nil }
}
extension KeyedRow {
  init(_ m: KeyedMethod, _ n: String, _ f: Bool?, _ v: String = "", _ r: String = "", _ c: Bool = false) {
    self.init(op: m, key: n, val: v, rep: r, cs: c, keyCS: f)
  }
  init(_ e: HeaderEdit) {
    switch e {
    case .set(let n, let v, let f): self.init(.set, n, f, v) case .addIfMissing(let n, let v, let f): self.init(.addIfMissing, n, f, v)
    case .append(let n, let v, let f): self.init(.append, n, f, v) case .appendToValue(let n, let t, let f): self.init(.appendToValue, n, f, t)
    case .findReplace(let n, let x, let r, let c, let f): self.init(.findReplace, n, f, x, r, c)
    case .regex(let n, let p, let r, let c, let f): self.init(.regex, n, f, p, r, c) case .remove(let n, let f): self.init(.remove, n, f)
    }
  }
  init(_ e: QueryEdit) {
    switch e {
    case .set(let n, let v, let f): self.init(.set, n, f, v) case .add(let n, let v, let f): self.init(.add, n, f, v)
    case .remove(let n, let f): self.init(.remove, n, f) case .addIfMissing(let n, let v, let f): self.init(.addIfMissing, n, f, v)
    case .appendToValue(let n, let t, let f): self.init(.appendToValue, n, f, t) case .findReplace(let n, let x, let r, let c, let f): self.init(.findReplace, n ?? "", f, x, r, c)
    case .regex(let n, let p, let r, let c, let f): self.init(.regex, n ?? "", f, p, r, c)
    }
  }
  init(_ e: CookieEdit) {
    switch e {
    case .set(let n, let v, let f): self.init(.set, n, f, v) case .addIfMissing(let n, let v, let f): self.init(.addIfMissing, n, f, v)
    case .remove(let n, let f): self.init(.remove, n, f) case .appendToValue(let n, let t, let f): self.init(.appendToValue, n, f, t)
    case .findReplace(let n, let x, let r, let c, let f): self.init(.findReplace, n ?? "", f, x, r, c)
    case .regex(let n, let p, let r, let c, let f): self.init(.regex, n ?? "", f, p, r, c)
    }
  }
  func toEdit<T, K>(
    _ nk: K,
    _ set: (String, String, Bool?) -> T, _ addIf: (String, String, Bool?) -> T,
    _ app: (String, String, Bool?) -> T, _ add: (String, String, Bool?) -> T,
    _ appV: (String, String, Bool?) -> T, _ rem: (String, Bool?) -> T,
    _ fr: (K, String, String, Bool, Bool?) -> T, _ rx: (K, String, String, Bool, Bool?) -> T
  ) -> T {
    switch op {
    case .set: set(key, val, keyCS) case .addIfMissing: addIf(key, val, keyCS) case .append: app(key, val, keyCS) case .add: add(key, val, keyCS)
    case .appendToValue: appV(key, val, keyCS) case .remove: rem(key, keyCS) case .findReplace: fr(nk, val, rep, cs, keyCS) case .regex: rx(nk, val, rep, cs, keyCS)
    }
  }
  func headerEdit() -> HeaderEdit { toEdit(key, HeaderEdit.set, HeaderEdit.addIfMissing, HeaderEdit.append, HeaderEdit.set, HeaderEdit.appendToValue, HeaderEdit.remove, HeaderEdit.findReplace, HeaderEdit.regex) }
  func queryEdit() -> QueryEdit { toEdit(key.nilIfEmpty, QueryEdit.set, QueryEdit.addIfMissing, QueryEdit.set, QueryEdit.add, QueryEdit.appendToValue, QueryEdit.remove, QueryEdit.findReplace, QueryEdit.regex) }
  func cookieEdit() -> CookieEdit { toEdit(key.nilIfEmpty, CookieEdit.set, CookieEdit.addIfMissing, CookieEdit.set, CookieEdit.set, CookieEdit.appendToValue, CookieEdit.remove, CookieEdit.findReplace, CookieEdit.regex) }
}
extension URLEditAction.Mode { var titleKey: String { "rules.urlMode.\(rawValue)" } }
extension PresetResponse.Preset { var titleKey: String { "rules.preset.\(rawValue)" } }
struct URLEditDraft: Equatable { var mode: URLEditAction.Mode = .set, find = "", replacement = "", caseSensitive = false, preserveCredentials = false }
enum BodyMode: String, CaseIterable {
  case setValue, findReplace, regex, streamReplace, remove
  var titleKey: String { self == .regex ? "rules.rewriteBody.syntax.regex" : self == .remove ? "rules.bodyOperation.clear" : "rules.bodyOperation.\(rawValue)" }
}
struct BodyEditDraft: Equatable {
  var operation: BodyRewriteOperation = .findReplace, syntax: BodyFindSyntax = .text, find = "", replacement = "", streamJSONPath = "", caseSensitive = true, scope: BodyReplaceScope = .all, editorLanguage: String? = nil
  var mode: BodyMode {
    get { operation == .setValue ? .setValue : operation == .clear ? .remove : operation == .streamReplace ? .streamReplace : syntax == .regex ? .regex : .findReplace }
    set {
      operation = newValue == .setValue ? .setValue : newValue == .remove ? .clear : newValue == .streamReplace ? .streamReplace : .findReplace
      if newValue == .findReplace { syntax = .text } else if newValue == .regex || newValue == .streamReplace { syntax = .regex }
    }
  }
}
struct ActionDraft: Identifiable, Equatable {
  struct Baseline: Equatable { var original: RAct, built: RAct? = nil }
  struct SplitOrigin: Equatable { var group: UUID, index, count: Int, original: RAct }
  var id: UUID
  private(set) var type: ActType
  var isFinal = false, url = URLEditDraft(), keyed = KeyedRow(), body = BodyEditDraft(), remote = MapRemoteDraft(), status = RewriteStatusDraft()
  var breakpointMode: BreakpointPauseMode = .headers, delayText = "", directoryPrefix = "/", presetChallenge = "", presetBody = "", magicText = ""
  var handwrittenText = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n", preset = PresetResponse.Preset.notFound404, presetLocation = MagicStringAction.defaultRedirectLocation
  var file = MapLocalDraft(), directory = MapLocalDirectoryDraft(), mark = MarkDraft(), comment = CommentDraft()
  private(set) var opaque: RAct? = nil, baseline: Baseline? = nil, split: SplitOrigin? = nil
  var isOpaque: Bool { opaque != nil }
  var traits: ActType.Traits { type.traits(of: type == .magicString ? .magicString(magicText) : nil) }
  init(type: ActType, id: UUID = UUID()) { (self.id, self.type) = (id, type) }
  init(action a: RAct, typeOf: (ActKind) -> ActType? = ActType.init) {
    guard let t = typeOf(a.kind) else {
      self.init(type: .modifyURL)
      (isFinal, opaque) = (a.isFinal, a)
      return
    }
    self.init(type: t)
    isFinal = a.isFinal
    load(a.kind)
    baseline = .init(original: a, built: buildForm(limits: RLim()).action)
  }
  mutating func load(_ k: ActKind) {
    switch k {
    case .modifyURL(let e): url = .init(mode: e.mode, find: e.find, replacement: e.replacement, caseSensitive: e.caseSensitive, preserveCredentials: e.preserveCredentials)
    case .modifyQuery(let e): keyed = e.operations.first.map(KeyedRow.init) ?? KeyedRow() case .editCookies(_, let o): keyed = o.first.map(KeyedRow.init) ?? KeyedRow()
    case .editHeaders(_, let o): keyed = o.first.map(KeyedRow.init) ?? KeyedRow()
    case .rewriteBody(_, let r):
      body = .init(operation: r.operation, syntax: r.syntax, find: r.find, replacement: r.replacement,
        streamJSONPath: r.streamJSONPath ?? "", caseSensitive: r.caseSensitive, scope: r.scope, editorLanguage: r.editorLanguage)
    case .mapRemote(let t):
      let p: String? = if case .replace(let x) = t.path { x } else { nil }
      remote = .init(targetScheme: RuleTargetScheme(rawValue: t.targetScheme.low) ?? .https, targetHost: t.targetHost,
        targetPort: String(t.targetPort), replacementPath: p ?? "", pathChoice: p == nil ? .preserve : .replace, preserveCredentials: t.preserveCredentials)
    case .breakpoint(_, let m): breakpointMode = m case .delay(let ms): delayText = String(ms)
    case .rewriteStatus(let r): status = .init(status: r.text, includeLocalResponses: r.includeLocalResponses)
    case .returnFile(let l): file = .init(asset: .init(id: l.assetID, size: 0, displayName: "", importedAt: .distantPast), status: String(l.status), headers: l.headers.rows)
    case .returnDirectory(let s, let p): (directory, directoryPrefix) = (.init(bookmark: s.bookmark, displayName: s.displayName, servesIndex: s.servesIndex, missing: s.missing, headers: s.headers.rows), p)
    case .returnHandwritten(let r): handwrittenText = r.text
    case .returnPreset(let s): (preset, presetLocation, presetChallenge, presetBody) = (s.preset, s.location ?? MagicStringAction.defaultRedirectLocation, s.challenge ?? "", s.body ?? "")
    case .mark(let s): mark = .init(background: s.background, foreground: s.foreground, text: s.text ?? "")
    case .comment(let s): comment = .init(mode: s.mode, text: s.text, replacement: s.replacement, caseSensitive: s.caseSensitive)
    case .magicString(let t): magicText = t case .closeConnection, .returnConnectTunnel, .noDecrypt, .hide: break
    }
  }
  static func cards(for a: RAct) -> [ActDraft] {
    func sp<E>(_ es: [E], _ mk: (E) -> ActKind) -> [ActDraft] {
      let g = UUID()
      return es.enumerated().map { i, e in
        var c = ActDraft(action: RAct(mk(e), isFinal: i == es.count - 1 ? a.isFinal : false))
        c.split = .init(group: g, index: i, count: es.count, original: a)
        return c
      }
    }
    return switch a.kind {
    case .editHeaders(let d, let o) where o.count > 1: sp(o) { .editHeaders(direction: d, operations: [$0]) }
    case .editCookies(let d, let o) where o.count > 1: sp(o) { .editCookies(direction: d, operations: [$0]) }
    case .modifyQuery(let e) where e.operations.count > 1: sp(e.operations) { .modifyQuery(.init(operations: [$0])) }
    default: [ActDraft(action: a)]
    }
  }
  func isUnchanged(since r: ActionBuildResult) -> Bool { r.issues.isEmpty && baseline?.built != nil && r.action?.kind == baseline?.built?.kind }
  func isUntouched(limits l: RLim) -> Bool { isUnchanged(since: buildForm(limits: l)) }
  func referencedAssetIDs() -> Set<UUID> {
    if let opaque { return if case .returnFile(let l) = opaque.kind { [l.assetID] } else { [] } }
    return type == .returnFile ? (file.asset.map { [$0.id] } ?? []) : []
  }
  mutating func setType(_ t: ActType) {
    (type, opaque) = (t, nil)
    if t == .rewriteRequestBody, body.mode == .streamReplace { body.mode = .regex }
    defaultKeyCaseOff()
  }
  var isKeyed: Bool { ActionEditorDescriptor.hasKey(type) }
  mutating func defaultKeyCaseOff() { if baseline == nil, isKeyed, keyed.isPristine { keyed.keyCS = false } }
  var keyCaseOn: Bool? { isKeyed ? (keyed.keyCS ?? (type != .editRequestHeaders && type != .editResponseHeaders)) : nil }
  mutating func setKeyCase(_ on: Bool) { if isKeyed { keyed.keyCS = on } }
  func detachedCopy() -> Self {
    var c = self
    (c.id, c.split) = (UUID(), nil)
    return c
  }
  var usesFindBox: Bool { ["findReplace", "regex", "streamReplace"].contains(modeID) }
  var keyText: String { get { isKeyed ? keyed.key : "" } set { if isKeyed { keyed.key = newValue } } }
  var isBody: Bool { type == .rewriteRequestBody || type == .rewriteResponseBody }
  var findKP: WritableKeyPath<Self, String>? { type == .modifyURL ? \.url.find : isBody ? \.body.find : type == .comment ? \.comment.text : isKeyed ? \.keyed.val : nil }
  var findText: String { get { findKP.map { self[keyPath: $0] } ?? "" } set { if let kp = findKP { self[keyPath: kp] = newValue } } }
  var valKP: WritableKeyPath<Self, String>? {
    switch type {
    case .modifyURL: \.url.replacement case .rewriteRequestBody, .rewriteResponseBody: \.body.replacement
    case .comment: usesFindBox ? \.comment.replacement : \.comment.text case .delay: \.delayText
    case .magicString: \.magicText default: isKeyed ? (usesFindBox ? \.keyed.rep : \.keyed.val) : nil
    }
  }
  var valueText: String {
    get { type == .rewriteStatus ? status.status : valKP.map { self[keyPath: $0] } ?? "" }
    set { if type == .rewriteStatus { status.status = String(newValue.prefix(RewriteStatusAction.maxTextCharacters)) } else if let kp = valKP { self[keyPath: kp] = newValue } }
  }
  var caseKP: WritableKeyPath<Self, Bool>? { type == .modifyURL ? \.url.caseSensitive : isBody ? \.body.caseSensitive : type == .comment ? \.comment.caseSensitive : isKeyed ? \.keyed.cs : nil }
  var matchCase: Bool { get { caseKP.map { self[keyPath: $0] } ?? false } set { if let kp = caseKP { self[keyPath: kp] = newValue } } }
  var editFields: (key: ActField?, find: ActField?, value: ActField?, list: ActField?) {
    func k(_ f: (UUID) -> ActField) -> (ActField?, ActField?, ActField?, ActField?) { (f(keyed.id), f(keyed.id), f(keyed.id), f(id)) }
    return switch type {
    case .modifyURL: (nil, .urlFind, .urlReplacement, nil) case .rewriteRequestBody, .rewriteResponseBody: (nil, .bodyFind, .bodyReplacement, nil)
    case .comment: (nil, .commentFind, usesFindBox ? .commentReplacement : .commentText, nil)
    case .editRequestHeaders, .editResponseHeaders: k(ActField.headerRow) case .editRequestCookies, .editResponseCookies: k(ActField.cookieRow)
    case .modifyQuery: k(ActField.queryRow) case .rewriteStatus: (nil, nil, .status, nil)
    case .delay: (nil, nil, .delay, nil) case .magicString: (nil, nil, .magicString, nil) default: (nil, nil, nil, nil)
    }
  }
  func build(limits l: RLim = RLim()) -> ActionBuildResult {
    var r = buildForm(limits: l)
    if let baseline, isUnchanged(since: r) { r.action = RAct(baseline.original.kind, isFinal: isFinal) }
    return r
  }
  func buildForm(limits l: RLim) -> ActionBuildResult {
    if let opaque { return .init(action: opaque) }
    var kind: ActKind?, iss: [ActField: DraftIss] = [:], ws: [ActionWarning] = []
    let dir: MsgDir = type.side == .request ? .request : .response
    func chk(_ f: ActField, _ k: ActKind) { if iss[f] == nil, let e = Self.issue(k, l) { iss[f] = e } }
    func num(_ s: String, _ f: ActField) -> Int? {
      let t = s.trimmed
      if let v = Int(t) { return v }
      iss[f] = t.isEmpty ? .required : .notANumber
      return nil
    }
    func hdrs(_ rs: [HdrRow], _ p: (HdrField) -> ActKind) { rs.forEach { chk(.headerRow($0.id), p(.init(name: $0.name, value: $0.value))) } }
    func chkK(_ f: (UUID) -> ActField, _ blank: DraftIss, _ k: ActKind) {
      kind = k
      if keyed.key.isEmpty, !keyed.op.allowsEmptyName { iss[f(keyed.id)] = blank } else { chk(f(keyed.id), k) }
    }
    switch type {
    case .modifyURL:
      let u = url, k = ActKind.modifyURL(.init(mode: u.mode, find: u.find, replacement: u.replacement, caseSensitive: u.caseSensitive, preserveCredentials: u.preserveCredentials))
      if (u.mode == .set || u.mode == .append), u.replacement.isEmpty { iss[.urlReplacement] = .required }
      else if let e = Self.verdict(k, l) { iss[[.emptyEditFind, .findTooLong, .invalidRegex, .regexTooComplex].contains(e.code) ? .urlFind : .urlReplacement] = DraftIss(e) }
      kind = k
    case .modifyQuery: chkK(ActField.queryRow, .invalidQueryEdit, .modifyQuery(.init(operations: [keyed.queryEdit()])))
    case .editRequestHeaders, .editResponseHeaders: chkK(ActField.headerRow, .headerNameInvalid, .editHeaders(direction: dir, operations: [keyed.headerEdit()]))
    case .editRequestCookies, .editResponseCookies: chkK(ActField.cookieRow, .invalidCookieEdit, .editCookies(direction: dir, operations: [keyed.cookieEdit()]))
    case .rewriteRequestBody, .rewriteResponseBody:
      let b = body, r: BodyRewriteAction
      func rw(_ x: BodyRewriteAction) -> ActKind { .rewriteBody(direction: dir, x) }
      func bw(_ f: String = b.find, _ rp: String = b.replacement, sy: BodyFindSyntax = b.syntax, jp: String? = nil, lang: String? = nil) -> BodyRewriteAction {
        .init(find: f, replacement: rp, syntax: sy, caseSensitive: b.caseSensitive, scope: b.scope, operation: b.operation, editorLanguage: lang, streamJSONPath: jp)
      }
      switch b.operation {
      case .clear: r = .init(find: "", replacement: "", operation: .clear)
      case .setValue:
        r = .init(find: "", replacement: b.replacement, operation: .setValue, editorLanguage: b.editorLanguage)
        chk(.bodyReplacement, rw(r))
      case .findReplace:
        r = bw(lang: b.syntax == .text ? b.editorLanguage : nil)
        chk(.bodyFind, rw(bw(b.find, "")))
        chk(.bodyReplacement, rw(.init(find: "x", replacement: b.replacement)))
      case .streamReplace:
        let path = b.streamJSONPath.trimmedLines
        r = bw(sy: .regex, jp: path)
        if path.isEmpty { iss[.bodyStreamJSONPath] = .required } else { chk(.bodyStreamJSONPath, rw(bw("x", "", sy: .regex, jp: path))) }
        chk(.bodyFind, rw(bw(b.find, "", sy: .regex, jp: "text")))
        chk(.bodyReplacement, rw(bw("x", b.replacement, sy: .regex, jp: "text")))
      }
      kind = rw(r)
    case .mapRemote:
      let rm = remote, h = rm.targetHost.trimmed, port = num(rm.targetPort, .targetPort), pa: RemotePathPolicy = rm.pathChoice == .preserve ? .preserve : .replace(rm.replacementPath)
      func mr(_ h: String = "a.invalid", p: Int = 443, pa: RemotePathPolicy = .preserve) -> ActKind { .mapRemote(.init(targetScheme: "https", targetHost: h, targetPort: p, path: pa)) }
      chk(.targetHost, mr(h))
      if let port { chk(.targetPort, mr(p: port)) }
      chk(.targetPath, mr(pa: pa))
      kind = .mapRemote(.init(targetScheme: rm.targetScheme.rawValue, targetHost: h, targetPort: port ?? 443, path: pa, preserveCredentials: rm.preserveCredentials))
    case .requestBreakpoint, .responseBreakpoint: kind = .breakpoint(direction: dir, mode: breakpointMode)
    case .delay: if let v = num(delayText, .delay) { (kind, _) = (.delay(milliseconds: v), chk(.delay, .delay(milliseconds: v))) }
    case .rewriteStatus:
      let t = status.status.trimmed
      if t.isEmpty { iss[.status] = .required }
      else if let p = RewriteStatusAction.parse(t, includeLocalResponses: status.includeLocalResponses) { (kind, _) = (.rewriteStatus(p), chk(.status, .rewriteStatus(p))) }
      else { iss[.status] = t.utf8.first.map { (48...57).contains($0) } == true ? .invalidStatus : .notANumber }
    case .returnFile:
      let (st, ph) = (num(file.status, .status), UUID())
      if let st { chk(.status, .returnFile(.init(assetID: ph, status: st, headers: []))) }
      hdrs(file.headers) { .returnFile(.init(assetID: ph, headers: [$0])) }
      if let a = file.asset { kind = .returnFile(.init(assetID: a.id, status: st ?? 200, headers: file.headers.fields)) } else { iss[.file] = .assetRequired }
    case .returnDirectory:
      let dr = directory, bm = dr.bookmark ?? Data([0])
      func d(_ n: String = "", hs: [HdrField] = []) -> MapLocalDirectoryAction { .init(bookmark: bm, displayName: n, headers: hs) }
      if Self.issue(.returnDirectory(d(), pathPrefix: directoryPrefix), l) == .directoryNeedsPrefix { iss[.directoryPrefix] = .directoryNeedsPrefix }
      chk(.directory, .returnDirectory(d(dr.displayName), pathPrefix: "/"))
      hdrs(dr.headers) { .returnDirectory(d(hs: [$0]), pathPrefix: "/") }
      if let b = dr.bookmark { kind = .returnDirectory(.init(bookmark: b, displayName: dr.displayName, servesIndex: dr.servesIndex, missing: dr.missing, headers: dr.headers.fields), pathPrefix: directoryPrefix) }
      else { iss[.directory] = .directoryRequired }
    case .returnHandwritten:
      let r = HandwrittenResponse(text: handwrittenText), k = ActKind.returnHandwritten(r)
      if let e = Self.issue(k, l) { iss[.handwritten] = e } else {
        if case .success(let p) = r.parse(limits: l), p.warnings.contains(.contentLengthCorrected) { ws = [.contentLengthCorrected] }
        kind = k
      }
    case .returnPreset:
      let sh = PresetResponse(preset: preset), loc = sh.requiresLocation ? presetLocation : nil
      let chal = (preset == .unauthorized401 || preset == .proxyAuthRequired407) ? presetChallenge.nilIfEmpty : nil
      let b = sh.acceptsBody ? presetBody.nilIfEmpty : nil
      func rp(_ b: String? = nil, _ lo: String? = nil, _ ch: String? = nil) -> ActKind { .returnPreset(.init(preset: preset, body: b, location: lo, challenge: ch)) }
      let k = rp(b, loc, chal)
      if Self.issue(k, l) == nil { kind = k } else {
        let gl = sh.requiresLocation ? "/x" : nil
        if let loc { chk(.presetLocation, rp(nil, loc)) }
        if let chal { chk(.presetChallenge, rp(nil, gl, chal)) }
        if let b { chk(.presetBody, rp(b, gl)) }
        if iss.isEmpty { chk(.presetLocation, k) }
      }
    case .closeConnectionGraceful, .closeConnectionReset: kind = .closeConnection(type == .closeConnectionGraceful ? .graceful : .reset)
    case .returnConnectTunnel: kind = .returnConnectTunnel case .noDecrypt: kind = .noDecrypt case .hide: (kind, ws) = (.hide, [.hideCutsLowerRules])
    case .mark:
      let (bg, fg, txt, v) = (mark.background.trimmed, mark.foreground?.trimmed.nilIfEmpty, mark.text.nilIfEmpty, MarkPalette.presets[0].lightHex)
      chk(.markColor, .mark(.init(background: bg)))
      if let fg { chk(.markForeground, .mark(.init(background: v, foreground: fg))) }
      if let txt { chk(.markText, .mark(.init(background: v, text: txt))) }
      if MarkAction.isNoColorChoice(bg), let fg, FlowMark.normalizedHex(fg) != nil { ws = [.markTextColorNeedsBackground] }
      kind = .mark(.init(background: FlowMark.normalizedHex(bg) ?? bg, foreground: fg.map { FlowMark.normalizedHex($0) ?? $0 }, text: txt))
    case .comment:
      let c = comment
      if c.mode == .clear { kind = .comment(.init(mode: .clear)) } else {
        let rep = c.mode == .findReplace || c.mode == .regex
        chk(rep ? .commentFind : .commentText, .comment(.init(mode: c.mode, text: c.text)))
        if rep { chk(.commentReplacement, .comment(.init(mode: .findReplace, text: "x", replacement: c.replacement))) }
        kind = .comment(.init(mode: c.mode, text: c.text, replacement: rep ? c.replacement : "", caseSensitive: c.caseSensitive))
      }
    case .magicString:
      if magicText.isEmpty { iss[.magicString] = .required } else {
        let k = ActKind.magicString(magicText)
        if let e = Self.issue(k, l) { iss[.magicString] = if case .failure(.localFilePath) = MagicStringAction.resolve(magicText) { .magicStringLocalFile } else { e } }
        kind = k
      }
    }
    return iss.isEmpty ? .init(action: kind.map { RAct($0, isFinal: isFinal) }, warnings: ws) : .init(issues: iss, warnings: ws)
  }
  func standInAction() -> RAct {
    if let opaque { return opaque }
    let d: MsgDir = type.side == .request ? .request : .response
    let k: ActKind = switch type {
    case .modifyURL: .modifyURL(.init(mode: .set, replacement: "https://a.invalid/")) case .modifyQuery: .modifyQuery(.init(operations: [.remove(name: "a")]))
    case .editRequestHeaders, .editResponseHeaders: .editHeaders(direction: d, operations: [.remove(name: "X-A")])
    case .editRequestCookies, .editResponseCookies: .editCookies(direction: d, operations: [.remove(name: "a")])
    case .rewriteRequestBody, .rewriteResponseBody: .rewriteBody(direction: d, .init(find: "", replacement: "", operation: .clear))
    case .mapRemote: .mapRemote(.init(targetScheme: "https", targetHost: "a.invalid", targetPort: 443, path: .preserve))
    case .requestBreakpoint, .responseBreakpoint: .breakpoint(direction: d, mode: breakpointMode) case .delay: .delay(milliseconds: 0)
    case .rewriteStatus: .rewriteStatus(.init(status: 200)) case .returnFile: .returnFile(.init(assetID: UUID(), headers: []))
    case .returnDirectory: .returnDirectory(.init(bookmark: Data([0]), displayName: ""), pathPrefix: "/")
    case .returnHandwritten: .returnHandwritten(.init(text: "HTTP/1.1 200 OK\r\n\r\n")) case .returnPreset: .returnPreset(.init(preset: .notFound404))
    case .closeConnectionGraceful, .closeConnectionReset: .closeConnection(type == .closeConnectionGraceful ? .graceful : .reset)
    case .returnConnectTunnel: .returnConnectTunnel case .noDecrypt: .noDecrypt case .hide: .hide
    case .mark: .mark(.init(background: MarkAction.unchangedColor)) case .comment: .comment(.init(mode: .clear)) case .magicString: .magicString(magicText)
    }
    return RAct(k, isFinal: isFinal)
  }
  static func verdict(_ k: ActKind, _ l: RLim) -> RuleValidationError? {
    do {
      try Rule(name: "", actions: [RAct(k)]).validate(limits: l)
      return nil
    } catch let e as RuleValidationError { return e } catch { return .init(code: .invalidHeaderEdit, field: .name) }
  }
  static func issue(_ k: ActKind, _ l: RLim) -> DraftIss? { verdict(k, l).map { DraftIss($0) } }
}
extension ActionKind {
  func appendingEdits(of o: ActKind) -> ActKind? {
    switch (self, o) {
    case (.editHeaders(let d1, let m), .editHeaders(let d2, let t)) where d1 == d2: .editHeaders(direction: d1, operations: m + t)
    case (.editCookies(let d1, let m), .editCookies(let d2, let t)) where d1 == d2: .editCookies(direction: d1, operations: m + t)
    case (.modifyQuery(let m), .modifyQuery(let t)): .modifyQuery(.init(operations: m.operations + t.operations)) default: nil
    }
  }
}
