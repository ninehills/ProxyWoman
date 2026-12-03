import FlowStore
import Foundation
import RulesEngine

public enum ActionType: String, CaseIterable, Sendable, Identifiable, Hashable {
    case modifyURL, modifyQuery, editRequestHeaders, editRequestCookies, rewriteRequestBody, mapRemote, requestBreakpoint, delay
    case rewriteStatus, editResponseHeaders, editResponseCookies, rewriteResponseBody, responseBreakpoint
    case returnFile, returnDirectory, returnHandwritten, returnPreset
    case closeConnectionGraceful, closeConnectionReset, returnConnectTunnel, noDecrypt
    case hide, mark, comment, magicString
    public enum Side: Sendable { case request, response, both, none }
    public enum Reason: String, Equatable, Sendable {
        case requestSideAtResponsePoint, onlyAnnotationAtCompletion, needsConnectPointConditions, connectOnlyMixed
    }
    public enum Availability: Equatable, Sendable { case available, unavailable(Reason) }
    public struct Traits: Equatable, Sendable {
        public var isConnectOnly, canRunAtConnect, isAnnotation: Bool
    }
    public var id: String { rawValue }
    public var titleKey: String { "rules.actionType.\(rawValue)" }
    public var hintKey: String { "rules.actionType.\(rawValue).hint" }
    public var side: Side {
        switch self {
        case .modifyURL, .modifyQuery, .editRequestHeaders, .editRequestCookies, .rewriteRequestBody, .mapRemote,
            .requestBreakpoint, .returnDirectory, .returnConnectTunnel, .noDecrypt: .request
        case .rewriteStatus, .editResponseHeaders, .editResponseCookies, .rewriteResponseBody, .responseBreakpoint: .response
        case .hide, .mark, .comment: .none
        default: .both
        }
    }
    public var isIntrinsicallyFinal: Bool {
        switch self {
        case .returnFile, .returnDirectory, .hide, .returnHandwritten, .returnPreset, .closeConnectionGraceful,
            .closeConnectionReset, .returnConnectTunnel, .noDecrypt: true
        default: false
        }
    }
    public var isConnectOnly: Bool { self == .noDecrypt || self == .returnConnectTunnel }
    public var canRunAtConnect: Bool {
        switch self {
        case .closeConnectionGraceful, .closeConnectionReset, .mark, .comment, .hide, .noDecrypt, .returnConnectTunnel: true
        default: false
        }
    }
    public var isAnnotation: Bool { self == .hide || self == .mark || self == .comment }
    public var traits: Traits { Traits(isConnectOnly: isConnectOnly, canRunAtConnect: canRunAtConnect, isAnnotation: isAnnotation) }
    public init?(_ kind: ActionKind) {
        self = switch kind {
        case .modifyURL: .modifyURL
        case .modifyQuery: .modifyQuery
        case .editHeaders(let d, _): d == .request ? .editRequestHeaders : .editResponseHeaders
        case .editCookies(let d, _): d == .request ? .editRequestCookies : .editResponseCookies
        case .rewriteBody(let d, _): d == .request ? .rewriteRequestBody : .rewriteResponseBody
        case .mapRemote: .mapRemote
        case .breakpoint(let d, _): d == .request ? .requestBreakpoint : .responseBreakpoint
        case .delay: .delay
        case .rewriteStatus: .rewriteStatus
        case .returnFile: .returnFile
        case .returnDirectory: .returnDirectory
        case .returnHandwritten: .returnHandwritten
        case .returnPreset: .returnPreset
        case .closeConnection(let m): m == .graceful ? .closeConnectionGraceful : .closeConnectionReset
        case .returnConnectTunnel: .returnConnectTunnel
        case .noDecrypt: .noDecrypt
        case .hide: .hide
        case .mark: .mark
        case .comment: .comment
        case .magicString: .magicString
        }
    }
    public func traits(of kind: ActionKind?) -> Traits {
        guard self == .magicString, case .magicString(let text)? = kind,
            case .success(let r) = MagicStringAction.resolve(text)
        else { return traits }
        return Traits(isConnectOnly: r.isConnectOnly, canRunAtConnect: r.canRunAtConnect, isAnnotation: r.isAnnotation)
    }
    public func availability(at point: EvaluationPoint, conditionsAreConnectOnly: Bool, siblings: [ActionType]) -> Availability {
        availability(of: traits, at: point, conditionsAreConnectOnly: conditionsAreConnectOnly, siblings: siblings.map(\.traits))
    }
    public func availability(of traits: Traits, at point: EvaluationPoint, conditionsAreConnectOnly: Bool, siblings: [Traits]) -> Availability {
        if point == .completion, !traits.isAnnotation { return .unavailable(.onlyAnnotationAtCompletion) }
        if traits.isConnectOnly, !conditionsAreConnectOnly { return .unavailable(.needsConnectPointConditions) }
        if (!traits.canRunAtConnect && siblings.contains(where: \.isConnectOnly))
            || (traits.isConnectOnly && siblings.contains(where: { !$0.canRunAtConnect }))
        {
            return .unavailable(.connectOnlyMixed)
        }
        return .available
    }
    public static func explanationKey(_ reason: Reason) -> String { "rules.unavailable.\(reason.rawValue)" }
}

public enum ActionCardState: Equatable, Sendable {
    case active, final, unreachable, requestVisibleOnly, requestSkippedAtResponse, blocked(ActionType.Reason)
    public var labelKey: String? { self == .final ? "rules.card.final" : (self == .unreachable ? "rules.card.unreachable" : nil) }
    public var explanationKey: String? {
        switch self {
        case .active, .final: nil
        case .requestVisibleOnly: "rules.card.requestVisibleOnly"
        case .requestSkippedAtResponse: "rules.card.requestSkippedAtResponse"
        case .unreachable: "rules.card.afterFinal"
        case .blocked(let reason): ActionType.explanationKey(reason)
        }
    }
}

public struct ActionCardNotice: Equatable, Hashable, Sendable {
    public var warning: ActionExecutionWarning
    public var isError: Bool { warning.isError }
    public var textKey: String
}

