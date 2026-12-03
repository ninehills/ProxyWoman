import Foundation
import os

private typealias Cat = ConditionFieldCatalog
private typealias Pres = ConditionPresentation

enum ConditionDirection {
  case request, response, both
  var symbolName: String { self == .request ? "arrow.up.right.circle" : self == .response ? "arrow.down.left.circle" : "arrow.up.left.and.arrow.down.right.circle" }
  var token: ShellStyle.Token { self == .request ? .request : self == .response ? .response : .success }
  func title() -> String { rtr("side.\(self)") }
}
struct ConditionMenuEntry: Equatable { var field: CField, direction: ConditionDirection, isDeprecated: Bool }
enum ConditionFieldSectionKind {
  case request, response, other
  func title() -> String { rtr("fieldSection.\(self)") }
}
struct ConditionMenuSection: Equatable { var kind: ConditionFieldSectionKind, entries: [ConditionMenuEntry] }
enum ConditionFieldCatalog {
  static let deprecatedFields: [CField] = [.sessionState, .cookie, .tlsVersion]
  static let respFields: Set<CField> = [.appProtocol, .statusCode, .upstreamHTTPVersion, .responseBody, .responseHeader, .responseCookie, .responseBodySize, .durationMs, .remoteIP, .certificate, .upstreamTLSVersion]
  static let bothFields: Set<CField> = [.sessionState, .cookie, .tlsVersion, .comment, .rulesModified, .magicString]
  static let menuSections: [ConditionMenuSection] = [
    (.request, [.url, .host, .path, .scheme, .method, .requestHeader, .requestCookie, .requestBody, .requestBodySize, .clientHTTPVersion, .clientTLSVersion, .clientIP, .requestDate, .requestTime, .clientApp]),
    (.response, [.statusCode, .appProtocol, .responseHeader, .responseCookie, .responseBody, .responseBodySize, .upstreamHTTPVersion, .upstreamTLSVersion, .remoteIP, .durationMs, .certificate]),
    (.other, [.allSessions, .comment, .magicString, .sessionState, .tlsVersion, .cookie, .rulesModified]),
  ].map { k, fs in .init(kind: k, entries: fs.map { .init(field: $0, direction: direction(of: $0), isDeprecated: deprecatedFields.contains($0)) }) }
  static let menuFields: [CField] = menuSections.flatMap { $0.entries.map(\.field) }
  static func direction(of f: CField) -> ConditionDirection { respFields.contains(f) ? .response : bothFields.contains(f) ? .both : .request }
  static func isLegacyOnly(field f: CField, name n: String?) -> Bool {
    switch f {
    case .port, .queryString, .queryParam, .pathAndQuery: true case .clientApp: !(n?.isEmpty ?? true)
    case .certificate: n.map { !$0.isEmpty && CertificateField(conditionKey: $0) == nil } ?? false
    default: false
    }
  }
  static func certificateField(name: String?) -> CertificateField? { name.flatMap(\.nilIfEmpty).map(CertificateField.init(conditionKey:)) ?? .default }
  static func operatorGroups(field f: CField, name n: String?) -> [[COp]] {
    guard f == .certificate else { return COp.fiddlerOperators(for: f, name: n) }
    return switch certificateField(name: n)?.valueKind {
    case .validity: [[.equals]] case .number: COp.fiddlerOperators(for: .statusCode, name: nil)
    case .date: COp.fiddlerOperators(for: .requestDate, name: nil) default: COp.fiddlerOperators(for: .url, name: nil)
    }
  }
  static func defaultOperator(field f: CField, name n: String?) -> COp {
    f == .certificate ? (certificateField(name: n)?.valueKind == .text || certificateField(name: n) == nil ? .contains : .equals) : COp.defaultOperator(for: f, name: n)
  }
  static func isLegacyOperator(_ op: COp, field f: CField, name n: String?) -> Bool {
    let cur = operatorGroups(field: f, name: n).joined()
    return !cur.isEmpty && !cur.contains(op)
  }
  static func takesValue(_ op: COp) -> Bool { ![.isEmpty, .isNotEmpty, .exists, .doesNotExist].contains(op) }
  static func showsValue(field f: CField, name n: String?, op: COp) -> Bool {
    f != .allSessions && !(f == .certificate && certificateField(name: n)?.valueKind == .validity) && (f == .magicString || takesValue(op))
  }
  static func deprecatedFields(in rows: [CRow]) -> [CField] {
    rows.reduce(into: []) { if deprecatedFields.contains($1.field), !$0.contains($1.field) { $0.append($1.field) } }
  }
}
enum CertificateFieldPresentation {
  static let menuGroups: [[CertificateField]] = {
    let g = Dictionary(grouping: CertificateField.allCases, by: \.group)
    return g.keys.sorted().map { g[$0] ?? [] }
  }()
  static func title(_ f: CertificateField) -> String { rtr("condition.certField.\(f.rawValue)") }
  static func title(key: String?) -> String {
    guard let k = key?.nilIfEmpty else { return title(.default) }
    return CertificateField(conditionKey: k).map(title) ?? LegacyCertificateKey(conditionKey: k).map { rtr("condition.certificate.\($0.rawValue)") } ?? k
  }
}
enum ConditionDate {
  static func cal(_ tz: TimeZone) -> Calendar {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = tz
    return c
  }
  static func string(from d: Date, timeZone: TimeZone = .current) -> String {
    let p = cal(timeZone).dateComponents([.year, .month, .day], from: d)
    return String(format: "%04d-%02d-%02d", p.year ?? 0, p.month ?? 0, p.day ?? 0)
  }
  static func date(from s: String, timeZone: TimeZone = .current) -> Date? {
    let p = s.split(separator: "-", omittingEmptySubsequences: false)
    guard p.count == 3, p[0].count == 4, p[1].count == 2, p[2].count == 2, let y = Int(p[0]), let m = Int(p[1]), let d = Int(p[2]) else { return nil }
    let c = cal(timeZone), want = DateComponents(year: y, month: m, day: d)
    guard let dt = c.date(from: want), c.dateComponents([.year, .month, .day], from: dt) == want else { return nil }
    return dt
  }
  static func display(_ s: String) -> String? {
    let p = s.split(separator: "-", omittingEmptySubsequences: false)
    return p.count == 3 && date(from: s) != nil ? "\(p[1])/\(p[2])/\(p[0])" : nil
  }
}
enum ConditionEditorPresentation {
  static func title(_ g: ConditionFieldGroup) -> String { rtr("fieldGroup.\(g)") }
  static func title(_ s: ConditionSide) -> String { rtr("side.\(s)") }
  static func title(_ p: EvaluationPoint) -> String { rtr("judgment.\(p)") }
  static func title(_ m: CMode) -> String { rtr("editor2.mode.\(m.rawValue)") }
  static func title(specific: Bool) -> String { rtr("editor2.occurrence.choice.\(specific ? "specific" : "any")") }
}
struct ConditionOperatorItem: Equatable { var op: COp, title: String, isLegacy: Bool, value: String? = nil }
enum ConditionOperatorControl: Equatable {
  case none, fixed(String), menu([[ConditionOperatorItem]])
  var items: [ConditionOperatorItem] { if case .menu(let g) = self { g.flatMap { $0 } } else { [] } }
}
enum ConditionValueControl: Equatable { case none, text(suggestions: Bool), dropdown([ConditionChoice]), groupedDropdown([[ConditionChoice]]), date }
enum ConditionKeyControl: Equatable {
  case none, autocomplete(placeholder: String, showsCase: Bool), certificate(groups: [[ConditionChoice]], legacy: ConditionChoice?), choices([ConditionChoice]), text(placeholder: String)
}
struct ConditionRowDescriptor: Equatable {
  var field: CField, operatorControl: ConditionOperatorControl, defaultOperator: COp?
  var keyControl: ConditionKeyControl, valueControl: ConditionValueControl
  var showsValueCase, isLegacyField: Bool, placeholder: String?
  var showsValue: Bool { valueControl != .none }
  var showsKeyCase: Bool { if case .autocomplete(_, let s) = keyControl { s } else { false } }
  init(field f: CField, name: String? = nil, op: COp? = nil, value: String = "") {
    field = f
    let n = name?.nilIfEmpty, def = Cat.defaultOperator(field: f, name: n), eff = op ?? def
    (isLegacyField, defaultOperator, operatorControl, keyControl) = (Cat.isLegacyOnly(field: f, name: n), f == .allSessions ? nil : def, Self.opCtrl(f, n, op), Self.keyCtrl(f, n))
    let shows = Cat.showsValue(field: f, name: n, op: eff)
    valueControl = shows ? Self.valCtrl(f, n, eff, value) : .none
    showsValueCase = shows && (f == .certificate ? (Cat.certificateField(name: n).map { $0.valueKind == .text } ?? true) : Self.cased.contains(f))
    placeholder = shows ? Self.ph(f, n) : nil
  }
  static func isFixedIs(_ f: CField) -> Bool { [.scheme, .appProtocol, .sessionState, .rulesModified].contains(f) }
  static func opCtrl(_ f: CField, _ n: String?, _ op: COp?) -> ConditionOperatorControl {
    let gs = Cat.operatorGroups(field: f, name: n)
    if gs.isEmpty { return .none }
    if isFixedIs(f), op == nil || op == .equals { return .fixed(rtr("editor3.operator.is")) }
    if f == .certificate, Cat.certificateField(name: n)?.valueKind == .validity {
      return .menu([["valid", "invalid"].map { (v: String) in .init(op: .equals, title: rtr("editor3.cert.\(v)"), isLegacy: false, value: v) }])
    }
    var menu = gs.map { $0.map { ConditionOperatorItem(op: $0, title: Pres.operatorTitle($0), isLegacy: false) } }
    if let op, !gs.joined().contains(op) { menu.append([.init(op: op, title: Pres.operatorTitle(op), isLegacy: true)]) }
    return .menu(menu)
  }
  static func keyCtrl(_ f: CField, _ n: String?) -> ConditionKeyControl {
    switch f {
    case .requestHeader, .responseHeader: .autocomplete(placeholder: rtr("editor3.key.anyHeader"), showsCase: true)
    case .requestCookie, .responseCookie, .cookie: .autocomplete(placeholder: rtr("editor3.key.anyCookie"), showsCase: true)
    case .certificate:
      .certificate(groups: CertificateFieldPresentation.menuGroups.map { $0.map { .init(value: $0.rawValue, title: CertificateFieldPresentation.title($0)) } },
        legacy: n.flatMap { k in CertificateField(conditionKey: k) == nil ? .init(value: k, title: CertificateFieldPresentation.title(key: k), isLegacy: true) : nil })
    case .clientApp where n != nil: .choices((CField.allowedNames(for: .clientApp) ?? []).map { .init(value: $0, title: ConditionRowPresentation.nameTitle(field: .clientApp, name: $0), isLegacy: true) })
    case .queryParam: .text(placeholder: rtr("editor2.row.name")) default: .none
    }
  }
  static func valCtrl(_ f: CField, _ n: String?, _ op: COp, _ val: String) -> ConditionValueControl {
    func ch(_ v: String, _ t: String, legacy: Bool = false) -> ConditionChoice { .init(value: v, title: t, isLegacy: legacy) }
    func vt(_ v: String) -> ConditionChoice { ch(v, Pres.valueTitle(field: f, name: nil, value: v)) }
    switch f {
    case .allSessions: return .none
    case .scheme: return .dropdown(["https", "http"].map(vt))
    case .appProtocol: return .groupedDropdown([[vt("http")], ["websocket", "rpc", "grpc", "sse", "socketio"].map(vt)])
    case .sessionState:
      let lo = val.low
      return .dropdown(["opened", "closed", "paused"].map(vt) + (CField.legacySessionStates.contains(lo) ? [ch(lo, Pres.valueTitle(field: f, name: nil, value: lo), legacy: true)] : []))
    case .rulesModified: return .dropdown(["true", "false"].map { ch($0, rtr("condition.bool.\($0)")) })
    case .requestDate: return .date
    case .certificate:
      let k = Cat.certificateField(name: n)?.valueKind
      return k == .validity ? .none : k == .date ? .date : .text(suggestions: false)
    case .requestBody, .responseBody, .magicString: return .text(suggestions: false)
    default: return .text(suggestions: op != .regex)
    }
  }
  static let cased: Set<CField> = [
    .url, .host, .path, .method, .clientHTTPVersion, .upstreamHTTPVersion, .requestBody, .responseBody,
    .requestHeader, .responseHeader, .requestCookie, .responseCookie, .cookie, .clientTLSVersion, .upstreamTLSVersion, .clientApp, .comment,
  ]
  static func ph(_ f: CField, _ n: String?) -> String? {
    let k: String? = switch f {
    case .allSessions, .scheme, .appProtocol, .sessionState, .rulesModified: nil case .url: "url" case .requestHeader, .responseHeader: "headerValue" case .requestDate: "date"
    case .certificate: Cat.certificateField(name: n)?.valueKind == .date ? "date" : "value" default: "value"
    }
    return k.map { rtr("editor3.placeholder.\($0)") }
  }
}
struct ConditionRowDraft: Identifiable, Equatable {
  var id = UUID()
  private(set) var field: CField
  var name: String
  private(set) var op: COp
  var value: String, caseSensitive: Bool
  private(set) var storedNameCase: Bool?
  var nameCaseSensitive: Bool { get { storedNameCase ?? field.legacyNameCaseSensitive } set { storedNameCase = newValue } }
  var n: String? { name.nilIfEmpty }
  init(row r: CRow) {
    (field, name, caseSensitive, storedNameCase) = (r.field, r.name ?? "", r.caseSensitive, r.nameCaseSensitive)
    (op, value) = Self.migrated(r)
  }
  static func migrated(_ r: CRow) -> (COp, String) {
    guard r.field == .clientHTTPVersion || r.field == .upstreamHTTPVersion else { return (r.op, r.value) }
    return switch (r.value.low, r.op) {
    case ("h1", .equals): (.startsWith, "HTTP/1.") case ("h1", .notEquals): (.notContains, "HTTP/1.")
    case ("h1", .contains), ("h1", .startsWith), ("h1", .notContains): (r.op, "HTTP/1.") case ("h1", .regex): (.regex, #"^HTTP/1\."#) case ("h1", _): (r.op, "HTTP/1.1")
    case ("h2", _): (r.op, "HTTP/2") default: (r.op, r.value)
    }
  }
  var row: CRow { .init(field: field, name: n, op: op, value: value, caseSensitive: caseSensitive, nameCaseSensitive: storedNameCase) }
  func descriptor() -> ConditionRowDescriptor { .init(field: field, name: n, op: op, value: value) }
  var isLegacyShape: Bool { field.isLegacyField && op.isLegacyOnly }
  var isLegacyField: Bool { Cat.isLegacyOnly(field: field, name: n) }
  var isLegacyOperator: Bool { Cat.isLegacyOperator(op, field: field, name: n) }
  var isLegacyValue: Bool { field == .sessionState && CField.legacySessionStates.contains(value.low) }
  var isLegacy: Bool { isLegacyField || isLegacyOperator || isLegacyValue }
  var showsValue: Bool { Cat.showsValue(field: field, name: n, op: op) }
  func date(timeZone tz: TimeZone = .current) -> Date? { ConditionDate.date(from: value, timeZone: tz) }
  mutating func setDate(_ d: Date, timeZone tz: TimeZone = .current) { value = ConditionDate.string(from: d, timeZone: tz) }
  mutating func setField(_ f: CField) {
    (field, name) = (f, f == .certificate ? CertificateField.default.rawValue : "")
    op = Cat.defaultOperator(field: f, name: n)
    value = f == .scheme ? "https" : f == .appProtocol ? "http" : f == .sessionState ? "opened" : f == .rulesModified ? "true" : ""
    (caseSensitive, storedNameCase) = (false, f.hasKeyCaseOption ? false : nil)
  }
  mutating func setName(_ newName: String) {
    let (b0, bc) = (field.valueKind(name: n), Cat.certificateField(name: n)?.valueKind)
    name = newName
    if field == .certificate {
      let a = Cat.certificateField(name: n)?.valueKind
      guard a != bc || !Cat.operatorGroups(field: field, name: n).joined().contains(op) else { return }
      op = Cat.defaultOperator(field: field, name: n)
      if a != bc { value = a == .validity ? "valid" : "" }
      return
    }
    guard field.valueKind(name: n) != b0 else { return }
    let ops = COp.allowed(for: field, name: n)
    if !ops.contains(op), let first = ops.first { op = first }
    value = ""
  }
  mutating func setOperator(_ newOp: COp) {
    op = newOp
    if !Cat.takesValue(newOp) { value = "" }
  }
  func isSelected(_ i: ConditionOperatorItem) -> Bool { i.value.map { op == i.op && value.low == $0 } ?? (op == i.op) }
  mutating func select(_ i: ConditionOperatorItem) {
    if let v = i.value, i.op == .equals, v == "valid" || v == "invalid" { (op, value) = (.equals, v) } else { setOperator(i.op) }
  }
}
struct ConditionsDraft: Equatable {
  static let groupIssueID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
  var mode: CMode, occurrence: OccurrenceDraft, rows: [ConditionRowDraft]
  init(group g: CGrp = CGrp()) { (mode, occurrence, rows) = (g.mode, OccurrenceDraft(g.occurrence), g.rows.map(ConditionRowDraft.init(row:))) }
  var canRemoveRows: Bool { rows.count > 1 }
  var deprecatedFields: [CField] { Cat.deprecatedFields(in: rows.map(\.row)) }
  var judgmentPoint: EvaluationPoint { CGrp(mode: mode, rows: rows.map(\.row)).judgmentPoint }
  mutating func addRow(after id: UUID? = nil) {
    rows.insert(.init(row: .init(field: .url, op: .contains)), at: id.flatMap { t in rows.idx(t).map { $0 + 1 } } ?? rows.endIndex)
  }
  mutating func removeRow(_ id: UUID) { if rows.count > 1 { rows.removeAll { $0.id == id } } }
  func conditionGroup(limits l: RLim = RLim()) -> CGrp? {
    guard rows.count <= l.ruleConditionRows, let occ = occurrence.occurrence, !rows.enumerated().contains(where: { $1.row.validationIssue(limits: l, index: $0) != nil }) else { return nil }
    return .init(mode: mode, occurrence: occ, rows: rows.map(\.row))
  }
  func validate(limits l: RLim) -> [UUID: DraftIss] {
    var out: [UUID: DraftIss] = rows.count > l.ruleConditionRows ? [Self.groupIssueID: .tooManyConditions] : [:]
    for (i, r) in rows.enumerated() { if let e = r.row.validationIssue(limits: l, index: i) { out[r.id] = DraftIss(e, document: true) } }
    return out
  }
  func deprecationText() -> String? { ConditionGroupPresentation.deprecationText(for: deprecatedFields) }
  func executionLine() -> ConditionExecutionLine { ConditionGroupPresentation.executionLine(phase: ConditionGroupPresentation.phase(fields: rows.map(\.row.field), mode: mode)) }
}
enum ConditionPresentation {
  static func fieldTitle(_ f: CField) -> String { rtr("condition.field.\(f.rawValue)") }
  static func operatorTitle(_ op: COp) -> String { rtr("condition.op.\(op.rawValue)") }
  static func rowSummary(_ r: CRow) -> String {
    let (field, key) = (fieldTitle(r.field), r.name?.nilIfEmpty)
    if r.field == .allSessions { return field }
    if r.field == .rulesModified, r.op == .equals { return rtr("conditionSummary.rowYesNo", field, valText(r, nil)) }
    let val = valText(r, key)
    if r.field == .magicString { return rtr("conditionSummary.rowNoValue", field, val) }
    let name: String? = switch r.field {
    case .requestHeader, .responseHeader: key ?? rtr("editor3.key.anyHeader") case .requestCookie, .responseCookie, .cookie: key ?? rtr("editor3.key.anyCookie")
    case .certificate: CertificateFieldPresentation.title(key: key)
    case .clientApp: key.map { ConditionRowPresentation.nameTitle(field: .clientApp, name: $0) }
    default: key
    }
    let op: String = if r.field == .certificate, Cat.certificateField(name: key)?.valueKind == .validity, r.op == .equals, ["valid", "invalid"].contains(r.value.low) {
      rtr("editor3.cert.\(r.value.low)")
    } else { r.op == .equals && ConditionRowDescriptor.isFixedIs(r.field) ? rtr("editor3.operator.is") : operatorTitle(r.op) }
    return switch (name, !Cat.showsValue(field: r.field, name: key, op: r.op)) {
    case (let n?, true): rtr("conditionSummary.rowNamedNoValue", field, n, op) case (let n?, false): rtr("conditionSummary.rowNamed", field, n, op, val)
    case (nil, true): rtr("conditionSummary.rowNoValue", field, op) case (nil, false): rtr("conditionSummary.row", field, op, val)
    }
  }
  static func summary(_ g: CGrp) -> String {
    guard !g.rows.isEmpty else { return fieldTitle(.allSessions) }
    let rs = g.rows.map(rowSummary).joined(separator: rtr("conditionSummary.separator"))
    return g.mode == .none ? rtr("conditionSummary.mode.none", rs) : g.rows.count == 1 ? rs : rtr("conditionSummary.mode.\(g.mode.rawValue)", rs)
  }
  static func valueTitle(field f: CField, name n: String?, value v: String) -> String { valText(.init(field: f, name: n, op: .equals, value: v), n) }
  static func valText(_ r: CRow, _ key: String?) -> String {
    switch r.field.valueKind(name: key) {
    case .bool: return (r.value == "true" || r.value == "false") ? rtr("condition.bool.\(r.value)") : r.value
    case .date: return ConditionDate.display(r.value) ?? r.value
    case .choice:
      let l = r.value.low
      if r.field == .scheme, ["https", "http"].contains(l) { return rtr("editor3.scheme.\(l)") }
      if r.field == .sessionState, ["completed", "failed", "tunnel", "opened", "closed", "paused"].contains(l) { return rtr("condition.state.\(l)") }
      if r.field == .appProtocol, ["rpc", "http", "websocket", "grpc", "socketio", "sse"].contains(l) { return rtr("condition.appProtocol.\(l)") }
      return r.value
    default: return r.field == .certificate && Cat.certificateField(name: key)?.valueKind == .date ? (ConditionDate.display(r.value) ?? r.value) : r.value
    }
  }
}
enum MatchCountTone { case failure, secondary }
struct ConditionMatchCountLine: Equatable { var text: String, count: Int, tone: MatchCountTone, showsViewLink: Bool }
struct ConditionExecutionLine: Equatable { var text: String, direction: ConditionDirection }
enum ConditionGroupPresentation {
  enum Phase { case request, response, either }
  static func executionLine(point p: EvaluationPoint) -> ConditionExecutionLine {
    .init(text: rtr("builder.matchedAt.\(p)"), direction: p == .response ? .response : p == .completion ? .both : .request)
  }
  static func phase(fields fs: [CField], mode m: CMode) -> Phase {
    let d = Set(fs.map(Cat.direction(of:)))
    return d.contains(.both) || (d.contains(.request) && d.contains(.response) && m == .any) ? .either : d.contains(.response) ? .response : .request
  }
  static func executionLine(phase p: Phase) -> ConditionExecutionLine {
    p == .either ? .init(text: rtr("builder.matchedAt.either"), direction: .both) : executionLine(point: p == .response ? .response : .request)
  }
  static func matchCountLine(count: Int?, groupIsValid ok: Bool = true) -> ConditionMatchCountLine? {
    guard let k = ok ? count : 0 else { return nil }
    return .init(text: rtr("editor3.groupMatchCount", k), count: k, tone: k == 0 ? .failure : .secondary, showsViewLink: k > 0)
  }
  static func deprecationText(for fs: [CField]) -> String? {
    let ns = fs.reduce(into: [CField]()) { if !$0.contains($1) { $0.append($1) } }.map(Pres.fieldTitle)
    guard !ns.isEmpty else { return nil }
    if ns.count == 1 { return rtr("editor3.deprecation.single", ns[0]) }
    return rtr("editor3.deprecation.multiple", rtr("editor3.list.lastJoiner", ns.dropLast().joined(separator: rtr("editor3.list.separator")), ns.last!))
  }
}
enum ConditionSuggestions {
  enum Role { case names, values }
  static func values(field f: CField, name: String?, role: Role = .names, in flows: [Flow], limit: Int) -> [String] {
    guard limit > 0 else { return [] }
    let n = name?.nilIfEmpty
    var cs: [String: (d: String, c: Int, i: Int)] = [:], seen = 0
    func add(_ t: String?, ci: Bool = false) {
      guard let t, !t.isEmpty else { return }
      let k = ci ? t.low : t
      if let e = cs[k] { cs[k] = (e.d, e.c + 1, e.i) } else { (cs[k], seen) = ((t, 1, seen), seen + 1) }
    }
    for flow in flows { collect(f, n, role, flow) { add($0, ci: $1) } }
    return cs.values.sorted { ($0.c, $1.i) > ($1.c, $0.i) }.prefix(limit).map(\.d)
  }
  static func matching(_ cs: [String], typed: String, limit: Int) -> [String] {
    guard limit > 0 else { return [] }
    let q = typed.low
    return Array(cs.filter { $0 != typed && (q.isEmpty || $0.low.contains(q)) }.prefix(limit))
  }
  static func collect(_ field: CField, _ name: String?, _ role: Role, _ f: Flow, _ emit: (String?, Bool) -> Void) {
    func pairs(_ ps: [(String, String)]) {
      for (k, v) in ps where !k.isEmpty {
        if let name { if eqCI(k, name) { emit(v, false) } } else { emit(role == .names ? k : v, role == .names) }
      }
    }
    func cPair(_ part: Substring) -> (String, String) {
      let p = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      return (p.first.map { String($0).trimmed } ?? "", p.count > 1 ? String(p[1]).trimmed : "")
    }
    let query = f.path.firstIndex(of: "?").map { String(f.path[f.path.index(after: $0)...]) }
    switch field {
    case .requestCookie, .responseCookie, .cookie:
      var ps: [(String, String)] = []
      if field != .responseCookie { for h in f.requestHeaders where eqCI(h.name, "Cookie") { ps += h.value.split(separator: ";").map(cPair) } }
      if field != .requestCookie { for h in f.responseHeaders where eqCI(h.name, "Set-Cookie") { if let x = h.value.split(separator: ";", maxSplits: 1).first { ps.append(cPair(x)) } } }
      pairs(ps)
    case .requestHeader: pairs(f.requestHeaders.map { ($0.name, $0.value) })
    case .responseHeader: pairs(f.responseHeaders.map { ($0.name, $0.value) })
    case .queryParam:
      for pair in (query ?? "").split(separator: "&") {
        let p = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard let k = p.first.map(String.init) else { continue }
        if let name { if k == name, p.count > 1 { emit(String(p[1]), false) } }
        else if role == .names { emit(k, false) } else if p.count > 1 { emit(String(p[1]), false) }
      }
    case .tlsVersion:
      emit(f.transport.downstreamTLSVersion, false)
      emit(f.transport.upstreamTLSVersion, false)
    default:
      let v: String? = switch field {
      case .host: f.host case .method: f.method case .scheme: f.scheme case .port: String(f.port) case .statusCode: f.statusCode.map(String.init) case .pathAndQuery: f.path
      case .path: f.path.firstIndex(of: "?").map { String(f.path[..<$0]) } ?? f.path case .queryString: query
      case .url: HTTPAuthority.origin(scheme: f.scheme, host: f.host, port: f.port, lowercasingScheme: false) + f.path
      case .clientApp: name == "path" ? f.client?.executablePath : name == "pid" ? f.client.map { String($0.pid) } : name == nil ? f.client.map { "\($0.name):\($0.pid)" } : f.client?.name
      case .clientIP: f.clientIP case .remoteIP: f.remoteIP case .clientHTTPVersion: f.transport.downstreamRequest?.rawValue
      case .upstreamHTTPVersion: (f.transport.upstreamRequest ?? f.transport.upstreamResponse)?.rawValue
      case .clientTLSVersion: f.transport.downstreamTLSVersion case .upstreamTLSVersion: f.transport.upstreamTLSVersion
      case .requestTime: ConditionFieldText.requestTime(f.startedAt) case .comment: f.comment
      case .requestBodySize: ConditionFieldText.declaredRequestLength(f.requestHeaders).map(String.init) case .responseBodySize: f.statusCode == nil ? nil : String(f.bytesReceived)
      case .durationMs: f.duration.map { String(Int(($0 * 1000).rounded())) } default: nil
      }
      emit(v, false)
    }
  }
}
struct LiveMatchService: Sendable {
  static let flowLimit = 5000
  let debounce: Duration, sleep: @Sendable (Duration) async throws -> Void
  let current = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
  var evaluationProbe: (@Sendable () -> Void)?
  init(debounce: Duration = .milliseconds(300), sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) { (self.debounce, self.sleep) = (debounce, sleep) }
  func count(_ c: CGrp, store: FlowStore, limits l: RLim = RLim()) -> Task<LiveMatchReport, Error> {
    let (deb, slp) = (debounce, sleep)
    let t = Task<LiveMatchReport, Error> {
      try await slp(deb)
      try Task.checkCancellation()
      let r = await Self.eval(c, store, l)
      try Task.checkCancellation()
      return r
    }
    current.withLock { cur -> (@Sendable () -> Void)? in
      defer { cur = { t.cancel() } }
      return cur
    }?()
    return t
  }
  func updates(_ c: CGrp, store: FlowStore, interval: Duration = .seconds(1), limits l: RLim = RLim()) -> AsyncStream<LiveMatchReport> {
    let (deb, slp, probe) = (debounce, sleep, evaluationProbe)
    let (stream, cont) = AsyncStream<LiveMatchReport>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let t = Task {
      var (last, stamp, wait): (LiveMatchReport?, FlowChangeStamp?, Duration) = (nil, nil, deb)
      while !Task.isCancelled {
        do { try await slp(wait) } catch { break }
        wait = interval
        let cur = store.changeStamp
        if cur == stamp { continue }
        stamp = cur
        probe?()
        let r = await Self.eval(c, store, l)
        if Task.isCancelled { break }
        if r != last { (last, _) = (r, cont.yield(r)) }
      }
      cont.finish()
    }
    cont.onTermination = { _ in t.cancel() }
    return stream
  }
  static func eval(_ c: CGrp, _ store: FlowStore, _ l: RLim) async -> LiveMatchReport {
    await LiveMatcher.evaluateConcurrent(c, over: store.recentFlows(limit: flowLimit), limits: l, openWebSocketFlowIDs: store.openWebSocketFlowIDs())
  }
}
