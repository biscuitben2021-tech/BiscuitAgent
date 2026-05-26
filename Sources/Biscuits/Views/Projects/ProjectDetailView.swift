// ProjectDetailView.swift — Claude-style per-project page.
// Layout:
//   ┌────────────────────────────────────────────────┬──────────────────┐
//   │ ← All projects                                 │  Brain           │
//   │ <Project Name>                                  │  ───────────────│
//   │                                                │  Instructions    │
//   │ ┌─────────────────────────────────────────────┐│  ───────────────│
//   │ │ Type / for skills           [model] [mic]   ││  Routines (n)    │
//   │ └─────────────────────────────────────────────┘│  Schedule (n)    │
//   │   [Start a task]                                │  Tasks (n)       │
//   │                                                │  Audit           │
//   │ Recent chats in this project                    │  Approvals (n)   │
//   │   • <chat title>            <relative date>     │  Files           │
//   │   • <chat title>            <relative date>     │                 │
//   │   • <chat title>            <relative date>     │                 │
//   └────────────────────────────────────────────────┴──────────────────┘
//
// Location: Sources/Biscuits/Views/Projects/
//
// Anti-pattern checks (the project guardrails UI section):
//   - Right sidebar uses an explicit `.frame(width:)` so it can't collapse
//     to zero or starve the main column.
//   - Main column is wrapped in `.frame(maxWidth: .infinity, maxHeight:
//     .infinity)` so its content can't cluster at the top of an HStack.
//   - All conversation rows render `Text` with explicit lineLimit caps —
//     no unbounded text rendering.

import SwiftUI
import AppKit
#if canImport(Darwin)
import Darwin
#endif

struct ProjectDetailView: View {
    let project: Project

    @ObservedObject var coordinator: ProjectsCoordinator
    @ObservedObject var projectStore: ProjectStore
    @ObservedObject var routineStore: RoutineStore
    @ObservedObject var runStore: RoutineRunStore
    @ObservedObject var scheduler: RoutineScheduler
    @ObservedObject var inbox: ApprovalInbox
    @ObservedObject var brainStore: ProjectBrainStore
    @ObservedObject var runner: RoutineRunner
    @ObservedObject var chatVM: ChatViewModel

    /// User asked for the projects landing page (clicked the back arrow).
    var onBack: () -> Void
    /// User wants to open a chat in the chat surface — caller dismisses
    /// the projects overlay and selects the conversation.
    var onOpenConversation: (Conversation) -> Void
    /// User wants to start a brand-new chat in this project — caller does
    /// the same routing as `onOpenConversation` after creating the chat.
    var onStartNewChatInProject: () -> Void
    /// User wants to dismiss the projects overlay without the host
    /// creating a new conversation — used by the composer once it has
    /// already created the conversation itself + queued the typed text.
    /// Provided as an optional so older callers without overlay routing
    /// (tests, previews) keep working unchanged.
    var onLeaveProjectsOverlay: (() -> Void)? = nil
    /// Edit-project sheet request, owned by the parent so the same sheet
    /// host (ProjectsHubView) renders the editor.
    var onEditProject: () -> Void
    /// Delete-project request — parent gets the chance to confirm and route
    /// back to landing.
    var onDeleteProject: () -> Void
    /// Open the routine editor (parent owns the sheet).
    var onCreateRoutine: () -> Void
    var onEditRoutine: (Routine) -> Void
    var onScheduleRoutine: (Routine) -> Void
    /// Open the one-time schedule editor (parent owns the sheet).
    var onCreateSchedule: () -> Void = {}
    var onEditSchedule: (RoutineSchedule, Routine) -> Void = { _, _ in }
    /// Sub-section the user has expanded in the right sidebar — when set,
    /// the main content area swaps from "chats" to the section's full pane
    /// (routines / schedules / tasks / audit / approvals / brain). Hosted
    /// here so the sidebar entries can drive the swap directly.
    @Binding var activeSection: ProjectDetailSection?
    /// Composer text the user is typing — owned by the parent so the value
    /// survives a section swap.
    @Binding var composerText: String

    // Local state for instructions editing — instructions live on
    // `Project.summary` (one-line description shown in the picker), so
    // editing here writes back through `projectStore.update`.
    @State private var isEditingInstructions: Bool = false
    @State private var instructionsDraft: String = ""

