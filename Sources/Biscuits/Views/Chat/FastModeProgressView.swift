import SwiftUI

// MARK: - FastModeLaunchButton
//
// Lightning-bolt button rendered in the chat input toolbar. Tapping it
// either launches Fast Mode with the currently-typed input as the task
// (when the input has text) or seeds the input field with "/fast " so
// the user can type the task before pressing Enter (when empty).
//
// Pulled out into its own view so it can hold the FastModeRunner as a
// proper `@ObservedObject` — ChatView's `viewModel.fastModeRunner` is
// a `weak var` which the SwiftUI view can't observe directly. The
// optional `runner` keeps the button mounted (and clickable) in
// gateway-only / test construction paths; tapping with no runner shows
// a tooltip explaining the state instead of silently doing nothing.
struct FastModeLaunchButton: View {
    /// The Fast Mode runner. Nil during the brief construction window
    /// before `AppCoordinator` wires it on the chat VM, or in test /
    /// gateway-only construction paths that have no fast-mode runner.
    let runner: FastModeRunner?
    /// Settings store — read to decide whether the button is enabled.
    @ObservedObject var settingsStore: BiscuitsSettingsStore
    /// Two-way binding to the chat input. When the input is empty and
    /// the user taps the button, we seed it with "/fast ". When the
    /// input has text, we hand the text off via `onStartFromInput`.
    @Binding var inputText: String
    /// Callback invoked with the trimmed task text when the button
    /// dispatches a run from existing input. ChatView clears the
    /// input and calls `viewModel.startFastMode` from this callback.
    let onStartFromInput: (String) -> Void

    var body: some View {
        // The button reads `runner.activeRun` so it can render the
        // "running" filled state. We use the @ObservedObject wrapper
        // pattern via a sub-view because `runner` itself is optional.
        Group {
            if let runner = runner {
                _FastModeLaunchButtonInner(
                    runner: runner,
                    isEnabled: settingsStore.settings.fastModeEnabled,
                    inputText: $inputText,
                    onStartFromInput: onStartFromInput
                )
            } else {
                // Runner not wired yet — still render an interactive button
                // so the empty-state on first launch isn't a dead pixel.
                // Tapping just seeds "/fast " into the input; once the
                // runner wires up (AppCoordinator finishes init), the
                // slash command dispatches correctly.
                Button {
                    if inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        inputText = "/fast "
                    }
                } label: {
                    Image(systemName: "bolt")
                        .font(.subheadline)
                        .foregroundColor(.secondary.opacity(0.55))
                }
                .buttonStyle(.plain)
                .help("Fast Mode — preparing. Type your task and try again in a moment.")
            }
        }
    }
}

private struct _FastModeLaunchButtonInner: View {
    @ObservedObject var runner: FastModeRunner
    let isEnabled: Bool
    @Binding var inputText: String
    let onStartFromInput: (String) -> Void

    private var isRunning: Bool {
        guard let status = runner.activeRun?.status else { return false }
        switch status {
        case .decomposing, .running, .merging: return true
        default: return false
        }
    }

    private var iconName: String {
        // Vertical lightning bolt = Fast Mode. The standalone Autonomous
        // toggle that used to also render a `bolt` has been folded into
        // the input bar's `+` menu, so the bolt is now reserved for Fast
        // Mode and there's no visual collision in the toolbar. We use
        // the filled variant while a run is in flight so the active state
        // reads as "this is doing something right now" at a glance.
        if isRunning { return "bolt.fill" }
        return "bolt"
    }

    private var iconColor: Color {
        if isRunning { return DesignSystem.accent }
        // Fast Mode is always clickable. When disabled in settings, tapping
        // routes through `startFastMode` which surfaces an inline error
        // pointing to the toggle in Settings; we don't dim the icon since
        // the dim state used to read as "broken" on first launch and the
        // user could not tell whether the icon was a button at all.
        return DesignSystem.muted
    }

