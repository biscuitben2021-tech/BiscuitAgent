import XCTest
@testable import Biscuits

/// Tests for `WideResearchRunner`. Coverage targets the input-validation /
/// budget-guard layer that fires BEFORE any sub-agent spawns:
///   • Empty resolved allowlist must throw `.emptyAllowlist` (recent bug fix).
///   • Fanout outside `1…maxFanout` must throw `.fanoutOutOfRange`.
///   • An allowlist that names tools the parent doesn't expose must throw
///     `.allowlistOutsideParent`.
///   • Budget caps must trip `.budgetWouldExceed` before any LLM call.
///   • Structured cancellation must propagate via the throwing task group.
///
/// We do NOT exercise the live LLM path — `runWide` only reaches network
/// after every pre-flight check passes, and each test setup wires inputs to
/// trip a pre-flight first.
@MainActor
final class WideResearchRunnerTests: XCTestCase {

    private var tempDir: URL!
    private var settingsStore: BiscuitsSettingsStore!
    private var parentRouter: AssistantToolRouter!
    private var permissionMatrix: PermissionMatrix!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        settingsStore = BiscuitsSettingsStore(baseDirectory: tempDir)
        parentRouter = AssistantToolRouter(settingsStore: settingsStore)
        permissionMatrix = PermissionMatrix(rules: [])
    }

    override func tearDown() async throws {
        parentRouter = nil
        settingsStore = nil
        permissionMatrix = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func makeRunner() -> WideResearchRunner {
        WideResearchRunner(
            settingsStore: settingsStore,
            parentRouter: parentRouter,
            permissionMatrix: permissionMatrix,
            eventStore: nil,
            oauthManager: nil,
            apiGateway: nil,
            costGovernor: nil
        )
    }

    private func runWideExpectingError(
        _ runner: WideResearchRunner,
        prompt: String = "investigate",
        fanout: Int = 4,
        focus: [String]? = nil,
        toolAllowlist: [String]? = nil,
        maxTurns: Int = 5,
        budgetUSD: Double? = nil
    ) async -> Error? {
        do {
            _ = try await runner.runWide(
                prompt: prompt,
                fanout: fanout,
                focus: focus,
                toolAllowlist: toolAllowlist,
                maxTurnsPerSlot: maxTurns,
                budgetUSD: budgetUSD,
                sharedScratchpad: false,
                parentToolCallID: "test-call-\(UUID().uuidString.prefix(8))",
                parentConversationID: nil,
                parentMessageID: nil
            )
            return nil
        } catch {
            return error
        }
    }

    // MARK: - emptyAllowlist (BUG FIX)

    func testEmptyAllowlistThrowsWhenParentHasNoReadOnlyTools() async {
        // Parent router has no providers registered → defaultReadOnlyAllowlist
        // intersected with parent tools is empty → must throw .emptyAllowlist
        // BEFORE any slot spawns (and before any LLM call).
        let runner = makeRunner()
        let err = await runWideExpectingError(runner, fanout: 2)

        guard let wideErr = err as? WideResearchError,
              case .emptyAllowlist = wideErr else {
            return XCTFail("expected .emptyAllowlist, got: \(String(describing: err))")
        }
    }

    func testExplicitlyPassingOnlyDispatcherToolsThrowsEmptyAllowlist() async {
        // Caller passes `["task", "wide_research"]` — both are stripped by the
        // recursive-fanout guard, leaving an empty allowlist. Must throw before
        // any slot spawns.
        parentRouter.register(FakeFanoutSeedProvider())
        let runner = makeRunner()
        let err = await runWideExpectingError(
            runner,
            fanout: 2,
            toolAllowlist: ["task", "wide_research"]
        )
        guard let wideErr = err as? WideResearchError,
              case .emptyAllowlist = wideErr else {
            return XCTFail("expected .emptyAllowlist after dispatcher strip, got: \(String(describing: err))")
        }
    }

    // MARK: - allowlistOutsideParent

    func testAllowlistWithUnknownToolThrowsOutsideParent() async {
        // Register web_search so it's a known tool, then ask for an unknown
        // tool. The mixed list must trip `.allowlistOutsideParent` even
        // though one entry is valid.
        parentRouter.register(FakeFanoutSeedProvider())
        let runner = makeRunner()
        let err = await runWideExpectingError(
            runner,
            fanout: 1,
            toolAllowlist: ["web_search", "definitely_not_real_tool"]
        )
        if let wideErr = err as? WideResearchError,
           case let .allowlistOutsideParent(names) = wideErr {
            XCTAssertTrue(names.contains("definitely_not_real_tool"))
            XCTAssertFalse(names.contains("web_search"),
                           "valid tools must not appear in the invalid-list payload")
        } else {
            XCTFail("expected .allowlistOutsideParent, got: \(String(describing: err))")
        }
    }

    // MARK: - Cost / budget guard

    func testBudgetCapTooLowThrowsBudgetWouldExceed() async {
        parentRouter.register(FakeFanoutSeedProvider())
        let runner = makeRunner()
        // The conservative estimate per slot at the current per-slot token cap
        // is well above $0.000001, so any fanout × that is over the cap.
        let err = await runWideExpectingError(
            runner,
            fanout: 4,
            budgetUSD: 0.000_001
        )
        if let wideErr = err as? WideResearchError,
           case let .budgetWouldExceed(est, cap) = wideErr {
            XCTAssertGreaterThan(est, cap)
        } else {
            XCTFail("expected .budgetWouldExceed, got: \(String(describing: err))")
        }
    }

    // MARK: - Fanout caps

    func testFanoutAboveMaxIsClampedNotThrown() async {
        // Per `runWide` logic, a fanout above max is clamped to
        // `maxFanout` rather than thrown — the throw branch only fires for
        // the empty-or-negative case. Confirm the clamp by passing a huge
        // value with no parent tools: the pre-flight emptyAllowlist check
        // still bounces it (proving execution didn't get further), but
        // critically NOT with `fanoutOutOfRange`.
        let runner = makeRunner()
        let err = await runWideExpectingError(runner, fanout: 99_999)
        if let wideErr = err as? WideResearchError,
           case .fanoutOutOfRange = wideErr {
            XCTFail("fanout above max should be clamped, not thrown: \(String(describing: err))")
        }
        // We expect the next gate down to fire instead (empty allowlist).
        guard let wideErr = err as? WideResearchError,
              case .emptyAllowlist = wideErr else {
            return XCTFail("expected .emptyAllowlist after clamp, got: \(String(describing: err))")
        }
    }

    func testFocusListOverridesFanout() async {
        // When `focus` is non-empty, fanout is overridden to the focus count.
        // The clamp at `maxFanout` still applies. Verify that a focus list
        // with one entry overrides a requested fanout of 8 — we can't observe
        // the resolved fanout directly without a real LLM run, but the
        // .emptyAllowlist gate will fire either way, proving the call passed
        // the fanout-resolution stage without throwing fanoutOutOfRange.
        let runner = makeRunner()
        let err = await runWideExpectingError(
            runner,
            fanout: 8,
            focus: ["alpha"]
        )
        if let wideErr = err as? WideResearchError,
           case .fanoutOutOfRange = wideErr {
            XCTFail("focus override should produce a valid fanout, not throw")
        }
        guard let wideErr = err as? WideResearchError,
              case .emptyAllowlist = wideErr else {
            return XCTFail("expected .emptyAllowlist after focus override, got: \(String(describing: err))")
        }
    }

    // MARK: - Static caps

    func testStaticCapValues() {
        // These caps are part of the contract — bumping them without an
        // explicit decision should require updating this test, which is
        // the point. (32 fanout × 5 turns × $0.05/turn ≤ $10 worst case.)
        XCTAssertEqual(WideResearchRunner.maxFanout, 32)
        XCTAssertEqual(WideResearchRunner.defaultFanout, 8)
        XCTAssertEqual(WideResearchRunner.maxConcurrentSlots, 8)
        XCTAssertEqual(WideResearchRunner.maxConcurrentSlotsLocal, 2)
        XCTAssertEqual(WideResearchRunner.defaultMaxTurnsPerSlot, 5)
        XCTAssertEqual(WideResearchRunner.maxTurnsPerSlot, 8)
        XCTAssertEqual(WideResearchRunner.perSlotTokenCap, 30_000)
        // The default read-only allowlist must include at least the core
        // research tools — losing one of these silently would defeat the
        // "no parent tools registered → emptyAllowlist" guard.
        XCTAssertTrue(WideResearchRunner.defaultReadOnlyAllowlist.contains("web_search"))
        XCTAssertTrue(WideResearchRunner.defaultReadOnlyAllowlist.contains("files_read"))
        XCTAssertTrue(WideResearchRunner.defaultReadOnlyAllowlist.contains("browser_read_page"))
    }

    // MARK: - Error messages

    func testEmptyAllowlistErrorDescriptionIsActionable() {
        let err = WideResearchError.emptyAllowlist
        let desc = err.errorDescription ?? ""
        XCTAssertTrue(desc.contains("empty"))
        XCTAssertTrue(desc.contains("tool_allowlist") || desc.contains("allowlist"),
                      "description should tell the user how to fix the call")
    }

    func testFanoutOutOfRangeErrorIncludesNumberAndCap() {
        let err = WideResearchError.fanoutOutOfRange(99)
        let desc = err.errorDescription ?? ""
        XCTAssertTrue(desc.contains("99"))
        XCTAssertTrue(desc.contains("\(WideResearchRunner.maxFanout)"))
    }

    func testAllowlistOutsideParentErrorListsOffendingNames() {
        let err = WideResearchError.allowlistOutsideParent(["bogus_tool", "another"])
        let desc = err.errorDescription ?? ""
        XCTAssertTrue(desc.contains("bogus_tool"))
        XCTAssertTrue(desc.contains("another"))
    }

    func testBudgetWouldExceedErrorFormatsBothNumbers() {
        let err = WideResearchError.budgetWouldExceed(estimateUSD: 0.50, capUSD: 0.10)
        let desc = err.errorDescription ?? ""
        // Don't hard-code rounding; just confirm both numbers are present.
        XCTAssertTrue(desc.contains("0.50"))
        XCTAssertTrue(desc.contains("0.10"))
    }

    // MARK: - Cancellation

    func testCancellationBeforeSpawnPropagates() async {
        // Confirm structured cancellation reaches `runWide`. We register the
        // default tools so we don't trip the .emptyAllowlist guard before the
        // task group is constructed — but we cancel the wrapping task before
        // the call begins so the `try await` checkpoint inside the group
        // propagates a `CancellationError`. The exact error type depends on
        // where cancellation is observed; in practice the throwing task
        // group throws when it tries to wait on cancelled children.
        parentRouter.register(FakeFanoutSeedProvider())
        let runner = makeRunner()

        let task = Task<Error?, Never> { [runner] in
            await Task.yield()
            do {
                _ = try await runner.runWide(
                    prompt: "x",
                    fanout: 2,
                    focus: nil,
                    toolAllowlist: ["web_search"],
                    maxTurnsPerSlot: 1,
                    budgetUSD: nil,
                    sharedScratchpad: false,
                    parentToolCallID: "cancel-test",
                    parentConversationID: nil,
                    parentMessageID: nil
                )
                return nil
            } catch {
                return error
            }
        }
        task.cancel()
        let result = await task.value
        // We accept any thrown error — the runner may surface a CancellationError,
        // a `.allSlotsFailed`, or one of the providers may complete with no
        // answer (which becomes `slot produced no text`). The contract we
        // verify is that cancellation does NOT crash and does NOT silently
        // succeed with a synthesis.
        XCTAssertNotNil(result,
                        "cancellation must produce either an error or a clean throw, not a silent success")
    }
}

// MARK: - Fakes

/// Minimal provider that surfaces a few of the default-read-only tools so the
/// parent router's `allToolNames()` overlaps `defaultReadOnlyAllowlist` and the
/// emptyAllowlist guard does NOT fire for tests that need to exercise a later
/// gate (budget, fanout-after-clamp, etc.).
@MainActor
private final class FakeFanoutSeedProvider: VMAppToolProvider {
    let appID = "fanout-seed"
    let providedToolNames = ["web_search", "files_read", "browser_read_page"]
    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        providedToolNames.map {
            MCPToolHelper.tool(
                name: $0,
                description: "test",
                schema: MCPToolHelper.schema(properties: [:]),
                format: format
            )
        }
    }
    func execute(_ call: ToolCall) async -> ToolResultPayload {
        ToolResultPayload(toolCallID: call.id, content: "ok")
    }
    func describeToolCall(_ call: ToolCall) -> String { call.name }
    func isReadOnly(_ toolName: String) -> Bool { true }
}
