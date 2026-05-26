import XCTest
@testable import Biscuits

/// Tests for `RoutineStore`, `RoutineScheduler`, and `RoutineRunStore` —
/// the per-project CRUD layer that owns routines, schedules, and the run
/// (task history) records.
@MainActor
final class RoutineStoreAndSchedulerTests: XCTestCase {

    private var tempDir: URL!
    private var workspace: WorkspaceHandle!
    private var projectStore: ProjectStore!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir,
                                                withIntermediateDirectories: true)
        workspace = WorkspaceHandle._fromProvisionedRoot(tempDir)
        projectStore = ProjectStore()
        projectStore.bind(to: workspace)
    }

    override func tearDown() async throws {
        projectStore = nil
        workspace = nil
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    // MARK: - RoutineStore

    func testCreateAndListRoutinesScopedByProject() {
        let store = RoutineStore(projectStore: projectStore)
        store.bind(to: workspace)
        let projectID = projectStore.currentProjectID!

        let r1 = store.create(projectID: projectID, title: "Daily summary", prompt: "Summarize yesterday")
        let r2 = store.create(projectID: projectID, title: "Bug check", prompt: "Look for bugs")
        XCTAssertNotNil(r1)
        XCTAssertNotNil(r2)
        XCTAssertEqual(store.routines(in: projectID).count, 2)

        // Routines for an unrelated project ID return empty.
        XCTAssertEqual(store.routines(in: UUID()).count, 0)
    }

    func testRoutineRoundTripsAcrossReload() {
        let store1 = RoutineStore(projectStore: projectStore)
        store1.bind(to: workspace)
        let projectID = projectStore.currentProjectID!
        let routine = store1.create(projectID: projectID, title: "Persisted", prompt: "Test prompt")!

        // Fresh store reads from disk.
        let store2 = RoutineStore(projectStore: projectStore)
        store2.bind(to: workspace)
        let reloaded = store2.routine(id: routine.id)
        XCTAssertNotNil(reloaded)
        XCTAssertEqual(reloaded?.title, "Persisted")
        XCTAssertEqual(reloaded?.prompt, "Test prompt")
    }

    func testCreateGeneratesWorkflowStepsByDefault() {
        let store = RoutineStore(projectStore: projectStore)
        store.bind(to: workspace)
        let projectID = projectStore.currentProjectID!

        let routine = store.create(
            projectID: projectID,
            title: "Research bug reports",
            prompt: "Research the web, inspect repo code, and write a report"
        )!

        XCTAssertFalse(routine.workflowSteps.isEmpty)
        XCTAssertEqual(routine.workflowSteps.map(\.order), Array(1...routine.workflowSteps.count))
        XCTAssertTrue(routine.workflowSteps.contains { $0.title == "Collect external context" })
        XCTAssertTrue(routine.workflowSteps.contains { $0.tools.contains("terminal") })
        XCTAssertNil(routine.workflowCostTrigger)
    }

    func testCreateCanOptOutOfWorkflowStepsForDiscoverySchedules() {
        let store = RoutineStore(projectStore: projectStore)
        store.bind(to: workspace)
        let projectID = projectStore.currentProjectID!

        let routine = store.create(
            projectID: projectID,
            title: "Loose schedule",
            prompt: "Figure out what needs doing",
            workflowSteps: []
        )!

        XCTAssertTrue(routine.workflowSteps.isEmpty)
    }

    func testUpdateLastRunPersistsCachedFields() {
        let store = RoutineStore(projectStore: projectStore)
        store.bind(to: workspace)
        let projectID = projectStore.currentProjectID!
        let routine = store.create(projectID: projectID, title: "X", prompt: "Y")!

        let now = Date()
        store.updateLastRun(routineID: routine.id, at: now, status: .completed)
        let updated = store.routine(id: routine.id)
        XCTAssertEqual(updated?.lastRunStatus, .completed)
        XCTAssertNotNil(updated?.lastRunAt)
    }

    func testCompletedRunsMarkRoutineAsLearnedAfterThree() {
        let store = RoutineStore(projectStore: projectStore)
        store.bind(to: workspace)
        let projectID = projectStore.currentProjectID!
        let routine = store.create(projectID: projectID, title: "Workflow", prompt: "Do the workflow")!

        store.updateLastRun(routineID: routine.id, at: Date(), status: .failed)
        XCTAssertEqual(store.routine(id: routine.id)?.completedRunCount, 0)

        store.updateLastRun(routineID: routine.id, at: Date(), status: .completed)
        store.updateLastRun(routineID: routine.id, at: Date(), status: .completed)
        XCTAssertFalse(store.routine(id: routine.id)!.isLearnedWorkflow)

        store.updateLastRun(routineID: routine.id, at: Date(), status: .completed)
        let learned = store.routine(id: routine.id)!
        XCTAssertEqual(learned.completedRunCount, 3)
        XCTAssertEqual(learned.learningProgressCount, 3)
        XCTAssertTrue(learned.isLearnedWorkflow)
        XCTAssertNotNil(learned.learnedWorkflowAt)
    }

    // MARK: - RoutineScheduler

    func testScheduleCRUDAndPause() {
        let routineStore = RoutineStore(projectStore: projectStore)
        routineStore.bind(to: workspace)
        let scheduler = RoutineScheduler(projectStore: projectStore, routineStore: routineStore)
        scheduler.bind(to: workspace)
        let projectID = projectStore.currentProjectID!
        let routine = routineStore.create(projectID: projectID, title: "X", prompt: "Y")!

        let schedule = scheduler.create(
            routineID: routine.id,
            projectID: projectID,
            cadence: .daily(hour: 9, minute: 0)
        )
        XCTAssertNotNil(schedule)
        XCTAssertEqual(scheduler.schedules(in: projectID).count, 1)

        scheduler.setPaused(schedule!.id, paused: true)
        XCTAssertTrue(scheduler.schedules(forRoutine: routine.id).first!.isPaused)

        scheduler.setPaused(schedule!.id, paused: false)
        XCTAssertFalse(scheduler.schedules(forRoutine: routine.id).first!.isPaused)

        XCTAssertTrue(scheduler.delete(id: schedule!.id))
        XCTAssertEqual(scheduler.schedules(in: projectID).count, 0)
    }

    func testNextRunTimeForDaily() {
        let routineStore = RoutineStore(projectStore: projectStore)
        routineStore.bind(to: workspace)
        let scheduler = RoutineScheduler(projectStore: projectStore, routineStore: routineStore)
        scheduler.bind(to: workspace)
        let projectID = projectStore.currentProjectID!
        let routine = routineStore.create(projectID: projectID, title: "Daily", prompt: "x")!

        let schedule = scheduler.create(
            routineID: routine.id,
            projectID: projectID,
            cadence: .daily(hour: 23, minute: 59)
        )!

        // For a daily schedule the next run time must always be in the future.
        let now = Date()
        let next = scheduler.nextRunTime(for: schedule, now: now)
        XCTAssertNotNil(next)
        XCTAssertGreaterThan(next!, now.addingTimeInterval(-1), "next run must not be in the past")
    }

    func testNextRunTimeForEveryHours() {
        let routineStore = RoutineStore(projectStore: projectStore)
        routineStore.bind(to: workspace)
        let scheduler = RoutineScheduler(projectStore: projectStore, routineStore: routineStore)
        scheduler.bind(to: workspace)
        let projectID = projectStore.currentProjectID!
        let routine = routineStore.create(projectID: projectID, title: "Every 2h", prompt: "x")!

        let schedule = scheduler.create(
            routineID: routine.id,
            projectID: projectID,
            cadence: .everyHours(2)
        )!
        let now = Date()
        let next = scheduler.nextRunTime(for: schedule, now: now)
        XCTAssertNotNil(next)
        // The first run is `createdAt + 2h` — close to "now + 2h."
        let twoHoursOut = now.addingTimeInterval(2 * 3600)
        XCTAssertEqual(next!.timeIntervalSince(twoHoursOut), 0, accuracy: 5,
                       "first fire of every-2-hours should be ~2h after creation")
    }

    func testPausedScheduleHasNoNextRun() {
        let routineStore = RoutineStore(projectStore: projectStore)
        routineStore.bind(to: workspace)
        let scheduler = RoutineScheduler(projectStore: projectStore, routineStore: routineStore)
        scheduler.bind(to: workspace)
        let projectID = projectStore.currentProjectID!
        let routine = routineStore.create(projectID: projectID, title: "p", prompt: "p")!

        let schedule = scheduler.create(
            routineID: routine.id,
            projectID: projectID,
            cadence: .daily(hour: 9, minute: 0)
        )!
        scheduler.setPaused(schedule.id, paused: true)
        let updated = scheduler.schedules.first(where: { $0.id == schedule.id })!
        XCTAssertNil(scheduler.nextRunTime(for: updated))
    }

    // MARK: - RoutineRunStore

    func testEnqueueAndTransitionRun() {
        let runStore = RoutineRunStore(projectStore: projectStore)
        runStore.bind(to: workspace)
        let projectID = projectStore.currentProjectID!
        let routineID = UUID()

        let run = runStore.enqueue(routineID: routineID, projectID: projectID, trigger: .manual)
        XCTAssertNotNil(run)
        XCTAssertEqual(run?.status, .waiting)
        XCTAssertEqual(runStore.openRuns(in: projectID).count, 1)

        runStore.transition(run!.id, to: .running)
        XCTAssertEqual(runStore.run(id: run!.id)?.status, .running)
        XCTAssertNotNil(runStore.run(id: run!.id)?.startedAt)

        runStore.transition(run!.id, to: .completed, message: "Done")
        let completed = runStore.run(id: run!.id)!
        XCTAssertEqual(completed.status, .completed)
        XCTAssertNotNil(completed.completedAt)
        XCTAssertEqual(runStore.openRuns(in: projectID).count, 0,
                       "completed runs must not appear in openRuns")
    }

    func testApprovalLifecycleOnRun() {
        let runStore = RoutineRunStore(projectStore: projectStore)
        runStore.bind(to: workspace)
        let projectID = projectStore.currentProjectID!
        let run = runStore.enqueue(routineID: UUID(), projectID: projectID, trigger: .manual)!

        runStore.transition(run.id, to: .running)
        runStore.markPendingApproval(run.id, summary: "Edit /tmp/foo")
        let pendingState = runStore.run(id: run.id)!
        XCTAssertEqual(pendingState.status, .needsApproval)
        XCTAssertEqual(pendingState.pendingApprovalSummary, "Edit /tmp/foo")
        XCTAssertTrue(pendingState.events.contains(where: { $0.kind == .approvalRequested }))

        runStore.resolveApproval(run.id, granted: true, summary: "Approved: edit")
        let resumed = runStore.run(id: run.id)!
        XCTAssertEqual(resumed.status, .running)
        XCTAssertNil(resumed.pendingApprovalSummary)
        XCTAssertTrue(resumed.events.contains(where: { $0.kind == .approvalGranted }))

        runStore.resolveApproval(run.id, granted: false, summary: "Denied")
        let denied = runStore.run(id: run.id)!
        XCTAssertEqual(denied.status, .cancelled)
    }
}
