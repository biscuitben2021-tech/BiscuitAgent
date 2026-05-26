import Foundation
import SwiftUI
import Combine

// `AppCoordinator` used to be a ~620-line god-object. Subsystems now live in
// per-area bootstrappers under `App/Bootstrap/`: `MemoryBootstrap`,
// `WorkspaceBootstrap`, `IntelligenceBootstrap`, `IntegrationsBootstrap`.
// `init` is a thin sequence of bootstrap calls plus the cross-subsystem wiring
// that doesn't naturally belong to any one of them. Combine subscriptions live
// in `AppCoordinator+Subscriptions.swift`.
//
// AUDIT NOTE (LOW-05): AppCoordinator still holds 60+ subsystem references and
// manually wires them in a long init(). A partial initialization failure can
// leave nil optionals. Future refactors should consider a phased builder that
// returns a Result type, and extract cross-cutting wiring into a dedicated
// WiringContext struct so AppCoordinator shrinks to pure lifecycle management.

@MainActor
final class AppCoordinator: ObservableObject {
    let settingsStore: BiscuitsSettingsStore
    let vmState: VMState
    let chatVM: ChatViewModel
    let oauthManager: OAuthManager
    var setupVM: SetupViewModel
    /// Cross-system Combine cancellables (see `AppCoordinator+Subscriptions.swift`).
    /// Internal so the sibling-file extension can mutate it.
    var subscriptions = Set<AnyCancellable>()

    /// Active subscription to settings → api.json persistence, owned so
    /// `adoptWorkspace` can cancel the previous one before installing a new
    /// one. Without this, every workspace switch leaked a sink into
    /// `subscriptions` and the api.json was written N times per settings
    /// change after N switches. See `subscribeToAPIConfigChanges`.
    private var apiConfigSubscription: AnyCancellable?

    // MARK: - Workspace (OS files plan §5)
    //
    // `workspace` is the single source of truth for "where does the agent's
    // filesystem live?". On first launch it's nil — SwiftUI renders
    // `FirstRunSetupView` and blocks all other UI. Once the user completes
    // the wizard, `adoptWorkspace(_:)` is called: we persist the path to
    // settings.workspaceRootPath, mirror it into AgentOSPaths (the legacy
    // UserDefaults-backed root store), and boot the credentials lock. Every
    // subsystem the agent depends on is already initialised at this point —
    // they read the live root via `AgentOSPaths.root` (which picks up the
    // UserDefaults change) rather than a per-subsystem rewire, which would
    // be a full-tree refactor.
    @Published var workspace: WorkspaceHandle?

    /// Path the user previously chose as their workspace, copied from
    /// `settings.workspaceRootPath` at app launch BEFORE
    /// `WorkspaceHandle.load` is attempted. Non-nil exactly when the user
    /// has previously set up a workspace whose folder no longer exists
    /// (or no longer contains `.biscuits/`). Drives the recovery screen
    /// in `BiscuitsApp.body` — the user is offered a "Pick another
    /// workspace" or "Choose existing workspace" action rather than
    /// being silently dropped back into FirstRunSetupView.
    @Published var missingWorkspacePath: String?

    /// Host-side credentials vault lock. nil until a workspace is adopted,
    /// then mirrors `workspace.credentialsLockState` via a published pipe.
    var credentialsLock: CredentialsLock?
    /// Agent-facing `credentials_*` tool provider. Registered with the tool
    /// router in `adoptWorkspace` so it isn't reachable until unlock policy
    /// is live.
    var credentialsApp: CredentialsApp?
    /// Per-conversation markdown exporter that mirrors every turn into
    /// `<workspace>/Documents/ChatHistory/<slug>.md` (plaintext, for the
    /// user) and `<workspace>/Credentials/ChatHistory/<slug>.md.enc`
    /// (encrypted, for the agent's `history_read` tool). Wired in
    /// `adoptWorkspace` — same lifecycle as the credentials lock.
    var chatHistoryExporter: ChatHistoryMarkdownExporter?

    /// In-flight tool drafts for the self-learn agent-driven tool builder
    /// (Killer Feature 1). nil until a workspace is adopted because the
    /// store persists to `<workspace>/.biscuits/tool_drafts.json`.
    /// Accessed by `selfLearnTool` and (Phase F) the drafts settings view.
    var toolDraftStore: ToolDraftStore?

    /// Durable home for Draft Mode `DraftRun` objects. nil until a
    /// workspace is adopted because the store persists to
    /// `<workspace>/.biscuits/drafts/<conversationID>.json`. Re-bound on
    /// every `adoptWorkspace` call so a workspace switch always points
    /// future writes at the new root.
    var draftRunStore: DraftRunStore?

    /// Per-turn Draft Mode lifecycle owner. Drives queue / replay / wake.
    /// nil until a workspace is adopted (same lifecycle as `draftRunStore`).
    var draftModeCoordinator: DraftModeCoordinator?

    /// Subscription that mirrors `draftRunStore.$currentDraft` onto
    /// `vmState.currentDraftRun`. Owned in its own slot (not the shared
    /// `subscriptions` set) so a workspace switch can cancel + replace it
    /// cleanly without leaving zombie sinks behind — same pattern as
    /// `apiConfigSubscription`.
    private var draftRunMirrorSubscription: AnyCancellable?

    /// Agent-facing `self_learn_*` tool provider (Killer Feature 1).
    /// Registered with the tool router in `adoptWorkspace` so the agent
    /// can't see the surface until a workspace exists (the draft store
    /// requires it). The published `pendingCaptureRequest` is bound to a
    /// `.sheet(item:)` in the root view so credential capture surfaces
    /// alongside the credentials unlock prompt.
    @Published var selfLearnTool: SelfLearnTool?

    // Workspace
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
    let clipboardSync: ClipboardSyncManager
    let workspaceOrganizer: WorkspaceOrganizer
    let chatAutoSaver: ChatAutoSaver
    let workspaceTool: WorkspaceTool
    let visualizationTool: VisualizationTool
    let branchTracker: BranchTracker
    let workspaceFolderManager: WorkspaceFolderManager
    let snapshotStore: EditSnapshotStore?
    let snapshotCapture: EditSnapshotCapture?
    let adapterRegistry: VMAppAdapterRegistry

    // Tier 1 tool providers (tooladd4-22-4:16plan.md). PDF/archive/audio/
    // notifications are always-on providers registered with the tool router;
    // their workspace handle is wired in `adoptWorkspace`.
    let pdfApp: VMPDFApp
    let archiveApp: VMArchiveApp
    let audioApp: VMAudioApp
    let notificationTool: NotificationTool
    let documentCreatorApp: VMDocumentCreatorApp

    // Tier 2 tool providers (tooladd4-22-4:16plan.md §2.1–2.16). All are
    // non-windowed AgentToolProvider conformers. Workspace handles are
    // wired in `adoptWorkspace` for providers that resolve LLM paths.
    let remindersTool: RemindersTool
    let contactsTool: ContactsTool
    let gatewayOutboundTool: GatewayOutboundTool
    let sshTool: SSHTool
    let shortcutsTool: ShortcutsTool
    let photosTool: PhotosTool
    let translationTool: TranslationTool
    let dataTransformTool: DataTransformTool
    let gitForgeAPITool: GitForgeAPITool
    let packageManagerTool: PackageManagerTool
    let mapsTool: MapsTool
    let dockerTool: DockerTool
    let screenRecordTool: ScreenRecordTool
    let downloadTool: DownloadTool
    let systemInfoTool: SystemInfoTool
    let finderTagsTool: FinderTagsTool

    // Tier 3 tool providers (tooladd4-22-4:16plan.md §Tier 3). Always-on
    // AgentToolProvider conformers. The path-taking ones (utility QR, ffmpeg,
    // RSS subscription store) receive their workspace handle in
    // `adoptWorkspace`.
    let utilityTools: UtilityTools
    let ffmpegTool: FFMpegTool
    let weatherStockTool: WeatherStockTool
    let rssTool: RSSTool

    // Tier 4 substrate (tooladd4-22-4:16plan.md §"Cross-cutting infrastructure").
    // Opened lazily — `InvestigationStore`, `DecisionStore`, and
    // `SubgraphMemoryStore` each create their own GRDB table if missing and
    // then expose an actor API. `FileSystemWatcher` tracks FSEventStreams.
    // None of these Tier 4 components are required for Tier 1–3 to
    // function, so they're optional; if the agent DB failed to open upstream
    // they stay nil and the Tier 4 tools report a clean error.
    var investigationStore: InvestigationStore?
    var decisionStore: DecisionStore?
    var subgraphMemoryStore: SubgraphMemoryStore?
    var fileSystemWatcher: FileSystemWatcher?
    let daemonScheduler: DaemonScheduler

    // Tier 4 starter tool providers.
    var decisionJournalTool: DecisionJournalTool?
    let semanticDiffTool: SemanticDiffTool
    /// Semantic vector index over /root/Workspace/. Optional because it depends
    /// on the agent database being available for the underlying vector store.
    let fileIndex: VMFileIndex?
    /// Self-test harness — runs the project's test suite at session start to
    /// record a baseline, then re-runs after every code edit to catch
    /// regressions before the agent claims done. Wired into the assistant
    /// service (read-side, system-prompt summary) and the autonomous loop
    /// (write-side, baseline + diff calls). The chat header pill observes it.
    /// Optional because it depends on a successfully initialized Linux bridge.
    let testHarness: TestHarness?

    // Agent infra + tools
    let agentDatabase: AgentDatabase?
    let eventStore: AgentEventStore?
    let permissionMatrix: PermissionMatrix
    let apiGateway: APIGateway
    /// Tracks dollar spend per provider/model/conversation/day/month and enforces
    /// budget caps from `BiscuitsSettings`. Wired into `AssistantService` so each
    /// model call gets a pre-flight check; into `AutonomousAgentLoop` so a
    /// pause-decision can park the loop on a "Resume anyway?" continuation; and
    /// into `ChatView` so the streaming pill / settings dashboard can read live spend.
    let costGovernor: CostGovernor
    /// Token-based sibling to `costGovernor`. Enforces an 8-bucket per-task
    /// token cap (`TaskComplexity`) and a rolling monthly token cap. Wired into
    /// `AssistantService.send()` (preflight + recordUsage) and into
    /// `AutonomousAgentLoop.executeTask()` (per-subtask scope).
    let taskTokenBudget: TaskTokenBudget
    /// Scores agent-emitted clarifying questions and decides whether to
    /// suppress, downgrade, or surface them. Wired into `ChatViewModel` so
    /// the post-response interception path can call it on every turn.
    var uncertaintyCalibrator: UncertaintyCalibrator?
    let webSearchTool: WebSearchTool
    let contentGenTool: ContentGenerationTool
    let summarizationTool: SummarizationTool
    /// Spawns isolated sub-agents from the `task` tool. Built late so it can see
    /// the fully-populated parent tool router for allowlist validation.
    let subAgentRunner: SubAgentRunner
    let subAgentTaskTool: SubAgentTaskTool
    /// Spawns parallel sub-agents from the `wide_research` tool, each as an
    /// independent slot, then merges their answers. Built alongside the
    /// sub-agent runner so it sees the same fully-populated parent router.
    let wideResearchRunner: WideResearchRunner
    let wideResearchTool: WideResearchTool
    /// Decomposes complex tasks into parallel subtasks and runs them with a
    /// coordinated team of sub-agents sharing the VM workspace. Built after
    /// both the sub-agent runner and the task planner so it can reuse their
    /// infrastructure.
    let fastModeRunner: FastModeRunner
    let fastModeToolProvider: FastModeToolProvider
    /// Agent Network — lets the agent communicate with external peers (clients,
    /// collaborators) on behalf of the user via platform adapters. Separate from
    /// the platform gateway (which routes the user's own remote messages).
    let agentNetworkManager: AgentNetworkManager
    let agentNetworkBridge: AgentNetworkBridge
    let agentNetworkToolProvider: AgentNetworkToolProvider
    /// Action-language executor: runs `python_act` blocks inside the workspace
    /// VM with every other tool exposed as a Python function. Persists per-
    /// conversation Python globals across turns via pickle.
    /// Optional because it depends on a successfully initialized Linux bridge.
    let codeActExecutor: CodeActExecutor?
    let codeActTool: CodeActTool?
    /// Pre-completion verification gate. Wired into the autonomous loop and
    /// shared with `VerifyCompletionTool` so the tool's `runClaims` calls and
    /// the loop's gate-state checks see the same session.
    let verificationGate: VerificationGate
    let verifyCompletionTool: VerifyCompletionTool

    // Memory
    let memoryGraph: MemoryGraphStore?
    let vectorStore: MemoryVectorStore?
    let kvStore: MemoryKVStore?
    let ingestionPipeline: MemoryIngestionPipeline?
    let retrievalEngine: MemoryRetrievalEngine?
    let userProfileStore: UserProfileStore
    let userProfileTool: UserProfileTool
    let memoryExtractor: MemoryExtractor

    // Intelligence
    let taskPlanner: TaskPlanner
    let intelligentRouter: IntelligentToolRouter
    let planEngine: PlanExecutionEngine
    let skillEngine: SkillEngine?
    let differentiators: DifferentiatorsCoordinator
    let agentCatalog: AgentCatalog
    let collaborationManager: CollaborationManager
    let workflowMatcher: WorkflowMatcher?
    let workflowTracker: WorkflowTracker?
    let selfLearningCoordinator: SelfLearningCoordinator?
    /// Drains the SLL / training-miner buffers when the app has been idle
    /// long enough. Replaces the per-turn SLL fan-out that contributed to the
    /// white-screen regression. Wired in step 10b below.
    var idleLearningScheduler: IdleLearningScheduler?

    // Integrations
    let calendarTool: CalendarToolProvider
    let emailTool: EmailToolProvider
    let pluginManager: PluginManager
    let customToolManager: CustomToolManager
    let localServer: LocalServer
    let pairingManager: DevicePairingManager
    let chatPlatformGateway: ChatPlatformGateway?

    // VM network firewall (iptables inside the Linux VM).
    let vmFirewall: VMFirewall

    // VM CLI tool registry + dynamic tool provider (Phase 4).
    let vmToolRegistry: VMToolRegistry
    let vmCLIToolProvider: VMCLIToolProvider

    // VM package manager app (Phase 7).
    let packageManagerApp: VMPackageManagerApp

    // Native macOS host control bridge.
    let hostControlService: HostControlService
    let hostControlTool: HostControlToolProvider

    // Backup
    let backupManager: ConversationBackupManager

    // Diagnostics
    let healthCheckService: HealthCheckService

