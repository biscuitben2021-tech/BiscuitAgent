import XCTest
@testable import Biscuits

/// Regression tests for `MultipartFormBuilder` header-injection sanitisation.
///
/// `filename` and field `name` flow into `Content-Disposition` headers built
/// by string interpolation. Before the sanitiser, a filename containing CR/
/// LF/NUL or a double-quote could either terminate the `filename="…"`
/// parameter early or smuggle additional part headers. Filenames originate
/// from `fileURL.lastPathComponent` and captions from agent output — both
/// agent-controlled — so this is reachable today via the gateway's file
/// upload tools (Telegram, Slack, WhatsApp, Discord, WeCom).
final class MultipartFormBuilderTests: XCTestCase {

    private func bodyString(_ form: MultipartFormBuilder) -> String {
        return String(data: form.body, encoding: .utf8) ?? "<not-utf8>"
    }

    // MARK: - Filename injection

    func testFilenameStripsCRLF() {
        var form = MultipartFormBuilder()
        // Classic injection: "evil"\r\nContent-Type: text/html\r\n\r\n<payload>
        form.appendFile(name: "file",
                        filename: "evil\r\nX-Smuggled: header",
                        mime: "image/png",
                        data: Data("PNG-bytes".utf8))
        form.finalize()
        let s = bodyString(form)
        // The smuggled header text must not exist as a NEW header line —
        // i.e. preceded by `\r\n`. Substring text on the same line as the
        // sanitised filename is fine; what we're defending against is a
        // standalone header line being injected into the part headers.
        XCTAssertFalse(s.contains("\r\nX-Smuggled"),
                       "Smuggled header line must not be present — CR/LF in filename gets stripped, not preserved.")
        // The sanitised filename concatenates the surviving printable bytes.
        XCTAssertTrue(s.contains(#"filename="evilX-Smuggled: header""#),
                      "Filename should be sanitised to a single quoted token without CR/LF.")
        // Verify the structural shape: there's exactly one Content-Type
        // header in this part — the one we asked for. A successful CRLF
        // injection would have appended a second Content-Type line.
        let parts = s.components(separatedBy: "Content-Type:")
        XCTAssertEqual(parts.count, 2,
                       "There must be exactly one Content-Type header in the part — no smuggled second one.")
    }

    func testFilenameEscapesQuotes() {
        var form = MultipartFormBuilder()
        // A quote in the filename would otherwise terminate the
        // `filename="…"` parameter early and let the rest of the bytes
        // become a new parameter (`evil"; name="otherfield`).
        form.appendFile(name: "file",
                        filename: #"evil"; name="otherfield"#,
                        mime: "text/plain",
                        data: Data("payload".utf8))
        form.finalize()
        let s = bodyString(form)
        // After sanitisation, the embedded quote is backslash-escaped so it
        // stays inside the filename parameter.
        XCTAssertTrue(s.contains(#"filename="evil\"; name=\"otherfield""#),
                      "Embedded quotes must be backslash-escaped per RFC 7578.")
        // And the original `name="file"` parameter must still be intact.
        XCTAssertTrue(s.contains(#"name="file""#),
                      "Original field name must remain.")
    }

    func testFilenameStripsNulByte() {
        var form = MultipartFormBuilder()
        form.appendFile(name: "file",
                        filename: "evil\u{0000}.png",
                        mime: "image/png",
                        data: Data())
        form.finalize()
        let s = bodyString(form)
        XCTAssertFalse(s.contains("\u{0000}"), "NUL bytes must be stripped from filename.")
        XCTAssertTrue(s.contains("filename=\"evil.png\""), "Sanitised filename should remain readable.")
    }

    func testEmptyFilenameFallsBackToPlaceholder() {
        var form = MultipartFormBuilder()
        // After stripping unsafe chars an attacker could hand us an empty
        // string. Some receivers reject empty filenames; we substitute a
        // safe placeholder rather than emitting filename="".
        form.appendFile(name: "file",
                        filename: "\r\n\r\n\u{0000}",
                        mime: "application/octet-stream",
                        data: Data())
        form.finalize()
        let s = bodyString(form)
        XCTAssertTrue(s.contains(#"filename="file""#),
                      "Empty sanitised filename should fall back to `file`.")
    }

    // MARK: - Field name / mime injection

    func testFieldNameStripsCRLFAndQuote() {
        var form = MultipartFormBuilder()
        form.appendField(name: "chat\r\nX-Bad: yes\"id", value: "12345")
        form.finalize()
        let s = bodyString(form)
        XCTAssertFalse(s.contains("\r\nX-Bad"),
                       "Smuggled header line must not appear — CR/LF gets stripped from field name.")
        // The Content-Disposition line should consist of a single quoted
        // `name="…"` parameter ending in a single \r\n\r\n before the value.
        XCTAssertTrue(s.contains(#"name="chatX-Bad: yesid""#),
                      "Sanitised field name (quote stripped) appears as the only quoted parameter.")
    }

    func testMimeStripsCRLF() {
        var form = MultipartFormBuilder()
        form.appendFile(name: "file",
                        filename: "ok.png",
                        mime: "image/png\r\nX-Bad: yes",
                        data: Data())
        form.finalize()
        let s = bodyString(form)
        XCTAssertFalse(s.contains("\r\nX-Bad"),
                       "MIME-injected header line must not appear — CR/LF stripped.")
        XCTAssertTrue(s.contains("Content-Type: image/pngX-Bad: yes\r\n\r\n"),
                      "Mime gets sanitised to a single line; smuggled header text survives only as flat text on the same line, not as an additional header.")
    }

    // MARK: - Field VALUE handling — values legitimately can contain CRLF

    func testFieldValueAllowsCRLFButStripsNul() {
        // Discord's `payload_json` legitimately contains JSON with embedded
        // newlines if the agent pretty-prints. CR/LF in field VALUES are
        // body bytes, not header bytes, so we don't mangle them. NULs are
        // still stripped on the assumption they signal a corrupted input.
        var form = MultipartFormBuilder()
        form.appendField(name: "payload_json", value: "{\n  \"a\": 1\u{0000}\n}")
        form.finalize()
        let s = bodyString(form)
        XCTAssertTrue(s.contains("\"a\": 1"), "Legitimate value content must survive.")
        XCTAssertFalse(s.contains("\u{0000}"), "NUL must be stripped from the value.")
        XCTAssertTrue(s.contains("\n"), "Newlines in value content are preserved.")
    }

    // MARK: - Boundary integrity

    func testBoundaryAndContentTypeAgree() {
        let form = MultipartFormBuilder()
        XCTAssertTrue(form.contentType.hasPrefix("multipart/form-data; boundary=Biscuits-"),
                      "Content-Type advertises the boundary correctly.")
        XCTAssertTrue(form.boundary.hasPrefix("Biscuits-"),
                      "Boundary uses the documented prefix.")
    }

    // MARK: - Static sanitiser unit checks

    func testSanitiseHeaderTokenStripsControlBytesAndQuotes() {
        XCTAssertEqual(MultipartFormBuilder.sanitiseHeaderToken("ab\r\ncd\u{0000}\"e"), "abcde")
        XCTAssertEqual(MultipartFormBuilder.sanitiseHeaderToken("\r\n\u{0000}\""), "_",
                       "Empty result falls back to a safe placeholder.")
    }

    func testSanitiseFilenameEscapesQuoteAndBackslash() {
        XCTAssertEqual(MultipartFormBuilder.sanitiseFilename("a\"b\\c"), "a\\\"b\\\\c")
        XCTAssertEqual(MultipartFormBuilder.sanitiseFilename("a\r\nb\u{0000}c"), "abc")
        XCTAssertEqual(MultipartFormBuilder.sanitiseFilename("\r\n"), "file",
                       "Empty filename falls back to a safe placeholder.")
    }
}
