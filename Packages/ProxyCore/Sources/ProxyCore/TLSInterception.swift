import CertKit
import Crypto
import Darwin
import FlowStore
import Foundation
import Localization
import NIOCore
import NIOHTTP1
import NIOSSL
import NIOTLS
import os
import Security

enum PinningFailureEvidence: Sendable, Equatable { case certificateRejected, interrupted, unrelated }

final class PinningFailureTracker: Sendable {
    private let window: TimeInterval, capacity: Int, interruptions = OSAllocatedUnfairLock<[String: TimeInterval]>(initialState: [:])
    init(window: TimeInterval = 30, capacity: Int = 1024) { (self.window, self.capacity) = (max(0, window), max(1, capacity)) }
    func recordFailure(host: String, evidence: PinningFailureEvidence, now: TimeInterval) -> Bool {
        let host = HostPattern.normalize(host)
        guard !host.isEmpty else { return false }
        return interruptions.withLock { pending in
            pending = pending.filter { now >= $0.value && now - $0.value <= window }
            switch evidence {
            case .unrelated:
                pending.removeValue(forKey: host)
                return false
            case .certificateRejected:
                pending.removeValue(forKey: host)
                return true
            case .interrupted:
                if pending.removeValue(forKey: host) != nil { return true }
                if pending.count >= capacity, let oldest = pending.min(by: { $0.value < $1.value })?.key { pending.removeValue(forKey: oldest) }
                pending[host] = now
                return false
            }
        }
    }
    func recordSuccess(host: String) { _ = interruptions.withLock { $0.removeValue(forKey: HostPattern.normalize(host)) } }
}

struct FlowConnectionInfo {
    var clientIP: String? = nil, remoteIP: String? = nil, downstreamTLSVersion: String? = nil, upstreamTLSVersion: String? = nil, upstreamCertificate: CertificateSummary? = nil
    var isEmpty: Bool { clientIP == nil && remoteIP == nil && downstreamTLSVersion == nil && upstreamTLSVersion == nil && upstreamCertificate == nil }
}

enum ConnectionInfoReader {
    private final class Memo: ChannelInboundHandler {
        typealias InboundIn = NIOAny
        let tlsVersion: String?, certificate: CertificateSummary?
        init(tlsVersion: String?, certificate: CertificateSummary?) { (self.tlsVersion, self.certificate) = (tlsVersion, certificate) }
    }
    private static let certCache = OSAllocatedUnfairLock(initialState: [[UInt8]: CertificateSummary]())
    static func peerIP(of channel: Channel) -> String? { channel.remoteAddress?.ipAddress }
    static func tlsVersion(of channel: Channel) -> String? {
        guard channel.eventLoop.inEventLoop, let version = (try? channel.pipeline.syncOperations.nioSSL_tlsVersion()) ?? nil else { return nil }
        switch version {
        case .tlsv1: return "TLS 1.0"
        case .tlsv11: return "TLS 1.1"
        case .tlsv12: return "TLS 1.2"
        case .tlsv13: return "TLS 1.3"
        @unknown default: return nil
        }
    }
    static func upstream(of lease: UpstreamLease) -> FlowConnectionInfo {
        let connection = lease.channel.parent ?? lease.channel
        var info = FlowConnectionInfo(remoteIP: peerIP(of: connection))
        guard connection.eventLoop.inEventLoop else { return info }
        let ops = connection.pipeline.syncOperations
        if let memo = try? ops.handler(type: Memo.self) {
            (info.upstreamTLSVersion, info.upstreamCertificate) = (memo.tlsVersion, memo.certificate)
            return info
        }
        (info.upstreamTLSVersion, info.upstreamCertificate) = (tlsVersion(of: connection), peerCertificateSummary(of: connection))
        try? ops.addHandler(Memo(tlsVersion: info.upstreamTLSVersion, certificate: info.upstreamCertificate))
        return info
    }
    static func peerCertificateSummary(of connection: Channel) -> CertificateSummary? {
        guard let cert = (try? connection.pipeline.syncOperations.nioSSL_peerCertificate()) ?? nil, let der = try? cert.toDERBytes() else { return nil }
        let fingerprint = Array(SHA256.hash(data: der))
        if let known = certCache.withLock({ $0[fingerprint] }) { return known }
        guard let p = try? PeerCertificateInfo(der: der) else { return nil }
        let summary = CertificateSummary(
            subject: p.subject, issuer: p.issuer, serialNumber: p.serialNumber, sha256Fingerprint: p.sha256Fingerprint,
            notBefore: p.notBefore, notAfter: p.notAfter, version: p.version, sha1Fingerprint: p.sha1Fingerprint,
            issuerCommonName: p.issuerCommonName, issuerOrganization: p.issuerOrganization, issuerCountry: p.issuerCountry,
            subjectCommonName: p.subjectCommonName, subjectOrganization: p.subjectOrganization, subjectCountry: p.subjectCountry,
            subjectAlternativeNames: p.subjectAlternativeNames, publicKey: p.publicKey, signature: p.signature, isTrusted: true)
        certCache.withLock { c in
            if c.count >= 256 { c.removeAll(keepingCapacity: true) }
            c[fingerprint] = summary
        }
        return summary
    }
}

