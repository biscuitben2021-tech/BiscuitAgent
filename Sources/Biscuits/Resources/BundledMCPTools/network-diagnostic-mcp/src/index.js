#!/usr/bin/env node
// network-diagnostic-mcp: Production-grade network diagnostics toolkit.
// Zero npm deps beyond the MCP SDK. Uses Node stdlib for dns/net/tls/dgram.
// External binaries (ping/traceroute) are invoked via spawn with argv arrays.

import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import { spawn } from "node:child_process";
import dns from "node:dns/promises";
import { Resolver } from "node:dns/promises";
import net from "node:net";
import tls from "node:tls";
import { platform } from "node:os";
import crypto from "node:crypto";

// ---------- Helpers ----------

function argText(obj) {
  return { type: "text", text: JSON.stringify(obj, null, 2) };
}

function errText(msg, extra) {
  return {
    content: [
      {
        type: "text",
        text: JSON.stringify({ error: msg, ...(extra ?? {}) }, null, 2),
      },
    ],
    isError: true,
  };
}

function ok(obj) {
  return { content: [argText(obj)] };
}

// Strict validator: only allow DNS-safe charset + IPv6 colons.
// This is the argv safety layer — values that pass this are safe to pass to
// `spawn(cmd, [...args])` with any platform binary.
function validHostOrIP(s) {
  if (typeof s !== "string" || s.length === 0 || s.length > 253) return false;
  return /^[A-Za-z0-9._:\-]+$/.test(s);
}

function validIP(s) {
  return typeof s === "string" && net.isIP(s) !== 0;
}

function clampInt(v, lo, hi, fallback) {
  const n = Number.parseInt(v, 10);
  if (!Number.isFinite(n)) return fallback;
  if (n < lo) return lo;
  if (n > hi) return hi;
  return n;
}

function withTimeout(promise, ms, label) {
  return new Promise((resolve, reject) => {
    const t = setTimeout(
      () => reject(new Error(`timeout after ${ms}ms: ${label}`)),
      ms
    );
    promise.then(
      (v) => {
        clearTimeout(t);
        resolve(v);
      },
      (e) => {
        clearTimeout(t);
        reject(e);
      }
    );
  });
}

// Run a binary with an argv array. Never uses a shell. Returns {code, stdout, stderr}.
function runBinary(cmd, args, { timeoutMs = 10_000 } = {}) {
  return new Promise((resolve, reject) => {
    let child;
    try {
      child = spawn(cmd, args, { shell: false });
    } catch (e) {
      return reject(
        new Error(`spawn failed for ${cmd}: ${e.message ?? String(e)}`)
      );
    }
    let stdout = "";
    let stderr = "";
    const timer = setTimeout(() => {
      try {
        child.kill("SIGKILL");
      } catch {}
      reject(new Error(`runBinary timeout after ${timeoutMs}ms: ${cmd}`));
    }, timeoutMs);
    child.stdout.on("data", (chunk) => {
      stdout += chunk.toString("utf8");
      if (stdout.length > 2 * 1024 * 1024) {
        try {
          child.kill("SIGKILL");
        } catch {}
      }
    });
    child.stderr.on("data", (chunk) => {
      stderr += chunk.toString("utf8");
    });
    child.on("error", (err) => {
      clearTimeout(timer);
      reject(err);
    });
    child.on("close", (code) => {
      clearTimeout(timer);
      resolve({ code, stdout, stderr });
    });
  });
}

// Check if a binary exists on PATH.
async function whichBinary(bin) {
  try {
    const { code } = await runBinary(
      platform() === "win32" ? "where" : "which",
      [bin],
      { timeoutMs: 3000 }
    );
    return code === 0;
  } catch {
    return false;
  }
}

// ---------- IP privacy checks ----------

function ipv4Bytes(ip) {
  if (!net.isIPv4(ip)) return null;
  return ip.split(".").map((n) => parseInt(n, 10));
}

function isPrivateIPv4(ip) {
  const parts = ipv4Bytes(ip);
  if (!parts) return false;
  const [a, b] = parts;
  if (a === 0) return true; // "this" network
  if (a === 10) return true; // RFC1918
  if (a === 127) return true; // loopback
  if (a === 169 && b === 254) return true; // link-local
  if (a === 172 && b >= 16 && b <= 31) return true; // RFC1918
  if (a === 192 && b === 168) return true; // RFC1918
  if (a === 100 && b >= 64 && b <= 127) return true; // CGNAT
  if (a === 192 && b === 0) return true; // IETF protocol assignments
  if (a === 198 && (b === 18 || b === 19)) return true; // benchmarking
  if (a === 198 && b === 51) return true; // TEST-NET-2
  if (a === 203 && b === 0) return true; // TEST-NET-3
  if (a >= 224) return true; // multicast / reserved / 255.255.255.255
  return false;
}

