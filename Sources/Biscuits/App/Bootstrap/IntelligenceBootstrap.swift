import Foundation

/// Builds the intelligence subsystem: the `IntelligentToolRouter` (synced
/// from the chat tool router at this exact moment), the `TaskPlanner`,
/// the `PlanExecutionEngine`, the `SkillEngine`, the `DifferentiatorsCoordinator`
/// (self-healing + persona + workflow + triggers), and the multi-agent
/// collaboration layer (catalog + manager + handoff tool).
///
/// IMPORTANT: `intelligentRouter.syncFromToolRouter()` is called as part of
/// build, so the router only sees the tools registered _at the time of build_.
/// Tools registered later (calendar, email, MCP, etc.) deliberately are not
/// in the planner's view — this preserves the original AppCoordinator
/// behavior. Caller must run this bootstrap AFTER all "early" tools
/// (profile + VM apps + agent tools) are already on `chat.toolRouter`.
@MainActor
struct IntelligenceBootstrap {
    struct Bundle {
        let intelligentRouter: IntelligentToolRouter
        let taskPlanner: TaskPlanner
        let planEngine: PlanExecutionEngine
        let skillEngine: SkillEngine?
        let differentiators: DifferentiatorsCoordinator
        let agentCatalog: AgentCatalog
        let collaborationManager: CollaborationManager
        let workflowMatcher: WorkflowMatcher?
        let workflowTracker: WorkflowTracker?
        // Exposed for SelfLearningCoordinator wiring
        let skillStore: SkillStore
        let skillAuthor: SkillAuthor
    }

    // See `MemoryBootstrap` for the rationale on the sync (not `async`)
    // signature: `AppCoordinator.init` must be synchronous because
    // `@StateObject` requires it.
    static func build(
        settingsStore: BiscuitsSettingsStore,
        permissionMatrix: PermissionMatrix,
        database: AgentDatabase?,
        eventStore: AgentEventStore?,
        memoryGraph: MemoryGraphStore?,
        vectorStore: MemoryVectorStore?,
        codebaseIndexer: CodebaseIndexer?,
        chat: ChatViewModel
    ) -> Bundle {
        // Intelligent router — uses the chat's tool router and snapshots its
        // current contents. Anything registered later won't show up.
        let intRouter = IntelligentToolRouter(
            toolRouter: chat.toolRouter,
            memoryGraph: memoryGraph,
            eventStore: eventStore,
            vectorStore: vectorStore
        )
        intRouter.codebaseIndexer = codebaseIndexer
        intRouter.syncFromToolRouter()

        // Planner closes over the router, so the closure runs at planning
        // time and reflects whatever's in the router at that moment.
        let planner = TaskPlanner(
            settingsStore: settingsStore,
            permissionMatrix: permissionMatrix,
            availableTools: { intRouter.toolSummaries() }
        )
        let engine = PlanExecutionEngine(
            toolRouter: chat.toolRouter,
            permissionMatrix: permissionMatrix,
            eventStore: eventStore
        )

        // Skill store + author — created unconditionally since they don't
        // need the database. Used by both SkillEngine and WorkflowSkillPromoter.
        let skillStore = SkillStore()
        let skillAuthor = SkillAuthor(settingsStore: settingsStore, store: skillStore)

        // Skill engine (Phase 5) — only when DB available. Registers itself
        // as a tool with the chat router and loads stored skills in the
        // background.
        // BUG FIX: `SkillGapDetector` requires a non-optional `AgentEventStore`.
        // Previously this code force-unwrapped `eventStore!` inside the
        // `if let db = database` branch on the assumption that an event store
        // always exists whenever the database does. That coupling is fragile —
        // future changes to `AgentEventStore.init` could break it silently
        // and crash on launch. Gate the skill engine on BOTH `database` AND
        // `eventStore` being available so a missing event store simply
        // disables the skill engine instead of trapping.
        let skillEngine: SkillEngine?
        if let db = database, let events = eventStore {
            let gapDetector = SkillGapDetector(eventStore: events, memoryGraph: memoryGraph, router: intRouter)
            let engine = SkillEngine(
                store: skillStore, gapDetector: gapDetector, author: skillAuthor,
                settingsStore: settingsStore, eventStore: events, router: intRouter, database: db
            )
            chat.toolRouter.register(engine)
            engine.onDefinitionCacheInvalidation = { [weak chat] in
                chat?.toolRouter.invalidateDefinitionCache()
            }
            Task { await engine.initialize() }
            skillEngine = engine
        } else {
            skillEngine = nil
        }

        // Workflow learning cycle — track, match, and promote workflows.
        let workflowPatternStore = WorkflowPatternStore()
        let workflowMatcher = WorkflowMatcher(patternStore: workflowPatternStore, vectorStore: vectorStore)
        let workflowTracker = WorkflowTracker(patternStore: workflowPatternStore, vectorStore: vectorStore)
        let workflowPromoter = WorkflowSkillPromoter(
            skillAuthor: skillAuthor,
            skillStore: skillStore,
            skillEngine: skillEngine,
            patternStore: workflowPatternStore
        )
        workflowTracker.promoter = workflowPromoter

        // Wire tracker into the assistant service via multicast delegate
        chat.assistantService.delegates.add(workflowTracker)
        // Wire matcher + tracker into ChatViewModel
        chat.workflowMatcher = workflowMatcher
        chat.workflowTracker = workflowTracker

        // Differentiators (Phase 6) — self-healing + persona + workflow + triggers.
        let diffCoordinator = DifferentiatorsCoordinator(
            database: database, toolRouter: chat.toolRouter, eventStore: eventStore,
            intelligentRouter: intRouter
        )
        // Wire self-healing and persona into the assistant service.
        chat.assistantService.healingExecutor = diffCoordinator.healingExecutor
        chat.assistantService.personaManager = diffCoordinator.personaManager

        // Multi-agent collaboration (Phase 7).
        let agentsDir = BiscuitsStorage.directory(named: "v2/Agents")
        // Use bundled agents from the app bundle Resources/Agents, falling back to user agents dir.
        // NOTE: Foundation.Bundle is fully qualified because IntelligenceBootstrap also has
        // an inner `Bundle` struct that shadows the global type.
        let bundledAgentsDir: URL = {
            if let bundleURL = Foundation.Bundle.main.resourceURL?.appendingPathComponent("Agents"),
               FileManager.default.fileExists(atPath: bundleURL.path) {
                return bundleURL
            }
            return agentsDir
        }()
        let catalog = AgentCatalog(agentsDirectory: agentsDir, sourceDirectory: bundledAgentsDir)
        let collabManager = CollaborationManager(catalog: catalog, eventStore: eventStore)
        chat.assistantService.collaborationManager = collabManager

        let handoffTool = CollaborationHandoffTool(manager: collabManager)
        chat.toolRouter.register(handoffTool)

        // Wire the autonomous loop with the task planner.
        chat.autonomousLoop.taskPlanner = planner

        // Background services.
        Task { await diffCoordinator.start() }
        Task { await catalog.loadAll() }

        return Bundle(
            intelligentRouter: intRouter,
            taskPlanner: planner,
            planEngine: engine,
            skillEngine: skillEngine,
            differentiators: diffCoordinator,
            agentCatalog: catalog,
            collaborationManager: collabManager,
            workflowMatcher: workflowMatcher,
            workflowTracker: workflowTracker,
            skillStore: skillStore,
            skillAuthor: skillAuthor
        )
    }
}
