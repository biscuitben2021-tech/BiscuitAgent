import Foundation
import Combine
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Daemon Task Host
//
// The brain of the BiscuitsDaemon process. Owns:
// - One shared `BiscuitsSettingsStore` (read from disk on init)
// - One shared `OAuthManager` (tokens live in Keychain — cross-process safe)
// - One shared `APIGateway`, `PermissionMatrix`, `AgentEventStore`
// - A list of `DaemonRunningTask` instances, each with its own
//   `AssistantService` + `AutonomousAgentLoop`
//
// What it intentionally does NOT own:
// - The Linux VM (the GUI process keeps that — daemon-mode tasks run with
//   web search + LLM only, no shell/file/code tools)
// - The LocalServer (port conflict with GUI)
// - Plugin/MCP managers (they spawn helper processes that we'd have to track
//   independently)
//
// Persistence: every state change writes `daemon-state.json` so a daemon
// restart picks up where it left off. Tasks that were running at restart are
// re-queued and resumed from their persisted `AutonomousLoopSnapshot`.

@MainActor
final class DaemonTaskHost: ObservableObject {
    let serverStartTime: Date

    // Shared infrastructure (one per daemon process)
    let settingsStore: BiscuitsSettingsStore
    let oauthManager: OAuthManager
    let agentDatabase: AgentDatabase?
    let eventStore: AgentEventStore?
    let permissionMatrix: PermissionMatrix
    let apiGateway: APIGateway

    // Tasks
    @Published private(set) var runningTasks: [UUID: DaemonRunningTask] = [:]
    /// Insertion-ordered list so `listTaskSummaries()` returns a stable view.
    private var taskOrder: [UUID] = []
    /// Bounded ring of completed/failed tasks the GUI can still query for the
    /// post-mortem detail view. Older entries get evicted as new tasks finish.
    private var terminalHistory: [UUID: DaemonRunningTask] = [:]
    private let terminalHistoryCap = 64

    // Sleep/wake + resource governor wiring
    @Published private(set) var isPaused: Bool = false
    private(set) var sleepWakeCycles: Int = 0
    private let resourceGovernor: ResourceGovernor

    /// Hook into `DaemonServer.broadcast` so state transitions push live
    /// updates to subscribed clients. Set by `DaemonServer.start()`.
    var broadcastHandler: ((DaemonNotification) -> Void)?

    /// Thread-safe mirror of the host's current state. Read by the IPC
    /// server's per-connection threads to answer read-only RPCs (`status`,
    /// `listTasks`, `taskDetail`, `ping`) WITHOUT bouncing into MainActor.
    /// See `DaemonStateMirror.swift` for the rationale — short version: the
    /// daemon's MainActor is also where every autonomous task runs, so a
    /// status poll that semaphore-bridges to MainActor sits behind the
    /// active LLM streams. The mirror eliminates that contention.
    ///
    /// `nonisolated` because the per-conn IPC threads need to read this
    /// property without an actor hop. The mirror itself is `@unchecked
    /// Sendable` and serializes all access through its own NSLock; the
    /// `let` reference is safe to publish across actors.
    nonisolated let stateMirror: DaemonStateMirror

    /// Persistence file shared across daemon restarts. Atomically rewritten
    /// on every state change.
    private let statePersistence: DaemonStatePersistence

    /// Per-task concurrency cap. The MacBook can only sustain so many
    /// concurrent agent loops without thrashing.
    private let maxConcurrentTasks = 3

    /// Read-only workspace bridge shared across every task this daemon
    /// runs. Created once at boot; tasks register a
    /// `DaemonReadOnlyFilesProvider` against it. See the bridge file for
    /// the safety model — short version: workspace path containment +
    /// `O_NOFOLLOW` + Credentials deny, no write tools surfaced.
    let workspaceBridge: DaemonWorkspaceBridge

