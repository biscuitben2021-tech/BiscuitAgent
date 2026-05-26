import SwiftUI

/// Compact overlay showing autonomous agent task progress as a hierarchical
/// tree.
///
/// The view renders directly off `GoalStack` — the same source of truth that
/// the LLM mutates via `goal_*` tools and the autonomous loop mutates on every
/// status transition. The flat `loop.tasks` array is still consulted for
/// per-task adornments (error counts, critique scores) that don't live on the
/// goal node, but the structure of the tree comes from `goalStack`.
///
/// `DisclosureGroup` matches the established expand/collapse idiom in this
/// codebase (ChatView, CustomToolsView, ReplayView, RecoveryView). No
/// `OutlineGroup` precedent — would have meant a one-off pattern here.
struct TaskProgressView: View {
    @ObservedObject var loop: AutonomousAgentLoop
    @ObservedObject var goalStack: GoalStack
    let onPause: () -> Void
    let onCancel: () -> Void
    /// Phase 2 (Agent Auto) extra controls: kill / rerun / rollback. All
    /// optional — when not wired, the buttons collapse out of the header
    /// so the legacy pause/cancel layout still works.
    var onKill: (() -> Void)? = nil
    var onRerun: (() -> Void)? = nil
    var onRollback: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header

            // Goal line: the root description anchors the panel in the
            // original ask so the user can spot mid-run drift at a glance.
            if let rootID = goalStack.rootID, let root = goalStack.goal(id: rootID) {
                Text(root.description)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                // Render every direct child of root as the "task list".
                // Children with sub-goals expand to a recursive tree.
                ForEach(root.childIDs, id: \.self) { childID in
                    if let child = goalStack.goal(id: childID) {
                        GoalRowView(
                            goal: child,
                            depth: 0,
                            goalStack: goalStack,
                            loop: loop,
                            siblingIndex: indexOfChild(childID, in: root)
                        )
                    }
                }
            } else {
                // Pre-bootstrap fallback (e.g. unit tests or the brief window
                // before `start()` runs). Mirrors the legacy flat-list view so
                // the panel never renders empty mid-flight.
                ForEach(Array(loop.tasks.enumerated()), id: \.element.id) { index, task in
                    HStack(spacing: 6) {
                        statusIcon(for: task.status, isCurrent: index == loop.currentTaskIndex)
                            .frame(width: 14)
                        Text(task.description)
                            .font(.system(size: 11))
                            .foregroundColor(index == loop.currentTaskIndex ? .primary : .secondary)
                            .lineLimit(1)
                        Spacer()
                    }
                }
            }

            stateSummary
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .controlBackgroundColor))
                .shadow(color: .black.opacity(0.1), radius: 4, y: 2)
        )
        .padding(.horizontal, 16)
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "bolt.fill")
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(DesignSystem.accent)
            Text("Autonomous Mode")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.primary)

            Spacer()

            if case .executing = loop.state {
                Button(action: onPause) {
                    Image(systemName: "pause.fill")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("Pause — finish current step then suspend")
            }

            if let onKill {
                Button(action: onKill) {
                    Image(systemName: "xmark.octagon.fill")
                        .font(.system(size: 10))
                        .foregroundColor(.red.opacity(0.8))
                }
                .buttonStyle(.plain)
                .help("Kill — force stop immediately")
            }

            if let onRerun {
                Button(action: onRerun) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("Rerun current task")
            }

            if let onRollback {
                Button(action: onRollback) {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("Rollback — discard the workspace branch this task wrote")
            }

            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .help("Cancel — graceful stop")
        }
    }

    // MARK: - State summary

    @ViewBuilder
    private var stateSummary: some View {
        if case .paused = loop.state {
            HStack(spacing: 4) {
                Image(systemName: "pause.circle.fill")
                    .font(.system(size: 10))
                    .foregroundColor(.orange)
                Text("Paused — too many errors. Review and resume.")
                    .font(.system(size: 10))
                    .foregroundColor(.orange)
            }
        } else if case .completed = loop.state {
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 10))
                    .foregroundColor(.green)
                Text("All tasks completed")
                    .font(.system(size: 10))
                    .foregroundColor(.green)
            }
        } else if case .reviewing = loop.state {
            HStack(spacing: 4) {
                Image(systemName: "text.magnifyingglass")
                    .font(.system(size: 10))
                    .foregroundColor(DesignSystem.accent)
                Text("Reviewing results...")
                    .font(.system(size: 10))
                    .foregroundColor(DesignSystem.accent)
            }
        }

        if case .awaitingContinueApproval(let critique) = loop.state {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Image(systemName: "questionmark.bubble.fill")
                        .font(.system(size: 10))
                        .foregroundColor(.orange)
                    Text("Rated \(String(format: "%.1f", critique.score))/10 — continue refining?")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.primary)
                }
                Text(critique.reason)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                if !critique.suggestedImprovement.isEmpty {
                    Text("Next: \(critique.suggestedImprovement)")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .italic()
                        .lineLimit(2)
                }
                HStack(spacing: 6) {
                    Spacer()
                    Button("Stop") { loop.rejectContinueRefinement() }
                        .controlSize(.small)
                    Button("Continue") { loop.approveContinueRefinement() }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(.top, 4)
        }
    }

    // MARK: - Helpers

    private func indexOfChild(_ id: UUID, in parent: GoalStack.Goal) -> Int? {
        parent.childIDs.firstIndex(of: id)
    }

    @ViewBuilder
    fileprivate func statusIcon(for status: AutonomousAgentLoop.AgentTask.TaskStatus, isCurrent: Bool) -> some View {
        switch status {
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11))
                .foregroundColor(.green)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 11))
                .foregroundColor(.red)
        case .inProgress:
            ProgressView()
                .scaleEffect(0.5)
                .frame(width: 11, height: 11)
        case .skipped:
            Image(systemName: "minus.circle")
                .font(.system(size: 11))
                .foregroundColor(.secondary.opacity(0.5))
        case .pending:
            Image(systemName: "circle")
                .font(.system(size: 11))
                .foregroundColor(.secondary.opacity(0.3))
        }
    }
}

