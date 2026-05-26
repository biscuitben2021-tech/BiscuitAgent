import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Autonomous Loop Snapshot
// Crash-safe persistence for `AutonomousAgentLoop`. The loop writes a snapshot
// after every state transition; on relaunch, `AppCoordinator` reads the file and
// surfaces a resume banner in `ChatView` if an unfinished plan is found.
//
// File location: ~/Library/Application Support/Biscuits/v2/AutonomousState.json

/// On-disk snapshot of an in-progress autonomous run. Captures everything the
/// loop needs to pick up where it left off after a force-quit: the plan, the
/// step pointer, the running error budget, and the user's original request +
/// any midway redirections so the LLM can be re-primed with full context.
struct AutonomousLoopSnapshot: Codable, Equatable, Identifiable {
    /// Stable identifier for this snapshot (matches the conversation it was started in).
    let id: UUID
    /// The conversation this autonomous run belongs to. Used to re-load the
    /// transcript on resume so the LLM gets the full prior history.
    let conversationID: UUID
    /// Friendly title pulled from the conversation at start time. Shown in the
    /// resume banner so the user can recognise the run before clicking through.
    let conversationTitle: String
    /// The user's literal first message that kicked off the autonomous run.
    let originalRequest: String
    /// The high-level goal the planner derived from `originalRequest`.
    let overallGoal: String
    /// Any free-text instructions the user typed mid-run before the crash.
    /// Replayed back into the LLM so a "no, focus on X" steer isn't lost.
    var redirections: [String]
    /// Frozen snapshot of every task in the plan with its current status.
    var tasks: [PersistedTask]
    /// Index of the task that was in flight (or about to start) when persisted.
    var currentIndex: Int
    /// Total errors observed across all tasks so far. Compared against
    /// `AutonomousAgentLoop.maxTotalErrors` after resume to enforce the same
    /// budget as a fresh run.
    var totalErrorsUsed: Int
    /// Wallclock when the run began. Shown in the banner.
    let createdAt: Date
    /// Wallclock of the most recent state transition. Used by the banner to
    /// show "5 minutes ago" and by the loader to ignore stale snapshots.
    var updatedAt: Date
    /// Hierarchical goal tree from `GoalStack`, mirroring the flat `tasks`
    /// list 1:1 at the top level plus any sub-goals the LLM pushed at
    /// runtime. Optional so old snapshots without this field still decode —
    /// the resume path synthesises a flat tree from `tasks` when nil.
    var rootGoal: PersistedGoal?
    /// Where the cursor was at the moment of the snapshot. Optional for the
    /// same migration reason; resume falls back to the root id when missing.
    var cursorGoalID: UUID?

    struct PersistedTask: Codable, Equatable {
        let id: UUID
        let description: String
        var status: String
        var result: String?
        var errorCount: Int
        var attempts: Int
    }
}

/// On-disk representation of a single goal in the hierarchical goal stack.
/// `children: [PersistedGoal]` is recursive — Swift's synthesised `Codable`
/// handles the round-trip without a custom `init(from:)`.
struct PersistedGoal: Codable, Equatable {
    let id: UUID
    var description: String
    /// Mirrors `GoalStack.Goal.Status.rawValue`. String-typed (not the enum
    /// itself) so a future enum case addition doesn't break decoding of
    /// older snapshots.
    var status: String
    var parentID: UUID?
    var children: [PersistedGoal]
    var attempts: [PersistedAttempt]
    var constraints: [String]
    var result: String?
    var errorCount: Int
    var createdAt: Date
    var updatedAt: Date
}

/// On-disk representation of a single attempt at satisfying a goal. Mirrors
/// `GoalStack.Attempt` with the outcome stringified for the same forward-
/// compat reason as `PersistedGoal.status`.
struct PersistedAttempt: Codable, Equatable {
    let id: UUID
    let strategy: String
    let startedAt: Date
    var endedAt: Date?
    var outcome: String
    var error: String?
    var lessonLearned: String?
}

/// Thin file-backed store for `AutonomousLoopSnapshot`. All disk I/O is
/// synchronous and best-effort — a failed write must never crash the loop, so
/// errors are logged and swallowed. Atomic writes prevent half-files if the
/// app dies mid-write.
final class AutonomousStatePersistence {
    private let baseDirectory: URL
    private let fileURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init(directory: URL = BiscuitsStorage.directory(named: "v2")) {
        self.baseDirectory = directory
        self.fileURL = directory.appendingPathComponent("AutonomousState.json")
        self.encoder = BiscuitsStorage.makeEncoder(prettyPrinted: true)
        self.decoder = BiscuitsStorage.makeDecoder()
    }

