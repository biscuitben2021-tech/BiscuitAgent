import XCTest
@testable import Biscuits

/// Tests for `SelfLearningTrigger.evaluate` — the post-task signal evaluator
/// that decides WHEN the agent should attempt to extract a skill from the
/// current task execution.
///
/// Each of the 6 trigger signals is verified independently:
///   1. `complexToolSequence`  — fires when total tool-call count >= threshold
///   2. `errorRecovery`        — fires when task succeeded AFTER one or more errors
///   3. `userCorrection`       — fires when a follow-up user message contains a correction marker
///   4. `novelWorkflow`        — fires when the sorted-tool-names hash is new
///   5. `repeatedPattern`      — fires when the same hash is seen 3+ times
///   6. `crossAppWorkflow`     — fires when tool calls span 3+ different app prefixes
///
/// Setup notes:
/// - `BiscuitsSettingsStore(baseDirectory:)` is pointed at a unique temp dir
///   per test so the trigger reads the default `selfLearningEnabled=true` /
///   `selfLearningTriggerThreshold=5` config without contaminating the real
///   user settings file.
/// - `BacktrackLessonsStore(directory:)` likewise gets a temp dir.
/// - `eventStore` is nil — the trigger does not require it for evaluate().
@MainActor
final class SelfLearningTriggerTests: XCTestCase {
    private var tempDir: URL!
    private var settings: BiscuitsSettingsStore!
    private var lessonsStore: BacktrackLessonsStore!
    private var trigger: SelfLearningTrigger!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        settings = BiscuitsSettingsStore(baseDirectory: tempDir)
        // Force-enable in case the loaded settings file disagrees.
        settings.settings.selfLearningEnabled = true
        settings.settings.selfLearningTriggerThreshold = 5

        lessonsStore = BacktrackLessonsStore(directory: tempDir.appendingPathComponent("Memory", isDirectory: true))

        trigger = SelfLearningTrigger(eventStore: nil, lessonsStore: lessonsStore, settings: settings)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        settings = nil
        lessonsStore = nil
        trigger = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func userMessage(_ text: String) -> AssistantMessage {
        AssistantMessage(role: .user, text: text)
    }

    private func toolCall(_ name: String, isError: Bool = false) -> ToolCallRecord {
        ToolCallRecord(toolName: name, isError: isError)
    }

    // MARK: - Disabled / Empty Cases

    func testReturnsNilWhenSelfLearningDisabled() {
        settings.settings.selfLearningEnabled = false
        let decision = trigger.evaluate(
            conversation: [userMessage("hi")],
            toolCalls: [toolCall("files_read"), toolCall("files_write")],
            taskOutcome: .success
        )
        XCTAssertNil(decision, "Disabled SLL must not fire any signals")
    }

    func testReturnsNilWhenToolCallsEmpty() {
        let decision = trigger.evaluate(
            conversation: [userMessage("hi")],
            toolCalls: [],
            taskOutcome: .success
        )
        XCTAssertNil(decision, "Empty tool sequence cannot trigger learning")
    }

    // MARK: - Signal 1: complexToolSequence

    func testComplexToolSequenceFiresAtThreshold() {
        // Threshold = 5; build 5 distinct calls. Use distinct names so this
        // alone doesn't accidentally co-fire crossAppWorkflow (only 2 prefixes).
        let calls = [
            toolCall("files_read"), toolCall("files_write"),
            toolCall("files_list"), toolCall("files_search"),
            toolCall("files_info"),
        ]
        let decision = trigger.evaluate(
            conversation: [userMessage("do stuff")],
            toolCalls: calls,
            taskOutcome: .success
        )
        XCTAssertNotNil(decision)
        XCTAssertTrue(decision!.signals.contains(.complexToolSequence))
    }

    func testComplexToolSequenceDoesNotFireBelowThreshold() {
        let calls = [toolCall("files_read"), toolCall("files_write")]
        let decision = trigger.evaluate(
            conversation: [userMessage("do stuff")],
            toolCalls: calls,
            taskOutcome: .success
        )
        // novelWorkflow always fires on first sighting, so we look at the
        // specific signal we're testing.
        if let d = decision {
            XCTAssertFalse(d.signals.contains(.complexToolSequence),
                           "Below-threshold count must not raise complexToolSequence")
        }
    }

    // MARK: - Signal 2: errorRecovery

    func testErrorRecoveryFiresWhenSuccessFollowsError() {
        let calls = [toolCall("files_read", isError: true), toolCall("files_read")]
        let decision = trigger.evaluate(
            conversation: [userMessage("read it")],
            toolCalls: calls,
            taskOutcome: .success
        )
        XCTAssertNotNil(decision)
        XCTAssertTrue(decision!.signals.contains(.errorRecovery))
        XCTAssertEqual(decision!.errorRecoveryPath, ["files_read"])
    }

    func testErrorRecoveryDoesNotFireWhenAllSucceed() {
        let calls = [toolCall("files_read"), toolCall("files_write")]
        let decision = trigger.evaluate(
            conversation: [userMessage("do stuff")],
            toolCalls: calls,
            taskOutcome: .success
        )
        if let d = decision {
            XCTAssertFalse(d.signals.contains(.errorRecovery))
            XCTAssertNil(d.errorRecoveryPath)
        }
    }

