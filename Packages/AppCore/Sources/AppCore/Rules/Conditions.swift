import FlowStore
import Foundation
import Localization
import RulesEngine
import os

public enum ConditionDirection: Equatable, Sendable {
    case request, response, both
    public var symbolName: String {
        switch self {
        case .request: "arrow.up.right.circle"
        case .response: "arrow.down.left.circle"
        case .both: "arrow.up.left.and.arrow.down.right.circle"
        }
    }
    public var token: ShellStyle.Token { self == .request ? .request : (self == .response ? .response : .success) }
    public func title(localizer: Localizer = L10n.localizer) -> String { localizer.string("rules.side.\(self)") }
}

public struct ConditionMenuEntry: Equatable, Sendable {
    public var field: ConditionField
    public var direction: ConditionDirection
    public var isDeprecated: Bool
}

public enum ConditionFieldSectionKind: Equatable, Sendable {
    case request, response, other
    public func title(localizer: Localizer = L10n.localizer) -> String { localizer.string("rules.fieldSection.\(self)") }
}

public struct ConditionMenuSection: Equatable, Sendable {
    public var kind: ConditionFieldSectionKind
    public var entries: [ConditionMenuEntry]
}

public enum ConditionFieldCatalog {
    public static let deprecatedFields: [ConditionField] = [.sessionState, .cookie, .tlsVersion]
    private static let responseFields: Set<ConditionField> = [
        .appProtocol, .statusCode, .upstreamHTTPVersion, .responseBody, .responseHeader, .responseCookie,
        .responseBodySize, .durationMs, .remoteIP, .certificate, .upstreamTLSVersion,
    ]
    private static let bothFields: Set<ConditionField> = [.sessionState, .cookie, .tlsVersion, .comment, .rulesModified, .magicString]
    private static let rawGroups: [[ConditionField]] = [
        [.allSessions], [.url, .host, .path, .scheme], [.method, .appProtocol, .statusCode, .sessionState],
        [.clientHTTPVersion, .upstreamHTTPVersion], [.requestBody, .responseBody], [.requestHeader, .responseHeader],
        [.requestCookie, .responseCookie, .cookie], [.requestBodySize, .responseBodySize],
        [.requestDate, .requestTime, .durationMs], [.clientIP, .remoteIP], [.certificate],
        [.clientTLSVersion, .upstreamTLSVersion, .tlsVersion], [.clientApp], [.comment, .rulesModified], [.magicString],
    ]
    public static let menuGroups: [[ConditionMenuEntry]] = rawGroups.map {
        $0.map { ConditionMenuEntry(field: $0, direction: direction(of: $0), isDeprecated: deprecatedFields.contains($0)) }
    }
    public static let menuSections: [ConditionMenuSection] = {
        let map = Dictionary(uniqueKeysWithValues: menuGroups.joined().map { ($0.field, $0) })
        let spec: [(ConditionFieldSectionKind, [ConditionField])] = [
            (.request, [.url, .host, .path, .scheme, .method, .requestHeader, .requestCookie, .requestBody, .requestBodySize, .clientHTTPVersion, .clientTLSVersion, .clientIP, .requestDate, .requestTime, .clientApp]),
            (.response, [.statusCode, .appProtocol, .responseHeader, .responseCookie, .responseBody, .responseBodySize, .upstreamHTTPVersion, .upstreamTLSVersion, .remoteIP, .durationMs, .certificate]),
            (.other, [.allSessions, .comment, .magicString, .sessionState, .tlsVersion, .cookie, .rulesModified]),
        ]
        return spec.map { ConditionMenuSection(kind: $0.0, entries: $0.1.compactMap { map[$0] }) }
    }()
    public static var menuFields: [ConditionField] { rawGroups.flatMap { $0 } }
    public static func direction(of field: ConditionField) -> ConditionDirection { responseFields.contains(field) ? .response : (bothFields.contains(field) ? .both : .request) }
    public static func isDeprecated(_ field: ConditionField) -> Bool { deprecatedFields.contains(field) }
    public static func isLegacyOnly(field: ConditionField, name: String?) -> Bool {
        switch field {
        case .port, .queryString, .queryParam, .pathAndQuery: true
        case .clientApp: !(name?.isEmpty ?? true)
        case .certificate: name.map { !$0.isEmpty && CertificateField(conditionKey: $0) == nil } ?? false
        default: false
        }
    }
    public static func certificateField(name: String?) -> CertificateField? {
        guard let name, !name.isEmpty else { return CertificateField.default }
        return CertificateField(conditionKey: name)
    }
    public static func operatorGroups(field: ConditionField, name: String?) -> [[ConditionOperator]] {
        guard field == .certificate else { return ConditionOperator.fiddlerOperators(for: field, name: name) }
        guard let sub = certificateField(name: name) else { return ConditionOperator.fiddlerOperators(for: .url, name: nil) }
        return switch sub.valueKind {
        case .validity: [CertificateValidity.operators]
        case .number: ConditionOperator.fiddlerOperators(for: .statusCode, name: nil)
        case .date: ConditionOperator.fiddlerOperators(for: .requestDate, name: nil)
        case .text: ConditionOperator.fiddlerOperators(for: .url, name: nil)
        }
    }
    public static func defaultOperator(field: ConditionField, name: String?) -> ConditionOperator {
        guard field == .certificate else { return ConditionOperator.defaultOperator(for: field, name: name) }
        guard let sub = certificateField(name: name) else { return .contains }
        return switch sub.valueKind {
        case .validity: CertificateValidity.valid.op
        case .number, .date: .equals
        case .text: .contains
        }
    }
    public static func isLegacyOperator(_ op: ConditionOperator, field: ConditionField, name: String?) -> Bool {
        let current = operatorGroups(field: field, name: name).joined()
        return !current.isEmpty && !current.contains(op)
    }
    public static func takesValue(_ op: ConditionOperator) -> Bool { op != .isEmpty && op != .isNotEmpty && op != .exists && op != .doesNotExist }
    public static func showsValue(field: ConditionField, name: String?, op: ConditionOperator) -> Bool {
        if field == .allSessions || (field == .certificate && certificateField(name: name)?.valueKind == .validity) { return false }
        return field == .magicString || takesValue(op)
    }
    public static func deprecatedFields(in rows: [ConditionRow]) -> [ConditionField] {
        var found: [ConditionField] = []
        for row in rows where isDeprecated(row.field) && !found.contains(row.field) { found.append(row.field) }
        return found
    }
}

