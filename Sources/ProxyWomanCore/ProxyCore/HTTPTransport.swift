import Darwin
import Foundation
import Localization
import NIOCore
import NIOHPACK
import NIOHTTP1
import NIOHTTP2
typealias H2Mux = HTTP2StreamMultiplexer
import NIOPosix
import NIOSSL
import NIOTLS

enum HTTPWire {
  static func request(_ head: ReqHead, target: ReqTarget, src: WireVer, dst: WireVer, end: Bool, bodyLen: UInt64? = nil, plan: FramingPlan? = nil) throws -> ReqHead {
    var r = head
    (r.version, r.uri) = (dst.http, head.method == .CONNECT ? target.authority : target.originForm)
    if let plan { r.headers = try plannedFields(plan, dst) } else {
      let cs = try prepCodings(head.headers, bodyLen != nil, src, dst)
      if !cs.isEmpty, cs.last != "chunked" { throw WireError.unsupportedTransferCoding }
      r.headers = try fields(head.headers, dst, src != .http2 && dst != .http2)
      if let bodyLen {
        r.headers.drop("transfer-encoding")
        if bodyLen > 0 || head.headers.hasCL || head.headers.hasTE { setLen(bodyLen, &r.headers, dst) } else { r.headers.drop("content-length") }
      } else { try applyFraming(&r.headers, head.headers, cs, src, dst, end, true) }
      if dst == .http1_0 {
        r.headers.drop("trailer")
        if head.isKeepAlive { r.headers.set("Connection", "keep-alive") }
      }
    }
    if !r.headers.contains(name: "host") { r.headers.add(dst == .http2 ? "host" : "Host", target.hostHeader) }
    return r
  }
  static func response(_ head: ResHead, method: HTTPMethod, src: WireVer, dst: WireVer, end: Bool, bodyLen: UInt64? = nil, plan: FramingPlan? = nil) throws -> ResHead {
    var r = head
    r.version = dst.http
    if let plan {
      r.headers = try plannedFields(plan, dst)
      return r
    }
    let cs = try prepCodings(head.headers, bodyLen != nil, src, dst), ok = bodyAllowed(method, head.status)
    r.headers = try fields(head.headers, dst, head.status == .switchingProtocols && src != .http2 && dst != .http2)
    if let bodyLen {
      r.headers.drop("transfer-encoding")
      if !ok { r.headers.drop("trailer") }
      if !head.status.hasEntityBody { r.headers.drop("content-length") } else { setLen(bodyLen, &r.headers, dst) }
    } else if !ok {
      r.headers.drop("transfer-encoding", "trailer")
      if !head.status.hasEntityBody || (method != .HEAD && head.status != .notModified) { r.headers.drop("content-length") }
    } else { try applyFraming(&r.headers, head.headers, cs, src, dst, end, false) }
    if dst != .http2 {
      if dst == .http1_0 { r.headers.drop("trailer") }
      let close = ok && !r.headers.hasCL && (dst == .http1_0 || (!cs.isEmpty && cs.last != "chunked"))
      if head.status != .switchingProtocols {
        if close || !isPersistent(head, method) { r.headers.set("Connection", "close") }
        else if dst == .http1_0 { r.headers.set("Connection", "keep-alive") }
      }
    }
    return r
  }
  private static func applyFraming(_ hs: inout Hdrs, _ orig: Hdrs, _ cs: [String], _ src: WireVer, _ dst: WireVer, _ end: Bool, _ req: Bool) throws {
    if dst == .http2 { hs.drop("transfer-encoding") }
    else if src == .http2 {
      if end { hs.set("Content-Length", "0") }
      else if dst == .http1_1 {
        hs.drop("content-length")
        hs.set("Transfer-Encoding", "chunked")
      } else if req, !hs.hasCL { throw WireError.requestLengthRequired }
    } else if dst == .http1_0 {
      if req, !cs.isEmpty || (orig[canonicalForm: "content-length"].contains { (UInt64($0) ?? 0) > 0 } && !hs.hasCL) { throw WireError.requestLengthRequired }
      hs.drop("transfer-encoding")
    } else if !cs.isEmpty {
      hs.drop("content-length")
      (cs == ["chunked"] ? ["chunked"] : orig["transfer-encoding"]).forEach { hs.add("Transfer-Encoding", $0) }
    } else if !hs.hasCL, !req || orig.hasCL { hs.add("Transfer-Encoding", "chunked") }
  }
  private static func prepCodings(_ hs: Hdrs, _ hasLen: Bool, _ src: WireVer, _ dst: WireVer) throws -> [String] {
    if !hasLen { return try checkedCodings(hs, src, dst) }
    try validate(hs)
    return []
  }
  static func trailers(_ fs: Hdrs, dst: WireVer, allowed: Bool) throws -> Hdrs? {
    try validate(fs)
    guard dst != .http1_0, allowed else { return nil }
    var r = try fields(fs, dst, false)
    r.drop("content-length", "transfer-encoding", "host", "trailer", "te")
    return r.isEmpty ? nil : r
  }
  static func bodyAllowed(_ m: HTTPMethod, _ st: Status) -> Bool { m != .HEAD && st.hasEntityBody && st != .notModified }
  static func isPersistent(_ h: ResHead, _ m: HTTPMethod) -> Bool {
    h.version == .http2 || (bodyAllowed(m, h.status) ? h.isKeepAlive : ResHead(version: h.version, status: h.status, headers: Hdrs(h.headers.map { ($0.name, $0.value) })).isKeepAlive)
  }
  static func requestEncoder() -> HTTPRequestEncoder {
    var c = HTTPRequestEncoder.Configuration()
    c.automaticallySetFramingHeaders = false
    return .init(configuration: c)
  }
  static func responseEncoder() -> HTTPResponseEncoder {
    var c = HTTPResponseEncoder.Configuration()
    c.automaticallySetFramingHeaders = false
    return .init(configuration: c)
  }
  static func codings(_ hs: Hdrs) throws -> [String] {
    var out: [String] = []
    for v in hs["transfer-encoding"] {
      var items: [String] = [], item = "", q = false, esc = false
      for ch in v {
        if esc || (q && ch == "\\") { (esc, item) = (!esc, item + String(ch)) }
        else if ch == "," && !q { (items, item) = (items + [item], "") }
        else { (q, item) = (ch == "\"" ? !q : q, item + String(ch)) }
      }
      guard !q && !esc else { throw WireError.unsupportedTransferCoding }
      for raw in items + [item] {
        let c = raw.trimmed, tok = c.splitAll(";", max: 1)[0].trimmed.lwr
        guard !tok.isEmpty, tok.utf8.allSatisfy(\.isToken), tok != "chunked" || c.lwr == "chunked" else { throw WireError.unsupportedTransferCoding }
        out.append(tok)
      }
    }
    if let i = out.firstIndex(of: "chunked"), i != out.count - 1 { throw WireError.unsupportedTransferCoding }
    return out
  }
  static func validate(_ hs: Hdrs) throws {
    for (k, v) in hs { guard !k.isEmpty, k.utf8.allSatisfy(\.isToken), v.utf8.allSatisfy({ $0 == 9 || ($0 >= 32 && $0 != 127) }) else { throw WireError.invalidHeader } }
  }
  static func checkedCodings(_ hs: Hdrs, _ src: WireVer, _ dst: WireVer) throws -> [String] {
    try validate(hs)
    let ls = hs["content-length"].flatMap { $0.splitAll(",").map(\.trimmed) }
    for l in ls { guard !l.isEmpty, l.utf8.allSatisfy({ (48...57).contains($0) }), UInt64(l) != nil, l == ls.first else { throw WireError.invalidContentLength } }
    let cs = try codings(hs)
    if !cs.isEmpty && !ls.isEmpty { throw WireError.invalidFraming }
    if (src == .http2 && !cs.isEmpty) || (dst != .http1_1 && cs.contains { $0 != "chunked" }) { throw WireError.unsupportedTransferCoding }
    return cs
  }
  private static func plannedFields(_ plan: FramingPlan, _ dst: WireVer) throws -> Hdrs {
    let orig = Hdrs(fields: plan.head.headers)
    var r = try fields(orig, dst, false)
    if dst == .http1_1 { orig["transfer-encoding"].forEach { r.add("Transfer-Encoding", $0) } }
    if dst != .http2, plan.closeDelimited || orig[canonicalForm: "connection"].contains("close") { r.set("Connection", "close") }
    return r
  }
  private static func fields(_ hs: Hdrs, _ dst: WireVer, _ upgrade: Bool) throws -> Hdrs {
    try validate(hs)
    let nom = Set(hs[canonicalForm: "connection"].map { $0.lwr }), blocked: Set<String> = ["connection", "proxy-connection", "keep-alive", "transfer-encoding", "upgrade"], cks = hs["cookie"]
    guard nom.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy(\.isToken) }) else { throw WireError.invalidHeader }
    var r = Hdrs(), wroteCk = false
    for (k, v) in hs {
      let l = k.lwr
      if blocked.contains(l) || nom.contains(l) { continue }
      if l == "te" {
        if dst == .http2 {
          guard v.trimmed.lwr == "trailers" else { throw WireError.invalidHeader }
          r.add("te", "trailers")
        }
        continue
      }
      if l == "cookie" && dst != .http2 {
        if !wroteCk {
          r.add(k, cks.joined(separator: "; "))
          wroteCk = true
        }
      } else { r.add(dst == .http2 ? l : k, v) }
    }
    if upgrade && nom.contains("upgrade") && hs.contains(name: "upgrade") {
      hs["upgrade"].forEach { r.add("Upgrade", $0) }
      r.add("Connection", "Upgrade")
    }
    return r
  }
  private static func setLen(_ n: UInt64, _ hs: inout Hdrs, _ dst: WireVer) {
    hs.drop("content-length")
    hs.add(dst == .http2 ? "content-length" : "Content-Length", String(n))
  }
  static func plan(orig: MHead, edited: MHead, body: HTTPBodyDescriptor, src: WireVer, dst: WireVer, method: String, limits: PxLim = .init()) throws -> FramingPlan {
    guard body.complete, let len = body.length, len >= 0 else { throw HTTPMutationError(code: .bodyIncomplete, field: .body) }
    try MVal.validateBodyEdit(original: orig, edited: edited, body: body, limits: limits)
    var ok = true, desc = body
    if case .response(let st, _, _) = edited { ok = bodyAllowed(.init(rawValue: method), .init(statusCode: st)) }
    if !ok { (desc.changed, desc.trailers) = (false, []) }
    let fn: Set<String> = ["content-length", "transfer-encoding", "trailer"]
    let norm = try MVal.normalize(head: withHeaders(edited, edited.headers.filter { !fn.contains($0.name.lwr) } + orig.headers.filter { fn.contains($0.name.lwr) }), body: desc, limits: limits)
    var hs = try fields(Hdrs(fields: norm.head.headers), dst, false)
    let origH = Hdrs(fields: orig.headers), cs = body.changed ? [] : try checkedCodings(origH, src, dst), chunked = cs.last == "chunked"
    if case .request = edited, !cs.isEmpty, !chunked { throw WireError.unsupportedTransferCoding }
    let close = ok && !body.changed && dst != .http2 && ((!cs.isEmpty && !chunked) || (src == .http1_0 && dst == .http1_0 && !origH.hasCL && !chunked))
    var ts = ok && !body.changed && dst != .http1_0 ? body.trailers : [], os: [RuleOutcomeCode] = []
    if body.changed && !ok { os.append(.breakpointBodyIgnored) }
    if body.changed && !body.trailers.isEmpty { os.append(.breakpointTrailersDropped) }
    hs.drop("content-length", "transfer-encoding")
    if !ok {
      ts = []
      if case .response(let st, _, _) = edited, Status(statusCode: st).hasEntityBody, let rep = origH.first(name: "content-length") { hs.add(dst == .http2 ? "content-length" : "Content-Length", rep) }
    } else if !body.changed && dst == .http1_1 && (!cs.isEmpty || (src == .http2 && !ts.isEmpty)) {
      (cs.isEmpty ? ["chunked"] : origH["transfer-encoding"]).forEach { hs.add("Transfer-Encoding", $0) }
    } else if !close { setLen(UInt64(len), &hs, dst) }
    if ts.isEmpty { hs.drop("trailer") }
    if dst != .http2, close || origH[canonicalForm: "connection"].contains("close") { hs.set("Connection", "close") }
    if Hdrs(fields: edited.headers)["content-length"] != hs["content-length"] { os.append(.breakpointLengthCorrected) }
    return FramingPlan(head: withHeaders(norm.head, hs.fields), trailers: ts, bodyAllowed: ok, closeDelimited: close, outcomes: os)
  }
  static func withHeaders(_ h: MHead, _ hs: [HFld]) -> MHead {
    switch h {
    case .request(let t, _): .request(t, headers: hs)
    case .response(let s, let r, _): .response(status: s, reason: r, headers: hs)
    }
  }
}
protocol HTTP1FramingHead: Equatable {
  var version: HTTPVersion { get }
  var headers: Hdrs { get }
  var isInterim: Bool { get }
}
extension HTTPRequestHead: HTTP1FramingHead { var isInterim: Bool { false } }
extension HTTPResponseHead: HTTP1FramingHead { var isInterim: Bool { status.isInterim } }
final class HTTP1Framer<Head: HTTP1FramingHead>: ChannelOutboundHandler, RemHandler {
  typealias OutboundIn = HTTPPart<Head, IOData>
  typealias OutboundOut = OutboundIn
  private enum State { case idle, ordinary, compound, failed }
  private var st = State.idle
  func write(context: Ctx, data: NIOAny, promise: Promise<Void>?) {
    do {
      switch unwrapOutboundIn(data) {
      case .head(let h):
        guard st == .idle, h.version.major == 1 else { throw WireError.invalidFraming }
        try HTTPWire.validate(h.headers)
        let cs = try HTTPWire.codings(h.headers)
        st = h.isInterim ? .idle : (cs.count > 1 && cs.last == "chunked" ? .compound : .ordinary)
        context.write(data, promise: promise)
      case .body(let b):
        guard st == .ordinary || st == .compound else { throw WireError.invalidFraming }
        if st == .compound, b.readableBytes > 0 { write([.body(.byteBuffer(Buf(string: String(b.readableBytes, radix: 16) + "\r\n"))), .body(b), .body(.byteBuffer(Buf(string: "\r\n")))], context, promise) }
        else { context.write(data, promise: promise) }
      case .end(let fs):
        guard st == .ordinary || st == .compound else { throw WireError.invalidFraming }
        let ts = try fs.flatMap { try HTTPWire.trailers($0, dst: .http1_1, allowed: true) }, comp = st == .compound
        st = .idle
        if comp {
          var b = Buf(string: "0\r\n")
          ts?.forEach { b.writeString("\($0.name): \($0.value)\r\n") }
          b.writeString("\r\n")
          write([.body(.byteBuffer(b)), .end(nil)], context, promise)
        } else { context.write(wrapOutboundOut(.end(ts)), promise: promise) }
      }
    } catch {
      st = .failed
      if let promise { promise.fail(error) } else { context.fireErrorCaught(error) }
    }
  }
  private func write(_ ps: [OutboundOut], _ c: Ctx, _ p: Promise<Void>?) {
    if let p { Future.andAllSucceed(ps.map { c.write(wrapOutboundOut($0)) }, promise: p) } else { ps.forEach { c.write(wrapOutboundOut($0), promise: nil) } }
  }
}
struct FramingPlan { let head: MHead, trailers: [HFld], bodyAllowed: Bool, closeDelimited: Bool, outcomes: [RuleOutcomeCode] }
struct RequestReplayBuffer {
  private var head: ReqHead?, body: Buf?, trailers: Hdrs?, done = false, size = 0
  private let limit: Int
  init(head: ReqHead, limit: Int = 1_048_576) {
    self.limit = max(0, limit)
    guard [.GET, .HEAD, .PUT, .DELETE, .OPTIONS, .TRACE].contains(head.method), !head.headers.isUpgrade, take(head.method.rawValue.utf8.count + head.uri.utf8.count), take(head.headers.estimatedBytes) else { return }
    self.head = head
  }
  private mutating func drop() { (head, body, trailers) = (nil, nil, nil) }
  mutating func append(_ part: CliReq) {
    guard head != nil else { return }
    guard !done else { return drop() }
    switch part {
    case .head, .body(.fileRegion): drop()
    case .body(.byteBuffer(let b)):
      guard take(b.len) else { return drop() }
      if b.len > 0 { if body != nil { body?.writeBytes(b.view) } else { body = b.copy } }
    case .end(let ts):
      if let ts, !take(ts.estimatedBytes) { return drop() }
      (trailers, done) = (ts, true)
    }
  }
  var replayParts: [CliReq]? { head.flatMap { done ? [.head($0)] + (body.map { [.body(.byteBuffer($0))] } ?? []) + [.end(trailers)] : nil } }
  private mutating func take(_ n: Int) -> Bool {
    guard n <= limit - size else { return false }
    size += n
    return true
  }
}
typealias UpstreamFactory = (String, Int, EL) -> Future<Channel>
enum UpPolicy: Hashable { case automatic, http1OnlyUpgrade, http1Only }
struct UpRoute: Hashable {
  let scheme: String, host: String, port: Int, policy: UpPolicy
  var rejectsListener = false
}
struct UpstreamSink {
  weak var ex: HTTPExchange?
  let att: Int
}
protocol UpLease: AnyObject {
  var channel: Channel { get }
  var version: WireVer { get }
  var wasReused: Bool { get }
  var isWritable: Bool { get }
  var streamID: HTTP2StreamID? { get }
  var responseHeaders: H2Headers? { get }
  func write(_ part: CliReq) -> Future<Void>
  func flush()
  func setReading(_ enabled: Bool)
  func release(reusable: Bool)
  func cancel(error: Error?)
  func detachForUpgrade() -> Channel?
}
extension UpLease {
  var streamID: HTTP2StreamID? { nil }
  var responseHeaders: H2Headers? { nil }
  func detachForUpgrade() -> Channel? { nil }
}
protocol DownstreamWriter: AnyObject {
  var eventLoop: EL { get }
  var version: WireVer { get }
  var isWritable: Bool { get }
  var isActive: Bool { get }
  var isAttached: Bool { get }
  var supportsUpgrade: Bool { get }
  func write(_ part: SrvRes) -> Future<Void>
  func flush()
  func setReading(_ enabled: Bool)
  func finish(keepAlive: Bool, after: Future<Void>?, discardUpload: Bool)
  func upgrade(lease: UpLease, observation: WSHandle?)
  func abort(_ error: Error)
  func closeConnection(_ mode: ProxyWomanCore.CloseMode)
}
extension DownstreamWriter {
  var isAttached: Bool { true }
  var supportsUpgrade: Bool { false }
  func closeConnection(_ mode: ProxyWomanCore.CloseMode) { abort(TxError.cancelled) }
  func upgrade(lease: UpLease, observation: WSHandle?) {
    lease.cancel(error: nil)
    abort(TxError.closed)
  }
}
class OutboundConn {
  let contextID: UUID, env: ProxyEnv, limits: TxLimits, upstreamPool: UpPool
  var knownClient: ClientApp?, downstreamTLSVersion: String?, forwardingAllowed = true
  private var pendB = 0
  init(contextID: UUID = UUID(), eventLoop: EL, environment: ProxyEnv, limits: TxLimits, factory: UpstreamFactory? = nil) {
    (self.contextID, env, self.limits, upstreamPool) = (contextID, environment, limits, UpPool(eventLoop, environment, limits, factory))
  }
  var clientIP: String? { nil }
  func onClient(_ cb: @escaping (ClientApp) -> Void) {}
  func whenForwardingAllowed(_ cb: @escaping () -> Void) { cb() }
  func register(_ ex: HTTPExchange, streamID: Int?) -> Bool { false }
  func unregister(_ ex: HTTPExchange) {}
  func breakpointPauseChanged(_ paused: Bool) {}
  func bindShaping(host: String, port: Int) {}
  func reservePendingBytes(_ n: Int) -> Bool {
    guard n <= limits.pendingBytesPerContext - pendB else { return false }
    pendB += n
    return true
  }
  func releasePendingBytes(_ n: Int) {
    pendB -= n
    assert(pendB >= 0)
  }
}
final class GlueHandler: InHandler, RemHandler {
  typealias InboundIn = Buf
  typealias OutboundOut = Buf
  private var partner: GlueHandler?, ctx: Ctx?
  var onRead: ((Int) -> Void)?, onObservedRead: ((Buf) -> Void)?, onClose: (() -> Void)?
  static func makePair() -> (GlueHandler, GlueHandler) {
    let a = GlueHandler(), b = GlueHandler()
    (a.partner, b.partner) = (b, a)
    return (a, b)
  }
  static func joinTunnel(client: Channel, upstream: Channel, recorder: TunnelRecorder?, install: (GlueHandler) throws -> Void) throws {
    let (cg, ug) = makePair()
    if let r = recorder { (cg.onRead, ug.onRead, cg.onClose, ug.onClose) = ({ r.add($0, sent: true) }, { r.add($0, sent: false) }, { r.finish(nil) }, { r.finish(nil) }) }
    try upstream.sync.addHandler(ug)
    try install(cg)
    client.setAutoRead(upstream.isWritable)
    upstream.setAutoRead(client.isWritable)
  }
  func handlerAdded(context: Ctx) { ctx = context }
  func handlerRemoved(context: Ctx) { (ctx, partner) = (nil, nil) }
  func channelRead(context: Ctx, data: NIOAny) {
    let b = unwrapInboundIn(data)
    onRead?(b.len)
    onObservedRead?(b)
    partner?.ctx?.writeAndFlush(wrapOutboundOut(b), promise: nil)
  }
  func channelInactive(context: Ctx) {
    onClose?()
    partner?.ctx?.closeNow()
    context.fireChannelInactive()
  }
  func errorCaught(context: Ctx, error: Error) { context.closeNow() }
  func channelWritabilityChanged(context: Ctx) {
    partner?.ctx?.channel.setAutoRead(context.channel.isWritable)
    context.fireChannelWritabilityChanged()
  }
}
final class DeferredInactiveHandler: InHandler, RemHandler {
  typealias InboundIn = Buf
  private var armed = true
  func channelInactive(context: Ctx) { if armed { context.loop.onLoop { context.fireChannelInactive() } } else { context.fireChannelInactive() } }
  static func removeDecoder(_ dec: RemHandler, from p: SyncPipe, on loop: EL) throws {
    let g = DeferredInactiveHandler(), rem = loop.makePromise(of: Void.self)
    try p.addHandler(g, position: .before(dec))
    rem.futureResult.onLoop { _ in g.armed = false }
    p.removeHandler(dec, promise: rem)
  }
}
extension Channel {
  func setAutoRead(_ on: Bool) {
    guard let opts = syncOptions else { return setOption(ChannelOptions.autoRead, value: on).whenFailure { _ in } }
    if let p = try? sync.handler(type: Pacer.self), p.holdsAutoRead(on) { return }
    try? opts.setOption(ChannelOptions.autoRead, value: on)
  }
}
final class H1Upstream: InHandler, RemHandler {
  typealias InboundIn = CliRes
  typealias OutboundOut = CliReq
  let channel: Channel, route: UpRoute
  private weak var pool: UpPool?
  private let idleTO: TimeAmount
  private var ctx: Ctx?, idleT: Scheduled<Void>?, active: Lease?, closeErr: Error?, used = false, closed = false, detached = false
  var available: Bool { !closed && !detached && active == nil && channel.isActive }
  init(_ ch: Channel, _ route: UpRoute, _ idle: TimeAmount, _ pool: UpPool) throws {
    (channel, self.route, self.pool, idleTO) = (ch, route, pool, idle)
    try ch.sync.addHandlers([HTTPWire.requestEncoder(), HTTP1Framer<ReqHead>(), ByteToMessageHandler(HTTPResponseDecoder(leftOverBytesStrategy: .forwardBytes, informationalResponseStrategy: .forward)), self])
    ch.closeFuture.onLoop(self) { s, _ in
      guard !s.detached else { return }
      s.close(error: nil, sock: false)
      s.pool?.sessionClosed(s)
    }
  }
  func handlerAdded(context: Ctx) { ctx = context }
  func handlerRemoved(context: Ctx) { ctx = nil }
  func channelRead(context: Ctx, data: NIOAny) {
    guard !closed, !detached else { return }
    guard let sk = active?.sink else { return close(error: nil) }
    sk.ex?.receiveResponse(unwrapInboundIn(data), attempt: sk.att, batched: true)
  }
  func channelReadComplete(context: Ctx) {
    active?.sink?.ex?.resReadDone()
    context.fireChannelReadComplete()
  }
  func channelWritabilityChanged(context: Ctx) {
    if !closed, !detached, let sk = active?.sink { sk.ex?.upWritable(context.channel.isWritable, attempt: sk.att) }
    context.fireChannelWritabilityChanged()
  }
  func errorCaught(context: Ctx, error: Error) {
    closeErr = closeErr ?? error
    context.closeNow()
  }
  func channelInactive(context: Ctx) {
    close(error: nil, sock: false)
    context.fireChannelInactive()
  }
  func lease(_ sink: UpstreamSink) -> UpLease {
    precondition(available)
    idleT.stop()
    let l = Lease(self, sink, used)
    (used, active) = (true, l)
    return l
  }
  func close(error: Error?, sock: Bool = true) {
    guard !detached else { return }
    closeErr = closeErr ?? error
    if !closed {
      closed = true
      idleT.stop()
      let l = active.pop(), sk = l?.sink
      l?.invalidate()
      sk?.ex?.upstreamClosed(error: error ?? closeErr, attempt: sk!.att)
    }
    if sock { channel.closeNow() }
  }
  private func release(_ l: Lease, _ reusable: Bool) {
    guard active === l else { return }
    active = nil
    l.invalidate()
    guard reusable, !closed, channel.isActive else { return close(error: nil) }
    ctx?.channel.setAutoRead(true)
    idleT = channel.loop.after(idleTO, self) { $0.close(error: nil) }
    pool?.pump()
  }
  private func detach(_ l: Lease) -> Channel? {
    guard active === l, !closed, !detached else { return nil }
    (detached, active) = (true, nil)
    l.invalidate()
    idleT.stop()
    pool?.sessionClosed(self)
    return channel
  }
  private final class Lease: UpLease {
    let channel: Channel, version: WireVer = .http1_1, wasReused: Bool
    fileprivate var sink: UpstreamSink?
    private weak var s: H1Upstream?
    init(_ s: H1Upstream, _ sink: UpstreamSink, _ reused: Bool) { (self.s, channel, self.sink, wasReused) = (s, s.channel, sink, reused) }
    var isWritable: Bool { s?.channel.isWritable == true }
    func write(_ p: CliReq) -> Future<Void> { s?.ctx.map { $0.write(s!.wrapOutboundOut(p)) } ?? channel.loop.fail(ChannelError.ioOnClosedChannel) }
    func flush() { s?.ctx?.flush() }
    func setReading(_ on: Bool) { s?.ctx?.channel.setAutoRead(on) }
    func release(reusable: Bool) { s?.release(self, reusable) }
    func cancel(error: Error?) { s?.close(error: error) }
    func detachForUpgrade() -> Channel? { s?.detach(self) }
    fileprivate func invalidate() { (s, sink) = (nil, nil) }
  }
}
struct ProxyDrainDeadline: Sendable {
  let schedule: @Sendable (EL, @escaping @Sendable () -> Void) -> @Sendable () -> Void
  static let standard = Self { loop, expire in
    let t = loop.scheduleTask(in: .seconds(30), expire)
    return { t.cancel() }
  }
}
final class RunConnections: Sendable {
  private typealias Entry = (ch: Channel, ctx: NIOLoopBound<ClientConn>?)
  private struct State: Sendable {
    var acc = true, draining = false, dlReady = false, done = false
    var es: [ObjID: Entry] = [:], cancelDL: (@Sendable () -> Void)?
  }
  private let state = PLock(initialState: State()), loop: EL, deadline: ProxyDrainDeadline, done: Promise<Void>
  init(loop: EL, deadline: ProxyDrainDeadline = .standard) { (self.loop, self.deadline, done) = (loop, deadline, loop.makePromise()) }
  var permitsExchange: Bool { state.withLock { $0.acc } }
  func stopAdmission() { state.withLock { $0.acc = false } }
  func accept(_ ch: Channel) -> Bool {
    guard state.withLock({ s -> Bool in
      guard s.acc else { return false }
      s.es[oid(ch)] = (ch, nil)
      return true
    }) else { return false }
    ch.closeFuture.whenComplete { [self] _ in if state.withLock({ $0.es[oid(ch)]?.ctx == nil }) { remove(ch) } }
    return true
  }
  func attach(_ ctx: ClientConn) {
    let ch = ctx.channel, own = Bound(ctx, eventLoop: ch.loop)
    let ok = state.withLock { s -> Bool in
      guard s.es[oid(ch)] != nil else { return false }
      s.es[oid(ch)]?.ctx = own
      return true
    }
    ctx.cleanupFuture.whenComplete { [self] _ in remove(ch) }
    if !ok { ctx.forceClose() }
  }
  func drain() -> Future<Void> {
    guard state.withLock({ s -> Bool in
      guard !s.draining else { return false }
      (s.acc, s.draining) = (false, true)
      return true
    }) else { return done.futureResult }
    @Sendable func sig(_ force: Bool, _ es: [Entry]) { es.forEach { e in e.ch.loop.execute { if let c = e.ctx { force ? c.value.forceClose() : c.value.beginDrain() } else { e.ch.closeNow() } } } }
    let cancel = deadline.schedule(loop) { [self] in sig(true, state.withLock { Array($0.es.values) }) }
    let es = state.withLock { s -> [Entry] in
      (s.cancelDL, s.dlReady) = (cancel, true)
      return Array(s.es.values)
    }
    sig(false, es)
    finishIfEmpty()
    return done.futureResult
  }
  private func remove(_ ch: Channel) {
    _ = state.withLock { $0.es.pop(oid(ch)) }
    finishIfEmpty()
  }
  private func finishIfEmpty() {
    let (ok, cancel) = state.withLock { s -> (Bool, (@Sendable () -> Void)?) in
      guard s.draining, s.dlReady, s.es.isEmpty, !s.done else { return (false, nil) }
      s.done = true
      return (true, s.cancelDL.pop())
    }
    cancel?()
    if ok { done.succeed(()) }
  }
}
final class ClientConn: OutboundConn {
  let channel: Channel, clientLookup: Future<ClientApp?>
  private var lookupDone = false, lookupWs: [(ClientApp) -> Void] = [], fwdWs: [() -> Void] = [], grace: Scheduled<Void>?
  private var exs: [ObjID: HTTPExchange] = [:], det: [ObjID: Channel] = [:]
  private var localOps = 0, lastSID = 0, txWork = 0, closed = false, draining = false, sockClosed = false, poolClosed = false, cleanupDone = false
  private let cleanup: Promise<Void>
  private lazy var pacer: Pacer? = env.traffic == nil ? nil : try? channel.sync.handler(type: Pacer.self)
  override var clientIP: String? { ConnInfo.peerIP(of: channel) }
  var cleanupFuture: Future<Void> { cleanup.futureResult }
  var permitsExchange: Bool { !closed && !draining && env.runConnections?.permitsExchange != false }
  init(channel: Channel, environment: ProxyEnv, clientLookup: Future<ClientApp?>, limits: TxLimits = .init(), factory: UpstreamFactory? = nil) {
    (cleanup, self.channel, self.clientLookup) = (channel.loop.makePromise(), channel, clientLookup)
    super.init(eventLoop: channel.loop, environment: environment, limits: limits, factory: factory)
    forwardingAllowed = false
    grace = channel.loop.after(ProxyHandler.clientLookupGrace, self) { $0.allowFwd() }
    clientLookup.onLoop { [self] r in
      lookupDone = true
      if case .success(let app) = r { knownClient = app }
      if let app = knownClient { lookupWs.popAll().forEach { $0(app) } } else { lookupWs.removeAll() }
      allowFwd()
    }
    channel.closeFuture.onLoop { [self] _ in
      close(error: nil)
      sockClosed = true
      upstreamPool.shutdown(error: nil).onLoop { [self] _ in
        poolClosed = true
        finishCleanup()
      }
      finishCleanup()
    }
    environment.runConnections?.attach(self)
  }
  override func onClient(_ cb: @escaping (ClientApp) -> Void) { if let knownClient { cb(knownClient) } else if !lookupDone, !closed { lookupWs.append(cb) } }
  override func whenForwardingAllowed(_ cb: @escaping () -> Void) { if forwardingAllowed { cb() } else if !closed { fwdWs.append(cb) } }
  private func allowFwd() {
    guard !closed, !forwardingAllowed else { return }
    forwardingAllowed = true
    grace.stop()
    fwdWs.popAll().forEach { $0() }
  }
  override func register(_ ex: HTTPExchange, streamID: Int? = nil) -> Bool {
    guard permitsExchange else { return false }
    if let streamID { lastSID = max(lastSID, streamID) }
    exs[oid(ex)] = ex
    return true
  }
  override func unregister(_ ex: HTTPExchange) {
    exs.pop(oid(ex))
    closeIfDrained()
  }
  func admitLocal() -> Bool {
    guard permitsExchange else { return false }
    localOps += 1
    return true
  }
  func finishLocal() {
    localOps -= 1
    closeIfDrained()
  }
  func beginDrain() {
    guard !draining, !closed else { return }
    draining = true
    if (try? channel.sync.handler(type: H2Mux.self)) != nil { channel.writeAndFlush(HTTP2Frame(streamID: .rootStream, payload: .goAway(lastStreamID: HTTP2StreamID(lastSID), errorCode: .noError, opaqueData: nil)), promise: nil) }
    closeIfDrained()
  }
  private var isDrained: Bool { exs.isEmpty && localOps == 0 && det.isEmpty && txWork == 0 }
  private func closeIfDrained() { if draining, isDrained { channel.loop.onLoop { if self.isDrained { self.channel.closeNow() } } } }
  func retainTransport(_ t: Channel) {
    let k = oid(t)
    guard det[k] == nil else { return }
    det[k] = t
    t.closeFuture.onLoop { [self] _ in
      det.pop(k)
      finishCleanup()
    }
    if closed { t.closeNow() }
  }
  func retainTransportWork(_ fut: Future<Channel>) -> Future<Channel> {
    txWork += 1
    fut.onLoop { [self] r in
      if case .success(let t) = r { retainTransport(t) }
      txWork -= 1
      finishCleanup()
    }
    return fut
  }
  private func finishCleanup() {
    closeIfDrained()
    guard sockClosed, poolClosed, txWork == 0, det.isEmpty, !cleanupDone else { return }
    cleanupDone = true
    cleanup.succeed(())
  }
  func forceClose() {
    close(error: TxError.cancelled)
    channel.closeNow()
  }
  override func bindShaping(host: String, port: Int) {
    channel.loop.preconditionInEventLoop()
    pacer?.bind(host: host, port: port)
  }
  func close(error: Error?) {
    guard !closed else { return }
    closed = true
    grace.stop()
    fwdWs.removeAll()
    Array(exs.values).forEach { $0.cancel(reason: L10n.string("proxyFailure.clientDisconnected")) }
    upstreamPool.shutdown(error: error)
    Array(det.values).forEach { $0.closeNow() }
  }
}
enum HTTPProto: Sendable { case http1, http2 }
struct H2Headers: Sendable {
  enum Kind: Sendable { case informational, initial, trailers }
  let regularHeaders: Hdrs, authority: String?
  var scheme: String? = nil, path: String? = nil, method: String? = nil
  let endStream: Bool, streamID: HTTP2StreamID, kind: Kind
}
enum HTTP2Pipeline {
  static func installNegotiation(on ch: Channel, configure: @escaping @Sendable (HTTPProto, Channel) -> Future<Void>) -> Future<Future<HTTPProto>> {
    ch.loop.done {
      let comp = NegotiationCompletion(ch.loop), alpn = ApplicationProtocolNegotiationHandler { res, c in
        let sel: HTTPProto
        switch res {
        case .negotiated("h2"): sel = .http2
        case .negotiated("http/1.1"), .fallback: sel = .http1
        case .negotiated(let tok):
          let err = H2Error.unsupportedALPN(tok)
          comp.settle(.failure(err), c)
          return c.loop.fail(err)
        }
        let fut = configure(sel, c).hop(to: c.loop)
        fut.onLoop { comp.settle($0.map { sel }, c) }
        return fut
      }
      do { try ch.sync.addHandlers([comp, alpn]) } catch {
        comp.settle(.failure(error), ch)
        throw error
      }
      return comp.p.futureResult
    }
  }
  static func installServer(on ch: Channel, connection: ClientConn, authority: ReqTarget) -> Future<Void> {
    let own = Bound(connection, eventLoop: ch.loop)
    return installServer(on: ch, limits: connection.limits) { child in
      child.loop.done {
        let m = H2StreamMeta(role: .request, limits: own.value.limits)
        try child.sync.addHandlers([m, HTTP2FramePayloadToHTTP1ServerCodec(), H2Downstream(child, own.value, authority, m)])
      }
    }
  }
  static func installServer(on ch: Channel, limits: TxLimits, streamInit: @escaping @Sendable (Channel) -> Future<Void>) -> Future<Void> {
    ch.loop.done { _ = try installCore(ch, .server, limits, streamInit) }
  }
  static func installClient(on ch: Channel, route: UpRoute, limits: TxLimits) throws -> HTTP2Session {
    let (mux, obs) = try installCore(ch, .client, limits) { $0.close() }, s = HTTP2Session(ch, route, limits, mux)
    obs.sess = s
    return s
  }
  private static func installCore(_ ch: Channel, _ mode: NIOHTTP2Handler.ParserMode, _ lim: TxLimits, _ inbound: @escaping @Sendable (Channel) -> Future<Void>) throws -> (H2Mux, H2Observer) {
    let srv = mode == .server, obs = H2Observer()
    let list: HTTP2Settings = [
      .init(parameter: .maxConcurrentStreams, value: srv ? lim.downstreamStreams : 0),
      .init(parameter: .initialWindowSize, value: lim.receiveWindow),
      .init(parameter: .maxHeaderListSize, value: lim.headerBytes),
    ] + (srv ? [] : [.init(parameter: .enablePush, value: 0)])
    let mux = H2Mux(mode: mode, channel: ch, targetWindowSize: lim.receiveWindow, outboundBufferSizeHighWatermark: lim.highWatermark, outboundBufferSizeLowWatermark: lim.lowWatermark, inboundStreamInitializer: inbound)
    try ch.sync.addHandlers([NIOHTTP2Handler(mode: mode, initialSettings: list), obs, mux])
    return (mux, obs)
  }
}
private final class NegotiationCompletion: InHandler, RemHandler {
  typealias InboundIn = Buf
  let p: Promise<HTTPProto>
  private var settled = false
  init(_ loop: EL) { p = loop.makePromise() }
  func settle(_ res: Result<HTTPProto, Error>, _ ch: Channel) {
    guard !settled else { return }
    settled = true
    p.completeWith(res)
    if case .success = res { ch.sync.rm(self) } else { ch.closeNow() }
  }
  func errorCaught(context: Ctx, error: Error) {
    settle(.failure(error), context.channel)
    context.fireErrorCaught(error)
  }
  func channelInactive(context: Ctx) {
    settle(.failure(TxError.closed), context.channel)
    context.fireChannelInactive()
  }
}
final class H2Observer: InHandler {
  typealias InboundIn = HTTP2Frame
  var sess: HTTP2Session?
  func channelRead(context: Ctx, data: NIOAny) {
    switch unwrapInboundIn(data).payload {
    case .settings(.settings(let s)): sess?.receivedPeerSettings(s)
    case .goAway(let id, let c, _): sess?.receivedGoAway(id, c)
    default: break
    }
    context.fireChannelRead(data)
  }
  func errorCaught(context: Ctx, error: Error) {
    let conn = !(error is NIOHTTP2Errors.StreamError)
    if conn { sess?.close(error: error) }
    context.fireErrorCaught(error)
    if conn { context.closeNow() }
  }
  func channelInactive(context: Ctx) {
    sess?.close(error: nil)
    context.fireChannelInactive()
  }
}
final class H2StreamMeta: InHandler, ChannelOutboundHandler {
  typealias InboundIn = HTTP2Frame.FramePayload
  typealias OutboundIn = HTTP2Frame.FramePayload
  enum Role { case request, response }
  private let role: Role, lim: TxLimits
  private(set) var initialHeaders: H2Headers?, currentHeaders: H2Headers?, trailingHeaders: H2Headers?
  private var rxFin = false
  init(role: Role, limits: TxLimits) { (self.role, lim) = (role, limits) }
  func channelRead(context: Ctx, data: NIOAny) {
    do {
      if case .headers(let hs) = unwrapInboundIn(data) {
        try checkBudget(hs.headers)
        var reg = Hdrs(), ps: [String: String] = [:]
        for h in hs.headers { if h.name.hasPrefix(":") { ps[h.name] = h.value } else { reg.add(h.name, h.value) } }
        var auth = ps[":authority"]
        if role == .request, !rxFin {
          auth = auth ?? reg.first(name: "host")
          let dp = ps[":scheme"] == "http" ? 80 : 443
          guard let auth, let ep = Self.parseEP(auth, dp), reg["host"].allSatisfy({ Self.parseEP($0, dp).map { $0 == ep } ?? false }) else { throw H2Error.invalidAuthority }
        }
        guard let sid = try context.channel.syncOptions?.getOption(HTTP2StreamChannelOptions.streamID) else { throw ChannelError.operationUnsupported }
        let kind: H2Headers.Kind = rxFin ? .trailers : (role == .response && ps[":status"]?.hasPrefix("1") == true ? .informational : .initial)
        let snap = H2Headers(regularHeaders: reg, authority: auth, scheme: ps[":scheme"], path: ps[":path"], method: ps[":method"], endStream: hs.endStream, streamID: sid, kind: kind)
        if kind == .initial { (initialHeaders, rxFin) = (snap, true) }
        else if kind == .trailers { trailingHeaders = snap }
        currentHeaders = snap
        context.fireUserInboundEventTriggered(snap)
      }
      context.fireChannelRead(data)
    } catch {
      context.fireErrorCaught(error)
      context.closeNow()
    }
  }
  func write(context: Ctx, data: NIOAny, promise: Promise<Void>?) {
    do {
      if case .headers(let hs) = unwrapOutboundIn(data) { try checkBudget(hs.headers) }
      context.write(data, promise: promise)
    } catch {
      promise?.fail(error)
      context.fireErrorCaught(error)
      context.closeNow()
    }
  }
  private func checkBudget(_ hs: HPACKHeaders) throws {
    var bytes = 0, n = 0
    for h in hs {
      (n, bytes) = (n + 1, bytes + h.name.utf8.count + h.value.utf8.count + 32)
      guard n <= lim.headerFields, bytes <= lim.headerBytes else { throw H2Error.headerLimitExceeded }
    }
  }
  static func sameEndpoint(_ l: String, _ r: String, defaultPort: Int) -> Bool { parseEP(l, defaultPort).flatMap { a in parseEP(r, defaultPort).map { a == $0 } } ?? false }
  private static func parseEP(_ s: String, _ dp: Int) -> ([UInt8]?, String, Int)? {
    guard !s.isEmpty, s.utf8.allSatisfy({ $0 > 32 && $0 < 127 }), !s.contains(where: { "/@?#\\".contains($0) }), let (h, p) = ReqTarget.parseAuthority(s[...], defaultPort: dp) else { return nil }
    if s.first == "[" { return h.contains(":") ? IPBytes.parseMapped(h).map { ($0, "", p) } : nil }
    return h.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_" }) ? (nil, h.lwr, p) : nil
  }
}
final class H2Downstream: InHandler, DownstreamWriter {
  typealias InboundIn = SrvReq
  let ch: Channel, version: WireVer = .http2
  var eventLoop: EL { ch.loop }
  var isWritable: Bool { ch.isWritable }
  var isActive: Bool { ch.isActive }
  private let conn: ClientConn, auth: ReqTarget, meta: H2StreamMeta
  private var ex: HTTPExchange?, done = false, lastWr: Future<Void>?, reading = true
  init(_ ch: Channel, _ conn: ClientConn, _ auth: ReqTarget, _ meta: H2StreamMeta) { (self.ch, self.conn, self.auth, self.meta) = (ch, conn, auth, meta) }
  func channelRead(context: Ctx, data: NIOAny) {
    guard !done else { return }
    let part = unwrapInboundIn(data)
    guard case .head(var head) = part else { return ex?.receiveRequest(part, batched: true) ?? () }
    guard conn.permitsExchange, ex == nil, let h = meta.initialHeaders else { return abort(TxError.closed) }
    guard h.scheme == "https", h.method != "CONNECT", let path = h.path, !path.contains("#"), path.utf8.allSatisfy({ $0 > 32 && $0 != 127 }), path.hasPrefix("/") || (path == "*" && h.method == "OPTIONS") else { return reject(.badRequest, head, h) }
    guard let ra = h.authority, H2StreamMeta.sameEndpoint(ra, auth.authority, defaultPort: 443) else { return reject(.misdirectedRequest, head, h) }
    (head.version, head.headers) = (.http2, h.regularHeaders)
    var t = auth
    t.originForm = head.uri
    ex = HTTPExchange(head, t, "https", self, conn, .init(downstreamRequest: .http2, downstreamStreamID: Int(h.streamID)), end: h.endStream, batch: true)
    ex?.execute()
  }
  func channelReadComplete(context: Ctx) {
    ex?.reqReadDone()
    context.fireChannelReadComplete()
  }
  private func reject(_ st: Status, _ head: ReqHead, _ h: H2Headers) {
    let hs = Hdrs([("content-length", "0")]), tx = HTTPTransportMetadata(downstreamRequest: .http2, downstreamStreamID: Int(h.streamID))
    let rec = conn.env.recording.activeStore.map {
      FlowRecorder(store: $0, scheme: "https", method: head.method.rawValue, host: auth.host, port: auth.port,
        path: h.path ?? head.uri, requestHeaders: h.regularHeaders, client: conn.knownClient, eventLoop: ch.loop, transport: tx)
    }
    if let rec {
      conn.onClient(rec.setClient)
      rec.fail(H2Error.invalidAuthority.localizedMessage)
      rec.genResponse(st, hs, nil)
    }
    for p in [SrvRes.head(.init(version: .http2, status: st, headers: hs)), .end(nil)] { write(p).onLoop { rec?.onDownWrite(p, nil, (try? $0.get()) != nil) } }
    flush()
    finish(keepAlive: true, after: nil, discardUpload: false)
  }
  func write(_ part: SrvRes) -> Future<Void> {
    let r = ch.write(part)
    lastWr = r
    return r
  }
  func flush() { ch.flush() }
  func setReading(_ on: Bool) {
    guard reading != on else { return }
    reading = on
    ch.applyRead(on)
  }
  private func claimClose() -> (ok: Bool, ex: HTTPExchange?) {
    guard !done else { return (false, nil) }
    done = true
    return (true, ex.pop())
  }
  func finish(keepAlive: Bool, after: Future<Void>?, discardUpload: Bool) {
    guard claimClose().ok else { return }
    if let lastWr { lastWr.whenComplete { [ch] _ in ch.closeNow() } } else { ch.closeNow() }
  }
  func abort(_ error: Error) {
    let (ok, e) = claimClose()
    guard ok else { return }
    e?.cancel(reason: Dialer.describe(error))
    ch.closeNow()
  }
  func closeConnection(_ mode: ProxyWomanCore.CloseMode) {
    guard claimClose().ok else { return }
    guard let c = try? ch.sync.context(handlerType: HTTP2FramePayloadToHTTP1ServerCodec.self) else { return ch.closeNow() }
    c.writeAndFlush(NIOAny(HTTP2Frame.FramePayload.rstStream(mode == .reset ? .internalError : .noError))).whenComplete { [ch] _ in ch.closeNow() }
  }
  func channelWritabilityChanged(context: Ctx) {
    ex?.downWritable(ch.isWritable)
    context.fireChannelWritabilityChanged()
  }
  func errorCaught(context: Ctx, error: Error) { abort(error) }
  func channelInactive(context: Ctx) {
    context.loop.onLoop { self.abort(TxError.closed) }
    context.fireChannelInactive()
  }
}
final class HTTP2Session {
  let ch: Channel, route: UpRoute
  private let lim: TxLimits, mux: H2Mux
  var stateChanged: (() -> Void)?
  private var peerMax = Int.max, resv = 0, creations = 0, leases: [ObjID: Lease] = [:], used = false, closed = false
  private(set) var isDraining = false, goAwayLast: HTTP2StreamID?
  private var idleT: Scheduled<Void>?, drainT: Scheduled<Void>?
  var availableStreams: Int { closed || isDraining ? 0 : max(0, min(lim.upstreamStreams, peerMax) - resv) }
  init(_ ch: Channel, _ route: UpRoute, _ lim: TxLimits, _ mux: H2Mux) { (self.ch, self.route, self.lim, self.mux) = (ch, route, lim, mux) }
  func openStream(_ sink: UpstreamSink) -> Future<UpLease> {
    guard !closed, ch.isActive else { return ch.loop.fail(TxError.closed) }
    guard !isDraining, availableStreams > 0 else { return ch.loop.fail(isDraining ? H2Error.draining : TxError.capacityExceeded) }
    (resv, creations) = (resv + 1, creations + 1)
    if creations == lim.upstreamStreamCreationsPerSession { beginDraining() }
    idleT.stop()
    let p = ch.loop.makePromise(of: UpLease.self), own = Bound(self, eventLoop: ch.loop), sinkBox = Bound(sink, eventLoop: ch.loop), ins = PLock(initialState: false), reused = used
    used = true
    mux.createStreamChannel { child in
      child.loop.done {
        let s = own.value
        guard !s.closed else { throw TxError.closed }
        let m = H2StreamMeta(role: .response, limits: s.lim), l = Lease(s, child, sinkBox.value, reused, m)
        try child.sync.addHandlers([m, HTTP2FramePayloadToHTTP1ClientCodec(httpProtocol: s.route.scheme == "https" ? .https : .http), l])
        s.leases[oid(child)] = l
        ins.withLock { $0 = true }
      }
    }.onLoop { [self] res in
      func rollback() {
        guard !ins.withLock({ $0 }) else { return }
        resv -= 1
        afterRelease()
      }
      guard case .success(let child) = res else {
        rollback()
        return res.err.map(p.fail) ?? ()
      }
      if let l = leases[oid(child)], !closed, goAwayLast == nil { return p.assumeIsolated().succeed(l) }
      if let l = leases[oid(child)] { release(l, H2Error.draining) } else { rollback() }
      child.closeNow()
      p.fail(closed ? TxError.closed : H2Error.draining)
    }
    return p.futureResult
  }
  func receivedPeerSettings(_ ss: HTTP2Settings) {
    for s in ss where s.parameter == .maxConcurrentStreams { peerMax = s.value }
    stateChanged?()
  }
  func receivedGoAway(_ id: HTTP2StreamID, _ code: HTTP2ErrorCode) {
    guard !closed else { return }
    let last = min(goAwayLast ?? id, id)
    goAwayLast = last
    beginDraining()
    for l in Array(leases.values) {
      if let sid = l.streamID { if sid > last { release(l, NIOHTTP2Errors.streamClosed(streamID: sid, errorCode: code)) } } else { release(l, H2Error.draining) }
    }
    if !closed { afterRelease() }
  }
  private func beginDraining() {
    guard !isDraining else { return }
    isDraining = true
    idleT.stop()
    drainT = ch.loop.after(lim.drainTimeout, self) { $0.close(error: H2Error.draining) }
    stateChanged?()
  }
  func close(error: Error?) {
    guard !closed else { return }
    closed = true
    idleT.stop()
    drainT.stop()
    Array(leases.values).forEach { release($0, error ?? TxError.closed) }
    ch.closeNow()
    stateChanged?()
  }
  private func release(_ l: Lease, _ error: Error?) {
    guard leases.pop(oid(l.channel)) != nil else { return }
    l.finish(error)
    l.channel.closeNow()
    resv -= 1
    afterRelease()
  }
  private func afterRelease() {
    stateChanged?()
    guard !closed, resv == 0 else { return }
    if isDraining { return close(error: nil) }
    idleT.stop()
    idleT = ch.loop.after(lim.idleTimeout, self) { $0.close(error: nil) }
  }
  private final class Lease: InHandler, UpLease {
    typealias InboundIn = CliRes
    let channel: Channel, version: WireVer = .http2, wasReused: Bool, meta: H2StreamMeta
    private weak var s: HTTP2Session?
    private var sink: UpstreamSink?, resEnded = false, ended = false, reading = true
    init(_ s: HTTP2Session, _ ch: Channel, _ sink: UpstreamSink, _ reused: Bool, _ meta: H2StreamMeta) { (self.s, channel, self.sink, wasReused, self.meta) = (s, ch, sink, reused, meta) }
    var responseHeaders: H2Headers? { meta.currentHeaders }
    var streamID: HTTP2StreamID? { try? channel.syncOptions?.getOption(HTTP2StreamChannelOptions.streamID) }
    var isWritable: Bool { !ended && channel.isWritable }
    func write(_ p: CliReq) -> Future<Void> { ended ? channel.loop.fail(TxError.closed) : channel.write(p) }
    func flush() { if !ended { channel.flush() } }
    func setReading(_ on: Bool) {
      guard !ended, reading != on else { return }
      reading = on
      channel.applyRead(on)
    }
    func release(reusable: Bool) { s?.release(self, nil) }
    func cancel(error: Error?) { s?.release(self, error ?? TxError.cancelled) }
    func channelRead(context: Ctx, data: NIOAny) {
      guard !ended else { return }
      var part = unwrapInboundIn(data)
      if case .head(var h) = part {
        (h.version, h.headers) = (.http2, meta.currentHeaders?.regularHeaders ?? h.headers)
        part = .head(h)
      }
      if case .end = part { resEnded = true }
      if let sk = sink { sk.ex?.receiveResponse(part, attempt: sk.att, batched: true) }
    }
    func channelReadComplete(context: Ctx) {
      sink?.ex?.resReadDone()
      context.fireChannelReadComplete()
    }
    func channelWritabilityChanged(context: Ctx) {
      if let sk = sink { sk.ex?.upWritable(isWritable, attempt: sk.att) }
      context.fireChannelWritabilityChanged()
    }
    func errorCaught(context: Ctx, error: Error) { s?.release(self, error) }
    func channelInactive(context: Ctx) {
      s?.release(self, resEnded ? nil : TxError.closed)
      context.fireChannelInactive()
    }
    fileprivate func finish(_ err: Error?) {
      guard !ended else { return }
      (ended, s) = (true, nil)
      if let err, !resEnded, let sk = sink.pop() { sk.ex?.upstreamClosed(error: err, attempt: sk.att) } else { sink = nil }
    }
  }
}
func isCleanUpstreamStreamClose(_ e: Error) -> Bool { (e as? NIOHTTP2Errors.StreamClosed)?.errorCode == .noError }
enum NetworkConditionError: Error { case offline }
final class UpstreamSocketCloser: ChannelOutboundHandler {
  typealias OutboundIn = NIOAny
  private var ctx: Ctx?
  func handlerAdded(context: Ctx) { ctx = context }
  func handlerRemoved(context: Ctx) { ctx = nil }
  func closeSocket() { ctx?.closeNow() }
}
final class Pacer: ChannelDuplexHandler, RemHandler {
  typealias InboundIn = Buf
  typealias InboundOut = Buf
  typealias OutboundIn = NIOAny
  enum Direction { case upload, download }
  private enum Mode { case pass, shape, off }
  private enum Item { case data(Buf, due: Duration), readDone, inactive, eof, event(Any), err(Error) }
  static let sliceBytes = 16_384, maxQueuedBytes = 262_144, pausedRecheck: TimeAmount = .milliseconds(10)
  private let dir: Direction, traffic: TrafficPolicyProvider, clock: () -> Duration, random: @Sendable () -> Double
  private var ctx: Ctx?, target: (host: String, port: Int)?, seenRev: UInt64 = 0, shaper: TrafficShaper?, q = CircularBuffer<Item>(), timer: Scheduled<Void>?, timerDL: NIODeadline?
  private(set) var queuedBytes = 0, autoReadHeld = false
  private var halfClose = false, ragged = false, readReq = false, readOwed = false, deliv = false, pumping = false
  private var mode = Mode.pass { didSet {
    if mode != oldValue, dir == .download, let ctx, (mode == .shape) != halfClose, (try? ctx.channel.syncOptions?.setOption(ChannelOptions.allowRemoteHalfClosure, value: mode == .shape)) != nil { halfClose = mode == .shape }
  } }
  init(direction: Direction, traffic: TrafficPolicyProvider, clock: @escaping () -> Duration = { .nanoseconds(Int64(NIODeadline.now().uptimeNanoseconds)) }, random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) }) {
    (dir, self.traffic, self.clock, self.random) = (direction, traffic, clock, random)
  }
  func bind(host: String, port: Int) {
    (target, seenRev) = ((host, port), traffic.revision)
    resolve(false)
  }
  func holdsAutoRead(_ on: Bool) -> Bool {
    guard on, queuedBytes >= Self.maxQueuedBytes, let ctx else {
      autoReadHeld = false
      return false
    }
    autoReadHeld = true
    pump(ctx)
    return true
  }
  func handlerAdded(context: Ctx) { ctx = context }
  func handlerRemoved(context: Ctx) {
    cancelTimer()
    let pend = q
    (q, queuedBytes) = (.init(), 0)
    pend.forEach { release($0, context) }
    if deliv { completeCycle(context) }
    resumeRead(context, checkActive: true)
    ctx = nil
  }
  func read(context: Ctx) {
    guard refresh(context) else { return }
    if mode == .pass && q.isEmpty { return context.read() }
    (readReq, readOwed) = (true, true)
    pump(context)
  }
  func channelRead(context: Ctx, data: NIOAny) {
    guard refresh(context) else { return }
    if mode == .pass && q.isEmpty { return context.fireChannelRead(data) }
    var b = unwrapInboundIn(data)
    let now = clock()
    repeat {
      let n = min(b.len, Self.sliceBytes), s = b.readSlice(length: n)!, draw = mode == .shape && (shaper?.config.lossPercent ?? 0) > 0 ? random() : 1
      q.append(.data(s, due: mode == .shape ? now + (shaper?.delay(forChunkOf: n, at: now, lossDraw: draw) ?? .zero) : now))
      queuedBytes += n
    } while b.len > 0
    pump(context)
  }
  func channelReadComplete(context: Ctx) { pass(.readDone, context) { context.fireChannelReadComplete() } }
  func channelInactive(context: Ctx) { pass(.inactive, context) { context.fireChannelInactive() } }
  func userInboundEventTriggered(context: Ctx, event: Any) {
    if halfClose, (event as? ChannelEvent) == .inputClosed {
      q.append(.eof)
      return pump(context)
    }
    pass(.event(event), context) { context.fireUserInboundEventTriggered(event) }
  }
  func errorCaught(context: Ctx, error: Error) {
    if halfClose, case NIOSSLError.uncleanShutdown = error { ragged = true }
    pass(.err(error), context) { context.fireErrorCaught(error) }
  }
  private func pass(_ item: Item, _ c: Ctx, _ direct: () -> Void) {
    if q.isEmpty { return direct() }
    q.append(item)
    pump(c)
  }
  private func refresh(_ c: Ctx) -> Bool {
    if traffic.revision != seenRev {
      seenRev = traffic.revision
      resolve(true)
    }
    guard mode != .off else {
      cancelTimer()
      (q, queuedBytes, readReq, readOwed, deliv, autoReadHeld) = (.init(), 0, false, false, false, false)
      c.closeNow()
      return false
    }
    return true
  }
  private func resolve(_ closeOff: Bool) {
    guard let target, let p = traffic.current().conditions.resolve(host: target.host, port: target.port)?.profile else { return mode = .pass }
    if p.isOffline { return mode = closeOff ? .off : .pass }
    let kbps = dir == .upload ? p.uploadKbps : p.downloadKbps
    let cfg = TrafficShaper.Config(bytesPerSecond: kbps.flatMap { $0 > 0 ? min($0, Int.max / 125) * 125 : nil }, latency: .milliseconds(max(0, p.latencyMs)), lossPercent: max(0, p.lossPercent))
    guard cfg.bytesPerSecond != nil || cfg.latency > .zero || cfg.lossPercent > 0 else { return mode = .pass }
    mode = .shape
    if shaper == nil { shaper = TrafficShaper(cfg) } else { shaper?.reconfigure(cfg) }
  }
  private func resumeRead(_ c: Ctx, checkActive: Bool = false) {
    if readOwed, !checkActive || c.channel.isActive {
      readOwed = false
      c.read()
    }
    if autoReadHeld {
      autoReadHeld = false
      try? c.channel.syncOptions?.setOption(ChannelOptions.autoRead, value: true)
    }
  }
  private func pump(_ c: Ctx) {
    guard !pumping else { return }
    pumping = true
    defer { pumping = false }
    var wake: Duration?
    while let item = q.first {
      if case .data(let b, let due) = item {
        let now = clock()
        if due > now {
          wake = due
          break
        }
        guard readReq || autoReadHeld || ((try? c.channel.syncOptions?.getOption(ChannelOptions.autoRead)) ?? true) else {
          wake = now + .nanoseconds(Self.pausedRecheck.nanoseconds)
          break
        }
        q.removeFirst()
        (queuedBytes, deliv) = (queuedBytes - b.len, true)
        c.fireChannelRead(wrapInboundOut(b))
      } else {
        q.removeFirst()
        release(item, c)
      }
      guard ctx != nil else { return }
    }
    if wake != nil, deliv { completeCycle(c) }
    if let wake {
      let dl = NIODeadline.uptimeNanoseconds(UInt64(max(0, wake.nanoseconds)))
      if timer == nil || timerDL != dl {
        cancelTimer()
        timerDL = dl
        timer = c.loop.at(dl, self) {
          ($0.timer, $0.timerDL) = (nil, nil)
          if let ctx = $0.ctx { $0.pump(ctx) }
        }
      }
    } else { cancelTimer() }
    if queuedBytes < Self.maxQueuedBytes { resumeRead(c) }
  }
  private func completeCycle(_ c: Ctx) {
    (deliv, readReq) = (false, false)
    c.fireChannelReadComplete()
  }
  private func release(_ item: Item, _ c: Ctx) {
    switch item {
    case .data(let b, _):
      deliv = true
      c.fireChannelRead(wrapInboundOut(b))
    case .readDone: if deliv { completeCycle(c) }
    case .event(let e): c.fireUserInboundEventTriggered(e)
    case .err(let e): c.fireErrorCaught(e)
    case .inactive: c.fireChannelInactive()
    case .eof: if ragged, let cl = try? c.channel.sync.handler(type: UpstreamSocketCloser.self) { cl.closeSocket() } else { c.closeNow() }
    }
  }
  private func cancelTimer() {
    timer.stop()
    timerDL = nil
  }
}
enum TunnelError: Error { case unreachable(proxy: String, underlying: any Error), rejected(status: Int), invalidResponse, closed, timedOut }
struct Dialer: Sendable {
  var connectTimeout: TimeAmount, upstreamProxy: UpstreamProxy?, traffic: TrafficPolicyProvider?
  init(configuration: ProxyConfiguration, traffic: TrafficPolicyProvider? = nil) { (connectTimeout, upstreamProxy, self.traffic) = (configuration.connectTimeout, configuration.upstreamProxy, traffic) }
  func isTunneled(_ host: String) -> Bool { upstreamProxy.map { !$0.shouldBypass(host) } ?? false }
  func isOffline(_ host: String, _ port: Int) -> Bool { traffic?.current().conditions.resolve(host: host, port: port)?.profile.isOffline == true }
  func connect(host: String, port: Int, on loop: EL, attempt: UpPool.Pending? = nil) -> Future<Channel> {
    guard let traffic else { return open(host, port, loop, attempt) }
    if isOffline(host, port) { return loop.fail(NetworkConditionError.offline) }
    return open(host, port, loop, attempt).flatMapThrowing { ch in
      do {
        let p = Pacer(direction: .download, traffic: traffic)
        try ch.sync.addHandler(p, position: .first)
        p.bind(host: host, port: port)
        return ch
      } catch {
        ch.closeNow()
        throw error
      }
    }
  }
  private func open(_ host: String, _ port: Int, _ loop: EL, _ att: UpPool.Pending?) -> Future<Channel> {
    guard let proxy = upstreamProxy, !proxy.shouldBypass(host) else { return openTCP(host, port, loop, att) }
    let dl = NIODeadline.now() + connectTimeout, auth = Self.authority(host: proxy.host, port: proxy.port)
    return openTCP(proxy.host, proxy.port, loop, att).flatMapErrorThrowing { throw TunnelError.unreachable(proxy: auth, underlying: $0) }.flatMap { ch in
      let p = ch.loop.makePromise(of: Void.self)
      do { try ch.sync.addHandler(UpstreamProxyHandshake(host, port, dl - .now(), p)) } catch {
        ch.closeNow()
        return ch.loop.fail(error)
      }
      return p.futureResult.map { ch }
    }
  }
  private func openTCP(_ host: String, _ port: Int, _ loop: EL, _ att: UpPool.Pending?) -> Future<Channel> {
    var b = ClientBootstrap(group: loop).connectTimeout(connectTimeout).channelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)
    guard let att else { return b.connect(host: host, port: port) }
    guard !att.cancelled else { return loop.fail(TxError.cancelled) }
    let own = Bound(att, eventLoop: loop)
    b = b.channelInitializer { ch in
      own.value.opened(ch)
      return own.value.cancelled ? ch.loop.fail(TxError.cancelled) : ch.loop.ok
    }
    return b.connect(host: host, port: port).flatMapErrorThrowing { throw own.value.cancelled ? TxError.cancelled : $0 }
  }
  static func authority(host: String, port: Int) -> String { "\(host.bracketedHost):\(port)" }
  private static let ioKeys: [Int32: String] = [
    ECONNREFUSED: "connectionRefused", ECONNRESET: "connectionReset", ETIMEDOUT: "connectTimeout",
    ENETUNREACH: "networkUnreachable", EHOSTUNREACH: "networkUnreachable",
  ]
  static func describe(_ error: Error) -> String {
    switch error {
    case let e as TxError: e.localizedMessage
    case let e as H2Error: e.localizedMessage
    case let e as WireError: e.localizedMessage
    case NetworkConditionError.offline: L10n.string("proxyLocalFailure.conditionOffline")
    case TunnelError.unreachable(let p, let u): L10n.format("proxyFailure.upstreamProxyUnreachable", p, describe(u))
    case TunnelError.rejected(let s): L10n.format("proxyFailure.upstreamProxyRejected", s)
    case TunnelError.invalidResponse: L10n.string("proxyFailure.upstreamProxyInvalidResponse")
    case TunnelError.closed: L10n.string("proxyFailure.upstreamProxyClosed")
    case TunnelError.timedOut: L10n.string("proxyFailure.upstreamProxyTimedOut")
    case ChannelError.connectTimeout: L10n.string("proxyFailure.connectTimeout")
    case NIOSSLError.handshakeFailed: L10n.string("proxyFailure.tlsHandshakeFailed")
    case let e as NIOConnectionError: e.connectionErrors.first.map { describe($0.error) } ?? (e.dnsAError != nil || e.dnsAAAAError != nil ? L10n.string("proxyFailure.dnsFailed") : "\(e)")
    case let e as IOError: ioKeys[e.errnoCode].map { L10n.string("proxyFailure.\($0)") } ?? "\(e)"
    default: "\(error)"
    }
  }
}
final class UpstreamProxyHandshake: InHandler, RemHandler {
  typealias InboundIn = Buf
  typealias InboundOut = Buf
  typealias OutboundOut = Buf
  private static let maxHead = 16_384, term = Data([13, 10, 13, 10])
  private let target: String, timeout: TimeAmount, promise: Promise<Void>
  private var ctx: Ctx?, buf = Buf(), timer: Scheduled<Void>?, started = false, done = false
  init(_ host: String, _ port: Int, _ timeout: TimeAmount, _ promise: Promise<Void>) { (target, self.timeout, self.promise) = (Dialer.authority(host: host, port: port), timeout, promise) }
  func handlerAdded(context: Ctx) {
    ctx = context
    if context.channel.isActive { start(context) }
  }
  func handlerRemoved(context: Ctx) {
    ctx = nil
    if !done { fail(TunnelError.closed, false) }
  }
  func channelActive(context: Ctx) {
    start(context)
    context.fireChannelActive()
  }
  private func start(_ c: Ctx) {
    guard !started else { return }
    started = true
    timer = c.loop.after(timeout) { self.fail(TunnelError.timedOut) }
    c.writeAndFlush(wrapOutboundOut(Buf(string: "CONNECT \(target) HTTP/1.1\r\nHost: \(target)\r\n\r\n")), promise: nil)
  }
  func channelRead(context: Ctx, data: NIOAny) {
    guard !done else { return context.fireChannelRead(data) }
    var inc = unwrapInboundIn(data)
    buf.writeBuffer(&inc)
    guard let end = Data(buf.view).range(of: Self.term)?.upperBound else {
      if buf.len > Self.maxHead { fail(TunnelError.invalidResponse) }
      return
    }
    guard end <= Self.maxHead, let head = buf.getString(at: buf.readerIndex, length: end), let line = head.splitAll("\r\n", max: 1).first else { return fail(TunnelError.invalidResponse) }
    let ps = line.splitAll(" ", max: 2)
    guard ps.count >= 2, ps[0].hasPrefix("HTTP/1."), ps[1].count == 3, let st = Int(ps[1]) else { return fail(TunnelError.invalidResponse) }
    guard (200..<300).contains(st) else { return fail(TunnelError.rejected(status: st)) }
    done = true
    timer.stop()
    buf.moveReaderIndex(forwardBy: end)
    promise.succeed(())
    context.channel.sync.rm(context)
  }
  func removeHandler(context: Ctx, removalToken: Ctx.RemovalToken) {
    if done, buf.len > 0 {
      context.fireChannelRead(wrapInboundOut(buf))
      buf = Buf()
      context.fireChannelReadComplete()
    }
    context.leavePipeline(removalToken: removalToken)
  }
  func channelInactive(context: Ctx) {
    fail(TunnelError.closed)
    context.fireChannelInactive()
  }
  func errorCaught(context: Ctx, error: Error) { if done { context.fireErrorCaught(error) } else { fail(error) } }
  private func fail(_ err: Error, _ close: Bool = true) {
    guard !done else { return }
    done = true
    timer.stop()
    promise.fail(err)
    if close { ctx?.closeNow() }
  }
}
final class UpTicket: Cancelable {
  let futureResult: Future<UpLease>
  fileprivate let p: Promise<UpLease>, route: UpRoute, fresh: Bool, sink: UpstreamSink
  fileprivate var dl: Scheduled<Void>?, settled = false
  private weak var pool: UpPool?
  fileprivate init(_ pool: UpPool, _ route: UpRoute, _ fresh: Bool, _ sink: UpstreamSink, _ loop: EL) {
    (self.pool, self.route, self.fresh, self.sink, p) = (pool, route, fresh, sink, loop.makePromise())
    futureResult = p.futureResult
  }
  func cancel() { pool?.cancel(self, TxError.cancelled) }
  fileprivate func finish(_ r: Result<UpLease, Error>) {
    guard !settled else {
      if case .success(let l) = r { l.release(reusable: false) }
      return
    }
    settled = true
    dl.stop()
    if case .success(let l) = r { p.assumeIsolated().succeed(l) } else if let e = r.err { p.fail(e) }
  }
}
final class UpPool {
  enum Configured { case http1(H1Upstream), http2(HTTP2Session) }
  final class Pending {
    let acq: UpTicket
    var chs: [Channel] = [], ch: Channel?, cfg: Configured?, active = true, settingUp = true, cancelled = false
    var isEmpty: Bool { !active && !settingUp && ch == nil && cfg == nil && chs.isEmpty }
    init(_ acq: UpTicket) { self.acq = acq }
    func opened(_ c: Channel) { if cancelled { c.closeNow() } else { chs.append(c) } }
    func cancelConnect() {
      cancelled = true
      chs.popAll().forEach { $0.closeNow() }
    }
  }
  private let loop: EL, env: ProxyEnv, lim: TxLimits, connector: Dialer, factory: UpstreamFactory?, cleanup: Promise<Void>
  private var waiting: [UpTicket] = [], pending: [ObjID: Pending] = [:], opening: [ObjID: UpTicket] = [:]
  private var sessions: [ObjID: H1Upstream] = [:], http2: [ObjID: HTTP2Session] = [:], knownH1: Set<UpRoute> = []
  private var closed = false, pumping = false, cleanupDone = false
  init(_ loop: EL, _ env: ProxyEnv, _ lim: TxLimits, _ factory: UpstreamFactory? = nil) {
    (cleanup, self.loop, self.env, self.lim, self.factory, connector) = (loop.makePromise(), loop, env, lim, factory, Dialer(configuration: env.configuration, traffic: env.traffic))
  }
  func acquire(route: UpRoute, forceFresh: Bool, sink: UpstreamSink) -> UpTicket {
    let a = UpTicket(self, route, forceFresh, sink, loop), inflight = waiting.count + opening.values.filter { !$0.settled }.count + pending.values.filter { $0.active && !$0.acq.settled }.count
    if closed || inflight >= lim.pendingAcquisitions {
      a.finish(.failure(closed ? TxError.closed : TxError.capacityExceeded))
      return a
    }
    a.dl = loop.after(env.configuration.connectTimeout, self) { [weak a] s in
      if let a { s.cancel(a, a.route.scheme == "https" && s.pending[oid(a)]?.ch != nil ? TLSHandshakeTimeout() : TxError.acquisitionTimedOut) }
    }
    waiting.append(a)
    pump()
    return a
  }
  fileprivate func cancel(_ a: UpTicket, _ err: Error) {
    guard !a.settled else { return }
    waiting.removeAll { $0 === a }
    a.finish(.failure(err))
    let k = oid(a)
    if let p = pending[k] {
      p.cancelConnect()
      p.ch?.closeNow()
      prune(k)
    }
    pump()
  }
  private func prune(_ k: ObjID) { if pending[k]?.isEmpty == true { pending.pop(k) } }
  func pump() {
    checkCleanup()
    guard !closed, !pumping else { return }
    pumping = true
    defer { pumping = false }
    var i = 0
    while i < waiting.count {
      let a = waiting[i]
      if connector.isOffline(a.route.host, a.route.port) {
        waiting.remove(at: i)
        a.finish(.failure(NetworkConditionError.offline))
      } else if !a.fresh, let h2 = http2.values.first(where: { $0.route == a.route && $0.availableStreams > 0 }) {
        waiting.remove(at: i)
        open(a, h2)
      } else if !a.fresh, let h1 = sessions.values.first(where: { $0.route == a.route && $0.available }) {
        waiting.remove(at: i)
        a.finish(.success(h1.lease(a.sink)))
      } else {
        let conn = pending.values.filter(\.active), rLim = knownH1.contains(a.route) ? lim.http1SocketsPerRoute : 1, tot = sessions.count + http2.count + conn.count
        let rc = sessions.values.filter { $0.route == a.route }.count + conn.filter { $0.acq.route == a.route }.count + http2.values.filter { $0.route == a.route && !$0.isDraining }.count
        if rc >= rLim { sessions.values.first { $0.route == a.route && $0.available }?.close(error: nil) }
        else if tot >= lim.totalUpstreamSockets { sessions.values.first { $0.available }?.close(error: nil) }
        guard rc < rLim, tot < lim.totalUpstreamSockets else {
          i += 1
          continue
        }
        waiting.remove(at: i)
        let p = Pending(a)
        pending[oid(a)] = p
        (factory?(a.route.host, a.route.port, loop) ?? connector.connect(host: a.route.host, port: a.route.port, on: loop, attempt: p)).onLoop { [self] in connected($0, a) }
      }
    }
  }
  private func open(_ a: UpTicket, _ h2: HTTP2Session) {
    let k = oid(a)
    opening[k] = a
    h2.openStream(a.sink).onLoop { [self] r in
      opening.pop(k)
      a.finish(r)
      pump()
    }
  }
  private func connected(_ res: Result<Channel, Error>, _ a: UpTicket) {
    let k = oid(a), p = pending[k]
    p?.chs.removeAll()
    guard case .success(let up) = res else {
      if let p { (p.settingUp, p.active) = (false, false) }
      prune(k)
      if let e = res.err { a.finish(.failure(e)) }
      return pump()
    }
    p?.ch = up
    up.closeFuture.onLoop { [self] _ in
      let was = p?.active == true
      if let p { (p.ch, p.cfg, p.active) = (nil, nil, false) }
      prune(k)
      if was { a.finish(.failure(TxError.closed)) }
      pump()
    }
    func abort(_ e: Error?) {
      p?.settingUp = false
      prune(k)
      if let e { a.finish(.failure(e)) }
      up.closeNow()
      checkCleanup()
    }
    guard !closed, !a.settled else { return abort(nil) }
    if a.route.rejectsListener, !connector.isTunneled(a.route.host), env.listeners?.isListener(remote: up.remoteAddress, local: up.localAddress) == true {
      return abort(ProxySelfTargetError(authority: Dialer.authority(host: a.route.host, port: a.route.port)))
    }
    if a.route.scheme != "https" { return configure(.http1, up, a).onLoop { [self] in ready($0, a, up) } }
    let own = Bound(self, eventLoop: up.loop), pa = Bound(a, eventLoop: up.loop)
    HTTP2Pipeline.installNegotiation(on: up) { sel, ch in own.value.configure(sel, ch, pa.value) }.onLoop { [self] inst in
      guard case .success(let proto) = inst else { return inst.err.map { ready(.failure($0), a, up) } ?? () }
      proto.onLoop { [self] r in ready(r.map { _ in () }, a, up) }
      do {
        try up.sync.addHandler(try env.tls.upstreamHandler(host: a.route.host, trustRoots: env.configuration.upstreamTrustRoots, tunneled: connector.isTunneled(a.route.host), policy: a.route.policy), position: .first)
        if (try? up.sync.handler(type: Pacer.self)) != nil { try up.sync.addHandler(UpstreamSocketCloser(), position: .first) }
      } catch { ready(.failure(error), a, up) }
    }
  }
  private func configure(_ sel: HTTPProto, _ ch: Channel, _ a: UpTicket) -> Future<Void> {
    guard !closed, !a.settled else { return ch.loop.fail(TxError.cancelled) }
    return ch.loop.done {
      let p = pending[oid(a)]
      if sel == .http2 {
        let s = try HTTP2Pipeline.installClient(on: ch, route: a.route, limits: lim)
        if !closed, ch.isActive { p?.cfg = .http2(s) } else { s.close(error: TxError.closed) }
      } else { p?.cfg = .http1(try H1Upstream(ch, a.route, lim.idleTimeout, self)) }
    }
  }
  private func ready(_ res: Result<Void, Error>, _ a: UpTicket, _ ch: Channel) {
    let k = oid(a), p = pending[k]
    p?.settingUp = false
    defer {
      prune(k)
      checkCleanup()
    }
    guard case .success = res else {
      if let e = res.err { a.finish(.failure(e)) }
      ch.closeNow()
      return pump()
    }
    guard !closed, !a.settled else { return ch.closeNow() }
    let sess = p?.cfg
    if let p { (p.active, p.ch, p.cfg) = (false, nil, nil) }
    switch sess {
    case .http2(let h2):
      let ck = oid(ch)
      (http2[ck], h2.stateChanged) = (h2, { [weak self] in self?.pump() })
      ch.closeFuture.onLoop { [self] _ in
        http2.pop(ck)
        pump()
      }
      open(a, h2)
    case .http1(let h1):
      sessions[oid(h1)] = h1
      knownH1.insert(a.route)
      a.finish(.success(h1.lease(a.sink)))
    case .none: a.finish(.failure(TxError.closed))
    }
    pump()
  }
  func sessionClosed(_ s: H1Upstream) {
    sessions.pop(oid(s))
    pump()
  }
  @discardableResult func shutdown(error: Error?) -> Future<Void> {
    guard !closed else { return cleanup.futureResult }
    closed = true
    (waiting.popAll() + pending.values.filter(\.active).map(\.acq) + Array(opening.values)).forEach { $0.finish(.failure(error ?? TxError.closed)) }
    Array(sessions.values).forEach { $0.close(error: error) }
    Array(http2.values).forEach { $0.close(error: error) }
    let chs = pending.values.compactMap(\.ch)
    Array(pending.values).forEach { $0.cancelConnect() }
    Array(pending.keys).forEach(prune)
    chs.forEach { $0.closeNow() }
    checkCleanup()
    return cleanup.futureResult
  }
  private func checkCleanup() {
    guard closed, !cleanupDone, pending.isEmpty, opening.isEmpty, sessions.isEmpty, http2.isEmpty else { return }
    cleanupDone = true
    cleanup.succeed(())
  }
}
