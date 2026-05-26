import Foundation

extension ChatViewModel {
    // MARK: - Slash Commands

    /// Returns true if `text` was a recognized slash command and consumed.
    /// Supports: `/compare`, `/replay`, `/workflow`, `/schedule`, `/schedules`,
    /// `/unschedule`, `/auto`, `/fast`, `/agent`.
    func handleSlashCommand(_ text: String) -> Bool {
        let parts = text.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard let head = parts.first else { return false }
        let command = String(head).lowercased()
        let argument = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""

        switch command {
        case "/compare":
            guard !argument.isEmpty else {
                errorMessage = "Usage: /compare <fork_id>"
                return true
            }
            guard let resolved = resolveForkReference(argument) else {
                errorMessage = "No fork matching '\(argument)' — paste the full id or a unique prefix."
                return true
            }
            compareWithFork(resolved)
            return true

        case "/replay":
            // Feature 20: open the deterministic replay viewer for a turnID
            // (or any unique prefix). Without an argument, open the most recent
            // snapshot for the active conversation.
            Task { [weak self] in
                guard let self = self else { return }
                await self.openReplay(argument: argument)
            }
            return true

        case "/schedule":
            handleScheduleCommand(argument)
            return true

        case "/workflow", "/routine":
            handleWorkflowCommand(argument)
            return true

        case "/schedules":
            handleListSchedulesCommand()
            return true

        case "/unschedule":
            handleUnscheduleCommand(argument)
            return true

        case "/auto":
            handleAutoCommand(argument)
            return true

        case "/fast":
            handleFastCommand(argument)
            return true

        case "/agent":
            handleAgentCommand(argument)
            return true

        default:
            return false
        }
    }

    // MARK: - /agent — single-shot, stateless subagents
    //
    // Surfaces the five subagents defined in `Subagents.swift` (Coder,
    // Bug Hunter, Planner, Code Reviewer, Researcher) via the slash menu.
    //
    //   `/agent`                  → list the five subagents in a system message.
    //   `/agent <name>`           → print that subagent's detail card.
    //   `/agent <name> <task>`    → run the task through that subagent.
    //
    // Names are case-insensitive and accept aliases. See `SubagentRegistry.find`.
    private func handleAgentCommand(_ argument: String) {
        // No argument, or `help` / `list` — print the catalog.
        let trimmed = argument.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed.lowercased() == "help" || trimmed.lowercased() == "list" {
            appendSystemMessage(SubagentRegistry.listing)
            return
        }

        // Split into <name> <task...>. The first token is the subagent id/alias;
        // the rest (if any) is the task.
        let parts = trimmed.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        let name = String(parts[0])
        let task = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""

        guard let sub = SubagentRegistry.find(name) else {
            errorMessage = "Unknown subagent '\(name)'. Try one of: coder, bughunter, planner, reviewer, researcher. (Type `/agent` for the full list.)"
            return
        }

        // Name only, no task — print the subagent's detail card.
        if task.isEmpty {
            appendSystemMessage(SubagentRegistry.detail(sub))
            return
        }

        // Name + task — dispatch a single-shot subagent invocation.
        invokeSubagent(sub, task: task)
    }

