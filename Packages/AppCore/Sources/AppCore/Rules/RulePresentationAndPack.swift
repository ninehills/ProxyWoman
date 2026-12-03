import FlowStore
import Foundation
import Localization
import Observation
import RulesEngine

public struct RuleResultLine: Equatable, Sendable {
    public enum Tone: Sendable { case applied, attention }
    public var text: String
    public var tone: Tone
}

public typealias OutcomeCardIndex = (UUID, Int, RuleOutcomeCode) -> Int?

public enum RulePresentation {
    private static let summaryTextLimit = 40
    private static let outcomeCodes: Set<RuleOutcomeCode> = [
        .patternTimedOut, .patternDisabled, .bodyNoMatch, .bodySkippedTooLarge, .bodySkippedNotText,
        .bodySkippedUndecodable, .bodySkippedBreakpoint, .bodySkippedLocalRoute, .bodySkippedNoBody,
        .bodySkippedUnavailable, .bodySkippedBusy, .bodySkippedAborted, .unknownSize, .appUnknown,
        .bodyTooLarge, .bodySkippedOnDisk, .bodySkippedStreaming, .statusSkippedLocal, .finalStop,
        .skippedAfterFinal, .occurrenceSkipped, .skippedByTool, .delayCapped, .editNoMatch,
        .notApplicableOffline, .requestActionVisibleOnly, .requestActionSkippedAtResponse, .responseAlreadyLocal,
    ]
    private static let resultOnlyCodes: Set<RuleOutcomeCode> = [.rejected, .unsupportedUpgradeAction]
    private static let actionOutcomes: Set<RuleOutcomeCode> = [
        .finalStop, .skippedAfterFinal, .requestActionVisibleOnly, .requestActionSkippedAtResponse, .responseAlreadyLocal,
    ]
    static func matcherURL(_ matcher: RuleMatcher) -> String {
        let path = switch matcher.path {
        case .any: "/*"
        case .exact(let v), .wildcard(let v), .regex(let v): v
        case .prefix(let v): v + "*"
        }
        return (matcher.method.map { $0 + " " } ?? "") + (matcher.scheme ?? "*") + "://" + (matcher.hostPattern ?? "*") + (matcher.port.map { ":\($0)" } ?? "") + path
    }
    static func resolvedRuleName(_ id: UUID, ruleName: (UUID) -> String?, localizer: Localizer) -> String {
        ruleName(id).map { displayName($0, localizer: localizer) } ?? localizer.string("ruleOutcome.unknownRule")
    }
    public static func matchSummary(_ matcher: RuleMatcher, localizer: Localizer = L10n.localizer) -> String {
        if matcher == RuleMatcher() { return localizer.string("rules.summary.anyRequest") }
        let base = matcherURL(matcher)
        let summary = matcher.statusRange.map { localizer.format("rules.summary.withStatus", arguments: [base, $0.lowerBound, $0.upperBound]) } ?? base
        guard let label = syntaxLabel(matcher, localizer: localizer) else { return summary }
        return localizer.format("rules.summary.withSyntax", arguments: [summary, label])
    }
    public static func matchSummary(of rule: Rule, localizer: Localizer = L10n.localizer) -> String {
        let fields: (matcher: RuleMatcher, mode: ConditionGroup.Mode)
        switch rule.oldEditorForm {
        case .legacy(let simple): fields = (simple.matcher, simple.mode)
        case .annotation(let annotation): fields = (annotation.matcher, annotation.mode)
        case nil:
            let usesNew = rule.conditions.rows.contains { if case .current = $0.evaluationPath { true } else { false } }
            return usesNew ? ConditionPresentation.summary(rule.conditions, localizer: localizer) : localizer.format("rules.summary.conditionsCount", arguments: [rule.conditions.rows.count])
        }
        let summary = matchSummary(fields.matcher, localizer: localizer)
        guard fields.matcher != RuleMatcher() else { return summary }
        return switch fields.mode {
        case .all: summary
        case .any: localizer.format("rules.summary.modeAny", arguments: [summary])
        case .none: localizer.format("rules.summary.modeNone", arguments: [summary])
        }
    }
    public static func kindTitle(of rule: Rule, localizer: Localizer = L10n.localizer) -> String {
        localizer.string(RuleKind(rule)?.localizationKey ?? "rules.kind.multiple")
    }
    public static func summary(of rule: Rule, localizer: Localizer = L10n.localizer) -> String {
        let match = matchSummary(of: rule, localizer: localizer)
        return switch rule.simple?.action {
        case .mapLocalDirectory(let dir): localizer.format("rules.summary.directory", arguments: [match, dir.displayName])
        case .rewriteBody(let d, let r): localizer.format("rules.summary.rewriteBody.\(d.rawValue)", arguments: [match, shortened(r.find), shortened(r.replacement)])
        case .rewriteStatus(let r): localizer.format("rules.summary.rewriteStatus", arguments: [match, r.status])
        default: match
        }
    }
    public static func actionSummary(of rule: Rule, assetName: (UUID) -> String?, localizer: Localizer = L10n.localizer) -> String {
        if rule.actions.count == 1, let only = rule.actions.first, let text = r4ActionSummary(only.kind, localizer: localizer) { return text }
        if let annotation = rule.simpleAnnotation { return annotationSummary(annotation.kind, localizer: localizer) }
        guard let action = rule.simple?.action else { return localizer.format("rules.summary.multiAction", arguments: [rule.actions.count]) }
        return switch action {
        case .mapLocal(let a): localizer.format("rules.actionSummary.mapLocal", arguments: [assetName(a.assetID) ?? localizer.string("rules.actionSummary.assetUnknown"), a.status])
        case .mapLocalDirectory(let a): localizer.format("rules.actionSummary.mapLocalDirectory", arguments: [a.displayName])
        case .mapRemote(let a):
            localizer.format("rules.actionSummary.mapRemote", arguments: ["\(a.targetScheme)://\(a.targetHost):\(a.targetPort)" + ({ if case .replace(let p) = a.path { p } else { "" } }())])
        case .editHeaders(let d, let ops): localizer.format("rules.actionSummary.editHeaders.\(d.rawValue)", arguments: [ops.count])
        case .breakpoint(let d, let mode): localizer.string("rules.actionSummary.\(mode == .fullBody ? "breakpointFullBody" : "breakpoint").\(d.rawValue)")
        case .rewriteBody(let d, let r): localizer.format("rules.actionSummary.rewriteBody.\(d.rawValue)", arguments: [shortened(r.find), shortened(r.replacement)])
        case .rewriteStatus(let r): localizer.format("rules.actionSummary.rewriteStatus", arguments: [r.status])
        }
    }
    public static func actionSummary(of kind: ActionKind, localizer: Localizer = L10n.localizer) -> String? {
        r4ActionSummary(kind, localizer: localizer)
    }
    private static func r4ActionSummary(_ kind: ActionKind, localizer: Localizer) -> String? {
        switch kind {
        case .modifyURL(let edit):
            switch edit.mode {
            case .set: localizer.format("rules.actionSummary.modifyURL.set", arguments: [shortened(edit.replacement)])
            case .findReplace: localizer.format("rules.actionSummary.modifyURL.findReplace", arguments: [shortened(edit.find), shortened(edit.replacement)])
            case .regex: localizer.format("rules.actionSummary.modifyURL.regex", arguments: [shortened(edit.find)])
            case .append: localizer.format("rules.actionSummary.modifyURL.append", arguments: [shortened(edit.replacement)])
            }
        case .modifyQuery(let edit): localizer.format("rules.actionSummary.modifyQuery", arguments: [edit.operations.count])
        case .editCookies(let d, let ops): localizer.format("rules.actionSummary.editCookies.\(d.rawValue)", arguments: [ops.count])
        case .delay(let ms): localizer.format("rules.actionSummary.delay", arguments: [ms])
        case .returnHandwritten(let r): localizer.format("rules.actionSummary.returnHandwritten", arguments: [handwrittenStatus(r.text)])
        case .returnPreset(let r): localizer.format("rules.actionSummary.returnPreset", arguments: [localizer.string(r.preset.titleKey)])
        case .closeConnection(let m): localizer.string(m == .graceful ? "rules.actionSummary.closeConnection.graceful" : "rules.actionSummary.closeConnection.reset")
        case .returnConnectTunnel: localizer.string("rules.actionSummary.returnConnectTunnel")
        case .magicString(let text): localizer.format("rules.actionSummary.magicString", arguments: [shortened(text)])
        case .noDecrypt: localizer.string("rules.actionSummary.noDecrypt")
        case .editHeaders(let d, let ops):
            ops.contains {
                switch $0 {
                case .set, .append, .remove: false
                case .addIfMissing, .appendToValue, .findReplace, .regex: true
                }
            } ? localizer.format("rules.actionSummary.editHeaders.\(d.rawValue)", arguments: [ops.count]) : nil
        case .rewriteBody(_, let r):
            switch r.operation {
            case .findReplace: nil
            case .setValue: localizer.format("rules.actionSummary.rewriteBody.setValue", arguments: [shortened(r.replacement)])
            case .clear: localizer.string("rules.actionSummary.rewriteBody.clear")
            case .streamReplace: localizer.format("rules.actionSummary.rewriteBody.streamReplace", arguments: [shortened(r.streamJSONPath ?? ""), shortened(r.find), shortened(r.replacement)])
            }
        default: nil
        }
    }
    private static func handwrittenStatus(_ text: String) -> Int {
        let fields = text.prefix { $0 != "\r" && $0 != "\n" }.split(separator: " ", omittingEmptySubsequences: true)
        return fields.count >= 2 ? Int(fields[1]) ?? 0 : 0
    }
    private static func annotationSummary(_ kind: ActionKind, localizer: Localizer) -> String {
        switch kind {
        case .mark(let mark):
            let color = FlowAnnotationPresentation.colourName(forHex: mark.background, localizer: localizer)
            return mark.text.map { localizer.format("rules.actionSummary.markText", arguments: [color, shortened($0)]) }
                ?? localizer.format("rules.actionSummary.mark", arguments: [color])
        case .comment(let comment):
            return switch comment.mode {
            case .set, .addIfMissing: localizer.format("rules.actionSummary.comment.set", arguments: [shortened(comment.text)])
            case .append: localizer.format("rules.actionSummary.comment.append", arguments: [shortened(comment.text)])
            case .findReplace, .regex: localizer.format("rules.actionSummary.comment.findReplace", arguments: [shortened(comment.text), shortened(comment.replacement)])
            case .clear: localizer.string("rules.actionSummary.comment.clear")
            }
        default: return localizer.string("rules.actionSummary.hide")
        }
    }
    public static func searchFields(of rule: Rule, assetName: (UUID) -> String?, localizer: Localizer = L10n.localizer) -> [String] {
        [displayName(rule.name, localizer: localizer), kindTitle(of: rule, localizer: localizer), matchSummary(of: rule, localizer: localizer), actionSummary(of: rule, assetName: assetName, localizer: localizer)]
    }
    private static func shortened(_ text: String) -> String { text.count > summaryTextLimit ? String(text.prefix(summaryTextLimit)) + "…" : text }
    private static func syntaxLabel(_ matcher: RuleMatcher, localizer: Localizer) -> String? {
        switch (matcher.hostSyntax, matcher.path) {
        case (.wildcard, _), (.literal, .wildcard): localizer.string("rules.summary.syntaxWildcard")
        case (.regex, _), (.literal, .regex): localizer.string("rules.summary.syntaxRegex")
        default: nil
        }
    }
    public static func displayName(_ name: String, localizer: Localizer = L10n.localizer) -> String {
        name.trimmed.isEmpty ? localizer.string("rules.list.unnamed") : name
    }
    public static func patternProblemLines(_ matches: RuleMatchSummary?, ruleName: (UUID) -> String?, localizer: Localizer = L10n.localizer) -> [String] {
        outcomeLines(matches, ruleName: ruleName, localizer: localizer, codes: [.patternTimedOut, .patternDisabled])
    }
    public static func outcomeLines(_ matches: RuleMatchSummary?, ruleName: (UUID) -> String?, localizer: Localizer = L10n.localizer, cardIndex: OutcomeCardIndex? = nil) -> [String] {
        outcomeLines(matches, ruleName: ruleName, localizer: localizer, codes: outcomeCodes, cardIndex: cardIndex)
    }
    private static func formatOutcome(_ outcome: RuleOutcome, name: String, localizer: Localizer, cardIndex: OutcomeCardIndex?) -> String {
        let key = "ruleOutcome.\(outcome.code.rawValue)"
        if actionOutcomes.contains(outcome.code) {
            let idx = outcome.actionIndex ?? 0
            return localizer.format(key, arguments: [name, (cardIndex?(outcome.ruleID, idx, outcome.code) ?? idx) + 1])
        }
        return localizer.format(key, arguments: [name])
    }
    public static func resultLines(
        _ matches: RuleMatchSummary?, ruleName: (UUID) -> String?, localizer: Localizer = L10n.localizer, cardIndex: OutcomeCardIndex? = nil
    ) -> [RuleResultLine] {
        var seen: Set<RuleOutcome> = []
        return (matches?.outcomes ?? []).compactMap { outcome in
            guard seen.insert(outcome).inserted else { return nil }
            let name = resolvedRuleName(outcome.ruleID, ruleName: ruleName, localizer: localizer)
            if outcome.code == .applied {
                let line = outcome.actionIndex.map { localizer.format("ruleOutcome.appliedAction", arguments: [name, (cardIndex?(outcome.ruleID, $0, outcome.code) ?? $0) + 1]) }
                    ?? localizer.format("ruleOutcome.applied", arguments: [name])
                return RuleResultLine(text: line, tone: .applied)
            }
            guard outcomeCodes.contains(outcome.code) || resultOnlyCodes.contains(outcome.code) else { return nil }
            return RuleResultLine(text: formatOutcome(outcome, name: name, localizer: localizer, cardIndex: cardIndex), tone: .attention)
        }
    }
    private static func outcomeLines(
        _ matches: RuleMatchSummary?, ruleName: (UUID) -> String?, localizer: Localizer, codes: Set<RuleOutcomeCode>, cardIndex: OutcomeCardIndex? = nil
    ) -> [String] {
        var seen: Set<RuleOutcome> = []
        return (matches?.outcomes ?? []).compactMap { outcome in
            guard seen.insert(outcome).inserted, codes.contains(outcome.code) else { return nil }
            return formatOutcome(outcome, name: resolvedRuleName(outcome.ruleID, ruleName: ruleName, localizer: localizer), localizer: localizer, cardIndex: cardIndex)
        }
    }
}

