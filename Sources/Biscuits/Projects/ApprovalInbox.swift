// ApprovalInbox.swift — In-memory + on-disk store of pending approval
// requests. Persists so a relaunch doesn't lose a parked scheduled run's
// approval prompt — that would silently strand the run forever.
// Location: Sources/Biscuits/Projects/
//
// Persistence:
//   <workspace>/.biscuits/projects/<projectID>/approvals/<requestID>.json
//
// One request per parked tool call. The runner constructs a request,
// `submit`s it, awaits a `RoutineApprovalDecision` from the user, and then
// `resolve`s the record (which removes it from disk and the published list).
//
// Threading: `@MainActor` ObservableObject. The runner suspends on a
// CheckedContinuation that is resumed from the main actor when the user
// taps Approve/Deny in the inbox view.

import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Decision

/// What the user picked when an approval request surfaces. The runner uses
/// this to decide whether to dispatch the gated tool, skip it, or cancel
/// the entire run.
enum RoutineApprovalDecision: Equatable {
    /// User clicked Approve. The runner dispatches the parked tool call.
    case approve
    /// User clicked Deny but kept the run alive. The runner skips the
    /// parked tool and continues — the LLM sees a "tool denied by user"
    /// result and decides what to do.
    case deny
    /// User clicked Cancel run. The runner stops the whole thing.
    case cancelRun
}

// MARK: - ApprovalInbox

@MainActor
final class ApprovalInbox: ObservableObject {
    /// All pending approvals across every project, oldest-first so the
    /// inbox UI shows a natural FIFO queue.
    @Published private(set) var pending: [ApprovalRequest] = []

    private let projectStore: ProjectStore
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private(set) var workspace: WorkspaceHandle?

    /// Resume continuations keyed by request ID. The runner registers a
    /// continuation when it submits a request; the user's tap on
    /// Approve/Deny resolves it. If the app is relaunched while a request
    /// is on disk, the runner has died — the request stays parked and the
    /// run is shown as "Needs approval" until the user resolves it from
    /// the inbox (which now just acts on persisted state, no continuation
    /// to resume).
    private var continuations: [UUID: CheckedContinuation<RoutineApprovalDecision, Never>] = [:]

    init(projectStore: ProjectStore) {
        self.projectStore = projectStore
        self.encoder = BiscuitsStorage.makeEncoder(prettyPrinted: true)
        self.decoder = BiscuitsStorage.makeDecoder()
    }

    func bind(to workspace: WorkspaceHandle) {
        if let existing = self.workspace, existing.rootURL == workspace.rootURL {
            return
        }
        self.workspace = workspace
        loadFromDisk()
    }

    // MARK: - Public API (runner side)

    /// Submit a new approval request and `await` the user's decision.
    /// The continuation lives on the inbox; calling `resolve` from the UI
    /// resumes it.
    ///
    /// If the workspace is unbound (shouldn't happen in production) we
    /// resume immediately with `.cancelRun` so the routine can fail safely
    /// rather than hang forever.
    func submit(_ request: ApprovalRequest) async -> RoutineApprovalDecision {
        guard workspace != nil else { return .cancelRun }
        // BUG FIX (bug-hunter): if a request with the same ID is submitted
        // twice (caller bug or replay-after-disk-load race), the previous
        // implementation overwrote `continuations[request.id]` and leaked
        // the original continuation — its caller would hang forever. We
        // now resume the prior continuation with `.cancelRun` so its
        // caller can fail cleanly, then register the new one. The disk
        // record is rewritten by `persist` (atomic overwrite) so the
        // on-disk state matches the new request payload.
        if let stale = continuations.removeValue(forKey: request.id) {
            BiscuitsLog.storage.warning(
                "ApprovalInbox.submit: duplicate request \(request.id.uuidString, privacy: .public) — resuming prior continuation with cancelRun"
            )
            stale.resume(returning: .cancelRun)
        }
        do {
            try persist(request)
        } catch {
            BiscuitsLog.storage.error("ApprovalInbox.submit failed to persist: \(error.localizedDescription)")
            // Still surface the request to the user — disk failure shouldn't
            // bypass user consent on a risky action.
        }
        // BUG FIX (bug-hunter): don't append a duplicate row to `pending`
        // when the same request id is submitted again. Replace in place
        // so the UI doesn't show two cards for the same approval.
        if let existingIndex = pending.firstIndex(where: { $0.id == request.id }) {
            pending[existingIndex] = request
        } else {
            pending.append(request)
        }
        return await withCheckedContinuation { (cont: CheckedContinuation<RoutineApprovalDecision, Never>) in
            continuations[request.id] = cont
        }
    }

