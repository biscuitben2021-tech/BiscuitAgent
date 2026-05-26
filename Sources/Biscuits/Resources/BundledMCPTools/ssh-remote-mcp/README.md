# ssh-remote-mcp

Production-grade SSH remote execution MCP server. Pools SSH client connections, exposes exec, batch exec, interactive PTY shells, SFTP file transfer, and TCP port forwarding through a safe, observable tool surface.

## Capabilities

- **Connection pooling** — one `ssh_connect` establishes a persistent session keyed by `session_id`. All subsequent tools reference that ID. `ssh_list_sessions` inventories live connections, `ssh_disconnect` tears them down cleanly.
- **Authentication** — password, private key (path or inline content), or OpenSSH agent (via `SSH_AUTH_SOCK`).
- **SSRF / private-network guard** — by default rejects hosts that resolve to private IPv4 ranges (RFC1918, loopback, link-local, CGNAT) or IPv6 private ranges. Set `allow_private: true` on `ssh_connect` to opt in per-session.
- **Known-hosts / TOFU** — verifies the server host key against `~/.ssh/known_hosts`. On unknown hosts with `strictHostKeyChecking: "ask"` (default) the connect fails with the server fingerprint so the caller can confirm out of band. Set to `"no"` for first-time host acceptance. Mismatched keys (MITM suspicion) always fail loudly regardless of mode.
- **Exec** — `ssh_exec` runs a single command with captured stdout, stderr, exit code, and duration. `ssh_exec_batch` runs an array of commands on the same session, with optional stop-on-error.
- **Interactive shells** — `ssh_shell_interactive` opens a real PTY, returns a `shell_id`. `ssh_shell_send` writes input, `ssh_shell_read` drains the buffered output, `ssh_shell_close` closes. Good for REPLs, `sudo` with password prompts, long-running curses apps.
- **SFTP** — `ssh_sftp_upload` / `ssh_sftp_download` (recursive supported), `ssh_sftp_list` with stat info, `ssh_sftp_read_file` (5 MB cap), `ssh_sftp_write_file`, `ssh_sftp_delete`, `ssh_sftp_mkdir`, `ssh_sftp_rename`.
- **Port forwarding** — `ssh_port_forward` establishes local-to-remote OR remote-to-local TCP tunnels. Each forward gets an ID; `ssh_port_forward_list` enumerates them; `ssh_port_forward_close` tears them down.

## Install

```bash
npm install
```

Then wire the server to your MCP-capable client (Claude Desktop config example):

```json
{
  "mcpServers": {
    "ssh": {
      "command": "node",
      "args": ["/path/to/ssh-remote-mcp/src/index.js"]
    }
  }
}
```

## Safety notes

- **Never logs passwords or private-key contents.** Errors from auth failures are opaque by design.
- **POSIX `shell-quote`-free architecture** — no remote commands are built via string interpolation. `ssh_exec` passes the command to the server's default shell via ssh2's safe channel primitive.
- **Host-key enforcement is on by default.** The TOFU "ask" mode returns the server's fingerprint rather than silently trusting. Treat any mismatch as a potential MITM and investigate before overriding.
- **5 MB file-read cap** on `ssh_sftp_read_file` protects against runaway memory use on surprise large files. Use `ssh_sftp_download` for larger transfers which streams to disk.
- **Session timeouts** — a session idle for 30 minutes is closed automatically and must be reopened. Tool calls on dead sessions return a clear error.

## Tools

| Tool | Purpose |
|------|---------|
| `ssh_connect` | Open a pooled SSH session. Returns `session_id`. |
| `ssh_disconnect` | Close a session by ID. |
| `ssh_list_sessions` | Inventory live sessions with uptime and peer info. |
| `ssh_exec` | Run a command on a session, capture output. |
| `ssh_exec_batch` | Run multiple commands sequentially, stop-on-error option. |
| `ssh_shell_interactive` | Open a PTY shell. Returns `shell_id`. |
| `ssh_shell_send` | Write input to a live shell. |
| `ssh_shell_read` | Drain buffered output from a live shell. |
| `ssh_shell_close` | Close an interactive shell. |
| `ssh_sftp_upload` | Upload local → remote (recursive for dirs). |
| `ssh_sftp_download` | Download remote → local (recursive). |
| `ssh_sftp_list` | Directory listing with stat. |
| `ssh_sftp_read_file` | Read small remote file (5 MB cap). |
| `ssh_sftp_write_file` | Write content to remote path. |
| `ssh_sftp_delete` | Delete file or empty directory. |
| `ssh_sftp_mkdir` | Create remote directory. |
| `ssh_sftp_rename` | Rename/move remote path. |
| `ssh_port_forward` | Open a local↔remote TCP tunnel. |
| `ssh_port_forward_list` | Enumerate active forwards. |
| `ssh_port_forward_close` | Close a forward by ID. |
| `ssh_known_hosts_verify` | Inspect a host's fingerprint against ~/.ssh/known_hosts. |

## Worked examples

### Example 1 — one-shot deploy

```jsonc
// 1. connect
{"tool": "ssh_connect", "args": {
  "host": "deploy.example.com",
  "username": "deployer",
  "privateKey": "/Users/me/.ssh/id_ed25519"
}}
// => { session_id: "abc…" }

// 2. run deploy pipeline
{"tool": "ssh_exec_batch", "args": {
  "session_id": "abc…",
  "commands": [
    "cd /srv/app && git pull --ff-only",
    "cd /srv/app && npm ci --omit=dev",
    "sudo systemctl restart app.service",
    "systemctl is-active app.service"
  ],
  "stop_on_error": true,
  "timeout_ms": 60000
}}

// 3. close
{"tool": "ssh_disconnect", "args": {"session_id": "abc…"}}
```

### Example 2 — interactive sudo with password

```jsonc
{"tool": "ssh_connect", "args": {"host":"box.local","username":"me","password":"…"}}
// => { session_id: "s1" }

{"tool": "ssh_shell_interactive", "args": {"session_id": "s1"}}
// => { shell_id: "sh1" }

{"tool": "ssh_shell_send", "args": {"shell_id":"sh1","input":"sudo apt update\n"}}
{"tool": "ssh_shell_read", "args": {"shell_id":"sh1","timeout_ms":2000}}
// => { output: "[sudo] password for me: " }

{"tool": "ssh_shell_send", "args": {"shell_id":"sh1","input":"hunter2\n"}}
{"tool": "ssh_shell_read", "args": {"shell_id":"sh1","timeout_ms":10000}}
// => full apt output

{"tool": "ssh_shell_close", "args": {"shell_id":"sh1"}}
```

### Example 3 — reverse tunnel to expose a local dev server

```jsonc
{"tool": "ssh_port_forward", "args": {
  "session_id": "s1",
  "direction": "remote_to_local",
  "remote_host": "0.0.0.0",
  "remote_port": 8080,
  "local_host": "127.0.0.1",
  "local_port": 3000
}}
// => { forward_id: "f1", listening_on: "remote:0.0.0.0:8080 -> local:127.0.0.1:3000" }
```
