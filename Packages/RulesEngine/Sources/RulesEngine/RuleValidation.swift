import FlowStore
import Foundation

extension RuleMatcher {
    public func validate(limits: RulesLimits = RulesLimits()) throws {
        if let scheme, !["http", "https"].contains(scheme.lowercased()) { throw RuleValidationError(code: .invalidScheme, field: .scheme) }
        if let hostPattern {
            try LegacyRule.check(hostPattern, limits, .hostPattern)
            switch hostSyntax {
            case .literal: guard HostPattern.normalizedUserPattern(hostPattern) != nil else { throw RuleValidationError(code: .invalidHostPattern, field: .hostPattern) }
            case .wildcard:
                let err = RuleValidationError(code: .invalidWildcard, field: .hostPattern)
                guard !hostPattern.isEmpty, hostPattern.utf8.count <= Self.maxRegexHostBytes,
                    !hostPattern.unicodeScalars.contains(where: { $0.properties.isWhitespace || $0 == "/" }) else { throw err }
                do { _ = try WildcardPattern(Self.wildcardHostPattern(hostPattern)) } catch { throw err }
            case .regex: try LegacyRule.compileRegex(hostPattern, mode: .whole, caseInsensitive: true, field: .hostPattern)
            }
        }
        if let port, !(1...65_535).contains(port) { throw RuleValidationError(code: .invalidPort, field: .port) }
        if let method {
            try LegacyRule.check(method, limits, .method)
            guard HTTPMutationValidator.isToken(method) else { throw RuleValidationError(code: .invalidMethod, field: .method) }
        }
        switch path {
        case .any: break
        case .exact(let v), .prefix(let v), .wildcard(let v):
            try LegacyRule.check(v, limits, .path)
            guard !v.contains("#"), !v.utf8.contains(where: { $0 <= 32 || $0 == 127 }) else { throw RuleValidationError(code: .invalidPath, field: .path) }
            if case .wildcard = path { do { _ = try WildcardPattern(v) } catch { throw RuleValidationError(code: .invalidWildcard, field: .path) } }
        case .regex(let v):
            try LegacyRule.check(v, limits, .path)
            try LegacyRule.compileRegex(v, mode: .whole, caseInsensitive: false, field: .path)
        }
        if let statusRange, statusRange.lowerBound < 100 || statusRange.upperBound > 599 { throw RuleValidationError(code: .invalidStatusRange, field: .statusRange) }
    }
}

extension LegacyRule {
    public func validate(limits: RulesLimits = RulesLimits()) throws {
        try Self.check(name, limits, .name)
        try matcher.validate(limits: limits)
        try ActionKind(migrating: action, matcher: matcher).validatePayload(limits: limits, checkPrefixPath: false)
        if case .mapLocalDirectory = action {
            guard case .prefix(let p) = matcher.path, p.hasPrefix("/"), p.hasSuffix("/") else { throw RuleValidationError(code: .directoryNeedsPrefix, field: .path) }
        }
        if matcher.statusRange != nil, action.direction == .request { throw RuleValidationError(code: .statusRangeNotAllowed, field: .statusRange) }
    }

    static func compileRegex(_ pattern: String, mode: RegexPattern.Mode, caseInsensitive: Bool, field: RuleValidationError.Field, tooLongCode: RuleValidationError.Code = .invalidRegex) throws {
        do { _ = try RegexPattern(pattern, mode: mode, caseInsensitive: caseInsensitive) }
        catch PatternError.regexTooComplex { throw RuleValidationError(code: .regexTooComplex, field: field) }
        catch PatternError.tooLong { throw RuleValidationError(code: tooLongCode, field: field) }
        catch { throw RuleValidationError(code: .invalidRegex, field: field) }
    }

    static func check(_ text: String, _ limits: RulesLimits, _ field: RuleValidationError.Field) throws {
        guard text.utf8.count <= limits.fieldBytes else { throw RuleValidationError(code: .fieldTooLong, field: field) }
    }
}

extension ConditionRow {
    var usesLegacyChecks: Bool {
        guard field.isLegacyField else { return false }
        if case .unsupported = legacyReading { return op.isLegacyOnly }
        return true
    }
    var isLegacyNeverMatching: Bool { usesLegacyChecks && legacyMatcher == nil }

    private var errorField: RuleValidationError.Field {
        switch field {
        case .scheme: .scheme
        case .host: .hostPattern
        case .port: .port
        case .method: .method
        case .pathAndQuery: .path
        case .statusCode: .statusRange
        default: .conditions
        }
    }

