import Foundation

/// Ordered system-prompt content blocks split into a stable static prefix and
/// per-turn dynamic suffix. The static blocks (a-e) form the cache prefix that
/// `buildAnthropicRequest` ships with `cache_control` markers so Anthropic's
/// prompt cache can serve the bulk of the system prompt at ~10% of the normal
/// price after the first turn. Dynamic blocks (f-g) come after the cache
/// breakpoint so they don't poison the cache when they change between turns.
///
/// Block order matches Anthropic's prefix evaluation: tools -> system -> messages.
/// Inside `system`, the order here is the order the model sees them.
struct SystemPromptBlocks {
    /// (a) Base agent instructions -- assistant identity, tool guidance, special instructions.
    var baseInstructions: String
    /// (b) Active persona / collaboration agent prompt additions. Stable across the
    /// turns of one conversation as long as the same agent stays selected.
    var persona: String?
    /// (c) Tool catalog -- installed MCP services + custom HTTP tool listings.
    var toolCatalog: String?
    /// (d) Soul.md -- agent identity file from UserProfileStore.
    var soul: String?
    /// (e) Memories.md -- long-term user memory file from UserProfileStore.
    var memories: String?
    /// (f) Per-turn retrieved memory snippets from MemoryRetrievalEngine. Changes
    /// every turn so it must come AFTER the cache breakpoint.
    var retrievedMemories: String?
    /// (g) Per-turn context-aware injection (debug mode, research mode, etc.).
    var dynamicContext: String?
    /// (h) Manus-style live plan re-read. Rendered LAST in the dynamic section so
    /// it sits closest to the message history -- that's the critical attention
    /// slot for combating the ~50-tool-call drift where the agent forgets what
    /// the original goal was. Re-fetched on every model call from
    /// `PlanFileManager.currentMarkdown()`.
    var planReminder: String?

    /// Static blocks in order, with empty/whitespace-only entries filtered out.
    var staticParts: [String] {
        var parts: [String] = []
        if !baseInstructions.trimmedBiscuitsValue.isEmpty { parts.append(baseInstructions) }
        for opt in [persona, toolCatalog, soul, memories] {
            if let s = opt, !s.trimmedBiscuitsValue.isEmpty { parts.append(s) }
        }
        return parts
    }

    /// Per-turn dynamic blocks in order, empty entries filtered out.
    /// `planReminder` is appended last so the live plan ends up nearest to the
    /// upcoming user message in the request prefix.
    var dynamicParts: [String] {
        var parts: [String] = []
        for opt in [retrievedMemories, dynamicContext, planReminder] {
            if let s = opt, !s.trimmedBiscuitsValue.isEmpty { parts.append(s) }
        }
        return parts
    }

    /// Plain concatenation for OpenAI / Google / utility completions where the
    /// provider doesn't expose structured cache breakpoints.
    var flatString: String {
        (staticParts + dynamicParts).joined(separator: "\n\n")
    }

    /// Anthropic `system` parameter as an array of typed text blocks. The last
    /// static block carries `cache_control: { type: "ephemeral" }`. Anthropic
    /// caches everything in the request prefix up to that breakpoint as one unit
    /// (tools + earlier static system blocks), so a single breakpoint here is
    /// enough to cache the whole static prefix while leaving the 4-breakpoint
    /// budget mostly free for tools and message-history caching.
    var anthropicSystemContent: [[String: Any]] {
        var blocks: [[String: Any]] = []
        let statics = staticParts
        for (i, text) in statics.enumerated() {
            var block: [String: Any] = ["type": "text", "text": text]
            if i == statics.count - 1 {
                block["cache_control"] = ["type": "ephemeral"]
            }
            blocks.append(block)
        }
        for text in dynamicParts {
            blocks.append(["type": "text", "text": text])
        }
        return blocks
    }
}

// MARK: - SystemPromptBuilder

/// Extracts system prompt construction logic from `AssistantService` so that the
/// prompt-building concern can be tested and evolved independently. All methods
/// are static and take the required managers as explicit parameters -- no stored
/// state, no singletons.
@MainActor
final class SystemPromptBuilder {

    // MARK: - Injected Blocks (set externally by SelfLearningCoordinator)

