// ProjectsCoordinator.swift — Single hand-off point that owns the Projects
// feature's stores + runner + scheduler so AppCoordinator only has to thread
// one reference into views.
// Location: Sources/Biscuits/Projects/

import Foundation
import Combine

@MainActor
final class ProjectsCoordinator: ObservableObject {
    let projectStore: ProjectStore
    let routineStore: RoutineStore
    let runStore: RoutineRunStore
    let scheduler: RoutineScheduler
    let approvalInbox: ApprovalInbox
    let brainStore: ProjectBrainStore
    let runner: RoutineRunner

    /// Bound to whatever workspace AppCoordinator is using. Re-bound when
    /// the user adopts a different workspace.
    private(set) var workspace: WorkspaceHandle?

    init(
        assistantService: AssistantService,
        toolRouter: AssistantToolRouter,
        costGovernor: CostGovernor? = nil,
        conversationStore: ConversationStore = .shared
    ) {
        let projectStore = ProjectStore()
        let routineStore = RoutineStore(projectStore: projectStore)
        let runStore = RoutineRunStore(projectStore: projectStore)
        let scheduler = RoutineScheduler(
            projectStore: projectStore,
            routineStore: routineStore
        )
        let inbox = ApprovalInbox(projectStore: projectStore)
        let brain = ProjectBrainStore(projectStore: projectStore)

        self.projectStore = projectStore
        self.routineStore = routineStore
        self.runStore = runStore
        self.scheduler = scheduler
        self.approvalInbox = inbox
        self.brainStore = brain

        assistantService.projectContextProvider = { [weak brain] projectID in
            brain?.projectContextPromptBlock(for: projectID)
        }
        assistantService.projectHandoffActivityRecorder = { [weak brain] projectID, call, result in
            Self.recordHandoffActivity(
                brainStore: brain,
                projectID: projectID,
                call: call,
                result: result
            )
        }
        toolRouter.register(ProjectHandoffTool(
            brainStore: brain,
            currentProjectID: { [weak toolRouter] in toolRouter?.currentTurnProjectID }
        ))

        let runner = RoutineRunner(
            projectStore: projectStore,
            routineStore: routineStore,
            runStore: runStore,
            scheduler: scheduler,
            approvalInbox: inbox,
            brainStore: brain,
            assistantService: assistantService,
            toolRouter: toolRouter,
            costGovernor: costGovernor,
            conversationStore: conversationStore,
            workspace: { [weak projectStore] in projectStore?.workspace }
        )
        self.runner = runner

        // Wire the scheduler → runner edge. The scheduler tick fires the
        // closure on the main actor; the runner picks up the job.
        scheduler.onFire = { [weak runner] schedule in
            runner?.runFromSchedule(schedule)
        }
    }

    /// Bind the entire feature subtree to a workspace. Idempotent on the
    /// same handle. Called from `AppCoordinator.adoptWorkspace`. Seeds
    /// project context files for every project that doesn't yet have one so
    /// the context editors are never staring at missing files.
    func bind(to workspace: WorkspaceHandle) {
        self.workspace = workspace
        projectStore.bind(to: workspace)
        routineStore.bind(to: workspace)
        runStore.bind(to: workspace)
        scheduler.bind(to: workspace)
        approvalInbox.bind(to: workspace)
        brainStore.bind(to: workspace)

        // Seed project context docs for every project (no-op if files already exist).
        // Runs after `projectStore.bind` so the default project from a fresh
        // workspace also gets starter context on first launch.
        for project in projectStore.projects {
            brainStore.seedProjectDocsIfMissing(for: project.id)
        }
    }

    /// Helper used by `ProjectsHubView` and `ProjectEditorSheet` so a brand
    /// new project gets starter context docs without the caller having to
    /// know about the project context store. Routes through the same seed path the
    /// initial `bind` uses.
    func seedBrain(for projectID: UUID) {
        brainStore.seedProjectDocsIfMissing(for: projectID)
    }

    /// Build the user-facing preview for a project delete confirmation. Counts
    /// use the larger of in-memory state and on-disk JSON files so the alert
    /// reflects everything `ProjectStore.delete` is about to remove, including
    /// old run history that may have fallen outside `RoutineRunStore`'s
    /// in-memory cap.
    func deletePreview(for projectID: UUID) -> ProjectDeletePreview? {
        guard projectStore.projects.contains(where: { $0.id == projectID }) else {
            return nil
        }

        return ProjectDeletePreview(
            scheduleCount: max(
                scheduler.schedules(in: projectID).count,
                persistedJSONCount(projectID: projectID, subdirectory: "schedules")
            ),
            routineCount: max(
                routineStore.routines(in: projectID).count,
                persistedJSONCount(projectID: projectID, subdirectory: "routines")
            ),
            pendingApprovalCount: max(
                approvalInbox.pending(in: projectID).count,
                persistedJSONCount(projectID: projectID, subdirectory: "approvals")
            ),
            runCount: max(
                runStore.runs(in: projectID).count,
                persistedJSONCount(projectID: projectID, subdirectory: "runs")
            ),
            contextFiles: contextFilesMarkedForDeletion(projectID: projectID)
        )
    }