    // MARK: - Subagent dispatch
    //
    // Builds the wrapped user message, posts a system header so the user can
    // see which subagent is running, then fires a one-off send through
    // `AssistantService`. Memory ingestion and the workflow tracker are NOT
    // called for this turn so the subagent's run stays out of the host
    // agent's learned state.
    private func invokeSubagent(_ subagent: Subagent, task: String) {
        guard settingsStore.settings.isModelConfigured else {
            errorMessage = "No model is configured. Set up a provider in Settings before invoking a subagent."
            return
        }
        guard !isProcessing else {
            errorMessage = "An agent is still running. Wait for it to finish before invoking a subagent."
            return
        }

        // Make sure there's a conversation to attach the run to.
        if activeConversation == nil { newConversation() }
        guard var conv = activeConversation else {
            errorMessage = "Couldn't start a conversation for this subagent run."
            return
        }

        // Cancel any orphaned previous task and reset transient turn state so
        // the next send starts from a known baseline — matches the chain in
        // ChatViewModel.send().
        sendTask?.cancel()
        sendTask = nil
        errorMessage = nil

        // Build the wrapped user message — the subagent's system prompt
        // (verbatim) + the explicit no-memory rider + the user's task.
        let wrapped = SubagentInvocationBuilder.wrap(subagent: subagent, task: task)

        // Header so the chat shows which subagent is about to run + the task
        // preview. Renders as a system bubble (same affordance as /auto and
        // /schedule confirmations).
        let preview = task.prefix(200) + (task.count > 200 ? "…" : "")
        conv.append(AssistantMessage(
            role: .system,
            text: "\(subagent.emoji) \(subagent.name) subagent — single-shot, no memory.\nTask: \(preview)"
        ))

        // The wrapped user message is what the LLM actually sees as user
        // input. We append it explicitly so the chat history shows the full
        // invocation (transparency), then pass `skipUserAppend: true` so
        // AssistantService doesn't double-append.
        conv.append(AssistantMessage(role: .user, text: wrapped))
        conv.autoTitle()
        activeConversation = conv
        saveConversation(conv)
        updateSnapshotCaptureContext(for: conv)

        // Pin the in-flight run to this conversation so streaming deltas
        // route correctly even if the user switches sidebars mid-stream.
        isProcessing = true
        runningConversationID = conv.id
        runningConversation = conv

        // Subagents always run with the standard loop cap — they are
        // intended to be focused, single-purpose tasks, not autonomous
        // chain-tasks. Plan Mode visualization is suppressed for the same
        // reason (the wrapped prompt is the plan).
        assistantService.deepMode = false
        SystemPromptBuilder.setDeepModePlanHint(false)
        SystemPromptBuilder.setPlanModeHint(false)

        let convID = conv.id

        sendTask = Task { [weak self] in
            guard let self else { return }
            defer { Task { @MainActor in
                self.isProcessing = false
                self.runningConversationID = nil
                self.runningConversation = nil
                self.refreshList()
            } }
            do {
                try await self.assistantService.send(
                    userText: wrapped,
                    conversation: &conv,
                    skipUserAppend: true,
                    provenance: .userChat
                )
                conv.autoTitleSmart()
                self.finalizeSubagentTurn(conv: conv, runID: convID)
                // INTENTIONALLY OMITTED for subagent runs:
                //   - ingestionPipeline?.ingest(conversation:)
                //   - workflowTracker recordings
                //   - trainingDataMiner promotion
                // These would write the subagent's turn into the host
                // agent's long-term memory / skill / training-data stores,
                // which is exactly what the `/agent` contract forbids.
            } catch is CancellationError {
                self.finalizeSubagentTurn(conv: conv, runID: convID)
            } catch {
                if self.activeConversation?.id == convID {
                    self.errorMessage = error.localizedDescription
                }
                conv.append(AssistantMessage(role: .system, text: "Error: \(error.localizedDescription)"))
                self.finalizeSubagentTurn(conv: conv, runID: convID)
            }
        }
    }

    /// Inline mirror of `ChatViewModel.commitFinishedConversation`. The
    /// original is `private` to ChatViewModel.swift, so we replicate its
    /// behaviour here instead of widening its access — same three steps in
    /// the same order, no behaviour change.
    private func finalizeSubagentTurn(conv: Conversation, runID: UUID) {
        if activeConversation?.id == runID {
            activeConversation = conv
            updateSnapshotCaptureContext(for: conv)
        }
        saveConversation(conv)
        refreshChangeControl()
    }

    /// Append a `.system`-role message to the active conversation and save.
    /// Used by `/agent` for the list / detail / error feedback messages.
    private func appendSystemMessage(_ text: String) {
        if activeConversation == nil { newConversation() }
        guard var conversation = activeConversation else { return }
        conversation.append(AssistantMessage(role: .system, text: text))
        // BUG FIX (HIGH): update activeConversation so the chat view sees the
        // new system message immediately. Without this, the message is only
        // persisted to disk but never rendered until a full reload.
        activeConversation = conversation
        saveConversation(conversation)
    }