    func validate(limits: RulesLimits) throws {
        switch legacyReading {
        case .matcher(let m): try m.validate(limits: limits)
        case .unsupported: throw RuleValidationError(code: .invalidOperator, field: errorField)
        case .unreadableValue: throw RuleValidationError(code: field == .port ? .invalidPort : .invalidStatusRange, field: errorField)
        }
    }

    func validateNew(limits: RulesLimits, index: Int = 0) throws {
        let rowField = RuleValidationError.Field.conditionRow(index: index)
        func fail(_ code: RuleValidationError.Code) -> RuleValidationError { RuleValidationError(code: code, field: rowField) }
        let name = (self.name?.isEmpty ?? true) ? nil : self.name
        if field.takesName {
            if let name {
                guard name.utf8.count <= limits.fieldBytes else { throw fail(.fieldTooLong) }
                if let allowed = ConditionField.allowedNames(for: field), !allowed.contains(name) { throw fail(.invalidConditionName) }
            } else if !field.nameIsOptional { throw fail(.conditionNameRequired) }
        } else if name != nil { throw fail(.unexpectedConditionName) }
        if field == .magicString {
            guard value.utf8.count <= limits.fieldBytes else { throw fail(.fieldTooLong) }
            guard let cond = MagicStringCondition.parse(value) else { throw fail(.invalidConditionValue) }
            if let pat = cond.regexPattern { try LegacyRule.compileRegex(pat, mode: .find, caseInsensitive: true, field: rowField, tooLongCode: .fieldTooLong) }
            return
        }
        guard ConditionOperator.allowed(for: field, name: name).contains(op) else { throw fail(.invalidOperator) }
        if [.isEmpty, .isNotEmpty, .exists, .doesNotExist].contains(op) { return }
        guard value.utf8.count <= limits.fieldBytes else { throw fail(.fieldTooLong) }
        if op == .regex {
            try LegacyRule.compileRegex(value, mode: .whole, caseInsensitive: !caseSensitive, field: rowField, tooLongCode: .fieldTooLong)
            return
        }
        switch field.valueKind(name: name) {
        case .none, .text: return
        case .number:
            if field == .statusCode, [.contains, .startsWith].contains(op) { return }
            guard (op == .inRange ? ConditionValues.numberRange(value) != nil : ConditionValues.wholeNumber(value) != nil) else { throw fail(.invalidConditionValue) }
        case .date:
            guard (op == .inRange ? ConditionValues.dayRange(value, timeZone: .current) != nil : ConditionValues.day(value, timeZone: .current) != nil) else { throw fail(.invalidConditionValue) }
        case .bool: guard value == "true" || value == "false" else { throw fail(.invalidConditionValue) }
        case .choice:
            guard field.acceptedChoices(name: name).contains(value.lowercased()) else {
                throw field == .scheme ? RuleValidationError(code: .invalidScheme, field: .scheme) : fail(.invalidConditionValue)
            }
        }
    }

    public func validationIssue(limits: RulesLimits, index: Int = 0) -> RuleValidationError? {
        do {
            if usesLegacyChecks { try validate(limits: limits) } else { try validateNew(limits: limits, index: index) }
            return nil
        } catch let e as RuleValidationError { return e }
        catch { return RuleValidationError(code: .invalidOperator, field: .conditionRow(index: index)) }
    }
}

struct EditRegex: Hashable {
    var pattern: String
    var caseInsensitive: Bool
}

extension ActionKind {
    private static let operationLimit = 64

