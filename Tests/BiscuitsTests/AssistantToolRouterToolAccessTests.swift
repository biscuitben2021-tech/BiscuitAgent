import XCTest
@testable import Biscuits

@MainActor
final class AssistantToolRouterToolAccessTests: XCTestCase {
    private var tempDir: URL!
    private var settingsStore: BiscuitsSettingsStore!
    private var router: AssistantToolRouter!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        settingsStore = BiscuitsSettingsStore(baseDirectory: tempDir)
        settingsStore.settings.enabledAppIDs = ["browser", "mcp_connections"]
        router = AssistantToolRouter(settingsStore: settingsStore)
    }

    override func tearDown() async throws {
        router = nil
        settingsStore = nil
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    func testBrowserFetchAndExtractLinksAreAlwaysAvailableForWebGathering() {
        router.register(FakeBrowserProvider())

        let names = openAINames(router.relevantToolDefinitions(
            for: "fetch https://example.com and extract links from the page",
            format: .openAI
        ))

        XCTAssertTrue(names.contains("browser_fetch"))
        XCTAssertTrue(names.contains("browser_extract_links"))
        XCTAssertTrue(names.contains("browser_search"))
    }

    func testGenericMCPFallbackToolsAreCoreTools() {
        router.register(FakeMCPConnectionProvider())

        let names = openAINames(router.relevantToolDefinitions(
            for: "please help me with this task",
            format: .openAI
        ))

        XCTAssertTrue(names.contains("list_mcp_connections"))
        XCTAssertTrue(names.contains("describe_mcp_tool"))
        XCTAssertTrue(names.contains("call_mcp_tool"))
    }

    func testPluginToolsAreIncludedWhenTheUserNamesTheBundledPlugin() {
        let bridge = PluginToolBridge(
            pluginID: "web-research-mcp",
            pluginName: "Web Research",
            tools: [
                MCPToolDef(name: "web_fetch", description: "Fetch a web page", inputSchema: nil),
                MCPToolDef(name: "web_search", description: "Search the web", inputSchema: nil)
            ],
            executor: PluginExecutor()
        )
        router.register(bridge)

        let names = openAINames(router.relevantToolDefinitions(
            for: "use the web research mcp to fetch the source",
            format: .openAI
        ))

        XCTAssertTrue(names.contains("mcp__web-research-mcp__web_fetch"))
        XCTAssertTrue(names.contains("mcp__web-research-mcp__web_search"))
    }

    private func openAINames(_ defs: [[String: Any]]) -> Set<String> {
        Set(defs.compactMap { ($0["function"] as? [String: Any])?["name"] as? String })
    }
}

@MainActor
private final class FakeBrowserProvider: VMAppToolProvider {
    let appID = "browser"
    let providedToolNames = ["browser_navigate", "browser_search", "browser_read_page", "browser_extract_links", "browser_fetch"]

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

@MainActor
private final class FakeMCPConnectionProvider: VMAppToolProvider {
    let appID = "mcp_connections"
    let providedToolNames = ["request_mcp_connection", "list_mcp_connections", "describe_mcp_tool", "call_mcp_tool"]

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
    func isReadOnly(_ toolName: String) -> Bool {
        toolName == "list_mcp_connections" || toolName == "describe_mcp_tool"
    }
}
