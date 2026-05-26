import SwiftUI
import AppKit
import Combine

// MARK: - TraceView
//
// OpenTelemetry-style waterfall view of every event the agent emitted while
// processing a single assistant turn. Spans are sourced from `AgentEventStore`,
// filtered by conversationID + turnID (= the assistant message id), and
// rendered as horizontal bars whose horizontal position is proportional to
// wall-clock start time and whose width is proportional to duration.
//
// - Hovering a bar shows input/output bytes, token counts, cost, and error.
// - Clicking a bar dismisses the sheet and jumps the chat to the tool call
//   that produced the span.
// - The "Export OTLP" button writes the trace as OTLP-compatible JSON so it
//   can be opened in Jaeger or Tempo without modification.
//
// The view subscribes to `eventStore.eventPublisher` so spans appear live if
// the trace is opened mid-turn.

struct TraceView: View {
    let eventStore: AgentEventStore
    let conversationID: UUID
    /// The assistant message id that issued this turn. Events emitted while
    /// processing it carry this id in `messageID`.
    let turnID: UUID
    var chatVM: ChatViewModel?
    @Binding var isPresented: Bool

    @State private var spans: [TraceSpan] = []
    @State private var hoveredSpan: TraceSpan?
    @State private var selectedSpanID: String?
    @State private var subscription: AnyCancellable?

