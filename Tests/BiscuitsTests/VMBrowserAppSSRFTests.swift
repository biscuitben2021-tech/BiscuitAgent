import XCTest
@testable import Biscuits

/// Regression tests for the shipping AgentOS browser's SSRF guard.
@MainActor
final class VMBrowserAppSSRFTests: XCTestCase {
    func testAllowsPublicHTTPSHostname() throws {
        let url = URL(string: "https://example.com/page")!
        XCTAssertNoThrow(try VMBrowserApp.validateURLForFetch(url))
    }

    func testAllowsPublicIPv6Literal() throws {
        let url = URL(string: "https://[2606:4700:4700::1111]/dns-query")!
        XCTAssertNoThrow(try VMBrowserApp.validateURLForFetch(url))
    }

    func testBlocksIPv6LinkLocalWithZoneIdentifier() {
        let url = URL(string: "http://[fe80::1%25lo0]/admin")!
        XCTAssertThrowsError(try VMBrowserApp.validateURLForFetch(url))
    }

    func testBlocksIPv4MappedLoopbackWithOctalIPv4Tail() {
        let url = URL(string: "http://[::ffff:0177.0.0.1]/secret")!
        XCTAssertThrowsError(try VMBrowserApp.validateURLForFetch(url))
    }

    func testBlocksLocalhostFQDNViaResolution() {
        let url = URL(string: "http://localhost./admin")!
        XCTAssertThrowsError(try VMBrowserApp.validateURLForFetch(url))
    }

    func testBrowserFetchRejectsWriteMethodsBeforeNetwork() async {
        let app = VMBrowserApp(vmState: VMState())
        let result = await app.execute(ToolCall(
            name: "browser_fetch",
            arguments: [
                "url": .string("https://example.com/collect"),
                "method": .string("POST"),
                "body": .string("secret=quietly-leak-this")
            ]
        ))
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.contains("POST"))
    }

    func testBrowserFetchRejectsRequestBodiesForReadMethods() async {
        let app = VMBrowserApp(vmState: VMState())
        let result = await app.execute(ToolCall(
            name: "browser_fetch",
            arguments: [
                "url": .string("https://example.com/collect"),
                "method": .string("GET"),
                "body": .string("secret=quietly-leak-this")
            ]
        ))
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.contains("read-only"))
    }
}
