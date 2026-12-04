@testable import ProxyWomanCore
import Crypto
import CWebSocketZlib
import Foundation
import NIOCore
import NIOHPACK
import NIOHTTP1
import NIOHTTP2
import NIOPosix
import NIOSSL
import NIOTLS
import os
import Testing

let lo = "127.0.0.1", plainCT = ("Content-Type", "text/plain"), testGroup = MultiThreadedEventLoopGroup(numberOfThreads: 2)
typealias HTTPResp = (st: Int, head: String, body: String)
protocol Stoppable: Sendable { func stop() async }
func pData(_ s: String) -> Data { Data(s.utf8) }
func stopAll(_ xs: (any Stoppable)..., rm dirs: [URL] = []) {
  Task {
    for x in xs { await x.stop() }
    for d in dirs { try? FileManager.default.removeItem(at: d) }
  }
}
struct WaitTimeoutError: Error {}
func waitUntil(_ cond: () async throws -> Bool) async throws {
  let dl = ContinuousClock.now + .seconds(5)
  while ContinuousClock.now < dl {
    if try await cond() { return }
    try await Task.sleep(for: .milliseconds(10))
  }
  if try await cond() { return }
  throw WaitTimeoutError()
}
func tmpDir() throws -> URL {
  let d = FileManager.default.temporaryDirectory.appendingPathComponent("pw-\(UUID().uuidString)", isDirectory: true)
  try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
  return d
}
func hf(_ n: String, _ v: String) -> HFld { .init(name: n, value: v) }
func cond(_ f: ConditionField, _ v: String, op: ConditionOperator = .equals) -> ConditionRow { .init(field: f, op: op, value: v) }
func mkRule(_ n: String = "r", ord: Int = 0, rows: [ConditionRow] = [], _ acts: [ActionKind]) -> Rule {
  .init(id: UUID(), name: n, enabled: true, order: ord, conditions: .init(mode: .all, rows: rows), actions: acts.map { .init($0) })
}
func eqPath(_ p: String, _ acts: [ActionKind], ord: Int = 0) -> Rule { mkRule(p, ord: ord, rows: [cond(.path, p)], acts) }
func makeAsset(_ dir: URL, _ name: String, _ txt: String) async throws -> (ManagedAssetStore, ManagedAsset) {
  let st = ManagedAssetStore(directory: dir.appendingPathComponent("a"), limits: PxLim(), budgets: OFB(limits: PxLim()))
  let f = dir.appendingPathComponent(name)
  try pData(txt).write(to: f)
  return (st, try await st.importFile(f, displayName: name))
}
func wsAccept(_ k: String) -> String {
  Data(Insecure.SHA1.hash(data: pData(k + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))).base64EncodedString()
}
func deflateBytes(_ data: Data, wb: Int32, flush: Int32) throws -> Data {
  var st = z_stream(), out = Data()
  guard deflateInit2_(&st, Z_DEFAULT_COMPRESSION, Z_DEFLATED, wb, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw TxError.cancelled }
  defer { deflateEnd(&st) }
  try data.withUnsafeBytes { s in
    (st.next_in, st.avail_in) = (UnsafeMutablePointer(mutating: s.baseAddress?.assumingMemoryBound(to: UInt8.self)), UInt32(data.count))
    repeat {
      var b = [UInt8](repeating: 0, count: 4096)
      let rc = b.withUnsafeMutableBufferPointer { d in
        (st.next_out, st.avail_out) = (d.baseAddress, UInt32(d.count))
        return deflate(&st, flush)
      }
      guard rc == Z_OK || rc == Z_STREAM_END else { throw TxError.cancelled }
      out.append(contentsOf: b.prefix(4096 - Int(st.avail_out)))
    } while st.avail_in > 0 || st.avail_out == 0
  }
  return out
}
func wsDeflate(_ s: String) throws -> Data { try deflateBytes(pData(s), wb: -15, flush: Z_SYNC_FLUSH).dropLast(4) }
func wsFrame(_ op: UInt8, fin: Bool = true, rsv1: Bool = false, _ p: Data = Data()) -> [UInt8] {
  let k: [UInt8] = [0x12, 0x34, 0x56, 0x78]
  return [(fin ? 0x80 : 0) | (rsv1 ? 0x40 : 0) | (op & 0x0F), 0x80 | UInt8(p.count)] + k + p.enumerated().map { $0.element ^ k[$0.offset & 3] }
}

