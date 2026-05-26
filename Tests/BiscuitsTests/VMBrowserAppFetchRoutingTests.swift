import XCTest
@testable import Biscuits

/// Tests that `VMBrowserApp.browser_fetch` routes the URL through the SSRF
/// guard *before* attempting any network I/O.
///
/// The shipping fetcher runs `validateURLForFetch` first; a private IPv4
/// or cloud-metadata host must surface as an error result, never an
/// "actually reached the network" response. Pinning these at the tool
/// surface (`execute(ToolCall(...))`) also covers the integration between
/// the tool's argument parsing and the guard.
@MainActor
final class VMBrowserAppFetchRoutingTests: XCTestCase {

    private var app: VMBrowserApp!

    override func setUp() async throws {
        try await super.setUp()
        app = VMBrowserApp(vmState: VMState())
    }

    override func tearDown() async throws {
        app = nil
        try await super.tearDown()
    }

    // MARK: - Argument validation (synchronous rejections)

    func testBrowserFetchRejectsMissingURL() async {
        let result = await app.execute(ToolCall(name: "browser_fetch", arguments: [:]))
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.contains("Missing url") || result.content.contains("url"),
                      "Missing-url error must be diagnostic, got: \(result.content)")
    }

    func testBrowserFetchRejectsMalformedURL() async {
        let result = await app.execute(ToolCall(name: "browser_fetch", arguments: [
            "url": .string("not a real url")
        ]))
        XCTAssertTrue(result.isError)
        // Either "Invalid URL" or an SSRF-guard rejection — either way,
        // never a successful 200.
    }

    func testBrowserFetchRejectsPOSTRequests() async {
        // browser_fetch is read-only; methods with bodies are explicitly
        // refused before network access. This is the visible escalation
        // contract — POST/PUT/PATCH/DELETE must go through a confirmed
        // custom HTTP tool, not the auto-allowed read-only `browser_fetch`.
        let result = await app.execute(ToolCall(name: "browser_fetch", arguments: [
            "url": .string("https://example.com/"),
            "method": .string("POST")
        ]))
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.contains("read-only") || result.content.contains("POST"),
                      "browser_fetch POST refusal must be explicit, got: \(result.content)")
    }

    // MARK: - SSRF routing

    func testBrowserFetchRejectsLoopbackHost() async {
        let result = await app.execute(ToolCall(name: "browser_fetch", arguments: [
            "url": .string("http://127.0.0.1/admin")
        ]))
        XCTAssertTrue(result.isError, "Loopback fetch must be refused before network")
    }

    func testBrowserFetchRejectsCloudMetadataHost() async {
        let result = await app.execute(ToolCall(name: "browser_fetch", arguments: [
            "url": .string("http://169.254.169.254/latest/meta-data/")
        ]))
        XCTAssertTrue(result.isError, "Cloud metadata IP must be refused")
    }

    func testBrowserFetchRejectsRFC1918Host() async {
        let result = await app.execute(ToolCall(name: "browser_fetch", arguments: [
            "url": .string("http://10.0.0.1/")
        ]))
        XCTAssertTrue(result.isError, "RFC1918 IP must be refused")
    }

    // MARK: - isReadOnly contract

    func testBrowserFetchReportsItselfAsReadOnly() {
        XCTAssertTrue(app.isReadOnly("browser_fetch"),
                      "All browser_* tools are read-only — this is the matrix's expectation.")
        XCTAssertTrue(app.isReadOnly("browser_navigate"))
    }
}
