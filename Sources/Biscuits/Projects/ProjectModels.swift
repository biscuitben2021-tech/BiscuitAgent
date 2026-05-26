// ProjectModels.swift — Value-type models for the Projects + Routines +
// Schedules system (see the project guardrails "MVP build order").
// Location: Sources/Biscuits/Projects/
//
// Three nouns, each one container of the next:
//   Project   -> a folder of related work + saved routines + schedules + audit
//   Routine   -> a saved repeatable agent prompt scoped to one project
//   Schedule  -> a recurring trigger that fires a routine and produces a Run
//   Run       -> one execution attempt of a routine; status + result + audit
//
// Persistence:
//   <workspace>/.biscuits/projects/<projectID>/project.json
//   <workspace>/.biscuits/projects/<projectID>/routines/<routineID>.json
//   <workspace>/.biscuits/projects/<projectID>/schedules/<scheduleID>.json
//   <workspace>/.biscuits/projects/<projectID>/runs/<runID>.json
//
// Each project owns its own subtree so a project can be deleted by removing
// one folder, and a project's data never leaks across the project boundary
// (the legacy `.biscuits/schedules/` and `.biscuits/routines/` reservations
// in WorkspaceHandle remain unused — left in place for forward-compat but
// the projects feature uses per-project subfolders instead, which is what
// the MVP brief asks for).

import Foundation

// MARK: - Project

/// A project is the user's primary unit of "this is what I'm working on."
/// Conversations, routines, schedules, and audit history are scoped to one
/// project at a time. `folderPath` is workspace-relative — the agent's
/// workspace folder is the root, and `folderPath` lives somewhere inside it.
/// An empty `folderPath` means "no specific subfolder" (project covers the
/// whole workspace), which is the default for the seeded "Default" project.
struct Project: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String
    /// Subfolder inside the workspace that this project considers "its files".
    /// Empty string = whole workspace. Stored as a workspace-relative path
    /// (e.g. `"Documents/Side Projects/website"`). Resolved through
    /// `WorkspaceHandle.resolveSubpath` whenever the agent needs the URL.
    var folderPath: String
    /// One-line description shown in the project picker.
    var summary: String
    /// Per-project approval profile. Overrides global `PermissionMatrix`
    /// defaults for routine runs scoped to this project. Conservative by
    /// default — every project starts with the safest profile and the user
    /// can loosen specific tiers.
    var approvalProfile: ProjectApprovalProfile
    /// Per-project override of the global autonomy level. Nil = inherit
    /// `BiscuitsSettings.autonomyLevel`. Resolved by `AutonomyResolver` when
    /// a conversation does not yet have a recorded snapshot.
    var autonomyOverride: AutonomyLevel?
    /// Phase 2: per-project Agent Auto allowlists. Unioned with the global
    /// allowlists from `BiscuitsSettings.agentAutoAllowlists` when a Level 3
    /// task is running inside this project's scope. Defaults to empty so
    /// upgrading a project doesn't accidentally widen its trust footprint.
    var agentAutoAllowlists: AgentAutoAllowlists
    let createdAt: Date
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        folderPath: String = "",
        summary: String = "",
        approvalProfile: ProjectApprovalProfile = .standard,
        autonomyOverride: AutonomyLevel? = nil,
        agentAutoAllowlists: AgentAutoAllowlists = .empty,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.folderPath = folderPath
        self.summary = summary
        self.approvalProfile = approvalProfile
        self.autonomyOverride = autonomyOverride
        self.agentAutoAllowlists = agentAutoAllowlists
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// Backwards-compat decoder so older project.json files round-trip
    /// cleanly without the `autonomyOverride` field.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.folderPath = try c.decodeIfPresent(String.self, forKey: .folderPath) ?? ""
        self.summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        self.approvalProfile = try c.decodeIfPresent(ProjectApprovalProfile.self, forKey: .approvalProfile) ?? .standard
        self.autonomyOverride = try c.decodeIfPresent(AutonomyLevel.self, forKey: .autonomyOverride)
        self.agentAutoAllowlists = try c.decodeIfPresent(AgentAutoAllowlists.self, forKey: .agentAutoAllowlists) ?? .empty
        self.createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, folderPath, summary, approvalProfile, autonomyOverride
        case agentAutoAllowlists
        case createdAt, updatedAt
    }
}

