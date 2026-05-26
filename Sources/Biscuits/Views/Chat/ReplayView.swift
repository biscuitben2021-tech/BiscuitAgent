import SwiftUI
import UniformTypeIdentifiers
#if canImport(AppKit)
import AppKit
#endif

// MARK: - ReplayView
//
// Read-only viewer for a `ReplaySnapshot`. Triggered by the `/replay <id>`
// slash command (or any caller that sets `ChatViewModel.pendingReplay`).
//
// Layout:
//   ┌──────────────────────────────────────────┐
//   │ header: turn id · model · timing · close │
//   ├──────────────────────────────────────────┤
//   │ time-travel scrubber · step labels       │
//   ├──────────────────────────────────────────┤
//   │ left:   conversation up to current step  │
//   │ right:  agent context (persona, tools…)  │
//   ├──────────────────────────────────────────┤
//   │ footer: edit prompt · re-run · export    │
//   └──────────────────────────────────────────┘
//
// Time-travel scrubbing builds a synthetic timeline of "events":
//   index 0  → user message just appended
//   index 1  → assistant produced response
//   index 2  → tool call #1 executed and result delivered
//   …        → and so on, terminating at the final assistant text.
//
// The slider walks the timeline; the conversation column shows everything
// that happened up to and including the selected step.
struct ReplayView: View {
    let snapshot: ReplaySnapshot
    /// Callback fired when the user picks "Re-run with modified prompt". The
    /// host (ChatView) is responsible for routing the request to the
    /// `ReplayRunner`. The Bool flag is `true` for live re-execution and
    /// `false` for mocked re-execution against recorded results.
    var onRerun: ((_ modifiedPrompt: String, _ live: Bool) -> Void)? = nil
    var onClose: () -> Void