public enum CertificateValidity {
    public struct Choice: Equatable, Sendable {
        public var op: ConditionOperator
        public var value: String
        public var isValid: Bool
    }
    public static let valid = Choice(op: .equals, value: "valid", isValid: true)
    public static let invalid = Choice(op: .equals, value: "invalid", isValid: false)
    public static var operators: [ConditionOperator] { [valid.op] }
    public static var choices: [Choice] { [valid, invalid] }
    public static func encode(valid isValid: Bool) -> (op: ConditionOperator, value: String) { isValid ? (valid.op, valid.value) : (invalid.op, invalid.value) }
    public static func decode(op: ConditionOperator, value: String) -> Bool? {
        guard op == .equals else { return nil }
        return value.lowercased() == valid.value ? true : (value.lowercased() == invalid.value ? false : nil)
    }
    public static func title(valid isValid: Bool, localizer: Localizer = L10n.localizer) -> String { localizer.string(isValid ? "rules.editor3.cert.valid" : "rules.editor3.cert.invalid") }
    public static func title(op: ConditionOperator, value: String, localizer: Localizer = L10n.localizer) -> String? {
        decode(op: op, value: value).map { title(valid: $0, localizer: localizer) }
    }
}

public enum CertificateFieldPresentation {
    public static let menuGroups: [[CertificateField]] = {
        let groups = Dictionary(grouping: CertificateField.allCases, by: \.group)
        return groups.keys.sorted().map { groups[$0] ?? [] }
    }()
    public static func title(_ field: CertificateField, localizer: Localizer = L10n.localizer) -> String { localizer.string("rules.condition.certField.\(field.rawValue)") }
    public static func legacyTitle(_ key: LegacyCertificateKey, localizer: Localizer = L10n.localizer) -> String { localizer.string("rules.condition.certificate.\(key.rawValue)") }
    public static func title(key: String?, localizer: Localizer = L10n.localizer) -> String {
        guard let key, !key.isEmpty else { return title(.default, localizer: localizer) }
        if let field = CertificateField(conditionKey: key) { return title(field, localizer: localizer) }
        return LegacyCertificateKey(conditionKey: key).map { legacyTitle($0, localizer: localizer) } ?? key
    }
}

public enum ConditionDate {
    private static func calendar(_ timeZone: TimeZone) -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        return cal
    }
    public static func string(from date: Date, timeZone: TimeZone = .current) -> String {
        let p = calendar(timeZone).dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", p.year ?? 0, p.month ?? 0, p.day ?? 0)
    }
    public static func date(from stored: String, timeZone: TimeZone = .current) -> Date? {
        let p = stored.split(separator: "-", omittingEmptySubsequences: false)
        guard p.count == 3, p[0].count == 4, p[1].count == 2, p[2].count == 2, let y = Int(p[0]), let m = Int(p[1]), let d = Int(p[2]) else { return nil }
        let cal = calendar(timeZone)
        guard let date = cal.date(from: DateComponents(year: y, month: m, day: d)) else { return nil }
        let back = cal.dateComponents([.year, .month, .day], from: date)
        return back.year == y && back.month == m && back.day == d ? date : nil
    }
    public static func display(_ stored: String) -> String? {
        let p = stored.split(separator: "-", omittingEmptySubsequences: false)
        return p.count == 3 && date(from: stored) != nil ? "\(p[1])/\(p[2])/\(p[0])" : nil
    }
}

public enum ConditionEditorPresentation {
    public static func title(_ group: ConditionFieldGroup, localizer: Localizer = L10n.localizer) -> String { localizer.string("rules.fieldGroup.\(group)") }
    public static func title(_ side: ConditionSide, localizer: Localizer = L10n.localizer) -> String { localizer.string("rules.side.\(side)") }
    public static func title(_ point: EvaluationPoint, localizer: Localizer = L10n.localizer) -> String { localizer.string("rules.judgment.\(point)") }
    public static func title(_ mode: ConditionGroup.Mode, localizer: Localizer = L10n.localizer) -> String { localizer.string("rules.editor2.mode.\(mode.rawValue)") }
    public static func title(specific: Bool, localizer: Localizer = L10n.localizer) -> String {
        localizer.string(specific ? "rules.editor2.occurrence.choice.specific" : "rules.editor2.occurrence.choice.any")
    }
}

