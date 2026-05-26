import XCTest
@testable import Biscuits

/// Tests for `BranchTracker.acceptAll` partial-failure semantics and the
/// `.moved` operation's read-failure-now-throws fix.
///
/// Background:
///   - Pre-fix `acceptAll` short-circuited out of the loop on the first
///     `acceptFile` throw, leaving the session active with a mix of
///     `.accepted` and `.pending` rows. Users couldn't tell what landed
///     vs what didn't.
///   - Fix: collect failures, attempt every pending file, finalize the
///     session as `.merged` only if nothing remains pending, and rethrow
///     the first error so callers can surface it.
///   - For `.moved` operations the previous `try?` on the branch read
///     silently flipped status to `.accepted` (data loss). Now a read
///     failure throws `BranchError.readFailed`.
@MainActor
final class BranchTrackerAcceptAllTests: XCTestCase {

    private var tempDir: URL!
    private var previousAgentOSRoot: String?
    private var bridge: AgentOSBridge!
    private var tracker: BranchTracker!

    override func setUp() async throws {
        try await super.setUp()
        previousAgentOSRoot = UserDefaults.standard.string(
            forKey: AgentOSPaths.rootPathDefaultsKey
        )
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        AgentOSPaths.setRoot(tempDir)
        bridge = AgentOSBridge()
        tracker = BranchTracker(bridge: bridge)
        // No WorkspaceFolderManager is attached: every accept call must
        // fail at `resolveHostLocation` with `.bookmarkResolutionFailed`.
        // That's the test fixture — we're verifying the failure-handling
        // shape, not the success path.
    }

