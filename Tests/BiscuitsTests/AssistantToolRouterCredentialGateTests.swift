import XCTest
@testable import Biscuits

/// Tests for the credentials/history tool-catalog gate in
/// `AssistantToolRouter`. These cover the root-cause fix for the blank-pane
/// regression: `credentials_*` and `history_read` MUST NOT appear in the
/// unconditional tool catalog — they're keyword-gated so Claude does not
/// speculatively fire them and trigger the credentials unlock scrim.
@MainActor
final class AssistantToolRouterCredentialGateTests: XCTestCase {

    private var tempDir: URL!
    private var settingsStore: BiscuitsSettingsStore!
    private var router: AssistantToolRouter!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir,
                                                withIntermediateDirectories: true)
        settingsStore = BiscuitsSettingsStore(baseDirectory: tempDir)
        // The credentials provider is app-gated (not AgentToolProvider), so
        // it has to be enabled in settings for its tools to reach the
        // catalog at all. Without this line every credentials_* tool would
        // be filtered as "app not enabled" and we couldn't distinguish that
        // from the gate we're actually testing.
        settingsStore.settings.enabledAppIDs = ["credentials", "files", "web_search_app"]
        router = AssistantToolRouter(settingsStore: settingsStore)
        router.register(FakeCredentialsProvider())
        router.register(FakeMiscProvider())
    }

    override func tearDown() async throws {
        router = nil
        settingsStore = nil
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    // MARK: - Catalog gate: credentials / history excluded

    func testAllToolDefinitionsAnthropicExcludesCredentialTools() {
        let defs = router.allToolDefinitions(format: .anthropic)
        let names = defs.compactMap { $0["name"] as? String }
        for name in names {
            XCTAssertFalse(name.hasPrefix("credentials_"),
                           "credentials_* leaked into default catalog: \(name)")
            XCTAssertNotEqual(name, "history_read",
                              "history_read leaked into default catalog")
        }
        // Sanity: the non-credential providers ARE present so the test
        // isn't trivially passing on an empty catalog.
        XCTAssertTrue(names.contains("files_read") || names.contains("web_search"),
                      "expected non-credential tools to remain in catalog")
    }

    func testAllToolDefinitionsOpenAIExcludesCredentialTools() {
        let defs = router.allToolDefinitions(format: .openAI)
        // OpenAI format nests the name under `function.name`.
        let names = defs.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
        for name in names {
            XCTAssertFalse(name.hasPrefix("credentials_"),
                           "credentials_* leaked into default OpenAI catalog: \(name)")
            XCTAssertNotEqual(name, "history_read",
                              "history_read leaked into default OpenAI catalog")
        }
    }

    // MARK: - Intent keyword detection

    func testMessageHasCredentialIntentFalseOnSmallTalk() {
        XCTAssertFalse(router.messageHasCredentialIntent("hi there"))
        XCTAssertFalse(router.messageHasCredentialIntent("what's the weather?"))
    }

    func testMessageHasCredentialIntentTrueOnUnlock() {
        XCTAssertTrue(router.messageHasCredentialIntent("unlock my api key"))
    }

    func testMessageHasCredentialIntentTrueOnHistoryPhrase() {
        XCTAssertTrue(router.messageHasCredentialIntent("show me past chat"))
    }

    // MARK: - credentialToolDefinitions surfaces the gated 5

    func testCredentialToolDefinitionsReturnsExactlyFive() {
        let defs = router.credentialToolDefinitions(format: .anthropic)
        let names = Set(defs.compactMap { $0["name"] as? String })
        XCTAssertEqual(names, [
            "credentials_list", "credentials_read", "credentials_write",
            "credentials_delete", "history_read",
        ])
    }

    // MARK: - Keyword-gated relevant tools

    func testRelevantToolDefinitionsIncludesCredentialsOnIntent() {
        let defs = router.relevantToolDefinitions(
            for: "what's my password",
            format: .anthropic
        )
        let names = Set(defs.compactMap { $0["name"] as? String })
        // The keyword-gated path must include the credentials tools
        // because the message mentions "password".
        XCTAssertTrue(names.contains("credentials_read") || names.contains("credentials_list"),
                      "keyword-gated path must include credentials tools, got: \(names)")
    }
}

// MARK: - Fakes
//
// Minimal VMAppToolProvider implementations so the router has something to
// register. They must not contain any I/O or lock behaviour — we only care
// about the definition routing.

@MainActor
private final class FakeCredentialsProvider: VMAppToolProvider {
    let appID = "credentials"
    let providedToolNames = [
        "credentials_list", "credentials_read", "credentials_write",
        "credentials_delete", "history_read",
    ]
    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return providedToolNames.map {
            h.tool(name: $0, description: "test", schema: h.schema(properties: [:]), format: format)
        }
    }
    func execute(_ call: ToolCall) async -> ToolResultPayload {
        ToolResultPayload(toolCallID: call.id, content: "ok")
    }
    func describeToolCall(_ call: ToolCall) -> String { call.name }
    func isReadOnly(_ toolName: String) -> Bool { toolName == "credentials_list" }
}

@MainActor
private final class FakeMiscProvider: VMAppToolProvider {
    let appID = "files"
    let providedToolNames = ["files_read", "web_search"]
    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return providedToolNames.map {
            h.tool(name: $0, description: "test", schema: h.schema(properties: [:]), format: format)
        }
    }
    func execute(_ call: ToolCall) async -> ToolResultPayload {
        ToolResultPayload(toolCallID: call.id, content: "ok")
    }
    func describeToolCall(_ call: ToolCall) -> String { call.name }
    func isReadOnly(_ toolName: String) -> Bool { true }
}
