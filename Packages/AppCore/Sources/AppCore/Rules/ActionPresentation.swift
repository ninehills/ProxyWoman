import Foundation
import Localization
import RulesEngine

public enum HandwrittenCounter {
    public static func bytes(_ text: String) -> Int { text.utf8.count }
    public static func isOver(_ text: String, limit: Int) -> Bool { bytes(text) > limit }
}

extension BodyRewriteOperation { public var titleKey: String { "rules.bodyOperation.\(rawValue)" } }
extension ActionType.Side { public var titleKey: String { self == .none ? "rules.side.neither" : "rules.side.\(self)" } }

public struct ActionCatalogEntry: Equatable, Sendable {
    public var type: ActionType
    public var direction: ConditionDirection
}

public enum ActionCatalog {
    private static let rawGroups: [[ActionType]] = [
        [.mark], [.modifyURL, .modifyQuery, .rewriteStatus], [.rewriteRequestBody, .rewriteResponseBody],
        [.editRequestHeaders, .editResponseHeaders], [.editRequestCookies, .editResponseCookies],
        [.requestBreakpoint, .responseBreakpoint], [.returnFile, .returnHandwritten, .returnPreset, .returnConnectTunnel],
        [.hide, .noDecrypt], [.closeConnectionGraceful, .closeConnectionReset], [.delay], [.comment], [.magicString],
    ]
    public static let menuGroups: [[ActionCatalogEntry]] = rawGroups.map { $0.map { ActionCatalogEntry(type: $0, direction: direction(of: $0)) } }
    public static let legacyOnlyTypes: [ActionType] = [.mapRemote, .returnDirectory]
    public static func isLegacyOnly(_ type: ActionType) -> Bool { legacyOnlyTypes.contains(type) }
    public static func direction(of type: ActionType) -> ConditionDirection { type.side == .request ? .request : (type.side == .response ? .response : .both) }
}

extension ActionType {
    public var direction: ConditionDirection { ActionCatalog.direction(of: self) }
    public var isLegacyOnly: Bool { ActionCatalog.isLegacyOnly(self) }
}

public struct ActionMenuItem: Equatable, Sendable, Identifiable {
    public var type: ActionType
    public var direction: ConditionDirection
    public var reason: ActionType.Reason?
    public var id: String { type.id }
    public var isAvailable: Bool { reason == nil }
}

public struct ActionMenuSection: Equatable, Sendable, Identifiable {
    public var index: Int
    public var items: [ActionMenuItem]
    public var id: Int { index }
}

public enum ActionMenuPresentation {
    public static var defaultNewType: ActionType { .mark }
    public static func sections(availability: (ActionType) -> ActionType.Availability) -> [ActionMenuSection] {
        ActionCatalog.menuGroups.enumerated().map { index, group in
            ActionMenuSection(index: index, items: group.map { entry in
                let reason: ActionType.Reason? = if case .unavailable(let r) = availability(entry.type) { r } else { nil }
                return ActionMenuItem(type: entry.type, direction: entry.direction, reason: reason)
            })
        }
    }
}

public enum RuleBuilderPresentation {
    public struct StopProcessing: Equatable, Sendable {
        public var isOn: Bool
        public var isLocked: Bool
        public var reasonKey: String?
    }
    public static func stopProcessing(for action: ActionDraft) -> StopProcessing {
        action.isIntrinsicallyFinal ? StopProcessing(isOn: true, isLocked: true, reasonKey: "rules.builder.stop.lockedReason") : StopProcessing(isOn: action.isFinal, isLocked: false, reasonKey: nil)
    }
    public static func stopProcessingHintKey(for action: ActionDraft) -> String { stopProcessing(for: action).isLocked ? "rules.builder.stop.lockedReason" : "rules.builder.stop.help" }
    public static func matchCountLine(_ count: Int?, localizer: Localizer = L10n.localizer) -> (text: String, tone: BadgeTone)? {
        count.map { (localizer.format("rules.builder.matchCount", arguments: [$0]), $0 == 0 ? .failure : .success) }
    }
    public static func dot(for side: ActionType.Side) -> ShellStyle.Token { side == .request ? .request : (side == .response ? .response : .success) }
    public static func dot(for side: ConditionSide) -> ShellStyle.Token { side == .request ? .request : (side == .response ? .response : .success) }
    public static func canSave(hasDocument: Bool, isBusy: Bool, isImporting: Bool) -> Bool {
        RuleEditorWindowPresentation.canSave(hasDocument: hasDocument, isBusy: isBusy, isImporting: isImporting)
    }
}

