import SwiftUI

/// Three-tab package manager UI for the VM.
/// - **Installed:** List of installed tools with uninstall and AI toggle.
/// - **Browse:** Catalog grouped by category with install buttons.
/// - **Search:** Full-text search of VM package repositories.
struct VMPackageManagerView: View {
    @EnvironmentObject var packageApp: VMPackageManagerApp
    @EnvironmentObject var vmState: VMState

    @State private var selectedTab = 0
    @State private var searchQuery = ""
    @State private var searchResults = ""
    @State private var isSearching = false

    var body: some View {
        VStack(spacing: 0) {
            // Tab selector
            tabSelector

            Divider()

            // Tab content
            switch selectedTab {
            case 0: installedTab
            case 1: browseTab
            case 2: searchTab
            default: installedTab
            }
        }
        .frame(minWidth: 600, minHeight: 400)
    }

    // MARK: - Tab Selector

    private var tabSelector: some View {
        HStack(spacing: 0) {
            tabButton("Installed", icon: "checkmark.circle.fill", index: 0)
            tabButton("Browse", icon: "square.grid.2x2", index: 1)
            tabButton("Search", icon: "magnifyingglass", index: 2)
            Spacer()
            if packageApp.isWorking {
                ProgressView()
                    .controlSize(.small)
                    .padding(.trailing, 12)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func tabButton(_ title: String, icon: String, index: Int) -> some View {
        Button {
            selectedTab = index
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10))
                Text(title)
                    .font(.system(size: 11, weight: selectedTab == index ? .semibold : .regular))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(selectedTab == index ? Color.accentColor.opacity(0.15) : Color.clear)
            .foregroundColor(selectedTab == index ? .accentColor : .secondary)
            .cornerRadius(6)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Installed Tab

    private var installedTab: some View {
        let tools = packageApp.vmToolRegistry?.installedTools ?? []

        return Group {
            if tools.isEmpty {
                emptyState(
                    icon: "shippingbox",
                    title: "No Tools Installed",
                    subtitle: "Browse the catalog or search for packages to install."
                )
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(tools) { tool in
                            installedToolRow(tool)
                        }
                    }
                    .padding(12)
                }
            }
        }
    }

    private func installedToolRow(_ tool: VMCLITool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: tool.categoryIcon)
                .font(.system(size: 14))
                .foregroundColor(.accentColor)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 1) {
                Text(tool.displayName)
                    .font(.system(size: 12, weight: .medium))
                Text(tool.binaryName)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.secondary)
            }

            Spacer()

            // AI toggle
            Toggle(isOn: Binding(
                get: { tool.isAgentUsable },
                set: { newValue in
                    packageApp.vmToolRegistry?.setAgentUsable(toolID: tool.id, usable: newValue)
                }
            )) {
                Label("AI", systemImage: "brain")
                    .font(.system(size: 9))
                    .foregroundColor(.secondary)
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .frame(width: 60)

            // Uninstall
            Button {
                Task {
                    let result = await packageApp.execute(ToolCall(
                        name: "packages_uninstall",
                        arguments: ["name": .string(tool.binaryName)]
                    ))
                    _ = result // consumed for side effects
                }
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 10))
                    .foregroundColor(.red.opacity(0.7))
            }
            .buttonStyle(.plain)
            .help("Uninstall \(tool.displayName)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor))
        .cornerRadius(6)
    }

    // MARK: - Browse Tab

    private var browseTab: some View {
        let catalog = packageApp.vmToolRegistry?.catalogTools ?? []
        let categories: [(key: String, label: String, icon: String)] = [
            ("ai", "AI Tools", "brain"),
            ("dev", "Dev Tools", "hammer"),
            ("lang", "Languages", "chevron.left.forwardslash.chevron.right"),
            ("util", "Utilities", "wrench.and.screwdriver"),
            ("data", "Data", "cylinder"),
        ]

        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                ForEach(categories, id: \.key) { cat in
                    let tools = catalog.filter { $0.category == cat.key }
                    if !tools.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Image(systemName: cat.icon)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundColor(.accentColor)
                                Text(cat.label)
                                    .font(.system(size: 13, weight: .semibold))
                            }

                            ForEach(tools) { tool in
                                browseToolCard(tool)
                            }
                        }
                    }
                }
            }
            .padding(12)
        }
    }

    private func browseToolCard(_ tool: VMCLITool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: tool.categoryIcon)
                .font(.system(size: 14))
                .foregroundColor(tool.isInstalled ? .green : .secondary)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(tool.displayName)
                        .font(.system(size: 12, weight: .medium))
                    if tool.isInstalled {
                        Text("INSTALLED")
                            .font(.system(size: 7, weight: .bold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.green.opacity(0.2))
                            .foregroundColor(.green)
                            .cornerRadius(3)
                    }
                }
                Text(tool.description)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
                Text(tool.installCommand)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(.secondary.opacity(0.6))
            }

            Spacer()

            if tool.isInstalled {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.green)
                    .font(.system(size: 14))
            } else {
                Button {
                    Task {
                        let result = await packageApp.execute(ToolCall(
                            name: "packages_install",
                            arguments: ["name": .string(tool.id)]
                        ))
                        _ = result
                    }
                } label: {
                    Text("Install")
                        .font(.system(size: 10, weight: .medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.accentColor)
                        .foregroundColor(.white)
                        .cornerRadius(4)
                }
                .buttonStyle(.plain)
                .disabled(packageApp.isWorking)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor))
        .cornerRadius(6)
    }

    // MARK: - Search Tab

    private var searchTab: some View {
        VStack(spacing: 0) {
            // Search input
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)
                TextField("Search packages (apk/apt)...", text: $searchQuery)
                    .textFieldStyle(.plain)
                    .onSubmit { performSearch() }
                if isSearching {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button("Search") { performSearch() }
                        .disabled(searchQuery.isEmpty)
                }
            }
            .padding(10)
            .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
            .cornerRadius(6)
            .padding(12)

            Divider()

            // Results
            ScrollView {
                if searchResults.isEmpty {
                    emptyState(
                        icon: "magnifyingglass",
                        title: "Search Packages",
                        subtitle: "Type a query to search the VM's package repositories."
                    )
                } else {
                    // BUG FIX (the project guardrails UI anti-pattern #5): `apk search` /
                    // `apt search` results for a short query can run to many
                    // MB. An unbounded `Text(searchResults)` forces TextKit to
                    // measure the whole string and stalls the layout pipeline.
                    // Cap at 128 KB — far more than enough to scan a typical
                    // search; the user can re-query with a narrower term for
                    // the rest.
                    let searchCap = 131_072
                    let renderedResults: String = searchResults.count <= searchCap
                        ? searchResults
                        : String(searchResults.prefix(searchCap)) + "\n\n[Results truncated — \(searchResults.count) chars total. Narrow your query for more relevant matches.]"
                    Text(renderedResults)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private func performSearch() {
        guard !searchQuery.isEmpty else { return }
        isSearching = true
        // BUG FIX: the prior Task closure wrote to `@State` (searchResults,
        // isSearching) directly after the async `execute(...)` await without
        // hopping back to the main actor. Pin the Task to MainActor so the
        // assignments happen on the right isolation.
        Task { @MainActor in
            let result = await packageApp.execute(ToolCall(
                name: "packages_search",
                arguments: ["query": .string(searchQuery)]
            ))
            searchResults = result.content
            isSearching = false
        }
    }

    // MARK: - Helpers

    private func emptyState(icon: String, title: String, subtitle: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 32))
                .foregroundColor(.secondary.opacity(0.4))
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(.secondary)
            Text(subtitle)
                .font(.system(size: 11))
                .foregroundColor(.secondary.opacity(0.7))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
    }
}
