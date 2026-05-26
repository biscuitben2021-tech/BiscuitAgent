import Foundation
import GRDB

// MARK: - Platform Session Store
// Maps (platform, platformUserID) pairs to Biscuits Conversation IDs.
// Enables cross-platform session continuity — the same user always resumes
// their conversation regardless of which platform they message from.

actor PlatformSessionStore {
    private let database: AgentDatabase

    /// Shared formatter that preserves fractional seconds so a round-trip of
    /// `Date()` survives with sub-second precision. The default
    /// `ISO8601DateFormatter()` strips fractional seconds, which would tie
    /// every `INSERT ON CONFLICT DO UPDATE` on a busy connection to the
    /// same second-precision string — making `ORDER BY last_active DESC`
    /// tie-break arbitrarily on rapid back-to-back messages. The
    /// `.withFractionalSeconds` option encodes milliseconds, which is
    /// enough granularity to stably order high-traffic gateway sessions.
    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    init(database: AgentDatabase) {
        self.database = database
    }

    // MARK: - Queries

    /// Look up the conversation ID for a platform user.
    func conversationID(platform: String, userID: String) throws -> UUID? {
        try database.dbPool.read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT conversation_id FROM platform_sessions
                WHERE platform = ? AND platform_user_id = ?
                """, arguments: [platform, userID])
            return row.flatMap { UUID(uuidString: $0["conversation_id"]) }
        }
    }

    /// Link a platform user to a conversation. Updates if already linked.
    func link(platform: String, userID: String, conversationID: UUID, displayName: String? = nil) throws {
        try database.dbPool.write { db in
            let now = Self.isoFormatter.string(from: Date())
            try db.execute(sql: """
                INSERT INTO platform_sessions (platform, platform_user_id, conversation_id, user_display_name, created_at, last_active)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(platform, platform_user_id)
                DO UPDATE SET conversation_id = excluded.conversation_id,
                              user_display_name = COALESCE(excluded.user_display_name, platform_sessions.user_display_name),
                              last_active = excluded.last_active
                """, arguments: [
                    platform, userID, conversationID.uuidString,
                    displayName,
                    now,
                    now
                ])
        }
    }

    /// Update the last active timestamp for a session.
    func touch(platform: String, userID: String) throws {
        try database.dbPool.write { db in
            try db.execute(sql: """
                UPDATE platform_sessions SET last_active = ? WHERE platform = ? AND platform_user_id = ?
                """, arguments: [Self.isoFormatter.string(from: Date()), platform, userID])
        }
    }

    /// Remove a session mapping (e.g., when user sends /new).
    func unlink(platform: String, userID: String) throws {
        try database.dbPool.write { db in
            try db.execute(sql: """
                DELETE FROM platform_sessions WHERE platform = ? AND platform_user_id = ?
                """, arguments: [platform, userID])
        }
    }

    /// Find all platform sessions linked to a conversation.
    func sessions(forConversation conversationID: UUID) throws -> [PlatformSession] {
        try database.dbPool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT * FROM platform_sessions WHERE conversation_id = ?
                """, arguments: [conversationID.uuidString])
            return rows.compactMap { PlatformSession(row: $0) }
        }
    }

    /// All active sessions across all platforms.
    func allSessions() throws -> [PlatformSession] {
        try database.dbPool.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM platform_sessions ORDER BY last_active DESC")
            return rows.compactMap { PlatformSession(row: $0) }
        }
    }
}

// MARK: - Platform Session Model

struct PlatformSession: Equatable {
    let platform: String
    let platformUserID: String
    let conversationID: UUID
    let userDisplayName: String?
    let createdAt: Date
    let lastActive: Date

    init?(row: Row) {
        guard let convIDStr = row["conversation_id"] as? String,
              let convID = UUID(uuidString: convIDStr) else { return nil }
        self.platform = row["platform"]
        self.platformUserID = row["platform_user_id"]
        self.conversationID = convID
        self.userDisplayName = row["user_display_name"]

        // Parse with fractional-seconds first (new format), fall back to
        // second-precision (legacy rows written before the precision fix).
        // Both formatters must agree on `.withInternetDateTime`; the
        // fractional one additionally tolerates millisecond suffixes.
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()

        func parse(_ s: String?) -> Date? {
            guard let s else { return nil }
            return withFractional.date(from: s) ?? plain.date(from: s)
        }
        self.createdAt = parse(row["created_at"] as? String) ?? Date()
        self.lastActive = parse(row["last_active"] as? String) ?? Date()
    }
}
