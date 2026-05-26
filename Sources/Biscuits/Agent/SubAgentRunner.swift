import Foundation

// MARK: - Event Tag

/// Metadata attached to every event emitted by a sub-agent's `AssistantService`.
/// Lets the activity panel and `MessageBubbleView` group child tool calls under
/// the parent task call that spawned them.
struct AgentEventTag {
    /// The parent assistant message's `task` tool call ID. Stored in event metadata.
    let parentToolCallID: String
    /// The parent conversation's UUID string. Used to override the throwaway
    /// sub-conversation ID so the activity panel jump-back lands on the parent.
    let parentConversationID: String?
    /// The parent assistant message ID (the one carrying the `task` tool call).
    let parentMessageID: String?
    /// Optional parallel-slot identifier. Set by `WideResearchRunner` so the
    /// UI can render each slot as its own column / tree branch under the
    /// parent `wide_research` call. Plain (sequential) sub-agent runs leave
    /// this nil.
    var slotID: String? = nil
    /// Optional human label for the slot (e.g. "library X"). Surfaced in the
    /// MessageBubbleView column header so the user can tell slots apart.
    var slotLabel: String? = nil
}

// MARK: - Errors

enum SubAgentError: LocalizedError {
    case concurrencyLimitExceeded(Int)
    case parentTurnLimitExceeded(Int)
    case emptyAllowlist
    case allowlistOutsideParent([String])
    case sendFailed(String)

    var errorDescription: String? {
        switch self {
        case .concurrencyLimitExceeded(let cap):
            return "Sub-agent concurrency cap reached (\(cap) in flight). Try again after another sub-agent finishes."
        case .parentTurnLimitExceeded(let cap):
            return "Sub-agent dispatch cap reached (\(cap) per parent turn). Summarize results so far instead of fanning out further."
        case .emptyAllowlist:
            return "Sub-agent tool allowlist resolved to zero tools. Pass a non-empty `tool_allowlist` or rely on the read-only default."
        case .allowlistOutsideParent(let names):
            let preview = names.prefix(5).joined(separator: ", ")
            return "Sub-agent allowlist contains tools the parent can't see: \(preview). Allowlist must be a subset of the parent's tools."
        case .sendFailed(let why):
            return "Sub-agent run failed: \(why)"
        }
    }
}

// MARK: - SubAgentRunner

/// Runs a sub-agent in a fresh, isolated `AssistantService` instance.
///
/// The sub-agent inherits:
///   - the parent's settings store, OAuth manager, API gateway, URL session
///   - the parent's `PermissionMatrix` (so blocked/restricted rules still apply)
///   - the parent's `AgentEventStore` (so events flow into the activity panel)
///
/// The sub-agent does NOT inherit:
///   - memory retrieval / user profile / persona / collaboration / context compactor
///   - the parent's full tool list (only an explicit allowlist subset)
///   - the parent conversation history (starts from an empty `Conversation`)
///
/// Returns only the final assistant text — the parent loop never sees the
/// sub-agent's intermediate tool calls or scratchpad reasoning, so a research
/// fanout doesn't blow the parent's context budget.
@MainActor
final class SubAgentRunner {
    static let maxConcurrentSubAgents = 3
    static let maxSubAgentsPerParentTurn = 5

    /// Default read-only tools the sub-agent gets when the caller passes no allowlist.
    /// Mirrors the conservative "research mode" intent — anything that mutates state
    /// must be opted into via an explicit `tool_allowlist`.
    static let defaultReadOnlyAllowlist: Set<String> = [
        "web_search",
        "browser_navigate", "browser_read_page", "browser_search",
        "browser_extract_links", "browser_history", "browser_back", "browser_fetch",
        "files_read", "files_list",
        "notes_view",
        "code_view",
        "memory_query"
    ]

    private let settingsStore: BiscuitsSettingsStore
    private let parentRouter: AssistantToolRouter
    private let permissionMatrix: PermissionMatrix
    private let eventStore: AgentEventStore?
    private let oauthManager: OAuthManager?
    private let apiGateway: APIGateway?
    private let costGovernor: CostGovernor?
    private let session: URLSession