public enum RuleEditorWindowPresentation {
    public struct ClosePrompt: Equatable, Sendable {
        public var message, detail: String
        public var canSave: Bool
        public var saveTitle, discardTitle, cancelTitle: String
    }
    static let closePromptNameLimit = 24
    public static func windowTitle(isNew: Bool, localizer: Localizer = L10n.localizer) -> String { localizer.string(isNew ? "rules.editor2.title.new" : "rules.editor2.title.edit") }
    public static func autoName(localizer: Localizer = L10n.localizer) -> String { localizer.string("rules.builder.autoName") }
    public static func headerModeTitle(_ mode: ConditionGroup.Mode, localizer: Localizer = L10n.localizer) -> String { localizer.string("rules.builder.header.mode.\(mode.rawValue)") }
    public static func closePrompt(_ decision: RuleEditorSession.CloseDecision, localizer: Localizer = L10n.localizer) -> ClosePrompt? {
        let (message, canSave): (String, Bool)
        switch decision {
        case .closeNow: return nil
        case .askSave(let name):
            let shown = name.count <= closePromptNameLimit ? name : String(name.prefix(closePromptNameLimit)) + "…"
            (message, canSave) = (localizer.format("rules.editor2.close.saveMessage", arguments: [shown]), true)
        case .askDiscardOnly: (message, canSave) = (localizer.string("rules.editor2.close.invalidMessage"), false)
        }
        return ClosePrompt(
            message: message, detail: localizer.string("rules.editor2.close.detail"), canSave: canSave,
            saveTitle: localizer.string("rules.editor2.pending.save"), discardTitle: localizer.string("rules.editor2.close.dontSave"),
            cancelTitle: localizer.string("rules.editor2.pending.cancel"))
    }
    public static func canSave(hasDocument: Bool, isBusy: Bool, isImporting: Bool) -> Bool { hasDocument && !isBusy && !isImporting }
    public static func failureMessage(_ result: RuleEditorSession.SaveResult, localizer: Localizer = L10n.localizer) -> String? {
        switch result {
        case .saved, .needsConfirmation: nil
        case .busy: localizer.string("rules.editor2.busy")
        case .invalid: localizer.string("rules.editor2.fixIssues")
        case .failed(.conflict): localizer.string("rules.editor2.conflictInRulesWindow")
        case .failed(let error): error.message(localizer: localizer)
        }
    }
}

