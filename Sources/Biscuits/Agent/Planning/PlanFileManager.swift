import Foundation
import Combine

// MARK: - Plan File Manager
//
// Manus-style live plan file. The agent's source of truth for any multi-step
// task: a markdown document at `/root/Workspace/.biscuits/plan.md` that:
//
//   1. Records the verbatim user goal so it can't drift mid-run.
//   2. Tracks subtasks with status (pending / in_progress / completed / failed
//      / skipped) so the loop can mark progress without rewriting the whole file.
//   3. Captures append-only constraints, open questions, and decisions so the
//      LLM has a place to write down the *why* behind each choice.
//   4. Is re-injected as a system reminder before every model call (see
//      `AssistantService.buildSystemPromptBlocks`) so the goal stays in *recent*
//      tokens — the critical attention slot — instead of being buried in turn 1.
//
// The file is the source of truth: `AutonomousAgentLoop` reads/writes it via
// this manager, the LLM mutates it via `plan_read` / `plan_update_subtask` /
// `plan_log_decision` tools, and `TaskProgressView` renders the in-memory state
// (which mirrors the file) live.

@MainActor
final class PlanFileManager: ObservableObject {

    // MARK: - Types

    enum SubtaskStatus: String, Codable, Equatable {
        case pending
        case inProgress = "in_progress"
        case completed
        case failed
        case skipped

        /// Markdown checkbox glyph. Spec format uses `[ ]` / `[x]`; we extend
        /// with `[-]` for in-progress and `[!]` / `[~]` for failed/skipped so
        /// the file remains parseable but conveys the richer state.
        var checkbox: String {
            switch self {
            case .pending: return "[ ]"
            case .inProgress: return "[-]"
            case .completed: return "[x]"
            case .failed: return "[!]"
            case .skipped: return "[~]"
            }
        }

        init(loose raw: String) {
            switch raw.lowercased() {
            case "in_progress", "in-progress", "inprogress", "running":
                self = .inProgress
            case "done", "complete", "completed":
                self = .completed
            case "fail", "failed", "error":
                self = .failed
            case "skip", "skipped":
                self = .skipped
            default:
                self = .pending
            }
        }
    }

    struct Subtask: Identifiable, Equatable {
        let id: Int
        var label: String
        var status: SubtaskStatus
        var completedAt: Date?
        var note: String?
    }

    struct DecisionEntry: Identifiable, Equatable {
        let id: UUID
        let timestamp: Date
        let decision: String
        let rationale: String
    }

    struct PlanState: Equatable {
        var goal: String
        var subtasks: [Subtask]
        var constraints: [String]
        var openQuestions: [String]
        var decisions: [DecisionEntry]
        var createdAt: Date
        var updatedAt: Date

        var isEmpty: Bool {
            goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && subtasks.isEmpty
        }
    }

    // MARK: - Published State

    /// Current plan, or nil when no multi-step task is active. SwiftUI views
    /// observe this directly so the activity panel updates the moment the
    /// loop or the LLM mutates the plan.
    @Published private(set) var plan: PlanState?

    // MARK: - Dependencies

    /// The Linux bridge used to persist `plan.md`. Optional so the manager can
    /// be constructed at the same time as `ChatViewModel` (before any workspace
    /// exists) and have the bridge wired later by `AppCoordinator` once
    /// `WorkspaceBootstrap` has built it. Without a bridge, persistence is a
    /// no-op — the in-memory `plan` is still maintained, so SwiftUI views and
    /// the LLM tool path keep working in tests / gateway-only paths.
    var bridge: LinuxBridge?
    /// Persistent location inside the Linux workspace. Hidden under `.biscuits/`
    /// so it doesn't clutter the user's visible files.
    let planPath: String

    init(bridge: LinuxBridge? = nil, planPath: String = "/root/Workspace/.biscuits/plan.md") {
        self.bridge = bridge
        self.planPath = planPath
    }

    // MARK: - Lifecycle

    /// Whether a non-empty plan is currently active. Drives the system-prompt
    /// re-read injection and the activity panel render.
    var hasActivePlan: Bool {
        guard let plan else { return false }
        return !plan.isEmpty
    }

