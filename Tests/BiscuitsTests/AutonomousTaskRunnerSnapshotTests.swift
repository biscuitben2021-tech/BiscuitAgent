import XCTest
@testable import Biscuits

/// Tests for `AutonomousTaskRunner` snapshot data model + restore-path bug fixes.
///
/// Two recent bug fixes are covered here:
///   1. `TaskPhase.id` is now `var` (not `let`), so the restore path can
///      preserve the persisted UUID across a crash boundary. Without this
///      fix, every restore minted a fresh UUID and SwiftUI's `ForEach`
///      re-mounted every row.
///   2. `currentPhaseIndex` is clamped into `0...phases.count` on restore.
///      A corrupt snapshot with an out-of-range value previously trapped on
///      `currentPhaseIndex..<phases.count`.
///
/// These tests exercise the data layer directly — they do NOT spin up the
/// full `AutonomousTaskRunner` (which needs `AutonomousAgentLoop` +
/// `AssistantService`). The bug fixes live in the snapshot decode/restore
/// step, which is just struct manipulation.
final class AutonomousTaskRunnerSnapshotTests: XCTestCase {

    // MARK: - TaskPhase id mutability

    func testTaskPhaseIDIsMutableForRestorePath() {
        // The fix makes `id` a `var` so a persisted UUID can be reapplied
        // after `init(index:name:description:)` mints a fresh one.
        var phase = TaskPhase(index: 0, name: "Phase 1", description: "do it")
        let originalID = phase.id
        let persistedID = UUID()
        XCTAssertNotEqual(originalID, persistedID,
                          "sanity: fresh init must not collide with the persisted id")
        phase.id = persistedID
        XCTAssertEqual(phase.id, persistedID,
                       "TaskPhase.id must be var so restoreFromSnapshot can preserve identity")
    }

    // MARK: - PersistedPhase round-trip

    func testPersistedPhaseRoundTripsThroughJSON() throws {
        let id = UUID()
        let original = TaskRunnerSnapshot.PersistedPhase(
            id: id,
            index: 2,
            name: "Build",
            description: "compile and link",
            status: "completed",
            debugAttempts: 1,
            reviewErrors: "warn: deprecated",
            result: "Built successfully"
        )
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let data = try encoder.encode(original)
        let decoded = try decoder.decode(TaskRunnerSnapshot.PersistedPhase.self, from: data)
        XCTAssertEqual(decoded, original)
        XCTAssertEqual(decoded.id, id)
        XCTAssertEqual(decoded.index, 2)
        XCTAssertEqual(decoded.status, "completed")
    }