function isPrivateIPv6(ip) {
  if (!net.isIPv6(ip)) return false;
  const lower = ip.toLowerCase();
  if (lower === "::1" || lower === "::") return true;
  // fe80::/10 link-local — do bit check via first hextet
  const first = lower.split(":")[0];
  if (first.length > 0) {
    const hex = parseInt(first, 16);
    if (!Number.isNaN(hex)) {
      if ((hex & 0xffc0) === 0xfe80) return true; // link-local
      if ((hex & 0xfe00) === 0xfc00) return true; // fc00::/7 unique-local
      if ((hex & 0xff00) === 0xff00) return true; // ff00::/8 multicast
    }
  }
  // IPv4-mapped: ::ffff:a.b.c.d
  const m = lower.match(/^::ffff:(\d+\.\d+\.\d+\.\d+)$/);
  if (m) return isPrivateIPv4(m[1]);
  return false;
}

function isPrivateIP(ip) {
  if (net.isIPv4(ip)) return isPrivateIPv4(ip);
  if (net.isIPv6(ip)) return isPrivateIPv6(ip);
  return false;
}

async function assertPublicHost(host, { allowPrivate = false } = {}) {
  if (validIP(host)) {
    if (!allowPrivate && isPrivateIP(host)) {
      throw new Error(`Rejected private/reserved IP literal: ${host}`);
    }
    return [{ address: host, family: net.isIPv4(host) ? 4 : 6 }];
  }
  if (!validHostOrIP(host)) {
    throw new Error(`Invalid hostname charset: ${host}`);
  }
  let addrs;
  try {
    addrs = await dns.lookup(host, { all: true });
  } catch (e) {
    throw new Error(`DNS lookup failed for ${host}: ${e.message ?? e}`);
  }
  if (!allowPrivate) {
    for (const a of addrs) {
      if (isPrivateIP(a.address)) {
        throw new Error(
          `Rejected: ${host} resolves to private/reserved ${a.address}`
        );
      }
    }
  }
  return addrs;
}

// ---------- net_ping ----------

