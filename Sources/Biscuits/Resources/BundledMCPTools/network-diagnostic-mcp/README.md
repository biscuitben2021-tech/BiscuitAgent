# network-diagnostic-mcp

Production-grade network diagnostics MCP server. Exposes ping, traceroute, DNS
lookups, WHOIS, port scan, HTTP probe with full timing, TLS certificate
inspection, public IP discovery, and subnet math as MCP tools over stdio.

## Design

- **No external dependencies beyond the MCP SDK.** Every capability is built
  directly on Node's standard library (`dns/promises`, `net`, `tls`, `dgram`,
  `child_process`). Ping and traceroute shell out to platform-standard
  binaries via `spawn` with an argv array (never a shell string), with
  per-call timeout and strict argument validation.
- **SSRF-safe outbound.** `net_http_probe` resolves the target host through
  `dns/promises`, rejects loopback / RFC1918 / link-local / unique-local /
  multicast / reserved ranges, and re-checks on redirect.
- **Port-check safety.** `net_port_check` refuses private, loopback, and
  link-local targets unless the caller passes `allow_private: true`. This
  prevents the tool from becoming a trivial internal port scanner.
- **WHOIS without npm.** Two-stage socket fallback against `whois.iana.org`
  and the authoritative TLD/registry server. No curl, no `whois` binary.
- **Public IP via DNS TXT.** Uses OpenDNS's `myip.opendns.com` record against
  their resolver (208.67.222.222) — no external HTTP call needed.
- **Timing breakdown.** `net_http_probe` reports dns / tcp / tls / ttfb /
  total milliseconds per redirect hop.

## Install

```bash
cd network-diagnostic-mcp
npm install
```

## Tools

| Tool | Description |
|------|-------------|
| `net_ping` | ICMP ping, count + timeout args, parses RTT stats (min/avg/max/stddev + loss). |
| `net_traceroute` | traceroute / tracert, max-hops arg. |
| `net_dns_lookup` | Query A/AAAA/MX/TXT/NS/CNAME/SOA/SRV records. |
| `net_reverse_dns` | PTR lookup for an IP. |
| `net_whois` | IANA-referral two-stage WHOIS over raw TCP. |
| `net_port_check` | TCP connect scan. Rejects private/loopback without `allow_private`. |
| `net_http_probe` | GET/HEAD with redirect trace + per-stage timing, SSRF-safe. |
| `net_tls_inspect` | Certificate chain: subject/issuer/SAN/fingerprint/validity, flag expiring < 30d. |
| `net_public_ip` | Public IPv4 via DNS TXT (OpenDNS), no HTTP. |
| `net_subnet_calc` | IPv4 CIDR: network/broadcast/host range/mask/hex. |

## Safety notes

- The server never spawns a shell — `child_process.spawn` is used with an
  explicit argv array. Hostnames and IPs are validated against a strict
  charset (`[A-Za-z0-9._:\-]+`) before being passed to any external binary,
  so shell metacharacters cannot reach the child process even in exotic
  environments.
- File writes (config/cache), if any were added, wrap `process.umask(0o077)`
  with a try/finally restoring the prior mask, following the project-wide
  convention.
- No secrets are read or emitted by this server.

## Invocation

This server runs over stdio as a standard MCP server. Add the following to
your MCP client config:

```json
{
  "mcpServers": {
    "network-diagnostic": {
      "command": "npx",
      "args": ["network-diagnostic-mcp"]
    }
  }
}
```

## License

MIT