public struct ActionModeItem: Equatable, Sendable {
    public var id: String
    public var title: String
    public var isLegacy: Bool
}
public enum ActionFindControl: Equatable, Sendable { case none, singleLine(suggestions: Bool), multiLine }
public enum ActionValueControl: Equatable, Sendable { case none, line(placeholder: String), bigEditor, multiLine, multiLineReplace(placeholder: String) }
public enum ActionKeyControl: Equatable, Sendable { case none, autocomplete(placeholder: String) }

public struct BodyEditorLanguage: Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public static let ids = ["plaintext", "json", "css", "xml", "html", "typescript"]
    public static func all(localizer: Localizer = L10n.localizer) -> [BodyEditorLanguage] {
        ids.map { BodyEditorLanguage(id: $0, title: localizer.string("rules.action.language.\($0)")) }
    }
    public static func entryID(forStored stored: String?) -> String {
        guard let stored, !stored.isEmpty else { return "plaintext" }
        return stored == "javascript" ? "typescript" : (ids.contains(stored) ? stored : "plaintext")
    }
}

public struct PredefinedResponseItem: Equatable, Sendable, Identifiable {
    public var preset: PresetResponse.Preset
    public var title: String
    public var isLegacy: Bool
    public var id: String { preset.rawValue }
}

public enum PredefinedResponseCatalog {
    public static let presets: [PresetResponse.Preset] = [
        .emptyHTML200, .gif200, .transparentPixel200, .noContent204,
        .found302, .seeOther303, .notModified304, .temporaryRedirect307,
        .unauthorized401, .digestAuth401, .forbidden403, .notFound404, .proxyAuthRequired407, .unreachable502,
    ]
    public static func isLegacy(_ preset: PresetResponse.Preset) -> Bool { !presets.contains(preset) }
    public static func groups(including current: PresetResponse.Preset? = nil, localizer: Localizer = L10n.localizer) -> [[PredefinedResponseItem]] {
        var groups: [[PredefinedResponseItem]] = []
        for preset in presets {
            let item = PredefinedResponseItem(preset: preset, title: localizer.string(preset.titleKey), isLegacy: false)
            if groups.last?.first?.title.first == item.title.first { groups[groups.count - 1].append(item) } else { groups.append([item]) }
        }
        if let current, isLegacy(current) {
            groups.append([PredefinedResponseItem(preset: current, title: localizer.format("rules.editor3.legacyOption", arguments: [localizer.string(current.titleKey)]), isLegacy: true)])
        }
        return groups
    }
}

