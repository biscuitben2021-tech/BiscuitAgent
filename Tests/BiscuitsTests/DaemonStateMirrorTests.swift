import XCTest
@testable import Biscuits

/// Tests for `DaemonStateMirror` — the NSLock-guarded snapshot read by
/// `DaemonServer` per-conn threads for read-only RPCs (`ping`, `status`,
/// `listTasks`, `taskDetail`). The mirror is the structural fix that
/// keeps the IPC server responsive while MainActor is pinned by long
/// LLM streams.
///
/// The mirror is eventually consistent: writes happen on MainActor, reads
/// happen on per-conn threads, and both converge on a single NSLock. Tests
/// here verify the read/write API and the upsert (insertion-order-preserving)
/// semantics — concurrency stress (write-from-thread-A, read-from-thread-B)
/// is left to integration; here we cover the data semantics.
final class DaemonStateMirrorTests: XCTestCase {

    // MARK: - Boot seed

    func testBootSeedReportsNominalRunningDaemonWithZeroCounts() {
        let started = Date()
        let mirror = DaemonStateMirror(serverStartTime: started)
        let status = mirror.currentStatus()
        XCTAssertTrue(status.isRunning)
        XCTAssertEqual(status.activeTaskCount, 0)
        XCTAssertEqual(status.completedTaskCount, 0)
        XCTAssertEqual(status.failedTaskCount, 0)
        XCTAssertFalse(status.isPaused)
        // uptime is recomputed against wall-clock on read so the value can
        // be slightly above zero by the time we observe it.
        XCTAssertGreaterThanOrEqual(status.uptimeSeconds, 0)
    }

    func testBootSeedHasEmptySummariesAndDetails() {
        let mirror = DaemonStateMirror(serverStartTime: Date())
        XCTAssertEqual(mirror.currentSummaries().count, 0)
        XCTAssertNil(mirror.currentDetail(taskID: UUID()))
    }

    // MARK: - upsertTask preserves insertion order

    func testUpsertAppendsNewIDsAndUpdatesInPlaceForKnownIDs() {
        let mirror = DaemonStateMirror(serverStartTime: Date())

        let id1 = UUID()
        let id2 = UUID()
        let summary1 = Self.makeSummary(id: id1, title: "first", state: .running)
        let summary2 = Self.makeSummary(id: id2, title: "second", state: .queued)
        let detail1 = Self.makeDetail(summary: summary1)
        let detail2 = Self.makeDetail(summary: summary2)

        mirror.upsertTask(summary: summary1, detail: detail1)
        mirror.upsertTask(summary: summary2, detail: detail2)

        let listed = mirror.currentSummaries()
        XCTAssertEqual(listed.count, 2)
        XCTAssertEqual(listed[0].id, id1, "insertion order: first should land at index 0")
        XCTAssertEqual(listed[1].id, id2, "insertion order: second should land at index 1")

        // Re-upsert id1 with a state change. Slot should update in place
        // (still at index 0), and the count must stay at 2.
        let updated1 = Self.makeSummary(id: id1, title: "first", state: .completed)
        mirror.upsertTask(summary: updated1, detail: Self.makeDetail(summary: updated1))

        let listed2 = mirror.currentSummaries()
        XCTAssertEqual(listed2.count, 2)
        XCTAssertEqual(listed2[0].id, id1, "in-place update must not move id1")
        XCTAssertEqual(listed2[0].state, .completed, "state should be reflected")
        XCTAssertEqual(listed2[1].id, id2, "id2 must still trail id1")
    }

    // MARK: - removeTask

    func testRemoveTaskDropsBothSummaryAndDetail() {
        let mirror = DaemonStateMirror(serverStartTime: Date())
        let id = UUID()
        let summary = Self.makeSummary(id: id, title: "doomed", state: .running)
        mirror.upsertTask(summary: summary, detail: Self.makeDetail(summary: summary))
        XCTAssertNotNil(mirror.currentDetail(taskID: id))
        XCTAssertEqual(mirror.currentSummaries().count, 1)

        mirror.removeTask(taskID: id)
        XCTAssertNil(mirror.currentDetail(taskID: id))
        XCTAssertEqual(mirror.currentSummaries().count, 0)
    }

