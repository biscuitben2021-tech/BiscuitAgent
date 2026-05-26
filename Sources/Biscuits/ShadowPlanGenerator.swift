import Foundation

// MARK: - Plan Mode Plan Generator
//
// When Plan Mode is on, the executor still runs every tool for real — Plan
// Mode is a visualization layer, not a dry-run. To give the user a phase-by-
// phase preview of what the agent is about to do, `ShadowPlanGenerator` runs
// once at the START of a Plan Mode turn — before any tool fires — and asks
// the LLM to decompose the user's request into a tight list of phases
// ("first grab the API key from www.example.com, then build the backend,
// then build the front end"). Each phase carries the tool names the agent
// expects to call inside it, surfaced behind an expand-chevron on each phase
// row of the chat card and the desktop overlay.
//
// The class name + filename still say "ShadowPlan" because the data shape
// hasn't changed — it's the same `ShadowPlan` struct on `VMState`. Only the
// semantics moved: the plan is now a HUD over real execution, not a script
// for a dry-run.
//
// Cost: one cheap LLM call per Plan Mode turn. Scoped to Plan Mode by design
// — the user has explicitly opted into the preview UI, and the up-front
// summary is the headline UX of that mode.
//
// Failure mode: returns nil. The caller (`AssistantService.send`) treats nil
// as "no plan card this turn" rather than throwing, so a flaky network or
// malformed JSON never blocks the actual turn from running. A placeholder
// plan is also installed synchronously before this call runs so the card is
// never blank-while-waiting.

@MainActor
final class ShadowPlanGenerator {
    private let settingsStore: BiscuitsSettingsStore
    /// Captures a compact list of `(name, description)` for every tool the
    /// router currently exposes. Used so the planner LLM knows what tools are
    /// in play and can name them realistically inside each phase.
    private let availableTools: () -> [ToolSummary]

    init(settingsStore: BiscuitsSettingsStore,
         availableTools: @escaping () -> [ToolSummary]) {
        self.settingsStore = settingsStore
        self.availableTools = availableTools
    }

    /// Build a phase plan for `message`. Returns nil on any failure — caller
    /// treats nil as "no plan this turn" and proceeds normally.
    func generate(for message: String, conversationID: UUID?) async -> ShadowPlan? {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let settings = settingsStore.settings
        guard settings.isModelConfigured else { return nil }

        // Resolve the effective credential: fall back to Keychain for API-key
        // users (post-restart), and to the OAuth token for OAuth users.
        var credential = settings.apiKey.trimmingCharacters(in: .whitespaces)
        if credential.isEmpty && settings.authMethod == .apiKey {
            credential = CredentialStore.shared.loadAPIKey(for: settings.modelProvider.rawValue)?.trimmingCharacters(in: .whitespaces) ?? ""
        }
        guard !credential.isEmpty || settings.modelProvider.isLocal else { return nil }

        // Trim each tool description so a 200-tool catalog doesn't bloat the
        // planner prompt to 8 KB. Names are stable and short; descriptions
        // are the loose part. 60 chars is enough to disambiguate "files_read"
        // from "files_search" without sending the full sentence-long blurb.
        let toolList = availableTools()
            .prefix(60) // hard cap — full catalog can be hundreds of tools
            .map { summary -> String in
                let desc = summary.description.prefix(60)
                return "- \(summary.name): \(desc)"
            }
            .joined(separator: "\n")

        let systemPrompt = """
        You are a concise task summarizer for a phase-plan preview UI. Given a user request and the agent's available tools, return a SHORT phase-by-phase plan that explains, in plain language, what the agent is about to do for real.

        Available tools:
        \(toolList)

        Return ONLY valid JSON with this schema:
        {
          "goal": "one short line summarizing what the user wants",
          "phases": [
            {
              "title": "imperative, specific, ≤ 8 words — e.g. 'Grab API key from www.example.com'",
              "detail": "one short sentence (≤ 18 words) explaining this phase",
              "tools": ["tool_name_1", "tool_name_2"]
            }
          ]
        }

        Rules:
        - Aim for 2–6 phases. Fewer if the task is small. Never more than 8.
        - Each phase title should read like a step in a recipe ("Grab the API key", "Code the backend", "Build the front end").
        - Mention concrete URLs / file names / endpoints in the title or detail when the user supplied them.
        - `tools` must be a subset of the names in the available-tools list above. If you genuinely don't know which tool a phase will call, return [].
        - If the request is trivial / single-step (e.g. "what time is it"), return one phase.
        - Output ONLY the JSON object — no markdown, no commentary.
        """

        let messages: [[String: Any]] = [
            ["role": "user", "content": trimmed]
        ]

        var request: URLRequest
        let body: [String: Any]
        if settings.modelProvider.usesAnthropicAPI {
            let base = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !base.isEmpty, let url = URL(string: "\(base)/v1/messages") else { return nil }
            request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 25
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(credential, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            body = [
                "model": settings.resolvedModelName,
                "max_tokens": 768,
                "system": systemPrompt,
                "messages": messages
            ]
        } else if settings.modelProvider == .google {
            // Google Gemini uses a different endpoint and body shape.
            let base = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let model = settings.resolvedModelName
            guard !base.isEmpty, let url = URL(string: "\(base)/v1beta/models/\(model):generateContent?key=\(credential)") else { return nil }
            request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 25
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            body = [
                "contents": [["parts": [["text": systemPrompt + "\n\nUser request: " + trimmed]]]],
                "generationConfig": ["maxOutputTokens": 768]
            ]
        } else {
            let base = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !base.isEmpty, let url = URL(string: "\(base)/v1/chat/completions") else { return nil }
            request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 25
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
            body = [
                "model": settings.resolvedModelName,
                settings.openAIChatTokenParameterName: 768,
                "messages": [["role": "system", "content": systemPrompt]] + messages
            ]
        }
        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        } catch {
            return nil
        }

        // SSRF: settings-derived host (LLM provider URL). Same audit-table entry
        // as TaskPlanner — the user configures the provider URL, the LLM does
        // not control the host. URLSession.shared is acceptable here.
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            BiscuitsLog.assistant.debug("ShadowPlanGenerator network error: \(error.localizedDescription)")
            return nil
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            return nil
        }
        guard let raw = extractText(data: data, settings: settings) else { return nil }

