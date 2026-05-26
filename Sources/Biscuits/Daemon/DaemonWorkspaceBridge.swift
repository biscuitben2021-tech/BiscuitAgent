// DaemonWorkspaceBridge.swift — Read-only workspace access for the daemon.
// Location: Sources/Biscuits/v2/Daemon/
//
// WHY THIS EXISTS
// ---------------
// Until now, daemon-mode autonomous tasks ran with `WebSearchTool` only —
// no shell, no file, no code. That was the safety floor: the daemon
// process is long-lived and runs unattended, so any tool that could
// mutate the filesystem or execute arbitrary code on the host was
// off-limits by design (see DaemonTaskHost.swift §"intentionally does
// NOT own").
//
// This file relaxes the floor *strictly* by adding a READ-ONLY surface
// onto the user's workspace. The daemon can now run autonomous tasks
// that need to consult workspace files — "summarize the meeting notes
// from last week", "what did I decide about the auth refactor", "find
// the file where I wrote the budget proposal" — without any path that
// could write, rename, delete, or execute. The unlock is significant:
// it's the difference between a daemon that's only useful for
// web-research summaries and one that can actually answer questions
// about the user's own data while they're away.
//
// SAFETY MODEL
// ------------
// The bridge layers four guards in order:
//
//   1. Workspace handle: every path resolves through `WorkspaceHandle`-
//      style canonicalisation. The daemon's `AgentOSFilesystem` instance
//      uses the same `AgentOSPaths.root` the GUI process uses (read from
//      shared UserDefaults), so containment is identical.
//   2. `..` traversal refusal: `AgentOSFilesystem.containedURL`
//      enforces both raw-input and post-resolve checks (see fix #50).
//   3. `O_NOFOLLOW` on every read: a TOCTOU symlink swap between check
//      and open returns ELOOP rather than escaping the workspace
//      (see fix #50 hardening on AgentOSFilesystem).
//   4. Hard Credentials deny: even if a path resolves into the
//      Credentials/ subtree (planted symlink or explicit
//      `/Credentials/foo` argument), `containedURL` throws
//      `credentialsLocked` (see fix #96). The daemon does NOT have
//      `CredentialsLock` so there's no unlock path here at all — the
//      vault is permanently invisible to daemon-mode tasks.
//
// The bridge itself adds NO write methods. The four exposed operations
// are `listDirectory`, `readFile`, `search`, `fileInfo`, all read-only.
// Any future addition must be reviewed against this safety model.
//
// THE "XPC BRIDGE" QUESTION
// -------------------------
// The original framing was "daemon worker that has read-only workspace
// access via XPC bridge". In v2 that turns out to be unnecessary
// machinery: both processes already share the workspace folder on disk
// AND share UserDefaults via cfprefsd, so an XPC mediator would only
// add latency without changing the security posture (the bridge is
// read-only here, locally; an XPC server would also have to be
// read-only — same constraint, same code).
//
// If we ever need cross-process coordination (write conflict resolution,
// live workspace events, GUI-mediated permission prompts), THIS file is
// the right boundary to put XPC behind: every daemon read goes through
// `DaemonWorkspaceBridge`, so swapping its implementation for an XPC
// proxy is a one-file change.

import Foundation

/// Read-only workspace access for daemon-mode autonomous tasks. Created
/// once per daemon process and shared across every running task's tool
/// router; tasks themselves never see the bridge directly — they reach
/// it through the four agent-facing tools provided by
/// `DaemonReadOnlyFilesProvider`.
@MainActor
final class DaemonWorkspaceBridge {

    /// The underlying filesystem layer. The daemon owns its own instance
    /// (separate from the GUI process's instance) but both resolve to
    /// the same on-disk root via `AgentOSPaths.root` reading from
    /// shared UserDefaults.
    let filesystem: AgentOSFilesystem

    /// True when the user has completed first-run workspace setup and
    /// the daemon can therefore answer file-tool calls. Captured at
    /// init so subsequent writes to UserDefaults from the GUI don't
    /// race the daemon's tool dispatch.
    let isAvailable: Bool

    /// Cap on the bytes a single `readFile` call returns to the LLM.
    /// Daemon-mode tasks have no human in the loop — a runaway 50 MB
    /// log file would swallow the model's context window before
    /// anything useful happened. Matches the cap pattern used in
    /// XLSXWriter and the file preview pane.
    static let maxReadBytes = 64 * 1024

    /// Hard front-door rejection ceiling. A file whose `stat` size exceeds
    /// this threshold is rejected outright BEFORE any read syscall, so an
    /// adversarial workspace file (a planted swap file, a `dd` log, a
    /// checked-in binary) can NEVER push the daemon to materialise the
    /// full bytes in memory. 16× the surfaced cap leaves headroom for
    /// legitimate files that happen to be a bit larger than the
    /// surface-to-LLM cap (e.g. a 256 KB markdown note we still want to
    /// read the first 64 KB of), while keeping the worst-case allocation
    /// at ~1 MB rather than the multi-GB DoS the prior code allowed.
    /// A truly streaming read with a hard byte cap requires plumbing a
    /// `maxBytes:` parameter into `AgentOSFilesystem.readFileBytes` —
    /// that change is reserved for a separate Core Services-owned pass;
    /// this front-door rejection is the surgical fix that does not
    /// require crossing the AgentOSFilesystem boundary.
    static let maxStatBytes = (64 * 1024) * 16

