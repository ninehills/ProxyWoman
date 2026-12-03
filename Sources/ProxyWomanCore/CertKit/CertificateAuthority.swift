import Crypto
import Foundation
import os
import Security
import SwiftASN1
import X509

public enum CertKitError: Error, Equatable, Sendable { case invalidHost(String), corruptStore(String), ioFailure(String) }
public struct LeafIdentity: Sendable {
    public var certificateDER: [UInt8], privateKeyDER: [UInt8]
    public init(certificateDER: [UInt8], privateKeyDER: [UInt8]) { (self.certificateDER, self.privateKeyDER) = (certificateDER, privateKeyDER) }
}

final class LeafCache: Sendable {
    private let capacity: Int, state = OSAllocatedUnfairLock(initialState: (entries: [String: (id: LeafIdentity, used: UInt64)](), tick: UInt64(0)))
    init(capacity: Int = 1000) { self.capacity = max(1, capacity) }
    var count: Int { state.withLock { $0.entries.count } }
    func get(_ host: String) -> LeafIdentity? {
        state.withLock { s in
            guard var e = s.entries[host] else { return nil }
            s.tick += 1
            e.used = s.tick
            s.entries[host] = e
            return e.id
        }
    }
    func insertIfAbsent(_ identity: LeafIdentity, for host: String) -> LeafIdentity {
        state.withLock { s in
            s.tick += 1
            if var e = s.entries[host] {
                e.used = s.tick
                s.entries[host] = e
                return e.id
            }
            s.entries[host] = (identity, s.tick)
            if s.entries.count > capacity, let oldest = s.entries.min(by: { $0.value.used < $1.value.used })?.key { s.entries.removeValue(forKey: oldest) }
            return identity
        }
    }
}

public struct CAStore: Sendable {
    public let directory: URL
    public init(directory: URL) { self.directory = directory }
    public var certificateURL: URL { directory.appendingPathComponent("root-ca.pem") }
    var privateKeyURL: URL { directory.appendingPathComponent("root-ca-key.pem") }
    public func load() throws -> (certificatePEM: String, privateKeyPEM: String)? {
        let fm = FileManager.default, hasCert = fm.fileExists(atPath: certificateURL.path), hasKey = fm.fileExists(atPath: privateKeyURL.path)
        if !hasCert && !hasKey { return nil }
        guard hasCert && hasKey else { throw CertKitError.corruptStore("only one of root-ca.pem and root-ca-key.pem exists in \(directory.path)") }
        do { return (try String(contentsOf: certificateURL, encoding: .utf8), try String(contentsOf: privateKeyURL, encoding: .utf8)) }
        catch { throw CertKitError.corruptStore("cannot read CA files: \(error)") }
    }
    public func save(certificatePEM: String, privateKeyPEM: String) throws {
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        catch { throw CertKitError.ioFailure("cannot create \(directory.path): \(error)") }
        try writeAtomic(Data(privateKeyPEM.utf8), to: privateKeyURL, mode: 0o600)
        try writeAtomic(Data(certificatePEM.utf8), to: certificateURL, mode: 0o644)
    }
    public func remove() throws {
        for url in [privateKeyURL, certificateURL] {
            do { try FileManager.default.removeItem(at: url) }
            catch CocoaError.fileNoSuchFile { continue }
            catch { throw CertKitError.ioFailure("cannot remove \(url.path): \(error)") }
        }
    }
    private func writeAtomic(_ data: Data, to url: URL, mode: mode_t) throws {
        let tmp = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL, mode)
        guard fd >= 0 else { throw CertKitError.ioFailure("cannot create \(tmp.path): errno \(errno)") }
        do {
            defer { close(fd) }
            guard fchmod(fd, mode) == 0 else { throw CertKitError.ioFailure("fchmod: errno \(errno)") }
            try data.withUnsafeBytes { buf in
                var offset = 0
                while offset < buf.count {
                    let n = Darwin.write(fd, buf.baseAddress! + offset, buf.count - offset)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw CertKitError.ioFailure("write: errno \(errno)")
                    }
                    offset += n
                }
            }
            guard fsync(fd) == 0 else { throw CertKitError.ioFailure("fsync: errno \(errno)") }
        } catch {
            unlink(tmp.path)
            throw error
        }
        guard rename(tmp.path, url.path) == 0 else {
            unlink(tmp.path)
            throw CertKitError.ioFailure("rename to \(url.path): errno \(errno)")
        }
    }
}

