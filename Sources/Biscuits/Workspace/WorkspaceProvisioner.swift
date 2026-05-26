// WorkspaceProvisioner.swift — Creates the user-visible top-level dirs
// (`Downloads/`, `Documents/`) and the hidden `.biscuits/` metadata tree
// (which itself contains `chat-history/`, `skills/`, `files/`, `credentials/`,
// `api.json`, `manifest.json`, etc.) inside a user-chosen workspace root.
// Location: Sources/Biscuits/Workspace/
//
// Provisioning is idempotent: rerunning on an existing workspace must not
// clobber data. This matters because the first-run wizard calls us once,
// every subsequent launch validates the workspace by re-running us, and the
// "Change workspace location" flow points us at a new folder that may or
// may not already have a valid layout from a previous install.
//
// On adoption, this also auto-MIGRATES legacy top-level dirs (`ChatHistory/`,
// `Skills/`, `Files/`, `Credentials/`) from older builds into their new
// home under `.biscuits/`. The user only sees `Downloads/` and `Documents/`
// at the top level — everything else is hidden.
//
// Side-effects:
//   - Creates `<root>/.biscuits/` (hidden, metadata) + its internal subtree.
//   - Creates `<root>/Downloads/` and `<root>/Documents/` (user-visible).
//   - Migrates `<root>/{ChatHistory,Skills,Files,Credentials}/` into
//     `<root>/.biscuits/` if they existed at the top level from a prior build.
//   - Writes `<root>/.biscuits/manifest.json` on first provisioning.
//     Subsequent provisions leave the manifest untouched unless the schema
//     version is missing/stale.
//
// No network, no sandbox setup, no LLM calls.

import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Errors that only the provisioner can raise. Other workspace errors live
/// in `FilesystemError`. Kept narrow because most real failure modes are
/// actually `FilesystemError.workspaceUnavailable` or an unwrapped OS error.
enum WorkspaceProvisioningError: LocalizedError, Equatable {
    case rootPathEmpty
    case rootInsideSystemPath(String)
    case rootNotWritable(String)
    case rootIsHomeDirectory(String)

    var errorDescription: String? {
        switch self {
        case .rootPathEmpty:
            return "Workspace root path is empty."
        case .rootInsideSystemPath(let p):
            return "Workspace cannot live inside a system directory: \(p)."
        case .rootNotWritable(let p):
            return "Workspace folder is not writable: \(p)."
        case .rootIsHomeDirectory(let p):
            return "Cannot use the home folder (\(p)) as the workspace. Pick a subfolder."
        }
    }
}

enum WorkspaceProvisioner {

    /// Current manifest schema version. Bump when the `.biscuits/manifest.json`
    /// shape changes; `load(from:)` uses this to detect old roots that need
    /// a data migration pass.
    static let currentSchemaVersion: Int = 1

    /// Blocklist of absolute paths a workspace must not live under. Not
    /// exhaustive — the wizard adds UI-layer checks for `.app` bundles and
    /// external drives — but these are the ones that would actively break
    /// the sandbox profile or be outright user-hostile (wiping /System).
    ///
    /// Any path that *exactly matches* one of these OR has one of them as a
    /// prefix is rejected. Resolution happens after `resolvingSymlinksInPath()`,
    /// so a symlink that points into `/System` is caught too.
    ///
    /// BUG FIX (2026-05-18 audit, MEDIUM-J): added `/private` itself. The
    /// granular `/private/etc` / `/private/var` / `/private/tmp` entries
    /// already block the canonical firmlink targets, but a fresh
    /// `/private/<foo>` (root-creatable on a developer system) would
    /// otherwise slip past. `/private` is the macOS firmlink root for
    /// `/etc`, `/var`, `/tmp` — never a workspace location.
    static let systemPathPrefixes: [String] = [
        "/System",
        "/Library",
        "/usr",
        "/bin",
        "/sbin",
        "/var",
        "/etc",
        "/private",
        "/private/etc",
        "/private/var",
        "/private/tmp",
        "/tmp"
    ]

