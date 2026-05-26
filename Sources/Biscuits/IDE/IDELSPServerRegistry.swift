// IDELSPServerRegistry.swift — Map language IDs to server binaries and
// manage lazy-start + idle-eviction of server processes.
// Location: Sources/Biscuits/v2/IDE/
//
// The registry is the one place that knows "where are the language server
// binaries on disk" — for v2 that's the host Mac. If a required binary is
// missing, the relevant language quietly degrades to "no squiggles" so the
// editor stays usable even when the user hasn't installed all optional
// toolchains.
//
// Idle eviction: each server has a per-language `maxIdleSeconds` window.
// When the last `didClose` for that language arrives, a delayed task fires;
// if no new `didOpen` has come in by then, the server is shut down.
// rust-analyzer and clangd get a longer window because their cold start is
// multi-second. Everyone else: 60s.
//
// Threading: `actor` — mutates server bookkeeping under a serial executor.

import Foundation

actor IDELSPServerRegistry {

    // MARK: - Binary spec

    struct ServerBinarySpec {
        /// Absolute path to the binary on the host. Nil means "search $PATH".
        let path: String?
        /// Arguments to pass at spawn time.
        let args: [String]
        /// Seconds of inactivity before we kill the server.
        let maxIdleSeconds: TimeInterval
        /// `true` if a missing binary should log at `.warn` (we think the
        /// user probably has it — Python), `false` for `.debug` (user might
        /// not have it — rust-analyzer).
        let commonToolchain: Bool
    }

    // MARK: - Registry entry (single source of truth)

    /// One row of the language registry. Every property the language stack
    /// needs is captured in this struct, and `allRegistered` below is the
    /// SINGLE SOURCE OF TRUTH for every per-language fact (binary name,
    /// args, idle window, install hint). `serverBinaries`, `canonicalFilenames`,
    /// and `installCommands` are derived from `allRegistered` so adding a
    /// new language is a single-line change instead of editing three
    /// dictionaries (and forgetting one of them, which used to silently
    /// drop the language until a runtime probe).
    ///
    /// Swift is special-cased — it has no entry here because the binary is
    /// resolved through `xcrun sourcekit-lsp`, not a fixed path. The
    /// consistency check (`IDELSPRegistryConsistencyCheck`) treats Swift as
    /// the one allowed deviation.
    struct LanguageRegistryEntry {
        let language: String
        let binaryName: String
        let spec: ServerBinarySpec
        /// One-line install hint surfaced in the doctor view. Use
        /// platform-appropriate Homebrew or npm/cargo/coursier as the canonical
        /// install vector — users on macOS overwhelmingly install through one
        /// of those three. Empty string means "no canonical install command;
        /// see upstream docs".
        let installCommand: String
    }

    /// Single source of truth. Edit this list to add, remove, or modify a
    /// language — every other registry-level dictionary derives from it.
    ///
    /// IMPORTANT: the original 8 languages (python, typescript, javascript,
    /// rust, go, c, cpp, swift) MUST NOT change observable behaviour. The
    /// derived dictionaries below produce byte-identical contents to the
    /// pre-refactor literals for those 8.
    static let allRegistered: [LanguageRegistryEntry] = [
        // ───── Original 8 — DO NOT MUTATE ─────
        .init(language: "python",     binaryName: "pyright-langserver",
              spec: .init(path: nil, args: ["--stdio"],          maxIdleSeconds: 60,  commonToolchain: true),
              installCommand: "npm install -g pyright"),
        .init(language: "typescript", binaryName: "vtsls",
              spec: .init(path: nil, args: ["--stdio"],          maxIdleSeconds: 60,  commonToolchain: true),
              installCommand: "npm install -g @vtsls/language-server"),
        .init(language: "javascript", binaryName: "vtsls",
              spec: .init(path: nil, args: ["--stdio"],          maxIdleSeconds: 60,  commonToolchain: true),
              installCommand: "npm install -g @vtsls/language-server"),
        .init(language: "rust",       binaryName: "rust-analyzer",
              spec: .init(path: nil, args: [],                   maxIdleSeconds: 120, commonToolchain: false),
              installCommand: "brew install rust-analyzer"),
        .init(language: "go",         binaryName: "gopls",
              spec: .init(path: nil, args: [],                   maxIdleSeconds: 60,  commonToolchain: false),
              installCommand: "go install golang.org/x/tools/gopls@latest"),
        .init(language: "c",          binaryName: "clangd",
              spec: .init(path: nil, args: ["--background-index"], maxIdleSeconds: 120, commonToolchain: false),
              installCommand: "brew install llvm"),
        .init(language: "cpp",        binaryName: "clangd",
              spec: .init(path: nil, args: ["--background-index"], maxIdleSeconds: 120, commonToolchain: false),
              installCommand: "brew install llvm"),
        // Swift is handled in `binaryPath(for:)` via `xcrun sourcekit-lsp`,
        // so it is intentionally absent from this list. The consistency
        // checker special-cases swift to match.

        // ───── Added 20 ─────
        .init(language: "ruby",       binaryName: "ruby-lsp",
              spec: .init(path: nil, args: [],                                       maxIdleSeconds: 60,  commonToolchain: false),
              installCommand: "gem install ruby-lsp"),
        .init(language: "java",       binaryName: "jdtls",
              spec: .init(path: nil, args: [],                                       maxIdleSeconds: 120, commonToolchain: false),
              installCommand: "brew install jdtls"),
        .init(language: "kotlin",     binaryName: "kotlin-language-server",
              spec: .init(path: nil, args: [],                                       maxIdleSeconds: 120, commonToolchain: false),
              installCommand: "brew install kotlin-language-server"),
        .init(language: "php",        binaryName: "intelephense",
              spec: .init(path: nil, args: ["--stdio"],                              maxIdleSeconds: 60,  commonToolchain: false),
              installCommand: "npm install -g intelephense"),
        .init(language: "lua",        binaryName: "lua-language-server",
              spec: .init(path: nil, args: [],                                       maxIdleSeconds: 60,  commonToolchain: false),
              installCommand: "brew install lua-language-server"),
        .init(language: "bash",       binaryName: "bash-language-server",
              spec: .init(path: nil, args: ["start"],                                maxIdleSeconds: 60,  commonToolchain: true),
              installCommand: "npm install -g bash-language-server"),
        .init(language: "html",       binaryName: "vscode-html-language-server",
              spec: .init(path: nil, args: ["--stdio"],                              maxIdleSeconds: 60,  commonToolchain: false),
              installCommand: "npm install -g vscode-langservers-extracted"),
        .init(language: "css",        binaryName: "vscode-css-language-server",
              spec: .init(path: nil, args: ["--stdio"],                              maxIdleSeconds: 60,  commonToolchain: false),
              installCommand: "npm install -g vscode-langservers-extracted"),
        .init(language: "json",       binaryName: "vscode-json-language-server",
              spec: .init(path: nil, args: ["--stdio"],                              maxIdleSeconds: 60,  commonToolchain: false),
              installCommand: "npm install -g vscode-langservers-extracted"),
        // yaml-language-server: upstream README explicitly recommends
        // `--stdio` for stdio mode (siblings html/css/json from the same
        // ecosystem also use --stdio). The previous empty args list relied
        // on the server's TTY-detection fallback which is fragile across
        // package versions; prefer the explicit flag.
        .init(language: "yaml",       binaryName: "yaml-language-server",
              spec: .init(path: nil, args: ["--stdio"],                              maxIdleSeconds: 60,  commonToolchain: false),
              installCommand: "npm install -g yaml-language-server"),
        .init(language: "dart",       binaryName: "dart",
              spec: .init(path: nil, args: ["language-server", "--protocol=lsp"],    maxIdleSeconds: 60,  commonToolchain: false),
              installCommand: "brew install dart"),
        .init(language: "zig",        binaryName: "zls",
              spec: .init(path: nil, args: [],                                       maxIdleSeconds: 60,  commonToolchain: false),
              installCommand: "brew install zls"),
        .init(language: "elixir",     binaryName: "elixir-ls",
              spec: .init(path: nil, args: [],                                       maxIdleSeconds: 120, commonToolchain: false),
              installCommand: "brew install elixir-ls"),
        .init(language: "haskell",    binaryName: "haskell-language-server-wrapper",
              spec: .init(path: nil, args: ["--lsp"],                                maxIdleSeconds: 120, commonToolchain: false),
              installCommand: "ghcup install hls"),
        .init(language: "scala",      binaryName: "metals",
              spec: .init(path: nil, args: [],                                       maxIdleSeconds: 120, commonToolchain: false),
              installCommand: "cs install metals"),
        .init(language: "ocaml",      binaryName: "ocamllsp",
              spec: .init(path: nil, args: [],                                       maxIdleSeconds: 60,  commonToolchain: false),
              installCommand: "opam install ocaml-lsp-server"),
        .init(language: "markdown",   binaryName: "marksman",
              spec: .init(path: nil, args: ["server"],                               maxIdleSeconds: 60,  commonToolchain: false),
              installCommand: "brew install marksman"),
        .init(language: "terraform",  binaryName: "terraform-ls",
              spec: .init(path: nil, args: ["serve"],                                maxIdleSeconds: 60,  commonToolchain: false),
              installCommand: "brew install hashicorp/tap/terraform-ls"),
        .init(language: "nix",        binaryName: "nil",
              spec: .init(path: nil, args: [],                                       maxIdleSeconds: 60,  commonToolchain: false),
              installCommand: "nix profile install nixpkgs#nil"),
        .init(language: "vue",        binaryName: "vue-language-server",
              spec: .init(path: nil, args: ["--stdio"],                              maxIdleSeconds: 60,  commonToolchain: false),
              installCommand: "npm install -g @vue/language-server"),
    ]

    /// Mapping from language ID to its binary spec. Derived from `allRegistered`.
    /// The `path` values default to `/usr/local/lib/lsp-servers/` (matching
    /// the LSP plan) but we also accept a `$PATH` lookup when the path is nil.
    /// v2 runs on the host Mac, so Homebrew-installed binaries are the most
    /// common install path.
    static let serverBinaries: [String: ServerBinarySpec] = {
        var out: [String: ServerBinarySpec] = [:]
        for entry in allRegistered {
            out[entry.language] = entry.spec
        }
        return out
    }()

    /// Canonical filenames the registry looks for. Derived from `allRegistered`.
    /// The registry tries `/usr/local/lib/lsp-servers/<name>` first (matching
    /// the LSP plan's bundled layout), then falls back to a PATH search.
    private static let canonicalFilenames: [String: String] = {
        var out: [String: String] = [:]
        for entry in allRegistered {
            out[entry.language] = entry.binaryName
        }
        return out
    }()

    /// Per-language one-line install hint surfaced by the doctor view.
    /// Derived from `allRegistered`.
    static let installCommands: [String: String] = {
        var out: [String: String] = [:]
        for entry in allRegistered {
            out[entry.language] = entry.installCommand
        }
        return out
    }()

    // MARK: - Active servers

    private var servers: [String: IDELSPServerProcess] = [:]
    private var idleTimers: [String: Task<Void, Never>] = [:]

    /// Track how many documents are currently `didOpen`ed per language. When
    /// the count drops to zero, schedule the idle timer. A fresh `didOpen`
    /// cancels it.
    private var openDocumentCount: [String: Int] = [:]

    // MARK: - Init

    init() {
        // DEBUG-only: trip a precondition immediately if `allRegistered`,
        // the derived dictionaries, and `LanguageID.from(path:)` ever drift
        // apart. Adding a new language is a single edit to `allRegistered`
        // — the consistency checker enforces that the rest of the data
        // model agrees. Production builds skip this entirely (zero cost).
        IDELSPRegistryConsistencyCheck.runDebugAssertion()
    }

    // MARK: - Public API

    /// Get the running server for a language, or `nil` if none. Used by the
    /// language server client to check if a server is up before sending a
    /// request.
    func server(for language: String) -> IDELSPServerProcess? {
        servers[language]
    }

    /// Start a server if one isn't already running. Returns nil if the
    /// binary isn't installed — callers should silently skip and log.
    func startIfNeeded(
        language: String,
        workspaceRoot: URL,
        onNotification: @escaping (LSPMessage) -> Void
    ) async throws -> IDELSPServerProcess? {
        if let existing = servers[language] { return existing }

        guard let path = Self.binaryPath(for: language) else {
            // Binary not installed — log at the spec-recommended verbosity.
            let spec = Self.serverBinaries[language]
            if spec?.commonToolchain == true {
                BiscuitsLog.vm.warning("No LSP binary for \(language, privacy: .public); skipping.")
            } else {
                BiscuitsLog.vm.debug("No LSP binary for \(language, privacy: .public); skipping.")
            }
            return nil
        }
        let args = Self.serverBinaries[language]?.args ?? []
        let process = IDELSPServerProcess(language: language, executable: path)
        await process.setOnNotification(onNotification)

        let language = language  // capture for closure
        await process.setOnTerminated { [weak self] code in
            Task { [weak self] in
                await self?.handleTerminated(language: language, code: code)
            }
        }

        try await process.start(arguments: args, workingDirectory: workspaceRoot)
        do {
            try await process.performInitializeHandshake(
                workspaceRoot: workspaceRoot,
                clientCapabilities: Self.clientCapabilities
            )
        } catch {
            // BUG FIX: previously a handshake failure left the spawned
            // subprocess running — the IDELSPServerProcess instance was
            // never put into `servers[language]`, so no later teardown
            // could find it. Every retry would spawn another orphan.
            // Tear down the process explicitly before rethrowing.
            await process.stop()
            throw error
        }
        servers[language] = process
        openDocumentCount[language] = 0
        return process
    }

    /// Increment the open-document count for a language and cancel any
    /// pending idle timer.
    func didOpenDocument(language: String) {
        openDocumentCount[language, default: 0] += 1
        idleTimers[language]?.cancel()
        idleTimers.removeValue(forKey: language)
    }

    /// Decrement the open-document count. When it hits zero, schedule the
    /// idle eviction task.
    func didCloseDocument(language: String) {
        let current = openDocumentCount[language] ?? 0
        let next = max(0, current - 1)
        openDocumentCount[language] = next
        guard next == 0 else { return }
        scheduleIdleEviction(language: language)
    }

    /// Return `(language, rss)` pairs for every running server. The RSS is
    /// estimated from `ps` — used by the observability panel. Heavy-ish so
    /// don't call on the hot path.
    func runningServersForDebug() -> [(language: String, pid: Int32)] {
        servers.compactMap { key, _ in
            // We don't have direct access to the pid without exposing it
            // from the server process actor; emit language-only for now.
            // Expand when Phase 5 observability lands.
            return (key, 0)
        }
    }

    /// Probe every registered language and report whether its binary
    /// resolves on the host. Safe to call from any thread — if called
    /// on the main thread, the subprocess work is dispatched to a
    /// background queue internally to avoid the `runCapturingSync`
    /// precondition crash.
    ///
    /// Used by the LSP doctor view and --lsp-smoke CLI.
    static func diagnoseInstalledServers() -> [IDELSPInstallStatus] {
        // BUG FIX (CRITICAL): binaryPath → runCapturingSync has
        // precondition(!Thread.isMainThread). The old implementation
        // was called from @MainActor LSPSmokeTest.runAndExit(), causing
        // an immediate precondition crash. If we're on the main thread,
        // bounce the work to a background queue.
        if Thread.isMainThread {
            var result: [IDELSPInstallStatus] = []
            let sem = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                result = _diagnoseInstalledServersImpl()
                sem.signal()
            }
            sem.wait()
            return result
        }
        return _diagnoseInstalledServersImpl()
    }

    private static func _diagnoseInstalledServersImpl() -> [IDELSPInstallStatus] {
        var out: [IDELSPInstallStatus] = []

        // Swift: special-case lookup through xcrun.
        let swiftPath = binaryPath(for: "swift")
        out.append(IDELSPInstallStatus(
            language: "swift",
            binary: "sourcekit-lsp (via xcrun)",
            installed: swiftPath != nil,
            resolvedPath: swiftPath,
            installCommand: "xcode-select --install"
        ))

        // Every other language flows through the registry derived dictionaries.
        for entry in allRegistered {
            let path = binaryPath(for: entry.language)
            out.append(IDELSPInstallStatus(
                language: entry.language,
                binary: entry.binaryName,
                installed: path != nil,
                resolvedPath: path,
                installCommand: entry.installCommand
            ))
        }

        // Stable alphabetical order so callers (UI, smoke tests, telemetry)
        // see deterministic output.
        return out.sorted { $0.language < $1.language }
    }

    /// Immediately stop all running servers. Called when the LSP subsystem
    /// is being shut down (user toggled `enableLSP` off, app is quitting).
    func stopAll() async {
        let frozen = servers
        servers.removeAll()
        for (_, timer) in idleTimers { timer.cancel() }
        idleTimers.removeAll()
        openDocumentCount.removeAll()
        for (_, server) in frozen {
            await server.performShutdown()
            await server.stop()
        }
    }

    // MARK: - Internal

    private func scheduleIdleEviction(language: String) {
        idleTimers[language]?.cancel()
        let spec = Self.serverBinaries[language]
        let seconds = spec?.maxIdleSeconds ?? 60
        let task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.evictIdle(language: language)
        }
        idleTimers[language] = task
    }

    private func evictIdle(language: String) async {
        guard (openDocumentCount[language] ?? 0) == 0 else { return }
        guard let server = servers.removeValue(forKey: language) else { return }
        idleTimers.removeValue(forKey: language)
        openDocumentCount.removeValue(forKey: language)
        await server.performShutdown()
        await server.stop()
        BiscuitsLog.vm.info("LSP server evicted (idle): \(language, privacy: .public)")
    }

    private func handleTerminated(language: String, code: Int32) {
        servers.removeValue(forKey: language)
        idleTimers[language]?.cancel()
        idleTimers.removeValue(forKey: language)
        if code != 0 {
            BiscuitsLog.vm.warning("LSP server \(language, privacy: .public) exited with code \(code)")
        }
    }

    // MARK: - Binary lookup

    /// In-memory cache of `binaryPath(for:)` results keyed by language.
    /// Populated on first lookup; held for the lifetime of the process so
    /// repeated calls (diagnose-installed-servers loop, eval `--lsp-smoke`,
    /// per-document didOpen) don't reshell every time. Binaries don't
    /// change during an app session — if the user updates their toolchain
    /// they restart the app anyway.
    ///
    /// BUG FIX (actor blockage from synchronous subprocess spawns):
    /// `runCapturingSync` is `nonisolated static` but synchronously waits
    /// on the spawned process to exit. Calling it from an `actor` method
    /// blocks the actor's serial executor (~50ms per `which` lookup,
    /// ~2s for the first `xcrun -f`). The cache collapses N invocations
    /// per language into one.
    private static let _binaryPathCacheLock = NSLock()
    private static var _binaryPathCache: [String: String?] = [:]

    /// Resolve the absolute path to the language server binary for a given
    /// language. Tries the LSP plan's canonical install dir first, then a
    /// PATH search, then returns nil. Memoised — see the cache's doc-comment.
    static func binaryPath(for language: String) -> String? {
        _binaryPathCacheLock.lock()
        if let cached = _binaryPathCache[language] {
            _binaryPathCacheLock.unlock()
            return cached
        }
        _binaryPathCacheLock.unlock()

        let resolved: String? = {
            if language == "swift" {
                // sourcekit-lsp ships with Xcode / the Swift toolchain. Shell
                // out to `xcrun` so the user's active toolchain is respected.
                #if os(macOS)
                return resolveViaXcrun(tool: "sourcekit-lsp")
                #else
                return nil
                #endif
            }
            guard let filename = canonicalFilenames[language] else { return nil }
            let bundled = "/usr/local/lib/lsp-servers/\(filename)"
            if FileManager.default.isExecutableFile(atPath: bundled) {
                return bundled
            }
            return resolveViaPath(filename: filename)
        }()

        _binaryPathCacheLock.lock()
        _binaryPathCache[language] = resolved
        _binaryPathCacheLock.unlock()
        return resolved
    }

    /// Look up a filename on `$PATH`. Uses `which` under the hood because
    /// a pure-Swift implementation would need to parse PATH and test every
    /// candidate — `which` does the right thing for us.
    private static func resolveViaPath(filename: String) -> String? {
        runAndCapture(launchPath: "/usr/bin/env", arguments: ["which", filename])
    }

    /// Use `/usr/bin/xcrun -f` to resolve a Swift-toolchain tool name. This
    /// picks up whatever Xcode or Swift toolchain the user has active.
    private static func resolveViaXcrun(tool: String) -> String? {
        runAndCapture(launchPath: "/usr/bin/xcrun", arguments: ["-f", tool])
    }

    /// Synchronously run a helper command and capture its trimmed stdout.
    /// Returns nil on non-zero exit. Safe to call from the registry init.
    ///
    /// The previous implementation hand-rolled a stdout+stderr drain pair
    /// using `readabilityHandler` callbacks (fix #128). That pattern is now
    /// centralised in `ProcessRunner.runCapturingSync`, which implements the
    /// canonical concurrent-drain contract — same defence posture as every
    /// other one-shot subprocess in the codebase. The `_DataAccumulator`
    /// helper that previously lived here is retired alongside the
    /// hand-rolled drain.
    private static func runAndCapture(launchPath: String, arguments: [String]) -> String? {
        let result = ProcessRunner.runCapturingSync(
            executable: launchPath,
            arguments: arguments
        )
        guard result.exitCode == 0 else { return nil }
        let trimmed = result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - Capabilities advertised on `initialize`

    /// Minimal client capabilities we claim. Kept tight — the agent's tools
    /// use only hover, definition, references, symbols, diagnostics, rename,
    /// and code actions. We deliberately do NOT claim completion support to
    /// save the token budget; real-time autocomplete is on a future phase
    /// per the LSP plan's §0 "DO NOT" list.
    static let clientCapabilities: [String: Any] = [
        "textDocument": [
            "hover": [
                "contentFormat": ["markdown", "plaintext"]
            ],
            "definition": [:],
            "references": [:],
            "documentSymbol": [
                "hierarchicalDocumentSymbolSupport": true
            ],
            "publishDiagnostics": [
                "relatedInformation": true
            ],
            "rename": [
                "prepareSupport": false
            ],
            "codeAction": [:]
        ],
        "workspace": [
            "workspaceFolders": true,
            "symbol": [:]
        ]
    ]
}

// MARK: - Server process extensions

extension IDELSPServerProcess {
    func setOnNotification(_ handler: @escaping (LSPMessage) -> Void) {
        self.onNotification = handler
    }

    func setOnTerminated(_ handler: @escaping (Int32) -> Void) {
        self.onTerminated = handler
    }
}

// MARK: - Install status

/// Result of probing a single language's binary. Surfaced by the LSP
/// doctor view, the consistency checker, and the `--lsp-smoke` eval flag.
/// Pure value type so it can cross actor boundaries without ceremony.
struct IDELSPInstallStatus: Identifiable, Hashable {
    var id: String { language }
    let language: String
    let binary: String
    let installed: Bool
    let resolvedPath: String?
    let installCommand: String
}
