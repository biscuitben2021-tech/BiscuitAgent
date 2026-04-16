import Foundation
import GRDB

// MARK: - Search Hit

/// A single matching message returned from a conversation search. The sidebar
/// groups these by `conversationID` to render result previews per conversation.
struct SearchHit: Identifiable, Equatable {
    let conversationID: UUID
    let conversationTitle: String
    let messageID: UUID
    let role: MessageRole
    /// Snippet of the matching message with the matched terms highlighted via
    /// `<mark>…</mark>` (FTS5 `snippet()`). Plain text is fine to render — the
    /// sidebar strips the marks but the marker positions are useful when we
    /// want to bold matches in a future iteration.
    let snippet: String
    let timestamp: Date

    var id: String { "\(conversationID.uuidString)#\(messageID.uuidString)" }
}

// MARK: - Conversation Search Index

/// Lazy SQLite FTS5 index over every conversation's message content. Lives at
///
///   ~/Library/Application Support/Biscuits/v2/Conversations/search.db
///
/// The index is built on first call to `search()` by walking every JSON file
/// in `v2/Conversations/`. Subsequent saves stream through `index(_:)` so the
/// FTS table stays in sync without a full rebuild.
///
/// We deliberately avoid sharing the agent.db pool — conversation search is a
/// user-facing feature with strict latency goals (<100 ms typing-debounced),
/// and we don't want it contending with the agent's memory/event writes.
actor ConversationSearchIndex {
    static let shared = ConversationSearchIndex()

    private let dbPath: String
    private let conversationsDir: URL
    private var dbPool: DatabasePool?
    private var hasBuilt = false

    init(
        dbPath: String? = nil,
        conversationsDir: URL = BiscuitsStorage.directory(named: "v2/Conversations")
    ) {
        self.dbPath = dbPath ?? conversationsDir.appendingPathComponent("search.db").path
        self.conversationsDir = conversationsDir
    }

    // MARK: - Lazy database setup

    private func ensureDatabase() throws -> DatabasePool {
        if let dbPool { return dbPool }
        let dir = (dbPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let pool = try DatabasePool(path: dbPath, configuration: Configuration())
        try pool.write { db in
            // FTS5 virtual table. `conversation_id`, `message_id`, `role`, and
            // `timestamp` are UNINDEXED — they're stored alongside the searchable
            // `title`/`content` columns but never tokenized, so they don't bloat
            // the index but still come back from a single SELECT.
            try db.execute(sql: """
                CREATE VIRTUAL TABLE IF NOT EXISTS conversations_fts USING fts5(
                    conversation_id UNINDEXED,
                    message_id UNINDEXED,
                    role UNINDEXED,
                    title,
                    content,
                    timestamp UNINDEXED,
                    tokenize = 'unicode61 remove_diacritics 2'
                )
                """)
        }
        dbPool = pool
        return pool
    }

    // MARK: - Lazy build

    /// Walks every conversation JSON file on disk and inserts every message
    /// into the FTS table. Only runs once per process — incremental updates
    /// from `save()` keep things in sync after that.
    private func buildIndexIfNeeded() throws {
        if hasBuilt { return }
        let pool = try ensureDatabase()

        let files = (try? FileManager.default.contentsOfDirectory(
            at: conversationsDir,
            includingPropertiesForKeys: nil,
            options: .skipsHiddenFiles
        )) ?? []
        let jsonFiles = files.filter { $0.pathExtension == "json" }

        try pool.write { db in
            // Wipe-and-rebuild — cheaper than reconciling, and only happens once.
            try db.execute(sql: "DELETE FROM conversations_fts")
            let decoder = BiscuitsStorage.makeDecoder()
            for file in jsonFiles {
                guard let data = try? Data(contentsOf: file),
                      let conv = try? decoder.decode(Conversation.self, from: data)
                else { continue }
                try Self.insertMessages(conv, into: db)
            }
        }
        hasBuilt = true
    }

    // MARK: - Public API

    /// Adds or refreshes a conversation in the index. Cheap enough to call
    /// from every `ConversationStore.save()`.
    func index(_ conversation: Conversation) {
        do {
            let pool = try ensureDatabase()
            try pool.write { db in
                try Self.deleteConversation(id: conversation.id, in: db)
                try Self.insertMessages(conversation, into: db)
            }
        } catch {
            BiscuitsLog.storage.error("ConversationSearchIndex.index failed: \(error.localizedDescription)")
        }
    }

    /// Removes a conversation from the index when it's deleted on disk.
    func remove(id: UUID) {
        do {
            let pool = try ensureDatabase()
            try pool.write { db in
                try Self.deleteConversation(id: id, in: db)
            }
        } catch {
            BiscuitsLog.storage.error("ConversationSearchIndex.remove failed: \(error.localizedDescription)")
        }
    }

    /// Run a search. Returns at most `limit` hits ordered by relevance (FTS5
    /// `bm25` ranking, lower scores first). Empty queries short-circuit to an
    /// empty result so the UI can debounce without paying SQL cost.
    func search(query: String, limit: Int = 50) -> [SearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        do {
            try buildIndexIfNeeded()
            let pool = try ensureDatabase()
            return try pool.read { db in
                // Tokenize the user's query into a prefix-match FTS5 pattern
                // ("foo bar" -> "foo* bar*"). This makes the field feel like an
                // incremental search instead of forcing whole-word matches.
                guard let pattern = FTS5Pattern(matchingAllPrefixesIn: trimmed) else {
                    return []
                }

                let rows = try Row.fetchAll(db, sql: """
                    SELECT
                        conversation_id,
                        message_id,
                        role,
                        title,
                        snippet(conversations_fts, 4, '<mark>', '</mark>', '…', 12) AS snippet,
                        timestamp,
                        bm25(conversations_fts) AS rank
                    FROM conversations_fts
                    WHERE conversations_fts MATCH ?
                    ORDER BY rank
                    LIMIT ?
                    """, arguments: [pattern, limit])

                let isoFormatter = ISO8601DateFormatter()
                isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                let isoFormatterFallback = ISO8601DateFormatter()

                return rows.compactMap { row -> SearchHit? in
                    guard
                        let convIDString: String = row["conversation_id"],
                        let convID = UUID(uuidString: convIDString),
                        let msgIDString: String = row["message_id"],
                        let msgID = UUID(uuidString: msgIDString),
                        let roleString: String = row["role"],
                        let role = MessageRole(rawValue: roleString)
                    else { return nil }

                    let title: String = row["title"] ?? "Untitled"
                    let snippet: String = row["snippet"] ?? ""
                    let timestampString: String = row["timestamp"] ?? ""
                    let date = isoFormatter.date(from: timestampString)
                        ?? isoFormatterFallback.date(from: timestampString)
                        ?? Date.distantPast

                    return SearchHit(
                        conversationID: convID,
                        conversationTitle: title,
                        messageID: msgID,
                        role: role,
                        snippet: snippet,
                        timestamp: date
                    )
                }
            }
        } catch {
            BiscuitsLog.storage.error("ConversationSearchIndex.search failed: \(error.localizedDescription)")
            return []
        }
    }

    // MARK: - Internal SQL helpers

    private static func deleteConversation(id: UUID, in db: Database) throws {
        try db.execute(
            sql: "DELETE FROM conversations_fts WHERE conversation_id = ?",
            arguments: [id.uuidString]
        )
    }

    private static func insertMessages(_ conv: Conversation, into db: Database) throws {
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for msg in conv.messages {
            let text = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            // Skip empty bodies — they're either tool stubs the user can't read
            // or system markers, and they only pollute results.
            guard !text.isEmpty else { continue }
            try db.execute(sql: """
                INSERT INTO conversations_fts
                    (conversation_id, message_id, role, title, content, timestamp)
                VALUES (?, ?, ?, ?, ?, ?)
                """, arguments: [
                    conv.id.uuidString,
                    msg.id.uuidString,
                    msg.role.rawValue,
                    conv.title,
                    text,
                    isoFormatter.string(from: msg.timestamp)
                ])
        }
    }
}
