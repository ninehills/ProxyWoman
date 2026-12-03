import Atomics
import Darwin
import Foundation
import NIOCore
import NIOSSL
import os
import RulesEngine

public typealias HostPattern = RulesEngine.HostPattern

public struct DecryptionPolicy: Sendable, Equatable, Codable {
    public var enabled = true, excludedHosts: [String] = [], disabledExcludedHosts: [String] = []
    public init(enabled: Bool = true, excludedHosts: [String] = [], disabledExcludedHosts: [String] = []) {
        (self.enabled, self.excludedHosts, self.disabledExcludedHosts) = (enabled, excludedHosts, disabledExcludedHosts)
    }
    private func isDisabled(_ pattern: String) -> Bool {
        let target = HostPattern.normalize(pattern)
        return disabledExcludedHosts.contains { HostPattern.normalize($0) == target }
    }
    public func shouldDecrypt(_ host: String) -> Bool { enabled && !excludedHosts.contains { !isDisabled($0) && HostPattern.matches($0, host: host) } }
    public func hasActiveExactExclusion(for host: String) -> Bool {
        let host = HostPattern.normalize(host)
        guard !host.isEmpty, !host.contains("*") else { return false }
        return excludedHosts.contains { HostPattern.normalize($0) == host && !isDisabled(host) }
    }
    public mutating func enableDecryption(for host: String, passthrough: PassthroughRegistry) {
        enabled = true
        excludedHosts.removeAll { HostPattern.matches($0, host: host) }
        disabledExcludedHosts.removeAll { HostPattern.matches($0, host: host) }
        passthrough.remove(host)
    }
    private enum CodingKeys: String, CodingKey { case enabled, excludedHosts, disabledExcludedHosts }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        excludedHosts = try c.decodeIfPresent([String].self, forKey: .excludedHosts) ?? []
        disabledExcludedHosts = try c.decodeIfPresent([String].self, forKey: .disabledExcludedHosts) ?? []
    }
}

public struct ProxyConfiguration: Sendable {
    public var productName = "ProxyWoman", listenHost = "127.0.0.1"
    public var acceptsLANConnections = false, autoPassthroughOnHandshakeFailure = false, recordingEnabled = true
    public var rootCertificatePEM: String? = nil, port = 9090, portFallbackCount = 0, upstreamProxy: UpstreamProxy? = nil
    public var decryption = DecryptionPolicy(), upstreamTrustRoots: NIOSSLTrustRoots = .default, connectTimeout: TimeAmount = .seconds(15)
    public init() {}
}

enum IPAddressBytes {
    static let mappedPrefix = [UInt8](repeating: 0, count: 10) + [0xff, 0xff]
    private static let v6Loopback = [UInt8](repeating: 0, count: 15) + [1]
    static func parseMapped(_ text: String) -> [UInt8]? {
        var v4 = in_addr()
        if inet_pton(AF_INET, text, &v4) == 1 { return mappedPrefix + withUnsafeBytes(of: v4.s_addr) { Array($0) } }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, text, &v6) == 1 else { return nil }
        return withUnsafeBytes(of: v6) { Array($0) }
    }
    static func ipv4Bits(_ text: String) -> UInt32? {
        var v4 = in_addr()
        return inet_pton(AF_INET, text, &v4) == 1 ? UInt32(bigEndian: v4.s_addr) : nil
    }
    static func isLoopback(_ bytes: [UInt8]) -> Bool { bytes == v6Loopback || (bytes.prefix(12).elementsEqual(mappedPrefix) && bytes[12] == 127) }
    static func isUnspecified(_ bytes: [UInt8]) -> Bool { bytes.allSatisfy { $0 == 0 } || bytes == mappedPrefix + [0, 0, 0, 0] }
}

public struct UpstreamProxy: Sendable, Equatable {
    public var host: String, port: Int, bypass: [String], alwaysBypassLoopback = true
    public init(host: String, port: Int, bypass: [String]) { (self.host, self.port, self.bypass) = (host, port, bypass) }
    public func shouldBypass(_ host: String) -> Bool {
        let host = HostPattern.normalize(host), bytes = IPAddressBytes.parseMapped(host)
        if alwaysBypassLoopback, host == "localhost" || bytes.map(IPAddressBytes.isLoopback) == true { return true }
        let v4Bits = IPAddressBytes.ipv4Bits(host)
        return bypass.contains { raw in
            let entry = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if entry.isEmpty { return false }
            if entry == "<local>" { return !host.isEmpty && !host.contains(".") && bytes == nil }
            if let slash = entry.firstIndex(of: "/") {
                guard let hostBits = v4Bits, let netBits = IPAddressBytes.ipv4Bits(String(entry[..<slash])),
                      let prefix = UInt8(entry[entry.index(after: slash)...]), prefix <= 32 else { return false }
                let mask: UInt32 = prefix == 0 ? 0 : ~UInt32(0) << (32 - UInt32(prefix))
                return hostBits & mask == netBits & mask
            }
            if let entryBytes = IPAddressBytes.parseMapped(HostPattern.normalize(entry)) { return entryBytes == bytes }
            return HostPattern.matches(entry, host: host)
        }
    }
}

