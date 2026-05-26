import Foundation

// MARK: - Multi-Session Mode (Phase A)
//
// Multi-Session Mode lets the user run several agent "sessions" in parallel,
// each with its own `Conversation`, `AssistantService`, and `AssistantToolRouter`.
// The grid UI (Phase B) renders one card per session; the per-session card
// surfaces a title, current task line, progress bar, and recent-output snippet.
//
// Phase A introduces only the data model + manager scaffolding — no UI is
// rendered, no toggle is exposed, and `ChatViewModel.send` is NOT yet routed
// through `MultiSessionManager`. That all comes in Phase B.
//
// All types in this file are pure Swift values; the live, observable owner is
// `MultiSessionManager` (see `MultiSessionManager.swift`).

/// One parallel agent session. Owns its own `Conversation` (the underlying
/// message history) plus a per-session `AssistantService` + `AssistantToolRouter`
/// that the manager dispatches to. Tool *providers* are shared singletons —
/// each per-session router registers the same providers; only the router's
/// per-turn caches and turn-scoped state are isolated. This is what lets two
/// sessions stream concurrently without aliasing each other's results.
struct MultiSession: Identifiable {
    let id: UUID
    /// Underlying conversation — owns the message history that the per-session
    /// `AssistantService` reads and writes. Same struct the chat view-model
    /// uses for any other conversation, so `ChatHistory/`, FTS, replay, and
    /// memory pipelines all see the conversation as normal.
    var conversation: Conversation
    /// Editable card title. Defaults to the first user message's leading
    /// slice; the user can rename inline from the expanded card view (Phase C).
    var title: String
    /// Lifecycle state of the session, drives the status pill on the card.
    /// `.idle` immediately after creation, `.running` while a turn is in
    /// flight, `.completed`/`.failed` for terminal states, `.awaitingInput`
    /// reserved for the clarifying-question flow.
    var status: MultiSessionStatus
    /// One-line "what the agent is doing right now" string, displayed under
    /// the title. Sourced from the most recent `AssistantService.currentActivity`
    /// for this session. Nil = no live activity.
    var currentTaskLine: String?
    /// Bound to the card's progress bar. See `MultiSessionProgress`.
    var progress: MultiSessionProgress
    /// Accumulated `files_*` mutations performed by this session. The card's
    /// "Files edited" button opens a sheet listing these entries (Phase C).
    var filesEdited: [MultiSessionFileEdit]
    /// Wall-clock creation timestamp — used to order the grid (newest first).
    let createdAt: Date
    /// Updated on every state mutation so the grid can sort by recency.
    var lastActivityAt: Date
    /// Draft text for the per-session mini composer. Stored on the session
    /// so message-level "Edit prompt" can load text into the correct worker
    /// composer without touching the main chat view-model.
    var composerDraft: String

    /// Usage/cost aggregate derived from this worker's own conversation
    /// timeline. This is intentionally computed, not stored, so the headers
    /// don't maintain a second usage ledger or poll the event database.
    var usageSummary: MultiSessionUsageSummary {
        MultiSessionUsageSummary(messages: conversation.messages)
    }

    init(
        id: UUID = UUID(),
        conversation: Conversation,
        title: String,
        status: MultiSessionStatus = .idle,
        currentTaskLine: String? = nil,
        progress: MultiSessionProgress = .empty,
        filesEdited: [MultiSessionFileEdit] = [],
        createdAt: Date = Date(),
        lastActivityAt: Date = Date(),
        composerDraft: String = ""
    ) {
        self.id = id
        self.conversation = conversation
        self.title = title
        self.status = status
        self.currentTaskLine = currentTaskLine
        self.progress = progress
        self.filesEdited = filesEdited
        self.createdAt = createdAt
        self.lastActivityAt = lastActivityAt
        self.composerDraft = composerDraft
    }
}

/// Lightweight per-worker usage aggregate for multi-session headers. It reads
/// the same `MessageMetadata` that message bubbles already render, keeping the
/// numbers scoped to the worker conversation that produced them.
struct MultiSessionUsageSummary: Equatable {
    let tokensUsed: Int
    let costUSD: Double

    init(tokensUsed: Int = 0, costUSD: Double = 0) {
        self.tokensUsed = max(0, tokensUsed)
        self.costUSD = max(0, costUSD)
    }

    init(messages: [AssistantMessage]) {
        var tokens = 0
        var cost = 0.0
        for message in messages where message.role == .assistant {
            guard let metadata = message.metadata else { continue }
            tokens += metadata.multiSessionUsageTokens
            cost += metadata.costUSD ?? 0
        }
        self.init(tokensUsed: tokens, costUSD: cost)
    }

    var hasUsage: Bool {
        tokensUsed > 0 || costUSD > 0
    }

    var headerLabel: String {
        if costUSD > 0, tokensUsed > 0 {
            return "\(costUSD.biscuitsCostString) / \(Self.formatTokens(tokensUsed))"
        }
        if costUSD > 0 {
            return costUSD.biscuitsCostString
        }
        return Self.formatTokens(tokensUsed)
    }

