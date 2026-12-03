import Foundation

typealias BodyLeaseAcquirer = @Sendable (BodyRef) throws -> HTTPBodyReadLease
enum RuleKind: String, CaseIterable {
  case mapLocal, mapLocalDirectory, mapRemote, editHeaders, breakpoint, rewriteBody, rewriteStatus, mark, comment, hide
  var localizationKey: String { "rules.kind.\(rawValue)" }
  static func kindForNewDraft(selected: Self?) -> Self { selected ?? .mapLocal }
  init?(_ r: Rule) {
    guard r.oldEditorForm != nil, let k = r.actions.first?.kind else { return nil }
    switch k {
    case .returnFile: self = .mapLocal case .returnDirectory: self = .mapLocalDirectory case .mapRemote: self = .mapRemote
    case .editHeaders: self = .editHeaders case .breakpoint: self = .breakpoint case .rewriteBody: self = .rewriteBody
    case .rewriteStatus: self = .rewriteStatus case .mark: self = .mark case .comment: self = .comment case .hide: self = .hide
    default: return nil
    }
  }
}
enum RuleTargetScheme: String, CaseIterable { case http, https }
enum RemotePathChoice: String, CaseIterable { case preserve, replace }
struct HeaderFieldRow: Identifiable, Hashable {
  var id = UUID()
  var name, value: String
}
extension PatternSyntax {
  var titleKey: String { "rules.match.syntax.\(rawValue)" }
  func title() -> String { tr(titleKey) }
  func hint() -> String? { self == .literal ? nil : rtr("match.hint.\(rawValue)") }
}
struct MapRemoteDraft: Equatable {
  var targetScheme = RuleTargetScheme.https, targetHost = "", targetPort = "443", replacementPath = "", pathChoice = RemotePathChoice.preserve, preserveCredentials = false
  var preview: String? {
    guard let p = Int(targetPort.trimmed) else { return nil }
    let o = HTTPAuthority.origin(scheme: targetScheme.rawValue, host: targetHost.trimmed, port: p)
    return pathChoice == .replace ? o + replacementPath : o
  }
}
struct MapLocalDirectoryDraft: Equatable { var bookmark: Data? = nil, displayName = "", servesIndex = true, missing = MissingFilePolicy.notFound, headers: [HdrRow] = [] }
extension MissingFilePolicy { var titleKey: String { "rules.mapLocalDirectory.missing.\(rawValue)" } }
struct RewriteStatusDraft: Equatable { var status = "", includeLocalResponses = false }
struct MapLocalDraft: Equatable { var asset: ManagedAsset? = nil, status = "200", headers: [HdrRow] = [] }
enum RuleDraftIssue: String, CaseIterable {
  case required, notANumber, fieldTooLong, invalidScheme, invalidHostPattern, invalidPort, invalidMethod, invalidPath
  case invalidWildcard, invalidRegex, regexTooComplex, mixedSyntax, invalidStatusRange, statusRangeNotAllowed, invalidStatus
  case invalidTargetScheme, invalidTargetHost, invalidTargetPort, invalidTargetPath, assetRequired, directoryRequired, directoryNeedsPrefix, invalidDirectory
  case headerNameInvalid, headerValueInvalid, headerProtected, headerInvalid, emptyFind, findTooLong
  case invalidMarkColor, markTextTooLong, commentRequired, commentFindRequired, commentTooLong, invalidURLEdit, invalidQueryEdit, invalidCookieEdit, emptyEditFind, invalidDelay
  case invalidHandwrittenResponse, handwrittenResponseTooLarge, presetNeedsLocation, invalidPresetField
  case connectActionCondition, connectActionMixed, unsupportedStructure, invalidOperator, tooManyConditions, tooManyActions, noActions
  case actionNotAllowedAtResponsePoint, actionNotAllowedAtCompletionPoint
  case conditionNameRequired, unexpectedConditionName, invalidConditionName, invalidConditionValue, finalActionAtLaterPoint
  case invalidMagicString, magicStringLocalFile, invalidStreamJSONPath
  var localizationKey: String { "rules.issue.\(rawValue)" }
  func message(limits l: RLim) -> String {
    let a: Int? = switch self {
    case .fieldTooLong: l.fieldBytes case .findTooLong: BodyRewriteAction.maxFindBytes case .markTextTooLong: l.markTextBytes
    case .commentTooLong: l.commentBytes case .tooManyConditions: l.ruleConditionRows case .tooManyActions: l.ruleActions default: nil
    }
    return a.map { tr(localizationKey, $0) } ?? tr(localizationKey)
  }
  init(_ e: RuleValidationError, document doc: Bool = false) {
    self = switch e.code {
    case .actionNotAllowedAtJudgmentPoint: doc ? .actionNotAllowedAtResponsePoint : .statusRangeNotAllowed
    case .actionNotAllowedAtCompletion: doc ? .actionNotAllowedAtCompletionPoint : .unsupportedStructure
    case .emptyComment: .commentRequired case .emptyCommentFind: .commentFindRequired case .tooManyRules, .groupTooDeep, .unknownGroup, .groupCycle, .duplicateID: .unsupportedStructure
    case .invalidOperator, .tooManyConditions, .tooManyActions, .noActions, .conditionNameRequired, .unexpectedConditionName, .invalidConditionName, .invalidConditionValue:
      doc ? (Self(rawValue: e.code.rawValue) ?? .unsupportedStructure) : .unsupportedStructure
    case .invalidTarget: e.field == .targetScheme ? .invalidTargetScheme : e.field == .targetPort ? .invalidTargetPort : e.field == .targetPath ? .invalidTargetPath : .invalidTargetHost
    case .invalidHeaderEdit:
      switch e.mutation?.code { case .invalidHeaderName: .headerNameInvalid case .invalidHeaderValue: .headerValueInvalid case .protectedHeader, .nominatedHeader: .headerProtected default: .headerInvalid }
    default: Self(rawValue: e.code.rawValue) ?? .unsupportedStructure
    }
  }
}
enum RuleDraftWarning: Equatable {
  case methodCase(String)
  func message() -> String { switch self { case .methodCase(let m): rtr("warning.methodCase", m) } }
}
struct MarkColorEntry: Equatable, Identifiable {
  var id, rgba, titleKey: String
  var stored: String { rgba }
  var rgb: String { String(rgba.prefix(7)) }
  var opacity: Double { MarkPalette.opacity(ofHex: rgba) }
}
enum MarkColorChoice: Equatable {
  case unchanged, themeDefault, entry(String), custom(String)
  var entryID: String? { if case .entry(let id) = self { id } else { nil } }
}
enum MarkColorCatalog {
  static let entries: [MarkColorEntry] = [
    ("yellowTransparent", "#FFEC1A4D"), ("fuchsiaTransparent", "#FF19FF4D"), ("redTransparent", "#F985904D"),
    ("oliveTransparent", "#A7C7054D"), ("purpleTransparent", "#9F80FF4D"), ("maroonTransparent", "#C982824D"),
    ("aquaTransparent", "#55E9F64D"), ("limeTransparent", "#86F9864D"), ("greenTransparent", "#2F9E2F33"),
    ("tealTransparent", "#40BFAA4D"), ("blueTransparent", "#478CD133"), ("navyTransparent", "#00158033"),
    ("yellow", "#FFEC1AFF"), ("fuchsia", "#FF19FFFF"), ("red", "#DB3B4BFF"), ("olive", "#808000FF"),
    ("purple", "#800080FF"), ("maroon", "#800000FF"), ("aqua", "#03FFFFFF"), ("lime", "#03FF00FF"),
    ("green", "#008000FF"), ("teal", "#008080FF"), ("blue", "#336CDCFF"), ("navy", "#0404ABFF"),
    ("white", "#FFFFFFFF"), ("silverTransparent", "#99999960"), ("grayTransparent", "#999999C0"), ("black", "#000000FF"),
  ].map { .init(id: $0.0, rgba: $0.1, titleKey: "rules.markColor.\($0.0)") }
  static func entry(id: String) -> MarkColorEntry? { entries.byID(id) }
  static func entry(forStored hex: String) -> MarkColorEntry? { FlowMark.normalizedHex(hex).flatMap { n in entries.first { n.count == 9 ? $0.stored == n : $0.rgb == n } } }
  static func choice(forStored s: String?) -> MarkColorChoice {
    guard let s, s != MarkAction.unchangedColor else { return .unchanged }
    return s == MarkAction.defaultColor ? .themeDefault : entry(forStored: s).map { .entry($0.id) } ?? .custom(s)
  }
  static func opacity(of c: MarkColorChoice) -> Double {
    switch c { case .entry(let id): entry(id: id)?.opacity ?? 1 case .custom(let h): MarkPalette.opacity(ofHex: h) case .unchanged, .themeDefault: 1 }
  }
  static func stored(for c: MarkColorChoice) -> String {
    switch c { case .unchanged: MarkAction.unchangedColor case .themeDefault: MarkAction.defaultColor case .entry(let id): entry(id: id)?.stored ?? MarkAction.unchangedColor case .custom(let h): h }
  }
  static func title(of c: MarkColorChoice) -> String {
    switch c { case .unchanged: rtr("markColor.unchanged") case .themeDefault: rtr("markColor.default") case .entry(let id): entry(id: id).map { tr($0.titleKey) } ?? id case .custom(let h): h }
  }
  static func choices(including cur: MarkColorChoice? = nil) -> [MarkColorChoice] {
    [.unchanged, .themeDefault] + entries.map { .entry($0.id) } + ({ if case .custom? = cur, let cur { [cur] } else { [] } }())
  }
}
struct MarkDraft: Equatable {
  var background = MarkAction.unchangedColor, foreground: String? = nil, text = "", backgroundEntry: String? = nil, foregroundEntry: String? = nil
  var backgroundChoice: MarkColorChoice { Self.choice(background, backgroundEntry) }
  var foregroundChoice: MarkColorChoice { Self.choice(foreground, foregroundEntry) }
  mutating func setBackground(_ c: MarkColorChoice) { (background, backgroundEntry) = (MarkColorCatalog.stored(for: c), c.entryID) }
  mutating func setForeground(_ c: MarkColorChoice) { (foreground, foregroundEntry) = (c == .unchanged ? nil : MarkColorCatalog.stored(for: c), c.entryID) }
  static func choice(_ s: String?, _ e: String?) -> MarkColorChoice {
    if let e, let f = MarkColorCatalog.entry(id: e), let s, let n = FlowMark.normalizedHex(s), f.stored == n || (n.count == 7 && f.rgb == n) { return .entry(e) }
    return MarkColorCatalog.choice(forStored: s)
  }
}
extension CommentAction.Mode { var localizationKey: String { "rules.comment.mode.\(rawValue)" } }
struct CommentDraft: Equatable { var mode = CommentAction.Mode.append, text = "", replacement = "", caseSensitive = false }
struct OccurrenceDraft: Equatable {
  static let maxCount = 9999, any = OccurrenceDraft()
  var isSpecific = false, countText = "1", preserved: ClosedRange<Int>? = nil
  init(isSpecific: Bool = false, countText: String = "1", preserved: ClosedRange<Int>? = nil) { (self.isSpecific, self.countText, self.preserved) = (isSpecific, countText, preserved) }
  init(_ o: Occurrence) { if case .times(let r) = o { (isSpecific, countText, preserved) = (true, String(r.upperBound), r) } else { self = .any } }
  var preservedLegacyRange: ClosedRange<Int>? { preserved.flatMap { $0.lowerBound > 1 ? $0 : nil } }
  mutating func setSpecific(_ s: Bool) { isSpecific = s }
  mutating func setCountText(_ t: String) {
    countText = t
    if let p = preserved, countText.trimmed != String(p.upperBound) { preserved = nil }
  }
  var occurrence: Occurrence? {
    guard isSpecific else { return Occurrence.any }
    if let p = preserved, countText.trimmed == String(p.upperBound) { return .times(p) }
    guard let n = Int(countText.trimmed), (1...Self.maxCount).contains(n) else { return nil }
    return .times(1...n)
  }
  var issue: DraftIss? { isSpecific && occurrence == nil ? (Int(countText.trimmed) == nil ? .notANumber : .invalidConditionValue) : nil }
}
extension MockBlockReason {
  var localizationKey: String { "rules.mock.blocked.\(rawValue)" }
  var localizedDescription: String { tr(localizationKey) }
}
struct RuleEditorDraft: Equatable, Identifiable {
  var document: RuleDocument
  var id: UUID { document.id }
  var mockAsset: ManagedAsset? { document.actions.first?.file.asset }
  static func fromFlow(_ f: Flow, kind: RuleKind) -> Self {
    let t = f.messages[.downstreamRequest]?.target ?? .init(scheme: f.scheme, host: f.host, port: f.port, method: f.method, pathAndQuery: f.path)
    let dir = (t.pathAndQuery.prefix { $0 != "?" }).lastIndex(of: "/").map { String(t.pathAndQuery[...$0]) } ?? "/"
    let m = RuleMatcher(scheme: ["http", "https"].contains(t.scheme.low) ? t.scheme.low : nil,
      hostPattern: t.host.nilIfEmpty, port: t.port, method: t.method.nilIfEmpty, path: kind == .mapLocalDirectory ? .prefix(dir) : (t.pathAndQuery.isEmpty ? .any : .exact(t.pathAndQuery)))
    let map: [RuleKind: ActType] = [
      .mapLocal: .returnFile, .mapLocalDirectory: .returnDirectory, .mapRemote: .mapRemote, .editHeaders: .editRequestHeaders,
      .breakpoint: .requestBreakpoint, .rewriteBody: .rewriteResponseBody, .rewriteStatus: .rewriteStatus, .mark: .mark, .comment: .comment, .hide: .hide,
    ]
    var c = ActDraft(type: map[kind] ?? .returnFile)
    c.remote = .init(targetScheme: RuleTargetScheme(rawValue: t.scheme.low) ?? .https, targetHost: t.host, targetPort: String(t.port))
    if kind == .mapLocalDirectory { c.directoryPrefix = dir }
    if kind == .rewriteStatus { c.status.status = f.statusCode.map(String.init) ?? "" }
    (c.mark, c.comment.caseSensitive) = (.init(background: MarkPalette.presets[0].lightHex), true)
    var doc = RuleDocument(newIn: nil)
    (doc.name, doc.conditions, doc.actions) = (t.host, ConditionsDraft(group: Rule(id: UUID(), name: "", enabled: false, order: 0, matcher: m, annotation: .hide).conditions), [c])
    return .init(document: doc)
  }
}