public final class PassthroughRegistry: Sendable {
    private let state: OSAllocatedUnfairLock<(hosts: Set<String>, handler: (@Sendable (Set<String>) -> Void)?)>
    public init(hosts: Set<String> = []) { state = OSAllocatedUnfairLock(initialState: (Set(hosts.map(HostPattern.normalize)), nil)) }
    public func contains(_ host: String) -> Bool {
        let normalized = HostPattern.normalize(host)
        return state.withLock { $0.hosts.contains(normalized) }
    }
    @discardableResult public func insert(_ host: String) -> Bool { mutate(host) { $0.insert($1).inserted } }
    public func remove(_ host: String) { _ = mutate(host) { $0.remove($1) != nil } }
    public var hosts: Set<String> { state.withLock { $0.hosts } }
    public func onChange(_ handler: @escaping @Sendable (Set<String>) -> Void) { state.withLock { $0.handler = handler } }
    private func mutate(_ host: String, _ change: @Sendable (inout Set<String>, String) -> Bool) -> Bool {
        let normalized = HostPattern.normalize(host)
        guard let (snapshot, handler) = state.withLock({ s -> (Set<String>, (@Sendable (Set<String>) -> Void)?)? in
            change(&s.hosts, normalized) ? (s.hosts, s.handler) : nil
        }) else { return false }
        handler?(snapshot)
        return true
    }
}

public enum CertificateDownload {
    public static let host = "proxywoman.cert", path = "/cert", fileName = "ProxyWoman-CA.pem"
    static let contentType = "application/x-x509-ca-cert"
    static func matches(_ uri: String) -> Bool {
        if uri.hasPrefix("/") {
            let p = uri.split(separator: "?", maxSplits: 1).first.map(String.init) ?? uri
            return ["/cert", "/cert.pem", "/ssl"].contains(p.lowercased())
        }
        guard let c = URLComponents(string: uri), c.scheme?.lowercased() == "http" else { return false }
        return c.host?.lowercased() == host
    }
}

public struct TrafficTotals: Sendable, Equatable {
    public var bytesUp: Int64, bytesDown: Int64
    public init(bytesUp: Int64, bytesDown: Int64) { (self.bytesUp, self.bytesDown) = (bytesUp, bytesDown) }
}

final class TrafficMeter: Sendable {
    private let up = ManagedAtomic<Int64>(0), down = ManagedAtomic<Int64>(0)
    var totals: TrafficTotals { .init(bytesUp: up.load(ordering: .relaxed), bytesDown: down.load(ordering: .relaxed)) }
    func addUp(_ count: Int) { up.wrappingIncrement(by: Int64(count), ordering: .relaxed) }
    func addDown(_ count: Int) { down.wrappingIncrement(by: Int64(count), ordering: .relaxed) }
}

final class TrafficCountingHandler: ChannelDuplexHandler {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = IOData
    typealias OutboundOut = IOData
    private let meter: TrafficMeter
    init(meter: TrafficMeter) { self.meter = meter }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        meter.addUp(unwrapInboundIn(data).readableBytes)
        context.fireChannelRead(data)
    }
    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        switch unwrapOutboundIn(data) {
        case .byteBuffer(let b): meter.addDown(b.readableBytes)
        case .fileRegion(let r): meter.addDown(r.readableBytes)
        }
        context.write(data, promise: promise)
    }
}