    var accessibilityLabel: String {
        if costUSD > 0, tokensUsed > 0 {
            return "Session usage \(costUSD.biscuitsCostString), \(tokensUsed) tokens"
        }
        if costUSD > 0 {
            return "Session cost \(costUSD.biscuitsCostString)"
        }
        return "Session usage \(tokensUsed) tokens"
    }

    private static func formatTokens(_ value: Int) -> String {
        if value >= 1_000_000 {
            return String(format: "%.1fM tok", Double(value) / 1_000_000)
        }
        if value >= 1_000 {
            return String(format: "%.1fk tok", Double(value) / 1_000)
        }
        return "\(value) tok"
    }
}

private extension MessageMetadata {
    var multiSessionUsageTokens: Int {
        if let tokensUsed, tokensUsed > 0 {
            return tokensUsed
        }
        return (inputTokens ?? 0)
            + (outputTokens ?? 0)
            + (cacheCreationInputTokens ?? 0)
            + (cacheReadInputTokens ?? 0)
    }
}

/// Lifecycle state for a `MultiSession`. Codable because the manager may
/// persist a snapshot of in-flight sessions in a future iteration; not used
/// for cross-launch persistence in Phase A.
enum MultiSessionStatus: String, Codable {
    /// No turn has been dispatched yet, or the previous turn finished and
    /// the session is waiting for the next user message.
    case idle
    /// A turn is currently in flight on the session's `AssistantService`.
    case running
    /// The agent emitted a clarifying question; the user has not yet
    /// responded. Reserved — Phase A does not flip into this state.
    case awaitingInput
    /// The most recent turn completed successfully. The card stays in the
    /// grid until the user dismisses it.
    case completed
    /// The most recent turn errored out or was cancelled. The card stays in
    /// the grid until the user dismisses it.
    case failed
}

/// Progress bar binding for a `MultiSession`. The card renders `fraction`
/// (clamped 0...1) as the bar and `label` underneath. `source` records where
/// the fraction came from so the UI can switch between plan-phase counting,
/// tool-count progression, and self-estimation (Phase D wires the actual
/// sources; Phase A just defines the shape).
struct MultiSessionProgress: Equatable {
    var fraction: Double
    var source: ProgressSource
    var label: String

    /// Convenience zero-state used by `MultiSession`'s default constructor.
    /// `selfEstimate(0)` is the most neutral source — it doesn't claim a
    /// plan phase or tool cap.
    static let empty = MultiSessionProgress(
        fraction: 0,
        source: .selfEstimate(value: 0),
        label: ""
    )
}

/// Where the progress fraction came from. Each source carries its own
/// authoritative numbers so the card can render the underlying counters
/// (e.g. "Phase 2 of 5", "12 / 30 tool calls") alongside the bar without
/// the manager having to track a separate set of numbers per session.
///
/// Phase A only defines the cases. The actual binding into a running session's
/// progress is Phase D — `MultiSessionManager.updateProgress(_:_:)` is the
/// single mutation point.
enum ProgressSource: Equatable {
    /// Driven by `vmState.shadowPlan` / `TaskPlanner` phase progression.
    /// `current` is 1-indexed (the *active* phase, not the count of finished
    /// phases). `total` is the total number of planned phases. The card
    /// renders `current / total` as the fraction.
    case planPhases(current: Int, total: Int)
    /// Fallback when no plan exists. `used` is the count of tool calls
    /// dispatched so far this turn; `cap` is `AssistantService.maxLoopsPerSend`
    /// at the time the turn started.
    case toolCount(used: Int, cap: Int)
    /// Agent-supplied self-estimate (0...1). Used when neither a plan nor a
    /// tool count is meaningful — e.g. a single-call info lookup that the
    /// model decides is "about half done".
    case selfEstimate(value: Double)
}

/// One mutation that a `MultiSession` made to the workspace filesystem.
/// Accumulated into `MultiSession.filesEdited` so the card's "Files edited"
/// button can list everything the session touched without the UI having to
/// re-walk the conversation history.
///
/// Phase A only defines the shape. The capture point (a hook on
/// `VMFilesApp`'s write tools) is wired in Phase C.
struct MultiSessionFileEdit: Identifiable, Equatable {
    let id: UUID
    /// Workspace-relative path of the edited file (e.g. `Documents/foo.md`).
    /// Never absolute — the workspace root is implicit.
    let path: String
    /// One of "create", "edit", "delete" — kept loose (String) rather than
    /// a closed enum so future tool kinds (move, rename) don't require a
    /// model migration.
    let intent: String
    /// One-line description of the change ("added multitask menu item",
    /// "fixed off-by-one in pagination"). Sourced from the agent's tool-call
    /// description string — kept short by capping at 240 chars upstream.
    let summary: String
    /// Wall-clock timestamp when the mutation landed.
    let timestamp: Date

    init(
        id: UUID = UUID(),
        path: String,
        intent: String,
        summary: String,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.path = path
        self.intent = intent
        self.summary = summary
        self.timestamp = timestamp
    }
}
