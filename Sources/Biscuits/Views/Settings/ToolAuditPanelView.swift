import SwiftUI

/// Tool execution audit panel. Shows every tool call with name, args, risk level,
/// success/failure, duration, raw error details, and retry capability.
struct ToolAuditPanelView: View {
    let eventStore: AgentEventStore
    /// Optional chat view-model. When supplied, the panel exposes a second
    /// tab that surfaces the per-conversation timeline for the active
    /// conversation. Without it, only the global "all calls" view is shown.
    var chatVM: ChatViewModel?
    @State private var events: [AgentEvent] = []
    @State private var selectedEventID: String?
    @State private var filterText = ""
    @State private var filterStatus: StatusFilter = .all
    @State private var isLoading = false
    /// Aggregate prompt-cache statistics over the last 100 LLM turns. Refreshed
    /// alongside `events` so the row stays in sync with the rest of the panel.
    @State private var cacheStats: CacheHitStats = .empty
    @State private var selectedTab: AuditTab = .allCalls

    enum StatusFilter: String, CaseIterable { case all, success, failed }
    enum AuditTab: String, CaseIterable, Identifiable {
        case allCalls = "All Calls"
        case timeline = "Conversation Timeline"
        var id: String { rawValue }
    }

    /// Simple in-memory aggregate of the last N `.apiCall` events. Mirrors the
    /// breakdown stored in `AgentEvent.metadata` by AssistantService.
    struct CacheHitStats: Equatable {
        var sampleCount: Int
        var totalInputTokens: Int        // Anthropic input_tokens / OpenAI prompt_tokens
        var totalCacheCreationTokens: Int
        var totalCacheReadTokens: Int

        static let empty = CacheHitStats(sampleCount: 0, totalInputTokens: 0,
                                          totalCacheCreationTokens: 0, totalCacheReadTokens: 0)

        /// Cache reads divided by total input-side tokens (read + write + uncached).
        /// Returns 0 when there are no samples or no input tokens billed yet.
        var hitRate: Double {
            let denom = totalInputTokens + totalCacheCreationTokens + totalCacheReadTokens
            guard denom > 0 else { return 0 }
            return Double(totalCacheReadTokens) / Double(denom)
        }

        /// Tokens we *would* have paid full-price for, but were served from cache.
        var savedTokens: Int { totalCacheReadTokens }
    }

    private let accentGold = Color(hex: "#C89B3C")

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text("Tool Audit Log")
                    .font(.title3.bold())
                Spacer()
                Button(action: refresh) {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .foregroundColor(.secondary)
            }
            .padding()

            // Tab picker — only shown when chatVM is available so the
            // single-tab default (no chat context) keeps its previous look.
            if chatVM != nil {
                Picker("View", selection: $selectedTab) {
                    ForEach(AuditTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.bottom, 8)
            }

            switch selectedTab {
            case .allCalls:
                allCallsView
            case .timeline:
                ConversationAuditTimelineView(
                    eventStore: eventStore,
                    conversationID: chatVM?.activeConversation?.id.uuidString
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 640, minHeight: 400)
        .task { refresh() }
    }

    @ViewBuilder
    private var allCallsView: some View {
        VStack(spacing: 0) {
            // Prompt cache stats — aggregate of the last 100 LLM turns
            cacheHitRateRow
                .padding(.horizontal)
                .padding(.bottom, 8)

            // Filters
            HStack(spacing: 8) {
                TextField("Filter by tool name...", text: $filterText)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 200)

                Picker("Status", selection: $filterStatus) {
                    ForEach(StatusFilter.allCases, id: \.self) { f in
                        Text(f.rawValue.capitalized).tag(f)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 200)

                Spacer()

                if !events.isEmpty {
                    Text("\(filteredEvents.count) calls")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal)
            .padding(.bottom, 8)

            Divider()

            // Event list
            if filteredEvents.isEmpty {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "hammer")
                        .font(.system(size: 32))
                        .foregroundColor(.secondary)
                    Text(events.isEmpty ? "No tool calls recorded yet" : "No matching calls")
                        .foregroundColor(.secondary)
                    Spacer()
                }
            } else {
                HSplitView {
                    // List
                    List(filteredEvents, id: \.id, selection: $selectedEventID) { event in
                        eventRow(event)
                            .tag(event.id)
                    }
                    .listStyle(.inset)
                    .frame(minWidth: 300)

                    // Detail
                    if let eventID = selectedEventID,
                       let event = events.first(where: { $0.id == eventID }) {
                        eventDetail(event)
                            .frame(minWidth: 280)
                    } else {
                        VStack {
                            Spacer()
                            Text("Select a tool call to see details")
                                .foregroundColor(.secondary)
                            Spacer()
                        }
                        .frame(minWidth: 280)
                    }
                }
            }
        }
    }

