// DecisionJournalTool.swift — ADR-style agent decision capture
// (Tier 4 §4.12 per tooladd4-22-4:16plan.md).
//
// Four MCP tools, all `.auto` (agent writes its own reasoning):
//   decision_record  — store a decision (prompt + alternatives + chosen + reasoning)
//   decision_recall  — embedding-similarity lookup against the decision log
//   decision_review  — attach a consequence to a prior decision
//   decision_list    — chronological dump of the log (optionally since `since_date`)
//
// System-prompt injection:
//   `SystemPromptBuilder` exposes `setDecisionJournalBlock(_:)` as a static
//   dynamic block. `AssistantService` pulls the top-3 similar decisions
//   for the current user message and sets the block before each turn so
//   the agent sees its own past reasoning without an explicit recall call.

import Foundation

@MainActor
final class DecisionJournalTool: AgentToolProvider {
    let appID = "agent_decision_journal"
    let providedToolNames = [
        "decision_record",
        "decision_recall",
        "decision_review",
        "decision_list"
    ]
    let toolVersion = "1.0.0"

    private let store: DecisionStore

    /// Optional reference to the current conversation ID. Injected via
    /// `AssistantService` before each turn so recorded decisions can be
    /// tied back to the conversation that produced them.
    weak var activeConversationIDSource: ConversationIDProvider?

    init(store: DecisionStore) {
        self.store = store
    }

