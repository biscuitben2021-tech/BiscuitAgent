import SwiftUI
import AppKit

/// Phase 4 UI for the egress log. Shows every outbound network event the
/// agent made this session (or across all sessions), with risk-level
/// badging, host/tool filtering, and JSON/CSV export.
///
/// Data flows from `EgressLog.shared.recent(...)`. The log is synchronous;
/// this view polls every 5s while visible so newly-recorded entries surface
/// without manual refresh.
struct EgressLogView: View {
    @EnvironmentObject var settingsStore: BiscuitsSettingsStore
    @State private var entries: [EgressEntry] = []
    @State private var selectedEntryID: UUID?
    @State private var filterText = ""
    @State private var riskFilter: RiskFilter = .all
    @State private var scopeFilter: ScopeFilter = .session
    @State private var refreshTick: Date = .now
    // BUG FIX (HIGH): scene-phase gating so the 10 s poll doesn't keep
    // hitting the egress log SQLite while Biscuits is occluded behind
    // another window or another Settings sheet.
    @Environment(\.scenePhase) private var scenePhase

    /// Slowed from 5 s to 10 s — egress events are not high-frequency, and
    /// the previous 5 s cadence drove a 500-row read + filter pass twice
    /// per ten seconds while the panel was mounted.
    private let pollTimer = Timer.publish(every: 10, on: .main, in: .common).autoconnect()
    private let accentGold = Color(hex: "#C89B3C")

    enum RiskFilter: String, CaseIterable, Identifiable {
        case all, elevated, tool, gateway, email, infrastructure
        var id: String { rawValue }
        var label: String { rawValue.capitalized }
    }

    enum ScopeFilter: String, CaseIterable, Identifiable {
        case session, allSessions
        var id: String { rawValue }
        var label: String {
            switch self {
            case .session: return "This session"
            case .allSessions: return "All sessions"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            filterBar
            Divider()
            if filteredEntries.isEmpty {
                emptyState
            } else {
                HSplitView {
                    entryList
                        .frame(minWidth: 360)
                    detailPane
                        .frame(minWidth: 280)
                }
            }
        }
        .frame(minWidth: 760, minHeight: 460)
        .task { refresh() }
        .onReceive(pollTimer) { _ in
            // BUG FIX (HIGH): skip the poll when the scene is not active.
            // SwiftUI's sheet stacks on macOS often retain hidden sheets, so
            // the publisher kept firing into a backgrounded view and rerunning
            // the 500-row read + filter pass every interval.
            guard scenePhase == .active else { return }
            refresh()
        }
        // BUG FIX (HIGH): explicit cancel of the autoconnected timer when
        // the view detaches. SwiftUI doesn't tear down `Timer.publish`
        // automatically, and on .sheet-stack dismissal the publisher would
        // otherwise outlive the view by the lifetime of its retain chain.
        .onDisappear {
            pollTimer.upstream.connect().cancel()
        }
    }

    // MARK: - Header

    @ViewBuilder
    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Network Activity")
                    .font(.title3.bold())
                Text(sessionSummary)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            if allowlistActive {
                Label("Allowlist on", systemImage: "lock.shield")
                    .font(.caption)
                    .foregroundColor(.green)
            } else {
                Label("Allowlist off", systemImage: "lock.open")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Button(action: exportJSON) {
                Image(systemName: "square.and.arrow.up")
            }
            .help("Export as JSON")
            .buttonStyle(.plain)
            .foregroundColor(.secondary)

            Button(action: exportCSV) {
                Image(systemName: "tablecells")
            }
            .help("Export as CSV")
            .buttonStyle(.plain)
            .foregroundColor(.secondary)

            Button(action: refresh) {
                Image(systemName: "arrow.clockwise")
            }
            .help("Refresh")
            .buttonStyle(.plain)
            .foregroundColor(.secondary)
        }
        .padding()
    }

    private var sessionSummary: String {
        let sessionEntries = entries.filter { $0.sessionID == EgressLog.shared.sessionID }
        let hosts = Set(sessionEntries.map(\.host)).filter { !$0.isEmpty }
        let elevated = sessionEntries.filter { $0.risk == .elevated }.count
        var parts = ["\(hosts.count) domain\(hosts.count == 1 ? "" : "s") this session",
                     "\(sessionEntries.count) request\(sessionEntries.count == 1 ? "" : "s")"]
        if elevated > 0 { parts.append("\(elevated) flagged") }
        return parts.joined(separator: " · ")
    }

    private var allowlistActive: Bool { DomainAllowlist.shared.isActive }

    // MARK: - Filter bar

