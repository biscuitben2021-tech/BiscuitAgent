#!/usr/bin/env node
// ssh-remote-mcp: Production SSH remote execution MCP server.
// Pools SSH connections, exposes exec, batch, interactive PTY shells, SFTP
// file transfer, and local/remote TCP port forwarding. Known-hosts TOFU
// enforcement is on by default. SSRF-style private-IP rejection on connect.
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import { randomUUID, createHash } from "node:crypto";
import { readFile, writeFile, readdir, stat, mkdir } from "node:fs/promises";
import { createReadStream, createWriteStream } from "node:fs";
import { homedir } from "node:os";
import { join, dirname, basename, resolve as pathResolve } from "node:path";
import { promises as dns } from "node:dns";
import net from "node:net";

let ssh2Module = null;
async function loadSsh2() {
  if (ssh2Module) return ssh2Module;
  try {
    ssh2Module = await import("ssh2");
    return ssh2Module;
  } catch {
    throw new Error(
      "The 'ssh2' package is not installed. Run `npm install` inside the ssh-remote-mcp directory before using this server."
    );
  }
}

function argText(x) {
  return { type: "text", text: typeof x === "string" ? x : JSON.stringify(x, null, 2) };
}
function errText(msg) {
  return { isError: true, content: [argText({ error: String(msg) })] };
}

// ---------- Private-IP / SSRF guard ----------

function isPrivateIPv4(ip) {
  const parts = ip.split(".").map((n) => Number(n));
  if (parts.length !== 4 || parts.some((n) => !Number.isInteger(n) || n < 0 || n > 255)) return false;
  const [a, b] = parts;
  if (a === 10) return true;
  if (a === 127) return true;
  if (a === 0) return true;
  if (a === 169 && b === 254) return true;
  if (a === 172 && b >= 16 && b <= 31) return true;
  if (a === 192 && b === 168) return true;
  if (a === 100 && b >= 64 && b <= 127) return true; // CGNAT RFC6598
  if (a >= 224) return true; // multicast + reserved
  return false;
}

function isPrivateIPv6(ip) {
  const lower = ip.toLowerCase();
  if (lower === "::1" || lower === "::") return true;
  // unique-local fc00::/7
  if (/^f[cd][0-9a-f]{2}:/.test(lower)) return true;
  // link-local fe80::/10 — first hextet in fe80..febf
  const first = lower.split(":")[0];
  if (first && /^fe[89ab][0-9a-f]?$/.test(first)) return true;
  return false;
}

async function assertHostAllowed(host, allowPrivate) {
  if (!host || typeof host !== "string" || !host.trim()) {
    throw new Error("host must be a non-empty string");
  }
  if (allowPrivate) return;

  // Literal IP fast-path
  if (net.isIPv4(host)) {
    if (isPrivateIPv4(host)) throw new Error(`Refusing to connect to private IPv4 ${host} (set allow_private: true to override)`);
    return;
  }
  if (net.isIPv6(host)) {
    if (isPrivateIPv6(host)) throw new Error(`Refusing to connect to private IPv6 ${host} (set allow_private: true to override)`);
    return;
  }

  // Hostname — resolve and inspect every address
  let addrs;
  try {
    addrs = await dns.lookup(host, { all: true });
  } catch (err) {
    throw new Error(`DNS resolution failed for ${host}: ${err.code || err.message}`);
  }
  for (const { address, family } of addrs) {
    if (family === 4 && isPrivateIPv4(address)) {
      throw new Error(`Hostname ${host} resolves to private IPv4 ${address} — set allow_private: true to override`);
    }
    if (family === 6 && isPrivateIPv6(address)) {
      throw new Error(`Hostname ${host} resolves to private IPv6 ${address} — set allow_private: true to override`);
    }
  }
}

// ---------- Known-hosts (TOFU) ----------

async function readKnownHostsLines() {
  const path = join(homedir(), ".ssh", "known_hosts");
  try {
    const buf = await readFile(path, "utf8");
    return buf.split(/\r?\n/).filter((l) => l && !l.startsWith("#"));
  } catch {
    return [];
  }
}

function hostMatchesLine(host, port, line) {
  // Match "host" or "[host]:port" or comma-separated variants. Hashed entries (|1|...) are skipped — not decoding HMAC here.
  const firstField = line.split(/\s+/)[0];
  if (!firstField || firstField.startsWith("|")) return false;
  const names = firstField.split(",");
  const portStr = port && port !== 22 ? String(port) : null;
  for (const name of names) {
    if (name === host) return true;
    if (portStr && name === `[${host}]:${portStr}`) return true;
  }
  return false;
}

function parseKnownHostsLineKey(line) {
  const fields = line.split(/\s+/);
  if (fields.length < 3) return null;
  return { type: fields[1], key: fields[2] };
}

function fingerprintOfKey(keyBuf) {
  return "SHA256:" + createHash("sha256").update(keyBuf).digest("base64").replace(/=+$/, "");
}

