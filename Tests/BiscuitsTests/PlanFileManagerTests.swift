import XCTest
@testable import Biscuits

/// Tests for `PlanFileManager` markdown round-tripping. The `parseSubtaskLine`
/// implementation previously force-unwrapped a substring index computation
/// when the `(completed:)` annotation appeared mid-line; under certain edit
/// sequences (LLM rewrites the line with non-canonical spacing) that index
/// resolution could yield nil and crash. The fix uses `endRange.upperBound`
/// directly. These tests exercise both the happy path and the awkward-spacing
/// variants that previously hit the force-unwrap.
///
/// `parseSubtaskLine` is private; we drive it indirectly via `parseMarkdown`,
/// which is the only public entry point and also the only call site that
/// matters for `loadFromDisk`.
@MainActor
final class PlanFileManagerTests: XCTestCase {

    // MARK: - In-memory lifecycle

    func testStartCreatesPlanAndAssignsSequentialIDs() async {
        let mgr = PlanFileManager(bridge: nil)
        await mgr.start(goal: "ship the release",
                        subtaskLabels: ["draft notes", "tag the build", "post to slack"])
        let plan = mgr.plan
        XCTAssertNotNil(plan)
        XCTAssertEqual(plan?.goal, "ship the release")
        XCTAssertEqual(plan?.subtasks.map(\.id), [1, 2, 3])
        XCTAssertEqual(plan?.subtasks.map(\.status), [.pending, .pending, .pending])
        XCTAssertTrue(mgr.hasActivePlan)
    }

    func testUpdateSubtaskMutatesOnlyMatchingID() async {
        let mgr = PlanFileManager(bridge: nil)
        await mgr.start(goal: "g", subtaskLabels: ["a", "b"])
        let didUpdate = await mgr.updateSubtask(id: 2, status: .completed, note: "fast")
        XCTAssertTrue(didUpdate)
        XCTAssertEqual(mgr.plan?.subtasks[0].status, .pending)
        XCTAssertEqual(mgr.plan?.subtasks[1].status, .completed)
        XCTAssertEqual(mgr.plan?.subtasks[1].note, "fast")
        XCTAssertNotNil(mgr.plan?.subtasks[1].completedAt)
    }

    func testUpdateSubtaskReturnsFalseForUnknownID() async {
        let mgr = PlanFileManager(bridge: nil)
        await mgr.start(goal: "g", subtaskLabels: ["a"])
        let didUpdate = await mgr.updateSubtask(id: 99, status: .completed)
        XCTAssertFalse(didUpdate)
    }

    func testClearDropsPlan() async {
        let mgr = PlanFileManager(bridge: nil)
        await mgr.start(goal: "g", subtaskLabels: ["a"])
        await mgr.clear()
        XCTAssertNil(mgr.plan)
        XCTAssertFalse(mgr.hasActivePlan)
    }

    func testAddConstraintAndOpenQuestionAppend() async {
        let mgr = PlanFileManager(bridge: nil)
        await mgr.start(goal: "g", subtaskLabels: ["a"])
        await mgr.addConstraint("do not delete prod")
        await mgr.addOpenQuestion("which region first?")
        await mgr.logDecision(decision: "ship Tuesday", rationale: "Cal week is light")
        XCTAssertEqual(mgr.plan?.constraints, ["do not delete prod"])
        XCTAssertEqual(mgr.plan?.openQuestions, ["which region first?"])
        XCTAssertEqual(mgr.plan?.decisions.count, 1)
    }

    // MARK: - Markdown round-trip