    init(
        settingsStore: BiscuitsSettingsStore? = nil,
        resourceGovernor: ResourceGovernor = ResourceGovernor()
    ) {
        self.serverStartTime = Date()
        let resolvedSettings = settingsStore ?? BiscuitsSettingsStore()
        self.settingsStore = resolvedSettings
        self.oauthManager = OAuthManager()
        self.oauthManager.settingsStore = resolvedSettings

        // Agent database is shared with the GUI process via SQLite WAL.
        // SQLite tolerates multiple writers as long as we don't hold long
        // transactions, which `AgentEventStore` doesn't.
        let db: AgentDatabase?
        let events: AgentEventStore?
        do {
            db = try AgentDatabase()
            events = AgentEventStore(database: db!)
        } catch {
            BiscuitsLog.storage.error("Daemon failed to open agent DB: \(error.localizedDescription)")
            db = nil; events = nil
        }
        self.agentDatabase = db
        self.eventStore = events

        self.permissionMatrix = PermissionMatrix()
        let gateway = APIGateway(eventStore: events)
        gateway.configure(service: "llm", rateLimit: .llmProvider)
        gateway.configure(service: "brave_search", rateLimit: .searchAPI)
        self.apiGateway = gateway
        self.resourceGovernor = resourceGovernor

        self.statePersistence = DaemonStatePersistence()
        self.stateMirror = DaemonStateMirror(serverStartTime: serverStartTime)

        // The read-only workspace bridge is built unconditionally so the
        // tool provider can register against it; if the workspace isn't
        // configured yet (first boot before the GUI's setup wizard
        // completes), every tool call returns a clear `workspaceUnavailable`
        // error. The agent sees one explicit failure rather than a confusing
        // "tool not found" — much easier for the model to reason about.
        self.workspaceBridge = DaemonWorkspaceBridge()

        // Hydrate any tasks the previous daemon left running before crash/restart.
        rehydrate()
        // Publish the post-rehydrate state so any subscriber that queries via
        // the mirror immediately after init gets the right view.
        republishMirror()
    }

    // MARK: - Public surface (called from DaemonServer)

    /// Submit a new task. Returns the assigned task id (matches the payload's).
    /// Throws `DaemonError.taskCapacityExceeded` if the active set is full.
    func submit(_ payload: SubmitTaskPayload) async throws -> UUID {
        let activeCount = runningTasks.values.filter { $0.summary.state.isActive }.count
        if activeCount >= maxConcurrentTasks {
            throw DaemonError.capacity(
                "Daemon already running \(activeCount)/\(maxConcurrentTasks) tasks. Stop one before submitting another."
            )
        }

        let task = DaemonRunningTask(payload: payload, host: self)
        runningTasks[payload.taskID] = task
        taskOrder.append(payload.taskID)
        persistState()
        republishMirror()
        broadcast(.taskStateChanged(task.summary))

        // Kick the task off in the background. The host stays responsive
        // because each task owns its own Task<Void, Never>.
        task.start()

        return payload.taskID
    }

    /// Stop a single task by id. Returns false if the id is unknown.
    @discardableResult
    func stop(taskID: UUID) -> Bool {
        guard let task = runningTasks[taskID] else { return false }
        task.cancel()
        runningTasks.removeValue(forKey: taskID)
        terminalHistory[taskID] = task
        evictTerminalHistoryIfNeeded()
        persistState()
        republishMirror()
        broadcast(.taskStateChanged(task.summary))
        return true
    }

    /// Stop every active task. Used by the menu bar's red emergency button.
    func stopAll() {
        for (_, task) in runningTasks {
            task.cancel()
            terminalHistory[task.id] = task
        }
        runningTasks.removeAll()
        evictTerminalHistoryIfNeeded()
        persistState()
        republishMirror()
        broadcast(.daemonStateChanged(snapshotStatus()))
    }