    /// Blocklist of managed user folders. The user's bare home is refused
    /// in `validateRootPath` already; this set covers OS-managed sub-trees
    /// where Biscuits-style folder mutation (auto-organizer rename sweeps,
    /// `.biscuits/` metadata, etc.) would interact destructively with macOS
    /// system features or iCloud sync.
    ///
    /// BUG FIX (2026-05-18 audit, HIGH-E): Without these guards, picking
    /// e.g. `~/Library/Mobile Documents` as the workspace would have the
    /// auto-organizer rename every iCloud-Drive-synced file to a date-
    /// prefix form on every assistant turn. The renames sync across the
    /// user's devices — data loss disguised as a "feature working as
    /// intended." Same vector for `~/Pictures` (Photos library),
    /// `~/Music` (Music app library), `~/Movies` (Final Cut libraries),
    /// `~/Library` (everything macOS owns).
    ///
    /// Deliberately excludes `~/Documents` and `~/Desktop`: many users
    /// legitimately keep their workspaces inside one of those (e.g.
    /// `~/Documents/MyBiscuitsWorkspace`). The original validator
    /// allowed those — narrow the additions to the truly-managed set so
    /// existing setups don't break on upgrade.
    static let managedUserFolderRelatives: [String] = [
        "Library",
        "Pictures",
        "Movies",
        "Music"
    ]

    // MARK: - Provision

    /// Create (or verify and extend) the workspace layout at `rootURL`,
    /// returning a ready-to-use `WorkspaceHandle`.
    ///
    /// Idempotent — safe to call on an existing workspace.
    ///
    /// - Parameter rootURL: Where the workspace should live. Created if
    ///   missing. A symlink is allowed as long as its resolved target is
    ///   not inside a blocklisted system path.
    /// - Throws: `WorkspaceProvisioningError` for policy failures,
    ///   `FilesystemError.workspaceUnavailable` if the FS refuses the
    ///   create request, or the underlying `NSError` on other IO errors.
    @MainActor
    static func provision(at rootURL: URL) throws -> WorkspaceHandle {
        let fm = FileManager.default

        // Canonicalise early so every subsequent check (blocklist,
        // subdirectory creation, manifest write) operates on the same path.
        let canonical = rootURL.resolvingSymlinksInPath().standardizedFileURL

        try validateRootPath(canonical)

        // Create the root itself if missing. `withIntermediateDirectories`
        // is true so `~/Documents/Biscuits Workspace` works even when
        // `~/Documents` exists but the workspace doesn't.
        try fm.createDirectory(at: canonical, withIntermediateDirectories: true)

        // Probe write-access up-front. Catches TCC denials (e.g. user
        // picked `~/Desktop` under macOS 14's restricted-folder prompt)
        // before we scatter half-created directories around.
        try verifyWritable(canonical)

        // The user-visible top-level dirs (Downloads/, Documents/, Projects/)
        // and the hidden `.biscuits/` metadata dir. `Documents/` holds content
        // the agent AUTHORED or auto-grabbed; `Downloads/` holds content the
        // agent FETCHED; `Projects/` reserves space for the per-project
        // context feature (each child folder is an isolated project). See
        // `WorkspaceHandle` doc for the semantic split.
        let handle = WorkspaceHandle._fromProvisionedRoot(canonical)
        for subdir in [
            handle.downloadsURL,
            handle.documentsURL,
            handle.projectsURL,
            handle.metadataURL
        ] {
            try fm.createDirectory(at: subdir, withIntermediateDirectories: true)
        }

        // Migrate legacy top-level dirs from older builds (`ChatHistory/`,
        // `Skills/`, `Files/`, `Credentials/`) into their new home under
        // `.biscuits/`. Idempotent — a no-op when they don't exist or have
        // already been moved. Runs BEFORE we create the new internal homes
        // so the migration can simply rename in place when the destination
        // is empty (faster than file-by-file copy).
        try migrateLegacyTopLevelDirs(root: canonical, into: handle.metadataURL)

        // 2026-05-10 audit: one-time recovery for users hit by the
        // vault-loss bug between 2026-05-03 and 2026-05-07. The buggy
        // `migrateLegacyTopLevelDirs` relocated `<root>/Credentials/`
        // (the real vault) into `<root>/.biscuits/credentials/`. If
        // we still see `.enc` blobs in that misplaced location AND
        // `<root>/Credentials/` is missing or empty, move them back.
        // Idempotent: refuses to overwrite an existing destination.
        try recoverMisplacedCredentialsVault(root: canonical, into: handle.metadataURL)

        // Internal subtree under `.biscuits/`. Creates the homes for chat
        // history, skills, user-imported files, credentials vault, plus the
        // memory/replays/training/backups dirs older subsystems already use.
        for subdir in [
            handle.chatHistoryURL,
            handle.skillsURL,
            handle.filesURL,
            handle.credentialsURL,
            handle.schedulesURL,
            handle.routinesURL
        ] {
            try fm.createDirectory(at: subdir, withIntermediateDirectories: true)
        }
        for metaSub in ["memory", "replays", "training", "backups"] {
            let url = handle.metadataURL.appendingPathComponent(metaSub, isDirectory: true)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
        }

        // Write the manifest if missing or outdated. We deliberately do NOT
        // overwrite a newer manifest — forward compatibility lets older app
        // builds keep running against a workspace that a newer build has
        // already marked at a higher schema version.
        try writeManifestIfNeeded(inside: handle.metadataURL)

        return handle
    }

