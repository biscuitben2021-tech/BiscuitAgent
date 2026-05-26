import XCTest
@testable import Biscuits

/// Tests for `BranchTracker.branchForWrite` and `branchForDelete` covering
/// (a) the "new-entry-only" re-write preservation fix, and (b) the
/// defense-in-depth `..` rejection at the entry point.
///
/// Background:
///   - branchForWrite previously re-built the `BranchFile` on every call,
///     resetting `timestamp` and discarding any prior `contentAfter`. Fix
///     preserves the existing record on re-write so audit-trail timestamps
///     stay stable for the user-facing review UI.
///   - Both branchForWrite and branchForDelete now reject unsafe paths at
///     the entry point. branchForWrite routes to a `_refused_` no-op path
///     under the session root; branchForDelete is a no-op that records
///     nothing (the most dangerous path because it could trigger a
///     removeItem on a traversal-resolved host URL).
@MainActor
final class BranchTrackerWriteRecordTests: XCTestCase {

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

    // MARK: - Re-write preserves first BranchFile (timestamp + operation + contentBefore)

    func testFirstWriteRecordsCreatedWhenContentBeforeIsNil() async {
        let path = "/mnt/workspace/Project/new.swift"
        _ = await tracker.branchForWrite(path, contentBefore: nil)
        let entry = tracker.branchedFiles[path]
        XCTAssertEqual(entry?.operation, .created,
                       "nil contentBefore should record as .created")
        XCTAssertNil(entry?.contentBefore)
    }

    func testFirstWriteRecordsModifiedWhenContentBeforeProvided() async {
        let path = "/mnt/workspace/Project/existing.swift"
        _ = await tracker.branchForWrite(path, contentBefore: "old")
        let entry = tracker.branchedFiles[path]
        XCTAssertEqual(entry?.operation, .modified,
                       "non-nil contentBefore should record as .modified")
        XCTAssertEqual(entry?.contentBefore, "old")
    }

    func testRewritePreservesOriginalTimestamp() async throws {
        let path = "/mnt/workspace/Project/edit.swift"
        _ = await tracker.branchForWrite(path, contentBefore: "v1")
        let firstTimestamp = tracker.branchedFiles[path]?.timestamp
        XCTAssertNotNil(firstTimestamp)

        // Force a measurable gap so a buggy re-init would produce a
        // later timestamp.
        try await Task.sleep(nanoseconds: 50_000_000) // 50ms

        _ = await tracker.branchForWrite(path, contentBefore: "v2")
        let secondTimestamp = tracker.branchedFiles[path]?.timestamp
        XCTAssertEqual(firstTimestamp, secondTimestamp,
                       "Re-write must preserve the first-write timestamp")
    }

    func testRewritePreservesOriginalOperationAndContentBefore() async {
        let path = "/mnt/workspace/Project/edit.swift"
        // First write: this is a .created (file didn't exist before).
        _ = await tracker.branchForWrite(path, contentBefore: nil)
        XCTAssertEqual(tracker.branchedFiles[path]?.operation, .created)

        // Subsequent write tries to pretend it's a .modified by passing
        // a non-nil contentBefore. The original `.created` record must
        // win — otherwise audit history would lie about whether the
        // agent created or only edited the file.
        _ = await tracker.branchForWrite(path, contentBefore: "fake_before")
        XCTAssertEqual(tracker.branchedFiles[path]?.operation, .created,
                       "Re-write must not flip .created to .modified")
        XCTAssertNil(tracker.branchedFiles[path]?.contentBefore,
                     "Re-write must preserve original (nil) contentBefore")
    }

    func testRewritePreservesPriorContentAfter() async {
        let path = "/mnt/workspace/Project/edit.swift"
        _ = await tracker.branchForWrite(path, contentBefore: "v0")
        tracker.updateContentAfter(path, content: "v1")
        XCTAssertEqual(tracker.branchedFiles[path]?.contentAfter, "v1")

        // Re-write occurs (second tool call to the same path within the
        // session). The caller will update contentAfter again, but the
        // prior contentAfter should survive this call's record-write.
        _ = await tracker.branchForWrite(path, contentBefore: "v1")
        XCTAssertEqual(tracker.branchedFiles[path]?.contentAfter, "v1",
                       "Re-write must not clobber prior contentAfter to nil")
    }

