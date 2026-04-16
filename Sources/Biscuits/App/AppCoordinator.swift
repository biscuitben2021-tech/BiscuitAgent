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

    // Workspace
    let filesApp: VMFilesApp
    let browserApp: VMBrowserApp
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

    init() {
        // 1. Core foundation: settings, VM, OAuth, agent DB, gateway.
        let settings = BiscuitsSettingsStore()
        let vm = VMState()
        let oauth = OAuthManager()
        oauth.settingsStore = settings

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

        let chat = ChatViewModel(
            settingsStore: settings,
            eventStore: events,
            permissionMatrix: permissions,
            goalStack: goals
        )
        self.settingsStore = settings
        self.vmState = vm
        self.chatVM = chat
        self.oauthManager = oauth
        self.setupVM = SetupViewModel(settingsStore: settings, oauthManager: oauth) {
            chat.transitionToChat()
        }

        // 3. Wire core services into the assistant service. (Memory wiring lives in MemoryBootstrap.)
        chat.assistantService.oauthManager = oauth
        chat.assistantService.apiGateway = gateway
        chat.assistantService.eventStore = events
        chat.assistantService.vmState = vm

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
        self.chatAutoSaver = workspaceBundle.chatAutoSaver
        self.workspaceTool = workspaceBundle.workspaceTool
        self.visualizationTool = workspaceBundle.visualizationTool
        self.branchTracker = workspaceBundle.branchTracker
        self.workspaceFolderManager = workspaceBundle.workspaceFolderManager
        self.clipboardSync = workspaceBundle.clipboardSync
        self.adapterRegistry = workspaceBundle.adapterRegistry

        // Now that the Linux bridge exists, finish wiring the ground checker
        // so file/line-number claim verification can hit the real VM.
        // Guard against nil linuxBridge (e.g., if VM boot images are missing).
        if let bridge = vm.linuxBridge {
            grounding.linuxBridge = bridge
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
        self.vmToolRegistry = toolRegistry
        self.vmCLIToolProvider = cliToolProvider

        // Wire install detection into the terminal app so running install
        // commands (apk add, npm install -g, pip install, etc.) triggers a
        // rescan of the VM tool registry.
        workspaceBundle.terminalApp.vmToolRegistry = toolRegistry

        // VM Package Manager app (Phase 7) — graphical package manager for the VM.
        // Registers as a tool provider so the agent can install/search packages.
        let pkgApp: VMPackageManagerApp
        if let bridge = vm.linuxBridge {
            pkgApp = VMPackageManagerApp(vmState: vm, bridge: bridge)
        } else {
            // Fallback: create with a placeholder bridge (limited functionality).
            let fallbackBridge = LinuxBridge(
                linuxVM: LinuxVM(sharedDirectory: BiscuitsStorage.directory(named: "v2/LinuxTransfer")),
                sharedDirectory: BiscuitsStorage.directory(named: "v2/LinuxTransfer"),
                bootManager: LinuxBootManager()
            )
            pkgApp = VMPackageManagerApp(vmState: vm, bridge: fallbackBridge)
        }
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

        // 10. Combine subscriptions — all stored properties are now initialized.
        wireSubscriptions(
            chat: chat, settings: settings, vm: vm,
            server: integrationsBundle.localServer,
            gateway: integrationsBundle.chatPlatformGateway
        )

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
        Task {
            await firewall.applyDefaultRules()
        }

        // 12b. Initial VM tool registry scan + credential sharing. Runs after the
        // bridge is ready so we pick up pre-installed tools (python3, curl, etc.)
        // on first launch. Also pushes the API key to the VM if opt-in enabled.
        let settingsForBoot = settings
        Task {
            // Wait for bridge ready (same pattern as WorkspaceBootstrap)
            for _ in 0..<60 {
                if vm.linuxBridge?.isReady == true { break }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            await toolRegistry.scanInstalledTools()

            // Phase 5c: push API key to VM if user opted in.
            if settingsForBoot.settings.shareAPIKeyWithVM,
               !settingsForBoot.settings.apiKey.trimmedBiscuitsValue.isEmpty,
               let bridge = vm.linuxBridge {
                let key = settingsForBoot.settings.apiKey.trimmedBiscuitsValue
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
    }
}
