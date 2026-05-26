import Foundation

/// Extracted HTTP request-building and message-formatting logic that was previously
/// spread across `AssistantService`. All methods are static so callers don't need
/// to instantiate anything — just call `ModelRequestBuilder.buildOpenAIRequest(...)`.
///
/// The signatures mirror the original `AssistantService` private helpers 1-to-1 so
/// the migration is a mechanical find-and-replace in the call sites.
@MainActor
enum ModelRequestBuilder {

    // MARK: - Message Format Builders

    /// Build messages in OpenAI/generic format (also used for Google Gemini before conversion).
    /// `provider` controls per-provider quirks like the DeepSeek `reasoning_content` echo.
    static func buildOpenAIMessages(_ msgs: [AssistantMessage], provider: ModelProvider = .openAI) -> [[String: Any]] {
        var result: [[String: Any]] = []
        var pendingToolCallIDs: [String] = []
        var pendingToolCallIDSet: Set<String> = []

        func flushMissingToolResults() {
            guard !pendingToolCallIDs.isEmpty else { return }
            for id in pendingToolCallIDs {
                result.append(Self.syntheticOpenAIToolResultMessage(toolCallID: id))
            }
            pendingToolCallIDs.removeAll()
            pendingToolCallIDSet.removeAll()
        }

        for msg in msgs {
            switch msg.role {
            case .user:
                flushMissingToolResults()
                result.append(["role": "user", "content": msg.text])
            case .assistant:
                flushMissingToolResults()
                var entry: [String: Any] = ["role": "assistant", "content": msg.text]
                if let tc = msg.toolCalls, !tc.isEmpty {
                    entry["tool_calls"] = tc.map { ["id": $0.id, "type": "function",
                        "function": ["name": $0.name, "arguments": serialize($0.arguments)]] as [String: Any] }
                    pendingToolCallIDs = tc.map(\.id)
                    pendingToolCallIDSet = Set(pendingToolCallIDs)
                }
                // DeepSeek's documented `deepseek-reasoner` contract is the OPPOSITE
                // of what we used to do here: per the DeepSeek API docs, the API
                // returns `reasoning_content` for inspection but it MUST NOT be
                // included in subsequent assistant turns. Echoing it back triggers
                // 400 "context length" / "invalid message" errors and double-bills
                // the user for the same reasoning tokens. OpenAI doesn't have this
                // field at all and ignores it. Only attach `reasoning_content` if
                // the provider is one that explicitly documents accepting it on
                // input — currently none of the providers we ship do, so this is
                // a deliberate no-op until a provider lands that requires it.
                _ = msg.reasoningContent  // intentionally not echoed
                result.append(entry)
            case .tool:
                guard let r = msg.toolResult else { continue }
                guard pendingToolCallIDSet.contains(r.toolCallID) else {
                    // A tool message without the immediately preceding assistant
                    // tool_call is invalid for OpenAI. This can happen after
                    // history windowing or manual transcript edits; drop it rather
                    // than sending a request the API will reject.
                    continue
                }
                result.append(Self.openAIToolResultMessage(r))
                pendingToolCallIDSet.remove(r.toolCallID)
                pendingToolCallIDs.removeAll { $0 == r.toolCallID }
            case .system:
                continue
            }
        }

        flushMissingToolResults()
        return result
    }

    /// Build messages in Anthropic content-block format.
    /// Anthropic uses content arrays with typed blocks for tool_use / tool_result.
    static func buildAnthropicMessages(_ msgs: [AssistantMessage]) -> [[String: Any]] {
        var result: [[String: Any]] = []
        for msg in msgs {
            switch msg.role {
            case .user:
                // Anthropic rejects empty user content with 400. Substitute a single
                // space (the documented minimum non-empty content) — losing the
                // empty turn entirely is worse because conversation continuity
                // breaks (the next assistant turn loses its anchoring).
                let safe = msg.text.isEmpty ? " " : msg.text
                result.append(["role": "user", "content": safe])
            case .assistant:
                var contentBlocks: [[String: Any]] = []
                if !msg.text.isEmpty {
                    contentBlocks.append(["type": "text", "text": msg.text])
                }
                if let tc = msg.toolCalls, !tc.isEmpty {
                    for call in tc {
                        var input: [String: Any] = [:]
                        for (k, v) in call.arguments {
                            input[k] = v.jsonObject
                        }
                        contentBlocks.append(["type": "tool_use", "id": call.id, "name": call.name, "input": input])
                    }
                }
                // Anthropic 400s on assistant messages with empty text content blocks.
                // Skip the message entirely rather than synthesising an empty block —
                // dropping an empty assistant turn is harmless because there was no
                // model output to preserve.
                if contentBlocks.isEmpty { continue }
                result.append(["role": "assistant", "content": contentBlocks])
            case .tool:
                guard let r = msg.toolResult else { continue }
                // Anthropic: tool results go in a user message with tool_result content blocks.
                // Set `is_error: true` when the tool failed so Claude can self-correct
                // (per Anthropic guidance — strongly recommended for Claude 3.5+).
                var block: [String: Any] = ["type": "tool_result", "tool_use_id": r.toolCallID, "content": r.content]
                if r.isError { block["is_error"] = true }
                // Check if the previous entry is already a user message with tool_result blocks (batch them)
                if let lastIdx = result.indices.last,
                   (result[lastIdx]["role"] as? String) == "user",
                   var existingContent = result[lastIdx]["content"] as? [[String: Any]],
                   existingContent.first?["type"] as? String == "tool_result" {
                    existingContent.append(block)
                    result[lastIdx]["content"] = existingContent
                } else {
                    result.append(["role": "user", "content": [block]])
                }
            case .system:
                continue
            }
        }
        return result
    }