    /// Single atomic delete entry point that purges every store's
    /// in-memory state for `projectID` BEFORE calling `ProjectStore.delete`
    /// (which removes the on-disk project directory and its subtrees:
    /// `schedules/`, `routines/`, `runs/`, `approvals/`, and BISCUITS.md).
    ///
    /// BUG FIX (2026-05-19 audit, HIGH): `ProjectStore.delete` previously
    /// only cleaned its own slice of state. Schedules, routines, runs, and
    /// approvals survived in memory and `RoutineScheduler.tick()` kept
    /// firing schedules whose `projectID` pointed at a vanished project,
    /// triggering autonomous routine runs under no live project.
    ///
    /// Returns `true` iff `projectStore.delete` succeeded. When `false`
    /// (the project didn't exist, was the seeded Default, or removal
    /// failed), the in-memory caches are NOT purged so existing UI
    /// listings stay consistent.
    ///
    /// BUG FIX (2026-05-23 audit, HIGH): the prior implementation purged
    /// scheduler/routine/run/approval/brain caches BEFORE asking
    /// `ProjectStore.delete` whether the delete was even permitted. The
    /// store refuses to delete the seeded Default project (and the on-disk
    /// directory of a non-existent ID) and returns `false`, but by that
    /// point every dependent in-memory store had already dropped its state
    /// for the project — orphaning all of Default's routines/schedules
    /// from the UI while the project record itself stayed alive on disk.
    /// The UI disables the Delete button for Default, so this was latent
    /// rather than live-exploited, but any future caller (a slash command,
    /// a daemon-mode RPC, a routine-authored tool) reaching this entry
    /// point would have hit the bug. Pre-check eligibility first so the
    /// purges fire only when the delete is going through.
    @discardableResult
    func deleteProject(id: UUID) -> Bool {
        guard let project = projectStore.projects.first(where: { $0.id == id }),
              !project.isDefaultProject else {
            return false
        }
        // Order matters: purge schedules first so the 30 s scheduler tick
        // cannot pick one up between the routine purge and the project
        // removal. The runner itself is not purged — any in-flight run
        // already has a routine snapshot and will complete or fail under
        // the run store's normal lifecycle.
        scheduler.purge(projectID: id)
        routineStore.purge(projectID: id)
        runStore.purge(projectID: id)
        approvalInbox.purge(projectID: id)
        brainStore.purge(projectID: id)
        return projectStore.delete(id: id)
    }

    private func persistedJSONCount(projectID: UUID, subdirectory: String) -> Int {
        guard let workspace else { return 0 }
        let dir = projectStore.projectDirectory(for: projectID, in: workspace)
            .appendingPathComponent(subdirectory, isDirectory: true)
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        return urls.filter { $0.pathExtension == "json" }.count
    }

    private func contextFilesMarkedForDeletion(projectID: UUID) -> [ProjectDeletePreviewFile] {
        let candidates: [(String, URL?)] = [
            ("BISCUITS.md", brainStore.brainURL(for: projectID)),
            ("biscuit.md", brainStore.brainMirrorURL(for: projectID)),
            ("handoff.md", brainStore.handoffURL(for: projectID))
        ]
        let fm = FileManager.default
        var seenPaths = Set<String>()
        return candidates.compactMap { displayName, url in
            guard let url, fm.fileExists(atPath: url.path), seenPaths.insert(url.path).inserted else {
                return nil
            }
            let attributes = try? fm.attributesOfItem(atPath: url.path)
            let size = (attributes?[.size] as? NSNumber)?.int64Value
            return ProjectDeletePreviewFile(displayName: displayName, path: url.path, sizeBytes: size)
        }
    }

    private static func recordHandoffActivity(brainStore: ProjectBrainStore?,
                                              projectID: UUID,
                                              call: ToolCall,
                                              result: ToolResultPayload) {
        guard call.name != "handoff_append" else { return }
        let toolLabel = AssistantToolRouter.isCredentialsGatedTool(call.name)
            ? "credentials-gated tool"
            : call.name
        let outcome: String
        if result.isError {
            outcome = "failed"
        } else if result.cached {
            outcome = "served from cache"
        } else if result.content.hasPrefix("[DRAFTED") {
            outcome = "drafted for approval"
        } else {
            outcome = "completed"
        }
        do {
            try brainStore?.appendHandoff(
                section: "Session log",
                entry: "`\(toolLabel)` \(outcome).",
                for: projectID
            )
        } catch {
            BiscuitsLog.storage.warning("Failed to auto-record project handoff activity for \(projectID.uuidString, privacy: .public): \(error.localizedDescription)")
        }
    }
}

struct ProjectDeletePreview: Equatable {
    let scheduleCount: Int
    let routineCount: Int
    let pendingApprovalCount: Int
    let runCount: Int
    let contextFiles: [ProjectDeletePreviewFile]

    var isEmpty: Bool {
        scheduleCount == 0
            && routineCount == 0
            && pendingApprovalCount == 0
            && runCount == 0
            && contextFiles.isEmpty
    }
}

struct ProjectDeletePreviewFile: Identifiable, Equatable {
    let displayName: String
    let path: String
    let sizeBytes: Int64?

    var id: String { path }
}
