import SwiftUI

// MARK: - Autonomous Resume Banner
//
// Surfaced at the top of `ChatView` when an unfinished autonomous run was
// loaded from disk on launch. Lets the user resume from where the loop left
// off, discard the saved state, or peek at the persisted plan in a sheet.

struct AutonomousResumeBannerView: View {
    let snapshot: AutonomousLoopSnapshot
    let onResume: () -> Void
    let onDiscard: () -> Void
    let onViewPlan: () -> Void

    private var completedCount: Int {
        snapshot.tasks.filter { $0.status == "completed" }.count
    }

    // BUG FIX: hoist `RelativeDateTimeFormatter` to a static. The banner
    // is mounted while autonomous tasks run; the formatter was previously
    // rebuilt on every `body` re-evaluation as task state mutated.
    private static let ageFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()

    private var formattedAge: String {
        Self.ageFormatter.localizedString(for: snapshot.updatedAt, relativeTo: Date())
    }

    private var titleText: String {
        let title = snapshot.conversationTitle.isEmpty
            ? snapshot.overallGoal
            : snapshot.conversationTitle
        return title
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "bolt.badge.clock.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(DesignSystem.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("You had a task running")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.primary)
                    Text("\(titleText) — \(completedCount)/\(snapshot.tasks.count) steps done · \(formattedAge)")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 8)
            }

            HStack(spacing: 8) {
                Button(action: onResume) {
                    Label("Resume", systemImage: "play.fill")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignSystem.accent)
                .controlSize(.small)

                Button(action: onViewPlan) {
                    Label("View Plan", systemImage: "list.bullet.rectangle")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button(role: .destructive, action: onDiscard) {
                    Label("Discard", systemImage: "trash")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(DesignSystem.accent.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(DesignSystem.accent.opacity(0.35), lineWidth: 0.75)
        )
    }
}

// MARK: - Resume Plan Inspector

/// Sheet shown when the user clicks "View Plan" on the resume banner. Displays
/// the persisted plan exactly as it was when the snapshot was last written —
/// per-task status, error budget, original request, and any midway redirections.
struct ResumePlanInspectorView: View {
    let snapshot: AutonomousLoopSnapshot
    let onResume: () -> Void
    let onDiscard: () -> Void
    let onClose: () -> Void

    /// the project guardrails anti-pattern #5 guard — every unbounded Text in this
    /// view (originalRequest, overallGoal, redirection lines) is fed
    /// through this cap so a long agent-generated string can't blow
    /// up TextKit measurement inside the sheet.
    static func capped(_ text: String, max: Int = 16_384) -> String {
        text.count <= max ? text : String(text.prefix(max)) + "\n\n[Truncated — \(text.count - max) more chars]"
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 10) {
                Image(systemName: "bolt.badge.clock.fill")
                    .font(.headline)
                    .foregroundColor(DesignSystem.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Interrupted autonomous run")
                        .font(.headline)
                    Text(snapshot.conversationTitle.isEmpty ? "Untitled conversation" : snapshot.conversationTitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("Close")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    section(title: "Original request") {
                        Text(Self.capped(snapshot.originalRequest))
                            .font(.system(size: 13))
                            .foregroundColor(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(Color.secondary.opacity(0.08))
                            )
                    }

                    if snapshot.overallGoal != snapshot.originalRequest {
                        section(title: "Overall goal") {
                            Text(Self.capped(snapshot.overallGoal))
                                .font(.system(size: 13))
                                .foregroundColor(.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                                .background(
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(Color.secondary.opacity(0.08))
                                )
                        }
                    }

                    if !snapshot.redirections.isEmpty {
                        section(title: "Mid-run redirections") {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(Array(snapshot.redirections.enumerated()), id: \.offset) { _, line in
                                    HStack(alignment: .top, spacing: 6) {
                                        Image(systemName: "arrow.turn.down.right")
                                            .font(.system(size: 10))
                                            .foregroundColor(.secondary)
                                        Text(Self.capped(line, max: 4096))
                                            .font(.system(size: 12))
                                            .foregroundColor(.primary)
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(Color.secondary.opacity(0.08))
                            )
                        }
                    }

                    section(title: "Plan (\(snapshot.tasks.count) steps · \(snapshot.totalErrorsUsed) errors used)") {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(snapshot.tasks.enumerated()), id: \.element.id) { idx, task in
                                planRow(index: idx, task: task, isCurrent: idx == snapshot.currentIndex)
                            }
                        }
                    }
                }
                .padding(16)
            }

            Divider()
            HStack(spacing: 10) {
                Button(role: .destructive, action: onDiscard) {
                    Label("Discard", systemImage: "trash")
                }
                .buttonStyle(.bordered)
                Spacer()
                Button(action: onClose) { Text("Close") }
                    .buttonStyle(.bordered)
                Button(action: onResume) {
                    Label("Resume", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignSystem.accent)
                .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(minWidth: 520, minHeight: 480)
    }

    @ViewBuilder
    private func section<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.secondary)
            content()
        }
    }

    @ViewBuilder
    private func planRow(index: Int, task: AutonomousLoopSnapshot.PersistedTask, isCurrent: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            statusIcon(for: task.status, isCurrent: isCurrent)
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(index + 1). \(task.description)")
                    .font(.system(size: 12, weight: isCurrent ? .semibold : .regular))
                    .foregroundColor(.primary)
                if task.errorCount > 0 {
                    Text("\(task.errorCount) error\(task.errorCount == 1 ? "" : "s") · \(task.attempts) attempt\(task.attempts == 1 ? "" : "s")")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
                if let result = task.result, !result.isEmpty {
                    Text(result)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer()
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 10)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isCurrent ? DesignSystem.accent.opacity(0.12) : Color.clear)
        )
    }

    @ViewBuilder
    private func statusIcon(for status: String, isCurrent: Bool) -> some View {
        switch status {
        case "completed":
            Image(systemName: "checkmark.circle.fill")
                .foregroundColor(.green)
        case "failed":
            Image(systemName: "xmark.circle.fill")
                .foregroundColor(.red)
        case "skipped":
            Image(systemName: "minus.circle")
                .foregroundColor(.secondary)
        case "inProgress":
            Image(systemName: "circle.dotted")
                .foregroundColor(DesignSystem.accent)
        default:
            Image(systemName: isCurrent ? "circle.fill" : "circle")
                .foregroundColor(isCurrent ? DesignSystem.accent : .secondary)
        }
    }
}
