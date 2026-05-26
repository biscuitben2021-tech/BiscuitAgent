import Foundation

// MARK: - Calibrator Verdict

/// Output of `UncertaintyCalibrator.score(...)`. Decides what the chat layer
/// does with an agent-emitted clarifying question.
enum CalibratorVerdict: String, Codable {
    /// The question is genuinely blocking — the agent can't make a reasonable
    /// guess. UI surfaces it normally with a red icon.
    case necessary
    /// A reasonable assumption could be made, but the user might still want a
    /// say. UI shows a yellow card with a "Skip & assume" button so the user
    /// can dismiss with one click.
    case preferable
    /// The agent could and should have just made the assumption. UI suppresses
    /// the question entirely, appends the assumption to plan.md, and the
    /// caller continues execution as if the agent had decided on its own.
    case unnecessary
}

struct CalibratorResult: Equatable {
    let verdict: CalibratorVerdict
    let reasoning: String
    /// The suggested assumption to substitute for the question. Always present;
    /// for `.necessary` verdicts it's the calibrator's best guess at "what
    /// would have happened if the agent had to pick" and is shown as a hint.
    let assumption: String
    /// True when the verdict came from the cheap pattern-match short-circuit
    /// (lessons.md hit) rather than a fresh LLM call. Surfaced in the metrics
    /// pill so the user can see how often the calibrator paid for an LLM call.
    let fromCache: Bool
}

enum CalibratorError: Error {
    case notConfigured
    case modelUnavailable
    case parseFailure
}

// MARK: - Calibrator Metrics

/// Lightweight per-session counter the streaming pill reads to render the
/// "% turns interrupted" badge. Lives on the calibrator instance so the
/// view-model can subscribe via Combine without storing yet another
/// observable.
@MainActor
final class CalibratorMetrics: ObservableObject {
    /// Total assistant turns the calibrator has scored this session.
    @Published var turnsScored: Int = 0
    /// Turns where the calibrator allowed a question through (necessary or
    /// preferable). Suppressed `unnecessary` verdicts are NOT counted.
    @Published var turnsThatAsked: Int = 0
    /// Turns the user actually answered (typed a reply) rather than dismissed.
    /// Updated by `ChatViewModel` from the user's next send.
    @Published var turnsUserAnswered: Int = 0
    /// Turns the user dismissed via Skip & Assume.
    @Published var turnsDismissed: Int = 0
    /// Turns suppressed by the calibrator before the question ever reached the
    /// user. Used to show "saved interruptions" in the pill tooltip.
    @Published var turnsSuppressed: Int = 0

    /// Live ask-rate as a percentage. Anthropic's research baseline for this
    /// metric is ~7%; the un-calibrated agent ran at ~16%, which is the
    /// bottleneck this calibrator is designed to close.
    var askRatePercent: Double {
        guard turnsScored > 0 else { return 0 }
        return (Double(turnsThatAsked) / Double(turnsScored)) * 100.0
    }

    /// What fraction of allowed questions the user actually answered. A high
    /// number means the calibrator is correctly letting the necessary ones
    /// through; a low number means it's still over-asking.
    var answerRatePercent: Double {
        guard turnsThatAsked > 0 else { return 0 }
        return (Double(turnsUserAnswered) / Double(turnsThatAsked)) * 100.0
    }
}

