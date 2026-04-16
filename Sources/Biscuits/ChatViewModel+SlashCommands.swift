import Foundation

extension ChatViewModel {
    // MARK: - Slash Commands

    /// Returns true if `text` was a recognized slash command and consumed.
    /// Supports: `/compare`, `/replay`, `/schedule`, `/schedules`, `/unschedule`, `/auto`.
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

        case "/schedules":
            handleListSchedulesCommand()
            return true

        case "/unschedule":
            handleUnscheduleCommand(argument)
            return true

        case "/auto":
            handleAutoCommand(argument)
            return true

        default:
            return false
        }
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
                saveConversation(conversation)
            }
        } else {
            errorMessage = "No scheduled task matching '\(query)'. Use /schedules to list all."
        }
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
        let scheduleKeywords = ["daily", "weekly", "every", "cron", "tomorrow", "next"]
        let lower = trimmed.lowercased()
        for keyword in scheduleKeywords {
            guard let regex = try? NSRegularExpression(pattern: "\\b\(keyword)\\b", options: .caseInsensitive),
                  let match = regex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
                  let range = Range(match.range, in: lower) else { continue }
            let prompt = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
            let schedule = String(trimmed[range.lowerBound...]).trimmingCharacters(in: .whitespaces)
            if !prompt.isEmpty {
                return (prompt, schedule)
            }
        }

        return (trimmed, "")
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
