import XCTest
@testable import Biscuits

/// Regression tests for the the project guardrails "UI anti-patterns that cause blank
/// white screens" section. Each test would fail if someone reintroduced
/// the corresponding anti-pattern. A failing compile counts as a failure
/// — if `AssistantMessage` stops being Equatable (for example, because
/// someone added a non-Equatable property), this target won't build.
final class UIAntiPatternTests: XCTestCase {

    // MARK: - Compile-time: AssistantMessage stays Equatable
    //
    // `AssistantMessage` MUST be Equatable because the chat view diffs on
    // it to animate message bubbles. Introducing a non-Equatable property
    // silently breaks the synthesized conformance and the diff degrades
    // to "everything changes every token", which is anti-pattern #2
    // (text-level animation during streaming) reintroduced from a new
    // angle.
    //
    // This is a compile-time check — if Equatable conformance is lost,
    // the body below won't type-check and the whole test target fails
    // to build. The runtime assertion is just a smoke: non-reflexive
    // equality would imply a pathological == implementation.

    func testAssistantMessageIsEquatable() {
        let id = UUID()
        let ts = Date(timeIntervalSince1970: 0)
        let a = AssistantMessage(id: id, role: .user, text: "hi", timestamp: ts)
        let b = AssistantMessage(id: id, role: .user, text: "hi", timestamp: ts)
        XCTAssertEqual(a, b)
        // Type-level assertion — ensure the Equatable conformance is real.
        let _: any Equatable = a
    }

    // MARK: - Compile-time: StreamingMetrics stays Equatable

    func testStreamingMetricsIsEquatable() {
        let a = StreamingMetrics()
        let b = a
        XCTAssertEqual(a, b)
        let _: any Equatable = a
    }

    // MARK: - Catalog gate: filter covers both prefixes + history_read

    @MainActor
    func testRemoveGatedCredentialToolsFiltersCredentialsAndHistoryRead() {
        // Drive the router through a public path that exercises the
        // filter: register a provider whose definitions include gated
        // names, then call allToolDefinitions — the filter lives inside
        // and must remove every `credentials_*` AND the exact name
        // `history_read`.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = BiscuitsSettingsStore(baseDirectory: tempDir)
        store.settings.enabledAppIDs = ["credentials", "dummy"]
        let router = AssistantToolRouter(settingsStore: store)
        router.register(CatalogGateFakeProvider())

        let anthropic = router.allToolDefinitions(format: .anthropic)
        let anthNames = Set(anthropic.compactMap { $0["name"] as? String })
        XCTAssertFalse(anthNames.contains("credentials_read"),
                       "credentials_read must be gated out: \(anthNames)")
        XCTAssertFalse(anthNames.contains("credentials_write"),
                       "credentials_write must be gated out")
        XCTAssertFalse(anthNames.contains("history_read"),
                       "history_read must be gated out (exact-match rule)")
        // The non-gated tool MUST remain so we know the filter is
        // specific, not a catch-all.
        XCTAssertTrue(anthNames.contains("some_other_tool"),
                      "non-gated tool must survive the filter: \(anthNames)")
    }

    // MARK: - Content-size cap: truncated tool result fits the cap

    func testTruncatedToolResultHonorsCap() {
        let huge = String(repeating: "x", count: 10_000)
        let truncated = MessageWindowUtils.truncatedToolResultForHistory(huge)
        // The the project guardrails rule is "≤ 2000 chars" — the truncator's default
        // cap is 2000 (head 2/3 + tail 1/3 + truncation banner). We
        // accept a small banner overhead; asserting ≤ 2500 gives the
        // banner space without letting the cap drift back to 10K.
        XCTAssertLessThanOrEqual(truncated.count, 2500,
                                 "truncation must enforce cap; got \(truncated.count) chars")
        XCTAssertTrue(truncated.contains("truncated"),
                      "truncated result must advertise the truncation")
    }

    func testTruncatedToolResultPassesShortContentThrough() {
        let short = "short"
        XCTAssertEqual(
            MessageWindowUtils.truncatedToolResultForHistory(short),
            short,
            "content under the cap must pass through unchanged"
        )
    }
}

// MARK: - Fake for catalog-gate regression test

@MainActor
private final class CatalogGateFakeProvider: VMAppToolProvider {
    let appID = "credentials"
    let providedToolNames = [
        "credentials_list", "credentials_read", "credentials_write",
        "credentials_delete", "history_read", "some_other_tool",
    ]
    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return providedToolNames.map {
            h.tool(name: $0, description: "t", schema: h.schema(properties: [:]), format: format)
        }
    }
    func execute(_ call: ToolCall) async -> ToolResultPayload {
        ToolResultPayload(toolCallID: call.id, content: "")
    }
    func describeToolCall(_ call: ToolCall) -> String { call.name }
    func isReadOnly(_ toolName: String) -> Bool { true }
}
