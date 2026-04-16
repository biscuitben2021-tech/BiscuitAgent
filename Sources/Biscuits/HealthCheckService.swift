import Foundation

/// Performs system health checks for provider, VM, storage, apps, and permissions.
/// Used by HealthCheckView (first-run) and ProviderTestView (settings).
@MainActor
final class HealthCheckService: ObservableObject {

    // MARK: - Published State

    @Published var checks: [HealthCheck] = []
    @Published var isRunning = false
    @Published var lastRun: Date?

    struct HealthCheck: Identifiable {
        let id: String
        let category: Category
        var label: String
        var status: Status
        var detail: String
        var fix: Fix?

        enum Category: String, CaseIterable { case provider, auth, model, vm, apps, storage, permissions }
        enum Status: String { case pass, fail, warn, running, skipped }
        enum Fix {
            case editConfig
            case switchProvider
            case retryBoot
            case installAssets
            case enableApp(String)
            case openSettings
        }
    }

    private let settingsStore: BiscuitsSettingsStore
    private weak var linuxBridge: LinuxBridge?
    private weak var pluginManager: PluginManager?

    init(settingsStore: BiscuitsSettingsStore, linuxBridge: LinuxBridge? = nil, pluginManager: PluginManager? = nil) {
        self.settingsStore = settingsStore
        self.linuxBridge = linuxBridge
        self.pluginManager = pluginManager
    }

    // MARK: - Run All

    func runAll() async {
        isRunning = true
        checks = []

        await checkProvider()
        await checkAuth()
        await checkModel()
        checkVM()
        checkApps()
        checkStorage()
        checkPermissions()

        isRunning = false
        lastRun = Date()
    }

    // MARK: - Individual Checks

    private func checkProvider() async {
        let s = settingsStore.settings
        let c = HealthCheck(id: "provider", category: .provider, label: "AI Provider", status: .running, detail: "Checking...")
        checks.append(c)

        if s.modelProvider == .none {
            update("provider", status: .fail, detail: "No provider selected", fix: .switchProvider)
            return
        }

        // Test endpoint reachability
        let baseURL = s.resolvedBaseURL
        guard let url = URL(string: baseURL) else {
            update("provider", status: .fail, detail: "Invalid base URL: \(baseURL)", fix: .editConfig)
            return
        }

        do {
            var request = URLRequest(url: url)
            request.httpMethod = "HEAD"
            request.timeoutInterval = 10
            let (_, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<500).contains(code) {
                update("provider", status: .pass, detail: "\(s.modelProvider.title) endpoint reachable")
            } else {
                update("provider", status: .warn, detail: "Endpoint returned HTTP \(code)", fix: .editConfig)
            }
        } catch {
            update("provider", status: .fail, detail: "Cannot reach \(baseURL): \(error.localizedDescription)", fix: .editConfig)
        }
    }

    private func checkAuth() async {
        let s = settingsStore.settings
        let c = HealthCheck(id: "auth", category: .auth, label: "Authentication", status: .running, detail: "Checking...")
        checks.append(c)

        if s.modelProvider == .none {
            update("auth", status: .skipped, detail: "No provider configured")
            return
        }

        if s.authMethod == .apiKey {
            // Check in-memory first, then fall back to Keychain (key may not be in memory after restart)
            let effectiveKey = s.apiKey.trimmedBiscuitsValue.isEmpty
                ? KeychainHelper.shared.loadAPIKey(for: s.modelProvider.rawValue)?.trimmedBiscuitsValue ?? ""
                : s.apiKey.trimmedBiscuitsValue
            if effectiveKey.isEmpty {
                update("auth", status: .fail, detail: "API key is empty", fix: .editConfig)
                return
            }
            // Validate key format
            if s.modelProvider == .anthropic && !effectiveKey.hasPrefix("sk-ant-") {
                update("auth", status: .warn, detail: "API key doesn't look like an Anthropic key")
            } else if s.modelProvider == .openAI && !effectiveKey.hasPrefix("sk-") {
                update("auth", status: .warn, detail: "API key doesn't look like an OpenAI key")
            } else {
                update("auth", status: .pass, detail: "API key present (\(effectiveKey.prefix(8))...)")
            }
        } else if s.authMethod == .oauth {
            // Check for stored OAuth token
            if let token = KeychainHelper.shared.loadAPIKey(for: "oauth_\(s.modelProvider.rawValue)"),
               !token.isEmpty {
                update("auth", status: .pass, detail: "OAuth token stored")
            } else {
                update("auth", status: .fail, detail: "No OAuth token found", fix: .editConfig)
            }
        }
    }

