import Foundation

// MARK: - Differentiators Coordinator
// Single initialization point for all Phase 6 subsystems.

@MainActor
final class DifferentiatorsCoordinator: ObservableObject {
    let healingExecutor: SelfHealingExecutor
    let personaManager: PersonaManager
    let triggerEngine: TriggerEngine?
    let workflowOrchestrator: WorkflowOrchestrator?
    let ecommerceBridge: ECommerceBridge
    let bookingBridge: BookingBridge
    let smartHomeBridge: SmartHomeBridge
    let mailBridge: MailBridge

    init(database: AgentDatabase?, toolRouter: AssistantToolRouter, eventStore: AgentEventStore?,
         intelligentRouter: IntelligentToolRouter? = nil) {
        self.healingExecutor = SelfHealingExecutor(database: database, eventStore: eventStore, intelligentRouter: intelligentRouter)
        self.personaManager = PersonaManager()

        if let db = database {
            // Build workflow orchestrator first (trigger engine depends on it)
            let orchestrator = WorkflowOrchestrator(
                database: db,
                toolRouter: toolRouter,
                healingExecutor: healingExecutor,
                eventStore: eventStore
            )
            self.workflowOrchestrator = orchestrator

            self.triggerEngine = TriggerEngine(
                database: db,
                eventStore: eventStore,
                workflowOrchestrator: orchestrator,
                toolRouter: toolRouter
            )
        } else {
            self.triggerEngine = nil
            self.workflowOrchestrator = nil
        }

        self.ecommerceBridge = ECommerceBridge()
        self.bookingBridge = BookingBridge()
        self.smartHomeBridge = SmartHomeBridge()
        self.mailBridge = MailBridge()
    }

    /// Start background services.
    func start() async {
        await triggerEngine?.start(interval: 60)
    }

    /// Stop background services.
    func stop() async {
        await triggerEngine?.stop()
    }

    /// All bridge tool providers for registration.
    var allBridges: [any AgentToolProvider] {
        [ecommerceBridge, bookingBridge, smartHomeBridge, mailBridge]
    }
}
