import Foundation
import Combine

// MARK: - Branch Tracker

/// Central registry for the workspace branching system. Tracks which files
/// the agent has modified and maps original paths to branch copies.
///
/// The agent reads from user-mounted workspace folders at `/mnt/workspace/`.
/// When it writes, `LinuxBridge` intercepts the call and routes through this
/// tracker, which creates a copy under `/root/.branches/<sessionID>/` instead
/// of touching the original. The user reviews diffs and accepts or rejects
/// per-file — only accepted files are written back to the Mac folder.
///
/// This follows the same dual-interception pattern as shadow mode:
/// `LinuxBridge` checks `branchTracker` before every filesystem operation.
@MainActor
final class BranchTracker: ObservableObject {

    // MARK: - Published State

    /// The currently active branch session, or nil when no branching is in progress.
    @Published private(set) var activeSession: BranchSession?

    /// Files modified in the active session. Keyed by `originalPath` for O(1) lookup.
    @Published private(set) var branchedFiles: [String: BranchFile] = [:]

    /// Past sessions for history / review.
    @Published private(set) var sessions: [BranchSession] = []

    // MARK: - Dependencies

    private weak var bridge: LinuxBridge?
    private weak var folderManager: WorkspaceFolderManager?

    /// The workspace root prefix. All paths under this are subject to branching.
    static let workspacePrefix = "/mnt/workspace/"

    /// The branch storage root inside the VM.
    static let branchRoot = "/root/.branches/"

    init(bridge: LinuxBridge) {
        self.bridge = bridge
    }

    /// Inject the folder manager after init (when it's built after the tracker).
    func attach(folderManager: WorkspaceFolderManager) {
        self.folderManager = folderManager
    }

    // MARK: - Path Classification

    /// Returns true if the path falls under any mounted workspace folder.
    func isWorkspacePath(_ path: String) -> Bool {
        path.hasPrefix(Self.workspacePrefix)
    }

    /// Returns the branch copy path for a file, or nil if the file hasn't been branched.
    func branchPathFor(_ path: String) -> String? {
        branchedFiles[path]?.branchPath
    }

    /// Returns true if the file has been marked as deleted in the current branch.
    func isBranchDeleted(_ path: String) -> Bool {
        branchedFiles[path]?.operation == .deleted
    }

    // MARK: - Session Lifecycle

    /// Start a new branch session. Called automatically when the first workspace
    /// write occurs, or explicitly by the agent.
    @discardableResult
    func startSession(conversationID: UUID? = nil, description: String? = nil) -> BranchSession {
        if let existing = activeSession { return existing }
        let session = BranchSession(conversationID: conversationID, description: description)
        activeSession = session
        sessions.append(session)
        BiscuitsLog.vm.info("Branch session started: \(session.id)")
        return session
    }

    /// Ensure a session exists, creating one if needed.
    private func ensureSession(conversationID: UUID? = nil) -> BranchSession {
        if let existing = activeSession { return existing }
        return startSession(conversationID: conversationID)
    }

    // MARK: - Branch Operations (called by LinuxBridge)

    /// Create or update a branch copy for a write operation. Returns the branch
    /// path that `LinuxBridge` should write to instead of the original.
    func branchForWrite(_ originalPath: String, contentBefore: String?, conversationID: UUID? = nil) async -> String {
        let session = ensureSession(conversationID: conversationID)
        let branchPath = makeBranchPath(for: originalPath, sessionID: session.id)

        // Create the branch directory structure in the VM
        let branchDir = (branchPath as NSString).deletingLastPathComponent
        _ = try? await bridge?.exec("mkdir -p '\(branchDir)'", timeout: 5)

        let isNew = branchedFiles[originalPath] == nil
        let operation: BranchFile.Operation = isNew
            ? (contentBefore == nil ? .created : .modified)
            : branchedFiles[originalPath]!.operation

        // Register or update the branch file
        var file = BranchFile(
            sessionID: session.id,
            originalPath: originalPath,
            branchPath: branchPath,
            operation: operation,
            contentBefore: contentBefore
        )
        // Content-after will be set by the caller after the write completes
        if let existing = branchedFiles[originalPath] {
            file = BranchFile(
                sessionID: existing.sessionID,
                originalPath: existing.originalPath,
                branchPath: existing.branchPath,
                operation: existing.operation,
                contentBefore: existing.contentBefore
            )
        }
        branchedFiles[originalPath] = file

        BiscuitsLog.vm.info("Branch write: \(originalPath) → \(branchPath)")
        return branchPath
    }

    /// Record that a file should be deleted when the branch is merged.
    /// Does NOT delete the original — just records the intent.
    func branchForDelete(_ originalPath: String, contentBefore: String?, conversationID: UUID? = nil) {
        let session = ensureSession(conversationID: conversationID)
        let branchPath = makeBranchPath(for: originalPath, sessionID: session.id)

        let file = BranchFile(
            sessionID: session.id,
            originalPath: originalPath,
            branchPath: branchPath,
            operation: .deleted,
            contentBefore: contentBefore
        )
        branchedFiles[originalPath] = file
        BiscuitsLog.vm.info("Branch delete (recorded): \(originalPath)")
    }

    /// Update the content-after for a branch file. Called after a successful write.
    func updateContentAfter(_ originalPath: String, content: String) {
        guard var file = branchedFiles[originalPath] else { return }
        file.contentAfter = content
        branchedFiles[originalPath] = file
    }

    // MARK: - Accept / Reject

    /// Count of pending files in the active session.
    var pendingCount: Int {
        branchedFiles.values.filter { $0.status == .pending }.count
    }

