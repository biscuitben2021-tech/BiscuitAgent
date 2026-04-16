import Foundation
import Combine
import GRDB

// MARK: - Event Types

/// Categories of events the agent system logs.
enum AgentEventType: String, Codable, DatabaseValueConvertible {
    case userMessage
    case toolCall
    case toolResult
    case memoryAccess
    case skillInvocation
    case healingEvent
    case triggerFired
    case workflowExecution
    case permissionCheck
    case error
    case critique
    /// One model call (LLM completion). Used to record per-turn usage —
    /// input/output tokens plus prompt-cache creation/read counts so the
    /// audit panel can show cache hit rate.
    case apiCall
}

/// Log levels matching the design spec (07-infrastructure.md).
enum EventLogLevel: String, Codable, DatabaseValueConvertible {
    case userFacing   // Activity feed visible to user
    case debug        // Technical logs for troubleshooting
    case audit        // Compliance-grade logs
    case skillEngine  // Structured data for skill learning
}

// MARK: - Event Record

/// A single structured event. Stored in SQLite via GRDB.
struct AgentEvent: Identifiable, Codable, Equatable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "events"

    let id: String
    let type: AgentEventType
    let level: EventLogLevel
    let timestamp: Date
    let toolName: String?
    let inputHash: String?
    let outputStatus: Bool?
    let durationMs: Double?
    let tokensUsed: Int?
    let cost: Double?
    let errorCode: String?
    let metadata: String?  // JSON-encoded [String: String]
    /// Conversation that produced this event, if any. Lets the activity panel jump back
    /// to the chat that triggered a tool call.
    let conversationID: String?
    /// Assistant message that requested this tool call (the message carrying `toolCalls`).
    let messageID: String?

    init(
        type: AgentEventType,
        level: EventLogLevel = .debug,
        toolName: String? = nil,
        inputHash: String? = nil,
        outputStatus: Bool? = nil,
        durationMs: Double? = nil,
        tokensUsed: Int? = nil,
        cost: Double? = nil,
        errorCode: String? = nil,
        metadata: [String: String]? = nil,
        conversationID: String? = nil,
        messageID: String? = nil
    ) {
        self.id = UUID().uuidString
        self.type = type
        self.level = level
        self.timestamp = Date()
        self.toolName = toolName
        self.inputHash = inputHash
        self.outputStatus = outputStatus
        self.durationMs = durationMs
        self.tokensUsed = tokensUsed
        self.cost = cost
        self.errorCode = errorCode
        if let metadata {
            self.metadata = try? String(data: JSONEncoder().encode(metadata), encoding: .utf8)
        } else {
            self.metadata = nil
        }
        self.conversationID = conversationID
        self.messageID = messageID
    }
}

// MARK: - Event Store

/// Persists and queries agent events. Thread-safe via GRDB's connection pool.
/// `@unchecked Sendable` because the embedded Combine subject is internally synchronized
/// but isn't itself `Sendable`-conforming.
final class AgentEventStore: @unchecked Sendable {
    private let db: AgentDatabase

    /// Combine publisher that fires each time a new event is logged. Subscribers
    /// (e.g. AgentActivityPanel) get live updates without polling.
    let eventPublisher = PassthroughSubject<AgentEvent, Never>()

    init(database: AgentDatabase) {
        self.db = database
    }

    /// Log a single event.
    ///
    /// Privacy gate (spec #18): incognito conversations leave no audit trail —
    /// the event is silently dropped (no DB insert, no publisher fanout) so the
    /// activity panel and any subscribers see nothing. Ephemeral conversations
    /// still log normally; only `.incognito` zeroes the AgentEventStore.
    func log(_ event: AgentEvent) {
        if PrivacyRegistry.shared.isIncognito(idString: event.conversationID) {
            return
        }
        do {
            try db.dbPool.write { db in
                try event.insert(db)
            }
        } catch {
            BiscuitsLog.storage.error("Failed to log event: \(error.localizedDescription)")
        }
        eventPublisher.send(event)
    }

