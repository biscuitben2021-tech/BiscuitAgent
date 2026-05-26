import SwiftUI

/// Fullscreen terminal overlay that takes over the entire app window.
/// Shows a black background with full terminal output, input bar at bottom,
/// and a minimal top bar with title, working directory, and exit button.
/// Press Esc to exit fullscreen mode.
struct FullscreenTerminalView: View {
    @EnvironmentObject var vmState: VMState
    @EnvironmentObject var terminalApp: VMTerminalApp

    @State private var commandInput = ""
    @State private var isSearching = false
    @State private var searchText = ""
    @FocusState private var isInputFocused: Bool

    // BUG FIX: cap visible rows to avoid TextKit stall (anti-pattern #5).
    private let maxVisibleLines = 2_000
    // BUG FIX: cap per-line text to avoid measuring megabyte-strings inline.
    private let maxLineChars = 4_096
    // BUG FIX: shared DateFormatter — allocating per-row at 60 FPS thrashes.
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider().background(Color.gray.opacity(0.3))
            outputArea
            Divider().background(Color.gray.opacity(0.3))
            inputBar
        }
        .background(Color.black)
        .onExitCommand { vmState.toggleTerminalFullscreen() }
        .onAppear { isInputFocused = true }
    }

    // MARK: - Top Bar

    private var topBar: some View {
        HStack(spacing: 12) {
            // Connection status dot
            Circle()
                .fill(vmState.linuxBridge?.isReady == true ? Color.green : Color.red)
                .frame(width: 8, height: 8)

            Image(systemName: "terminal.fill")
                .font(.system(size: 13))
                .foregroundColor(.green.opacity(0.8))

            Text("Terminal")
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .foregroundColor(.white.opacity(0.9))

            Text(terminalApp.workingDirectory)
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(.gray)
                .lineLimit(1)
                .truncationMode(.head)

            Spacer()

            // Search toggle
            Button {
                isSearching.toggle()
                if !isSearching { searchText = "" }
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundColor(isSearching ? .green : .gray)
            }
            .buttonStyle(.plain)
            .keyboardShortcut("f", modifiers: .command)

            // Exit fullscreen
            Button {
                vmState.toggleTerminalFullscreen()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                        .font(.system(size: 11))
                    Text("Exit")
                        .font(.system(size: 11))
                }
                .foregroundColor(.gray)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.white.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color(white: 0.08))
    }

    // MARK: - Output Area

    private var outputArea: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    if terminalApp.outputLines.isEmpty {
                        emptyState
                    }

                    ForEach(filteredLines) { line in
                        HStack(alignment: .top, spacing: 8) {
                            Text(timeString(line.timestamp))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.gray.opacity(0.4))
                                .frame(width: 70, alignment: .leading)

                            // BUG FIX: cap per-line render to avoid TextKit stall
                            // on a single huge line (e.g. cat of large file).
                            Text(cappedLineText(line.text))
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundColor(colorForKind(line.kind))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .id(line.id)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
            .background(Color.black)
            .onChange(of: terminalApp.outputLines.count) { _ in
                // BUG FIX: scroll target must be in the rendered set. When the
                // user is searching, the last raw output line may be filtered
                // out and `scrollTo` becomes a no-op against a stale ID.
                if let last = filteredLines.last {
                    withAnimation(.easeOut(duration: 0.1)) {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Biscuits AgentOS Terminal (Fullscreen)")
                .foregroundColor(.green.opacity(0.7))
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
            Text("Sandboxed zsh — typing here shares the same session as the agent.")
                .foregroundColor(.gray.opacity(0.6))
                .font(.system(size: 12, design: .monospaced))
            Text("Press Esc to exit fullscreen.")
                .foregroundColor(.gray.opacity(0.4))
                .font(.system(size: 11, design: .monospaced))
        }
        .padding(.bottom, 8)
    }

    // MARK: - Search Bar

    @ViewBuilder
    private var searchBar: some View {
        if isSearching {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundColor(.gray)
                TextField("Search output...", text: $searchText)
                    .font(.system(size: 12, design: .monospaced))
                    .textFieldStyle(.plain)
                    .foregroundColor(.white)
                Text("\(filteredLines.count) matches")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.gray)
                Button {
                    isSearching = false
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundColor(.gray)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(Color(white: 0.12))
        }
    }

    // MARK: - Input Bar

    private var inputBar: some View {
        VStack(spacing: 0) {
            searchBar

            HStack(spacing: 8) {
                Text(abbreviatedPath(terminalApp.workingDirectory))
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(.cyan.opacity(0.7))
                    .lineLimit(1)

                Text("$")
                    .font(.system(size: 13, weight: .bold, design: .monospaced))
                    .foregroundColor(.green)

                TextField("Enter command...", text: $commandInput)
                    .font(.system(size: 13, design: .monospaced))
                    .textFieldStyle(.plain)
                    .foregroundColor(.white)
                    .focused($isInputFocused)
                    .onSubmit { executeCommand() }

                Button { executeCommand() } label: {
                    Image(systemName: "return")
                        .font(.system(size: 12))
                        .foregroundColor(.green)
                }
                .buttonStyle(.plain)
                .disabled(commandInput.isEmpty)

                Button { terminalApp.clear() } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11))
                        .foregroundColor(.gray)
                }
                .buttonStyle(.plain)
                .help("Clear terminal (Cmd+K)")
                .keyboardShortcut("k", modifiers: .command)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color(white: 0.06))
        }
    }

    // MARK: - Helpers

    private func executeCommand() {
        let cmd = commandInput.trimmingCharacters(in: .whitespaces)
        guard !cmd.isEmpty else { return }
        commandInput = ""
        terminalApp.addToHistory(cmd)
        terminalApp.appendOutput("$ \(cmd)", kind: .input)

        // Same defense-in-depth gate the MCP `terminal_run` path applies.
        if let blockedReason = VMTerminalApp.validateCommand(cmd) {
            terminalApp.appendOutput("Command blocked: \(blockedReason)", kind: .error)
            return
        }

        Task {
            // Route through `interactiveExec` so this fullscreen surface
            // shares the same `AgentOSShellSession` as both the windowed
            // terminal AND the MCP `terminal_run` tool. Without this,
            // `cd` and `export` typed here are lost between commands.
            let result = await terminalApp.bridge.interactiveExec(cmd, timeout: 30)
            if !result.stdout.isEmpty {
                terminalApp.appendOutput(result.stdout, kind: result.exitCode == 0 ? .output : .error)
            } else if result.exitCode != 0 {
                // BUG FIX: silent non-zero exits left the pane blank for the
                // user. Surface a one-liner so the failure is visible.
                terminalApp.appendOutput("[exit \(result.exitCode)]", kind: .error)
            }
            if !result.workingDirectory.isEmpty {
                terminalApp.workingDirectory = result.workingDirectory
            }
        }
    }

    private var filteredLines: [VMTerminalApp.TerminalLine] {
        // BUG FIX: only render the most recent `maxVisibleLines` to avoid
        // a giant scrollback bringing TextKit to a crawl (anti-pattern #5).
        // Older lines remain in `terminalApp.outputLines` for export/search.
        let base: [VMTerminalApp.TerminalLine]
        if isSearching, !searchText.isEmpty {
            let query = searchText.lowercased()
            base = terminalApp.outputLines.filter { $0.text.lowercased().contains(query) }
        } else {
            base = terminalApp.outputLines
        }
        if base.count > maxVisibleLines {
            return Array(base.suffix(maxVisibleLines))
        }
        return base
    }

    /// BUG FIX: clamp the rendered substring so a single very long line
    /// (e.g. minified JSON dump) does not block layout.
    private func cappedLineText(_ text: String) -> String {
        if text.count <= maxLineChars { return text }
        return String(text.prefix(maxLineChars)) + " … [truncated]"
    }

    private func colorForKind(_ kind: VMTerminalApp.TerminalLine.Kind) -> Color {
        switch kind {
        case .input: return .green
        case .output: return .white.opacity(0.9)
        case .error: return .red
        case .system: return .yellow
        }
    }

    private func timeString(_ date: Date) -> String {
        // BUG FIX: use the cached formatter — instantiating one per row at
        // streaming rate burns ~20% main thread (DateFormatter is heavy).
        return Self.timeFormatter.string(from: date)
    }

    private func abbreviatedPath(_ path: String) -> String {
        // BUG FIX: original `hasPrefix("/root")` matched "/rootless" and
        // produced "~less" — require a path-component boundary after /root.
        if path == "/root" { return "~" }
        if path.hasPrefix("/root/") { return "~" + path.dropFirst(5) }
        return path
    }
}
