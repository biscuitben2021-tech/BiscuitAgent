import Foundation

/// Self-repair layer for structured LLM output.
///
/// When an LLM emits JSON that fails to parse or fails to validate against an
/// expected schema, this service makes a small follow-up LLM call asking the
/// model to fix it. Used by tool-call argument parsing, plan generation, and
/// self-critique score extraction — all paths where weak local models (e.g.
/// Ollama 3B) frequently emit malformed output that would otherwise crash the
/// agent or be silently dropped.
///
/// The repair call:
///   * is tools-disabled,
///   * uses the same provider/model as the main chat,
///   * sends the invalid response as an assistant message and the error list
///     as a user message (per the design spec), and
///   * is retried up to `maxRetries` times before giving up.
///
/// Every attempt is logged to `AgentEventStore` so the audit panel can show
/// repair frequency per provider.
@MainActor
final class StructuredOutputRepair {
    private let settingsStore: BiscuitsSettingsStore
    private let session: URLSession
    weak var eventStore: AgentEventStore?

    /// Maximum number of follow-up repair calls before surfacing the error.
    var maxRetries: Int = 2

    init(settingsStore: BiscuitsSettingsStore,
         session: URLSession = .shared,
         eventStore: AgentEventStore? = nil) {
        self.settingsStore = settingsStore
        self.session = session
        self.eventStore = eventStore
    }

    // MARK: - Public API

    /// Parse and validate raw JSON against an optional JSON Schema. If parsing
    /// or validation fails, ask a small LLM to fix it. Returns the (possibly
    /// repaired) dictionary, or nil if every attempt failed.
    ///
    /// - Parameters:
    ///   - rawJSON: The raw JSON string emitted by the model.
    ///   - schema: Optional JSON Schema (e.g. an Anthropic `input_schema`). If
    ///     nil, only parseability is checked.
    ///   - context: Human-readable label for the audit log
    ///     (e.g. `"tool web_search"`).
    func repairJSON(
        rawJSON: String,
        schema: [String: Any]?,
        context: String
    ) async -> [String: Any]? {
        // Fast path: parses and (if a schema is supplied) validates.
        if let parsed = parseObject(rawJSON) {
            if let schema, let errors = validate(parsed, schema: schema), !errors.isEmpty {
                return await repairLoop(
                    invalid: rawJSON,
                    schemaText: schemaJSON(schema),
                    initialErrors: errors,
                    schemaForValidation: schema,
                    freeformValidate: nil,
                    context: context
                )
            }
            return parsed
        }

        // JSON didn't parse at all.
        return await repairLoop(
            invalid: rawJSON,
            schemaText: schema.flatMap { schemaJSON($0) },
            initialErrors: ["JSON failed to parse — invalid syntax."],
            schemaForValidation: schema,
            freeformValidate: nil,
            context: context
        )
    }

    /// Free-form repair for cases where the schema is described in prose
    /// rather than as JSON Schema (e.g. TaskPlanner / SelfCritique). The
    /// caller supplies a `validate` closure that returns a list of human
    /// readable error strings — empty means valid.
    func repairFreeformJSON(
        rawText: String,
        schemaDescription: String,
        validate: @escaping ([String: Any]) -> [String],
        context: String
    ) async -> [String: Any]? {
        if let parsed = parseObject(rawText) {
            let errors = validate(parsed)
            if errors.isEmpty { return parsed }
            return await repairLoop(
                invalid: rawText,
                schemaText: schemaDescription,
                initialErrors: errors,
                schemaForValidation: nil,
                freeformValidate: validate,
                context: context
            )
        }
        return await repairLoop(
            invalid: rawText,
            schemaText: schemaDescription,
            initialErrors: ["JSON failed to parse — invalid syntax."],
            schemaForValidation: nil,
            freeformValidate: validate,
            context: context
        )
    }

    // MARK: - Repair Loop

    /// Shared repair loop for both JSON-Schema and free-form callers. Either
    /// `schemaForValidation` or `freeformValidate` should be non-nil — if
    /// both are nil, only parseability is required.
    private func repairLoop(
        invalid: String,
        schemaText: String?,
        initialErrors: [String],
        schemaForValidation: [String: Any]?,
        freeformValidate: (([String: Any]) -> [String])?,
        context: String
    ) async -> [String: Any]? {
        var current = invalid
        var errors = initialErrors

        for attempt in 1...maxRetries {
            let prompt = buildRepairPrompt(errors: errors, schemaText: schemaText)
            let repaired: String?
            do {
                repaired = try await callRepairLLM(invalidResponse: current, errorPrompt: prompt)
            } catch {
                logRepairAttempt(context: context, attempt: attempt,
                                 succeeded: false, errorCode: "repair_request_failed",
                                 errors: errors)
                return nil
            }

            guard let raw = repaired, let parsed = parseObject(raw) else {
                errors = ["Repair attempt \(attempt) still produced unparseable JSON."]
                if let r = repaired { current = r }
                logRepairAttempt(context: context, attempt: attempt,
                                 succeeded: false, errorCode: "repair_unparseable",
                                 errors: errors)
                continue
            }

            // Validate against the appropriate validator.
            if let schema = schemaForValidation,
               let v = validate(parsed, schema: schema), !v.isEmpty {
                errors = v
                current = raw
                logRepairAttempt(context: context, attempt: attempt,
                                 succeeded: false, errorCode: "repair_invalid",
                                 errors: errors)
                continue
            }
            if let freeform = freeformValidate {
                let v = freeform(parsed)
                if !v.isEmpty {
                    errors = v
                    current = raw
                    logRepairAttempt(context: context, attempt: attempt,
                                     succeeded: false, errorCode: "repair_invalid",
                                     errors: errors)
                    continue
                }
            }

            logRepairAttempt(context: context, attempt: attempt,
                             succeeded: true, errorCode: "repair_succeeded",
                             errors: [])
            return parsed
        }
        // Exhausted retries.
        logRepairAttempt(context: context, attempt: maxRetries,
                         succeeded: false, errorCode: "repair_exhausted",
                         errors: errors)
        return nil
    }

