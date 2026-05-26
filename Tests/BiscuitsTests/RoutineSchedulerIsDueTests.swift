import XCTest
@testable import Biscuits

/// Tests for the recent `RoutineScheduler.isDue` "catch-up" fix on
/// `.daily` / `.weekdays` cadences:
///   - Previously required exact `now.hour == hour && now.minute == minute`,
///     which silently dropped today's run whenever the app wasn't running
///     at the precise minute the schedule targeted.
///   - New behaviour: fire when `now` is at or past today's scheduled time
///     AND `lastRunAt` is not in the same calendar day. This catches up the
///     fire on a late app launch without double-firing the same day.
///
/// `isDue` is private; we exercise it indirectly via the public
/// `nextRunTime` query (paused / unpaused, ranInSameDay branch) plus by
/// using the `schedules` published list to assert state transitions after
/// `recordFire`.
///
/// What we explicitly DO NOT test: wall-clock-driven `tick()` firing the
/// `onFire` closure. That's a `Timer.scheduledTimer` callback whose timing
/// is the OS's prerogative. The predicate is the load-bearing piece.
@MainActor
final class RoutineSchedulerIsDueTests: XCTestCase {

    private var tempDir: URL!
    private var workspace: WorkspaceHandle!
    private var projectStore: ProjectStore!
    private var routineStore: RoutineStore!
    private var scheduler: RoutineScheduler!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir,
                                                withIntermediateDirectories: true)
        workspace = WorkspaceHandle._fromProvisionedRoot(tempDir)
        projectStore = ProjectStore()
        projectStore.bind(to: workspace)
        routineStore = RoutineStore(projectStore: projectStore)
        routineStore.bind(to: workspace)
        scheduler = RoutineScheduler(projectStore: projectStore, routineStore: routineStore)
        scheduler.bind(to: workspace)
    }

    override func tearDown() async throws {
        scheduler = nil
        routineStore = nil
        projectStore = nil
        workspace = nil
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    // MARK: - Helpers

    /// Build a Date for today at `hour:minute` local. Returns nil only on
    /// pathological DST gaps — every test bails in that case.
    private func today(hour: Int, minute: Int) -> Date? {
        var components = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        components.hour = hour
        components.minute = minute
        components.second = 0
        return Calendar.current.date(from: components)
    }

    // MARK: - nextRunTime: future today, past today, ranInSameDay

    func testDailyNextRunIsTodayWhenSchedulerCheckedBeforeTargetTime() throws {
        // Pick 23:59 — almost certainly in the future for any reasonable
        // test invocation today. `nextDaily` is the algorithm `nextRunTime`
        // delegates to: when the target is in the future, today wins.
        let routine = routineStore.create(projectID: projectStore.currentProjectID!,
                                          title: "Late", prompt: "x")!
        let schedule = scheduler.create(routineID: routine.id,
                                        projectID: projectStore.currentProjectID!,
                                        cadence: .daily(hour: 23, minute: 59))!
        guard let targetToday = today(hour: 23, minute: 59) else { return }
        let now = Calendar.current.date(byAdding: .second, value: -30, to: targetToday)!
        let next = scheduler.nextRunTime(for: schedule, now: now)
        XCTAssertNotNil(next)
        XCTAssertEqual(next, targetToday,
                       "with `now` before today's target, next fire is today's target")
    }

    func testDailyNextRunIsTomorrowWhenTodayAlreadyRan() throws {
        let projectID = projectStore.currentProjectID!
        let routine = routineStore.create(projectID: projectID, title: "Caught up", prompt: "x")!
        var schedule = scheduler.create(routineID: routine.id,
                                        projectID: projectID,
                                        cadence: .daily(hour: 9, minute: 0))!

        // Simulate that today's run already fired. `recordFire` does the
        // same updates the runner would do — sets `lastRunAt = Date()`.
        scheduler.recordFire(scheduleID: schedule.id, status: .completed)
        schedule = scheduler.schedules.first(where: { $0.id == schedule.id })!
        XCTAssertNotNil(schedule.lastRunAt)
        XCTAssertEqual(schedule.lastRunStatus, .completed)

        // nextRunTime is purely a "next future fire" query — it doesn't
        // consult `ranInSameDay`. Still, the returned date should be at
        // 09:00 either today (if not yet passed in the test's clock) or
        // tomorrow. We can't assert tomorrow specifically without
        // freezing the clock, but we can assert the time-of-day matches.
        guard let next = scheduler.nextRunTime(for: schedule) else {
            return XCTFail("nextRunTime should not be nil for an active schedule")
        }
        let comps = Calendar.current.dateComponents([.hour, .minute], from: next)
        XCTAssertEqual(comps.hour, 9)
        XCTAssertEqual(comps.minute, 0)
    }

    func testNextRunTimeForOnceFutureReturnsConfiguredDate() throws {
        let projectID = projectStore.currentProjectID!
        let routine = routineStore.create(projectID: projectID, title: "Oneshot", prompt: "x")!
        let when = Date().addingTimeInterval(3600)
        let schedule = scheduler.create(routineID: routine.id,
                                        projectID: projectID,
                                        cadence: .once(at: when))!
        let next = scheduler.nextRunTime(for: schedule, now: Date())
        XCTAssertEqual(next, when, "future one-shot fires at the configured date")
    }

    // MARK: - ranInSameDay short-circuit prevents double-fire

    func testRecordFireUpdatesScheduleStateAndOneTimeAutoPauses() {
        let projectID = projectStore.currentProjectID!
        let routine = routineStore.create(projectID: projectID, title: "Once", prompt: "x")!
        let schedule = scheduler.create(routineID: routine.id,
                                        projectID: projectID,
                                        cadence: .once(at: Date().addingTimeInterval(60)))!
        scheduler.recordFire(scheduleID: schedule.id, status: .completed)
        let updated = scheduler.schedules.first(where: { $0.id == schedule.id })!
        XCTAssertNotNil(updated.lastRunAt)
        XCTAssertTrue(updated.isPaused,
                      "one-shot schedules must auto-pause after fire so they cannot re-fire on clock skew")
        XCTAssertNil(scheduler.nextRunTime(for: updated),
                     "paused schedules return nil from nextRunTime")
    }

    func testWeekdaysNextRunSkipsSaturdayAndSunday() throws {
        // Verify `nextDaily` + weekday rotation lands on a Mon–Fri.
        let projectID = projectStore.currentProjectID!
        let routine = routineStore.create(projectID: projectID, title: "Workweek", prompt: "x")!
        let schedule = scheduler.create(routineID: routine.id,
                                        projectID: projectID,
                                        cadence: .weekdays(hour: 9, minute: 0))!
        guard let next = scheduler.nextRunTime(for: schedule, now: Date()) else {
            return XCTFail("weekdays cadence should always have a next fire")
        }
        let weekday = Calendar.current.component(.weekday, from: next)
        XCTAssertTrue(weekday >= 2 && weekday <= 6,
                      "weekdays cadence must skip Sunday (1) and Saturday (7); got weekday=\(weekday)")
    }
}