async function verifyHostKey({ host, port, hostKey, strictHostKeyChecking }) {
  const fp = fingerprintOfKey(hostKey);
  const lines = await readKnownHostsLines();
  const offeredB64 = hostKey.toString("base64");
  let sawMatch = false;
  let sawMismatch = false;
  let sawAny = false;
  for (const line of lines) {
    if (!hostMatchesLine(host, port, line)) continue;
    sawAny = true;
    const entry = parseKnownHostsLineKey(line);
    if (!entry) continue;
    if (entry.key === offeredB64) {
      sawMatch = true;
      break;
    } else {
      sawMismatch = true;
    }
  }
  if (sawMatch) return { ok: true, fingerprint: fp, status: "known" };
  if (sawMismatch && !sawMatch) {
    // Mismatched key — never auto-trust
    return { ok: false, fingerprint: fp, status: "mismatch", error: `Host key for ${host} does NOT match ~/.ssh/known_hosts. Possible MITM. Aborting.` };
  }
  if (!sawAny) {
    if (strictHostKeyChecking === "no") return { ok: true, fingerprint: fp, status: "unknown-accepted" };
    if (strictHostKeyChecking === "yes") return { ok: false, fingerprint: fp, status: "unknown-rejected", error: `Host ${host} is not in ~/.ssh/known_hosts and strictHostKeyChecking=yes. Refusing.` };
    // default "ask"
    return { ok: false, fingerprint: fp, status: "unknown-ask", error: `Host ${host} is not in ~/.ssh/known_hosts. Fingerprint is ${fp}. Confirm out of band and retry with strictHostKeyChecking: "no" to accept this key, or pre-populate known_hosts.` };
  }
  return { ok: false, fingerprint: fp, status: "unexpected", error: "Unexpected host-key check state" };
}

// ---------- Session bookkeeping ----------

const sessions = new Map(); // session_id -> { client, host, port, username, connectedAt, lastUsedAt }
const shells = new Map();   // shell_id -> { sessionId, stream, buffer }
const forwards = new Map(); // forward_id -> { sessionId, direction, server?, close }

const IDLE_TIMEOUT_MS = 30 * 60 * 1000;

function touchSession(sessionId) {
  const s = sessions.get(sessionId);
  if (s) s.lastUsedAt = Date.now();
}

setInterval(() => {
  const now = Date.now();
  for (const [id, s] of sessions) {
    if (now - s.lastUsedAt > IDLE_TIMEOUT_MS) {
      try { s.client.end(); } catch { /* ignore */ }
      sessions.delete(id);
    }
  }
}, 60_000).unref();

// ---------- Connect ----------

async function sshConnect(args) {
  const ssh2 = await loadSsh2();
  const host = String(args.host || "").trim();
  const port = args.port || 22;
  const username = String(args.username || "").trim();
  const allowPrivate = !!args.allow_private;
  const strictHostKeyChecking = args.strictHostKeyChecking || "ask";

  if (!username) throw new Error("username is required");

  await assertHostAllowed(host, allowPrivate);

  let authOpts = {};
  if (args.password) {
    authOpts = { password: String(args.password) };
  } else if (args.privateKey) {
    const keyContent = args.privateKey.includes("\n")
      ? args.privateKey
      : await readFile(args.privateKey, "utf8");
    authOpts = { privateKey: keyContent };
    if (args.passphrase) authOpts.passphrase = String(args.passphrase);
  } else if (args.auth === "agent" || process.env.SSH_AUTH_SOCK) {
    authOpts = { agent: process.env.SSH_AUTH_SOCK };
  } else {
    throw new Error("Provide password, privateKey, or auth:'agent' (and SSH_AUTH_SOCK).");
  }

  let resolvedHostKey = null;
  let hostKeyError = null;

  const client = new ssh2.Client();

  await new Promise((resolveC, rejectC) => {
    client
      .on("ready", () => resolveC())
      .on("error", (err) => rejectC(new Error(redactSecret(err.message || String(err)))))
      .connect({
        host,
        port,
        username,
        ...authOpts,
        readyTimeout: args.ready_timeout_ms || 20_000,
        keepaliveInterval: 30_000,
        hostVerifier: (keyBuf, cb) => {
          resolvedHostKey = keyBuf;
          verifyHostKey({ host, port, hostKey: keyBuf, strictHostKeyChecking })
            .then((res) => {
              if (res.ok) cb(true);
              else {
                hostKeyError = res.error || "Host key verification failed";
                cb(false);
              }
            })
            .catch((err) => {
              hostKeyError = err.message || String(err);
              cb(false);
            });
        },
      });
  }).catch((err) => {
    try { client.end(); } catch { /* ignore */ }
    if (hostKeyError) {
      const fp = resolvedHostKey ? fingerprintOfKey(resolvedHostKey) : null;
      const e = new Error(hostKeyError);
      e.fingerprint = fp;
      throw e;
    }
    throw err;
  });

  const sessionId = randomUUID();
  sessions.set(sessionId, {
    client,
    host,
    port,
    username,
    connectedAt: Date.now(),
    lastUsedAt: Date.now(),
    fingerprint: resolvedHostKey ? fingerprintOfKey(resolvedHostKey) : null,
  });
  client.on("close", () => {
    sessions.delete(sessionId);
  });
  return { session_id: sessionId, host, port, username, fingerprint: sessions.get(sessionId).fingerprint };
}

