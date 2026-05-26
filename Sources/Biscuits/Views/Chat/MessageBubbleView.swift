import SwiftUI
import Combine

struct MessageBubbleView: View {
    let message: AssistantMessage
    /// Optional event store. When provided, `task` tool calls render an
    /// expandable subtree showing the sub-agent's intermediate tool calls.
    /// Plain chat (no agent infra) still renders by passing nil.
    var eventStore: AgentEventStore? = nil
    /// Live stdout/stderr buffers for in-flight `python_act` calls, keyed by
    /// `toolCallID`. Sourced from `ChatViewModel.codeActLiveOutputs` and
    /// passed in by the host so `CodeActCallView` can render live output
    /// chunks as the Python block runs. Default empty for callers that don't
    /// have a chat view-model (ReplayView, gateway-only paths).
    var codeActLiveOutputs: [String: ChatViewModel.CodeActLiveOutput] = [:]
    /// Conversation-fork callback. When set, every message renders a small
    /// "Branch here" button that calls back with the message id so the
    /// view-model can fork the active conversation at this point.
    var onBranch: ((UUID) -> Void)? = nil
    /// Optional regenerate-this-response callback. Read-only surfaces
    /// (replay, sidebar) leave this nil so the button is hidden.
    var onRegenerate: ((UUID) -> Void)? = nil
    /// Optional edit-this-prompt callback. Read-only surfaces leave this nil.
    var onEditPrompt: ((UUID) -> Void)? = nil
    /// Optional trace opener for the assistant turn represented by this
    /// message. Hidden when the message has no tool calls.
    var onShowTrace: ((AssistantMessage) -> Void)? = nil

    @State private var isHovering: Bool = false

