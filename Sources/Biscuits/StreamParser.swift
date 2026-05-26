import Foundation

// MARK: - StreamParser

/// Centralised parsing logic for SSE (streaming) and non-streaming responses
/// from Anthropic, OpenAI, and Google Gemini APIs.
///
/// All methods are `static` so call-sites in `AssistantService` can migrate
/// incrementally — replace `self.parseAnthropicSSE(...)` with
/// `StreamParser.parseAnthropicSSE(...)` etc. The methods that need to repair
/// tool-call arguments accept a closure instead of depending on
/// `AssistantToolRouter` directly.
enum StreamParser {

    /// Hard cap on accumulated tool-argument JSON per block. A
    /// misbehaving or malicious model endpoint can stream
    /// `input_json_delta` frames forever without an accompanying
    /// `content_block_stop`, OOMing the app. 1 MiB is well above any
    /// legitimate tool invocation and still cheap to drop on overflow.
    static let maxToolArgsBytes: Int = 1 * 1024 * 1024

    // MARK: - Types

    /// Closure signature for tool-argument repair/validation. Matches the
    /// `AssistantToolRouter.parseToolArguments(name:rawJSON:)` entry point so
    /// callers can pass `toolRouter.parseToolArguments` directly.
    typealias ToolArgumentParser = (_ name: String, _ rawJSON: String) async -> [String: ToolValue]

    // MARK: - SSE / Streaming Parsers

    /// Parse an Anthropic SSE event correctly.
    /// Flow: content_block_start (records tool id/name) →
    ///       content_block_delta/input_json_delta (accumulates JSON args) →
    ///       content_block_stop (finalizes the tool call).
    ///
    /// `onTextDelta` is called with each raw text fragment as it arrives so callers
    /// can stream the delta into the UI without diffing the accumulated string.
    /// `onToolReady` fires when a tool_use block has been fully assembled.
    static func parseAnthropicSSE(
        _ json: [String: Any],
        text: inout String,
        toolCalls: inout [ToolCall],
        partialBlocks: inout [Int: (id: String, name: String, args: String)],
        metrics: inout StreamingMetrics,
        onTextDelta: (String) -> Void,
        onToolReady: (ToolCall) -> Void,
        parseToolArguments: ToolArgumentParser
    ) async throws {
        let eventType = json["type"] as? String
        let blockIndex = json["index"] as? Int ?? 0

        // Surface mid-stream `error` events (overloaded_error, rate_limit_error,
        // invalid_request_error, ...). Without this branch the parser silently
        // returned and the user saw an empty bubble or half-formed answer.
        if eventType == "error", let err = json["error"] as? [String: Any] {
            let kind = (err["type"] as? String) ?? "error"
            let msg = (err["message"] as? String) ?? "Unknown Anthropic streaming error"
            throw AssistantServiceError.apiError("Anthropic \(kind): \(msg)")
        }

        // message_start: extract input token count + prompt cache breakdown.
        if eventType == "message_start",
           let message = json["message"] as? [String: Any],
           let usage = message["usage"] as? [String: Any] {
            if let inputTokens = usage["input_tokens"] as? Int {
                metrics.inputTokens = inputTokens
            }
            if let cacheCreation = usage["cache_creation_input_tokens"] as? Int {
                metrics.cacheCreationInputTokens = cacheCreation
            }
            if let cacheRead = usage["cache_read_input_tokens"] as? Int {
                metrics.cacheReadInputTokens = cacheRead
            }
        }

        // message_delta: extract final output token count, stop_reason, and
        // any cache token updates (Anthropic may surface them here too).
        if eventType == "message_delta" {
            if let delta = json["delta"] as? [String: Any],
               let reason = delta["stop_reason"] as? String {
                metrics.stopReason = reason
            }
            if let usage = json["usage"] as? [String: Any] {
                if let outputTokens = usage["output_tokens"] as? Int { metrics.outputTokens = outputTokens }
                if let cacheCreation = usage["cache_creation_input_tokens"] as? Int { metrics.cacheCreationInputTokens = cacheCreation }
                if let cacheRead = usage["cache_read_input_tokens"] as? Int { metrics.cacheReadInputTokens = cacheRead }
            }
        }

        // content_block_start: record tool_use block metadata so we know id + name
        if eventType == "content_block_start",
           let contentBlock = json["content_block"] as? [String: Any],
           contentBlock["type"] as? String == "tool_use",
           let id = contentBlock["id"] as? String,
           let name = contentBlock["name"] as? String {
            partialBlocks[blockIndex] = (id: id, name: name, args: "")
        }

        // content_block_delta: accumulate text deltas or tool input JSON fragments
        if eventType == "content_block_delta",
           let delta = json["delta"] as? [String: Any] {
            if delta["type"] as? String == "text_delta",
               let t = delta["text"] as? String {
                text += t
                // NOTE: This counts SSE text-delta events (chunks), not actual
                // tokens. Each event may contain multiple tokens or partial
                // tokens. The count is an approximation used for progress;
                // accurate token counts come from the message_stop usage block.
                metrics.outputChunksSoFar += 1
                if metrics.firstTokenTime == nil { metrics.firstTokenTime = Date() }
                onTextDelta(t)
            }
            if delta["type"] as? String == "input_json_delta",
               let partial = delta["partial_json"] as? String {
                if var block = partialBlocks[blockIndex] {
                    if block.args.utf8.count + partial.utf8.count > Self.maxToolArgsBytes {
                        // Overflow: drop the block. `content_block_stop`
                        // will find nothing and skip it. Logged via the
                        // router when the empty tool call bubbles up.
                        partialBlocks.removeValue(forKey: blockIndex)
                    } else {
                        block.args.append(partial)
                        partialBlocks[blockIndex] = block
                    }
                }
            }
        }

        // content_block_stop: finalize any accumulated tool_use block for this index.
        // The raw JSON args go through `parseToolArguments` so the
        // self-repair layer can fix malformed payloads from weak local models.
        if eventType == "content_block_stop",
           let block = partialBlocks[blockIndex] {
            let args = await parseToolArguments(block.name, block.args)
            let call = ToolCall(id: block.id, name: block.name, arguments: args)
            toolCalls.append(call)
            partialBlocks.removeValue(forKey: blockIndex)
            onToolReady(call)
        }
    }