    // MARK: - Event Row

    @ViewBuilder
    private func eventRow(_ event: AgentEvent) -> some View {
        HStack(spacing: 8) {
            // Status indicator
            Circle()
                .fill(event.outputStatus == true ? Color.green : Color.red)
                .frame(width: 8, height: 8)

            // Risk badge
            riskBadge(for: event.toolName ?? "unknown")

            VStack(alignment: .leading, spacing: 2) {
                Text(event.toolName ?? "unknown")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .lineLimit(1)

                HStack(spacing: 6) {
                    if let ms = event.durationMs {
                        Text("\(Int(ms))ms")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                    }
                    Text(relativeTime(event.timestamp))
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
            }

            Spacer()

            if event.outputStatus != true {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundColor(.red)
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - Event Detail

    @ViewBuilder
    private func eventDetail(_ event: AgentEvent) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                // Tool name
                HStack {
                    Text(event.toolName ?? "unknown")
                        .font(.system(size: 14, weight: .bold, design: .monospaced))
                    Spacer()
                    riskBadge(for: event.toolName ?? "unknown")
                }

                // Status
                HStack(spacing: 6) {
                    Circle()
                        .fill(event.outputStatus == true ? Color.green : Color.red)
                        .frame(width: 10, height: 10)
                    Text(event.outputStatus == true ? "Success" : "Failed")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(event.outputStatus == true ? .green : .red)
                }

                Divider()

                // Timing
                detailField("Timestamp", value: formatDate(event.timestamp))
                if let ms = event.durationMs {
                    detailField("Duration", value: "\(Int(ms))ms")
                }

                // Error
                if let error = event.errorCode {
                    Divider()
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Error")
                            .font(.caption)
                            .foregroundColor(.red)
                            .textCase(.uppercase)
                        Text(error)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.red)
                            .padding(6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.red.opacity(0.08))
                            .cornerRadius(4)
                    }
                }

                // Metadata
                if let metadata = event.metadata, !metadata.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Metadata")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .textCase(.uppercase)
                        // BUG FIX (anti-pattern #5): cap metadata. Tool-call
                        // metadata blobs can carry full result payloads — KBs
                        // to MBs — and TextKit stalls on the layout pass.
                        Text(capForRender(metadata))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.secondary)
                            .padding(6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(nsColor: .controlBackgroundColor))
                            .cornerRadius(4)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Divider()

                // Actions
                HStack(spacing: 8) {
                    Button("Copy Details") {
                        let text = """
                        Tool: \(event.toolName ?? "unknown")
                        Status: \(event.outputStatus == true ? "Success" : "Failed")
                        Duration: \(event.durationMs.map { "\(Int($0))ms" } ?? "N/A")
                        Time: \(formatDate(event.timestamp))
                        Error: \(event.errorCode ?? "None")
                        Metadata: \(event.metadata ?? "None")
                        """
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    }
                    .buttonStyle(.bordered)
                    .font(.caption)
                }

                Spacer()
            }
            .padding()
        }
    }

    // MARK: - Risk Level

    enum RiskLevel: String {
        case read, write, execute

        var color: Color {
            switch self {
            case .read: return .green
            case .write: return .orange
            case .execute: return .red
            }
        }
    }

    @ViewBuilder
    private func riskBadge(for toolName: String) -> some View {
        let risk = riskLevel(for: toolName)
        Text(risk.rawValue.uppercased())
            .font(.system(size: 9, weight: .bold))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(risk.color.opacity(0.2)))
            .foregroundColor(risk.color)
    }

    private func riskLevel(for toolName: String) -> RiskLevel {
        let name = toolName.lowercased()
        // Execute risk
        if name.contains("terminal") || name.contains("exec") || name.contains("run")
            || name.contains("install") || name.contains("delete") || name.contains("destroy") {
            return .execute
        }
        // Write risk
        if name.contains("write") || name.contains("create") || name.contains("update")
            || name.contains("send") || name.contains("save") || name.contains("edit")
            || name.contains("move") || name.contains("rename") || name.contains("upload") {
            return .write
        }
        // Default: read
        return .read
    }

    // MARK: - Helpers

    private var filteredEvents: [AgentEvent] {
        events.filter { event in
            let matchesText = filterText.isEmpty ||
                (event.toolName?.localizedCaseInsensitiveContains(filterText) == true)
            let matchesStatus: Bool
            switch filterStatus {
            case .all: matchesStatus = true
            case .success: matchesStatus = event.outputStatus == true
            case .failed: matchesStatus = event.outputStatus != true
            }
            return matchesText && matchesStatus
        }
    }

    private func refresh() {
        let results = eventStore.query(type: .toolCall, limit: 500)
        events = results.sorted { $0.timestamp > $1.timestamp }
        cacheStats = computeCacheStats()
    }

    /// Aggregate the most recent 100 `apiCall` events into a single hit-rate
    /// summary. We parse the JSON metadata blob written by AssistantService —
    /// extending AgentEvent with first-class cache columns would require a
    /// migration, and the metadata field is already there for exactly this.
    private func computeCacheStats() -> CacheHitStats {
        let apiEvents = eventStore.query(type: .apiCall, limit: 100)
        var stats = CacheHitStats.empty
        let decoder = JSONDecoder()
        for event in apiEvents {
            guard let metaJSON = event.metadata,
                  let data = metaJSON.data(using: .utf8),
                  let dict = try? decoder.decode([String: String].self, from: data)
            else { continue }
            stats.sampleCount += 1
            stats.totalInputTokens += Int(dict["inputTokens"] ?? "0") ?? 0
            stats.totalCacheCreationTokens += Int(dict["cacheCreationTokens"] ?? "0") ?? 0
            stats.totalCacheReadTokens += Int(dict["cacheReadTokens"] ?? "0") ?? 0
        }
        return stats
    }

    /// Aggregate row showing the prompt-cache hit rate over the recent window.
    /// Empty state shows "—" so users can tell the panel is wired up but quiet.
    @ViewBuilder
    private var cacheHitRateRow: some View {
        let stats = cacheStats
        let hitPct = Int((stats.hitRate * 100).rounded())
        let hitColor: Color = {
            if stats.sampleCount == 0 { return .secondary }
            if stats.hitRate >= 0.5 { return .green }
            if stats.hitRate >= 0.2 { return accentGold }
            return .secondary
        }()

        HStack(spacing: 12) {
            Image(systemName: "bolt.horizontal.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(accentGold)

            VStack(alignment: .leading, spacing: 1) {
                Text("Cache hit rate")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.secondary)
                    .textCase(.uppercase)
                Text("Last \(stats.sampleCount) LLM turn\(stats.sampleCount == 1 ? "" : "s")")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 1) {
                Text(stats.sampleCount == 0 ? "—" : "\(hitPct)%")
                    .font(.system(size: 18, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundColor(hitColor)
                if stats.savedTokens > 0 {
                    Text("\(formatTokens(stats.savedTokens)) tok served from cache")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(accentGold.opacity(0.25), lineWidth: 0.5)
        )
    }

    /// the project guardrails anti-pattern #5: cap external strings so TextKit doesn't stall
    /// on multi-MB tool-result metadata blobs.
    private func capForRender(_ s: String) -> String {
        let cap = 32_768
        if s.count <= cap { return s }
        return String(s.prefix(cap)) + "\n\n[Truncated — Copy Details for full]"
    }

    private func formatTokens(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fk", Double(n) / 1_000) }
        return "\(n)"
    }

    @ViewBuilder
    private func detailField(_ label: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundColor(.secondary)
                .frame(width: 70, alignment: .trailing)
            Text(value)
                .font(.system(size: 12))
        }
    }

    private func formatDate(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateStyle = .short; f.timeStyle = .medium
        return f.string(from: date)
    }

    private func relativeTime(_ date: Date) -> String {
        let seconds = -date.timeIntervalSinceNow
        if seconds < 60 { return "just now" }
        if seconds < 3600 { return "\(Int(seconds / 60))m ago" }
        if seconds < 86400 { return "\(Int(seconds / 3600))h ago" }
        return "\(Int(seconds / 86400))d ago"
    }
}
