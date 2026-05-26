#!/usr/bin/env node
// shell-sandbox-mcp: Safety-first shell executor for agents.
// Default-deny allowlist, per-command timeout, output size cap, resource limits,
// secret redaction, persistent audit log, dry-run mode. No shell interpretation
// anywhere — argv is always an array, spawned with shell:false.
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import { spawn } from "node:child_process";
import { existsSync, appendFileSync, readFileSync, statSync } from "node:fs";
import { randomUUID } from "node:crypto";
import { basename, resolve as resolvePath, isAbsolute, relative } from "node:path";
import { fileURLToPath } from "node:url";
import { dirname } from "node:path";
import { homedir } from "node:os";

const __filename = fileURLToPath(import.meta.url);
const __dirname = dirname(__filename);
const AUDIT_PATH = resolvePath(__dirname, "..", "audit.log");

// ---------------------------------------------------------------------------
// Helpers mirroring email-intelligence-mcp house style.
// ---------------------------------------------------------------------------
function argText(x) {
  return { type: "text", text: typeof x === "string" ? x : JSON.stringify(x, null, 2) };
}
function errText(msg) {
  return { isError: true, content: [argText(`ERROR: ${msg}`)] };
}

// ---------------------------------------------------------------------------
// Configuration (in-memory, mutable via shell_config).
// Default allowlist ships EMPTY. Caller must explicitly enable commands.
// ---------------------------------------------------------------------------
const DEFAULT_MAX_OUTPUT_BYTES = 1_048_576;       // 1 MB
const DEFAULT_TIMEOUT_MS = 30_000;                 // 30 s
const MAX_TIMEOUT_MS = 300_000;                    // 5 min hard ceiling
const DEFAULT_ENV_ALLOWLIST = ["PATH", "HOME", "LANG"];

const config = {
  allowlist: [],                                   // array of basename strings
  workdir: process.cwd(),                          // must exist
  envAllowlist: [...DEFAULT_ENV_ALLOWLIST],
  maxOutputBytes: DEFAULT_MAX_OUTPUT_BYTES,
};

// ---------------------------------------------------------------------------
// Hard-block list — these commands are refused even if added to allowlist.
// ---------------------------------------------------------------------------
const HARD_BLOCKED_COMMANDS = new Set(["sudo", "doas", "su"]);

function hardBlockReason(argv) {
  if (!Array.isArray(argv) || argv.length === 0) return null;
  const cmd = basename(String(argv[0] ?? ""));
  if (HARD_BLOCKED_COMMANDS.has(cmd)) {
    return `hard-blocked command: ${cmd}`;
  }
  // rm -rf / (and /*, //, etc.) — pattern check on joined argv.
  const joined = argv.map(String).join(" ");
  if (cmd === "rm") {
    // detect any "-rf"/"-fr"/"-r -f"/"--recursive --force" that targets /
    const hasRecursiveForce =
      /(^|\s)-[rR][fF](\s|$)|(^|\s)-[fF][rR](\s|$)/.test(joined) ||
      (/(^|\s)-[rR](\s|$)/.test(joined) && /(^|\s)-[fF](\s|$)/.test(joined)) ||
      (/--recursive/.test(joined) && /--force/.test(joined));
    if (hasRecursiveForce) {
      // targets / as a standalone arg or with a trailing glob
      for (let i = 1; i < argv.length; i++) {
        const a = String(argv[i]);
        if (a === "/" || a === "/*" || a === "//" || /^\/(\*|\.\*)?$/.test(a)) {
          return "hard-blocked: 'rm -rf /' pattern";
        }
      }
    }
  }
  if (/^mkfs(\..+)?$/.test(cmd)) return `hard-blocked: mkfs family (${cmd})`;
  if (cmd === "dd") {
    for (const a of argv.slice(1)) {
      if (typeof a === "string" && /^of=\/dev\//.test(a)) {
        return "hard-blocked: dd with of=/dev/*";
      }
    }
  }
  return null;
}

function isAllowed(argv) {
  if (!Array.isArray(argv) || argv.length === 0) return false;
  if (config.allowlist.length === 0) return false;
  const cmd = basename(String(argv[0] ?? ""));
  return config.allowlist.includes(cmd);
}

