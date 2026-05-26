// AgentOSSlashMenu.swift — Command palette that shows above the chat input
// when the user types '/'. Teaches the agent's capability surface without
// a manual; each command is a one-shot prompt that the chat view can fire.
// Location: Sources/Biscuits/v2/
//
// Filters as you type ("/fi" narrows to "file" commands). Pressing Enter
// on a highlighted row replaces the input with the command's prompt and
// fires it. Pressing Escape closes the menu without sending.

import SwiftUI

struct AgentOSSlashCommand: Identifiable, Equatable {
    let id = UUID()
    let slash: String        // e.g. "/install-claude-code"
    let icon: String         // SF Symbol
    let title: String        // human-readable name
    let subtitle: String     // one-liner description
    let prompt: String       // the full prompt that will be sent

    static func == (a: AgentOSSlashCommand, b: AgentOSSlashCommand) -> Bool {
        a.id == b.id
    }
}

enum AgentOSSlashCatalog {
    static let commands: [AgentOSSlashCommand] = [
        .init(
            slash: "/install-claude-code",
            icon: "sparkles",
            title: "Install Claude Code",
            subtitle: "Add the claude CLI to AgentOS",
            prompt: "Install Claude Code into AgentOS. Run `npm install -g @anthropic-ai/claude-code` in the terminal, then run `claude --version` to confirm it worked. If npm isn't found, tell me to install Node via Homebrew first."
        ),
        .init(
            slash: "/new-file",
            icon: "doc.badge.plus",
            title: "Create a new file",
            subtitle: "Scaffold a file under /home, /code, or /documents",
            prompt: "Create a new file. Ask me what to name it, what path it belongs at (/home, /code, /documents, or /notes), and what its initial content should be."
        ),
        .init(
            slash: "/run",
            icon: "terminal",
            title: "Run a shell command",
            subtitle: "Execute inside the AgentOS sandbox",
            prompt: "I want to run a shell command. Ask me what I want to run, then execute it in the terminal and show me the output."
        ),
        .init(
            slash: "/summarize",
            icon: "doc.text.magnifyingglass",
            title: "Summarize a file",
            subtitle: "Read any file and give me the gist",
            prompt: "Ask me for a file path (under /home, /documents, /code, or /workspace) and summarize its contents in 3–5 bullet points."
        ),
        .init(
            slash: "/workspace",
            icon: "folder.badge.gearshape",
            title: "Explore the workspace",
            subtitle: "Survey files in AgentOS",
            prompt: "List the top-level contents of /home, /documents, /code, and /workspace. Tell me what's in each and call out anything that looks interesting or out of place."
        ),
        .init(
            slash: "/plan",
            icon: "list.bullet.rectangle",
            title: "Plan a multi-step task",
            subtitle: "Break something big into steps",
            prompt: "Help me plan a task. Ask what I'm trying to accomplish, then produce a numbered plan with 5–10 concrete steps, flagging any that need my input before proceeding."
        ),
        .init(
            slash: "/review",
            icon: "checkmark.seal",
            title: "Review recent changes",
            subtitle: "Diff pending branch edits",
            prompt: "Check the branch tracker for pending edits to workspace folders. For each branched file, show me the diff and recommend whether to merge, discard, or keep working on it."
        ),
        .init(
            slash: "/git-init",
            icon: "arrow.triangle.branch",
            title: "Initialize a git repo",
            subtitle: "Set up version control in a folder",
            prompt: "Ask me which AgentOS folder to initialize as a git repo (default /code), then run `git init`, make an initial commit with whatever's there, and tell me the HEAD hash."
        ),
        .init(
            slash: "/python",
            icon: "chevron.left.forwardslash.chevron.right",
            title: "Run Python",
            subtitle: "Execute a Python snippet",
            prompt: "Ask me for a Python snippet, save it to /code/scratch.py, run it with python3, and show me the output (including any errors)."
        ),
        .init(
            slash: "/clean",
            icon: "trash",
            title: "Clean up scratch files",
            subtitle: "Remove .tmp, .log, and .DS_Store files",
            prompt: "Find and delete temporary files (.tmp, .log, .DS_Store, .pyc, __pycache__) under /home, /documents, /code, and /workspace. List what you're about to delete and ask for confirmation before actually removing them."
        ),
        .init(
            slash: "/fast",
            icon: "bolt.fill",
            title: "Fast Mode",
            subtitle: "Launch Coder + Bug Hunter on your task in parallel",
            // Trailing space tells the menu's onSelect handler in ChatView
            // to skip auto-send so the user can type the task description
            // before pressing Enter.
            prompt: "/fast "
        ),
        .init(
            slash: "/agent",
            icon: "person.2",
            title: "Subagent (manual pick)",
            subtitle: "Hand-pick one specialist: Coder, Bug Hunter, Planner, Reviewer, or Researcher",
            // Trailing space keeps the menu from auto-sending so the user
            // can type the subagent name + task. `/agent` alone (sent with
            // no arg) prints the subagent list to the conversation.
            prompt: "/agent "
        ),
        // ("/shadow-on" / "/shadow-off" entries removed 2026-04-30 — Plan
        // Mode runs tools for real, so there's no toggle to dry-run via
        // slash command. The dock toggle still flips the plan-card
        // visualization on/off.)
    ]