    private let accentGold = Color(hex: "#C89B3C")
    private let rowHeight: CGFloat = 26
    private let leftLabelWidth: CGFloat = 180
    private let minBarWidth: CGFloat = 4

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if spans.isEmpty {
                emptyState
            } else {
                content
            }
            Divider()
            footer
        }
        .frame(minWidth: 760, idealWidth: 920, minHeight: 480, idealHeight: 600)
        .background(Color(.windowBackgroundColor))
        .task { loadSpans() }
        .onAppear { subscribeIfNeeded() }
        .onDisappear { subscription?.cancel(); subscription = nil }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle().fill(accentGold.opacity(0.18)).frame(width: 26, height: 26)
                Image(systemName: "chart.bar.doc.horizontal")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(accentGold)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text("Turn Trace")
                    .font(.system(size: 14, weight: .semibold))
                Text(traceSummary)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
            Spacer()
            Button(action: exportOTLP) {
                Label("Export OTLP", systemImage: "square.and.arrow.up")
                    .font(.system(size: 11))
            }
            .help("Save the trace as OTLP-compatible JSON (opens in Jaeger / Tempo)")
            .disabled(spans.isEmpty)

            Button(action: { isPresented = false }) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .help("Close")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var traceSummary: String {
        guard !spans.isEmpty else { return "No spans recorded" }
        let totalMs = (timeWindow.upperBound.timeIntervalSince1970 - timeWindow.lowerBound.timeIntervalSince1970) * 1000
        let toolCount = spans.filter { $0.kind == .toolCall }.count
        let llmCount = spans.filter { $0.kind == .apiCall }.count
        let errCount = spans.filter { $0.success == false }.count
        var parts = ["\(spans.count) spans"]
        if toolCount > 0 { parts.append("\(toolCount) tools") }
        if llmCount > 0 { parts.append("\(llmCount) LLM") }
        if errCount > 0 { parts.append("\(errCount) errors") }
        parts.append(formatDuration(totalMs))
        return parts.joined(separator: " · ")
    }

    // MARK: - Empty State

    private var emptyState: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 32))
                .foregroundColor(.secondary)
            Text("No trace data for this turn")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(.secondary)
            Text("Spans appear here when the agent issues tool calls or LLM requests during a turn.")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Waterfall

    private var content: some View {
        HSplitView {
            waterfallPane
                .frame(minWidth: 480)
            detailPane
                .frame(minWidth: 220, idealWidth: 260)
        }
    }

    private var waterfallPane: some View {
        GeometryReader { geo in
            let chartWidth = max(geo.size.width - leftLabelWidth - 24, 100)
            ScrollView(.vertical, showsIndicators: true) {
                VStack(spacing: 2) {
                    timelineHeader(chartWidth: chartWidth)
                        .padding(.bottom, 4)
                    ForEach(spans) { span in
                        spanRow(span, chartWidth: chartWidth)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 12)
            }
        }
    }

    @ViewBuilder
    private func timelineHeader(chartWidth: CGFloat) -> some View {
        HStack(spacing: 6) {
            Color.clear.frame(width: leftLabelWidth, height: 14)
            ZStack(alignment: .topLeading) {
                Rectangle()
                    .fill(Color.secondary.opacity(0.12))
                    .frame(height: 1)
                    .frame(maxWidth: .infinity)
                    .frame(maxHeight: .infinity, alignment: .top)
                ForEach(0..<5) { i in
                    let frac = CGFloat(i) / 4
                    let label = formatDuration(Double(frac) * totalDurationMs)
                    VStack(alignment: .leading, spacing: 1) {
                        Rectangle()
                            .fill(Color.secondary.opacity(0.18))
                            .frame(width: 1, height: 6)
                        Text(label)
                            .font(.system(size: 8, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                    .offset(x: frac * chartWidth)
                }
            }
            .frame(width: chartWidth, height: 14, alignment: .topLeading)
        }
    }

    @ViewBuilder
    private func spanRow(_ span: TraceSpan, chartWidth: CGFloat) -> some View {
        let isHovered = hoveredSpan?.id == span.id
        let isSelected = selectedSpanID == span.id
        HStack(spacing: 6) {
            // Left: indented label with kind icon and name
            HStack(spacing: 4) {
                Color.clear.frame(width: CGFloat(span.depth) * 10)
                Image(systemName: span.kind.icon)
                    .font(.system(size: 9))
                    .foregroundColor(span.kind.color)
                    .frame(width: 12)
                Text(span.displayName)
                    .font(.system(size: 10, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundColor(.primary.opacity(0.85))
            }
            .frame(width: leftLabelWidth, alignment: .leading)

            // Right: the actual bar
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(Color.secondary.opacity(isHovered ? 0.10 : 0.05))
                    .frame(width: chartWidth, height: rowHeight)
                let geom = barGeometry(for: span, chartWidth: chartWidth)
                RoundedRectangle(cornerRadius: 3)
                    .fill(barFill(for: span))
                    .overlay(
                        RoundedRectangle(cornerRadius: 3)
                            .stroke(
                                isSelected ? accentGold : Color.clear,
                                lineWidth: 1.5
                            )
                    )
                    .frame(width: max(geom.width, minBarWidth), height: rowHeight - 8)
                    .offset(x: geom.offset, y: 0)
                    .overlay(alignment: .leading) {
                        if geom.width > 60 {
                            Text(formatDuration(span.durationMs))
                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                .foregroundColor(.white.opacity(0.95))
                                .padding(.leading, 6)
                                .offset(x: geom.offset)
                        }
                    }
            }
            .frame(width: chartWidth, height: rowHeight)
        }
        .frame(height: rowHeight)
        .contentShape(Rectangle())
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(isSelected ? accentGold.opacity(0.08) : Color.clear)
        )
        .onHover { inside in
            hoveredSpan = inside ? span : (hoveredSpan?.id == span.id ? nil : hoveredSpan)
        }
        .onTapGesture {
            selectedSpanID = span.id
            handleClick(span)
        }
    }

    private func barFill(for span: TraceSpan) -> LinearGradient {
        let base = span.success == false ? Color.red : span.kind.color
        return LinearGradient(
            gradient: Gradient(colors: [base.opacity(0.85), base.opacity(0.55)]),
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    private struct BarGeometry {
        let offset: CGFloat
        let width: CGFloat
    }

    private func barGeometry(for span: TraceSpan, chartWidth: CGFloat) -> BarGeometry {
        guard totalDurationMs > 0 else {
            return BarGeometry(offset: 0, width: minBarWidth)
        }
        let startMs = span.startTime.timeIntervalSince(timeWindow.lowerBound) * 1000
        let durMs = span.durationMs
        let offsetPct = max(0, min(1, startMs / totalDurationMs))
        let widthPct = max(0, min(1 - offsetPct, durMs / totalDurationMs))
        return BarGeometry(
            offset: CGFloat(offsetPct) * chartWidth,
            width: max(CGFloat(widthPct) * chartWidth, minBarWidth)
        )
    }

    // MARK: - Detail Pane

    private var detailPane: some View {
        let span = hoveredSpan ?? spans.first(where: { $0.id == selectedSpanID })
        return Group {
            if let span {
                spanDetails(span)
            } else {
                hintPane
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(14)
    }

    private var hintPane: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("DETAILS")
                .font(.system(size: 9, weight: .bold))
                .foregroundColor(.secondary)
            Text("Hover or click any bar to see input/output bytes, tokens, cost, and errors.")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
            Spacer()
        }
    }

    @ViewBuilder
    private func spanDetails(_ span: TraceSpan) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: span.kind.icon)
                    .foregroundColor(span.kind.color)
                Text(span.displayName)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            statusBadge(for: span)
            Divider()
            detailRow("Kind", span.kind.label)
            detailRow("Duration", formatDuration(span.durationMs))
            detailRow("Started", formatRelativeOffset(span.startTime))
            if let bytes = span.inputBytes {
                detailRow("Input", formatBytes(bytes))
            }
            if let bytes = span.outputBytes {
                detailRow("Output", formatBytes(bytes))
            }
            if let tokIn = span.inputTokens {
                detailRow("Input tokens", "\(tokIn)")
            }
            if let tokOut = span.outputTokens {
                detailRow("Output tokens", "\(tokOut)")
            }
            if let totalTok = span.totalTokens, span.inputTokens == nil && span.outputTokens == nil {
                detailRow("Tokens", "\(totalTok)")
            }
            if let cost = span.cost, cost > 0 {
                detailRow("Cost", String(format: "$%.5f", cost))
            }
            if let err = span.errorCode {
                detailRow("Error", err, valueColor: .red)
            }
            if span.depth > 0 {
                detailRow("Depth", "\(span.depth) (sub-agent)")
            }
            Spacer()
            if chatVM != nil, span.canJumpToChat {
                Button {
                    handleClick(span)
                } label: {
                    Label("Jump to chat", systemImage: "arrow.uturn.left")
                        .font(.system(size: 11))
                }
                .buttonStyle(.bordered)
            }
        }
    }

    @ViewBuilder
    private func detailRow(_ label: String, _ value: String, valueColor: Color = .primary) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label.uppercased())
                .font(.system(size: 9, weight: .bold))
                .foregroundColor(.secondary)
                .frame(width: 86, alignment: .leading)
            Text(value)
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(valueColor)
                .textSelection(.enabled)
            Spacer()
        }
    }

    private func statusBadge(for span: TraceSpan) -> some View {
        let label: String
        let color: Color
        switch span.success {
        case .none:
            label = "RUNNING"; color = .blue
        case .some(true):
            label = "OK"; color = .green
        case .some(false):
            label = "FAILED"; color = .red
        }
        return Text(label)
            .font(.system(size: 9, weight: .bold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.18)))
            .foregroundColor(color)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 8) {
            Text("Conversation")
                .font(.system(size: 9, weight: .bold))
                .foregroundColor(.secondary)
            Text(conversationID.uuidString.prefix(8) + "…")
                .font(.system(size: 9, design: .monospaced))
                .foregroundColor(.secondary)
            Text("·")
                .foregroundColor(.secondary)
            Text("Turn")
                .font(.system(size: 9, weight: .bold))
                .foregroundColor(.secondary)
            Text(turnID.uuidString.prefix(8) + "…")
                .font(.system(size: 9, design: .monospaced))
                .foregroundColor(.secondary)
            Spacer()
            Button(action: loadSpans) {
                Label("Reload", systemImage: "arrow.clockwise")
                    .font(.system(size: 10))
            }
            .buttonStyle(.borderless)
            .help("Re-query the event store")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    // MARK: - Time window

    private var timeWindow: ClosedRange<Date> {
        guard let first = spans.map(\.startTime).min(),
              let last = spans.map(\.endTime).max(),
              first <= last else {
            let now = Date()
            return now...now
        }
        // Pad the upper bound by 1ms so a single instantaneous span still has a visible width.
        return first...max(last, first.addingTimeInterval(0.001))
    }

    private var totalDurationMs: Double {
        max(timeWindow.upperBound.timeIntervalSince(timeWindow.lowerBound) * 1000, 1)
    }

    // MARK: - Loading

    private func loadSpans() {
        // Pull a generous window — the trace is per-turn so most queries return
        // a small handful of events. We over-fetch to be safe across types.
        let convStr = conversationID.uuidString
        let turnStr = turnID.uuidString
        let toolCalls = eventStore.query(type: .toolCall, limit: 500)
        let apiCalls = eventStore.query(type: .apiCall, limit: 500)
        let memoryAccesses = eventStore.query(type: .memoryAccess, limit: 500)
        let healing = eventStore.query(type: .healingEvent, limit: 500)
        let skills = eventStore.query(type: .skillInvocation, limit: 500)

        let all = (toolCalls + apiCalls + memoryAccesses + healing + skills)
            .filter { $0.conversationID == convStr && $0.messageID == turnStr }
        let parsed = all.compactMap(TraceSpan.init(event:))
        spans = parsed.sorted { $0.startTime < $1.startTime }
    }

    private func subscribeIfNeeded() {
        guard subscription == nil else { return }
        let convStr = conversationID.uuidString
        let turnStr = turnID.uuidString
        subscription = eventStore.eventPublisher
            .receive(on: RunLoop.main)
            .sink { event in
                guard event.conversationID == convStr,
                      event.messageID == turnStr,
                      let span = TraceSpan(event: event) else { return }
                if let idx = spans.firstIndex(where: { $0.id == span.id }) {
                    spans[idx] = span
                } else {
                    spans.append(span)
                    spans.sort { $0.startTime < $1.startTime }
                }
            }
    }

    // MARK: - Click

    private func handleClick(_ span: TraceSpan) {
        // Sub-agent spans link back to the parent message; everything else
        // jumps to the assistant message that issued this turn.
        chatVM?.jumpToMessage(conversationID: conversationID, messageID: turnID)
        isPresented = false
    }

    // MARK: - OTLP Export

    private func exportOTLP() {
        let payload = OTLPExporter.encode(
            spans: spans,
            conversationID: conversationID,
            turnID: turnID
        )
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "trace-\(turnID.uuidString.prefix(8)).json"
        panel.title = "Export OTLP Trace"
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try payload.write(to: url)
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }

    // MARK: - Formatters

    private func formatDuration(_ ms: Double) -> String {
        if ms < 1 { return "0ms" }
        if ms < 1000 { return "\(Int(ms))ms" }
        return String(format: "%.2fs", ms / 1000)
    }

    private func formatBytes(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024) }
        return String(format: "%.2f MB", Double(bytes) / (1024 * 1024))
    }

    private func formatRelativeOffset(_ date: Date) -> String {
        let offsetMs = date.timeIntervalSince(timeWindow.lowerBound) * 1000
        return "+\(formatDuration(offsetMs))"
    }
}

