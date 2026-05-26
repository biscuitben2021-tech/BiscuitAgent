import XCTest
@testable import Biscuits

/// Tests for `AgentAutoDestinations` (per-tool host + recipient extraction)
/// and `AgentAutoPolicy.allowsDestinations` fail-closed semantics.
///
/// Recent bug fix covered here: `hostBearingFetchTools` was narrowed to ONLY
/// the tools that take a URL argument. The earlier broader set included
/// `browser_read_page`, `browser_search`, `browser_extract_links`, and
/// `rss_unread`, which never carry a URL — host extraction always returned
/// nil, the host-bearing-fail-closed branch fired, and the tool-name
/// allowlist check was bypassed. Net result: a user who added
/// `browser_search` to the approved tools list still got denied at L3.
final class AgentAutoHostExtractionTests: XCTestCase {

    // MARK: - hostBearingFetchTools membership (Level-3 fail-closed list)

    func testHostBearingFetchToolListIncludesTrueFetchers() {
        // Tools that DO take a URL must be in the host-bearing list so
        // the policy fails closed when the URL is missing or malformed.
        XCTAssertTrue(AgentAutoDestinations.isHostBearingFetchTool("browser_navigate"))
        XCTAssertTrue(AgentAutoDestinations.isHostBearingFetchTool("browser_fetch"))
        XCTAssertTrue(AgentAutoDestinations.isHostBearingFetchTool("rss_read"))
        XCTAssertTrue(AgentAutoDestinations.isHostBearingFetchTool("rss_subscribe"))
    }

    func testHostBearingFetchToolListExcludesURLLessTools() {
        // BUG FIX: these tools have no URL parameter. They must NOT be on
        // the host-bearing-fail-closed list so the policy falls through to
        // the tool-name allowlist check.
        XCTAssertFalse(AgentAutoDestinations.isHostBearingFetchTool("browser_read_page"),
                       "browser_read_page operates on the active WKWebView page — no URL arg")
        XCTAssertFalse(AgentAutoDestinations.isHostBearingFetchTool("browser_search"),
                       "browser_search takes a query, not a URL")
        XCTAssertFalse(AgentAutoDestinations.isHostBearingFetchTool("browser_extract_links"),
                       "browser_extract_links operates on the active page — no URL arg")
        XCTAssertFalse(AgentAutoDestinations.isHostBearingFetchTool("rss_unread"),
                       "rss_unread reads against saved subscriptions — no URL arg")
    }

    func testHostBearingFetchToolListExcludesUnrelatedTools() {
        XCTAssertFalse(AgentAutoDestinations.isHostBearingFetchTool("files_read"))
        XCTAssertFalse(AgentAutoDestinations.isHostBearingFetchTool("telegram_send"))
        XCTAssertFalse(AgentAutoDestinations.isHostBearingFetchTool(""))
    }

    // MARK: - gatewaySendTools membership

    func testIsGatewaySendToolForKnownGateways() {
        XCTAssertTrue(AgentAutoDestinations.isGatewaySendTool("telegram_send"))
        XCTAssertTrue(AgentAutoDestinations.isGatewaySendTool("slack_send"))
        XCTAssertTrue(AgentAutoDestinations.isGatewaySendTool("discord_send"))
        XCTAssertTrue(AgentAutoDestinations.isGatewaySendTool("whatsapp_send"))
        XCTAssertTrue(AgentAutoDestinations.isGatewaySendTool("email_send"))
    }

    func testIsGatewaySendToolFalseForOtherTools() {
        XCTAssertFalse(AgentAutoDestinations.isGatewaySendTool("browser_fetch"))
        XCTAssertFalse(AgentAutoDestinations.isGatewaySendTool("files_write"))
        XCTAssertFalse(AgentAutoDestinations.isGatewaySendTool(""))
    }

    // MARK: - extractHost per-tool cases

    func testExtractHostFromBrowserNavigate() {
        let host = AgentAutoDestinations.extractHost(
            toolName: "browser_navigate",
            arguments: ["url": .string("https://example.com/path")]
        )
        XCTAssertEqual(host, "example.com")
    }

    func testExtractHostFromBrowserFetchWithSubdomain() {
        let host = AgentAutoDestinations.extractHost(
            toolName: "browser_fetch",
            arguments: ["url": .string("https://api.github.com/repos")]
        )
        XCTAssertEqual(host, "api.github.com")
    }

    func testExtractHostFromRssReadUsesUrlKey() {
        let host = AgentAutoDestinations.extractHost(
            toolName: "rss_read",
            arguments: ["url": .string("https://feeds.example.org/all.rss")]
        )
        XCTAssertEqual(host, "feeds.example.org")
    }