final class TLSInterception: Sendable {
    static let alpn = ["h2", "http/1.1"], upgradeALPN = ["http/1.1"]
    let pinningFailures = PinningFailureTracker()
    private struct UpstreamKey: Hashable { let verifyHostname: Bool, policy: UpstreamProtocolPolicy }
    private let certificateAuthority: CertificateAuthority, capacity: Int, applicationProtocols: [String]
    private let serverContexts = OSAllocatedUnfairLock(initialState: (entries: [String: (context: NIOSSLContext, lastUsed: UInt64)](), tick: UInt64(0)))
    private let upstreamContextCache = OSAllocatedUnfairLock<(roots: NIOSSLTrustRoots, contexts: [UpstreamKey: NIOSSLContext])?>(initialState: nil)
    init(certificateAuthority: CertificateAuthority, capacity: Int = 1000, applicationProtocols: [String] = TLSInterception.alpn) {
        (self.certificateAuthority, self.capacity, self.applicationProtocols) = (certificateAuthority, max(1, capacity), applicationProtocols)
    }
    func serverContext(for host: String) throws -> NIOSSLContext {
        if let cached: NIOSSLContext = serverContexts.withLock({ c in
            guard var entry = c.entries[host] else { return nil }
            c.tick += 1
            entry.lastUsed = c.tick
            c.entries[host] = entry
            return entry.context
        }) { return cached }
        let leaf = try certificateAuthority.leaf(for: host)
        var config = TLSConfiguration.makeServerConfiguration(
            certificateChain: [.certificate(try NIOSSLCertificate(bytes: leaf.certificateDER, format: .der))],
            privateKey: .privateKey(try NIOSSLPrivateKey(bytes: leaf.privateKeyDER, format: .der)))
        config.applicationProtocols = applicationProtocols
        let context = try NIOSSLContext(configuration: config)
        return serverContexts.withLock { c in
            c.tick += 1
            if let existing = c.entries[host] {
                c.entries[host]?.lastUsed = c.tick
                return existing.context
            }
            c.entries[host] = (context, c.tick)
            if c.entries.count > capacity, let oldest = c.entries.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key { c.entries.removeValue(forKey: oldest) }
            return context
        }
    }
    func upstreamHandler(host: String, trustRoots: NIOSSLTrustRoots, tunneled: Bool, policy: UpstreamProtocolPolicy = .automatic) throws -> NIOSSLClientHandler {
        if !Self.isIPLiteral(host) { return try NIOSSLClientHandler(context: upstreamContext(trustRoots: trustRoots, verifyHostname: true, policy: policy), serverHostname: host) }
        if !tunneled { return try NIOSSLClientHandler(context: upstreamContext(trustRoots: trustRoots, verifyHostname: true, policy: policy), serverHostname: nil) }
        return try NIOSSLClientHandler(context: upstreamContext(trustRoots: trustRoots, verifyHostname: false, policy: policy), serverHostname: nil, customVerificationCallbackWithMetadata: Self.verifier(forIP: host, trustRoots: trustRoots))
    }
    private func upstreamContext(trustRoots: NIOSSLTrustRoots, verifyHostname: Bool, policy: UpstreamProtocolPolicy) throws -> NIOSSLContext {
        let key = UpstreamKey(verifyHostname: verifyHostname, policy: policy)
        if let cached = upstreamContextCache.withLock({ $0?.roots == trustRoots ? $0?.contexts[key] : nil }) { return cached }
        var config = TLSConfiguration.makeClientConfiguration()
        config.trustRoots = trustRoots
        config.certificateVerification = verifyHostname ? .fullVerification : .noHostnameVerification
        config.applicationProtocols = policy == .automatic ? applicationProtocols : Self.upgradeALPN
        let context = try NIOSSLContext(configuration: config)
        upstreamContextCache.withLock { c in
            if c?.roots != trustRoots { c = (trustRoots, [:]) }
            c?.contexts[key] = context
        }
        return context
    }
    static func verifier(forIP ip: String, trustRoots: NIOSSLTrustRoots) -> NIOSSLCustomVerificationCallbackWithMetadata {
        { certificates, promise in
            let chain: [[UInt8]], anchors: [[UInt8]]?
            do {
                chain = try certificates.map { try $0.toDERBytes() }
                anchors = switch trustRoots {
                case .default: nil
                case .certificates(let roots): try roots.map { try $0.toDERBytes() }
                case .file(let path): try NIOSSLCertificate.fromPEMFile(path).map { try $0.toDERBytes() }
                }
            } catch { return promise.succeed(.failed) }
            DispatchQueue.global(qos: .userInitiated).async {
                promise.succeed(evaluate(chain: chain, anchors: anchors, ip: ip) ? .certificateVerified(VerificationMetadata(nil)) : .failed)
            }
        }
    }
    private static func evaluate(chain: [[UInt8]], anchors: [[UInt8]]?, ip: String) -> Bool {
        func makeCerts(_ ders: [[UInt8]]) -> [SecCertificate]? {
            let certs = ders.compactMap { SecCertificateCreateWithData(nil, Data($0) as CFData) }
            return certs.count == ders.count ? certs : nil
        }
        var trust: SecTrust?
        guard !chain.isEmpty, let peer = makeCerts(chain),
              SecTrustCreateWithCertificates(peer as CFArray, SecPolicyCreateSSL(true, ip as CFString), &trust) == errSecSuccess, let trust else { return false }
        if let anchors {
            guard let roots = makeCerts(anchors), SecTrustSetAnchorCertificates(trust, roots as CFArray) == errSecSuccess,
                  SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess else { return false }
        }
        return SecTrustEvaluateWithError(trust, nil)
    }
    static func isIPLiteral(_ host: String) -> Bool { IPAddressBytes.parseMapped(host) != nil }
    static func pinningEvidence(for error: Error?, hasClientHello: Bool) -> PinningFailureEvidence {
        guard hasClientHello else { return .unrelated }
        guard let error else { return .interrupted }
        switch error {
        case NIOSSLError.uncleanShutdown, ChannelError.eof: return .interrupted
        case NIOSSLError.handshakeFailed(.sslError(let stack)):
            if stack == [.eofDuringHandshake] { return .interrupted }
            let reasons = Set(stack.flatMap { $0.description.split { !$0.isLetter && !$0.isNumber && $0 != "_" }.map(String.init) })
            guard !reasons.contains("CERTIFICATE_VERIFY_FAILED") else { return .unrelated }
            let alerts: Set<String> = [
                "TLSV1_ALERT_UNKNOWN_CA", "SSLV3_ALERT_BAD_CERTIFICATE", "SSLV3_ALERT_CERTIFICATE_UNKNOWN",
                "SSLV3_ALERT_CERTIFICATE_EXPIRED", "SSLV3_ALERT_CERTIFICATE_REVOKED", "SSLV3_ALERT_UNSUPPORTED_CERTIFICATE",
            ]
            return reasons.isDisjoint(with: alerts) ? .unrelated : .certificateRejected
        default: return .unrelated
        }
    }
    static func certificateFailureReason(_ error: Error) -> String? {
        switch error {
        case let error as NIOSSLExtraError where error == .failedToValidateHostname: L10n.string("proxyFailure.certHostMismatch")
        case NIOSSLError.handshakeFailed(.sslError(let stack)) where stack.contains(where: { "\($0)".contains("CERTIFICATE_VERIFY_FAILED") }): L10n.string("proxyFailure.certUntrusted")
        default: nil
        }
    }
}

