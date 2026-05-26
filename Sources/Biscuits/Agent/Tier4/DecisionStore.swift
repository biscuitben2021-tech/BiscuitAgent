// DecisionStore.swift — durable ADR-style record of consequential agent
// decisions (Tier 4 substrate per tooladd4-22-4:16plan.md §4.12).
//
// Schema (one GRDB table, created on first actor init):
//   id TEXT PRIMARY KEY
//   prompt TEXT NOT NULL
//   alternatives_json TEXT NOT NULL   — [{label, reason}]
//   chosen TEXT NOT NULL
//   reasoning TEXT NOT NULL
//   consequences_json TEXT            — [{observedAt, note, outcome}]
//   timestamp REAL NOT NULL
//   embedding_blob BLOB               — cached NLEmbedding vector
//   conversation_id TEXT
//
// Encryption-at-rest:
//   GRDB doesn't encrypt per-row. Reasoning + consequences may contain
//   sensitive material ("chose X because customer Y's PII constraint") so
//   we run those columns through `SettingsEncryption` (AES-256-GCM under
//   the per-device master key) before INSERT and decrypt on SELECT. The
//   vector embedding is a lossy projection of the prompt and is stored
//   in the clear so `decision_recall` can run without decryption cost on
//   every retrieval.

import Foundation
import GRDB
import NaturalLanguage

/// One alternative the agent considered.
struct DecisionAlternative: Codable, Equatable {
    let label: String
    let reason: String
}

/// One downstream outcome, added after the decision was made.
struct DecisionConsequence: Codable, Equatable {
    let observedAt: Date
    let note: String
    /// 'positive' | 'neutral' | 'negative' — free-form.
    let outcome: String
}

/// A single decision record.
struct Decision: Codable, Equatable {
    let id: String
    let prompt: String
    let alternatives: [DecisionAlternative]
    let chosen: String
    let reasoning: String
    var consequences: [DecisionConsequence]
    let timestamp: Date
    let conversationID: String?
    /// Not round-tripped through the wire model for JSON tool output; only
    /// the store owns this.
    var embedding: [Float]?

    init(id: String = UUID().uuidString,
         prompt: String,
         alternatives: [DecisionAlternative],
         chosen: String,
         reasoning: String,
         consequences: [DecisionConsequence] = [],
         timestamp: Date = Date(),
         conversationID: String? = nil,
         embedding: [Float]? = nil) {
        self.id = id
        self.prompt = prompt
        self.alternatives = alternatives
        self.chosen = chosen
        self.reasoning = reasoning
        self.consequences = consequences
        self.timestamp = timestamp
        self.conversationID = conversationID
        self.embedding = embedding
    }
}

/// Search hit returned by `recall`.
struct DecisionRecall {
    let decision: Decision
    let similarity: Double
}