public enum ActionBanner: Equatable, Sendable {
    case errors, warnings
    public var textKey: String { self == .errors ? "rules.banner.actionsErrors" : "rules.banner.actionsWarnings" }
}

public enum ActionCardAnalysis {
    public struct Result: Equatable, Sendable {
        public var states: [ActionCardState]
        public var notices: [[ActionCardNotice]]
        public var banner: ActionBanner?
    }
    public static func analyze(rule: Rule, types: [ActionType], conditionsAreConnectOnly: Bool) -> Result {
        let (point, found) = (rule.conditions.judgmentPoint, RuleValidation.executionWarnings(rule))
        let traits = zip(types, rule.actions).map { $0.traits(of: $1.kind) }
        var states: [ActionCardState] = []
        var notices: [[ActionCardNotice]] = []
        for (i, action) in rule.actions.enumerated() {
            let warnings = found[i] ?? []
            let resolved = resolvedKind(of: action)
            notices.append(warnings.map { ActionCardNotice(warning: $0, textKey: textKey($0, resolved: resolved)) })
            guard types.indices.contains(i) else {
                states.append(.active)
                continue
            }
            var siblings = traits
            siblings.remove(at: i)
            if case .unavailable(let r) = types[i].availability(of: traits[i], at: point, conditionsAreConnectOnly: conditionsAreConnectOnly, siblings: siblings) {
                states.append(.blocked(r))
            } else if warnings.contains(.afterFinalAction) { states.append(.unreachable) }
            else if warnings.contains(.requestActionVisibleOnly) {
                states.append(RecordedRequestEditing.appliesToRecord(resolved) ? .requestVisibleOnly : .requestSkippedAtResponse)
            } else {
                states.append(isEffectivelyFinal(action) ? .final : .active)
            }
        }
        let all = notices.joined()
        return Result(states: states, notices: notices, banner: all.contains(where: \.isError) ? .errors : (all.isEmpty ? nil : .warnings))
    }
    static func resolvedKind(of action: RuleAction) -> ActionKind {
        guard case .magicString(let text) = action.kind, case .success(let kind) = MagicStringAction.resolve(text) else { return action.kind }
        return kind
    }
    private static func isEffectivelyFinal(_ action: RuleAction) -> Bool {
        if case .magicString(let text) = action.kind, MagicStringAction.isExit(text) { return true }
        return RuleAction(resolvedKind(of: action), isFinal: action.isFinal).isFinalEffective
    }
    static func textKey(_ warning: ActionExecutionWarning, resolved: ActionKind) -> String {
        switch warning {
        case .requestActionVisibleOnly: RecordedRequestEditing.appliesToRecord(resolved) ? "rules.card.requestVisibleOnly" : "rules.card.requestSkippedAtResponse"
        case .matchPointUncertain: "rules.notice.matchPointUncertain"
        case .requestActionAfterResponseAction: "rules.notice.requestAfterResponse"
        case .noDecryptNeedsSimpleConditions: "rules.notice.noDecryptConditions"
        case .multipleManualResponses: "rules.notice.multipleManualResponses"
        case .afterFinalAction: "rules.card.afterFinal"
        }
    }
}

public enum ActionField: Hashable, Sendable {
    case urlFind, urlReplacement, queryRow(UUID), cookieRow(UUID), headerRow(UUID), bodyStreamJSONPath, bodyFind, bodyReplacement
    case targetScheme, targetHost, targetPort, targetPath, status, delay
    case magicString, handwritten, presetLocation, presetChallenge, presetBody, directory, file, directoryPrefix
    case markColor, markForeground, markText, commentText, commentFind, commentReplacement, type, final
}

public enum ActionWarning: Equatable, Sendable { case contentLengthCorrected, hideCutsLowerRules, markTextColorNeedsBackground }

public struct ActionBuildResult: Equatable, Sendable {
    public var action: RuleAction?
    public var issues: [ActionField: RuleDraftIssue] = [:]
    public var warnings: [ActionWarning] = []
}

enum KeyedMethod: String, Equatable, Sendable {
    case set, findReplace, regex, addIfMissing, appendToValue, remove, append, add
    static let standard: [Self] = [.set, .findReplace, .regex, .addIfMissing, .appendToValue, .remove]
    var isLegacy: Bool { self == .append || self == .add }
    var allowsEmptyName: Bool { self != .addIfMissing && !isLegacy }
}

