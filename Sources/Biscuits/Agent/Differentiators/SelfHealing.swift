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

// MARK: - Concurrency
// `SelfHealingExecutor` holds two mutable cross-thread fields (`skillEvolver`
// and `activeSkillIDs`). It is not actor-isolated because callers from many
// concurrency domains (the workflow orchestrator's TaskGroup, the trigger
// engine actor, AssistantService on @MainActor) all dispatch through
// `executeWithHealing(_:using:)`. Both mutable fields are guarded by
// `stateLock` (NSLock) — every accessor must enter the lock. The lock is
// only held for the duration of the get/set; no work runs under the lock.
// The `let`-bound dependencies (database, eventStore, intelligentRouter)
// are immutable after init and rely on their own internal synchronization
// (GRDB DatabasePool, internally-sync PassthroughSubject, @MainActor router).
final class SelfHealingExecutor: @unchecked Sendable {
    private let database: AgentDatabase?
    private let eventStore: AgentEventStore?
    private let intelligentRouter: IntelligentToolRouter?

    /// Budget constraints from design spec.
    private let maxRetries = 3
    private let maxStrategyChanges = 2
    private let totalBudgetSeconds: TimeInterval = 60

    // Guards `_skillEvolver` and `_activeSkillIDs`.
    private let stateLock = NSLock()

    private var _skillEvolver: SkillEvolver?
    private var _activeSkillIDs: [UUID] = []

