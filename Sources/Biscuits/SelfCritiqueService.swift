import Foundation

// MARK: - Critique Types

enum CritiqueKind: String, Equatable {
    case singleTurn
    case autonomousTask
    case autonomousReview
}

enum ContinueDecision { case refine, stop }

struct CritiqueResult: Equatable {
    var score: Double
    var passed: Bool
    var reason: String
    var suggestedImprovement: String
    var kind: CritiqueKind
}

enum CritiqueError: Error {
    case notConfigured
    case networkFailure(String)
    case parseFailure(String)
    case cancelled
}

// MARK: - SelfCritiqueService
//
// Lightweight, tools-disabled LLM call that rates a finished unit of work
// and returns a structured CritiqueResult. Reused by both ChatViewModel
// (single-turn) and AutonomousAgentLoop (per-task + final review).
//
// Fail-open by design: any network/parse error returns a "passed" critique
// so a flaky provider can never trap the user in an infinite refinement loop.

@MainActor
final class SelfCritiqueService {
    private let settingsStore: BiscuitsSettingsStore
    private let session: URLSession
    /// Optional self-repair layer. When set, malformed critique JSON gets one
    /// or two LLM-driven repair passes before falling back to the fail-open
    /// passing result.
    var repairService: StructuredOutputRepair?

    init(settingsStore: BiscuitsSettingsStore, session: URLSession = .shared) {
        self.settingsStore = settingsStore
        self.session = session
    }

    // MARK: - Public API

    /// Critique a finished unit of work. Tools-disabled LLM call.
    /// Throws on configuration / cancellation; returns a fail-open passing
    /// result for network or parse failures so the caller can keep going.
    func critique(
        kind: CritiqueKind,
        userGoal: String,
        assistantOutput: String,
        recentContext: String? = nil
    ) async throws -> CritiqueResult {
        let settings = settingsStore.settings
        guard settings.isModelConfigured else { throw CritiqueError.notConfigured }
        guard !assistantOutput.trimmedBiscuitsValue.isEmpty else {
            return CritiqueResult(score: 10, passed: true, reason: "Nothing to rate.",
                                  suggestedImprovement: "", kind: kind)
        }

        let credential: String
        do {
            credential = try await resolveCredential(settings)
        } catch {
            // Fail-open on auth issues
            return CritiqueResult(score: 10, passed: true, reason: "Critique unavailable (auth).",
                                  suggestedImprovement: "", kind: kind)
        }

        let prompt = buildCritiquePrompt(
            kind: kind,
            userGoal: userGoal,
            assistantOutput: assistantOutput,
            recentContext: recentContext
        )

        let request: URLRequest
        do {
            request = try buildRequest(prompt: prompt, settings: settings, credential: credential)
        } catch {
            return CritiqueResult(score: 10, passed: true, reason: "Critique unavailable (request).",
                                  suggestedImprovement: "", kind: kind)
        }

        let raw: String
        do {
            let (data, resp) = try await session.data(for: request)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return CritiqueResult(score: 10, passed: true, reason: "Critique unavailable (network).",
                                      suggestedImprovement: "", kind: kind)
            }
            raw = extractContent(data: data, settings: settings) ?? ""
        } catch is CancellationError {
            throw CritiqueError.cancelled
        } catch {
            return CritiqueResult(score: 10, passed: true, reason: "Critique unavailable (network).",
                                  suggestedImprovement: "", kind: kind)
        }