    var body: some View {
        HStack(alignment: .top) {
            switch message.role {
            case .user:
                Spacer(minLength: 60)
                userBubble
            case .assistant:
                assistantBubble
                Spacer(minLength: 60)
            case .tool:
                toolBubble
                Spacer(minLength: 60)
            case .system:
                Spacer()
                systemBubble
                Spacer()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .animation(.easeInOut(duration: 0.12), value: isHovering)
    }

    private var userActions: [MessageActionBar.Action] {
        var a: [MessageActionBar.Action] = []
        if onEditPrompt != nil { a.append(.edit) }
        a.append(.copy)
        return a
    }

    private var assistantActions: [MessageActionBar.Action] {
        var a: [MessageActionBar.Action] = [.copy]
        if onShowTrace != nil, message.hasToolCalls { a.append(.trace) }
        if onBranch != nil { a.append(.branch) }
        if onRegenerate != nil { a.append(.regenerate) }
        return a
    }

    private func handleAction(_ action: MessageActionBar.Action) {
        switch action {
        case .copy: copyMessageToClipboard(message.text)
        case .branch: onBranch?(message.id)
        case .regenerate: onRegenerate?(message.id)
        case .edit: onEditPrompt?(message.id)
        case .trace: onShowTrace?(message)
        }
    }

    private func copyMessageToClipboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    private var userBubble: some View {
        // BUG FIX (the project guardrails UI anti-pattern #5): user messages can be very
        // large when pasted (file contents, logs, etc.) — and this bubble
        // ALSO renders for ReplayView, where on-disk conversations could
        // hold megabytes of pasted content. An unbounded `Text(message.text)`
        // forces SwiftUI to measure the whole string via TextKit, stalling
        // layout and blanking the pane. Cap the preview at 64 KB; the user
        // can still copy the full text via `textSelection`'s context menu
        // because the cap text remains selectable up to the cap, and the
        // full original `message.text` is preserved in the model.
        let userTextCap = 65_536
        let rendered: String = message.text.count <= userTextCap
            ? message.text
            : String(message.text.prefix(userTextCap)) + "\n\n[Preview truncated — \(message.text.count) chars total. Open the main chat pane for the full message.]"
        return VStack(alignment: .trailing, spacing: 2) {
            Text(rendered)
                .font(DesignSystem.body(size: 17))
                .foregroundColor(DesignSystem.primaryText)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(DesignSystem.accentTerracotta.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
                .textSelection(.enabled)
            Text(timeString)
                .font(.system(size: 9))
                .foregroundColor(.secondary.opacity(0.6))
            MessageActionBar(actions: userActions) { act in
                handleAction(act)
            }
            .opacity(isHovering ? 1 : 0)
            .allowsHitTesting(isHovering)
        }
    }

    private var assistantBubble: some View {
        VStack(alignment: .leading, spacing: 2) {
            VStack(alignment: .leading, spacing: 6) {
                if !message.text.isEmpty {
                    // BUG FIX (the project guardrails UI anti-pattern #5): an unbounded
                    // `Text(message.text)` forces SwiftUI to measure the whole
                    // string via TextKit, even inside a bubble that scrolls.
                    // Assistant messages that quote large tool outputs can
                    // reach tens or hundreds of KB; at that point layout
                    // stalls and the pane goes blank. ChatView's primary
                    // assistant row caps at 64 KB (ChatView.swift:960) — this
                    // secondary render path (ReplayView + ChatSidebarView)
                    // must do the same. `textSelection(.enabled)` still lets
                    // the user copy the truncated text; the context menu
                    // below the render isn't available here, but the user
                    // can always view the full message in the main chat pane.
                    let assistantTextCap = 65_536
                    let rendered: String = message.text.count <= assistantTextCap
                        ? message.text
                        : String(message.text.prefix(assistantTextCap)) + "\n\n[Preview truncated — \(message.text.count) chars total. Open the main chat pane for the full message.]"
                    Text(rendered)
                        .font(DesignSystem.body(size: 17))
                        .foregroundColor(DesignSystem.primaryText)
                        .textSelection(.enabled)
                } else if !message.hasToolCalls {
                    // Fallback: a fully empty assistant message would otherwise render
                    // as an invisible bubble, hiding the failure from the user.
                    Text("(no reply — model produced no output)")
                        .font(.system(size: 12).italic())
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                }
                if message.hasToolCalls, let calls = message.toolCalls {
                    ForEach(calls) { call in
                        if call.name == "task" {
                            SubAgentTaskCallView(call: call, eventStore: eventStore)
                        } else if call.name == "wide_research" {
                            WideResearchCallView(call: call, eventStore: eventStore)
                        } else if call.name == "python_act" {
                            CodeActCallView(
                                call: call,
                                eventStore: eventStore,
                                liveOutput: codeActLiveOutputs[call.id]
                            )
                        } else {
                            HStack(spacing: 4) {
                                Image(systemName: "wrench.and.screwdriver")
                                    .font(.caption2)
                                Text(call.name)
                                    .font(.system(size: 11, design: .monospaced))
                            }
                            .foregroundColor(DesignSystem.accent)
                            .padding(4)
                            .background(
                                DesignSystem.accent.opacity(0.10),
                                in: RoundedRectangle(cornerRadius: 4)
                            )
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(DesignSystem.raisedCanvas, in: RoundedRectangle(cornerRadius: 12))

            HStack(spacing: 4) {
                Text(timeString)
                    .font(.system(size: 9))
                    .foregroundColor(.secondary.opacity(0.6))
                if let meta = message.metadata, let model = meta.modelUsed {
                    Text(model)
                        .font(.system(size: 9))
                        .foregroundColor(.secondary.opacity(0.4))
                }
                if let meta = message.metadata, let tokens = meta.tokensUsed, tokens > 0 {
                    Text("\(tokens) tok")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(.secondary.opacity(0.4))
                }
                // Per-turn cost annotation. Backfilled by `AssistantService.send`
                // from the `CostGovernor` after the model call returns. Hidden
                // when the governor wasn't wired or the call was billed at $0
                // (local providers, missing pricing, etc.).
                if let meta = message.metadata, let cost = meta.costUSD, cost > 0 {
                    Text(cost.biscuitsCostString)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(DesignSystem.accent.opacity(0.7))
                }
                // Grounding pill — green checkmark when the verifier confirmed
                // every factual claim, red exclamation when one or more claims
                // failed (with the correction body shown above the metadata
                // line by `groundingNoteView`).
                if let status = message.metadata?.groundingStatus {
                    groundingPill(status: status)
                }
            }

            MessageActionBar(actions: assistantActions) { act in
                handleAction(act)
            }
            .opacity(isHovering ? 1 : 0)
            .allowsHitTesting(isHovering)
        }
    }

    /// Tiny pill rendered next to the timestamp/cost. Color and icon depend on
    /// the `groundingStatus` set by `AssistantService.runGroundingCheckIfEnabled`.
    @ViewBuilder
    private func groundingPill(status: String) -> some View {
        switch status {
        case "verified":
            HStack(spacing: 2) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 9))
                Text("verified")
                    .font(.system(size: 9, weight: .semibold))
            }
            .foregroundColor(.green.opacity(0.8))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Color.green.opacity(0.12), in: Capsule())
            .help("Grounding check passed: every factual claim was verified.")
        case "corrected":
            HStack(spacing: 2) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 9))
                Text("corrected")
                    .font(.system(size: 9, weight: .semibold))
            }
            .foregroundColor(.red.opacity(0.85))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Color.red.opacity(0.12), in: Capsule())
            .help(message.metadata?.groundingNote ?? "One or more factual claims failed verification.")
        case "unknown":
            HStack(spacing: 2) {
                Image(systemName: "questionmark.circle")
                    .font(.system(size: 9))
                Text("unverified")
                    .font(.system(size: 9, weight: .semibold))
            }
            .foregroundColor(.secondary.opacity(0.7))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Color.secondary.opacity(0.1), in: Capsule())
            .help("Grounding check could not run (no bridge or extractor available).")
        default:
            EmptyView()
        }
    }

    private var toolBubble: some View {
        VStack(alignment: .leading, spacing: 2) {
            VStack(alignment: .leading, spacing: 2) {
                if let result = message.toolResult {
                    HStack(spacing: 4) {
                        Image(systemName: result.isError ? "exclamationmark.triangle" : "checkmark.circle")
                            .font(.caption2)
                            .foregroundColor(result.isError ? .red : .green)
                        if let app = message.metadata?.appUsed {
                            Text(app)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(.secondary)
                        }
                    }
                }
                Text(String(message.text.prefix(300)))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(6)
            }
            .padding(8)
            .background(Color.green.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private var systemBubble: some View {
        // BUG FIX (the project guardrails UI anti-pattern #5): system messages are
        // normally short but nothing guarantees that — error notes can
        // include full stack traces. Cap at 8 KB which is more than
        // enough for any reasonable system note. Anything larger gets
        // truncated rather than gating the entire view's layout.
        let systemTextCap = 8_192
        let rendered: String = message.text.count <= systemTextCap
            ? message.text
            : String(message.text.prefix(systemTextCap)) + "\n\n[Preview truncated — \(message.text.count) chars total.]"
        return Text(rendered)
            .font(DesignSystem.specKicker())
            .foregroundColor(DesignSystem.secondaryText)
            .padding(.vertical, 4)
    }

    // BUG FIX: `MessageBubbleView.body` re-evaluates on every `message`
    // mutation. During streaming the live assistant bubble's text grows
    // token-by-token, so `body` (and any computed property it reads)
    // fires ~40×/sec. Allocating a fresh `DateFormatter` inside the
    // computed `timeString` getter pulled ICU resources lazily every
    // call — visible as a tall allocation bar in Instruments. Hoist to
    // a static so every render shares one formatter.
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "h:mm a"
        return f
    }()

    private var timeString: String {
        MessageBubbleView.timeFormatter.string(from: message.timestamp)
    }
}

// MARK: - Sub-agent task call subtree

/// Renders a `task` tool call as an expandable card. When expanded, queries
/// the event store for any tool-call events tagged with this call's ID and
/// shows them as a tree alongside the sub-agent's final summary.
private struct SubAgentTaskCallView: View {
    let call: ToolCall
    let eventStore: AgentEventStore?

    @State private var isExpanded: Bool = false
    @State private var childEvents: [AgentEvent] = []
    @State private var subscription: AnyCancellable?

    private var description: String {
        call.arguments["description"]?.stringValue ?? "Sub-agent task"
    }

    private var promptPreview: String {
        let raw = call.arguments["prompt"]?.stringValue ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= 140 { return trimmed }
        return String(trimmed.prefix(140)) + "…"
    }

    private var allowlistPreview: [String] {
        call.arguments["tool_allowlist"]?.arrayValue?.compactMap(\.stringValue) ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Header — click to expand/collapse
            Button(action: { withAnimation(.easeInOut(duration: 0.18)) { isExpanded.toggle() } }) {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .frame(width: 10)
                    Image(systemName: "rectangle.stack.badge.play")
                        .font(.system(size: 11))
                    Text(description)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    if !childEvents.isEmpty {
                        Text("\(childEvents.count)")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.15), in: Capsule())
                    }
                    Spacer(minLength: 4)
                }
                .foregroundColor(DesignSystem.accent)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    if !promptPreview.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("PROMPT")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundColor(.secondary)
                            Text(promptPreview)
                                .font(.system(size: 10))
                                .foregroundColor(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    if !allowlistPreview.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("ALLOWLIST")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundColor(.secondary)
                            Text(allowlistPreview.joined(separator: ", "))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                    }
                    if eventStore != nil {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("SUB-AGENT TOOL CALLS")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundColor(.secondary)
                            if childEvents.isEmpty {
                                Text("(none yet)")
                                    .font(.system(size: 10).italic())
                                    .foregroundColor(.secondary.opacity(0.6))
                            } else {
                                ForEach(childEvents) { event in
                                    childEventRow(event)
                                }
                            }
                        }
                    }
                }
                .padding(.leading, 16)
            }
        }
        .padding(6)
        .background(DesignSystem.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(DesignSystem.accent.opacity(0.25), lineWidth: 0.5)
        )
        .onAppear { refreshChildren(); subscribeIfNeeded() }
        .onDisappear { subscription?.cancel(); subscription = nil }
    }

    @ViewBuilder
    private func childEventRow(_ event: AgentEvent) -> some View {
        HStack(spacing: 4) {
            statusIcon(for: event)
            Text(event.toolName ?? "?")
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(.primary.opacity(0.8))
            if let dur = event.durationMs, dur > 0 {
                Text(formatDuration(dur))
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(.secondary.opacity(0.7))
            }
            if let code = event.errorCode {
                Text(code)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(.red.opacity(0.8))
            }
            Spacer(minLength: 2)
        }
    }

    @ViewBuilder
    private func statusIcon(for event: AgentEvent) -> some View {
        if event.outputStatus == false {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 9))
                .foregroundColor(.red)
        } else if event.outputStatus == true {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 9))
                .foregroundColor(.green)
        } else {
            Image(systemName: "circle.dashed")
                .font(.system(size: 9))
                .foregroundColor(.secondary)
        }
    }

    private func formatDuration(_ ms: Double) -> String {
        if ms < 1000 { return "\(Int(ms))ms" }
        return String(format: "%.1fs", ms / 1000)
    }

    /// Pull all events tagged as children of this task call.
    private func refreshChildren() {
        guard let store = eventStore else { return }
        // Query the most recent 200 tool-call events and filter by metadata.
        // This is cheap (single SQLite read on demand) and the activity panel
        // is the source of truth for full history.
        let recent = store.query(type: .toolCall, limit: 200)
        let mine = recent
            .reversed() // chronological
            .filter { event in
                guard let metaJSON = event.metadata,
                      let data = metaJSON.data(using: .utf8),
                      let dict = try? JSONDecoder().decode([String: String].self, from: data) else { return false }
                return dict["parentToolCallID"] == call.id
            }
        childEvents = Array(mine)
    }

    private func subscribeIfNeeded() {
        guard subscription == nil, let store = eventStore else { return }
        subscription = store.eventPublisher
            .receive(on: RunLoop.main)
            .sink { event in
                guard event.type == .toolCall,
                      let metaJSON = event.metadata,
                      let data = metaJSON.data(using: .utf8),
                      let dict = try? JSONDecoder().decode([String: String].self, from: data),
                      dict["parentToolCallID"] == call.id else { return }
                // Append (or replace if same id already exists).
                if let existing = childEvents.firstIndex(where: { $0.id == event.id }) {
                    childEvents[existing] = event
                } else {
                    childEvents.append(event)
                }
            }
    }
}

