// WorkspaceCleanupScanner.swift — Scans a user-picked folder for entries
// that are not part of the expected Biscuits workspace layout, then either
// deletes them or moves them aside under a single archive folder elsewhere.
// Location: Sources/Biscuits/Workspace/
//
// This runs ONCE during first-run setup, immediately after the user has
// picked their workspace folder and BEFORE provisioning. The wizard skips
// this stage entirely when the picked folder is already a Biscuits workspace
// (detected by the presence of `.biscuits/` — handled by Task 2's "previously
// used" branch). For brand-new locations we want to make sure the agent
// doesn't end up sharing its sandbox with the user's unrelated files.
//
// Pure value-in / value-out: no main-actor isolation, no global state,
// safe to call from a background `Task.detached`. The View layer drives
// progress + error surfacing.
//
// Zero LLM / network — every operation is local FileManager work.

import Foundation
#if canImport(AppKit)
import AppKit
#endif
#if canImport(Darwin)
import Darwin
#endif

/// Errors raised by the cleanup scanner. Aggregate failure cases include
/// per-item URLs so the UI can present a concise list.
enum WorkspaceCleanupError: LocalizedError, Equatable {
    case rootMissing(String)
    case rootNotDirectory(String)
    case rootIsHomeDirectory(String)
    case destinationInsideWorkspace(String)
    case destinationNotDirectory(String)
    case folderNameInvalid(String)
    case deleteFailed(items: [String])
    case moveFailed(items: [String])
    case packDestinationCreationFailed(String)

    var errorDescription: String? {
        switch self {
        case .rootMissing(let p):
            return "Workspace folder no longer exists: \(p)."
        case .rootNotDirectory(let p):
            return "Path is not a directory: \(p)."
        case .rootIsHomeDirectory(let p):
            return "The home folder (\(p)) cannot be used as a workspace. Pick a subfolder instead."
        case .destinationInsideWorkspace(let p):
            return "Destination cannot be inside the workspace folder (\(p))."
        case .destinationNotDirectory(let p):
            return "Destination must be an existing folder: \(p)."
        case .folderNameInvalid(let n):
            return "Folder name is empty or contains illegal characters: \"\(n)\"."
        case .deleteFailed(let items):
            return "Failed to delete \(items.count) item(s): \(items.prefix(3).joined(separator: ", "))" + (items.count > 3 ? "…" : "")
        case .moveFailed(let items):
            return "Failed to move \(items.count) item(s): \(items.prefix(3).joined(separator: ", "))" + (items.count > 3 ? "…" : "")
        case .packDestinationCreationFailed(let p):
            return "Could not create destination folder at \(p)."
        }
    }
}

/// Scans a workspace folder for entries that don't belong to the standard
/// Biscuits layout, and offers two ways to clear them: outright delete, or
/// pack-and-move under a new folder somewhere else on disk.
///
/// Why a `enum` namespace rather than a `final class`? No mutable state —
/// every method takes its inputs explicitly. Pure free functions with a
/// shared whitelist constant.
enum WorkspaceCleanupScanner {

    // MARK: - Recognised top-level names
    //
    // Anything OTHER than these — at the top level inside the picked
    // workspace root — is treated as foreign and surfaced to the user.
    //
    // The current top-level layout is deliberately just two user-visible
    // dirs (`Downloads/`, `Documents/`) plus the hidden `.biscuits/`. The
    // legacy names (`ChatHistory`, `Skills`, `Files`, `Credentials`) are
    // included here so a folder coming from an older build doesn't get
    // flagged as "foreign" before `WorkspaceProvisioner.migrateLegacyTopLevelDirs`
    // has had a chance to fold them into `.biscuits/`. Once migration runs,
    // they no longer exist at the top level so the legacy entries here are
    // harmless.
    //
    // `.DS_Store` is recognised purely so we don't bother the user about
    // macOS Finder noise.
    static let recognisedNames: Set<String> = [
        "Downloads",
        "Documents",
        "Projects",
        ".biscuits",
        ".DS_Store",
        // Legacy — kept in the whitelist so migration can happen on adopt
        // without the cleanup wizard popping up first.
        "ChatHistory",
        "Skills",
        "Files",
        "Credentials"
    ]