function redactSecret(s) {
  if (!s) return s;
  return String(s)
    .replace(/password[=:]\s*\S+/gi, "password=[REDACTED]")
    .replace(/BEGIN (RSA |OPENSSH |DSA |EC |ED25519 )?PRIVATE KEY[\s\S]*?END (RSA |OPENSSH |DSA |EC |ED25519 )?PRIVATE KEY/g, "[REDACTED PRIVATE KEY]");
}

function getSession(sessionId) {
  const s = sessions.get(sessionId);
  if (!s) throw new Error(`Unknown session_id: ${sessionId}`);
  touchSession(sessionId);
  return s;
}

// ---------- Exec ----------

function execCmd(client, command, { timeoutMs = 60_000, env = {}, cwd = null, pty = false } = {}) {
  return new Promise((resolveC, rejectC) => {
    const started = Date.now();
    let effectiveCmd = command;
    if (cwd) {
      // Build a safe cwd prefix — cwd is POSIX-quoted.
      const safe = posixQuote(cwd);
      effectiveCmd = `cd ${safe} && (${command})`;
    }
    const execOpts = { env, pty };
    client.exec(effectiveCmd, execOpts, (err, stream) => {
      if (err) return rejectC(err);
      let stdout = Buffer.alloc(0);
      let stderr = Buffer.alloc(0);
      let exitCode = null;
      let signal = null;
      let timedOut = false;

      const timer = setTimeout(() => {
        timedOut = true;
        try { stream.close("SIGKILL"); } catch { /* ignore */ }
      }, timeoutMs);

      stream
        .on("data", (d) => { stdout = Buffer.concat([stdout, d]); })
        .on("close", (code, sig) => {
          clearTimeout(timer);
          exitCode = typeof code === "number" ? code : exitCode;
          signal = sig || signal;
          resolveC({
            stdout: stdout.toString("utf8"),
            stderr: stderr.toString("utf8"),
            exit_code: exitCode,
            signal,
            timed_out: timedOut,
            duration_ms: Date.now() - started,
          });
        })
        .stderr.on("data", (d) => { stderr = Buffer.concat([stderr, d]); });
      stream.on("exit", (code, sig) => { exitCode = code; signal = sig; });
    });
  });
}

