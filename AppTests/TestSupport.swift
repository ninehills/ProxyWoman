import CertKit
import Darwin
import FlowStore
import Foundation
import Localization
import NIOCore
import NIOHTTP1
import NIOPosix
import os
import ProxyCore
import RulesEngine
import SystemProxy
import Testing
@testable import AppCore
@testable import ProxyWoman

struct ProductionChineseTrait: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }
    func provideScope(for test: Test, testCase: Test.Case?, performing fn: @Sendable () async throws -> Void) async throws {
        L10n.pinLanguageForTesting("zh-Hans")
        try await fn()
    }
}
extension Trait where Self == ProductionChineseTrait { static var productionChinese: Self { Self() } }

struct FixtureTimeout: Error, CustomStringConvertible { let what: String
    var description: String { "timeout: \(what)" } }

@MainActor func pollUntil(_ what: String, timeout: Duration = .seconds(10), _ cond: () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !cond() {
        guard ContinuousClock.now < deadline else { throw FixtureTimeout(what: what) }
        try await Task.sleep(for: .milliseconds(15))
    }
}

func bindLoopbackSocket() throws -> (fd: Int32, port: Int) {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw FixtureTimeout(what: "socket") }
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
    var addr = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET), sin_port: 0, sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    let ok = withUnsafeMutablePointer(to: &addr) { p in p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, len) == 0 && Darwin.listen(fd, 8) == 0 && Darwin.getsockname(fd, $0, &len) == 0 } }
    guard ok else { Darwin.close(fd)
        throw FixtureTimeout(what: "bind") }
    return (fd, Int(UInt16(bigEndian: addr.sin_port)))
}

func freeLoopbackPort() throws -> Int {
    let (fd, port) = try bindLoopbackSocket()
    Darwin.close(fd)
    return port
}

final class RecordingCommandRunner: CommandRunner {
    private let rec = OSAllocatedUnfairLock<[[String]]>(initialState: [])
    var calls: [[String]] { rec.withLock { $0 } }
    func networksetup(_ args: [String]) throws(CommandError) -> String { rec.withLock { $0.append(args) }
        return "" }
    func networksetupPrivileged(_ cmds: [[String]]) throws(CommandError) { rec.withLock { $0.append(contentsOf: cmds) } }
}

final class TrustRecorder: Sendable {
    private let count = OSAllocatedUnfairLock(initialState: 0)
    var calls: Int { count.withLock { $0 } }
    var operations: TrustOperations { TrustOperations(isTrusted: { [count] _ in count.withLock { $0 += 1 }
        return false }, install: { [count] _ in count.withLock { $0 += 1 } }, remove: { [count] _ in count.withLock { $0 += 1 } }) }
}

@MainActor func makeIsolatedRuntime(in base: URL, extraArgs: [String] = [], runner: RecordingCommandRunner = .init(), trust: TrustRecorder = .init()) throws -> AppRuntime {
    let root = base.appendingPathComponent("root", isDirectory: true), home = root.appendingPathComponent("home", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
    return try AppRuntime.resolve(arguments: ["/app", IsolatedLaunch.rootArgument, root.path] + extraArgs, environment: ["CFFIXED_USER_HOME": home.path],
                                  bundleIdentifier: "dev.pwapp.mac.t12a-copy", temporaryDirectories: [base], home: home, commandRunner: runner, trust: trust.operations)
}

@MainActor func withIsolatedModel(_ body: (AppModel, AppRuntime, URL) async throws -> Void) async throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("pw-iso-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: base) }
    let rt = try makeIsolatedRuntime(in: base), m = AppModel(runtime: rt)
    defer { m.shutdown() }
    try await body(m, rt, base)
}

func sendRawHTTP(port: Int, _ raw: String) async throws -> [UInt8] {
    try await Task.detached {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw FixtureTimeout(what: "socket") }
        defer { Darwin.close(fd) }
        var tv = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET), sin_port: UInt16(port).bigEndian, sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard rc == 0 else { throw FixtureTimeout(what: "connect \(port)") }
        let req = Array(raw.utf8)
        var sent = 0
        while sent < req.count {
            let n = req.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + sent, req.count - sent) }
            guard n > 0 else { throw FixtureTimeout(what: "write") }
            sent += n
        }
        var out: [UInt8] = [], buf = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 { out.append(contentsOf: buf[0..<n]) }
            else if n == 0 { return out }
            else if errno != EINTR { throw FixtureTimeout(what: "read \(errno)") }
        }
    }.value
}

struct OriginRequest: Sendable { var method, uri: String
    var headers: [HeaderField] }