    // Learning / data mining
    /// Passive collector that exports high-quality finished turns as
    /// fine-tuning JSONL when the user opts in via settings. Lives at the
    /// coordinator level so the settings panel can drive Export / Delete-all.
    let trainingDataMiner: TrainingDataMiner
    /// Hierarchical goal tree shared by `AutonomousAgentLoop` and the
    /// LLM-callable `GoalStackProvider`. Single source of truth — both the
    /// in-process auto-backtrack path and the model-driven goal_* tools
    /// mutate the same instance.
    let goalStack: GoalStack
    /// LLM-facing tools (`goal_push` / `goal_pop` / `goal_backtrack` /
    /// `goal_status`) layered on top of `goalStack`. Registered with the
    /// chat tool router below.
    let goalStackProvider: GoalStackProvider
    /// Append-only ledger of one-line lessons captured whenever a backtrack
    /// fires. Reads/writes `~/Library/Application Support/Biscuits/v2/Memory/lessons.md`.
    /// Wired into both the loop (auto-backtrack) and the provider (LLM-driven
    /// backtrack).
    let backtrackLessonsStore: BacktrackLessonsStore

    // Autonomous execution subsystem
    /// Background task engine — manages execution modes (foreground/background/
    /// low-power/scheduled) and owns the shared ProcessKeepAlive instance.
    let backgroundTaskEngine: BackgroundTaskEngine
    /// Phase-based autonomous task runner for long-running AGI-style tasks.
    /// Wraps AutonomousAgentLoop with self-review and self-debug cycles.
    let taskRunner: AutonomousTaskRunner
    /// Scheduled task manager — persists and executes tasks on cron/daily/
    /// weekly/interval schedules. Each execution creates a fresh conversation
    /// and runs through the AutonomousTaskRunner.
    let taskScheduler: TaskScheduler

    /// Projects + Routines + Schedules subsystem. Owns its own per-project
    /// stores, runner, and approval inbox. Bound to a workspace inside
    /// `adoptWorkspace`. Independent of `taskScheduler` (which keeps
    /// supporting `/schedule` slash commands) — the two timers don't share
    /// state and don't fight over the same conversations.
    let projectsCoordinator: ProjectsCoordinator

    // MARK: - Multi-Session Mode
    //
    // Phase A: the manager + tracker are constructed up front and held, but
    // no UI surface exposes the toggle yet (`BiscuitsSettings.multiSessionModeEnabled`
    // defaults to false and is not bound to any control). The chat view-model
    // gets the manager via its initializer so views observing the chat VM
    // can reach `chatVM.multiSessionManager` once Phase B wires the UI.

    /// Markdown progress writer at `<workspace>/.biscuits/multi-session/progress.md`.
    /// Shared by every concurrent session so each agent can see what its
    /// siblings are claiming. Constructed against `initialWorkspace?.rootURL`
    /// (or the AgentOSPaths fallback when no workspace exists yet), and
    /// rebuilt against the new root inside `adoptWorkspace(_:)` so a
    /// workspace switch points all future progress writes at the new
    /// `<root>/.biscuits/multi-session/progress.md`. `private(set)` so
    /// only the coordinator drives the swap.
    private(set) var sharedProgressTracker: SharedProgressTracker

    /// Owner of the parallel "Multitask Mode" sessions. Held here so the
    /// lifetime matches the coordinator's. Phase A: constructed but quiescent;
    /// `chat.multiSessionManager` is the same instance (passed in via the
    /// view-model initializer).
    let multiSessionManager: MultiSessionManager

    /// Coordination tool provider (`coord_announce_intent`,
    /// `coord_read_progress`). Phase E. One instance shared across the main
    /// router and every per-session router so the agent sees the same
    /// surface no matter which router is dispatching its current turn.
    /// Holds a strong reference to `sharedProgressTracker` — the actor is
    /// the source of truth for everyone's claims.
    let multiSessionCoordinationProvider: MultiSessionCoordinationToolProvider

