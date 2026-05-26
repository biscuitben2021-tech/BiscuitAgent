import XCTest
@testable import Biscuits

/// Coverage for `HostControlService.openFile`'s path-safety gates. The
/// service has accumulated several BUG FIX layers (anchored prefix matching,
/// absolute-path blocklist, Group Containers vault block, symlink resolution).
/// These tests pin down the regression surface so a future refactor can't
/// quietly re-open the holes.
///
/// We don't assert on `NSWorkspace.shared.open(_:)` being called — those
/// happy-path lines require a real file at a non-blocked location, which
/// would actually open it in the dev's editor at test time. We only assert
/// on the explicit rejection branches, which is what the bug-fix comments
/// in the source call out.
@MainActor
final class HostControlOpenFileTests: XCTestCase {

    // MARK: - Helpers

    private func makeService() -> HostControlService {
        // No settings store needed — openFile() doesn't consult the allowlist
        // (the per-bundle allowlist gates the AppleScript / AX paths, not
        // `host_open_file`). The blocked-prefix list is hard-coded in the
        // service.
        HostControlService()
    }

    /// Pull the rejection message out of a `HostControlError.appleScriptError`
    /// (the openFile path reuses that case for path-policy violations).
    private func assertOpenFileRejected(
        _ service: HostControlService,
        path: String,
        reasonContains substring: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        do {
            try service.openFile(path)
            XCTFail("openFile(\(path)) should have thrown but returned successfully", file: file, line: line)
        } catch let error as HostControlError {
            let msg = error.localizedDescription
            XCTAssertTrue(
                msg.contains(substring),
                "openFile(\(path)) threw \"\(msg)\", expected substring \"\(substring)\"",
                file: file,
                line: line
            )
        } catch {
            XCTFail("openFile(\(path)) threw unexpected error type \(type(of: error)): \(error)", file: file, line: line)
        }
    }

    // MARK: - Path traversal

    func testRejectsPathWithDotDotComponent() {
        let service = makeService()
        assertOpenFileRejected(service, path: "/Users/foo/../bar/file.txt", reasonContains: "Path traversal")
    }

    func testRejectsTildeRelativeTraversal() {
        let service = makeService()
        // Even after tilde expansion the raw string still has '..', so the
        // traversal guard fires.
        assertOpenFileRejected(service, path: "~/Documents/../.ssh/id_rsa", reasonContains: "Path traversal")
    }

    // MARK: - Dotfile guard

    func testRejectsHiddenDirectoryComponent() {
        let service = makeService()
        assertOpenFileRejected(service, path: "/Users/example/.config/secret.toml", reasonContains: "hidden")
    }

    func testRejectsBareDotfile() {
        let service = makeService()
        // Top-level dotfile under $HOME (e.g. ~/.netrc) — `.netrc` component
        // starts with '.' so the hidden-file rule fires.
        assertOpenFileRejected(service, path: "~/.netrc", reasonContains: "hidden")
    }

    // MARK: - Anchored prefix check (relative to $HOME)

    /// Regression: bare `hasPrefix(".aws")` matched both `.aws/credentials`
    /// (correct: a real AWS config) and `.awesome/notes.md` (false positive:
    /// a totally unrelated folder named ".awesome"). The fix is to anchor
    /// each prefix with a trailing `/` (or require exact equality).
    /// This test ensures the anchored check still rejects the real target
    /// — it would be easy to relax the regex and silently disarm the gate.
    func testRejectsAwsCredentialsUnderHome() {
        let service = makeService()
        // Build under $HOME so it falls into the relative-path branch.
        let path = NSHomeDirectory() + "/.aws/credentials"
        assertOpenFileRejected(service, path: path, reasonContains: ".aws")
    }

    /// Regression: anchored prefix check must use `prefix + "/"` so
    /// `Library/Mail` does NOT also block `Library/MailX/`. We can't easily
    /// assert "Library/MailX is allowed" without a real file there, but we
    /// CAN assert that the legitimate target (Library/Mail/Foo) IS rejected.
    func testRejectsLibraryMailUnderHome() {
        let service = makeService()
        let path = NSHomeDirectory() + "/Library/Mail/V10/MailData/Envelope Index"
        assertOpenFileRejected(service, path: path, reasonContains: "Library/Mail")
    }