function parsePingOutput(out) {
  // Match common patterns across macOS, Linux, BSD, and Windows tracert/ping.
  const stats = {
    transmitted: null,
    received: null,
    packetLossPercent: null,
    minMs: null,
    avgMs: null,
    maxMs: null,
    stddevMs: null,
  };
  // "5 packets transmitted, 5 packets received, 0.0% packet loss"  (macOS/BSD)
  let m = out.match(
    /(\d+)\s+packets\s+transmitted[,]?\s+(\d+)\s+(?:packets\s+)?received[,]?\s+(?:[+\-]?\d+\s+errors,\s+)?([\d.]+)%\s+packet\s+loss/i
  );
  if (m) {
    stats.transmitted = Number(m[1]);
    stats.received = Number(m[2]);
    stats.packetLossPercent = Number(m[3]);
  } else {
    // Windows: "Packets: Sent = 4, Received = 4, Lost = 0 (0% loss)"
    m = out.match(
      /Packets:\s+Sent\s*=\s*(\d+),\s*Received\s*=\s*(\d+),\s*Lost\s*=\s*\d+\s*\(([\d.]+)%/i
    );
    if (m) {
      stats.transmitted = Number(m[1]);
      stats.received = Number(m[2]);
      stats.packetLossPercent = Number(m[3]);
    }
  }
  // "rtt min/avg/max/mdev = 0.028/0.037/0.043/0.006 ms"  OR
  // "round-trip min/avg/max/stddev = 0.028/0.037/0.043/0.006 ms"
  m = out.match(
    /(?:rtt|round-trip)\s+min\/avg\/max\/(?:mdev|stddev)\s*=\s*([\d.]+)\/([\d.]+)\/([\d.]+)\/([\d.]+)\s*ms/i
  );
  if (m) {
    stats.minMs = Number(m[1]);
    stats.avgMs = Number(m[2]);
    stats.maxMs = Number(m[3]);
    stats.stddevMs = Number(m[4]);
  } else {
    // Windows: "Minimum = 1ms, Maximum = 2ms, Average = 1ms"
    m = out.match(
      /Minimum\s*=\s*(\d+)ms,\s*Maximum\s*=\s*(\d+)ms,\s*Average\s*=\s*(\d+)ms/i
    );
    if (m) {
      stats.minMs = Number(m[1]);
      stats.maxMs = Number(m[2]);
      stats.avgMs = Number(m[3]);
    }
  }
  return stats;
}

async function netPing({ host, count, timeoutSec }) {
  if (!validHostOrIP(host)) throw new Error(`Invalid host: ${host}`);
  const n = clampInt(count, 1, 20, 4);
  const tSec = clampInt(timeoutSec, 1, 30, 4);
  const plat = platform();
  let cmd = "ping";
  let args;
  if (plat === "win32") {
    // Windows: -n count -w timeout-ms
    args = ["-n", String(n), "-w", String(tSec * 1000), host];
  } else if (plat === "darwin") {
    // macOS: -c count -t deadline-seconds
    args = ["-c", String(n), "-t", String(tSec), host];
  } else {
    // Linux/BSD: -c count -W per-packet-timeout-sec
    args = ["-c", String(n), "-W", String(tSec), host];
  }
  if (!(await whichBinary(cmd))) {
    return { error: "binary-not-found", hint: `install ${cmd}` };
  }
  const res = await runBinary(cmd, args, {
    timeoutMs: (tSec + 2) * 1000 * n,
  });
  const stats = parsePingOutput(res.stdout);
  return {
    host,
    count: n,
    timeoutSec: tSec,
    exitCode: res.code,
    stats,
    stdout: res.stdout,
    stderr: res.stderr.slice(0, 4096),
  };
}

// ---------- net_traceroute ----------

async function netTraceroute({ host, maxHops, waitSec }) {
  if (!validHostOrIP(host)) throw new Error(`Invalid host: ${host}`);
  const hops = clampInt(maxHops, 1, 40, 20);
  const wait = clampInt(waitSec, 1, 10, 3);
  const plat = platform();
  let cmd;
  let args;
  if (plat === "win32") {
    cmd = "tracert";
    args = ["-h", String(hops), "-w", String(wait * 1000), host];
  } else {
    cmd = "traceroute";
    args = ["-m", String(hops), "-w", String(wait), "-q", "2", host];
  }
  if (!(await whichBinary(cmd))) {
    return { error: "binary-not-found", hint: `install ${cmd}` };
  }
  const res = await runBinary(cmd, args, {
    timeoutMs: hops * wait * 1000 + 5000,
  });
  // Parse hops from stdout. Each line starts with a hop number (possibly indented).
  const hopEntries = [];
  for (const line of res.stdout.split(/\r?\n/)) {
    const m = line.match(/^\s*(\d+)\s+(.+)$/);
    if (!m) continue;
    const hopNum = Number(m[1]);
    const rest = m[2].trim();
    if (rest === "* * *") {
      hopEntries.push({ hop: hopNum, timeouts: 3, addresses: [] });
      continue;
    }
    // Extract IP addresses and RTTs.
    const addrs = [
      ...new Set(rest.match(/\b(?:\d{1,3}\.){3}\d{1,3}\b/g) ?? []),
    ];
    const rtts = (rest.match(/([\d.]+)\s*ms/g) ?? []).map((s) =>
      Number(s.replace(/\s*ms$/, ""))
    );
    hopEntries.push({ hop: hopNum, addresses: addrs, rttsMs: rtts });
  }
  return {
    host,
    maxHops: hops,
    waitSec: wait,
    exitCode: res.code,
    hops: hopEntries,
    stdout: res.stdout,
    stderr: res.stderr.slice(0, 2048),
  };
}

// ---------- net_dns_lookup ----------

async function netDnsLookup({ name, type, server, timeoutMs }) {
  if (!validHostOrIP(name)) throw new Error(`Invalid name: ${name}`);
  const t = (type ?? "A").toUpperCase();
  const valid = ["A", "AAAA", "MX", "TXT", "NS", "CNAME", "SOA", "SRV", "PTR", "CAA", "ANY"];
  if (!valid.includes(t)) throw new Error(`Unsupported type: ${t}`);
  const resolver = new Resolver();
  if (server) {
    if (!validIP(server)) throw new Error(`Invalid DNS server IP: ${server}`);
    resolver.setServers([server]);
  }
  const tm = clampInt(timeoutMs, 500, 30_000, 5000);
  const methodMap = {
    A: "resolve4",
    AAAA: "resolve6",
    MX: "resolveMx",
    TXT: "resolveTxt",
    NS: "resolveNs",
    CNAME: "resolveCname",
    SOA: "resolveSoa",
    SRV: "resolveSrv",
    PTR: "resolvePtr",
    CAA: "resolveCaa",
    ANY: "resolveAny",
  };
  const method = methodMap[t];
  const result = await withTimeout(
    resolver[method](name),
    tm,
    `dns ${t} ${name}`
  );
  return {
    name,
    type: t,
    server: server ?? "system-default",
    answers: result,
  };
}

// ---------- net_reverse_dns ----------

async function netReverseDns({ ip, server, timeoutMs }) {
  if (!validIP(ip)) throw new Error(`Invalid IP: ${ip}`);
  const resolver = new Resolver();
  if (server) {
    if (!validIP(server)) throw new Error(`Invalid DNS server IP: ${server}`);
    resolver.setServers([server]);
  }
  const tm = clampInt(timeoutMs, 500, 30_000, 5000);
  try {
    const names = await withTimeout(
      resolver.reverse(ip),
      tm,
      `reverse ${ip}`
    );
    return { ip, names, server: server ?? "system-default" };
  } catch (e) {
    return {
      ip,
      names: [],
      error: e.message ?? String(e),
      server: server ?? "system-default",
    };
  }
}

// ---------- net_whois ----------

function whoisQuery(server, query, { timeoutMs = 8000, port = 43 } = {}) {
  return new Promise((resolve, reject) => {
    const sock = net.createConnection({ host: server, port });
    let data = "";
    let done = false;
    const timer = setTimeout(() => {
      if (!done) {
        done = true;
        sock.destroy();
        reject(new Error(`WHOIS timeout ${server}:${port}`));
      }
    }, timeoutMs);
    sock.setEncoding("utf8");
    sock.on("connect", () => {
      sock.write(query + "\r\n");
    });
    sock.on("data", (chunk) => {
      data += chunk;
      if (data.length > 256 * 1024) {
        // cap
        sock.destroy();
      }
    });
    sock.on("end", () => {
      if (done) return;
      done = true;
      clearTimeout(timer);
      resolve(data);
    });
    sock.on("error", (err) => {
      if (done) return;
      done = true;
      clearTimeout(timer);
      reject(err);
    });
  });
}

async function netWhois({ query, timeoutMs }) {
  if (typeof query !== "string" || !query.trim()) {
    throw new Error("query (string) required");
  }
  // Basic whois-safe charset — domains, IPs, ASNs.
  if (!/^[A-Za-z0-9._:\-\s]+$/.test(query) || query.length > 253) {
    throw new Error("Invalid query charset");
  }
  const tm = clampInt(timeoutMs, 1000, 30_000, 10_000);
  // Stage 1: IANA referral.
  const ianaRaw = await whoisQuery("whois.iana.org", query, {
    timeoutMs: tm,
  });
  const referral =
    ianaRaw.match(/^\s*refer:\s*([^\s]+)/im)?.[1] ??
    ianaRaw.match(/^\s*whois:\s*([^\s]+)/im)?.[1] ??
    null;
  let authoritative = null;
  if (referral) {
    try {
      authoritative = await whoisQuery(referral, query, { timeoutMs: tm });
    } catch (e) {
      // Keep IANA result; record error.
      return {
        query,
        ianaReferral: referral,
        ianaResponse: ianaRaw,
        authoritativeError: e.message ?? String(e),
      };
    }
  }
  return {
    query,
    ianaReferral: referral,
    ianaResponse: ianaRaw,
    authoritativeServer: referral,
    authoritativeResponse: authoritative,
  };
}

// ---------- net_port_check ----------

const COMMON_PORTS = [
  21, 22, 23, 25, 53, 80, 110, 143, 443, 465, 587, 993, 995, 3306, 3389, 5432,
  5900, 6379, 8080, 8443, 9200, 27017,
];

function tcpConnectCheck(host, port, { timeoutMs = 2500 } = {}) {
  return new Promise((resolve) => {
    const start = Date.now();
    const sock = net.createConnection({ host, port });
    let settled = false;
    const timer = setTimeout(() => {
      if (!settled) {
        settled = true;
        sock.destroy();
        resolve({ port, open: false, reason: "timeout", ms: Date.now() - start });
      }
    }, timeoutMs);
    sock.once("connect", () => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      sock.destroy();
      resolve({ port, open: true, ms: Date.now() - start });
    });
    sock.once("error", (err) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve({
        port,
        open: false,
        reason: err.code ?? err.message ?? String(err),
        ms: Date.now() - start,
      });
    });
  });
}

