// WorkspaceHandle.swift — Single source of truth for where the workspace
// lives on disk and how agent-facing paths translate to host URLs.
// Location: Sources/Biscuits/v2/Workspace/
//
// Today this layers over the existing `AgentOSPaths` static enum. New code
// should prefer `WorkspaceHandle` — it carries the canonicalized root path,
// exposes the subdirectory URLs, and owns the symlink-safe `resolveSubpath`
// contract. `AgentOSPaths` remains the settings-backed root resolver until
// the v2 root-path store is fully migrated (see OS files plan §5.2).
//
// Layout (created by `WorkspaceProvisioner.provision`):
//   <root>/Downloads/                content the agent FETCHED (cloned repos, scrapes)
//   <root>/Documents/                content the agent AUTHORED or auto-grabbed;
//                                    auto-renamed post-turn to
//                                    YYYY-MM-DD-<short-slug>.<ext>
//   <root>/Projects/                 user-defined project folders. Each child
//                                    `Projects/<project-name>/` is a single
//                                    isolated context — files saved while the
//                                    user is "in" that project land here
//                                    instead of Documents/. Reserved layout —
//                                    the project switcher feature lights it up.
//   <root>/.biscuits/                hidden home for ALL internal app data:
//   <root>/.biscuits/api.json        portable API config (provider, key, model);
//                                    picking the folder restores everything
//                                    with no re-entry
//   <root>/.biscuits/chat-history/   conversations + session exports
//   <root>/.biscuits/skills/         self-learning-loop home (capability folders)
//   <root>/.biscuits/files/          user-imported working files
//   <root>/Credentials/              secrets vault, locked by default (gated;
//                                    top-level — kept out of `.biscuits/` so the
//                                    SBPL `(deny … <root>/Credentials)` rule
//                                    matches the literal path
//                                    `CredentialStore.vaultDirectory` writes)
//   <root>/.biscuits/schedules/      reserved — one-shot scheduled agent runs
//                                    (cron-style entries the user defines).
//   <root>/.biscuits/routines/       reserved — recurring routines (named
//                                    sequences of tool calls that fire on a
//                                    trigger).
//   <root>/.biscuits/manifest.json   + master.key + replays + migration log
//
// Top-level user-visible dirs are deliberately just two: Downloads/ and
// Documents/. Everything else lives inside `.biscuits/` so the workspace
// folder stays uncluttered when the user opens it in Finder.
//
// Threading: `@MainActor` because it exposes an `ObservableObject` hook the
// UI layers bind to (`credentialsLock` progress/state). All pure path
// computation methods are deliberately synchronous — no `await` hops when a
// tool provider wants to resolve a path.

import Foundation
import Combine

/// The workspace that every agent-visible file operation must stay inside.
///
/// Creation is the responsibility of `WorkspaceProvisioner.provision(at:)`
/// (first-run) or `WorkspaceHandle.load(from:)` (subsequent launches). Both
/// return a ready-to-use handle whose subdirectory URLs have already been
/// created on disk, so callers never have to handle a partial layout.
@MainActor
final class WorkspaceHandle: ObservableObject {

    // MARK: - Stored URLs
    //
    // Resolved once on construction via `resolvingSymlinksInPath()` so future
    // containment checks compare against a canonical path. This closes the
    // window where the root itself could be a symlink on one call and a
    // regular directory on the next.

    /// Canonical, symlink-resolved absolute URL of the workspace root. All
    /// agent paths must live inside this subtree (with Credentials/ further
    /// gated by the lock).
    let rootURL: URL