    private func checkModel() async {
        let s = settingsStore.settings
        checks.append(HealthCheck(id: "model", category: .model, label: "Model", status: .running, detail: "Checking..."))

        if s.modelProvider == .none {
            update("model", status: .skipped, detail: "No provider configured")
            return
        }

        let modelName = s.resolvedModelName
        if modelName.isEmpty {
            update("model", status: .fail, detail: "No model selected", fix: .editConfig)
            return
        }

        // Test a basic completion
        if !s.apiKey.isEmpty || s.authMethod == .oauth {
            do {
                let works = try await testCompletion(settings: s)
                if works {
                    update("model", status: .pass, detail: "\(modelName) responding")
                } else {
                    update("model", status: .fail, detail: "\(modelName) returned no response", fix: .editConfig)
                }
            } catch {
                let msg = error.localizedDescription
                if msg.contains("401") || msg.contains("403") || msg.contains("Unauthorized") {
                    update("model", status: .fail, detail: "Auth rejected: \(msg)", fix: .editConfig)
                } else if msg.contains("404") || msg.contains("not found") {
                    update("model", status: .fail, detail: "Model not found: \(modelName)", fix: .editConfig)
                } else {
                    update("model", status: .warn, detail: "Completion test failed: \(msg)")
                }
            }
        } else {
            update("model", status: .warn, detail: "Can't test — no credentials")
        }
    }

    private func checkVM() {
        checks.append(HealthCheck(id: "vm_boot", category: .vm, label: "VM Boot Assets", status: .running, detail: "Checking..."))

        let vmDir = BiscuitsStorage.directory(named: "v2/LinuxVM")
        let kernelPath = vmDir.appendingPathComponent("vmlinuz")
        let rootfsPath = vmDir.appendingPathComponent("rootfs.img")

        let kernelExists = FileManager.default.fileExists(atPath: kernelPath.path)
        let rootfsExists = FileManager.default.fileExists(atPath: rootfsPath.path)

        if kernelExists && rootfsExists {
            // Check rootfs size
            let attrs = try? FileManager.default.attributesOfItem(atPath: rootfsPath.path)
            let size = (attrs?[.size] as? UInt64) ?? 0
            let sizeMB = size / (1024 * 1024)
            update("vm_boot", status: .pass, detail: "Kernel + rootfs present (\(sizeMB) MB)")
        } else if !kernelExists && !rootfsExists {
            update("vm_boot", status: .fail, detail: "Missing vmlinuz and rootfs.img", fix: .installAssets)
        } else if !kernelExists {
            update("vm_boot", status: .fail, detail: "Missing vmlinuz kernel", fix: .installAssets)
        } else {
            update("vm_boot", status: .fail, detail: "Missing rootfs.img disk image", fix: .installAssets)
        }

        // VM running state
        checks.append(HealthCheck(id: "vm_state", category: .vm, label: "VM Status", status: .running, detail: "Checking..."))
        if let bridge = linuxBridge {
            if bridge.isReady {
                update("vm_state", status: .pass, detail: "Linux VM running and ready")
            } else if bridge.isBooting {
                update("vm_state", status: .warn, detail: "VM is currently booting")
            } else {
                update("vm_state", status: .warn, detail: "VM not started (will boot on first use)")
            }
        } else {
            update("vm_state", status: .warn, detail: "LinuxBridge not initialized")
        }

        // Shared folder
        checks.append(HealthCheck(id: "vm_shared", category: .vm, label: "Shared Folder", status: .running, detail: "Checking..."))
        let sharedDir = BiscuitsStorage.directory(named: "v2/LinuxTransfer")
        if FileManager.default.fileExists(atPath: sharedDir.path) {
            update("vm_shared", status: .pass, detail: sharedDir.path)
        } else {
            update("vm_shared", status: .warn, detail: "Shared folder missing — will be created on boot")
        }
    }

