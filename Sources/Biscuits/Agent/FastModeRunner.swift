import Foundation
import Combine

// MARK: - Fast Mode Errors

enum FastModeError: LocalizedError {
    case notEnabled
    case alreadyRunning
    case decompositionFailed(String)
    case noSubtasksGenerated
    case allAgentsFailed(String)
    case teamSizeLimitExceeded(Int)
    case mergeFailed(String)

    var errorDescription: String? {
        switch self {
        case .notEnabled:
            return "Fast Mode is not enabled. Enable it in Settings > Agent."
        case .alreadyRunning:
            return "A Fast Mode run is already in progress. Wait for it to complete or cancel it first."
        case .decompositionFailed(let why):
            return "Fast Mode could not decompose the task: \(why)"
        case .noSubtasksGenerated:
            return "Fast Mode decomposition produced no parallelizable subtasks."
        case .allAgentsFailed(let summary):
            return "Every sub-agent in the fast-mode team failed: \(summary)"
        case .teamSizeLimitExceeded(let cap):
            return "Fast Mode team size \(cap) exceeds the maximum allowed."
        case .mergeFailed(let why):
            return "Fast Mode merge step failed: \(why)"
        }
    }
}

// MARK: - Fast Mode Subtask

/// A single parallelizable subtask produced by the decomposition step.
struct FastModeSubtask: Identifiable {
    let id = UUID()
    /// Zero-based index within the team. Stable across the result array.
    let index: Int
    /// Short role label for the sub-agent (e.g. "Backend Engineer", "Test Writer").
    let role: String
    /// Full prompt the sub-agent receives, including role context and shared
    /// scratchpad instructions.
    let prompt: String
    /// Tool names the sub-agent is allowed to call. Must be a subset of the
    /// parent router's tools.
    let toolAllowlist: [String]?
}

/// One sub-agent's result within a fast-mode team execution.
struct FastModeAgentResult: Identifiable {
    let id = UUID()
    /// The subtask this agent was assigned.
    let subtask: FastModeSubtask
    /// The sub-agent's final assistant text. Empty when the agent failed.
    let answer: String
    /// Wall-clock duration in seconds.
    let durationSeconds: Double
    /// Set when the sub-agent threw before producing a useful answer.
    let error: String?

    var didSucceed: Bool { error == nil && !answer.isEmpty }
}

/// Aggregate output of one fast-mode run.
struct FastModeResult {
    let agents: [FastModeAgentResult]
    /// Synthesized answer from the merge step. Empty when merge returned nothing.
    let merged: String
    /// Lines written to the shared scratchpad by sub-agents.
    let scratchpadLines: [String]
    /// Estimated USD cost of this fast-mode run.
    let estimatedCostUSD: Double
}

// MARK: - Live UI State

/// Status of a single sub-agent inside an in-flight Fast Mode run. Drives the
/// status icon in `FastModeProgressView` so the user can see at a glance
/// which slot is pending / actively executing / done / errored.
enum FastModeAgentStatus: Equatable {
    case pending
    case working
    case completed
    case failed
}

/// Live, observable state for a single sub-agent within an in-flight run.
/// Mutated on the main actor by `FastModeRunner` as the run progresses; the
/// progress view binds to `FastModeRunner.activeRun.agents` to render rows.
///
/// `toolCalls` is appended to as the corresponding sub-agent's `AssistantService`
/// emits `AgentEvent.toolCall` events tagged with this agent's `slotID`. Capped
/// at `maxToolCallsPerAgent` to satisfy the unbounded-Text-render anti-pattern
/// documented in the project guardrails (item #5) — the diff disclosure is intended to be
/// a one-line-per-tool summary, not a verbose log.
struct FastModeAgentState: Identifiable, Equatable {
    let id = UUID()
    /// Stable position within the team. Matches the index attached to events.
    let index: Int
    /// Short role label rendered in the progress view (e.g. "Backend Engineer").
    let role: String
    var status: FastModeAgentStatus
    /// Names of tools the sub-agent has called so far this run, oldest first.
    /// Capped so the rendered list stays bounded.
    var toolCalls: [String]
    /// Names of skills the sub-agent's retriever consulted this run. Currently
    /// best-effort — populated from event metadata when present.
    var skillsUsed: [String]
    var startedAt: Date?
    var completedAt: Date?
    var errorMessage: String?
    /// Set when the user dismisses a finished row from the inline list. The
    /// row is filtered out of the progress view but the underlying record
    /// stays so the workspace panel can still display the full history.
    var dismissedFromInline: Bool = false

    /// Cap on per-agent tool-call list rendering. The 50th-and-beyond calls
    /// are dropped from the visible list; a "Truncated — N more not shown"
    /// suffix surfaces in the view.
    static let maxToolCallsPerAgent = 50
}

/// Coarse-grained run lifecycle. Drives the run-level state copy (decomposing
/// vs running vs merging) and the global progress summary.
enum FastModeRunStatus: Equatable {
    case decomposing
    case running
    case merging
    case completed
    case failed(String)
}

/// Live, observable state for a single in-flight Fast Mode run. The progress
/// view binds to this. Set to nil when no run is active.
struct FastModeRunState: Identifiable, Equatable {
    let id = UUID()
    /// User-facing description of the task, displayed verbatim in the header.
    let task: String
    /// Each subtask's live state, ordered by subtask index. Mutated as the
    /// run progresses.
    var agents: [FastModeAgentState]
    var status: FastModeRunStatus
    /// When this run was kicked off by the user (slash command or lightning
    /// button), this is the placeholder assistant message in the conversation
    /// that will be filled in with the merged result. nil for tool-initiated
    /// runs (the `fast_mode` tool path appends its own tool result message).
    var placeholderMessageID: UUID?
    /// Conversation that owns the placeholder, if any.
    var conversationID: UUID?
    /// Wall-clock start of the run, used to compute "elapsed" badges.
    let startedAt: Date