// MARK: - Uncertainty Calibrator
//
// Fast, tools-disabled LLM call that scores agent-emitted clarifying questions
// before they reach the user. Mirrors `SelfCritiqueService` for the request
// plumbing — fail-open by design (any auth/network/parse failure returns a
// `.necessary` verdict so the user is never silently denied a question).
//
// MARK: - Concurrency
//
// `UncertaintyCalibrator` is `@MainActor`-isolated, so every method call is
// serialized by the main actor — concurrent multi-session calls can't tear
// state mid-update. What they CAN do is interleave: session A's
// `recordUserAnswered()` increments `metrics.turnsUserAnswered` and bumps
// `settings.clarificationAnswersTotal`; session B sees the bumped settings
// and writes its own bump on top. That's safe (no torn writes), but the
// `CalibratorMetrics` totals are SHARED across every session — there's no
// per-session attribution.
//
// FIXME: multi-session re-entrancy. Mutable state shared across sessions:
//   - `metrics.turnsScored` / `.turnsThatAsked` / `.turnsUserAnswered` /
//     `.turnsDismissed` / `.turnsSuppressed` (incremented by `score(…)`,
//     `recordUserAnswered()`, `recordUserDismissed()`).
//   - `settingsStore.settings.clarificationAnswersTotal` (incremented by
//     `recordUserAnswered()`).
// Why these race under concurrent multi-session use: every per-session
// `AssistantService` holds a `weak var uncertaintyCalibrator` pointing at
// the SAME singleton owned by `ChatViewModel`. If two sessions both surface
// a clarifying question at the same time, the user can answer either one
// first — the `recordUserAnswered()` call records the answer against the
// singleton's totals, not against the originating session. The streaming-
// pill metrics roll up across all sessions; the LessonsStore dismissal
// short-circuit is fine because it's keyed by question similarity, not by
// session. The wiring is OK for "the metrics measure the AGENT's ask rate
// at the app level, not per session" — which is the current product
// intent — but anyone wanting per-session metrics will need to either
// (a) clone the calibrator per session (replicates the LessonsStore short-
// circuit costs across sessions), or (b) key `CalibratorMetrics` by
// `MultiSessionContext.currentSessionID` task-local. The latter mirrors
// `PersonaManager`'s recommended fix.
// How to apply: this FIXME guides anyone introducing per-session
// clarification UI / per-session ask-rate dashboards. Until that lands,
// the calibrator-as-shared-singleton is intentional — see the
// `wireStandardAssistantService` comment in `AppCoordinator.swift`.

@MainActor
final class UncertaintyCalibrator {
    private let settingsStore: BiscuitsSettingsStore
    private let lessonsStore: LessonsStore
    private let session: URLSession
    /// Optional shared structured-output repair pass for malformed JSON.
    var repairService: StructuredOutputRepair?

    let metrics = CalibratorMetrics()

    init(settingsStore: BiscuitsSettingsStore,
         lessonsStore: LessonsStore = .shared,
         session: URLSession = .shared) {
        self.settingsStore = settingsStore
        self.lessonsStore = lessonsStore
        self.session = session
    }

    // MARK: - Question Detection