    /// `<root>/Downloads/` — agent RW. Content the agent FETCHED from the
    /// outside world (cloned repos, downloaded files, scraped pages). Even
    /// after the agent edits a fetched repo, it stays here — `Downloads/` is
    /// the canonical home of "things that came from elsewhere."
    let downloadsURL: URL
    /// `<root>/Documents/` — agent RW. Content the agent AUTHORED or
    /// auto-grabbed during a turn (drafted plans, generated reports,
    /// scraped notes). Auto-organised after every assistant turn by
    /// `DocumentsAutoOrganizer` — loose top-level files are renamed to
    /// `YYYY-MM-DD-<short-slug>.<ext>` so the folder stays sortable by
    /// date with no manual work. Subfolders the user has already
    /// created are left alone.
    let documentsURL: URL
    /// `<root>/.biscuits/` — hidden home for ALL internal app data
    /// (manifest, migration log, memory stores, replays, master.key,
    /// portable api.json, chat history, skills, files, credentials vault).
    let metadataURL: URL
    /// `<root>/.biscuits/chat-history/` — agent RW. Conversations + session
    /// exports. Lives inside `.biscuits/` so the workspace folder isn't
    /// cluttered with internal app data.
    let chatHistoryURL: URL
    /// `<root>/.biscuits/skills/` — agent RW. Self-learning-loop home.
    let skillsURL: URL
    /// `<root>/.biscuits/files/` — user + agent RW. User-imported working
    /// files (the user can drop documents to share with the agent here).
    let filesURL: URL
    /// `<root>/Credentials/` — LOCKED by default. Only reachable via the
    /// credentials tool provider, and only while `CredentialsLock` is
    /// unlocked. Path is top-level and capital-C to match the actual vault
    /// location used by `CredentialStore.vaultDirectory` and
    /// `CredentialsLock.readSecret/writeSecret/deleteSecret` — see the
    /// 2026-05-03 audit fix at `init` for history.
    let credentialsURL: URL
    /// `<root>/Projects/` — user-visible. Each child folder under this URL
    /// is one isolated project context. Files written while the user has a
    /// project active land here instead of `Documents/`, so the project's
    /// data stays self-contained. Reserved layout: the project switcher /
    /// per-project context feature is the consumer.
    let projectsURL: URL
    /// `<root>/.biscuits/schedules/` — reserved. Home for one-shot scheduled
    /// agent runs (cron-style entries, durable across restarts). The
    /// scheduler subsystem will own this folder when it ships; for now the
    /// directory just exists so we don't have to migrate workspaces later.
    let schedulesURL: URL
    /// `<root>/.biscuits/routines/` — reserved. Home for recurring routines
    /// (named sequences of tool calls that fire on a trigger). Same
    /// rationale as `schedulesURL`: provisioned now so the routines feature
    /// can land without a workspace migration.
    let routinesURL: URL
    /// `<root>/.biscuits/api.json` — portable API config file. Plain JSON
    /// containing provider, API key, and model. Picking the workspace folder
    /// (even on a different machine) restores everything from this file —
    /// no Keychain dependency, no re-entry.
    let apiConfigURL: URL

    /// Published so the UI can bind directly and show lock state. Writes to
    /// this property are done through `CredentialsLock` via its `bind(to:)`
    /// helper; views should read `workspace.credentialsLockState` rather
    /// than touching the lock instance directly.
    @Published private(set) var credentialsLockState: CredentialsLockState = .locked

    // MARK: - Construction