    /// Parse an OpenAI SSE chunk. OpenAI sends `choices[0].delta.content` for text
    /// and `choices[0].delta.tool_calls` for tool calls (streamed incrementally).
    /// DeepSeek-Reasoner and other thinking-mode providers also stream
    /// `choices[0].delta.reasoning_content` — accumulated separately into
    /// `reasoningContent` so the next turn can echo it back.
    /// `onTextDelta` is called with the raw fragment from each chunk.
    static func parseOpenAISSE(
        _ json: [String: Any],
        text: inout String,
        reasoningContent: inout String,
        partialToolCalls: inout [Int: (id: String, name: String, args: String)],
        metrics: inout StreamingMetrics,
        onTextDelta: (String) -> Void
    ) {
        // Extract usage from final chunk (requires stream_options.include_usage).
        // OpenAI surfaces automatic prompt-cache hits via prompt_tokens_details.cached_tokens
        // — caching is automatic on the server side, there's nothing to opt into in the
        // request body. We just record what came back.
        if let usage = json["usage"] as? [String: Any] {
            if let prompt = usage["prompt_tokens"] as? Int { metrics.inputTokens = prompt }
            if let completion = usage["completion_tokens"] as? Int { metrics.outputTokens = completion }
            if let details = usage["prompt_tokens_details"] as? [String: Any],
               let cached = details["cached_tokens"] as? Int {
                metrics.cacheReadInputTokens = cached
            }
        }

        guard let choices = json["choices"] as? [[String: Any]],
              let delta = choices.first?["delta"] as? [String: Any] else { return }

        if let content = delta["content"] as? String {
            text += content
            metrics.outputChunksSoFar += 1
            if metrics.firstTokenTime == nil { metrics.firstTokenTime = Date() }
            onTextDelta(content)
        }

        // OpenAI safety refusals stream in `choices[0].delta.refusal` (string)
        // or as `refusal_content` blocks. Capture and surface — without this the
        // user sees an empty response instead of the explanation.
        if let refusal = delta["refusal"] as? String, !refusal.isEmpty {
            metrics.refusalText += refusal
            // Also forward to the text bubble so the user actually sees it.
            text += refusal
            onTextDelta(refusal)
        }

        // Final stop reason on the last chunk (`choices[0].finish_reason`).
        if let finishReason = choices.first?["finish_reason"] as? String {
            metrics.stopReason = finishReason
        }

        // DeepSeek-Reasoner / V3.2-Exp thinking mode: streamed CoT arrives in
        // `delta.reasoning_content`. Accumulate it but DON'T forward to
        // `onTextDelta` — the user-facing bubble shouldn't grow with internal
        // reasoning. We still need the full string so the assistant message
        // round-trips back to the API on the next turn.
        if let reasoning = delta["reasoning_content"] as? String {
            reasoningContent += reasoning
        }

        if let tcs = delta["tool_calls"] as? [[String: Any]] {
            for tc in tcs {
                let index = tc["index"] as? Int ?? 0
                // BUG FIX (OpenAI streaming tool-call spec): the `id` and `name`
                // fields arrive once per index on the first chunk; subsequent
                // chunks reference the tool call by `index` only and carry
                // argument deltas. The old code unconditionally wrote a fresh
                // tuple whenever `id` was present, which wiped any args that
                // had already accumulated. That's a regression if a provider
                // (or a retransmitted chunk, or a weaker model's server path)
                // re-sends `id` on a later chunk — the accumulator loses
                // everything parsed so far and the tool call is emitted with
                // an empty arguments object, silently dropping whatever the
                // model actually generated. Initialize-if-absent, merge-
                // otherwise so a repeat `id` is a no-op and the `name` is
                // only set if we don't already have one.
                let fn = tc["function"] as? [String: Any]
                if partialToolCalls[index] == nil {
                    let id = tc["id"] as? String ?? ""
                    let name = fn?["name"] as? String ?? ""
                    partialToolCalls[index] = (id: id, name: name, args: "")
                } else {
                    if let id = tc["id"] as? String, !id.isEmpty,
                       var existing = partialToolCalls[index], existing.id.isEmpty {
                        existing.id = id
                        partialToolCalls[index] = existing
                    }
                    if let name = fn?["name"] as? String, !name.isEmpty,
                       var existing = partialToolCalls[index], existing.name.isEmpty {
                        existing.name = name
                        partialToolCalls[index] = existing
                    }
                }
                if let fn,
                   let argChunk = fn["arguments"] as? String {
                    if var call = partialToolCalls[index] {
                        if call.args.utf8.count + argChunk.utf8.count > Self.maxToolArgsBytes {
                            // MEDIUM fix (M9, 2026-05-18 core-services audit):
                            // log the drop so the user-visible "model didn't
                            // call the tool" path traces back to a framework
                            // limit. Without this, the silent drop looked
                            // like the model decided not to call — but in
                            // reality the framework discarded a 1.1+ MB
                            // arguments payload. The next iteration of this
                            // fix should emit a synthetic tool result with
                            // isError: true so the LLM can recover (the
                            // dispatcher boundary isn't reachable from here).
                            BiscuitsLog.assistant.warning(
                                "Tool call \(call.name, privacy: .public) (index \(index)) arguments exceeded \(Self.maxToolArgsBytes) bytes — dropping"
                            )
                            partialToolCalls.removeValue(forKey: index)
                        } else {
                            call.args.append(argChunk)
                            partialToolCalls[index] = call
                        }
                    }
                }
            }
        }
    }

