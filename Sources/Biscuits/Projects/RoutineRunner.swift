// RoutineRunner.swift — Glue between the Projects/Routines/Schedules feature
// and the existing AssistantService. Owns the run lifecycle (status
// transitions, task-history records, approval gating, notifications) and
// delegates the actual model + tool dispatch to AssistantService.
// Location: Sources/Biscuits/Projects/
//
// One runner instance per app. It serializes runs (one routine at a time)
// because the underlying AssistantService is stateful — running two
// concurrent agent loops against the same chat surface would race on
// `streamingText`, `currentActivity`, and the tool router. Manual "Run
// now" requests during an active run are queued in arrival order.
//
// Threading: `@MainActor` so the runner can mutate the published stores
// directly. Long-running model calls happen inside detached tasks that
// hop back to this actor on every store update.

import Foundation
import Combine
import UserNotifications
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Execution policy protocol

/// What the AssistantToolRouter consults on every dispatch when a routine
/// run is in flight. The runner installs a policy on the router for the
/// duration of the run, then clears it.
@MainActor
protocol RoutineExecutionPolicy: AnyObject {
    /// Decide whether to allow the tool call. Awaiting the user's
    /// approval through the inbox happens here.
    func evaluate(call: ToolCall, router: AssistantToolRouter) async -> RoutineExecutionDecision
}

enum RoutineExecutionDecision {
    case allow
    /// Tool denied; the LLM sees an error result and decides what to do.
    case deny(reason: String)
    /// Run cancelled entirely; the runner should stop after this dispatch.
    case cancelRun(reason: String)
}

// MARK: - RoutineRunner

@MainActor
final class RoutineRunner: ObservableObject {
    /// True while a run is in flight. UI uses this to disable "Run now"
    /// buttons across the app — only one routine runs at a time.
    @Published private(set) var isRunning: Bool = false
    /// ID of the in-flight `RoutineRun`, if any.
    @Published private(set) var activeRunID: UUID?
    /// User-visible string describing what the runner is doing right now.
    /// Empty when idle.
    @Published private(set) var statusText: String = ""

    private let projectStore: ProjectStore
    private let routineStore: RoutineStore
    private let runStore: RoutineRunStore
    private let scheduler: RoutineScheduler
    private let approvalInbox: ApprovalInbox
    /// Per-project context store. Read on every routine launch; the combined
    /// brain + handoff content is prepended so the agent always sees
    /// conventions, current state, and next steps before it starts the work.
    private let brainStore: ProjectBrainStore
    private let assistantService: AssistantService
    private let toolRouter: AssistantToolRouter
    private let conversationStore: ConversationStore
    private weak var costGovernor: CostGovernor?
    private let workspace: () -> WorkspaceHandle?

    /// Pending manual / scheduled runs the runner hasn't started yet. Drained
    /// FIFO; one in flight at a time.
    private var queue: [QueuedJob] = []
    /// Single executor task — held so a cancellation request can find it.
    private var executorTask: Task<Void, Never>?
    /// Cancellation flag set by the user when they tap "Cancel run." The
    /// policy reads it on every dispatch and short-circuits the run.
    private var cancellationRequested: Bool = false
    /// The run currently executing — used by the policy to attach approval
    /// requests to the right run record.
    private var activeRun: RoutineRun?
    private var activeRoutine: Routine?
    private var activeProject: Project?

    init(
        projectStore: ProjectStore,
        routineStore: RoutineStore,
        runStore: RoutineRunStore,
        scheduler: RoutineScheduler,
        approvalInbox: ApprovalInbox,
        brainStore: ProjectBrainStore,
        assistantService: AssistantService,
        toolRouter: AssistantToolRouter,
        costGovernor: CostGovernor? = nil,
        conversationStore: ConversationStore = .shared,
        workspace: @escaping () -> WorkspaceHandle?
    ) {
        self.projectStore = projectStore
        self.routineStore = routineStore
        self.runStore = runStore
        self.scheduler = scheduler
        self.approvalInbox = approvalInbox
        self.brainStore = brainStore
        self.assistantService = assistantService
        self.toolRouter = toolRouter
        self.costGovernor = costGovernor
        self.conversationStore = conversationStore
        self.workspace = workspace
    }

