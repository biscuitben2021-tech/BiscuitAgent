import Foundation

// MARK: - Content Generation Tool
// Wraps the LLM as a structured content-generation tool. Produces emails,
// reports, blog posts, marketing copy, etc. with configurable format and tone.

final class ContentGenerationTool: AgentToolProvider {
    let appID = "agent_content_gen"
    let providedToolNames = ["content_generate", "content_draft_variants"]
    let toolVersion = "1.0.0"

    private let settingsStore: BiscuitsSettingsStore
    private let session: URLSession
    private weak var gateway: APIGateway?

    init(settingsStore: BiscuitsSettingsStore, gateway: APIGateway? = nil, session: URLSession = .shared) {
        self.settingsStore = settingsStore
        self.gateway = gateway
        self.session = session
    }

    // MARK: - Tool Definitions

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let generateSchema = MCPToolHelper.schema(
            properties: [
                "prompt": MCPToolHelper.stringProp("What to write. Be specific about topic, audience, and purpose."),
                "format": [
                    "type": "string",
                    "description": "Output format.",
                    "enum": ["email", "report", "blog_post", "marketing_copy", "documentation",
                             "summary", "letter", "social_media", "custom"]
                ],
                "tone": [
                    "type": "string",
                    "description": "Writing tone.",
                    "enum": ["professional", "casual", "formal", "friendly", "technical", "persuasive", "neutral"]
                ],
                "length": [
                    "type": "string",
                    "description": "Target length.",
                    "enum": ["short", "medium", "long"]
                ],
                "additional_instructions": MCPToolHelper.stringProp("Extra constraints: style notes, keywords to include, sections to cover, etc."),
            ],
            required: ["prompt"]
        )

        let variantsSchema = MCPToolHelper.schema(
            properties: [
                "prompt": MCPToolHelper.stringProp("What to write."),
                "num_variants": MCPToolHelper.intProp("Number of variants to produce (2-4). Default: 2."),
                "variation_axis": [
                    "type": "string",
                    "description": "What to vary between drafts.",
                    "enum": ["tone", "angle", "length", "audience"]
                ],
            ],
            required: ["prompt"]
        )

