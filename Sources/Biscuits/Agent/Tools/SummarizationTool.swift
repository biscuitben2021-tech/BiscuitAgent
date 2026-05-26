import Foundation

// MARK: - Summarization Tool
// Condenses long content into configurable formats: executive summary,
// bullet points, key takeaways, one-liner, or detailed brief.

final class SummarizationTool: AgentToolProvider {
    let appID = "agent_summarization"
    let providedToolNames = ["summarize"]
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
        let schema = MCPToolHelper.schema(
            properties: [
                "content": MCPToolHelper.stringProp("The text content to summarize."),
                "format": [
                    "type": "string",
                    "description": "Summary format.",
                    "enum": ["executive_summary", "bullet_points", "one_liner", "detailed_brief", "key_takeaways"]
                ],
                "max_length": MCPToolHelper.stringProp("Target length constraint: '1 sentence', '3 sentences', '1 paragraph', '5 bullet points', etc."),
                "focus": MCPToolHelper.stringProp("Optional focus area: what aspects to prioritize in the summary (e.g., 'financial data', 'action items', 'technical details')."),
                "source_type": [
                    "type": "string",
                    "description": "Type of source content for better summarization.",
                    "enum": ["document", "email", "meeting_transcript", "web_page", "chat_thread", "code", "article"]
                ],
            ],
            required: ["content"]
        )

