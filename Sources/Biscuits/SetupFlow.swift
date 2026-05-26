import Foundation
#if canImport(AppKit)
import AppKit
#endif

enum SetupStep: Int, CaseIterable { case pickProvider, ready }

@MainActor
final class SetupViewModel: ObservableObject {
    @Published var currentStep: SetupStep = .pickProvider
    @Published var selectedProvider: ModelProvider = .none
    @Published var selectedAuthMethod: AuthMethod = .apiKey
    @Published var apiKey = ""
    @Published var modelName = ""
    @Published var googleClientID = ""
    @Published var validationError: String?
    @Published var isValidating = false
    @Published var isOAuthInProgress = false
    @Published var oauthLoginURL: URL?

    private let settingsStore: BiscuitsSettingsStore
    let oauthManager: OAuthManager
    let onComplete: () -> Void

    init(settingsStore: BiscuitsSettingsStore, oauthManager: OAuthManager, onComplete: @escaping () -> Void) {
        self.settingsStore = settingsStore; self.oauthManager = oauthManager; self.onComplete = onComplete
    }

    var canProceed: Bool {
        if selectedProvider == .none { return false }
        switch selectedAuthMethod {
        case .apiKey:
            if selectedProvider.requiresAPIKey && apiKey.trimmedBiscuitsValue.isEmpty { return false }
        case .oauth:
            guard selectedProvider.supportsOAuth else { return false }
            // Must have completed OAuth login
            guard let op = selectedProvider.oauthProvider else { return false }
            if !oauthManager.isLoggedIn(provider: op) { return false }
        case .none:
            if !selectedProvider.isLocal { return false }
        }
        return true
    }

    func selectProvider(_ p: ModelProvider) {
        selectedProvider = p
        modelName = p.defaultModelName
        apiKey = ""
        validationError = nil
        // Default to OAuth for providers that support it, API key otherwise
        if p.supportsOAuth {
            selectedAuthMethod = .oauth
        } else if p.isLocal {
            selectedAuthMethod = .none
        } else {
            selectedAuthMethod = .apiKey
        }
    }

    func selectAuthMethod(_ method: AuthMethod) {
        selectedAuthMethod = method
        validationError = nil
    }

    // MARK: - OAuth Login

    func startOAuthLogin() {
        guard let oauthProv = selectedProvider.oauthProvider else {
            validationError = "OAuth not supported for \(selectedProvider.title)."
            return
        }
        do {
            let googleID = selectedProvider == .google ? googleClientID.trimmedBiscuitsValue : nil
            let url = try oauthManager.startLogin(provider: oauthProv, googleClientID: googleID)
            oauthLoginURL = url
            isOAuthInProgress = true
            validationError = nil
            // Open the authorization URL in the user's default browser
            #if canImport(AppKit)
            NSWorkspace.shared.open(url)
            #endif
        } catch {
            validationError = error.localizedDescription
        }
    }

    func handleOAuthCallback(url: URL) async {
        do {
            let googleID = selectedProvider == .google ? googleClientID.trimmedBiscuitsValue : nil
            try await oauthManager.handleCallback(url: url, googleClientID: googleID)
            isOAuthInProgress = false
            oauthLoginURL = nil
            validationError = nil
        } catch {
            validationError = error.localizedDescription
            isOAuthInProgress = false
        }
    }

    func cancelOAuthLogin() {
        oauthManager.cancelLogin()
        isOAuthInProgress = false
        oauthLoginURL = nil
    }

    var isOAuthLoggedIn: Bool {
        guard let op = selectedProvider.oauthProvider else { return false }
        return oauthManager.isLoggedIn(provider: op)
    }

    // MARK: - Navigation

    func proceed() { if currentStep == .pickProvider { currentStep = .ready } else { finish() } }
    func goBack() { if currentStep == .ready { currentStep = .pickProvider } }

    func finish() {
        let resolvedKey: String
        switch selectedAuthMethod {
        case .apiKey: resolvedKey = apiKey.trimmedBiscuitsValue
        case .oauth: resolvedKey = "" // Token managed by OAuthManager
        case .none: resolvedKey = ""
        }

        // Save API key to Keychain if provided
        if !resolvedKey.isEmpty {
            CredentialStore.shared.saveAPIKey(resolvedKey, for: selectedProvider.rawValue)
        }

        // Create and activate the profile (this calls profile.asSettings() which sets base fields)
        let resolvedModel = modelName.trimmedBiscuitsValue.isEmpty ? selectedProvider.defaultModelName : modelName.trimmedBiscuitsValue
        let profile = BiscuitsProfile(name: "Default", modelProvider: selectedProvider, authMethod: selectedAuthMethod,
            apiKey: resolvedKey, modelName: resolvedModel, apiBaseURL: selectedProvider.defaultBaseURL)
        settingsStore.profiles.append(profile)
        settingsStore.activateProfile(profile)

        // Re-apply fields not covered by BiscuitsProfile.asSettings() — activateProfile overwrites
        // settings with a fresh BiscuitsSettings, so we must patch these in afterwards.
        settingsStore.settings.hasCompletedSetup = true
        settingsStore.settings.setupCompletedAt = Date()
        settingsStore.settings.authMethod = selectedAuthMethod
        if selectedProvider == .google {
            settingsStore.settings.googleClientID = googleClientID.trimmedBiscuitsValue
        }
        settingsStore.save()

        onComplete()
    }
}
