import SwiftUI

/// Phase 5 security configuration panel. Surfaces every knob the egress
/// chokepoint stack exposes:
///   - Domain allowlist (add / remove patterns)
///   - Egress logging toggle + retention
///   - Prompt-injection scanner sensitivity
///   - Anomaly alerts toggle
///   - Shortcut to the Network Activity view
struct SecuritySettingsView: View {
    @EnvironmentObject var settingsStore: BiscuitsSettingsStore
    @State private var showEgressLog = false
    @State private var newPattern: String = ""
    @State private var editError: String?

    private let accentGold = Color(hex: "#C89B3C")

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                headerSection
                Divider()
                allowlistSection
                Divider()
                scannerSection
                Divider()
                egressLoggingSection
                Divider()
                quickActionsSection
            }
            .padding(20)
            .frame(maxWidth: 720, alignment: .leading)
        }
        .sheet(isPresented: $showEgressLog) {
            EgressLogView()
                .environmentObject(settingsStore)
        }
    }

    // MARK: - Header

    @ViewBuilder
    private var headerSection: some View {
        HStack(spacing: 10) {
            Image(systemName: "shield.lefthalf.filled")
                .font(.title)
                .foregroundColor(accentGold)
            VStack(alignment: .leading, spacing: 2) {
                Text("Security")
                    .font(.title2.bold())
                Text("Control what the agent can send out and how suspicious content is handled.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }

    // MARK: - Allowlist

    @ViewBuilder
    private var allowlistSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader(
                title: "Domain Allowlist",
                subtitle: settingsStore.settings.domainAllowlist.isEmpty
                    ? "Empty — chokepoint inactive. Add a destination to opt in."
                    : "Active: \(settingsStore.settings.domainAllowlist.count) pattern\(settingsStore.settings.domainAllowlist.count == 1 ? "" : "s")."
            )

            Text("External-write tools (email, HTTP POST, gateway sends) that match one of these patterns skip the confirmation prompt. Unmatched destinations stay gated by the permission matrix.")
                .font(.caption)
                .foregroundColor(.secondary)

            patternSyntaxHelp

            HStack(spacing: 6) {
                TextField("github.com, *.github.com, @company.com", text: $newPattern)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(addPattern)
                Button("Add") { addPattern() }
                    .buttonStyle(.borderedProminent)
                    .disabled(newPattern.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            if let err = editError {
                Text(err).font(.caption).foregroundColor(.red)
            }

            if settingsStore.settings.domainAllowlist.isEmpty {
                Text("No patterns yet.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.top, 4)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(settingsStore.settings.domainAllowlist, id: \.self) { pattern in
                        patternRow(pattern)
                    }
                }
                .padding(.top, 4)
            }
        }
    }

    @ViewBuilder
    private var patternSyntaxHelp: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label("Pattern syntax", systemImage: "info.circle")
                .font(.caption.bold())
                .foregroundColor(.secondary)
            Text("• `github.com` matches github.com and all subdomains").font(.caption).foregroundColor(.secondary)
            Text("• `*.github.com` matches subdomains only").font(.caption).foregroundColor(.secondary)
            Text("• `@company.com` matches email recipients at that domain").font(.caption).foregroundColor(.secondary)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.08)))
    }

    @ViewBuilder
    private func patternRow(_ pattern: String) -> some View {
        HStack {
            Image(systemName: pattern.hasPrefix("@") ? "envelope" : "network")
                .foregroundColor(.secondary)
                .frame(width: 16)
            Text(pattern)
                .font(.system(size: 13, design: .monospaced))
            Spacer()
            Button(action: { removePattern(pattern) }) {
                Image(systemName: "minus.circle.fill")
                    .foregroundColor(.red.opacity(0.7))
            }
            .buttonStyle(.plain)
            .help("Remove")
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.05)))
    }

    // MARK: - Scanner

    @ViewBuilder
    private var scannerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader(
                title: "Prompt-Injection Scanner",
                subtitle: "Scans content the agent reads for instructions that try to hijack it."
            )

            Picker("Sensitivity", selection: sensitivityBinding) {
                ForEach(ScannerSensitivity.allCases, id: \.self) { level in
                    Text(level.displayName).tag(level)
                }
            }
            .pickerStyle(.segmented)

            Text(currentSensitivity.helpText)
                .font(.caption)
                .foregroundColor(.secondary)

            Text("Applies to: files_read, browser_read_page, notes_read, ide_view, terminal_read.")
                .font(.caption2)
                .foregroundColor(.secondary.opacity(0.8))
        }
    }

    private var currentSensitivity: ScannerSensitivity {
        ScannerSensitivity(rawValue: settingsStore.settings.injectionScannerSensitivity) ?? .normal
    }

    private var sensitivityBinding: Binding<ScannerSensitivity> {
        Binding(
            get: { self.currentSensitivity },
            set: { newValue in
                self.settingsStore.settings.injectionScannerSensitivity = newValue.rawValue
                self.settingsStore.save()
            }
        )
    }

    // MARK: - Egress logging

    @ViewBuilder
    private var egressLoggingSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader(
                title: "Network Activity Log",
                subtitle: "Records every outbound request the agent makes."
            )

            Toggle("Enable egress logging", isOn: egressLoggingBinding)
            Toggle("Alert on first contact with new destinations", isOn: anomalyBinding)

            HStack {
                Text("Retention")
                Picker("", selection: retentionBinding) {
                    Text("7 days").tag(7)
                    Text("30 days").tag(30)
                    Text("90 days").tag(90)
                    Text("Forever").tag(0)
                }
                .pickerStyle(.menu)
                .frame(maxWidth: 150)
                Spacer()
            }
        }
    }

    private var egressLoggingBinding: Binding<Bool> {
        Binding(
            get: { self.settingsStore.settings.egressLoggingEnabled },
            set: { self.settingsStore.settings.egressLoggingEnabled = $0; self.settingsStore.save() }
        )
    }

    private var anomalyBinding: Binding<Bool> {
        Binding(
            get: { self.settingsStore.settings.anomalyAlertsEnabled },
            set: { self.settingsStore.settings.anomalyAlertsEnabled = $0; self.settingsStore.save() }
        )
    }

    private var retentionBinding: Binding<Int> {
        Binding(
            get: { self.settingsStore.settings.egressLogRetentionDays },
            set: { self.settingsStore.settings.egressLogRetentionDays = $0; self.settingsStore.save() }
        )
    }

    // MARK: - Quick actions

    @ViewBuilder
    private var quickActionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: { showEgressLog = true }) {
                HStack(spacing: 6) {
                    Image(systemName: "network")
                        .foregroundColor(accentGold)
                        .frame(width: 16)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Open Network Activity")
                            .font(.system(size: 13))
                        Text("Review every request the agent has made")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Shared

    @ViewBuilder
    private func sectionHeader(title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.headline)
            Text(subtitle).font(.caption).foregroundColor(.secondary)
        }
    }

    // MARK: - Mutations

    private func addPattern() {
        let trimmed = newPattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return }
        if settingsStore.settings.domainAllowlist.contains(trimmed) {
            editError = "Already in allowlist"
            return
        }
        if trimmed.contains(" ") || trimmed.contains("/") {
            editError = "Invalid pattern — no spaces or paths"
            return
        }
        // BUG FIX (HIGH): reject overly broad allowlist patterns. A user
        // (or a social-engineering attack telling the user to paste `*` or
        // `*.com`) could otherwise dramatically widen egress with one entry
        // and bypass the confirm-tier gate on every external send.
        if let rejection = rejectOverlyBroadAllowlistPattern(trimmed) {
            editError = rejection
            return
        }
        settingsStore.settings.domainAllowlist.append(trimmed)
        settingsStore.save()
        newPattern = ""
        editError = nil
    }

    /// Reject patterns that match too much of the public DNS namespace at
    /// once. Returns a user-facing error message when the pattern must be
    /// refused, nil when it's specific enough to accept.
    ///
    /// Rules:
    ///   - bare `*`, `.`, and single-character patterns are blanket-broad.
    ///   - `*.com` / `*.co.uk` / `*.org` etc. match every domain under a
    ///     public TLD; require at least two non-wildcard labels.
    ///   - `@example.com` (email recipient pattern) is accepted as-is if
    ///     the right-hand side has two or more labels.
    private func rejectOverlyBroadAllowlistPattern(_ pattern: String) -> String? {
        if pattern == "*" || pattern == "." {
            return "Refused — that pattern matches every domain."
        }
        // Treat `@example.com` as an email-recipient pattern; validate the
        // domain on the right of `@`.
        let domainPart: String
        if let atIdx = pattern.firstIndex(of: "@") {
            domainPart = String(pattern[pattern.index(after: atIdx)...])
            if domainPart.isEmpty {
                return "Refused — email pattern is missing a domain."
            }
        } else {
            domainPart = pattern
        }
        // Strip a leading `*.` wildcard prefix; the remainder must have a dot
        // (i.e. at least one further label) so the pattern is not equivalent
        // to "all .tld".
        let suffix: String = domainPart.hasPrefix("*.")
            ? String(domainPart.dropFirst(2))
            : domainPart
        let labels = suffix.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        if labels.count < 2 {
            return "Refused — pattern must include a registrable domain (e.g. example.com, *.example.com)."
        }
        if labels.contains(where: { $0.isEmpty }) {
            return "Refused — pattern contains an empty label."
        }
        // Single-character patterns (after wildcard / `@` stripping) are too
        // broad to express a real domain.
        if suffix.count <= 1 {
            return "Refused — pattern is too short to identify a domain."
        }
        return nil
    }

    private func removePattern(_ pattern: String) {
        settingsStore.settings.domainAllowlist.removeAll { $0 == pattern }
        settingsStore.save()
    }
}