    func testMarkdownRoundTripPreservesGoalAndSubtaskStatuses() async {
        let mgr = PlanFileManager(bridge: nil)
        await mgr.start(goal: "stabilise the build",
                        subtaskLabels: ["fix flaky test", "rebuild ci", "deploy"])
        _ = await mgr.updateSubtask(id: 1, status: .completed)
        _ = await mgr.updateSubtask(id: 2, status: .failed, note: "needs investigation")
        _ = await mgr.updateSubtask(id: 3, status: .skipped)
        await mgr.addConstraint("no force push to main")

        let markdown = mgr.currentMarkdown()!
        let parsed = PlanFileManager.parseMarkdown(markdown)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.goal, "stabilise the build")
        XCTAssertEqual(parsed?.subtasks.count, 3)
        XCTAssertEqual(parsed?.subtasks[0].status, .completed)
        XCTAssertEqual(parsed?.subtasks[1].status, .failed)
        XCTAssertEqual(parsed?.subtasks[1].note, "needs investigation")
        XCTAssertEqual(parsed?.subtasks[2].status, .skipped)
        XCTAssertEqual(parsed?.constraints, ["no force push to main"])
    }

    func testParseSubtaskLineHandlesAllCheckboxGlyphs() {
        // Every status glyph in the spec round-trips through parseMarkdown.
        let markdown = """
        # Goal
        all glyphs
        # Subtasks
        - [ ] (1) pending one
        - [-] (2) in-progress one
        - [x] (3) completed one
        - [!] (4) failed one
        - [~] (5) skipped one
        # Constraints
        (none)
        # Open questions
        (none)
        # Decisions log
        (none)
        """
        let parsed = PlanFileManager.parseMarkdown(markdown)
        XCTAssertEqual(parsed?.subtasks.count, 5)
        XCTAssertEqual(parsed?.subtasks.map(\.status),
                       [.pending, .inProgress, .completed, .failed, .skipped])
        XCTAssertEqual(parsed?.subtasks.map(\.id), [1, 2, 3, 4, 5])
    }

    func testParseSubtaskLineHandlesCompletedTimestampAndNote() {
        // This is the awkward-spacing form that previously hit the dropped
        // force-unwrap: `[x] (id) label  (completed: <ts>)  — note`. The fix
        // uses `endRange.upperBound` directly to slice out the `(completed:)`
        // segment.
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime]
        let ts = isoFormatter.string(from: Date(timeIntervalSince1970: 1_700_000_000))

        let markdown = """
        # Goal
        ts and note
        # Subtasks
        - [x] (1) something  (completed: \(ts))  — annotated reason
        - [x] (2) another one (completed: \(ts)) — terse
        - [ ] (3) plain — no timestamp note here
        """
        let parsed = PlanFileManager.parseMarkdown(markdown)
        XCTAssertEqual(parsed?.subtasks.count, 3)
        XCTAssertEqual(parsed?.subtasks[0].label, "something")
        XCTAssertEqual(parsed?.subtasks[0].note, "annotated reason")
        XCTAssertNotNil(parsed?.subtasks[0].completedAt)
        XCTAssertEqual(parsed?.subtasks[1].label, "another one")
        XCTAssertEqual(parsed?.subtasks[1].note, "terse")
        XCTAssertNotNil(parsed?.subtasks[1].completedAt)
        // Plain-line note is also parsed via the em-dash split, no timestamp.
        XCTAssertEqual(parsed?.subtasks[2].label, "plain")
        XCTAssertEqual(parsed?.subtasks[2].note, "no timestamp note here")
        XCTAssertNil(parsed?.subtasks[2].completedAt)
    }

    func testParseMarkdownReturnsNilForEmptyInput() {
        XCTAssertNil(PlanFileManager.parseMarkdown(""))
        XCTAssertNil(PlanFileManager.parseMarkdown("   \n\n  "))
    }

    func testParseMarkdownReturnsNilWhenNoGoalAndNoSubtasks() {
        // Headers but no body content under any.
        let markdown = """
        # Goal
        (no goal set)
        # Subtasks
        (no subtasks)
        # Constraints
        (none)
        """
        XCTAssertNil(PlanFileManager.parseMarkdown(markdown))
    }

    func testParseMarkdownSkipsMalformedSubtaskLines() {
        // The middle line lacks the `(id)` segment — parser must skip it
        // without crashing or aborting the rest of the document.
        let markdown = """
        # Goal
        partial garbage
        # Subtasks
        - [x] (1) good one
        - [ ] garbled with no id
        - [ ] (3) another good one
        """
        let parsed = PlanFileManager.parseMarkdown(markdown)
        XCTAssertEqual(parsed?.subtasks.map(\.id), [1, 3])
    }

    func testParseMarkdownPreservesDecisionsLog() {
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime]
        let ts = isoFormatter.string(from: Date(timeIntervalSince1970: 1_700_000_000))

        let markdown = """
        # Goal
        decisions test
        # Subtasks
        - [ ] (1) noop
        # Decisions log
        - [\(ts)] ship now — risk is acceptable
        - [\(ts)] revert if errors spike — quarter close is tight
        """
        let parsed = PlanFileManager.parseMarkdown(markdown)
        XCTAssertEqual(parsed?.decisions.count, 2)
        XCTAssertEqual(parsed?.decisions[0].decision, "ship now")
        XCTAssertEqual(parsed?.decisions[0].rationale, "risk is acceptable")
        XCTAssertEqual(parsed?.decisions[1].decision, "revert if errors spike")
    }
}
