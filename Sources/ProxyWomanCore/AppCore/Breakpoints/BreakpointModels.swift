import Foundation
import Observation

struct BreakpointTicketToken: Hashable { var id: UUID, generation, revision: UInt64 }
enum BreakpointTicketPhase: String { case pausedHeaders, collectingBody, pausedBody, forwarding, ended }
struct BreakpointTicketSnapshot: Identifiable, Equatable {
  var token: BPTok
  var flowID: Int?
  var direction: MsgDir, originalHead, effectiveHead: MsgHead, isLocalRoute, isCompose: Bool
  var mode: BreakpointPauseMode, phase: BreakpointTicketPhase, matchedAt, deadline: Date
  var matchedRuleIDs: [UUID], matchedRuleCount: Int
  var bodyLength: Int64?
  var bodyTooLargeToCollect: Bool
  var id: UUID { token.id }
  var requestTarget: MsgTarget? { if case .request(let t, _) = effectiveHead { t } else { nil } }
  var status: Int? { if case .response(let s, _, _) = effectiveHead { s } else { nil } }
}
struct BreakpointImportedBody: Equatable { var id: UUID, size: Int64, fileName: String }
enum BreakpointBodyReplacement: Equatable { case unchanged, replace(Data), file(BreakpointImportedBody) }
struct BreakpointClientEdit: Equatable { var head: MsgHead, body: BreakpointBodyReplacement, encodingChoice: BodyEncodingChoice }
enum BreakpointClientCommand: Equatable { case `continue`(BPTok, BreakpointClientEdit), cancel(BPTok), collectBody(BPTok) }
enum BreakpointClientResult { case accepted, expired, invalid, unsupported }
struct BreakpointBodyPreview: Equatable { var data: Data, totalLength: Int64 }
protocol BreakpointClient: Sendable {
  func tickets() async -> [BPSnap]
  func changes() -> AsyncStream<UInt64>
  func loadBody(_ token: BPTok, maxBytes: Int) async throws -> BreakpointBodyPreview
  func perform(_ command: BreakpointClientCommand) async -> BreakpointClientResult
  func replaceBodyFromFile(_ token: BPTok, url: URL) async throws -> BreakpointImportedBody
  func setAdmission(enabled: Bool, cancelExisting: Bool) async
  func cancelTickets(forFlows flowIDs: Set<Int>) async
}
@MainActor final class HTTPEditorMemoryBudget {
  let totalBytes, perEditorBytes: Int
  private(set) var reservedBytes = 0, peakReservedBytes = 0
  init(totalBytes: Int, perEditorBytes: Int) { (self.totalBytes, self.perEditorBytes) = (max(0, totalBytes), max(0, perEditorBytes)) }
  convenience init(limits l: RLim) { self.init(totalBytes: l.editorMemoryBytes, perEditorBytes: l.editorBodyBytes) }
  func reserve(bytes n: Int) -> HTTPEditorReservation? { reserveMore(n) ? .init(budget: self, bytes: n) : nil }
  func reserveMore(_ n: Int) -> Bool {
    guard n >= 0, n <= totalBytes - reservedBytes else { return false }
    reservedBytes += n
    peakReservedBytes = max(peakReservedBytes, reservedBytes)
    return true
  }
  func give(back n: Int) { reservedBytes -= n }
}
@MainActor final class HTTPEditorReservation {
  weak var budget: HTTPEditorMemoryBudget?
  private(set) var bytes: Int
  init(budget: HTTPEditorMemoryBudget, bytes: Int) { (self.budget, self.bytes) = (budget, bytes) }
  func grow(by n: Int) -> Bool {
    guard let budget, n >= 0, budget.reserveMore(n) else { return false }
    bytes += n
    return true
  }
  func shrink(to n: Int) {
    guard let budget, n >= 0, n < bytes else { return }
    budget.give(back: bytes - n)
    bytes = n
  }
  func release() {
    budget?.give(back: bytes)
    (budget, bytes) = (nil, 0)
  }
}
enum HTTPBoundarySelection: String, CaseIterable, Identifiable {
  case decoded, raw
  var id: String { rawValue }
  var localizationKey: String { "breakpoints.body.\(rawValue)" }
}
enum BreakpointBodyContent: Equatable {
  case streaming, collecting, tooLargeToCollect, loading, text, readOnlyText(truncated: Bool), hex(Data, truncated: Bool), budgetExhausted, loadFailed
  var messageKey: String? {
    switch self { case .text: nil case .readOnlyText: "breakpoints.body.readOnlyTooLarge" case .hex: "breakpoints.body.hexReadOnly" default: "breakpoints.body.\(self)" }
  }
}
enum BreakpointEditorField: Hashable { case method, url, status, reason, headers, body, message, header(UUID) }
enum BreakpointEditIssue: String, CaseIterable {
  case invalidMethod, invalidURL, invalidStatus, invalidReason, invalidHeader, protectedHeader, headerBlockTooLarge
  case invalidFraming, encodingChoiceRequired, bodyTooLarge, decodedEditNotShown, replacementFileUnavailable, rejected
  var localizationKey: String { "breakpoints.issue.\(rawValue)" }
  init(_ code: HTTPMutationError.Code) {
    self = switch code {
    case .invalidHeaderName, .invalidHeaderValue: .invalidHeader case .protectedHeader, .nominatedHeader: .protectedHeader
    case .headerBlockTooLarge, .tooManyHeaderFields: .headerBlockTooLarge case .invalidMethod, .connectNotAllowed: .invalidMethod
    case .invalidScheme, .invalidHost, .userinfoNotAllowed, .fragmentNotAllowed, .invalidPort, .invalidPath: .invalidURL
    case .invalidStatus: .invalidStatus case .invalidReason: .invalidReason
    case .invalidContentLength, .invalidFraming: .invalidFraming case .encodingChoiceRequired: .encodingChoiceRequired case .bodyIncomplete, .messageKindMismatch: .rejected
    }
  }
}
@MainActor @Observable final class BreakpointEditorModel: Identifiable {
  struct State {
    let client: any BPClient, budget: HTTPEditorMemoryBudget, initHead: MsgHead
    var initLine: [String], res: HTTPEditorReservation? = nil, loadTask: Task<Void, Never>? = nil, origText: String? = nil, raw: Data? = nil, rawTrunc = false, closed = false
  }
  let id: UUID
  private(set) var ticket: BPSnap
  var method: String
  var url: String
  var status: String
  var reason: String
  var headers: [HdrRow]
  var bodyText = ""
  var boundary: HTTPBoundarySelection = .decoded
  private(set) var body: BreakpointBodyContent
  private(set) var fieldErrors: [BreakpointEditorField: BreakpointEditIssue] = [:]
  private(set) var isEncoded = false
  private(set) var isImportingFile = false
  private(set) var replacementFile: BreakpointImportedBody?
  let limits: RLim
  @ObservationIgnored var st: State
  var isClosed: Bool { st.closed }
  init(ticket t: BPSnap, client: any BPClient, budget: HTTPEditorMemoryBudget, limits: RLim = .init()) {
    (id, self.ticket, self.limits) = (t.id, t, limits)
    let line: [String] = switch t.effectiveHead { case .request(let u, _): [u.method, BreakpointURL.display(u), "", ""] case .response(let c, let p, _): ["", "", String(c), p ?? ""] }
    (method, url, status, reason, headers, body) = (line[0], line[1], line[2], line[3], t.effectiveHead.headers.rows, Self.unloaded(t))
    st = .init(client: client, budget: budget, initHead: t.effectiveHead, initLine: line)
  }
  var canEditTarget: Bool { ticket.direction == .request && !ticket.isLocalRoute }
  var canEditBody: Bool { body == .text && (!isEncoded || boundary == .decoded) && replacementFile == nil }
  var hasTextEdit: Bool { if case .text = body, let o = st.origText { bodyText != o } else { false } }
  var hasHiddenDecodedEdit: Bool { isEncoded && boundary == .raw && hasTextEdit }
  var canReplaceBodyFromFile: Bool { ticket.phase == .pausedBody && !(ticket.direction == .request && ticket.isLocalRoute) && !st.closed }
  var displayedBody: BreakpointBodyContent { isEncoded && boundary == .raw ? (st.raw.map { .hex($0, truncated: st.rawTrunc) } ?? body) : body }
  var isDirty: Bool { hasTextEdit || replacementFile != nil || [method, url, status, reason] != st.initLine || headFields() != st.initHead.headers }
  var canCollectBody: Bool { ticket.phase == .pausedHeaders && !ticket.bodyTooLargeToCollect }
  var reservedBytes: Int { st.res?.bytes ?? 0 }
  func replaceBody(from u: URL, access: ScopedFileAccess = .securityScoped) async {
    guard canReplaceBodyFromFile, !isImportingFile else { return }
    (isImportingFile, fieldErrors[.body]) = (true, nil)
    let (c, tok) = (st.client, ticket.token)
    let imp = try? await access.withAccess(to: u) { try await c.replaceBodyFromFile(tok, url: u) }
    isImportingFile = false
    guard !st.closed else { return }
    if let imp { replacementFile = imp } else { fieldErrors[.body] = .replacementFileUnavailable }
  }
  func update(_ s: BPSnap) {
    guard s.id == id, !st.closed else { return }
    let ch = s.phase != ticket.phase
    ticket = s
    if ch, st.loadTask == nil, st.res == nil { body = Self.unloaded(s) }
  }
  func loadBodyIfNeeded() async {
    if let t = st.loadTask { return await t.value }
    guard !st.closed, ticket.phase == .pausedBody else { return }
    let t = Task { @MainActor in await self.performLoad() }
    st.loadTask = t
    await t.value
    if st.loadTask == t, body == .budgetExhausted || body == .loadFailed { st.loadTask = nil }
  }
  func close() {
    (st.closed, st.raw) = (true, nil)
    releaseRes()
  }
  func revert() {
    let f = BPEdit(ticket: ticket, client: st.client, budget: st.budget, limits: limits)
    (method, url, status, reason, headers, replacementFile, fieldErrors) = (f.method, f.url, f.status, f.reason, f.headers, nil, [:])
    if let o = st.origText, case .text = body { bodyText = o }
  }
  func continueCommand() -> BreakpointClientCommand? {
    fieldErrors = [:]
    func fail(_ f: BreakpointEditorField, _ i: BreakpointEditIssue) -> BreakpointClientCommand? { (fieldErrors[f] = i, nil).1 }
    let fs = headFields(), head: MsgHead
    switch ticket.effectiveHead {
    case .request(let p, _):
      guard let t = canEditTarget ? BreakpointURL.parse(url, method: method.trimmed) : p else { return fail(.url, .invalidURL) }
      head = .request(t, headers: fs)
    case .response:
      guard let c = Int(status.trimmed) else { return fail(.status, .invalidStatus) }
      head = .response(status: c, reason: reason.nilIfEmpty, headers: fs)
    }
    var (repl, ch) = (BreakpointBodyReplacement.unchanged, BodyEncodingChoice.unchanged)
    if let rf = replacementFile { (repl, ch) = (.file(rf), Self.realEnc(ticket.effectiveHead.headers) == nil ? .unchanged : .removeEncoding) }
    else if hasHiddenDecodedEdit { return fail(.body, .decodedEditNotShown) }
    else if hasTextEdit {
      let d = Data(bodyText.utf8)
      guard d.count <= st.budget.perEditorBytes, d.count <= limits.editorBodyBytes else { return fail(.body, .bodyTooLarge) }
      (repl, ch) = (.replace(d), isEncoded ? .removeEncoding : .unchanged)
    }
    do {
      if ticket.phase == .pausedBody {
        let len: Int64? = switch repl { case .unchanged: ticket.bodyLength case .replace(let d): Int64(d.count) case .file(let f): f.size }
        let desc = HTTPBodyDescriptor(length: len, complete: true, changed: repl != .unchanged, encodingChoice: ch), rec = Self.withFraming(head, ticket.effectiveHead.headers)
        try HTTPMutationValidator.validateEdit(original: ticket.effectiveHead, edited: rec, body: desc, limits: limits)
        _ = try HTTPMutationValidator.normalize(head: rec, body: desc, limits: limits)
      } else {
        try HTTPMutationValidator.validateEdit(original: ticket.effectiveHead, edited: head, body: .init(length: nil, complete: false, changed: false),
          upgradeCandidate: HTTPMutationValidator.isUpgradeCandidate(ticket.originalHead.headers), limits: limits)
      }
    } catch let e as HTTPMutationError { return fail(field(for: e.field), .init(e.code)) }
    catch { return fail(.message, .rejected) }
    return .continue(ticket.token, .init(head: head, body: repl, encodingChoice: ch))
  }
  func markRejected() { fieldErrors = [.message: .rejected] }
  func performLoad() async {
    let want = Int(min(max(0, ticket.bodyLength ?? 0), Int64(st.budget.perEditorBytes)))
    guard let res = st.budget.reserve(bytes: want) else { return (body = .budgetExhausted) }
    (st.res, body) = (res, .loading)
    guard let prev = try? await st.client.loadBody(ticket.token, maxBytes: want) else {
      releaseRes()
      if !st.closed { body = .loadFailed }
      return
    }
    guard !st.closed else { return releaseRes() }
    let raw = prev.data.count > want ? prev.data.prefix(want) : prev.data
    res.shrink(to: raw.count)
    let (trunc, utf8) = (Int64(raw.count) < prev.totalLength, Self.isUTF8(ticket.effectiveHead.headers))
    if let enc = Self.realEnc(ticket.effectiveHead.headers) {
      (isEncoded, st.raw, st.rawTrunc, body) = (true, raw, trunc, .hex(raw, truncated: trunc))
      let cap = min(st.budget.perEditorBytes, st.budget.totalBytes - st.budget.reservedBytes)
      guard !trunc, utf8, cap > 0, res.grow(by: cap) else { return }
      let dec = await Task.detached(priority: .userInitiated) { () -> (Int, String?) in
        let r = BodyDecoder.decode(raw, contentEncoding: enc, maxOutputBytes: cap)
        return r.error == nil ? (r.data.count, Self.text(r.data)) : (0, nil)
      }.value
      guard !st.closed else { return }
      guard let t = dec.1 else { return res.shrink(to: raw.count) }
      res.shrink(to: raw.count + dec.0)
      (st.origText, bodyText, body) = (t, t, .text)
    } else if utf8, let t = Self.text(raw, cutOK: trunc) {
      if trunc { (bodyText, body) = (t, .readOnlyText(truncated: true)) } else { (st.origText, bodyText, body) = (t, t, .text) }
    } else { body = .hex(raw, truncated: trunc) }
  }
  func releaseRes() {
    st.res?.release()
    st.res = nil
  }
  func headFields() -> [HdrField] { headers.filter { !($0.name.isEmpty && $0.value.isEmpty) }.fields }
  func field(for f: HTTPMutationError.Field) -> BreakpointEditorField {
    switch f {
    case .method: canEditTarget ? .method : .message case .scheme, .host, .port, .path: canEditTarget ? .url : .message
    case .status: .status case .reason: .reason case .headers, .contentLength: .headers
    case .header(let n), .headerValue(let n): headers.first { eqCI($0.name, n) }.map { .header($0.id) } ?? .headers
    case .body, .trailers, .contentEncoding: .body case .message, .trailer: .message
    }
  }
  static func unloaded(_ t: BPSnap) -> BreakpointBodyContent { t.phase == .collectingBody ? .collecting : t.phase == .pausedBody ? .loading : (t.bodyTooLargeToCollect ? .tooLargeToCollect : .streaming) }
  static func realEnc(_ hs: [HdrField]) -> String? {
    let j = hs.filter { eqCI($0.name, "Content-Encoding") }.map(\.value).joined(separator: ",")
    return j.split(separator: ",").map { String($0).trimmed.low }.contains { !$0.isEmpty && $0 != "identity" } ? j : nil
  }
  static func isUTF8(_ hs: [HdrField]) -> Bool {
    let cs = CharacterSet.whitespaces.union(.init(charactersIn: "\"'"))
    return !hs.filter { eqCI($0.name, "Content-Type") }.flatMap { $0.value.split(separator: ";").dropFirst() }.contains {
      let kv = $0.split(separator: "=", maxSplits: 1)
      return kv.count == 2 && String(kv[0]).trimmed.low == "charset" && !["utf-8", "utf8"].contains(kv[1].trimmingCharacters(in: cs).lowercased())
    }
  }
  nonisolated static func text(_ d: Data, cutOK: Bool = false) -> String? {
    guard !d.contains(0) else { return nil }
    return String(data: d, encoding: .utf8) ?? (cutOK ? (1...3).lazy.filter { d.count > $0 }.compactMap { String(data: d.dropLast($0), encoding: .utf8) }.first : nil)
  }
  static func withFraming(_ h: MsgHead, _ fs: [HdrField]) -> MsgHead {
    let ns: Set<String> = ["content-length", "transfer-encoding", "trailer"]
    let out = h.headers.filter { !ns.contains($0.name.low) } + fs.filter { ns.contains($0.name.low) }
    return switch h { case .request(let t, _): .request(t, headers: out) case .response(let s, let r, _): .response(status: s, reason: r, headers: out) }
  }
}
enum BreakpointURL {
  static func display(_ t: MsgTarget) -> String { HTTPAuthority.origin(scheme: t.scheme, host: t.host, port: t.port) + t.pathAndQuery }
  static func parse(_ text: String, method: String) -> MsgTarget? {
    let s = text.trimmed
    guard let sep = s.range(of: "://"), !s[..<sep.lowerBound].isEmpty else { return nil }
    let sc = s[..<sep.lowerBound].lowercased(), rest = s[sep.upperBound...], end = rest.firstIndex { $0 == "/" || $0 == "?" } ?? rest.endIndex
    guard let (h, p) = HTTPAuthority.parse(rest[..<end], defaultPort: HTTPAuthority.defaultPort(scheme: sc), strictPort: false) else { return nil }
    let tail = String(rest[end...])
    return .init(scheme: sc, host: h, port: p, method: method, pathAndQuery: tail.isEmpty ? "/" : tail.hasPrefix("?") ? "/" + tail : tail)
  }
}
enum BreakpointNotice: Equatable {
  case ended(draftDiscarded: Bool), expired, bodyUnavailable, actionRejected
  var localizationKey: String { if case .ended(let d) = self { d ? "breakpoints.notice.endedDraftDiscarded" : "breakpoints.notice.ended" } else { "breakpoints.notice.\(self)" } }
}
enum BreakpointEnded { case timedOut, aborted }
enum BreakpointCountdown {
  static let warningSeconds = 10
  static func remainingSeconds(until d: Date, now: Date) -> Int { max(0, Int(d.timeIntervalSince(now).rounded(.up))) }
  static func isWarning(remainingSeconds s: Int) -> Bool { s <= warningSeconds }
}
@MainActor @Observable final class BreakpointQueueModel {
  struct State {
    let client: any BPClient, now: @Sendable () -> Date
    var viewed: Int? = nil, endedOrd: [Int] = [], editors: [UUID: BPEdit] = [:], sub: Task<Void, Never>? = nil, gen = 0, perfID: UUID? = nil
  }
  private(set) var tickets: [BPSnap] = []
  private(set) var selectedID: UUID?
  private(set) var notice: BreakpointNotice?
  private(set) var isPerforming = false
  private(set) var admissionEnabled = true
  private(set) var isConfirmingAdmissionOff = false
  var endedByFlow: [Int: BreakpointEnded] = [:]
  static let endedLimit = 64
  let budget: HTTPEditorMemoryBudget
  let limits: RLim
  @ObservationIgnored var st: State
  @ObservationIgnored var refreshObserver: (@MainActor () -> Void)?
  init(client: any BPClient, limits: RLim = .init(), now: @escaping @Sendable () -> Date = Date.init) {
    (self.limits, budget, st) = (limits, .init(limits: limits), .init(client: client, now: now))
  }
  var pendingCount: Int { tickets.count }
  var pausedFlowIDs: [Int] {
    var seen = Set<Int>()
    return tickets.compactMap(\.flowID).filter { seen.insert($0).inserted }
  }
  func ticket(forFlow id: Int) -> BPSnap? { tickets.first { $0.flowID == id } }
  func selectFlow(_ id: Int?) {
    select(id.flatMap { ticket(forFlow: $0)?.id })
    st.viewed = id
  }
  func ended(forFlow id: Int) -> BreakpointEnded? { endedByFlow[id] }
  func acknowledgeEnded(forFlow id: Int) { (endedByFlow[id] = nil, st.endedOrd.removeAll { $0 == id }).1 }
  var selectedEditor: BPEdit? { selectedID.flatMap { st.editors[$0] } }
  func editor(for id: UUID) -> BPEdit? { st.editors[id] }
  func dismissNotice() { notice = nil }
  func cancelAdmissionOff() { isConfirmingAdmissionOff = false }
  func recordEnded(_ t: BPSnap, _ r: BreakpointEnded) {
    guard let f = t.flowID else { return }
    acknowledgeEnded(forFlow: f)
    endedByFlow[f] = r
    st.endedOrd.append(f)
    if st.endedOrd.count > Self.endedLimit { endedByFlow[st.endedOrd.removeFirst()] = nil }
  }
  func start() {
    guard st.sub == nil else { return }
    let ch = st.client.changes()
    st.sub = Task { [weak self] in
      for await _ in ch {
        guard let self else { return }
        await self.refresh()
      }
    }
  }
  func refresh() async {
    st.gen += 1
    let gen = st.gen, read = await st.client.tickets()
    guard gen == st.gen else { return }
    let latest = read.sorted { ($0.matchedAt, $0.id.uuidString) < ($1.matchedAt, $1.id.uuidString) }
    let (prev, cur) = (Set(tickets.map(\.id)), Set(latest.map(\.id)))
    tickets = latest
    let now = st.now()
    for t in st.editors.values.map(\.ticket).filter({ !cur.contains($0.id) && $0.id != st.perfID }).sorted(by: { ($0.matchedAt, $0.id.uuidString) < ($1.matchedAt, $1.id.uuidString) }) {
      recordEnded(t, now >= t.deadline ? .timedOut : .aborted)
    }
    latest.compactMap(\.flowID).filter { endedByFlow[$0] != nil }.forEach(acknowledgeEnded(forFlow:))
    var (disc, selEnd) = (false, false)
    for (id, e) in st.editors where !cur.contains(id) && id != st.perfID {
      if e.isDirty { disc = true }
      e.close()
      st.editors[id] = nil
    }
    if let selectedID, !cur.contains(selectedID), selectedID != st.perfID { (selEnd, self.selectedID) = (true, nil) }
    if selEnd || disc { notice = .ended(draftDiscarded: disc) }
    latest.forEach { st.editors[$0.id]?.update($0) }
    if let e = selectedEditor, e.ticket.phase == .pausedBody { Task { await e.loadBodyIfNeeded() } }
    if let v = st.viewed, let nxt = ticket(forFlow: v), !prev.contains(nxt.id), selectedID != nxt.id {
      select(nxt.id)
      st.viewed = v
    }
    refreshObserver?()
  }
  func select(_ id: UUID?) {
    guard let id, let t = tickets.byID(id) else { return ((selectedID, st.viewed) = (nil, nil)) }
    st.viewed = t.flowID
    let e = st.editors[id] ?? .init(ticket: t, client: st.client, budget: budget, limits: limits)
    (st.editors[id], selectedID) = (e, id)
    if t.phase == .pausedBody { Task { await e.loadBodyIfNeeded() } }
  }
  func runSel(_ cmd: (BPEdit) -> BreakpointClientCommand?, _ handle: (BPEdit, BreakpointClientResult) -> Void) async {
    guard !isPerforming, let e = selectedEditor, let c = cmd(e) else { return }
    (isPerforming, st.perfID) = (true, e.id)
    let r = await st.client.perform(c)
    (st.perfID, isPerforming) = (nil, false)
    handle(e, r)
    await refresh()
  }
  func continueSelected() async {
    await runSel({ $0.isImportingFile ? nil : $0.continueCommand() }) { e, r in
      if r == .accepted { finish(e, nil) } else if r == .expired { finish(e, .expired) } else { e.markRejected() }
    }
  }
  func cancelSelected() async {
    await runSel({ .cancel($0.ticket.token) }) { e, r in
      if r == .accepted { finish(e, nil) } else if r == .expired { finish(e, .expired) } else { notice = .actionRejected }
    }
  }
  func collectBodySelected() async {
    await runSel({ $0.canCollectBody ? .collectBody($0.ticket.token) : nil }) { e, r in
      if r == .expired { finish(e, .expired) } else if r == .unsupported { notice = .bodyUnavailable } else if r == .invalid { notice = .actionRejected }
    }
  }
  func finish(_ e: BPEdit, _ n: BreakpointNotice?) {
    if n == .expired { recordEnded(e.ticket, .timedOut) }
    e.close()
    st.editors[e.id] = nil
    if selectedID == e.id { selectedID = nil }
    if let n { notice = n }
  }
  func setAdm(_ on: Bool, _ cancel: Bool) async {
    isConfirmingAdmissionOff = false
    await st.client.setAdmission(enabled: on, cancelExisting: cancel)
    admissionEnabled = on
  }
  func setAdmissionEnabled(_ on: Bool) async {
    if on { await setAdm(true, false) }
    else if admissionEnabled { if await st.client.tickets().isEmpty { await setAdm(false, false) } else { isConfirmingAdmissionOff = true } }
  }
  func resolveAdmissionOff(cancelExisting c: Bool) async {
    guard isConfirmingAdmissionOff else { return }
    await setAdm(false, c)
    await refresh()
  }
}
@MainActor @Observable final class FlowClearConfirmation {
  private(set) var pausedTicketCount: Int?
  @ObservationIgnored let io: (c: (any BPClient)?, clear: @MainActor () -> Void)
  init(client: (any BPClient)?, clear: @escaping @MainActor () -> Void) { io = (client, clear) }
  func request() async {
    guard let c = io.c else { return io.clear() }
    let n = await c.tickets().filter { $0.flowID != nil }.count
    pausedTicketCount = n == 0 ? nil : n
    if n == 0 { io.clear() }
  }
  func confirm() async {
    guard pausedTicketCount != nil else { return }
    pausedTicketCount = nil
    if let c = io.c {
      let fs = Set(await c.tickets().compactMap(\.flowID))
      if !fs.isEmpty { await c.cancelTickets(forFlows: fs) }
    }
    io.clear()
  }
  func dismiss() { pausedTicketCount = nil }
}