        return [
            MCPToolHelper.tool(
                name: "content_generate",
                description: "Generate written content: emails, reports, blog posts, documentation, marketing copy, social media posts, or any custom format. Adapts tone, length, and style.",
                schema: generateSchema,
                format: format
            ),
            MCPToolHelper.tool(
                name: "content_draft_variants",
                description: "Generate multiple draft variants of the same content with different angles, tones, or lengths for comparison. Useful for A/B testing or exploring approaches.",
                schema: variantsSchema,
                format: format
            ),
        ]
    }

    // MARK: - Execution

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()

        guard let prompt = input.parameters["prompt"]?.stringValue, !prompt.isEmpty else {
            return .failure(.permanent("Missing required parameter: 'prompt'"), metadata: .measured(start: start, toolVersion: toolVersion))
        }

        switch input.toolName {
        case "content_generate":
            return await generateContent(prompt: prompt, params: input.parameters, start: start)
        case "content_draft_variants":
            return await generateVariants(prompt: prompt, params: input.parameters, start: start)
        default:
            return .failure(.permanent("Unknown tool: \(input.toolName)"), metadata: .measured(start: start, toolVersion: toolVersion))
        }
    }

    func describeToolCall(_ call: ToolCall) -> String {
        let prompt = call.arguments["prompt"]?.stringValue ?? "content"
        let preview = String(prompt.prefix(50))
        switch call.name {
        case "content_generate":
            let format = call.arguments["format"]?.stringValue ?? "content"
            return "Generate \(format): \(preview)..."
        case "content_draft_variants":
            return "Draft variants: \(preview)..."
        default:
            return call.name
        }
    }

    func isReadOnly(_ toolName: String) -> Bool { true }

    // MARK: - Content Generation

    private func generateContent(prompt: String, params: [String: ToolValue], start: Date) async -> AgentToolOutput {
        let format = params["format"]?.stringValue ?? "custom"
        let tone = params["tone"]?.stringValue ?? "professional"
        let length = params["length"]?.stringValue ?? "medium"
        let extra = params["additional_instructions"]?.stringValue

        let systemPrompt = buildContentSystemPrompt(format: format, tone: tone, length: length, extra: extra)

        do {
            let result = try await callLLM(system: systemPrompt, user: prompt)
            return .success(.text(result), metadata: .measured(start: start, toolVersion: toolVersion))
        } catch {
            return .failure(.transient("Content generation failed: \(error.localizedDescription)"),
                          metadata: .measured(start: start, toolVersion: toolVersion))
        }
    }

    private func generateVariants(prompt: String, params: [String: ToolValue], start: Date) async -> AgentToolOutput {
        // BUG FIX (MEDIUM #10): clamp `num_variants` on BOTH ends. The
        // previous `min(_, 4)` capped the high end but let `-7` / `0` /
        // negative values through, which would ask the LLM to "Generate
        // exactly -7 distinct variants" — wasted tokens and confusing
        // output. The schema documents 2-4; enforce it. Validate axis
        // against the same enum the schema advertises so a typo doesn't
        // get pasted into the system prompt verbatim.
        let numVariants = max(2, min(params["num_variants"]?.intValue ?? 2, 4))
        let allowedAxes: Set<String> = ["tone", "angle", "length", "audience"]
        let rawAxis = params["variation_axis"]?.stringValue ?? "angle"
        let axis = allowedAxes.contains(rawAxis) ? rawAxis : "angle"

        let systemPrompt = """
        You are a content creation assistant. Generate exactly \(numVariants) distinct variants of the requested content.
        Each variant should differ in \(axis).

        Format your response as:

        --- VARIANT 1 ---
        [content]

        --- VARIANT 2 ---
        [content]

        And so on. Each variant should be complete and standalone.
        """

        do {
            let result = try await callLLM(system: systemPrompt, user: prompt)
            return .success(.text(result), metadata: .measured(start: start, toolVersion: toolVersion))
        } catch {
            return .failure(.transient("Variant generation failed: \(error.localizedDescription)"),
                          metadata: .measured(start: start, toolVersion: toolVersion))
        }
    }

    // MARK: - Helpers

    private func buildContentSystemPrompt(format: String, tone: String, length: String, extra: String?) -> String {
        var prompt = "You are a professional content writer. "

        switch format {
        case "email": prompt += "Write a well-structured email. Include subject line."
        case "report": prompt += "Write a professional report with clear sections and headings."
        case "blog_post": prompt += "Write an engaging blog post with an introduction, body, and conclusion."
        case "marketing_copy": prompt += "Write compelling marketing copy that drives action."
        case "documentation": prompt += "Write clear technical documentation with examples."
        case "summary": prompt += "Write a concise summary capturing all key points."
        case "letter": prompt += "Write a properly formatted letter."
        case "social_media": prompt += "Write engaging social media content. Keep it punchy."
        default: prompt += "Write content in the most appropriate format for the request."
        }

        prompt += " Tone: \(tone)."

        switch length {
        case "short": prompt += " Keep it concise (1-3 paragraphs)."
        case "long": prompt += " Be thorough and detailed (5+ paragraphs or sections)."
        default: prompt += " Use appropriate length (3-5 paragraphs)."
        }

        if let extra, !extra.isEmpty {
            prompt += " Additional instructions: \(extra)"
        }

        return prompt
    }

    /// Call the configured LLM provider for content generation.
    private func callLLM(system: String, user: String) async throws -> String {
        let settings = await MainActor.run { settingsStore.settings }
        guard settings.isModelConfigured else {
            throw AssistantServiceError.noModelConfigured
        }

        // Resolve credential — mirrors AssistantService.resolveAuthCredential:
        // OAuth users have no apiKey; local providers (Ollama, LM Studio) need none.
        let credential = settings.apiKey.trimmedBiscuitsValue
        if credential.isEmpty && !settings.modelProvider.isLocal {
            // Check Keychain fallback before giving up
            let keychainKey = CredentialStore.shared.loadAPIKey(for: settings.modelProvider.rawValue) ?? ""
            if keychainKey.trimmedBiscuitsValue.isEmpty && !settings.modelProvider.supportsOAuth {
                throw AssistantServiceError.noModelConfigured
            }
        }
        // For local providers an empty credential is expected — proceed without auth.
        let resolvedCredential = credential.isEmpty
            ? (CredentialStore.shared.loadAPIKey(for: settings.modelProvider.rawValue)?.trimmedBiscuitsValue ?? "")
            : credential

        let messages: [[String: Any]] = [
            ["role": "user", "content": user]
        ]

        let request: URLRequest
        if settings.modelProvider.usesAnthropicAPI {
            request = try buildAnthropicRequest(messages: messages, system: system, settings: settings, credential: resolvedCredential)
        } else if settings.modelProvider.usesGoogleAPI {
            request = try buildGoogleRequest(system: system, user: user, settings: settings, credential: resolvedCredential)
        } else {
            request = try buildOpenAIRequest(messages: messages, system: system, settings: settings, credential: resolvedCredential)
        }

        let data: Data
        if let gw = gateway {
            let (d, resp) = try await gw.execute(service: "llm", request: request)
            // Gateway does not throw on >=400; check status manually.
            if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                let errorBody = String(data: d, encoding: .utf8) ?? ""
                throw AssistantServiceError.apiError("LLM call failed (HTTP \(http.statusCode)): \(String(errorBody.prefix(200)))")
            }
            data = d
        } else {
            let (d, resp) = try await session.data(for: request)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw AssistantServiceError.apiError("LLM call failed")
            }
            data = d
        }

        return try extractTextFromResponse(data, settings: settings)
    }

    private func buildGoogleRequest(system: String, user: String, settings: BiscuitsSettings, credential: String) throws -> URLRequest {
        let base = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let model = settings.resolvedModelName
        guard !base.isEmpty, let url = URL(string: "\(base)/v1beta/models/\(model):generateContent") else {
            throw AssistantServiceError.apiError("No Google API endpoint configured.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !credential.isEmpty {
            request.setValue(credential, forHTTPHeaderField: "x-goog-api-key")
        }
        request.timeoutInterval = 120
        let body: [String: Any] = [
            "systemInstruction": ["parts": [["text": system]]],
            "contents": [["role": "user", "parts": [["text": user]]]],
            "generationConfig": ["maxOutputTokens": 4096]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private func buildAnthropicRequest(messages: [[String: Any]], system: String, settings: BiscuitsSettings, credential: String) throws -> URLRequest {
        // BUG FIX: previously `URL(string: ...)!`. `resolvedBaseURL` is a
        // user-supplied setting; a garbage value crashes the entire process.
        // Throw a clean error instead.
        let base = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !base.isEmpty,
              let url = URL(string: "\(base)/v1/messages") else {
            throw AssistantServiceError.apiError("No Anthropic API endpoint configured.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(credential, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body: [String: Any] = [
            "model": settings.resolvedModelName,
            "max_tokens": 4096,
            "system": system,
            "messages": messages
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private func buildOpenAIRequest(messages: [[String: Any]], system: String, settings: BiscuitsSettings, credential: String) throws -> URLRequest {
        let base = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        // BUG FIX: previously `URL(string: ...)!`. Bad user-supplied base URL
        // (e.g. empty or "not a url") would crash the entire process.
        guard !base.isEmpty,
              let url = URL(string: "\(base)/v1/chat/completions") else {
            throw AssistantServiceError.apiError("No OpenAI API endpoint configured.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        var allMessages: [[String: Any]] = [["role": "system", "content": system]]
        allMessages.append(contentsOf: messages)

        let body: [String: Any] = [
            "model": settings.resolvedModelName,
            settings.openAIChatTokenParameterName: 4096,
            "messages": allMessages
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private func extractTextFromResponse(_ data: Data, settings: BiscuitsSettings) throws -> String {
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        if settings.modelProvider.usesAnthropicAPI {
            // Anthropic: content[0].text
            if let content = json?["content"] as? [[String: Any]],
               let text = content.first?["text"] as? String {
                return text
            }
        } else if settings.modelProvider.usesGoogleAPI {
            // Google Gemini: candidates[0].content.parts[0].text
            if let candidates = json?["candidates"] as? [[String: Any]],
               let content = candidates.first?["content"] as? [String: Any],
               let parts = content["parts"] as? [[String: Any]],
               let text = parts.first?["text"] as? String {
                return text
            }
        } else {
            // OpenAI: choices[0].message.content
            if let choices = json?["choices"] as? [[String: Any]],
               let message = choices.first?["message"] as? [String: Any],
               let text = message["content"] as? String {
                return text
            }
        }

        throw AssistantServiceError.decodingError("Could not extract text from LLM response")
    }
}
