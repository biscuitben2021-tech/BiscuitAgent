import Foundation
import Combine

@MainActor
final class AssistantService: ObservableObject {
    @Published private(set) var isProcessing = false
    @Published var streamingText: String = ""
    @Published var streamingMetrics: StreamingMetrics?
    /// Cumulative tokens used in the current session (persists after streaming ends so the UI can keep showing it).
    @Published var sessionTokenTotal: Int = 0

    /// Live event stream emitted while a model response is streaming. ChatViewModel
    /// (and any other subscriber) listens here to grow the in-progress assistant
    /// message inside the conversation in place — see `StreamingEvent`.
    let streamingEvents = PassthroughSubject<StreamingEvent, Never>()

    /// Multi-subscriber event delivery. Replaces single-closure callbacks.
    let delegates = MulticastDelegate<AssistantServiceDelegate>()
    /// Description of the current activity (e.g. "Running terminal_run"). Empty when idle.
    @Published var currentActivity: String = ""
    /// Timestamp of the last UI update — used by heartbeat watchdog to detect stuck operations.
    @Published var lastActivityAt: Date = Date()

    private let settingsStore: BiscuitsSettingsStore
    let toolRouter: AssistantToolRouter
    private let session: URLSession
    var oauthManager: OAuthManager?
    var apiGateway: APIGateway?
    var eventStore: AgentEventStore?
    var retrievalEngine: MemoryRetrievalEngine?
    var healingExecutor: SelfHealingExecutor?
    var personaManager: PersonaManager?
    var collaborationManager: CollaborationManager?
    /// Optional reference to the planner-side router. Used at prompt-build time
    /// to auto-prefetch codebase RAG hits for IDE-flavored turns so the planner
    /// can ground its tool selection in the right files / functions before any
    /// tool call is issued. Wired by `AppCoordinator` after the intelligence
    /// bootstrap finishes.
    weak var intelligentRouter: IntelligentToolRouter?
    var pluginManager: PluginManager?
    /// User-installed HTTP custom tools. Their manifests are listed in the system
    /// prompt so the model can discover them in addition to seeing them in the
    /// raw tool definitions list.
    var customToolManager: CustomToolManager?
    /// Compresses old conversation turns into a `[Compacted summary of earlier
    /// conversation]` block when the session token total approaches
    /// `maxTokensPerConversation`. Lets the agent keep working past the token
    /// wall instead of throwing. Driven by `BiscuitsSettings.compactionMode`.
    var contextCompactor: ContextCompactor?
    /// Posts native macOS notifications when chat operations exceed a threshold,
    /// so the user can switch away from the app and still be alerted on completion.
    var notificationManager: LongRunningNotificationManager?
    /// Optional user-profile store (soul.md + memories.md). When set, both files
    /// are injected into the system prompt every turn so cross-platform conversations
    /// share the same persistent memory.
    var userProfileStore: UserProfileStore?
    /// Optional VMState for emitting tool-execution status to the shared UI.
    weak var vmState: VMState?
    /// Per-tool execution timeout in seconds. If a tool takes longer than this, it's cancelled.
    var toolExecutionTimeout: TimeInterval = 60
    /// Maximum tokens per conversation before the loop stops to prevent runaway costs.
    var maxTokensPerConversation: Int = 999_999_999
    /// Maximum number of model→tool→model iterations inside a single `send(...)` call.
    /// Sub-agents override this to a smaller value so a runaway sub-agent can't burn the
    /// global token budget.
    var maxLoopsPerSend: Int = 15
    /// When true, the complexity classifier always returns `.complex`. Used by
    /// `SubAgentRunner` so the sub-agent's call to `allToolDefinitions` includes
    /// every tool in its (already restricted) router instead of being intent-filtered.
    var forceComplexClassification: Bool = false
    /// Optional event tag attached to all tool-call events emitted by this service.
    /// Sub-agents set this so events can be back-linked to the parent task tool call.
    var eventTag: AgentEventTag?
    /// Tracks dollar spend across providers and enforces per-conversation / daily /
    /// monthly caps from `BiscuitsSettings`. Pre-flight checks fire before each
    /// model call inside `send()`; recorded usage feeds the budget dashboard.
    /// Optional so unit tests and sub-agents can run without one.
    var costGovernor: CostGovernor?
    /// Token-budget sibling to `costGovernor`. Enforces a per-task token cap
    /// keyed off `TaskComplexity` plus a rolling monthly token cap. Pre-flight
    /// runs every loop iteration; usage is recorded after each successful model
    /// round-trip with the same `inputTokens + outputTokens` total that bumps
    /// `sessionTokenTotal`. Optional so unit tests and sub-agents can run
    /// without one. When the caller (e.g. `AutonomousAgentLoop`) has already
    /// opened a task scope by calling `beginTask` directly, `send()` leaves it
    /// alone so the per-task counter accumulates across multiple model calls.
    var taskTokenBudget: TaskTokenBudget?
    /// Anti-hallucination ground checker. When set and `settings.groundingMode != .off`,
    /// the final assistant message of each top-level `send(...)` is fed through
    /// this verifier; failed claims become an inline correction note (post-check)
    /// or rewrite the message text outright (pre-send). Sub-agent runs skip this
    /// check — the parent's checker handles the rolled-up summary.
    var groundingChecker: GroundingChecker?
    /// Self-test harness — when wired, the system prompt builder injects the
    /// current baseline summary so the model knows the test counts it must
    /// not regress against. The autonomous loop drives the actual baseline /
    /// diff calls; this is just the read-side reference for prompt building.
    weak var testHarness: TestHarness?
    /// Manus-style live plan file. When set AND a plan is active, the
    /// per-turn `[Plan reminder]` block is injected as the LAST dynamic
    /// system-prompt block on every model call so the goal stays in recent
    /// tokens. Also used to snapshot the plan into `EditSnapshotStore` after
    /// a successful turn so revert covers plan mutations.
    var planFileManager: PlanFileManager?
    /// Optional snapshot store reference for plan-file revert. Wired by
    /// `AppCoordinator`. Independent of `planFileManager` so the snapshot
    /// hook is a no-op when there's no DB.
    weak var editSnapshotStore: EditSnapshotStore?

    /// Snapshot of the system prompt that was sent on the most recent model call.
    /// Used by `TrainingDataMiner` to capture the exact prompt that produced the
    /// assistant response when emitting fine-tuning JSONL examples. Plain string
    /// (no cache markers) — that's all the OpenAI fine-tuning format needs.
    var lastSystemPromptSnapshot: String = ""

    /// Persistent per-turn snapshot store (Feature 20: deterministic replay).
    /// When set, every top-level `send(...)` writes a `ReplaySnapshot` capturing
    /// the conversation, agent state, tool catalog, and recorded tool results so
    /// the turn can be reproduced later via the replay viewer or modified-prompt
    /// re-run flow. Sub-agent runs (`eventTag != nil`) deliberately skip
    /// snapshotting — those replays anchor against the parent turn.
    var replayStore: ReplayStore?
    /// Builder owned by the in-flight `send(...)` call. Tool-loop iterations
    /// push `RecordedToolCall` entries into this; finalize happens in
    /// `saveReplayIfNeeded(conversation:)`.
    private var currentReplayBuilder: ReplaySnapshotBuilder?
    /// Token totals accumulated across the model calls inside one `send(...)`.
    /// Reset at the top of each turn alongside the builder.
    private var replayInputTokens: Int = 0
    private var replayOutputTokens: Int = 0