    func testRewritePreservesIDAndBranchPath() async {
        let path = "/mnt/workspace/Project/edit.swift"
        _ = await tracker.branchForWrite(path, contentBefore: "v0")
        let firstID = tracker.branchedFiles[path]?.id
        let firstBranchPath = tracker.branchedFiles[path]?.branchPath
        XCTAssertNotNil(firstID)

        _ = await tracker.branchForWrite(path, contentBefore: "v1")
        XCTAssertEqual(tracker.branchedFiles[path]?.id, firstID,
                       "Re-write must preserve the BranchFile.id")
        XCTAssertEqual(tracker.branchedFiles[path]?.branchPath, firstBranchPath,
                       "Re-write must preserve the branch-copy path")
    }

    // MARK: - Unsafe-path rejection at entry point

    func testBranchForWriteRefusesTraversalAndReturnsRefusedPath() async {
        let unsafe = "/mnt/workspace/Project/../../escape.txt"
        let branchPath = await tracker.branchForWrite(unsafe, contentBefore: "x")
        // Unsafe paths are routed to a session-scoped no-op `_refused_`
        // path so callers don't crash, but never resolve to a host URL.
        XCTAssertTrue(branchPath.hasSuffix("/_refused_"),
                      "Unsafe path must route to a refused sentinel, got \(branchPath)")
        // And the tracker must not record an entry for the unsafe path.
        XCTAssertNil(tracker.branchedFiles[unsafe],
                     "Unsafe path must not enter the branchedFiles map")
    }

    func testBranchForWriteRefusesNonWorkspacePrefixedPath() async {
        let outside = "/tmp/ssh/id_rsa"
        let branchPath = await tracker.branchForWrite(outside, contentBefore: nil)
        XCTAssertTrue(branchPath.hasSuffix("/_refused_"))
        XCTAssertNil(tracker.branchedFiles[outside])
    }

    func testBranchForWriteRefusesBareWorkspaceRoot() async {
        // Empty relative — would otherwise resolve to `/mnt/workspace/`
        // itself, which is not a file.
        let bare = "/mnt/workspace/"
        let branchPath = await tracker.branchForWrite(bare, contentBefore: nil)
        XCTAssertTrue(branchPath.hasSuffix("/_refused_"))
    }

    func testBranchForDeleteSilentlyDropsUnsafePath() {
        // The most dangerous vector: on user Accept, branchForDelete
        // resolves to a host URL and calls FileManager.removeItem. A
        // traversal-poisoned path here used to delete arbitrary user
        // files outside the mounted folder.
        let unsafe = "/mnt/workspace/Project/../../etc/passwd"
        tracker.branchForDelete(unsafe, contentBefore: nil)
        XCTAssertNil(tracker.branchedFiles[unsafe],
                     "Unsafe path must never enter branchedFiles as a delete")
        XCTAssertTrue(tracker.branchedFiles.isEmpty)
    }

    func testBranchForDeleteDoesRecordSafePath() {
        let safe = "/mnt/workspace/Project/old.swift"
        tracker.branchForDelete(safe, contentBefore: "doomed")
        XCTAssertEqual(tracker.branchedFiles[safe]?.operation, .deleted)
        XCTAssertEqual(tracker.branchedFiles[safe]?.contentBefore, "doomed")
    }

    // MARK: - updateContentAfter is a no-op when path not branched

    func testUpdateContentAfterIgnoresUnknownPath() {
        // Defensive: if `updateContentAfter` is called for a path that
        // was never branched (e.g. the write was refused), it must be a
        // silent no-op rather than crashing.
        tracker.updateContentAfter("/mnt/workspace/Project/never_branched.swift",
                                   content: "anything")
        XCTAssertTrue(tracker.branchedFiles.isEmpty)
    }

    // MARK: - Session lifecycle / pending count

    func testStartSessionMakesItActive() {
        XCTAssertNil(tracker.activeSession)
        _ = tracker.startSession()
        XCTAssertNotNil(tracker.activeSession)
    }

    func testStartSessionReturnsExistingSession() {
        let first = tracker.startSession()
        let second = tracker.startSession()
        XCTAssertEqual(first.id, second.id,
                       "startSession must be idempotent while one is active")
    }

    func testPendingCountReflectsBranchedFilesAcrossOperations() async {
        let a = "/mnt/workspace/Project/a.txt"
        let b = "/mnt/workspace/Project/b.txt"
        let c = "/mnt/workspace/Project/c.txt"
        _ = await tracker.branchForWrite(a, contentBefore: nil)
        _ = await tracker.branchForWrite(b, contentBefore: "old")
        tracker.branchForDelete(c, contentBefore: "doomed")
        XCTAssertEqual(tracker.pendingCount, 3)
    }
}