        let threshold = settings.critiquePassThreshold
        return await parseCritique(raw, kind: kind, threshold: threshold)
    }

    /// Build the follow-up prompt that asks the main agent to refine. Reused
    /// by both AutonomousAgentLoop and ChatViewModel.
    func buildRefinementPrompt(from result: CritiqueResult, originalGoal: String) -> String {
        let next = result.suggestedImprovement.trimmedBiscuitsValue.isEmpty
            ? "Address the issue above."
            : result.suggestedImprovement
        return """
        [Self-Critique] Your previous response didn't fully complete the goal.
        Score: \(String(format: "%.1f", result.score))/10
        Issue: \(result.reason)
        Suggested improvement: \(next)

        Original goal: \(originalGoal)

        Please continue from where you left off and address the issue. Use tools as needed.
        """
    }

    // MARK: - Prompt construction

    private func buildCritiquePrompt(
        kind: CritiqueKind,
        userGoal: String,
        assistantOutput: String,
        recentContext: String?
    ) -> String {
        let kindLabel: String
        switch kind {
        case .singleTurn: kindLabel = "single chat response"
        case .autonomousTask: kindLabel = "one task inside an autonomous run"
        case .autonomousReview: kindLabel = "the overall outcome of a multi-task autonomous run"
        }

        var prompt = """
        You are a strict but fair QA reviewer for an AI assistant. Rate the assistant's most recent \(kindLabel) on how well it fulfilled the user's goal.

        USER GOAL:
        \(Redactor.scrubSensitiveLines(userGoal, replacement: "[REDACTED — possible secret in critique goal]"))
        """

        if let ctx = recentContext, !ctx.trimmedBiscuitsValue.isEmpty {
            prompt += "\n\nRECENT CONTEXT:\n\(Redactor.scrubSensitiveLines(ctx, replacement: "[REDACTED — possible secret in critique context]"))"
        }

        prompt += """


        ASSISTANT RESPONSE TO RATE:
        \(Redactor.scrubSensitiveLines(assistantOutput, replacement: "[REDACTED — possible secret in critique target]"))

        Evaluate for:
        1. Completeness — did it actually finish what was asked?
        2. Correctness — any mistakes, loose ends, or missing cleanup?
        3. Polish — does it leave a professional finished state, or is it rough?

        Respond with STRICT JSON ONLY, no prose, no code fences:
        {"score": <0-10 number>, "passed": <true|false>, "reason": "<1-2 sentences>", "suggestedImprovement": "<one concrete next step to improve it, or empty string if passed>"}

        A passing response scores >= 7 and has no important loose ends.
        """
        return prompt
    }

    // MARK: - Auth resolution (mirrors AssistantService.resolveAuthCredential)

    private func resolveCredential(_ settings: BiscuitsSettings) async throws -> String {
        // Critique is a non-interactive background call — don't try OAuth refresh here.
        // Use the API key, then the Keychain. If neither is present and the provider
        // requires auth, fall through to empty (the request will fail and we fail-open).
        let key = settings.apiKey.trimmedBiscuitsValue
        if !key.isEmpty { return key }
        if let keychainKey = CredentialStore.shared.loadAPIKey(for: settings.modelProvider.rawValue),
           !keychainKey.trimmedBiscuitsValue.isEmpty {
            return keychainKey
        }
        return ""
    }

    // MARK: - HTTP request building (tools-disabled)

    private func buildRequest(prompt: String, settings: BiscuitsSettings, credential: String) throws -> URLRequest {
        let critiqueMaxTokens = 400
        let timeout: TimeInterval = 30

        if settings.modelProvider.usesAnthropicAPI {
            guard let url = URL(string: "\(settings.resolvedBaseURL)/v1/messages"),
                  !settings.resolvedBaseURL.isEmpty else {
                throw CritiqueError.notConfigured
            }
            let body: [String: Any] = [
                "model": settings.resolvedModelName,
                "system": "You output strict JSON only. No prose, no code fences.",
                "messages": [["role": "user", "content": prompt]],
                "max_tokens": critiqueMaxTokens
            ]
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(credential, forHTTPHeaderField: "x-api-key")
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.timeoutInterval = timeout
            return req
        } else if settings.modelProvider.usesGoogleAPI {
            let base = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let model = settings.resolvedModelName
            // Put the API key in the `x-goog-api-key` header instead of the
            // URL query string so it can't leak via logging. (Fix for v2-H1.)
            guard let url = URL(string: "\(base)/v1beta/models/\(model):generateContent") else {
                throw CritiqueError.notConfigured
            }
            let body: [String: Any] = [
                "contents": [["role": "user", "parts": [["text": prompt]]]],
                "systemInstruction": ["parts": [["text": "You output strict JSON only. No prose, no code fences."]]],
                "generationConfig": ["responseMimeType": "application/json", "maxOutputTokens": critiqueMaxTokens]
            ]
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(credential, forHTTPHeaderField: "x-goog-api-key")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.timeoutInterval = timeout
            return req
        } else {
            // OpenAI-family
            let baseURL = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !baseURL.isEmpty, let url = URL(string: "\(baseURL)/v1/chat/completions") else {
                throw CritiqueError.notConfigured
            }
            // Match AssistantService.buildOpenAIRequest's tokenKey logic so the critique
            // call works against the same compatible-server set the main chat does.
            let model = settings.resolvedModelName
            let tokenKey = settings.openAIChatTokenParameterName
            var body: [String: Any] = [
                "model": model,
                "messages": [
                    ["role": "system", "content": "You output strict JSON only. No prose, no code fences."],
                    ["role": "user", "content": prompt]
                ],
                tokenKey: critiqueMaxTokens
            ]
            // Hint OpenAI-family providers to emit JSON; ignored by others.
            body["response_format"] = ["type": "json_object"]
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !credential.isEmpty {
                req.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
            }
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.timeoutInterval = timeout
            return req
        }
    }

    // MARK: - Response extraction

    private func extractContent(data: Data, settings: BiscuitsSettings) -> String? {
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }

        if settings.modelProvider.usesAnthropicAPI {
            guard let content = j["content"] as? [[String: Any]] else { return nil }
            return content.compactMap { block -> String? in
                guard block["type"] as? String == "text" else { return nil }
                return block["text"] as? String
            }.joined()
        } else if settings.modelProvider.usesGoogleAPI {
            guard let candidates = j["candidates"] as? [[String: Any]],
                  let content = candidates.first?["content"] as? [String: Any],
                  let parts = content["parts"] as? [[String: Any]] else { return nil }
            return parts.compactMap { $0["text"] as? String }.joined()
        } else {
            guard let choices = j["choices"] as? [[String: Any]],
                  let msg = choices.first?["message"] as? [String: Any] else { return nil }
            return msg["content"] as? String
        }
    }

    // MARK: - JSON parsing (fail-open)

    func parseCritique(_ raw: String, kind: CritiqueKind, threshold: Double) async -> CritiqueResult {
        let cleaned = raw
            .replacingOccurrences(of: "```json", with: "")
            .replacingOccurrences(of: "```", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Validation closure used by the repair service. Empty array means
        // valid; non-empty means the model needs another pass. We accept
        // numeric, integer, or string-encoded scores so we don't kick a repair
        // loop for output that's already usable.
        let validate: ([String: Any]) -> [String] = { dict in
            var errs: [String] = []
            let scoreOK = (dict["score"] is Double)
                || (dict["score"] is Int)
                || ((dict["score"] as? String).flatMap(Double.init) != nil)
            if !scoreOK { errs.append("Missing or non-numeric 'score'.") }
            // `passed` is recoverable from score if absent — only require it
            // when neither value is parseable.
            if dict["passed"] == nil && !scoreOK {
                errs.append("Missing 'passed' boolean and no parseable 'score'.")
            }
            return errs
        }

        // Try lenient parse first; only invoke the repair LLM when we'd
        // otherwise fall back to the canned "Critique unavailable (parse)"
        // result. This keeps the happy path zero-overhead.
        var dict: [String: Any]?
        if let jsonString = extractFirstJSONObject(cleaned),
           let data = jsonString.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           validate(parsed).isEmpty {
            dict = parsed
        } else if let repair = repairService {
            dict = await repair.repairFreeformJSON(
                rawText: cleaned,
                schemaDescription: """
                {
                  "score": <0-10 number>,
                  "passed": <true|false>,
                  "reason": "<1-2 sentences>",
                  "suggestedImprovement": "<one concrete next step or empty string>"
                }
                """,
                validate: validate,
                context: "self_critique"
            )
        }

        guard let dict else {
            // When both direct parsing and LLM repair fail, return a FAILING
            // score (4/10) instead of a passing one (was 7/10). A broken critique
            // pipeline should not silently approve work — it should flag the
            // failure so the verification gate can catch it. The downstream
            // `AutonomousAgentLoop` checks `passed` and will surface the issue
            // rather than proceeding with an unreviewed response.
            return CritiqueResult(score: 4, passed: false, reason: "Critique unavailable (parse). Defaulting to fail-safe.",
                                  suggestedImprovement: "Retry the critique or review the output manually.", kind: kind)
        }

        // score: accept Double, Int, or numeric String
        var score: Double = 10
        if let n = dict["score"] as? Double { score = n }
        else if let n = dict["score"] as? Int { score = Double(n) }
        else if let s = dict["score"] as? String, let n = Double(s) { score = n }
        score = max(0.0, min(score, 10.0))

        // passed: accept Bool, or derive from threshold
        let passed: Bool
        if let b = dict["passed"] as? Bool {
            passed = b
        } else if let s = dict["passed"] as? String {
            passed = (s.lowercased() == "true") || (s.lowercased() == "yes")
        } else {
            passed = score >= threshold
        }

        let reason = Redactor.scrubOrRedactSensitiveText(
            (dict["reason"] as? String) ?? "",
            replacement: "[REDACTED — possible secret in critique reason]"
        )
        let suggested = Redactor.scrubOrRedactSensitiveText(
            (dict["suggestedImprovement"] as? String) ?? "",
            replacement: "[REDACTED — possible secret in critique suggestion]"
        )

        return CritiqueResult(
            score: score,
            passed: passed,
            reason: reason.isEmpty ? "No reason provided." : reason,
            suggestedImprovement: suggested,
            kind: kind
        )
    }

    /// Brace-balance scan for the first balanced {...} object in the string.
    private func extractFirstJSONObject(_ s: String) -> String? {
        guard let startIdx = s.firstIndex(of: "{") else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        var endIdx: String.Index?
        for i in s[startIdx...].indices {
            let c = s[i]
            if escaped { escaped = false; continue }
            if c == "\\" { escaped = true; continue }
            if c == "\"" { inString.toggle(); continue }
            if inString { continue }
            if c == "{" { depth += 1 }
            else if c == "}" {
                depth -= 1
                if depth == 0 { endIdx = i; break }
            }
        }
        guard let end = endIdx else { return nil }
        return String(s[startIdx...end])
    }
}