    private func checkApps() {
        let s = settingsStore.settings
        checks.append(HealthCheck(id: "apps", category: .apps, label: "Enabled Apps", status: .running, detail: "Checking..."))

        let enabled = s.enabledAppIDs
        let builtIn = VMAppRegistry.builtInApps.map(\.id)
        let enabledBuiltIn = builtIn.filter { enabled.contains($0) }

        if enabledBuiltIn.isEmpty {
            update("apps", status: .warn, detail: "No apps enabled — agent has no tools")
        } else {
            update("apps", status: .pass, detail: "\(enabledBuiltIn.count)/\(builtIn.count) built-in apps enabled")
        }

        // MCP plugins
        checks.append(HealthCheck(id: "plugins", category: .apps, label: "MCP Plugins", status: .running, detail: "Checking..."))
        if let pm = pluginManager {
            let installed = pm.installedManifests.count
            let running = pm.runningPlugins.count
            if installed > 0 {
                update("plugins", status: .pass, detail: "\(running)/\(installed) plugins running")
            } else {
                update("plugins", status: .pass, detail: "No plugins installed (use MCP connections to add)")
            }
        } else {
            update("plugins", status: .warn, detail: "PluginManager not available")
        }
    }

    private func checkStorage() {
        checks.append(HealthCheck(id: "storage", category: .storage, label: "Storage", status: .running, detail: "Checking..."))

        let baseDir = BiscuitsStorage.directory(named: "v2")
        let fm = FileManager.default

        if fm.fileExists(atPath: baseDir.path) {
            // Calculate total size
            var totalSize: UInt64 = 0
            if let enumerator = fm.enumerator(at: baseDir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) {
                for case let fileURL as URL in enumerator {
                    let attrs = try? fileURL.resourceValues(forKeys: [.fileSizeKey])
                    totalSize += UInt64(attrs?.fileSize ?? 0)
                }
            }
            let sizeMB = totalSize / (1024 * 1024)
            update("storage", status: .pass, detail: "Using \(sizeMB) MB at \(baseDir.path)")
        } else {
            update("storage", status: .warn, detail: "Storage directory not created yet")
        }

        // Settings file
        checks.append(HealthCheck(id: "settings_file", category: .storage, label: "Settings File", status: .running, detail: "Checking..."))
        let settingsPath = BiscuitsStorage.directory(named: "v2").appendingPathComponent("settings.json")
        if fm.fileExists(atPath: settingsPath.path) {
            update("settings_file", status: .pass, detail: "settings.json present")
        } else {
            update("settings_file", status: .warn, detail: "No settings file (using defaults)")
        }
    }

    private func checkPermissions() {
        checks.append(HealthCheck(id: "perms", category: .permissions, label: "Permissions", status: .running, detail: "Checking..."))

        let s = settingsStore.settings
        if s.automationMode == .automate && !s.alwaysRequireApproval {
            update("perms", status: .pass, detail: "Auto mode — agent acts freely")
        } else if s.automationMode == .askFirst {
            update("perms", status: .warn, detail: "Ask-first mode — agent will request approval for actions")
        } else {
            update("perms", status: .pass, detail: "Auto mode with approval override for sensitive actions")
        }
    }

    // MARK: - Provider Capability Test