    init() {
        // 1. Core foundation: settings, VM, OAuth, agent DB, gateway.
        //
        // Ordering note (Keychain → Credentials migration):
        // `BiscuitsSettingsStore` calls `load()` during its initializer,
        // which reaches into `CredentialStore` (for API-key hydration) and
        // `SettingsEncryption` (for decrypting at-rest fields). For
        // existing installs whose workspace has been adopted but whose
        // secrets still live in the macOS Keychain, we must drain the
        // Keychain into the vault FIRST so the settings store sees live
        // values on this first post-migration launch. `AgentOSPaths.setRoot`
        // has already been called for the restored workspace by `BiscuitsApp.init`
        // (via `AgentOSBootstrap.provision()`), so `CredentialStore`
        // resolves to the workspace vault at this point.
        if AgentOSPaths.isConfigured {
            KeychainMigration.drainKeychainIntoCredentialStore(reason: "pre-settings-load at app init")
        }
        let settings = BiscuitsSettingsStore()
        let vm = VMState()
        let oauth = OAuthManager()
        oauth.settingsStore = settings

        // OS files plan §5: try to load an existing workspace from the
        // encrypted `settings.workspaceRootPath`. Non-empty + valid path →
        // we have a workspace; empty or missing → BiscuitsApp will render
        // `FirstRunSetupView` over the chrome and call `adoptWorkspace`
        // once the user finishes the wizard.
        //
        // We stash the loaded handle on `self.workspace` below (after
        // `super`-equivalent property-init rules let us assign it). For
        // now, compute the handle and the legacy path-sync; the actual
        // `self` assignment happens at the bottom of init so SwiftUI sees
        // the initialised value on first render.
        let initialWorkspace: WorkspaceHandle?
        let initialMissingPath: String?
        let workspacePath = settings.settings.workspaceRootPath.trimmedBiscuitsValue
        if !workspacePath.isEmpty {
            do {
                let loaded = try WorkspaceHandle.load(from: workspacePath)
                if let wh = loaded {
                    // Auto-resume harden: the workspace path is non-empty and
                    // points at an existing directory, but if the directory
                    // is missing `.biscuits/` it isn't really a Biscuits
                    // workspace anymore (folder was repurposed externally).
                    // Treat it the same as a missing path so the recovery
                    // screen surfaces instead of silently mounting against
                    // a half-broken root.
                    //
                    // BUG FIX: `fileExists(atPath:isDirectory:)` follows
                    // symlinks. If a prior agent session planted `.biscuits/`
                    // as a symlink pointing outside the workspace, the
                    // metadataPresent check would silently honour it. Use
                    // `resourceValues(forKeys: [.isSymbolicLinkKey])` (which
                    // does NOT follow the link itself) to refuse a symlink
                    // and route into recovery instead.
                    let metadataPath = wh.metadataURL.path
                    var isDir: ObjCBool = false
                    let exists = FileManager.default.fileExists(atPath: metadataPath, isDirectory: &isDir)
                    let isSymlink: Bool = {
                        guard let vals = try? wh.metadataURL.resourceValues(forKeys: [.isSymbolicLinkKey]) else {
                            return false
                        }
                        return vals.isSymbolicLink == true
                    }()
                    let metadataPresent = exists && isDir.boolValue && !isSymlink
                    if metadataPresent {
                        initialWorkspace = wh
                        initialMissingPath = nil
                        // Keep the legacy AgentOSPaths UserDefaults key in sync so
                        // every callsite that still resolves paths through
                        // AgentOSPaths.root (the majority — filesystem, shell,
                        // tool providers) agrees with the workspace handle.
                        AgentOSPaths.setRoot(wh.rootURL)
                        // Forward-compat: workspaces from older builds are
                        // missing the April 2026 `Documents/` subfolder
                        // (split from `Downloads/` to track agent-AUTHORED
                        // vs agent-FETCHED content). Create any missing
                        // standard subdirectory now so subsequent boots
                        // don't have to round-trip the wizard. Failure is
                        // non-fatal — the auto-organizer also creates the
                        // folder on demand.
                        let fm = FileManager.default
                        for url in [wh.documentsURL, wh.downloadsURL, wh.filesURL,
                                    wh.chatHistoryURL, wh.skillsURL] {
                            try? fm.createDirectory(at: url, withIntermediateDirectories: true)
                        }
                    } else {
                        BiscuitsLog.storage.warning("AppCoordinator: workspace path \(workspacePath, privacy: .public) exists but has no .biscuits/ — surfacing recovery screen")
                        initialWorkspace = nil
                        initialMissingPath = workspacePath
                    }
                } else {
                    initialWorkspace = nil
                    initialMissingPath = nil
                }
            } catch {
                BiscuitsLog.storage.warning("AppCoordinator: stored workspace path invalid: \(error.localizedDescription)")
                initialWorkspace = nil
                // Stash the path so BiscuitsApp can show the recovery
                // screen instead of dumping the user back into
                // FirstRunSetupView (which would look like a fresh
                // install and silently lose the workspace pointer).
                initialMissingPath = workspacePath
            }
        } else {
            initialWorkspace = nil
            initialMissingPath = nil
        }

        // Security-singleton pre-warm is temporarily disabled while we narrow
        // down a UI-render regression. Lazy init still happens on first use.
        // Task.detached(priority: .utility) {
        //     _ = EgressLog.shared.sessionID
        //     _ = DomainAllowlist.shared.isActive
        //     _ = SecurityPolicy.shared.egressLoggingEnabled
        // }

        let db: AgentDatabase?
        let events: AgentEventStore?
        do {
            let database = try AgentDatabase()
            db = database
            events = AgentEventStore(database: database)
        } catch {
            BiscuitsLog.storage.error("Failed to initialize agent database: \(error.localizedDescription)")
            db = nil
            events = nil
        }

        let permissions = PermissionMatrix()
        let gateway = APIGateway(eventStore: events)
        gateway.configure(service: "llm", rateLimit: .llmProvider)
        gateway.configure(service: "brave_search", rateLimit: .searchAPI)
        gateway.configure(service: "tavily", rateLimit: .searchAPI)
        gateway.configure(service: "serper", rateLimit: .searchAPI)

        let search = WebSearchTool(gateway: gateway)
        let contentGen = ContentGenerationTool(settingsStore: settings, gateway: gateway)
        let summarization = SummarizationTool(settingsStore: settings, gateway: gateway)
        self.agentDatabase = db
        self.eventStore = events
        self.permissionMatrix = permissions
        self.apiGateway = gateway
        self.webSearchTool = search
        self.contentGenTool = contentGen
        self.summarizationTool = summarization

        // 2. ChatViewModel + setup view model.
        // Build the hierarchical goal stack and the backtrack-lessons store
        // before the chat view-model so the loop's init can take the goal
        // stack as a required dependency. Both are shared singletons for the
        // lifetime of the app — there's exactly one autonomous loop and one
        // tree at any time, so a single instance is correct.
        let goals = GoalStack()
        let lessons = BacktrackLessonsStore()
        self.goalStack = goals
        self.backtrackLessonsStore = lessons

        // Multi-Session Mode scaffolding (Phase A). The tracker writes to
        // `<workspace>/.biscuits/multi-session/progress.md`; before any
        // workspace is adopted we fall back to the AgentOSPaths fallback
        // root (same root `BiscuitsStorage.directory` uses for legacy
        // pre-setup state). The manager is constructed with factory
        // closures that produce a fresh `AssistantService` + `AssistantToolRouter`
        // pair per session. Phase A keeps those closures minimal — provider
        // registration onto per-session routers lands in Phase B (the toggle
        // is hidden until then so no session ever runs).
        let trackerRoot = initialWorkspace?.rootURL ?? AgentOSPaths.root
        let progressTracker = SharedProgressTracker(workspaceRoot: trackerRoot)
        self.sharedProgressTracker = progressTracker
        // Phase E: one coordination provider, shared across all routers.
        // Stored on the coordinator so its lifetime matches the manager's
        // and the tracker's. Registration into the main router happens
        // below (right after `chat` is constructed); registration into
        // per-session routers happens via `registerStandardProviders`
        // (which snapshots the main router's providers when each per-
        // session router is built).
        let coordProvider = MultiSessionCoordinationToolProvider(tracker: progressTracker)
        self.multiSessionCoordinationProvider = coordProvider
        let manager = MultiSessionManager(
            settingsStore: settings,
            progressTracker: progressTracker,
            makeRouter: { [settings] in
                // Bootstrap factory — produces a bare router so the manager
                // can be constructed before the AppCoordinator's full
                // dependency graph exists. Replaced via
                // `rebindFactories(makeRouter:makeService:)` at the end of
                // init() with a closure that captures the coordinator and
                // registers the same providers + permission matrix as the
                // main chat router (Phase B Fix #2).
                AssistantToolRouter(settingsStore: settings)
            },
            makeService: { [settings] router in
                // Bootstrap factory — produces a bare service. Replaced
                // post-init by `rebindFactories(...)` with one that wires
                // the same dependencies the main chat assistant service
                // uses (oauthManager, apiGateway, eventStore, vmState,
                // costGovernor, etc.) — see Phase B Fix #2.
                AssistantService(
                    settingsStore: settings,
                    toolRouter: router
                )
            }
        )
        self.multiSessionManager = manager
        // Phase C: hook the file-edit dispatcher to the live manager so the
        // file-tool providers (VMFilesApp at minimum) can report each
        // mutation against the currently-executing multi-session task. The
        // dispatcher is a `@MainActor` enum with a `weak var manager:` slot
        // — assignment here is a single MainActor-isolated write. The
        // file-tool side reads via `MultiSessionFileEditDispatcher.record`,
        // which no-ops when the dispatcher hasn't been set up yet (early
        // bootstrap) or when no multi-session task is current (the normal
        // main-chat flow).
        MultiSessionFileEditDispatcher.manager = manager
        // 2026-05-13 audit H1: wire the coord-tool provider to the manager
        // so `coord_announce_intent` routes its tracker write through the
        // manager's credentials-taint redaction wrapper. Without this hook,
        // a session whose conversation has touched a credentials-gated tool
        // could leak agent-authored summary text into other sessions'
        // prompts via the shared progress.md / `coord_read_progress`
        // channel.
        coordProvider.attachManager(manager)

        let chat = ChatViewModel(
            settingsStore: settings,
            eventStore: events,
            permissionMatrix: permissions,
            goalStack: goals,
            multiSessionManager: manager
        )
        self.settingsStore = settings
        self.vmState = vm
        self.chatVM = chat
        self.oauthManager = oauth
        self.setupVM = SetupViewModel(settingsStore: settings, oauthManager: oauth) {
            chat.transitionToChat()
        }

        // Phase E: register the multi-session coordination provider into the
        // main chat router. Per-session routers pick it up automatically
        // because `registerStandardProviders(into:)` snapshots the main
        // router's providers when each per-session router is constructed.
        //
        // Registering this BEFORE any per-session router is built (per-
        // session routers are built lazily inside `manager.createSession`
        // via the factory closures `manager.rebindFactories` installs at
        // the bottom of init) means the snapshot always contains the coord
        // provider when a per-session router is created — there is no race
        // where a session is created before the provider is registered.
        //
        // The provider is safe to call from the main chat too: when
        // `MultiSessionContext.currentSessionID` is nil (single-session
        // mode), the tools succeed with a no-op message rather than
        // erroring out, so the agent isn't surprised by the surface.
        chat.toolRouter.register(coordProvider)

        // 3. Wire core services into the assistant service. (Memory wiring lives in MemoryBootstrap.)
        chat.assistantService.oauthManager = oauth
        chat.assistantService.apiGateway = gateway
        chat.assistantService.eventStore = events
        chat.assistantService.vmState = vm
        // Phase 2 (Agent Auto): forward the event store onto the autonomous
        // loop so task-control actions emit `taskControl` audit events.
        chat.autonomousLoop.agentAutoEventStore = events

        // Anti-hallucination ground checker. Built early so the assistant
        // service can hold the reference straight away; `linuxBridge` is
        // wired in step 5 below (once WorkspaceBootstrap creates the bridge).
        // Extraction routes through `assistantService.utilityCompletion`,
        // verification routes through the bridge + event store.
        let grounding = GroundingChecker()
        grounding.assistantService = chat.assistantService
        grounding.eventStore = events
        chat.assistantService.groundingChecker = grounding

        // Cost governor — must be alive before the assistant service runs its
        // first turn so the preflight check can fire. Wires into both the
        // assistant service (preflight + recording) and the autonomous loop
        // (so `acknowledgeOverride` happens when the user clicks Resume).
        let governor = CostGovernor(settingsStore: settings)
        chat.assistantService.costGovernor = governor
        chat.autonomousLoop.costGovernor = governor
        self.costGovernor = governor

        // Token budget governor — separate counter from the dollar one. Caps
        // each task at the bucket-specific token allowance from
        // `TaskTokenBudget.defaultTaskLimits` and the rolling month at 8M
        // tokens. Wired into AssistantService for preflight + recording; the
        // AutonomousAgentLoop reads it via `assistantService.taskTokenBudget`
        // when it opens the per-subtask scope, so we don't need a second wire.
        let tokenBudget = TaskTokenBudget()
        chat.assistantService.taskTokenBudget = tokenBudget
        self.taskTokenBudget = tokenBudget

        // 3a. Structured output self-repair. Routes through the same model the
        // chat is using to fix malformed JSON from weak local models. Wired
        // into the tool router (so every parsed tool-call goes through it),
        // the task planner (plan generation), and the self-critique service
        // (score extraction). Repair attempts are logged to the event store
        // so the audit panel can show repair-rate per provider.
        let repair = StructuredOutputRepair(settingsStore: settings, eventStore: events)
        chat.toolRouter.repairService = repair
        chat.critiqueService.repairService = repair

        // 3b. Uncertainty calibrator — scores agent-emitted clarifying
        // questions before they reach the user. Suppresses unnecessary ones
        // (logging the assumption to plan.md) and surfaces preferable ones
        // with a one-click "Skip & assume" affordance. Shares the same JSON
        // repair service as the critique pipeline so malformed verdicts get a
        // recovery pass before falling back to the safe `.necessary` default.
        let calibrator = UncertaintyCalibrator(settingsStore: settings, lessonsStore: LessonsStore.shared)
        calibrator.repairService = repair
        chat.uncertaintyCalibrator = calibrator
        self.uncertaintyCalibrator = calibrator

        // Shadow mode (Feature 15): the matrix and tool router both need a
        // weak ref to VMState so they can collapse permissions to .auto and
        // intercept tool execution when the user toggles dry-run mode on. The
        // chat view-model also needs it so `send()` can record prompts into
        // the shadow buffer and `replayLastShadowRun()` can read them back.
        permissions.vmState = vm
        permissions.settingsStore = settings
        chat.toolRouter.vmState = vm
        chat.vmState = vm
        // Context compactor holds a weak ref back to the assistant service so it can call
        // `utilityCompletion` for the summary; without this the 500k token wall throws
        // "Token budget exceeded" instead of compressing old turns. Memory/profile
        // dependencies are wired below once the memory bundle exists.
        let compactor = ContextCompactor()
        compactor.assistantService = chat.assistantService
        compactor.settingsStore = settings
        chat.assistantService.contextCompactor = compactor
        // Native macOS notifications for long-running turns. Auth requested lazily on first delivery.
        chat.assistantService.notificationManager = LongRunningNotificationManager.shared
        chat.autonomousLoop.notificationManager = LongRunningNotificationManager.shared

        // Feature 20: deterministic replay. The shared store persists one
        // snapshot per assistant turn under
        // `~/Library/Application Support/Biscuits/v2/Replays/`. Hooked into
        // the assistant service so every top-level `send(...)` writes a
        // snapshot the user can later reproduce or export.
        chat.assistantService.replayStore = ReplayStore.shared

        // Crash-safe autonomous-loop persistence. Wired before any potential
        // resume so the loop can drop the snapshot atomically. The loader is
        // checked at the very end of init below — once every other subsystem
        // is alive — so the resume banner can drive a real conversation.
        let autonomousPersistence = AutonomousStatePersistence()
        chat.autonomousLoop.persistence = autonomousPersistence
        chat.autonomousPersistence = autonomousPersistence

        // 4. Memory subsystem (graph + vector + KV + profile).
        let memoryBundle = MemoryBootstrap.build(database: db, eventStore: events, settingsStore: settings, chat: chat)
        self.memoryGraph = memoryBundle.memoryGraph
        self.vectorStore = memoryBundle.vectorStore
        self.kvStore = memoryBundle.kvStore
        self.ingestionPipeline = memoryBundle.ingestionPipeline
        self.retrievalEngine = memoryBundle.retrievalEngine
        self.userProfileStore = memoryBundle.userProfileStore
        self.userProfileTool = memoryBundle.userProfileTool
        self.memoryExtractor = memoryBundle.memoryExtractor

        // Spec §3 step 4: ContextCompactor must be able to extract user-facts
        // from the about-to-be-compacted turns BEFORE dropping them, so wire
        // the profile store + memory extractor onto the compactor now that the
        // memory bundle exists.
        compactor.userProfileStore = memoryBundle.userProfileStore
        compactor.memoryExtractor = memoryBundle.memoryExtractor

        // Pipe compaction events into the chat view-model so the chat banner
        // can animate in the moment a compaction completes.
        compactor.compactionEvents
            .receive(on: RunLoop.main)
            .sink { [weak chat] event in
                chat?.handleCompactionEvent(event)
            }
            .store(in: &subscriptions)

        // 5. Workspace subsystem (Linux bridge, VM apps, organizer, snapshots, export).
        let workspaceBundle = WorkspaceBootstrap.build(
            vmState: vm, settingsStore: settings, database: db,
            apiGateway: gateway, webSearchTool: search,
            vectorStore: memoryBundle.vectorStore, chat: chat
        )
        self.workspaceOrganizer = workspaceBundle.workspaceOrganizer
        self.filesApp = workspaceBundle.filesApp
        self.browserApp = workspaceBundle.browserApp
        self.browserUseApp = workspaceBundle.browserUseApp
        self.notesApp = workspaceBundle.notesApp
        self.codeApp = workspaceBundle.codeApp
        self.terminalApp = workspaceBundle.terminalApp
        self.linuxApp = workspaceBundle.linuxApp
        self.imageApp = workspaceBundle.imageApp
        self.historyApp = workspaceBundle.historyApp
        self.databaseApp = workspaceBundle.databaseApp
        self.snapshotStore = workspaceBundle.snapshotStore
        self.snapshotCapture = workspaceBundle.snapshotCapture
        // Branch tagging for fork-aware revert: every snapshot recorded while
        // a fork conversation is active inherits its UUID as a `branch` tag,
        // so `discardFork` can roll back exactly the edits made on that branch.
        chat.snapshotCapture = workspaceBundle.snapshotCapture
        chat.updateSnapshotCaptureContext(for: chat.activeConversation)
        chat.refreshChangeControl()
        self.chatAutoSaver = workspaceBundle.chatAutoSaver
        self.workspaceTool = workspaceBundle.workspaceTool
        self.visualizationTool = workspaceBundle.visualizationTool
        self.branchTracker = workspaceBundle.branchTracker
        self.workspaceFolderManager = workspaceBundle.workspaceFolderManager
        self.clipboardSync = workspaceBundle.clipboardSync
        self.adapterRegistry = workspaceBundle.adapterRegistry

        // 5a. Tier 1 tool providers (tooladd4-22-4:16plan.md). These are
        // always-on tool providers — they do not depend on the Linux
        // bridge and are registered with the tool router immediately so
        // the agent sees them from the first turn. Their workspace handle
        // (which all path-taking tools need) is wired in `adoptWorkspace`
        // below, matching the lifecycle of `VMFilesApp.workspace`.
        let pdfAppInst = VMPDFApp(vmState: vm)
        let archiveAppInst = VMArchiveApp(vmState: vm)
        let audioAppInst = VMAudioApp(vmState: vm)
        audioAppInst.settingsStore = settings
        // pdf_ocr delegates to the VMImageApp OCR recogniser.
        pdfAppInst.imageApp = workspaceBundle.imageApp
        let notificationToolInst = NotificationTool()
        let documentCreatorInst = VMDocumentCreatorApp(vmState: vm)
        chat.toolRouter.register(pdfAppInst)
        chat.toolRouter.register(archiveAppInst)
        chat.toolRouter.register(audioAppInst)
        chat.toolRouter.register(notificationToolInst)
        chat.toolRouter.register(documentCreatorInst)
        self.pdfApp = pdfAppInst
        self.archiveApp = archiveAppInst
        self.audioApp = audioAppInst
        self.notificationTool = notificationToolInst
        self.documentCreatorApp = documentCreatorInst

        // 5a2. Tier 2 tool providers (tooladd4-22-4:16plan.md §2.1–2.16).
        // Workspace handles are wired in `adoptWorkspace` so the tools
        // refuse to resolve paths until a workspace exists. Platform
        // adapters are resolved through the gateway at call time — the
        // gateway itself comes online later (step 8 / IntegrationsBootstrap)
        // so we pass a nil `gateway` here and rely on `gatewayOutboundTool`
        // re-resolving via a weak reference at use time.
        let remindersInst = RemindersTool()
        let contactsInst = ContactsTool()
        // `gateway` is nil at this point; we fix that in step 8 below.
        let gatewayOutboundInst = GatewayOutboundTool(
            gateway: nil,
            settingsStore: settings,
            vmState: vm
        )
        let sshInst = SSHTool(settingsStore: settings, workspace: nil)
        let shortcutsInst = ShortcutsTool(workspace: nil)
        let photosInst = PhotosTool(workspace: nil)
        let translationInst = TranslationTool(contentGenTool: contentGen)
        let dataTransformInst = DataTransformTool()
        let gitForgeInst = GitForgeAPITool()
        let packageManagerInst = PackageManagerTool(workspace: nil)
        let mapsInst = MapsTool()
        let dockerInst = DockerTool(workspace: nil)
        let screenRecordInst = ScreenRecordTool(workspace: nil)
        let downloadInst = DownloadTool(workspace: nil)
        let systemInfoInst = SystemInfoTool(workspace: nil)
        let finderTagsInst = FinderTagsTool(workspace: nil)

        chat.toolRouter.register(remindersInst)
        chat.toolRouter.register(contactsInst)
        chat.toolRouter.register(gatewayOutboundInst)
        chat.toolRouter.register(sshInst)
        chat.toolRouter.register(shortcutsInst)
        chat.toolRouter.register(photosInst)
        chat.toolRouter.register(translationInst)
        chat.toolRouter.register(dataTransformInst)
        chat.toolRouter.register(gitForgeInst)
        chat.toolRouter.register(packageManagerInst)
        chat.toolRouter.register(mapsInst)
        chat.toolRouter.register(dockerInst)
        chat.toolRouter.register(screenRecordInst)
        chat.toolRouter.register(downloadInst)
        chat.toolRouter.register(systemInfoInst)
        chat.toolRouter.register(finderTagsInst)

        self.remindersTool = remindersInst
        self.contactsTool = contactsInst
        self.gatewayOutboundTool = gatewayOutboundInst
        self.sshTool = sshInst
        self.shortcutsTool = shortcutsInst
        self.photosTool = photosInst
        self.translationTool = translationInst
        self.dataTransformTool = dataTransformInst
        self.gitForgeAPITool = gitForgeInst
        self.packageManagerTool = packageManagerInst
        self.mapsTool = mapsInst
        self.dockerTool = dockerInst
        self.screenRecordTool = screenRecordInst
        self.downloadTool = downloadInst
        self.systemInfoTool = systemInfoInst
        self.finderTagsTool = finderTagsInst

        // 5a3. Tier 3 tool providers (tooladd4-22-4:16plan.md §Tier 3).
        // Workspace handles flow through `adoptWorkspace`.
        let utilityInst = UtilityTools(workspace: nil, notificationTool: notificationToolInst)
        let ffmpegInst = FFMpegTool(workspace: nil)
        let weatherStockInst = WeatherStockTool()
        let rssInst = RSSTool(workspace: nil)
        chat.toolRouter.register(utilityInst)
        chat.toolRouter.register(ffmpegInst)
        chat.toolRouter.register(weatherStockInst)
        chat.toolRouter.register(rssInst)
        self.utilityTools = utilityInst
        self.ffmpegTool = ffmpegInst
        self.weatherStockTool = weatherStockInst
        self.rssTool = rssInst

        // Active human approval channel — `agent_request_human_approval`.
        // The agent calls this when it needs to proactively pause before an
        // irreversible action (vs. the passive `.confirm` matrix gate which
        // only fires on already-mutating tools). The PermissionMatrix entry
        // for the tool name is `.confirm`, so the existing confirmation UX
        // surfaces the agent's reason + action_description verbatim.
        chat.toolRouter.register(HumanApprovalTool())

        // 5a4. Tier 4 substrate — opened lazily. The GRDB tables and actor
        // APIs initialise themselves on first use; if the agent DB is nil
        // (boot-time DB failure), the Tier 4 tools return actionable errors
        // instead of crashing the agent loop.
        self.daemonScheduler = DaemonScheduler()

        // SemanticDiffTool doesn't need the DB; register it immediately.
        let semdiffInst = SemanticDiffTool(workspace: nil)
        chat.toolRouter.register(semdiffInst)
        self.semanticDiffTool = semdiffInst

        // Now that the Linux bridge exists, finish wiring the ground checker
        // so file/line-number claim verification can hit the real VM.
        // Guard against nil linuxBridge (e.g., if VM boot images are missing).
        if let bridge = vm.linuxBridge {
            grounding.linuxBridge = bridge
            // Document-creation tools route their writes through the bridge
            // so the file lands at the same host URL the grounding checker,
            // terminal sandbox, and Files app GUI all expect to find it at.
            self.documentCreatorApp.bridge = bridge
        } else {
            BiscuitsLog.vm.warning("linuxBridge is nil — grounding checker will not be able to verify file claims")
        }

        // VM network firewall — configures iptables rules inside the Linux
        // VM to restrict outbound network access as defense-in-depth. Applied
        // asynchronously after the VM boots (step 12 below).
        let firewall = VMFirewall(bridge: vm.linuxBridge)
        self.vmFirewall = firewall

        // VM CLI tool registry (Phase 4) — tracks installed CLI tools in the VM
        // and exposes them as dynamic agent tools. Scanned after VM boot (step 12).
        let toolRegistry = VMToolRegistry(bridge: vm.linuxBridge, settingsStore: settings)
        let cliToolProvider = VMCLIToolProvider(registry: toolRegistry, bridge: vm.linuxBridge)
        chat.toolRouter.register(cliToolProvider)
        chat.toolRouter.register(ClaudeCodeToolProvider(terminalApp: workspaceBundle.terminalApp))
        self.vmToolRegistry = toolRegistry
        self.vmCLIToolProvider = cliToolProvider

        // Wire install detection into the terminal app so running install
        // commands (apk add, npm install -g, pip install, etc.) triggers a
        // rescan of the VM tool registry.
        workspaceBundle.terminalApp.vmToolRegistry = toolRegistry

        // VM Package Manager app (Phase 7) — graphical package manager for the VM.
        // Registers as a tool provider so the agent can install/search packages.
        // When `vm.linuxBridge` is nil (e.g. VM boot images missing), the
        // `VMPackageManagerApp.init(vmState:bridge:)` convenience initializer
        // that accepts an Optional bridge substitutes a zero-arg
        // `AgentOSBridge()` for us — there is no need for the caller to
        // hand-roll a fallback bridge here.
        let pkgApp = VMPackageManagerApp(vmState: vm, bridge: vm.linuxBridge)
        pkgApp.vmToolRegistry = toolRegistry
        chat.toolRouter.register(pkgApp)
        self.packageManagerApp = pkgApp

        // Plan file manager (Manus-style live plan.md). The manager itself was
        // built in `ChatViewModel.init` so SwiftUI views could `@ObservedObject`
        // it directly; here we hand it the freshly-built bridge so persistence
        // becomes real, register the LLM-facing tools (`plan_read`,
        // `plan_update_subtask`, `plan_log_decision`), and snapshot store
        // reference so successful turns get a revertable plan snapshot.
        chat.planFileManager.bridge = vm.linuxBridge
        chat.assistantService.editSnapshotStore = workspaceBundle.snapshotStore
        chat.assistantService.credentialsLock = credentialsLock
        chat.toolRouter.register(PlanFileToolProvider(manager: chat.planFileManager))

        // 5b. Semantic file index over /root/Workspace/. Built once both the
        // memory vector store and the Linux bridge exist. Picks an OpenAI
        // embeddings provider when the user has an OpenAI API key configured
        // (1536-dim, higher quality), otherwise falls back to the on-device
        // NLEmbedding sentence model. Wired into the Files app so the new
        // files_search_semantic + files_ask tools become reachable from the
        // agent's default tool catalog.
        let index: VMFileIndex?
        if let vec = memoryBundle.vectorStore,
           let kv = memoryBundle.kvStore,
           let linuxBridge = vm.linuxBridge {
            let provider: VMFileEmbeddingProvider?
            if settings.settings.modelProvider == .openAI,
               !settings.settings.apiKey.trimmedBiscuitsValue.isEmpty {
                provider = OpenAIFileEmbeddingProvider(
                    apiKey: settings.settings.apiKey.trimmedBiscuitsValue,
                    baseURL: settings.settings.resolvedBaseURL
                )
            } else {
                provider = NLFileEmbeddingProvider()
            }
            let fileIdx = VMFileIndex(
                bridge: linuxBridge,
                vectorStore: vec,
                kvStore: kv,
                provider: provider,
                assistantService: chat.assistantService
            )
            workspaceBundle.filesApp.fileIndex = fileIdx
            index = fileIdx
        } else {
            index = nil
        }
        self.fileIndex = index

        // 5c. Self-test harness. Built once both the IDE workspace and the
        // Linux bridge exist (the harness uses both). Wired into the assistant
        // service for system-prompt injection and into the autonomous loop for
        // baseline / diff orchestration. The chat header pill observes the
        // harness directly so it doesn't need a separate publisher.
        let harness: TestHarness?
        if let bridge = vm.linuxBridge {
            let h = TestHarness(
                workspace: workspaceBundle.codeApp.workspace,
                bridge: bridge
            )
            h.eventStore = events
            chat.assistantService.testHarness = h
            chat.autonomousLoop.testHarness = h
            chat.testHarness = h
            harness = h
        } else {
            BiscuitsLog.vm.error("Linux bridge not available — test harness disabled. WorkspaceBootstrap may have failed.")
            harness = nil
        }
        self.testHarness = harness

        // 6. Register basic agent tools. Must happen AFTER VM apps so the intelligent router's
        // `syncFromToolRouter()` sees them, but BEFORE the intelligence bootstrap. ActionBridge
        // tools (commerce/booking/smart-home/physical-mail) intentionally NOT registered — their
        // [SIMULATED] hardcoded responses caused the model to think it had ordered things when
        // nothing happened. Source files remain so a real backend can wire them in.
        chat.toolRouter.register(search)
        chat.toolRouter.register(contentGen)
        chat.toolRouter.register(summarization)
        // Cache invalidation escape hatch — gives the agent a way to force a
        // fresh dispatch when it knows external state changed in a way the
        // automatic per-turn / TTL / files_write invalidator can't see.
        chat.toolRouter.register(ToolCacheInvalidateTool(router: chat.toolRouter))

        // 7. Intelligence subsystem (router + planner + skills + differentiators + collab).
        let intelligenceBundle = IntelligenceBootstrap.build(
            settingsStore: settings, permissionMatrix: permissions, database: db, eventStore: events,
            memoryGraph: memoryBundle.memoryGraph, vectorStore: memoryBundle.vectorStore,
            codebaseIndexer: workspaceBundle.codebaseIndexer, chat: chat
        )
        self.intelligentRouter = intelligenceBundle.intelligentRouter
        self.taskPlanner = intelligenceBundle.taskPlanner
        // Self-repair for plan JSON. Set after IntelligenceBootstrap returns
        // so the bundle struct itself stays free of repair plumbing.
        intelligenceBundle.taskPlanner.repairService = repair
        self.planEngine = intelligenceBundle.planEngine
        self.skillEngine = intelligenceBundle.skillEngine
        self.differentiators = intelligenceBundle.differentiators
        self.agentCatalog = intelligenceBundle.agentCatalog
        self.collaborationManager = intelligenceBundle.collaborationManager
        self.workflowMatcher = intelligenceBundle.workflowMatcher
        self.workflowTracker = intelligenceBundle.workflowTracker

        // Hand the intelligent router back to the assistant service so the
        // pre-plan codebase RAG hook can run during system-prompt assembly.
        // Without this, `buildContextAwarePrompt` will silently fall back to
        // its mode-block-only behavior even when the indexer is ready.
        chat.assistantService.intelligentRouter = intelligenceBundle.intelligentRouter

        // Shadow-plan preview generator. The closure captures the intelligent
        // router so the planner sees the same tool catalog the assistant is
        // actually working with on each turn (post-skill-registration etc.).
        let shadowRouter = intelligenceBundle.intelligentRouter
        chat.assistantService.shadowPlanGenerator = ShadowPlanGenerator(
            settingsStore: settings,
            availableTools: { shadowRouter.toolSummaries() }
        )

        // 7b. Wire VM tool registry skill auto-generation. When a known tool is
        // detected for the first time (e.g., Claude Code), auto-create a SKILL.md
        // so the agent knows when/how to use it.
        let skillStoreRef = intelligenceBundle.skillStore
        toolRegistry.onToolDetected = { tool in
            Task {
                await VMToolRegistry.autoGenerateSkill(for: tool, skillStore: skillStoreRef)
            }
        }

        // 8. Integrations subsystem (email / calendar / plugins / MCP / pairing / gateway).
        let integrationsBundle = IntegrationsBootstrap.build(settingsStore: settings, database: db, chat: chat)
        self.calendarTool = integrationsBundle.calendarTool
        self.emailTool = integrationsBundle.emailTool
        self.pluginManager = integrationsBundle.pluginManager
        self.customToolManager = integrationsBundle.customToolManager
        self.localServer = integrationsBundle.localServer
        self.pairingManager = integrationsBundle.pairingManager
        self.chatPlatformGateway = integrationsBundle.chatPlatformGateway

        // Tier 2 §2.3: wire the gateway into the outbound-messaging tool
        // now that it exists. The tool was registered earlier (step 5a2)
        // with a nil gateway and validates destination + rate-limit
        // regardless of gateway presence; it only needs the gateway at
        // actual send time.
        gatewayOutboundInst.gateway = integrationsBundle.chatPlatformGateway

        // 8a. Native macOS host control. Created here (not inside
        // IntegrationsBootstrap) so the floating activity indicator can attach
        // to the same service the tool provider drives. Registered with the
        // tool router so the agent sees host_* tools alongside everything else.
        let hostService = HostControlService(settingsStore: settings)
        let hostTool = HostControlToolProvider(service: hostService)
        chat.toolRouter.register(hostTool)
        HostActivityIndicator.shared.attach(to: hostService)
        self.hostControlService = hostService
        self.hostControlTool = hostTool

        // 8b. Sub-agent runner + `task` tool. Registered last so the runner's
        // allowlist validation can see every tool the parent router exposes.
        // The sub-agent inherits the parent's permission matrix (guardrails)
        // but NOT the parent's full tool list — the model must pass an explicit
        // subset via `tool_allowlist` (or accept the read-only default).
        let runner = SubAgentRunner(
            settingsStore: settings,
            parentRouter: chat.toolRouter,
            permissionMatrix: permissions,
            eventStore: events,
            oauthManager: oauth,
            apiGateway: gateway,
            costGovernor: governor
        )
        let taskTool = SubAgentTaskTool(runner: runner)
        taskTool.chatViewModel = chat
        chat.toolRouter.register(taskTool)
        self.subAgentRunner = runner
        self.subAgentTaskTool = taskTool

        // 8b-tris. Goal stack: hierarchical planning + backtracking. The same
        // GoalStack instance is shared between the LLM-callable provider
        // (registered with the router so the model can drive sub-goals via
        // goal_push / goal_pop / goal_backtrack / goal_status) and the
        // autonomous loop (which holds it as a stored property and drives
        // in-process backtracks on per-task error-budget exhaustion). The
        // BacktrackLessonsStore captures one-line lessons from each
        // backtrack so future runs can be primed with them — system-prompt
        // injection itself is out of scope for this prompt (see
        // `// TODO(prompt 17)` markers in the store).
        let goalProvider = GoalStackProvider(stack: goals)
        goalProvider.lessonsStore = lessons
        chat.toolRouter.register(goalProvider)
        chat.autonomousLoop.backtrackLessonsStore = lessons
        self.goalStackProvider = goalProvider

        // 8b-bis. Wide-research runner + `wide_research` tool. Same wiring as
        // the sub-agent runner above, plus a reference to the cost governor so
        // a fanout=32 typo can't bypass the user's daily/monthly caps. Each
        // slot's events are stamped with `slotID` / `slotLabel` metadata so
        // the chat bubble's WideResearchCallView can render columns.
        let wideRunner = WideResearchRunner(
            settingsStore: settings,
            parentRouter: chat.toolRouter,
            permissionMatrix: permissions,
            eventStore: events,
            oauthManager: oauth,
            apiGateway: gateway,
            costGovernor: governor
        )
        let wideTool = WideResearchTool(runner: wideRunner)
        wideTool.chatViewModel = chat
        chat.toolRouter.register(wideTool)
        self.wideResearchRunner = wideRunner
        self.wideResearchTool = wideTool

        // 8b-quater. Fast Mode runner + `fast_mode` tool. Decomposes complex tasks
        // into parallel subtasks and runs them with a coordinated team of sub-agents
        // sharing the VM workspace. Built after the sub-agent runner so it can reuse
        // SubAgentToolProvider, and after the task planner so it can decompose tasks.
        // Only registered when `fastModeEnabled` is true in settings — the tool
        // definition is always present (so the model knows about it) but execution
        // checks the setting at call time.
        let fastRunner = FastModeRunner(
            settingsStore: settings,
            parentRouter: chat.toolRouter,
            permissionMatrix: permissions,
            eventStore: events,
            oauthManager: oauth,
            apiGateway: gateway,
            costGovernor: governor
        )
        fastRunner.linuxBridge = vm.linuxBridge
        fastRunner.taskPlanner = intelligenceBundle.taskPlanner
        let fastTool = FastModeToolProvider(runner: fastRunner)
        fastTool.chatViewModel = chat
        chat.toolRouter.register(fastTool)
        // Hand the runner to the chat VM so the `/fast` slash command and
        // the lightning bolt button in the input toolbar can dispatch
        // user-initiated runs via `ChatViewModel.startFastMode`.
        chat.fastModeRunner = fastRunner
        self.fastModeRunner = fastRunner
        self.fastModeToolProvider = fastTool

        // 8b-quinquies. Agent Network — cross-device collaboration with external
        // peers. The agent can send/receive messages to/from clients, collaborators,
        // and observers via configured platform adapters. Separate from the platform
        // gateway (which routes the user's own remote messages). Registered
        // unconditionally; the tools check `agentNetworkEnabled` at call time.
        let networkMgr = AgentNetworkManager(
            settingsStore: settings,
            gateway: integrationsBundle.chatPlatformGateway
        )
        let networkBridge = AgentNetworkBridge(manager: networkMgr, settingsStore: settings)
        networkBridge.linuxBridge = vm.linuxBridge
        let networkToolProvider = AgentNetworkToolProvider(manager: networkMgr, bridge: networkBridge)
        networkToolProvider.linuxBridge = vm.linuxBridge
        chat.toolRouter.register(networkToolProvider)
        self.agentNetworkManager = networkMgr
        self.agentNetworkBridge = networkBridge
        self.agentNetworkToolProvider = networkToolProvider
        // Wire the network manager into the platform gateway so inbound
        // messages from configured network peers are routed to the peer
        // inbox instead of the user-conversation path. Without this,
        // `gateway.agentNetworkManager` is nil and the demux block at
        // ChatPlatformGateway:147 is dead code.
        integrationsBundle.chatPlatformGateway?.agentNetworkManager = networkMgr
        // Start the agent network if enabled in settings.
        if settings.settings.agentNetworkEnabled {
            networkMgr.start()
        }

        // 8b-ter. CodeAct executor + `python_act` tool. Registered after the
        // sub-agent and wide-research tools so the auto-generated Python stubs
        // include `task` / `wide_research` as callable functions. The executor
        // owns the per-conversation Python session dirs and pickles user
        // globals between calls. The tool reads `vmState.currentConversationID`
        // (set at the top of `AssistantService.send`) to find the right
        // session.
        if let bridge = vm.linuxBridge {
            let codeActExec = CodeActExecutor(
                linuxBridge: bridge,
                toolRouter: chat.toolRouter,
                eventStore: events
            )
            let codeActToolInst = CodeActTool(executor: codeActExec)
            codeActToolInst.vmState = vm
            codeActToolInst.chatViewModel = chat
            chat.toolRouter.register(codeActToolInst)
            self.codeActExecutor = codeActExec
            self.codeActTool = codeActToolInst
            chat.codeActExecutor = codeActExec
        } else {
            BiscuitsLog.vm.error("Linux bridge not available — CodeAct executor disabled.")
            self.codeActExecutor = nil
            self.codeActTool = nil
        }

        // 8c. Pre-completion verification gate (`verify_completion`). The gate
        // is a shared state holder that lets `VerifyCompletionTool.runClaims`
        // and `AutonomousAgentLoop.runVerificationGate` see the same per-task
        // session — so the tool stores results and the loop reads them. Wired
        // here (not earlier) because it depends on the Linux bridge from
        // WorkspaceBootstrap and on the event store from agent infra.
        let gate = VerificationGate()
        gate.linuxBridge = vm.linuxBridge
        gate.eventStore = events
        let verifyTool = VerifyCompletionTool(gate: gate)
        chat.toolRouter.register(verifyTool)
        chat.autonomousLoop.verificationGate = gate
        self.verificationGate = gate
        self.verifyCompletionTool = verifyTool

        // 8d. Self-Learning Loop (SLL) -- closed-loop skill discovery, validation,
        // evolution, and retrieval. Wires all SLL subsystems and registers as an
        // AssistantService delegate so the learning cycle runs after every turn.
        // Must come after VerificationGate (used by SkillValidator) and after the
        // intelligence bundle (provides SkillEngine, SkillStore, SkillAuthor).
        let sllCoordinator: SelfLearningCoordinator?
        if settings.settings.selfLearningEnabled {
            let sllTrigger = SelfLearningTrigger(
                eventStore: events, lessonsStore: lessons, settings: settings
            )
            let sllRetriever = SkillRetriever(
                skillStore: intelligenceBundle.skillStore,
                vectorStore: memoryBundle.vectorStore
            )
            let sllValidator = SkillValidator(
                skillEngine: intelligenceBundle.skillEngine,
                verificationGate: gate,
                skillStore: intelligenceBundle.skillStore,
                skillAuthor: intelligenceBundle.skillAuthor
            )
            let sllReflector = SkillReflector(
                skillAuthor: intelligenceBundle.skillAuthor,
                skillStore: intelligenceBundle.skillStore,
                vectorStore: memoryBundle.vectorStore,
                settings: settings
            )
            let sllHealthMonitor = SkillHealthMonitor(
                skillStore: intelligenceBundle.skillStore,
                eventStore: events
            )
            let sllEvolver = SkillEvolver(
                skillEngine: intelligenceBundle.skillEngine,
                skillAuthor: intelligenceBundle.skillAuthor,
                skillStore: intelligenceBundle.skillStore,
                validator: sllValidator,
                lessonsStore: lessons,
                eventStore: events
            )
            let coordinator = SelfLearningCoordinator(
                trigger: sllTrigger,
                reflector: sllReflector,
                validator: sllValidator,
                retriever: sllRetriever,
                evolver: sllEvolver,
                healthMonitor: sllHealthMonitor,
                skillStore: intelligenceBundle.skillStore,
                skillEngine: intelligenceBundle.skillEngine,
                lessonsStore: lessons,
                vectorStore: memoryBundle.vectorStore
            )
            chat.assistantService.delegates.add(coordinator)

            // Wire vector store into skill engine for embedding on deploy
            intelligenceBundle.skillEngine?.vectorStore = memoryBundle.vectorStore

            // Wire skill evolver into self-healing executor
            intelligenceBundle.differentiators.healingExecutor.skillEvolver = sllEvolver

            // CLOSE THE LOOP. Hand the coordinator to AssistantService so it
            // can call `retrieveSkillsForMessage(...)` before every model
            // call. Without this hand-off, captured skills sit on disk and
            // the model never sees their bodies — and `consumeTurnSkills()`
            // returns [] forever, starving SkillHealthMonitor of any signal,
            // which makes degradation-driven FIX mode unreachable.
            chat.assistantService.selfLearningCoordinator = coordinator

            sllCoordinator = coordinator
        } else {
            sllCoordinator = nil
        }
        self.selfLearningCoordinator = sllCoordinator

        // 9. Health check (built last so it can observe bridge + plugin manager from above).
        // LinuxBridge is safely unwrapped — HealthCheckService accepts an optional.
        self.healthCheckService = HealthCheckService(
            settingsStore: settings,
            linuxBridge: vm.linuxBridge,
            pluginManager: integrationsBundle.pluginManager
        )

        // 9a. Conversation backup manager. Creates timestamped ZIP archives of
        // all conversation JSON files. The auto-backup Task is launched at the
        // end of init (step 13) so all stored properties are initialized first.
        self.backupManager = ConversationBackupManager()

        // 9b. Training data miner (Task 19). Passive collector that scans
        // finished assistant turns and exports the high-quality ones to
        // OpenAI fine-tuning JSONL when the user opts in. Wired into the chat
        // view-model so `send()` and `sendFromPlatform()` can buffer turns.
        let miner = TrainingDataMiner(settingsStore: settings)
        self.trainingDataMiner = miner
        chat.trainingDataMiner = miner

        // 9c. Autonomous execution subsystem — BackgroundTaskEngine (power and
        // execution mode management), AutonomousTaskRunner (phase-based AGI-like
        // task execution), and TaskScheduler (cron-style scheduled tasks).
        let bgEngine = BackgroundTaskEngine()
        self.backgroundTaskEngine = bgEngine

        let taskRunner = AutonomousTaskRunner(
            autonomousLoop: chat.autonomousLoop,
            assistantService: chat.assistantService,
            settingsStore: settings,
            backgroundEngine: bgEngine
        )
        taskRunner.configure(
            persistence: autonomousPersistence,
            costGovernor: governor,
            verificationGate: gate
        )
        // Wire conversation lifecycle callbacks so the runner can create and
        // save conversations without a direct reference to ChatViewModel.
        taskRunner.createConversation = { [weak chat] in
            guard let chat else {
                return Conversation(title: "Autonomous Task")
            }
            let conv = Conversation(title: "Autonomous Task — \(Date().formatted(date: .abbreviated, time: .shortened))")
            return conv
        }
        taskRunner.saveConversation = { [weak chat] conversation in
            chat?.saveConversation(conversation)
        }
        self.taskRunner = taskRunner
        chat.taskRunner = taskRunner

        let scheduler = TaskScheduler()
        scheduler.onExecuteTask = { [weak taskRunner] task in
            guard let taskRunner else {
                return ScheduledTaskResult(
                    success: false,
                    summary: "Task runner unavailable",
                    startedAt: Date(),
                    completedAt: Date(),
                    costUSD: nil
                )
            }
            return await taskRunner.startScheduled(task: task)
        }
        self.taskScheduler = scheduler
        chat.taskScheduler = scheduler

        // 9d. Projects + Routines + Schedules subsystem. Always built so the
        // sidebar entry exists even before a workspace is adopted; the stores
        // come online inside `adoptWorkspace` (and are no-ops until then).
        // This keeps the per-project routine system independent of the
        // global `taskScheduler` that already supports `/schedule` slash
        // commands — the two coexist, with no shared state.
        let projects = ProjectsCoordinator(
            assistantService: chat.assistantService,
            toolRouter: chat.toolRouter,
            costGovernor: governor
        )
        self.projectsCoordinator = projects
        chat.projectsCoordinator = projects

        // 10. Combine subscriptions — all stored properties are now initialized.
        wireSubscriptions(
            chat: chat, settings: settings, vm: vm,
            server: integrationsBundle.localServer,
            gateway: integrationsBundle.chatPlatformGateway
        )

        // 10a. Multi-Session manager — rebind factory closures now that the
        // full dependency graph is constructed (Phase B Fix #2). The
        // bootstrap closures the manager was built with produce bare
        // routers / services; the real ones below capture `[weak self]`
        // so per-session routers receive the same provider set + matrix
        // + audit hooks the main chat router carries. Closures fire only
        // when the user creates a new session — by then `self` is fully
        // formed, so `[weak self]` resolves to a live coordinator.
        manager.rebindFactories(
            makeRouter: { [weak self, settings] in
                let router = AssistantToolRouter(settingsStore: settings)
                self?.registerStandardProviders(into: router)
                return router
            },
            makeService: { [weak self, settings] router in
                let service = AssistantService(
                    settingsStore: settings,
                    toolRouter: router
                )
                self?.wireStandardAssistantService(service)
                return service
            }
        )

        // 10b. Idle learning scheduler. Replaces the per-turn SLL fan-out — the
        // SLL cycle, training data flush, and (eventually) self-critique audit
        // run only when the app has been idle for 30+ minutes AND the configured
        // interval has elapsed (default 7 days). Activity is reset by observing
        // `chat.$isProcessing` flipping to true.
        let idleScheduler = IdleLearningScheduler(
            sllCoordinator: sllCoordinator,
            trainingMiner: miner,
            settingsStore: settings
        )
        self.idleLearningScheduler = idleScheduler
        idleScheduler.start()
        chat.$isProcessing
            .filter { $0 }
            .sink { [weak idleScheduler] _ in idleScheduler?.activityDidOccur() }
            .store(in: &subscriptions)

        // 11. Crash-recovery: if a previous run was interrupted mid-autonomous-task,
        // surface a resume banner inside ChatView. ChatViewModel handles the
        // accept/discard/view actions; here we just feed it the snapshot.
        if let snapshot = autonomousPersistence.load() {
            chat.presentResumeBanner(snapshot: snapshot)
        }

        // 12. Kick off the workspace semantic file index. The actor schedules
        // its own first scan + 30s polling loop, so this is fire-and-forget.
        if let fileIdx = index {
            Task.detached(priority: .utility) { await fileIdx.start() }
        }

        // 12a. Apply VM network firewall rules once the bridge is available.
        // This runs asynchronously because the VM may still be booting.
        //
        // BUG FIX (firewall silently fails on no-VM systems): the previous
        // implementation called `applyDefaultRules()` regardless of whether
        // the bridge had successfully booted. Without a bridge, the firewall
        // commands have nowhere to land — they error and the user believes
        // they have firewall protection when they don't. Guard the call
        // with `isReady`, and emit a warning if the bridge is not available
        // so a user opening the diagnostics view sees the actual state.
        let bridgeForFirewall = vm.linuxBridge
        Task {
            // Wait briefly for the bridge to come up (boot can take 5-30s
            // depending on hardware) — but cap so we don't hang the firewall
            // task indefinitely.
            for _ in 0..<60 { // ~30s budget
                if let bridge = bridgeForFirewall, await MainActor.run(body: { bridge.isReady }) { break }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            guard let bridge = bridgeForFirewall,
                  await MainActor.run(body: { bridge.isReady }) else {
                BiscuitsLog.vm.warning("AppCoordinator: skipping firewall.applyDefaultRules — Linux bridge not ready after 30s; no network restrictions will be applied to agent egress")
                return
            }
            _ = bridge  // bound but unused: the firewall holds its own ref
            await firewall.applyDefaultRules()
        }

        // 12a.1. First-run import of bundled skills + MCP servers. Both loaders
        // read source-of-truth from `Resources/BundledSkills/` and
        // `Resources/BundledMCPTools/` inside the .app bundle (no dependency
        // on the developer-machine path) and import into the per-user writable
        // stores (`SkillStore` under `v2/Skills/`, `PluginManager.installedManifests`
        // under `v2/Plugins/`). Both are idempotent — repeat launches skip
        // anything already imported. Fire-and-forget so launch isn't blocked.
        let bundledSkillsLoader = BundledSkillsLoader(skillStore: intelligenceBundle.skillStore)
        let bundledMCPToolsLoader = BundledMCPToolsLoader(pluginManager: integrationsBundle.pluginManager)
        Task {
            await bundledSkillsLoader.runIfNeeded()
            await bundledMCPToolsLoader.runIfNeeded()
        }

        // 12b. Initial VM tool registry scan + credential sharing. Runs after the
        // bridge is ready so we pick up pre-installed tools (python3, curl, etc.)
        // on first launch. Also pushes the API key to the VM if opt-in enabled.
        let settingsForBoot = settings
        Task {
            // Wait for bridge ready (same pattern as WorkspaceBootstrap).
            // Read `vm.linuxBridge` on the main actor since VMState is @MainActor.
            for _ in 0..<60 {
                let ready = await MainActor.run { vm.linuxBridge?.isReady ?? false }
                if ready { break }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            await toolRegistry.scanInstalledTools()

            // Phase 5c: push API key to VM if user opted in.
            if settingsForBoot.settings.shareAPIKeyWithVM,
               !settingsForBoot.settings.apiKey.trimmedBiscuitsValue.isEmpty,
               let bridge = vm.linuxBridge {
                let key = settingsForBoot.settings.apiKey.trimmedBiscuitsValue
                // BUG FIX (newline / control-character handling): the
                // previous shell-quoting was correct for normal API keys
                // but accepted newlines and other control characters
                // verbatim — a key containing `\n` would produce a
                // multi-line `export` statement that bash sources as a
                // literal multi-line string. Most providers reject keys
                // with embedded newlines, but if a future provider accepts
                // them the agent would silently get the wrong value. Reject
                // keys with control characters at the export step so the
                // failure is loud rather than silent.
                if key.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
                    BiscuitsLog.vm.error("Refusing to push API key to VM: key contains control characters that would be unsafe to interpolate into a shell export.")
                    return
                }
                // Write the key to a dedicated env file via LinuxBridge.writeFile(),
                // bypassing the shell entirely. This prevents ALL injection vectors:
                // backticks, $(), single quotes, backslashes, newlines, etc.
                // The .bashrc sources this file so the key persists across sessions.
                let envLine = "export ANTHROPIC_API_KEY='\(key.replacingOccurrences(of: "'", with: "'\\''"))'\n"
                do {
                    try await bridge.writeFile("/root/.biscuits_env", content: envLine)
                    // Add source line to .bashrc if not already present
                    _ = await bridge.exec(
                        "grep -q 'source ~/.biscuits_env' ~/.bashrc || echo 'source ~/.biscuits_env' >> ~/.bashrc",
                        timeout: 5
                    )
                    // Source it in the current session too
                    _ = await bridge.exec("source ~/.biscuits_env", timeout: 5)
                    BiscuitsLog.vm.info("Pushed ANTHROPIC_API_KEY to VM via file")
                } catch {
                    BiscuitsLog.vm.error("Failed to push API key to VM: \(error.localizedDescription)")
                }
            }
        }

        // 13. Auto-backup conversations on launch if > 24h since last backup.
        // Placed after all stored properties are initialized so the Task closure
        // can safely capture `self`.
        let backup = self.backupManager
        Task {
            if await backup.shouldAutoBackup() {
                do {
                    try await backup.backupNow()
                    await backup.pruneOldBackups()
                } catch {
                    BiscuitsLog.storage.error("Auto-backup failed: \(error)")
                }
            }
        }

        // 14. Workspace + Credentials. The workspace handle was loaded into
        // `initialWorkspace` at the top of init; stash it and, if present,
        // bring the credentials lock + tool provider online. If the user
        // hasn't picked a workspace yet, `BiscuitsApp` will render the
        // first-run wizard and call `adoptWorkspace(_:)` once they finish.
        self.workspace = initialWorkspace
        self.missingWorkspacePath = initialMissingPath
        if let wh = initialWorkspace {
            let lock = CredentialsLock(workspace: wh, settingsStore: settings)
            // Pass the workspace handle into `CredentialsApp` so its
            // `history_read` tool (April 2026) can resolve
            // `<workspace>/Credentials/ChatHistory/` to decrypt past
            // conversations.
            let credsApp = CredentialsApp(lock: lock, vmState: vm, workspace: wh)
            chat.toolRouter.register(credsApp)
            self.credentialsLock = lock
            self.credentialsApp = credsApp

            // Wire the chat-history markdown exporter (April 2026 Tasks 2 + 3).
            // Writes `<workspace>/Documents/ChatHistory/<slug>.md` for the
            // user AND `<workspace>/Credentials/ChatHistory/<slug>.md.enc`
            // for the agent (via `history_read`). Registers as a delegate
            // so every post-turn conversation change triggers a debounced
            // write — one file per turn, never per token.
            let historyExporter = ChatHistoryMarkdownExporter(
                workspace: wh,
                credentialsLock: lock
            )
            chat.assistantService.delegates.add(historyExporter)
            self.chatHistoryExporter = historyExporter
            // BUG FIX (HIGH): give ChatViewModel a weak reference to the
            // exporter so deleteConversation can cancel pending writes.
            chat.chatHistoryExporter = historyExporter

            // Self-learn — agent-driven HTTP tool builder (Killer Feature 1).
            // Built here so the tool surface only appears once the workspace
            // is real (the draft store persists to `<workspace>/.biscuits/`,
            // and the lock-routed credential capture writes to
            // `<workspace>/Credentials/AgentTools/`). Pass the lock into
            // `customToolManager` so any self-learn-built bridge that's
            // already in the registered set picks up the workspace
            // credentials path.
            customToolManager.setCredentialsLock(lock)
            do {
                let draftStore = try ToolDraftStore(workspace: wh)
                let slt = SelfLearnTool(
                    draftStore: draftStore,
                    customToolManager: customToolManager,
                    credentialsLock: lock,
                    workspace: wh,
                    vmState: vm,
                    settingsStore: settings
                )
                chat.toolRouter.register(slt)
                self.toolDraftStore = draftStore
                self.selfLearnTool = slt
            } catch {
                BiscuitsLog.plugin.error(
                    "AppCoordinator: failed to construct ToolDraftStore for self-learn: \(error.localizedDescription, privacy: .public). Self-learn tool surface will be unavailable."
                )
            }

            // Also wire the workspace handle into VMFilesApp so its
            // routing logic (April 2026 Task 1) can reach Downloads.
            self.filesApp.workspace = wh

            // Tier 1 providers that resolve LLM-controlled paths.
            self.pdfApp.workspace = wh
            self.archiveApp.workspace = wh
            self.audioApp.workspace = wh
            self.imageApp.workspace = wh
            self.documentCreatorApp.workspace = wh
            self.documentCreatorApp.snapshotCapture = self.snapshotCapture

            // Tier 2 providers that resolve LLM-controlled paths.
            self.sshTool.workspace = wh
            self.shortcutsTool.workspace = wh
            self.photosTool.workspace = wh
            self.packageManagerTool.workspace = wh
            self.dockerTool.workspace = wh
            self.screenRecordTool.workspace = wh
            self.downloadTool.workspace = wh
            self.systemInfoTool.workspace = wh
            self.finderTagsTool.workspace = wh

            // Tier 3 providers that resolve LLM-controlled paths.
            self.utilityTools.workspace = wh
            self.ffmpegTool.workspace = wh
            self.rssTool.workspace = wh

            // Tier 4 starter — semantic diff needs the workspace's git repo.
            self.semanticDiffTool.workspace = wh

            // Tier 4 FS watcher — workspace-scoped; spin up here too so a
            // prior-launch adoption picks up its watcher restoration pass.
            self.fileSystemWatcher = FileSystemWatcher(workspace: wh)

            // Projects + Routines + Schedules — bind to the resumed workspace
            // so the sidebar Projects entry has live state on first render.
            self.projectsCoordinator.bind(to: wh)

            // Draft Mode store + coordinator — same workspace lifecycle as
            // the self-learn draft store.
            self.bootstrapDraftMode(workspace: wh)
        }

        // Startup assertion per tooladd4-22-4:16plan.md §"Startup assertion".
        // BUG FIX (TaskPlanner sees stale tool catalog): the intelligence
        // bootstrap at step 7 ran a one-shot `syncFromToolRouter()` against
        // the tool router as it existed at that moment — Tier 1/2/3 VM
        // apps and base agent tools were registered, but every step 8x
        // tool (subagent task, wide research, fast mode, agent network,
        // CodeAct, verify_completion, host control, plan-file, claude-code,
        // packages, etc.) registered AFTER step 7 was invisible to the
        // TaskPlanner. The autonomous loop's plan generation therefore
        // worked with a half-empty catalog. Re-sync here, after the LAST
        // init-time registration, so the planner sees everything that's
        // reachable at runtime.
        self.intelligentRouter.syncFromToolRouter()

        // Enumerate every registered provider's tool names and verify each
        // either has an explicit rule in the permission matrix OR falls
        // through to the new fail-closed `.confirm` default. A tool that
        // newly requires confirmation is logged as a warning so the dev can
        // spot it and add an explicit rule.
        Self.verifyPermissionCoverage(router: chat.toolRouter, matrix: permissions)

        // 5a4 (deferred). Open the Tier 4 substrate actors now that the
        // memory bundle + agent DB are wired. Kept optional because all
        // Tier 4 tools gracefully degrade when these are nil.
        if let db = agentDatabase {
            let vecStore = vectorStore
            let graphStore = memoryGraph
            Task { [weak self] in
                do {
                    let invStore = try await InvestigationStore(database: db)
                    let decStore = try await DecisionStore(
                        database: db, vectorStore: vecStore
                    )
                    let subStore = try await SubgraphMemoryStore(
                        database: db, graphStore: graphStore, vectorStore: vecStore
                    )
                    await MainActor.run {
                        guard let self else { return }
                        self.investigationStore = invStore
                        self.decisionStore = decStore
                        self.subgraphMemoryStore = subStore
                        let djt = DecisionJournalTool(store: decStore)
                        djt.activeConversationIDSource = self.chatVM
                        self.chatVM.toolRouter.register(djt)
                        self.decisionJournalTool = djt
                        // Re-sync after deferred registration so the planner
                        // and permission coverage check see decision_journal.
                        self.intelligentRouter.syncFromToolRouter()
                        Self.verifyPermissionCoverage(router: self.chatVM.toolRouter, matrix: self.permissionMatrix)
                    }
                } catch {
                    BiscuitsLog.storage.error(
                        "Tier 4 substrate init failed: \(error.localizedDescription, privacy: .public)"
                    )
                }
            }
        } else {
            BiscuitsLog.storage.warning(
                "Tier 4 substrate disabled — no agent database."
            )
        }
    }

    /// Enumerate every registered provider's `providedToolNames` and log a
    /// warning when a tool has no explicit rule. Called once at the end of
    /// `init`. Keeps the assertion light — it's a coverage check, not a
    /// hard invariant, because the new `.confirm` fail-closed default means
    /// an unmatched tool will still surface a prompt rather than silently
    /// auto-run. In debug builds this is where you'd add `assertionFailure`
    /// to break on missing rules; for now we log, following the plan's
    /// "panic in debug, log warning in release" intent softly.
    /// BUG FIX (HIGH): the coverage check previously used `permissionLevel(for:)`
    /// which already applies the freedom-mode collapse. With freedom mode
    /// default-on, any workspace-scoped tool without a rule would collapse to
    /// `.auto` before the check ran, so `level == .confirm` was false and the
    /// warning never fired — precisely for the class of tools that most needs it.
    /// Use `hasExplicitRule` directly, independent of the resolved level.
    static func verifyPermissionCoverage(router: AssistantToolRouter,
                                         matrix: PermissionMatrix) {
        for provider in router.providers.values {
            for name in provider.providedToolNames {
                let hasRule = matrix.hasExplicitRule(for: name)
                if !hasRule {
                    BiscuitsLog.vm.warning(
                        "Tool '\(name, privacy: .public)' has no explicit permission rule — falling back to fail-closed .confirm default. Add a rule to PermissionMatrix.defaultRules."
                    )
                }
            }
        }
    }

    // MARK: - Multi-Session per-session router/service registration
    //
    // Phase B Fix #2. Every `MultiSession` gets its own
    // `AssistantToolRouter` so per-turn caches don't alias between
    // sessions, and its own `AssistantService` so the streaming/replay
    // builder state can't corrupt across concurrent turns. Tool
    // *providers* themselves are shared singletons — each provider is
    // either `@MainActor` or actor-isolated, so multiple routers holding
    // the same provider reference is safe.
    //
    // Rather than duplicate the ~50 individual `chat.toolRouter.register(...)`
    // sites scattered across `init()` + the bootstrap files, this helper
    // reads the providers dictionary off the *main* chat router and copies
    // every entry into the target router. That makes provider sets
    // identical by construction: any future tool added to the main router
    // is automatically also available to per-session routers.

    /// Register the same provider set the main chat router carries into a
    /// freshly-constructed per-session router. Also attaches the same
    /// permission matrix, repair service, vmState, and event store so the
    /// per-session router applies the user's confirmation tier policy and
    /// caching/audit behaviour identically to the main router.
    ///
    /// MUST run on the main actor — both `AssistantToolRouter` and the
    /// providers it holds are `@MainActor`-isolated.
    private func registerStandardProviders(into router: AssistantToolRouter) {
        // Snapshot the main router's providers and copy each into the new
        // router. The dictionary `providers` is `@Published private(set)`
        // — we have read access from the same module. `register(_:)`
        // invalidates the per-router definition cache automatically.
        let providersSnapshot = chatVM.toolRouter.providers
        for (_, provider) in providersSnapshot {
            router.register(provider)
        }

        // Replicate the main router's non-provider configuration. Each of
        // these is a *reference* into a shared singleton (permission
        // matrix, repair service, vmState, event store, intelligent
        // router) — assigning into the per-session router does not clone
        // the policy or duplicate state; it just makes the new router
        // delegate to the same source of truth as the main router.
        router.permissionMatrix = chatVM.toolRouter.permissionMatrix
        router.repairService = chatVM.toolRouter.repairService
        router.vmState = chatVM.toolRouter.vmState
        router.eventStore = chatVM.toolRouter.eventStore
    }

    /// Apply the same `AssistantService` wiring the main chat service
    /// carries (event store, vm state, oauthManager, apiGateway, grounding
    /// checker, cost governor, etc.) to a freshly-constructed per-session
    /// service. Mirrors the wiring done in `init()` against
    /// `chat.assistantService` so a session's `send(...)` call reaches
    /// every subsystem the main chat path does.
    ///
    /// 2026-05-13 (M-X.2 fix from `GOOD_AGENT_LOGIC_MISMATCHES.md`):
    /// previously the per-session service was missing `retrievalEngine`
    /// (memory injection), `selfLearningCoordinator` (skill retrieval /
    /// post-turn capture), and `personaManager` (persona-driven prompt
    /// blocks). Without those three references, a multi-session task ran
    /// against a stripped-down agent: no memory, no skill catalog
    /// retrieval, no persona injection — measurably worse "understand the
    /// goal" behaviour than the main chat. The fix wires them through to
    /// the same shared singletons the main service uses.
    ///
    /// 2026-05-19 (M-X.2 follow-up): the architectural lift for the
    /// remaining two subsystems — `uncertaintyCalibrator` and
    /// `verificationGate` — landed. Both now have read-side slots on
    /// `AssistantService` itself (`weak var`), and are wired below to the
    /// same shared singletons owned by `ChatViewModel` /
    /// `AutonomousAgentLoop`. The strong references stay on those
    /// authoritative owners (calibrator → ChatViewModel drives the
    /// clarification UI banner; gate → AutonomousAgentLoop drives the
    /// completion-blocking semantics); the slots on `AssistantService`
    /// are pointer-only so per-session services can reach the same
    /// instances. Per-session attribution of clarification questions /
    /// verification results to the originating session card is a
    /// follow-up UI refactor (see open questions in the M-X.2 commit
    /// body).
    private func wireStandardAssistantService(_ service: AssistantService) {
        // Direct field copies from the main chat assistant service. Each
        // of these is a shared singleton; the per-session service merely
        // holds another reference. None of these assignments duplicate
        // state — they all hand-off to the same underlying actor or
        // MainActor-isolated singleton.
        service.oauthManager = chatVM.assistantService.oauthManager
        service.apiGateway = chatVM.assistantService.apiGateway
        service.eventStore = chatVM.assistantService.eventStore
        service.vmState = chatVM.assistantService.vmState
        service.groundingChecker = chatVM.assistantService.groundingChecker
        service.costGovernor = chatVM.assistantService.costGovernor
        service.taskTokenBudget = chatVM.assistantService.taskTokenBudget
        service.intelligentRouter = chatVM.assistantService.intelligentRouter
        service.planFileManager = chatVM.assistantService.planFileManager
        service.editSnapshotStore = chatVM.assistantService.editSnapshotStore
        // M-X.2 fix (2026-05-13): restore the "good agent" workflow in
        // multi-session. Each of these is a `@MainActor`-isolated
        // singleton owned by `AppCoordinator`; multiple per-session
        // services sharing the reference is safe because every entry
        // point already hops to the main actor before mutating state.
        // See the re-entrancy audit in the M-X.2 commit body for the
        // per-subsystem analysis.
        service.retrievalEngine = chatVM.assistantService.retrievalEngine
        service.selfLearningCoordinator = chatVM.assistantService.selfLearningCoordinator
        service.personaManager = chatVM.assistantService.personaManager
        service.projectContextProvider = chatVM.assistantService.projectContextProvider
        // uncertaintyCalibrator and verificationGate are wired as shared singletons
        // here — every per-session AssistantService holds a reference to the SAME
        // underlying calibrator/gate. Same pattern as personaManager and
        // selfLearningCoordinator. The classes' re-entrancy under concurrent
        // multi-session use is documented in their respective FIXMEs / MARK -
        // Concurrency blocks. Per-session attribution of clarification questions /
        // verification results is a follow-up.
        service.uncertaintyCalibrator = chatVM.uncertaintyCalibrator
        service.verificationGate = chatVM.autonomousLoop.verificationGate
    }

    // MARK: - Workspace adoption
    //
    // Called by `BiscuitsApp` (via `FirstRunSetupView.onComplete`) once the
    // user finishes the setup wizard. This is the moment the agent
    // subsystems (which were already built against the legacy AgentOSPaths
    // fallback) pick up the chosen root — we update `AgentOSPaths` so all
    // further file/shell operations resolve against it, persist the path
    // to encrypted settings, and bring the credentials lock online.
    //
    // Subsystems already-initialised against the unconfigured fallback are
    // told to re-provision via `AgentOSBridge.configureRoot`; this is a
    // narrower change than re-running the whole coordinator init and keeps
    // live Combine subscriptions intact.

    /// Adopt a freshly-provisioned workspace returned by
    /// `FirstRunSetupView`. Idempotent on `WorkspaceHandle` identity; safe
    /// to call twice if the UI double-fires.
    func adoptWorkspace(_ handle: WorkspaceHandle) {
        // No-op if this is the workspace we're already using. Guards against
        // setup-view double taps.
        if let current = workspace, current.rootURL == handle.rootURL {
            return
        }

        // Clear the recovery-screen flag the moment the user picks a new
        // workspace. Prevents the recovery banner from lingering after the
        // user successfully resolved the missing-path state.
        missingWorkspacePath = nil

        // Persist the chosen path so the next launch skips first-run.
        settingsStore.settings.workspaceRootPath = handle.rootURL.path
        settingsStore.save()

        // Capture the pre-adoption vault + master-key paths so we can
        // migrate their contents into the workspace after we flip the root.
        // `CredentialStore.vaultDirectory` and `SettingsEncryption.masterKeyURL()`
        // resolve via `AgentOSPaths.isConfigured`, so we need the old paths
        // recorded before `AgentOSPaths.setRoot(...)` fires below.
        let preAdoptionVault = BiscuitsStorage.directory(named: "v2")
            .appendingPathComponent("Credentials", isDirectory: true)
        let preAdoptionMasterKey = SettingsEncryption.masterKeyURL()

        // Mirror the chosen path into the legacy root store. Every agent
        // subsystem that already exists (filesystem, shell, tool providers)
        // resolves paths through AgentOSPaths.root — bumping it here lets
        // them all pick up the change without a per-subsystem rewire.
        AgentOSPaths.setRoot(handle.rootURL)

        // Move the bootstrap credentials vault + master key into the
        // workspace now that `AgentOSPaths.isConfigured == true` resolves
        // to the new root. Best-effort on both: if the source doesn't
        // exist (fresh install) or already matches the destination (same
        // path), these are no-ops.
        SettingsEncryption.migrateMasterKey(from: preAdoptionMasterKey)
        CredentialStore.shared.relocateVault(from: preAdoptionVault)

        // One-shot drain of anything still in the Keychain (pre-migration
        // builds stored all secrets there). After this runs once the
        // Keychain is empty and every read resolves in the vault.
        KeychainMigration.drainKeychainIntoCredentialStore(reason: "workspace adopted")

        // Portable API config: the workspace owns a plain `api.json` with
        // provider + key + model + base URL. This is the canonical source
        // for those four fields — picking a workspace folder restores them
        // with no Keychain dependency, no re-entry, even on a different
        // machine. Apply BEFORE the legacy encrypted-backup restore so the
        // legacy path can fill in everything else (email config, ssh hosts,
        // assistant name, etc.) without overwriting the user's just-restored
        // API setup.
        let appliedAPIConfig = APIKeyStore.loadAndApply(
            workspace: handle,
            into: &settingsStore.settings,
            overrideExisting: true
        )
        if appliedAPIConfig {
            BiscuitsLog.storage.info("AppCoordinator.adoptWorkspace: restored API config from api.json")
            settingsStore.save()
        }

        // Legacy encrypted-backup flow: pulls non-portable fields (email
        // config, ssh hosts, assistant name, special instructions) from
        // `<workspace>/.biscuits/v2/settings.json`. Only fills empty live
        // fields — never silently overwrites this run's state. Failure is
        // non-fatal: missing backup file is the common case for fresh
        // provisions and the restore call simply returns false.
        let restored = settingsStore.restoreFromWorkspaceBackup(workspace: handle)
        if restored {
            BiscuitsLog.storage.info("AppCoordinator.adoptWorkspace: restored prior workspace settings from \(handle.metadataURL.path, privacy: .public)")
        }

        // Auto-resume directly into chat when the workspace already has
        // enough credentials to talk to a model. Two things have to land
        // together for "restore = no re-entry":
        //
        //   1. `hasCompletedSetup` must be true on the live settings, or
        //      the user gets dumped back into the API-setup wizard even
        //      though their key is already populated. `restoreFromWorkspaceBackup`
        //      already flips this when the legacy settings.json backup
        //      carried it, but the portable `api.json` path bypasses that
        //      file entirely — so on a workspace that only ships api.json
        //      (the cross-machine case), the flag was never set and the
        //      user was funnelled back through setup with their API key
        //      pre-filled. That's the bug the user reported.
        //
        //   2. `chatVM.phase` is snapshotted in `ChatViewModel.init` from
        //      `hasCompletedSetup` BEFORE `adoptWorkspace` runs — there is
        //      no observer wiring that flips it post-restore. We have to
        //      call `transitionToChat()` explicitly here for the freshly-
        //      restored credentials to take effect on the UI.
        //
        // The credential check covers all three auth paths:
        //   - Local providers (ollama/lmStudio) need no key.
        //   - OAuth providers need an active OAuth login.
        //   - Everyone else needs a non-empty API key.
        let hasUsableCredentials = workspaceHasUsableCredentials()
        if hasUsableCredentials, !settingsStore.settings.hasCompletedSetup {
            settingsStore.settings.hasCompletedSetup = true
            if settingsStore.settings.setupCompletedAt == nil {
                settingsStore.settings.setupCompletedAt = Date()
            }
            settingsStore.save()
            BiscuitsLog.storage.info(
                "AppCoordinator.adoptWorkspace: workspace already has usable credentials (provider=\(self.settingsStore.settings.modelProvider.rawValue, privacy: .public)); marked setup complete"
            )
        }
        if settingsStore.settings.hasCompletedSetup, chatVM.phase != .chat {
            chatVM.transitionToChat()
        }

        // Belt-and-braces: if the legacy backup brought back a provider +
        // model + (vault-stored) API key but no `api.json` existed on this
        // workspace (older format), force a write now so the workspace is
        // self-sufficient on the next move. Without this, a user who
        // restores from a pre-`api.json` backup would have to re-enter
        // their key the *next* time they move the folder, even though
        // this restore succeeded. `subscribeToAPIConfigChanges` writes
        // api.json once on adopt, but only if the api.json save guard
        // (provider != .none AND non-empty key) passes — which it now
        // will because the legacy restore populated those fields.
        if hasUsableCredentials,
           !appliedAPIConfig,
           !APIKeyStore.exists(workspace: handle) {
            let wrote = APIKeyStore.save(workspace: handle, settings: settingsStore.settings)
            if wrote {
                BiscuitsLog.storage.info(
                    "AppCoordinator.adoptWorkspace: regenerated api.json from legacy backup so future workspace moves auto-restore"
                )
            }
        }

        // Wire the on-change persistence: any time the user updates the
        // API key, model, provider, or base URL in the live settings, we
        // immediately write a fresh api.json so the workspace stays self-
        // contained. Single sink installed once per adopted workspace —
        // `subscribeToAPIConfigChanges` no-ops if already wired.
        subscribeToAPIConfigChanges(workspace: handle)

        // Re-provision the bridge so the sandbox profile and directory
        // tree come up against the new root. `configureRoot` on the bridge
        // is designed for exactly this transition.
        //
        // BUG FIX (split-brain on reconfigure failure): the previous
        // implementation was fire-and-forget — `settings.workspaceRootPath`
        // and `AgentOSPaths` had ALREADY been updated to the new root above,
        // but the bridge reconfigure ran in a detached Task. If it failed
        // (permission, disk full, VM down) the bridge stayed on the OLD
        // mount layout while every path resolver pointed at the new root.
        // Tool calls would write through `filesApp.workspace` (new) but
        // read via `bridge.readFile` (old) — a split-brain state that
        // survived restart because the new path was already persisted.
        //
        // Surface the bridge state to the user via `chatVM.errorMessage`
        // so a failed reconfigure is visible. We still don't roll back the
        // path here — the new root is already the authoritative one (the
        // user explicitly picked it) — but we DO want the user to see that
        // tool calls will fail until the bridge becomes ready.
        if let bridge = vmState.linuxBridge {
            Task { @MainActor [weak self] in
                await bridge.configureRoot(handle.rootURL)
                if !bridge.isReady {
                    let msg = "Workspace updated, but the agent runtime failed to re-provision against the new folder. Tool calls that need the runtime will fail until you restart Biscuits."
                    BiscuitsLog.vm.error("AppCoordinator.adoptWorkspace: bridge.configureRoot completed but isReady=false")
                    self?.chatVM.errorMessage = msg
                }
            }
        }

        // Credentials lock + tool provider. Built here (not in init) so
        // the tool is only reachable once a workspace actually exists —
        // registering against a nil workspace would let the agent see a
        // tool that would always error.
        let lock = CredentialsLock(workspace: handle, settingsStore: settingsStore)
        let credsApp = CredentialsApp(lock: lock, vmState: vmState, workspace: handle)
        chatVM.toolRouter.register(credsApp)
        self.credentialsLock = lock
        self.credentialsApp = credsApp

        // Chat-history markdown exporter (April 2026 Tasks 2 + 3). Same
        // lifecycle as the credentials lock — only reachable once a
        // workspace is adopted. Replaces any prior exporter so adopting
        // a new workspace points writes at the new destination.
        if let existing = chatHistoryExporter {
            // BUG FIX (HIGH): cancel all pending writes on the old exporter
            // before replacing it. Otherwise debounced tasks will continue to
            // run against the OLD workspace path after adoption.
            existing.shutdown()
            chatVM.assistantService.delegates.remove(existing)
        }
        let historyExporter = ChatHistoryMarkdownExporter(
            workspace: handle,
            credentialsLock: lock
        )
        chatVM.assistantService.delegates.add(historyExporter)
        self.chatHistoryExporter = historyExporter
        chatVM.chatHistoryExporter = historyExporter

        // Self-learn — agent-driven HTTP tool builder (Killer Feature 1).
        // Same lifecycle as the credentials lock: only reachable once a
        // workspace is adopted. Replaces any prior tool registration so
        // switching workspaces points the draft store + capture sheet at
        // the new root.
        if let priorSLT = selfLearnTool {
            chatVM.toolRouter.unregister(appID: priorSLT.appID)
        }
        customToolManager.setCredentialsLock(lock)
        do {
            let draftStore = try ToolDraftStore(workspace: handle)
            let slt = SelfLearnTool(
                draftStore: draftStore,
                customToolManager: customToolManager,
                credentialsLock: lock,
                workspace: handle,
                vmState: vmState,
                settingsStore: settingsStore
            )
            chatVM.toolRouter.register(slt)
            self.toolDraftStore = draftStore
            self.selfLearnTool = slt
        } catch {
            BiscuitsLog.plugin.error(
                "AppCoordinator.adoptWorkspace: failed to construct ToolDraftStore: \(error.localizedDescription, privacy: .public). Self-learn tool surface will be unavailable for this workspace."
            )
            self.toolDraftStore = nil
            self.selfLearnTool = nil
        }

        // Workspace handle → VMFilesApp so `files_write` routing (Task 1)
        // can reach the Downloads directory.
        self.filesApp.workspace = handle

        // Tier 1 tool providers that take LLM-controlled paths must see
        // the workspace handle so every `resolveSubpath` call canonicalises
        // against the right root. Mirrors the `filesApp.workspace` wiring
        // above — these providers fail closed until the handle is set.
        self.pdfApp.workspace = handle
        self.archiveApp.workspace = handle
        self.audioApp.workspace = handle
        self.imageApp.workspace = handle
        self.documentCreatorApp.workspace = handle
        self.documentCreatorApp.snapshotCapture = self.snapshotCapture

        // Tier 2 providers that resolve LLM-controlled paths.
        self.sshTool.workspace = handle
        self.shortcutsTool.workspace = handle
        self.photosTool.workspace = handle
        self.packageManagerTool.workspace = handle
        self.dockerTool.workspace = handle
        self.screenRecordTool.workspace = handle
        self.downloadTool.workspace = handle
        self.systemInfoTool.workspace = handle
        self.finderTagsTool.workspace = handle

        // Tier 3 providers.
        self.utilityTools.workspace = handle
        self.ffmpegTool.workspace = handle
        self.rssTool.workspace = handle

        // Tier 4 starter.
        self.semanticDiffTool.workspace = handle

        // Tier 4 FS watcher is workspace-scoped; spin it up now.
        self.fileSystemWatcher = FileSystemWatcher(workspace: handle)

        // Projects + Routines + Schedules — re-bind to the new workspace.
        // `bind` is idempotent on the same handle and seeds the default
        // project on first run so the sidebar entry is never empty.
        self.projectsCoordinator.bind(to: handle)

        // Draft Mode — rebuild the store + coordinator against the new
        // workspace root. The helper cancels any prior mirror subscription
        // before installing a fresh one, so there's no zombie sink risk.
        self.bootstrapDraftMode(workspace: handle)

        // Multi-Session rebind (Phase B Fix #3). The shared progress
        // tracker writes to `<root>/.biscuits/multi-session/progress.md`,
        // and per-session routers' file-tool workspace handles point at
        // the old root via shared singletons we just rewired above. The
        // safest path on a workspace switch is to nuke any in-flight
        // multi-session work and rebuild fresh, rather than try to
        // surgically rewire every per-session service:
        //
        //   1. Cancel all in-flight tasks + drop the per-session
        //      services/routers BEFORE swapping the tracker — the
        //      cancellation guarantees no session is mid-write into the
        //      old tracker actor when we replace the reference.
        //   2. Build a fresh `SharedProgressTracker` against the new
        //      root and swap it onto the manager.
        //   3. If anything was cancelled, surface a one-time recovery
        //      banner via `chatVM.errorMessage` so the user knows their
        //      parallel work was interrupted by the workspace switch.
        let cancelledCount = self.multiSessionManager.cancelAllAndClear()
        self.multiSessionManager.detachTracker()
        let newTracker = SharedProgressTracker(workspaceRoot: handle.rootURL)
        self.sharedProgressTracker = newTracker
        self.multiSessionManager.attachTracker(newTracker)
        // BUG FIX (milestone-2 audit): the coordination tool provider held
        // its own strong reference to the OLD tracker (was a `let` slot;
        // see `MultiSessionCoordinationToolProvider.tracker`'s comment).
        // `coord_announce_intent` and `coord_read_progress` would have
        // continued reading/writing the OLD workspace's progress.md after
        // the switch, while file-edit observed claims (via
        // `MultiSessionManager.reportFileEdit`) routed to the NEW tracker.
        // Re-point the provider so both paths land in the same actor and
        // the OLD tracker can deinit instead of leaking once per workspace
        // adoption.
        self.multiSessionCoordinationProvider.attachTracker(newTracker)
        if cancelledCount > 0 {
            let plural = cancelledCount == 1 ? "session was" : "sessions were"
            let message = "\(cancelledCount) multi-session \(plural) cancelled because the workspace was switched. The progress tracker now points at the new workspace."
            BiscuitsLog.storage.info(
                "AppCoordinator.adoptWorkspace: cancelled \(cancelledCount, privacy: .public) in-flight multi-session task(s) on workspace switch"
            )
            self.chatVM.errorMessage = message
        }

        self.workspace = handle
    }

    // MARK: - Credential readiness probe

    /// True when the live settings currently hold enough to actually talk
    /// to a model — i.e. enough to skip the API-setup wizard and land the
    /// user directly in chat after `adoptWorkspace`. Called by
    /// `adoptWorkspace` AFTER the api.json + legacy-backup restores have
    /// run, so the settings reflect whatever the workspace shipped with.
    ///
    /// Three accepted shapes, matching `SetupViewModel.canProceed`:
    ///   - Local provider (Ollama / LM Studio): no key required.
    ///   - OAuth provider with an active OAuth login present.
    ///   - Anyone else: a non-empty API key.
    ///
    /// Keep in sync with `SetupViewModel.canProceed` (SetupFlow.swift):
    /// the readiness contract is the same — what the wizard would have
    /// accepted as "complete" is what we accept as "no need to run the
    /// wizard at all."
    private func workspaceHasUsableCredentials() -> Bool {
        let s = settingsStore.settings
        guard s.modelProvider != .none else { return false }
        if s.modelProvider.isLocal { return true }
        if s.authMethod == .oauth, let op = s.modelProvider.oauthProvider {
            return oauthManager.isLoggedIn(provider: op)
        }
        if s.modelProvider.requiresAPIKey {
            return !s.apiKey.trimmedBiscuitsValue.isEmpty
        }
        // Any provider that doesn't require a key and isn't local (rare —
        // currently nothing). Accept as ready so we don't strand a future
        // provider shape behind the wizard.
        return true
    }

    // MARK: - API config persistence

    /// Persist the live API config (provider/key/model/baseURL) to
    /// `<workspace>/.biscuits/api.json` whenever any of those four fields
    /// changes. Installed once per adopted workspace from `adoptWorkspace`;
    /// the sink is owned by `subscriptions` so it lives until the next
    /// `adoptWorkspace` call (or app shutdown). Replacing the workspace
    /// re-adds a fresh sink against the new handle.
    private func subscribeToAPIConfigChanges(workspace handle: WorkspaceHandle) {
        // Capture the current snapshot so we only persist when one of the
        // four fields actually changes — avoids a write storm when other
        // unrelated fields (assistant name, automation mode) update.
        struct APIShape: Equatable {
            let provider: ModelProvider
            let apiKey: String
            let modelName: String
            let apiBaseURL: String
        }

        // BUG FIX: Previously every call to `adoptWorkspace` appended a new
        // sink into `subscriptions` without removing the prior one. After a
        // single workspace switch, two sinks fired on every settings change;
        // after N switches, N sinks ran in parallel, all writing api.json
        // and accumulating closures in memory. Cancel any pre-existing sink
        // first; store the new one in its own dedicated slot rather than
        // the shared `subscriptions` set so it can be cancelled and replaced
        // cleanly on each adoption without leaving zombie entries behind.
        apiConfigSubscription?.cancel()
        apiConfigSubscription = nil

        // Write once on adopt so a fresh-provision workspace gets an
        // api.json the moment the user finishes the API-setup wizard.
        APIKeyStore.save(workspace: handle, settings: settingsStore.settings)

        apiConfigSubscription = settingsStore.$settings
            .map { APIShape(
                provider: $0.modelProvider,
                apiKey: $0.apiKey,
                modelName: $0.modelName,
                apiBaseURL: $0.apiBaseURL)
            }
            .removeDuplicates()
            .dropFirst()
            // Debounce by 500ms so typing in the API-key textfield doesn't
            // trigger a synchronous JSON encode + atomic disk write per keystroke.
            // Avoids main-thread hitches, FSEvents spam, and Time Machine
            // snapshots of partial keys.
            .debounce(for: .milliseconds(500), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, let workspace = self.workspace else { return }
                APIKeyStore.save(workspace: workspace, settings: self.settingsStore.settings)
            }
    }

    // MARK: - Draft Mode bootstrap

    /// Build the Draft Mode store + coordinator against `handle`, wire them
    /// into the chat router and view-model, and subscribe to
    /// `store.$currentDraft` so updates mirror onto `vmState.currentDraftRun`
    /// at most every 150ms (the project guardrails anti-pattern #4: never forward an
    /// `@Published` at streaming rate without throttle). Idempotent on
    /// workspace switch — cancels the prior mirror subscription before
    /// installing the new one.
    private func bootstrapDraftMode(workspace handle: WorkspaceHandle) {
        let store = DraftRunStore(workspaceHandle: handle)
        let coordinator = DraftModeCoordinator(
            store: store,
            vmState: vmState,
            toolRouter: chatVM.toolRouter,
            assistantServiceProvider: { [weak self] in self?.chatVM.assistantService },
            conversationProvider: { [weak self] id in
                guard let self else { return nil }
                if let active = self.chatVM.activeConversation, active.id == id {
                    return active
                }
                return self.chatVM.conversations.first(where: { $0.id == id })
            },
            // Persist the wake's conversation snapshot through the chat
            // view-model's saver — the wake fires outside ChatViewModel.send's
            // commitFinishedConversation path, so without this sink the
            // wake's injected system note + agent redraft response would
            // never reach `ConversationStore.save(_:)` and would vanish on
            // relaunch (while the draft's queued tool calls survive in the
            // DraftRunStore).
            conversationSink: { [weak self] conv in
                self?.chatVM.saveConversation(conv)
            }
        )
        self.draftRunStore = store
        self.draftModeCoordinator = coordinator
        chatVM.toolRouter.bindDraftCoordinator(coordinator)
        chatVM.draftCoordinator = coordinator
        chatVM.draftRunStore = store

        // Mirror the store's currentDraft onto vmState.currentDraftRun.
        // Throttled to ≤1 update per 150ms — a long-running draft can fire
        // many sequential mutations as the agent queues tool calls, and the
        // chat surface's redraw cost adds up.
        draftRunMirrorSubscription?.cancel()
        draftRunMirrorSubscription = store.$currentDraft
            .throttle(for: .milliseconds(150), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] draft in
                guard let self else { return }
                self.vmState.currentDraftRun = draft
                // Pop the resume banner when an already-persisted draft
                // surfaces in `.awaitingReview` and the user didn't just
                // trigger it themselves. The coordinator's
                // `userJustTriggeredDraft` flag suppresses the banner for
                // freshly-finalized drafts (same turn the user is
                // actively watching).
                if let draft = draft,
                   draft.status == .awaitingReview,
                   self.draftModeCoordinator?.userJustTriggeredDraft == false {
                    self.vmState.draftResumeBannerShown = true
                } else if draft == nil {
                    self.vmState.draftResumeBannerShown = false
                }
            }

        // Load whatever draft (if any) is on disk for the currently-active
        // conversation so the chat hydrates with the right state. No-op
        // when there is no active conversation yet (first launch path).
        if let conv = chatVM.activeConversation {
            store.loadForConversation(conv.id)
        }
    }