    /// Pause every active task. Called by `SleepWakeMonitor` when macOS goes
    /// to sleep. Tasks resume on wake.
    func pauseAll() {
        guard !isPaused else { return }
        isPaused = true
        for (_, task) in runningTasks {
            task.pause()
        }
        republishMirror()
        broadcast(.daemonStateChanged(snapshotStatus()))
    }

    /// Resume every paused task. Called on wake.
    func resumeAll() {
        guard isPaused else { return }
        isPaused = false
        sleepWakeCycles += 1
        for (_, task) in runningTasks {
            task.resume()
        }
        republishMirror()
        broadcast(.daemonStateChanged(snapshotStatus()))
    }

    /// Insertion-ordered task list (active first, then recently terminal).
    func listTaskSummaries() -> [DaemonTaskSummary] {
        var seen = Set<UUID>()
        var out: [DaemonTaskSummary] = []
        for id in taskOrder {
            if let task = runningTasks[id] {
                out.append(task.summary)
                seen.insert(id)
            }
        }
        // Append recently-terminal tasks that aren't in the active set.
        for (id, task) in terminalHistory where !seen.contains(id) {
            out.append(task.summary)
        }
        return out
    }

    /// Detailed view of one task. Looks at both running and terminal history.
    func detail(taskID: UUID) -> DaemonTaskDetail? {
        let task = runningTasks[taskID] ?? terminalHistory[taskID]
        return task?.makeDetail()
    }

    /// Status snapshot for the `status` RPC. Includes resource governor data.
    func snapshotStatus() -> DaemonStatus {
        let summaries = listTaskSummaries()
        let active = summaries.filter { $0.state.isActive }.count
        let completed = summaries.filter { $0.state == .completed }.count
        let failed = summaries.filter { $0.state == .failed || $0.state == .cancelled }.count
        let snap = resourceGovernor.snapshot()
        return DaemonStatus(
            isRunning: true,
            pid: ProcessInfo.processInfo.processIdentifier,
            startedAt: serverStartTime,
            uptimeSeconds: Date().timeIntervalSince(serverStartTime),
            activeTaskCount: active,
            completedTaskCount: completed,
            failedTaskCount: failed,
            cpuPercent: snap.cpuPercent,
            memoryMB: snap.memoryMB,
            isPaused: isPaused,
            sleepWakeCycles: sleepWakeCycles
        )
    }

    /// Pass-through accessor used by `DaemonServer.snapshotStatus`.
    func resourceSnapshot() -> ResourceGovernor.Snapshot {
        resourceGovernor.snapshot()
    }

    // MARK: - Called by DaemonRunningTask

    /// Bubble a state transition up to `DaemonServer` so it can broadcast.
    func taskDidChange(_ task: DaemonRunningTask) {
        runningTasks[task.id] = task   // re-publish observers
        persistState()
        // Patch the mirror with this single task so the IPC server's read
        // RPCs see the new state immediately. This is the hot path under
        // streaming model deltas — each token chunk transitions through
        // `applyLoopState` -> `taskDidChange` -> here. Mirror writes are
        // O(1) under the lock.
        stateMirror.upsertTask(summary: task.summary, detail: task.makeDetail())
        stateMirror.updateStatus(snapshotStatus())
        broadcast(.taskStateChanged(task.summary))
    }

    func taskDidComplete(_ task: DaemonRunningTask, summary: String?) {
        runningTasks.removeValue(forKey: task.id)
        terminalHistory[task.id] = task
        evictTerminalHistoryIfNeeded()
        persistState()
        republishMirror()
        broadcast(.taskStateChanged(task.summary))
        broadcast(.taskCompleted(taskID: task.id, summary: summary))
    }

    func taskDidFail(_ task: DaemonRunningTask, error: String) {
        runningTasks.removeValue(forKey: task.id)
        terminalHistory[task.id] = task
        evictTerminalHistoryIfNeeded()
        persistState()
        republishMirror()
        broadcast(.taskStateChanged(task.summary))
        broadcast(.taskFailed(taskID: task.id, error: error))
    }

