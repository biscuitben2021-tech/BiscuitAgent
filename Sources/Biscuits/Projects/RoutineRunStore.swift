// RoutineRunStore.swift — Task-history store. One file per RoutineRun under
//   <workspace>/.biscuits/projects/<projectID>/runs/<runID>.json
// Location: Sources/Biscuits/Projects/
//
// The run record IS the audit log entry. The chat conversation it produced
// lives in `ConversationStore` (keyed by `RoutineRun.conversationID`); this
// store owns the lifecycle metadata (status, timestamps, events).
//
// Threading: `@MainActor` ObservableObject. CRUD writes hop through to disk
// synchronously on this actor — same shape as ProjectStore/RoutineStore.

import Foundation
#if canImport(Darwin)
import Darwin
#endif

@MainActor
final class RoutineRunStore: ObservableObject {
    /// Every run across every project. The view layer filters by project /
    /// status / time range. Cap below keeps this in-memory list bounded so
    /// long-lived workspaces with thousands of runs don't blow up memory —
    /// older entries are still on disk and can be loaded explicitly.
    @Published private(set) var runs: [RoutineRun] = []

    /// In-memory cap for the active runs cache. The on-disk store keeps
    /// every run; the in-memory list keeps the most-recent N so the
    /// Tasks tab paints quickly.
    static let inMemoryCap = 500

    private let projectStore: ProjectStore
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private(set) var workspace: WorkspaceHandle?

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

    // MARK: - CRUD

    @discardableResult
    func enqueue(routineID: UUID, projectID: UUID, trigger: RunTrigger) -> RoutineRun? {
        guard workspace != nil else {
            BiscuitsLog.storage.error("RoutineRunStore.enqueue called before workspace bind")
            return nil
        }
        var run = RoutineRun(routineID: routineID, projectID: projectID, trigger: trigger)
        run.events.append(RoutineRunEvent(kind: .statusChange, message: "Queued (waiting)"))
        do {
            try persist(run)
            insertIntoMemory(run)
            return run
        } catch {
            BiscuitsLog.storage.error("RoutineRunStore.enqueue failed: \(error.localizedDescription)")
            return nil
        }
    }

    @discardableResult
    func update(_ run: RoutineRun) -> Bool {
        do {
            try persist(run)
            if let index = runs.firstIndex(where: { $0.id == run.id }) {
                runs[index] = run
            } else {
                insertIntoMemory(run)
            }
            return true
        } catch {
            BiscuitsLog.storage.error("RoutineRunStore.update failed: \(error.localizedDescription)")
            return false
        }
    }

    /// Convenience helper for status transitions. Appends a timeline event
    /// with the new status and persists. Sets `startedAt` / `completedAt`
    /// based on the transition direction.
    func transition(_ runID: UUID, to status: RoutineRunStatus, message: String? = nil) {
        guard var run = runs.first(where: { $0.id == runID }) ?? loadFromDisk(runID: runID) else { return }
        let oldStatus = run.status
        run.status = status
        let now = Date()
        if status == .running && run.startedAt == nil {
            run.startedAt = now
        }
        if status.isTerminal {
            run.completedAt = now
        }
        run.events.append(RoutineRunEvent(
            kind: .statusChange,
            message: message ?? "\(oldStatus.displayLabel) → \(status.displayLabel)"
        ))
        if status != .needsApproval {
            run.pendingApprovalSummary = nil
        }
        _ = update(run)
    }

    /// Append a free-form event to the run's timeline. Use this for tool
    /// calls, errors, info notes — anything that isn't a status change.
    func appendEvent(_ runID: UUID, kind: RoutineRunEvent.Kind, message: String) {
        guard var run = runs.first(where: { $0.id == runID }) ?? loadFromDisk(runID: runID) else { return }
        run.events.append(RoutineRunEvent(kind: kind, message: message))
        _ = update(run)
    }

    /// Mark a run as parked waiting for approval. Sets
    /// `pendingApprovalSummary` on the record so the UI can surface it
    /// without scanning events. The run's status is moved to
    /// `.needsApproval`.
    func markPendingApproval(_ runID: UUID, summary: String) {
        guard var run = runs.first(where: { $0.id == runID }) ?? loadFromDisk(runID: runID) else { return }
        run.status = .needsApproval
        run.pendingApprovalSummary = summary
        run.events.append(RoutineRunEvent(kind: .approvalRequested, message: summary))
        _ = update(run)
    }

    /// Clear the pending-approval marker after the user resolves the inbox
    /// entry. The runner calls this with `granted = true` when the user
    /// approved (the run will continue) or `false` when denied (the run
    /// will be marked `.cancelled`).
    func resolveApproval(_ runID: UUID, granted: Bool, summary: String) {
        guard var run = runs.first(where: { $0.id == runID }) ?? loadFromDisk(runID: runID) else { return }
        run.pendingApprovalSummary = nil
        run.events.append(RoutineRunEvent(
            kind: granted ? .approvalGranted : .approvalDenied,
            message: summary
        ))
        if !granted {
            run.status = .cancelled
            run.completedAt = Date()
        } else {
            run.status = .running
        }
        _ = update(run)
    }

