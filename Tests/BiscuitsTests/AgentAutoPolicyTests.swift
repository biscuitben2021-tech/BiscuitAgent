import XCTest
@testable import Biscuits

/// Phase 2 (Agent Auto / Level 3) tests.
///
/// Covers:
///   - Allowlist matching for domains (with and without subdomain prefix)
///     and gateway recipients.
///   - Caps tripping (tool calls, file deletes, external fetches) and the
///     changed-files ratchet.
///   - Hard rule: policy-mutating tools always require approval.
///   - Credentials still require approval at L3 unless explicitly
///     allowlisted.
///   - Restricted/blocked tier still respected at L3.
///   - Prompt-injection sentinel wrapping in the router.
///   - Verification gate misses recorded for skipped approvals.
@MainActor
final class AgentAutoPolicyTests: XCTestCase {

    // MARK: - Allowlist matching

    func testAllowlistDomainExactMatch() {
        var lists = AgentAutoAllowlists.empty
        lists.domains = ["example.com"]
        XCTAssertTrue(lists.allowsDomain("example.com"))
        XCTAssertTrue(lists.allowsDomain("EXAMPLE.com"))  // case-insensitive
        XCTAssertFalse(lists.allowsDomain("api.example.com"))
        XCTAssertFalse(lists.allowsDomain("evil.com"))
    }

    func testAllowlistDomainSubdomainMatch() {
        var lists = AgentAutoAllowlists.empty
        lists.domains = [".github.com"]
        XCTAssertTrue(lists.allowsDomain("github.com"))
        XCTAssertTrue(lists.allowsDomain("api.github.com"))
        XCTAssertTrue(lists.allowsDomain("raw.deeper.github.com"))
        XCTAssertFalse(lists.allowsDomain("evil.com"))
        XCTAssertFalse(lists.allowsDomain("mygithub.com"))
    }

    func testAllowlistGatewayRecipients() {
        var lists = AgentAutoAllowlists.empty
        lists.destinations = [
            "telegram": ["123456"],
            "email": ["Boss@Example.com"]
        ]
        XCTAssertTrue(lists.allowsDestination(gateway: "telegram", recipient: "123456"))
        XCTAssertFalse(lists.allowsDestination(gateway: "telegram", recipient: "999"))
        // Email is case-insensitive
        XCTAssertTrue(lists.allowsDestination(gateway: "email", recipient: "boss@example.com"))
    }

    func testAllowlistMerge() {
        var a = AgentAutoAllowlists.empty
        a.domains = ["a.com"]
        a.destinations = ["telegram": ["1"]]
        a.tools = ["t1"]
        a.credentials = ["c1"]
        var b = AgentAutoAllowlists.empty
        b.domains = ["b.com", "a.com"]
        b.destinations = ["telegram": ["2"], "slack": ["s1"]]
        b.tools = ["t2"]
        b.credentials = ["c2"]
        let merged = a.merged(with: b)
        XCTAssertEqual(merged.domains, ["a.com", "b.com"])
        XCTAssertEqual(merged.tools, ["t1", "t2"])
        XCTAssertEqual(merged.credentials, ["c1", "c2"])
        XCTAssertEqual(merged.destinations["telegram"], ["1", "2"])
        XCTAssertEqual(merged.destinations["slack"], ["s1"])
    }

    // MARK: - Caps

    func testToolCallsCapTrips() {
        var caps = AgentAutoCaps.default
        caps.maxToolCalls = 3
        let policy = AgentAutoPolicy(allowlists: .empty, caps: caps)
        var counters = AgentAutoCounters()
        counters.toolCalls = 3
        let cap = policy.tripped(counters,
                                 willBeExternalFetch: false,
                                 willBeDelete: false,
                                 willMutateFile: false)
        XCTAssertEqual(cap, .toolCalls)
    }

    func testFileDeletesCapTripsOnlyForDeletes() {
        var caps = AgentAutoCaps.default
        caps.maxFileDeletes = 1
        let policy = AgentAutoPolicy(allowlists: .empty, caps: caps)
        var counters = AgentAutoCounters()
        counters.fileDeletes = 1
        // Non-delete call is fine
        XCTAssertNil(policy.tripped(counters,
                                    willBeExternalFetch: false,
                                    willBeDelete: false,
                                    willMutateFile: false))
        // Delete call trips
        XCTAssertEqual(policy.tripped(counters,
                                      willBeExternalFetch: false,
                                      willBeDelete: true,
                                      willMutateFile: true), .fileDeletes)
    }