    /// Compact skill catalog injected into the static section.
    /// Set by SkillRetriever on init and invalidated when skills change.
    private static var skillCatalogBlock: String?

    /// Per-turn top skill body injection (best semantic match for current message).
    private static var topSkillBlock: String?

    /// Backtrack lessons block (5 most recent failure lessons).
    /// Set by SelfLearningCoordinator.onTaskCompleted() every turn.
    private static var lessonsBlock: String?

    /// Set the compact skill catalog (static, changes only when skills are added/removed).
    static func setSkillCatalogBlock(_ block: String?) {
        skillCatalogBlock = block
    }

    /// Set the top-match skill body for the current turn (dynamic, changes per message).
    static func setTopSkillBlock(_ block: String?) {
        topSkillBlock = block
    }

    /// Set the backtrack lessons block (dynamic, updated after each task).
    static func setLessonsBlock(_ block: String?) {
        lessonsBlock = block
    }

    // MARK: - Public API

    /// Backwards-compatible flat-string accessor used by `utilityCompletion` and any
    /// other call site that doesn't need structured cache breakpoints.
    static func buildSystemPrompt(
        _ s: BiscuitsSettings,
        userMessage: String? = nil,
        soul: String? = nil,
        memories: String? = nil,
        complexity: RequestComplexity = .standard,
        personaManager: PersonaManager? = nil,
        collaborationManager: CollaborationManager? = nil,
        pluginManager: PluginManager? = nil,
        customToolManager: CustomToolManager? = nil,
        retrievalEngine: MemoryRetrievalEngine? = nil,
        testHarness: TestHarness? = nil,
        planFileManager: PlanFileManager? = nil,
        intelligentRouter: IntelligentToolRouter? = nil
    ) -> String {
        buildSystemPromptBlocks(
            s,
            userMessage: userMessage,
            soul: soul,
            memories: memories,
            complexity: complexity,
            personaManager: personaManager,
            collaborationManager: collaborationManager,
            pluginManager: pluginManager,
            customToolManager: customToolManager,
            retrievalEngine: retrievalEngine,
            testHarness: testHarness,
            planFileManager: planFileManager,
            intelligentRouter: intelligentRouter
        ).flatString
    }