    fileprivate func validatePayload(limits: RulesLimits, checkPrefixPath: Bool = true) throws {
        func checkRespHeaders(_ headers: [HeaderField]) throws {
            for f in headers {
                try LegacyRule.check(f.name, limits, .mapHeaders)
                try LegacyRule.check(f.value, limits, .mapHeaders)
            }
            do { try HTTPMutationValidator.validateEdits(headers.map { .append(name: $0.name, value: $0.value) }, originalHeaders: []) }
            catch let e as HTTPMutationError { throw RuleValidationError(code: .invalidHeaderEdit, field: .mapHeaders, mutation: e) }
        }
        switch self {
        case .returnFile(let local):
            guard (200...599).contains(local.status) else { throw RuleValidationError(code: .invalidStatus, field: .mapStatus) }
            try checkRespHeaders(local.headers)
        case .returnDirectory(let dir, let prefix):
            if checkPrefixPath { try RuleMatcher(path: .prefix(prefix)).validate(limits: limits) }
            guard !dir.bookmark.isEmpty, dir.bookmark.count <= MapLocalDirectoryAction.maxBookmarkBytes else { throw RuleValidationError(code: .invalidDirectory, field: .directory) }
            try LegacyRule.check(dir.displayName, limits, .directory)
            try checkRespHeaders(dir.headers)
            if checkPrefixPath, !(prefix.hasPrefix("/") && prefix.hasSuffix("/")) { throw RuleValidationError(code: .directoryNeedsPrefix, field: .path) }
        case .mapRemote(let remote):
            guard ["http", "https"].contains(remote.targetScheme.lowercased()) else { throw RuleValidationError(code: .invalidTarget, field: .targetScheme) }
            try LegacyRule.check(remote.targetHost, limits, .targetHost)
            guard HTTPMutationValidator.hostError(remote.targetHost) == nil else { throw RuleValidationError(code: .invalidTarget, field: .targetHost) }
            guard (1...65_535).contains(remote.targetPort) else { throw RuleValidationError(code: .invalidTarget, field: .targetPort) }
            if case .replace(let path) = remote.path {
                try LegacyRule.check(path, limits, .targetPath)
                guard path.hasPrefix("/"), HTTPMutationValidator.pathError(path, method: "GET") == nil else { throw RuleValidationError(code: .invalidTarget, field: .targetPath) }
            }
        case .editHeaders(_, let ops):
            for (i, op) in ops.enumerated() {
                try LegacyRule.check(op.name, limits, .headerEdit(index: i))
                if let v = op.value { try LegacyRule.check(v, limits, .headerEdit(index: i)) }
                do { try HTTPMutationValidator.validateEdits([op], originalHeaders: []) }
                catch let e as HTTPMutationError { throw RuleValidationError(code: .invalidHeaderEdit, field: .headerEdit(index: i), mutation: e) }
            }
        case .rewriteBody(_, let rw):
            guard rw.usesPattern else {
                if rw.operation == .setValue { try LegacyRule.check(rw.replacement, limits, .bodyReplacement) }
                return
            }
            if rw.operation == .streamReplace {
                guard let raw = rw.streamJSONPath else { throw RuleValidationError(code: .invalidStreamJSONPath, field: .streamJSONPath) }
                try LegacyRule.check(raw, limits, .streamJSONPath)
                guard StreamJSONPath.parse(raw) != nil else { throw RuleValidationError(code: .invalidStreamJSONPath, field: .streamJSONPath) }
            }
            guard !rw.find.isEmpty else { throw RuleValidationError(code: .emptyFind, field: .bodyFind) }
            guard rw.find.utf8.count <= BodyRewriteAction.maxFindBytes else { throw RuleValidationError(code: .findTooLong, field: .bodyFind) }
            try LegacyRule.check(rw.replacement, limits, .bodyReplacement)
            do { _ = try BodySearchPattern(find: rw.find, syntax: rw.effectiveSyntax, caseSensitive: rw.caseSensitive, budget: .standard, breaker: RegexBreaker()) }
            catch PatternError.regexTooComplex { throw RuleValidationError(code: .regexTooComplex, field: .bodyFind) }
            catch PatternError.tooLong { throw RuleValidationError(code: .findTooLong, field: .bodyFind) }
            catch PatternError.empty { throw RuleValidationError(code: .emptyFind, field: .bodyFind) }
            catch { throw RuleValidationError(code: .invalidRegex, field: .bodyFind) }
        case .rewriteStatus(let rw):
            guard (200...599).contains(rw.status) else { throw RuleValidationError(code: .invalidStatus, field: .rewriteStatus) }
            if let reason = rw.reason, reason.count + 4 > RewriteStatusAction.maxTextCharacters || !HTTPMutationValidator.isValidValue(reason) {
                throw RuleValidationError(code: .invalidStatus, field: .rewriteStatus)
            }
        default: break
        }
    }

