import Foundation
import Security
import CryptoKit

// MARK: - TLS Identity
// Manages the self-signed TLS certificate used by LocalServer for cross-device encryption.
// Generated once on first launch and persisted in the Keychain so the fingerprint stays
// stable across restarts (the user verifies it once during pairing).

enum TLSIdentityError: Error, LocalizedError {
    case keyGenerationFailed(CFError?)
    case keyExtractionFailed
    case signingFailed(CFError?)
    case certificateCreationFailed
    case keychainStoreFailed(OSStatus)
    case identityCreationFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .keyGenerationFailed(let err):
            return "TLS key generation failed: \(err.map { CFErrorCopyDescription($0) as String } ?? "unknown")"
        case .keyExtractionFailed:
            return "TLS public key extraction failed"
        case .signingFailed(let err):
            return "TLS certificate signing failed: \(err.map { CFErrorCopyDescription($0) as String } ?? "unknown")"
        case .certificateCreationFailed:
            return "Could not create SecCertificate from generated DER"
        case .keychainStoreFailed(let status):
            return "Keychain store failed (OSStatus \(status))"
        case .identityCreationFailed(let status):
            return "SecIdentityCreateWithCertificate failed (OSStatus \(status))"
        }
    }
}

enum TLSIdentityStore {
    private static let keyTag = Data("com.biscuits.localserver.tls.key.v1".utf8)
    private static let certLabel = "Biscuits Local Server TLS Certificate"
    private static let keyLabel = "Biscuits Local Server TLS Key"

    /// Returns the SecIdentity backing the local server, generating + persisting one if needed.
    static func getOrCreateIdentity() throws -> (identity: SecIdentity, fingerprint: String) {
        if let existing = loadFromKeychain() { return existing }
        return try generateAndStore()
    }

    // MARK: Keychain Load

    private static func loadFromKeychain() -> (identity: SecIdentity, fingerprint: String)? {
        let certQuery: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecAttrLabel as String: certLabel,
            kSecReturnRef as String: true,
        ]
        var certRef: CFTypeRef?
        guard SecItemCopyMatching(certQuery as CFDictionary, &certRef) == errSecSuccess,
              let certAny = certRef else { return nil }
        // SecItemCopyMatching with kSecReturnRef + kSecClassCertificate always
        // returns a SecCertificate, so the cast is unconditional. Conditional
        // downcast on a CF type emits a "will always succeed" error in modern
        // toolchains, so we force-cast through CFTypeRef.
        let cert = certAny as! SecCertificate

        var identity: SecIdentity?
        let status = SecIdentityCreateWithCertificate(nil, cert, &identity)
        guard status == errSecSuccess, let id = identity else { return nil }

        return (id, computeFingerprint(cert))
    }

    // MARK: Generate & Store

    private static func generateAndStore() throws -> (identity: SecIdentity, fingerprint: String) {
        // Wipe any half-written remnants from prior failed runs.
        deleteFromKeychain()

        // 1. Generate a fresh EC P-256 key pair, persisted in the keychain so
        //    SecIdentityCreateWithCertificate can later rebind it to the cert.
        let privateKeyAttrs: [String: Any] = [
            kSecAttrIsPermanent as String: true,
            kSecAttrApplicationTag as String: keyTag,
            kSecAttrLabel as String: keyLabel,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let keyAttrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecPrivateKeyAttrs as String: privateKeyAttrs,
        ]

        var cfError: Unmanaged<CFError>?
        guard let privateKey = SecKeyCreateRandomKey(keyAttrs as CFDictionary, &cfError) else {
            throw TLSIdentityError.keyGenerationFailed(cfError?.takeRetainedValue())
        }
        guard let publicKey = SecKeyCopyPublicKey(privateKey) else {
            throw TLSIdentityError.keyExtractionFailed
        }

        // 2. Build the self-signed X.509 DER blob.
        let certDER = try X509CertBuilder.buildSelfSignedCertificate(
            publicKey: publicKey,
            privateKey: privateKey,
            commonName: "Biscuits Local Server"
        )

        // 3. Wrap it as a SecCertificate.
        guard let cert = SecCertificateCreateWithData(nil, certDER as CFData) else {
            throw TLSIdentityError.certificateCreationFailed
        }

        // 4. Add the certificate to the keychain so it lives in the same store as the key.
        let addCertAttrs: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecValueRef as String: cert,
            kSecAttrLabel as String: certLabel,
        ]
        let addStatus = SecItemAdd(addCertAttrs as CFDictionary, nil)
        guard addStatus == errSecSuccess || addStatus == errSecDuplicateItem else {
            throw TLSIdentityError.keychainStoreFailed(addStatus)
        }

        // 5. Bind cert + key into a SecIdentity.
        var identity: SecIdentity?
        let idStatus = SecIdentityCreateWithCertificate(nil, cert, &identity)
        guard idStatus == errSecSuccess, let id = identity else {
            throw TLSIdentityError.identityCreationFailed(idStatus)
        }

        return (id, computeFingerprint(cert))
    }

    private static func deleteFromKeychain() {
        SecItemDelete([
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: keyTag,
        ] as CFDictionary)

        SecItemDelete([
            kSecClass as String: kSecClassCertificate,
            kSecAttrLabel as String: certLabel,
        ] as CFDictionary)
    }

    // MARK: Fingerprint

    /// SHA-256 fingerprint of the certificate's DER bytes, formatted as colon-separated hex.
    static func computeFingerprint(_ cert: SecCertificate) -> String {
        let data = SecCertificateCopyData(cert) as Data
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02X", $0) }.joined(separator: ":")
    }
}

