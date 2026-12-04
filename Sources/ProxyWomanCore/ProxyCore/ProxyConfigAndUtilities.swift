import Atomics
import Darwin
import Foundation
import Localization
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import os

typealias ObjID = ObjectIdentifier
typealias InHandler = ChannelInboundHandler
typealias RemHandler = RemovableChannelHandler
typealias MVal = HTTPMutationValidator
typealias Status = HTTPResponseStatus
typealias PLock<T> = OSAllocatedUnfairLock<T>
typealias Ctx = ChannelHandlerContext
typealias EL = EventLoop
typealias Future<T> = EventLoopFuture<T>
typealias Promise<T> = EventLoopPromise<T>
typealias Buf = ByteBuffer
typealias Hdrs = HTTPHeaders
typealias HFld = HeaderField
typealias ReqHead = HTTPRequestHead
typealias ResHead = HTTPResponseHead
typealias MHead = HTTPMessageHead
typealias CliReq = HTTPClientRequestPart
typealias CliRes = HTTPClientResponsePart
typealias SrvReq = HTTPServerRequestPart
typealias SrvRes = HTTPServerResponsePart
typealias WireVer = HTTPWireVersion
typealias PDir = HTTPMessageDirection
typealias BodySrc = ExactBodySource
typealias FSErr = OwnedFileError
typealias PxLim = RulesLimits
typealias Prov = FlowProvenance
typealias WSR = WebSocketReservation
typealias Waiter<T> = CheckedContinuation<T, Never>
typealias SyncPipe = ChannelPipeline.SynchronousOperations
typealias OFRes = OwnedFileReservation
typealias OFB = OwnedFileBudgets
typealias PatCache = PatternCache
typealias ROut = RuleOutcome
typealias Bound<T> = NIOLoopBound<T>
typealias Sched = Scheduled<Void>
typealias PxFM = FileManager
typealias FlowAnn = FlowAnnotation
typealias BPCoord = BreakpointCoordinator
typealias BodyRT = BreakpointBodyRuntime
typealias BPTicket = BreakpointTicket
protocol Cancelable { func cancel() }
extension OwnedFileLease: Cancelable {}
extension Scheduled: Cancelable {}
extension Task: Cancelable {}
extension Optional where Wrapped: Cancelable { mutating func stop() { pop()?.cancel() } }
extension Result where Success: Cancelable { func cancelSuccess() { if case .success(let v) = self { v.cancel() } } }
extension Result { var err: Failure? { if case .failure(let e) = self { e } else { nil } } }
enum OwnedBodyData: Cancelable {
  case bytes(Data), file(OwnedFileLease)
  var size: Int64 { if case .file(let l) = self { l.size } else if case .bytes(let d) = self { Int64(d.count) } else { 0 } }
  func cancel() { if case .file(let l) = self { l.cancel() } }
}
func oid(_ o: AnyObject) -> ObjID { ObjID(o) }
func clampedAdd(_ a: Int, _ b: Int) -> Int { a.addingReportingOverflow(b).overflow ? .max : a + b }
func waitDrain<S: Sendable>(_ lock: PLock<S>, _ check: @Sendable (inout S, Waiter<Void>) -> Bool) async {
  await withCheckedContinuation { c in if lock.withLock({ check(&$0, c) }) { c.resume() } }
}
extension OSAllocatedUnfairLock where State: Sendable {
  func swap(_ v: State) -> State { withLock { s in
    defer { s = v }
    return s
  } }
}
extension Optional { mutating func pop() -> Wrapped? {
  defer { self = nil }
  return self
} }
extension Array { mutating func popAll() -> [Element] {
  defer { removeAll() }
  return self
} }
extension Dictionary { @discardableResult mutating func pop(_ k: Key) -> Value? { removeValue(forKey: k) } }
extension EventLoop {
  var ok: Future<Void> { makeSucceededVoidFuture() }
  func fail<T>(_ e: Error) -> Future<T> { makeFailedFuture(e) }
  func done<T: Sendable>(_ f: () throws -> T) -> Future<T> { makeCompletedFuture(withResultOf: f) }
  func after(_ d: TimeAmount, _ f: @escaping () -> Void) -> Scheduled<Void> { assumeIsolated().scheduleTask(in: d, f) }
  func after<O: AnyObject>(_ d: TimeAmount, _ o: O, _ f: @escaping (O) -> Void) -> Scheduled<Void> { assumeIsolated().scheduleTask(in: d) { [weak o] in if let o { f(o) } } }
  func at<O: AnyObject>(_ dl: NIODeadline, _ o: O, _ f: @escaping (O) -> Void) -> Scheduled<Void> { assumeIsolated().scheduleTask(deadline: dl) { [weak o] in if let o { f(o) } } }
  func onLoop(_ f: @escaping () -> Void) { assumeIsolated().execute(f) }
  func runTask<T: Sendable>(_ work: @escaping @Sendable () async throws -> T, _ done: @escaping (Result<T, Error>) -> Void) -> Task<Void, Never> {
    let p = makePromise(of: T.self), t = p.completeWithTask { try await work() }
    p.futureResult.onLoop(done)
    return t
  }
}
extension EventLoopFuture {
  func onLoop(_ f: @escaping (Result<Value, Error>) -> Void) { assumeIsolated().whenComplete(f) }
  func onLoop<O: AnyObject>(_ o: O, _ f: @escaping (O, Result<Value, Error>) -> Void) { assumeIsolated().whenComplete { [weak o] r in if let o { f(o, r) } } }
  func onLoopSuccess(_ f: @escaping (Value) -> Void) { assumeIsolated().whenSuccess(f) }
  func onLoopSuccess<O: AnyObject>(_ o: O, _ f: @escaping (O, Value) -> Void) { assumeIsolated().whenSuccess { [weak o] v in if let o { f(o, v) } } }
}
extension Channel {
  var sync: SyncPipe { pipeline.syncOperations }
  var loop: EL { eventLoop }
  func closeNow() { close(promise: nil) }
  func applyRead(_ on: Bool, readOnEnable: Bool = true) {
    setAutoRead(on)
    if on && readOnEnable { read() }
  }
}
extension ChannelHandlerContext {
  var loop: EL { eventLoop }
  func closeNow() { close(promise: nil) }
}
extension ChannelPipeline.SynchronousOperations {
  func rm(_ h: RemHandler) { removeHandler(h, promise: nil) }
  func rm(_ c: Ctx) { removeHandler(context: c, promise: nil) }
}
extension ByteBuffer {
  var len: Int { readableBytes }
  var view: ByteBufferView { readableBytesView }
  var copy: Buf { Buf(bytes: readableBytesView) }
}
extension StringProtocol {
  var lwr: String { lowercased() }
  var trimmed: String { trimmingCharacters(in: .whitespaces) }
  func splitAll(_ sep: Character, max: Int = .max) -> [SubSequence] { split(separator: sep, maxSplits: max, omittingEmptySubsequences: false) }
}
extension String { var bracketedHost: String { contains(":") && !hasPrefix("[") ? "[\(self)]" : self } }
extension Duration { var nanoseconds: Int64 { components.seconds * 1_000_000_000 + components.attoseconds / 1_000_000_000 } }
extension UInt8 { var isToken: Bool { (48...57).contains(self) || (65...90).contains(self) || (97...122).contains(self) || "!#$%&'*+-.^_`|~".utf8.contains(self) } }
extension HTTPResponseStatus {
  var isInterim: Bool { (100..<200).contains(code) && self != .switchingProtocols }
  var hasEntityBody: Bool { !(100..<200).contains(code) && self != .noContent }
}
extension HTTPWireVersion {
  var http: HTTPVersion { self == .http2 ? .http2 : (self == .http1_0 ? .http1_0 : .http1_1) }
  init?(_ v: HTTPVersion) { if v == .http1_0 { self = .http1_0 } else if v == .http1_1 { self = .http1_1 } else if v == .http2 { self = .http2 } else { return nil } }
}
extension HTTPHeaders {
  init(fields: [HFld]) { self.init(fields.map { ($0.name, $0.value) }) }
  var fields: [HFld] { map { HFld(name: $0.name, value: $0.value) } }
  var hasTE: Bool { contains(name: "transfer-encoding") }
  var hasCL: Bool { contains(name: "content-length") }
  var clInt64: Int64? { first(name: "content-length").flatMap { Int64($0.trimmed) } }
  var isUpgrade: Bool { contains(name: "upgrade") && self[canonicalForm: "connection"].contains { $0.lwr == "upgrade" } }
  var estimatedBytes: Int { reduce(0) { clampedAdd(clampedAdd($0, 32 + $1.name.utf8.count), $1.value.utf8.count) } }
  mutating func set(_ k: String, _ v: String) { replaceOrAdd(name: k, value: v) }
  mutating func add(_ k: String, _ v: String) { add(name: k, value: v) }
  mutating func drop(_ names: String...) { names.forEach { remove(name: $0) } }
}
enum FailCode: String, Sendable, CaseIterable {
  case breakpointBodyTooLarge = "breakpoint.bodyTooLarge", breakpointBodyUnavailable = "breakpoint.bodyUnavailable"
  case breakpointCapacity = "breakpoint.capacity", breakpointTimeout = "breakpoint.timeout", breakpointCancelled = "breakpoint.cancelled"
  case upstreamUnreachable = "upstream.unreachable", upstreamTLSFailed = "upstream.tlsFailed"
  case pendingBytesExceeded = "request.pendingBytesExceeded", requestUntranslatable = "request.untranslatable"
  case responseUntranslatable = "response.untranslatable", serviceUnavailable = "proxy.serviceUnavailable", gatewayTimeout = "proxy.gatewayTimeout"
  case ruleRejected = "rule.rejected", ruleSelfTarget = "rule.selfTarget", ruleActionUnsupported = "rule.actionUnsupported"
  case ruleLocalAssetUnavailable = "rule.localAssetUnavailable", ruleClosed = "rule.closed", blockedByList = "traffic.blocked"
  case rewriteBodyTooLarge = "rewrite.bodyTooLarge", rewriteBodyTimeout = "rewrite.bodyTimeout", rewriteBodyUnavailable = "rewrite.bodyUnavailable"
  case peekBodyTimeout = "peek.bodyTimeout", peekBodyUnavailable = "peek.bodyUnavailable"
  case peekResponseBodyTimeout = "peek.responseBodyTimeout", peekResponseBodyUnavailable = "peek.responseBodyUnavailable"
}
enum FailText {
  static func key(_ c: FailCode, _ pre: String) -> String {
    let p = c.rawValue.split(separator: ".", maxSplits: 1)
    precondition(p.count == 2 && p[0] == pre)
    return "proxyLocalFailure.\(pre)\(p[1].prefix(1).uppercased())\(p[1].dropFirst())"
  }
  static func breakpoint(_ c: FailCode) -> String { L10n.string(key(c, "breakpoint")) }
  static func rewrite(_ c: FailCode, _ mib: Int) -> String { c == .rewriteBodyTooLarge ? L10n.format(key(c, "rewrite"), mib) : L10n.string(key(c, "rewrite")) }
  static func peek(_ c: FailCode) -> String { L10n.string(key(c, "peek")) }
  static func page(_ app: String, _ msg: String) -> String { L10n.format("proxyLocalFailure.page", app, msg) }
  static func unreachable(_ auth: String, _ r: String) -> String { L10n.format("proxyLocalFailure.unreachable", auth, r) }
  static func assetUnavailable() -> String { L10n.string("proxyLocalFailure.localAssetUnavailable") }
  static func blocked(_ a: String) -> String { L10n.format("proxyLocalFailure.blocked", a) }
  static func ruleClosed(_ name: String) -> String { L10n.format("proxyLocalFailure.ruleClosed", name) }
}
enum TxError: String, Error {
  case cancelled, closed, acquisitionTimedOut, capacityExceeded, pendingBytesExceeded
  var localizedMessage: String { L10n.string("proxyTransport.\(rawValue)") }
}
enum H2Error: Error {
  case unsupportedALPN(String), invalidAuthority, headerLimitExceeded, draining
  var localizedMessage: String {
    switch self {
    case .unsupportedALPN(let t): L10n.format("proxyHTTP2.unsupportedALPN", t)
    case .invalidAuthority: L10n.string("proxyHTTP2.invalidAuthority")
    case .headerLimitExceeded: L10n.string("proxyHTTP2.headerLimitExceeded")
    case .draining: L10n.string("proxyHTTP2.draining")
    }
  }
}
enum WireError: String, Error {
  case invalidHeader, invalidContentLength, unsupportedTransferCoding, requestLengthRequired, invalidFraming
  var localizedMessage: String { L10n.string("httpTranslation.\(rawValue)") }
}
final class LRUCache<K: Hashable & Sendable, V: Sendable>: Sendable {
  private let cap: Int, state = PLock(initialState: (map: [K: (v: V, tick: UInt64)](), tick: UInt64(0)))
  init(capacity: Int = 1000) { cap = max(1, capacity) }
  var count: Int { state.withLock { $0.map.count } }
  func get(_ key: K) -> V? {
    state.withLock { s in
      guard let e = s.map[key] else { return nil }
      s.tick += 1
      s.map[key] = (e.v, s.tick)
      return e.v
    }
  }
  func insertIfAbsent(_ value: V, for key: K) -> V {
    state.withLock { s in
      s.tick += 1
      if let e = s.map[key] {
        s.map[key] = (e.v, s.tick)
        return e.v
      }
      s.map[key] = (value, s.tick)
      if s.map.count > cap, let old = s.map.min(by: { $0.value.tick < $1.value.tick })?.key { s.map.pop(old) }
      return value
    }
  }
}
struct DecryptionPolicy: Sendable, Equatable, Codable {
  var enabled = true, excludedHosts: [String] = [], disabledExcludedHosts: [String] = []
  private enum CodingKeys: String, CodingKey { case enabled, excludedHosts, disabledExcludedHosts }
  init(enabled: Bool = true, excludedHosts: [String] = [], disabledExcludedHosts: [String] = []) {
    (self.enabled, self.excludedHosts, self.disabledExcludedHosts) = (enabled, excludedHosts, disabledExcludedHosts)
  }
  init(from dec: Decoder) throws {
    let c = try dec.container(keyedBy: CodingKeys.self)
    enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    excludedHosts = try c.decodeIfPresent([String].self, forKey: .excludedHosts) ?? []
    disabledExcludedHosts = try c.decodeIfPresent([String].self, forKey: .disabledExcludedHosts) ?? []
  }
  private func isDisabled(_ p: String) -> Bool { disabledExcludedHosts.contains { HostPattern.normalize($0) == HostPattern.normalize(p) } }
  func shouldDecrypt(_ host: String) -> Bool { enabled && !excludedHosts.contains { !isDisabled($0) && HostPattern.matches($0, host: host) } }
  func hasActiveExactExclusion(for host: String) -> Bool {
    let h = HostPattern.normalize(host)
    return !h.isEmpty && !h.contains("*") && excludedHosts.contains { HostPattern.normalize($0) == h && !isDisabled(h) }
  }
  mutating func enableDecryption(for host: String, passthrough: PassthroughRegistry) {
    enabled = true
    excludedHosts.removeAll { HostPattern.matches($0, host: host) }
    disabledExcludedHosts.removeAll { HostPattern.matches($0, host: host) }
    passthrough.remove(host)
  }
}
struct ProxyConfiguration: Sendable {
  var productName = "ProxyWoman", listenHost = "127.0.0.1"
  var acceptsLANConnections = false, autoPassthroughOnHandshakeFailure = false, recordingEnabled = true
  var rootCertificatePEM: String? = nil, port = 9090, portFallbackCount = 0, upstreamProxy: UpstreamProxy? = nil
  var decryption = DecryptionPolicy(), upstreamTrustRoots: NIOSSLTrustRoots = .default, connectTimeout: TimeAmount = .seconds(15)
}
enum IPBytes {
  static let mappedPrefix = [UInt8](repeating: 0, count: 10) + [0xff, 0xff], v6Lo = [UInt8](repeating: 0, count: 15) + [1]
  static func parseRaw(_ s: String) -> [UInt8]? {
    var v4 = in_addr(), v6 = in6_addr()
    if inet_pton(AF_INET, s, &v4) == 1 { return withUnsafeBytes(of: v4.s_addr, Array.init) }
    return inet_pton(AF_INET6, s, &v6) == 1 ? withUnsafeBytes(of: v6, Array.init) : nil
  }
  static func parseMapped(_ s: String) -> [UInt8]? { parseRaw(s).map { $0.count == 4 ? mappedPrefix + $0 : $0 } }
  static func ipv4Bits(_ s: String) -> UInt32? {
    var a = in_addr()
    return inet_pton(AF_INET, s, &a) == 1 ? UInt32(bigEndian: a.s_addr) : nil
  }
  static func isLoopback(_ b: [UInt8]) -> Bool { b == v6Lo || (b.starts(with: mappedPrefix) && b[12] == 127) }
  static func isUnspecified(_ b: [UInt8]) -> Bool { b.allSatisfy { $0 == 0 } || b == mappedPrefix + [0, 0, 0, 0] }
}
struct UpstreamProxy: Sendable, Equatable {
  var host: String, port: Int, bypass: [String], alwaysBypassLoopback = true
  func shouldBypass(_ host: String) -> Bool {
    let h = HostPattern.normalize(host), bs = IPBytes.parseMapped(h), v4 = IPBytes.ipv4Bits(h)
    if alwaysBypassLoopback, h == "localhost" || bs.map(IPBytes.isLoopback) == true { return true }
    return bypass.contains { raw in
      let e = raw.trimmingCharacters(in: .whitespacesAndNewlines).lwr
      if e.isEmpty { return false }
      if e == "<local>" { return !h.isEmpty && !h.contains(".") && bs == nil }
      if let s = e.firstIndex(of: "/") {
        guard let hb = v4, let nb = IPBytes.ipv4Bits(String(e[..<s])), let p = UInt8(e[e.index(after: s)...]), p <= 32 else { return false }
        let m = p == 0 ? 0 : ~UInt32(0) << (32 - UInt32(p))
        return hb & m == nb & m
      }
      return IPBytes.parseMapped(HostPattern.normalize(e)).map { $0 == bs } ?? HostPattern.matches(e, host: h)
    }
  }
}
final class PassthroughRegistry: Sendable {
  private let state: PLock<(hosts: Set<String>, handler: (@Sendable (Set<String>) -> Void)?)>
  init(hosts: Set<String> = []) { state = .init(initialState: (Set(hosts.map(HostPattern.normalize)), nil)) }
  var hosts: Set<String> { state.withLock { $0.hosts } }
  func contains(_ host: String) -> Bool { state.withLock { $0.hosts.contains(HostPattern.normalize(host)) } }
  @discardableResult func insert(_ host: String) -> Bool { mutate(host) { $0.insert($1).inserted } }
  func remove(_ host: String) { _ = mutate(host) { $0.remove($1) != nil } }
  func onChange(_ h: @escaping @Sendable (Set<String>) -> Void) { state.withLock { $0.handler = h } }
  private func mutate(_ host: String, _ fn: @Sendable (inout Set<String>, String) -> Bool) -> Bool {
    let n = HostPattern.normalize(host)
    guard let (snap, cb) = state.withLock({ s -> (Set<String>, (@Sendable (Set<String>) -> Void)?)? in fn(&s.hosts, n) ? (s.hosts, s.handler) : nil }) else { return false }
    cb?(snap)
    return true
  }
}
enum CertificateDownload {
  static let host = "proxywoman.cert", path = "/cert", fileName = "ProxyWoman-CA.pem", contentType = "application/x-x509-ca-cert"
  static func matches(_ uri: String) -> Bool {
    if uri.hasPrefix("/") { return ["/cert", "/cert.pem", "/ssl"].contains((uri.split(separator: "?", maxSplits: 1).first.map(String.init) ?? uri).lwr) }
    guard let c = URLComponents(string: uri), c.scheme?.lwr == "http" else { return false }
    return c.host?.lwr == host
  }
}
struct TrafficTotals: Sendable, Equatable { var bytesUp: Int64, bytesDown: Int64 }
final class TrafficMeter: Sendable {
  private let up = ManagedAtomic<Int64>(0), down = ManagedAtomic<Int64>(0)
  var totals: TrafficTotals { .init(bytesUp: up.load(ordering: .relaxed), bytesDown: down.load(ordering: .relaxed)) }
  func add(_ n: Int, up isUp: Bool) { (isUp ? up : down).wrappingIncrement(by: Int64(n), ordering: .relaxed) }
}
final class TrafficCountingHandler: ChannelDuplexHandler {
  typealias InboundIn = Buf
  typealias OutboundIn = IOData
  private let meter: TrafficMeter
  init(meter: TrafficMeter) { self.meter = meter }
  func channelRead(context: Ctx, data: NIOAny) {
    meter.add(unwrapInboundIn(data).len, up: true)
    context.fireChannelRead(data)
  }
  func write(context: Ctx, data: NIOAny, promise: Promise<Void>?) {
    meter.add(unwrapOutboundIn(data).readableBytes, up: false)
    context.write(data, promise: promise)
  }
}
struct ReqTarget: Equatable {
  var host: String, port: Int, originForm: String, defaultPort: Int
  init?(absoluteForm uri: String) {
    guard let sep = uri.range(of: "://"), uri[..<sep.lowerBound].lwr == "http" else { return nil }
    let rest = uri[sep.upperBound...], end = rest.firstIndex { "/?#".contains($0) } ?? rest.endIndex
    var auth = rest[..<end], path = rest[end...]
    if let at = auth.lastIndex(of: "@") { auth = auth[auth.index(after: at)...] }
    guard let (h, p) = Self.parseAuthority(auth, defaultPort: 80) else { return nil }
    if let hash = path.firstIndex(of: "#") { path = path[..<hash] }
    (host, port, originForm, defaultPort) = (h, p, path.hasPrefix("/") ? String(path) : "/" + path, 80)
  }
  init?(authorityForm auth: String) {
    guard !auth.contains(where: { "/@?#".contains($0) }), let (h, p) = Self.parseAuthority(auth[...], defaultPort: nil) else { return nil }
    (host, port, originForm, defaultPort) = (h, p, "", 443)
  }
  init(host: String, port: Int, originForm: String, defaultPort: Int) { (self.host, self.port, self.originForm, self.defaultPort) = (host, port, originForm, defaultPort) }
  static func parseAuthority(_ auth: Substring, defaultPort: Int?) -> (String, Int)? {
    let h: Substring
    var pt: Substring?
    if auth.hasPrefix("[") {
      guard let close = auth.firstIndex(of: "]") else { return nil }
      let tail = auth[auth.index(after: close)...]
      guard tail.isEmpty || tail.hasPrefix(":") else { return nil }
      (h, pt) = (auth[auth.index(after: auth.startIndex)..<close], tail.isEmpty ? nil : tail.dropFirst())
    } else if let c = auth.lastIndex(of: ":") { (h, pt) = (auth[..<c], auth[auth.index(after: c)...]) } else { h = auth }
    guard !h.isEmpty else { return nil }
    guard let pt, !pt.isEmpty else { return defaultPort.map { (String(h), $0) } }
    guard let p = Int(pt), (1...65535).contains(p) else { return nil }
    return (String(h), p)
  }
  var bracketedHost: String { host.bracketedHost }
  var authority: String { "\(bracketedHost):\(port)" }
  var hostHeader: String { port == defaultPort ? bracketedHost : authority }
}
struct TxLimits {
  static let safeStreamCreationsPerSession = Int(Int32.max) / 2
  var upstreamStreamCreationsPerSession = safeStreamCreationsPerSession { didSet { upstreamStreamCreationsPerSession = min(Self.safeStreamCreationsPerSession, max(1, upstreamStreamCreationsPerSession)) } }
  var downstreamStreams = 100, upstreamStreams = 100, http1SocketsPerRoute = 6, totalUpstreamSockets = 8
  var pendingAcquisitions = 100, pendingBytesPerExchange = 524_288, pendingBytesPerContext = 4_194_304
  var headerBytes = 65_536, headerFields = 256, highWatermark = 65_536, lowWatermark = 32_768, receiveWindow = 65_535
  var idleTimeout: TimeAmount = .seconds(30), drainTimeout: TimeAmount = .seconds(30)
}
final class ListenerEndpoints: Sendable {
  private let addrs = PLock<[SocketAddress]>(initialState: [])
  func add(_ a: SocketAddress?) { if let a, a.port != nil { addrs.withLock { $0.append(a) } } }
  func removeAll() { addrs.withLock { $0.removeAll() } }
  func containsLiteral(host: String, port: Int) -> Bool {
    let h = host.lwr, lit = IPBytes.parseMapped(h), lo = h == "localhost" || lit.map(IPBytes.isLoopback) == true
    return match(port) { (lit != nil && lit == $0) || (lo && (IPBytes.isLoopback($0) || IPBytes.isUnspecified($0))) }
  }
  func isListener(remote: SocketAddress?, local: SocketAddress?) -> Bool {
    guard let port = remote?.port, let peer = remote?.ipAddress.flatMap(IPBytes.parseMapped) else { return false }
    let own = local?.ipAddress.flatMap(IPBytes.parseMapped)
    return match(port) { peer == $0 || (IPBytes.isUnspecified($0) && (IPBytes.isLoopback(peer) || peer == own)) }
  }
  private func match(_ port: Int, _ pred: @Sendable ([UInt8]) -> Bool) -> Bool {
    addrs.withLock { $0.contains { $0.port == port && $0.ipAddress.flatMap(IPBytes.parseMapped).map(pred) == true } }
  }
}
struct ProxySelfTargetError: Error { let authority: String }
enum RuleConnectionClose {
  static func reset(_ ch: Channel) {
    ch.loop.preconditionInEventLoop()
    _ = (ch as? SocketOptionProvider)?.setSoLinger(NIOLinger(l_onoff: 1, l_linger: 0))
    if let tls = try? ch.sync.context(handlerType: NIOSSLServerHandler.self) { tls.closeNow() } else { ch.closeNow() }
  }
}
struct ProcessLookup: Sendable {
  let lookupAll: @Sendable (Set<Int>, Int) -> [Int: ClientApp]
  init(lookup: @escaping @Sendable (Int, Int) -> ClientApp?) { lookupAll = { ps, pp in Dictionary(uniqueKeysWithValues: ps.compactMap { p in lookup(p, pp).map { (p, $0) } }) } }
  private init(_ fn: @escaping @Sendable (Set<Int>, Int) -> [Int: ClientApp]) { lookupAll = fn }
  static let live = Self(liveAll), none = Self { _, _ in [:] }
  static func appName(fromExecutablePath path: String) -> String {
    let ps = path.split(separator: "/", omittingEmptySubsequences: true)
    for s in [".app", ".xpc"] { if let m = ps.first(where: { $0.count > s.count && $0.hasSuffix(s) }) { return String(m.dropLast(s.count)) } }
    return ps.last.map(String.init) ?? path
  }
  @Sendable private static func liveAll(_ ports: Set<Int>, _ pp: Int) -> [Int: ClientApp] {
    let locs = Set(ports.compactMap(UInt16.init(exactly:))), pn = Int(proc_listallpids(nil, 0))
    guard let fport = UInt16(exactly: pp), !locs.isEmpty, pn > 0 else { return [:] }
    var pids = [pid_t](repeating: 0, count: pn + 64), fds: [proc_fdinfo] = [], info = socket_fdinfo(), out: [Int: ClientApp] = [:]
    let filled = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))), fdsz = MemoryLayout<proc_fdinfo>.stride, ssz = Int32(MemoryLayout<socket_fdinfo>.stride)
    for pid in pids.prefix(max(0, min(filled, pids.count))) where pid > 0 {
      let need = Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0))
      guard need > 0 else { continue }
      if fds.count < need / fdsz + 8 { fds = [proc_fdinfo](repeating: proc_fdinfo(), count: need / fdsz + 8) }
      let n = min(Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * fdsz))) / fdsz, fds.count)
      for i in 0..<max(0, n) where fds[i].proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
        guard proc_pidfdinfo(pid, fds[i].proc_fd, PROC_PIDFDSOCKETINFO, &info, ssz) == ssz else { continue }
        let soi = info.psi, tcp = soi.soi_proto.pri_tcp.tcpsi_ini, loc = UInt16(truncatingIfNeeded: tcp.insi_lport).bigEndian
        guard soi.soi_kind == SOCKINFO_TCP, soi.soi_family == AF_INET || soi.soi_family == AF_INET6, UInt16(truncatingIfNeeded: tcp.insi_fport).bigEndian == fport, locs.contains(loc), out[Int(loc)] == nil else { continue }
        var buf = [CChar](repeating: 0, count: 4096)
        func str() -> String { String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) }
        let p: String? = proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? str() : nil
        out[Int(loc)] = .init(pid: pid, name: p.map(appName) ?? (proc_name(pid, &buf, UInt32(buf.count)) > 0 ? str() : "pid \(pid)"), executablePath: p)
        if out.count == locs.count { return out }
      }
    }
    return out
  }
}
final class ClientLookupBatcher: Sendable {
  private let lookup: ProcessLookup, pool: NIOThreadPool, state = PLock(initialState: (ws: [(cp: Int, pp: Int, p: Promise<ClientApp?>)](), busy: false))
  init(processLookup: ProcessLookup, threadPool: NIOThreadPool) { (lookup, pool) = (processLookup, threadPool) }
  func lookup(clientPort cp: Int, proxyPort pp: Int, on loop: EL) -> Future<ClientApp?> {
    let p = loop.makePromise(of: ClientApp?.self)
    let start = state.withLock { s -> Bool in
      s.ws.append((cp, pp, p))
      guard !s.busy else { return false }
      s.busy = true
      return true
    }
    if start {
      pool.submit { work in
        while let bs = self.state.withLock({ s -> [(cp: Int, pp: Int, p: Promise<ClientApp?>)]? in
          guard !s.ws.isEmpty else {
            s.busy = false
            return nil
          }
          return s.ws.popAll()
        }) {
          if case .active = work {
            for (pp, ws) in Dictionary(grouping: bs, by: \.pp) {
              let own = self.lookup.lookupAll(Set(ws.map(\.cp)), pp)
              ws.forEach { $0.p.succeed(own[$0.cp]) }
            }
          } else { bs.forEach { $0.p.succeed(nil) } }
        }
      }
    }
    return p.futureResult
  }
}
