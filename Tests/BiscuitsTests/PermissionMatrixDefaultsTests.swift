import XCTest
@testable import Biscuits

/// Tests for `PermissionMatrix` default-rule resolution. Companion to
/// `PermissionMatrixTests.swift` and `PermissionMatrixTokenCompareTests.swift`.
///
/// Covers:
///   - The `.confirm` fail-closed default for unknown tools.
///   - The "highest matching rule wins" semantics (most restrictive).
///   - Explicit per-tool rules winning over broad globs.
///   - Workspace freedom mode collapse boundaries (workspace-internal vs
///     cross-host).
/// Together with the existing `PermissionMatrixTests` these form the full
/// surface coverage of the matrix.
@MainActor
final class PermissionMatrixDefaultsTests: XCTestCase {

    private var tempDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    // MARK: - Defaults: fail-closed for unknown tools

    func testUnknownToolFailsClosedToConfirm() {
        let matrix = PermissionMatrix()
        // A tool no rule references → .confirm fail-closed.
        XCTAssertEqual(matrix.permissionLevel(for: "never_seen_before_xyz"), .confirm)
        XCTAssertTrue(matrix.requiresConfirmation(for: "never_seen_before_xyz"))
        XCTAssertFalse(matrix.isBlocked(for: "never_seen_before_xyz"))
        XCTAssertFalse(matrix.hasExplicitRule(for: "never_seen_before_xyz"))
    }

    // MARK: - Highest matching rule wins (most restrictive)

    func testMostRestrictiveOfMultipleMatchesWins() {
        let matrix = PermissionMatrix(rules: [
            PermissionRule(toolPattern: "*", level: .auto, reason: "catch-all"),
            PermissionRule(toolPattern: "dangerous_*", level: .restricted, reason: "tier"),
            PermissionRule(toolPattern: "dangerous_action", level: .confirm, reason: "ack"),
        ])
        // Three rules match `dangerous_action`. The highest level is
        // .restricted; the matrix's `.max()` picks it.
        XCTAssertEqual(matrix.permissionLevel(for: "dangerous_action"), .restricted)
    }

    func testBlockedAlwaysWins() {
        let matrix = PermissionMatrix(rules: [
            PermissionRule(toolPattern: "*", level: .auto, reason: "catch-all"),
            PermissionRule(toolPattern: "share_credentials", level: .blocked, reason: "no"),
        ])
        XCTAssertEqual(matrix.permissionLevel(for: "share_credentials"), .blocked)
        XCTAssertTrue(matrix.isBlocked(for: "share_credentials"))
    }

    // MARK: - hasExplicitRule

    func testHasExplicitRuleTrueWhenAnyGlobMatches() {
        let matrix = PermissionMatrix(rules: [
            PermissionRule(toolPattern: "*_read", level: .auto, reason: "read"),
        ])
        XCTAssertTrue(matrix.hasExplicitRule(for: "files_read"))
        XCTAssertTrue(matrix.hasExplicitRule(for: "memory_read"))
        XCTAssertFalse(matrix.hasExplicitRule(for: "files_write"))
    }

    // MARK: - Default rules: critical security-tier tools

    func testCredentialsToolsResolveToRestrictedInDefaults() {
        let matrix = PermissionMatrix()
        XCTAssertEqual(matrix.permissionLevel(for: "credentials_read"), .restricted)
        XCTAssertEqual(matrix.permissionLevel(for: "credentials_write"), .restricted)
        XCTAssertEqual(matrix.permissionLevel(for: "credentials_delete"), .restricted)
        // history_read is the encrypted-vault past-chat tool. Same tier.
        XCTAssertEqual(matrix.permissionLevel(for: "history_read"), .restricted)
        // credentials_list is a name-only read — auto by design.
        XCTAssertEqual(matrix.permissionLevel(for: "credentials_list"), .auto)
    }

    func testBlockedToolsInDefaults() {
        let matrix = PermissionMatrix()
        XCTAssertEqual(matrix.permissionLevel(for: "share_credentials"), .blocked)
        XCTAssertEqual(matrix.permissionLevel(for: "export_passwords"), .blocked)
    }

    func testActionBridgeIrreversibleToolsAreRestricted() {
        // tooladd4-22-4:16plan.md §"Finding 2" — these verb-first tools must
        // route to .restricted, not the .confirm fail-closed default.
        let matrix = PermissionMatrix()
        XCTAssertEqual(matrix.permissionLevel(for: "place_order"), .restricted)
        XCTAssertEqual(matrix.permissionLevel(for: "physical_mail_send"), .restricted)
        XCTAssertEqual(matrix.permissionLevel(for: "appointment_book"), .restricted)
        XCTAssertEqual(matrix.permissionLevel(for: "restaurant_reserve"), .restricted)
    }

