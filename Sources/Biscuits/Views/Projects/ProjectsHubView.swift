// ProjectsHubView.swift — Top-level router for the Projects surface.
// Decides between:
//   - ProjectsLandingView (a Claude-style grid of project cards), when the
//     user hasn't drilled into a specific project yet, OR
//   - ProjectDetailView (a Claude-style per-project page with chat input
//     + right sidebar of Brain / Instructions / Routines / Schedule / Tasks /
//     Audit / Approvals / Files), when a project is selected.
//
// Pre-2026-05 this view held the project switcher dropdown + the six tabs
// (Routines / Schedule / Tasks / Audit / Approvals / Brain). That layout was
// replaced because the user wanted a Claude-style two-page flow rather than
// a single page with a tab bar at the top. The old tabs now live as
// collapsible cards inside the per-project right sidebar; selecting a card
// expands the corresponding pane into the main content area.
//
// Location: Sources/Biscuits/Views/Projects/

import SwiftUI

struct ProjectsHubView: View {
    @ObservedObject var coordinator: ProjectsCoordinator
    @ObservedObject var projectStore: ProjectStore
    @ObservedObject var runStore: RoutineRunStore
    @ObservedObject var routineStore: RoutineStore
    @ObservedObject var scheduler: RoutineScheduler
    @ObservedObject var inbox: ApprovalInbox
    @ObservedObject var runner: RoutineRunner
    @ObservedObject var brainStore: ProjectBrainStore
    @ObservedObject var chatVM: ChatViewModel

    /// Caller-supplied initial tab. When set, the hub opens directly into
    /// the active project's detail view with the matching sidebar section
    /// expanded. Preserved so existing sidebar wiring (Routines / Schedules
    /// buttons in `SidebarView`) keeps working.
    var initialTab: ProjectsHubTab? = nil

    /// Caller-supplied callback fired when the user wants to leave the
    /// Projects surface entirely (e.g. they opened a chat). Passed by
    /// `ContentView` so it can dismiss the fullscreen overlay.
    var onDismiss: () -> Void = {}

    /// Caller-supplied callback fired when the user wants to focus a
    /// specific conversation in the chat surface (after picking it from
    /// the project's recents list). The parent dismisses the overlay and
    /// calls into ChatViewModel.selectConversation.
    var onOpenConversation: (Conversation) -> Void = { _ in }

    /// Internal navigation state.
    /// `nil` => Projects landing grid is showing.
    /// non-nil => the matching project's detail page is showing.
    @State private var selectedProjectID: UUID? = nil
    /// Section the detail view should land on. Cleared when the user
    /// navigates back to the landing grid.
    @State private var activeDetailSection: ProjectDetailSection? = nil
    /// Persisted composer text per session — survives a section swap.
    @State private var composerText: String = ""
    /// Suppresses the next `onChange(of: selectedProjectID)` wipe of the
    /// composer / active section. Set when `applyInitialTabIfAny()` jumps
    /// us into a project + section in the same dispatch — otherwise the
    /// onChange handler clears `activeDetailSection` right after we set it,
    /// and the user lands on the chat surface instead of the section they
    /// asked for from the sidebar.
    @State private var suppressNextProjectChangeReset: Bool = false

    // Sheets.
    @State private var projectEditor: ProjectEditorRequest?
    @State private var routineEditor: RoutineEditorRequest?
    @State private var schedulePicker: SchedulePickerRequest?
    @State private var scheduleEditor: ScheduleEditorRequest?

    /// Confirm-delete state for the detail page menu.
    @State private var pendingDeleteProjectID: UUID? = nil