    func testTaskRunnerSnapshotRoundTripsThroughJSON() throws {
        let snapshot = TaskRunnerSnapshot(
            originalPrompt: "Build a website",
            overallGoal: "ship the marketing site",
            phases: [
                .init(id: UUID(), index: 0, name: "Plan",
                      description: "outline", status: "completed",
                      debugAttempts: 0, reviewErrors: nil, result: "done"),
                .init(id: UUID(), index: 1, name: "Build",
                      description: "html/css", status: "executing",
                      debugAttempts: 2, reviewErrors: "css invalid",
                      result: nil)
            ],
            currentPhaseIndex: 1,
            state: "executing",
            conversationID: UUID(),
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_100),
            totalCostUSD: 0.42
        )
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let data = try encoder.encode(snapshot)
        let decoded = try decoder.decode(TaskRunnerSnapshot.self, from: data)
        XCTAssertEqual(decoded, snapshot)
        XCTAssertEqual(decoded.phases.count, 2)
        XCTAssertEqual(decoded.currentPhaseIndex, 1)
        XCTAssertEqual(decoded.totalCostUSD, 0.42, accuracy: 1e-9)
    }

    // MARK: - PhaseStatus

    func testPhaseStatusTerminalSet() {
        XCTAssertTrue(PhaseStatus.completed.isTerminal)
        XCTAssertTrue(PhaseStatus.failed.isTerminal)
        XCTAssertTrue(PhaseStatus.skipped.isTerminal)
        XCTAssertFalse(PhaseStatus.pending.isTerminal)
        XCTAssertFalse(PhaseStatus.executing.isTerminal)
        XCTAssertFalse(PhaseStatus.reviewing.isTerminal)
        XCTAssertFalse(PhaseStatus.debugging.isTerminal)
    }

    func testPhaseStatusIconNonEmpty() {
        for status in [PhaseStatus.pending, .executing, .reviewing,
                       .debugging, .completed, .failed, .skipped] {
            XCTAssertFalse(status.icon.isEmpty,
                           "every status must surface an SF Symbol")
        }
    }

    func testPhaseStatusRawValueRoundTrip() {
        // The persisted snapshot stores `status` as a raw string and decodes
        // it via `PhaseStatus(rawValue:)`. Cover every case so a future
        // rename can't silently break the restore path.
        for status in [PhaseStatus.pending, .executing, .reviewing,
                       .debugging, .completed, .failed, .skipped] {
            let raw = status.rawValue
            XCTAssertEqual(PhaseStatus(rawValue: raw), status,
                           "raw value round-trip failed for \(status)")
        }
        XCTAssertNil(PhaseStatus(rawValue: "garbage"))
    }

    // MARK: - ProgressEntry

    func testProgressEntryHasUniqueIDPerInit() {
        let a = ProgressEntry(category: .info, message: "hi")
        let b = ProgressEntry(category: .info, message: "hi")
        XCTAssertNotEqual(a.id, b.id,
                          "ProgressEntry must mint a fresh UUID per instance")
    }

    func testProgressEntryCarriesPhaseIndex() {
        let entry = ProgressEntry(phaseIndex: 3, category: .executing, message: "go")
        XCTAssertEqual(entry.phaseIndex, 3)
        XCTAssertEqual(entry.category, .executing)
        XCTAssertEqual(entry.message, "go")
    }

    // MARK: - Clamp logic for currentPhaseIndex

    /// The restore path performs `max(0, min(snapshot.currentPhaseIndex, phases.count))`.
    /// Validate every interesting case directly so a future refactor of the
    /// clamp formula has an executable spec.
    func testCurrentPhaseIndexClampWithinRange() {
        let phaseCount = 3
        let clamped = clampIndex(snapshotValue: 2, phaseCount: phaseCount)
        XCTAssertEqual(clamped, 2, "in-range indexes are preserved")
    }

    func testCurrentPhaseIndexClampNegativeBecomesZero() {
        // A corrupted snapshot with a negative `currentPhaseIndex` would
        // trap on `currentPhaseIndex..<phases.count`.
        let phaseCount = 5
        let clamped = clampIndex(snapshotValue: -3, phaseCount: phaseCount)
        XCTAssertEqual(clamped, 0,
                       "negative index must clamp to 0 to avoid range trap")
    }

    func testCurrentPhaseIndexClampOverflowBecomesPhaseCount() {
        let phaseCount = 4
        let clamped = clampIndex(snapshotValue: 999, phaseCount: phaseCount)
        XCTAssertEqual(clamped, phaseCount,
                       "out-of-range index must clamp to phases.count (empty resume)")
    }

    func testCurrentPhaseIndexClampWithEmptyPhases() {
        // After a corrupted phases array decode collapsed to empty, the
        // resume path must still produce a non-trapping range. `[0..<0]`
        // is empty (legal); `[1..<0]` would trap.
        let phaseCount = 0
        XCTAssertEqual(clampIndex(snapshotValue: 0, phaseCount: phaseCount), 0)
        XCTAssertEqual(clampIndex(snapshotValue: 5, phaseCount: phaseCount), 0)
        XCTAssertEqual(clampIndex(snapshotValue: -2, phaseCount: phaseCount), 0)
    }

    func testCurrentPhaseIndexClampAtPhaseCountIsAllowed() {
        // `phases.count` itself is a legal cursor — it means "all phases
        // done, nothing more to start". The for-loop range `count..<count`
        // is empty, so no work happens.
        let phaseCount = 3
        XCTAssertEqual(clampIndex(snapshotValue: 3, phaseCount: phaseCount), 3)
    }

    // MARK: - PersistedPhase to TaskPhase id reapplication

    /// The bug fix re-applies `p.id` after `TaskPhase.init(...)` mints a
    /// fresh UUID. Validate that re-application both works and survives
    /// every field assignment on the restore path.
    func testRestoreReappliesPersistedIDAndFields() {
        let persistedID = UUID()
        let persisted = TaskRunnerSnapshot.PersistedPhase(
            id: persistedID,
            index: 7,
            name: "Custom",
            description: "do specific work",
            status: PhaseStatus.debugging.rawValue,
            debugAttempts: 2,
            reviewErrors: "tests failing",
            result: nil
        )

        var phase = TaskPhase(index: persisted.index,
                              name: persisted.name,
                              description: persisted.description)
        XCTAssertNotEqual(phase.id, persistedID,
                          "init must mint a fresh UUID before restore overwrites it")

        // Replay the restore steps.
        phase.id = persisted.id
        phase.status = PhaseStatus(rawValue: persisted.status) ?? .pending
        phase.debugAttempts = persisted.debugAttempts
        phase.reviewErrors = persisted.reviewErrors
        phase.result = persisted.result

        XCTAssertEqual(phase.id, persistedID,
                       "BUG FIX: persisted UUID must survive restore")
        XCTAssertEqual(phase.status, .debugging)
        XCTAssertEqual(phase.debugAttempts, 2)
        XCTAssertEqual(phase.reviewErrors, "tests failing")
        XCTAssertNil(phase.result)
        XCTAssertEqual(phase.name, "Custom")
        XCTAssertEqual(phase.index, 7)
    }

    func testRestoreFallsBackToPendingForUnknownStatus() {
        // A snapshot encoded under a future PhaseStatus rawValue must still
        // round-trip — the restore path falls back to `.pending`.
        var phase = TaskPhase(index: 0, name: "X", description: "y")
        phase.status = PhaseStatus(rawValue: "totallyMadeUpStatus") ?? .pending
        XCTAssertEqual(phase.status, .pending)
    }

    // MARK: - Helpers

    /// Mirror of the restore path's clamp:
    ///   `currentPhaseIndex = max(0, min(snapshot.currentPhaseIndex, phases.count))`
    private func clampIndex(snapshotValue: Int, phaseCount: Int) -> Int {
        max(0, min(snapshotValue, phaseCount))
    }
}
