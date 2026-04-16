import Foundation

// MARK: - VM Network Firewall
//
// Configures iptables rules inside the Linux VM to restrict outbound network
// access. The default policy is defense-in-depth: the VM already runs inside
// an Apple Virtualization.framework sandbox, but these rules provide an
// additional layer of protection against data exfiltration by a rogue model.
//
// Default policy:
//   - Allow DNS (port 53 UDP/TCP) so tools can resolve hostnames.
//   - Allow HTTP/HTTPS (ports 80, 443) so the browser and web search tools work.
//   - Allow SSH (port 22) for potential remote VM support.
//   - Allow SMTP/IMAP (ports 465, 587, 993) for email tools.
//   - Allow established/related connections (stateful firewall).
//   - Allow all loopback traffic (localhost services).
//   - DROP everything else outbound.
//   - Accept all inbound (the host is trusted; the VM needs inbound for
//     the serial console and shared directory mounts).

/// Manages iptables-based network firewall rules inside the Linux VM.
/// Created by `WorkspaceBootstrap` and applied after the VM finishes booting.
/// The firewall is intentionally permissive for the agent's legitimate use
/// cases (web browsing, email, package installation) while blocking uncommon
/// ports that could be used for exfiltration (raw sockets, IRC, etc.).
@MainActor
final class VMFirewall {

    /// The set of TCP ports allowed for outbound connections. Covers the
    /// standard protocols the agent tools use. Users can customize this
    /// set in a future settings panel.
    static let defaultAllowedTCPPorts: [UInt16] = [
        // SSH (22) intentionally excluded — outbound SSH is a data exfiltration
        // vector and is not required by any agent tool. Enable via settings if needed.
        53,    // DNS (TCP fallback)
        80,    // HTTP
        443,   // HTTPS
        465,   // SMTPS
        587,   // SMTP STARTTLS
        993,   // IMAPS
        8080,  // Common alt HTTP
        8443,  // Common alt HTTPS
    ]

    /// UDP ports allowed outbound.
    static let defaultAllowedUDPPorts: [UInt16] = [
        53,    // DNS
        123,   // NTP (time sync)
    ]

    /// Whether the firewall has been successfully applied in this session.
    private(set) var isActive = false

    /// The last error encountered when applying rules, if any.
    private(set) var lastError: String?

    private weak var bridge: LinuxBridge?

    init(bridge: LinuxBridge?) {
        self.bridge = bridge
    }

    /// Apply the default firewall rules inside the VM. Safe to call multiple
    /// times — the script flushes existing rules before applying new ones.
    /// Returns true if all rules were applied successfully.
    @discardableResult
    func applyDefaultRules() async -> Bool {
        guard let bridge else {
            lastError = "Linux bridge not available"
            BiscuitsLog.vm.warning("VMFirewall: cannot apply rules — bridge is nil")
            return false
        }

        let tcpPorts = Self.defaultAllowedTCPPorts.map(String.init).joined(separator: ",")
        let udpPorts = Self.defaultAllowedUDPPorts.map(String.init).joined(separator: ",")

        // Build a single iptables script that:
        // 1. Flushes any existing rules (idempotent re-apply)
        // 2. Sets default OUTPUT policy to DROP
        // 3. Allows loopback (lo) traffic
        // 4. Allows established/related return traffic
        // 5. Allows specific TCP ports
        // 6. Allows specific UDP ports
        // 7. Allows ICMP (ping) for diagnostics
        // 8. Logs dropped packets (rate-limited) for debugging
        let script = """
        iptables -F OUTPUT 2>/dev/null
        iptables -P INPUT ACCEPT
        iptables -P FORWARD DROP
        iptables -P OUTPUT DROP
        iptables -A OUTPUT -o lo -j ACCEPT
        iptables -A OUTPUT -m state --state ESTABLISHED,RELATED -j ACCEPT
        iptables -A OUTPUT -p tcp -m multiport --dports \(tcpPorts) -j ACCEPT
        iptables -A OUTPUT -p udp -m multiport --dports \(udpPorts) -j ACCEPT
        iptables -A OUTPUT -p icmp -j ACCEPT
        iptables -A OUTPUT -j LOG --log-prefix "BISCUITS_FW_DROP: " --log-level 4 -m limit --limit 5/min
        echo "firewall_ok"
        """

        let result = await bridge.exec(script, timeout: 10)

        if result.stdout.contains("firewall_ok") {
            isActive = true
            lastError = nil
            BiscuitsLog.vm.info("VMFirewall: default rules applied successfully")
            return true
        } else {
            // iptables might not be installed in minimal Alpine images.
            // Try installing it first, then retry.
            let installResult = await bridge.install("iptables")
            if installResult.exitCode == 0 {
                let retryResult = await bridge.exec(script, timeout: 10)
                if retryResult.stdout.contains("firewall_ok") {
                    isActive = true
                    lastError = nil
                    BiscuitsLog.vm.info("VMFirewall: default rules applied after installing iptables")
                    return true
                }
            }

            isActive = false
            lastError = "Failed to apply firewall rules: \(result.stdout)"
            BiscuitsLog.vm.warning("VMFirewall: failed to apply rules — \(result.stdout)")
            return false
        }
    }

    /// Remove all firewall rules and reset to a permissive state.
    /// Used when the user explicitly disables the firewall.
    func flush() async {
        guard let bridge else { return }
        _ = await bridge.exec("iptables -F; iptables -P OUTPUT ACCEPT; iptables -P FORWARD ACCEPT", timeout: 5)
        isActive = false
        lastError = nil
        BiscuitsLog.vm.info("VMFirewall: rules flushed, firewall disabled")
    }

    /// Return a human-readable status string for the health check panel.
    func statusDescription() -> String {
        if isActive {
            return "Active — outbound restricted to ports \(Self.defaultAllowedTCPPorts.map(String.init).joined(separator: ", "))"
        } else if let error = lastError {
            return "Inactive — \(error)"
        } else {
            return "Not applied"
        }
    }
}
