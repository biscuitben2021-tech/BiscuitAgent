import Foundation

// MARK: - Standard Tool Interface
// Translates the TypeScript ToolInput/ToolOutput from the design spec (06-core-tools.md)
// into Swift types. Every core tool and skill conforms to this interface.

/// Context injected into every tool invocation.
struct AgentToolContext {
    let userID: String
    let memoryContext: [MemoryEntry]
    let activePersona: String?
    let parentWorkflowID: String?

    static let empty = AgentToolContext(userID: "default", memoryContext: [], activePersona: nil, parentWorkflowID: nil)
}

/// Placeholder for memory entries until the memory system is built (Phase 3).
struct MemoryEntry: Codable, Equatable {
    let id: UUID
    let type: MemoryType
    let content: String
    let confidence: Double
    let lastAccessed: Date

    enum MemoryType: String, Codable {
        case episodic, semantic, procedural, relational
    }
}

/// Structured input to any agent tool.
struct AgentToolInput {
    let toolName: String
    let parameters: [String: ToolValue]
    let context: AgentToolContext
}

/// Structured output from any agent tool.
struct AgentToolOutput {
    let success: Bool
    let data: ToolOutputData
    let error: AgentToolError?
    let metadata: AgentToolMetadata

    /// Convenience initializer for successful results.
    static func success(_ data: ToolOutputData, metadata: AgentToolMetadata) -> AgentToolOutput {
        AgentToolOutput(success: true, data: data, error: nil, metadata: metadata)
    }

    /// Convenience initializer for errors.
    static func failure(_ error: AgentToolError, metadata: AgentToolMetadata) -> AgentToolOutput {
        AgentToolOutput(success: false, data: .empty, error: error, metadata: metadata)
    }
}

/// Typed wrapper for tool output data.
enum ToolOutputData {
    case text(String)
    case json(ToolJSON)
    case binary(Data, mimeType: String)
    case list([ToolOutputData])
    case empty

    /// Extract as plain text, converting if needed.
    var asText: String {
        switch self {
        case .text(let s): return s
        case .json(let j): return j.description
        case .binary(_, let mime): return "[Binary data: \(mime)]"
        case .list(let items): return items.map(\.asText).joined(separator: "\n")
        case .empty: return ""
        }
    }
}

/// Lightweight JSON wrapper that avoids `Any`.
enum ToolJSON: CustomStringConvertible, Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case null
    case array([ToolJSON])
    case object([String: ToolJSON])

    var description: String {
        switch self {
        case .string(let s): return "\"\(s)\""
        case .number(let n): return n.truncatingRemainder(dividingBy: 1) == 0 ? String(Int(n)) : String(n)
        case .bool(let b): return b ? "true" : "false"
        case .null: return "null"
        case .array(let a): return "[\(a.map(\.description).joined(separator: ", "))]"
        case .object(let o):
            let pairs = o.sorted(by: { $0.key < $1.key }).map { "\"\($0.key)\": \($0.value.description)" }
            return "{\(pairs.joined(separator: ", "))}"
        }
    }

    /// Convert to a Foundation-compatible dictionary/array for JSON serialization.
    var foundationValue: Any {
        switch self {
        case .string(let s): return s
        case .number(let n): return n
        case .bool(let b): return b
        case .null: return NSNull()
        case .array(let a): return a.map(\.foundationValue)
        case .object(let o): return o.mapValues(\.foundationValue)
        }
    }
}

/// Structured error from a tool invocation.
struct AgentToolError: Codable, Equatable {
    let code: String
    let message: String
    let retryable: Bool
    let suggestedFix: String?

    static func transient(_ message: String) -> AgentToolError {
        AgentToolError(code: "TRANSIENT", message: message, retryable: true, suggestedFix: nil)
    }
    static func permanent(_ message: String, fix: String? = nil) -> AgentToolError {
        AgentToolError(code: "PERMANENT", message: message, retryable: false, suggestedFix: fix)
    }
    static func auth(_ message: String) -> AgentToolError {
        AgentToolError(code: "AUTH_EXPIRED", message: message, retryable: true, suggestedFix: "Refresh credentials")
    }
    static func rateLimited(_ message: String) -> AgentToolError {
        AgentToolError(code: "RATE_LIMITED", message: message, retryable: true, suggestedFix: "Wait and retry")
    }
    static func notFound(_ message: String) -> AgentToolError {
        AgentToolError(code: "NOT_FOUND", message: message, retryable: false, suggestedFix: "Try alternative query")
    }
}

/// Metadata about a tool invocation.
struct AgentToolMetadata: Codable, Equatable {
    let tokensUsed: Int
    let durationMs: Double
    let toolVersion: String
    let costEstimate: Double?

    static func measured(start: Date, toolVersion: String = "1.0.0", tokens: Int = 0, cost: Double? = nil) -> AgentToolMetadata {
        AgentToolMetadata(
            tokensUsed: tokens,
            durationMs: Date().timeIntervalSince(start) * 1000,
            toolVersion: toolVersion,
            costEstimate: cost
        )
    }
}
