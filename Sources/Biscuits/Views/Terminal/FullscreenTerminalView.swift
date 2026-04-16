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

                            Text(line.text)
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
                if let last = terminalApp.outputLines.last {
                    withAnimation(.easeOut(duration: 0.1)) {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Biscuits Linux Terminal (Fullscreen)")
                .foregroundColor(.green.opacity(0.7))
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
            Text("Full Linux shell. Type commands below or let the AI agent work.")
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
        terminalApp.appendOutput("$ \(cmd)", kind: .input)
        Task {
            let result = await terminalApp.bridge.exec(cmd, timeout: 30)
            if !result.stdout.isEmpty {
                terminalApp.appendOutput(result.stdout, kind: result.exitCode == 0 ? .output : .error)
            }
        }
    }

    private var filteredLines: [VMTerminalApp.TerminalLine] {
        guard isSearching, !searchText.isEmpty else {
            return terminalApp.outputLines
        }
        let query = searchText.lowercased()
        return terminalApp.outputLines.filter { $0.text.lowercased().contains(query) }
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
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: date)
    }

    private func abbreviatedPath(_ path: String) -> String {
        if path.hasPrefix("/root") {
            return "~" + path.dropFirst(5)
        }
        return path
    }
}