function posixQuote(str) {
  // Wrap in single quotes; escape embedded single-quote per POSIX.
  return "'" + String(str).replace(/'/g, "'\\''") + "'";
}

// ---------- Interactive shell ----------

function openShell(client) {
  return new Promise((resolveC, rejectC) => {
    client.shell({ term: "xterm-256color", rows: 40, cols: 120 }, (err, stream) => {
      if (err) return rejectC(err);
      const shellId = randomUUID();
      const record = { stream, buffer: "", closed: false };
      stream.on("data", (d) => {
        record.buffer += d.toString("utf8");
        if (record.buffer.length > 1_048_576) {
          record.buffer = record.buffer.slice(-1_048_576);
        }
      });
      stream.stderr.on("data", (d) => {
        record.buffer += d.toString("utf8");
      });
      stream.on("close", () => { record.closed = true; });
      shells.set(shellId, record);
      resolveC(shellId);
    });
  });
}

function shellSend(shellId, input) {
  const rec = shells.get(shellId);
  if (!rec) throw new Error(`Unknown shell_id: ${shellId}`);
  if (rec.closed) throw new Error(`Shell ${shellId} is closed`);
  rec.stream.write(input);
  return { ok: true, written: Buffer.byteLength(input, "utf8") };
}

async function shellRead(shellId, timeoutMs = 1500) {
  const rec = shells.get(shellId);
  if (!rec) throw new Error(`Unknown shell_id: ${shellId}`);
  await new Promise((r) => setTimeout(r, timeoutMs));
  const out = rec.buffer;
  rec.buffer = "";
  return { output: out, closed: rec.closed };
}

function shellClose(shellId) {
  const rec = shells.get(shellId);
  if (!rec) return { ok: true, already_closed: true };
  try { rec.stream.end("exit\n"); } catch { /* ignore */ }
  shells.delete(shellId);
  return { ok: true };
}

// ---------- SFTP ----------

function openSftp(client) {
  return new Promise((resolveC, rejectC) => {
    client.sftp((err, sftp) => {
      if (err) return rejectC(err);
      resolveC(sftp);
    });
  });
}

function sftpReaddir(sftp, path) {
  return new Promise((resolveC, rejectC) => {
    sftp.readdir(path, (err, list) => (err ? rejectC(err) : resolveC(list)));
  });
}

function sftpStat(sftp, path) {
  return new Promise((resolveC, rejectC) => {
    sftp.stat(path, (err, s) => (err ? rejectC(err) : resolveC(s)));
  });
}

function sftpLstat(sftp, path) {
  return new Promise((resolveC, rejectC) => {
    sftp.lstat(path, (err, s) => (err ? rejectC(err) : resolveC(s)));
  });
}

function sftpMkdir(sftp, path) {
  return new Promise((resolveC, rejectC) => {
    sftp.mkdir(path, (err) => (err ? rejectC(err) : resolveC()));
  });
}

function sftpRmdir(sftp, path) {
  return new Promise((resolveC, rejectC) => {
    sftp.rmdir(path, (err) => (err ? rejectC(err) : resolveC()));
  });
}

function sftpUnlink(sftp, path) {
  return new Promise((resolveC, rejectC) => {
    sftp.unlink(path, (err) => (err ? rejectC(err) : resolveC()));
  });
}

function sftpRename(sftp, from, to) {
  return new Promise((resolveC, rejectC) => {
    sftp.rename(from, to, (err) => (err ? rejectC(err) : resolveC()));
  });
}

function sftpReadFile(sftp, path) {
  return new Promise((resolveC, rejectC) => {
    sftp.readFile(path, (err, buf) => (err ? rejectC(err) : resolveC(buf)));
  });
}

function sftpWriteFile(sftp, path, buf) {
  return new Promise((resolveC, rejectC) => {
    sftp.writeFile(path, buf, (err) => (err ? rejectC(err) : resolveC()));
  });
}

function sftpFastGet(sftp, remotePath, localPath) {
  return new Promise((resolveC, rejectC) => {
    sftp.fastGet(remotePath, localPath, (err) => (err ? rejectC(err) : resolveC()));
  });
}

function sftpFastPut(sftp, localPath, remotePath) {
  return new Promise((resolveC, rejectC) => {
    sftp.fastPut(localPath, remotePath, (err) => (err ? rejectC(err) : resolveC()));
  });
}

async function sftpUploadRecursive(sftp, localPath, remotePath) {
  const st = await stat(localPath);
  if (st.isDirectory()) {
    // ensure remote dir exists
    try { await sftpStat(sftp, remotePath); } catch { await sftpMkdir(sftp, remotePath); }
    const entries = await readdir(localPath);
    let fileCount = 0;
    for (const name of entries) {
      const lp = join(localPath, name);
      const rp = `${remotePath.replace(/\/$/, "")}/${name}`;
      fileCount += await sftpUploadRecursive(sftp, lp, rp);
    }
    return fileCount;
  } else {
    await sftpFastPut(sftp, localPath, remotePath);
    return 1;
  }
}

async function sftpDownloadRecursive(sftp, remotePath, localPath) {
  const rstat = await sftpStat(sftp, remotePath);
  if (rstat.isDirectory()) {
    // mkdir with 0700
    const oldMask = (typeof process.umask === "function") ? process.umask(0o077) : null;
    try { await mkdir(localPath, { recursive: true, mode: 0o700 }); } finally {
      if (oldMask !== null) process.umask(oldMask);
    }
    const list = await sftpReaddir(sftp, remotePath);
    let count = 0;
    for (const entry of list) {
      const rp = `${remotePath.replace(/\/$/, "")}/${entry.filename}`;
      const lp = join(localPath, entry.filename);
      count += await sftpDownloadRecursive(sftp, rp, lp);
    }
    return count;
  } else {
    const oldMask = (typeof process.umask === "function") ? process.umask(0o077) : null;
    try {
      await sftpFastGet(sftp, remotePath, localPath);
    } finally {
      if (oldMask !== null) process.umask(oldMask);
    }
    return 1;
  }
}

function fileModeString(mode) {
  const types = [
    [0o140000, "s"], [0o120000, "l"], [0o100000, "-"],
    [0o060000, "b"], [0o040000, "d"], [0o020000, "c"], [0o010000, "p"],
  ];
  let ch = "?";
  for (const [m, c] of types) { if ((mode & 0o170000) === m) { ch = c; break; } }
  const r = (m, sh) => ((m >> sh) & 0o1) ? "x" : "-";
  const w = (m, sh) => ((m >> sh) & 0o2) ? "w" : "-";
  const rr = (m, sh) => ((m >> sh) & 0o4) ? "r" : "-";
  return ch +
    rr(mode, 6) + w(mode, 6) + r(mode, 6) +
    rr(mode, 3) + w(mode, 3) + r(mode, 3) +
    rr(mode, 0) + w(mode, 0) + r(mode, 0);
}

// ---------- Port forwarding ----------

async function openLocalToRemote(client, { local_host, local_port, remote_host, remote_port }) {
  return new Promise((resolveC, rejectC) => {
    const server = net.createServer((sock) => {
      client.forwardOut(
        sock.remoteAddress || "127.0.0.1",
        sock.remotePort || 0,
        remote_host,
        remote_port,
        (err, stream) => {
          if (err) { try { sock.destroy(); } catch { /* ignore */ } return; }
          sock.pipe(stream).pipe(sock);
        }
      );
    });
    server.on("error", rejectC);
    server.listen(local_port, local_host || "127.0.0.1", () => {
      const forwardId = randomUUID();
      forwards.set(forwardId, {
        direction: "local_to_remote",
        server,
        close: () => new Promise((r) => server.close(() => r())),
        description: `local ${local_host || "127.0.0.1"}:${local_port} -> remote ${remote_host}:${remote_port}`,
      });
      resolveC({ forward_id: forwardId, listening_on: `${local_host || "127.0.0.1"}:${local_port}` });
    });
  });
}

async function openRemoteToLocal(client, { remote_host, remote_port, local_host, local_port }) {
  return new Promise((resolveC, rejectC) => {
    client.forwardIn(remote_host || "0.0.0.0", remote_port, (err, boundPort) => {
      if (err) return rejectC(err);
      const listener = (info, accept, reject) => {
        if (info.destPort !== boundPort) return;
        const sock = net.connect(local_port, local_host || "127.0.0.1");
        const stream = accept();
        sock.on("error", () => { try { stream.close(); } catch {} });
        stream.on("close", () => { try { sock.destroy(); } catch {} });
        stream.pipe(sock).pipe(stream);
      };
      client.on("tcp connection", listener);
      const forwardId = randomUUID();
      forwards.set(forwardId, {
        direction: "remote_to_local",
        close: () => new Promise((resolve2) => {
          client.removeListener("tcp connection", listener);
          client.unforwardIn(remote_host || "0.0.0.0", boundPort, () => resolve2());
        }),
        description: `remote ${remote_host || "0.0.0.0"}:${boundPort} -> local ${local_host || "127.0.0.1"}:${local_port}`,
      });
      resolveC({ forward_id: forwardId, remote_listening_port: boundPort });
    });
  });
}

// ---------- Tool schema ----------

const TOOLS = [
  {
    name: "ssh_connect",
    description: "Open an SSH session. Validates host is not on a private network (unless allow_private:true). Enforces known-hosts TOFU (strictHostKeyChecking: 'ask'|'yes'|'no', default 'ask'). Returns session_id for use by all other tools.",
    inputSchema: {
      type: "object",
      required: ["host", "username"],
      properties: {
        host: { type: "string" },
        port: { type: "number", default: 22 },
        username: { type: "string" },
        password: { type: "string" },
        privateKey: { type: "string", description: "Path to a private key file OR the raw key material. Passphrase via 'passphrase'." },
        passphrase: { type: "string" },
        auth: { type: "string", enum: ["password", "privateKey", "agent"] },
        allow_private: { type: "boolean", default: false, description: "Permit connection to private/loopback/link-local addresses." },
        strictHostKeyChecking: { type: "string", enum: ["ask", "yes", "no"], default: "ask" },
        ready_timeout_ms: { type: "number", default: 20000 },
      },
    },
  },
  {
    name: "ssh_disconnect",
    description: "Close an SSH session. Releases all associated shells and forwards.",
    inputSchema: { type: "object", required: ["session_id"], properties: { session_id: { type: "string" } } },
  },
  {
    name: "ssh_list_sessions",
    description: "Inventory live SSH sessions with uptime and peer info.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "ssh_exec",
    description: "Run a single command on a session. Returns stdout, stderr, exit code, and duration. Optional cwd (auto-quoted), environment variables, and timeout.",
    inputSchema: {
      type: "object",
      required: ["session_id", "command"],
      properties: {
        session_id: { type: "string" },
        command: { type: "string" },
        cwd: { type: "string" },
        env: { type: "object", additionalProperties: { type: "string" } },
        timeout_ms: { type: "number", default: 60000 },
        pty: { type: "boolean", default: false, description: "Request a PTY (needed for commands that detect TTY, like sudo without NOPASSWD)." },
      },
    },
  },
  {
    name: "ssh_exec_batch",
    description: "Run an array of commands sequentially on one session. Optional stop_on_error.",
    inputSchema: {
      type: "object",
      required: ["session_id", "commands"],
      properties: {
        session_id: { type: "string" },
        commands: { type: "array", items: { type: "string" } },
        stop_on_error: { type: "boolean", default: true },
        timeout_ms: { type: "number", default: 60000 },
        cwd: { type: "string" },
        env: { type: "object", additionalProperties: { type: "string" } },
      },
    },
  },
  {
    name: "ssh_shell_interactive",
    description: "Open a full PTY interactive shell. Returns a shell_id. Use ssh_shell_send/ssh_shell_read for the duration of the shell.",
    inputSchema: {
      type: "object",
      required: ["session_id"],
      properties: { session_id: { type: "string" } },
    },
  },
  {
    name: "ssh_shell_send",
    description: "Write input (commonly ending with \\n) to an interactive shell.",
    inputSchema: {
      type: "object",
      required: ["shell_id", "input"],
      properties: { shell_id: { type: "string" }, input: { type: "string" } },
    },
  },
  {
    name: "ssh_shell_read",
    description: "Drain buffered output from an interactive shell. timeout_ms is the settle delay before draining.",
    inputSchema: {
      type: "object",
      required: ["shell_id"],
      properties: { shell_id: { type: "string" }, timeout_ms: { type: "number", default: 1500 } },
    },
  },
  {
    name: "ssh_shell_close",
    description: "Close an interactive shell.",
    inputSchema: { type: "object", required: ["shell_id"], properties: { shell_id: { type: "string" } } },
  },
  {
    name: "ssh_sftp_upload",
    description: "Upload a local path to a remote path. If the local path is a directory, uploads recursively (creating the remote dir structure).",
    inputSchema: {
      type: "object",
      required: ["session_id", "local_path", "remote_path"],
      properties: {
        session_id: { type: "string" },
        local_path: { type: "string" },
        remote_path: { type: "string" },
      },
    },
  },
  {
    name: "ssh_sftp_download",
    description: "Download a remote path to a local path. If remote is a directory, downloads recursively.",
    inputSchema: {
      type: "object",
      required: ["session_id", "remote_path", "local_path"],
      properties: {
        session_id: { type: "string" },
        remote_path: { type: "string" },
        local_path: { type: "string" },
      },
    },
  },
  {
    name: "ssh_sftp_list",
    description: "List a remote directory with full stat info: mode, size, mtime, type.",
    inputSchema: {
      type: "object",
      required: ["session_id", "remote_path"],
      properties: {
        session_id: { type: "string" },
        remote_path: { type: "string" },
      },
    },
  },
  {
    name: "ssh_sftp_read_file",
    description: "Read a small remote file (5 MB cap). Returns content as UTF-8 text or base64 if binary.",
    inputSchema: {
      type: "object",
      required: ["session_id", "remote_path"],
      properties: {
        session_id: { type: "string" },
        remote_path: { type: "string" },
        encoding: { type: "string", enum: ["utf8", "base64"], default: "utf8" },
      },
    },
  },
  {
    name: "ssh_sftp_write_file",
    description: "Write content to a remote path. Overwrites by default.",
    inputSchema: {
      type: "object",
      required: ["session_id", "remote_path", "content"],
      properties: {
        session_id: { type: "string" },
        remote_path: { type: "string" },
        content: { type: "string" },
        encoding: { type: "string", enum: ["utf8", "base64"], default: "utf8" },
        overwrite: { type: "boolean", default: true },
      },
    },
  },
  {
    name: "ssh_sftp_delete",
    description: "Delete a file or an empty directory. (Recursive delete is not supported by design — compose with ssh_exec 'rm -rf' if you need it.)",
    inputSchema: {
      type: "object",
      required: ["session_id", "remote_path"],
      properties: {
        session_id: { type: "string" },
        remote_path: { type: "string" },
      },
    },
  },
  {
    name: "ssh_sftp_mkdir",
    description: "Create a remote directory.",
    inputSchema: {
      type: "object",
      required: ["session_id", "remote_path"],
      properties: {
        session_id: { type: "string" },
        remote_path: { type: "string" },
      },
    },
  },
  {
    name: "ssh_sftp_rename",
    description: "Rename or move a remote path.",
    inputSchema: {
      type: "object",
      required: ["session_id", "from_path", "to_path"],
      properties: {
        session_id: { type: "string" },
        from_path: { type: "string" },
        to_path: { type: "string" },
      },
    },
  },
  {
    name: "ssh_port_forward",
    description: "Open a TCP port forward. direction=local_to_remote listens locally and relays to a remote host via the SSH session. direction=remote_to_local listens on the remote host and relays to a local port.",
    inputSchema: {
      type: "object",
      required: ["session_id", "direction"],
      properties: {
        session_id: { type: "string" },
        direction: { type: "string", enum: ["local_to_remote", "remote_to_local"] },
        local_host: { type: "string", default: "127.0.0.1" },
        local_port: { type: "number" },
        remote_host: { type: "string" },
        remote_port: { type: "number" },
      },
    },
  },
  {
    name: "ssh_port_forward_list",
    description: "List active port forwards with their descriptions.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "ssh_port_forward_close",
    description: "Close a specific port forward by its forward_id.",
    inputSchema: { type: "object", required: ["forward_id"], properties: { forward_id: { type: "string" } } },
  },
  {
    name: "ssh_known_hosts_verify",
    description: "Check a host against ~/.ssh/known_hosts. Returns whether an entry exists, the key type(s), and a safely-truncated fingerprint. Does NOT open a network connection.",
    inputSchema: {
      type: "object",
      required: ["host"],
      properties: { host: { type: "string" }, port: { type: "number", default: 22 } },
    },
  },
];

// ---------- Server ----------

const server = new Server(
  { name: "ssh-remote-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } }
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args = {} } = req.params;
  try {
    switch (name) {
      case "ssh_connect": {
        const result = await sshConnect(args);
        return { content: [argText(result)] };
      }
      case "ssh_disconnect": {
        const s = sessions.get(args.session_id);
        if (!s) return errText(`Unknown session_id: ${args.session_id}`);
        // Close all shells and forwards owned by this session implicitly (they die with the client).
        for (const [sid, rec] of shells) {
          try { rec.stream.end(); } catch { /* ignore */ }
          shells.delete(sid);
        }
        for (const [fid, rec] of forwards) {
          try { await rec.close(); } catch { /* ignore */ }
          forwards.delete(fid);
        }
        try { s.client.end(); } catch { /* ignore */ }
        sessions.delete(args.session_id);
        return { content: [argText({ closed: true })] };
      }
      case "ssh_list_sessions": {
        const now = Date.now();
        const items = [];
        for (const [id, s] of sessions) {
          items.push({
            session_id: id,
            host: s.host,
            port: s.port,
            username: s.username,
            uptime_ms: now - s.connectedAt,
            idle_ms: now - s.lastUsedAt,
            fingerprint: s.fingerprint,
          });
        }
        return { content: [argText({ sessions: items })] };
      }
      case "ssh_exec": {
        const s = getSession(args.session_id);
        const result = await execCmd(s.client, args.command, {
          timeoutMs: args.timeout_ms ?? 60000,
          env: args.env ?? {},
          cwd: args.cwd,
          pty: !!args.pty,
        });
        return { content: [argText(result)] };
      }
      case "ssh_exec_batch": {
        const s = getSession(args.session_id);
        const stopOnError = args.stop_on_error !== false;
        const results = [];
        for (const cmd of args.commands || []) {
          const r = await execCmd(s.client, cmd, {
            timeoutMs: args.timeout_ms ?? 60000,
            env: args.env ?? {},
            cwd: args.cwd,
            pty: false,
          });
          results.push({ command: cmd, ...r });
          if (stopOnError && (r.exit_code !== 0 || r.timed_out)) break;
        }
        return { content: [argText({ results, total: results.length })] };
      }
      case "ssh_shell_interactive": {
        const s = getSession(args.session_id);
        const shellId = await openShell(s.client);
        // Attach session binding so we can clean up
        shells.get(shellId).sessionId = args.session_id;
        return { content: [argText({ shell_id: shellId })] };
      }
      case "ssh_shell_send": {
        return { content: [argText(shellSend(args.shell_id, args.input ?? ""))] };
      }
      case "ssh_shell_read": {
        const r = await shellRead(args.shell_id, args.timeout_ms ?? 1500);
        return { content: [argText(r)] };
      }
      case "ssh_shell_close": {
        return { content: [argText(shellClose(args.shell_id))] };
      }
      case "ssh_sftp_upload": {
        const s = getSession(args.session_id);
        const sftp = await openSftp(s.client);
        try {
          const n = await sftpUploadRecursive(sftp, args.local_path, args.remote_path);
          return { content: [argText({ uploaded_files: n })] };
        } finally { try { sftp.end(); } catch { /* ignore */ } }
      }
      case "ssh_sftp_download": {
        const s = getSession(args.session_id);
        const sftp = await openSftp(s.client);
        try {
          const n = await sftpDownloadRecursive(sftp, args.remote_path, args.local_path);
          return { content: [argText({ downloaded_files: n })] };
        } finally { try { sftp.end(); } catch { /* ignore */ } }
      }
      case "ssh_sftp_list": {
        const s = getSession(args.session_id);
        const sftp = await openSftp(s.client);
        try {
          const list = await sftpReaddir(sftp, args.remote_path);
          const entries = list.map((e) => {
            const a = e.attrs || {};
            return {
              name: e.filename,
              type: (a.mode & 0o170000) === 0o040000 ? "directory"
                  : (a.mode & 0o170000) === 0o120000 ? "symlink"
                  : (a.mode & 0o170000) === 0o100000 ? "file"
                  : "other",
              size: a.size,
              mode_octal: (a.mode & 0o7777).toString(8).padStart(4, "0"),
              mode_string: fileModeString(a.mode),
              mtime: a.mtime ? new Date(a.mtime * 1000).toISOString() : null,
              uid: a.uid, gid: a.gid,
            };
          });
          return { content: [argText({ path: args.remote_path, entries })] };
        } finally { try { sftp.end(); } catch { /* ignore */ } }
      }
      case "ssh_sftp_read_file": {
        const s = getSession(args.session_id);
        const sftp = await openSftp(s.client);
        try {
          const st = await sftpStat(sftp, args.remote_path);
          if (st.size > 5 * 1024 * 1024) {
            return errText(`File ${args.remote_path} is ${st.size} bytes — exceeds 5 MB cap. Use ssh_sftp_download for large files.`);
          }
          const buf = await sftpReadFile(sftp, args.remote_path);
          if ((args.encoding || "utf8") === "base64") {
            return { content: [argText({ path: args.remote_path, size: buf.length, encoding: "base64", content: buf.toString("base64") })] };
          }
          return { content: [argText({ path: args.remote_path, size: buf.length, encoding: "utf8", content: buf.toString("utf8") })] };
        } finally { try { sftp.end(); } catch { /* ignore */ } }
      }
      case "ssh_sftp_write_file": {
        const s = getSession(args.session_id);
        const sftp = await openSftp(s.client);
        try {
          if (args.overwrite === false) {
            try { await sftpStat(sftp, args.remote_path); return errText(`Path ${args.remote_path} exists and overwrite=false`); } catch { /* ok */ }
          }
          const buf = (args.encoding === "base64")
            ? Buffer.from(args.content, "base64")
            : Buffer.from(args.content, "utf8");
          await sftpWriteFile(sftp, args.remote_path, buf);
          return { content: [argText({ written: true, size: buf.length })] };
        } finally { try { sftp.end(); } catch { /* ignore */ } }
      }
      case "ssh_sftp_delete": {
        const s = getSession(args.session_id);
        const sftp = await openSftp(s.client);
        try {
          let kind = "file";
          try {
            const st = await sftpLstat(sftp, args.remote_path);
            if ((st.mode & 0o170000) === 0o040000) kind = "directory";
          } catch { /* fall through, try file unlink */ }
          if (kind === "directory") await sftpRmdir(sftp, args.remote_path);
          else await sftpUnlink(sftp, args.remote_path);
          return { content: [argText({ deleted: true, kind })] };
        } finally { try { sftp.end(); } catch { /* ignore */ } }
      }
      case "ssh_sftp_mkdir": {
        const s = getSession(args.session_id);
        const sftp = await openSftp(s.client);
        try {
          await sftpMkdir(sftp, args.remote_path);
          return { content: [argText({ created: true })] };
        } finally { try { sftp.end(); } catch { /* ignore */ } }
      }
      case "ssh_sftp_rename": {
        const s = getSession(args.session_id);
        const sftp = await openSftp(s.client);
        try {
          await sftpRename(sftp, args.from_path, args.to_path);
          return { content: [argText({ renamed: true })] };
        } finally { try { sftp.end(); } catch { /* ignore */ } }
      }
      case "ssh_port_forward": {
        const s = getSession(args.session_id);
        if (args.direction === "local_to_remote") {
          if (!args.local_port || !args.remote_host || !args.remote_port) {
            return errText("local_to_remote requires local_port, remote_host, remote_port");
          }
          const r = await openLocalToRemote(s.client, args);
          return { content: [argText({ direction: "local_to_remote", ...r, description: forwards.get(r.forward_id).description })] };
        } else if (args.direction === "remote_to_local") {
          if (typeof args.remote_port !== "number" || !args.local_port) {
            return errText("remote_to_local requires remote_port (0 for any) and local_port");
          }
          const r = await openRemoteToLocal(s.client, args);
          return { content: [argText({ direction: "remote_to_local", ...r, description: forwards.get(r.forward_id).description })] };
        } else {
          return errText("direction must be 'local_to_remote' or 'remote_to_local'");
        }
      }
      case "ssh_port_forward_list": {
        const items = [];
        for (const [id, rec] of forwards) {
          items.push({ forward_id: id, direction: rec.direction, description: rec.description });
        }
        return { content: [argText({ forwards: items })] };
      }
      case "ssh_port_forward_close": {
        const rec = forwards.get(args.forward_id);
        if (!rec) return errText(`Unknown forward_id: ${args.forward_id}`);
        try { await rec.close(); } catch { /* ignore */ }
        forwards.delete(args.forward_id);
        return { content: [argText({ closed: true })] };
      }
      case "ssh_known_hosts_verify": {
        const host = args.host;
        const port = args.port ?? 22;
        const lines = await readKnownHostsLines();
        const matches = [];
        for (const line of lines) {
          if (hostMatchesLine(host, port, line)) {
            const e = parseKnownHostsLineKey(line);
            if (e) {
              const fp = "SHA256:" + createHash("sha256").update(Buffer.from(e.key, "base64")).digest("base64").replace(/=+$/, "");
              matches.push({ type: e.type, fingerprint: fp });
            }
          }
        }
        return { content: [argText({ host, port, in_known_hosts: matches.length > 0, keys: matches })] };
      }
      default:
        return errText(`Unknown tool: ${name}`);
    }
  } catch (err) {
    return errText(redactSecret(err?.message ?? String(err)));
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
