import XCTest
import GRDB
@testable import Biscuits

/// Tests for `DecisionStore` — focuses on the recent bug fixes:
///  - `recordConsequence` preserves prior data when JSON decode fails
///    (rather than silently overwriting with `[]`).
///  - `dataToFloats` returns `[]` on empty Data (the prior `baseAddress!`
///    crashed).
///  - `recall` hoists the query vector into a `guard let` (no force-unwrap
///    in the hot loop).
@MainActor
final class DecisionStoreTests: XCTestCase {

    private var tempDir: URL!
    private var database: AgentDatabase!
    private var store: DecisionStore!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let dbPath = tempDir.appendingPathComponent("agent.db").path
        database = try AgentDatabase(path: dbPath)
        store = try await DecisionStore(database: database)
    }

    override func tearDown() async throws {
        store = nil
        database = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    // MARK: - Basic round-trip

    func testRecordThenRecallReturnsTheDecision() async throws {
        let d = Decision(
            prompt: "Should I migrate to Postgres?",
            alternatives: [
                DecisionAlternative(label: "stay on SQLite", reason: "smaller"),
                DecisionAlternative(label: "migrate to Postgres", reason: "scale")
            ],
            chosen: "migrate to Postgres",
            reasoning: "Read load is doubling quarterly"
        )
        _ = try await store.record(d)

        let recall = try await store.recall(query: "Postgres migration", limit: 5)
        XCTAssertFalse(recall.isEmpty)
        XCTAssertEqual(recall.first?.decision.id, d.id)
        XCTAssertEqual(recall.first?.decision.chosen, "migrate to Postgres")
    }

    // MARK: - recordConsequence — recent fix: preserve prior data on decode failure

    func testRecordConsequencePreservesPriorConsequenceList() async throws {
        let d = Decision(
            prompt: "ship today or wait",
            alternatives: [DecisionAlternative(label: "ship", reason: "demo")],
            chosen: "ship",
            reasoning: "demo deadline"
        )
        _ = try await store.record(d)

        let first = DecisionConsequence(observedAt: Date(),
                                        note: "QA flagged perf regression",
                                        outcome: "negative")
        try await store.recordConsequence(decisionID: d.id, consequence: first)

        let second = DecisionConsequence(observedAt: Date().addingTimeInterval(60),
                                         note: "Hotfix shipped",
                                         outcome: "neutral")
        try await store.recordConsequence(decisionID: d.id, consequence: second)

        // Read back via `list` and inspect.
        let all = try await store.list()
        let found = all.first { $0.id == d.id }
        XCTAssertNotNil(found, "decision must persist")
        XCTAssertEqual(found?.consequences.count, 2,
                       "second recordConsequence must NOT overwrite the first (the recent fix)")
        XCTAssertEqual(found?.consequences.first?.note, "QA flagged perf regression")
        XCTAssertEqual(found?.consequences.last?.note, "Hotfix shipped")
    }

    func testRecordConsequenceThrowsOnMissingDecisionID() async throws {
        do {
            try await store.recordConsequence(
                decisionID: "nonexistent-id",
                consequence: DecisionConsequence(observedAt: Date(),
                                                 note: "x",
                                                 outcome: "neutral")
            )
            XCTFail("recordConsequence must throw when the decision id is unknown")
        } catch let error as NSError {
            XCTAssertEqual(error.domain, "DecisionStore")
            XCTAssertEqual(error.code, 1)
        }
    }

    /// When the on-disk JSON is corrupt, `recordConsequence` must throw rather
    /// than silently overwriting the row with `[]` (the load-bearing recent
    /// fix — audit-trail loss prevention).
    func testRecordConsequenceThrowsOnCorruptStoredJSON() async throws {
        let d = Decision(
            prompt: "p",
            alternatives: [DecisionAlternative(label: "a", reason: "r")],
            chosen: "a",
            reasoning: "r"
        )
        _ = try await store.record(d)

        // Tamper with the row directly — write garbage into consequences_json.
        try await database.dbPool.write { db in
            try db.execute(
                sql: "UPDATE decisions SET consequences_json = ? WHERE id = ?",
                arguments: ["this is not JSON {{{", d.id]
            )
        }

        do {
            try await store.recordConsequence(
                decisionID: d.id,
                consequence: DecisionConsequence(observedAt: Date(),
                                                 note: "x",
                                                 outcome: "neutral")
            )
            XCTFail("recordConsequence must throw on corrupt prior JSON, not silently overwrite")
        } catch let error as NSError {
            XCTAssertEqual(error.domain, "DecisionStore")
            XCTAssertEqual(error.code, 3,
                           "expected code 3 (corruption-refuse-overwrite)")
        }
    }

    // MARK: - dataToFloats — recent fix: handle empty Data

    /// Round-trip a decision whose embedding_blob ends up empty. The recent
    /// fix changed `dataToFloats` so it no longer force-unwraps a nil
    /// `baseAddress` on an empty Data. We simulate this by writing a NULL
    /// embedding blob, then asking the store to read it back.
    func testLoadDecisionWithEmptyEmbeddingBlobDoesNotCrash() async throws {
        let d = Decision(
            prompt: "irrelevant",
            alternatives: [DecisionAlternative(label: "a", reason: "r")],
            chosen: "a",
            reasoning: "r"
        )
        _ = try await store.record(d)

        // Replace the embedding blob with an empty Data — the prior crash
        // path was `raw.baseAddress!` on a zero-byte buffer.
        try await database.dbPool.write { db in
            try db.execute(
                sql: "UPDATE decisions SET embedding_blob = ? WHERE id = ?",
                arguments: [Data(), d.id]
            )
        }

        // `list` decodes every row — must not crash on the zero-length blob.
        let all = try await store.list()
        let found = all.first { $0.id == d.id }
        XCTAssertNotNil(found)
        // The decoded embedding may be `nil` (Self.dataToFloats returns [], the
        // caller flat-maps to nil-or-array) but the read must succeed.
    }

    // MARK: - recall — guard let hoist (no crash when query embedding fails)

    /// When the query can't produce an embedding vector, `recall` falls back
    /// to a substring match. With the prior force-unwrap inside the loop this
    /// could crash; the recent fix hoists the unwrap into a `guard let` at
    /// the top of the function. We can't easily force NLEmbedding to return
    /// nil, but we CAN exercise the fallback shape by querying for an empty
    /// string — NLEmbedding.vector(for: "") returns nil on macOS.
    func testRecallWithEmptyQueryFallsBackToSubstringMatchWithoutCrashing() async throws {
        let d = Decision(
            prompt: "ship cookie banner v2",
            alternatives: [DecisionAlternative(label: "ship", reason: "deadline")],
            chosen: "ship",
            reasoning: "legal review approved"
        )
        _ = try await store.record(d)

        // Empty query — NLEmbedding cannot vectorize this, the guard-let must
        // route to the substring fallback rather than force-unwrapping nil.
        let recall = try await store.recall(query: "", limit: 5)
        // The fallback's substring filter is lowercased-contains; against an
        // empty lowercased() needle, `.contains("")` is true for every string
        // — so every prior decision (including ours) shows up.
        XCTAssertFalse(recall.isEmpty, "empty-query fallback must still return prior decisions")
        XCTAssertTrue(recall.contains { $0.decision.id == d.id })
    }
}
