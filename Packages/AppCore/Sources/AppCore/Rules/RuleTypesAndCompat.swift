import FlowStore
import Foundation
import Localization
import RulesEngine

public typealias BodyLeaseAcquirer = @Sendable (BodyRef) throws -> HTTPBodyReadLease

public enum RuleKind: String, CaseIterable, Sendable, Hashable, Identifiable {
    case mapLocal, mapLocalDirectory, mapRemote, editHeaders, breakpoint, rewriteBody, rewriteStatus
    case mark, comment, hide
    public var id: String { rawValue }
    public var localizationKey: String { "rules.kind.\(rawValue)" }
    public var title: String { L10n.string(localizationKey) }
    public var hasDirection: Bool { self == .editHeaders || self == .breakpoint || self == .rewriteBody }
    public var isAnnotation: Bool { self == .mark || self == .comment || self == .hide }
    public static func kindForNewDraft(selected: RuleKind?) -> RuleKind { selected ?? .mapLocal }
    public var systemImage: String {
        switch self {
        case .mapLocal: "doc"
        case .mapLocalDirectory: "folder"
        case .mapRemote: "arrow.triangle.branch"
        case .editHeaders: "list.bullet.rectangle"
        case .breakpoint: "pause.circle"
        case .rewriteBody: "text.magnifyingglass"
        case .rewriteStatus: "number.circle"
        case .mark: "paintpalette"
        case .comment: "text.bubble"
        case .hide: "eye.slash"
        }
    }
    public init(_ action: LegacyRuleAction) {
        self = switch action {
        case .mapLocal: .mapLocal
        case .mapLocalDirectory: .mapLocalDirectory
        case .mapRemote: .mapRemote
        case .editHeaders: .editHeaders
        case .breakpoint: .breakpoint
        case .rewriteBody: .rewriteBody
        case .rewriteStatus: .rewriteStatus
        }
    }
    public init?(_ rule: Rule) {
        switch rule.oldEditorForm {
        case .legacy(let s): self.init(s.action)
        case .annotation(let a):
            switch a.kind {
            case .mark: self = .mark
            case .comment: self = .comment
            case .hide: self = .hide
            default: return nil
            }
        case nil: return nil
        }
    }
}

public enum RuleSchemeChoice: String, CaseIterable, Sendable, Hashable { case any, http, https }
public enum RuleTargetScheme: String, CaseIterable, Sendable, Hashable { case http, https }
public enum RulePathMode: String, CaseIterable, Sendable, Hashable { case any, exact, prefix }
public enum RemotePathChoice: String, CaseIterable, Sendable, Hashable { case preserve, replace }

public struct HeaderFieldRow: Identifiable, Equatable, Sendable, Hashable {
    public var id: UUID
    public var name, value: String
    public init(id: UUID = UUID(), name: String, value: String) { (self.id, self.name, self.value) = (id, name, value) }
}

public struct RuleMatchDraft: Equatable, Sendable {
    public var scheme: RuleSchemeChoice = .any
    public var syntax: PatternSyntax = .literal {
        didSet { if syntax != oldValue, syntax == .literal, pathMode == .any, !path.isEmpty { pathMode = .exact } }
    }
    public var host = "", port = "", method = "", path = "", statusLower = "", statusUpper = ""
    public var pathMode: RulePathMode = .any
}

extension PatternSyntax {
    public var titleKey: String { "rules.match.syntax.\(rawValue)" }
    public var hintKey: String? { self == .literal ? nil : "rules.match.hint.\(rawValue)" }
    public func title(localizer: Localizer = L10n.localizer) -> String { localizer.string(titleKey) }
    public func hint(localizer: Localizer = L10n.localizer) -> String? { hintKey.map { localizer.string($0) } }
}

public struct MapRemoteDraft: Equatable, Sendable {
    public var targetScheme: RuleTargetScheme = .https
    public var targetHost = ""
    public var targetPort = "443"
    public var pathChoice: RemotePathChoice = .preserve
    public var replacementPath = ""
    public var preserveCredentials = false
    public var preview: String? {
        guard let port = Int(targetPort.trimmed) else { return nil }
        let origin = HTTPAuthority.origin(scheme: targetScheme.rawValue, host: targetHost.trimmed, port: port)
        return pathChoice == .replace ? origin + replacementPath : origin
    }
}

