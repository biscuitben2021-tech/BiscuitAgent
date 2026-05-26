import Foundation
import GRDB

/// Append-only log of every outbound network event the agent makes. Foundation
/// for the Phase 1 observability → Phase 3 chokepoint → Phase 4 UI stack.
///
/// Stored independently from `AgentDatabase` so audit trail survives even if
/// the main agent DB is corrupted or reset. Writes are synchronous via GRDB's
/// `DatabasePool` (already thread-safe); callers invoke `record*` from any
/// context without await.
///
/// The log intentionally does NOT capture query strings, request/response
/// bodies, or headers — those commonly carry bearer tokens. See
/// `EgressEntry` for the full schema.
// MARK: - Concurrency
// `@unchecked Sendable` is correct because:
//  - `dbPool: DatabasePool?` is `let`-bound after init and GRDB's pool
//    is internally thread-safe across read/write closures.
//  - `sessionID: String` is `let`-bound after init.
//  - There is no in-memory mutable state on this class outside GRDB.
// All mutation goes through GRDB's `DatabasePool` which serializes
// writers internally; reads use the read pool.
final class EgressLog: @unchecked Sendable {
    /// Truncate a URL path to `max` Unicode scalars, preferring to cut at
    /// a path separator ("/") so percent-escape and multi-byte boundaries
    /// aren't split. Falls back to `prefix` when no separator is near the
    /// cap. (See L1 fix.)
    fileprivate static func truncatePath(_ path: String, max: Int) -> String {
        guard path.count > max else { return path }
        let prefix = path.prefix(max)
        if let idx = prefix.lastIndex(of: "/") {
            return String(path[path.startIndex..<idx])
        }
        return String(prefix)
    }

    static let shared = EgressLog()

    let sessionID: String
    private let dbPool: DatabasePool?

    private init() {
        self.sessionID = UUID().uuidString
        let dbPath = BiscuitsStorage.directory(named: "v2/Security")
            .appendingPathComponent("egress.db").path
        do {
            let pool = try DatabasePool(path: dbPath)
            try Self.migrate(pool: pool)
            self.dbPool = pool
            BiscuitsLog.security.info("EgressLog ready at \(dbPath, privacy: .public), session=\(self.sessionID, privacy: .public)")

            // Enforce retention policy on startup. The settings store hasn't
            // necessarily loaded yet, so use the SecurityPolicy default (30d)
            // unless it has already been populated. 0 = retain forever.
            let days = SecurityPolicy.shared.egressLogRetentionDays
            if days > 0 {
                let cutoff = Date().addingTimeInterval(-Double(days) * 86400)
                do {
                    try pool.write { db in
                        try db.execute(
                            sql: "DELETE FROM egress_log WHERE timestamp < ?",
                            arguments: [cutoff]
                        )
                    }
                } catch {
                    BiscuitsLog.security.error("EgressLog retention purge failed: \(String(describing: error), privacy: .public)")
                }
            }
        } catch {
            BiscuitsLog.security.error("EgressLog init failed: \(String(describing: error), privacy: .public)")
            self.dbPool = nil
        }
    }

    private static func migrate(pool: DatabasePool) throws {
        var m = DatabaseMigrator()
        m.registerMigration("createEgressLog") { db in
            try db.create(table: "egress_log") { t in
                t.primaryKey("id", .text).notNull()
                t.column("timestamp", .datetime).notNull()
                t.column("session_id", .text).notNull()
                t.column("conversation_id", .text)
                t.column("scheme", .text).notNull()
                t.column("host", .text).notNull()
                t.column("port", .integer)
                t.column("path", .text)
                t.column("method", .text)
                t.column("tool", .text).notNull()
                t.column("bytes_up", .integer)
                t.column("bytes_down", .integer)
                t.column("duration_ms", .double)
                t.column("result_code", .integer)
                t.column("risk", .text).notNull()
                t.column("error_message", .text)
                t.column("metadata", .text)
            }
            try db.create(index: "idx_egress_timestamp", on: "egress_log", columns: ["timestamp"])
            try db.create(index: "idx_egress_session", on: "egress_log", columns: ["session_id"])
            try db.create(index: "idx_egress_host", on: "egress_log", columns: ["host"])
            try db.create(index: "idx_egress_conversation", on: "egress_log", columns: ["conversation_id"])
        }
        try m.migrate(pool)
    }

    // MARK: - Recording