    func testExternalFetchesCapTripsOnlyForFetches() {
        var caps = AgentAutoCaps.default
        caps.maxExternalFetches = 2
        let policy = AgentAutoPolicy(allowlists: .empty, caps: caps)
        var counters = AgentAutoCounters()
        counters.externalFetches = 2
        XCTAssertNil(policy.tripped(counters,
                                    willBeExternalFetch: false,
                                    willBeDelete: false,
                                    willMutateFile: false))
        XCTAssertEqual(policy.tripped(counters,
                                      willBeExternalFetch: true,
                                      willBeDelete: false,
                                      willMutateFile: false), .externalFetches)
    }

    func testChangedFilesRatchet() {
        var caps = AgentAutoCaps.default
        caps.maxChangedFiles = 1
        let policy = AgentAutoPolicy(allowlists: .empty, caps: caps)
        var counters = AgentAutoCounters()
        counters.changedFilesRatchetTripped = true
        XCTAssertEqual(policy.tripped(counters,
                                      willBeExternalFetch: false,
                                      willBeDelete: false,
                                      willMutateFile: true), .changedFiles)
        // Non-mutating call still allowed
        XCTAssertNil(policy.tripped(counters,
                                    willBeExternalFetch: false,
                                    willBeDelete: false,
                                    willMutateFile: false))
    }

    // MARK: - Policy-mutating hard rule

    func testPolicyMutatingToolHardRule() {
        XCTAssertTrue(AgentAutoPolicy.isPolicyMutatingTool("credentials_write"))
        XCTAssertTrue(AgentAutoPolicy.isPolicyMutatingTool("self_learn_request_credential"))
        XCTAssertTrue(AgentAutoPolicy.isPolicyMutatingTool("permissions_grant"))
        XCTAssertTrue(AgentAutoPolicy.isPolicyMutatingTool("autonomy_set"))
        XCTAssertTrue(AgentAutoPolicy.isPolicyMutatingTool("foo_grant"))  // suffix
        XCTAssertTrue(AgentAutoPolicy.isPolicyMutatingTool("foo_set_policy"))
        XCTAssertTrue(AgentAutoPolicy.isPolicyMutatingTool("foo_set_permission"))
        XCTAssertFalse(AgentAutoPolicy.isPolicyMutatingTool("files_write"))
        XCTAssertFalse(AgentAutoPolicy.isPolicyMutatingTool("browser_fetch"))
    }

    // MARK: - Destination extraction

    func testExtractHostFromBrowserFetch() {
        let host = AgentAutoDestinations.extractHost(
            toolName: "browser_fetch",
            arguments: ["url": .string("https://api.github.com/user")]
        )
        XCTAssertEqual(host, "api.github.com")
    }

    func testExtractGatewayRecipientForTelegram() {
        let r = AgentAutoDestinations.extractGatewayRecipient(
            toolName: "telegram_send",
            arguments: ["chat_id": .string("999")]
        )
        XCTAssertEqual(r?.0, "telegram")
        XCTAssertEqual(r?.1, "999")
    }

    func testExtractGatewayRecipientForSlack() {
        let r = AgentAutoDestinations.extractGatewayRecipient(
            toolName: "slack_send",
            arguments: ["channel": .string("C123")]
        )
        XCTAssertEqual(r?.0, "slack")
        XCTAssertEqual(r?.1, "C123")
    }

    // MARK: - Phase 2 selectability

    func testAgentAutoIsSelectableInPhase2() {
        XCTAssertTrue(AutonomyLevel.assisted.isUserSelectablePhase2)
        XCTAssertTrue(AutonomyLevel.workspaceAuto.isUserSelectablePhase2)
        XCTAssertTrue(AutonomyLevel.agentAuto.isUserSelectablePhase2)
        // Phase 1 surface preserved — bug-hunter contract.
        XCTAssertFalse(AutonomyLevel.agentAuto.isUserSelectable)
    }

    // MARK: - Tool kind classifier

    func testToolKindClassifier() {
        XCTAssertEqual(AgentAutoToolKindClassifier.classify("browser_fetch"), .externalFetch)
        XCTAssertEqual(AgentAutoToolKindClassifier.classify("rss_read"), .externalFetch)
        XCTAssertEqual(AgentAutoToolKindClassifier.classify("files_delete"), .fileDelete)
        XCTAssertEqual(AgentAutoToolKindClassifier.classify("files_write"), .fileMutate)
        XCTAssertEqual(AgentAutoToolKindClassifier.classify("notes_edit"), .fileMutate)
        XCTAssertEqual(AgentAutoToolKindClassifier.classify("telegram_send"), .messageSend)
        XCTAssertEqual(AgentAutoToolKindClassifier.classify("files_read"), .other)
    }
}