    /// Fuzzy filter: match against slash, title, and subtitle. Ordering
    /// preserves catalog order (stable).
    static func filter(_ query: String) -> [AgentOSSlashCommand] {
        let q = query.lowercased().trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !q.isEmpty else { return commands }
        return commands.filter { c in
            c.slash.lowercased().contains(q) ||
            c.title.lowercased().contains(q) ||
            c.subtitle.lowercased().contains(q)
        }
    }
}

@MainActor
struct AgentOSSlashMenu: View {
    @Binding var query: String
    @Binding var isShowing: Bool
    var onSelect: (AgentOSSlashCommand) -> Void

    @State private var highlightedIndex: Int = 0

    private var filtered: [AgentOSSlashCommand] {
        AgentOSSlashCatalog.filter(query)
    }

    var body: some View {
        if isShowing && !filtered.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Image(systemName: "command")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Slash commands")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("↑↓ to move · ↵ to run · Esc to close")
                        .font(.caption2)
                        .foregroundStyle(.secondary.opacity(0.7))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

                Divider()

                // Plain VStack — no ScrollView wrapper. The host applies
                // `.fixedSize(vertical: true)` to render the menu at its
                // intrinsic content height; ScrollView collapses under
                // .fixedSize because its own ideal height is a small
                // default (it expands to fill proposals; it does not
                // propagate inner content height upward as its ideal).
                // With ~11 commands at ~50pt each + header, the catalog
                // fits comfortably in any normal window without scrolling.
                VStack(spacing: 0) {
                    ForEach(Array(filtered.enumerated()), id: \.element.id) { (idx, cmd) in
                        row(cmd, highlighted: idx == highlightedIndex)
                            .id(cmd.id)
                            .onTapGesture { onSelect(cmd); isShowing = false }
                            .onHover { hovering in
                                if hovering { highlightedIndex = idx }
                            }
                    }
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(.textBackgroundColor))
                    .shadow(color: Color.black.opacity(0.25), radius: 12, y: 2)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.secondary.opacity(0.2), lineWidth: 0.5)
            )
            .onChange(of: query) { _ in
                // Reset highlight on filter change.
                highlightedIndex = 0
            }
            // ONE local-event monitor for all four navigation keys.
            // Previously each `.onKeyDown` attached its own monitor, so
            // the slash menu registered 4 independent NSEvent monitors
            // that all fired on every keydown in the app — conflicting
            // with other on-screen widgets' Return/Escape handling. The
            // single-monitor form only consumes events that match the
            // menu's key set and returns the event for everything else.
            .modifier(SlashMenuKeyHandler(
                isShowing: $isShowing,
                highlightedIndex: $highlightedIndex,
                filteredCount: filtered.count,
                onEnter: {
                    if filtered.indices.contains(highlightedIndex) {
                        onSelect(filtered[highlightedIndex])
                        isShowing = false
                    }
                }
            ))
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }

    private func row(_ cmd: AgentOSSlashCommand, highlighted: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: cmd.icon)
                .font(.system(size: 14))
                .foregroundStyle(Color.accentColor)
                .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(cmd.title)
                        .font(.subheadline.weight(.medium))
                    Text(cmd.slash)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color.secondary.opacity(0.1))
                        )
                }
                Text(cmd.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(highlighted ? Color.accentColor.opacity(0.12) : Color.clear)
        .contentShape(Rectangle())
    }
}