    // MARK: - Scan
    //
    // Lists every direct child of `workspaceRoot` whose name is NOT in
    // `recognisedNames`. Sorted alphabetically by full path so the UI is
    // deterministic between runs.
    //
    // Hidden dotfiles other than `.biscuits/` and `.DS_Store` are surfaced
    // — the brief explicitly calls them out as foreign.

    /// Returns the foreign top-level entries inside `workspaceRoot`.
    /// Throws if the path is missing or is not a directory.
    static func scan(workspaceRoot: URL) throws -> [URL] {
        let canonical = workspaceRoot.standardizedFileURL.resolvingSymlinksInPath()
        let fm = FileManager.default

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: canonical.path, isDirectory: &isDir) else {
            throw WorkspaceCleanupError.rootMissing(canonical.path)
        }
        guard isDir.boolValue else {
            throw WorkspaceCleanupError.rootNotDirectory(canonical.path)
        }

        // BUG FIX: defense-in-depth — refuse to scan the user's bare home
        // directory, even if some upstream caller managed to bypass the
        // wizard's `validate()` check. Without this guard, `~/Library` etc.
        // would surface as "foreign" items and "Delete All" would devastate
        // the user's macOS install. The wizard's validate() runs first; this
        // is the second line of defence so any future callsite of `scan()`
        // (e.g. CLI tools, batch ops) inherits the same protection.
        let homePath = fm.homeDirectoryForCurrentUser
            .standardizedFileURL.resolvingSymlinksInPath().path
        if canonical.path == homePath {
            throw WorkspaceCleanupError.rootIsHomeDirectory(canonical.path)
        }

        // `includingPropertiesForKeys` left empty — we only need the URLs.
        // `skipsHiddenFiles: false` because hidden dotfiles other than
        // `.biscuits/` and `.DS_Store` are part of what we want to surface.
        let entries: [URL]
        do {
            entries = try fm.contentsOfDirectory(
                at: canonical,
                includingPropertiesForKeys: nil,
                options: []
            )
        } catch {
            // Unreadable directory — propagate so the UI can show the error.
            throw error
        }

        let foreign = entries
            .filter { !recognisedNames.contains($0.lastPathComponent) }
            .sorted { $0.path < $1.path }

