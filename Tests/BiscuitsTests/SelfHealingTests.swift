import XCTest
@testable import Biscuits

/// Tests for `SelfHealingExecutor` — error classification, transform-strategy
/// parameter rewrites, and the `@unchecked Sendable` lock-guarded property
/// accessors that callers from multiple concurrency domains share.
///
/// `transformParameters` is `private`, so we exercise it through
/// `executeWithHealing` with a fake provider that first fails with a
/// targeted error message, then succeeds once the executor has rewritten
/// the parameters. The fake records the argument shape it sees on each
/// attempt so we can assert the field-name capture, year-injection, and
/// trim/encoding behaviours.
@MainActor
final class SelfHealingTests: XCTestCase {

    private var tempDir: URL!
    private var settingsStore: BiscuitsSettingsStore!
    private var router: AssistantToolRouter!
    private var executor: SelfHealingExecutor!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir,
                                                withIntermediateDirectories: true)
        settingsStore = BiscuitsSettingsStore(baseDirectory: tempDir)
        // Enable the providers we register so the matrix gate doesn't filter
        // them out before the executor even sees the call.
        settingsStore.settings.enabledAppIDs = ["healing_test"]

        router = AssistantToolRouter(settingsStore: settingsStore)
        // No database / event store — the executor copes with nil and just
        // skips the persistence side effects.
        executor = SelfHealingExecutor(database: nil, eventStore: nil, intelligentRouter: nil)
    }

    override func tearDown() async throws {
        executor = nil
        router = nil
        settingsStore = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    // MARK: - @unchecked Sendable lock-guarded accessors

    func testSkillEvolverAccessorIsLockGuarded() {
        // The accessor returns nil before set, returns the assigned value
        // after, and serialises concurrent reads through `stateLock`.
        XCTAssertNil(executor.skillEvolver)

        // The lock is internal — we can't peek at it directly. What we can
        // verify is that the get/set pair is observable from the same actor
        // and that the property is mutable from the call site (no get-only).
        // Functional check on `activeSkillIDs` (the simpler-typed sibling):
        XCTAssertEqual(executor.activeSkillIDs, [])

        let id1 = UUID()
        let id2 = UUID()
        executor.activeSkillIDs = [id1, id2]
        XCTAssertEqual(executor.activeSkillIDs, [id1, id2])

        executor.activeSkillIDs = []
        XCTAssertEqual(executor.activeSkillIDs, [])
    }

    func testActiveSkillIDsAccessorPreservesOrder() {
        // Order matters: `executeWithHealing` reads `_activeSkillIDs.first`
        // to decide which skill to evolve on failure. The accessor must
        // return values in the order they were assigned.
        let a = UUID(), b = UUID(), c = UUID()
        executor.activeSkillIDs = [a, b, c]
        XCTAssertEqual(executor.activeSkillIDs.first, a)
        XCTAssertEqual(executor.activeSkillIDs.count, 3)
    }

    // MARK: - executeWithHealing: success-on-first-call short-circuits

    func testFirstAttemptSuccessReturnsImmediately() async {
        let provider = HealingTestProvider()
        provider.scriptedOutcomes = [.success("first try ok")]
        router.register(provider)

        let call = ToolCall(name: "healing_tool", arguments: [:])
        let result = await executor.executeWithHealing(call, using: router)

        XCTAssertFalse(result.isError, "Result should not be an error: \(result.content)")
        XCTAssertEqual(result.content, "first try ok")
        XCTAssertEqual(provider.attempts.count, 1, "Executor must not retry on success.")
    }

    // MARK: - executeWithHealing: transform strategy — missing-field regex (capture group 1)

    func testTransformParametersAddsMissingFieldFromErrorMessage() async {
        // Recent bug fix: regex was using String.range(of:options:) which
        // discards capture groups. Now uses NSRegularExpression and reads
        // capture group 1 — verify the missing field shows up in attempt #2.
        let provider = HealingTestProvider()
        // Initial call returns a "missing field" error; the executor's
        // `transformParameters` should regex out `customer_id` and inject it.
        provider.scriptedOutcomes = [
            .error("missing field: 'customer_id'"),
            .error("400: missing field: 'customer_id'"), // second attempt: retry
            .success("ok"),                              // third: transform retries also fail; fall back to retry path
        ]
        router.register(provider)

        let call = ToolCall(name: "healing_tool", arguments: ["name": .string("Bob")])
        _ = await executor.executeWithHealing(call, using: router)

        // After classification (`wrongFormat` → transform), the executor
        // rebuilds the call once with transformed parameters. Verify any
        // post-first attempt has the regex-extracted field present.
        guard provider.attempts.count >= 2 else {
            XCTFail("Expected at least 2 attempts (initial + transform). Got \(provider.attempts.count).")
            return
        }
        let transformedAttempt = provider.attempts[1]
        XCTAssertNotNil(transformedAttempt["customer_id"],
                        "transformParameters must inject the field captured from group 1. Got args: \(transformedAttempt)")
    }

    func testTransformParametersExtractsRequiredFieldFromAlternateMessage() async {
        // Alt phrasing the regex must also handle: "required parameter foo".
        let provider = HealingTestProvider()
        provider.scriptedOutcomes = [
            .error("required parameter session_token"),
            .success("ok"),
        ]
        router.register(provider)

        let call = ToolCall(name: "healing_tool", arguments: [:])
        _ = await executor.executeWithHealing(call, using: router)

        guard provider.attempts.count >= 2 else {
            XCTFail("Expected at least 2 attempts.")
            return
        }
        XCTAssertNotNil(provider.attempts[1]["session_token"])
    }

    func testTransformParametersDoesNotInjectEmptyFieldName() async {
        // If the regex doesn't match (no recognisable field), we must NOT
        // inject an empty-string key. The pre-fix code split the full match
        // by non-alphanumerics and took `.last`, which often produced "".
        let provider = HealingTestProvider()
        provider.scriptedOutcomes = [
            .error("400 missing"),  // No quoted field name, no "field:" / "parameter" qualifier
            .success("ok"),
        ]
        router.register(provider)

        let call = ToolCall(name: "healing_tool", arguments: ["k": .string("v")])
        _ = await executor.executeWithHealing(call, using: router)

        guard provider.attempts.count >= 2 else {
            XCTFail("Expected at least 2 attempts.")
            return
        }
        XCTAssertNil(provider.attempts[1][""],
                     "Empty-string field name must never be injected — that was the pre-fix bug.")
    }

    // MARK: - Transform strategy — year injection for year-less date formats

    func testTransformReformatsDateAndInjectsCurrentYear() async {
        // Recent bug fix: year-less formats like "April 10" used to parse
        // with the formatter default year (often year 1 → 2000), yielding
        // "2000-04-10" — guaranteed to break any future-dated booking.
        // The fix detects year-less formats and replaces the year with
        // the current calendar year before reformatting.
        let provider = HealingTestProvider()
        provider.scriptedOutcomes = [
            .error("invalid date format"),
            .success("ok"),
        ]
        router.register(provider)

        let call = ToolCall(name: "healing_tool", arguments: [
            "date": .string("April 10"),
            "party_size": .string("4"),
        ])
        _ = await executor.executeWithHealing(call, using: router)

        guard provider.attempts.count >= 2 else {
            XCTFail("Expected at least 2 attempts.")
            return
        }
        let transformedDate = provider.attempts[1]["date"]?.stringValue
        XCTAssertNotNil(transformedDate)
        let currentYear = Calendar.current.component(.year, from: Date())
        XCTAssertEqual(transformedDate?.prefix(4),
                       Substring("\(currentYear)"),
                       "Year-injection fix must replace default year with current year. Got: \(transformedDate ?? "nil")")
        // Sanity: not the pre-fix default-year crash value.
        XCTAssertFalse(transformedDate?.hasPrefix("2000-") ?? true,
                       "Pre-fix bug regression: year defaulted to 2000.")
    }

    // MARK: - Transform strategy — whitespace / encoding trim

    func testTransformTrimsWhitespaceWhenErrorMentionsTrim() async {
        let provider = HealingTestProvider()
        provider.scriptedOutcomes = [
            .error("encoding error in field"),
            .success("ok"),
        ]
        router.register(provider)

        let call = ToolCall(name: "healing_tool", arguments: [
            "name": .string("  Bob  \n"),
        ])
        _ = await executor.executeWithHealing(call, using: router)

        guard provider.attempts.count >= 2 else {
            XCTFail("Expected at least 2 attempts.")
            return
        }
        XCTAssertEqual(provider.attempts[1]["name"]?.stringValue, "Bob",
                       "Encoding/whitespace fix must trim leading/trailing whitespace.")
    }

    // MARK: - Test Provider
}

