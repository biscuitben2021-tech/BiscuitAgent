import SwiftUI
#if canImport(AppKit)
import AppKit
#endif

struct SetupView: View {
    @EnvironmentObject var setupVM: SetupViewModel
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var modelDiscovery = ModelDiscoveryService()

    // MARK: - Adaptive colours that work in both light and dark mode

    /// Primary background — warm cream in light mode, system dark in dark mode.
    private var pageBg: Color {
        colorScheme == .dark
            ? Color(NSColor.windowBackgroundColor)
            : Color(hex: "#F5F0E8")
    }

    /// Card/row background for unselected provider rows.
    private var rowBg: Color {
        colorScheme == .dark
            ? Color(NSColor.controlBackgroundColor)
            : Color(NSColor.controlBackgroundColor)
    }

    /// Subtle border colour.
    private var rowBorder: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.08)
            : Color.black.opacity(0.07)
    }

    private let gold = Color(hex: "#C89B3C")

    var body: some View {
        VStack(spacing: 0) {
            switch setupVM.currentStep {
            case .pickProvider:
                providerStep
            case .ready:
                readyStep
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(pageBg.ignoresSafeArea())
        .onOpenURL { url in
            if url.scheme == "biscuits-app" {
                Task { await setupVM.handleOAuthCallback(url: url) }
            }
        }
    }

    // MARK: - Step 1: Pick Provider

    private var providerStep: some View {
        ScrollView {
            VStack(spacing: 24) {
                Spacer(minLength: 32)

                // App icon + title
                VStack(spacing: 12) {
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 48))
                        .foregroundColor(gold)

                    Text("Welcome to Biscuits")
                        .font(.largeTitle.bold())
                        .foregroundColor(.primary)

                    Text("Choose an AI provider to power your virtual computer.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }

                // Provider list
                VStack(spacing: 8) {
                    ForEach(ModelProvider.allCases.filter { $0 != .none }, id: \.id) { provider in
                        providerRow(provider)
                    }
                }
                .frame(maxWidth: 460)

                // Auth method picker
                if setupVM.selectedProvider.supportsOAuth {
                    Picker("Authentication", selection: $setupVM.selectedAuthMethod) {
                        Text("OAuth Login").tag(AuthMethod.oauth)
                        Text("API Key").tag(AuthMethod.apiKey)
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 300)
                }

                // API Key field
                if setupVM.selectedAuthMethod == .apiKey &&
                   (setupVM.selectedProvider.requiresAPIKey || setupVM.selectedProvider.supportsOAuth) {
                    SecureField(setupVM.selectedProvider.apiKeyPlaceholder, text: $setupVM.apiKey)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 460)
                }

                // OAuth section
                if setupVM.selectedAuthMethod == .oauth && setupVM.selectedProvider.supportsOAuth {
                    oauthLoginSection
                }

                // Validation error
                if let err = setupVM.validationError {
                    Text(err)
                        .font(.caption)
                        .foregroundColor(.red)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 440)
                }

                Button("Continue") {
                    setupVM.proceed()
                }
                .buttonStyle(.borderedProminent)
                .tint(gold)
                .controlSize(.large)
                .disabled(!setupVM.canProceed)

                Spacer(minLength: 32)
            }
            .padding(.horizontal, 32)
            .padding(.vertical, 16)
        }
    }

    // MARK: - Provider Row

    private func providerRow(_ provider: ModelProvider) -> some View {
        let isSelected = setupVM.selectedProvider == provider

        return Button {
            setupVM.selectProvider(provider)
        } label: {
            HStack(spacing: 12) {
                // Icon
                Image(systemName: provider.systemImage)
                    .frame(width: 24)
                    .foregroundColor(isSelected ? .white : gold)

                // Labels
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(provider.title)
                            .font(.headline)
                            .foregroundColor(isSelected ? .white : .primary)

                        // "Recommended" badge for DeepSeek
                        if provider.isRecommended {
                            Text("Recommended")
                                .font(.system(size: 9, weight: .semibold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(
                                    Capsule()
                                        .fill(isSelected ? Color.white.opacity(0.25) : gold.opacity(0.18))
                                )
                                .foregroundColor(isSelected ? .white : gold)
                        }
                    }

                    Text(provider.subtitle)
                        .font(.caption)
                        .foregroundColor(isSelected ? .white.opacity(0.82) : .secondary)
                }

                Spacer()

                // OAuth badge
                if provider.supportsOAuth && !isSelected {
                    Text("OAuth")
                        .font(.system(size: 9, weight: .medium))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.blue.opacity(0.15)))
                        .foregroundColor(.blue)
                }

                // Checkmark when selected
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.white)
                }
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(isSelected ? gold : rowBg)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(isSelected ? Color.clear : rowBorder, lineWidth: 1)
                    )
            )
        }
        .buttonStyle(.plain)
        // Subtle shadow only in light mode — in dark mode it looks noisy
        .shadow(color: colorScheme == .light ? Color.black.opacity(0.04) : .clear, radius: 3, x: 0, y: 1)
    }

    // MARK: - OAuth Section

    @ViewBuilder
    private var oauthLoginSection: some View {
        if setupVM.selectedProvider == .google {
            TextField("Google Cloud OAuth Client ID", text: $setupVM.googleClientID)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 460)
        }

        if setupVM.isOAuthLoggedIn {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                Text("Logged in to \(setupVM.selectedProvider.title)").foregroundColor(.green)
            }
        } else if setupVM.isOAuthInProgress {
            HStack(spacing: 8) {
                ProgressView().scaleEffect(0.7)
                Text("Waiting for browser login…").foregroundColor(.secondary)
                Button("Cancel") { setupVM.cancelOAuthLogin() }.buttonStyle(.bordered)
            }
        } else {
            Button(action: { setupVM.startOAuthLogin() }) {
                HStack {
                    Image(systemName: "person.badge.key")
                    Text("Log in with \(setupVM.selectedProvider.title)")
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.blue)
        }
    }

    // MARK: - Step 2: Ready

    private var readyStep: some View {
        VStack(spacing: 24) {
            Spacer()

            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 52))
                .foregroundColor(.green)

            Text("You're all set!")
                .font(.largeTitle.bold())
                .foregroundColor(.primary)

            Text("Provider: \(setupVM.selectedProvider.title) (\(setupVM.selectedAuthMethod.title))")
                .foregroundColor(.secondary)

            VStack(alignment: .leading, spacing: 6) {
                Text("Model name")
                    .font(.caption)
                    .foregroundColor(.secondary)
                ModelPickerView(
                    discoveryService: modelDiscovery,
                    modelName: $setupVM.modelName,
                    provider: setupVM.selectedProvider,
                    baseURL: setupVM.selectedProvider.defaultBaseURL
                )
            }
            .frame(maxWidth: 460)

            HStack(spacing: 12) {
                Button("Back") { setupVM.goBack() }
                    .buttonStyle(.bordered)
                    .controlSize(.large)

                Button("Get Started") { setupVM.finish() }
                    .buttonStyle(.borderedProminent)
                    .tint(gold)
                    .controlSize(.large)
            }

            Spacer()
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