    /// Convenience: number of agents in each terminal state, for the footer.
    var doneCount: Int { agents.filter { $0.status == .completed }.count }
    var failedCount: Int { agents.filter { $0.status == .failed }.count }
    var workingCount: Int { agents.filter { $0.status == .working }.count }
    var pendingCount: Int { agents.filter { $0.status == .pending }.count }
}

// MARK: - FastModeRunner

/// Takes a user's task and dispatches it to a fixed roster of specialist
/// subagents (defined in `defaultRoster`) running in parallel, then merges
/// their outputs into one coherent response.
///
/// The roster is intentionally extensible: each entry is a subagent id from
/// `SubagentRegistry` (`Subagents.swift`). The current default is
/// `["coder", "bughunter"]` — the Coder produces code for the task while the
/// Bug Hunter scans the workspace for defects. Add more agent ids to
/// `defaultRoster` to expand the Fast Mode team without touching any other
/// code path. The slash command `/agent <name> <task>` continues to expose
/// each subagent for single-shot, hand-picked invocation.
///
/// Design:
///   - Sub-agents share the same workspace (read/write files via LinuxBridge).
///   - A shared scratchpad at `/root/.fast_mode/scratchpad.md` enables
///     lightweight cross-agent communication (each agent can read and append).
///   - After all agents finish, a merge step synthesizes individual outputs.
///   - Each sub-agent is dispatched with the matching subagent's full system
///     prompt (via `SubagentInvocationBuilder.wrap`), so the Coder writes
///     working code and the Bug Hunter hunts for real defects — they are not
///     LLM-decomposed generic "engineer / tester" roles.
///
/// Inherits the parent's settings, OAuth, API gateway, event store, permission
/// matrix, and cost governor so budget enforcement applies uniformly.
///
/// `ObservableObject` conformance: the `activeRun` published property surfaces
/// the live in-flight state to `FastModeProgressView` (both the inline chat
/// rendering and the workspace panel). Mutations happen on the main actor —
/// the runner is `@MainActor` — and fire at most once per sub-agent
/// transition plus one event per logged sub-agent tool call. With a 2–4 agent
/// roster and realistic tool-call rates (~3/sec/agent), this is well below
/// the streaming rate that would trip the project guardrails anti-pattern #4 — no throttle
/// needed.
@MainActor
final class FastModeRunner: ObservableObject {

    // MARK: - Roster (extensible)

    /// The fixed roster of subagent ids that Fast Mode dispatches in parallel
    /// when the user invokes `/fast <task>` or taps the lightning bolt. Each
    /// id must match a `Subagent.id` in `SubagentRegistry.all`. Order
    /// determines the agent index used for event tagging (`slot fast_<index>`)
    /// and the rendering order of agent rows in `FastModeProgressView`.
    ///
    /// To expand Fast Mode's team, append more ids here. Unknown ids are
    /// dropped at run time (with a log message) rather than crashing the
    /// dispatch.
    static let defaultRoster: [String] = ["coder", "bughunter"]

    // MARK: - Caps

    /// Hard upper bound on team size. Prevents runaway spawning. The active
    /// roster is currently smaller, but the cap defends against future
    /// expansion that might be accidentally unbounded.
    static let maxTeamSize = 5
    /// Default team size — derived from the roster.
    static var defaultTeamSize: Int { defaultRoster.count }
    /// Inner-loop turn budget per sub-agent.
    static let maxTurnsPerAgent = 8
    /// Default inner-loop turns.
    static let defaultTurnsPerAgent = 6
    /// Token wall per sub-agent (half the main loop's budget).
    static let perAgentTokenCap = 60_000
    /// Scratchpad path inside the VM.
    static let scratchpadPath = "/root/.fast_mode/scratchpad.md"

    /// Default write-capable allowlist for fast-mode sub-agents. These agents
    /// are doing real work (writing code, files, tests), so they need write
    /// tools — unlike the research-only defaults in SubAgentRunner.
    static let defaultWriteAllowlist: Set<String> = [
        // Read
        "files_list", "files_read", "files_search", "files_info",
        "browser_navigate", "browser_read_page", "browser_search",
        "browser_extract_links", "browser_history", "browser_back", "browser_fetch",
        "web_search",
        "code_view",
        "notes_read", "notes_list",
        "terminal_run", "terminal_read",
        // Write
        "files_write", "files_append", "files_mkdir", "files_move", "files_delete",
        "code_create", "code_open", "code_write", "code_edit", "code_insert", "code_save",
        "notes_create", "notes_edit", "notes_append", "notes_save",
        // DB
        "db_open", "db_query", "db_exec", "db_schema", "db_list",
    ]

    // MARK: - Dependencies

    private let settingsStore: BiscuitsSettingsStore
    private let parentRouter: AssistantToolRouter
    private let permissionMatrix: PermissionMatrix
    private let eventStore: AgentEventStore?
    private let oauthManager: OAuthManager?
    private let apiGateway: APIGateway?
    private let costGovernor: CostGovernor?
    private let session: URLSession

    /// Reference to LinuxBridge for scratchpad file operations.
    /// Optional because the bridge may not be available if VM boot failed.
    weak var linuxBridge: LinuxBridge?