    /// Returns the snapshot on disk, or nil if the file is missing or corrupt.
    /// Corrupt files are deleted so a malformed snapshot can't permanently
    /// pin a stale resume banner on the chat view.
    func load() -> AutonomousLoopSnapshot? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        do {
            let data = try Data(contentsOf: fileURL)
            return try decoder.decode(AutonomousLoopSnapshot.self, from: data)
        } catch {
            BiscuitsLog.storage.error("AutonomousStatePersistence.load failed, deleting corrupt file: \(error.localizedDescription)")
            try? FileManager.default.removeItem(at: fileURL)
            return nil
        }
    }

    /// Atomically overwrite the snapshot file. Called after every state
    /// transition in the loop. Best-effort: errors are logged and swallowed
    /// because losing a single snapshot mid-run is recoverable on the next
    /// transition, but throwing here would derail the loop.
    func save(_ snapshot: AutonomousLoopSnapshot) {
        do {
            let data = try encoder.encode(snapshot)
            // TOCTOU guard (matches fixes #91/#103/#104/#110/#111/#112): narrow
            // snapshot birth mode to 0600. Snapshots carry the full user task
            // prompt and intermediate tool outputs — the brief 0644 window
            // between atomic rename and any later setAttributes was readable
            // by any local process.
            let oldMask = umask(0o077)
            defer { umask(oldMask) }
            try data.write(to: fileURL, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            BiscuitsLog.storage.error("AutonomousStatePersistence.save failed: \(error.localizedDescription)")
        }
    }

    /// Remove the snapshot file. Called when the loop reaches `.completed` or
    /// `.failed(persistent)`, or when the user clicks Discard on the banner.
    /// Idempotent — calling on a missing file is fine.
    func clear() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            try FileManager.default.removeItem(at: fileURL)
        } catch {
            BiscuitsLog.storage.error("AutonomousStatePersistence.clear failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Execution Plan Persistence
    // Parallel to the snapshot persistence above, these methods persist the
    // structured `ExecutionPlan` so that on resume the agent can read the
    // dependency graph, parallel groups, and confirmation gates — not just
    // the flat task list. The plan file lives alongside the snapshot in the
    // same directory.

    private var planURL: URL {
        baseDirectory.appendingPathComponent("ExecutionPlan.json")
    }

    /// Atomically write the execution plan to disk. Called once after the
    /// planner produces the plan and again after every step status change.
    /// Best-effort — errors are logged and swallowed.
    func savePlan(_ plan: ExecutionPlan) {
        do {
            let data = try encoder.encode(plan)
            // Same TOCTOU guard as save() above. Plans contain the full
            // step-by-step LLM-authored breakdown of the user's task.
            let oldMask = umask(0o077)
            defer { umask(oldMask) }
            try data.write(to: planURL, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: planURL.path)
        } catch {
            BiscuitsLog.storage.error("AutonomousStatePersistence.savePlan failed: \(error.localizedDescription)")
        }
    }

    /// Load the persisted execution plan, or nil if the file is missing or
    /// corrupt. Corrupt files are deleted to prevent stale plans from
    /// confusing the resume path.
    func loadPlan() -> ExecutionPlan? {
        guard FileManager.default.fileExists(atPath: planURL.path) else { return nil }
        do {
            let data = try Data(contentsOf: planURL)
            return try decoder.decode(ExecutionPlan.self, from: data)
        } catch {
            BiscuitsLog.storage.error("AutonomousStatePersistence.loadPlan failed, deleting corrupt file: \(error.localizedDescription)")
            try? FileManager.default.removeItem(at: planURL)
            return nil
        }
    }

    /// Update a single step's status in the persisted plan without rewriting
    /// the entire plan from the caller. Loads → patches → saves atomically.
    /// No-op if no plan is on disk or the step id isn't found.
    func updatePlanStep(stepID: String, status: StepStatus) {
        guard var plan = loadPlan() else { return }
        if let idx = plan.steps.firstIndex(where: { $0.id == stepID }) {
            plan.steps[idx].status = status
            savePlan(plan)
        }
    }

    /// Index-based convenience for callers that correlate tasks by position
    /// (the autonomous loop's `tasks` array is 1:1 with the plan's `steps`
    /// array). No-op when the index is out of bounds.
    func updatePlanStep(atIndex index: Int, status: StepStatus) {
        guard var plan = loadPlan() else { return }
        guard index >= 0, index < plan.steps.count else { return }
        plan.steps[index].status = status
        savePlan(plan)
    }

    /// Remove the execution plan file. Called alongside `clear()` when the
    /// loop reaches a terminal state. Idempotent.
    func clearPlan() {
        guard FileManager.default.fileExists(atPath: planURL.path) else { return }
        do {
            try FileManager.default.removeItem(at: planURL)
        } catch {
            BiscuitsLog.storage.error("AutonomousStatePersistence.clearPlan failed: \(error.localizedDescription)")
        }
    }
}