public struct MapLocalDirectoryDraft: Equatable, Sendable {
    public var bookmark: Data?
    public var displayName = ""
    public var servesIndex = true
    public var missing: MissingFilePolicy = .notFound
    public var headers: [HeaderFieldRow] = []
}

extension MissingFilePolicy { public var titleKey: String { "rules.mapLocalDirectory.missing.\(rawValue)" } }

public struct RewriteStatusDraft: Equatable, Sendable {
    public var status = ""
    public var includeLocalResponses = false
}

public struct MapLocalDraft: Equatable, Sendable {
    public var asset: ManagedAsset?
    public var status = "200"
    public var headers: [HeaderFieldRow] = []
}

public enum RuleDraftField: Hashable, Sendable { case name }

public enum RuleDraftIssue: String, CaseIterable, Equatable, Sendable {
    case required, notANumber, fieldTooLong
    case invalidScheme, invalidHostPattern, invalidPort, invalidMethod, invalidPath
    case invalidWildcard, invalidRegex, regexTooComplex, mixedSyntax
    case invalidStatusRange, statusRangeNotAllowed, invalidStatus
    case invalidTargetScheme, invalidTargetHost, invalidTargetPort, invalidTargetPath
    case assetRequired, directoryRequired, directoryNeedsPrefix, invalidDirectory
    case headerNameInvalid, headerValueInvalid, headerProtected, headerInvalid
    case emptyFind, findTooLong
    case invalidMarkColor, markTextTooLong, commentRequired, commentFindRequired, commentTooLong
    case invalidURLEdit, invalidQueryEdit, invalidCookieEdit, emptyEditFind, invalidDelay
    case invalidHandwrittenResponse, handwrittenResponseTooLarge, presetNeedsLocation, invalidPresetField
    case connectActionCondition, connectActionMixed, unsupportedStructure
    case invalidOperator, tooManyConditions, tooManyActions, noActions
    case actionNotAllowedAtResponsePoint, actionNotAllowedAtCompletionPoint
    case conditionNameRequired, unexpectedConditionName, invalidConditionName, invalidConditionValue, finalActionAtLaterPoint
    case invalidMagicString, magicStringLocalFile, invalidStreamJSONPath
    public var localizationKey: String { "rules.issue.\(rawValue)" }
    public func message(limits: RulesLimits, localizer: Localizer = L10n.localizer) -> String {
        let arg: Int? = switch self {
        case .fieldTooLong: limits.fieldBytes
        case .findTooLong: BodyRewriteAction.maxFindBytes
        case .markTextTooLong: limits.markTextBytes
        case .commentTooLong: limits.commentBytes
        case .tooManyConditions: limits.ruleConditionRows
        case .tooManyActions: limits.ruleActions
        default: nil
        }
        return arg.map { localizer.format(localizationKey, arguments: [$0]) } ?? localizer.string(localizationKey)
    }
    init(_ error: RuleValidationError) {
        switch error.code {
        case .actionNotAllowedAtJudgmentPoint: self = .statusRangeNotAllowed
        case .emptyComment: self = .commentRequired
        case .emptyCommentFind: self = .commentFindRequired
        case .invalidOperator, .tooManyConditions, .tooManyActions, .noActions, .tooManyRules, .groupTooDeep,
            .unknownGroup, .groupCycle, .duplicateID, .conditionNameRequired, .unexpectedConditionName,
            .invalidConditionName, .invalidConditionValue, .actionNotAllowedAtCompletion:
            self = .unsupportedStructure
        case .invalidTarget:
            self = switch error.field {
            case .targetScheme: .invalidTargetScheme
            case .targetPort: .invalidTargetPort
            case .targetPath: .invalidTargetPath
            default: .invalidTargetHost
            }
        case .invalidHeaderEdit:
            self = switch error.mutation?.code {
            case .invalidHeaderName: .headerNameInvalid
            case .invalidHeaderValue: .headerValueInvalid
            case .protectedHeader, .nominatedHeader: .headerProtected
            default: .headerInvalid
            }
        default: self = Self(rawValue: error.code.rawValue) ?? .unsupportedStructure
        }
    }
    public init(documentError error: RuleValidationError) {
        switch error.code {
        case .actionNotAllowedAtJudgmentPoint: self = .actionNotAllowedAtResponsePoint
        case .actionNotAllowedAtCompletion: self = .actionNotAllowedAtCompletionPoint
        case .invalidOperator, .tooManyConditions, .tooManyActions, .noActions, .conditionNameRequired,
            .unexpectedConditionName, .invalidConditionName, .invalidConditionValue:
            self = Self(rawValue: error.code.rawValue) ?? .unsupportedStructure
        default: self.init(error)
        }
    }
}

