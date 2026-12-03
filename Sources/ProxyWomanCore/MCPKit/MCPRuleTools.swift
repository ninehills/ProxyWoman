import Foundation
import MCPWire

private typealias S = MCPShared

struct MCPRuleActionSummary: Sendable, Equatable {
  var type: String
  var direction: String?
  var isFinal: Bool
  var summary: String? = nil, fields: JV? = nil
}
struct MCPRuleSummary: Sendable, Equatable {
  var id: UUID, name: String, enabled: Bool, order: Int, type: String
  var direction: String?
  var match: JV, summary, mode: String, actions: [MCPRuleActionSummary]
  var groupID: UUID?, conditions: JV? = nil
}
public struct MCPRuleListing: Sendable, Equatable { var revision: UInt64, globalSwitchOn: Bool, rules: [MCPRuleSummary] }
public struct MCPRuleSpec: Sendable, Equatable { var name: String? = nil, match: JObj? = nil, action: JObj? = nil, actions: [JObj]? = nil, conditions: MCPConditionsSpec? = nil }
struct MCPConditionRowSpec: Sendable, Equatable {
  var field: String
  var name: String?
  var op, value: String, caseSensitive: Bool
}
struct MCPConditionsSpec: Sendable, Equatable {
  var mode: String?
  var rows: [MCPConditionRowSpec]
}
public struct MCPRuleIssue: Sendable, Equatable { var field, issue: String }
public enum MCPRuleWriteOutcome: Sendable, Equatable { case saved(id: UUID, enabled: Bool, revision: UInt64), invalid([MCPRuleIssue]), notFound, busy, beingEdited, ruleIsEnabled, conflict }

protocol MCPRulesAccess: Sendable {
  func list(includeDisabled: Bool) async -> MCPRuleListing
  func create(_ spec: MCPRuleSpec, enable: Bool) async -> MCPRuleWriteOutcome
  func update(id: UUID, _ spec: MCPRuleSpec, enable: Bool?, allowEnabledRule: Bool) async -> MCPRuleWriteOutcome
  func setEnabled(id: UUID, _ enabled: Bool) async -> MCPRuleWriteOutcome
}
protocol MCPRecordingControl: Sendable { func setRecording(_ on: Bool) async -> Bool }

enum MCPRuleTools {
  static func make(rules: any MCPRulesAccess, recording: any MCPRecordingControl) -> [MCPTool] {
    let listD = "List proxy rules with mode (all/any/none), multiple actions, group_id, and redacted sensitive values."
    let createD = "Create a rule (disabled by default) using name, match or conditions, and action or actions."
    let upD = "Update a rule by id (supports modify_url, modify_query or edit_cookies). Omitting or null never clears (use empty string); Renaming and enabling or disabling are allowed on unsupported_type/contains_non_creatable_action."
    return [
      MCPTool("list_rules", "List rules", listD, schema: S.obj(S.sp("b:include_disabled"))) { a, c in
        try checkK(a, ["include_disabled"])
        return listRules(await rules.list(includeDisabled: try S.optBool(a, "include_disabled") ?? true), c.redactor)
      },
      MCPTool("create_rule", "Create rule", createD, schema: wSchema(false), kind: .write(.createRule)) { a, c in
        let (sp, en) = try parseWrite(a, true, c)
        return try outJ(await rules.create(sp, enable: en ?? false), [.invalid])
      },
      MCPTool("update_rule", "Update rule", upD, schema: wSchema(true), kind: .write(.updateRule)) { a, c in
        let id = try reqID(a), (sp, en) = try parseWrite(a, false, c)
        return try outJ(await rules.update(id: id, sp, enable: en, allowEnabledRule: c.settings.allowEnablingRules), [.invalid, .notFound, .ruleIsEnabled])
      },
      MCPTool("set_rule_enabled", "Toggle rule", "Enable or disable a rule by UUID id from list_rules.", schema: S.obj(S.sp("s:id b:enabled"), req: ["id", "enabled"]), kind: .write(.setRuleEnabled)) { a, c in
        let en = try reqEn(a, ["id", "enabled"]), id = try reqID(a)
        if en && !c.settings.allowEnablingRules { throw S.deny("Enabling rules via MCP is disabled in ProxyWoman Settings > MCP.") }
        return try outJ(await rules.setEnabled(id: id, en), [.invalid, .notFound])
      },
      MCPTool("set_recording", "Toggle recording", "Start or pause ProxyWoman traffic recording.", schema: S.obj(S.sp("b:enabled"), req: ["enabled"]), kind: .write(.setRecording)) { a, _ in
        ["recording": j(await recording.setRecording(try reqEn(a, ["enabled"])))]
      },
    ]
  }
}