// ---------------------------------------------------------------------------
// Cwd containment: cwd must be equal to or under config.workdir (post-resolve).
// ---------------------------------------------------------------------------
function resolveCwd(maybeCwd) {
  const base = resolvePath(config.workdir);
  if (!maybeCwd) return base;
  const cand = isAbsolute(maybeCwd) ? resolvePath(maybeCwd) : resolvePath(base, maybeCwd);
  const rel = relative(base, cand);
  if (rel.startsWith("..") || isAbsolute(rel)) {
    throw new Error(`cwd escapes workdir: ${cand} is not under ${base}`);
  }
  if (!existsSync(cand)) {
    throw new Error(`cwd does not exist: ${cand}`);
  }
  const st = statSync(cand);
  if (!st.isDirectory()) {
    throw new Error(`cwd is not a directory: ${cand}`);
  }
  return cand;
}

// ---------------------------------------------------------------------------
// Secret redaction — conservative patterns applied to stdout/stderr.
// ---------------------------------------------------------------------------
const REDACTORS = [
  // AWS access key ID
  { re: /AKIA[0-9A-Z]{16}/g, replace: "AKIA***" },
  // GitHub-style tokens (ghp_, gho_, ghu_, ghs_, ghr_)
  { re: /gh[pousr]_[A-Za-z0-9]{30,}/g, replace: (m) => m.slice(0, 4) + "***" },
  // Authorization: Bearer <token>
  { re: /(authorization:\s*bearer\s+)\S+/gi, replace: "$1***" },
  // Passwords in connection strings (scheme://user:pass@host)
  {
    re: /([a-zA-Z][a-zA-Z0-9+.-]*:\/\/)([^\s:/@]+):([^\s@/]+)@/g,
    replace: (_m, scheme, user) => `${scheme}${user}:***@`,
  },
];

function redactPemBlocks(s) {
  // Redact contents between BEGIN ... PRIVATE KEY and END ... PRIVATE KEY.
  return s.replace(
    /-----BEGIN ([A-Z ]*PRIVATE KEY)-----[\s\S]*?-----END \1-----/g,
    (_m, label) => `-----BEGIN ${label}-----\n***REDACTED***\n-----END ${label}-----`
  );
}

function redact(s) {
  if (typeof s !== "string" || s.length === 0) return s;
  let out = redactPemBlocks(s);
  for (const { re, replace } of REDACTORS) {
    out = out.replace(re, replace);
  }
  return out;
}

// ---------------------------------------------------------------------------
// Audit log — append-only JSONL, never contains raw stdout/stderr beyond a
// short redacted preview (200 chars). Failures to write are swallowed; audit
// best-effort, not fatal.
// ---------------------------------------------------------------------------
function audit(entry) {
  const line = JSON.stringify({ timestamp: new Date().toISOString(), ...entry }) + "\n";
  try {
    appendFileSync(AUDIT_PATH, line, { encoding: "utf8", mode: 0o600 });
  } catch {
    // audit best-effort
  }
}

function auditPreview(s) {
  if (typeof s !== "string") return "";
  return redact(s).slice(0, 200);
}

// ---------------------------------------------------------------------------
// Environment filter — only pass through names in config.envAllowlist.
// ---------------------------------------------------------------------------
function filteredEnv() {
  const out = Object.create(null);
  for (const name of config.envAllowlist) {
    if (Object.prototype.hasOwnProperty.call(process.env, name)) {
      out[name] = process.env[name];
    }
  }
  return out;
}

// ---------------------------------------------------------------------------
// PATH resolution for shell_which (honors config.envAllowlist). Pure JS —
// no shell invocation.
// ---------------------------------------------------------------------------
function whichOnPath(cmd) {
  if (typeof cmd !== "string" || cmd.length === 0) return null;
  if (cmd.includes("/")) {
    // treat as literal path
    try {
      const abs = isAbsolute(cmd) ? cmd : resolvePath(config.workdir, cmd);
      const st = statSync(abs);
      if (st.isFile() && (st.mode & 0o111)) return abs;
    } catch { /* ignore */ }
    return null;
  }
  const pathEnv = process.env.PATH ?? "";
  const sep = process.platform === "win32" ? ";" : ":";
  for (const dir of pathEnv.split(sep)) {
    if (!dir) continue;
    const full = resolvePath(dir, cmd);
    try {
      const st = statSync(full);
      if (st.isFile() && (st.mode & 0o111)) return full;
    } catch { /* ignore */ }
  }
  return null;
}