public enum RuleDraftWarning: Equatable, Sendable {
    case hidesEverything, methodCase(String)
    public var localizationKey: String { self == .hidesEverything ? "rules.warning.hideEverything" : "rules.warning.methodCase" }
    public func message(localizer: Localizer = L10n.localizer) -> String {
        if case .methodCase(let method) = self { return localizer.format(localizationKey, arguments: [method]) }
        return localizer.string(localizationKey)
    }
}

public struct MarkColorEntry: Equatable, Sendable, Identifiable {
    public var id, rgba, titleKey: String
    public var stored: String { rgba }
    public var rgb: String { String(rgba.prefix(7)) }
    public var opacity: Double { MarkPalette.opacity(ofHex: rgba) }
}

public enum MarkColorChoice: Equatable, Sendable { case unchanged, themeDefault, entry(String), custom(String) }

public enum MarkColorCatalog {
    public static let entries: [MarkColorEntry] = [
        ("yellowTransparent", "#FFEC1A4D"), ("fuchsiaTransparent", "#FF19FF4D"), ("redTransparent", "#F985904D"),
        ("oliveTransparent", "#A7C7054D"), ("purpleTransparent", "#9F80FF4D"), ("maroonTransparent", "#C982824D"),
        ("aquaTransparent", "#55E9F64D"), ("limeTransparent", "#86F9864D"), ("greenTransparent", "#2F9E2F33"),
        ("tealTransparent", "#40BFAA4D"), ("blueTransparent", "#478CD133"), ("navyTransparent", "#00158033"),
        ("yellow", "#FFEC1AFF"), ("fuchsia", "#FF19FFFF"), ("red", "#DB3B4BFF"), ("olive", "#808000FF"),
        ("purple", "#800080FF"), ("maroon", "#800000FF"), ("aqua", "#03FFFFFF"), ("lime", "#03FF00FF"),
        ("green", "#008000FF"), ("teal", "#008080FF"), ("blue", "#336CDCFF"), ("navy", "#0404ABFF"),
        ("white", "#FFFFFFFF"), ("silverTransparent", "#99999960"), ("grayTransparent", "#999999C0"),
        ("black", "#000000FF"),
    ].map { MarkColorEntry(id: $0.0, rgba: $0.1, titleKey: "rules.markColor.\($0.0)") }
    public static func entry(id: String) -> MarkColorEntry? { entries.first { $0.id == id } }
    public static func entry(forStored hex: String) -> MarkColorEntry? {
        guard let norm = FlowMark.normalizedHex(hex) else { return nil }
        return entries.first { norm.count == 9 ? $0.stored == norm : $0.rgb == norm }
    }
    public static func choice(forStored stored: String?) -> MarkColorChoice {
        guard let stored, stored != MarkAction.unchangedColor else { return .unchanged }
        if stored == MarkAction.defaultColor { return .themeDefault }
        return entry(forStored: stored).map { .entry($0.id) } ?? .custom(stored)
    }
    public static func opacity(of choice: MarkColorChoice) -> Double {
        switch choice {
        case .entry(let id): entry(id: id)?.opacity ?? 1
        case .custom(let hex): MarkPalette.opacity(ofHex: hex)
        case .unchanged, .themeDefault: 1
        }
    }
    public static func stored(for choice: MarkColorChoice) -> String {
        switch choice {
        case .unchanged: MarkAction.unchangedColor
        case .themeDefault: MarkAction.defaultColor
        case .entry(let id): entry(id: id)?.stored ?? MarkAction.unchangedColor
        case .custom(let hex): hex
        }
    }
    public static func title(of choice: MarkColorChoice, localizer: Localizer = L10n.localizer) -> String {
        switch choice {
        case .unchanged: localizer.string("rules.markColor.unchanged")
        case .themeDefault: localizer.string("rules.markColor.default")
        case .entry(let id): entry(id: id).map { localizer.string($0.titleKey) } ?? id
        case .custom(let hex): hex
        }
    }
    public static func choices(including current: MarkColorChoice? = nil) -> [MarkColorChoice] {
        var result: [MarkColorChoice] = [.unchanged, .themeDefault] + entries.map { .entry($0.id) }
        if case .custom? = current, let current { result.append(current) }
        return result
    }
}