    /// BUG FIX (recent): Group Containers under ~/Library carry encrypted
    /// 1Password / Bitwarden vault data. The fix added `Library/Group Containers`
    /// to the home-relative blocklist.
    func testRejectsLibraryGroupContainersVault() {
        let service = makeService()
        let path = NSHomeDirectory() + "/Library/Group Containers/2BUA8C4S2C.com.1password/Library/Application Support/1Password/Data/db.sqlite"
        assertOpenFileRejected(service, path: path, reasonContains: "Library/Group Containers")
    }

    // MARK: - Absolute-path blocklist

    /// Regression: the home-relative loop previously was the only line of
    /// defense, which meant `/etc/passwd`, `/private/etc/master.passwd`, and
    /// `/var/db/dslocal/*` were all reachable. The fix added an absolute
    /// blocklist; these tests pin it down.
    func testRejectsEtcPasswd() {
        let service = makeService()
        assertOpenFileRejected(service, path: "/etc/passwd", reasonContains: "/etc")
    }

    func testRejectsPrivateEtcMasterPasswd() {
        let service = makeService()
        assertOpenFileRejected(service, path: "/private/etc/master.passwd", reasonContains: "/private/etc")
    }

    func testRejectsVarDbDsLocal() {
        let service = makeService()
        assertOpenFileRejected(service, path: "/var/db/dslocal/nodes/Default/users/root.plist", reasonContains: "/var/db")
    }

    func testRejectsVarRoot() {
        let service = makeService()
        assertOpenFileRejected(service, path: "/var/root/.bash_history", reasonContains: "/var/root")
    }

    func testRejectsLibraryKeychainsSystem() {
        let service = makeService()
        assertOpenFileRejected(service, path: "/Library/Keychains/System.keychain", reasonContains: "/Library/Keychains")
    }

    /// Exact-match anchor: openFile("/etc") should fall into the blocked
    /// branch even though there is no trailing slash to anchor against.
    func testRejectsExactEtcDirectory() {
        let service = makeService()
        assertOpenFileRejected(service, path: "/etc", reasonContains: "/etc")
    }

    /// Negative case for the anchored prefix logic: `/etcetera/foo` does NOT
    /// start with `/etc/` and is not equal to `/etc`, so the absolute-path
    /// blocklist must not fire on it. The file doesn't exist, so the
    /// "File not found" branch is what we expect.
    func testAllowsNonBlockedAbsolutePath() {
        let service = makeService()
        assertOpenFileRejected(
            service,
            path: "/etcetera/does-not-exist.txt",
            // The path passes every blocked-prefix check and falls through
            // to the existence check, which fails with "File not found".
            reasonContains: "File not found"
        )
    }

    // MARK: - Symlink resolution

    /// Drop a symlink under $TMPDIR pointing at /etc/passwd, then ask
    /// `openFile` to open the symlink. The fix is `resolvingSymlinksInPath()`
    /// BEFORE the blocked-prefix check — without it, the symlink's own
    /// components don't match any blocked entry and the call walks straight
    /// through to `NSWorkspace.shared.open`.
    func testResolvesSymlinkBeforePolicyCheck() throws {
        let service = makeService()
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("HostControlSymlink_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let symlink = tmp.appendingPathComponent("looks-benign.txt")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: URL(fileURLWithPath: "/etc/passwd"))

        // The symlink itself lives under /var/folders or /tmp — not blocked
        // home-relative, not blocked absolute. But after symlink resolution
        // the destination is /etc, which IS blocked.
        assertOpenFileRejected(service, path: symlink.path, reasonContains: "/etc")
    }

    // MARK: - URL scheme guard

    func testOpenURLRejectsFileScheme() {
        let service = makeService()
        XCTAssertThrowsError(try service.openURL("file:///etc/passwd")) { err in
            let msg = (err as? HostControlError)?.localizedDescription ?? "\(err)"
            XCTAssertTrue(msg.contains("not allowed") || msg.contains("scheme"),
                          "openURL(file://...) should be rejected, got: \(msg)")
        }
    }

    func testOpenURLRejectsSshScheme() {
        let service = makeService()
        XCTAssertThrowsError(try service.openURL("ssh://user@example.com"))
    }

    func testOpenURLRejectsMailtoScheme() {
        let service = makeService()
        XCTAssertThrowsError(try service.openURL("mailto:victim@example.com"))
    }
}