public struct ActionEditorDescriptor: Equatable, Sendable {
    public var type: ActionType
    public var keyControl: ActionKeyControl
    public var showsKeyCase, keyCaseOn, showsValueCase: Bool
    public var modes: [ActionModeItem]
    public var selectedMode, selectedLanguage, legacyNoteKey: String?
    public var find: ActionFindControl
    public var value: ActionValueControl
    public var languages: [BodyEditorLanguage]
    public var maxValueCharacters: Int?
    public var presetGroups: [[PredefinedResponseItem]]
    public var showsPresetLocation, showsPresetChallenge, showsPresetBody, showsMarkText: Bool
    public var backgroundChoices, foregroundChoices: [MarkColorChoice]
    public var showsBodyScope, showsStreamJSONPath, showsIncludeLocalResponses, showsURLPreserveCredentials: Bool
    private let magicStringPath: String?
    public var offersReturnFile: Bool { magicStringPath.map { ActionDraft.isExistingRegularFile(atPath: $0) } ?? false }
    public var hint: String
    public var showsKey: Bool { keyControl != .none }
    public var showsValue: Bool { value != .none }
    public init(draft: ActionDraft, localizer: Localizer = L10n.localizer) {
        let (type, modeID) = (draft.type, draft.modeID)
        let kind = modeID.flatMap { Self.modeKind(for: type, id: $0) }
        (self.type, hint, showsKeyCase, keyCaseOn, selectedMode) = (type, localizer.string(type.hintKey), Self.hasKey(type), draft.keyCaseOn ?? false, modeID)
        modes = Self.modes(type: type, currentID: modeID, localizer: localizer)
        keyControl = showsKeyCase ? .autocomplete(placeholder: localizer.string("rules.action.key.all")) : .none
        find = Self.find(type: type, kind: kind)
        showsValueCase = find != .none
        value = Self.value(type: type, kind: kind, localizer: localizer)
        let bigEditor = value == .bigEditor
        languages = bigEditor ? BodyEditorLanguage.all(localizer: localizer) : []
        selectedLanguage = bigEditor ? BodyEditorLanguage.entryID(forStored: draft.body.editorLanguage) : nil
        maxValueCharacters = type == .rewriteStatus ? RewriteStatusAction.maxTextCharacters : nil
        presetGroups = type == .returnPreset ? PredefinedResponseCatalog.groups(including: draft.preset, localizer: localizer) : []
        showsPresetLocation = type == .returnPreset && PresetResponse(preset: draft.preset).requiresLocation
        showsPresetChallenge = type == .returnPreset && !draft.presetChallenge.isEmpty
        showsPresetBody = type == .returnPreset && !draft.presetBody.isEmpty
        backgroundChoices = type == .mark ? MarkColorCatalog.choices(including: draft.mark.backgroundChoice) : []
        foregroundChoices = type == .mark ? MarkColorCatalog.choices(including: draft.mark.foregroundChoice) : []
        showsMarkText = type == .mark && !draft.mark.text.isEmpty
        legacyNoteKey = (type == .requestBreakpoint || type == .responseBreakpoint) && draft.breakpointMode != .headers ? "rules.action.legacy.fullBody" : nil
        showsBodyScope = value != .none && (type == .rewriteRequestBody || type == .rewriteResponseBody) && draft.body.scope != .all
        showsStreamJSONPath = type == .rewriteResponseBody && kind == .streamReplace
        showsIncludeLocalResponses = type == .rewriteStatus && draft.status.includeLocalResponses
        showsURLPreserveCredentials = type == .modifyURL && draft.url.preserveCredentials
        magicStringPath = draft.isLocalFilePathText ? draft.magicStringExpandedPath : nil
    }
    private enum ModeKind { case set, findReplace, regex, streamReplace, addIfMissing, appendToValue, remove, legacy }
    public static func hasKey(_ type: ActionType) -> Bool {
        switch type {
        case .editRequestHeaders, .editResponseHeaders, .editRequestCookies, .editResponseCookies, .modifyQuery: true
        default: false
        }
    }
    private static func modeKind(for type: ActionType, id: String) -> ModeKind? {
        switch (type, id) {
        case (_, "set"), (_, "setValue"): .set
        case (_, "findReplace"): .findReplace
        case (_, "regex"): .regex
        case (_, "streamReplace"): .streamReplace
        case (_, "addIfMissing"): .addIfMissing
        case (.modifyURL, "append"), (.comment, "append"), (_, "appendToValue"): .appendToValue
        case (_, "remove"), (_, "clear"): .remove
        case (.editRequestHeaders, "append"), (.editResponseHeaders, "append"), (.modifyQuery, "add"): .legacy
        default: nil
        }
    }
    private static func modes(type: ActionType, currentID: String?, localizer: Localizer) -> [ActionModeItem] {
        func item(_ id: String, _ key: String, legacy: Bool = false) -> ActionModeItem {
            let title = localizer.string(key)
            return ActionModeItem(id: id, title: legacy ? localizer.format("rules.editor3.legacyOption", arguments: [title]) : title, isLegacy: legacy)
        }
        func keyed(prefix: String, legacy: KeyedMethod?) -> [ActionModeItem] {
            var items = KeyedMethod.standard.map { item($0.rawValue, "\(prefix).\($0.rawValue)") }
            if let legacy, currentID == legacy.rawValue { items.append(item(legacy.rawValue, "\(prefix).\(legacy.rawValue)", legacy: true)) }
            return items
        }
        return switch type {
        case .modifyQuery: keyed(prefix: "rules.queryMethod", legacy: .add)
        case .editRequestHeaders, .editResponseHeaders: keyed(prefix: "rules.headerMethod", legacy: .append)
        case .editRequestCookies, .editResponseCookies: keyed(prefix: "rules.cookieMethod", legacy: nil)
        case .comment: [CommentAction.Mode.set, .findReplace, .regex, .addIfMissing, .append, .clear].map { item($0.rawValue, $0.localizationKey) }
        case .rewriteRequestBody: [BodyMode.setValue, .findReplace, .regex, .remove].map { item($0.rawValue, $0.titleKey) }
        case .rewriteResponseBody: BodyMode.allCases.map { item($0.rawValue, $0.titleKey) }
        case .modifyURL: [URLEditAction.Mode.set, .findReplace, .regex, .append].map { item($0.rawValue, $0.titleKey) }
        default: []
        }
    }
    private static func find(type: ActionType, kind: ModeKind?) -> ActionFindControl {
        guard kind == .findReplace || kind == .regex || kind == .streamReplace else { return .none }
        return (kind == .regex || kind == .streamReplace || type == .rewriteRequestBody || type == .rewriteResponseBody) ? .multiLine : .singleLine(suggestions: true)
    }
    private static func value(type: ActionType, kind: ModeKind?, localizer: Localizer) -> ActionValueControl {
        switch type {
        case .rewriteStatus: return .line(placeholder: localizer.string("rules.action.placeholder.status"))
        case .delay: return .line(placeholder: localizer.string("rules.action.placeholder.milliseconds"))
        case .magicString: return .multiLine
        case .modifyURL, .modifyQuery, .editRequestHeaders, .editResponseHeaders, .editRequestCookies, .editResponseCookies, .comment, .rewriteRequestBody, .rewriteResponseBody: break
        default: return .none
        }
        guard let kind, kind != .remove else { return .none }
        if (type == .rewriteRequestBody || type == .rewriteResponseBody), kind == .set || kind == .findReplace { return .bigEditor }
        return switch kind {
        case .streamReplace: .multiLineReplace(placeholder: localizer.string("rules.action.placeholder.replaceWith"))
        case .findReplace, .regex: .line(placeholder: localizer.string("rules.action.placeholder.replaceWith"))
        case .appendToValue: .line(placeholder: localizer.string("rules.action.placeholder.append"))
        default: .line(placeholder: localizer.string("rules.action.placeholder.set"))
        }
    }
}

