import Foundation

/// Lifecycle of a single drafted plan. A `DraftRun` is born `.drafting` while
/// the agent is still emitting queued tool calls into it, flips to
/// `.awaitingReview` when the agent's turn ends, transitions through
/// `.executing` while the user-approved phases play back via the router, and
/// settles in `.completed` / `.failed` / `.discarded`.
enum DraftRunStatus: String, Codable, Equatable {
    case drafting
    case awaitingReview
    case executing
    case completed
    case failed
    case discarded
}

/// Per-phase status. A phase starts `.pending`, the user may flip it to
/// `.approved` or `.rejected` (with feedback) from the review card. During
/// playback the executor cycles it `.executing` -> `.completed` / `.failed`.
/// `.skipped` covers the case where a prior phase failed and the user chose
/// not to run dependents.
enum DraftPhaseStatus: String, Codable, Equatable {
    case pending
    case approved
    case rejected
    case executing
    case completed
    case failed
    case skipped
}

/// A single queued tool call inside a phase. `id` matches the LLM's
/// `ToolCall.id` so the executor can correlate the playback result back to
/// the original draft entry without a separate lookup table.
struct DraftToolCall: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let arguments: [String: ToolValue]
    var result: ToolResultPayload?
    var executedAt: Date?

    init(
        id: String,
        name: String,
        arguments: [String: ToolValue],
        result: ToolResultPayload? = nil,
        executedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.arguments = arguments
        self.result = result
        self.executedAt = executedAt
    }
}

/// An LLM-named bucket of tool calls. The agent emits a `draft_phase_marker`
/// before the first tool call in a new phase; everything queued after that
/// marker (until the next marker or the end of the turn) lands here.
struct DraftPhase: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    var summary: String
    var toolCalls: [DraftToolCall]
    var status: DraftPhaseStatus
    var userFeedback: String?
    var errorMessage: String?

    init(
        id: UUID = UUID(),
        name: String,
        summary: String,
        toolCalls: [DraftToolCall] = [],
        status: DraftPhaseStatus = .pending,
        userFeedback: String? = nil,
        errorMessage: String? = nil
    ) {
        self.id = id
        self.name = name
        self.summary = summary
        self.toolCalls = toolCalls
        self.status = status
        self.userFeedback = userFeedback
        self.errorMessage = errorMessage
    }
}

/// One drafted plan. The conversation owns at most one in-flight draft at a
/// time; the file at `<workspace>/.biscuits/drafts/<conversationID>.json` is
/// the durable mirror. `userGoal` preserves the original ask so a redraft
/// turn can re-orient the agent without scrolling back through the
/// conversation, and `messageID` lets the chat view place the review card
/// against the correct assistant message after a relaunch.
struct DraftRun: Codable, Identifiable, Equatable {
    let id: UUID
    let conversationID: UUID
    let createdAt: Date
    var updatedAt: Date
    var status: DraftRunStatus
    var phases: [DraftPhase]
    var userGoal: String
    var messageID: UUID?

    init(
        id: UUID = UUID(),
        conversationID: UUID,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        status: DraftRunStatus = .drafting,
        phases: [DraftPhase] = [],
        userGoal: String,
        messageID: UUID? = nil
    ) {
        self.id = id
        self.conversationID = conversationID
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.status = status
        self.phases = phases
        self.userGoal = userGoal
        self.messageID = messageID
    }
}
