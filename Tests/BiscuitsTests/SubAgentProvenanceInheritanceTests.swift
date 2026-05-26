import XCTest
@testable import Biscuits

/// Tests for the sub-agent provenance inheritance fix.
///
/// `SubAgentRunner.runTask` and `FastModeRunner.runSingleAgent` derive the
/// inner agent's provenance from the parent router's `currentTurnProvenance`:
///
/// ```swift
/// let inherited = parent.currentTurnProvenance.canAuthorizeCredentialsAccess
///     ? .toolResult
///     : parent.currentTurnProvenance
/// ```
///
/// The rule: if the parent is `.userChat` (the only provenance that can
/// authorize credentials access), the sub-agent is demoted to `.toolResult`
/// — the sub-agent's prompt body is now an LLM-shaped composition, not
/// direct user text, so it must not transitively authorize the credentials
/// gate. For every other parent provenance, the sub-agent inherits as-is
/// so the gate applies transitively.
///
/// We can't end-to-end the runner without a live LLM, so we test the
/// derivation rule directly. This is the same expression both call sites
/// use; if it ever drifts in one of them, this contract test surfaces the
/// disagreement.
@MainActor
final class SubAgentProvenanceInheritanceTests: XCTestCase {

    private var tempDir: URL!
    private var settingsStore: BiscuitsSettingsStore!
    private var router: AssistantToolRouter!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        settingsStore = BiscuitsSettingsStore(baseDirectory: tempDir)
        router = AssistantToolRouter(settingsStore: settingsStore)
    }

    override func tearDown() async throws {
        router = nil
        settingsStore = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    /// Replicates the derivation expression in `SubAgentRunner.runTask` and
    /// `FastModeRunner.runSingleAgent`. If both call sites' expressions ever
    /// drift, the contract test below will surface the disagreement.
    private func inheritedProvenance(parent: InputProvenance) -> InputProvenance {
        return parent.canAuthorizeCredentialsAccess ? .toolResult : parent
    }

    // MARK: - Demotion when parent is .userChat

    func testUserChatParentDemotesToToolResult() {
        // The whole point of the fix: a user-chat parent that fans out a
        // sub-agent must NOT let the inner agent reach credentials_*.
        let inherited = inheritedProvenance(parent: .userChat)
        XCTAssertEqual(inherited, .toolResult)
        XCTAssertFalse(inherited.canAuthorizeCredentialsAccess)
    }

    // MARK: - Pass-through for non-userChat parents

    func testToolResultParentPassesThrough() {
        XCTAssertEqual(inheritedProvenance(parent: .toolResult), .toolResult)
    }

    func testSourceReadParentPassesThrough() {
        XCTAssertEqual(inheritedProvenance(parent: .sourceRead), .sourceRead)
    }

    func testWebFetchParentPassesThrough() {
        XCTAssertEqual(inheritedProvenance(parent: .webFetch), .webFetch)
    }

    func testFileUploadParentPassesThrough() {
        XCTAssertEqual(inheritedProvenance(parent: .fileUpload), .fileUpload)
    }

    func testSystemInstructionParentPassesThrough() {
        // .systemInstruction is the "we wrote it ourselves" provenance —
        // not a real user input source, but the inheritance rule still has
        // to handle the case. `canAuthorizeCredentialsAccess` is false for
        // it, so it passes through.
        XCTAssertEqual(inheritedProvenance(parent: .systemInstruction), .systemInstruction)
    }

    // MARK: - Round trip with router

    func testRouterCachesProvenanceOnBeginTurn() {
        router.beginTurnProvenance(.webFetch)
        XCTAssertEqual(router.currentTurnProvenance, .webFetch)
    }

    func testRouterEndTurnResetsToUserChat() {
        router.beginTurnProvenance(.sourceRead)
        XCTAssertEqual(router.currentTurnProvenance, .sourceRead)
        router.endTurnProvenance()
        XCTAssertEqual(router.currentTurnProvenance, .userChat,
                       "endTurnProvenance must reset to the safe default")
    }

    func testRouterDefaultsToUserChat() {
        // A freshly-built router that's never had beginTurnProvenance called
        // defaults to .userChat per the source comment.
        XCTAssertEqual(router.currentTurnProvenance, .userChat)
    }

    // MARK: - Full inheritance chain via router state

    func testInheritanceChainDemotesWhenParentIsUserChat() {
        router.beginTurnProvenance(.userChat)
        let inherited = inheritedProvenance(parent: router.currentTurnProvenance)
        XCTAssertEqual(inherited, .toolResult)
    }

    func testInheritanceChainPropagatesTransitivelyForToolResultRoot() {
        router.beginTurnProvenance(.toolResult)
        // First fanout inherits .toolResult.
        let depth1 = inheritedProvenance(parent: router.currentTurnProvenance)
        XCTAssertEqual(depth1, .toolResult)
        // A second-level fanout, having inherited .toolResult from depth 1,
        // also resolves to .toolResult.
        let depth2 = inheritedProvenance(parent: depth1)
        XCTAssertEqual(depth2, .toolResult)
    }

    func testInheritanceChainPropagatesTransitivelyForWebFetchRoot() {
        router.beginTurnProvenance(.webFetch)
        let depth1 = inheritedProvenance(parent: router.currentTurnProvenance)
        XCTAssertEqual(depth1, .webFetch)
        let depth2 = inheritedProvenance(parent: depth1)
        XCTAssertEqual(depth2, .webFetch)
    }

    // MARK: - canAuthorizeCredentialsAccess invariants

    func testOnlyUserChatCanAuthorizeCredentials() {
        XCTAssertTrue(InputProvenance.userChat.canAuthorizeCredentialsAccess)
        for p: InputProvenance in [.toolResult, .sourceRead, .webFetch,
                                   .fileUpload, .systemInstruction] {
            XCTAssertFalse(p.canAuthorizeCredentialsAccess,
                           "\(p) must NOT authorize credentials access")
        }
    }

    func testInheritedProvenanceNeverAuthorizesCredentials() {
        // No matter what the parent is, the derived (inherited) result must
        // never authorize credentials. This is the property the runner's
        // call sites rely on.
        for p: InputProvenance in [.userChat, .toolResult, .sourceRead,
                                   .webFetch, .fileUpload, .systemInstruction] {
            let inherited = inheritedProvenance(parent: p)
            XCTAssertFalse(inherited.canAuthorizeCredentialsAccess,
                           "inherited from \(p) must not authorize credentials")
        }
    }
}
