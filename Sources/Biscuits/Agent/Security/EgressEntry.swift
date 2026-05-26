import Foundation

/// Classification of an outbound network call. Used by the UI to filter noise
/// and to drive future policy (Phase 3: require confirmation for .tool /
/// .gateway writes to non-allowlisted hosts).
enum EgressRisk: String, Codable, Sendable, CaseIterable {
    case unclassified
    case llm
    case mcp
    case tool
    case gateway
    case email
    case infrastructure
    case elevated
}

/// Immutable record of one outbound network event. Persisted to
/// ~/.biscuits/v2/Security/egress.db (or Application Support pre-setup).
///
/// Never stores: query strings, request/response bodies, headers. Tokens in
/// query strings would make this log a credential honeypot.
struct EgressEntry: Codable, Identifiable, Sendable {
    let id: UUID
    let timestamp: Date
    let sessionID: String
    let conversationID: String?
    let scheme: String
    let host: String
    let port: Int?
    let path: String?
    let method: String?
    let tool: String
    let bytesUp: Int?
    let bytesDown: Int?
    let durationMs: Double?
    let resultCode: Int?
    let risk: EgressRisk
    let errorMessage: String?
    let metadata: String?

    var displayHost: String {
        if let port, port != 80, port != 443 {
            return "\(host):\(port)"
        }
        return host
    }
}