// MARK: - TraceSpan

/// View-model wrapper around an `AgentEvent` that exposes the fields the
/// waterfall chart needs. Most of the trace-specific fields are stashed in the
/// event's JSON `metadata` blob (`startEpochMs`, `endEpochMs`, `inputBytes`,
/// `outputBytes`, `depth`) by `AssistantService` at log time.
struct TraceSpan: Identifiable, Equatable {
    let id: String
    let kind: TraceSpanKind
    let displayName: String
    let toolName: String?
    let startTime: Date
    let endTime: Date
    let durationMs: Double
    let depth: Int
    let success: Bool?
    let errorCode: String?
    let inputBytes: Int?
    let outputBytes: Int?
    let inputTokens: Int?
    let outputTokens: Int?
    let totalTokens: Int?
    let cost: Double?
    let toolCallID: String?
    let provider: String?
    let model: String?

    /// All sources of truth for the chat-jump are anchored on the assistant
    /// message id, so any span recorded for this turn can jump.
    var canJumpToChat: Bool { true }

    init?(event: AgentEvent) {
        guard let kind = TraceSpanKind(eventType: event.type) else { return nil }
        let meta = TraceSpan.decodeMetadata(event.metadata)

        // Resolve start + end. Prefer the explicit epoch fields stamped by
        // AssistantService; fall back to (timestamp, timestamp - duration).
        let endTime: Date = {
            if let endStr = meta["endEpochMs"], let ms = Double(endStr) {
                return Date(timeIntervalSince1970: ms / 1000)
            }
            return event.timestamp
        }()
        let startTime: Date = {
            if let startStr = meta["startEpochMs"], let ms = Double(startStr) {
                return Date(timeIntervalSince1970: ms / 1000)
            }
            let dur = (event.durationMs ?? 0) / 1000
            return endTime.addingTimeInterval(-dur)
        }()
        let durationMs = event.durationMs ?? max(0, endTime.timeIntervalSince(startTime) * 1000)

        let depth: Int = {
            if let s = meta["depth"], let n = Int(s) { return n }
            return 0
        }()

        let displayName: String = {
            if let n = event.toolName, !n.isEmpty {
                if kind == .apiCall {
                    if let model = meta["model"] { return "llm: \(model)" }
                    return n
                }
                return n
            }
            return kind.label
        }()

        self.id = event.id
        self.kind = kind
        self.displayName = displayName
        self.toolName = event.toolName
        self.startTime = startTime
        self.endTime = endTime
        self.durationMs = durationMs
        self.depth = depth
        self.success = event.outputStatus
        self.errorCode = event.errorCode
        self.inputBytes = meta["inputBytes"].flatMap(Int.init)
        self.outputBytes = meta["outputBytes"].flatMap(Int.init)
        self.inputTokens = meta["inputTokens"].flatMap(Int.init)
        self.outputTokens = meta["outputTokens"].flatMap(Int.init)
        self.totalTokens = event.tokensUsed
        self.cost = event.cost
        self.toolCallID = meta["toolCallID"]
        self.provider = meta["provider"]
        self.model = meta["model"]
    }

