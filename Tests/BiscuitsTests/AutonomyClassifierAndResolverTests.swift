import XCTest
@testable import Biscuits

/// Additional edge-case tests for `AutonomyToolClassifier`,
/// `AutonomyResolver.resolve`, and `AutonomyResolver.auditEntry` beyond
/// what `AutonomyLevelTests` covers. We focus on:
///   - The `browser_*` family classification fix (forced external regardless
///     of suffix coincidences like `browser_search` matching the `_search`
///     suffix-heuristic).
///   - Suffix heuristics for unknown read-only tools.
///   - Credentials prefix heuristic for unknown credentials tools.
///   - `viz_*` prefix routing to workspace-only.
///   - Fail-closed default for fully-unknown tools.
///   - Resolver's snapshot stickiness.
@MainActor
final class AutonomyClassifierAndResolverTests: XCTestCase {

    // MARK: - browser_* family forced external (bug fix)

    func testBrowserNavigateClassifiesAsExternal() {
        let facts = AutonomyToolClassifier.facts(for: "browser_navigate")
        XCTAssertTrue(facts.externalSideEffect)
        XCTAssertFalse(facts.isReadOnly)
        XCTAssertFalse(facts.mutatesWorkspaceOnly)
    }

    func testBrowserSearchIsExternalNotReadOnly() {
        // BUG FIX: `browser_search` has the `_search` suffix which the
        // suffix-heuristic would otherwise treat as read-only. The forced
        // `browser_*` prefix rule must override.
        let facts = AutonomyToolClassifier.facts(for: "browser_search")
        XCTAssertTrue(facts.externalSideEffect,
                      "browser_search must NOT be classified as read-only via suffix")
        XCTAssertFalse(facts.isReadOnly)
    }

    func testBrowserFetchIsExternal() {
        let facts = AutonomyToolClassifier.facts(for: "browser_fetch")
        XCTAssertTrue(facts.externalSideEffect)
    }

    func testBrowserReadPageStaysReadOnly() {
        // browser_read_page IS on the explicit read-only list (operates on
        // the active page, no network roundtrip). Confirm the explicit
        // listing wins over the `browser_*` external default.
        let facts = AutonomyToolClassifier.facts(for: "browser_read_page")
        XCTAssertTrue(facts.isReadOnly)
        XCTAssertFalse(facts.externalSideEffect)
    }

    // MARK: - Credentials prefix routing

    func testUnknownCredentialsPrefixedToolUsesCredentialPath() {
        // An unknown `credentials_*` tool must still be classified as
        // credential-gated via the prefix heuristic, even when not in the
        // explicit list.
        let facts = AutonomyToolClassifier.facts(for: "credentials_future_tool")
        XCTAssertTrue(facts.usesCredentials)
        XCTAssertFalse(facts.isReadOnly)
        XCTAssertFalse(facts.externalSideEffect)
    }

    func testSelfLearnRequestCredentialIsCredentialGated() {
        let facts = AutonomyToolClassifier.facts(for: "self_learn_request_credential")
        XCTAssertTrue(facts.usesCredentials)
    }

    // MARK: - Suffix heuristics

    func testReadSuffixIsReadOnly() {
        let facts = AutonomyToolClassifier.facts(for: "totally_unknown_data_read")
        XCTAssertTrue(facts.isReadOnly)
    }

    func testInfoSuffixIsReadOnly() {
        let facts = AutonomyToolClassifier.facts(for: "unknown_thing_info")
        XCTAssertTrue(facts.isReadOnly)
    }

    func testStatusSuffixIsReadOnly() {
        let facts = AutonomyToolClassifier.facts(for: "some_status")
        XCTAssertTrue(facts.isReadOnly)
    }

    func testListSuffixIsReadOnly() {
        let facts = AutonomyToolClassifier.facts(for: "things_list")
        XCTAssertTrue(facts.isReadOnly)
    }

    func testViewSuffixIsReadOnly() {
        let facts = AutonomyToolClassifier.facts(for: "thing_view")
        XCTAssertTrue(facts.isReadOnly)
    }

    // MARK: - viz_ prefix routing

    func testVizPrefixIsWorkspaceOnly() {
        let facts = AutonomyToolClassifier.facts(for: "viz_render_chart")
        XCTAssertTrue(facts.mutatesWorkspaceOnly)
        XCTAssertFalse(facts.externalSideEffect)
    }