    /// Drop every run whose `projectID` matches `projectID` from the
    /// in-memory store. On-disk run files live under the project's
    /// directory and are removed by `ProjectStore.delete` when it removes
    /// the project directory. Called from `ProjectsCoordinator.deleteProject`.
    ///
    /// BUG FIX (2026-05-19 audit, HIGH): without this, the "running tasks"
    /// sidebar would keep showing non-terminal runs for vanished projects,
    /// and `runs(in:)` queries would return entries the project deletion
    /// promised would be removed.
    func purge(projectID: UUID) {
        let dropped = runs.filter { $0.projectID == projectID }.count
        guard dropped > 0 else { return }
        runs.removeAll { $0.projectID == projectID }
        BiscuitsLog.storage.info(
            "RoutineRunStore.purge: dropped \(dropped, privacy: .public) run(s) for project \(projectID.uuidString, privacy: .public)"
        )
    }

    // MARK: - Queries

    /// All runs for one project, most-recent first.
    func runs(in projectID: UUID) -> [RoutineRun] {
        runs.filter { $0.projectID == projectID }
            .sorted { $0.createdAt > $1.createdAt }
    }

    /// All open (non-terminal) runs across every project. Drives the small
    /// "running tasks" indicator in the sidebar.
    var openRuns: [RoutineRun] {
        runs.filter { !$0.status.isTerminal }
            .sorted { $0.createdAt > $1.createdAt }
    }

    /// Open runs for one project. Used in project-scoped views.
    func openRuns(in projectID: UUID) -> [RoutineRun] {
        runs(in: projectID).filter { !$0.status.isTerminal }
    }

    func run(id: UUID) -> RoutineRun? {
        runs.first(where: { $0.id == id }) ?? loadFromDisk(runID: id)
    }

    // MARK: - Disk

    private func runsDirectory(for projectID: UUID) -> URL? {
        guard let workspace else { return nil }
        return projectStore.projectDirectory(for: projectID, in: workspace)
            .appendingPathComponent("runs", isDirectory: true)
    }

    private func runURL(_ run: RoutineRun) -> URL? {
        guard let dir = runsDirectory(for: run.projectID) else { return nil }
        return dir.appendingPathComponent("\(run.id.uuidString).json", isDirectory: false)
    }

    private func persist(_ run: RoutineRun) throws {
        guard let url = runURL(run) else { return }
        let dir = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let data = try encoder.encode(run)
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
            runs = []
            return
        }
        var collected: [RoutineRun] = []
        for projectDir in projectDirs {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: projectDir.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let runsDir = projectDir.appendingPathComponent("runs", isDirectory: true)
            guard fm.fileExists(atPath: runsDir.path) else { continue }
            guard let files = try? fm.contentsOfDirectory(at: runsDir,
                                                         includingPropertiesForKeys: nil,
                                                         options: [.skipsHiddenFiles]) else { continue }
            for file in files where file.pathExtension == "json" {
                // BUG FIX (2026-05-18 audit, MEDIUM-D): replace
                // `try?`-swallow with explicit do/catch. Mirrors the same
                // fix in ProjectStore / RoutineStore / RoutineScheduler.
                do {
                    let data = try Data(contentsOf: file)
                    let run = try decoder.decode(RoutineRun.self, from: data)
                    collected.append(run)
                } catch {
                    BiscuitsLog.storage.error(
                        "RoutineRunStore.loadFromDisk: failed to decode \(file.lastPathComponent, privacy: .public): \(String(describing: error), privacy: .public)"
                    )
                }
            }
        }
        // Apply the in-memory cap by keeping the most-recent runs.
        self.runs = collected
            .sorted { $0.createdAt > $1.createdAt }
            .prefix(Self.inMemoryCap)
            .map { $0 }
    }

    /// Used by `transition` / `update` when the in-memory list has evicted
    /// an older run — pulls it back from disk so we can mutate and re-save.
    private func loadFromDisk(runID: UUID) -> RoutineRun? {
        guard let workspace else { return nil }
        let projectsRoot = projectStore.rootDirectory(in: workspace)
        let fm = FileManager.default
        guard let projectDirs = try? fm.contentsOfDirectory(at: projectsRoot,
                                                            includingPropertiesForKeys: nil,
                                                            options: [.skipsHiddenFiles]) else {
            return nil
        }
        for projectDir in projectDirs {
            let candidate = projectDir.appendingPathComponent("runs", isDirectory: true)
                .appendingPathComponent("\(runID.uuidString).json", isDirectory: false)
            if fm.fileExists(atPath: candidate.path),
               let data = try? Data(contentsOf: candidate),
               let run = try? decoder.decode(RoutineRun.self, from: data) {
                return run
            }
        }
        return nil
    }

    /// Insert a run into the in-memory cache, maintaining the cap and the
    /// most-recent-first ordering.
    private func insertIntoMemory(_ run: RoutineRun) {
        runs.insert(run, at: 0)
        if runs.count > Self.inMemoryCap {
            runs.removeLast(runs.count - Self.inMemoryCap)
        }
    }
}
