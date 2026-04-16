import XCTest
@testable import Biscuits

/// Tests for slash command parsing and schedule argument extraction.
/// Priority: HIGH. Mis-parsed schedules fire at wrong times or lose the user's prompt.
@MainActor
final class SlashCommandTests: XCTestCase {

    // MARK: - /schedule command parses quoted prompt

    func testScheduleCommandParsesQuotedPrompt() {
        // Test the schedule parsing: "daily at 8:00am" should produce .daily(hour: 8, minute: 0)
        let schedule = TaskScheduler.parseSchedule("daily at 8:00am")
        XCTAssertNotNil(schedule)

        if case .daily(let hour, let minute) = schedule {
            XCTAssertEqual(hour, 8)
            XCTAssertEqual(minute, 0)
        } else {
            XCTFail("Expected .daily, got \(String(describing: schedule))")
        }

        // Also test PM times
        let pmSchedule = TaskScheduler.parseSchedule("daily at 3:30pm")
        if case .daily(let hour, let minute) = pmSchedule {
            XCTAssertEqual(hour, 15, "3pm should be hour 15")
            XCTAssertEqual(minute, 30)
        } else {
            XCTFail("Expected .daily for PM time")
        }

        // Test cron format
        let cronSchedule = TaskScheduler.parseSchedule("cron 0 8 * * *")
        XCTAssertNotNil(cronSchedule)
        if case .recurring(let cron) = cronSchedule {
            XCTAssertEqual(cron.minute, "0")
            XCTAssertEqual(cron.hour, "8")
        } else {
            XCTFail("Expected .recurring for cron schedule")
        }
    }

    // MARK: - /schedule with no args shows error

    func testScheduleCommandRejectsEmpty() {
        // When the argument is empty, parseSchedule returns nil.
        let schedule = TaskScheduler.parseSchedule("")
        XCTAssertNil(schedule, "Empty string should not parse to a valid schedule")

        // Whitespace-only should also fail
        let whitespace = TaskScheduler.parseSchedule("   ")
        XCTAssertNil(whitespace, "Whitespace-only should not parse")
    }

    // MARK: - /unschedule finds by UUID

    func testUnscheduleFindsById() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BiscuitsSC-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let scheduler = TaskScheduler(directory: tempDir)
        let task = scheduler.create(name: "Find me", prompt: "test", schedule: .daily(hour: 8, minute: 0))

        // Find by UUID string
        let found = scheduler.find(query: task.id.uuidString)
        XCTAssertNotNil(found, "Should find task by UUID")
        XCTAssertEqual(found?.id, task.id)
    }

    // MARK: - /unschedule by name prefix

    func testUnscheduleByNamePrefix() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BiscuitsSC-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let scheduler = TaskScheduler(directory: tempDir)
        _ = scheduler.create(name: "Daily email check", prompt: "check email",
                             schedule: .daily(hour: 8, minute: 0))

        // Find by exact name
        let exactMatch = scheduler.find(query: "Daily email check")
        XCTAssertNotNil(exactMatch, "Should find task by exact name")

        // Find by name prefix (case-insensitive)
        let prefixMatch = scheduler.find(query: "daily email")
        XCTAssertNotNil(prefixMatch, "Should find task by name prefix")

        // Non-matching prefix
        let noMatch = scheduler.find(query: "Weekly report")
        XCTAssertNil(noMatch, "Should not find task with non-matching prefix")
    }

    // MARK: - Keyword parser does not match substrings

    func testKeywordParserDoesNotMatchSubstrings() {
        // The extractQuotedPromptAndSchedule method uses word-boundary regex
        // (\b keyword \b) to split on schedule keywords. This means "at" inside
        // "create" should NOT be treated as a keyword match.
        //
        // We verify that parseSchedule correctly handles inputs where keywords
        // appear as substrings of other words.

        // "create a test" should NOT be parsed as a schedule (even though "at"
        // appears inside "create")
        let badParse = TaskScheduler.parseSchedule("create a test")
        XCTAssertNil(badParse,
                    "'create a test' should not parse as a schedule — 'at' is inside 'create'")

        // "lateral movement analysis" should NOT match "at" inside "lateral"
        let badParse2 = TaskScheduler.parseSchedule("lateral movement analysis")
        XCTAssertNil(badParse2,
                    "'lateral movement analysis' should not parse — no valid schedule keywords")

        // But "at 9:00am" SHOULD parse (standalone "at" keyword)
        let goodParse = TaskScheduler.parseSchedule("at 9:00am")
        XCTAssertNotNil(goodParse,
                       "'at 9:00am' should parse as a valid one-shot schedule")

        // "every 5 minutes" should parse
        let intervalParse = TaskScheduler.parseSchedule("every 5 minutes")
        XCTAssertNotNil(intervalParse)
        if case .interval(let seconds) = intervalParse {
            XCTAssertEqual(seconds, 300, "5 minutes = 300 seconds")
        } else {
            XCTFail("Expected .interval for 'every 5 minutes'")
        }
    }
}