    /// Optional SkillEvolver reference. When set, the executor triggers skill
    /// evolution (FIX mode) when recovery fails and a skill was involved.
    /// Wired by SelfLearningCoordinator during setup. The reference is read
    /// and written from multiple concurrency domains, so accesses go through
    /// `stateLock`.
    var skillEvolver: SkillEvolver? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _skillEvolver }
        set { stateLock.lock(); defer { stateLock.unlock() }; _skillEvolver = newValue }
    }

    /// IDs of skills that were consulted during the current task. Set by
    /// AssistantService when skills are retrieved for the current turn.
    /// Reads and writes are serialized through `stateLock`.
    var activeSkillIDs: [UUID] {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _activeSkillIDs }
        set { stateLock.lock(); defer { stateLock.unlock() }; _activeSkillIDs = newValue }
    }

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
        // Track already-tried alternative tool names so `.reroute` doesn't
        // retry the same failing alternative repeatedly.
        var triedToolNames: Set<String> = [call.name]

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
                // Try to find an alternative tool via the intelligent router,
                // excluding all previously-tried tools.
                if let alternative = findAlternativeTool(for: call, excluding: triedToolNames) {
                    triedToolNames.insert(alternative.name)
                    currentCall = alternative
                    result = await router.execute(currentCall)
                } else {
                    // No untried alternative found, retry original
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
            } else if currentStrategy == .reroute {
                // Cycle back to .retry so reroute doesn't lock in forever
                currentStrategy = .retry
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
        // BUG FIX: take an atomic snapshot of both fields under the lock to
        // avoid an interleaved write changing one but not the other between
        // reads. (Two separate lock-guarded reads would expose a TOCTOU.)
        let (evolverSnapshot, failedSkillSnapshot): (SkillEvolver?, UUID?) = {
            stateLock.lock()
            defer { stateLock.unlock() }
            return (_skillEvolver, _activeSkillIDs.first)
        }()
        if let evolver = evolverSnapshot, let failedSkillID = failedSkillSnapshot {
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

        // BUG FIX (HIGH-8): The fix string is now structural-only
        // ("changed:key" / "added:key") — no values are persisted, so there
        // is no cross-conversation value to re-inject. The stored fix
        // serves as a hint that a particular argument key was implicated in
        // the prior healing, but the actual transform for THIS call is
        // re-derived below from THIS call's `errorMessage` and arguments.
        // Legacy "key=value" entries (from before this fix) are silently
        // ignored — they may still exist on disk but are not applied.
        if let knownFix = lookupKnownFix(errorCode: HealingErrorClass.wrongFormat.rawValue, toolName: call.name),
           let fix = knownFix.fix, !fix.isEmpty {
            // Hint-only: log which key the prior healing changed, but DO NOT
            // re-inject any value (would leak cross-conversation data).
            BiscuitsLog.assistant.debug("SelfHealing: prior fix hint for \(call.name): \(fix, privacy: .public)")
        }

        // Date format fixes
        // BUG FIX: previous operator precedence parsed as
        // `(lower.contains("date") && lower.contains("format")) || lower.contains("invalid date")`
        // which is what we want, but the lack of parens made intent ambiguous —
        // keep behaviour, just bracket explicitly.
        if (lower.contains("date") && lower.contains("format")) || lower.contains("invalid date") {
            // BUG FIX: year-less input formats ("MMMM d", "MMM d") parse with
            // the default year (typically 1, mapped to 2000) producing
            // "2000-04-10" for "April 10" — guaranteed to fail any future-
            // dated booking. Inject the current year before reformatting.
            let currentYear = Calendar.current.component(.year, from: Date())
            for (key, value) in newArgs {
                if let str = value.stringValue, (key.contains("date") || key.contains("time")) {
                    // Try common date reformatting: "April 10" -> "2026-04-10", strip time zones, etc.
                    let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.contains("-") && trimmed.count <= 20 {
                        // Attempt ISO format
                        let formatter = DateFormatter()
                        formatter.dateFormat = "yyyy-MM-dd"
                        formatter.locale = Locale(identifier: "en_US_POSIX")
                        let yearLessFormats: Set<String> = ["MMMM d", "MMM d"]
                        for inputFormat in ["MMMM d", "MMM d", "MM/dd/yyyy", "M/d/yyyy", "dd/MM/yyyy"] {
                            let parser = DateFormatter()
                            parser.dateFormat = inputFormat
                            parser.locale = Locale(identifier: "en_US_POSIX")
                            if var date = parser.date(from: trimmed) {
                                if yearLessFormats.contains(inputFormat) {
                                    // Replace the default year with the current year.
                                    var comps = Calendar.current.dateComponents([.year, .month, .day], from: date)
                                    comps.year = currentYear
                                    if let adjusted = Calendar.current.date(from: comps) {
                                        date = adjusted
                                    }
                                }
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
            // BUG FIX: previous code used Swift's String.range(of:options:)
            // which returns only the full match range and discards capture
            // groups, then split that string by non-alphanumerics and took
            // `.last` — which often returns "" (the trailing empty component
            // from a closing quote). Use NSRegularExpression so we can read
            // capture group 1 directly. Parse out field name from messages
            // like "missing field: 'name'" or "required parameter foo".
            if let regex = try? NSRegularExpression(pattern: "(?:missing|required)\\s+(?:field|parameter)?:?\\s*'?([a-z_][a-z0-9_]*)'?", options: []) {
                let nsLower = lower as NSString
                if let match = regex.firstMatch(in: lower, range: NSRange(location: 0, length: nsLower.length)),
                   match.numberOfRanges >= 2 {
                    let captureRange = match.range(at: 1)
                    if captureRange.location != NSNotFound {
                        let fieldName = nsLower.substring(with: captureRange)
                        if !fieldName.isEmpty && newArgs[fieldName] == nil {
                            newArgs[fieldName] = .string("")  // Add empty value to pass validation
                        }
                    }
                }
            }
        }

        return ToolCall(id: call.id, name: call.name, arguments: newArgs)
    }

    /// Describe what changed between original and transformed call for learning.
    ///
    /// BUG FIX (HIGH-8): the previous implementation persisted the new VALUE
    /// (e.g. `"apiKey=sk-1234"`) into the `healing_patterns.fix` SQLite
    /// column. That string is then re-injected verbatim into a future failing
    /// call's arguments by `transformParameters` — keyed only by
    /// `(errorCode, toolName)`, NOT by conversation or user. A failed
    /// `email_send` in one conversation could heal a failed `email_send` in
    /// a different conversation by leaking the first conversation's email
    /// body / subject / recipient. Record only the structural transform
    /// (the key that was added or changed, plus a "trimmed"/"added"
    /// descriptor), never the literal value. The cross-conversation lookup
    /// path now carries no payload.
    private func describeTransform(original: ToolCall, transformed: ToolCall) -> String? {
        var changes: [String] = []
        for (key, newValue) in transformed.arguments {
            if let oldValue = original.arguments[key] {
                if oldValue != newValue {
                    changes.append("changed:\(key)")
                }
            } else {
                changes.append("added:\(key)")
            }
        }
        return changes.isEmpty ? nil : changes.joined(separator: "; ")
    }

    // MARK: - Reroute Strategy

    /// Find an alternative tool that can handle the same intent, excluding
    /// all tool names that have already been tried.
    private func findAlternativeTool(for call: ToolCall, excluding triedNames: Set<String>) -> ToolCall? {
        guard let router = intelligentRouter else { return nil }

        // Build a description of what the tool was trying to do
        let description = call.arguments.values.compactMap(\.stringValue).joined(separator: " ")
        guard !description.isEmpty else { return nil }

        // Query the intelligent router for alternative tools
        let candidates = router.route(message: description)
        guard let alternative = candidates.first(where: { !triedNames.contains($0.toolName) && $0.score > 0.2 }) else {
            return nil
        }

        // Create a new tool call with the alternative tool name but same arguments.
        // Preserving `call.id` is critical: the ID is what OpenAI uses to match
        // tool results back to the originating tool_call in the assistant message.
        // A fresh UUID here would cause OpenAI's Chat Completions API to reject
        // the next turn with "tool_call_id X not found in 'tool_calls' of previous message".
        return ToolCall(id: call.id, name: alternative.toolName, arguments: call.arguments)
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