public final class CertificateAuthority: Sendable {
    private let caKey: P256.Signing.PrivateKey, issuerName: DistinguishedName, authorityKeyIdentifier: AuthorityKeyIdentifier
    private let leafKey = P256.Signing.PrivateKey(), leafKeyDER: [UInt8], cache: LeafCache
    public let rootCertificateDER: [UInt8], rootCertificatePEM: String, rootPrivateKeyPEM: String
    private init(caKey: P256.Signing.PrivateKey, certificate: Certificate, leafCacheCapacity: Int = 1000) throws {
        guard certificate.publicKey == Certificate.PublicKey(caKey.publicKey) else { throw CertKitError.corruptStore("root certificate does not match the private key") }
        (self.caKey, self.issuerName) = (caKey, certificate.subject)
        let keyID = (try? certificate.extensions.subjectKeyIdentifier)?.keyIdentifier ?? SubjectKeyIdentifier(hash: certificate.publicKey).keyIdentifier
        self.authorityKeyIdentifier = AuthorityKeyIdentifier(keyIdentifier: keyID)
        (self.leafKeyDER, self.cache) = (Array(leafKey.derRepresentation), LeafCache(capacity: leafCacheCapacity))
        (self.rootCertificateDER, self.rootCertificatePEM, self.rootPrivateKeyPEM) = (try Self.serializeDER(certificate), try certificate.serializeAsPEM().pemString, caKey.pemRepresentation)
    }
    public static func generate(commonName: String = "ProxyWoman CA") throws -> CertificateAuthority {
        let formatter = DateFormatter()
        (formatter.locale, formatter.dateFormat) = (Locale(identifier: "en_US_POSIX"), "yyyy-MM-dd")
        let key = P256.Signing.PrivateKey(), publicKey = Certificate.PublicKey(key.publicKey)
        let name = try DistinguishedName { CommonName("\(commonName) (\(formatter.string(from: Date())))") }
        let cert = try sign(subject: name, issuer: name, publicKey: publicKey, issuerKey: key, days: 10 * 365, extensions: try Certificate.Extensions {
            Critical(BasicConstraints.isCertificateAuthority(maxPathLength: 0))
            Critical(KeyUsage(keyCertSign: true, cRLSign: true))
            SubjectKeyIdentifier(hash: publicKey)
        })
        return try CertificateAuthority(caKey: key, certificate: cert)
    }
    public static func loadOrCreate(store: CAStore) throws -> CertificateAuthority {
        guard let stored = try store.load() else {
            let ca = try generate()
            try store.save(certificatePEM: ca.rootCertificatePEM, privateKeyPEM: ca.rootPrivateKeyPEM)
            return ca
        }
        do {
            return try CertificateAuthority(caKey: try P256.Signing.PrivateKey(pemRepresentation: stored.privateKeyPEM), certificate: try Certificate(pemEncoded: stored.certificatePEM))
        } catch let error as CertKitError { throw error }
        catch { throw CertKitError.corruptStore("cannot parse stored CA: \(error)") }
    }
    public func leaf(for host: String) throws -> LeafIdentity {
        let normalized = (host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host).lowercased()
        guard !normalized.isEmpty else { throw CertKitError.invalidHost(host) }
        if let cached = cache.get(normalized) { return cached }
        return cache.insertIfAbsent(try issueLeaf(for: normalized), for: normalized)
    }
    private func issueLeaf(for host: String) throws -> LeafIdentity {
        let san: GeneralName = Self.ipAddressBytes(host).map { .ipAddress(ASN1OctetString(contentBytes: $0[...])) } ?? .dnsName(host)
        let cert = try Self.sign(
            subject: try DistinguishedName { CommonName(String(host.prefix(64))) },
            issuer: issuerName, publicKey: Certificate.PublicKey(leafKey.publicKey), issuerKey: caKey, days: 365,
            extensions: try Certificate.Extensions {
                Critical(BasicConstraints.notCertificateAuthority)
                Critical(KeyUsage(digitalSignature: true))
                try ExtendedKeyUsage([.serverAuth])
                SubjectAlternativeNames([san])
                authorityKeyIdentifier
            })
        return LeafIdentity(certificateDER: try Self.serializeDER(cert), privateKeyDER: leafKeyDER)
    }
    private static func sign(subject: DistinguishedName, issuer: DistinguishedName, publicKey: Certificate.PublicKey,
                             issuerKey: P256.Signing.PrivateKey, days: TimeInterval, extensions: Certificate.Extensions) throws -> Certificate {
        let now = Date()
        return try Certificate(version: .v3, serialNumber: Certificate.SerialNumber(), publicKey: publicKey,
                               notValidBefore: now - 86400, notValidAfter: now + days * 86400, issuer: issuer, subject: subject,
                               signatureAlgorithm: .ecdsaWithSHA256, extensions: extensions, issuerPrivateKey: Certificate.PrivateKey(issuerKey))
    }
    private static func serializeDER(_ cert: Certificate) throws -> [UInt8] {
        var serializer = DER.Serializer()
        try serializer.serialize(cert)
        return serializer.serializedBytes
    }
    private static func ipAddressBytes(_ host: String) -> [UInt8]? {
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 { return withUnsafeBytes(of: &v4) { Array($0) } }
        var v6 = in6_addr()
        return inet_pton(AF_INET6, host, &v6) == 1 ? withUnsafeBytes(of: &v6) { Array($0) } : nil
    }
}

