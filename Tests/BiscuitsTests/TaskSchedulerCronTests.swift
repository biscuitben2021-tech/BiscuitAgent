import XCTest
@testable import Biscuits

/// Tests for `TaskScheduler`'s pure parsers and the `CronExpression` matcher.
///
/// All these functions are static / pure — no timer firing, no executor, no
/// notification authorization. We test the parsing and matching logic only.
/// `TaskScheduler` is `@MainActor`-isolated, so its static methods are too —
/// the test class adopts the main actor to call them synchronously.
@MainActor
final class TaskSchedulerCronTests: XCTestCase {

    // MARK: - CronExpression.parse

    func testCronParseValidFiveField() {
        let cron = CronExpression.parse("0 2 * * *")
        XCTAssertNotNil(cron)
        XCTAssertEqual(cron?.minute, "0")
        XCTAssertEqual(cron?.hour, "2")
        XCTAssertEqual(cron?.dayOfMonth, "*")
        XCTAssertEqual(cron?.month, "*")
        XCTAssertEqual(cron?.dayOfWeek, "*")
    }

    func testCronParseRejectsWrongFieldCount() {
        XCTAssertNil(CronExpression.parse(""), "empty input rejected")
        XCTAssertNil(CronExpression.parse("0 2 *"), "3-field cron rejected")
        XCTAssertNil(CronExpression.parse("0 2 * * * *"), "6-field cron rejected")
    }

    func testCronParseValidatesNumericRanges() {
        // Minute 0-59
        XCTAssertNil(CronExpression.parse("60 0 * * *"), "minute 60 out of range")
        XCTAssertNotNil(CronExpression.parse("59 0 * * *"))
        XCTAssertNotNil(CronExpression.parse("0 0 * * *"))
        // Hour 0-23
        XCTAssertNil(CronExpression.parse("0 24 * * *"), "hour 24 out of range")
        XCTAssertNotNil(CronExpression.parse("0 23 * * *"))
        // Day of month 1-31 — note: cron uses 1-based DOM
        XCTAssertNil(CronExpression.parse("0 0 0 * *"), "DOM 0 out of range")
        XCTAssertNil(CronExpression.parse("0 0 32 * *"), "DOM 32 out of range")
        XCTAssertNotNil(CronExpression.parse("0 0 1 * *"))
        XCTAssertNotNil(CronExpression.parse("0 0 31 * *"))
        // Month 1-12
        XCTAssertNil(CronExpression.parse("0 0 1 0 *"), "month 0 out of range")
        XCTAssertNil(CronExpression.parse("0 0 1 13 *"), "month 13 out of range")
        // Day of week 0-6
        XCTAssertNil(CronExpression.parse("0 0 * * 7"), "DOW 7 out of range")
        XCTAssertNotNil(CronExpression.parse("0 0 * * 0"))
        XCTAssertNotNil(CronExpression.parse("0 0 * * 6"))
    }

    func testCronParseAcceptsStepAndRangeAndList() {
        // These shouldn't be rejected — the validator only checks that each
        // character is legal (digit, comma, hyphen, slash, star).
        XCTAssertNotNil(CronExpression.parse("*/5 * * * *"), "step interval")
        XCTAssertNotNil(CronExpression.parse("0 9-17 * * 1-5"), "range syntax")
        XCTAssertNotNil(CronExpression.parse("0 0,12 * * *"), "list syntax")
    }

    func testCronParseRejectsInvalidCharacters() {
        XCTAssertNil(CronExpression.parse("0 0 * * a"))
        XCTAssertNil(CronExpression.parse("0 0 * * @"))
    }

    // MARK: - CronExpression.matches — exact field

    private func makeDate(year: Int, month: Int, day: Int, hour: Int, minute: Int) -> Date {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = 0
        return Calendar.current.date(from: components)!
    }

