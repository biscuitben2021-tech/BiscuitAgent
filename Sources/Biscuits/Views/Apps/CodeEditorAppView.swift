import SwiftUI
import UniformTypeIdentifiers

/// Cursor-style IDE surface inside the workspace.
/// Four optional panes:
///   * File explorer (left)
///   * Tabbed editor with a bottom Problems/Console strip (center)
///   * Live preview side pane (right of editor) — mirrors active tab,
///     "pop out" button detaches into its own NSWindow
///   * Agent chat sidebar (rightmost) — collapsible
///
/// Each non-editor pane is independently toggleable via toolbar buttons +
/// keyboard shortcuts so the user can claim screen real estate without
/// losing the option.
struct CodeEditorAppView: View {
    @EnvironmentObject var codeApp: VMIDEApp
    @EnvironmentObject var vmState: VMState
    /// Terminal output is surfaced in the bottom CONSOLE tab so the user
    /// can watch the agent's shell run without leaving the IDE.
    @EnvironmentObject var terminalApp: VMTerminalApp

    @State private var dummyShowSettings = false
    @State private var saveError: String? = nil
    @State private var inlineCompletionItems: [LSPCompletionItem] = []
    @State private var inlineSelectedIndex: Int = 0
    @State private var inlineCompletionVisible: Bool = false
    @State private var inlineCaretRect: CGRect = .zero
    @State private var inlineCompletionTask: Task<Void, Never>?
    @State private var lastOpenedTabPath: String?

    /// Cursor-like layout toggles. Default to: preview on, console on,
    /// chat sidebar on. The user can collapse any of them; their state
    /// persists for the lifetime of the view.
    @State private var showPreview: Bool = true
    @State private var showConsole: Bool = true
    @State private var showChat: Bool = true
    @State private var bottomTab: BottomTab = .problems

    enum BottomTab: String, CaseIterable {
        case problems = "PROBLEMS"
        case console = "CONSOLE"
    }

    var body: some View {
        HSplitView {
            explorerPane
                .frame(minWidth: 160, idealWidth: 200, maxWidth: 280)

            editorPane
                .frame(minWidth: 320)

            if showPreview {
                previewSidePane
                    .frame(minWidth: 260, idealWidth: 360, maxWidth: 600)
            }

            if showChat {
                ChatSidebarView(showSettings: $dummyShowSettings)
                    .frame(minWidth: 240, idealWidth: 280, maxWidth: 360)
            }
        }
        .background(saveShortcut)
        .onDisappear {
            inlineCompletionTask?.cancel()
        }
    }

    // MARK: - Explorer Pane

