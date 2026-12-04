import Crypto
import Foundation
import Security
import Testing
import X509
@testable import ProxyWomanCore

private typealias CA = CertificateAuthority
private typealias PCI = PeerCertificateInfo
private typealias TM = TrustManager

@Suite struct CertKitTests {
  private static let p256DER: [UInt8] = Array(Data(base64Encoded: """
MIIBzTCCAXSgAwIBAgIDChssMAoGCCqGSM49BAMCMEIxCzAJBgNVBAYTAlVTMRQwEgYDVQQKDAtG\
aXh0dXJlIE9yZzEdMBsGA1UEAwwUZml4dHVyZS5leGFtcGxlLnRlc3QwHhcNMjYxMDI1MTIyMDU3\
WhcNMzYxMDIyMTIyMDU3WjBCMQswCQYDVQQGEwJVUzEUMBIGA1UECgwLRml4dHVyZSBPcmcxHTAb\
BgNVBAMMFGZpeHR1cmUuZXhhbXBsZS50ZXN0MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEe7jP\
vzRLETbFPezL1Z5GsDI84RLw5+P6VuH/djN30DhxAF7B6A1vDYKfwGF4TsotgCj1PtXohNbh6Crx\
2WaVLKNZMFcwVQYDVR0RBE4wTIIUZml4dHVyZS5leGFtcGxlLnRlc3SCFiouZml4dHVyZS5leGFt\
cGxlLnRlc3SHBMAAAgeBFmFAZml4dHVyZS5leGFtcGxlLnRlc3QwCgYIKoZIzj0EAwIDRwAwRAIg\
AfmBtQBV81D/FGHMeWSqpPJ9bb865Q22o8TZQJci7wsCICQVPQJuLfW2ZKLZ9Acb8K1CZ7+m8Zi2\
BASsSGPQVCF+
""", options: .ignoreUnknownCharacters)!)
  private static let rsaDER: [UInt8] = Array(Data(base64Encoded: """
MIICsjCCAZoCCQCqyGJbGSVjazANBgkqhkiG9w0BAQsFADAbMRkwFwYDVQQDDBByc2EuZXhhbXBs\
ZS50ZXN0MB4XDTI2MTAyNTEyNTcyN1oXDTM2MTAyMjEyNTcyN1owGzEZMBcGA1UEAwwQcnNhLmV4\
YW1wbGUudGVzdDCCASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoCggEBANEPgW51/2uWSIcpi6V0\
+TzyNGyRPYmlq/Iqdganp5yxtoqGA1LHd8eFhl7JLHPkQuG6iRoByOkQaBeBkyyXjHRWWQiLaiJ7\
lw2cVLQ1dVg8e8fDdOXvOq8eU7Lng9uyEII+XtruB6B0eblANoz2oxXUBLcvJyPHpAuzI90UKZkJ\
FMwg+OWsQi0wDLgyPUKW08iFLzpxw/cAKeKNu6Fh/CncXr6aDTdZ6iZOetzZwidLmlWa4jsftnaV\
88YBjJP0J6bC+vbOr1xjhAWlVaiaE63WEmN4hTx8L0O2XNyOl04M20oTWf5KcHSnnNM6iNyr5xSw\
1wFu0HIX5k3808liu98CAwEAATANBgkqhkiG9w0BAQsFAAOCAQEAxBGyPyWxqv61XfegvKX1lo4H\
Kye3zm9ps2IEM9A3dhVu+hYHGYOiSDP2fy+7+Bj/2RbVfDu8yGDKWel4DFqwdGSytxr+FT30a0k5\
DTaMnHx4t056RSbfQkLgdFLOd7BSpgV1iJ6SOPMIQ14FLPZ8vii41mOyXP0mEuR473VTw6uXcc9w\
LW1dGSqNfGevjxPGWsFN98Ze5dQbGpcvfHIt82VBw2Hg9mJPof4yuS2gAK4RnUZ4jHSjrOZKfRAf\
7NSBc6CT5kJmpHHA/ypOj/m/+q7+1tfCugjrhm1+zFNvBEAdP7fF3emU/sO6vrAfPXBI94kk7n7A\
MXgI5faKSjPbNA==
""", options: .ignoreUnknownCharacters)!)