    /// Number of sub-agents currently running. Capped at `maxConcurrentSubAgents`.
    private var inflight: Int = 0
    /// Number of sub-agents dispatched per parent message ID. Capped at
    /// `maxSubAgentsPerParentTurn`. Cleared lazily — entries past 50 are dropped
    /// when a new parent message rolls in to keep the dict bounded.
    private var dispatchedPerParent: [String: Int] = [:]

    init(
        settingsStore: BiscuitsSettingsStore,
        parentRouter: AssistantToolRouter,
        permissionMatrix: PermissionMatrix,
        eventStore: AgentEventStore?,
        oauthManager: OAuthManager?,
        apiGateway: APIGateway?,
        costGovernor: CostGovernor?,
        session: URLSession = .shared
    ) {
        self.settingsStore = settingsStore
        self.parentRouter = parentRouter
        self.permissionMatrix = permissionMatrix
        self.eventStore = eventStore
        self.oauthManager = oauthManager
        self.apiGateway = apiGateway
        self.costGovernor = costGovernor
        self.session = session
    }

    /// Run a single sub-agent task. Returns the sub-agent's final assistant text.
    ///
    /// - Parameters:
    ///   - prompt: The user-style prompt the sub-agent should answer.
    ///   - toolAllowlist: Tools the sub-agent may call. Must be a subset of the
    ///     parent router's tool list. Pass nil for the read-only default.
    ///   - maxTurns: Cap on inner model→tool→model loop iterations.
    ///   - parentToolCallID: ID of the parent's `task` tool call (used for tagging).
    ///   - parentConversationID: ID of the parent's conversation (for back-linking).
    ///   - parentMessageID: ID of the parent's assistant message (for back-linking
    ///     and per-turn dispatch caps).
    func runTask(
        prompt: String,
        toolAllowlist: [String]?,
        maxTurns: Int,
        parentToolCallID: String,
        parentConversationID: String?,
        parentMessageID: String?
    ) async throws -> String {
        // ── Cap checks ────────────────────────────────────────────────────
        if let pid = parentMessageID {
            let count = dispatchedPerParent[pid] ?? 0
            if count >= Self.maxSubAgentsPerParentTurn {
                throw SubAgentError.parentTurnLimitExceeded(Self.maxSubAgentsPerParentTurn)
            }
            dispatchedPerParent[pid] = count + 1
            // Bound the dict so a long session doesn't leak entries.
            // BUG FIX (LOW-2): Swift Dictionary iteration order is
            // unspecified, so `keys.prefix(...)` may return the newest
            // entries (which we want to keep), not the oldest. The cap is
            // per-parent-message-ID and old IDs never get re-dispatched, so
            // the consequence of evicting "random" entries is only that the
            // per-parent counter resets early (worst case: a parent that
            // dispatches > 64 unique sub-agent calls could exceed its
            // per-turn limit). For now, accept the imprecise eviction but
            // remove the misleading "oldest" label.
            if dispatchedPerParent.count > 64 {
                let evicted = dispatchedPerParent.keys.prefix(dispatchedPerParent.count - 32)
                for k in evicted { dispatchedPerParent.removeValue(forKey: k) }
            }
        }
        if inflight >= Self.maxConcurrentSubAgents {
            throw SubAgentError.concurrencyLimitExceeded(Self.maxConcurrentSubAgents)
        }
        inflight += 1
        defer { inflight -= 1 }

        // ── Resolve allowlist ─────────────────────────────────────────────
        let parentToolNames = Set(parentRouter.allToolNames())
        let resolved: Set<String>
        if let requested = toolAllowlist, !requested.isEmpty {
            // Must be a subset of the parent's visible tools — sub-agent inherits
            // the parent's persona guardrails, not the parent's full toolbox.
            let invalid = requested.filter { !parentToolNames.contains($0) && $0 != "task" }
            if !invalid.isEmpty {
                throw SubAgentError.allowlistOutsideParent(invalid)
            }
            // Strip `task` to prevent recursive sub-agent fanout.
            resolved = Set(requested).subtracting(["task"])
        } else {
            // Default read-only allowlist, intersected with what the parent actually has.
            resolved = Self.defaultReadOnlyAllowlist.intersection(parentToolNames)
        }
        if resolved.isEmpty {
            throw SubAgentError.emptyAllowlist
        }

        // ── Build the restricted sub-router ───────────────────────────────
        let subRouter = AssistantToolRouter(settingsStore: settingsStore)
        subRouter.permissionMatrix = permissionMatrix
        let provider = SubAgentToolProvider(parent: parentRouter, allowlist: resolved)
        subRouter.register(provider)

        // ── Build the fresh, context-isolated AssistantService ────────────
        let svc = AssistantService(
            settingsStore: settingsStore,
            toolRouter: subRouter,
            session: session,
            oauthManager: oauthManager
        )
        svc.apiGateway = apiGateway
        svc.eventStore = eventStore
        // Wire the parent's cost governor so sub-agent spend lands in the same
        // per-conversation / daily / monthly ledger. Without this, a sub-agent
        // (or a wide_research fanout of 32 sub-agents) runs with zero budget
        // enforcement — a single prompt-injected call could burn unbounded cost.
        svc.costGovernor = costGovernor
        // Give the sub-agent its own token budget scoped to half the parent's
        // per-task limits. This prevents a single sub-agent from consuming the
        // entire conversation's token budget while still allowing meaningful work.
        let subBudget = TaskTokenBudget()
        for (complexity, limit) in TaskTokenBudget.defaultTaskLimits {
            subBudget.taskLimits[complexity] = limit > 0 ? max(1, limit / 2) : 0
        }
        svc.taskTokenBudget = subBudget
        svc.eventTag = AgentEventTag(
            parentToolCallID: parentToolCallID,
            parentConversationID: parentConversationID,
            parentMessageID: parentMessageID
        )
        svc.maxLoopsPerSend = max(1, min(maxTurns, 12))
        // The sub-router has only one provider (`SubAgentToolProvider`); skipping
        // the intent-keyword filter ensures the model always sees every tool the
        // allowlist exposed instead of having them filtered to zero.
        svc.forceComplexClassification = true
        // Tighter token wall — sub-agents shouldn't be allowed to chew through
        // the same 500k budget the main loop has.
        svc.maxTokensPerConversation = 60_000

        // ── Drive the inner loop on a fresh, history-free conversation ────
        // BUG FIX (sub-agent privilege escalation): the sub-agent's prompt
        // is constructed from the parent's tool result, NOT from the user's
        // chat box. Calling `svc.send(userText: prompt, ...)` without an
        // explicit provenance defaults to `.userChat`, which would let a
        // sub-agent spawned from a web-fetch- or file-read-driven turn
        // reach `credentials_*` tools — bypassing the credentials gate the
        // parent's `currentTurnProvenance` was supposed to enforce. Inherit
        // the parent router's provenance so the gate applies transitively.
        var localConversation = Conversation(messages: [])
        let inheritedProvenance: InputProvenance = parentRouter.currentTurnProvenance.canAuthorizeCredentialsAccess
            ? .toolResult
            : parentRouter.currentTurnProvenance
        // BUG FIX (draft audit): suppress the Draft Mode / Plan Mode prompt
        // hints for the sub-agent. The hints are a process-wide static set
        // by `ChatViewModel.send` for the parent turn, but the sub-agent's
        // own router was constructed independently and has no
        // `draftCoordinator` — its mutating tool calls will fire for real,
        // NOT get queued. Leaving "Draft Mode is ON" in the system prompt
        // would tell the sub-agent's model to expect `[DRAFTED — awaiting
        // user approval]` placeholders and behave as if its real side
        // effects hadn't happened. Restore the parent's hint values in the
        // defer so the next outer-loop iteration of the parent sees them
        // again (the parent's send won't have ended yet — the sub-agent
        // runs synchronously inside a tool dispatch).
        let priorDraftHint = SystemPromptBuilder.draftModeHintIsEnabled
        let priorPlanHint = SystemPromptBuilder.planModeHintIsEnabled
        SystemPromptBuilder.setDraftModeHint(false)
        SystemPromptBuilder.setPlanModeHint(false)
        defer {
            SystemPromptBuilder.setDraftModeHint(priorDraftHint)
            SystemPromptBuilder.setPlanModeHint(priorPlanHint)
        }
        do {
            try await svc.send(
                userText: prompt,
                conversation: &localConversation,
                provenance: inheritedProvenance
            )
        } catch {
            throw SubAgentError.sendFailed(error.localizedDescription)
        }

        // ── Extract the final assistant text ──────────────────────────────
        let answer = localConversation.messages
            .reversed()
            .first(where: { $0.role == .assistant && !$0.text.trimmedBiscuitsValue.isEmpty })?
            .text
            ?? "(sub-agent produced no text reply)"
        return answer
    }
}

