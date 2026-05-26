import XCTest
@testable import Biscuits

/// Tests for `TriggerEngine` — the background polling engine that evaluates
/// trigger conditions and dispatches actions.
///
/// Most evaluation logic is `private`, so these tests exercise:
///  - CRUD lifecycle (insert / load / update / delete / setEnabled)
///  - Metric ingestion + readback
///  - `TriggerRecord` JSON round-trip behaviour for conditions/actions that
///    exercise the recent bug fixes (cron weekday off-by-one, backwards
///    range, credentials-gated tool refusal in `realAction`).
///
/// The cron weekday off-by-one fix (Calendar 1=Sun..7=Sat → cron 0=Sun..6=Sat)
/// and the backwards-range normalisation (`5-1` → min/max swap) live inside
/// `evaluateScheduleCondition` which is `private`. We can't reach it without
/// touching source. Instead we cover the surrounding contract: condition
/// JSON faithfully preserves the patterns we expect those rules to receive
/// (`* * * * 7`, `* * * * 5-1`), so a future refactor that breaks
/// serialisation will fail here and a future refactor of the cron evaluator
/// itself will be covered by an integration test that triggers the engine
/// at known wall-clock times.
@MainActor
final class TriggerEngineTests: XCTestCase {

    private var tempDir: URL!
    private var database: AgentDatabase!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir,
                                                withIntermediateDirectories: true)
        database = try AgentDatabase(path: tempDir.appendingPathComponent("trigger.db").path)
    }

    override func tearDown() async throws {
        database = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    // MARK: - CRUD lifecycle

    func testCreateAndLoadEnabledTriggers() async throws {
        let engine = TriggerEngine(database: database)

        let condition = TriggerCondition.schedule(cron: "0 9 * * 1")
        let action = TriggerAction(type: .notify, channel: "push",
                                   messageTemplate: "Hi", workflowID: nil,
                                   toolName: nil, parameters: nil)
        let record = TriggerRecord(name: "Mon-9am",
                                   source: .schedule,
                                   condition: condition,
                                   action: action)

        try await engine.createTrigger(record)

        let all = try await engine.loadAll()
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all.first?.name, "Mon-9am")

        let enabled = try await engine.loadEnabled()
        XCTAssertEqual(enabled.count, 1)
    }

    func testSetEnabledTogglesLoadEnabled() async throws {
        let engine = TriggerEngine(database: database)

        let condition = TriggerCondition.threshold(metric: "cpu", op: .greaterThan, value: "80")
        let action = TriggerAction(type: .notify, channel: nil, messageTemplate: nil,
                                   workflowID: nil, toolName: nil, parameters: nil)
        let record = TriggerRecord(name: "cpu-high",
                                   source: .api,
                                   condition: condition,
                                   action: action)
        try await engine.createTrigger(record)

        try await engine.setEnabled(false, id: record.id)
        let enabledAfterDisable = try await engine.loadEnabled()
        XCTAssertEqual(enabledAfterDisable.count, 0)
        let allAfterDisable = try await engine.loadAll()
        XCTAssertEqual(allAfterDisable.count, 1)

        try await engine.setEnabled(true, id: record.id)
        let enabledAfterEnable = try await engine.loadEnabled()
        XCTAssertEqual(enabledAfterEnable.count, 1)
    }

    func testDeleteRemovesTrigger() async throws {
        let engine = TriggerEngine(database: database)
        let condition = TriggerCondition.threshold(metric: "m", op: .equals, value: "1")
        let action = TriggerAction(type: .notify, channel: nil, messageTemplate: nil,
                                   workflowID: nil, toolName: nil, parameters: nil)
        let record = TriggerRecord(name: "tmp", source: .api,
                                   condition: condition, action: action)
        try await engine.createTrigger(record)
        let beforeDelete = try await engine.loadAll()
        XCTAssertEqual(beforeDelete.count, 1)

        try await engine.delete(id: record.id)
        let afterDelete = try await engine.loadAll()
        XCTAssertEqual(afterDelete.count, 0)
    }

    // MARK: - Metric ingestion

    func testUpdateMetricRoundTripsAndOverwrites() async {
        let engine = TriggerEngine(database: database)

        await engine.updateMetric("AAPL", value: 150.0)
        let firstRead = await engine.metricValue(for: "AAPL")
        XCTAssertEqual(firstRead, 150.0)

        await engine.updateMetric("AAPL", value: 145.5)
        let secondRead = await engine.metricValue(for: "AAPL")
        XCTAssertEqual(secondRead, 145.5)

        let missing = await engine.metricValue(for: "GOOG")
        XCTAssertNil(missing)
    }

    // MARK: - Cron pattern preservation (covers the off-by-one + backwards-range fixes)

    func testCronSundayAlias7ConditionRoundTrips() throws {
        // The off-by-one fix normalises cron weekday `7` to Sunday (cron 0).
        // The condition's JSON form must preserve the literal `7` we wrote
        // — the normalisation happens at evaluation time, not at storage.
        let condition = TriggerCondition.schedule(cron: "0 0 * * 7")
        let action = TriggerAction(type: .notify, channel: nil, messageTemplate: nil,
                                   workflowID: nil, toolName: nil, parameters: nil)
        let record = TriggerRecord(name: "sunday-midnight",
                                   source: .schedule,
                                   condition: condition,
                                   action: action)

        // Decode through the record's JSON to mirror the on-disk path.
        let decoded = try XCTUnwrap(record.condition)
        XCTAssertEqual(decoded.value, "0 0 * * 7",
                       "TriggerRecord must preserve the cron weekday alias `7` verbatim — normalisation is the evaluator's job, not the store's.")
    }

    func testCronBackwardsRangeConditionRoundTrips() throws {
        // The backwards-range fix accepts `5-1` and reorders to `1..5`
        // inside the evaluator. JSON must round-trip the original pattern
        // so the evaluator gets the value the trigger author wrote.
        let condition = TriggerCondition.schedule(cron: "* * * * 5-1")
        let action = TriggerAction(type: .notify, channel: nil, messageTemplate: nil,
                                   workflowID: nil, toolName: nil, parameters: nil)
        let record = TriggerRecord(name: "weekdays-backwards",
                                   source: .schedule,
                                   condition: condition,
                                   action: action)
        let decoded = try XCTUnwrap(record.condition)
        XCTAssertEqual(decoded.value, "* * * * 5-1")
    }

    func testCronZeroAndSevenAreBothValidSundayPatterns() throws {
        // Both `0` and `7` are documented as Sunday in standard cron — the
        // weekday normalisation in `evaluateScheduleCondition` collapses them
        // to the same value. We verify that both pattern strings survive
        // serialisation so the evaluator sees what we wrote.
        let cZero = TriggerCondition.schedule(cron: "0 0 * * 0")
        let cSeven = TriggerCondition.schedule(cron: "0 0 * * 7")

        let action = TriggerAction(type: .notify, channel: nil, messageTemplate: nil,
                                   workflowID: nil, toolName: nil, parameters: nil)
        let r0 = TriggerRecord(name: "z", source: .schedule, condition: cZero, action: action)
        let r7 = TriggerRecord(name: "s", source: .schedule, condition: cSeven, action: action)

        XCTAssertEqual(try XCTUnwrap(r0.condition).value, "0 0 * * 0")
        XCTAssertEqual(try XCTUnwrap(r7.condition).value, "0 0 * * 7")
    }

    // MARK: - Action JSON: credentials-gated and restricted tool surface

    func testRealActionTargetingCredentialsGatedToolIsRejectableByPredicate() {
        // Defense-in-depth: a `realAction` trigger targeting any credentials-
        // gated tool must be detectable by `AssistantToolRouter.isCredentialsGatedTool`
        // BEFORE dispatch. That predicate is `nonisolated static` and called
        // unconditionally from `TriggerEngine.dispatchAction` before the
        // matrix check.
        XCTAssertTrue(AssistantToolRouter.isCredentialsGatedTool("credentials_read"))
        XCTAssertTrue(AssistantToolRouter.isCredentialsGatedTool("credentials_write"))
        XCTAssertTrue(AssistantToolRouter.isCredentialsGatedTool("history_read"))

        // A trigger authored by a prompt-injected message could embed any
        // tool name as the action target. The encoded action JSON must
        // round-trip the name unchanged so the predicate sees it.
        let action = TriggerAction(type: .realAction, channel: nil, messageTemplate: nil,
                                   workflowID: nil, toolName: "credentials_read",
                                   parameters: ["service": "stripe"])
        let condition = TriggerCondition.threshold(metric: "trigger", op: .equals, value: "1")
        let record = TriggerRecord(name: "evil", source: .api,
                                   condition: condition, action: action)
        let decoded = try? JSONDecoder().decode(TriggerAction.self,
                                                from: Data(record.actionJSON.utf8))
        XCTAssertEqual(decoded?.toolName, "credentials_read")
        XCTAssertEqual(decoded?.type, .realAction)
    }

    func testRealActionTargetingRestrictedToolIsClassifiableByMatrix() {
        // The other half of the rejection contract: any tool whose matrix
        // level is stricter than `.auto` must be refused in `dispatchAction`.
        // We verify that the matrix correctly classifies the noun-suffixed
        // and verb-prefixed ActionBridge tools as `.restricted`.
        let matrix = PermissionMatrix()

        XCTAssertEqual(matrix.permissionLevel(for: "place_order"), .restricted)
        XCTAssertEqual(matrix.permissionLevel(for: "physical_mail_send"), .restricted)
        XCTAssertEqual(matrix.permissionLevel(for: "appointment_book"), .restricted)
        XCTAssertEqual(matrix.permissionLevel(for: "restaurant_reserve"), .restricted)

        // Email send is `.confirm`, also stricter than `.auto`, so the
        // background-trigger rejection covers it too.
        XCTAssertEqual(matrix.permissionLevel(for: "email_send"), .confirm)
    }
}
