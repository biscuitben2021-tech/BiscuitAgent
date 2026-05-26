import XCTest
@testable import Biscuits

/// Tests that `CustomHTTPToolBridge.execute` routes its HTTP call through
/// `SSRFGuardedFetcher`, not raw `URLSession`.
///
/// The SSRF requirement (the project guardrails "Security Considerations") covers every
/// LLM-controlled URL: `browser_fetch`, `CustomHTTPToolBridge`, RSS, and
/// the verification gate. Custom HTTP tools take agent-supplied parameters
/// — and via path-template substitution, sometimes agent-supplied hostnames
/// — so they are exactly the surface the rebinding attack targets.
///
/// We can't reach the network in tests (and we don't want to), so we
/// observe the routing by pointing the manifest at a private/loopback
/// endpoint and verifying the bridge surfaces a "Request failed" error
/// rather than reaching the host. If the bridge ever regresses to raw
/// `URLSession.shared.data(for:)`, a loopback endpoint would either
/// connect (if anything is listening on that port) or surface a
/// different error class (NSURLErrorCannotConnectToHost), neither of
/// which matches the SSRFGuardedFetcher rejection signature.
@MainActor
final class CustomHTTPToolBridgeSSRFTests: XCTestCase {

    private func makeBridge(endpoint: String, method: CustomToolAction.HTTPMethod = .GET) -> CustomHTTPToolBridge {
        let manifest = CustomToolManifest(
            id: "ssrf-test-\(UUID().uuidString.prefix(8))",
            name: "SSRF Test",
            description: "test only",
            endpoint: endpoint,
            auth: CustomToolAuth(type: .none),
            tools: [
                CustomToolAction(
                    name: "fetch",
                    description: "Fetch from endpoint",
                    method: method
                )
            ],
            secretSource: .keychain
        )
        return CustomHTTPToolBridge(manifest: manifest)
    }

    // MARK: - Private IPv4 literals are rejected

    func testLoopbackIPv4EndpointFailsBeforeNetwork() async {
        let bridge = makeBridge(endpoint: "http://127.0.0.1:65535")
        let qualified = CustomToolManifest.qualifiedName(manifestID: bridge.manifest.id, actionName: "fetch")

        let result = await bridge.execute(ToolCall(name: qualified, arguments: [:]))

        XCTAssertTrue(result.isError, "Loopback endpoint must surface as error")
        XCTAssertTrue(
            result.content.hasPrefix("Request failed"),
            "Bridge must surface a Request failed (SSRFGuardedFetcher rejection), got: \(result.content)"
        )
    }

