import SwiftUI
import UniformTypeIdentifiers

/// VS Code-like IDE surface inside the workspace.
/// Three panes: file explorer (left), tabbed editor (center), agent chat (right).
struct CodeEditorAppView: View {
    @EnvironmentObject var codeApp: VMIDEApp
    @EnvironmentObject var vmState: VMState

    @State private var dummyShowSettings = false
    @State private var saveError: String? = nil

    var body: some View {
        HSplitView {
            explorerPane
                .frame(minWidth: 160, idealWidth: 200, maxWidth: 280)

            editorPane
                .frame(minWidth: 320)

            ChatSidebarView(showSettings: $dummyShowSettings)
                .frame(minWidth: 240, idealWidth: 280, maxWidth: 360)
        }
        .background(saveShortcut)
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
            editorBody
            Divider()
            statusBar
        }
    }

    @ViewBuilder
    private var editorBody: some View {
        if let tab = codeApp.editor.activeTab {
            HStack(spacing: 0) {
                lineNumbers(for: tab.content)
                    .frame(width: 44)
                    .background(Color(.controlBackgroundColor).opacity(0.5))
                Divider()
                TextEditor(text: editorBinding)
                    .font(.system(size: 12, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .background(Color(.textBackgroundColor))
                    .id(tab.id)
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
            set: { codeApp.editor.updateActiveContent($0) }
        )
    }

    private func lineNumbers(for content: String) -> some View {
        let lineCount = max(1, content.components(separatedBy: "\n").count)
        return ScrollView(showsIndicators: false) {
            VStack(alignment: .trailing, spacing: 0) {
                ForEach(1...lineCount, id: \.self) { num in
                    Text("\(num)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary.opacity(0.5))
                        .frame(height: 16)
                }
            }
            .padding(.trailing, 6)
            .padding(.top, 8)
        }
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
