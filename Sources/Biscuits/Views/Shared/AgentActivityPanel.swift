import SwiftUI
import Combine

/// Slide-out panel anchored to the right side of `ContentView` that shows the
/// agent's tool execution stream in real time. Subscribes to `AgentEventStore`'s
/// Combine publisher so each new tool call appears immediately, without polling.
///
/// Clicking an event jumps the chat view to the assistant message that triggered
/// it via `ChatViewModel.jumpToMessage(...)`.
///
/// When a `FastModeRunner` is provided AND it has an active run, the panel also
/// renders `FastModeProgressView` at the top so the user can see per-agent
/// progress for Fast Mode runs without having to switch to the chat thread.
struct AgentActivityPanel: View {
    let eventStore: AgentEventStore
    @ObservedObject var chatVM: ChatViewModel
    @Binding var isVisible: Bool
    /// Optional Fast Mode runner. When set and `runner.activeRun != nil`,
    /// the panel renders `FastModeProgressView` (in non-compact mode) at
    /// the top above the activity event list. Nil = no fast-mode progress
    /// in this panel (test / gateway-only construction paths).
    var fastModeRunner: FastModeRunner? = nil

    @State private var events: [AgentEvent] = []
    @State private var selectedEventID: String?
    @State private var nowTick: Date = Date()
    // BUG FIX (HIGH): pause the relative-time refresh when Biscuits is in
    // the background. The previous timer ticked every 1 s for the lifetime
    // of the panel regardless of scene phase, contributing to anti-pattern
    // #4-class invalidations even when no event was newly added and the
    // window was occluded.
    @Environment(\.scenePhase) private var scenePhase

    /// Drives a relative-time refresh so "5s ago" doesn't go stale. Slowed
    /// to 10 s because the visible label is already coarse-grained
    /// (`5s ago` / `1m ago` / `2h ago`); ticking faster than the smallest
    /// step it can change at is wasted main-actor work. The timer is only
    /// mounted while the scene is active and at least one event exists —
    /// an empty panel has no timestamps to refresh.
    private let timeTimer = Timer.publish(every: 10, on: .main, in: .common).autoconnect()

