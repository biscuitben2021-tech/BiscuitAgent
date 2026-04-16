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
        let sharedDir = BiscuitsStorage.directory(named: "v2/LinuxTransfer")
        let linuxVM = LinuxVM(sharedDirectory: sharedDir)
        let bootMgr = LinuxBootManager()
        let bridge = LinuxBridge(linuxVM: linuxVM, sharedDirectory: sharedDir, bootManager: bootMgr)
        // Shadow mode (Feature 15): the bridge consults vmState.shadowMode and
        // short-circuits every write/exec call when dry-run mode is on. The
        // tool router is the primary interception point — this weak link is
        // defense in depth for any code path that touches the bridge directly.
        bridge.vmState = vmState
        vmState.linuxBridge = bridge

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
        let linuxApp = VMLinuxApp(vmState: vmState, linuxVM: linuxVM, bootManager: bootMgr)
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

        // Mount persisted workspace folders on startup.
        Task { [weak folderManager, weak bridge] in
            guard let folderManager, let bridge else { return }
            // Wait for bridge ready
            for _ in 0..<60 {
                if await MainActor.run(body: { bridge.isReady }) { break }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            await folderManager.refreshAll()
        }

        // Clipboard sync — separate from VM apps but tied to vmState lifecycle.
        let clipboard = ClipboardSyncManager()
        clipboard.isEnabled = settingsStore.settings.clipboardSyncEnabled
        clipboard.start(vmState: vmState)

        return Bundle(
            workspaceOrganizer: organizer,
            filesApp: filesApp,
            browserApp: browserApp,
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
            codebaseIndexer: codebaseIndexer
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