    /// Parse a Google SSE chunk. Google sends `candidates[0].content.parts[0].text` for text
    /// and `candidates[0].content.parts[0].functionCall` for tool calls.
    /// `onTextDelta` is called for each text fragment, `onToolReady` for each functionCall.
    static func parseGoogleSSE(
        _ json: [String: Any],
        text: inout String,
        toolCalls: inout [ToolCall],
        metrics: inout StreamingMetrics,
        onTextDelta: (String) -> Void,
        onToolReady: (ToolCall) -> Void,
        parseToolArguments: ToolArgumentParser
    ) async {
        // Extract usage metadata from Google response
        if let usageMeta = json["usageMetadata"] as? [String: Any] {
            if let prompt = usageMeta["promptTokenCount"] as? Int { metrics.inputTokens = prompt }
            if let candidates = usageMeta["candidatesTokenCount"] as? Int { metrics.outputTokens = candidates }
        }

        guard let candidates = json["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else { return }

        for part in parts {
            if let t = part["text"] as? String {
                text += t
                metrics.outputChunksSoFar += 1
                if metrics.firstTokenTime == nil { metrics.firstTokenTime = Date() }
                onTextDelta(t)
            }
            if let fc = part["functionCall"] as? [String: Any],
               let name = fc["name"] as? String {
                // Google delivers args pre-parsed; serialize back to JSON so
                // `parseToolArguments` can run its schema validation
                // and (if needed) ask the repair layer to correct it.
                let argsDict = fc["args"] as? [String: Any] ?? [:]
                let rawJSON = (try? JSONSerialization.data(withJSONObject: argsDict))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                let args = await parseToolArguments(name, rawJSON)
                let call = ToolCall(id: UUID().uuidString, name: name, arguments: args)
                toolCalls.append(call)
                onToolReady(call)
            }
        }
    }

    // MARK: - Non-Streaming Response Parsers

    /// Parse a complete (non-streaming) OpenAI response body.
    static func parseOpenAI(
        _ data: Data,
        start: Date,
        model: String,
        parseToolArguments: ToolArgumentParser
    ) async throws -> AssistantMessage {
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = j["choices"] as? [[String: Any]], let msg = choices.first?["message"] as? [String: Any] else {
            throw AssistantServiceError.decodingError("Bad response")
        }
        var text = msg["content"] as? String ?? ""
        // DeepSeek-Reasoner / V3.2-Exp thinking mode returns the chain-of-thought
        // alongside the final answer in `reasoning_content`. We capture it here
        // and store it on `AssistantMessage.reasoningContent` so the next turn's
        // request can echo it back — DeepSeek's thinking endpoint rejects
        // follow-up calls that omit it ("The reasoning_content in the thinking
        // mode must be passed back to the API."). Other OpenAI-compatible
        // providers ignore the field on input, so always-on capture is safe.
        let reasoning = (msg["reasoning_content"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        var calls: [ToolCall]?
        if let raw = msg["tool_calls"] as? [[String: Any]] {
            var collected: [ToolCall] = []
            for r in raw {
                guard let id = r["id"] as? String,
                      let f = r["function"] as? [String: Any],
                      let n = f["name"] as? String else { continue }
                let rawArgs = f["arguments"] as? String ?? "{}"
                let args = await parseToolArguments(n, rawArgs)
                collected.append(ToolCall(id: id, name: n, arguments: args))
            }
            calls = collected
        }
        // Same empty-response guard as the streaming path so the bubble is never blank.
        if text.isEmpty && (calls?.isEmpty ?? true) {
            BiscuitsLog.assistant.warning("OpenAI non-streaming response had no text or tool calls — model: \(model, privacy: .public)")
            text = "(model returned an empty response)"
        }
        let usage = j["usage"] as? [String: Any]
        let tokens = usage?["total_tokens"] as? Int
        let promptTokens = usage?["prompt_tokens"] as? Int
        let completionTokens = usage?["completion_tokens"] as? Int
        // Automatic prompt-cache breakdown — present on real OpenAI when the prompt
        // exceeds the cache eligibility threshold and a prefix has been seen recently.
        let cachedTokens = (usage?["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int
        return AssistantMessage(role: .assistant, text: text, toolCalls: calls,
            metadata: MessageMetadata(
                modelUsed: model,
                tokensUsed: tokens,
                latencyMs: Date().timeIntervalSince(start) * 1000,
                inputTokens: promptTokens,
                outputTokens: completionTokens,
                cacheReadInputTokens: (cachedTokens ?? 0) > 0 ? cachedTokens : nil
            ),
            reasoningContent: reasoning)
    }

    /// Parse a complete (non-streaming) Anthropic response body.
    static func parseAnthropic(
        _ data: Data,
        start: Date,
        model: String,
        parseToolArguments: ToolArgumentParser
    ) async throws -> AssistantMessage {
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = j["content"] as? [[String: Any]] else {
            throw AssistantServiceError.decodingError("Bad Anthropic response")
        }
        var text = ""; var calls: [ToolCall] = []
        for block in content {
            if block["type"] as? String == "text" { text += block["text"] as? String ?? "" }
            if block["type"] as? String == "tool_use",
               let id = block["id"] as? String, let name = block["name"] as? String,
               let input = block["input"] as? [String: Any] {
                // Re-serialize the pre-parsed input dict and route through the
                // tool router so weak models still get schema validation/repair.
                let rawJSON = (try? JSONSerialization.data(withJSONObject: input))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                let args = await parseToolArguments(name, rawJSON)
                calls.append(ToolCall(id: id, name: name, arguments: args))
            }
        }
        // Same empty-response guard as the streaming path so the bubble is never blank.
        if text.isEmpty && calls.isEmpty {
            BiscuitsLog.assistant.warning("Anthropic non-streaming response had no text or tool calls — model: \(model, privacy: .public)")
            text = "(model returned an empty response)"
        }
        let u = j["usage"] as? [String: Any]
        let inputTokens = (u?["input_tokens"] as? Int) ?? 0
        let outputTokens = (u?["output_tokens"] as? Int) ?? 0
        let cacheCreation = (u?["cache_creation_input_tokens"] as? Int) ?? 0
        let cacheRead = (u?["cache_read_input_tokens"] as? Int) ?? 0
        let tokens = inputTokens + outputTokens
        return AssistantMessage(role: .assistant, text: text, toolCalls: calls.isEmpty ? nil : calls,
            metadata: MessageMetadata(
                modelUsed: model,
                tokensUsed: tokens,
                latencyMs: Date().timeIntervalSince(start) * 1000,
                inputTokens: inputTokens > 0 ? inputTokens : nil,
                outputTokens: outputTokens > 0 ? outputTokens : nil,
                cacheCreationInputTokens: cacheCreation > 0 ? cacheCreation : nil,
                cacheReadInputTokens: cacheRead > 0 ? cacheRead : nil
            ))
    }

    /// Parse a complete (non-streaming) Google Gemini response body.
    static func parseGoogle(
        _ data: Data,
        start: Date,
        model: String,
        parseToolArguments: ToolArgumentParser
    ) async throws -> AssistantMessage {
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = j["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            throw AssistantServiceError.decodingError("Bad Gemini response")
        }
        var text = ""; var calls: [ToolCall] = []
        for part in parts {
            if let t = part["text"] as? String { text += t }
            if let fc = part["functionCall"] as? [String: Any],
               let name = fc["name"] as? String {
                let argsDict = fc["args"] as? [String: Any] ?? [:]
                // Google delivers args pre-parsed as a dict; re-serialize so the
                // tool router's repair pipeline gets the same JSON-string entry
                // point as Anthropic and OpenAI.
                let rawJSON = (try? JSONSerialization.data(withJSONObject: argsDict))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                let args = await parseToolArguments(name, rawJSON)
                calls.append(ToolCall(id: UUID().uuidString, name: name, arguments: args))
            }
        }
        // Same empty-response guard as the streaming path so the bubble is never blank.
        if text.isEmpty && calls.isEmpty {
            BiscuitsLog.assistant.warning("Google non-streaming response had no text or tool calls — model: \(model, privacy: .public)")
            text = "(model returned an empty response)"
        }
        let u = j["usageMetadata"] as? [String: Any]
        let tokens = u?["totalTokenCount"] as? Int
        return AssistantMessage(role: .assistant, text: text, toolCalls: calls.isEmpty ? nil : calls,
            metadata: MessageMetadata(modelUsed: model, tokensUsed: tokens, latencyMs: Date().timeIntervalSince(start) * 1000))
    }

    // MARK: - Serialization Helpers

    /// Serialize a tool-call argument dictionary to a JSON string.
    static func serialize(_ args: [String: ToolValue]) -> String {
        let d = args.mapValues { $0.jsonObject }
        return (try? JSONSerialization.data(withJSONObject: d)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    /// Deserialize a JSON string into a tool-call argument dictionary.
    static func deserialize(_ json: String) -> [String: ToolValue] {
        guard let d = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
        return dict.mapValues { ToolValue.from(jsonObject: $0) }
    }
}