struct KeyedRow: Identifiable, Equatable, Sendable {
    var id = UUID()
    var method: KeyedMethod = .set
    var name = ""
    var value = ""
    var replacement = ""
    var caseSensitive = false
    var nameCaseSensitive: Bool?
    var isPristine: Bool { method == .set && name.isEmpty && value.isEmpty && replacement.isEmpty && !caseSensitive && nameCaseSensitive == nil }
    func nameCaseOn(defaultOn: Bool) -> Bool { nameCaseSensitive ?? defaultOn }
    init(method: KeyedMethod = .set, name: String = "", value: String = "", replacement: String = "", caseSensitive: Bool = false, nameCaseSensitive: Bool? = nil) {
        (self.method, self.name, self.value, self.replacement, self.caseSensitive, self.nameCaseSensitive) = (method, name, value, replacement, caseSensitive, nameCaseSensitive)
    }
    init(_ e: HeaderEdit) {
        let f = e.nameCaseSensitive
        switch e {
        case .set(let n, let v, _): self.init(method: .set, name: n, value: v, nameCaseSensitive: f)
        case .addIfMissing(let n, let v, _): self.init(method: .addIfMissing, name: n, value: v, nameCaseSensitive: f)
        case .append(let n, let v, _): self.init(method: .append, name: n, value: v, nameCaseSensitive: f)
        case .appendToValue(let n, let t, _): self.init(method: .appendToValue, name: n, value: t, nameCaseSensitive: f)
        case .findReplace(let n, let x, let r, let cs, _): self.init(method: .findReplace, name: n, value: x, replacement: r, caseSensitive: cs, nameCaseSensitive: f)
        case .regex(let n, let p, let r, let cs, _): self.init(method: .regex, name: n, value: p, replacement: r, caseSensitive: cs, nameCaseSensitive: f)
        case .remove(let n, _): self.init(method: .remove, name: n, nameCaseSensitive: f)
        }
    }
    init(_ e: QueryEdit) {
        let f = e.nameCaseSensitive
        switch e {
        case .set(let n, let v, _): self.init(method: .set, name: n, value: v, nameCaseSensitive: f)
        case .add(let n, let v, _): self.init(method: .add, name: n, value: v, nameCaseSensitive: f)
        case .remove(let n, _): self.init(method: .remove, name: n, nameCaseSensitive: f)
        case .addIfMissing(let n, let v, _): self.init(method: .addIfMissing, name: n, value: v, nameCaseSensitive: f)
        case .appendToValue(let n, let t, _): self.init(method: .appendToValue, name: n, value: t, nameCaseSensitive: f)
        case .findReplace(let n, let x, let r, let cs, _): self.init(method: .findReplace, name: n ?? "", value: x, replacement: r, caseSensitive: cs, nameCaseSensitive: f)
        case .regex(let n, let p, let r, let cs, _): self.init(method: .regex, name: n ?? "", value: p, replacement: r, caseSensitive: cs, nameCaseSensitive: f)
        }
    }
    init(_ e: CookieEdit) {
        let f = e.nameCaseSensitive
        switch e {
        case .set(let n, let v, _): self.init(method: .set, name: n, value: v, nameCaseSensitive: f)
        case .addIfMissing(let n, let v, _): self.init(method: .addIfMissing, name: n, value: v, nameCaseSensitive: f)
        case .remove(let n, _): self.init(method: .remove, name: n, nameCaseSensitive: f)
        case .appendToValue(let n, let t, _): self.init(method: .appendToValue, name: n, value: t, nameCaseSensitive: f)
        case .findReplace(let n, let x, let r, let cs, _): self.init(method: .findReplace, name: n ?? "", value: x, replacement: r, caseSensitive: cs, nameCaseSensitive: f)
        case .regex(let n, let p, let r, let cs, _): self.init(method: .regex, name: n ?? "", value: p, replacement: r, caseSensitive: cs, nameCaseSensitive: f)
        }
    }
    func headerEdit() -> HeaderEdit {
        switch method {
        case .set, .add: .set(name: name, value: value, nameCaseSensitive: nameCaseSensitive)
        case .addIfMissing: .addIfMissing(name: name, value: value, nameCaseSensitive: nameCaseSensitive)
        case .append: .append(name: name, value: value, nameCaseSensitive: nameCaseSensitive)
        case .appendToValue: .appendToValue(name: name, text: value, nameCaseSensitive: nameCaseSensitive)
        case .findReplace: .findReplace(name: name, find: value, replacement: replacement, caseSensitive: caseSensitive, nameCaseSensitive: nameCaseSensitive)
        case .regex: .regex(name: name, pattern: value, replacement: replacement, caseSensitive: caseSensitive, nameCaseSensitive: nameCaseSensitive)
        case .remove: .remove(name: name, nameCaseSensitive: nameCaseSensitive)
        }
    }
    func queryEdit() -> QueryEdit {
        switch method {
        case .set, .append: .set(name: name, value: value, nameCaseSensitive: nameCaseSensitive)
        case .add: .add(name: name, value: value, nameCaseSensitive: nameCaseSensitive)
        case .remove: .remove(name: name, nameCaseSensitive: nameCaseSensitive)
        case .addIfMissing: .addIfMissing(name: name, value: value, nameCaseSensitive: nameCaseSensitive)
        case .appendToValue: .appendToValue(name: name, text: value, nameCaseSensitive: nameCaseSensitive)
        case .findReplace: .findReplace(name: name.nilIfEmpty, find: value, replacement: replacement, caseSensitive: caseSensitive, nameCaseSensitive: nameCaseSensitive)
        case .regex: .regex(name: name.nilIfEmpty, pattern: value, replacement: replacement, caseSensitive: caseSensitive, nameCaseSensitive: nameCaseSensitive)
        }
    }
    func cookieEdit() -> CookieEdit {
        switch method {
        case .set, .add, .append: .set(name: name, value: value, nameCaseSensitive: nameCaseSensitive)
        case .addIfMissing: .addIfMissing(name: name, value: value, nameCaseSensitive: nameCaseSensitive)
        case .remove: .remove(name: name, nameCaseSensitive: nameCaseSensitive)
        case .appendToValue: .appendToValue(name: name, text: value, nameCaseSensitive: nameCaseSensitive)
        case .findReplace: .findReplace(name: name.nilIfEmpty, find: value, replacement: replacement, caseSensitive: caseSensitive, nameCaseSensitive: nameCaseSensitive)
        case .regex: .regex(name: name.nilIfEmpty, pattern: value, replacement: replacement, caseSensitive: caseSensitive, nameCaseSensitive: nameCaseSensitive)
        }
    }
}

extension URLEditAction.Mode { public var titleKey: String { "rules.urlMode.\(rawValue)" } }
extension PresetResponse.Preset { public var titleKey: String { "rules.preset.\(rawValue)" } }

public struct URLEditDraft: Equatable, Sendable {
    public var mode: URLEditAction.Mode = .set
    public var find = "", replacement = ""
    public var caseSensitive = false, preserveCredentials = false
}

public enum BodyMode: String, CaseIterable, Sendable {
    case setValue, findReplace, regex, streamReplace, remove
    public var titleKey: String {
        switch self {
        case .setValue: "rules.bodyOperation.setValue"
        case .findReplace: "rules.bodyOperation.findReplace"
        case .regex: "rules.rewriteBody.syntax.regex"
        case .streamReplace: "rules.bodyOperation.streamReplace"
        case .remove: "rules.bodyOperation.clear"
        }
    }
}