public struct ConditionChoice: Equatable, Sendable {
    public var value: String
    public var title: String
    public var isLegacy = false
}

public enum ConditionRowPresentation {
    public static func hint(field: ConditionField, name: String?, op: ConditionOperator, localizer: Localizer = L10n.localizer) -> String? {
        switch (op == .inRange, field.valueKind(name: name) == .date) {
        case (true, true): localizer.string("rules.editor2.hint.dateRange")
        case (true, false): localizer.string("rules.editor2.hint.range")
        case (false, true): localizer.string("rules.editor2.hint.date")
        case (false, false): nil
        }
    }
    public static func nameTitle(field: ConditionField, name: String, localizer: Localizer = L10n.localizer) -> String {
        if field == .certificate { return CertificateFieldPresentation.title(key: name, localizer: localizer) }
        return field == .clientApp && ["name", "path", "pid"].contains(name) ? localizer.string("rules.condition.clientApp.\(name)") : name
    }
    public static func isReadOnly(_ row: ConditionRowDraft) -> Bool { row.isLegacyShape }
}

public struct UpgradeNoticeItem: Equatable, Sendable, Identifiable {
    public var id: String
    public var changeClass: MigrationChangeClass
    public var higherID, lowerID: UUID
    public var higherName, lowerName: String
}

