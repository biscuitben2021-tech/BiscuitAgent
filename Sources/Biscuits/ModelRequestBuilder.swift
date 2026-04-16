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
    static func buildOpenAIMessages(_ msgs: [AssistantMessage]) -> [[String: Any]] {
        msgs.compactMap { msg -> [String: Any]? in
            switch msg.role {
            case .user: return ["role": "user", "content": msg.text]
            case .assistant:
                var entry: [String: Any] = ["role": "assistant", "content": msg.text]
                if let tc = msg.toolCalls, !tc.isEmpty {
                    entry["tool_calls"] = tc.map { ["id": $0.id, "type": "function",
                        "function": ["name": $0.name, "arguments": serialize($0.arguments)]] as [String: Any] }
                }
                return entry
            case .tool:
                guard let r = msg.toolResult else { return nil }
                return ["role": "tool", "tool_call_id": r.toolCallID, "content": r.content]
            case .system: return nil
            }
        }
    }

    /// Build messages in Anthropic content-block format.
    /// Anthropic uses content arrays with typed blocks for tool_use / tool_result.
    static func buildAnthropicMessages(_ msgs: [AssistantMessage]) -> [[String: Any]] {
        var result: [[String: Any]] = []
        for msg in msgs {
            switch msg.role {
            case .user:
                result.append(["role": "user", "content": msg.text])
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
                if contentBlocks.isEmpty { contentBlocks.append(["type": "text", "text": ""]) }
                result.append(["role": "assistant", "content": contentBlocks])
            case .tool:
                guard let r = msg.toolResult else { continue }
                // Anthropic: tool results go in a user message with tool_result content blocks
                let block: [String: Any] = ["type": "tool_result", "tool_use_id": r.toolCallID, "content": r.content]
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
        let model = settings.resolvedModelName
        let tokenKey = settings.openAIChatTokenParameterName
        var body: [String: Any] = ["model": model,
            "messages": [["role": "system", "content": system]] + messages, tokenKey: settings.maxTokensPerMessage]
        if !tools.isEmpty { body["tools"] = tools }
        if stream {
            body["stream"] = true
            body["stream_options"] = ["include_usage": true]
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
        guard let url = URL(string: "\(settings.resolvedBaseURL)/v1/messages"), !settings.resolvedBaseURL.isEmpty else {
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

        // Include remote MCP servers via Anthropic's mcp_servers parameter
        if let pm = pluginManager {
            let remoteServers = pm.connectedRemoteServers()
            if !remoteServers.isEmpty {
                body["mcp_servers"] = remoteServers.map { server in
                    var entry: [String: Any] = ["type": "url", "url": server.url, "name": server.name]
                    if !server.token.isEmpty { entry["authorization_token"] = server.token }
                    return entry
                }
            }
        }

        var req = URLRequest(url: url); req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(credential, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        // Opt in to prompt caching. As of late 2024 caching is GA on Claude 3.5
        // Sonnet/Haiku and the beta header is a no-op there, but explicitly setting
        // it keeps older API surface compatible and signals intent.
        req.setValue("prompt-caching-2024-07-31", forHTTPHeaderField: "anthropic-beta")
        req.httpBody = try JSONSerialization.data(withJSONObject: body); req.timeoutInterval = 120
        return req
    }

    static func buildGoogleRequest(messages: [AssistantMessage], tools: [[String: Any]], settings: BiscuitsSettings, system: String, credential: String) throws -> URLRequest {
        // Google Gemini API uses a different endpoint and message format
        let base = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let model = settings.resolvedModelName

        let url: URL
        if settings.usesOAuth {
            // OAuth: use Bearer token, no key in URL
            url = URL(string: "\(base)/v1beta/models/\(model):generateContent")!
        } else {
            // API key: pass as query parameter
            url = URL(string: "\(base)/v1beta/models/\(model):generateContent?key=\(credential)")!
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
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body); req.timeoutInterval = 120
        return req
    }

    static func buildGoogleStreamRequest(messages: [AssistantMessage], tools: [[String: Any]], settings: BiscuitsSettings, system: String, credential: String) throws -> URLRequest {
        let base = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let model = settings.resolvedModelName
        let url: URL
        if settings.usesOAuth {
            url = URL(string: "\(base)/v1beta/models/\(model):streamGenerateContent?alt=sse")!
        } else {
            url = URL(string: "\(base)/v1beta/models/\(model):streamGenerateContent?alt=sse&key=\(credential)")!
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
        if settings.usesOAuth { req.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization") }
        req.httpBody = try JSONSerialization.data(withJSONObject: body); req.timeoutInterval = 120
        return req
    }

    // MARK: - Serialization Helpers

    /// Serialize tool-call arguments to a JSON string (used by OpenAI message format).
    static func serialize(_ args: [String: ToolValue]) -> String {
        let d = args.mapValues { $0.jsonObject }
        return (try? JSONSerialization.data(withJSONObject: d)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }
}
