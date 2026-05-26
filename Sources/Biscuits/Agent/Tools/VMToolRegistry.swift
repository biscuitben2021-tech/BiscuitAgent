import Foundation
import os
#if canImport(Darwin)
import Darwin
#endif

// MARK: - VM CLI Tool Model

/// Describes a CLI tool installed (or installable) inside the Linux VM.
/// Each tool in the catalog can be detected, installed, and optionally exposed
/// to the agent as a callable tool via `VMCLIToolProvider`.
struct VMCLITool: Identifiable, Codable, Hashable {
    let id: String              // e.g. "claude-code"
    let binaryName: String      // e.g. "claude"
    let displayName: String     // e.g. "Claude Code"
    let description: String
    let category: String        // "ai", "dev", "system", "data", "lang", "util"
    let installCommand: String  // how to install it
    let usageTemplate: String   // default invocation pattern
    var isAgentUsable: Bool     // can the AI use this tool?
    let installDate: Date

    /// Whether the tool was detected as installed in the VM.
    var isInstalled: Bool = false

    // Custom decoder for backward compatibility — `isInstalled` may not exist
    // in older persisted JSON.
    private enum CodingKeys: String, CodingKey {
        case id, binaryName, displayName, description, category
        case installCommand, usageTemplate, isAgentUsable, installDate, isInstalled
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        binaryName = try c.decode(String.self, forKey: .binaryName)
        displayName = try c.decode(String.self, forKey: .displayName)
        description = try c.decode(String.self, forKey: .description)
        category = try c.decode(String.self, forKey: .category)
        installCommand = try c.decode(String.self, forKey: .installCommand)
        usageTemplate = try c.decode(String.self, forKey: .usageTemplate)
        isAgentUsable = try c.decode(Bool.self, forKey: .isAgentUsable)
        installDate = try c.decode(Date.self, forKey: .installDate)
        isInstalled = try c.decodeIfPresent(Bool.self, forKey: .isInstalled) ?? false
    }

    init(id: String, binaryName: String, displayName: String, description: String,
         category: String, installCommand: String, usageTemplate: String,
         isAgentUsable: Bool, installDate: Date, isInstalled: Bool = false) {
        self.id = id; self.binaryName = binaryName; self.displayName = displayName
        self.description = description; self.category = category
        self.installCommand = installCommand; self.usageTemplate = usageTemplate
        self.isAgentUsable = isAgentUsable; self.installDate = installDate
        self.isInstalled = isInstalled
    }

    // Hashable: use id only since it's the unique identifier.
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
    static func == (lhs: VMCLITool, rhs: VMCLITool) -> Bool { lhs.id == rhs.id }

    /// SF Symbol icon name for the category.
    var categoryIcon: String {
        switch category {
        case "ai":     return "brain"
        case "dev":    return "hammer"
        case "lang":   return "chevron.left.forwardslash.chevron.right"
        case "util":   return "wrench.and.screwdriver"
        case "data":   return "cylinder"
        case "system": return "gearshape"
        default:       return "shippingbox"
        }
    }

    /// Human-readable category label.
    var categoryLabel: String {
        switch category {
        case "ai":     return "AI Tools"
        case "dev":    return "Dev Tools"
        case "lang":   return "Languages"
        case "util":   return "Utilities"
        case "data":   return "Data"
        case "system": return "System"
        default:       return "Other"
        }
    }
}

// MARK: - VM Tool Registry

/// Tracks CLI tools installed in the Linux VM and exposes them as agent skills.
/// Maintains a bundled catalog of 30+ popular tools with descriptions and usage
/// templates. After install commands (`apk add`, `npm install -g`, etc.), the
/// registry re-scans to detect new binaries and register them as agent tools.
@MainActor
final class VMToolRegistry: ObservableObject {
    /// All tools from the catalog, with their installed/agent-usable state.
    @Published var catalogTools: [VMCLITool] = []
    /// Subset of catalog tools that are currently installed in the VM.
    @Published var installedTools: [VMCLITool] = []
    /// True while a scan is in progress.
    @Published var isScanning: Bool = false