    /// Heuristic that decides whether `text` looks like a clarifying question
    /// the calibrator should score. Cheap pre-LLM filter — runs on every
    /// finished assistant turn. Only flags messages where the agent is
    /// genuinely asking for input, not where it's narrating ("I will check…").
    static func extractClarifyingQuestion(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Look at the last 1-3 sentences. The agent's typical pattern is a
        // narration paragraph followed by the question, so the question almost
        // always lives at the tail.
        let sentences = trimmed
            .components(separatedBy: CharacterSet(charactersIn: ".!?\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let last = sentences.last else { return nil }

        // Cheap heuristic: tail must contain a question mark or one of the
        // typical clarifying phrases.
        let lower = last.lowercased()
        let phraseHits = [
            "should i", "shall i", "do you want", "would you like",
            "which would you", "which one", "let me know", "can you confirm",
            "could you confirm", "would you prefer", "do you prefer",
            "any preference", "any specific", "just to clarify", "to clarify",
            "before i", "before proceeding", "should we", "would you rather"
        ]
        let hasQuestionMark = last.contains("?") || trimmed.hasSuffix("?")
        let hasPhrase = phraseHits.contains { lower.contains($0) }
        guard hasQuestionMark || hasPhrase else { return nil }

        // Reject obvious non-clarifying questions like "Did that work?" or
        // "Anything else?" — those are pleasantries, not blockers, and the
        // calibrator would just waste an LLM call.
        let pleasantries = ["anything else", "does that help", "did that work",
                            "is that ok", "is there anything else", "make sense"]
        if pleasantries.contains(where: { lower.contains($0) }) { return nil }

        // Try to grab a tighter window — the last 2 sentences joined.
        let tail = sentences.suffix(2).joined(separator: ". ")
        return tail
    }

    // MARK: - Scoring

    /// Score a clarifying question against the user's goal and current state.
    /// Returns the verdict the chat layer should apply.
    ///
    /// Fail-open: any error returns `.necessary` so the question is shown to
    /// the user normally — better to over-ask than to silently swallow a real
    /// blocker.
    func score(question: String,
               userGoal: String,
               recentContext: String?,
               conversationID: UUID? = nil) async -> CalibratorResult {
        // BUG FIX: Bound caller-supplied strings before they enter the
        // similarity check or the LLM prompt. An assistant message that
        // somehow surfaced an enormous "question" (or a tool output that
        // ballooned `recentContext`) would otherwise push the prompt past
        // the model's context window and either error out or burn tokens.
        // Caps mirror what `extractClarifyingQuestion` realistically yields
        // and what the user goal can hold.
        let boundedQuestion = String(question.prefix(2_000))
        let boundedGoal = String(userGoal.prefix(2_000))
        let boundedContext = recentContext.map { String($0.prefix(8_000)) }

        // Step 1 — cheap dismissal short-circuit. If the user has dismissed a
        // very similar question recently, downgrade straight to .unnecessary
        // without paying for an LLM call.
        let hasSimilarDismissal = await lessonsStore.hasDismissedSimilar(boundedQuestion)
        if hasSimilarDismissal {
            let assumption = "Proceeding using the same assumption you've made before for similar questions."
            return CalibratorResult(
                verdict: applyIndependenceBias(.unnecessary),
                reasoning: "Matched a recently dismissed question pattern.",
                assumption: assumption,
                fromCache: true
            )
        }

        // Step 2 — full LLM scoring call. Falls back to .necessary on any
        // failure so the user always sees the question.
        let settings = settingsStore.settings
        guard settings.isModelConfigured else {
            return CalibratorResult(verdict: .necessary,
                                    reasoning: "Calibrator unavailable (no model configured).",
                                    assumption: "",
                                    fromCache: false)
        }

        let credential: String
        do {
            credential = try resolveCredential(settings)
        } catch {
            return CalibratorResult(verdict: .necessary,
                                    reasoning: "Calibrator unavailable (auth).",
                                    assumption: "",
                                    fromCache: false)
        }

        let dismissals = await lessonsStore.recentDismissals(limit: 10)
        let prompt = buildPrompt(
            question: boundedQuestion,
            userGoal: boundedGoal,
            recentContext: boundedContext,
            dismissals: dismissals
        )

        let request: URLRequest
        do {
            request = try buildRequest(prompt: prompt, settings: settings, credential: credential)
        } catch {
            return CalibratorResult(verdict: .necessary,
                                    reasoning: "Calibrator unavailable (request).",
                                    assumption: "",
                                    fromCache: false)
        }

        let raw: String
        do {
            let (data, resp) = try await session.data(for: request)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return CalibratorResult(verdict: .necessary,
                                        reasoning: "Calibrator unavailable (network).",
                                        assumption: "",
                                        fromCache: false)
            }
            raw = extractContent(data: data, settings: settings) ?? ""
        } catch {
            return CalibratorResult(verdict: .necessary,
                                    reasoning: "Calibrator unavailable (network).",
                                    assumption: "",
                                    fromCache: false)
        }

        let parsed = await parseVerdict(raw)
        return CalibratorResult(
            verdict: applyIndependenceBias(parsed.verdict),
            reasoning: parsed.reasoning,
            assumption: parsed.assumption,
            fromCache: false
        )
    }

    // MARK: - Independence Bias
    //
    // The user's settings slider controls a global bias on top of the LLM's
    // raw verdict. This is a cheap, deterministic transform applied AFTER the
    // model returns so the prompt itself stays stable across users.

    private func applyIndependenceBias(_ raw: CalibratorVerdict) -> CalibratorVerdict {
        let level = settingsStore.settings.independenceLevel
        switch level {
        case .cautious:
            // Cautious users want to be asked. Upgrade unnecessary→preferable.
            // Necessary stays necessary; preferable stays preferable.
            switch raw {
            case .unnecessary: return .preferable
            case .preferable:  return .preferable
            case .necessary:   return .necessary
            }
        case .balanced:
            return raw
        case .bold:
            // Bold users want fewer interruptions. Downgrade everything one
            // step (necessary→preferable, preferable→unnecessary). Truly
            // necessary questions still survive as preferable so the user can
            // see them but they're one click away from skipping.
            switch raw {
            case .necessary:   return .preferable
            case .preferable:  return .unnecessary
            case .unnecessary: return .unnecessary
            }
        }
    }

    // MARK: - Metrics

    /// Called by `ChatViewModel` after every assistant turn that ran through
    /// the calibrator. Updates the persistent counters in BiscuitsSettings so
    /// the ask-rate survives app restart.
    func recordTurn(verdict: CalibratorVerdict) {
        metrics.turnsScored += 1
        var settings = settingsStore.settings
        settings.clarificationTurnsTotal += 1
        switch verdict {
        case .necessary, .preferable:
            metrics.turnsThatAsked += 1
            settings.clarificationAsksTotal += 1
        case .unnecessary:
            metrics.turnsSuppressed += 1
        }
        settingsStore.settings = settings
    }

    func recordUserAnswered() {
        metrics.turnsUserAnswered += 1
        var settings = settingsStore.settings
        settings.clarificationAnswersTotal += 1
        settingsStore.settings = settings
    }

    func recordUserDismissed() {
        metrics.turnsDismissed += 1
    }

    // MARK: - Prompt Construction

    private func buildPrompt(question: String,
                             userGoal: String,
                             recentContext: String?,
                             dismissals: [LessonsStore.DismissedPattern]) -> String {
        var prompt = """
        You are a calibration judge for an AI assistant. The assistant just emitted a clarifying question to the user. Decide whether the question was actually necessary to make progress, or whether the assistant could have made a reasonable assumption and continued.

        USER GOAL:
        \(userGoal.isEmpty ? "(unspecified)" : userGoal)
        """

        if let ctx = recentContext, !ctx.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            prompt += "\n\nRECENT CONTEXT:\n\(ctx)"
        }

        prompt += """


        QUESTION TO JUDGE:
        \(question)
        """

        if !dismissals.isEmpty {
            prompt += "\n\nQUESTIONS THE USER PREVIOUSLY DISMISSED (treat similar questions as unnecessary):\n"
            for d in dismissals.prefix(8) {
                prompt += "- \(d.question)\n"
            }
        }

        prompt += """


        Score the question as one of:
        - "necessary": the assistant cannot make a sensible default — the answer materially changes the outcome and a wrong guess would cause harm or rework.
        - "preferable": the assistant could make a reasonable assumption, but the user might still want input. The user should see it but should be able to dismiss with one click.
        - "unnecessary": the assistant should just make a reasonable assumption and proceed. The question is over-asking.

        Be biased toward "unnecessary" / "preferable". Anthropic's autonomy research found that AI agents over-ask at ~16% when the human-baseline interrupt rate is ~7% — most clarifying questions are unnecessary.

        Respond with STRICT JSON ONLY, no prose, no code fences:
        {"verdict": "necessary"|"preferable"|"unnecessary", "reasoning": "<one sentence>", "assumption": "<the concrete assumption the assistant should make if it proceeds without asking; one sentence>"}
        """
        return prompt
    }