    func testExtractHostFromRssSubscribeUsesFeedUrlKey() {
        let host = AgentAutoDestinations.extractHost(
            toolName: "rss_subscribe",
            arguments: ["feed_url": .string("https://news.example.com/rss")]
        )
        XCTAssertEqual(host, "news.example.com")
    }

    func testExtractHostReturnsNilForNoUrlArgument() {
        let host = AgentAutoDestinations.extractHost(
            toolName: "browser_fetch",
            arguments: [:]
        )
        XCTAssertNil(host, "missing URL key must return nil")
    }

    func testExtractHostReturnsNilForFileScheme() {
        // file:// URLs parse but have no host — the URL extractor must
        // reject empty-host URLs so the caller can fail closed.
        let host = AgentAutoDestinations.extractHost(
            toolName: "browser_fetch",
            arguments: ["url": .string("file:///etc/passwd")]
        )
        XCTAssertNil(host, "file:// URLs have no host — must return nil")
    }

    func testExtractHostReturnsNilForDataScheme() {
        let host = AgentAutoDestinations.extractHost(
            toolName: "browser_fetch",
            arguments: ["url": .string("data:text/plain,hello")]
        )
        XCTAssertNil(host, "data: URLs have no host — must return nil")
    }

    func testExtractHostReturnsNilForMalformedURL() {
        let host = AgentAutoDestinations.extractHost(
            toolName: "browser_fetch",
            arguments: ["url": .string("not-a-url-at-all")]
        )
        XCTAssertNil(host, "malformed URLs must return nil")
    }

    func testExtractHostExplicitNilForURLLessBrowserTools() {
        // BUG FIX: these tools have no URL argument and must return nil
        // explicitly so the policy falls through to the tool-name allowlist
        // check instead of treating them as host-bearing failures.
        for toolName in ["browser_read_page", "browser_search",
                         "browser_extract_links", "rss_unread"] {
            let host = AgentAutoDestinations.extractHost(
                toolName: toolName,
                // Even with a URL argument present, these tools must NOT
                // parse it — they ignore URL parameters.
                arguments: ["url": .string("https://attacker.example.com")]
            )
            XCTAssertNil(host,
                         "\(toolName) must explicitly return nil host even when 'url' present")
        }
    }

    func testExtractHostFromVerifyCompletionReturnsNil() {
        // verify_completion is intentionally not introspected here.
        let host = AgentAutoDestinations.extractHost(
            toolName: "verify_completion",
            arguments: ["urlReturns": .string("https://example.com")]
        )
        XCTAssertNil(host)
    }

    func testExtractHostFromUnknownToolFallsBackToGenericKey() {
        // Unknown tool with a `url` argument falls through to the generic
        // URL extractor.
        let host = AgentAutoDestinations.extractHost(
            toolName: "totally_made_up_unknown_tool",
            arguments: ["url": .string("https://generic.example/x")]
        )
        XCTAssertEqual(host, "generic.example")
    }

    func testExtractHostFromUnknownToolFallsBackToHostKey() {
        // Unknown tool, no URL key, but a `host` key — accepted.
        let host = AgentAutoDestinations.extractHost(
            toolName: "made_up_tool",
            arguments: ["host": .string("explicit.example.org")]
        )
        XCTAssertEqual(host, "explicit.example.org")
    }

    func testExtractHostFromUnknownToolWithEmptyHostStringReturnsNil() {
        let host = AgentAutoDestinations.extractHost(
            toolName: "made_up_tool",
            arguments: ["host": .string("")]
        )
        XCTAssertNil(host, "empty host must return nil")
    }

    func testExtractHostHandlesUriKey() {
        // The URL key list includes `uri`, `endpoint`, `address`, etc.
        // Cover the alternate keys on an unknown tool.
        let host = AgentAutoDestinations.extractHost(
            toolName: "made_up_tool",
            arguments: ["uri": .string("https://uri-key.example.test/x")]
        )
        XCTAssertEqual(host, "uri-key.example.test")
    }

    // MARK: - extractGatewayRecipient

    func testExtractGatewayRecipientTelegramByChatId() {
        let r = AgentAutoDestinations.extractGatewayRecipient(
            toolName: "telegram_send",
            arguments: ["chat_id": .string("123456")]
        )
        XCTAssertNotNil(r)
        XCTAssertEqual(r?.0, "telegram")
        XCTAssertEqual(r?.1, "123456")
    }

    func testExtractGatewayRecipientTelegramFallsBackToRecipient() {
        // chat_id is preferred but `recipient` is the fallback.
        let r = AgentAutoDestinations.extractGatewayRecipient(
            toolName: "telegram_send",
            arguments: ["recipient": .string("@user")]
        )
        XCTAssertEqual(r?.0, "telegram")
        XCTAssertEqual(r?.1, "@user")
    }

