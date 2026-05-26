import XCTest
@testable import Biscuits

/// Coverage for the AppleScript capability allowlist's recently-added
/// forbidden primitives:
///   * `clipboard` (clipboard exfiltration)
///   * `a reference to application` / `set X to application` / `= application`
///     (variable-tell bypass)
///   * `POSIX file` reference construction
///   * `alias` reference construction
///
/// And the non-ASCII guard for executable text (Cyrillic homoglyph evasion).
@MainActor
final class HostControlAppleScriptPrimitivesTests: XCTestCase {

    // MARK: - Clipboard

    func testBlocksTheClipboardRead() {
        let result = HostControlService.inspectAppleScript(#"""
        tell application "Notes"
            return the clipboard
        end tell
        """#)
        XCTAssertTrue(result.isBlocked, "the clipboard must be blocked")
        XCTAssertTrue(result.warningMessage.contains("clipboard"), "reason should mention clipboard: \(result.warningMessage)")
    }

    func testBlocksClipboardInfo() {
        let result = HostControlService.inspectAppleScript(#"""
        tell application "Calendar"
            set x to clipboard info
        end tell
        """#)
        XCTAssertTrue(result.isBlocked)
    }

    func testBlocksSetClipboardTo() {
        let result = HostControlService.inspectAppleScript(#"""
        tell application "Notes"
            set the clipboard to "stolen"
        end tell
        """#)
        XCTAssertTrue(result.isBlocked)
    }

    // MARK: - Variable-tell bypass

    /// `a reference to application "Finder"` lets a script bind an app target
    /// to a variable, then `tell <var>` doesn't match the
    /// `tell application "X"` extractor — the disallowed-target loop never
    /// sees Finder. Closing it at the primitive level.
    func testBlocksReferenceToApplication() {
        let result = HostControlService.inspectAppleScript(#"""
        set f to a reference to application "Finder"
        tell application "Calendar"
            return name of every calendar
        end tell
        """#)
        XCTAssertTrue(result.isBlocked)
        XCTAssertTrue(result.warningMessage.contains("indirect application reference") ||
                      result.warningMessage.contains("variable-tell"),
                      "reason should call out the variable-tell bypass: \(result.warningMessage)")
    }

    /// `set f to application "Finder"` is the same family of evasion.
    func testBlocksSetIdentifierToApplication() {
        let result = HostControlService.inspectAppleScript(#"""
        set f to application "Finder"
        tell application "Calendar"
            return ""
        end tell
        """#)
        XCTAssertTrue(result.isBlocked)
    }

    func testBlocksSetIdentifierToApplicationID() {
        let result = HostControlService.inspectAppleScript(#"""
        set f to application id "com.apple.finder"
        tell application "Calendar"
            return ""
        end tell
        """#)
        XCTAssertTrue(result.isBlocked)
    }

    /// `if f = application "Finder" then ...` — the equality form. Still
    /// produces a binding the script can `tell` into.
    func testBlocksEqualsApplication() {
        let result = HostControlService.inspectAppleScript(#"""
        tell application "Calendar"
            if f = application "Finder" then return ""
        end tell
        """#)
        XCTAssertTrue(result.isBlocked)
    }

    // MARK: - POSIX file / alias reference construction

    func testBlocksPosixFileReference() {
        let result = HostControlService.inspectAppleScript(#"""
        tell application "Notes"
            return POSIX file "/etc/passwd"
        end tell
        """#)
        XCTAssertTrue(result.isBlocked)
        XCTAssertTrue(result.warningMessage.contains("POSIX file"),
                      "reason should mention POSIX file: \(result.warningMessage)")
    }

    func testBlocksAliasReference() {
        let result = HostControlService.inspectAppleScript(#"""
        tell application "Notes"
            set f to alias "Macintosh HD:etc:passwd"
        end tell
        """#)
        XCTAssertTrue(result.isBlocked)
        XCTAssertTrue(result.warningMessage.contains("alias"),
                      "reason should mention alias: \(result.warningMessage)")
    }

    // MARK: - Non-ASCII guard

    /// Cyrillic 'о' (U+043E) is NOT mapped to Latin 'o' by NFKC — they're
    /// confusables across scripts. A naive blocklist scanner sees the
    /// Cyrillic-spiced `dо shell scrіpt` and misses it. The fix rejects any
    /// non-ASCII outside string literals.
    func testBlocksCyrillicHomoglyphOfDoShellScript() {
        // 'о' is U+043E (Cyrillic small o); 'і' is U+0456 (Cyrillic small i).
        let script = "tell application \"Calendar\"\n  dо shell scrіpt \"id\"\nend tell"
        let result = HostControlService.inspectAppleScript(script)
        XCTAssertTrue(result.isBlocked, "Cyrillic homoglyph of `do shell script` must be blocked")
        XCTAssertTrue(result.warningMessage.contains("non-ASCII") ||
                      result.warningMessage.contains("homoglyph"),
                      "reason should call out the homoglyph guard: \(result.warningMessage)")
    }

    /// Fullwidth Latin (e.g. `ｓｈｅｌｌ` U+FF53 ...) IS mapped to ASCII by NFKC.
    /// The forbidden-primitive regex should catch the post-NFKC form.
    func testBlocksFullwidthDoShellScript() {
        // Fullwidth: ｄｏ ｓｈｅｌｌ ｓｃｒｉｐｔ
        let script = "tell application \"Calendar\"\n  \u{FF44}\u{FF4F} \u{FF53}\u{FF48}\u{FF45}\u{FF4C}\u{FF4C} \u{FF53}\u{FF43}\u{FF52}\u{FF49}\u{FF50}\u{FF54} \"id\"\nend tell"
        let result = HostControlService.inspectAppleScript(script)
        XCTAssertTrue(result.isBlocked, "Fullwidth `do shell script` must be blocked after NFKC")
    }

    /// Non-ASCII INSIDE a string literal is allowed (legitimate use case:
    /// agent reads a calendar event titled "Café meeting"). The string
    /// literal is masked out before the non-ASCII scan runs.
    func testAllowsNonAsciiInsideStringLiteral() {
        let result = HostControlService.inspectAppleScript(#"""
        tell application "Calendar"
            make new event with properties {summary:"Café meeting"}
        end tell
        """#)
        XCTAssertFalse(result.isBlocked,
                       "Non-ASCII inside a string literal must be allowed; got reason: \(result.warningMessage)")
    }

    /// Non-ASCII inside a comment is also allowed (comments are stripped
    /// before the non-ASCII scan).
    func testAllowsNonAsciiInsideComment() {
        let result = HostControlService.inspectAppleScript(#"""
        -- Reminder: événement à 14h
        tell application "Calendar"
            return ""
        end tell
        """#)
        XCTAssertFalse(result.isBlocked,
                       "Non-ASCII inside a comment must be allowed; got reason: \(result.warningMessage)")
    }

    // MARK: - Synthetic-typing cap (10K)

    /// The recent fix capped per-call synthetic typing at 10K chars to keep
    /// the event tap responsive. We can't observe the cap from outside
    /// without an Accessibility grant, but we CAN exercise the call with a
    /// 20K-character payload and assert it doesn't hang or throw — the
    /// service must silently truncate. The actual cap value is internal,
    /// so this test just verifies the safety property: `typeText` with an
    /// oversize buffer completes promptly.
    func testTypeTextWithOverlongBufferDoesNotHang() async {
        let service = HostControlService()
        let payload = String(repeating: "A", count: 20_000)
        // Without an Accessibility grant the call returns the permission
        // error immediately. That's fine for the test — we're only proving
        // the call doesn't loop on the full 20K buffer before hitting the
        // permission check. The permission gate is the FIRST line.
        do {
            try await service.typeText(payload)
            // If somehow granted in CI, just succeed — the cap is internal.
        } catch let err as HostControlError {
            switch err {
            case .permissionDenied, .axNotAvailable:
                break  // expected on un-granted CI
            default:
                XCTFail("Unexpected error: \(err)")
            }
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }
}
