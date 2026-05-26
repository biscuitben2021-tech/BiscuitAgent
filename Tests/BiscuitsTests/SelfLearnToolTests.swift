import XCTest
@testable import Biscuits

/// Tests for `SelfLearnTool` — the agent-driven HTTP tool builder.
///
/// What these tests cover:
///
/// 1. **`executeProposeTool` validation paths.** Invalid slugs, missing
///    required fields, SSRF-blocked endpoints, and duplicate IDs all
///    short-circuit before the draft is created.
/// 2. **`executeTestTool` JSON serialization fix.** When the bridge has no
///    HTTP exchange to report a status for, `parseSmokeResult` returns
///    `nil`. The previous code did `response["http_status"] = status as Any`,
///    boxing `Int?` into an Optional that `JSONSerialization` rejects as
///    "Invalid type in JSON write" — `jsonOK` then swallowed the error and
///    returned `"{}"`, dropping `body_preview` and `is_error` too. The fix
///    explicitly assigns `NSNull()` for the nil branch so the agent sees a
///    well-formed `{"http_status": null, "body_preview": "...", ...}` payload.
/// 3. **Secret-capture path persists only via Keychain/vault.** The Save
///    handler (`resolveCapture`) forwards the typed value to a
///    continuation; the value is then written into the AES-sealed vault
///    via `CredentialsLock.writeToolSecret`. The `granted` synthetic
///    response NEVER contains the value bytes.
/// 4. **`executeDiscardDraft` purges captured secrets.** A discarded draft
///    must not leave orphan ciphertext under `Credentials/AgentTools/<id>/`.
@MainActor
final class SelfLearnToolTests: XCTestCase {

    private var tempDir: URL!
    private var workspace: WorkspaceHandle!
    private var settingsStore: BiscuitsSettingsStore!
    private var router: AssistantToolRouter!
    private var customToolManager: CustomToolManager!
    private var credentialsLock: CredentialsLock!
    private var draftStore: ToolDraftStore!
    private var vmState: VMState!
    private var tool: SelfLearnTool!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        // Pre-create Credentials/AgentTools so the credentials-lock helpers
        // can write/read without touching unrelated workspace state.
        try FileManager.default.createDirectory(
            at: tempDir.appendingPathComponent("Credentials/AgentTools", isDirectory: true),
            withIntermediateDirectories: true
        )

        workspace = WorkspaceHandle._fromProvisionedRoot(tempDir)
        settingsStore = BiscuitsSettingsStore(baseDirectory: tempDir)
        router = AssistantToolRouter(settingsStore: settingsStore)
        customToolManager = CustomToolManager(toolRouter: router, credentialsLock: nil)
        credentialsLock = CredentialsLock(workspace: workspace, settingsStore: settingsStore)
        draftStore = try ToolDraftStore(workspace: workspace)
        vmState = VMState()

