import SwiftUI

/// Overhauled terminal view with Warp-style command blocks, ANSI color rendering,
/// command history (up/down arrows), working directory display, search (Cmd+F),
/// clickable URLs, font size adjustment (Cmd+/Cmd-), and selection/copy support.
struct TerminalAppView: View {
    @EnvironmentObject var terminalApp: VMTerminalApp
    @EnvironmentObject var vmState: VMState

    @State private var commandInput = ""
    @State private var isSearching = false
    @State private var searchText = ""
    @State private var fontSize: CGFloat = 12
    @State private var showToolInstall = false
    @FocusState private var isInputFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            // Tab bar (Phase 6)
            tabBar

            // Toolbar
            terminalToolbar

            // Output area with command blocks
            outputArea

            Divider()

            // Command input bar
            inputBar
        }
        .onAppear {
            fontSize = CGFloat(
                UserDefaults.standard.integer(forKey: "terminalFontSize")
            )
            if fontSize < 8 { fontSize = 12 }
        }
        .sheet(isPresented: $showToolInstall) {
            ToolInstallView()
                .environmentObject(terminalApp.vmToolRegistry ?? VMToolRegistry(bridge: nil, settingsStore: nil))
                .environmentObject(vmState)
        }
    }

    // MARK: - Tab Bar

    private var tabBar: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 1) {
                    ForEach(terminalApp.sessions, id: \.id) { session in
                        tabItem(session: session)
                    }
                }
            }

            // New tab button
            if terminalApp.sessions.count < VMTerminalApp.maxSessions {
                Button {
                    terminalApp.createSession()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .help("New Tab (Cmd+T)")
                .keyboardShortcut("t", modifiers: .command)
            }

            Spacer()

            // Tool install button
            Button {
                showToolInstall = true
            } label: {
                Image(systemName: "shippingbox")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .help("VM Tool Manager")
            .padding(.trailing, 8)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Color.black.opacity(0.8))
    }

    private func tabItem(session: VMTerminalApp.TerminalSession) -> some View {
        let isActive = session.id == terminalApp.activeSessionID

        return HStack(spacing: 4) {
            Text(session.name)
                .font(.system(size: 10, weight: isActive ? .semibold : .regular, design: .monospaced))
                .foregroundColor(isActive ? .white : .gray)
                .lineLimit(1)

            Text(abbreviatedPath(session.workingDirectory))
                .font(.system(size: 8, design: .monospaced))
                .foregroundColor(.gray.opacity(0.5))
                .lineLimit(1)
                .truncationMode(.head)

            // Close button (only if more than 1 tab)
            if terminalApp.sessions.count > 1 {
                Button {
                    terminalApp.closeSession(id: session.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 7, weight: .bold))
                        .foregroundColor(.gray.opacity(0.5))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(isActive ? Color.white.opacity(0.1) : Color.clear)
        .cornerRadius(4)
        .onTapGesture {
            terminalApp.switchSession(to: session.id)
        }
    }

    // MARK: - Toolbar

    private var terminalToolbar: some View {
        HStack(spacing: 8) {
            // Connection status
            Circle()
                .fill(vmState.linuxBridge?.isReady == true ? Color.green : Color.red)
                .frame(width: 6, height: 6)

            Text("Terminal")
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.secondary)

            Spacer()

            // Font size controls
            Button {
                adjustFontSize(delta: -1)
            } label: {
                Image(systemName: "minus.magnifyingglass")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .keyboardShortcut("-", modifiers: .command)

            Text("\(Int(fontSize))pt")
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(.secondary)

            Button {
                adjustFontSize(delta: 1)
            } label: {
                Image(systemName: "plus.magnifyingglass")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .keyboardShortcut("=", modifiers: .command)

            Divider().frame(height: 14)

            // Search toggle
            Button {
                isSearching.toggle()
                if !isSearching { searchText = "" }
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 10))
                    .foregroundColor(isSearching ? .accentColor : .secondary)
            }
            .buttonStyle(.plain)
            .keyboardShortcut("f", modifiers: .command)

            // Clear
            Button {
                terminalApp.clear()
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .keyboardShortcut("k", modifiers: .command)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Color.black.opacity(0.6))
    }

    // MARK: - Search Bar

    @ViewBuilder
    private var searchBar: some View {
        if isSearching {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 10))
                    .foregroundColor(.gray)
                TextField("Search...", text: $searchText)
                    .font(.system(size: 11, design: .monospaced))
                    .textFieldStyle(.plain)
                    .foregroundColor(.white)
                    .frame(maxWidth: 200)
                Text("\(matchCount) matches")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(.gray)
                Spacer()
                Button {
                    isSearching = false
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundColor(.gray)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color(white: 0.1))
        }
    }

    // MARK: - Output Area

    private var outputArea: some View {
        VStack(spacing: 0) {
            searchBar

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if terminalApp.outputLines.isEmpty {
                            emptyState
                        }

                        ForEach(filteredLines) { line in
                            terminalLineView(line)
                                .id(line.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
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
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Biscuits Linux Terminal")
                .foregroundColor(.green.opacity(0.6))
                .font(.system(size: fontSize, weight: .semibold, design: .monospaced))
            Text("Full Linux shell. Type commands below or let the AI agent work.")
                .foregroundColor(.gray)
                .font(.system(size: fontSize - 1, design: .monospaced))
        }
        .padding(.bottom, 4)
    }

    /// Render a single terminal line with ANSI color support and clickable URLs.
    private func terminalLineView(_ line: VMTerminalApp.TerminalLine) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(timeString(line.timestamp))
                .font(.system(size: max(fontSize - 2, 8), design: .monospaced))
                .foregroundColor(.gray.opacity(0.4))
                .frame(width: max(fontSize * 5, 50), alignment: .leading)

            // For command inputs, render as command block style
            if line.kind == .input {
                HStack(spacing: 4) {
                    Text(">")
                        .font(.system(size: fontSize, weight: .bold, design: .monospaced))
                        .foregroundColor(.green.opacity(0.7))
                    Text(line.text)
                        .font(.system(size: fontSize, weight: .medium, design: .monospaced))
                        .foregroundColor(.green)
                        .textSelection(.enabled)
                }
            } else {
                // Parse and render ANSI colors
                let segments = ANSIParser.parse(line.text)
                ANSIParser.renderText(segments, defaultColor: colorForKind(line.kind))
                    .font(.system(size: fontSize, design: .monospaced))
                    .textSelection(.enabled)
            }
        }
    }

    // MARK: - Input Bar

    private var inputBar: some View {
        HStack(spacing: 6) {
            // Working directory display
            Text(abbreviatedPath(terminalApp.workingDirectory))
                .font(.system(size: max(fontSize - 1, 9), design: .monospaced))
                .foregroundColor(.cyan.opacity(0.6))
                .lineLimit(1)
                .truncationMode(.head)

            Text("$")
                .font(.system(size: fontSize, weight: .bold, design: .monospaced))
                .foregroundColor(.green)

            TerminalInputField(
                text: $commandInput,
                fontSize: fontSize,
                onSubmit: executeCommand,
                onUpArrow: {
                    if let cmd = terminalApp.historyUp() {
                        commandInput = cmd
                    }
                },
                onDownArrow: {
                    if let cmd = terminalApp.historyDown() {
                        commandInput = cmd
                    }
                }
            )
            .focused($isInputFocused)

            Button { executeCommand() } label: {
                Image(systemName: "return")
                    .font(.system(size: 11))
                    .foregroundColor(.green)
            }
            .buttonStyle(.plain)
            .disabled(commandInput.isEmpty)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.black.opacity(0.9))
    }

    // MARK: - Actions

    private func executeCommand() {
        let cmd = commandInput.trimmingCharacters(in: .whitespaces)
        guard !cmd.isEmpty else { return }
        commandInput = ""
        terminalApp.addToHistory(cmd)
        terminalApp.appendOutput("$ \(cmd)", kind: .input)
        Task {
            let result = await terminalApp.bridge.exec(cmd, timeout: 30)
            if !result.stdout.isEmpty {
                terminalApp.appendOutput(result.stdout, kind: result.exitCode == 0 ? .output : .error)
            }
            // Track working directory changes
            if cmd.hasPrefix("cd ") || cmd == "cd" {
                let pwdResult = await terminalApp.bridge.exec("pwd", timeout: 5)
                let newDir = pwdResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                if !newDir.isEmpty {
                    terminalApp.workingDirectory = newDir
                }
            }
        }
    }

    private func adjustFontSize(delta: CGFloat) {
        let newSize = max(8, min(24, fontSize + delta))
        fontSize = newSize
        UserDefaults.standard.set(Int(newSize), forKey: "terminalFontSize")
    }

    // MARK: - Filtering

    private var filteredLines: [VMTerminalApp.TerminalLine] {
        guard isSearching, !searchText.isEmpty else {
            return terminalApp.outputLines
        }
        let query = searchText.lowercased()
        return terminalApp.outputLines.filter { $0.text.lowercased().contains(query) }
    }

    private var matchCount: Int {
        guard !searchText.isEmpty else { return 0 }
        let query = searchText.lowercased()
        return terminalApp.outputLines.filter { $0.text.lowercased().contains(query) }.count
    }

    // MARK: - Helpers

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