    /// Deep test: endpoint + auth + model + completion + tools
    func testProviderCapabilities() async -> [HealthCheck] {
        var results: [HealthCheck] = []
        let s = settingsStore.settings

        // 1. Endpoint reachable
        var endpointCheck = HealthCheck(id: "cap_endpoint", category: .provider, label: "Endpoint Reachable", status: .running, detail: "")
        let baseURL = s.resolvedBaseURL
        if let endpointURL = URL(string: baseURL) {
            do {
                var req = URLRequest(url: endpointURL)
                req.httpMethod = "HEAD"
                req.timeoutInterval = 10
                let (_, resp) = try await URLSession.shared.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                endpointCheck.status = (200..<500).contains(code) ? .pass : .fail
                endpointCheck.detail = "HTTP \(code)"
            } catch {
                endpointCheck.status = .fail
                endpointCheck.detail = error.localizedDescription
            }
        } else {
            endpointCheck.status = .fail
            endpointCheck.detail = "Invalid base URL: \(baseURL)"
        }
        results.append(endpointCheck)

        // 2. Credentials valid — check Keychain as fallback for API key (may not be in-memory after restart)
        let effectiveKey = s.apiKey.trimmedBiscuitsValue.isEmpty && s.authMethod == .apiKey
            ? KeychainHelper.shared.loadAPIKey(for: s.modelProvider.rawValue)?.trimmedBiscuitsValue ?? ""
            : s.apiKey.trimmedBiscuitsValue
        var authCheck = HealthCheck(id: "cap_auth", category: .auth, label: "Credentials Valid", status: .running, detail: "")
        if effectiveKey.isEmpty && s.authMethod == .apiKey {
            authCheck.status = .fail; authCheck.detail = "No API key"
        } else {
            do {
                // Try listing models or a minimal API call
                let valid = try await testAuth(settings: s)
                authCheck.status = valid ? .pass : .fail
                authCheck.detail = valid ? "Credentials accepted" : "Credentials rejected"
            } catch {
                authCheck.status = .fail; authCheck.detail = error.localizedDescription
            }
        }
        results.append(authCheck)

        // 3. Model available
        var modelCheck = HealthCheck(id: "cap_model", category: .model, label: "Model Available", status: .running, detail: "")
        if s.resolvedModelName.isEmpty {
            modelCheck.status = .fail; modelCheck.detail = "No model selected"
        } else {
            modelCheck.status = authCheck.status == .pass ? .pass : .skipped
            modelCheck.detail = authCheck.status == .pass ? s.resolvedModelName : "Skipped (auth failed)"
        }
        results.append(modelCheck)

        // 4. Completion works
        var completionCheck = HealthCheck(id: "cap_completion", category: .model, label: "Completion Works", status: .running, detail: "")
        if authCheck.status == .pass {
            do {
                let works = try await testCompletion(settings: s)
                completionCheck.status = works ? .pass : .fail
                completionCheck.detail = works ? "Got response from model" : "Empty response"
            } catch {
                completionCheck.status = .fail; completionCheck.detail = error.localizedDescription
            }
        } else {
            completionCheck.status = .skipped; completionCheck.detail = "Skipped (auth failed)"
        }
        results.append(completionCheck)

        // 5. Tools supported
        var toolCheck = HealthCheck(id: "cap_tools", category: .model, label: "Tool Use Supported", status: .running, detail: "")
        if completionCheck.status == .pass {
            do {
                let supported = try await testToolUse(settings: s)
                toolCheck.status = supported ? .pass : .warn
                toolCheck.detail = supported ? "Tool use confirmed" : "Model may not support tool use"
            } catch {
                toolCheck.status = .warn; toolCheck.detail = "Could not verify: \(error.localizedDescription)"
            }
        } else {
            toolCheck.status = .skipped; toolCheck.detail = "Skipped (completion failed)"
        }
        results.append(toolCheck)

        return results
    }

    // MARK: - Network Tests