    func record(_ entry: EgressEntry) {
        // BUG FIX: removed dead `return` that disabled ALL egress logging.
        // The old "temporarily disabled while we narrow down a UI-render
        // regression" early return silently zeroed every audit-trail write,
        // defeating the entire purpose of this subsystem. SQLite writes are
        // already dispatched off the caller's thread (Task.detached below),
        // so they cannot block the UI.
        guard SecurityPolicy.shared.egressLoggingEnabled else { return }
        guard let pool = dbPool else { return }
        // Dispatch the SQLite write off the caller's thread. Many call sites
        // are @MainActor (VMBrowserApp, CustomHTTPToolBridge, gateway adapters
        // that hop back to main after the async URLSession resumes); blocking
        // main on `pool.write` while other writers hold the lock can freeze
        // the UI under burst tool activity.
        Task.detached(priority: .utility) {
            do {
                try pool.write { db in
                    try db.execute(sql: """
                        INSERT INTO egress_log (id, timestamp, session_id, conversation_id,
                            scheme, host, port, path, method, tool, bytes_up, bytes_down,
                            duration_ms, result_code, risk, error_message, metadata)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """, arguments: [
                            entry.id.uuidString,
                            entry.timestamp,
                            entry.sessionID,
                            entry.conversationID,
                            entry.scheme,
                            entry.host,
                            entry.port,
                            entry.path.map(Redactor.scrub),
                            entry.method,
                            Redactor.scrub(entry.tool),
                            entry.bytesUp,
                            entry.bytesDown,
                            entry.durationMs,
                            entry.resultCode,
                            entry.risk.rawValue,
                            entry.errorMessage.map {
                                Redactor.scrubOrRedactSensitiveText(
                                    $0,
                                    replacement: "[REDACTED — possible secret in egress error]"
                                )
                            },
                            entry.metadata.map {
                                Redactor.scrubOrRedactSensitiveText(
                                    $0,
                                    replacement: "[REDACTED — possible secret in egress metadata]"
                                )
                            }
                        ])
                }
            } catch {
                BiscuitsLog.security.error("EgressLog.record failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    func recordHTTP(
        request: URLRequest,
        response: URLResponse?,
        bytesUp: Int?,
        bytesDown: Int?,
        tool: String,
        conversationID: String?,
        durationMs: Double,
        risk: EgressRisk,
        error: Error?
    ) {
        guard let url = request.url else { return }
        let comp = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let http = response as? HTTPURLResponse
        let rawPath = comp?.path ?? ""
        // Truncate on a path separator rather than a raw character count so
        // we never slice through the middle of a `%NN` percent-escape or a
        // UTF-8 multi-byte sequence. Falls back to the plain prefix if no
        // separator exists within the cap. (Fix for L1.)
        let path: String? = rawPath.isEmpty ? nil : Self.truncatePath(rawPath, max: 200)
        let host = comp?.host ?? ""
        let effectiveRisk = Self.elevateIfUnallowlisted(risk: risk, host: host)
        record(EgressEntry(
            id: UUID(),
            timestamp: Date(),
            sessionID: sessionID,
            conversationID: conversationID,
            scheme: comp?.scheme ?? "",
            host: host,
            port: comp?.port,
            path: path,
            method: request.httpMethod ?? "GET",
            tool: tool,
            bytesUp: bytesUp,
            bytesDown: bytesDown,
            durationMs: durationMs,
            resultCode: http?.statusCode,
            risk: effectiveRisk,
            errorMessage: error?.localizedDescription,
            metadata: nil
        ))
    }

    func recordConnection(
        host: String,
        port: Int?,
        scheme: String,
        method: String,
        tool: String,
        conversationID: String?,
        risk: EgressRisk,
        bytesUp: Int? = nil,
        bytesDown: Int? = nil,
        durationMs: Double? = nil,
        resultCode: Int? = nil,
        error: Error? = nil,
        metadata: [String: String]? = nil
    ) {
        let meta = metadata.flatMap { dict -> String? in
            guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]) else { return nil }
            return String(data: data, encoding: .utf8)
        }
        let effectiveRisk = Self.elevateIfUnallowlisted(risk: risk, host: host)
        record(EgressEntry(
            id: UUID(),
            timestamp: Date(),
            sessionID: sessionID,
            conversationID: conversationID,
            scheme: scheme,
            host: host,
            port: port,
            path: nil,
            method: method,
            tool: tool,
            bytesUp: bytesUp,
            bytesDown: bytesDown,
            durationMs: durationMs,
            resultCode: resultCode,
            risk: effectiveRisk,
            errorMessage: error?.localizedDescription,
            metadata: meta
        ))
    }

    /// Phase 3 chokepoint hook: when the user has configured a domain allowlist,
    /// outbound connections to hosts not on the list are tagged as `.elevated`
    /// in the log. This is a passive audit signal — the Phase 4 UI will surface
    /// these entries so the user can spot unexpected destinations after the
    /// fact. The matrix + `AssistantToolRouter.requiresApproval` handles the
    /// active side (forcing confirmation pre-dispatch).
    private static func elevateIfUnallowlisted(risk: EgressRisk, host: String) -> EgressRisk {
        guard DomainAllowlist.shared.isActive else { return risk }
        switch risk {
        case .tool, .gateway, .email, .mcp:
            if host.isEmpty { return risk }
            return DomainAllowlist.shared.allowsHost(host) ? risk : .elevated
        default:
            return risk
        }
    }

    // MARK: - Querying (used by Phase 4 UI)

    func recent(limit: Int = 200, sessionID: String? = nil, conversationID: String? = nil) -> [EgressEntry] {
        guard let pool = dbPool else { return [] }
        var clauses: [String] = []
        var args: [DatabaseValueConvertible?] = []
        if let s = sessionID { clauses.append("session_id = ?"); args.append(s) }
        if let c = conversationID { clauses.append("conversation_id = ?"); args.append(c) }
        let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
        let sql = "SELECT * FROM egress_log \(whereSQL) ORDER BY timestamp DESC LIMIT ?"
        args.append(limit)

        do {
            return try pool.read { db in
                let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args))
                return rows.compactMap(Self.entry(from:))
            }
        } catch {
            BiscuitsLog.security.error("EgressLog.recent failed: \(String(describing: error), privacy: .public)")
            return []
        }
    }

    func uniqueHosts(sessionID: String? = nil) -> [String] {
        guard let pool = dbPool else { return [] }
        do {
            return try pool.read { db in
                if let s = sessionID {
                    return try String.fetchAll(
                        db,
                        sql: "SELECT DISTINCT host FROM egress_log WHERE session_id = ? ORDER BY host",
                        arguments: [s]
                    )
                } else {
                    return try String.fetchAll(
                        db,
                        sql: "SELECT DISTINCT host FROM egress_log ORDER BY host"
                    )
                }
            }
        } catch {
            BiscuitsLog.security.error("EgressLog.uniqueHosts failed: \(String(describing: error), privacy: .public)")
            return []
        }
    }

    func purge(olderThan date: Date) {
        guard let pool = dbPool else { return }
        do {
            try pool.write { db in
                try db.execute(
                    sql: "DELETE FROM egress_log WHERE timestamp < ?",
                    arguments: [date]
                )
            }
        } catch {
            BiscuitsLog.security.error("EgressLog.purge failed: \(String(describing: error), privacy: .public)")
        }
    }

    private static func entry(from row: Row) -> EgressEntry? {
        guard let idStr: String = row["id"], let id = UUID(uuidString: idStr) else { return nil }
        let riskRaw: String = row["risk"] ?? EgressRisk.unclassified.rawValue
        return EgressEntry(
            id: id,
            timestamp: row["timestamp"] ?? Date(),
            sessionID: row["session_id"] ?? "",
            conversationID: row["conversation_id"],
            scheme: row["scheme"] ?? "",
            host: row["host"] ?? "",
            port: row["port"],
            path: row["path"],
            method: row["method"],
            tool: row["tool"] ?? "",
            bytesUp: row["bytes_up"],
            bytesDown: row["bytes_down"],
            durationMs: row["duration_ms"],
            resultCode: row["result_code"],
            risk: EgressRisk(rawValue: riskRaw) ?? .unclassified,
            errorMessage: row["error_message"],
            metadata: row["metadata"]
        )
    }
}

