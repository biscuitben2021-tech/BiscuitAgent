#!/usr/bin/env node
// log-forensics-mcp — stream-ingest large log files, index in SQLite, answer incident questions.
// Stdio JSON-RPC MCP server. State at ~/.log-forensics-mcp/<workspace>/ (0700 dir, 0600 files).

import { Server } from '@modelcontextprotocol/sdk/server/index.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { CallToolRequestSchema, ListToolsRequestSchema } from '@modelcontextprotocol/sdk/types.js';
import { createReadStream, existsSync, mkdirSync, readdirSync, statSync, unlinkSync } from 'node:fs';
import { homedir } from 'node:os';
import { join, basename, resolve, extname } from 'node:path';
import { createInterface } from 'node:readline';
import { createGunzip, createBrotliDecompress } from 'node:zlib';
import { spawn } from 'node:child_process';
import { pipeline } from 'node:stream/promises';
import Database from 'better-sqlite3';

// ------- state dir -------
const workspace = process.env.LOG_FORENSICS_WORKSPACE || 'default';
const stateDir = join(homedir(), '.log-forensics-mcp', workspace);
if (!existsSync(stateDir)) mkdirSync(stateDir, { recursive: true, mode: 0o700 });
const dbPath = join(stateDir, 'index.sqlite');

const db = new Database(dbPath);
db.pragma('journal_mode = WAL');
db.pragma('synchronous = NORMAL');
db.pragma('temp_store = MEMORY');

db.exec(`
  CREATE TABLE IF NOT EXISTS sources (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    path TEXT NOT NULL UNIQUE,
    format TEXT,
    ingested_at INTEGER NOT NULL,
    line_count INTEGER DEFAULT 0,
    parse_success INTEGER DEFAULT 0
  );
  CREATE TABLE IF NOT EXISTS events (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    source_id INTEGER NOT NULL,
    ts INTEGER,
    level TEXT,
    status INTEGER,
    endpoint TEXT,
    latency_ms REAL,
    request_id TEXT,
    message TEXT NOT NULL,
    raw TEXT NOT NULL,
    FOREIGN KEY(source_id) REFERENCES sources(id) ON DELETE CASCADE
  );
  CREATE INDEX IF NOT EXISTS idx_events_ts ON events(ts);
  CREATE INDEX IF NOT EXISTS idx_events_level ON events(level);
  CREATE INDEX IF NOT EXISTS idx_events_status ON events(status);
  CREATE INDEX IF NOT EXISTS idx_events_request_id ON events(request_id);
  CREATE INDEX IF NOT EXISTS idx_events_source_ts ON events(source_id, ts);
  CREATE VIRTUAL TABLE IF NOT EXISTS events_fts USING fts5(message, raw, content='events', content_rowid='id');
  CREATE TRIGGER IF NOT EXISTS events_fts_ai AFTER INSERT ON events BEGIN
    INSERT INTO events_fts(rowid, message, raw) VALUES (new.id, new.message, new.raw);
  END;
  CREATE TRIGGER IF NOT EXISTS events_fts_ad AFTER DELETE ON events BEGIN
    INSERT INTO events_fts(events_fts, rowid, message, raw) VALUES ('delete', old.id, old.message, old.raw);
  END;
  CREATE TABLE IF NOT EXISTS custom_formats (
    source_id INTEGER PRIMARY KEY,
    regex TEXT NOT NULL,
    timestamp_field TEXT,
    message_field TEXT,
    FOREIGN KEY(source_id) REFERENCES sources(id) ON DELETE CASCADE
  );
`);

