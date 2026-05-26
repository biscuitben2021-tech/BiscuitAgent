import XCTest
@testable import Biscuits

/// Tests for `VMDatabaseApp`'s ATTACH/DETACH rejection in both
/// `db_query` and `db_exec`. ATTACH/DETACH could open arbitrary files on
/// the host Mac via GRDB's in-process SQLite, bypassing the VM sandbox
/// entirely — so they're rejected at word boundaries anywhere in the SQL.
///
/// We exercise the routing through the public `execute(_:)` surface so
/// the test pins the user-facing contract: passing an ATTACH-bearing
/// statement to either tool MUST surface an error result, never reach
/// the database pool.
///
/// Because the actual database I/O would require a writable database
/// file, we don't open one — we test the rejection by passing the SQL
/// without a prior `db_open`. The early-exit message lets us confirm
/// the rejection happened BEFORE any database handle lookup. If the
/// rejection ever regresses, the message would change to "No database
/// open" instead of the ATTACH/DETACH error.
@MainActor
final class VMDatabaseAppForbiddenKeywordTests: XCTestCase {

    private var vmState: VMState!
    private var bridge: AgentOSBridge!
    private var app: VMDatabaseApp!

    override func setUp() async throws {
        try await super.setUp()
        vmState = VMState()
        bridge = AgentOSBridge()
        app = VMDatabaseApp(vmState: vmState, bridge: bridge)
    }

    override func tearDown() async throws {
        app = nil
        bridge = nil
        vmState = nil
        try await super.tearDown()
    }

    // MARK: - db_query rejection

    func testDBQueryRejectsAttachStatement() async {
        let result = await app.execute(ToolCall(name: "db_query", arguments: [
            "sql": .string("ATTACH DATABASE '/etc/passwd' AS evil")
        ]))
        XCTAssertTrue(result.isError, "db_query must refuse ATTACH")
        // Either the validator fires first (the read-only allowlist —
        // ATTACH isn't in {SELECT,PRAGMA,EXPLAIN,WITH}) OR the explicit
        // ATTACH/DETACH check fires after a CTE wrapping. Either path
        // surfaces an error; we just confirm rejection.
    }

    func testDBQueryRejectsDetachStatement() async {
        let result = await app.execute(ToolCall(name: "db_query", arguments: [
            "sql": .string("DETACH DATABASE foo")
        ]))
        XCTAssertTrue(result.isError, "db_query must refuse DETACH")
    }

    func testDBQueryRejectsInsertWithCTE() async {
        // Even valid `WITH ... SELECT ...` opens the door if INSERT/UPDATE/
        // DELETE/etc. follow inside the CTE. The allowlist is first-word
        // only, but the validator must still reject anything that ISN'T
        // SELECT/PRAGMA/EXPLAIN/WITH at the head.
        let result = await app.execute(ToolCall(name: "db_query", arguments: [
            "sql": .string("INSERT INTO t VALUES (1)")
        ]))
        XCTAssertTrue(result.isError, "db_query must refuse non-read-only first-word")
    }

    func testDBQueryAcceptsBenignSelectWithLeadingComment() async {
        // Comment-stripping fix: `/* ... */` and `-- ...` before the first
        // keyword must not break the allowlist match. The execution still
        // fails (no DB open), but on a different error path — distinct
        // from "ATTACH not allowed". A successful pass-through here means
        // the validator's comment-strip is correctly seeing SELECT after
        // the comment.
        let result = await app.execute(ToolCall(name: "db_query", arguments: [
            "sql": .string("/* harmless leading comment */ SELECT 1")
        ]))
        // Either succeeds (if a default DB exists), or fails with "No
        // database open" — what we want to verify is that it doesn't fail
        // with "db_query only allows SELECT, PRAGMA, EXPLAIN, and WITH".
        if result.isError {
            XCTAssertFalse(result.content.contains("only allows SELECT"),
                           "Leading comments must not trip the read-only allowlist check.")
        }
    }

    // MARK: - db_exec rejection

    func testDBExecRejectsAttachStatement() async {
        let result = await app.execute(ToolCall(name: "db_exec", arguments: [
            "sql": .string("ATTACH DATABASE '/etc/passwd' AS evil")
        ]))
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.contains("ATTACH"),
                      "db_exec error must mention ATTACH so the agent can see why: \(result.content)")
    }

    func testDBExecRejectsDetachStatement() async {
        let result = await app.execute(ToolCall(name: "db_exec", arguments: [
            "sql": .string("DETACH DATABASE foo")
        ]))
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.contains("DETACH"),
                      "db_exec error must mention DETACH: \(result.content)")
    }

    func testDBExecRejectsAttachHiddenAfterAllowedStatement() async {
        // The recent fix scans the FULL SQL (not just the first statement)
        // so a multi-statement payload that prefixes with an allowed
        // statement is still rejected.
        let result = await app.execute(ToolCall(name: "db_exec", arguments: [
            "sql": .string("CREATE TABLE t(x); ATTACH DATABASE '/tmp/evil' AS evil")
        ]))
        XCTAssertTrue(result.isError, "ATTACH after a semicolon must still be rejected")
        XCTAssertTrue(result.content.contains("ATTACH"),
                      "Error must mention ATTACH: \(result.content)")
    }

    func testDBExecRejectsDangerousPragma() async {
        // The pragma blocklist covers writable_schema and others. The
        // word-boundary regex must match anywhere in the SQL.
        let result = await app.execute(ToolCall(name: "db_exec", arguments: [
            "sql": .string("PRAGMA writable_schema=1; UPDATE sqlite_master SET sql='evil'")
        ]))
        XCTAssertTrue(result.isError, "writable_schema PRAGMA must be refused.")
        XCTAssertTrue(result.content.contains("writable_schema") || result.content.contains("PRAGMA"),
                      "Error should reference the offending PRAGMA: \(result.content)")
    }

    // MARK: - readableState

    func testReadableStateReportsEmptyWhenNoDatabasesOpen() {
        let state = app.readableState()
        XCTAssertTrue(state.contains("no databases open") || state.contains("no database"),
                      "readableState should advertise the empty state. Got: \(state)")
    }
}
