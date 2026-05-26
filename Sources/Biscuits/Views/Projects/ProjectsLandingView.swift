// ProjectsLandingView.swift — The "Projects" landing surface (Claude-style).
// A scrollable grid of project cards, each tappable to drill into the
// project's detail page. Header has a search field, sort menu, and "New
// project" button. Replaces the old front-page tab bar (Routines / Schedule /
// Tasks / Audit / Approvals / Brain) — those moved into the per-project
// sidebar inside ProjectDetailView.
//
// Location: Sources/Biscuits/Views/Projects/
//
// Anti-pattern checks (the project guardrails UI section):
//   - LazyVGrid with adaptive columns; cards have an explicit min height so
//     the grid can never collapse to zero.
//   - No streaming-rate animations.
//   - No per-row TimelineView / Canvas.
//   - Search field is a vanilla TextField; .onChange does not bind to
//     streaming state.

import SwiftUI

struct ProjectsLandingView: View {
    @ObservedObject var coordinator: ProjectsCoordinator
    @ObservedObject var projectStore: ProjectStore
    @ObservedObject var runStore: RoutineRunStore
    @ObservedObject var inbox: ApprovalInbox

    /// Caller selects a project — the parent surface (ContentView /
    /// ProjectsHubView) routes the selection to ProjectDetailView.
    var onSelectProject: (Project) -> Void
    /// Caller opens the create-project sheet. Owned by the parent so the
    /// editor presents on the same surface that owns ProjectStore wiring.
    var onCreateProject: () -> Void

    enum SortOption: String, CaseIterable, Identifiable {
        case recent = "Recent"
        case oldest = "Oldest"
        case alphabetical = "A → Z"
        case alphabeticalReverse = "Z → A"

        var id: String { rawValue }

        var systemImage: String {
            switch self {
            case .recent:               return "clock.arrow.circlepath"
            case .oldest:               return "clock"
            case .alphabetical:         return "textformat.abc"
            case .alphabeticalReverse:  return "textformat.abc.dottedunderline"
            }
        }
    }

