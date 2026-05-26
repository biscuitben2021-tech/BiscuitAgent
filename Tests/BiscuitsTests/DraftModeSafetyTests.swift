import XCTest
@testable import Biscuits

@MainActor
final class DraftModeSafetyTests: XCTestCase {

    private var tempDir: URL!
    private var workspace: WorkspaceHandle!
    private var settingsStore: BiscuitsSettingsStore!
    private var vmState: VMState!
    private var router: AssistantToolRouter!
    private var draftStore: DraftRunStore!
    private var coordinator: DraftModeCoordinator!
    private var provider: DraftSafetyProvider!
    private var conversationID: UUID!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        workspace = WorkspaceHandle._fromProvisionedRoot(tempDir)
        settingsStore = BiscuitsSettingsStore(baseDirectory: tempDir)
        vmState = VMState()
        router = AssistantToolRouter(settingsStore: settingsStore)
        router.vmState = vmState
        draftStore = DraftRunStore(workspaceHandle: workspace)
        conversationID = UUID()
        let boundConversationID = conversationID!
        coordinator = DraftModeCoordinator(
            store: draftStore,
            vmState: vmState,
            toolRouter: router,
            assistantServiceProvider: { nil },
            conversationProvider: { id in
                id == boundConversationID ? Conversation(messages: []) : nil
            }
        )
        router.bindDraftCoordinator(coordinator)
        coordinator.bindTurn(
            conversationID: conversationID,
            userGoal: "draft safety test",
            messageID: nil
        )
        vmState.setDraftMode(true)

        provider = DraftSafetyProvider()
        router.register(provider)
    }

    override func tearDown() async throws {
        provider = nil
        coordinator = nil
        draftStore = nil
        router = nil
        vmState = nil
        settingsStore = nil
        workspace = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        conversationID = nil
        try await super.tearDown()
    }

    func testCodeActNestedMutatingToolIsQueuedNotExecutedWhileDrafting() async throws {
        let call = writeCall(id: "nested-write")

        let result = await router.executeBypassingMatrix(call)

        XCTAssertFalse(result.isError)
        XCTAssertTrue(result.content.contains("DRAFTED"))
        XCTAssertTrue(provider.executedNames.isEmpty)
        XCTAssertEqual(draftStore.currentDraft?.status, .drafting)
        XCTAssertEqual(draftStore.currentDraft?.phases.first?.toolCalls.count, 1)
        XCTAssertEqual(draftStore.currentDraft?.phases.first?.toolCalls.first?.name, "files_write")
    }

    func testCodeActNestedMutatingToolFailsClosedWhenCoordinatorMissing() async throws {
        router.draftCoordinator = nil
        let call = writeCall(id: "nested-write-no-coordinator")

        let result = await router.executeBypassingMatrix(call)

        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.contains("Draft Mode is on"))
        XCTAssertTrue(provider.executedNames.isEmpty)
        XCTAssertNil(draftStore.currentDraft)
    }

    func testTopLevelMutatingToolFailsClosedWhenCoordinatorMissing() async throws {
        router.draftCoordinator = nil
        let call = writeCall(id: "top-level-write-no-coordinator")

        let result = await router.execute(call)

        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.contains("Draft Mode is on"))
        XCTAssertTrue(provider.executedNames.isEmpty)
        XCTAssertNil(draftStore.currentDraft)
    }

    func testCredentialsGatedReadOnlyToolDoesNotExecuteInDraftMode() async throws {
        let call = ToolCall(id: "history-read", name: "history_read", arguments: ["path": .string("notes.md")])

        let result = await router.executeBypassingMatrix(call)

        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.contains("Credentials-gated tools cannot be drafted"))
        XCTAssertTrue(provider.executedNames.isEmpty)
        XCTAssertNil(draftStore.currentDraft)
    }

    func testDraftModeUsesProviderMutationMetadataForAllowlistedReadNameDrift() async throws {
        provider.readOnlyNames.remove("files_read")
        let call = ToolCall(
            id: "drifted-files-read",
            name: "files_read",
            arguments: ["path": .string("/workspace/draft.txt")]
        )

        let result = await router.execute(call)

        XCTAssertFalse(result.isError)
        XCTAssertTrue(result.content.contains("DRAFTED"))
        XCTAssertTrue(provider.executedNames.isEmpty)
        XCTAssertEqual(draftStore.currentDraft?.phases.first?.toolCalls.first?.name, "files_read")
    }

    func testDraftModeQueuesVerifyCompletionWhenProviderReportsMutation() async throws {
        let call = ToolCall(
            id: "verify-drift",
            name: "verify_completion",
            arguments: [
                "claims": .array([
                    .object([
                        "type": .string("commandSucceeds"),
                        "cmd": .string("echo should-not-run-live")
                    ])
                ])
            ]
        )

        let result = await router.execute(call)

        XCTAssertFalse(result.isError)
        XCTAssertTrue(result.content.contains("DRAFTED"))
        XCTAssertTrue(provider.executedNames.isEmpty)
        XCTAssertEqual(draftStore.currentDraft?.phases.first?.toolCalls.first?.name, "verify_completion")
    }

    func testPermissionGateUsesProviderMutationMetadataForAutoRuleDrift() async throws {
        vmState.setDraftMode(false)
        router.permissionMatrix = PermissionMatrix()
        provider.readOnlyNames.remove("files_read")
        let call = ToolCall(
            id: "permission-drift",
            name: "files_read",
            arguments: ["path": .string("/workspace/draft.txt")]
        )

        XCTAssertTrue(
            router.requiresApproval(call),
            "provider mutation metadata must override a stale matrix/autonomy read-only classification"
        )
        XCTAssertTrue(provider.executedNames.isEmpty)
    }

    func testDraftExecutorAllowsNestedCodeActMutationsAfterApproval() async throws {
        provider.onExecute = { [weak router] call in
            if call.name == "python_act" {
                guard let router else {
                    return ToolResultPayload(toolCallID: call.id, content: "router gone", isError: true)
                }
                let nested = self.writeCall(id: "approved-nested-write")
                let nestedResult = await router.executeBypassingMatrix(nested)
                return ToolResultPayload(
                    toolCallID: call.id,
                    content: nestedResult.content,
                    isError: nestedResult.isError
                )
            }
            return ToolResultPayload(toolCallID: call.id, content: "executed \(call.name)")
        }

        draftStore.startNewDraft(
            conversationID: conversationID,
            userGoal: "run approved python",
            messageID: nil
        )
        draftStore.startNewPhase(name: "Run Python", summary: "Approved python_act phase")
        draftStore.appendToolCallToCurrentPhase(
            DraftToolCall(
                id: "approved-python",
                name: "python_act",
                arguments: ["code": .string("files_write(path='draft.txt', content='ok')")]
            ),
            phaseHint: nil
        )
        guard let phase = draftStore.currentDraft?.phases.first else {
            return XCTFail("expected draft phase")
        }

        let executor = DraftExecutor(toolRouter: router, store: draftStore)
        let results = await executor.executePhase(phase)

        XCTAssertEqual(results.count, 1)
        XCTAssertFalse(results[0].isError)
        XCTAssertEqual(provider.executedNames, ["python_act", "files_write"])
        XCTAssertEqual(draftStore.currentDraft?.phases.count, 1)
        XCTAssertEqual(draftStore.currentDraft?.phases.first?.toolCalls.count, 1)
        XCTAssertEqual(draftStore.currentDraft?.phases.first?.status, .completed)
    }

    private func writeCall(id: String) -> ToolCall {
        ToolCall(
            id: id,
            name: "files_write",
            arguments: [
                "path": .string("/workspace/draft.txt"),
                "content": .string("mutated")
            ]
        )
    }
}