    func testCronMatchesExactTime() {
        // 2026-05-18 is a Monday (weekday=2 in Calendar; cron DOW=1).
        let cron = CronExpression.parse("30 14 * * *")!
        let match = makeDate(year: 2026, month: 5, day: 18, hour: 14, minute: 30)
        let miss = makeDate(year: 2026, month: 5, day: 18, hour: 14, minute: 31)
        XCTAssertTrue(cron.matches(date: match))
        XCTAssertFalse(cron.matches(date: miss))
    }

    func testCronMatchesWildcard() {
        let cron = CronExpression.parse("* * * * *")!
        let date = makeDate(year: 2026, month: 5, day: 18, hour: 0, minute: 0)
        XCTAssertTrue(cron.matches(date: date), "all-wildcards always matches")
    }

    func testCronMatchesRange() {
        let cron = CronExpression.parse("0 9-17 * * *")!
        for h in 9...17 {
            let date = makeDate(year: 2026, month: 5, day: 18, hour: h, minute: 0)
            XCTAssertTrue(cron.matches(date: date), "hour \(h) should match 9-17")
        }
        let outside = makeDate(year: 2026, month: 5, day: 18, hour: 18, minute: 0)
        XCTAssertFalse(cron.matches(date: outside))
    }

    func testCronMatchesList() {
        let cron = CronExpression.parse("0 9,12,17 * * *")!
        for h in [9, 12, 17] {
            let date = makeDate(year: 2026, month: 5, day: 18, hour: h, minute: 0)
            XCTAssertTrue(cron.matches(date: date), "hour \(h) should match list")
        }
        let miss = makeDate(year: 2026, month: 5, day: 18, hour: 10, minute: 0)
        XCTAssertFalse(cron.matches(date: miss))
    }

    func testCronMatchesStepInterval() {
        // `*/5` on minute = every 5 minutes from rangeMin=0: 0, 5, 10, ...
        let cron = CronExpression.parse("*/5 * * * *")!
        let hit0 = makeDate(year: 2026, month: 5, day: 18, hour: 0, minute: 0)
        let hit5 = makeDate(year: 2026, month: 5, day: 18, hour: 0, minute: 5)
        let hit10 = makeDate(year: 2026, month: 5, day: 18, hour: 0, minute: 10)
        let miss3 = makeDate(year: 2026, month: 5, day: 18, hour: 0, minute: 3)
        XCTAssertTrue(cron.matches(date: hit0))
        XCTAssertTrue(cron.matches(date: hit5))
        XCTAssertTrue(cron.matches(date: hit10))
        XCTAssertFalse(cron.matches(date: miss3))
    }

    func testCronMatchesReversedRangeDoesNotCrash() {
        // The fieldMatches function explicitly handles reversed ranges via
        // min/max — exercise that path so a future refactor can't silently
        // remove the guard.
        let cron = CronExpression.parse("0 17-9 * * *")!
        // Should match hours 9..17 inclusive after the min/max swap.
        let inside = makeDate(year: 2026, month: 5, day: 18, hour: 12, minute: 0)
        XCTAssertTrue(cron.matches(date: inside))
    }

    // MARK: - parseSchedule helpers

    func testParseScheduleCron() {
        let schedule = TaskScheduler.parseSchedule("cron 0 2 * * *")
        guard case .recurring(let cron) = schedule else {
            return XCTFail("expected .recurring, got \(String(describing: schedule))")
        }
        XCTAssertEqual(cron.minute, "0")
        XCTAssertEqual(cron.hour, "2")
    }

    func testParseScheduleCronWithQuotedExpression() {
        let schedule = TaskScheduler.parseSchedule("cron \"0 2 * * *\"")
        if case .recurring = schedule { /* ok */ } else {
            XCTFail("quoted cron must parse to .recurring, got \(String(describing: schedule))")
        }
    }

    func testParseScheduleCronInvalidReturnsNil() {
        XCTAssertNil(TaskScheduler.parseSchedule("cron not a cron"))
    }

    func testParseScheduleDaily() {
        let schedule = TaskScheduler.parseSchedule("daily at 8:00am")
        guard case .daily(let hour, let minute) = schedule else {
            return XCTFail("expected .daily, got \(String(describing: schedule))")
        }
        XCTAssertEqual(hour, 8)
        XCTAssertEqual(minute, 0)
    }