    private var helpText: String {
        if !isEnabled {
            return "Fast Mode is currently disabled in Settings → Agent → Fast Mode. Tap to see how to enable it."
        }
        if isRunning {
            return "A Fast Mode run is in progress. Tap to view the live progress card."
        }
        return "Fast Mode — runs the Coder and Bug Hunter subagents in parallel on your task. Tap with text to dispatch; tap with an empty input to seed `/fast ` so you can type the task and press Enter."
    }

    var body: some View {
        Button(action: handleTap) {
            Image(systemName: iconName)
                .font(.subheadline)
                .foregroundColor(iconColor)
        }
        .buttonStyle(.plain)
        // Only disable while a run is in flight — never disable on the
        // "feature off" path so the user can tell the button exists and
        // why it doesn't fire. The settings gate is handled inside
        // `startFastMode`, which surfaces a clear inline error message
        // with a pointer to the Settings toggle.
        .disabled(isRunning)
        .help(helpText)
    }

    private func handleTap() {
        let trimmed = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            // Empty input — seed with the slash-command prefix so the
            // user can type the task and press Enter.
            inputText = "/fast "
        } else {
            // Already has text — dispatch directly. Strip a leading
            // "/fast " if the user typed it (so the slash command and
            // the button land on the same code path).
            let task: String
            let lower = trimmed.lowercased()
            if lower.hasPrefix("/fast ") {
                task = String(trimmed.dropFirst("/fast ".count)).trimmingCharacters(in: .whitespaces)
            } else if lower == "/fast" {
                task = ""
            } else {
                task = trimmed
            }
            onStartFromInput(task)
        }
    }
}

// MARK: - Inline / Workspace Wrappers
//
// SwiftUI gating helpers: the parents (ChatView, AgentActivityPanel) hold
// the FastModeRunner via a weak ref or an optional and CAN'T observe it
// directly via @ObservedObject. These wrappers take the runner by reference,
// observe it properly, and render the progress view only when there's an
// active run. SwiftUI re-renders the wrapper whenever `runner.objectWillChange`
// fires, so the show/hide transition fires at the moment the run starts and
// ends.

/// Inline rendering for the chat thread (compact density, smaller cap).
struct FastModeProgressInline: View {
    @ObservedObject var runner: FastModeRunner

    var body: some View {
        if runner.activeRun != nil {
            FastModeProgressView(runner: runner, compact: true)
        }
    }
}

/// Workspace-panel rendering (non-compact density, larger cap, includes
/// dismissed agents in the row list so the user can see the full team
/// history).
struct FastModeProgressWorkspace: View {
    @ObservedObject var runner: FastModeRunner

    var body: some View {
        if runner.activeRun != nil {
            VStack(spacing: 0) {
                FastModeProgressView(runner: runner, compact: false)
                    .padding(.vertical, 8)
                Divider()
            }
        }
    }
}

// MARK: - FastModeProgressView
//
// Renders the live state of an in-flight (or just-finished) Fast Mode run:
// the main task at the top, one row per spawned sub-agent with a status
// icon + role + diff toggle, and a footer with run-level progress + cancel.
//
// Mounted in two places:
//   1. Inline in the chat thread (compact = true), capped to ~280pt of
//      scrollable height so a 5-agent team with verbose tool-call lists
//      doesn't push the input bar off the bottom of the window.
//   2. The workspace activity panel (compact = false), where it occupies
//      the top of the panel above the activity event list.
//
// Performance constraints (the project guardrails UI anti-patterns):
//   - No TimelineView / Canvas / per-row 60 FPS loop. The "working" status
//     uses a single ProgressView per row at .controlSize(.small).
//   - Tool-call list is capped at FastModeAgentState.maxToolCallsPerAgent
//     (50) entries, with a "Truncated — N more not shown" suffix when
//     the limit is hit. The runner enforces the cap on append; this view
//     just renders what's there.
//   - Each rendered text string is bounded — tool names, role labels,
//     skill names are all short by construction; the task header is
//     truncated to 2 lines via .lineLimit(2).
//   - The view binds to FastModeRunner via @ObservedObject. The runner
//     publishes activeRun mutations at most once per sub-agent transition
//     plus once per logged tool call (~3/sec/agent under realistic load).
//     Five agents × 3 tools/sec = 15 mutations/sec — well below the
//     ~30-40 Hz streaming rate that anti-pattern #4 warns about.

