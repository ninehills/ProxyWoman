import FlowStore
import Foundation
import Localization
import MCPKit
import MCPWire
import Observation
import RulesEngine

@MainActor @Observable public final class MCPActivityModel {
    public private(set) var entries: [MCPAuditEntry]
    @ObservationIgnored private let log: MCPAuditLog
    public init(log: MCPAuditLog) { (self.log, entries) = (log, log.snapshot()) }
    public func start() async {
        let changes = log.changes()
        entries = log.snapshot()
        for await _ in changes { entries = log.snapshot() }
    }
    public func clear() {
        log.clear()
        entries = log.snapshot()
    }
}

public enum MCPConfigSnippets {
    public enum Client: String, CaseIterable, Sendable { case claudeDesktop, claudeCode, cursor }
    static let serverName = "proxywoman"
    public static func snippet(for client: Client, helperPath: String, handshakePath: String?) -> String {
        if client == .claudeCode {
            return "claude mcp add --transport stdio \(serverName) -- \(shellWord(helperPath))"
                + (handshakePath.map { " --handshake \(shellWord($0))" } ?? "")
        }
        var entry: [String: Any] = ["command": helperPath]
        if let handshakePath { entry["args"] = ["--handshake", handshakePath] }
        let data = try? JSONSerialization.data(withJSONObject: ["mcpServers": [serverName: entry]], options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }
    public static func helperURL(executableURL: URL?) -> URL {
        executableURL?.deletingLastPathComponent().appendingPathComponent("proxywoman-mcp", isDirectory: false) ?? URL(fileURLWithPath: "proxywoman-mcp")
    }
    static func shellWord(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}

public enum MCPPresentation {
    public static func failureText(_ failure: MCPSocketServer.StartFailure, appName: String, localizer: Localizer = L10n.localizer) -> String {
        switch failure {
        case .pathTooLong: localizer.string("mcpPane.failure.pathTooLong")
        case .directoryUnsafe: localizer.string("mcpPane.failure.directoryUnsafe")
        case .directoryFailed(let c): localizer.format("mcpPane.failure.directoryFailed", arguments: [c])
        case .bindFailed(let c): localizer.format("mcpPane.failure.bindFailed", arguments: [c])
        case .tokenFailed: localizer.string("mcpPane.failure.tokenFailed")
        case .alreadyRunning: localizer.format("mcpPane.failure.alreadyRunning", arguments: [appName])
        case .handshakeFailed(let c): localizer.format("mcpPane.failure.handshakeFailed", arguments: [c])
        }
    }
    public static func outcomeText(_ outcome: MCPCallOutcome, localizer: Localizer = L10n.localizer) -> String {
        switch outcome {
        case .ok: localizer.string("mcp.outcome.ok")
        case .denied(.disabled): localizer.string("mcp.outcome.deniedDisabled")
        case .denied(.permission(let t)): localizer.format("mcp.outcome.deniedPermission", arguments: [t])
        case .denied(.enablingNotAllowed): localizer.string("mcp.outcome.deniedEnabling")
        case .invalidArguments: localizer.string("mcp.outcome.invalidArguments")
        case .failed(let c): localizer.format("mcp.outcome.failed", arguments: [c])
        }
    }
}

@MainActor public final class MCPRulesAdapter: MCPRulesAccess {
    static let nonCreatableIssue = "contains_non_creatable_action"
    private static let commentModes: [String: CommentAction.Mode] = [
        "set": .set, "append": .append, "find_replace": .findReplace, "clear": .clear, "regex": .regex, "add_if_missing": .addIfMissing,
    ]
    private static let urlModeWords: [URLEditAction.Mode: String] = [.set: "set", .findReplace: "find_replace", .regex: "regex", .append: "append"]
    private static let creatableTypes: Set<String> = [
        "map_remote", "edit_headers", "rewrite_body", "rewrite_status", "mark", "comment", "modify_url", "modify_query", "edit_cookies",
    ]
    private let editor: RulesEditorModel
    private let globalSwitchOn: @MainActor () -> Bool
    public init(editor: RulesEditorModel, globalSwitchOn: @escaping @MainActor () -> Bool) { (self.editor, self.globalSwitchOn) = (editor, globalSwitchOn) }
    public func list(includeDisabled: Bool) async -> MCPRuleListing {
        await editor.loadIfNeeded()
        let rules = editor.rules.enumerated().filter { includeDisabled || $0.element.enabled }.map { Self.summary(of: $0.element, order: $0.offset) }
        return MCPRuleListing(revision: editor.revision, globalSwitchOn: globalSwitchOn(), rules: rules)
    }
    public func create(_ spec: MCPRuleSpec, enable: Bool) async -> MCPRuleWriteOutcome {
        await editor.loadIfNeeded()
        if let c = Self.specConflict(spec) { return c }
        guard let elements = spec.actions ?? spec.action.map({ [$0] }) else {
            return .invalid([MCPRuleIssue(field: "action.type", issue: "unsupported_type")])
        }
        return await buildAndCommit(id: UUID(), name: spec.name ?? "", enabled: enable, existingRule: nil, spec: spec, elements: elements, single: spec.actions == nil, isNew: true, allowEnabledRule: false)
    }
    public func update(id: UUID, _ spec: MCPRuleSpec, enable: Bool?, allowEnabledRule: Bool) async -> MCPRuleWriteOutcome {
        await editor.loadIfNeeded()
        guard let rule = editor.rules.first(where: { $0.id == id }) else { return .notFound }
        if let c = Self.specConflict(spec) { return c }
        guard let existing = RuleKind(rule) else { return await updateWhole(rule, spec, enable: enable, allowEnabledRule: allowEnabledRule) }
        if existing == .mapLocal || existing == .mapLocalDirectory || (existing == .breakpoint && (spec.action != nil || spec.actions != nil)) {
            return .invalid([MCPRuleIssue(field: "action", issue: "unsupported_type")])
        }
        if existing == .hide, spec.match != nil || spec.conditions != nil || spec.action != nil || spec.actions != nil {
            return .invalid([MCPRuleIssue(field: spec.match != nil ? "match" : (spec.conditions != nil ? "conditions" : "action"), issue: "unsupported_type")])
        }
        return await buildAndCommit(
            id: rule.id, name: spec.name ?? rule.name, enabled: enable ?? rule.enabled, existingRule: rule, spec: spec,
            elements: spec.actions ?? spec.action.map { [$0] }, single: spec.actions == nil, isNew: false, allowEnabledRule: allowEnabledRule)
    }
    public func setEnabled(id: UUID, _ enabled: Bool) async -> MCPRuleWriteOutcome {
        await editor.loadIfNeeded()
        return Self.map(await editor.setEnabledExternal(id: id, enabled: enabled))
    }
    private static func specConflict(_ spec: MCPRuleSpec) -> MCPRuleWriteOutcome? {
        if spec.conditions != nil, spec.match != nil { return .invalid([MCPRuleIssue(field: "conditions", issue: "conflicts_with_match")]) }
        return spec.actions != nil && spec.action != nil ? .invalid([MCPRuleIssue(field: "actions", issue: "conflicts_with_action")]) : nil
    }
    private func buildAndCommit(
        id: UUID, name: String, enabled: Bool, existingRule: Rule?, spec: MCPRuleSpec,
        elements: [[String: JSONValue]]?, single: Bool, isNew: Bool, allowEnabledRule: Bool
    ) async -> MCPRuleWriteOutcome {
        let limits = editor.limits
        var issues = Issues()
        if let elements {
            if elements.isEmpty { return .invalid([MCPRuleIssue(field: "actions", issue: "no_actions")]) }
            if elements.count > limits.ruleActions { return .invalid([MCPRuleIssue(field: "actions", issue: "too_many_actions")]) }
        }
        if name.trimmed.isEmpty { issues.add("name", "required") }
        else if Self.probeError(Rule(id: id, name: name, enabled: false, order: 0, matcher: RuleMatcher(), annotation: .hide), limits) != nil { issues.add("name", "fieldTooLong") }
        let (occurrence, defaultMode) = (existingRule?.conditions.occurrence ?? .any, existingRule?.conditions.mode ?? .all)
        let explicitGroup = spec.conditions.flatMap { Self.group(of: $0, occurrence: occurrence, defaultMode: defaultMode, limits: limits, issues: &issues) }
        let parsedMatch = spec.conditions == nil ? Self.parseMatch(spec.match, existing: existingRule, limits: limits, issues: &issues) : nil
        let existingAction = single ? existingRule?.actions.first?.kind : nil
        var actions: [RuleAction] = []
        if let elements {
            for (i, el) in elements.enumerated() {
                if let built = Self.parseAction(el, existing: single ? existingAction : nil, prefix: single ? "action" : "actions[\(i)]", limits: limits, issues: &issues) {
                    actions.append(RuleAction(built))
                    if let m = parsedMatch?.matcher, m.statusRange != nil, Self.rejectsStatusRange(built) { issues.add("match.status_range", "statusRangeNotAllowed") }
                }
            }
        } else if let existingAction {
            actions = [RuleAction(existingAction)]
            if let m = parsedMatch?.matcher, m.statusRange != nil, Self.rejectsStatusRange(existingAction) { issues.add("match.status_range", "statusRangeNotAllowed") }
        }
        let conditions: ConditionGroup? = explicitGroup ?? parsedMatch.map {
            var g = Rule(id: id, name: "", enabled: false, order: 0, matcher: $0.matcher, annotation: .hide).conditions
            (g.mode, g.occurrence) = ($0.mode, occurrence)
            return g
        }
        guard issues.isEmpty, let conditions, !actions.isEmpty else { return .invalid(Self.sorted(issues.items)) }
        let rule = Rule(id: id, name: name, enabled: enabled, order: 0, conditions: conditions, actions: actions)
        do { try rule.validate(limits: limits) }
        catch let err as RuleValidationError { return .invalid(Self.sorted(Self.issues(of: err, singleAction: single))) }
        catch { return .invalid([MCPRuleIssue(field: single ? "action" : "actions", issue: "unknown")]) }
        return Self.map(await editor.commitExternal(rule: rule, isNew: isNew, allowEnabledRule: allowEnabledRule))
    }
    private func updateWhole(_ rule: Rule, _ spec: MCPRuleSpec, enable: Bool?, allowEnabledRule: Bool) async -> MCPRuleWriteOutcome {
        var refused = Issues()
        let ro = rule.actions.contains { Self.isReadOnlyThroughMCP($0.kind) }
        let reason = ro ? Self.nonCreatableIssue : "unsupported_type"
        if spec.match != nil { refused.add("match", reason) }
        if spec.conditions != nil, ro || rule.actions.contains(where: { $0.kind == .hide }) || spec.action != nil || spec.actions != nil { refused.add("conditions", reason) }
        if spec.action != nil { refused.add("action", reason) }
        if spec.actions != nil { refused.add("actions", reason) }
        guard refused.isEmpty else { return .invalid(Self.sorted(refused.items)) }
        var changed = rule
        if let name = spec.name { changed.name = name }
        if let enable { changed.enabled = enable }
        if let patch = spec.conditions {
            var issues = Issues()
            guard let group = Self.group(of: patch, occurrence: rule.conditions.occurrence, defaultMode: rule.conditions.mode, limits: editor.limits, issues: &issues) else { return .invalid(Self.sorted(issues.items)) }
            changed.conditions = group
            do { try changed.validate(limits: editor.limits) }
            catch let err as RuleValidationError { return .invalid(Self.sorted(Self.issues(of: err))) }
            catch { return .invalid([MCPRuleIssue(field: "conditions", issue: "unknown")]) }
        }
        return Self.map(await editor.commitExternal(rule: changed, isNew: false, allowEnabledRule: allowEnabledRule))
    }
    private static func map(_ outcome: ExternalRuleOutcome) -> MCPRuleWriteOutcome {
        switch outcome {
        case .saved(let id, let enabled, let rev): .saved(id: id, enabled: enabled, revision: rev)
        case .invalid(let found): .invalid(sorted(found.map { MCPRuleIssue(field: "name", issue: $0.value.rawValue) }))
        case .notFound: .notFound
        case .busy: .busy
        case .beingEdited: .beingEdited
        case .ruleIsEnabled: .ruleIsEnabled
        case .conflict: .conflict
        case .breakpointsUnavailable: .invalid([MCPRuleIssue(field: "enabled", issue: "breakpoint_unavailable")])
        }
    }
    private struct Issues {
        var items: [MCPRuleIssue] = []
        var isEmpty: Bool { items.isEmpty }
        mutating func add(_ field: String, _ issue: String) { items.append(MCPRuleIssue(field: field, issue: issue)) }
    }
    private static func sorted(_ issues: [MCPRuleIssue]) -> [MCPRuleIssue] {
        var seen = Set<String>()
        return issues.sorted { ($0.field, $0.issue) < ($1.field, $1.issue) }.filter { seen.insert("\($0.field)\u{0}\($0.issue)").inserted }
    }
    private static func probeError(_ rule: Rule, _ limits: RulesLimits) -> RuleValidationError? {
        do {
            try rule.validate(limits: limits)
            return nil
        } catch let e as RuleValidationError { return e }
        catch { return RuleValidationError(code: .invalidHeaderEdit, field: .name) }
    }
    private static func checkAction(_ kind: ActionKind, _ field: String, _ limits: RulesLimits, _ issues: inout Issues) {
        if let err = probeError(Rule(name: "p", actions: [RuleAction(kind)]), limits) { issues.add(field, RuleDraftIssue(err).rawValue) }
    }
    private static func rejectsStatusRange(_ kind: ActionKind) -> Bool {
        switch kind {
        case .mark, .comment, .hide, .rewriteStatus: false
        case .editHeaders(let d, _), .rewriteBody(let d, _), .breakpoint(let d, _), .editCookies(let d, _): d == .request
        default: true
        }
    }
    private static func isReadOnlyThroughMCP(_ kind: ActionKind) -> Bool {
        switch kind {
        case .delay, .returnHandwritten, .returnPreset, .closeConnection, .returnConnectTunnel, .noDecrypt, .magicString: true
        default: false
        }
    }
    private static func member(of code: RuleValidationError.Code) -> String {
        switch code {
        case .conditionNameRequired, .unexpectedConditionName, .invalidConditionName: "name"
        case .invalidOperator: "op"
        default: "value"
        }
    }
    private static func issues(of error: RuleValidationError, singleAction: Bool = false) -> [MCPRuleIssue] {
        let field = switch error.field {
        case .name: "name"
        case .scheme, .hostPattern, .port, .method, .path, .statusRange, .conditions: "match"
        case .conditionRow(let i): "conditions.rows[\(i)].\(member(of: error.code))"
        case .action(let i): (singleAction ? "action" : "actions[\(i)]") + ([.invalidQueryEdit, .invalidCookieEdit].contains(error.code) ? ".operations" : "")
        default: "actions"
        }
        let raw = switch error.code {
        case .actionNotAllowedAtCompletion, .conditionNameRequired, .unexpectedConditionName, .invalidConditionName,
            .invalidConditionValue, .invalidOperator, .tooManyConditions: error.code.rawValue
        default: RuleDraftIssue(error).rawValue
        }
        return [MCPRuleIssue(field: field, issue: raw)]
    }
    private static func group(
        of spec: MCPConditionsSpec, occurrence: Occurrence, defaultMode: ConditionGroup.Mode, limits: RulesLimits, issues: inout Issues
    ) -> ConditionGroup? {
        let before = issues.items.count
        var mode = defaultMode
        if let word = spec.mode {
            if let parsed = ConditionGroup.Mode(rawValue: word) { mode = parsed } else { issues.add("conditions.mode", "invalid_value") }
        }
        guard spec.rows.count <= limits.ruleConditionRows else {
            issues.add("conditions.rows", "tooManyConditions")
            return nil
        }
        var rows: [ConditionRow] = []
        for (i, row) in spec.rows.enumerated() {
            let path = "conditions.rows[\(i)]"
            let (field, op) = (ConditionField(rawValue: row.field), ConditionOperator(rawValue: row.op).flatMap { $0.isLegacyOnly ? nil : $0 })
            if field == nil { issues.add("\(path).field", "invalid_value") }
            if op == nil { issues.add("\(path).op", "invalid_value") }
            guard let field, let op else { continue }
            let built = ConditionRow(field: field, name: row.name?.nilIfEmpty, op: op, value: row.value, caseSensitive: row.caseSensitive)
            rows.append(built)
            let probe = Rule(id: UUID(), name: "probe", enabled: false, order: 0, conditions: ConditionGroup(rows: [built]), actions: [RuleAction(.mark(MarkAction(background: "#FF0000")))])
            if let err = probeError(probe, limits) { issues.add("\(path).\(member(of: err.code))", err.code.rawValue) }
        }
        return issues.items.count == before ? ConditionGroup(mode: mode, occurrence: occurrence, rows: rows) : nil
    }
    private static func parseAction(
        _ action: [String: JSONValue], existing: ActionKind?, prefix: String, limits: RulesLimits, issues: inout Issues
    ) -> ActionKind? {
        guard let type = action["type"]?.stringValue, creatableTypes.contains(type) else {
            issues.add("\(prefix).type", "unsupported_type")
            return nil
        }
        func str(_ d: [String: JSONValue], _ k: String) -> String? { d[k]?.stringValue }
        func flag(_ d: [String: JSONValue], _ k: String, _ path: String) -> Bool? {
            guard let v = d[k] else { return nil }
            if let b = v.boolValue { return b }
            issues.add(path, "invalid_value")
            return nil
        }
        func dir(_ fallback: HTTPMessageDirection) -> HTTPMessageDirection {
            guard let w = str(action, "direction") else { return fallback }
            if let d = HTTPMessageDirection(rawValue: w) { return d }
            issues.add("\(prefix).direction", "invalid_value")
            return fallback
        }
        let before = issues.items.count
        switch type {
        case "map_remote":
            var (scheme, host, port, path, creds, same): (String, String, Int?, RemotePathPolicy, Bool, Bool) =
                if case .mapRemote(let c)? = existing { (c.targetScheme, c.targetHost, c.targetPort, c.path, c.preserveCredentials, true) }
                else { ("https", "", nil, .preserve, false, false) }
            if let v = str(action, "target_scheme") {
                if let s = RuleTargetScheme(rawValue: v.lowercased()) { scheme = s.rawValue } else { issues.add("\(prefix).target_scheme", "invalid_value") }
            }
            if let v = str(action, "target_host") { host = v.trimmed }
            if let v = action["target_port"]?.intValue { port = v } else if !same { port = HTTPAuthority.defaultPort(scheme: scheme) }
            if let v = str(action, "path") { path = v.isEmpty ? .preserve : .replace(v) }
            if let v = action["preserve_credentials"]?.boolValue { creds = v }
            let p = port ?? 443
            for (f, k) in [
                ("target_host", ActionKind.mapRemote(MapRemoteAction(targetScheme: "https", targetHost: host, targetPort: 443, path: .preserve))),
                ("target_port", .mapRemote(MapRemoteAction(targetScheme: "https", targetHost: "a.invalid", targetPort: p, path: .preserve))),
                ("path", .mapRemote(MapRemoteAction(targetScheme: "https", targetHost: "a.invalid", targetPort: 443, path: path))),
            ] { checkAction(k, "\(prefix).\(f)", limits, &issues) }
            return issues.items.count == before ? .mapRemote(MapRemoteAction(targetScheme: scheme, targetHost: host, targetPort: p, path: path, preserveCredentials: creds)) : nil
        case "edit_headers":
            var (side, ops): (HTTPMessageDirection, [HeaderEdit]) = if case .editHeaders(let d, let cur)? = existing { (d, cur) } else { (.request, []) }
            side = dir(side)
            if let rawOps = action["operations"]?.arrayValue {
                ops = rawOps.compactMap { item in
                    guard let op = item["op"]?.stringValue, let name = item["name"]?.stringValue else { return nil }
                    let val = item["value"]?.stringValue ?? ""
                    return switch op {
                    case "set": .set(name: name, value: val)
                    case "add": .append(name: name, value: val)
                    case "remove": .remove(name: name)
                    default: nil
                    }
                }
            }
            for (i, op) in ops.enumerated() { checkAction(.editHeaders(direction: side, operations: [op]), "\(prefix).operations[\(i)]", limits, &issues) }
            return issues.items.count == before ? .editHeaders(direction: side, operations: ops) : nil
        case "rewrite_body":
            var (side, rw): (HTTPMessageDirection, BodyRewriteAction) = if case .rewriteBody(let d, let cur)? = existing { (d, cur) }
                else { (.request, BodyRewriteAction(find: "", replacement: "", syntax: .text, caseSensitive: true, scope: .all)) }
            side = dir(side)
            if let v = str(action, "find") { rw.find = v }
            if let v = str(action, "replace") { rw.replacement = v }
            if let v = str(action, "syntax") {
                if v == "literal" || v == "text" { rw.syntax = .text }
                else if v == "regex" { rw.syntax = .regex }
                else { issues.add("\(prefix).syntax", "invalid_value") }
            }
            if let v = action["case_sensitive"]?.boolValue { rw.caseSensitive = v }
            if let v = str(action, "scope") {
                if let s = BodyReplaceScope(rawValue: v) { rw.scope = s } else { issues.add("\(prefix).scope", "invalid_value") }
            }
            var findProbe = rw
            findProbe.replacement = ""
            checkAction(.rewriteBody(direction: side, findProbe), "\(prefix).find", limits, &issues)
            checkAction(.rewriteBody(direction: side, BodyRewriteAction(find: "x", replacement: rw.replacement)), "\(prefix).replace", limits, &issues)
            return issues.items.count == before ? .rewriteBody(direction: side, rw) : nil
        case "rewrite_status":
            var (textVal, includeLocal) = if case .rewriteStatus(let cur)? = existing { (cur.text, cur.includeLocalResponses) } else { ("", false) }
            if let code = action["status"]?.intValue { textVal = "\(code)\(str(action, "reason")?.nilIfEmpty.map { " " + $0 } ?? "")" }
            if let v = action["include_local_responses"]?.boolValue { includeLocal = v }
            let trimmed = textVal.trimmed
            guard !trimmed.isEmpty else {
                issues.add("\(prefix).status", "required")
                return nil
            }
            guard let rw = RewriteStatusAction.parse(textVal, includeLocalResponses: includeLocal) ?? Int(trimmed).map({ RewriteStatusAction(status: $0, includeLocalResponses: includeLocal) }) else {
                issues.add("\(prefix).status", "notANumber")
                return nil
            }
            checkAction(.rewriteStatus(rw), "\(prefix).status", limits, &issues)
            return issues.items.count == before ? .rewriteStatus(rw) : nil
        case "mark":
            var (bg, fg, label): (String, String?, String?) = if case .mark(let c)? = existing { (c.background, c.foreground, c.text) } else { (MarkPalette.presets[0].lightHex, nil, nil) }
            if let v = str(action, "color") { bg = MarkPalette.presets.first { $0.name.rawValue == v.lowercased() }?.lightHex ?? v }
            if let v = str(action, "text") { label = v.nilIfEmpty }
            if let v = str(action, "text_color") { fg = v.nilIfEmpty }
            (bg, fg) = (bg.trimmed, fg?.trimmed.nilIfEmpty)
            let valid = MarkPalette.presets[0].lightHex
            checkAction(.mark(MarkAction(background: bg)), "\(prefix).color", limits, &issues)
            if let fg { checkAction(.mark(MarkAction(background: valid, foreground: fg)), "\(prefix).text_color", limits, &issues) }
            if let label { checkAction(.mark(MarkAction(background: valid, text: label)), "\(prefix).text", limits, &issues) }
            return issues.items.count == before ? .mark(MarkAction(background: FlowMark.normalizedHex(bg) ?? bg, foreground: fg.map { FlowMark.normalizedHex($0) ?? $0 }, text: label)) : nil
        case "comment":
            var (mode, body, repl, cs): (CommentAction.Mode, String, String, Bool) = if case .comment(let c)? = existing { (c.mode, c.text, c.replacement, c.caseSensitive) } else { (.append, "", "", true) }
            if let v = str(action, "mode") {
                if let m = commentModes[v] { mode = m } else { issues.add("\(prefix).mode", "invalid_value") }
            }
            if let v = str(action, "text") { body = v }
            if let v = str(action, "replace") { repl = v }
            if let v = action["case_sensitive"]?.boolValue { cs = v }
            if mode == .clear { return issues.items.count == before ? .comment(CommentAction(mode: .clear)) : nil }
            checkAction(.comment(CommentAction(mode: mode, text: body)), "\(prefix).text", limits, &issues)
            let isRepl = mode == .findReplace || mode == .regex
            if isRepl { checkAction(.comment(CommentAction(mode: mode, text: "x", replacement: repl)), "\(prefix).replace", limits, &issues) }
            return issues.items.count == before ? .comment(CommentAction(mode: mode, text: body, replacement: isRepl ? repl : "", caseSensitive: cs)) : nil
        case "modify_url":
            var edit = URLEditAction(mode: .set)
            if let word = str(action, "mode") {
                if let m = urlModeWords.first(where: { $0.value == word })?.key { edit.mode = m } else { issues.add("\(prefix).mode", "invalid_value") }
            }
            (edit.find, edit.replacement) = (str(action, "find") ?? "", str(action, "replacement") ?? "")
            edit.caseSensitive = flag(action, "case_sensitive", "\(prefix).case_sensitive") ?? false
            edit.preserveCredentials = flag(action, "preserve_credentials", "\(prefix).preserve_credentials") ?? false
            return issues.items.count == before ? .modifyURL(edit) : nil
        case "modify_query", "edit_cookies":
            let (isQuery, side) = (type == "modify_query", type == "modify_query" ? HTTPMessageDirection.request : dir(.request))
            let methodMap: [String: KeyedMethod] = ["set": .set, "add": .add, "remove": .remove, "add_if_missing": .addIfMissing, "append_to_value": .appendToValue, "replace": .findReplace, "regex": .regex]
            var rows: [KeyedRow] = []
            for (i, item) in (action["operations"]?.arrayValue ?? []).enumerated() {
                let m = item.objectValue ?? [:]
                guard let method = methodMap[str(m, "op") ?? ""], isQuery || method != .add else {
                    issues.add("\(prefix).operations[\(i)].op", "invalid_value")
                    continue
                }
                let cs = flag(m, "case_sensitive", "\(prefix).operations[\(i)].case_sensitive") ?? false
                let val = switch method {
                case .appendToValue: str(m, "text") ?? str(m, "value") ?? ""
                case .findReplace: str(m, "find") ?? ""
                case .regex: str(m, "pattern") ?? ""
                default: str(m, "value") ?? ""
                }
                rows.append(KeyedRow(method: method, name: str(m, "name") ?? "", value: val, replacement: str(m, "replacement") ?? "", caseSensitive: cs))
            }
            guard issues.items.count == before else { return nil }
            return isQuery ? .modifyQuery(QueryEditAction(operations: rows.map { $0.queryEdit() })) : .editCookies(direction: side, operations: rows.map { $0.cookieEdit() })
        default:
            issues.add("\(prefix).type", "unsupported_type")
            return nil
        }
    }
    private static func unpackMatch(_ rule: Rule?) -> (scheme: RuleSchemeChoice, syntax: PatternSyntax, mixed: Bool, host: String, port: String, method: String, pathMode: RulePathMode, path: String, low: String, high: String, mode: ConditionGroup.Mode) {
        let loaded: (RuleMatcher, ConditionGroup.Mode)? = switch rule?.oldEditorForm {
        case .legacy(let s): (s.matcher, s.mode)
        case .annotation(let a): (a.matcher, a.mode)
        case nil: nil
        }
        guard let (m, mode) = loaded else { return (.any, .literal, false, "", "", "", .any, "", "", "", .all) }
        let (scheme, host, port, method) = (m.scheme.flatMap { RuleSchemeChoice(rawValue: $0.lowercased()) } ?? .any, m.hostPattern ?? "", m.port.map(String.init) ?? "", m.method ?? "")
        let (low, high) = (m.statusRange.map { String($0.lowerBound) } ?? "", m.statusRange.map { String($0.upperBound) } ?? "")
        switch m.path {
        case .any: return (scheme, m.hostSyntax, false, host, port, method, .any, "", low, high, mode)
        case .exact(let v), .prefix(let v):
            let isPrefix = if case .prefix = m.path { true } else { false }
            let path: String = switch m.hostSyntax {
            case .literal: v
            case .wildcard: v.unicodeScalars.map { ($0 == "*" || $0 == "?" || $0 == "\\" ? "\\" : "") + String($0) }.joined() + (isPrefix ? "*" : "")
            case .regex: NSRegularExpression.escapedPattern(for: v) + (isPrefix ? ".*" : "")
            }
            return (scheme, m.hostSyntax, false, host, port, method, m.hostSyntax == .literal ? (isPrefix ? .prefix : .exact) : .any, path, low, high, mode)
        case .wildcard(let v), .regex(let v):
            let ps: PatternSyntax = if case .wildcard = m.path { .wildcard } else { .regex }
            return (scheme, m.hostSyntax == .literal ? ps : m.hostSyntax, m.hostSyntax == .literal ? m.hostPattern != nil : m.hostSyntax != ps, host, port, method, .any, v, low, high, mode)
        }
    }
    private static func parseMatch(_ raw: [String: JSONValue]?, existing: Rule?, limits: RulesLimits, issues: inout Issues) -> (matcher: RuleMatcher, mode: ConditionGroup.Mode)? {
        let before = issues.items.count
        var st = unpackMatch(existing)
        if let raw {
            if let v = raw["scheme"]?.stringValue {
                if let s = RuleSchemeChoice(rawValue: v.lowercased()) { st.scheme = s } else { issues.add("match.scheme", "invalid_value") }
            }
            if let v = raw["host"]?.stringValue { st.host = v }
            if let v = raw["port"]?.intValue { st.port = String(v) }
            if let v = raw["method"]?.stringValue { st.method = v }
            if let v = raw["syntax"]?.stringValue {
                if let s = PatternSyntax(rawValue: v) {
                    let changed = s != st.syntax
                    (st.syntax, st.mixed) = (s, false)
                    if changed, st.syntax == .literal, st.pathMode == .any, !st.path.isEmpty { st.pathMode = .exact }
                } else { issues.add("match.syntax", "invalid_value") }
            }
            if let v = raw["path"]?.stringValue {
                st.path = v
                if st.syntax == .literal { if v.isEmpty { st.pathMode = .any } else if st.pathMode == .any { st.pathMode = .exact } }
            }
            if let v = raw["status_min"]?.intValue { st.low = String(v) }
            if let v = raw["status_max"]?.intValue { st.high = String(v) }
            if let v = raw["mode"]?.stringValue {
                if let m = ConditionGroup.Mode(rawValue: v) { st.mode = m } else { issues.add("match.mode", "invalid_value") }
            }
        }
        func check(_ field: String, _ matcher: RuleMatcher) {
            do { try matcher.validate(limits: limits) }
            catch let err as RuleValidationError { issues.add(field, RuleDraftIssue(err).rawValue) }
            catch { issues.add(field, "headerInvalid") }
        }
        var m = RuleMatcher()
        m.scheme = st.scheme == .any ? nil : st.scheme.rawValue
        let th = st.host.trimmed
        (m.hostPattern, m.hostSyntax) = (th.nilIfEmpty, th.isEmpty ? .literal : st.syntax)
        check("match.host", RuleMatcher(hostPattern: m.hostPattern, hostSyntax: m.hostSyntax))
        let tp = st.port.trimmed
        if !tp.isEmpty {
            if let p = Int(tp) {
                m.port = p
                check("match.port", RuleMatcher(port: p))
            } else { issues.add("match.port", "notANumber") }
        }
        m.method = st.method.trimmed.nilIfEmpty
        check("match.method", RuleMatcher(method: m.method))
        switch (st.syntax, st.pathMode) {
        case (.literal, .any): m.path = .any
        case (.literal, .exact): if st.path.isEmpty { issues.add("match.path", "required") } else { m.path = .exact(st.path) }
        case (.literal, .prefix): if st.path.isEmpty { issues.add("match.path", "required") } else { m.path = .prefix(st.path) }
        case (.wildcard, _): m.path = st.path.isEmpty ? .any : .wildcard(st.path)
        case (.regex, _): m.path = st.path.isEmpty ? .any : .regex(st.path)
        }
        check("match.path", RuleMatcher(path: m.path))
        let (ls, hs) = (st.low.trimmed, st.high.trimmed)
        if !ls.isEmpty || !hs.isEmpty {
            if ls.isEmpty || hs.isEmpty { issues.add("match.status_range", "required") }
            else if let lo = Int(ls), let hi = Int(hs) {
                if lo > hi { issues.add("match.status_range", "invalidStatusRange") }
                else {
                    m.statusRange = lo...hi
                    check("match.status_range", RuleMatcher(statusRange: lo...hi))
                }
            } else { issues.add("match.status_range", "notANumber") }
        }
        if st.mixed { issues.add("match.path", "mixedSyntax") }
        return issues.items.count == before ? (m, st.mode) : nil
    }
    private static func matchJSON(of rule: Rule) -> JSONValue {
        let st = unpackMatch(rule)
        var m: [String: JSONValue] = [:]
        if st.scheme != .any { m["scheme"] = .string(st.scheme.rawValue) }
        if !st.host.isEmpty { m["host"] = .string(st.host) }
        if let p = Int(st.port) { m["port"] = .int(p) }
        if !st.method.isEmpty { m["method"] = .string(st.method) }
        if !st.path.isEmpty {
            m["path"] = .string(st.path)
            if st.syntax == .literal { m["path_mode"] = .string(st.pathMode.rawValue) }
        }
        if !st.host.isEmpty || !st.path.isEmpty { m["syntax"] = .string(st.syntax.rawValue) }
        if let lo = Int(st.low) { m["status_min"] = .int(lo) }
        if let hi = Int(st.high) { m["status_max"] = .int(hi) }
        if rule.conditions.mode != .all { m["mode"] = .string(rule.conditions.mode.rawValue) }
        return .object(m)
    }
    static func summary(of action: RuleAction) -> MCPRuleActionSummary {
        let (req, ro) = (HTTPMessageDirection.request.rawValue, " (only editable in ProxyWoman)")
        let (type, dir, line, fields): (String, String?, String?, JSONValue?) = switch action.kind {
        case .returnFile: ("map_local", nil, nil, nil)
        case .returnDirectory: ("map_local_directory", nil, nil, nil)
        case .mapRemote: ("map_remote", nil, nil, nil)
        case .editHeaders(let s, _): ("edit_headers", s.rawValue, nil, nil)
        case .breakpoint(let s, _): ("breakpoint", s.rawValue, nil, nil)
        case .rewriteBody(let s, _): ("rewrite_body", s.rawValue, nil, nil)
        case .rewriteStatus: ("rewrite_status", HTTPMessageDirection.response.rawValue, nil, nil)
        case .mark: ("mark", nil, nil, nil)
        case .comment: ("comment", nil, nil, nil)
        case .hide: ("hide", nil, nil, nil)
        case .modifyURL(let e):
            ("modify_url", req, "modify_url \(urlModeWords[e.mode] ?? "set")" + (e.mode == .set ? " -> \(e.replacement)" : ""),
             .object(["mode": .string(urlModeWords[e.mode] ?? "set"), "find": .string(e.find), "replacement": .string(e.replacement), "case_sensitive": .bool(e.caseSensitive), "preserve_credentials": .bool(e.preserveCredentials)]))
        case .modifyQuery(let e):
            ("modify_query", req, "modify_query (\(e.operations.count) \(e.operations.count == 1 ? "operation" : "operations"))", .object(["operations": .array(e.operations.map { keyedOpValue(KeyedRow($0)) })]))
        case .editCookies(let s, let ops):
            ("edit_cookies", s.rawValue, "edit_cookies on \(s.rawValue) (\(ops.count) \(ops.count == 1 ? "operation" : "operations"))", .object(["operations": .array(ops.map { keyedOpValue(KeyedRow($0)) })]))
        case .delay(let ms): ("delay", req, "delay \(ms) ms\(ro)", nil)
        case .returnHandwritten: ("return_handwritten", req, "return_handwritten\(ro)", nil)
        case .returnPreset(let r): ("return_preset", req, "return_preset \(r.preset.rawValue)\(ro)", nil)
        case .closeConnection(let m): ("close_connection", req, "close_connection \(m.rawValue)\(ro)", nil)
        case .returnConnectTunnel: ("return_connect_tunnel", req, "return_connect_tunnel\(ro)", nil)
        case .noDecrypt: ("no_decrypt", req, "no_decrypt\(ro)", nil)
        case .magicString(let t): ("magic_string", action.kind.direction?.rawValue, "magic_string \(t)\(ro)", .object(["text": .string(t)]))
        }
        return MCPRuleActionSummary(type: type, direction: dir, isFinal: action.isFinalEffective, summary: line, fields: fields)
    }
    private static func keyedOpValue(_ r: KeyedRow) -> JSONValue {
        var m: [String: JSONValue] = switch r.method {
        case .set, .append: ["op": .string("set"), "name": .string(r.name), "value": .string(r.value)]
        case .add: ["op": .string("add"), "name": .string(r.name), "value": .string(r.value)]
        case .remove: ["op": .string("remove"), "name": .string(r.name)]
        case .addIfMissing: ["op": .string("add_if_missing"), "name": .string(r.name), "value": .string(r.value)]
        case .appendToValue: ["op": .string("append_to_value"), "name": .string(r.name), "text": .string(r.value)]
        case .findReplace: ["op": .string("replace"), "find": .string(r.value), "replacement": .string(r.replacement), "case_sensitive": .bool(r.caseSensitive)]
        case .regex: ["op": .string("regex"), "pattern": .string(r.value), "replacement": .string(r.replacement), "case_sensitive": .bool(r.caseSensitive)]
        }
        if (r.method == .findReplace || r.method == .regex), let name = r.name.nilIfEmpty { m["name"] = .string(name) }
        return .object(m)
    }
    private static func summary(of rule: Rule, order: Int) -> MCPRuleSummary {
        let (actions, mode) = (rule.actions.map(summary(of:)), rule.conditions.mode.rawValue)
        if case .annotation(let ann) = rule.oldEditorForm, let only = actions.first {
            let tail = switch ann.kind {
            case .mark(let m): " -> \(m.background)"
            case .comment(let c): " -> " + (commentModes.first { $0.value == c.mode }?.key ?? "")
            default: ""
            }
            return MCPRuleSummary(id: rule.id, name: rule.name, enabled: rule.enabled, order: order, type: only.type, direction: nil, match: matchJSON(of: rule), summary: only.type + ": " + conditionLine(ann.matcher, mode: ann.mode) + tail, mode: mode, actions: actions, groupID: rule.groupID)
        }
        guard case .legacy(let simple) = rule.oldEditorForm, let only = actions.first else {
            return MCPRuleSummary(id: rule.id, name: rule.name, enabled: rule.enabled, order: order, type: "multiple", direction: nil, match: .null, summary: wholeRuleLine(of: rule, actions: actions), mode: mode, actions: actions, groupID: rule.groupID, conditions: conditionsValue(of: rule))
        }
        return MCPRuleSummary(id: rule.id, name: rule.name, enabled: rule.enabled, order: order, type: only.type, direction: only.direction, match: matchJSON(of: rule), summary: summaryLine(of: simple, type: only.type, direction: only.direction), mode: mode, actions: actions, groupID: rule.groupID)
    }
    private static func conditionsValue(of rule: Rule) -> JSONValue? {
        guard rule.conditions.rows.contains(where: { if case .current = $0.evaluationPath { true } else { false } }) else { return nil }
        return .object(["mode": .string(rule.conditions.mode.rawValue), "rows": .array(rule.conditions.rows.map { row in
            var m: [String: JSONValue] = ["field": .string(row.field.rawValue), "op": .string(row.op.rawValue), "value": .string(row.value), "case_sensitive": .bool(row.caseSensitive)]
            if let name = row.name?.nilIfEmpty { m["name"] = .string(name) }
            return .object(m)
        })])
    }
    private static func summaryLine(of rule: SimpleRule, type: String, direction: String?) -> String {
        var line = type + (direction.map { " on \($0)" } ?? "")
        let modeNote = rule.mode != .all && rule.matcher != RuleMatcher() ? ", match mode \(rule.mode.rawValue)" : ""
        if case .mapLocal(let l) = rule.action { return "\(line), status \(l.status)\(modeNote)" }
        if case .mapLocalDirectory = rule.action { return line + modeNote }
        line += ": " + conditionLine(rule.matcher, mode: rule.mode)
        switch rule.action {
        case .mapRemote(let r): line += " -> " + HTTPAuthority.origin(scheme: r.targetScheme, host: r.targetHost, port: r.targetPort, lowercasingScheme: false)
        case .rewriteStatus(let r): line += " -> status \(r.status)"
        case .editHeaders(_, let ops): line += " (\(ops.count) header \(ops.count == 1 ? "change" : "changes"))"
        default: break
        }
        return line
    }
    private static func wholeRuleLine(of rule: Rule, actions: [MCPRuleActionSummary]) -> String {
        let steps = actions.map { $0.type + ($0.direction.map { " on \($0)" } ?? "") + ($0.isFinal ? " (final)" : "") }
        var line = "\(actions.count) \(actions.count == 1 ? "action" : "actions"): " + steps.joined(separator: ", ")
        var probe = rule
        (probe.conditions.occurrence, probe.actions) = (.any, [RuleAction(.rewriteStatus(RewriteStatusAction(status: 200)))])
        line += probe.simple.map { "; match: " + conditionLine($0.matcher, mode: rule.conditions.mode) }
            ?? "; match: \(rule.conditions.rows.count) condition \(rule.conditions.rows.count == 1 ? "row" : "rows"), mode \(rule.conditions.mode.rawValue)"
        if case .times(let r) = rule.conditions.occurrence { line += "; occurrence \(r.lowerBound)-\(r.upperBound)" }
        return line
    }
    private static func conditionLine(_ m: RuleMatcher, mode: ConditionGroup.Mode) -> String {
        if m == RuleMatcher() { return "any request" }
        if mode == .all {
            var line = RulePresentation.matcherURL(m)
            if let r = m.statusRange { line += " [status \(r.lowerBound)-\(r.upperBound)]" }
            switch (m.hostSyntax, m.path) {
            case (.wildcard, _), (.literal, .wildcard): line += " (wildcard)"
            case (.regex, _), (.literal, .regex): line += " (regex)"
            default: break
            }
            return line
        }
        let pathPart: String? = switch m.path {
        case .any: nil
        case .exact(let v): "path \(v)"
        case .prefix(let v): "path \(v)*"
        case .wildcard(let v): "path \(v) (wildcard)"
        case .regex(let v): "path \(v) (regex)"
        }
        let parts = [
            m.scheme.map { "scheme \($0)" },
            m.hostPattern.map { "host \($0)\(m.hostSyntax == .literal ? "" : " (\(m.hostSyntax.rawValue))")" },
            m.port.map { "port \($0)" },
            m.method.map { "method \($0)" },
            pathPart,
            m.statusRange.map { "status \($0.lowerBound)-\($0.upperBound)" },
        ].compactMap { $0 }
        return "\(mode == .any ? "any" : "none") of [\(parts.joined(separator: ", "))]"
    }
}