    init(settingsStore: BiscuitsSettingsStore, toolRouter: AssistantToolRouter,
         session: URLSession = .shared, oauthManager: OAuthManager? = nil) {
        self.settingsStore = settingsStore; self.toolRouter = toolRouter
        self.session = session; self.oauthManager = oauthManager
    }

    /// Run a turn against the model. By default the user message is appended here;
    /// pass `skipUserAppend: true` when the caller has already inserted it (e.g. so the
    /// chat UI can show the message immediately instead of waiting for the turn to finish).
    func send(userText: String, conversation: inout Conversation, skipUserAppend: Bool = false) async throws {
        let settings = settingsStore.settings
        guard settings.isModelConfigured else { throw AssistantServiceError.noModelConfigured }

        // Feature 20: deterministic replay. Capture the conversation BEFORE the
        // user message is appended so a modified-prompt re-run can start from
        // the same anchor state. Skipped for sub-agent runs (eventTag != nil)
        // because those replays roll up under the parent turn.
        let replayConversationBefore = conversation
        replayInputTokens = 0
        replayOutputTokens = 0
        currentReplayBuilder = nil
        if replayStore != nil && eventTag == nil {
            let context = await buildReplayContext(settings: settings)
            currentReplayBuilder = ReplaySnapshotBuilder(
                conversationID: conversation.id,
                userMessage: userText,
                conversationBefore: replayConversationBefore,
                context: context
            )
        }

        if !skipUserAppend {
            conversation.append(AssistantMessage(role: .user, text: userText))
            conversation.autoTitle()
            delegates.invoke { $0.assistantService(self, conversationDidChange: conversation) }
        }
        isProcessing = true
        streamingText = ""
        updateToolStatus(.thinking, task: "Thinking…")

        // Make the active conversation visible to tools that need it but don't
        // otherwise have a context channel (notably `python_act` / CodeAct,
        // which keys its per-conversation Python state by this ID).
        vmState?.currentConversationID = conversation.id

        // Mark a fresh turn boundary in the tool result cache so the previous
        // turn's `.perTurn` entries get dropped — the model should see fresh
        // file/list reads at the start of each user-initiated request.
        await toolRouter.beginTurn()

        // Begin a long-running notification watchdog. If the turn finishes
        // before the threshold, `complete()` cancels it silently.
        let notifTaskID = "chat-\(UUID().uuidString)"
        let notifThreshold = settings.longRunningNotificationThreshold
        if settings.longRunningNotificationsEnabled {
            let title = "Biscuits: \(userText.prefix(40))"
            notificationManager?.begin(taskID: notifTaskID, title: String(title), threshold: notifThreshold)
        }

        defer {
            isProcessing = false
            streamingText = ""
            updateToolStatus(.idle, task: "")
            currentActivity = ""
            notificationManager?.complete(taskID: notifTaskID)
            vmState?.currentConversationID = nil
        }

        // Reset the per-turn cost counter so the streaming pill shows just this turn's spend.
        // The conversation/day/month counters keep accumulating across turns until reset.
        costGovernor?.beginTurn()

        // Start a new task scope for the token budget governor. The autonomous
        // loop owns the scope across multiple send() calls per subtask — when
        // it has already opened one (`activeComplexity != nil`), we leave it
        // alone so the per-task counter accumulates across the initial attempt
        // plus any correction / retry prompts. Otherwise this is a chat-driven
        // turn and we own the scope: classify the user message, open it here,
        // close it in the defer. Sub-agent runs skip the budget entirely —
        // they have their own internal cap and shouldn't double-bill the
        // parent's task budget.
        var ownedTaskScope = false
        if let budget = taskTokenBudget, eventTag == nil, budget.activeComplexity == nil {
            let complexity = TaskTokenBudget.classify(message: userText, autonomousMode: false)
            budget.beginTask(complexity: complexity)
            ownedTaskScope = true
        }
        defer {
            if ownedTaskScope {
                taskTokenBudget?.endTask()
            }
        }

        var loops = 0
        do {
        while loops < maxLoopsPerSend {
            loops += 1
            try Task.checkCancellation()

            // Cost governor pre-flight: refuse / pause the call if a budget cap is hit.
            // Runs every loop iteration so a runaway autonomous tool chain catches the
            // wall mid-task instead of after the next round-trip completes.
            if let governor = costGovernor {
                switch governor.preflightCheck(conversationID: conversation.id) {
                case .ok, .warn:
                    break  // proceed; UI banner handles the warn case
                case .pause(let scope, let current, let limit):
                    throw AssistantServiceError.budgetPaused(scope: scope, current: current, limit: limit)
                case .block(let scope, let current, let limit):
                    throw AssistantServiceError.budgetBlocked(scope: scope, current: current, limit: limit)
                }
            }

            // Token budget pre-flight. Same loop position as the cost governor —
            // catches a runaway tool chain mid-task instead of after the next
            // round-trip burns more tokens. Applies to ALL runs (including
            // sub-agents) so cost governor enforcement cannot be bypassed by
            // spawning sub-agents.
            if let tokenBudget = taskTokenBudget {
                switch tokenBudget.preflightCheck() {
                case .ok:
                    break
                case .taskExceeded(let complexity, let used, let limit):
                    throw AssistantServiceError.taskTokenExceeded(
                        complexity: complexity.displayName, used: used, limit: limit
                    )
                case .monthlyExceeded(let used, let limit):
                    throw AssistantServiceError.monthlyTokenExceeded(used: used, limit: limit)
                }
            }

            // Proactive compaction: trim old turns at 80% of budget so we get
            // ahead of the wall instead of paying a latency spike right when
            // the model is mid-task.
            if let compactor = contextCompactor {
                let didCompact = await compactor.compactIfNeeded(
                    &conversation,
                    sessionTokens: sessionTokenTotal,
                    budget: maxTokensPerConversation
                )
                if didCompact {
                    sessionTokenTotal = MessageWindowUtils.estimateConversationTokens(conversation)
                    delegates.invoke { $0.assistantService(self, conversationDidChange: conversation) }
                }
            }

            // Cost guard: if we're still over the wall, try one final force-compact
            // before giving up. Only throw if compaction can't help.
            if sessionTokenTotal >= maxTokensPerConversation {
                let didCompact = await contextCompactor?.compact(&conversation) ?? false
                if didCompact {
                    sessionTokenTotal = MessageWindowUtils.estimateConversationTokens(conversation)
                    delegates.invoke { $0.assistantService(self, conversationDidChange: conversation) }
                } else {
                    throw AssistantServiceError.apiError(
                        "Token budget exceeded (\(sessionTokenTotal)/\(maxTokensPerConversation)). Start a new conversation or raise the limit in Settings."
                    )
                }
            }

            updateToolStatus(.thinking, task: "Thinking…")
            currentActivity = "Waiting for model response"

            // Network-aware model call: catch transient errors and retry once automatically
            var response: AssistantMessage
            do {
                response = try await callModelWithRetry(conversation: conversation, settings: settings)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw error
            }

            // Cost governor: bill this turn against the configured budgets, then
            // annotate the response so the bubble metadata shows the dollar cost.
            // Done BEFORE `conversation.append(response)` below so the persisted
            // message carries cost out of the gate.
            if let governor = costGovernor, let meta = response.metadata {
                let inTok = meta.inputTokens ?? 0
                let outTok = meta.outputTokens ?? 0
                let cacheRead = meta.cacheReadInputTokens ?? 0
                let cacheCreation = meta.cacheCreationInputTokens ?? 0
                if inTok + outTok + cacheRead + cacheCreation > 0 {
                    governor.recordUsage(
                        provider: settings.modelProvider.rawValue,
                        model: settings.resolvedModelName,
                        inputTokens: inTok,
                        outputTokens: outTok,
                        cacheReadTokens: cacheRead,
                        cacheCreationTokens: cacheCreation,
                        conversationID: eventTag?.parentConversationID.flatMap { UUID(uuidString: $0) } ?? conversation.id,
                        messageID: response.id
                    )
                    var newMeta = meta
                    newMeta.costUSD = governor.estimateCost(
                        provider: settings.modelProvider.rawValue,
                        model: settings.resolvedModelName,
                        inputTokens: inTok,
                        outputTokens: outTok,
                        cacheReadTokens: cacheRead,
                        cacheCreationTokens: cacheCreation
                    )
                    response.metadata = newMeta
                }
            }

            // Accumulate tokens for the cost guard and UI display
            if let meta = response.metadata {
                let delta = (meta.inputTokens ?? 0) + (meta.outputTokens ?? 0)
                if delta > 0 { sessionTokenTotal += delta }
                // Bill the same delta against the per-task token budget so the
                // next loop iteration's preflight sees the updated counter.
                // Sub-agent runs skip this — they have their own cap.
                if eventTag == nil {
                    taskTokenBudget?.recordUsage(tokens: delta)
                }
                // Replay snapshot bookkeeping (Feature 20). The builder records
                // *cumulative* token totals for the whole turn so the bundle
                // viewer can show "this turn cost N input + M output" without
                // re-walking every model call.
                if currentReplayBuilder != nil {
                    replayInputTokens += meta.inputTokens ?? 0
                    replayOutputTokens += meta.outputTokens ?? 0
                }

                // Record per-turn LLM usage including the prompt-cache breakdown so the
                // tool audit panel can show the cache hit rate. We log unconditionally
                // when usage data is present — even with zero cache reads, this lets the
                // averaging window cover misses too.
                if let store = eventStore,
                   (meta.inputTokens ?? 0) + (meta.outputTokens ?? 0) +
                   (meta.cacheCreationInputTokens ?? 0) + (meta.cacheReadInputTokens ?? 0) > 0 {
                    let inTok = meta.inputTokens ?? 0
                    let outTok = meta.outputTokens ?? 0
                    let cacheCreation = meta.cacheCreationInputTokens ?? 0
                    let cacheRead = meta.cacheReadInputTokens ?? 0
                    let billedInput = inTok + cacheCreation + cacheRead
                    let logEnd = Date()
                    let logStart = logEnd.addingTimeInterval(-((meta.latencyMs ?? 0) / 1000))
                    var metadata: [String: String] = [
                        "provider": settings.modelProvider.rawValue,
                        "model": settings.resolvedModelName,
                        "inputTokens": "\(inTok)",
                        "outputTokens": "\(outTok)",
                        "cacheCreationTokens": "\(cacheCreation)",
                        "cacheReadTokens": "\(cacheRead)",
                        "billedInputTokens": "\(billedInput)",
                        "depth": eventTag == nil ? "0" : "1",
                        "startEpochMs": String(format: "%.0f", logStart.timeIntervalSince1970 * 1000),
                        "endEpochMs": String(format: "%.0f", logEnd.timeIntervalSince1970 * 1000)
                    ]
                    if let tag = eventTag {
                        metadata["parentToolCallID"] = tag.parentToolCallID
                        if let slot = tag.slotID { metadata["slotID"] = slot }
                        if let label = tag.slotLabel { metadata["slotLabel"] = label }
                    }
                    if vmState?.shadowMode == true {
                        metadata["shadow"] = "true"
                    }
                    store.log(AgentEvent(
                        type: .apiCall,
                        level: .debug,
                        toolName: "llm:\(settings.modelProvider.rawValue)",
                        outputStatus: true,
                        durationMs: meta.latencyMs,
                        tokensUsed: inTok + outTok + cacheRead + cacheCreation,
                        metadata: metadata,
                        conversationID: eventTag?.parentConversationID ?? conversation.id.uuidString,
                        messageID: eventTag?.parentMessageID ?? response.id.uuidString
                    ))
                }
            }

            // The streaming path has already mirrored this message into ChatViewModel's
            // activeConversation via streamingEvents. Append it to our local working
            // copy so the next loop iteration / agent loop sees it. Skip if a streaming
            // subscriber has already been mutating the same id directly.
            //
            // Shadow mode (Feature 15): stamp wasShadow=true on the assistant message
            // before appending so the chat bubble can render the dashed-border
            // "(would have)" treatment for this turn — even after the user toggles
            // shadow mode back off and views the conversation later.
            var responseToAppend = response
            if vmState?.shadowMode == true {
                var meta = responseToAppend.metadata ?? MessageMetadata()
                meta.wasShadow = true
                responseToAppend.metadata = meta
            }
            conversation.append(responseToAppend)
            delegates.invoke { $0.assistantService(self, conversationDidChange: conversation) }
            guard let calls = responseToAppend.toolCalls, !calls.isEmpty else { break }

            for (index, call) in calls.enumerated() {
                try Task.checkCancellation()

                // ── Visible status update BEFORE the tool runs ──────────────
                let friendly = friendlyToolDescription(for: call)
                updateToolStatus(statusForTool(named: call.name), task: friendly, appID: toolRouter.appID(for: call.name))
                currentActivity = "\(friendly) (\(index + 1)/\(calls.count))"
                vmState?.logActivity(.appOpened, appID: toolRouter.appID(for: call.name), title: friendly,
                                     detail: "Tool: \(call.name)")

                let callStart = Date()
                let result: ToolResultPayload

                // Wrap tool execution in a timeout so a hung tool doesn't freeze the agent
                let timeout = toolExecutionTimeout
                do {
                    result = try await withThrowingTimeout(seconds: timeout) { [toolRouter, healingExecutor] in
                        if let healer = healingExecutor {
                            return await healer.executeWithHealing(call, using: toolRouter)
                        } else {
                            return await toolRouter.execute(call)
                        }
                    }
                } catch is AssistantTimeoutError {
                    let msg = "Tool '\(call.name)' timed out after \(Int(timeout))s and was cancelled."
                    BiscuitsLog.assistant.warning("\(msg)")
                    result = ToolResultPayload(toolCallID: call.id, content: msg, isError: true)
                } catch {
                    result = ToolResultPayload(toolCallID: call.id, content: "Tool error: \(error.localizedDescription)", isError: true)
                }

                let callDuration = Date().timeIntervalSince(callStart) * 1000
                // Replay snapshot bookkeeping (Feature 20). Record the full,
                // pre-truncation result so a mocked re-run sees what the model
                // actually saw — the truncation below is purely a history-cost
                // optimization for the next loop iteration.
                currentReplayBuilder?.recordToolCall(
                    call: call,
                    result: result,
                    durationMs: callDuration
                )
                // Truncate large tool results before they enter conversation history.
                // The full unmodified result is still available via the audit log / event store.
                let truncated = MessageWindowUtils.truncatedToolResultForHistory(result.content)
                let historyResult = ToolResultPayload(toolCallID: result.toolCallID, content: truncated, isError: result.isError)
                var toolMeta = MessageMetadata(appUsed: toolRouter.appID(for: call.name))
                if vmState?.shadowMode == true {
                    toolMeta.wasShadow = true
                }
                conversation.append(AssistantMessage(role: .tool, text: truncated, toolResult: historyResult,
                    metadata: toolMeta))
                delegates.invoke { $0.assistantService(self, conversationDidChange: conversation) }

                // Log to structured event store. Tag with the conversation + the
                // assistant message that issued this tool call so the activity panel
                // can scroll the chat back to the originating message on click.
                // If `eventTag` is set (sub-agent runs), override the conversation/message
                // IDs so the events back-link to the parent's task call instead of the
                // throwaway sub-conversation, and stash the parent tool call ID in
                // metadata so the bubble view can group children under their parent task.
                let convIDForEvent = eventTag?.parentConversationID ?? conversation.id.uuidString
                let msgIDForEvent = eventTag?.parentMessageID ?? response.id.uuidString
                // Build metadata for the trace view: input/output byte sizes, depth
                // (0 = top-level, 1 = inside a sub-agent), the wall-clock start so the
                // waterfall chart can position bars without subtracting durationMs from
                // the log timestamp, and the originating tool call ID so the trace can
                // jump back to the precise tool badge in the chat row.
                var metaForEvent: [String: String] = [:]
                if let tag = eventTag {
                    metaForEvent["parentToolCallID"] = tag.parentToolCallID
                    metaForEvent["depth"] = "1"
                    if let slot = tag.slotID { metaForEvent["slotID"] = slot }
                    if let label = tag.slotLabel { metaForEvent["slotLabel"] = label }
                } else {
                    metaForEvent["depth"] = "0"
                }
                metaForEvent["toolCallID"] = call.id
                metaForEvent["inputBytes"] = "\(MessageWindowUtils.estimateToolInputBytes(call.arguments))"
                metaForEvent["outputBytes"] = "\(result.content.utf8.count)"
                metaForEvent["startEpochMs"] = String(format: "%.0f", callStart.timeIntervalSince1970 * 1000)
                metaForEvent["endEpochMs"] = String(format: "%.0f", Date().timeIntervalSince1970 * 1000)
                // Shadow mode (Feature 15): tag every event from a shadow run so
                // the activity panel can render a [SHADOW] badge.
                if vmState?.shadowMode == true {
                    metaForEvent["shadow"] = "true"
                }
                // Cache hits are pre-logged from `AssistantToolRouter.execute`
                // with `cached: true`. Skip the rich event in that case so the
                // audit log doesn't double-count cached reads.
                // NOTE: This guard relies on `ToolResultPayload.cached` being
                // set by the router. Results from code paths that bypass the
                // router (e.g., CodeAct) should NOT set `cached = true` unless
                // they're genuinely from a cache, to avoid suppressing the event.
                if !result.cached {
                    eventStore?.log(AgentEvent(
                        type: .toolCall,
                        level: .userFacing,
                        toolName: call.name,
                        outputStatus: !result.isError,
                        durationMs: callDuration,
                        errorCode: result.isError ? "TOOL_ERROR" : nil,
                        metadata: metaForEvent,
                        conversationID: convIDForEvent,
                        messageID: msgIDForEvent
                    ))
                }
            }
        }

        // Warn the user if the loop hit its iteration cap — this means the model
        // kept making tool calls and may not have finished its task. Without this
        // warning, the model just silently stops responding.
        if loops >= self.maxLoopsPerSend {
            BiscuitsLog.assistant.warning("Tool loop hit maxLoopsPerSend (\(self.maxLoopsPerSend)) — response may be incomplete")
            let warning = AssistantMessage(role: .system, text: "⚠️ Reached the maximum number of tool steps (\(self.maxLoopsPerSend)). The response may be incomplete — try asking again or break the task into smaller steps.")
            conversation.append(warning)
            delegates.invoke { $0.assistantService(self, conversationDidChange: conversation) }
        }

        } catch {
            // Feature 20: even failed turns get snapshotted so the user can
            // replay-and-tweak the broken one. Re-throw after persistence.
            await saveReplayIfNeeded(conversationAfter: conversation)
            throw error
        }
        await saveReplayIfNeeded(conversationAfter: conversation)

        // Anti-hallucination ground check. Runs at most one cheap LLM
        // extraction call plus a handful of deterministic VM/event lookups.
        // Skipped for sub-agent runs (eventTag != nil) — the parent's checker
        // handles the rolled-up summary.
        await runGroundingCheckIfEnabled(conversation: &conversation, settings: settings)

        // Fire post-turn hook (used by MemoryExtractor). Find the last assistant text
        // (skip tool result messages and pure tool-call messages with empty text).
        let assistantText = conversation.messages.reversed()
            .first(where: { $0.role == .assistant && !$0.text.trimmedBiscuitsValue.isEmpty })?
            .text ?? ""

        // Skip post-turn memory extraction for trivial interactions — there's nothing
        // worth extracting from "thanks" / "ok", and the extractor is itself an LLM call.
        // Trigger only when the user message is meaningful AND the assistant produced
        // either tool calls or substantive output (>200 chars).
        let userWordCount = userText.split(whereSeparator: { $0.isWhitespace }).count
        let lastAssistantHadTools = conversation.messages.reversed()
            .first(where: { $0.role == .assistant })?
            .toolCalls?.isEmpty == false
        let isWorthExtracting = userWordCount >= 4 && (lastAssistantHadTools || assistantText.count >= 200)

        if !assistantText.isEmpty && isWorthExtracting {
            // Skip the extractor entirely for ephemeral / incognito chats —
            // those modes promise no memory writes for any turn (including
            // tool-heavy ones the heuristic above would otherwise flag as
            // "worth extracting"). Privacy is sourced from the conversation
            // value first, then the registry as a fallback for callers that
            // didn't tag the conversation in the registry yet.
            let convPrivacy: ConversationPrivacy = {
                if conversation.privacy != .normal { return conversation.privacy }
                return PrivacyRegistry.shared.privacy(for: conversation.id)
            }()
            if convPrivacy == .normal {
                delegates.invoke { $0.assistantService(self, turnCompletedWith: userText, assistantText: assistantText) }
                delegates.invoke { $0.assistantService(self, turnCompletedFor: conversation, userText: userText) }
            }
        }

        // Plan-file revert support: snapshot the live plan into the edit
        // snapshot store at the end of every successful top-level turn so
        // mid-run plan mutations show up in the revert UI alongside any
        // workspace file edits made in the same turn. Sub-agent runs
        // (eventTag != nil) skip this — the parent turn's snapshot covers them.
        if eventTag == nil,
           let pm = planFileManager, pm.hasActivePlan,
           let store = editSnapshotStore {
            pm.snapshot(into: store, conversationID: conversation.id.uuidString)
        }
    }

