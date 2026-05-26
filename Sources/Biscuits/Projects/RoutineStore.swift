// RoutineStore.swift — Per-project CRUD store for `Routine` records.
// Location: Sources/Biscuits/Projects/
//
// One file per routine under
//   <workspace>/.biscuits/projects/<projectID>/routines/<routineID>.json
//
// Threading: `@MainActor` ObservableObject. Disk reads/writes are synchronous
// on this actor — routine bodies are short prompt strings, not transcripts,
// so there's no measurable latency.

import Foundation
#if canImport(Darwin)
import Darwin
#endif

@MainActor
final class RoutineStore: ObservableObject {
    /// Every routine the user has ever saved across all projects, ordered
    /// by `createdAt` ascending. Filtered per-project at the view layer to
    /// keep the publish surface small (one update per CRUD vs. per-project
    /// Combine subjects).
    @Published private(set) var routines: [Routine] = []

    private let projectStore: ProjectStore
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private(set) var workspace: WorkspaceHandle?

    init(projectStore: ProjectStore) {
        self.projectStore = projectStore
        self.encoder = BiscuitsStorage.makeEncoder(prettyPrinted: true)
        self.decoder = BiscuitsStorage.makeDecoder()
    }

    /// Wire to a workspace. Called by `AppCoordinator` after the workspace
    /// is adopted and `ProjectStore.bind` has run, so projects exist on
    /// disk before we walk their `routines/` subfolders.
    func bind(to workspace: WorkspaceHandle) {
        if let existing = self.workspace, existing.rootURL == workspace.rootURL {
            return
        }
        self.workspace = workspace
        loadFromDisk()
    }

    // MARK: - CRUD

    @discardableResult
    func create(
        projectID: UUID,
        title: String,
        prompt: String,
        routineDescription: String = "",
        workflowSteps: [RoutineWorkflowStep]? = nil,
        workflowCostTrigger: RoutineCostTrigger? = nil
    ) -> Routine? {
        guard workspace != nil else {
            BiscuitsLog.storage.error("RoutineStore.create called before workspace bind")
            return nil
        }
        let steps = workflowSteps ?? RoutineWorkflowPlanner.makeSteps(
            title: title,
            description: routineDescription,
            instructions: prompt
        )
        let routine = Routine(
            projectID: projectID,
            title: title,
            routineDescription: routineDescription,
            prompt: prompt,
            workflowSteps: steps,
            workflowCostTrigger: workflowCostTrigger
        )
        do {
            try persist(routine)
            routines.append(routine)
            BiscuitsLog.storage.info("RoutineStore: created '\(routine.title, privacy: .public)' in project \(projectID.uuidString, privacy: .public)")
            return routine
        } catch {
            BiscuitsLog.storage.error("RoutineStore.create failed: \(error.localizedDescription)")
            return nil
        }
    }

    @discardableResult
    func update(_ routine: Routine) -> Bool {
        guard let index = routines.firstIndex(where: { $0.id == routine.id }) else { return false }
        var updated = routine
        updated.updatedAt = Date()
        do {
            try persist(updated)
            routines[index] = updated
            return true
        } catch {
            BiscuitsLog.storage.error("RoutineStore.update failed: \(error.localizedDescription)")
            return false
        }
    }

    /// Update lightweight cached fields on a routine after a run finishes.
    /// Cheaper than `update(_:)` because it skips the bumped `updatedAt`
    /// — schedule fires don't count as user edits, so the routine's own
    /// modification timestamp shouldn't change every minute.
    func updateLastRun(routineID: UUID, at runAt: Date, status: RoutineRunStatus) {
        guard let index = routines.firstIndex(where: { $0.id == routineID }) else { return }
        var routine = routines[index]
        routine.lastRunAt = runAt
        routine.lastRunStatus = status
        if status == .completed {
            routine.completedRunCount += 1
            if routine.completedRunCount >= 3, routine.learnedWorkflowAt == nil {
                routine.learnedWorkflowAt = runAt
            }
        }
        do {
            try persist(routine)
            routines[index] = routine
        } catch {
            BiscuitsLog.storage.error("RoutineStore.updateLastRun failed: \(error.localizedDescription)")
        }
    }

    @discardableResult
    func delete(id: UUID) -> Bool {
        guard let routine = routines.first(where: { $0.id == id }) else { return false }
        guard let url = routineURL(routine) else { return false }
        do {
            try? FileManager.default.removeItem(at: url)
            routines.removeAll(where: { $0.id == id })
            return true
        }
    }

    /// Drop every routine whose `projectID` matches `projectID` from the
    /// in-memory store. On-disk routine files live under the project's
    /// directory and are removed by `ProjectStore.delete` when it removes
    /// the project directory. Called from `ProjectsCoordinator.deleteProject`.
    ///
    /// BUG FIX (2026-05-19 audit, HIGH): without this, the UI's "All
    /// routines" view and any `routines(in:)` lookup would keep surfacing
    /// routines for a project that no longer exists.
    func purge(projectID: UUID) {
        let dropped = routines.filter { $0.projectID == projectID }.count
        guard dropped > 0 else { return }
        routines.removeAll { $0.projectID == projectID }
        BiscuitsLog.storage.info(
            "RoutineStore.purge: dropped \(dropped, privacy: .public) routine(s) for project \(projectID.uuidString, privacy: .public)"
        )
    }

    // MARK: - Queries

    /// All routines for one project, ordered most-recent-first by
    /// `updatedAt`.
    func routines(in projectID: UUID) -> [Routine] {
        routines
            .filter { $0.projectID == projectID }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    func routine(id: UUID) -> Routine? {
        routines.first(where: { $0.id == id })
    }

    // MARK: - Disk

    /// `<workspace>/.biscuits/projects/<projectID>/routines/`
    private func routinesDirectory(for projectID: UUID) -> URL? {
        guard let workspace else { return nil }
        return projectStore.projectDirectory(for: projectID, in: workspace)
            .appendingPathComponent("routines", isDirectory: true)
    }

    private func routineURL(_ routine: Routine) -> URL? {
        guard let dir = routinesDirectory(for: routine.projectID) else { return nil }
        return dir.appendingPathComponent("\(routine.id.uuidString).json", isDirectory: false)
    }

    private func persist(_ routine: Routine) throws {
        guard let url = routineURL(routine) else { return }
        let dir = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let data = try encoder.encode(routine)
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
            routines = []
            return
        }
        var collected: [Routine] = []
        for projectDir in projectDirs {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: projectDir.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let routinesDir = projectDir.appendingPathComponent("routines", isDirectory: true)
            guard fm.fileExists(atPath: routinesDir.path) else { continue }
            guard let files = try? fm.contentsOfDirectory(at: routinesDir,
                                                         includingPropertiesForKeys: nil,
                                                         options: [.skipsHiddenFiles]) else { continue }
            for file in files where file.pathExtension == "json" {
                // BUG FIX (2026-05-18 audit, MEDIUM-D): replace
                // `try?`-swallow with explicit do/catch so a corrupt
                // routine file surfaces its decode error in the log
                // rather than disappearing silently. Same pattern as
                // RoutineScheduler.loadFromDisk and ProjectStore.
                do {
                    let data = try Data(contentsOf: file)
                    let routine = try decoder.decode(Routine.self, from: data)
                    collected.append(routine)
                } catch {
                    BiscuitsLog.storage.error(
                        "RoutineStore.loadFromDisk: failed to decode \(file.lastPathComponent, privacy: .public): \(String(describing: error), privacy: .public)"
                    )
                }
            }
        }
        self.routines = collected.sorted { $0.createdAt < $1.createdAt }
    }
}