public struct UpgradeNoticeSection: Equatable, Sendable {
    public var changeClass: MigrationChangeClass
    public var titleKey, bodyKey: String
    public var items: [UpgradeNoticeItem]
}

public struct UpgradeNoticePresentation: Equatable, Sendable {
    public var sections: [UpgradeNoticeSection]
    public var omittedPairCount = 0
    public var showsAdvice: Bool { !sections.isEmpty }
    public static func make(notice: MigrationNotice?, ruleName: (UUID) -> String?, localizer: Localizer = L10n.localizer) -> UpgradeNoticePresentation? {
        guard let notice, notice.listsAffectedRules else { return nil }
        var names: [UUID: String] = [:]
        func name(_ id: UUID) -> String {
            if let known = names[id] { return known }
            let resolved = RulePresentation.resolvedRuleName(id, ruleName: ruleName, localizer: localizer)
            names[id] = resolved
            return resolved
        }
        var byClass: [MigrationChangeClass: [UpgradeNoticeItem]] = [:]
        var seen = Set<MigrationPair>()
        for pair in notice.report.pairs where seen.insert(pair).inserted {
            byClass[pair.changeClass, default: []].append(UpgradeNoticeItem(
                id: "\(pair.changeClass.rawValue):\(pair.higherRuleID.uuidString):\(pair.lowerRuleID.uuidString)",
                changeClass: pair.changeClass, higherID: pair.higherRuleID, lowerID: pair.lowerRuleID,
                higherName: name(pair.higherRuleID), lowerName: name(pair.lowerRuleID)))
        }
        let sections = byClass.keys.sorted { $0.rawValue < $1.rawValue }.map { c in
            let n = c == .finalAction ? "class1" : (c == .laterSeesEarlier ? "class2" : "class3")
            return UpgradeNoticeSection(changeClass: c, titleKey: "rules.upgrade.\(n).title", bodyKey: "rules.upgrade.\(n).body", items: byClass[c] ?? [])
        }
        return UpgradeNoticePresentation(sections: sections, omittedPairCount: max(0, notice.omittedPairCount))
    }
    public func pairText(_ item: UpgradeNoticeItem, localizer: Localizer = L10n.localizer) -> String { localizer.format("rules.upgrade.pair", arguments: [item.higherName, item.lowerName]) }
    public func introText(localizer: Localizer = L10n.localizer) -> String {
        sections.isEmpty ? localizer.format("rules.upgrade.introUnlisted", arguments: [omittedPairCount]) : localizer.string("rules.upgrade.intro")
    }
    public func omittedText(localizer: Localizer = L10n.localizer) -> String? {
        omittedPairCount > 0 && !sections.isEmpty ? localizer.format("rules.upgrade.omitted", arguments: [omittedPairCount]) : nil
    }
}