    private func testAuth(settings s: BiscuitsSettings) async throws -> Bool {
        let credential = s.authMethod == .apiKey ? s.apiKey : ""
        let base = s.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if s.modelProvider == .anthropic || s.resolvedBaseURL.contains("anthropic") {
            guard let url = URL(string: "\(base)/v1/messages") else {
                throw AssistantServiceError.apiError("Invalid base URL: \(base)")
            }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(credential, forHTTPHeaderField: "x-api-key")
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            req.httpBody = try JSONSerialization.data(withJSONObject: [
                "model": s.resolvedModelName, "max_tokens": 1,
                "messages": [["role": "user", "content": "hi"]]
            ])
            req.timeoutInterval = 15
            let (_, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            return (200..<300).contains(code)
        } else {
            // OpenAI-compatible
            guard let url = URL(string: "\(base)/v1/models") else {
                throw AssistantServiceError.apiError("Invalid base URL: \(base)")
            }
            var req = URLRequest(url: url)
            req.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
            req.timeoutInterval = 15
            let (_, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            return (200..<300).contains(code)
        }
    }

    private func testCompletion(settings s: BiscuitsSettings) async throws -> Bool {
        let credential = s.authMethod == .apiKey ? s.apiKey : ""
        let base = s.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if s.modelProvider == .anthropic || s.resolvedBaseURL.contains("anthropic") {
            guard let url = URL(string: "\(base)/v1/messages") else {
                throw AssistantServiceError.apiError("Invalid base URL: \(base)")
            }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(credential, forHTTPHeaderField: "x-api-key")
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            req.httpBody = try JSONSerialization.data(withJSONObject: [
                "model": s.resolvedModelName, "max_tokens": 10,
                "messages": [["role": "user", "content": "Say OK"]]
            ])
            req.timeoutInterval = 20
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            return (200..<300).contains(code) && !data.isEmpty
        } else {
            guard let url = URL(string: "\(base)/v1/chat/completions") else {
                throw AssistantServiceError.apiError("Invalid base URL: \(base)")
            }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !credential.isEmpty {
                req.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
            }
            let model = s.resolvedModelName
            let tokenKey = s.openAIChatTokenParameterName
            req.httpBody = try JSONSerialization.data(withJSONObject: [
                "model": model, tokenKey: 10,
                "messages": [["role": "user", "content": "Say OK"]]
            ])
            req.timeoutInterval = 20
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            return (200..<300).contains(code) && !data.isEmpty
        }
    }

    private func testToolUse(settings s: BiscuitsSettings) async throws -> Bool {
        let credential = s.authMethod == .apiKey ? s.apiKey : ""
        let base = s.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let testTool: [String: Any] = [
            "name": "test_ping",
            "description": "Test tool",
            "input_schema": ["type": "object", "properties": [:], "required": []] as [String: Any]
        ]

        if s.modelProvider == .anthropic || s.resolvedBaseURL.contains("anthropic") {
            guard let url = URL(string: "\(base)/v1/messages") else {
                throw AssistantServiceError.apiError("Invalid base URL: \(base)")
            }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(credential, forHTTPHeaderField: "x-api-key")
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            req.httpBody = try JSONSerialization.data(withJSONObject: [
                "model": s.resolvedModelName, "max_tokens": 50,
                "tools": [testTool],
                "messages": [["role": "user", "content": "Call the test_ping tool"]]
            ])
            req.timeoutInterval = 20
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if !(200..<300).contains(code) { return false }
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let stopReason = json?["stop_reason"] as? String
            return stopReason == "tool_use"
        } else {
            let oaiTool: [String: Any] = [
                "type": "function",
                "function": ["name": "test_ping", "description": "Test tool", "parameters": ["type": "object", "properties": [:]]]
            ]
            guard let url = URL(string: "\(base)/v1/chat/completions") else {
                throw AssistantServiceError.apiError("Invalid base URL: \(base)")
            }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
            let tokenKey = s.openAIChatTokenParameterName
            req.httpBody = try JSONSerialization.data(withJSONObject: [
                "model": s.resolvedModelName, tokenKey: 50,
                "tools": [oaiTool],
                "messages": [["role": "user", "content": "Call the test_ping tool"]]
            ])
            req.timeoutInterval = 20
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if !(200..<300).contains(code) { return false }
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let choices = json?["choices"] as? [[String: Any]]
            let reason = choices?.first?["finish_reason"] as? String
            return reason == "tool_calls"
        }
    }

    // MARK: - Helpers

    private func update(_ id: String, status: HealthCheck.Status, detail: String, fix: HealthCheck.Fix? = nil) {
        if let idx = checks.firstIndex(where: { $0.id == id }) {
            checks[idx].status = status
            checks[idx].detail = detail
            checks[idx].fix = fix
        }
    }

    /// Generate a copyable debug report
    func debugReport() -> String {
        var report = "=== Biscuits Health Report ===\n"
        report += "Date: \(ISO8601DateFormatter().string(from: Date()))\n\n"

        for cat in HealthCheck.Category.allCases {
            let catChecks = checks.filter { $0.category == cat }
            if catChecks.isEmpty { continue }
            report += "[\(cat.rawValue.uppercased())]\n"
            for c in catChecks {
                let icon = c.status == .pass ? "OK" : c.status == .fail ? "FAIL" : c.status == .warn ? "WARN" : "SKIP"
                report += "  [\(icon)] \(c.label): \(c.detail)\n"
            }
            report += "\n"
        }
        report += "Settings:\n"
        let s = settingsStore.settings
        report += "  Provider: \(s.modelProvider.rawValue)\n"
        report += "  Model: \(s.resolvedModelName)\n"
        report += "  Auth: \(s.authMethod.rawValue)\n"
        report += "  Automation: \(s.automationMode.rawValue)\n"
        report += "  Apps: \(s.enabledAppIDs.joined(separator: ", "))\n"

        return report
    }
}