    /// Private initializer — callers use `.load(from:)` or
    /// `.provision(at:)`. Root is expected to be already canonicalized
    /// (symlinks resolved, `.standardizedFileURL` applied) by the factory.
    fileprivate init(canonicalRoot: URL) {
        self.rootURL = canonicalRoot
        self.downloadsURL = canonicalRoot.appendingPathComponent("Downloads", isDirectory: true)
        self.documentsURL = canonicalRoot.appendingPathComponent("Documents", isDirectory: true)
        self.projectsURL = canonicalRoot.appendingPathComponent("Projects", isDirectory: true)
        let metadata = canonicalRoot.appendingPathComponent(".biscuits", isDirectory: true)
        self.metadataURL = metadata
        self.chatHistoryURL = metadata.appendingPathComponent("chat-history", isDirectory: true)
        self.skillsURL = metadata.appendingPathComponent("skills", isDirectory: true)
        self.filesURL = metadata.appendingPathComponent("files", isDirectory: true)
        // BUG FIX (2026-05-03 audit): credentialsURL previously pointed at
        // `<root>/.biscuits/credentials/`, but the real vault that
        // `CredentialStore` and `CredentialsLock` write to lives at
        // `<root>/Credentials/` (capital C, top-level). The mismatch made
        // `isUnderCredentials` deny the wrong path, so `.workspaceExcludingCreds`
        // failed to deny the actual vault — every tool using
        // `workspace.resolveSubpath` (hash_compute, archive_zip, qr_decode,
        // ffmpeg_*, ssh_*, lsp_*) could read `<root>/Credentials/api_keys.enc`
        // and write into the vault. Pin to the real location so the check
        // matches what `CredentialsLock.readSecret/writeSecret/deleteSecret`
        // resolves to.
        self.credentialsURL = canonicalRoot.appendingPathComponent("Credentials", isDirectory: true)
        self.schedulesURL = metadata.appendingPathComponent("schedules", isDirectory: true)
        self.routinesURL = metadata.appendingPathComponent("routines", isDirectory: true)
        self.apiConfigURL = metadata.appendingPathComponent("api.json", isDirectory: false)
    }

    // MARK: - Factory: load existing