struct OriginReply: Sendable {
  var st: Status = .ok, hs: [(String, String)] = [plainCT], body = Data(), ts: [(String, String)] = []
  var close = false, drop = false, delayMs = 0, rstH2 = false, wsP: String? = nil, wsE: String? = nil
}
final class TestOrigin: Stoppable {
  typealias Resp = @Sendable (ReqHead, Data, Hdrs?) -> OriginReply
  typealias LogBox = PLock<(conns: Int, neg: [HTTPProto], reqs: [(h: ReqHead, b: Data, t: Hdrs?)])>
  let trust: NIOSSLTrustRoots?, port: Int
  private let ch: Channel, log: LogBox
  var conns: Int { log.withLock(\.conns) }
  var neg: [HTTPProto] { log.withLock(\.neg) }
  var reqs: [(h: ReqHead, b: Data, t: Hdrs?)] { log.withLock(\.reqs) }
  private init(_ tr: NIOSSLTrustRoots?, _ p: Int, _ c: Channel, _ l: LogBox) { (trust, port, ch, log) = (tr, p, c, l) }
  static func start(tls: String? = nil, alpn: [String] = ["http/1.1"], _ resp: @escaping Resp = TestOrigin.defResp) async throws -> TestOrigin {
    let ca = try tls.map { _ in try CertificateAuthority.generate(commonName: "Origin CA") }
    let tr = try ca.map { NIOSSLTrustRoots.certificates([try NIOSSLCertificate(bytes: $0.rootCertificateDER, format: .der)]) }
    let ssl: NIOSSLContext? = try tls.map { h in
      let l = try ca!.leaf(for: h), cert = try NIOSSLCertificate(bytes: l.certificateDER, format: .der)
      var c = TLSConfiguration.makeServerConfiguration(certificateChain: [.certificate(cert)], privateKey: .privateKey(try NIOSSLPrivateKey(bytes: l.privateKeyDER, format: .der)))
      c.applicationProtocols = alpn
      return try NIOSSLContext(configuration: c)
    }
    let box = PLock(initialState: (conns: 0, neg: [HTTPProto](), reqs: [(h: ReqHead, b: Data, t: Hdrs?)]())), h2 = alpn.contains("h2")
    @Sendable func h1(_ c: Channel) -> Future<Void> {
      c.loop.done { try c.sync.addHandlers([HTTPWire.responseEncoder(), HTTP1Framer<ResHead>(), ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .forwardBytes)), H(resp, box, false)]) }
    }
    let ch = try await ServerBootstrap(group: testGroup).serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1).childChannelInitializer { c in
      box.withLock { $0.conns += 1 }
      guard let ssl else { return h1(c) }
      return c.loop.done { try c.sync.addHandler(NIOSSLServerHandler(context: ssl)) }.flatMap {
        guard h2 else { return h1(c) }
        return HTTP2Pipeline.installNegotiation(on: c) { s, c in
          box.withLock { $0.neg.append(s) }
          guard s == .http2 else { return h1(c) }
          return HTTP2Pipeline.installServer(on: c, limits: .init()) { child in
            child.loop.done { try child.sync.addHandlers([H2StreamMeta(role: .request, limits: .init()), HTTP2FramePayloadToHTTP1ServerCodec(), H(resp, box, true)]) }
          }
        }.map { _ in () }
      }
    }.bind(host: lo, port: 0).get()
    return TestOrigin(tr, ch.localAddress!.port!, ch, box)
  }
  func stop() async { try? await ch.close().get() }
  private static let gzSample = (try? deflateBytes(pData(#"{"token":"old-secret"}"#), wb: 31, flush: Z_FINISH)) ?? Data()
  @Sendable static func defResp(_ h: ReqHead, _ b: Data, _ t: Hdrs?) -> OriginReply {
    switch h.uri {
    case "/hello": .init(body: pData("hello"))
    case "/echo": .init(hs: [("Content-Type", h.headers.first(name: "content-type") ?? "text/plain")], body: b)
    case "/trailers": .init(hs: [plainCT, ("Trailer", "x-done")], body: pData("with-trailers"), ts: [("x-done", "yes")])
    case "/early413": .init(st: .payloadTooLarge, body: pData("too large"), close: true)
    case "/reject-h2": .init(st: .payloadTooLarge, body: pData("rejected"), rstH2: true)
    case "/slow": .init(body: pData("slow"), delayMs: 2000)
    case "/ws": .init(st: .switchingProtocols, wsP: "chat")
    case "/ws-deflate": .init(st: .switchingProtocols, wsE: "permessage-deflate")
    case "/gzip": .init(hs: [("Content-Type", "application/json"), ("Content-Encoding", "gzip")], body: gzSample)
    case "/cache": .init(hs: [plainCT, ("Cache-Control", "max-age=3600"), ("ETag", "\"v1\""), ("X-Inm", h.headers.first(name: "if-none-match") ?? "none")], body: pData("ok"))
    default: .init(body: h.method == .POST ? b : pData("ok:\(h.uri)"))
    }
  }
  private final class H: InHandler, RemHandler {
    typealias InboundIn = SrvReq
    typealias OutboundOut = SrvRes
    let resp: Resp, log: LogBox, h2: Bool
    var head: ReqHead?, body = Data(), ign = false
    init(_ r: @escaping Resp, _ l: LogBox, _ h2: Bool) { (resp, log, self.h2) = (r, l, h2) }
    func channelRead(context: Ctx, data: NIOAny) {
      switch unwrapInboundIn(data) {
      case .head(let h):
        (head, ign) = (h, false)
        body.removeAll(keepingCapacity: true)
        if h.headers.contains(name: "expect") { context.writeAndFlush(wrapOutboundOut(.head(.init(version: h.version, status: .continue))), promise: nil) }
        if h.uri == "/early413" || h.uri == "/reject-h2" {
          ign = true
          log.withLock { $0.reqs.append((h, Data(), nil)) }
          send(resp(h, Data(), nil), h, context)
        }
      case .body(let b): if !ign { body.append(contentsOf: b.view) }
      case .end(let ts):
        if ign { return (ign, head) = (false, nil) }
        guard let h = head.pop() else { return }
        let cb = body
        log.withLock { $0.reqs.append((h, cb, ts)) }
        let r = resp(h, cb, ts)
        if r.drop { return context.closeNow() }
        if r.st == .switchingProtocols, !h2 { return upgWS(h, r, context) }
        if r.delayMs > 0 { _ = context.loop.after(.milliseconds(Int64(r.delayMs))) { self.send(r, h, context) } } else { send(r, h, context) }
      }
    }
    func errorCaught(context: Ctx, error: Error) { context.closeNow() }
    private func send(_ r: OriginReply, _ req: ReqHead, _ c: Ctx) {
      var hs = Hdrs(r.hs)
      if !h2 {
        if !r.ts.isEmpty { hs.set("Transfer-Encoding", "chunked") }
        else if !hs.hasCL && !hs.hasTE && r.st != .noContent && r.st != .notModified { hs.add("Content-Length", "\(r.body.count)") }
        if r.close { hs.set("Connection", "close") }
      }
      c.write(wrapOutboundOut(.head(.init(version: h2 ? .http2 : .http1_1, status: r.st, headers: hs))), promise: nil)
      if req.method != .HEAD && !r.body.isEmpty { c.write(wrapOutboundOut(.body(.byteBuffer(Buf(bytes: r.body)))), promise: nil) }
      let f = c.writeAndFlush(wrapOutboundOut(.end(r.ts.isEmpty ? nil : Hdrs(r.ts))))
      if r.rstH2, h2 {
        f.onLoop { _ in if let x = try? c.channel.sync.context(handlerType: HTTP2FramePayloadToHTTP1ServerCodec.self) { x.writeAndFlush(NIOAny(HTTP2Frame.FramePayload.rstStream(.noError)), promise: nil) } }
      } else if r.close && !h2 { f.onLoop { _ in c.closeNow() } }
    }
    private func upgWS(_ req: ReqHead, _ r: OriginReply, _ c: Ctx) {
      let acc = wsAccept(req.headers.first(name: "sec-websocket-key") ?? "")
      let ex = (r.wsP.map { "Sec-WebSocket-Protocol: \($0)\r\n" } ?? "") + (r.wsE.map { "Sec-WebSocket-Extensions: \($0)\r\n" } ?? "")
      let txt = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(acc)\r\n\(ex)\r\n"
      do {
        let p = c.channel.sync
        try p.addHandler(Echo())
        p.rm(c)
        p.rm(try p.handler(type: HTTPResponseEncoder.self))
        p.rm(try p.handler(type: HTTP1Framer<ResHead>.self))
        p.rm(try p.handler(type: ByteToMessageHandler<HTTPRequestDecoder>.self))
        c.channel.writeAndFlush(Buf(string: txt), promise: nil)
      } catch { c.closeNow() }
    }
  }
  private final class Echo: InHandler {
    typealias InboundIn = Buf
    func channelRead(context: Ctx, data: NIOAny) { context.writeAndFlush(data, promise: nil) }
  }
}

final class TestProxy: Stoppable {
  let srv: ProxyServer, store: FlowStore, ca: CertificateAuthority, traffic: TrafficPolicyProvider?
  private let tmp: URL
  var port: Int { srv.boundPort! }
  var trust: NIOSSLTrustRoots { .certificates([try! NIOSSLCertificate(bytes: ca.rootCertificateDER, format: .der)]) }
  private init(_ s: ProxyServer, _ st: FlowStore, _ ca: CertificateAuthority, _ tp: TrafficPolicyProvider?, _ t: URL) { (srv, store, self.ca, traffic, tmp) = (s, st, ca, tp, t) }
  static func start(cfg inCfg: ProxyConfiguration? = nil, trust: NIOSSLTrustRoots? = nil, rules: [Rule] = [], bp: BPCoord? = nil,
                    traffic: TrafficPolicy? = nil, assets: ManagedAssetStore? = nil, compose: ComposeService.Limits? = nil) async throws -> TestProxy {
    let ca = try CertificateAuthority.generate(commonName: "Test CA"), tmp = try tmpDir(), store = FlowStore(bodyDirectory: tmp.appendingPathComponent("b"), maxFlows: 200)
    var cfg = inCfg ?? ProxyConfiguration()
    if inCfg == nil { cfg.port = 0 }
    cfg.rootCertificatePEM = cfg.rootCertificatePEM ?? ca.rootCertificatePEM
    if let trust { cfg.upstreamTrustRoots = trust }
    let rp: RuleSnapshotProvider? = rules.isEmpty ? nil : .init(.init(revision: 1, rules: rules)), tp = traffic.map { TrafficPolicyProvider($0) }, sp = tmp.appendingPathComponent("s")
    let dl = ProxyDrainDeadline { l, e in
      let t = l.scheduleTask(in: .milliseconds(400), e)
      return { t.cancel() }
    }
    let rt = BodyRT(directory: sp, budgets: assets?.bodyBudgets ?? OFB(limits: PxLim()), limits: PxLim())
    let s = ProxyServer(configuration: cfg, certificateAuthority: ca, store: store, passthrough: .init(), processLookup: .none, drainDeadline: dl,
                        rules: rp, assets: assets, breakpoints: bp, bodyRuntime: rt, breakpointSpoolDirectory: sp, composeLimits: compose, traffic: tp)
    try await s.start()
    return TestProxy(s, store, ca, tp, tmp)
  }
  func once(_ p: Int, _ path: String, m: String = "GET", extra: String = "", body: String = "", ver: String = "1.1") async throws -> HTTPResp {
    let c = try await RawClient.connect(port), r = try await c.req(p, path, m: m, extra: extra, body: body, ver: ver)
    await c.stop()
    return r
  }
  func stop() async {
    try? await srv.stop()
    try? FileManager.default.removeItem(at: tmp)
  }
}

final class RawClient: Stoppable {
  struct H2Res: Sendable { var st = 0, body = "", ts: Hdrs? = nil }
  private let ch: Channel, rx: PLock<[UInt8]>, col: Col
  private init(_ c: Channel, _ r: PLock<[UInt8]>, _ col: Col) { (ch, rx, self.col) = (c, r, col) }
  static func connect(_ port: Int) async throws -> RawClient {
    let rx = PLock<[UInt8]>(initialState: []), col = Col(rx)
    let ch = try await ClientBootstrap(group: testGroup).channelInitializer { ch in ch.loop.done { try ch.sync.addHandler(col) } }.connect(host: lo, port: port).get()
    return RawClient(ch, rx, col)
  }
  func send(_ s: String) async throws { try await send(Array(s.utf8)) }
  func send(_ bs: [UInt8]) async throws { try await ch.writeAndFlush(Buf(bytes: bs)).get() }
  func sendReq(_ p: Int, _ path: String, m: String = "GET", extra: String = "", body: String = "", ver: String = "1.1") async throws {
    try await send("\(m) http://\(lo):\(p)\(path) HTTP/\(ver)\r\nHost: \(lo):\(p)\r\n\(body.isEmpty ? "" : "Content-Length: \(body.utf8.count)\r\n")\(extra)\r\n\(body)")
  }
  func req(_ p: Int, _ path: String, m: String = "GET", extra: String = "", body: String = "", ver: String = "1.1") async throws -> HTTPResp {
    try await sendReq(p, path, m: m, extra: extra, body: body, ver: ver)
    return try await readHTTP()
  }
  func tunnelOK(_ p: Int) async throws -> Bool {
    try await send("CONNECT \(lo):\(p) HTTP/1.1\r\nHost: \(lo):\(p)\r\n\r\n")
    return try await recv(until: "\r\n\r\n").contains("200 Connection Established")
  }
  @discardableResult func tls(_ trust: NIOSSLTrustRoots, h2: Bool = false) async throws -> HTTPProto {
    var cfg = TLSConfiguration.makeClientConfiguration()
    (cfg.trustRoots, cfg.applicationProtocols) = (trust, h2 ? ["h2", "http/1.1"] : ["http/1.1"])
    let ssl = try NIOSSLContext(configuration: cfg), c = ch, col = self.col
    return try await c.loop.flatSubmit {
      c.loop.done {
        if h2 { c.sync.rm(col) }
        try c.sync.addHandler(NIOSSLClientHandler(context: ssl, serverHostname: nil), position: .first)
      }.flatMap {
        HTTP2Pipeline.installNegotiation(on: c) { p, ch in h2 && p == .http2 ? ch.configureHTTP2Pipeline(mode: .client) { $0.close() }.map { _ in () } : ch.loop.ok }
      }.flatMap { $0 }
    }.get()
  }
  func h2(_ path: String, m: String = "GET", auth: String, body: String? = nil) async throws -> H2Res {
    try await ch.loop.flatSubmit { [ch] in
      let p = ch.loop.makePromise(of: H2Res.self)
      do {
        try ch.sync.handler(type: H2Mux.self).createStreamChannel { child in child.loop.done { try child.sync.addHandler(H2Col(p)) } }.whenComplete { r in
          guard case .success(let child) = r else { return p.fail(r.err!) }
          child.write(HTTP2Frame.FramePayload.headers(.init(headers: HPACKHeaders([(":method", m), (":scheme", "https"), (":authority", auth), (":path", path)]), endStream: body == nil)), promise: nil)
          if let body { child.write(HTTP2Frame.FramePayload.data(.init(data: .byteBuffer(Buf(string: body)), endStream: true)), promise: nil) }
          child.flush()
        }
      } catch { p.fail(error) }
      return p.futureResult
    }.get()
  }
  func recv(until m: String) async throws -> String {
    let n = Array(m.utf8)
    var out: [UInt8]?
    try await waitUntil {
      out = rx.withLock { bs in
        guard let r = bs.firstRange(of: n) else { return nil }
        defer { bs.removeFirst(r.upperBound) }
        return Array(bs[..<r.upperBound])
      }
      return out != nil
    }
    return String(decoding: out!, as: UTF8.self)
  }
  func recv(_ n: Int) async throws -> [UInt8] {
    try await waitUntil { rx.withLock { $0.count >= n } }
    return rx.withLock { bs in
      defer { bs.removeFirst(n) }
      return Array(bs.prefix(n))
    }
  }
  func readHTTP() async throws -> HTTPResp {
    let h = try await recv(until: "\r\n\r\n"), ls = h.components(separatedBy: "\r\n"), st = Int(ls.first?.split(separator: " ").dropFirst().first ?? "") ?? 0
    if let cl = ls.first(where: { $0.lwr.hasPrefix("content-length:") }), let n = Int(cl.split(separator: ":", maxSplits: 1).last?.trimmed ?? "") {
      return (st, h, String(decoding: n > 0 ? try await recv(n) : [], as: UTF8.self))
    }
    if ls.contains(where: { $0.lwr.hasPrefix("transfer-encoding:") && $0.lwr.contains("chunked") }) {
      var body = Data()
      while true {
        let sz = Int(try await recv(until: "\r\n").split(separator: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "0", radix: 16) ?? 0
        if sz == 0 {
          while try await recv(until: "\r\n") != "\r\n" {}
          break
        }
        body.append(contentsOf: try await recv(sz))
        _ = try await recv(2)
      }
      return (st, h, String(decoding: body, as: UTF8.self))
    }
    return (st, h, "")
  }
  func waitClosed() async throws { try await waitUntil { !ch.isActive } }
  func stop() async { try? await ch.close().get() }
  private final class Col: InHandler, RemHandler, @unchecked Sendable {
    typealias InboundIn = Buf
    let rx: PLock<[UInt8]>
    init(_ r: PLock<[UInt8]>) { rx = r }
    func channelRead(context: Ctx, data: NIOAny) {
      let b = unwrapInboundIn(data)
      rx.withLock { $0.append(contentsOf: b.view) }
    }
  }
  private final class H2Col: InHandler {
    typealias InboundIn = HTTP2Frame.FramePayload
    let p: Promise<H2Res>
    var res = H2Res(), done = false
    init(_ p: Promise<H2Res>) { self.p = p }
    func channelRead(context: Ctx, data: NIOAny) {
      guard !done else { return }
      switch unwrapInboundIn(data) {
      case .headers(let pl):
        if res.st == 0 { res.st = Int(pl.headers.first(name: ":status") ?? "") ?? 0 } else { res.ts = Hdrs(pl.headers.map { ($0.name, $0.value) }) }
        if pl.endStream { fin(.success(res)) }
      case .data(let pl):
        if case .byteBuffer(let b) = pl.data { res.body += String(buffer: b) }
        if pl.endStream { fin(.success(res)) }
      case .rstStream: fin(.failure(TxError.closed))
      default: break
      }
    }
    func errorCaught(context: Ctx, error: Error) { fin(.failure(error)) }
    func channelInactive(context: Ctx) { fin(.failure(ChannelError.eof)) }
    private func fin(_ r: Result<H2Res, Error>) {
      guard !done else { return }
      done = true
      p.completeWith(r)
    }
  }
}
