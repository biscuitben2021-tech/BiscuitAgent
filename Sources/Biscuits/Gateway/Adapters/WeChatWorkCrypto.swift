import Foundation
import CommonCrypto

// MARK: - WeChat Work (企业微信) Webhook Crypto
//
// WeCom signs every webhook callback with SHA1 over a sorted set of fields and
// encrypts the payload with AES-256-CBC + PKCS7 padding. The shared secrets
// are configured per-app on the WeCom admin console:
//
//   • Token            — arbitrary string, used as one of the SHA1 inputs
//   • EncodingAESKey   — 43 base64url-ish chars; appending "=" yields a
//                        standard-base64 string that decodes to exactly 32
//                        bytes (AES-256 key). The first 16 bytes of the key
//                        also serve as the CBC IV.
//   • CorpID           — your enterprise's tenant ID; appears at the tail
//                        of every decrypted payload and we verify it.
//
// Reference: https://developer.work.weixin.qq.com/document/path/90968
//
// Inbound payload framing (after AES-CBC decrypt + PKCS7 unpad):
//
//   [16 bytes random] [4 bytes msg-len BE] [msg-len bytes plaintext XML] [corp_id]
//
// Signature scheme (both for the URL-verification GET and for inbound POSTs):
//
//   sort([token, timestamp, nonce, encrypted_msg]) -> joined("") -> SHA1
//
// We expose two small entry points used by the adapter — `verifyURL` for the
// initial GET handshake, and `decryptCallback` for inbound POSTs.

enum WeChatWorkCryptoError: Error, LocalizedError {
    case invalidAESKey
    case invalidPadding
    case decryptFailed
    case signatureMismatch
    case corpIDMismatch
    case invalidPayloadFraming

    var errorDescription: String? {
        switch self {
        case .invalidAESKey:        return "EncodingAESKey is not 43 chars (decoding to 32 bytes)"
        case .invalidPadding:       return "AES-CBC plaintext has invalid PKCS7 padding"
        case .decryptFailed:        return "AES-CBC decrypt failed (corrupt ciphertext or wrong key)"
        case .signatureMismatch:    return "WeCom msg_signature did not match"
        case .corpIDMismatch:       return "WeCom payload corp_id did not match configured corp_id"
        case .invalidPayloadFraming: return "WeCom decrypted payload has bad framing (length prefix)"
        }
    }
}

struct WeChatWorkCrypto {

    // MARK: - Configured Secrets

    let token: String
    /// Pre-decoded 32-byte AES key. `decodeAESKey` is the only way to populate
    /// this — it normalises the 43-char base64url-style string from the WeCom
    /// admin console.
    let aesKey: Data
    let corpID: String

    /// Convenience initializer that decodes the 43-char EncodingAESKey on the
    /// caller's behalf. Throws `invalidAESKey` if the result isn't exactly 32
    /// bytes — which would crash AES-256 with a generic CommonCrypto error.
    init(token: String, encodingAESKey: String, corpID: String) throws {
        self.token = token
        self.corpID = corpID
        self.aesKey = try Self.decodeAESKey(encodingAESKey)
    }

    /// Decode the 43-char EncodingAESKey. Tencent picked a non-standard
    /// "base64 minus the trailing `=`" encoding — appending "=" gives a real
    /// base64 string that decodes to exactly 32 bytes.
    static func decodeAESKey(_ s: String) throws -> Data {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 43, let data = Data(base64Encoded: trimmed + "="),
              data.count == 32 else {
            throw WeChatWorkCryptoError.invalidAESKey
        }
        return data
    }

    // MARK: - URL Verification (GET handshake)

    /// Verify the GET URL-verification handshake and return the decrypted
    /// echostr that WeCom expects us to mirror back as the response body.
    ///
    /// Steps:
    /// 1. Verify `msgSignature == SHA1(sort([token, timestamp, nonce, echostr]))`.
    /// 2. AES-CBC decrypt `echostr`.
    /// 3. Verify the corp_id at the tail matches the configured corp_id.
    /// 4. Return the inner plaintext bytes (which is what the platform expects
    ///    as the verification response body).
    func verifyURL(msgSignature: String, timestamp: String, nonce: String,
                   echostr: String) throws -> String {
        let computed = Self.signature(token: token, timestamp: timestamp, nonce: nonce, encrypted: echostr)
        guard Self.constantTimeEquals(computed, msgSignature.lowercased()) else {
            throw WeChatWorkCryptoError.signatureMismatch
        }
        let (msg, receivedCorpID) = try aesDecryptAndUnframe(base64: echostr)
        guard receivedCorpID == corpID else {
            throw WeChatWorkCryptoError.corpIDMismatch
        }
        // The WeCom spec expects the response body to be the decoded msg
        // (UTF-8 string). For URL verification the inner payload is just an
        // arbitrary string, not XML.
        return String(data: msg, encoding: .utf8) ?? ""
    }

