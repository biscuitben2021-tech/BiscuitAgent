import Foundation
import GRDB

// MARK: - Self-Healing Error Classes

enum HealingErrorClass: String, Codable {
    case transient       // 5xx, timeout, connection reset
    case auth            // 401/403
    case rateLimited     // 429
    case wrongFormat     // Validation/parse failure
    case serviceDown     // Repeated failures, health check fail
    case logicError      // Output doesn't match expected schema
    case permissionDenied // 403 with scope error
    case dataNotFound    // 404, empty result
}

enum HealingStrategy: String, Codable {
    case retry     // Same approach with exponential backoff
    case transform // Fix data format and retry
    case reroute   // Try alternative tool/approach
}

// MARK: - Healing Pattern (learned fixes, stored in DB)

struct HealingPattern: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "healing_patterns"

    let id: String
    let errorCode: String
    let toolName: String
    let strategy: String
    let fix: String?
    var successCount: Int
    var failCount: Int
    var lastUsed: Date?

    init(errorCode: String, toolName: String, strategy: HealingStrategy, fix: String? = nil) {
        self.id = UUID().uuidString
        self.errorCode = errorCode
        self.toolName = toolName
        self.strategy = strategy.rawValue
        self.fix = fix
        self.successCount = 0
        self.failCount = 0
        self.lastUsed = nil
    }

    var effectiveStrategy: HealingStrategy {
        HealingStrategy(rawValue: strategy) ?? .retry
    }

    var successRate: Double {
        let total = successCount + failCount
        return total > 0 ? Double(successCount) / Double(total) : 0
    }
}

// MARK: - Self-Healing Executor

final class SelfHealingExecutor {
    private let database: AgentDatabase?
    private let eventStore: AgentEventStore?
    private let intelligentRouter: IntelligentToolRouter?

    /// Budget constraints from design spec.
    private let maxRetries = 3
    private let maxStrategyChanges = 2
    private let totalBudgetSeconds: TimeInterval = 60

    /// Optional SkillEvolver reference. When set, the executor triggers skill
    /// evolution (FIX mode) when recovery fails and a skill was involved.
    /// Wired by SelfLearningCoordinator during setup. Marked nonisolated(unsafe)
    /// because SelfHealingExecutor is not actor-isolated but SkillEvolver is
    /// @MainActor. The reference is only read from the healing loop's async Task
    /// which hops to @MainActor before calling any methods.
    nonisolated(unsafe) var skillEvolver: SkillEvolver?

    /// IDs of skills that were consulted during the current task. Set by
    /// AssistantService when skills are retrieved for the current turn.
    var activeSkillIDs: [UUID] = []

    init(database: AgentDatabase? = nil, eventStore: AgentEventStore? = nil, intelligentRouter: IntelligentToolRouter? = nil) {
        self.database = database
        self.eventStore = eventStore
        self.intelligentRouter = intelligentRouter
    }

    /// Execute a tool call with automatic healing on failure.
    func executeWithHealing(_ call: ToolCall, using router: AssistantToolRouter) async -> ToolResultPayload {
        let budgetStart = Date()
        var retryCount = 0
        var strategyChanges = 0
        var currentStrategy: HealingStrategy = .retry
        var currentCall = call

        // First attempt
        var result = await router.execute(currentCall)
        if !result.isError { return result }

        // Classify the error
        let errorClass = classifyError(result.content)
        let knownFix = lookupKnownFix(errorCode: errorClass.rawValue, toolName: call.name)

        if let fix = knownFix, fix.successRate > 0.6 {
            currentStrategy = fix.effectiveStrategy
        } else {
            currentStrategy = selectStrategy(for: errorClass)
        }

        // Healing loop
        while retryCount < maxRetries && strategyChanges <= maxStrategyChanges {
            // Check time budget
            if Date().timeIntervalSince(budgetStart) >= totalBudgetSeconds { break }

            retryCount += 1

            switch currentStrategy {
            case .retry:
                // Exponential backoff: 1s, 2s, 4s
                let delay = pow(2.0, Double(retryCount - 1))
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))

                // For auth errors, attempt token refresh before retrying
                if errorClass == .auth {
                    refreshAuthIfPossible(for: call.name)
                }

                result = await router.execute(currentCall)

            case .transform:
                // Attempt to fix the parameters based on the error message
                currentCall = transformParameters(currentCall, errorMessage: result.content)
                result = await router.execute(currentCall)

            case .reroute:
                // Try to find an alternative tool via the intelligent router
                if let alternative = findAlternativeTool(for: call, excluding: call.name) {
                    currentCall = alternative
                    result = await router.execute(currentCall)
                } else {
                    // No alternative found, retry original
                    result = await router.execute(call)
                }
            }

