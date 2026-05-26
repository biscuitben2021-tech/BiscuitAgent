import SwiftUI

// MARK: - Skill Library View
//
// Phase 9 of the Self-Learning Loop. Skill library browser with:
//   - All skills grouped by category
//   - Each skill card: name, description, health badge, lineage info
//   - Tap to expand: full SKILL.md content, test results, version history
//   - Actions: delete, rollback, force re-validate, manually trigger evolution
//   - Search bar with text matching

struct SkillLibraryView: View {
    let skillStore: SkillStore
    @ObservedObject var healthMonitor: SkillHealthMonitor

    @State private var skills: [SkillManifest] = []
    @State private var searchText: String = ""
    @State private var selectedSkillID: String?
    @State private var expandedSkillBody: String?
    @State private var expandedSkillVersions: [SkillVersion] = []
    @State private var isLoading = true

    private var filteredSkills: [SkillManifest] {
        if searchText.isEmpty { return skills }
        let lower = searchText.lowercased()
        return skills.filter { skill in
            skill.name.lowercased().contains(lower) ||
            skill.description.lowercased().contains(lower) ||
            skill.keywords.contains(where: { $0.lowercased().contains(lower) }) ||
            (skill.category ?? "").lowercased().contains(lower)
        }
    }

    private var groupedSkills: [(String, [SkillManifest])] {
        let grouped = Dictionary(grouping: filteredSkills) { $0.category ?? "general" }
        return grouped.sorted { $0.key < $1.key }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text("Skill Library")
                    .font(.title2.bold())
                Spacer()
                Text("\(skills.count) skills")
                    .foregroundColor(.secondary)
            }
            .padding()

            // Search
            HStack {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)
                TextField("Search skills...", text: $searchText)
                    .textFieldStyle(.plain)
                if !searchText.isEmpty {
                    Button(action: { searchText = "" }) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(8)
            .background(.quaternary)
            .cornerRadius(8)
            .padding(.horizontal)

            Divider()
                .padding(.top, 8)

            // Skills list
            if isLoading {
                ProgressView("Loading skills...")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredSkills.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "brain.head.profile")
                        .font(.system(size: 40))
                        .foregroundColor(.secondary)
                    Text(skills.isEmpty ? "No skills yet" : "No matching skills")
                        .font(.headline)
                        .foregroundColor(.secondary)
                    if skills.isEmpty {
                        Text("Skills will appear here as the agent discovers reusable patterns from task execution.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(groupedSkills, id: \.0) { category, categorySkills in
                            Section {
                                ForEach(categorySkills, id: \.id) { skill in
                                    // BUG FIX: previously fell back to
                                    // `UUID()` (a freshly allocated UUID each
                                    // re-render) when skill.id wasn't a valid
                                    // UUID string. That broke metric lookup
                                    // AND broke SwiftUI view identity for the
                                    // card. Now pass nil so the card just
                                    // skips the health badge instead.
                                    SkillCardView(
                                        skill: skill,
                                        healthMetric: UUID(uuidString: skill.id).flatMap {
                                            healthMonitor.metricsFor(skillID: $0)
                                        },
                                        isExpanded: selectedSkillID == skill.id,
                                        skillBody: selectedSkillID == skill.id ? expandedSkillBody : nil,
                                        versions: selectedSkillID == skill.id ? expandedSkillVersions : [],
                                        onTap: { toggleSkill(skill) },
                                        onDelete: { deleteSkill(skill) },
                                        onRollback: { version in rollbackSkill(skill, to: version) }
                                    )
                                }
                            } header: {
                                Text(category.capitalized)
                                    .font(.caption.bold())
                                    .foregroundColor(.secondary)
                                    .padding(.horizontal)
                                    .padding(.top, 12)
                                    .padding(.bottom, 4)
                            }
                        }
                    }
                    .padding(.bottom)
                }
            }
        }
        .task {
            await loadSkills()
        }
    }

    // MARK: - Actions

    private func loadSkills() async {
        isLoading = true
        skills = await skillStore.loadAll()
        isLoading = false
    }

    private func toggleSkill(_ skill: SkillManifest) {
        if selectedSkillID == skill.id {
            selectedSkillID = nil
            expandedSkillBody = nil
            expandedSkillVersions = []
        } else {
            selectedSkillID = skill.id
            Task {
                expandedSkillBody = await skillStore.loadBody(skillID: skill.id)
                expandedSkillVersions = await skillStore.loadVersions(skillID: skill.id)
            }
        }
    }

    private func deleteSkill(_ skill: SkillManifest) {
        Task {
            await skillStore.delete(skillID: skill.id)
            await loadSkills()
            if selectedSkillID == skill.id {
                selectedSkillID = nil
            }
        }
    }

    private func rollbackSkill(_ skill: SkillManifest, to version: String) {
        Task {
            try? await skillStore.rollback(skillID: skill.id, toVersion: version)
            await loadSkills()
            // Reload expanded content
            if selectedSkillID == skill.id {
                expandedSkillBody = await skillStore.loadBody(skillID: skill.id)
                expandedSkillVersions = await skillStore.loadVersions(skillID: skill.id)
            }
        }
    }
}

// MARK: - Skill Card View

