import SwiftUI

// MARK: - Agent Picker View
// Sheet for selecting a collaboration agent. Shows agents grouped by division with search.

struct AgentPickerView: View {
    @ObservedObject var catalog: AgentCatalog
    @ObservedObject var collaborationManager: CollaborationManager
    @Binding var isPresented: Bool

    @State private var searchText = ""
    @State private var expandedDivisions: Set<String> = []

    private var filteredAgents: [CollaborationAgent] {
        catalog.search(query: searchText)
    }

    private var groupedAgents: [(division: AgentDivision, agents: [CollaborationAgent])] {
        let filtered = filteredAgents
        return catalog.divisions.compactMap { division in
            let matching = filtered.filter { $0.division == division.id }
            guard !matching.isEmpty else { return nil }
            return (division: division, agents: matching)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text("Select Agent")
                    .font(.headline)
                Spacer()
                if collaborationManager.activeAgent != nil {
                    Button("Clear Agent") {
                        collaborationManager.deactivate()
                        isPresented = false
                    }
                    .font(.caption)
                    .foregroundColor(.red)
                }
                Button(action: { isPresented = false }) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            // Search
            TextField("Search agents...", text: $searchText)
                .textFieldStyle(.plain)
                .padding(8)
                .background(Color(nsColor: .controlBackgroundColor))
                .cornerRadius(8)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)

            Divider()

            // Agent list
            if !catalog.isLoaded {
                Spacer()
                ProgressView("Loading agents...")
                    .padding()
                Spacer()
            } else if groupedAgents.isEmpty {
                Spacer()
                Text("No agents found")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(groupedAgents, id: \.division.id) { group in
                            divisionSection(group.division, agents: group.agents)
                        }
                    }
                    .padding(.vertical, 8)
                }
            }
        }
        .frame(width: 360, height: 480)
    }

    // MARK: - Division Section

    private func divisionSection(_ division: AgentDivision, agents: [CollaborationAgent]) -> some View {
        VStack(spacing: 0) {
            // Division header
            Button(action: {
                withAnimation(.easeInOut(duration: 0.2)) {
                    if expandedDivisions.contains(division.id) {
                        expandedDivisions.remove(division.id)
                    } else {
                        expandedDivisions.insert(division.id)
                    }
                }
            }) {
                HStack(spacing: 6) {
                    Image(systemName: expandedDivisions.contains(division.id) ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .frame(width: 12)
                    Text(division.displayName)
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                    Text("(\(agents.count))")
                        .font(.caption2)
                        .foregroundColor(.secondary.opacity(0.6))
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Agent rows (expanded by default when searching, or if explicitly toggled)
            if expandedDivisions.contains(division.id) || !searchText.isEmpty {
                ForEach(agents) { agent in
                    agentRow(agent)
                }
            }
        }
    }

    // MARK: - Agent Row

    private func agentRow(_ agent: CollaborationAgent) -> some View {
        Button(action: {
            collaborationManager.activate(agentID: agent.id)
            isPresented = false
        }) {
            HStack(spacing: 10) {
                Text(agent.emoji)
                    .font(.title3)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(agent.name)
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.primary)
                        if collaborationManager.activeAgent?.id == agent.id {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption2)
                                .foregroundColor(.green)
                        }
                    }
                    Text(agent.vibe)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }

                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(
                collaborationManager.activeAgent?.id == agent.id
                    ? agentColor(agent).opacity(0.08)
                    : Color.clear
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Helpers

    private func agentColor(_ agent: CollaborationAgent) -> Color {
        colorFromCSS(agent.color)
    }

    /// Map CSS color names to SwiftUI colors.
    private func colorFromCSS(_ name: String) -> Color {
        switch name.lowercased() {
        case "red": return .red
        case "blue": return .blue
        case "green": return .green
        case "cyan": return .cyan
        case "purple": return .purple
        case "orange": return .orange
        case "yellow": return .yellow
        case "pink": return .pink
        case "indigo": return .indigo
        case "mint": return .mint
        case "teal": return .teal
        case "brown": return .brown
        case "gray", "grey": return .gray
        default:
            if name.hasPrefix("#") { return Color(hex: name) }
            return Color(hex: "#C89B3C") // Default gold accent
        }
    }
}
