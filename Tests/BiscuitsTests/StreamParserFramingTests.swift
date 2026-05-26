import XCTest
@testable import Biscuits

/// Tests for `StreamParser` — the SSE framing layer that interprets the
/// JSON event payloads streamed by Anthropic, OpenAI, and Google.
///
/// Focus areas:
///   - Anthropic SSE flow: `message_start` → `content_block_start`
///     (tool_use) → `input_json_delta` (incremental args) →
///     `content_block_stop` (finalize).
///   - OpenAI SSE flow: `delta.content` text accumulation,
///     `delta.tool_calls` incremental id/name/args merge (the recent
///     fix that initializes-if-absent / merges-otherwise to defend
///     against re-sent `id` chunks).
///   - Overflow defense: `maxToolArgsBytes` cap drops the partial
///     block instead of OOMing the app.
final class StreamParserFramingTests: XCTestCase {

    // MARK: - Anthropic SSE

    func testAnthropicSSETextDeltaAppendsAndCountsChunks() async throws {
        var text = ""
        var toolCalls: [ToolCall] = []
        var partial: [Int: (id: String, name: String, args: String)] = [:]
        var metrics = StreamingMetrics()
        var observedDeltas: [String] = []

        let event: [String: Any] = [
            "type": "content_block_delta",
            "index": 0,
            "delta": ["type": "text_delta", "text": "Hello "]
        ]
        try await StreamParser.parseAnthropicSSE(
            event,
            text: &text,
            toolCalls: &toolCalls,
            partialBlocks: &partial,
            metrics: &metrics,
            onTextDelta: { observedDeltas.append($0) },
            onToolReady: { _ in },
            parseToolArguments: { _, _ in [:] }
        )
        XCTAssertEqual(text, "Hello ")
        XCTAssertEqual(observedDeltas, ["Hello "])
        XCTAssertEqual(metrics.outputChunksSoFar, 1)
        XCTAssertNotNil(metrics.firstTokenTime, "firstTokenTime must be set on first delta")
    }

    func testAnthropicSSEAssemblesToolUseAcrossThreeEvents() async throws {
        var text = ""
        var toolCalls: [ToolCall] = []
        var partial: [Int: (id: String, name: String, args: String)] = [:]
        var metrics = StreamingMetrics()
        var readyCalls: [ToolCall] = []

        // 1. content_block_start: records id + name, starts empty args.
        try await StreamParser.parseAnthropicSSE(
            [
                "type": "content_block_start",
                "index": 1,
                "content_block": [
                    "type": "tool_use",
                    "id": "toolu_abc",
                    "name": "files_read"
                ]
            ],
            text: &text, toolCalls: &toolCalls,
            partialBlocks: &partial, metrics: &metrics,
            onTextDelta: { _ in }, onToolReady: { readyCalls.append($0) },
            parseToolArguments: { _, raw in
                // Identity parser — return the parsed dict if it
                // round-trips through JSON, else empty.
                guard let data = raw.data(using: .utf8),
                      let obj = try? JSONSerialization
                        .jsonObject(with: data) as? [String: Any] else {
                    return [:]
                }
                var out: [String: ToolValue] = [:]
                for (k, v) in obj { out[k] = ToolValue.from(jsonObject: v) }
                return out
            }
        )
        XCTAssertNotNil(partial[1])
        XCTAssertTrue(toolCalls.isEmpty)

        // 2. input_json_delta: append `{"path":`
        try await StreamParser.parseAnthropicSSE(
            [
                "type": "content_block_delta",
                "index": 1,
                "delta": ["type": "input_json_delta", "partial_json": "{\"path\":"]
            ],
            text: &text, toolCalls: &toolCalls,
            partialBlocks: &partial, metrics: &metrics,
            onTextDelta: { _ in }, onToolReady: { readyCalls.append($0) },
            parseToolArguments: { _, _ in [:] }
        )
        // 3. input_json_delta: append `"/home/foo"}`
        try await StreamParser.parseAnthropicSSE(
            [
                "type": "content_block_delta",
                "index": 1,
                "delta": ["type": "input_json_delta", "partial_json": "\"/home/foo\"}"]
            ],
            text: &text, toolCalls: &toolCalls,
            partialBlocks: &partial, metrics: &metrics,
            onTextDelta: { _ in }, onToolReady: { readyCalls.append($0) },
            parseToolArguments: { _, _ in [:] }
        )
        // 4. content_block_stop: finalize.
        try await StreamParser.parseAnthropicSSE(
            ["type": "content_block_stop", "index": 1],
            text: &text, toolCalls: &toolCalls,
            partialBlocks: &partial, metrics: &metrics,
            onTextDelta: { _ in }, onToolReady: { readyCalls.append($0) },
            parseToolArguments: { name, raw in
                XCTAssertEqual(name, "files_read")
                XCTAssertEqual(raw, "{\"path\":\"/home/foo\"}",
                    "the assembler must have concatenated both partial chunks before calling the parser")
                return ["path": .string("/home/foo")]
            }
        )
        XCTAssertEqual(toolCalls.count, 1)
        XCTAssertEqual(toolCalls.first?.name, "files_read")
        XCTAssertEqual(toolCalls.first?.id, "toolu_abc")
        XCTAssertEqual(toolCalls.first?.arguments["path"]?.stringValue, "/home/foo")
        XCTAssertEqual(readyCalls.count, 1, "onToolReady must fire exactly once")
        XCTAssertNil(partial[1], "partial block must be cleared on stop")
    }