// MARK: - Wide research call subtree

/// Renders a `wide_research` tool call as a collapsible card. Each parallel
/// slot becomes its own tree branch with a header (slot label, child tool call
/// count, status icon) and an expandable child list. Live-subscribed to the
/// event store so child tool calls stream into the matching slot column as
/// they fire.
private struct WideResearchCallView: View {
    let call: ToolCall
    let eventStore: AgentEventStore?

    @State private var isExpanded: Bool = false
    @State private var childEvents: [AgentEvent] = []
    @State private var subscription: AnyCancellable?

    private var fanout: Int {
        let focusCount = call.arguments["focus"]?.arrayValue?.count ?? 0
        if focusCount > 0 { return focusCount }
        return call.arguments["fanout"]?.intValue ?? WideResearchRunner.defaultFanout
    }

    private var promptPreview: String {
        let raw = call.arguments["prompt"]?.stringValue ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= 140 { return trimmed }
        return String(trimmed.prefix(140)) + "…"
    }

    private var focusList: [String] {
        call.arguments["focus"]?.arrayValue?.compactMap(\.stringValue) ?? []
    }

    /// Group child events by `slotID` (chronological within each group). Slots
    /// without any events yet still get a placeholder bucket so the column
    /// shows up immediately when the call starts.
    private var slotBuckets: [SlotBucket] {
        var byID: [String: SlotBucket] = [:]
        for event in childEvents {
            guard let metaJSON = event.metadata,
                  let data = metaJSON.data(using: .utf8),
                  let dict = try? JSONDecoder().decode([String: String].self, from: data),
                  let slotID = dict["slotID"] else { continue }
            let label = dict["slotLabel"] ?? slotID
            var bucket = byID[slotID] ?? SlotBucket(slotID: slotID, label: label, events: [])
            bucket.events.append(event)
            byID[slotID] = bucket
        }
        // Pre-seed empty placeholder buckets so the user immediately sees N
        // columns even before any slot has emitted an event. The runner's
        // slot id format is "wide-<8>-slot-<i>" — we synthesize a "pending-i"
        // key when no real bucket exists yet for that index.
        for (i, label) in expectedSlotLabels.enumerated() {
            let suffix = "slot-\(i)"
            if !byID.values.contains(where: { $0.slotID.hasSuffix(suffix) }) {
                let synthetic = "pending-\(i)"
                if byID[synthetic] == nil {
                    byID[synthetic] = SlotBucket(slotID: synthetic, label: label, events: [])
                }
            }
        }
        return byID.values.sorted { lhs, rhs in
            slotIndex(of: lhs.slotID) < slotIndex(of: rhs.slotID)
        }
    }