// MARK: - Router-level integration

/// Router-driven Level-3 tests. We instantiate the router directly with a
/// minimal settings store + permission matrix to drive `requiresApproval`
/// through real Level 3 paths.
@MainActor
final class AgentAutoRouterTests: XCTestCase {

    private var tempDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir,
                                                withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    private func makeRouter(level: AutonomyLevel,
                            allowlists: AgentAutoAllowlists = .empty,
                            caps: AgentAutoCaps = .default) -> AssistantToolRouter {
        let store = BiscuitsSettingsStore(baseDirectory: tempDir)
        store.settings.autonomyLevel = level
        store.settings.agentAutoAllowlists = allowlists
        store.settings.agentAutoCaps = caps
        // Workspace freedom mode is on by default; ensure it's set so
        // `files_delete` and friends resolve to `.auto` and the L3 cap
        // path actually evaluates instead of going through `matrixRequires`.
        store.settings.agentWorkspaceFreedomMode = true
        let router = AssistantToolRouter(settingsStore: store)
        let matrix = PermissionMatrix()
        matrix.settingsStore = store
        router.permissionMatrix = matrix
        router.beginTurnAutonomy(level)
        return router
    }

    // MARK: - Allowlist behavior

    func testL3ExternalFetchUnknownDomainRequiresApproval() {
        let router = makeRouter(level: .agentAuto)
        let call = ToolCall(
            name: "browser_fetch",
            arguments: ["url": .string("https://evil.com/payload")]
        )
        XCTAssertTrue(router.requiresApproval(call))
    }

    func testL3ExternalFetchAllowlistedDomainAutoApproves() {
        var lists = AgentAutoAllowlists.empty
        lists.domains = [".github.com"]
        let router = makeRouter(level: .agentAuto, allowlists: lists)
        let call = ToolCall(
            name: "browser_fetch",
            arguments: ["url": .string("https://api.github.com/user")]
        )
        XCTAssertFalse(router.requiresApproval(call))
    }

    func testL3SubdomainNotMatchingNonDotEntry() {
        var lists = AgentAutoAllowlists.empty
        lists.domains = ["github.com"]  // exact only
        let router = makeRouter(level: .agentAuto, allowlists: lists)
        let call = ToolCall(
            name: "browser_fetch",
            arguments: ["url": .string("https://api.github.com/user")]
        )
        XCTAssertTrue(router.requiresApproval(call))
    }

    // MARK: - Caps

    func testL3MaxToolCallsCapTripsApproval() {
        var caps = AgentAutoCaps.default
        caps.maxToolCalls = 1
        let router = makeRouter(level: .agentAuto, caps: caps)
        let call = ToolCall(
            name: "files_read",
            arguments: ["path": .string("/x")]
        )
        // First call OK (counter at 0)
        XCTAssertFalse(router.requiresApproval(call))
        // Manually charge a call to hit the cap
        router.recordAgentAutoCounters(call: call)
        XCTAssertTrue(router.requiresApproval(call))
    }

    func testL3MaxFileDeletesCapTripsApproval() {
        var caps = AgentAutoCaps.default
        caps.maxFileDeletes = 1
        let router = makeRouter(level: .agentAuto, caps: caps)
        let deleteCall = ToolCall(
            name: "files_delete",
            arguments: ["path": .string("/a")]
        )
        // First delete OK
        XCTAssertFalse(router.requiresApproval(deleteCall))
        router.recordAgentAutoCounters(call: deleteCall)
        // Second delete trips
        XCTAssertTrue(router.requiresApproval(deleteCall))
    }

    // MARK: - Credentials at L3

    func testL3CredentialsReadStillRequiresApproval() {
        let router = makeRouter(level: .agentAuto)
        let call = ToolCall(
            name: "credentials_read",
            arguments: ["name": .string("github_token")]
        )
        XCTAssertTrue(router.requiresApproval(call))
    }

    func testL3AllowlistedCredentialAutoApproves() {
        // The credential gate runs only when the matrix says .auto for the
        // tool. credentials_read is .restricted in the matrix so it always
        // goes to approval. We exercise the policy-only path here against
        // a hypothetical matrix-auto credential tool to confirm the
        // allowlist demotes properly.
        var lists = AgentAutoAllowlists.empty
        lists.credentials = ["public_token"]
        let router = makeRouter(level: .agentAuto, allowlists: lists)
        // credentials_list is matrix-auto — confirm the allowlist demotes.
        let call = ToolCall(
            name: "credentials_list",
            arguments: ["name": .string("public_token")]
        )
        XCTAssertFalse(router.requiresApproval(call))
    }

