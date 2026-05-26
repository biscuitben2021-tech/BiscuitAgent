import SwiftUI

/// IDE App View — Cursor-style three-pane layout: file tree on the left,
/// editor in the center with a tabbed PROBLEMS/CONSOLE strip at the bottom,
/// and a live preview pane on the right that mirrors the active tab.
///
/// The preview pane and console strip are independently toggleable so the
/// user can collapse them when they want maximum editor real estate.
struct IDEAppView: View {
    @EnvironmentObject var vmState: VMState
    @EnvironmentObject var codeApp: VMIDEApp
    @EnvironmentObject var chatVM: ChatViewModel
    /// Terminal output is surfaced in the bottom CONSOLE tab so the user
    /// can watch the agent's shell run without leaving the IDE.
    @EnvironmentObject var terminalApp: VMTerminalApp

    @State private var showHoverPopover: Bool = false
    @State private var hoverContent: LSPHover?
    @State private var hoverError: String?
    @State private var isLoadingHover: Bool = false

    @State private var showCompletionSheet: Bool = false
    @State private var completionItems: [LSPCompletionItem] = []
    @State private var completionError: String?
    @State private var isLoadingCompletion: Bool = false

    // MARK: Inline completion-as-you-type state
    //
    // When the user types inside the editor, a debounced LSP completion
    // request fires ~250ms after the last keystroke and the results are
    // rendered as a small floating list anchored at the caret. The text
    // view's command intercepts route ↑/↓/⏎/⎋ into the popover when it's
    // visible so the user can navigate / accept / dismiss without
    // leaving the keyboard. This is independent of the existing
    // "Complete" toolbar button + completion sheet — the sheet is the
    // explicit on-demand surface; this is the inline as-you-type one.
    @State private var inlineCompletionItems: [LSPCompletionItem] = []
    @State private var inlineSelectedIndex: Int = 0
    @State private var inlineCompletionVisible: Bool = false
    @State private var inlineCaretRect: CGRect = .zero
    @State private var inlineCompletionTask: Task<Void, Never>?
    @State private var lastOpenedTabPath: String?

    // MARK: Selection tracking (drives Cmd+K "edit selection")
    //
    // CodeTextView fires `onSelectionChange` whenever the user changes
    // the selection. We mirror it here so the Cmd+K hotkey can pre-fill
    // the chat with the selected snippet without round-tripping through
    // the NSTextView. Empty string means no selection — Cmd+K still
    // works and pre-fills with just the file path so the user can ask
    // for a whole-file change.
    @State private var selectedText: String = ""
    @State private var selectionStartLine: Int = 1
    @State private var selectionEndLine: Int = 1

    /// Cursor-like layout toggles. Default everything ON so first-launch
    /// users see the full IDE; collapsing reclaims that pane's space.
    @State private var showPreview: Bool = true
    @State private var showConsole: Bool = true
    /// Cursor-style chat sidebar on the rightmost column. Mirrors the
    /// active conversation so the user can chat about the code they're
    /// looking at without opening the main chat window.
    @State private var showChat: Bool = true
    /// Cmd+K-driven flash so the user sees the chat input was prefilled.
    /// We don't auto-send on Cmd+K — the user can edit the prefilled
    /// prompt before pressing return. The flash is a tiny overlay on the
    /// chat panel that fades out after ~1s.
    @State private var chatFlashAt: Date?
    /// Settings sheet binding required by `ChatSidebarView`. The sidebar
    /// surfaces a gear icon that opens it; we ignore the sheet here
    /// (the workspace's main chrome handles real settings) and just
    /// keep a placeholder binding so the view compiles.
    @State private var dummyShowSettings: Bool = false
    /// Which bottom strip tab is selected (Problems vs Console).
    @State private var bottomTab: BottomTab = .problems

    enum BottomTab: String, CaseIterable {
        case problems = "PROBLEMS"
        case console = "CONSOLE"
    }