    // MARK: - Linux VM Lifecycle

    /// Gracefully shuts down the Linux VM on app termination (BUG-4 fix —
    /// see `wireSubscriptions(...)` in `AppCoordinator+Subscriptions.swift`).
    ///
    /// Called from the `NSApplication.willTerminateNotification` handler,
    /// wrapped in `withThrowingTimeout(seconds: 3)` so a wedged VZ
    /// subprocess can't block the host's quit path past the ~5s window
    /// macOS gives between willTerminate and SIGKILL.
    ///
    /// Order:
    ///   1. `cancelBoot()` — if a boot Task is still in flight, drop it
    ///      first so `shutdown()`'s `guard status == .running` doesn't
    ///      silently short-circuit on a half-booted VM.
    ///   2. `shutdown()` — sends `poweroff` over the serial console, waits
    ///      up to 2s, then falls back to `requestStop()` and tears down
    ///      the host-side pipe FDs (see `LinuxVMHost.swift:688`).
    ///
    /// VMState holds `linuxVM` as a `weak var`, so if nothing else retains
    /// the VM by the time we get here, the property is already nil and
    /// there's nothing to do.
    @MainActor
    func shutdownLinuxVM() async {
        guard let linuxVM = vmState.linuxVM else {
            BiscuitsLog.vm.info("AppCoordinator.shutdownLinuxVM: vmState.linuxVM is nil; nothing to shut down")
            return
        }
        linuxVM.cancelBoot()
        await linuxVM.shutdown()
        BiscuitsLog.vm.info("AppCoordinator.shutdownLinuxVM: Linux VM shutdown complete")
    }