    /// Build messages in the native Gemini format with proper functionCall/functionResponse parts.
    static func buildGeminiMessages(_ msgs: [AssistantMessage]) -> [[String: Any]] {
        var result: [[String: Any]] = []
        for msg in msgs {
            switch msg.role {
            case .user:
                result.append(["role": "user", "parts": [["text": msg.text.isEmpty ? " " : msg.text]]])
            case .assistant:
                var parts: [[String: Any]] = []
                if !msg.text.isEmpty { parts.append(["text": msg.text]) }
                if let toolCalls = msg.toolCalls, !toolCalls.isEmpty {
                    for call in toolCalls {
                        var args: [String: Any] = [:]
                        for (k, v) in call.arguments {
                            args[k] = v.jsonObject
                        }
                        parts.append(["functionCall": ["name": call.name, "args": args]])
                    }
                }
                if parts.isEmpty { parts = [["text": ""]] }
                result.append(["role": "model", "parts": parts])
            case .tool:
                guard let r = msg.toolResult else { continue }
                // Find the tool name by matching the call ID in a preceding assistant message
                let toolName = msgs.lazy
                    .compactMap(\.toolCalls).joined()
                    .first(where: { $0.id == r.toolCallID })?.name ?? "tool"
                let block: [String: Any] = [
                    "functionResponse": ["name": toolName, "response": ["result": r.content]]
                ]
                // Batch consecutive tool results into one user message
                if let lastIdx = result.indices.last,
                   result[lastIdx]["role"] as? String == "user",
                   var existingParts = result[lastIdx]["parts"] as? [[String: Any]],
                   existingParts.first?["functionResponse"] != nil {
                    existingParts.append(block)
                    result[lastIdx]["parts"] = existingParts
                } else {
                    result.append(["role": "user", "parts": [block]])
                }
            case .system:
                continue
            }
        }
        return result
    }

    // MARK: - HTTP Request Builders

