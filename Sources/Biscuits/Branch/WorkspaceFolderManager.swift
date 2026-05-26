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

    /// POSIX shell-quote for defense-in-depth against filenames/mount paths
    /// containing `'`. Same class as BranchTracker.shellQuote.
    private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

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

        // BUG FIX (HIGH): validate mountPoint before issuing rm -rf. A corrupt
        // or attacker-modified settings.json could contain mountPoint:"/" or
        // mountPoint:"/etc" — running rm -rf against that inside the VM would
        // destroy critical state. Only allow single non-traversing segments
        // under /mnt/workspace/.
        let mp = folder.mountPoint
        let isUnderWorkspace = mp.hasPrefix(BranchTracker.workspacePrefix)
            && !mp.contains("..")
            && mp.split(separator: "/").count >= 3 // e.g. /mnt/workspace/Name
        guard isUnderWorkspace else {
            BiscuitsLog.storage.error("WorkspaceFolderManager: refusing rm -rf on suspicious mountPoint '\(mp)'")
            return
        }
        _ = await bridge?.exec("rm -rf \(Self.shellQuote(mp))", timeout: 10)
        BiscuitsLog.storage.info("WorkspaceFolderManager: removed \(folder.displayName)")
    }

    /// Re-mount all persisted bookmarks on app launch.
    func refreshAll() async {
        for folder in folders {
            guard let hostURL = resolveBookmark(folder) else {
                BiscuitsLog.storage.warning("WorkspaceFolderManager: stale bookmark for \(folder.displayName)")
                continue
            }
            // `resolveBookmark` calls `startAccessingSecurityScopedResource()`
            // and documents that the caller must call `stopAccessing…` when
            // done. Without this defer, every app launch would leak one
            // security-scoped resource handle per persisted folder.
            defer { hostURL.stopAccessingSecurityScopedResource() }
            await syncFolderToVM(folder, hostURL: hostURL)
        }
    }

    // MARK: - Bookmark Resolution

    /// Resolve a bookmark to a host Mac URL. Starts accessing the security-scoped
    /// resource. Caller must stop access when done via `url.stopAccessingSecurityScopedResource()`.
    ///
    /// BUG FIX (2026-05-18 audit, LOW-A): honour the `stale` out parameter
    /// from `URL(resolvingBookmarkData:...)`. When the user has moved or
    /// renamed the bookmarked folder, the bookmark stays usable but
    /// signals it needs refresh. Without this, every session re-resolves
    /// from the same outdated blob — if the user later moves the folder
    /// again, the old bookmark blob may eventually become unresolvable.
    /// Regenerate the bookmark from the resolved URL and persist it so
    /// the next launch starts from the fresh blob.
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
        if stale {
            // Best-effort refresh — failures here don't abort resolution
            // because the URL is already usable in this session. The
            // refreshed blob lands on next persistence cycle.
            if let refreshed = try? url.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            ) {
                if let idx = folders.firstIndex(where: { $0.id == bookmark.id }) {
                    folders[idx].bookmarkData = refreshed
                    saveBookmarks()
                    BiscuitsLog.storage.info(
                        "WorkspaceFolderManager: refreshed stale bookmark for \(bookmark.displayName, privacy: .public)"
                    )
                }
            } else {
                BiscuitsLog.storage.warning(
                    "WorkspaceFolderManager: bookmark for \(bookmark.displayName, privacy: .public) is stale but refresh failed"
                )
            }
        }
        return url
    }

    // MARK: - VM Sync

    /// Sync a Mac folder's contents into the VM workspace mount point.
    /// Uses the shared directory transfer for initial sync.
    private func syncFolderToVM(_ bookmark: WorkspaceFolderBookmark, hostURL: URL) async {
        guard let bridge else { return }

        // Create mount point directory
        _ = await bridge.exec("mkdir -p \(Self.shellQuote(bookmark.mountPoint))", timeout: 5)

        // Walk the host directory and upload each file. `FileManager.DirectoryEnumerator`
        // is a sync NSEnumerator and `for case let … in enumerator` calls
        // `makeIterator()`, which is unavailable from async contexts in Swift 6.
        // Materialize the snapshot via `allObjects` in one synchronous pass
        // and iterate the resulting array in the async loop.
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: hostURL,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        // BUG FIX (HIGH): stream the enumerator lazily and reject symlinks.
        // The old `allObjects` call followed symlinks by default, which could
        // (a) cause an infinite loop on symlink cycles, (b) pull in files from
        // outside the user-chosen folder (e.g. a symlink to ~/.ssh/), and
        // (c) OOM on large repos. Now: iterate lazily, skip symlinks, and
        // validate containment of each entry's resolved path.
        let resolvedHostRoot = hostURL.resolvingSymlinksInPath()
        var fileURLs: [URL] = []
        while let obj = enumerator.nextObject() {
            guard let url = obj as? URL else { continue }
            // Skip symlinks entirely — don't follow them.
            let rv = try? url.resourceValues(forKeys: [.isSymbolicLinkKey])
            if rv?.isSymbolicLink == true {
                enumerator.skipDescendants()
                continue
            }
            // Containment check: reject entries that escape the host root
            // (shouldn't happen without symlinks, but defense-in-depth).
            let resolved = url.resolvingSymlinksInPath()
            guard resolved.path.hasPrefix(resolvedHostRoot.path) else {
                continue
            }
            fileURLs.append(url)
            if fileURLs.count >= 10_000 { break } // hard cap against pathological dirs
        }

        var uploadCount = 0
        let maxInitialSync = 500 // Cap initial sync to prevent overwhelming large repos

        for fileURL in fileURLs {
            guard uploadCount < maxInitialSync else {
                BiscuitsLog.storage.warning("WorkspaceFolderManager: initial sync capped at \(maxInitialSync) files for \(bookmark.displayName)")
                break
            }

            let resourceValues = try? fileURL.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            let isDir = resourceValues?.isDirectory ?? false
            let fileSize = resourceValues?.fileSize ?? 0

            // Get relative path from the host folder root.
            // BUG FIX: previously used `replacingOccurrences(of: hostURL.path, with: "")`
            // which replaces ALL matches, not just the prefix. If a file's path
            // contained the host folder path twice (e.g. a project nested inside
            // itself, or a symlink that loops), the relative path would have
            // its inner copies stripped too, producing a malformed VM path
            // that then writes outside the intended mount point. Switch to a
            // strict prefix strip.
            let hostPath = hostURL.path
            let relativePath: String
            if fileURL.path.hasPrefix(hostPath) {
                relativePath = String(fileURL.path.dropFirst(hostPath.count))
            } else {
                // Shouldn't happen — the enumerator was rooted at hostURL — but
                // skip this entry rather than uploading it to the wrong path.
                continue
            }
            let vmPath = bookmark.mountPoint + relativePath

            if isDir {
                _ = await bridge.exec("mkdir -p \(Self.shellQuote(vmPath))", timeout: 5)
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
