// AgentOSClaudeCode.swift — First-class Claude Code integration.
// Location: Sources/Biscuits/v2/
//
// Responsibilities:
//   - Detect whether `claude` is installed under the AgentOS sandbox.
//   - Read its version + auth status.
//   - Provide install / update / uninstall actions.
//   - Store the user's ANTHROPIC_API_KEY in the Keychain and expose a
//     scoped environment for Claude Code launches only.
//
// Consumer is `AgentOSClaudeCodeSection` (a SwiftUI block embedded in
// the AgentOSHealthView). The controller is an ObservableObject so
// status changes (install completing, key saved) update the UI live.

import Foundation
import Combine

@MainActor
final class AgentOSClaudeCodeController: ObservableObject {
    /// Keychain key used for the Claude Code API key. Kept distinct from the
    /// main Biscuits API key because a user might use GPT/Ollama for the main
    /// agent but still want Claude Code as a sub-tool.
    ///
    /// Declared nonisolated so `AgentOSShell` (an actor) can read the key
    /// name without hopping to the main actor on every subprocess launch.
    nonisolated static let keychainKey = "AgentOSClaudeCodeAnthropicAPIKey"

    enum InstallStatus: Equatable {
        case unknown
        case notInstalled
        case installed(version: String)

        var isInstalled: Bool {
            if case .installed = self { return true }
            return false
        }
    }

    /// How the agent authenticates to Claude Code. Most users will want
    /// `.subscription` (uses their Claude Pro/Max plan, zero extra cost).
    /// `.apiKey` is pay-per-token via console.anthropic.com. Kept as a
    /// choice because advanced users and scripted workflows often prefer
    /// key-based auth even when they have a subscription.
    enum AuthMode: String, CaseIterable, Identifiable {
        case subscription
        case apiKey
        var id: String { rawValue }
        var label: String {
            switch self {
            case .subscription: return "Claude subscription"
            case .apiKey:       return "API key"
            }
        }
    }

    @Published private(set) var installStatus: InstallStatus = .unknown
    @Published private(set) var isCheckingInstall: Bool = false
    @Published private(set) var isInstalling: Bool = false
    @Published private(set) var lastError: String?
    @Published var hasAPIKey: Bool = false
    /// True when Claude Code has a valid OAuth session from `/login`.
    @Published var hasSubscriptionLogin: Bool = false
    /// Live auth-mode preference. Defaults to `.subscription` because
    /// that's the right choice for most users.
    @Published var authMode: AuthMode = .subscription

    /// Path to the CLI binary inside the AgentOS npm-global bin.
    nonisolated static var claudeBinaryURL: URL {
        AgentOSPaths.root
            .appendingPathComponent(".npm-global", isDirectory: true)
            .appendingPathComponent("bin", isDirectory: true)
            .appendingPathComponent("claude")
    }

    private var claudeBinaryPath: URL { Self.claudeBinaryURL }

    init() {
        refreshAPIKeyPresence()
        refreshSubscriptionStatus()
        loadAuthMode()
    }

    // MARK: - API key

