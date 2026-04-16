import Foundation
import GRDB

// MARK: - Ambient Trigger Types

enum TriggerSourceType: String, Codable, CaseIterable {
    case financial, weather, email, calendar, rss, smartHome, webPage, api, schedule
}

enum TriggerConditionType: String, Codable {
    case threshold  // "AAPL drops below $150"
    case pattern    // "3 emails from same sender in 1 hour"
    case schedule   // "every Monday at 9am"
    case absence    // "if no exercise by 6pm"
    case compound   // Multiple conditions combined
}

enum TriggerOperator: String, Codable {
    case lessThan, greaterThan, equals, notEquals
    case contains, notContains, matches
    case changedTo, changedFrom
}

struct TriggerCondition: Codable {
    let type: TriggerConditionType
    let metric: String?
    let op: TriggerOperator?
    let value: String?
    let subConditions: [TriggerCondition]?  // For compound conditions

    /// Simple threshold condition.
    static func threshold(metric: String, op: TriggerOperator, value: String) -> TriggerCondition {
        TriggerCondition(type: .threshold, metric: metric, op: op, value: value, subConditions: nil)
    }

    /// Cron-style schedule condition.
    static func schedule(cron: String) -> TriggerCondition {
        TriggerCondition(type: .schedule, metric: "cron", op: .equals, value: cron, subConditions: nil)
    }

    /// Compound (AND) condition.
    static func compound(_ conditions: [TriggerCondition]) -> TriggerCondition {
        TriggerCondition(type: .compound, metric: nil, op: nil, value: nil, subConditions: conditions)
    }
}

enum TriggerActionType: String, Codable {
    case notify         // Push, email, SMS, Slack
    case workflow       // Run a cross-app workflow
    case realAction     // Execute via action bridge
    case memoryUpdate   // Update memory system
    case generate       // Generate content
}

struct TriggerAction: Codable {
    let type: TriggerActionType
    let channel: String?         // For notify: "push", "email", "sms", "slack"
    let messageTemplate: String? // Supports {{variable}} interpolation
    let workflowID: String?      // For workflow type
    let toolName: String?        // For realAction type
    let parameters: [String: String]?
}

// MARK: - Trigger Record (GRDB)

struct TriggerRecord: Identifiable, Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "triggers"

    let id: String
    var name: String
    var enabled: Bool
    let sourceType: String
    let conditionJSON: String
    let actionJSON: String
    var cooldownSeconds: Int
    var lastFired: Date?
    let createdAt: Date

    init(name: String, source: TriggerSourceType, condition: TriggerCondition, action: TriggerAction, cooldownSeconds: Int = 300) {
        self.id = UUID().uuidString
        self.name = name
        self.enabled = true
        self.sourceType = source.rawValue
        self.conditionJSON = (try? String(data: JSONEncoder().encode(condition), encoding: .utf8)) ?? "{}"
        self.actionJSON = (try? String(data: JSONEncoder().encode(action), encoding: .utf8)) ?? "{}"
        self.cooldownSeconds = cooldownSeconds
        self.lastFired = nil
        self.createdAt = Date()
    }

    var condition: TriggerCondition? {
        guard let data = conditionJSON.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(TriggerCondition.self, from: data)
    }

    var action: TriggerAction? {
        guard let data = actionJSON.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(TriggerAction.self, from: data)
    }

    var source: TriggerSourceType? { TriggerSourceType(rawValue: sourceType) }
}
