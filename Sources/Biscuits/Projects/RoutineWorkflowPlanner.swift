import Foundation

enum RoutineWorkflowPlanner {
    static func makeSteps(title: String, description: String, instructions: String) -> [RoutineWorkflowStep] {
        let text = [title, description, instructions]
            .joined(separator: " ")
            .lowercased()

        var steps: [RoutineWorkflowStep] = [
            RoutineWorkflowStep(
                order: 1,
                title: "Understand the request",
                summary: "Read the routine goal, project brain, handoff notes, and relevant project files before taking action.",
                tools: ["project_brain", "files_search"],
                inputs: ["Routine prompt", "Project context"],
                successCriteria: "The agent can name the target outcome, constraints, and likely inputs before acting."
            )
        ]

        if containsAny(text, ["web", "research", "browser", "site", "news", "url", "page"]) {
            steps.append(RoutineWorkflowStep(
                order: steps.count + 1,
                title: "Collect external context",
                summary: "Search or open the relevant pages, extract only the useful facts, and keep source links in the run notes.",
                tools: ["web_search", "browser_read"],
                inputs: ["Search terms", "URLs"],
                successCriteria: "Important claims are grounded in current sources or explicitly marked as unknown."
            ))
        }

        if containsAny(text, ["email", "inbox", "reply", "send mail", "newsletter"]) {
            steps.append(RoutineWorkflowStep(
                order: steps.count + 1,
                title: "Handle email context",
                summary: "Find the relevant messages, summarize the thread, and draft any outbound response for approval before sending.",
                tools: ["email_search", "email_read", "email_send"],
                inputs: ["Mailbox", "Recipient or thread"],
                successCriteria: "The draft or send target is explicit and any external send is approval-gated."
            ))
        }

        if containsAny(text, ["calendar", "meeting", "appointment", "schedule a", "event"]) {
            steps.append(RoutineWorkflowStep(
                order: steps.count + 1,
                title: "Check calendar constraints",
                summary: "Inspect relevant availability, then draft or create calendar updates only after confirming the target time.",
                tools: ["calendar_read", "calendar_create"],
                inputs: ["Time window", "Attendees"],
                successCriteria: "The selected time, attendees, and calendar mutation are clear before any write."
            ))
        }

        if containsAny(text, ["code", "bug", "test", "build", "commit", "diff", "repo", "pull request", "pr "]) {
            steps.append(RoutineWorkflowStep(
                order: steps.count + 1,
                title: "Inspect and change the codebase",
                summary: "Search the code, make the smallest relevant edits, and keep unrelated files untouched.",
                tools: ["files_search", "code_edit", "terminal"],
                inputs: ["Repository files", "Existing tests"],
                successCriteria: "The change is scoped, compiles where possible, and does not overwrite unrelated work."
            ))
        }

        if containsAny(text, ["file", "folder", "document", "pdf", "csv", "spreadsheet", "report", "note"]) {
            steps.append(RoutineWorkflowStep(
                order: steps.count + 1,
                title: "Read and update workspace artifacts",
                summary: "Open the needed files, extract the useful details, and write summaries or outputs to the configured destination.",
                tools: ["files_read", "files_write", "preview"],
                inputs: ["Workspace files", "Output destination"],
                successCriteria: "Outputs are saved in the workspace and the run summary points to the changed files."
            ))
        }

        steps.append(RoutineWorkflowStep(
            order: steps.count + 1,
            title: "Execute the core work",
            summary: "Carry out the routine instructions in order, using the minimum tool set needed for the task.",
            tools: primaryTools(for: text),
            inputs: ["Approved workflow steps"],
            successCriteria: "The requested work is complete or the blocker is clearly recorded."
        ))

        steps.append(RoutineWorkflowStep(
            order: steps.count + 1,
            title: "Verify and hand off",
            summary: "Check the result, record what changed, note cost and approvals, and leave a concise handoff for the user.",
            tools: verificationTools(for: text),
            inputs: ["Run transcript", "Changed files", "Tool results"],
            successCriteria: "The run history contains a clear result, any follow-ups, and enough detail to audit the workflow."
        ))

        return renumber(steps)
    }

    static func applyTweak(_ tweak: String, to steps: [RoutineWorkflowStep]) -> [RoutineWorkflowStep] {
        let trimmed = tweak.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return steps }

        let lower = trimmed.lowercased()
        var updated = steps

        if containsAny(lower, ["verify", "test", "check"]) {
            if let index = updated.indices.last {
                updated[index].summary += " Also: \(trimmed)"
                updated[index].successCriteria = trimmed
                return renumber(updated)
            }
        }

        if containsAny(lower, ["before", "first", "start"]) {
            updated.insert(RoutineWorkflowStep(
                order: 2,
                title: "User tweak",
                summary: trimmed,
                tools: inferredTools(for: lower),
                inputs: ["User tweak"],
                successCriteria: "The requested tweak has been handled before later steps continue."
            ), at: min(1, updated.count))
            return renumber(updated)
        }

        updated.append(RoutineWorkflowStep(
            order: updated.count + 1,
            title: "User tweak",
            summary: trimmed,
            tools: inferredTools(for: lower),
            inputs: ["User tweak"],
            successCriteria: "The tweak is reflected in the final run result."
        ))
        return renumber(updated)
    }

    static func conciseStepList(_ steps: [RoutineWorkflowStep]) -> String {
        renumber(steps).map { step in
            let tools = step.tools.isEmpty ? "" : " [tools: \(step.tools.joined(separator: ", "))]"
            return "\(step.order). \(step.title): \(step.summary)\(tools)"
        }.joined(separator: "\n")
    }

    private static func primaryTools(for text: String) -> [String] {
        let tools = inferredTools(for: text)
        return tools.isEmpty ? ["assistant", "files_read"] : tools
    }

    private static func verificationTools(for text: String) -> [String] {
        if containsAny(text, ["code", "test", "build", "repo"]) {
            return ["terminal", "files_read", "handoff_append"]
        }
        return ["review", "handoff_append"]
    }

    private static func inferredTools(for text: String) -> [String] {
        var tools: [String] = []
        if containsAny(text, ["web", "research", "browser", "url", "site"]) {
            tools += ["web_search", "browser_read"]
        }
        if containsAny(text, ["email", "inbox", "reply"]) {
            tools += ["email_read", "email_send"]
        }
        if containsAny(text, ["calendar", "meeting", "appointment"]) {
            tools += ["calendar_read", "calendar_create"]
        }
        if containsAny(text, ["code", "bug", "test", "build", "repo"]) {
            tools += ["files_search", "code_edit", "terminal"]
        }
        if containsAny(text, ["file", "folder", "document", "pdf", "report", "note"]) {
            tools += ["files_read", "files_write"]
        }
        return Array(NSOrderedSet(array: tools).compactMap { $0 as? String })
    }

    private static func containsAny(_ text: String, _ needles: [String]) -> Bool {
        needles.contains { text.contains($0) }
    }

    private static func renumber(_ steps: [RoutineWorkflowStep]) -> [RoutineWorkflowStep] {
        steps.enumerated().map { index, step in
            var updated = step
            updated.order = index + 1
            return updated
        }
    }
}