    func testErrorRecoveryDoesNotFireOnOutrightFailure() {
        // Errors present but task did NOT recover — outcome is .failure.
        let calls = [toolCall("files_read", isError: true)]
        let decision = trigger.evaluate(
            conversation: [userMessage("read it")],
            toolCalls: calls,
            taskOutcome: .failure
        )
        if let d = decision {
            XCTAssertFalse(d.signals.contains(.errorRecovery),
                           "errorRecovery requires .success outcome AFTER an error, not failure")
        }
    }

    // MARK: - Signal 3: userCorrection

    func testUserCorrectionFiresOnFollowUpWithCorrectionMarker() {
        let conv: [AssistantMessage] = [
            userMessage("write a poem"),
            userMessage("no, actually make it a haiku"),
        ]
        let decision = trigger.evaluate(
            conversation: conv,
            toolCalls: [toolCall("notes_create")],
            taskOutcome: .success
        )
        XCTAssertNotNil(decision)
        XCTAssertTrue(decision!.signals.contains(.userCorrection))
    }

    func testUserCorrectionDoesNotFireOnSingleUserMessage() {
        // Correction markers must appear on a FOLLOW-UP message, not the first.
        // Single-message conversations cannot raise this signal.
        let decision = trigger.evaluate(
            conversation: [userMessage("no, do it again")],
            toolCalls: [toolCall("files_read")],
            taskOutcome: .success
        )
        if let d = decision {
            XCTAssertFalse(d.signals.contains(.userCorrection),
                           "userCorrection requires 2+ user messages")
        }
    }

    func testUserCorrectionDoesNotFireWithoutMarker() {
        let conv: [AssistantMessage] = [
            userMessage("write a poem"),
            userMessage("thanks, that's nice"),
        ]
        let decision = trigger.evaluate(
            conversation: conv,
            toolCalls: [toolCall("notes_create")],
            taskOutcome: .success
        )
        if let d = decision {
            XCTAssertFalse(d.signals.contains(.userCorrection))
        }
    }

    // MARK: - Signal 4: novelWorkflow

    func testNovelWorkflowFiresFirstTimeAndNotSecond() {
        let calls = [toolCall("files_read"), toolCall("files_write")]
        let conv = [userMessage("do it")]

        let firstDecision = trigger.evaluate(
            conversation: conv, toolCalls: calls, taskOutcome: .success
        )
        XCTAssertNotNil(firstDecision)
        XCTAssertTrue(firstDecision!.signals.contains(.novelWorkflow),
                      "First sighting of a hash must raise novelWorkflow")

        let secondDecision = trigger.evaluate(
            conversation: conv, toolCalls: calls, taskOutcome: .success
        )
        // Second sighting still likely fires repeatedPattern eventually, but
        // novelWorkflow must NOT fire on the second sighting.
        if let d = secondDecision {
            XCTAssertFalse(d.signals.contains(.novelWorkflow),
                           "Already-seen hash must not raise novelWorkflow again")
        }
    }

    // MARK: - Signal 5: repeatedPattern

    func testRepeatedPatternFiresOnThirdSighting() {
        let calls = [toolCall("files_read"), toolCall("files_write")]
        let conv = [userMessage("do it")]

        _ = trigger.evaluate(conversation: conv, toolCalls: calls, taskOutcome: .success)
        _ = trigger.evaluate(conversation: conv, toolCalls: calls, taskOutcome: .success)
        let third = trigger.evaluate(conversation: conv, toolCalls: calls, taskOutcome: .success)

        XCTAssertNotNil(third)
        XCTAssertTrue(third!.signals.contains(.repeatedPattern),
                      "Same workflow hash on third sighting must raise repeatedPattern")
    }

    // MARK: - Signal 6: crossAppWorkflow

    func testCrossAppWorkflowFiresOnThreePlusPrefixes() {
        let calls = [
            toolCall("files_read"),
            toolCall("browser_navigate"),
            toolCall("terminal_run"),
        ]
        let decision = trigger.evaluate(
            conversation: [userMessage("multi-app task")],
            toolCalls: calls,
            taskOutcome: .success
        )
        XCTAssertNotNil(decision)
        XCTAssertTrue(decision!.signals.contains(.crossAppWorkflow))
    }

    func testCrossAppWorkflowDoesNotFireOnTwoPrefixes() {
        let calls = [toolCall("files_read"), toolCall("browser_navigate")]
        let decision = trigger.evaluate(
            conversation: [userMessage("two-app task")],
            toolCalls: calls,
            taskOutcome: .success
        )
        if let d = decision {
            XCTAssertFalse(d.signals.contains(.crossAppWorkflow),
                           "crossAppWorkflow requires 3+ distinct app prefixes")
        }
    }

    // MARK: - Decision Shape

    func testDecisionCapturesUserPromptFromFirstUserMessage() {
        let conv: [AssistantMessage] = [
            userMessage("original ask"),
            userMessage("follow up no fix that"),
        ]
        let decision = trigger.evaluate(
            conversation: conv,
            toolCalls: [toolCall("files_read")],
            taskOutcome: .success
        )
        XCTAssertNotNil(decision)
        XCTAssertEqual(decision!.userPrompt, "original ask",
                       "userPrompt must be the FIRST user message, not the latest")
    }
}