        return foreign
    }

    // MARK: - Delete
    //
    // Iterates each foreign URL and removes it recursively. Errors are
    // accumulated rather than thrown immediately so a partial failure
    // doesn't leave the workspace half-cleaned with no feedback.

    /// Move every URL in `items` to the Trash (recoverable). Aggregates
    /// per-item failures and throws `WorkspaceCleanupError.deleteFailed` if
    /// any item could not be moved.
    ///
    /// We deliberately use `NSWorkspace.shared.recycle` instead of
    /// `FileManager.removeItem` so a mis-classified foreign item (e.g. a
    /// stray file the user actually wanted to keep) is recoverable from the
    /// Trash. `removeItem` would also follow symlinks at the leaf — if a
    /// symlink swap happened between the scan and this call, raw delete
    /// would destroy data outside the workspace.
    static func deleteForeignItems(_ items: [URL]) throws {
        var failed: [String] = []

        for url in items {
            // `recycle(_:completionHandler:)` is async; wrap in a semaphore
            // so the caller's existing synchronous contract stays intact.
            let sem = DispatchSemaphore(value: 0)
            var moveError: Error?
            NSWorkspace.shared.recycle([url]) { _, err in
                moveError = err
                sem.signal()
            }
            sem.wait()
            if moveError != nil {
                failed.append(url.lastPathComponent)
            }
        }

        if !failed.isEmpty {
            throw WorkspaceCleanupError.deleteFailed(items: failed)
        }
    }

    // MARK: - Pack and move
    //
    // Creates `<destination>/<folderName>/`. If that name already exists
    // we suffix " (2)", " (3)", … until we find a free slot — same idea
    // as Finder's "Copy of …" collision handling. Then every URL in
    // `items` is moved into the new folder via `FileManager.moveItem`,
    // which is atomic on the same volume and falls back to copy+delete
    // across volumes (FileManager handles that internally).
    //
    // Pre-conditions enforced here:
    //   - destination must exist and be a directory
    //   - destination must NOT be inside the workspace root (else the
    //     "moved aside" data ends up in the same sandbox we're trying
    //     to clean — defeats the point)
    //   - folderName must be non-empty and free of path separators

    /// Move every item in `items` into a new folder named `folderName`
    /// inside `destination`. Returns the URL of the created folder.
    @discardableResult
    static func packAndMove(
        _ items: [URL],
        to destination: URL,
        folderName: String,
        workspaceRoot: URL
    ) throws -> URL {
        let fm = FileManager.default

        let canonicalDest = destination.standardizedFileURL.resolvingSymlinksInPath()
        let canonicalRoot = workspaceRoot.standardizedFileURL.resolvingSymlinksInPath()

        // Destination must exist as a directory.
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: canonicalDest.path, isDirectory: &isDir), isDir.boolValue else {
            throw WorkspaceCleanupError.destinationNotDirectory(canonicalDest.path)
        }

        // Destination must not be inside the workspace root. Component
        // comparison is more robust than string-prefix — `/foo/barX` does
        // NOT pass `pathComponents.starts(with: ["/", "foo", "bar"])` even
        // though it would match a naïve `hasPrefix("/foo/bar")`.
        if canonicalDest.pathComponents.starts(with: canonicalRoot.pathComponents) {
            throw WorkspaceCleanupError.destinationInsideWorkspace(canonicalDest.path)
        }

        // Folder name validation — strip whitespace, refuse path
        // separators (would let the user escape the chosen destination).
        let trimmed = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              trimmed != "." && trimmed != ".."
        else {
            throw WorkspaceCleanupError.folderNameInvalid(folderName)
        }

        // Find a non-colliding folder name. We try the requested name
        // first; if taken, append " (2)", " (3)", … up to 1000 attempts.
        let createdFolder = try createUniqueFolder(in: canonicalDest, baseName: trimmed)

        // Move every foreign item into the created folder. Errors are
        // aggregated; if anything fails we throw at the end so the caller
        // sees the whole list.
        var failed: [String] = []
        for src in items {
            let dst = createdFolder.appendingPathComponent(src.lastPathComponent, isDirectory: false)
            do {
                try fm.moveItem(at: src, to: dst)
            } catch {
                failed.append(src.lastPathComponent)
            }
        }

        if !failed.isEmpty {
            throw WorkspaceCleanupError.moveFailed(items: failed)
        }

        return createdFolder
    }

    /// Create a directory whose name starts with `baseName`, appending
    /// " (2)", " (3)", … if a collision occurs. Returns the URL on
    /// success.
    private static func createUniqueFolder(in parent: URL, baseName: String) throws -> URL {
        let fm = FileManager.default
        let directBase = parent.appendingPathComponent(baseName, isDirectory: true)
        if !fm.fileExists(atPath: directBase.path) {
            do {
                try fm.createDirectory(at: directBase, withIntermediateDirectories: false)
                return directBase
            } catch {
                throw WorkspaceCleanupError.packDestinationCreationFailed(directBase.path)
            }
        }

        // Try up to 1000 suffixes. A higher cap is meaningless — at that
        // point something is structurally wrong with the destination and
        // the user should pick somewhere else.
        for suffix in 2...1000 {
            let candidate = parent.appendingPathComponent("\(baseName) (\(suffix))", isDirectory: true)
            if !fm.fileExists(atPath: candidate.path) {
                do {
                    try fm.createDirectory(at: candidate, withIntermediateDirectories: false)
                    return candidate
                } catch {
                    throw WorkspaceCleanupError.packDestinationCreationFailed(candidate.path)
                }
            }
        }

        throw WorkspaceCleanupError.packDestinationCreationFailed(directBase.path)
    }

    // MARK: - Cheap size summary
    //
    // Used by the View to label each foreign item. Cost-bounded: for
    // directories we do a single shallow `attributesOfItem` on the
    // entry itself rather than walking the tree. The user just needs a
    // rough sense of what's there — exact byte counts can wait.

    /// Returns a human-readable size string (`"4 KB"`, `"2.1 MB"`, etc.)
    /// for the given URL. Returns `nil` if attributes can't be read.
    /// Cheap by design: does not recurse into directories.
    static func quickSizeSummary(for url: URL) -> String? {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path) else {
            return nil
        }
        if let kind = attrs[.type] as? FileAttributeType, kind == .typeDirectory {
            return "Folder"
        }
        if let size = attrs[.size] as? NSNumber {
            let formatter = ByteCountFormatter()
            formatter.countStyle = .file
            return formatter.string(fromByteCount: size.int64Value)
        }
        return nil
    }
}