    // MARK: - replaceTasks wholesale rebuild

    func testReplaceTasksReplacesEverything() {
        let mirror = DaemonStateMirror(serverStartTime: Date())
        // Seed with one task.
        let oldID = UUID()
        let old = Self.makeSummary(id: oldID, title: "old", state: .running)
        mirror.upsertTask(summary: old, detail: Self.makeDetail(summary: old))
        XCTAssertEqual(mirror.currentSummaries().count, 1)

        // Wholesale replace with a different set.
        let newID = UUID()
        let new = Self.makeSummary(id: newID, title: "new", state: .queued)
        mirror.replaceTasks(
            summaries: [new],
            details: [newID: Self.makeDetail(summary: new)]
        )
        let listed = mirror.currentSummaries()
        XCTAssertEqual(listed.count, 1)
        XCTAssertEqual(listed[0].id, newID)
        XCTAssertNil(mirror.currentDetail(taskID: oldID), "old detail must be gone")
        XCTAssertNotNil(mirror.currentDetail(taskID: newID))
    }

    // MARK: - updateStatus does not touch summaries

    func testUpdateStatusReplacesStatusOnly() {
        let mirror = DaemonStateMirror(serverStartTime: Date())
        let id = UUID()
        let s = Self.makeSummary(id: id, title: "t", state: .running)
        mirror.upsertTask(summary: s, detail: Self.makeDetail(summary: s))

        let newStatus = DaemonStatus(
            isRunning: true,
            pid: 99999,
            startedAt: Date().addingTimeInterval(-100),
            uptimeSeconds: 100,
            activeTaskCount: 1,
            completedTaskCount: 5,
            failedTaskCount: 2,
            cpuPercent: 12.5,
            memoryMB: 78.0,
            isPaused: true,
            sleepWakeCycles: 3
        )
        mirror.updateStatus(newStatus)

        let s2 = mirror.currentStatus()
        XCTAssertEqual(s2.completedTaskCount, 5)
        XCTAssertEqual(s2.failedTaskCount, 2)
        XCTAssertTrue(s2.isPaused)
        XCTAssertEqual(s2.sleepWakeCycles, 3)

        // Summaries are untouched.
        XCTAssertEqual(mirror.currentSummaries().count, 1)
        XCTAssertEqual(mirror.currentSummaries().first?.id, id)
    }

    // MARK: - currentSnapshot returns an independent copy

    func testCurrentSnapshotReturnsValueCopyNotReference() {
        let mirror = DaemonStateMirror(serverStartTime: Date())
        let id = UUID()
        let s = Self.makeSummary(id: id, title: "task", state: .running)
        mirror.upsertTask(summary: s, detail: Self.makeDetail(summary: s))

        let snap1 = mirror.currentSnapshot()
        XCTAssertEqual(snap1.summaries.count, 1)

        // Mutate the mirror after the snapshot read.
        mirror.removeTask(taskID: id)

        // The earlier snapshot is a copy — it does NOT reflect the later
        // removal. This is the contract callers rely on.
        XCTAssertEqual(snap1.summaries.count, 1, "snapshot must be independent")
        XCTAssertEqual(mirror.currentSummaries().count, 0)
    }

    // MARK: - Helpers

    private static func makeSummary(id: UUID, title: String, state: DaemonTaskState) -> DaemonTaskSummary {
        DaemonTaskSummary(
            id: id,
            title: title,
            state: state,
            conversationID: UUID(),
            conversationTitle: "Test",
            createdAt: Date(),
            updatedAt: Date(),
            progress: 0,
            stepsCompleted: 0,
            stepsTotal: 0,
            errorCount: 0
        )
    }

    private static func makeDetail(summary: DaemonTaskSummary) -> DaemonTaskDetail {
        DaemonTaskDetail(
            summary: summary,
            originalRequest: "test",
            goals: [],
            recentLogLines: [],
            lastErrorMessage: nil
        )
    }
}