// MARK: - Project Approval Profile

/// Per-project policy for risky scheduled actions. Lives next to
/// `PermissionMatrix` semantically — the matrix gives a per-tool default,
/// this gives a per-project override that the routine runner consults
/// before invoking a tool. When `requireApprovalForFileEdits` is true, even
/// `*_write` / `*_edit` tools that the matrix already gates with `.confirm`
/// remain gated; when false, the routine runner still respects the matrix
/// (this profile NEVER loosens system-default rules — only tightens them).
struct ProjectApprovalProfile: Codable, Equatable {
    /// File mutations require approval inside scheduled / routine runs.
    /// Default true. Set false on a project where the user has decided the
    /// agent is trusted to edit files autonomously.
    var requireApprovalForFileEdits: Bool
    /// Terminal commands require approval inside scheduled / routine runs.
    /// Default true. Set false only when the user has explicitly trusted
    /// the agent to run shell commands without confirmation in this project.
    var requireApprovalForTerminal: Bool
    /// Sending mail / messages / external comms always requires approval.
    /// This is a constant — there is no "trust auto-send" toggle. The struct
    /// holds the field so future code that reads the profile sees the value
    /// explicitly rather than assuming a default.
    let alwaysRequireApprovalForExternalSend: Bool
    /// Read-only routines auto-run (default behaviour) without surfacing an
    /// approval prompt. When false, even read-only scheduled runs sit in
    /// the approval inbox until the user clears them — a paranoid setting.
    var allowAutoRunReadOnly: Bool

    /// The standard profile — what new projects start with. Conservative:
    /// edits and terminal commands always require approval, sends always
    /// require approval, read-only is auto.
    static let standard = ProjectApprovalProfile(
        requireApprovalForFileEdits: true,
        requireApprovalForTerminal: true,
        alwaysRequireApprovalForExternalSend: true,
        allowAutoRunReadOnly: true
    )

    init(
        requireApprovalForFileEdits: Bool,
        requireApprovalForTerminal: Bool,
        alwaysRequireApprovalForExternalSend: Bool,
        allowAutoRunReadOnly: Bool
    ) {
        self.requireApprovalForFileEdits = requireApprovalForFileEdits
        self.requireApprovalForTerminal = requireApprovalForTerminal
        self.alwaysRequireApprovalForExternalSend = alwaysRequireApprovalForExternalSend
        self.allowAutoRunReadOnly = allowAutoRunReadOnly
    }

    /// Decoder with backwards-compat defaults so older project.json files
    /// round-trip cleanly even after we add a field.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.requireApprovalForFileEdits = try c.decodeIfPresent(Bool.self, forKey: .requireApprovalForFileEdits) ?? true
        self.requireApprovalForTerminal = try c.decodeIfPresent(Bool.self, forKey: .requireApprovalForTerminal) ?? true
        self.alwaysRequireApprovalForExternalSend = try c.decodeIfPresent(Bool.self, forKey: .alwaysRequireApprovalForExternalSend) ?? true
        self.allowAutoRunReadOnly = try c.decodeIfPresent(Bool.self, forKey: .allowAutoRunReadOnly) ?? true
    }

    private enum CodingKeys: String, CodingKey {
        case requireApprovalForFileEdits
        case requireApprovalForTerminal
        case alwaysRequireApprovalForExternalSend
        case allowAutoRunReadOnly
    }
}

// MARK: - Routine

struct RoutineWorkflowStep: Identifiable, Codable, Equatable {
    let id: UUID
    var order: Int
    var title: String
    var summary: String
    var tools: [String]
    var inputs: [String]
    var successCriteria: String
    var isOptional: Bool