// ---------------------------------------------------------------------------
// Core executor — spawns a single argv, enforces cap + timeout + kill grace.
// Returns { stdout, stderr, exit_code, signal, duration_ms, truncated }.
// ---------------------------------------------------------------------------
function runSingle({ argv, stdin, timeoutMs, cwd, capBytes, env }) {
  return new Promise((resolveP) => {
    const started = Date.now();
    const [cmd, ...rest] = argv.map(String);
    let stdoutBuf = "";
    let stderrBuf = "";
    let truncated = false;
    let killedForCap = false;
    let killedForTimeout = false;

    let child;
    try {
      child = spawn(cmd, rest, {
        cwd,
        env,
        stdio: ["pipe", "pipe", "pipe"],
        shell: false,
        windowsHide: true,
      });
    } catch (err) {
      resolveP({
        stdout: "",
        stderr: "",
        exit_code: -1,
        signal: null,
        duration_ms: Date.now() - started,
        truncated: false,
        spawn_error: err?.message ?? String(err),
      });
      return;
    }

    const hardKill = () => {
      try { child.kill("SIGKILL"); } catch { /* ignore */ }
    };
    const softKill = () => {
      try { child.kill("SIGTERM"); } catch { /* ignore */ }
      setTimeout(() => {
        if (!child.killed && child.exitCode === null) hardKill();
      }, 500).unref?.();
    };

    const timer = setTimeout(() => {
      killedForTimeout = true;
      softKill();
    }, Math.min(timeoutMs ?? DEFAULT_TIMEOUT_MS, MAX_TIMEOUT_MS));
    timer.unref?.();

    const absorb = (chunk, which) => {
      if (truncated) return;
      const s = chunk.toString("utf8");
      const currentLen = stdoutBuf.length + stderrBuf.length;
      const remaining = capBytes - currentLen;
      if (remaining <= 0) {
        truncated = true;
        killedForCap = true;
        softKill();
        return;
      }
      if (s.length > remaining) {
        const clipped = s.slice(0, remaining);
        if (which === "stdout") stdoutBuf += clipped;
        else stderrBuf += clipped;
        truncated = true;
        killedForCap = true;
        softKill();
      } else {
        if (which === "stdout") stdoutBuf += s;
        else stderrBuf += s;
      }
    };

    child.stdout?.on("data", (c) => absorb(c, "stdout"));
    child.stderr?.on("data", (c) => absorb(c, "stderr"));

    child.on("error", (err) => {
      clearTimeout(timer);
      resolveP({
        stdout: redact(stdoutBuf),
        stderr: redact(stderrBuf),
        exit_code: -1,
        signal: null,
        duration_ms: Date.now() - started,
        truncated,
        spawn_error: err?.message ?? String(err),
      });
    });

    child.on("close", (code, signal) => {
      clearTimeout(timer);
      let exitCode = code;
      if (exitCode === null) exitCode = -1;
      const meta = {};
      if (killedForTimeout) meta.killed_for_timeout = true;
      if (killedForCap) meta.killed_for_output_cap = true;
      resolveP({
        stdout: redact(stdoutBuf),
        stderr: redact(stderrBuf),
        exit_code: exitCode,
        signal: signal ?? null,
        duration_ms: Date.now() - started,
        truncated,
        ...meta,
      });
    });

    if (typeof stdin === "string" && stdin.length > 0) {
      try { child.stdin.write(stdin); } catch { /* ignore */ }
    }
    try { child.stdin.end(); } catch { /* ignore */ }
  });
}

// ---------------------------------------------------------------------------
// Pipeline executor — chain N argvs, stdout of stage i → stdin of stage i+1.
// Implemented in-process without shell: collect each stage's stdout fully
// (subject to cap), hand to the next stage.
// ---------------------------------------------------------------------------
async function runPipeline({ stages, timeoutMs, cwd, capBytes, env }) {
  const started = Date.now();
  let carryStdin = stages[0]?.stdin ?? "";
  const perStage = [];
  let lastExit = 0;
  let truncatedAny = false;

  for (let i = 0; i < stages.length; i++) {
    const stage = stages[i];
    const res = await runSingle({
      argv: stage.argv,
      stdin: i === 0 ? carryStdin : carryStdin,
      timeoutMs,
      cwd,
      capBytes,
      env,
    });
    perStage.push({
      argv: stage.argv,
      exit_code: res.exit_code,
      duration_ms: res.duration_ms,
      stderr_preview: res.stderr.slice(0, 400),
      truncated: res.truncated,
      spawn_error: res.spawn_error,
    });
    if (res.truncated) truncatedAny = true;
    lastExit = res.exit_code;
    if (res.exit_code !== 0 || res.spawn_error) {
      return {
        stages: perStage,
        final_stdout: redact(res.stdout ?? ""),
        final_stderr: redact(res.stderr ?? ""),
        exit_code: lastExit,
        duration_ms: Date.now() - started,
        truncated: truncatedAny,
        aborted_at_stage: i,
      };
    }
    carryStdin = res.stdout;
    // stdout of final stage becomes final_stdout
    if (i === stages.length - 1) {
      return {
        stages: perStage,
        final_stdout: redact(res.stdout),
        final_stderr: redact(res.stderr),
        exit_code: lastExit,
        duration_ms: Date.now() - started,
        truncated: truncatedAny,
      };
    }
  }
  return {
    stages: perStage,
    final_stdout: "",
    final_stderr: "",
    exit_code: lastExit,
    duration_ms: Date.now() - started,
    truncated: truncatedAny,
  };
}