    var body: some View {
        HSplitView {
            // Sidebar — file explorer
            sidebarView
                .frame(minWidth: 180, idealWidth: 220, maxWidth: 280)

            // Center — editor stack + tabbed bottom strip
            VStack(spacing: 0) {
                tabBar
                Divider()
                editorToolbar
                Divider()
                editorContent
                if showConsole {
                    Divider()
                    bottomPanel
                        .frame(height: 160)
                }
                statusBar
            }
            .frame(minWidth: 360)

            // Preview side pane — mirrors the active tab. Hidden when
            // `showPreview == false`, reclaimed by the editor.
            if showPreview {
                previewSidePane
                    .frame(minWidth: 260, idealWidth: 380, maxWidth: 600)
            }

            // Cursor-style chat sidebar — toggleable, default on.
            // Shares the active conversation with the main chat so a
            // question typed here lands in the same thread the user is
            // already having about the codebase.
            if showChat {
                ChatSidebarView(showSettings: $dummyShowSettings)
                    .frame(minWidth: 240, idealWidth: 300, maxWidth: 420)
                    .overlay(alignment: .topLeading) {
                        if chatFlashAt != nil {
                            chatPrefillFlash
                        }
                    }
            }
        }
        .sheet(isPresented: $showCompletionSheet) {
            completionSheet
        }
        // Cmd+K — pre-fill the chat with an "edit this selection"
        // prompt. The user can refine the prefilled text before sending.
        // The shortcut button is hidden — only the keystroke matters.
        .background {
            Button("", action: editSelectionInChat)
                .keyboardShortcut("k", modifiers: [.command])
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
    }

    /// Brief "Prefilled in chat" flash that animates in / out so the
    /// user sees what Cmd+K did. Driven by the `chatFlashAt` Date — a
    /// non-nil value means the flash is visible; an `.task(id:)`
    /// modifier on the view clears it after ~1.2s.
    private var chatPrefillFlash: some View {
        HStack(spacing: 4) {
            Image(systemName: "command")
                .font(.system(size: 9, weight: .bold))
            Text("K")
                .font(.system(size: 9, weight: .bold))
            Text("Prefilled — edit and press ↵")
                .font(.system(size: 10))
        }
        .foregroundColor(.white)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            Capsule().fill(Color.accentColor)
        )
        .padding(.top, 6)
        .padding(.leading, 12)
        .transition(.opacity.combined(with: .move(edge: .top)))
        .task(id: chatFlashAt) {
            guard chatFlashAt != nil else { return }
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            withAnimation(.easeInOut(duration: 0.25)) { chatFlashAt = nil }
        }
    }

    // MARK: - Cmd+K → "Edit selection in chat"

