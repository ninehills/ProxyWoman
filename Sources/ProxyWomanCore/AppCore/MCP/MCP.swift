import Foundation
import MCPWire
import Observation

typealias MCPVal = JSONValue
typealias MCPIss = MCPRuleIssue
typealias MCPOut = MCPRuleWriteOutcome
typealias MCPSum = MCPRuleActionSummary

@MainActor @Observable final class MCPActivityModel {
  private(set) var entries: [MCPAuditEntry]
  @ObservationIgnored let log: MCPAuditLog
  init(log: MCPAuditLog) { (self.log, entries) = (log, log.snapshot()) }
  func start() async {
    let ch = log.changes()
    entries = log.snapshot()
    for await _ in ch { entries = log.snapshot() }
  }
  func clear() { (log.clear(), entries = log.snapshot()).1 }
}
enum MCPConfigSnippets {
  enum Client: String, CaseIterable { case claudeDesktop, claudeCode, cursor }
  static let serverName = "proxywoman"
  static func snippet(for c: Client, helperPath h: String, handshakePath p: String?) -> String {
    if c == .claudeCode { return "claude mcp add --transport stdio \(serverName) -- \(shellWord(h))" + (p.map { " --handshake \(shellWord($0))" } ?? "") }
    let e: [String: Any] = p.map { ["command": h, "args": ["--handshake", $0]] } ?? ["command": h]
    return (try? JSONSerialization.data(withJSONObject: ["mcpServers": [serverName: e]], options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
  }
  static func helperURL(executableURL u: URL?) -> URL { u?.deletingLastPathComponent().appendingPathComponent("proxywoman-mcp", isDirectory: false) ?? URL(fileURLWithPath: "proxywoman-mcp") }
  static func shellWord(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
enum MCPPresentation {
  static func failureText(_ f: MCPSocketServer.StartFailure, appName: String) -> String {
    switch f {
    case .directoryFailed(let c): tr("mcpPane.failure.directoryFailed", c) case .bindFailed(let c): tr("mcpPane.failure.bindFailed", c)
    case .alreadyRunning: tr("mcpPane.failure.alreadyRunning", appName) case .handshakeFailed(let c): tr("mcpPane.failure.handshakeFailed", c) default: tr("mcpPane.failure.\(f)")
    }
  }
  static func outcomeText(_ o: MCPCallOutcome) -> String {
    switch o {
    case .ok: tr("mcp.outcome.ok") case .denied(.disabled): tr("mcp.outcome.deniedDisabled")
    case .denied(.permission(let t)): tr("mcp.outcome.deniedPermission", t) case .denied(.enablingNotAllowed): tr("mcp.outcome.deniedEnabling")
    case .invalidArguments: tr("mcp.outcome.invalidArguments") case .failed(let c): tr("mcp.outcome.failed", c)
    }
  }
}
@MainActor final class MCPRulesAdapter: MCPRulesAccess {
  static let nonCreatableIssue = "contains_non_creatable_action"
  struct MatchState {
    var scheme: String? = nil, syntax = PatternSyntax.literal, mixed = false, host = "", method = "", path = ""
    var port: Int? = nil, low: Int? = nil, high: Int? = nil, pathPre = false, mode = CMode.all
  }
  static let cModes: [String: CommentAction.Mode] = ["set": .set, "append": .append, "find_replace": .findReplace, "clear": .clear, "regex": .regex, "add_if_missing": .addIfMissing]
  static let uModes: [String: URLEditAction.Mode] = ["set": .set, "find_replace": .findReplace, "regex": .regex, "append": .append]
  static let kOps: [String: KeyedMethod] = ["set": .set, "add": .add, "remove": .remove, "add_if_missing": .addIfMissing, "append_to_value": .appendToValue, "replace": .findReplace, "regex": .regex]
  let editor: RulesEditorModel, globalSwitchOn: @MainActor () -> Bool
  init(editor: RulesEditorModel, globalSwitchOn: @escaping @MainActor () -> Bool) { (self.editor, self.globalSwitchOn) = (editor, globalSwitchOn) }
  func list(includeDisabled inc: Bool) async -> MCPRuleListing {
    await editor.loadIfNeeded()
    return .init(revision: editor.revision, globalSwitchOn: globalSwitchOn(), rules: editor.rules.enumerated().filter { inc || $0.element.enabled }.map { Self.summary(of: $0.element, order: $0.offset) })
  }
  func create(_ s: MCPRuleSpec, enable: Bool) async -> MCPOut {
    await editor.loadIfNeeded()
    if let c = Self.conflict(s) { return c }
    guard let els = s.actions ?? s.action.map({ [$0] }) else { return Self.inv("action.type", "unsupported_type") }
    return await buildAndCommit(UUID(), s.name ?? "", enable, nil, s, els, s.actions == nil, true, false)
  }
  func update(id: UUID, _ s: MCPRuleSpec, enable: Bool?, allowEnabledRule allow: Bool) async -> MCPOut {
    await editor.loadIfNeeded()
    guard let r = editor.rule(id) else { return .notFound }
    if let c = Self.conflict(s) { return c }
    guard let k = RuleKind(r) else { return await updateWhole(r, s, enable, allow) }
    let hasA = s.action != nil || s.actions != nil
    if k == .mapLocal || k == .mapLocalDirectory || (k == .breakpoint && hasA) { return Self.inv("action", "unsupported_type") }
    if k == .hide, s.match != nil || s.conditions != nil || hasA { return Self.inv(s.match != nil ? "match" : s.conditions != nil ? "conditions" : "action", "unsupported_type") }
    return await buildAndCommit(r.id, s.name ?? r.name, enable ?? r.enabled, r, s, s.actions ?? s.action.map { [$0] }, s.actions == nil, false, allow)
  }
  func setEnabled(id: UUID, _ on: Bool) async -> MCPOut {
    await editor.loadIfNeeded()
    return Self.map(await editor.setEnabledExternal(id: id, enabled: on))
  }
  static func inv(_ f: String, _ i: String) -> MCPOut { .invalid([.init(field: f, issue: i)]) }
  static func conflict(_ s: MCPRuleSpec) -> MCPOut? {
    s.conditions != nil && s.match != nil ? inv("conditions", "conflicts_with_match") : s.actions != nil && s.action != nil ? inv("actions", "conflicts_with_action") : nil
  }
  static func jo(_ ps: (String, Any?)...) -> MCPVal {
    .object(Dictionary(uniqueKeysWithValues: ps.compactMap { k, v in
      let j: MCPVal? = switch v { case let s as String: .string(s) case let b as Bool: .bool(b) case let i as Int: .int(i) case let a as [MCPVal]: .array(a) case let x as MCPVal: x default: nil }
      return j.map { (k, $0) }
    }))
  }
  func validateAndCommit(_ r: Rule, single: Bool, fallback: String, isNew: Bool, allow: Bool) async -> MCPOut {
    do { try r.validate(limits: editor.limits) }
    catch let e as RuleValidationError { return .invalid(Self.sorted(Self.issues(of: e, single: single))) }
    catch { return Self.inv(fallback, "unknown") }
    return Self.map(await editor.commitExternal(rule: r, isNew: isNew, allowEnabledRule: allow))
  }
  func buildAndCommit(_ id: UUID, _ name: String, _ on: Bool, _ ex: Rule?, _ s: MCPRuleSpec, _ els: [[String: MCPVal]]?, _ single: Bool, _ isNew: Bool, _ allow: Bool) async -> MCPOut {
    let lim = editor.limits
    var iss: [MCPIss] = []
    if let els, els.isEmpty || els.count > lim.ruleActions { return Self.inv("actions", els.isEmpty ? "no_actions" : "too_many_actions") }
    if name.trimmed.isEmpty { iss.append(.init(field: "name", issue: "required")) }
    else if Self.probeErr(Rule(id: id, name: name, enabled: false, order: 0, matcher: .init(), annotation: .hide), lim) != nil { iss.append(.init(field: "name", issue: "fieldTooLong")) }
    let (occ, dm) = (ex?.conditions.occurrence ?? .any, ex?.conditions.mode ?? .all)
    let exp = s.conditions.flatMap { Self.group(of: $0, occ: occ, defMode: dm, lim: lim, issues: &iss) }
    let pm = s.conditions == nil ? Self.parseMatch(s.match, existing: ex, lim: lim, issues: &iss) : nil
    let oldK = single ? ex?.actions.first?.kind : nil
    let ks: [ActKind] = els.map { $0.enumerated().compactMap { Self.parseAction($1, existing: single ? oldK : nil, prefix: single ? "action" : "actions[\($0)]", lim: lim, issues: &iss) } } ?? oldK.map { [$0] } ?? []
    if pm?.0.statusRange != nil, ks.contains(where: Self.rejectsStatus) { iss.append(.init(field: "match.status_range", issue: "statusRangeNotAllowed")) }
    let conds = exp ?? pm.map {
      var g = Rule(id: id, name: "", enabled: false, order: 0, matcher: $0.0, annotation: .hide).conditions
      (g.mode, g.occurrence) = ($0.1, occ)
      return g
    }
    guard iss.isEmpty, let conds, !ks.isEmpty else { return .invalid(Self.sorted(iss)) }
    return await validateAndCommit(Rule(id: id, name: name, enabled: on, order: 0, conditions: conds, actions: ks.map { RAct($0) }), single: single, fallback: single ? "action" : "actions", isNew: isNew, allow: allow)
  }
  func updateWhole(_ r: Rule, _ s: MCPRuleSpec, _ on: Bool?, _ allow: Bool) async -> MCPOut {
    let ro = r.actions.contains { Self.isRO($0.kind) }, reason = ro ? Self.nonCreatableIssue : "unsupported_type"
    let ref = [
      ("match", s.match != nil), ("conditions", s.conditions != nil && (ro || r.actions.contains { $0.kind == .hide } || s.action != nil || s.actions != nil)),
      ("action", s.action != nil), ("actions", s.actions != nil),
    ].compactMap { $1 ? MCPIss(field: $0, issue: reason) : nil }
    guard ref.isEmpty else { return .invalid(Self.sorted(ref)) }
    var ch = r
    if let n = s.name { ch.name = n }
    if let on { ch.enabled = on }
    if let p = s.conditions {
      var iss: [MCPIss] = []
      guard let g = Self.group(of: p, occ: r.conditions.occurrence, defMode: r.conditions.mode, lim: editor.limits, issues: &iss) else { return .invalid(Self.sorted(iss)) }
      ch.conditions = g
      return await validateAndCommit(ch, single: false, fallback: "conditions", isNew: false, allow: allow)
    }
    return Self.map(await editor.commitExternal(rule: ch, isNew: false, allowEnabledRule: allow))
  }
  static func map(_ o: ExternalRuleOutcome) -> MCPOut {
    switch o {
    case .saved(let id, let on, let rev): .saved(id: id, enabled: on, revision: rev) case .invalid(let i): inv("name", i.rawValue)
    case .notFound: .notFound case .busy: .busy case .beingEdited: .beingEdited case .ruleIsEnabled: .ruleIsEnabled
    case .conflict: .conflict case .breakpointsUnavailable: inv("enabled", "breakpoint_unavailable")
    }
  }
  static func sorted(_ l: [MCPIss]) -> [MCPIss] {
    var seen = Set<String>()
    return l.sorted { ($0.field, $0.issue) < ($1.field, $1.issue) }.filter { seen.insert("\($0.field)\u{0}\($0.issue)").inserted }
  }
  static func probeErr(_ r: Rule, _ l: RLim) -> RuleValidationError? {
    do {
      try r.validate(limits: l)
      return nil
    } catch let e as RuleValidationError { return e } catch { return .init(code: .invalidHeaderEdit, field: .name) }
  }
  static func rejectsStatus(_ k: ActKind) -> Bool {
    switch k { case .mark, .comment, .hide, .rewriteStatus: false case .editHeaders(let d, _), .rewriteBody(let d, _), .breakpoint(let d, _), .editCookies(let d, _): d == .request default: true }
  }
  static func isRO(_ k: ActKind) -> Bool {
    switch k { case .delay, .returnHandwritten, .returnPreset, .closeConnection, .returnConnectTunnel, .noDecrypt, .magicString: true default: false }
  }
  static func member(of c: RuleValidationError.Code) -> String { [.conditionNameRequired, .unexpectedConditionName, .invalidConditionName].contains(c) ? "name" : c == .invalidOperator ? "op" : "value" }
  static func issues(of e: RuleValidationError, single: Bool = false) -> [MCPIss] {
    let f = switch e.field {
    case .name: "name" case .scheme, .hostPattern, .port, .method, .path, .statusRange, .conditions: "match" case .conditionRow(let i): "conditions.rows[\(i)].\(member(of: e.code))"
    case .action(let i): (single ? "action" : "actions[\(i)]") + ([.invalidQueryEdit, .invalidCookieEdit].contains(e.code) ? ".operations" : "") default: "actions"
    }
    let pass: Set<RuleValidationError.Code> = [.actionNotAllowedAtCompletion, .conditionNameRequired, .unexpectedConditionName, .invalidConditionName, .invalidConditionValue, .invalidOperator, .tooManyConditions]
    return [.init(field: f, issue: pass.contains(e.code) ? e.code.rawValue : DraftIss(e).rawValue)]
  }
  static func group(of spec: MCPConditionsSpec, occ: Occurrence, defMode: CMode, lim: RLim, issues: inout [MCPIss]) -> CGrp? {
    let b0 = issues.count
    var m = defMode
    if let w = spec.mode { if let p = CMode(rawValue: w) { m = p } else { issues.append(.init(field: "conditions.mode", issue: "invalid_value")) } }
    guard spec.rows.count <= lim.ruleConditionRows else {
      issues.append(.init(field: "conditions.rows", issue: "tooManyConditions"))
      return nil
    }
    var rows: [CRow] = []
    for (i, r) in spec.rows.enumerated() {
      let p = "conditions.rows[\(i)]", f = CField(rawValue: r.field), op = COp(rawValue: r.op).flatMap { $0.isLegacyOnly ? nil : $0 }
      if f == nil { issues.append(.init(field: "\(p).field", issue: "invalid_value")) }
      if op == nil { issues.append(.init(field: "\(p).op", issue: "invalid_value")) }
      guard let f, let op else { continue }
      let row = CRow(field: f, name: r.name?.nilIfEmpty, op: op, value: r.value, caseSensitive: r.caseSensitive)
      rows.append(row)
      if let e = probeErr(Rule(id: UUID(), name: "p", enabled: false, order: 0, conditions: .init(rows: [row]), actions: [.init(.mark(.init(background: "#FF0000")))]), lim) {
        issues.append(.init(field: "\(p).\(member(of: e.code))", issue: e.code.rawValue))
      }
    }
    return issues.count == b0 ? CGrp(mode: m, occurrence: occ, rows: rows) : nil
  }
  static func parseAction(_ act: [String: MCPVal], existing ex: ActKind?, prefix: String, lim: RLim, issues: inout [MCPIss]) -> ActKind? {
    let b0 = issues.count
    func s(_ k: String) -> String? { act[k]?.stringValue }
    func ss(_ k: String, _ set: (String) -> Void) { if let v = s(k) { set(v) } }
    func bb(_ k: String, _ set: (Bool) -> Void) { if let v = act[k]?.boolValue { set(v) } }
    func bad(_ sub: String, _ msg: String = "invalid_value") { issues.append(.init(field: "\(prefix).\(sub)", issue: msg)) }
    func pick<T>(_ k: String, _ map: (String) -> T?, _ set: (T) -> Void) { ss(k) { if let x = map($0) { set(x) } else { bad(k) } } }
    func flag(_ d: [String: MCPVal], _ k: String, _ sub: String) -> Bool? {
      guard let v = d[k] else { return nil }
      if let r = v.boolValue { return r }
      bad(sub)
      return nil
    }
    func dir(_ def: MsgDir) -> MsgDir {
      var o = def
      pick("direction", MsgDir.init) { o = $0 }
      return o
    }
    func dr(_ t: ActType) -> (ActDraft, Bool) { ex.flatMap { ActType($0) == t ? (ActDraft(action: RAct($0)), true) : nil } ?? (ActDraft(type: t), false) }
    func fin(_ d: ActDraft, _ mf: (ActField) -> String) -> ActKind? {
      let r = d.buildForm(limits: lim)
      r.issues.forEach { bad(mf($0.key), $0.value.rawValue) }
      return issues.count == b0 ? r.action?.kind : nil
    }
    guard let type = s("type") else {
      bad("type", "unsupported_type")
      return nil
    }
    switch type {
    case "map_remote":
      var (d, same) = dr(.mapRemote)
      pick("target_scheme", { RuleTargetScheme(rawValue: $0.low) }) { d.remote.targetScheme = $0 }
      ss("target_host") { d.remote.targetHost = $0.trimmed }
      if let v = act["target_port"]?.intValue { d.remote.targetPort = String(v) } else if !same { d.remote.targetPort = String(HTTPAuthority.defaultPort(scheme: d.remote.targetScheme.rawValue)) }
      ss("path") { (d.remote.pathChoice, d.remote.replacementPath) = $0.isEmpty ? (.preserve, "") : (.replace, $0) }
      bb("preserve_credentials") { d.remote.preserveCredentials = $0 }
      return fin(d) { $0 == .targetHost ? "target_host" : $0 == .targetPort ? "target_port" : "path" }
    case "edit_headers":
      var (side, ops): (MsgDir, [HeaderEdit]) = if case .editHeaders(let x, let c)? = ex { (x, c) } else { (.request, []) }
      side = dir(side)
      if let raw = act["operations"]?.arrayValue {
        ops = raw.compactMap { m in
          guard let op = m["op"]?.stringValue, let nm = m["name"]?.stringValue else { return nil }
          let v = m["value"]?.stringValue ?? ""
          return switch op { case "set": .set(name: nm, value: v) case "add": .append(name: nm, value: v) case "remove": .remove(name: nm) default: nil }
        }
      }
      for (i, op) in ops.enumerated() { if let e = ActDraft.issue(.editHeaders(direction: side, operations: [op]), lim) { bad("operations[\(i)]", e.rawValue) } }
      return issues.count == b0 ? .editHeaders(direction: side, operations: ops) : nil
    case "rewrite_body":
      let prev: MsgDir = if case .rewriteBody(let x, _)? = ex { x } else { .request }
      let side = dir(prev), target: ActType = side == .request ? .rewriteRequestBody : .rewriteResponseBody
      var d = if case .rewriteBody? = ex { ActDraft(action: RAct(ex!)) } else { ActDraft(type: target) }
      d.setType(target)
      ss("find") { d.body.find = $0 }
      ss("replace") { d.body.replacement = $0 }
      pick("syntax", { $0 == "literal" || $0 == "text" ? .text : $0 == "regex" ? .regex : nil }) { d.body.syntax = $0 }
      bb("case_sensitive") { d.body.caseSensitive = $0 }
      pick("scope", BodyReplaceScope.init) { d.body.scope = $0 }
      return fin(d) { $0 == .bodyFind ? "find" : "replace" }
    case "rewrite_status":
      var (d, _) = dr(.rewriteStatus)
      if let c = act["status"]?.intValue { d.status.status = "\(c)\(s("reason")?.nilIfEmpty.map { " " + $0 } ?? "")" }
      bb("include_local_responses") { d.status.includeLocalResponses = $0 }
      return fin(d) { _ in "status" }
    case "mark":
      var (d, _) = dr(.mark)
      if ex == nil { d.mark.background = MarkPalette.presets[0].lightHex }
      ss("color") { v in d.mark.background = MarkPalette.presets.first { $0.name.rawValue == v.low }?.lightHex ?? v }
      ss("text") { d.mark.text = $0 }
      ss("text_color") { d.mark.foreground = $0.nilIfEmpty }
      return fin(d) { $0 == .markColor ? "color" : $0 == .markForeground ? "text_color" : "text" }
    case "comment":
      var (d, _) = dr(.comment)
      if ex == nil { d.comment.caseSensitive = true }
      pick("mode", { cModes[$0] }) { d.comment.mode = $0 }
      ss("text") { d.comment.text = $0 }
      ss("replace") { d.comment.replacement = $0 }
      bb("case_sensitive") { d.comment.caseSensitive = $0 }
      return fin(d) { $0 == .commentReplacement ? "replace" : "text" }
    case "modify_url":
      var e = URLEditAction(mode: .set, find: s("find") ?? "", replacement: s("replacement") ?? "")
      pick("mode", { uModes[$0] }) { e.mode = $0 }
      (e.caseSensitive, e.preserveCredentials) = (flag(act, "case_sensitive", "case_sensitive") ?? false, flag(act, "preserve_credentials", "preserve_credentials") ?? false)
      return issues.count == b0 ? .modifyURL(e) : nil
    case "modify_query", "edit_cookies":
      let (isQ, side) = (type == "modify_query", type == "modify_query" ? MsgDir.request : dir(.request))
      var rs: [KeyedRow] = []
      for (i, it) in (act["operations"]?.arrayValue ?? []).enumerated() {
        let m = it.objectValue ?? [:], ms: (String) -> String = { m[$0]?.stringValue ?? "" }
        guard let meth = m["op"]?.stringValue.flatMap({ kOps[$0] }), isQ || meth != .add else {
          bad("operations[\(i)].op")
          continue
        }
        let cs = flag(m, "case_sensitive", "operations[\(i)].case_sensitive") ?? false
        let v = meth == .appendToValue ? (m["text"]?.stringValue ?? ms("value")) : meth == .findReplace ? ms("find") : meth == .regex ? ms("pattern") : ms("value")
        rs.append(.init(op: meth, key: ms("name"), val: v, rep: ms("replacement"), cs: cs))
      }
      guard issues.count == b0 else { return nil }
      return isQ ? .modifyQuery(.init(operations: rs.map { $0.queryEdit() })) : .editCookies(direction: side, operations: rs.map { $0.cookieEdit() })
    default:
      bad("type", "unsupported_type")
      return nil
    }
  }
  static func unpackMatch(_ r: Rule?) -> MatchState {
    let ld: (RuleMatcher, CMode)? = switch r?.oldEditorForm { case .legacy(let s): (s.matcher, s.mode) case .annotation(let a): (a.matcher, a.mode) case nil: nil }
    guard let (m, mode) = ld else { return MatchState() }
    let sc = m.scheme?.low
    var st = MatchState(
      scheme: sc == "http" || sc == "https" ? sc : nil, syntax: m.hostSyntax, host: m.hostPattern ?? "",
      method: m.method ?? "", port: m.port, low: m.statusRange?.lowerBound, high: m.statusRange?.upperBound, mode: mode)
    switch m.path {
    case .any: break
    case .exact(let v), .prefix(let v):
      let pre = if case .prefix = m.path { true } else { false }
      st.path = m.hostSyntax == .literal ? v
        : m.hostSyntax == .wildcard ? v.unicodeScalars.map { ($0 == "*" || $0 == "?" || $0 == "\\" ? "\\" : "") + String($0) }.joined() + (pre ? "*" : "")
        : NSRegularExpression.escapedPattern(for: v) + (pre ? ".*" : "")
      if m.hostSyntax == .literal { st.pathPre = pre }
    case .wildcard(let v), .regex(let v):
      let ps: PatternSyntax = if case .wildcard = m.path { .wildcard } else { .regex }
      (st.syntax, st.mixed, st.path) = (m.hostSyntax == .literal ? ps : m.hostSyntax, m.hostSyntax == .literal ? m.hostPattern != nil : m.hostSyntax != ps, v)
    }
    return st
  }
  static func parseMatch(_ raw: [String: MCPVal]?, existing ex: Rule?, lim: RLim, issues: inout [MCPIss]) -> (RuleMatcher, CMode)? {
    let b0 = issues.count
    var st = unpackMatch(ex)
    func bad(_ f: String, _ msg: String = "invalid_value") { issues.append(.init(field: "match.\(f)", issue: msg)) }
    if let raw {
      func s(_ k: String) -> String? { raw[k]?.stringValue }
      func pick<T>(_ k: String, _ f: (String) -> T?, _ set: (T) -> Void) { if let v = s(k) { if let x = f(v) { set(x) } else { bad(k) } } }
      pick("scheme", { (v: String) -> String?? in v.low == "any" ? .some(nil) : (v.low == "http" || v.low == "https" ? .some(v.low) : nil) }) { st.scheme = $0 }
      if let v = s("host") { st.host = v }
      if let v = raw["port"]?.intValue { st.port = v }
      if let v = s("method") { st.method = v }
      pick("syntax", PatternSyntax.init) { (st.syntax, st.mixed) = ($0, false) }
      if let v = s("path") {
        st.path = v
        if v.isEmpty { st.pathPre = false }
      }
      if let v = raw["status_min"]?.intValue { st.low = v }
      if let v = raw["status_max"]?.intValue { st.high = v }
      pick("mode", CMode.init) { st.mode = $0 }
    }
    func chk(_ f: String, _ m: RuleMatcher) {
      do { try m.validate(limits: lim) } catch let e as RuleValidationError { bad(f, DraftIss(e).rawValue) } catch { bad(f, "headerInvalid") }
    }
    let th = st.host.trimmed
    var m = RuleMatcher(scheme: st.scheme, hostPattern: th.nilIfEmpty, port: st.port, method: st.method.trimmed.nilIfEmpty, hostSyntax: th.isEmpty ? .literal : st.syntax)
    chk("host", .init(hostPattern: m.hostPattern, hostSyntax: m.hostSyntax))
    if let p = st.port { chk("port", .init(port: p)) }
    chk("method", .init(method: m.method))
    m.path = st.path.isEmpty ? .any : st.syntax == .wildcard ? .wildcard(st.path) : st.syntax == .regex ? .regex(st.path) : st.pathPre ? .prefix(st.path) : .exact(st.path)
    chk("path", .init(path: m.path))
    if let lo = st.low, let hi = st.high {
      if lo > hi { bad("status_range", "invalidStatusRange") } else { (m.statusRange, _) = (lo...hi, chk("status_range", .init(statusRange: lo...hi))) }
    } else if st.low != nil || st.high != nil { bad("status_range", "required") }
    if st.mixed { bad("path", "mixedSyntax") }
    return issues.count == b0 ? (m, st.mode) : nil
  }
  static func matchJSON(of r: Rule) -> MCPVal {
    let st = unpackMatch(r)
    return jo(("scheme", st.scheme), ("host", st.host.nilIfEmpty), ("port", st.port), ("method", st.method.nilIfEmpty),
      ("path", st.path.nilIfEmpty), ("path_mode", !st.path.isEmpty && st.syntax == .literal ? (st.pathPre ? "prefix" : "exact") : nil),
      ("syntax", (!st.host.isEmpty || !st.path.isEmpty) ? st.syntax.rawValue : nil), ("status_min", st.low), ("status_max", st.high),
      ("mode", r.conditions.mode == .all ? nil : r.conditions.mode.rawValue))
  }
  static func plural(_ n: Int, _ w: String) -> String { "\(n) \(w)\(n == 1 ? "" : "s")" }
  static func summary(of a: RAct) -> MCPSum {
    func mk(_ t: String, _ d: String? = nil, _ l: String? = nil, _ f: MCPVal? = nil) -> MCPSum { .init(type: t, direction: d, isFinal: a.isFinalEffective, summary: l, fields: f) }
    func ro(_ t: String, _ x: String = "", _ d: String? = "request", _ f: MCPVal? = nil) -> MCPSum { mk(t, d, "\(t)\(x) (only editable in ProxyWoman)", f) }
    return switch a.kind {
    case .returnFile: mk("map_local") case .returnDirectory: mk("map_local_directory") case .mapRemote: mk("map_remote")
    case .editHeaders(let s, _): mk("edit_headers", s.rawValue) case .breakpoint(let s, _): mk("breakpoint", s.rawValue)
    case .rewriteBody(let s, _): mk("rewrite_body", s.rawValue) case .rewriteStatus: mk("rewrite_status", "response")
    case .mark: mk("mark") case .comment: mk("comment") case .hide: mk("hide")
    case .modifyURL(let e):
      {
        let w = uModes.first { $0.value == e.mode }?.key ?? "set"
        return mk("modify_url", "request", "modify_url \(w)" + (e.mode == .set ? " -> \(e.replacement)" : ""),
          jo(("mode", w), ("find", e.find), ("replacement", e.replacement), ("case_sensitive", e.caseSensitive), ("preserve_credentials", e.preserveCredentials)))
      }()
    case .modifyQuery(let e): mk("modify_query", "request", "modify_query (\(plural(e.operations.count, "operation")))", jo(("operations", e.operations.map { keyedOpValue(KeyedRow($0)) })))
    case .editCookies(let s, let ops): mk("edit_cookies", s.rawValue, "edit_cookies on \(s.rawValue) (\(plural(ops.count, "operation")))", jo(("operations", ops.map { keyedOpValue(KeyedRow($0)) })))
    case .delay(let ms): ro("delay", " \(ms) ms") case .returnHandwritten: ro("return_handwritten")
    case .returnPreset(let r): ro("return_preset", " \(r.preset.rawValue)") case .closeConnection(let m): ro("close_connection", " \(m.rawValue)")
    case .returnConnectTunnel: ro("return_connect_tunnel") case .noDecrypt: ro("no_decrypt")
    case .magicString(let t): ro("magic_string", " \(t)", a.kind.direction?.rawValue, jo(("text", t)))
    }
  }
  static func keyedOpValue(_ r: KeyedRow) -> MCPVal {
    let op = kOps.first { $0.value == r.op }?.key ?? "set"
    return switch r.op {
    case .remove: jo(("op", op), ("name", r.key)) case .appendToValue: jo(("op", op), ("name", r.key), ("text", r.val))
    case .findReplace: jo(("op", op), ("name", r.key.nilIfEmpty), ("find", r.val), ("replacement", r.rep), ("case_sensitive", r.cs))
    case .regex: jo(("op", op), ("name", r.key.nilIfEmpty), ("pattern", r.val), ("replacement", r.rep), ("case_sensitive", r.cs))
    default: jo(("op", op), ("name", r.key), ("value", r.val))
    }
  }
  static func summary(of r: Rule, order: Int) -> MCPRuleSummary {
    let acts = r.actions.map(summary(of:)), (t, d, m, txt, cs): (String, String?, MCPVal, String, MCPVal?)
    switch (r.oldEditorForm, acts.first) {
    case (.annotation(let a)?, let o?):
      let tail = switch a.kind { case .mark(let m): " -> \(m.background)" case .comment(let c): " -> " + (cModes.first { $0.value == c.mode }?.key ?? "") default: "" }
      (t, d, m, txt, cs) = (o.type, nil, matchJSON(of: r), "\(o.type): \(condLine(a.matcher, mode: a.mode))\(tail)", nil)
    case (.legacy(let s)?, let o?): (t, d, m, txt, cs) = (o.type, o.direction, matchJSON(of: r), summaryLine(of: s, type: o.type, dir: o.direction), nil)
    default: (t, d, m, txt, cs) = ("multiple", nil, .null, wholeLine(of: r, actions: acts), condsValue(of: r))
    }
    return .init(id: r.id, name: r.name, enabled: r.enabled, order: order, type: t, direction: d, match: m, summary: txt, mode: r.conditions.mode.rawValue, actions: acts, groupID: r.groupID, conditions: cs)
  }
  static func condsValue(of r: Rule) -> MCPVal? {
    guard r.conditions.rows.contains(where: { if case .current = $0.evaluationPath { true } else { false } }) else { return nil }
    let rs = r.conditions.rows.map { jo(("field", $0.field.rawValue), ("name", $0.name?.nilIfEmpty), ("op", $0.op.rawValue), ("value", $0.value), ("case_sensitive", $0.caseSensitive)) }
    return jo(("mode", r.conditions.mode.rawValue), ("rows", rs))
  }
  static func summaryLine(of r: SimpleRule, type: String, dir: String?) -> String {
    var l = type + (dir.map { " on \($0)" } ?? "")
    let note = r.mode != .all && r.matcher != RuleMatcher() ? ", match mode \(r.mode.rawValue)" : ""
    if case .mapLocal(let x) = r.action { return "\(l), status \(x.status)\(note)" }
    if case .mapLocalDirectory = r.action { return l + note }
    l += ": " + condLine(r.matcher, mode: r.mode)
    switch r.action {
    case .mapRemote(let rm): l += " -> " + HTTPAuthority.origin(scheme: rm.targetScheme, host: rm.targetHost, port: rm.targetPort, lowercasingScheme: false)
    case .rewriteStatus(let rs): l += " -> status \(rs.status)" case .editHeaders(_, let ops): l += " (\(plural(ops.count, "header change")))"
    default: break
    }
    return l
  }
  static func wholeLine(of r: Rule, actions: [MCPSum]) -> String {
    let steps = actions.map { $0.type + ($0.direction.map { " on \($0)" } ?? "") + ($0.isFinal ? " (final)" : "") }
    var l = "\(plural(actions.count, "action")): " + steps.joined(separator: ", "), p = r
    (p.conditions.occurrence, p.actions) = (.any, [.init(.rewriteStatus(.init(status: 200)))])
    l += p.simple.map { "; match: " + condLine($0.matcher, mode: r.conditions.mode) } ?? "; match: \(plural(r.conditions.rows.count, "condition row")), mode \(r.conditions.mode.rawValue)"
    if case .times(let x) = r.conditions.occurrence { l += "; occurrence \(x.lowerBound)-\(x.upperBound)" }
    return l
  }
  static func condLine(_ m: RuleMatcher, mode: CMode) -> String {
    if m == RuleMatcher() { return "any request" }
    if mode == .all {
      var l = RulePresentation.matcherURL(m)
      if let r = m.statusRange { l += " [status \(r.lowerBound)-\(r.upperBound)]" }
      switch (m.hostSyntax, m.path) { case (.wildcard, _), (.literal, .wildcard): l += " (wildcard)" case (.regex, _), (.literal, .regex): l += " (regex)" default: break }
      return l
    }
    let path: String? = switch m.path { case .any: nil case .exact(let v): "path \(v)" case .prefix(let v): "path \(v)*" case .wildcard(let v): "path \(v) (wildcard)" case .regex(let v): "path \(v) (regex)" }
    let ps = [
      m.scheme.map { "scheme \($0)" }, m.hostPattern.map { "host \($0)\(m.hostSyntax == .literal ? "" : " (\(m.hostSyntax.rawValue))")" },
      m.port.map { "port \($0)" }, m.method.map { "method \($0)" }, path, m.statusRange.map { "status \($0.lowerBound)-\($0.upperBound)" },
    ].compactMap { $0 }
    return "\(mode == .any ? "any" : "none") of [\(ps.joined(separator: ", "))]"
  }
}