    @ViewBuilder
    private var filterBar: some View {
        HStack(spacing: 10) {
            TextField("Filter by tool or host…", text: $filterText)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 260)

            Picker("", selection: $scopeFilter) {
                ForEach(ScopeFilter.allCases) { scope in
                    Text(scope.label).tag(scope)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 200)

            Picker("Risk", selection: $riskFilter) {
                ForEach(RiskFilter.allCases) { r in
                    Text(r.label).tag(r)
                }
            }
            .pickerStyle(.menu)
            .frame(maxWidth: 160)

            Spacer()

            Text("\(filteredEntries.count) of \(entries.count)")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    // MARK: - List

    @ViewBuilder
    private var entryList: some View {
        List(filteredEntries, id: \.id, selection: $selectedEntryID) { entry in
            entryRow(entry).tag(entry.id)
        }
        .listStyle(.inset)
    }

    @ViewBuilder
    private func entryRow(_ entry: EgressEntry) -> some View {
        HStack(spacing: 10) {
            Circle()
                .fill(color(for: entry.risk))
                .frame(width: 8, height: 8)

            riskBadge(entry.risk)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry.displayHost.isEmpty ? "(no host)" : entry.displayHost)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let code = entry.resultCode {
                        Text(String(code))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(statusColor(for: code))
                    } else if entry.errorMessage != nil {
                        Text("err")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(.red)
                    }
                }
                HStack(spacing: 6) {
                    Text(entry.tool)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    if let method = entry.method {
                        Text(method)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                    Text(relativeTime(entry.timestamp))
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
            }

            Spacer()

            if entry.risk == .elevated {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.caption)
                    .foregroundColor(.red)
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - Detail

    @ViewBuilder
    private var detailPane: some View {
        if let id = selectedEntryID, let entry = entries.first(where: { $0.id == id }) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    detailHeader(entry)
                    Divider()
                    detailRow("Tool", entry.tool, monospaced: true)
                    detailRow("Risk", entry.risk.rawValue, monospaced: false, color: color(for: entry.risk))
                    detailRow("Method", entry.method ?? "—")
                    detailRow("Scheme", entry.scheme.isEmpty ? "—" : entry.scheme)
                    detailRow("Host", entry.host.isEmpty ? "—" : entry.host, monospaced: true)
                    if let port = entry.port { detailRow("Port", String(port)) }
                    if let path = entry.path, !path.isEmpty {
                        detailRow("Path", path, monospaced: true)
                    }
                    if let code = entry.resultCode {
                        detailRow("Status", String(code), color: statusColor(for: code))
                    }
                    if let ms = entry.durationMs {
                        detailRow("Duration", String(format: "%.0fms", ms))
                    }
                    if let up = entry.bytesUp {
                        detailRow("Bytes sent", formatBytes(up))
                    }
                    if let down = entry.bytesDown {
                        detailRow("Bytes received", formatBytes(down))
                    }
                    if let cid = entry.conversationID {
                        detailRow("Conversation", cid, monospaced: true)
                    }
                    detailRow("Session", entry.sessionID, monospaced: true)
                    detailRow("Timestamp", absoluteTime(entry.timestamp))
                    if let err = entry.errorMessage, !err.isEmpty {
                        Divider()
                        Text("Error")
                            .font(.caption.bold())
                            .foregroundColor(.red)
                        // BUG FIX (anti-pattern #5): cap rendered error text;
                        // a runaway provider error can dump MBs into the field.
                        Text(capForRender(err))
                            .font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if entry.risk == .elevated {
                        Divider()
                        elevatedExplanation(entry)
                    }
                }
                .padding()
            }
        } else {
            VStack {
                Spacer()
                Text("Select a request to see details")
                    .foregroundColor(.secondary)
                Spacer()
            }
        }
    }

    @ViewBuilder
    private func detailHeader(_ entry: EgressEntry) -> some View {
        HStack {
            Text(entry.displayHost.isEmpty ? "(no host)" : entry.displayHost)
                .font(.system(size: 14, weight: .bold, design: .monospaced))
            Spacer()
            riskBadge(entry.risk)
        }
    }

    @ViewBuilder
    private func detailRow(_ label: String, _ value: String, monospaced: Bool = false, color: Color = .primary) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption.bold())
                .foregroundColor(.secondary)
                .frame(width: 100, alignment: .leading)
            Text(value)
                .font(monospaced ? .system(size: 12, design: .monospaced) : .system(size: 12))
                .foregroundColor(color)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func elevatedExplanation(_ entry: EgressEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Flagged destination", systemImage: "exclamationmark.shield.fill")
                .font(.caption.bold())
                .foregroundColor(.red)
            Text("\(entry.host) is not on your domain allowlist. Add it from Settings → Security to suppress future warnings and auto-approve sends to this destination.")
                .font(.caption)
                .foregroundColor(.secondary)
            Button("Add \(entry.host) to allowlist") {
                addHostToAllowlist(entry.host)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
    }

    // MARK: - Empty state

    @ViewBuilder
    private var emptyState: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "network")
                .font(.system(size: 36))
                .foregroundColor(.secondary)
            Text(entries.isEmpty
                 ? "No outbound traffic recorded yet"
                 : "No requests match the current filter")
                .foregroundColor(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Filtering

    private var filteredEntries: [EgressEntry] {
        var out = entries
        if scopeFilter == .session {
            let sid = EgressLog.shared.sessionID
            out = out.filter { $0.sessionID == sid }
        }
        if riskFilter != .all {
            let target = EgressRisk(rawValue: riskFilter.rawValue) ?? .unclassified
            out = out.filter { $0.risk == target }
        }
        if !filterText.isEmpty {
            let q = filterText.lowercased()
            out = out.filter {
                $0.host.lowercased().contains(q)
                    || $0.tool.lowercased().contains(q)
                    || ($0.path?.lowercased().contains(q) ?? false)
            }
        }
        return out
    }

    // MARK: - Data

    private func refresh() {
        entries = EgressLog.shared.recent(limit: 500)
        refreshTick = Date()
    }

    // MARK: - Export

    private func exportJSON() {
        guard !filteredEntries.isEmpty else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(filteredEntries) else { return }
        savePanel(suggestedName: "egress-log.json", data: data)
    }

    private func exportCSV() {
        guard !filteredEntries.isEmpty else { return }
        var lines: [String] = ["timestamp,session,conversation,scheme,host,port,method,path,tool,risk,status,duration_ms,bytes_up,bytes_down,error"]
        let fmt = ISO8601DateFormatter()
        for e in filteredEntries {
            var cells: [String] = []
            cells.append(fmt.string(from: e.timestamp))
            cells.append(e.sessionID)
            cells.append(e.conversationID ?? "")
            cells.append(e.scheme)
            cells.append(e.host)
            cells.append(e.port.map { String($0) } ?? "")
            cells.append(e.method ?? "")
            cells.append(redactForCSVExport(e.path ?? ""))
            cells.append(redactForCSVExport(e.tool))
            cells.append(e.risk.rawValue)
            cells.append(e.resultCode.map { String($0) } ?? "")
            cells.append(e.durationMs.map { String(Int($0)) } ?? "")
            cells.append(e.bytesUp.map { String($0) } ?? "")
            cells.append(e.bytesDown.map { String($0) } ?? "")
            let errRaw = redactForCSVExport(e.errorMessage ?? "")
            cells.append(errRaw.replacingOccurrences(of: "\n", with: " "))
            let row = cells.map { csvEscape($0) }.joined(separator: ",")
            lines.append(row)
        }
        let csv = lines.joined(separator: "\n")
        guard let data = csv.data(using: .utf8) else { return }
        savePanel(suggestedName: "egress-log.csv", data: data)
    }

    private func csvEscape(_ s: String) -> String {
        if s.contains(",") || s.contains("\"") || s.contains("\n") {
            let escaped = s.replacingOccurrences(of: "\"", with: "\"\"")
            return "\"\(escaped)\""
        }
        return s
    }

    private func redactForCSVExport(_ text: String) -> String {
        Redactor.scrubOrRedactSensitiveText(
            text,
            replacement: "[REDACTED — possible secret in egress export]"
        )
    }

    private func savePanel(suggestedName: String, data: Data) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedName
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            try? data.write(to: url)
        }
    }

    // MARK: - Allowlist edit

    private func addHostToAllowlist(_ host: String) {
        let normalized = host.lowercased()
        guard !normalized.isEmpty else { return }
        if !settingsStore.settings.domainAllowlist.contains(normalized) {
            settingsStore.settings.domainAllowlist.append(normalized)
            settingsStore.save()   // save() syncs DomainAllowlist.shared + SecurityPolicy
        }
        refresh()
    }

    // MARK: - Formatting helpers

    private func riskBadge(_ risk: EgressRisk) -> some View {
        let c: Color = color(for: risk)
        let bg: Color = c.opacity(0.2)
        return Text(risk.rawValue.uppercased())
            .font(.system(size: 9, weight: .bold))
            .foregroundColor(c)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 4).fill(bg))
    }

    private func color(for risk: EgressRisk) -> Color {
        switch risk {
        case .elevated:       return .red
        case .tool:           return .green
        case .gateway:        return .purple
        case .email:          return .orange
        case .mcp:            return accentGold
        case .llm:            return .blue
        case .infrastructure: return .gray
        case .unclassified:   return .gray
        }
    }

    private func statusColor(for code: Int) -> Color {
        switch code {
        case 200..<300: return .green
        case 300..<400: return .blue
        case 400..<500: return .orange
        case 500...:     return .red
        default:         return .secondary
        }
    }

    private func formatBytes(_ n: Int) -> String {
        if n < 1024 { return "\(n) B" }
        let kb = Double(n) / 1024
        if kb < 1024 { return String(format: "%.1f KB", kb) }
        let mb = kb / 1024
        return String(format: "%.2f MB", mb)
    }

    private func relativeTime(_ date: Date) -> String {
        let seconds = -date.timeIntervalSinceNow
        if seconds < 60 { return "just now" }
        if seconds < 3600 { return "\(Int(seconds / 60))m ago" }
        if seconds < 86400 { return "\(Int(seconds / 3600))h ago" }
        return "\(Int(seconds / 86400))d ago"
    }

    private func absoluteTime(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .medium
        return f.string(from: date)
    }

    /// the project guardrails anti-pattern #5: cap rendered text to keep TextKit from
    /// stalling on unbounded external strings. 32 KiB matches the codebase
    /// convention used elsewhere in audit panels.
    private func capForRender(_ s: String) -> String {
        let cap = 32_768
        if s.count <= cap { return s }
        return String(s.prefix(cap)) + "\n\n[Truncated — copy via export]"
    }
}