    private func buildRepairPrompt(errors: [String], schemaText: String?) -> String {
        var p = """
        Your previous response failed to validate. Errors:
        \(errors.map { "- \($0)" }.joined(separator: "\n"))
        """
        if let schemaText, !schemaText.trimmedBiscuitsValue.isEmpty {
            p += "\n\nThe expected output must conform to:\n\(schemaText)"
        }
        p += "\n\nFix it and return ONLY valid JSON. No prose, no explanations, no markdown fences."
        return p
    }

    // MARK: - LLM Call

    /// Make a small follow-up LLM call to repair the invalid response.
    /// Tools-disabled. Mirrors `SelfCritiqueService.buildRequest`.
    private func callRepairLLM(invalidResponse: String, errorPrompt: String) async throws -> String? {
        let settings = settingsStore.settings
        guard settings.isModelConfigured else { return nil }
        let credential = try await resolveCredential(settings)
        let request = try buildRequest(
            invalidResponse: invalidResponse,
            errorPrompt: errorPrompt,
            settings: settings,
            credential: credential
        )
        let (data, resp) = try await session.data(for: request)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            return nil
        }
        return extractContent(data: data, settings: settings)
    }

    private func buildRequest(
        invalidResponse: String,
        errorPrompt: String,
        settings: BiscuitsSettings,
        credential: String
    ) throws -> URLRequest {
        let maxTokens = 512
        let timeout: TimeInterval = 30
        let systemPrompt = "You are a JSON repair tool. You output strict JSON only — no prose, no markdown, no code fences."

        if settings.modelProvider.usesAnthropicAPI {
            let base = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !base.isEmpty, let url = URL(string: "\(base)/v1/messages") else {
                throw AssistantServiceError.apiError("No API endpoint configured.")
            }
            // Anthropic requires the first message to use the "user" role.
            // Combine the invalid response and error prompt into a single
            // user message to satisfy the API constraint.
            let combinedUserMessage = """
            Your previous response was:
            \(invalidResponse)

            Errors:
            \(errorPrompt)
            """
            let body: [String: Any] = [
                "model": settings.resolvedModelName,
                "system": systemPrompt,
                "messages": [
                    ["role": "user", "content": combinedUserMessage]
                ],
                "max_tokens": maxTokens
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
            // URL query string so it can't leak via NSURLRequest logging,
            // Crash Report URLs, proxy access logs, or URLSession
            // instrumentation. (Fix for v2-H1.)
            guard let url = URL(string: "\(base)/v1beta/models/\(model):generateContent") else {
                throw AssistantServiceError.apiError("No API endpoint configured.")
            }
            let body: [String: Any] = [
                "contents": [
                    ["role": "model", "parts": [["text": invalidResponse]]],
                    ["role": "user", "parts": [["text": errorPrompt]]]
                ],
                "systemInstruction": ["parts": [["text": systemPrompt]]],
                "generationConfig": [
                    "responseMimeType": "application/json",
                    "maxOutputTokens": maxTokens
                ]
            ]
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(credential, forHTTPHeaderField: "x-goog-api-key")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.timeoutInterval = timeout
            return req
        } else {
            // OpenAI / OpenAI-compatible (Ollama, LM Studio, OpenRouter, DeepSeek…)
            let base = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !base.isEmpty, let url = URL(string: "\(base)/v1/chat/completions") else {
                throw AssistantServiceError.apiError("No API endpoint configured.")
            }
            let model = settings.resolvedModelName
            let tokenKey = settings.openAIChatTokenParameterName
            var body: [String: Any] = [
                "model": model,
                "messages": [
                    ["role": "system", "content": systemPrompt],
                    ["role": "assistant", "content": invalidResponse],
                    ["role": "user", "content": errorPrompt]
                ],
                tokenKey: maxTokens
            ]
            // Hint OpenAI-family providers to emit a JSON object; ignored by others.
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

    /// Mirrors `SelfCritiqueService.resolveCredential` — non-interactive,
    /// no OAuth refresh. Returns "" for local providers that don't need auth.
    private func resolveCredential(_ settings: BiscuitsSettings) async throws -> String {
        let key = settings.apiKey.trimmedBiscuitsValue
        if !key.isEmpty { return key }
        if let keychainKey = CredentialStore.shared.loadAPIKey(for: settings.modelProvider.rawValue),
           !keychainKey.trimmedBiscuitsValue.isEmpty {
            return keychainKey
        }
        return ""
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

    // MARK: - JSON Parsing

    /// Try to extract the first balanced JSON object from a (possibly noisy)
    /// string. Strips markdown code fences before scanning.
    func parseObject(_ raw: String) -> [String: Any]? {
        let trimmed = raw
            .replacingOccurrences(of: "```json", with: "")
            .replacingOccurrences(of: "```", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }

        // Fast path: try the whole string first.
        if let data = trimmed.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return dict
        }
        // Brace-balance scan for the first balanced { ... } object.
        guard let start = trimmed.firstIndex(of: "{") else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        var endIdx: String.Index?
        for i in trimmed[start...].indices {
            let c = trimmed[i]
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
        let slice = String(trimmed[start...end])
        guard let data = slice.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return dict
    }

    // MARK: - JSON Schema Validation

    /// Lightweight JSON Schema validator. Checks `type`, `required`, and
    /// per-property types. Returns nil if no errors, otherwise an array of
    /// human-readable error strings.
    func validate(_ value: [String: Any], schema: [String: Any]) -> [String]? {
        var errors: [String] = []
        if let typeAttr = schema["type"] as? String, typeAttr != "object" {
            errors.append("Expected top-level type 'object', got '\(typeAttr)'.")
        }
        if let required = schema["required"] as? [String] {
            for key in required where value[key] == nil {
                errors.append("Missing required property '\(key)'.")
            }
        }
        if let props = schema["properties"] as? [String: Any] {
            for (key, schemaForKey) in props {
                guard let v = value[key] else { continue }
                if let propSchema = schemaForKey as? [String: Any],
                   let expected = propSchema["type"] as? String,
                   !typeMatches(v, expected: expected) {
                    errors.append("Property '\(key)' should be '\(expected)' but got \(actualType(v)).")
                }
            }
        }
        return errors.isEmpty ? nil : errors
    }

    private func typeMatches(_ value: Any, expected: String) -> Bool {
        switch expected {
        case "string": return value is String
        case "number":
            // Check NSNumber first to exclude Bool (__NSCFBoolean has objCType "c").
            if let n = value as? NSNumber {
                let t = String(cString: n.objCType)
                return t != "c" // not Bool
            }
            return false
        case "integer":
            // JSON Schema integer: whole numbers only, no Bools, no floats.
            if let n = value as? NSNumber {
                let t = String(cString: n.objCType)
                if t == "c" { return false } // Bool
                if t == "d" || t == "f" {
                    // Accept Double only if it represents a whole number
                    let d = n.doubleValue
                    return d == d.rounded(.towardZero) && d.isFinite
                }
                return true // signed/unsigned integer types
            }
            return false
        case "boolean":
            if let n = value as? NSNumber {
                return String(cString: n.objCType) == "c"
            }
            return value is Bool
        case "array":  return value is [Any]
        case "object": return value is [String: Any]
        case "null":   return value is NSNull
        default:       return true // unknown type — don't fail validation
        }
    }

    private func actualType(_ value: Any) -> String {
        if value is String { return "string" }
        if value is [Any] { return "array" }
        if value is [String: Any] { return "object" }
        if value is NSNull { return "null" }
        if let n = value as? NSNumber {
            return String(cString: n.objCType) == "c" ? "boolean" : "number"
        }
        return "unknown"
    }

    private func schemaJSON(_ schema: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: schema,
                                                     options: [.prettyPrinted, .sortedKeys]),
              let s = String(data: data, encoding: .utf8) else { return nil }
        return s
    }

    // MARK: - Logging

    /// Log a single repair attempt to the event store. Uses `.error` event
    /// type with a `schema_repair` errorCode prefix; the `succeeded` metadata
    /// field distinguishes successful repairs from failed ones so the audit
    /// panel can compute repair-rate-by-provider.
    private func logRepairAttempt(
        context: String,
        attempt: Int,
        succeeded: Bool,
        errorCode: String,
        errors: [String]
    ) {
        let provider = settingsStore.settings.modelProvider.rawValue
        var meta: [String: String] = [
            "kind": "schema_repair",
            "context": context,
            "provider": provider,
            "attempt": String(attempt),
            "succeeded": succeeded ? "true" : "false"
        ]
        if !errors.isEmpty {
            meta["errors"] = errors.prefix(5).joined(separator: " | ")
        }
        let event = AgentEvent(
            type: .error,
            level: .audit,
            errorCode: errorCode,
            metadata: meta
        )
        eventStore?.log(event)
    }
}
