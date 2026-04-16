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
                    if let firstMatch = SettingsSearchHelper.search(query: newValue).first,
                       let tab = SettingsTab(rawValue: firstMatch.tab) {
                        selectedTab = tab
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
                    }

                    // Independence — bias for `UncertaintyCalibrator`
                    independenceSection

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
                                ToolAuditPanelView(eventStore: es)
                            }
                        }

                        // Tool Result Cache stats
                        if toolResultCache != nil {
                            toolResultCacheRow
                        }

                        // VM Readiness
                        if let vm = vmState {
                            Button(action: { showVMReadiness = true }) {
                                HStack(spacing: 6) {
                                    Image(systemName: "desktopcomputer")
                                        .foregroundColor(accentGold)
                                        .frame(width: 16)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text("VM Readiness")
                                            .font(.system(size: 13))
                                        Text("Boot assets, disk image, shared folder, controls")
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
                                VMReadinessView(vmState: vm)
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
                                    Text(log)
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

    private func runOrganizeNow() {
        guard let organizer = workspaceOrganizer else {
            workspaceOrganizeMessage = "Workspace organizer not ready — start the VM first."
            return
        }
        workspaceOrganizeBusy = true
        workspaceOrganizeMessage = nil
        Task {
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
                    try? server.start(port: settingsStore.settings.localServerPort)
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
        let password = emailPassword.trimmingCharacters(in: .whitespacesAndNewlines)

        let config: EmailAccountConfig
        if preset == .custom {
            config = EmailAccountConfig(
                imapHost: emailCustomIMAPHost.trimmingCharacters(in: .whitespacesAndNewlines),
                imapPort: 993,
                smtpHost: emailCustomSMTPHost.trimmingCharacters(in: .whitespacesAndNewlines),
                smtpPort: 465, // SMTPS implicit TLS — STARTTLS on 587 isn't supported yet
                username: email,
                useTLS: true
            )
        } else {
            config = preset.makeConfig(email: email)
        }

        // Save password to Keychain
        KeychainHelper.shared.saveAPIKey(password, for: "email_\(email)")

        // Update provider and settings
        emailProvider?.updateConfig(config)
        settingsStore.settings.emailConfig = config
        settingsStore.save()

        emailConnecting = false
        emailStatusMessage = "Connected as \(email)"
        emailPassword = ""
    }

    private func disconnectEmail() {
        let username = emailProvider?.config.username ?? ""
        if !username.isEmpty {
            KeychainHelper.shared.deleteAPIKey(for: "email_\(username)")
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