    private weak var bridge: LinuxBridge?
    private weak var settingsStore: BiscuitsSettingsStore?

    /// Callback fired when the installed tools list changes (used by VMCLIToolProvider).
    var onInstalledToolsChanged: (() -> Void)?
    /// Callback for auto-generating skills when specific tools are detected.
    var onToolDetected: ((VMCLITool) -> Void)?

    private let registryURL: URL
    private let logger = Logger(subsystem: "com.biscuits.app", category: "vm-tool-registry")

    /// Patterns that indicate an install command was run.
    static let installPatterns: [String] = [
        "apk add", "apt install", "apt-get install",
        "npm install -g", "npm i -g",
        "pip install", "pip3 install",
        "cargo install",
        "gem install",
        "go install"
    ]

    init(bridge: LinuxBridge?, settingsStore: BiscuitsSettingsStore?) {
        self.bridge = bridge
        self.settingsStore = settingsStore
        self.registryURL = BiscuitsStorage.directory(named: "v2/VMTools")
            .appendingPathComponent("registry.json")
        self.catalogTools = Self.buildCatalog()
        loadPersistedState()
    }

    // MARK: - Scanning

    /// Scan the VM for all catalog binaries using `which`.
    func scanInstalledTools() async {
        guard let bridge = bridge else {
            logger.warning("VMToolRegistry: bridge is nil, cannot scan")
            return
        }
        isScanning = true
        defer { isScanning = false }

        logger.info("VMToolRegistry: scanning for installed tools...")

        // Collect all unique binary names from the catalog
        let binaryNames = Set(catalogTools.map(\.binaryName))

        // Build a single `which` command for efficiency
        let whichCommand = binaryNames.map { "which \($0) 2>/dev/null && echo FOUND_\($0) || true" }
            .joined(separator: "; ")

        let result = await bridge.exec(whichCommand, timeout: 30)
        let output = result.stdout

        // Parse which binaries were found
        var foundBinaries: Set<String> = []
        for line in output.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("FOUND_") {
                let binary = String(trimmed.dropFirst(6))
                foundBinaries.insert(binary)
            }
        }

        // Update catalog with installed state
        var newlyDetected: [VMCLITool] = []
        for i in catalogTools.indices {
            let wasInstalled = catalogTools[i].isInstalled
            catalogTools[i].isInstalled = foundBinaries.contains(catalogTools[i].binaryName)
            if catalogTools[i].isInstalled && !wasInstalled {
                newlyDetected.append(catalogTools[i])
            }
        }

        // Update installed tools list
        installedTools = catalogTools.filter(\.isInstalled)
        persistState()

        logger.info("VMToolRegistry: found \(self.installedTools.count) installed tools")

        // Notify listeners
        onInstalledToolsChanged?()