    // MARK: - Auth Resolution
    // Mirrors SelfCritiqueService — keychain fallback, no OAuth refresh
    // (calibrator is a non-interactive background call).

    private func resolveCredential(_ settings: BiscuitsSettings) throws -> String {
        let key = settings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty { return key }
        if let keychainKey = CredentialStore.shared.loadAPIKey(for: settings.modelProvider.rawValue),
           !keychainKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return keychainKey
        }
        return ""
    }

    // MARK: - Request Building (mirrors SelfCritiqueService)

    private func buildRequest(prompt: String, settings: BiscuitsSettings, credential: String) throws -> URLRequest {
        // Calibrator must be FAST. 200 tokens is plenty for the 1-sentence
        // verdict; 12s timeout means a slow provider falls back to fail-open
        // before the user notices.
        let calibratorMaxTokens = 220
        let timeout: TimeInterval = 12

        if settings.modelProvider.usesAnthropicAPI {
            guard let url = URL(string: "\(settings.resolvedBaseURL)/v1/messages"),
                  !settings.resolvedBaseURL.isEmpty else {
                throw CalibratorError.notConfigured
            }
            let body: [String: Any] = [
                "model": settings.resolvedModelName,
                "system": "You output strict JSON only. No prose, no code fences.",
                "messages": [["role": "user", "content": prompt]],
                "max_tokens": calibratorMaxTokens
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
                throw CalibratorError.notConfigured
            }
            let body: [String: Any] = [
                "contents": [["role": "user", "parts": [["text": prompt]]]],
                "systemInstruction": ["parts": [["text": "You output strict JSON only. No prose, no code fences."]]],
                "generationConfig": ["responseMimeType": "application/json", "maxOutputTokens": calibratorMaxTokens]
            ]
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(credential, forHTTPHeaderField: "x-goog-api-key")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.timeoutInterval = timeout
            return req
        } else {
            // OpenAI-compatible family
            let baseURL = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !baseURL.isEmpty, let url = URL(string: "\(baseURL)/v1/chat/completions") else {
                throw CalibratorError.notConfigured
            }
            let model = settings.resolvedModelName
            let tokenKey = settings.openAIChatTokenParameterName
            var body: [String: Any] = [
                "model": model,
                "messages": [
                    ["role": "system", "content": "You output strict JSON only. No prose, no code fences."],
                    ["role": "user", "content": prompt]
                ],
                tokenKey: calibratorMaxTokens
            ]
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

    // MARK: - JSON Parsing (fail-open)

    private struct RawVerdict {
        let verdict: CalibratorVerdict
        let reasoning: String
        let assumption: String
    }

    private func parseVerdict(_ raw: String) async -> RawVerdict {
        let cleaned = raw
            .replacingOccurrences(of: "```json", with: "")
            .replacingOccurrences(of: "```", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let validate: ([String: Any]) -> [String] = { dict in
            var errs: [String] = []
            if (dict["verdict"] as? String) == nil { errs.append("Missing verdict.") }
            return errs
        }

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
                  "verdict": "necessary"|"preferable"|"unnecessary",
                  "reasoning": "<one sentence>",
                  "assumption": "<one sentence>"
                }
                """,
                validate: validate,
                context: "uncertainty_calibrator"
            )
        }

        guard let dict else {
            return RawVerdict(verdict: .necessary,
                              reasoning: "Calibrator unavailable (parse).",
                              assumption: "")
        }

        let verdictRaw = (dict["verdict"] as? String)?.lowercased() ?? "necessary"
        let verdict = CalibratorVerdict(rawValue: verdictRaw) ?? .necessary
        let reasoning = (dict["reasoning"] as? String) ?? ""
        let assumption = (dict["assumption"] as? String) ?? ""
        return RawVerdict(verdict: verdict, reasoning: reasoning, assumption: assumption)
    }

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
