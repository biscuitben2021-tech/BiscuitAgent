import Foundation
import Combine
#if canImport(Darwin)
import Darwin
#endif

/// Summary of a single organize sweep — returned to the agent so it can tell
/// the user which files moved where.
struct WorkspaceOrganizeSummary: Codable {
    struct Move: Codable {
        let from: String
        let to: String
        let kind: String
    }
    var moves: [Move] = []
    var skipped: [String] = []
    var errors: [String] = []

    var moveCount: Int { moves.count }
    var totalConsidered: Int { moves.count + skipped.count + errors.count }

    func asAgentString() -> String {
        var lines: [String] = []
        lines.append("Organized \(moves.count) file(s) out of \(totalConsidered) considered.")
        if !moves.isEmpty {
            lines.append("")
            lines.append("Moved:")
            for move in moves.prefix(30) {
                lines.append("  • \(move.from) → \(move.to)  [\(move.kind)]")
            }
            if moves.count > 30 {
                lines.append("  …and \(moves.count - 30) more")
            }
        }
        if !errors.isEmpty {
            lines.append("")
            lines.append("Errors:")
            for err in errors.prefix(10) {
                lines.append("  • \(err)")
            }
        }
        return lines.joined(separator: "\n")
    }
}

/// `WorkspaceOrganizer` is the single entry point every tool uses when it
/// needs to persist a file the agent produced. It guarantees:
///
///  * Every file lands in `/root/Workspace/<Kind>/…` instead of being dumped
///    at `/root/`.
///  * Directories exist before the first write (idempotent `mkdir -p`).
///  * Binary payloads (PNGs from `viz_*`, generated images) use the shared-
///    directory fast path so they don't go through the slow base64-over-serial
///    path in `LinuxBridge.writeFile`.
///  * A single auto-export hook fires after every successful save — this is
///    how FEATURE 4 (`ExportService`) plugs in without the organizer having to
///    know anything about export destinations.
///
/// The on-demand sweep (`organizeLooseFiles`) moves stray files from `/root/`
/// into the right category folder. It is gated behind `.confirm` permission at
/// the tool layer so the agent always asks the user first.
@MainActor
final class WorkspaceOrganizer: ObservableObject {
    private let bridge: LinuxBridge
    private unowned let settingsStore: BiscuitsSettingsStore

    // (Auto-export hook removed — replaced by workspace branching system)

    /// Directories we've already created this session — avoids re-running
    /// `mkdir -p` on every save.
    private var ensuredDirectories: Set<String> = []

    init(bridge: LinuxBridge, settingsStore: BiscuitsSettingsStore) {
        self.bridge = bridge
        self.settingsStore = settingsStore
    }

    // MARK: - Paths

    var workspaceRoot: String {
        let raw = settingsStore.settings.workspaceRoot.trimmingCharacters(in: .whitespaces)
        return raw.isEmpty ? "/root/Workspace" : raw
    }

    func folder(for kind: WorkspaceKind) -> String {
        "\(workspaceRoot)/\(kind.folderName)"
    }

    func path(for kind: WorkspaceKind, filename: String) -> String {
        "\(folder(for: kind))/\(sanitize(filename: filename))"
    }

    /// Resolved destination for an arbitrary inbound file. Used by the
    /// drag-and-drop importer (and any other caller that wants the organizer
    /// to pick the bucket from the filename's extension). Ensures the target
    /// folder exists, so the caller can immediately upload into `vmPath`.
    @discardableResult
    func resolve(filename: String) async -> (kind: WorkspaceKind, vmPath: String) {
        let kind = WorkspaceKind.categorize(path: filename)
        await ensureFolder(for: kind)
        return (kind, path(for: kind, filename: filename))
    }

    /// Strip path separators and leading dots so a caller can never escape the
    /// target folder. The `WorkspaceOrganizer` is the ONLY layer the agent can
    /// use to write into `Workspace/`, so this check is load-bearing.
    private func sanitize(filename: String) -> String {
        let replaced = filename
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .trimmingCharacters(in: .whitespaces)
        if replaced.isEmpty { return "untitled" }
        // Prevent hidden files unless caller explicitly asked for one via ".json" subfolder
        if replaced.hasPrefix(".") && !replaced.hasPrefix(".json") {
            return "_" + replaced
        }
        return replaced
    }