public struct CertificateMetadata: Sendable {
    public let commonName: String, serialNumberPrefix: String, validFrom: Date, validUntil: Date
    public init(pemEncoded: String) throws {
        let cert = try Certificate(pemEncoded: pemEncoded), der = try cert.serializeAsPEM().derBytes
        guard let sec = SecCertificateCreateWithData(nil, Data(der) as CFData) else { throw TrustError.invalidCertificate }
        commonName = SecCertificateCopySubjectSummary(sec) as String? ?? String(describing: cert.subject)
        serialNumberPrefix = String(PeerCertificateInfo.hex(cert.serialNumber.bytes).prefix(8))
        (validFrom, validUntil) = (cert.notValidBefore, cert.notValidAfter)
    }
}

public struct PeerCertificateInfo: Sendable, Equatable {
    public var subject: String, issuer: String, serialNumber: String, sha256Fingerprint: String, sha1Fingerprint: String
    public var notBefore: Date, notAfter: Date, version: Int?
    public var issuerCommonName: String, issuerOrganization: String, issuerCountry: String
    public var subjectCommonName: String, subjectOrganization: String, subjectCountry: String
    public var subjectAlternativeNames: [String], publicKey: String, signature: String
    public init(der: [UInt8]) throws {
        let cert = try Certificate(derEncoded: der)
        (subject, issuer, serialNumber) = (String(describing: cert.subject), String(describing: cert.issuer), Self.hex(cert.serialNumber.bytes))
        (sha256Fingerprint, sha1Fingerprint) = (Self.hex(SHA256.hash(data: der)), Self.hex(Insecure.SHA1.hash(data: der)))
        (notBefore, notAfter, version) = (cert.notValidBefore, cert.notValidAfter, cert.version == .v1 ? 1 : (cert.version == .v3 ? 3 : nil))
        (issuerCommonName, issuerOrganization, issuerCountry) = (
            Self.attribute(.RDNAttributeType.commonName, in: cert.issuer), Self.attribute(.RDNAttributeType.organizationName, in: cert.issuer), Self.attribute(.RDNAttributeType.countryName, in: cert.issuer))
        (subjectCommonName, subjectOrganization, subjectCountry) = (
            Self.attribute(.RDNAttributeType.commonName, in: cert.subject), Self.attribute(.RDNAttributeType.organizationName, in: cert.subject), Self.attribute(.RDNAttributeType.countryName, in: cert.subject))
        subjectAlternativeNames = Self.alternativeNames(of: cert)
        publicKey = Self.describe(keyDescription: String(describing: cert.publicKey), bytes: cert.publicKey.subjectPublicKeyInfoBytes)
        signature = Self.describe(signatureAlgorithm: String(describing: cert.signatureAlgorithm), bytes: cert.signature.rawRepresentation)
    }
    private static let hexDigits = Array("0123456789ABCDEF".utf8)
    static func hex<Bytes: Sequence>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.underestimatedCount * 2)
        for b in bytes {
            out.append(hexDigits[Int(b >> 4)])
            out.append(hexDigits[Int(b & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }
    static func describe(signatureAlgorithm description: String, bytes: [UInt8]) -> String {
        let prefix = "SignatureAlgorithm."
        return "\(description.hasPrefix(prefix) && description.count > prefix.count ? String(description.dropFirst(prefix.count)) : "unknown") \(hex(bytes))"
    }
    static func describe<Bytes: Sequence>(keyDescription name: String, bytes: Bytes) -> String where Bytes.Element == UInt8 {
        let base = name.hasSuffix(".PublicKey") ? String(name.dropLast(".PublicKey".count)) : name
        let parsed: (String, Int)? = if base.hasPrefix("RSA"), let size = Int(base.dropFirst(3)), size > 0 { ("RSA", size) }
        else { ["P256": 256, "P384": 384, "P521": 521, "Ed25519": 256][base].map { (base, $0) } }
        guard let (algorithm, bits) = parsed else { return "unknown \(hex(bytes))" }
        return "\(algorithm) \(bits) \(hex(bytes))"
    }
    private static func attribute(_ type: ASN1ObjectIdentifier, in name: DistinguishedName) -> String {
        for rdn in name { for attr in rdn where attr.type == type { if let text = String(attr.value) { return text } } }
        return ""
    }
    private static func alternativeNames(of cert: Certificate) -> [String] {
        guard let names = (try? cert.extensions.subjectAlternativeNames) ?? nil else { return [] }
        return names.compactMap { name -> String? in
            switch name {
            case .dnsName(let v), .rfc822Name(let v), .uniformResourceIdentifier(let v): return v
            case .ipAddress(let octets):
                let b = Array(octets.bytes)
                if b.count == 4 { return b.map(String.init).joined(separator: ".") }
                guard b.count == 16 else { return nil }
                return stride(from: 0, to: 16, by: 2).map { String(format: "%x", Int(b[$0]) << 8 | Int(b[$0 + 1])) }.joined(separator: ":")
            default: return nil
            }
        }
    }
}

public enum TrustError: Error, Equatable, Sendable, LocalizedError {
    case keychainAdd(OSStatus), trustSettings(OSStatus), invalidCertificate
    public var systemDetail: String? {
        switch self {
        case .keychainAdd(let s), .trustSettings(let s):
            guard let t = SecCopyErrorMessageString(s, nil) as String?, !t.isEmpty else { return nil }
            return t
        case .invalidCertificate: return nil
        }
    }
    public var message: String {
        let detail = systemDetail.map { ": \($0)" } ?? ""
        switch self {
        case .keychainAdd(let s): return "Couldn't add the certificate to the keychain (OSStatus \(s))" + detail
        case .trustSettings(let s): return "Couldn't set certificate trust (OSStatus \(s)); authorization may have been cancelled" + detail
        case .invalidCertificate: return "The certificate data is invalid"
        }
    }
    public var errorDescription: String? { message }
}

public enum TrustManager {
    static let trustCheckHost = "trust-check.invalid"
    public static func isTrusted(ca: CertificateAuthority) -> Bool { evaluate(ca: ca, anchors: nil) }
    static func evaluate(ca: CertificateAuthority, anchors: [SecCertificate]?) -> Bool {
        var trust: SecTrust?
        guard let leaf = try? ca.leaf(for: trustCheckHost), let leafCert = makeCertificate(leaf.certificateDER),
              let root = makeCertificate(ca.rootCertificateDER),
              SecTrustCreateWithCertificates([leafCert, root] as CFArray, SecPolicyCreateSSL(true, trustCheckHost as CFString), &trust) == errSecSuccess,
              let trust else { return false }
        SecTrustSetNetworkFetchAllowed(trust, false)
        if let anchors {
            SecTrustSetAnchorCertificates(trust, anchors as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
        }
        return SecTrustEvaluateWithError(trust, nil)
    }
    static func sslTrustSettings() -> CFArray { [[kSecTrustSettingsPolicy: SecPolicyCreateSSL(true, nil), kSecTrustSettingsResult: NSNumber(value: SecTrustSettingsResult.trustRoot.rawValue)]] as CFArray }
    public static func installAndTrust(rootDER: [UInt8]) throws {
        guard let cert = makeCertificate(rootDER) else { throw TrustError.invalidCertificate }
        let addStatus = SecItemAdd([kSecClass: kSecClassCertificate, kSecValueRef: cert] as CFDictionary, nil)
        guard addStatus == errSecSuccess || addStatus == errSecDuplicateItem else { throw TrustError.keychainAdd(addStatus) }
        let trustStatus = SecTrustSettingsSetTrustSettings(cert, .user, sslTrustSettings())
        guard trustStatus == errSecSuccess else { throw TrustError.trustSettings(trustStatus) }
    }
    public static func removeTrust(rootDER: [UInt8]) throws {
        guard let cert = makeCertificate(rootDER) else { throw TrustError.invalidCertificate }
        let status = SecTrustSettingsRemoveTrustSettings(cert, .user)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw TrustError.trustSettings(status) }
    }
    private static func makeCertificate(_ der: [UInt8]) -> SecCertificate? { SecCertificateCreateWithData(nil, Data(der) as CFData) }
}
