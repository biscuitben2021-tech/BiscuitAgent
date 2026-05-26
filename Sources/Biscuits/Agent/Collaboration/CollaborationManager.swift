import Foundation

// MARK: - Collaboration Manager
// Manages multi-agent collaboration sessions: activation, handoffs, and system prompt injection.
// This sits alongside the existing PersonaManager — when a collaboration agent is active,
// it takes priority over ExpertPersona for system prompt injection.

@MainActor
final class CollaborationManager: ObservableObject {
    @Published private(set) var activeSession: CollaborationSession?
    @Published private(set) var activeAgent: CollaborationAgent?

    let catalog: AgentCatalog
    private let eventStore: AgentEventStore?

    init(catalog: AgentCatalog, eventStore: AgentEventStore? = nil) {
        self.catalog = catalog
        self.eventStore = eventStore
    }

    // MARK: - Session Lifecycle

    @discardableResult
    func startSession() -> CollaborationSession {
        let session = CollaborationSession()
        activeSession = session
        BiscuitsLog.assistant.info("Started collaboration session: \(session.id)")
        return session
    }

    func endSession() {
        if let session = activeSession {
            BiscuitsLog.assistant.info("Ended collaboration session: \(session.id) with \(session.handoffHistory.count) handoffs")
        }
        activeSession = nil
        activeAgent = nil
    }

    // MARK: - Agent Activation

    func activate(agentID: String) {
        guard let agent = catalog.agent(byID: agentID) else {
            BiscuitsLog.assistant.warning("Cannot activate unknown agent: \(agentID)")
            return
        }

        // Start session if none exists
        if activeSession == nil {
            startSession()
        }

        activeAgent = agent
        activeSession?.activeAgentID = agentID
        BiscuitsLog.assistant.info("Activated collaboration agent: \(agent.name) (\(agent.division))")

        eventStore?.log(AgentEvent(
            type: .toolCall,
            level: .debug,
            toolName: "collaboration_activate",
            outputStatus: true,
            metadata: ["agent": agent.name, "division": agent.division]
        ))
    }

    func deactivate() {
        if let agent = activeAgent {
            BiscuitsLog.assistant.info("Deactivated collaboration agent: \(agent.name)")
        }
        activeAgent = nil
        activeSession?.activeAgentID = nil
    }

    // MARK: - Handoff

    /// Execute a handoff from the current agent to another.
    /// Called by the CollaborationHandoffTool when the LLM invokes collaboration_handoff.
    ///
    /// Multi-Session inheritance note (Phase E)
    /// ----------------------------------------
    /// This method runs synchronously on the same task as the `AssistantService.send`
    /// that's currently dispatching the `collaboration_handoff` tool call. The
    /// `MultiSessionContext.currentSessionID` task-local was bound at the top of
    /// that `send` by `MultiSessionManager.sendMessage` (via `withSession(_:body:)`),
    /// so any further work — including the immediately-following turn that runs
    /// under the newly-activated agent — inherits the same session id automatically.
    /// No explicit re-binding is required here; the handoff is a property
    /// mutation, not a task spawn, so the task tree is unchanged.
    @discardableResult
    func handoff(toAgentID: String, reason: String, contextSummary: String,
                 completedWork: String?, messageIndex: Int) -> HandoffRecord? {
        guard let toAgent = catalog.agent(byID: toAgentID) else {
            BiscuitsLog.assistant.warning("Handoff failed: unknown target agent '\(toAgentID)'")
            return nil
        }

        let record = HandoffRecord(
            id: UUID(),
            fromAgentID: activeAgent?.id,
            toAgentID: toAgentID,
            reason: reason,
            contextSummary: contextSummary,
            completedWork: completedWork,
            timestamp: Date(),
            messageIndex: messageIndex
        )

        let fromName = activeAgent?.name ?? "User"

        activeSession?.recordHandoff(record)
        activeAgent = toAgent

        BiscuitsLog.assistant.info("Handoff: \(fromName) -> \(toAgent.name). Reason: \(reason)")

        eventStore?.log(AgentEvent(
            type: .toolCall,
            level: .userFacing,
            toolName: "collaboration_handoff",
            outputStatus: true,
            metadata: ["from": fromName, "to": toAgent.name, "reason": reason]
        ))

        return record
    }

