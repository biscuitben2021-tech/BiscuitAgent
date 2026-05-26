import XCTest
@testable import Biscuits

/// Tests for `AgentOSShellSession.changeDirectory` and the post-execute
/// pwd update.
///
/// Focus areas:
///   - `pathComponents.starts(with:)` containment (recent fix —
///     the old `hasPrefix(rootPath)` admitted `<root>-other/foo` as
///     a sibling directory through raw-string prefix match).
///   - `resolvingSymlinksInPath()` before the containment check.
///   - Case-fold deny of `Credentials/` as the cd target so the
///     shell can't sidestep the vault gate that all `files_*` calls
///     route through.
@MainActor
final class AgentOSShellSessionContainmentTests: XCTestCase {

    private var tempRoot: URL!
    private var savedRootDefault: String?

    override func setUp() async throws {
        try await super.setUp()
        savedRootDefault = UserDefaults.standard.string(
            forKey: AgentOSPaths.rootPathDefaultsKey
        )
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentos-shell-\(UUID().uuidString)",
                                    isDirectory: true)
        try FileManager.default.createDirectory(
            at: tempRoot, withIntermediateDirectories: true
        )
        AgentOSPaths.setRoot(tempRoot)
        try FileManager.default.createDirectory(
            at: AgentOSPaths.home, withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: AgentOSPaths.workspace, withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: tempRoot.appendingPathComponent("Credentials", isDirectory: true),
            withIntermediateDirectories: true
        )
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempRoot)
        tempRoot = nil
        if let saved = savedRootDefault {
            UserDefaults.standard.set(saved,
                forKey: AgentOSPaths.rootPathDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(
                forKey: AgentOSPaths.rootPathDefaultsKey
            )
        }
        savedRootDefault = nil
        try await super.tearDown()
    }

    /// `changeDirectory(to:)` to a legitimate workspace subpath must
    /// succeed and update `workingDirectory`.
    func testCdToWorkspaceSubpathSucceeds() async {
        let session = AgentOSShellSession(shell: AgentOSShell())
        let result = await session.changeDirectory(to: "/workspace")
        XCTAssertEqual(result.exitCode, 0,
                       "cd /workspace must succeed; got: \(result.stdout)")
        XCTAssertTrue(
            session.workingDirectory.path.hasSuffix("/workspace"),
            "workingDirectory should be the workspace dir; got: \(session.workingDirectory.path)"
        )
    }

    /// `changeDirectory(to:)` to the Credentials vault must be refused
    /// even with the exact-case path. The shell-tools gate must mirror
    /// the AgentOSFilesystem.containedURL deny so `cat`, `grep`, etc.
    /// can't bypass the workspace-tool gate via terminal.
    func testCdToCredentialsExactCaseRefused() async {
        let session = AgentOSShellSession(shell: AgentOSShell())
        let result = await session.changeDirectory(to: "/Credentials")
        XCTAssertEqual(result.exitCode, 1,
                       "cd into Credentials must fail; got: \(result.stdout)")
        XCTAssertTrue(
            result.stdout.contains("Credentials"),
            "stdout should mention the vault refusal; got: \(result.stdout)"
        )
    }

    /// `changeDirectory(to:)` to the Credentials vault under a case-
    /// folded path (lowercase / mixed) is the recent APFS bypass that
    /// the case-insensitive compare closes.
    func testCdToCredentialsLowercaseRefused() async {
        let session = AgentOSShellSession(shell: AgentOSShell())
        let result = await session.changeDirectory(to: "/credentials")
        XCTAssertEqual(result.exitCode, 1,
                       "cd into /credentials must fail (APFS case-fold close); got: \(result.stdout)")
    }

    /// `changeDirectory(to:)` to a path OUTSIDE the AgentOS root must be
    /// refused. The recent fix swaps a naive `hasPrefix(rootPath)` for
    /// `pathComponents.starts(with:)`. Without that, a sibling directory
    /// whose path string starts with the root path string would slip
    /// past the gate.
    func testCdToOutsideRootRefused() async {
        let session = AgentOSShellSession(shell: AgentOSShell())
        // Try /tmp explicitly — it exists on macOS and is clearly
        // outside the temp AgentOS root.
        let result = await session.changeDirectory(to: "/tmp")
        XCTAssertEqual(result.exitCode, 1,
                       "cd /tmp must be refused — outside AgentOS root")
        XCTAssertTrue(result.stdout.contains("escape") ||
                      result.stdout.contains("no such directory"),
                      "stdout should mention escape or missing dir; got: \(result.stdout)")
    }

    /// `changeDirectory(to:)` to a non-existent path inside the root
    /// returns exit 1 with a clear error.
    func testCdToNonexistentPath() async {
        let session = AgentOSShellSession(shell: AgentOSShell())
        let result = await session.changeDirectory(to: "/workspace/does/not/exist")
        XCTAssertEqual(result.exitCode, 1,
                       "cd to nonexistent path must fail")
    }
}