    /// Log a tool call with its output.
    func logToolCall(
        toolName: String,
        output: AgentToolOutput,
        level: EventLogLevel = .debug,
        conversationID: String? = nil,
        messageID: String? = nil
    ) {
        let event = AgentEvent(
            type: .toolCall,
            level: level,
            toolName: toolName,
            outputStatus: output.success,
            durationMs: output.metadata.durationMs,
            tokensUsed: output.metadata.tokensUsed,
            cost: output.metadata.costEstimate,
            errorCode: output.error?.code,
            conversationID: conversationID,
            messageID: messageID
        )
        log(event)
    }

    /// Query events by type and/or date range.
    func query(
        type: AgentEventType? = nil,
        level: EventLogLevel? = nil,
        since: Date? = nil,
        limit: Int = 100
    ) -> [AgentEvent] {
        do {
            return try db.dbPool.read { db in
                var query = AgentEvent.all()
                if let type { query = query.filter(Column("type") == type.rawValue) }
                if let level { query = query.filter(Column("level") == level.rawValue) }
                if let since { query = query.filter(Column("timestamp") >= since) }
                return try query
                    .order(Column("timestamp").desc)
                    .limit(limit)
                    .fetchAll(db)
            }
        } catch {
            BiscuitsLog.storage.error("Failed to query events: \(error.localizedDescription)")
            return []
        }
    }

    /// Get user-facing activity feed.
    func recentActivity(limit: Int = 50) -> [AgentEvent] {
        query(level: .userFacing, limit: limit)
    }

    /// Aggregate tool call statistics since a given date.
    func toolCallStats(since: Date) -> [String: ToolCallStats] {
        do {
            return try db.dbPool.read { db in
                let rows = try Row.fetchAll(db, sql: """
                    SELECT toolName,
                           COUNT(*) as callCount,
                           SUM(CASE WHEN outputStatus = 1 THEN 1 ELSE 0 END) as successCount,
                           AVG(durationMs) as avgDuration,
                           SUM(COALESCE(tokensUsed, 0)) as totalTokens,
                           SUM(COALESCE(cost, 0)) as totalCost
                    FROM events
                    WHERE type = 'toolCall' AND timestamp >= ? AND toolName IS NOT NULL
                    GROUP BY toolName
                    """, arguments: [since])

                var stats: [String: ToolCallStats] = [:]
                for row in rows {
                    let name: String = row["toolName"]
                    stats[name] = ToolCallStats(
                        callCount: row["callCount"],
                        successCount: row["successCount"],
                        avgDurationMs: row["avgDuration"],
                        totalTokens: row["totalTokens"],
                        totalCost: row["totalCost"]
                    )
                }
                return stats
            }
        } catch {
            BiscuitsLog.storage.error("Failed to compute tool stats: \(error.localizedDescription)")
            return [:]
        }
    }

    /// Prune old events based on retention policy.
    func pruneEvents(olderThan date: Date, level: EventLogLevel? = nil) {
        do {
            try db.dbPool.write { db in
                var sql = "DELETE FROM events WHERE timestamp < ?"
                var args: [DatabaseValueConvertible] = [date]
                if let level {
                    sql += " AND level = ?"
                    args.append(level.rawValue)
                }
                try db.execute(sql: sql, arguments: StatementArguments(args))
            }
        } catch {
            BiscuitsLog.storage.error("Failed to prune events: \(error.localizedDescription)")
        }
    }
}

/// Aggregated statistics for a single tool.
struct ToolCallStats: Codable, Equatable {
    let callCount: Int
    let successCount: Int
    let avgDurationMs: Double
    let totalTokens: Int
    let totalCost: Double

    var successRate: Double {
        callCount > 0 ? Double(successCount) / Double(callCount) : 0
    }
}
