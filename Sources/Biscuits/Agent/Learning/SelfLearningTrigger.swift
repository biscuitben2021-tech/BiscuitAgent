import Foundation

// MARK: - Self-Learning Trigger
//
// Phase 1 of the Self-Learning Loop. Evaluates post-task signals to decide
// WHEN the agent should extract a skill from the current task execution.
// Replaces the simple "usage count >= 3" heuristic in WorkflowTracker with
// Hermes-style multi-signal triggers.
//
// Trigger signals (fire if ANY is true):
//   - complexToolSequence:  5+ tool calls in a single task
//   - errorRecovery:        task succeeded after encountering errors
//   - userCorrection:       user provided a correction mid-task
//   - novelWorkflow:        tool combination never seen before
//   - repeatedPattern:      same workflow hash seen 3+ times
//   - crossAppWorkflow:     tool calls span 3+ different VM apps

// MARK: - Types

enum TriggerSignal: String, Codable, CaseIterable {
    case complexToolSequence
    case errorRecovery
    case userCorrection
    case novelWorkflow
    case repeatedPattern
    case crossAppWorkflow
}

struct SelfLearningDecision {
    let signals: [TriggerSignal]
    let toolSequence: [ToolCallRecord]
    let userPrompt: String
    let taskOutcome: TaskOutcome
    let errorRecoveryPath: [String]?
}

// MARK: - Trigger

@MainActor
final class SelfLearningTrigger {
    private let eventStore: AgentEventStore?
    private let lessonsStore: BacktrackLessonsStore
    private let settings: BiscuitsSettingsStore

    /// Known workflow hashes from WorkflowPatternStore. Refreshed lazily.
    private var knownWorkflowHashes: Set<String> = []
    /// Hash -> usage count for repeated pattern detection.
    private var workflowHashCounts: [String: Int] = [:]
    /// Cap on `workflowHashCounts`/`knownWorkflowHashes` to prevent unbounded
    /// memory growth over a long-lived desktop session. When the dict reaches
    /// this size, the 10% least-used entries are evicted.
    private let maxHashEntries = 10_000

    init(eventStore: AgentEventStore?, lessonsStore: BacktrackLessonsStore, settings: BiscuitsSettingsStore) {
        self.eventStore = eventStore
        self.lessonsStore = lessonsStore
        self.settings = settings
    }

    // MARK: - Public API

    /// Called by SelfLearningCoordinator at end of every tool loop.
    /// Returns nil if no learning trigger fires, or the fired signals.
    func evaluate(
        conversation: [AssistantMessage],
        toolCalls: [ToolCallRecord],
        taskOutcome: TaskOutcome
    ) -> SelfLearningDecision? {
        guard settings.settings.selfLearningEnabled else { return nil }
        guard !toolCalls.isEmpty else { return nil }

        var firedSignals: [TriggerSignal] = []
        var recoveryPath: [String]?

        // 1. complexToolSequence: total tool-call count >= threshold.
        // BUG FIX: the comment previously said "distinct tool calls" and the
        // code computed `distinctTools` but never used it. The trigger is
        // firing on total count (correct for "complex sequence" semantics —
        // a long chain of the same tool is still complex) so remove the
        // dead `distinctTools` binding and correct the comment rather than
        // changing behavior silently.
        let threshold = settings.settings.selfLearningTriggerThreshold
        if toolCalls.count >= threshold {
            firedSignals.append(.complexToolSequence)
        }

        // 2. errorRecovery: task succeeded after encountering errors
        let hadErrors = toolCalls.contains(where: { $0.isError })
        if hadErrors && taskOutcome == .success {
            firedSignals.append(.errorRecovery)
            recoveryPath = toolCalls.filter { !$0.isError }.map(\.toolName)
        }

        // 3. userCorrection: detect correction markers in conversation
        let correctionMarkers = ["no,", "actually", "instead", "wrong", "fix ", "not that", "that's not",
                                 "don't ", "do not ", "stop ", "try again", "redo "]
        let userMessages = conversation.filter { $0.role == .user }
        // Check messages after the first one (corrections come as follow-ups)
        if userMessages.count >= 2 {
            let followUps = userMessages.dropFirst()
            for msg in followUps {
                let lower = msg.text.lowercased()
                if correctionMarkers.contains(where: { lower.contains($0) }) {
                    firedSignals.append(.userCorrection)
                    break
                }
            }
        }

        // 4. novelWorkflow: hash the sorted tool names, check if seen before
        let sortedNames = toolCalls.map(\.toolName).sorted()
        let workflowHash = sortedNames.joined(separator: "|")
        if !knownWorkflowHashes.contains(workflowHash) {
            firedSignals.append(.novelWorkflow)
            knownWorkflowHashes.insert(workflowHash)
        }

        // 5. repeatedPattern: same workflow hash seen 3+ times
        workflowHashCounts[workflowHash, default: 0] += 1
        if workflowHashCounts[workflowHash, default: 0] >= 3 {
            firedSignals.append(.repeatedPattern)
        }

        // Cap the dicts to prevent unbounded growth across days-long sessions.
        // When we hit the cap, evict the 10% least-used entries (LFU).
        if workflowHashCounts.count >= maxHashEntries {
            let toDrop = workflowHashCounts
                .sorted { $0.value < $1.value }
                .prefix(maxHashEntries / 10)
                .map(\.key)
            for k in toDrop {
                workflowHashCounts.removeValue(forKey: k)
                knownWorkflowHashes.remove(k)
            }
        }

        // 6. crossAppWorkflow: tool calls span 3+ different VM app prefixes
        let appPrefixes = extractAppPrefixes(from: toolCalls)
        if appPrefixes.count >= 3 {
            firedSignals.append(.crossAppWorkflow)
        }

        guard !firedSignals.isEmpty else { return nil }

        // Extract the user's original prompt from the first user message
        let userPrompt = userMessages.first?.text ?? ""

        return SelfLearningDecision(
            signals: firedSignals,
            toolSequence: toolCalls,
            userPrompt: userPrompt,
            taskOutcome: taskOutcome,
            errorRecoveryPath: recoveryPath
        )
    }

    /// Seed known hashes from WorkflowPatternStore on init.
    func seedKnownHashes(_ hashes: Set<String>) {
        knownWorkflowHashes = hashes
    }

    // MARK: - Private

    /// Extract app prefixes from tool names. e.g., "files_list" -> "files",
    /// "terminal_run" -> "terminal", "browser_navigate" -> "browser".
    private func extractAppPrefixes(from toolCalls: [ToolCallRecord]) -> Set<String> {
        var prefixes = Set<String>()
        for call in toolCalls {
            if let underscoreIndex = call.toolName.firstIndex(of: "_") {
                prefixes.insert(String(call.toolName[..<underscoreIndex]))
            }
        }
        return prefixes
    }
}