    /// Construct a daemon-side bridge against the user's workspace. The
    /// `isAvailable` flag is computed at init time from
    /// `AgentOSPaths.isConfigured`; if false, every public method
    /// throws `BridgeError.workspaceUnavailable`.
    init() {
        self.filesystem = AgentOSFilesystem()
        self.isAvailable = AgentOSPaths.isConfigured
        if !isAvailable {
            BiscuitsLog.assistant.warning(
                "DaemonWorkspaceBridge: workspace is not configured — daemon read-only file tools will reject all calls until the GUI completes first-run setup"
            )
        }
    }

    enum BridgeError: Error, LocalizedError {
        case workspaceUnavailable
        case readTooLarge(bytes: Int, cap: Int)
        var errorDescription: String? {
            switch self {
            case .workspaceUnavailable:
                return "Workspace is not configured. The daemon cannot read files until the user completes first-run setup in the GUI."
            case .readTooLarge(let bytes, let cap):
                return "File is \(bytes) bytes — exceeds the \(cap)-byte daemon read cap. Reads from the daemon are bounded so a runaway file can't pin the model's context."
            }
        }
    }

    // MARK: - Read API
    //
    // Every method validates `isAvailable` before delegating. A daemon
    // task that calls a file tool against an unconfigured workspace
    // gets a clear, actionable error rather than crashing or returning
    // empty data.

    /// List a directory under the workspace. `path` is resolved through
    /// `AgentOSFilesystem.containedURL` so traversal and Credentials
    /// access are denied uniformly with the GUI side.
    func listDirectory(_ path: String?) async throws -> [LinuxFileNode] {
        guard isAvailable else { throw BridgeError.workspaceUnavailable }
        return try await filesystem.listDirectory(path)
    }

    /// Read a file as a UTF-8 string. Bytes beyond `maxReadBytes` are
    /// truncated and the caller (the tool provider) appends a clear
    /// "[truncated]" marker to the returned text.
    func readFile(_ path: String) async throws -> (text: String, truncated: Bool) {
        guard isAvailable else { throw BridgeError.workspaceUnavailable }
        // Stat first to enforce both caps:
        //  (1) `maxStatBytes` is the hard front-door rejection — an
        //      absurdly oversized file refuses the read entirely so a
        //      planted multi-GB workspace file cannot DoS the daemon
        //      process. The agent sees `readTooLarge` and moves on.
        //  (2) `maxReadBytes` is the soft cap — files larger than this
        //      but smaller than `maxStatBytes` are still read, then
        //      sliced to the head. Worst-case allocation here is
        //      bounded by `maxStatBytes` (~1 MB), not the prior code's
        //      whole-file Data which could be GB-sized.
        let info = try await filesystem.fileInfo(path)
        if info.size > Int64(Self.maxStatBytes) {
            throw BridgeError.readTooLarge(bytes: Int(info.size), cap: Self.maxStatBytes)
        }
        if info.size > Int64(Self.maxReadBytes) {
            // Read only the prefix we'll surface — `readFileBytes`
            // returns the full bytes; we slice and decode the head.
            // The front-door rejection above bounds the worst-case
            // allocation to `maxStatBytes`.
            let allBytes = try await filesystem.readFileBytes(path)
            let head = allBytes.prefix(Self.maxReadBytes)
            return (text: String(decoding: head, as: UTF8.self), truncated: true)
        }
        return (text: try await filesystem.readFile(path), truncated: false)
    }

    /// Search the workspace by filename or content. Hard caps the result
    /// count via the underlying `AgentOSFilesystem` (50 results) plus
    /// snippet truncation (200 chars per match).
    func search(query: String, path: String?, nameOnly: Bool) async throws
        -> [(path: String, preview: String)] {
        guard isAvailable else { throw BridgeError.workspaceUnavailable }
        return try await filesystem.search(
            query: query, agentPath: path, nameOnly: nameOnly
        )
    }

    /// Get file metadata (size, mtime, perms). Useful for the agent to
    /// sanity-check what it's about to read or list. Does NOT follow
    /// symlinks (see `AgentOSFilesystem.fileInfo` for the symlink-deny
    /// rationale).
    func fileInfo(_ path: String) async throws -> LinuxFileInfo {
        guard isAvailable else { throw BridgeError.workspaceUnavailable }
        return try await filesystem.fileInfo(path)
    }

    /// Cheap existence probe used by the tool provider before issuing
    /// `readFile` so a missing file produces a clear "no such file"
    /// error instead of a low-level POSIX error message.
    func exists(_ path: String) async -> Bool {
        guard isAvailable else { return false }
        return await filesystem.exists(path)
    }
}