    // MARK: - Directory bootstrap

    /// Create every category folder up-front. Called once at AppCoordinator
    /// boot so the Files app shows an organized workspace on first launch.
    func ensureAllFolders() async {
        for kind in WorkspaceKind.allCases {
            await ensureFolder(for: kind)
        }
        // Extra hidden subfolder for JSON chat mirrors.
        let chatsJSON = "\(folder(for: .chat))/.json"
        if !ensuredDirectories.contains(chatsJSON) {
            _ = await bridge.exec("mkdir -p '\(shellEscape(chatsJSON))'", timeout: 5)
            ensuredDirectories.insert(chatsJSON)
        }
    }

    private func ensureFolder(for kind: WorkspaceKind) async {
        let dir = folder(for: kind)
        if ensuredDirectories.contains(dir) { return }
        _ = await bridge.exec("mkdir -p '\(shellEscape(dir))'", timeout: 5)
        ensuredDirectories.insert(dir)
    }

    // MARK: - Save

    /// Save binary data into the workspace. Returns the final VM path.
    /// Uses the shared-directory fast path so PNGs don't get base64-serialized.
    @discardableResult
    func save(kind: WorkspaceKind, filename: String, data: Data) async throws -> String {
        await ensureFolder(for: kind)

        let vmPath = path(for: kind, filename: filename)

        // Stage the bytes in /tmp on the host, let LinuxBridge copy them
        // across the shared mount. This is the SAME fast path `writeFile`
        // uses for >32 KB payloads, but we skip the base64 branch entirely.
        let tmpName = "ws_\(UUID().uuidString)_\(sanitize(filename: filename))"
        let stageURL = FileManager.default.temporaryDirectory.appendingPathComponent(tmpName)
        do {
            // TOCTOU guard: stage file lives in system `/var/folders/.../T/`
            // which is readable by any process in the user's login session
            // (and Spotlight-indexable, Time-Machine-scanned). Agent-authored
            // bytes can be anything including decrypted secrets staged before
            // upload to the VM. Narrow birth mode to 0600 via umask wrap so
            // the temp file is never world-readable during the short-lived
            // stage→upload window.
            let oldMask = umask(0o077)
            defer { umask(oldMask) }
            try data.write(to: stageURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stageURL.path)
        } catch {
            throw NSError(
                domain: "WorkspaceOrganizer", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Could not stage file: \(error.localizedDescription)"]
            )
        }
        defer { try? FileManager.default.removeItem(at: stageURL) }

        try await bridge.uploadFile(from: stageURL, to: vmPath)
        return vmPath
    }

    /// Save a UTF-8 text string. Prefers the direct text path for small
    /// payloads so markdown/JSON chat snapshots don't have to hit the tmp
    /// staging dance every turn.
    @discardableResult
    func saveText(kind: WorkspaceKind, filename: String, content: String) async throws -> String {
        await ensureFolder(for: kind)
        let vmPath = path(for: kind, filename: filename)
        try await bridge.writeFile(vmPath, content: content)
        return vmPath
    }

    /// Save into the hidden `.json/` subfolder under Chats — keeps the chat
    /// listing clean for users browsing via Files.
    @discardableResult
    func saveChatJSON(filename: String, content: String) async throws -> String {
        let dir = "\(folder(for: .chat))/.json"
        if !ensuredDirectories.contains(dir) {
            _ = await bridge.exec("mkdir -p '\(shellEscape(dir))'", timeout: 5)
            ensuredDirectories.insert(dir)
        }
        let vmPath = "\(dir)/\(sanitize(filename: filename))"
        try await bridge.writeFile(vmPath, content: content)
        return vmPath
    }

    // (fireAutoExport removed — replaced by workspace branching system)

    // MARK: - Categorization

    func categorize(path: String) -> WorkspaceKind {
        WorkspaceKind.categorize(path: path)
    }