struct TLSHandshakeTimeout: Error {}

final class InterceptedConnect {
    static var handshakeFailedReason: String { L10n.string("proxyFailure.tlsHandshakeFailed") }
    static var handshakeTimeoutReason: String { L10n.string("proxyFailure.tlsHandshakeTimeout") }
    static var autoPassthroughNote: String { L10n.string("proxyFailure.autoPassthroughNote") }
    private final class HandshakeMonitor: ChannelInboundHandler, RemovableChannelHandler {
        typealias InboundIn = ByteBuffer
        private var onCompleted: (() -> Void)?, onFailure: ((Error?) -> Void)?
        init(onCompleted: @escaping () -> Void, onFailure: @escaping (Error?) -> Void) { (self.onCompleted, self.onFailure) = (onCompleted, onFailure) }
        func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
            if case TLSUserEvent.handshakeCompleted = event {
                let cb = onCompleted
                (onCompleted, onFailure) = (nil, nil)
                cb?()
            }
            context.fireUserInboundEventTriggered(event)
        }
        func errorCaught(context: ChannelHandlerContext, error: Error) {
            fail(error)
            context.fireErrorCaught(error)
        }
        func channelInactive(context: ChannelHandlerContext) {
            fail(nil)
            context.fireChannelInactive()
        }
        private func fail(_ error: Error?) {
            let cb = onFailure
            (onCompleted, onFailure) = (nil, nil)
            cb?(error)
        }
    }
    private final class ClientHelloProbe: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        typealias InboundOut = ByteBuffer
        private(set) var hasClientHello = false
        private var invalid = false, observed = 0, recordRemaining = 0, header: [UInt8] = [], handshake: [UInt8] = [], handshakeLength: Int?
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            observe(unwrapInboundIn(data))
            context.fireChannelRead(data)
        }
        private func observe(_ buffer: ByteBuffer) {
            guard !invalid, !hasClientHello else { return }
            for byte in buffer.readableBytesView {
                observed += 1
                guard observed <= 128 * 1024 else { return discard() }
                if recordRemaining == 0 {
                    header.append(byte)
                    if header.count == 5 {
                        let len = Int(header[3]) << 8 | Int(header[4])
                        guard header[0] == 0x16, header[1] == 0x03, (1...3).contains(header[2]), (1...16384).contains(len) else { return discard() }
                        recordRemaining = len
                        header.removeAll(keepingCapacity: true)
                    }
                } else {
                    if handshake.count < (handshakeLength ?? 4) {
                        handshake.append(byte)
                        if handshake.count == 4 {
                            let len = Int(handshake[1]) << 16 | Int(handshake[2]) << 8 | Int(handshake[3])
                            guard handshake[0] == 0x01, (41...65536).contains(len) else { return discard() }
                            handshakeLength = len + 4
                        }
                    }
                    recordRemaining -= 1
                    if recordRemaining == 0, handshake.count == handshakeLength {
                        hasClientHello = validClientHello()
                        return discard()
                    }
                }
            }
        }
        private func discard() {
            invalid = true
            header.removeAll(keepingCapacity: false)
            handshake.removeAll(keepingCapacity: false)
        }
        private func validClientHello() -> Bool {
            let h = handshake, n = h.count
            func u16(_ i: Int) -> Int { Int(h[i]) << 8 | Int(h[i + 1]) }
            guard n >= 45, h[4] == 0x03, (1...3).contains(h[5]), h[38] <= 32 else { return false }
            var i = 39 + Int(h[38])
            guard i + 2 <= n else { return false }
            let cipherLen = u16(i)
            guard cipherLen >= 2, cipherLen.isMultiple(of: 2) else { return false }
            i += 2 + cipherLen
            guard i < n, h[i] > 0 else { return false }
            i += 1 + Int(h[i])
            if i == n { return true }
            guard i + 2 <= n, i + 2 + u16(i) == n else { return false }
            i += 2
            while i < n {
                guard i + 4 <= n else { return false }
                i += 4 + u16(i + 2)
                guard i <= n else { return false }
            }
            return true
        }
    }
    private final class Sniffer: ChannelInboundHandler, RemovableChannelHandler {
        typealias InboundIn = ByteBuffer
        typealias InboundOut = ByteBuffer
        var onFirstBytes: ((Bool) -> Void)?, onClose: (() -> Void)?
        private var context: ChannelHandlerContext?, buffered: ByteBuffer?
        func handlerAdded(context: ChannelHandlerContext) { self.context = context }
        func handlerRemoved(context: ChannelHandlerContext) { (self.context, onFirstBytes, onClose) = (nil, nil, nil) }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var bytes = unwrapInboundIn(data)
            if buffered != nil {
                buffered!.writeBuffer(&bytes)
                return
            }
            guard let first = bytes.readableBytesView.first else { return }
            buffered = bytes
            let cb = onFirstBytes
            onFirstBytes = nil
            cb?(first == 0x16)
        }
        func channelInactive(context: ChannelHandlerContext) {
            let cb = onClose
            onClose = nil
            cb?()
            context.fireChannelInactive()
        }
        func errorCaught(context: ChannelHandlerContext, error: Error) { context.close(promise: nil) }
        func handOver(to handlers: [ChannelHandler]) throws {
            guard let context else { throw ChannelError.ioOnClosedChannel }
            let pipeline = context.pipeline.syncOperations
            try pipeline.addHandlers(handlers, position: .after(self))
            if let buffered {
                self.buffered = nil
                context.fireChannelRead(wrapInboundOut(buffered))
                context.fireChannelReadComplete()
            }
            pipeline.removeHandler(context: context, promise: nil)
        }
    }
    private let host: String, port: Int, environment: ProxyEnvironment, connector: UpstreamConnector, tlsContext: NIOSSLContext
    private let clientLookup: EventLoopFuture<ClientApp?>, inheritedConnection: ClientConnectionContext?, connectionFactory: UpstreamConnectionFactory?
    private let sniffer = Sniffer(), evidenceProbe = ClientHelloProbe()
    private var channel: Channel?, timeout: Scheduled<Void>?, tlsAttempted = false, settled = false
    init(host: String, port: Int, environment: ProxyEnvironment, connector: UpstreamConnector, tlsContext: NIOSSLContext,
         clientLookup: EventLoopFuture<ClientApp?>, inheritedConnection: ClientConnectionContext? = nil, connectionFactory: UpstreamConnectionFactory? = nil) {
        (self.host, self.port, self.environment, self.connector, self.tlsContext) = (host, port, environment, connector, tlsContext)
        (self.clientLookup, self.inheritedConnection, self.connectionFactory) = (clientLookup, inheritedConnection, connectionFactory)
    }
    var firstHandler: ChannelHandler { sniffer }
    func start(on channel: Channel) {
        self.channel = channel
        sniffer.onFirstBytes = { [self] isTLS in if isTLS { startInterception() } else { relayUntouched() } }
        sniffer.onClose = { [self] in
            environment.tls.pinningFailures.recordSuccess(host: host)
            settle()
        }
        timeout = channel.eventLoop.assumeIsolated().scheduleTask(in: environment.configuration.connectTimeout) { [self] in handshakeTimedOut() }
    }
    private func settle() {
        settled = true
        timeout?.cancel()
        timeout = nil
    }
    private func startInterception() {
        tlsAttempted = true
        guard let channel else { return }
        let connection = inheritedConnection ?? ClientConnectionContext(channel: channel, environment: environment, clientLookup: clientLookup)
        let monitor = HandshakeMonitor(
            onCompleted: { [self] in
                guard !settled else { return }
                connection.setDownstreamTLSVersion(ConnectionInfoReader.tlsVersion(of: channel))
                environment.tls.pinningFailures.recordSuccess(host: host)
                settle()
            },
            onFailure: { [self] in handshakeFailed($0) })
        let owner = NIOLoopBound(connection, eventLoop: channel.eventLoop), target = RequestTarget(host: host, port: port, originForm: "", defaultPort: 443)
        HTTP2Pipeline.installNegotiation(on: channel) { selected, channel in
            if selected == .http2 { return HTTP2Pipeline.installServer(on: channel, connection: owner.value, authority: target) }
            return channel.eventLoop.makeCompletedFuture {
                let conn = owner.value
                try channel.pipeline.syncOperations.addHandlers([
                    HTTPMessageTranslation.responseEncoder(), HTTP1TransferCodingFramer<HTTPResponseHead>(),
                    ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .forwardBytes)),
                    ProxyHandler(mode: .mitm(host: target.host, port: target.port), environment: conn.environment, inheritedClientLookup: conn.clientLookup, inheritedConnection: conn),
                ])
            }
        }.assumeIsolated().whenComplete { [self] installed in
            do {
                _ = try installed.get()
                try channel.pipeline.syncOperations.addHandlers([evidenceProbe, NIOSSLServerHandler(context: tlsContext), monitor], position: .after(sniffer))
                try sniffer.handOver(to: [])
            } catch {
                settle()
                channel.close(promise: nil)
            }
        }
    }
    private func handshakeFailed(_ error: Error?) {
        guard !settled else { return }
        settle()
        let config = environment.configuration, note: String?
        if config.autoPassthroughOnHandshakeFailure {
            let evidence = TLSInterception.pinningEvidence(for: error, hasClientHello: evidenceProbe.hasClientHello)
            let qualifies = environment.tls.pinningFailures.recordFailure(host: host, evidence: evidence, now: ProcessInfo.processInfo.systemUptime)
            if qualifies { environment.passthrough.insert(host) }
            note = qualifies ? Self.autoPassthroughNote : nil
        } else {
            environment.tls.pinningFailures.recordSuccess(host: host)
            note = L10n.format("proxyFailure.rootNotTrusted", config.productName)
        }
        recordFailure(reason: Self.handshakeFailedReason, note: note)
    }
    private func handshakeTimedOut() {
        timeout = nil
        guard !settled else { return }
        settle()
        environment.tls.pinningFailures.recordSuccess(host: host)
        if tlsAttempted { recordFailure(reason: Self.handshakeTimeoutReason, note: nil) }
        channel?.close(promise: nil)
    }
    private func recordFailure(reason: String, note: String?) {
        guard let store = environment.recording.activeStore else { return }
        let id = TunnelRecorder.recordFailure(store: store, host: host, port: port, client: nil, reason: reason, note: note)
        clientLookup.assumeIsolated().whenSuccess { app in if let app { store.update(id) { $0.client = app } } }
    }
    private func relayUntouched() {
        environment.tls.pinningFailures.recordSuccess(host: host)
        settle()
        guard let channel else { return }
        channel.setAutoRead(false)
        let recorder = environment.recording.activeStore.map { TunnelRecorder(store: $0, host: host, port: port, client: nil, eventLoop: channel.eventLoop) }
        if let recorder { clientLookup.assumeIsolated().whenSuccess { app in if let app { recorder.setClient(app) } } }
        let connecting = connectionFactory?(host, port, channel.eventLoop) ?? connector.connect(host: host, port: port, on: channel.eventLoop)
        let connection = inheritedConnection ?? ClientConnectionContext(channel: channel, environment: environment, clientLookup: clientLookup)
        connection.retainTransportWork(connecting).assumeIsolated().whenComplete { [self] result in
            switch result {
            case .failure(let error):
                recorder?.fail(UpstreamConnector.describe(error))
                channel.close(promise: nil)
            case .success(let upstream):
                guard channel.isActive else {
                    upstream.close(promise: nil)
                    return recorder?.fail(L10n.string("proxyFailure.clientDisconnected")) ?? ()
                }
                do { try GlueHandler.joinTunnel(client: channel, upstream: upstream, recorder: recorder) { try sniffer.handOver(to: [$0]) } }
                catch {
                    recorder?.fail(UpstreamConnector.describe(error))
                    upstream.close(promise: nil)
                    channel.close(promise: nil)
                }
            }
        }
    }
}
