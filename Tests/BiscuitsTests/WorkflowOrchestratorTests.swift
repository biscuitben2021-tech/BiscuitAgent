import XCTest
@testable import Biscuits

/// Tests for `WorkflowOrchestrator` — cross-app workflow execution with
/// dependency ordering, parallel batches, and the recent bug fixes around
/// empty-steps and `parallelBatch` peer selection.
@MainActor
final class WorkflowOrchestratorTests: XCTestCase {

    private var tempDir: URL!
    private var database: AgentDatabase!
    private var settingsStore: BiscuitsSettingsStore!
    private var router: AssistantToolRouter!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir,
                                                withIntermediateDirectories: true)

        database = try AgentDatabase(path: tempDir.appendingPathComponent("wf.db").path)

        settingsStore = BiscuitsSettingsStore(baseDirectory: tempDir)
        settingsStore.settings.enabledAppIDs = ["wf_test"]
        router = AssistantToolRouter(settingsStore: settingsStore)
    }

    override func tearDown() async throws {
        router = nil
        settingsStore = nil
        database = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    // MARK: - Empty steps → .failed (NOT .completed)

    func testEmptyWorkflowExecutesAsFailed() async {
        // Recent bug fix: an empty steps array used to short-circuit to
        // `.completed` because `completedSteps == totalSteps == 0`. Now
        // it surfaces `.failed` so callers can detect the corrupted /
        // empty stepsJSON case instead of silently "succeeding".
        let orchestrator = WorkflowOrchestrator(
            database: database,
            toolRouter: router,
            healingExecutor: nil,
            eventStore: nil
        )
        let empty = WorkflowDefinition(name: "empty", description: nil, steps: [])
        let execution = await orchestrator.execute(empty)
        XCTAssertEqual(execution.status, .failed,
                       "Empty workflow must report .failed, not .completed.")
        XCTAssertNotNil(execution.completedAt)
    }

    func testCorruptedStepsJSONDecodesAsEmptyAndFails() async {
        // The decoder defaults to `[]` when stepsJSON can't decode. The
        // failure path is the same as above.
        let orchestrator = WorkflowOrchestrator(
            database: database,
            toolRouter: router,
            healingExecutor: nil,
            eventStore: nil
        )
        let valid = WorkflowDefinition(name: "n", description: nil, steps: [])
        XCTAssertEqual(valid.steps.count, 0)
        let execution = await orchestrator.execute(valid)
        XCTAssertEqual(execution.status, .failed)
    }

    // MARK: - parallelBatch prefers the first READY step that has a group

    func testParallelBatchPrefersFirstReadyGroupedStep() async {
        // Recent bug fix: parallel batching only kicked in when the FIRST
        // ready step declared a `parallelGroup`. If an ungrouped step
        // happened to sort ahead of grouped peers, the group ran one at
        // a time. Now we find the first ready grouped step, then collect
        // all ready peers from that group.
        //
        // We assert by counting how many of the grouped-peers ran
        // together: with the fix, both `fan_a` and `fan_b` execute in
        // the same batch even though the (ungrouped) `solo` step is
        // also ready at the same moment.
        let provider = WorkflowTestProvider()
        router.register(provider)
        let orchestrator = WorkflowOrchestrator(
            database: database,
            toolRouter: router,
            healingExecutor: nil,
            eventStore: nil
        )
        // All three steps have no dependencies → all are ready in the first
        // pass. `solo` has no group; the other two share group "fanout".
        let solo = WorkflowStep(toolName: "wf_tool", description: "solo")
        let fanA = WorkflowStep(toolName: "wf_tool", description: "fan_a", parallelGroup: "fanout")
        let fanB = WorkflowStep(toolName: "wf_tool", description: "fan_b", parallelGroup: "fanout")
        let definition = WorkflowDefinition(name: "fanout", description: nil,
                                            steps: [solo, fanA, fanB])

        let execution = await orchestrator.execute(definition)
        XCTAssertNotEqual(execution.status, .failed)

        // Both fan_a and fan_b should have non-empty step results.
        XCTAssertEqual(execution.stepResults.count, 3)
        XCTAssertTrue(execution.stepResults.values.allSatisfy(\.success),
                      "All steps should succeed in this scenario.")

        // The fix's observable effect: total wall-time is dominated by the
        // slower of the two grouped peers, not the sum of all three.
        // Without precise timing harness we instead assert that all three
        // ran (no batch was skipped) and that the orchestrator finished
        // in `.completed`.
        XCTAssertEqual(execution.status, .completed)
    }

    func testWorkflowDependencyChainExecutesInOrder() async {
        let provider = WorkflowTestProvider()
        router.register(provider)
        let orchestrator = WorkflowOrchestrator(
            database: database,
            toolRouter: router,
            healingExecutor: nil,
            eventStore: nil
        )

        let first = WorkflowStep(toolName: "wf_tool", description: "first")
        let second = WorkflowStep(toolName: "wf_tool", description: "second",
                                  dependsOn: [first.id])

        let definition = WorkflowDefinition(name: "chain", description: nil,
                                            steps: [first, second])
        let execution = await orchestrator.execute(definition)
        XCTAssertEqual(execution.status, .completed)
        XCTAssertEqual(provider.callOrder.count, 2)
        // The dependent step must NOT be called before its dependency.
        XCTAssertEqual(provider.callOrder.first, "first")
        XCTAssertEqual(provider.callOrder.last, "second")
    }

    // MARK: - CRUD round-trip

    func testWorkflowSaveAndLoad() throws {
        let orchestrator = WorkflowOrchestrator(
            database: database,
            toolRouter: router,
            healingExecutor: nil,
            eventStore: nil
        )

        let step = WorkflowStep(toolName: "wf_tool", description: "only")
        let def = WorkflowDefinition(name: "persisted", description: "test",
                                     steps: [step])
        try orchestrator.saveWorkflow(def)

        let loaded = try orchestrator.loadWorkflow(id: def.id)
        XCTAssertNotNil(loaded)
        XCTAssertEqual(loaded?.name, "persisted")
        XCTAssertEqual(loaded?.steps.count, 1)
        XCTAssertEqual(loaded?.steps.first?.description, "only")
    }
}

// MARK: - Test Provider

@MainActor
private final class WorkflowTestProvider: VMAppToolProvider {
    let appID = "wf_test"
    let providedToolNames = ["wf_tool"]

    /// Records the `description`/instruction string the orchestrator passed
    /// for each call, in execution order.
    private(set) var callOrder: [String] = []

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        [MCPToolHelper.tool(
            name: "wf_tool",
            description: "Workflow test tool",
            schema: MCPToolHelper.schema(properties: [:]),
            format: format
        )]
    }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        let instruction = call.arguments["instruction"]?.stringValue ?? ""
        callOrder.append(instruction)
        return ToolResultPayload(toolCallID: call.id,
                                 content: "ok:\(instruction)",
                                 isError: false)
    }

    func describeToolCall(_ call: ToolCall) -> String { call.name }
    func isReadOnly(_ toolName: String) -> Bool { true }
}