            if !result.isError {
                // Healed successfully
                recordHealingOutcome(errorCode: errorClass.rawValue, toolName: call.name,
                                    strategy: currentStrategy, success: true,
                                    fix: currentStrategy == .transform ? describeTransform(original: call, transformed: currentCall) : nil)
                logHealingEvent(call: call, errorClass: errorClass, strategy: currentStrategy,
                              outcome: true, attempts: retryCount)
                return result
            }

            // Escalate strategy
            if currentStrategy == .retry && retryCount >= 2 {
                currentStrategy = .transform
                strategyChanges += 1
            } else if currentStrategy == .transform {
                currentStrategy = .reroute
                strategyChanges += 1
            }
        }

        // Exhausted budget — log failure and return original error
        recordHealingOutcome(errorCode: errorClass.rawValue, toolName: call.name,
                            strategy: currentStrategy, success: false)
        logHealingEvent(call: call, errorClass: errorClass, strategy: currentStrategy,
                       outcome: false, attempts: retryCount)

        // SLL integration: if a skill was involved and healing exhausted, trigger
        // SkillEvolver.fix() so the skill can be patched for future use.
        if let evolver = skillEvolver, let failedSkillID = activeSkillIDs.first {
            Task { @MainActor in
                let trace = [ToolCallRecord(
                    toolName: call.name,
                    arguments: call.arguments.reduce(into: [:]) { $0[$1.key] = $1.value.stringValue ?? "" },
                    output: result.content.prefix(200).description,
                    isError: true
                )]
                _ = await evolver.fix(
                    skillID: failedSkillID,
                    failureContext: "Self-healing exhausted after \(retryCount) retries. Error class: \(errorClass.rawValue). Last strategy: \(currentStrategy.rawValue). Tool: \(call.name)",
                    executionTrace: trace
                )
            }
        }

        return result
    }

    // MARK: - Error Classification

    private func classifyError(_ message: String) -> HealingErrorClass {
        let lower = message.lowercased()

        if lower.contains("401") || lower.contains("authentication failed") { return .auth }
        if lower.contains("403") || lower.contains("forbidden") { return .permissionDenied }
        if lower.contains("429") || lower.contains("rate limit") { return .rateLimited }
        if lower.contains("404") || lower.contains("not found") { return .dataNotFound }
        if lower.contains("500") || lower.contains("502") || lower.contains("503") || lower.contains("504") { return .transient }
        if lower.contains("timeout") || lower.contains("timed out") || lower.contains("connection") { return .transient }
        if lower.contains("parse") || lower.contains("invalid") || lower.contains("format") { return .wrongFormat }
        if lower.contains("validation") || lower.contains("schema") { return .wrongFormat }
        if lower.contains("circuit") || lower.contains("service") && lower.contains("down") { return .serviceDown }

        return .logicError
    }

    /// Select initial strategy based on error class.
    private func selectStrategy(for errorClass: HealingErrorClass) -> HealingStrategy {
        switch errorClass {
        case .transient, .auth, .rateLimited, .serviceDown:
            return .retry
        case .wrongFormat, .dataNotFound:
            return .transform
        case .logicError, .permissionDenied:
            return .reroute
        }
    }

    // MARK: - Transform Strategy

    /// Attempt to fix tool call parameters based on the error message.
    private func transformParameters(_ call: ToolCall, errorMessage: String) -> ToolCall {
        var newArgs = call.arguments
        let lower = errorMessage.lowercased()

        // Check for known fix from DB first
        if let knownFix = lookupKnownFix(errorCode: HealingErrorClass.wrongFormat.rawValue, toolName: call.name),
           let fix = knownFix.fix, !fix.isEmpty {
            // Apply stored fix hint (format: "key=value" or "key:transform")
            let parts = fix.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2 {
                newArgs[parts[0]] = .string(parts[1])
            }
        }

        // Date format fixes
        if lower.contains("date") && lower.contains("format") || lower.contains("invalid date") {
            for (key, value) in newArgs {
                if let str = value.stringValue, (key.contains("date") || key.contains("time")) {
                    // Try common date reformatting: "April 10" -> "2026-04-10", strip time zones, etc.
                    let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.contains("-") && trimmed.count <= 20 {
                        // Attempt ISO format
                        let formatter = DateFormatter()
                        formatter.dateFormat = "yyyy-MM-dd"
                        formatter.locale = Locale(identifier: "en_US_POSIX")
                        for inputFormat in ["MMMM d", "MMM d", "MM/dd/yyyy", "M/d/yyyy", "dd/MM/yyyy"] {
                            let parser = DateFormatter()
                            parser.dateFormat = inputFormat
                            parser.locale = Locale(identifier: "en_US_POSIX")
                            if let date = parser.date(from: trimmed) {
                                newArgs[key] = .string(formatter.string(from: date))
                                break
                            }
                        }
                    }
                }
            }
        }

        // Whitespace / encoding fixes
        if lower.contains("whitespace") || lower.contains("encoding") || lower.contains("trim") {
            for (key, value) in newArgs {
                if let str = value.stringValue {
                    newArgs[key] = .string(str.trimmingCharacters(in: .whitespacesAndNewlines))
                }
            }
        }

        // Missing required field
        if lower.contains("required") || lower.contains("missing") {
            // Parse out field name if possible (e.g., "missing field: 'name'")
            if let range = lower.range(of: "(?:missing|required)\\s+(?:field|parameter)?:?\\s*'?([a-z_]+)'?",
                                        options: .regularExpression) {
                let fieldName = String(lower[range]).components(separatedBy: CharacterSet.alphanumerics.inverted).last ?? ""
                if !fieldName.isEmpty && newArgs[fieldName] == nil {
                    newArgs[fieldName] = .string("")  // Add empty value to pass validation
                }
            }
        }

        return ToolCall(id: call.id, name: call.name, arguments: newArgs)
    }

    /// Describe what changed between original and transformed call for learning.
    private func describeTransform(original: ToolCall, transformed: ToolCall) -> String? {
        var changes: [String] = []
        for (key, newValue) in transformed.arguments {
            if let oldValue = original.arguments[key], oldValue != newValue {
                changes.append("\(key)=\(newValue.stringValue ?? "")")
            } else if original.arguments[key] == nil {
                changes.append("+\(key)=\(newValue.stringValue ?? "")")
            }
        }
        return changes.isEmpty ? nil : changes.joined(separator: "; ")
    }

    // MARK: - Reroute Strategy

    /// Find an alternative tool that can handle the same intent.
    private func findAlternativeTool(for call: ToolCall, excluding toolName: String) -> ToolCall? {
        guard let router = intelligentRouter else { return nil }

        // Build a description of what the tool was trying to do
        let description = call.arguments.values.compactMap(\.stringValue).joined(separator: " ")
        guard !description.isEmpty else { return nil }

        // Query the intelligent router for alternative tools
        let candidates = router.route(message: description)
        guard let alternative = candidates.first(where: { $0.toolName != toolName && $0.score > 0.2 }) else {
            return nil
        }

        // Create a new tool call with the alternative tool name but same arguments
        return ToolCall(name: alternative.toolName, arguments: call.arguments)
    }

    // MARK: - Auth Refresh

    /// Hook for refreshing authentication tokens. Currently logs intent for future OAuth integration.
    private func refreshAuthIfPossible(for toolName: String) {
        BiscuitsLog.assistant.info("Auth refresh requested for tool: \(toolName) (hook for future OAuth integration)")
    }

    // MARK: - Pattern Learning

    private func lookupKnownFix(errorCode: String, toolName: String) -> HealingPattern? {
        guard let db = database else { return nil }
        return try? db.dbPool.read { db in
            try HealingPattern
                .filter(Column("errorCode") == errorCode)
                .filter(Column("toolName") == toolName)
                .order(Column("successCount").desc)
                .fetchOne(db)
        }
    }

    private func recordHealingOutcome(errorCode: String, toolName: String, strategy: HealingStrategy, success: Bool, fix: String? = nil) {
        guard let db = database else { return }
        do {
            try db.dbPool.write { db in
                if var existing = try HealingPattern
                    .filter(Column("errorCode") == errorCode)
                    .filter(Column("toolName") == toolName)
                    .filter(Column("strategy") == strategy.rawValue)
                    .fetchOne(db) {
                    if success { existing.successCount += 1 } else { existing.failCount += 1 }
                    existing.lastUsed = Date()
                    try existing.update(db)
                } else {
                    var pattern = HealingPattern(errorCode: errorCode, toolName: toolName, strategy: strategy, fix: fix)
                    if success { pattern.successCount = 1 } else { pattern.failCount = 1 }
                    pattern.lastUsed = Date()
                    try pattern.insert(db)
                }
            }
        } catch {
            BiscuitsLog.storage.error("Failed to record healing pattern: \(error.localizedDescription)")
        }
    }

    private func logHealingEvent(call: ToolCall, errorClass: HealingErrorClass, strategy: HealingStrategy, outcome: Bool, attempts: Int) {
        eventStore?.log(AgentEvent(
            type: .healingEvent,
            level: .userFacing,
            toolName: call.name,
            outputStatus: outcome,
            metadata: [
                "errorClass": errorClass.rawValue,
                "strategy": strategy.rawValue,
                "attempts": "\(attempts)",
                "outcome": outcome ? "healed" : "exhausted"
            ]
        ))
    }
}