    /// Reference to TaskPlanner for decomposition.
    var taskPlanner: TaskPlanner?

    // MARK: - Live UI State

    /// The single in-flight run, or nil when idle. SwiftUI views observe this
    /// via `@ObservedObject var runner: FastModeRunner`. Mutated only on the
    /// main actor.
    @Published private(set) var activeRun: FastModeRunState?

    /// Tracks the in-flight Task that's awaiting `runTeam`. Set by
    /// `startManagedRun(...)`; cleared when the task finishes or is cancelled.
    /// Lets `cancelActive()` propagate cancellation into the inner TaskGroup
    /// without forcing the caller to keep a Task handle around. `withTaskGroup`
    /// honors parent-task cancellation in Swift Concurrency.
    private var activeRunTask: Task<Void, Never>?
    /// Monotonically-increasing token used to compare-and-swap `activeRunTask`
    /// so a finishing task doesn't clobber a newer task's handle.
    private var activeRunToken: UInt64 = 0

    /// Subscription to `eventStore.eventPublisher` that filters by
    /// `slotID = "fast_<index>"` and appends per-agent tool call names. Set
    /// at run start, torn down at run end. The publisher is internally
    /// synchronized so a subscription from this MainActor-isolated class is
    /// safe.
    private var eventSubscription: AnyCancellable?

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

    // MARK: - Public Entry Point

    /// Run a fast-mode team execution. Decomposes the task, spawns parallel
    /// sub-agents, and returns the merged result.
    ///
    /// Surfaces live progress to `activeRun` for the duration of the run so
    /// `FastModeProgressView` (inline + workspace panel) can display per-agent
    /// status, tool calls, and skills used. Mutations to `activeRun` happen
    /// only on the main actor (this class is `@MainActor`-isolated). One
    /// run at a time: callers must wait for the previous run to complete or
    /// invoke `cancelActive()` first.
    ///
    /// - Parameters:
    ///   - task: The user's full task description.
    ///   - teamSize: Requested team size. Clamped to `1...maxTeamSize`.
    ///   - maxTurnsPerAgent: Inner loop cap per agent. Defaults to 6.
    ///   - parentToolCallID: ID of the parent's tool call (for event tagging).
    ///   - parentConversationID: ID of the parent conversation (for back-linking).
    ///   - parentMessageID: ID of the parent assistant message (for back-linking).
    ///   - placeholderMessageID: Optional UUID of a placeholder assistant
    ///     message in the active conversation that the chat UI created for
    ///     this run. Set by the user-initiated path (`/fast` slash command,
    ///     lightning button); nil for tool-initiated runs.
    ///   - conversationID: Optional UUID of the conversation owning the
    ///     placeholder message.
    func runTeam(
        task: String,
        teamSize: Int?,
        maxTurnsPerAgent: Int?,
        parentToolCallID: String,
        parentConversationID: String?,
        parentMessageID: String?,
        placeholderMessageID: UUID? = nil,
        conversationID: UUID? = nil
    ) async throws -> FastModeResult {
        // Guard against concurrent runs — two simultaneous `runTeam` calls
        // would race on `activeRun`, the scratchpad, and the event subscription.
        guard activeRun == nil else {
            throw FastModeError.alreadyRunning
        }

        let settings = settingsStore.settings
        guard settings.fastModeEnabled else {
            throw FastModeError.notEnabled
        }

        let resolvedTeamSize = max(1, min(teamSize ?? Self.defaultTeamSize, Self.maxTeamSize))
        let resolvedTurns = max(1, min(maxTurnsPerAgent ?? Self.defaultTurnsPerAgent, Self.maxTurnsPerAgent))

        // ── Initialize live UI state ─────────────────────────────────────
        // The progress view binds to `activeRun` and re-renders on each
        // assignment. Set early so the user sees the "Decomposing..." state
        // immediately rather than a blank panel while the LLM call runs.
        activeRun = FastModeRunState(
            task: task,
            agents: [],
            status: .decomposing,
            placeholderMessageID: placeholderMessageID,
            conversationID: conversationID,
            startedAt: Date()
        )
        // Subscribe to the structured event store so per-agent tool calls
        // surface in the progress view's diff disclosure. Filter by
        // metadata["slotID"] = "fast_<index>" — set in
        // `AssistantService.swift` when the eventTag carries a slotID.
        startEventSubscriptionForActiveRun()
        defer {
            // Always clear UI state and the subscription on exit, regardless
            // of whether the run succeeded, threw, or was cancelled.
            stopEventSubscription()
        }

        do {
            // ── Step 1: Build subtasks from the fixed roster ─────────────
            // No LLM decomposition — Fast Mode dispatches a deterministic
            // roster of specialist subagents (Coder + Bug Hunter by default).
            // See `defaultRoster` and the design rationale at the top of the
            // class. `teamSize` is honored as an upper bound so a future
            // override path could shrink the roster (e.g. budget-constrained
            // single-agent dispatch); it does not LLM-decompose.
            let subtasks = buildRosterSubtasks(task, cap: resolvedTeamSize)
            if subtasks.isEmpty {
                throw FastModeError.noSubtasksGenerated
            }

            // Hydrate the agent rows now that decomposition produced subtasks.
            // Each agent starts pending; `runSingleAgent` flips to .working
            // then to .completed/.failed as the per-task closure progresses.
            activeRun?.agents = subtasks.map {
                FastModeAgentState(
                    index: $0.index,
                    role: $0.role,
                    status: .pending,
                    toolCalls: [],
                    skillsUsed: []
                )
            }
            activeRun?.status = .running

            // ── Step 2: Initialize shared scratchpad ─────────────────────
            await initializeScratchpad(task: task, subtasks: subtasks)

            // ── Step 3: Spawn sub-agents in parallel ─────────────────────
            let costBefore = costGovernor?.costThisConversation ?? 0
            let agentResults = await runSubAgentsInParallel(
                subtasks: subtasks,
                maxTurns: resolvedTurns,
                parentToolCallID: parentToolCallID,
                parentConversationID: parentConversationID,
                parentMessageID: parentMessageID
            )

            // Check that at least one agent succeeded
            let successes = agentResults.filter(\.didSucceed)
            if successes.isEmpty {
                let errors = agentResults.compactMap(\.error).joined(separator: "; ")
                throw FastModeError.allAgentsFailed(errors.isEmpty ? "No output" : errors)
            }

            // ── Step 4: Read scratchpad contents ─────────────────────────
            let scratchpadLines = await readScratchpad()

            // ── Step 5: Merge results ────────────────────────────────────
            activeRun?.status = .merging
            let merged = await mergeResults(
                task: task,
                results: agentResults,
                scratchpadLines: scratchpadLines
            )

            let costAfter = costGovernor?.costThisConversation ?? 0
            let estimatedCost = max(0, costAfter - costBefore)

            // ── Step 6: Clean up scratchpad ──────────────────────────────
            await cleanupScratchpad()

            activeRun?.status = .completed

            return FastModeResult(
                agents: agentResults,
                merged: merged,
                scratchpadLines: scratchpadLines,
                estimatedCostUSD: estimatedCost
            )
        } catch {
            activeRun?.status = .failed(error.localizedDescription)
            throw error
        }
    }