    // MARK: - Workflow Routine Commands

    /// Create a workflow-backed routine from chat.
    ///
    /// Formats:
    ///   /workflow "review commits and summarize risks"
    ///   /workflow "review commits and summarize risks" daily at 9am
    ///   /workflow "check PRs and run tests" every 6 hours
    private func handleWorkflowCommand(_ argument: String) {
        guard let projects = projectsCoordinator else {
            errorMessage = "Workflow routines are not available yet."
            return
        }
        guard !argument.isEmpty else {
            errorMessage = """
            Usage:
              /workflow "what the agent should do"
              /workflow "what the agent should do" daily at 9am
              /workflow "what the agent should do" every 6 hours
            """
            return
        }

        let (prompt, cadenceText) = extractQuotedPromptAndSchedule(argument)
        guard !prompt.trimmedBiscuitsValue.isEmpty else {
            errorMessage = "Put the workflow instructions in quotes: /workflow \"review commits and summarize risks\""
            return
        }

        let cadence: RoutineCadence?
        if cadenceText.trimmedBiscuitsValue.isEmpty {
            cadence = nil
        } else if let parsed = parseWorkflowRoutineCadence(cadenceText) {
            cadence = parsed
        } else {
            errorMessage = "Could not parse workflow trigger '\(cadenceText)'. Use daily/weekly/every N hours here, or use /schedule for one-time tasks."
            return
        }

        let projectID = activeConversation?.projectID
            ?? projects.projectStore.currentProject?.id
            ?? projects.projectStore.projects.first(where: { $0.id == Project.makeDefault().id })?.id
            ?? projects.projectStore.projects.first?.id

        guard let projectID else {
            errorMessage = "No project is available for this workflow."
            return
        }

        let title = String(prompt.prefix(50)).components(separatedBy: .newlines).first ?? "Workflow"
        let description = String(prompt.prefix(120))
        let steps = RoutineWorkflowPlanner.makeSteps(
            title: title,
            description: description,
            instructions: prompt
        )
        guard let routine = projects.routineStore.create(
            projectID: projectID,
            title: title,
            prompt: prompt,
            routineDescription: description,
            workflowSteps: steps
        ) else {
            errorMessage = "Could not save the workflow routine. Make sure a workspace is selected."
            return
        }

        if let cadence {
            _ = projects.scheduler.create(
                routineID: routine.id,
                projectID: routine.projectID,
                cadence: cadence
            )
        }

        var lines: [String] = []
        lines.append("Created workflow routine '\(routine.title)'.")
        lines.append("Trigger: \(cadence?.displayDescription ?? "Manual")")
        lines.append("")
        lines.append("Workflow:")
        lines.append(RoutineWorkflowPlanner.conciseStepList(steps))
        lines.append("")
        lines.append("Open Workflows from the sidebar to expand steps, inspect tools, add a cost trigger, or tweak the workflow.")
        appendSystemMessage(lines.joined(separator: "\n"))
    }

    // MARK: - Schedule Commands