struct RequestTarget: Equatable {
    var host: String, port: Int, originForm: String, defaultPort: Int
    init(host: String, port: Int, originForm: String, defaultPort: Int) { (self.host, self.port, self.originForm, self.defaultPort) = (host, port, originForm, defaultPort) }
    init?(absoluteForm uri: String) {
        guard let sep = uri.range(of: "://"), uri[..<sep.lowerBound].lowercased() == "http" else { return nil }
        let rest = uri[sep.upperBound...], end = rest.firstIndex { "/?#".contains($0) } ?? rest.endIndex
        var authority = rest[..<end]
        if let at = authority.lastIndex(of: "@") { authority = authority[authority.index(after: at)...] }
        guard let (host, port) = Self.parseAuthority(authority, defaultPort: 80) else { return nil }
        var path = rest[end...]
        if let hash = path.firstIndex(of: "#") { path = path[..<hash] }
        self.init(host: host, port: port, originForm: path.hasPrefix("/") ? String(path) : "/" + path, defaultPort: 80)
    }
    init?(authorityForm authority: String) {
        guard !authority.contains(where: { "/@?#".contains($0) }), let (host, port) = Self.parseAuthority(authority[...], defaultPort: nil) else { return nil }
        self.init(host: host, port: port, originForm: "", defaultPort: 443)
    }
    private static func parseAuthority(_ authority: Substring, defaultPort: Int?) -> (String, Int)? {
        let host: Substring
        var portText: Substring?
        if authority.hasPrefix("[") {
            guard let close = authority.firstIndex(of: "]") else { return nil }
            host = authority[authority.index(after: authority.startIndex)..<close]
            let tail = authority[authority.index(after: close)...]
            if !tail.isEmpty {
                guard tail.hasPrefix(":") else { return nil }
                portText = tail.dropFirst()
            }
        } else if let colon = authority.lastIndex(of: ":") { (host, portText) = (authority[..<colon], authority[authority.index(after: colon)...]) }
        else { host = authority }
        guard !host.isEmpty else { return nil }
        guard let portText, !portText.isEmpty else { return defaultPort.map { (String(host), $0) } }
        guard let port = Int(portText), (1...65535).contains(port) else { return nil }
        return (String(host), port)
    }
    var bracketedHost: String { host.contains(":") ? "[\(host)]" : host }
    var authority: String { "\(bracketedHost):\(port)" }
    var hostHeader: String { port == defaultPort ? bracketedHost : authority }
}

struct HTTPTransportLimits {
    static let safeStreamCreationsPerSession = Int(Int32.max) / 2
    private var streamCreationLimit = safeStreamCreationsPerSession
    var upstreamStreamCreationsPerSession: Int {
        get { streamCreationLimit }
        set { streamCreationLimit = min(Self.safeStreamCreationsPerSession, max(1, newValue)) }
    }
    var downstreamStreams = 100, upstreamStreams = 100, http1SocketsPerRoute = 6, totalUpstreamSockets = 8
    var pendingAcquisitions = 100, pendingBytesPerExchange = 524_288, pendingBytesPerContext = 4_194_304
    var headerBytes = 65_536, headerFields = 256, highWatermark = 65_536, lowWatermark = 32_768, receiveWindow = 65_535
    var idleTimeout: TimeAmount = .seconds(30), drainTimeout: TimeAmount = .seconds(30)
}

final class ProxyListenerEndpoints: Sendable {
    private let addresses = OSAllocatedUnfairLock<[SocketAddress]>(initialState: [])
    func add(_ address: SocketAddress?) { if let address, address.port != nil { addresses.withLock { $0.append(address) } } }
    func removeAll() { addresses.withLock { $0.removeAll() } }
    func containsLiteral(host: String, port: Int) -> Bool {
        let host = host.lowercased(), literal = IPAddressBytes.parseMapped(host)
        let loopback = host == "localhost" || literal.map(IPAddressBytes.isLoopback) == true
        return addresses.withLock { list in
            list.contains { address in
                guard address.port == port, let bound = address.ipAddress.flatMap(IPAddressBytes.parseMapped) else { return false }
                return (literal != nil && literal == bound) || (loopback && (IPAddressBytes.isLoopback(bound) || IPAddressBytes.isUnspecified(bound)))
            }
        }
    }
    func isListener(remote: SocketAddress?, local: SocketAddress?) -> Bool {
        guard let remote, let port = remote.port, let peer = remote.ipAddress.flatMap(IPAddressBytes.parseMapped) else { return false }
        let own = local?.ipAddress.flatMap(IPAddressBytes.parseMapped)
        return addresses.withLock { list in
            list.contains { address in
                guard address.port == port, let bound = address.ipAddress.flatMap(IPAddressBytes.parseMapped) else { return false }
                return peer == bound || (IPAddressBytes.isUnspecified(bound) && (IPAddressBytes.isLoopback(peer) || peer == own))
            }
        }
    }
}

struct ProxySelfTargetError: Error { let authority: String }

enum RuleConnectionClose {
    static func reset(_ channel: Channel) {
        channel.eventLoop.preconditionInEventLoop()
        _ = (channel as? SocketOptionProvider)?.setSoLinger(NIOLinger(l_onoff: 1, l_linger: 0))
        if let tls = try? channel.pipeline.syncOperations.context(handlerType: NIOSSLServerHandler.self) { tls.close(promise: nil) }
        else { channel.close(promise: nil) }
    }
}
