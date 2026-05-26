import XCTest
@testable import Biscuits

/// Tests for `AutonomousStatePersistence` — the file-backed snapshot store
/// that the autonomous loop uses for crash recovery.
///
/// We exercise:
///   - Round-trip save/load of `AutonomousLoopSnapshot`
///   - Corrupt-file recovery: `load()` deletes a malformed file and returns nil
///   - `clear()` and `clearPlan()` idempotency
///   - Atomic write produces a 0600 file (the umask narrowing)
///   - Round-trip save/load of `ExecutionPlan`
///   - `updatePlanStep(stepID:status:)` patches in place
final class AutonomousStatePersistenceTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
    }

    // MARK: - Helpers

    private func makeSnapshot() -> AutonomousLoopSnapshot {
        AutonomousLoopSnapshot(
            id: UUID(),
            conversationID: UUID(),
            conversationTitle: "Build a webapp",
            originalRequest: "Build me a webapp",
            overallGoal: "ship the v1",
            redirections: ["focus on auth first"],
            tasks: [
                .init(id: UUID(), description: "set up project",
                      status: "completed", result: "done", errorCount: 0, attempts: 1),
                .init(id: UUID(), description: "write tests",
                      status: "inProgress", result: nil, errorCount: 1, attempts: 2)
            ],
            currentIndex: 1,
            totalErrorsUsed: 1,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_500),
            rootGoal: nil,
            cursorGoalID: nil
        )
    }

    // MARK: - Snapshot round-trip

    func testSaveAndLoadRoundTripsSnapshot() {
        let store = AutonomousStatePersistence(directory: tempDir)
        let snapshot = makeSnapshot()
        store.save(snapshot)

        let loaded = store.load()
        XCTAssertNotNil(loaded)
        XCTAssertEqual(loaded?.id, snapshot.id)
        XCTAssertEqual(loaded?.conversationTitle, "Build a webapp")
        XCTAssertEqual(loaded?.tasks.count, 2)
        XCTAssertEqual(loaded?.tasks[0].status, "completed")
        XCTAssertEqual(loaded?.tasks[1].errorCount, 1)
        XCTAssertEqual(loaded?.currentIndex, 1)
        XCTAssertEqual(loaded?.totalErrorsUsed, 1)
        XCTAssertEqual(loaded?.redirections, ["focus on auth first"])
    }

    func testLoadOnMissingFileReturnsNil() {
        let store = AutonomousStatePersistence(directory: tempDir)
        XCTAssertNil(store.load(), "load() on a missing file must return nil, not throw")
    }

    func testLoadOnCorruptFileDeletesAndReturnsNil() throws {
        let store = AutonomousStatePersistence(directory: tempDir)
        // Write garbage to the snapshot file path.
        let fileURL = tempDir.appendingPathComponent("AutonomousState.json")
        try Data("not valid json".utf8).write(to: fileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        XCTAssertNil(store.load(),
                     "load() must return nil for corrupt files")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path),
                       "corrupt file must be deleted so a stale snapshot can't pin the resume banner")
    }

    // MARK: - clear()

    func testClearRemovesSnapshotFile() {
        let store = AutonomousStatePersistence(directory: tempDir)
        store.save(makeSnapshot())
        let fileURL = tempDir.appendingPathComponent("AutonomousState.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        store.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testClearOnMissingFileIsIdempotent() {
        let store = AutonomousStatePersistence(directory: tempDir)
        // No file yet — clear should not throw and should be a no-op.
        store.clear()
        XCTAssertNil(store.load())
    }

    // MARK: - 0600 birth mode

    /// The snapshot save path wraps the write in `umask(0o077)` so the temp
    /// file is born 0600 (not 0644 — there's a brief window between atomic
    /// rename and any later setAttributes during which a 0644 file would
    /// be world-readable).
    func testSnapshotFileBornAt0600Mode() throws {
        let store = AutonomousStatePersistence(directory: tempDir)
        store.save(makeSnapshot())

        let fileURL = tempDir.appendingPathComponent("AutonomousState.json")
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.uint16Value ?? 0
        XCTAssertEqual(perms & 0o777, 0o600,
                       "snapshot file must be 0600 (TOCTOU guard against credentials leak)")
    }

    // MARK: - Execution plan round-trip

    func testSavePlanAndLoadPlanRoundTrips() {
        let store = AutonomousStatePersistence(directory: tempDir)
        let plan = ExecutionPlan(
            goal: "Refactor module",
            steps: [
                PlanStep(id: "step-1", action: "search", description: "scan codebase"),
                PlanStep(id: "step-2", action: "edit", description: "apply refactor",
                         dependsOn: ["step-1"])
            ]
        )
        store.savePlan(plan)

        let loaded = store.loadPlan()
        XCTAssertNotNil(loaded)
        XCTAssertEqual(loaded?.goal, "Refactor module")
        XCTAssertEqual(loaded?.steps.count, 2)
        XCTAssertEqual(loaded?.steps[0].id, "step-1")
        XCTAssertEqual(loaded?.steps[1].dependsOn, ["step-1"])
    }

    func testLoadPlanOnCorruptFileDeletesAndReturnsNil() throws {
        let store = AutonomousStatePersistence(directory: tempDir)
        let fileURL = tempDir.appendingPathComponent("ExecutionPlan.json")
        try Data("garbage".utf8).write(to: fileURL)

        XCTAssertNil(store.loadPlan())
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path),
                       "corrupt plan file must be deleted")
    }

    func testClearPlanRemovesFileAndIsIdempotent() {
        let store = AutonomousStatePersistence(directory: tempDir)
        let plan = ExecutionPlan(goal: "g", steps: [
            PlanStep(action: "x", description: "y")
        ])
        store.savePlan(plan)
        let fileURL = tempDir.appendingPathComponent("ExecutionPlan.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        store.clearPlan()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        // Second clear is a no-op.
        store.clearPlan()
    }

    // MARK: - updatePlanStep

    func testUpdatePlanStepByIDPatchesAndPersists() {
        let store = AutonomousStatePersistence(directory: tempDir)
        let plan = ExecutionPlan(
            goal: "g",
            steps: [
                PlanStep(id: "step-a", action: "x", description: "a"),
                PlanStep(id: "step-b", action: "y", description: "b")
            ]
        )
        store.savePlan(plan)

        store.updatePlanStep(stepID: "step-a", status: .completed)
        let reloaded = store.loadPlan()
        XCTAssertEqual(reloaded?.steps[0].status, .completed)
        XCTAssertEqual(reloaded?.steps[1].status, .pending,
                       "untouched step must keep its prior status")
    }

    func testUpdatePlanStepByIDIsNoOpWhenStepMissing() {
        let store = AutonomousStatePersistence(directory: tempDir)
        let plan = ExecutionPlan(goal: "g", steps: [
            PlanStep(id: "real", action: "x", description: "y")
        ])
        store.savePlan(plan)
        // Update a non-existent ID — should not crash, should not affect plan.
        store.updatePlanStep(stepID: "ghost", status: .failed)
        let reloaded = store.loadPlan()
        XCTAssertEqual(reloaded?.steps.first?.status, .pending,
                       "missing-ID update must not affect existing steps")
    }

    func testUpdatePlanStepByIndexPatchesAndPersists() {
        let store = AutonomousStatePersistence(directory: tempDir)
        let plan = ExecutionPlan(goal: "g", steps: [
            PlanStep(action: "x", description: "first"),
            PlanStep(action: "y", description: "second")
        ])
        store.savePlan(plan)
        store.updatePlanStep(atIndex: 1, status: .inProgress)
        let reloaded = store.loadPlan()
        XCTAssertEqual(reloaded?.steps[1].status, .inProgress)
        XCTAssertEqual(reloaded?.steps[0].status, .pending)
    }

    func testUpdatePlanStepByIndexOutOfRangeIsNoOp() {
        let store = AutonomousStatePersistence(directory: tempDir)
        let plan = ExecutionPlan(goal: "g", steps: [
            PlanStep(action: "x", description: "first")
        ])
        store.savePlan(plan)
        // Negative index and out-of-range index should not crash.
        store.updatePlanStep(atIndex: -1, status: .failed)
        store.updatePlanStep(atIndex: 99, status: .failed)
        let reloaded = store.loadPlan()
        XCTAssertEqual(reloaded?.steps.first?.status, .pending)
    }

    func testUpdatePlanStepWithNoPlanOnDiskIsNoOp() {
        let store = AutonomousStatePersistence(directory: tempDir)
        // No plan saved yet.
        store.updatePlanStep(stepID: "x", status: .completed)
        store.updatePlanStep(atIndex: 0, status: .completed)
        XCTAssertNil(store.loadPlan())
    }

    // MARK: - PersistedTask + PersistedGoal round-trip

    func testPersistedTaskRoundTrips() throws {
        let original = AutonomousLoopSnapshot.PersistedTask(
            id: UUID(),
            description: "t",
            status: "inProgress",
            result: "partial",
            errorCount: 2,
            attempts: 3
        )
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let data = try encoder.encode(original)
        let decoded = try decoder.decode(AutonomousLoopSnapshot.PersistedTask.self, from: data)
        XCTAssertEqual(decoded, original)
    }
}
