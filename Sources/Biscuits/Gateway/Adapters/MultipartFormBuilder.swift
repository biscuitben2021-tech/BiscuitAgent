import Foundation
import Security

// MARK: - Multipart/Form-Data Builder
// Tiny helper used by gateway adapters that upload files (Telegram
// sendDocument/sendPhoto, Slack files.upload, WhatsApp /media, WeCom
// /media/upload). All four endpoints expect a single file field with a
// boundary-delimited body — keeping one builder avoids duplicating the
// boundary / CRLF / Content-Disposition boilerplate four times over.
//
// Boundary scheme: a UUID string prefixed with `Biscuits-`, plus 64 bits
// of cryptographically random suffix from `SecRandomCopyBytes`. UUID alone
// is 122 bits — high enough that an agent-supplied field value could never
// accidentally collide with the boundary — but the extra random suffix
// adds defense against an adversary who has somehow leaked the boundary
// (e.g. via a memory disclosure bug elsewhere). The suffix is bound to the
// form instance at construction so even a back-to-back leak of two
// instances would not let the second's value collide with the first's
// boundary.
//
// Header-injection posture: every external-supplied string written into a
// part header (`name`, `filename`, `value`, `mime`) is sanitised before
// emission. Filenames originating from `fileURL.lastPathComponent` and
// captions originating from agent output are agent-controlled — a CR / LF
// / NUL or quote in any of them would otherwise smuggle additional headers
// or terminate the `filename="…"` parameter early. We strip the unsafe
// bytes and backslash-escape the surviving quotes per RFC 7578 §4.2.

struct MultipartFormBuilder {
    let boundary: String
    private(set) var body = Data()

    init() {
        // 8 bytes of cryptographically random suffix, hex-encoded, in
        // addition to the 122-bit UUID. Together that's ~186 bits — well
        // past any practical adversary's capacity to guess.
        var randomSuffix = [UInt8](repeating: 0, count: 8)
        _ = SecRandomCopyBytes(kSecRandomDefault, randomSuffix.count, &randomSuffix)
        let suffixHex = randomSuffix.map { String(format: "%02x", $0) }.joined()
        self.boundary = "Biscuits-\(UUID().uuidString)-\(suffixHex)"
    }

    /// Append a regular text field. Both name and value must be UTF-8.
    /// CR/LF/NUL in either are stripped (would otherwise smuggle a part
    /// header or terminate the field early).
    mutating func appendField(name: String, value: String) {
        let safeName = Self.sanitiseHeaderToken(name)
        body.append("--\(boundary)\r\n".utf8data)
        body.append("Content-Disposition: form-data; name=\"\(safeName)\"\r\n\r\n".utf8data)
        // Field VALUES legitimately contain newlines (e.g. JSON payloads with
        // pretty-printing). The multipart spec puts the value inside a body
        // section, not a header, so CR/LF here are not header-injection
        // vectors — but a NUL byte still indicates a corrupted/malicious
        // input and we strip it. The boundary itself is a UUID so a value
        // cannot accidentally collide with it.
        body.append(Self.stripNulBytes(value).utf8data)
        body.append("\r\n".utf8data)
    }

    /// Append a file field. Caller provides filename + Content-Type; the
    /// gateway derives both from `PlatformFileKind.mimeType(for:)` and the
    /// underlying `URL.lastPathComponent`. Filename and mime are sanitised
    /// — CR/LF/NUL stripped, quotes backslash-escaped.
    mutating func appendFile(name: String, filename: String, mime: String, data: Data) {
        let safeName = Self.sanitiseHeaderToken(name)
        let safeFilename = Self.sanitiseFilename(filename)
        let safeMime = Self.sanitiseHeaderToken(mime)
        body.append("--\(boundary)\r\n".utf8data)
        body.append("Content-Disposition: form-data; name=\"\(safeName)\"; filename=\"\(safeFilename)\"\r\n".utf8data)
        body.append("Content-Type: \(safeMime)\r\n\r\n".utf8data)
        body.append(data)
        body.append("\r\n".utf8data)
    }

    /// Close the multipart envelope. After this point `body` is the
    /// finalized HTTP body to attach to the URLRequest.
    mutating func finalize() {
        body.append("--\(boundary)--\r\n".utf8data)
    }

    /// Convenience: the value to put in the request's Content-Type header.
    var contentType: String {
        "multipart/form-data; boundary=\(boundary)"
    }

    // MARK: - Sanitisation

    /// Strip CR/LF/NUL/double-quote from a header token (field name, mime,
    /// etc.). Anything that could break out of the `name="…"` parameter or
    /// terminate the header line is removed. Empty result falls back to a
    /// safe placeholder so we never emit `name=""` (which some parsers
    /// reject).
    static func sanitiseHeaderToken(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(s.unicodeScalars.count)
        for u in s.unicodeScalars {
            switch u.value {
            case 0x00, 0x0A, 0x0D, 0x22:  // NUL, LF, CR, "
                continue
            default:
                out.append(u)
            }
        }
        let result = String(out)
        return result.isEmpty ? "_" : result
    }

    /// RFC 7578 §4.2: filename in a Content-Disposition is a quoted-string
    /// — backslash-escape `"` and `\`, strip CR/LF/NUL. Agents that wrote
    /// a file as `evil"\r\nContent-Type: text/html` cannot inject a second
    /// header line or terminate the `filename="…"` parameter early.
    static func sanitiseFilename(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(s.unicodeScalars.count)
        for u in s.unicodeScalars {
            switch u.value {
            case 0x00, 0x0A, 0x0D:        // NUL, LF, CR — strip
                continue
            case 0x22, 0x5C:              // " or \ — escape
                out.append(Unicode.Scalar(0x5C))
                out.append(u)
            default:
                out.append(u)
            }
        }
        let result = String(out)
        return result.isEmpty ? "file" : result
    }

    /// Strip NUL bytes only — used for field VALUES, where CR/LF are
    /// legitimate body content and the multipart boundary (a UUID) cannot
    /// be guessed.
    static func stripNulBytes(_ s: String) -> String {
        guard s.unicodeScalars.contains(where: { $0.value == 0x00 }) else { return s }
        var out = String.UnicodeScalarView()
        out.reserveCapacity(s.unicodeScalars.count)
        for u in s.unicodeScalars where u.value != 0x00 {
            out.append(u)
        }
        return String(out)
    }
}

private extension String {
    /// Tiny helper to keep the body-builder calls readable. UTF-8-encoded
    /// `Data` for the literal string.
    var utf8data: Data { Data(self.utf8) }
}
