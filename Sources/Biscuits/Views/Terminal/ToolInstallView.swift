import SwiftUI

/// SwiftUI sheet for browsing, installing, and managing CLI tools in the VM.
/// Grouped by category with search, install/uninstall buttons, and per-tool
/// "Available to AI" toggles.
struct ToolInstallView: View {
    @EnvironmentObject var vmToolRegistry: VMToolRegistry
    @EnvironmentObject var vmState: VMState

    @State private var searchText = ""
    @State private var customInstallCommand = ""
    @State private var isInstalling = false
    @State private var installOutput = ""
    @State private var selectedCategory: String?

    @Environment(\.dismiss) private var dismiss

    /// All category keys, in display order.
    private let categoryOrder = ["ai", "dev", "lang", "util", "data"]

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            searchBar
            toolList
            Divider()
            customInstallSection
        }
        .frame(minWidth: 560, idealWidth: 640, minHeight: 480, idealHeight: 600)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    // MARK: - Header

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("VM Tool Manager")
                    .font(.headline)
                Text("\(vmToolRegistry.installedTools.count) tools installed")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            if vmToolRegistry.isScanning {
                ProgressView()
                    .controlSize(.small)
                    .padding(.trailing, 4)
                Text("Scanning...")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Button("Scan") {
                Task { await vmToolRegistry.scanInstalledTools() }
            }
            .disabled(vmToolRegistry.isScanning)
            Button("Done") { dismiss() }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - Search

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundColor(.secondary)
            TextField("Search tools...", text: $searchText)
                .textFieldStyle(.plain)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(8)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
        .cornerRadius(6)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    // MARK: - Tool List

    private var toolList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                // Category filter chips
                categoryChips

                ForEach(categoryOrder, id: \.self) { category in
                    let tools = filteredTools(for: category)
                    if !tools.isEmpty {
                        categorySection(category: category, tools: tools)
                    }
                }
            }
            .padding(16)
        }
    }

    private var categoryChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                chipButton(title: "All", isSelected: selectedCategory == nil) {
                    selectedCategory = nil
                }
                ForEach(categoryOrder, id: \.self) { cat in
                    let label = VMCLITool(
                        id: "", binaryName: "", displayName: "", description: "",
                        category: cat, installCommand: "", usageTemplate: "",
                        isAgentUsable: false, installDate: Date()
                    ).categoryLabel
                    chipButton(title: label, isSelected: selectedCategory == cat) {
                        selectedCategory = (selectedCategory == cat) ? nil : cat
                    }
                }
            }
        }
    }

    private func chipButton(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(isSelected ? Color.accentColor : Color(nsColor: .controlBackgroundColor))
                .foregroundColor(isSelected ? .white : .primary)
                .cornerRadius(12)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }

    private func categorySection(category: String, tools: [VMCLITool]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: tools.first?.categoryIcon ?? "shippingbox")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.accentColor)
                Text(tools.first?.categoryLabel ?? category)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.primary)
                Text("(\(tools.count))")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            ForEach(tools) { tool in
                toolCard(tool)
            }
        }
    }

    private func toolCard(_ tool: VMCLITool) -> some View {
        HStack(spacing: 10) {
            // Status indicator
            Circle()
                .fill(tool.isInstalled ? Color.green : Color.gray.opacity(0.3))
                .frame(width: 8, height: 8)

            // Info
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(tool.displayName)
                        .font(.system(size: 12, weight: .medium))
                    Text("(\(tool.binaryName))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                Text(tool.description)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }

            Spacer()

            // AI toggle
            if tool.isInstalled {
                Toggle(isOn: Binding(
                    get: { tool.isAgentUsable },
                    set: { newValue in
                        vmToolRegistry.setAgentUsable(toolID: tool.id, usable: newValue)
                    }
                )) {
                    Text("AI")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundColor(.secondary)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                .frame(width: 60)
            }

            // Install/Uninstall button
            if tool.isInstalled {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.green)
                    .font(.system(size: 14))
            } else {
                Button {
                    Task { await installTool(tool) }
                } label: {
                    Text("Install")
                        .font(.system(size: 10, weight: .medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.accentColor)
                        .foregroundColor(.white)
                        .cornerRadius(4)
                }
                .buttonStyle(.plain)
                .disabled(isInstalling)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor))
        .cornerRadius(6)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.secondary.opacity(0.15), lineWidth: 1)
        )
    }

    // MARK: - Custom Install

    private var customInstallSection: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                TextField("Custom: apk add X / npm i -g X / pip install X", text: $customInstallCommand)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                Button {
                    Task { await runCustomInstall() }
                } label: {
                    if isInstalling {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("Run")
                    }
                }
                .disabled(customInstallCommand.isEmpty || isInstalling)
            }

            if !installOutput.isEmpty {
                ScrollView {
                    Text(installOutput)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 80)
                .background(Color.black.opacity(0.05))
                .cornerRadius(4)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    // MARK: - Filtering

    private func filteredTools(for category: String) -> [VMCLITool] {
        var tools = vmToolRegistry.catalogTools.filter { $0.category == category }

        if let selected = selectedCategory, selected != category {
            return []
        }

        if !searchText.isEmpty {
            let query = searchText.lowercased()
            tools = tools.filter {
                $0.displayName.lowercased().contains(query) ||
                $0.binaryName.lowercased().contains(query) ||
                $0.description.lowercased().contains(query)
            }
        }

        return tools
    }

    // MARK: - Actions

    private func installTool(_ tool: VMCLITool) async {
        guard let bridge = vmState.linuxBridge else { return }
        isInstalling = true
        installOutput = "Installing \(tool.displayName)...\n"

        let result = await bridge.exec(tool.installCommand, timeout: 120)
        installOutput += result.stdout
        if result.exitCode != 0 {
            installOutput += "\nInstall failed (exit \(result.exitCode))"
        } else {
            installOutput += "\nInstall complete."
        }

        await vmToolRegistry.detectNewInstalls(afterCommand: tool.installCommand)
        isInstalling = false
    }

    private func runCustomInstall() async {
        guard let bridge = vmState.linuxBridge else { return }
        let command = customInstallCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return }

        isInstalling = true
        installOutput = "Running: \(command)\n"

        let result = await bridge.exec(command, timeout: 120)
        installOutput += result.stdout
        if result.exitCode != 0 {
            installOutput += "\nCommand failed (exit \(result.exitCode))"
        } else {
            installOutput += "\nDone."
        }

        await vmToolRegistry.detectNewInstalls(afterCommand: command)
        customInstallCommand = ""
        isInstalling = false
    }
}