    func testParseScheduleDailyPM() {
        let schedule = TaskScheduler.parseSchedule("daily at 2:30pm")
        guard case .daily(let hour, let minute) = schedule else {
            return XCTFail("expected .daily, got \(String(describing: schedule))")
        }
        XCTAssertEqual(hour, 14)
        XCTAssertEqual(minute, 30)
    }

    func testParseScheduleDailyTwentyFourHour() {
        let schedule = TaskScheduler.parseSchedule("daily at 14:30")
        guard case .daily(let hour, let minute) = schedule else {
            return XCTFail("expected .daily, got \(String(describing: schedule))")
        }
        XCTAssertEqual(hour, 14)
        XCTAssertEqual(minute, 30)
    }

    func testParseScheduleWeekly() {
        let schedule = TaskScheduler.parseSchedule("every Monday at 9:00am")
        guard case .weekly(let dow, let hour, let minute) = schedule else {
            return XCTFail("expected .weekly, got \(String(describing: schedule))")
        }
        XCTAssertEqual(dow, 2, "Calendar.weekday Monday = 2")
        XCTAssertEqual(hour, 9)
        XCTAssertEqual(minute, 0)
    }

    func testParseScheduleWeeklyAlternateForm() {
        let schedule = TaskScheduler.parseSchedule("weekly on Friday at 17:30")
        guard case .weekly(let dow, let hour, let minute) = schedule else {
            return XCTFail("expected .weekly, got \(String(describing: schedule))")
        }
        XCTAssertEqual(dow, 6, "Calendar.weekday Friday = 6")
        XCTAssertEqual(hour, 17)
        XCTAssertEqual(minute, 30)
    }

    func testParseScheduleIntervalMinutes() {
        let schedule = TaskScheduler.parseSchedule("every 30 minutes")
        guard case .interval(let seconds) = schedule else {
            return XCTFail("expected .interval, got \(String(describing: schedule))")
        }
        XCTAssertEqual(seconds, 1800, accuracy: 0.001)
    }

    func testParseScheduleIntervalHours() {
        let schedule = TaskScheduler.parseSchedule("every 2 hours")
        guard case .interval(let seconds) = schedule else {
            return XCTFail("expected .interval, got \(String(describing: schedule))")
        }
        XCTAssertEqual(seconds, 7200, accuracy: 0.001)
    }

    func testParseScheduleIntervalRejectsSubMinute() {
        // The parser enforces a 1-minute floor on intervals — anything
        // less should return nil.
        XCTAssertNil(TaskScheduler.parseSchedule("every 30 seconds"))
    }

    func testParseScheduleIntervalRejectsNegativeOrZero() {
        XCTAssertNil(TaskScheduler.parseSchedule("every 0 minutes"))
        XCTAssertNil(TaskScheduler.parseSchedule("every -5 minutes"))
    }

    func testParseScheduleUnknownFormatReturnsNil() {
        XCTAssertNil(TaskScheduler.parseSchedule("at noon next Tuesday by candlelight"))
        XCTAssertNil(TaskScheduler.parseSchedule("yesterday"))
    }

    // MARK: - displayDescription

    func testIntervalDisplayDescriptionFormatsBySize() {
        XCTAssertEqual(TaskSchedule.interval(seconds: 30).displayDescription, "Every 30s")
        XCTAssertEqual(TaskSchedule.interval(seconds: 60 * 5).displayDescription, "Every 5m")
        XCTAssertEqual(TaskSchedule.interval(seconds: 3600 * 2).displayDescription, "Every 2h")
    }

    func testDailyDisplayDescriptionFormatsHourAndMinute() {
        XCTAssertEqual(TaskSchedule.daily(hour: 8, minute: 0).displayDescription, "Daily at 8:00")
        XCTAssertEqual(TaskSchedule.daily(hour: 14, minute: 30).displayDescription, "Daily at 14:30")
    }