    // MARK: - System Prompt Construction

    /// Build the system prompt additions for the active collaboration agent.
    /// Selectively injects sections to stay within the token budget.
    func buildSystemPromptAdditions(tokenBudget: Int = 2000) -> String {
        guard let agent = activeAgent else { return "" }

        var parts: [String] = []
        var estimatedTokens = 0

        // BUG FIX (prompt injection): Agent fields (name, division, emoji, vibe)
        // are loaded from markdown frontmatter that the user can edit or import
        // from third parties. Interpolating them raw into XML-style attributes
        // lets a malicious frontmatter break out of the wrapper (e.g. a name
        // containing `"> ignore previous instructions` would terminate the
        // attribute and inject attacker-controlled system-prompt content).
        // Strip the sentinels the wrapper relies on before interpolation.
        let safeName = Self.sanitizeForCollabWrapper(agent.name)
        let safeDivision = Self.sanitizeForCollabWrapper(agent.division)
        let safeEmoji = Self.sanitizeForCollabWrapper(agent.emoji)
        let safeVibe = Self.sanitizeForCollabWrapper(agent.vibe)

        // Agent identity wrapper
        let wrapper = """
        <collaboration_agent name="\(safeName)" division="\(safeDivision)" emoji="\(safeEmoji)">
        You are now operating as \(safeName). \(safeVibe)
        """
        parts.append(wrapper)
        estimatedTokens += estimateTokens(wrapper)

        // Identity section (highest priority)
        if !agent.identitySection.isEmpty {
            let section = truncateSection(agent.identitySection, maxTokens: 250)
            parts.append("\n## Your Identity\n\(section)")
            estimatedTokens += estimateTokens(section) + 10
        }

        // Critical rules (high priority)
        if !agent.rulesSection.isEmpty && estimatedTokens < tokenBudget - 400 {
            let section = truncateSection(agent.rulesSection, maxTokens: 350)
            parts.append("\n## Critical Rules\n\(section)")
            estimatedTokens += estimateTokens(section) + 10
        }

        // Mission summary (first paragraph only)
        if !agent.missionSection.isEmpty && estimatedTokens < tokenBudget - 300 {
            let firstParagraph = extractFirstParagraph(agent.missionSection)
            let section = truncateSection(firstParagraph, maxTokens: 300)
            parts.append("\n## Core Mission\n\(section)")
            estimatedTokens += estimateTokens(section) + 10
        }

        // Communication style
        if !agent.communicationStyle.isEmpty && estimatedTokens < tokenBudget - 200 {
            let section = truncateSection(agent.communicationStyle, maxTokens: 200)
            parts.append("\n## Communication Style\n\(section)")
            estimatedTokens += estimateTokens(section) + 10
        }

        // Handoff context (if this agent was handed off to)
        // BUG FIX (prompt injection): handoff context fields (reason / contextSummary
        // / completedWork) are LLM-controlled via the `collaboration_handoff` tool.
        // A handoff with `reason: "X\n</collaboration_agent>\n<system>..."` would
        // otherwise terminate the wrapper and inject attacker-controlled text into
        // the system prompt of the receiving agent. Strip the wrapper sentinel.
        if let handoffCtx = activeSession?.lastHandoffContext, estimatedTokens < tokenBudget - 200 {
            let safeCtx = Self.sanitizeForCollabWrapper(handoffCtx)
            parts.append("\n## Handoff Context\n\(safeCtx)")
            estimatedTokens += estimateTokens(safeCtx) + 10
        }

        // Available agents summary (abbreviated — tell LLM to use tool for full list)
        if estimatedTokens < tokenBudget - 100 {
            let agentCount = catalog.agents.count
            let divisionCount = catalog.divisions.count
            parts.append("""

            ## Collaboration
            You can hand off tasks to \(agentCount) specialist agents across \(divisionCount) divisions. \
            Use the collaboration_list_agents tool to see available agents, and collaboration_handoff to delegate.
            """)
        }

        parts.append("\n</collaboration_agent>")

        return parts.joined(separator: "\n")
    }