// ---------------------------------------------------------------------------
// Background job registry.
// ---------------------------------------------------------------------------
const jobs = new Map(); // job_id -> { child, argv, cwd, started, stdout, stderr, exit_code, signal, truncated, done, capBytes }

function newJobId() { return randomUUID(); }

function startBackgroundJob({ argv, stdin, timeoutMs, cwd, capBytes, env }) {
  const jobId = newJobId();
  const started = Date.now();
  const [cmd, ...rest] = argv.map(String);

  const record = {
    job_id: jobId,
    argv,
    cwd,
    started,
    stdout: "",
    stderr: "",
    exit_code: null,
    signal: null,
    truncated: false,
    done: false,
    duration_ms: null,
    spawn_error: null,
    capBytes,
  };

  let child;
  try {
    child = spawn(cmd, rest, {
      cwd,
      env,
      stdio: ["pipe", "pipe", "pipe"],
      shell: false,
      windowsHide: true,
    });
  } catch (err) {
    record.done = true;
    record.exit_code = -1;
    record.spawn_error = err?.message ?? String(err);
    record.duration_ms = 0;
    jobs.set(jobId, record);
    return record;
  }

  record.child = child;

  const softKill = () => {
    try { child.kill("SIGTERM"); } catch { /* ignore */ }
    setTimeout(() => {
      if (!child.killed && child.exitCode === null) {
        try { child.kill("SIGKILL"); } catch { /* ignore */ }
      }
    }, 500).unref?.();
  };

  const timer = setTimeout(() => {
    record.timed_out = true;
    softKill();
  }, Math.min(timeoutMs ?? DEFAULT_TIMEOUT_MS, MAX_TIMEOUT_MS));
  timer.unref?.();

  const absorb = (chunk, which) => {
    if (record.truncated) return;
    const s = chunk.toString("utf8");
    const currentLen = record.stdout.length + record.stderr.length;
    const remaining = record.capBytes - currentLen;
    if (remaining <= 0) {
      record.truncated = true;
      softKill();
      return;
    }
    if (s.length > remaining) {
      const clipped = s.slice(0, remaining);
      if (which === "stdout") record.stdout += clipped;
      else record.stderr += clipped;
      record.truncated = true;
      softKill();
    } else {
      if (which === "stdout") record.stdout += s;
      else record.stderr += s;
    }
  };

  child.stdout?.on("data", (c) => absorb(c, "stdout"));
  child.stderr?.on("data", (c) => absorb(c, "stderr"));
  child.on("error", (err) => {
    clearTimeout(timer);
    record.done = true;
    record.spawn_error = err?.message ?? String(err);
    record.exit_code = record.exit_code ?? -1;
    record.duration_ms = Date.now() - record.started;
  });
  child.on("close", (code, signal) => {
    clearTimeout(timer);
    record.done = true;
    record.exit_code = code ?? -1;
    record.signal = signal ?? null;
    record.duration_ms = Date.now() - record.started;
  });

  if (typeof stdin === "string" && stdin.length > 0) {
    try { child.stdin.write(stdin); } catch { /* ignore */ }
  }
  try { child.stdin.end(); } catch { /* ignore */ }

  jobs.set(jobId, record);
  return record;
}

function summarizeJob(rec) {
  return {
    job_id: rec.job_id,
    argv: rec.argv,
    cwd: rec.cwd,
    started: new Date(rec.started).toISOString(),
    done: rec.done,
    exit_code: rec.exit_code,
    signal: rec.signal,
    truncated: rec.truncated,
    duration_ms: rec.duration_ms,
    spawn_error: rec.spawn_error ?? undefined,
    timed_out: rec.timed_out ?? undefined,
  };
}