extension MigrationNotice { var listsAffectedRules: Bool { !report.isEmpty || omittedPairCount > 0 } }

public struct DefaultTemplatePresentation: Sendable {
    private let groupNames: [DefaultTemplateGroupKey: String]
    private let ruleNames: [DefaultTemplateRuleKey: String]
    public let legacy: LegacyTemplateTexts
    public init(localizer: Localizer = L10n.localizer) {
        groupNames = Dictionary(uniqueKeysWithValues: DefaultTemplateGroupKey.allCases.map { ($0, localizer.string("rules.defaultTemplate.group.\($0)")) })
        ruleNames = Dictionary(uniqueKeysWithValues: DefaultTemplateRuleKey.allCases.map { ($0, localizer.string("rules.defaultTemplate.rule.\($0)")) })
        legacy = LegacyTemplateTexts(groupName: localizer.string("rules.template.group"), name: { localizer.string("rules.template.\($0.rawValue).name") }, note: { localizer.string("rules.template.\($0.rawValue).note") })
    }
    public func groupName(_ key: DefaultTemplateGroupKey) -> String { groupNames[key] ?? "" }
    public func ruleName(_ key: DefaultTemplateRuleKey) -> String { ruleNames[key] ?? "" }
    public func templateSet() -> DefaultTemplateSet { DefaultTemplateCatalog.build(groupName: groupName, ruleName: ruleName) }
}