    // MARK: - Public API

    /// Run a routine immediately (user clicked "Run now"). Returns the
    /// freshly-created run record so the UI can show "Queued" status.
    /// `nil` is returned only when the project / routine no longer exists
    /// or the workspace is unbound.
    @discardableResult
    func runNow(routineID: UUID) -> RoutineRun? {
        guard let routine = routineStore.routine(id: routineID) else { return nil }
        guard let run = runStore.enqueue(
            routineID: routine.id,
            projectID: routine.projectID,
            trigger: .manual
        ) else { return nil }
        queue.append(QueuedJob(run: run, scheduleID: nil))
        kick()
        return run
    }

    /// Run a routine because a schedule fired. Same shape as `runNow`,
    /// but tags the run record with the schedule ID so the audit log and
    /// the inbox row can show "Schedule" instead of "Manual."
    func runFromSchedule(_ schedule: RoutineSchedule) {
        guard let routine = routineStore.routine(id: schedule.routineID) else {
            BiscuitsLog.autonomous.warning("RoutineRunner: schedule \(schedule.id.uuidString, privacy: .public) references missing routine \(schedule.routineID.uuidString, privacy: .public)")
            scheduler.recordFire(scheduleID: schedule.id, status: .failed)
            return
        }
        guard let run = runStore.enqueue(
            routineID: routine.id,
            projectID: routine.projectID,
            trigger: .schedule(id: schedule.id)
        ) else {
            // Bug fix (2026-05-02 review): if enqueue fails (e.g. workspace
            // unbound) we must clear the scheduler's `inFlight` flag for this
            // schedule, otherwise it sticks forever and the schedule never
            // fires again — `RoutineScheduler.tick()` skips any schedule in
            // `inFlight`, and only `recordFire` clears it.
            scheduler.recordFire(scheduleID: schedule.id, status: .failed)
            return
        }
        queue.append(QueuedJob(run: run, scheduleID: schedule.id))
        kick()
    }

    /// Cancel the currently in-flight run. The policy short-circuits on
    /// the next dispatch, the run is marked `.cancelled`, and the queue
    /// continues with the next pending job.
    func cancelActiveRun() {
        guard activeRunID != nil else { return }
        cancellationRequested = true
        statusText = "Cancelling…"
        executorTask?.cancel()
        assistantService.cancel()
    }

    /// Skip a queued run that hasn't started yet.
    func cancelPending(runID: UUID) {
        queue.removeAll(where: { $0.run.id == runID })
        runStore.transition(runID, to: .cancelled, message: "Cancelled before start")
    }

    // MARK: - Queue + executor

    private func kick() {
        guard !isRunning, !queue.isEmpty else { return }
        let next = queue.removeFirst()
        // Set `isRunning` synchronously BEFORE scheduling the Task so
        // that a second `kick()` in the same MainActor tick (e.g. when
        // RoutineScheduler.tick fires two due schedules) sees the guard
        // and bails out. Previously this was set inside `executeJob`,
        // which ran asynchronously — both tasks would pass the guard.
        isRunning = true
        executorTask = Task { [weak self] in
            await self?.executeJob(next)
        }
    }