private struct SkillCardView: View {
    let skill: SkillManifest
    let healthMetric: SkillHealthMetrics?
    let isExpanded: Bool
    let skillBody: String?
    let versions: [SkillVersion]
    let onTap: () -> Void
    let onDelete: () -> Void
    let onRollback: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Card header
            Button(action: onTap) {
                HStack(spacing: 8) {
                    healthBadge
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(skill.name)
                                .font(.system(.body, design: .monospaced).bold())
                            Text("v\(skill.version)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            lineageBadge
                        }
                        Text(skill.description.prefix(80).description)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    if let metric = healthMetric {
                        Text("\(String(format: "%.0f%%", metric.successRate * 100))")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(metric.successRate > 0.6 ? .green : (metric.successRate > 0.4 ? .orange : .red))
                    }
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .foregroundColor(.secondary)
                        .font(.caption)
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Expanded content
            if isExpanded {
                VStack(alignment: .leading, spacing: 12) {
                    // Keywords
                    if !skill.keywords.isEmpty {
                        // BUG FIX (ForEach non-unique IDs): keywords array
                        // may contain duplicates (LLM-authored manifest +
                        // human edits), and `id: \.self` requires uniqueness
                        // or SwiftUI silently mis-identifies rows. Index by
                        // (offset, value) instead.
                        let firstFive = Array(skill.keywords.prefix(5).enumerated())
                        HStack {
                            ForEach(firstFive, id: \.offset) { _, keyword in
                                Text(keyword)
                                    .font(.caption2)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.quaternary)
                                    .cornerRadius(4)
                            }
                        }
                    }

                    // Health metrics
                    if let metric = healthMetric {
                        HStack(spacing: 16) {
                            MetricPill(label: "Used", value: "\(metric.totalApplications)")
                            MetricPill(label: "Success", value: "\(metric.successCount)")
                            MetricPill(label: "Failed", value: "\(metric.failureCount)")
                            MetricPill(label: "Skipped", value: "\(metric.skipCount)")
                        }
                    }

                    // Lineage info
                    if let parentID = skill.parentSkillID {
                        HStack {
                            Image(systemName: "arrow.turn.right.up")
                                .font(.caption)
                            Text("Parent: \(parentID.uuidString.prefix(8))")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    if !skill.childSkillIDs.isEmpty {
                        HStack {
                            Image(systemName: "arrow.turn.right.down")
                                .font(.caption)
                            Text("Children: \(skill.childSkillIDs.count)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    // SKILL.md body — capped per the project guardrails anti-pattern #5.
                    // An LLM-authored SKILL.md can be tens of KB; even
                    // inside a `.frame(maxHeight: 200)` ScrollView the
                    // Text view measures the full intrinsic size, stalling
                    // TextKit on large bodies.
                    if let bodyContent = skillBody {
                        let cap = 32_768
                        let rendered: String = bodyContent.count <= cap
                            ? bodyContent
                            : String(bodyContent.prefix(cap)) +
                              "\n\n[Truncated — open Skills/ on disk for full content]"
                        GroupBox("SKILL.md") {
                            ScrollView {
                                Text(rendered)
                                    .font(.system(.caption, design: .monospaced))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                            }
                            .frame(maxHeight: 200)
                        }
                    }

                    // Version history
                    if !versions.isEmpty {
                        GroupBox("Version History (\(versions.count))") {
                            ForEach(versions) { version in
                                HStack {
                                    Text(version.version)
                                        .font(.system(.caption, design: .monospaced))
                                    Spacer()
                                    Text(version.createdAt, style: .relative)
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                    Button("Rollback") {
                                        onRollback(version.version)
                                    }
                                    .font(.caption2)
                                    .buttonStyle(.borderless)
                                }
                            }
                        }
                    }

                    // Actions
                    HStack {
                        Spacer()
                        Button(role: .destructive, action: onDelete) {
                            Label("Delete", systemImage: "trash")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .padding(.horizontal)
                .padding(.bottom, 12)
            }

            Divider()
        }
    }

    @ViewBuilder
    private var healthBadge: some View {
        if let metric = healthMetric {
            switch metric.status {
            case .healthy:
                Circle().fill(.green).frame(width: 8, height: 8)
            case .degraded:
                Circle().fill(.red).frame(width: 8, height: 8)
            case .stale:
                Circle().fill(.orange).frame(width: 8, height: 8)
            case .unknown:
                Circle().fill(.gray).frame(width: 8, height: 8)
            }
        } else {
            Circle().fill(.gray.opacity(0.3)).frame(width: 8, height: 8)
        }
    }

    @ViewBuilder
    private var lineageBadge: some View {
        switch skill.lineageType {
        case .captured:
            Text("captured")
                .font(.caption2)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(.blue.opacity(0.15))
                .cornerRadius(3)
        case .derived:
            Text("derived")
                .font(.caption2)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(.purple.opacity(0.15))
                .cornerRadius(3)
        case .fixed:
            Text("fixed")
                .font(.caption2)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(.orange.opacity(0.15))
                .cornerRadius(3)
        case .manual:
            EmptyView()
        }
    }
}

// MARK: - Metric Pill

private struct MetricPill: View {
    let label: String
    let value: String

    var body: some View {
        VStack(spacing: 1) {
            Text(value)
                .font(.system(.caption, design: .monospaced).bold())
            Text(label)
                .font(.caption2)
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.quaternary)
        .cornerRadius(6)
    }
}