    private var explorerPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("EXPLORER")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.secondary)
                Spacer()
                Button(action: { vmState.refreshFileTree() }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10))
                }
                .buttonStyle(.plain)
                .help("Refresh file tree")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)

            Divider()

            ScrollView {
                if let tree = vmState.fileTree, let children = tree.children, !children.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(children) { node in
                            IDEFileNodeView(node: node, depth: 0) { path in
                                openFile(path: path)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                } else {
                    VStack(spacing: 6) {
                        Text("No files")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Button("Refresh") { vmState.refreshFileTree() }
                            .font(.caption2)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 16)
                }
            }
        }
        .background(Color(.controlBackgroundColor))
    }

    private func openFile(path: String) {
        Task { @MainActor in
            if let content = try? await codeApp.bridge.readFile(path) {
                _ = codeApp.editor.openTab(path: path, content: content)
            }
        }
    }

    // MARK: - Editor Pane

    private var editorPane: some View {
        VStack(spacing: 0) {
            tabBar
            Divider()
            editorActions
            Divider()
            editorBody
            if showConsole {
                Divider()
                bottomPanel
                    .frame(height: 160)
            }
            Divider()
            statusBar
        }
    }

    /// Compact strip above the editor body — shows the active path on the
    /// left and pane-toggle buttons on the right. Mirrors Cursor's title-bar
    /// affordances: one click hides/shows the bottom panel, preview, or
    /// chat sidebar without leaving the keyboard.
    private var editorActions: some View {
        HStack(spacing: 10) {
            if let tab = codeApp.editor.activeTab {
                Image(systemName: "doc.text")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                Text(tab.path)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            } else {
                Text("No file open")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }

            Spacer()

            // Pop-out preview: opens the active tab in its own NSWindow.
            // Disabled when no file is selected.
            Button {
                if let tab = codeApp.editor.activeTab {
                    PreviewWindowManager.open(
                        source: .vmPath(tab.path),
                        vmState: vmState
                    )
                }
            } label: {
                Image(systemName: "arrow.up.forward.app")
                    .font(.system(size: 11))
                    .foregroundColor(codeApp.editor.activeTab == nil ? .secondary.opacity(0.5) : .secondary)
            }
            .buttonStyle(.plain)
            .disabled(codeApp.editor.activeTab == nil)
            .help("Open the active file in a detached preview window")

            Divider()
                .frame(height: 14)

            paneToggle(
                isOn: showConsole,
                onIcon: "rectangle.bottomthird.inset.filled",
                offIcon: "rectangle.bottomthird.inset.fill",
                helpOn: "Hide bottom panel",
                helpOff: "Show bottom panel (Problems / Console)",
                key: "j"
            ) {
                withAnimation(.easeInOut(duration: 0.16)) { showConsole.toggle() }
            }

            paneToggle(
                isOn: showPreview,
                onIcon: "sidebar.right",
                offIcon: "sidebar.squares.right",
                helpOn: "Hide preview pane",
                helpOff: "Show preview pane",
                key: "p",
                modifiers: [.command, .option]
            ) {
                withAnimation(.easeInOut(duration: 0.16)) { showPreview.toggle() }
            }

            paneToggle(
                isOn: showChat,
                onIcon: "bubble.left.and.bubble.right.fill",
                offIcon: "bubble.left.and.bubble.right",
                helpOn: "Hide chat sidebar",
                helpOff: "Show chat sidebar",
                key: "i",
                modifiers: [.command, .option]
            ) {
                withAnimation(.easeInOut(duration: 0.16)) { showChat.toggle() }
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
        .background(Color(.controlBackgroundColor).opacity(0.5))
    }

    /// Tiny helper that builds a toggle button with the right icon + help
    /// text + shortcut. Avoids repeating the same eight lines four times
    /// across the editorActions strip.
    private func paneToggle(
        isOn: Bool,
        onIcon: String,
        offIcon: String,
        helpOn: String,
        helpOff: String,
        key: KeyEquivalent,
        modifiers: EventModifiers = [.command],
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: isOn ? onIcon : offIcon)
                .font(.system(size: 11))
                .foregroundColor(isOn ? .accentColor : .secondary)
        }
        .buttonStyle(.plain)
        .help(isOn ? helpOn : helpOff)
        .keyboardShortcut(key, modifiers: modifiers)
    }

    @ViewBuilder
    private var editorBody: some View {
        if let tab = codeApp.editor.activeTab {
            ZStack(alignment: .topLeading) {
                CodeTextView(
                    text: editorBinding,
                    isEditable: true,
                    language: tab.language,
                    onCursorChange: { line, col, caretRect in
                        handleCursorChange(line: line, col: col, caretRect: caretRect)
                    },
                    onCommand: { command in
                        handleEditorCommand(command)
                    }
                )
                .id(tab.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onAppear { syncTabOnAppearOrChange() }
                .onChange(of: codeApp.editor.activeTabIndex) { _ in
                    syncTabOnAppearOrChange()
                }

                if inlineCompletionVisible && !inlineCompletionItems.isEmpty {
                    inlineCompletionPopover
                        .offset(
                            x: max(0, inlineCaretRect.origin.x),
                            y: max(0, inlineCaretRect.maxY + 4)
                        )
                        .allowsHitTesting(true)
                }
            }
        } else {
            VStack(spacing: 12) {
                Spacer()
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .font(.system(size: 40))
                    .foregroundColor(.secondary.opacity(0.3))
                Text("No file open")
                    .foregroundColor(.secondary)
                Text("Pick a file from the explorer or ask the agent to open one")
                    .font(.caption)
                    .foregroundColor(.secondary.opacity(0.6))
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var editorBinding: Binding<String> {
        Binding(
            get: { codeApp.editor.activeTab?.content ?? "" },
            set: { newValue in
                codeApp.editor.updateActiveContent(newValue)
                scheduleInlineCompletion(for: newValue)
            }
        )
    }

    private var inlineCompletionPopover: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(inlineCompletionItems.prefix(8).enumerated()), id: \.element.id) { index, item in
                HStack(alignment: .top, spacing: 6) {
                    Text(item.kind.display)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(.white)
                        .padding(.horizontal, 3)
                        .padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.7))
                        .cornerRadius(2)
                    Text(item.label)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(index == inlineSelectedIndex ? .white : .primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let detail = item.detail, !detail.isEmpty {
                        Text(detail)
                            .font(.system(size: 10))
                            .foregroundColor(index == inlineSelectedIndex ? .white.opacity(0.8) : .secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(index == inlineSelectedIndex ? Color.accentColor : Color.clear)
                .contentShape(Rectangle())
                .onTapGesture { acceptInlineCompletion(at: index) }
            }
        }
        .frame(width: 360)
        .background(Color(.controlBackgroundColor))
        .overlay(
            RoundedRectangle(cornerRadius: 4)
                .strokeBorder(Color.secondary.opacity(0.3), lineWidth: 1)
        )
        .cornerRadius(4)
        .shadow(radius: 4)
    }

    private func syncTabOnAppearOrChange() {
        guard let tab = codeApp.editor.activeTab else { return }
        guard tab.path != lastOpenedTabPath else { return }
        lastOpenedTabPath = tab.path
        inlineCompletionVisible = false
        inlineCompletionItems = []
        inlineCompletionTask?.cancel()

        let path = tab.path
        let content = tab.content
        Task {
            try? await codeApp.languageServer?.didOpen(relativePath: path, text: content)
        }
    }

    private func handleCursorChange(line: Int, col: Int, caretRect: CGRect) {
        if codeApp.editor.activeTabIndex >= 0,
           codeApp.editor.activeTabIndex < codeApp.editor.tabs.count {
            codeApp.editor.tabs[codeApp.editor.activeTabIndex].cursorLine = line
            codeApp.editor.tabs[codeApp.editor.activeTabIndex].cursorCol = col
        }

        inlineCaretRect = caretRect
        if inlineCompletionVisible {
            inlineCompletionVisible = false
            inlineCompletionItems = []
        }
    }

    private func handleEditorCommand(_ command: CodeTextView.Command) -> Bool {
        guard inlineCompletionVisible, !inlineCompletionItems.isEmpty else { return false }

        switch command {
        case .moveUp:
            inlineSelectedIndex = max(0, inlineSelectedIndex - 1)
            return true
        case .moveDown:
            let cap = min(inlineCompletionItems.count, 8) - 1
            inlineSelectedIndex = min(cap, inlineSelectedIndex + 1)
            return true
        case .accept:
            acceptInlineCompletion(at: inlineSelectedIndex)
            return true
        case .cancel:
            inlineCompletionVisible = false
            inlineCompletionItems = []
            return true
        }
    }

    private func acceptInlineCompletion(at index: Int) {
        guard index >= 0, index < inlineCompletionItems.count else { return }
        guard let tab = codeApp.editor.activeTab else { return }

        let item = inlineCompletionItems[index]
        let nsString = tab.content as NSString
        let line = max(1, tab.cursorLine)
        let col = max(1, tab.cursorCol)
        var charIndex = 0
        var currentLine = 1

        while currentLine < line, charIndex < nsString.length {
            if nsString.character(at: charIndex) == 10 { currentLine += 1 }
            charIndex += 1
        }

        let safeColOffset = min(col - 1, nsString.length - charIndex)
        let insertionPoint = charIndex + max(0, safeColOffset)
        var updated = tab.content
        let stringIndex = stringIndex(in: updated, utf16Offset: insertionPoint)
        updated.insert(contentsOf: item.insertText, at: stringIndex)

        codeApp.editor.updateActiveContent(updated)
        inlineCompletionVisible = false
        inlineCompletionItems = []
        inlineCompletionTask?.cancel()

        let path = tab.path
        Task {
            try? await codeApp.languageServer?.didChange(relativePath: path, text: updated)
        }
    }

    private func scheduleInlineCompletion(for text: String) {
        inlineCompletionTask?.cancel()
        guard let server = codeApp.languageServer,
              let tab = codeApp.editor.activeTab else { return }

        let path = tab.path
        let line = max(0, tab.cursorLine - 1)
        let character = max(0, tab.cursorCol - 1)

        inlineCompletionTask = Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if Task.isCancelled { return }

            try? await server.didChange(relativePath: path, text: text)
            if Task.isCancelled { return }

            do {
                let items = try await server.completion(
                    relativePath: path,
                    line: line,
                    character: character,
                    limit: 12
                )
                if Task.isCancelled { return }
                await MainActor.run {
                    if items.isEmpty {
                        inlineCompletionVisible = false
                        inlineCompletionItems = []
                    } else {
                        inlineCompletionItems = items
                        inlineSelectedIndex = 0
                        inlineCompletionVisible = true
                    }
                }
            } catch {
                await MainActor.run {
                    inlineCompletionVisible = false
                    inlineCompletionItems = []
                }
            }
        }
    }

    private func stringIndex(in text: String, utf16Offset: Int) -> String.Index {
        let safeOffset = max(0, min(utf16Offset, text.utf16.count))
        let utf16Index = text.utf16.index(text.utf16.startIndex, offsetBy: safeOffset)
        return String.Index(utf16Index, within: text) ?? text.endIndex
    }

    // MARK: - Tab Bar

    private var tabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                ForEach(Array(codeApp.editor.tabs.enumerated()), id: \.element.id) { index, tab in
                    tabItem(tab: tab, index: index)
                        .onDrag {
                            NSItemProvider(object: tab.id.uuidString as NSString)
                        }
                        .onDrop(
                            of: [UTType.text],
                            delegate: TabDropDelegate(targetID: tab.id, codeApp: codeApp)
                        )
                }
            }
        }
        .frame(height: 30)
        .background(Color(.controlBackgroundColor))
    }

    private func tabItem(tab: IDETab, index: Int) -> some View {
        let isActive = index == codeApp.editor.activeTabIndex
        return HStack(spacing: 6) {
            if tab.isDirty {
                Circle()
                    .fill(Color(hex: "#7F77DD"))
                    .frame(width: 6, height: 6)
            }
            Text(tab.fileName)
                .font(.system(size: 11))
                .lineLimit(1)
                .foregroundColor(isActive ? .primary : .secondary)
            Button(action: {
                _ = codeApp.editor.closeTab(path: tab.path, force: true)
            }) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .opacity(isActive ? 0.8 : 0.4)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(isActive ? Color(.windowBackgroundColor) : Color(.controlBackgroundColor).opacity(0.6))
        .overlay(alignment: .trailing) {
            if !isActive {
                Rectangle()
                    .fill(Color.secondary.opacity(0.15))
                    .frame(width: 1)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            _ = codeApp.editor.focusTabByIndex(index)
        }
    }

    // MARK: - Status Bar

    private var statusBar: some View {
        HStack(spacing: 12) {
            if !codeApp.git.currentBranch.isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 9))
                    Text(codeApp.git.currentBranch)
                        .font(.system(size: 10))
                }
            }

            Spacer()

            if let tab = codeApp.editor.activeTab {
                if let lang = tab.language {
                    Text(lang)
                        .font(.system(size: 10))
                }
                Text("Ln \(tab.cursorLine), Col \(tab.cursorCol)")
                    .font(.system(size: 10))
                if tab.isDirty {
                    Text("●")
                        .font(.system(size: 10))
                        .foregroundColor(.white)
                }
            }

            Text("UTF-8")
                .font(.system(size: 10))

            if let err = saveError {
                Text(err)
                    .font(.system(size: 10))
                    .foregroundColor(.red)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background(Color.accentColor.opacity(0.8))
        .foregroundColor(.white)
    }

    // MARK: - Bottom Panel (Problems / Console)

    /// Tabbed bottom strip — Problems on the left, Console on the right.
    /// The Console tab streams `terminalApp.outputLines`, which is the same
    /// buffer the workspace Terminal app + the agent's `terminal_run` MCP
    /// tool both write into; that means user can watch the agent run a
    /// `npm run dev` from inside the editor.
    private var bottomPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            bottomTabBar
            Divider()
            Group {
                switch bottomTab {
                case .problems: problemsTab
                case .console:  consoleTab
                }
            }
        }
    }

    private var bottomTabBar: some View {
        HStack(spacing: 0) {
            ForEach(BottomTab.allCases, id: \.self) { tab in
                Button {
                    bottomTab = tab
                } label: {
                    HStack(spacing: 4) {
                        Text(tab.rawValue)
                            .font(.system(size: 10, weight: bottomTab == tab ? .semibold : .regular))
                            .foregroundColor(bottomTab == tab ? .primary : .secondary)
                        if tab == .problems {
                            let errs = codeApp.diagnostics.errorCount
                            let warns = codeApp.diagnostics.warningCount
                            if errs > 0 {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 9))
                                    .foregroundColor(.red)
                                Text("\(errs)").font(.system(size: 9))
                            }
                            if warns > 0 {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 9))
                                    .foregroundColor(.yellow)
                                Text("\(warns)").font(.system(size: 9))
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(bottomTab == tab ? Color(.windowBackgroundColor) : Color.clear)
                    .overlay(alignment: .bottom) {
                        Rectangle()
                            .fill(bottomTab == tab ? Color.accentColor : Color.clear)
                            .frame(height: 2)
                    }
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .background(Color(.controlBackgroundColor))
    }

    private var problemsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                if let tab = codeApp.editor.activeTab {
                    IDELSPDiagnosticsView(
                        relativePath: tab.path,
                        languageServer: codeApp.languageServer
                    )
                    .id(tab.path)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                }
                ForEach(codeApp.diagnostics.diagnostics) { d in
                    HStack(spacing: 4) {
                        Image(systemName: d.severity == .error ? "xmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundColor(d.severity == .error ? .red : .yellow)
                        Text("\(d.path):\(d.line)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(.secondary)
                        Text(d.message)
                            .font(.system(size: 10))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 1)
                }
                if codeApp.diagnostics.diagnostics.isEmpty && codeApp.editor.activeTab == nil {
                    Text("Open a file to see problems.")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .padding(8)
                }
            }
        }
    }

    /// Live, read-only mirror of the terminal output buffer. Last 120 lines
    /// only — older history is still in the Terminal app proper.
    private var consoleTab: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    if terminalApp.outputLines.isEmpty {
                        HStack {
                            Image(systemName: "terminal")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary.opacity(0.6))
                            Text("Console is quiet — open the Terminal app to run a command.")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                        .padding(8)
                    } else {
                        ForEach(terminalApp.outputLines.suffix(120)) { line in
                            HStack(alignment: .top, spacing: 6) {
                                Text(consoleTimeString(line.timestamp))
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundColor(.gray.opacity(0.5))
                                    .frame(width: 56, alignment: .leading)
                                Text(line.text)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundColor(consoleColor(line.kind))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .id(line.id)
                            .padding(.horizontal, 8)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            .background(Color.black.opacity(0.92))
            .onChange(of: terminalApp.outputLines.count) { _ in
                if let last = terminalApp.outputLines.last {
                    withAnimation(.easeOut(duration: 0.1)) {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
        }
    }

    private func consoleColor(_ kind: VMTerminalApp.TerminalLine.Kind) -> Color {
        switch kind {
        case .input:  return .green
        case .output: return .white.opacity(0.85)
        case .error:  return .red
        case .system: return .yellow
        }
    }

    private func consoleTimeString(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: date)
    }

    // MARK: - Preview Side Pane

    /// Right-of-editor preview pane — mirrors the active tab through the
    /// universal `FilePreviewView`. HTML files render via `WebsitePreviewPane`,
    /// images inline, markdown rendered, etc. The pop-out button hands the
    /// same source to `PreviewWindowManager` so the user can detach the
    /// preview into a free-floating window.
    private var previewSidePane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "eye")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                Text("PREVIEW")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.secondary)

                if let tab = codeApp.editor.activeTab {
                    Text("·")
                        .foregroundColor(.secondary.opacity(0.5))
                    Text(tab.fileName)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer()

                if let tab = codeApp.editor.activeTab {
                    Button {
                        PreviewWindowManager.open(
                            source: .vmPath(tab.path),
                            vmState: vmState
                        )
                    } label: {
                        Image(systemName: "arrow.up.forward.app")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Pop out preview into its own window")
                }

                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        showPreview = false
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(.secondary.opacity(0.7))
                }
                .buttonStyle(.plain)
                .help("Hide preview pane")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(.controlBackgroundColor))

            Divider()

            Group {
                if let tab = codeApp.editor.activeTab {
                    FilePreviewView(source: .vmPath(tab.path), showsHeader: false)
                        .id(tab.path)
                } else {
                    FilePreviewPlaceholder(
                        systemImage: "eye",
                        title: "Open a file to see a live preview"
                    )
                }
            }
        }
        .background(Color(.windowBackgroundColor))
    }

    // MARK: - Save (Cmd-S)

    private var saveShortcut: some View {
        Button("Save") { saveActiveTab() }
            .keyboardShortcut("s", modifiers: .command)
            .opacity(0)
            .frame(width: 0, height: 0)
    }

    private func saveActiveTab() {
        guard let tab = codeApp.editor.activeTab else { return }
        Task { @MainActor in
            do {
                try await codeApp.bridge.writeFile(tab.path, content: tab.content)
                codeApp.editor.markSaved(path: tab.path)
                saveError = nil
            } catch {
                saveError = "Save failed: \(error.localizedDescription)"
            }
        }
    }
}

// MARK: - Tab Drop Delegate

private struct TabDropDelegate: DropDelegate {
    let targetID: UUID
    let codeApp: VMIDEApp

    func dropEntered(info: DropInfo) {
        guard let provider = info.itemProviders(for: [UTType.text]).first else { return }
        provider.loadObject(ofClass: NSString.self) { obj, _ in
            guard let s = obj as? String, let sourceID = UUID(uuidString: s) else { return }
            DispatchQueue.main.async {
                guard let from = codeApp.editor.tabs.firstIndex(where: { $0.id == sourceID }),
                      let to = codeApp.editor.tabs.firstIndex(where: { $0.id == targetID }),
                      from != to else { return }
                codeApp.editor.moveTab(from: from, to: to)
            }
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool { true }
}