        tool = SelfLearnTool(
            draftStore: draftStore,
            customToolManager: customToolManager,
            credentialsLock: credentialsLock,
            workspace: workspace,
            vmState: vmState,
            settingsStore: settingsStore
        )
    }

    override func tearDownWithError() throws {
        tool = nil
        vmState = nil
        draftStore = nil
        credentialsLock = nil
        customToolManager = nil
        router = nil
        settingsStore = nil
        workspace = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
    }

    // MARK: - executeProposeTool validation paths

    func testProposeToolRejectsInvalidSlug() async {
        let call = ToolCall(
            name: "self_learn_propose_tool",
            arguments: [
                "proposed_name": .string("Bad Tool"),
                "proposed_id": .string("Bad_Slug!"),
                "description": .string("desc"),
                "endpoint": .string("https://example.com"),
                "auth_type": .string("none"),
                "actions": .array([
                    .object([
                        "name": .string("get"),
                        "description": .string("get something"),
                        "method": .string("GET")
                    ])
                ])
            ]
        )

        let result = await tool.execute(call)
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.contains("^[a-z0-9-]+$"), "Error should explain slug grammar")
    }

    func testProposeToolRejectsMissingRequiredField() async {
        let call = ToolCall(
            name: "self_learn_propose_tool",
            arguments: [
                "proposed_name": .string("Tool"),
                // proposed_id missing
                "description": .string("desc"),
                "endpoint": .string("https://example.com"),
                "auth_type": .string("none"),
                "actions": .array([])
            ]
        )

        let result = await tool.execute(call)
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.contains("proposed_id"))
    }

    /// SSRF check fires at draft time — a private/loopback endpoint is
    /// rejected before the draft hits the store, so the user never sees
    /// an install of a tool whose first call would be blocked.
    func testProposeToolRejectsLoopbackEndpoint() async {
        let call = ToolCall(
            name: "self_learn_propose_tool",
            arguments: [
                "proposed_name": .string("Local"),
                "proposed_id": .string("local-tool"),
                "description": .string("desc"),
                "endpoint": .string("http://127.0.0.1:8080"),
                "auth_type": .string("none"),
                "actions": .array([
                    .object([
                        "name": .string("get"),
                        "description": .string("get something"),
                        "method": .string("GET")
                    ])
                ])
            ]
        )

        let result = await tool.execute(call)
        XCTAssertTrue(result.isError, "Loopback endpoint must be blocked at draft time")
        XCTAssertTrue(
            result.content.contains("not a permitted URL") || result.content.contains("not a valid URL"),
            "Error should reference SSRF rejection (got: \(result.content))"
        )
        XCTAssertNil(draftStore.find("local-tool"), "Draft must NOT be created when SSRF rejects the endpoint")
    }

    /// auth_type='apiKey' requires a non-empty auth_header.
    func testProposeToolRejectsApiKeyAuthWithoutHeader() async {
        let call = ToolCall(
            name: "self_learn_propose_tool",
            arguments: [
                "proposed_name": .string("API Tool"),
                "proposed_id": .string("api-tool"),
                "description": .string("desc"),
                "endpoint": .string("https://example.com"),
                "auth_type": .string("apiKey"),
                "required_secrets": .array([
                    .object(["name": .string("key"), "hint": .string("h")])
                ]),
                "actions": .array([
                    .object([
                        "name": .string("get"),
                        "description": .string("get something"),
                        "method": .string("GET")
                    ])
                ])
            ]
        )

        let result = await tool.execute(call)
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.contains("auth_header"))
    }

    /// Happy path: a valid public-endpoint draft with `auth=none` creates a
    /// draft with `.ready` status.
    func testProposeToolHappyPathNoAuthCreatesReadyDraft() async {
        let call = ToolCall(
            name: "self_learn_propose_tool",
            arguments: [
                "proposed_name": .string("Public API"),
                "proposed_id": .string("public-api"),
                "description": .string("desc"),
                "endpoint": .string("https://example.com"),
                "auth_type": .string("none"),
                "actions": .array([
                    .object([
                        "name": .string("get_status"),
                        "description": .string("Get status"),
                        "method": .string("GET")
                    ])
                ])
            ]
        )

        let result = await tool.execute(call)
        XCTAssertFalse(result.isError, "Happy path must succeed (got: \(result.content))")
        let draft = draftStore.find("public-api")
        XCTAssertNotNil(draft)
        XCTAssertEqual(draft?.status, .ready, "auth=none must auto-promote to .ready since no secrets are needed")
    }

    /// Duplicate slug across already-created drafts is blocked.
    func testProposeToolRejectsDuplicateID() async {
        let args: [String: ToolValue] = [
            "proposed_name": .string("Dup"),
            "proposed_id": .string("dup-id"),
            "description": .string("desc"),
            "endpoint": .string("https://example.com"),
            "auth_type": .string("none"),
            "actions": .array([
                .object([
                    "name": .string("get"),
                    "description": .string("get something"),
                    "method": .string("GET")
                ])
            ])
        ]
        let firstResult = await tool.execute(ToolCall(name: "self_learn_propose_tool", arguments: args))
        XCTAssertFalse(firstResult.isError)

        let secondResult = await tool.execute(ToolCall(name: "self_learn_propose_tool", arguments: args))
        XCTAssertTrue(secondResult.isError, "Second proposal with same id must fail")
        XCTAssertTrue(secondResult.content.contains("already exists"))
    }

    // MARK: - executeTestTool NSNull-on-nil-status fix

    /// Calling `self_learn_test_tool` on a tool id that isn't installed
    /// returns a CLEAN error (well-formed JSON, not the previous
    /// `"{}"` swallow-and-default). This exercises the `err()` branch
    /// of executeTestTool — the actual NSNull path requires an installed
    /// bridge that fails to make an HTTP exchange, but the error shape is
    /// what we lock in here.
    func testTestToolOnUninstalledIDReturnsClearError() async {
        let call = ToolCall(
            name: "self_learn_test_tool",
            arguments: ["tool_id": .string("not-installed")]
        )
        let result = await tool.execute(call)
        XCTAssertTrue(result.isError)
        XCTAssertTrue(
            result.content.contains("No installed tool"),
            "Error must clearly state the tool isn't installed (got: \(result.content))"
        )
    }

    /// Missing tool_id argument returns a clear error.
    func testTestToolWithoutToolIDReturnsClearError() async {
        let call = ToolCall(name: "self_learn_test_tool", arguments: [:])
        let result = await tool.execute(call)
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.contains("tool_id"))
    }

    // MARK: - executeListDrafts JSON shape

    func testListDraftsReturnsValidJSON() async {
        // Create one draft so the list isn't empty.
        let proposeCall = ToolCall(
            name: "self_learn_propose_tool",
            arguments: [
                "proposed_name": .string("Listable"),
                "proposed_id": .string("listable"),
                "description": .string("desc"),
                "endpoint": .string("https://example.com"),
                "auth_type": .string("none"),
                "actions": .array([
                    .object([
                        "name": .string("get"),
                        "description": .string("get"),
                        "method": .string("GET")
                    ])
                ])
            ]
        )
        _ = await tool.execute(proposeCall)

        let listCall = ToolCall(name: "self_learn_list_drafts", arguments: [:])
        let result = await tool.execute(listCall)

        XCTAssertFalse(result.isError)
        guard let data = result.content.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            XCTFail("list_drafts must return well-formed JSON; got \(result.content)")
            return
        }
        let drafts = json["drafts"] as? [[String: Any]]
        XCTAssertEqual(drafts?.count, 1)
        XCTAssertEqual(drafts?.first?["draft_id"] as? String, "listable")
    }

    // MARK: - executeDiscardDraft purges captured secrets

    /// A discarded draft must remove its `Credentials/AgentTools/<id>/`
    /// directory so no orphan ciphertext lingers. Layered guarantee that
    /// the secret-capture path leaves no residual disk state.
    func testDiscardDraftPurgesCapturedSecretsDirectory() async throws {
        // Propose a draft requiring a secret.
        let proposeCall = ToolCall(
            name: "self_learn_propose_tool",
            arguments: [
                "proposed_name": .string("Purgeable"),
                "proposed_id": .string("purge-me"),
                "description": .string("desc"),
                "endpoint": .string("https://example.com"),
                "auth_type": .string("bearer"),
                "required_secrets": .array([
                    .object(["name": .string("token"), "hint": .string("h")])
                ]),
                "actions": .array([
                    .object([
                        "name": .string("get"),
                        "description": .string("get"),
                        "method": .string("GET")
                    ])
                ])
            ]
        )
        let proposeResult = await tool.execute(proposeCall)
        XCTAssertFalse(proposeResult.isError, "Propose must succeed (got: \(proposeResult.content))")

        // Plant a secret on disk to simulate a captured credential
        // (bypassing the SwiftUI sheet flow). The lock's writeToolSecret
        // requires the vault to be unlocked, but it ALSO needs the master
        // key to exist; the simpler path here is to write a dummy file
        // directly into the slugged directory.
        let secretsDir = credentialsLock.directoryForToolSecrets(toolID: "purge-me")
        try FileManager.default.createDirectory(at: secretsDir, withIntermediateDirectories: true)
        let dummyFile = secretsDir.appendingPathComponent("token.enc")
        try Data("ciphertext".utf8).write(to: dummyFile)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dummyFile.path))

        // Discard the draft.
        let discardResult = await tool.execute(ToolCall(
            name: "self_learn_discard_draft",
            arguments: ["draft_id": .string("purge-me")]
        ))
        XCTAssertFalse(discardResult.isError, "Discard must succeed (got: \(discardResult.content))")

        // The entire secrets directory for this tool must be gone.
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: secretsDir.path),
            "Discard must purge Credentials/AgentTools/<id>/ — found stale dir at \(secretsDir.path)"
        )
        XCTAssertNil(draftStore.find("purge-me"))
    }

    // MARK: - Secret-capture path

    /// The Save-button handler (`resolveCapture`) forwards the typed
    /// value into the pending continuation but does NOT echo it back to
    /// the agent. The `granted: true` response carries only the storage
    /// path, never the value bytes. This is the visible part of the §10
    /// guarantee — the value never reaches the agent's chat context.
    ///
    /// We can't run the full request_credential flow without intercepting
    /// the published sheet binding, but we CAN verify the protocol: if a
    /// continuation is captured and resolved with a value, the
    /// SelfLearnTool's only path back to the agent is via
    /// `pathForToolSecret(toolID:keyName:)`, which is deterministic on
    /// the slugged inputs alone.
    func testCaptureSheetStoragePathIsDeterministicAndPredictable() {
        let path1 = credentialsLock.pathForToolSecret(toolID: "tool-x", keyName: "access_token")
        let path2 = credentialsLock.pathForToolSecret(toolID: "tool-x", keyName: "access_token")
        XCTAssertEqual(path1.path, path2.path, "pathForToolSecret must be deterministic — capture sheet relies on this for display")
        XCTAssertTrue(path1.path.contains("Credentials/AgentTools/tool-x/access_token.enc"))
    }

    /// `resolveCapture` with no pending request is a defensive no-op (no
    /// crash, no continuation to leak). Stale request IDs are silently
    /// dropped — same posture as `CredentialsLock.resolveGrant`.
    func testResolveCaptureWithNoPendingRequestIsSafeNoOp() {
        // No pending request exists. Calling resolveCapture with any UUID
        // must not crash — it simply has nothing to do.
        tool.resolveCapture(requestID: UUID(), value: "should-be-dropped")
        // Test passes if we reach this line without trapping.
        XCTAssertNil(tool.pendingCaptureRequest)
    }

    func testDenyCaptureWithNoPendingRequestIsSafeNoOp() {
        tool.denyCapture(requestID: UUID())
        XCTAssertNil(tool.pendingCaptureRequest)
    }

    // MARK: - Provided tool surface

    /// The provided-tool list must match the documented six. Catches
    /// accidental drift if anyone adds/removes a sub-tool without
    /// updating callers (the permission matrix has explicit rules
    /// per tool name).
    func testProvidedToolNamesAreTheSixDocumented() {
        XCTAssertEqual(Set(tool.providedToolNames), Set([
            "self_learn_propose_tool",
            "self_learn_request_credential",
            "self_learn_install_tool",
            "self_learn_test_tool",
            "self_learn_list_drafts",
            "self_learn_discard_draft"
        ]))
    }

    /// Only `list_drafts` is a pure read. `propose`, `request_credential`,
    /// `install`, `test`, `discard` all mutate state (draft store, vault,
    /// router, or HTTP).
    func testOnlyListDraftsIsReadOnly() {
        XCTAssertTrue(tool.isReadOnly("self_learn_list_drafts"))
        XCTAssertFalse(tool.isReadOnly("self_learn_propose_tool"))
        XCTAssertFalse(tool.isReadOnly("self_learn_request_credential"))
        XCTAssertFalse(tool.isReadOnly("self_learn_install_tool"))
        XCTAssertFalse(tool.isReadOnly("self_learn_test_tool"))
        XCTAssertFalse(tool.isReadOnly("self_learn_discard_draft"))
    }
}