    fileprivate func validateExtra(limits: RulesLimits, index: Int) throws {
        let field = RuleValidationError.Field.action(index: index)
        func fail(_ code: RuleValidationError.Code) -> RuleValidationError { RuleValidationError(code: code, field: field) }
        func checkFind(_ s: String) throws {
            guard !s.isEmpty else { throw fail(.emptyEditFind) }
            guard s.utf8.count <= limits.fieldBytes else { throw fail(.findTooLong) }
        }
        func checkLen(_ texts: String?...) throws {
            if texts.compactMap({ $0 }).contains(where: { $0.utf8.count > limits.fieldBytes }) { throw fail(.fieldTooLong) }
        }
        func checkKVs(_ ops: [KVOp], nOK: (String) -> Bool, vOK: (String) -> Bool, err: RuleValidationError.Code) throws {
            guard !ops.isEmpty, ops.count <= Self.operationLimit else { throw fail(err) }
            for op in ops {
                let name: String?, value: String?, find: String?, regex: (String, Bool)?, allowEmpty: Bool
                switch op {
                case .add(let n, let v), .addIfMissing(let n, let v): (name, value, find, regex, allowEmpty) = (n, v, nil, nil, false)
                case .set(let n, let v), .appendToValue(let n, let v): (name, value, find, regex, allowEmpty) = (n, v, nil, nil, true)
                case .remove(let n): (name, value, find, regex, allowEmpty) = (n, nil, nil, nil, true)
                case .findReplace(let n, let f, let r, _): (name, value, find, regex, allowEmpty) = (n, r, f, nil, true)
                case .regex(let n, let p, let r, let cs): (name, value, find, regex, allowEmpty) = (n, r, p, (p, cs), true)
                }
                if let find { try checkFind(find) }
                try checkLen(name, value)
                if let (p, cs) = regex { try LegacyRule.compileRegex(p, mode: .find, caseInsensitive: !cs, field: field, tooLongCode: .findTooLong) }
                if let name, !((allowEmpty && name.isEmpty) || nOK(name)) { throw fail(err) }
                if let value, !vOK(value) { throw fail(err) }
            }
        }
        switch self {
        case .mark(let m):
            guard MarkAction.isNoColorChoice(m.background) || FlowMark.normalizedHex(m.background) != nil else { throw RuleValidationError(code: .invalidMarkColor, field: .markColor) }
            if let fg = m.foreground, !MarkAction.isNoColorChoice(fg), FlowMark.normalizedHex(fg) == nil { throw RuleValidationError(code: .invalidMarkColor, field: .markForeground) }
            if let text = m.text, text.utf8.count > limits.markTextBytes { throw RuleValidationError(code: .markTextTooLong, field: .markText) }
        case .comment(let c):
            if c.mode == .clear { return }
            let isFind = c.mode == .findReplace || c.mode == .regex
            guard !c.text.isEmpty else { throw RuleValidationError(code: isFind ? .emptyCommentFind : .emptyComment, field: isFind ? .commentFind : .commentText) }
            if c.mode == .regex { try LegacyRule.compileRegex(c.text, mode: .find, caseInsensitive: !c.caseSensitive, field: .commentFind, tooLongCode: .findTooLong) }
            if c.text.utf8.count > limits.commentBytes { throw RuleValidationError(code: .commentTooLong, field: isFind ? .commentFind : .commentText) }
            if c.replacement.utf8.count > limits.commentBytes { throw RuleValidationError(code: .commentTooLong, field: .commentText) }
        case .modifyURL(let e):
            try checkLen(e.replacement)
            if e.mode == .set { guard URLEditing.parse(e.replacement, method: "GET") != nil else { throw fail(.invalidURLEdit) } }
            else if e.mode == .findReplace || e.mode == .regex {
                try checkFind(e.find)
                if e.mode == .regex { try LegacyRule.compileRegex(e.find, mode: .find, caseInsensitive: !e.caseSensitive, field: field, tooLongCode: .findTooLong) }
            }
        case .modifyQuery(let e):
            try checkKVs(
                e.operations.map(\.kvOp),
                nOK: { !$0.isEmpty && QueryEditing.isValidComponent($0) && !$0.utf8.contains { $0 == 38 || $0 == 61 } },
                vOK: { QueryEditing.isValidComponent($0) && !$0.utf8.contains(38) }, err: .invalidQueryEdit)
        case .editCookies(_, let ops):
            try checkKVs(
                ops.map(\.kvOp),
                nOK: { !$0.isEmpty && $0.utf8.allSatisfy { $0 > 32 && $0 != 127 && $0 != 61 && $0 != 59 && $0 != 44 } },
                vOK: { HTTPMutationValidator.isValidValue($0) && !$0.utf8.contains(59) }, err: .invalidCookieEdit)
        case .editHeaders(_, let ops):
            for op in ops.map(\.kvOp) {
                if case .findReplace(_, let f, let r, _) = op {
                    try checkFind(f)
                    try checkLen(r)
                } else if case .regex(_, let p, let r, let cs) = op {
                    try checkFind(p)
                    try checkLen(r)
                    try LegacyRule.compileRegex(p, mode: .find, caseInsensitive: !cs, field: field, tooLongCode: .findTooLong)
                }
            }
        case .delay(let ms): guard (0...limits.delayMillisecondsMax).contains(ms) else { throw fail(.invalidDelay) }
        case .returnHandwritten(let resp):
            switch resp.parse(limits: limits) {
            case .success: return
            case .failure(.tooLarge): throw fail(.handwrittenResponseTooLarge)
            case .failure: throw fail(.invalidHandwrittenResponse)
            }
        case .returnPreset(let p):
            if (p.body?.utf8.count ?? 0) > limits.handwrittenResponseBytes { throw fail(.handwrittenResponseTooLarge) }
            if (p.location?.utf8.count ?? 0) > limits.fieldBytes || (p.challenge?.utf8.count ?? 0) > limits.fieldBytes { throw fail(.invalidPresetField) }
            switch p.build() {
            case .success: return
            case .failure(.locationRequired): throw fail(.presetNeedsLocation)
            case .failure: throw fail(.invalidPresetField)
            }
        default: return
        }
    }
}

