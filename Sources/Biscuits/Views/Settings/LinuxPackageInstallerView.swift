import SwiftUI

/// Settings panel that surfaces the in-VM `apk` package manager so users
/// can grow the Alpine guest's toolbox beyond the bundled recommended-set
/// (Decision E, 2026-05-13 LINUX_VM_GAPS.md). Search → install / uninstall
/// hits run inside the VM via `LinuxPackageInstaller`, never on the host.
///
/// Layout-wise the view is intentionally plain — no `TimelineView`, no
/// `Canvas`, no animated text — to stay clear of the SwiftUI anti-patterns
/// catalogued in the project guardrails.
struct LinuxPackageInstallerView: View {
    /// VMState handle. Optional because Settings sheets can mount before
    /// the workspace is adopted and the VM is wired. We surface a
    /// "VM not available" placeholder in that case.
    var vmState: VMState?

    @StateObject private var installer: LinuxPackageInstaller
    @State private var searchQuery: String = ""
    @State private var debouncedQuery: String = ""
    @State private var debounceTask: Task<Void, Never>?

    @State private var searchResults: [String] = []
    @State private var installedPackages: [String] = []

    @State private var isSearching: Bool = false
    @State private var isLoadingInstalled: Bool = false
    @State private var inFlightInstall: Set<String> = []
    @State private var inFlightUninstall: Set<String> = []

    @State private var statusMessage: String?
    @State private var errorMessage: String?

    /// Names whose listed-vs-installed inclusion is determined here so we
    /// don't re-allocate a Set in every row. Updated whenever
    /// `installedPackages` changes.
    @State private var installedSet: Set<String> = []

    /// Brand gold so the panel reads as Settings chrome and not third-party.
    private let gold = Color(hex: "C89B3C")

    /// Max characters we ever render for a package "description" or label.
    /// `apk search -q` returns names only, but if a future refactor pipes
    /// fuller output through, this cap (the project guardrails anti-pattern #5) prevents
    /// a single pathological row from blanking the pane.
    private static let renderCap = 256