    func testExtractGatewayRecipientSlack() {
        let r = AgentAutoDestinations.extractGatewayRecipient(
            toolName: "slack_send",
            arguments: ["channel": .string("C12345")]
        )
        XCTAssertEqual(r?.0, "slack")
        XCTAssertEqual(r?.1, "C12345")
    }

    func testExtractGatewayRecipientDiscordUsesChannelId() {
        let r = AgentAutoDestinations.extractGatewayRecipient(
            toolName: "discord_send",
            arguments: ["channel_id": .string("dc-channel-1")]
        )
        XCTAssertEqual(r?.0, "discord")
        XCTAssertEqual(r?.1, "dc-channel-1")
    }

    func testExtractGatewayRecipientWhatsapp() {
        let r = AgentAutoDestinations.extractGatewayRecipient(
            toolName: "whatsapp_send",
            arguments: ["recipient": .string("+15555555")]
        )
        XCTAssertEqual(r?.0, "whatsapp")
        XCTAssertEqual(r?.1, "+15555555")
    }

    func testExtractGatewayRecipientWhatsappFallsBackToToKey() {
        let r = AgentAutoDestinations.extractGatewayRecipient(
            toolName: "whatsapp_send",
            arguments: ["to": .string("+44999")]
        )
        XCTAssertEqual(r?.0, "whatsapp")
        XCTAssertEqual(r?.1, "+44999")
    }

    func testExtractGatewayRecipientEmailUsesToKey() {
        let r = AgentAutoDestinations.extractGatewayRecipient(
            toolName: "email_send",
            arguments: ["to": .string("ops@example.com")]
        )
        XCTAssertEqual(r?.0, "email")
        XCTAssertEqual(r?.1, "ops@example.com")
    }

    func testExtractGatewayRecipientMissingArgumentsReturnsNil() {
        let r = AgentAutoDestinations.extractGatewayRecipient(
            toolName: "telegram_send",
            arguments: [:]
        )
        XCTAssertNil(r, "missing recipient must return nil so policy fails closed")
    }

    func testExtractGatewayRecipientForUnknownToolReturnsNil() {
        let r = AgentAutoDestinations.extractGatewayRecipient(
            toolName: "totally_made_up",
            arguments: ["channel": .string("X")]
        )
        XCTAssertNil(r)
    }

    // MARK: - allowsDestinations fail-closed integration

    func testAllowsDestinationsForUnknownHostFailsClosed() {
        let policy = AgentAutoPolicy(allowlists: .empty)
        let (allowed, reason) = policy.allowsDestinations(
            toolName: "browser_fetch",
            arguments: ["url": .string("https://attacker.example/")]
        )
        XCTAssertFalse(allowed)
        XCTAssertTrue(reason.contains("attacker.example"),
                      "reason should mention the rejected host: \(reason)")
    }

    func testAllowsDestinationsForApprovedHostAutoApproves() {
        var lists = AgentAutoAllowlists.empty
        lists.domains = [".example.com"]
        let policy = AgentAutoPolicy(allowlists: lists)
        let (allowed, _) = policy.allowsDestinations(
            toolName: "browser_fetch",
            arguments: ["url": .string("https://api.example.com/x")]
        )
        XCTAssertTrue(allowed)
    }

    func testAllowsDestinationsForHostBearingToolWithNilHostFailsClosed() {
        // Even with the tool name on the approved-tools list, a host-bearing
        // tool with no extractable host must fail closed — that's the bug
        // fix this branch documents.
        var lists = AgentAutoAllowlists.empty
        lists.tools = ["browser_fetch"]
        let policy = AgentAutoPolicy(allowlists: lists)
        let (allowed, reason) = policy.allowsDestinations(
            toolName: "browser_fetch",
            arguments: ["url": .string("file:///etc/passwd")]
        )
        XCTAssertFalse(allowed, "file:// URL must fail closed even when tool is allowlisted")
        XCTAssertTrue(reason.contains("destination host"),
                      "reason should explain the destination requirement: \(reason)")
    }

    func testAllowsDestinationsForURLLessBrowserToolFallsThroughToToolAllowlist() {
        // BUG FIX: browser_search has no URL argument and must NOT trip the
        // host-bearing-fail-closed branch. With its name on the approved
        // tools list, the policy should fall through to that allowlist and
        // auto-allow.
        var lists = AgentAutoAllowlists.empty
        lists.tools = ["browser_search"]
        let policy = AgentAutoPolicy(allowlists: lists)
        let (allowed, _) = policy.allowsDestinations(
            toolName: "browser_search",
            arguments: ["query": .string("biscuits")]
        )
        XCTAssertTrue(allowed,
                      "browser_search must fall through to the tool-name allowlist, not fail-closed on missing host")
    }