    var body: some View {
        // Branches are factored into helper @ViewBuilders so the SwiftUI
        // type-checker resolves each surface in isolation. Inlining both
        // ProjectDetailView and ProjectsLandingView together pushes this
        // expression past the type-checker's "unable to type-check in
        // reasonable time" ceiling on cold builds.
        Group {
            if let projectID = selectedProjectID,
               let project = projectStore.projects.first(where: { $0.id == projectID }) {
                detailBody(for: project)
            } else {
                landingBody
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AnthropicTheme.paper.ignoresSafeArea())
        .onAppear { applyInitialTabIfAny() }
        .onChange(of: initialTab) { _ in applyInitialTabIfAny() }
        // BUG FIX: clear the composer + active section when the user
        // switches between projects. `composerText` and `activeDetailSection`
        // are owned at the hub level so the values survive a section swap
        // INSIDE one project, but they should NOT bleed across project
        // boundaries — typing "draft a follow-up" in Project A and then
        // back-navigating to Project B should not pre-fill B's composer
        // with A's draft.
        .onChange(of: selectedProjectID) { _ in
            if suppressNextProjectChangeReset {
                suppressNextProjectChangeReset = false
                return
            }
            composerText = ""
            activeDetailSection = nil
        }
        .sheet(item: $projectEditor) { req in
            ProjectEditorSheet(
                request: req,
                projectStore: projectStore,
                onClose: { projectEditor = nil },
                onProjectCreated: { projectID in
                    coordinator.seedBrain(for: projectID)
                    // Auto-drill into the freshly-created project so the
                    // user lands on the detail page they just configured.
                    selectedProjectID = projectID
                }
            )
            .frame(minWidth: 480, minHeight: 360)
        }
        .sheet(item: $routineEditor) { req in
            RoutineEditorSheet(
                request: req,
                routineStore: routineStore,
                runStore: runStore,
                scheduler: scheduler,
                onClose: { routineEditor = nil }
            )
            .frame(minWidth: 720, minHeight: 760)
        }
        .sheet(item: $schedulePicker) { req in
            SchedulePickerSheet(
                request: req,
                scheduler: scheduler,
                onClose: { schedulePicker = nil }
            )
            .frame(minWidth: 460, minHeight: 360)
        }
        .sheet(item: $scheduleEditor) { req in
            ScheduleEditorSheet(
                request: req,
                routineStore: routineStore,
                scheduler: scheduler,
                onClose: { scheduleEditor = nil }
            )
            .frame(minWidth: 620, minHeight: 620)
        }
        .alert(
            "Delete project?",
            isPresented: Binding(
                get: { pendingDeleteProjectID != nil },
                set: { if !$0 { pendingDeleteProjectID = nil } }
            ),
            presenting: pendingDeleteProjectID
        ) { projectID in
            Button("Delete Project", role: .destructive) {
                // BUG FIX: clear the projectID on every conversation that
                // pointed at this project BEFORE removing the project so
                // the alert's promise ("only their project association is
                // cleared") is actually honored. Without this the chats
                // keep a dangling projectID that no project owns — they'd
                // still surface in the global "All chats" list, but
                // tapping any project filter would hide them silently.
                let orphanedChats = chatVM.conversations.filter { $0.projectID == projectID }
                for conv in orphanedChats {
                    chatVM.assignToProject(conv, projectID: nil)
                }
                // BUG FIX (2026-05-19 audit, HIGH): route through the
                // coordinator's deleteProject so RoutineScheduler /
                // RoutineStore / RoutineRunStore / ApprovalInbox /
                // ProjectBrainStore all drop their in-memory state for
                // this project before the project directory is removed.
                // The prior direct projectStore.delete left the scheduler
                // ticking through phantom schedules and the inbox showing
                // approvals for a vanished project, contradicting the alert
                // message above ("its routines, schedules, runs, … will be
                // removed").
                _ = coordinator.deleteProject(id: projectID)
                selectedProjectID = nil
                activeDetailSection = nil
                pendingDeleteProjectID = nil
            }
            Button("Cancel", role: .cancel) {
                pendingDeleteProjectID = nil
            }
        } message: { projectID in
            Text(deleteProjectAlertMessage(for: projectID))
        }
    }

    // MARK: - Body branches

    @ViewBuilder
    private func detailBody(for project: Project) -> some View {
        ProjectDetailView(
            project: project,
            coordinator: coordinator,
            projectStore: projectStore,
            routineStore: routineStore,
            runStore: runStore,
            scheduler: scheduler,
            inbox: inbox,
            brainStore: brainStore,
            runner: runner,
            chatVM: chatVM,
            onBack: {
                selectedProjectID = nil
                activeDetailSection = nil
            },
            onOpenConversation: { conv in
                onOpenConversation(conv)
            },
            onStartNewChatInProject: {
                chatVM.newConversation(in: project.id)
                onDismiss()
            },
            onLeaveProjectsOverlay: {
                // Composer-driven send: ProjectDetailView already created
                // the conversation and queued the input — the hub just
                // dismisses so the chat surface comes forward.
                onDismiss()
            },
            onEditProject: {
                projectEditor = .edit(project)
            },
            onDeleteProject: {
                pendingDeleteProjectID = project.id
            },
            onCreateRoutine: {
                routineEditor = .create(projectID: project.id)
            },
            onEditRoutine: { routine in
                routineEditor = .edit(routine)
            },
            onScheduleRoutine: { routine in
                schedulePicker = .create(routine: routine)
            },
            onCreateSchedule: {
                scheduleEditor = .create(projectID: project.id)
            },
            onEditSchedule: { schedule, routine in
                scheduleEditor = .edit(schedule: schedule, routine: routine, projectID: project.id)
            },
            activeSection: $activeDetailSection,
            composerText: $composerText
        )
    }

    @ViewBuilder
    private var landingBody: some View {
        ProjectsLandingView(
            coordinator: coordinator,
            projectStore: projectStore,
            runStore: runStore,
            inbox: inbox,
            onSelectProject: { project in
                projectStore.selectProject(id: project.id)
                selectedProjectID = project.id
            },
            onCreateProject: {
                projectEditor = .create
            }
        )
    }

    private func deleteProjectAlertMessage(for projectID: UUID) -> String {
        let name = projectStore.projects.first(where: { $0.id == projectID })?.name ?? "this project"
        let linkedChatCount = chatVM.conversations.filter { $0.projectID == projectID }.count
        let previewLine: String
        if let preview = coordinator.deletePreview(for: projectID), !preview.isEmpty {
            previewLine = "This will remove: \(deletePreviewItems(preview).joined(separator: ", "))."
        } else {
            previewLine = "This project has no routines, schedules, pending approvals, runs, or project context files attached right now."
        }
        let chatLine: String
        if linkedChatCount > 0 {
            chatLine = "It will also clear this project from \(countPhrase(linkedChatCount, singular: "chat")); those chats stay in the workspace."
        } else {
            chatLine = "Chats stay in the workspace; only their project association is cleared."
        }

        return """
        Delete '\(name)'?

        \(previewLine)

        The project folder and all other workspace files stay untouched. \(chatLine)
        """
    }

    private func deletePreviewItems(_ preview: ProjectDeletePreview) -> [String] {
        var items: [String] = []
        appendCount(preview.scheduleCount, singular: "schedule", to: &items)
        appendCount(preview.routineCount, singular: "routine", to: &items)
        appendCount(preview.pendingApprovalCount, singular: "pending approval", to: &items)
        appendCount(preview.runCount, singular: "run", to: &items)
        items.append(contentsOf: preview.contextFiles.map { file in
            if let sizeBytes = file.sizeBytes {
                return "\(file.displayName) (\(formatByteCount(sizeBytes)))"
            }
            return file.displayName
        })
        return items
    }

    private func appendCount(_ count: Int, singular: String, plural: String? = nil, to items: inout [String]) {
        guard count > 0 else { return }
        items.append(countPhrase(count, singular: singular, plural: plural))
    }

    private func countPhrase(_ count: Int, singular: String, plural: String? = nil) -> String {
        let label = count == 1 ? singular : (plural ?? singular + "s")
        return "\(count) \(label)"
    }

    private func formatByteCount(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// Map the legacy `ProjectsHubTab` enum to the new
    /// `ProjectDetailSection` so sidebar buttons (Routines, Schedules) still
    /// jump straight to the right pane. When no tab is provided we stay on
    /// the landing grid so the user always knows where they are.
    ///
    /// Routines / Schedules opened from the global sidebar always land on the
    /// Default project (workspace-wide "normal chat" scope). Per-project
    /// routines/schedules are reachable from inside a specific project's
    /// sidebar cards. This matches the mental model: the main chat shares
    /// memories and owns global automations; projects have scoped memories
    /// and scoped automations.
    private func applyInitialTabIfAny() {
        guard let tab = initialTab else { return }
        let resolvedProject: Project?
        switch tab {
        case .routines, .schedules:
            resolvedProject = defaultProject()
                ?? projectStore.currentProject
                ?? projectStore.projects.first
        default:
            resolvedProject =
                (selectedProjectID.flatMap { id in projectStore.projects.first(where: { $0.id == id }) })
                ?? projectStore.currentProject
                ?? projectStore.projects.first
        }
        guard let project = resolvedProject else { return }
        // Set the section FIRST and arm the suppress flag so the
        // subsequent `selectedProjectID` write doesn't wipe it.
        activeDetailSection = tab.asDetailSection
        if selectedProjectID != project.id {
            suppressNextProjectChangeReset = true
            selectedProjectID = project.id
        }
    }

    /// Look up the seeded "Default" project by its well-known UUID. Returns
    /// nil only if a workspace migration has somehow removed it; callers
    /// fall through to the next-best project in that case.
    private func defaultProject() -> Project? {
        let defaultID = Project.makeDefault().id
        return projectStore.projects.first(where: { $0.id == defaultID })
    }
}

// MARK: - Tab enum (kept for compatibility with sidebar wiring)

enum ProjectsHubTab: String, CaseIterable, Identifiable {
    case routines, schedules, tasks, audit, approvals, brain, handoff

    var id: String { rawValue }

    var label: String {
        switch self {
        case .routines: return "Workflows"
        case .schedules: return "Schedule"
        case .tasks: return "Tasks"
        case .audit: return "Audit"
        case .approvals: return "Approvals"
        case .brain: return "Brain"
        case .handoff: return "Handoff"
        }
    }

    var systemImage: String {
        switch self {
        case .routines: return "arrow.triangle.branch"
        case .schedules: return "calendar"
        case .tasks: return "tray.full"
        case .audit: return "clock.arrow.circlepath"
        case .approvals: return "hand.raised"
        case .brain: return "brain"
        case .handoff: return "doc.text"
        }
    }

    var asDetailSection: ProjectDetailSection? {
        switch self {
        case .routines:  return .routines
        case .schedules: return .schedule
        case .tasks:     return .tasks
        case .audit:     return .audit
        case .approvals: return .approvals
        case .brain:     return .brain
        case .handoff:   return .handoff
        }
    }
}

// MARK: - Editor request types

enum ProjectEditorRequest: Identifiable {
    case create
    case edit(Project)

    var id: String {
        switch self {
        case .create: return "create"
        case .edit(let p): return "edit-\(p.id.uuidString)"
        }
    }
}

enum RoutineEditorRequest: Identifiable {
    case create(projectID: UUID)
    case edit(Routine)

    var id: String {
        switch self {
        case .create(let projectID): return "create-\(projectID.uuidString)"
        case .edit(let r): return "edit-\(r.id.uuidString)"
        }
    }
}

enum SchedulePickerRequest: Identifiable {
    case create(routine: Routine)
    case edit(schedule: RoutineSchedule, routine: Routine)

    var id: String {
        switch self {
        case .create(let r): return "create-\(r.id.uuidString)"
        case .edit(let schedule, _): return "edit-\(schedule.id.uuidString)"
        }
    }
}