// MARK: - SubAgentToolProvider

/// Bridge provider used inside a sub-agent's restricted router. Forwards
/// `execute` to the parent router for any tool name in the allowlist; reports
/// only the allowlisted tool definitions to the model.
///
/// Conforms to `AgentToolProvider` so the sub-router's `allToolDefinitions`
/// includes it regardless of the user's per-app enable toggles.
@MainActor
final class SubAgentToolProvider: AgentToolProvider {
    let appID = "agent_subagent_bridge"
    let toolVersion = "1.0.0"

    private let parent: AssistantToolRouter
    private let allowlist: Set<String>

    init(parent: AssistantToolRouter, allowlist: Set<String>) {
        self.parent = parent
        self.allowlist = allowlist
    }

    var providedToolNames: [String] { Array(allowlist).sorted() }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let parentDefs = parent.allToolDefinitions(format: format)
        return parentDefs.filter { def in
            guard let name = Self.toolName(of: def) else { return false }
            return allowlist.contains(name)
        }
    }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        guard allowlist.contains(call.name) else {
            return ToolResultPayload(
                toolCallID: call.id,
                content: "Tool '\(call.name)' is not in the sub-agent allowlist.",
                isError: true
            )
        }
        return await parent.execute(call)
    }

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let call = ToolCall(name: input.toolName, arguments: input.parameters)
        let result = await execute(call)
        let metadata = AgentToolMetadata.measured(start: start, toolVersion: toolVersion)
        if result.isError {
            return .failure(
                AgentToolError(code: "SUBAGENT_TOOL_ERROR", message: result.content, retryable: false, suggestedFix: nil),
                metadata: metadata
            )
        }
        return .success(.text(result.content), metadata: metadata)
    }

    func describeToolCall(_ call: ToolCall) -> String {
        parent.describeToolCall(call)
    }

    func isReadOnly(_ toolName: String) -> Bool {
        // Defer to whichever provider in the parent owns this tool.
        for provider in parent.providers.values where provider.providedToolNames.contains(toolName) {
            return provider.isReadOnly(toolName)
        }
        return true
    }

    private static func toolName(of def: [String: Any]) -> String? {
        if let name = def["name"] as? String { return name }
        if let fn = def["function"] as? [String: Any], let name = fn["name"] as? String { return name }
        return nil
    }
}