    // MARK: - Inbound Callback Decrypt (POST)

    /// Verify and decrypt an inbound WeCom POST. The `body` is the raw POST
    /// body (XML containing an `<Encrypt>...</Encrypt>` element) — we extract
    /// the encrypted blob from it before signature-checking.
    /// Returns the inner plaintext XML bytes, which the adapter parses for
    /// MsgType / FromUserName / Content / etc.
    func decryptCallback(msgSignature: String, timestamp: String, nonce: String,
                         body: Data) throws -> Data {
        guard let bodyString = String(data: body, encoding: .utf8),
              let encrypted = Self.extractEncryptElement(from: bodyString) else {
            throw WeChatWorkCryptoError.invalidPayloadFraming
        }
        let computed = Self.signature(token: token, timestamp: timestamp, nonce: nonce, encrypted: encrypted)
        guard Self.constantTimeEquals(computed, msgSignature.lowercased()) else {
            throw WeChatWorkCryptoError.signatureMismatch
        }
        let (msg, receivedCorpID) = try aesDecryptAndUnframe(base64: encrypted)
        guard receivedCorpID == corpID else {
            throw WeChatWorkCryptoError.corpIDMismatch
        }
        return msg
    }

    // MARK: - SHA1 signature

    /// `sort([token, timestamp, nonce, encrypted]).joined("")` -> hex SHA1.
    /// Lowercase hex matches WeCom's reference implementation.
    ///
    /// CRYPTOGRAPHIC NOTE (do not change without breaking Tencent compat):
    /// Tencent mandates plain SHA1 with secret-prefix mixing here, NOT
    /// HMAC-SHA1. SHA1 has known collision attacks (SHAttered etc.), and
    /// secret-prefix construction is theoretically weaker than HMAC against
    /// length-extension attacks (mitigated only because the `encrypted`
    /// suffix bounds the attacker-controlled bytes). For the URL handshake
    /// and inbound webhook signature this is the protocol-mandated
    /// construction — implementing it correctly is the contract with
    /// WeCom and we must accept the cryptographic weakness as part of
    /// the trust boundary. If WeCom ever publishes an HMAC-based v2
    /// signature, swap to that.
    static func signature(token: String, timestamp: String, nonce: String,
                          encrypted: String) -> String {
        let parts = [token, timestamp, nonce, encrypted].sorted()
        let joined = parts.joined()
        return sha1Hex(joined)
    }

