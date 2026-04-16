import XCTest
@testable import Biscuits

/// Tests for VMFirewall — default allowed port lists.
/// Priority: MEDIUM. Exposing the wrong ports is a data-exfiltration vector.
@MainActor
final class VMFirewallTests: XCTestCase {

    // MARK: - Default Ports Do NOT Include SSH

    func testDefaultPortsDoNotIncludeSSH() {
        // SSH (port 22) is intentionally excluded from the default allowed TCP ports
        // because outbound SSH is a data-exfiltration vector and is not required
        // by any agent tool. The source code comment confirms this design decision.
        let allowedTCP = VMFirewall.defaultAllowedTCPPorts
        XCTAssertFalse(allowedTCP.contains(22),
                      "Port 22 (SSH) must NOT be in defaultAllowedTCPPorts — it is an exfiltration vector")
    }

    // MARK: - Default Ports Include HTTPS

    func testDefaultPortsIncludeHTTPS() {
        // HTTPS (port 443) must be allowed for the browser and web search tools.
        let allowedTCP = VMFirewall.defaultAllowedTCPPorts
        XCTAssertTrue(allowedTCP.contains(443),
                     "Port 443 (HTTPS) must be in defaultAllowedTCPPorts for web browsing")

        // Also verify other essential ports are present
        XCTAssertTrue(allowedTCP.contains(80), "Port 80 (HTTP) should be allowed")
        XCTAssertTrue(allowedTCP.contains(53), "Port 53 (DNS) should be allowed")
        XCTAssertTrue(allowedTCP.contains(465), "Port 465 (SMTPS) should be allowed")
        XCTAssertTrue(allowedTCP.contains(993), "Port 993 (IMAPS) should be allowed")

        // Verify UDP ports include DNS and NTP
        let allowedUDP = VMFirewall.defaultAllowedUDPPorts
        XCTAssertTrue(allowedUDP.contains(53), "UDP port 53 (DNS) should be allowed")
        XCTAssertTrue(allowedUDP.contains(123), "UDP port 123 (NTP) should be allowed")
    }
}