// ---------------------------------------------------------------------------
// Tool definitions.
// ---------------------------------------------------------------------------
const TOOLS = [
  {
    name: "shell_config",
    description:
      "Get or set sandbox configuration. Call with no 'set' to read current config. Set: allowlist (array of command basenames), workdir (absolute path, must exist), envAllowlist (env vars that pass through — default [PATH, HOME, LANG]), maxOutputBytes (default 1 MB). Default allowlist is EMPTY — no command can run until you enable it explicitly.",
    inputSchema: {
      type: "object",
      properties: {
        set: {
          type: "object",
          properties: {
            allowlist: { type: "array", items: { type: "string" } },
            workdir: { type: "string" },
            envAllowlist: { type: "array", items: { type: "string" } },
            maxOutputBytes: { type: "number" },
          },
        },
      },
    },
  },
  {
    name: "shell_exec",
    description:
      "Execute a single command. argv is ALWAYS an array — never a shell string; no shell interpretation occurs. First argv element must be on the allowlist (matched by basename). Hard-blocked: sudo/doas/su, 'rm -rf /' patterns, mkfs*, 'dd of=/dev/*'. Timeout default 30s, max 5 min. Output is capped (default 1 MB) and truncated output sets truncated:true. Stdout/stderr are redacted for common secret patterns before return. Use dryRun:true to preview without executing.",
    inputSchema: {
      type: "object",
      required: ["argv"],
      properties: {
        argv: { type: "array", items: { type: "string" }, minItems: 1 },
        stdin: { type: "string" },
        timeoutMs: { type: "number" },
        cwd: { type: "string" },
        dryRun: { type: "boolean", default: false },
      },
    },
  },
  {
    name: "shell_exec_pipeline",
    description:
      "Run an array of commands piped together (stdout of N → stdin of N+1). Each stage is a {argv, stdin?} object. No shell interpretation. All stages share the same timeout, cwd, and output cap. First argv of each stage must pass allowlist + hard-block checks. Aborts at first non-zero exit.",
    inputSchema: {
      type: "object",
      required: ["stages"],
      properties: {
        stages: {
          type: "array",
          minItems: 1,
          items: {
            type: "object",
            required: ["argv"],
            properties: {
              argv: { type: "array", items: { type: "string" }, minItems: 1 },
              stdin: { type: "string" },
            },
          },
        },
        timeoutMs: { type: "number" },
        cwd: { type: "string" },
        dryRun: { type: "boolean", default: false },
      },
    },
  },
  {
    name: "shell_which",
    description:
      "Resolve a command on PATH. Returns absolute path (if found) and verdict: 'allowed' (on allowlist and not hard-blocked), 'not allowed' (not on allowlist), or 'hard-blocked' (explicitly refused regardless of allowlist).",
    inputSchema: {
      type: "object",
      required: ["command"],
      properties: { command: { type: "string" } },
    },
  },
  {
    name: "shell_audit_tail",
    description:
      "Return the last N entries from the persistent audit log (default 50, max 500). Each entry is a JSON line recording timestamp, argv, cwd, exit_code, duration_ms, output_byte_count, and any blocked_reason. Never contains raw stdout/stderr — only a redacted 200-char preview.",
    inputSchema: {
      type: "object",
      properties: {
        limit: { type: "number", default: 50 },
      },
    },
  },
  {
    name: "shell_running",
    description:
      "List still-running (and recently-finished) background jobs started via shell_exec_background. Use shell_read_job to fetch final output, shell_kill to terminate.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "shell_kill",
    description:
      "Terminate a background job by job_id. Sends SIGTERM, escalates to SIGKILL after 500ms if still alive.",
    inputSchema: {
      type: "object",
      required: ["job_id"],
      properties: { job_id: { type: "string" } },
    },
  },
  {
    name: "shell_exec_background",
    description:
      "Same contract as shell_exec but returns a job_id immediately instead of blocking. Output is buffered (subject to the same cap). Use shell_read_job to fetch stdout/stderr/exit_code once done, or shell_kill to abort.",
    inputSchema: {
      type: "object",
      required: ["argv"],
      properties: {
        argv: { type: "array", items: { type: "string" }, minItems: 1 },
        stdin: { type: "string" },
        timeoutMs: { type: "number" },
        cwd: { type: "string" },
      },
    },
  },
  {
    name: "shell_read_job",
    description:
      "Fetch the current stdout/stderr/exit_code/duration for a background job. If the job is still running, stdout/stderr reflect the output captured so far. Returns done:false while running, done:true after exit.",
    inputSchema: {
      type: "object",
      required: ["job_id"],
      properties: { job_id: { type: "string" } },
    },
  },
];

