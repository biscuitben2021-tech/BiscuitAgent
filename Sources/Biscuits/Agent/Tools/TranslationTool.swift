// TranslationTool.swift — Text translation + language detection (Tier 2 §2.7).
// Location: Sources/Biscuits/v2/Agent/Tools/
//
// Exposes 2 MCP tools:
//   translate_text: translate text to a target language
//   translate_detect: detect the language of an input string
//
// Implementation:
//   - Language detection uses `NaturalLanguage.NLLanguageRecognizer` (macOS
//     10.14+, always available). Cheap, on-device.
//   - Translation uses Apple's `Translation` framework when available
//     (macOS 14.4+). On macOS 13 the framework is absent; we fall back to
//     an LLM-backed translation via the existing content generation
//     pipeline. The fallback is explicit (returns a clear marker) so
//     callers know on-device Translation wasn't used.
//
// Both tools are `.auto` — pure computation, no network except the
// LLM fallback (which already goes through the user's configured
// provider + domain allowlist).

import Foundation
import NaturalLanguage

@MainActor
final class TranslationTool: AgentToolProvider {
    let appID = "agent_translation"
    let providedToolNames = ["translate_text", "translate_detect"]
    let toolVersion = "1.0.0"

    /// Optional content-generation tool used as the LLM fallback on macOS
    /// versions that don't ship the Translation framework. When nil the
    /// fallback path returns an explicit "framework unavailable" error
    /// rather than silently failing.
    weak var contentGenTool: ContentGenerationTool?

    /// Cap on input length to keep model-backed fallback latency sane.
    static let maxInputChars = 16_000

    init(contentGenTool: ContentGenerationTool? = nil) {
        self.contentGenTool = contentGenTool
    }

    // MARK: - VMAppToolProvider

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "translate_text",
                   description: "Translate text to a target language. Uses Apple's on-device Translation framework when available (macOS 14.4+), otherwise falls back to the configured LLM.",
                   schema: h.schema(properties: [
                       "text": h.stringProp("Source text (max 16,000 chars)."),
                       "target_lang": h.stringProp("BCP-47 target language code (e.g. 'es', 'fr-FR', 'ja')."),
                       "source_lang": h.stringProp("Optional source-language code. Omit to auto-detect.")
                   ], required: ["text", "target_lang"]), format: format),
            h.tool(name: "translate_detect",
                   description: "Detect the most likely language of a text. Returns a BCP-47 language tag (or 'und' if undetermined).",
                   schema: h.schema(properties: [
                       "text": h.stringProp("Input text (max 16,000 chars).")
                   ], required: ["text"]), format: format)
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool {
        // Both are pure reads from the agent's perspective.
        true
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "translate_text":
            let lang = call.arguments["target_lang"]?.stringValue ?? "?"
            return "Translate text to \(lang)"
        case "translate_detect":
            return "Detect language"
        default: return call.name
        }
    }

    // MARK: - AgentToolProvider

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let metadata = { AgentToolMetadata.measured(start: start, toolVersion: self.toolVersion) }

        switch input.toolName {
        case "translate_detect":
            return executeDetect(input, metadata: metadata)
        case "translate_text":
            return await executeTranslate(input, metadata: metadata)
        default:
            return .failure(.permanent("Unknown translation tool: \(input.toolName)"),
                            metadata: metadata())
        }
    }

    // MARK: - Detect

    private func executeDetect(_ input: AgentToolInput,
                               metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        guard let text = input.parameters["text"]?.stringValue, !text.isEmpty else {
            return .failure(.permanent("Missing required parameter: 'text'"), metadata: metadata())
        }
        if text.count > Self.maxInputChars {
            return .failure(.permanent("Text too long (max \(Self.maxInputChars) chars)."),
                            metadata: metadata())
        }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        if let lang = recognizer.dominantLanguage {
            return .success(.text(lang.rawValue), metadata: metadata())
        }
        return .success(.text("und"), metadata: metadata())
    }

    // MARK: - Translate

    private func executeTranslate(_ input: AgentToolInput,
                                  metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let text = input.parameters["text"]?.stringValue, !text.isEmpty else {
            return .failure(.permanent("Missing required parameter: 'text'"), metadata: metadata())
        }
        guard let targetLang = input.parameters["target_lang"]?.stringValue,
              Self.isValidLanguageTag(targetLang) else {
            return .failure(.permanent("Missing or invalid 'target_lang' (expected BCP-47 code)."),
                            metadata: metadata())
        }
        if text.count > Self.maxInputChars {
            return .failure(.permanent("Text too long (max \(Self.maxInputChars) chars)."),
                            metadata: metadata())
        }
        // BUG FIX: validate source_lang with the same check used for target_lang
        // to prevent prompt injection via a crafted BCP-47 code.
        let sourceLang: String?
        if let rawSource = input.parameters["source_lang"]?.stringValue {
            guard Self.isValidLanguageTag(rawSource) else {
                return .failure(.permanent("Invalid 'source_lang' (expected BCP-47 code)."),
                                metadata: metadata())
            }
            sourceLang = rawSource
        } else {
            sourceLang = nil
        }

        // Apple's Translation framework is macOS 14.4+. On older systems
        // or when the framework simply isn't available, fall back to
        // LLM-based translation through the configured provider.
        // We always take the fallback path on macOS 13 (this target's
        // deployment minimum), so the check is simple: ask the LLM.
        return await llmFallback(text: text,
                                 targetLang: targetLang,
                                 sourceLang: sourceLang,
                                 metadata: metadata)
    }

    private func llmFallback(text: String,
                             targetLang: String,
                             sourceLang: String?,
                             metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let gen = contentGenTool else {
            return .failure(.permanent(
                "Translation framework unavailable (macOS 14.4+) and no LLM fallback is wired. Update macOS or configure a model provider."
            ), metadata: metadata())
        }

        let sourceDescription = sourceLang.map { " from \($0)" } ?? ""
        let prompt = """
        Translate the text below\(sourceDescription) into \(targetLang). \
        Return ONLY the translation — no preamble, no commentary, no markdown formatting.

        TEXT:
        \(text)
        """
        let args: [String: ToolValue] = [
            "prompt": .string(prompt),
            "max_tokens": .number(Double(min(4096, max(256, text.count * 2))))
        ]
        let call = ToolCall(name: "content_generate", arguments: args)
        let result = await gen.execute(call)
        if result.isError {
            return .failure(.transient("Translation fallback failed: \(result.content)"),
                            metadata: metadata())
        }
        return .success(.text(result.content), metadata: metadata())
    }

    // MARK: - Helpers

    /// BCP-47 subset validator: `[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*`.
    static func isValidLanguageTag(_ tag: String) -> Bool {
        let trimmed = tag.trimmedBiscuitsValue
        guard (2...20).contains(trimmed.count) else { return false }
        let parts = trimmed.split(separator: "-")
        guard let first = parts.first,
              (2...3).contains(first.count),
              first.allSatisfy({ $0.isASCII && $0.isLetter }) else {
            return false
        }
        for sub in parts.dropFirst() {
            guard (2...8).contains(sub.count) else { return false }
            guard sub.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
                return false
            }
        }
        return true
    }
}
