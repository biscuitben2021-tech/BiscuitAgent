import XCTest
@testable import Biscuits

@MainActor
final class PermissionMatrixTests: XCTestCase {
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

    func testUnknownToolsFailClosedToConfirm() {
        let matrix = PermissionMatrix(rules: [])

        XCTAssertEqual(matrix.permissionLevel(for: "brand_new_tool"), .confirm)
        XCTAssertTrue(matrix.requiresConfirmation(for: "brand_new_tool"))
    }

    func testMostRestrictiveMatchingRuleWins() {
        let matrix = PermissionMatrix(rules: [
            PermissionRule(toolPattern: "files_*", level: .auto, reason: "broad read"),
            PermissionRule(toolPattern: "files_delete", level: .confirm, reason: "delete")
        ])

        XCTAssertEqual(matrix.permissionLevel(for: "files_delete"), .confirm)
        XCTAssertEqual(matrix.permissionLevel(for: "files_read"), .auto)
    }

    func testBackgroundTokenCollapsesOnlyWhenPreauthorized() {
        let matrix = PermissionMatrix(rules: [
            PermissionRule(toolPattern: "watch_fire", level: .background, reason: "daemon fire")
        ])

        XCTAssertEqual(
            matrix.permissionLevel(for: "watch_fire", arguments: ["_background_token": .string("token-1")]),
            .background
        )

        matrix.authorizeBackground(token: "token-1")

        XCTAssertEqual(
            matrix.permissionLevel(for: "watch_fire", arguments: ["_background_token": .string("token-1")]),
            .auto
        )
        XCTAssertEqual(
            matrix.permissionLevel(for: "watch_fire", arguments: ["_background_token": .string("token-2")]),
            .background
        )
    }

    func testWorkspaceFreedomCollapsesOnlyWorkspaceScopedConfirmTools() {
        let store = BiscuitsSettingsStore(baseDirectory: tempDir)
        store.settings.agentWorkspaceFreedomMode = true

        let matrix = PermissionMatrix()
        matrix.settingsStore = store

        XCTAssertEqual(matrix.permissionLevel(for: "files_write"), .auto)
        XCTAssertEqual(matrix.permissionLevel(for: "terminal_run"), .auto)
        XCTAssertEqual(matrix.permissionLevel(for: "email_send"), .confirm)
        XCTAssertEqual(matrix.permissionLevel(for: "credentials_read"), .restricted)
    }
}