    init(
        id: UUID = UUID(),
        order: Int,
        title: String,
        summary: String,
        tools: [String] = [],
        inputs: [String] = [],
        successCriteria: String = "",
        isOptional: Bool = false
    ) {
        self.id = id
        self.order = order
        self.title = title
        self.summary = summary
        self.tools = tools
        self.inputs = inputs
        self.successCriteria = successCriteria
        self.isOptional = isOptional
    }
}

enum RoutineCostTriggerAction: String, Codable, CaseIterable, Identifiable {
    case warn
    case flagRun = "flag_run"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .warn: return "Warn"
        case .flagRun: return "Flag run"
        }
    }
}

struct RoutineCostTrigger: Codable, Equatable {
    var maxUSD: Double
    var action: RoutineCostTriggerAction

    init(maxUSD: Double, action: RoutineCostTriggerAction = .warn) {
        self.maxUSD = max(0, maxUSD)
        self.action = action
    }
}

/// A saved, repeatable agent task. The user authors the prompt once, then
/// runs it manually or schedules it to fire automatically. The routine
/// belongs to exactly one project.
///
/// Runs are NOT stored on the routine itself — they live in `RoutineRun`
/// records (one per execution attempt) so the history can grow without
/// bloating the routine definition file. `lastRunAt` / `lastRunStatus` are
/// denormalized cache fields that the runner updates after each execution
/// for cheap UI display; the canonical truth is the most recent
/// `RoutineRun` keyed by `routineID`.
struct Routine: Identifiable, Codable, Equatable {
    let id: UUID
    let projectID: UUID
    var title: String
    /// One-line description shown in routine list rows. Optional — empty
    /// when the user didn't enter one. Distinct from `prompt`: this is a
    /// human-readable label ("Review yesterday's commits") while `prompt`
    /// is the full instruction sent to the agent.
    var routineDescription: String
    /// The full prompt sent to the agent. Same shape as a normal user chat
    /// message — the agent reads it the same way it reads anything the user
    /// types into the chat box.
    var prompt: String
    /// Approval mode for this routine. Per-routine override of the project
    /// profile. `.inherit` (default) means "use the project's profile";
    /// the explicit modes let the user mark a specific routine as either
    /// fully autonomous or fully gated.
    var approvalMode: RoutineApprovalMode
    /// Where the result is saved. `.taskHistory` (default) keeps the run
    /// in the project's task history only. The `.workspaceFile` variant
    /// also writes a markdown summary to a file the user picks. The
    /// `.notification` variant adds a macOS notification on completion.
    /// These are NOT exclusive — multiple destinations can be set in one
    /// routine.
    var outputDestinations: Set<RoutineOutputDestination>
    /// Strict workflow the agent should follow for this routine. The prompt
    /// remains the user's intent; these steps are the repeatable execution
    /// rails shown in the UI and injected into the routine run prompt.
    var workflowSteps: [RoutineWorkflowStep]
    /// Optional per-run cost trigger. The runner records actual spend after
    /// each run and appends an audit event if the trigger is crossed.
    var workflowCostTrigger: RoutineCostTrigger?
    /// Successful completed runs. At three completions the routine is marked
    /// as a learned workflow, matching the self-learning threshold elsewhere
    /// in the agent stack.
    var completedRunCount: Int
    var learnedWorkflowAt: Date?
    /// Optional path the routine should append a result summary to,
    /// workspace-relative. Used when `outputDestinations` includes
    /// `.workspaceFile`. Empty string when not configured — the runner
    /// falls back to writing inside the project folder.
    var outputFilePath: String
    /// Cached fields for cheap list rendering. Updated by the runner
    /// after each run. Not the source of truth — `RoutineRun` records are.
    var lastRunAt: Date?
    var lastRunStatus: RoutineRunStatus?
    let createdAt: Date
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        projectID: UUID,
        title: String,
        routineDescription: String = "",
        prompt: String = "",
        approvalMode: RoutineApprovalMode = .inherit,
        outputDestinations: Set<RoutineOutputDestination> = [.taskHistory],
        workflowSteps: [RoutineWorkflowStep] = [],
        workflowCostTrigger: RoutineCostTrigger? = nil,
        completedRunCount: Int = 0,
        learnedWorkflowAt: Date? = nil,
        outputFilePath: String = "",
        lastRunAt: Date? = nil,
        lastRunStatus: RoutineRunStatus? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.projectID = projectID
        self.title = title
        self.routineDescription = routineDescription
        self.prompt = prompt
        self.approvalMode = approvalMode
        self.outputDestinations = outputDestinations
        self.workflowSteps = workflowSteps
        self.workflowCostTrigger = workflowCostTrigger
        self.completedRunCount = max(0, completedRunCount)
        self.learnedWorkflowAt = learnedWorkflowAt
        self.outputFilePath = outputFilePath
        self.lastRunAt = lastRunAt
        self.lastRunStatus = lastRunStatus
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// Decoder with default for `outputDestinations` so older routine files
    /// (which lacked the field) decode as `.taskHistory`.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.projectID = try c.decode(UUID.self, forKey: .projectID)
        self.title = try c.decode(String.self, forKey: .title)
        self.routineDescription = try c.decodeIfPresent(String.self, forKey: .routineDescription) ?? ""
        self.prompt = try c.decodeIfPresent(String.self, forKey: .prompt) ?? ""
        self.approvalMode = try c.decodeIfPresent(RoutineApprovalMode.self, forKey: .approvalMode) ?? .inherit
        let dest = try c.decodeIfPresent([RoutineOutputDestination].self, forKey: .outputDestinations)
            ?? [.taskHistory]
        self.outputDestinations = Set(dest)
        self.workflowSteps = try c.decodeIfPresent([RoutineWorkflowStep].self, forKey: .workflowSteps) ?? []
        self.workflowCostTrigger = try c.decodeIfPresent(RoutineCostTrigger.self, forKey: .workflowCostTrigger)
        self.completedRunCount = max(0, try c.decodeIfPresent(Int.self, forKey: .completedRunCount) ?? 0)
        self.learnedWorkflowAt = try c.decodeIfPresent(Date.self, forKey: .learnedWorkflowAt)
        self.outputFilePath = try c.decodeIfPresent(String.self, forKey: .outputFilePath) ?? ""
        self.lastRunAt = try c.decodeIfPresent(Date.self, forKey: .lastRunAt)
        self.lastRunStatus = try c.decodeIfPresent(RoutineRunStatus.self, forKey: .lastRunStatus)
        self.createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }

    /// Encoder writes `outputDestinations` as a sorted array (Set isn't
    /// directly Codable into JSON, and sorting keeps file diffs stable).
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(projectID, forKey: .projectID)
        try c.encode(title, forKey: .title)
        try c.encode(routineDescription, forKey: .routineDescription)
        try c.encode(prompt, forKey: .prompt)
        try c.encode(approvalMode, forKey: .approvalMode)
        let sortedDest = outputDestinations.sorted { $0.rawValue < $1.rawValue }
        try c.encode(sortedDest, forKey: .outputDestinations)
        try c.encode(workflowSteps.sorted { $0.order < $1.order }, forKey: .workflowSteps)
        try c.encodeIfPresent(workflowCostTrigger, forKey: .workflowCostTrigger)
        try c.encode(completedRunCount, forKey: .completedRunCount)
        try c.encodeIfPresent(learnedWorkflowAt, forKey: .learnedWorkflowAt)
        try c.encode(outputFilePath, forKey: .outputFilePath)
        try c.encodeIfPresent(lastRunAt, forKey: .lastRunAt)
        try c.encodeIfPresent(lastRunStatus, forKey: .lastRunStatus)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(updatedAt, forKey: .updatedAt)
    }

    private enum CodingKeys: String, CodingKey {
        case id, projectID, title, routineDescription, prompt, approvalMode, outputDestinations
        case workflowSteps, workflowCostTrigger, completedRunCount, learnedWorkflowAt
        case outputFilePath, lastRunAt, lastRunStatus, createdAt, updatedAt
    }

    var sortedWorkflowSteps: [RoutineWorkflowStep] {
        workflowSteps.sorted { $0.order < $1.order }
    }

    var learningProgressCount: Int {
        min(max(0, completedRunCount), 3)
    }

    var isLearnedWorkflow: Bool {
        learnedWorkflowAt != nil
    }
}