    /// User-initiated entry point: starts a Fast Mode run from a slash command
    /// or the lightning bolt button in the chat input toolbar. Differs from
    /// `runTeam` only in that it generates a fresh parent tool-call ID (the
    /// caller doesn't have one — there is no enclosing model loop) and
    /// doesn't require parentConversationID / parentMessageID strings, since
    /// the caller threads through structured `UUID` values.
    ///
    /// The caller is expected to have already appended a placeholder
    /// assistant message to the conversation; pass its ID and the
    /// conversation's ID so the run can be back-linked. The placeholder is
    /// updated by the caller (typically `ChatViewModel.startFastMode`) after
    /// this method returns.
    func runForUser(
        task: String,
        teamSize: Int?,
        placeholderMessageID: UUID?,
        conversationID: UUID?
    ) async throws -> FastModeResult {
        try await runTeam(
            task: task,
            teamSize: teamSize,
            maxTurnsPerAgent: nil,
            parentToolCallID: UUID().uuidString,
            parentConversationID: conversationID?.uuidString,
            parentMessageID: placeholderMessageID?.uuidString,
            placeholderMessageID: placeholderMessageID,
            conversationID: conversationID
        )
    }

    /// Cancel the in-flight run. Safe to call when no run is active. Marks
    /// the active run as failed and tears down the event subscription. Note:
    /// the underlying TaskGroup is owned by `runTeam` — cancelling the
    /// activeRunTask propagates cancellation into every sub-agent's
    /// `AssistantService.send` because `withTaskGroup` honors parent-task
    /// cancellation in Swift Concurrency.
    func cancelActive() {
        guard let task = activeRunTask else { return }
        task.cancel()
        // The Task body's tail will mark the activeRun status as failed when
        // the cancellation surfaces; we do NOT clear `activeRun` here so the
        // failed terminal state is visible to the UI for at least one render
        // frame and the user can read why the run aborted.
    }