final class LoopbackOrigin: Sendable {
    typealias Responder = @Sendable (String, String, Int) -> ([(String, String)], [UInt8])
    let port: Int
    private let group: MultiThreadedEventLoopGroup, channel: Channel
    private let state = OSAllocatedUnfairLock<(reqs: [OriginRequest], bodies: [[UInt8]], conns: Int)>(initialState: ([], [], 0))
    var connections: Int { state.withLock { $0.conns } }
    var requests: [OriginRequest] { state.withLock { $0.reqs } }
    var bodies: [[UInt8]] { state.withLock { $0.bodies } }
    init(responder: @escaping Responder = { _, _, _ in ([], Array("origin-ok".utf8)) }) async throws {
        group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let st = state
        channel = try await ServerBootstrap(group: group).serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1).childChannelInitializer { ch in
            st.withLock { $0.conns += 1 }
            return ch.pipeline.configureHTTPServerPipeline().flatMap { ch.pipeline.addHandler(Handler(state: st, responder: responder)) }
        }.bind(host: "127.0.0.1", port: 0).get()
        port = try #require(channel.localAddress?.port)
    }
    func stop() async { try? await channel.close().get()
        try? await group.shutdownGracefully() }
    private final class Handler: ChannelInboundHandler, Sendable {
        typealias InboundIn = HTTPServerRequestPart
        typealias OutboundOut = HTTPServerResponsePart
        let state: OSAllocatedUnfairLock<(reqs: [OriginRequest], bodies: [[UInt8]], conns: Int)>, responder: Responder
        let cur = OSAllocatedUnfairLock<(req: OriginRequest?, seq: Int, body: [UInt8])>(initialState: (nil, 0, []))
        init(state: OSAllocatedUnfairLock<(reqs: [OriginRequest], bodies: [[UInt8]], conns: Int)>, responder: @escaping Responder) { self.state = state
            self.responder = responder }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            switch unwrapInboundIn(data) {
            case .head(let h):
                let r = OriginRequest(method: h.method.rawValue, uri: h.uri, headers: h.headers.map { HeaderField(name: $0.name, value: $0.value) })
                let seq = state.withLock { s -> Int in s.reqs.append(r)
                    return s.reqs.count }
                cur.withLock { $0 = (r, seq, []) }
            case .body(let b): cur.withLock { $0.body += Array(b.readableBytesView) }
            case .end:
                let (req, seq, full) = cur.withLock { $0 }
                state.withLock { $0.bodies.append(full) }
                let (extra, respBody) = responder(req?.method ?? "GET", req?.uri ?? "/", seq)
                var hdrs = HTTPHeaders(extra)
                hdrs.add(name: "Content-Length", value: "\(respBody.count)")
                hdrs.add(name: "Connection", value: "close")
                context.write(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: .ok, headers: hdrs))), promise: nil)
                if req?.method != "HEAD" { context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(bytes: respBody)))), promise: nil) }
                let bound = NIOLoopBound(context, eventLoop: context.eventLoop)
                context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in bound.value.close(promise: nil) }
            }
        }
    }
}

struct BridgeHarness {
    let root: URL, store: FlowStore, coordinator: BreakpointCoordinator, server: ProxyServer, proxyPort: Int
    static func start(rules: [Rule] = [], maxBody: Int = BodyCapture.defaultMaxCapturedBytes, repo: (RuleRepository, ManagedAssetStore)? = nil) async throws -> BridgeHarness {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pw-br-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = FlowStore(bodyDirectory: root.appendingPathComponent("Bodies"), maxCapturedBodyBytes: maxBody), coord = BreakpointCoordinator(limits: RulesLimits())
        var cfg = ProxyConfiguration()
        cfg.port = 0
        cfg.portFallbackCount = 0
        let srv = ProxyServer(configuration: cfg, certificateAuthority: try CertificateAuthority.generate(), store: store, passthrough: PassthroughRegistry(), processLookup: .none,
                              rules: repo?.0.provider ?? RuleSnapshotProvider(RuleSnapshot(revision: 1, rules: rules)), assets: repo?.1, breakpoints: coord, breakpointSpoolDirectory: root.appendingPathComponent("Spool"))
        try await srv.start()
        return BridgeHarness(root: root, store: store, coordinator: coord, server: srv, proxyPort: try #require(srv.boundPort))
    }
    func stop() async { try? await server.stop()
        try? FileManager.default.removeItem(at: root) }
}

@MainActor func withBridge(rules: [Rule] = [], maxBody: Int = BodyCapture.defaultMaxCapturedBytes, repo: (RuleRepository, ManagedAssetStore)? = nil,
                responder: @escaping LoopbackOrigin.Responder = { _, _, _ in ([], Array("origin-ok".utf8)) },
                _ body: (BridgeHarness, LoopbackOrigin) async throws -> Void) async throws {
    let o = try await LoopbackOrigin(responder: responder), h = try await BridgeHarness.start(rules: rules, maxBody: maxBody, repo: repo)
    do { try await body(h, o) } catch { await h.stop()
        await o.stop()
        throw error }
    await h.stop()
    await o.stop()
}
