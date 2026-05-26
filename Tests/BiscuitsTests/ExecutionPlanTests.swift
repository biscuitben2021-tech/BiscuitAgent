import XCTest
@testable import Biscuits

/// Tests for `ExecutionPlan.validateGraph` (cycle / duplicate-ID / dangling-dep
/// detection) and `PlanExecutionEngine`'s handling of the rejected-plan and
/// empty-batch-with-pending-steps paths.
///
/// All of this validation was added to defend against silent stalls:
///   - Duplicate IDs collapsed under `completed: Set<String>` and double-fired
///     under `firstIndex(where:)`.
///   - Dangling `dependsOn` references made `parallelBatch` return `[]`
///     forever, so the engine loop would terminate with half-done plans.
///   - Cycles produced the same silent-stall failure mode.
///   - `executeStep`-induced cascade failures could leave the final iteration
///     of the loop with pending steps whose deps had all failed — without the
///     fix, the engine would `break` without recording the skips, so the
///     caller saw a plan with pending steps but no error.
@MainActor
final class ExecutionPlanTests: XCTestCase {
    private var tempDir: URL!
    private var settingsStore: BiscuitsSettingsStore!
    private var toolRouter: AssistantToolRouter!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        settingsStore = BiscuitsSettingsStore(baseDirectory: tempDir)
        toolRouter = AssistantToolRouter(settingsStore: settingsStore)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        settingsStore = nil
        toolRouter = nil
        try await super.tearDown()
    }

    // MARK: - validateGraph

    func testValidateGraphAcceptsWellFormedPlan() {
        let plan = ExecutionPlan(goal: "do things", steps: [
            PlanStep(id: "step-1", action: "files_read", description: "read"),
            PlanStep(id: "step-2", action: "files_write", description: "write",
                     dependsOn: ["step-1"])
        ])
        XCTAssertNil(plan.validateGraph())
    }

    func testValidateGraphDetectsDuplicateIDs() {
        let plan = ExecutionPlan(goal: "dup", steps: [
            PlanStep(id: "step-1", action: "a", description: "first"),
            PlanStep(id: "step-1", action: "b", description: "second")
        ])
        let problem = plan.validateGraph()
        XCTAssertNotNil(problem)
        XCTAssertTrue(problem!.contains("Duplicate step id"))
        XCTAssertTrue(problem!.contains("step-1"))
    }

    func testValidateGraphDetectsDanglingDependency() {
        let plan = ExecutionPlan(goal: "dangling", steps: [
            PlanStep(id: "step-1", action: "a", description: "alpha",
                     dependsOn: ["step-missing"])
        ])
        let problem = plan.validateGraph()
        XCTAssertNotNil(problem)
        XCTAssertTrue(problem!.contains("step-missing"))
        XCTAssertTrue(problem!.contains("unknown step id"))
    }

    func testValidateGraphDetectsDirectCycle() {
        let plan = ExecutionPlan(goal: "cycle", steps: [
            PlanStep(id: "a", action: "x", description: "x", dependsOn: ["b"]),
            PlanStep(id: "b", action: "y", description: "y", dependsOn: ["a"])
        ])
        let problem = plan.validateGraph()
        XCTAssertNotNil(problem)
        XCTAssertTrue(problem!.contains("Cycle in dependency graph"))
    }

    func testValidateGraphDetectsLongerCycle() {
        let plan = ExecutionPlan(goal: "long cycle", steps: [
            PlanStep(id: "a", action: "x", description: "x", dependsOn: ["c"]),
            PlanStep(id: "b", action: "y", description: "y", dependsOn: ["a"]),
            PlanStep(id: "c", action: "z", description: "z", dependsOn: ["b"])
        ])
        XCTAssertNotNil(plan.validateGraph())
    }

    func testValidateGraphAcceptsDiamondDependency() {
        // a -> b, a -> c, b -> d, c -> d. No cycle, but cycle-detection DFS
        // visits `d` twice — first via b, then via c. The second visit must
        // find d already black (fully explored) and bail without flagging.
        let plan = ExecutionPlan(goal: "diamond", steps: [
            PlanStep(id: "a", action: "x", description: "x"),
            PlanStep(id: "b", action: "y", description: "y", dependsOn: ["a"]),
            PlanStep(id: "c", action: "z", description: "z", dependsOn: ["a"]),
            PlanStep(id: "d", action: "w", description: "w", dependsOn: ["b", "c"])
        ])
        XCTAssertNil(plan.validateGraph())
    }

    func testValidateGraphAcceptsEmptyPlan() {
        let plan = ExecutionPlan(goal: "empty", steps: [])
        XCTAssertNil(plan.validateGraph())
    }

    // MARK: - Engine: rejected-plan path

    func testExecutorMarksAllStepsFailedWhenPlanHasCycle() async {
        let engine = PlanExecutionEngine(toolRouter: toolRouter, permissionMatrix: nil, eventStore: nil)
        let plan = ExecutionPlan(goal: "cycle", steps: [
            PlanStep(id: "a", action: "x", description: "x", dependsOn: ["b"]),
            PlanStep(id: "b", action: "y", description: "y", dependsOn: ["a"])
        ])
        let result = await engine.execute(plan)
        XCTAssertTrue(result.steps.allSatisfy { $0.status == .failed })
        XCTAssertTrue(result.steps.allSatisfy {
            ($0.result?.error ?? "").contains("Plan rejected")
        })
    }

    func testExecutorMarksAllStepsFailedWhenPlanHasDuplicateID() async {
        let engine = PlanExecutionEngine(toolRouter: toolRouter, permissionMatrix: nil, eventStore: nil)
        let plan = ExecutionPlan(goal: "dup", steps: [
            PlanStep(id: "step-1", action: "a", description: "first"),
            PlanStep(id: "step-1", action: "b", description: "second")
        ])
        let result = await engine.execute(plan)
        XCTAssertEqual(result.steps.count, 2)
        XCTAssertTrue(result.steps.allSatisfy { $0.status == .failed })
    }

    // MARK: - Engine: empty-batch with pending steps → skipped

    /// When a step fails, its dependents are marked `.skipped` directly. But if
    /// a NEW pending step is added whose deps never become ready (e.g. because
    /// they were skipped, not failed), the loop's `parallelBatch` returns `[]`
    /// while pending steps remain. Pre-fix: the loop broke silently and the
    /// caller saw pending steps with no signal. Post-fix: any still-pending
    /// step is marked `.skipped` with an "upstream dependency failed or was
    /// skipped" reason before the loop terminates.
    func testExecutorSkipsPendingStepsBlockedByUpstreamFailures() async {
        // Construct a plan where:
        //   step-1: action `nonexistent_tool_xyz_for_testing` — will fail
        //           (no provider registered → router returns isError)
        //   step-2: depends on step-1 → marked .skipped via direct cascade
        //   step-3: depends on step-2 — and step-2 is .skipped, not .failed,
        //           so the direct cascade in the engine's "skip dependents
        //           of failed steps" pass doesn't cover it.
        //
        //   After the first iteration: step-1 = failed, step-2 = skipped (by
        //   the direct cascade). step-3 stays pending. Second iteration:
        //   parallelBatch returns [] (step-3's dep step-2 isn't in `completed`
        //   because skipped steps aren't added there). Without the fix, the
        //   loop would break leaving step-3 pending. With the fix, step-3 is
        //   marked .skipped with the upstream-failed message.
        let engine = PlanExecutionEngine(toolRouter: toolRouter, permissionMatrix: nil, eventStore: nil)
        let plan = ExecutionPlan(goal: "cascade", steps: [
            PlanStep(id: "step-1", action: "nonexistent_tool_xyz_for_testing",
                     description: "fail"),
            PlanStep(id: "step-2", action: "nonexistent_tool_xyz_for_testing",
                     description: "skipped via direct cascade",
                     dependsOn: ["step-1"]),
            PlanStep(id: "step-3", action: "nonexistent_tool_xyz_for_testing",
                     description: "skipped via empty-batch fallback",
                     dependsOn: ["step-2"])
        ])
        let result = await engine.execute(plan)

        // No step should remain pending — the empty-batch handler must clean
        // up the orphans rather than silently terminating.
        XCTAssertFalse(result.steps.contains { $0.status == .pending },
                       "Pending step left over — empty-batch fallback did not fire.")

        // step-1 should have failed (unknown tool surfaces as isError).
        let step1 = result.steps.first { $0.id == "step-1" }
        XCTAssertEqual(step1?.status, .failed)

        // step-3 should carry the upstream-failed reason. The status will be
        // .skipped (added by either the direct cascade or the empty-batch
        // fallback — both surface the same end-state for the caller).
        let step3 = result.steps.first { $0.id == "step-3" }
        XCTAssertEqual(step3?.status, .skipped)
    }
}
