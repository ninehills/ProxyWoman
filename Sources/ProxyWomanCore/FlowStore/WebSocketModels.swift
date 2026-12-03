import Foundation
typealias WSToken = WebSocketSessionToken
typealias WSKind = WebSocketPayloadKind
typealias WSDir = WebSocketDirection
typealias WSMeta = WebSocketEventMetadata
typealias WSAcc = WebSocketPayloadAccumulator
typealias WSBudget = WebSocketMemoryBudget
typealias WSReason = WebSocketExportReason
typealias WSFail = WebSocketExportFailure
typealias WSSum = WebSocketSummary
typealias WSHS = WebSocketHandshake
typealias WSLim = WebSocketLimits
typealias WSDiag = WebSocketDiagnostic
typealias WSRes = WebSocketReservation
typealias WSPaySnap = WebSocketPayloadSnapshot
typealias WSStamp = WebSocketCaptureStamp
func addOv(_ a: Int, _ b: Int) -> Int? { { $0.overflow ? nil : $0.partialValue }(a.addingReportingOverflow(b)) }
func mulOv(_ a: Int, _ b: Int) -> Int? { { $0.overflow ? nil : $0.partialValue }(a.multipliedReportingOverflow(by: b)) }
@discardableResult func satAdd(_ v: inout UInt64, _ add: UInt64) -> Bool {
  let (s, o) = v.addingReportingOverflow(add)
  v = o ? .max : s
  return o
}
struct WebSocketLimits: Equatable, Encodable {
  var decodedPrefixBytes = 1_048_576, wirePrefixBytes = 65_536, messageWireBytes = 16_777_216, messageExpandedBytes = 4_194_304, messageFrames = 4_096, fragmentDescriptors = 64
  var sessionEvents = 10_000, sessionPayloadBytes = 8_388_608, storeEvents = 100_000, retainedBytes = 33_554_432, observingSessions = 128, sessionMailboxBytes = 262_144
  var mailboxBytes = 8_388_608, workingBytes = 8_388_608, nativeBytes = 16_777_216, metadataBytes = 16_777_216, quantumBytes = 32_768, quantumFrames = 64, quantumNativeOperations = 64
  var sessionFramesPerSecond = 4_096, sessionExpandedPerSecond = 16_777_216, storeExpandedPerSecond = 67_108_864, sessionNativePerSecond = 4_096, storeNativePerSecond = 16_384, pageRows = 200, readerPayloadBytes = 262_144
}
enum WSCategory: CaseIterable { case retained, working, mailbox, native, metadata }
public enum WebSocketDirection: String, Codable, Sendable, CaseIterable { case clientToServer, serverToClient }
public enum WebSocketPayloadKind: String, Codable, Sendable, CaseIterable {
  case application, wirePayload
  var bit: UInt8 { self == .application ? 1 : 2 }
}
public enum WebSocketHandshakeStatus: String, Codable, Sendable { case verified, invalid, negotiationUnverified, opaqueExtension }
public enum WebSocketLifecycle: String, Codable, Sendable { case open, transportClosed, transportEndedWithoutClose }
public enum WebSocketEventKind: String, Codable, Sendable { case text, binary, ping, pong, close, opaqueFrame, diagnostic }
public enum WebSocketIntegrity: String, Codable, Sendable { case transportComplete, captureTruncated, incompleteTransport, invalid, opaque, partialPaused, observationStopped }
enum WSUTF8Status: String, Codable { case unverified, valid, invalid }
enum StoreAcceptance { case accepted, revoked, recordingPausedOrEpochChanged, captureBudgetExhausted }
public enum WebSocketCaptureState: String, Codable, Sendable {
  case observing, metadataOnly, paused, resumePendingBoundary, contentStoppedUntilReconnect, opaquePausedUntilReconnect
  var admitsContent: Bool { self == .observing || self == .resumePendingBoundary }
  var isStopped: Bool { self == .contentStoppedUntilReconnect || self == .opaquePausedUntilReconnect }
}
struct WebSocketReservation: ~Copyable {
  let owner: WSCharge
  var category: WSCategory { owner.cat }
  var bytes: Int { owner.bytes }
  consuming func release() {}
  consuming func takeCharge() -> WSCharge { owner }
}
final class WSCharge: @unchecked Sendable {
  let budget: WSBudget, cat: WSCategory
  var bytes: Int
  init(_ b: WSBudget, _ c: WSCategory, _ n: Int) { (budget, cat, bytes) = (b, c, n) }
  deinit { if bytes > 0 { budget.release(cat, bytes) } }
}
final class WebSocketMemoryBudget: Sendable {
  let caps: [WSCategory: Int], used = Lock(initialState: [WSCategory: Int]())
  init(limits l: WSLim = .init()) { caps = [.retained: l.retainedBytes, .working: l.workingBytes, .mailbox: l.mailboxBytes, .native: l.nativeBytes, .metadata: l.metadataBytes].mapValues { max(0, $0) } }
  func usedBytes(category c: WSCategory) -> Int { used.withLock { $0[c, default: 0] } }
  func reserve(category c: WSCategory, bytes n: Int) -> WSRes? { n >= 0 && used.withLock { u in
    guard n <= caps[c, default: 0] - u[c, default: 0] else { return false }
    u[c, default: 0] += n
    return true
  } ? WSRes(owner: WSCharge(self, c, n)) : nil }
  func res(_ c: WSCategory, _ n: Int) -> WSCharge? { reserve(category: c, bytes: n)?.takeCharge() }
  func release(_ c: WSCategory, _ n: Int) { used.withLock {
    precondition(n >= 0 && n <= $0[c, default: 0])
    $0[c, default: 0] -= n
  } }
  func reserveHandshakeMetadata(headCount h: Int, headerFieldCount f: Int, scalarStringCount s: Int, containerCount c: Int, utf8Bytes u: Int) -> WSRes? {
    Self.handshakeCost(headCount: h, headerFieldCount: f, scalarStringCount: s, containerCount: c, utf8Bytes: u).flatMap { reserve(category: .metadata, bytes: $0) }
  }
  static func handshakeCost(headCount h: Int, headerFieldCount f: Int, scalarStringCount s: Int, containerCount c: Int, utf8Bytes u: Int) -> Int? {
    [(h, 512), (f, 128), (s, 64), (c, 64), (u, 2)].reduce(0 as Int?) { t, p in p.0 >= 0 ? t.flatMap { a in mulOv(p.0, p.1).flatMap { addOv(a, $0) } } : nil }.flatMap { addOv($0, 63) }.map { $0 / 64 * 64 }
  }
  func transferToRetained(_ p: consuming WSOwned) -> WSOwned? { p.cell.toRetained(self) ? consume p : nil }
}
public struct WebSocketSessionToken: Sendable, Hashable, Codable { let flowID: Int, sessionID: UUID, generation: UInt64 }
struct WebSocketDiagnostic: Equatable, Codable {
  var code: String, detail: String? = nil
  func encode(to e: Encoder) throws { try jo(["code": code, "detail": jn(detail)]).encode(to: e) }
  var bounded: Bool { code.utf8.count <= 128 && (detail?.utf8.count ?? 0) <= 128 }
  var metaCost: Int { 128 + 2 * (code.utf8.count + (detail?.utf8.count ?? 0)) }
}
struct WebSocketHandshake: Equatable, Codable {
  var requestMethod = "GET", version = "HTTP/1.1", requestHeaders: [Hdr] = [], responseHeaders: [Hdr] = [], responseStatus = 101, offeredProtocols: [String] = []
  var selectedProtocol: String? = nil, offeredExtensions: [String] = [], selectedExtensions: [String] = [], assessment: WebSocketHandshakeStatus = .verified, diagnostics: [WSDiag] = [], requestURI: String? = nil
  func res(_ bgt: WSBudget) -> WSCharge? {
    guard diagnostics.count <= 8 && diagnostics.allSatisfy(\.bounded), let f = addOv(requestHeaders.count, responseHeaders.count) else { return nil }
    let ex = [requestURI, selectedProtocol].compactMap { $0 } + offeredProtocols + offeredExtensions + selectedExtensions + diagnostics.flatMap { [$0.code, $0.detail].compactMap { $0 } }
    return ([requestMethod, version, assessment.rawValue] + ex + (requestHeaders + responseHeaders).flatMap { [$0.name, $0.value] }).reduce(0 as Int?) { a, s in a.flatMap { addOv($0, s.utf8.count) } }
      .flatMap { bgt.reserveHandshakeMetadata(headCount: 2, headerFieldCount: f, scalarStringCount: 3 + ex.count, containerCount: 6, utf8Bytes: $0)?.takeCharge() }
  }
}
struct WSDirSummary: Equatable, Codable {
  var capture: WebSocketCaptureState = .observing, wireBytes: UInt64 = 0, applicationBytes: UInt64 = 0, droppedEvents: UInt64 = 0, closeCode: UInt16? = nil, completedClose = false, diagnostic: WSDiag? = nil
}
struct WSPausedIntervals: Equatable, Codable {
  var firstStartedAt: Date? = nil, lastEndedAt: Date? = nil, currentStartedAt: Date? = nil, totalCount: UInt64 = 0
  func encode(to e: Encoder) throws { try jo(["totalCount": totalCount, "firstStartedAt": jn(firstStartedAt), "lastEndedAt": jn(lastEndedAt), "currentStartedAt": jn(currentStartedAt)]).encode(to: e) }
}
public struct WebSocketSummary: Sendable, Equatable, Codable {
  var handshake: WSHS, openedAt: Date? = Date(), closedAt: Date? = nil, lifecycle: WebSocketLifecycle = .open, clientToServer = WSDirSummary(), serverToClient = WSDirSummary()
  var lowerBound = false, firstAvailableEventID: UInt64? = nil, pausedIntervals = WSPausedIntervals(), revision: UInt64 = 0
  var pauseCapture: WebSocketCaptureState { handshake.assessment == .opaqueExtension ? .opaquePausedUntilReconnect : .paused }
  subscript(_ d: WSDir) -> WSDirSummary {
    get { d == .clientToServer ? clientToServer : serverToClient }
    set { if d == .clientToServer { clientToServer = newValue } else { serverToClient = newValue } }
  }
  mutating func addDropped(_ n: UInt64, _ d: WSDir) { if satAdd(&self[d].droppedEvents, n) { lowerBound = true } }
  mutating func pause(_ start: Date?, _ end: Date?) {
    if start != nil, pausedIntervals.currentStartedAt == nil && end == nil && satAdd(&pausedIntervals.totalCount, 1) { lowerBound = true }
    (pausedIntervals.firstStartedAt, pausedIntervals.currentStartedAt) = (pausedIntervals.firstStartedAt ?? start, end == nil ? start : nil)
    if let end { pausedIntervals.lastEndedAt = end }
  }
}
struct WebSocketOrder: Equatable, Codable, Comparable {
  var ingressSequence: UInt64, offset: UInt32
  static func < (l: Self, r: Self) -> Bool { (l.ingressSequence, l.offset) < (r.ingressSequence, r.offset) }
}
struct WSFragment: Equatable, Codable { var opcode: UInt8, fin: Bool, rsv: UInt8, masked: Bool, length: UInt64, observedAt: Date }
public struct WebSocketEventMetadata: Sendable, Equatable, Codable {
  var id: UInt64, order: WebSocketOrder, direction: WSDir, kind: WebSocketEventKind, opcode: UInt8 = 1, firstObservedAt = Date(), lastObservedAt = Date(), completedAt: Date? = nil
  var monotonicStart: UInt64 = 0, monotonicEnd: UInt64 = 0, wirePayloadBytes: UInt64 = 0, decodedBytes: UInt64 = 0, retainedBytes: UInt64 = 0, lowerBound = false, descriptorTruncated = false
  var compressed = false, captureAbandoned = false, fragmentCount: UInt64 = 0, revision: UInt64 = 0, fragments: [WSFragment] = []
  var integrity: WebSocketIntegrity = .transportComplete, utf8: WSUTF8Status = .unverified, closeCode: UInt16? = nil, diagnostics: [WSDiag] = []
  var isCaptureTerminal: Bool { completedAt != nil || integrity == .partialPaused || captureAbandoned }
  var isExportComplete: Bool { completedAt != nil && !captureAbandoned && integrity == .transportComplete && !lowerBound }
}
struct WebSocketCaptureStamp { let epoch: UInt64, enabled: Bool, ingressSequence: UInt64 }
struct WSRecordingState: Equatable { let enabled: Bool, epoch, revision: UInt64 }
struct WebSocketTransportEnd { let direction: WSDir, at: Date, monotonic: UInt64 }
enum WSStateUpdate {
  case capture(direction: WSDir, state: WebSocketCaptureState, diagnostic: WSDiag?), observedBytes(direction: WSDir, wire: UInt64, application: UInt64, lowerBound: Bool)
  case pausedInterval(start: Date, end: Date?), droppedEvents(direction: WSDir, count: UInt64), closeCode(direction: WSDir, code: UInt16), closeFrame(direction: WSDir, code: UInt16?)
}
struct WSEventLog {
  typealias HE = (WebSocketOrder, UInt64)
  var rows: [UInt64: WSEvent] = [:], ids: [UInt64] = [], head = 0, heap: [HE] = []
  var firstID: UInt64? { head < ids.count ? ids[head] : nil }
  var keys: [UInt64] { ids[head...].filter { rows[$0] != nil } }
  subscript(id: UInt64) -> WSEvent? {
    get { rows[id] }
    set {
      if let nv = newValue {
        let old = rows.updateValue(nv, forKey: id)
        if old == nil {
          precondition(ids.last.map { id > $0 } ?? true)
          ids.append(id)
        }
        if nv.meta.isCaptureTerminal && old?.meta.isCaptureTerminal != true { push((nv.meta.order, id)) }
      } else if rows.removeValue(forKey: id) != nil {
        guard !rows.isEmpty else { return (ids, head, heap) = ([], 0, []) }
        while head < ids.count, rows[ids[head]] == nil { head += 1 }
        if ids.count - rows.count > max(64, rows.count) { (ids, head) = (keys, 0) }
        if heap.count > 2 * rows.count + 64 {
          heap = []
          for (id, r) in rows where r.meta.isCaptureTerminal { push((r.meta.order, id)) }
        }
      }
    }
  }
  func slice(_ cur: UInt64?, _ desc: Bool, _ cap: Int, _ maxID: UInt64 = .max) -> [WSEvent] {
    guard cap > 0 else { return [] }
    func ub(_ v: UInt64) -> Int { bsearch(head, ids.count) { ids[$0] <= v } }
    var i = desc ? (cur.map { ub($0 == 0 ? 0 : $0 - 1) } ?? ids.count) - 1 : (cur.map(ub) ?? head), out: [WSEvent] = []
    while out.count < cap && (desc ? i >= head : i < ids.count) {
      let id = ids[i]
      if !desc && id > maxID { break }
      if let r = rows[id] { out.append(r) }
      i += desc ? -1 : 1
    }
    return desc ? out.reversed() : out
  }
  mutating func oldest(_ ex: UInt64?, _ n: inout UInt64) -> WSEvent? {
    var aside: [HE] = []
    defer { aside.forEach { push($0) } }
    while let top = heap.first {
      n &+= 1
      if let r = rows[top.1], r.meta.isCaptureTerminal, r.meta.order == top.0 {
        if top.1 != ex { return r }
        aside.append(top)
      }
      let last = heap.removeLast()
      guard !heap.isEmpty else { break }
      heap[0] = last
      var p = 0
      while 2 * p + 1 < heap.count {
        let l = 2 * p + 1, b = l + 1 < heap.count && heap[l + 1] < heap[l] ? l + 1 : l
        guard heap[b] < heap[p] else { break }
        heap.swapAt(p, b)
        p = b
      }
    }
    return nil
  }
  mutating func push(_ e: HE) {
    heap.append(e)
    var c = heap.count - 1
    while c > 0 && heap[c] < heap[(c - 1) / 2] {
      heap.swapAt(c, (c - 1) / 2)
      c = (c - 1) / 2
    }
  }
}
struct WSOwned: ~Copyable {
  let cell: WSAcc, kind: WSKind, complete, truncated: Bool
  deinit { cell.revoke() }
  consuming func prepared() -> WSPayload? { cell.handoff().map { WSPayload(cell: cell, count: $0, complete: complete, truncated: truncated) } }
}
final class WebSocketPayloadAccumulator: Sendable {
  struct State { var b = Data(), chg: WSCharge?, rev = false, seal = false, own = false, tr = false }
  let st = Lock(initialState: State()), lim: Int, bgt: WSBudget, meta: WSCharge, tok: WSToken, eid, ep: UInt64, kind: WSKind
  init(_ tok: WSToken, _ eid: UInt64, _ ep: UInt64, _ k: WSKind, _ l: Int, _ b: WSBudget, _ m: WSCharge) { (self.tok, self.eid, self.ep, kind, lim, bgt, meta) = (tok, eid, ep, k, max(0, l), b, m) }
  func append(_ data: Data, expectedEpoch e: UInt64) -> Bool {
    guard e == ep, let n = st.withLock({ !$0.rev && !$0.seal ? min(data.count, lim - $0.b.count) : nil }), let c = bgt.res(.working, n) else { return false }
    return st.withLock { s in
      guard !s.rev && !s.seal, min(n, lim - s.b.count) == n else { return false }
      s.b.append(contentsOf: data.prefix(n))
      if let prev = s.chg { (prev.bytes, c.bytes) = (prev.bytes + c.bytes, 0) } else { s.chg = c }
      s.tr = s.tr || n < data.count
      return true
    }
  }
  func take(kind k: WSKind, complete c: Bool, truncated t: Bool) -> WSOwned? { st.withLock { s -> Bool? in
    guard !s.rev && !s.seal && k == kind else { return nil }
    s.seal = true
    return s.tr || t
  }.map { WSOwned(cell: self, kind: k, complete: c, truncated: $0) } }
  func revoke() { drop(true) }
  func forceRevoke() { drop(false) }
  func drop(_ unowned: Bool) { st.withLock { s in if !unowned || !s.own { (s.rev, s.b, s.chg) = (true, Data(), nil) } } }
  func toRetained(_ b: WSBudget) -> Bool {
    guard b === bgt, let (n, done) = st.withLock({ $0.seal && !$0.rev ? ($0.b.count, $0.chg?.cat == .retained) : nil }) else { return false }
    if done { return true }
    guard let d = b.res(.retained, n) else { return false }
    return st.withLock { s in
      guard !s.rev else { return false }
      s.chg = d
      return true
    }
  }
  var isLive: Bool { st.withLock { !$0.rev } }
  var counts: (Int, Int) { st.withLock { $0.rev ? (0, 0) : ($0.b.count, $0.chg?.cat == .retained ? 0 : $0.b.count) } }
  func handoff() -> Int? { st.withLock { s in
    guard s.seal && !s.rev && !s.own && s.chg?.cat == .retained else { return nil }
    s.own = true
    return s.b.count
  } }
  func copy(_ o: Int, _ m: Int) -> (bytes: Data, total: Int)? { st.withLock { s in !s.rev && o >= 0 && o <= s.b.count ? (s.b.slice(o, min(m, s.b.count - o)), s.b.count) : nil } }
}
struct WSPayload { let cell: WSAcc, count: Int, complete, truncated: Bool }
struct WebSocketEventBatch: ~Copyable { var metadata: WSMeta, stamp: WSStamp, application: WSOwned? = nil, wirePayload: WSOwned? = nil }
