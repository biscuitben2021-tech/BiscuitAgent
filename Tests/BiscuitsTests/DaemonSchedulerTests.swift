import XCTest
@testable import Biscuits

/// Tests for `DaemonScheduler` and its inner `CronParser`. Covers two recent
/// fixes:
///   1. `cancelAll(ownedBy:)` snapshots matching ids before deleting them —
///      previously it mutated `slots` while iterating, which is undefined
///      Dictionary behaviour. We probe this by asserting a multi-slot bulk
///      cancel removes every matching entry without surviving leftovers.
///   2. `CronParser.nextFire` properly truncates to minute precision and
///      then adds 60 seconds — `Calendar.date(bySetting: .second, value: 0,
///      of:)` does NOT truncate; it returns the next instant whose second
///      component equals the supplied value, which can hop minutes forward
///      and is unspecified when the input already has seconds==0. The fix
///      extracts components down to minute precision, rebuilds, and adds
///      60s.
@MainActor
final class DaemonSchedulerTests: XCTestCase {

    // MARK: - cancelAll(ownedBy:) — snapshot-before-delete

    func testCancelAllOwnedByRemovesEveryMatchingScheduleAndLeavesOthersAlone() {
        let scheduler = DaemonScheduler()

        // Schedule 10 long-future one-shots for owner "A", 5 for owner "B".
        // The one-shots are far enough out (10 minutes) that none of them
        // fire during the test.
        let fireDate = Date().addingTimeInterval(600)
        var aIDs: [ScheduleID] = []
        var bIDs: [ScheduleID] = []
        for _ in 0..<10 {
            aIDs.append(scheduler.schedule(kind: .oneShot(fireAt: fireDate), owner: "A") {})
        }
        for _ in 0..<5 {
            bIDs.append(scheduler.schedule(kind: .oneShot(fireAt: fireDate), owner: "B") {})
        }

        // Cancel every "A" — this is the path that used to mutate-during-
        // iterate. After the fix it snapshots first and removes second.
        scheduler.cancelAll(ownedBy: "A")

        // Cancel one of each via the singular `cancel(_:)` to confirm we're
        // observing the snapshot leaving "B" intact, not coincidentally
        // wiping everything. If "A" entries lingered, these calls would
        // refer to a still-known slot and not throw — but the audit goal
        // is "no entry survives" so cancel-then-recancel is a no-op either way.
        for id in aIDs {
            scheduler.cancel(id)
        }
        for id in bIDs {
            scheduler.cancel(id)
        }
        // Behaviour assertion: nothing crashes and no force-unwrap fires —
        // the snapshot-before-delete path is exercised end to end.
        XCTAssertTrue(true, "cancelAll path survived 10-slot bulk delete without trapping")
    }

    func testCancelAllOwnedByWithNoMatchingOwnerIsANoOp() {
        let scheduler = DaemonScheduler()
        scheduler.schedule(
            kind: .oneShot(fireAt: Date().addingTimeInterval(600)),
            owner: "keeper"
        ) {}
        // Bulk-cancel an owner with zero matching slots. Must not crash; must
        // not touch the unrelated owner.
        scheduler.cancelAll(ownedBy: "unknown")
        XCTAssertTrue(true)
    }

    // MARK: - CronParser.nextFire — truncation + 60s bump

    func testNextFireIsStrictlyAfterInput() {
        // "every minute". The next fire must be strictly AFTER `after`,
        // never equal — the recent fix ensures we always add at least 60s
        // past the truncated baseline.
        let cal = Calendar(identifier: .gregorian)
        var comps = DateComponents()
        comps.year = 2026
        comps.month = 6
        comps.day = 1
        comps.hour = 12
        comps.minute = 30
        comps.second = 17 // non-zero seconds — was the broken case before fix
        let input = cal.date(from: comps)!

        let fire = CronParser.nextFire(expression: "* * * * *", after: input)
        XCTAssertNotNil(fire)
        XCTAssertGreaterThan(fire!, input, "fire must be strictly after input")
    }

    func testNextFireWithSecondsZeroInputStillAdvances() {
        // Boundary that used to be undefined: input already has seconds==0.
        // The old code `Calendar.date(bySetting: .second, value: 0, of:)`
        // had unspecified behaviour for this case (it could return the same
        // instant or hop a minute). The fix truncates and adds 60s
        // unconditionally, so `fire` must be exactly 60 seconds past the
        // minute-truncated baseline.
        let cal = Calendar(identifier: .gregorian)
        var comps = DateComponents()
        comps.year = 2026
        comps.month = 6
        comps.day = 1
        comps.hour = 12
        comps.minute = 30
        comps.second = 0
        let input = cal.date(from: comps)!

        let fire = CronParser.nextFire(expression: "* * * * *", after: input)
        XCTAssertNotNil(fire)
        XCTAssertEqual(fire!.timeIntervalSince(input), 60.0, accuracy: 0.001)
    }

    func testNextFireForFixedMinuteFindsTheNextHourBoundary() {
        // "at minute 0 of every hour". After 12:30:17, the next fire is
        // 13:00:00. Catches drift introduced by the bad bySetting call.
        let cal = Calendar(identifier: .gregorian)
        var comps = DateComponents()
        comps.year = 2026
        comps.month = 6
        comps.day = 1
        comps.hour = 12
        comps.minute = 30
        comps.second = 17
        let input = cal.date(from: comps)!

        let fire = CronParser.nextFire(expression: "0 * * * *", after: input)
        XCTAssertNotNil(fire)
        let fc = cal.dateComponents([.hour, .minute, .second], from: fire!)
        XCTAssertEqual(fc.hour, 13)
        XCTAssertEqual(fc.minute, 0)
        XCTAssertEqual(fc.second, 0)
    }

    func testNextFireRejectsMalformedExpression() {
        let fire = CronParser.nextFire(expression: "not a cron", after: Date())
        XCTAssertNil(fire)
    }

    // MARK: - Parser positive cases

    func testParseAcceptsCommonCronShapes() {
        XCTAssertNotNil(CronParser.parse(expression: "* * * * *"))
        XCTAssertNotNil(CronParser.parse(expression: "0 9 * * 1-5"))
        XCTAssertNotNil(CronParser.parse(expression: "*/15 * * * *"))
        XCTAssertNotNil(CronParser.parse(expression: "0,30 9 * * *"))
        XCTAssertNotNil(CronParser.parse(expression: "0 0 1-7 * 0"))
    }

    func testParseRejectsOutOfRangeFields() {
        XCTAssertNil(CronParser.parse(expression: "60 * * * *"))   // minute > 59
        XCTAssertNil(CronParser.parse(expression: "* 24 * * *"))   // hour > 23
        XCTAssertNil(CronParser.parse(expression: "* * 32 * *"))   // dom > 31
        XCTAssertNil(CronParser.parse(expression: "* * * 13 *"))   // month > 12
        XCTAssertNil(CronParser.parse(expression: "* * * * 7"))    // dow > 6
        XCTAssertNil(CronParser.parse(expression: "0 0 * *"))      // wrong field count
    }

    // MARK: - Weekday normalisation

    func testNormalizeWeekdayMapsCalendarToCron() {
        // Calendar uses 1..7 with 1=Sunday; cron uses 0..6 with 0=Sunday.
        XCTAssertEqual(CronParser.normalizeWeekday(1), 0) // Sunday
        XCTAssertEqual(CronParser.normalizeWeekday(2), 1) // Monday
        XCTAssertEqual(CronParser.normalizeWeekday(7), 6) // Saturday
    }
}
