import Crypto
import Foundation
import Security
import Testing
import X509
@testable import ProxyWomanCore

@Suite struct CertKitTests {
    private static let p256FixtureDER: [UInt8] = Array(Data(base64Encoded: """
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

    private static let rsaFixtureDER: [UInt8] = Array(Data(base64Encoded: """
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

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("certkit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func evaluates(_ leaf: LeafIdentity, host: String, ca: CertificateAuthority) throws -> Bool {
        let leafCert = try #require(SecCertificateCreateWithData(nil, Data(leaf.certificateDER) as CFData))
        let rootCert = try #require(SecCertificateCreateWithData(nil, Data(ca.rootCertificateDER) as CFData))
        var trust: SecTrust?
        #expect(SecTrustCreateWithCertificates([leafCert] as CFArray, SecPolicyCreateSSL(true, host as CFString), &trust) == errSecSuccess)
        let t = try #require(trust)
        #expect(SecTrustSetAnchorCertificates(t, [rootCert] as CFArray) == errSecSuccess)
        SecTrustSetAnchorCertificatesOnly(t, true)
        return SecTrustEvaluateWithError(t, nil)
    }

    @Test func rootAndLeafIssuanceAndTrustPolicy() async throws {
        let ca = try CertificateAuthority.generate(commonName: "Test CA")
        let other = try CertificateAuthority.generate()
        let root = try Certificate(derEncoded: ca.rootCertificateDER)
        #expect(ca.rootCertificatePEM.hasPrefix("-----BEGIN CERTIFICATE-----"))
        #expect(ca.rootPrivateKeyPEM.contains("PRIVATE KEY"))
        #expect(try Certificate(pemEncoded: ca.rootCertificatePEM) == root)
        #expect(root.subject == root.issuer && root.subject.description.hasPrefix("CN=Test CA ("))
        #expect(try root.extensions.basicConstraints == .isCertificateAuthority(maxPathLength: 0))
        #expect(try root.extensions.keyUsage == KeyUsage(keyCertSign: true, cRLSign: true))
        let rootYears = root.notValidAfter.timeIntervalSince(root.notValidBefore) / 86400 / 365
        #expect(rootYears > 10 && rootYears < 10.1)

        let dnsLeaf = try ca.leaf(for: "api.example.com")
        #expect(try evaluates(dnsLeaf, host: "api.example.com", ca: ca))
        #expect(try !evaluates(dnsLeaf, host: "other.example.com", ca: ca))
        #expect(try !evaluates(dnsLeaf, host: "api.example.com", ca: other))
        let cert = try Certificate(derEncoded: dnsLeaf.certificateDER)
        #expect(Array(try #require(try cert.extensions.extendedKeyUsage)) == [.serverAuth])
        #expect(try cert.extensions.keyUsage == KeyUsage(digitalSignature: true))
        #expect(try cert.extensions.basicConstraints == .notCertificateAuthority)
        #expect(try cert.extensions.authorityKeyIdentifier?.keyIdentifier == root.extensions.subjectKeyIdentifier?.keyIdentifier)
        #expect(Array(try #require(try cert.extensions.subjectAlternativeNames)) == [.dnsName("api.example.com")])
        let span = cert.notValidAfter.timeIntervalSince(cert.notValidBefore)
        #expect(abs(span - 366 * 86400) < 120 && span <= 398 * 86400)

        let v4 = try ca.leaf(for: "127.0.0.1")
        let v6 = try ca.leaf(for: "[::1]")
        #expect(try evaluates(v4, host: "127.0.0.1", ca: ca))
        #expect(try evaluates(v6, host: "::1", ca: ca))
        #expect(dnsLeaf.privateKeyDER == v4.privateKeyDER)
        let key = try P256.Signing.PrivateKey(derRepresentation: dnsLeaf.privateKeyDER)
        #expect(cert.publicKey == Certificate.PublicKey(key.publicKey))

        let longHost = "\(String(repeating: "a", count: 60)).\(String(repeating: "b", count: 60)).example.com"
        let longCert = try Certificate(derEncoded: try ca.leaf(for: longHost).certificateDER)
        #expect(longCert.subject.description == "CN=\(String(longHost.prefix(64)))")
        #expect(Array(try #require(try longCert.extensions.subjectAlternativeNames)) == [.dnsName(longHost)])
        #expect(throws: CertKitError.self) { try ca.leaf(for: "") }

        #expect(try ca.leaf(for: "API.Example.com").certificateDER == dnsLeaf.certificateDER)
        let raced = try await withThrowingTaskGroup(of: [UInt8].self) { group in
            for _ in 0..<12 { group.addTask { try ca.leaf(for: "race.example.com").certificateDER } }
            var set = Set<[UInt8]>()
            for try await der in group { set.insert(der) }
            return set
        }
        let expectedRace = try ca.leaf(for: "race.example.com").certificateDER
        #expect(raced.count == 1 && raced.first == expectedRace)
    }

    @Test func leafCacheLRUAndStorePersistence() throws {
        let cache = LeafCache(capacity: 2)
        let id = { (n: UInt8) in LeafIdentity(certificateDER: [n], privateKeyDER: [n]) }
        #expect(cache.insertIfAbsent(id(1), for: "a").certificateDER == [1])
        #expect(cache.insertIfAbsent(id(9), for: "a").certificateDER == [1])
        _ = cache.insertIfAbsent(id(2), for: "b")
        #expect(cache.get("a") != nil)
        _ = cache.insertIfAbsent(id(3), for: "c")
        #expect(cache.count == 2 && cache.get("b") == nil && cache.get("a")?.certificateDER == [1])

        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let caDir = root.appendingPathComponent("CA")
        let store = CAStore(directory: caDir)
        #expect(try store.load() == nil)
        let first = try CertificateAuthority.loadOrCreate(store: store)
        let second = try CertificateAuthority.loadOrCreate(store: store)
        #expect(first.rootCertificateDER == second.rootCertificateDER)
        #expect(try evaluates(try second.leaf(for: "api.example.com"), host: "api.example.com", ca: first))
        let fm = FileManager.default
        #expect(try fm.attributesOfItem(atPath: caDir.path)[.posixPermissions] as? Int == 0o700)
        #expect(try fm.attributesOfItem(atPath: store.privateKeyURL.path)[.posixPermissions] as? Int == 0o600)
        #expect(try fm.attributesOfItem(atPath: store.certificateURL.path)[.posixPermissions] as? Int == 0o644)

        try store.save(certificatePEM: "garbage", privateKeyPEM: "garbage")
        #expect(throws: CertKitError.self) { try CertificateAuthority.loadOrCreate(store: store) }
        #expect(try store.load()?.certificatePEM == "garbage")

        try store.save(certificatePEM: first.rootCertificatePEM, privateKeyPEM: try CertificateAuthority.generate().rootPrivateKeyPEM)
        #expect(throws: CertKitError.self) { try CertificateAuthority.loadOrCreate(store: store) }

        try fm.removeItem(at: store.privateKeyURL)
        #expect(throws: CertKitError.self) { try store.load() }
        try store.remove()
        try store.remove()
        #expect(try store.load() == nil)
    }

    @Test func peerCertificateInfoMetadataAndTrustManager() throws {
        let p256 = try PeerCertificateInfo(der: Self.p256FixtureDER)
        #expect(p256.version == 3 && p256.serialNumber == "0A1B2C")
        #expect(p256.sha1Fingerprint == "402AEB51BE95B8A84767B10296CC61D376D6D63F")
        #expect(p256.sha256Fingerprint == "D5D2E1395881A95F1EE46557E550F9AE1114D12F4F192CAC4E9F94EBB5EB9507")
        #expect(p256.subjectCommonName == "fixture.example.test" && p256.subjectOrganization == "Fixture Org" && p256.subjectCountry == "US")
        #expect(p256.issuerCommonName == "fixture.example.test" && p256.issuerOrganization == "Fixture Org" && p256.issuerCountry == "US")
        #expect(p256.subjectAlternativeNames == ["fixture.example.test", "*.fixture.example.test", "192.0.2.7", "a@fixture.example.test"])
        #expect(p256.publicKey.hasPrefix("P256 256 04") && p256.publicKey.split(separator: " ").last?.count == 130)
        #expect(p256.signature.hasPrefix("ecdsaWithSHA256 3044"))

        let rsa = try PeerCertificateInfo(der: Self.rsaFixtureDER)
        #expect(rsa.version == 1 && rsa.subjectCommonName == "rsa.example.test" && rsa.subjectAlternativeNames.isEmpty)
        let rsaHex = String(try #require(rsa.publicKey.split(separator: " ").last))
        #expect(rsa.publicKey.hasPrefix("RSA 2048 3082") && rsaHex.count == 540 && !rsaHex.contains("06092A864886F70D010101"))
        #expect(rsa.signature.hasPrefix("sha256WithRSAEncryption "))

        let b: [UInt8] = [0x0A, 0xFF]
        #expect(PeerCertificateInfo.describe(keyDescription: "Mystery.PublicKey", bytes: b) == "unknown 0AFF")
        #expect(PeerCertificateInfo.describe(keyDescription: "RSA0.PublicKey", bytes: b) == "unknown 0AFF")
        #expect(PeerCertificateInfo.describe(keyDescription: "RSA4096.PublicKey", bytes: b) == "RSA 4096 0AFF")
        #expect(PeerCertificateInfo.describe(keyDescription: "Ed25519.PublicKey", bytes: b) == "Ed25519 256 0AFF")
        #expect(PeerCertificateInfo.describe(signatureAlgorithm: "SignatureAlgorithm.", bytes: b) == "unknown 0AFF")
        #expect(PeerCertificateInfo.describe(signatureAlgorithm: "SignatureAlgorithm.ed25519", bytes: b) == "ed25519 0AFF")
        #expect(PeerCertificateInfo.hex([0x00, 0x0F, 0xA0, 0xFF]) == "000FA0FF")
        #expect(throws: (any Error).self) { try PeerCertificateInfo(der: [0x01, 0x02]) }

        let ca = try CertificateAuthority.generate(commonName: "Meta CA")
        let meta = try CertificateMetadata(pemEncoded: ca.rootCertificatePEM)
        #expect(meta.commonName.hasPrefix("Meta CA") && meta.serialNumberPrefix.count <= 8 && meta.validFrom < meta.validUntil)
        #expect(throws: (any Error).self) { try CertificateMetadata(pemEncoded: "invalid") }

        #expect(!TrustManager.isTrusted(ca: ca))
        let rootSec = try #require(SecCertificateCreateWithData(nil, Data(ca.rootCertificateDER) as CFData))
        let otherSec = try #require(SecCertificateCreateWithData(nil, Data(try CertificateAuthority.generate().rootCertificateDER) as CFData))
        #expect(TrustManager.evaluate(ca: ca, anchors: [rootSec]))
        #expect(!TrustManager.evaluate(ca: ca, anchors: [otherSec]))
        let settings = try #require(TrustManager.sslTrustSettings() as? [[String: Any]])
        let policy = try #require(settings.first?[kSecTrustSettingsPolicy])
        let props = try #require(SecPolicyCopyProperties(policy as! SecPolicy) as? [String: Any])
        #expect(props[kSecPolicyOid as String] as? String == kSecPolicyAppleSSL as String)
        #expect((settings.first?[kSecTrustSettingsResult] as? NSNumber)?.uint32Value == SecTrustSettingsResult.trustRoot.rawValue)
        #expect(TrustError.invalidCertificate.message == "The certificate data is invalid")
        #expect(TrustError.keychainAdd(-25299).message.hasPrefix("Couldn't add the certificate to the keychain (OSStatus -25299)"))
        #expect(TrustError.trustSettings(-128).localizedDescription == TrustError.trustSettings(-128).message)
    }
}
