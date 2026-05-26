import Foundation

/// Builds the workspace subsystem: the Linux VM bridge that backs everything,
/// the WorkspaceOrganizer (so generated files land under /root/Workspace/<Kind>/
/// instead of a flat /root/ dump), every VM app (files / browser / notes / IDE
/// / terminal / linux / images / history), edit-history snapshot capture,
/// chat auto-save, visualization + universal export, and clipboard sync.
///
/// Registers each VM app and workspace tool with `chat.toolRouter`, builds the
/// `VMAppAdapterRegistry` for classifying adapters, and stores the bridge on
/// `vmState`.
@MainActor
struct WorkspaceBootstrap {
    struct Bundle {
        let workspaceOrganizer: WorkspaceOrganizer
        let filesApp: VMFilesApp
        let browserApp: VMBrowserApp
        let browserUseApp: VMBrowserUseApp
        let notesApp: VMNotesApp
        let codeApp: VMIDEApp
        let terminalApp: VMTerminalApp
        let linuxApp: VMLinuxApp
        let imageApp: VMImageApp
        let historyApp: VMHistoryApp
        let databaseApp: VMDatabaseApp
        let snapshotStore: EditSnapshotStore?
        let snapshotCapture: EditSnapshotCapture?
        let chatAutoSaver: ChatAutoSaver
        let workspaceTool: WorkspaceTool
        let visualizationTool: VisualizationTool
        let spreadsheetTool: SpreadsheetTool
        let branchTracker: BranchTracker
        let workspaceFolderManager: WorkspaceFolderManager
        let clipboardSync: ClipboardSyncManager
        let adapterRegistry: VMAppAdapterRegistry
        let codebaseIndexer: CodebaseIndexer?
        /// LSP subsystem — actor that manages the host-side language server
        /// processes and exposes the agent-facing MCP tools.
        let languageServer: IDELanguageServer
        /// LSP tool provider — registered with `chat.toolRouter` so the
        /// agent can call `lsp_*` tools.
        let lspApp: VMLSPApp
    }

