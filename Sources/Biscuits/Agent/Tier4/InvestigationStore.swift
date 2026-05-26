// InvestigationStore.swift — durable background-task records (Tier 4
// substrate per tooladd4-22-4:16plan.md §"Cross-cutting infrastructure").
//
// Shared state for every Tier 4 long-running agent: investigations,
// scrape campaigns, receipt watchers, fuzz jobs, vision watchers.
// Each row is a single `Investigation` that survives app restarts.
// The daemon scheduler reads `next_run_at` to decide when to fire;
// individual Tier 4 tools mutate status/findings via the actor methods.
//
// Schema (one GRDB table, created on first actor init):
//   id TEXT PRIMARY KEY
//   kind TEXT         — 'investigation' | 'scrape' | 'receipt_watch' | 'fuzz' | 'vision_watch' | …
//   status TEXT       — 'scheduled' | 'running' | 'paused' | 'completed' | 'cancelled'
//   name TEXT
//   brief TEXT
//   sources_json TEXT — opaque JSON blob of {sources, query shape, …}
//   started_at REAL   — unix-time seconds
//   last_run_at REAL
//   next_run_at REAL
//   interval_seconds INTEGER
//   fire_count INTEGER DEFAULT 0
//   signal_threshold INTEGER DEFAULT 1
//   max_runtime_days INTEGER
//   metadata_json TEXT
//   result_subgraph_id TEXT   — FK to SubgraphMemoryStore subgraphID
//   cost_budget_usd REAL
//   cost_spent_usd REAL DEFAULT 0
//   created_at REAL

import Foundation
import GRDB

/// Status values that every Tier 4 durable job transitions through.
enum InvestigationStatus: String, Codable {
    case scheduled
    case running
    case paused
    case completed
    case cancelled
}

/// Coarse type of a Tier 4 job, so the dispatcher can route fires to
/// the right handler.
enum InvestigationKind: String, Codable {
    case investigation
    case scrape
    case receiptWatch = "receipt_watch"
    case fuzz
    case visionWatch = "vision_watch"
    case formFiller = "form_filler"
    case refactor
    case other
}

/// Durable record for one long-running agent job.
struct Investigation: Codable, Equatable {
    let id: String
    var kind: InvestigationKind
    var status: InvestigationStatus
    var name: String
    var brief: String?
    /// JSON-serialized sources/config. Shape is kind-specific — kept opaque
    /// at this layer so a scrape and an investigation can share the schema.
    var sourcesJSON: String?
    var startedAt: Date
    var lastRunAt: Date?
    var nextRunAt: Date?
    var intervalSeconds: Int?
    var fireCount: Int
    var signalThreshold: Int
    var maxRuntimeDays: Int?
    var metadataJSON: String?
    var resultSubgraphID: String?
    var costBudgetUSD: Double?
    var costSpentUSD: Double
    var createdAt: Date
}

