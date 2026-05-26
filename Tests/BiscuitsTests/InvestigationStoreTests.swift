import XCTest
@testable import Biscuits

/// Tests for `InvestigationStore` — covers the recent `addSpend` fix
/// (throw on unknown id rather than silently returning 0), plus
/// CRUD round-trip and status filtering.
@MainActor
final class InvestigationStoreTests: XCTestCase {

    private var tempDir: URL!
    private var database: AgentDatabase!
    private var store: InvestigationStore!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let dbPath = tempDir.appendingPathComponent("agent.db").path
        database = try AgentDatabase(path: dbPath)
        store = try await InvestigationStore(database: database)
    }

    override func tearDown() async throws {
        store = nil
        database = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    private func makeInvestigation(id: String = UUID().uuidString,
                                   kind: InvestigationKind = .investigation,
                                   status: InvestigationStatus = .scheduled,
                                   intervalSeconds: Int? = nil,
                                   budget: Double? = nil) -> Investigation {
        Investigation(
            id: id,
            kind: kind,
            status: status,
            name: "Test \(id.prefix(6))",
            brief: "round-trip",
            sourcesJSON: "{}",
            startedAt: Date(),
            lastRunAt: nil,
            nextRunAt: nil,
            intervalSeconds: intervalSeconds,
            fireCount: 0,
            signalThreshold: 1,
            maxRuntimeDays: nil,
            metadataJSON: nil,
            resultSubgraphID: nil,
            costBudgetUSD: budget,
            costSpentUSD: 0,
            createdAt: Date()
        )
    }

    // MARK: - addSpend (the load-bearing recent fix)

    func testAddSpendThrowsOnMissingInvestigationID() async throws {
        do {
            _ = try await store.addSpend(id: "does-not-exist", usd: 0.42)
            XCTFail("addSpend must throw when the investigation id is unknown")
        } catch let error as NSError {
            XCTAssertEqual(error.domain, "InvestigationStore")
            XCTAssertEqual(error.code, 2,
                           "expected code 2 (id-not-found-spend-not-recorded)")
        }
    }

    func testAddSpendIncrementsExistingTotal() async throws {
        let inv = makeInvestigation(budget: 5.0)
        _ = try await store.create(inv)

        let after1 = try await store.addSpend(id: inv.id, usd: 0.25)
        XCTAssertEqual(after1, 0.25, accuracy: 1e-9)

        let after2 = try await store.addSpend(id: inv.id, usd: 0.75)
        XCTAssertEqual(after2, 1.0, accuracy: 1e-9,
                       "addSpend must accumulate against the prior total")
    }

    // MARK: - CRUD round-trip

    func testCreateAndGetReturnsSameRecord() async throws {
        let inv = makeInvestigation()
        _ = try await store.create(inv)
        let fetched = try await store.get(id: inv.id)
        XCTAssertEqual(fetched?.id, inv.id)
        XCTAssertEqual(fetched?.name, inv.name)
        XCTAssertEqual(fetched?.status, .scheduled)
    }

    func testListFiltersByStatus() async throws {
        let scheduled = makeInvestigation(status: .scheduled)
        let running = makeInvestigation(status: .running)
        let completed = makeInvestigation(status: .completed)
        _ = try await store.create(scheduled)
        _ = try await store.create(running)
        _ = try await store.create(completed)

        let all = try await store.list()
        XCTAssertEqual(all.count, 3)

        let scheduledOnly = try await store.list(status: .scheduled)
        XCTAssertEqual(scheduledOnly.count, 1)
        XCTAssertEqual(scheduledOnly.first?.id, scheduled.id)

        let completedOnly = try await store.list(status: .completed)
        XCTAssertEqual(completedOnly.count, 1)
        XCTAssertEqual(completedOnly.first?.id, completed.id)
    }

    func testUpdateStatusReflectsInGet() async throws {
        let inv = makeInvestigation(status: .scheduled)
        _ = try await store.create(inv)
        try await store.updateStatus(id: inv.id, status: .running)
        let fetched = try await store.get(id: inv.id)
        XCTAssertEqual(fetched?.status, .running)
    }

    func testCancelTransitionsToCancelled() async throws {
        let inv = makeInvestigation(status: .running)
        _ = try await store.create(inv)
        try await store.cancel(id: inv.id)
        let fetched = try await store.get(id: inv.id)
        XCTAssertEqual(fetched?.status, .cancelled)
    }

    func testPauseTransitionsToPaused() async throws {
        let inv = makeInvestigation(status: .running)
        _ = try await store.create(inv)
        try await store.pause(id: inv.id)
        let fetched = try await store.get(id: inv.id)
        XCTAssertEqual(fetched?.status, .paused)
    }

    // MARK: - fetchDue + recordFire

    func testFetchDueReturnsOnlyDueScheduledOrRunning() async throws {
        // Past — must be returned.
        var due = makeInvestigation(status: .scheduled, intervalSeconds: nil)
        due.nextRunAt = Date().addingTimeInterval(-3600)
        _ = try await store.create(due)

        // Future — must NOT be returned.
        var future = makeInvestigation(status: .scheduled)
        future.nextRunAt = Date().addingTimeInterval(3600)
        _ = try await store.create(future)

        // Completed/past — must NOT be returned (status filter).
        var completed = makeInvestigation(status: .completed)
        completed.nextRunAt = Date().addingTimeInterval(-1)
        _ = try await store.create(completed)

        let result = try await store.fetchDue()
        let ids = Set(result.map(\.id))
        XCTAssertTrue(ids.contains(due.id))
        XCTAssertFalse(ids.contains(future.id))
        XCTAssertFalse(ids.contains(completed.id))
    }

    func testRecordFireAdvancesNextRunAtByInterval() async throws {
        let inv = makeInvestigation(status: .scheduled, intervalSeconds: 60)
        _ = try await store.create(inv)
        let now = Date()
        let updated = try await store.recordFire(id: inv.id, now: now)
        XCTAssertNotNil(updated)
        XCTAssertEqual(updated?.fireCount, 1)
        XCTAssertNotNil(updated?.lastRunAt)
        // Next run must be ~60 seconds after now.
        let nextRun = updated?.nextRunAt
        XCTAssertNotNil(nextRun)
        if let nextRun {
            XCTAssertEqual(nextRun.timeIntervalSince(now), 60, accuracy: 0.5)
        }
    }

    func testRecordFireForOneShotInvestigationClearsNextRun() async throws {
        let inv = makeInvestigation(status: .scheduled, intervalSeconds: nil)
        _ = try await store.create(inv)
        let updated = try await store.recordFire(id: inv.id)
        XCTAssertEqual(updated?.fireCount, 1)
        XCTAssertNil(updated?.nextRunAt,
                     "one-shot (interval nil) must clear next_run_at on fire")
    }
}