    /// Move a cancelled task from `runningTasks` to `terminalHistory`.
    /// Mirrors `taskDidComplete`/`taskDidFail` so watchdog-cancelled tasks
    /// don't leak as permanent zombies in the running set.
    func taskDidCancel(_ task: DaemonRunningTask) {
        runningTasks.removeValue(forKey: task.id)
        terminalHistory[task.id] = task
        evictTerminalHistoryIfNeeded()
        persistState()
        republishMirror()
        broadcast(.taskStateChanged(task.summary))
    }

    func taskDidLog(_ task: DaemonRunningTask, line: String) {
        broadcast(.taskLogLine(taskID: task.id, line: line, timestamp: Date()))
    }

    // MARK: - Internal helpers

    private func broadcast(_ note: DaemonNotification) {
        broadcastHandler?(note)
    }

    /// Rebuild the entire `DaemonStateMirror` from the live host state.
    /// Called after any mutation that may have changed multiple tasks at
    /// once (`submit`, `stopAll`, `pauseAll`, `resumeAll`, terminal-history
    /// eviction). The hot path is `taskDidChange` which uses the cheaper
    /// `upsertTask` path; this is the heavy refresh.
    private func republishMirror() {
        let summaries = listTaskSummaries()
        var details: [UUID: DaemonTaskDetail] = [:]
        for (id, task) in runningTasks { details[id] = task.makeDetail() }
        for (id, task) in terminalHistory { details[id] = task.makeDetail() }
        stateMirror.replaceTasks(summaries: summaries, details: details)
        stateMirror.updateStatus(snapshotStatus())
    }

    private func evictTerminalHistoryIfNeeded() {
        guard terminalHistory.count > terminalHistoryCap else { return }
        // Drop the oldest by updatedAt.
        let sorted = terminalHistory.sorted { $0.value.summary.updatedAt < $1.value.summary.updatedAt }
        let excess = terminalHistory.count - terminalHistoryCap
        for (id, _) in sorted.prefix(excess) {
            terminalHistory.removeValue(forKey: id)
        }
    }

    /// Write the current state to disk. Best-effort: a failed write logs but
    /// doesn't crash the daemon.
    private func persistState() {
        // Dictionary.Values is not Concatenatable — copy each side into an
        // Array first, then merge. The combined slice feeds the persistence
        // snapshot exactly the same set of descriptors as before.
        var allTasks: [DaemonRunningTask] = []
        allTasks.append(contentsOf: runningTasks.values)
        allTasks.append(contentsOf: terminalHistory.values)
        let snapshot = DaemonStateSnapshot(
            tasks: allTasks.map { $0.persistedDescriptor },
            updatedAt: Date()
        )
        statePersistence.save(snapshot)
    }

    /// Load any tasks the previous daemon process left in flight, mark them
    /// as `paused`, and queue them for re-execution.
    private func rehydrate() {
        guard let snapshot = statePersistence.load() else { return }
        for descriptor in snapshot.tasks {
            // Skip terminal tasks — they don't need to be re-run.
            if descriptor.state == .completed || descriptor.state == .failed || descriptor.state == .cancelled {
                let task = DaemonRunningTask.fromDescriptor(descriptor, host: self)
                terminalHistory[descriptor.id] = task
                continue
            }
            // Re-run any active task. The autonomous loop's own
            // `AutonomousStatePersistence` snapshot drives the resume.
            let task = DaemonRunningTask.fromDescriptor(descriptor, host: self)
            runningTasks[descriptor.id] = task
            taskOrder.append(descriptor.id)
            BiscuitsLog.assistant.info("Daemon rehydrating task \(descriptor.id.uuidString) (\(descriptor.title, privacy: .public))")
            task.start()
        }
    }
}