        return [
            MCPToolHelper.tool(
                name: "summarize",
                description: "Summarize long content into a concise format. Supports: executive summaries, bullet points, one-liners, detailed briefs, key takeaways. Works on documents, emails, transcripts, web pages, chat threads, and code.",
                schema: schema,
                format: format
            )
        ]
    }

    // MARK: - Execution

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()

        guard let content = input.parameters["content"]?.stringValue, !content.isEmpty else {
            return .failure(.permanent("Missing required parameter: 'content'"), metadata: .measured(start: start, toolVersion: toolVersion))
        }

        let summaryFormat = input.parameters["format"]?.stringValue ?? "bullet_points"
        let maxLength = input.parameters["max_length"]?.stringValue
        let focus = input.parameters["focus"]?.stringValue
        let sourceType = input.parameters["source_type"]?.stringValue ?? "document"

        let systemPrompt = buildSystemPrompt(format: summaryFormat, maxLength: maxLength, focus: focus, sourceType: sourceType)

        do {
            let result = try await callLLM(system: systemPrompt, user: content)
            return .success(.text(result), metadata: .measured(start: start, toolVersion: toolVersion))
        } catch {
            return .failure(.transient("Summarization failed: \(error.localizedDescription)"),
                          metadata: .measured(start: start, toolVersion: toolVersion))
        }
    }

    func describeToolCall(_ call: ToolCall) -> String {
        let format = call.arguments["format"]?.stringValue ?? "summary"
        let contentLen = call.arguments["content"]?.stringValue?.count ?? 0
        return "Summarize \(contentLen) chars as \(format)"
    }

    func isReadOnly(_ toolName: String) -> Bool { true }

    // MARK: - System Prompt Builder

    private func buildSystemPrompt(format: String, maxLength: String?, focus: String?, sourceType: String) -> String {
        var prompt = "You are a precise summarization assistant. "

        switch sourceType {
        case "email": prompt += "The source is an email or email thread. "
        case "meeting_transcript": prompt += "The source is a meeting transcript. Pay attention to decisions, action items, and key discussion points. "
        case "web_page": prompt += "The source is a web page. Focus on the main content, not navigation or ads. "
        case "chat_thread": prompt += "The source is a chat/messaging thread. Capture the key discussion and any decisions. "
        case "code": prompt += "The source is source code. Focus on what the code does, key patterns, and important functions. "
        case "article": prompt += "The source is an article. Capture the thesis, key arguments, and conclusions. "
        default: prompt += "The source is a document. "
        }

        switch format {
        case "executive_summary":
            prompt += "Write a professional executive summary. Lead with the most important finding or conclusion, then supporting points. "
        case "bullet_points":
            prompt += "Produce a bullet-point summary. Each bullet should be a complete, self-contained point. Use sub-bullets only for critical details. "
        case "one_liner":
            prompt += "Write a single-sentence summary that captures the essential point. Be direct and specific. "
        case "detailed_brief":
            prompt += "Write a detailed brief that covers all significant points with context. Use section headings if the content spans multiple topics. "
        case "key_takeaways":
            prompt += "Extract the key takeaways: what the reader most needs to know or act on. Number each takeaway. "
        default:
            prompt += "Summarize the content in the most appropriate format. "
        }

        if let maxLength, !maxLength.isEmpty {
            prompt += "Target length: \(maxLength). "
        }

        if let focus, !focus.isEmpty {
            prompt += "Focus especially on: \(focus). "
        }

        prompt += "Be faithful to the source. Do not add information not present in the original."

        return prompt
    }

    /// Call the configured LLM for summarization.
    private func callLLM(system: String, user: String) async throws -> String {
        let settings = await MainActor.run { settingsStore.settings }
        guard settings.isModelConfigured else {
            throw AssistantServiceError.noModelConfigured
        }

        // BUG FIX: local providers (Ollama, LM Studio) use authMethod=.none
        // and have no API key. Mirror AssistantService.resolveAuthCredential:
        // only require a non-empty credential for non-local providers.
        let credential = settings.apiKey.trimmedBiscuitsValue
        if !settings.modelProvider.isLocal && credential.isEmpty {
            throw AssistantServiceError.noModelConfigured
        }

        let messages: [[String: Any]] = [
            ["role": "user", "content": "Summarize the following:\n\n\(user)"]
        ]

        var request: URLRequest
        let body: [String: Any]
        if settings.modelProvider.usesAnthropicAPI {
            guard !settings.resolvedBaseURL.isEmpty,
                  let url = URL(string: "\(settings.resolvedBaseURL)/v1/messages") else {
                throw AssistantServiceError.apiError("No Anthropic API endpoint configured.")
            }
            request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(credential, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            body = [
                "model": settings.resolvedModelName,
                "max_tokens": 2048,
                "system": system,
                "messages": messages
            ]
        } else if settings.modelProvider.usesGoogleAPI {
            // BUG FIX: Google Gemini uses a different endpoint shape, header,
            // and body format. The generic OpenAI branch produced 404s.
            let base = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let model = settings.resolvedModelName
            guard !base.isEmpty, !model.isEmpty,
                  let url = URL(string: "\(base)/v1beta/models/\(model):generateContent") else {
                throw AssistantServiceError.apiError("No Google API endpoint configured.")
            }
            request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(credential, forHTTPHeaderField: "x-goog-api-key")
            body = [
                "systemInstruction": ["parts": [["text": system]]],
                "contents": [["role": "user", "parts": [["text": "Summarize the following:\n\n\(user)"]]]]
            ]
        } else {
            let base = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !base.isEmpty,
                  let url = URL(string: "\(base)/v1/chat/completions") else {
                throw AssistantServiceError.apiError("No OpenAI API endpoint configured.")
            }
            request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
            var allMessages: [[String: Any]] = [["role": "system", "content": system]]
            allMessages.append(contentsOf: messages)
            body = [
                "model": settings.resolvedModelName,
                settings.openAIChatTokenParameterName: 2048,
                "messages": allMessages
            ]
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data: Data
        if let gw = gateway {
            (data, _) = try await gw.execute(service: "llm", request: request)
        } else {
            let (d, resp) = try await session.data(for: request)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw AssistantServiceError.apiError("Summarization LLM call failed")
            }
            data = d
        }

        // Parse response — check for error bodies first.
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        if let errorObj = json?["error"] as? [String: Any],
           let errMsg = errorObj["message"] as? String {
            throw AssistantServiceError.apiError("Summarization rejected: \(errMsg)")
        }
        if let detail = json?["detail"] as? String {
            throw AssistantServiceError.apiError("Summarization rejected: \(detail)")
        }
        if settings.modelProvider.usesAnthropicAPI {
            if let content = json?["content"] as? [[String: Any]],
               let text = content.first?["text"] as? String {
                return text
            }
        } else if settings.modelProvider.usesGoogleAPI {
            // Gemini response: candidates[0].content.parts[0].text
            if let candidates = json?["candidates"] as? [[String: Any]],
               let content = candidates.first?["content"] as? [String: Any],
               let parts = content["parts"] as? [[String: Any]],
               let text = parts.first?["text"] as? String {
                return text
            }
        } else {
            if let choices = json?["choices"] as? [[String: Any]],
               let message = choices.first?["message"] as? [String: Any],
               let text = message["content"] as? String {
                return text
            }
        }

        throw AssistantServiceError.decodingError("Could not extract text from LLM response")
    }
}