extension Rule {
    public func validate(limits: RulesLimits = RulesLimits()) throws {
        try LegacyRule.check(name, limits, .name)
        guard conditions.rows.count <= limits.ruleConditionRows else { throw RuleValidationError(code: .tooManyConditions, field: .conditions) }
        for (i, row) in conditions.rows.enumerated() {
            if row.usesLegacyChecks { try row.validate(limits: limits) } else { try row.validateNew(limits: limits, index: i) }
        }
        guard !actions.isEmpty else { throw RuleValidationError(code: .noActions, field: .action(index: 0)) }
        guard actions.count <= limits.ruleActions else { throw RuleValidationError(code: .tooManyActions, field: .action(index: limits.ruleActions)) }
        for (i, written) in actions.enumerated() {
            let kind: ActionKind
            if case .magicString(let text) = written.kind {
                guard text.utf8.count <= limits.fieldBytes else { throw RuleValidationError(code: .fieldTooLong, field: .action(index: i)) }
                guard case .success(let resolved) = MagicStringAction.resolve(text) else { throw RuleValidationError(code: .invalidMagicString, field: .action(index: i)) }
                kind = MagicStringAction.isExit(text) ? .mark(MarkAction(background: "#000000")) : resolved
            } else { kind = written.kind }
            try kind.validatePayload(limits: limits)
            try kind.validateExtra(limits: limits, index: i)
        }
        if conditions.judgmentPoint == .completion, let i = actions.firstIndex(where: { !$0.kind.isAnnotation }) {
            throw RuleValidationError(code: .actionNotAllowedAtCompletion, field: .action(index: i))
        }
        if actions.contains(where: { $0.kind.isConnectOnly }) {
            let allowed: Set<ConditionField> = [.allSessions, .url, .scheme, .host, .port, .clientIP, .clientApp]
            guard conditions.judgmentPoint == .connect, conditions.rows.allSatisfy({ allowed.contains($0.field) }) else {
                throw RuleValidationError(code: .connectActionCondition, field: .conditions)
            }
            if let i = actions.firstIndex(where: { !$0.kind.canRunAtConnect }) {
                throw RuleValidationError(code: .connectActionMixed, field: .action(index: i))
            }
        }
    }

    public func preparePatterns(in cache: PatternCache = .shared) {
        for row in conditions.rows {
            row.legacyMatcher?.preparePatterns(in: cache)
            if case .current = row.evaluationPath, row.op == .regex, !row.isLegacyNeverMatching, row.field != .magicString {
                try? cache.prepareRegex(row.value, mode: .find, caseInsensitive: !row.caseSensitive)
            }
            if row.field == .magicString, let pat = MagicStringCondition.parse(row.value)?.regexPattern {
                try? cache.prepareRegex(pat, mode: .find, caseInsensitive: true)
            }
        }
        for action in actions {
            if case .rewriteBody(_, let rw) = action.kind, rw.usesPattern { try? cache.prepareBodyPattern(rw) }
        }
        for r in editRegexes { try? cache.prepareRegex(r.pattern, mode: .find, caseInsensitive: r.caseInsensitive) }
    }