async function netPortCheck({
  host,
  ports,
  allow_private,
  timeoutMs,
  concurrency,
}) {
  if (!validHostOrIP(host)) throw new Error(`Invalid host: ${host}`);
  const allowPriv = allow_private === true;
  const addrs = await assertPublicHost(host, { allowPrivate: allowPriv });
  const addr = addrs[0].address;
  const timeout = clampInt(timeoutMs, 200, 10_000, 2500);
  const conc = clampInt(concurrency, 1, 32, 16);
  let list;
  if (Array.isArray(ports) && ports.length) {
    list = ports
      .map((p) => Number(p))
      .filter((p) => Number.isInteger(p) && p > 0 && p < 65536);
    if (list.length === 0) throw new Error("ports: no valid integers");
    if (list.length > 200) throw new Error("ports: max 200 per call");
  } else {
    list = [...COMMON_PORTS];
  }
  // Parallel with a concurrency bound.
  const results = [];
  let i = 0;
  async function worker() {
    while (i < list.length) {
      const p = list[i++];
      const r = await tcpConnectCheck(addr, p, { timeoutMs: timeout });
      results.push(r);
    }
  }
  const workers = Array.from({ length: Math.min(conc, list.length) }, worker);
  await Promise.all(workers);
  results.sort((a, b) => a.port - b.port);
  return {
    host,
    resolved: addr,
    scanned: list.length,
    open: results.filter((r) => r.open).map((r) => r.port),
    closed: results.filter((r) => !r.open).length,
    results,
    allowPrivate: allowPriv,
  };
}

// ---------- net_http_probe ----------