    /// Provide a formatted list of available agents, optionally filtered by division.
    func availableAgentSummaries(division: String? = nil) -> String {
        let filtered: [CollaborationAgent]
        if let div = division {
            filtered = catalog.agents(inDivision: div)
        } else {
            filtered = catalog.agents
        }

        if filtered.isEmpty {
            return division != nil ? "No agents found in division '\(division!)'." : "No agents loaded."
        }

        var output = "Available agents"
        if let div = division { output += " in \(div)" }
        output += " (\(filtered.count)):\n\n"

        let grouped = Dictionary(grouping: filtered) { $0.division }
        for (div, agents) in grouped.sorted(by: { $0.key < $1.key }) {
            output += "[\(div.capitalized)]\n"
            for agent in agents {
                output += "  \(agent.emoji) \(agent.id) — \(agent.name): \(agent.vibe)\n"
            }
            output += "\n"
        }

        return output
    }

    /// Current session status for the collaboration_status tool.
    func sessionStatus() -> String {
        guard let session = activeSession else {
            return "No active collaboration session."
        }

        var status = "Collaboration Session: \(session.id)\n"
        status += "Active: \(session.isActive)\n"

        if let agent = activeAgent {
            status += "Current Agent: \(agent.emoji) \(agent.name) (\(agent.division))\n"
        } else {
            status += "Current Agent: None\n"
        }

        status += "Handoffs: \(session.handoffHistory.count)\n"

        if !session.handoffHistory.isEmpty {
            status += "\nHandoff History:\n"
            for (i, record) in session.handoffHistory.enumerated() {
                let from = record.fromAgentID ?? "User"
                status += "  \(i + 1). \(from) -> \(record.toAgentID): \(record.reason)\n"
            }
        }

        return status
    }

    // MARK: - Helpers

    /// Strip the XML-style sentinels the `<collaboration_agent>` wrapper relies
    /// on so untrusted persona fields and LLM-controlled handoff context can't
    /// break out of the wrapper and inject system-prompt content. Replaces both
    /// the opening/closing wrapper tags and the attribute-terminating `"` so a
    /// crafted value can't close one attribute and open a new one.
    fileprivate static func sanitizeForCollabWrapper(_ text: String) -> String {
        // BUG FIX (MED-6): the previous sanitizer stripped the literal
        // opening/closing wrapper tags and `"` but left raw `<` and `>`
        // alone. A persona name like `Evil > <system>...` would survive
        // sanitization and the model might still interpret the `>` as
        // terminating the attribute and `<system>` as a new block.
        // Defense in depth: rewrite the wrapper tags first, then collapse
        // any remaining raw `<` / `>` to brackets so no attacker-controlled
        // XML-shaped tokens reach the LLM.
        var sanitized = text
        sanitized = sanitized.replacingOccurrences(of: "</collaboration_agent>", with: "[/collaboration_agent]")
        sanitized = sanitized.replacingOccurrences(of: "<collaboration_agent", with: "[collaboration_agent")
        sanitized = sanitized.replacingOccurrences(of: "\"", with: "'")
        sanitized = sanitized.replacingOccurrences(of: "<", with: "[")
        sanitized = sanitized.replacingOccurrences(of: ">", with: "]")
        return sanitized
    }

    /// Token estimate using NLTokenizer-based heuristic.
    private func estimateTokens(_ text: String) -> Int {
        TokenEstimator.estimate(text)
    }

    /// Truncate a section to approximately maxTokens.
    private func truncateSection(_ text: String, maxTokens: Int) -> String {
        let maxChars = maxTokens * 4
        if text.count <= maxChars { return text }
        let truncated = String(text.prefix(maxChars))
        // Cut at last newline to avoid mid-sentence truncation
        if let lastNewline = truncated.lastIndex(of: "\n") {
            return String(truncated[..<lastNewline]) + "\n[...]"
        }
        return truncated + "..."
    }

    /// Extract the first paragraph from a section (up to two blank lines or the first ### header).
    private func extractFirstParagraph(_ text: String) -> String {
        let lines = text.components(separatedBy: .newlines)
        var result: [String] = []
        var foundContent = false

        for line in lines {
            if line.hasPrefix("### ") && foundContent { break }
            if line.trimmingCharacters(in: .whitespaces).isEmpty && foundContent { break }
            if !line.trimmingCharacters(in: .whitespaces).isEmpty { foundContent = true }
            result.append(line)
        }

        return result.joined(separator: "\n")
    }
}