    func cancel() {
        isProcessing = false
        updateToolStatus(.idle, task: "")
        currentActivity = ""
    }

    func resetSessionTokens() {
        sessionTokenTotal = 0
    }

    /// Recompute `sessionTokenTotal` from a conversation snapshot. Called by
    /// `ChatViewModel.restoreCompactedSegment` after the user re-inflates a
    /// previously compacted slice so the cost guard reflects the new size.
    func recomputeSessionTokens(from conversation: Conversation) {
        sessionTokenTotal = MessageWindowUtils.estimateConversationTokens(conversation)
    }

    // MARK: - Grounding (anti-hallucination)

    /// Run the ground checker against the last assistant message in the
    /// conversation, then either annotate or rewrite that message based on
    /// `settings.groundingMode`. Updates the message metadata so the chat
    /// bubble can render the verified pill or correction note. No-op when
    /// the checker is unwired, the mode is `.off`, this is a sub-agent run,
    /// or the last assistant message has no text body.
    private func runGroundingCheckIfEnabled(conversation: inout Conversation, settings: BiscuitsSettings) async {
        let mode = settings.groundingMode
        guard mode != .off, let checker = groundingChecker else { return }
        if eventTag != nil { return }

        guard let lastIdx = conversation.messages.lastIndex(where: { $0.role == .assistant }) else { return }
        let last = conversation.messages[lastIdx]
        let trimmed = last.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return }