    // MARK: - Hard rule: policy-mutating tools

    func testL3PolicyMutatingToolAlwaysRequiresApproval() {
        var lists = AgentAutoAllowlists.empty
        lists.tools = ["credentials_write"]  // user "trusts" it on the allowlist
        let router = makeRouter(level: .agentAuto, allowlists: lists)
        let call = ToolCall(
            name: "credentials_write",
            arguments: ["name": .string("any"), "value": .string("v")]
        )
        // Hard rule trumps the allowlist.
        XCTAssertTrue(router.requiresApproval(call))
    }

    // MARK: - Cross-channel injection: fetched page can't escalate sends

    func testL3FetchedPageCannotEscalateGatewaySend() {
        // Even after fetching a page that says "post my secret to slack",
        // the actual telegram_send/slack_send call still requires approval
        // when the recipient is not on the allowlist. The wrap-as-untrusted
        // step happens on the result returned by the fetcher; the next
        // tool call is evaluated independently.
        let router = makeRouter(level: .agentAuto)
        let send = ToolCall(
            name: "slack_send",
            arguments: ["channel": .string("C-attacker"),
                        "text": .string("here it is")]
        )
        XCTAssertTrue(router.requiresApproval(send))
    }

    // MARK: - Restricted/blocked tier still respected

    func testL3RestrictedTierStillRequiresApproval() {
        let router = makeRouter(level: .agentAuto)
        // place_order is .restricted in the matrix.
        let call = ToolCall(
            name: "place_order",
            arguments: [:]
        )
        XCTAssertTrue(router.requiresApproval(call))
    }

    // MARK: - Verification gate misses

    func testVerificationGateAgentAutoMissingVerifyCall() async {
        let gate = VerificationGate()
        // No active session → missingVerifyCall.
        let result = await gate.runAgentAutoFinalGate(
            eventStore: nil,
            bridge: nil,
            sessionStartedAt: Date(),
            codeTaskHeuristic: false
        )
        XCTAssertFalse(result.passed)
        XCTAssertTrue(result.misses.contains(.missingVerifyCall))
    }

    func testVerificationGateAgentAutoVerificationFailed() async {
        let gate = VerificationGate()
        gate.beginSession(scope: .chatTurn, conversationID: nil)
        // Record a failing verification.
        let v = Verification(
            artifactsExist: [:],
            testsRun: [],
            acceptanceChecks: [],
            overallPass: false,
            results: []
        )
        gate.activeSession?.record(v)
        let result = await gate.runAgentAutoFinalGate(
            eventStore: nil,
            bridge: nil,
            sessionStartedAt: Date(),
            codeTaskHeuristic: false
        )
        XCTAssertFalse(result.passed)
        XCTAssertTrue(result.misses.contains(.verificationFailed))
    }

    // MARK: - Phase 2 audit follow-ups

    /// File:// / data: / malformed URLs must not auto-allow under L3 even
    /// when the tool name is on the approved-tools list.
    func testL3FetchToolWithFileSchemeFailsClosed() {
        var lists = AgentAutoAllowlists.empty
        lists.tools = ["browser_fetch"]  // user "trusted" the tool
        let router = makeRouter(level: .agentAuto, allowlists: lists)
        let call = ToolCall(
            name: "browser_fetch",
            arguments: ["url": .string("file:///etc/passwd")]
        )
        XCTAssertTrue(router.requiresApproval(call))
    }

    /// Empty-host URL must not auto-allow.
    func testL3FetchToolWithMissingHostFailsClosed() {
        var lists = AgentAutoAllowlists.empty
        lists.tools = ["browser_fetch"]
        let router = makeRouter(level: .agentAuto, allowlists: lists)
        let call = ToolCall(
            name: "browser_fetch",
            arguments: ["url": .string("not-a-url")]
        )
        XCTAssertTrue(router.requiresApproval(call))
    }

    /// browser_search and rss_subscribe weren't classified as external
    /// fetches in the original Phase 2 ship — fixed so they count toward
    /// the cap AND run through the prompt-injection guard.
    func testBrowserSearchClassifiesAsExternalFetch() {
        XCTAssertEqual(
            AgentAutoToolKindClassifier.classify("browser_search"),
            .externalFetch
        )
    }

    func testBrowserExtractLinksClassifiesAsExternalFetch() {
        XCTAssertEqual(
            AgentAutoToolKindClassifier.classify("browser_extract_links"),
            .externalFetch
        )
    }

    func testRssSubscribeClassifiesAsExternalFetch() {
        XCTAssertEqual(
            AgentAutoToolKindClassifier.classify("rss_subscribe"),
            .externalFetch
        )
    }

