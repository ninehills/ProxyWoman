import Crypto
import CWebSocketZlib
import Darwin
import Foundation
import NIOCore
import NIOHTTP1

typealias WSD = WebSocketDirection
typealias WSTok = WebSocketSessionToken
typealias WSB = WebSocketMemoryBudget
typealias WSL = WebSocketLimits
typealias WSTs = WebSocketCaptureStamp
typealias WSDg = WebSocketDiagnostic
typealias WSM = WebSocketEventMetadata
typealias WSA = WebSocketPayloadAccumulator
typealias WSEnd = WebSocketTransportEnd
struct WSCompressionParams: Sendable, Equatable { var windowBits = 15, noContextTakeover = false }
struct WSCompression: Sendable, Equatable {
  var client = WSCompressionParams(), server = WSCompressionParams()
  func params(_ d: WSD) -> WSCompressionParams { d == .clientToServer ? client : server }
}
enum WSMode: Sendable, Equatable { case messages(WSCompression?), opaqueFrames, disabled }
struct WSClock: Sendable {
  let wallNow: @Sendable () -> Date, monotonicNow: @Sendable () -> UInt64
  static let live = Self(wallNow: { Date() }, monotonicNow: { DispatchTime.now().uptimeNanoseconds })
}
enum WSExtParser {
  enum ParseError: Error { case invalidSyntax }
  typealias Offer = (name: String, params: [(name: String, value: String?)])
  static func parse(_ fields: [String]) throws -> [Offer] {
    var out: [Offer] = []
    for f in fields {
      let bs = Array(f.utf8)
      var i = 0
      func ows() { while i < bs.count && (bs[i] == 32 || bs[i] == 9) { i += 1 } }
      func eat(_ b: UInt8) -> Bool {
        guard i < bs.count, bs[i] == b else { return false }
        i += 1
        ows()
        return true
      }
      func tok() throws -> String {
        let s = i
        while i < bs.count && bs[i].isToken { i += 1 }
        guard i > s else { throw ParseError.invalidSyntax }
        return String(decoding: bs[s..<i], as: UTF8.self)
      }
      func val() throws -> String {
        guard i < bs.count, bs[i] == 34 else { return try tok() }
        i += 1
        var buf: [UInt8] = []
        while i < bs.count {
          let c = bs[i]
          i += 1
          if c == 34 {
            guard !buf.isEmpty, buf.allSatisfy(\.isToken) else { throw ParseError.invalidSyntax }
            return String(decoding: buf, as: UTF8.self)
          }
          let esc = c == 92, b = esc && i < bs.count ? bs[i] : c
          guard (!esc || i < bs.count), esc ? (b == 9 || (b >= 32 && b != 127)) : (b == 9 || b == 32 || b == 33 || (b >= 35 && b != 92 && b != 127)) else { throw ParseError.invalidSyntax }
          buf.append(b)
          if esc { i += 1 }
        }
        throw ParseError.invalidSyntax
      }
      ows()
      guard i < bs.count else { throw ParseError.invalidSyntax }
      repeat {
        let name = try tok()
        var ps: [(String, String?)] = []
        ows()
        while eat(59) {
          let p = try tok()
          ows()
          ps.append((p, eat(61) ? try val() : nil))
          ows()
        }
        out.append((name, ps))
        guard i == bs.count || (eat(44) && i < bs.count) else { throw ParseError.invalidSyntax }
      } while i < bs.count
    }
    return out
  }
}
struct WSHandshakeCheck: Sendable, Equatable {
  let handshake: WebSocketHandshake, mode: WSMode
  private static let ows = CharacterSet(charactersIn: " \t")
  static func evaluate(request req: ReqHead, response res: ResHead) -> Self {
    let offExt = req.headers["Sec-WebSocket-Extensions"], selExt = res.headers["Sec-WebSocket-Extensions"]
    let protos = tokens(req.headers["Sec-WebSocket-Protocol"]), selProtos = tokens(res.headers["Sec-WebSocket-Protocol"])
    var hs = WebSocketHandshake(
      requestMethod: req.method.rawValue, version: "HTTP/\(req.version.major).\(req.version.minor)",
      requestHeaders: req.headers.fields, responseHeaders: res.headers.fields, responseStatus: Int(res.status.code),
      offeredProtocols: protos ?? [], selectedProtocol: selProtos?.first,
      offeredExtensions: offExt, selectedExtensions: selExt, requestURI: req.uri)
    func done(_ st: WebSocketHandshakeStatus, _ m: WSMode, _ code: String? = nil) -> Self {
      (hs.assessment, hs.diagnostics) = (st, code.map { [.init(code: $0)] } ?? [])
      return Self(handshake: hs, mode: m)
    }
    func one(_ h: Hdrs, _ k: String) -> String? { h[k].count == 1 ? h[k][0].trimmingCharacters(in: ows) : nil }
    func has(_ h: Hdrs, _ k: String, _ t: String) -> Bool { tokens(h[k])?.contains { $0.lwr == t } == true }
    guard req.method == .GET, req.version == .http1_1, res.version == .http1_1, res.status.code == 101,
      let host = one(req.headers, "Host"), !host.isEmpty, one(req.headers, "Sec-WebSocket-Version") == "13",
      let key = one(req.headers, "Sec-WebSocket-Key"), Data(base64Encoded: key)?.count == 16,
      has(req.headers, "Connection", "upgrade"), has(req.headers, "Upgrade", "websocket"),
      has(res.headers, "Connection", "upgrade"), has(res.headers, "Upgrade", "websocket") else {
      return done(.invalid, .disabled, "invalidHandshake")
    }
    let exp = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
    guard one(res.headers, "Sec-WebSocket-Accept") == exp, let protos, Set(protos).count == protos.count,
      let selProtos, selProtos.count <= 1, res.headers["Sec-WebSocket-Protocol"].count <= 1,
      selProtos.allSatisfy(protos.contains) else { return done(.invalid, .disabled, "invalidAcceptOrProtocol") }
    guard let offered = try? WSExtParser.parse(offExt), let selected = try? WSExtParser.parse(selExt) else { return done(.negotiationUnverified, .disabled, "invalidExtensionGrammar") }
    if selected.isEmpty { return done(.verified, .messages(nil)) }
    var comp: WSCompression?
    for sel in selected {
      let cands = offered.filter { $0.name == sel.name }
      guard !cands.isEmpty else { return done(.negotiationUnverified, .disabled, "unofferedExtension") }
      if sel.name == "permessage-deflate" {
        guard comp == nil, let rp = Deflate(sel, res: true), cands.contains(where: { Deflate($0, res: false).map(rp.matches) == true }) else { return done(.negotiationUnverified, .disabled, "invalidDeflateNegotiation") }
        comp = rp.comp
      }
    }
    return selected.count == 1 && selected[0].name == "permessage-deflate" ? done(.verified, .messages(comp)) : done(.opaqueExtension, .opaqueFrames, "opaqueExtension")
  }
  private static func tokens(_ fs: [String]) -> [String]? {
    let ts = fs.flatMap { $0.splitAll(",") }.map { $0.trimmingCharacters(in: ows) }
    return ts.allSatisfy { !$0.isEmpty && $0.utf8.allSatisfy(\.isToken) } ? ts : nil
  }
  private struct Deflate {
    var sNo = false, cNo = false, hasCW = false, sW: Int?, cW: Int?
    init?(_ o: WSExtParser.Offer, res: Bool) {
      var seen: Set<String> = []
      for (k, v) in o.params {
        guard seen.insert(k).inserted else { return nil }
        switch (k, v) {
        case ("server_no_context_takeover", nil): sNo = true
        case ("client_no_context_takeover", nil): cNo = true
        case ("client_max_window_bits", nil) where !res: hasCW = true
        case ("server_max_window_bits", let v?), ("client_max_window_bits", let v?):
          guard let b = Int(v), (8...15).contains(b), String(b) == v else { return nil }
          if k == "client_max_window_bits" { (hasCW, cW) = (true, b) } else { sW = b }
        default: return nil
        }
      }
    }
    func matches(_ o: Self) -> Bool { (!o.sNo || sNo) && (o.sW.map { b in sW.map { $0 <= b } ?? false } ?? true) && (!hasCW || o.hasCW) }
    var comp: WSCompression { .init(client: .init(windowBits: cW ?? 15, noContextTakeover: cNo), server: .init(windowBits: sW ?? 15, noContextTakeover: sNo)) }
  }
}
struct WSUTF8 {
  private var rem = 0, lo: UInt8 = 0x80, hi: UInt8 = 0xBF, ok = true
  mutating func feed(_ bytes: Data) -> Bool {
    for b in bytes where ok {
      if rem > 0 { if b >= lo && b <= hi { (rem, lo, hi) = (rem - 1, 0x80, 0xBF) } else { ok = false } }
      else {
        switch b {
        case 0...0x7F: break
        case 0xC2...0xDF: rem = 1
        case 0xE0...0xEF: (rem, lo, hi) = (2, b == 0xE0 ? 0xA0 : 0x80, b == 0xED ? 0x9F : 0xBF)
        case 0xF0...0xF4: (rem, lo, hi) = (3, b == 0xF0 ? 0x90 : 0x80, b == 0xF4 ? 0x8F : 0xBF)
        default: ok = false
        }
      }
    }
    return ok
  }
  func finish() -> Bool { ok && rem == 0 }
}
struct WSPendingHandshake: ~Copyable {
  private let req: ReqHead, reqChg: WSR, budget: WSB
  private var res: ResHead?, resChg: WSR?
  init?(request: ReqHead, budget: WSB) {
    guard request.headers.contains(name: "upgrade"), let c = Self.reserve(request, nil, budget, false) else { return nil }
    (req, res, self.budget) = (request, nil, budget)
    reqChg = c
    resChg = nil
  }
  mutating func captureResponse(_ r: ResHead) {
    guard res == nil, r.status == .switchingProtocols, let c = Self.reserve(nil, r, budget, false) else { return }
    resChg = consume c
    res = r
  }
  consuming func begin(flowID: Int, coordinator: WSCoord, eventLoop: EL) -> WSHandle? { res.flatMap { coordinator.begin(flowID: flowID, request: req, response: $0, eventLoop: eventLoop) } }
  static func reserve(_ req: ReqHead?, _ res: ResHead?, _ budget: WSB, _ staging: Bool) -> WSR? {
    var bytes = (req.map { $0.uri.utf8.count + $0.method.rawValue.utf8.count + 32 } ?? 0) + (res == nil ? 0 : 32), fields = 0, neg = 0
    for (k, v) in [req?.headers, res?.headers].compactMap({ $0 }).flatMap({ $0 }) {
      (fields, bytes) = (fields + 1, bytes + k.utf8.count + v.utf8.count)
      if ["sec-websocket-extensions", "sec-websocket-protocol"].contains(k.lwr) { neg += v.utf8.count }
    }
    return budget.reserveHandshakeMetadata(
      headCount: staging ? 2 : 1, headerFieldCount: fields,
      scalarStringCount: staging ? neg * 8 + 16 : 4, containerCount: staging ? neg * 4 + 8 : 2,
      utf8Bytes: staging ? bytes * 4 + 4096 : bytes)
  }
}
enum WSWorkDecision: Sendable, Equatable { case allowed, stopSession, stopDirection }
final class WSWorkLimiter: Sendable {
  let limits: WSL
  private let budget: WSB, now: @Sendable () -> UInt64, state: PLock<(es: [UUID: Entry], exp: Bucket, nat: Bucket)>
  private struct Bucket: Sendable {
    let rate: Int
    var tok: Int, last: UInt64, rem: UInt64 = 0
    init(_ r: Int, _ t: UInt64) { (rate, tok, last) = (max(0, r), max(0, r), t) }
    mutating func refill(_ t: UInt64) -> Int {
      guard t > last else { return tok }
      let dt = t - last
      last = t
      if dt >= 1_000_000_000 {
        (tok, rem) = (rate, 0)
        return tok
      }
      let q = UInt64(1_000_000_000).dividingFullWidth(UInt64(rate).multipliedFullWidth(by: dt)), tot = q.remainder + rem, add = Int(q.quotient + tot / 1_000_000_000)
      (tok, rem) = add >= rate - tok ? (rate, 0) : (tok + add, tot % 1_000_000_000)
      return tok
    }
  }
  private final class Entry: @unchecked Sendable {
    let meta: WSR
    var f: Bucket, e: Bucket, n: Bucket
    init(_ r: consuming WSR, _ l: WSL, _ t: UInt64) {
      meta = r
      (f, e, n) = (.init(l.sessionFramesPerSecond, t), .init(l.sessionExpandedPerSecond, t), .init(l.sessionNativePerSecond, t))
    }
  }
  init(limits: WSL, budget: WSB, now: @escaping @Sendable () -> UInt64) {
    let t = now()
    (self.limits, self.budget, self.now, state) = (limits, budget, now, .init(initialState: ([:], .init(limits.storeExpandedPerSecond, t), .init(limits.storeNativePerSecond, t))))
  }
  func admit(_ sid: UUID, f: Int = 0, exp: Int = 0, ops: Int = 0) -> WSWorkDecision {
    guard f >= 0, exp >= 0, ops >= 0 else { return .stopSession }
    let t = now(), cand: Entry? = if state.withLock({ $0.es[sid] == nil }), let r = budget.reserve(category: .metadata, bytes: 512) { Entry(r, limits, t) } else { nil }
    return withExtendedLifetime(cand) {
      state.withLock { s in
        if s.es[sid] == nil {
          guard s.es.count < max(0, limits.observingSessions), let cand else { return .stopSession }
          s.es[sid] = cand
        }
        let e = s.es[sid]!
        guard f <= e.f.refill(t) else { return .stopSession }
        guard exp <= min(e.e.refill(t), s.exp.refill(t)), ops <= min(e.n.refill(t), s.nat.refill(t)) else { return .stopDirection }
        (e.f.tok, e.e.tok, e.n.tok, s.exp.tok, s.nat.tok) = (e.f.tok - f, e.e.tok - exp, e.n.tok - ops, s.exp.tok - exp, s.nat.tok - ops)
        return .allowed
      }
    }
  }
  func remove(_ sid: UUID) { withExtendedLifetime(state.withLock { $0.es.pop(sid) }) {} }
}
enum WSInflateStatus: Sendable, Equatable { case needsInput, yield, messageComplete, opaqueCompression, stopped(WSDg) }
final class WSInflater {
  enum InitializationError: Error { case nativeMemory, workLimit, nativeFailure }
  private final class Alloc {
    final class Box {
      let r: WSR
      init(_ r: consuming WSR) { self.r = r }
    }
    let budget: WSB
    var blocks: [UnsafeMutableRawPointer: Box] = [:]
    init(_ b: WSB) { budget = b }
    func alloc(_ n: Int) -> UnsafeMutableRawPointer? {
      guard let r = budget.reserve(category: .native, bytes: n), let p = malloc(n) else { return nil }
      blocks[p] = Box(r)
      return p
    }
    func freePtr(_ p: UnsafeMutableRawPointer, _ n: Int) {
      let b = blocks.pop(p)
      precondition(b != nil && b!.r.bytes == n)
      free(p)
      withExtendedLifetime(b) {}
    }
  }
  private let params: WSCompressionParams, budget: WSB, lim: WSWorkLimiter, sid: UUID, alloc: Alloc
  private var nat: OpaquePointer?, term: WSInflateStatus?, recov = false, fin = false, feeding = false, tailOff = 0, msgExp = 0
  private static let tail = Data([0, 0, 255, 255])
  init(_ params: WSCompressionParams, _ budget: WSB, _ lim: WSWorkLimiter, _ sid: UUID) throws {
    (self.params, self.budget, self.lim, self.sid, alloc) = (params, budget, lim, sid, Alloc(budget))
    guard (8...15).contains(params.windowBits) else {
      term = .opaqueCompression
      return
    }
    guard lim.admit(sid, ops: 1) == .allowed else { throw InitializationError.workLimit }
    var res: Int32 = Z_OK
    nat = pwws_create(
      Int32(params.windowBits), Unmanaged.passUnretained(alloc).toOpaque(),
      { c, n in c.flatMap { n >= 0 ? Unmanaged<Alloc>.fromOpaque($0).takeUnretainedValue().alloc(n) : nil } },
      { c, p, n in if let c, let p { Unmanaged<Alloc>.fromOpaque(c).takeUnretainedValue().freePtr(p, n) } }, &res)
    if nat == nil {
      if res == Z_MEM_ERROR { throw InitializationError.nativeMemory }
      if res == Z_STREAM_ERROR || res == Z_VERSION_ERROR { term = .opaqueCompression } else { throw InitializationError.nativeFailure }
    }
  }
  func feed(_ input: Data, final: Bool, scratch: UnsafeMutableRawBufferPointer?, emit: (Data) -> Void) -> (consumed: Int, produced: Int, status: WSInflateStatus) {
    var c = 0, p = 0, ops = 0, iw = 0
    let l = lim.limits
    func fail(_ code: String) -> (Int, Int, WSInflateStatus) {
      term = .stopped(.init(code: code))
      destroy()
      return (c, p, term!)
    }
    func useOps(_ n: Int) -> WSInflateStatus? {
      guard ops <= l.quantumNativeOperations - n else { return .yield }
      guard lim.admit(sid, ops: n) == .allowed else { return fail("inflateWorkLimit").2 }
      ops += n
      return nil
    }
    if let term { return (0, 0, term) }
    guard !feeding else { return fail("inflateReentered") }
    feeding = true
    defer { feeding = false }
    guard l.quantumBytes > 0, l.quantumNativeOperations > 0, l.messageExpandedBytes >= 0 else { return fail("invalidInflateLimits") }
    guard !fin || input.isEmpty else { return fail("inflateInputAfterFinal") }
    while true {
      guard let nat else { return fail("inflateClosed") }
      if recov {
        guard l.quantumNativeOperations >= 4 else { return fail("invalidRecoveryQuantum") }
        if let st = useOps(4) { return (c, p, st) }
        var n = 0
        guard let ptr = scratch?.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return fail("inflateClosed") }
        guard pwws_get_dictionary(nat, ptr, scratch!.count, &n) == Z_OK, pwws_reset(nat) == Z_OK, pwws_set_dictionary(nat, ptr, n) == Z_OK else { return fail("inflateRecoveryFailed") }
        recov = false
      }
      if c == input.count, final, !fin { (fin, tailOff) = (true, 0) }
      if fin && tailOff == 4 {
        guard pwws_at_block_boundary(nat) != 0 else { return fail("inflateIncompleteFinal") }
        if params.noContextTakeover {
          if let st = useOps(1) { return (c, p, st) }
          guard pwws_reset(nat) == Z_OK else { return fail("inflateResetFailed") }
        }
        (fin, tailOff, msgExp) = (false, 0, 0)
        return (c, p, .messageComplete)
      }
      guard iw < l.quantumBytes, p < l.quantumBytes, ops < l.quantumNativeOperations else { return (c, p, .yield) }
      let src = fin ? Self.tail : input, off = fin ? tailOff : c, n = min(src.count - off, l.quantumBytes - iw)
      let cap = min(32_768, l.quantumBytes - p, msgExp < l.messageExpandedBytes ? l.messageExpandedBytes - msgExp : 1)
      guard let r = budget.reserve(category: .working, bytes: cap) else { return fail("inflateWorkingMemory") }
      if let st = useOps(1) { return (c, p, st) }
      var out = Data(count: cap), rd = 0, wr = 0
      let st = src.withUnsafeBytes { s in out.withUnsafeMutableBytes { d in pwws_inflate(nat, s.baseAddress?.advanced(by: off).assumingMemoryBound(to: UInt8.self), n, &rd, d.baseAddress!.assumingMemoryBound(to: UInt8.self), cap, &wr) } }
      (iw, p) = (iw + rd, p + wr)
      if fin { tailOff += rd } else { c += rd }
      guard wr <= l.messageExpandedBytes - msgExp else { return fail("inflateExpandedLimit") }
      guard lim.admit(sid, exp: wr) == .allowed else { return fail("inflateWorkLimit") }
      msgExp += wr
      guard st == Z_OK || st == Z_STREAM_END || st == Z_BUF_ERROR else { return fail(st == Z_MEM_ERROR ? "inflateNativeMemory" : "inflateInvalidData") }
      out.count = wr
      if wr > 0 { emit(out) }
      withExtendedLifetime(r) {}
      if let term { return (c, p, term) }
      if st == Z_STREAM_END { recov = true } else if rd == 0 && wr == 0 { return fin ? fail("inflateIncompleteFinal") : (c, p, .needsInput) }
    }
  }
  private func destroy() { if let n = nat.pop() { pwws_destroy(n) } }
  func close() {
    term = term ?? .stopped(.init(code: "inflateClosed"))
    destroy()
  }
  deinit { destroy() }
}
final class WSRecCtrl: Sendable {
  private let state = PLock(initialState: (rev: UInt64(0), hs: [UUID: WeakRef<WSHandle>]())), store: FlowStore
  init(store: FlowStore) { self.store = store }
  func setEnabled(_ on: Bool, revision rev: UInt64) {
    guard state.withLock({ s -> Bool in
      guard rev > s.rev else { return false }
      s.rev = rev
      return true
    }) else { return }
    store.setWebSocketRecording(enabled: on, revision: rev)
    state.withLock { Array($0.hs.values) }.forEach { $0.value?.recordingChanged() }
  }
  func register(_ h: WSHandle) {
    state.withLock { $0.hs[h.token.sessionID] = WeakRef(value: h) }
    h.recordingChanged()
  }
  func unregister(_ t: WSTok) { _ = state.withLock { $0.hs.pop(t.sessionID) } }
}
final class WSHandle: Sendable {
  final class Chunk: Sendable {
    let bytes: Data, pay: WSR, meta: WSR, stamp: WSTs, dir: WSD, at: Date, mono: UInt64
    init(_ b: Data, _ p: consuming WSR, _ m: consuming WSR, _ s: WSTs, _ d: WSD, _ at: Date, _ mono: UInt64) {
      (bytes, stamp, dir, self.at, self.mono) = (b, s, d, at, mono)
      pay = p
      meta = m
    }
  }
  enum Input: Sendable { case chunk(Chunk), eof(WSEnd), recordingChanged }
  private struct State: Sendable {
    var active: Bool, cancelled = false, bytes = 0, ended: Set<WSD> = [], ends: [WSEnd] = []
    mutating func admit(_ d: WSD, _ n: Int, _ lim: Int) -> (ended: Bool, queue: Bool, over: Bool) {
      if ended.contains(d) { return (true, false, false) }
      guard active, !cancelled else { return (false, false, false) }
      guard UInt32(exactly: n) != nil, n <= lim - bytes else {
        cancelled = true
        return (false, false, true)
      }
      bytes += n
      return (false, true, false)
    }
  }
  private static let dirs: [WSD] = [.clientToServer, .serverToClient]
  let token: WSTok, stream: AsyncStream<Input>?
  private let cont: AsyncStream<Input>.Continuation?, store: FlowStore, limit: Int, state: PLock<State>, charge: WSR, env: WSR?, clock: WSClock, opaque: Bool
  init(_ token: WSTok, _ store: FlowStore, _ observed: Bool, _ charge: consuming WSR, _ envelope: consuming WSR?, _ clock: WSClock, _ opaque: Bool) {
    let p = observed ? AsyncStream<Input>.makeStream(bufferingPolicy: .unbounded) : nil
    (self.token, self.store, self.clock, self.opaque, limit, state, stream, cont) = (token, store, clock, opaque, max(0, store.webSocketLimits.sessionMailboxBytes), .init(initialState: State(active: observed)), p?.stream, p?.continuation)
    self.charge = charge
    env = envelope
  }
  var isCancelled: Bool { state.withLock { $0.cancelled } }
  private func obs(_ d: WSD, _ wire: Int = 0, lb: Bool) { store.recordWebSocketState(.observedBytes(direction: d, wire: UInt64(wire), application: 0, lowerBound: lb), token: token) }
  func offer(_ buf: Buf, direction d: WSD) {
    let n = buf.len
    guard n > 0 else { return }
    let a = state.withLock { $0.admit(d, n, limit) }
    guard !a.ended else { return }
    obs(d, n, lb: opaque || !a.queue)
    if a.over { return cancel() }
    guard a.queue else { return }
    guard let meta = store.webSocketBudget.reserve(category: .metadata, bytes: 512), let pay = store.webSocketBudget.reserve(category: .mailbox, bytes: n), let st = store.webSocketCaptureStamp(token: token) else {
      state.withLock { $0.bytes -= n }
      return cancel()
    }
    if case .terminated = cont?.yield(.chunk(Chunk(Data(buf.view), pay, meta, st, d, clock.wallNow(), clock.monotonicNow()))) { state.withLock { $0.bytes -= n } }
  }
  func finishChunk(_ n: Int) { state.withLock { $0.bytes = max(0, $0.bytes - n) } }
  func markEnd(_ d: WSD) { state.withLock { $0.ends.removeAll { $0.direction == d } } }
  func recordingChanged() { _ = cont?.yield(.recordingChanged) }
  func transportEnded(direction d: WSD) {
    let end = WSEnd(direction: d, at: clock.wallNow(), monotonic: clock.monotonicNow())
    let m: (Bool, Bool) = state.withLock { s in
      guard s.ended.insert(d).inserted else { return (false, false) }
      if s.active { s.ends.append(end) }
      return (true, s.active)
    }
    if m.0 { if m.1 { cont?.yield(.eof(end)) } else { store.endWebSocket(token: token, transport: end) } }
  }
  func cancel() {
    let mark = state.withLock { s -> Bool in
      s.cancelled = true
      return !(s.ended.count == 2 && s.ends.isEmpty)
    }
    cont?.finish()
    if mark { Self.dirs.forEach { obs($0, lb: true) } }
  }
  func relayFailed() {
    for d in Self.dirs {
      store.recordWebSocketState(.capture(direction: d, state: .contentStoppedUntilReconnect, diagnostic: d == .clientToServer ? .init(code: "relayNotAttached") : nil), token: token)
      transportEnded(direction: d)
    }
    cancel()
  }
  func joined() {
    let rem = state.withLock { s -> [WSEnd] in
      s.active = false
      return s.ends.popAll()
    }
    cont?.finish()
    rem.forEach { store.endWebSocket(token: token, transport: $0) }
  }
}
actor WSObservation {
  private final class Msg {
    var md: WSM, cap: Bool, final = false, app: WSA?, wire: WSA?, chg: WSR?
    var utf8 = WSUTF8(), closeUTF8 = WSUTF8(), closeN = 0, code: UInt16 = 0
    let stamp: WSTs
    var isData: Bool { md.kind == .text || md.kind == .binary }
    init(_ md: WSM, _ s: WSTs, _ cap: Bool, _ chg: consuming WSR?) {
      (self.md, stamp, self.cap) = (md, s, cap)
      self.chg = chg
    }
    func touch(_ at: Date, _ mono: UInt64) { (md.lastObservedAt, md.monotonicEnd) = (at, mono) }
    func dropAcc() {
      app.pop()?.revoke()
      wire.pop()?.revoke()
    }
  }
  private final class Dir {
    let val: WSD
    var hdr: [UInt8] = [], mask: [UInt8] = [], fStamp: WSTs?, fOrder: WebSocketOrder?, fAt = Date(), fMono: UInt64 = 0
    var rem: UInt64 = 0, msgBytes: UInt64 = 0, inPay = false, active = false, msgComp = false, stopped = false, ended = false, mOff = 0, msgFrames = 0
    var inf: WSInflater?, data: Msg?, cur: Msg?
    init(_ v: WSD) { val = v }
    func resetFrame() {
      hdr.removeAll(keepingCapacity: true)
      mask.removeAll(keepingCapacity: true)
      fStamp = nil
    }
    func closeState() {
      (stopped, rem, inPay, active, cur, data) = (true, 0, false, false, nil, nil)
      resetFrame()
      inf.pop()?.close()
    }
    var msgs: [Msg] { if let data, let cur, data === cur { [data] } else { [data, cur].compactMap { $0 } } }
  }
  private final class Scratch {
    var buf = [UInt8](repeating: 0, count: 32_768)
    let res: WSR
    init?(_ r: consuming WSR) {
      guard r.category == .working, r.bytes == 32_768 else { return nil }
      res = r
    }
  }
  private let tok: WSTok, store: FlowStore, mode: WSMode, handle: WSHandle, lim: WSWorkLimiter, limits: WSL
  private var scratch: Scratch?, nextID: UInt64 = 0
  private let cli = Dir(.clientToServer), srv = Dir(.serverToClient)
  private var budget: WSB { store.webSocketBudget }
  private var wsLim: WSL { store.webSocketLimits }
  private func side(_ d: WSD) -> Dir { d == .clientToServer ? cli : srv }
  private func rec(_ e: WebSocketMetadataOnlyUpdate) { store.recordWebSocketState(e, token: tok) }
  private func obs(_ d: WSD, app: Int = 0, lb: Bool = false) { rec(.observedBytes(direction: d, wire: 0, application: UInt64(app), lowerBound: lb)) }
  init(_ tok: WSTok, _ store: FlowStore, _ assess: WSHandshakeCheck, _ handle: WSHandle, _ lim: WSWorkLimiter) {
    var l = store.webSocketLimits
    (l.quantumBytes, l.quantumFrames) = (min(l.quantumBytes, 32_768), min(l.quantumFrames, 64))
    (self.tok, self.store, mode, self.handle, self.lim, limits) = (tok, store, assess.mode, handle, lim, l)
  }
  func drain() async {
    if let r = store.takeWebSocketScratchReservation(token: tok) { scratch = Scratch(r) }
    if scratch == nil { handle.cancel() }
    else if case .messages(let comp?) = mode {
      for d in [cli, srv] { do { d.inf = try WSInflater(comp.params(d.val), budget, lim, tok.sessionID) } catch { stop(d, "inflateInitialization") } }
    }
    if let stream = handle.stream {
      for await input in stream {
        refreshEpoch()
        if handle.isCancelled || store.webSocketSummary(token: tok) == nil { break }
        if case .chunk(let c) = input {
          await process(c)
          handle.finishChunk(c.bytes.count)
        } else if case .eof(let e) = input { transportEnded(e) }
        if handle.isCancelled || (cli.ended && srv.ended) { break }
      }
    }
    for d in [cli, srv] where !d.ended { stop(d, "observationStopped") }
    handle.cancel()
    scratch = nil
  }
  private func process(_ c: WSHandle.Chunk) async {
    let d = side(c.dir), bs = c.bytes, base = bs.startIndex
    guard !d.stopped, !handle.isCancelled else { return }
    guard limits.quantumBytes > 0, limits.quantumFrames > 0 else { return stop(d, "invalidParserQuantum") }
    var cur = 0
    while cur < bs.count && !d.stopped && !handle.isCancelled {
      refreshEpoch()
      guard let pChg = budget.reserve(category: .working, bytes: 65_536), let eChg = budget.reserve(category: .metadata, bytes: 132_096) else { return stop(d, "observationWorkingMemory") }
      var used = 0, frames = 0
      let q = min(bs.count - cur, limits.quantumBytes)
      while !d.stopped && !handle.isCancelled && used < q && frames < limits.quantumFrames {
        if d.inPay {
          let n = Int(min(d.rem, UInt64(min(32_768, q - used)))), s = base + cur + used
          var part = Data(bs[s..<(s + n)])
          if !d.mask.isEmpty { for i in part.indices { (part[i], d.mOff) = (part[i] ^ d.mask[d.mOff], (d.mOff + 1) & 3) } }
          (used, d.rem) = (used + n, d.rem - UInt64(n))
          await handlePayload(part, d, c.at, c.mono)
          if !d.stopped && !handle.isCancelled && d.rem == 0 {
            frames += 1
            await handleFrameEnd(d, c.at, c.mono)
          }
          continue
        }
        let b = bs[base + cur + used]
        if d.hdr.isEmpty {
          guard let off = UInt32(exactly: cur + used) else { return _ = failParse(d, "orderOffsetOverflow") }
          (d.fStamp, d.fOrder, d.fAt, d.fMono) = (c.stamp, .init(ingressSequence: c.stamp.ingressSequence, offset: off), c.at, c.mono)
          d.hdr.append(b)
          used += 1
          startHeader(d, c.at, c.mono)
          continue
        }
        d.hdr.append(b)
        used += 1
        let lc = d.hdr[1] & 0x7F, ext = lc == 126 ? 2 : (lc == 127 ? 8 : 0), masked = d.hdr[1] & 0x80 != 0
        guard d.hdr.count == 2 + ext + (masked ? 4 : 0) else { continue }
        guard validateFrame(d, ext, masked, c.at, c.mono) else { break }
        if d.rem == 0 {
          frames += 1
          await handleFrameEnd(d, c.at, c.mono)
        } else { d.inPay = true }
      }
      if used > 0 { d.cur?.touch(c.at, c.mono) }
      pChg.release()
      eChg.release()
      cur += used
      if d.stopped || used == 0 { break }
      await Task.yield()
    }
  }
  private func startHeader(_ d: Dir, _ at: Date, _ mono: UInt64) {
    let op = d.hdr[0] & 15
    if mode != .opaqueFrames && op == 0, let act = d.data {
      d.cur = act
      act.touch(at, mono)
      return
    }
    guard let stamp = d.fStamp, let order = d.fOrder else { return }
    guard nextID < .max else { return stop(d, "eventIDExhausted") }
    nextID += 1
    let kind: WebSocketEventKind = mode == .opaqueFrames ? .opaqueFrame : ([1: .text, 2: .binary, 8: .close, 9: .ping, 10: .pong][Int(op)] ?? .diagnostic)
    var md = WSM(id: nextID, order: order, direction: d.val, kind: kind)
    (md.opcode, md.firstObservedAt, md.lastObservedAt, md.monotonicStart, md.monotonicEnd) = (op, d.fAt, d.fAt, d.fMono, d.fMono)
    if mode == .opaqueFrames { (md.integrity, md.lowerBound) = (.opaque, true) }
    let st = store.webSocketRecordingState(), capSt = store.webSocketSummary(token: tok).map { d.val == .clientToServer ? $0.clientToServer.capture : $0.serverToClient.capture }
    var cap = stamp.enabled && st.enabled && st.epoch == stamp.epoch && capSt != .opaquePausedUntilReconnect
    let fLim = max(0, min(64, wsLim.fragmentDescriptors))
    guard let chg = budget.reserve(category: .metadata, bytes: 1152 + (cap ? 64 * fLim : 0)) else { return stop(d, "eventMetadataLimit") }
    if cap {
      let r = store.publishWebSocket(.init(metadata: md, stamp: stamp), token: tok, captureEpoch: stamp.epoch)
      cap = r == .accepted
      if r == .captureBudgetExhausted { return stop(d, "eventAdmissionLimit") }
    } else { rec(.droppedEvents(direction: d.val, count: 1)) }
    d.cur = Msg(md, stamp, cap, chg)
  }
  private func validateFrame(_ d: Dir, _ ext: Int, _ masked: Bool, _ at: Date, _ mono: UInt64) -> Bool {
    guard masked == (d.val == .clientToServer) else { return failParse(d, "invalidMask") }
    var len = UInt64(d.hdr[1] & 0x7F)
    if ext > 0 {
      if ext == 8 && d.hdr[2] & 0x80 != 0 { return failParse(d, "invalidLengthHighBit") }
      len = d.hdr[2..<(2 + ext)].reduce(0) { ($0 << 8) | UInt64($1) }
      if (ext == 2 && len < 126) || (ext == 8 && len < 65_536) { return failParse(d, "nonMinimalLength") }
    }
    let op = d.hdr[0] & 0x0F, fin = d.hdr[0] & 0x80 != 0, rsv = (d.hdr[0] >> 4) & 7, wLim = UInt64(max(0, limits.messageWireBytes))
    var msgStart = false, msgEnd = false, comp = false
    guard len <= wLim else { return failParse(d, "messageWireLimit") }
    if case .messages(let c) = mode {
      guard [UInt8(0), 1, 2, 8, 9, 10].contains(op) else { return failParse(d, "invalidOpcode") }
      guard rsv & 3 == 0, rsv & 4 == 0 || (c != nil && (op == 1 || op == 2)) else { return failParse(d, "invalidRSV") }
      if op >= 8 { guard fin, len <= 125 else { return failParse(d, "invalidControlFrame") } } else {
        if op == 0 { guard d.active else { return failParse(d, "unexpectedContinuation") } } else {
          guard !d.active else { return failParse(d, "overlappingDataMessage") }
          (msgStart, d.msgBytes, d.msgFrames, d.msgComp) = (true, 0, 0, rsv & 4 != 0)
        }
        guard d.msgFrames < max(0, limits.messageFrames), len <= wLim - d.msgBytes else { return failParse(d, "messageLimit") }
        (d.msgFrames, d.msgBytes, comp, msgEnd, d.active) = (d.msgFrames + 1, d.msgBytes + len, d.msgComp, fin, !fin)
      }
    }
    switch lim.admit(tok.sessionID, f: 1) {
    case .allowed: break
    case .stopSession:
      handle.cancel()
      return false
    case .stopDirection:
      stop(d, "frameWorkLimit")
      return false
    }
    guard let m = d.cur else {
      stop(d, "missingFrameStart")
      return false
    }
    m.touch(at, mono)
    if msgStart { d.data = m }
    m.md.fragmentCount += 1
    let fLim = max(0, min(64, wsLim.fragmentDescriptors))
    if m.cap && m.md.fragments.count < fLim { m.md.fragments.append(.init(opcode: op, fin: fin, rsv: rsv, masked: masked, length: len, observedAt: d.fAt)) }
    else if m.md.fragmentCount > UInt64(fLim) { m.md.descriptorTruncated = true }
    (m.md.compressed, m.final, d.rem, d.mask, d.mOff) = (comp, mode == .opaqueFrames || op >= 8 || msgEnd, len, masked ? Array(d.hdr.suffix(4)) : [], 0)
    return true
  }
  private func handlePayload(_ bs: Data, _ d: Dir, _ at: Date, _ mono: UInt64) async {
    guard let m = d.cur else { return }
    m.touch(at, mono)
    m.md.wirePayloadBytes += UInt64(bs.count)
    append(bs, m, .wirePayload, d)
    if mode == .opaqueFrames { return }
    if m.md.compressed { return await inflate(bs, false, m, d) }
    if m.isData {
      guard lim.admit(tok.sessionID, exp: bs.count) == .allowed else { return stop(d, "expandedWorkLimit") }
      obs(d.val, app: bs.count)
    }
    decoded(bs, m, d)
  }
  private func handleFrameEnd(_ d: Dir, _ at: Date, _ mono: UInt64) async {
    d.inPay = false
    defer { d.resetFrame() }
    guard let m = d.cur else { return }
    m.touch(at, mono)
    if m.final {
      if m.md.compressed { await inflate(Data(), true, m, d) }
      guard !d.stopped else { return }
      if m.md.kind == .text {
        m.md.utf8 = m.utf8.finish() ? .valid : .invalid
        if m.md.utf8 == .invalid { return failMsg(m, d, "invalidTextUTF8") }
      } else if m.md.kind == .close {
        let ok = m.closeN == 0 || ((1000...1014).contains(m.code) && ![1004, 1005, 1006].contains(m.code)) || (3000...4999).contains(m.code)
        guard m.closeN != 1, ok, m.closeUTF8.finish() else { return failMsg(m, d, "invalidClosePayload") }
        m.md.closeCode = m.closeN == 0 ? nil : m.code
        rec(.closeFrame(direction: d.val, code: m.md.closeCode))
      }
      finish(m, true)
      if m.isData { d.data = nil }
    }
    d.cur = nil
  }
  @discardableResult private func failParse(_ d: Dir, _ code: String) -> Bool {
    d.msgs.forEach { $0.md.integrity = .invalid }
    stop(d, code)
    return false
  }
  private func failMsg(_ m: Msg, _ d: Dir, _ code: String) {
    let diag = WSDg(code: code)
    (m.md.integrity, m.md.diagnostics) = (.invalid, [diag])
    finish(m, true)
    stop(d, diag)
  }
  private func refreshEpoch() {
    let st = store.webSocketRecordingState()
    for m in cli.msgs + srv.msgs where !st.enabled || st.epoch != m.stamp.epoch {
      m.cap = false
      m.dropAcc()
    }
  }
  private func append(_ bs: Data, _ m: Msg, _ kind: WebSocketPayloadKind, _ d: Dir) {
    guard m.cap else { return }
    let kp: ReferenceWritableKeyPath<Msg, WSA?> = kind == .application ? \.app : \.wire
    if m[keyPath: kp] == nil { m[keyPath: kp] = store.makeWebSocketAccumulator(token: tok, eventID: m.md.id, epoch: m.stamp.epoch, kind: kind) }
    if m[keyPath: kp]?.append(bs, expectedEpoch: m.stamp.epoch) != true {
      let st = store.webSocketRecordingState()
      if !st.enabled || st.epoch != m.stamp.epoch { m.cap = false } else { stop(d, "prefixWorkingLimit") }
    }
  }
  private func decoded(_ bs: Data, _ m: Msg, _ d: Dir) {
    m.md.decodedBytes += UInt64(bs.count)
    if m.isData && m.md.decodedBytes > UInt64(max(0, wsLim.messageExpandedBytes)) { return stop(d, "messageExpandedLimit") }
    if m.md.kind == .text { _ = m.utf8.feed(bs) }
    else if m.md.kind == .close {
      var i = bs.startIndex
      for b in bs where m.closeN < 2 { (m.code, m.closeN, i) = ((m.code << 8) | UInt16(b), m.closeN + 1, i + 1) }
      if i < bs.endIndex {
        _ = m.closeUTF8.feed(Data(bs[i...]))
        m.closeN += bs.endIndex - i
      }
    }
    append(bs, m, .application, d)
  }
  private func inflate(_ bs: Data, _ final: Bool, _ m: Msg, _ d: Dir) async {
    guard let inf = d.inf else { return stop(d, "inflateUnavailable") }
    var cur = 0
    while !handle.isCancelled && !d.stopped {
      refreshEpoch()
      guard let chg = budget.reserve(category: .working, bytes: 65_536) else { return stop(d, "inflateOutputWorkingMemory") }
      var out = Data()
      let slice = Data(bs.dropFirst(cur))
      let prog = scratch.map { s in s.buf.withUnsafeMutableBytes { inf.feed(slice, final: final, scratch: $0) { out.append($0) } } } ?? inf.feed(slice, final: final, scratch: nil) { out.append($0) }
      refreshEpoch()
      if !handle.isCancelled && !d.stopped { decoded(out, m, d) }
      chg.release()
      obs(d.val, app: prog.produced)
      cur += prog.consumed
      switch prog.status {
      case .yield: await Task.yield()
      case .needsInput, .messageComplete: return
      case .stopped(let diag): return stop(d, diag)
      case .opaqueCompression: return stop(d, "opaqueCompression")
      }
    }
  }
  private func finish(_ m: Msg, _ done: Bool) {
    guard m.cap else { return m.dropAcc() }
    let d = side(m.md.direction)
    if mode != .opaqueFrames && m.app == nil { append(Data(), m, .application, d) }
    if m.wire == nil { append(Data(), m, .wirePayload, d) }
    guard m.cap else { return }
    m.md.completedAt = done ? m.md.lastObservedAt : nil
    let appT = m.md.decodedBytes > UInt64(max(0, wsLim.decodedPrefixBytes)), wireT = m.md.wirePayloadBytes > UInt64(max(0, wsLim.wirePrefixBytes))
    if (appT || wireT) && m.md.integrity == .transportComplete { m.md.integrity = .captureTruncated }
    let r = store.publishWebSocket(
      .init(metadata: m.md, stamp: m.stamp,
            application: m.app.pop()?.take(kind: .application, complete: done, truncated: appT),
            wirePayload: m.wire.pop()?.take(kind: .wirePayload, complete: done, truncated: wireT)),
      token: tok, captureEpoch: m.stamp.epoch)
    m.cap = false
    if r == .captureBudgetExhausted { stop(d, "eventPublishLimit") }
  }
  private func stop(_ d: Dir, _ code: String) { stop(d, .init(code: code)) }
  private func stop(_ d: Dir, _ diag: WSDg) {
    guard !d.stopped else { return }
    for m in d.msgs {
      if m.md.integrity == .transportComplete || m.md.integrity == .captureTruncated { m.md.integrity = .observationStopped }
      m.md.captureAbandoned = true
      if m.md.diagnostics.isEmpty { m.md.diagnostics = [diag] }
      finish(m, false)
    }
    d.closeState()
    rec(.capture(direction: d.val, state: .contentStoppedUntilReconnect, diagnostic: diag))
    obs(d.val, lb: true)
    if cli.stopped && srv.stopped { handle.cancel() }
  }
  private func transportEnded(_ e: WSEnd) {
    let d = side(e.direction)
    guard !d.ended else { return }
    d.ended = true
    if !d.stopped && (!d.hdr.isEmpty || d.inPay || d.active) {
      for m in d.msgs {
        (m.md.integrity, m.md.captureAbandoned) = (.incompleteTransport, true)
        finish(m, false)
      }
    }
    d.closeState()
    handle.markEnd(e.direction)
    store.endWebSocket(token: tok, transport: e)
  }
}
final class WSCoord: Sendable {
  private struct Slot: Sendable { var handle: WSHandle? = nil, task: Task<Void, Never>? = nil, done = false }
  private struct State: Sendable {
    var accepting = true, begins = 0, slots: [UUID: Slot] = [:], waiters: [Waiter<Void>] = []
    mutating func drainWaiters() -> [Waiter<Void>] { begins == 0 && slots.isEmpty ? waiters.popAll() : [] }
    mutating func complete(_ id: UUID) -> (Slot?, [Waiter<Void>]) {
      if slots[id]?.task != nil { return (slots.pop(id), drainWaiters()) }
      slots[id]?.done = true
      return (nil, drainWaiters())
    }
  }
  private let store: FlowStore, clock: WSClock, lim: WSWorkLimiter, ctl: WSRecCtrl?, state = PLock(initialState: State())
  init(store: FlowStore, clock: WSClock = .live, controller: WSRecCtrl? = nil) {
    var l = store.webSocketLimits
    (l.quantumBytes, l.quantumNativeOperations) = (min(l.quantumBytes, 32_768), min(l.quantumNativeOperations, 64))
    (self.store, self.clock, ctl, lim) = (store, clock, controller, WSWorkLimiter(limits: l, budget: store.webSocketBudget, now: clock.monotonicNow))
  }
  func begin(flowID: Int, request req: ReqHead, response res: ResHead, eventLoop: EL) -> WSHandle? {
    guard state.withLock({ s -> Bool in
      guard s.accepting else { return false }
      s.begins += 1
      return true
    }) else { return nil }
    defer {
      state.withLock { s -> [Waiter<Void>] in
        s.begins -= 1
        return s.drainWaiters()
      }.forEach { $0.resume() }
    }
    guard let stg = WSPendingHandshake.reserve(req, res, store.webSocketBudget, true), let hChg = store.webSocketBudget.reserve(category: .metadata, bytes: 512) else { return nil }
    defer { _ = stg.bytes }
    guard [req.headers, res.headers].contains(where: { $0[canonicalForm: "upgrade"].contains { $0.lwr == "websocket" } }) else { return nil }
    let assess = WSHandshakeCheck.evaluate(request: req, response: res), sid = UUID()
    let hasSlot = state.withLock { s -> Bool in
      guard s.accepting, assess.mode != .disabled, s.slots.count < max(0, store.webSocketLimits.observingSessions) else { return false }
      s.slots[sid] = Slot()
      return true
    }
    var pub = false
    defer { if hasSlot && !pub { withExtendedLifetime(state.withLock { $0.slots.pop(sid) }) {} } }
    guard let tok = store.beginWebSocket(flowID: flowID, handshake: assess.handshake, contentAllowed: hasSlot) else { return nil }
    guard hasSlot, let sum = store.webSocketSummary(token: tok), sum.clientToServer.capture != .metadataOnly, let jobChg = store.webSocketBudget.reserve(category: .metadata, bytes: 2048) else {
      store.releaseWebSocketObservation(token: tok)
      store.recordWebSocketState(.observedBytes(direction: .clientToServer, wire: 0, application: 0, lowerBound: true), token: tok)
      return WSHandle(tok, store, false, hChg, nil, clock, true)
    }
    let handle = WSHandle(tok, store, true, hChg, jobChg, clock, assess.mode == .opaqueFrames), obs = WSObservation(tok, store, assess, handle, lim)
    _ = store.registerWebSocketCancellation(token: tok) { [weak handle] in handle?.cancel() }
    ctl?.register(handle)
    let (sBox, stRef, lRef, cRef) = (state, store, lim, ctl)
    let task = Task {
      await obs.drain()
      handle.joined()
      stRef.releaseWebSocketObservation(token: tok)
      lRef.remove(tok.sessionID)
      cRef?.unregister(tok)
      let (rem, ws) = sBox.withLock { $0.complete(sid) }
      withExtendedLifetime(rem) {}
      ws.forEach { $0.resume() }
    }
    let stopping = state.withLock { s -> Bool in
      if s.slots[sid]?.done == true { s.slots.pop(sid) } else { s.slots[sid] = Slot(handle: handle, task: task) }
      return !s.accepting
    }
    pub = true
    if stopping { handle.cancel() }
    return handle
  }
  func stopAdmission() { state.withLock { $0.accepting = false } }
  func shutdown() async {
    while true {
      let (hs, ts, done) = state.withLock { s -> ([WSHandle], [Task<Void, Never>], Bool) in
        s.accepting = false
        return (s.slots.values.compactMap(\.handle), s.slots.values.compactMap(\.task), s.begins == 0 && s.slots.isEmpty)
      }
      hs.forEach { $0.cancel() }
      if done { return }
      if !ts.isEmpty {
        for t in ts { await t.value }
      } else {
        await waitDrain(state) { s, c in
          if s.begins == 0 && s.slots.isEmpty { return true }
          s.waiters.append(c)
          return false
        }
      }
    }
  }
}