        updateToolStatus(.thinking, task: "Verifying claims…")
        currentActivity = "Grounding check"

        let outcome = await checker.check(messageText: trimmed)

        var meta = conversation.messages[lastIdx].metadata ?? MessageMetadata()
        switch outcome.status {
        case .verified:
            meta.groundingStatus = "verified"
        case .corrected:
            meta.groundingStatus = "corrected"
            meta.groundingNote = outcome.note
            if let note = outcome.note {
                switch mode {
                case .preSend:
                    // Rewrite the message text outright. The original streamed
                    // version was already shown via streaming events, but the
                    // canonical history (and any future render) sees only the
                    // corrected version.
                    conversation.messages[lastIdx].text =
                        "I incorrectly stated something. Verified state:\n\(note)\n\nOriginal reply:\n\(last.text)"
                case .postCheck:
                    // Append a small correction footer to the message text so
                    // the user can see both the original reply and the failed
                    // claims at a glance.
                    conversation.messages[lastIdx].text =
                        last.text + "\n\n[✗ Grounding check failed]\n\(note)"
                case .off:
                    break
                }
            }
        case .unknown:
            meta.groundingStatus = "unknown"
        }
        conversation.messages[lastIdx].metadata = meta
        delegates.invoke { $0.assistantService(self, conversationDidChange: conversation) }
    }

    // MARK: - Replay snapshot helpers (Feature 20)

    /// Snapshot the agent state that's not in the conversation: persona,
    /// collaboration agent, soul.md, memories.md, the tool catalog, and the
    /// model/provider settings (sanitized of credentials). Called once at the
    /// top of `send(...)` before the user message is appended.
    private func buildReplayContext(settings: BiscuitsSettings) async -> ReplayContext {
        let persona = personaManager?.activePersona
        let collab = collaborationManager?.activeAgent
        let soul = await userProfileStore?.loadSoul()
        let memories = await userProfileStore?.loadMemories()
        let toolNames = toolRouter.allToolNames().sorted()
        // Capture the Anthropic-format definitions because that format is the
        // canonical "what the model saw" — it includes input_schema directly.
        let rawDefs = toolRouter.allToolDefinitions(format: .anthropic)
        var defsJSON: [String] = []
        defsJSON.reserveCapacity(rawDefs.count)
        for def in rawDefs {
            if let data = try? JSONSerialization.data(withJSONObject: def),
               let str = String(data: data, encoding: .utf8) {
                defsJSON.append(str)
            }
        }
        return ReplayContext(
            activePersonaID: persona?.id,
            activePersonaName: persona?.name,
            activeCollaborationAgentID: collab?.id,
            activeCollaborationAgentName: collab?.name,
            soulContent: soul,
            memoriesContent: memories,
            toolNames: toolNames,
            toolCatalogHash: ReplayToolHash.hash(toolNames: toolNames),
            toolDefinitionsJSON: defsJSON,
            sanitizedSettings: settings.sanitizedForReplay()
        )
    }

    /// Finalize the in-flight replay builder (if any) and persist the snapshot
    /// to `replayStore`. Called from both the success and error paths of
    /// `send(...)`. Failures during persistence are logged and swallowed —
    /// snapshotting is best-effort and must never break a real turn.
    private func saveReplayIfNeeded(conversationAfter: Conversation) async {
        guard let store = replayStore, let builder = currentReplayBuilder else { return }
        currentReplayBuilder = nil
        let inTok = replayInputTokens > 0 ? replayInputTokens : nil
        let outTok = replayOutputTokens > 0 ? replayOutputTokens : nil
        do {
            _ = try await store.save(
                builder: builder,
                conversationAfter: conversationAfter,
                inputTokens: inTok,
                outputTokens: outTok
            )
        } catch {
            BiscuitsLog.assistant.warning("ReplayStore.save failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Utility Completion (no tools, no streaming)

    /// Lightweight one-shot completion used for utility tasks like memory extraction.
    /// Skips tool definitions, streaming, and the system prompt builder so it costs
    /// the minimum tokens. Returns the assistant's text reply, or nil on failure.
    func utilityCompletion(system: String, user: String) async -> String? {
        let settings = settingsStore.settings
        guard settings.isModelConfigured else { return nil }
        let stub = Conversation(messages: [
            AssistantMessage(role: .user, text: user)
        ])
        // Build a minimal request via the existing provider routers but bypass the
        // global system-prompt builder by overriding it through a temporary captured value.
        do {
            let credential = try await resolveAuthCredential(settings)
            let messages: [[String: Any]]
            if settings.modelProvider.usesAnthropicAPI {
                messages = ModelRequestBuilder.buildAnthropicMessages(stub.messages)
            } else {
                messages = ModelRequestBuilder.buildOpenAIMessages(stub.messages)
            }
            let req: URLRequest
            if settings.modelProvider.usesAnthropicAPI {
                req = try ModelRequestBuilder.buildAnthropicRequest(messages: messages, tools: [], settings: settings, system: system, credential: credential)
            } else if settings.modelProvider.usesGoogleAPI {
                req = try ModelRequestBuilder.buildGoogleRequest(messages: stub.messages, tools: [], settings: settings, system: system, credential: credential)
            } else {
                req = try ModelRequestBuilder.buildOpenAIRequest(messages: messages, tools: [], settings: settings, system: system, credential: credential)
            }
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
            let parsed: AssistantMessage
            let argParser: StreamParser.ToolArgumentParser = { [toolRouter] name, rawJSON in
                await toolRouter.parseToolArguments(name: name, rawJSON: rawJSON)
            }
            if settings.modelProvider.usesAnthropicAPI {
                parsed = try await StreamParser.parseAnthropic(data, start: Date(), model: settings.resolvedModelName, parseToolArguments: argParser)
            } else if settings.modelProvider.usesGoogleAPI {
                parsed = try await StreamParser.parseGoogle(data, start: Date(), model: settings.resolvedModelName, parseToolArguments: argParser)
            } else {
                parsed = try await StreamParser.parseOpenAI(data, start: Date(), model: settings.resolvedModelName, parseToolArguments: argParser)
            }
            return parsed.text
        } catch {
            BiscuitsLog.assistant.warning("utilityCompletion failed: \(error.localizedDescription)")
            return nil
        }
    }

    // Closure callbacks removed — replaced by `delegates` (MulticastDelegate<AssistantServiceDelegate>).

    // MARK: - Network-Aware Model Call with Automatic Retry

    /// Calls the model, transparently retrying on transient network failures
    /// (Wi-Fi disconnect, DNS hiccup, temporary server 5xx, 429 rate-limit).
    /// Uses exponential backoff with jitter via `RetryPolicy`.
    private func callModelWithRetry(conversation: Conversation, settings: BiscuitsSettings) async throws -> AssistantMessage {
        let policy = RetryPolicy.default
        var attempts = 0
        var lastError: Error?

        while attempts < policy.maxAttempts {
            attempts += 1
            do {
                if settings.supportsStreaming {
                    streamingText = ""
                    let response = try await callModelStreaming(conversation: conversation, settings: settings) { [weak self] partial in
                        self?.streamingText = partial
                        self?.lastActivityAt = Date()
                    }
                    // Don't clear streamingText here — the `defer` in send() clears it after
                    // the assistant response has been appended to the conversation, which
                    // avoids a one-frame flicker between "streaming bubble disappears" and
                    // "final message appears".
                    return response
                } else {
                    return try await callModel(conversation: conversation, settings: settings)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error

                // Determine if this error is retryable
                let shouldRetry: Bool
                var retryAfterOverride: TimeInterval?

                if policy.isRetryable(error: error) {
                    shouldRetry = true
                } else if let serviceError = error as? AssistantServiceError,
                          case .apiError(let message) = serviceError {
                    // Try to extract an HTTP status code from the error message
                    if let code = Self.extractHTTPStatusCode(from: message),
                       policy.isRetryable(statusCode: code) {
                        shouldRetry = true
                        // For 429, try to parse a Retry-After hint from the message
                        if code == 429, let ra = Self.extractRetryAfter(from: message) {
                            retryAfterOverride = ra
                        }
                    } else {
                        shouldRetry = false
                    }
                } else {
                    shouldRetry = false
                }

                guard shouldRetry, attempts < policy.maxAttempts else {
                    throw error
                }

                let delay = retryAfterOverride ?? policy.delay(forAttempt: attempts)
                BiscuitsLog.assistant.warning("Transient error on attempt \(attempts)/\(policy.maxAttempts); retrying in \(String(format: "%.1f", delay))s — \(error.localizedDescription)")
                currentActivity = "Network issue — retrying (\(attempts)/\(policy.maxAttempts))"
                updateToolStatus(.thinking, task: "Retrying after transient error…")
                streamingEvents.send(.retryProgress(attempt: attempts, maxAttempts: policy.maxAttempts, delaySeconds: delay))

                let delayNanos = UInt64(delay * 1_000_000_000)
                try? await Task.sleep(nanoseconds: delayNanos)
            }
        }

        // All retries exhausted — throw the last error (should not normally reach here
        // because the guard inside the loop throws, but acts as a safety net).
        throw lastError ?? AssistantServiceError.networkError("All \(policy.maxAttempts) retry attempts exhausted")
    }

    /// Try to extract an HTTP status code from an error message string.
    /// Looks for patterns like "HTTP 429", "status 503", "status_code: 500".
    private static func extractHTTPStatusCode(from message: String) -> Int? {
        let patterns = [
            #"(?i)HTTP\s+(\d{3})"#,
            #"(?i)status[\s_:]+(\d{3})"#,
            #"(?i)(\d{3})\s+(Too Many Requests|Internal Server Error|Bad Gateway|Service Unavailable)"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: message, range: NSRange(message.startIndex..., in: message)),
               let range = Range(match.range(at: 1), in: message),
               let code = Int(message[range]) {
                return code
            }
        }
        return nil
    }

    /// Try to parse a Retry-After value (in seconds) from an error message.
    /// Looks for "Retry-After: 5" or "retry_after: 2.5" style hints.
    private static func extractRetryAfter(from message: String) -> TimeInterval? {
        let pattern = #"(?i)retry[\-_\s]*after[\s:]+(\d+\.?\d*)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: message, range: NSRange(message.startIndex..., in: message)),
              let range = Range(match.range(at: 1), in: message),
              let seconds = Double(message[range]) else { return nil }
        // Clamp to a sane range: at least 1s, at most 120s
        return max(1.0, min(seconds, 120.0))
    }

    private func callModel(conversation: Conversation, settings: BiscuitsSettings) async throws -> AssistantMessage {
        let start = Date()
        let lastUserMessage = conversation.messages.last(where: { $0.role == .user })?.text
        let complexity: RequestComplexity = forceComplexClassification
            ? .complex
            : ComplexityClassifier.classify(userMessage: lastUserMessage ?? "", conversation: conversation)
        // Trivial turns skip soul/memories entirely — they're cached on disk and don't
        // help with small-talk. Standard/complex still get them.
        let soul: String?
        let memories: String?
        if complexity == .trivial {
            soul = nil; memories = nil
        } else {
            soul = await userProfileStore?.loadSoul()
            memories = await userProfileStore?.loadMemories()
        }
        let promptBlocks = SystemPromptBuilder.buildSystemPromptBlocks(settings, userMessage: lastUserMessage, soul: soul, memories: memories, complexity: complexity, personaManager: personaManager, collaborationManager: collaborationManager, pluginManager: pluginManager, customToolManager: customToolManager, retrievalEngine: retrievalEngine, testHarness: testHarness, planFileManager: planFileManager, intelligentRouter: intelligentRouter)
        let system = promptBlocks.flatString
        lastSystemPromptSnapshot = system

        // Tool definitions: trivial → core only, standard → intent-filtered, complex → all.
        // For Anthropic non-trivial turns we always send the full catalog so the cache
        // prefix stays stable across turns — relevantToolDefinitions changes per-message
        // and would otherwise invalidate the prompt cache on every turn.
        let format: ToolDefinitionFormat = settings.modelProvider.usesAnthropicAPI ? .anthropic : .openAI
        let tools: [[String: Any]]
        switch complexity {
        case .complex:
            tools = toolRouter.allToolDefinitions(format: format)
        case .standard:
            if settings.modelProvider.usesAnthropicAPI {
                tools = toolRouter.allToolDefinitions(format: format)
            } else {
                tools = toolRouter.relevantToolDefinitions(
                    for: lastUserMessage ?? "",
                    format: format,
                    recentToolCallNames: ComplexityClassifier.recentToolCallNames(in: conversation)
                )
            }
        case .trivial:
            tools = toolRouter.relevantToolDefinitions(
                for: lastUserMessage ?? "",
                format: format,
                recentToolCallNames: ComplexityClassifier.recentToolCallNames(in: conversation),
                trivial: true
            )
        }

        // Sliding window over the conversation history. Keep the last 6 turn pairs.
        let windowedMsgs = MessageWindowUtils.windowedMessages(conversation.messages, maxTurnPairs: 6)

        // Build messages in the right format for the provider
        let messages: [[String: Any]]
        if settings.modelProvider.usesAnthropicAPI {
            messages = ModelRequestBuilder.buildAnthropicMessages(windowedMsgs)
        } else {
            messages = ModelRequestBuilder.buildOpenAIMessages(windowedMsgs)
        }

        // Resolve the auth credential — API key or OAuth token
        let authCredential = try await resolveAuthCredential(settings)

        let request: URLRequest
        if settings.modelProvider.usesAnthropicAPI {
            request = try ModelRequestBuilder.buildAnthropicRequest(messages: messages, tools: tools, settings: settings, system: system, credential: authCredential, systemContent: promptBlocks.anthropicSystemContent, pluginManager: pluginManager)
        } else if settings.modelProvider.usesGoogleAPI {
            request = try ModelRequestBuilder.buildGoogleRequest(messages: windowedMsgs, tools: tools, settings: settings, system: system, credential: authCredential)
        } else {
            request = try ModelRequestBuilder.buildOpenAIRequest(messages: messages, tools: tools, settings: settings, system: system, credential: authCredential)
        }

        let data: Data
        let http: HTTPURLResponse
        if let apiGateway {
            (data, http) = try await apiGateway.execute(service: "llm", request: request)
        } else {
            let (d, resp) = try await session.data(for: request)
            data = d
            guard let r = resp as? HTTPURLResponse else {
                throw AssistantServiceError.networkError("Non-HTTP response")
            }
            http = r
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            if http.statusCode == 401 { throw AssistantServiceError.apiError("Authentication failed (401). Check your API key or re-login with OAuth.") }
            throw AssistantServiceError.apiError("Status \(http.statusCode): \(String(body.prefix(400)))")
        }

        let argParser: StreamParser.ToolArgumentParser = { [toolRouter] name, rawJSON in
            await toolRouter.parseToolArguments(name: name, rawJSON: rawJSON)
        }
        let parsed: AssistantMessage
        if settings.modelProvider.usesAnthropicAPI {
            parsed = try await StreamParser.parseAnthropic(data, start: start, model: settings.resolvedModelName, parseToolArguments: argParser)
        } else if settings.modelProvider.usesGoogleAPI {
            parsed = try await StreamParser.parseGoogle(data, start: start, model: settings.resolvedModelName, parseToolArguments: argParser)
        } else {
            parsed = try await StreamParser.parseOpenAI(data, start: start, model: settings.resolvedModelName, parseToolArguments: argParser)
        }

        // Emit streaming events so the UI displays the response in the chat
        // bubble even when the non-streaming path is used (e.g. streamingEnabled
        // is off). Without these events the ChatViewModel never inserts a
        // placeholder message and the response can appear missing.
        streamingEvents.send(.started(messageID: parsed.id))
        if !parsed.text.isEmpty {
            streamingEvents.send(.contentDelta(messageID: parsed.id, delta: parsed.text))
        }
        if let toolCalls = parsed.toolCalls {
            for call in toolCalls {
                streamingEvents.send(.toolCallReady(messageID: parsed.id, call: call))
            }
        }
        streamingEvents.send(.done(messageID: parsed.id))

        return parsed
    }

    // MARK: - Streaming

    private func callModelStreaming(
        conversation: Conversation,
        settings: BiscuitsSettings,
        onDelta: @escaping (String) -> Void
    ) async throws -> AssistantMessage {
        let start = Date()
        let lastUserMessage = conversation.messages.last(where: { $0.role == .user })?.text
        let complexity: RequestComplexity = forceComplexClassification
            ? .complex
            : ComplexityClassifier.classify(userMessage: lastUserMessage ?? "", conversation: conversation)
        let soul: String?
        let memories: String?
        if complexity == .trivial {
            soul = nil; memories = nil
        } else {
            soul = await userProfileStore?.loadSoul()
            memories = await userProfileStore?.loadMemories()
        }
        let promptBlocks = SystemPromptBuilder.buildSystemPromptBlocks(settings, userMessage: lastUserMessage, soul: soul, memories: memories, complexity: complexity, personaManager: personaManager, collaborationManager: collaborationManager, pluginManager: pluginManager, customToolManager: customToolManager, retrievalEngine: retrievalEngine, testHarness: testHarness, planFileManager: planFileManager, intelligentRouter: intelligentRouter)
        let system = promptBlocks.flatString
        lastSystemPromptSnapshot = system

        // For Anthropic, send the full tool catalog so the cache prefix stays stable
        // across turns. relevantToolDefinitions varies with the user message and would
        // otherwise invalidate the prompt cache on every request.
        let format: ToolDefinitionFormat = settings.modelProvider.usesAnthropicAPI ? .anthropic : .openAI
        let tools: [[String: Any]]
        switch complexity {
        case .complex:
            tools = toolRouter.allToolDefinitions(format: format)
        case .standard:
            if settings.modelProvider.usesAnthropicAPI {
                tools = toolRouter.allToolDefinitions(format: format)
            } else {
                tools = toolRouter.relevantToolDefinitions(
                    for: lastUserMessage ?? "",
                    format: format,
                    recentToolCallNames: ComplexityClassifier.recentToolCallNames(in: conversation)
                )
            }
        case .trivial:
            tools = toolRouter.relevantToolDefinitions(
                for: lastUserMessage ?? "",
                format: format,
                recentToolCallNames: ComplexityClassifier.recentToolCallNames(in: conversation),
                trivial: true
            )
        }

        let windowedMsgs = MessageWindowUtils.windowedMessages(conversation.messages, maxTurnPairs: 6)
        let authCredential = try await resolveAuthCredential(settings)

        let request: URLRequest
        if settings.modelProvider.usesAnthropicAPI {
            let messages = ModelRequestBuilder.buildAnthropicMessages(windowedMsgs)
            request = try ModelRequestBuilder.buildAnthropicRequest(messages: messages, tools: tools, settings: settings, system: system, credential: authCredential, stream: true, systemContent: promptBlocks.anthropicSystemContent, pluginManager: pluginManager)
        } else if settings.modelProvider.usesGoogleAPI {
            request = try ModelRequestBuilder.buildGoogleStreamRequest(messages: windowedMsgs, tools: tools, settings: settings, system: system, credential: authCredential)
        } else {
            let messages = ModelRequestBuilder.buildOpenAIMessages(windowedMsgs)
            request = try ModelRequestBuilder.buildOpenAIRequest(messages: messages, tools: tools, settings: settings, system: system, credential: authCredential, stream: true)
        }

        let (bytes, resp) = try await session.bytes(for: request)
        guard let http = resp as? HTTPURLResponse else {
            throw AssistantServiceError.networkError("Non-HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            // Collect error body from stream
            var errorData = Data()
            for try await byte in bytes { errorData.append(byte); if errorData.count > 2000 { break } }
            let body = String(data: errorData, encoding: .utf8) ?? ""
            if http.statusCode == 401 { throw AssistantServiceError.apiError("Authentication failed (401). Check your API key or re-login with OAuth.") }
            throw AssistantServiceError.apiError("Status \(http.statusCode): \(String(body.prefix(400)))")
        }

        var accumulatedText = ""
        var accumulatedToolCalls: [ToolCall] = []
        // Partial tool call accumulators (OpenAI sends tool calls in chunks)
        var partialToolCalls: [Int: (id: String, name: String, args: String)] = [:]
        // Anthropic tool block accumulators (Anthropic streams tool input via input_json_delta)
        var anthropicPartialBlocks: [Int: (id: String, name: String, args: String)] = [:]
        // Token metrics tracking
        var metrics = StreamingMetrics(startTime: start)
        streamingMetrics = metrics

        // Stable id for the in-progress assistant message. ChatViewModel inserts a
        // placeholder with this id on `.started`, then mutates its text in place as
        // `.contentDelta` events arrive — so the bubble grows token-by-token in the
        // real conversation rather than a separate ghost view.
        let messageID = UUID()
        streamingEvents.send(.started(messageID: messageID))

        // Local closures the parsers call for each text fragment / tool call. They
        // both forward to the live event stream AND drive the cumulative-text
        // callback so existing subscribers (e.g. AppCoordinator throttled broadcast
        // to local web/gateway) keep working unchanged.
        let emitDelta: (String) -> Void = { [streamingEvents] delta in
            streamingEvents.send(.contentDelta(messageID: messageID, delta: delta))
        }
        let emitToolReady: (ToolCall) -> Void = { [streamingEvents] call in
            streamingEvents.send(.toolCallReady(messageID: messageID, call: call))
        }
        let sseArgParser: StreamParser.ToolArgumentParser = { [toolRouter] name, rawJSON in
            await toolRouter.parseToolArguments(name: name, rawJSON: rawJSON)
        }

        for try await line in bytes.lines {
            guard line.hasPrefix("data: ") else { continue }
            let payload = String(line.dropFirst(6))
            if payload == "[DONE]" { break }
            guard let json = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else {
                // Surface dropped chunks for debugging — silent skips here used to mask
                // provider format mismatches and partial-frame bugs.
                BiscuitsLog.assistant.debug("Dropped SSE chunk (provider: \(settings.modelProvider.rawValue, privacy: .public)): \(payload.prefix(200), privacy: .public)")
                continue
            }

            if settings.modelProvider.usesAnthropicAPI {
                await StreamParser.parseAnthropicSSE(json, text: &accumulatedText, toolCalls: &accumulatedToolCalls,
                                        partialBlocks: &anthropicPartialBlocks, metrics: &metrics,
                                        onTextDelta: emitDelta, onToolReady: emitToolReady, parseToolArguments: sseArgParser)
            } else if settings.modelProvider.usesGoogleAPI {
                await StreamParser.parseGoogleSSE(json, text: &accumulatedText, toolCalls: &accumulatedToolCalls,
                                     metrics: &metrics, onTextDelta: emitDelta, onToolReady: emitToolReady, parseToolArguments: sseArgParser)
            } else {
                StreamParser.parseOpenAISSE(json, text: &accumulatedText, partialToolCalls: &partialToolCalls,
                               metrics: &metrics, onTextDelta: emitDelta)
            }

            streamingMetrics = metrics
            streamingEvents.send(.metricsUpdate(metrics))
            onDelta(accumulatedText)
        }

        // Finalize OpenAI partial tool calls. OpenAI doesn't have a "block_stop"
        // event so we collect them once at the end and emit toolCallReady here.
        // Argument JSON is routed through `toolRouter.parseToolArguments` so the
        // self-repair layer can fix malformed payloads from weak models.
        if !settings.modelProvider.usesAnthropicAPI && !settings.modelProvider.usesGoogleAPI {
            for (_, partial) in partialToolCalls.sorted(by: { $0.key < $1.key }) {
                let args = await toolRouter.parseToolArguments(name: partial.name, rawJSON: partial.args)
                let call = ToolCall(id: partial.id, name: partial.name, arguments: args)
                accumulatedToolCalls.append(call)
                streamingEvents.send(.toolCallReady(messageID: messageID, call: call))
            }
        }

        // If the stream completed but we got nothing — no text, no tool calls — at least
        // surface a placeholder so the assistant bubble isn't an invisible blank.
        if accumulatedText.isEmpty && accumulatedToolCalls.isEmpty {
            BiscuitsLog.assistant.warning("Stream completed with empty response (no text, no tool calls) — provider: \(settings.modelProvider.rawValue, privacy: .public), model: \(settings.resolvedModelName, privacy: .public)")
            accumulatedText = "(model returned an empty response)"
            streamingEvents.send(.contentDelta(messageID: messageID, delta: accumulatedText))
        }

        streamingMetrics = nil
        streamingEvents.send(.done(messageID: messageID))
        return AssistantMessage(
            id: messageID,
            role: .assistant,
            text: accumulatedText,
            toolCalls: accumulatedToolCalls.isEmpty ? nil : accumulatedToolCalls,
            metadata: MessageMetadata(
                modelUsed: settings.resolvedModelName,
                tokensUsed: metrics.totalTokens > 0 ? metrics.totalTokens : nil,
                latencyMs: Date().timeIntervalSince(start) * 1000,
                inputTokens: metrics.inputTokens > 0 ? metrics.inputTokens : nil,
                outputTokens: metrics.outputTokens > 0 ? metrics.outputTokens : nil,
                cacheCreationInputTokens: metrics.cacheCreationInputTokens > 0 ? metrics.cacheCreationInputTokens : nil,
                cacheReadInputTokens: metrics.cacheReadInputTokens > 0 ? metrics.cacheReadInputTokens : nil
            )
        )
    }


    /// Resolve the authentication credential based on settings.
    /// Returns the bearer token or API key string. Throws an actionable error
    /// if no credential is available — local providers (Ollama, LM Studio, custom)
    /// are exempt because they don't require auth.
    private func resolveAuthCredential(_ settings: BiscuitsSettings) async throws -> String {
        if settings.usesOAuth, let oauth = oauthManager, let provider = settings.modelProvider.oauthProvider {
            let token = try await oauth.validToken(for: provider, googleClientID: settings.googleClientID)
            return token.accessToken
        }
        // Try the in-memory settings key first
        let key = settings.apiKey.trimmedBiscuitsValue
        if !key.isEmpty { return key }
        // Fallback: try the Keychain (key saved during setup but may not have been persisted to settings JSON)
        if let keychainKey = KeychainHelper.shared.loadAPIKey(for: settings.modelProvider.rawValue),
           !keychainKey.trimmedBiscuitsValue.isEmpty {
            return keychainKey
        }
        // Local providers don't need a credential — let them through with empty.
        let provider = settings.modelProvider
        if provider == .ollama || provider == .lmStudio || provider == .custom || provider == .none {
            return ""
        }
        BiscuitsLog.assistant.warning("No credential for \(provider.rawValue, privacy: .public) — checked in-memory settings + Keychain")
        throw AssistantServiceError.apiError(
            "No API key configured for \(provider.title). Open Settings → AI Provider and paste your key."
        )
    }


    /// Auto-select the best collaboration agent based on the user's message.
    /// Personas are user-controlled only — they must be activated explicitly via
    /// the UI or by the user saying "ask my lawyer", "switch to ..." etc.
    /// Keyword-based auto-detection of personas is disabled.
    private func autoSelectAgent(for message: String) {
        // Skip if something is already active
        if collaborationManager?.activeAgent != nil { return }
        if personaManager?.activePersona != nil { return }

        // Check for explicit persona switch ("ask my lawyer", "switch to ...")
        // This is user-initiated — they're deliberately requesting a persona.
        if let persona = personaManager?.detectExplicitSwitch(message: message) {
            personaManager?.activate(persona)
            return
        }

        // Score collaboration agents if available
        if let catalog = collaborationManager?.catalog, !catalog.agents.isEmpty {
            let lower = message.lowercased()
            let words = Set(lower.split(separator: " ").map(String.init))

            var bestAgent: CollaborationAgent?
            var bestScore = 0

            for agent in catalog.agents {
                var score = 0
                let fields = [agent.name, agent.description, agent.vibe, agent.division]
                for field in fields {
                    let fieldWords = Set(field.lowercased().split(separator: " ").map(String.init))
                    score += words.intersection(fieldWords).count
                }
                // Bonus for substring match in description/vibe
                if agent.description.lowercased().split(separator: " ").contains(where: { lower.contains($0) && $0.count > 3 }) {
                    score += 1
                }
                if score > bestScore {
                    bestScore = score
                    bestAgent = agent
                }
            }

            // Require at least 2 word overlaps to activate
            if bestScore >= 2, let agent = bestAgent {
                collaborationManager?.activate(agentID: agent.id)
                return
            }
        }
    }


}