    var editRegexes: [EditRegex] {
        actions.flatMap { action -> [EditRegex] in
            switch action.kind {
            case .modifyURL(let e) where e.mode == .regex: [EditRegex(pattern: e.find, caseInsensitive: !e.caseSensitive)]
            case .modifyQuery(let e): e.operations.compactMap(\.kvOp.editRegex)
            case .editCookies(_, let ops): ops.compactMap(\.kvOp.editRegex)
            case .editHeaders(_, let ops): ops.compactMap(\.kvOp.editRegex)
            default: []
            }
        }
    }
}

extension RuleSnapshot {
    public func validateStructure(limits: RulesLimits, enforcingRuleCount: Bool = true) throws {
        func fail(_ code: RuleValidationError.Code) -> RuleValidationError { RuleValidationError(code: code, field: .group) }
        if enforcingRuleCount, rules.count > limits.ruleCount { throw fail(.tooManyRules) }
        var groupsByID: [UUID: RuleGroup] = [:]
        for g in groups { guard groupsByID.updateValue(g, forKey: g.id) == nil else { throw fail(.duplicateID) } }
        var ruleIDs = Set<UUID>()
        for r in rules {
            guard ruleIDs.insert(r.id).inserted else { throw fail(.duplicateID) }
            if let gid = r.groupID, groupsByID[gid] == nil { throw fail(.unknownGroup) }
        }
        var depths: [UUID: Int] = [:]
        for group in groups {
            var chain: [RuleGroup] = [], visited = Set<UUID>(), depth = 0, cur: RuleGroup? = group
            while let g = cur {
                if let known = depths[g.id] {
                    depth = known
                    break
                }
                guard visited.insert(g.id).inserted else { throw fail(.groupCycle) }
                chain.append(g)
                if let pid = g.parentID {
                    guard let parent = groupsByID[pid] else { throw fail(.unknownGroup) }
                    cur = parent
                } else { cur = nil }
            }
            for g in chain.reversed() {
                depth += 1
                depths[g.id] = depth
                if depth > limits.groupDepth { throw fail(.groupTooDeep) }
            }
        }
    }
}

public enum ActionExecutionWarning: Sendable, Equatable, Hashable, CaseIterable {
    case requestActionVisibleOnly, matchPointUncertain, requestActionAfterResponseAction
    case noDecryptNeedsSimpleConditions, multipleManualResponses, afterFinalAction
    public var isError: Bool { self == .afterFinalAction }
}

public enum RuleValidation {
    public static func executionWarnings(_ rule: Rule) -> [Int: [ActionExecutionWarning]] {
        let recordOnly = rule.conditions.judgmentPoint >= .response, actions = rule.actions.map { $0.expandingMagicString() }
        let allowNoDecrypt = rule.conditions.rows.allSatisfy {
            [.allSessions, .url, .host, .scheme, .clientIP].contains($0.field) || ($0.field == .clientApp && ($0.name ?? "").isEmpty)
        }
        func isReqSide(_ a: RuleAction) -> Bool { a.kind.direction == .request && !a.kind.isAnnotation }
        var found: [Int: Set<ActionExecutionWarning>] = [:], ended = false, seenResp = false, manualCount = 0
        for (i, action) in actions.enumerated() {
            if ended { found[i, default: []].insert(.afterFinalAction) }
            if recordOnly, isReqSide(action) { found[i, default: []].insert(.requestActionVisibleOnly) }
            if !recordOnly, isReqSide(action), seenResp { found[i, default: []].insert(.requestActionAfterResponseAction) }
            if action.kind.direction == .response { seenResp = true }
            if case .returnHandwritten = action.kind {
                manualCount += 1
                if manualCount > 1 { found[i, default: []].insert(.multipleManualResponses) }
            }
            if case .noDecrypt = action.kind, !allowNoDecrypt { found[i, default: []].insert(.noDecryptNeedsSimpleConditions) }
            if action.isFinalEffective, !(recordOnly && isReqSide(action)) { ended = true }
        }
        for (i, set) in found where set.contains(.noDecryptNeedsSimpleConditions) { found[i]?.remove(.requestActionVisibleOnly) }
        return found.mapValues { set in ActionExecutionWarning.allCases.filter(set.contains) }
    }
}
