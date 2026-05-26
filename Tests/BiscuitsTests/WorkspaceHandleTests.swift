import XCTest
@testable import Biscuits

/// Tests for `WorkspaceHandle.resolveSubpath` — the single workspace-relative
/// path resolver that every agent-facing filesystem tool must clear.
///
/// Coverage targets the four invariants documented in `the project guardrails`'s "Workspace
/// Model" section:
///   1. `..` traversal is refused (both raw input and post-resolve).
///   2. Symlink-safe containment via `resolvingSymlinksInPath()`.
///   3. `pathComponents.starts(with:)` containment, not `hasPrefix` strings.
///   4. Credentials/ + sensitive metadata are denied under
///      `.workspaceExcludingCreds`, gated by lock state under
///      `.credentialsOnly`.
@MainActor
final class WorkspaceHandleTests: XCTestCase {

    private var tempDir: URL!
    private var workspaceRoot: URL!
    private var outsideDir: URL!
    private var handle: WorkspaceHandle!

    override func setUpWithError() throws {
        // Build a fresh disposable workspace under the system tmp dir for
        // every test so symlink / traversal assertions can't bleed across
        // cases. resolvingSymlinksInPath() canonicalises /var → /private/var
        // on macOS, so we apply it on both root and outsideDir up-front to
        // keep the assertions stable.
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceHandleTests-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        workspaceRoot = tempDir.appendingPathComponent("workspace", isDirectory: true)
        outsideDir = tempDir.appendingPathComponent("outside", isDirectory: true)

        let fm = FileManager.default
        try fm.createDirectory(at: workspaceRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        try fm.createDirectory(
            at: workspaceRoot.appendingPathComponent(".biscuits", isDirectory: true),
            withIntermediateDirectories: true
        )
        try fm.createDirectory(
            at: workspaceRoot.appendingPathComponent("Credentials", isDirectory: true),
            withIntermediateDirectories: true
        )

        handle = WorkspaceHandle._fromProvisionedRoot(workspaceRoot)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        workspaceRoot = nil
        outsideDir = nil
        handle = nil
    }

    // MARK: - Empty / trivial

    func testResolveRejectsEmptyPath() {
        XCTAssertThrowsError(try handle.resolveSubpath("")) { error in
            guard case FilesystemError.emptyPath = error else {
                return XCTFail("Expected emptyPath, got \(error)")
            }
        }
        XCTAssertThrowsError(try handle.resolveSubpath("   ")) { error in
            guard case FilesystemError.emptyPath = error else {
                return XCTFail("Expected emptyPath, got \(error)")
            }
        }
    }

    // MARK: - `..` traversal

    func testResolveRejectsParentDirectoryTraversal() {
        XCTAssertThrowsError(try handle.resolveSubpath("../escape.txt")) { error in
            guard case FilesystemError.pathTraversal = error else {
                return XCTFail("Expected pathTraversal, got \(error)")
            }
        }
        XCTAssertThrowsError(try handle.resolveSubpath("Documents/../../escape.txt")) { error in
            guard case FilesystemError.pathTraversal = error else {
                return XCTFail("Expected pathTraversal, got \(error)")
            }
        }
        XCTAssertThrowsError(try handle.resolveSubpath("Files/../../etc/passwd")) { error in
            guard case FilesystemError.pathTraversal = error else {
                return XCTFail("Expected pathTraversal, got \(error)")
            }
        }
    }

    // MARK: - Leading slash + virtual prefixes

    func testResolveAcceptsLeadingSlashAndVirtualPrefixes() throws {
        // Workspace-relative — handle.documentsURL is <root>/Documents/.
        let rooted = try handle.resolveSubpath("/Documents/note.md")
        let bare = try handle.resolveSubpath("Documents/note.md")
        XCTAssertEqual(rooted.standardizedFileURL, bare.standardizedFileURL,
                       "Leading slash and bare paths must collapse to the same host URL")
        XCTAssertEqual(
            rooted.standardizedFileURL.path,
            handle.documentsURL.appendingPathComponent("note.md").standardizedFileURL.path
        )

        // /Files/ is a virtual prefix mapped to <root>/.biscuits/files/.
        let files = try handle.resolveSubpath("/Files/working.txt")
        XCTAssertEqual(
            files.standardizedFileURL.path,
            handle.filesURL.appendingPathComponent("working.txt").standardizedFileURL.path
        )

        // /Skills/ → <root>/.biscuits/skills/
        let skills = try handle.resolveSubpath("Skills/cap.md")
        XCTAssertEqual(
            skills.standardizedFileURL.path,
            handle.skillsURL.appendingPathComponent("cap.md").standardizedFileURL.path
        )
    }

    // MARK: - Symlink containment

    func testResolveRefusesSymlinkPointingOutsideWorkspace() throws {
        // Plant a symlink inside the workspace that points OUTSIDE. After
        // resolvingSymlinksInPath() the canonical target sits in outsideDir,
        // which is not under workspaceRoot — must throw outsideWorkspace.
        let link = workspaceRoot.appendingPathComponent("escape-link", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outsideDir)

        XCTAssertThrowsError(try handle.resolveSubpath("escape-link/foo.txt")) { error in
            guard case FilesystemError.outsideWorkspace = error else {
                return XCTFail("Expected outsideWorkspace via symlink, got \(error)")
            }
        }
    }

    func testResolveRefusesSiblingDirectoryThatPrefixMatchesRoot() throws {
        // `pathComponents.starts(with:)` must reject a sibling whose string
        // prefix matches the root (e.g. workspace vs workspace-other). Build
        // such a sibling and try to address it via a symlink inside the root.
        let sibling = tempDir.appendingPathComponent("workspace-other", isDirectory: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        let link = workspaceRoot.appendingPathComponent("sibling-link", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: sibling)

        XCTAssertThrowsError(try handle.resolveSubpath("sibling-link/x.txt")) { error in
            guard case FilesystemError.outsideWorkspace = error else {
                return XCTFail("Expected outsideWorkspace for sibling that string-prefix-matches root, got \(error)")
            }
        }
    }

    // MARK: - Credentials deny under workspaceExcludingCreds

    func testWorkspaceExcludingCredsRefusesCredentialsPath() {
        XCTAssertThrowsError(
            try handle.resolveSubpath("Credentials/openai.enc", containment: .workspaceExcludingCreds)
        ) { error in
            guard case FilesystemError.credentialsLocked = error else {
                return XCTFail("Expected credentialsLocked, got \(error)")
            }
        }
    }

    func testWorkspaceExcludingCredsRefusesSensitiveMetadataFiles() {
        // api.json and master.key live inside .biscuits/ and must be denied
        // even though they are technically inside the workspace root.
        XCTAssertThrowsError(
            try handle.resolveSubpath(".biscuits/api.json", containment: .workspaceExcludingCreds)
        ) { error in
            guard case FilesystemError.credentialsLocked = error else {
                return XCTFail("Expected credentialsLocked for api.json, got \(error)")
            }
        }
        XCTAssertThrowsError(
            try handle.resolveSubpath(".biscuits/master.key", containment: .workspaceExcludingCreds)
        ) { error in
            guard case FilesystemError.credentialsLocked = error else {
                return XCTFail("Expected credentialsLocked for master.key, got \(error)")
            }
        }
    }

    // MARK: - credentialsOnly gating

    func testCredentialsOnlyRefusesNonCredentialsPath() {
        XCTAssertThrowsError(
            try handle.resolveSubpath("Documents/note.md", containment: .credentialsOnly)
        ) { error in
            guard case FilesystemError.outsideCredentials = error else {
                return XCTFail("Expected outsideCredentials, got \(error)")
            }
        }
    }

    func testCredentialsOnlyRefusesWhenLocked() {
        // Default state is `.locked`.
        XCTAssertEqual(handle.credentialsLockState, .locked)
        XCTAssertThrowsError(
            try handle.resolveSubpath("Credentials/openai.enc", containment: .credentialsOnly)
        ) { error in
            guard case FilesystemError.credentialsLocked = error else {
                return XCTFail("Expected credentialsLocked, got \(error)")
            }
        }
    }

    func testCredentialsOnlyAllowsWhenUnlocked() throws {
        handle.updateCredentialsLockState(.unlocked(until: Date().addingTimeInterval(60)))
        let resolved = try handle.resolveSubpath(
            "Credentials/openai.enc",
            containment: .credentialsOnly
        )
        XCTAssertEqual(
            resolved.standardizedFileURL.path,
            handle.credentialsURL.appendingPathComponent("openai.enc").standardizedFileURL.path
        )
    }

    func testCredentialsLockStateIsUnlockedExpiresInPast() {
        // An `unlocked(until: <past>)` state must report as locked. This is
        // the invariant `resolveSubpath` relies on via `isUnlocked`.
        let past = Date().addingTimeInterval(-3600)
        let stale: CredentialsLockState = .unlocked(until: past)
        XCTAssertFalse(stale.isUnlocked)
        XCTAssertTrue(CredentialsLockState.unlocked(until: Date().addingTimeInterval(60)).isUnlocked)
        XCTAssertFalse(CredentialsLockState.locked.isUnlocked)
    }

    // MARK: - workspaceOnly bypass

    func testWorkspaceOnlyAllowsCredentialsAccess() throws {
        // The maintenance-only containment lets internal code reach into
        // Credentials/ without the lock check. Agent-facing callers must
        // never use this mode — verify it exists and works as documented.
        let resolved = try handle.resolveSubpath(
            "Credentials/secret.bin",
            containment: .workspaceOnly
        )
        XCTAssertEqual(
            resolved.standardizedFileURL.path,
            handle.credentialsURL.appendingPathComponent("secret.bin").standardizedFileURL.path
        )
    }

    // MARK: - defaultWritePath sanitisation

    func testDefaultWritePathSanitisesBareFilename() {
        let target = handle.defaultWritePath(for: "report.md")
        XCTAssertEqual(
            target.standardizedFileURL.path,
            handle.downloadsURL.appendingPathComponent("report.md").standardizedFileURL.path
        )
    }

    func testDefaultWritePathCollapsesPathSeparators() {
        // A caller that hands in a path-like string should never escape
        // Downloads/. Slashes flatten to `_`, `..` segments strip wholesale.
        let target = handle.defaultWritePath(for: "../../etc/passwd")
        XCTAssertTrue(
            target.standardizedFileURL.pathComponents.starts(with: handle.downloadsURL.standardizedFileURL.pathComponents),
            "defaultWritePath must always land under Downloads/, got \(target.path)"
        )
        // The "..", "/" characters all collapse — final component must NOT
        // contain "/" or "..".
        let last = target.lastPathComponent
        XCTAssertFalse(last.contains("/"))
        XCTAssertFalse(last.contains(".."))
    }

    func testDefaultWritePathHandlesEmptyAndDotFiles() {
        let empty = handle.defaultWritePath(for: "")
        XCTAssertEqual(empty.lastPathComponent, "untitled")

        // Leading dots strip — file becomes Finder-visible.
        let dotted = handle.defaultWritePath(for: "...hidden.md")
        XCTAssertFalse(dotted.lastPathComponent.hasPrefix("."))
    }
}