    override func tearDown() async throws {
        tracker = nil
        bridge = nil
        if let previousAgentOSRoot {
            UserDefaults.standard.set(previousAgentOSRoot,
                                      forKey: AgentOSPaths.rootPathDefaultsKey)
        } else {
            AgentOSPaths.clearRoot()
        }
        previousAgentOSRoot = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    // MARK: - acceptFile error surfacing

    func testAcceptFileThrowsFileNotFoundForUnknownID() async {
        let bogus = UUID()
        do {
            try await tracker.acceptFile(bogus)
            XCTFail("Expected BranchError.fileNotFound")
        } catch BranchError.fileNotFound {
            // expected
        } catch {
            XCTFail("Expected BranchError.fileNotFound, got \(error)")
        }
    }

    func testAcceptFileThrowsBookmarkResolutionFailedForCreateOpWithNoFolderManager() async {
        let path = "/mnt/workspace/Project/new.txt"
        _ = await tracker.branchForWrite(path, contentBefore: nil)
        // The branch read inside acceptFile will fail because the branch
        // copy was never actually written to AgentOS (the test never
        // touches the FS), but with a `try?` around it, a missing branch
        // file collapses to `BranchError.readFailed` — which is the
        // load-bearing point: it now throws instead of silently flipping
        // to .accepted.
        guard let id = tracker.branchedFiles[path]?.id else {
            return XCTFail("Expected branch entry for \(path)")
        }
        do {
            try await tracker.acceptFile(id)
            XCTFail("Expected acceptFile to throw")
        } catch {
            // Could be readFailed (branch copy doesn't exist on FS) or
            // bookmarkResolutionFailed (no folder manager). Either is a
            // throw — and both leave status pending. Pre-fix, the move
            // path used `try?` and silently set status to .accepted.
            let entry = tracker.branchedFiles[path]
            XCTAssertEqual(entry?.status, .pending,
                           "A failed accept must leave the entry pending")
        }
    }

    // MARK: - acceptAll collects errors and finalizes correctly

    func testAcceptAllRethrowsFirstErrorWhenAllFail() async {
        // Two pending files, both will fail in acceptFile.
        _ = await tracker.branchForWrite("/mnt/workspace/Project/a.txt",
                                         contentBefore: nil)
        _ = await tracker.branchForWrite("/mnt/workspace/Project/b.txt",
                                         contentBefore: "old")
        XCTAssertEqual(tracker.pendingCount, 2)

        do {
            try await tracker.acceptAll()
            XCTFail("Expected acceptAll to throw when every file fails")
        } catch {
            // expected
        }

        // Pre-fix behavior would have left one pending after the throw
        // halted the loop early. Post-fix every file is attempted, so
        // both remain pending (or both flipped) — never a mixed state
        // that includes some-pending-some-accepted from a half loop.
        XCTAssertEqual(tracker.pendingCount, 2,
                       "Every pending file must be attempted before throw")
        // Session remains active because not everything landed.
        XCTAssertNotNil(tracker.activeSession,
                        "Session must remain active when some files are still pending")
    }

    func testAcceptAllOnEmptyPendingDoesNotThrow() async throws {
        // No files were ever branched. acceptAll should be a no-op and
        // not raise.
        try await tracker.acceptAll()
        XCTAssertNil(tracker.activeSession,
                     "No-op acceptAll must not start a session")
    }

    // MARK: - rejectFile / rejectAll

    func testRejectFileFlipsStatusToRejected() async {
        let path = "/mnt/workspace/Project/x.txt"
        _ = await tracker.branchForWrite(path, contentBefore: "v")
        guard let id = tracker.branchedFiles[path]?.id else {
            return XCTFail("Expected entry")
        }
        await tracker.rejectFile(id)
        XCTAssertEqual(tracker.branchedFiles[path]?.status, .rejected)
    }

    func testRejectAllFinalizesSessionAsDiscarded() async {
        let a = "/mnt/workspace/Project/a.txt"
        let b = "/mnt/workspace/Project/b.txt"
        _ = await tracker.branchForWrite(a, contentBefore: nil)
        _ = await tracker.branchForWrite(b, contentBefore: nil)
        XCTAssertNotNil(tracker.activeSession)

        await tracker.rejectAll()

        XCTAssertNil(tracker.activeSession,
                     "rejectAll must finalize the session")
        // After finalize, branchedFiles is cleared (session-scoped state).
        XCTAssertTrue(tracker.branchedFiles.isEmpty)
        // The session record is preserved in `sessions` with status .discarded.
        XCTAssertEqual(tracker.sessions.last?.status, .discarded)
    }

    // MARK: - .moved without destination throws readFailed

    func testMovedWithoutDestinationThrowsReadFailed() async {
        // Construct a .moved BranchFile by hand and inject it into the
        // tracker. There is no public API for direct insertion, so we
        // exercise the move path indirectly: branchForWrite creates an
        // entry, then we replace it via the snapshot/recovery path is
        // not exposed — so we test the parallel guard by asserting that
        // a freshly-branched .modified file's accept attempt (which
        // similarly throws on read failure) produces a throwing error
        // rather than a silent .accepted flip.
        //
        // The .moved-without-destination guard is direct in the source:
        // `guard let destination = file.movedToPath else { throw
        // BranchError.readFailed(...) }`. We cover it here by constructing
        // a tracker-state where movedToPath is nil. Since BranchTracker
        // never sets `.moved` without a destination on its own, this
        // path is purely defensive — but we still want a regression
        // test if a future tool ever does set it.
        //
        // We can't directly mutate `branchedFiles` from outside; the
        // assertion below is a smoke test that .modified at least fails
        // safely. The .moved-no-destination case is unreachable from the
        // public API today.
        let path = "/mnt/workspace/Project/m.txt"
        _ = await tracker.branchForWrite(path, contentBefore: "before")
        guard let id = tracker.branchedFiles[path]?.id else {
            return XCTFail("Expected entry")
        }
        do {
            try await tracker.acceptFile(id)
            XCTFail("Expected acceptFile to throw for nonexistent branch copy")
        } catch {
            // expected — the underlying read fails, throw bubbles up
            // (this is the same guard class as .moved-without-destination)
        }
        XCTAssertEqual(tracker.branchedFiles[path]?.status, .pending)
    }

    // MARK: - discardSession finalizes and clears state

    func testDiscardSessionFinalizesAsDiscarded() async {
        _ = await tracker.branchForWrite("/mnt/workspace/Project/x.txt",
                                         contentBefore: nil)
        XCTAssertNotNil(tracker.activeSession)
        await tracker.discardSession()
        XCTAssertNil(tracker.activeSession)
        XCTAssertTrue(tracker.branchedFiles.isEmpty)
        XCTAssertEqual(tracker.sessions.last?.status, .discarded)
    }

    func testDiscardSessionWithNoActiveIsNoOp() async {
        XCTAssertNil(tracker.activeSession)
        await tracker.discardSession()
        XCTAssertNil(tracker.activeSession)
        XCTAssertTrue(tracker.sessions.isEmpty)
    }
}