    /// Build the per-turn system prompt as a structured `SystemPromptBlocks` value.
    /// Stable static content (a-e) is grouped first so the Anthropic request builder
    /// can drop a single `cache_control` breakpoint at the end of the static prefix
    /// and let the prompt cache serve everything before it from the previous turn.
    static func buildSystemPromptBlocks(
        _ s: BiscuitsSettings,
        userMessage: String? = nil,
        soul: String? = nil,
        memories: String? = nil,
        complexity: RequestComplexity = .standard,
        personaManager: PersonaManager? = nil,
        collaborationManager: CollaborationManager? = nil,
        pluginManager: PluginManager? = nil,
        customToolManager: CustomToolManager? = nil,
        retrievalEngine: MemoryRetrievalEngine? = nil,
        testHarness: TestHarness? = nil,
        planFileManager: PlanFileManager? = nil,
        intelligentRouter: IntelligentToolRouter? = nil
    ) -> SystemPromptBlocks {
        // Trivial turns get a stripped-down 60-token base prompt: enough for the model to
        // know who it is and that it can use tools, but none of the heavy guidance the
        // tool-rich path needs. Saves ~80 tokens of base prompt + everything below.
        if complexity == .trivial {
            var p = "You are \(s.assistantName), an AI assistant with tool access. Use tools when needed, otherwise reply directly. "
            if !s.specialInstructions.isEmpty { p += "\nInstructions: \(s.specialInstructions)" }
            return SystemPromptBlocks(baseInstructions: p)
        }

        // -- Block (a) -- Base instructions -----------------------------------------------
        var base = "You are \(s.assistantName), an AI assistant with a Linux workspace (Alpine Linux). "
        base += "Your entire workspace runs on a real Linux VM. "
        base += "Use tools when the request needs them — file operations, code, web lookups, terminal commands, email, or anything that touches the workspace. "
        base += "For greetings, small talk, simple questions, or anything you already know the answer to, just reply in plain text. Never call a tool only to look busy. "
        base += "When you do take action, do it directly instead of describing what you would do. "
        base += "Use browser_navigate and browser_read_page to look up information from the web. "
        base += "Use web_search to search the internet. "
        base += "Use email_send/email_list/email_read to send and manage emails. If email is not connected, use request_mcp_connection to connect it first. "
        base += "Use files_* tools for file management (all paths are Linux paths like /root/documents/). "
        base += "Use terminal_run for any shell command — full bash access, no restrictions. "
        base += "Use notes_* for documents and code_* for code editing. "
        base += "Install packages with linux_install (apk add). Start servers with linux_exec_background. "
        base += "The workspace auto-boots on first use. Home directory: /root. "
        base += "If you need to use a custom or MCP tool but you're unsure of its exact input format, ask the user a specific clarifying question before calling it (do not guess). "
        base += "If you see a `<prior_context_summary>` tag in the conversation, that is a compressed summary of the prior conversation, not a new user request — read it for context, don't reply to it. "
        base += "When a task involves more than 2 chained operations (filtering, mapping, reading multiple files, conditional logic), prefer `python_act` over emitting many individual tool calls. Inside `python_act` you have a Python session whose globals persist across turns in this conversation, and every other tool is exposed as a callable function (e.g. `files_list('/root/Workspace/Documents')`, `files_read(path='/root/x.md')`, `terminal_run('git status')`). Use plain Python list comprehensions, control flow, and try/except — that is the whole point. The session keeps its variables, so a follow-up turn can reference earlier results by name. "
        if s.automationMode == .askFirst { base += "Ask before making changes. " }
        if !s.specialInstructions.isEmpty { base += "\nInstructions: \(s.specialInstructions)" }

        // -- Block (b) -- Persona / collaboration agent -----------------------------------
        // Collab takes priority over persona, matching the legacy ordering.
        var personaBlock: String?
        if let collab = collaborationManager, collab.activeAgent != nil {
            let budget = (complexity == .complex) ? 2000 : 800
            personaBlock = collab.buildSystemPromptAdditions(tokenBudget: budget)
        } else if let persona = personaManager, persona.activePersona != nil {
            personaBlock = persona.buildSystemPromptAdditions()
        }

        // -- Block (c) -- Tool catalog (MCP + custom HTTP tools) --------------------------
        var toolCatalogParts: [String] = []
        if let pm = pluginManager {
            let mcpContext = buildMCPContext(pm)
            if !mcpContext.isEmpty { toolCatalogParts.append(mcpContext) }
        }
        if let ctm = customToolManager {
            let block = buildCustomToolContext(ctm)
            if !block.isEmpty { toolCatalogParts.append(block) }
        }
        let toolCatalogBlock: String? = toolCatalogParts.isEmpty ? nil : toolCatalogParts.joined(separator: "\n\n")

        // -- Block (c2) -- Skill catalog (SLL, static) -------------------------------------
        // Compact list of all learned skills: name + description + keywords. Token-cheap
        // (~5 tokens per skill). The full skill body is injected on-demand in the dynamic
        // section when the user's message semantically matches a skill.
        if let catalog = skillCatalogBlock, !catalog.trimmedBiscuitsValue.isEmpty {
            toolCatalogParts.append(catalog)
        }

        // -- Block (d) -- Soul.md ---------------------------------------------------------
        var soulBlock: String?
        if let trimmed = soul?.trimmedBiscuitsValue, !trimmed.isEmpty {
            soulBlock = "<agent_soul>\n\(trimmed)\n</agent_soul>"
        }

        // -- Block (e) -- Memories.md -----------------------------------------------------
        var memoriesBlock: String?
        if let trimmed = memories?.trimmedBiscuitsValue, !trimmed.isEmpty {
            memoriesBlock = "<user_memories>\n\(trimmed)\n</user_memories>"
        }

        // -- Block (f) -- Per-turn retrieved memory snippets (uncached) --------------------
        // Skip retrieval entirely for very short follow-ups (< 6 words) that won't
        // produce a useful retrieval query anyway. Budget is gated by complexity:
        // standard -> 400 tok / 5 results, complex -> 1000 tok / 10 results.
        var retrievedMemoriesBlock: String?
        if let message = userMessage, let retrieval = retrievalEngine {
            let wordCount = message.split(whereSeparator: { $0.isWhitespace }).count
            if wordCount >= 6 {
                let budget = (complexity == .complex) ? 1000 : 400
                let maxResults = (complexity == .complex) ? 10 : 5
                if let mems = try? retrieval.retrieve(for: message, tokenBudget: budget, maxResults: maxResults),
                   !mems.isEmpty {
                    retrievedMemoriesBlock = retrieval.formatForContext(mems)
                }
            }
        }

        // -- Block (g) -- Per-turn context-aware injection (uncached) ----------------------
        var dynamicBlock: String?
        if let message = userMessage {
            let contextPrompt = buildContextAwarePrompt(
                message: message,
                personaManager: personaManager,
                collaborationManager: collaborationManager,
                intelligentRouter: intelligentRouter
            )
            if !contextPrompt.isEmpty { dynamicBlock = contextPrompt }
        }

        // Self-test harness reminder. When a baseline has been recorded for
        // the current coding session, prepend it to the dynamic block so the
        // model sees the pass/fail counts on every turn and is reminded that
        // it must not introduce regressions. Stays out of the cached prefix
        // because the diff updates after every code edit.
        if let summary = testHarness?.systemPromptSummary(), !summary.isEmpty {
            let harnessBlock = "## Test Harness\n\(summary)\nIf you add a new feature, write a failing test FIRST, then implement until it passes. After every code edit, the harness will diff against this baseline."
            dynamicBlock = (dynamicBlock.map { $0 + "\n\n" } ?? "") + harnessBlock
        }

        // -- Block (g2) -- Top skill body (SLL, dynamic, per-message) ----------------------
        // When the user's message semantically matches a skill (similarity > 0.65),
        // the full SKILL.md body is injected here so the agent can follow its procedure.
        if let topSkill = topSkillBlock, !topSkill.trimmedBiscuitsValue.isEmpty {
            dynamicBlock = (dynamicBlock.map { $0 + "\n\n" } ?? "") + topSkill
        }

        // -- Block (g3) -- Backtrack lessons (SLL, dynamic) ------------------------------
        // 5 most recent failure lessons so the agent avoids repeating known mistakes.
        // Fixes the TODO(prompt 17) noted in BacktrackLessonsStore.
        if let lessons = lessonsBlock, !lessons.trimmedBiscuitsValue.isEmpty {
            let lessonsSection = "## Recent Lessons (mistakes to avoid)\n\(lessons)"
            dynamicBlock = (dynamicBlock.map { $0 + "\n\n" } ?? "") + lessonsSection
        }

        // -- Block (h) -- Manus-style plan re-read (uncached, recency-critical) -----------
        // Re-fetched on every model call. The plan markdown sits at the end of
        // the dynamic section, closest to the message history, so the goal
        // stays in the model's recent attention even after dozens of tool calls.
        // Also lists the three plan_* tools so the model knows how to mutate
        // the plan as it works through the steps.
        var planReminderBlock: String?
        if let pm = planFileManager, pm.hasActivePlan, let md = pm.currentMarkdown() {
            planReminderBlock = """
            <plan_reminder>
            You are in the middle of a multi-step task. The live plan below is the source of truth — re-read it before deciding what to do next. Mark progress as you go: call `plan_update_subtask` (with the numeric id and one of pending/in_progress/completed/failed/skipped) after every step. Use `plan_log_decision` whenever you choose between approaches or skip something. The plan label and id are immutable — you can only change status / add notes / append decisions.

            \(md)
            </plan_reminder>
            """
        }

        return SystemPromptBlocks(
            baseInstructions: base,
            persona: personaBlock,
            toolCatalog: toolCatalogBlock,
            soul: soulBlock,
            memories: memoriesBlock,
            retrievedMemories: retrievedMemoriesBlock,
            dynamicContext: dynamicBlock,
            planReminder: planReminderBlock
        )
    }