/// Per-routine approval policy. Most routines should leave this on
/// `.inherit` — the project profile is the single source of truth. The two
/// explicit overrides exist so the user can mark a single routine as
/// "totally trust me" or "always ask."
enum RoutineApprovalMode: String, Codable, CaseIterable, Identifiable {
    /// Use the project's approval profile. Default for new routines.
    case inherit
    /// Auto-run every step. The agent's internal permission matrix still
    /// applies — this mode does NOT loosen system-default rules. It only
    /// loosens project-level rules. External sends are still always gated
    /// because that gate lives in `ProjectApprovalProfile.alwaysRequireApprovalForExternalSend`
    /// which is a constant.
    case alwaysAuto = "always_auto"
    /// Every step requires approval. Even reads sit in the inbox until the
    /// user clears them.
    case alwaysAsk = "always_ask"

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .inherit: return "Project default"
        case .alwaysAuto: return "Always auto-run"
        case .alwaysAsk: return "Always ask"
        }
    }
}

enum RoutineOutputDestination: String, Codable, CaseIterable, Identifiable {
    /// Always-on. Run summary lands in the project's task history.
    case taskHistory = "task_history"
    /// Append a markdown summary to a workspace file. Path is on the
    /// routine itself (`outputFilePath`).
    case workspaceFile = "workspace_file"
    /// Native macOS notification on completion / failure / approval needed.
    case notification = "notification"

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .taskHistory: return "Task history"
        case .workspaceFile: return "Append to file"
        case .notification: return "macOS notification"
        }
    }
}