    // MARK: - VMAppToolProvider

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "decision_record",
                   description: "Record a consequential decision the agent is about to make. Stored with an embedding for later recall — use on architectural choices, tradeoff picks, and revert-vs-forward-fix calls.",
                   schema: h.schema(properties: [
                       "prompt": h.stringProp("The question being decided."),
                       "alternatives": ["type": "array",
                                        "description": "Array of {label, reason} objects the agent considered.",
                                        "items": ["type": "object",
                                                  "properties": [
                                                      "label": h.stringProp("Short name for the option."),
                                                      "reason": h.stringProp("Why it was considered.")
                                                  ],
                                                  "required": ["label", "reason"]]],
                       "chosen": h.stringProp("The option chosen (must match one of the alternatives' labels, or be a hybrid)."),
                       "reasoning": h.stringProp("Prose explaining why this choice beat the alternatives.")
                   ], required: ["prompt", "alternatives", "chosen", "reasoning"]),
                   format: format),
            h.tool(name: "decision_recall",
                   description: "Find past decisions similar to a query. Returns top-K by embedding cosine similarity.",
                   schema: h.schema(properties: [
                       "query": h.stringProp("Free-form text — usually the current question or decision prompt."),
                       "limit": h.intProp("Max results (default 5, max 20).")
                   ], required: ["query"]), format: format),
            h.tool(name: "decision_review",
                   description: "Attach a later-observed consequence to a prior decision. Used after the agent sees how a choice played out.",
                   schema: h.schema(properties: [
                       "decision_id": h.stringProp("ID returned by decision_record."),
                       "consequence_observed": h.stringProp("What happened downstream."),
                       "outcome": h.stringProp("One of: 'positive', 'neutral', 'negative'.")
                   ], required: ["decision_id", "consequence_observed", "outcome"]),
                   format: format),
            h.tool(name: "decision_list",
                   description: "List recent decisions newest-first. Optional `since_date` (ISO-8601) filters older entries.",
                   schema: h.schema(properties: [
                       "since_date": h.stringProp("Optional ISO-8601 timestamp. Entries older than this are omitted.")
                   ], required: []), format: format),
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool {
        toolName == "decision_recall" || toolName == "decision_list"
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "decision_record":
            return "Record decision: \(String((call.arguments["prompt"]?.stringValue ?? "").prefix(50)))"
        case "decision_recall":
            return "Recall: \(String((call.arguments["query"]?.stringValue ?? "").prefix(50)))"
        case "decision_review":
            return "Review decision: \(call.arguments["decision_id"]?.stringValue ?? "?")"
        case "decision_list":
            return "List decisions"
        default: return call.name
        }
    }

    // MARK: - AgentToolProvider

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let metadata = { AgentToolMetadata.measured(start: start, toolVersion: self.toolVersion) }
        switch input.toolName {
        case "decision_record": return await executeRecord(input, metadata: metadata)
        case "decision_recall": return await executeRecall(input, metadata: metadata)
        case "decision_review": return await executeReview(input, metadata: metadata)
        case "decision_list":   return await executeList(input, metadata: metadata)
        default:
            return .failure(.permanent("Unknown decision tool: \(input.toolName)"),
                            metadata: metadata())
        }
    }

    // MARK: - Implementations

    private func executeRecord(_ input: AgentToolInput,
                               metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let prompt = input.parameters["prompt"]?.stringValue,
              let chosen = input.parameters["chosen"]?.stringValue,
              let reasoning = input.parameters["reasoning"]?.stringValue,
              let altsRaw = input.parameters["alternatives"]?.arrayValue else {
            return .failure(.permanent("Missing prompt/chosen/reasoning/alternatives."),
                            metadata: metadata())
        }
        var alternatives: [DecisionAlternative] = []
        for v in altsRaw {
            guard let obj = v.objectValue,
                  let label = obj["label"]?.stringValue,
                  let reason = obj["reason"]?.stringValue else { continue }
            alternatives.append(DecisionAlternative(label: label, reason: reason))
        }
        guard !alternatives.isEmpty else {
            return .failure(.permanent("Alternatives array is empty or malformed."),
                            metadata: metadata())
        }
        let conversationID = activeConversationIDSource?.currentConversationID
        let decision = Decision(
            prompt: prompt,
            alternatives: alternatives,
            chosen: chosen,
            reasoning: reasoning,
            conversationID: conversationID
        )
        do {
            let stored = try await store.record(decision)
            return .success(.text(stored.id), metadata: metadata())
        } catch {
            return .failure(.transient("Failed to persist decision: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }

    private func executeRecall(_ input: AgentToolInput,
                               metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let query = input.parameters["query"]?.stringValue else {
            return .failure(.permanent("Missing 'query'"), metadata: metadata())
        }
        // Clamp in floating-point domain before converting to Int to avoid
        // a fatal trap on out-of-range values (Int(Double) traps on NaN/Inf/overflow).
        let rawLimit = input.parameters["limit"]?.doubleValue ?? 5
        let limit = Int(max(1, min(20, rawLimit.isFinite ? rawLimit : 5)))
        do {
            let hits = try await store.recall(query: query, limit: limit)
            if hits.isEmpty {
                return .success(.text("(no similar decisions)"), metadata: metadata())
            }
            let lines = hits.map { recall in
                let d = recall.decision
                let simPct = Int((recall.similarity * 100).rounded())
                return """
                - [\(d.id)] sim=\(simPct)% — \(String(d.prompt.prefix(160)))
                  chose: \(String(d.chosen.prefix(120)))
                  reasoning: \(String(d.reasoning.prefix(300)))
                """
            }
            return .success(.text(lines.joined(separator: "\n")), metadata: metadata())
        } catch {
            return .failure(.transient("Recall failed: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }

    private func executeReview(_ input: AgentToolInput,
                               metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let id = input.parameters["decision_id"]?.stringValue,
              let note = input.parameters["consequence_observed"]?.stringValue,
              let outcome = input.parameters["outcome"]?.stringValue else {
            return .failure(.permanent("Missing decision_id / consequence_observed / outcome"),
                            metadata: metadata())
        }
        let validOutcomes = Set(["positive", "neutral", "negative"])
        guard validOutcomes.contains(outcome) else {
            return .failure(.permanent("outcome must be 'positive', 'neutral', or 'negative'"),
                            metadata: metadata())
        }
        let consequence = DecisionConsequence(
            observedAt: Date(), note: note, outcome: outcome
        )
        do {
            try await store.recordConsequence(decisionID: id, consequence: consequence)
            return .success(.text("Consequence attached to \(id)."), metadata: metadata())
        } catch {
            return .failure(.transient("Failed to attach consequence: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }

    private func executeList(_ input: AgentToolInput,
                             metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        var since: Date? = nil
        if let s = input.parameters["since_date"]?.stringValue, !s.isEmpty {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            since = iso.date(from: s) ?? ISO8601DateFormatter().date(from: s)
            if since == nil {
                return .failure(.permanent("Invalid since_date (expected ISO-8601)"),
                                metadata: metadata())
            }
        }
        do {
            let list = try await store.list(since: since)
            if list.isEmpty {
                return .success(.text("(no decisions)"), metadata: metadata())
            }
            let iso = ISO8601DateFormatter()
            let lines = list.map { d in
                "- [\(d.id)] \(iso.string(from: d.timestamp)) \(d.chosen) — \(String(d.prompt.prefix(80)))"
            }
            return .success(.text(lines.joined(separator: "\n")), metadata: metadata())
        } catch {
            return .failure(.transient("Failed to list: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }

    // MARK: - System-prompt injection helper

    /// Format top-3 similar decisions as a prompt block for
    /// `SystemPromptBuilder.setDecisionJournalBlock(_:)`.
    static func formatForPrompt(_ hits: [DecisionRecall]) -> String? {
        let kept = hits.prefix(3)
        guard !kept.isEmpty else { return nil }
        var lines = ["## Relevant Past Decisions"]
        for recall in kept {
            let d = recall.decision
            lines.append("- **\(d.chosen)** — \(String(d.prompt.prefix(120)))")
            lines.append("  Why: \(String(d.reasoning.prefix(200)))")
        }
        lines.append("If any apply to the current turn, stay consistent with the chosen option unless you have a documented reason to deviate.")
        return lines.joined(separator: "\n")
    }
}

// MARK: - Conversation ID source

/// Tiny protocol so `DecisionJournalTool` can tie recorded decisions back
/// to the active conversation without dragging in a hard dependency on
/// `ChatViewModel` / `AssistantService`. The concrete source is wired in
/// `AppCoordinator.init`.
@MainActor
protocol ConversationIDProvider: AnyObject {
    var currentConversationID: String? { get }
}
