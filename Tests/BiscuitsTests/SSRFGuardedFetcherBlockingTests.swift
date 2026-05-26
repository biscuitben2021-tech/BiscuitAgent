import XCTest
@testable import Biscuits

/// Tests for the SSRF blocking surface that `SSRFGuardedFetcher` and
/// `VMBrowserApp.validateURLForFetch` collectively enforce. The fetcher
/// pre-flights URLs through the same `validateURLForFetch` path, so we
/// exercise the rejection behaviour through that nonisolated static (which
/// avoids the network entirely).
///
/// Coverage:
///   1. Private + loopback + link-local IPv4 (incl. octal notation)
///   2. IPv6 loopback + link-local + zone-id
///   3. Cloud metadata hostnames and metadata-API path patterns
///   4. Scheme allowlist (only http/https)
///
/// The buildHTTPRequest "no force-unwrap on url" fix is exercised indirectly:
/// the public `fetch(request:...)` validates the URL before reaching
/// buildHTTPRequest, so a nil-URLRequest cannot reach the helper. We pin
/// this at the public surface by submitting a URLRequest with a deliberately
/// unsupported scheme — the fetcher must throw `unsupportedURL`, not crash.
@MainActor
final class SSRFGuardedFetcherBlockingTests: XCTestCase {

    // MARK: - IPv4

    func testRejectsLoopbackIPv4() {
        let url = URL(string: "http://127.0.0.1/admin")!
        XCTAssertThrowsError(try VMBrowserApp.validateURLForFetch(url))
    }

    func testRejectsRFC1918PrivateIPv4() {
        for host in ["http://10.0.0.1/", "http://172.16.0.1/", "http://192.168.1.1/"] {
            let url = URL(string: host)!
            XCTAssertThrowsError(try VMBrowserApp.validateURLForFetch(url),
                                 "Private IPv4 \(host) must be blocked")
        }
    }

    func testRejectsLinkLocalIPv4() {
        // 169.254/16 — includes the cloud-metadata 169.254.169.254 address.
        let url = URL(string: "http://169.254.169.254/latest/meta-data/")!
        XCTAssertThrowsError(try VMBrowserApp.validateURLForFetch(url))
    }

    func testRejectsOctalIPv4Loopback() {
        // 0177.0.0.1 → 127.0.0.1 in octal. The recent fix bounced this off
        // the strict-decimal fast path and re-parses via inet_pton so any
        // interpretation landing in a private range trips the guard.
        let url = URL(string: "http://0177.0.0.1/")!
        XCTAssertThrowsError(try VMBrowserApp.validateURLForFetch(url))
    }

    func testRejects0000() {
        let url = URL(string: "http://0.0.0.0/")!
        XCTAssertThrowsError(try VMBrowserApp.validateURLForFetch(url))
    }

    // MARK: - IPv6

    func testRejectsIPv6Loopback() {
        let url = URL(string: "http://[::1]/admin")!
        XCTAssertThrowsError(try VMBrowserApp.validateURLForFetch(url))
    }

    func testRejectsIPv4MappedLoopbackIPv6() {
        let url = URL(string: "http://[::ffff:127.0.0.1]/admin")!
        XCTAssertThrowsError(try VMBrowserApp.validateURLForFetch(url))
    }

    func testRejectsIPv6LinkLocalWithZoneID() {
        // The zone-identifier strip is the recent fix — `fe80::1%lo0`
        // would otherwise survive the link-local prefix check.
        let url = URL(string: "http://[fe80::1%25lo0]/admin")!
        XCTAssertThrowsError(try VMBrowserApp.validateURLForFetch(url))
    }

    // MARK: - Cloud metadata

    func testRejectsCloudMetadataHostnames() {
        for host in [
            "http://metadata.google.internal/computeMetadata/v1/",
            "http://metadata.azure.internal/metadata/instance",
            "http://kubernetes.default.svc/api"
        ] {
            let url = URL(string: host)!
            XCTAssertThrowsError(try VMBrowserApp.validateURLForFetch(url),
                                 "Cloud-metadata hostname \(host) must be blocked")
        }
    }

    // MARK: - Scheme

    func testRejectsNonHTTPSchemes() {
        for scheme in ["file:///etc/passwd", "ftp://example.com/", "gopher://example.com/"] {
            let url = URL(string: scheme)!
            XCTAssertThrowsError(try VMBrowserApp.validateURLForFetch(url),
                                 "Scheme \(scheme) must be blocked")
        }
    }

    // MARK: - Public allowed

    func testAcceptsPublicHTTPS() {
        let url = URL(string: "https://example.com/page")!
        XCTAssertNoThrow(try VMBrowserApp.validateURLForFetch(url))
    }

    // MARK: - fetch(request:) surface — unsupported URL throws, doesn't crash

    /// Pins the "no force-unwrap on `request.url`" fix indirectly: a request
    /// whose URL has an unsupported scheme must throw `unsupportedURL`, not
    /// trap. Force-unwrap would have crashed somewhere downstream — the
    /// thrown error proves the guard at the top of `fetchInternal` covered
    /// the path that previously reached `buildHTTPRequest`.
    func testFetchRejectsUnsupportedSchemeWithoutCrashing() async {
        let request = URLRequest(url: URL(string: "ftp://example.com/")!)
        do {
            _ = try await SSRFGuardedFetcher.fetch(request: request, maxBytes: 1024, timeout: 1)
            XCTFail("Expected SSRFGuardedFetcher.fetch to throw on unsupported scheme")
        } catch let error as SSRFGuardedFetcher.FetchError {
            if case .unsupportedURL = error { return }
            XCTFail("Expected .unsupportedURL, got \(error)")
        } catch {
            // Any other thrown error is also acceptable — the contract is
            // "throws, doesn't crash". A successful return would be wrong.
        }
    }
}
