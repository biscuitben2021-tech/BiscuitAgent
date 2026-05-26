import XCTest
@testable import Biscuits

/// Tests for `DaemonReadOnlyFilesProvider` — the agent tool surface that
/// exposes four read-only workspace ops to daemon-mode autonomous tasks
/// (`files_list`, `files_read`, `files_search`, `files_info`).
///
/// Coverage focus:
///   * The provider names exactly the four read-only tools and NOTHING
///     mutating — there must be no `files_write` / `files_delete` / etc.
///     reachable through this provider.
///   * The provider's read-only / mutation-status / cache-policy hooks
///     line up with what `AssistantToolRouter` needs to skip cache
///     invalidation and refuse to escalate to `.confirm`.
///   * Schema descriptions surface the 64 KB read cap and the read-only
///     restriction so the model never tries write tools that aren't here.
///   * `bridge.readFile`'s 64 KB cap is documented at `DaemonWorkspaceBridge.maxReadBytes`.
///
/// We do NOT spin a real workspace here; bridge integration is exercised
/// elsewhere. The unit-level focus is the provider's contract.
@MainActor
final class DaemonReadOnlyFilesProviderTests: XCTestCase {

    // MARK: - Tool surface

    func testProviderExposesExactlyFourReadOnlyTools() {
        let provider = DaemonReadOnlyFilesProvider(bridge: DaemonWorkspaceBridge())
        XCTAssertEqual(
            Set(provider.providedToolNames),
            Set(["files_list", "files_read", "files_search", "files_info"]),
            "Provider must expose only the four read-only file ops"
        )
        XCTAssertEqual(provider.providedToolNames.count, 4)
    }

    func testProviderExcludesEveryMutatingFilesToolName() {
        let provider = DaemonReadOnlyFilesProvider(bridge: DaemonWorkspaceBridge())
        let mutators = [
            "files_write", "files_append", "files_delete", "files_move", "files_mkdir"
        ]
        for name in mutators {
            XCTAssertFalse(
                provider.providedToolNames.contains(name),
                "Daemon read-only surface must NEVER expose \(name)"
            )
        }
    }

    // MARK: - Read-only / mutation contract

    func testEveryProvidedToolReportsAsReadOnly() {
        let provider = DaemonReadOnlyFilesProvider(bridge: DaemonWorkspaceBridge())
        for name in provider.providedToolNames {
            XCTAssertTrue(
                provider.isReadOnly(name),
                "\(name) must report read-only so router can cache results and skip invalidation"
            )
        }
    }

    func testEveryProvidedToolReportsAuthoritativeMutationStatus() {
        let provider = DaemonReadOnlyFilesProvider(bridge: DaemonWorkspaceBridge())
        for name in provider.providedToolNames {
            XCTAssertTrue(
                provider.reportsAuthoritativeMutationStatus(for: name),
                "\(name) must veto any matrix rule that would mark it as mutating"
            )
        }
    }

    func testUnknownToolNamesDoNotReportAuthoritativeMutation() {
        let provider = DaemonReadOnlyFilesProvider(bridge: DaemonWorkspaceBridge())
        XCTAssertFalse(provider.reportsAuthoritativeMutationStatus(for: "files_write"))
        XCTAssertFalse(provider.reportsAuthoritativeMutationStatus(for: "totally_unrelated"))
    }

    // MARK: - Cache policy

    func testReadAndListAndInfoUsePerTurnCache() {
        let provider = DaemonReadOnlyFilesProvider(bridge: DaemonWorkspaceBridge())
        switch provider.cachePolicy(for: "files_read") {
        case .perTurn: break
        default: XCTFail("files_read should be cached per-turn")
        }
        switch provider.cachePolicy(for: "files_list") {
        case .perTurn: break
        default: XCTFail("files_list should be cached per-turn")
        }
        switch provider.cachePolicy(for: "files_info") {
        case .perTurn: break
        default: XCTFail("files_info should be cached per-turn")
        }
    }

    func testSearchHasNoCacheBecauseQueriesNeverRepeatVerbatim() {
        let provider = DaemonReadOnlyFilesProvider(bridge: DaemonWorkspaceBridge())
        switch provider.cachePolicy(for: "files_search") {
        case .none: break
        default: XCTFail("files_search should not be cached — query strings rarely repeat exactly")
        }
    }

