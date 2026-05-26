# shell-sandbox-mcp

Safety-first shell executor for LLM agents, exposed over MCP (Model Context Protocol).

This is the tool you hand to an agent when you want it to *be able* to run shell commands but *not* be able to run whatever it wants. It ships locked down (empty allowlist — nothing can execute) and the operator explicitly turns on the commands the agent needs.

## Design goals

- **No shell interpretation, ever.** `argv` is always an array. Commands are spawned with `shell: false`. There is no path by which an agent-supplied string can be interpreted as a shell command.
- **Default-deny allowlist.** The default allowlist is empty. You must call `shell_config` and enable specific command names before anything can run.
- **Hard blocks that cannot be lifted.** `sudo`, `doas`, `su`, the `rm -rf /` pattern, `mkfs*`, and `dd` with `of=/dev/*` are refused even if added to the allowlist.
- **Workdir containment.** Every `cwd` must resolve to a path equal to or under the configured `workdir`. `..` escapes are rejected.
- **Output caps + timeouts + kill grace.** Each exec has a byte cap (default 1 MB), a timeout (default 30 s, max 5 min), and on timeout receives SIGTERM followed by SIGKILL 500 ms later.
- **Secret redaction on output.** AWS access keys, GitHub-style tokens, `Authorization: Bearer` headers, PEM private key bodies, and passwords in connection strings are redacted in every returned `stdout`/`stderr`.
- **Persistent audit log.** Every exec, pipeline, block, and kill is appended as a single JSON line to `audit.log`. Raw stdout/stderr are never written to the log — only a 200-char redacted preview, plus byte counts.
- **Dry-run mode.** Every exec-style tool accepts `dryRun: true` to return exactly what *would* have run, without actually running it.
- **Env isolation.** Child processes only see env vars on `envAllowlist` (default: `PATH`, `HOME`, `LANG`).

## Setup

```
cd shell-sandbox-mcp
npm install
```

Depends on `@modelcontextprotocol/sdk` only. Everything else is from the Node standard library (`node:child_process`, `node:fs`, `node:crypto`, `node:os`, `node:path`).

Register with any MCP-aware client (e.g. Claude Code):

```json
{
  "mcpServers": {
    "shell-sandbox": {
      "command": "node",
      "args": ["/absolute/path/to/shell-sandbox-mcp/src/index.js"]
    }
  }
}
```

Node `>= 18` required (ESM, top-level `await`).

## Tools

| Tool | Purpose |
|------|---------|
| `shell_config` | Read or mutate the sandbox config: `allowlist`, `workdir`, `envAllowlist`, `maxOutputBytes`. |
| `shell_exec` | Run one command. `argv: string[]` required. Optional `stdin`, `timeoutMs`, `cwd`, `dryRun`. |
| `shell_exec_pipeline` | Run an array of `{argv, stdin?}` stages piped in-process (stdout of N → stdin of N+1). |
| `shell_which` | Resolve a command on PATH. Returns absolute path and verdict: `allowed` / `not allowed` / `hard-blocked`. |
| `shell_audit_tail` | Fetch the last N entries from `audit.log` (default 50, max 500). |
| `shell_exec_background` | Fire-and-forget variant of `shell_exec`. Returns a `job_id` immediately. |
| `shell_running` | List all background jobs (running + recently finished). |
| `shell_read_job` | Fetch current stdout/stderr/exit_code for a background job. |
| `shell_kill` | Terminate a background job by `job_id` (SIGTERM, SIGKILL after 500 ms). |

## Safety notes

- **Allowlist is empty by default.** Before calling `shell_exec`, call `shell_config` with a `set.allowlist` of command basenames you trust.
- **Basename matching.** `/usr/local/bin/git` is accepted when `git` is on the allowlist; `gitk` is not. Symlinks resolve to their target's basename at invocation time — if you allow `git`, a symlink named `ls → /usr/bin/git` would still be allowed as `ls` is the basename of `argv[0]`. Treat the allowlist as a list of exact `argv[0]` basenames, not as a list of binaries.
- **Hard-block list is non-negotiable.** Adding `sudo` to the allowlist does nothing — it is refused regardless. Same for the `rm -rf /` pattern, `mkfs*` family, and `dd of=/dev/*`.
- **Redaction is best-effort defense-in-depth.** It catches common secret formats but is NOT a substitute for keeping secrets out of child-process output. Treat it as the last line of defense, not the first.
- **Audit log is append-only, never rotates.** You own rotation. File lives at `<package-dir>/audit.log` and is created mode 0600.
- **Pipelines are in-process and buffered.** The entire stdout of stage N is collected (subject to the cap) before stage N+1 starts. This differs from true `|` pipelining but keeps the model (and the cap) deterministic.
- **Background jobs share the output cap.** A background job that emits faster than it can be read will be killed when its buffered output hits `maxOutputBytes`.
- **Env leakage.** By default only `PATH`, `HOME`, `LANG` pass through. If an agent needs e.g. `GIT_AUTHOR_NAME`, you must add it to `envAllowlist` explicitly.

## Example: configure → dry-run pipeline → execute

Set up the sandbox:

```jsonc
// shell_config
{
  "set": {
    "allowlist": ["ls", "cat", "grep", "wc", "git"],
    "workdir": "/Users/me/projects/my-repo",
    "envAllowlist": ["PATH", "HOME", "LANG", "GIT_DIR"],
    "maxOutputBytes": 524288
  }
}
```

Preview a pipeline (no execution):

```jsonc
// shell_exec_pipeline
{
  "stages": [
    { "argv": ["git", "log", "--oneline", "-n", "50"] },
    { "argv": ["grep", "-i", "fix"] },
    { "argv": ["wc", "-l"] }
  ],
  "dryRun": true
}
```

Response includes `wouldRun` with the resolved `cwd`, effective `timeoutMs`, and the three stage argvs — nothing has been spawned.

Execute for real:

```jsonc
// shell_exec_pipeline
{
  "stages": [
    { "argv": ["git", "log", "--oneline", "-n", "50"] },
    { "argv": ["grep", "-i", "fix"] },
    { "argv": ["wc", "-l"] }
  ]
}
```

Response shape:

```json
{
  "stages": [
    { "argv": ["git", "log", "--oneline", "-n", "50"], "exit_code": 0, "duration_ms": 18, "stderr_preview": "", "truncated": false },
    { "argv": ["grep", "-i", "fix"], "exit_code": 0, "duration_ms": 3, "stderr_preview": "", "truncated": false },
    { "argv": ["wc", "-l"], "exit_code": 0, "duration_ms": 2, "stderr_preview": "", "truncated": false }
  ],
  "final_stdout": "      12\n",
  "final_stderr": "",
  "exit_code": 0,
  "duration_ms": 25,
  "truncated": false
}
```

## Example: blocked attempt

```jsonc
// shell_exec
{ "argv": ["sudo", "cat", "/etc/shadow"] }
```

Response (before anything is spawned):

```
ERROR: hard-blocked command: sudo
```

The attempt is recorded in `audit.log` with `blocked_reason: "hard-blocked command: sudo"` and `reason_code: "hard_blocked"`.

## License

MIT.