    private let accentGold = Color(hex: "#C89B3C")
    private let maxEvents = 200

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            // Fast Mode progress (workspace panel rendering, non-compact).
            // Sits above the standard event list so an in-flight team is
            // immediately visible. The wrapper observes the runner directly
            // because `fastModeRunner` here is plain optional storage that
            // SwiftUI doesn't track; the wrapper provides the @ObservedObject
            // binding. When `runner.activeRun` is nil the wrapper renders
            // empty body — no Divider, no padding, no layout disturbance.
            if let runner = fastModeRunner {
                FastModeProgressWorkspace(runner: runner)
            }
            if events.isEmpty {
                emptyState
            } else {
                eventList
            }
        }
        // BUG FIX: explicit maxHeight: .infinity so the panel fills the host
        // container vertically when embedded (the empty-state Spacers depend on
        // the parent having a definite height to center against). The width:
        // overload of .frame() does not accept maxHeight, so we use the
        // min/ideal/max variant which does.
        .frame(minWidth: 340, idealWidth: 340, maxWidth: 340, maxHeight: .infinity)
        .background(.ultraThinMaterial)
        .overlay(
            Rectangle()
                .frame(width: 0.5)
                .foregroundColor(Color.black.opacity(0.18)),
            alignment: .leading
        )
        .task { loadInitial() }
        .onReceive(eventStore.eventPublisher.receive(on: RunLoop.main)) { event in
            handleNewEvent(event)
        }
        .onReceive(timeTimer) { now in
            // BUG FIX (HIGH): skip the tick when the scene is occluded or
            // when there are no events whose displayed relative-time would
            // change anyway. Avoids invalidating the panel tree for nothing.
            guard scenePhase == .active, !events.isEmpty else { return }
            nowTick = now
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 8) {
            ZStack {
                Circle()
                    .fill(accentGold.opacity(0.18))
                    .frame(width: 22, height: 22)
                Image(systemName: "bolt.horizontal.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(accentGold)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text("Agent Activity")
                    .font(.system(size: 13, weight: .semibold))
                Text("\(events.count) call\(events.count == 1 ? "" : "s")")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
            Spacer()
            Button(action: { events.removeAll(); selectedEventID = nil }) {
                Image(systemName: "trash")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .help("Clear activity (does not delete from audit log)")

            Button(action: { isVisible = false }) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .help("Close panel")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: - Empty State

    private var emptyState: some View {
        // BUG FIX: anti-pattern #7 — Spacers inside a VStack that isn't told to
        // fill its parent collapse to zero height. Without
        // `.frame(maxWidth: .infinity, maxHeight: .infinity)` the empty-state
        // content clusters at the top of the panel instead of centering.
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "wand.and.stars")
                .font(.system(size: 26))
                .foregroundColor(.secondary)
            Text("Waiting for tool calls…")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
            Text("Tools fired by the agent will stream here in real time.")
                .font(.system(size: 10))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Event List

    private var eventList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(events, id: \.id) { event in
                        eventRow(event)
                            .id(event.id)
                            .onTapGesture { handleClick(event) }
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(selectedEventID == event.id ? accentGold.opacity(0.12) : Color.clear)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 6))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
            .onChange(of: events.first?.id) { newestID in
                // Auto-scroll to newest unless the user has explicitly selected something else.
                if let newestID, selectedEventID == nil {
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo(newestID, anchor: .top)
                    }
                }
            }
        }
    }

    // MARK: - Event Row

    @ViewBuilder
    private func eventRow(_ event: AgentEvent) -> some View {
        let info = ToolDisplayInfo.from(event)
        HStack(alignment: .top, spacing: 8) {
            // Status / running spinner
            statusIndicator(event)
                .frame(width: 14, alignment: .center)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Image(systemName: info.icon)
                        .font(.system(size: 10))
                        .foregroundColor(info.color)
                    Text(event.toolName ?? "(unknown)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                    riskBadge(for: event.toolName ?? "")
                }
                HStack(spacing: 6) {
                    if let ms = event.durationMs {
                        Text(formatDuration(ms))
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                    Text("·")
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                    Text(relativeTime(event.timestamp))
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                    if event.errorCode != nil {
                        Text("·")
                            .font(.system(size: 9))
                            .foregroundColor(.secondary)
                        Text(event.errorCode ?? "ERROR")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundColor(.red)
                            .lineLimit(1)
                    }
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
    }

    @ViewBuilder
    private func statusIndicator(_ event: AgentEvent) -> some View {
        if event.outputStatus == nil {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.6)
        } else if event.outputStatus == true {
            Circle()
                .fill(Color.green)
                .frame(width: 7, height: 7)
        } else {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 9))
                .foregroundColor(.red)
        }
    }

    // MARK: - Risk Badge (mirrors ToolAuditPanelView styling)

    @ViewBuilder
    private func riskBadge(for toolName: String) -> some View {
        let risk = riskLevel(for: toolName)
        Text(risk.label)
            .font(.system(size: 8, weight: .bold))
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(Capsule().fill(risk.color.opacity(0.18)))
            .foregroundColor(risk.color)
    }

    private enum Risk {
        case read, write, execute
        var label: String {
            switch self {
            case .read: return "READ"
            case .write: return "WRITE"
            case .execute: return "EXEC"
            }
        }
        var color: Color {
            switch self {
            case .read: return .green
            case .write: return .orange
            case .execute: return .red
            }
        }
    }

    private func riskLevel(for toolName: String) -> Risk {
        let name = toolName.lowercased()
        if name.contains("terminal") || name.contains("exec") || name.contains("run")
            || name.contains("install") || name.contains("delete") || name.contains("destroy") {
            return .execute
        }
        if name.contains("write") || name.contains("create") || name.contains("update")
            || name.contains("send") || name.contains("save") || name.contains("edit")
            || name.contains("move") || name.contains("rename") || name.contains("upload") {
            return .write
        }
        return .read
    }

    // MARK: - Loading & Subscription

    private func loadInitial() {
        let recent = eventStore.query(type: .toolCall, limit: maxEvents)
        events = recent.sorted { $0.timestamp > $1.timestamp }
    }

    private func handleNewEvent(_ event: AgentEvent) {
        // Only stream tool calls into the panel.
        guard event.type == .toolCall else { return }
        events.insert(event, at: 0)
        if events.count > maxEvents {
            events = Array(events.prefix(maxEvents))
        }
    }

    // MARK: - Click Handler

    private func handleClick(_ event: AgentEvent) {
        selectedEventID = event.id
        guard let convStr = event.conversationID,
              let convID = UUID(uuidString: convStr),
              let msgStr = event.messageID,
              let msgID = UUID(uuidString: msgStr) else {
            return
        }
        chatVM.jumpToMessage(conversationID: convID, messageID: msgID)
    }

    // MARK: - Formatters

    private func formatDuration(_ ms: Double) -> String {
        if ms < 1000 { return "\(Int(ms))ms" }
        return String(format: "%.1fs", ms / 1000)
    }

    private func relativeTime(_ date: Date) -> String {
        let seconds = nowTick.timeIntervalSince(date)
        if seconds < 1 { return "now" }
        if seconds < 60 { return "\(Int(seconds))s ago" }
        if seconds < 3600 { return "\(Int(seconds / 60))m ago" }
        if seconds < 86400 { return "\(Int(seconds / 3600))h ago" }
        return "\(Int(seconds / 86400))d ago"
    }
}

// MARK: - Tool Display Info

/// Maps a tool name to a display icon + accent color, mirroring the
/// chat-row tool-call badge logic.
private struct ToolDisplayInfo {
    let icon: String
    let color: Color

    static func from(_ event: AgentEvent) -> ToolDisplayInfo {
        let name = (event.toolName ?? "").lowercased()
        if name.hasPrefix("files_") {
            return .init(icon: "folder", color: .blue)
        }
        if name.hasPrefix("browser_") || name.contains("web_search") {
            return .init(icon: "globe", color: .cyan)
        }
        if name.hasPrefix("notes_") {
            return .init(icon: "note.text", color: .yellow)
        }
        if name.hasPrefix("code_") || name.hasPrefix("ide_") {
            return .init(icon: "chevron.left.forwardslash.chevron.right", color: .purple)
        }
        if name.hasPrefix("terminal_") {
            return .init(icon: "terminal", color: .orange)
        }
        if name.hasPrefix("email_") || name.hasPrefix("mcp__email") {
            return .init(icon: "envelope", color: .blue)
        }
        if name.hasPrefix("calendar_") {
            return .init(icon: "calendar", color: .red)
        }
        if name.hasPrefix("mcp__") {
            return .init(icon: "puzzlepiece.extension", color: .indigo)
        }
        if name.hasPrefix("custom__") {
            return .init(icon: "wrench.and.screwdriver", color: .teal)
        }
        if name.hasPrefix("memory") || name.contains("memory") {
            return .init(icon: "brain", color: .pink)
        }
        if name.hasPrefix("preview_") || name.contains("image") {
            return .init(icon: "eye", color: .mint)
        }
        return .init(icon: "wrench", color: .gray)
    }
}