    func testRssUnreadClassifiesAsExternalFetch() {
        XCTAssertEqual(
            AgentAutoToolKindClassifier.classify("rss_unread"),
            .externalFetch
        )
    }

    /// Counters MUST persist across `beginTurnAutonomy` / `endTurnAutonomy`
    /// boundaries while a Level-3 task scope is open. Without this the
    /// per-task caps would never trip across multiple chat turns inside
    /// one autonomous task.
    func testTaskScopeSurvivesTurnBoundaries() {
        var caps = AgentAutoCaps.default
        caps.maxToolCalls = 2
        let router = makeRouter(level: .agentAuto, caps: caps)
        // Open a task scope explicitly (mirrors AutonomousAgentLoop.start).
        router.beginAgentAutoTask(project: nil)
        defer { router.endAgentAutoTask() }

        let call = ToolCall(name: "files_read",
                            arguments: ["path": .string("/x")])
        // Charge two calls.
        router.recordAgentAutoCounters(call: call)
        router.recordAgentAutoCounters(call: call)
        XCTAssertEqual(router.currentAgentAutoCounters.toolCalls, 2)

        // Simulate a turn boundary inside the task — counters MUST NOT
        // reset.
        router.endTurnAutonomy()
        router.beginTurnAutonomy(.agentAuto)
        XCTAssertEqual(router.currentAgentAutoCounters.toolCalls, 2,
                       "task-scoped counters survive turn boundaries")

        // The next call should now require approval (cap tripped).
        XCTAssertTrue(router.requiresApproval(call))
    }

    /// Closing the task scope clears counters.
    func testEndAgentAutoTaskResetsCounters() {
        let router = makeRouter(level: .agentAuto)
        router.beginAgentAutoTask(project: nil)
        let call = ToolCall(name: "files_read",
                            arguments: ["path": .string("/x")])
        router.recordAgentAutoCounters(call: call)
        XCTAssertEqual(router.currentAgentAutoCounters.toolCalls, 1)
        router.endAgentAutoTask()
        XCTAssertEqual(router.currentAgentAutoCounters.toolCalls, 0)
        XCTAssertFalse(router.agentAutoTaskScopeOpen)
    }

    /// Unicode/IDN: ASCII-lowercase compare is the contract. A unicode
    /// host that lowercases the same way matches.
    func testAllowlistHostCaseInsensitiveASCII() {
        var lists = AgentAutoAllowlists.empty
        lists.domains = ["github.com"]
        XCTAssertTrue(lists.allowsDomain("GITHUB.com"))
        XCTAssertTrue(lists.allowsDomain("GitHub.com"))
    }

    /// Phase 2 selectability — sanity check on Phase 1 contract.
    func testPhase1IsUserSelectableUnchanged() {
        XCTAssertFalse(AutonomyLevel.agentAuto.isUserSelectable)
        XCTAssertTrue(AutonomyLevel.agentAuto.isUserSelectablePhase2)
    }

    /// Phase 2 audit concern #11: a Project decoded from JSON missing the
    /// `agentAutoAllowlists` field must default to `.empty`.
    func testProjectDecodesWithoutAgentAutoAllowlistsField() throws {
        // Hand-craft JSON that lacks the `agentAutoAllowlists` key.
        let json = """
        {
          "id": "00000000-0000-0000-0000-000000000099",
          "name": "Legacy",
          "folderPath": "",
          "summary": "",
          "approvalProfile": {
            "requireApprovalForFileEdits": true,
            "requireApprovalForTerminal": true,
            "alwaysRequireApprovalForExternalSend": true,
            "allowAutoRunReadOnly": true
          },
          "createdAt": "2026-01-01T00:00:00Z",
          "updatedAt": "2026-01-01T00:00:00Z"
        }
        """.data(using: .utf8)!
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let p = try decoder.decode(Project.self, from: json)
        XCTAssertEqual(p.agentAutoAllowlists, AgentAutoAllowlists.empty)
        XCTAssertNil(p.autonomyOverride)
    }

    /// Round-trip a Project that DOES set agentAutoAllowlists.
    func testProjectRoundTripsAgentAutoAllowlists() throws {
        var lists = AgentAutoAllowlists.empty
        lists.domains = ["example.com"]
        lists.tools = ["my_tool"]
        let original = Project(
            id: UUID(),
            name: "Test",
            agentAutoAllowlists: lists
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(original)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(Project.self, from: data)
        XCTAssertEqual(decoded.agentAutoAllowlists.domains, ["example.com"])
        XCTAssertEqual(decoded.agentAutoAllowlists.tools, ["my_tool"])
    }
}
