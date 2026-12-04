import Atomics
import Crypto
import Darwin
import Foundation
import Localization
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import NIOTLS
import Security

enum ProxyServerError: Error, Equatable { case portUnavailable }
struct ProxyEnv: Sendable {
  var configuration: ProxyConfiguration, recording: FlowRecording, tls: TLSInterception, passthrough: PassthroughRegistry, clientLookup: ClientLookupBatcher
  var runConnections: RunConnections? = nil, webSockets: WSCoord? = nil, rules: RuleSnapshotProvider? = nil, assets: ManagedAssetStore? = nil
  var directories: MappedDirectoryResolver? = nil, breakpoints: BPCoord? = nil, fileIOPool: NIOThreadPool? = nil, bodyRuntime: BodyRT? = nil
  var listeners: ListenerEndpoints? = nil, traffic: TrafficPolicyProvider? = nil
}
struct FlowRecording: Sendable {
  let store: FlowStore, isEnabled: ManagedAtomic<Bool>, webSocketController: WSRecCtrl
  init(store: FlowStore, isEnabled: ManagedAtomic<Bool>) {
    (self.store, self.isEnabled, webSocketController) = (store, isEnabled, WSRecCtrl(store: store))
    webSocketController.setEnabled(isEnabled.load(ordering: .relaxed), revision: 1)
  }
  var activeStore: FlowStore? { isEnabled.load(ordering: .relaxed) ? store : nil }
}
final class ProxyServer: Sendable {
  private struct Running: Sendable { var group: MultiThreadedEventLoopGroup, tp: NIOThreadPool, fp: NIOThreadPool, owner: SpoolDirectoryOwner?, ch: Channel?, port: Int, conns: RunConnections, ws: WSCoord }
  private enum Lifecycle: Sendable { case stopped, starting(UUID, Task<Running, Error>), running(Running), stopping(UUID, Task<Void, Error>) }
  private let state: PLock<(cfg: ProxyConfiguration, lc: Lifecycle, rev: UInt64)>, tls: TLSInterception, rec: FlowRecording, traffic = TrafficMeter()
  private let pass: PassthroughRegistry, procLookup: ProcessLookup, drainDL: ProxyDrainDeadline, rules: RuleSnapshotProvider?, assets: ManagedAssetStore?
  private let bps: BPCoord?, list = ListenerEndpoints(), tp: TrafficPolicyProvider?, bodyRT: BodyRT
  let compose: ComposeService
  init(
    configuration: ProxyConfiguration, certificateAuthority: CertificateAuthority, store: FlowStore, passthrough: PassthroughRegistry,
    processLookup: ProcessLookup = .live, drainDeadline: ProxyDrainDeadline = .standard, rules: RuleSnapshotProvider? = nil,
    assets: ManagedAssetStore? = nil, breakpoints: BPCoord? = nil, bodyRuntime: BodyRT? = nil,
    breakpointSpoolDirectory: URL? = nil, composeLimits: ComposeService.Limits? = nil, traffic: TrafficPolicyProvider? = nil) {
    let lim = breakpoints?.limits ?? PxLim(), dir = breakpointSpoolDirectory ?? PxFM.default.temporaryDirectory.appendingPathComponent("ProxyWoman-Breakpoints-" + UUID().uuidString)
    compose = ComposeService(limits: composeLimits ?? .init(lim))
    bodyRT = bodyRuntime ?? BodyRT(directory: dir, budgets: assets?.bodyBudgets ?? OFB(limits: lim), limits: lim)
    (self.rules, self.assets, bps, tp, drainDL, pass, procLookup) = (rules, assets, breakpoints, traffic, drainDeadline, passthrough, processLookup)
    (state, tls, rec) = (.init(initialState: (configuration, .stopped, 1)), TLSInterception(certificateAuthority: certificateAuthority), FlowRecording(store: store, isEnabled: ManagedAtomic(configuration.recordingEnabled)))
  }
  func start() async throws {
    while true {
      switch state.withLock({ s -> Lifecycle in
        if case .stopped = s.lc {
          let id = UUID(), cfg = s.cfg
          s.lc = .starting(id, Task { try await self.makeRunning(cfg) })
        }
        return s.lc
      }) {
      case .starting(let id, let task):
        do {
          let r = try await task.value
          return state.withLock { if case .starting(id, _) = $0.lc { $0.lc = .running(r) } }
        } catch {
          state.withLock { if case .starting(id, _) = $0.lc { $0.lc = .stopped } }
          throw error
        }
      case .stopping(_, let t): try await t.value
      case .running: return
      case .stopped: continue
      }
    }
  }
  func stop() async throws {
    while true {
      switch state.withLock({ s -> Lifecycle in
        if case .running(let r) = s.lc {
          let id = UUID()
          r.conns.stopAdmission()
          r.ws.stopAdmission()
          compose.stopAdmission()
          s.lc = .stopping(id, Task { [self] in
            let err = await teardown(r, true)
            state.withLock { if case .stopping(id, _) = $0.lc { $0.lc = .stopped } }
            if let err { throw err }
          })
        }
        return s.lc
      }) {
      case .stopping(_, let t): return try await t.value
      case .starting: try await start()
      case .stopped: return
      case .running: continue
      }
    }
  }
  var boundPort: Int? { state.withLock { if case .running(let r) = $0.lc { r.port } else { nil } } }
  func trafficTotals() -> TrafficTotals { traffic.totals }
  func updateConditionBodyBytes(_ n: Int) { bodyRT.updateConditionBodyBytes(n) }
  func updateConfiguration(_ mutate: @Sendable (inout ProxyConfiguration) -> Void) {
    let (on, rev) = state.withLock { s -> (Bool, UInt64) in
      let was = s.cfg.recordingEnabled
      mutate(&s.cfg)
      rec.isEnabled.store(s.cfg.recordingEnabled, ordering: .relaxed)
      if was != s.cfg.recordingEnabled && s.rev < .max { s.rev += 1 }
      return (s.cfg.recordingEnabled, s.rev)
    }
    rec.webSocketController.setEnabled(on, revision: rev)
  }
  private func makeRunning(_ cfg: ProxyConfiguration) async throws -> Running {
    bodyRT.beginRun()
    bps?.beginRun()
    let group = MultiThreadedEventLoopGroup(numberOfThreads: System.coreCount), tp = NIOThreadPool(numberOfThreads: 2), fp = NIOThreadPool(numberOfThreads: 2)
    tp.start()
    fp.start()
    let conns = RunConnections(loop: group.next(), deadline: drainDL), ws = WSCoord(store: rec.store, controller: rec.webSocketController)
    var owner: SpoolDirectoryOwner?
    do {
      owner = try await bodyRT.makeIO(group.next(), fp).prepareRun()
      let lookup = ClientLookupBatcher(processLookup: procLookup, threadPool: tp), ch = try await bind(cfg, group, lookup, conns, ws, fp)
      compose.beginRun(.init(loops: group, environment: { [self] in makeEnv(lookup, nil, ws, fp) }))
      return Running(group: group, tp: tp, fp: fp, owner: owner, ch: ch, port: ch.localAddress?.port ?? cfg.port, conns: conns, ws: ws)
    } catch {
      conns.stopAdmission()
      ws.stopAdmission()
      _ = await teardown(Running(group: group, tp: tp, fp: fp, owner: owner, ch: nil, port: 0, conns: conns, ws: ws), false)
      throw error
    }
  }
  private func teardown(_ r: Running, _ stopCompose: Bool) async -> Error? {
    var fail: Error?
    func cap(_ w: () async throws -> Void) async { do { try await w() } catch { fail = fail ?? error } }
    bps?.shutdown()
    if let ch = r.ch {
      await cap { try await ch.close().get() }
      list.removeAll()
    }
    await cap { try await r.conns.drain().get() }
    if stopCompose {
      await compose.shutdown()
      bps?.shutdown()
    }
    await r.ws.shutdown()
    await bodyRT.drain()
    if let o = r.owner { await cap { try await r.fp.runIfActive(eventLoop: r.ch?.loop ?? r.group.next()) { o.release() }.get() } }
    for fn in [{ try await r.fp.shutdownGracefully() }, { try await r.tp.shutdownGracefully() }, { try await r.group.shutdownGracefully() }] { await cap(fn) }
    return fail
  }
  private func bind(_ cfg: ProxyConfiguration, _ group: MultiThreadedEventLoopGroup, _ lookup: ClientLookupBatcher, _ conns: RunConnections, _ ws: WSCoord, _ fp: NIOThreadPool) async throws -> Channel {
    let boot = ServerBootstrap(group: group)
      .serverChannelOption(ChannelOptions.backlog, value: 256)
      .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
      .childChannelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)
      .childChannelInitializer { [self] ch in
      guard conns.accept(ch) else { return ch.close() }
      let env = makeEnv(lookup, conns, ws, fp)
      return ch.loop.done {
        try ch.sync.addHandlers([TrafficCountingHandler(meter: traffic)] + (tp.map { [Pacer(direction: .upload, traffic: $0)] } ?? []))
        try ProxyHandler.installHTTP1(on: ch, mode: .forwardProxy, env: env)
      }
    }
    for port in cfg.port...min(65535, cfg.port + max(0, cfg.portFallbackCount)) {
      do {
        let ch = try await boot.bind(host: cfg.acceptsLANConnections ? "0.0.0.0" : cfg.listenHost, port: port).get()
        list.add(ch.localAddress)
        return ch
      } catch let e as IOError where e.errnoCode == EADDRINUSE { continue }
    }
    throw ProxyServerError.portUnavailable
  }
  private func makeEnv(_ lookup: ClientLookupBatcher, _ conns: RunConnections?, _ ws: WSCoord, _ fp: NIOThreadPool) -> ProxyEnv {
    .init(
      configuration: state.withLock { $0.cfg }, recording: rec, tls: tls, passthrough: pass, clientLookup: lookup, runConnections: conns,
      webSockets: ws, rules: rules, assets: assets, directories: assets?.directoryResolver(), breakpoints: bps,
      fileIOPool: fp, bodyRuntime: bodyRT, listeners: list, traffic: tp)
  }
}
final class ProxyHandler: InHandler, RemHandler, DownstreamWriter {
  typealias InboundIn = SrvReq
  typealias OutboundOut = SrvRes
  enum Mode { case forwardProxy, mitm(host: String, port: Int) }
  private final class Local {
    let head: ReqHead, target: ReqTarget?, ka: Bool, isConnect: Bool
    var reqDone = false, resDone = false, lastWr: Future<Void>?
    init(_ h: ReqHead, _ t: ReqTarget?, _ connect: Bool = false) { (head, target, isConnect, ka) = (h, t, connect, h.isKeepAlive && !h.headers.isUpgrade && h.method != .CONNECT) }
  }
  static var upgradeNote: String { L10n.string("proxyFailure.webSocketUpgradeNote") }
  static let connectEstablished = "HTTP/1.1 200 Connection Established\r\n\r\n", clientLookupGrace: TimeAmount = .milliseconds(50), discardUploadTimeout: TimeAmount = .seconds(2)
  static var upstreamHandshakeTimeout: String { L10n.string("proxyFailure.upstreamTLSTimeout") }
  private let mode: Mode, connector: Dialer, factory: UpstreamFactory?, inhLookup: Future<ClientApp?>?
  let env: ProxyEnv, version: WireVer = .http1_1, supportsUpgrade = true
  private(set) var conn: ClientConn?, ctx: Ctx?
  private var ch: Channel!, ex: HTTPExchange?, local: Local?, q = CircularBuffer<(part: SrvReq, n: Int)>(), qBytes = 0
  private var cliRead = true, exRead = true, closing = false, discIn = false, readBatch = false
  var eventLoop: EL { ch.loop }
  var isWritable: Bool { ch.isWritable }
  var isActive: Bool { ch.isActive }
  var isAttached: Bool { ctx != nil }
  static func installHTTP1(on ch: Channel, mode: Mode, env: ProxyEnv, lookup: Future<ClientApp?>? = nil, conn: ClientConn? = nil) throws {
    try ch.sync.addHandlers([HTTPWire.responseEncoder(), HTTP1Framer<ResHead>(), ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .forwardBytes)), ProxyHandler(mode: mode, env: env, lookup: lookup, conn: conn)])
  }
  init(mode: Mode, env: ProxyEnv, lookup: Future<ClientApp?>? = nil, factory: UpstreamFactory? = nil, conn: ClientConn? = nil) {
    (self.mode, self.env, inhLookup, self.factory, self.conn, connector) = (mode, env, lookup, factory, conn, Dialer(configuration: env.configuration, traffic: env.traffic))
  }
  func handlerAdded(context: Ctx) {
    (ctx, ch) = (context, context.channel)
    if context.channel.isActive { startConn(context) }
  }
  func handlerRemoved(context: Ctx) {
    clearQ()
    ctx = nil
  }
  func channelActive(context: Ctx) {
    startConn(context)
    context.fireChannelActive()
  }
  private func startConn(_ c: Ctx) {
    guard conn == nil else { return }
    let l = inhLookup ?? c.channel.remoteAddress?.port.flatMap { cp in c.channel.localAddress?.port.map { env.clientLookup.lookup(clientPort: cp, proxyPort: $0, on: c.loop) } } ?? c.loop.makeSucceededFuture(nil)
    conn = ClientConn(channel: c.channel, environment: env, clientLookup: l, factory: factory)
  }
  func channelRead(context: Ctx, data: NIOAny) {
    guard !closing else { return }
    readBatch = true
    let part = unwrapInboundIn(data)
    if ex?.reqDone == true || local?.reqDone == true {
      pushQ(part)
      updateRead()
    } else { process(part) }
  }
  func channelReadComplete(context: Ctx) {
    readBatch = false
    ex?.reqReadDone()
    context.fireChannelReadComplete()
  }
  func channelWritabilityChanged(context: Ctx) {
    ex?.downWritable(context.channel.isWritable)
    context.fireChannelWritabilityChanged()
  }
  func channelInactive(context: Ctx) {
    (closing, ex, local) = (true, nil, nil)
    conn?.close(error: nil)
    clearQ()
    context.fireChannelInactive()
  }
  func errorCaught(context: Ctx, error: Error) { context.closeNow() }
  func write(_ part: SrvRes) -> Future<Void> { ctx.map { $0.write(NIOAny(part)) } ?? ch.loop.fail(ChannelError.ioOnClosedChannel) }
  func flush() { ctx?.flush() }
  func setReading(_ on: Bool) {
    exRead = on
    updateRead()
  }
  func abort(_ error: Error) { closeClient() }
  func closeConnection(_ mode: ProxyWomanCore.CloseMode) { closeClient(discard: mode != .reset, reset: mode == .reset) }
  private func process(_ part: SrvReq) {
    if let ex { ex.receiveRequest(part, batched: readBatch) }
    else if let local {
      if case .end = part {
        local.reqDone = true
        local.isConnect ? beginConnect(local) : finishLocal(local)
      }
    } else if case .head(let h) = part { startEx(h) }
  }
  private func startEx(_ h: ReqHead) {
    guard conn?.permitsExchange == true else { return closeClient() }
    switch mode {
    case .forwardProxy:
      if h.method == .CONNECT {
        guard let t = ReqTarget(authorityForm: h.uri) else { return replyLocal(h, .badRequest, L10n.format("proxyFailure.unsupportedRequest", "CONNECT", h.uri)) }
        guard conn?.admitLocal() == true else { return closeClient() }
        conn?.bindShaping(host: t.host, port: t.port)
        local = Local(h, t, true)
        return updateRead()
      }
      if let pem = env.configuration.rootCertificatePEM, CertificateDownload.matches(h.uri) {
        return replyLocal(h, .ok, pem, type: CertificateDownload.contentType, extra: [("Content-Disposition", "attachment; filename=\"\(CertificateDownload.fileName)\"")])
      }
      guard let t = ReqTarget(absoluteForm: h.uri) else {
        let root = h.uri.hasPrefix("/")
        return replyLocal(h, root ? .ok : .badRequest, root ? L10n.format("proxyFailure.proxyRunning", env.configuration.productName) : L10n.format("proxyFailure.unsupportedRequest", h.method.rawValue, h.uri))
      }
      startProxied(h, t, "http")
    case .mitm(let host, let port):
      guard h.uri.hasPrefix("/") else { return replyLocal(h, .badRequest, L10n.format("proxyFailure.unsupportedRequest", h.method.rawValue, h.uri)) }
      startProxied(h, ReqTarget(host: host, port: port, originForm: h.uri, defaultPort: 443), "https")
    }
  }
  private func startProxied(_ h: ReqHead, _ t: ReqTarget, _ sc: String) {
    guard let conn else { return }
    ex = HTTPExchange(h, t, sc, self, conn, .init(downstreamRequest: WireVer(h.version)), batch: readBatch)
    ex?.execute()
    updateRead()
  }
  private func replyLocal(_ h: ReqHead, _ st: Status, _ body: String, type: String = "text/plain; charset=utf-8", extra: [(String, String)] = []) {
    guard conn?.admitLocal() == true else { return closeClient() }
    let e = Local(h, nil)
    local = e
    writeLocal(st, body, e, type: type, extra: extra)
    updateRead()
  }
  private func writeLocal(_ st: Status, _ body: String, _ e: Local, type: String = "text/plain; charset=utf-8", extra: [(String, String)] = []) {
    guard let ctx else { return }
    let bs = Buf(string: body)
    var hs = Hdrs([("Content-Type", type)] + extra + [("Content-Length", String(bs.len))])
    if !e.ka { hs.add("Connection", "close") } else if e.head.version == .http1_0 { hs.add("Connection", "keep-alive") }
    ctx.write(wrapOutboundOut(.head(.init(version: e.head.version == .http1_0 ? .http1_0 : .http1_1, status: st, headers: hs))), promise: nil)
    if e.head.method != .HEAD { ctx.write(wrapOutboundOut(.body(.byteBuffer(bs))), promise: nil) }
    (e.lastWr, e.resDone) = (ctx.writeAndFlush(wrapOutboundOut(.end(nil))), true)
    finishLocal(e)
  }
  private func localFail(_ e: Local, _ st: Status = .badGateway, _ msg: String) { writeLocal(st, FailText.page(env.configuration.productName, msg), e) }
  private func finishLocal(_ e: Local) {
    guard local === e, e.reqDone, e.resDone else { return }
    local = nil
    let c = conn
    e.lastWr?.onLoop { _ in c?.finishLocal() }
    finish(keepAlive: e.ka, after: e.lastWr, discardUpload: false)
  }
  func finish(keepAlive: Bool, after write: Future<Void>?, discardUpload: Bool) {
    (ex, exRead) = (nil, true)
    if discardUpload || !keepAlive { return closeClient(after: write, discard: discardUpload) }
    while !closing, ex?.reqDone != true, local?.reqDone != true, let e = q.popFirst() {
      qBytes -= e.n
      conn?.releasePendingBytes(e.n)
      process(e.part)
    }
    updateRead()
  }
  private func closeClient(after wr: Future<Void>? = nil, discard: Bool = false, reset: Bool = false) {
    guard let ctx else { return }
    (closing, discIn) = (true, discIn || discard)
    clearQ()
    updateRead()
    if reset { RuleConnectionClose.reset(ctx.channel) }
    else if discard { (wr ?? ctx.loop.ok).onLoop { _ in
      ctx.close(mode: .output, promise: nil)
      _ = ctx.loop.after(Self.discardUploadTimeout) { ctx.closeNow() }
    } } else if let wr { wr.onLoop { _ in ctx.closeNow() } } else { ctx.closeNow() }
  }
  private func pushQ(_ part: SrvReq) {
    guard let conn else { return }
    let n: Int = switch part {
    case .head(let h): clampedAdd(1 + h.uri.utf8.count + h.method.rawValue.utf8.count, h.headers.estimatedBytes)
    case .body(let b): b.len
    case .end(let f): clampedAdd(1, f?.estimatedBytes ?? 0)
    }
    if case .body(let b) = part, b.len == 0 { return }
    guard n <= conn.limits.pendingBytesPerExchange - qBytes, conn.reservePendingBytes(n) else {
      closing = true
      clearQ()
      conn.close(error: TxError.pendingBytesExceeded)
      return ctx?.closeNow() ?? ()
    }
    qBytes += n
    let item: SrvReq = if case .body(let b) = part { .body(b.copy) } else { part }
    q.append((item, n))
  }
  private func clearQ() {
    q.removeAll()
    conn?.releasePendingBytes(qBytes)
    qBytes = 0
  }
  private func updateRead() {
    let on = discIn || (!closing && q.isEmpty && exRead)
    guard let ch = ctx?.channel, cliRead != on else { return }
    cliRead = on
    ch.applyRead(on, readOnEnable: false)
  }
  private func recordConnectFail(_ t: ReqTarget, _ reason: String, _ prov: Prov, _ anns: [FlowAnn] = []) {
    guard let store = env.recording.activeStore else { return }
    let id = TunnelRecorder.recordFailure(store: store, host: t.host, port: t.port, client: conn?.knownClient, reason: reason, note: nil, provenance: prov, annotations: anns)
    conn?.onClient { app in store.update(id) { $0.client = app } }
  }
  private func beginConnect(_ e: Local) {
    guard let ctx, let t = e.target else { return }
    closing = true
    updateRead()
    let host = t.host.lwr, adm: TrafficAdmission = if let pol = env.traffic?.current(), pol.affectsExchanges { pol.admission(connectHost: host, port: t.port) } else { .unchanged }
    if case .block(let id) = adm.action {
      let msg = FailText.blocked(t.authority)
      if adm.records { recordConnectFail(t, msg, Prov(tools: .init(blockedByEntry: id))) }
      return localFail(e, .forbidden, msg)
    }
    let dec = adm.appliesRules && env.configuration.decryption.shouldDecrypt(host) && !env.passthrough.contains(host)
    guard adm.appliesRules, let rules = env.rules, let snap = rules.activeAtConnect(), let conn else { return dec ? intercept(e, host, t.port, ctx) : openTunnel(e, t, ctx, adm.records) }
    let eval = { [self] in
      guard local === e, let ctx = self.ctx else { return }
      let facts = ExchangeFacts(clientIP: conn.clientIP, app: conn.knownClient.map(ExchangeFacts.AppLookup.known) ?? .unknown, requestStartedAt: Date())
      let d = RuleEvaluator.connect(target: .init(scheme: "https", host: t.host, port: t.port, method: "CONNECT", pathAndQuery: ""), snapshot: snap, tool: dec ? .decrypt : .tunnel, hits: rules.hits, facts: facts, cache: rules.patternCache)
      let rec: (Prov, [FlowAnn])? = d.matches.hasRecords || !d.annotations.isEmpty ? (Prov(ruleMatches: d.matches.hasRecords ? d.matches : nil), d.annotations) : nil
      switch d.disposition {
      case .proceed where dec: intercept(e, host, t.port, ctx)
      case .proceed, .noDecrypt: openTunnel(e, t, ctx, adm.records, rec)
      case .close(let mode, let rid):
        if adm.records { recordConnectFail(t, FailText.ruleClosed(snap.rules.first { $0.id == rid }?.name ?? rid.uuidString), rec?.0 ?? Prov(), d.annotations) }
        local = nil
        conn.finishLocal()
        closeConnection(mode)
      }
    }
    if snap.requirements.connectClientApp { conn.whenForwardingAllowed(eval) } else { eval() }
  }
  private func intercept(_ e: Local, _ host: String, _ port: Int, _ ctx: Ctx) {
    let ch = ctx.channel, tlsCtx: NIOSSLContext
    do { tlsCtx = try env.tls.serverContext(for: host) } catch { return localFail(e, .badGateway, L10n.format("proxyFailure.certIssueFailed", host, "\(error)")) }
    local = nil
    let sess = InterceptedConnect(host: host, port: port, environment: env, connector: connector, tlsContext: tlsCtx, clientLookup: conn!.clientLookup, inheritedConnection: conn, factory: factory)
    do { try replaceHTTP(ctx, sess.firstHandler) } catch { return ch.closeNow() }
    sess.start(on: ch)
    conn?.finishLocal()
    ch.setAutoRead(true)
  }
  private func openTunnel(_ e: Local, _ t: ReqTarget, _ ctx: Ctx, _ records: Bool = true, _ rules: (Prov, [FlowAnn])? = nil) {
    let rec = (records ? env.recording.activeStore : nil).map { TunnelRecorder(store: $0, host: t.host, port: t.port, client: conn?.knownClient, eventLoop: ctx.loop, holdPublication: rules != nil) }
    if let rules { rec?.apply(rules.1, rules.0) }
    if let rec { conn?.onClient(rec.setClient) }
    let fut = factory?(t.host, t.port, ctx.loop) ?? connector.connect(host: t.host, port: t.port, on: ctx.loop)
    (conn?.retainTransportWork(fut) ?? fut).onLoop { [self] res in
      guard case .success(let up) = res else {
        let r = Dialer.describe(res.err!)
        rec?.finish(r)
        if local === e { localFail(e, .badGateway, FailText.unreachable(t.authority, r)) }
        return
      }
      guard local === e, let ctx = self.ctx else {
        up.closeNow()
        return rec?.finish(L10n.string("proxyFailure.clientDisconnected")) ?? ()
      }
      local = nil
      do { try GlueHandler.joinTunnel(client: ctx.channel, upstream: up, recorder: rec) { try replaceHTTP(ctx, $0) } } catch {
        rec?.finish(Dialer.describe(error))
        up.closeNow()
        ctx.closeNow()
      }
    }
  }
  private static func stripHTTP1<H: HTTP1FramingHead, E: RemHandler, D: RemHandler>(_ ch: Channel, _ head: H.Type, _ enc: E.Type, _ dec: D.Type, add: ChannelHandler, beforeAdd: (() -> Void)? = nil, removeExtra: (SyncPipe) throws -> Void) throws {
    let p = ch.sync, e = try p.handler(type: enc), d = try p.handler(type: dec)
    if let fr = try? p.handler(type: HTTP1Framer<H>.self) { p.rm(fr) }
    p.rm(e)
    beforeAdd?()
    try p.addHandler(add)
    try removeExtra(p)
    try DeferredInactiveHandler.removeDecoder(d, from: p, on: ch.loop)
  }
  private func replaceHTTP(_ ctx: Ctx, _ h: ChannelHandler) throws {
    try Self.stripHTTP1(ctx.channel, ResHead.self, HTTPResponseEncoder.self, ByteToMessageHandler<HTTPRequestDecoder>.self, add: h, beforeAdd: { ctx.writeAndFlush(NIOAny(Buf(string: Self.connectEstablished)), promise: nil) }) { $0.rm(ctx) }
  }
  func upgrade(lease: UpLease, observation: WSHandle?) {
    guard let ctx, let up = lease.detachForUpgrade() else {
      observation?.relayFailed()
      lease.cancel(error: nil)
      return closeClient()
    }
    conn?.retainTransport(up)
    (ex, closing) = (nil, true)
    let ch = ctx.channel, (cg, ug) = GlueHandler.makePair()
    if let o = observation {
      (cg.onObservedRead, ug.onObservedRead) = ({ o.offer($0, direction: .clientToServer) }, { o.offer($0, direction: .serverToClient) })
      (cg.onClose, ug.onClose) = ({ o.transportEnded(direction: .clientToServer) }, { o.transportEnded(direction: .serverToClient) })
    }
    do {
      try Self.stripHTTP1(up, ReqHead.self, HTTPRequestEncoder.self, ByteToMessageHandler<HTTPResponseDecoder>.self, add: ug) { $0.rm(try $0.handler(type: H1Upstream.self)) }
      try Self.stripHTTP1(ch, ResHead.self, HTTPResponseEncoder.self, ByteToMessageHandler<HTTPRequestDecoder>.self, add: cg) { $0.rm(ctx) }
    } catch {
      observation?.relayFailed()
      ch.closeNow()
      return up.closeNow()
    }
    ch.setAutoRead(up.isWritable)
    up.setAutoRead(ch.isWritable)
  }
}
enum PinEvidence: Sendable, Equatable { case certificateRejected, interrupted, unrelated }
final class PinTracker: Sendable {
  private let window: TimeInterval, cap: Int, map = PLock<[String: TimeInterval]>(initialState: [:])
  init(window: TimeInterval = 30, capacity: Int = 1024) { (self.window, cap) = (max(0, window), max(1, capacity)) }
  func recordFailure(host: String, evidence: PinEvidence, now: TimeInterval) -> Bool {
    let h = HostPattern.normalize(host)
    guard !h.isEmpty else { return false }
    return map.withLock { m in
      m = m.filter { now >= $0.value && now - $0.value <= window }
      if evidence != .interrupted {
        m.pop(h)
        return evidence == .certificateRejected
      }
      if m.pop(h) != nil { return true }
      if m.count >= cap, let old = m.min(by: { $0.value < $1.value })?.key { m.pop(old) }
      m[h] = now
      return false
    }
  }
  func recordSuccess(host: String) { _ = map.withLock { $0.pop(HostPattern.normalize(host)) } }
}
struct FlowConnInfo {
  var clientIP: String? = nil, remoteIP: String? = nil, downstreamTLSVersion: String? = nil, upstreamTLSVersion: String? = nil, upstreamCertificate: CertificateSummary? = nil
  var isEmpty: Bool { clientIP == nil && remoteIP == nil && downstreamTLSVersion == nil && upstreamTLSVersion == nil && upstreamCertificate == nil }
}
enum ConnInfo {
  private final class Memo: InHandler {
    typealias InboundIn = NIOAny
    let tls: String?, cert: CertificateSummary?
    init(_ t: String?, _ c: CertificateSummary?) { (tls, cert) = (t, c) }
  }
  private static let certCache = LRUCache<[UInt8], CertificateSummary>(capacity: 256)
  static func peerIP(of ch: Channel) -> String? { ch.remoteAddress?.ipAddress }
  static func tlsVersion(of ch: Channel) -> String? {
    guard ch.loop.inEventLoop, let v = (try? ch.sync.nioSSL_tlsVersion()) ?? nil else { return nil }
    return [TLSVersion.tlsv1: "TLS 1.0", .tlsv11: "TLS 1.1", .tlsv12: "TLS 1.2", .tlsv13: "TLS 1.3"][v]
  }
  static func upstream(of lease: UpLease) -> FlowConnInfo {
    let conn = lease.channel.parent ?? lease.channel
    var info = FlowConnInfo(remoteIP: peerIP(of: conn))
    guard conn.loop.inEventLoop else { return info }
    if let m = try? conn.sync.handler(type: Memo.self) {
      (info.upstreamTLSVersion, info.upstreamCertificate) = (m.tls, m.cert)
      return info
    }
    (info.upstreamTLSVersion, info.upstreamCertificate) = (tlsVersion(of: conn), peerCert(of: conn))
    try? conn.sync.addHandler(Memo(info.upstreamTLSVersion, info.upstreamCertificate))
    return info
  }
  static func peerCert(of conn: Channel) -> CertificateSummary? {
    guard let cert = (try? conn.sync.nioSSL_peerCertificate()) ?? nil, let der = try? cert.toDERBytes() else { return nil }
    let fp = Array(SHA256.hash(data: der))
    return certCache.get(fp) ?? (try? PeerCertificateInfo(der: der)).map { certCache.insertIfAbsent($0, for: fp) }
  }
}
final class TLSInterception: Sendable {
  static let alpn = ["h2", "http/1.1"], upgradeALPN = ["http/1.1"]
  let pinningFailures = PinTracker()
  private struct UpKey: Hashable { let vh: Bool, pol: UpPolicy }
  private let ca: CertificateAuthority, alpnList: [String], srvCache: LRUCache<String, NIOSSLContext>
  private let upCache = PLock<(roots: NIOSSLTrustRoots, map: [UpKey: NIOSSLContext])?>(initialState: nil)
  init(certificateAuthority: CertificateAuthority, capacity: Int = 1000, applicationProtocols: [String] = TLSInterception.alpn) { (ca, alpnList, srvCache) = (certificateAuthority, applicationProtocols, LRUCache(capacity: capacity)) }
  func serverContext(for host: String) throws -> NIOSSLContext {
    if let hit = srvCache.get(host) { return hit }
    let leaf = try ca.leaf(for: host)
    var cfg = TLSConfiguration.makeServerConfiguration(certificateChain: [.certificate(try NIOSSLCertificate(bytes: leaf.certificateDER, format: .der))], privateKey: .privateKey(try NIOSSLPrivateKey(bytes: leaf.privateKeyDER, format: .der)))
    cfg.applicationProtocols = alpnList
    return srvCache.insertIfAbsent(try NIOSSLContext(configuration: cfg), for: host)
  }
  func upstreamHandler(host: String, trustRoots: NIOSSLTrustRoots, tunneled: Bool, policy: UpPolicy = .automatic) throws -> NIOSSLClientHandler {
    let ip = Self.isIPLiteral(host)
    if ip && tunneled { return try NIOSSLClientHandler(context: upCtx(trustRoots, false, policy), serverHostname: nil, customVerificationCallbackWithMetadata: Self.verifier(forIP: host, trustRoots: trustRoots)) }
    return try NIOSSLClientHandler(context: upCtx(trustRoots, true, policy), serverHostname: ip ? nil : host)
  }
  private func upCtx(_ roots: NIOSSLTrustRoots, _ vh: Bool, _ pol: UpPolicy) throws -> NIOSSLContext {
    let k = UpKey(vh: vh, pol: pol)
    if let hit = upCache.withLock({ $0?.roots == roots ? $0?.map[k] : nil }) { return hit }
    var cfg = TLSConfiguration.makeClientConfiguration()
    (cfg.trustRoots, cfg.certificateVerification, cfg.applicationProtocols) = (roots, vh ? .fullVerification : .noHostnameVerification, pol == .automatic ? alpnList : Self.upgradeALPN)
    let ctx = try NIOSSLContext(configuration: cfg)
    upCache.withLock { c in
      if c?.roots != roots { c = (roots, [:]) }
      c?.map[k] = ctx
    }
    return ctx
  }
  static func verifier(forIP ip: String, trustRoots: NIOSSLTrustRoots) -> NIOSSLCustomVerificationCallbackWithMetadata {
    { certs, p in
      guard let chain = try? certs.map({ try $0.toDERBytes() }), !chain.isEmpty, let anchors: [[UInt8]]? = try? { switch trustRoots {
      case .default: nil
      case .certificates(let rs): try rs.map { try $0.toDERBytes() }
      case .file(let path): try NIOSSLCertificate.fromPEMFile(path).map { try $0.toDERBytes() }
      } }() else { return p.succeed(.failed) }
      DispatchQueue.global(qos: .userInitiated).async {
        let mk: ([[UInt8]]) -> [SecCertificate]? = { ds in { $0.count == ds.count ? $0 : nil }(ds.compactMap { SecCertificateCreateWithData(nil, Data($0) as CFData) }) }
        var trust: SecTrust?
        let ok = mk(chain).map { peer in
          guard SecTrustCreateWithCertificates(peer as CFArray, SecPolicyCreateSSL(true, ip as CFString), &trust) == errSecSuccess, let trust else { return false }
          if let anchors { guard let roots = mk(anchors), SecTrustSetAnchorCertificates(trust, roots as CFArray) == errSecSuccess, SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess else { return false } }
          return SecTrustEvaluateWithError(trust, nil)
        } == true
        p.succeed(ok ? .certificateVerified(VerificationMetadata(nil)) : .failed)
      }
    }
  }
  static func isIPLiteral(_ host: String) -> Bool { IPBytes.parseMapped(host) != nil }
  static func pinningEvidence(for error: Error?, hasClientHello: Bool) -> PinEvidence {
    guard hasClientHello else { return .unrelated }
    guard let error else { return .interrupted }
    switch error {
    case NIOSSLError.uncleanShutdown, ChannelError.eof: return .interrupted
    case NIOSSLError.handshakeFailed(.sslError(let stack)):
      if stack == [.eofDuringHandshake] { return .interrupted }
      let rs = Set(stack.flatMap { $0.description.split { !$0.isLetter && !$0.isNumber && $0 != "_" }.map(String.init) })
      let alerts: Set<String> = [
        "TLSV1_ALERT_UNKNOWN_CA", "SSLV3_ALERT_BAD_CERTIFICATE", "SSLV3_ALERT_CERTIFICATE_UNKNOWN",
        "SSLV3_ALERT_CERTIFICATE_EXPIRED", "SSLV3_ALERT_CERTIFICATE_REVOKED", "SSLV3_ALERT_UNSUPPORTED_CERTIFICATE",
      ]
      return rs.contains("CERTIFICATE_VERIFY_FAILED") || rs.isDisjoint(with: alerts) ? .unrelated : .certificateRejected
    default: return .unrelated
    }
  }
  static func certificateFailureReason(_ error: Error) -> String? {
    if (error as? NIOSSLExtraError) == .failedToValidateHostname { return L10n.string("proxyFailure.certHostMismatch") }
    if case NIOSSLError.handshakeFailed(.sslError(let s)) = error, s.contains(where: { "\($0)".contains("CERTIFICATE_VERIFY_FAILED") }) { return L10n.string("proxyFailure.certUntrusted") }
    return nil
  }
}
struct TLSHandshakeTimeout: Error {}
final class InterceptedConnect {
  private final class HandshakeMonitor: InHandler, RemHandler {
    typealias InboundIn = Buf
    private var cb: ((Bool, Error?) -> Void)?
    init(_ cb: @escaping (Bool, Error?) -> Void) { self.cb = cb }
    func userInboundEventTriggered(context: Ctx, event: Any) {
      if case TLSUserEvent.handshakeCompleted = event { cb.pop()?(true, nil) }
      context.fireUserInboundEventTriggered(event)
    }
    func errorCaught(context: Ctx, error: Error) {
      cb.pop()?(false, error)
      context.fireErrorCaught(error)
    }
    func channelInactive(context: Ctx) {
      cb.pop()?(false, nil)
      context.fireChannelInactive()
    }
  }
  private final class Sniffer: InHandler, RemHandler {
    typealias InboundIn = Buf
    typealias InboundOut = Buf
    var onFirstBytes: ((Bool) -> Void)?, onClose: (() -> Void)?
    private(set) var hasClientHello = false
    private var ctx: Ctx?, buf: Buf?, pass = false, done = false, obs = 0, rem = 0, hdr: [UInt8] = [], hs: [UInt8] = [], hsLen: Int?
    func handlerAdded(context: Ctx) { ctx = context }
    func handlerRemoved(context: Ctx) { (ctx, onFirstBytes, onClose) = (nil, nil, nil) }
    func channelRead(context: Ctx, data: NIOAny) {
      var b = unwrapInboundIn(data)
      if pass {
        if !done { observe(b) }
        return context.fireChannelRead(data)
      }
      if buf != nil { return _ = buf!.writeBuffer(&b) }
      guard let first = b.view.first else { return }
      buf = b
      onFirstBytes.pop()?(first == 0x16)
    }
    func channelInactive(context: Ctx) {
      onClose.pop()?()
      context.fireChannelInactive()
    }
    func errorCaught(context: Ctx, error: Error) { if pass { context.fireErrorCaught(error) } else { context.closeNow() } }
    func handOver(_ handlers: [ChannelHandler], tls: Bool = false) throws {
      guard let ctx else { throw ChannelError.ioOnClosedChannel }
      if tls { (pass, onClose) = (true, nil) }
      try ctx.channel.sync.addHandlers(handlers, position: .after(self))
      if let b = buf.pop() {
        if tls { observe(b) }
        ctx.fireChannelRead(wrapInboundOut(b))
        ctx.fireChannelReadComplete()
      }
      if !tls { ctx.channel.sync.rm(ctx) }
    }
    private func observe(_ buf: Buf) {
      func finish(_ ok: Bool = false) { (hasClientHello, done, hdr, hs) = (ok, true, [], []) }
      for b in buf.view {
        obs += 1
        guard obs <= 131_072 else { return finish() }
        if rem == 0 {
          hdr.append(b)
          if hdr.count == 5 {
            let n = Int(hdr[3]) << 8 | Int(hdr[4])
            guard hdr[0] == 0x16, hdr[1] == 0x03, (1...3).contains(hdr[2]), (1...16384).contains(n) else { return finish() }
            (rem, hdr) = (n, [])
          }
          continue
        }
        if hs.count < (hsLen ?? 4) {
          hs.append(b)
          if hs.count == 4 {
            let n = Int(hs[1]) << 16 | Int(hs[2]) << 8 | Int(hs[3])
            guard hs[0] == 0x01, (41...65536).contains(n) else { return finish() }
            hsLen = n + 4
          }
        }
        rem -= 1
        if rem == 0, hs.count == hsLen {
          let n = hs.count
          func u16(_ i: Int) -> Int { Int(hs[i]) << 8 | Int(hs[i + 1]) }
          guard n >= 45, hs[4] == 0x03, (1...3).contains(hs[5]), hs[38] <= 32 else { return finish() }
          var i = 39 + Int(hs[38])
          guard i + 2 <= n else { return finish() }
          let cLen = u16(i)
          guard cLen >= 2, cLen.isMultiple(of: 2), i + 2 + cLen < n, hs[i + 2 + cLen] > 0 else { return finish() }
          i += 3 + cLen + Int(hs[i + 2 + cLen])
          if i == n { return finish(true) }
          guard i + 2 <= n, i + 2 + u16(i) == n else { return finish() }
          i += 2
          while i + 4 <= n { i += 4 + u16(i + 2) }
          return finish(i == n)
        }
      }
    }
  }
  private let host: String, port: Int, env: ProxyEnv, connector: Dialer, tlsCtx: NIOSSLContext
  private let lookup: Future<ClientApp?>, inherited: ClientConn?, factory: UpstreamFactory?, sniffer = Sniffer()
  private var ch: Channel?, timer: Scheduled<Void>?, tlsAtt = false, settled = false
  init(host: String, port: Int, environment: ProxyEnv, connector: Dialer, tlsContext: NIOSSLContext, clientLookup: Future<ClientApp?>, inheritedConnection: ClientConn? = nil, factory: UpstreamFactory? = nil) {
    (self.host, self.port, env, self.connector, tlsCtx, lookup, inherited, self.factory) = (host, port, environment, connector, tlsContext, clientLookup, inheritedConnection, factory)
  }
  var firstHandler: ChannelHandler { sniffer }
  func start(on ch: Channel) {
    self.ch = ch
    (sniffer.onFirstBytes, sniffer.onClose) = ({ [self] in $0 ? startIntercept() : relayUntouched() }, { [self] in settle(clearPin: true) })
    timer = ch.loop.after(env.configuration.connectTimeout) { [self] in
      timer = nil
      guard !settled else { return }
      settle(clearPin: true)
      if tlsAtt { recordFail(L10n.string("proxyFailure.tlsHandshakeTimeout"), nil) }
      self.ch?.closeNow()
    }
  }
  private func settle(clearPin: Bool = false) {
    settled = true
    timer.stop()
    if clearPin { env.tls.pinningFailures.recordSuccess(host: host) }
  }
  private func startIntercept() {
    tlsAtt = true
    guard let ch else { return }
    let conn = inherited ?? ClientConn(channel: ch, environment: env, clientLookup: lookup)
    let mon = HandshakeMonitor { [self] ok, err in
      guard !settled else { return }
      if ok {
        conn.downstreamTLSVersion = ConnInfo.tlsVersion(of: ch)
        settle(clearPin: true)
      } else { handshakeFail(err) }
    }
    let own = Bound(conn, eventLoop: ch.loop), target = ReqTarget(host: host, port: port, originForm: "", defaultPort: 443)
    HTTP2Pipeline.installNegotiation(on: ch) { sel, ch in
      sel == .http2 ? HTTP2Pipeline.installServer(on: ch, connection: own.value, authority: target) : ch.loop.done {
        try ProxyHandler.installHTTP1(on: ch, mode: .mitm(host: target.host, port: target.port), env: own.value.env, lookup: own.value.clientLookup, conn: own.value)
      }
    }.onLoop { [self] inst in
      do {
        _ = try inst.get()
        try sniffer.handOver([NIOSSLServerHandler(context: tlsCtx), mon], tls: true)
      } catch {
        settle()
        ch.closeNow()
      }
    }
  }
  private func handshakeFail(_ err: Error?) {
    settle()
    let cfg = env.configuration, ev = TLSInterception.pinningEvidence(for: err, hasClientHello: sniffer.hasClientHello)
    let ok = cfg.autoPassthroughOnHandshakeFailure && env.tls.pinningFailures.recordFailure(host: host, evidence: ev, now: ProcessInfo.processInfo.systemUptime)
    if ok { env.passthrough.insert(host) }
    if !cfg.autoPassthroughOnHandshakeFailure { env.tls.pinningFailures.recordSuccess(host: host) }
    recordFail(L10n.string("proxyFailure.tlsHandshakeFailed"), cfg.autoPassthroughOnHandshakeFailure ? (ok ? L10n.string("proxyFailure.autoPassthroughNote") : nil) : L10n.format("proxyFailure.rootNotTrusted", cfg.productName))
  }
  private func recordFail(_ reason: String, _ note: String?) {
    guard let store = env.recording.activeStore else { return }
    let id = TunnelRecorder.recordFailure(store: store, host: host, port: port, client: nil, reason: reason, note: note)
    lookup.onLoopSuccess { app in if let app { store.update(id) { $0.client = app } } }
  }
  private func relayUntouched() {
    settle(clearPin: true)
    guard let ch else { return }
    ch.setAutoRead(false)
    let rec = env.recording.activeStore.map { TunnelRecorder(store: $0, host: host, port: port, client: nil, eventLoop: ch.loop) }
    if let rec { lookup.onLoopSuccess { app in if let app { rec.setClient(app) } } }
    let fut = factory?(host, port, ch.loop) ?? connector.connect(host: host, port: port, on: ch.loop)
    (inherited ?? ClientConn(channel: ch, environment: env, clientLookup: lookup)).retainTransportWork(fut).onLoop { [self] r in
      guard case .success(let up) = r else {
        if let e = r.err { rec?.finish(Dialer.describe(e)) }
        return ch.closeNow()
      }
      guard ch.isActive else {
        up.closeNow()
        return rec?.finish(L10n.string("proxyFailure.clientDisconnected")) ?? ()
      }
      do { try GlueHandler.joinTunnel(client: ch, upstream: up, recorder: rec) { try sniffer.handOver([$0]) } } catch {
        rec?.finish(Dialer.describe(error))
        up.closeNow()
        ch.closeNow()
      }
    }
  }
}
