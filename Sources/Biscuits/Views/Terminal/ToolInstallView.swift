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
    // BUG FIX: hold the in-flight install Task so we can cancel it when the
    // sheet is dismissed mid-install; otherwise the Task keeps running and
    // attempts to write to `installOutput`/`isInstalling` after the view
    // is gone (harmless for value state, but it also keeps the bridge busy
    // and corrupts `vmToolRegistry.scan` ordering).
    @State private var currentInstallTask: Task<Void, Never>? = nil

    @Environment(\.dismiss) private var dismiss

    /// All category keys, in display order.
    private let categoryOrder = ["ai", "dev", "lang", "util", "data"]

    // BUG FIX: cap rendered install output (anti-pattern #5). `npm i -g` and
    // `apk add` can spew tens of MB of progress lines, which would otherwise
    // stall the sheet.
    private let installOutputCap = 32_768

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
        // BUG FIX: cancel any in-flight install Task when the sheet goes
        // away, so we don't keep writing to dead @State or leave the bridge
        // busy with a command whose UI is gone.
        .onDisappear {
            currentInstallTask?.cancel()
            currentInstallTask = nil
        }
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
                    // BUG FIX: stash the Task so onDisappear can cancel it.
                    currentInstallTask?.cancel()
                    currentInstallTask = Task { await installTool(tool) }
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
                    // BUG FIX: stash the Task so onDisappear can cancel it.
                    currentInstallTask?.cancel()
                    currentInstallTask = Task { await runCustomInstall() }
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
                    // BUG FIX: render the capped string, not the raw
                    // `installOutput` (which may be MBs from npm/pip).
                    Text(cappedInstallOutput)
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
        // BUG FIX: early-out BEFORE building the per-category array. The
        // original code allocated and filtered the full catalog only to
        // discard it when the chip was unselected — wasted O(n) per chip
        // on every render.
        if let selected = selectedCategory, selected != category {
            return []
        }

        var tools = vmToolRegistry.catalogTools.filter { $0.category == category }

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

    /// BUG FIX: clamp install output to `installOutputCap` for rendering.
    /// The full text is preserved in `installOutput` so future copy/export
    /// is unaffected.
    private var cappedInstallOutput: String {
        let s = installOutput
        if s.count <= installOutputCap { return s }
        // Show the tail — install errors are at the bottom, which is what
        // the user usually wants to see.
        return "[Truncated — showing last \(installOutputCap) chars]\n"
            + String(s.suffix(installOutputCap))
    }

    // MARK: - Actions

    private func installTool(_ tool: VMCLITool) async {
        guard let bridge = vmState.linuxBridge else { return }
        isInstalling = true
        // BUG FIX: guarantee `isInstalling` clears even if this Task is
        // cancelled mid-flight. Without `defer`, the Run/Install buttons
        // remained disabled forever after a cancel.
        defer { isInstalling = false }
        installOutput = "Installing \(tool.displayName)...\n"

        let result = await bridge.exec(tool.installCommand, timeout: 120)
        // BUG FIX: if cancelled while bridge.exec was running, drop the
        // stale result instead of writing into a dismissed view.
        if Task.isCancelled { return }
        installOutput += result.stdout
        if result.exitCode != 0 {
            // BUG FIX (MEDIUM): a non-zero exit with empty stdout used to
            // leave the user with no diagnostic at all — `bridge.exec`
            // merges stderr into stdout via `2>&1` so the install_output
            // SHOULD have the diagnostic, but `apk` / `pip` / `npm` can
            // exit non-zero before producing any output (DNS failure,
            // missing toolchain, sandbox-denied write). Tell the user what
            // command was run and suggest the manual fallback so they
            // aren't stuck guessing.
            if result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                installOutput += "\n(No output — installer aborted before printing diagnostics.)"
                installOutput += "\nCommand attempted: \(tool.installCommand)"
            }
            installOutput += "\nInstall failed (exit \(result.exitCode))"
        } else {
            installOutput += "\nInstall complete."
        }

        if Task.isCancelled { return }
        await vmToolRegistry.detectNewInstalls(afterCommand: tool.installCommand)
    }

    private func runCustomInstall() async {
        guard let bridge = vmState.linuxBridge else { return }
        let command = customInstallCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return }

        isInstalling = true
        // BUG FIX: same defer pattern as installTool — see comment above.
        defer { isInstalling = false }
        installOutput = "Running: \(command)\n"

        let result = await bridge.exec(command, timeout: 120)
        if Task.isCancelled { return }
        installOutput += result.stdout
        if result.exitCode != 0 {
            // BUG FIX (MEDIUM): same empty-stdout-on-failure case as
            // installTool — surface the attempted command so the user
            // can retry by hand from the system terminal.
            if result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                installOutput += "\n(No output — command aborted before printing diagnostics.)"
                installOutput += "\nCommand attempted: \(command)"
            }
            installOutput += "\nCommand failed (exit \(result.exitCode))"
        } else {
            installOutput += "\nDone."
        }

        if Task.isCancelled { return }
        await vmToolRegistry.detectNewInstalls(afterCommand: command)
        customInstallCommand = ""
    }
}