public struct ConditionOperatorItem: Equatable, Sendable {
    public var op: ConditionOperator
    public var title: String
    public var isLegacy: Bool
    public var value: String? = nil
}

public enum ConditionOperatorControl: Equatable, Sendable {
    case none, fixed(String), menu([[ConditionOperatorItem]])
    public var items: [ConditionOperatorItem] { if case .menu(let groups) = self { groups.flatMap { $0 } } else { [] } }
}

public enum ConditionValueControl: Equatable, Sendable {
    case none, text(suggestions: Bool), dropdown([ConditionChoice]), groupedDropdown([[ConditionChoice]]), date
}

public enum ConditionKeyControl: Equatable, Sendable {
    case none, autocomplete(placeholder: String, showsCase: Bool), certificate(groups: [[ConditionChoice]], legacy: ConditionChoice?)
    case choices([ConditionChoice]), text(placeholder: String)
}

public struct ConditionRowDescriptor: Equatable, Sendable {
    public var field: ConditionField
    public var operatorControl: ConditionOperatorControl
    public var defaultOperator: ConditionOperator?
    public var keyControl: ConditionKeyControl
    public var valueControl: ConditionValueControl
    public var showsValueCase: Bool
    public var placeholder: String?
    public var isLegacyField: Bool
    public var showsValue: Bool { valueControl != .none }
    public var showsKeyCase: Bool { if case .autocomplete(_, let shows) = keyControl { shows } else { false } }
    public init(field: ConditionField, name: String? = nil, op: ConditionOperator? = nil, value: String = "", localizer: Localizer = L10n.localizer) {
        self.field = field
        let name = name?.nilIfEmpty
        isLegacyField = ConditionFieldCatalog.isLegacyOnly(field: field, name: name)
        defaultOperator = field == .allSessions ? nil : ConditionFieldCatalog.defaultOperator(field: field, name: name)
        operatorControl = Self.operatorControl(field: field, name: name, op: op, localizer: localizer)
        keyControl = Self.keyControl(field: field, name: name, localizer: localizer)
        let effectiveOp = op ?? ConditionFieldCatalog.defaultOperator(field: field, name: name)
        let shows = ConditionFieldCatalog.showsValue(field: field, name: name, op: effectiveOp)
        valueControl = shows ? Self.valueControl(field: field, name: name, op: effectiveOp, value: value, localizer: localizer) : .none
        showsValueCase = shows && Self.valueHasCase(field: field, name: name)
        placeholder = shows ? Self.placeholder(field: field, name: name, localizer: localizer) : nil
    }
    static func isFixedIs(_ field: ConditionField) -> Bool { field == .scheme || field == .appProtocol || field == .sessionState || field == .rulesModified }
    private static func operatorControl(field: ConditionField, name: String?, op: ConditionOperator?, localizer: Localizer) -> ConditionOperatorControl {
        let groups = ConditionFieldCatalog.operatorGroups(field: field, name: name)
        if groups.isEmpty { return .none }
        if isFixedIs(field), op == nil || op == .equals { return .fixed(localizer.string("rules.editor3.operator.is")) }
        if field == .certificate, ConditionFieldCatalog.certificateField(name: name)?.valueKind == .validity {
            return .menu([CertificateValidity.choices.map { ConditionOperatorItem(op: $0.op, title: CertificateValidity.title(valid: $0.isValid, localizer: localizer), isLegacy: false, value: $0.value) }])
        }
        var menu = groups.map { $0.map { ConditionOperatorItem(op: $0, title: ConditionPresentation.operatorTitle($0, localizer: localizer), isLegacy: false) } }
        if let op, !groups.joined().contains(op) {
            menu.append([ConditionOperatorItem(op: op, title: ConditionPresentation.operatorTitle(op, localizer: localizer), isLegacy: true)])
        }
        return .menu(menu)
    }
    private static func keyControl(field: ConditionField, name: String?, localizer: Localizer) -> ConditionKeyControl {
        switch field {
        case .requestHeader, .responseHeader: .autocomplete(placeholder: localizer.string("rules.editor3.key.anyHeader"), showsCase: true)
        case .requestCookie, .responseCookie, .cookie: .autocomplete(placeholder: localizer.string("rules.editor3.key.anyCookie"), showsCase: true)
        case .certificate:
            .certificate(
                groups: CertificateFieldPresentation.menuGroups.map { $0.map { ConditionChoice(value: $0.rawValue, title: CertificateFieldPresentation.title($0, localizer: localizer)) } },
                legacy: name.flatMap { n in CertificateField(conditionKey: n) == nil ? ConditionChoice(value: n, title: CertificateFieldPresentation.title(key: n, localizer: localizer), isLegacy: true) : nil })
        case .clientApp where name != nil:
            .choices((ConditionField.allowedNames(for: .clientApp) ?? []).map { ConditionChoice(value: $0, title: ConditionRowPresentation.nameTitle(field: .clientApp, name: $0, localizer: localizer), isLegacy: true) })
        case .queryParam: .text(placeholder: localizer.string("rules.editor2.row.name"))
        default: .none
        }
    }
    private static func valueControl(field: ConditionField, name: String?, op: ConditionOperator, value: String, localizer: Localizer) -> ConditionValueControl {
        func ch(_ v: String, _ t: String, legacy: Bool = false) -> ConditionChoice { ConditionChoice(value: v, title: t, isLegacy: legacy) }
        switch field {
        case .allSessions: return .none
        case .scheme: return .dropdown([ch("https", localizer.string("rules.editor3.scheme.https")), ch("http", localizer.string("rules.editor3.scheme.http"))])
        case .appProtocol:
            func t(_ v: String) -> String { ConditionPresentation.valueTitle(field: .appProtocol, name: nil, value: v, localizer: localizer) }
            return .groupedDropdown([[ch("http", t("http"))], ["websocket", "rpc", "grpc", "sse", "socketio"].map { ch($0, t($0)) }])
        case .sessionState:
            var options = ["opened", "closed", "paused"].map { ch($0, ConditionPresentation.valueTitle(field: .sessionState, name: nil, value: $0, localizer: localizer)) }
            let lowered = value.lowercased()
            if ConditionField.legacySessionStates.contains(lowered) {
                options.append(ch(lowered, ConditionPresentation.valueTitle(field: .sessionState, name: nil, value: lowered, localizer: localizer), legacy: true))
            }
            return .dropdown(options)
        case .rulesModified: return .dropdown([ch("true", localizer.string("rules.condition.bool.true")), ch("false", localizer.string("rules.condition.bool.false"))])
        case .requestDate: return .date
        case .certificate:
            return switch ConditionFieldCatalog.certificateField(name: name)?.valueKind {
            case .validity: .none
            case .date: .date
            default: .text(suggestions: false)
            }
        case .requestBody, .responseBody, .magicString: return .text(suggestions: false)
        default: return .text(suggestions: op != .regex)
        }
    }
    private static func valueHasCase(field: ConditionField, name: String?) -> Bool {
        switch field {
        case .url, .host, .path, .method, .clientHTTPVersion, .upstreamHTTPVersion, .requestBody, .responseBody,
            .requestHeader, .responseHeader, .requestCookie, .responseCookie, .cookie, .clientTLSVersion, .upstreamTLSVersion, .clientApp, .comment: true
        case .certificate: ConditionFieldCatalog.certificateField(name: name).map { $0.valueKind == .text } ?? true
        default: false
        }
    }
    private static func placeholder(field: ConditionField, name: String?, localizer: Localizer) -> String? {
        switch field {
        case .allSessions, .scheme, .appProtocol, .sessionState, .rulesModified: nil
        case .url: localizer.string("rules.editor3.placeholder.url")
        case .requestHeader, .responseHeader: localizer.string("rules.editor3.placeholder.headerValue")
        case .requestDate: localizer.string("rules.editor3.placeholder.date")
        case .certificate: localizer.string(ConditionFieldCatalog.certificateField(name: name)?.valueKind == .date ? "rules.editor3.placeholder.date" : "rules.editor3.placeholder.value")
        default: localizer.string("rules.editor3.placeholder.value")
        }
    }
}