/// Actor-isolated CRUD over the `investigations` GRDB table. Creates the
/// table on first init (idempotent) to avoid coupling to `AgentDatabase`
/// migrations — keeps Tier 4 substrate changes self-contained.
actor InvestigationStore {
    private let dbPool: DatabasePool

    init(database: AgentDatabase) async throws {
        self.dbPool = database.dbPool
        try await ensureSchema()
    }

    private func ensureSchema() async throws {
        try await dbPool.write { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS investigations (
                    id TEXT PRIMARY KEY NOT NULL,
                    kind TEXT NOT NULL,
                    status TEXT NOT NULL,
                    name TEXT NOT NULL,
                    brief TEXT,
                    sources_json TEXT,
                    started_at REAL NOT NULL,
                    last_run_at REAL,
                    next_run_at REAL,
                    interval_seconds INTEGER,
                    fire_count INTEGER NOT NULL DEFAULT 0,
                    signal_threshold INTEGER NOT NULL DEFAULT 1,
                    max_runtime_days INTEGER,
                    metadata_json TEXT,
                    result_subgraph_id TEXT,
                    cost_budget_usd REAL,
                    cost_spent_usd REAL NOT NULL DEFAULT 0,
                    created_at REAL NOT NULL
                )
            """)
            try db.execute(sql:
                "CREATE INDEX IF NOT EXISTS idx_investigations_status ON investigations(status)")
            try db.execute(sql:
                "CREATE INDEX IF NOT EXISTS idx_investigations_next_run ON investigations(next_run_at)")
        }
    }

    // MARK: - CRUD

    /// Insert a new investigation. Returns the record as persisted.
    @discardableResult
    func create(_ inv: Investigation) throws -> Investigation {
        try dbPool.write { db in
            try db.execute(sql: """
                INSERT INTO investigations
                (id, kind, status, name, brief, sources_json, started_at, last_run_at,
                 next_run_at, interval_seconds, fire_count, signal_threshold,
                 max_runtime_days, metadata_json, result_subgraph_id,
                 cost_budget_usd, cost_spent_usd, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [
                inv.id, inv.kind.rawValue, inv.status.rawValue, inv.name, inv.brief,
                inv.sourcesJSON, inv.startedAt.timeIntervalSince1970,
                inv.lastRunAt?.timeIntervalSince1970, inv.nextRunAt?.timeIntervalSince1970,
                inv.intervalSeconds, inv.fireCount, inv.signalThreshold,
                inv.maxRuntimeDays, inv.metadataJSON, inv.resultSubgraphID,
                inv.costBudgetUSD, inv.costSpentUSD, inv.createdAt.timeIntervalSince1970
            ])
        }
        return inv
    }

    func get(id: String) throws -> Investigation? {
        try dbPool.read { db in
            Self.decode(row: try Row.fetchOne(
                db,
                sql: "SELECT * FROM investigations WHERE id = ?",
                arguments: [id]
            ))
        }
    }

    /// List all investigations matching a status filter (nil == all).
    func list(status: InvestigationStatus? = nil) throws -> [Investigation] {
        try dbPool.read { db in
            let rows: [Row]
            if let s = status {
                rows = try Row.fetchAll(db,
                    sql: "SELECT * FROM investigations WHERE status = ? ORDER BY created_at DESC",
                    arguments: [s.rawValue])
            } else {
                rows = try Row.fetchAll(db,
                    sql: "SELECT * FROM investigations ORDER BY created_at DESC")
            }
            return rows.compactMap(Self.decode(row:))
        }
    }

    /// Return investigations whose `next_run_at` is in the past and that
    /// are still in `.scheduled` or `.running` state. Used by the daemon
    /// dispatcher to pick up due jobs.
    func fetchDue(now: Date = Date()) throws -> [Investigation] {
        try dbPool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT * FROM investigations
                WHERE (status = 'scheduled' OR status = 'running')
                  AND next_run_at IS NOT NULL
                  AND next_run_at <= ?
                ORDER BY next_run_at ASC
            """, arguments: [now.timeIntervalSince1970])
            return rows.compactMap(Self.decode(row:))
        }
    }

    func updateStatus(id: String, status: InvestigationStatus) throws {
        try dbPool.write { db in
            try db.execute(
                sql: "UPDATE investigations SET status = ? WHERE id = ?",
                arguments: [status.rawValue, id]
            )
        }
    }

    /// Record a successful fire: increment `fire_count`, bump `last_run_at`,
    /// and advance `next_run_at` by `interval_seconds` if the job is
    /// recurring. Returns the new state.
    @discardableResult
    func recordFire(id: String, now: Date = Date()) throws -> Investigation? {
        try dbPool.write { db in
            guard let inv = Self.decode(row: try Row.fetchOne(
                db,
                sql: "SELECT * FROM investigations WHERE id = ?",
                arguments: [id]
            )) else { return nil }
            let nextRun: Date?
            if let interval = inv.intervalSeconds, interval > 0 {
                nextRun = now.addingTimeInterval(TimeInterval(interval))
            } else {
                nextRun = nil
            }
            try db.execute(sql: """
                UPDATE investigations
                SET last_run_at = ?, next_run_at = ?, fire_count = fire_count + 1
                WHERE id = ?
            """, arguments: [now.timeIntervalSince1970,
                             nextRun?.timeIntervalSince1970, id])
            return Self.decode(row: try Row.fetchOne(
                db,
                sql: "SELECT * FROM investigations WHERE id = ?",
                arguments: [id]
            ))
        }
    }

    func cancel(id: String) throws {
        try updateStatus(id: id, status: .cancelled)
    }

    func pause(id: String) throws {
        try updateStatus(id: id, status: .paused)
    }

    /// Increment the USD spend against an investigation's budget.
    /// Returns the new total.
    @discardableResult
    func addSpend(id: String, usd: Double) throws -> Double {
        try dbPool.write { db in
            try db.execute(sql: """
                UPDATE investigations
                SET cost_spent_usd = cost_spent_usd + ?
                WHERE id = ?
            """, arguments: [usd, id])
            // BUG FIX: previously, if the UPDATE didn't match any row (id
            // not found) we'd silently return 0 — the caller had no way
            // to know the spend wasn't recorded, which would make the
            // CostGovernor's budget enforcement quietly ineffective. Throw
            // when the id doesn't resolve so the caller can surface it.
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT cost_spent_usd FROM investigations WHERE id = ?",
                arguments: [id]
            ) else {
                throw NSError(domain: "InvestigationStore", code: 2,
                              userInfo: [NSLocalizedDescriptionKey:
                                         "investigation \(id) not found; spend not recorded"])
            }
            return (row["cost_spent_usd"] as Double?) ?? 0
        }
    }

    // MARK: - Decoder

    private static func decode(row: Row?) -> Investigation? {
        guard let r = row else { return nil }
        guard let id: String = r["id"],
              let kindRaw: String = r["kind"],
              let statusRaw: String = r["status"],
              let name: String = r["name"],
              let startedAtT: Double = r["started_at"],
              let createdAtT: Double = r["created_at"] else {
            return nil
        }
        return Investigation(
            id: id,
            kind: InvestigationKind(rawValue: kindRaw) ?? .other,
            status: InvestigationStatus(rawValue: statusRaw) ?? .scheduled,
            name: name,
            brief: r["brief"],
            sourcesJSON: r["sources_json"],
            startedAt: Date(timeIntervalSince1970: startedAtT),
            lastRunAt: (r["last_run_at"] as Double?).map { Date(timeIntervalSince1970: $0) },
            nextRunAt: (r["next_run_at"] as Double?).map { Date(timeIntervalSince1970: $0) },
            intervalSeconds: r["interval_seconds"],
            fireCount: r["fire_count"] ?? 0,
            signalThreshold: r["signal_threshold"] ?? 1,
            maxRuntimeDays: r["max_runtime_days"],
            metadataJSON: r["metadata_json"],
            resultSubgraphID: r["result_subgraph_id"],
            costBudgetUSD: r["cost_budget_usd"],
            costSpentUSD: r["cost_spent_usd"] ?? 0,
            createdAt: Date(timeIntervalSince1970: createdAtT)
        )
    }
}