    // MARK: - Public API (UI side)

    /// User picked a decision. Resumes the parked continuation if it's
    /// still alive (i.e. this app session created the request) and removes
    /// the persisted record either way.
    func resolve(requestID: UUID, decision: RoutineApprovalDecision) {
        guard let request = pending.first(where: { $0.id == requestID }) else { return }
        if let cont = continuations.removeValue(forKey: requestID) {
            cont.resume(returning: decision)
        }
        // Remove from in-memory list and disk regardless of whether a
        // continuation was alive — the user has resolved the request, so
        // the inbox row should disappear.
        pending.removeAll(where: { $0.id == requestID })
        if let url = approvalURL(request) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Pending approvals scoped to one project (drives the per-project
    /// approval pill in the project sidebar).
    func pending(in projectID: UUID) -> [ApprovalRequest] {
        pending.filter { $0.projectID == projectID }
    }

    /// Drop every pending approval whose `projectID` matches `projectID`
    /// from the in-memory list. The on-disk approval files live under the
    /// project's directory and are removed when `ProjectStore.delete`
    /// removes that directory. Called from `ProjectsCoordinator.deleteProject`
    /// so the inbox doesn't keep surfacing approvals for vanished projects.
    func purge(projectID: UUID) {
        let dropped = pending.filter { $0.projectID == projectID }.count
        guard dropped > 0 else { return }
        pending.removeAll { $0.projectID == projectID }
        BiscuitsLog.storage.info(
            "ApprovalInbox.purge: dropped \(dropped, privacy: .public) pending approval(s) for project \(projectID.uuidString, privacy: .public)"
        )
    }

    // MARK: - Disk

    private func approvalsDirectory(for projectID: UUID) -> URL? {
        guard let workspace else { return nil }
        return projectStore.projectDirectory(for: projectID, in: workspace)
            .appendingPathComponent("approvals", isDirectory: true)
    }

    private func approvalURL(_ request: ApprovalRequest) -> URL? {
        guard let dir = approvalsDirectory(for: request.projectID) else { return nil }
        return dir.appendingPathComponent("\(request.id.uuidString).json", isDirectory: false)
    }

    private func persist(_ request: ApprovalRequest) throws {
        guard let url = approvalURL(request) else { return }
        let dir = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let data = try encoder.encode(request)
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        try data.write(to: url, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func loadFromDisk() {
        guard let workspace else { return }
        let projectsRoot = projectStore.rootDirectory(in: workspace)
        let fm = FileManager.default
        guard let projectDirs = try? fm.contentsOfDirectory(at: projectsRoot,
                                                            includingPropertiesForKeys: [.isDirectoryKey],
                                                            options: [.skipsHiddenFiles]) else {
            pending = []
            return
        }
        var loaded: [ApprovalRequest] = []
        for projectDir in projectDirs {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: projectDir.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let approvalsDir = projectDir.appendingPathComponent("approvals", isDirectory: true)
            guard fm.fileExists(atPath: approvalsDir.path) else { continue }
            guard let files = try? fm.contentsOfDirectory(at: approvalsDir,
                                                         includingPropertiesForKeys: nil,
                                                         options: [.skipsHiddenFiles]) else { continue }
            for file in files where file.pathExtension == "json" {
                // BUG FIX (2026-05-18 audit, MEDIUM-D): explicit do/catch
                // rather than `try?`-swallow. Mirrors the same fix in
                // ProjectStore / RoutineStore / RoutineRunStore.
                do {
                    let data = try Data(contentsOf: file)
                    let request = try decoder.decode(ApprovalRequest.self, from: data)
                    loaded.append(request)
                } catch {
                    BiscuitsLog.storage.error(
                        "ApprovalInbox.loadFromDisk: failed to decode \(file.lastPathComponent, privacy: .public): \(String(describing: error), privacy: .public)"
                    )
                }
            }
        }
        // BUG FIX (2026-05-18 audit, MEDIUM-H): prune approvals whose
        // `projectID` no longer points at a live project. Without this,
        // an approval persisted by a now-deleted project lingers in the
        // inbox forever and shows up under "all approvals" with no
        // project association — confusing the user. Drop the file from
        // disk too so a future relaunch doesn't reload the orphan.
        let liveProjectIDs = Set(projectStore.projects.map(\.id))
        var pruned: [ApprovalRequest] = []
        for request in loaded {
            if liveProjectIDs.contains(request.projectID) {
                pruned.append(request)
            } else if let url = approvalURL(request) {
                BiscuitsLog.storage.notice(
                    "ApprovalInbox.loadFromDisk: pruning orphan approval \(request.id.uuidString, privacy: .public) (project \(request.projectID.uuidString, privacy: .public) no longer exists)"
                )
                try? FileManager.default.removeItem(at: url)
            }
        }
        // Persisted approvals carry no live continuation — they are stale
        // entries from a prior process. The user must explicitly resolve
        // them from the inbox; nothing will resume.
        self.pending = pruned.sorted { $0.createdAt < $1.createdAt }
    }
}

// MARK: - Risk classification

/// Pure helpers (no state) that map a tool call to a risk tier. The runner
/// calls this when deciding whether to file an approval request — the
/// PermissionMatrix has already said `.confirm`, but we want a richer
/// label to show the user what they're approving.
enum ApprovalRiskClassifier {
    /// Heuristic mapping from a tool name to a risk tier. Keep this aligned
    /// with `PermissionMatrix.defaultRules` — the strings here are the same
    /// glob suffixes the matrix uses.
    static func risk(for toolName: String) -> ApprovalRisk {
        let name = toolName.lowercased()
        if name.hasPrefix("credentials_") || name == "history_read" {
            return .credential
        }
        if name == "terminal_run" || name.hasPrefix("ssh_run") || name.hasPrefix("python_act") {
            return .terminal
        }
        if name.hasPrefix("email_send") || name.hasPrefix("email_reply")
            || name.hasSuffix("_send") || name == "place_order"
            || name == "physical_mail_send" || name == "appointment_book"
            || name == "restaurant_reserve" || name == "ide_git_push"
            || name == "ide_git_pr_create" || name.hasPrefix("network_send_") {
            return .externalSend
        }
        if name.hasSuffix("_write") || name.hasSuffix("_edit")
            || name.hasSuffix("_append") || name.hasSuffix("_delete")
            || name.hasSuffix("_move") || name == "files_mkdir"
            || name.hasPrefix("notes_") || name.hasPrefix("code_") {
            return .fileEdit
        }
        return .other
    }

    /// Human-readable preview of what the gated call is about to do. The
    /// inbox row uses this as the secondary label. Falls back to a generic
    /// "Run <tool>" when the arguments aren't useful.
    static func summarize(toolName: String, arguments: [String: ToolValue]) -> String {
        if let path = arguments["path"]?.stringValue, !path.isEmpty {
            return "\(toolName) — \(path)"
        }
        if let to = arguments["to"]?.stringValue, !to.isEmpty {
            return "\(toolName) → \(to)"
        }
        if let cmd = arguments["command"]?.stringValue, !cmd.isEmpty {
            return "\(toolName): \(cmd.prefix(80))"
        }
        if let recipient = arguments["recipient"]?.stringValue ?? arguments["address"]?.stringValue {
            return "\(toolName) → \(recipient)"
        }
        return "Run \(toolName)"
    }
}
