import XCTest
@testable import Biscuits

/// Tests for `ModelRequestBuilder` — the pure-input HTTP request shaping
/// layer. These tests construct settings + message lists in memory
/// (no network, no real LLM) and assert that:
///   - The OpenAI / Anthropic request envelopes match each provider's
///     spec (URL, headers, body keys).
///   - Tool catalogs are attached when present; the LAST tool entry
///     in the Anthropic body carries `cache_control: ephemeral` so the
///     tool catalog lives inside the cached prefix.
///   - The Anthropic system content array's last static block has
///     `cache_control` set (via the SystemPromptBlocks pipeline) when
///     passed through `systemContent:`.
///   - `buildOpenAIMessages` flattens tool roles to `tool_call_id` +
///     `content`; `buildAnthropicMessages` batches tool_result blocks
///     into a single user message.
@MainActor
final class ModelRequestBuilderShapeTests: XCTestCase {

    // MARK: - buildOpenAIMessages

    func testOpenAIMessageFormatsUserAssistantAndToolRoles() {
        let msgs: [AssistantMessage] = [
            AssistantMessage(role: .user, text: "hello"),
            AssistantMessage(
                role: .assistant,
                text: "running tool",
                toolCalls: [ToolCall(
                    id: "call_1",
                    name: "files_read",
                    arguments: ["path": .string("/home/foo")]
                )]
            ),
            AssistantMessage(
                role: .tool,
                text: "",
                toolResult: ToolResultPayload(
                    toolCallID: "call_1",
                    content: "file contents",
                    isError: false
                )
            )
        ]
        let out = ModelRequestBuilder.buildOpenAIMessages(msgs)
        XCTAssertEqual(out.count, 3)

        XCTAssertEqual(out[0]["role"] as? String, "user")
        XCTAssertEqual(out[0]["content"] as? String, "hello")

        XCTAssertEqual(out[1]["role"] as? String, "assistant")
        XCTAssertEqual(out[1]["content"] as? String, "running tool")
        let tc = out[1]["tool_calls"] as? [[String: Any]]
        XCTAssertEqual(tc?.count, 1)
        XCTAssertEqual(tc?.first?["id"] as? String, "call_1")
        XCTAssertEqual(tc?.first?["type"] as? String, "function")
        let fn = tc?.first?["function"] as? [String: Any]
        XCTAssertEqual(fn?["name"] as? String, "files_read")

        XCTAssertEqual(out[2]["role"] as? String, "tool")
        XCTAssertEqual(out[2]["tool_call_id"] as? String, "call_1")
        XCTAssertEqual(out[2]["content"] as? String, "file contents")
    }

    func testOpenAIMessagesSynthesizesMissingParallelToolResult() {
        let msgs: [AssistantMessage] = [
            AssistantMessage(role: .user, text: "do two reads"),
            AssistantMessage(
                role: .assistant,
                text: "",
                toolCalls: [
                    ToolCall(id: "call_1", name: "files_read", arguments: ["path": .string("a.txt")]),
                    ToolCall(id: "call_2", name: "files_read", arguments: ["path": .string("b.txt")])
                ]
            ),
            AssistantMessage(
                role: .tool,
                text: "",
                toolResult: ToolResultPayload(toolCallID: "call_1", content: "a")
            ),
            AssistantMessage(role: .user, text: "continue")
        ]

        let out = ModelRequestBuilder.buildOpenAIMessages(msgs)

        XCTAssertEqual(out.count, 5)
        XCTAssertEqual(out[1]["role"] as? String, "assistant")
        XCTAssertEqual((out[1]["tool_calls"] as? [[String: Any]])?.count, 2)
        XCTAssertEqual(out[2]["role"] as? String, "tool")
        XCTAssertEqual(out[2]["tool_call_id"] as? String, "call_1")
        XCTAssertEqual(out[3]["role"] as? String, "tool")
        XCTAssertEqual(out[3]["tool_call_id"] as? String, "call_2")
        XCTAssertTrue((out[3]["content"] as? String)?.contains("Tool result unavailable") == true)
        XCTAssertEqual(out[4]["role"] as? String, "user")
    }

    func testOpenAIMessagesDropsOrphanToolResult() {
        let msgs: [AssistantMessage] = [
            AssistantMessage(
                role: .tool,
                text: "",
                toolResult: ToolResultPayload(toolCallID: "missing_parent", content: "orphan")
            ),
            AssistantMessage(role: .user, text: "hello")
        ]

        let out = ModelRequestBuilder.buildOpenAIMessages(msgs)

        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(out[0]["role"] as? String, "user")
        XCTAssertEqual(out[0]["content"] as? String, "hello")
    }