    func testAnthropicSSEMessageStartCapturesTokenUsage() async throws {
        var text = ""
        var toolCalls: [ToolCall] = []
        var partial: [Int: (id: String, name: String, args: String)] = [:]
        var metrics = StreamingMetrics()

        try await StreamParser.parseAnthropicSSE(
            [
                "type": "message_start",
                "message": [
                    "usage": [
                        "input_tokens": 1234,
                        "cache_creation_input_tokens": 50,
                        "cache_read_input_tokens": 800
                    ]
                ]
            ],
            text: &text, toolCalls: &toolCalls,
            partialBlocks: &partial, metrics: &metrics,
            onTextDelta: { _ in }, onToolReady: { _ in },
            parseToolArguments: { _, _ in [:] }
        )
        XCTAssertEqual(metrics.inputTokens, 1234)
        XCTAssertEqual(metrics.cacheCreationInputTokens, 50)
        XCTAssertEqual(metrics.cacheReadInputTokens, 800)
    }

    func testAnthropicSSEOverflowDropsTheBlock() async throws {
        var text = ""
        var toolCalls: [ToolCall] = []
        var partial: [Int: (id: String, name: String, args: String)] = [:]
        var metrics = StreamingMetrics()

        // Start a tool_use block.
        try await StreamParser.parseAnthropicSSE(
            [
                "type": "content_block_start",
                "index": 0,
                "content_block": [
                    "type": "tool_use",
                    "id": "toolu_overflow",
                    "name": "files_write"
                ]
            ],
            text: &text, toolCalls: &toolCalls,
            partialBlocks: &partial, metrics: &metrics,
            onTextDelta: { _ in }, onToolReady: { _ in },
            parseToolArguments: { _, _ in [:] }
        )
        XCTAssertNotNil(partial[0])

        // Stream a delta larger than the cap. Block must be dropped.
        let oversized = String(repeating: "a",
                               count: StreamParser.maxToolArgsBytes + 16)
        try await StreamParser.parseAnthropicSSE(
            [
                "type": "content_block_delta",
                "index": 0,
                "delta": ["type": "input_json_delta", "partial_json": oversized]
            ],
            text: &text, toolCalls: &toolCalls,
            partialBlocks: &partial, metrics: &metrics,
            onTextDelta: { _ in }, onToolReady: { _ in },
            parseToolArguments: { _, _ in [:] }
        )
        XCTAssertNil(partial[0],
            "overflow must drop the partial block — the cap defends against OOM")
    }

    // MARK: - OpenAI SSE

    func testOpenAISSEAccumulatesTextDelta() {
        var text = ""
        var reasoning = ""
        var partial: [Int: (id: String, name: String, args: String)] = [:]
        var metrics = StreamingMetrics()
        var observed: [String] = []

        StreamParser.parseOpenAISSE(
            [
                "choices": [[
                    "delta": ["content": "Hello "]
                ]]
            ],
            text: &text,
            reasoningContent: &reasoning,
            partialToolCalls: &partial,
            metrics: &metrics,
            onTextDelta: { observed.append($0) }
        )
        StreamParser.parseOpenAISSE(
            [
                "choices": [[
                    "delta": ["content": "world"]
                ]]
            ],
            text: &text,
            reasoningContent: &reasoning,
            partialToolCalls: &partial,
            metrics: &metrics,
            onTextDelta: { observed.append($0) }
        )
        XCTAssertEqual(text, "Hello world")
        XCTAssertEqual(observed, ["Hello ", "world"])
        XCTAssertEqual(metrics.outputChunksSoFar, 2)
        XCTAssertNotNil(metrics.firstTokenTime)
    }