    /// Load an existing workspace from a path string (typically read from
    /// `BiscuitsSettings.workspaceRootPath`). Validates that the path
    /// exists and is a directory. Does NOT recreate any missing
    /// subdirectories — call `WorkspaceProvisioner.provision(at:)` for
    /// that. Returns `nil` when the path is empty or missing.
    static func load(from path: String) throws -> WorkspaceHandle? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let url = URL(fileURLWithPath: trimmed, isDirectory: true)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            throw FilesystemError.workspaceUnavailable
        }

        // Canonicalize — resolve symlinks at the root so every containment
        // check compares apples to apples. The provisioner does the same.
        let canonical = url.resolvingSymlinksInPath().standardizedFileURL
        return WorkspaceHandle(canonicalRoot: canonical)
    }

    /// Internal hook used by `WorkspaceProvisioner` after it has created the
    /// directory tree. Keeps the canonicalization rule in one place.
    static func _fromProvisionedRoot(_ rootURL: URL) -> WorkspaceHandle {
        WorkspaceHandle(
            canonicalRoot: rootURL.resolvingSymlinksInPath().standardizedFileURL
        )
    }

    // MARK: - Path resolution
    //
    // `resolveSubpath` is the ONLY supported way to turn an agent-supplied
    // path string into a host URL. It refuses:
    //   - `..` traversal (both in the raw input and in the resolved result)
    //   - any resolved path that doesn't sit under `rootURL`
    //   - under `.workspaceExcludingCreds`, any path under Credentials/
    //   - under `.credentialsOnly`, any path not under Credentials/
    //
    // Callers are NOT expected to open or stat the returned URL — they must
    // route actual I/O through `AgentOSFilesystem`, which layers `O_NOFOLLOW`
    // on top of this check.

    /// Resolve a workspace-relative path string to a canonical host URL,
    /// enforcing the requested containment rule.
    ///
    /// Accepts inputs of the following shapes:
    ///   - `"Files/report.pdf"` (relative) → `<root>/.biscuits/files/report.pdf`
    ///   - `"/Files/report.pdf"` (rooted, workspace-relative) → same thing
    ///   - `"Credentials/openai.enc"` — only allowed in `.credentialsOnly`
    ///     mode, and only while the lock is unlocked.
    ///
    /// Host-absolute paths (e.g. `/etc/passwd`) are rejected outright — the
    /// workspace model treats anything outside the root as non-existent.
    func resolveSubpath(
        _ relativePath: String,
        containment: ContainmentMode = .workspaceExcludingCreds
    ) throws -> URL {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw FilesystemError.emptyPath }

        // Pre-check the raw input for `..` before path-joining. This catches
        // the most obvious escape attempts even on filesystems whose
        // `resolvingSymlinksInPath()` quietly normalises them away.
        let rawComponents = trimmed.split(separator: "/").map(String.init)
        if rawComponents.contains("..") {
            throw FilesystemError.pathTraversal(relativePath)
        }

        // Reject paths that resolve to the workspace root itself ("." / "./" /
        // "/" / empty after slash-strip). Returning the root would reveal the
        // existence of `Credentials/` and `.biscuits/` to any caller that lists
        // the returned URL — breaking the documented workspace-containment
        // guarantee that the vault is invisible at the share level.
        if rawComponents.allSatisfy({ $0 == "." }) || rawComponents.isEmpty {
            throw FilesystemError.pathTraversal(relativePath)
        }

        // Drop a single leading "/" so the agent can say either
        // "/Files/report.pdf" or "Files/report.pdf" interchangeably. The
        // workspace model treats both forms as workspace-relative.
        let stripped = trimmed.hasPrefix("/") ? String(trimmed.dropFirst()) : trimmed
        let candidate = virtualURL(forWorkspaceSubpath: stripped)
            ?? rootURL.appendingPathComponent(stripped)

        // Resolve + canonicalise. `resolvingSymlinksInPath()` returns the
        // same URL if the path doesn't exist yet, which is the behaviour we
        // want for writes to fresh files.
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL

        // Secondary traversal guard on the resolved path, in case symlink
        // resolution exposed a `..` that wasn't visible in the raw input.
        let resolvedComponents = resolved.pathComponents
        guard !resolvedComponents.contains("..") else {
            throw FilesystemError.pathTraversal(relativePath)
        }

        // Containment: the resolved path must start with the canonical root.
        // `pathComponents` comparison is more robust than string prefix —
        // it guards against a path like `/rootSibling/...` slipping past a
        // naïve `hasPrefix` on `/rootSiblin`.
        let rootComponents = rootURL.pathComponents
        guard resolvedComponents.starts(with: rootComponents) else {
            throw FilesystemError.outsideWorkspace(relativePath)
        }

        switch containment {
        case .workspaceOnly:
            break
        case .workspaceExcludingCreds:
            if isUnderCredentials(resolvedComponents) {
                throw FilesystemError.credentialsLocked(relativePath)
            }
            // BUG FIX (2026-05-03 audit): also deny the workspace's
            // plaintext API config and the at-rest master key. Both live
            // inside `<root>/.biscuits/` and were previously reachable via
            // every workspace-tool path (`hash_compute`, `archive_zip`,
            // `qr_decode`, `ffmpeg_probe`, `ssh_*`, `lsp_*`). The api.json
            // contains the user's plaintext provider API key; master.key
            // unlocks the entire credentials vault. Neither has any
            // legitimate agent-tool access path — internal callers
            // (`APIKeyStore`, `CredentialsLock.credentialsMasterKey`) reach
            // them via direct URLs from the WorkspaceHandle, not via
            // resolveSubpath. Hard deny here so a hash_compute(base64) /
            // archive_zip cannot exfiltrate them.
            if isSensitiveMetadata(resolvedComponents) {
                throw FilesystemError.credentialsLocked(relativePath)
            }
        case .credentialsOnly:
            guard isUnderCredentials(resolvedComponents) else {
                throw FilesystemError.outsideCredentials(relativePath)
            }
            guard credentialsLockState.isUnlocked else {
                throw FilesystemError.credentialsLocked(relativePath)
            }
        }
        return resolved
    }

    private func virtualURL(forWorkspaceSubpath stripped: String) -> URL? {
        let components = stripped.split(separator: "/").map(String.init)
        guard let first = components.first else { return nil }

        // BUG FIX (2026-05-18 audit, CRITICAL #5): bucket switch must be
        // case-INSENSITIVE to match the rest of the dual-path Credentials
        // deny. On case-insensitive APFS / HFS+ (the macOS default), a
        // lowercase `"credentials/foo.enc"` opens the SAME inode as
        // `"Credentials/foo.enc"`. Prior code's case-sensitive
        // `case "Credentials":` failed to match the lowercase form, fell
        // through to `default: return nil`, and then `resolveSubpath`
        // built the host URL via `rootURL.appendingPathComponent(stripped)`
        // — which DOES still resolve to the on-disk vault on case-insensitive
        // volumes. Combined with the now-fixed `isUnderCredentials` (CRIT
        // #1), this closes the second leg of the dual-path drift: the bucket
        // lookup and the deny check both case-fold so a single trick can't
        // bypass both. Compare via `caseInsensitiveCompare` (== `.orderedSame`).
        let base: URL
        if first.caseInsensitiveCompare("Downloads") == .orderedSame {
            base = downloadsURL
        } else if first.caseInsensitiveCompare("Documents") == .orderedSame {
            base = documentsURL
        } else if first.caseInsensitiveCompare("Projects") == .orderedSame {
            base = projectsURL
        } else if first.caseInsensitiveCompare("Files") == .orderedSame {
            base = filesURL
        } else if first.caseInsensitiveCompare("Skills") == .orderedSame {
            base = skillsURL
        } else if first.caseInsensitiveCompare("ChatHistory") == .orderedSame {
            base = chatHistoryURL
        } else if first.caseInsensitiveCompare("Credentials") == .orderedSame {
            base = credentialsURL
        } else {
            return nil
        }

        return components.dropFirst().reduce(base) { $0.appendingPathComponent($1) }
    }

    /// True iff the given resolved path component array sits under the
    /// canonical `credentialsURL`. Split out so both `.workspaceExcludingCreds`
    /// and `.credentialsOnly` branches share a single implementation.
    ///
    /// BUG FIX (2026-05-18 audit, HIGH): macOS APFS / HFS+ default volumes
    /// are case-INSENSITIVE on disk but Swift String comparison is
    /// case-SENSITIVE. A path like `/credentials/secrets.enc` (lowercase)
    /// opens the same inode as `/Credentials/secrets.enc` but the prior
    /// `starts(with: ["Credentials"])` returned false, leaking the entire
    /// vault past this deny via every `.workspaceExcludingCreds` caller
    /// (`ffmpeg_*`, `archive_*`, `hash_compute`, `ssh sftp_*`, `package_*`,
    /// `docker_*`, `lsp_*`, …). `AgentOSFilesystem.containedURL` was already
    /// hardened to caseInsensitiveCompare; this brings the WorkspaceHandle
    /// dual path back in sync. Keep these two paths consistent — flagged by
    /// memory `project_workspace_containment`.
    private func isUnderCredentials(_ resolvedComponents: [String]) -> Bool {
        let credComponents = credentialsURL.pathComponents
        guard resolvedComponents.count >= credComponents.count else { return false }
        for (lhs, rhs) in zip(resolvedComponents, credComponents) {
            if lhs.caseInsensitiveCompare(rhs) != .orderedSame { return false }
        }
        return true
    }

    /// True iff the resolved path is one of the workspace's sensitive
    /// metadata files (api.json, master.key, migration_log.json) that no
    /// agent-tool path has a legitimate reason to touch. Used by
    /// `.workspaceExcludingCreds` to close the exfiltration path that
    /// `hash_compute(base64)` / `archive_zip` would otherwise have on the
    /// plaintext API config and the master key that unlocks the entire
    /// credentials vault.
    ///
    /// BUG FIX (2026-05-18 audit, HIGH): same case-insensitivity fix as
    /// `isUnderCredentials` above. On APFS-CI, `.BISCUITS/MASTER.KEY` opens
    /// the same inode as `.biscuits/master.key` but the prior `==` array
    /// equality missed it.
    ///
    /// BUG FIX (2026-05-18 audit, MEDIUM-B): added `migration_log.json`.
    /// The legacy-data migrator writes full source/dest path triples to
    /// `<root>/.biscuits/migration_log.json`. The log persists indefinitely
    /// and would otherwise be reachable via every workspace tool path
    /// (`files_read`, `hash_compute`, `archive_zip`). The basenames + path
    /// triples surface the user's prior install layout — useful
    /// reconnaissance an attacker could feed back through other tools.
    private func isSensitiveMetadata(_ resolvedComponents: [String]) -> Bool {
        // BUG FIX (2026-05-19 audit, MEDIUM): previously did exact-length
        // array equality against the sensitive prefixes. A path that resolves
        // to a descendant of one of those entries (e.g. a future migration
        // that nests `master.key` under `<root>/.biscuits/master.key/v1/key`,
        // or a hardlink to `<root>/.biscuits/api.json/...` slipping through
        // path resolution) would slip past the gate because the lengths
        // wouldn't match. The deny is intent-based ("anything at or under
        // these sensitive prefixes is off limits to LLM-controlled tools"),
        // so the check should be prefix-based, not exact-length. The current
        // entries are all files so descendants don't exist on disk today —
        // this is defense-in-depth for the next time someone reshapes the
        // layout.
        let apiJsonComponents = apiConfigURL.pathComponents
        if Self.componentsStartWithIgnoringCase(resolvedComponents, apiJsonComponents) { return true }
        let masterKeyComponents = metadataURL.appendingPathComponent("master.key", isDirectory: false).pathComponents
        if Self.componentsStartWithIgnoringCase(resolvedComponents, masterKeyComponents) { return true }
        let migrationLogComponents = metadataURL.appendingPathComponent("migration_log.json", isDirectory: false).pathComponents
        if Self.componentsStartWithIgnoringCase(resolvedComponents, migrationLogComponents) { return true }
        return false
    }

    private static func componentsEqualIgnoringCase(_ lhs: [String], _ rhs: [String]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (l, r) in zip(lhs, rhs) {
            if l.caseInsensitiveCompare(r) != .orderedSame { return false }
        }
        return true
    }

    /// True iff `lhs` starts with `rhs` under case-insensitive component
    /// comparison. Used by `isSensitiveMetadata` so a sensitive entry's
    /// descendants also deny.
    private static func componentsStartWithIgnoringCase(_ lhs: [String], _ rhs: [String]) -> Bool {
        guard lhs.count >= rhs.count else { return false }
        for (l, r) in zip(lhs, rhs) {
            if l.caseInsensitiveCompare(r) != .orderedSame { return false }
        }
        return true
    }

    // MARK: - Default write path (new-file routing)
    //
    // File-creation tools (`files_write`, `notes_create`, `code_create`,
    // `image_generate`, etc.) that are called with a bare filename — no path
    // separator at all, no explicit `/Files/`, `/Downloads/`, or `/Credentials/`
    // prefix — route the new file under `<root>/Downloads/` instead of one of
    // the organized buckets. Rationale:
    //
    //   * The agent has no way to know which of the user's existing subfolders
    //     is the "right" place for a new generated report, so picking
    //     `Downloads/` is the user's mental model for "agent dropped something
    //     here; move it where you want it."
    //   * Edits to files that already exist keep writing in place — the caller
    //     must check existence first (see `VMFilesApp.files_write`).
    //   * Tools with an explicit subdirectory argument (`/Files/foo.md`,
    //     `/Credentials/secret`) bypass this entirely and honour what the
    //     agent asked for.
    //
    // `downloadsURL` is already populated by `WorkspaceProvisioner`; this
    // method is a thin accessor so call sites don't have to reach into the
    // subdirectory URL directly.

    /// Return the host URL a new file with the given bare filename should be
    /// written to. The filename is slugified to strip path separators — a
    /// defensive guard so a caller that accidentally hands in a rooted path
    /// can't escape the Downloads directory. Always lands under
    /// `<root>/Downloads/`.
    ///
    /// This function does NOT check whether the file exists. The caller is
    /// responsible for preserving an existing file's location (see Task 1 in
    /// the April 2026 provenance changes — edits stay in place).
    func defaultWritePath(for filename: String) -> URL {
        let safe = Self.sanitizeBareFilename(filename)
        return downloadsURL.appendingPathComponent(safe, isDirectory: false)
    }

    /// Strip any path separators, leading dots, `..` segments, and control
    /// characters from a filename so a bare name like `"report.md"` round-trips
    /// cleanly but an attempted `"../../etc/passwd"` collapses to `"etc_passwd"`.
    /// Keeping this private + `static` so every call site picks up the same rules.
    ///
    /// BUG FIX (2026-05-18 audit, HIGH-F): the previous single-pass
    /// `replacingOccurrences(of: "..", with: "")` left interleaved-dot
    /// inputs like `"....md"` partially stripped (`"..md"`) — the contract
    /// "no `..` survives" wasn't met. Loop until idempotent (bounded by an
    /// iteration cap so a pathological input can't spin).
    ///
    /// BUG FIX (2026-05-18 audit, LOW-B): also strip NUL bytes, ASCII
    /// control characters (0x01..0x1F + 0x7F), and `:` (a macOS path
    /// reserved character on the HFS+ heritage). NUL would truncate
    /// downstream POSIX paths early; control chars produce filenames the
    /// user can't easily delete from Finder.
    private static func sanitizeBareFilename(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "untitled" }
        // Collapse path separators to `_` — any caller passing a multi-component
        // path is by definition not using the "bare filename" contract, so we
        // flatten rather than resolve, guaranteeing the result stays inside
        // `Downloads/`.
        let flattened = trimmed
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
        // Replace NUL, ASCII control characters, and `:` with `_`. `:`
        // is reserved on macOS classic-Mac-OS-derived filesystems and
        // surfaces as `/` in some Finder paths; NUL would terminate
        // POSIX paths early on the receiving side.
        var sanitized = ""
        sanitized.reserveCapacity(flattened.count)
        for scalar in flattened.unicodeScalars {
            let v = scalar.value
            if v == 0 || (v < 0x20) || v == 0x7F || scalar == ":" {
                sanitized.append("_")
            } else {
                sanitized.unicodeScalars.append(scalar)
            }
        }
        // Strip `..` segments wholesale — loop until idempotent so
        // interleaved inputs (e.g. `"....md"`, `"..../etc"`) collapse
        // cleanly. The 16-iteration cap is well past any realistic
        // filename length and defends against pathological recursion.
        var safe = sanitized
        for _ in 0..<16 {
            guard safe.contains("..") else { break }
            safe = safe.replacingOccurrences(of: "..", with: "")
        }
        // Drop leading dots so the file is Finder-visible.
        let final = safe.drop(while: { $0 == "." })
        return final.isEmpty ? "untitled" : String(final)
    }

    // MARK: - Lock state pipe
    //
    // `CredentialsLock` lives on the main actor and publishes state changes
    // to whoever observes it. The workspace handle mirrors that state so
    // every file tool can cheaply ask `workspace.credentialsLockState.isUnlocked`
    // without having to hold a reference to the lock itself.

    /// Called by `CredentialsLock` whenever its `state` changes. Thin
    /// forwarder so the published property lives on the handle (where views
    /// already have a reference) rather than on the lock itself.
    func updateCredentialsLockState(_ newState: CredentialsLockState) {
        credentialsLockState = newState
    }
}

// MARK: - CredentialsLockState (mirror type)
//
// Why here and not in CredentialsLock.swift? Because `WorkspaceHandle.load(from:)`
// needs a default state before the lock itself is constructed during app boot —
// and `WorkspaceHandle` must compile standalone for Phase 1. `CredentialsLock`
// re-exports this state through its own API so call sites on the lock read
// naturally without forcing them to import the workspace layer.

/// Minimal public view of the credentials lock's state, used by
/// `WorkspaceHandle.resolveSubpath` to gate `.credentialsOnly` access.
enum CredentialsLockState: Equatable {
    case locked
    case unlocked(until: Date)

    /// True iff the lock is currently unlocked and has not expired.
    var isUnlocked: Bool {
        switch self {
        case .locked: return false
        case .unlocked(let until): return until > Date()
        }
    }
}
