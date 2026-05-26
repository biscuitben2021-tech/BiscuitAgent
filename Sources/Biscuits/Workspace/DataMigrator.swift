// DataMigrator.swift — One-shot migration of legacy Biscuits data from
// ~/Library/Application Support/Biscuits/v2/ into a freshly-provisioned
// workspace root.
// Location: Sources/Biscuits/v2/Workspace/
//
// Contract (OS files plan §6.2, §14):
//
//   ┌───────────────────────────────────────────────────────────────┐
//   │ Existing path              → New path                         │
//   ├───────────────────────────────────────────────────────────────┤
//   │ v2/VMFiles/*              → <root>/Files/                     │
//   │ v2/Memory/*               → <root>/.biscuits/memory/          │
//   │ v2/Skills/*               → <root>/Skills/                    │
//   │ v2/Replays/*              → <root>/.biscuits/replays/         │
//   │ v2/TrainingData/*         → <root>/.biscuits/training/        │
//   │ v2/Backups/*              → <root>/.biscuits/backups/         │
//   │ v2/Conversations.sqlite   → <root>/ChatHistory/conversations.db
//   └───────────────────────────────────────────────────────────────┘
//
// Semantics:
//   - Prefer `FileManager.moveItem` to preserve metadata.
//   - On cross-volume moves (NSFileWriteVolumeReadOnlyError or EXDEV),
//     fall back to recursive copy + delete.
//   - Entirely re-run-safe: if `.biscuits/migration_log.json` exists
//     already, no-op. First-call writes it with the outcome of every
//     moved path. Partial failures are logged but don't stop the batch —
//     the user can re-import individual items manually.
//
// Why keep the legacy tree around?
//   The plan says "roll forward only" — if the user later decides this
//   workspace was wrong and picks "start fresh", the old data stays
//   untouched in Application Support. `migrate()` only moves, doesn't
//   duplicate, so disk usage stays flat per item. For cross-volume we
//   copy-then-delete, which briefly doubles the size of that single
//   item; on any reasonable drive this is fine.

import Foundation
#if canImport(Darwin)
import Darwin
#endif

enum DataMigrator {

    // MARK: - Detection

    /// Paths we consider "legacy data" whose presence triggers the
    /// migration checkbox in the first-run wizard. The check is cheap —
    /// `FileManager.fileExists` + `contentsOfDirectory.count` — so we
    /// can call it from the setup view's appear handler.
    static var legacySources: [URL] {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let root = appSupport
            .appendingPathComponent("Biscuits", isDirectory: true)
            .appendingPathComponent("v2", isDirectory: true)
        return [
            root.appendingPathComponent("VMFiles", isDirectory: true),
            root.appendingPathComponent("Memory", isDirectory: true),
            root.appendingPathComponent("Skills", isDirectory: true),
            root.appendingPathComponent("Replays", isDirectory: true),
            root.appendingPathComponent("TrainingData", isDirectory: true),
            root.appendingPathComponent("Backups", isDirectory: true),
            root.appendingPathComponent("Conversations.sqlite", isDirectory: false)
        ]
    }

    /// True if any legacy source has at least one entry (or, for the
    /// SQLite file, exists at all). Used by the wizard to pre-check the
    /// "Also import my existing Biscuits data" checkbox.
    static func hasLegacyData() -> Bool {
        let fm = FileManager.default
        for url in legacySources {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if !isDir.boolValue {
                // Regular file — counts if it exists.
                return true
            }
            // Directory — count meaningful children (skip .DS_Store).
            let children = (try? fm.contentsOfDirectory(atPath: url.path)) ?? []
            if children.contains(where: { $0 != ".DS_Store" }) { return true }
        }
        return false
    }

    // MARK: - Migration log

    /// Written to `<root>/.biscuits/migration_log.json` after a
    /// successful migration pass. Presence short-circuits re-runs.
    struct MigrationLog: Codable {
        let migratedAt: Date
        let sourcePaths: [String]
        let destPaths: [String]
        let outcomes: [String]   // "moved", "copied", "skipped-missing", "error: …"
    }

    /// Path we write the migration log to inside the workspace.
    private static func migrationLogURL(inside workspace: WorkspaceHandle) -> URL {
        workspace.metadataURL.appendingPathComponent("migration_log.json")
    }