// MARK: - Consolidated key-down hook
//
// Registers ONE NSEvent monitor for the slash menu. Previously each
// key (↑ ↓ ⏎ Esc) had its own `.onKeyDown` modifier, which created
// four independent monitors and caused the menu to intercept events
// intended for other widgets (any other Return/Escape handler on
// screen saw the event swallowed). This version fires exactly one
// monitor while the menu is visible and returns nil only for keys
// the menu actually wants.

private enum SlashMenuKeyCode {
    static let upArrow:   UInt16 = 126
    static let downArrow: UInt16 = 125
    static let returnKey: UInt16 = 36
    static let escape:    UInt16 = 53
}

/// HIGH fix (deep-bug-hunt): the NSEvent monitor closure captured
/// `filteredCount` and `onEnter` by VALUE at .onAppear time. As the user
/// typed to filter, the closure still held the stale count/callback from
/// the original mount — pressing Enter could fire the wrong command.
/// Fix: store the live values in a reference-type box so the closure
/// always reads the current values.
private final class SlashMenuKeySnapshot {
    var filteredCount: Int
    var onEnter: () -> Void
    var highlightedIndex: Binding<Int>
    var isShowing: Binding<Bool>
    init(filteredCount: Int, onEnter: @escaping () -> Void,
         highlightedIndex: Binding<Int>, isShowing: Binding<Bool>) {
        self.filteredCount = filteredCount
        self.onEnter = onEnter
        self.highlightedIndex = highlightedIndex
        self.isShowing = isShowing
    }
}

private struct SlashMenuKeyHandler: ViewModifier {
    @Binding var isShowing: Bool
    @Binding var highlightedIndex: Int
    let filteredCount: Int
    let onEnter: () -> Void

    @State private var monitor: Any?
    @State private var snapshot: SlashMenuKeySnapshot?

    func body(content: Content) -> some View {
        content
            .onAppear {
                let snap = SlashMenuKeySnapshot(
                    filteredCount: filteredCount,
                    onEnter: onEnter,
                    highlightedIndex: $highlightedIndex,
                    isShowing: $isShowing
                )
                snapshot = snap
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    switch event.keyCode {
                    case SlashMenuKeyCode.upArrow:
                        guard snap.filteredCount > 0 else { return event }
                        snap.highlightedIndex.wrappedValue = max(0, snap.highlightedIndex.wrappedValue - 1)
                        return nil
                    case SlashMenuKeyCode.downArrow:
                        guard snap.filteredCount > 0 else { return event }
                        snap.highlightedIndex.wrappedValue = min(snap.filteredCount - 1, snap.highlightedIndex.wrappedValue + 1)
                        return nil
                    case SlashMenuKeyCode.returnKey:
                        snap.onEnter()
                        return nil
                    case SlashMenuKeyCode.escape:
                        snap.isShowing.wrappedValue = false
                        return nil
                    default:
                        return event
                    }
                }
            }
            .onChange(of: filteredCount) { newCount in
                snapshot?.filteredCount = newCount
                // Also refresh onEnter so the closure captures the latest
                // filtered list, not the one from .onAppear time.
                snapshot?.onEnter = onEnter
            }
            .onDisappear {
                if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
            }
    }
}