actor DecisionStore {
    private let dbPool: DatabasePool
    /// Vector store used to compute + look up embeddings. Optional — if nil,
    /// `recall` falls back to simple substring ranking.
    private weak var vectorStore: MemoryVectorStore?

    /// On-device NLEmbedding for building query vectors. Safe to instantiate
    /// lazily inside the actor; never held on a main-thread critical path.
    private let embedding: NLEmbedding?

    init(database: AgentDatabase, vectorStore: MemoryVectorStore? = nil) async throws {
        self.dbPool = database.dbPool
        self.vectorStore = vectorStore
        self.embedding = NLEmbedding.sentenceEmbedding(for: .english)
        try await ensureSchema()
    }

    private func ensureSchema() async throws {
        try await dbPool.write { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS decisions (
                    id TEXT PRIMARY KEY NOT NULL,
                    prompt TEXT NOT NULL,
                    alternatives_json TEXT NOT NULL,
                    chosen TEXT NOT NULL,
                    reasoning TEXT NOT NULL,
                    consequences_json TEXT,
                    timestamp REAL NOT NULL,
                    embedding_blob BLOB,
                    conversation_id TEXT
                )
            """)
            try db.execute(sql:
                "CREATE INDEX IF NOT EXISTS idx_decisions_timestamp ON decisions(timestamp)")
        }
    }

    // MARK: - Public API

    @discardableResult
    func record(_ decision: Decision) throws -> Decision {
        var d = decision
        // Compute an embedding vector over (prompt + " " + chosen) so recall
        // surfaces both the question shape and the answer.
        if d.embedding == nil {
            d.embedding = embedOnDevice(d.prompt + " " + d.chosen)
        }
        // Encrypt the sensitive columns before INSERT. If encryption fails
        // (unlikely — master key missing), we persist the plaintext and log.
        let encReason = encryptField(d.reasoning) ?? d.reasoning
        let consJSON = (try? JSONEncoder().encode(d.consequences))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let encCons = encryptField(consJSON) ?? consJSON
        let altJSON = (try? JSONEncoder().encode(d.alternatives))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let encAlt = encryptField(altJSON) ?? altJSON
        let blob = d.embedding.flatMap { Self.floatsToData($0) }
        try dbPool.write { db in
            try db.execute(sql: """
                INSERT OR REPLACE INTO decisions
                (id, prompt, alternatives_json, chosen, reasoning,
                 consequences_json, timestamp, embedding_blob, conversation_id)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [
                d.id, d.prompt, encAlt, d.chosen, encReason,
                encCons, d.timestamp.timeIntervalSince1970,
                blob, d.conversationID
            ])
        }
        return d
    }

    func recordConsequence(decisionID: String,
                           consequence: DecisionConsequence) throws {
        try dbPool.write { db in
            guard let row = try Row.fetchOne(db,
                sql: "SELECT consequences_json FROM decisions WHERE id = ?",
                arguments: [decisionID]) else {
                throw NSError(domain: "DecisionStore", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "decision \(decisionID) not found"])
            }
            let stored: String = row["consequences_json"] ?? "[]"
            let plain = decryptField(stored) ?? stored
            // BUG FIX: previously a JSON decode failure silently dropped to
            // `[]`, which would overwrite EVERY prior consequence on the
            // next UPDATE. Audit-trail loss. Throw so the caller surfaces
            // the corruption; the decode itself is now a `do/catch` rather
            // than `try?` so the underlying error message is preserved.
            var list: [DecisionConsequence] = []
            if !plain.isEmpty {
                do {
                    list = try JSONDecoder().decode(
                        [DecisionConsequence].self,
                        from: Data(plain.utf8)
                    )
                } catch {
                    throw NSError(domain: "DecisionStore", code: 3, userInfo: [
                        NSLocalizedDescriptionKey:
                            "consequences_json for decision \(decisionID) is corrupt; refusing to overwrite (\(error.localizedDescription))"
                    ])
                }
            }
            list.append(consequence)
            // Encoding `[DecisionConsequence]` should never fail (Codable
            // synthesized over Date+String+String). Throw if it ever does
            // rather than silently emitting `[]` that would drop history.
            let updatedJSON: String
            do {
                let data = try JSONEncoder().encode(list)
                updatedJSON = String(data: data, encoding: .utf8) ?? ""
            } catch {
                throw NSError(domain: "DecisionStore", code: 4, userInfo: [
                    NSLocalizedDescriptionKey:
                        "failed to encode consequences list (\(error.localizedDescription))"
                ])
            }
            let enc = encryptField(updatedJSON) ?? updatedJSON
            try db.execute(sql:
                "UPDATE decisions SET consequences_json = ? WHERE id = ?",
                arguments: [enc, decisionID])
        }
    }

    /// Return the top-K decisions most similar to `query`. Falls back to
    /// timestamp-ordered list if no embeddings are available.
    func recall(query: String, limit: Int = 5) throws -> [DecisionRecall] {
        let all = try loadAll()
        // BUG FIX: previously a `force-unwrap on queryVec!` lived inside the
        // hot loop. Hoist into a `guard let` so we never carry the optional
        // through the loop body and so the compiler can prove the unwrap
        // can never crash here. Behaviour is unchanged.
        guard let queryVec = embedOnDevice(query) else {
            // Fall back: substring match against prompt/chosen.
            let lower = query.lowercased()
            let matches = all.filter {
                $0.prompt.lowercased().contains(lower) || $0.chosen.lowercased().contains(lower)
            }
            return Array(matches
                .sorted { $0.timestamp > $1.timestamp }
                .prefix(limit))
                .map { DecisionRecall(decision: $0, similarity: 0) }
        }
        var scored: [DecisionRecall] = []
        for d in all {
            guard let vec = d.embedding else { continue }
            let sim = Double(Self.cosine(queryVec, vec))
            scored.append(DecisionRecall(decision: d, similarity: sim))
        }
        scored.sort { $0.similarity > $1.similarity }
        return Array(scored.prefix(limit))
    }

    func list(since: Date? = nil) throws -> [Decision] {
        let all = try loadAll()
        guard let since else {
            return all.sorted { $0.timestamp > $1.timestamp }
        }
        return all
            .filter { $0.timestamp >= since }
            .sorted { $0.timestamp > $1.timestamp }
    }

    // MARK: - Internals

    private func loadAll() throws -> [Decision] {
        try dbPool.read { db in
            let rows = try Row.fetchAll(db,
                sql: "SELECT * FROM decisions ORDER BY timestamp DESC")
            return rows.compactMap(self.decode(row:))
        }
    }

    private func decode(row: Row) -> Decision? {
        guard let id: String = row["id"],
              let prompt: String = row["prompt"],
              let chosen: String = row["chosen"],
              let ts: Double = row["timestamp"] else {
            return nil
        }
        let altRaw: String = row["alternatives_json"] ?? "[]"
        let altDecrypted = decryptField(altRaw) ?? altRaw
        let alternatives = (try? JSONDecoder().decode(
            [DecisionAlternative].self,
            from: Data(altDecrypted.utf8)
        )) ?? []
        let reasonRaw: String = row["reasoning"] ?? ""
        let reasoning = decryptField(reasonRaw) ?? reasonRaw
        let consRaw: String = row["consequences_json"] ?? "[]"
        let consDecrypted = decryptField(consRaw) ?? consRaw
        let consequences = (try? JSONDecoder().decode(
            [DecisionConsequence].self,
            from: Data(consDecrypted.utf8)
        )) ?? []
        let blob: Data? = row["embedding_blob"]
        let embedding = blob.flatMap(Self.dataToFloats(_:))
        let conversationID: String? = row["conversation_id"]
        return Decision(
            id: id,
            prompt: prompt,
            alternatives: alternatives,
            chosen: chosen,
            reasoning: reasoning,
            consequences: consequences,
            timestamp: Date(timeIntervalSince1970: ts),
            conversationID: conversationID,
            embedding: embedding
        )
    }

    /// Encrypt a UTF-8 string with `SettingsEncryption`. `SettingsEncryption.encrypt`
    /// returns the original plaintext on failure (defence-in-depth: never
    /// lose data). The `?` return surface here is vestigial — kept for
    /// future override paths.
    private func encryptField(_ s: String) -> String? {
        guard !s.isEmpty else { return s }
        return SettingsEncryption.encrypt(s)
    }

    /// Decrypt — returns plaintext, or the original value if it isn't
    /// `ENC:`-prefixed (pre-encryption rows survive the migration).
    private func decryptField(_ s: String) -> String? {
        guard !s.isEmpty else { return s }
        let out = SettingsEncryption.decrypt(s)
        return out
    }

    // MARK: - Embeddings

    private func embedOnDevice(_ text: String) -> [Float]? {
        guard let embedding else { return nil }
        guard let vec = embedding.vector(for: text) else { return nil }
        return vec.map(Float.init)
    }

    private static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0; var na: Float = 0; var nb: Float = 0
        for i in 0..<a.count {
            dot += a[i] * b[i]
            na += a[i] * a[i]
            nb += b[i] * b[i]
        }
        let denom = (na.squareRoot() * nb.squareRoot())
        return denom > 0 ? dot / denom : 0
    }

    // BUG FIX (MED-8): the previous implementation stored Float bytes in
    // host byte order, so a SQLite DB migrated across architectures (e.g.
    // Apple Silicon → Intel) would silently decode garbage. Today the app
    // is macOS-only and Apple Silicon-dominant so the user-visible impact
    // is bounded, but it's a portability landmine. Pin serialization to
    // little-endian via `bitPattern` so the on-disk format is endian-
    // independent. Trailing bytes that aren't a multiple of `sizeof(Float)`
    // are silently dropped — same behaviour as before — but reads are now
    // bounded by the integer count, not a UnsafeBufferPointer trust.
    private static func floatsToData(_ f: [Float]) -> Data {
        var data = Data(capacity: f.count * MemoryLayout<UInt32>.size)
        for value in f {
            var bits = value.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { rawBuf in
                data.append(contentsOf: rawBuf)
            }
        }
        return data
    }

    private static func dataToFloats(_ d: Data) -> [Float] {
        let count = d.count / MemoryLayout<UInt32>.size
        guard count > 0 else { return [] }
        var out: [Float] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            let start = i * MemoryLayout<UInt32>.size
            let end = start + MemoryLayout<UInt32>.size
            var bits: UInt32 = 0
            d[start..<end].withUnsafeBytes { rawBuf in
                if let base = rawBuf.baseAddress {
                    // Read 4 bytes as little-endian UInt32, then byte-swap to host.
                    var raw: UInt32 = 0
                    memcpy(&raw, base, MemoryLayout<UInt32>.size)
                    bits = UInt32(littleEndian: raw)
                }
            }
            out.append(Float(bitPattern: bits))
        }
        return out
    }
}
