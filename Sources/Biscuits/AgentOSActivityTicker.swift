// AgentOSActivityTicker.swift — Live feed of recent agent actions.
// Location: Sources/Biscuits/v2/
//
// The user asked for one feature: make the invisible visible. When the
// agent is reading a file, running a shell command, browsing the web —
// they should see it happen, with timings. This turns "staring at a
// golden circle waiting for streaming text" into "watching the agent
// work at a real sandbox."
//
// Architecture:
//   - VMState owns a rolling 8-item ring buffer of `AgentActivityEntry`.
//   - `AssistantStatusHelpers.updateToolStatus` appends every transition.
//   - This view subscribes via @EnvironmentObject and renders the last
//     ~6 entries stacked vertically with per-entry icon, label, duration.
//   - Entries auto-expire 8s after the turn ends so the UI doesn't
//     permanently show stale operations.
//
// Shown on the chat empty state (under the golden circle) when a turn is
// in flight, AND in the chat stream as a footer under the streaming
// assistant message.

import SwiftUI

struct AgentActivityEntry: Identifiable, Equatable {
    let id: UUID
    let icon: String
    let label: String
    let startedAt: Date
    var endedAt: Date?
    /// .running → circled spinner icon, .done → checkmark, .failed → x-circle
    var outcome: Outcome

    enum Outcome: Equatable { case running, done, failed }

    var duration: TimeInterval? {
        guard let end = endedAt else { return nil }
        return end.timeIntervalSince(startedAt)
    }

    init(icon: String, label: String,
         startedAt: Date = Date(), endedAt: Date? = nil,
         outcome: Outcome = .running) {
        self.id = UUID()
        self.icon = icon; self.label = label
        self.startedAt = startedAt; self.endedAt = endedAt; self.outcome = outcome
    }
}

@MainActor
struct AgentOSActivityTicker: View {
    @EnvironmentObject var vmState: VMState
    /// Max visible rows. Older rows scroll off.
    var maxRows: Int = 6
    /// Compact = smaller font + tighter spacing (for empty-state inline use).
    var compact: Bool = false

    var body: some View {
        let entries = Array(vmState.activityTicker.suffix(maxRows))
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: compact ? 4 : 6) {
                ForEach(entries) { entry in
                    row(entry)
                        .transition(.opacity.combined(with: .move(edge: .leading)))
                }
            }
            .padding(compact ? 10 : 14)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(.textBackgroundColor).opacity(0.35))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color.secondary.opacity(0.15), lineWidth: 0.5)
            )
            // Intentionally NO `.animation(value: entries)` here. the project guardrails
            // anti-pattern #2: animating on a value that updates at
            // streaming rate (tool-call transitions) drowns the layout
            // pipeline and can blank the pane. The per-row transition
            // above is the only animation; the container stays static.
        }
    }

    @ViewBuilder
    private func row(_ e: AgentActivityEntry) -> some View {
        HStack(spacing: 8) {
            icon(for: e)
                .frame(width: 16, height: 16)
            Text(e.label)
                .font(.system(size: compact ? 11 : 12, weight: .regular, design: .monospaced))
                .foregroundStyle(Color.primary.opacity(0.85))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            if let d = e.duration {
                Text(Self.durationString(d))
                    .font(.system(size: compact ? 10 : 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            } else if e.outcome == .running {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.7)
            }
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func icon(for e: AgentActivityEntry) -> some View {
        switch e.outcome {
        case .running:
            Image(systemName: e.icon)
                .foregroundStyle(Color.orange)
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(Color.green)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(Color.red)
        }
    }

    private static func durationString(_ d: TimeInterval) -> String {
        if d < 1.0 { return String(format: "%.0fms", d * 1000) }
        if d < 10.0 { return String(format: "%.1fs", d) }
        return String(format: "%.0fs", d)
    }
}

// MARK: - Helpers for building entries from tool names

enum AgentOSActivityIcon {
    /// Map a tool name to an SF Symbol. Used by the ticker builder to keep
    /// rows visually distinct at a glance.
    static func symbol(for toolName: String) -> String {
        switch toolName {
        case let t where t.hasPrefix("files_read"),
             let t where t.hasPrefix("files_list"),
             let t where t.hasPrefix("files_info"),
             let t where t.hasPrefix("files_search"):
            return "doc.text.magnifyingglass"
        case let t where t.hasPrefix("files_write"),
             let t where t.hasPrefix("files_append"),
             let t where t.hasPrefix("files_mkdir"):
            return "square.and.pencil"
        case let t where t.hasPrefix("files_delete"),
             let t where t.hasPrefix("files_move"):
            return "trash"
        case let t where t.hasPrefix("terminal_"):
            return "terminal"
        case let t where t.hasPrefix("browser_"):
            return "safari"
        case let t where t.hasPrefix("web_search"):
            return "magnifyingglass"
        case let t where t.hasPrefix("code_"):
            return "chevron.left.forwardslash.chevron.right"
        case let t where t.hasPrefix("notes_"):
            return "note.text"
        case let t where t.hasPrefix("db_"):
            return "cylinder"
        case let t where t.hasPrefix("email_"):
            return "envelope"
        case let t where t.hasPrefix("image_"):
            return "photo"
        default:
            return "bolt.horizontal"
        }
    }
}