    static func buildOpenAIRequest(messages: [[String: Any]], tools: [[String: Any]], settings: BiscuitsSettings, system: String, credential: String, stream: Bool = false) throws -> URLRequest {
        let baseURL = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !baseURL.isEmpty, let url = URL(string: "\(baseURL)/v1/chat/completions") else {
            throw AssistantServiceError.apiError("No API endpoint configured. Go to Settings and set your provider.")
        }
        // `wireModelName` swaps in `deepseek-reasoner` when the user has
        // toggled Thinking Mode on for the stock DeepSeek API and is on
        // `deepseek-chat`; everywhere else it equals `resolvedModelName`.
        let model = settings.wireModelName
        let tokenKey = settings.openAIChatTokenParameterName
        var body: [String: Any] = ["model": model,
            "messages": [["role": "system", "content": system]] + messages, tokenKey: settings.maxTokensPerMessage]
        if !tools.isEmpty { body["tools"] = tools }
        if stream {
            body["stream"] = true
            body["stream_options"] = ["include_usage": true]
        }
        // Thinking-mode parameter selection depends on the provider:
        //  • Real OpenAI o-series / gpt-5 reasoning models accept
        //    `reasoning_effort: "low" | "medium" | "high"` (not `thinking`).
        //    Sending `thinking: {type: "enabled"}` to OpenAI returns 400.
        //  • DeepSeek and DeepSeek-style proxies accept `thinking: {type: "enabled"}`.
        //    `wireModelName` already swaps `deepseek-chat` to `deepseek-reasoner`
        //    for the stock DeepSeek provider, so the body flag is mostly redundant
        //    there but a no-op (DeepSeek ignores it on already-thinking models).
        //  • Other OpenAI-compatible providers vary; default to no extra param.
        if settings.effectiveThinkingMode {
            switch settings.modelProvider {
            case .openAI:
                body["reasoning_effort"] = "medium"
            case .deepseek, .openRouter, .custom:
                body["thinking"] = ["type": "enabled"]
            default:
                break
            }
        }
        var req = URLRequest(url: url); req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !credential.isEmpty { req.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization") }
        req.httpBody = try JSONSerialization.data(withJSONObject: body); req.timeoutInterval = 120
        return req
    }

    /// Build an Anthropic `/v1/messages` request. The `systemContent` parameter, when
    /// supplied, replaces the flat `system` string with an array of typed content
    /// blocks carrying `cache_control` markers — turning the static system prefix
    /// into a 5-minute prompt cache. The flat `system` string is still accepted as
    /// a fallback for one-shot utility completions where caching isn't worth the
    /// extra request shape.
    ///
    /// In addition, when `tools` is non-empty we drop a `cache_control` marker on the
    /// last tool definition so the tool catalog also lives inside the cache prefix.
    ///
    /// `pluginManager` is passed explicitly so this method can include remote MCP
    /// servers via Anthropic's `mcp_servers` parameter without holding a reference
    /// to the owning `AssistantService`.
    static func buildAnthropicRequest(messages: [[String: Any]], tools: [[String: Any]], settings: BiscuitsSettings, system: String, credential: String, stream: Bool = false, systemContent: [[String: Any]]? = nil, pluginManager: PluginManager? = nil) throws -> URLRequest {
        // Trim trailing slashes from the base URL — a user-pasted `https://api.anthropic.com/`
        // otherwise produces `//v1/messages` which can 404 on proxies / cloudflared tunnels.
        let baseURL = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !baseURL.isEmpty, let url = URL(string: "\(baseURL)/v1/messages") else {
            throw AssistantServiceError.apiError("No Anthropic API endpoint configured.")
        }

        // Prefer the structured content-block form when callers supply it — that's
        // the only form that carries the cache_control breakpoints.
        let systemValue: Any = systemContent ?? system

        // Add cache_control to the LAST tool definition. Tools come before system
        // in Anthropic's prefix order, so this caches the tool catalog as part of
        // the same cached prefix. The system block's cache_control extends that
        // cache up through the static system blocks.
        var anthropicTools = tools
        if !anthropicTools.isEmpty {
            anthropicTools[anthropicTools.count - 1]["cache_control"] = ["type": "ephemeral"]
        }

        var body: [String: Any] = ["model": settings.resolvedModelName, "system": systemValue,
            "messages": messages.filter { ($0["role"] as? String) != "system" }, "max_tokens": settings.maxTokensPerMessage]
        if !anthropicTools.isEmpty { body["tools"] = anthropicTools }
        if stream { body["stream"] = true }
        // (Anthropic extended-thinking toggle intentionally NOT wired here —
        // see `BiscuitsSettings.supportsThinkingMode`'s doc comment for why.)

        // Include remote MCP servers via Anthropic's mcp_servers parameter.
        // The MCP connector lives behind the `mcp-client-2025-04-04` beta header,
        // so any request that carries `mcp_servers` must also enable that beta —
        // otherwise Anthropic 400s with "Unknown parameter".
        var betaFlags: [String] = ["prompt-caching-2024-07-31"]
        let remoteServers = pluginManager?.connectedRemoteServers() ?? []
        if !remoteServers.isEmpty {
            body["mcp_servers"] = remoteServers.map { server in
                var entry: [String: Any] = ["type": "url", "url": server.url, "name": server.name]
                if !server.token.isEmpty { entry["authorization_token"] = server.token }
                return entry
            }
            betaFlags.append("mcp-client-2025-04-04")
        }

        var req = URLRequest(url: url); req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Anthropic occasionally rejects API keys with surrounding whitespace
        // (e.g. when pasted with a trailing newline from a CLI helper). Trim.
        req.setValue(credential.trimmingCharacters(in: .whitespacesAndNewlines), forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        // Multiple beta flags are sent as a single comma-separated value.
        req.setValue(betaFlags.joined(separator: ","), forHTTPHeaderField: "anthropic-beta")
        req.httpBody = try JSONSerialization.data(withJSONObject: body); req.timeoutInterval = 120
        return req
    }

    static func buildGoogleRequest(messages: [AssistantMessage], tools: [[String: Any]], settings: BiscuitsSettings, system: String, credential: String) throws -> URLRequest {
        // Google Gemini API uses a different endpoint and message format
        let base = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        // Strip any leading `models/` prefix on the configured model name —
        // the Gemini list endpoint returns names like `models/gemini-2.5-pro`
        // and storing that verbatim would produce `…/v1beta/models/models/gemini-…`.
        let model = stripGeminiModelPrefix(settings.resolvedModelName)

        // API key goes in the x-goog-api-key header (set below), not the URL query
        // string, to prevent the key from leaking into HTTP access logs, proxy
        // logs, or `Referer` headers on any redirected request.
        guard !base.isEmpty, !model.isEmpty,
              let url = URL(string: "\(base)/v1beta/models/\(model):generateContent") else {
            throw AssistantServiceError.apiError("No Google API endpoint configured.")
        }

        let contents = buildGeminiMessages(messages)

        var body: [String: Any] = ["contents": contents]
        body["systemInstruction"] = ["parts": [["text": system]]]

        // Add tool declarations for Gemini format
        if !tools.isEmpty {
            let geminiTools = tools.compactMap { tool -> [String: Any]? in
                // Convert from OpenAI format to Gemini format
                if let function = tool["function"] as? [String: Any] {
                    return function
                }
                // If already in Anthropic format
                if let name = tool["name"] as? String {
                    var fn: [String: Any] = ["name": name]
                    if let desc = tool["description"] as? String { fn["description"] = desc }
                    if let schema = tool["input_schema"] as? [String: Any] { fn["parameters"] = schema }
                    return fn
                }
                return nil
            }
            if !geminiTools.isEmpty {
                body["tools"] = [["functionDeclarations": geminiTools]]
            }
        }

        var req = URLRequest(url: url); req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if settings.usesOAuth {
            req.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        } else {
            req.setValue(credential, forHTTPHeaderField: "x-goog-api-key")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body); req.timeoutInterval = 120
        return req
    }

    static func buildGoogleStreamRequest(messages: [AssistantMessage], tools: [[String: Any]], settings: BiscuitsSettings, system: String, credential: String) throws -> URLRequest {
        let base = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        // Same `models/` prefix-stripping rationale as `buildGoogleRequest`.
        let model = stripGeminiModelPrefix(settings.resolvedModelName)
        guard !base.isEmpty, !model.isEmpty,
              let url = URL(string: "\(base)/v1beta/models/\(model):streamGenerateContent?alt=sse") else {
            throw AssistantServiceError.apiError("No Google API endpoint configured.")
        }
        let contents = buildGeminiMessages(messages)
        var body: [String: Any] = ["contents": contents]
        body["systemInstruction"] = ["parts": [["text": system]]]
        if !tools.isEmpty {
            let geminiTools = tools.compactMap { tool -> [String: Any]? in
                if let function = tool["function"] as? [String: Any] { return function }
                if let name = tool["name"] as? String {
                    var fn: [String: Any] = ["name": name]
                    if let desc = tool["description"] as? String { fn["description"] = desc }
                    if let schema = tool["input_schema"] as? [String: Any] { fn["parameters"] = schema }
                    return fn
                }
                return nil
            }
            if !geminiTools.isEmpty { body["tools"] = [["functionDeclarations": geminiTools]] }
        }
        var req = URLRequest(url: url); req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if settings.usesOAuth {
            req.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        } else {
            req.setValue(credential, forHTTPHeaderField: "x-goog-api-key")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body); req.timeoutInterval = 120
        return req
    }

    // MARK: - Serialization Helpers

    private static func openAIToolResultMessage(_ result: ToolResultPayload) -> [String: Any] {
        ["role": "tool", "tool_call_id": result.toolCallID, "content": result.content]
    }

    private static func syntheticOpenAIToolResultMessage(toolCallID: String) -> [String: Any] {
        [
            "role": "tool",
            "tool_call_id": toolCallID,
            "content": "Tool result unavailable: the previous tool run was interrupted before Biscuits recorded a response."
        ]
    }

    /// Serialize tool-call arguments to a JSON string (used by OpenAI message format).
    static func serialize(_ args: [String: ToolValue]) -> String {
        let d = args.mapValues { $0.jsonObject }
        return (try? JSONSerialization.data(withJSONObject: d)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    /// Strip leading `models/` from a Gemini model name. The Gemini list-models
    /// endpoint returns prefixed names (`models/gemini-2.5-pro`); request paths
    /// expect bare names (`gemini-2.5-pro`). Idempotent on already-bare names.
    static func stripGeminiModelPrefix(_ name: String) -> String {
        name.hasPrefix("models/") ? String(name.dropFirst("models/".count)) : name
    }
}