    /// Fire-and-forget user-initiated run. The returned closure is called
    /// on the main actor after the run completes (success or failure) with
    /// the result text and an `isError` flag, so the caller (chat VM) can
    /// fill in the placeholder assistant message it created.
    ///
    /// Stores the spawned `Task` in `activeRunTask` so `cancelActive()` can
    /// interrupt it without needing the caller to keep its own handle.
    func startManagedRun(
        task: String,
        teamSize: Int?,
        placeholderMessageID: UUID?,
        conversationID: UUID?,
        completion: @MainActor @escaping (String, Bool) -> Void
    ) {
        // Defensive: cancel any prior run before starting a new one. Two
        // concurrent runs would race on `activeRun` and produce undefined
        // UI state. Callers should already be guarding via the chat VM's
        // isProcessing flag, but we belt-and-suspenders here.
        activeRunTask?.cancel()

        activeRunToken &+= 1
        let myToken = activeRunToken
        activeRunTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.runForUser(
                    task: task,
                    teamSize: teamSize,
                    placeholderMessageID: placeholderMessageID,
                    conversationID: conversationID
                )
                completion(result.merged, false)
            } catch {
                completion("Fast Mode failed: \(error.localizedDescription)", true)
            }
            // Compare-and-swap: only nil out if we're still the active task.
            // A back-to-back launch may have replaced us; don't clobber the
            // newer task's handle.
            if self.activeRunToken == myToken {
                self.activeRunTask = nil
            }
        }
    }

    /// Hide a finished agent row from the inline progress display. The
    /// underlying record stays so the workspace panel can still show the
    /// full team history. The X button on each row calls this.
    func dismissAgentFromInline(_ agentID: UUID) {
        guard var run = activeRun else { return }
        guard let idx = run.agents.firstIndex(where: { $0.id == agentID }) else { return }
        // Only allow dismissal of terminal states — pending/working rows
        // can't be hidden mid-flight.
        let status = run.agents[idx].status
        guard status == .completed || status == .failed else { return }
        run.agents[idx].dismissedFromInline = true
        activeRun = run
    }

    /// Discard the active-run state entirely. Called by the chat UI after
    /// the user confirms a finished run is no longer interesting (e.g.
    /// clicking the X on the run header). No-op when idle.
    func clearActiveRun() {
        activeRun = nil
    }

    // MARK: - Roster Build (deterministic — no LLM decomposition)

    /// Build the subtask list for this Fast Mode run from `defaultRoster`.
    ///
    /// Each subagent referenced by id in `defaultRoster` becomes one
    /// `FastModeSubtask`. Unknown ids (e.g. roster typo, or a placeholder
    /// for a not-yet-built subagent) are skipped with a log warning rather
    /// than aborting the run — this is what lets new agents be "left as
    /// space" in the roster without taking the whole feature down.
    ///
    /// The prompt for each agent embeds the matching subagent's full system
    /// prompt via `SubagentInvocationBuilder.wrap`, so the Coder really
    /// behaves like the Coder (etc.) — not a generic "agent N of M" role.
    /// A small coordination footer is appended so each agent knows it is
    /// running as part of a Fast Mode team and where the shared scratchpad
    /// lives.
    ///
    /// - Parameters:
    ///   - task: The user's verbatim task description.
    ///   - cap: Upper bound on roster size — currently the team-size setting
    ///     in `BiscuitsSettings`. Caps the roster from the front so the
    ///     primary agent (Coder by default) is always present when cap >= 1.
    private func buildRosterSubtasks(_ task: String, cap: Int) -> [FastModeSubtask] {
        let limit = max(1, min(cap, Self.maxTeamSize))
        let resolvedIDs = Self.defaultRoster.prefix(limit)

        var subtasks: [FastModeSubtask] = []
        for (index, id) in resolvedIDs.enumerated() {
            guard let subagent = SubagentRegistry.find(id) else {
                BiscuitsLog.assistant.warning("FastMode roster: unknown subagent id '\(id)' — skipping. Add it to SubagentRegistry.all or remove from FastModeRunner.defaultRoster.")
                continue
            }
            let prompt = buildAgentPrompt(
                subagent: subagent,
                task: task,
                agentIndex: index,
                totalAgents: resolvedIDs.count
            )
            subtasks.append(
                FastModeSubtask(
                    index: index,
                    role: subagent.name,
                    prompt: prompt,
                    toolAllowlist: nil
                )
            )
        }
        return subtasks
    }

    /// Build the full body sent to one sub-agent. Layered as:
    ///   1. The subagent's canonical system prompt (Coder / Bug Hunter / …),
    ///      wrapped via `SubagentInvocationBuilder.wrap` so the no-memory
    ///      rider is included.
    ///   2. A short Fast Mode team coordination footer naming the scratchpad
    ///      path and the agent's slot.
    private func buildAgentPrompt(
        subagent: Subagent,
        task: String,
        agentIndex: Int,
        totalAgents: Int
    ) -> String {
        let wrapped = SubagentInvocationBuilder.wrap(subagent: subagent, task: task)
        let coordinationFooter = """

        --- FAST MODE TEAM ---
        You are slot \(agentIndex + 1) of \(totalAgents) in a Fast Mode run as the \(subagent.name).
        A shared scratchpad lives at \(Self.scratchpadPath). Append your progress and key
        decisions so the other slot(s) can coordinate; do NOT overwrite the file.
        Format your entries as: "[\(subagent.name)] <your note>".
        Be focused — stay in your specialist lane. When done, append a one-line summary
        of what you completed.
        """
        return wrapped + coordinationFooter
    }

    // MARK: - Sub-Agent Execution

    /// Spawn all sub-agents in parallel using TaskGroup.
    ///
    /// Per-agent live state is propagated back to `activeRun.agents[idx]` via
    /// the `markAgentWorking` / `markAgentFinished` MainActor helpers so the
    /// progress view can render the in-flight transitions. Each child task
    /// hops back to the main actor at its start and end boundaries; the
    /// hot path inside the sub-agent's tool loop stays on whichever cooperative
    /// queue Swift Concurrency chose for it.
    private func runSubAgentsInParallel(
        subtasks: [FastModeSubtask],
        maxTurns: Int,
        parentToolCallID: String,
        parentConversationID: String?,
        parentMessageID: String?
    ) async -> [FastModeAgentResult] {
        var results: [FastModeAgentResult] = []

        // BUG FIX (draft audit): suppress Draft Mode / Plan Mode prompt
        // hints for the duration of the fan-out. Each parallel slot uses
        // its OWN router (no `draftCoordinator`), so leaving the static
        // hint on would tell sub-agents "Draft Mode is ON; you'll receive
        // [DRAFTED — awaiting user approval] placeholders" — but their
        // mutating tools actually fire for real. Per-slot save+restore
        // would race when concurrent slots flip the static during each
        // others' awaits; doing it once at the fan-out boundary is safe.
        // Restored in the defer so the next outer-loop iteration of the
        // parent (still mid-send) sees its original Draft Mode hint.
        let priorDraftHint = SystemPromptBuilder.draftModeHintIsEnabled
        let priorPlanHint = SystemPromptBuilder.planModeHintIsEnabled
        SystemPromptBuilder.setDraftModeHint(false)
        SystemPromptBuilder.setPlanModeHint(false)
        defer {
            SystemPromptBuilder.setDraftModeHint(priorDraftHint)
            SystemPromptBuilder.setPlanModeHint(priorPlanHint)
        }

        await withTaskGroup(of: FastModeAgentResult.self) { group in
            for subtask in subtasks {
                group.addTask { [self] in
                    // Flip the row to .working so the progress view shows the
                    // spinner. The child task is not MainActor-isolated, so
                    // hop explicitly. Capture the index at the call site so
                    // the helper doesn't have to grovel through the agents
                    // array.
                    await self.markAgentWorking(index: subtask.index)
                    let start = Date()
                    do {
                        let answer = try await self.runSingleAgent(
                            subtask: subtask,
                            maxTurns: maxTurns,
                            parentToolCallID: parentToolCallID,
                            parentConversationID: parentConversationID,
                            parentMessageID: parentMessageID
                        )
                        let duration = Date().timeIntervalSince(start)
                        await self.markAgentFinished(
                            index: subtask.index,
                            error: nil
                        )
                        return FastModeAgentResult(
                            subtask: subtask,
                            answer: answer,
                            durationSeconds: duration,
                            error: nil
                        )
                    } catch {
                        let duration = Date().timeIntervalSince(start)
                        BiscuitsLog.assistant.error("FastMode agent \(subtask.index) (\(subtask.role)) failed: \(error.localizedDescription)")
                        await self.markAgentFinished(
                            index: subtask.index,
                            error: error.localizedDescription
                        )
                        return FastModeAgentResult(
                            subtask: subtask,
                            answer: "",
                            durationSeconds: duration,
                            error: error.localizedDescription
                        )
                    }
                }
            }

            for await result in group {
                results.append(result)
            }
        }

        // Sort by subtask index for deterministic ordering
        return results.sorted { $0.subtask.index < $1.subtask.index }
    }

    // MARK: - Live UI Mutators (MainActor)
    //
    // These three helpers are the only mutation points for `activeRun.agents`.
    // Concentrating them here keeps the per-row update logic in one place and
    // means the child Tasks in `runSubAgentsInParallel` don't have to know
    // about the activeRun index lookup.

    private func markAgentWorking(index: Int) {
        guard var run = activeRun else { return }
        guard let i = run.agents.firstIndex(where: { $0.index == index }) else { return }
        run.agents[i].status = .working
        run.agents[i].startedAt = Date()
        activeRun = run
    }

    private func markAgentFinished(index: Int, error: String?) {
        guard var run = activeRun else { return }
        guard let i = run.agents.firstIndex(where: { $0.index == index }) else { return }
        run.agents[i].status = error == nil ? .completed : .failed
        run.agents[i].completedAt = Date()
        run.agents[i].errorMessage = error
        activeRun = run
    }

    /// Append a tool-call name to a per-agent record. Capped at
    /// `FastModeAgentState.maxToolCallsPerAgent` so the diff disclosure
    /// stays bounded. Called from the event-store subscription.
    private func appendToolCall(slotID: String, toolName: String) {
        // slotID format produced by `runSingleAgent`: "fast_<index>"
        guard slotID.hasPrefix("fast_"),
              let index = Int(slotID.dropFirst("fast_".count)) else { return }
        guard var run = activeRun else { return }
        guard let i = run.agents.firstIndex(where: { $0.index == index }) else { return }
        if run.agents[i].toolCalls.count < FastModeAgentState.maxToolCallsPerAgent {
            run.agents[i].toolCalls.append(toolName)
            activeRun = run
        }
        // Past the cap we silently drop entries; the view renders a
        // "Truncated — N more not shown" suffix when the list is at the cap.
    }

    /// Append a skill name to a per-agent record. Pruned to the same cap as
    /// `toolCalls` so the disclosure stays bounded. Currently best-effort:
    /// the metadata key isn't yet emitted by `AssistantService`, so the list
    /// stays empty until the SLL coordinator threads through skill IDs at
    /// turn boundary.
    private func appendSkillUsed(slotID: String, skillName: String) {
        guard slotID.hasPrefix("fast_"),
              let index = Int(slotID.dropFirst("fast_".count)) else { return }
        guard var run = activeRun else { return }
        guard let i = run.agents.firstIndex(where: { $0.index == index }) else { return }
        if run.agents[i].skillsUsed.count < FastModeAgentState.maxToolCallsPerAgent
            && !run.agents[i].skillsUsed.contains(skillName) {
            run.agents[i].skillsUsed.append(skillName)
            activeRun = run
        }
    }

    // MARK: - Event Subscription

    /// Subscribe to `eventStore.eventPublisher` and route per-agent tool-call
    /// events into the corresponding row. The subscription is filtered down
    /// to events with `metadata["slotID"]` matching the "fast_<index>"
    /// pattern, so other agent loops on the same event store never bleed
    /// into Fast Mode's progress view.
    private func startEventSubscriptionForActiveRun() {
        guard let store = eventStore else { return }
        eventSubscription = store.eventPublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] event in
                guard let self else { return }
                // Only tool-call events carry slot tags we care about.
                guard event.type == .toolCall,
                      let toolName = event.toolName,
                      let metaJSON = event.metadata,
                      let data = metaJSON.data(using: .utf8),
                      let dict = try? JSONDecoder().decode([String: String].self, from: data),
                      let slot = dict["slotID"],
                      slot.hasPrefix("fast_") else { return }
                self.appendToolCall(slotID: slot, toolName: toolName)
                // Skill names ride in metadata when set by upstream layers.
                // Keys are best-effort — drop quietly when absent.
                if let skill = dict["skillUsed"], !skill.isEmpty {
                    self.appendSkillUsed(slotID: slot, skillName: skill)
                }
            }
    }

    private func stopEventSubscription() {
        eventSubscription?.cancel()
        eventSubscription = nil
    }

    /// Run a single sub-agent for one subtask. Uses the same infrastructure as
    /// SubAgentRunner but with a write-capable allowlist.
    private func runSingleAgent(
        subtask: FastModeSubtask,
        maxTurns: Int,
        parentToolCallID: String,
        parentConversationID: String?,
        parentMessageID: String?
    ) async throws -> String {
        // ── Resolve allowlist ────────────────────────────────────────────
        let parentToolNames = Set(parentRouter.allToolNames())
        let resolved: Set<String>
        if let requested = subtask.toolAllowlist, !requested.isEmpty {
            let valid = Set(requested).intersection(parentToolNames)
            resolved = valid.isEmpty
                ? Self.defaultWriteAllowlist.intersection(parentToolNames)
                : valid
        } else {
            resolved = Self.defaultWriteAllowlist.intersection(parentToolNames)
        }

        // ── Build the restricted sub-router ──────────────────────────────
        let subRouter = AssistantToolRouter(settingsStore: settingsStore)
        subRouter.permissionMatrix = permissionMatrix
        let provider = SubAgentToolProvider(parent: parentRouter, allowlist: resolved)
        subRouter.register(provider)

        // ── Build fresh, isolated AssistantService ───────────────────────
        let svc = AssistantService(
            settingsStore: settingsStore,
            toolRouter: subRouter,
            session: session,
            oauthManager: oauthManager
        )
        svc.apiGateway = apiGateway
        svc.eventStore = eventStore
        svc.costGovernor = costGovernor

        // Sub-agent gets half the parent's token budget
        let subBudget = TaskTokenBudget()
        for (complexity, limit) in TaskTokenBudget.defaultTaskLimits {
            subBudget.taskLimits[complexity] = limit > 0 ? max(1, limit / 2) : 0
        }
        svc.taskTokenBudget = subBudget
        svc.eventTag = AgentEventTag(
            parentToolCallID: parentToolCallID,
            parentConversationID: parentConversationID,
            parentMessageID: parentMessageID,
            slotID: "fast_\(subtask.index)",
            slotLabel: subtask.role
        )
        svc.maxLoopsPerSend = max(1, min(maxTurns, Self.maxTurnsPerAgent))
        svc.forceComplexClassification = true
        svc.maxTokensPerConversation = Self.perAgentTokenCap

        // ── Run the sub-agent ────────────────────────────────────────────
        // BUG FIX (sub-agent privilege escalation): the prompt is built by
        // the runner from the user's task description + the subagent system
        // prompt — both already authored before this fan-out. Defaulting
        // `provenance` to `.userChat` would let a Fast Mode dispatch whose
        // ORIGIN was a tool-driven turn reach `credentials_*` tools. Inherit
        // the parent router's provenance so the credentials gate applies to
        // every slot. If the parent IS user-chat-driven we still demote to
        // `.toolResult` here because the prompt body is now passing through
        // an LLM-shaped composition (the Coder/Bug Hunter system prompt),
        // not direct user text.
        var localConversation = Conversation(messages: [])
        let inheritedProvenance: InputProvenance = parentRouter.currentTurnProvenance.canAuthorizeCredentialsAccess
            ? .toolResult
            : parentRouter.currentTurnProvenance
        // NOTE (draft audit): Draft Mode / Plan Mode hint suppression is
        // applied at the FAN-OUT level in `executeFastMode(...)` — see the
        // save+restore there. Doing it per-slot would race when parallel
        // slots write the same static between each others' awaits.
        do {
            try await svc.send(
                userText: subtask.prompt,
                conversation: &localConversation,
                provenance: inheritedProvenance
            )
        } catch {
            throw FastModeError.decompositionFailed("Sub-agent \(subtask.role) failed: \(error.localizedDescription)")
        }

        // Extract the final assistant text
        let answer = localConversation.messages
            .reversed()
            .first(where: { $0.role == .assistant && !$0.text.trimmedBiscuitsValue.isEmpty })?
            .text
            ?? "(Agent \(subtask.role) produced no text reply)"
        return answer
    }

    // MARK: - Scratchpad Management

    /// Initialize the shared scratchpad file in the VM.
    private func initializeScratchpad(task: String, subtasks: [FastModeSubtask]) async {
        guard let bridge = linuxBridge else { return }

        let header = """
        # Fast Mode Scratchpad
        ## Task: \(task.prefix(200))
        ## Team: \(subtasks.map(\.role).joined(separator: ", "))
        ## Started: \(ISO8601DateFormatter().string(from: Date()))
        ---

        """
        _ = await bridge.exec("mkdir -p /root/.fast_mode", timeout: 5)
        // Use a per-invocation random terminator so a header whose content
        // happens to contain a line matching the literal `BISCUITS_EOF`
        // doesn't prematurely terminate the heredoc and spill subsequent
        // lines into the shell. Defense-in-depth only — the VM is the
        // security boundary. (Fix for L2.)
        let terminator = "BISCUITS_EOF_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        _ = await bridge.exec(
            "cat > '\(Self.scratchpadPath)' << '\(terminator)'\n\(header)\n\(terminator)",
            timeout: 5
        )
    }

    /// Read the current scratchpad contents.
    private func readScratchpad() async -> [String] {
        guard let bridge = linuxBridge else { return [] }
        let result = await bridge.exec("cat '\(Self.scratchpadPath)' 2>/dev/null || echo ''", timeout: 5)
        let output = result.stdout
        guard !output.isEmpty else { return [] }
        return output.components(separatedBy: "\n").filter { !$0.isEmpty }
    }

    /// Clean up the scratchpad directory after the run.
    private func cleanupScratchpad() async {
        guard let bridge = linuxBridge else { return }
        _ = await bridge.exec("rm -rf /root/.fast_mode", timeout: 5)
    }

    // MARK: - Merge Step

    /// Synthesize all sub-agent outputs into a single coherent response.
    private func mergeResults(
        task: String,
        results: [FastModeAgentResult],
        scratchpadLines: [String]
    ) async -> String {
        let settings = settingsStore.settings
        guard settings.isModelConfigured else {
            return buildFallbackMerge(results: results)
        }

        // Resolve the auth credential using the same fallback chain as
        // AssistantService: OAuth → in-memory key → Keychain → local-no-key.
        let credential: String
        if settings.usesOAuth, let oauth = oauthManager, let provider = settings.modelProvider.oauthProvider {
            if let token = try? await oauth.validToken(for: provider, googleClientID: settings.googleClientID) {
                credential = token.accessToken
            } else {
                return buildFallbackMerge(results: results)
            }
        } else {
            let key = settings.apiKey.trimmedBiscuitsValue
            if !key.isEmpty {
                credential = key
            } else if let keychainKey = CredentialStore.shared.loadAPIKey(for: settings.modelProvider.rawValue),
                      !keychainKey.trimmedBiscuitsValue.isEmpty {
                credential = keychainKey
            } else if settings.modelProvider.isLocal {
                credential = ""
            } else {
                return buildFallbackMerge(results: results)
            }
        }

        // Build merge prompt with all agent outputs
        var agentOutputs = ""
        for result in results {
            let status = result.didSucceed ? "COMPLETED" : "FAILED"
            agentOutputs += """

            ### Agent \(result.subtask.index + 1) — \(result.subtask.role) [\(status)]
            \(result.didSucceed ? result.answer : "Error: \(result.error ?? "unknown")")

            """
        }

        let scratchpadSection = scratchpadLines.isEmpty
            ? "(empty)"
            : scratchpadLines.joined(separator: "\n")

        let systemPrompt = """
        You are synthesizing the outputs of a parallel agent team. Each agent worked on \
        a different aspect of the same task simultaneously.

        Your job:
        1. Combine their outputs into ONE coherent, well-structured response.
        2. Resolve any conflicts or overlaps between agents.
        3. Present the merged result as if a single expert completed the entire task.
        4. Note any parts that failed or were incomplete.
        5. Do NOT repeat yourself — deduplicate information from different agents.
        """

        let userPrompt = """
        ## Original Task
        \(task)

        ## Agent Outputs
        \(agentOutputs)

        ## Team Scratchpad
        \(scratchpadSection)

        Synthesize all of the above into a single coherent response.
        """

        let messages: [[String: Any]] = [
            ["role": "user", "content": userPrompt]
        ]

        do {
            var request: URLRequest
            let body: [String: Any]

            if settings.modelProvider.usesAnthropicAPI {
                let base = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                guard !base.isEmpty, let url = URL(string: "\(base)/v1/messages") else {
                    return buildFallbackMerge(results: results)
                }
                request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue(credential, forHTTPHeaderField: "x-api-key")
                request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
                body = [
                    "model": settings.resolvedModelName,
                    "max_tokens": 4096,
                    "system": systemPrompt,
                    "messages": messages
                ]
            } else {
                let base = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                guard !base.isEmpty, let url = URL(string: "\(base)/v1/chat/completions") else {
                    return buildFallbackMerge(results: results)
                }
                request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
                body = [
                    "model": settings.resolvedModelName,
                    settings.openAIChatTokenParameterName: 4096,
                    "messages": [["role": "system", "content": systemPrompt]] + messages
                ]
            }
            request.httpBody = try JSONSerialization.data(withJSONObject: body)

            // SSRF: settings-derived host (LLM provider URL). See audit table
            // in SSRFGuardedFetcher.swift.
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return buildFallbackMerge(results: results)
            }

            return try extractLLMText(data, settings: settings)
        } catch {
            BiscuitsLog.assistant.error("FastMode merge LLM call failed: \(error.localizedDescription)")
            return buildFallbackMerge(results: results)
        }
    }

    /// Fallback merge when the LLM merge call fails: concatenate agent outputs.
    private func buildFallbackMerge(results: [FastModeAgentResult]) -> String {
        var output = "## Fast Mode Results\n\n"
        for result in results {
            let status = result.didSucceed ? "Done" : "Failed"
            output += "### \(result.subtask.role) [\(status)]\n"
            if result.didSucceed {
                output += result.answer + "\n\n"
            } else {
                output += "Error: \(result.error ?? "unknown")\n\n"
            }
        }
        return output
    }

    // MARK: - LLM Text Extraction

    private func extractLLMText(_ data: Data, settings: BiscuitsSettings) throws -> String {
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        if settings.modelProvider.usesAnthropicAPI {
            if let content = json?["content"] as? [[String: Any]],
               let text = content.first?["text"] as? String { return text }
        } else {
            if let choices = json?["choices"] as? [[String: Any]],
               let message = choices.first?["message"] as? [String: Any],
               let text = message["content"] as? String { return text }
        }
        return ""
    }
}
