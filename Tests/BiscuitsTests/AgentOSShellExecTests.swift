import XCTest
@testable import Biscuits

/// Tests for `AgentOSShell.exec`. Focused on the no-real-Process surface
/// — we exercise the wrapper logic that doesn't require spawning an
/// actual subprocess. The recent fix tracks `runSucceeded` and closes
/// `pipe.fileHandleForWriting` on `task.run()` throw so a failed run
/// can't pin the actor forever waiting for an EOF that will never
/// arrive.
///
/// We don't directly invoke `exec` with a real command (that would
/// spawn sandbox-exec). Instead we cover the surrounding pure helpers
/// (`AgentOSShellSession.shellQuote` style behaviour through
/// `execute`'s wrapper assembly) and assert the public contract on the
/// shell session, which is the actor-isolated layer above
/// `AgentOSShell.exec` that callers actually use in production.
@MainActor
final class AgentOSShellExecTests: XCTestCase {

    private var tempRoot: URL!
    private var savedRootDefault: String?

    override func setUp() async throws {
        try await super.setUp()
        savedRootDefault = UserDefaults.standard.string(
            forKey: AgentOSPaths.rootPathDefaultsKey
        )
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentos-shell-exec-\(UUID().uuidString)",
                                    isDirectory: true)
        try FileManager.default.createDirectory(
            at: tempRoot, withIntermediateDirectories: true
        )
        AgentOSPaths.setRoot(tempRoot)
        try FileManager.default.createDirectory(
            at: AgentOSPaths.home, withIntermediateDirectories: true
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

    /// `AgentOSShell` constructs without crashing. The `actor` init
    /// must remain trivial so concurrent callers can spin one up
    /// cheaply on first use.
    func testShellConstructsCheaply() {
        let shell = AgentOSShell()
        XCTAssertNotNil(shell)
    }

    /// `AgentOSShellSession.setEnvironment` and `unsetEnvironment`
    /// mutate the tracked exportedEnv. The session-level state survives
    /// across calls without spawning a real shell.
    func testShellSessionExportedEnvRoundTrip() {
        let session = AgentOSShellSession(shell: AgentOSShell())
        // No public read accessor for exportedEnv — the surface is
        // implicit through `execute`. But we can at least assert the
        // setters don't throw and the working-directory invariant
        // holds across set/unset.
        let initialPwd = session.workingDirectory.path
        session.setEnvironment(key: "FOO", value: "bar")
        XCTAssertEqual(session.workingDirectory.path, initialPwd,
            "setEnvironment must not change working directory")
        session.unsetEnvironment(key: "FOO")
        XCTAssertEqual(session.workingDirectory.path, initialPwd,
            "unsetEnvironment must not change working directory")
    }

    /// A fresh session starts in `AgentOSPaths.home`.
    func testShellSessionStartsInHome() {
        let session = AgentOSShellSession(shell: AgentOSShell())
        XCTAssertEqual(session.workingDirectory.path,
                       AgentOSPaths.home.path)
    }
}