    init(vmState: VMState?) {
        self.vmState = vmState
        _installer = StateObject(wrappedValue: LinuxPackageInstaller(vmState: vmState))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            statusBanner
            searchSection
            installedSection
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            installer.updateVMState(vmState)
            Task { await refreshInstalled() }
        }
        .onChange(of: vmStateIsReady) { _ in
            // Boot lifecycle ticked — pull the installed list (or surface
            // the "VM warming up" state) without requiring the user to
            // reopen the panel.
            installer.updateVMState(vmState)
            Task { await refreshInstalled() }
        }
        .onChange(of: searchQuery) { newValue in
            scheduleSearch(for: newValue)
        }
    }

    // MARK: - Pieces

    /// One-line header + brief description. Static; no anti-pattern surface.
    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "shippingbox")
                    .foregroundColor(gold)
                    .frame(width: 16)
                Text("Linux Packages")
                    .font(.headline)
            }
            Text("Install additional Alpine packages into the agent's Linux VM via apk. Commands run inside the VM, not on your Mac.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Surfaces VM-not-ready / status / error in a single banner row.
    @ViewBuilder
    private var statusBanner: some View {
        if !installer.isReady {
            statusRow(
                icon: "hourglass",
                color: .secondary,
                text: vmState == nil
                    ? "Linux VM is not available in this build configuration."
                    : "Linux VM is still warming up. Wait for the boot pill to disappear before installing packages."
            )
        }
        if let msg = errorMessage, !msg.isEmpty {
            statusRow(icon: "exclamationmark.triangle.fill", color: .red, text: cap(msg))
        } else if let msg = statusMessage, !msg.isEmpty {
            statusRow(icon: "checkmark.circle.fill", color: gold, text: cap(msg))
        }
    }

    /// Search field + result rows. The Search button is intentionally
    /// available as a manual trigger in case the user wants to retry
    /// without changing the query.
    @ViewBuilder
    private var searchSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)
                TextField("Search apk packages (e.g. \"htop\", \"bat\", \"jq\")", text: $searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .disableAutocorrection(true)
                Button(action: { Task { await runSearch(debouncedQuery: searchQuery) } }) {
                    if isSearching {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Search")
                    }
                }
                .disabled(!installer.isReady || searchQuery.trimmingCharacters(in: .whitespaces).isEmpty || isSearching)
            }

            if !searchResults.isEmpty {
                ForEach(searchResults, id: \.self) { pkg in
                    packageRow(
                        name: pkg,
                        actionLabel: installedSet.contains(pkg) ? "Installed" : "Install",
                        actionRole: .install,
                        isInstalled: installedSet.contains(pkg),
                        isBusy: inFlightInstall.contains(pkg)
                    )
                }
            } else if !debouncedQuery.isEmpty && !isSearching && installer.isReady {
                Text("No matching packages.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }

    /// Installed-packages list with Uninstall buttons.
    @ViewBuilder
    private var installedSection: some View {
        Divider()
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Installed packages")
                    .font(.subheadline.weight(.semibold))
                if isLoadingInstalled {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                Button(action: { Task { await refreshInstalled() } }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .disabled(!installer.isReady || isLoadingInstalled)
                .help("Refresh installed package list")
            }

            if installedPackages.isEmpty {
                Text(installer.isReady
                     ? "No installed packages reported. (Hit refresh if this looks wrong.)"
                     : "—")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                ForEach(installedPackages, id: \.self) { pkg in
                    packageRow(
                        name: pkg,
                        actionLabel: "Uninstall",
                        actionRole: .uninstall,
                        isInstalled: true,
                        isBusy: inFlightUninstall.contains(pkg)
                    )
                }
            }
        }
    }

    // MARK: - Row + small bits

    private enum PackageAction { case install, uninstall }

    /// A single package row. Used for both search-result rows ("Install")
    /// and installed-list rows ("Uninstall"). The button is a plain Button
    /// — no menus, no contextual UI that could fail to render.
    private func packageRow(
        name: String,
        actionLabel: String,
        actionRole: PackageAction,
        isInstalled: Bool,
        isBusy: Bool
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: isInstalled ? "cube.fill" : "cube")
                .foregroundColor(isInstalled ? gold : .secondary)
                .frame(width: 16)
            Text(cap(name))
                .font(.system(.body, design: .monospaced))
                .lineLimit(1)
            Spacer()
            if isBusy {
                ProgressView().controlSize(.small)
            }
            Button(actionLabel) {
                switch actionRole {
                case .install: Task { await runInstall(name) }
                case .uninstall: Task { await runUninstall(name) }
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!installer.isReady || isBusy || (actionRole == .install && isInstalled))
        }
        .padding(.vertical, 2)
    }

    /// A single status line — icon, colour, capped text. Used by
    /// `statusBanner` so the layout stays a single VStack.
    private func statusRow(icon: String, color: Color, text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: icon)
                .foregroundColor(color)
                .frame(width: 16)
            Text(text)
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Actions

    /// 400ms debounce on the search field. Cancels any in-flight debounce
    /// task before scheduling a new one — typical Swift Concurrency pattern.
    private func scheduleSearch(for value: String) {
        debounceTask?.cancel()
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            debouncedQuery = ""
            searchResults = []
            return
        }
        debounceTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            if Task.isCancelled { return }
            await runSearch(debouncedQuery: trimmed)
        }
    }

    private func runSearch(debouncedQuery query: String) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        debouncedQuery = trimmed
        isSearching = true
        errorMessage = nil
        defer { isSearching = false }
        do {
            let results = try await installer.search(trimmed)
            searchResults = results
            if results.isEmpty {
                statusMessage = nil
            }
        } catch {
            searchResults = []
            errorMessage = error.localizedDescription
        }
    }

    private func runInstall(_ name: String) async {
        guard !inFlightInstall.contains(name) else { return }
        inFlightInstall.insert(name)
        errorMessage = nil
        statusMessage = "Installing \(name)…"
        defer { inFlightInstall.remove(name) }
        do {
            try await installer.install(name)
            statusMessage = "Installed \(name)."
            await refreshInstalled()
        } catch {
            statusMessage = nil
            errorMessage = error.localizedDescription
        }
    }

    private func runUninstall(_ name: String) async {
        guard !inFlightUninstall.contains(name) else { return }
        inFlightUninstall.insert(name)
        errorMessage = nil
        statusMessage = "Removing \(name)…"
        defer { inFlightUninstall.remove(name) }
        do {
            try await installer.uninstall(name)
            statusMessage = "Removed \(name)."
            await refreshInstalled()
        } catch {
            statusMessage = nil
            errorMessage = error.localizedDescription
        }
    }

    private func refreshInstalled() async {
        guard installer.isReady else {
            installedPackages = []
            installedSet = []
            return
        }
        isLoadingInstalled = true
        defer { isLoadingInstalled = false }
        do {
            let list = try await installer.listInstalled()
            installedPackages = list
            installedSet = Set(list)
        } catch {
            // Don't clobber a more interesting in-progress error if one is set.
            if errorMessage == nil {
                errorMessage = "Couldn't load installed packages: \(error.localizedDescription)"
            }
            installedPackages = []
            installedSet = []
        }
    }

    /// the project guardrails anti-pattern #5 guard — cap any rendered string before it
    /// reaches a `Text`. We never trust input lengths here; apk output is
    /// usually short but I'd rather never debug a "pane blanked" report.
    private func cap(_ s: String) -> String {
        if s.count <= Self.renderCap { return s }
        return String(s.prefix(Self.renderCap)) + "…"
    }

    /// Boolean snapshot used as the `.onChange(of:)` key — observing the
    /// derived `installer.isReady` requires a stable, equatable value.
    private var vmStateIsReady: Bool {
        installer.isReady
    }
}