    func testHostControlToolsAreConfirm() {
        let matrix = PermissionMatrix()
        XCTAssertEqual(matrix.permissionLevel(for: "host_click"), .confirm)
        XCTAssertEqual(matrix.permissionLevel(for: "host_type"), .confirm)
        XCTAssertEqual(matrix.permissionLevel(for: "host_applescript"), .confirm)
        // Catch-all `host_*` covers anything we forgot.
        XCTAssertEqual(matrix.permissionLevel(for: "host_never_named"), .confirm)
    }

    func testBrowserUseEvaluateIsRestricted() {
        // browseruse_evaluate runs arbitrary JavaScript. The matrix MUST
        // place it at .restricted (vault unlock required), not the .auto
        // sibling rules other browseruse tools use.
        let matrix = PermissionMatrix()
        XCTAssertEqual(matrix.permissionLevel(for: "browseruse_evaluate"), .restricted)
    }

    // MARK: - Workspace freedom mode collapse

    func testWorkspaceFreedomCollapsesWorkspaceConfirmTools() {
        let store = BiscuitsSettingsStore(baseDirectory: tempDir)
        store.settings.agentWorkspaceFreedomMode = true
        let matrix = PermissionMatrix()
        matrix.settingsStore = store

        // Workspace-internal mutation tools collapse to .auto.
        XCTAssertEqual(matrix.permissionLevel(for: "files_write"), .auto)
        XCTAssertEqual(matrix.permissionLevel(for: "files_delete"), .auto)
        XCTAssertEqual(matrix.permissionLevel(for: "code_edit"), .auto)
        XCTAssertEqual(matrix.permissionLevel(for: "terminal_run"), .auto)
        XCTAssertEqual(matrix.permissionLevel(for: "db_exec"), .auto)
    }

    func testWorkspaceFreedomDoesNotCollapseCrossHostTools() {
        // Cross-host writes still require confirmation/restriction.
        let store = BiscuitsSettingsStore(baseDirectory: tempDir)
        store.settings.agentWorkspaceFreedomMode = true
        let matrix = PermissionMatrix()
        matrix.settingsStore = store

        XCTAssertEqual(matrix.permissionLevel(for: "email_send"), .confirm)
        XCTAssertEqual(matrix.permissionLevel(for: "host_click"), .confirm)
        XCTAssertEqual(matrix.permissionLevel(for: "credentials_read"), .restricted)
        XCTAssertEqual(matrix.permissionLevel(for: "ssh_run"), .confirm)
        XCTAssertEqual(matrix.permissionLevel(for: "ide_git_push"), .confirm)
        XCTAssertEqual(matrix.permissionLevel(for: "export_file"), .confirm)
        XCTAssertEqual(matrix.permissionLevel(for: "place_order"), .restricted)
    }

    func testWorkspaceFreedomDoesNotPromoteAuto() {
        // Already-auto tools stay auto regardless of freedom mode.
        let store = BiscuitsSettingsStore(baseDirectory: tempDir)
        store.settings.agentWorkspaceFreedomMode = true
        let matrix = PermissionMatrix()
        matrix.settingsStore = store

        XCTAssertEqual(matrix.permissionLevel(for: "files_read"), .auto)
        XCTAssertEqual(matrix.permissionLevel(for: "web_search"), .auto)
    }

    func testWorkspaceFreedomDoesNotCollapseWithoutOptIn() {
        let store = BiscuitsSettingsStore(baseDirectory: tempDir)
        store.settings.agentWorkspaceFreedomMode = false // explicitly off
        let matrix = PermissionMatrix()
        matrix.settingsStore = store

        XCTAssertEqual(matrix.permissionLevel(for: "files_write"), .confirm)
        XCTAssertEqual(matrix.permissionLevel(for: "terminal_run"), .confirm)
    }

    // MARK: - Add/remove/reset

    func testAddRuleTakesPriority() {
        let matrix = PermissionMatrix()
        // Default `files_read` resolves to .auto via the *_read glob.
        XCTAssertEqual(matrix.permissionLevel(for: "files_read"), .auto)
        // Insert a custom rule that promotes it to .confirm. The matrix
        // uses .max() so the higher-level rule wins.
        matrix.addRule(PermissionRule(
            toolPattern: "files_read", level: .confirm, reason: "test"
        ))
        XCTAssertEqual(matrix.permissionLevel(for: "files_read"), .confirm)
    }

    func testResetToDefaultsRestoresOriginalRuleCount() {
        let matrix = PermissionMatrix(rules: [
            PermissionRule(toolPattern: "x", level: .auto, reason: "x"),
        ])
        XCTAssertEqual(matrix.rules.count, 1)
        matrix.resetToDefaults()
        XCTAssertGreaterThan(matrix.rules.count, 1,
                             "resetToDefaults must restore the full ruleset")
        // And the canonical credentials rules come back.
        XCTAssertEqual(matrix.permissionLevel(for: "credentials_read"), .restricted)
    }
}