// MARK: - Schedule

/// A schedule fires a routine. Owned by the routine. One routine can have
/// multiple schedules (e.g. "every morning AND every Friday at 5pm" — though
/// the MVP UI only exposes one schedule per routine; multiple is allowed at
/// the model layer).
///
/// Cadence options match the MVP brief verbatim — no cron, no calendar
/// quirks. If the user types something more complex, they reach for the
/// existing `TaskScheduler` slash commands; routines are intentionally simple.
struct RoutineSchedule: Identifiable, Codable, Equatable {
    let id: UUID
    let routineID: UUID
    let projectID: UUID
    var cadence: RoutineCadence
    /// True iff the schedule is active. Disabled schedules are skipped by
    /// the timer. The user toggles this via the Pause/Resume button on the
    /// schedule row.
    var isPaused: Bool
    /// When this schedule last fired. Nil if never. Persisted so the runner
    /// can compute next-run correctly across restarts.
    var lastRunAt: Date?
    /// Cached `RoutineRunStatus` of the most recent fire. UI uses this for a
    /// status pill on the schedule row without reading run records.
    var lastRunStatus: RoutineRunStatus?
    let createdAt: Date

    init(
        id: UUID = UUID(),
        routineID: UUID,
        projectID: UUID,
        cadence: RoutineCadence,
        isPaused: Bool = false,
        lastRunAt: Date? = nil,
        lastRunStatus: RoutineRunStatus? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.routineID = routineID
        self.projectID = projectID
        self.cadence = cadence
        self.isPaused = isPaused
        self.lastRunAt = lastRunAt
        self.lastRunStatus = lastRunStatus
        self.createdAt = createdAt
    }
}

