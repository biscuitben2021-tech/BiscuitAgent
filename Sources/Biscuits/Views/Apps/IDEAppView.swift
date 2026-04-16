import SwiftUI

/// IDE App View — renders the VS Code-like IDE interface in the GUI window.
/// Uses the VMIDEApp's readableState() for text mode, but provides a native
/// SwiftUI editor experience for the GUI layer.
struct IDEAppView: View {
    @EnvironmentObject var vmState: VMState
    @EnvironmentObject var codeApp: VMIDEApp

    var body: some View {
        HSplitView {
            // Sidebar — file explorer
            sidebarView
                .frame(minWidth: 180, idealWidth: 220, maxWidth: 280)

            // Main editor area
            VStack(spacing: 0) {
                tabBar
                Divider()
                editorContent
                Divider()
                panelView
                    .frame(height: 120)
                statusBar
            }
        }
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
                            codeApp.editor.closeTab(path: tab.path, force: true)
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

    // MARK: - Editor Content

    private var editorContent: some View {
        Group {
            if let tab = codeApp.editor.activeTab {
                ScrollView([.horizontal, .vertical]) {
                    Text(numberedContent(tab))
                        .font(.system(size: 12, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .textSelection(.enabled)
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

    private func numberedContent(_ tab: IDETab) -> String {
        tab.lines.enumerated().map { i, line in
            let num = i + 1
            let marker = num == tab.cursorLine ? ">" : " "
            return String(format: "%@ %4d  %@", marker, num, line)
        }.joined(separator: "\n")
    }

    // MARK: - Panel

    private var panelView: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Text("PROBLEMS")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.secondary)

                Spacer()

                let errs = codeApp.diagnostics.errorCount
                let warns = codeApp.diagnostics.warningCount
                if errs > 0 {
                    HStack(spacing: 2) {
                        Image(systemName: "xmark.circle.fill").foregroundColor(.red)
                        Text("\(errs)").font(.caption)
                    }
                }
                if warns > 0 {
                    HStack(spacing: 2) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.yellow)
                        Text("\(warns)").font(.caption)
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color(.controlBackgroundColor))

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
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