public struct MarkDraft: Equatable, Sendable {
    public var background: String = MarkAction.unchangedColor
    public var foreground: String?
    public var text = ""
    public internal(set) var backgroundEntry: String?
    public internal(set) var foregroundEntry: String?
    public var backgroundChoice: MarkColorChoice { Self.choice(background, entry: backgroundEntry) }
    public var foregroundChoice: MarkColorChoice { Self.choice(foreground, entry: foregroundEntry) }
    public mutating func setBackground(_ choice: MarkColorChoice) {
        background = MarkColorCatalog.stored(for: choice)
        backgroundEntry = if case .entry(let id) = choice { id } else { nil }
    }
    public mutating func setForeground(_ choice: MarkColorChoice) {
        foreground = choice == .unchanged ? nil : MarkColorCatalog.stored(for: choice)
        foregroundEntry = if case .entry(let id) = choice { id } else { nil }
    }
    private static func choice(_ stored: String?, entry: String?) -> MarkColorChoice {
        if let entry, let found = MarkColorCatalog.entry(id: entry), let stored, let norm = FlowMark.normalizedHex(stored),
            found.stored == norm || (norm.count == 7 && found.rgb == norm)
        {
            return .entry(entry)
        }
        return MarkColorCatalog.choice(forStored: stored)
    }
}

extension CommentAction.Mode { public var localizationKey: String { "rules.comment.mode.\(rawValue)" } }

public struct CommentDraft: Equatable, Sendable {
    public var mode: CommentAction.Mode = .append
    public var text = "", replacement = ""
    public var caseSensitive = false
}

public struct OccurrenceDraft: Equatable, Sendable {
    public static let maxCount = 9999
    public private(set) var isSpecific: Bool
    public private(set) var countText: String
    public private(set) var preserved: ClosedRange<Int>?
    public static let any = OccurrenceDraft(isSpecific: false, countText: "1", preserved: nil)
    public init(_ occurrence: Occurrence) {
        if case .times(let r) = occurrence { (isSpecific, countText, preserved) = (true, String(r.upperBound), r) } else { self = .any }
    }
    init(isSpecific: Bool, countText: String, preserved: ClosedRange<Int>? = nil) { (self.isSpecific, self.countText, self.preserved) = (isSpecific, countText, preserved) }
    public var preservedLegacyRange: ClosedRange<Int>? { preserved.flatMap { $0.lowerBound > 1 ? $0 : nil } }
    public mutating func setSpecific(_ specific: Bool) { isSpecific = specific }
    public mutating func setCountText(_ text: String) {
        countText = text
        if let preserved, countText.trimmed != String(preserved.upperBound) { self.preserved = nil }
    }
    public var occurrence: Occurrence? {
        guard isSpecific else { return Occurrence.any }
        if let preserved, countText.trimmed == String(preserved.upperBound) { return .times(preserved) }
        guard let count = Int(countText.trimmed), (1...Self.maxCount).contains(count) else { return nil }
        return .times(1...count)
    }
    public var issue: RuleDraftIssue? {
        guard isSpecific, occurrence == nil else { return nil }
        return Int(countText.trimmed) == nil ? .notANumber : .invalidConditionValue
    }
}

extension MockBlockReason {
    public var localizationKey: String { "rules.mock.blocked.\(rawValue)" }
    public var localizedDescription: String { L10n.string(localizationKey) }
}