/// MVP cadences. No cron, no arbitrary week-mask, no skip-list.
/// "Complex calendar logic" is explicitly out of scope per the brief.
enum RoutineCadence: Codable, Equatable {
    /// Run once at the given absolute time. After firing, the schedule
    /// auto-pauses (via `isPaused = true`) so it doesn't re-fire when the
    /// timer wakes up next minute.
    case once(at: Date)
    /// Run every day at the given local hour:minute.
    case daily(hour: Int, minute: Int)
    /// Run every Monday–Friday at the given local hour:minute. Skips
    /// Saturday and Sunday. Encoded with its own case so the scheduler
    /// can honor the Mon-Fri filter without overloading `.weekly`.
    case weekdays(hour: Int, minute: Int)
    /// Run every week on the given weekday (Calendar convention,
    /// 1=Sunday … 7=Saturday) at the given local hour:minute.
    case weekly(weekday: Int, hour: Int, minute: Int)
    /// Run every N hours, starting from the schedule's `createdAt`.
    /// Minimum 1 hour — anything tighter routes through the existing
    /// `TaskScheduler` slash commands instead.
    case everyHours(Int)

    /// True iff this cadence fires exactly once and then auto-pauses.
    /// Used by the UI to split "Routines" (recurring) from "Schedules"
    /// (one-time fires) — they share the same backing `RoutineSchedule`
    /// type but the user thinks of them as separate concepts.
    var isOneTime: Bool {
        if case .once = self { return true }
        return false
    }

    /// Human-readable description used in the UI list.
    var displayDescription: String {
        switch self {
        case .once(let date):
            let f = DateFormatter()
            f.dateStyle = .medium
            f.timeStyle = .short
            return "Once at \(f.string(from: date))"
        case .daily(let hour, let minute):
            return String(format: "Daily at %02d:%02d", hour, minute)
        case .weekdays(let hour, let minute):
            return String(format: "Weekdays at %02d:%02d", hour, minute)
        case .weekly(let weekday, let hour, let minute):
            let names = ["", "Sunday", "Monday", "Tuesday", "Wednesday",
                         "Thursday", "Friday", "Saturday"]
            let safeWD = (weekday >= 1 && weekday <= 7) ? names[weekday] : "Day \(weekday)"
            return String(format: "%@ at %02d:%02d", safeWD, hour, minute)
        case .everyHours(let n):
            return n == 1 ? "Every hour" : "Every \(n) hours"
        }
    }
}

// MARK: - Run (Task History Entry)

/// One execution attempt of a routine. This is the "task" the user sees in
/// the Tasks tab. Status transitions are linear:
///
///   waiting → running → (needsApproval → running)* → (completed | failed | cancelled)
///
/// `needsApproval` may fire multiple times in one run if the routine asks
/// the agent to take several gated actions. Each transition is appended to
/// `events` so the audit log shows the full timeline.
struct RoutineRun: Identifiable, Codable, Equatable {
    let id: UUID
    let routineID: UUID
    let projectID: UUID
    /// What kicked off this run. Manual = user clicked "Run now". Schedule
    /// = the cadence timer fired. The string captures the schedule ID for
    /// scheduled runs so the audit log can link back.
    var trigger: RunTrigger
    var status: RoutineRunStatus
    var startedAt: Date?
    var completedAt: Date?
    /// Summary string the runner writes when the run finishes. Empty while
    /// in flight. Capped at 4096 chars by the runner so it round-trips
    /// through any future indexing layer cleanly.
    var summary: String
    /// Conversation ID the run owns. The full transcript lives in
    /// `ConversationStore` keyed by this UUID; the run record is the audit
    /// pointer. Nil until the runner creates the conversation.
    var conversationID: UUID?
    /// Snapshot of the workflow at run start, so history remains readable
    /// after the user edits the routine.
    var workflowSnapshot: [RoutineWorkflowStep]
    /// Estimated and actual model spend for this run. The runner fills
    /// `actualCostUSD` after `AssistantService` records usage in CostGovernor.
    var estimatedCostUSD: Double?
    var actualCostUSD: Double?
    /// Append-only timeline. Each event records a status transition or a
    /// notable runner event (approval requested, approval granted, error).
    var events: [RoutineRunEvent]
    /// True iff a risky tool call is currently parked waiting for approval.
    /// Used by the UI to draw the run row's pending-approval pill without
    /// scanning `events`. Source of truth is still `events` — the runner
    /// keeps this flag in sync.
    var pendingApprovalSummary: String?
    let createdAt: Date