    // MARK: - Phase 23 spec API
    //
    // Thin convenience surface that matches the Phase 23 acceptance contract:
    //   bootstrap() / resolve(filename:hint:) / sweepLoose()
    //
    // These wrap the existing methods so VM apps and AppCoordinator can use the
    // intended names. `resolve(filename:hint:)` is sync — folders are created
    // up-front by `bootstrap()` so callers don't need to await on every write.

    /// Create every category folder under the workspace root. Idempotent —
    /// safe to call repeatedly. Use this once at app launch (after the Linux
    /// bridge reports ready) so the Files / Workspace apps render immediately.
    func bootstrap() async {
        await ensureAllFolders()
    }

    /// Compute the destination path for a file the agent is about to write.
    /// If `hint` is supplied, the file routes into that bucket; otherwise the
    /// extension is used to pick a bucket via `WorkspaceKind.categorize`.
    /// Always returns an absolute path under `<workspaceRoot>/<Bucket>/`.
    func resolve(filename: String, hint: WorkspaceKind? = nil) -> String {
        let kind = hint ?? WorkspaceKind.categorize(path: filename)
        return path(for: kind, filename: filename)
    }

    /// One-shot sweep of `/root` (top level only): classify each loose file
    /// by extension and move it into the matching workspace bucket. Hidden
    /// dotfiles, anything already inside the workspace root, and contents of
    /// `/root/documents/` are left untouched. Wraps `organizeLooseFiles`.
    @discardableResult
    func sweepLoose() async -> WorkspaceOrganizeSummary {
        await organizeLooseFiles(rootPath: "/root")
    }

    // MARK: - On-demand sweep

    /// Walk the user's home directory and move loose files into the right
    /// category folders. Never touches files that already live under the
    /// workspace root or inside an existing hidden/system folder.
    ///
    /// Exposed to the agent as the `workspace_organize` tool (gated
    /// `.confirm`) so the user always approves the move.
    ///
    /// BUG FIX (2026-05-18 audit, CRITICAL #6): validate `rootPath` is a
    /// safe sweep target before issuing the `find`. The tool parameter
    /// flows in from the LLM unchecked — prior to this guard an agent
    /// could pass `/etc`, `/Users/<u>/.ssh`, or any other path the bridge
    /// has access to, and the subsequent `moveFile` would relocate
    /// arbitrary files into the workspace. The `.confirm` permission
    /// surfaces the LLM-controlled root in the prompt summary, but a user
    /// clicking "approve" sees only the user-facing summary string and
    /// not necessarily that the agent picked `/etc`.
    /// Allow ONLY: `/root` (the user's home in the VM), `/root/Workspace`
    /// and its subpaths, the configured workspaceRoot and its subpaths,
    /// or `/tmp` (transient and self-cleaning). Reject anything else.
    func organizeLooseFiles(rootPath: String = "/root") async -> WorkspaceOrganizeSummary {
        var summary = WorkspaceOrganizeSummary()

        guard Self.isPermittedSweepRoot(rootPath, workspaceRoot: workspaceRoot) else {
            summary.errors.append("Refusing to organize outside the workspace: \(rootPath)")
            return summary
        }

        await ensureAllFolders()

        // List the top level of /root — we only sweep one directory deep.
        // Going recursive would fight with users who keep their own folder
        // structure. One-level sweeps map to "clean up my downloads" intuition.
        let result = await bridge.exec(
            "find '\(shellEscape(rootPath))' -maxdepth 1 -type f -not -name '.*' 2>/dev/null",
            timeout: 15
        )
        guard result.exitCode == 0 else {
            summary.errors.append("Could not scan \(rootPath): \(result.stdout)")
            return summary
        }

        let paths = result.stdout
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        for path in paths {
            // Never move files that already live inside the workspace.
            if path.hasPrefix(workspaceRoot) {
                summary.skipped.append(path)
                continue
            }
            // Skip hidden files / bootloader junk
            let name = (path as NSString).lastPathComponent
            if name.hasPrefix(".") {
                summary.skipped.append(path)
                continue
            }

            let kind = categorize(path: path)
            let destination = self.path(for: kind, filename: name)

            // If a file of the same name already exists at the destination,
            // append a numeric suffix so we don't clobber prior history.
            let finalDestination = await uniquePath(preferred: destination)

            do {
                await ensureFolder(for: kind)
                try await bridge.moveFile(from: path, to: finalDestination)
                summary.moves.append(
                    WorkspaceOrganizeSummary.Move(
                        from: path,
                        to: finalDestination,
                        kind: kind.displayName
                    )
                )
            } catch {
                summary.errors.append("Could not move \(path): \(error.localizedDescription)")
            }
        }

        return summary
    }