    func testOpenAISSEMergesToolCallIdAndArgsAcrossChunks() {
        var text = ""
        var reasoning = ""
        var partial: [Int: (id: String, name: String, args: String)] = [:]
        var metrics = StreamingMetrics()

        // Chunk 1: id + name + first arg slice. Initialize-if-absent.
        StreamParser.parseOpenAISSE(
            [
                "choices": [[
                    "delta": ["tool_calls": [[
                        "index": 0,
                        "id": "call_x",
                        "function": [
                            "name": "files_read",
                            "arguments": "{\"path\":"
                        ]
                    ]]]
                ]]
            ],
            text: &text,
            reasoningContent: &reasoning,
            partialToolCalls: &partial,
            metrics: &metrics,
            onTextDelta: { _ in }
        )
        XCTAssertEqual(partial[0]?.id, "call_x")
        XCTAssertEqual(partial[0]?.name, "files_read")
        XCTAssertEqual(partial[0]?.args, "{\"path\":")

        // Chunk 2: re-sends id (the recent fix's offender). Must NOT
        // wipe the accumulated args.
        StreamParser.parseOpenAISSE(
            [
                "choices": [[
                    "delta": ["tool_calls": [[
                        "index": 0,
                        "id": "call_x",
                        "function": [
                            "arguments": "\"/home/foo\"}"
                        ]
                    ]]]
                ]]
            ],
            text: &text,
            reasoningContent: &reasoning,
            partialToolCalls: &partial,
            metrics: &metrics,
            onTextDelta: { _ in }
        )
        // The fix: re-sent id is a no-op merge; args concatenate.
        XCTAssertEqual(partial[0]?.id, "call_x",
            "id must remain stable on a re-send")
        XCTAssertEqual(partial[0]?.args, "{\"path\":\"/home/foo\"}",
            "args from earlier chunks must NOT be wiped by a re-sent id chunk")
    }

    func testOpenAISSECapturesReasoningContentSeparately() {
        var text = ""
        var reasoning = ""
        var partial: [Int: (id: String, name: String, args: String)] = [:]
        var metrics = StreamingMetrics()
        var observed: [String] = []

        StreamParser.parseOpenAISSE(
            [
                "choices": [[
                    "delta": [
                        "reasoning_content": "deepseek thinking trace"
                    ]
                ]]
            ],
            text: &text,
            reasoningContent: &reasoning,
            partialToolCalls: &partial,
            metrics: &metrics,
            onTextDelta: { observed.append($0) }
        )
        // Reasoning content must accumulate without growing the user-
        // facing bubble and without firing onTextDelta.
        XCTAssertEqual(reasoning, "deepseek thinking trace")
        XCTAssertEqual(text, "")
        XCTAssertTrue(observed.isEmpty,
            "reasoning_content must NOT forward to onTextDelta")
    }

    func testOpenAISSEUsageRecordsTokensAndCacheHits() {
        var text = ""
        var reasoning = ""
        var partial: [Int: (id: String, name: String, args: String)] = [:]
        var metrics = StreamingMetrics()

        StreamParser.parseOpenAISSE(
            [
                "usage": [
                    "prompt_tokens": 1000,
                    "completion_tokens": 200,
                    "prompt_tokens_details": [
                        "cached_tokens": 700
                    ]
                ]
            ],
            text: &text,
            reasoningContent: &reasoning,
            partialToolCalls: &partial,
            metrics: &metrics,
            onTextDelta: { _ in }
        )
        XCTAssertEqual(metrics.inputTokens, 1000)
        XCTAssertEqual(metrics.outputTokens, 200)
        XCTAssertEqual(metrics.cacheReadInputTokens, 700)
    }

    // MARK: - Serialize / deserialize round-trip

    func testSerializeDeserializeRoundTripPreservesToolValues() {
        let args: [String: ToolValue] = [
            "path": .string("/home/file.txt"),
            "limit": .number(42),
            "recursive": .boolean(true),
            "tags": .array([.string("a"), .string("b")]),
            "meta": .object(["author": .string("test")])
        ]
        let serialized = StreamParser.serialize(args)
        let restored = StreamParser.deserialize(serialized)
        XCTAssertEqual(restored["path"]?.stringValue, "/home/file.txt")
        XCTAssertEqual(restored["limit"]?.intValue, 42)
        XCTAssertEqual(restored["recursive"]?.boolValue, true)
        XCTAssertEqual(restored["tags"]?.arrayValue?.count, 2)
        XCTAssertEqual(restored["meta"]?.objectValue?["author"]?.stringValue, "test")
    }

    func testDeserializeReturnsEmptyOnInvalidJSON() {
        let restored = StreamParser.deserialize("not valid json")
        XCTAssertTrue(restored.isEmpty)
    }
}