    /// Start a fresh plan. Replaces any existing plan and persists immediately.
    /// Subtask IDs are assigned 1..N in the order given.
    func start(goal: String, subtaskLabels: [String], constraints: [String] = [], openQuestions: [String] = []) async {
        let now = Date()
        let subtasks = subtaskLabels.enumerated().map { idx, label in
            Subtask(id: idx + 1, label: label, status: .pending, completedAt: nil, note: nil)
        }
        plan = PlanState(
            goal: goal,
            subtasks: subtasks,
            constraints: constraints,
            openQuestions: openQuestions,
            decisions: [],
            createdAt: now,
            updatedAt: now
        )
        await persist()
    }

    /// Mark a subtask with a new status. Used by both `AutonomousAgentLoop` and
    /// the LLM-facing `plan_update_subtask` tool. Only the status, completedAt,
    /// and note fields are mutable — the label and id are frozen so the LLM
    /// can't quietly rewrite the plan into uselessness.
    @discardableResult
    func updateSubtask(id: Int, status: SubtaskStatus, note: String? = nil) async -> Bool {
        guard var current = plan else { return false }
        guard let idx = current.subtasks.firstIndex(where: { $0.id == id }) else { return false }
        current.subtasks[idx].status = status
        if status == .completed {
            current.subtasks[idx].completedAt = Date()
        }
        if let note, !note.isEmpty {
            current.subtasks[idx].note = note
        }
        current.updatedAt = Date()
        plan = current
        await persist()
        return true
    }

    /// Append a decision to the decisions log. The log is append-only so the
    /// LLM can't rewrite history.
    func logDecision(decision: String, rationale: String) async {
        guard var current = plan else { return }
        current.decisions.append(DecisionEntry(
            id: UUID(),
            timestamp: Date(),
            decision: decision,
            rationale: rationale
        ))
        current.updatedAt = Date()
        plan = current
        await persist()
    }

    /// Append a constraint. Constraints are user-defined invariants that the
    /// agent must respect (e.g. "do not delete the prod database").
    func addConstraint(_ text: String) async {
        guard var current = plan else { return }
        current.constraints.append(text)
        current.updatedAt = Date()
        plan = current
        await persist()
    }

    /// Append an open question — something the agent is uncertain about and
    /// may want to ask the user about later.
    func addOpenQuestion(_ text: String) async {
        guard var current = plan else { return }
        current.openQuestions.append(text)
        current.updatedAt = Date()
        plan = current
        await persist()
    }

    /// Drop the active plan and remove the file. Called on cancel / completion.
    func clear() async {
        plan = nil
        guard let bridge else { return }
        do {
            try await bridge.deleteFile(planPath)
        } catch {
            // Best-effort — the file may not exist if the plan was never persisted.
        }
    }

    // MARK: - Reading

    /// Returns the current plan rendered as markdown, identical to what's on
    /// disk. Used by `plan_read` and the system-prompt re-read injection.
    func currentMarkdown() -> String? {
        guard let plan, !plan.isEmpty else { return nil }
        return Self.renderMarkdown(plan)
    }

    /// Reload the plan from disk. Called by the resume flow so a relaunch
    /// after a crash picks up the live plan file as the source of truth
    /// instead of trying to reconstruct from snapshots.
    func loadFromDisk() async {
        guard let bridge else { return }
        do {
            let raw = try await bridge.readFile(planPath)
            if let parsed = Self.parseMarkdown(raw) {
                plan = parsed
            }
        } catch {
            // No plan file on disk — leave `plan` nil.
        }
    }

    // MARK: - Persistence

    private func persist() async {
        guard let plan else { return }
        guard let bridge else { return } // No bridge wired yet — in-memory only.
        let markdown = Self.renderMarkdown(plan)
        do {
            try await bridge.writeFile(planPath, content: markdown)
        } catch {
            BiscuitsLog.assistant.error("PlanFileManager: failed to persist plan: \(error.localizedDescription)")
        }
    }