    /// Append a numeric suffix if the destination already exists. Called from
    /// `organizeLooseFiles` so a sweep can't silently overwrite earlier files.
    private func uniquePath(preferred: String) async -> String {
        if await bridge.exists(preferred) == false { return preferred }
        let ns = preferred as NSString
        let dir = ns.deletingLastPathComponent
        let base = (ns.lastPathComponent as NSString).deletingPathExtension
        let ext = ns.pathExtension
        for i in 1...999 {
            let candidate: String
            if ext.isEmpty {
                candidate = "\(dir)/\(base)_\(i)"
            } else {
                candidate = "\(dir)/\(base)_\(i).\(ext)"
            }
            if await bridge.exists(candidate) == false { return candidate }
        }
        // Extremely unlikely — fall back to a UUID suffix.
        let uuid = UUID().uuidString.prefix(8)
        if ext.isEmpty { return "\(dir)/\(base)_\(uuid)" }
        return "\(dir)/\(base)_\(uuid).\(ext)"
    }

    // MARK: - Introspection

    /// Count regular files in a directory. Returns 0 if the directory does
    /// not exist or cannot be read. Used by `workspace_info`.
    func countFilesShellOut(in dir: String) async -> Int {
        let r = await bridge.exec(
            "find '\(shellEscape(dir))' -maxdepth 1 -type f 2>/dev/null | wc -l",
            timeout: 5
        )
        return Int(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    // MARK: - Shell escaping

    private func shellEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "'", with: "'\\''")
    }

    // MARK: - Sweep root validation
    //
    // BUG FIX (2026-05-18 audit, CRITICAL #6): the LLM controls
    // `rootPath` via the `workspace_organize` tool argument. Without
    // validation, an agent can pass `/etc`, `/Users/<u>/.ssh`, or any
    // other path the bridge can access and the subsequent `find` +
    // `moveFile` will sweep files OUT OF those paths into the workspace.
    // The `.confirm` prompt summary shows the path but is easy to miss.
    // Hard-code an allowlist of legitimate sweep targets so the parameter
    // is only useful for the design intent: sweeping inside the user's
    // VM home or the workspace tree.

    /// Returns true iff `path` is a legitimate sweep root: `/root` itself,
    /// `/root/Workspace` and its subpaths, the configured `workspaceRoot`
    /// and its subpaths, or `/tmp` / `/var/tmp` (transient scratch).
    /// Rejects paths containing `..` traversal segments regardless of the
    /// prefix.
    static func isPermittedSweepRoot(_ rawPath: String, workspaceRoot: String) -> Bool {
        let path = rawPath.trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty else { return false }
        // Hard refusal on any `..` segment — defense-in-depth over the
        // prefix check below.
        if path.split(separator: "/", omittingEmptySubsequences: true).contains("..") {
            return false
        }
        // Absolute-path requirement: the tool's contract is "VM-absolute
        // sweep root." Relative paths get rejected so a future caller
        // can't accidentally pass a relative path that resolves to the
        // wrong place.
        guard path.hasPrefix("/") else { return false }
        // Normalised workspace root (strip trailing slash for prefix
        // comparison; we compare both exact match and `<root>/` prefix).
        let trimmedWorkspaceRoot: String = {
            var r = workspaceRoot
            while r.hasSuffix("/") && r.count > 1 { r.removeLast() }
            return r
        }()
        // Allowlist.
        let permittedExact: Set<String> = ["/root", "/tmp", "/var/tmp"]
        if permittedExact.contains(path) { return true }
        if path == trimmedWorkspaceRoot { return true }
        let permittedPrefixes: [String] = [
            "/root/",
            "/tmp/",
            "/var/tmp/",
            "\(trimmedWorkspaceRoot)/"
        ]
        for prefix in permittedPrefixes {
            if path.hasPrefix(prefix) { return true }
        }
        return false
    }
}