    // MARK: - Unknown tool fail-closed

    func testFullyUnknownToolFailsClosedAsExternal() {
        // No prefix, no suffix match, not on any explicit list — must
        // default to external-side-effect so L1/L2 fall through to require
        // approval.
        let facts = AutonomyToolClassifier.facts(for: "z_z_z_made_up_tool")
        XCTAssertTrue(facts.externalSideEffect,
                      "unknown tool must fail closed (require approval)")
        XCTAssertFalse(facts.isReadOnly)
    }

    // MARK: - AutonomyResolver.resolve precedence

    func testResolveReturnsSnapshotWhenPresent() {
        var settings = BiscuitsSettings()
        settings.autonomyLevel = .assisted
        var conv = Conversation()
        conv.recordedAutonomyLevel = .workspaceAuto
        let project = Project(name: "P", autonomyOverride: .agentAuto)
        // Snapshot wins.
        XCTAssertEqual(
            AutonomyResolver.resolve(conversation: conv, project: project, settings: settings),
            .workspaceAuto
        )
    }

    func testResolveReturnsProjectOverrideWhenNoSnapshot() {
        var settings = BiscuitsSettings()
        settings.autonomyLevel = .assisted
        let conv = Conversation()  // no recordedAutonomyLevel
        let project = Project(name: "P", autonomyOverride: .agentAuto)
        XCTAssertEqual(
            AutonomyResolver.resolve(conversation: conv, project: project, settings: settings),
            .agentAuto
        )
    }

    func testResolveFallsBackToGlobalWhenNoSnapshotOrOverride() {
        var settings = BiscuitsSettings()
        settings.autonomyLevel = .workspaceAuto
        let conv = Conversation()
        XCTAssertEqual(
            AutonomyResolver.resolve(conversation: conv, project: nil, settings: settings),
            .workspaceAuto
        )
    }

    func testResolveWithNilConversation() {
        var settings = BiscuitsSettings()
        settings.autonomyLevel = .assisted
        XCTAssertEqual(
            AutonomyResolver.resolve(conversation: nil, project: nil, settings: settings),
            .assisted
        )
    }

    // MARK: - AutonomyResolver.auditEntry

    func testAuditEntryForAutoAllowMarksAutoApproved() {
        let decision = AutonomyResolver.decide(
            toolName: "files_read", level: .workspaceAuto, matrixTier: .auto
        )
        let entry = AutonomyResolver.auditEntry(
            toolName: "files_read",
            level: .workspaceAuto,
            matrixTier: .auto,
            decision: decision,
            userApproved: nil
        )
        XCTAssertEqual(entry.outcome, .autoApproved)
        XCTAssertEqual(entry.risk, .low)
    }

    func testAuditEntryForUserApprovalTrueIsUserApproved() {
        let decision = AutonomyResolver.decide(
            toolName: "files_write", level: .assisted, matrixTier: .auto
        )
        let entry = AutonomyResolver.auditEntry(
            toolName: "files_write",
            level: .assisted,
            matrixTier: .auto,
            decision: decision,
            userApproved: true
        )
        XCTAssertEqual(entry.outcome, .userApproved)
    }

    func testAuditEntryForUserApprovalFalseIsDenied() {
        let decision = AutonomyResolver.decide(
            toolName: "files_write", level: .assisted, matrixTier: .auto
        )
        let entry = AutonomyResolver.auditEntry(
            toolName: "files_write",
            level: .assisted,
            matrixTier: .auto,
            decision: decision,
            userApproved: false
        )
        XCTAssertEqual(entry.outcome, .denied)
    }

    func testAuditEntryForBlockedDecisionIsBlocked() {
        let decision = AutonomyResolver.decide(
            toolName: "share_credentials", level: .assisted, matrixTier: .blocked
        )
        let entry = AutonomyResolver.auditEntry(
            toolName: "share_credentials",
            level: .assisted,
            matrixTier: .blocked,
            decision: decision,
            userApproved: nil
        )
        XCTAssertEqual(entry.outcome, .blocked)
        XCTAssertEqual(entry.risk, .high, "blocked tier is always high risk")
    }
}