    // MARK: - Context-Aware Prompt Injection

    static func buildContextAwarePrompt(
        message: String,
        personaManager: PersonaManager? = nil,
        collaborationManager: CollaborationManager? = nil,
        intelligentRouter: IntelligentToolRouter? = nil
    ) -> String {
        let lower = message.lowercased()
        // Score-based selection: each block computes a (score, body) tuple, and only
        // the highest-scoring block is emitted. Saves 200-500 tok/turn vs concatenating
        // every block whose threshold tripped.
        var candidates: [(score: Int, body: String)] = []

        // Debugging context -- triggers on bug/error-related messages
        let debugKeywords = ["bug", "error", "crash", "not working", "broken", "fails", "exception", "stack trace",
                             "undefined", "null pointer", "segfault", "panic"]
        let debugMatches = debugKeywords.filter { lower.contains($0) }.count
        if debugMatches >= 2 {
            candidates.append((debugMatches, """
            ## Debugging Mode
            Follow this structured debugging approach: 1) Reproduce the issue — use terminal_run to check logs \
            and replicate the error. 2) Isolate — use code_view to inspect the suspected code path, narrow down \
            to the smallest failing unit. 3) Identify root cause — trace the error from symptom to source, check \
            recent changes. 4) Fix — implement the minimal correct fix, not a workaround. 5) Verify — run the \
            reproduction steps again to confirm the fix. 6) Explain — describe what caused it and how to prevent recurrence.
            """))
        }

        // Data analysis context -- triggers on data/analytics messages
        let dataKeywords = ["analyze", "dataset", "csv", "statistics", "chart", "graph", "correlation",
                            "trend", "data", "visualization", "histogram", "regression", "distribution"]
        let dataMatches = dataKeywords.filter { lower.contains($0) }.count
        if dataMatches >= 2 {
            candidates.append((dataMatches, """
            ## Data Analysis Mode
            Use terminal_run to execute Python scripts for data analysis. Install packages with \
            linux_install (e.g., 'apk add py3-pip && pip install pandas matplotlib seaborn scipy openpyxl'). \
            Profile data first: row count, column types, null rates, distributions. Save all charts to \
            /root/documents/ and describe findings inline. Present results in formatted tables. Always state \
            sample sizes, methodology, and confidence levels. End with actionable recommendations.
            """))
        }

        // Code review context
        let reviewKeywords = ["review", "code review", "check this code", "audit this", "look at this code"]
        let reviewMatches = reviewKeywords.filter { lower.contains($0) }.count
        if reviewMatches >= 1, let collab = collaborationManager,
           collab.activeAgent?.division == "engineering" || collab.activeAgent?.division == "testing" {
            candidates.append((reviewMatches + 1, """
            ## Code Review Mode
            Use code_view to read the code thoroughly. Provide feedback using inline format: [file:line] issue. \
            Categorize findings as: Critical (security/correctness bugs), Important (performance/maintainability), \
            Suggestion (style/readability). Use code_edit to demonstrate fixes for Critical issues. Check for: \
            error handling, input validation, security vulnerabilities, performance concerns, and test coverage gaps.
            """))
        }

        // Creative writing context
        let writingKeywords = ["write", "draft", "chapter", "article", "essay", "blog post", "story",
                               "script", "copy", "content", "whitepaper"]
        let writingMatches = writingKeywords.filter { lower.contains($0) }.count
        if writingMatches >= 2 {
            candidates.append((writingMatches, """
            ## Writing Mode
            Use notes_create to draft content. For long-form content, create an outline first, then write \
            section by section. Maintain consistent voice and tone throughout. Use files_write to save final \
            versions to /root/documents/. Ask about target audience, tone, and length if not specified. \
            Structure with clear headings, short paragraphs, and scannable formatting.
            """))
        }

        // Deployment context
        let deployKeywords = ["deploy", "release", "ship", "push to production", "go live", "rollout"]
        let deployMatches = deployKeywords.filter { lower.contains($0) }.count
        if deployMatches >= 1 {
            candidates.append((deployMatches + 1, """
            ## Deployment Safety
            Follow this checklist: 1) Verify all tests pass before deploying. 2) Confirm rollback procedure \
            exists and is tested. 3) Check monitoring and alerting is in place. 4) Deploy to staging first and \
            verify. 5) Deploy to production with gradual rollout if possible. 6) Run post-deploy health check. \
            7) Monitor error rates and latency for 15 minutes. Never skip rollback planning.
            """))
        }

        // Financial calculation context -- active when financial persona is engaged
        if let persona = personaManager, persona.activePersona?.domain == .financial {
            candidates.append((3, """
            ## Financial Calculation Mode
            Use terminal_run with Python for ALL financial calculations — never do mental math or approximate. \
            Install: 'pip install numpy scipy pandas'. Present numbers in formatted tables with currency symbols \
            and thousand separators. Show formulas used. Round to 2 decimal places for currency values. \
            Include assumptions and sensitivity analysis for projections.
            """))
        }

        // Project kickoff context
        let kickoffKeywords = ["new project", "start building", "let's create", "let's build", "mvp",
                               "build me", "from scratch", "greenfield", "startup"]
        let kickoffMatches = kickoffKeywords.filter { lower.contains($0) }.count
        if kickoffMatches >= 1 {
            candidates.append((kickoffMatches + 1, """
            ## Project Kickoff Mode
            Before building: 1) Ask clarifying questions about scope, target audience, and constraints. \
            2) Create a project specification in notes. 3) Suggest the appropriate approach — NEXUS-Full for \
            large projects (6+ weeks), NEXUS-Sprint for medium (2-6 weeks), NEXUS-Micro for small (<2 weeks). \
            4) Identify which specialist agents to activate for the project. 5) Set up project file structure \
            in /root/projects/.
            """))
        }

        // Research context
        let researchKeywords = ["research", "find out", "compare", "investigate", "what are the options",
                                "pros and cons", "alternatives", "best practices", "benchmark"]
        let researchMatches = researchKeywords.filter { lower.contains($0) }.count
        if researchMatches >= 2 {
            candidates.append((researchMatches, """
            ## Research Mode
            Use web_search and browser_read to gather information from multiple sources. Create a structured \
            comparison in notes. Present findings as: Executive Summary (2-3 sentences), Detailed Findings \
            (organized by theme with source citations), Comparison Table (if evaluating options), and \
            Recommendation (with rationale and confidence level). Cite sources for all factual claims.
            """))
        }

        // Pick the highest-scoring block only -- concatenating multiple blocks was costing
        // 200-500 tokens per turn for any message that crossed multiple thresholds.
        let modeBlock = candidates.max(by: { $0.score < $1.score })?.body ?? ""

        // Codebase RAG pre-plan hook -- when an indexer is attached and the
        // turn looks IDE-flavored, run a semantic lookup against the indexed
        // workspace and prepend the hits so the planner can ground its tool
        // selection in the right files / functions before issuing any tool
        // call. The router itself decides whether the message qualifies and
        // returns nil for non-code turns, so this is cheap to call on every
        // user message.
        let codebaseBlock = intelligentRouter?.codebaseContext(for: message) ?? ""

        switch (codebaseBlock.isEmpty, modeBlock.isEmpty) {
        case (true, true):  return ""
        case (true, false): return modeBlock
        case (false, true): return codebaseBlock
        case (false, false): return codebaseBlock + "\n\n" + modeBlock
        }
    }