extension ActionDraft {
    public var modeID: String? {
        switch type {
        case .modifyURL: url.mode.rawValue
        case .modifyQuery, .editRequestHeaders, .editResponseHeaders, .editRequestCookies, .editResponseCookies: (activeRow ?? KeyedRow()).method.rawValue
        case .rewriteRequestBody, .rewriteResponseBody: body.mode.rawValue
        case .comment: comment.mode.rawValue
        default: nil
        }
    }
    public mutating func setMode(_ id: String) {
        switch type {
        case .modifyURL: if let mode = URLEditAction.Mode(rawValue: id) { url.mode = mode }
        case .modifyQuery: if let m = KeyedMethod(rawValue: id), m != .append { mutateFirstRow { $0.method = m } }
        case .editRequestHeaders, .editResponseHeaders: if let m = KeyedMethod(rawValue: id), m != .add { mutateFirstRow { $0.method = m } }
        case .editRequestCookies, .editResponseCookies: if let m = KeyedMethod(rawValue: id), !m.isLegacy { mutateFirstRow { $0.method = m } }
        case .rewriteRequestBody: if let mode = BodyMode(rawValue: id), mode != .streamReplace { body.mode = mode }
        case .rewriteResponseBody: if let mode = BodyMode(rawValue: id) { body.mode = mode }
        case .comment: if let mode = CommentAction.Mode(rawValue: id) { comment.mode = mode }
        default: break
        }
    }
    public var isIntrinsicallyFinal: Bool {
        guard type == .magicString else { return type.isIntrinsicallyFinal }
        if MagicStringAction.isExit(magicText) { return true }
        return if case .success(let kind) = MagicStringAction.resolve(magicText) { kind.isIntrinsicallyFinal } else { false }
    }
    public mutating func setEditorLanguage(_ id: String) { body.editorLanguage = id == "plaintext" ? nil : id }
    var isLocalFilePathText: Bool {
        if type == .magicString, case .failure(.localFilePath) = MagicStringAction.resolve(magicText.trimmedLines) { true } else { false }
    }
    public func magicStringFileURL(fileManager: FileManager = .default) -> URL? {
        guard isLocalFilePathText, let path = magicStringExpandedPath, Self.isExistingRegularFile(atPath: path, fileManager: fileManager) else { return nil }
        return URL(fileURLWithPath: path)
    }
    var magicStringExpandedPath: String? { type == .magicString ? (magicText.trimmedLines as NSString).expandingTildeInPath : nil }
    static func isExistingRegularFile(atPath path: String, fileManager: FileManager = .default) -> Bool {
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }
}