    // MARK: - Agent Environment Reset (Phase 7 warm-pool integration)

    /// Reset the agent's Linux environment to factory state. If a warm-pool
    /// replacement is ready, uses `swapRootfs(to:)` for a fast reboot (~5s).
    /// Otherwise falls back to a cold reboot against the bundled rootfs.
    ///
    /// After a successful reset, kicks off a background warm-pool preparation
    /// so the next reset is also fast.
    ///
    /// Called from `VMReadinessView`'s "Reset Environment" button.
    @MainActor
    func resetAgentEnvironment() async throws {
        guard let linuxVM = vmState.linuxVM else {
            BiscuitsLog.vm.warning("AppCoordinator.resetAgentEnvironment: linuxVM is nil")
            return
        }

        // Cold-reboot helper. Used both as the no-warm-replacement path and
        // as the recovery path when a warm swap fails (BUG FIX 2026-05-20:
        // previously, a warm-swap failure left the user wedged in `.failed`
        // despite the log claiming "falling back to cold reboot"). After a
        // failed `swapRootfs`, `linuxVM.status` is `.error`, which would
        // make a naive `bootInBackground` trip the already-failed sentinel.
        // Clear `.error → .stopped` so `boot()` accepts the fresh attempt.
        func coldReboot() async {
            BiscuitsLog.vm.info("AppCoordinator.resetAgentEnvironment: cold rebooting")
            vmState.linuxVMBootState = .booting
            linuxVM.cancelBoot()
            await linuxVM.shutdown()
            // BUG FIX: clear `.error` from a failed swap so `boot()` does
            // not return `.alreadyFailed`. `swapRootfs` does the same
            // transition inline (LinuxVMHost.swift line 1242).
            if linuxVM.status == .error {
                linuxVM.status = .stopped
                linuxVM.errorMessage = nil
            }
            linuxVM.bootInBackground(state: vmState)
        }

        // Try the warm-pool path first — near-instant swap.
        if await LinuxVMWarmPool.shared.hasWarmReplacement(),
           let warmURL = await LinuxVMWarmPool.shared.currentWarmReplacementURL() {
            BiscuitsLog.vm.info("AppCoordinator.resetAgentEnvironment: swapping to warm replacement")
            vmState.linuxVMBootState = .booting
            do {
                try await linuxVM.swapRootfs(to: warmURL)
                await LinuxVMWarmPool.shared.discardWarmReplacement()
                vmState.linuxVMBootState = .ready
                BiscuitsLog.vm.info("AppCoordinator.resetAgentEnvironment: warm swap complete")
            } catch {
                // BUG FIX 2026-05-20 (Codex round 1 audit): actually fall
                // back to cold reboot. The pre-fix code only set `.failed`
                // and never recovered — leaving the user stuck.
                BiscuitsLog.vm.error(
                    "AppCoordinator.resetAgentEnvironment: warm swap failed (\(error.localizedDescription, privacy: .public)), falling back to cold reboot"
                )
                // Discard the (possibly corrupted) warm replacement so we
                // don't try it again on the next reset.
                await LinuxVMWarmPool.shared.discardWarmReplacement()
                await coldReboot()
            }
        } else {
            // Cold path: stop + reboot against the bundled rootfs.
            BiscuitsLog.vm.info("AppCoordinator.resetAgentEnvironment: no warm replacement available, cold rebooting")
            await coldReboot()
        }

        // Replenish the warm pool in the background for the next reset.
        prepareWarmPoolInBackground()
    }

    /// Clone the bundled rootfs into the warm pool so the next
    /// `resetAgentEnvironment()` can do a fast swap instead of a cold reboot.
    /// Safe to call multiple times — `prepareWarmReplacement` is idempotent
    /// under actor isolation.
    ///
    /// Called after VM boot succeeds (in `WorkspaceBootstrap`) and after each
    /// successful reset.
    func prepareWarmPoolInBackground() {
        guard let bundledRootfs = Foundation.Bundle.main.url(
            forResource: "rootfs",
            withExtension: "img",
            subdirectory: "LinuxVM"
        ) else {
            BiscuitsLog.vm.warning("AppCoordinator.prepareWarmPoolInBackground: bundled rootfs.img not found in LinuxVM/")
            return
        }
        Task.detached(priority: .background) {
            do {
                try await LinuxVMWarmPool.shared.prepareWarmReplacement(template: bundledRootfs)
            } catch {
                BiscuitsLog.vm.warning(
                    "AppCoordinator.prepareWarmPoolInBackground: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }
}