    init(
        id: UUID = UUID(),
        routineID: UUID,
        projectID: UUID,
        trigger: RunTrigger,
        status: RoutineRunStatus = .waiting,
        startedAt: Date? = nil,
        completedAt: Date? = nil,
        summary: String = "",
        conversationID: UUID? = nil,
        workflowSnapshot: [RoutineWorkflowStep] = [],
        estimatedCostUSD: Double? = nil,
        actualCostUSD: Double? = nil,
        events: [RoutineRunEvent] = [],
        pendingApprovalSummary: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.routineID = routineID
        self.projectID = projectID
        self.trigger = trigger
        self.status = status
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.summary = summary
        self.conversationID = conversationID
        self.workflowSnapshot = workflowSnapshot
        self.estimatedCostUSD = estimatedCostUSD
        self.actualCostUSD = actualCostUSD
        self.events = events
        self.pendingApprovalSummary = pendingApprovalSummary
        self.createdAt = createdAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.routineID = try c.decode(UUID.self, forKey: .routineID)
        self.projectID = try c.decode(UUID.self, forKey: .projectID)
        self.trigger = try c.decode(RunTrigger.self, forKey: .trigger)
        self.status = try c.decode(RoutineRunStatus.self, forKey: .status)
        self.startedAt = try c.decodeIfPresent(Date.self, forKey: .startedAt)
        self.completedAt = try c.decodeIfPresent(Date.self, forKey: .completedAt)
        self.summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        self.conversationID = try c.decodeIfPresent(UUID.self, forKey: .conversationID)
        self.workflowSnapshot = try c.decodeIfPresent([RoutineWorkflowStep].self, forKey: .workflowSnapshot) ?? []
        self.estimatedCostUSD = try c.decodeIfPresent(Double.self, forKey: .estimatedCostUSD)
        self.actualCostUSD = try c.decodeIfPresent(Double.self, forKey: .actualCostUSD)
        self.events = try c.decodeIfPresent([RoutineRunEvent].self, forKey: .events) ?? []
        self.pendingApprovalSummary = try c.decodeIfPresent(String.self, forKey: .pendingApprovalSummary)
        self.createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
    }
}

enum RunTrigger: Codable, Equatable {
    /// User clicked "Run now."
    case manual
    /// Schedule with this ID fired the run.
    case schedule(id: UUID)

    var displayLabel: String {
        switch self {
        case .manual: return "Manual"
        case .schedule: return "Schedule"
        }
    }
}

enum RoutineRunStatus: String, Codable, CaseIterable, Equatable {
    case waiting
    case running
    case needsApproval = "needs_approval"
    case failed
    case completed
    case cancelled

    var displayLabel: String {
        switch self {
        case .waiting: return "Waiting"
        case .running: return "Running"
        case .needsApproval: return "Needs approval"
        case .failed: return "Failed"
        case .completed: return "Completed"
        case .cancelled: return "Cancelled"
        }
    }

    /// SF Symbol used in the run row for at-a-glance status.
    var systemImage: String {
        switch self {
        case .waiting: return "clock"
        case .running: return "play.circle"
        case .needsApproval: return "hand.raised.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .completed: return "checkmark.circle.fill"
        case .cancelled: return "xmark.circle"
        }
    }