    // See `MemoryBootstrap` for the rationale on the sync (not `async`)
    // signature: `AppCoordinator.init` must be synchronous because
    // `@StateObject` requires it.
    static func build(
        vmState: VMState,
        settingsStore: BiscuitsSettingsStore,
        database: AgentDatabase?,
        apiGateway: APIGateway,
        webSearchTool: WebSearchTool,
        vectorStore: MemoryVectorStore?,
        chat: ChatViewModel
    ) -> Bundle {
        // Linux VM + bridge — the foundation of the workspace.
        //
        // Phase 1 of the Linux VM re-introduction (LINUX_VM_GAPS.md, locked
        // 2026-05-13/14): `LinuxVM` is the real Alpine VM host (see
        // `LinuxVM/LinuxVMHost.swift`). Its zero-arg init avoids the legacy
        // 3-arg `LinuxBridge(linuxVM:sharedDirectory:bootManager:)` compat
        // initializer — that signature ignored all three arguments and only
        // existed as a shim. The bridge itself is constructed via the
        // zero-arg `AgentOSBridge()` init.
        let linuxVM = LinuxVM()
        let bridge = AgentOSBridge()
        // (Plan Mode rebrand — vmState is wired in for the plan-card
        // visualization layer; the bridge no longer short-circuits on
        // any dry-run flag, since execution is unconditionally real.)
        bridge.vmState = vmState
        vmState.linuxBridge = bridge

        // Hand the VM to VMState so the BUG-4 shutdown-on-quit path
        // (NotificationCenter willTerminateNotification → shutdownLinuxVM)
        // can reach it from `AppCoordinator`.
        vmState.linuxVM = linuxVM
        // Phase 3 (LINUX_VM_GAPS.md, 2026-05-18): hand the VM to the bridge
        // so file + shell ops can route through the serial console when
        // `vmMode` is flipped on.
        bridge.linuxVM = linuxVM

        // Phase 1: kick off Alpine boot in a detached task. Returns
        // immediately — `bootInBackground` only spawns a Task — so the
        // synchronous bootstrap that runs during `AppCoordinator.init()` is
        // never blocked. Boot progress flips `vmState.linuxVMBootState` so
        // `ChatView` can render the "Warming up agent environment…" pill.
        linuxVM.bootInBackground(state: vmState)

        // WorkspaceOrganizer — every tool that writes a file routes through
        // this so output lands in `/root/Workspace/<Kind>/`. Created before
        // VM apps so they can receive a reference.
        let organizer = WorkspaceOrganizer(bridge: bridge, settingsStore: settingsStore)
        // Hand the organizer to the chat view-model so the conversation
        // export menu can land its rendered markdown/JSON/PDF payloads in
        // /root/Workspace/Exports/.
        chat.workspaceOrganizer = organizer

        // VM apps.
        let filesApp = VMFilesApp(vmState: vmState, bridge: bridge)
        filesApp.workspaceOrganizer = organizer
        filesApp.settingsStore = settingsStore
        let browserApp = VMBrowserApp(vmState: vmState)
        let browserUseApp = VMBrowserUseApp(vmState: vmState)
        let notesApp = VMNotesApp(vmState: vmState, bridge: bridge)
        let codeApp = VMIDEApp(vmState: vmState, bridge: bridge)
        // Symbol-level codebase index — backs the new code_* tools and feeds
        // the IntelligentToolRouter's IDE pre-plan hook. Built here so it can
        // share the IDE workspace and bridge; vector store is optional (memory
        // subsystem may have failed to initialize without an agent database).
        let codebaseIndexer = CodebaseIndexer(
            workspace: codeApp.workspace,
            bridge: bridge,
            vectorStore: vectorStore
        )
        codeApp.codebaseIndexer = codebaseIndexer
        let terminalApp = VMTerminalApp(vmState: vmState, bridge: bridge)
        let linuxApp = VMLinuxApp(vmState: vmState, linuxVM: linuxVM)
        linuxApp.terminalApp = terminalApp

        // Edit history — snapshot capture for replay/revert. The history app
        // requires a snapshot store; when the main DB failed we fall back
        // through several stores so the app still launches.
        let snapshotStore: EditSnapshotStore?
        let snapshotCapture: EditSnapshotCapture?
        let historyApp: VMHistoryApp

        if let db = database {
            let snapStore = EditSnapshotStore(database: db)
            let capture = EditSnapshotCapture(store: snapStore, bridge: bridge)
            snapshotStore = snapStore
            snapshotCapture = capture
            filesApp.snapshotCapture = capture
            codeApp.snapshotCapture = capture
            notesApp.snapshotCapture = capture
            terminalApp.snapshotCapture = capture
            historyApp = VMHistoryApp(vmState: vmState, snapshotStore: snapStore, bridge: bridge)
        } else {
            snapshotStore = nil
            snapshotCapture = nil
            historyApp = Self.makeFallbackHistoryApp(vmState: vmState, bridge: bridge)
        }

        // Image app — wired to gateway/settings for generation backends.
        let imgApp = VMImageApp(vmState: vmState, fileSystem: vmState.fileSystem)
        imgApp.apiGateway = apiGateway
        imgApp.settingsStore = settingsStore

        // Database app — GRDB-backed SQLite manager. Mutating ops route through
        // the same EditSnapshotCapture as the other write-capable apps so the
        // history app can show / revert schema and data changes.
        let dbApp = VMDatabaseApp(vmState: vmState, bridge: bridge)
        dbApp.snapshotCapture = snapshotCapture

        // Browser uses the shared web search tool for browser_search results.
        browserApp.webSearch = webSearchTool

        // Register VM apps with the chat tool router.
        chat.toolRouter.register(filesApp)
        chat.toolRouter.register(browserApp)
        chat.toolRouter.register(browserUseApp)
        chat.toolRouter.register(notesApp)
        chat.toolRouter.register(codeApp)
        chat.toolRouter.register(terminalApp)
        chat.toolRouter.register(linuxApp)
        chat.toolRouter.register(imgApp)
        chat.toolRouter.register(historyApp)
        chat.toolRouter.register(dbApp)

        // Classifying adapters for VM apps (Phase 2).
        let adapterRegistry = VMAppAdapterRegistry()
        adapterRegistry.adapt(filesApp)
        adapterRegistry.adapt(browserApp)
        adapterRegistry.adapt(browserUseApp)
        adapterRegistry.adapt(notesApp)
        adapterRegistry.adapt(codeApp)
        adapterRegistry.adapt(terminalApp)
        adapterRegistry.adapt(linuxApp)
        adapterRegistry.adapt(historyApp)
        adapterRegistry.adapt(dbApp)

        // FEATURE 3: Workspace organizer + chat auto-saver. The auto-saver
        // watches activeConversation and writes a markdown transcript to
        // /root/Workspace/Chats/ every ~2s while the user chats.
        let saver = ChatAutoSaver(chatVM: chat, organizer: organizer, settingsStore: settingsStore)

        // workspace_organize tool — gated .confirm permission at the matrix.
        let wsTool = WorkspaceTool(organizer: organizer)
        chat.toolRouter.register(wsTool)

        // Bootstrap the workspace once the Linux bridge reports ready: create
        // every category folder, then sweep loose files at /root/ into the
        // matching bucket. Both operations are idempotent — bootstrap is a
        // `mkdir -p`, sweep skips anything already in /root/Workspace and
        // hidden dotfiles. The bridge isn't necessarily up at init time, so
        // we observe `isReady` and run once it flips true.
        Task { [organizer, weak bridge] in
            guard let bridge else { return }
            // Wait for bridge ready (poll cheaply — bridge is @MainActor).
            for _ in 0..<60 { // ~30s budget
                if await MainActor.run(body: { bridge.isReady }) { break }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            // BUG FIX (no-op bootstrap on not-ready bridge): the previous
            // loop exited after 30s regardless of ready state, then ran
            // `organizer.bootstrap()` against a not-ready bridge — `mkdir`
            // commands silently failed and the workspace tree was never
            // created. Surface the failure as a warning so the diagnostics
            // panel can show it instead of leaving the user with a missing
            // Workspace folder.
            guard await MainActor.run(body: { bridge.isReady }) else {
                BiscuitsLog.storage.warning("WorkspaceBootstrap: bridge not ready after 30s; skipping organizer bootstrap. Workspace folder tree will not be created until the bridge initialises and the user reopens the app.")
                return
            }
            await organizer.bootstrap()
            _ = await organizer.sweepLoose()
        }

        // Route VMImageApp output through the organizer so generated images
        // land in /root/Workspace/Images/ instead of the legacy /root/images/.
        imgApp.workspaceOrganizer = organizer

        // FEATURE 2: Visualization MCP.
        let vizTool = VisualizationTool(organizer: organizer)
        chat.toolRouter.register(vizTool)

        // Spreadsheet MCP — offline XLSX generation with embedded charts.
        let spreadsheetTool = SpreadsheetTool(organizer: organizer, bridge: bridge)
        chat.toolRouter.register(spreadsheetTool)

        // Workspace branching: BranchTracker + WorkspaceFolderManager replace
        // the old ExportService + ExportTool. The tracker intercepts writes to
        // workspace-mounted folders and creates branch copies. The folder manager
        // handles user folder selection and syncing into the VM.
        let branchTracker = BranchTracker(bridge: bridge)
        let folderManager = WorkspaceFolderManager(bridge: bridge, settingsStore: settingsStore)
        branchTracker.attach(folderManager: folderManager)
        bridge.branchTracker = branchTracker
        codeApp.git.branchTracker = branchTracker

        // Mount persisted workspace folders on startup.
        Task { [weak folderManager, weak bridge] in
            guard let folderManager, let bridge else { return }
            // Wait for bridge ready
            for _ in 0..<60 {
                if await MainActor.run(body: { bridge.isReady }) { break }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            // Same guard as the organizer loop above — refreshing against
            // a not-ready bridge produces silent mount failures.
            guard await MainActor.run(body: { bridge.isReady }) else {
                BiscuitsLog.storage.warning("WorkspaceBootstrap: bridge not ready after 30s; skipping folderManager.refreshAll. Persisted workspace folders will not be mounted until next launch.")
                return
            }
            await folderManager.refreshAll()
        }

        // Clipboard sync — separate from VM apps but tied to vmState lifecycle.
        let clipboard = ClipboardSyncManager()
        clipboard.isEnabled = settingsStore.settings.clipboardSyncEnabled
        clipboard.start(vmState: vmState)

        // LSP (Language Server Protocol) subsystem. The language server
        // actor is nil-workspace at bootstrap; once the user has picked a
        // root, `VMLSPApp.observe(settingsStore:)` watches
        // `settings.workspaceRootPath` and plumbs the handle through.
        // Registered with the chat router as an `AgentToolProvider` so it
        // bypasses the `enabledAppIDs` gate — LSP intelligence is
        // infrastructure, not an optional app. Respect the `enableLSP`
        // setting at construction so users opting out pay zero cost.
        let lspEnabled = settingsStore.settings.enableLSP
        let languageServer = IDELanguageServer(workspace: nil, enabled: lspEnabled)
        let lspApp = VMLSPApp(lsp: languageServer, workspace: nil)
        lspApp.observe(settingsStore: settingsStore)
        chat.toolRouter.register(lspApp)
        // Hand the LSP client to the IDE app so file-open/save/close tool
        // calls can forward through to the language server — this is what
        // lights up diagnostics inside the editor.
        codeApp.languageServer = languageServer
        // If the user already has a workspace path persisted (re-launch after
        // first-run setup), seed the LSP with it so the tools work without
        // waiting for the first settings mutation.
        let persistedRoot = settingsStore.settings.workspaceRootPath
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !persistedRoot.isEmpty,
           let persistedHandle = try? WorkspaceHandle.load(from: persistedRoot) {
            lspApp.workspace = persistedHandle
            let seedServer = languageServer
            Task { await seedServer.setWorkspace(persistedHandle) }
        }

        return Bundle(
            workspaceOrganizer: organizer,
            filesApp: filesApp,
            browserApp: browserApp,
            browserUseApp: browserUseApp,
            notesApp: notesApp,
            codeApp: codeApp,
            terminalApp: terminalApp,
            linuxApp: linuxApp,
            imageApp: imgApp,
            historyApp: historyApp,
            databaseApp: dbApp,
            snapshotStore: snapshotStore,
            snapshotCapture: snapshotCapture,
            chatAutoSaver: saver,
            workspaceTool: wsTool,
            visualizationTool: vizTool,
            spreadsheetTool: spreadsheetTool,
            branchTracker: branchTracker,
            workspaceFolderManager: folderManager,
            clipboardSync: clipboard,
            adapterRegistry: adapterRegistry,
            codebaseIndexer: codebaseIndexer,
            languageServer: languageServer,
            lspApp: lspApp
        )
    }

    /// Build a `VMHistoryApp` when the primary agent database is unavailable.
    /// Tries a temp-file fallback, then in-memory SQLite, then a uniquely-named
    /// temp file, then degrades to a disabled history app when every path has
    /// failed so bootstrap can still succeed.
    private static func makeFallbackHistoryApp(vmState: VMState, bridge: LinuxBridge) -> VMHistoryApp {
        do {
            let fallbackDB = try AgentDatabase(path: NSTemporaryDirectory() + "biscuits_history_fallback.db")
            let fallbackStore = EditSnapshotStore(database: fallbackDB)
            return VMHistoryApp(vmState: vmState, snapshotStore: fallbackStore, bridge: bridge)
        } catch {
            BiscuitsLog.storage.error("Failed to create fallback snapshot DB: \(error.localizedDescription) — trying in-memory")
            // Last resort #1: in-memory SQLite — should always succeed
            if let lastResortDB = try? AgentDatabase(path: ":memory:") {
                let lastResortStore = EditSnapshotStore(database: lastResortDB)
                return VMHistoryApp(vmState: vmState, snapshotStore: lastResortStore, bridge: bridge)
            }
            // Last resort #2: a uniquely named temp file (avoids collision with the failed fallback above)
            let randomPath = NSTemporaryDirectory() + "biscuits_history_\(UUID().uuidString).db"
            if let emergencyDB = try? AgentDatabase(path: randomPath) {
                BiscuitsLog.storage.error("Using emergency snapshot DB at \(randomPath)")
                let emergencyStore = EditSnapshotStore(database: emergencyDB)
                return VMHistoryApp(vmState: vmState, snapshotStore: emergencyStore, bridge: bridge)
            }
            // Truly nothing works. Log loudly and disable history instead of
            // crashing the entire app during bootstrap.
            BiscuitsLog.storage.fault("All snapshot DB attempts failed (main, fallback, in-memory, random temp). This indicates a serious storage/SQLite problem.")
            return VMHistoryApp(vmState: vmState, snapshotStore: .disabled, bridge: bridge)
        }
    }
}