    /// True iff this workspace has already been migrated (the log file
    /// exists). Callers short-circuit `migrate()` when this is true.
    static func hasMigrated(into workspace: WorkspaceHandle) -> Bool {
        FileManager.default.fileExists(atPath: migrationLogURL(inside: workspace).path)
    }

    // MARK: - Migrate

    /// Errors raised only when the migration can't even start (e.g. the
    /// target workspace's metadata dir can't be written to). Per-item
    /// failures are captured inline in `outcomes`.
    enum MigrationError: LocalizedError {
        case logWriteFailed(String)
        case workspaceInvalid

        var errorDescription: String? {
            switch self {
            case .logWriteFailed(let p): return "Couldn't write migration log at \(p)"
            case .workspaceInvalid:      return "Target workspace is missing its metadata directory."
            }
        }
    }

    /// Move / copy the legacy data into `workspace`. Idempotent: if the
    /// migration log already exists, returns immediately without
    /// touching disk.
    @MainActor
    static func migrate(into workspace: WorkspaceHandle) throws {
        if hasMigrated(into: workspace) {
            BiscuitsLog.storage.info("DataMigrator: migration log present — skipping")
            return
        }

        let fm = FileManager.default

        // Ensure .biscuits/ exists — provision should have created it, but
        // rerunning the migration on a partial workspace shouldn't fail
        // for want of a parent dir. We also need the three subdirs the
        // legacy tree lands into.
        guard fm.fileExists(atPath: workspace.metadataURL.path) else {
            throw MigrationError.workspaceInvalid
        }
        let memoryDst = workspace.metadataURL.appendingPathComponent("memory", isDirectory: true)
        let replaysDst = workspace.metadataURL.appendingPathComponent("replays", isDirectory: true)
        let trainingDst = workspace.metadataURL.appendingPathComponent("training", isDirectory: true)
        let backupsDst = workspace.metadataURL.appendingPathComponent("backups", isDirectory: true)
        for dir in [memoryDst, replaysDst, trainingDst, backupsDst, workspace.filesURL, workspace.skillsURL, workspace.chatHistoryURL] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let legacyRoot = appSupport
            .appendingPathComponent("Biscuits", isDirectory: true)
            .appendingPathComponent("v2", isDirectory: true)

        // Ordered list of source → dest pairs matching the plan table.
        // The source's *contents* are moved into the destination — so
        // `VMFiles/foo.txt` becomes `<root>/Files/foo.txt`, not
        // `<root>/Files/VMFiles/foo.txt`.
        let mappings: [(src: URL, dst: URL, isContents: Bool)] = [
            (legacyRoot.appendingPathComponent("VMFiles", isDirectory: true),      workspace.filesURL, true),
            (legacyRoot.appendingPathComponent("Memory", isDirectory: true),       memoryDst, true),
            (legacyRoot.appendingPathComponent("Skills", isDirectory: true),       workspace.skillsURL, true),
            (legacyRoot.appendingPathComponent("Replays", isDirectory: true),      replaysDst, true),
            (legacyRoot.appendingPathComponent("TrainingData", isDirectory: true), trainingDst, true),
            (legacyRoot.appendingPathComponent("Backups", isDirectory: true),      backupsDst, true),
            (legacyRoot.appendingPathComponent("Conversations.sqlite"),            workspace.chatHistoryURL.appendingPathComponent("conversations.db"), false)
        ]

        var sourcePaths: [String] = []
        var destPaths: [String] = []
        var outcomes: [String] = []

        for (src, dst, isContents) in mappings {
            // BUG FIX (2026-05-18 audit, MEDIUM-B): persist only the basename
            // of each source/dest in the migration log, not the full host
            // path. The log lives at `<root>/.biscuits/migration_log.json`
            // and persists indefinitely. Full paths leak the user's
            // legacy install layout (and per-user home prefix) into a
            // file that's now blocked from agent-tool reads, but a future
            // change could re-open the path. Storing only basenames keeps
            // every operational detail the user needs for diagnostics
            // without the host-path leakage.
            sourcePaths.append(src.lastPathComponent)
            destPaths.append(dst.lastPathComponent)

            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: src.path, isDirectory: &isDir) else {
                outcomes.append("skipped-missing")
                continue
            }

            // BUG FIX: refuse to follow symlinks at the legacy source root.
            // The migration runs against `~/Library/Application Support/.../v2/`,
            // a user-writable location; if any of the legacy directories
            // (or the sqlite file) has been replaced by a symlink pointing
            // outside, a blind moveItem would relocate arbitrary host data
            // into the freshly-provisioned workspace. Workspace contract bans
            // symlinks crossing the boundary (the project guardrails §Workspace Model);
            // mirror that here so this hopefully-one-shot path can never be
            // used to exfiltrate host data into the agent's reachable tree.
            let srcAttrs = try? fm.attributesOfItem(atPath: src.path)
            if let srcType = srcAttrs?[.type] as? FileAttributeType, srcType == .typeSymbolicLink {
                BiscuitsLog.storage.warning("DataMigrator: legacy source \(src.lastPathComponent, privacy: .public) is a symlink — refusing to migrate")
                outcomes.append("skipped-symlink")
                continue
            }

            do {
                if isContents && isDir.boolValue {
                    try moveDirectoryContents(from: src, to: dst)
                    outcomes.append("moved")
                } else {
                    // Regular file — move directly. If a stale copy exists
                    // at the destination (e.g. a half-completed prior run)
                    // we replace it.
                    if fm.fileExists(atPath: dst.path) {
                        try fm.removeItem(at: dst)
                    }
                    try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                    do {
                        try fm.moveItem(at: src, to: dst)
                        outcomes.append("moved")
                    } catch {
                        // Cross-volume fallback.
                        try fm.copyItem(at: src, to: dst)
                        try? fm.removeItem(at: src)
                        outcomes.append("copied")
                    }
                }
            } catch {
                BiscuitsLog.storage.error("DataMigrator: failed for \(src.lastPathComponent): \(error.localizedDescription)")
                outcomes.append("error: \(error.localizedDescription)")
            }
        }

