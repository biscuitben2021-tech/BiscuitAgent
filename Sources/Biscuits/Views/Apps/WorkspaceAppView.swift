import SwiftUI

/// Workspace browser — sidebar grouped by `WorkspaceKind`, file list pulled
/// from `LinuxBridge.listDirectory` for the selected bucket, detail pane via
/// the universal `FilePreviewView`. Lets the user navigate the auto-organized
/// `/root/Workspace/<Bucket>/` layout without falling back to the generic
/// Files tree.
struct WorkspaceAppView: View {
    @EnvironmentObject var vmState: VMState

    @State private var selectedKind: WorkspaceKind = .document
    @State private var entries: [VMFileNode] = []
    @State private var isLoading: Bool = false
    @State private var selectedPath: String?
    @State private var loadError: String?

    private var workspaceRoot: String { "/root/Workspace" }

    private func folder(for kind: WorkspaceKind) -> String {
        "\(workspaceRoot)/\(kind.folderName)"
    }

    var body: some View {
        HSplitView {
            sidebar
                .frame(minWidth: 160, idealWidth: 180, maxWidth: 220)

            fileList
                .frame(minWidth: 200, idealWidth: 240, maxWidth: 320)

            Group {
                if let path = selectedPath {
                    FilePreviewView(source: .vmPath(path))
                        .id(path)
                } else {
                    FilePreviewPlaceholder(
                        systemImage: selectedKind.systemImage,
                        title: "Select a file in \(selectedKind.displayName)"
                    )
                }
            }
        }
        .task(id: selectedKind) {
            await reload()
        }
    }

    // MARK: - Sidebar (bucket picker)

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Workspace")
                    .font(.headline)
                Spacer()
                Button {
                    Task { await reload() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .help("Refresh")
            }
            .padding(8)

            Divider()

            List(WorkspaceKind.allCases, selection: $selectedKind) { kind in
                Label(kind.displayName, systemImage: kind.systemImage)
                    .font(.system(size: 13))
                    .tag(kind)
            }
            .listStyle(.sidebar)
        }
        .background(Color(.windowBackgroundColor))
    }

    // MARK: - File list (middle pane)

    private var fileList: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: selectedKind.systemImage)
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text(selectedKind.displayName)
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                if isLoading {
                    ProgressView().scaleEffect(0.5)
                } else {
                    Text("\(entries.count)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(.controlBackgroundColor))

            Divider()

            if let err = loadError {
                VStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.title3)
                        .foregroundColor(.orange)
                    Text(err)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if entries.isEmpty && !isLoading {
                VStack(spacing: 6) {
                    Image(systemName: selectedKind.systemImage)
                        .font(.title2)
                        .foregroundColor(.secondary.opacity(0.4))
                    Text("Nothing in \(selectedKind.displayName) yet")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(entries) { node in
                            entryRow(node)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }

    @ViewBuilder
    private func entryRow(_ node: VMFileNode) -> some View {
        let selected = selectedPath == node.path
        HStack(spacing: 8) {
            Image(systemName: node.isDirectory ? "folder.fill" : "doc")
                .font(.system(size: 11))
                .foregroundColor(node.isDirectory ? Color(hex: "#C89B3C") : .secondary)
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                Text(node.name)
                    .font(.system(size: 12))
                    .lineLimit(1)
                if let size = node.fileSize {
                    Text(formatSize(size))
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(selected ? Color.accentColor.opacity(0.15) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            if !node.isDirectory {
                selectedPath = node.path
            }
        }
    }

    // MARK: - Loading

    private func reload() async {
        guard let bridge = vmState.linuxBridge else {
            loadError = "Linux VM not available"
            entries = []
            return
        }
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        do {
            // Make sure the bucket exists before listing — first launch may
            // race with the AppCoordinator's bootstrap task.
            _ = await bridge.exec("mkdir -p '\(folder(for: selectedKind))'", timeout: 5)
            let nodes = try await bridge.listDirectory(folder(for: selectedKind))
            // Filter out subdirectories that the organizer occasionally
            // creates (e.g. Chats/.json) so the listing stays focused on the
            // actual user-visible files in the bucket.
            entries = nodes
                .filter { !$0.isDirectory }
                .filter { !$0.name.hasPrefix(".") }
                .sorted { ($0.modifiedAt ?? .distantPast) > ($1.modifiedAt ?? .distantPast) }
            // Drop the selection if it's no longer in the listing.
            if let sel = selectedPath, !entries.contains(where: { $0.path == sel }) {
                selectedPath = nil
            }
        } catch {
            loadError = error.localizedDescription
            entries = []
        }
    }

    private func formatSize(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return "\(bytes / 1024) KB" }
        return "\(bytes / (1024 * 1024)) MB"
    }
}
