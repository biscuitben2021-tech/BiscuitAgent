import XCTest
@testable import Biscuits

/// Tests for VMBrowserApp SSRF protection — URL validation that blocks
/// requests to localhost, private IPs, and cloud metadata endpoints.
@MainActor
final class VMBrowserAppSSRFTests: XCTestCase {

    // MARK: - Allowed URLs

    func testAllowsPublicHTTPS() throws {
        let url = URL(string: "https://example.com/page")!
        XCTAssertNoThrow(try VMBrowserApp.validateURLForFetch(url))
    }

    func testAllowsPublicHTTP() throws {
        let url = URL(string: "http://example.com/page")!
        XCTAssertNoThrow(try VMBrowserApp.validateURLForFetch(url))
    }

    func testAllowsPublicIPv4() throws {
        let url = URL(string: "https://93.184.216.34/page")!
        XCTAssertNoThrow(try VMBrowserApp.validateURLForFetch(url))
    }

    // MARK: - Blocked Schemes

    func testBlocksFileScheme() {
        let url = URL(string: "file:///etc/passwd")!
        XCTAssertThrowsError(try VMBrowserApp.validateURLForFetch(url)) { error in
            XCTAssertTrue(error is VMBrowserApp.BrowserURLError)
        }
    }

    func testBlocksFTPScheme() {
        let url = URL(string: "ftp://evil.com/payload")!
        XCTAssertThrowsError(try VMBrowserApp.validateURLForFetch(url))
    }

    // MARK: - Blocked Localhost

    func testBlocksLocalhostByName() {
        let url = URL(string: "http://localhost:8080/admin")!
        XCTAssertThrowsError(try VMBrowserApp.validateURLForFetch(url))
    }

    func testBlocksLoopbackIP() {
        let url = URL(string: "http://127.0.0.1/secret")!
        XCTAssertThrowsError(try VMBrowserApp.validateURLForFetch(url))
    }

    func testBlocksZeroIP() {
        let url = URL(string: "http://0.0.0.0/")!
        XCTAssertThrowsError(try VMBrowserApp.validateURLForFetch(url))
    }

    // MARK: - Blocked Private IP Ranges

    func testBlocksPrivate10Range() {
        let url = URL(string: "http://10.0.0.1/internal")!
        XCTAssertThrowsError(try VMBrowserApp.validateURLForFetch(url))
    }

    func testBlocksPrivate172Range() {
        let url = URL(string: "http://172.16.0.1/admin")!
        XCTAssertThrowsError(try VMBrowserApp.validateURLForFetch(url))
    }

    func testAllows172OutsidePrivateRange() throws {
        // 172.15.x.x is NOT private — only 172.16-31 is
        let url = URL(string: "http://172.15.0.1/ok")!
        XCTAssertNoThrow(try VMBrowserApp.validateURLForFetch(url))
    }

    func testBlocksPrivate192Range() {
        let url = URL(string: "http://192.168.1.1/router")!
        XCTAssertThrowsError(try VMBrowserApp.validateURLForFetch(url))
    }

    // MARK: - Blocked Cloud Metadata

    func testBlocksAWSMetadataIP() {
        let url = URL(string: "http://169.254.169.254/latest/meta-data/")!
        XCTAssertThrowsError(try VMBrowserApp.validateURLForFetch(url))
    }

    func testBlocksGoogleMetadataHostname() {
        let url = URL(string: "http://metadata.google.internal/computeMetadata/v1/")!
        XCTAssertThrowsError(try VMBrowserApp.validateURLForFetch(url))
    }

    // MARK: - Blocked Full Loopback Range

    func testBlocksLoopback127_0_0_2() {
        let url = URL(string: "http://127.0.0.2/")!
        XCTAssertThrowsError(try VMBrowserApp.validateURLForFetch(url))
    }

    func testBlocksLoopback127_255_255_255() {
        let url = URL(string: "http://127.255.255.255/")!
        XCTAssertThrowsError(try VMBrowserApp.validateURLForFetch(url))
    }
}