// MARK: - DaemonRunningTask

/// One in-process autonomous task running inside the daemon. Owns its own
/// `AssistantService` + `AutonomousAgentLoop` so concurrent tasks don't share
/// state. Cancellation flips the state to `.cancelled`; failure to `.failed`;
/// success to `.completed`. Every transition calls back into the host so the
/// menu bar updates in real time.
@MainActor
final class DaemonRunningTask {
    let id: UUID
    let payload: SubmitTaskPayload
    private weak var host: DaemonTaskHost?
    private var executionTask: Task<Void, Never>?

    private(set) var state: DaemonTaskState
    private(set) var stepsCompleted: Int = 0
    private(set) var stepsTotal: Int
    private(set) var errorCount: Int = 0
    private(set) var lastUpdate: Date = Date()
    private(set) var lastError: String?
    private(set) var logLines: [DaemonTaskLogLine] = []
    private let logCap = 200

    private let createdAt: Date

    // Loop state — built lazily inside execute() so cancellation before start
    // doesn't pay the cost of constructing them.
    private var assistantService: AssistantService?
    private var autonomousLoop: AutonomousAgentLoop?
    private var conversation: Conversation?

    init(payload: SubmitTaskPayload, host: DaemonTaskHost) {
        self.id = payload.taskID
        self.payload = payload
        self.host = host
        self.state = .queued
        self.stepsTotal = payload.goals.count
        self.createdAt = Date()
    }

    /// Public summary view (the wire format `DaemonTaskSummary`).
    var summary: DaemonTaskSummary {
        DaemonTaskSummary(
            id: id,
            title: payload.title,
            state: state,
            conversationID: payload.conversationID,
            conversationTitle: payload.conversationTitle,
            createdAt: createdAt,
            updatedAt: lastUpdate,
            progress: stepsTotal > 0 ? Double(stepsCompleted) / Double(stepsTotal) : -1,
            stepsCompleted: stepsCompleted,
            stepsTotal: stepsTotal,
            errorCount: errorCount
        )
    }

    func makeDetail() -> DaemonTaskDetail {
        DaemonTaskDetail(
            summary: summary,
            originalRequest: payload.originalRequest,
            goals: payload.goals,
            recentLogLines: logLines,
            lastErrorMessage: lastError
        )
    }

    /// Persisted descriptor used to reconstruct this task across daemon restarts.
    var persistedDescriptor: DaemonStateSnapshot.PersistedTask {
        DaemonStateSnapshot.PersistedTask(
            id: id,
            title: payload.title,
            originalRequest: payload.originalRequest,
            goals: payload.goals,
            conversationID: payload.conversationID,
            conversationTitle: payload.conversationTitle,
            state: state,
            stepsCompleted: stepsCompleted,
            stepsTotal: stepsTotal,
            errorCount: errorCount,
            createdAt: createdAt,
            updatedAt: lastUpdate,
            lastError: lastError,
            maxRuntimeSeconds: payload.maxRuntimeSeconds,
            retryUntilSuccess: payload.retryUntilSuccess
        )
    }

    static func fromDescriptor(_ d: DaemonStateSnapshot.PersistedTask, host: DaemonTaskHost) -> DaemonRunningTask {
        let payload = SubmitTaskPayload(
            taskID: d.id,
            title: d.title,
            originalRequest: d.originalRequest,
            goals: d.goals,
            conversationID: d.conversationID,
            conversationTitle: d.conversationTitle,
            maxRuntimeSeconds: d.maxRuntimeSeconds,
            retryUntilSuccess: d.retryUntilSuccess
        )
        let task = DaemonRunningTask(payload: payload, host: host)
        task.state = d.state
        task.stepsCompleted = d.stepsCompleted
        task.stepsTotal = d.stepsTotal
        task.errorCount = d.errorCount
        task.lastUpdate = d.updatedAt
        task.lastError = d.lastError
        return task
    }