    /// Push the current plan markdown into `EditSnapshotStore` so the user can
    /// revert mid-run plan mutations alongside any other workspace edits made
    /// during the same turn. Called by `AssistantService.send()` after a turn
    /// completes successfully.
    func snapshot(into store: EditSnapshotStore, conversationID: String?, branch: String? = nil) {
        guard let markdown = currentMarkdown() else { return }
        let snap = EditSnapshot(
            filePath: planPath,
            operation: "write",
            toolName: "plan_file",
            appID: "agent_planning",
            contentBefore: nil,
            contentAfter: markdown,
            metadata: ["kind": "plan_snapshot"],
            conversationID: conversationID,
            sequenceNum: store.nextSequenceNum(),
            branch: branch
        )
        store.record(snap)
    }

    // MARK: - Markdown Rendering

    static func renderMarkdown(_ plan: PlanState) -> String {
        var lines: [String] = []
        lines.append("# Goal")
        lines.append(plan.goal.isEmpty ? "(no goal set)" : plan.goal)
        lines.append("")
        lines.append("# Subtasks")
        if plan.subtasks.isEmpty {
            lines.append("(no subtasks)")
        } else {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            for task in plan.subtasks {
                var line = "- \(task.status.checkbox) (\(task.id)) \(task.label)"
                if task.status == .completed, let ts = task.completedAt {
                    line += "  (completed: \(formatter.string(from: ts)))"
                }
                if let note = task.note, !note.isEmpty {
                    line += "  — \(note)"
                }
                lines.append(line)
            }
        }
        lines.append("")
        lines.append("# Constraints")
        if plan.constraints.isEmpty {
            lines.append("(none)")
        } else {
            for c in plan.constraints { lines.append("- \(c)") }
        }
        lines.append("")
        lines.append("# Open questions")
        if plan.openQuestions.isEmpty {
            lines.append("(none)")
        } else {
            for q in plan.openQuestions { lines.append("- \(q)") }
        }
        lines.append("")
        lines.append("# Decisions log")
        if plan.decisions.isEmpty {
            lines.append("(none)")
        } else {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            for d in plan.decisions {
                lines.append("- [\(formatter.string(from: d.timestamp))] \(d.decision) — \(d.rationale)")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Best-effort markdown parser. Used by the resume flow to reconstruct
    /// `PlanState` from disk after a relaunch. Resilient to a user manually
    /// editing the file mid-run — the only requirement is that the section
    /// headings stay intact.
    static func parseMarkdown(_ raw: String) -> PlanState? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var goal = ""
        var subtasks: [Subtask] = []
        var constraints: [String] = []
        var openQuestions: [String] = []
        var decisions: [DecisionEntry] = []

        enum Section { case none, goal, subtasks, constraints, questions, decisions }
        var section: Section = .none
        var goalLines: [String] = []

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime]

        for rawLine in raw.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            if line.hasPrefix("# ") {
                let heading = line.dropFirst(2).lowercased()
                if heading.contains("goal") { section = .goal }
                else if heading.contains("subtask") { section = .subtasks }
                else if heading.contains("constraint") { section = .constraints }
                else if heading.contains("question") { section = .questions }
                else if heading.contains("decision") { section = .decisions }
                else { section = .none }
                continue
            }

            switch section {
            case .none:
                continue

            case .goal:
                if !line.isEmpty && line != "(no goal set)" {
                    goalLines.append(line)
                }

            case .subtasks:
                guard line.hasPrefix("- ") else { continue }
                if let parsed = parseSubtaskLine(String(line.dropFirst(2)), isoFormatter: isoFormatter) {
                    subtasks.append(parsed)
                }

            case .constraints:
                if line.hasPrefix("- ") {
                    let body = String(line.dropFirst(2))
                    if body != "(none)" { constraints.append(body) }
                }

            case .questions:
                if line.hasPrefix("- ") {
                    let body = String(line.dropFirst(2))
                    if body != "(none)" { openQuestions.append(body) }
                }

            case .decisions:
                if line.hasPrefix("- ") {
                    if let entry = parseDecisionLine(String(line.dropFirst(2)), isoFormatter: isoFormatter) {
                        decisions.append(entry)
                    }
                }
            }
        }

        goal = goalLines.joined(separator: " ")
        if goal.isEmpty && subtasks.isEmpty { return nil }

        return PlanState(
            goal: goal,
            subtasks: subtasks,
            constraints: constraints,
            openQuestions: openQuestions,
            decisions: decisions,
            createdAt: Date(),
            updatedAt: Date()
        )
    }