// MARK: - Recursive Goal Row

/// One row of the goal tree. Wraps itself in a `DisclosureGroup` when it has
/// children, otherwise renders flat. Default-expanded if the row sits on the
/// path from the root to the cursor (i.e. the in-flight branch).
private struct GoalRowView: View {
    let goal: GoalStack.Goal
    let depth: Int
    @ObservedObject var goalStack: GoalStack
    @ObservedObject var loop: AutonomousAgentLoop
    /// Index of this goal among its parent's children, used to look up the
    /// matching `loop.tasks[i]` for top-level (depth-0) rows. Sub-goals
    /// pushed by the LLM at runtime have no flat-task counterpart and
    /// receive `nil`.
    let siblingIndex: Int?

    @State private var isExpanded: Bool

    init(goal: GoalStack.Goal,
         depth: Int,
         goalStack: GoalStack,
         loop: AutonomousAgentLoop,
         siblingIndex: Int?) {
        self.goal = goal
        self.depth = depth
        self.goalStack = goalStack
        self.loop = loop
        self.siblingIndex = siblingIndex
        // Default-expanded when the row is on the path from the root to the
        // current cursor — i.e. it's part of the active branch the loop or
        // the model is working on right now.
        let onPath = goalStack.pathToRoot(from: goalStack.cursorID).contains { $0.id == goal.id }
        _isExpanded = State(initialValue: onPath)
    }

    var body: some View {
        if goal.childIDs.isEmpty {
            rowContent
        } else {
            DisclosureGroup(isExpanded: $isExpanded) {
                ForEach(goal.childIDs, id: \.self) { childID in
                    if let child = goalStack.goal(id: childID) {
                        GoalRowView(
                            goal: child,
                            depth: depth + 1,
                            goalStack: goalStack,
                            loop: loop,
                            // Children of LLM-pushed sub-goals never map to
                            // a flat-task index — only depth-0 rows do.
                            siblingIndex: nil
                        )
                    }
                }
            } label: {
                rowContent
            }
        }
    }

    private var isCursor: Bool { goal.id == goalStack.cursorID }

    private var taskStatus: AutonomousAgentLoop.AgentTask.TaskStatus {
        switch goal.status {
        case .pending: return .pending
        case .inProgress: return .inProgress
        case .completed: return .completed
        case .failed: return .failed
        case .abandoned: return .skipped
        }
    }

    private var rowContent: some View {
        HStack(spacing: 6) {
            statusIcon(for: taskStatus, isCurrent: isCursor)
                .frame(width: 14)

            VStack(alignment: .leading, spacing: 1) {
                Text(goal.description)
                    .font(.system(size: 11))
                    .foregroundColor(isCursor ? .primary : .secondary)
                    .lineLimit(1)
                    .overlay(alignment: .bottom) {
                        // 2-px gold underline on the cursor row, matching
                        // the existing autonomous-mode accent.
                        if isCursor {
                            Rectangle()
                                .fill(DesignSystem.accent)
                                .frame(height: 2)
                                .offset(y: 2)
                        }
                    }
                if let result = goal.result, !result.isEmpty {
                    Text(result)
                        .font(.system(size: 9))
                        .foregroundColor(.secondary.opacity(0.7))
                        .lineLimit(1)
                }
            }

            Spacer()

            // Per-goal badges. Error count and the lightbulb come from the
            // goal node itself; the critique adornments only exist on the
            // flat task list, so they only render for depth-0 rows.
            if goal.errorCount > 0 {
                Text("\(goal.errorCount) err")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(.red.opacity(0.7))
            }
            if goal.attempts.count > 1 {
                Text("×\(goal.attempts.count)")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(DesignSystem.accent)
            }
            if let last = goal.attempts.last,
               let lesson = last.lessonLearned, !lesson.isEmpty {
                Image(systemName: "lightbulb.fill")
                    .font(.system(size: 9))
                    .foregroundColor(.yellow)
                    .help(lesson)
            }
            if let i = siblingIndex, i < loop.tasks.count {
                let task = loop.tasks[i]
                if let critique = task.lastCritique {
                    Text(String(format: "%.1f/10", critique.score))
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(critique.passed ? .green : .orange)
                }
                if task.critiqueIterations > 0 {
                    Text("↻\(task.critiqueIterations)")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(.leading, CGFloat(depth) * 12)
    }

    @ViewBuilder
    private func statusIcon(for status: AutonomousAgentLoop.AgentTask.TaskStatus, isCurrent: Bool) -> some View {
        switch status {
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11))
                .foregroundColor(.green)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 11))
                .foregroundColor(.red)
        case .inProgress:
            ProgressView()
                .scaleEffect(0.5)
                .frame(width: 11, height: 11)
        case .skipped:
            Image(systemName: "minus.circle")
                .font(.system(size: 11))
                .foregroundColor(.secondary.opacity(0.5))
        case .pending:
            Image(systemName: "circle")
                .font(.system(size: 11))
                .foregroundColor(.secondary.opacity(0.3))
        }
    }
}
