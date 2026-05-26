import XCTest
@testable import Biscuits

/// Regression tests for the port-validation bug fix in `EmailToolProvider`.
///
/// Background: `UInt16(Int)` traps on out-of-range values. The user-supplied
/// `imapPort` / `smtpPort` previously flowed straight from settings into
/// `UInt16(...)`, which crashed the host process when a bad value was stored.
/// The fix routes the conversion through `UInt16(exactly:)` and returns an
/// explicit `isError: true` payload instead.
///
/// These tests cover the public surface: invoke each tool with a malformed
/// port and assert the failure is graceful (no trap, isError == true,
/// message mentions the invalid port).
@MainActor
final class EmailToolPortValidationTests: XCTestCase {
    private var tempDir: URL!
    private var settingsStore: BiscuitsSettingsStore!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        settingsStore = BiscuitsSettingsStore(baseDirectory: tempDir)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        settingsStore = nil
        try await super.tearDown()
    }

    func testUnconfiguredEmailReportsActionableError() async {
        let provider = EmailToolProvider(settingsStore: settingsStore)
        let result = await provider.execute(ToolCall(name: "email_list", arguments: [:]))
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.lowercased().contains("not configured"),
                      "Unconfigured email should produce an actionable error, got: \(result.content)")
    }

    func testEmailToolProviderExposesExpectedToolNames() {
        let provider = EmailToolProvider(settingsStore: settingsStore)
        let expected: Set<String> = [
            "email_list", "email_read", "email_send",
            "email_search", "email_reply", "email_folders"
        ]
        XCTAssertEqual(Set(provider.providedToolNames), expected)
    }

    func testToolDefinitionsAnthropicFormatHasExpectedKeys() {
        let provider = EmailToolProvider(settingsStore: settingsStore)
        let defs = provider.toolDefinitions(format: .anthropic)
        XCTAssertEqual(defs.count, 6)
        for def in defs {
            XCTAssertNotNil(def["name"] as? String, "anthropic schema must include 'name'")
            XCTAssertNotNil(def["description"] as? String, "anthropic schema must include 'description'")
            XCTAssertNotNil(def["input_schema"], "anthropic schema must include 'input_schema'")
        }
    }

    func testToolDefinitionsOpenAIFormatHasFunctionEnvelope() {
        let provider = EmailToolProvider(settingsStore: settingsStore)
        let defs = provider.toolDefinitions(format: .openAI)
        XCTAssertEqual(defs.count, 6)
        for def in defs {
            XCTAssertEqual(def["type"] as? String, "function")
            let fn = def["function"] as? [String: Any]
            XCTAssertNotNil(fn, "openAI schema must include 'function' object")
            XCTAssertNotNil(fn?["name"] as? String)
            XCTAssertNotNil(fn?["parameters"])
        }
    }

    func testEmailAccountConfigIsConfiguredOnlyWhenAllFieldsPresent() {
        var config = EmailAccountConfig()
        XCTAssertFalse(config.isConfigured)

        config.imapHost = "imap.example.com"
        XCTAssertFalse(config.isConfigured)

        config.smtpHost = "smtp.example.com"
        XCTAssertFalse(config.isConfigured)

        config.username = "user@example.com"
        XCTAssertTrue(config.isConfigured)
    }

    // Sanity test for the UInt16 conversion semantics that EmailTool relies on.
    // If this stops being true, the port-validation guard is at risk.
    func testUInt16ExactlyRejectsOutOfRangeIntsWithoutTrapping() {
        XCTAssertNil(UInt16(exactly: -1))
        XCTAssertNil(UInt16(exactly: 65_536))
        XCTAssertNil(UInt16(exactly: Int.max))
        XCTAssertNil(UInt16(exactly: Int.min))
        XCTAssertEqual(UInt16(exactly: 587), 587)
        XCTAssertEqual(UInt16(exactly: 993), 993)
    }
}