    // MARK: - Execution

    func start() {
        guard executionTask == nil else { return }
        let captured = self
        executionTask = Task { @MainActor [weak host] in
            await captured.execute()
            _ = host  // keep host alive across the await
        }
    }

    func cancel() {
        executionTask?.cancel()
        autonomousLoop?.cancel()
        state = .cancelled
        lastUpdate = Date()
        // Move from runningTasks to terminalHistory so the task doesn't
        // leak as a permanent zombie. Mirrors taskDidComplete/taskDidFail.
        host?.taskDidCancel(self)
    }

    func pause() {
        autonomousLoop?.pause()
        if state == .running { state = .paused }
        lastUpdate = Date()
        host?.taskDidChange(self)
    }

    func resume() {
        guard state == .paused else { return }
        // Pump the loop back into life on a fresh Task. The autonomous loop's
        // own resume path picks up at the right step.
        let captured = self
        Task { @MainActor in
            await captured.executeResume()
        }
    }

    private func execute() async {
        guard let host else { return }

        log("Task \(id.uuidString) starting: \(payload.title)")
        state = .planning
        lastUpdate = Date()
        host.taskDidChange(self)

        // Sanity check: settings must be configured.
        if !host.settingsStore.settings.isModelConfigured {
            failWith(error: "No model is configured in settings.json. Open Biscuits, complete setup, then resubmit.")
            return
        }

        // Build per-task assistant service. Daemon mode keeps the tool
        // router intentionally narrow — no shell, no write/delete/move,
        // no code execution. The set we surface here is:
        //
        //   * `web_search`            — query the web (out-of-process,
        //                               sandboxed by the search API gateway).
        //   * `files_list`            — workspace inventory (read-only).
        //   * `files_read`            — workspace content (read-only,
        //                               64 KB per-call cap).
        //   * `files_search`          — workspace text/name search
        //                               (read-only, 50 result cap).
        //   * `files_info`            — workspace metadata (read-only).
        //
        // The four `files_*` tools are backed by `DaemonWorkspaceBridge`
        // which inherits the same containment + symlink + Credentials-
        // deny posture the GUI process uses. See the bridge file's header
        // for the full safety model. This enables the daemon to do real
        // research-style autonomous work over the user's workspace
        // (summarize notes, find decisions, answer "what did I write
        // about X") without ever reaching for a write tool.
        let toolRouter = AssistantToolRouter(settingsStore: host.settingsStore)
        toolRouter.permissionMatrix = host.permissionMatrix
        toolRouter.eventStore = host.eventStore
        toolRouter.register(WebSearchTool(gateway: host.apiGateway))
        toolRouter.register(DaemonReadOnlyFilesProvider(bridge: host.workspaceBridge))

        let service = AssistantService(
            settingsStore: host.settingsStore,
            toolRouter: toolRouter,
            session: .shared,
            oauthManager: host.oauthManager
        )
        service.apiGateway = host.apiGateway
        service.eventStore = host.eventStore
        self.assistantService = service

        let critique = SelfCritiqueService(settingsStore: host.settingsStore)
        // Daemon-side runs get their own private goal stack — they're
        // isolated from the GUI's instance and don't expose `goal_*` tools
        // to the model (the daemon doesn't register a GoalStackProvider).
        // The loop's mirroring still runs so the in-memory tree stays
        // consistent and the snapshot round-trips for resume.
        let daemonGoalStack = GoalStack()
        let loop = AutonomousAgentLoop(
            assistantService: service,
            settingsStore: host.settingsStore,
            critiqueService: critique,
            goalStack: daemonGoalStack
        )
        self.autonomousLoop = loop

        // Load (or create) the conversation. The daemon shares the file store
        // with the GUI so the same conversation row gets updated.
        var conv: Conversation
        if let loaded = await ConversationStore.shared.load(id: payload.conversationID) {
            conv = loaded
        } else {
            conv = Conversation(
                id: payload.conversationID,
                title: payload.conversationTitle,
                messages: []
            )
        }

        // Run the autonomous loop. The loop itself transitions through
        // .planning / .executing / .reviewing states; we mirror those into
        // our own DaemonTaskState via a Combine subscription.
        let cancellable = loop.$state.sink { [weak self] loopState in
            self?.applyLoopState(loopState)
        }
        defer { cancellable.cancel() }

        state = .running
        lastUpdate = Date()
        host.taskDidChange(self)

        // Enforce max runtime via a watchdog Task that calls cancel() when fired.
        var watchdog: Task<Void, Never>?
        if payload.maxRuntimeSeconds > 0 {
            let limit = payload.maxRuntimeSeconds
            watchdog = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
                if Task.isCancelled { return }
                guard let self else { return }
                self.log("Task hit maxRuntime cap of \(Int(limit))s — cancelling.")
                self.cancel()
            }
        }
        defer { watchdog?.cancel() }