    /// Parse a single subtask body like `[x] (3) Foo  (completed: <ts>)  — note`.
    private static func parseSubtaskLine(_ body: String, isoFormatter: ISO8601DateFormatter) -> Subtask? {
        var rest = body
        // Status checkbox
        let status: SubtaskStatus
        if rest.hasPrefix("[x]") || rest.hasPrefix("[X]") { status = .completed; rest.removeFirst(3) }
        else if rest.hasPrefix("[-]") { status = .inProgress; rest.removeFirst(3) }
        else if rest.hasPrefix("[!]") { status = .failed; rest.removeFirst(3) }
        else if rest.hasPrefix("[~]") { status = .skipped; rest.removeFirst(3) }
        else if rest.hasPrefix("[ ]") { status = .pending; rest.removeFirst(3) }
        else { return nil }
        rest = rest.trimmingCharacters(in: .whitespaces)

        // (id)
        guard rest.hasPrefix("(") else { return nil }
        guard let closeIdx = rest.firstIndex(of: ")") else { return nil }
        let idText = String(rest[rest.index(after: rest.startIndex)..<closeIdx])
        guard let id = Int(idText) else { return nil }
        rest = String(rest[rest.index(after: closeIdx)...]).trimmingCharacters(in: .whitespaces)

        // Optional `(completed: <ts>)` and `— note` annotations
        var completedAt: Date?
        var note: String?
        if let completedRange = rest.range(of: "(completed:") {
            let after = rest[completedRange.upperBound...]
            if let endRange = after.range(of: ")") {
                let tsString = after[..<endRange.lowerBound].trimmingCharacters(in: .whitespaces)
                completedAt = isoFormatter.date(from: tsString)
                // BUG FIX: dropped the `rest.index(_:offsetBy:0,limitedBy:)!`
                // force-unwrap — `endRange` already shares `rest`'s index space
                // (Substring inherits parent indices), so `endRange.upperBound`
                // is directly usable here.
                rest.removeSubrange(completedRange.lowerBound..<endRange.upperBound)
                rest = rest.trimmingCharacters(in: .whitespaces)
            }
        }
        // Use the double-space + em-dash delimiter that renderMarkdown emits
        // ("  — ") to avoid splitting on em-dashes inside the label text.
        if let dash = rest.range(of: "  — ") {
            note = String(rest[dash.upperBound...]).trimmingCharacters(in: .whitespaces)
            rest = String(rest[..<dash.lowerBound]).trimmingCharacters(in: .whitespaces)
        }

        let label = rest.trimmingCharacters(in: .whitespaces)
        return Subtask(id: id, label: label, status: status, completedAt: completedAt, note: note)
    }

    /// Parse a decision line like `[<ts>] decision text — rationale`.
    private static func parseDecisionLine(_ body: String, isoFormatter: ISO8601DateFormatter) -> DecisionEntry? {
        var rest = body
        var ts = Date()
        if rest.hasPrefix("[") {
            if let close = rest.firstIndex(of: "]") {
                let tsText = String(rest[rest.index(after: rest.startIndex)..<close])
                if let parsed = isoFormatter.date(from: tsText) {
                    ts = parsed
                } else {
                    // Invalid timestamp format — use distantPast to signal corruption
                    // rather than silently substituting the current time.
                    ts = Date.distantPast
                    BiscuitsLog.assistant.warning("PlanFileManager: unparseable decision timestamp '\(tsText)'")
                }
                rest = String(rest[rest.index(after: close)...]).trimmingCharacters(in: .whitespaces)
            }
        }
        let parts = rest.components(separatedBy: "—")
        let decision = parts.first?.trimmingCharacters(in: .whitespaces) ?? rest
        let rationale = parts.count > 1
            ? parts.dropFirst().joined(separator: "—").trimmingCharacters(in: .whitespaces)
            : ""
        if decision.isEmpty { return nil }
        return DecisionEntry(id: UUID(), timestamp: ts, decision: decision, rationale: rationale)
    }
}