public struct BodyEditDraft: Equatable, Sendable {
    public var operation: BodyRewriteOperation = .findReplace
    public var syntax: BodyFindSyntax = .text
    public var find = "", replacement = ""
    public var caseSensitive = true
    public var scope: BodyReplaceScope = .all
    public var editorLanguage: String?
    public var streamJSONPath = ""
    public var mode: BodyMode {
        get {
            switch operation {
            case .setValue: .setValue
            case .clear: .remove
            case .findReplace: syntax == .regex ? .regex : .findReplace
            case .streamReplace: .streamReplace
            }
        }
        set {
            operation = switch newValue {
            case .setValue: .setValue
            case .remove: .clear
            case .findReplace, .regex: .findReplace
            case .streamReplace: .streamReplace
            }
            if newValue == .findReplace { syntax = .text } else if newValue == .regex || newValue == .streamReplace { syntax = .regex }
        }
    }
}

public struct ActionDraft: Identifiable, Equatable, Sendable {
    struct Baseline: Equatable, Sendable {
        var original: RuleAction
        var built: RuleAction?
    }
    struct SplitOrigin: Equatable, Sendable {
        var group: UUID
        var index: Int
        var count: Int
        var original: RuleAction
    }
    public var id: UUID
    public private(set) var type: ActionType
    public var isFinal = false
    public var url = URLEditDraft()
    var keyedRows: [KeyedRow] = [KeyedRow()]
    public var body = BodyEditDraft()
    public var remote = MapRemoteDraft()
    public var status = RewriteStatusDraft()
    public var breakpointMode: BreakpointPauseMode = .headers
    public var delayText = ""
    public var file = MapLocalDraft()
    public var directory = MapLocalDirectoryDraft()
    public var directoryPrefix = "/"
    public var handwrittenText = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n"
    public var preset = PresetResponse.Preset.notFound404
    public var presetLocation = MagicStringAction.defaultRedirectLocation
    public var presetChallenge = ""
    public var presetBody = ""
    public var mark = MarkDraft()
    public var comment = CommentDraft()
    public var magicText = ""
    public private(set) var opaque: RuleAction?
    private(set) var baseline: Baseline?
    private(set) var split: SplitOrigin?
    public var isOpaque: Bool { opaque != nil }
    public var traits: ActionType.Traits { type.traits(of: type == .magicString ? .magicString(magicText) : nil) }
    public init(type: ActionType, id: UUID = UUID()) { (self.id, self.type) = (id, type) }
    public init(action: RuleAction) { self.init(action: action, typeOf: { ActionType($0) }) }
    init(action: RuleAction, typeOf: (ActionKind) -> ActionType?) {
        guard let type = typeOf(action.kind) else {
            self.init(type: .modifyURL)
            (isFinal, opaque) = (action.isFinal, action)
            return
        }
        self.init(type: type)
        isFinal = action.isFinal
        load(action.kind)
        baseline = Baseline(original: action, built: buildForm(limits: RulesLimits()).action)
    }
    private mutating func load(_ kind: ActionKind) {
        switch kind {
        case .modifyURL(let e):
            url = URLEditDraft(mode: e.mode, find: e.find, replacement: e.replacement, caseSensitive: e.caseSensitive, preserveCredentials: e.preserveCredentials)
        case .modifyQuery(let e): keyedRows = e.operations.isEmpty ? [KeyedRow()] : e.operations.map(KeyedRow.init)
        case .editCookies(_, let ops): keyedRows = ops.isEmpty ? [KeyedRow()] : ops.map(KeyedRow.init)
        case .editHeaders(_, let ops): keyedRows = ops.isEmpty ? [KeyedRow()] : ops.map(KeyedRow.init)
        case .rewriteBody(_, let r):
            body = BodyEditDraft(operation: r.operation, syntax: r.syntax, find: r.find, replacement: r.replacement, caseSensitive: r.caseSensitive, scope: r.scope, editorLanguage: r.editorLanguage, streamJSONPath: r.streamJSONPath ?? "")
        case .mapRemote(let t):
            let repl: String? = if case .replace(let p) = t.path { p } else { nil }
            remote = MapRemoteDraft(targetScheme: RuleTargetScheme(rawValue: t.targetScheme.lowercased()) ?? .https, targetHost: t.targetHost, targetPort: String(t.targetPort), pathChoice: repl == nil ? .preserve : .replace, replacementPath: repl ?? "", preserveCredentials: t.preserveCredentials)
        case .breakpoint(_, let mode): breakpointMode = mode
        case .delay(let ms): delayText = String(ms)
        case .rewriteStatus(let r): status = RewriteStatusDraft(status: r.text, includeLocalResponses: r.includeLocalResponses)
        case .returnFile(let l):
            file = MapLocalDraft(asset: ManagedAsset(id: l.assetID, size: 0, displayName: "", importedAt: .distantPast), status: String(l.status), headers: l.headers.rows)
        case .returnDirectory(let s, let prefix):
            directory = MapLocalDirectoryDraft(bookmark: s.bookmark, displayName: s.displayName, servesIndex: s.servesIndex, missing: s.missing, headers: s.headers.rows)
            directoryPrefix = prefix
        case .returnHandwritten(let r): handwrittenText = r.text
        case .returnPreset(let s):
            (preset, presetLocation, presetChallenge, presetBody) = (s.preset, s.location ?? MagicStringAction.defaultRedirectLocation, s.challenge ?? "", s.body ?? "")
        case .mark(let s): mark = MarkDraft(background: s.background, foreground: s.foreground, text: s.text ?? "")
        case .comment(let s): comment = CommentDraft(mode: s.mode, text: s.text, replacement: s.replacement, caseSensitive: s.caseSensitive)
        case .magicString(let text): magicText = text
        case .closeConnection, .returnConnectTunnel, .noDecrypt, .hide: break
        }
    }
    public static func cards(for action: RuleAction) -> [ActionDraft] {
        func split<Edit>(_ edits: [Edit], _ make: (Edit) -> ActionKind) -> [ActionDraft] {
            let group = UUID()
            return edits.enumerated().map { i, edit in
                var card = ActionDraft(action: RuleAction(make(edit), isFinal: i == edits.count - 1 ? action.isFinal : false))
                card.split = SplitOrigin(group: group, index: i, count: edits.count, original: action)
                return card
            }
        }
        return switch action.kind {
        case .editHeaders(let d, let ops) where ops.count > 1: split(ops) { .editHeaders(direction: d, operations: [$0]) }
        case .editCookies(let d, let ops) where ops.count > 1: split(ops) { .editCookies(direction: d, operations: [$0]) }
        case .modifyQuery(let e) where e.operations.count > 1: split(e.operations) { .modifyQuery(QueryEditAction(operations: [$0])) }
        default: [ActionDraft(action: action)]
        }
    }
    func isUnchanged(since result: ActionBuildResult) -> Bool {
        guard let baseline, let built = baseline.built, let now = result.action, result.issues.isEmpty else { return false }
        return now.kind == built.kind
    }
    func isUntouched(limits: RulesLimits) -> Bool { isUnchanged(since: buildForm(limits: limits)) }
    public func referencedAssetIDs() -> Set<UUID> {
        if let opaque { return if case .returnFile(let l) = opaque.kind { [l.assetID] } else { [] } }
        return type == .returnFile ? (file.asset.map { [$0.id] } ?? []) : []
    }
    public mutating func setType(_ newType: ActionType) {
        (type, opaque) = (newType, nil)
        if newType == .rewriteRequestBody, body.mode == .streamReplace { body.mode = .regex }
        defaultKeyCaseOff()
    }
    private var isKeyed: Bool { ActionEditorDescriptor.hasKey(type) }
    var activeRow: KeyedRow? { isKeyed ? keyedRows.first : nil }
    mutating func mutateFirstRow(_ change: (inout KeyedRow) -> Void) {
        guard isKeyed else { return }
        if keyedRows.isEmpty { keyedRows = [KeyedRow()] }
        change(&keyedRows[0])
    }
    mutating func defaultKeyCaseOff() {
        if baseline == nil, isKeyed, keyedRows.count == 1, keyedRows[0].isPristine { keyedRows[0].nameCaseSensitive = false }
    }
    public var keyCaseOn: Bool? { isKeyed ? (activeRow ?? KeyedRow()).nameCaseOn(defaultOn: type != .editRequestHeaders && type != .editResponseHeaders) : nil }
    public mutating func setKeyCase(_ on: Bool) {
        if isKeyed { for i in keyedRows.indices { keyedRows[i].nameCaseSensitive = on } }
    }
    func detachedCopy() -> ActionDraft {
        var copy = self
        (copy.id, copy.split) = (UUID(), nil)
        return copy
    }
    public var usesFindBox: Bool { modeID == "findReplace" || modeID == "regex" || modeID == "streamReplace" }
    public var keyText: String {
        get { activeRow?.name ?? "" }
        set { mutateFirstRow { $0.name = newValue } }
    }
    public var findText: String {
        get {
            switch type {
            case .modifyURL: url.find
            case .rewriteRequestBody, .rewriteResponseBody: body.find
            case .comment: comment.text
            default: activeRow?.value ?? ""
            }
        }
        set {
            switch type {
            case .modifyURL: url.find = newValue
            case .rewriteRequestBody, .rewriteResponseBody: body.find = newValue
            case .comment: comment.text = newValue
            default: mutateFirstRow { $0.value = newValue }
            }
        }
    }
    public var valueText: String {
        get {
            switch type {
            case .modifyURL: url.replacement
            case .rewriteRequestBody, .rewriteResponseBody: body.replacement
            case .comment: usesFindBox ? comment.replacement : comment.text
            case .rewriteStatus: status.status
            case .delay: delayText
            case .magicString: magicText
            default: usesFindBox ? (activeRow?.replacement ?? "") : (activeRow?.value ?? "")
            }
        }
        set {
            switch type {
            case .modifyURL: url.replacement = newValue
            case .rewriteRequestBody, .rewriteResponseBody: body.replacement = newValue
            case .comment: if usesFindBox { comment.replacement = newValue } else { comment.text = newValue }
            case .rewriteStatus: status.status = String(newValue.prefix(RewriteStatusAction.maxTextCharacters))
            case .delay: delayText = newValue
            case .magicString: magicText = newValue
            default:
                let usesFind = usesFindBox
                mutateFirstRow { if usesFind { $0.replacement = newValue } else { $0.value = newValue } }
            }
        }
    }
    public var matchCase: Bool {
        get {
            switch type {
            case .modifyURL: url.caseSensitive
            case .rewriteRequestBody, .rewriteResponseBody: body.caseSensitive
            case .comment: comment.caseSensitive
            default: activeRow?.caseSensitive ?? false
            }
        }
        set {
            switch type {
            case .modifyURL: url.caseSensitive = newValue
            case .rewriteRequestBody, .rewriteResponseBody: body.caseSensitive = newValue
            case .comment: comment.caseSensitive = newValue
            default: mutateFirstRow { $0.caseSensitive = newValue }
            }
        }
    }
    public var editFields: (key: ActionField?, find: ActionField?, value: ActionField?, list: ActionField?) {
        func keyed(_ make: (UUID) -> ActionField) -> (ActionField?, ActionField?, ActionField?, ActionField?) {
            let r = keyedRows.first.map { make($0.id) }
            return (r, r, r, make(id))
        }
        return switch type {
        case .modifyURL: (nil, .urlFind, .urlReplacement, nil)
        case .rewriteRequestBody, .rewriteResponseBody: (nil, .bodyFind, .bodyReplacement, nil)
        case .comment: (nil, .commentFind, usesFindBox ? .commentReplacement : .commentText, nil)
        case .editRequestHeaders, .editResponseHeaders: keyed(ActionField.headerRow)
        case .editRequestCookies, .editResponseCookies: keyed(ActionField.cookieRow)
        case .modifyQuery: keyed(ActionField.queryRow)
        case .rewriteStatus: (nil, nil, .status, nil)
        case .delay: (nil, nil, .delay, nil)
        case .magicString: (nil, nil, .magicString, nil)
        default: (nil, nil, nil, nil)
        }
    }
    public func build(limits: RulesLimits = RulesLimits()) -> ActionBuildResult {
        var result = buildForm(limits: limits)
        if let baseline, isUnchanged(since: result) { result.action = RuleAction(baseline.original.kind, isFinal: isFinal) }
        return result
    }
    struct Outcome {
        var kind: ActionKind?
        var issues: [ActionField: RuleDraftIssue] = [:]
        var warnings: [ActionWarning] = []
        mutating func check(_ field: ActionField, _ kind: ActionKind, _ limits: RulesLimits) {
            if issues[field] == nil, let found = ActionDraft.issue(kind, limits) { issues[field] = found }
        }
        mutating func number(_ text: String, _ field: ActionField) -> Int? {
            let trimmed = text.trimmed
            guard !trimmed.isEmpty else {
                issues[field] = .required
                return nil
            }
            guard let value = Int(trimmed) else {
                issues[field] = .notANumber
                return nil
            }
            return value
        }
    }
    func buildForm(limits: RulesLimits) -> ActionBuildResult {
        if let opaque { return ActionBuildResult(action: opaque) }
        var o = Outcome()
        switch type {
        case .modifyURL:
            let kind = ActionKind.modifyURL(URLEditAction(mode: url.mode, find: url.find, replacement: url.replacement, caseSensitive: url.caseSensitive, preserveCredentials: url.preserveCredentials))
            if (url.mode == .set || url.mode == .append), url.replacement.isEmpty { o.issues[.urlReplacement] = .required }
            else if let err = Self.verdict(kind, limits) {
                o.issues[[.emptyEditFind, .findTooLong, .invalidRegex, .regexTooComplex].contains(err.code) ? .urlFind : .urlReplacement] = RuleDraftIssue(err)
            }
            o.kind = kind
        case .modifyQuery:
            o = buildKeyed(
                field: ActionField.queryRow, listField: .queryRow(id), empty: .invalidQueryEdit, blank: .invalidQueryEdit, limits: limits,
                single: { .modifyQuery(QueryEditAction(operations: [$0.queryEdit()])) }, whole: .modifyQuery(QueryEditAction(operations: keyedRows.map { $0.queryEdit() })))
        case .editRequestHeaders, .editResponseHeaders:
            let d: HTTPMessageDirection = type == .editRequestHeaders ? .request : .response
            o = buildKeyed(
                field: ActionField.headerRow, listField: .headerRow(id), empty: .required, blank: .headerNameInvalid, limits: limits,
                single: { .editHeaders(direction: d, operations: [$0.headerEdit()]) }, whole: .editHeaders(direction: d, operations: keyedRows.map { $0.headerEdit() }))
        case .editRequestCookies, .editResponseCookies:
            let d: HTTPMessageDirection = type == .editRequestCookies ? .request : .response
            o = buildKeyed(
                field: ActionField.cookieRow, listField: .cookieRow(id), empty: .invalidCookieEdit, blank: .invalidCookieEdit, limits: limits,
                single: { .editCookies(direction: d, operations: [$0.cookieEdit()]) }, whole: .editCookies(direction: d, operations: keyedRows.map { $0.cookieEdit() }))
        case .rewriteRequestBody, .rewriteResponseBody: o = buildBody(type == .rewriteRequestBody ? .request : .response, limits)
        case .mapRemote: o = buildMapRemote(limits)
        case .requestBreakpoint, .responseBreakpoint: o.kind = .breakpoint(direction: type == .requestBreakpoint ? .request : .response, mode: breakpointMode)
        case .delay:
            if let v = o.number(delayText, .delay) {
                o.kind = .delay(milliseconds: v)
                o.check(.delay, o.kind!, limits)
            }
        case .rewriteStatus:
            let text = status.status.trimmed
            if text.isEmpty { o.issues[.status] = .required }
            else if let parsed = RewriteStatusAction.parse(text, includeLocalResponses: status.includeLocalResponses) {
                o.kind = .rewriteStatus(parsed)
                o.check(.status, o.kind!, limits)
            } else {
                o.issues[.status] = text.utf8.first.map { $0 >= 48 && $0 <= 57 } == true ? .invalidStatus : .notANumber
            }
        case .returnFile: o = buildFile(limits)
        case .returnDirectory: o = buildDirectory(limits)
        case .returnHandwritten:
            let response = HandwrittenResponse(text: handwrittenText)
            let kind = ActionKind.returnHandwritten(response)
            if let found = Self.issue(kind, limits) { o.issues[.handwritten] = found }
            else {
                if case .success(let p) = response.parse(limits: limits), p.warnings.contains(.contentLengthCorrected) { o.warnings = [.contentLengthCorrected] }
                o.kind = kind
            }
        case .returnPreset: o = buildPreset(limits)
        case .closeConnectionGraceful, .closeConnectionReset: o.kind = .closeConnection(type == .closeConnectionGraceful ? .graceful : .reset)
        case .returnConnectTunnel: o.kind = .returnConnectTunnel
        case .noDecrypt: o.kind = .noDecrypt
        case .hide: (o.kind, o.warnings) = (.hide, [.hideCutsLowerRules])
        case .mark: o = buildMark(limits)
        case .comment: o = buildComment(limits)
        case .magicString:
            if magicText.isEmpty { o.issues[.magicString] = .required }
            else {
                let kind = ActionKind.magicString(magicText)
                if let found = Self.issue(kind, limits) {
                    o.issues[.magicString] = if case .failure(.localFilePath) = MagicStringAction.resolve(magicText) { .magicStringLocalFile } else { found }
                }
                o.kind = kind
            }
        }
        guard o.issues.isEmpty, let kind = o.kind else { return ActionBuildResult(action: nil, issues: o.issues, warnings: o.warnings) }
        return ActionBuildResult(action: RuleAction(kind, isFinal: isFinal), issues: [:], warnings: o.warnings)
    }
    func standInAction() -> RuleAction {
        if let opaque { return opaque }
        let kind: ActionKind = switch type {
        case .modifyURL: .modifyURL(URLEditAction(mode: .set, replacement: "https://a.invalid/"))
        case .modifyQuery: .modifyQuery(QueryEditAction(operations: [.remove(name: "a")]))
        case .editRequestHeaders: .editHeaders(direction: .request, operations: [.remove(name: "X-A")])
        case .editResponseHeaders: .editHeaders(direction: .response, operations: [.remove(name: "X-A")])
        case .editRequestCookies: .editCookies(direction: .request, operations: [.remove(name: "a")])
        case .editResponseCookies: .editCookies(direction: .response, operations: [.remove(name: "a")])
        case .rewriteRequestBody: .rewriteBody(direction: .request, BodyRewriteAction(find: "", replacement: "", operation: .clear))
        case .rewriteResponseBody: .rewriteBody(direction: .response, BodyRewriteAction(find: "", replacement: "", operation: .clear))
        case .mapRemote: .mapRemote(MapRemoteAction(targetScheme: "https", targetHost: "a.invalid", targetPort: 443, path: .preserve))
        case .requestBreakpoint: .breakpoint(direction: .request, mode: breakpointMode)
        case .responseBreakpoint: .breakpoint(direction: .response, mode: breakpointMode)
        case .delay: .delay(milliseconds: 0)
        case .rewriteStatus: .rewriteStatus(RewriteStatusAction(status: 200))
        case .returnFile: .returnFile(MapLocalAction(assetID: UUID(), headers: []))
        case .returnDirectory: .returnDirectory(MapLocalDirectoryAction(bookmark: Data([0]), displayName: ""), pathPrefix: "/")
        case .returnHandwritten: .returnHandwritten(HandwrittenResponse(text: "HTTP/1.1 200 OK\r\n\r\n"))
        case .returnPreset: .returnPreset(PresetResponse(preset: .notFound404))
        case .closeConnectionGraceful: .closeConnection(.graceful)
        case .closeConnectionReset: .closeConnection(.reset)
        case .returnConnectTunnel: .returnConnectTunnel
        case .noDecrypt: .noDecrypt
        case .hide: .hide
        case .mark: .mark(MarkAction(background: MarkAction.unchangedColor))
        case .comment: .comment(CommentAction(mode: .clear))
        case .magicString: .magicString(magicText)
        }
        return RuleAction(kind, isFinal: isFinal)
    }
    private static func verdict(_ kind: ActionKind, _ limits: RulesLimits) -> RuleValidationError? {
        do {
            try Rule(name: "", actions: [RuleAction(kind)]).validate(limits: limits)
            return nil
        } catch let error as RuleValidationError { return error }
        catch { return RuleValidationError(code: .invalidHeaderEdit, field: .name) }
    }
    static func issue(_ kind: ActionKind, _ limits: RulesLimits) -> RuleDraftIssue? { verdict(kind, limits).map { RuleDraftIssue($0) } }
    private func buildKeyed(
        field: (UUID) -> ActionField, listField: ActionField, empty: RuleDraftIssue, blank: RuleDraftIssue,
        limits: RulesLimits, single: (KeyedRow) -> ActionKind, whole: ActionKind
    ) -> Outcome {
        guard !keyedRows.isEmpty else { return Outcome(kind: whole, issues: [listField: empty]) }
        var issues: [ActionField: RuleDraftIssue] = [:]
        for row in keyedRows {
            if row.name.isEmpty, !row.method.allowsEmptyName { issues[field(row.id)] = blank }
            else if let found = Self.issue(single(row), limits) { issues[field(row.id)] = found }
        }
        if issues.isEmpty, let found = Self.issue(whole, limits) { issues[listField] = found }
        return Outcome(kind: whole, issues: issues)
    }
    private func buildBody(_ d: HTTPMessageDirection, _ limits: RulesLimits) -> Outcome {
        var o = Outcome()
        let r: BodyRewriteAction
        switch body.operation {
        case .clear: r = BodyRewriteAction(find: "", replacement: "", operation: .clear)
        case .setValue:
            r = BodyRewriteAction(find: "", replacement: body.replacement, operation: .setValue, editorLanguage: body.editorLanguage)
            o.check(.bodyReplacement, .rewriteBody(direction: d, r), limits)
        case .findReplace:
            r = BodyRewriteAction(find: body.find, replacement: body.replacement, syntax: body.syntax, caseSensitive: body.caseSensitive, scope: body.scope, editorLanguage: body.syntax == .text ? body.editorLanguage : nil)
            var f = r
            f.replacement = ""
            o.check(.bodyFind, .rewriteBody(direction: d, f), limits)
            o.check(.bodyReplacement, .rewriteBody(direction: d, BodyRewriteAction(find: "x", replacement: body.replacement)), limits)
        case .streamReplace:
            let path = body.streamJSONPath.trimmedLines
            func stream(_ f: String, _ rep: String, _ p: String) -> ActionKind {
                .rewriteBody(direction: d, BodyRewriteAction(find: f, replacement: rep, syntax: .regex, caseSensitive: body.caseSensitive, scope: body.scope, operation: .streamReplace, streamJSONPath: p))
            }
            r = BodyRewriteAction(find: body.find, replacement: body.replacement, syntax: .regex, caseSensitive: body.caseSensitive, scope: body.scope, operation: .streamReplace, editorLanguage: nil, streamJSONPath: path)
            if path.isEmpty { o.issues[.bodyStreamJSONPath] = .required } else { o.check(.bodyStreamJSONPath, stream("x", "", path), limits) }
            o.check(.bodyFind, stream(body.find, "", "text"), limits)
            o.check(.bodyReplacement, stream("x", body.replacement, "text"), limits)
        }
        o.kind = .rewriteBody(direction: d, r)
        return o
    }
    private func buildMapRemote(_ limits: RulesLimits) -> Outcome {
        var o = Outcome()
        let host = remote.targetHost.trimmed
        let port = o.number(remote.targetPort, .targetPort)
        let path: RemotePathPolicy = remote.pathChoice == .preserve ? .preserve : .replace(remote.replacementPath)
        func probe(host: String = "a.invalid", port: Int = 443, path: RemotePathPolicy = .preserve) -> ActionKind {
            .mapRemote(MapRemoteAction(targetScheme: "https", targetHost: host, targetPort: port, path: path))
        }
        o.check(.targetHost, probe(host: host), limits)
        if let port { o.check(.targetPort, probe(port: port), limits) }
        o.check(.targetPath, probe(path: path), limits)
        o.kind = .mapRemote(MapRemoteAction(targetScheme: remote.targetScheme.rawValue, targetHost: host, targetPort: port ?? 443, path: path, preserveCredentials: remote.preserveCredentials))
        return o
    }
    private static func checkHeaders(_ rows: [HeaderFieldRow], limits: RulesLimits, probe: (HeaderField) -> ActionKind, into o: inout Outcome) {
        for row in rows { o.check(.headerRow(row.id), probe(HeaderField(name: row.name, value: row.value)), limits) }
    }
    private func buildFile(_ limits: RulesLimits) -> Outcome {
        var o = Outcome()
        let (status, ph) = (o.number(file.status, .status), UUID())
        if let status { o.check(.status, .returnFile(MapLocalAction(assetID: ph, status: status, headers: [])), limits) }
        Self.checkHeaders(file.headers, limits: limits, probe: { .returnFile(MapLocalAction(assetID: ph, headers: [$0])) }, into: &o)
        guard let asset = file.asset else {
            o.issues[.file] = .assetRequired
            return o
        }
        o.kind = .returnFile(MapLocalAction(assetID: asset.id, status: status ?? 200, headers: file.headers.fields))
        return o
    }
    private func buildDirectory(_ limits: RulesLimits) -> Outcome {
        var o = Outcome()
        let bm = directory.bookmark ?? Data([0])
        func served(name: String = "", headers: [HeaderField] = []) -> MapLocalDirectoryAction { MapLocalDirectoryAction(bookmark: bm, displayName: name, headers: headers) }
        if Self.issue(.returnDirectory(served(), pathPrefix: directoryPrefix), limits) == .directoryNeedsPrefix { o.issues[.directoryPrefix] = .directoryNeedsPrefix }
        o.check(.directory, .returnDirectory(served(name: directory.displayName), pathPrefix: "/"), limits)
        Self.checkHeaders(directory.headers, limits: limits, probe: { .returnDirectory(served(headers: [$0]), pathPrefix: "/") }, into: &o)
        guard let bookmark = directory.bookmark else {
            o.issues[.directory] = .directoryRequired
            return o
        }
        o.kind = .returnDirectory(MapLocalDirectoryAction(bookmark: bookmark, displayName: directory.displayName, servesIndex: directory.servesIndex, missing: directory.missing, headers: directory.headers.fields), pathPrefix: directoryPrefix)
        return o
    }
    private func buildPreset(_ limits: RulesLimits) -> Outcome {
        var o = Outcome()
        let shape = PresetResponse(preset: preset)
        let loc = shape.requiresLocation ? presetLocation : nil
        let chal = (preset == .unauthorized401 || preset == .proxyAuthRequired407) ? presetChallenge.nilIfEmpty : nil
        let body = shape.acceptsBody ? presetBody.nilIfEmpty : nil
        let kind = ActionKind.returnPreset(PresetResponse(preset: preset, body: body, location: loc, challenge: chal))
        guard Self.issue(kind, limits) != nil else {
            o.kind = kind
            return o
        }
        let goodLoc = shape.requiresLocation ? "/x" : nil
        if let loc { o.check(.presetLocation, .returnPreset(PresetResponse(preset: preset, location: loc)), limits) }
        if let chal { o.check(.presetChallenge, .returnPreset(PresetResponse(preset: preset, location: goodLoc, challenge: chal)), limits) }
        if let body { o.check(.presetBody, .returnPreset(PresetResponse(preset: preset, body: body, location: goodLoc)), limits) }
        if o.issues.isEmpty { o.check(.presetLocation, kind, limits) }
        return o
    }
    private func buildMark(_ limits: RulesLimits) -> Outcome {
        var o = Outcome()
        let (bg, fg, text, valid) = (mark.background.trimmed, mark.foreground?.trimmed.nilIfEmpty, mark.text.nilIfEmpty, MarkPalette.presets[0].lightHex)
        o.check(.markColor, .mark(MarkAction(background: bg)), limits)
        if let fg { o.check(.markForeground, .mark(MarkAction(background: valid, foreground: fg)), limits) }
        if let text { o.check(.markText, .mark(MarkAction(background: valid, text: text)), limits) }
        if MarkAction.isNoColorChoice(bg), let fg, FlowMark.normalizedHex(fg) != nil { o.warnings = [.markTextColorNeedsBackground] }
        o.kind = .mark(MarkAction(background: FlowMark.normalizedHex(bg) ?? bg, foreground: fg.map { FlowMark.normalizedHex($0) ?? $0 }, text: text))
        return o
    }
    private func buildComment(_ limits: RulesLimits) -> Outcome {
        var o = Outcome()
        if comment.mode == .clear {
            o.kind = .comment(CommentAction(mode: .clear))
            return o
        }
        let isReplace = comment.mode == .findReplace || comment.mode == .regex
        o.check(isReplace ? .commentFind : .commentText, .comment(CommentAction(mode: comment.mode, text: comment.text)), limits)
        if isReplace { o.check(.commentReplacement, .comment(CommentAction(mode: .findReplace, text: "x", replacement: comment.replacement)), limits) }
        o.kind = .comment(CommentAction(mode: comment.mode, text: comment.text, replacement: isReplace ? comment.replacement : "", caseSensitive: comment.caseSensitive))
        return o
    }
}

extension ActionKind {
    func appendingEdits(of other: ActionKind) -> ActionKind? {
        switch (self, other) {
        case (.editHeaders(let d1, let m), .editHeaders(let d2, let t)) where d1 == d2: .editHeaders(direction: d1, operations: m + t)
        case (.editCookies(let d1, let m), .editCookies(let d2, let t)) where d1 == d2: .editCookies(direction: d1, operations: m + t)
        case (.modifyQuery(let m), .modifyQuery(let t)): .modifyQuery(QueryEditAction(operations: m.operations + t.operations))
        default: nil
        }
    }
}