    @State private var searchText: String = ""
    @State private var sortOption: SortOption = .recent
    @State private var isSearchFocused: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
                .opacity(0.4)
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AnthropicTheme.paper.ignoresSafeArea())
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 12) {
            Text("Projects")
                .font(AnthropicTheme.serif(28))
                .foregroundColor(AnthropicTheme.ink)

            Spacer()

            // Search field — only widens when the user actually engages with
            // it so the toolbar stays clean by default.
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundColor(AnthropicTheme.muted)
                TextField("Search projects…", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(AnthropicTheme.sans(13))
                    .frame(width: 220)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundColor(AnthropicTheme.muted)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(AnthropicTheme.raised, in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(AnthropicTheme.hairline.opacity(0.3), lineWidth: 0.5)
            )

            // Sort menu
            Menu {
                ForEach(SortOption.allCases) { option in
                    Button {
                        sortOption = option
                    } label: {
                        Label(
                            option.rawValue,
                            systemImage: option == sortOption ? "checkmark" : option.systemImage
                        )
                    }
                }
            } label: {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(AnthropicTheme.ink.opacity(0.7))
                    .frame(width: 32, height: 28)
                    .background(AnthropicTheme.raised, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(AnthropicTheme.hairline.opacity(0.3), lineWidth: 0.5)
                    )
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Sort projects")

            Button(action: onCreateProject) {
                HStack(spacing: 6) {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .semibold))
                    Text("New project")
                        .font(AnthropicTheme.sans(13, weight: .medium))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(AnthropicTheme.ink.opacity(0.92), in: RoundedRectangle(cornerRadius: 8))
                .foregroundColor(.white)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 28)
        .padding(.top, 18)
        .padding(.bottom, 14)
    }

    // MARK: - Grid content

    @ViewBuilder
    private var content: some View {
        let visible = visibleProjects
        if visible.isEmpty {
            emptyState
        } else {
            ScrollView {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 280, maximum: 420), spacing: 18)],
                    alignment: .leading,
                    spacing: 18
                ) {
                    ForEach(visible) { project in
                        ProjectCardView(
                            project: project,
                            routinesCount: coordinator.routineStore.routines(in: project.id).count,
                            openRunsCount: runStore.openRuns(in: project.id).count,
                            pendingApprovalsCount: inbox.pending(in: project.id).count,
                            onTap: { onSelectProject(project) }
                        )
                    }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 20)
            }
        }
    }

    private var visibleProjects: [Project] {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered: [Project]
        if trimmed.isEmpty {
            filtered = projectStore.projects
        } else {
            filtered = projectStore.projects.filter { project in
                project.name.lowercased().contains(trimmed)
                    || project.summary.lowercased().contains(trimmed)
                    || project.folderPath.lowercased().contains(trimmed)
            }
        }

        switch sortOption {
        case .recent:
            return filtered.sorted { $0.updatedAt > $1.updatedAt }
        case .oldest:
            return filtered.sorted { $0.updatedAt < $1.updatedAt }
        case .alphabetical:
            return filtered.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        case .alphabeticalReverse:
            return filtered.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedDescending }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        // Three primitives only — Image / Text / Button. No streaming bindings,
        // no decoded content, nothing that can silently fail to render (per
        // the project guardrails anti-pattern #6).
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "folder.badge.plus")
                .font(.system(size: 42, weight: .light))
                .foregroundColor(AnthropicTheme.muted.opacity(0.55))
            Text(searchText.isEmpty ? "No projects yet" : "No projects match '\(searchText)'")
                .font(AnthropicTheme.serif(20))
                .foregroundColor(AnthropicTheme.ink)
            Text(searchText.isEmpty
                ? "Projects keep your routines, schedules, brain, and chats together."
                : "Try a different search term, or create a new project.")
                .font(AnthropicTheme.sans(13))
                .foregroundColor(AnthropicTheme.muted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            if searchText.isEmpty {
                Button(action: onCreateProject) {
                    Text("Create your first project")
                        .font(AnthropicTheme.sans(13, weight: .medium))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(AnthropicTheme.ink.opacity(0.92), in: RoundedRectangle(cornerRadius: 8))
                        .foregroundColor(.white)
                }
                .buttonStyle(.plain)
                .padding(.top, 6)
            } else {
                Button("Clear search") {
                    searchText = ""
                }
                .buttonStyle(.bordered)
                .padding(.top, 6)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Project card

private struct ProjectCardView: View {
    let project: Project
    let routinesCount: Int
    let openRunsCount: Int
    let pendingApprovalsCount: Int
    var onTap: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 14))
                        .foregroundColor(AnthropicTheme.accent)
                    Text(project.name)
                        .font(AnthropicTheme.serif(18))
                        .foregroundColor(AnthropicTheme.ink)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }

                if !project.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(project.summary)
                        .font(AnthropicTheme.sans(12))
                        .foregroundColor(AnthropicTheme.muted)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 6)

                // Metadata row — counts + relative date.
                HStack(spacing: 10) {
                    if routinesCount > 0 {
                        chip(icon: "list.bullet.rectangle", text: "\(routinesCount)")
                            .help("\(routinesCount) routine\(routinesCount == 1 ? "" : "s")")
                    }
                    if openRunsCount > 0 {
                        chip(icon: "tray.full", text: "\(openRunsCount)", tint: .orange)
                            .help("\(openRunsCount) open run\(openRunsCount == 1 ? "" : "s")")
                    }
                    if pendingApprovalsCount > 0 {
                        chip(icon: "hand.raised.fill", text: "\(pendingApprovalsCount)", tint: .red)
                            .help("\(pendingApprovalsCount) pending approval\(pendingApprovalsCount == 1 ? "" : "s")")
                    }
                    Spacer(minLength: 0)
                    Text(relativeUpdated)
                        .font(AnthropicTheme.sans(11))
                        .foregroundColor(AnthropicTheme.muted)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, minHeight: 148, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(isHovered ? AnthropicTheme.raised : AnthropicTheme.raised.opacity(0.65))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(
                        isHovered ? AnthropicTheme.accent.opacity(0.4) : AnthropicTheme.hairline.opacity(0.35),
                        lineWidth: isHovered ? 1.2 : 0.6
                    )
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }

    private func chip(icon: String, text: String, tint: Color = AnthropicTheme.muted) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 10))
            Text(text)
                .font(AnthropicTheme.mono(11))
        }
        .foregroundColor(tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(tint.opacity(0.10), in: Capsule())
    }

    private var relativeUpdated: String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: project.updatedAt, relativeTo: Date())
    }
}