    func testOpenAIMessagesOmitReasoningContentWhenPresent() {
        let msg = AssistantMessage(
            role: .assistant,
            text: "answer",
            reasoningContent: "internal CoT trace"
        )
        let out = ModelRequestBuilder.buildOpenAIMessages([msg])
        XCTAssertNil(
            out[0]["reasoning_content"],
            "OpenAI-compatible chat requests must not echo provider reasoning traces back into later turns."
        )
    }

    func testOpenAIMessagesOmitsSystemRole() {
        let out = ModelRequestBuilder.buildOpenAIMessages([
            AssistantMessage(role: .system, text: "system instruction"),
            AssistantMessage(role: .user, text: "hi")
        ])
        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(out[0]["role"] as? String, "user")
    }

    // MARK: - buildAnthropicMessages

    func testAnthropicMessagesEmitTypedContentBlocks() {
        let msgs: [AssistantMessage] = [
            AssistantMessage(role: .user, text: "request"),
            AssistantMessage(
                role: .assistant,
                text: "thinking",
                toolCalls: [ToolCall(
                    id: "toolu_1",
                    name: "files_read",
                    arguments: ["path": .string("/x")]
                )]
            ),
            AssistantMessage(
                role: .tool, text: "",
                toolResult: ToolResultPayload(
                    toolCallID: "toolu_1",
                    content: "result-body",
                    isError: false
                )
            )
        ]
        let out = ModelRequestBuilder.buildAnthropicMessages(msgs)
        // user, assistant (text + tool_use blocks), user (tool_result).
        XCTAssertEqual(out.count, 3)
        XCTAssertEqual(out[0]["role"] as? String, "user")

        let assistantBlocks = out[1]["content"] as? [[String: Any]]
        XCTAssertEqual(assistantBlocks?.count, 2)
        XCTAssertEqual(assistantBlocks?[0]["type"] as? String, "text")
        XCTAssertEqual(assistantBlocks?[0]["text"] as? String, "thinking")
        XCTAssertEqual(assistantBlocks?[1]["type"] as? String, "tool_use")
        XCTAssertEqual(assistantBlocks?[1]["id"] as? String, "toolu_1")

        XCTAssertEqual(out[2]["role"] as? String, "user")
        let toolResultBlocks = out[2]["content"] as? [[String: Any]]
        XCTAssertEqual(toolResultBlocks?.first?["type"] as? String, "tool_result")
        XCTAssertEqual(toolResultBlocks?.first?["tool_use_id"] as? String, "toolu_1")
        XCTAssertEqual(toolResultBlocks?.first?["content"] as? String, "result-body")
    }

    func testAnthropicMessagesBatchConsecutiveToolResultsIntoOneUserMessage() {
        let msgs: [AssistantMessage] = [
            AssistantMessage(role: .assistant, text: "",
                toolCalls: [
                    ToolCall(id: "t1", name: "a", arguments: [:]),
                    ToolCall(id: "t2", name: "b", arguments: [:])
                ]),
            AssistantMessage(role: .tool, text: "",
                toolResult: ToolResultPayload(toolCallID: "t1", content: "r1")),
            AssistantMessage(role: .tool, text: "",
                toolResult: ToolResultPayload(toolCallID: "t2", content: "r2"))
        ]
        let out = ModelRequestBuilder.buildAnthropicMessages(msgs)
        // assistant message + ONE batched user message with two tool_result blocks.
        XCTAssertEqual(out.count, 2)
        let blocks = out[1]["content"] as? [[String: Any]]
        XCTAssertEqual(blocks?.count, 2)
        XCTAssertEqual(blocks?[0]["tool_use_id"] as? String, "t1")
        XCTAssertEqual(blocks?[1]["tool_use_id"] as? String, "t2")
    }

    // MARK: - buildOpenAIRequest

