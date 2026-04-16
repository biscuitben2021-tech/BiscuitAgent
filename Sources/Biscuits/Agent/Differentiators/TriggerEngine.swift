import Foundation
import GRDB

// MARK: - Trigger Engine
// Background polling engine that evaluates trigger conditions and dispatches actions.

actor TriggerEngine {
    private let database: AgentDatabase
    private let eventStore: AgentEventStore?
    private let workflowOrchestrator: WorkflowOrchestrator?
    private let toolRouter: AssistantToolRouter?
    private var pollingTask: Task<Void, Never>?
    private var isRunning = false

    /// Metric store for threshold evaluation. External systems push values via updateMetric().
    private var latestMetrics: [String: Double] = [:]

    init(database: AgentDatabase, eventStore: AgentEventStore? = nil,
         workflowOrchestrator: WorkflowOrchestrator? = nil, toolRouter: AssistantToolRouter? = nil) {
        self.database = database
        self.eventStore = eventStore
        self.workflowOrchestrator = workflowOrchestrator
        self.toolRouter = toolRouter
    }

    // MARK: - Metric Ingestion

    /// Push a metric value for threshold evaluation.
    func updateMetric(_ name: String, value: Double) {
        latestMetrics[name] = value
    }

    /// Read the latest value for a metric.
    func metricValue(for name: String) -> Double? {
        latestMetrics[name]
    }

    // MARK: - Lifecycle

    func start(interval: TimeInterval = 60) {
        guard !isRunning else { return }
        isRunning = true
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.evaluateAllTriggers()
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
        }
        BiscuitsLog.assistant.info("Trigger engine started (interval: \(Int(interval))s)")
    }

    func stop() {
        isRunning = false
        pollingTask?.cancel()
        pollingTask = nil
        BiscuitsLog.assistant.info("Trigger engine stopped")
    }

    // MARK: - CRUD

    func createTrigger(_ record: TriggerRecord) throws {
        try database.dbPool.write { db in try record.insert(db) }
    }

    func loadAll() throws -> [TriggerRecord] {
        try database.dbPool.read { db in try TriggerRecord.fetchAll(db) }
    }

    func loadEnabled() throws -> [TriggerRecord] {
        try database.dbPool.read { db in
            try TriggerRecord.filter(Column("enabled") == true).fetchAll(db)
        }
    }

    func update(_ record: TriggerRecord) throws {
        try database.dbPool.write { db in try record.update(db) }
    }

    func delete(id: String) throws {
        try database.dbPool.write { db in _ = try TriggerRecord.deleteOne(db, key: id) }
    }

    func setEnabled(_ enabled: Bool, id: String) throws {
        try database.dbPool.write { db in
            try db.execute(sql: "UPDATE triggers SET enabled = ? WHERE id = ?", arguments: [enabled, id])
        }
    }

    // MARK: - Evaluation Loop

    private func evaluateAllTriggers() async {
        guard let triggers = try? loadEnabled(), !triggers.isEmpty else { return }

        for trigger in triggers {
            guard checkCooldown(trigger) else { continue }
            guard let condition = trigger.condition else { continue }

            if evaluateCondition(condition) {
                await dispatchAction(trigger)
                markFired(trigger)
            }
        }
    }

    // MARK: - Condition Evaluation

    private func evaluateCondition(_ condition: TriggerCondition) -> Bool {
        switch condition.type {
        case .schedule:
            return evaluateScheduleCondition(condition)
        case .threshold:
            return evaluateThreshold(condition)
        case .pattern:
            return evaluatePattern(condition)
        case .absence:
            return evaluateAbsence(condition)
        case .compound:
            guard let subs = condition.subConditions, !subs.isEmpty else { return false }
            return subs.allSatisfy { evaluateCondition($0) }
        }
    }

    private func evaluateScheduleCondition(_ condition: TriggerCondition) -> Bool {
        guard let cron = condition.value else { return false }
        // Simple cron matching: check if current time matches the schedule
        // Format: "minute hour dayOfMonth month dayOfWeek"
        let parts = cron.split(separator: " ").map(String.init)
        guard parts.count == 5 else { return false }

        let now = Calendar.current.dateComponents([.minute, .hour, .day, .month, .weekday], from: Date())
        let checks: [(String, Int?)] = [
            (parts[0], now.minute),
            (parts[1], now.hour),
            (parts[2], now.day),
            (parts[3], now.month),
            (parts[4], now.weekday)
        ]

        return checks.allSatisfy { pattern, value in
            guard let value else { return false }
            if pattern == "*" { return true }
            if let num = Int(pattern) { return num == value }
            // Handle ranges like "1-5"
            if pattern.contains("-") {
                let range = pattern.split(separator: "-").compactMap { Int($0) }
                if range.count == 2 { return value >= range[0] && value <= range[1] }
            }
            // Handle steps like "*/5"
            if pattern.hasPrefix("*/"), let step = Int(pattern.dropFirst(2)) {
                return step > 0 && value % step == 0
            }
            return false
        }
    }

    /// Evaluate a threshold condition against the latest metric value.
    private func evaluateThreshold(_ condition: TriggerCondition) -> Bool {
        guard let metric = condition.metric,
              let currentValue = latestMetrics[metric],
              let op = condition.op,
              let valueStr = condition.value else { return false }

        let threshold = Double(valueStr) ?? 0

        switch op {
        case .lessThan:     return currentValue < threshold
        case .greaterThan:  return currentValue > threshold
        case .equals:       return abs(currentValue - threshold) < 0.001
        case .notEquals:    return abs(currentValue - threshold) >= 0.001
        case .changedTo:    return abs(currentValue - threshold) < 0.001  // Fires when value reaches target
        case .changedFrom:  return abs(currentValue - threshold) >= 0.001
        case .contains, .notContains, .matches:
            return false  // String operators not applicable to numeric thresholds
        }
    }

    /// Evaluate a pattern condition by counting matching events in the time window.
    private func evaluatePattern(_ condition: TriggerCondition) -> Bool {
        guard let metric = condition.metric,
              let valueStr = condition.value,
              let threshold = Int(valueStr),
              let store = eventStore else { return false }

        // Count events matching the metric within the lookback window (default: 1 hour)
        let lookback: TimeInterval = 3600
        let since = Date().addingTimeInterval(-lookback)

        let allRecent = store.query(since: since, limit: 500)
        var matchCount = 0
        for event in allRecent {
            let nameMatch = event.toolName == metric
            let metaMatch = event.metadata?.contains(metric) ?? false
            if nameMatch || metaMatch {
                matchCount += 1
            }
        }

        return matchCount >= threshold
    }

    /// Evaluate an absence condition — fires if no matching event occurred by the deadline.
    private func evaluateAbsence(_ condition: TriggerCondition) -> Bool {
        guard let metric = condition.metric,
              let valueStr = condition.value,
              let store = eventStore else { return false }

        // Parse deadline hour from value (e.g., "18" for 6pm)
        guard let deadlineHour = Int(valueStr) else { return false }

        let now = Date()
        let calendar = Calendar.current
        let currentHour = calendar.component(.hour, from: now)

        // Only fire after the deadline hour has passed
        guard currentHour >= deadlineHour else { return false }

        // Check if any matching event occurred today
        let startOfDay = calendar.startOfDay(for: now)
        let todayRecent = store.query(since: startOfDay, limit: 500)
        var foundToday = false
        for event in todayRecent {
            let nameMatch = event.toolName == metric
            let metaMatch = event.metadata?.contains(metric) ?? false
            if nameMatch || metaMatch {
                foundToday = true
                break
            }
        }

        // Absence: fire if no matching events found today
        return !foundToday
    }

    // MARK: - Action Dispatch

    private func dispatchAction(_ trigger: TriggerRecord) async {
        guard let action = trigger.action else { return }

        switch action.type {
        case .notify:
            let message = resolveTemplate(action.messageTemplate ?? "Trigger '\(trigger.name)' fired", trigger: trigger)
            BiscuitsLog.assistant.info("Trigger '\(trigger.name)' fired: \(message)")

        case .workflow:
            if let workflowID = action.workflowID, let orchestrator = workflowOrchestrator {
                do {
                    if let workflow = try orchestrator.loadWorkflow(id: workflowID) {
                        let execution = await orchestrator.execute(workflow)
                        BiscuitsLog.assistant.info("Trigger '\(trigger.name)' executed workflow '\(workflow.name)': \(execution.status.rawValue)")
                    } else {
                        BiscuitsLog.assistant.error("Trigger '\(trigger.name)': workflow '\(workflowID)' not found")
                    }
                } catch {
                    BiscuitsLog.assistant.error("Trigger '\(trigger.name)' workflow failed: \(error.localizedDescription)")
                }
            } else {
                BiscuitsLog.assistant.info("Trigger '\(trigger.name)' fired: workflow dispatch (no orchestrator configured)")
            }

        case .realAction:
            if let toolName = action.toolName, let router = toolRouter {
                var toolArgs: [String: ToolValue] = [:]
                if let params = action.parameters {
                    for (key, value) in params {
                        toolArgs[key] = .string(resolveTemplate(value, trigger: trigger))
                    }
                }
                let call = ToolCall(name: toolName, arguments: toolArgs)
                let result = await router.execute(call)
                BiscuitsLog.assistant.info("Trigger '\(trigger.name)' executed action '\(toolName)': \(result.isError ? "error" : "success")")
            } else {
                BiscuitsLog.assistant.info("Trigger '\(trigger.name)' fired: real action (no router configured)")
            }

        case .memoryUpdate:
            BiscuitsLog.assistant.info("Trigger '\(trigger.name)' fired: memory update")

        case .generate:
            BiscuitsLog.assistant.info("Trigger '\(trigger.name)' fired: content generation")
        }

        eventStore?.log(AgentEvent(
            type: .triggerFired,
            level: .userFacing,
            toolName: trigger.name,
            outputStatus: true,
            metadata: [
                "actionType": action.type.rawValue,
                "source": trigger.sourceType
            ]
        ))
    }

    /// Resolve {{variable}} references in message templates.
    private func resolveTemplate(_ template: String, trigger: TriggerRecord) -> String {
        var resolved = template
        resolved = resolved.replacingOccurrences(of: "{{trigger.name}}", with: trigger.name)
        resolved = resolved.replacingOccurrences(of: "{{trigger.source}}", with: trigger.sourceType)

        // Replace metric references like {{metric:name}}
        let metricPattern = try? NSRegularExpression(pattern: "\\{\\{metric:([^}]+)\\}\\}")
        let nsTemplate = resolved as NSString
        let matches = metricPattern?.matches(in: resolved, range: NSRange(location: 0, length: nsTemplate.length)) ?? []
        for match in matches.reversed() {
            let fullRange = match.range
            let nameRange = match.range(at: 1)
            let metricName = nsTemplate.substring(with: nameRange)
            if let value = latestMetrics[metricName] {
                resolved = (resolved as NSString).replacingCharacters(in: fullRange, with: String(format: "%.2f", value))
            }
        }

        return resolved
    }

    // MARK: - Cooldown

    private func checkCooldown(_ trigger: TriggerRecord) -> Bool {
        guard let lastFired = trigger.lastFired else { return true }
        return Date().timeIntervalSince(lastFired) >= Double(trigger.cooldownSeconds)
    }

    private func markFired(_ trigger: TriggerRecord) {
        do {
            try database.dbPool.write { db in
                try db.execute(sql: "UPDATE triggers SET lastFired = ? WHERE id = ?", arguments: [Date(), trigger.id])
            }
        } catch {
            BiscuitsLog.storage.error("Failed to mark trigger as fired: \(error.localizedDescription)")
        }
    }
}