    @State private var step: Double = 0
    @State private var editedPrompt: String = ""
    @State private var showEditPanel: Bool = false
    @State private var rerunLive: Bool = false
    @State private var exportError: String?
    @State private var exportSuccessURL: URL?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            scrubberRow
            Divider()
            HStack(alignment: .top, spacing: 0) {
                conversationPane
                Divider()
                contextPane
                    .frame(width: 280)
            }
            Divider()
            footer
        }
        .frame(minWidth: 920, idealWidth: 1080, minHeight: 600, idealHeight: 760)
        .onAppear {
            editedPrompt = snapshot.userMessage
            // BUG FIX: clamp to >=0 so an empty/single-entry timeline doesn't pass
            // -1 to the slider (zero-length range), and re-init when snapshot changes.
            step = Double(max(timeline.count - 1, 0))
        }
        .onChange(of: snapshot.turnID) { _ in
            // BUG FIX: stale-state bug. If the view is reused for a different
            // snapshot (e.g. /replay <id> swap without remount), reset the
            // edited prompt and scrubber position so the user doesn't see
            // the previous snapshot's prompt in the edit panel.
            editedPrompt = snapshot.userMessage
            step = Double(max(timeline.count - 1, 0))
        }
        .alert("Export failed", isPresented: .init(
            get: { exportError != nil },
            set: { if !$0 { exportError = nil } }
        )) {
            Button("OK") { exportError = nil }
        } message: {
            Text(exportError ?? "")
        }
        .alert("Bundle saved", isPresented: .init(
            get: { exportSuccessURL != nil },
            set: { if !$0 { exportSuccessURL = nil } }
        )) {
            Button("OK") { exportSuccessURL = nil }
        } message: {
            Text(exportSuccessURL?.path ?? "")
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "clock.arrow.circlepath")
                .foregroundColor(DesignSystem.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text("Replay turn \(snapshot.turnID.uuidString.prefix(8))")
                    .font(.headline)
                Text(headerSubtitle)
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
            .help("Close replay")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var headerSubtitle: String {
        var parts: [String] = []
        parts.append(snapshot.context.sanitizedSettings.modelProvider.rawValue)
        parts.append(snapshot.context.sanitizedSettings.resolvedModelName)
        parts.append(snapshot.createdAt.formatted(date: .abbreviated, time: .standard))
        if let dur = snapshot.durationMs {
            parts.append(String(format: "%.1fs", dur / 1000.0))
        }
        if !snapshot.recordedToolCalls.isEmpty {
            parts.append("\(snapshot.recordedToolCalls.count) tool call\(snapshot.recordedToolCalls.count == 1 ? "" : "s")")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Scrubber

    private var scrubberRow: some View {
        VStack(spacing: 6) {
            HStack {
                Text("Step \(currentStepIndex + 1) of \(timeline.count)")
                    .font(.caption.monospaced())
                Spacer()
                Text(currentTimelineLabel)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            // BUG FIX: SwiftUI Sliders can crash with a zero-length range
            // (in: 0...0). Hide the slider when there's only one step.
            if timeline.count > 1 {
                Slider(
                    value: $step,
                    in: 0...Double(timeline.count - 1),
                    step: 1
                )
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - Panes

    private var conversationPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(messagesUpToStep) { msg in
                    MessageBubbleView(message: msg)
                }
            }
            .padding(.vertical, 8)
        }
    }

    private var contextPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let persona = snapshot.context.activePersonaName {
                    contextRow(label: "Persona", value: persona)
                }
                if let agent = snapshot.context.activeCollaborationAgentName {
                    contextRow(label: "Agent", value: agent)
                }
                contextRow(
                    label: "Tools",
                    value: "\(snapshot.context.toolNames.count) available · #\(snapshot.context.toolCatalogHash.prefix(8))"
                )
                if let inTok = snapshot.inputTokens, let outTok = snapshot.outputTokens {
                    contextRow(label: "Tokens", value: "\(inTok) in · \(outTok) out")
                }
                Divider()
                Text("Tool calls")
                    .font(.caption.bold())
                    .foregroundColor(.secondary)
                if snapshot.recordedToolCalls.isEmpty {
                    Text("(none)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    ForEach(snapshot.recordedToolCalls) { rec in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(rec.order + 1). \(rec.call.name)")
                                .font(.caption.monospaced())
                            Text(String(format: "%.0f ms · %@", rec.durationMs, rec.result.isError ? "error" : "ok"))
                                .font(.caption2)
                                .foregroundColor(rec.result.isError ? .red : .secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                Divider()
                // BUG FIX (the project guardrails UI anti-pattern #5): soul.md and
                // memories.md are user/agent-authored markdown files that can
                // grow to many KB over time. Even inside a COLLAPSED
                // DisclosureGroup, SwiftUI measures the child's intrinsic size
                // via TextKit on first expand. Cap each at 32 KB; the
                // disclosure label still shows the full char count so the
                // user knows the file is larger than the rendered preview.
                let mdCap = 32_768
                if let soul = snapshot.context.soulContent, !soul.isEmpty {
                    let renderedSoul: String = soul.count <= mdCap
                        ? soul
                        : String(soul.prefix(mdCap)) + "\n\n[Truncated — \(soul.count) chars total. Open <workspace>/soul.md for full content.]"
                    DisclosureGroup("soul.md (\(soul.count) chars)") {
                        Text(renderedSoul)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.caption.bold())
                }
                if let mems = snapshot.context.memoriesContent, !mems.isEmpty {
                    let renderedMems: String = mems.count <= mdCap
                        ? mems
                        : String(mems.prefix(mdCap)) + "\n\n[Truncated — \(mems.count) chars total. Open <workspace>/memories.md for full content.]"
                    DisclosureGroup("memories.md (\(mems.count) chars)") {
                        Text(renderedMems)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.caption.bold())
                }
            }
            .padding(12)
        }
    }

    private func contextRow(label: String, value: String) -> some View {
        HStack(alignment: .top) {
            Text(label)
                .font(.caption.bold())
                .foregroundColor(.secondary)
                .frame(width: 60, alignment: .leading)
            Text(value)
                .font(.caption)
                .textSelection(.enabled)
        }
    }

    // MARK: - Footer

    private var footer: some View {
        VStack(spacing: 8) {
            if showEditPanel {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Modified prompt")
                        .font(.caption.bold())
                        .foregroundColor(.secondary)
                    TextEditor(text: $editedPrompt)
                        .font(.body)
                        .frame(minHeight: 60, maxHeight: 120)
                        .overlay(
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
                        )
                    HStack(spacing: 8) {
                        Toggle(isOn: $rerunLive) {
                            Text("Re-execute tools live (uncheck for mocked replay)")
                                .font(.caption)
                        }
                        .toggleStyle(.checkbox)
                        Spacer()
                        Button("Cancel") { showEditPanel = false }
                        Button("Run") {
                            onRerun?(editedPrompt, rerunLive)
                            showEditPanel = false
                        }
                        .keyboardShortcut(.return, modifiers: .command)
                        .buttonStyle(.borderedProminent)
                        .disabled(editedPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.secondary.opacity(0.05))
                Divider()
            }
            HStack(spacing: 10) {
                Button {
                    showEditPanel.toggle()
                } label: {
                    Label("Replay with modified prompt", systemImage: "pencil.and.outline")
                }
                Button {
                    exportBundle()
                } label: {
                    Label("Export bundle", systemImage: "square.and.arrow.up")
                }
                Spacer()
                Text("Read-only — changes here do not touch the live conversation")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    // MARK: - Timeline

    /// Synthetic step list. Each entry is a label + the index of the last
    /// message in `conversationAfter.messages` that's "visible" at this step.
    private var timeline: [(label: String, lastMessageIndex: Int)] {
        var entries: [(String, Int)] = []
        let messages = snapshot.conversationAfter.messages
        guard !messages.isEmpty else { return [("(empty)", 0)] }

        // Walk the post-turn message list and emit a step at each role change
        // boundary that the user would care about: user msg, each assistant
        // turn, each tool result.
        for (idx, msg) in messages.enumerated() {
            switch msg.role {
            case .user:
                entries.append(("User: \(msg.text.prefix(60))", idx))
            case .assistant:
                if let calls = msg.toolCalls, !calls.isEmpty {
                    let names = calls.map { $0.name }.joined(separator: ", ")
                    entries.append(("Assistant requested: \(names)", idx))
                } else {
                    entries.append(("Assistant: \(msg.text.prefix(60))", idx))
                }
            case .tool:
                let name = msg.toolResult?.toolCallID.prefix(8) ?? ""
                let preview = msg.text.prefix(60)
                entries.append(("Tool result \(name): \(preview)", idx))
            case .system:
                entries.append(("System", idx))
            }
        }
        return entries
    }

    private var currentStepIndex: Int {
        // BUG FIX: when `timeline.isEmpty`, `min(i, timeline.count - 1)`
        // yields `min(i, -1) = -1`, then `max(0, -1) = 0` — but every
        // downstream read of `timeline[0]` would still trap on the
        // empty array. The upstream `timeline` getter intentionally
        // returns a one-entry `("(empty)", 0)` fallback so the array is
        // never empty in practice; this guard is a belt-and-braces in
        // case a future refactor drops that fallback.
        guard !timeline.isEmpty else { return 0 }
        let i = Int(step.rounded())
        return max(0, min(i, timeline.count - 1))
    }

    private var currentTimelineLabel: String {
        guard !timeline.isEmpty else { return "" }
        return timeline[currentStepIndex].label
    }

    private var messagesUpToStep: [AssistantMessage] {
        guard !timeline.isEmpty else { return [] }
        let last = timeline[currentStepIndex].lastMessageIndex
        return Array(snapshot.conversationAfter.messages.prefix(last + 1))
    }

    // MARK: - Export

    private func exportBundle() {
        // BUG FIX: NSSavePanel.runModal() MUST run on the main thread, but
        // `data.write(to:options:.atomic)` on tens-of-MB replay bundles
        // can block the main thread for hundreds of milliseconds — long
        // enough to drop the runloop and flash the chat pane blank.
        // Resolve the panel on the main actor, then hop to a detached
        // task for the actual disk write so the runloop keeps ticking.
        Task { @MainActor in
            do {
                let data = try await ReplayStore.shared.exportBundle(turnID: snapshot.turnID)
                let panel = NSSavePanel()
                panel.allowedContentTypes = [.json]
                panel.nameFieldStringValue = "replay-\(snapshot.turnID.uuidString.prefix(8)).json"
                panel.canCreateDirectories = true
                guard panel.runModal() == .OK, let url = panel.url else { return }
                // Hop off main for the atomic write — the bundle can be
                // tens of MB on conversations with many tool calls.
                try await Task.detached(priority: .userInitiated) {
                    try data.write(to: url, options: .atomic)
                }.value
                exportSuccessURL = url
            } catch {
                exportError = error.localizedDescription
            }
        }
    }
}