function sendHttpRequest({ urlObj, method, headers, ip, timeoutMs }) {
  // Manual request over TLS/TCP so we can get per-stage timing precisely.
  const isTLS = urlObj.protocol === "https:";
  const port = urlObj.port ? Number(urlObj.port) : isTLS ? 443 : 80;
  const hostHdr = urlObj.port ? `${urlObj.hostname}:${urlObj.port}` : urlObj.hostname;
  const path = urlObj.pathname + (urlObj.search ?? "");
  const defaultHeaders = {
    Host: hostHdr,
    "User-Agent": "network-diagnostic-mcp/1.0",
    Accept: "*/*",
    Connection: "close",
    "Accept-Encoding": "identity",
    ...headers,
  };
  const lines = [`${method} ${path} HTTP/1.1`];
  for (const [k, v] of Object.entries(defaultHeaders)) {
    lines.push(`${k}: ${v}`);
  }
  const reqBuf = Buffer.from(lines.join("\r\n") + "\r\n\r\n", "utf8");
  return new Promise((resolve, reject) => {
    const timings = {
      connectStart: 0,
      connectEnd: 0,
      tlsStart: 0,
      tlsEnd: 0,
      firstByte: 0,
      end: 0,
    };
    let sock;
    let settled = false;
    const timer = setTimeout(() => {
      if (!settled) {
        settled = true;
        try {
          sock?.destroy();
        } catch {}
        reject(new Error(`HTTP probe timeout after ${timeoutMs}ms`));
      }
    }, timeoutMs);
    const bufs = [];
    let totalLen = 0;
    const MAX = 2 * 1024 * 1024;

    const onData = (chunk) => {
      if (timings.firstByte === 0) timings.firstByte = Date.now();
      bufs.push(chunk);
      totalLen += chunk.length;
      if (totalLen > MAX) {
        try {
          sock.destroy();
        } catch {}
      }
    };
    const onClose = () => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      timings.end = Date.now();
      const raw = Buffer.concat(bufs, totalLen).toString("utf8");
      resolve({ raw, timings });
    };
    const onError = (err) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      reject(err);
    };

    timings.connectStart = Date.now();
    if (isTLS) {
      sock = tls.connect({
        host: ip,
        port,
        servername: urlObj.hostname,
        ALPNProtocols: ["http/1.1"],
      });
      sock.once("secureConnect", () => {
        timings.tlsEnd = Date.now();
        timings.connectEnd = timings.tlsEnd;
        sock.write(reqBuf);
      });
      sock.once("ready", () => {
        if (timings.tlsStart === 0) timings.tlsStart = Date.now();
      });
    } else {
      sock = net.createConnection({ host: ip, port });
      sock.once("connect", () => {
        timings.connectEnd = Date.now();
        sock.write(reqBuf);
      });
    }
    sock.on("data", onData);
    sock.on("close", onClose);
    sock.on("error", onError);
  });
}

function parseHttpResponse(raw) {
  const headEnd = raw.indexOf("\r\n\r\n");
  if (headEnd < 0) {
    return { status: 0, headers: {}, bodyPreview: raw.slice(0, 4096) };
  }
  const head = raw.slice(0, headEnd);
  const body = raw.slice(headEnd + 4);
  const [statusLine, ...headerLines] = head.split("\r\n");
  const m = statusLine.match(/^HTTP\/\d\.\d\s+(\d+)\s*(.*)$/);
  const status = m ? Number(m[1]) : 0;
  const statusText = m ? m[2] : statusLine;
  const headers = {};
  for (const line of headerLines) {
    const idx = line.indexOf(":");
    if (idx < 0) continue;
    const k = line.slice(0, idx).trim().toLowerCase();
    const v = line.slice(idx + 1).trim();
    if (headers[k] != null) headers[k] = headers[k] + ", " + v;
    else headers[k] = v;
  }
  return { status, statusText, headers, bodyPreview: body.slice(0, 4096) };
}

async function netHttpProbe({
  url,
  method,
  maxRedirects,
  timeoutMs,
  headers,
}) {
  if (typeof url !== "string" || !/^https?:\/\//i.test(url)) {
    throw new Error("url must be http(s)://...");
  }
  const m = (method ?? "GET").toUpperCase();
  if (!["GET", "HEAD"].includes(m)) {
    throw new Error("method must be GET or HEAD");
  }
  const maxR = clampInt(maxRedirects, 0, 10, 5);
  const tm = clampInt(timeoutMs, 1000, 60_000, 15_000);
  const trace = [];
  let currentUrl = url;
  for (let hop = 0; hop <= maxR; hop++) {
    let u;
    try {
      u = new URL(currentUrl);
    } catch {
      throw new Error(`Invalid URL at hop ${hop}: ${currentUrl}`);
    }
    if (u.protocol !== "http:" && u.protocol !== "https:") {
      throw new Error(`Non-HTTP scheme at hop ${hop}: ${u.protocol}`);
    }
    const dnsStart = Date.now();
    const addrs = await assertPublicHost(u.hostname);
    const dnsEnd = Date.now();
    const addr = addrs[0].address;
    const { raw, timings } = await sendHttpRequest({
      urlObj: u,
      method: m,
      headers: headers ?? {},
      ip: addr,
      timeoutMs: tm,
    });
    const parsed = parseHttpResponse(raw);
    const tlsMs = timings.tlsEnd > 0 ? timings.tlsEnd - timings.tlsStart : 0;
    const tcpMs =
      timings.tlsStart > 0
        ? timings.tlsStart - timings.connectStart
        : timings.connectEnd - timings.connectStart;
    const ttfb = timings.firstByte - timings.connectEnd;
    const total = timings.end - dnsStart;
    trace.push({
      hop,
      url: currentUrl,
      resolvedIP: addr,
      status: parsed.status,
      statusText: parsed.statusText,
      headers: parsed.headers,
      bodyPreview: m === "GET" ? parsed.bodyPreview : "",
      timingMs: {
        dns: dnsEnd - dnsStart,
        tcp: tcpMs,
        tls: tlsMs,
        ttfb: ttfb > 0 ? ttfb : 0,
        total,
      },
    });
    if (parsed.status >= 300 && parsed.status < 400 && parsed.headers.location) {
      const next = new URL(parsed.headers.location, currentUrl).toString();
      currentUrl = next;
      continue;
    }
    break;
  }
  return { startedUrl: url, hops: trace.length, trace };
}