        return parse(raw, originalMessage: trimmed, conversationID: conversationID)
    }

    // MARK: - Parsing

    private func parse(_ text: String, originalMessage: String, conversationID: UUID?) -> ShadowPlan? {
        // Lenient brace-balance JSON extraction — same approach as TaskPlanner.
        let dict = BiscuitsGuard.safeJSONExtract(from: text)
        guard !dict.isEmpty else { return nil }

        let goal = (dict["goal"] as? String).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        } ?? originalMessage
        let rawPhases = dict["phases"] as? [[String: Any]] ?? []
        guard !rawPhases.isEmpty else { return nil }

        // Build the canonical tool-name set so we can scrub hallucinated names.
        let validToolNames = Set(availableTools().map { $0.name })

        // Hard cap at 6 phases — anything more risks the chat card crowding
        // the message area and the planner LLM hallucinating filler steps.
        // The system prompt asks for 2–6, but a runaway model can emit 30+.
        var phases: [ShadowPlanPhase] = []
        for raw in rawPhases.prefix(6) {
            guard let title = (raw["title"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty else { continue }
            let detail = ((raw["detail"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // Tools come back either as `[String]` or, occasionally, as one
            // comma-joined string when a weak model misreads the schema.
            let rawTools: [String]
            if let arr = raw["tools"] as? [String] {
                rawTools = arr
            } else if let arr = raw["tools"] as? [Any] {
                rawTools = arr.compactMap { $0 as? String }
            } else if let str = raw["tools"] as? String {
                rawTools = str.split(separator: ",").map {
                    $0.trimmingCharacters(in: .whitespaces)
                }
            } else {
                rawTools = []
            }
            let cleanedTools = rawTools
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .filter { validToolNames.contains($0) }
            phases.append(ShadowPlanPhase(
                title: title,
                detail: detail,
                tools: cleanedTools
            ))
        }
        guard !phases.isEmpty else { return nil }

        return ShadowPlan(
            goal: goal.isEmpty ? originalMessage : goal,
            phases: phases,
            currentPhaseIndex: nil,
            createdAt: Date(),
            conversationID: conversationID
        )
    }

    private func extractText(data: Data, settings: BiscuitsSettings) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if settings.modelProvider.usesAnthropicAPI {
            if let content = json["content"] as? [[String: Any]],
               let text = content.first(where: { ($0["type"] as? String) == "text" })?["text"] as? String,
               !text.isEmpty {
                return text
            }
        } else {
            if let choices = json["choices"] as? [[String: Any]],
               let message = choices.first?["message"] as? [String: Any],
               let text = message["content"] as? String,
               !text.isEmpty {
                return text
            }
        }
        return nil
    }
}
