// AgentOSClaudeCodeSection.swift — Embeddable UI block for the AgentOS
// health view. Shows install status, auth mode picker, and test button.
// Location: Sources/Biscuits/v2/
//
// Design goals:
//   - Default to subscription auth: most users have Claude Pro/Max
//     already and shouldn't need a separate API-key bill.
//   - Zero-friction flows for both auth modes:
//       · Subscription → one-click "Log in with Claude" opens Terminal.app
//         with `claude /login` pre-loaded; Biscuits auto-detects success.
//       · API key → paste once, stored in Keychain, auto-injected env.
//   - Always visible smoke test so the user can confirm it actually works
//     before expecting the agent to use Claude Code mid-task.

import SwiftUI

@MainActor
struct AgentOSClaudeCodeSection: View {
    @ObservedObject var controller: AgentOSClaudeCodeController

    @State private var apiKeyInput: String = ""
    @State private var showAPIKey: Bool = false
    @State private var smokeResult: AgentOSClaudeCodeController.SmokeResult?
    @State private var isTesting: Bool = false
    /// Timer used to poll for subscription login completion after the
    /// user clicks the Log in button. Cancelled on success or on view
    /// disappear. Polling is needed because the browser flow completes
    /// asynchronously in an external Terminal session.
    @State private var loginPollTimer: Timer?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            installStatusRow
            Divider()
            authPicker
            authDetailSection
            actionsRow
            if let sr = smokeResult { smokeResultStrip(sr) }
            if let err = controller.lastError { errorStrip(err) }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(.textBackgroundColor).opacity(0.4))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.secondary.opacity(0.15), lineWidth: 0.5)
        )
        .task {
            await controller.refreshInstallStatus()
            controller.refreshSubscriptionStatus()
        }
        .onDisappear { stopLoginPoll() }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.title3)
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 1) {
                Text("Claude Code")
                    .font(.headline)
                Text("Anthropic's CLI agent — available to Biscuits as a sub-tool")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    // MARK: Install status

    @ViewBuilder
    private var installStatusRow: some View {
        HStack(spacing: 10) {
            installIcon
            Text(installLabel)
                .font(.subheadline)
            if controller.isCheckingInstall || controller.isInstalling {
                ProgressView().controlSize(.small)
            }
            Spacer()
            Button(controller.installStatus.isInstalled ? "Update" : "Install") {
                Task { await controller.installOrUpdate() }
            }
            .controlSize(.small)
            .disabled(controller.isInstalling || !AgentOSPaths.isConfigured)
        }
    }

    @ViewBuilder
    private var installIcon: some View {
        switch controller.installStatus {
        case .installed:    Image(systemName: "checkmark.seal.fill").foregroundStyle(Color.green)
        case .notInstalled: Image(systemName: "xmark.seal.fill").foregroundStyle(Color.orange)
        case .unknown:      Image(systemName: "questionmark.circle").foregroundStyle(Color.secondary)
        }
    }

    private var installLabel: String {
        switch controller.installStatus {
        case .installed(let v): return "Installed — \(v)"
        case .notInstalled:     return controller.isInstalling ? "Installing…" : "Not installed"
        case .unknown:          return "Checking…"
        }
    }

    // MARK: Auth mode picker

    private var authPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Authentication")
                .font(.subheadline.weight(.medium))

            Picker("Authentication", selection: Binding(
                get: { controller.authMode },
                set: { newMode in
                    controller.authMode = newMode
                    controller.persistAuthMode()
                    // Clear any stale smoke result when the user flips modes.
                    smokeResult = nil
                }
            )) {
                ForEach(AgentOSClaudeCodeController.AuthMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }

    // MARK: Auth detail

    @ViewBuilder
    private var authDetailSection: some View {
        switch controller.authMode {
        case .subscription: subscriptionSection
        case .apiKey:       apiKeySection
        }
    }

    private var subscriptionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: controller.hasSubscriptionLogin ? "person.crop.circle.fill.badge.checkmark" : "person.crop.circle.badge.questionmark")
                    .foregroundStyle(controller.hasSubscriptionLogin ? Color.green : Color.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(controller.hasSubscriptionLogin
                         ? "Logged in with your Claude subscription"
                         : "Not logged in")
                        .font(.subheadline.weight(.medium))
                    Text(controller.hasSubscriptionLogin
                         ? "Uses your Claude Pro / Max / Team plan. No separate billing."
                         : "Click Log in to open Terminal and authenticate with your Anthropic account.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }

            HStack(spacing: 8) {
                if controller.hasSubscriptionLogin {
                    Button(role: .destructive) {
                        controller.logoutSubscription()
                    } label: {
                        Label("Log out", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                } else {
                    Button {
                        controller.openLoginTerminal()
                        startLoginPoll()
                    } label: {
                        Label("Log in with Claude", systemImage: "arrow.up.forward.app")
                    }
                    .buttonStyle(.borderedProminent)
                }
                if loginPollTimer != nil {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Waiting for login…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }
            .controlSize(.regular)
        }
    }

    private var apiKeySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: controller.hasAPIKey ? "key.fill" : "key")
                    .foregroundStyle(controller.hasAPIKey ? Color.green : Color.secondary)
                Text(controller.hasAPIKey ? "API key saved" : "No API key saved")
                    .font(.subheadline.weight(.medium))
                Spacer()
                if controller.hasAPIKey {
                    Button("Clear") {
                        controller.clearAPIKey()
                        apiKeyInput = ""
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(Color.red.opacity(0.8))
                }
            }
            HStack(spacing: 6) {
                Group {
                    if showAPIKey {
                        TextField("sk-ant-api...", text: $apiKeyInput)
                    } else {
                        SecureField("sk-ant-api...", text: $apiKeyInput)
                    }
                }
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
                .autocorrectionDisabled(true)

                Button {
                    showAPIKey.toggle()
                } label: {
                    Image(systemName: showAPIKey ? "eye.slash" : "eye")
                }
                .buttonStyle(.plain)
                .help(showAPIKey ? "Hide" : "Show")

                Button("Save") {
                    controller.setAPIKey(apiKeyInput)
                }
                .disabled(apiKeyInput.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            Text(controller.hasAPIKey
                 ? "Stored in macOS Keychain. Injected only into Claude Code launches from Biscuits. Bills per-token against your Anthropic console account."
                 : "API keys bill per-token against console.anthropic.com. Prefer your Claude subscription above unless you have a specific reason to use a key.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Actions

    private var actionsRow: some View {
        HStack(spacing: 10) {
            Button {
                Task {
                    isTesting = true
                    defer { isTesting = false }
                    smokeResult = await controller.smokeTest()
                }
            } label: {
                HStack(spacing: 4) {
                    if isTesting { ProgressView().controlSize(.small) }
                    Label("Test", systemImage: "paperplane")
                }
            }
            .disabled(isTesting
                      || !controller.installStatus.isInstalled
                      || !authIsReady)

            Button {
                Task { await controller.refreshInstallStatus() }
                controller.refreshSubscriptionStatus()
            } label: {
                Label("Re-check", systemImage: "arrow.clockwise")
            }
            .disabled(controller.isCheckingInstall)

            Spacer()
        }
        .controlSize(.small)
    }

    private var authIsReady: Bool {
        switch controller.authMode {
        case .subscription: return controller.hasSubscriptionLogin
        case .apiKey:       return controller.hasAPIKey
        }
    }

    // MARK: Login polling

    /// Polls the credentials file twice per second for up to 5 minutes
    /// after the user clicks Log in. Stops as soon as the file appears
    /// (OAuth completed) or the user dismisses the view.
    private func startLoginPoll() {
        stopLoginPoll()
        let deadline = Date().addingTimeInterval(300)
        let t = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { timer in
            Task { @MainActor in
                controller.refreshSubscriptionStatus()
                if controller.hasSubscriptionLogin || Date() > deadline {
                    timer.invalidate()
                    loginPollTimer = nil
                }
            }
        }
        loginPollTimer = t
    }

    private func stopLoginPoll() {
        loginPollTimer?.invalidate()
        loginPollTimer = nil
    }

    // MARK: Strips

    private func smokeResultStrip(_ r: AgentOSClaudeCodeController.SmokeResult) -> some View {
        HStack(spacing: 8) {
            Image(systemName: r.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(r.ok ? Color.green : Color.orange)
            Text(r.message)
                .font(.caption)
                .foregroundStyle(r.ok ? Color.green : Color.orange)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill((r.ok ? Color.green : Color.orange).opacity(0.08))
        )
    }

    private func errorStrip(_ msg: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color.red)
            Text(msg)
                .font(.caption.monospaced())
                .foregroundStyle(Color.red)
                .lineLimit(5)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(8)
        .background(Color.red.opacity(0.06))
        .cornerRadius(6)
    }
}