    // MARK: - 64 KB cap is documented + signalled in the read tool's description

    func testReadCapMatchesBridgeContract() {
        // The cap is the single value the agent-facing description and the
        // bridge implementation must agree on. If a future change drifts
        // them apart, this test fires.
        XCTAssertEqual(DaemonWorkspaceBridge.maxReadBytes, 64 * 1024)
    }

    func testFilesReadDescriptionMentionsTheCap() {
        let provider = DaemonReadOnlyFilesProvider(bridge: DaemonWorkspaceBridge())
        let definitions = provider.toolDefinitions(format: .anthropic)
        // Find the files_read tool by name. Schema dictionaries are
        // [String: Any] so we dig in lightly.
        let readDef = definitions.first(where: { ($0["name"] as? String) == "files_read" })
        XCTAssertNotNil(readDef, "files_read tool definition must be present")
        let description = (readDef?["description"] as? String) ?? ""
        XCTAssertTrue(
            description.contains("64 KB"),
            "files_read description should call out the 64 KB cap — got: \(description)"
        )
    }

    func testEveryToolDescriptionMentionsReadOnlyOrEquivalent() {
        // The catalog descriptions are the model's only contract — they
        // need to make crystal clear there's no write counterpart.
        let provider = DaemonReadOnlyFilesProvider(bridge: DaemonWorkspaceBridge())
        let definitions = provider.toolDefinitions(format: .anthropic)
        // We require the catalog to mention READ-ONLY (or a near-synonym)
        // on at least one of the four tools so the model has a single
        // clear signal it can pick up.
        let combined = definitions.compactMap { $0["description"] as? String }.joined(separator: " ")
        XCTAssertTrue(
            combined.contains("READ-ONLY")
                || combined.contains("read-only")
                || combined.contains("Read-only"),
            "Catalog should signal read-only restriction in at least one description"
        )
    }

    // MARK: - describeToolCall produces useful UI strings

    func testDescribeToolCallProducesHumanReadableStrings() {
        let provider = DaemonReadOnlyFilesProvider(bridge: DaemonWorkspaceBridge())
        XCTAssertTrue(provider.describeToolCall(ToolCall(
            id: "1", name: "files_list", arguments: ["path": .string("docs")]
        )).contains("docs"))
        XCTAssertTrue(provider.describeToolCall(ToolCall(
            id: "2", name: "files_read", arguments: ["path": .string("a.md")]
        )).contains("a.md"))
        XCTAssertTrue(provider.describeToolCall(ToolCall(
            id: "3", name: "files_search", arguments: ["query": .string("budget")]
        )).contains("budget"))
        XCTAssertTrue(provider.describeToolCall(ToolCall(
            id: "4", name: "files_info", arguments: ["path": .string("plan.txt")]
        )).contains("plan.txt"))
    }

    // MARK: - Missing required parameters

    func testFilesReadFailsClosedWhenPathParameterIsMissing() async {
        let provider = DaemonReadOnlyFilesProvider(bridge: DaemonWorkspaceBridge())
        let input = AgentToolInput(
            toolName: "files_read",
            parameters: [:],
            context: .empty
        )
        let output = await provider.executeStandard(input)
        XCTAssertFalse(output.success, "files_read with no path must fail")
    }

    func testFilesSearchFailsClosedWhenQueryParameterIsMissing() async {
        let provider = DaemonReadOnlyFilesProvider(bridge: DaemonWorkspaceBridge())
        let input = AgentToolInput(
            toolName: "files_search",
            parameters: [:],
            context: .empty
        )
        let output = await provider.executeStandard(input)
        XCTAssertFalse(output.success, "files_search with no query must fail")
    }

    func testUnknownToolNameFailsClosed() async {
        let provider = DaemonReadOnlyFilesProvider(bridge: DaemonWorkspaceBridge())
        let input = AgentToolInput(
            toolName: "files_write", // not exposed by this provider
            parameters: ["path": .string("anything")],
            context: .empty
        )
        let output = await provider.executeStandard(input)
        XCTAssertFalse(output.success, "Unknown/unsupported tool must fail")
    }
}