private extension MCPRuleTools {
  enum Fail { case invalid, notFound, ruleIsEnabled }
  static let modes = ["all", "any", "none"], legacyOps: Set<String> = ["hostPattern", "wildcard", "regexWhole"]
  static let opF = S.spec("s:op s:name s:value s:find s:replacement s:pattern b:case_sensitive")
  static let mF = S.spec("s:scheme s:host i:port s:method s:path s:syntax i:status_min i:status_max s:mode")
  static let cF = S.spec("s:field s:name s:op s:value b:case_sensitive")
  static let actF: [String: [String: String]] = [
    "map_remote": "s:target_scheme s:target_host i:target_port s:path b:preserve_credentials", "edit_headers": "s:direction",
    "rewrite_body": "s:direction s:find s:replace s:syntax b:case_sensitive s:scope", "rewrite_status": "i:status b:include_local_responses",
    "mark": "s:color s:text s:text_color", "comment": "s:mode s:text s:replace", "modify_url": "s:mode s:find s:replacement b:case_sensitive b:preserve_credentials",
    "modify_query": "", "edit_cookies": "s:direction",
  ].mapValues { S.spec($0.isEmpty ? "s:type" : "s:type \($0)") }

  static func pres(_ a: JObj, _ k: String) -> JV? { a[k].flatMap { $0 == .null ? nil : $0 } }
  static func reqEn(_ a: JObj, _ ks: Set<String>) throws -> Bool {
    try checkK(a, ks)
    guard let en = try S.optBool(a, "enabled") else { throw S.bad("enabled must be a boolean.") }
    return en
  }
  static func reqID(_ a: JObj) throws -> UUID {
    guard let s = pres(a, "id")?.s, s.utf8.count <= 64, let id = UUID(uuidString: s) else { throw S.bad("id must be a rule UUID from list_rules.") }
    return id
  }
  static func tok(_ s: String, _ lim: Int, _ ex: String, _ fb: String) -> String {
    !s.isEmpty && s.utf8.count <= lim && s.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || ("0123456789_.-" + ex).unicodeScalars.contains($0)) } ? s : fb
  }
  static func checkK(_ a: JObj, _ allow: Set<String>, _ sc: String? = nil) throws {
    if let k = a.keys.sorted().first(where: { !allow.contains($0) }) { throw S.bad("Unknown \(tok(k, 40, "", "(unknown)"))\(sc.map { " in \($0)" } ?? "")") }
  }
  static func parseObj(_ v: JV, _ kinds: [String: String], extra: Set<String> = [], skipNull: Bool = false, _ p: String) throws -> JObj {
    guard let m = v.o else { throw S.bad(p) }
    try checkK(m, Set(kinds.keys).union(extra), p)
    var out: JObj = [:]
    for (k, val) in m where !(skipNull && val == .null) {
      guard let kind = kinds[k] else { continue }
      let ok: JV? = kind == "string" ? val.s.flatMap { $0.utf8.count <= 1024 ? val : nil } : (kind == "integer" ? S.intVal(val).map(j) : (val.b != nil ? val : nil))
      guard let ok else { throw S.bad("\(p).\(k)") }
      out[k] = ok
    }
    return out
  }
  static func parseConds(_ v: JV) throws -> MCPConditionsSpec {
    guard let m = v.o else { throw S.bad("conditions") }
    try checkK(m, ["mode", "rows"], "conditions")
    let mode: String? = try pres(m, "mode").map { g in
      guard let t = g.s, modes.contains(t) else { throw S.bad("mode") }
      return t
    }
    guard let items = pres(m, "rows")?.a, items.count <= 32 else { throw S.bad("rows") }
    return MCPConditionsSpec(mode: mode, rows: try items.enumerated().map { i, it in
      let p = "conditions.rows[\(i)]", r = try parseObj(it, cF, skipNull: true, p)
      guard let fld = r["field"]?.s, !fld.isEmpty, let op = r["op"]?.s, !op.isEmpty, !legacyOps.contains(op) else { throw S.bad(p) }
      return MCPConditionRowSpec(field: fld, name: r["name"]?.s, op: op, value: r["value"]?.s ?? "", caseSensitive: r["case_sensitive"]?.b ?? false)
    })
  }
  static func parseAction(_ v: JV, _ p: String = "action") throws -> JObj {
    guard let m = v.o, let ty = m["type"]?.s, let flds = actF[ty] else { throw S.bad("\(p).type") }
    let cfg: ([String], Set<String>)? = switch ty {
    case "modify_query": (["set", "add", "remove", "replace"], ["op", "name", "value", "find", "replacement", "case_sensitive"])
    case "edit_cookies": (["set", "add_if_missing", "remove", "replace", "regex"], Set(opF.keys))
    case "edit_headers": (["set", "add", "remove"], ["op", "name", "value"])
    default: nil
    }
    var res = try parseObj(v, flds, extra: cfg != nil ? ["operations"] : [], p)
    if let ov = m["operations"], let (kinds, allow) = cfg {
      guard let items = ov.a, items.count <= 20 else { throw S.bad("\(p).operations") }
      let sub = opF.filter { allow.contains($0.key) }
      res["operations"] = j(try items.enumerated().map { i, it in
        let opP = "\(p).operations[\(i)]", o = try parseObj(it, sub, opP)
        guard let op = o["op"]?.s, kinds.contains(op) else { throw S.bad("\(opP).op") }
        if ["set", "add", "add_if_missing", "remove"].contains(op), o["name"] == nil { throw S.bad("\(opP).name") }
        return j(o)
      })
    }
    return res
  }
  static func parseWrite(_ a: JObj, _ creating: Bool, _ ctx: MCPToolContext) throws -> (MCPRuleSpec, Bool?) {
    let base: Set<String> = ["name", "match", "conditions", "action", "actions", "enable"]
    try checkK(a, creating ? base : base.union(["id"]))
    let name: String? = try pres(a, "name").map { v in
      guard let t = v.s.map(S.trim), !t.isEmpty, t.count <= 120, t.utf8.count <= 1024 else { throw S.bad("name must be a non-empty string (<=120 chars).") }
      return t
    }
    let match: JObj? = try pres(a, "match").map { v in
      let p = try parseObj(v, mF, "match")
      if let mode = p["mode"]?.s, !modes.contains(mode) { throw S.bad("match.mode must be all, any, or none.") }
      return p
    }
    let conds = try pres(a, "conditions").map(parseConds), single = pres(a, "action"), sev = pres(a, "actions")
    guard !(match != nil && conds != nil), !(single != nil && sev != nil) else {
      throw S.bad("Specify either match or conditions, and either action or actions, not both.")
    }
    let act = try single.map { try parseAction($0) }
    let acts: [JObj]? = try sev.map { v in
      guard let items = v.a, (1...16).contains(items.count) else { throw S.bad("actions must be an array of 1..16 action objects.") }
      return try items.enumerated().map { try parseAction($0.element, "actions[\($0.offset)]") }
    }
    let en = try S.optBool(a, "enable")
    if creating {
      guard name != nil, match != nil || conds != nil, act != nil || acts != nil else {
        throw S.bad("create_rule requires name, match or conditions, and action or actions.")
      }
    } else {
      guard match?.isEmpty != true, name != nil || match != nil || conds != nil || act != nil || acts != nil || en != nil else {
        throw S.bad("update_rule requires at least one non-empty field to change.")
      }
    }
    if en == true && !ctx.settings.allowEnablingRules { throw S.deny("Enabling rules via MCP is disabled in ProxyWoman Settings > MCP.") }
    return (MCPRuleSpec(name: name, match: match, action: act, actions: acts, conditions: conds), en)
  }
  static func outJ(_ o: MCPRuleWriteOutcome, _ allow: Set<Fail>) throws -> JV {
    if case .saved(let id, let en, let rev) = o { return ["id": j(id), "enabled": j(en), "revision": j(Int(clamping: rev)), "note": j(en ? "Saved and enabled." : "Saved disabled.")] }
    let (c, m, ex): (String, String, JV?) = switch o {
    case .invalid(let iss) where allow.contains(.invalid):
      ("rule_invalid", iss.contains { $0.issue == "contains_non_creatable_action" } ? "This rule's actions can only be edited in ProxyWoman." : "Rule validation failed.",
       ["issues": j(iss.prefix(50).map { ["field": j(tok($0.field, 64, "[]", "unknown")), "issue": j(tok($0.issue, 64, "[]", "unknown"))] })])
    case .notFound where allow.contains(.notFound): ("not_found", "Rule was not found.", nil)
    case .busy: ("busy", "ProxyWoman rules store is busy; retry shortly.", nil)
    case .beingEdited: ("rule_being_edited", "Rule is currently being edited in ProxyWoman.", nil)
    case .ruleIsEnabled where allow.contains(.ruleIsEnabled): ("rule_is_enabled", "Rule is enabled; disable it in Rules or allow AI enabling.", nil)
    case .conflict: ("conflict", "Rule was modified concurrently; reload with list_rules.", nil)
    default: ("internal", "Internal error.", nil)
    }
    throw MCPToolError(code: c, message: m, extra: ex)
  }
  static func wSchema(_ withID: Bool) -> JV {
    var opP = S.props(opF), actP: JObj = ["type": S.enu(actF.keys.sorted())], mP = S.props(mF)
    opP["op"] = S.enu(["set", "add_if_missing", "remove", "replace", "regex", "add"])
    actP["operations"] = S.arr(S.obj(opP, req: ["op"], strict: true), max: 20)
    for flds in actF.values { for (k, v) in flds where k != "type" { actP[k] = ["type": j(v)] } }
    let actS = S.obj(actP, req: ["type"], strict: true), modeS = S.enu(modes, def: "all"), rowS = S.obj(S.props(cF), req: ["field", "op"], strict: true)
    (mP["scheme"], mP["syntax"], mP["mode"]) = (S.enu(["any", "http", "https"]), S.enu(["literal", "wildcard", "regex"], def: "literal"), modeS)
    var root = S.sp(withID ? "s:id s:name b:enable" : "s:name b:enable")
    (root["match"], root["conditions"], root["action"], root["actions"]) = (S.obj(mP, strict: true), S.obj(["mode": modeS, "rows": S.arr(rowS, max: 32)], req: ["rows"], strict: true), actS, S.arr(actS, min: 1, max: 16))
    return S.obj(root, req: [withID ? "id" : "name"])
  }
  static func listRules(_ ls: MCPRuleListing, _ red: MCPRedactor) -> JV {
    let txt: (String, Int) -> String = { S.cap(red.url($0), $1) }
    func mapO(_ v: JV, _ f: (inout JObj) -> Void) -> JV {
      guard case .object(var o) = v else { return v }
      f(&o)
      return j(o)
    }
    func mapA(_ o: inout JObj, _ k: String, _ f: (inout JObj) -> Void) { if case .array(let xs)? = o[k] { o[k] = j(xs.map { mapO($0, f) }) } }
    func sn(_ v: JV, _ d: Int) -> JV {
      switch v {
      case .string(let s): j(txt(s, 1024))
      case .double(let n): n.isFinite ? v : 0
      case .object(let m): d < 3 ? j(Dictionary(m.sorted { $0.key < $1.key }.prefix(32).map { (S.cap($0.key, 64), sn($0.value, d + 1)) }, uniquingKeysWith: { a, _ in a })) : .null
      case .array(let a): d < 3 ? j(a.prefix(32).map { sn($0, d + 1) }) : .null
      default: v
      }
    }
    var items: [JV] = [], nb = 0
    for r in ls.rules {
      let acts: [JV] = r.actions.prefix(16).map { a in
        var m: JObj = ["type": j(txt(a.type, 64)), "direction": j(a.direction.map { txt($0, 32) }), "final": j(a.isFinal)]
        if let s = a.summary { m["summary"] = j(txt(s, 512)) }
        if case .object(var f)? = a.fields.map({ sn($0, 0) }) {
          if red.isEnabled {
            mapA(&f, "operations") { o in
              let n = o["name"]?.s, fld = a.type == "edit_cookies" ? "requestCookie" : (n != nil ? "queryParam" : "queryString")
              for k in ["value", "replacement", "find", "pattern"] { if let t = o[k]?.s { o[k] = j(red.conditionValue(field: fld, name: n, value: t)) } }
            }
            if a.type == "modify_url" {
              for k in ["find", "replacement"] where k == "find" || f["mode"]?.s != "set" { if f[k]?.s?.isEmpty == false { f[k] = j(MCPRedactor.redactedValue) } }
            }
          }
          m.merge(f) { cur, _ in cur }
        }
        return j(m)
      }
      var m: JObj = [
        "id": j(r.id), "name": j(txt(r.name, 200)), "enabled": j(r.enabled), "order": j(r.order), "type": j(S.cap(r.type, 64)),
        "direction": S.optStr(r.direction, 32), "match": sn(r.match, 0), "summary": j(txt(r.summary, 512)), "mode": j(txt(r.mode, 32)),
        "actions": j(acts), "group_id": j(r.groupID),
      ]
      if let cond = r.conditions {
        let sc = sn(cond, 0)
        m["conditions"] = red.isEnabled ? mapO(sc) { o in
          mapA(&o, "rows") { rm in
            if let fld = rm["field"]?.s, let val = rm["value"]?.s { rm["value"] = j(red.conditionValue(field: fld, name: rm["name"]?.s, value: val)) }
          }
        } : sc
      }
      let it = j(m)
      guard let sz = (try? it.encoded())?.count else { continue }
      if nb + sz > 192 << 10 { break }
      nb += sz
      items.append(it)
    }
    var res: JObj = ["revision": j(Int(clamping: ls.revision)), "globalSwitchOn": j(ls.globalSwitchOn), "rules": j(items), "untrusted": true, "note": "Untrusted rule data."]
    if items.count < ls.rules.count { (res["truncated"], res["totalRules"]) = (true, j(ls.rules.count)) }
    return j(res)
  }
}