    // MARK: - Validation

    /// Verify the user-chosen root is in a sane location. Called from
    /// `provision(at:)` before any directory creation.
    static func validateRootPath(_ canonical: URL) throws {
        let path = canonical.path
        guard !path.isEmpty else { throw WorkspaceProvisioningError.rootPathEmpty }

        // CRITICAL (2026-05-23 audit follow-up): comparison must be case-
        // insensitive because macOS APFS / HFS+ are case-insensitive by
        // default. Without this, picking `/system/Library` or `/usr/local/...`
        // on a case-insensitive volume resolves to the SAME INODE as the
        // documented `/System/Library` system path, but the case-sensitive
        // `hasPrefix` lets it through. The auto-organizer would then sweep
        // through OS-managed trees.
        for prefix in systemPathPrefixes {
            if pathMatchesPrefix(path: path, prefix: prefix) {
                throw WorkspaceProvisioningError.rootInsideSystemPath(path)
            }
        }

        // BUG FIX: refuse the user's bare home directory. Without this guard,
        // the recovery-screen "Choose existing workspace" path or any other
        // direct caller of `provision()` would happily adopt `~/` as the
        // workspace — which would then have the auto-organizer sweeping
        // `~/Documents/` into kind-folders and the cleanup wizard offering
        // to delete `~/Library`. Layered on top of the wizard's own
        // `validate()` check so every code path that ends in `provision()`
        // is protected.
        let homePath = FileManager.default.homeDirectoryForCurrentUser
            .standardizedFileURL.resolvingSymlinksInPath().path
        if path.compare(homePath, options: .caseInsensitive) == .orderedSame {
            throw WorkspaceProvisioningError.rootIsHomeDirectory(path)
        }

        // BUG FIX (2026-05-18 audit, HIGH-E): refuse OS-managed user folders.
        // Same case-insensitive comparison applies here.
        for managed in managedUserFolderRelatives {
            let managedPath = (homePath as NSString).appendingPathComponent(managed)
            if pathMatchesPrefix(path: path, prefix: managedPath) {
                throw WorkspaceProvisioningError.rootInsideSystemPath(path)
            }
        }
    }