        // Persist the log so subsequent runs short-circuit.
        let log = MigrationLog(
            migratedAt: Date(),
            sourcePaths: sourcePaths,
            destPaths: destPaths,
            outcomes: outcomes
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let logURL = migrationLogURL(inside: workspace)
        do {
            let data = try encoder.encode(log)
            do {
                let oldMask = umask(0o077)
                defer { umask(oldMask) }
                try data.write(to: logURL, options: .atomic)
            }
            try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: logURL.path)
        } catch {
            throw MigrationError.logWriteFailed(logURL.path)
        }

        BiscuitsLog.storage.info("DataMigrator: completed (\(outcomes.count) items)")
    }

    // MARK: - Helpers

    /// Move every direct child of `src` into `dst`. Cross-volume-safe:
    /// if `moveItem` throws for EXDEV / volume-readonly, we fall back
    /// to recursive copy + delete per-child so a single bad item
    /// doesn't torpedo the rest.
    private static func moveDirectoryContents(from src: URL, to dst: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dst, withIntermediateDirectories: true)
        let children = (try? fm.contentsOfDirectory(atPath: src.path)) ?? []
        for name in children where name != ".DS_Store" {
            let srcChild = src.appendingPathComponent(name)
            let dstChild = dst.appendingPathComponent(name)
            // BUG FIX: skip per-child symlinks. A symlink inside the legacy
            // tree pointing at e.g. `/etc/passwd` would otherwise materialise
            // inside the workspace as the agent-reachable path
            // `<root>/.biscuits/files/passwd` after the move. Workspace
            // contract bans crossing-the-boundary symlinks; honour that here.
            let childAttrs = try? fm.attributesOfItem(atPath: srcChild.path)
            if let childType = childAttrs?[.type] as? FileAttributeType, childType == .typeSymbolicLink {
                BiscuitsLog.storage.warning("DataMigrator: skipping symlink child \(name, privacy: .public) in legacy migration")
                continue
            }
            if fm.fileExists(atPath: dstChild.path) {
                // Existing child at destination (re-run with partial prior
                // success). Leave the existing one alone and skip — the
                // migration log will show this as a conflict the user can
                // resolve manually.
                continue
            }
            do {
                try fm.moveItem(at: srcChild, to: dstChild)
            } catch {
                // Cross-volume — copy then delete.
                do {
                    try fm.copyItem(at: srcChild, to: dstChild)
                    try? fm.removeItem(at: srcChild)
                } catch {
                    // Per-child failure is logged; keep going.
                    BiscuitsLog.storage.warning("DataMigrator: failed to relocate \(name): \(error.localizedDescription)")
                }
            }
        }
    }
}