    /// True iff the status will not change without user action. Completed,
    /// failed, and cancelled are terminal; waiting / running / needsApproval
    /// are still in flight.
    var isTerminal: Bool {
        self == .completed || self == .failed || self == .cancelled
    }
}

/// One entry in the run's timeline. The event has no separate ID — the
/// (runID, timestamp) pair is sufficient and avoids a UUID per entry.
struct RoutineRunEvent: Codable, Equatable {
    let timestamp: Date
    var kind: Kind
    /// Free-form short text. The UI renders this as the event row's body.
    var message: String

    enum Kind: String, Codable, Equatable {
        case statusChange
        case approvalRequested
        case approvalGranted
        case approvalDenied
        case toolCall
        case error
        case info
    }

    init(timestamp: Date = Date(), kind: Kind, message: String) {
        self.timestamp = timestamp
        self.kind = kind
        self.message = Redactor.scrubOrRedactSensitiveText(
            message,
            replacement: "[REDACTED — possible secret in routine audit event]"
        )
    }
}

// MARK: - Approval Request

/// A pending approval the user must clear before a routine run can proceed.
/// One run can produce multiple approval requests (each gated tool call is
/// one). The inbox surfaces every project's open approvals in one list so
/// the user doesn't have to spelunk into individual runs to find them.
struct ApprovalRequest: Identifiable, Codable, Equatable {
    let id: UUID
    let runID: UUID
    let routineID: UUID
    let projectID: UUID
    /// Short label the inbox row shows ("Edit /home/foo/notes.md").
    var summary: String
    /// Which tier of risk this represents — drives the inbox row's icon
    /// and the audit-log severity. Computed by `ApprovalRouter` based on
    /// the tool name, project profile, and routine approval mode.
    var risk: ApprovalRisk
    /// Who triggered this — same shape as the run's trigger so the inbox
    /// row can show "scheduled" vs "manual."
    var trigger: RunTrigger
    let createdAt: Date

    init(
        id: UUID = UUID(),
        runID: UUID,
        routineID: UUID,
        projectID: UUID,
        summary: String,
        risk: ApprovalRisk,
        trigger: RunTrigger,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.runID = runID
        self.routineID = routineID
        self.projectID = projectID
        self.summary = summary
        self.risk = risk
        self.trigger = trigger
        self.createdAt = createdAt
    }
}

enum ApprovalRisk: String, Codable, CaseIterable, Equatable {
    /// File mutation inside the project / workspace.
    case fileEdit = "file_edit"
    /// Terminal / shell command.
    case terminal
    /// External send (email, message, network call to a remote peer).
    case externalSend = "external_send"
    /// Reading credentials or any other system-restricted action.
    case credential
    /// Catch-all for tools the matrix flagged `.confirm` that don't fit
    /// the buckets above.
    case other

    var displayLabel: String {
        switch self {
        case .fileEdit: return "File edit"
        case .terminal: return "Terminal command"
        case .externalSend: return "External send"
        case .credential: return "Credential access"
        case .other: return "Confirmation needed"
        }
    }

    var systemImage: String {
        switch self {
        case .fileEdit: return "doc.badge.gearshape"
        case .terminal: return "terminal"
        case .externalSend: return "paperplane"
        case .credential: return "key.fill"
        case .other: return "exclamationmark.shield"
        }
    }
}

// MARK: - Convenience initializers

extension Project {
    static let defaultProjectID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    var isDefaultProject: Bool { id == Self.defaultProjectID }

    /// The "Default" project that ships in every workspace. Returned by
    /// `ProjectStore.bootstrap()` when no projects exist on disk yet. The
    /// fixed UUID below is intentionally stable — older builds that already
    /// have routines tagged to this UUID continue to work.
    static func makeDefault() -> Project {
        Project(
            id: Self.defaultProjectID,
            name: "Default",
            folderPath: "",
            summary: "Workspace-wide default project. Routines and schedules without an explicit project live here.",
            approvalProfile: .standard
        )
    }
}