// ---------------------------------------------------------------------------
// Validation helpers shared across handlers.
// ---------------------------------------------------------------------------
function validateArgv(argv) {
  if (!Array.isArray(argv) || argv.length === 0) {
    return "argv must be a non-empty array of strings";
  }
  for (const a of argv) {
    if (typeof a !== "string") return "argv must contain only strings";
  }
  return null;
}

function gate(argv) {
  // returns { ok, blocked_reason, reason_code }
  const v = validateArgv(argv);
  if (v) return { ok: false, blocked_reason: v, reason_code: "invalid_argv" };
  const hb = hardBlockReason(argv);
  if (hb) return { ok: false, blocked_reason: hb, reason_code: "hard_blocked" };
  if (!isAllowed(argv)) {
    return {
      ok: false,
      blocked_reason: `command not on allowlist: ${basename(String(argv[0]))}`,
      reason_code: "not_allowed",
    };
  }
  return { ok: true };
}

// ---------------------------------------------------------------------------
// MCP server wiring.
// ---------------------------------------------------------------------------
const server = new Server(
  { name: "shell-sandbox-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } }
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args = {} } = req.params;
  try {
    switch (name) {
      // -------------------------------------------------------------------
      case "shell_config": {
        if (args.set && typeof args.set === "object") {
          const s = args.set;
          if (Array.isArray(s.allowlist)) {
            // Normalize to basenames, de-dupe, reject non-strings.
            const normalized = [];
            const seen = new Set();
            for (const entry of s.allowlist) {
              if (typeof entry !== "string" || entry.length === 0) continue;
              const b = basename(entry);
              if (!seen.has(b)) { seen.add(b); normalized.push(b); }
            }
            config.allowlist = normalized;
          }
          if (typeof s.workdir === "string" && s.workdir.length > 0) {
            let w = s.workdir;
            if (w.startsWith("~/")) w = resolvePath(homedir(), w.slice(2));
            if (!isAbsolute(w)) {
              return errText("workdir must be an absolute path");
            }
            const abs = resolvePath(w);
            if (!existsSync(abs)) return errText(`workdir does not exist: ${abs}`);
            const st = statSync(abs);
            if (!st.isDirectory()) return errText(`workdir is not a directory: ${abs}`);
            config.workdir = abs;
          }
          if (Array.isArray(s.envAllowlist)) {
            config.envAllowlist = s.envAllowlist.filter(
              (e) => typeof e === "string" && /^[A-Za-z_][A-Za-z0-9_]*$/.test(e)
            );
          }
          if (typeof s.maxOutputBytes === "number" && s.maxOutputBytes > 0) {
            // Clamp to sane bounds [1 KB, 64 MB].
            config.maxOutputBytes = Math.min(
              Math.max(Math.floor(s.maxOutputBytes), 1024),
              64 * 1024 * 1024
            );
          }
        }
        return {
          content: [argText({
            allowlist: config.allowlist,
            workdir: config.workdir,
            envAllowlist: config.envAllowlist,
            maxOutputBytes: config.maxOutputBytes,
            hardBlocked: [
              "sudo", "doas", "su",
              "rm -rf / (pattern)", "mkfs*", "dd of=/dev/*",
            ],
          })],
        };
      }

      // -------------------------------------------------------------------
      case "shell_exec": {
        const { argv, stdin, timeoutMs, cwd, dryRun } = args;
        const g = gate(argv);
        let resolvedCwd;
        try { resolvedCwd = resolveCwd(cwd); }
        catch (err) {
          audit({
            event: "exec",
            argv,
            cwd,
            blocked_reason: err.message,
            reason_code: "bad_cwd",
            exit_code: null,
            duration_ms: 0,
            output_byte_count: 0,
          });
          return errText(err.message);
        }

        if (!g.ok) {
          audit({
            event: "exec",
            argv,
            cwd: resolvedCwd,
            blocked_reason: g.blocked_reason,
            reason_code: g.reason_code,
            exit_code: null,
            duration_ms: 0,
            output_byte_count: 0,
          });
          return errText(g.blocked_reason);
        }

        if (dryRun) {
          audit({
            event: "exec_dryrun",
            argv,
            cwd: resolvedCwd,
            blocked_reason: null,
            exit_code: null,
            duration_ms: 0,
            output_byte_count: 0,
          });
          return {
            content: [argText({
              dryRun: true,
              wouldRun: {
                argv,
                cwd: resolvedCwd,
                timeoutMs: Math.min(timeoutMs ?? DEFAULT_TIMEOUT_MS, MAX_TIMEOUT_MS),
                stdinBytes: typeof stdin === "string" ? stdin.length : 0,
                envAllowlist: config.envAllowlist,
                maxOutputBytes: config.maxOutputBytes,
              },
            })],
          };
        }

        const res = await runSingle({
          argv,
          stdin,
          timeoutMs,
          cwd: resolvedCwd,
          capBytes: config.maxOutputBytes,
          env: filteredEnv(),
        });

        audit({
          event: "exec",
          argv,
          cwd: resolvedCwd,
          exit_code: res.exit_code,
          signal: res.signal,
          duration_ms: res.duration_ms,
          output_byte_count: (res.stdout?.length ?? 0) + (res.stderr?.length ?? 0),
          truncated: res.truncated,
          spawn_error: res.spawn_error ?? null,
          stdout_preview: auditPreview(res.stdout),
          stderr_preview: auditPreview(res.stderr),
        });

        return { content: [argText(res)] };
      }

      // -------------------------------------------------------------------
      case "shell_exec_pipeline": {
        const { stages, timeoutMs, cwd, dryRun } = args;
        if (!Array.isArray(stages) || stages.length === 0) {
          return errText("stages must be a non-empty array");
        }
        let resolvedCwd;
        try { resolvedCwd = resolveCwd(cwd); }
        catch (err) { return errText(err.message); }

        const blockedStages = [];
        for (let i = 0; i < stages.length; i++) {
          const st = stages[i];
          if (!st || typeof st !== "object") {
            return errText(`stage ${i} is not an object`);
          }
          const g = gate(st.argv);
          if (!g.ok) blockedStages.push({ stage: i, reason: g.blocked_reason, code: g.reason_code });
        }
        if (blockedStages.length > 0) {
          audit({
            event: "pipeline",
            argv: stages.map((s) => s?.argv),
            cwd: resolvedCwd,
            blocked_reason: blockedStages,
            exit_code: null,
            duration_ms: 0,
            output_byte_count: 0,
          });
          return errText(`pipeline rejected: ${JSON.stringify(blockedStages)}`);
        }

        if (dryRun) {
          audit({
            event: "pipeline_dryrun",
            argv: stages.map((s) => s.argv),
            cwd: resolvedCwd,
            exit_code: null,
            duration_ms: 0,
            output_byte_count: 0,
          });
          return {
            content: [argText({
              dryRun: true,
              wouldRun: {
                stages: stages.map((s) => ({
                  argv: s.argv,
                  stdinBytes: typeof s.stdin === "string" ? s.stdin.length : 0,
                })),
                cwd: resolvedCwd,
                timeoutMs: Math.min(timeoutMs ?? DEFAULT_TIMEOUT_MS, MAX_TIMEOUT_MS),
                envAllowlist: config.envAllowlist,
                maxOutputBytes: config.maxOutputBytes,
              },
            })],
          };
        }

        const res = await runPipeline({
          stages,
          timeoutMs,
          cwd: resolvedCwd,
          capBytes: config.maxOutputBytes,
          env: filteredEnv(),
        });

        audit({
          event: "pipeline",
          argv: stages.map((s) => s.argv),
          cwd: resolvedCwd,
          exit_code: res.exit_code,
          duration_ms: res.duration_ms,
          output_byte_count:
            (res.final_stdout?.length ?? 0) + (res.final_stderr?.length ?? 0),
          truncated: res.truncated,
          aborted_at_stage: res.aborted_at_stage ?? null,
          stdout_preview: auditPreview(res.final_stdout),
          stderr_preview: auditPreview(res.final_stderr),
        });

        return { content: [argText(res)] };
      }

      // -------------------------------------------------------------------
      case "shell_which": {
        const { command } = args;
        if (typeof command !== "string" || command.length === 0) {
          return errText("command (string) is required");
        }
        const base = basename(command);
        const abs = whichOnPath(command);
        let verdict;
        if (HARD_BLOCKED_COMMANDS.has(base) || /^mkfs(\..+)?$/.test(base)) {
          verdict = "hard-blocked";
        } else if (!config.allowlist.includes(base)) {
          verdict = "not allowed";
        } else {
          verdict = "allowed";
        }
        return {
          content: [argText({
            command,
            basename: base,
            path: abs,
            verdict,
            allowlist: config.allowlist,
          })],
        };
      }

      // -------------------------------------------------------------------
      case "shell_audit_tail": {
        const reqLimit = typeof args.limit === "number" ? args.limit : 50;
        const limit = Math.min(Math.max(Math.floor(reqLimit), 1), 500);
        if (!existsSync(AUDIT_PATH)) {
          return { content: [argText({ entries: [], path: AUDIT_PATH, note: "no audit log yet" })] };
        }
        let raw = "";
        try { raw = readFileSync(AUDIT_PATH, "utf8"); }
        catch (err) { return errText(`cannot read audit log: ${err.message}`); }
        const lines = raw.split("\n").filter((l) => l.length > 0);
        const tail = lines.slice(-limit);
        const parsed = tail.map((l) => {
          try { return JSON.parse(l); }
          catch { return { parse_error: true, raw: l.slice(0, 200) }; }
        });
        return { content: [argText({ path: AUDIT_PATH, count: parsed.length, entries: parsed })] };
      }

      // -------------------------------------------------------------------
      case "shell_running": {
        const list = [...jobs.values()].map(summarizeJob);
        return { content: [argText({ count: list.length, jobs: list })] };
      }

      // -------------------------------------------------------------------
      case "shell_kill": {
        const jobId = args.job_id;
        const rec = jobs.get(jobId);
        if (!rec) return errText(`unknown job_id: ${jobId}`);
        if (rec.done) return { content: [argText({ job_id: jobId, already_done: true })] };
        try { rec.child?.kill("SIGTERM"); } catch { /* ignore */ }
        setTimeout(() => {
          if (rec.child && !rec.child.killed && rec.child.exitCode === null) {
            try { rec.child.kill("SIGKILL"); } catch { /* ignore */ }
          }
        }, 500).unref?.();
        audit({
          event: "kill",
          argv: rec.argv,
          cwd: rec.cwd,
          job_id: jobId,
          exit_code: null,
          duration_ms: Date.now() - rec.started,
          output_byte_count: (rec.stdout?.length ?? 0) + (rec.stderr?.length ?? 0),
        });
        return { content: [argText({ job_id: jobId, killed: true })] };
      }

      // -------------------------------------------------------------------
      case "shell_exec_background": {
        const { argv, stdin, timeoutMs, cwd } = args;
        const g = gate(argv);
        let resolvedCwd;
        try { resolvedCwd = resolveCwd(cwd); }
        catch (err) {
          audit({
            event: "exec_bg",
            argv,
            cwd,
            blocked_reason: err.message,
            reason_code: "bad_cwd",
            exit_code: null,
            duration_ms: 0,
            output_byte_count: 0,
          });
          return errText(err.message);
        }
        if (!g.ok) {
          audit({
            event: "exec_bg",
            argv,
            cwd: resolvedCwd,
            blocked_reason: g.blocked_reason,
            reason_code: g.reason_code,
            exit_code: null,
            duration_ms: 0,
            output_byte_count: 0,
          });
          return errText(g.blocked_reason);
        }
        const rec = startBackgroundJob({
          argv,
          stdin,
          timeoutMs,
          cwd: resolvedCwd,
          capBytes: config.maxOutputBytes,
          env: filteredEnv(),
        });
        audit({
          event: "exec_bg",
          argv,
          cwd: resolvedCwd,
          job_id: rec.job_id,
          exit_code: rec.exit_code,
          duration_ms: rec.duration_ms ?? 0,
          output_byte_count: 0,
          spawn_error: rec.spawn_error ?? null,
        });
        return { content: [argText(summarizeJob(rec))] };
      }

      // -------------------------------------------------------------------
      case "shell_read_job": {
        const rec = jobs.get(args.job_id);
        if (!rec) return errText(`unknown job_id: ${args.job_id}`);
        return {
          content: [argText({
            ...summarizeJob(rec),
            stdout: redact(rec.stdout),
            stderr: redact(rec.stderr),
          })],
        };
      }

      // -------------------------------------------------------------------
      default: return errText(`Unknown tool: ${name}`);
    }
  } catch (err) {
    return errText(err?.message ?? String(err));
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