// ------- format detectors -------
const FORMATS = {
  nginx_combined: /^(\S+) - (\S+) \[([^\]]+)\] "(\S+) (\S+) (\S+)" (\d{3}) (\d+|-) "([^"]*)" "([^"]*)"/,
  nginx_json: /^\s*\{.*"request"\s*:/,
  apache_common: /^(\S+) (\S+) (\S+) \[([^\]]+)\] "([^"]+)" (\d{3}) (\d+|-)/,
  syslog_rfc3164: /^<?\d*>?([A-Z][a-z]{2}\s+\d{1,2}\s\d{2}:\d{2}:\d{2})\s(\S+)\s([^:\[]+)(\[\d+\])?:\s(.*)$/,
  syslog_rfc5424: /^<\d+>\d\s(\S+)\s(\S+)\s(\S+)\s(\S+)\s(\S+)\s/,
  journald_json: /^\s*\{.*"__REALTIME_TIMESTAMP"/,
  kubectl_json: /^\s*\{.*"kind"\s*:\s*"[A-Z]/,
  docker_logs: /^\S+\s+\|\s/,
  cloudwatch_json: /^\s*\{.*"logStream"/,
  generic_level_ts: /^(TRACE|DEBUG|INFO|WARN|WARNING|ERROR|FATAL|CRITICAL)\s+(\S+)\s+(.*)$/i,
  iso_leading: /^(\d{4}-\d{2}-\d{2}[T\s]\d{2}:\d{2}:\d{2})/,
  json_generic: /^\s*\{/,
};

function sniffFormat(lines) {
  const tallies = {};
  for (const line of lines) {
    if (!line.trim()) continue;
    for (const [name, re] of Object.entries(FORMATS)) {
      if (re.test(line)) {
        tallies[name] = (tallies[name] || 0) + 1;
        break;
      }
    }
  }
  let best = 'plain_text', bestCount = 0;
  for (const [name, count] of Object.entries(tallies)) {
    if (count > bestCount) { best = name; bestCount = count; }
  }
  const total = lines.filter(l => l.trim()).length || 1;
  return { format: best, confidence: +(bestCount / total).toFixed(2) };
}

// ------- parsers -------
function parseISOTimestamp(s) {
  if (!s) return null;
  const d = new Date(s);
  return isNaN(d.getTime()) ? null : d.getTime();
}

function parseNginxCombined(line) {
  const m = FORMATS.nginx_combined.exec(line);
  if (!m) return null;
  const ts = parseNginxTime(m[3]);
  const [method, path] = [m[4], m[5]];
  const status = parseInt(m[7], 10);
  return { ts, level: null, status, endpoint: `${method} ${path}`, latency_ms: null, request_id: extractRequestID(line), message: `${method} ${path} ${status}` };
}
function parseNginxTime(s) {
  // "23/Apr/2026:03:35:14 +0000"
  const m = /^(\d{2})\/(\w{3})\/(\d{4}):(\d{2}):(\d{2}):(\d{2})\s([+-]\d{4})/.exec(s);
  if (!m) return null;
  const months = { Jan:0,Feb:1,Mar:2,Apr:3,May:4,Jun:5,Jul:6,Aug:7,Sep:8,Oct:9,Nov:10,Dec:11 };
  const d = new Date(Date.UTC(+m[3], months[m[2]], +m[1], +m[4], +m[5], +m[6]));
  const off = m[7];
  const sign = off[0] === '-' ? 1 : -1;
  const oh = +off.slice(1,3), om = +off.slice(3,5);
  return d.getTime() + sign * (oh * 3600 + om * 60) * 1000;
}

function parseJSONLine(line) {
  try {
    const obj = JSON.parse(line);
    const ts =
      obj.timestamp || obj.ts || obj['@timestamp'] || obj.time ||
      obj.eventTime || obj.date || null;
    const tsMs = typeof ts === 'number' ? (ts > 1e12 ? ts : ts * 1000) : parseISOTimestamp(ts);
    const level = obj.level || obj.severity || obj.levelname || null;
    const status = obj.status || obj.statusCode || obj.http?.status || null;
    const endpoint = obj.endpoint || obj.path || obj.request?.uri || null;
    const latency = obj.latency_ms || obj.duration_ms || obj.response_time || null;
    const requestID = obj.request_id || obj.requestId || obj.trace_id || obj.traceId || obj.correlation_id || null;
    const msg = obj.message || obj.msg || obj.log || JSON.stringify(obj).slice(0, 500);
    return { ts: tsMs, level, status: status ? parseInt(status, 10) : null, endpoint, latency_ms: latency, request_id: requestID, message: String(msg) };
  } catch {
    return null;
  }
}

function parseSyslog3164(line) {
  const m = FORMATS.syslog_rfc3164.exec(line);
  if (!m) return null;
  const now = new Date();
  const ts = new Date(`${m[1]} ${now.getFullYear()}`).getTime();
  return { ts: isNaN(ts) ? null : ts, level: null, status: null, endpoint: null, latency_ms: null, request_id: extractRequestID(line), message: m[5] };
}

function parseGenericLevelTS(line) {
  const m = FORMATS.generic_level_ts.exec(line);
  if (!m) return null;
  return { ts: parseISOTimestamp(m[2]), level: m[1].toUpperCase(), status: null, endpoint: null, latency_ms: null, request_id: extractRequestID(line), message: m[3] };
}

function parseISOLeading(line) {
  const m = FORMATS.iso_leading.exec(line);
  const ts = m ? parseISOTimestamp(m[1]) : null;
  const lvlMatch = /\b(TRACE|DEBUG|INFO|WARN|WARNING|ERROR|FATAL|CRITICAL)\b/i.exec(line);
  return { ts, level: lvlMatch ? lvlMatch[1].toUpperCase() : null, status: null, endpoint: null, latency_ms: null, request_id: extractRequestID(line), message: line };
}

function extractRequestID(line) {
  // Look for UUIDs, ULIDs, trace-id-ish hex strings, or quoted request IDs.
  const patterns = [
    /"(request[_-]?id|trace[_-]?id|correlation[_-]?id)"\s*[:=]\s*"([^"]+)"/i,
    /(request[_-]?id|trace[_-]?id|correlation[_-]?id)\s*[:=]\s*([a-zA-Z0-9_-]{8,})/i,
    /\b([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\b/i,
    /"([0-9a-f\-]{12,})"/,
  ];
  for (const p of patterns) {
    const m = p.exec(line);
    if (m) return m[m.length - 1];
  }
  return null;
}

function parseLine(line, format) {
  switch (format) {
    case 'nginx_combined': return parseNginxCombined(line);
    case 'nginx_json':
    case 'journald_json':
    case 'kubectl_json':
    case 'cloudwatch_json':
    case 'json_generic':
      return parseJSONLine(line);
    case 'syslog_rfc3164': return parseSyslog3164(line);
    case 'generic_level_ts': return parseGenericLevelTS(line);
    case 'iso_leading': return parseISOLeading(line);
    default: return parseISOLeading(line);
  }
}

// ------- ingestion -------
async function ingestStream(stream, sourcePath, detectLimit = 100) {
  // Upsert source row.
  let srcId;
  const existing = db.prepare('SELECT id FROM sources WHERE path=?').get(sourcePath);
  if (existing) {
    db.prepare('DELETE FROM sources WHERE id=?').run(existing.id);
  }
  const res = db.prepare('INSERT INTO sources (path, format, ingested_at, line_count, parse_success) VALUES (?, ?, ?, 0, 0)').run(sourcePath, null, Date.now());
  srcId = res.lastInsertRowid;

  const rl = createInterface({ input: stream, crlfDelay: Infinity });
  const sniff = [];
  let total = 0, parsed = 0, format = null;
  const insert = db.prepare('INSERT INTO events (source_id, ts, level, status, endpoint, latency_ms, request_id, message, raw) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)');
  const tx = db.transaction((batch) => { for (const row of batch) insert.run(...row); });
  let batch = [];

  for await (const rawLine of rl) {
    const line = rawLine.length > 65536 ? rawLine.slice(0, 65536) : rawLine;
    total++;
    if (!format && sniff.length < detectLimit) {
      sniff.push(line);
      if (sniff.length === detectLimit || total === 1) {
        if (sniff.length >= 10) {
          const s = sniffFormat(sniff);
          format = s.format;
        }
      }
      continue;
    }
    if (!format && sniff.length >= 1) {
      format = sniffFormat(sniff).format;
      for (const s of sniff) {
        const p = parseLine(s, format);
        if (p) {
          parsed++;
          batch.push([srcId, p.ts, p.level, p.status, p.endpoint, p.latency_ms, p.request_id, p.message, s]);
        } else {
          batch.push([srcId, null, null, null, null, null, extractRequestID(s), s, s]);
        }
      }
      sniff.length = 0;
    }
    const p = parseLine(line, format);
    if (p) {
      parsed++;
      batch.push([srcId, p.ts, p.level, p.status, p.endpoint, p.latency_ms, p.request_id, p.message, line]);
    } else {
      batch.push([srcId, null, null, null, null, null, extractRequestID(line), line, line]);
    }
    if (batch.length >= 5000) { tx(batch); batch = []; }
  }
  // flush remaining sniff buffer if stream was very small.
  if (sniff.length > 0) {
    format = format || sniffFormat(sniff).format;
    for (const s of sniff) {
      const p = parseLine(s, format);
      if (p) { parsed++; batch.push([srcId, p.ts, p.level, p.status, p.endpoint, p.latency_ms, p.request_id, p.message, s]); }
      else batch.push([srcId, null, null, null, null, null, extractRequestID(s), s, s]);
    }
  }
  if (batch.length) tx(batch);

  const confidence = total ? +(parsed / total).toFixed(3) : 0;
  db.prepare('UPDATE sources SET format=?, line_count=?, parse_success=? WHERE id=?').run(format || 'plain_text', total, parsed, srcId);
  return { source_id: srcId, format: format || 'plain_text', line_count: total, parse_success_rate: confidence };
}

function openMaybeCompressed(path) {
  const ext = extname(path).toLowerCase();
  const base = createReadStream(path);
  if (ext === '.gz') return base.pipe(createGunzip());
  if (ext === '.bz2') {
    // Use system bunzip2; zlib has no bzip2. Fallback to spawn.
    const proc = spawn('bunzip2', ['-c', path], { stdio: ['ignore', 'pipe', 'pipe'] });
    return proc.stdout;
  }
  if (ext === '.br') return base.pipe(createBrotliDecompress());
  return base;
}

// ------- query helpers -------
function whereTime(start, end) {
  const conds = [], params = [];
  if (start) { const t = typeof start === 'number' ? start : new Date(start).getTime(); conds.push('ts >= ?'); params.push(t); }
  if (end) { const t = typeof end === 'number' ? end : new Date(end).getTime(); conds.push('ts <= ?'); params.push(t); }
  return { conds, params };
}

// ------- drain3-lite template miner -------
function templateOf(message) {
  return message
    .replace(/\b\d{4}-\d{2}-\d{2}[T\s][0-9:.]+Z?\b/g, '<TS>')
    .replace(/\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b/gi, '<UUID>')
    .replace(/\b\d+\.\d+\.\d+\.\d+\b/g, '<IP>')
    .replace(/\b[0-9]+\b/g, '<N>')
    .replace(/"[^"]*"/g, '<STR>')
    .replace(/\/[^\s"']+/g, '<PATH>')
    .replace(/\s+/g, ' ')
    .trim()
    .slice(0, 300);
}

// ------- tool definitions -------
const tools = [
  { name: 'log_ingest_file', description: 'Stream-ingest a single log file (plain/.gz/.bz2/.br) into the index.',
    inputSchema: { type: 'object', properties: { path: { type: 'string' } }, required: ['path'] } },
  { name: 'log_ingest_dir', description: 'Recursively ingest all files in a directory, auto-detecting format per file.',
    inputSchema: { type: 'object', properties: { path: { type: 'string' }, max_files: { type: 'integer' } }, required: ['path'] } },
  { name: 'log_ingest_stdin', description: 'Ingest a piped stream (e.g. kubectl logs). Reads until EOF.',
    inputSchema: { type: 'object', properties: { label: { type: 'string' } }, required: ['label'] } },
  { name: 'log_sources_list', description: 'List all ingested sources in this workspace.',
    inputSchema: { type: 'object', properties: {} } },
  { name: 'log_source_delete', description: 'Delete a source and reclaim its index space.',
    inputSchema: { type: 'object', properties: { path: { type: 'string' } }, required: ['path'] } },
  { name: 'log_format_sniff', description: 'Inspect the first 100 lines of a file, return detected format + confidence.',
    inputSchema: { type: 'object', properties: { path: { type: 'string' } }, required: ['path'] } },
  { name: 'log_format_override', description: 'Attach a custom regex extractor to a source, with named timestamp/message fields.',
    inputSchema: { type: 'object', properties: { source_path: { type: 'string' }, regex: { type: 'string' }, timestamp_field: { type: 'string' }, message_field: { type: 'string' } }, required: ['source_path', 'regex'] } },
  { name: 'log_search', description: 'Full-text search with time-range filter, source filter, max_results cap.',
    inputSchema: { type: 'object', properties: { query: { type: 'string' }, start: { type: 'string' }, end: { type: 'string' }, source: { type: 'string' }, max_results: { type: 'integer' } }, required: ['query'] } },
  { name: 'log_tail', description: 'Return the last N lines per source.',
    inputSchema: { type: 'object', properties: { n: { type: 'integer' }, source: { type: 'string' } } } },
  { name: 'log_around', description: 'Return N lines before + after a timestamp or a request-id match.',
    inputSchema: { type: 'object', properties: { timestamp: { type: 'string' }, request_id: { type: 'string' }, window: { type: 'integer' } } } },
  { name: 'log_timeline', description: 'Bucketed count-per-minute/hour over a time range, optionally grouped by level/status.',
    inputSchema: { type: 'object', properties: { start: { type: 'string' }, end: { type: 'string' }, bucket: { type: 'string', enum: ['minute', 'hour', 'day'] }, group_by: { type: 'string', enum: ['level', 'status_class', 'source'] } }, required: ['start', 'end'] } },
  { name: 'log_correlate', description: 'Given a request-id / trace-id, find every line across every source that references it.',
    inputSchema: { type: 'object', properties: { key: { type: 'string' } }, required: ['key'] } },
  { name: 'log_pattern_mine', description: 'Cluster lines by structural similarity (drain3-lite). Returns top-N templates with counts + first/last occurrence.',
    inputSchema: { type: 'object', properties: { top_n: { type: 'integer' }, source: { type: 'string' } } } },
  { name: 'log_error_summary', description: 'Top error patterns, frequency, first seen, last seen, "is this new since X?" flag.',
    inputSchema: { type: 'object', properties: { since: { type: 'string' }, top_n: { type: 'integer' } } } },
  { name: 'log_anomaly_detect', description: 'Per-minute rate of errors against a rolling-N-day baseline, flag >3σ spikes.',
    inputSchema: { type: 'object', properties: { start: { type: 'string' }, end: { type: 'string' }, baseline_days: { type: 'integer' }, sigma: { type: 'number' } }, required: ['start', 'end'] } },
  { name: 'log_endpoint_stats', description: 'For nginx/apache: per-endpoint request count, p50/p95/p99 latency, 4xx rate, 5xx rate.',
    inputSchema: { type: 'object', properties: { start: { type: 'string' }, end: { type: 'string' }, source: { type: 'string' }, top_n: { type: 'integer' } } } },
];

// ------- handlers -------
async function handleCall(name, args) {
  args = args || {};
  switch (name) {
    case 'log_ingest_file': {
      const path = resolve(args.path);
      if (!existsSync(path)) return err(`file not found: ${path}`);
      const stream = openMaybeCompressed(path);
      const res = await ingestStream(stream, path);
      return ok(`Ingested ${res.line_count} lines. Format: ${res.format} (parse rate ${(res.parse_success_rate * 100).toFixed(1)}%)`);
    }
    case 'log_ingest_dir': {
      const dir = resolve(args.path);
      if (!existsSync(dir) || !statSync(dir).isDirectory()) return err(`dir not found: ${dir}`);
      const max = args.max_files || 1000;
      const files = [];
      (function walk(p) {
        for (const ent of readdirSync(p, { withFileTypes: true })) {
          if (files.length >= max) return;
          const full = join(p, ent.name);
          if (ent.isDirectory()) walk(full);
          else if (ent.isFile()) files.push(full);
        }
      })(dir);
      const summary = [];
      for (const f of files) {
        try {
          const stream = openMaybeCompressed(f);
          const r = await ingestStream(stream, f);
          summary.push(`${basename(f)}: ${r.line_count} lines (${r.format})`);
        } catch (e) { summary.push(`${basename(f)}: FAILED (${e.message})`); }
      }
      return ok(`Ingested ${files.length} file(s).\n${summary.join('\n')}`);
    }
    case 'log_ingest_stdin': {
      const label = args.label || 'stdin';
      const virtualPath = `stdin://${label}-${Date.now()}`;
      const res = await ingestStream(process.stdin, virtualPath);
      return ok(`Ingested ${res.line_count} lines from stdin as "${label}". Format: ${res.format}`);
    }
    case 'log_sources_list': {
      const rows = db.prepare('SELECT id, path, format, line_count, parse_success, ingested_at FROM sources ORDER BY ingested_at DESC').all();
      if (!rows.length) return ok('No sources ingested yet.');
      const lines = rows.map(r => `[${r.id}] ${r.path} — ${r.format} — ${r.line_count} lines — parsed ${r.parse_success}/${r.line_count}`);
      return ok(lines.join('\n'));
    }
    case 'log_source_delete': {
      const p = resolve(args.path);
      const row = db.prepare('SELECT id FROM sources WHERE path=?').get(p);
      if (!row) return err(`source not found: ${p}`);
      db.prepare('DELETE FROM events WHERE source_id=?').run(row.id);
      db.prepare('DELETE FROM sources WHERE id=?').run(row.id);
      return ok(`Deleted source ${p}`);
    }
    case 'log_format_sniff': {
      const path = resolve(args.path);
      if (!existsSync(path)) return err(`file not found: ${path}`);
      const stream = openMaybeCompressed(path);
      const rl = createInterface({ input: stream, crlfDelay: Infinity });
      const lines = [];
      for await (const l of rl) { lines.push(l); if (lines.length >= 100) break; }
      try { stream.destroy?.(); } catch {}
      const s = sniffFormat(lines);
      return ok(`Format: ${s.format} (confidence ${s.confidence})`);
    }
    case 'log_format_override': {
      const p = resolve(args.source_path);
      const row = db.prepare('SELECT id FROM sources WHERE path=?').get(p);
      if (!row) return err(`source not found: ${p}`);
      try { new RegExp(args.regex); } catch (e) { return err(`invalid regex: ${e.message}`); }
      db.prepare('INSERT OR REPLACE INTO custom_formats (source_id, regex, timestamp_field, message_field) VALUES (?, ?, ?, ?)').run(row.id, args.regex, args.timestamp_field || null, args.message_field || null);
      return ok(`Custom format attached to ${p}. Re-ingest to apply.`);
    }
    case 'log_search': {
      const max = Math.min(args.max_results || 200, 5000);
      const { conds, params } = whereTime(args.start, args.end);
      if (args.source) {
        const sr = db.prepare('SELECT id FROM sources WHERE path=? OR path LIKE ?').get(args.source, `%${args.source}%`);
        if (!sr) return err(`source not matched: ${args.source}`);
        conds.push('source_id=?'); params.push(sr.id);
      }
      const ftsQuery = args.query.replace(/"/g, '""');
      const sql = `SELECT e.ts, e.level, e.status, e.endpoint, e.message, s.path as source
                   FROM events e
                   JOIN events_fts f ON e.id = f.rowid
                   JOIN sources s ON e.source_id = s.id
                   WHERE events_fts MATCH ?
                   ${conds.length ? 'AND ' + conds.join(' AND ') : ''}
                   ORDER BY e.ts ASC LIMIT ?`;
      const rows = db.prepare(sql).all(`"${ftsQuery}"`, ...params, max);
      if (!rows.length) return ok('No matches.');
      return ok(rows.map(r => `[${r.ts ? new Date(r.ts).toISOString() : '?'}] ${basename(r.source)} ${r.level || ''} ${r.status || ''} ${r.message.slice(0, 200)}`).join('\n'));
    }
    case 'log_tail': {
      const n = Math.min(args.n || 50, 1000);
      const bySource = {};
      let sourceIds;
      if (args.source) {
        const sr = db.prepare('SELECT id FROM sources WHERE path=? OR path LIKE ?').get(args.source, `%${args.source}%`);
        if (!sr) return err(`source not matched`);
        sourceIds = [sr.id];
      } else {
        sourceIds = db.prepare('SELECT id FROM sources').all().map(r => r.id);
      }
      for (const sid of sourceIds) {
        const rows = db.prepare('SELECT ts, level, message FROM events WHERE source_id=? ORDER BY id DESC LIMIT ?').all(sid, n);
        const sp = db.prepare('SELECT path FROM sources WHERE id=?').get(sid).path;
        bySource[basename(sp)] = rows.reverse();
      }
      const out = [];
      for (const [src, rows] of Object.entries(bySource)) {
        out.push(`=== ${src} ===`);
        for (const r of rows) out.push(`[${r.ts ? new Date(r.ts).toISOString() : '?'}] ${r.level || ''} ${r.message.slice(0, 200)}`);
      }
      return ok(out.join('\n'));
    }
    case 'log_around': {
      const window = args.window || 20;
      let ts = null;
      if (args.timestamp) ts = parseISOTimestamp(args.timestamp);
      else if (args.request_id) {
        const hit = db.prepare('SELECT ts FROM events WHERE request_id=? ORDER BY ts ASC LIMIT 1').get(args.request_id);
        if (!hit) return err(`request_id not found: ${args.request_id}`);
        ts = hit.ts;
      } else return err('provide timestamp or request_id');
      if (!ts) return err('timestamp could not be parsed');
      const before = db.prepare('SELECT e.ts, e.level, e.message, s.path as source FROM events e JOIN sources s ON e.source_id=s.id WHERE e.ts < ? ORDER BY e.ts DESC LIMIT ?').all(ts, window).reverse();
      const after = db.prepare('SELECT e.ts, e.level, e.message, s.path as source FROM events e JOIN sources s ON e.source_id=s.id WHERE e.ts >= ? ORDER BY e.ts ASC LIMIT ?').all(ts, window);
      const fmt = r => `[${r.ts ? new Date(r.ts).toISOString() : '?'}] ${basename(r.source)} ${r.level || ''} ${r.message.slice(0, 200)}`;
      return ok([...before.map(fmt), '>>> MARK <<<', ...after.map(fmt)].join('\n'));
    }
    case 'log_timeline': {
      const bucket = args.bucket || 'minute';
      const bucketMs = bucket === 'minute' ? 60_000 : bucket === 'hour' ? 3_600_000 : 86_400_000;
      const { conds, params } = whereTime(args.start, args.end);
      const groupExpr =
        args.group_by === 'level' ? 'COALESCE(level, "UNK")' :
        args.group_by === 'status_class' ? '(CASE WHEN status IS NULL THEN "NONE" WHEN status < 300 THEN "2xx" WHEN status < 400 THEN "3xx" WHEN status < 500 THEN "4xx" ELSE "5xx" END)' :
        args.group_by === 'source' ? 'source_id' : '"all"';
      const sql = `SELECT (ts / ${bucketMs}) * ${bucketMs} as bucket_ts, ${groupExpr} as grp, COUNT(*) as c
                   FROM events WHERE ts IS NOT NULL ${conds.length ? 'AND ' + conds.join(' AND ') : ''}
                   GROUP BY bucket_ts, grp ORDER BY bucket_ts ASC`;
      const rows = db.prepare(sql).all(...params);
      if (!rows.length) return ok('No events in range.');
      const out = rows.map(r => `${new Date(r.bucket_ts).toISOString()}  ${r.grp}  ${r.c}`);
      return ok(out.join('\n'));
    }
    case 'log_correlate': {
      const key = args.key;
      const rows = db.prepare(`SELECT e.ts, e.level, e.message, s.path as source
                               FROM events e JOIN sources s ON e.source_id=s.id
                               WHERE e.request_id = ? OR e.raw LIKE ?
                               ORDER BY e.ts ASC LIMIT 1000`).all(key, `%${key}%`);
      if (!rows.length) return ok(`No references to "${key}" found.`);
      return ok(rows.map(r => `[${r.ts ? new Date(r.ts).toISOString() : '?'}] ${basename(r.source)}: ${r.level || ''} ${r.message.slice(0, 200)}`).join('\n'));
    }
    case 'log_pattern_mine': {
      const topN = args.top_n || 20;
      let sourceFilter = '';
      const params = [];
      if (args.source) {
        const sr = db.prepare('SELECT id FROM sources WHERE path=? OR path LIKE ?').get(args.source, `%${args.source}%`);
        if (!sr) return err('source not matched');
        sourceFilter = 'WHERE source_id=?';
        params.push(sr.id);
      }
      const rows = db.prepare(`SELECT message, ts FROM events ${sourceFilter} LIMIT 500000`).all(...params);
      const buckets = new Map();
      for (const r of rows) {
        const t = templateOf(r.message);
        const b = buckets.get(t) || { count: 0, first: r.ts, last: r.ts, example: r.message };
        b.count++;
        if (r.ts && (!b.first || r.ts < b.first)) b.first = r.ts;
        if (r.ts && (!b.last || r.ts > b.last)) b.last = r.ts;
        buckets.set(t, b);
      }
      const sorted = [...buckets.entries()].sort((a, b) => b[1].count - a[1].count).slice(0, topN);
      return ok(sorted.map(([t, b]) =>
        `${b.count.toString().padStart(6)}  ${b.first ? new Date(b.first).toISOString() : '?'} → ${b.last ? new Date(b.last).toISOString() : '?'}  ${t}`
      ).join('\n'));
    }
    case 'log_error_summary': {
      const topN = args.top_n || 20;
      const sinceTs = args.since ? parseISOTimestamp(args.since) : null;
      const rows = db.prepare(`SELECT message, ts FROM events WHERE (level IN ('ERROR','FATAL','CRITICAL','WARN','WARNING') OR (status >= 500)) LIMIT 500000`).all();
      const buckets = new Map();
      for (const r of rows) {
        const t = templateOf(r.message);
        const b = buckets.get(t) || { count: 0, first: r.ts, last: r.ts, seenBeforeSince: false };
        b.count++;
        if (r.ts && (!b.first || r.ts < b.first)) b.first = r.ts;
        if (r.ts && (!b.last || r.ts > b.last)) b.last = r.ts;
        if (sinceTs && r.ts && r.ts < sinceTs) b.seenBeforeSince = true;
        buckets.set(t, b);
      }
      const sorted = [...buckets.entries()].sort((a, b) => b[1].count - a[1].count).slice(0, topN);
      return ok(sorted.map(([t, b]) =>
        `${b.count.toString().padStart(6)}  ${sinceTs ? (b.seenBeforeSince ? 'known  ' : 'NEW    ') : ''}${b.first ? new Date(b.first).toISOString() : '?'} → ${b.last ? new Date(b.last).toISOString() : '?'}  ${t}`
      ).join('\n'));
    }
    case 'log_anomaly_detect': {
      const startTs = parseISOTimestamp(args.start);
      const endTs = parseISOTimestamp(args.end);
      const sigmaThresh = args.sigma || 3;
      const baselineDays = args.baseline_days || 7;
      if (!startTs || !endTs) return err('start/end must be ISO timestamps');
      // Baseline: per-minute error rate over the baselineDays preceding start.
      const baselineStart = startTs - baselineDays * 86400_000;
      const baselineRows = db.prepare(`SELECT (ts/60000)*60000 as m, COUNT(*) as c FROM events
                                       WHERE ts BETWEEN ? AND ? AND (level IN ('ERROR','FATAL') OR status >= 500)
                                       GROUP BY m`).all(baselineStart, startTs);
      const counts = baselineRows.map(r => r.c);
      const mean = counts.length ? counts.reduce((a,b)=>a+b,0) / counts.length : 0;
      const variance = counts.length ? counts.reduce((s,c)=>s+(c-mean)**2,0) / counts.length : 0;
      const sd = Math.sqrt(variance);
      const threshold = mean + sigmaThresh * sd;
      const windowRows = db.prepare(`SELECT (ts/60000)*60000 as m, COUNT(*) as c FROM events
                                     WHERE ts BETWEEN ? AND ? AND (level IN ('ERROR','FATAL') OR status >= 500)
                                     GROUP BY m ORDER BY m`).all(startTs, endTs);
      const spikes = windowRows.filter(r => r.c > threshold);
      if (!spikes.length) return ok(`No anomalies. Baseline: mean=${mean.toFixed(1)}/min sd=${sd.toFixed(1)} threshold=${threshold.toFixed(1)}`);
      return ok(`Baseline mean=${mean.toFixed(1)}/min sd=${sd.toFixed(1)} threshold=${threshold.toFixed(1)}\n` +
        spikes.map(r => `${new Date(r.m).toISOString()}  ${r.c} errors  (+${((r.c - mean)/Math.max(sd,0.001)).toFixed(1)}σ)`).join('\n'));
    }
    case 'log_endpoint_stats': {
      const topN = args.top_n || 20;
      const { conds, params } = whereTime(args.start, args.end);
      if (args.source) {
        const sr = db.prepare('SELECT id FROM sources WHERE path=? OR path LIKE ?').get(args.source, `%${args.source}%`);
        if (!sr) return err('source not matched');
        conds.push('source_id=?'); params.push(sr.id);
      }
      conds.push('endpoint IS NOT NULL');
      const sql = `SELECT endpoint, COUNT(*) as c,
                          AVG(latency_ms) as avg_lat,
                          SUM(CASE WHEN status >= 400 AND status < 500 THEN 1 ELSE 0 END) as c4xx,
                          SUM(CASE WHEN status >= 500 THEN 1 ELSE 0 END) as c5xx
                   FROM events WHERE ${conds.join(' AND ')}
                   GROUP BY endpoint ORDER BY c DESC LIMIT ?`;
      const rows = db.prepare(sql).all(...params, topN);
      if (!rows.length) return ok('No endpoint-bearing events in range.');
      // p50/p95/p99 via per-endpoint latency fetch (slow but simple).
      const out = [`endpoint                                    count     p50    p95    p99  4xx%  5xx%`];
      for (const r of rows) {
        const lats = db.prepare(`SELECT latency_ms FROM events WHERE endpoint=? AND latency_ms IS NOT NULL AND ${conds.slice(0,-1).join(' AND ') || '1=1'} ORDER BY latency_ms ASC`).all(r.endpoint, ...params.slice(0, params.length - 1));
        const arr = lats.map(x => x.latency_ms);
        const p = (q) => arr.length ? arr[Math.min(arr.length - 1, Math.floor(arr.length * q))] : null;
        const fmt = (v) => v == null ? '  -  ' : (+v).toFixed(0).padStart(5);
        out.push(`${r.endpoint.slice(0, 40).padEnd(40)}  ${String(r.c).padStart(7)}  ${fmt(p(0.5))}  ${fmt(p(0.95))}  ${fmt(p(0.99))}  ${((r.c4xx/r.c)*100).toFixed(1).padStart(4)}  ${((r.c5xx/r.c)*100).toFixed(1).padStart(4)}`);
      }
      return ok(out.join('\n'));
    }
    default:
      return err(`unknown tool: ${name}`);
  }
}

function ok(text) { return { content: [{ type: 'text', text }] }; }
function err(text) { return { content: [{ type: 'text', text: `Error: ${text}` }], isError: true }; }

// ------- wire up -------
const server = new Server({ name: 'log-forensics-mcp', version: '1.0.0' }, { capabilities: { tools: {} } });

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools }));
server.setRequestHandler(CallToolRequestSchema, async (req) => {
  try { return await handleCall(req.params.name, req.params.arguments); }
  catch (e) { return err(e.message || String(e)); }
});

const transport = new StdioServerTransport();
await server.connect(transport);
