import SwiftUI
import Combine

/// Per-conversation audit timeline. Shows every `AgentEvent` whose
/// `conversationID` matches the supplied UUID-string, ordered newest-first
/// (matching `ToolAuditPanelView`'s posture). Lives inside `ToolAuditPanelView`
/// as a sibling tab so users can flip between the global "all calls" list
/// and the per-conversation timeline without leaving the audit panel.
///
/// Live updates flow through `eventStore.eventPublisher.filter { ... }`
/// throttled at 150ms (the project guardrails SwiftUI anti-pattern #4 — never forward an
/// `objectWillChange`-class signal at streaming rate without throttling).
/// Hard-capped at 500 rendered rows; beyond that a banner suggests JSONL
/// export. Long per-row metadata strings are capped at 32 KiB
/// (anti-pattern #5).
struct ConversationAuditTimelineView: View {
    let eventStore: AgentEventStore
    let conversationID: String?

    @State private var events: [AgentEvent] = []
    @State private var subscription: AnyCancellable?

    private static let maxEvents = 500
    private static let perRowCharCap = 32 * 1024
    private let accentGold = Color(hex: "#C89B3C")

    /// BUG FIX (LOW): hoist the row-formatter to a static so we don't
    /// allocate a fresh `DateFormatter` per row. With 500 rows and a 150 ms
    /// throttled publisher, the previous per-call allocation thrashed the
    /// allocator. Matches the static-formatter convention used in
    /// `FullscreenTerminalView`, `TerminalCommandBlock`, and
    /// `AutonomousTaskView`.
    private static let rowTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        Group {
            if let conversationID, !conversationID.isEmpty {
                content(for: conversationID)
            } else {
                emptyState
            }
        }
    }

    @ViewBuilder
    private func content(for conversationID: String) -> some View {
        if events.isEmpty {
            emptyEventsState
                // BUG FIX: re-subscribe when conversationID changes, otherwise
                // the throttled publisher keeps filtering on the prior id.
                .task(id: conversationID) {
                    reload(for: conversationID)
                    resubscribe(for: conversationID)
                }
                .onDisappear {
                    subscription?.cancel()
                    subscription = nil
                }
        } else {
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(events) { event in
                        eventRow(event)
                    }
                    if events.count >= Self.maxEvents {
                        capBanner
                    }
                }
                .padding()
            }
            .task(id: conversationID) {
                reload(for: conversationID)
                resubscribe(for: conversationID)
            }
            .onDisappear {
                subscription?.cancel()
                subscription = nil
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.system(size: 32))
                .foregroundColor(.secondary)
            Text("No active conversation")
                .foregroundColor(.secondary)
            Text("Open a chat to see its audit timeline.")
                .font(.caption)
                .foregroundColor(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyEventsState: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 32))
                .foregroundColor(.secondary)
            Text("No events yet for this conversation")
                .foregroundColor(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var capBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle")
            Text("Showing the most recent \(Self.maxEvents) events. Older events are still in the audit log — export to JSONL for the full timeline.")
                .font(.caption)
        }
        .foregroundColor(.secondary)
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor))
        .cornerRadius(6)
    }

    // MARK: - Row rendering

    @ViewBuilder
    private func eventRow(_ event: AgentEvent) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                typeChip(event.type)
                if isShadow(event) {
                    shadowChip
                }
                Text(event.toolName ?? "—")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .lineLimit(1)
                Spacer()
                statusChip(event)
                Text(timeString(event.timestamp))
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }

            HStack(spacing: 12) {
                if let ms = event.durationMs {
                    metricLabel("dur", value: "\(Int(ms))ms")
                }
                if let tokens = event.tokensUsed, tokens > 0 {
                    metricLabel("tok", value: "\(tokens)")
                }
                if let cost = event.cost, cost > 0 {
                    metricLabel("cost", value: String(format: "$%.4f", cost))
                }
                if let code = event.errorCode {
                    metricLabel("err", value: cap(code), isError: true)
                }
            }

            if let metadata = event.metadata, !metadata.isEmpty {
                Text(cap(metadata))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(3)
                    .truncationMode(.tail)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(borderColor(for: event), lineWidth: 0.5)
        )
    }

    private func metricLabel(_ label: String, value: String, isError: Bool = false) -> some View {
        HStack(spacing: 3) {
            Text(label)
                .font(.system(size: 9, weight: .semibold))
                .foregroundColor(.secondary)
                .textCase(.uppercase)
            Text(value)
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(isError ? .red : .primary)
        }
    }

    private func typeChip(_ type: AgentEventType) -> some View {
        Text(type.rawValue)
            .font(.system(size: 9, weight: .bold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(typeColor(type).opacity(0.18))
            .foregroundColor(typeColor(type))
            .cornerRadius(4)
    }

    private var shadowChip: some View {
        HStack(spacing: 3) {
            Image(systemName: "eye.slash")
                .font(.system(size: 9))
            Text("shadow")
                .font(.system(size: 9, weight: .semibold))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Color.gray.opacity(0.15))
        .foregroundColor(.secondary)
        .cornerRadius(4)
    }

    @ViewBuilder
    private func statusChip(_ event: AgentEvent) -> some View {
        if let status = event.outputStatus {
            HStack(spacing: 3) {
                Image(systemName: status ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .font(.system(size: 10))
                Text(status ? "ok" : "fail")
                    .font(.system(size: 9, weight: .semibold))
            }
            .foregroundColor(status ? .green : .red)
        }
    }

    // MARK: - Helpers

    private func reload(for conversationID: String) {
        let results = eventStore.query(
            conversationID: conversationID,
            limit: Self.maxEvents
        )
        // query() returns newest-first via `order(timestamp).desc`; preserve.
        events = results
    }

    /// Cancel any existing subscription and start a fresh one bound to the
    /// supplied conversationID. Required because the filter closure captures
    /// the id at subscribe time, so a stale subscription would keep filtering
    /// on the prior conversation forever.
    private func resubscribe(for conversationID: String) {
        subscription?.cancel()
        subscription = eventStore.eventPublisher
            .filter { $0.conversationID == conversationID }
            .throttle(for: .milliseconds(150), scheduler: RunLoop.main, latest: true)
            .sink { _ in
                // Reload from the store so we get the canonical newest-first
                // sort and the cap is honoured. The event payload itself
                // isn't merged into `events` because the throttle window may
                // have collapsed several events into one tick.
                reload(for: conversationID)
            }
    }

    private func isShadow(_ event: AgentEvent) -> Bool {
        guard let metadata = event.metadata, !metadata.isEmpty else { return false }
        return metadata.contains("\"shadow\":\"true\"") || metadata.contains("\"shadow\": \"true\"")
    }

    private func typeColor(_ type: AgentEventType) -> Color {
        switch type {
        case .toolCall, .toolResult: return accentGold
        case .apiCall: return .blue
        case .skillInvocation: return .purple
        case .permissionCheck: return .orange
        case .error: return .red
        case .userMessage: return .green
        default: return .secondary
        }
    }

    private func borderColor(for event: AgentEvent) -> Color {
        if event.outputStatus == false { return Color.red.opacity(0.3) }
        if isShadow(event) { return Color.gray.opacity(0.4) }
        return Color.secondary.opacity(0.15)
    }

    private func cap(_ s: String) -> String {
        if s.count <= Self.perRowCharCap { return s }
        return String(s.prefix(Self.perRowCharCap)) + "…"
    }

    private func timeString(_ date: Date) -> String {
        Self.rowTimeFormatter.string(from: date)
    }
}