@MainActor
private final class DraftSafetyProvider: AgentToolProvider {
    let appID = "draft_safety"
    let providedToolNames = ["files_write", "files_read", "history_read", "python_act", "verify_completion"]
    let toolVersion = "1.0.0"
    private(set) var executedNames: [String] = []
    var readOnlyNames: Set<String> = ["files_read", "history_read"]
    var onExecute: ((ToolCall) async -> ToolResultPayload)?

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        providedToolNames.map { name in
            MCPToolHelper.tool(
                name: name,
                description: "Draft safety test tool",
                schema: MCPToolHelper.schema(
                    properties: [
                        "path": MCPToolHelper.stringProp("Path"),
                        "content": MCPToolHelper.stringProp("Content"),
                        "code": MCPToolHelper.stringProp("Python source")
                    ]
                ),
                format: format
            )
        }
    }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        executedNames.append(call.name)
        if let onExecute {
            return await onExecute(call)
        }
        return ToolResultPayload(toolCallID: call.id, content: "executed \(call.name)")
    }

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let call = ToolCall(name: input.toolName, arguments: input.parameters)
        let result = await execute(call)
        let metadata = AgentToolMetadata.measured(start: start, toolVersion: toolVersion)
        if result.isError {
            return .failure(
                AgentToolError(code: "TEST_TOOL_ERROR", message: result.content, retryable: false, suggestedFix: nil),
                metadata: metadata
            )
        }
        return .success(.text(result.content), metadata: metadata)
    }

    func describeToolCall(_ call: ToolCall) -> String {
        call.name
    }

    func isReadOnly(_ toolName: String) -> Bool {
        readOnlyNames.contains(toolName)
    }

    func reportsAuthoritativeMutationStatus(for toolName: String) -> Bool {
        providedToolNames.contains(toolName)
    }
}