    // Sheets for the project context docs (full-screen modals).
    @State private var showBrainEditor: Bool = false
    @State private var showHandoffEditor: Bool = false
    // Alert text when the user tries to add files to a project that has no
    // dedicated folder (the seeded Default project). Empty = no alert.
    @State private var fileAddBlockedMessage: String? = nil
    // BUG FIX: cached brain preview snapshot. `ProjectBrainStore.loadBrain`
    // writes to its `@Published brains` cache on a miss, which SwiftUI's
    // runtime flags as "Modifying state during view update" when called
    // straight from the brain card's body. Materialize the preview into a
    // @State on appear + project switch instead, so the body just reads.
    @State private var brainPreview: String = ""
    @State private var handoffPreview: String = ""
    @State private var handoffLastUpdated: Date? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            mainColumn
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
                .opacity(0.4)
            sidebarColumn
                .frame(width: 320)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AnthropicTheme.paper.ignoresSafeArea())
        .sheet(isPresented: $showBrainEditor, onDismiss: { refreshProjectDocPreviews() }) {
            ProjectDocEditorSheet(
                kind: .brain,
                project: project,
                brainStore: brainStore,
                onClose: { showBrainEditor = false }
            )
            .frame(minWidth: 720, minHeight: 520)
        }
        .sheet(isPresented: $showHandoffEditor, onDismiss: { refreshProjectDocPreviews() }) {
            ProjectDocEditorSheet(
                kind: .handoff,
                project: project,
                brainStore: brainStore,
                onClose: { showHandoffEditor = false }
            )
            .frame(minWidth: 720, minHeight: 520)
        }
        .onAppear { refreshProjectDocPreviews() }
        .onReceive(brainStore.$handoffs) { handoffs in
            guard let updated = handoffs[project.id] else { return }
            handoffPreview = updated
            handoffLastUpdated = brainStore.handoffLastModified(for: project.id)
        }
        .onChange(of: project.id) { _ in
            refreshProjectDocPreviews()
            // BUG FIX: bail out of any in-flight Instructions edit when
            // the project switches. Without this, `isEditingInstructions`
            // + `instructionsDraft` survive the swap and saving would
            // commit Project A's draft text to Project B's summary.
            isEditingInstructions = false
            instructionsDraft = ""
        }
        .alert(
            "Can't add files to this project",
            isPresented: Binding(
                get: { fileAddBlockedMessage != nil },
                set: { if !$0 { fileAddBlockedMessage = nil } }
            ),
            presenting: fileAddBlockedMessage
        ) { _ in
            Button("OK", role: .cancel) { fileAddBlockedMessage = nil }
        } message: { msg in
            Text(msg)
        }
    }

    // MARK: - Main column

    @ViewBuilder
    private var mainColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Top: back link + project title + pin/menu
            VStack(alignment: .leading, spacing: 12) {
                Button {
                    onBack()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.left")
                            .font(.system(size: 11, weight: .medium))
                        Text("All projects")
                            .font(AnthropicTheme.sans(12, weight: .medium))
                    }
                    .foregroundColor(AnthropicTheme.muted)
                }
                .buttonStyle(.plain)

                HStack(alignment: .top, spacing: 10) {
                    Text(project.name)
                        .font(AnthropicTheme.serif(32))
                        .foregroundColor(AnthropicTheme.ink)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 8)
                    Menu {
                        Button {
                            onEditProject()
                        } label: {
                            Label("Edit project", systemImage: "pencil")
                        }
                        Button {
                            revealProjectFolderInFinder()
                        } label: {
                            Label("Reveal in Finder", systemImage: "folder")
                        }
                        Divider()
                        Button(role: .destructive) {
                            onDeleteProject()
                        } label: {
                            Label("Delete project", systemImage: "trash")
                        }
                        .disabled(isDefaultProject)
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(AnthropicTheme.muted)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(AnthropicTheme.raised.opacity(0.6)))
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Project options")
                }
            }
            .padding(.horizontal, 36)
            .padding(.top, 24)
            .padding(.bottom, 14)

            if let section = activeSection {
                // Section detail swaps in here. A small breadcrumb back to
                // the chats view so the user always has an exit.
                sectionBreadcrumb(for: section)
                Divider().opacity(0.35)
                ProjectDetailSectionPane(
                    section: section,
                    project: project,
                    routineStore: routineStore,
                    runStore: runStore,
                    scheduler: scheduler,
                    inbox: inbox,
                    runner: runner,
                    onCreateRoutine: onCreateRoutine,
                    onEditRoutine: onEditRoutine,
                    onScheduleRoutine: onScheduleRoutine,
                    onCreateSchedule: onCreateSchedule,
                    onEditSchedule: onEditSchedule
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                composerArea
                Divider().opacity(0.3).padding(.top, 10)
                chatListSection
            }
        }
    }

    private func sectionBreadcrumb(for section: ProjectDetailSection) -> some View {
        HStack(spacing: 6) {
            Button {
                activeSection = nil
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10, weight: .semibold))
                    Text("Project chats")
                        .font(AnthropicTheme.sans(12, weight: .medium))
                }
                .foregroundColor(AnthropicTheme.muted)
            }
            .buttonStyle(.plain)
            Image(systemName: "chevron.right")
                .font(.system(size: 9))
                .foregroundColor(AnthropicTheme.muted.opacity(0.6))
            Text(section.label)
                .font(AnthropicTheme.sans(12, weight: .semibold))
                .foregroundColor(AnthropicTheme.ink)
            Spacer()
        }
        .padding(.horizontal, 36)
        .padding(.vertical, 10)
    }

    // MARK: - Composer

    @ViewBuilder
    private var composerArea: some View {
        VStack(alignment: .leading, spacing: 10) {
            // The text field + bottom toolbar inside a single rounded container,
            // matching Claude's project entry box.
            VStack(alignment: .leading, spacing: 10) {
                ZStack(alignment: .topLeading) {
                    if composerText.isEmpty {
                        Text("Type / for skills")
                            .font(AnthropicTheme.sans(14))
                            .foregroundColor(AnthropicTheme.muted.opacity(0.7))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 4)
                            .allowsHitTesting(false)
                    }
                    TextEditor(text: $composerText)
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 52, maxHeight: 140)
                        .font(AnthropicTheme.sans(14))
                        .foregroundColor(AnthropicTheme.ink)
                }

                HStack(spacing: 10) {
                    // Attach button — placeholder for project files, mirrors
                    // Claude's "+" affordance. The real file flow lives in
                    // the Files sidebar card below.
                    Button {
                        activeSection = .files
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(AnthropicTheme.ink.opacity(0.7))
                            .frame(width: 26, height: 26)
                            .background(AnthropicTheme.raised, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Add files to this project")

                    Spacer()

                    // Model pill — read-only label showing the active model.
                    // The ChatView handles the real selector — this surface is
                    // a "preview" before the chat starts.
                    HStack(spacing: 4) {
                        Text(activeModelLabel)
                            .font(AnthropicTheme.sans(12, weight: .medium))
                            .foregroundColor(AnthropicTheme.ink)
                        Text("Adaptive")
                            .font(AnthropicTheme.sans(11))
                            .foregroundColor(AnthropicTheme.muted)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(AnthropicTheme.raised, in: Capsule())

                    // Mic — placeholder. Voice input lives in ChatView; we
                    // route the user to the chat surface to use it.
                    Button {
                        sendComposer()
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 28, height: 28)
                            .background(
                                Circle().fill(canSend ? AnthropicTheme.accent : AnthropicTheme.muted.opacity(0.4))
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                    .help(canSend ? "Send to chat" : "Type a message first")
                }
            }
            .padding(14)
            .background(AnthropicTheme.raised.opacity(0.7), in: RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(AnthropicTheme.hairline.opacity(0.35), lineWidth: 0.6)
            )

            HStack(spacing: 10) {
                Button {
                    onStartNewChatInProject()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 11))
                        Text("Open as full chat")
                            .font(AnthropicTheme.sans(13, weight: .medium))
                    }
                    .foregroundColor(AnthropicTheme.muted)
                }
                .buttonStyle(.plain)
                .help("Start a new chat in this project")
                Spacer()
            }
            .padding(.top, 4)
        }
        .padding(.horizontal, 36)
        .padding(.top, 6)
        .padding(.bottom, 4)
    }

    private var canSend: Bool {
        !composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func sendComposer() {
        let text = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        composerText = ""
        // BUG FIX: avoid leaking an empty conversation on the fallback path.
        // Previously we called `chatVM.newConversation(in:)` HERE and then
        // delegated to `onStartNewChatInProject()` (the fallback when no
        // leave-only callback is wired) — which itself calls
        // `chatVM.newConversation(in:)`. The result was two conversations
        // for one user action: an orphaned empty one, plus the one we sent
        // text into. When `onLeaveProjectsOverlay` IS wired the host only
        // dismisses, so a single conversation is correct. We branch up
        // front so the modern path creates one conversation here, and the
        // legacy path lets `onStartNewChatInProject` create the only one.
        if let onLeaveProjectsOverlay {
            chatVM.newConversation(in: project.id)
            onLeaveProjectsOverlay()
        } else {
            // Legacy host: `onStartNewChatInProject` creates the
            // conversation AND dismisses. We must NOT create one here or
            // we'd leak an empty conv. The inputText assignment below
            // happens AFTER, so it wins over the reset that
            // `newConversation` performs inside the callback.
            onStartNewChatInProject()
        }
        chatVM.inputText = text
        DispatchQueue.main.async {
            chatVM.send()
        }
    }

    private var activeModelLabel: String {
        // Best-effort label — mirrors the chat composer's model pill.
        let model = chatVM.settingsStore.activeProfile?.modelName ?? chatVM.settingsStore.settings.modelName
        if model.isEmpty { return "Default" }
        return model
    }

    // MARK: - Chat list section

    @ViewBuilder
    private var chatListSection: some View {
        let chats = chatsInProject
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if chats.isEmpty {
                    HStack {
                        Spacer()
                        VStack(spacing: 8) {
                            Image(systemName: "bubble.left.and.bubble.right")
                                .font(.system(size: 26))
                                .foregroundColor(AnthropicTheme.muted.opacity(0.5))
                            Text("No chats in this project yet")
                                .font(AnthropicTheme.serif(16))
                                .foregroundColor(AnthropicTheme.ink)
                            Text("Start a chat above, or move an existing chat into this project from the sidebar's context menu.")
                                .font(AnthropicTheme.sans(12))
                                .foregroundColor(AnthropicTheme.muted)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 360)
                        }
                        .padding(.vertical, 36)
                        Spacer()
                    }
                } else {
                    ForEach(chats) { conv in
                        Button {
                            onOpenConversation(conv)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(conv.title)
                                    .font(AnthropicTheme.sans(14, weight: .medium))
                                    .foregroundColor(AnthropicTheme.ink)
                                    .lineLimit(1)
                                Text("Last message \(relativeDate(conv.updatedAt))")
                                    .font(AnthropicTheme.sans(12))
                                    .foregroundColor(AnthropicTheme.muted)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 36)
                            .padding(.vertical, 14)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button {
                                onOpenConversation(conv)
                            } label: {
                                Label("Open chat", systemImage: "arrow.up.right.square")
                            }
                            Button {
                                chatVM.assignToProject(conv, projectID: nil)
                            } label: {
                                Label("Remove from project", systemImage: "folder.badge.minus")
                            }
                        }
                        Divider()
                            .opacity(0.3)
                            .padding(.leading, 36)
                    }
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 16)
        }
    }

    private var chatsInProject: [Conversation] {
        chatVM.conversations
            .filter { conv in
                // Direct projectID match (modern path) OR legacy folderName
                // proxy used by the old sidebar grouping. This keeps every
                // conversation that was previously surfaced under the project
                // before the projectID field shipped.
                if conv.projectID == project.id { return true }
                if conv.projectID == nil, conv.folderName == project.name { return true }
                return false
            }
            .filter { !$0.isFork }   // forks render under their parent in the chat sidebar
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    // MARK: - Right sidebar

    @ViewBuilder
    private var sidebarColumn: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                brainCard
                handoffCard
                instructionsCard
                routinesCard
                scheduleCard
                tasksCard
                auditCard
                approvalsCard
                filesCard
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 18)
        }
        .background(
            AnthropicTheme.raised.opacity(0.55)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(AnthropicTheme.hairline.opacity(0.3))
                        .frame(width: 1)
                }
        )
    }

    // MARK: - Sidebar cards

    private var brainCard: some View {
        // BUG FIX: read from `brainPreview` (a @State materialized in
        // `refreshProjectDocPreviews`) instead of calling `brainStore.loadBrain`
        // directly. The store's loader writes to its `@Published brains`
        // cache on a miss, which fires SwiftUI's "Modifying state during
        // view update" runtime warning every time the brain card body is
        // computed cold.
        let preview = brainPreview.trimmingCharacters(in: .whitespacesAndNewlines)
        let renderedPreview = preview.isEmpty
            ? "Brain is empty - click the pencil to capture project conventions, decisions, and constraints."
            : String(preview.prefix(180))
        return ProjectSidebarCard(
            title: "Brain",
            badge: nil,
            trailingIcon: "pencil",
            trailingHint: "Edit project brain",
            isHighlighted: activeSection == .brain,
            trailingAction: { showBrainEditor = true },
            tapAction: { activeSection = .brain }
        ) {
            VStack(alignment: .leading, spacing: 6) {
                Text(renderedPreview)
                    .font(AnthropicTheme.sans(12))
                    .foregroundColor(preview.isEmpty ? AnthropicTheme.muted : AnthropicTheme.ink.opacity(0.85))
                    .lineLimit(4)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Last updated \(relativeDate(project.updatedAt))")
                    .font(AnthropicTheme.sans(10))
                    .foregroundColor(AnthropicTheme.muted)
            }
        }
    }

    private var handoffCard: some View {
        let preview = handoffPreview.trimmingCharacters(in: .whitespacesAndNewlines)
        let renderedPreview = preview.isEmpty
            ? "Handoff is empty - click the pencil to capture current state, changes, and next actions."
            : String(preview.prefix(180))
        return ProjectSidebarCard(
            title: "Handoff",
            badge: nil,
            trailingIcon: "pencil",
            trailingHint: "Edit project handoff",
            isHighlighted: activeSection == .handoff,
            trailingAction: { showHandoffEditor = true },
            tapAction: { activeSection = .handoff }
        ) {
            VStack(alignment: .leading, spacing: 6) {
                Text(renderedPreview)
                    .font(AnthropicTheme.sans(12))
                    .foregroundColor(preview.isEmpty ? AnthropicTheme.muted : AnthropicTheme.ink.opacity(0.85))
                    .lineLimit(4)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Text(handoffLastUpdated.map { "Last updated \(relativeDate($0))" } ?? "For the next agent or human")
                    .font(AnthropicTheme.sans(10))
                    .foregroundColor(AnthropicTheme.muted)
            }
        }
    }

    private var instructionsCard: some View {
        let trimmed = project.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        return ProjectSidebarCard(
            title: "Instructions",
            badge: nil,
            trailingIcon: isEditingInstructions ? "checkmark" : "pencil",
            trailingHint: isEditingInstructions ? "Save instructions" : "Edit instructions",
            isHighlighted: false,
            trailingAction: {
                if isEditingInstructions {
                    var updated = project
                    updated.summary = instructionsDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    _ = projectStore.update(updated)
                    isEditingInstructions = false
                } else {
                    instructionsDraft = project.summary
                    isEditingInstructions = true
                }
            },
            tapAction: nil
        ) {
            if isEditingInstructions {
                VStack(alignment: .leading, spacing: 6) {
                    TextEditor(text: $instructionsDraft)
                        .font(AnthropicTheme.sans(12))
                        .frame(minHeight: 70, maxHeight: 160)
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .background(AnthropicTheme.paper, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(AnthropicTheme.hairline.opacity(0.4), lineWidth: 0.6)
                        )
                    HStack(spacing: 8) {
                        Button("Cancel") {
                            isEditingInstructions = false
                            instructionsDraft = project.summary
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Spacer()
                    }
                }
            } else if trimmed.isEmpty {
                Text("Add instructions to tailor the agent's responses inside this project.")
                    .font(AnthropicTheme.sans(12))
                    .foregroundColor(AnthropicTheme.muted)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(trimmed)
                    .font(AnthropicTheme.sans(12))
                    .foregroundColor(AnthropicTheme.ink.opacity(0.88))
                    .lineLimit(6)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var routinesCard: some View {
        // BUG FIX: surface only routines that the Routines list view will
        // actually show — i.e. routines whose attached schedules are
        // recurring (or that have no schedule at all = manual). One-time-only
        // routines live in the Schedule card / Schedules list. This keeps
        // the sidebar count + preview in sync with `RoutinesListView`.
        let routines = routineStore.routines(in: project.id).filter { routine in
            let schedules = scheduler.schedules(forRoutine: routine.id)
            if schedules.isEmpty { return true }
            return schedules.contains(where: { !$0.cadence.isOneTime })
        }
        return ProjectSidebarCard(
            title: "Workflows",
            badge: routines.isEmpty ? nil : "\(routines.count)",
            trailingIcon: "plus",
            trailingHint: "New workflow",
            isHighlighted: activeSection == .routines,
            trailingAction: onCreateRoutine,
            tapAction: { activeSection = .routines }
        ) {
            if routines.isEmpty {
                Text("Save a repeatable agent workflow with strict steps, tools, cost, and run history.")
                    .font(AnthropicTheme.sans(12))
                    .foregroundColor(AnthropicTheme.muted)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(routines.prefix(3)) { routine in
                        HStack(spacing: 6) {
                            Image(systemName: routine.lastRunStatus?.systemImage ?? "circle")
                                .font(.system(size: 10))
                                .foregroundColor(AnthropicTheme.muted)
                            Text(routine.title)
                                .font(AnthropicTheme.sans(12))
                                .foregroundColor(AnthropicTheme.ink.opacity(0.85))
                                .lineLimit(1)
                        }
                    }
                    if routines.count > 3 {
                        Text("…and \(routines.count - 3) more")
                            .font(AnthropicTheme.sans(11))
                            .foregroundColor(AnthropicTheme.muted)
                    }
                }
            }
        }
    }

    private var scheduleCard: some View {
        // BUG FIX: Schedule = one-time fires only in the new UX model.
        // Recurring schedules belong to Routines and surface via the
        // Routines card. Filter to one-time so the sidebar count + preview
        // match what `SchedulesListView` actually renders when opened.
        let schedules = scheduler.schedules(in: project.id)
            .filter { $0.cadence.isOneTime }
        return ProjectSidebarCard(
            title: "Schedule",
            badge: schedules.isEmpty ? nil : "\(schedules.count)",
            trailingIcon: "chevron.right",
            trailingHint: "Open Schedule",
            isHighlighted: activeSection == .schedule,
            trailingAction: { activeSection = .schedule },
            tapAction: { activeSection = .schedule }
        ) {
            if schedules.isEmpty {
                Text("No schedules yet.")
                    .font(AnthropicTheme.sans(12))
                    .foregroundColor(AnthropicTheme.muted)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(schedules.prefix(2)) { schedule in
                        HStack(spacing: 6) {
                            Image(systemName: schedule.isPaused ? "pause.circle" : "calendar")
                                .font(.system(size: 10))
                                .foregroundColor(AnthropicTheme.muted)
                            Text(routineStore.routine(id: schedule.routineID)?.title ?? "(missing routine)")
                                .font(AnthropicTheme.sans(12))
                                .foregroundColor(AnthropicTheme.ink.opacity(0.85))
                                .lineLimit(1)
                            Text(schedule.cadence.displayDescription)
                                .font(AnthropicTheme.sans(11))
                                .foregroundColor(AnthropicTheme.muted)
                                .lineLimit(1)
                        }
                    }
                }
            }
        }
    }

    private var tasksCard: some View {
        let openCount = runStore.openRuns(in: project.id).count
        let totalCount = runStore.runs(in: project.id).count
        return ProjectSidebarCard(
            title: "Tasks",
            badge: openCount > 0 ? "\(openCount)" : nil,
            badgeTint: openCount > 0 ? Color.orange : nil,
            trailingIcon: "chevron.right",
            trailingHint: "Open Tasks",
            isHighlighted: activeSection == .tasks,
            trailingAction: { activeSection = .tasks },
            tapAction: { activeSection = .tasks }
        ) {
            if totalCount == 0 {
                Text("No runs yet.")
                    .font(AnthropicTheme.sans(12))
                    .foregroundColor(AnthropicTheme.muted)
            } else {
                Text("\(openCount) open · \(totalCount - openCount) finished")
                    .font(AnthropicTheme.sans(12))
                    .foregroundColor(AnthropicTheme.muted)
            }
        }
    }

    private var auditCard: some View {
        ProjectSidebarCard(
            title: "Audit",
            badge: nil,
            trailingIcon: "chevron.right",
            trailingHint: "Open Audit timeline",
            isHighlighted: activeSection == .audit,
            trailingAction: { activeSection = .audit },
            tapAction: { activeSection = .audit }
        ) {
            Text("Append-only timeline of every routine event.")
                .font(AnthropicTheme.sans(12))
                .foregroundColor(AnthropicTheme.muted)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var approvalsCard: some View {
        let pending = inbox.pending(in: project.id).count
        return ProjectSidebarCard(
            title: "Approvals",
            badge: pending > 0 ? "\(pending)" : nil,
            badgeTint: pending > 0 ? Color.red.opacity(0.85) : nil,
            trailingIcon: "chevron.right",
            trailingHint: "Open Approvals inbox",
            isHighlighted: activeSection == .approvals,
            trailingAction: { activeSection = .approvals },
            tapAction: { activeSection = .approvals }
        ) {
            if pending == 0 {
                Text("Nothing waiting.")
                    .font(AnthropicTheme.sans(12))
                    .foregroundColor(AnthropicTheme.muted)
            } else {
                Text("\(pending) pending — review before the run continues.")
                    .font(AnthropicTheme.sans(12))
                    .foregroundColor(AnthropicTheme.ink.opacity(0.85))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var filesCard: some View {
        ProjectSidebarCard(
            title: "Files",
            badge: nil,
            trailingIcon: "plus",
            trailingHint: "Add file",
            isHighlighted: activeSection == .files,
            trailingAction: { addFileToProject() },
            tapAction: { activeSection = .files }
        ) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 22))
                        .foregroundColor(AnthropicTheme.muted.opacity(0.55))
                    Image(systemName: "doc")
                        .font(.system(size: 18))
                        .foregroundColor(AnthropicTheme.muted.opacity(0.45))
                    Image(systemName: "plus.rectangle.on.rectangle")
                        .font(.system(size: 16))
                        .foregroundColor(AnthropicTheme.muted.opacity(0.45))
                }
                Text("Add PDFs, documents, or other text to reference in this project.")
                    .font(AnthropicTheme.sans(11))
                    .foregroundColor(AnthropicTheme.muted)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                if let folderURL = projectFolderURL {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([folderURL])
                    } label: {
                        Text("Reveal in Finder")
                            .font(AnthropicTheme.sans(11, weight: .medium))
                            .foregroundColor(AnthropicTheme.accent)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var projectFolderURL: URL? {
        guard let workspace = projectStore.workspace else { return nil }
        if project.folderPath.isEmpty {
            return workspace.rootURL
        }
        return URL(fileURLWithPath: project.folderPath, relativeTo: workspace.rootURL).standardizedFileURL
    }

    private var isDefaultProject: Bool {
        project.id.uuidString == "00000000-0000-0000-0000-000000000001"
    }

    // MARK: - Helpers

    private func relativeDate(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    /// Materialize the project's brain content into the local @State so the
    /// sidebar card can render without calling into `ProjectBrainStore` (and
    /// touching its `@Published brains` cache) from inside view body.
    private func refreshProjectDocPreviews() {
        brainPreview = brainStore.loadBrain(for: project.id)
        handoffPreview = brainStore.loadHandoff(for: project.id)
        handoffLastUpdated = brainStore.handoffLastModified(for: project.id)
    }

    private func revealProjectFolderInFinder() {
        if let url = projectFolderURL {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    private func addFileToProject() {
        // BUG FIX: when the project has no dedicated folder (`folderPath`
        // empty — e.g. the seeded Default project), `projectFolderURL`
        // resolves to the workspace root. Copying user-imported files
        // directly into the workspace root pollutes it next to the fixed
        // layout (`ChatHistory/`, `Skills/`, `Downloads/`, `Files/`,
        // `Credentials/`, `.biscuits/`). Refuse the add and explain how
        // to fix it (give the project a dedicated folder via Edit project).
        guard !project.folderPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            fileAddBlockedMessage = "'\(project.name)' doesn't have a dedicated workspace folder. Open Edit project and set a 'Subfolder' (e.g. 'Documents/\(project.name)') so the agent has a place to keep this project's files."
            return
        }
        guard let folderURL = projectFolderURL,
              let workspaceRoot = projectStore.workspace?.rootURL else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.message = "Pick files to copy into '\(project.name)'."
        panel.prompt = "Add to project"
        panel.begin { response in
            guard response == .OK else { return }
            for source in panel.urls {
                let dest = folderURL.appendingPathComponent(source.lastPathComponent)
                do {
                    try WorkspaceSafeWriter.copyFile(
                        from: source,
                        to: dest,
                        workspaceRoot: workspaceRoot,
                        permissions: sourceImportPermissions(for: source)
                    )
                } catch {
                    BiscuitsLog.storage.warning("ProjectDetailView.addFileToProject failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func sourceImportPermissions(for source: URL) -> mode_t {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: source.path),
           let permissions = attrs[.posixPermissions] as? NSNumber {
            return mode_t(permissions.uint16Value) & 0o777
        }
        return 0o666
    }
}

// MARK: - Sub-section enum & pane

enum ProjectDetailSection: String, Identifiable, CaseIterable {
    case brain, handoff, routines, schedule, tasks, audit, approvals, files

    var id: String { rawValue }

    var label: String {
        switch self {
        case .brain:        return "Brain"
        case .handoff:      return "Handoff"
        case .routines:     return "Workflows"
        case .schedule:     return "Schedule"
        case .tasks:        return "Tasks"
        case .audit:        return "Audit"
        case .approvals:    return "Approvals"
        case .files:        return "Files"
        }
    }
}

private struct ProjectDetailSectionPane: View {
    let section: ProjectDetailSection
    let project: Project
    @ObservedObject var routineStore: RoutineStore
    @ObservedObject var runStore: RoutineRunStore
    @ObservedObject var scheduler: RoutineScheduler
    @ObservedObject var inbox: ApprovalInbox
    @ObservedObject var runner: RoutineRunner
    var onCreateRoutine: () -> Void
    var onEditRoutine: (Routine) -> Void
    var onScheduleRoutine: (Routine) -> Void
    var onCreateSchedule: () -> Void = {}
    var onEditSchedule: (RoutineSchedule, Routine) -> Void = { _, _ in }

    var body: some View {
        Group {
            switch section {
            case .routines:
                RoutinesListView(
                    project: project,
                    routineStore: routineStore,
                    scheduler: scheduler,
                    runner: runner,
                    onCreate: onCreateRoutine,
                    onEdit: onEditRoutine,
                    onSchedule: onScheduleRoutine
                )
            case .schedule:
                SchedulesListView(
                    project: project,
                    routineStore: routineStore,
                    scheduler: scheduler,
                    onCreate: onCreateSchedule,
                    onEdit: onEditSchedule
                )
            case .tasks:
                TasksListView(
                    project: project,
                    runStore: runStore,
                    routineStore: routineStore,
                    runner: runner
                )
            case .audit:
                AuditListView(
                    project: project,
                    runStore: runStore,
                    routineStore: routineStore
                )
            case .approvals:
                ApprovalInboxView(
                    project: project,
                    inbox: inbox,
                    runStore: runStore,
                    routineStore: routineStore
                )
            case .brain, .handoff, .files:
                // Brain and Handoff are edited via modal sheets from their
                // sidebar cards; Files is reached via the OpenPanel from the sidebar card.
                // This pane is a fallback summary so the breadcrumb doesn't
                // leave the user staring at an empty surface.
                summaryFallback
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var summaryFallback: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: section == .brain ? "brain" : "doc.on.doc")
                .font(.system(size: 32))
                .foregroundColor(AnthropicTheme.muted.opacity(0.55))
            Text(fallbackMessage)
                .font(AnthropicTheme.sans(13))
                .foregroundColor(AnthropicTheme.muted)
                .multilineTextAlignment(.center)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var fallbackMessage: String {
        switch section {
        case .brain:
            return "Use the pencil on the Brain card to edit biscuit.md."
        case .handoff:
            return "Use the pencil on the Handoff card to edit handoff.md."
        case .files:
            return "Use the + on the Files card to add files."
        default:
            return ""
        }
    }
}

// MARK: - Sidebar card primitive

private struct ProjectSidebarCard<Content: View>: View {
    let title: String
    let badge: String?
    var badgeTint: Color? = nil
    let trailingIcon: String
    let trailingHint: String
    let isHighlighted: Bool
    var trailingAction: () -> Void
    var tapAction: (() -> Void)?
    @ViewBuilder var content: () -> Content

    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(title)
                    .font(AnthropicTheme.sans(13, weight: .semibold))
                    .foregroundColor(AnthropicTheme.ink)
                if let badge {
                    Text(badge)
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(badgeTint ?? AnthropicTheme.muted.opacity(0.6)))
                }
                Spacer(minLength: 0)
                Button(action: trailingAction) {
                    Image(systemName: trailingIcon)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(AnthropicTheme.muted)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(AnthropicTheme.paper.opacity(0.5)))
                }
                .buttonStyle(.plain)
                .help(trailingHint)
            }

            content()
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(isHighlighted ? AnthropicTheme.accent.opacity(0.10) : AnthropicTheme.paper.opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(
                    isHighlighted ? AnthropicTheme.accent.opacity(0.45) : AnthropicTheme.hairline.opacity(0.3),
                    lineWidth: isHighlighted ? 1.0 : 0.5
                )
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture {
            tapAction?()
        }
    }
}

// MARK: - Project context editor sheet

private enum ProjectContextDocKind {
    case brain
    case handoff

    var title: String {
        switch self {
        case .brain: return "Brain"
        case .handoff: return "Handoff"
        }
    }

    var icon: String {
        switch self {
        case .brain: return "brain"
        case .handoff: return "doc.text"
        }
    }

    var subtitle: String {
        switch self {
        case .brain: return "biscuit.md - durable project brain"
        case .handoff: return "handoff.md - next-agent context"
        }
    }

    @MainActor
    func load(from store: ProjectBrainStore, projectID: UUID) -> String {
        switch self {
        case .brain: return store.loadBrain(for: projectID)
        case .handoff: return store.loadHandoff(for: projectID)
        }
    }

    @MainActor
    func save(_ content: String, to store: ProjectBrainStore, projectID: UUID) throws {
        switch self {
        case .brain: try store.saveBrain(content, for: projectID)
        case .handoff: try store.saveHandoff(content, for: projectID)
        }
    }

    @MainActor
    func revealURL(from store: ProjectBrainStore, projectID: UUID) -> URL? {
        switch self {
        case .brain:
            return store.brainMirrorURL(for: projectID) ?? store.brainURL(for: projectID)
        case .handoff:
            return store.handoffURL(for: projectID)
        }
    }
}

private struct ProjectDocEditorSheet: View {
    let kind: ProjectContextDocKind
    let project: Project
    @ObservedObject var brainStore: ProjectBrainStore
    var onClose: () -> Void

    @State private var draft: String = ""
    @State private var original: String = ""
    @State private var lastError: String? = nil

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: kind.icon)
                    .foregroundColor(AnthropicTheme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(kind.title) - \(project.name)")
                        .font(AnthropicTheme.sans(14, weight: .semibold))
                    Text(kind.subtitle)
                        .font(.caption)
                        .foregroundColor(AnthropicTheme.muted)
                }
                Spacer()
                if isDirty {
                    Text("Unsaved")
                        .font(.caption2.weight(.medium))
                        .foregroundColor(.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.orange.opacity(0.18)))
                }
                Button("Revert", action: revert)
                    .controlSize(.small)
                    .disabled(!isDirty)
                Button("Reveal", action: reveal)
                    .controlSize(.small)
                Button("Save", action: save)
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("s", modifiers: [.command])
                    .disabled(!isDirty)
                Button("Close", action: onClose)
                    .controlSize(.small)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider()

            TextEditor(text: $draft)
                .font(.system(size: 13, design: .monospaced))
                .padding(12)

            if let lastError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.red)
                    Text(lastError)
                        .font(.caption)
                        .foregroundColor(.red)
                    Spacer()
                    Button("Dismiss") { self.lastError = nil }
                        .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.red.opacity(0.08))
            }
        }
        .background(AnthropicTheme.paper.ignoresSafeArea())
        .onAppear { sync() }
        .onChange(of: project.id) { _ in sync() }
    }

    private var isDirty: Bool { draft != original }

    private func sync() {
        let content = kind.load(from: brainStore, projectID: project.id)
        draft = content
        original = content
        lastError = nil
    }

    private func save() {
        do {
            try kind.save(draft, to: brainStore, projectID: project.id)
            original = draft
            lastError = nil
        } catch {
            lastError = "Save failed: \(error.localizedDescription)"
        }
    }

    private func revert() { draft = original }

    private func reveal() {
        guard let url = kind.revealURL(from: brainStore, projectID: project.id) else { return }
        if !FileManager.default.fileExists(atPath: url.path) {
            save()
        }
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
    }
}