    // MARK: - MCP Context

    static func buildMCPContext(_ pm: PluginManager) -> String {
        let connected = pm.connectedServiceInfo()
        let available = pm.availableServiceInfo()
        guard !connected.isEmpty || !available.isEmpty else { return "" }

        var ctx = "## MCP Connections\n"
        if !connected.isEmpty {
            ctx += "Connected:\n"
            for svc in connected {
                ctx += "- \(svc.name): \(svc.tools.count) tools available\n"
            }
        }
        if !available.isEmpty {
            ctx += "Available (not connected):\n"
            for svc in available {
                ctx += "- \(svc.name) (\(svc.id)): \(svc.summary)\n"
            }
            ctx += "Use request_mcp_connection to ask the user to connect a service.\n"
        }
        return ctx
    }

    // MARK: - Custom Tool Context

    /// Compact list of installed user HTTP tools so the model can mention them
    /// by name and pick the right one even when its specific actions were
    /// auto-generated by the simple Create form.
    static func buildCustomToolContext(_ manager: CustomToolManager) -> String {
        guard !manager.manifests.isEmpty else { return "" }
        var lines = ["## Installed Custom Tools"]
        for m in manager.manifests {
            let actions = m.tools.map(\.name).joined(separator: "/")
            let qualifiedPrefix = "custom__\(m.id)__"
            lines.append("- \(m.name): \(m.description) Call as \(qualifiedPrefix){\(actions)}.")
        }
        return lines.joined(separator: "\n")
    }
}