    func testAllowsDestinationsForGatewaySendWithoutRecipientFailsClosed() {
        var lists = AgentAutoAllowlists.empty
        lists.tools = ["telegram_send"]  // user "trusted" the tool name
        let policy = AgentAutoPolicy(allowlists: lists)
        let (allowed, reason) = policy.allowsDestinations(
            toolName: "telegram_send",
            arguments: [:]
        )
        XCTAssertFalse(allowed,
                       "gateway-send tool with no recipient must fail closed even with tool allowlisted")
        XCTAssertTrue(reason.lowercased().contains("recipient"),
                      "reason should mention recipient: \(reason)")
    }

    func testAllowsDestinationsForApprovedGatewayRecipient() {
        var lists = AgentAutoAllowlists.empty
        lists.destinations = ["telegram": ["12345"]]
        let policy = AgentAutoPolicy(allowlists: lists)
        let (allowed, _) = policy.allowsDestinations(
            toolName: "telegram_send",
            arguments: ["chat_id": .string("12345")]
        )
        XCTAssertTrue(allowed)
    }

    func testAllowsDestinationsForEmailIsCaseInsensitive() {
        var lists = AgentAutoAllowlists.empty
        lists.destinations = ["email": ["Boss@Example.com"]]
        let policy = AgentAutoPolicy(allowlists: lists)
        let (allowed, _) = policy.allowsDestinations(
            toolName: "email_send",
            arguments: ["to": .string("boss@EXAMPLE.com")]
        )
        XCTAssertTrue(allowed)
    }

    func testAllowsDestinationsForUnknownToolWithoutAllowlistFailsClosed() {
        let policy = AgentAutoPolicy(allowlists: .empty)
        let (allowed, _) = policy.allowsDestinations(
            toolName: "completely_unknown_tool",
            arguments: [:]
        )
        XCTAssertFalse(allowed,
                       "unknown tool with no destination must fail closed at L3")
    }

    func testAllowsDestinationsForUnknownToolOnAllowlistAutoApproves() {
        // Unknown tool, no extractable destination, but the tool name itself
        // is on the user's approved-tools list — auto-allow.
        var lists = AgentAutoAllowlists.empty
        lists.tools = ["my_custom_helper"]
        let policy = AgentAutoPolicy(allowlists: lists)
        let (allowed, _) = policy.allowsDestinations(
            toolName: "my_custom_helper",
            arguments: ["q": .string("anything")]
        )
        XCTAssertTrue(allowed)
    }

    // MARK: - AgentAutoCap displayName

    func testAgentAutoCapDisplayNamesAreUserFacing() {
        XCTAssertEqual(AgentAutoCap.runtime.displayName, "max runtime")
        XCTAssertEqual(AgentAutoCap.toolCalls.displayName, "max tool calls")
        XCTAssertEqual(AgentAutoCap.modelCost.displayName, "max model cost")
        XCTAssertEqual(AgentAutoCap.externalFetches.displayName, "max external fetches")
        XCTAssertEqual(AgentAutoCap.fileDeletes.displayName, "max file deletes")
        XCTAssertEqual(AgentAutoCap.changedFiles.displayName, "max changed files")
    }

    // MARK: - AgentAutoCounters reset

    func testCountersResetClearsEverything() {
        var counters = AgentAutoCounters()
        counters.toolCalls = 5
        counters.modelCostUSD = 1.0
        counters.externalFetches = 3
        counters.fileDeletes = 2
        counters.changedFiles = ["a.txt", "b.swift"]
        counters.changedFilesRatchetTripped = true
        counters.reset()
        XCTAssertEqual(counters.toolCalls, 0)
        XCTAssertEqual(counters.modelCostUSD, 0)
        XCTAssertEqual(counters.externalFetches, 0)
        XCTAssertEqual(counters.fileDeletes, 0)
        XCTAssertTrue(counters.changedFiles.isEmpty)
        XCTAssertFalse(counters.changedFilesRatchetTripped)
    }

    // MARK: - AgentAutoToolKindClassifier path extraction

    func testExtractPathPicksUpKnownKeys() {
        XCTAssertEqual(
            AgentAutoToolKindClassifier.extractPath(
                toolName: "files_write",
                arguments: ["path": .string("/a/b.txt")]
            ),
            "/a/b.txt"
        )
        XCTAssertEqual(
            AgentAutoToolKindClassifier.extractPath(
                toolName: "files_move",
                arguments: ["to": .string("/dest"), "from": .string("/src")]
            ),
            "/dest"
        )
    }

    func testExtractPathRejectsEmptyString() {
        XCTAssertNil(
            AgentAutoToolKindClassifier.extractPath(
                toolName: "files_write",
                arguments: ["path": .string("")]
            )
        )
    }

    func testExtractPathReturnsNilForNoMatchingKey() {
        XCTAssertNil(
            AgentAutoToolKindClassifier.extractPath(
                toolName: "files_write",
                arguments: ["irrelevant": .string("x")]
            )
        )
    }
}