    /// Accept a single file — write the branch content back to the user's Mac folder.
    func acceptFile(_ id: UUID) async throws {
        guard let (path, file) = branchedFiles.first(where: { $0.value.id == id }) else {
            throw BranchError.fileNotFound
        }
        guard file.status == .pending else { return }

        switch file.operation {
        case .created, .modified:
            // Read the branch copy from the VM
            guard let content = try? await bridge?.readFileRaw(file.branchPath) else {
                throw BranchError.readFailed(file.branchPath)
            }
            // Write back to the user's Mac folder via security-scoped bookmark
            try writeToHostFile(originalPath: file.originalPath, content: content)

        case .deleted:
            // Delete the original file on the Mac
            try deleteHostFile(originalPath: file.originalPath)

        case .moved:
            // Read from branch, write to new location, delete old
            if let content = try? await bridge?.readFileRaw(file.branchPath) {
                try writeToHostFile(originalPath: file.movedToPath ?? file.originalPath, content: content)
                if file.movedToPath != nil {
                    try? deleteHostFile(originalPath: file.originalPath)
                }
            }
        }

        // Update status
        var updated = file
        updated.status = .accepted
        branchedFiles[path] = updated

        // Clean up branch copy
        _ = try? await bridge?.exec("rm -f '\(file.branchPath)'", timeout: 5)

        BiscuitsLog.vm.info("Branch accepted: \(file.originalPath)")
    }

    /// Reject a single file — discard the branch copy, keep the original.
    func rejectFile(_ id: UUID) async {
        guard let (path, file) = branchedFiles.first(where: { $0.value.id == id }) else { return }
        guard file.status == .pending else { return }

        var updated = file
        updated.status = .rejected
        branchedFiles[path] = updated

        // Clean up branch copy
        _ = try? await bridge?.exec("rm -f '\(file.branchPath)'", timeout: 5)
        BiscuitsLog.vm.info("Branch rejected: \(file.originalPath)")
    }

    /// Accept all pending files.
    func acceptAll() async throws {
        let pending = branchedFiles.values.filter { $0.status == .pending }
        for file in pending {
            try await acceptFile(file.id)
        }
        finalizeSession(as: .merged)
    }

    /// Reject all pending files.
    func rejectAll() async {
        let pending = branchedFiles.values.filter { $0.status == .pending }
        for file in pending {
            await rejectFile(file.id)
        }
        finalizeSession(as: .discarded)
    }

    /// Discard the entire active session and clean up.
    func discardSession() async {
        guard let session = activeSession else { return }
        // Clean up the entire branch directory
        let branchDir = Self.branchRoot + session.id.uuidString
        _ = try? await bridge?.exec("rm -rf '\(branchDir)'", timeout: 10)
        finalizeSession(as: .discarded)
    }

    private func finalizeSession(as status: BranchSession.Status) {
        guard var session = activeSession else { return }
        session.status = status
        if let idx = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[idx] = session
        }
        activeSession = nil
        branchedFiles.removeAll()
        BiscuitsLog.vm.info("Branch session finalized: \(session.id) → \(status.rawValue)")
    }

    // MARK: - Path Helpers

    /// Build the branch copy path from an original workspace path.
    /// "/mnt/workspace/MyProject/src/main.swift" with session abc →
    /// "/root/.branches/abc/MyProject/src/main.swift"
    private func makeBranchPath(for originalPath: String, sessionID: UUID) -> String {
        let relative = String(originalPath.dropFirst(Self.workspacePrefix.count))
        return Self.branchRoot + sessionID.uuidString + "/" + relative
    }

    // MARK: - Host File Operations

    /// Write content back to the user's Mac folder by resolving the workspace
    /// folder bookmark and using FileManager on the host side.
    private func writeToHostFile(originalPath: String, content: String) throws {
        guard let hostURL = resolveHostURL(for: originalPath) else {
            throw BranchError.bookmarkResolutionFailed
        }
        let data = Data(content.utf8)
        // Ensure parent directory exists
        let parentDir = hostURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        try data.write(to: hostURL, options: .atomic)
    }

    /// Delete a file on the user's Mac folder.
    private func deleteHostFile(originalPath: String) throws {
        guard let hostURL = resolveHostURL(for: originalPath) else {
            throw BranchError.bookmarkResolutionFailed
        }
        guard FileManager.default.fileExists(atPath: hostURL.path) else { return }
        try FileManager.default.removeItem(at: hostURL)
    }

    /// Map a VM workspace path back to a host Mac URL by finding the
    /// corresponding workspace folder bookmark and resolving it.
    private func resolveHostURL(for vmPath: String) -> URL? {
        guard let fm = folderManager else { return nil }
        // vmPath: "/mnt/workspace/MyProject/src/main.swift"
        // We need to find which folder bookmark owns "MyProject"
        let relativeToWorkspace = String(vmPath.dropFirst(Self.workspacePrefix.count))
        // relativeToWorkspace: "MyProject/src/main.swift"

        for folder in fm.folders {
            let folderName = folder.displayName
            if relativeToWorkspace.hasPrefix(folderName + "/") || relativeToWorkspace == folderName {
                // Found the owning folder
                guard let hostRoot = fm.resolveBookmark(folder) else { continue }
                let relativeToFolder = String(relativeToWorkspace.dropFirst(folderName.count + 1))
                let hostURL = hostRoot.appendingPathComponent(relativeToFolder)
                return hostURL
            }
        }
        return nil
    }
}

// MARK: - Errors

enum BranchError: LocalizedError {
    case fileNotFound
    case readFailed(String)
    case bookmarkResolutionFailed
    case noActiveSession

    var errorDescription: String? {
        switch self {
        case .fileNotFound: return "Branch file not found"
        case .readFailed(let p): return "Failed to read branch file: \(p)"
        case .bookmarkResolutionFailed: return "Could not resolve workspace folder bookmark"
        case .noActiveSession: return "No active branch session"
        }
    }
}
