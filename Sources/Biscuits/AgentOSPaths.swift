// AgentOSPaths.swift — Single source of truth for AgentOS filesystem layout.
// Location: Sources/Biscuits/v2/
//
// Replaces every hard-coded "/root", "/mnt/shared", "/mnt/workspace/" string
// that Biscuits inherited from the Linux VM backend.
//
// The AgentOS root lives under the user's Application Support directory so
// macOS treats it as app-managed state (Time Machine backs it up, iCloud
// skips it). All agent shell and file operations are confined here by the
// seatbelt profile generated in AgentOSSandbox.

import Foundation

enum AgentOSPaths {
    // MARK: - Root resolution
    //
    // The AgentOS root is chosen by the user on first launch. Stored as an
    // absolute path string in UserDefaults. Until the user has picked a
    // location, `isConfigured` is false and the app surfaces a setup
    // screen blocking every other interaction.
    //
    // A legacy path (`~/Library/Application Support/Biscuits/v2/AgentOS`)
    // is kept as a `legacyRoot` for migration detection — if it exists
    // with content, the setup view offers to move it to the new spot.

    static let rootPathDefaultsKey = "AgentOSRootPath"

    /// Whether the user has completed the first-run folder selection.
    ///
    /// Only reads UserDefaults — does NOT stat the filesystem. Earlier versions
    /// called `fileExists(atPath:)` here, which made the setup overlay flicker
    /// in and out on every `NSApplication.didBecomeActiveNotification` whenever
    /// macOS briefly failed a `stat()` (iCloud sync in progress, TCC permission
    /// race, rename-in-flight, etc.) — users saw a full-height white setup
    /// card slam over the chat for a frame at a time. If the folder is
    /// legitimately missing, `AgentOSBootstrap.provision()` re-creates it at
    /// boot via `createDirectory(withIntermediateDirectories: true)`. The only
    /// way back to the unconfigured state is an explicit `clearRoot()` call.
    static var isConfigured: Bool {
        guard let raw = UserDefaults.standard.string(forKey: rootPathDefaultsKey),
              !raw.isEmpty else { return false }
        return true
    }

