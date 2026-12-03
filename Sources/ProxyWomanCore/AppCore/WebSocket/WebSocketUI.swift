import Foundation
import Observation

@MainActor @Observable final class WebSocketViewModel {
  struct IO {
    var loads = 0, followScan = false, cancelled = false, loadSer: UInt64 = 0, selSer: UInt64 = 0
    var pageStart: UInt64? = nil, updTask: Task<Void, Never>? = nil, pageTask: Task<Void, Never>? = nil, prepTask: Task<Void, Never>? = nil
  }
  let token: WebSocketSessionToken
  let store: FlowStore
  private(set) var page: [WebSocketEventMetadata] = []
  private(set) var summary: WebSocketSummary?
  private(set) var selectedID: UInt64?
  private(set) var prepared: WebSocketPreparedPayload?
  private(set) var unavailable = false
  private(set) var pending = false
  var autoFollow = true {
    didSet {
      guard oldValue && !autoFollow else { return }
      io.loadSer &+= 1
      io.pageTask?.cancel()
      if io.followScan {
        io.followScan = false
        let a = io.pageStart
        Task { [weak self] in await self?.load(after: a) }
      }
    }
  }
  private(set) var generation: UInt64 = 0
  private(set) var revision: UInt64 = 0
  private(set) var nextCursor: UInt64?
  private(set) var directions: Set<WebSocketDirection> = [.clientToServer, .serverToClient]
  private(set) var kinds: Set<WebSocketEventKind> = [.text, .binary, .ping, .pong, .close, .opaqueFrame, .diagnostic]
  private(set) var payloadKind: WebSocketPayloadKind = .application
  private(set) var attemptBinaryUTF8 = false
  var selectedEvent: WebSocketEventMetadata? { page.first { $0.id == selectedID } }
  var isCancelled: Bool { io.cancelled }
  var performedLoads: Int { io.loads }
  @ObservationIgnored var beforePreparation: (@Sendable () async -> Void)?
  @ObservationIgnored var beforeFollowYield: (@Sendable () async -> Void)?
  @ObservationIgnored var io = IO()
  init(store: FlowStore, hub: WebSocketInvalidationHub, token: WebSocketSessionToken) {
    (self.store, self.token) = (store, token)
    let upds = hub.updates()
    io.updTask = Task { [weak self] in
      for await u in upds {
        guard !Task.isCancelled, let self else { break }
        if !self.isCurrent(u) { await self.load(after: self.autoFollow ? nil : self.io.pageStart) }
      }
    }
  }
  func load(after: UInt64?) async {
    guard !io.cancelled else { return }
    if !autoFollow { io.pageStart = after }
    io.loadSer &+= 1
    var ser = io.loadSer
    io.pageTask?.cancel()
    let req = ser
    io.pageTask = Task { [weak self] in await self?.performLoad(after, req) }
    await io.pageTask?.value
    while !io.cancelled && ser != io.loadSer {
      ser = io.loadSer
      await io.pageTask?.value
    }
  }
  func isCurrent(_ u: WebSocketInvalidation) -> Bool {
    guard io.loads > 0, u.generation == generation else { return false }
    let c = store.webSocketSummary(token: token)
    return c?.revision == summary?.revision && (c == nil) == (summary == nil)
  }
  func performLoad(_ after: UInt64?, _ ser: UInt64) async {
    io.loads += 1
    let flw = autoFollow && after == nil
    if flw { io.followScan = true }
    defer { if flw, ser == io.loadSer { io.followScan = false } }
    var (rs, cur, anchor, atStart): ([WebSocketEventMetadata], UInt64?, WebSocketPage?, Bool) = ([], flw ? nil : after, nil, false)
    while true {
      guard !io.cancelled, !Task.isCancelled, ser == io.loadSer else { return }
      let snap = flw ? store.webSocketPage(token: token, before: cur, limit: 200) : store.webSocketPage(token: token, after: cur, limit: 200 - rs.count)
      guard let snap else {
        io.prepTask?.cancel()
        (page, summary, unavailable, pending, prepared) = ([], nil, true, false, nil)
        return
      }
      if !flw || anchor == nil { anchor = snap }
      let m = snap.rows.filter { directions.contains($0.direction) && kinds.contains($0.kind) }
      if flw {
        rs.insert(contentsOf: m, at: 0)
        if rs.count > 200 { rs.removeFirst(rs.count - 200) }
      } else { rs += m }
      guard rs.count < 200, let nxt = snap.nextCursor, nxt != cur else {
        if flw { atStart = rs.count < 200 } else { cur = snap.nextCursor ?? cur }
        break
      }
      cur = nxt
      if flw { await beforeFollowYield?() }
      await Task.yield()
    }
    guard !io.cancelled, ser == io.loadSer, let lat = anchor else { return }
    (io.pageStart, page, summary, generation, revision, nextCursor) = (flw ? (atStart ? nil : rs.first.map { $0.id - 1 }) : after, rs, lat.summary, lat.generation, lat.revision, flw ? lat.rows.last?.id : cur)
    if let selectedID {
      if rs.contains(where: { $0.id == selectedID }) { prepSel() } else {
        io.prepTask?.cancel()
        (prepared, pending, unavailable) = (nil, false, lat.firstAvailableEventID.map { selectedID < $0 } ?? rs.isEmpty)
      }
    }
  }
  func select(eventID id: UInt64?) { (selectedID = id, prepSel()).1 }
  func setPayload(kind k: WebSocketPayloadKind, attemptBinaryUTF8 a: Bool) { ((payloadKind, attemptBinaryUTF8) = (k, a), prepSel()).1 }
  func prepSel() {
    io.selSer &+= 1
    let ser = io.selSer
    io.prepTask?.cancel()
    (io.prepTask, prepared, unavailable, pending) = (nil, nil, false, false)
    guard let row = selectedEvent else { return }
    let kind = payloadKind
    guard let snap = store.webSocketPayloadChunk(token: token, eventID: row.id, kind: kind, offset: 0, maxBytes: 262_144, expectedRevision: row.revision) else {
      return ((pending, unavailable) = (!row.isCaptureTerminal, row.isCaptureTerminal))
    }
    let (att, hook) = (attemptBinaryUTF8, beforePreparation)
    io.prepTask = Task { [weak self] in
      await hook?()
      let v = await WebSocketPreparedPayload.prepare(snapshot: snap, event: row, kind: kind, attemptBinaryUTF8: att)
      guard !Task.isCancelled, let self, !self.io.cancelled, self.io.selSer == ser, self.selectedID == row.id, self.payloadKind == kind else { return }
      guard self.store.webSocketPayloadChunk(token: self.token, eventID: row.id, kind: kind, offset: 0, maxBytes: 0, expectedRevision: row.revision) != nil else { return (self.unavailable = true) }
      self.prepared = v
    }
  }
  func waitForPreparation() async { await io.prepTask?.value }
  func userDidScroll() { autoFollow = false }
  func setFilters(directions d: Set<WebSocketDirection>, kinds k: Set<WebSocketEventKind>) {
    io.prepTask?.cancel()
    (directions, kinds, io.pageStart, prepared) = (d, k, nil, nil)
  }
  func validatedPreview() -> WebSocketPreparedPayload? {
    guard let r = selectedEvent, let prepared, store.webSocketPayloadChunk(token: token, eventID: r.id, kind: payloadKind, offset: 0, maxBytes: 0, expectedRevision: r.revision) != nil else {
      (unavailable, self.prepared) = (true, nil)
      return nil
    }
    return prepared
  }
  func cancel() {
    io.cancelled = true
    io.loadSer &+= 1
    io.selSer &+= 1
    [io.updTask, io.pageTask, io.prepTask].forEach { $0?.cancel() }
    (io.updTask, io.pageTask, io.prepTask, page, prepared) = (nil, nil, nil, [], nil)
  }
  deinit { [io.updTask, io.pageTask, io.prepTask].forEach { $0?.cancel() } }
}
@MainActor @Observable final class WebSocketInvalidationHub {
  struct IO { var conts: [UUID: AsyncStream<WebSocketInvalidation>.Continuation] = [:], task: Task<Void, Never>? = nil, stopped = false }
  private(set) var revision: UInt64 = 0
  private(set) var generation: UInt64 = 0
  private(set) var sourceSubscriptionCount = 0
  private(set) var subscriberCount = 0
  @ObservationIgnored var io = IO()
  init(store: FlowStore) {
    let src = store.webSocketChanges()
    sourceSubscriptionCount = 1
    io.task = Task { [weak self] in
      for await u in src {
        guard !Task.isCancelled, let self else { break }
        (self.revision, self.generation) = (u.revision, u.generation)
        self.io.conts.values.forEach { $0.yield(u) }
      }
    }
  }
  func updates() -> AsyncStream<WebSocketInvalidation> {
    let (id, (stream, c)) = (UUID(), AsyncStream<WebSocketInvalidation>.makeStream(bufferingPolicy: .bufferingNewest(1)))
    if io.stopped {
      c.finish()
      return stream
    }
    (io.conts[id], subscriberCount) = (c, io.conts.count + 1)
    c.onTermination = { [weak self] _ in Task { @MainActor in self?.remove(id) } }
    return stream
  }
  func stop() {
    io.task?.cancel()
    io.conts.values.forEach { $0.finish() }
    io.conts.removeAll()
    (io.stopped, io.task, sourceSubscriptionCount, subscriberCount) = (true, nil, 0, 0)
  }
  func remove(_ id: UUID) {
    io.conts.removeValue(forKey: id)
    subscriberCount = io.conts.count
  }
  deinit { io.task?.cancel() }
}
@MainActor @Observable final class WebSocketDetailModelSlot {
  private(set) var model: WebSocketViewModel?
  @discardableResult func activate(store: FlowStore, hub: WebSocketInvalidationHub, token: WebSocketSessionToken) -> WebSocketViewModel {
    if let model, !model.isCancelled, model.token == token { return model }
    model?.cancel()
    let fresh = WebSocketViewModel(store: store, hub: hub, token: token)
    model = fresh
    return fresh
  }
  func deactivate() {
    model?.cancel()
    model = nil
  }
  static func observesInvalidations(_ f: Flow) -> Bool { f.statusCode == 101 || FlowProtocol.of(f) == .websocket }
}
extension WebSocketDirection { var localizationKey: String { "webSocket.direction.\(rawValue)" } }
extension WebSocketEventKind { var localizationKey: String { "webSocket.kind.\(rawValue)" } }
extension WebSocketLifecycle { var localizationKey: String { "webSocket.lifecycle.\(rawValue)" } }
extension WebSocketCaptureState { var localizationKey: String { "webSocket.capture.\(rawValue)" } }
extension WebSocketIntegrity { var localizationKey: String { "webSocket.status.\(rawValue)" } }
extension WebSocketPreparedStatus { var localizationKey: String { "webSocket.status.\(rawValue)" } }
extension WebSocketPayloadDisplayMode { var localizationKey: String { "webSocket.mode.\(rawValue)" } }
extension WebSocketExportStatus { var localizationKey: String { "webSocket.export.\(rawValue)" } }
extension WebSocketExportReason { var localizationKey: String { "webSocket.error.\(rawValue)" } }
extension WebSocketHandshakeStatus { var localizationKey: String { "webSocket.assessment.\(rawValue)" } }