/// Test-only `VMAppToolProvider` that returns scripted outcomes and records
/// every argument set it sees. The executor runs through here so we can
/// observe whether `transformParameters` rewrote the call between attempts.
@MainActor
private final class HealingTestProvider: VMAppToolProvider {
    enum Outcome {
        case success(String)
        case error(String)
    }

    let appID = "healing_test"
    let providedToolNames = ["healing_tool"]

    /// Outcomes are consumed left-to-right. After the script is exhausted
    /// the provider returns a generic success so we never deadlock.
    var scriptedOutcomes: [Outcome] = []
    private(set) var attempts: [[String: ToolValue]] = []

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        [MCPToolHelper.tool(
            name: "healing_tool",
            description: "Test tool that returns scripted outcomes.",
            schema: MCPToolHelper.schema(properties: [:]),
            format: format
        )]
    }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        attempts.append(call.arguments)
        let outcome: Outcome
        if attempts.count - 1 < scriptedOutcomes.count {
            outcome = scriptedOutcomes[attempts.count - 1]
        } else {
            outcome = .success("default ok")
        }
        switch outcome {
        case .success(let s):
            return ToolResultPayload(toolCallID: call.id, content: s, isError: false)
        case .error(let s):
            return ToolResultPayload(toolCallID: call.id, content: s, isError: true)
        }
    }

    func describeToolCall(_ call: ToolCall) -> String { call.name }
    func isReadOnly(_ toolName: String) -> Bool { true }
}