    private static func decodeMetadata(_ json: String?) -> [String: String] {
        guard let json,
              let data = json.data(using: .utf8),
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return dict
    }
}

// MARK: - TraceSpanKind

enum TraceSpanKind: Equatable {
    case toolCall
    case apiCall
    case memoryAccess
    case healingEvent
    case skillInvocation
    case subAgentSpawn

    init?(eventType: AgentEventType) {
        switch eventType {
        case .toolCall: self = .toolCall
        case .apiCall: self = .apiCall
        case .memoryAccess: self = .memoryAccess
        case .healingEvent: self = .healingEvent
        case .skillInvocation: self = .skillInvocation
        default: return nil
        }
    }

    var label: String {
        switch self {
        case .toolCall: return "Tool Call"
        case .apiCall: return "LLM Request"
        case .memoryAccess: return "Memory"
        case .healingEvent: return "Self-Heal"
        case .skillInvocation: return "Skill"
        case .subAgentSpawn: return "Sub-Agent"
        }
    }

    var icon: String {
        switch self {
        case .toolCall: return "wrench.and.screwdriver.fill"
        case .apiCall: return "brain.head.profile"
        case .memoryAccess: return "brain"
        case .healingEvent: return "bandage.fill"
        case .skillInvocation: return "sparkles"
        case .subAgentSpawn: return "rectangle.stack.badge.play"
        }
    }