struct FastModeProgressView: View {
    @ObservedObject var runner: FastModeRunner
    /// True when rendered inline in the chat thread (smaller density,
    /// scrollable cap). False when rendered in the workspace panel
    /// (larger density, fills available height).
    let compact: Bool

    private let accentGold = DesignSystem.accent

    var body: some View {
        if let run = runner.activeRun {
            VStack(alignment: .leading, spacing: 8) {
                header(run: run)
                Divider()
                agentRows(run: run)
                if compact && run.agents.contains(where: { !$0.dismissedFromInline }) {
                    Divider()
                }
                footer(run: run)
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(accentGold.opacity(0.25), lineWidth: 0.5)
            )
            // Cap total panel height in BOTH modes so neither the inline
            // chat panel nor the workspace activity panel can have its
            // sibling content (chat input bar / activity event list)
            // collapsed to zero by a verbose run with full disclosures.
            // Non-compact mode gets more vertical room.
            .frame(maxHeight: compact ? 340 : 460)
            .padding(.horizontal, compact ? 16 : 12)
        }
    }

    // MARK: - Header

    private func header(run: FastModeRunState) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "bolt.fill")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(accentGold)
            VStack(alignment: .leading, spacing: 1) {
                Text("Fast Mode")
                    .font(.system(size: 12, weight: .semibold))
                Text(run.task)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            // Show the run-level status pill so a glance tells the user
            // where the run is in its lifecycle.
            statusPill(for: run.status)
            // Dismiss the entire run from the panel (only after it ends).
            if isTerminal(run.status) {
                Button(action: { runner.clearActiveRun() }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Hide this run")
            }
        }
    }

    @ViewBuilder
    private func statusPill(for status: FastModeRunStatus) -> some View {
        switch status {
        case .decomposing:
            pill(text: "Planning...", color: .blue)
        case .running:
            pill(text: "Running", color: accentGold)
        case .merging:
            pill(text: "Merging...", color: .purple)
        case .completed:
            pill(text: "Done", color: .green)
        case .failed(let reason):
            pill(text: "Failed", color: .red)
                .help(reason)
        }
    }

    private func pill(text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .medium, design: .monospaced))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.15)))
            .foregroundStyle(color)
    }

    private func isTerminal(_ status: FastModeRunStatus) -> Bool {
        switch status {
        case .completed, .failed: return true
        default: return false
        }
    }

    // MARK: - Agent Rows
    //
    // Inline mode hides rows the user has dismissed; workspace-panel mode
    // shows the full team history regardless of dismissals.
    @ViewBuilder
    private func agentRows(run: FastModeRunState) -> some View {
        let visible = compact
            ? run.agents.filter { !$0.dismissedFromInline }
            : run.agents

        if visible.isEmpty {
            // Run has decomposed but no agents have spawned yet (or all
            // were dismissed). Still render the panel so the user sees
            // the run-level status update.
            HStack {
                ProgressView().controlSize(.small)
                Text(decompositionFallbackText(for: run.status))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(visible) { agent in
                        FastModeAgentRow(
                            agent: agent,
                            compact: compact,
                            onDismiss: { runner.dismissAgentFromInline(agent.id) }
                        )
                    }
                }
            }
            // Cap the scrollable area in both modes so the header and
            // footer stay visible even when every row is expanded.
            .frame(maxHeight: compact ? 200 : 320)
        }
    }

    private func decompositionFallbackText(for status: FastModeRunStatus) -> String {
        switch status {
        case .decomposing: return "Decomposing task into parallel subtasks..."
        case .running: return "Spawning agents..."
        case .merging: return "Synthesizing team output..."
        case .completed: return "Run complete."
        case .failed: return "Run failed."
        }
    }

    // MARK: - Footer

    private func footer(run: FastModeRunState) -> some View {
        HStack(spacing: 8) {
            Text(progressSummary(run: run))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            // Cancel only while the run is mid-flight. Terminal runs are
            // dismissed via the header X.
            if !isTerminal(run.status) {
                Button(action: { runner.cancelActive() }) {
                    Label("Cancel", systemImage: "stop.fill")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(.red)
            }
        }
    }

    private func progressSummary(run: FastModeRunState) -> String {
        let total = run.agents.count
        if total == 0 {
            return "Preparing run…"
        }
        var parts: [String] = []
        if run.doneCount > 0 { parts.append("\(run.doneCount) done") }
        if run.workingCount > 0 { parts.append("\(run.workingCount) working") }
        if run.pendingCount > 0 { parts.append("\(run.pendingCount) pending") }
        if run.failedCount > 0 { parts.append("\(run.failedCount) failed") }
        if parts.isEmpty {
            return "\(total) agent\(total == 1 ? "" : "s")"
        }
        return parts.joined(separator: " · ") + " of \(total)"
    }
}