    private func executeJob(_ job: QueuedJob) async {
        guard let routine = routineStore.routine(id: job.run.routineID),
              let project = projectStore.projects.first(where: { $0.id == routine.projectID }) else {
            runStore.transition(job.run.id, to: .failed, message: "Routine or project missing")
            postSummary(run: job.run, routine: nil, project: nil, success: false, summary: "Routine or project missing")
            // Drain queue so subsequent jobs aren't stranded.
            isRunning = false
            if !queue.isEmpty { kick() }
            return
        }

        // `isRunning` is already true — set synchronously in `kick()`.
        activeRunID = job.run.id
        activeRoutine = routine
        activeProject = project
        cancellationRequested = false
        statusText = "Running '\(routine.title)'…"

        // Install the execution policy so the router gates risky tool
        // calls through the approval inbox while this run is in flight.
        toolRouter.routineExecutionPolicy = self

        // Build the conversation that holds the run's transcript. New
        // conversation per run so the chat sidebar shows them as discrete
        // entries.
        var conversation = Conversation(title: "Routine: \(routine.title)", projectID: project.id)
        var run = job.run
        run.conversationID = conversation.id
        run.workflowSnapshot = workflowSteps(for: routine)
        runStore.transition(run.id, to: .running, message: "Started '\(routine.title)'")
        if var started = runStore.run(id: run.id) {
            started.conversationID = conversation.id
            started.workflowSnapshot = run.workflowSnapshot
            _ = runStore.update(started)
        }
        activeRun = runStore.run(id: run.id) ?? run

        // System prompt is the routine prompt + a small project-context
        // header so the agent knows what it's working on. Provenance is
        // `.toolResult` — NOT `.userChat` — so any prompt-injection inside
        // the routine prompt cannot reach `credentials_*`. The user authored
        // the routine prompt, but routines run unattended; treating the
        // routine body as if a user typed it right now would defeat the
        // credentials gate.
        let userPrompt = buildPrompt(routine: routine, project: project)
        var success = false
        var summary = ""
        let costBefore = costGovernor?.costForConversation(conversation.id) ?? 0

        do {
            try await assistantService.send(
                userText: userPrompt,
                conversation: &conversation,
                provenance: .toolResult
            )
            // Persist the conversation so the user can browse the run's
            // transcript later from the sidebar.
            try? await conversationStore.save(conversation)

            // Look at the final assistant message for the summary text.
            let lastAssistant = conversation.messages.last(where: { $0.role == .assistant })
            summary = lastAssistant?.text ?? ""
            success = !cancellationRequested
                && !conversation.messages.suffix(5).contains(where: {
                    $0.role == .tool && ($0.toolResult?.isError ?? false)
                })
        } catch is CancellationError {
            summary = "Run cancelled."
            success = false
        } catch {
            summary = "Run failed: \(error.localizedDescription)"
            success = false
        }
        let costAfter = costGovernor?.costForConversation(conversation.id) ?? costBefore
        let actualCost = max(0, costAfter - costBefore)

        // Final status transition.
        let terminalStatus: RoutineRunStatus
        if cancellationRequested {
            terminalStatus = .cancelled
        } else if success {
            terminalStatus = .completed
        } else {
            terminalStatus = .failed
        }

        // Cap the summary so the run record stays a manageable size.
        let trimmedSummary = String(summary.prefix(4096))
        if var updated = runStore.run(id: run.id) {
            updated.summary = trimmedSummary
            updated.completedAt = Date()
            updated.status = terminalStatus
            updated.actualCostUSD = actualCost
            updated.events.append(RoutineRunEvent(
                kind: .info,
                message: "Run finished: \(terminalStatus.displayLabel)"
            ))
            if actualCost > 0 {
                updated.events.append(RoutineRunEvent(
                    kind: .info,
                    message: String(format: "Model cost recorded: $%.4f", actualCost)
                ))
            }
            if let trigger = routine.workflowCostTrigger,
               trigger.maxUSD > 0,
               actualCost > trigger.maxUSD {
                updated.events.append(RoutineRunEvent(
                    kind: trigger.action == .flagRun ? .error : .info,
                    message: String(
                        format: "Cost trigger crossed: $%.4f spent against $%.4f limit",
                        actualCost,
                        trigger.maxUSD
                    )
                ))
            }
            _ = runStore.update(updated)
        }

        // Update the routine's cached fields.
        routineStore.updateLastRun(routineID: routine.id, at: Date(), status: terminalStatus)

        // Notify the schedule (if scheduled) so its lastRunStatus is in
        // sync and its in-flight flag is cleared.
        if let scheduleID = job.scheduleID {
            scheduler.recordFire(scheduleID: scheduleID, status: terminalStatus)
        }

        // Output destinations — best-effort; failure here doesn't fail the
        // run.
        await applyOutputDestinations(routine: routine, summary: trimmedSummary, status: terminalStatus)

        // Fire the completion notification when configured.
        postSummary(run: run, routine: routine, project: project, success: success, summary: trimmedSummary)

        // Tear down the run scope.
        toolRouter.routineExecutionPolicy = nil
        activeRun = nil
        activeRoutine = nil
        activeProject = nil
        activeRunID = nil
        isRunning = false
        statusText = ""

        // Drain the next queued job, if any.
        if !queue.isEmpty {
            kick()
        }
    }