    /// Parse and create a scheduled task from natural language.
    /// Formats:
    ///   /schedule "check my email" daily at 8:00am
    ///   /schedule "deploy staging" cron "0 2 * * *"
    ///   /schedule "run tests" every 30 minutes
    private func handleScheduleCommand(_ argument: String) {
        guard let scheduler = taskScheduler else {
            errorMessage = "Task scheduler is not available."
            return
        }

        guard !argument.isEmpty else {
            errorMessage = """
            Usage:
              /schedule "task name" daily at 8:00am
              /schedule "task name" cron "0 2 * * *"
              /schedule "task name" every 30 minutes
              /schedule "task name" every Monday at 9:00am
            """
            return
        }

        // Parse: first extract the quoted task prompt, then the schedule
        let (prompt, scheduleStr) = extractQuotedPromptAndSchedule(argument)

        guard !prompt.isEmpty else {
            errorMessage = "Put the task prompt in quotes: /schedule \"do something\" daily at 9am"
            return
        }

        guard !scheduleStr.isEmpty else {
            errorMessage = "Specify when to run: /schedule \"\(prompt)\" daily at 9am"
            return
        }

        guard let schedule = TaskScheduler.parseSchedule(scheduleStr) else {
            errorMessage = "Could not parse schedule: '\(scheduleStr)'. Try 'daily at 8:00am', 'every 30 minutes', or 'cron \"0 2 * * *\"'."
            return
        }

        // Use the first few words of the prompt as the name
        let name = String(prompt.prefix(50))
            .components(separatedBy: .newlines).first ?? prompt
        let task = scheduler.create(name: name, prompt: prompt, schedule: schedule)

        // Add a system message confirming the schedule
        if var conversation = activeConversation {
            conversation.append(AssistantMessage(
                role: .system,
                text: "Scheduled task '\(task.name)' — \(schedule.displayDescription). Use /schedules to view all, /unschedule \"\(task.name)\" to remove."
            ))
            activeConversation = conversation
            saveConversation(conversation)
        }
    }

    /// List all scheduled tasks.
    private func handleListSchedulesCommand() {
        guard let scheduler = taskScheduler else {
            errorMessage = "Task scheduler is not available."
            return
        }

        if scheduler.tasks.isEmpty {
            if var conversation = activeConversation {
                conversation.append(AssistantMessage(
                    role: .system,
                    text: "No scheduled tasks. Use /schedule to create one."
                ))
                activeConversation = conversation
                saveConversation(conversation)
            }
            return
        }

        var lines: [String] = ["Scheduled tasks:"]
        for task in scheduler.tasks {
            let status = task.isEnabled ? "enabled" : "disabled"
            let nextRun = scheduler.nextRunTime(for: task)
                .map { formatRelativeScheduleDate($0) } ?? "N/A"
            let lastResult = task.lastRunResult.map {
                $0.success ? "last: success" : "last: failed"
            } ?? "never run"

            lines.append("  [\(status)] \(task.name) — \(task.schedule.displayDescription) (next: \(nextRun), \(lastResult))")
        }
        lines.append("")
        lines.append("Use /unschedule \"name\" to remove a task.")

        if var conversation = activeConversation {
            conversation.append(AssistantMessage(
                role: .system,
                text: lines.joined(separator: "\n")
            ))
            activeConversation = conversation
            saveConversation(conversation)
        }
    }

