import SwiftUI
#if canImport(AppKit)
import AppKit
#endif

struct SettingsView: View {
    @EnvironmentObject var settingsStore: BiscuitsSettingsStore
    @Environment(\.dismiss) private var dismiss

    var healthCheck: HealthCheckService?
    var eventStore: AgentEventStore?
    var vmState: VMState?
    var localServer: LocalServer?
    var pairingManager: DevicePairingManager?
    var chatPlatformGateway: ChatPlatformGateway?
    var emailProvider: EmailToolProvider?
    var oauthManager: OAuthManager?
    var customToolManager: CustomToolManager?
    var workspaceOrganizer: WorkspaceOrganizer?
    var workspaceFolderManager: WorkspaceFolderManager?
    /// Optional reference to the live tool result cache so the diagnostics
    /// section can show hit/miss counters and the user can clear it.
    var toolResultCache: ToolResultCache?
    var hostControlService: HostControlService?
    /// Optional handle to the live assistant service. When set, the Diagnostics
    /// section exposes the agent eval harness UI (`EvalsView`).
    var assistantService: AssistantService?
    /// Optional handle to the training data miner (Task 19). When set, the
    /// settings panel surfaces the opt-in toggle, example counters, and the
    /// Export / Delete-all controls.
    var trainingDataMiner: TrainingDataMiner?
    /// Optional handle to the cost governor. When set, the Diagnostics section
    /// exposes the budget dashboard sheet so users can configure caps and
    /// inspect month-to-date spend.
    var costGovernor: CostGovernor?
    /// Optional handle to the chat view-model. The budget dashboard uses it
    /// to look up conversation titles by id.
    var chatVM: ChatViewModel?
    /// Optional handle to the in-flight self-learn tool drafts store
    /// (Killer Feature 1, Phase F). nil until a workspace is adopted —
    /// the Tools tab renders a placeholder in that case.
    var toolDraftStore: ToolDraftStore?
    /// Optional handle to the self-learn tool dispatcher (Killer Feature 1,
    /// Phase F). Drives the Install / Discard / Uninstall actions in the
    /// SelfLearnDraftsView. nil until a workspace is adopted.
    var selfLearnTool: SelfLearnTool?
    /// Optional handle to the workspace credentials lock (Killer Feature 1,
    /// Phase F). Used by the SelfLearnDraftsView for "Show in Finder" path
    /// computation. nil until a workspace is adopted.
    var credentialsLock: CredentialsLock?

    @StateObject private var modelDiscovery = ModelDiscoveryService()
    @State private var selectedTab: SettingsTab = .general
    @State private var searchText = ""
    @State private var showProviderTest = false
    @State private var showToolAudit = false
    @State private var showVMReadiness = false
    @State private var showHealthCheck = false
    @State private var showPlatformGateway = false
    @State private var showEvals = false
    @State private var showBudgetDashboard = false
    @State private var showEgressLog = false
    @State private var showSecuritySettings = false