    // MARK: - Prompt + output

    /// Build the prompt sent to the agent for one routine run. Includes a
    /// small project-context header so the agent knows the working folder,
    /// and prepends the project's combined brain + handoff context so
    /// persistent conventions and next-step notes are loaded before the
    /// routine task starts.
    func buildPrompt(routine: Routine, project: Project) -> String {
        var parts: [String] = []
        // Project context first — when present, the agent reads the brain
        // and handoff before the routine instruction so conventions,
        // current state, and next actions inform every subsequent tool call.
        if let contextBlock = brainStore.projectContextPromptBlock(for: project.id) {
            parts.append(contextBlock)
            parts.append("")
        }
        parts.append("[Routine: \(routine.title)]")
        parts.append("[Project: \(project.name)]")
        if !project.folderPath.isEmpty {
            parts.append("[Working folder: \(project.folderPath)]")
        }
        if !project.summary.isEmpty {
            parts.append("[Project context: \(project.summary)]")
        }
        if let trigger = routine.workflowCostTrigger, trigger.maxUSD > 0 {
            parts.append(String(format: "[Cost trigger: %@ at $%.4f for this run. Prefer cheaper tools/model calls when possible and stop to summarize before extra spend if the cap is likely to be crossed.]",
                                trigger.action.displayName,
                                trigger.maxUSD))
        }
        let steps = workflowSteps(for: routine)
        if !steps.isEmpty {
            parts.append("")
            parts.append("[Strict workflow]")
            parts.append(RoutineWorkflowPlanner.conciseStepList(steps))
            parts.append("[Workflow rule: follow these steps in order unless a safety/permission rule blocks a step. Record any skipped step and why.]")
        }
        parts.append("")
        parts.append(routine.prompt)
        return parts.joined(separator: "\n")
    }

    private func workflowSteps(for routine: Routine) -> [RoutineWorkflowStep] {
        let saved = routine.sortedWorkflowSteps
        if !saved.isEmpty { return saved }
        return RoutineWorkflowPlanner.makeSteps(
            title: routine.title,
            description: routine.routineDescription,
            instructions: routine.prompt
        )
    }

