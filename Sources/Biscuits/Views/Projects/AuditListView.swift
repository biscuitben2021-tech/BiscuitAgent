// AuditListView.swift — Audit tab inside the Projects hub. Renders every
// run's events flattened into one chronological timeline so the user can
// see what happened across the project.
// Location: Sources/Biscuits/Views/Projects/

import SwiftUI

struct AuditListView: View {
    let project: Project
    @ObservedObject var runStore: RoutineRunStore
    @ObservedObject var routineStore: RoutineStore

    var body: some View {
        let entries = buildEntries()

        VStack(spacing: 0) {
            HStack {
                Text("Audit history for \(project.name)")
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.secondary)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()

            if entries.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 32))
                        .foregroundColor(.secondary.opacity(0.4))
                    Text("Nothing yet")
                        .font(.headline)
                    Text("Once routines run, every step shows up here.")
                        .font(.callout)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(entries.indices, id: \.self) { i in
                            AuditRow(entry: entries[i])
                            if i < entries.count - 1 {
                                Divider()
                                    .padding(.leading, 36)
                            }
                        }
                    }
                    .padding(12)
                }
            }
        }
    }

    private func buildEntries() -> [AuditEntry] {
        let runs = runStore.runs(in: project.id)
        var entries: [AuditEntry] = []
        for run in runs {
            let routine = routineStore.routine(id: run.routineID)
            let routineLabel = routine?.title ?? "(deleted routine)"
            // BUG FIX: include the event's index within the run in the
            // entry's identity so two events with identical timestamps
            // (e.g. emitted in the same tick) don't collide on the
            // `runID + timestamp` key — that would trip SwiftUI's
            // ForEach duplicate-id assertion and crash the audit pane.
            for (eventIndex, event) in run.events.enumerated() {
                entries.append(AuditEntry(
                    timestamp: event.timestamp,
                    routineLabel: routineLabel,
                    runID: run.id,
                    eventIndex: eventIndex,
                    event: event
                ))
            }
        }
        return entries.sorted { $0.timestamp > $1.timestamp }
    }
}

private struct AuditEntry: Identifiable {
    // BUG FIX: derived id now combines runID + the event's index in that
    // run, so two events emitted in the same tick (identical timestamp)
    // each get a unique key.
    var id: String { "\(runID.uuidString)-\(eventIndex)" }
    let timestamp: Date
    let routineLabel: String
    let runID: UUID
    let eventIndex: Int
    let event: RoutineRunEvent
}

private struct AuditRow: View {
    let entry: AuditEntry

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon(for: entry.event.kind))
                .foregroundColor(color(for: entry.event.kind))
                .font(.system(size: 12))
                .frame(width: 16)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry.routineLabel)
                        .font(.caption.weight(.semibold))
                    Text("·")
                        .foregroundColor(.secondary.opacity(0.5))
                    Text(timeString(entry.timestamp))
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(.secondary)
                }
                // BUG FIX (the project guardrails anti-pattern #5): cap unbounded event
                // message. Tool-call events carry the agent's tool args
                // verbatim and can be megabytes when the agent dumped a
                // large file/blob; `.fixedSize(vertical: true)` forces
                // TextKit to measure the full string and stalls the pane.
                Text(Self.capForRender(Self.redactForRender(entry.event.message)))
                    .font(.caption)
                    .foregroundColor(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 6)
    }

    private func icon(for kind: RoutineRunEvent.Kind) -> String {
        switch kind {
        case .statusChange: return "circle.fill"
        case .approvalRequested: return "hand.raised.fill"
        case .approvalGranted: return "checkmark.circle.fill"
        case .approvalDenied: return "xmark.circle.fill"
        case .toolCall: return "wrench.fill"
        case .error: return "exclamationmark.triangle.fill"
        case .info: return "info.circle"
        }
    }

    private func color(for kind: RoutineRunEvent.Kind) -> Color {
        switch kind {
        case .statusChange: return .blue
        case .approvalRequested: return .orange
        case .approvalGranted: return .green
        case .approvalDenied: return .red
        case .toolCall: return .secondary
        case .error: return .red
        case .info: return .secondary
        }
    }

    private func timeString(_ date: Date) -> String {
        // BUG FIX: shared formatter — instantiating a DateFormatter per row
        // is wasteful on a fast-streaming audit feed.
        return Self.timeFormatter.string(from: date)
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .medium
        return f
    }()

    /// the project guardrails anti-pattern #5: cap external strings before rendering.
    fileprivate static func capForRender(_ s: String) -> String {
        let cap = 4_096
        if s.count <= cap { return s }
        return String(s.prefix(cap)) + " … [truncated]"
    }

    private static func redactForRender(_ s: String) -> String {
        Redactor.scrubOrRedactSensitiveText(
            s,
            replacement: "[REDACTED — possible secret in routine audit event]"
        )
    }
}
