import SwiftUI

/// Settings panel for managing workspace folders — the Mac folders mounted
/// into the agent's VM where it works on branch copies of the user's files.
struct WorkspaceFolderSettingsView: View {
    var folderManager: WorkspaceFolderManager?
    @EnvironmentObject private var settingsStore: BiscuitsSettingsStore
    @State private var isAdding = false
    @State private var lastError: String?

    private let gold = Color(hex: "C89B3C")

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header
            HStack {
                Image(systemName: "folder.badge.gearshape")
                    .foregroundColor(gold)
                Text("Workspace Folders")
                    .font(.headline)
            }

            Text("Select folders from your Mac for the agent to work with. The agent reads your files but never modifies originals — changes are saved as branches that you review and accept.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            // Folder list
            if let fm = folderManager, !fm.folders.isEmpty {
                VStack(spacing: 4) {
                    ForEach(fm.folders) { folder in
                        HStack(spacing: 8) {
                            Image(systemName: "folder.fill")
                                .foregroundColor(gold)
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(folder.displayName)
                                    .font(.system(.body, design: .monospaced))
                                    .lineLimit(1)
                                Text(folder.mountPoint)
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button(action: {
                                Task { await fm.removeFolder(folder.id) }
                            }) {
                                Image(systemName: "xmark.circle")
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Remove this folder from workspace")
                        }
                        .padding(.vertical, 4)
                        .padding(.horizontal, 8)
                        .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
                        .cornerRadius(6)
                    }
                }
            } else {
                HStack {
                    Image(systemName: "plus.rectangle.on.folder")
                        .foregroundColor(.secondary)
                    Text("No folders added yet")
                        .foregroundColor(.secondary)
                        .font(.callout)
                }
                .padding(.vertical, 8)
            }

            // Add button
            HStack {
                Button(action: {
                    isAdding = true
                    Task {
                        _ = await folderManager?.addFolder()
                        isAdding = false
                    }
                }) {
                    Label("Add Folder...", systemImage: "plus.circle")
                }
                .disabled(isAdding || folderManager == nil)

                if isAdding {
                    ProgressView()
                        .controlSize(.small)
                }

                Spacer()
            }

            // Error display
            if let error = lastError {
                Text(error)
                    .font(.caption)
                    .foregroundColor(.red)
            }

            Divider()

            // Auto-branch toggle
            Toggle(isOn: $settingsStore.settings.autoBranchOnWrite) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Auto-branch on write")
                    Text("Automatically create a branch when the agent modifies workspace files. When off, workspace files are read-only until you start a branch session.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.switch)
        }
        .padding(.vertical, 4)
    }
}