public struct RulePackClient: Sendable {
    public var read: @Sendable (URL) async throws -> RulePackPreview
    public var export: @Sendable (Set<UUID>?, [RuleGroup], [Rule]) async throws -> RulePackExport
    public var write: @Sendable (Data, URL) async throws -> Void
    public static func live(assets: ManagedAssetStore, limits: RulesLimits, appVersion: String) -> Self {
        Self(
            read: { url in
                try await runDetached {
                    do { return try RulePackReader.inspect(fileAt: url, limits: limits) }
                    catch let error as RulePackError { throw error }
                    catch { throw RulePackError.readFailed }
                }
            },
            export: { try await RulePackExporter.export(groups: $1, rules: $2, selection: $0, assets: assets, limits: limits, appVersion: appVersion, now: Date()) },
            write: { data, url in try await runDetached { try data.write(to: url, options: .atomic) } })
    }
}

public enum RulePackPresentation {
    public struct Preview: Equatable, Sendable {
        public var fileName, groupName: String
        public var lines, warnings: [String]
        public var note: String
    }
    public static func preview(plan: RulePackImportPlan, fileName: String, localizer: Localizer = L10n.localizer) -> Preview {
        build(wrapperName: plan.wrapper.name, rules: plan.importedRuleCount, groups: plan.importedGroupCount, fileBytes: plan.assets.map(\.size), lifted: plan.liftedGroupCount, breakpoints: plan.breakpointRuleCount, ignored: plan.ignoredAssetCount, fileName: fileName, localizer: localizer)
    }
    static func build(wrapperName: String, rules: Int, groups: Int, fileBytes: [Int64], lifted: Int, breakpoints: Int, ignored: Int, fileName: String, localizer: Localizer) -> Preview {
        var lines = [localizer.format("rules.import.summary.rules", arguments: [rules]), localizer.format("rules.import.summary.groups", arguments: [groups])]
        if !fileBytes.isEmpty { lines.append(localizer.format("rules.import.summary.files", arguments: [fileBytes.count, byteCount(fileBytes.reduce(0, +))])) }
        let warnings = [(lifted, "rules.import.warning.lifted"), (breakpoints, "rules.import.warning.breakpointsDisabled"), (ignored, "rules.import.warning.ignoredFiles")]
            .compactMap { $0.0 > 0 ? localizer.format($0.1, arguments: [$0.0]) : nil }
        return Preview(fileName: fileName, groupName: wrapperName, lines: lines, warnings: warnings, note: localizer.format("rules.import.note.newGroup", arguments: [wrapperName]))
    }
    public static func message(_ error: RulePackError, localizer: Localizer = L10n.localizer) -> String {
        switch error {
        case .newerVersion(let schema): localizer.format("rules.pack.error.newerVersion", arguments: [schema])
        case .tooLarge(let limit): localizer.format("rules.pack.error.tooLarge", arguments: [byteCount(Int64(limit))])
        case .assetTooLarge(let limit): localizer.format("rules.pack.error.assetTooLarge", arguments: [byteCount(Int64(limit))])
        case .invalidRule(let index): localizer.format("rules.pack.error.invalidRule", arguments: [index + 1])
        case .tooManyRules(let have, let limit): localizer.format("rules.pack.error.tooManyRules", arguments: [have, limit])
        case .farxUnsupported: localizer.string("rules.import.error.farxUnsupported")
        default: localizer.string("rules.pack.error.\(error)")
        }
    }
    public static func finished(rules: Int, groups: Int, localizer: Localizer = L10n.localizer) -> String { localizer.format("rules.import.done", arguments: [rules, groups]) }
    public static func exported(rules: Int, groups: Int, localizer: Localizer = L10n.localizer) -> String { localizer.format("rules.export.done", arguments: [rules, groups]) }
    public static func skippedTitle(count: Int, localizer: Localizer = L10n.localizer) -> String { localizer.format("rules.export.skipped.title", arguments: [count]) }
    public static func skippedLines(_ skipped: [SkippedRule], localizer: Localizer = L10n.localizer) -> [String] {
        skipped.map { rule in
            let key = switch rule.reason {
            case .directoryMapping: "rules.export.skipped.directory"
            case .assetUnavailable: "rules.export.skipped.assetUnavailable"
            case .assetTooLarge: "rules.export.skipped.assetTooLarge"
            case .noteTooLong: "rules.export.skipped.noteTooLong"
            }
            return localizer.format(key, arguments: [truncated(rule.name, bytes: 80)])
        }
    }
    private static func truncated(_ text: String, bytes limit: Int) -> String {
        var (kept, bytes) = ("", 0)
        for ch in text {
            let size = String(ch).utf8.count
            if bytes + size > limit { break }
            kept.append(ch)
            bytes += size
        }
        return kept
    }
    public static func groupName(forFile fileName: String, localizer: Localizer = L10n.localizer) -> String {
        let base = (fileName as NSString).deletingPathExtension
        return localizer.format("rules.import.groupName", arguments: [truncated(base.isEmpty ? fileName : base, bytes: 80)])
    }
    public static func byteCount(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}

@MainActor @Observable public final class RulePackImporter {
    public enum Phase: Equatable, Sendable {
        case idle, reading(fileName: String), preview(RulePackPresentation.Preview)
        case importing(done: Int, total: Int), finished(rules: Int, groups: Int, wrapperID: UUID), failed(RulePackError)
    }
    public private(set) var phase: Phase = .idle
    @ObservationIgnored private let model: RulesEditorModel
    @ObservationIgnored private let client: RulePackClient
    @ObservationIgnored private let localizer: Localizer
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var fileName = ""
    @ObservationIgnored private var loaded: RulePackPreview?
    @ObservationIgnored private var readTask: Task<RulePackPreview, any Error>?
    @ObservationIgnored private var copyTask: Task<ManagedAsset, any Error>?
    @ObservationIgnored private var isCommitting = false
    public init(model: RulesEditorModel, client: RulePackClient, localizer: Localizer = L10n.localizer) {
        (self.model, self.client, self.localizer) = (model, client, localizer)
    }
    public func begin(file: URL) async {
        guard phase == .idle, model.canMutate else { return }
        fileName = file.lastPathComponent
        if file.pathExtension.lowercased() == "farx" {
            phase = .failed(.farxUnsupported)
            return
        }
        generation += 1
        let (mine, access, packClient) = (generation, model.fileAccess, client)
        phase = .reading(fileName: fileName)
        let task = Task.detached(priority: .userInitiated) { try await access.withAccess(to: file) { try await packClient.read(file) } }
        readTask = task
        do {
            let preview = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            guard mine == generation else { return }
            let plan = try await makePlan(preview)
            guard mine == generation else { return }
            (loaded, phase) = (preview, .preview(RulePackPresentation.preview(plan: plan, fileName: fileName, localizer: localizer)))
        } catch {
            if mine == generation { phase = .failed(packError(error)) }
        }
        readTask = nil
    }
    public func confirm() async {
        guard case .preview = phase, let preview = loaded, model.canMutate else { return }
        generation += 1
        let mine = generation
        model.isBusy = true
        defer { model.endBusy() }
        var imported: [UUID: UUID] = [:]
        func discardAll() async {
            let ids = Set(imported.values)
            if !ids.isEmpty { await model.discardManagedAssets(ids) }
        }
        let plan: RulePackImportPlan
        do { plan = try await makePlan(preview) } catch {
            if mine == generation { phase = .failed(packError(error)) }
            return
        }
        guard mine == generation else { return }
        phase = .importing(done: 0, total: plan.assets.count)
        do {
            for (index, planned) in plan.assets.enumerated() {
                guard mine == generation else { throw CancellationError() }
                imported[planned.newID] = try await copy(planned, from: preview).id
                guard mine == generation else { throw CancellationError() }
                phase = .importing(done: index + 1, total: plan.assets.count)
            }
        } catch {
            await discardAll()
            if mine == generation { phase = .failed(packError(error)) }
            return
        }
        var final = plan
        final.rules = plan.rules.map { rule in
            var rule = rule
            rule.actions = rule.actions.map { action in
                var action = action
                if case .returnFile(var local) = action.kind, let id = imported[local.assetID] {
                    local.assetID = id
                    action.kind = .returnFile(local)
                }
                return action
            }
            return rule
        }
        guard mine == generation else {
            await discardAll()
            return
        }
        isCommitting = true
        let saved = await model.commitImport(final)
        isCommitting = false
        if saved {
            (loaded, phase) = (nil, .finished(rules: plan.importedRuleCount, groups: plan.importedGroupCount, wrapperID: plan.wrapper.id))
        } else {
            await discardAll()
            phase = .failed(.saveFailed)
        }
    }
    public func cancel() {
        guard !isCommitting else { return }
        generation += 1
        readTask?.cancel()
        copyTask?.cancel()
        (loaded, phase) = (nil, .idle)
    }
    public func dismiss() {
        if case .finished = phase { (loaded, phase) = (nil, .idle) }
        else if case .failed = phase { (loaded, phase) = (nil, .idle) }
    }
    private func makePlan(_ preview: RulePackPreview) async throws -> RulePackImportPlan {
        let existing = RuleSnapshot(revision: model.revision, groups: model.groups, rules: model.rules)
        let (wrapperName, limits, live) = (RulePackPresentation.groupName(forFile: fileName, localizer: localizer), model.limits, model.liveBreakpoints)
        return try await runDetached { try RulePackTransform.plan(preview, into: existing, wrapperName: wrapperName, limits: limits, breakpointsLive: live) }
    }
    private func copy(_ planned: RulePackImportPlan.PlannedAsset, from preview: RulePackPreview) async throws -> ManagedAsset {
        guard let entry = preview.assets.first(where: { $0.id == planned.oldID }) else { throw RulePackError.missingAsset }
        let name = planned.displayName.isEmpty ? localizer.string("rules.import.defaultAssetName") : planned.displayName
        let (size, repository) = (planned.size, model.client)
        let task = Task.detached(priority: .userInitiated) { () -> ManagedAsset in
            let data = try preview.assetData(entry)
            guard Int64(data.count) == size else { throw RulePackError.assetMismatch }
            return try await repository.importStream(size, name) { offset, maxBytes in
                try Task.checkCancellation()
                let start = data.startIndex + Int(offset)
                return data.subdata(in: start..<min(data.endIndex, start + maxBytes))
            }
        }
        copyTask = task
        defer { copyTask = nil }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
    private func packError(_ error: any Error) -> RulePackError {
        switch error {
        case let error as RulePackError: error
        case is CancellationError: .cancelled
        case let error as ZipError: RulePackError(error, limits: model.limits)
        case is OwnedFileError: .saveFailed
        default: .readFailed
        }
    }
}