    /// Remove a scheduled task by name or ID.
    private func handleUnscheduleCommand(_ argument: String) {
        guard let scheduler = taskScheduler else {
            errorMessage = "Task scheduler is not available."
            return
        }

        guard !argument.isEmpty else {
            errorMessage = "Usage: /unschedule <task name or id>"
            return
        }

        // Strip quotes
        let query = argument.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))

        if let task = scheduler.find(query: query) {
            scheduler.remove(id: task.id)
            if var conversation = activeConversation {
                conversation.append(AssistantMessage(
                    role: .system,
                    text: "Removed scheduled task '\(task.name)'."
                ))
                activeConversation = conversation
                saveConversation(conversation)
            }
        } else {
            errorMessage = "No scheduled task matching '\(query)'. Use /schedules to list all."
        }
    }

    /// Run a task in Fast Mode (parallel sub-agent team) via FastModeRunner.
    /// Validates that Fast Mode is enabled and a task description was
    /// provided before dispatching. The actual run goes through
    /// `ChatViewModel.startFastMode`, which builds the placeholder
    /// assistant message that the progress view binds to.
    private func handleFastCommand(_ argument: String) {
        guard !argument.isEmpty else {
            errorMessage = "Usage: /fast <task description>"
            return
        }
        // Defer validation + dispatch to the shared entry point so the
        // lightning bolt button and the slash command land on the same
        // code path.
        startFastMode(task: argument)
    }

    /// Run a task autonomously through the AutonomousTaskRunner.
    private func handleAutoCommand(_ argument: String) {
        guard let runner = taskRunner else {
            errorMessage = "Autonomous task runner is not available."
            return
        }

        guard !argument.isEmpty else {
            errorMessage = "Usage: /auto <task description>"
            return
        }

        runner.start(prompt: argument)

        if var conversation = activeConversation {
            conversation.append(AssistantMessage(
                role: .system,
                text: "Started autonomous task: \(argument.prefix(100))\nThe agent will plan, execute, self-review, and self-debug automatically."
            ))
            activeConversation = conversation
            saveConversation(conversation)
        }
    }

    // MARK: - Parsing Helpers

    /// Extract a quoted prompt and the remaining schedule string from the argument.
    /// Example: `"check my email" daily at 8:00am` -> ("check my email", "daily at 8:00am")
    private func extractQuotedPromptAndSchedule(_ input: String) -> (prompt: String, schedule: String) {
        let trimmed = input.trimmingCharacters(in: .whitespaces)

        // Try double quotes
        if trimmed.hasPrefix("\"") {
            if let endQuote = trimmed.dropFirst().firstIndex(of: "\"") {
                let prompt = String(trimmed[trimmed.index(after: trimmed.startIndex)..<endQuote])
                let rest = String(trimmed[trimmed.index(after: endQuote)...]).trimmingCharacters(in: .whitespaces)
                return (prompt, rest)
            }
        }

        // Try single quotes
        if trimmed.hasPrefix("'") {
            if let endQuote = trimmed.dropFirst().firstIndex(of: "'") {
                let prompt = String(trimmed[trimmed.index(after: trimmed.startIndex)..<endQuote])
                let rest = String(trimmed[trimmed.index(after: endQuote)...]).trimmingCharacters(in: .whitespaces)
                return (prompt, rest)
            }
        }

        // No quotes — split on first schedule keyword (whole-word match only
        // to avoid matching "at" inside "create", "lateral", etc.)
        //
        // BUG FIX (third pass audit, MEDIUM): Previously the code lowercased
        // `trimmed` into `lower`, ran the regex against `lower`, then tried
        // to slice `trimmed` using the converted `Range` bounds. These are
        // two different strings — for most ASCII input they happen to
        // coincide, but Unicode cases where `lowercased()` changes length
        // (e.g. German `ß` → `SS`, some Turkish dotted-I cases) could trap
        // on an invalid String.Index conversion. The regex is already
        // case-insensitive, so run it directly against `trimmed` and slice
        // the same string for a guaranteed valid index.
        let scheduleKeywords = ["daily", "weekly", "every", "cron", "tomorrow", "next"]
        for keyword in scheduleKeywords {
            guard let regex = try? NSRegularExpression(pattern: "\\b\(keyword)\\b", options: .caseInsensitive),
                  let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
                  let range = Range(match.range, in: trimmed) else { continue }
            let prompt = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
            let schedule = String(trimmed[range.lowerBound...]).trimmingCharacters(in: .whitespaces)
            if !prompt.isEmpty {
                return (prompt, schedule)
            }
        }

        return (trimmed, "")
    }

    private func parseWorkflowRoutineCadence(_ input: String) -> RoutineCadence? {
        let trimmed = input.trimmedBiscuitsValue
        guard !trimmed.isEmpty else { return nil }
        if trimmed.lowercased() == "manual" { return nil }

        guard let schedule = TaskScheduler.parseSchedule(trimmed) else {
            return nil
        }

        switch schedule {
        case .daily(let hour, let minute):
            return .daily(hour: hour, minute: minute)
        case .weekly(let dayOfWeek, let hour, let minute):
            return .weekly(weekday: dayOfWeek, hour: hour, minute: minute)
        case .interval(let seconds):
            let hours = Int(seconds / 3600)
            guard hours >= 1, seconds.truncatingRemainder(dividingBy: 3600) == 0 else {
                return nil
            }
            return .everyHours(hours)
        case .once, .recurring:
            return nil
        }
    }

    /// Cached relative date formatter for schedule display.
    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    /// Format a date relative to now for schedule display.
    private func formatRelativeScheduleDate(_ date: Date) -> String {
        Self.relativeFormatter.localizedString(for: date, relativeTo: Date())
    }
}