// ---------- net_tls_inspect ----------

function fmtCert(c) {
  const fp256 = crypto
    .createHash("sha256")
    .update(c.raw)
    .digest("hex")
    .match(/.{2}/g)
    .join(":");
  const fp1 = crypto
    .createHash("sha1")
    .update(c.raw)
    .digest("hex")
    .match(/.{2}/g)
    .join(":");
  const validFrom = c.valid_from ? new Date(c.valid_from).toISOString() : null;
  const validTo = c.valid_to ? new Date(c.valid_to).toISOString() : null;
  const daysUntil = validTo
    ? Math.round((new Date(c.valid_to).getTime() - Date.now()) / 86400000)
    : null;
  return {
    subject: c.subject ?? null,
    issuer: c.issuer ?? null,
    subjectAlternativeNames: (c.subjectaltname ?? "")
      .split(",")
      .map((s) => s.trim())
      .filter(Boolean),
    serialNumber: c.serialNumber ?? null,
    signatureAlgorithm: c.sigalg ?? c.asn1Curve ?? null,
    publicKeyBits: c.bits ?? null,
    publicKeyAlgorithm: c.asn1Curve ?? c.nistCurve ?? c.pubkey?.type ?? null,
    validFrom,
    validTo,
    daysUntilExpiry: daysUntil,
    expiringSoon: daysUntil != null && daysUntil <= 30,
    fingerprintSHA256: fp256,
    fingerprintSHA1: fp1,
  };
}

async function netTlsInspect({ host, port, servername, timeoutMs }) {
  if (!validHostOrIP(host)) throw new Error(`Invalid host: ${host}`);
  const p = clampInt(port, 1, 65535, 443);
  const tm = clampInt(timeoutMs, 500, 30_000, 10_000);
  const addrs = await assertPublicHost(host);
  const addr = addrs[0].address;
  const sni = servername ?? host;
  return new Promise((resolve, reject) => {
    const socket = tls.connect({
      host: addr,
      port: p,
      servername: sni,
      rejectUnauthorized: false,
      ALPNProtocols: ["h2", "http/1.1"],
    });
    let settled = false;
    const timer = setTimeout(() => {
      if (!settled) {
        settled = true;
        socket.destroy();
        reject(new Error(`TLS handshake timeout after ${tm}ms`));
      }
    }, tm);
    socket.once("secureConnect", () => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      const peer = socket.getPeerCertificate(true);
      const chain = [];
      let cur = peer;
      const seen = new Set();
      while (cur && Object.keys(cur).length > 0) {
        const fp = cur.fingerprint256 ?? cur.fingerprint ?? "";
        if (seen.has(fp)) break;
        seen.add(fp);
        chain.push(fmtCert(cur));
        if (!cur.issuerCertificate || cur.issuerCertificate === cur) break;
        cur = cur.issuerCertificate;
      }
      const protocol = socket.getProtocol();
      const cipher = socket.getCipher();
      const alpn = socket.alpnProtocol;
      socket.destroy();
      resolve({
        host,
        resolvedIP: addr,
        port: p,
        servername: sni,
        tlsProtocol: protocol,
        cipher,
        alpn,
        authorized: socket.authorized,
        authorizationError: socket.authorizationError
          ? String(socket.authorizationError)
          : null,
        chainLength: chain.length,
        leaf: chain[0] ?? null,
        chain,
      });
    });
    socket.once("error", (err) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      reject(err);
    });
  });
}

// ---------- net_public_ip (DNS TXT via OpenDNS) ----------

