import Foundation

private func vErr(_ c: ValErr.Code, _ f: ValErr.Field, _ m: MutErr? = nil) -> ValErr { .init(code: c, field: f, mutation: m) }
private func chk(_ ok: Bool, _ c: ValErr.Code, _ f: ValErr.Field) throws { if !ok { throw vErr(c, f) } }
private func chkLen(_ s: String, _ lim: Lim, _ f: ValErr.Field) throws { try chk(s.u8n <= lim.fieldBytes, .fieldTooLong, f) }
private func mapPat(_ f: ValErr.Field, empty: ValErr.Code = .invalidRegex, big: ValErr.Code = .invalidRegex, _ body: () throws -> Void) throws {
  do { try body() }
  catch PatErr.regexTooComplex { throw vErr(.regexTooComplex, f) }
  catch PatErr.tooLong { throw vErr(big, f) }
  catch PatErr.empty { throw vErr(empty, f) }
  catch { throw vErr(.invalidRegex, f) }
}
private func chkRx(_ pat: String, _ mode: RxPat.Mode, _ ci: Bool, _ f: ValErr.Field, big: ValErr.Code = .invalidRegex) throws {
  try mapPat(f, big: big) { _ = try RxPat(pat, mode: mode, caseInsensitive: ci) }
}
extension RuleMatcher {
  func validate(limits lim: Lim = Lim()) throws {
    if let s = scheme { try chk(["http", "https"].contains(s.lo), .invalidScheme, .scheme) }
    if let hp = hostPattern {
      try chkLen(hp, lim, .hostPattern)
      switch hostSyntax {
      case .literal: try chk(HostPattern.normalizedUserPattern(hp) != nil, .invalidHostPattern, .hostPattern)
      case .wildcard:
        try chk(!hp.isEmpty && hp.u8n <= Self.maxRegexHostBytes
          && !hp.unicodeScalars.contains { $0.properties.isWhitespace || $0 == "/" }
          && (try? Wildcard(Self.wildHost(hp))) != nil, .invalidWildcard, .hostPattern)
      case .regex: try chkRx(hp, .whole, true, .hostPattern)
      }
    }
    if let port { try chk((1...65_535).contains(port), .invalidPort, .port) }
    if let method {
      try chkLen(method, lim, .method)
      try chk(MutVal.isToken(method), .invalidMethod, .method)
    }
    switch path {
    case .any: break
    case .exact(let v), .prefix(let v), .wildcard(let v):
      try chkLen(v, lim, .path)
      try chk(!v.contains("#") && !v.utf8.contains { $0 <= 32 || $0 == 127 }, .invalidPath, .path)
      if case .wildcard = path { try chk((try? Wildcard(v)) != nil, .invalidWildcard, .path) }
    case .regex(let v):
      try chkLen(v, lim, .path)
      try chkRx(v, .whole, false, .path)
    }
    if let sr = statusRange { try chk(sr.lowerBound >= 100 && sr.upperBound <= 599, .invalidStatusRange, .statusRange) }
  }
}
extension LegRule {
  func validate(limits lim: Lim = Lim()) throws {
    try chkLen(name, lim, .name)
    try matcher.validate(limits: lim)
    try valAction(AKind(migrating: action, matcher: matcher), lim, 0, chkPre: false, chkExt: false)
    if case .mapLocalDirectory = action {
      guard case .prefix(let p) = matcher.path, p.hasPrefix("/"), p.hasSuffix("/") else { throw vErr(.directoryNeedsPrefix, .path) }
    }
    if matcher.statusRange != nil { try chk(action.direction != .request, .statusRangeNotAllowed, .statusRange) }
  }
}
extension RRow {
  var legCheck: Bool {
    guard field.isLegacyField else { return false }
    return if case .unsupported = legRead { op.isLegacyOnly } else { true }
  }
  var neverMatches: Bool { legCheck && legacyMatcher == nil }
  func validate(limits lim: Lim, index idx: Int = 0) throws {
    let f = field, v = value
    if legCheck {
      let ef: ValErr.Field = switch f {
      case .scheme: .scheme
      case .host: .hostPattern
      case .port: .port
      case .method: .method
      case .pathAndQuery: .path
      case .statusCode: .statusRange
      default: .conditions
      }
      switch legRead {
      case .matcher(let m): try m.validate(limits: lim)
      case .unsupported: throw vErr(.invalidOperator, ef)
      case .badVal: throw vErr(f == .port ? .invalidPort : .invalidStatusRange, ef)
      }
      return
    }
    let rf = ValErr.Field.conditionRow(index: idx), nm = (name?.isEmpty ?? true) ? nil : name
    if f.takesName {
      if let nm {
        try chkLen(nm, lim, rf)
        if let al = CFld.allowedNames(for: f) { try chk(al.contains(nm), .invalidConditionName, rf) }
      } else { try chk(f.optName, .conditionNameRequired, rf) }
    } else { try chk(nm == nil, .unexpectedConditionName, rf) }
    if f == .magicString {
      try chkLen(v, lim, rf)
      guard let c = MagicCond.parse(v) else { throw vErr(.invalidConditionValue, rf) }
      if let p = c.regexPattern { try chkRx(p, .find, true, rf, big: .fieldTooLong) }
      return
    }
    try chk(ROp.allowed(for: f, name: nm).contains(op), .invalidOperator, rf)
    if [.isEmpty, .isNotEmpty, .exists, .doesNotExist].contains(op) { return }
    try chkLen(v, lim, rf)
    if op == .regex { return try chkRx(v, .whole, !caseSensitive, rf, big: .fieldTooLong) }
    switch f.valueKind(name: nm) {
    case .none, .text: return
    case .number:
      if f == .statusCode, [.contains, .startsWith].contains(op) { return }
      try chk(op == .inRange ? numRange(v) != nil : wholeNum(v) != nil, .invalidConditionValue, rf)
    case .date: try chk(op == .inRange ? parseDayRange(v, .current) != nil : parseDay(v, .current) != nil, .invalidConditionValue, rf)
    case .bool: try chk(v == "true" || v == "false", .invalidConditionValue, rf)
    case .choice: try chk(f.choices(name: nm).contains(v.lo), f == .scheme ? .invalidScheme : .invalidConditionValue, f == .scheme ? .scheme : rf)
    }
  }
  func validationIssue(limits lim: Lim, index idx: Int = 0) -> ValErr? {
    do {
      try validate(limits: lim, index: idx)
      return nil
    } catch let e as ValErr { return e }
    catch { return vErr(.invalidOperator, .conditionRow(index: idx)) }
  }
}
struct EditRegex: Hashable { var pattern: String, caseInsensitive: Bool }
private func valAction(_ kind: AKind, _ lim: Lim, _ idx: Int, chkPre: Bool = true, chkExt: Bool = true) throws {
  let af = ValErr.Field.action(index: idx), cap = lim.fieldBytes
  func ok(_ cond: Bool, _ c: ValErr.Code, _ f: ValErr.Field? = nil) throws { try chk(cond, c, f ?? af) }
  func chkRespHs(_ hs: [HF]) throws {
    for f in hs { try ok(f.name.u8n <= cap && f.value.u8n <= cap, .fieldTooLong, .mapHeaders) }
    do { try MutVal.chkEdits(hs.map { .append(name: $0.name, value: $0.value) }, []) }
    catch let e as MutErr { throw vErr(.invalidHeaderEdit, .mapHeaders, e) }
  }
  func chkFind(_ s: String) throws {
    try ok(!s.isEmpty, .emptyEditFind)
    try ok(s.u8n <= cap, .findTooLong)
  }
  func chkLens(_ ts: String?...) throws { try ok(!ts.compactMap { $0 }.contains { $0.u8n > cap }, .fieldTooLong) }
  func chkKVs(_ ops: [KVOp], _ nOK: (String) -> Bool, _ vOK: (String) -> Bool, _ err: ValErr.Code) throws {
    try ok(!ops.isEmpty && ops.count <= 64, err)
    for p in ops {
      if let fnd = p.find { try chkFind(fnd) }
      try chkLens(p.name, p.value)
      if let (rx, cs) = p.rx { try chkRx(rx, .find, !cs, af, big: .findTooLong) }
      try ok(((p.allowEmpty && p.name.isEmpty) || nOK(p.name)) && (p.value.map(vOK) ?? true), err)
    }
  }
  switch kind {
  case .returnFile(let l):
    try ok((200...599).contains(l.status), .invalidStatus, .mapStatus)
    try chkRespHs(l.headers)
  case .returnDirectory(let d, let pre):
    if chkPre { try RMat(path: .prefix(pre)).validate(limits: lim) }
    try ok(!d.bookmark.isEmpty && d.bookmark.count <= MDir.maxBookmarkBytes, .invalidDirectory, .directory)
    try chkLen(d.displayName, lim, .directory)
    try chkRespHs(d.headers)
    if chkPre { try ok(pre.hasPrefix("/") && pre.hasSuffix("/"), .directoryNeedsPrefix, .path) }
  case .mapRemote(let r):
    try ok(["http", "https"].contains(r.targetScheme.lo), .invalidTarget, .targetScheme)
    try chkLen(r.targetHost, lim, .targetHost)
    try ok(MutVal.hostErr(r.targetHost) == nil, .invalidTarget, .targetHost)
    try ok((1...65_535).contains(r.targetPort), .invalidTarget, .targetPort)
    if case .replace(let p) = r.path {
      try chkLen(p, lim, .targetPath)
      try ok(p.hasPrefix("/") && MutVal.pathErr(p, "GET") == nil, .invalidTarget, .targetPath)
    }
  case .editHeaders(_, let ops):
    for (i, op) in ops.enumerated() {
      let p = op.kvOp, hf = ValErr.Field.headerEdit(index: i)
      try ok(p.name.u8n <= cap && (p.value?.u8n ?? 0) <= cap, .fieldTooLong, hf)
      do { try MutVal.chkEdits([op]) }
      catch let e as MutErr { throw vErr(.invalidHeaderEdit, hf, e) }
      if chkExt {
        if let fnd = p.find {
          try chkFind(fnd)
          try chkLens(p.value)
        }
        if let (rx, cs) = p.rx { try chkRx(rx, .find, !cs, af, big: .findTooLong) }
      }
    }
  case .rewriteBody(_, let rw):
    guard rw.hasPat else {
      if rw.operation == .setValue { try chkLen(rw.replacement, lim, .bodyReplacement) }
      return
    }
    if rw.operation == .streamReplace {
      guard let raw = rw.streamJSONPath else { throw vErr(.invalidStreamJSONPath, .streamJSONPath) }
      try chkLen(raw, lim, .streamJSONPath)
      try ok(JSONPath.parse(raw) != nil, .invalidStreamJSONPath, .streamJSONPath)
    }
    try ok(!rw.find.isEmpty, .emptyFind, .bodyFind)
    try ok(rw.find.u8n <= BAct.maxFindBytes, .findTooLong, .bodyFind)
    try chkLen(rw.replacement, lim, .bodyReplacement)
    try mapPat(.bodyFind, empty: .emptyFind, big: .findTooLong) {
      _ = try RxPat(rw.find, mode: rw.effSyntax == .regex ? .find : .literal, caseInsensitive: !rw.caseSensitive)
    }
  case .rewriteStatus(let rw):
    try ok((200...599).contains(rw.status) && (rw.reason.map { $0.count + 4 <= RewriteStatusAction.maxTextCharacters && MutVal.okVal($0) } ?? true), .invalidStatus, .rewriteStatus)
  case .mark(let m) where chkExt:
    try ok(MarkAction.isNoColorChoice(m.background) || FlowMark.normalizedHex(m.background) != nil, .invalidMarkColor, .markColor)
    if let fg = m.foreground { try ok(MarkAction.isNoColorChoice(fg) || FlowMark.normalizedHex(fg) != nil, .invalidMarkColor, .markForeground) }
    if let t = m.text { try ok(t.u8n <= lim.markTextBytes, .markTextTooLong, .markText) }
  case .comment(let c) where chkExt && c.mode != .clear:
    let fnd = c.mode == .findReplace || c.mode == .regex, tf: ValErr.Field = fnd ? .commentFind : .commentText
    try ok(!c.text.isEmpty, fnd ? .emptyCommentFind : .emptyComment, tf)
    if c.mode == .regex { try chkRx(c.text, .find, !c.caseSensitive, .commentFind, big: .findTooLong) }
    try ok(c.text.u8n <= lim.commentBytes, .commentTooLong, tf)
    try ok(c.replacement.u8n <= lim.commentBytes, .commentTooLong, .commentText)
  case .modifyURL(let e) where chkExt:
    try chkLens(e.replacement)
    if e.mode == .set { try ok(URLEditing.parse(e.replacement, "GET") != nil, .invalidURLEdit) }
    else if e.mode == .findReplace || e.mode == .regex {
      try chkFind(e.find)
      if e.mode == .regex { try chkRx(e.find, .find, !e.caseSensitive, af, big: .findTooLong) }
    }
  case .modifyQuery(let e) where chkExt:
    try chkKVs(e.operations.map(\.kvOp), { !$0.isEmpty && QueryEditing.valid($0) && !$0.utf8.contains { $0 == 38 || $0 == 61 } }, { QueryEditing.valid($0) && !$0.utf8.contains(38) }, .invalidQueryEdit)
  case .editCookies(_, let ops) where chkExt:
    try chkKVs(ops.map(\.kvOp), { !$0.isEmpty && $0.utf8.allSatisfy { $0 > 32 && $0 != 127 && $0 != 61 && $0 != 59 && $0 != 44 } }, { MutVal.okVal($0) && !$0.utf8.contains(59) }, .invalidCookieEdit)
  case .delay(let ms) where chkExt: try ok((0...lim.delayMillisecondsMax).contains(ms), .invalidDelay)
  case .returnHandwritten(let resp) where chkExt:
    if case .failure(let e) = resp.parse(limits: lim) { throw vErr(e == .tooLarge ? .handwrittenResponseTooLarge : .invalidHandwrittenResponse, af) }
  case .returnPreset(let p) where chkExt:
    try ok((p.body?.u8n ?? 0) <= lim.handwrittenResponseBytes, .handwrittenResponseTooLarge)
    try ok((p.location?.u8n ?? 0) <= cap && (p.challenge?.u8n ?? 0) <= cap, .invalidPresetField)
    if case .failure(let e) = p.build() { throw vErr(e == .needLoc ? .presetNeedsLocation : .invalidPresetField, af) }
  default: break
  }
}
extension Rule {
  func validate(limits lim: Lim = Lim()) throws {
    let cs = conditions, acts = actions
    try chkLen(name, lim, .name)
    try chk(cs.rows.count <= lim.ruleConditionRows, .tooManyConditions, .conditions)
    for (i, r) in cs.rows.enumerated() { try r.validate(limits: lim, index: i) }
    try chk(!acts.isEmpty, .noActions, .action(index: 0))
    try chk(acts.count <= lim.ruleActions, .tooManyActions, .action(index: lim.ruleActions))
    for (i, w) in acts.enumerated() {
      let k: AKind
      if case .magicString(let t) = w.kind {
        try chkLen(t, lim, .action(index: i))
        guard case .success(let res) = MagicStringAction.resolve(t) else { throw vErr(.invalidMagicString, .action(index: i)) }
        k = MagicStringAction.isExit(t) ? .mark(.init(background: "#000000")) : res
      } else { k = w.kind }
      try valAction(k, lim, i)
    }
    if cs.judgmentPoint == .completion, let i = acts.firstIndex(where: { !$0.kind.isAnnotation }) { throw vErr(.actionNotAllowedAtCompletion, .action(index: i)) }
    if acts.contains(where: { $0.kind.isConnectOnly }) {
      let ok: Set<CFld> = [.allSessions, .url, .scheme, .host, .port, .clientIP, .clientApp]
      try chk(cs.judgmentPoint == .connect && cs.rows.allSatisfy { ok.contains($0.field) }, .connectActionCondition, .conditions)
      if let i = acts.firstIndex(where: { !$0.kind.canRunAtConnect }) { throw vErr(.connectActionMixed, .action(index: i)) }
    }
  }
  func prepPats(in c: PCache = .shared) {
    for r in conditions.rows {
      r.legacyMatcher?.prepPats(in: c)
      if case .current = r.evaluationPath, r.op == .regex, !r.neverMatches, r.field != .magicString { try? c.prepRegex(r.value, .find, !r.caseSensitive) }
      if r.field == .magicString, let p = MagicCond.parse(r.value)?.regexPattern { try? c.prepRegex(p, .find, true) }
    }
    for a in actions { if case .rewriteBody(_, let rw) = a.kind, rw.hasPat { try? c.prepBody(rw) } }
    for r in editRxs { try? c.prepRegex(r.pattern, .find, r.caseInsensitive) }
  }
  var editRxs: [EditRegex] {
    actions.flatMap { a -> [EditRegex] in
      switch a.kind {
      case .modifyURL(let e) where e.mode == .regex: [.init(pattern: e.find, caseInsensitive: !e.caseSensitive)]
      case .modifyQuery(let e): e.operations.compactMap(\.kvOp.editRegex)
      case .editCookies(_, let ops): ops.compactMap(\.kvOp.editRegex)
      case .editHeaders(_, let ops): ops.compactMap(\.kvOp.editRegex)
      default: []
      }
    }
  }
}
extension RSnap {
  func chkStruct(_ lim: Lim, _ count: Bool = false) throws { try validateStructure(limits: lim, enforcingRuleCount: count) }
  func validateStructure(limits lim: Lim, enforcingRuleCount: Bool = true) throws {
    if enforcingRuleCount { try chk(rules.count <= lim.ruleCount, .tooManyRules, .group) }
    var byID: [UUID: RGrp] = [:], rIDs = Set<UUID>(), depths: [UUID: Int] = [:]
    for g in groups { try chk(byID.updateValue(g, forKey: g.id) == nil, .duplicateID, .group) }
    for r in rules {
      try chk(rIDs.insert(r.id).inserted, .duplicateID, .group)
      if let gid = r.groupID { try chk(byID[gid] != nil, .unknownGroup, .group) }
    }
    func depth(_ id: UUID, _ vis: Set<UUID>) throws -> Int {
      if let d = depths[id] { return d }
      try chk(!vis.contains(id), .groupCycle, .group)
      guard let g = byID[id] else { throw vErr(.unknownGroup, .group) }
      let d = try g.parentID.map { try depth($0, vis.union([id])) + 1 } ?? 1
      try chk(d <= lim.groupDepth, .groupTooDeep, .group)
      depths[id] = d
      return d
    }
    for g in groups { _ = try depth(g.id, []) }
  }
}
public enum ActionExecutionWarning: Sendable, Hashable, CaseIterable {
  case requestActionVisibleOnly, matchPointUncertain, requestActionAfterResponseAction
  case noDecryptNeedsSimpleConditions, multipleManualResponses, afterFinalAction
  var isError: Bool { self == .afterFinalAction }
}
enum RuleValidation {
  static func executionWarnings(_ rule: Rule) -> [Int: [ActionExecutionWarning]] {
    let recOnly = rule.conditions.judgmentPoint >= .response, acts = rule.actions.map { $0.expanded() }
    let okND = rule.conditions.rows.allSatisfy { [.allSessions, .url, .host, .scheme, .clientIP].contains($0.field) || ($0.field == .clientApp && ($0.name ?? "").isEmpty) }
    func isReq(_ a: REAct) -> Bool { a.kind.direction == .request && !a.kind.isAnnotation }
    var found: [Int: Set<ActionExecutionWarning>] = [:], ended = false, seenResp = false, man = 0
    func warn(_ i: Int, _ w: ActionExecutionWarning) { found[i, default: []].insert(w) }
    for (i, a) in acts.enumerated() {
      if ended { warn(i, .afterFinalAction) }
      if recOnly, isReq(a) { warn(i, .requestActionVisibleOnly) }
      if !recOnly, isReq(a), seenResp { warn(i, .requestActionAfterResponseAction) }
      if a.kind.direction == .response { seenResp = true }
      if case .returnHandwritten = a.kind {
        man += 1
        if man > 1 { warn(i, .multipleManualResponses) }
      }
      if case .noDecrypt = a.kind, !okND { warn(i, .noDecryptNeedsSimpleConditions) }
      if a.isFinalEffective, !(recOnly && isReq(a)) { ended = true }
    }
    for (i, s) in found where s.contains(.noDecryptNeedsSimpleConditions) { found[i]?.remove(.requestActionVisibleOnly) }
    return found.mapValues { s in ActionExecutionWarning.allCases.filter(s.contains) }
  }
}