    var color: Color {
        switch self {
        case .toolCall: return Color(hex: "#C89B3C")
        case .apiCall: return .cyan
        case .memoryAccess: return .pink
        case .healingEvent: return .orange
        case .skillInvocation: return .purple
        case .subAgentSpawn: return .indigo
        }
    }
}

// MARK: - OTLP Exporter
//
// Encodes the in-memory `TraceSpan` list as OTLP/JSON (the wire format Jaeger
// and Tempo accept directly). Schema reference:
// https://github.com/open-telemetry/opentelemetry-proto/blob/main/opentelemetry/proto/trace/v1/trace.proto

enum OTLPExporter {
    static func encode(spans: [TraceSpan], conversationID: UUID, turnID: UUID) -> Data {
        // OTLP requires a 16-byte trace id and 8-byte span ids encoded as hex strings.
        // We derive the trace id from the conversation+turn so re-exporting the same
        // turn always produces the same trace id (handy when re-loading in Jaeger).
        let traceIDHex = traceIDHex(conversationID: conversationID, turnID: turnID)

        let spanObjects: [[String: Any]] = spans.map { span in
            let startNs = UInt64(span.startTime.timeIntervalSince1970 * 1_000_000_000)
            let endNs = UInt64(max(span.endTime.timeIntervalSince1970, span.startTime.timeIntervalSince1970 + 0.001) * 1_000_000_000)
            var attrs: [[String: Any]] = [
                attr("biscuits.span.kind", string: span.kind.label),
                attr("biscuits.depth", int: span.depth)
            ]
            if let n = span.toolName { attrs.append(attr("tool.name", string: n)) }
            if let b = span.inputBytes { attrs.append(attr("input.bytes", int: b)) }
            if let b = span.outputBytes { attrs.append(attr("output.bytes", int: b)) }
            if let t = span.inputTokens { attrs.append(attr("tokens.input", int: t)) }
            if let t = span.outputTokens { attrs.append(attr("tokens.output", int: t)) }
            if let t = span.totalTokens { attrs.append(attr("tokens.total", int: t)) }
            if let c = span.cost { attrs.append(attr("cost.usd", double: c)) }
            if let p = span.provider { attrs.append(attr("llm.provider", string: p)) }
            if let m = span.model { attrs.append(attr("llm.model", string: m)) }
            if let id = span.toolCallID { attrs.append(attr("tool.call.id", string: id)) }
            if let e = span.errorCode { attrs.append(attr("error.code", string: e)) }

            let statusCode: Int
            switch span.success {
            case .some(true): statusCode = 1   // STATUS_CODE_OK
            case .some(false): statusCode = 2  // STATUS_CODE_ERROR
            case .none: statusCode = 0          // STATUS_CODE_UNSET
            }
            var status: [String: Any] = ["code": statusCode]
            if let e = span.errorCode { status["message"] = e }

            return [
                "traceId": traceIDHex,
                "spanId": spanIDHex(span.id),
                "name": span.displayName,
                "kind": 1, // SPAN_KIND_INTERNAL
                "startTimeUnixNano": "\(startNs)",
                "endTimeUnixNano": "\(endNs)",
                "attributes": attrs,
                "status": status
            ]
        }

        let envelope: [String: Any] = [
            "resourceSpans": [[
                "resource": [
                    "attributes": [
                        attr("service.name", string: "biscuits-agent"),
                        attr("biscuits.conversation.id", string: conversationID.uuidString),
                        attr("biscuits.turn.id", string: turnID.uuidString)
                    ]
                ],
                "scopeSpans": [[
                    "scope": ["name": "biscuits.agent.trace", "version": "1.0.0"],
                    "spans": spanObjects
                ]]
            ]]
        ]

        return (try? JSONSerialization.data(
            withJSONObject: envelope,
            options: [.prettyPrinted, .sortedKeys]
        )) ?? Data()
    }