    /// Append the run summary to the configured workspace file (when
    /// `outputDestinations` includes `.workspaceFile`). Best-effort: any
    /// failure logs and continues.
    private func applyOutputDestinations(routine: Routine, summary: String, status: RoutineRunStatus) async {
        guard routine.outputDestinations.contains(.workspaceFile) else { return }
        guard let workspace = workspace() else { return }
        let pathInput = routine.outputFilePath.trimmedBiscuitsValue
        let resolvedURL: URL
        if pathInput.isEmpty {
            // Fall back to the project folder when no explicit file was
            // configured; the file gets a stable per-routine name so
            // repeated runs append in one place.
            let project = projectStore.projects.first(where: { $0.id == routine.projectID })
            let folder = (project?.folderPath ?? "").trimmedBiscuitsValue
            let safeBase = sanitizedFilename("\(routine.title).md")
            let relative = folder.isEmpty
                ? "Documents/Routines/\(safeBase)"
                : "\(folder)/Routines/\(safeBase)"
            do {
                resolvedURL = try workspace.resolveSubpath(relative)
            } catch {
                BiscuitsLog.storage.warning("RoutineRunner: failed to resolve fallback output path: \(error.localizedDescription)")
                return
            }
        } else {
            do {
                resolvedURL = try workspace.resolveSubpath(pathInput)
            } catch {
                BiscuitsLog.storage.warning("RoutineRunner: invalid outputFilePath '\(pathInput, privacy: .public)': \(error.localizedDescription)")
                return
            }
        }
        let fm = FileManager.default
        let parent = resolvedURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: parent.path) {
            try? fm.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        let stamp = ISO8601DateFormatter().string(from: Date())
        let header = "## \(routine.title) — \(status.displayLabel) — \(stamp)\n\n"
        let entry = header + summary + "\n\n"
        // BUG FIX (bug-hunter): routine summaries can contain LLM output
        // derived from sensitive workspace data. Wrap both code paths
        // (append and create) in `umask 0o077` + belt-and-suspenders
        // `setAttributes 0o600` so the destination file is born / stays
        // user-only-readable. The same pattern is enforced for every
        // sensitive write in the codebase per the project guardrails "Atomic writes
        // of sensitive data".
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        // BUG FIX (2026-05-18 audit, CRITICAL #3): refuse to follow a
        // symlink at `resolvedURL`. `resolveSubpath` resolves symlinks at
        // check time, but `FileHandle(forWritingTo:)` and `Data.write(to:)`
        // both FOLLOW symlinks at open time — leaving a TOCTOU window where
        // an agent (or another process) can replace the leaf with a
        // symlink to e.g. `<root>/.biscuits/api.json` after the resolve
        // check has run. The next run's routine summary would then be
        // appended into the plaintext API key file. Defense:
        //   * pre-open lstat — refuse on S_IFLNK so an existing symlink
        //     never opens for append.
        //   * append-mode uses `open(2)` with `O_WRONLY | O_APPEND |
        //     O_NOFOLLOW | O_CLOEXEC` so a swap between lstat and open
        //     fails with ELOOP rather than chasing the link.
        //   * create-mode uses `open(2)` with `O_WRONLY | O_CREAT |
        //     O_EXCL | O_NOFOLLOW | O_CLOEXEC` so racing creation of a
        //     symlink at the leaf is refused.
        // Best-effort by design — failure to append the routine summary
        // is not fatal to the run, but we MUST NOT silently follow a
        // symlink to an arbitrary host path.
        #if canImport(Darwin)
        let path = resolvedURL.path
        // Refuse if the leaf already exists as a symlink. `lstat` does
        // not follow the link, so it sees the link itself rather than
        // its target.
        var preStat = stat()
        if lstat(path, &preStat) == 0 {
            if (preStat.st_mode & S_IFMT) == S_IFLNK {
                BiscuitsLog.storage.warning(
                    "RoutineRunner: refusing to append routine summary to symlinked path \(path, privacy: .public)"
                )
                return
            }
            // Append path. Use O_NOFOLLOW so a TOCTOU swap between the
            // lstat above and the open here is refused (ELOOP).
            let fd = open(path, O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC)
            if fd < 0 {
                let err = errno
                BiscuitsLog.storage.warning(
                    "RoutineRunner: failed to open \(path, privacy: .public) for append (errno=\(err, privacy: .public)) — skipping"
                )
                return
            }
            defer { close(fd) }
            if let data = entry.data(using: .utf8) {
                _ = data.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    var remaining = raw.count
                    var pointer = base
                    while remaining > 0 {
                        let written = Darwin.write(fd, pointer, remaining)
                        if written < 0 {
                            if errno == EINTR { continue }
                            return -1
                        }
                        if written == 0 { return -1 }
                        remaining -= written
                        pointer = pointer.advanced(by: written)
                    }
                    return raw.count
                }
            }
        } else if errno == ENOENT {
            // Create path. O_EXCL guards against a race where someone
            // else (the agent itself via another tool, e.g.) creates a
            // symlink at the leaf between this branch and our open;
            // O_NOFOLLOW guards an existing-symlink TOCTOU.
            let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            if fd < 0 {
                let err = errno
                BiscuitsLog.storage.warning(
                    "RoutineRunner: failed to create \(path, privacy: .public) (errno=\(err, privacy: .public)) — skipping"
                )
                return
            }
            defer { close(fd) }
            if let data = entry.data(using: .utf8) {
                _ = data.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    var remaining = raw.count
                    var pointer = base
                    while remaining > 0 {
                        let written = Darwin.write(fd, pointer, remaining)
                        if written < 0 {
                            if errno == EINTR { continue }
                            return -1
                        }
                        if written == 0 { return -1 }
                        remaining -= written
                        pointer = pointer.advanced(by: written)
                    }
                    return raw.count
                }
            }
        } else {
            // lstat failed for a reason other than ENOENT (e.g. EACCES).
            // Skip rather than corrupt the file.
            BiscuitsLog.storage.warning(
                "RoutineRunner: lstat failed for \(path, privacy: .public) (errno=\(errno, privacy: .public)) — skipping"
            )
            return
        }
        #else
        if fm.fileExists(atPath: resolvedURL.path) {
            if let handle = try? FileHandle(forWritingTo: resolvedURL) {
                defer { try? handle.close() }
                guard (try? handle.seekToEnd()) != nil else { return }
                if let data = entry.data(using: .utf8) {
                    try? handle.write(contentsOf: data)
                }
            }
        } else {
            try? entry.data(using: .utf8)?.write(to: resolvedURL, options: [.atomic])
        }
        #endif
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: resolvedURL.path)
    }

    private func sanitizedFilename(_ raw: String) -> String {
        let allowed = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._ ")
        let filtered = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let trimmed = String(filtered).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "routine.md" : trimmed
    }

    /// Post a macOS notification when the routine asks for one. Mirrors
    /// `TaskScheduler.sendCompletionNotification` so behaviour is
    /// consistent across the two scheduler systems.
    private func postSummary(run: RoutineRun, routine: Routine?, project: Project?, success: Bool, summary: String) {
        guard let routine, routine.outputDestinations.contains(.notification) else { return }
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = success ? "Routine completed" : "Routine failed"
        let projectLabel = project?.name ?? "Routine"
        content.body = "\(projectLabel) — \(routine.title): \(summary.prefix(200))"
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "routine-\(run.id.uuidString)",
            content: content,
            trigger: nil
        )
        Task {
            do {
                let granted = try await center.requestAuthorization(options: [.alert, .sound])
                guard granted else { return }
                try await center.add(request)
            } catch {
                BiscuitsLog.autonomous.warning("RoutineRunner: notification post failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Queued job

    private struct QueuedJob {
        let run: RoutineRun
        /// Schedule that triggered this job, if any.
        let scheduleID: UUID?
    }
}

// MARK: - RoutineExecutionPolicy conformance

extension RoutineRunner: RoutineExecutionPolicy {
    /// Decision matrix:
    ///   1. If the user has tapped Cancel run → return `.cancelRun`.
    ///   2. If the matrix has the tool at `.confirm` AND the project /
    ///      routine demand approval for this tool's risk class → file an
    ///      approval request, await the user's decision.
    ///   3. Otherwise → allow.
    func evaluate(call: ToolCall, router: AssistantToolRouter) async -> RoutineExecutionDecision {
        if cancellationRequested {
            return .cancelRun(reason: "User cancelled run")
        }
        guard let activeRun, let activeRoutine, let activeProject else {
            return .allow
        }
        // The matrix is the source of truth for what's `.confirm`-tier.
        // Outside of confirmation tiers (`.auto` reads, `.blocked` denies),
        // we don't need to gate. Restricted tools also surface here as
        // requiring confirmation — the credentials lock has its own
        // separate path, but a routine run should treat any restricted
        // tool the same as a confirm tier (always-ask).
        let needsConfirm = router.requiresApproval(call)
        let risk = ApprovalRiskClassifier.risk(for: call.name)

        // Routine approval mode and project profile both feed into the
        // decision. `.alwaysAsk` overrides everything (always ask).
        // `.alwaysAuto` skips approval EXCEPT for external sends and
        // credential access — those two are constants.
        let askPolicy: AskPolicy
        switch activeRoutine.approvalMode {
        case .alwaysAsk:
            askPolicy = .always
        case .alwaysAuto:
            askPolicy = .onlyExternalSendOrCredential
        case .inherit:
            askPolicy = .fromProjectProfile(activeProject.approvalProfile)
        }

        let mustAsk = askPolicy.shouldAsk(risk: risk, matrixRequiresConfirm: needsConfirm)
        guard mustAsk else {
            // Log for the audit trail even when we're auto-running so the
            // user can later see what fired.
            runStore.appendEvent(activeRun.id, kind: .toolCall,
                                 message: "auto-ran \(call.name) (\(risk.displayLabel))")
            return .allow
        }

        // File the approval request and await.
        let summary = ApprovalRiskClassifier.summarize(toolName: call.name, arguments: call.arguments)
        let request = ApprovalRequest(
            runID: activeRun.id,
            routineID: activeRoutine.id,
            projectID: activeProject.id,
            summary: summary,
            risk: risk,
            trigger: activeRun.trigger
        )
        runStore.markPendingApproval(activeRun.id, summary: summary)
        statusText = "Awaiting approval: \(summary)"
        // Notify so the user knows the routine has parked. We mirror the
        // `notify_user` path so a user with notifications enabled sees the
        // approval request even when the app is backgrounded.
        postApprovalNotification(routine: activeRoutine, project: activeProject, summary: summary)

        let decision = await approvalInbox.submit(request)
        switch decision {
        case .approve:
            runStore.resolveApproval(activeRun.id, granted: true, summary: "Approved: \(summary)")
            statusText = "Resumed '\(activeRoutine.title)'…"
            return .allow
        case .deny:
            runStore.resolveApproval(activeRun.id, granted: false, summary: "Denied: \(summary)")
            // Denying one tool doesn't cancel the whole run — the LLM
            // sees an error result and chooses what to do next.
            return .deny(reason: summary)
        case .cancelRun:
            runStore.resolveApproval(activeRun.id, granted: false, summary: "Cancelled at: \(summary)")
            cancellationRequested = true
            return .cancelRun(reason: "User cancelled at \(summary)")
        }
    }

    private func postApprovalNotification(routine: Routine, project: Project, summary: String) {
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = "Routine needs approval"
        content.body = "\(project.name) — \(routine.title): \(summary.prefix(160))"
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "routine-approval-\(routine.id.uuidString)-\(Date().timeIntervalSince1970)",
            content: content,
            trigger: nil
        )
        Task {
            do {
                let granted = try await center.requestAuthorization(options: [.alert, .sound])
                guard granted else { return }
                try await center.add(request)
            } catch {
                // Non-fatal.
            }
        }
    }
}

// MARK: - Ask policy resolution

/// Pure helper that combines the routine's approval mode and the project
/// profile into a single yes/no decision per (risk, matrix-confirm) pair.
private enum AskPolicy {
    case always
    case onlyExternalSendOrCredential
    case fromProjectProfile(ProjectApprovalProfile)

    func shouldAsk(risk: ApprovalRisk, matrixRequiresConfirm: Bool) -> Bool {
        switch self {
        case .always:
            return true
        case .onlyExternalSendOrCredential:
            return risk == .externalSend || risk == .credential
        case .fromProjectProfile(let profile):
            switch risk {
            case .externalSend:
                // Constant gate — always ask.
                return profile.alwaysRequireApprovalForExternalSend
            case .credential:
                // Always ask for credentials in scheduled/routine runs.
                return true
            case .fileEdit:
                return profile.requireApprovalForFileEdits
            case .terminal:
                return profile.requireApprovalForTerminal
            case .other:
                // Read-only auto-allow falls under `.allowAutoRunReadOnly`.
                // For anything the matrix flagged `.confirm`, fall back to
                // asking — fail closed.
                if matrixRequiresConfirm {
                    return true
                }
                return !profile.allowAutoRunReadOnly
            }
        }
    }
}