    /// Default suggested path shown on the setup screen — visible, obvious,
    /// user-manageable. Users who want something else hit "Choose another folder".
    static var suggestedDefaultRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("AgentOS", isDirectory: true)
    }

    /// Legacy path where prior app versions stored AgentOS data. Used by
    /// the setup view to detect content that should be migrated.
    static var legacyRoot: URL {
        // BUG FIX: `urls(for:in:).first!` could crash if the system Application
        // Support directory is unavailable (sandboxed runners, container migration
        // edge cases). Fall back to the home-directory layout instead — the
        // legacy path is a migration probe, missing-on-read is fine.
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("Biscuits", isDirectory: true)
            .appendingPathComponent("v2", isDirectory: true)
            .appendingPathComponent("AgentOS", isDirectory: true)
    }

    /// Current AgentOS root — the "drive" everything else hangs off. Reads
    /// the user-chosen path from UserDefaults; falls back to the suggested
    /// default so type-safe callers never crash. Actual gating happens via
    /// `isConfigured`.
    static var root: URL {
        if let stored = UserDefaults.standard.string(forKey: rootPathDefaultsKey),
           !stored.isEmpty,
           stored.hasPrefix("/") {
            // Require absolute paths. A relative `stored` (writable from any
            // same-user process via `defaults write`) would resolve against the
            // CWD, making workspace containment CWD-dependent — `containedURL`
            // would then accept paths under whatever CWD the app happened to
            // start with. Reject silently and fall back to the suggested
            // default so the setup wizard treats the install as unconfigured.
            return URL(fileURLWithPath: stored, isDirectory: true)
        }
        return suggestedDefaultRoot
    }

    /// Persist a new root location. Does NOT create the directory or migrate
    /// content — that's the setup view's job so it can surface errors to the
    /// user. Just stores the path string.
    static func setRoot(_ url: URL) {
        UserDefaults.standard.set(url.standardizedFileURL.path, forKey: rootPathDefaultsKey)
    }

    /// Reset to the unconfigured state. Used by the "Change location" flow
    /// to force the setup view to reappear.
    static func clearRoot() {
        UserDefaults.standard.removeObject(forKey: rootPathDefaultsKey)
    }

    // Conceptual "home" for the agent (replaces the Linux /root).
    static var home: URL      { root.appendingPathComponent("home",      isDirectory: true) }
    static var workspace: URL { root.appendingPathComponent("workspace", isDirectory: true) }
    static var branches: URL  { root.appendingPathComponent(".branches", isDirectory: true) }
    static var documents: URL { root.appendingPathComponent("documents", isDirectory: true) }
    static var code: URL      { root.appendingPathComponent("code",      isDirectory: true) }
    static var uploads: URL   { root.appendingPathComponent("uploads",   isDirectory: true) }
    static var config: URL    { root.appendingPathComponent(".config",   isDirectory: true) }
    static var notes: URL     { root.appendingPathComponent("notes",     isDirectory: true) }
    static var downloads: URL { root.appendingPathComponent(".downloads", isDirectory: true) }

    /// Path that the sandbox profile file is written to.
    static var sandboxProfile: URL { config.appendingPathComponent("sandbox.sb") }

    /// All directories AgentOSBootstrap must create on first launch.
    static var seedDirectories: [URL] {
        [home, workspace, branches, documents, code, uploads, config, notes, downloads]
    }

    // MARK: - Agent-facing path <-> host URL translation
    //
    // The agent still speaks the conceptual paths it knew from the Linux VM
    // ("/workspace/foo", "/home/x"). We translate those to real host URLs
    // under `root` so every filesystem operation stays inside the sandbox.

    /// The conceptual root the agent sees. All its paths are relative to this.
    static let agentRootPrefix = "/"

    /// Translate an agent-facing path (e.g. "/workspace/proj/file.txt" or
    /// "workspace/proj/file.txt") to a concrete host URL under `root`.
    /// Rejects paths that escape the root via ".." traversal or absolute
    /// paths that don't start with a known top-level segment.
    ///
    /// SECURITY (CRITICAL fix, 2026-05-18 core-services audit): every
    /// return path now also enforces (a) symlink-resolved containment
    /// re-check, and (b) Credentials/.biscuits-master.key deny. The
    /// virtual `/Files`, `/Skills`, `/ChatHistory` branch previously
    /// skipped both — callers that consume `hostURL` directly (VMFilesApp
    /// preview, VMDatabaseApp open, AgentOSCompatibility) bypassed the
    /// dual-path Credentials deny that `AgentOSFilesystem.containedURL`
    /// enforces, so a planted symlink under `<workspace>/.biscuits/files/`
    /// resolving into `<workspace>/Credentials/` would have leaked the
    /// vault through `files_preview` → `NSWorkspace.shared.open`.
    /// Moving the guard here makes it the canonical translation choke
    /// point — `AgentOSFilesystem.containedURL` keeps its own copy as
    /// defense-in-depth for the agent-driven I/O path.
    static func hostURL(forAgentPath agentPath: String) throws -> URL {
        var trimmed = agentPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw AgentOSPathError.empty }

        // MEDIUM fix (M4, 2026-05-18 core-services audit): reject `..`
        // traversal on the agent's LITERAL input before the legacy-prefix
        // rewrite. The post-rewrite check still runs as belt-and-braces,
        // but rejecting early means a future change to `legacyPrefixes`
        // that introduces a rewrite expanding `..` (or absorbing it) can't
        // silently bypass traversal protection.
        let rawComponents = trimmed.split(separator: "/").map(String.init)
        if rawComponents.contains("..") { throw AgentOSPathError.escape(agentPath) }

        // Legacy Linux-VM path rewrites. Many consumer files still speak the
        // old names ("/root/documents/foo.txt", "/mnt/workspace/proj/x.md").
        // Rather than edit ~30 files to say "/home" and "/workspace", we
        // rewrite here so everything transparently lands in the right place.
        // These mappings are what the agent *sees* when it issues a path;
        // the host URL is always under `AgentOSPaths.root`.
        let legacyPrefixes: [(String, String)] = [
            ("/root/", "/home/"),
            ("/mnt/workspace/", "/workspace/"),
            ("/mnt/shared/", "/uploads/")
        ]
        for (old, new) in legacyPrefixes where trimmed.hasPrefix(old) {
            trimmed = new + String(trimmed.dropFirst(old.count))
            break
        }
        // Bare "/root" or "/mnt/workspace" with no trailing slash: treat as home / workspace root.
        if trimmed == "/root" { trimmed = "/home" }
        if trimmed == "/mnt/workspace" { trimmed = "/workspace" }
        if trimmed == "/mnt/shared" { trimmed = "/uploads" }

        let isRooted = trimmed.hasPrefix("/")
        var components = trimmed.split(separator: "/").map(String.init)
        // Reject parent-dir escapes early — final check below is the actual guard.
        if components.contains("..") { throw AgentOSPathError.escape(agentPath) }

        let candidateURL: URL
        if let virtualURL = hostURLForVirtualComponents(components) {
            candidateURL = virtualURL
        } else {
            // If the agent used a bare relative path ("notes.md") treat it as home-relative.
            if !isRooted {
                components.insert("home", at: 0)
            }

            let resolved = components.reduce(root) { $0.appendingPathComponent($1) }
                .standardizedFileURL
            // Belt & braces: the standardized URL must still begin with root.
            guard resolved.path.hasPrefix(root.standardizedFileURL.path) else {
                throw AgentOSPathError.escape(agentPath)
            }
            candidateURL = resolved
        }

        // CRITICAL fix (C4): symlink-resolve and re-check containment + vault
        // deny BEFORE returning. Same checks `AgentOSFilesystem.containedURL`
        // performs, hoisted to the translation layer so every caller (and not
        // just the agent-driven filesystem path) benefits. Without this, a
        // planted symlink at `<workspace>/.biscuits/files/symlink-to-creds`
        // that resolves into `<workspace>/Credentials/` would be opened by
        // any caller that only goes through `hostURL` (`VMFilesApp` preview,
        // `VMDatabaseApp` open, etc.).
        let rootCanonical = root.resolvingSymlinksInPath().standardizedFileURL
        let resolved = candidateURL.resolvingSymlinksInPath().standardizedFileURL
        let rootComps = rootCanonical.pathComponents
        let resolvedComps = resolved.pathComponents
        guard resolvedComps.starts(with: rootComps) else {
            throw AgentOSPathError.escape(agentPath)
        }
        guard !resolvedComps.contains("..") else {
            throw AgentOSPathError.escape(agentPath)
        }
        let tailComps = Array(resolvedComps.dropFirst(rootComps.count))
        // Credentials vault deny — match `containedURL` logic byte-for-byte.
        // Compose to NFC first so an NFD-normalised "Credentials" component
        // (`Credentials` with combining marks) still hits the gate on APFS.
        if let firstTail = tailComps.first {
            let normalised = firstTail.precomposedStringWithCanonicalMapping
            if normalised.caseInsensitiveCompare("Credentials") == .orderedSame {
                throw AgentOSPathError.escape(agentPath)
            }
        }
        // Sensitive workspace-metadata deny (.biscuits/api.json + master.key + migration_log.json)
        // HIGH fix (deep-bug-hunt): changed `== 2` to `>= 2` to match
        // AgentOSFilesystem.containedURL and WorkspaceHandle.isSensitiveMetadata.
        // The exact-count check missed descendant paths (.biscuits/master.key/...).
        // Also added migration_log.json to keep in sync with the dual-path rule.
        if tailComps.count >= 2 {
            let p0 = tailComps[0].precomposedStringWithCanonicalMapping
            let p1 = tailComps[1].precomposedStringWithCanonicalMapping
            if p0.caseInsensitiveCompare(".biscuits") == .orderedSame,
               (p1.caseInsensitiveCompare("api.json") == .orderedSame ||
                p1.caseInsensitiveCompare("master.key") == .orderedSame ||
                p1.caseInsensitiveCompare("migration_log.json") == .orderedSame) {
                throw AgentOSPathError.escape(agentPath)
            }
        }
        return resolved
    }

    /// Reverse mapping for display purposes (tree view, error messages)
    /// and — critically — for the round-trip back through `containedURL`
    /// during `AgentOSFilesystem.search` to enforce the Credentials deny.
    ///
    /// SECURITY (CRITICAL fix, 2026-05-18 core-services audit): use
    /// `pathComponents.starts(with:)` instead of a string `hasPrefix` to
    /// match the canonical-form comparison `containedURL` uses. With a
    /// `hasPrefix("/Users/bob/AgentOS")` test, a sibling directory like
    /// `/Users/bob/AgentOS-other/Credentials/secrets.enc` would match
    /// (prefix is a substring of the sibling path), then
    /// `dropFirst(rootPath.count)` would yield `-other/Credentials/...`
    /// — re-fed into `containedURL`, the FIRST tail component is `-other`,
    /// NOT `Credentials`, so the Credentials-deny gate is skipped and a
    /// `files_search` could leak host paths of an unrelated workspace's
    /// vault. The `pathComponents` check rejects the sibling outright.
    static func agentPath(forHostURL url: URL) -> String {
        for (hostRoot, agentRoot) in virtualAgentRoots {
            if let suffix = relativeSuffix(of: url, under: hostRoot) {
                return agentRoot + suffix
            }
        }
        let rootComps = root.standardizedFileURL.pathComponents
        let fullComps = url.standardizedFileURL.pathComponents
        guard fullComps.starts(with: rootComps) else { return url.path }
        let tail = Array(fullComps.dropFirst(rootComps.count))
        return tail.isEmpty ? "/" : "/" + tail.joined(separator: "/")
    }

    private static var virtualAgentRoots: [(hostRoot: URL, agentRoot: String)] {
        let metadata = root.appendingPathComponent(".biscuits", isDirectory: true)
        return [
            (metadata.appendingPathComponent("files", isDirectory: true), "/Files"),
            (metadata.appendingPathComponent("skills", isDirectory: true), "/Skills"),
            (metadata.appendingPathComponent("chat-history", isDirectory: true), "/ChatHistory")
        ]
    }

    private static func hostURLForVirtualComponents(_ components: [String]) -> URL? {
        guard let first = components.first else { return nil }
        let metadata = root.appendingPathComponent(".biscuits", isDirectory: true)
        // HIGH fix (deep-bug-hunt): use case-insensitive comparison to
        // match WorkspaceHandle.virtualURL behavior. On APFS-CI (the macOS
        // default), "/files/foo" and "/Files/foo" open the same inode but
        // the case-sensitive switch missed the lowercase form.
        let normalized = first.precomposedStringWithCanonicalMapping
        let base: URL
        if normalized.caseInsensitiveCompare("Files") == .orderedSame {
            base = metadata.appendingPathComponent("files", isDirectory: true)
        } else if normalized.caseInsensitiveCompare("Skills") == .orderedSame {
            base = metadata.appendingPathComponent("skills", isDirectory: true)
        } else if normalized.caseInsensitiveCompare("ChatHistory") == .orderedSame {
            base = metadata.appendingPathComponent("chat-history", isDirectory: true)
        } else {
            return nil
        }
        return components.dropFirst().reduce(base) { $0.appendingPathComponent($1) }
            .standardizedFileURL
    }

    private static func relativeSuffix(of url: URL, under base: URL) -> String? {
        let baseComponents = base.standardizedFileURL.pathComponents
        let urlComponents = url.standardizedFileURL.pathComponents
        guard urlComponents.starts(with: baseComponents) else { return nil }
        let rest = urlComponents.dropFirst(baseComponents.count)
        return rest.isEmpty ? "" : "/" + rest.joined(separator: "/")
    }
}

enum AgentOSPathError: LocalizedError {
    case empty
    case escape(String)

    var errorDescription: String? {
        switch self {
        case .empty: return "Empty path"
        case .escape(let p): return "Path escapes AgentOS root: \(p)"
        }
    }
}