        // Fire detection callbacks for newly found tools
        for tool in newlyDetected {
            onToolDetected?(tool)
        }
    }

    /// After an install command, re-scan to detect new binaries.
    func detectNewInstalls(afterCommand command: String? = nil) async {
        await scanInstalledTools()
    }

    /// Check if a command looks like an install command.
    static func isInstallCommand(_ command: String) -> Bool {
        let lower = command.lowercased()
        return installPatterns.contains { lower.contains($0) }
    }

    // MARK: - Skill Auto-Generation

    /// Auto-generate a SKILL.md when a known tool is detected for the first time.
    /// Called from the `onToolDetected` callback wired in AppCoordinator.
    static func autoGenerateSkill(for tool: VMCLITool, skillStore: SkillStore) async {
        // Special handling for Claude Code
        if tool.id == "claude-code" {
            let manifest = SkillManifest(
                name: "delegate_to_claude_code",
                description: "Delegate complex multi-file coding tasks to Claude Code",
                triggerDescription: "When the user asks for complex multi-file refactoring, debugging sessions, code reviews, or test generation that would benefit from a dedicated coding agent.",
                keywords: ["claude", "code", "refactor", "debug", "review", "test", "multi-file"],
                category: "code",
                lineageType: .captured
            )
            let body = """
            # Use Claude Code for Complex Coding Tasks

            ## Trigger
            When the user asks for complex multi-file refactoring, debugging sessions,
            code reviews, or test generation that would benefit from a dedicated coding agent.

            ## Procedure
            1. Delegate through Biscuits' supervised worker: `claude_code_delegate`
               with `prompt`, `project_path`, and `use_git_branch: true`.
            2. Read the returned Claude output, git status, and git diff.
            3. Verify the change with tests/builds when possible.
            4. Report the branch/diff summary to the user for review.

            ## When NOT to Use
            - Simple single-file edits (use `code_edit` instead)
            - Non-coding tasks (use appropriate tools directly)
            """
            try? await skillStore.save(manifest: manifest, body: body)
            BiscuitsLog.vm.info("VMToolRegistry: auto-generated skill for Claude Code")
            return
        }

        // Generic skill generation for other known tools
        let manifest = SkillManifest(
            name: "use_\(tool.binaryName)",
            description: "Use \(tool.displayName) for \(tool.description.lowercased())",
            triggerDescription: "When the user asks to \(tool.description.lowercased())",
            keywords: [tool.binaryName, tool.displayName.lowercased()],
            category: tool.category == "ai" ? "code" : tool.category,
            lineageType: .captured
        )
        let body = """
        # Use \(tool.displayName)

        ## Trigger
        When the user asks to \(tool.description.lowercased()).

        ## Procedure
        1. Run: `vm_cli_\(tool.binaryName) {appropriate arguments}`
        2. Parse the output
        3. Present results to the user

        ## Examples
        - `vm_cli_\(tool.binaryName) \(tool.usageTemplate)`
        """
        try? await skillStore.save(manifest: manifest, body: body)
        BiscuitsLog.vm.info("VMToolRegistry: auto-generated skill for \(tool.displayName)")
    }

    // MARK: - Agent Usability

    /// Toggle whether a tool is available to the AI agent.
    func setAgentUsable(toolID: String, usable: Bool) {
        if let idx = catalogTools.firstIndex(where: { $0.id == toolID }) {
            catalogTools[idx].isAgentUsable = usable
        }
        installedTools = catalogTools.filter(\.isInstalled)
        persistState()
        onInstalledToolsChanged?()
    }

    // MARK: - Persistence

    private func persistState() {
        do {
            let encoder = BiscuitsStorage.makeEncoder()
            let data = try encoder.encode(catalogTools)
            do {
                let oldMask = umask(0o077)
                defer { umask(oldMask) }
                try data.write(to: registryURL, options: .atomic)
            }
            try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: registryURL.path)
        } catch {
            logger.error("VMToolRegistry: failed to persist state: \(error.localizedDescription)")
        }
    }

    private func loadPersistedState() {
        guard FileManager.default.fileExists(atPath: registryURL.path) else { return }
        do {
            let data = try Data(contentsOf: registryURL)
            let decoder = BiscuitsStorage.makeDecoder()
            let persisted = try decoder.decode([VMCLITool].self, from: data)

            // Merge persisted state into the catalog (catalog may have new entries
            // from app updates). Persisted state wins for isInstalled, isAgentUsable.
            // BUG FIX: use uniquingKeysWith to avoid a hard trap when the
            // persisted JSON contains duplicate IDs (corrupted file, partial
            // write from a crashed previous run).
            let persistedMap = Dictionary(persisted.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            for i in catalogTools.indices {
                if let saved = persistedMap[catalogTools[i].id] {
                    catalogTools[i].isInstalled = saved.isInstalled
                    catalogTools[i].isAgentUsable = saved.isAgentUsable
                }
            }
            installedTools = catalogTools.filter(\.isInstalled)
        } catch {
            logger.error("VMToolRegistry: failed to load persisted state: \(error.localizedDescription)")
        }
    }

    // MARK: - Bundled Catalog

    /// Build the hardcoded catalog of 30+ popular CLI tools.
    private static func buildCatalog() -> [VMCLITool] {
        let now = Date()
        return [
            // AI Tools
            VMCLITool(
                id: "claude-code", binaryName: "claude",
                displayName: "Claude Code",
                description: "Anthropic's AI coding agent -- delegates complex multi-file coding tasks",
                category: "ai", installCommand: "npm install -g @anthropic-ai/claude-code",
                usageTemplate: "claude \"{task description}\"",
                isAgentUsable: true, installDate: now
            ),
            VMCLITool(
                id: "aider", binaryName: "aider",
                displayName: "Aider",
                description: "AI pair programming in the terminal",
                category: "ai", installCommand: "pip install aider-chat",
                usageTemplate: "aider --message \"{task}\"",
                isAgentUsable: true, installDate: now
            ),
            VMCLITool(
                id: "ollama", binaryName: "ollama",
                displayName: "Ollama CLI",
                description: "Run large language models locally",
                category: "ai", installCommand: "curl -fsSL https://ollama.ai/install.sh | sh",
                usageTemplate: "ollama run {model} \"{prompt}\"",
                isAgentUsable: true, installDate: now
            ),

            // Dev Tools
            VMCLITool(
                id: "gh", binaryName: "gh",
                displayName: "GitHub CLI",
                description: "Work with GitHub from the command line -- repos, PRs, issues, releases",
                category: "dev", installCommand: "apk add github-cli",
                usageTemplate: "gh {subcommand}",
                isAgentUsable: true, installDate: now
            ),
            VMCLITool(
                id: "glab", binaryName: "glab",
                displayName: "GitLab CLI",
                description: "Work with GitLab from the command line",
                category: "dev", installCommand: "apk add glab",
                usageTemplate: "glab {subcommand}",
                isAgentUsable: true, installDate: now
            ),
            VMCLITool(
                id: "docker", binaryName: "docker",
                displayName: "Docker",
                description: "Container runtime -- build, run, and manage containers",
                category: "dev", installCommand: "apk add docker",
                usageTemplate: "docker {subcommand}",
                isAgentUsable: true, installDate: now
            ),
            VMCLITool(
                id: "kubectl", binaryName: "kubectl",
                displayName: "kubectl",
                description: "Kubernetes command-line tool for cluster management",
                category: "dev", installCommand: "apk add kubectl",
                usageTemplate: "kubectl {subcommand}",
                isAgentUsable: true, installDate: now
            ),
            VMCLITool(
                id: "terraform", binaryName: "terraform",
                displayName: "Terraform",
                description: "Infrastructure as code -- provision and manage cloud resources",
                category: "dev", installCommand: "apk add terraform",
                usageTemplate: "terraform {subcommand}",
                isAgentUsable: true, installDate: now
            ),
            VMCLITool(
                id: "helm", binaryName: "helm",
                displayName: "Helm",
                description: "Kubernetes package manager",
                category: "dev", installCommand: "apk add helm",
                usageTemplate: "helm {subcommand}",
                isAgentUsable: true, installDate: now
            ),

            // Languages
            VMCLITool(
                id: "node", binaryName: "node",
                displayName: "Node.js",
                description: "JavaScript runtime built on V8",
                category: "lang", installCommand: "apk add nodejs npm",
                usageTemplate: "node {script.js}",
                isAgentUsable: false, installDate: now
            ),
            VMCLITool(
                id: "npm", binaryName: "npm",
                displayName: "npm",
                description: "Node.js package manager",
                category: "lang", installCommand: "apk add npm",
                usageTemplate: "npm {subcommand}",
                isAgentUsable: true, installDate: now
            ),
            VMCLITool(
                id: "npx", binaryName: "npx",
                displayName: "npx",
                description: "Execute npm packages without installing globally",
                category: "lang", installCommand: "apk add npm",
                usageTemplate: "npx {package} {args}",
                isAgentUsable: true, installDate: now
            ),
            VMCLITool(
                id: "python3", binaryName: "python3",
                displayName: "Python 3",
                description: "Python programming language interpreter",
                category: "lang", installCommand: "apk add python3",
                usageTemplate: "python3 {script.py}",
                isAgentUsable: false, installDate: now
            ),
            VMCLITool(
                id: "pip", binaryName: "pip3",
                displayName: "pip",
                description: "Python package installer",
                category: "lang", installCommand: "apk add py3-pip",
                usageTemplate: "pip3 install {package}",
                isAgentUsable: true, installDate: now
            ),
            VMCLITool(
                id: "go", binaryName: "go",
                displayName: "Go",
                description: "Go programming language compiler and tools",
                category: "lang", installCommand: "apk add go",
                usageTemplate: "go {subcommand}",
                isAgentUsable: false, installDate: now
            ),
            VMCLITool(
                id: "rustc", binaryName: "rustc",
                displayName: "Rust Compiler",
                description: "Rust programming language compiler",
                category: "lang", installCommand: "apk add rust",
                usageTemplate: "rustc {source.rs}",
                isAgentUsable: false, installDate: now
            ),
            VMCLITool(
                id: "cargo", binaryName: "cargo",
                displayName: "Cargo",
                description: "Rust package manager and build tool",
                category: "lang", installCommand: "apk add cargo",
                usageTemplate: "cargo {subcommand}",
                isAgentUsable: true, installDate: now
            ),
            VMCLITool(
                id: "ruby", binaryName: "ruby",
                displayName: "Ruby",
                description: "Ruby programming language interpreter",
                category: "lang", installCommand: "apk add ruby",
                usageTemplate: "ruby {script.rb}",
                isAgentUsable: false, installDate: now
            ),
            VMCLITool(
                id: "gem", binaryName: "gem",
                displayName: "RubyGems",
                description: "Ruby package manager",
                category: "lang", installCommand: "apk add ruby",
                usageTemplate: "gem install {package}",
                isAgentUsable: true, installDate: now
            ),
            VMCLITool(
                id: "java", binaryName: "java",
                displayName: "Java",
                description: "Java runtime environment",
                category: "lang", installCommand: "apk add openjdk17",
                usageTemplate: "java -jar {file.jar}",
                isAgentUsable: false, installDate: now
            ),
            VMCLITool(
                id: "javac", binaryName: "javac",
                displayName: "Java Compiler",
                description: "Java source compiler",
                category: "lang", installCommand: "apk add openjdk17",
                usageTemplate: "javac {Source.java}",
                isAgentUsable: false, installDate: now
            ),

            // Utilities
            VMCLITool(
                id: "jq", binaryName: "jq",
                displayName: "jq",
                description: "Lightweight command-line JSON processor",
                category: "util", installCommand: "apk add jq",
                usageTemplate: "jq '{filter}' {file.json}",
                isAgentUsable: true, installDate: now
            ),
            VMCLITool(
                id: "yq", binaryName: "yq",
                displayName: "yq",
                description: "Command-line YAML/XML/TOML processor (like jq for YAML)",
                category: "util", installCommand: "apk add yq",
                usageTemplate: "yq '{filter}' {file.yaml}",
                isAgentUsable: true, installDate: now
            ),
            VMCLITool(
                id: "rg", binaryName: "rg",
                displayName: "ripgrep",
                description: "Blazing fast recursive text search (grep replacement)",
                category: "util", installCommand: "apk add ripgrep",
                usageTemplate: "rg \"{pattern}\" {path}",
                isAgentUsable: true, installDate: now
            ),
            VMCLITool(
                id: "fzf", binaryName: "fzf",
                displayName: "fzf",
                description: "Fuzzy finder for the command line",
                category: "util", installCommand: "apk add fzf",
                usageTemplate: "fzf --query \"{search}\"",
                isAgentUsable: false, installDate: now
            ),
            VMCLITool(
                id: "bat", binaryName: "bat",
                displayName: "bat",
                description: "Cat replacement with syntax highlighting and git integration",
                category: "util", installCommand: "apk add bat",
                usageTemplate: "bat {file}",
                isAgentUsable: true, installDate: now
            ),
            VMCLITool(
                id: "eza", binaryName: "eza",
                displayName: "eza",
                description: "Modern ls replacement with colors and git integration",
                category: "util", installCommand: "apk add eza",
                usageTemplate: "eza -la {path}",
                isAgentUsable: true, installDate: now
            ),
            VMCLITool(
                id: "fd", binaryName: "fd",
                displayName: "fd",
                description: "Simple, fast alternative to find",
                category: "util", installCommand: "apk add fd",
                usageTemplate: "fd \"{pattern}\" {path}",
                isAgentUsable: true, installDate: now
            ),
            VMCLITool(
                id: "curl", binaryName: "curl",
                displayName: "curl",
                description: "Transfer data with URLs -- HTTP, FTP, and more",
                category: "util", installCommand: "apk add curl",
                usageTemplate: "curl {url}",
                isAgentUsable: true, installDate: now
            ),
            VMCLITool(
                id: "wget", binaryName: "wget",
                displayName: "wget",
                description: "Non-interactive network downloader",
                category: "util", installCommand: "apk add wget",
                usageTemplate: "wget {url}",
                isAgentUsable: true, installDate: now
            ),
            VMCLITool(
                id: "httpie", binaryName: "http",
                displayName: "HTTPie",
                description: "User-friendly HTTP client with JSON support",
                category: "util", installCommand: "pip install httpie",
                usageTemplate: "http {method} {url}",
                isAgentUsable: true, installDate: now
            ),
            VMCLITool(
                id: "tmux", binaryName: "tmux",
                displayName: "tmux",
                description: "Terminal multiplexer -- multiple sessions in one terminal",
                category: "util", installCommand: "apk add tmux",
                usageTemplate: "tmux {subcommand}",
                isAgentUsable: false, installDate: now
            ),
            VMCLITool(
                id: "screen", binaryName: "screen",
                displayName: "GNU Screen",
                description: "Terminal multiplexer",
                category: "util", installCommand: "apk add screen",
                usageTemplate: "screen {subcommand}",
                isAgentUsable: false, installDate: now
            ),

            // Data
            VMCLITool(
                id: "sqlite3", binaryName: "sqlite3",
                displayName: "SQLite3",
                description: "Command-line interface for SQLite databases",
                category: "data", installCommand: "apk add sqlite",
                usageTemplate: "sqlite3 {database.db} \"{query}\"",
                isAgentUsable: true, installDate: now
            ),
            VMCLITool(
                id: "psql", binaryName: "psql",
                displayName: "psql",
                description: "PostgreSQL interactive terminal",
                category: "data", installCommand: "apk add postgresql-client",
                usageTemplate: "psql -h {host} -U {user} -d {database}",
                isAgentUsable: true, installDate: now
            ),
            VMCLITool(
                id: "mongosh", binaryName: "mongosh",
                displayName: "mongosh",
                description: "MongoDB Shell -- query and manage MongoDB databases",
                category: "data", installCommand: "npm install -g mongosh",
                usageTemplate: "mongosh {connection_string}",
                isAgentUsable: true, installDate: now
            ),
            VMCLITool(
                id: "redis-cli", binaryName: "redis-cli",
                displayName: "redis-cli",
                description: "Redis command-line interface",
                category: "data", installCommand: "apk add redis",
                usageTemplate: "redis-cli -h {host} {command}",
                isAgentUsable: true, installDate: now
            ),
            VMCLITool(
                id: "mysql", binaryName: "mysql",
                displayName: "MySQL Client",
                description: "MySQL/MariaDB command-line client",
                category: "data", installCommand: "apk add mariadb-client",
                usageTemplate: "mysql -h {host} -u {user} -p {database}",
                isAgentUsable: true, installDate: now
            ),
        ]
    }
}
