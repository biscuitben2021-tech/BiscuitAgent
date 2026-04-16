import SwiftUI

// MARK: - Gateway Settings View
// Configuration panel for the multi-platform chat gateway.
// Lets users enable/disable platforms, enter credentials, and see connection status.

struct GatewaySettingsView: View {
    @EnvironmentObject var settingsStore: BiscuitsSettingsStore
    @ObservedObject var gateway: ChatPlatformGateway
    @Environment(\.dismiss) private var dismiss

    // Credential entry state (actual tokens stored in Keychain)
    @State private var telegramToken: String = ""
    @State private var discordToken: String = ""
    @State private var slackBotToken: String = ""
    @State private var slackAppToken: String = ""
    @State private var whatsappToken: String = ""
    @State private var whatsappPhoneID: String = ""
    @State private var whatsappAppSecret: String = ""

    @State private var testResult: String?
    @State private var isTesting = false

    private let accentGold = Color(hex: "#C89B3C")

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Image(systemName: "bubble.left.and.bubble.right")
                    .foregroundColor(accentGold)
                Text("Chat Platforms")
                    .font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .tint(accentGold)
            }
            .padding()

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // Master toggle
                    Toggle("Enable Platform Gateway", isOn: $settingsStore.settings.platformGateway.isEnabled)
                        .toggleStyle(.switch)
                        .onChange(of: settingsStore.settings.platformGateway.isEnabled) { enabled in
                            if enabled {
                                gateway.start(enabledPlatforms: settingsStore.settings.platformGateway.enabledPlatforms)
                            } else {
                                gateway.stop()
                            }
                            settingsStore.save()
                        }

                    if settingsStore.settings.platformGateway.isEnabled {
                        // Telegram
                        platformSection(
                            name: "Telegram",
                            platformID: "telegram",
                            icon: "paperplane.fill",
                            description: "Create a bot via @BotFather on Telegram, then paste the token here.",
                            tokenBinding: $telegramToken,
                            keychainKey: "gateway_telegram_token"
                        )

                        // Slack (Socket Mode — bot token + app-level token)
                        slackSection()

                        // Discord (Gateway WebSocket — single bot token)
                        platformSection(
                            name: "Discord",
                            platformID: "discord",
                            icon: "gamecontroller.fill",
                            description: "Create a Discord application at discord.com/developers, add a bot, enable MESSAGE CONTENT intent, then paste the bot token here.",
                            tokenBinding: $discordToken,
                            keychainKey: "gateway_discord_token"
                        )

                        // WhatsApp (Meta Cloud API — token + phone ID + app secret)
                        whatsappSection()
                    }

                    // Test result banner
                    if let result = testResult {
                        HStack {
                            Image(systemName: result.contains("Success") ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundColor(result.contains("Success") ? .green : .red)
                            Text(result)
                                .font(.system(size: 12))
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 6).fill(
                            (result.contains("Success") ? Color.green : Color.red).opacity(0.1)
                        ))
                    }
                }
                .padding()
            }
        }
        .frame(minWidth: 440, minHeight: 400)
        .onAppear {
            loadTokens()
        }
    }

    // MARK: - Platform Section

    @ViewBuilder
    private func platformSection(
        name: String,
        platformID: String,
        icon: String,
        description: String,
        tokenBinding: Binding<String>,
        keychainKey: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: icon)
                    .foregroundColor(accentGold)
                    .frame(width: 20)
                Text(name)
                    .font(.headline)
                Spacer()

                // Status badge
                statusBadge(for: platformID)
            }

            Text(description)
                .font(.system(size: 11))
                .foregroundColor(.secondary)

            HStack(spacing: 8) {
                SecureField("Bot Token", text: tokenBinding)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))

                Button(action: {
                    saveToken(keychainKey: keychainKey, value: tokenBinding.wrappedValue)
                    togglePlatform(platformID)
                }) {
                    let isEnabled = settingsStore.settings.platformGateway.enabledPlatforms.contains(platformID)
                    Text(isEnabled ? "Disconnect" : "Connect")
                        .font(.system(size: 12))
                }
                .buttonStyle(.bordered)
                .disabled(tokenBinding.wrappedValue.trimmedBiscuitsValue.isEmpty &&
                         !settingsStore.settings.platformGateway.enabledPlatforms.contains(platformID))

                Button(action: {
                    testPlatform(platformID)
                }) {
                    if isTesting {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "stethoscope")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(tokenBinding.wrappedValue.trimmedBiscuitsValue.isEmpty || isTesting)
                .help("Test connection")
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
    }

    @ViewBuilder
    private func slackSection() -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "number")
                    .foregroundColor(accentGold)
                    .frame(width: 20)
                Text("Slack")
                    .font(.headline)
                Spacer()
                statusBadge(for: "slack")
            }

            Text("Create a Slack app at api.slack.com/apps with Socket Mode enabled. You need a bot token (xoxb-…) and an app-level token (xapp-…) with `connections:write` scope.")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                Text("Bot Token (xoxb-…)")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.secondary)
                SecureField("xoxb-...", text: $slackBotToken)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))

                Text("App-Level Token (xapp-…)")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.secondary)
                SecureField("xapp-...", text: $slackAppToken)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
            }

            HStack(spacing: 8) {
                Button(action: {
                    saveToken(keychainKey: "gateway_slack_bot_token", value: slackBotToken)
                    saveToken(keychainKey: "gateway_slack_app_token", value: slackAppToken)
                    togglePlatform("slack")
                }) {
                    let isEnabled = settingsStore.settings.platformGateway.enabledPlatforms.contains("slack")
                    Text(isEnabled ? "Disconnect" : "Connect")
                        .font(.system(size: 12))
                }
                .buttonStyle(.bordered)
                .disabled(
                    (slackBotToken.trimmedBiscuitsValue.isEmpty || slackAppToken.trimmedBiscuitsValue.isEmpty)
                    && !settingsStore.settings.platformGateway.enabledPlatforms.contains("slack")
                )

                Button(action: { testPlatform("slack") }) {
                    if isTesting {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "stethoscope")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(slackBotToken.trimmedBiscuitsValue.isEmpty || isTesting)
                .help("Test connection")
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
    }

    @ViewBuilder
    private func whatsappSection() -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "phone.circle.fill")
                    .foregroundColor(accentGold)
                    .frame(width: 20)
                Text("WhatsApp")
                    .font(.headline)
                Spacer()
                statusBadge(for: "whatsapp")
            }

            Text("Create a Meta Developer app at developers.facebook.com, add the WhatsApp product, and configure a webhook pointing to your tunnel URL. You need an access token, phone number ID, and app secret.")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                Text("Access Token")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.secondary)
                SecureField("Access token", text: $whatsappToken)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))

                Text("Phone Number ID")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.secondary)
                TextField("Phone Number ID", text: $whatsappPhoneID)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))

                Text("App Secret (for webhook signature verification)")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.secondary)
                SecureField("App Secret", text: $whatsappAppSecret)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
            }

            HStack(spacing: 8) {
                Button(action: {
                    saveToken(keychainKey: "gateway_whatsapp_token", value: whatsappToken)
                    saveToken(keychainKey: "gateway_whatsapp_phone_id", value: whatsappPhoneID)
                    saveToken(keychainKey: "gateway_whatsapp_app_secret", value: whatsappAppSecret)
                    togglePlatform("whatsapp")
                }) {
                    let isEnabled = settingsStore.settings.platformGateway.enabledPlatforms.contains("whatsapp")
                    Text(isEnabled ? "Disconnect" : "Connect")
                        .font(.system(size: 12))
                }
                .buttonStyle(.bordered)
                .disabled(
                    (whatsappToken.trimmedBiscuitsValue.isEmpty || whatsappPhoneID.trimmedBiscuitsValue.isEmpty)
                    && !settingsStore.settings.platformGateway.enabledPlatforms.contains("whatsapp")
                )

                Button(action: { testPlatform("whatsapp") }) {
                    if isTesting {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "stethoscope")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(whatsappToken.trimmedBiscuitsValue.isEmpty || whatsappPhoneID.trimmedBiscuitsValue.isEmpty || isTesting)
                .help("Test connection")
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
    }

    @ViewBuilder
    private func comingSoonSection(name: String, icon: String, description: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundColor(.secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(name)
                        .font(.system(size: 13, weight: .medium))
                    Text("Coming Soon")
                        .font(.system(size: 9, weight: .medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.secondary.opacity(0.2)))
                        .foregroundColor(.secondary)
                }
                Text(description)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            Spacer()
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor).opacity(0.5)))
    }

    @ViewBuilder
    private func statusBadge(for platformID: String) -> some View {
        let status = gateway.adapterStatuses[platformID] ?? .disconnected
        HStack(spacing: 4) {
            Circle()
                .fill(statusColor(status))
                .frame(width: 6, height: 6)
            Text(status.rawValue.capitalized)
                .font(.system(size: 9, weight: .medium))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(Capsule().fill(statusColor(status).opacity(0.15)))
    }

    private func statusColor(_ status: PlatformAdapterStatus) -> Color {
        switch status {
        case .connected: return .green
        case .connecting: return .orange
        case .error: return .red
        case .disconnected: return .secondary
        }
    }

    // MARK: - Actions

    private func togglePlatform(_ platformID: String) {
        var platforms = settingsStore.settings.platformGateway.enabledPlatforms
        if platforms.contains(platformID) {
            platforms.removeAll { $0 == platformID }
            gateway.stopAdapter(platformID: platformID)
        } else {
            platforms.append(platformID)
            if let adapter = gateway.adapters[platformID] {
                gateway.startAdapter(adapter)
            } else {
                // Restart gateway to pick up new platform
                gateway.stop()
                gateway.start(enabledPlatforms: platforms)
            }
        }
        settingsStore.settings.platformGateway.enabledPlatforms = platforms
        settingsStore.save()
    }

    private func testPlatform(_ platformID: String) {
        isTesting = true
        testResult = nil

        Task {
            do {
                if let adapter = gateway.adapters[platformID] {
                    let success = try await adapter.testConnection()
                    await MainActor.run {
                        testResult = success ? "Success! Bot is reachable." : "Connection failed."
                        isTesting = false
                    }
                } else {
                    await MainActor.run {
                        testResult = "Adapter not started. Connect first."
                        isTesting = false
                    }
                }
            } catch {
                await MainActor.run {
                    testResult = "Error: \(error.localizedDescription)"
                    isTesting = false
                }
            }
        }
    }

    // MARK: - Keychain

    private func loadTokens() {
        telegramToken = KeychainHelper.shared.loadAPIKey(for: "gateway_telegram_token") ?? ""
        discordToken = KeychainHelper.shared.loadAPIKey(for: "gateway_discord_token") ?? ""
        slackBotToken = KeychainHelper.shared.loadAPIKey(for: "gateway_slack_bot_token") ?? ""
        slackAppToken = KeychainHelper.shared.loadAPIKey(for: "gateway_slack_app_token") ?? ""
        whatsappToken = KeychainHelper.shared.loadAPIKey(for: "gateway_whatsapp_token") ?? ""
        whatsappPhoneID = KeychainHelper.shared.loadAPIKey(for: "gateway_whatsapp_phone_id") ?? ""
        whatsappAppSecret = KeychainHelper.shared.loadAPIKey(for: "gateway_whatsapp_app_secret") ?? ""
    }

    private func saveToken(keychainKey: String, value: String) {
        if value.trimmedBiscuitsValue.isEmpty {
            KeychainHelper.shared.deleteAPIKey(for: keychainKey)
        } else {
            KeychainHelper.shared.saveAPIKey(value.trimmedBiscuitsValue, for: keychainKey)
        }
    }
}