// MARK: - ASN.1 DER Encoding
// A pared-down DER encoder, just enough to build a v3 X.509 certificate.

private enum ASN1 {
    static let INTEGER: UInt8 = 0x02
    static let BIT_STRING: UInt8 = 0x03
    static let OCTET_STRING: UInt8 = 0x04
    static let OBJECT_IDENTIFIER: UInt8 = 0x06
    static let UTF8STRING: UInt8 = 0x0C
    static let UTC_TIME: UInt8 = 0x17
    static let SEQUENCE: UInt8 = 0x30
    static let SET: UInt8 = 0x31

    /// Encode a length field per X.690 §8.1.3 (definite-length, short or long form).
    static func encodeLength(_ count: Int) -> Data {
        if count < 128 { return Data([UInt8(count)]) }
        var bytes: [UInt8] = []
        var n = count
        while n > 0 {
            bytes.insert(UInt8(n & 0xFF), at: 0)
            n >>= 8
        }
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }

    static func tlv(_ tag: UInt8, _ value: Data) -> Data {
        var d = Data([tag])
        d.append(encodeLength(value.count))
        d.append(value)
        return d
    }

    static func sequence(_ value: Data) -> Data { tlv(SEQUENCE, value) }
    static func set(_ value: Data) -> Data { tlv(SET, value) }
    static func octetString(_ value: Data) -> Data { tlv(OCTET_STRING, value) }
    static func utf8String(_ s: String) -> Data { tlv(UTF8STRING, Data(s.utf8)) }

    static func integer(_ v: Int) -> Data {
        var bytes: [UInt8] = []
        if v == 0 {
            bytes = [0]
        } else {
            var n = v
            while n > 0 {
                bytes.insert(UInt8(n & 0xFF), at: 0)
                n >>= 8
            }
            // Ensure positive sign by prepending a zero if MSB is set.
            if bytes[0] & 0x80 != 0 { bytes.insert(0, at: 0) }
        }
        return tlv(INTEGER, Data(bytes))
    }

    static func boolean(_ value: Bool) -> Data {
        tlv(0x01, Data([value ? 0xFF : 0x00]))
    }

    static func oid(_ elements: [Int]) -> Data {
        var bytes: [UInt8] = []
        bytes.append(UInt8(elements[0] * 40 + elements[1]))
        for e in elements.dropFirst(2) {
            var buf: [UInt8] = []
            var n = e
            buf.insert(UInt8(n & 0x7F), at: 0)
            n >>= 7
            while n > 0 {
                buf.insert(UInt8((n & 0x7F) | 0x80), at: 0)
                n >>= 7
            }
            bytes.append(contentsOf: buf)
        }
        return tlv(OBJECT_IDENTIFIER, Data(bytes))
    }

    static func bitString(_ value: Data, unusedBits: UInt8 = 0) -> Data {
        var v = Data([unusedBits])
        v.append(value)
        return tlv(BIT_STRING, v)
    }

    /// Shared UTC time formatter for ASN.1 UTCTime encoding. Creating a
    /// `DateFormatter` per call is expensive; this is reused across calls.
    private static let utcTimeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(identifier: "UTC")
        df.dateFormat = "yyMMddHHmmss'Z'"
        return df
    }()

    static func utcTime(_ date: Date) -> Data {
        return tlv(UTC_TIME, Data(utcTimeFormatter.string(from: date).utf8))
    }

    /// Context-specific, constructed (`[tag] EXPLICIT`).
    static func contextExplicit(_ tag: UInt8, _ value: Data) -> Data {
        tlv(0xA0 | tag, value)
    }

    /// Context-specific, primitive (used for `[2] IA5String` in subjectAltName).
    static func contextImplicit(_ tag: UInt8, _ value: Data) -> Data {
        tlv(0x80 | tag, value)
    }
}

// MARK: - X.509 Certificate Builder