// MARK: - One Agent Row

/// Single sub-agent row inside the progress view. Status icon, role label,
/// dismiss button (terminal states only), and a `DisclosureGroup` revealing
/// the agent's tool calls + skills used. Uses no `TimelineView` and emits
/// only one `ProgressView` for the working status.
private struct FastModeAgentRow: View {
    let agent: FastModeAgentState
    let compact: Bool
    let onDismiss: () -> Void

    @State private var isExpanded: Bool = false

    private let accentGold = DesignSystem.accent

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .center, spacing: 8) {
                // Status icon (or a single global ProgressView for working).
                statusIcon
                    .frame(width: 16, alignment: .center)

                Text(agent.role)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                // Diff toggle — only useful when the agent has at least
                // one tool call to disclose. For pending rows there's
                // nothing to show; for working rows the list grows live.
                if !agent.toolCalls.isEmpty || !agent.skillsUsed.isEmpty {
                    Button(action: { isExpanded.toggle() }) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(isExpanded ? "Collapse details" : "Show tool calls and skills")
                }

                // Dismiss only for terminal-state agents in compact mode.
                if compact && (agent.status == .completed || agent.status == .failed) {
                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Hide this agent from the inline list")
                }
            }

            // Optional error blurb — single line, truncated.
            if agent.status == .failed, let err = agent.errorMessage {
                Text(err)
                    .font(.system(size: 10))
                    .foregroundStyle(.red.opacity(0.8))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.leading, 24)
            }

            // Disclosure body — tool calls + skills used.
            if isExpanded && (!agent.toolCalls.isEmpty || !agent.skillsUsed.isEmpty) {
                disclosureBody
                    .padding(.leading, 24)
                    .padding(.top, 2)
            }
        }
        .padding(.vertical, 2)
        .padding(.horizontal, 4)
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch agent.status {
        case .pending:
            // SF Symbol: dashed circle = "queued, not started yet".
            Image(systemName: "circle.dashed")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        case .working:
            // ONE ProgressView per row — global indeterminate spinner.
            // No TimelineView, no Canvas, no per-row animation loop.
            ProgressView()
                .controlSize(.small)
                .scaleEffect(0.65)
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(.green)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(.red)
        }
    }

    private var disclosureBody: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !agent.skillsUsed.isEmpty {
                disclosureSection(
                    label: "Skills",
                    icon: "sparkles",
                    items: agent.skillsUsed
                )
            }
            if !agent.toolCalls.isEmpty {
                disclosureSection(
                    label: "Tool Calls",
                    icon: "wrench",
                    items: agent.toolCalls,
                    truncationHint: agent.toolCalls.count >= FastModeAgentState.maxToolCallsPerAgent
                        ? "Truncated at \(FastModeAgentState.maxToolCallsPerAgent) — trace view shows the full list."
                        : nil
                )
            }
        }
    }

    @ViewBuilder
    private func disclosureSection(
        label: String,
        icon: String,
        items: [String],
        truncationHint: String? = nil
    ) -> some View {
        HStack(alignment: .top, spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .frame(width: 12, alignment: .center)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 1) {
                Text(label)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                ForEach(Array(items.enumerated()), id: \.offset) { _, name in
                    Text(name)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.primary.opacity(0.75))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let hint = truncationHint {
                    Text(hint)
                        .font(.system(size: 9))
                        .italic()
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