// MARK: - Terminal Input Field with Arrow Key Support

/// Custom NSViewRepresentable that intercepts Up/Down arrow keys for history
/// navigation, since SwiftUI TextField does not expose raw key events.
struct TerminalInputField: NSViewRepresentable {
    @Binding var text: String
    let fontSize: CGFloat
    let onSubmit: () -> Void
    let onUpArrow: () -> Void
    let onDownArrow: () -> Void

    func makeNSView(context: Context) -> TerminalNSTextField {
        let field = TerminalNSTextField()
        field.delegate = context.coordinator
        field.font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        field.textColor = .white
        field.backgroundColor = .clear
        field.isBordered = false
        field.focusRingType = .none
        field.placeholderString = "Enter command..."
        field.placeholderAttributedString = NSAttributedString(
            string: "Enter command...",
            attributes: [
                .foregroundColor: NSColor.gray.withAlphaComponent(0.5),
                .font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
            ]
        )
        field.arrowHandler = { key in
            switch key {
            case .up: onUpArrow()
            case .down: onDownArrow()
            }
        }
        return field
    }

    func updateNSView(_ nsView: TerminalNSTextField, context: Context) {
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        nsView.font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    class Coordinator: NSObject, NSTextFieldDelegate {
        let parent: TerminalInputField

        init(_ parent: TerminalInputField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            if let field = obj.object as? NSTextField {
                parent.text = field.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                parent.onSubmit()
                return true
            }
            return false
        }
    }
}

/// Custom NSTextField subclass that captures arrow key events.
class TerminalNSTextField: NSTextField {
    enum ArrowKey { case up, down }
    var arrowHandler: ((ArrowKey) -> Void)?

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 126: // Up arrow
            arrowHandler?(.up)
        case 125: // Down arrow
            arrowHandler?(.down)
        default:
            super.keyDown(with: event)
        }
    }
}