    /// Labels the runner generates for each slot before any event has fired.
    /// Mirrors the runner's prompt-building so empty buckets carry the right
    /// header.
    private var expectedSlotLabels: [String] {
        if !focusList.isEmpty {
            return Array(focusList.prefix(min(focusList.count, WideResearchRunner.maxFanout)))
        }
        let n = min(max(1, fanout), WideResearchRunner.maxFanout)
        return (0..<n).map { "Slot \($0 + 1)/\(n)" }
    }

    /// Pull the trailing integer off the slot id (last "-N" component).
    private func slotIndex(of slotID: String) -> Int {
        let parts = slotID.split(separator: "-")
        if let last = parts.last, let n = Int(last) { return n }
        return 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Header — click to expand/collapse
            Button(action: { withAnimation(.easeInOut(duration: 0.18)) { isExpanded.toggle() } }) {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .frame(width: 10)
                    Image(systemName: "square.grid.3x3.fill")
                        .font(.system(size: 11))
                    Text("wide_research ×\(fanout)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    if !childEvents.isEmpty {
                        Text("\(childEvents.count) calls")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.15), in: Capsule())
                    }
                    Spacer(minLength: 4)
                }
                .foregroundColor(DesignSystem.accent)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    if !promptPreview.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("PROMPT")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundColor(.secondary)
                            Text(promptPreview)
                                .font(.system(size: 10))
                                .foregroundColor(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    if !focusList.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("FOCUS ANGLES")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundColor(.secondary)
                            Text(focusList.joined(separator: " · "))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                    }
                    if eventStore != nil {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("PARALLEL SLOTS")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundColor(.secondary)
                            ForEach(slotBuckets) { bucket in
                                slotColumn(bucket)
                            }
                        }
                    }
                }
                .padding(.leading, 16)
            }
        }
        .padding(6)
        .background(DesignSystem.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(DesignSystem.accent.opacity(0.25), lineWidth: 0.5)
        )
        .onAppear { refreshChildren(); subscribeIfNeeded() }
        .onDisappear { subscription?.cancel(); subscription = nil }
    }

    @ViewBuilder
    private func slotColumn(_ bucket: SlotBucket) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: "rectangle.split.3x1.fill")
                    .font(.system(size: 9))
                    .foregroundColor(DesignSystem.accent)
                Text(bucket.label)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.primary.opacity(0.85))
                if !bucket.events.isEmpty {
                    Text("(\(bucket.events.count))")
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                }
                Spacer(minLength: 2)
            }
            if bucket.events.isEmpty {
                Text("(waiting…)")
                    .font(.system(size: 9).italic())
                    .foregroundColor(.secondary.opacity(0.6))
                    .padding(.leading, 12)
            } else {
                ForEach(bucket.events) { event in
                    childEventRow(event)
                        .padding(.leading, 12)
                }
            }
        }
        .padding(4)
        .background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 4))
    }

    @ViewBuilder
    private func childEventRow(_ event: AgentEvent) -> some View {
        HStack(spacing: 4) {
            statusIcon(for: event)
            Text(event.toolName ?? "?")
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(.primary.opacity(0.8))
            if let dur = event.durationMs, dur > 0 {
                Text(formatDuration(dur))
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(.secondary.opacity(0.7))
            }
            if let code = event.errorCode {
                Text(code)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(.red.opacity(0.8))
            }
            Spacer(minLength: 2)
        }
    }

    @ViewBuilder
    private func statusIcon(for event: AgentEvent) -> some View {
        if event.outputStatus == false {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 9))
                .foregroundColor(.red)
        } else if event.outputStatus == true {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 9))
                .foregroundColor(.green)
        } else {
            Image(systemName: "circle.dashed")
                .font(.system(size: 9))
                .foregroundColor(.secondary)
        }
    }

    private func formatDuration(_ ms: Double) -> String {
        if ms < 1000 { return "\(Int(ms))ms" }
        return String(format: "%.1fs", ms / 1000)
    }

    /// Pull every event tagged as a child of this wide_research call. Same
    /// metadata-decode trick as the sub-agent task view, but no slot filter
    /// here — we want all children so the slotBuckets builder can group them.
    private func refreshChildren() {
        guard let store = eventStore else { return }
        let recent = store.query(type: .toolCall, limit: 400)
        let mine = recent
            .reversed() // chronological
            .filter { event in
                guard let metaJSON = event.metadata,
                      let data = metaJSON.data(using: .utf8),
                      let dict = try? JSONDecoder().decode([String: String].self, from: data) else { return false }
                return dict["parentToolCallID"] == call.id
            }
        childEvents = Array(mine)
    }

    private func subscribeIfNeeded() {
        guard subscription == nil, let store = eventStore else { return }
        subscription = store.eventPublisher
            .receive(on: RunLoop.main)
            .sink { event in
                guard event.type == .toolCall,
                      let metaJSON = event.metadata,
                      let data = metaJSON.data(using: .utf8),
                      let dict = try? JSONDecoder().decode([String: String].self, from: data),
                      dict["parentToolCallID"] == call.id else { return }
                if let existing = childEvents.firstIndex(where: { $0.id == event.id }) {
                    childEvents[existing] = event
                } else {
                    childEvents.append(event)
                }
            }
    }
}

