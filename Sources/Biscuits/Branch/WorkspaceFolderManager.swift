import Foundation
import Combine
#if canImport(AppKit)
import AppKit
#endif

// MARK: - Workspace Folder Manager

/// Manages user-selected Mac folders that are mounted into the agent's VM
/// workspace. Each folder is bookmarked with a security-scoped bookmark so
/// access persists across app launches.
///
/// Folders are synced into `/mnt/workspace/<folderName>/` in the VM via the
/// shared directory transfer mechanism. The agent sees them as normal
/// directories and can read freely. Writes are intercepted by `BranchTracker`
/// and redirected to branch copies.
@MainActor
final class WorkspaceFolderManager: ObservableObject {

    // MARK: - Published State

    @Published private(set) var folders: [WorkspaceFolderBookmark] = []

    // MARK: - Dependencies

    private weak var bridge: LinuxBridge?
    private weak var settingsStore: BiscuitsSettingsStore?

    init(bridge: LinuxBridge, settingsStore: BiscuitsSettingsStore) {
        self.bridge = bridge
        self.settingsStore = settingsStore
        loadBookmarks()
    }

    // MARK: - Add / Remove Folders

    /// Present an NSOpenPanel for the user to select a Mac folder.
    /// Creates a security-scoped bookmark and syncs the folder to the VM.
    @discardableResult
    func addFolder() async -> WorkspaceFolderBookmark? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Add to Workspace"
        panel.message = "Select a folder for your AI agent to work with."
        panel.title = "Add Workspace Folder"

        guard panel.runModal() == .OK, let url = panel.url else { return nil }

        // Create security-scoped bookmark for persistent access
        guard let bookmarkData = try? url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) else {
            BiscuitsLog.storage.error("WorkspaceFolderManager: failed to create bookmark for \(url.path)")
            return nil
        }

        let displayName = url.lastPathComponent
        let bookmark = WorkspaceFolderBookmark(
            displayName: displayName,
            bookmarkData: bookmarkData
        )

        // Avoid duplicates
        if folders.contains(where: { $0.displayName == displayName }) {
            BiscuitsLog.storage.warning("WorkspaceFolderManager: folder '\(displayName)' already mounted")
            return nil
        }

        folders.append(bookmark)
        saveBookmarks()

        // Sync the folder contents to the VM
        await syncFolderToVM(bookmark, hostURL: url)

        BiscuitsLog.storage.info("WorkspaceFolderManager: added \(displayName) → \(bookmark.mountPoint)")
        return bookmark
    }

    /// Remove a folder from the workspace and unmount it from the VM.
    func removeFolder(_ id: UUID) async {
        guard let idx = folders.firstIndex(where: { $0.id == id }) else { return }
        let folder = folders[idx]
        folders.remove(at: idx)
        saveBookmarks()

        // Clean up VM mount point
        _ = try? await bridge?.exec("rm -rf '\(folder.mountPoint)'", timeout: 10)
        BiscuitsLog.storage.info("WorkspaceFolderManager: removed \(folder.displayName)")
    }

    /// Re-mount all persisted bookmarks on app launch.
    func refreshAll() async {
        for folder in folders {
            guard let hostURL = resolveBookmark(folder) else {
                BiscuitsLog.storage.warning("WorkspaceFolderManager: stale bookmark for \(folder.displayName)")
                continue
            }
            await syncFolderToVM(folder, hostURL: hostURL)
        }
    }

    // MARK: - Bookmark Resolution

    /// Resolve a bookmark to a host Mac URL. Starts accessing the security-scoped
    /// resource. Caller must stop access when done via `url.stopAccessingSecurityScopedResource()`.
    func resolveBookmark(_ bookmark: WorkspaceFolderBookmark) -> URL? {
        var stale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmark.bookmarkData,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        ) else {
            return nil
        }
        guard url.startAccessingSecurityScopedResource() else {
            return nil
        }
        return url
    }

    // MARK: - VM Sync

    /// Sync a Mac folder's contents into the VM workspace mount point.
    /// Uses the shared directory transfer for initial sync.
    private func syncFolderToVM(_ bookmark: WorkspaceFolderBookmark, hostURL: URL) async {
        guard let bridge else { return }

        // Create mount point directory
        _ = try? await bridge.exec("mkdir -p '\(bookmark.mountPoint)'", timeout: 5)

        // Walk the host directory and upload each file
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: hostURL,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var uploadCount = 0
        let maxInitialSync = 500 // Cap initial sync to prevent overwhelming large repos

        for case let fileURL as URL in enumerator {
            guard uploadCount < maxInitialSync else {
                BiscuitsLog.storage.warning("WorkspaceFolderManager: initial sync capped at \(maxInitialSync) files for \(bookmark.displayName)")
                break
            }

            let resourceValues = try? fileURL.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            let isDir = resourceValues?.isDirectory ?? false
            let fileSize = resourceValues?.fileSize ?? 0

            // Get relative path from the host folder root
            let relativePath = fileURL.path.replacingOccurrences(of: hostURL.path, with: "")
            let vmPath = bookmark.mountPoint + relativePath

            if isDir {
                _ = try? await bridge.exec("mkdir -p '\(vmPath)'", timeout: 5)
            } else {
                // Skip large files (>5MB) during initial sync
                guard fileSize < 5_242_880 else {
                    BiscuitsLog.storage.info("WorkspaceFolderManager: skipping large file \(relativePath) (\(fileSize) bytes)")
                    continue
                }
                do {
                    try await bridge.uploadFile(from: fileURL, to: vmPath)
                    uploadCount += 1
                } catch {
                    BiscuitsLog.storage.warning("WorkspaceFolderManager: failed to upload \(relativePath): \(error.localizedDescription)")
                }
            }
        }

        BiscuitsLog.storage.info("WorkspaceFolderManager: synced \(uploadCount) files for \(bookmark.displayName)")
    }

    // MARK: - Persistence

    private func loadBookmarks() {
        guard let store = settingsStore else { return }
        let datas = store.settings.workspaceFolderBookmarks
        folders = datas.compactMap { data -> WorkspaceFolderBookmark? in
            try? JSONDecoder().decode(WorkspaceFolderBookmark.self, from: data)
        }
    }

    private func saveBookmarks() {
        guard let store = settingsStore else { return }
        store.settings.workspaceFolderBookmarks = folders.compactMap { bookmark in
            try? JSONEncoder().encode(bookmark)
        }
    }
}
