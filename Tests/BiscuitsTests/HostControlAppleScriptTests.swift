import XCTest
@testable import Biscuits

/// Regression tests for the AppleScript capability allowlist. These cover
/// classes the prior regex-blocklist could miss and the new "must have an
/// allowlisted `tell application` block" rule that closes the
/// top-level-Standard-Additions bypass.
@MainActor
final class HostControlAppleScriptTests: XCTestCase {
    func testAllowsScriptedAppFromAllowlist() {
        let result = HostControlService.inspectAppleScript(#"""
        tell application "Calendar"
            return name of every calendar
        end tell
        """#)
        XCTAssertFalse(result.isBlocked, "Calendar should be allowlisted")
    }

    func testBlocksScriptWithNoTellApplicationBlock() {
        // Prior to the fix, a script with no `tell application` block at all
        // passed the disallowed-targets loop trivially because the loop
        // collected zero offending entries. StandardAdditions verbs at the
        // top level then ran with no application context.
        let result = HostControlService.inspectAppleScript(#"""
        return "no tell block"
        """#)
        XCTAssertTrue(result.isBlocked, "Script without an allowlisted tell-application block must be blocked")
    }

    func testBlocksTopLevelReadPosixFile() {
        // The classic top-level Standard Additions exfiltration path. With
        // no `tell application "X"` block, the script previously passed.
        let result = HostControlService.inspectAppleScript(#"""
        return read POSIX file "/etc/passwd"
        """#)
        XCTAssertTrue(result.isBlocked, "Top-level `read POSIX file` must be blocked")
    }

    func testBlocksTopLevelPathToHomeFolder() {
        let result = HostControlService.inspectAppleScript(#"""
        return path to home folder
        """#)
        XCTAssertTrue(result.isBlocked)
    }

    func testBlocksTopLevelListFolder() {
        let result = HostControlService.inspectAppleScript(#"""
        return list folder (path to home folder)
        """#)
        XCTAssertTrue(result.isBlocked)
    }

    func testBlocksReadInsideAllowlistedTellBlock() {
        // Even with an allowlisted application target, the StandardAdditions
        // primitive itself is denied as defense in depth.
        let result = HostControlService.inspectAppleScript(#"""
        tell application "Calendar"
            return read POSIX file "/etc/passwd"
        end tell
        """#)
        XCTAssertTrue(result.isBlocked, "`read POSIX file` must be denied even inside an allowlisted tell block")
    }

    func testBlocksDoShellScript() {
        let result = HostControlService.inspectAppleScript(#"""
        tell application "Calendar"
            do shell script "id"
        end tell
        """#)
        XCTAssertTrue(result.isBlocked)
    }

    func testBlocksUnallowlistedAppEvenIfFinder() {
        let result = HostControlService.inspectAppleScript(#"""
        tell application "Finder"
            return name of home
        end tell
        """#)
        XCTAssertTrue(result.isBlocked, "Finder is excluded from the allowlist by design")
    }
}