    func testOpenAIRequestSetsBearerAuthAndJsonBody() throws {
        var settings = BiscuitsSettings()
        settings.modelProvider = .openAI
        settings.apiBaseURL = "https://api.example.com"
        settings.modelName = "gpt-test"
        settings.maxTokensPerMessage = 2048

        let req = try ModelRequestBuilder.buildOpenAIRequest(
            messages: [["role": "user", "content": "hi"]],
            tools: [],
            settings: settings,
            system: "system instructions",
            credential: "sk-test",
            stream: false
        )
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.url?.absoluteString,
                       "https://api.example.com/v1/chat/completions")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"),
                       "application/json")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"),
                       "Bearer sk-test")

        let body = try XCTUnwrap(req.httpBody)
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: body) as? [String: Any]
        )
        // System role must be prepended to the messages array.
        let msgs = json["messages"] as? [[String: Any]]
        XCTAssertEqual(msgs?.count, 2)
        XCTAssertEqual(msgs?.first?["role"] as? String, "system")
        XCTAssertEqual(msgs?.first?["content"] as? String, "system instructions")
        // No tools key when tools is empty.
        XCTAssertNil(json["tools"])
    }

    func testOpenAIRequestEnablesStreamingWhenRequested() throws {
        var settings = BiscuitsSettings()
        settings.modelProvider = .openAI
        settings.apiBaseURL = "https://api.example.com"
        settings.modelName = "gpt-test"

        let req = try ModelRequestBuilder.buildOpenAIRequest(
            messages: [], tools: [],
            settings: settings,
            system: "", credential: "k",
            stream: true
        )
        let json = try XCTUnwrap(JSONSerialization.jsonObject(
            with: try XCTUnwrap(req.httpBody)
        ) as? [String: Any])
        XCTAssertEqual(json["stream"] as? Bool, true)
        let options = json["stream_options"] as? [String: Any]
        XCTAssertEqual(options?["include_usage"] as? Bool, true)
    }

    func testOpenAIRequestUsesProviderDefaultWhenBaseURLIsEmpty() throws {
        var settings = BiscuitsSettings()
        settings.modelProvider = .openAI
        settings.apiBaseURL = ""
        settings.modelName = "gpt-test"

        let req = try ModelRequestBuilder.buildOpenAIRequest(
            messages: [], tools: [],
            settings: settings, system: "", credential: "k"
        )

        XCTAssertEqual(req.url?.absoluteString, "https://api.openai.com/v1/chat/completions")
    }

    // MARK: - buildAnthropicRequest

    func testAnthropicRequestEmbedsRequiredHeadersAndPath() throws {
        var settings = BiscuitsSettings()
        settings.modelProvider = .anthropic
        settings.apiBaseURL = "https://api.anthropic.com"
        settings.modelName = "claude-test"
        settings.maxTokensPerMessage = 4096

        let req = try ModelRequestBuilder.buildAnthropicRequest(
            messages: [["role": "user", "content": "hi"]],
            tools: [],
            settings: settings,
            system: "sys",
            credential: "sk-ant-test",
            stream: false
        )
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.url?.absoluteString,
                       "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(req.value(forHTTPHeaderField: "x-api-key"),
                       "sk-ant-test")
        XCTAssertEqual(req.value(forHTTPHeaderField: "anthropic-version"),
                       "2023-06-01")
        XCTAssertEqual(req.value(forHTTPHeaderField: "anthropic-beta"),
                       "prompt-caching-2024-07-31")
    }

    func testAnthropicRequestMarksLastToolWithCacheControl() throws {
        var settings = BiscuitsSettings()
        settings.modelProvider = .anthropic
        settings.apiBaseURL = "https://api.anthropic.com"
        settings.modelName = "claude-test"

        let toolDefs: [[String: Any]] = [
            ["name": "files_read", "description": "read",
             "input_schema": ["type": "object", "properties": [:]]],
            ["name": "files_write", "description": "write",
             "input_schema": ["type": "object", "properties": [:]]]
        ]
        let req = try ModelRequestBuilder.buildAnthropicRequest(
            messages: [],
            tools: toolDefs,
            settings: settings,
            system: "sys", credential: "k", stream: false
        )
        let json = try XCTUnwrap(JSONSerialization.jsonObject(
            with: try XCTUnwrap(req.httpBody)
        ) as? [String: Any])
        let tools = try XCTUnwrap(json["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.count, 2)
        XCTAssertNil(tools[0]["cache_control"],
            "only the LAST tool in the catalog carries cache_control")
        let lastCache = tools[1]["cache_control"] as? [String: Any]
        XCTAssertEqual(lastCache?["type"] as? String, "ephemeral",
            "the cache breakpoint extends through the tool catalog so the prefix is cached")
    }

    func testAnthropicRequestPassesSystemContentArrayWhenProvided() throws {
        var settings = BiscuitsSettings()
        settings.modelProvider = .anthropic
        settings.apiBaseURL = "https://api.anthropic.com"
        settings.modelName = "claude-test"

        let systemContent: [[String: Any]] = [
            ["type": "text", "text": "base"],
            ["type": "text", "text": "persona",
             "cache_control": ["type": "ephemeral"]]
        ]
        let req = try ModelRequestBuilder.buildAnthropicRequest(
            messages: [],
            tools: [],
            settings: settings,
            system: "ignored",
            credential: "k",
            stream: false,
            systemContent: systemContent
        )
        let json = try XCTUnwrap(JSONSerialization.jsonObject(
            with: try XCTUnwrap(req.httpBody)
        ) as? [String: Any])
        let system = try XCTUnwrap(json["system"] as? [[String: Any]])
        XCTAssertEqual(system.count, 2)
        XCTAssertEqual(system[0]["text"] as? String, "base")
        XCTAssertEqual(system[1]["text"] as? String, "persona")
        XCTAssertNotNil(system[1]["cache_control"],
            "structured systemContent must replace the flat string so cache markers flow through")
    }
}