  private func sec(_ d: [UInt8]) throws -> SecCertificate { try #require(SecCertificateCreateWithData(nil, Data(d) as CFData)) }
  private func eval(_ l: LeafIdentity, _ h: String, _ ca: CA) throws -> Bool {
    var t: SecTrust?
    #expect(try SecTrustCreateWithCertificates([sec(l.certificateDER)] as CFArray, SecPolicyCreateSSL(true, h as CFString), &t) == errSecSuccess)
    let tr = try #require(t)
    #expect(try SecTrustSetAnchorCertificates(tr, [sec(ca.rootCertificateDER)] as CFArray) == errSecSuccess)
    SecTrustSetAnchorCertificatesOnly(tr, true)
    return SecTrustEvaluateWithError(tr, nil)
  }

  @Test func certKitEndToEnd() async throws {
    let ca = try CA.generate(commonName: "Test CA"), other = try CA.generate(), rDER = ca.rootCertificateDER, rPEM = ca.rootCertificatePEM
    let root = try Certificate(derEncoded: rDER), yrs = root.notValidAfter.timeIntervalSince(root.notValidBefore) / 86400 / 365
    #expect(try rPEM.hasPrefix("-----BEGIN CERTIFICATE-----") && ca.rootPrivateKeyPEM.contains("PRIVATE KEY") && Certificate(pemEncoded: rPEM) == root)
    #expect(root.subject == root.issuer && root.subject.description.hasPrefix("CN=Test CA (") && yrs > 10 && yrs < 10.1)
    #expect(try root.extensions.basicConstraints == .isCertificateAuthority(maxPathLength: 0) && root.extensions.keyUsage == KeyUsage(keyCertSign: true, cRLSign: true))

    let dns = try ca.leaf(for: "api.example.com"), c = try Certificate(derEncoded: dns.certificateDER), ex = c.extensions, sp = c.notValidAfter.timeIntervalSince(c.notValidBefore)
    #expect(try eval(dns, "api.example.com", ca) && !eval(dns, "other.example.com", ca) && !eval(dns, "api.example.com", other))
    #expect(try ex.extendedKeyUsage.map(Array.init) == [.serverAuth] && ex.keyUsage == KeyUsage(digitalSignature: true) && ex.basicConstraints == .notCertificateAuthority)
    #expect(try ex.authorityKeyIdentifier?.keyIdentifier == root.extensions.subjectKeyIdentifier?.keyIdentifier && ex.subjectAlternativeNames.map(Array.init) == [.dnsName("api.example.com")])
    #expect(abs(sp - 366 * 86400) < 120 && sp <= 398 * 86400)

    let v4 = try ca.leaf(for: "127.0.0.1"), v6 = try ca.leaf(for: "[::1]"), long = "\(String(repeating: "a", count: 60)).\(String(repeating: "b", count: 60)).example.com"
    let lc = try Certificate(derEncoded: ca.leaf(for: long).certificateDER)
    #expect(try eval(v4, "127.0.0.1", ca) && eval(v6, "::1", ca) && dns.privateKeyDER == v4.privateKeyDER)
    #expect(try c.publicKey == .init(P256.Signing.PrivateKey(derRepresentation: dns.privateKeyDER).publicKey) && ca.leaf(for: "API.Example.com").certificateDER == dns.certificateDER)
    #expect(try lc.subject.description == "CN=\(String(long.prefix(64)))" && lc.extensions.subjectAlternativeNames.map(Array.init) == [.dnsName(long)])
    #expect(throws: CertKitError.self) { try ca.leaf(for: "") }
    let raced = try await withThrowingTaskGroup(of: [UInt8].self) { g in
      for _ in 0..<12 { g.addTask { try ca.leaf(for: "race.example.com").certificateDER } }
      return try await g.reduce(into: Set<[UInt8]>()) { $0.insert($1) }
    }
    #expect(try raced == [ca.leaf(for: "race.example.com").certificateDER])

    let lru = LeafCache(capacity: 2), mk = { (n: UInt8) in LeafIdentity(certificateDER: [n], privateKeyDER: [n]) }
    #expect(lru.insertIfAbsent(mk(1), for: "a").certificateDER == [1] && lru.insertIfAbsent(mk(9), for: "a").certificateDER == [1])
    _ = lru.insertIfAbsent(mk(2), for: "b")
    #expect(lru.get("a") != nil)
    _ = lru.insertIfAbsent(mk(3), for: "c")
    #expect(lru.count == 2 && lru.get("b") == nil && lru.get("a")?.certificateDER == [1])

    let fm = FileManager.default, dir = fm.temporaryDirectory.appendingPathComponent("ck-\(UUID().uuidString)", isDirectory: true), caDir = dir.appendingPathComponent("CA"), st = CAStore(directory: caDir)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    #expect(try st.load() == nil)
    let f1 = try CA.loadOrCreate(store: st), f2 = try CA.loadOrCreate(store: st)
    #expect(try f1.rootCertificateDER == f2.rootCertificateDER && eval(f2.leaf(for: "api.example.com"), "api.example.com", f1))
    for (p, m) in [(caDir.path, 0o700), (st.privateKeyURL.path, 0o600), (st.certificateURL.path, 0o644)] { #expect(try fm.attributesOfItem(atPath: p)[.posixPermissions] as? Int == m) }
    try st.save(certificatePEM: "bad", privateKeyPEM: "bad")
    #expect(throws: CertKitError.self) { try CA.loadOrCreate(store: st) }
    #expect(try st.load()?.certificatePEM == "bad")
    try st.save(certificatePEM: f1.rootCertificatePEM, privateKeyPEM: other.rootPrivateKeyPEM)
    #expect(throws: CertKitError.self) { try CA.loadOrCreate(store: st) }
    try fm.removeItem(at: st.privateKeyURL)
    #expect(throws: CertKitError.self) { try st.load() }
    try st.remove()
    try st.remove()
    #expect(try st.load() == nil)

    let p = try PCI(der: Self.p256DER), r = try PCI(der: Self.rsaDER), rH = String(try #require(r.publicKey.split(separator: " ").last)), b: [UInt8] = [0x0A, 0xFF]
    #expect(p.version == 3 && p.serialNumber == "0A1B2C" && p.sha1Fingerprint == "402AEB51BE95B8A84767B10296CC61D376D6D63F")
    #expect(p.sha256Fingerprint == "D5D2E1395881A95F1EE46557E550F9AE1114D12F4F192CAC4E9F94EBB5EB9507" && p.subjectCountry == "US" && p.issuerCountry == "US")
    #expect(p.subjectCommonName == "fixture.example.test" && p.subjectOrganization == "Fixture Org" && p.issuerCommonName == p.subjectCommonName && p.issuerOrganization == p.subjectOrganization)
    #expect(p.subjectAlternativeNames == ["fixture.example.test", "*.fixture.example.test", "192.0.2.7", "a@fixture.example.test"])
    #expect(p.publicKey.hasPrefix("P256 256 04") && p.publicKey.split(separator: " ").last?.count == 130 && p.signature.hasPrefix("ecdsaWithSHA256 3044"))
    #expect(r.version == 1 && r.subjectCommonName == "rsa.example.test" && r.subjectAlternativeNames.isEmpty && r.signature.hasPrefix("sha256WithRSAEncryption "))
    #expect(r.publicKey.hasPrefix("RSA 2048 3082") && rH.count == 540 && !rH.contains("06092A864886F70D010101"))
    for (k, v) in [("Mystery.PublicKey", "unknown"), ("RSA0.PublicKey", "unknown"), ("RSA4096.PublicKey", "RSA 4096"), ("Ed25519.PublicKey", "Ed25519 256")] {
      #expect(PCI.describe(keyDescription: k, bytes: b) == "\(v) 0AFF")
    }
    #expect(PCI.describe(signatureAlgorithm: "SignatureAlgorithm.", bytes: b) == "unknown 0AFF" && PCI.describe(signatureAlgorithm: "SignatureAlgorithm.ed25519", bytes: b) == "ed25519 0AFF")
    #expect(PCI.hex([0x00, 0x0F, 0xA0, 0xFF]) == "000FA0FF")
    #expect(throws: (any Error).self) { try PCI(der: [0x01, 0x02]) }

    let meta = try CertificateMetadata(pemEncoded: rPEM)
    #expect(meta.commonName.hasPrefix("Test CA") && meta.serialNumberPrefix.count <= 8 && meta.validFrom < meta.validUntil)
    #expect(throws: (any Error).self) { try CertificateMetadata(pemEncoded: "invalid") }
    #expect(try !TM.isTrusted(ca: ca) && TM.evaluate(ca: ca, anchors: [sec(rDER)]) && !TM.evaluate(ca: ca, anchors: [sec(other.rootCertificateDER)]))
    let ss = try #require(TM.sslTrustSettings() as? [[String: Any]]), pol = try #require(ss.first?[kSecTrustSettingsPolicy]) as! SecPolicy, props = try #require(SecPolicyCopyProperties(pol) as? [String: Any])
    #expect(props[kSecPolicyOid as String] as? String == kSecPolicyAppleSSL as String && (ss.first?[kSecTrustSettingsResult] as? NSNumber)?.uint32Value == SecTrustSettingsResult.trustRoot.rawValue)
    #expect(TrustError.invalidCertificate.message == "The certificate data is invalid" && TrustError.trustSettings(-128).localizedDescription == TrustError.trustSettings(-128).message)
    #expect(TrustError.keychainAdd(-25299).message.hasPrefix("Couldn't add the certificate to the keychain (OSStatus -25299)"))
  }
}