    func setAPIKey(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            CredentialStore.shared.delete(key: Self.keychainKey)
        } else {
            _ = CredentialStore.shared.save(key: Self.keychainKey, string: trimmed)
        }
        refreshAPIKeyPresence()
    }

    func currentAPIKey() -> String? {
        CredentialStore.shared.loadString(key: Self.keychainKey)
    }

    func clearAPIKey() {
        CredentialStore.shared.delete(key: Self.keychainKey)
        refreshAPIKeyPresence()
    }

    private func refreshAPIKeyPresence() {
        hasAPIKey = (currentAPIKey()?.isEmpty == false)
    }

    // MARK: - Install detection

    /// Shells out to `claude --version` and parses the result. Uses the
    /// direct binary path rather than relying on PATH so detection works
    /// the same whether or not the shell session has initialised yet.
    func refreshInstallStatus() async {
        guard AgentOSPaths.isConfigured else {
            installStatus = .notInstalled
            return
        }
        isCheckingInstall = true
        defer { isCheckingInstall = false }

        let fm = FileManager.default
        guard fm.fileExists(atPath: claudeBinaryPath.path) else {
            installStatus = .notInstalled
            return
        }

        // (Plan Mode rebrand — no shadow-mode gate anymore; the install /
        // version-probe / smoke-test flows execute unconditionally. The
        // user can still see the phase plan card from Plan Mode while
        // these run.)
        let shell = AgentOSShell()
        // Cheap, short-timeout version probe.
        let result = await shell.exec("\(shellQuote(claudeBinaryPath.path)) --version 2>&1 | head -1",
                                      timeout: 10)
        let stdout = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.exitCode == 0, !stdout.isEmpty {
            // Typical output: "2.1.112 (Claude Code)". Keep as-is — it's already
            // compact and user-friendly.
            installStatus = .installed(version: stdout)
        } else {
            installStatus = .notInstalled
            lastError = stdout.isEmpty ? nil : String(stdout.prefix(300))
        }
    }

    // MARK: - Install / update

    /// Runs `npm install -g @anthropic-ai/claude-code` inside the sandbox
    /// with all the AgentOS env redirects in place, then re-probes version.
    func installOrUpdate() async {
        guard AgentOSPaths.isConfigured else {
            lastError = "AgentOS is not configured yet."
            return
        }
        isInstalling = true
        defer { isInstalling = false }
        lastError = nil

        let shell = AgentOSShell()
        let cmd = "npm install -g @anthropic-ai/claude-code --no-fund --no-audit 2>&1"
        let result = await shell.exec(cmd, timeout: 300)
        if result.exitCode != 0 {
            // Keep only the tail — npm logs are verbose.
            let tail = result.stdout.split(separator: "\n").suffix(5).joined(separator: "\n")
            lastError = "Install failed:\n\(tail)"
        }
        await refreshInstallStatus()
    }

    /// `npm uninstall -g @anthropic-ai/claude-code`. Useful for troubleshooting
    /// + for users who want to wipe without nuking the whole AgentOS root.
    func uninstall() async {
        guard AgentOSPaths.isConfigured else { return }
        let shell = AgentOSShell()
        _ = await shell.exec("npm uninstall -g @anthropic-ai/claude-code 2>&1", timeout: 60)
        await refreshInstallStatus()
    }

    // MARK: - Smoke test
    //
    // Runs a one-shot `claude -p "ping"` with the saved API key exported
    // into the env. Confirms the key works before the agent tries to use
    // it in a real turn. Returns a tuple the UI can display.

    struct SmokeResult {
        let ok: Bool
        let message: String
    }

    func smokeTest() async -> SmokeResult {
        guard case .installed = installStatus else {
            return SmokeResult(ok: false, message: "Claude Code is not installed yet.")
        }
        let scopedEnv: [String: String]
        do {
            scopedEnv = try Self.claudeInvocationEnvironment()
        } catch {
            return SmokeResult(ok: false, message: error.localizedDescription)
        }
        let shell = AgentOSShell()
        // Use `--print` + `--output-format text` for a tight smoke test.
        let cmd = """
        \(shellQuote(claudeBinaryPath.path)) \
        --print --output-format text 'reply with exactly the word "pong"' 2>&1 | head -30
        """
        let result = await shell.exec(cmd, timeout: 60, extraEnvironment: scopedEnv)
        let out = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.exitCode == 0 && out.lowercased().contains("pong") {
            return SmokeResult(ok: true, message: "Authenticated — Claude Code replied to a test prompt.")
        }
        return SmokeResult(
            ok: false,
            message: out.isEmpty ? "No response from Claude Code." : String(out.prefix(400))
        )
    }

    // MARK: - Subscription auth

    /// Location of Claude Code's OAuth credentials relative to the agent's
    /// home directory (HOME is set to AgentOSPaths.home for every shell).
    /// Claude Code writes tokens here after a successful /login.
    /// Present = logged in with subscription.
    private var credentialsPath: URL {
        AgentOSPaths.home
            .appendingPathComponent(".claude", isDirectory: true)
            .appendingPathComponent(".credentials.json")
    }

    /// Refresh `hasSubscriptionLogin` by checking for the credentials
    /// file. Cheap enough to call on view appear + after every auth action.
    func refreshSubscriptionStatus() {
        hasSubscriptionLogin = FileManager.default.fileExists(atPath: credentialsPath.path)
    }

    /// Launch Terminal.app with `claude /login` pre-loaded. We need a real
    /// PTY for the browser-based OAuth flow — our sandbox shell can't
    /// provide that. Terminal.app is the cleanest bridge because it:
    ///   - Has a PTY out of the box
    ///   - Lets the user see the URL + copy it if the auto-open fails
    ///   - Closes itself when the user finishes
    ///
    /// We inject HOME + PATH so the Terminal session talks to the
    /// AgentOS-installed `claude` and writes credentials into the
    /// AgentOS home directory (keeping the "everything in one folder"
    /// promise intact).
    func openLoginTerminal() {
        guard AgentOSPaths.isConfigured else { return }
        let home = AgentOSPaths.home.path
        let claude = claudeBinaryPath.path
        let npmBin = AgentOSPaths.root
            .appendingPathComponent(".npm-global/bin", isDirectory: true).path

        // `exec` replaces the shell so when claude exits, the Terminal
        // window closes. `-l` is a login shell for a sane PATH baseline.
        let inner = [
            "export HOME=\(shellQuote(home))",
            "export PATH=\(shellQuote("\(npmBin):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"))",
            "cd \(shellQuote(home))",
            "echo \(shellQuote("Claude Code login - sign in with your Anthropic subscription."))",
            "echo \(shellQuote("This window will close when you are done."))",
            "echo",
            "\(shellQuote(claude)) /login",
            "echo",
            "echo \(shellQuote("Press Return to close."))",
            "read"
        ].joined(separator: "; ")

        let appleScript = """
        tell application "Terminal"
            activate
            do script \(Self.appleScriptStringLiteral(inner))
        end tell
        """

        var error: NSDictionary?
        if let scriptObject = NSAppleScript(source: appleScript) {
            scriptObject.executeAndReturnError(&error)
        }
        if let error {
            lastError = "Couldn't open Terminal.app: \(error.description)"
        }
    }

    /// Remove the subscription credentials. Idempotent. Called from the
    /// health view's "Log out" button. Does NOT touch the API key.
    func logoutSubscription() {
        try? FileManager.default.removeItem(at: credentialsPath)
        // Also remove any cached session state under .claude/ that Claude
        // Code writes alongside credentials. Safe to nuke — on next login
        // they're regenerated.
        let cacheDir = AgentOSPaths.home.appendingPathComponent(".claude/sessions", isDirectory: true)
        try? FileManager.default.removeItem(at: cacheDir)
        refreshSubscriptionStatus()
    }

    // MARK: - Auth routing
    //
    // Claude Code gets authentication through this one-shot environment
    // helper. Regular AgentOS shell commands do not receive the API key.

    /// Additional env vars to export for one Claude Code subprocess based on
    /// the user's chosen auth mode. API keys are deliberately scoped here,
    /// not exported into every AgentOS shell command.
    ///
    /// Nonisolated so `AgentOSShell` (an actor) can read without hopping
    /// to the main actor. Only touches UserDefaults + Keychain, both
    /// thread-safe.
    nonisolated static func claudeInvocationEnvironment() throws -> [String: String] {
        // HOME is set elsewhere. Intentionally do NOT export
        // ANTHROPIC_API_KEY when the user has chosen subscription auth —
        // Claude Code prioritises the env var, which would bypass the
        // subscription and charge them per-token.
        let modeRaw = UserDefaults.standard.string(forKey: authModeDefaultsKey)
            ?? AuthMode.subscription.rawValue
        if modeRaw == AuthMode.apiKey.rawValue {
            if let key = CredentialStore.shared.loadString(key: keychainKey),
               !key.isEmpty {
                return ["ANTHROPIC_API_KEY": key]
            }
            throw ClaudeCodeAuthError.missingAPIKey
        }
        let credentials = AgentOSPaths.home
            .appendingPathComponent(".claude", isDirectory: true)
            .appendingPathComponent(".credentials.json")
        guard FileManager.default.fileExists(atPath: credentials.path) else {
            throw ClaudeCodeAuthError.missingSubscriptionLogin
        }
        return [:]
    }

    /// UserDefaults key for the user's chosen auth mode. Persists across
    /// launches so the shell always injects the right thing.
    nonisolated static let authModeDefaultsKey = "AgentOSClaudeCodeAuthMode"

    func persistAuthMode() {
        UserDefaults.standard.set(authMode.rawValue, forKey: Self.authModeDefaultsKey)
    }

    func loadAuthMode() {
        if let raw = UserDefaults.standard.string(forKey: Self.authModeDefaultsKey),
           let mode = AuthMode(rawValue: raw) {
            authMode = mode
        }
    }

    // MARK: - Helpers

    private func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func appleScriptStringLiteral(_ s: String) -> String {
        let escaped = s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}

enum ClaudeCodeAuthError: LocalizedError {
    case missingAPIKey
    case missingSubscriptionLogin

    var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "Claude Code API-key mode is selected, but no API key is saved."
        case .missingSubscriptionLogin:
            return "Claude Code subscription mode is selected, but you are not logged in yet."
        }
    }
}