        // Run the loop on the goals from the payload. If goals is empty,
        // start() falls back to the planner via startFromUserInput().
        if payload.goals.isEmpty {
            _ = await loop.startFromUserInput(text: payload.originalRequest, conversation: &conv)
        } else {
            await loop.start(
                goals: payload.goals,
                overallGoal: payload.title,
                originalRequest: payload.originalRequest,
                conversation: &conv
            )
        }

        // Save the conversation back so the GUI sees the new messages on
        // next launch.
        do {
            try await ConversationStore.shared.save(conv)
        } catch {
            log("Save failed: \(error.localizedDescription)")
        }

        // If the watchdog (or any external caller) already flipped our state
        // to `.cancelled` while `loop.start(...)` was suspended, respect that
        // decision instead of overwriting it with `.completed` via the
        // `default` branch below. Without this short-circuit, a task that
        // hit its `maxRuntime` cap would be logged as "Task hit maxRuntime —
        // cancelling" and then immediately reported as a successful
        // completion to downstream listeners, because the loop's own
        // `state` typically resolved to `.idle` (which maps to the
        // `default` → `.completed` branch).
        if state == .cancelled {
            host.taskDidChange(self)
            return
        }

        // Decide terminal state based on the loop's final state.
        switch loop.state {
        case .completed:
            stepsCompleted = stepsTotal
            state = .completed
            log("Task completed.")
            host.taskDidComplete(self, summary: conv.messages.last(where: { $0.role == .assistant })?.text)
        case .failed(let reason):
            state = .failed
            lastError = reason
            log("Task failed: \(reason)")
            host.taskDidFail(self, error: reason)
        case .paused:
            // Loop paused but not cancelled — daemon will resume it later.
            state = .paused
            host.taskDidChange(self)
        default:
            // .idle reached after natural completion → treat as success.
            state = .completed
            host.taskDidComplete(self, summary: nil)
        }
    }

    /// Resume after a sleep/wake or explicit pause+resume cycle. Re-runs
    /// `loop.resume(conversation:)` against a freshly-loaded conversation.
    private func executeResume() async {
        guard let host, let loop = autonomousLoop else { return }
        guard var conv = await ConversationStore.shared.load(id: payload.conversationID) else {
            failWith(error: "Resume failed: conversation \(payload.conversationID) is no longer on disk")
            return
        }

        state = .running
        lastUpdate = Date()
        host.taskDidChange(self)

        await loop.resume(conversation: &conv)

        try? await ConversationStore.shared.save(conv)

        switch loop.state {
        case .completed:
            stepsCompleted = stepsTotal
            state = .completed
            host.taskDidComplete(self, summary: conv.messages.last(where: { $0.role == .assistant })?.text)
        case .failed(let reason):
            state = .failed
            lastError = reason
            host.taskDidFail(self, error: reason)
        case .paused:
            state = .paused
            host.taskDidChange(self)
        default:
            state = .completed
            host.taskDidComplete(self, summary: nil)
        }
    }

    private func applyLoopState(_ loopState: AutonomousAgentLoop.LoopState) {
        switch loopState {
        case .planning:
            state = .planning
        case .executing(let idx, let total):
            state = .running
            stepsCompleted = idx
            stepsTotal = max(stepsTotal, total)
        case .reviewing:
            state = .running
        case .paused:
            state = .paused
        case .completed:
            state = .completed
        case .failed(let reason):
            state = .failed
            lastError = reason
        case .idle, .awaitingContinueApproval, .awaitingBudgetApproval:
            break
        }
        lastUpdate = Date()
        host?.taskDidChange(self)
    }

    private func failWith(error: String) {
        lastError = error
        errorCount += 1
        state = .failed
        lastUpdate = Date()
        log("Failure: \(error)")
        host?.taskDidFail(self, error: error)
    }

    private func log(_ message: String) {
        logLines.append(DaemonTaskLogLine(timestamp: Date(), line: message))
        if logLines.count > logCap {
            logLines.removeFirst(logLines.count - logCap)
        }
        BiscuitsLog.assistant.info("[task \(self.id.uuidString, privacy: .public)] \(message, privacy: .public)")
        host?.taskDidLog(self, line: message)
    }
}