/// One column in the wide_research expanded view.
private struct SlotBucket: Identifiable {
    let slotID: String
    let label: String
    var events: [AgentEvent]
    var id: String { slotID }
}

// MARK: - CodeAct call subtree

/// Renders a `python_act` tool call as an expandable card showing the source
/// code, live stdout/stderr (streamed via `ChatViewModel.codeActLiveOutputs`),
/// and any nested tool dispatches the Python block performed (subscribed from
/// the event store, mirroring `SubAgentTaskCallView`).
private struct CodeActCallView: View {
    let call: ToolCall
    let eventStore: AgentEventStore?
    /// Live stdout/stderr buffer for this specific call. Nil when the call has
    /// already finished and the view-model has dropped its entry, or for
    /// callers that don't have a chat view-model wired (ReplayView).
    let liveOutput: ChatViewModel.CodeActLiveOutput?

    @State private var isExpanded: Bool = true
    @State private var childEvents: [AgentEvent] = []
    @State private var subscription: AnyCancellable?

    private var code: String {
        call.arguments["code"]?.stringValue ?? ""
    }

    private var codePreview: String {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        let lineCount = trimmed.split(separator: "\n", omittingEmptySubsequences: false).count
        return "\(lineCount) line\(lineCount == 1 ? "" : "s")"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Header — click to expand/collapse
            Button(action: { withAnimation(.easeInOut(duration: 0.18)) { isExpanded.toggle() } }) {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .frame(width: 10)
                    Image(systemName: "curlybraces")
                        .font(.system(size: 11))
                    Text("python_act")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    Text(codePreview)
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.15), in: Capsule())
                    if !childEvents.isEmpty {
                        Text("\(childEvents.count) tool\(childEvents.count == 1 ? "" : "s")")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.15), in: Capsule())
                    }
                    Spacer(minLength: 4)
                }
                .foregroundColor(DesignSystem.accent)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    if !code.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("CODE")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundColor(.secondary)
                            ScrollView(.horizontal, showsIndicators: false) {
                                // the project guardrails anti-pattern #5: cap unbounded
                                // LLM-controlled text inside the horizontal
                                // scroll. Inside a ScrollView SwiftUI still
                                // measures the child's intrinsic width via
                                // TextKit — a multi-hundred-KB CodeAct block
                                // would stall the layout pipeline and blank
                                // the pane.
                                let codeCap = 32_768
                                let renderedCode = code.count <= codeCap
                                    ? code
                                    : String(code.prefix(codeCap)) + "\n\n[Code truncated — \(code.count) chars total. Use Copy for full.]"
                                Text(renderedCode)
                                    .font(.system(size: 11, design: .monospaced))
                                    .textSelection(.enabled)
                                    .padding(6)
                            }
                            .background(Color.black.opacity(0.04), in: RoundedRectangle(cornerRadius: 4))
                        }
                    }
                    if let live = liveOutput, !live.stdout.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("STDOUT")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundColor(.secondary)
                            Text(live.stdout)
                                .font(.system(size: 10, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(6)
                                .background(Color.black.opacity(0.04), in: RoundedRectangle(cornerRadius: 4))
                        }
                    }
                    if let live = liveOutput, !live.stderr.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("STDERR")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundColor(.red.opacity(0.8))
                            Text(live.stderr)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(.red.opacity(0.85))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(6)
                                .background(Color.red.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
                        }
                    }
                    if eventStore != nil {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("INNER TOOL CALLS")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundColor(.secondary)
                            if childEvents.isEmpty {
                                Text("(none yet)")
                                    .font(.system(size: 10).italic())
                                    .foregroundColor(.secondary.opacity(0.6))
                            } else {
                                ForEach(childEvents) { event in
                                    childEventRow(event)
                                }
                            }
                        }
                    }
                }
                .padding(.leading, 16)
            }
        }
        .padding(6)
        .background(DesignSystem.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(DesignSystem.accent.opacity(0.25), lineWidth: 0.5)
        )
        .onAppear { refreshChildren(); subscribeIfNeeded() }
        .onDisappear { subscription?.cancel(); subscription = nil }
    }

    @ViewBuilder
    private func childEventRow(_ event: AgentEvent) -> some View {
        HStack(spacing: 4) {
            statusIcon(for: event)
            Text(event.toolName ?? "?")
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(.primary.opacity(0.8))
            if let dur = event.durationMs, dur > 0 {
                Text(formatDuration(dur))
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(.secondary.opacity(0.7))
            }
            if let code = event.errorCode {
                Text(code)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(.red.opacity(0.8))
            }
            Spacer(minLength: 2)
        }
    }

    @ViewBuilder
    private func statusIcon(for event: AgentEvent) -> some View {
        if event.outputStatus == false {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 9))
                .foregroundColor(.red)
        } else if event.outputStatus == true {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 9))
                .foregroundColor(.green)
        } else {
            Image(systemName: "circle.dashed")
                .font(.system(size: 9))
                .foregroundColor(.secondary)
        }
    }

    private func formatDuration(_ ms: Double) -> String {
        if ms < 1000 { return "\(Int(ms))ms" }
        return String(format: "%.1fs", ms / 1000)
    }

    private func refreshChildren() {
        guard let store = eventStore else { return }
        let recent = store.query(type: .toolCall, limit: 400)
        let mine = recent
            .reversed() // chronological
            .filter { event in
                guard let metaJSON = event.metadata,
                      let data = metaJSON.data(using: .utf8),
                      let dict = try? JSONDecoder().decode([String: String].self, from: data) else { return false }
                return dict["parentToolCallID"] == call.id && dict["origin"] == "codeact"
            }
        childEvents = Array(mine)
    }

    private func subscribeIfNeeded() {
        guard subscription == nil, let store = eventStore else { return }
        subscription = store.eventPublisher
            .receive(on: RunLoop.main)
            .sink { event in
                guard event.type == .toolCall,
                      let metaJSON = event.metadata,
                      let data = metaJSON.data(using: .utf8),
                      let dict = try? JSONDecoder().decode([String: String].self, from: data),
                      dict["parentToolCallID"] == call.id,
                      dict["origin"] == "codeact" else { return }
                if let existing = childEvents.firstIndex(where: { $0.id == event.id }) {
                    childEvents[existing] = event
                } else {
                    childEvents.append(event)
                }
            }
    }
}