async function netPublicIp() {
  const result = {};
  // Method 1: OpenDNS myip.opendns.com A record against their resolver.
  try {
    const r4 = new Resolver();
    r4.setServers(["208.67.222.222", "208.67.220.220"]);
    const a = await withTimeout(
      r4.resolve4("myip.opendns.com"),
      5000,
      "opendns resolve4"
    );
    result.ipv4 = a[0] ?? null;
    result.ipv4Source = "myip.opendns.com via 208.67.222.222";
  } catch (e) {
    result.ipv4 = null;
    result.ipv4Error = e.message ?? String(e);
  }
  // Method 2: Google DNS TXT 'o-o.myaddr.l.google.com' as fallback.
  if (!result.ipv4) {
    try {
      const rg = new Resolver();
      rg.setServers(["8.8.8.8", "8.8.4.4"]);
      const txts = await withTimeout(
        rg.resolveTxt("o-o.myaddr.l.google.com"),
        5000,
        "google txt"
      );
      const flat = (txts[0] ?? []).join("");
      if (flat && net.isIP(flat)) {
        result.ipv4 = flat;
        result.ipv4Source = "o-o.myaddr.l.google.com via 8.8.8.8";
      }
    } catch (e) {
      result.ipv4FallbackError = e.message ?? String(e);
    }
  }
  // IPv6: use OpenDNS as well.
  try {
    const r6 = new Resolver();
    r6.setServers(["2620:119:35::35"]);
    const aaaa = await withTimeout(
      r6.resolve6("myip.opendns.com"),
      5000,
      "opendns resolve6"
    );
    result.ipv6 = aaaa[0] ?? null;
    result.ipv6Source = "myip.opendns.com via 2620:119:35::35";
  } catch (e) {
    result.ipv6 = null;
    result.ipv6Error = e.message ?? String(e);
  }
  return result;
}

// ---------- net_subnet_calc (IPv4 CIDR) ----------

function cidrCalcIPv4(cidr) {
  const m = /^(\d+\.\d+\.\d+\.\d+)\/(\d+)$/.exec(cidr);
  if (!m) throw new Error(`Invalid CIDR: ${cidr}`);
  const ipStr = m[1];
  const prefix = Number(m[2]);
  if (prefix < 0 || prefix > 32) throw new Error("Prefix must be 0-32");
  const parts = ipStr.split(".").map((x) => Number(x));
  if (parts.length !== 4 || parts.some((n) => !Number.isInteger(n) || n < 0 || n > 255)) {
    throw new Error(`Invalid IPv4: ${ipStr}`);
  }
  const ipInt =
    ((parts[0] << 24) | (parts[1] << 16) | (parts[2] << 8) | parts[3]) >>> 0;
  const maskInt = prefix === 0 ? 0 : (~0 << (32 - prefix)) >>> 0;
  const networkInt = (ipInt & maskInt) >>> 0;
  const broadcastInt = (networkInt | (~maskInt >>> 0)) >>> 0;
  const hostBits = 32 - prefix;
  let usable = 0;
  if (hostBits === 0) usable = 1;
  else if (hostBits === 1) usable = 0; // point-to-point per RFC3021 typically allows 2
  else usable = 2 ** hostBits - 2;
  const toDotted = (n) =>
    [(n >>> 24) & 255, (n >>> 16) & 255, (n >>> 8) & 255, n & 255].join(".");
  const toHex = (n) =>
    "0x" +
    n
      .toString(16)
      .padStart(8, "0")
      .match(/.{2}/g)
      .join("");
  const firstHost =
    hostBits <= 1 ? toDotted(networkInt) : toDotted((networkInt + 1) >>> 0);
  const lastHost =
    hostBits <= 1
      ? toDotted(broadcastInt)
      : toDotted((broadcastInt - 1) >>> 0);
  // Classful categorization.
  const a = parts[0];
  let classHint = "unclassful";
  if (a <= 127) classHint = "A";
  else if (a <= 191) classHint = "B";
  else if (a <= 223) classHint = "C";
  else if (a <= 239) classHint = "D (multicast)";
  else classHint = "E (reserved)";
  return {
    cidr,
    network: toDotted(networkInt) + "/" + prefix,
    networkAddress: toDotted(networkInt),
    broadcastAddress: toDotted(broadcastInt),
    subnetMaskDotted: toDotted(maskInt),
    subnetMaskHex: toHex(maskInt),
    wildcardMask: toDotted((~maskInt >>> 0) >>> 0),
    prefixLength: prefix,
    hostBits,
    totalAddresses: 2 ** hostBits,
    usableHosts: usable,
    firstHost,
    lastHost,
    classHint,
    isPrivate: isPrivateIPv4(toDotted(networkInt)),
  };
}

// ---------- MCP server wiring ----------

