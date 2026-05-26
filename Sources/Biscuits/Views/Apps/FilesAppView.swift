import SwiftUI

struct FilesAppView: View {
    @EnvironmentObject var vmState: VMState
    @EnvironmentObject var filesApp: VMFilesApp

    @State private var selectedPath: String?

    var body: some View {
        HSplitView {
            // File tree sidebar
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Files")
                        .font(.headline)
                    Spacer()
                    Button(action: { vmState.refreshFileTree() }) {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                }
                .padding(8)

                Divider()

                ScrollView {
                    if let tree = vmState.fileTree, let children = tree.children {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(children) { node in
                                FileNodeView(node: node, selectedPath: $selectedPath, depth: 0)
                            }
                        }
                        .padding(.vertical, 4)
                    } else {
                        VStack(spacing: 8) {
                            Text("No files yet")
                                .foregroundColor(.secondary)
                                .font(.caption)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 20)
                    }
                }
            }
            .frame(minWidth: 180, idealWidth: 200, maxWidth: 260)

            // Content area — universal preview routes to the right pane based
            // on the file's extension. PreviewLoader runs all decoding off the
            // main thread, so even huge files don't freeze the UI.
            //
            // BUG FIX (the project guardrails UI anti-pattern #1, applied to HSplitView):
            // give the preview pane an explicit `minWidth` so the user can't
            // drag the splitter so narrow that the preview collapses to
            // zero. A zero-width preview pane reads as a blank pane on
            // the right side of the app and is hard to recover from.
            Group {
                if let path = selectedPath {
                    FilePreviewView(source: .vmPath(path))
                        .id(path)
                } else {
                    FilePreviewPlaceholder()
                }
            }
            .frame(minWidth: 320)
        }
    }
}

// MARK: - File Tree Node

private struct FileNodeView: View {
    let node: VMFileNode
    @Binding var selectedPath: String?
    let depth: Int

    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                if node.isDirectory {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                        .frame(width: 12)
                } else {
                    Color.clear.frame(width: 12)
                }

                Image(systemName: node.isDirectory ? "folder.fill" : fileIcon(node.name))
                    .font(.caption)
                    .foregroundColor(node.isDirectory ? Color(hex: "#378ADD") : .secondary)

                Text(node.name)
                    .font(.system(size: 12))
                    .lineLimit(1)

                Spacer()
            }
            .padding(.leading, CGFloat(depth) * 16 + 8)
            .padding(.vertical, 3)
            .background(selectedPath == node.path ? Color.accentColor.opacity(0.15) : Color.clear)
            .contentShape(Rectangle())
            .onTapGesture {
                if node.isDirectory {
                    isExpanded.toggle()
                } else {
                    selectedPath = node.path
                }
            }

            if isExpanded, let children = node.children {
                ForEach(children) { child in
                    FileNodeView(node: child, selectedPath: $selectedPath, depth: depth + 1)
                }
            }
        }
    }

    private func fileIcon(_ name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "swift": return "swift"
        case "js", "ts": return "curlybraces"
        case "json": return "curlybraces.square"
        case "md", "txt": return "doc.text"
        case "html", "css": return "globe"
        case "py": return "chevron.left.forwardslash.chevron.right"
        default: return "doc"
        }
    }
}