    // MARK: Attribute helpers (OTLP attribute key/value JSON shape)

    private static func attr(_ key: String, string value: String) -> [String: Any] {
        ["key": key, "value": ["stringValue": value]]
    }
    private static func attr(_ key: String, int value: Int) -> [String: Any] {
        ["key": key, "value": ["intValue": "\(value)"]]
    }
    private static func attr(_ key: String, double value: Double) -> [String: Any] {
        ["key": key, "value": ["doubleValue": value]]
    }

    // MARK: ID helpers

    /// 16-byte trace id derived from the conversation + turn UUID, encoded as 32 hex chars.
    private static func traceIDHex(conversationID: UUID, turnID: UUID) -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let cb = withUnsafeBytes(of: conversationID.uuid) { Array($0) }
        let tb = withUnsafeBytes(of: turnID.uuid) { Array($0) }
        for i in 0..<16 { bytes[i] = cb[i] ^ tb[i] }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// 8-byte span id derived from the event id (a UUID string). Stable across exports.
    ///
    /// BUG FIX (MEDIUM): the previous implementation took the FIRST 8 bytes
    /// of the 16-byte UUID. RFC 4122 v1 UUIDs share a timestamp prefix,
    /// and v4 UUIDs fix several version/variant bits in the same region,
    /// so two distinct event IDs recorded close together produced identical
    /// prefixes — Jaeger/Tempo treat duplicate span IDs as malformed and
    /// either drop or merge spans. Hash all 16 bytes via the same FNV-1a
    /// fold the fallback path uses, so every byte of the UUID contributes
    /// to the truncated id.
    private static func spanIDHex(_ eventID: String) -> String {
        if let uuid = UUID(uuidString: eventID) {
            let bytes = withUnsafeBytes(of: uuid.uuid) { Array($0) }
            var hash: UInt64 = 1469598103934665603
            for byte in bytes {
                hash ^= UInt64(byte)
                hash = hash &* 1099511628211
            }
            return String(format: "%016x", hash)
        }
        // Fall back to a hash of the raw id for non-UUID event ids.
        var hash: UInt64 = 1469598103934665603
        for byte in eventID.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return String(format: "%016x", hash)
    }
}