private enum X509CertBuilder {
    static func buildSelfSignedCertificate(
        publicKey: SecKey,
        privateKey: SecKey,
        commonName: String,
        validityDays: Int = 3650
    ) throws -> Data {
        // SubjectPublicKeyInfo: AlgorithmIdentifier { ecPublicKey, prime256v1 } + BIT STRING(point)
        guard let pubKeyBits = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? else {
            throw TLSIdentityError.keyExtractionFailed
        }
        let spkiAlgorithm = ASN1.sequence(
            ASN1.oid([1, 2, 840, 10045, 2, 1])           // ecPublicKey
            + ASN1.oid([1, 2, 840, 10045, 3, 1, 7])      // prime256v1 / secp256r1
        )
        let spki = ASN1.sequence(spkiAlgorithm + ASN1.bitString(pubKeyBits))

        // Distinguished name (CN only — issuer == subject for a self-signed cert).
        let cnAttr = ASN1.sequence(ASN1.oid([2, 5, 4, 3]) + ASN1.utf8String(commonName))
        let name = ASN1.sequence(ASN1.set(cnAttr))

        // Validity window.
        let now = Date()
        let expiry = now.addingTimeInterval(TimeInterval(validityDays) * 86_400)
        let validity = ASN1.sequence(ASN1.utcTime(now) + ASN1.utcTime(expiry))

        // ecdsa-with-SHA256, parameters absent.
        let sigAlg = ASN1.sequence(ASN1.oid([1, 2, 840, 10045, 4, 3, 2]))

        // 16-byte positive serial.
        var serialBytes: [UInt8] = (0..<16).map { _ in UInt8.random(in: 0...255) }
        serialBytes[0] &= 0x7F
        if serialBytes[0] == 0 { serialBytes[0] = 0x01 }
        let serial = ASN1.tlv(ASN1.INTEGER, Data(serialBytes))

        // version [0] EXPLICIT INTEGER 2 (v3).
        let version = ASN1.contextExplicit(0, ASN1.integer(2))

        let extensions = buildExtensions()

        var tbsInner = Data()
        tbsInner.append(version)
        tbsInner.append(serial)
        tbsInner.append(sigAlg)
        tbsInner.append(name)       // issuer
        tbsInner.append(validity)
        tbsInner.append(name)       // subject
        tbsInner.append(spki)
        tbsInner.append(extensions)
        let tbs = ASN1.sequence(tbsInner)

        // Sign the tbsCertificate. ecdsaSignatureMessageX962SHA256 hashes internally
        // and returns a DER-encoded SEQUENCE { r, s }, which slots straight into the BIT STRING.
        var sigError: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(
            privateKey,
            .ecdsaSignatureMessageX962SHA256,
            tbs as CFData,
            &sigError
        ) as Data? else {
            throw TLSIdentityError.signingFailed(sigError?.takeRetainedValue())
        }

        return ASN1.sequence(tbs + sigAlg + ASN1.bitString(signature))
    }

    private static func buildExtensions() -> Data {
        var exts = Data()

        // basicConstraints (critical): cA = FALSE → empty SEQUENCE
        let basicConstraints = ASN1.sequence(
            ASN1.oid([2, 5, 29, 19])
            + ASN1.boolean(true)
            + ASN1.octetString(ASN1.sequence(Data()))
        )
        exts.append(basicConstraints)

        // keyUsage (critical): digitalSignature + keyEncipherment.
        // Bit 0 + bit 2 = 0xA0; the trailing zeros mean 5 unused bits.
        let kuValue = ASN1.bitString(Data([0xA0]), unusedBits: 5)
        let keyUsage = ASN1.sequence(
            ASN1.oid([2, 5, 29, 15])
            + ASN1.boolean(true)
            + ASN1.octetString(kuValue)
        )
        exts.append(keyUsage)

        // extendedKeyUsage: serverAuth (1.3.6.1.5.5.7.3.1)
        let ekuValue = ASN1.sequence(ASN1.oid([1, 3, 6, 1, 5, 5, 7, 3, 1]))
        let extKeyUsage = ASN1.sequence(
            ASN1.oid([2, 5, 29, 37])
            + ASN1.octetString(ekuValue)
        )
        exts.append(extKeyUsage)

        // subjectAltName: DNS:biscuits.local. The IP changes with the network so we don't
        // pin it here — clients will see a self-signed warning either way and verify the
        // fingerprint manually during pairing.
        let dnsName = ASN1.contextImplicit(2, Data("biscuits.local".utf8))
        let sanValue = ASN1.sequence(dnsName)
        let subjectAltName = ASN1.sequence(
            ASN1.oid([2, 5, 29, 17])
            + ASN1.octetString(sanValue)
        )
        exts.append(subjectAltName)

        return ASN1.contextExplicit(3, ASN1.sequence(exts))
    }
}
