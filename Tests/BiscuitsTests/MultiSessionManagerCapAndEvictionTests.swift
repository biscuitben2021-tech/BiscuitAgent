import XCTest
@testable import Biscuits

/// Tests for `MultiSessionManager.createSession` cap + eviction policy.
///
/// Recent fix (`MultiSessionManager.totalSessionCap = 64`):
///   - When the manager is at the cap and at least one session is in a
///     terminal state (`.completed` / `.failed`), `createSession` evicts the
///     OLDEST terminal session and creates a new one.
///   - When every slot is live (idle / running / awaitingInput), `createSession`
///     refuses to overwrite live work and returns an UNREGISTERED `UUID` so
///     downstream callers' lookups miss cleanly.
@MainActor
final class MultiSessionManagerCapAndEvictionTests: XCTestCase {

    private var tempDir: URL!
    private var settingsStore: BiscuitsSettingsStore!
    private var manager: MultiSessionManager!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir,
                                                withIntermediateDirectories: true)
        settingsStore = BiscuitsSettingsStore(baseDirectory: tempDir)
        let tracker = SharedProgressTracker(workspaceRoot: tempDir)
        let stubSettings = settingsStore!
        manager = MultiSessionManager(
            settingsStore: stubSettings,
            progressTracker: tracker,
            makeRouter: { AssistantToolRouter(settingsStore: stubSettings) },
            makeService: { router in
                AssistantService(settingsStore: stubSettings, toolRouter: router)
            }
        )
    }

    override func tearDown() async throws {
        manager = nil
        settingsStore = nil
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    // MARK: - Cap constant

    func testTotalSessionCapIs64() {
        XCTAssertEqual(MultiSessionManager.totalSessionCap, 64,
                       "Total session cap should remain 64 — change this only if the manager's published-state cost model is revisited.")
    }

    // MARK: - Rejection when all sessions are live
    //
    // Note: the eviction-of-oldest-terminal path requires sessions in a
    // `.completed` / `.failed` state, which is reachable only through
    // `applyTurnResult` — that path requires a live model loop and is
    // intentionally not exercised by this unit suite (per the task brief:
    // "WHAT NOT TO TEST: Real LLM session"). The all-live rejection branch
    // exercises the cap-handling code path that ships the fresh UUID
    // signal callers rely on.

    func testCreateSessionAtCapWithAllLiveReturnsUnregisteredUUID() {
        // Fill to the cap with sessions that are all live (idle).
        var liveIDs: Set<UUID> = []
        for index in 0..<MultiSessionManager.totalSessionCap {
            let id = manager.createSession(seedingMessage: "live-\(index)")
            liveIDs.insert(id)
        }
        XCTAssertEqual(manager.sessions.count, MultiSessionManager.totalSessionCap)
        XCTAssertTrue(manager.sessions.allSatisfy { $0.status == .idle },
                      "fresh sessions start as .idle which is a live state")

        let rejectedID = manager.createSession(seedingMessage: "would-overflow")

        // Returned UUID must NOT correspond to any registered session.
        XCTAssertFalse(manager.sessions.contains(where: { $0.id == rejectedID }),
                       "rejection must return a fresh, UNREGISTERED UUID so caller-side lookups miss")
        XCTAssertFalse(liveIDs.contains(rejectedID),
                       "rejected id should not collide with an existing live id")
        XCTAssertEqual(manager.sessions.count, MultiSessionManager.totalSessionCap,
                       "rejection must NOT overwrite any live session — count is unchanged")
    }

    // MARK: - Below cap path is unchanged

    func testCreateSessionBelowCapAlwaysRegisters() {
        // Sanity: 3 sessions, no eviction, all registered.
        let a = manager.createSession(seedingMessage: "a")
        let b = manager.createSession(seedingMessage: "b")
        let c = manager.createSession(seedingMessage: nil)
        XCTAssertEqual(manager.sessions.count, 3)
        XCTAssertTrue(manager.sessions.contains(where: { $0.id == a }))
        XCTAssertTrue(manager.sessions.contains(where: { $0.id == b }))
        XCTAssertTrue(manager.sessions.contains(where: { $0.id == c }))
    }
}