    /// Case-insensitive prefix match suitable for APFS / HFS+ comparisons.
    /// Returns true when `path` is exactly `prefix` or sits beneath it.
    private static func pathMatchesPrefix(path: String, prefix: String) -> Bool {
        if path.compare(prefix, options: .caseInsensitive) == .orderedSame { return true }
        let prefixSlash = prefix + "/"
        return path.range(of: prefixSlash, options: [.caseInsensitive, .anchored]) != nil
    }

    /// Writable-probe: create a tiny file inside the target and delete it.
    /// If either step fails we surface a clear error instead of waiting for
    /// a later subdirectory write to fail mid-provision.
    private static func verifyWritable(_ root: URL) throws {
        let fm = FileManager.default
        let probe = root.appendingPathComponent(".biscuits-provision-probe")
        do {
            try Data("ok".utf8).write(to: probe, options: .atomic)
            try? fm.removeItem(at: probe)
        } catch {
            throw WorkspaceProvisioningError.rootNotWritable(root.path)
        }
    }

    // MARK: - Legacy migration

    /// Map from legacy top-level directory name (older builds) to new home
    /// inside `.biscuits/`. When the user adopts a workspace from an older
    /// build, we move these into their new home so:
    ///   1. The cleanup wizard doesn't flag them as foreign.
    ///   2. The user only sees `Downloads/` and `Documents/` at the top.
    ///   3. Downstream subsystems (which already read from
    ///      `WorkspaceHandle.chatHistoryURL` etc.) keep working — those URLs
    ///      now resolve to the `.biscuits/`-relative paths.
    ///
    /// BUG FIX (2026-05-07 audit): `("Credentials", "credentials")` MUST NOT
    /// appear here. Per the 2026-05-03 audit fix, the legitimate vault path
    /// is `<root>/Credentials/` (top-level) — the same location
    /// `CredentialStore.vaultDirectory` and `CredentialsLock.readSecret`
    /// write to. Treating it as "legacy" here caused `provision(at:)` to
    /// rename `<root>/Credentials/` (the user's encrypted vault including
    /// `api_keys.enc`) into `<root>/.biscuits/credentials/` on every
    /// workspace re-pick, then immediately re-create an empty
    /// `<root>/Credentials/` two lines later. CredentialStore would then
    /// see an empty vault and the user's stored credentials would appear
    /// to vanish.
    private static let legacyToplevelMoves: [(legacyName: String, newSubpath: String)] = [
        ("ChatHistory", "chat-history"),
        ("Skills",      "skills"),
        ("Files",       "files")
    ]

    /// Move legacy top-level dirs into `.biscuits/`. Idempotent: a missing
    /// legacy dir is a no-op; a legacy dir that is already a symlink is left
    /// alone (defensive — never chase a symlink during migration); when both
    /// the legacy dir and the new home contain data, file-by-file MERGE is
    /// performed (legacy wins on filename collision since it carries the
    /// real data the user wants).
    @MainActor
    private static func migrateLegacyTopLevelDirs(root: URL, into metadataURL: URL) throws {
        let fm = FileManager.default
        for (legacyName, newSubpath) in legacyToplevelMoves {
            let legacyURL = root.appendingPathComponent(legacyName, isDirectory: true)
            guard fm.fileExists(atPath: legacyURL.path) else { continue }

            // Refuse to chase symlinks — if the legacy entry is a symlink,
            // surface a warning and skip rather than risk moving data
            // outside the workspace.
            let attrs = try? fm.attributesOfItem(atPath: legacyURL.path)
            if let type = attrs?[.type] as? FileAttributeType, type == .typeSymbolicLink {
                BiscuitsLog.storage.warning(
                    "Legacy workspace dir at \(legacyName, privacy: .public) is a symlink — refusing to migrate."
                )
                continue
            }

            let newHome = metadataURL.appendingPathComponent(newSubpath, isDirectory: true)
            try fm.createDirectory(at: newHome.deletingLastPathComponent(),
                                   withIntermediateDirectories: true)

            if !fm.fileExists(atPath: newHome.path) {
                // Fast path — destination doesn't exist yet, just rename.
                try fm.moveItem(at: legacyURL, to: newHome)
                BiscuitsLog.storage.info(
                    "Migrated legacy \(legacyName, privacy: .public)/ → .biscuits/\(newSubpath, privacy: .public)/"
                )
                continue
            }

            // Slow path — both exist. Merge file-by-file (legacy contents
            // wins on collision; this preserves the user's actual chat
            // history when an empty new home was already created).
            let legacyContents = (try? fm.contentsOfDirectory(at: legacyURL,
                                                              includingPropertiesForKeys: nil,
                                                              options: [.skipsSubdirectoryDescendants])) ?? []
            for child in legacyContents {
                let dest = newHome.appendingPathComponent(child.lastPathComponent)
                if fm.fileExists(atPath: dest.path) {
                    try? fm.removeItem(at: dest)
                }
                try? fm.moveItem(at: child, to: dest)
            }
            // Drop the now-empty legacy dir.
            try? fm.removeItem(at: legacyURL)
            BiscuitsLog.storage.info(
                "Merged legacy \(legacyName, privacy: .public)/ contents into .biscuits/\(newSubpath, privacy: .public)/"
            )
        }
    }