    /// Pre-fill the active conversation's input with an "edit this
    /// selection" prompt. Not auto-sent — the user typically refines
    /// "make this faster" / "rename this to camelCase" before pressing
    /// return. If there's no selection, prefill with a path-only prompt
    /// so the user can ask for a whole-file change.
    private func editSelectionInChat() {
        // Make sure the chat sidebar is visible so the user actually
        // sees the prefill.
        if !showChat { withAnimation(.easeInOut(duration: 0.16)) { showChat = true } }
        guard let tab = codeApp.editor.activeTab else {
            chatVM.inputText = "Edit the file I'm looking at: "
            chatFlashAt = Date()
            return
        }
        let path = tab.path
        let lang = tab.language ?? ""
        let trimmed = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            // No selection — just hand the path. The agent already has
            // file tools, so the user only has to describe the change.
            chatVM.inputText = "Edit `\(path)`: "
        } else {
            // Cap the prefill at a sane size so a 4k-line selection
            // doesn't drop a wall of code into the input field.
            let cap = 4000
            let snippet = trimmed.count <= cap
                ? trimmed
                : String(trimmed.prefix(cap)) + "\n…[truncated, see file]"
            let lineSpan = selectionStartLine == selectionEndLine
                ? "line \(selectionStartLine)"
                : "lines \(selectionStartLine)–\(selectionEndLine)"
            chatVM.inputText = """
            Edit `\(path)` (\(lineSpan)) — selected code:

            ```\(lang)
            \(snippet)
            ```

            What I want:
            """
        }
        chatFlashAt = Date()
    }

    // MARK: - Sidebar

    private var sidebarView: some View {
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
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)

            Divider()

            ScrollView {
                if let tree = vmState.fileTree, let children = tree.children {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(children) { node in
                            IDEFileNodeView(node: node, depth: 0) { path in
                                Task {
                                    if let content = try? await codeApp.bridge.readFile(path) {
                                        _ = codeApp.editor.openTab(path: path, content: content)
                                    }
                                }
                            }
                        }
                    }
                } else {
                    Text("No files")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding()
                }
            }
        }
        .background(Color(.controlBackgroundColor))
    }

    // MARK: - Tab Bar

    private var tabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                ForEach(Array(codeApp.editor.tabs.enumerated()), id: \.element.id) { index, tab in
                    HStack(spacing: 4) {
                        if tab.isDirty {
                            Circle()
                                .fill(Color.white)
                                .frame(width: 6, height: 6)
                        }
                        Text(tab.fileName)
                            .font(.system(size: 11))
                            .lineLimit(1)

                        Button(action: {
                            // BUG FIX: discard the (closed, wasDirty) tuple
                            // closeTab returns — Swift emits an unused-result
                            // warning otherwise.
                            _ = codeApp.editor.closeTab(path: tab.path, force: true)
                        }) {
                            Image(systemName: "xmark")
                                .font(.system(size: 8))
                        }
                        .buttonStyle(.plain)
                        .opacity(0.5)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(index == codeApp.editor.activeTabIndex
                        ? Color(.windowBackgroundColor)
                        : Color(.controlBackgroundColor))
                    .onTapGesture {
                        _ = codeApp.editor.focusTabByIndex(index)
                    }
                }
            }
        }
        .frame(height: 28)
        .background(Color(.controlBackgroundColor))
    }

    // MARK: - Editor Toolbar (LSP actions)

    private var editorToolbar: some View {
        HStack(spacing: 8) {
            if codeApp.languageServer != nil, let tab = codeApp.editor.activeTab {
                Button(action: { fetchHover(for: tab) }) {
                    Label("Hover", systemImage: "info.circle")
                        .font(.system(size: 11))
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(.borderless)
                .disabled(isLoadingHover)
                .popover(isPresented: $showHoverPopover, arrowEdge: .bottom) {
                    hoverPopoverContent
                }
                .help("Show hover information at the cursor (Ln \(tab.cursorLine), Col \(tab.cursorCol))")

                Button(action: { fetchCompletion(for: tab) }) {
                    Label("Complete", systemImage: "text.append")
                        .font(.system(size: 11))
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(.borderless)
                .disabled(isLoadingCompletion)
                .help("Fetch completion suggestions at the cursor")
            } else if codeApp.editor.activeTab == nil {
                Text("Open a file to use LSP features")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                Image(systemName: "slash.circle")
                    .foregroundColor(.secondary)
                Text("Language server unavailable")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Spacer()

            if isLoadingHover || isLoadingCompletion {
                ProgressView()
                    .scaleEffect(0.5)
                    .frame(width: 16, height: 16)
            }

            // Cursor-like layout toggles. Hide/show the bottom strip and
            // the right-hand preview pane independently so the user can
            // claim back screen real estate without losing the option.
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    showConsole.toggle()
                }
            } label: {
                Image(systemName: showConsole
                      ? "rectangle.bottomthird.inset.filled"
                      : "rectangle.bottomthird.inset.fill")
                    .font(.system(size: 11))
                    .foregroundColor(showConsole ? .accentColor : .secondary)
            }
            .buttonStyle(.plain)
            .help(showConsole ? "Hide bottom panel" : "Show bottom panel (Problems / Console)")
            .keyboardShortcut("j", modifiers: [.command])

            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    showPreview.toggle()
                }
            } label: {
                Image(systemName: showPreview
                      ? "sidebar.right"
                      : "sidebar.squares.right")
                    .font(.system(size: 11))
                    .foregroundColor(showPreview ? .accentColor : .secondary)
            }
            .buttonStyle(.plain)
            .help(showPreview ? "Hide preview pane" : "Show preview pane")
            .keyboardShortcut("p", modifiers: [.command, .option])

            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    showChat.toggle()
                }
            } label: {
                Image(systemName: showChat
                      ? "bubble.left.and.bubble.right.fill"
                      : "bubble.left.and.bubble.right")
                    .font(.system(size: 11))
                    .foregroundColor(showChat ? .accentColor : .secondary)
            }
            .buttonStyle(.plain)
            .help(showChat ? "Hide chat sidebar" : "Show chat sidebar")
            .keyboardShortcut("i", modifiers: [.command, .option])

            // Cmd+K shortcut hint — visible toolbar affordance for the
            // hidden global hotkey set up at the body level. Clicking it
            // does the same thing as pressing ⌘K.
            Button(action: editSelectionInChat) {
                HStack(spacing: 3) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10))
                    Text("Edit")
                        .font(.system(size: 10, weight: .medium))
                    Text("⌘K")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.accentColor.opacity(0.12))
                )
            }
            .buttonStyle(.plain)
            .help(selectedText.isEmpty
                  ? "Pre-fill the chat with a request to edit this file"
                  : "Pre-fill the chat with the selected snippet so you can ask for an edit (⌘K)")
        }
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(Color(.controlBackgroundColor))
    }

    private var hoverPopoverContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let hover = hoverContent {
                IDELSPHoverPopover(prefetched: hover)
            } else if isLoadingHover {
                ProgressView()
                    .padding(12)
            } else if let errorMessage = hoverError {
                Text(errorMessage)
                    .foregroundColor(.red)
                    .font(.caption)
                    .padding(12)
            } else {
                Text("(no hover information)")
                    .foregroundColor(.secondary)
                    .font(.caption)
                    .padding(12)
            }
        }
    }

    private var completionSheet: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Completions")
                    .font(.headline)
                Spacer()
                Button("Close") { showCompletionSheet = false }
                    .keyboardShortcut(.cancelAction)
            }
            .padding()

            Divider()

            if completionItems.isEmpty {
                if isLoadingCompletion {
                    ProgressView()
                        .padding()
                } else if let err = completionError {
                    Text(err)
                        .foregroundColor(.red)
                        .padding()
                } else {
                    Text("(no completions)")
                        .foregroundColor(.secondary)
                        .padding()
                }
            } else {
                List(completionItems) { item in
                    HStack(alignment: .top, spacing: 8) {
                        Text(item.kind.display)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(.white)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.7))
                            .cornerRadius(3)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.label)
                                .font(.system(size: 12, design: .monospaced))
                            if let detail = item.detail, !detail.isEmpty {
                                Text(detail)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .lineLimit(2)
                            }
                            if let docs = item.documentation, !docs.isEmpty {
                                Text(docs)
                                    .font(.caption2)
                                    .foregroundColor(.secondary.opacity(0.8))
                                    .lineLimit(3)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                .listStyle(.plain)
            }
        }
        .frame(minWidth: 420, idealWidth: 520, minHeight: 320, idealHeight: 480)
    }

    // MARK: - LSP Fetch Actions

    private func fetchHover(for tab: IDETab) {
        guard let server = codeApp.languageServer else { return }
        isLoadingHover = true
        hoverError = nil
        hoverContent = nil
        showHoverPopover = true

        let path = tab.path
        let line = max(0, tab.cursorLine - 1)
        let character = max(0, tab.cursorCol - 1)

        Task {
            defer {
                Task { @MainActor in self.isLoadingHover = false }
            }
            do {
                let result = try await server.hover(
                    relativePath: path,
                    line: line,
                    character: character
                )
                await MainActor.run {
                    self.hoverContent = result
                }
            } catch {
                await MainActor.run {
                    self.hoverError = error.localizedDescription
                }
            }
        }
    }

    private func fetchCompletion(for tab: IDETab) {
        guard let server = codeApp.languageServer else { return }
        isLoadingCompletion = true
        completionError = nil
        completionItems = []
        showCompletionSheet = true

        let path = tab.path
        let line = max(0, tab.cursorLine - 1)
        let character = max(0, tab.cursorCol - 1)

        Task {
            defer {
                Task { @MainActor in self.isLoadingCompletion = false }
            }
            do {
                let items = try await server.completion(
                    relativePath: path,
                    line: line,
                    character: character,
                    limit: 50
                )
                await MainActor.run {
                    self.completionItems = items
                }
            } catch {
                await MainActor.run {
                    self.completionError = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Editor Content

    private var editorContent: some View {
        Group {
            if codeApp.editor.activeTab != nil {
                ZStack(alignment: .topLeading) {
                    CodeTextView(
                        text: editorContentBinding,
                        isEditable: true,
                        language: codeApp.editor.activeTab?.language,
                        onCursorChange: { line, col, caretRect in
                            handleCursorChange(line: line, col: col, caretRect: caretRect)
                        },
                        onCommand: { command in
                            handleEditorCommand(command)
                        },
                        onSelectionChange: { text, startLine, _, endLine, _ in
                            selectedText = text
                            selectionStartLine = startLine
                            selectionEndLine = endLine
                        }
                    )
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
                    Image(systemName: "chevron.left.forwardslash.chevron.right")
                        .font(.system(size: 40))
                        .foregroundColor(.secondary.opacity(0.3))
                    Text("Open a file to start editing")
                        .foregroundColor(.secondary)
                    Text("Use the sidebar or ide_open tool")
                        .font(.caption)
                        .foregroundColor(.secondary.opacity(0.6))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    /// Two-way binding to the active tab's content. Reads via the editor
    /// state's `activeTab.content`; writes route through
    /// `IDEEditorState.updateActiveContent` so undo / dirty-flag / line-count
    /// invariants are kept consistent. Each write also schedules a
    /// debounced LSP `didChange` + completion request.
    private var editorContentBinding: Binding<String> {
        Binding(
            get: { codeApp.editor.activeTab?.content ?? "" },
            set: { newValue in
                codeApp.editor.updateActiveContent(newValue)
                scheduleInlineCompletion(for: newValue)
            }
        )
    }

    /// Floating completion list anchored at the caret. Mirrors the look of
    /// the on-demand `completionSheet` but compact and narrow so it doesn't
    /// occlude the editor body.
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

    // MARK: Inline completion plumbing

    /// Called when the active tab changes (or the editor first appears) so
    /// the language server is `didOpen`-notified for the file the user is
    /// about to edit. Without this, files opened via the sidebar (rather
    /// than via the agent's `code_open` tool) wouldn't be in the LSP's
    /// document set, and `textDocument/completion` would return nothing.
    private func syncTabOnAppearOrChange() {
        guard let tab = codeApp.editor.activeTab else { return }
        guard tab.path != lastOpenedTabPath else { return }
        lastOpenedTabPath = tab.path
        inlineCompletionVisible = false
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
        // Cursor moved without typing — hide a stale popover so it doesn't
        // float over an unrelated location.
        if inlineCompletionVisible {
            inlineCompletionVisible = false
            inlineCompletionItems = []
        }
    }

    /// Returns `true` if the popover swallowed the command. Otherwise
    /// `NSTextView` handles the key normally.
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

    /// Insert the chosen completion item at the cursor and dismiss the
    /// popover. `IDEEditorState.updateActiveContent` handles undo + dirty
    /// flagging; the binding write inside `editorContentBinding.set`
    /// re-triggers the debounce, but we explicitly cancel any in-flight
    /// completion request so the just-inserted text doesn't get a fresh
    /// popover on top of itself.
    private func acceptInlineCompletion(at index: Int) {
        guard index >= 0, index < inlineCompletionItems.count else { return }
        let item = inlineCompletionItems[index]
        guard let tab = codeApp.editor.activeTab else { return }

        // Compute the absolute character offset of the cursor in the
        // backing string so we can splice the insertText in.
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
        let stringIndex = updated.index(updated.startIndex, offsetBy: min(insertionPoint, updated.count))
        updated.insert(contentsOf: item.insertText, at: stringIndex)

        codeApp.editor.updateActiveContent(updated)

        inlineCompletionVisible = false
        inlineCompletionItems = []
        inlineCompletionTask?.cancel()

        // Notify LSP of the synthetic change without scheduling another
        // popover. The user can keep typing to trigger a new one.
        let path = tab.path
        Task {
            try? await codeApp.languageServer?.didChange(relativePath: path, text: updated)
        }
    }

    /// Debounce + fire LSP `didChange` and `completion` after `text` settles.
    /// Cancels the previous in-flight request — we only ever care about the
    /// most-recent state.
    private func scheduleInlineCompletion(for text: String) {
        inlineCompletionTask?.cancel()
        guard let server = codeApp.languageServer,
              let tab = codeApp.editor.activeTab else { return }
        let path = tab.path
        let line = max(0, tab.cursorLine - 1)
        let character = max(0, tab.cursorCol - 1)

        inlineCompletionTask = Task {
            // 250ms debounce — long enough that bursts of typing don't spam
            // the LSP, short enough that the suggestions feel responsive.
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
                        self.inlineCompletionVisible = false
                        self.inlineCompletionItems = []
                        return
                    }
                    self.inlineCompletionItems = items
                    self.inlineSelectedIndex = 0
                    self.inlineCompletionVisible = true
                }
            } catch {
                // LSP unavailable / language unsupported — silently swallow.
                // The on-demand "Complete" button is the surface where users
                // get a visible error.
            }
        }
    }

    // MARK: - Bottom Panel (tabbed: Problems / Console)

    /// Tabbed strip at the bottom of the editor. Replaces the previous
    /// single-purpose Problems pane with a tab switcher so the user can
    /// flip between LSP/agent diagnostics and the live terminal output
    /// without leaving the IDE — Cursor + VS Code parity.
    private var bottomPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            bottomTabBar
            Divider()
            Group {
                switch bottomTab {
                case .problems:
                    problemsTab
                case .console:
                    consoleTab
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
                        // Inline count badges so the user can see error/warn
                        // counts (Problems) or recent line count (Console)
                        // even when the tab isn't selected.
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
                    .background(
                        bottomTab == tab
                            ? Color(.windowBackgroundColor)
                            : Color.clear
                    )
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
                // LSP-published diagnostics for the active tab. The view
                // subscribes through `IDELanguageServer.diagnosticsStream`
                // and shows an empty/unavailable state when there's no
                // server or no tab.
                if let tab = codeApp.editor.activeTab {
                    IDELSPDiagnosticsView(
                        relativePath: tab.path,
                        languageServer: codeApp.languageServer
                    )
                    .id(tab.path)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                }

                // Keep the legacy custom-diagnostics list for entries
                // produced by the agent's `ide_diagnostic_add` tool —
                // these are independent of the LSP stream.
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
            }
        }
    }

    /// Read-only view of the agent's terminal session. Shares the same
    /// `VMTerminalApp` instance the workspace Terminal app + `terminal_run`
    /// MCP tool both use, so output streams in live as the agent runs
    /// commands. The user types commands in the actual Terminal window —
    /// this is purely a "watch what's happening" surface inside the IDE.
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

    /// Right-hand preview pane — mirrors the active editor tab through the
    /// universal `FilePreviewView`. Renders HTML files in WKWebView, images
    /// inline, markdown rendered, etc. Pop-out button opens a detached
    /// macOS window via `PreviewWindowManager`.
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

    // MARK: - Status Bar

    private var statusBar: some View {
        HStack(spacing: 12) {
            Text(codeApp.git.currentBranch)
                .font(.system(size: 10))

            Spacer()

            if let tab = codeApp.editor.activeTab {
                Text(tab.language ?? "plaintext")
                    .font(.system(size: 10))
                Text("Ln \(tab.cursorLine), Col \(tab.cursorCol)")
                    .font(.system(size: 10))
            }

            Text("UTF-8")
                .font(.system(size: 10))
        }
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background(Color.accentColor.opacity(0.8))
        .foregroundColor(.white)
    }
}

// MARK: - File Node View (for IDE sidebar)

struct IDEFileNodeView: View {
    let node: VMFileNode
    let depth: Int
    let onSelect: (String) -> Void

    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                if node.isDirectory {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8))
                        .foregroundColor(.secondary)
                        .frame(width: 10)
                } else {
                    Color.clear.frame(width: 10)
                }

                Image(systemName: node.isDirectory ? "folder.fill" : "doc.text")
                    .font(.system(size: 10))
                    .foregroundColor(node.isDirectory ? Color(hex: "#7F77DD") : .secondary)

                Text(node.name)
                    .font(.system(size: 11))
                    .lineLimit(1)

                Spacer()
            }
            .padding(.leading, CGFloat(depth) * 14 + 6)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
            .onTapGesture {
                if node.isDirectory {
                    isExpanded.toggle()
                } else {
                    onSelect(node.path)
                }
            }

            if isExpanded, let children = node.children {
                ForEach(children) { child in
                    IDEFileNodeView(node: child, depth: depth + 1, onSelect: onSelect)
                }
            }
        }
    }
}
