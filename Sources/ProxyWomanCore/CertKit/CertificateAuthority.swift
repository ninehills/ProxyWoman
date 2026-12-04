import Crypto
import Foundation
import Security
import SwiftASN1
import X509

private typealias Cert = Certificate
private typealias DN = DistinguishedName
private typealias P256Key = P256.Signing.PrivateKey
enum CertKitError: Error, Equatable, Sendable { case invalidHost(String), corruptStore(String), ioFailure(String) }
struct LeafIdentity: Sendable { var certificateDER: [UInt8], privateKeyDER: [UInt8] }
typealias LeafCache = LRUCache<String, LeafIdentity>
typealias PeerCertificateInfo = CertificateSummary
struct CAStore: Sendable {
  let directory: URL
  var certificateURL: URL { directory.appendingPathComponent("root-ca.pem") }
  var privateKeyURL: URL { directory.appendingPathComponent("root-ca-key.pem") }
  func load() throws -> (certificatePEM: String, privateKeyPEM: String)? {
    let fm = FileManager.default, hc = fm.fileExists(atPath: certificateURL.path), hk = fm.fileExists(atPath: privateKeyURL.path)
    if !hc && !hk { return nil }
    guard hc && hk else { throw CertKitError.corruptStore("only one CA file exists in \(directory.path)") }
    do { return (try String(contentsOf: certificateURL, encoding: .utf8), try String(contentsOf: privateKeyURL, encoding: .utf8)) } catch { throw CertKitError.corruptStore("cannot read CA files: \(error)") }
  }
  func save(certificatePEM: String, privateKeyPEM: String) throws {
    do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) } catch { throw CertKitError.ioFailure("mkdir \(directory.path): \(error)") }
    try writeAtomic(Data(privateKeyPEM.utf8), privateKeyURL, 0o600)
    try writeAtomic(Data(certificatePEM.utf8), certificateURL, 0o644)
  }
  func remove() throws {
    for u in [privateKeyURL, certificateURL] { do { try FileManager.default.removeItem(at: u) } catch CocoaError.fileNoSuchFile {} catch { throw CertKitError.ioFailure("remove \(u.path): \(error)") } }
  }
  private func writeAtomic(_ data: Data, _ url: URL, _ mode: mode_t) throws {
    let tmp = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp"), fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL, mode)
    guard fd >= 0 else { throw CertKitError.ioFailure("open \(tmp.path): errno \(errno)") }
    var moved = false
    defer { if !moved { unlink(tmp.path) } }
    do {
      defer { close(fd) }
      guard fchmod(fd, mode) == 0 else { throw CertKitError.ioFailure("fchmod: errno \(errno)") }
      try data.withUnsafeBytes { buf in
        var off = 0
        while off < buf.count {
          let n = Darwin.write(fd, buf.baseAddress! + off, buf.count - off)
          if n < 0 { if errno == EINTR { continue } else { throw CertKitError.ioFailure("write: errno \(errno)") } }
          off += n
        }
      }
      guard fsync(fd) == 0 else { throw CertKitError.ioFailure("fsync: errno \(errno)") }
    }
    guard rename(tmp.path, url.path) == 0 else { throw CertKitError.ioFailure("rename \(url.path): errno \(errno)") }
    moved = true
  }
}
final class CertificateAuthority: Sendable {
  private let caKey: P256Key, issuer: DN, aki: AuthorityKeyIdentifier, leafKey = P256Key(), leafKeyDER: [UInt8], cache: LeafCache
  let rootCertificateDER: [UInt8], rootCertificatePEM: String, rootPrivateKeyPEM: String
  private init(_ caKey: P256Key, _ cert: Cert, cap: Int = 1000) throws {
    guard cert.publicKey == Cert.PublicKey(caKey.publicKey) else { throw CertKitError.corruptStore("root cert/key mismatch") }
    (self.caKey, issuer, leafKeyDER, cache) = (caKey, cert.subject, Array(leafKey.derRepresentation), LeafCache(capacity: cap))
    aki = .init(keyIdentifier: (try? cert.extensions.subjectKeyIdentifier)?.keyIdentifier ?? SubjectKeyIdentifier(hash: cert.publicKey).keyIdentifier)
    (rootCertificateDER, rootCertificatePEM, rootPrivateKeyPEM) = (try Self.der(cert), try cert.serializeAsPEM().pemString, caKey.pemRepresentation)
  }
  static func generate(commonName: String = "ProxyWoman CA") throws -> CertificateAuthority {
    let f = DateFormatter()
    (f.locale, f.dateFormat) = (Locale(identifier: "en_US_POSIX"), "yyyy-MM-dd")
    let k = P256Key(), pub = Cert.PublicKey(k.publicKey), nm = try DN { CommonName("\(commonName) (\(f.string(from: Date())))") }
    return try .init(k, try sign(nm, nm, pub, k, 3650, try .init {
      Critical(BasicConstraints.isCertificateAuthority(maxPathLength: 0))
      Critical(KeyUsage(keyCertSign: true, cRLSign: true))
      SubjectKeyIdentifier(hash: pub)
    }))
  }
  static func loadOrCreate(store: CAStore) throws -> CertificateAuthority {
    guard let s = try store.load() else {
      let ca = try generate()
      try store.save(certificatePEM: ca.rootCertificatePEM, privateKeyPEM: ca.rootPrivateKeyPEM)
      return ca
    }
    do { return try .init(.init(pemRepresentation: s.privateKeyPEM), .init(pemEncoded: s.certificatePEM)) }
    catch let e as CertKitError { throw e } catch { throw CertKitError.corruptStore("cannot parse stored CA: \(error)") }
  }
  func leaf(for host: String) throws -> LeafIdentity {
    let h = (host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host).lwr
    guard !h.isEmpty else { throw CertKitError.invalidHost(host) }
    if let hit = cache.get(h) { return hit }
    let san: GeneralName = IPBytes.parseRaw(h).map { .ipAddress(ASN1OctetString(contentBytes: $0[...])) } ?? .dnsName(h)
    let cert = try Self.sign(try DN { CommonName(String(h.prefix(64))) }, issuer, .init(leafKey.publicKey), caKey, 365, try .init {
      Critical(BasicConstraints.notCertificateAuthority)
      Critical(KeyUsage(digitalSignature: true))
      try ExtendedKeyUsage([.serverAuth])
      SubjectAlternativeNames([san])
      aki
    })
    return cache.insertIfAbsent(.init(certificateDER: try Self.der(cert), privateKeyDER: leafKeyDER), for: h)
  }
  private static func sign(_ sub: DN, _ iss: DN, _ pub: Cert.PublicKey, _ key: P256Key, _ days: TimeInterval, _ exts: Cert.Extensions) throws -> Cert {
    let now = Date()
    return try Cert(version: .v3, serialNumber: .init(), publicKey: pub, notValidBefore: now - 86400, notValidAfter: now + days * 86400, issuer: iss, subject: sub, signatureAlgorithm: .ecdsaWithSHA256, extensions: exts, issuerPrivateKey: .init(key))
  }
  private static func der(_ c: Cert) throws -> [UInt8] {
    var s = DER.Serializer()
    try s.serialize(c)
    return s.serializedBytes
  }
}
struct CertificateMetadata: Sendable {
  let commonName: String, serialNumberPrefix: String, validFrom: Date, validUntil: Date
  init(pemEncoded: String) throws {
    let c = try Cert(pemEncoded: pemEncoded)
    guard let sec = SecCertificateCreateWithData(nil, Data(try c.serializeAsPEM().derBytes) as CFData) else { throw TrustError.invalidCertificate }
    (commonName, serialNumberPrefix, validFrom, validUntil) = (SecCertificateCopySubjectSummary(sec) as String? ?? "\(c.subject)", String(CertificateSummary.hex(c.serialNumber.bytes).prefix(8)), c.notValidBefore, c.notValidAfter)
  }
}
extension CertificateSummary {
  init(der: [UInt8]) throws {
    let c = try Cert(derEncoded: der), iss = Self.rdns(c.issuer), sub = Self.rdns(c.subject)
    self.init(
      subject: "\(c.subject)", issuer: "\(c.issuer)", serialNumber: Self.hex(c.serialNumber.bytes),
      sha256Fingerprint: Self.hex(SHA256.hash(data: der)), notBefore: c.notValidBefore, notAfter: c.notValidAfter,
      version: c.version == .v1 ? 1 : (c.version == .v3 ? 3 : nil), sha1Fingerprint: Self.hex(Insecure.SHA1.hash(data: der)),
      issuerCommonName: iss.0, issuerOrganization: iss.1, issuerCountry: iss.2,
      subjectCommonName: sub.0, subjectOrganization: sub.1, subjectCountry: sub.2, subjectAlternativeNames: Self.sans(c),
      publicKey: Self.describe(keyDescription: "\(c.publicKey)", bytes: c.publicKey.subjectPublicKeyInfoBytes),
      signature: Self.describe(signatureAlgorithm: "\(c.signatureAlgorithm)", bytes: c.signature.rawRepresentation))
  }
  private static let digits = Array("0123456789ABCDEF".utf8)
  static func hex<S: Sequence>(_ bs: S) -> String where S.Element == UInt8 { String(decoding: bs.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 0x0F)]] }, as: UTF8.self) }
  static func describe(signatureAlgorithm d: String, bytes: [UInt8]) -> String { "\(d.hasPrefix("SignatureAlgorithm.") && d.count > 19 ? String(d.dropFirst(19)) : "unknown") \(hex(bytes))" }
  static func describe<S: Sequence>(keyDescription name: String, bytes: S) -> String where S.Element == UInt8 {
    let b = name.hasSuffix(".PublicKey") ? String(name.dropLast(10)) : name
    let p: (String, Int)? = if b.hasPrefix("RSA"), let sz = Int(b.dropFirst(3)), sz > 0 { ("RSA", sz) } else { ["P256": 256, "P384": 384, "P521": 521, "Ed25519": 256][b].map { (b, $0) } }
    return p.map { "\($0.0) \($0.1) \(hex(bytes))" } ?? "unknown \(hex(bytes))"
  }
  private static func rdns(_ n: DN) -> (String, String, String) {
    func a(_ oid: ASN1ObjectIdentifier) -> String { n.flatMap { $0 }.first { $0.type == oid }.flatMap { String($0.value) } ?? "" }
    return (a(.RDNAttributeType.commonName), a(.RDNAttributeType.organizationName), a(.RDNAttributeType.countryName))
  }
  private static func sans(_ c: Cert) -> [String] {
    ((try? c.extensions.subjectAlternativeNames) ?? nil)?.compactMap {
      switch $0 {
      case .dnsName(let v), .rfc822Name(let v), .uniformResourceIdentifier(let v): return v
      case .ipAddress(let o):
        let b = Array(o.bytes)
        if b.count == 4 { return b.map(String.init).joined(separator: ".") }
        if b.count == 16 { return stride(from: 0, to: 16, by: 2).map { String(Int(b[$0]) << 8 | Int(b[$0 + 1]), radix: 16) }.joined(separator: ":") }
        return nil
      default: return nil
      }
    } ?? []
  }
}
enum TrustError: Error, Equatable, Sendable, LocalizedError {
  case keychainAdd(OSStatus), trustSettings(OSStatus), invalidCertificate
  var systemDetail: String? {
    switch self {
    case .keychainAdd(let s), .trustSettings(let s): (SecCopyErrorMessageString(s, nil) as String?).flatMap { $0.isEmpty ? nil : $0 }
    case .invalidCertificate: nil
    }
  }
  var message: String {
    let d = systemDetail.map { ": \($0)" } ?? ""
    switch self {
    case .keychainAdd(let s): return "Couldn't add the certificate to the keychain (OSStatus \(s))" + d
    case .trustSettings(let s): return "Couldn't set certificate trust (OSStatus \(s)); authorization may have been cancelled" + d
    case .invalidCertificate: return "The certificate data is invalid"
    }
  }
  var errorDescription: String? { message }
}
enum TrustManager {
  static let trustCheckHost = "trust-check.invalid"
  static func isTrusted(ca: CertificateAuthority) -> Bool { evaluate(ca: ca, anchors: nil) }
  static func evaluate(ca: CertificateAuthority, anchors: [SecCertificate]?) -> Bool {
    var trust: SecTrust?
    guard let leaf = try? ca.leaf(for: trustCheckHost), let lc = cert(leaf.certificateDER), let rc = cert(ca.rootCertificateDER),
      SecTrustCreateWithCertificates([lc, rc] as CFArray, SecPolicyCreateSSL(true, trustCheckHost as CFString), &trust) == errSecSuccess,
      let trust else { return false }
    SecTrustSetNetworkFetchAllowed(trust, false)
    if let anchors {
      SecTrustSetAnchorCertificates(trust, anchors as CFArray)
      SecTrustSetAnchorCertificatesOnly(trust, true)
    }
    return SecTrustEvaluateWithError(trust, nil)
  }
  static func sslTrustSettings() -> CFArray { [[kSecTrustSettingsPolicy: SecPolicyCreateSSL(true, nil), kSecTrustSettingsResult: NSNumber(value: SecTrustSettingsResult.trustRoot.rawValue)]] as CFArray }
  static func installAndTrust(rootDER: [UInt8]) throws {
    guard let c = cert(rootDER) else { throw TrustError.invalidCertificate }
    let add = SecItemAdd([kSecClass: kSecClassCertificate, kSecValueRef: c] as CFDictionary, nil)
    guard add == errSecSuccess || add == errSecDuplicateItem else { throw TrustError.keychainAdd(add) }
    let st = SecTrustSettingsSetTrustSettings(c, .user, sslTrustSettings())
    guard st == errSecSuccess else { throw TrustError.trustSettings(st) }
  }
  static func removeTrust(rootDER: [UInt8]) throws {
    guard let c = cert(rootDER) else { throw TrustError.invalidCertificate }
    let st = SecTrustSettingsRemoveTrustSettings(c, .user)
    guard st == errSecSuccess || st == errSecItemNotFound else { throw TrustError.trustSettings(st) }
  }
  private static func cert(_ der: [UInt8]) -> SecCertificate? { SecCertificateCreateWithData(nil, Data(der) as CFData) }
}