// MARK: - SubAgentTaskTool

/// Exposes the `task` tool to the parent agent. Calling it spawns a sub-agent
/// via `SubAgentRunner` and returns only the sub-agent's final summary text.
@MainActor
final class SubAgentTaskTool: AgentToolProvider {
    let appID = "agent_task_tool"
    let providedToolNames = ["task"]
    let toolVersion = "1.0.0"

    private let runner: SubAgentRunner
    /// The chat view-model holds the active conversation; we read its current
    /// conversation/message IDs at execution time so events can be back-linked.
    weak var chatViewModel: ChatViewModel?

    init(runner: SubAgentRunner) {
        self.runner = runner
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let schema = MCPToolHelper.schema(
            properties: [
                "description": MCPToolHelper.stringProp(
                    "Short (3-5 word) label for the sub-agent task. Shown in the activity tree."
                ),
                "prompt": MCPToolHelper.stringProp(
                    "The full prompt the sub-agent should answer. Be specific — the sub-agent has no memory of this conversation."
                ),
                "tool_allowlist": [
                    "type": "array",
                    "items": ["type": "string"],
                    "description": "Optional list of tool names the sub-agent is allowed to call. Must be a subset of your own tools. Defaults to a read-only research set."
                ],
                "max_turns": MCPToolHelper.intProp(
                    "Maximum inner model→tool→model iterations the sub-agent may run. Default 6, cap 12."
                )
            ],
            required: ["description", "prompt"]
        )
        return [
            MCPToolHelper.tool(
                name: "task",
                description: "Spawn an isolated sub-agent in a fresh context. The sub-agent runs its own tool loop and returns only its final summary — its intermediate tool calls and reasoning never enter your context. Use this when you need to fan out research, try several approaches in parallel, or burn many turns on something whose details you don't need to remember after.",
                schema: schema,
                format: format
            )
        ]
    }

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        guard let prompt = input.parameters["prompt"]?.stringValue, !prompt.isEmpty else {
            return .failure(
                .permanent("Missing required parameter: 'prompt'"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
        let allowlist: [String]? = input.parameters["tool_allowlist"]?.arrayValue?
            .compactMap(\.stringValue)
        let maxTurns = input.parameters["max_turns"]?.intValue ?? 6

        // Resolve parent IDs at call time. Without these the inner events still
        // fire — they just won't back-link from the activity panel.
        let parentToolCallID = input.parameters["__parent_tool_call_id__"]?.stringValue
            ?? UUID().uuidString
        let parentConvID = chatViewModel?.activeConversation?.id.uuidString
        // Find the assistant message whose toolCalls contain THIS specific call —
        // matching only on tool name would mis-attribute when several `task` calls
        // are in flight from different parent turns.
        let parentMsgID = chatViewModel?.activeConversation?.messages
            .reversed()
            .first(where: { msg in
                msg.role == .assistant && (msg.toolCalls?.contains(where: { $0.id == parentToolCallID }) ?? false)
            })?
            .id.uuidString

        do {
            let answer = try await runner.runTask(
                prompt: prompt,
                toolAllowlist: allowlist,
                maxTurns: maxTurns,
                parentToolCallID: parentToolCallID,
                parentConversationID: parentConvID,
                parentMessageID: parentMsgID
            )
            return .success(
                .text(answer),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        } catch let err as SubAgentError {
            return .failure(
                .permanent(err.errorDescription ?? "Sub-agent failed"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        } catch {
            return .failure(
                .permanent("Sub-agent failed: \(error.localizedDescription)"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
    }

    /// Override the protocol default so we can route through the AgentToolProvider
    /// extension's `execute(_:)` while letting the standard interface remain typed.
    func execute(_ call: ToolCall) async -> ToolResultPayload {
        var params = call.arguments
        // Tag the call ID into params so executeStandard can read it back without
        // a separate context-passing channel.
        params["__parent_tool_call_id__"] = .string(call.id)
        let input = AgentToolInput(toolName: call.name, parameters: params, context: .empty)
        let output = await executeStandard(input)
        if output.success {
            return ToolResultPayload(toolCallID: call.id, content: output.data.asText, isError: false)
        }
        return ToolResultPayload(
            toolCallID: call.id,
            content: output.error?.message ?? "Sub-agent failed",
            isError: true
        )
    }

    func describeToolCall(_ call: ToolCall) -> String {
        if let desc = call.arguments["description"]?.stringValue, !desc.isEmpty {
            return "Sub-agent: \(desc)"
        }
        return "Sub-agent task"
    }

    func isReadOnly(_ toolName: String) -> Bool {
        // The dispatcher itself doesn't mutate state — only the inner tools the
        // sub-agent may call do, and they go through the matrix individually.
        true
    }
}