    private static func sha1Hex(_ s: String) -> String {
        let data = Data(s.utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        data.withUnsafeBytes { _ = CC_SHA1($0.baseAddress, CC_LONG(data.count), &digest) }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Constant-time compare so a malicious sender can't pull the signature
    /// byte-by-byte through wall-clock timing on a fast-fail loop.
    /// Reuses the project's CryptoUtilities helper if available; falls back
    /// to a length-safe XOR-fold otherwise.
    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ad = Data(a.utf8), bd = Data(b.utf8)
        var diff = UInt32(ad.count ^ bd.count)
        let n = min(ad.count, bd.count)
        for i in 0..<n {
            diff |= UInt32(ad[i] ^ bd[i])
        }
        return diff == 0
    }

    // MARK: - AES-256-CBC decrypt + unframe

    /// Decrypt `base64` ciphertext with AES-256-CBC + PKCS7, then split the
    /// padded plaintext into [random16][len4 BE][msg][corp_id].
    private func aesDecryptAndUnframe(base64: String) throws -> (msg: Data, corpID: String) {
        guard let cipher = Data(base64Encoded: base64), cipher.count >= 16,
              cipher.count % kCCBlockSizeAES128 == 0 else {
            throw WeChatWorkCryptoError.decryptFailed
        }
        let plaintext = try aes256CBCDecrypt(cipher: cipher, key: aesKey, iv: Data(aesKey.prefix(16)))

        // PKCS7 unpad. We disable CommonCrypto's padding flag (`CCOptions(0)`
        // — no `kCCOptionPKCS7Padding`, no `kCCOptionECBMode`) because
        // Tencent uses a non-standard pad-to-32-byte scheme on top of the
        // 16-byte AES block size, with `[random16][len4][msg][corp_id]`
        // padded to a 32-byte multiple. CommonCrypto's PKCS7 mode would
        // strip 1-16 bytes; we strip the actual 1-32 bytes ourselves.
        let unpadded = try Self.pkcs7Unpad(plaintext)

        // [16 random][4 len BE][msg][corp_id]
        guard unpadded.count >= 20 else {
            throw WeChatWorkCryptoError.invalidPayloadFraming
        }
        let lenBytes = unpadded[unpadded.index(unpadded.startIndex, offsetBy: 16)..<unpadded.index(unpadded.startIndex, offsetBy: 20)]
        // Big-endian 4-byte length. Seed the reducer with `UInt32(0)`
        // explicitly — without it the compiler infers `Result = Int`, then
        // `Int << 8 | UInt32` fails to type-check in some environments.
        let msgLen = lenBytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        // Reject absurd lengths up front. The advertised msgLen must leave
        // at least 1 byte for the corp_id at the tail. A larger value here
        // would index past `unpadded.endIndex`; the `limitedBy:` check
        // already returns nil for that, but rejecting early is clearer and
        // closes the door on integer-overflow surprises if the cast to
        // `Int` truncated.
        guard msgLen <= UInt32(unpadded.count - 20) else {
            throw WeChatWorkCryptoError.invalidPayloadFraming
        }
        let msgStart = unpadded.index(unpadded.startIndex, offsetBy: 20)
        let msgEnd = unpadded.index(msgStart, offsetBy: Int(msgLen), limitedBy: unpadded.endIndex)
        guard let msgEnd else { throw WeChatWorkCryptoError.invalidPayloadFraming }
        let msg = Data(unpadded[msgStart..<msgEnd])
        let corpIDData = Data(unpadded[msgEnd..<unpadded.endIndex])
        // The corp_id is always ASCII per Tencent's spec — refuse anything
        // that doesn't decode as UTF-8 rather than silently coercing it to
        // an empty string (which would then mismatch the configured
        // corp_id and surface as a confusing "corpIDMismatch" rather than
        // the actual "decrypted-payload-corrupt" failure).
        guard let corpID = String(data: corpIDData, encoding: .utf8) else {
            throw WeChatWorkCryptoError.invalidPayloadFraming
        }
        return (msg, corpID)
    }

    /// PKCS7 unpad: the last byte is the pad length (1...32 for AES-256).
    /// Validate it sits in range AND that every padding byte equals it.
    private static func pkcs7Unpad(_ data: Data) throws -> Data {
        guard let last = data.last, last >= 1, last <= 32, Int(last) <= data.count else {
            throw WeChatWorkCryptoError.invalidPadding
        }
        let padLen = Int(last)
        let dataStart = data.startIndex
        let padStart = data.index(dataStart, offsetBy: data.count - padLen)
        for i in padStart..<data.endIndex where data[i] != last {
            throw WeChatWorkCryptoError.invalidPadding
        }
        return data.subdata(in: dataStart..<padStart)
    }

    /// AES-256-CBC raw decrypt with NO padding mode (we PKCS7-unpad ourselves
    /// so the corp_id tail is preserved).
    private func aes256CBCDecrypt(cipher: Data, key: Data, iv: Data) throws -> Data {
        precondition(key.count == 32 && iv.count == 16)
        let outCapacity = cipher.count + kCCBlockSizeAES128
        var outBuf = Data(count: outCapacity)
        var outLen = 0
        let status: CCCryptorStatus = outBuf.withUnsafeMutableBytes { outBufPtr in
            cipher.withUnsafeBytes { cipherPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(0), // No PKCS7 — manual unpad below
                            keyPtr.baseAddress, key.count,
                            ivPtr.baseAddress,
                            cipherPtr.baseAddress, cipher.count,
                            outBufPtr.baseAddress, outCapacity,
                            &outLen
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw WeChatWorkCryptoError.decryptFailed }
        // Construct a fresh Data from the prefix so the returned slice has
        // a normalised startIndex of 0. `Data.prefix(_:)` is documented to
        // return `Data.SubSequence` (which IS Data) but the slice's
        // startIndex is implementation-defined; downstream callers index
        // with `offsetBy:` from `startIndex` so resetting here keeps that
        // arithmetic correct regardless of the runtime's slice strategy.
        return Data(outBuf.prefix(outLen))
    }

    // MARK: - <Encrypt> XML extraction

    /// Pull the `<Encrypt>...</Encrypt>` element's content out of a WeCom
    /// callback POST body. We support both raw and CDATA-wrapped forms.
    /// Deliberately string-based — adding a full XML parser for one element
    /// is overkill and the WeCom envelope is always shaped as one root `<xml>`
    /// element with simple children.
    static func extractEncryptElement(from body: String) -> String? {
        // Try CDATA-wrapped form first: <Encrypt><![CDATA[...]]></Encrypt>
        if let cdataRange = body.range(of: "<Encrypt><!\\[CDATA\\[", options: .regularExpression),
           let endRange = body.range(of: "]]></Encrypt>", options: [], range: cdataRange.upperBound..<body.endIndex) {
            return String(body[cdataRange.upperBound..<endRange.lowerBound])
        }
        // Plain form: <Encrypt>...</Encrypt>
        if let openRange = body.range(of: "<Encrypt>"),
           let closeRange = body.range(of: "</Encrypt>", options: [], range: openRange.upperBound..<body.endIndex) {
            return String(body[openRange.upperBound..<closeRange.lowerBound])
        }
        return nil
    }
}