// MARK: - Branch Here Button

/// Small floating button rendered on hover over any user/assistant message.
/// Tapping it branches the active conversation at this message — see
/// `ChatViewModel.branchConversation(at:)`.
/// Deprecated: superseded by `MessageActionBar`. Retained as a standalone
/// building block in case a future surface wants the pill style.
struct BranchHereButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 9, weight: .semibold))
                Text("Branch here")
                    .font(.system(size: 10, weight: .medium))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(
                Capsule()
                    .stroke(DesignSystem.accent.opacity(0.4), lineWidth: 0.5)
            )
            .foregroundColor(DesignSystem.accent)
        }
        .buttonStyle(.plain)
        .help("Fork the conversation here and explore an alternative")
    }
}

// MARK: - Message Action Bar

/// Tight horizontal row of icon-only buttons rendered under a chat message on
/// hover. Visual style matches the Claude UI: ~14pt SF Symbols, muted color,
/// per-button hover highlight.
struct MessageActionBar: View {
    enum Action: Identifiable {
        case copy, branch, regenerate, edit, trace
        var id: String {
            switch self {
            case .copy: return "copy"
            case .branch: return "branch"
            case .regenerate: return "regenerate"
            case .edit: return "edit"
            case .trace: return "trace"
            }
        }
        var systemImage: String {
            switch self {
            case .copy: return "doc.on.doc"
            case .branch: return "arrow.triangle.branch"
            case .regenerate: return "arrow.clockwise"
            case .edit: return "pencil"
            case .trace: return "chart.bar.doc.horizontal"
            }
        }
        var help: String {
            switch self {
            case .copy: return "Copy"
            case .branch: return "Branch"
            case .regenerate: return "Regenerate"
            case .edit: return "Edit"
            case .trace: return "Trace"
            }
        }
    }

    let actions: [Action]
    let onAction: (Action) -> Void

    var body: some View {
        HStack(spacing: 4) {
            ForEach(actions) { action in
                MessageActionIconButton(action: action, onTap: { onAction(action) })
            }
        }
    }
}

private struct MessageActionIconButton: View {
    let action: MessageActionBar.Action
    let onTap: () -> Void
    @State private var hovered: Bool = false

    var body: some View {
        Button(action: onTap) {
            Image(systemName: action.systemImage)
                .font(.system(size: 11, weight: .medium))
                .frame(width: 22, height: 22)
                .foregroundColor(hovered ? DesignSystem.ink : DesignSystem.muted)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(hovered ? DesignSystem.ink.opacity(0.06) : .clear)
                )
        }
        .buttonStyle(.plain)
        .help(action.help)
        .onHover { hovered = $0 }
    }
}