    // MARK: - Credentials vault recovery (2026-05-10)

    /// One-time recovery for users hit by the vault-loss bug between
    /// 2026-05-03 and 2026-05-07. The fix landed 2026-05-07 stops new
    /// data from being misplaced, but existing users whose vaults were
    /// already moved are stuck with their `.enc` blobs at
    /// `<root>/.biscuits/credentials/` while `CredentialStore.vaultDirectory`
    /// reads from `<root>/Credentials/` (empty). Moves the `.enc` files
    /// back when, AND ONLY when, the destination is missing or empty —
    /// never overwrites a non-empty top-level vault.
    ///
    /// BUG FIX (2026-05-18 audit, LOW-H): write a marker file once the
    /// recovery runs so subsequent launches skip the directory probe.
    /// The recovery is by design one-shot, but lacked an idempotent
    /// short-circuit — every launch hit `fileExists(atPath:)` on the
    /// misplaced path. The marker is also useful diagnostically: a
    /// support technician can grep for it to confirm the recovery
    /// landed.
    @MainActor
    private static func recoverMisplacedCredentialsVault(root: URL, into metadataURL: URL) throws {
        let fm = FileManager.default
        let marker = metadataURL.appendingPathComponent(".creds-recovery-done", isDirectory: false)
        // Skip the whole probe once the recovery has run before.
        if fm.fileExists(atPath: marker.path) { return }

        let misplaced = metadataURL.appendingPathComponent("credentials", isDirectory: true)
        let canonicalVault = root.appendingPathComponent("Credentials", isDirectory: true)

        // If the misplaced directory doesn't exist, drop a marker so we
        // skip the directory probe on every subsequent launch.
        guard fm.fileExists(atPath: misplaced.path) else {
            _ = try? Data().write(to: marker, options: [.atomic])
            return
        }
        let attrs = try? fm.attributesOfItem(atPath: misplaced.path)
        if let type = attrs?[.type] as? FileAttributeType, type == .typeSymbolicLink {
            return
        }

        let misplacedContents = (try? fm.contentsOfDirectory(at: misplaced,
                                                             includingPropertiesForKeys: nil,
                                                             options: [.skipsSubdirectoryDescendants])) ?? []
        guard !misplacedContents.isEmpty else {
            try? fm.removeItem(at: misplaced)
            // Empty misplaced dir cleaned — write the marker so subsequent
            // launches short-circuit. (LOW-H.)
            _ = try? Data().write(to: marker, options: [.atomic])
            return
        }

        if fm.fileExists(atPath: canonicalVault.path) {
            let canonicalContents = (try? fm.contentsOfDirectory(at: canonicalVault,
                                                                  includingPropertiesForKeys: nil,
                                                                  options: [.skipsSubdirectoryDescendants])) ?? []
            guard canonicalContents.isEmpty else {
                BiscuitsLog.storage.warning(
                    "recoverMisplacedCredentialsVault: refusing — canonical vault at <root>/Credentials/ already contains data."
                )
                return
            }
        } else {
            try fm.createDirectory(at: canonicalVault, withIntermediateDirectories: true)
        }

        var movedCount = 0
        for child in misplacedContents {
            let dest = canonicalVault.appendingPathComponent(child.lastPathComponent)
            if fm.fileExists(atPath: dest.path) { continue }
            do {
                try fm.moveItem(at: child, to: dest)
                movedCount += 1
            } catch {
                BiscuitsLog.storage.warning(
                    "recoverMisplacedCredentialsVault: failed to move \(child.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
            }
        }
        // BUG FIX: only drop the misplaced directory once we've verified it is
        // empty. The prior unconditional `removeItem(at: misplaced)` performed
        // a RECURSIVE delete that would wipe encrypted vault blobs whenever a
        // per-child move silently failed (errno, permission, partial state).
        // The vault is irreplaceable — loss here means the user's stored API
        // keys / TOTP secrets are gone with no recovery path.
        let remaining = (try? fm.contentsOfDirectory(at: misplaced,
                                                     includingPropertiesForKeys: nil,
                                                     options: [.skipsSubdirectoryDescendants])) ?? []
        if remaining.isEmpty {
            try? fm.removeItem(at: misplaced)
        } else {
            BiscuitsLog.storage.warning(
                "recoverMisplacedCredentialsVault: leaving .biscuits/credentials/ in place — \(remaining.count, privacy: .public) item(s) failed to move; review manually."
            )
        }
        BiscuitsLog.storage.info(
            "Recovered misplaced credentials vault: moved \(movedCount, privacy: .public)/\(misplacedContents.count, privacy: .public) item(s) from .biscuits/credentials/ → Credentials/"
        )
        // Marker lands after the recovery actually ran — subsequent
        // launches skip the entire probe via the early-return above.
        _ = try? Data().write(to: marker, options: [.atomic])
    }

    // MARK: - Manifest

    /// JSON shape persisted at `<root>/.biscuits/manifest.json`.
    struct Manifest: Codable, Equatable {
        var schemaVersion: Int
        var createdAt: Date
        var appVersion: String
    }

    private static func writeManifestIfNeeded(inside metadataURL: URL) throws {
        let fm = FileManager.default
        let manifestURL = metadataURL.appendingPathComponent("manifest.json")

        // If a manifest already exists at our current schema, keep it —
        // this preserves the original `createdAt` timestamp across launches.
        if let data = try? Data(contentsOf: manifestURL),
           let existing = try? JSONDecoder().decode(Manifest.self, from: data),
           existing.schemaVersion >= currentSchemaVersion {
            return
        }

        let manifest = Manifest(
            schemaVersion: currentSchemaVersion,
            createdAt: Date(),
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
                ?? Bundle.main.infoDictionary?["CFBundleVersion"] as? String
                ?? "dev"
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(manifest)
        do {
            let oldMask = umask(0o077)
            defer { umask(oldMask) }
            try data.write(to: manifestURL, options: .atomic)
        }
        try? fm.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: manifestURL.path)
    }

    // MARK: - Detection helpers

    /// True if the directory at `url` already has our manifest. Useful for
    /// the setup wizard's "Use existing folder" flow: we skip the welcome
    /// copy when an existing workspace is picked.
    static func isProvisioned(_ url: URL) -> Bool {
        let manifest = url.resolvingSymlinksInPath()
            .appendingPathComponent(".biscuits", isDirectory: true)
            .appendingPathComponent("manifest.json")
        return FileManager.default.fileExists(atPath: manifest.path)
    }
}
