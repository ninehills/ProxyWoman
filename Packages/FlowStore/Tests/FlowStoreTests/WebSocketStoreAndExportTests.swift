import Foundation
import Testing
@testable import ProxyWomanCore

private struct E: Error {}
private typealias Hook = @Sendable (Int) -> Void
private final class Sink: WSSink, Sendable {
  let f: WSFileSink, st = box((0, 0)), fs: Int, onW: Hook?
  init(_ u: URL, _ fs: Int = 0, _ onW: Hook? = nil) throws { (f, self.fs, self.onW) = (try WSFileSink(u), fs, onW) }
  func write(_ b: Data) throws {
    let i = st.v.0 + 1
    st.v = (i, max(st.v.1, b.count))
    onW?(i)
    if fs > 0 && fs < 4 && i == 2 {
      try f.write(b.prefix(5))
      throw E()
    }
    try f.write(b)
  }
  func truncate(_ o: UInt64) throws { if fs == 2 { throw E() } else { try f.truncate(o) } }
  func seek(_ o: UInt64) throws { if fs == 3 { throw E() } else { try f.seek(o) } }
  func close() throws {
    try f.close()
    if fs == 4 { throw E() }
  }
}
private func ws(_ wl: WSLim = .init(), _ hs: WSHS = .init()) throws -> (FlowStore, WSToken) {
  let s = FlowStore(bodyDirectory: tmp(), webSocketLimits: wl)
  return (s, try s.open(hs))
}
private extension FlowStore {
  func open(_ hs: WSHS = .init(), ok: Bool = true) throws -> WSToken { try #require(beginWebSocket(flowID: put(), handshake: hs, contentAllowed: ok)) }
  func pg(_ t: WSToken, _ a: UInt64? = nil, _ b: UInt64? = nil) -> WebSocketPage? { b != nil ? webSocketPage(token: t, before: b, limit: 10) : webSocketPage(token: t, after: a, limit: 10) }
  func sum(_ t: WSToken) -> WSSum? { webSocketSummary(token: t) }
  func used(_ k: WSCategory = .retained) -> Int { webSocketBudget.usedBytes(category: k) }
  func rec(_ on: Bool, _ r: UInt64) { setWebSocketRecording(enabled: on, revision: r) }
  @discardableResult func jx(_ t: WSToken, _ sk: WSSink, _ p: WSExportProbe? = nil) async throws -> WSExportResult { try await WebSocketJSONLExporter.export(store: self, token: t, sink: sk, probe: p) }
  @discardableResult func pub(
    _ t: WSToken, _ id: UInt64, _ app: Data = Data(), _ wire: Data? = nil, done: Bool = true, rev: Bool = false,
    _ ed: (inout WSMeta) -> Void = { _ in }, br: (@Sendable (WSPubStage) -> Void)? = nil
  ) throws -> StoreAcceptance {
    let sp = try #require(webSocketCaptureStamp(token: t)), ep = sp.epoch
    var m = WSMeta(
      id: id, order: .init(ingressSequence: sp.ingressSequence, offset: 0), direction: .clientToServer, kind: .text,
      completedAt: done ? .now : nil, wirePayloadBytes: UInt64(wire?.count ?? 0), decodedBytes: UInt64(app.count), utf8: .valid)
    ed(&m)
    var ac: WSAcc?
    func mk(_ b: Data?, _ k: WSKind) throws -> WSOwned? {
      guard let b else { return nil }
      let a = try #require(makeWebSocketAccumulator(token: t, eventID: id, epoch: ep, kind: k))
      #expect(a.append(b, expectedEpoch: ep))
      if k == .application { ac = a }
      return a.take(kind: k, complete: done, truncated: m.integrity == .captureTruncated)
    }
    let r = publishWebSocket(.init(metadata: m, stamp: sp, application: try mk(app, .application), wirePayload: try mk(wire, .wirePayload)), token: t, captureEpoch: ep, barrier: br)
    if rev { ac?.revoke() }
    return r
  }
}
private func jl(_ u: URL) throws -> [[String: Any]] { try Data(contentsOf: u).split(separator: 10).map { try #require(jo(Data($0)) as? [String: Any]) } }
private func io(_ fs: Int = 0, _ onW: Hook? = nil, _ f: (URL, Sink) async throws -> Void) async throws {
  let u = tmp()
  defer { try? fm.removeItem(at: u) }
  try await f(u, try Sink(u, fs, onW))
}

@Suite(.serialized) struct WebSocketStoreAndExportTests {
  @Test func wsStoreBudgetEvictionAndEpochs() async throws {
    let b = WSBudget(limits: .init(retainedBytes: 8, workingBytes: 8))
    if let r = b.reserve(category: .working, bytes: 8) {
      #expect(b.reserve(category: .working, bytes: 1) == nil && b.reserve(category: .retained, bytes: 8) != nil)
      r.release()
    } else { Issue.record() }
    #expect(b.usedBytes(category: .working) == 0 && WSBudget.handshakeCost(headCount: 1, headerFieldCount: 0, scalarStringCount: 0, containerCount: 0, utf8Bytes: .max) == nil)
    let (s1, t1) = try ws(.init(observingSessions: 2)), t2 = try s1.open(), t3 = try s1.open(), sc = { s1.takeWebSocketScratchReservation(token: $0) != nil }
    #expect(s1.sum(t3)?.clientToServer.capture == .metadataOnly && sc(t1) && !sc(t1) && !sc(t3))
    s1.releaseWebSocketObservation(token: t2)
    for d in WSDir.allCases {
      s1.recordWebSocketState(.closeFrame(direction: d, code: 1000), token: t1)
      s1.endWebSocket(token: t1, transport: .init(direction: d, at: .now, monotonic: 1))
    }
    #expect(s1.sum(t2)?.clientToServer.capture == .contentStoppedUntilReconnect && s1.sum(t1)?.lifecycle == .transportClosed && s1.sum(t1)?.serverToClient.closeCode == 1000)
    s1.clear()
    #expect(WSCategory.allCases.allSatisfy { s1.used($0) == 0 })
    let (s2, a) = try ws(.init(sessionEvents: 32, storeEvents: 40, pageRows: 3))
    var wit = s2.webSocketChanges().makeAsyncIterator()
    try s2.pub(a, 1, d("act"), done: false)
    for i in UInt64(2)...80 { try s2.pub(a, i, d("p\(i)")) }
    let u = try #require(s2.pg(a, 55)), v = try #require(s2.pg(a, nil, 60)), rev = try #require(v.rows.last?.revision)
    let ck = { s2.webSocketPayloadChunk(token: a, eventID: 59, kind: .application, offset: $0, maxBytes: 1, expectedRevision: $1) }
    #expect(await wit.next() != nil && s2.ws { $0.evExam } < 600 && s2.pg(a)?.rows.first?.id == 1 && u.rows.map(\.id) == [56, 57, 58])
    #expect(v.rows.map(\.id) == [57, 58, 59] && v.missingBeforeCursor && ck(1, rev)?.bytes == d("5") && ck(0, rev + 1) == nil)
    s2.clear()
    let (s, t) = try ws(.init(sessionPayloadBytes: 4)), op = try s.open(.init(assessment: .opaqueExtension))
    #expect(try s.pub(t, 1, d("1234"), done: false, rev: true) == .accepted)
    #expect(s.webSocketPayload(token: t, eventID: 1, kind: .application, maxBytes: 4)?.bytes == d("1234"))
    #expect(try s.pub(t, 2, d("9999")) == .captureBudgetExhausted)
    s.rec(false, 1)
    let pr = try #require(s.pg(t)?.rows.first)
    s.rec(true, 2)
    s.recordWebSocketState(.capture(direction: .clientToServer, state: .observing, diagnostic: nil), token: op)
    #expect(pr.integrity == .partialPaused && pr.isCaptureTerminal && s.webSocketRecordingState().epoch == 2 && s.sum(op)?.clientToServer.capture == .opaquePausedUntilReconnect)
    #expect(try s.pub(t, 10, d("hi"), br: { if $0 == .prepared { s.rec(false, 3) } }) == .recordingPausedOrEpochChanged)
    s.clear()
    #expect(s.used() == 0)
  }

  @Test func wsExportStreamingRollbackAndIO() async throws {
    let (s, t) = try ws(.init(), .init(requestHeaders: [h("X-D", String(repeating: "😀", count: 10_000))], requestURI: ""))
    try s.pub(t, 1)
    for i in UInt64(2)...70 where i % 2 == 0 { try s.pub(t, i, done: false) }
    try s.pub(t, 100)
    try await io { u, sk in
      let saw = box(false), r = try await s.jx(t, sk) { if case .written(32_768) = $0 { saw.v = true } }, ls = try jl(u)
      #expect(r.status == .partial && r.exported == 2 && r.omittedAtCutoff == 35)
      #expect(!r.rangesComplete && r.evidence.count <= 32)
      #expect(saw.v && sk.st.v.1 <= 32_768 && ls.count == 4 && js(ls[1], "wirePayload.unavailableReason") == "notCaptured")
    }
    let beg = { try WSExporter.begin(s, $0) }
    func nb(_ k: WSToken, _ r: WSReason) { #expect { _ = try beg(k) } throws: { ($0 as? WSFail)?.reason == r } }
    var exs = try (0..<8).map { _ in try beg(t) }
    nb(t, .consumerLimit)
    s.clear()
    let fr = try s.open(ok: false)
    nb(fr, .consumerLimit)
    exs.removeLast().finish()
    try beg(fr).finish()
    exs.forEach { $0.finish() }
    s.ws { $0.rev = .max - 1 }
    _ = try s.open(ok: false)
    nb(fr, .ordinalExhausted)
    let (s2, t2) = try ws(), pay = Data(repeating: 7, count: 40_000)
    try s2.pub(t2, 1, pay)
    let rev = try #require(s2.pg(t2)?.rows.first?.revision)
    @Sendable func ps(_ sk: WSSink) async throws -> WSSaveResult { try await WebSocketPayloadExporter.save(store: s2, token: t2, eventID: 1, kind: .application, expectedRevision: rev, sink: sk) }
    try await io { u, sk in
      let sv = try await ps(sk)
      #expect(try sv.complete && sk.st.v.1 <= 32_768 && Data(contentsOf: u) == pay)
    }
    for fs in 1...4 {
      for raw in [true, false] {
        await #expect { try await io(fs) { _, sk in if raw { _ = try await ps(sk) } else { try await s2.jx(t2, sk) } } } throws: { ($0 as? WSFail)?.reason == .io }
      }
    }
    let ent = box(false), rel = DispatchSemaphore(value: 0), rm = box(false)
    try await io(0, { if $0 == 1 {
      ent.v = true
      rel.wait()
    } }) { u, bs in
      let et = Task.detached { try await ps(bs) }
      #expect(await until { ent.v } && s2.registerFlowRemoval(flowID: t2.flowID) { rm.v = true })
      let ct = Task.detached { s2.clear() }
      #expect(await until { rm.v })
      rel.signal()
      await ct.value
      await #expect { _ = try await et.value } throws: { ($0 as? WSFail)?.reason == .tokenInvalidated }
      try #expect(Data(contentsOf: u).isEmpty)
    }
    let app = Data((0..<257).map { UInt8($0 & 255) }), wire = Data([255, 0, 1])
    for ck in [1, 3, 262_144] {
      let (sb, tb) = try ws(.init(readerPayloadBytes: ck))
      try sb.pub(tb, 1, app, wire) { ($0.kind, $0.compressed) = (.binary, true) }
      try await io { u, sk in
        let mr = box(0), r = try await sb.jx(tb, sk) { if case .read(let n) = $0 { mr.withLock { $0 = max($0, n) } } }
        let row = try jl(u)[1], b64: (String) -> Data? = { js(row, "\($0).data").flatMap { Data(base64Encoded: $0) } }
        #expect(r.status == .complete && mr.v <= ck && sk.st.v.1 <= 32_768)
        #expect(b64("application") == app && b64("wirePayload") == wire && row["text"] == nil)
      }
    }
    let (st, tt) = try ws()
    for i in 1...8 {
      var b = Data(repeating: 97, count: i == 2 ? 262_145 : 8)
      if i == 8 { b[0] = 0xFF }
      try st.pub(tt, UInt64(i), b, done: i != 6) {
        switch i {
        case 3: $0.integrity = .captureTruncated
        case 4: $0.utf8 = .invalid
        case 5: $0.integrity = .opaque
        case 6: $0.captureAbandoned = true
        case 7: $0.lowerBound = true
        default: break
        }
      }
    }
    try await io { u, sk in
      try await st.jx(tt, sk)
      #expect(try jl(u).compactMap { $0["text"] != nil ? $0["id"] as? Int : nil } == [1])
    }
    for (i, g) in ["manifest", "metadata", "application", "newline", "end"].enumerated() {
      let c = i & 1 == 1, (sr, tr) = try ws(), fd = box(false)
      try sr.pub(tr, 1, d("hi"))
      try await io { u, sk in
        let r = try await Task { try await sr.jx(tr, sk) {
          guard "\($0)" == g, !fd.v else { return }
          fd.v = true
          if c { withUnsafeCurrentTask { $0?.cancel() } } else { sr.clear() }
        } }.value
        let el = try #require(Data(contentsOf: u).split(separator: 10).last), j = try #require(jo(Data(el)) as? [String: Any])
        #expect(r.status == .cancelled && r.trailerWritten && el.count <= 1024)
        #expect(j["rangesUnavailable"] as? Bool == true && js(j, "reason") == (c ? "cancelled" : "tokenInvalidated"))
      }
    }
  }
}