public struct ConditionRowDraft: Identifiable, Equatable, Sendable {
    public var id: UUID
    public private(set) var field: ConditionField
    public var name: String
    public private(set) var op: ConditionOperator
    public var value: String
    public var caseSensitive: Bool
    public private(set) var storedNameCaseSensitive: Bool?
    public var nameCaseSensitive: Bool {
        get { storedNameCaseSensitive ?? field.legacyNameCaseSensitive }
        set { storedNameCaseSensitive = newValue }
    }
    public init(row: ConditionRow) {
        (id, field, name, caseSensitive, storedNameCaseSensitive) = (UUID(), row.field, row.name ?? "", row.caseSensitive, row.nameCaseSensitive)
        (op, value) = Self.migrated(row)
    }
    private static func migrated(_ row: ConditionRow) -> (op: ConditionOperator, value: String) {
        guard row.field == .clientHTTPVersion || row.field == .upstreamHTTPVersion else { return (row.op, row.value) }
        return switch (row.value.lowercased(), row.op) {
        case ("h1", .equals): (.startsWith, "HTTP/1.")
        case ("h1", .notEquals): (.notContains, "HTTP/1.")
        case ("h1", .contains), ("h1", .startsWith), ("h1", .notContains): (row.op, "HTTP/1.")
        case ("h1", .regex): (.regex, #"^HTTP/1\."#)
        case ("h1", _): (row.op, "HTTP/1.1")
        case ("h2", _): (row.op, "HTTP/2")
        default: (row.op, row.value)
        }
    }
    public var row: ConditionRow { ConditionRow(field: field, name: name.nilIfEmpty, op: op, value: value, caseSensitive: caseSensitive, nameCaseSensitive: storedNameCaseSensitive) }
    public func descriptor(localizer: Localizer = L10n.localizer) -> ConditionRowDescriptor { ConditionRowDescriptor(field: field, name: name.nilIfEmpty, op: op, value: value, localizer: localizer) }
    public var isLegacyShape: Bool { field.isLegacyField && op.isLegacyOnly }
    public var isLegacyField: Bool { ConditionFieldCatalog.isLegacyOnly(field: field, name: name.nilIfEmpty) }
    public var isLegacyOperator: Bool { ConditionFieldCatalog.isLegacyOperator(op, field: field, name: name.nilIfEmpty) }
    public var isLegacyValue: Bool { field == .sessionState && ConditionField.legacySessionStates.contains(value.lowercased()) }
    public var isLegacy: Bool { isLegacyField || isLegacyOperator || isLegacyValue }
    public var showsValue: Bool { ConditionFieldCatalog.showsValue(field: field, name: name.nilIfEmpty, op: op) }
    public func date(timeZone: TimeZone = .current) -> Date? { ConditionDate.date(from: value, timeZone: timeZone) }
    public mutating func setDate(_ date: Date, timeZone: TimeZone = .current) { value = ConditionDate.string(from: date, timeZone: timeZone) }
    public mutating func setField(_ newField: ConditionField) {
        (field, name) = (newField, newField == .certificate ? CertificateField.default.rawValue : "")
        op = ConditionFieldCatalog.defaultOperator(field: newField, name: name.nilIfEmpty)
        value = switch newField {
        case .scheme: "https"
        case .appProtocol: "http"
        case .sessionState: "opened"
        case .rulesModified: "true"
        default: ""
        }
        (caseSensitive, storedNameCaseSensitive) = (false, newField.hasKeyCaseOption ? false : nil)
    }
    public mutating func setName(_ newName: String) {
        let (before, beforeCert) = (field.valueKind(name: name.nilIfEmpty), ConditionFieldCatalog.certificateField(name: name.nilIfEmpty)?.valueKind)
        name = newName
        if field == .certificate {
            let after = ConditionFieldCatalog.certificateField(name: name.nilIfEmpty)?.valueKind
            guard after != beforeCert || !ConditionFieldCatalog.operatorGroups(field: field, name: name.nilIfEmpty).joined().contains(op) else { return }
            op = ConditionFieldCatalog.defaultOperator(field: field, name: name.nilIfEmpty)
            if after != beforeCert { value = after == .validity ? CertificateValidity.valid.value : "" }
            return
        }
        guard field.valueKind(name: name.nilIfEmpty) != before else { return }
        let operators = ConditionOperator.allowed(for: field, name: name.nilIfEmpty)
        if !operators.contains(op), let first = operators.first { op = first }
        value = ""
    }
    public mutating func setCertificateValidity(valid: Bool) { (op, value) = CertificateValidity.encode(valid: valid) }
    public mutating func setOperator(_ newOperator: ConditionOperator) {
        op = newOperator
        if !ConditionFieldCatalog.takesValue(newOperator) { value = "" }
    }
    public func isSelected(_ item: ConditionOperatorItem) -> Bool { item.value.map { op == item.op && value.lowercased() == $0 } ?? (op == item.op) }
    public mutating func select(_ item: ConditionOperatorItem) {
        if let v = item.value, let valid = CertificateValidity.decode(op: item.op, value: v) { setCertificateValidity(valid: valid) } else { setOperator(item.op) }
    }
}

public struct ConditionsDraft: Equatable, Sendable {
    public static let groupIssueID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    public var mode: ConditionGroup.Mode
    public var occurrence: OccurrenceDraft
    public var rows: [ConditionRowDraft]
    public init(group: ConditionGroup = ConditionGroup()) {
        (mode, occurrence, rows) = (group.mode, OccurrenceDraft(group.occurrence), group.rows.map(ConditionRowDraft.init(row:)))
    }
    public var canRemoveRows: Bool { rows.count > 1 }
    public var deprecatedFields: [ConditionField] { ConditionFieldCatalog.deprecatedFields(in: rows.map(\.row)) }
    public var judgmentPoint: EvaluationPoint { ConditionGroup(mode: mode, rows: rows.map(\.row)).judgmentPoint }
    public mutating func addRow(after id: UUID? = nil) {
        let index = id.flatMap { target in rows.firstIndex { $0.id == target }.map { $0 + 1 } } ?? rows.endIndex
        rows.insert(ConditionRowDraft(row: ConditionRow(field: .url, op: .contains)), at: index)
    }
    public mutating func removeRow(_ id: UUID) { if rows.count > 1 { rows.removeAll { $0.id == id } } }
    public func conditionGroup(limits: RulesLimits = RulesLimits()) -> ConditionGroup? {
        guard rows.count <= limits.ruleConditionRows, let parsed = occurrence.occurrence else { return nil }
        for (i, row) in rows.enumerated() where row.row.validationIssue(limits: limits, index: i) != nil { return nil }
        return ConditionGroup(mode: mode, occurrence: parsed, rows: rows.map(\.row))
    }
    public func validate(limits: RulesLimits) -> [UUID: RuleDraftIssue] {
        var issues: [UUID: RuleDraftIssue] = rows.count > limits.ruleConditionRows ? [Self.groupIssueID: .tooManyConditions] : [:]
        for (i, row) in rows.enumerated() {
            if let error = row.row.validationIssue(limits: limits, index: i) { issues[row.id] = RuleDraftIssue(documentError: error) }
        }
        return issues
    }
    public func occurrenceIssue() -> RuleDraftIssue? { occurrence.issue }
    public func deprecationText(localizer: Localizer = L10n.localizer) -> String? { ConditionGroupPresentation.deprecationText(for: deprecatedFields, localizer: localizer) }
    public func executionLine(localizer: Localizer = L10n.localizer) -> ConditionExecutionLine {
        ConditionGroupPresentation.executionLine(phase: ConditionGroupPresentation.phase(fields: rows.map(\.row.field), mode: mode), localizer: localizer)
    }
}

public enum ConditionPresentation {
    public static func fieldTitle(_ field: ConditionField, localizer: Localizer = L10n.localizer) -> String { localizer.string("rules.condition.field.\(field.rawValue)") }
    public static func operatorTitle(_ op: ConditionOperator, localizer: Localizer = L10n.localizer) -> String { localizer.string("rules.condition.op.\(op.rawValue)") }
    public static func rowSummary(_ row: ConditionRow, localizer: Localizer = L10n.localizer) -> String {
        let (field, key) = (fieldTitle(row.field, localizer: localizer), row.name?.nilIfEmpty)
        if row.field == .allSessions { return field }
        if row.field == .rulesModified, row.op == .equals {
            return localizer.format("rules.conditionSummary.rowYesNo", arguments: [field, valueText(row, name: nil, localizer: localizer)])
        }
        let value = valueText(row, name: key, localizer: localizer)
        if row.field == .magicString { return localizer.format("rules.conditionSummary.rowNoValue", arguments: [field, value]) }
        let (name, op) = (keyText(row, key: key, localizer: localizer), comparisonText(row, key: key, localizer: localizer))
        return switch (name, !ConditionFieldCatalog.showsValue(field: row.field, name: key, op: row.op)) {
        case (let name?, true): localizer.format("rules.conditionSummary.rowNamedNoValue", arguments: [field, name, op])
        case (let name?, false): localizer.format("rules.conditionSummary.rowNamed", arguments: [field, name, op, value])
        case (nil, true): localizer.format("rules.conditionSummary.rowNoValue", arguments: [field, op])
        case (nil, false): localizer.format("rules.conditionSummary.row", arguments: [field, op, value])
        }
    }
    public static func summary(_ group: ConditionGroup, localizer: Localizer = L10n.localizer) -> String {
        guard !group.rows.isEmpty else { return fieldTitle(.allSessions, localizer: localizer) }
        let rows = group.rows.map { rowSummary($0, localizer: localizer) }.joined(separator: localizer.string("rules.conditionSummary.separator"))
        return switch group.mode {
        case .all: group.rows.count == 1 ? rows : localizer.format("rules.conditionSummary.mode.all", arguments: [rows])
        case .any: group.rows.count == 1 ? rows : localizer.format("rules.conditionSummary.mode.any", arguments: [rows])
        case .none: localizer.format("rules.conditionSummary.mode.none", arguments: [rows])
        }
    }
    public static func valueTitle(field: ConditionField, name: String?, value: String, localizer: Localizer = L10n.localizer) -> String {
        valueText(ConditionRow(field: field, name: name, op: .equals, value: value), name: name, localizer: localizer)
    }
    private static func keyText(_ row: ConditionRow, key: String?, localizer: Localizer) -> String? {
        switch row.field {
        case .requestHeader, .responseHeader: key ?? localizer.string("rules.editor3.key.anyHeader")
        case .requestCookie, .responseCookie, .cookie: key ?? localizer.string("rules.editor3.key.anyCookie")
        case .certificate: CertificateFieldPresentation.title(key: key, localizer: localizer)
        case .clientApp: key.map { ConditionRowPresentation.nameTitle(field: .clientApp, name: $0, localizer: localizer) }
        default: key
        }
    }
    private static func comparisonText(_ row: ConditionRow, key: String?, localizer: Localizer) -> String {
        if row.field == .certificate, ConditionFieldCatalog.certificateField(name: key)?.valueKind == .validity,
            let title = CertificateValidity.title(op: row.op, value: row.value, localizer: localizer)
        {
            return title
        }
        return row.op == .equals && ConditionRowDescriptor.isFixedIs(row.field) ? localizer.string("rules.editor3.operator.is") : operatorTitle(row.op, localizer: localizer)
    }
    private static func valueText(_ row: ConditionRow, name: String?, localizer: Localizer) -> String {
        switch row.field.valueKind(name: name) {
        case .bool: return row.value == "true" || row.value == "false" ? localizer.string("rules.condition.bool.\(row.value)") : row.value
        case .date: return ConditionDate.display(row.value) ?? row.value
        case .choice:
            let l = row.value.lowercased()
            return switch (row.field, l) {
            case (.scheme, "https"), (.scheme, "http"): localizer.string("rules.editor3.scheme.\(l)")
            case (.sessionState, "completed"), (.sessionState, "failed"), (.sessionState, "tunnel"), (.sessionState, "opened"), (.sessionState, "closed"), (.sessionState, "paused"): localizer.string("rules.condition.state.\(l)")
            case (.appProtocol, "rpc"), (.appProtocol, "http"), (.appProtocol, "websocket"), (.appProtocol, "grpc"), (.appProtocol, "socketio"), (.appProtocol, "sse"): localizer.string("rules.condition.appProtocol.\(l)")
            default: row.value
            }
        default: return row.field == .certificate && ConditionFieldCatalog.certificateField(name: name)?.valueKind == .date ? (ConditionDate.display(row.value) ?? row.value) : row.value
        }
    }
}

public enum MatchCountTone: Equatable, Sendable { case failure, secondary }
public struct ConditionMatchCountLine: Equatable, Sendable {
    public var text: String
    public var count: Int
    public var tone: MatchCountTone
    public var showsViewLink: Bool
}
public struct ConditionExecutionLine: Equatable, Sendable {
    public var text: String
    public var direction: ConditionDirection
}

public enum ConditionGroupPresentation {
    public enum Phase: Equatable, Sendable { case request, response, either }
    public static func executionLine(point: EvaluationPoint, localizer: Localizer = L10n.localizer) -> ConditionExecutionLine {
        ConditionExecutionLine(text: localizer.string("rules.builder.matchedAt.\(point)"), direction: point == .response ? .response : (point == .completion ? .both : .request))
    }
    public static func phase(fields: [ConditionField], mode: ConditionGroup.Mode) -> Phase {
        let dirs = Set(fields.map(ConditionFieldCatalog.direction(of:)))
        if dirs.contains(.both) || (dirs.contains(.request) && dirs.contains(.response) && mode == .any) { return .either }
        return dirs.contains(.response) ? .response : .request
    }
    public static func executionLine(phase: Phase, localizer: Localizer = L10n.localizer) -> ConditionExecutionLine {
        phase == .either ? eitherPhaseLine(localizer: localizer) : executionLine(point: phase == .response ? .response : .request, localizer: localizer)
    }
    public static func eitherPhaseLine(localizer: Localizer = L10n.localizer) -> ConditionExecutionLine {
        ConditionExecutionLine(text: localizer.string("rules.builder.matchedAt.either"), direction: .both)
    }
    public static func matchCountLine(count: Int?, groupIsValid: Bool = true, localizer: Localizer = L10n.localizer) -> ConditionMatchCountLine? {
        guard let known = groupIsValid ? count : 0 else { return nil }
        return ConditionMatchCountLine(text: localizer.format("rules.editor3.groupMatchCount", arguments: [known]), count: known, tone: known == 0 ? .failure : .secondary, showsViewLink: known > 0)
    }
    public static func deprecationText(for fields: [ConditionField], localizer: Localizer = L10n.localizer) -> String? {
        var unique: [ConditionField] = []
        for field in fields where !unique.contains(field) { unique.append(field) }
        let names = unique.map { ConditionPresentation.fieldTitle($0, localizer: localizer) }
        guard !names.isEmpty else { return nil }
        if names.count == 1 { return localizer.format("rules.editor3.deprecation.single", arguments: [names[0]]) }
        let head = names.dropLast().joined(separator: localizer.string("rules.editor3.list.separator"))
        return localizer.format("rules.editor3.deprecation.multiple", arguments: [localizer.format("rules.editor3.list.lastJoiner", arguments: [head, names[names.count - 1]])])
    }
}

public enum ConditionSuggestions {
    public enum Role: Sendable, Equatable { case names, values }
    public static func values(field: ConditionField, name: String?, role: Role = .names, in flows: [Flow], limit: Int) -> [String] {
        guard limit > 0 else { return [] }
        let name = name?.nilIfEmpty
        var counts: [String: (display: String, count: Int, first: Int)] = [:]
        var seen = 0
        func add(_ text: String?, caseInsensitive: Bool = false) {
            guard let text, !text.isEmpty else { return }
            let key = caseInsensitive ? text.lowercased() : text
            if var entry = counts[key] {
                entry.count += 1
                counts[key] = entry
            } else {
                counts[key] = (text, 1, seen)
                seen += 1
            }
        }
        for flow in flows { collect(field, name, role, flow) { add($0, caseInsensitive: $1) } }
        return counts.values.sorted { ($0.count, $1.first) > ($1.count, $0.first) }.prefix(limit).map(\.display)
    }
    public static func matching(_ candidates: [String], typed: String, limit: Int) -> [String] {
        guard limit > 0 else { return [] }
        let needle = typed.lowercased()
        return Array(candidates.filter { $0 != typed && (needle.isEmpty || $0.lowercased().contains(needle)) }.prefix(limit))
    }
    private static func collect(_ field: ConditionField, _ name: String?, _ role: Role, _ flow: Flow, _ emit: (String?, Bool) -> Void) {
        func add(_ text: String?) { emit(text, false) }
        func emitPairs(_ pairs: [(String, String)]) {
            for (k, v) in pairs where !k.isEmpty {
                if let name { if k.caseInsensitiveCompare(name) == .orderedSame { add(v) } }
                else { role == .names ? emit(k, true) : add(v) }
            }
        }
        func cookies(request: Bool, response: Bool) {
            var pairs: [(String, String)] = []
            if request {
                for item in flow.requestHeaders where item.name.caseInsensitiveCompare("Cookie") == .orderedSame {
                    pairs += item.value.split(separator: ";").map(cookiePair)
                }
            }
            if response {
                for item in flow.responseHeaders where item.name.caseInsensitiveCompare("Set-Cookie") == .orderedSame {
                    if let first = item.value.split(separator: ";", maxSplits: 1).first { pairs.append(cookiePair(first)) }
                }
            }
            emitPairs(pairs)
        }
        let query = flow.path.firstIndex(of: "?").map { String(flow.path[flow.path.index(after: $0)...]) }
        switch field {
        case .host: add(flow.host)
        case .method: add(flow.method)
        case .scheme: add(flow.scheme)
        case .port: add(String(flow.port))
        case .statusCode: add(flow.statusCode.map(String.init))
        case .pathAndQuery: add(flow.path)
        case .path: add(flow.path.firstIndex(of: "?").map { String(flow.path[..<$0]) } ?? flow.path)
        case .queryString: add(query)
        case .url: add(HTTPAuthority.origin(scheme: flow.scheme, host: flow.host, port: flow.port, lowercasingScheme: false) + flow.path)
        case .requestCookie: cookies(request: true, response: false)
        case .responseCookie: cookies(request: false, response: true)
        case .cookie: cookies(request: true, response: true)
        case .requestHeader: emitPairs(flow.requestHeaders.map { ($0.name, $0.value) })
        case .responseHeader: emitPairs(flow.responseHeaders.map { ($0.name, $0.value) })
        case .queryParam:
            for pair in (query ?? "").split(separator: "&") {
                let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard let key = parts.first.map(String.init) else { continue }
                if let name { if key == name, parts.count > 1 { add(String(parts[1])) } }
                else if role == .names { add(key) } else if parts.count > 1 { add(String(parts[1])) }
            }
        case .clientApp:
            let val: String? = switch name {
            case "path": flow.client?.executablePath
            case "pid": flow.client.map { String($0.pid) }
            case nil: flow.client.map { "\($0.name):\($0.pid)" }
            default: flow.client?.name
            }
            add(val)
        case .clientIP: add(flow.clientIP)
        case .remoteIP: add(flow.remoteIP)
        case .clientHTTPVersion: add(flow.transport.downstreamRequest?.rawValue)
        case .upstreamHTTPVersion: add((flow.transport.upstreamRequest ?? flow.transport.upstreamResponse)?.rawValue)
        case .clientTLSVersion: add(flow.transport.downstreamTLSVersion)
        case .upstreamTLSVersion: add(flow.transport.upstreamTLSVersion)
        case .tlsVersion:
            add(flow.transport.downstreamTLSVersion)
            add(flow.transport.upstreamTLSVersion)
        case .requestTime: add(ConditionFieldText.requestTime(flow.startedAt))
        case .comment: add(flow.comment)
        case .requestBodySize: add(ConditionFieldText.declaredRequestLength(flow.requestHeaders).map(String.init))
        case .responseBodySize: add(flow.statusCode == nil ? nil : String(flow.bytesReceived))
        case .durationMs: add(flow.duration.map { String(Int(($0 * 1000).rounded())) })
        default: break
        }
    }
    private static func cookiePair(_ part: Substring) -> (String, String) {
        let p = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        return (p.first.map { String($0).trimmed } ?? "", p.count > 1 ? String(p[1]).trimmed : "")
    }
}

public struct LiveMatchService: Sendable {
    public static let flowLimit = 5000
    private let debounce: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private let current = Current()
    var evaluationProbe: (@Sendable () -> Void)?
    public init(debounce: Duration = .milliseconds(300)) { self.init(debounce: debounce, sleep: { try await Task.sleep(for: $0) }) }
    public init(debounce: Duration = .milliseconds(300), sleep: @escaping @Sendable (Duration) async throws -> Void) { (self.debounce, self.sleep) = (debounce, sleep) }
    public func count(_ conditions: ConditionGroup, store: FlowStore, limits: RulesLimits = RulesLimits()) -> Task<LiveMatchReport, Error> {
        let (debounce, sleep) = (self.debounce, self.sleep)
        let task = Task<LiveMatchReport, Error> {
            try await sleep(debounce)
            try Task.checkCancellation()
            let report = await Self.evaluate(conditions, store: store, limits: limits)
            try Task.checkCancellation()
            return report
        }
        current.replace(with: { task.cancel() })
        return task
    }
    public func updates(_ conditions: ConditionGroup, store: FlowStore, interval: Duration = .seconds(1), limits: RulesLimits = RulesLimits()) -> AsyncStream<LiveMatchReport> {
        let (debounce, sleep, probe) = (self.debounce, self.sleep, self.evaluationProbe)
        let (stream, continuation) = AsyncStream<LiveMatchReport>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task {
            var (last, lastStamp, wait): (LiveMatchReport?, FlowChangeStamp?, Duration) = (nil, nil, debounce)
            while !Task.isCancelled {
                do { try await sleep(wait) } catch { break }
                wait = interval
                let stamp = store.changeStamp
                if stamp == lastStamp { continue }
                lastStamp = stamp
                probe?()
                let report = await Self.evaluate(conditions, store: store, limits: limits)
                if Task.isCancelled { break }
                if report != last {
                    last = report
                    continuation.yield(report)
                }
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }
    private static func evaluate(_ conditions: ConditionGroup, store: FlowStore, limits: RulesLimits) async -> LiveMatchReport {
        await LiveMatcher.evaluateConcurrent(conditions, over: store.recentFlows(limit: flowLimit), limits: limits, openWebSocketFlowIDs: store.openWebSocketFlowIDs())
    }
    public func cancel() { current.replace(with: nil) }
    private final class Current: Sendable {
        private let cancelLast = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        func replace(with next: (@Sendable () -> Void)?) {
            cancelLast.withLock {
                $0?()
                $0 = next
            }
        }
    }
}