    func testRFC1918EndpointFailsBeforeNetwork() async {
        // 10.0.0.0/8 is RFC1918 private — SSRFGuardedFetcher rejects.
        let bridge = makeBridge(endpoint: "http://10.255.255.255:65535")
        let qualified = CustomToolManifest.qualifiedName(manifestID: bridge.manifest.id, actionName: "fetch")

        let result = await bridge.execute(ToolCall(name: qualified, arguments: [:]))

        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.hasPrefix("Request failed"))
    }

    func testLinkLocalIPv4EndpointFailsBeforeNetwork() async {
        // 169.254.0.0/16 — link-local. AWS metadata sits at 169.254.169.254;
        // SSRFGuardedFetcher must block the entire range, not just that IP.
        let bridge = makeBridge(endpoint: "http://169.254.169.254/latest/meta-data/")
        let qualified = CustomToolManifest.qualifiedName(manifestID: bridge.manifest.id, actionName: "fetch")

        let result = await bridge.execute(ToolCall(name: qualified, arguments: [:]))

        XCTAssertTrue(result.isError, "Cloud-metadata IP must be blocked")
        XCTAssertTrue(result.content.hasPrefix("Request failed"))
    }

    // MARK: - Private IPv6 literals are rejected

    func testIPv6LoopbackEndpointFailsBeforeNetwork() async {
        let bridge = makeBridge(endpoint: "http://[::1]:65535")
        let qualified = CustomToolManifest.qualifiedName(manifestID: bridge.manifest.id, actionName: "fetch")

        let result = await bridge.execute(ToolCall(name: qualified, arguments: [:]))

        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.hasPrefix("Request failed"))
    }

    // MARK: - Mutation method routing

    /// POST against a loopback IP must also be blocked. Custom HTTP tools
    /// that use POST/PUT/PATCH/DELETE go through the same SSRFGuardedFetcher
    /// path; the rejection happens before the body is sent.
    func testPostToLoopbackFailsBeforeNetwork() async {
        let bridge = makeBridge(endpoint: "http://127.0.0.1:65535", method: .POST)
        let qualified = CustomToolManifest.qualifiedName(manifestID: bridge.manifest.id, actionName: "fetch")

        let result = await bridge.execute(ToolCall(name: qualified, arguments: [:]))

        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.hasPrefix("Request failed"))
    }

    // MARK: - reportsAuthoritativeMutationStatus contract

    /// `CustomHTTPToolBridge` reports authoritative mutation status — this
    /// is what causes the router to escalate any non-GET action to
    /// `.confirm` even if the action name sounds read-only.
    func testReportsAuthoritativeMutationStatusForRecognizedToolNames() {
        let bridge = makeBridge(endpoint: "https://example.com", method: .POST)
        let qualified = CustomToolManifest.qualifiedName(manifestID: bridge.manifest.id, actionName: "fetch")

        XCTAssertTrue(bridge.reportsAuthoritativeMutationStatus(for: qualified))
        XCTAssertFalse(bridge.reportsAuthoritativeMutationStatus(for: "unrelated_tool"))
    }

    /// `isReadOnly` reflects the action's HTTP method, not its name. A
    /// POST action named `get_something` must NOT be treated as read-only
    /// — the matrix escalation depends on this.
    func testIsReadOnlyReflectsHTTPMethodNotName() {
        let getBridge = makeBridge(endpoint: "https://example.com", method: .GET)
        let getQualified = CustomToolManifest.qualifiedName(manifestID: getBridge.manifest.id, actionName: "fetch")
        XCTAssertTrue(getBridge.isReadOnly(getQualified))

        let postBridge = makeBridge(endpoint: "https://example.com", method: .POST)
        let postQualified = CustomToolManifest.qualifiedName(manifestID: postBridge.manifest.id, actionName: "fetch")
        XCTAssertFalse(postBridge.isReadOnly(postQualified))

        let deleteBridge = makeBridge(endpoint: "https://example.com", method: .DELETE)
        let deleteQualified = CustomToolManifest.qualifiedName(manifestID: deleteBridge.manifest.id, actionName: "fetch")
        XCTAssertFalse(deleteBridge.isReadOnly(deleteQualified))
    }

    // MARK: - Invalid URL surfaces clean error

    func testInvalidURLSurfacesInvalidEndpointError() async {
        let bridge = makeBridge(endpoint: "not-a-real-url with spaces")
        let qualified = CustomToolManifest.qualifiedName(manifestID: bridge.manifest.id, actionName: "fetch")

        let result = await bridge.execute(ToolCall(name: qualified, arguments: [:]))

        XCTAssertTrue(result.isError)
        // Either the URLComponents parse rejects it or SSRFGuardedFetcher's
        // unsupportedURL throws — both surface to the bridge as an error.
        XCTAssertTrue(
            result.content.contains("Invalid endpoint") || result.content.contains("Request failed"),
            "Invalid URL must produce a clean error, got: \(result.content)"
        )
    }

    // MARK: - Self-learn secret routing path

    /// A `.workspaceAgentTools` manifest with no live `credentialsLock`
    /// falls through to no-auth (per `SelfLearnSecretBridge.fetchSecret`'s
    /// nil-lock semantics). The bridge then makes the request without an
    /// Authorization header — which still hits the SSRF guard on a
    /// loopback endpoint, surfacing as "Request failed" rather than as
    /// a crash for the missing lock.
    func testSelfLearnManifestWithoutLockSafelyFallsThroughOnLoopback() async {
        let manifest = CustomToolManifest(
            id: "self-learn-test",
            name: "Self-Learn Test",
            description: "no live lock",
            endpoint: "http://127.0.0.1:65535",
            auth: CustomToolAuth(type: .bearer),
            tools: [
                CustomToolAction(name: "fetch", description: "x", method: .GET)
            ],
            secretSource: .workspaceAgentTools(keyName: "token")
        )
        let bridge = CustomHTTPToolBridge(manifest: manifest)
        // No credentialsLock set — bridge.credentialsLock stays nil.

        let qualified = CustomToolManifest.qualifiedName(manifestID: manifest.id, actionName: "fetch")
        let result = await bridge.execute(ToolCall(name: qualified, arguments: [:]))

        XCTAssertTrue(result.isError, "Loopback must still be blocked even when auth falls through to no-auth")
        XCTAssertTrue(result.content.hasPrefix("Request failed"))
    }
}