    enum SettingsTab: String, CaseIterable, Identifiable {
        case general = "General"
        case model = "Model"
        case tools = "Tools"
        case diagnostics = "Diagnostics"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .general: return "gearshape"
            case .model: return "cpu"
            case .tools: return "wrench.and.screwdriver"
            case .diagnostics: return "stethoscope"
            }
        }
    }

    // Tool result cache stats — refreshed on appear and when the user clears it.
    @State private var cacheStats: ToolResultCache.Stats?
    @State private var cacheClearMessage: String?

    // Workspace organize state
    @State private var workspaceOrganizeBusy = false
    @State private var workspaceOrganizeMessage: String?

    // OAuth state
    @State private var oauthInProgress = false
    @State private var oauthError: String?

    // Agent Soul & Memories state
    @State private var soulText: String = ""
    @State private var memoriesText: String = ""
    @State private var profileLoaded: Bool = false
    @State private var soulLastSaved: Date?
    @State private var memoriesLastSaved: Date?
    @State private var profileStatusMessage: String?

    // Email account state
    @State private var emailSelectedProvider: EmailProviderPreset = .gmail
    @State private var emailAddress: String = ""
    @State private var emailPassword: String = ""
    @State private var emailCustomIMAPHost: String = ""
    @State private var emailCustomSMTPHost: String = ""
    @State private var emailConnecting = false
    @State private var emailStatusMessage: String?

    // BUG FIX: debounce settings search so we don't whip selectedTab around on
    // every keystroke (the project guardrails anti-pattern #4 family — high-rate signal
    // driving big-view invalidation).
    @State private var searchDebounceTask: Task<Void, Never>?

    private let accentGold = Color(hex: "#C89B3C")

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text("Settings")
                    .font(.title2.bold())
                Spacer()
                Button("Done") { settingsStore.save(); dismiss() }
                    .buttonStyle(.borderedProminent)
                    .tint(accentGold)
            }
            .padding()

            // Search
            TextField("Search settings...", text: $searchText)
                .textFieldStyle(.roundedBorder)
                .padding(.horizontal)
                .padding(.bottom, 6)
                .onChange(of: searchText) { newValue in
                    // BUG FIX: debounce tab-switch so typing doesn't yank the
                    // selectedTab across the tree on every keystroke.
                    searchDebounceTask?.cancel()
                    searchDebounceTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 200_000_000)
                        guard !Task.isCancelled else { return }
                        if let firstMatch = SettingsSearchHelper.search(query: newValue).first,
                           let tab = SettingsTab(rawValue: firstMatch.tab) {
                            selectedTab = tab
                        }
                    }
                }

            // Search results overlay
            if !searchText.trimmingCharacters(in: .whitespaces).isEmpty {
                let results = SettingsSearchHelper.search(query: searchText)
                if !results.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(results.enumerated()), id: \.offset) { _, entry in
                            Button {
                                if let tab = SettingsTab(rawValue: entry.tab) {
                                    selectedTab = tab
                                }
                                searchText = ""
                            } label: {
                                HStack(spacing: 8) {
                                    Text(entry.label)
                                        .font(.system(size: 12, weight: .medium))
                                    Spacer()
                                    Text("\(entry.tab) > \(entry.section)")
                                        .font(.system(size: 10))
                                        .foregroundColor(.secondary)
                                }
                                .padding(.vertical, 4)
                                .padding(.horizontal, 12)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.2)))
                    .padding(.horizontal)
                    .padding(.bottom, 4)
                }
            }

            // Tab bar
            HStack(spacing: 0) {
                ForEach(SettingsTab.allCases) { tab in
                    Button(action: { selectedTab = tab }) {
                        VStack(spacing: 4) {
                            Image(systemName: tab.icon)
                                .font(.system(size: 14))
                            Text(tab.rawValue)
                                .font(.system(size: 11, weight: .medium))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(selectedTab == tab ? accentGold.opacity(0.15) : Color.clear)
                        .foregroundColor(selectedTab == tab ? accentGold : .secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    switch selectedTab {
                    case .general:
                        generalTabContent
                    case .model:
                        modelTabContent
                    case .tools:
                        toolsTabContent
                    case .diagnostics:
                        diagnosticsTabContent
                    }
                }
                .padding()
            }
        }
        .onOpenURL { url in
            if url.scheme == "biscuits-app", url.host == "oauth" {
                Task { await handleOAuthCallback(url: url) }
            }
        }
    }

    // MARK: - Tab: Model

    @ViewBuilder
    private var modelTabContent: some View {
        settingsSection("AI Provider") {
                        Picker("Provider", selection: $settingsStore.settings.modelProvider) {
                            ForEach(ModelProvider.allCases, id: \.id) { provider in
                                HStack {
                                    Image(systemName: provider.systemImage)
                                    Text(provider.title)
                                }
                                .tag(provider)
                            }
                        }
                        .labelsHidden()
                        .onChange(of: settingsStore.settings.modelProvider) { newProvider in
                            // Auto-select appropriate auth method when provider changes
                            if newProvider.supportsOAuth {
                                // Keep current choice if valid, otherwise default to apiKey
                                if settingsStore.settings.authMethod == .none {
                                    settingsStore.settings.authMethod = .apiKey
                                }
                            } else if newProvider.isLocal {
                                settingsStore.settings.authMethod = .none
                            } else if newProvider.requiresAPIKey {
                                settingsStore.settings.authMethod = .apiKey
                            }
                        }

                        // Auth method picker for providers that support both OAuth and API key
                        if settingsStore.settings.modelProvider.supportsOAuth {
                            Picker("Authentication", selection: $settingsStore.settings.authMethod) {
                                Text("API Key").tag(AuthMethod.apiKey)
                                Text("OAuth Login").tag(AuthMethod.oauth)
                            }
                            .pickerStyle(.segmented)
                        }

                        // API key field — shown for any provider that needs a key or supports API key auth
                        if settingsStore.settings.authMethod == .apiKey &&
                           (settingsStore.settings.modelProvider.requiresAPIKey || settingsStore.settings.modelProvider.supportsOAuth) {
                            SecureField(
                                settingsStore.settings.modelProvider.apiKeyPlaceholder.isEmpty
                                    ? "API Key"
                                    : settingsStore.settings.modelProvider.apiKeyPlaceholder,
                                text: $settingsStore.settings.apiKey
                            )
                            .textFieldStyle(.roundedBorder)
                        }

                        // OAuth login for providers using OAuth
                        if settingsStore.settings.authMethod == .oauth && settingsStore.settings.modelProvider.supportsOAuth {
                            oauthLoginSection
                        }

                        ModelPickerView(
                            discoveryService: modelDiscovery,
                            modelName: $settingsStore.settings.modelName,
                            provider: settingsStore.settings.modelProvider,
                            baseURL: settingsStore.settings.resolvedBaseURL
                        )

                        if settingsStore.settings.modelProvider != .none {
                            TextField("Base URL", text: $settingsStore.settings.apiBaseURL)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))
                        }

                        if settingsStore.settings.modelProvider != .none {
                            VStack(alignment: .leading, spacing: 4) {
                                TextField(
                                    "Fallback model (empty = no fallback)",
                                    text: $settingsStore.settings.fallbackModelName
                                )
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))
                                Text("When the primary model fails (timeout, API error, rate limit), the agent retries with this model on the same provider. Leave empty to disable.")
                                    .font(.system(size: 10))
                                    .foregroundColor(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }

                        // Provider test button
                        if settingsStore.settings.modelProvider != .none, let hc = healthCheck {
                            Button(action: { showProviderTest = true }) {
                                HStack(spacing: 6) {
                                    Image(systemName: "stethoscope")
                                    Text("Test Provider")
                                }
                            }
                            .buttonStyle(.bordered)
                            .sheet(isPresented: $showProviderTest) {
                                ProviderTestView(healthCheck: hc)
                            }
                        }
                    }
    }

    // MARK: - Tab: General

    @ViewBuilder
    private var generalTabContent: some View {
                    settingsSection("Appearance") {
                        Picker("Mode", selection: $settingsStore.settings.appearanceMode) {
                            ForEach(AppearanceMode.allCases, id: \.id) { mode in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(mode.title)
                                    Text(mode.description)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                .tag(mode)
                            }
                        }
                        .pickerStyle(.radioGroup)

                        Divider()

                        Toggle("Animated golden orb wallpaper",
                               isOn: $settingsStore.settings.enableAmbientWallpaper)
                        Text("Disabled automatically when 'Reduce Motion' is on.")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    settingsSection("Assistant") {
                        TextField("Name", text: $settingsStore.settings.assistantName)
                            .textFieldStyle(.roundedBorder)

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Special Instructions")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            TextEditor(text: $settingsStore.settings.specialInstructions)
                                .font(.system(size: 12))
                                .frame(height: 80)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .stroke(Color.secondary.opacity(0.2))
                                )
                        }
                    }

                    // Automation
                    settingsSection("Automation") {
                        Picker("Mode", selection: $settingsStore.settings.automationMode) {
                            ForEach(AutomationMode.allCases, id: \.id) { mode in
                                VStack(alignment: .leading) {
                                    Text(mode.title)
                                }
                                .tag(mode)
                            }
                        }
                        .pickerStyle(.radioGroup)

                        Divider()

                        Toggle("Workspace Freedom (recommended)",
                               isOn: $settingsStore.settings.agentWorkspaceFreedomMode)
                        Text("Let the agent edit, run, and create freely inside its workspace folder. The seatbelt sandbox keeps every action contained — host files, the credentials vault, and external sends still require explicit approval.")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        Divider()

                        Toggle("Enable Fast Mode (parallel sub-agent teams)",
                               isOn: $settingsStore.settings.fastModeEnabled)
                        if settingsStore.settings.fastModeEnabled {
                            Stepper("Default team size: \(settingsStore.settings.fastModeDefaultTeamSize)",
                                    value: $settingsStore.settings.fastModeDefaultTeamSize,
                                    in: 1...5)
                            Text("Agents fan out into parallel teams for complex tasks. Each team member's tool calls still flow through the permission matrix.")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    // Self-Critique
                    settingsSection("Self-Critique") {
                        Picker("Mode", selection: $settingsStore.settings.selfCritiqueMode) {
                            ForEach(SelfCritiqueMode.allCases, id: \.id) { mode in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(mode.title)
                                    Text(mode.description)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                .tag(mode)
                            }
                        }
                        .pickerStyle(.radioGroup)

                        Stepper(
                            "Max refinement iterations: \(settingsStore.settings.maxCritiqueIterations)",
                            value: $settingsStore.settings.maxCritiqueIterations,
                            in: 0...5
                        )

                        HStack {
                            Text("Pass threshold")
                            Slider(
                                value: $settingsStore.settings.critiquePassThreshold,
                                in: 0...10,
                                step: 0.5
                            )
                            Text(String(format: "%.1f", settingsStore.settings.critiquePassThreshold))
                                .font(.system(size: 11, design: .monospaced))
                                .frame(width: 30, alignment: .trailing)
                                .foregroundColor(.secondary)
                        }

                        Divider()

                        Text("Verification Gate")
                            .font(.system(size: 13, weight: .semibold))
                        Picker("Verification", selection: $settingsStore.settings.verificationStrictness) {
                            ForEach(VerificationStrictness.allCases, id: \.id) { strictness in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(strictness.title)
                                    Text(strictness.description)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                .tag(strictness)
                            }
                        }
                        .pickerStyle(.radioGroup)
                        .labelsHidden()

                        Stepper(
                            "Max verification reminders: \(settingsStore.settings.maxVerificationReminders)",
                            value: $settingsStore.settings.maxVerificationReminders,
                            in: 0...6
                        )
                    }

                    // Independence — bias for `UncertaintyCalibrator`
                    independenceSection

                    // Phase 2 (Agent Auto): allowlists + caps. Surfaces the
                    // settings the first-use sheet promises ("Settings →
                    // Autonomy"). Read-only allowlist display for now —
                    // editing the lists is intentionally surfaced via the
                    // typed flow (per-domain approve-once-and-add) so we
                    // don't ship a free-form text input that fails closed
                    // semantics.
                    agentAutoSettingsSection

                    // Grounding (anti-hallucination)
                    settingsSection("Grounding (anti-hallucination)") {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("After each reply, extracts factual claims (file paths, line numbers, command outputs, URLs) and verifies them against the VM and recent tool calls.")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Picker("Mode", selection: $settingsStore.settings.groundingMode) {
                                ForEach(GroundingMode.allCases) { mode in
                                    Text(mode.displayName).tag(mode)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            Text(settingsStore.settings.groundingMode.helpText)
                                .font(.system(size: 10))
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    // Context Compaction
                    settingsSection("Context Compaction") {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("How aggressively the agent summarizes old turns when approaching the token budget. Trade-off between context freshness and token cost.")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Picker("Mode", selection: $settingsStore.settings.compactionMode) {
                                ForEach(CompactionMode.allCases) { mode in
                                    Text(mode.displayName).tag(mode)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            Text(settingsStore.settings.compactionMode.helpText)
                                .font(.system(size: 10))
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)

                            if settingsStore.settings.compactionMode != .off {
                                HStack {
                                    Text("Trigger threshold")
                                    Slider(
                                        value: $settingsStore.settings.compactionThreshold,
                                        in: 0.3...0.95,
                                        step: 0.05
                                    )
                                    Text(String(format: "%.0f%%", settingsStore.settings.compactionThreshold * 100))
                                        .font(.system(size: 11, design: .monospaced))
                                        .frame(width: 40, alignment: .trailing)
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                    }

                    // Speech (Whisper STT)
                    settingsSection("Speech-to-Text (Whisper)") {
                        Picker("Model", selection: $settingsStore.settings.whisperModel) {
                            Text("Small (default, ~244MB)").tag("small")
                            Text("Base (faster, ~74MB)").tag("base")
                            Text("Tiny (fastest, ~39MB)").tag("tiny")
                        }
                        Picker("Language", selection: $settingsStore.settings.whisperLanguage) {
                            Text("Auto-detect").tag("")
                            Text("English").tag("en")
                            Text("Chinese").tag("zh")
                        }
                        Text("Larger models are more accurate but slower. Restart required after changing model.")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    // Privacy & Integrations
                    settingsSection("Privacy & Integrations") {
                        Toggle("Enable calendar access (reads upcoming events on request)",
                               isOn: $settingsStore.settings.calendarEnabled)
                        Toggle("Sync Mac clipboard with VM clipboard",
                               isOn: $settingsStore.settings.clipboardSyncEnabled)
                        Toggle("Enable Agent Network (send messages/files to peers)",
                               isOn: $settingsStore.settings.agentNetworkEnabled)
                        Toggle("Collect training data from high-scoring turns",
                               isOn: $settingsStore.settings.collectTrainingData)

                        Divider()

                        Toggle("Legacy: share API key with VM environment",
                               isOn: $settingsStore.settings.shareAPIKeyWithVM)
                        Text("Not needed for the Claude Code tab or delegate. When on, exports ANTHROPIC_API_KEY into the VM's ~/.bashrc for every command in that environment. Off by default for security.")
                            .font(.system(size: 10))
                            .foregroundColor(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
    }

    // MARK: - Tab: Tools

    @ViewBuilder
    private var toolsTabContent: some View {
                    settingsSection("Enabled Apps") {
                        ForEach(VMAppRegistry.builtInApps) { app in
                            Toggle(isOn: appToggleBinding(app.id)) {
                                HStack(spacing: 6) {
                                    Image(systemName: app.systemImage)
                                        .foregroundColor(Color(hex: app.colorHex))
                                        .frame(width: 16)
                                    Text(app.name)
                                }
                            }
                        }
                    }

                    // Custom Tools (user-installed HTTP tools)
                    if let ctm = customToolManager {
                        settingsSection("Custom Tools") {
                            CustomToolsView(manager: ctm)
                        }
                    }

                    // Self-Learn Drafts (Killer Feature 1, Phase F)
                    // Lives next to "Custom Tools" because it's the agent-
                    // driven counterpart of the user-driven panel above —
                    // same target on disk (`<workspace>/.biscuits/v2/CustomTools/`),
                    // different authoring origin.
                    settingsSection("Self-Learn Drafts") {
                        if let dStore = toolDraftStore,
                           let slt = selfLearnTool,
                           let lock = credentialsLock,
                           let ctm = customToolManager {
                            SelfLearnDraftsView(
                                draftStore: dStore,
                                customToolManager: ctm,
                                selfLearnTool: slt,
                                credentialsLock: lock
                            )
                        } else {
                            SelfLearnDraftsPlaceholder()
                        }
                    }

                    // Host Control (native macOS bridge)
                    if let host = hostControlService {
                        settingsSection("Host Control (Native macOS)") {
                            HostControlSettingsView(service: host)
                        }
                    }

                    // Agent Soul & Memories
                    agentProfileSection

                    // Email Account
                    emailAccountSection

                    // Local Network Access
                    if let server = localServer, let pairing = pairingManager {
                        settingsSection("Local Network Access") {
                            Toggle("Enable local server", isOn: localServerToggle(server: server))

                            if server.isRunning {
                                VStack(alignment: .leading, spacing: 8) {
                                    // Connection URL
                                    HStack {
                                        Text("URL:")
                                            .font(.system(size: 12))
                                            .foregroundColor(.secondary)
                                        Text(server.connectionURL)
                                            .font(.system(size: 13, design: .monospaced))
                                            .foregroundColor(accentGold)
                                            .textSelection(.enabled)
                                    }

                                    // PIN display
                                    HStack {
                                        Text("PIN:")
                                            .font(.system(size: 12))
                                            .foregroundColor(.secondary)
                                        Text(pairing.currentPIN)
                                            .font(.system(size: 24, weight: .bold, design: .monospaced))
                                            .foregroundColor(accentGold)
                                            .tracking(4)
                                        Spacer()
                                        Button(action: { pairing.regeneratePIN() }) {
                                            Image(systemName: "arrow.clockwise")
                                                .font(.caption)
                                        }
                                        .buttonStyle(.plain)
                                        .help("Generate new PIN")
                                    }

                                    // Cert fingerprint — the user reads this on their phone's pairing screen and verifies it matches.
                                    if let fingerprint = server.certFingerprint, !fingerprint.isEmpty {
                                        Divider()
                                            .padding(.vertical, 2)
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text("Cert fingerprint (SHA-256)")
                                                .font(.system(size: 11, weight: .medium))
                                                .foregroundColor(.secondary)
                                            Text(fingerprint)
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundColor(.secondary)
                                                .textSelection(.enabled)
                                                .fixedSize(horizontal: false, vertical: true)
                                            Text("Verify this matches the fingerprint shown on your phone before entering the PIN.")
                                                .font(.system(size: 10))
                                                .foregroundColor(.secondary)
                                        }
                                    }

                                    Text("Open the URL on your phone (same WiFi) and enter the PIN. The connection is TLS-encrypted; your phone will warn about the self-signed certificate the first time \u{2014} verify the fingerprint above and proceed.")
                                        .font(.system(size: 11))
                                        .foregroundColor(.secondary)
                                }
                                .padding(10)
                                .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))

                                // Paired devices
                                if !pairing.pairedDevices.isEmpty {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("Paired Devices")
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundColor(.secondary)

                                        ForEach(pairing.pairedDevices) { device in
                                            HStack {
                                                Image(systemName: "iphone")
                                                    .font(.system(size: 11))
                                                    .foregroundColor(accentGold)
                                                Text(device.name)
                                                    .font(.system(size: 12))
                                                Spacer()
                                                Text(device.lastSeen, style: .relative)
                                                    .font(.system(size: 10))
                                                    .foregroundColor(.secondary)
                                                Button(action: { pairing.unpair(deviceID: device.id) }) {
                                                    Image(systemName: "xmark.circle")
                                                        .font(.system(size: 11))
                                                        .foregroundColor(.red.opacity(0.7))
                                                }
                                                .buttonStyle(.plain)
                                                .help("Unpair")
                                            }
                                            .padding(.vertical, 2)
                                        }
                                    }
                                }
                            }
                        }
                    }

                    // Workspace organization (FEATURE 3)
                    settingsSection("Workspace") {
                        Toggle(isOn: $settingsStore.settings.autoSaveChatsEnabled) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("Auto-save chat history")
                                    .font(.system(size: 13))
                                Text("Writes each conversation to \(settingsStore.settings.workspaceRoot)/Chats as Markdown")
                                    .font(.system(size: 11))
                                    .foregroundColor(.secondary)
                            }
                        }
                        .toggleStyle(.switch)
                        .tint(accentGold)

                        Toggle(isOn: $settingsStore.settings.autoOrganizeEnabled) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("Auto-organize new files")
                                    .font(.system(size: 13))
                                Text("Route charts, code, images into the right workspace folder as the agent writes them")
                                    .font(.system(size: 11))
                                    .foregroundColor(.secondary)
                            }
                        }
                        .toggleStyle(.switch)
                        .tint(accentGold)

                        HStack(spacing: 8) {
                            Text("Workspace root")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                            TextField("/root/Workspace", text: $settingsStore.settings.workspaceRoot)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))
                        }

                        Divider().padding(.vertical, 4)

                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("Organize loose files now")
                                    .font(.system(size: 13))
                                Text("Moves files in /root/ into the right category folder")
                                    .font(.system(size: 11))
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Button {
                                runOrganizeNow()
                            } label: {
                                if workspaceOrganizeBusy {
                                    ProgressView().scaleEffect(0.5)
                                } else {
                                    Text("Organize now")
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(workspaceOrganizeBusy || workspaceOrganizer == nil)
                        }
                        if let msg = workspaceOrganizeMessage {
                            Text(msg)
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    // Workspace Folders (git-like branching)
                    WorkspaceFolderSettingsView(folderManager: workspaceFolderManager)

                    // Linux Packages (Phase 4b — Decision E, 2026-05-13 locked decisions).
                    // In-app installer UI that calls `apk add` / `apk del` INSIDE the
                    // Alpine VM via the serial console, so users can grow the agent's
                    // toolbox beyond the bundled recommended-set without dropping to
                    // a terminal.
                    settingsSection("Linux Packages") {
                        LinuxPackageInstallerView(vmState: vmState)
                    }

                    // Multi-Platform Chat
                    settingsSection("Chat Platforms") {
                        if let gw = chatPlatformGateway {
                            Button(action: { showPlatformGateway = true }) {
                                HStack(spacing: 6) {
                                    Image(systemName: "bubble.left.and.bubble.right")
                                        .foregroundColor(accentGold)
                                        .frame(width: 16)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text("Platform Gateway")
                                            .font(.system(size: 13))
                                        Text("Connect Telegram, Discord, Slack, WhatsApp")
                                            .font(.system(size: 11))
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    if settingsStore.settings.platformGateway.isEnabled {
                                        let connectedCount = gw.adapterStatuses.values.filter { $0 == .connected }.count
                                        Text("\(connectedCount) connected")
                                            .font(.system(size: 9, weight: .medium))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 2)
                                            .background(Capsule().fill(connectedCount > 0 ? Color.green.opacity(0.2) : Color.secondary.opacity(0.2)))
                                            .foregroundColor(connectedCount > 0 ? .green : .secondary)
                                    }
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                            .sheet(isPresented: $showPlatformGateway) {
                                GatewaySettingsView(gateway: gw)
                                    .environmentObject(settingsStore)
                            }
                        }
                    }

                    // Training data miner (Task 19) — opt-in fine-tuning
                    // dataset collector. Section is only rendered when the
                    // miner is wired in by AppCoordinator so test/preview
                    // contexts can still build the SettingsView.
                    if let miner = trainingDataMiner {
                        TrainingDataView(miner: miner)
                    }
    }

    // MARK: - Tab: Diagnostics

    @ViewBuilder
    private var diagnosticsTabContent: some View {
                    settingsSection("Diagnostics") {
                        // Health Check
                        if let hc = healthCheck {
                            Button(action: { showHealthCheck = true }) {
                                HStack(spacing: 6) {
                                    Image(systemName: "heart.text.square")
                                        .foregroundColor(accentGold)
                                        .frame(width: 16)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text("System Health Check")
                                            .font(.system(size: 13))
                                        Text("Check provider, VM, storage, and permissions")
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
                            .sheet(isPresented: $showHealthCheck) {
                                HealthCheckView(healthCheck: hc)
                                    .environmentObject(settingsStore)
                            }
                        }

                        // Tool Audit
                        if let es = eventStore {
                            Button(action: { showToolAudit = true }) {
                                HStack(spacing: 6) {
                                    Image(systemName: "list.bullet.clipboard")
                                        .foregroundColor(accentGold)
                                        .frame(width: 16)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text("Tool Audit Log")
                                            .font(.system(size: 13))
                                        Text("View tool call history, errors, and timing")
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
                            .sheet(isPresented: $showToolAudit) {
                                ToolAuditPanelView(eventStore: es, chatVM: chatVM)
                            }
                        }

                        // Network Activity (Phase 4 egress log)
                        Button(action: { showEgressLog = true }) {
                            HStack(spacing: 6) {
                                Image(systemName: "network")
                                    .foregroundColor(accentGold)
                                    .frame(width: 16)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("Network Activity")
                                        .font(.system(size: 13))
                                    Text("Every outbound request the agent made")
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
                        .sheet(isPresented: $showEgressLog) {
                            EgressLogView()
                                .environmentObject(settingsStore)
                        }

                        // Security Settings (Phase 5)
                        Button(action: { showSecuritySettings = true }) {
                            HStack(spacing: 6) {
                                Image(systemName: "shield.lefthalf.filled")
                                    .foregroundColor(accentGold)
                                    .frame(width: 16)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("Security")
                                        .font(.system(size: 13))
                                    Text("Allowlist, injection scanner, egress retention")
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
                        .sheet(isPresented: $showSecuritySettings) {
                            SecuritySettingsView()
                                .environmentObject(settingsStore)
                                .frame(minWidth: 640, minHeight: 600)
                        }

                        // Tool Result Cache stats
                        if toolResultCache != nil {
                            toolResultCacheRow
                        }

                        // AgentOS — new-style readiness + reset dashboard.
                        // Replaces the legacy "VM Readiness" button which
                        // pointed at a Linux-VM-era view. AgentOS has no
                        // VM, so the new view surfaces what actually matters:
                        // root directory, sandbox profile, reveal in Finder.
                        if let vm = vmState {
                            Button(action: { showVMReadiness = true }) {
                                HStack(spacing: 6) {
                                    Image(systemName: "cpu.fill")
                                        .foregroundColor(accentGold)
                                        .frame(width: 16)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text("Agent")
                                            .font(.system(size: 13))
                                        Text("Status, storage, sandbox, reset")
                                            .font(.system(size: 11))
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    vmStatusBadge
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                            .sheet(isPresented: $showVMReadiness) {
                                AgentOSHealthView()
                                    .environmentObject(vm)
                                    .frame(minWidth: 560, minHeight: 460)
                            }
                        }

                        // Agent Evals
                        if let svc = assistantService {
                            Button(action: { showEvals = true }) {
                                HStack(spacing: 6) {
                                    Image(systemName: "checkmark.seal")
                                        .foregroundColor(accentGold)
                                        .frame(width: 16)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text("Agent Evals")
                                            .font(.system(size: 13))
                                        Text("Run the behavior eval suite against the live agent")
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
                            .sheet(isPresented: $showEvals) {
                                EvalsView(assistantService: svc)
                                    .environmentObject(settingsStore)
                            }
                        }

                        // Budget Dashboard — month-to-date spend, caps editor,
                        // pricing table refresh. Shown whenever the cost
                        // governor is wired (always at runtime; only nil in
                        // tests / sub-agents).
                        if let governor = costGovernor {
                            Button(action: { showBudgetDashboard = true }) {
                                HStack(spacing: 6) {
                                    Image(systemName: "dollarsign.circle")
                                        .foregroundColor(accentGold)
                                        .frame(width: 16)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text("Budget & Cost")
                                            .font(.system(size: 13))
                                        Text("Set caps, view month-to-date spend, refresh pricing")
                                            .font(.system(size: 11))
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    Text(governor.costThisMonth.biscuitsCostString)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(.secondary)
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                            .sheet(isPresented: $showBudgetDashboard) {
                                NavigationStack {
                                    BudgetDashboardView(
                                        costGovernor: governor,
                                        settingsStore: settingsStore,
                                        chatVM: chatVM
                                    )
                                }
                            }
                        }
                    }

                    // Crash Logs
                    settingsSection("Crash Logs") {
                        if let log = CrashHandler.recentCrashLog() {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("A crash was recorded:")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundColor(.red)
                                ScrollView {
                                    // BUG FIX (anti-pattern #5): cap crash log
                                    // text. ScrollView height-clips but TextKit
                                    // still measures the whole string and stalls
                                    // for multi-MB logs. Full log still copies.
                                    Text(Self.capForRender(log))
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundColor(.secondary)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .frame(maxHeight: 200)
                                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .controlBackgroundColor)))

                                HStack {
                                    Button("Copy to Clipboard") {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(log, forType: .string)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)

                                    Button("Clear Crash Logs") {
                                        CrashHandler.clearCrashLogs()
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .foregroundColor(.red)
                                }
                            }
                        } else {
                            Text("No crash logs recorded.")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                        }
                    }
    }

    // MARK: - OAuth Login Section

    @ViewBuilder
    private var oauthLoginSection: some View {
        // Google requires a client ID
        if settingsStore.settings.modelProvider == .google {
            VStack(alignment: .leading, spacing: 4) {
                Text("Google Cloud OAuth Client ID")
                    .font(.caption)
                    .foregroundColor(.secondary)
                TextField("Your OAuth Client ID", text: $settingsStore.settings.googleClientID)
                    .textFieldStyle(.roundedBorder)
            }
        }

        if let oauth = oauthManager, isOAuthLoggedIn {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.green)
                Text("Logged in to \(settingsStore.settings.modelProvider.title)")
                    .font(.system(size: 13))
                    .foregroundColor(.green)
                Spacer()
                Button("Log Out") {
                    if let op = settingsStore.settings.modelProvider.oauthProvider {
                        oauth.logout(provider: op)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        } else if oauthInProgress {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Waiting for browser login...")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                Spacer()
                Button("Cancel") { cancelOAuthLogin() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Button(action: startOAuthLogin) {
                    HStack(spacing: 6) {
                        Image(systemName: "person.badge.key")
                        Text("Log in with \(settingsStore.settings.modelProvider.title)")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.blue)

                if let err = oauthError {
                    Text(err)
                        .font(.system(size: 11))
                        .foregroundColor(.red)
                }
            }
        }
    }

    private var isOAuthLoggedIn: Bool {
        guard let oauth = oauthManager,
              let op = settingsStore.settings.modelProvider.oauthProvider else { return false }
        return oauth.isLoggedIn(provider: op)
    }

    private func startOAuthLogin() {
        guard let oauth = oauthManager,
              let oauthProv = settingsStore.settings.modelProvider.oauthProvider else {
            oauthError = "OAuth not supported for \(settingsStore.settings.modelProvider.title)."
            return
        }
        do {
            let googleID = settingsStore.settings.modelProvider == .google
                ? settingsStore.settings.googleClientID.trimmedBiscuitsValue
                : nil
            let url = try oauth.startLogin(provider: oauthProv, googleClientID: googleID)
            oauthInProgress = true
            oauthError = nil
            #if canImport(AppKit)
            NSWorkspace.shared.open(url)
            #endif
        } catch {
            oauthError = error.localizedDescription
        }
    }

    private func handleOAuthCallback(url: URL) async {
        guard let oauth = oauthManager else { return }
        do {
            let googleID = settingsStore.settings.modelProvider == .google
                ? settingsStore.settings.googleClientID.trimmedBiscuitsValue
                : nil
            try await oauth.handleCallback(url: url, googleClientID: googleID)
            oauthInProgress = false
            oauthError = nil
        } catch {
            oauthError = error.localizedDescription
            oauthInProgress = false
        }
    }

    private func cancelOAuthLogin() {
        oauthManager?.cancelLogin()
        oauthInProgress = false
    }

    @ViewBuilder
    private var vmStatusBadge: some View {
        if let bridge = vmState?.linuxBridge {
            if bridge.isReady {
                Text("Running")
                    .font(.system(size: 9, weight: .medium))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.green.opacity(0.2)))
                    .foregroundColor(.green)
            } else if bridge.isBooting {
                Text("Booting")
                    .font(.system(size: 9, weight: .medium))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.orange.opacity(0.2)))
                    .foregroundColor(.orange)
            } else {
                Text("Stopped")
                    .font(.system(size: 9, weight: .medium))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.secondary.opacity(0.15)))
                    .foregroundColor(.secondary)
            }
        }
    }

    private func settingsSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)
            content()
        }
    }

    /// the project guardrails anti-pattern #5: cap external strings before rendering. The
    /// caller is expected to provide a Copy button for the full value.
    fileprivate static func capForRender(_ s: String) -> String {
        let cap = 32_768
        if s.count <= cap { return s }
        return String(s.prefix(cap)) + "\n\n[Truncated — use Copy for full text]"
    }

    private func runOrganizeNow() {
        guard let organizer = workspaceOrganizer else {
            workspaceOrganizeMessage = "Workspace organizer not ready — start the VM first."
            return
        }
        workspaceOrganizeBusy = true
        workspaceOrganizeMessage = nil
        // BUG FIX: explicitly hop to MainActor for @State writes. The organizer
        // can resume off-main and SwiftUI will issue purple warnings + missed
        // redraws otherwise.
        Task { @MainActor in
            let summary = await organizer.organizeLooseFiles()
            workspaceOrganizeBusy = false
            if summary.moves.isEmpty && summary.errors.isEmpty {
                workspaceOrganizeMessage = "Nothing to organize — \(summary.skipped.count) file(s) already in place."
            } else if !summary.errors.isEmpty {
                workspaceOrganizeMessage = "Moved \(summary.moves.count), \(summary.errors.count) error(s)."
            } else {
                workspaceOrganizeMessage = "Moved \(summary.moves.count) file(s)."
            }
        }
    }

    private func localServerToggle(server: LocalServer) -> Binding<Bool> {
        Binding(
            get: { settingsStore.settings.localServerEnabled },
            set: { enabled in
                settingsStore.settings.localServerEnabled = enabled
                if enabled {
                    // BUG FIX: surface server.start failures instead of silently
                    // dropping them. The toggle was leaving `localServerEnabled`
                    // set to true even when start() threw, so the UI showed
                    // "enabled" while the server was actually off.
                    do {
                        try server.start(port: settingsStore.settings.localServerPort)
                    } catch {
                        BiscuitsLog.diagnostics.error("LocalServer.start failed: \(error.localizedDescription, privacy: .public)")
                        settingsStore.settings.localServerEnabled = false
                    }
                } else {
                    server.stop()
                }
            }
        )
    }

    private func appToggleBinding(_ appID: String) -> Binding<Bool> {
        Binding(
            get: { settingsStore.settings.enabledAppIDs.contains(appID) },
            set: { enabled in
                if enabled {
                    if !settingsStore.settings.enabledAppIDs.contains(appID) {
                        settingsStore.settings.enabledAppIDs.append(appID)
                    }
                } else {
                    settingsStore.settings.enabledAppIDs.removeAll { $0 == appID }
                }
            }
        )
    }

    // MARK: - Agent Soul & Memories Section

    @ViewBuilder
    private var independenceSection: some View {
        settingsSection("Independence") {
            VStack(alignment: .leading, spacing: 10) {
                Text("How aggressively the agent should make assumptions vs. ask for clarification. The `UncertaintyCalibrator` scores every clarifying question and biases the verdict by your choice here.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                // Three-position discrete slider
                VStack(alignment: .leading, spacing: 4) {
                    Slider(
                        value: Binding(
                            get: { settingsStore.settings.independenceLevel.sliderValue },
                            set: { settingsStore.settings.independenceLevel = IndependenceLevel.from(sliderValue: $0) }
                        ),
                        in: 0...2,
                        step: 1
                    )
                    HStack {
                        Text("Cautious")
                        Spacer()
                        Text("Balanced")
                        Spacer()
                        Text("Bold")
                    }
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                }

                // Live label of the active level + description
                HStack(spacing: 6) {
                    Image(systemName: "questionmark.bubble.fill")
                        .font(.system(size: 11))
                        .foregroundColor(Color(hex: "#C89B3C"))
                    Text(settingsStore.settings.independenceLevel.title)
                        .font(.system(size: 12, weight: .medium))
                    Text("—")
                        .foregroundColor(.secondary)
                    Text(settingsStore.settings.independenceLevel.description)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // Live metrics — ask-rate vs human baseline
                Divider().padding(.vertical, 2)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Calibrator metrics")
                        .font(.system(size: 11, weight: .medium))
                    HStack(spacing: 12) {
                        metricCell(
                            label: "Ask rate",
                            value: askRatePercentString,
                            help: "% of turns where the agent asked a clarifying question. Anthropic's human baseline is ~7%."
                        )
                        metricCell(
                            label: "Suppressed",
                            value: "\(settingsStore.settings.clarificationTurnsTotal - settingsStore.settings.clarificationAsksTotal)",
                            help: "Questions the calibrator suppressed before they ever reached you."
                        )
                        metricCell(
                            label: "Total turns",
                            value: "\(settingsStore.settings.clarificationTurnsTotal)",
                            help: "Total assistant turns the calibrator scored."
                        )
                    }
                }
            }
        }
    }

    // MARK: - Phase 2 (Agent Auto): Autonomy section
    //
    // Surfaces the global allowlists and per-task caps the L3 policy
    // consults. Only the caps are editable here — allowlist editing is
    // intentionally surfaced via the "approve once + remember" flow on
    // each prompt rather than a free-form text field, because a bad host
    // entry in a free-form field would silently widen the trust footprint.
    // The merged-effective allowlist is shown for visibility (read-only).
    @ViewBuilder
    private var agentAutoSettingsSection: some View {
        settingsSection("Autonomy (Agent Auto)") {
            VStack(alignment: .leading, spacing: 10) {
                Text("Agent Auto (Level 3) auto-runs external actions only when their destination is on your allowlist AND the per-task caps are not exhausted. Policy-mutating tools (settings, autonomy, allowlists, credentials_write) always require approval.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Divider()

                // Allowlists — read-only summary.
                Text("Allowlists (global)")
                    .font(.system(size: 12, weight: .semibold))
                let lists = settingsStore.settings.agentAutoAllowlists
                allowlistRow(label: "Domains", items: lists.domains,
                             empty: "No domains pre-approved. Every external fetch will ask.")
                allowlistRow(label: "Tools", items: lists.tools,
                             empty: "No tools pre-approved.")
                allowlistRow(label: "Credentials", items: lists.credentials,
                             empty: "No credentials pre-approved (safe default).")
                let destLines: [String] = lists.destinations.keys.sorted().map { gw in
                    "\(gw): \(lists.destinations[gw]?.joined(separator: ", ") ?? "")"
                }
                allowlistRow(label: "Destinations", items: destLines,
                             empty: "No gateway recipients pre-approved.")

                Divider()

                // Caps — editable.
                Text("Per-task caps")
                    .font(.system(size: 12, weight: .semibold))
                Text("0 disables the cap. Defaults are deliberately conservative.")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)

                Stepper(
                    "Max tool calls: \(settingsStore.settings.agentAutoCaps.maxToolCalls)",
                    value: Binding(
                        get: { settingsStore.settings.agentAutoCaps.maxToolCalls },
                        set: { settingsStore.settings.agentAutoCaps.maxToolCalls = max(0, $0) }
                    ),
                    in: 0...10_000,
                    step: 10
                )
                Stepper(
                    "Max external fetches: \(settingsStore.settings.agentAutoCaps.maxExternalFetches)",
                    value: Binding(
                        get: { settingsStore.settings.agentAutoCaps.maxExternalFetches },
                        set: { settingsStore.settings.agentAutoCaps.maxExternalFetches = max(0, $0) }
                    ),
                    in: 0...10_000,
                    step: 5
                )
                Stepper(
                    "Max file deletes: \(settingsStore.settings.agentAutoCaps.maxFileDeletes)",
                    value: Binding(
                        get: { settingsStore.settings.agentAutoCaps.maxFileDeletes },
                        set: { settingsStore.settings.agentAutoCaps.maxFileDeletes = max(0, $0) }
                    ),
                    in: 0...1_000,
                    step: 1
                )
                Stepper(
                    "Max changed files (ratchet): \(settingsStore.settings.agentAutoCaps.maxChangedFiles)",
                    value: Binding(
                        get: { settingsStore.settings.agentAutoCaps.maxChangedFiles },
                        set: { settingsStore.settings.agentAutoCaps.maxChangedFiles = max(0, $0) }
                    ),
                    in: 0...10_000,
                    step: 5
                )
                Stepper(
                    "Max runtime (seconds): \(settingsStore.settings.agentAutoCaps.maxRuntimeSeconds)",
                    value: Binding(
                        get: { settingsStore.settings.agentAutoCaps.maxRuntimeSeconds },
                        set: { settingsStore.settings.agentAutoCaps.maxRuntimeSeconds = max(0, $0) }
                    ),
                    in: 0...86_400,
                    step: 60
                )
                HStack {
                    Text("Max model cost (USD)")
                    Spacer()
                    TextField("", value: Binding(
                        get: { settingsStore.settings.agentAutoCaps.maxModelCostUSD },
                        set: { settingsStore.settings.agentAutoCaps.maxModelCostUSD = max(0, $0) }
                    ), format: .number.precision(.fractionLength(2)))
                    .frame(width: 80)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                }
            }
        }
    }

    @ViewBuilder
    private func allowlistRow(label: String, items: [String], empty: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 100, alignment: .leading)
                if items.isEmpty {
                    Text(empty)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    // Cap rendered text so a runaway allowlist can't blow up
                    // the layout (the project guardrails anti-pattern #5).
                    let joined = items.joined(separator: ", ")
                    let capped = joined.count <= 256
                        ? joined
                        : String(joined.prefix(256)) + "…"
                    Text(capped)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
        }
    }

    /// Computes the live persistent ask-rate from BiscuitsSettings counters.
    private var askRatePercentString: String {
        let total = settingsStore.settings.clarificationTurnsTotal
        guard total > 0 else { return "—" }
        let pct = (Double(settingsStore.settings.clarificationAsksTotal) / Double(total)) * 100.0
        return String(format: "%.0f%%", pct)
    }

    private func metricCell(label: String, value: String, help: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 9, weight: .medium))
                .foregroundColor(.secondary)
            Text(value)
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                .foregroundColor(.primary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .help(help)
    }

    @ViewBuilder
    private var agentProfileSection: some View {
        settingsSection("Agent Soul & Memories") {
            VStack(alignment: .leading, spacing: 10) {
                Text("`soul.md` defines who Biscuits is. `memories.md` is auto-updated with facts about you. Both are loaded into every conversation across every platform.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                // Memory update mode picker
                VStack(alignment: .leading, spacing: 4) {
                    Text("Memory updates")
                        .font(.system(size: 12, weight: .medium))
                    Picker("Memory updates", selection: $settingsStore.settings.memoryUpdateMode) {
                        ForEach(MemoryUpdateMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    Text(settingsStore.settings.memoryUpdateMode.helpText)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.bottom, 4)

                // soul.md editor
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("soul.md (agent identity)")
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                        if let saved = soulLastSaved {
                            Text("Saved \(saved, style: .relative) ago")
                                .font(.system(size: 10))
                                .foregroundColor(.secondary)
                        }
                    }
                    TextEditor(text: $soulText)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 140, maxHeight: 240)
                        .padding(6)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.2)))
                    HStack(spacing: 8) {
                        Button("Save soul.md") { saveSoul() }
                            .buttonStyle(.borderedProminent)
                            .tint(accentGold)
                        Button("Reset to default") { resetSoul() }
                            .buttonStyle(.bordered)
                        Button("Reveal in Finder") { revealSoul() }
                            .buttonStyle(.bordered)
                    }
                }

                // memories.md editor
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("memories.md (about you)")
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                        if let saved = memoriesLastSaved {
                            Text("Saved \(saved, style: .relative) ago")
                                .font(.system(size: 10))
                                .foregroundColor(.secondary)
                        }
                    }
                    TextEditor(text: $memoriesText)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 160, maxHeight: 280)
                        .padding(6)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.2)))
                    HStack(spacing: 8) {
                        Button("Save memories.md") { saveMemories() }
                            .buttonStyle(.borderedProminent)
                            .tint(accentGold)
                        Button("Reload from disk") { loadProfile(force: true) }
                            .buttonStyle(.bordered)
                        Button("Reveal in Finder") { revealMemories() }
                            .buttonStyle(.bordered)
                    }
                }

                if let msg = profileStatusMessage {
                    Text(msg)
                        .font(.system(size: 11))
                        .foregroundColor(.green)
                }
            }
            .onAppear { loadProfile(force: false) }
        }
    }

    private func loadProfile(force: Bool) {
        if profileLoaded && !force { return }
        Task {
            let store = UserProfileStore.shared
            try? await store.ensureSeeded()
            let s = await store.loadSoul()
            let m = await store.loadMemories()
            await MainActor.run {
                self.soulText = s
                self.memoriesText = m
                self.profileLoaded = true
            }
        }
    }

    private func saveSoul() {
        let text = soulText
        Task {
            try? await UserProfileStore.shared.writeSoul(text)
            await MainActor.run {
                self.soulLastSaved = Date()
                self.profileStatusMessage = "Saved soul.md"
            }
        }
    }

    private func saveMemories() {
        let text = memoriesText
        Task {
            try? await UserProfileStore.shared.writeMemories(text)
            await MainActor.run {
                self.memoriesLastSaved = Date()
                self.profileStatusMessage = "Saved memories.md"
            }
        }
    }

    private func resetSoul() {
        Task {
            try? await UserProfileStore.shared.resetSoul()
            let s = await UserProfileStore.shared.loadSoul()
            await MainActor.run {
                self.soulText = s
                self.soulLastSaved = Date()
                self.profileStatusMessage = "Reset soul.md to default"
            }
        }
    }

    private func revealSoul() {
        #if canImport(AppKit)
        let url = UserProfileStore.shared.soulFileURL()
        NSWorkspace.shared.activateFileViewerSelecting([url])
        #endif
    }

    private func revealMemories() {
        #if canImport(AppKit)
        let url = UserProfileStore.shared.memoriesFileURL()
        NSWorkspace.shared.activateFileViewerSelecting([url])
        #endif
    }

    // MARK: - Email Account Section

    private var isEmailConnected: Bool {
        emailProvider?.config.isConfigured ?? false
    }

    @ViewBuilder
    private var emailAccountSection: some View {
        settingsSection("Email Account") {
            if isEmailConnected, let ep = emailProvider {
                // Connected state
                HStack(spacing: 8) {
                    Image(systemName: "envelope.fill")
                        .foregroundColor(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ep.config.username)
                            .font(.system(size: 13, weight: .medium))
                        Text("Connected via \(ep.config.imapHost)")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Text("Connected")
                        .font(.system(size: 9, weight: .medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.green.opacity(0.2)))
                        .foregroundColor(.green)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))

                Button(action: disconnectEmail) {
                    HStack(spacing: 4) {
                        Image(systemName: "xmark.circle")
                        Text("Disconnect")
                    }
                    .foregroundColor(.red)
                }
                .buttonStyle(.plain)
            } else {
                // Not connected — show setup fields
                Picker("Provider", selection: $emailSelectedProvider) {
                    ForEach(EmailProviderPreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Email Address")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    TextField("you@example.com", text: $emailAddress)
                        .textFieldStyle(.roundedBorder)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(emailSelectedProvider.requiresAppPassword ? "App Password" : "Password")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    SecureField(
                        emailSelectedProvider.requiresAppPassword ? "Paste the 16-character password" : "Enter password",
                        text: $emailPassword
                    )
                    .textFieldStyle(.roundedBorder)
                }

                // App password helper card — shows inline instructions + one-click link
                if emailSelectedProvider.requiresAppPassword, let url = emailSelectedProvider.appPasswordURL {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: "info.circle.fill")
                                .foregroundColor(accentGold)
                            Text(emailSelectedProvider.hint)
                                .font(.system(size: 11))
                                .foregroundColor(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(emailSelectedProvider.appPasswordSteps, id: \.self) { step in
                                Text(step)
                                    .font(.system(size: 11))
                                    .foregroundColor(.secondary)
                            }
                        }
                        .padding(.leading, 22)

                        Button(action: { NSWorkspace.shared.open(url) }) {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.up.right.square")
                                Text(openAppPasswordLabel)
                                    .font(.system(size: 12, weight: .medium))
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 6).fill(accentGold))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8).fill(accentGold.opacity(0.08)))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(accentGold.opacity(0.3), lineWidth: 1))
                } else {
                    Text(emailSelectedProvider.hint)
                        .font(.system(size: 11))
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if emailSelectedProvider == .custom {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("IMAP Host")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            TextField("imap.example.com", text: $emailCustomIMAPHost)
                                .textFieldStyle(.roundedBorder)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("SMTP Host")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            TextField("smtp.example.com", text: $emailCustomSMTPHost)
                                .textFieldStyle(.roundedBorder)
                        }
                    }
                }

                if let msg = emailStatusMessage {
                    Text(msg)
                        .font(.system(size: 11))
                        .foregroundColor(msg.contains("Error") ? .red : .green)
                }

                Button(action: connectEmail) {
                    HStack(spacing: 6) {
                        if emailConnecting {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "link")
                        }
                        Text("Connect")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(accentGold)
                .disabled(emailConnecting || !emailFieldsValid)
            }
        }
    }

    private var openAppPasswordLabel: String {
        switch emailSelectedProvider {
        case .gmail: return "Open Google App Passwords"
        case .yahoo: return "Open Yahoo Security"
        case .icloud: return "Open Apple ID"
        default: return "Open App Passwords"
        }
    }

    private var emailFieldsValid: Bool {
        let email = emailAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let pass = emailPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard email.contains("@"), email.contains("."), !pass.isEmpty else { return false }
        if emailSelectedProvider == .custom {
            return !emailCustomIMAPHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !emailCustomSMTPHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return true
    }

    private func connectEmail() {
        emailConnecting = true
        emailStatusMessage = nil

        let preset = emailSelectedProvider
        let email = emailAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        // BUG FIX (CRITICAL #2): do NOT trim the password. Leading or
        // trailing whitespace can legitimately be part of a password
        // (especially app-specific passwords that vendors print with
        // surrounding spaces). Silently mangling the user's input means
        // the stored Keychain copy never matches what they typed.
        let password = emailPassword

        let config: EmailAccountConfig
        if preset == .custom {
            let imapHost = emailCustomIMAPHost.trimmingCharacters(in: .whitespacesAndNewlines)
            let smtpHost = emailCustomSMTPHost.trimmingCharacters(in: .whitespacesAndNewlines)
            // BUG FIX (CRITICAL #2): refuse loopback / RFC 1918 / link-local /
            // cloud-metadata custom hosts. A social-engineering attack telling
            // the user to point "their" custom email server at an attacker-
            // controlled host that resolves to a private IP would otherwise
            // get the email tool to send authenticated IMAP/SMTP traffic into
            // the user's LAN.
            if let rejection = rejectedCustomEmailHost(imapHost, label: "IMAP") {
                emailConnecting = false
                emailStatusMessage = "Error: \(rejection)"
                return
            }
            if let rejection = rejectedCustomEmailHost(smtpHost, label: "SMTP") {
                emailConnecting = false
                emailStatusMessage = "Error: \(rejection)"
                return
            }
            config = EmailAccountConfig(
                imapHost: imapHost,
                imapPort: 993,
                smtpHost: smtpHost,
                smtpPort: 465, // SMTPS implicit TLS — STARTTLS on 587 isn't supported yet
                username: email,
                useTLS: true
            )
        } else {
            config = preset.makeConfig(email: email)
        }

        // BUG FIX (CRITICAL #2): verify the IMAP credentials against the
        // configured host BEFORE writing to Keychain or flipping isConfigured.
        // Previously the UI claimed "Connected" the moment the user clicked,
        // regardless of whether the password was correct or even whether the
        // server existed. That left the agent's email_* tools authenticated
        // against unreachable / wrong-host endpoints, hammering rate limits
        // and lockouts.
        Task {
            let probeResult = await probeIMAPCredentials(config: config, password: password)
            await MainActor.run {
                switch probeResult {
                case .success:
                    CredentialStore.shared.saveAPIKey(password, for: "email_\(email)")
                    emailProvider?.updateConfig(config)
                    settingsStore.settings.emailConfig = config
                    settingsStore.save()
                    emailConnecting = false
                    emailStatusMessage = "Connected as \(email)"
                    emailPassword = ""
                case .failure(let error):
                    emailConnecting = false
                    emailStatusMessage = "Error: \(error.localizedDescription)"
                }
            }
        }
    }

    /// Try an IMAP LOGIN against the configured host before persisting any
    /// state. Returns `.success` only if connect + login both succeed; the
    /// session is logged out before we return either way.
    private func probeIMAPCredentials(config: EmailAccountConfig, password: String) async -> Result<Void, Error> {
        guard let port = UInt16(exactly: config.imapPort), port > 0 else {
            return .failure(NSError(domain: "EmailConnect", code: 1,
                                    userInfo: [NSLocalizedDescriptionKey: "Invalid IMAP port \(config.imapPort)."]))
        }
        let client = IMAPClient(host: config.imapHost, port: port, useTLS: config.useTLS)
        do {
            try await client.connect()
            try await client.login(username: config.username, password: password)
            await client.logout()
            return .success(())
        } catch {
            await client.logout()
            return .failure(error)
        }
    }

    /// Refuse private / loopback / link-local / cloud-metadata hostnames as
    /// custom IMAP/SMTP endpoints. Mirrors the rejection list inside
    /// `VMBrowserApp.validateURLForFetch` by piggybacking on the existing
    /// validator: we synthesise an `https://<host>` URL and let the SSRF
    /// preflight do the same range-checking it does for the agent's outbound
    /// HTTP. Returns a user-facing error message when the host must be
    /// rejected, nil when the host is acceptable.
    private func rejectedCustomEmailHost(_ host: String, label: String) -> String? {
        let trimmed = host.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            return "\(label) host is empty."
        }
        // RFC 6874-ish IPv6 literals are accepted by URL parser when bracketed.
        let encoded = trimmed.contains(":") && !trimmed.hasPrefix("[")
            ? "[\(trimmed)]"
            : trimmed
        guard let url = URL(string: "https://\(encoded)") else {
            return "\(label) host is malformed."
        }
        do {
            try VMBrowserApp.validateURLForFetch(url)
            return nil
        } catch let e as VMBrowserApp.BrowserURLError {
            return "\(label) host rejected — \(e.localizedDescription)"
        } catch {
            return "\(label) host rejected — \(error.localizedDescription)"
        }
    }

    private func disconnectEmail() {
        let username = emailProvider?.config.username ?? ""
        if !username.isEmpty {
            CredentialStore.shared.deleteAPIKey(for: "email_\(username)")
        }
        let emptyConfig = EmailAccountConfig()
        emailProvider?.updateConfig(emptyConfig)
        settingsStore.settings.emailConfig = emptyConfig
        settingsStore.save()

        emailAddress = ""
        emailPassword = ""
        emailStatusMessage = nil
    }

    // MARK: - Tool Result Cache Row

    /// Diagnostics row showing live hit/miss/size counters for `ToolResultCache`.
    /// Pulls a snapshot via `Stats` on appear and provides a button to reset
    /// counters or clear the cache entirely.
    @ViewBuilder
    private var toolResultCacheRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "memorychip")
                    .foregroundColor(accentGold)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Tool Result Cache")
                        .font(.system(size: 13))
                    if let stats = cacheStats {
                        Text("\(stats.hits) hits • \(stats.misses) misses • \(stats.size)/\(stats.capacity) entries • \(Int(stats.hitRate * 100))% hit rate")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    } else {
                        Text("Read-only tool results memoized per-turn / TTL")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                }
                Spacer()
                Button("Refresh") {
                    refreshCacheStats()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button("Clear") {
                    Task {
                        await toolResultCache?.invalidateAll()
                        await toolResultCache?.resetCounters()
                        cacheClearMessage = "Cleared."
                        refreshCacheStats()
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            if let msg = cacheClearMessage {
                Text(msg)
                    .font(.system(size: 11))
                    .foregroundColor(.green)
            }
        }
        .onAppear { refreshCacheStats() }
    }

    private func refreshCacheStats() {
        guard let cache = toolResultCache else { return }
        Task {
            let snapshot = await cache.stats()
            await MainActor.run {
                cacheStats = snapshot
            }
        }
    }
}