// MARK: - DaemonTaskState helpers

extension DaemonTaskState {
    /// True for any non-terminal state.
    var isActive: Bool {
        switch self {
        case .queued, .planning, .running, .paused: return true
        case .completed, .failed, .cancelled: return false
        }
    }
}

// MARK: - DaemonStatePersistence

/// On-disk representation of the daemon's full task list. Atomically rewritten
/// on every state change.
struct DaemonStateSnapshot: Codable {
    var tasks: [PersistedTask]
    var updatedAt: Date

    struct PersistedTask: Codable {
        let id: UUID
        let title: String
        let originalRequest: String
        let goals: [String]
        let conversationID: UUID
        let conversationTitle: String
        var state: DaemonTaskState
        var stepsCompleted: Int
        var stepsTotal: Int
        var errorCount: Int
        let createdAt: Date
        var updatedAt: Date
        var lastError: String?
        let maxRuntimeSeconds: TimeInterval
        let retryUntilSuccess: Bool
    }
}

final class DaemonStatePersistence {
    private let fileURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init() {
        self.fileURL = URL(fileURLWithPath: DaemonProtocolConstants.statePath)
        self.encoder = BiscuitsStorage.makeEncoder(prettyPrinted: true)
        self.decoder = BiscuitsStorage.makeDecoder()
    }

    func load() -> DaemonStateSnapshot? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        do {
            let data = try Data(contentsOf: fileURL)
            return try decoder.decode(DaemonStateSnapshot.self, from: data)
        } catch {
            BiscuitsLog.storage.error("DaemonStatePersistence.load failed: \(error.localizedDescription) — deleting corrupt file")
            try? FileManager.default.removeItem(at: fileURL)
            return nil
        }
    }

    func save(_ snapshot: DaemonStateSnapshot) {
        do {
            let data = try encoder.encode(snapshot)
            // TOCTOU guard (matches fixes #91/#103/#104/#110/#111/#112): narrow
            // daemon state birth mode to 0600. Snapshots hold the full task
            // payload (user prompt + partial results) for every running daemon
            // task — same exposure class as AssistantModels and
            // AutonomousStatePersistence.
            //
            // Process-global umask serialisation via UmaskGuard so concurrent
            // atomic-write callers cannot overlap masks — see UnixSocketTransport.
            try UmaskGuard.withTight {
                try data.write(to: fileURL, options: [.atomic])
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            }
        } catch {
            BiscuitsLog.storage.error("DaemonStatePersistence.save failed: \(error.localizedDescription)")
        }
    }
}