public struct RuleEditorDraft: Equatable, Sendable, Identifiable {
    public var id: UUID
    public var name = ""
    public var enabled = true
    public var kind: RuleKind {
        didSet {
            guard kind == .mapLocalDirectory, oldValue != kind else { return }
            match.syntax = .literal
            match.pathMode = .prefix
            matchMode = .all
        }
    }
    public var direction: HTTPMessageDirection = .request
    public var matchMode: ConditionGroup.Mode = .all
    public var match = RuleMatchDraft()
    public var mapRemote = MapRemoteDraft()
    public var mapLocal = MapLocalDraft()
    public var mapLocalDirectory = MapLocalDirectoryDraft()
    public var rewriteStatus = RewriteStatusDraft()
    public var mark = MarkDraft(background: MarkPalette.presets[0].lightHex)
    public var comment = CommentDraft(caseSensitive: true)
    public var breakpointMode: BreakpointPauseMode = .headers
    public init(kind: RuleKind, id: UUID = UUID()) {
        self.id = id
        self.kind = kind
        if kind == .mapLocalDirectory { match.pathMode = .prefix }
    }
    public var effectiveDirection: HTTPMessageDirection {
        kind == .rewriteStatus ? .response : ((kind == .editHeaders || kind == .breakpoint || kind == .rewriteBody) ? direction : .request)
    }
    public func validate(order: Int, limits: RulesLimits = RulesLimits()) -> (rule: Rule?, issues: [RuleDraftField: RuleDraftIssue]) {
        var doc = RuleDocument.seed(from: self, limits: limits)
        doc.order = order
        let result = doc.validate(limits: limits)
        return (result.rule, result.issues[.name].map { [.name: $0] } ?? [:])
    }
    public static func fromFlow(_ flow: Flow, kind: RuleKind) -> RuleEditorDraft {
        let target = flow.messages[.downstreamRequest]?.target ?? HTTPMessageTarget(
            scheme: flow.scheme, host: flow.host, port: flow.port, method: flow.method, pathAndQuery: flow.path)
        var draft = RuleEditorDraft(kind: kind)
        draft.name = target.host
        draft.match.scheme = RuleSchemeChoice(rawValue: target.scheme.lowercased()) ?? .any
        draft.match.host = target.host
        draft.match.port = String(target.port)
        draft.match.method = target.method
        draft.match.pathMode = .exact
        draft.match.path = target.pathAndQuery
        if kind == .mapLocalDirectory {
            let pathOnly = target.pathAndQuery.prefix { $0 != "?" }
            draft.match.pathMode = .prefix
            draft.match.path = pathOnly.lastIndex(of: "/").map { String(pathOnly[...$0]) } ?? "/"
        }
        draft.mapRemote.targetScheme = RuleTargetScheme(rawValue: target.scheme.lowercased()) ?? .https
        draft.mapRemote.targetHost = target.host
        draft.mapRemote.targetPort = String(target.port)
        if kind == .rewriteBody { draft.direction = .response }
        if kind == .rewriteStatus { draft.rewriteStatus.status = flow.statusCode.map(String.init) ?? "" }
        return draft
    }
}

enum ResponseMockDraft {
    static func make(from flow: Flow, source: ResponseMockSource, asset: ManagedAsset) -> RuleEditorDraft {
        var draft = RuleEditorDraft.fromFlow(flow, kind: .mapLocal)
        draft.name = L10n.format("rules.mock.draftName", draft.match.host)
        draft.mapLocal.asset = asset
        draft.mapLocal.status = String(source.status)
        draft.mapLocal.headers = source.headers.rows
        return draft
    }
    static func reader(
        lease: HTTPBodyReadLease, slice: HTTPBodySlice, progress: @escaping @Sendable (Int64) async -> Void
    ) -> @Sendable (Int64, Int) async throws -> Data {
        { offset, maxBytes in
            await progress(offset)
            let remaining = Int64(slice.count) - offset
            guard offset >= 0, remaining > 0 else { return Data() }
            let wanted = Int(min(Int64(min(maxBytes, HTTPBodyReadLease.maxReadBytes)), remaining))
            return wanted > 0 ? try await lease.read(offset: slice.offset + Int(offset), maxBytes: wanted) : Data()
        }
    }
}