// MARK: - URLSession convenience

extension URLSession {
    /// Drop-in replacement for `data(for:)` that records every outbound call to
    /// `EgressLog` so the audit UI sees gateway-adapter / browser-fetch traffic.
    /// The SQLite write is already off the main actor via `Task.detached(...)`
    /// inside `EgressLog.record`, so this wrapper is safe to use from any
    /// caller without UI-render impact.
    func loggedData(
        for request: URLRequest,
        tool: String,
        conversationID: String? = nil,
        risk: EgressRisk = .tool
    ) async throws -> (Data, URLResponse) {
        let start = Date()
        do {
            let (data, response) = try await self.data(for: request)
            EgressLog.shared.recordHTTP(
                request: request,
                response: response,
                bytesUp: request.httpBody?.count,
                bytesDown: data.count,
                tool: tool,
                conversationID: conversationID,
                durationMs: Date().timeIntervalSince(start) * 1000,
                risk: risk,
                error: nil
            )
            return (data, response)
        } catch {
            EgressLog.shared.recordHTTP(
                request: request,
                response: nil,
                bytesUp: request.httpBody?.count,
                bytesDown: 0,
                tool: tool,
                conversationID: conversationID,
                durationMs: Date().timeIntervalSince(start) * 1000,
                risk: risk,
                error: error
            )
            throw error
        }
    }
}