const TOOLS = [
  {
    name: "net_ping",
    description:
      "ICMP ping a host. Parses RTT stats (min/avg/max/stddev + packet loss) from the platform's native ping. Validates host charset before invoking the binary.",
    inputSchema: {
      type: "object",
      properties: {
        host: { type: "string", description: "hostname or IP" },
        count: { type: "integer", minimum: 1, maximum: 20, default: 4 },
        timeoutSec: {
          type: "integer",
          minimum: 1,
          maximum: 30,
          default: 4,
          description: "per-packet or deadline timeout, platform-dependent",
        },
      },
      required: ["host"],
    },
  },
  {
    name: "net_traceroute",
    description:
      "Trace the route to a host. Uses traceroute on Unix, tracert on Windows. Parses each hop's addresses and RTTs.",
    inputSchema: {
      type: "object",
      properties: {
        host: { type: "string" },
        maxHops: { type: "integer", minimum: 1, maximum: 40, default: 20 },
        waitSec: { type: "integer", minimum: 1, maximum: 10, default: 3 },
      },
      required: ["host"],
    },
  },
  {
    name: "net_dns_lookup",
    description:
      "Query DNS records. Supports A, AAAA, MX, TXT, NS, CNAME, SOA, SRV, PTR, CAA, ANY. Optionally override the resolver.",
    inputSchema: {
      type: "object",
      properties: {
        name: { type: "string" },
        type: {
          type: "string",
          enum: [
            "A",
            "AAAA",
            "MX",
            "TXT",
            "NS",
            "CNAME",
            "SOA",
            "SRV",
            "PTR",
            "CAA",
            "ANY",
          ],
          default: "A",
        },
        server: { type: "string", description: "resolver IP (optional)" },
        timeoutMs: { type: "integer", minimum: 500, maximum: 30000, default: 5000 },
      },
      required: ["name"],
    },
  },
  {
    name: "net_reverse_dns",
    description: "Reverse-DNS (PTR) lookup for an IP.",
    inputSchema: {
      type: "object",
      properties: {
        ip: { type: "string" },
        server: { type: "string", description: "resolver IP (optional)" },
        timeoutMs: { type: "integer", minimum: 500, maximum: 30000, default: 5000 },
      },
      required: ["ip"],
    },
  },
  {
    name: "net_whois",
    description:
      "Two-stage WHOIS over raw TCP: first asks whois.iana.org for a referral, then queries the authoritative server. Domain/IP/ASN supported. No external binary.",
    inputSchema: {
      type: "object",
      properties: {
        query: { type: "string", description: "domain, IP, or AS number" },
        timeoutMs: { type: "integer", minimum: 1000, maximum: 30000, default: 10000 },
      },
      required: ["query"],
    },
  },
  {
    name: "net_port_check",
    description:
      "TCP connect scan. Checks whether each port accepts a connection. By default refuses private/loopback/link-local targets — set allow_private=true to override.",
    inputSchema: {
      type: "object",
      properties: {
        host: { type: "string" },
        ports: {
          type: "array",
          items: { type: "integer", minimum: 1, maximum: 65535 },
          description:
            "explicit port list (max 200). If omitted, uses a default common-port set.",
        },
        allow_private: { type: "boolean", default: false },
        timeoutMs: { type: "integer", minimum: 200, maximum: 10000, default: 2500 },
        concurrency: { type: "integer", minimum: 1, maximum: 32, default: 16 },
      },
      required: ["host"],
    },
  },
  {
    name: "net_http_probe",
    description:
      "HTTP GET/HEAD with full redirect trace and per-stage timing (dns/tcp/tls/ttfb/total). SSRF-safe: every hop's host is resolved and private IPs are rejected.",
    inputSchema: {
      type: "object",
      properties: {
        url: { type: "string" },
        method: { type: "string", enum: ["GET", "HEAD"], default: "GET" },
        maxRedirects: { type: "integer", minimum: 0, maximum: 10, default: 5 },
        timeoutMs: { type: "integer", minimum: 1000, maximum: 60000, default: 15000 },
        headers: { type: "object", additionalProperties: { type: "string" } },
      },
      required: ["url"],
    },
  },
  {
    name: "net_tls_inspect",
    description:
      "Connect over TLS and extract the full certificate chain: subject, issuer, SAN, fingerprints (SHA-256 + SHA-1), signature algorithm, key size, validity window. Flags certs expiring within 30 days.",
    inputSchema: {
      type: "object",
      properties: {
        host: { type: "string" },
        port: { type: "integer", minimum: 1, maximum: 65535, default: 443 },
        servername: {
          type: "string",
          description: "SNI; defaults to host",
        },
        timeoutMs: { type: "integer", minimum: 500, maximum: 30000, default: 10000 },
      },
      required: ["host"],
    },
  },
  {
    name: "net_public_ip",
    description:
      "Report this machine's public IPv4 and IPv6 via DNS (no HTTP). Uses OpenDNS's myip.opendns.com with Google DNS fallback for v4.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "net_subnet_calc",
    description:
      "Compute IPv4 subnet info from a CIDR: network, broadcast, usable host count, first/last host, dotted mask, hex mask, wildcard mask, classful hint, private flag.",
    inputSchema: {
      type: "object",
      properties: { cidr: { type: "string" } },
      required: ["cidr"],
    },
  },
];

const server = new Server(
  { name: "network-diagnostic-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } }
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args = {} } = req.params;
  try {
    switch (name) {
      case "net_ping":
        return ok(await netPing(args));
      case "net_traceroute":
        return ok(await netTraceroute(args));
      case "net_dns_lookup":
        return ok(await netDnsLookup(args));
      case "net_reverse_dns":
        return ok(await netReverseDns(args));
      case "net_whois":
        return ok(await netWhois(args));
      case "net_port_check":
        return ok(await netPortCheck(args));
      case "net_http_probe":
        return ok(await netHttpProbe(args));
      case "net_tls_inspect":
        return ok(await netTlsInspect(args));
      case "net_public_ip":
        return ok(await netPublicIp());
      case "net_subnet_calc":
        return ok(cidrCalcIPv4(String(args.cidr ?? "")));
      default:
        return errText(`Unknown tool: ${name}`);
    }
  } catch (err) {
    return errText(err?.message ?? String(err));
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