    func testWeeklyDisplayDescriptionUsesDayName() {
        // Calendar.weekday: 1=Sunday ... 7=Saturday
        XCTAssertEqual(TaskSchedule.weekly(dayOfWeek: 1, hour: 9, minute: 0).displayDescription,
                       "Sunday at 9:00")
        XCTAssertEqual(TaskSchedule.weekly(dayOfWeek: 2, hour: 14, minute: 30).displayDescription,
                       "Monday at 14:30")
    }

    func testWeeklyDisplayDescriptionGracefullyHandlesOutOfRangeDOW() {
        // The `else` branch in the formatter renders "Day N".
        XCTAssertEqual(TaskSchedule.weekly(dayOfWeek: 0, hour: 9, minute: 0).displayDescription,
                       "Day 0 at 9:00")
        XCTAssertEqual(TaskSchedule.weekly(dayOfWeek: 9, hour: 9, minute: 0).displayDescription,
                       "Day 9 at 9:00")
    }

    // MARK: - ScheduledTaskResult.durationFormatted

    func testDurationFormattedSeconds() {
        let start = Date(timeIntervalSince1970: 0)
        let end = Date(timeIntervalSince1970: 45)
        let result = ScheduledTaskResult(
            success: true,
            summary: "",
            startedAt: start,
            completedAt: end,
            costUSD: nil
        )
        XCTAssertEqual(result.durationFormatted, "45s")
    }

    func testDurationFormattedMinutes() {
        let start = Date(timeIntervalSince1970: 0)
        let end = Date(timeIntervalSince1970: 125)  // 2m5s
        let result = ScheduledTaskResult(
            success: true,
            summary: "",
            startedAt: start,
            completedAt: end,
            costUSD: nil
        )
        // Format is "%.0fm %.0fs" — values are 2 and 5
        XCTAssertEqual(result.durationFormatted, "2m 5s")
    }

    func testDurationFormattedHours() {
        let start = Date(timeIntervalSince1970: 0)
        let end = Date(timeIntervalSince1970: 7200 + 600)  // 2h10m
        let result = ScheduledTaskResult(
            success: true,
            summary: "",
            startedAt: start,
            completedAt: end,
            costUSD: nil
        )
        XCTAssertEqual(result.durationFormatted, "2h 10m")
    }

    // MARK: - ScheduledTask round-trip

    func testScheduledTaskInitDefaults() {
        let task = ScheduledTask(
            name: "Test",
            prompt: "do x",
            schedule: .daily(hour: 9, minute: 0)
        )
        XCTAssertEqual(task.name, "Test")
        XCTAssertTrue(task.isEnabled, "tasks default to enabled")
        XCTAssertNil(task.lastRunAt)
        XCTAssertNil(task.lastRunResult)
        XCTAssertNil(task.maxCostPerRun)
        XCTAssertTrue(task.notifyOnComplete, "tasks default to notify on complete")
    }

    func testScheduledTaskCodableRoundTrip() throws {
        let original = ScheduledTask(
            name: "Daily Report",
            prompt: "Summarize today",
            schedule: .daily(hour: 17, minute: 0),
            maxCostPerRun: 1.5,
            notifyOnComplete: false
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let data = try encoder.encode(original)
        let decoded = try decoder.decode(ScheduledTask.self, from: data)
        XCTAssertEqual(decoded.name, original.name)
        XCTAssertEqual(decoded.prompt, original.prompt)
        XCTAssertEqual(decoded.schedule, original.schedule)
        XCTAssertEqual(decoded.maxCostPerRun, 1.5)
        XCTAssertFalse(decoded.notifyOnComplete)
    }

    func testTaskSchedulerErrorDescriptions() {
        XCTAssertNotNil(TaskSchedulerError.taskNotFound("X").errorDescription)
        XCTAssertNotNil(TaskSchedulerError.invalidSchedule("bad").errorDescription)
        XCTAssertNotNil(TaskSchedulerError.runnerUnavailable.errorDescription)
        XCTAssertNotNil(TaskSchedulerError.alreadyRunning("Y").errorDescription)
        XCTAssertTrue(TaskSchedulerError.taskNotFound("Foo").errorDescription!.contains("Foo"))
    }
}
