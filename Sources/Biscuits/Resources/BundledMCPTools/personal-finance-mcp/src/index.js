#!/usr/bin/env node
// personal-finance-mcp — CSV ingestion, categorization, recurring detection, cash-flow.
// MIT. Local SQLite at ~/.personal-finance-mcp/finance.db.

import { Server } from '@modelcontextprotocol/sdk/server/index.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from '@modelcontextprotocol/sdk/types.js';
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import crypto from 'node:crypto';
import readline from 'node:readline';

let Database;
try {
  Database = (await import('better-sqlite3')).default;
} catch (e) {
  console.error('better-sqlite3 not installed. Run `npm install` in the personal-finance-mcp directory.');
  process.exit(1);
}

const STATE_DIR = path.join(os.homedir(), '.personal-finance-mcp');
const DB_PATH = path.join(STATE_DIR, 'finance.db');

function ensureState() {
  if (!fs.existsSync(STATE_DIR)) fs.mkdirSync(STATE_DIR, { recursive: true, mode: 0o700 });
  try { fs.chmodSync(STATE_DIR, 0o700); } catch {}
}

function expandPath(p) {
  if (!p) return p;
  if (p.startsWith('~/')) return path.join(os.homedir(), p.slice(2));
  return p;
}

ensureState();
const db = new Database(DB_PATH);
try { fs.chmodSync(DB_PATH, 0o600); } catch {}
db.pragma('journal_mode = WAL');
db.pragma('synchronous = NORMAL');
db.pragma('foreign_keys = ON');

db.exec(`
CREATE TABLE IF NOT EXISTS accounts (
  name TEXT PRIMARY KEY,
  created_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS transactions (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  account TEXT NOT NULL REFERENCES accounts(name) ON DELETE CASCADE,
  date TEXT NOT NULL,
  description TEXT NOT NULL,
  amount REAL NOT NULL,
  category TEXT,
  category_manual INTEGER NOT NULL DEFAULT 0,
  dedupe_hash TEXT NOT NULL UNIQUE,
  raw TEXT
);
CREATE INDEX IF NOT EXISTS idx_txn_account_date ON transactions(account, date);
CREATE INDEX IF NOT EXISTS idx_txn_date ON transactions(date);
CREATE INDEX IF NOT EXISTS idx_txn_category ON transactions(category);

CREATE TABLE IF NOT EXISTS category_rules (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  priority INTEGER NOT NULL DEFAULT 100,
  match_regex TEXT NOT NULL,
  category TEXT NOT NULL,
  created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS ingest_log (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  path TEXT NOT NULL,
  account TEXT NOT NULL,
  sha256 TEXT NOT NULL,
  row_count INTEGER NOT NULL,
  inserted_count INTEGER NOT NULL,
  ingested_at TEXT NOT NULL
);
`);

// ---------- CSV parsing ----------

function parseCSVLine(line) {
  const out = [];
  let cur = '';
  let inQuotes = false;
  for (let i = 0; i < line.length; i++) {
    const c = line[i];
    if (inQuotes) {
      if (c === '"') {
        if (line[i + 1] === '"') { cur += '"'; i++; }
        else inQuotes = false;
      } else cur += c;
    } else {
      if (c === '"') inQuotes = true;
      else if (c === ',') { out.push(cur); cur = ''; }
      else cur += c;
    }
  }
  out.push(cur);
  return out;
}

const DATE_FIELDS = ['date','transaction date','posted date','trans date','posting date','booking date','valuta','buchungstag','datum'];
const DESC_FIELDS = ['description','payee','merchant','memo','details','name','transaction','verwendungszweck','empfänger','counterparty','reference'];
const AMOUNT_FIELDS = ['amount','transaction amount','amt','value','debit','credit','inflow','outflow','betrag'];
const CATEGORY_FIELDS = ['category','type'];

function normalizeHeader(h) { return h.toLowerCase().trim(); }

function parseAmount(raw) {
  if (raw == null || raw === '') return null;
  let s = String(raw).trim();
  // Handle parentheses accounting convention for negatives, e.g. "(12.50)"
  let neg = false;
  if (s.startsWith('(') && s.endsWith(')')) { neg = true; s = s.slice(1, -1); }
  // Strip currency symbols
  s = s.replace(/[€$£¥₹]/g, '');
  // Remove spaces
  s = s.replace(/\s+/g, '');
  // Handle European decimal comma if that's the only separator
  if (!/\./.test(s) && /,/.test(s)) {
    // Likely European: 1.234,56 → 1234.56
    s = s.replace(/\./g, '').replace(',', '.');
  } else {
    // US format: strip thousands-separator commas
    s = s.replace(/,/g, '');
  }
  const n = parseFloat(s);
  if (isNaN(n)) return null;
  return neg ? -Math.abs(n) : n;
}

function parseDate(raw) {
  if (!raw) return null;
  const s = String(raw).trim();
  // ISO yyyy-mm-dd or yyyy/mm/dd
  let m = s.match(/^(\d{4})[-/](\d{1,2})[-/](\d{1,2})/);
  if (m) return `${m[1]}-${String(m[2]).padStart(2,'0')}-${String(m[3]).padStart(2,'0')}`;
  // mm/dd/yyyy or mm-dd-yyyy (US)
  m = s.match(/^(\d{1,2})[-/](\d{1,2})[-/](\d{4})/);
  if (m) return `${m[3]}-${String(m[1]).padStart(2,'0')}-${String(m[2]).padStart(2,'0')}`;
  // dd.mm.yyyy (EU)
  m = s.match(/^(\d{1,2})\.(\d{1,2})\.(\d{4})/);
  if (m) return `${m[3]}-${String(m[2]).padStart(2,'0')}-${String(m[1]).padStart(2,'0')}`;
  // yyyymmdd
  m = s.match(/^(\d{4})(\d{2})(\d{2})$/);
  if (m) return `${m[1]}-${m[2]}-${m[3]}`;
  return null;
}

function detectColumns(header) {
  const idx = {};
  const lower = header.map(normalizeHeader);
  idx.date = lower.findIndex(h => DATE_FIELDS.includes(h));
  idx.description = lower.findIndex(h => DESC_FIELDS.includes(h));
  idx.amount = lower.findIndex(h => AMOUNT_FIELDS.includes(h) && h !== 'debit' && h !== 'credit' && h !== 'inflow' && h !== 'outflow');
  idx.category = lower.findIndex(h => CATEGORY_FIELDS.includes(h));
  idx.debit = lower.findIndex(h => h === 'debit' || h === 'outflow' || h === 'withdrawal');
  idx.credit = lower.findIndex(h => h === 'credit' || h === 'inflow' || h === 'deposit');
  return idx;
}

async function ingestCSV(filePath, account) {
  const stat = await fsp.stat(filePath);
  const buf = await fsp.readFile(filePath);
  const sha = crypto.createHash('sha256').update(buf).digest('hex');

  // Ensure account exists
  db.prepare('INSERT OR IGNORE INTO accounts(name, created_at) VALUES (?, ?)')
    .run(account, new Date().toISOString());

  const rl = readline.createInterface({
    input: fs.createReadStream(filePath, { encoding: 'utf8' }),
    crlfDelay: Infinity,
  });

  let header = null;
  let idx = null;
  let rowCount = 0;
  let inserted = 0;
  const insertStmt = db.prepare(`INSERT OR IGNORE INTO transactions(account, date, description, amount, category, category_manual, dedupe_hash, raw) VALUES (?, ?, ?, ?, ?, 0, ?, ?)`);

  const rules = db.prepare('SELECT priority, match_regex, category FROM category_rules ORDER BY priority ASC').all();
  const compiledRules = rules.map(r => {
    try { return { re: new RegExp(r.match_regex, 'i'), category: r.category }; }
    catch { return null; }
  }).filter(Boolean);

  function categorize(description) {
    for (const r of compiledRules) if (r.re.test(description)) return r.category;
    return null;
  }

  const txn = db.transaction((batch) => {
    for (const row of batch) {
      const result = insertStmt.run(...row);
      if (result.changes > 0) inserted++;
    }
  });

  let batch = [];
  for await (const rawLine of rl) {
    const line = rawLine.trim();
    if (!line) continue;
    const cols = parseCSVLine(line);
    if (!header) {
      header = cols;
      idx = detectColumns(header);
      if (idx.date === -1) throw new Error('CSV: could not detect date column');
      if (idx.description === -1) throw new Error('CSV: could not detect description column');
      if (idx.amount === -1 && idx.debit === -1 && idx.credit === -1) {
        throw new Error('CSV: could not detect amount column (or debit/credit pair)');
      }
      continue;
    }
    rowCount++;
    const date = parseDate(cols[idx.date]);
    if (!date) continue;
    const desc = (cols[idx.description] || '').trim();
    if (!desc) continue;

    let amount;
    if (idx.amount !== -1) {
      amount = parseAmount(cols[idx.amount]);
    } else {
      const deb = idx.debit !== -1 ? parseAmount(cols[idx.debit]) : null;
      const cred = idx.credit !== -1 ? parseAmount(cols[idx.credit]) : null;
      amount = (cred || 0) - (deb || 0);
    }
    if (amount == null || isNaN(amount)) continue;

    const rawCat = idx.category !== -1 ? (cols[idx.category] || '').trim().toLowerCase() || null : null;
    const cat = categorize(desc) || rawCat;
    const hash = crypto.createHash('sha256').update(`${account}|${date}|${amount.toFixed(4)}|${desc}`).digest('hex');
    batch.push([account, date, desc, amount, cat, hash, line.slice(0, 500)]);
    if (batch.length >= 2000) { txn(batch); batch = []; }
  }
  if (batch.length) txn(batch);

  db.prepare('INSERT INTO ingest_log(path, account, sha256, row_count, inserted_count, ingested_at) VALUES (?, ?, ?, ?, ?, ?)')
    .run(filePath, account, sha, rowCount, inserted, new Date().toISOString());
  return { rowCount, inserted, duplicateSkipped: rowCount - inserted, bytes: stat.size };
}

// ---------- recurring detection ----------

function normalizeMerchant(desc) {
  return String(desc)
    .toLowerCase()
    .replace(/[^a-z0-9 ]+/g, ' ')
    .replace(/\d+/g, '')
    .replace(/\s+/g, ' ')
    .trim()
    .split(' ')
    .filter(w => w.length > 2)
    .slice(0, 4)
    .join(' ');
}

function detectRecurring() {
  const rows = db.prepare('SELECT id, date, description, amount FROM transactions WHERE amount < 0 ORDER BY date').all();
  const groups = new Map();
  for (const r of rows) {
    const key = `${normalizeMerchant(r.description)}|${Math.round(Math.abs(r.amount))}`;
    if (!groups.has(key)) groups.set(key, []);
    groups.get(key).push(r);
  }
  const candidates = [];
  for (const [key, xs] of groups.entries()) {
    if (xs.length < 3) continue;
    const sorted = xs.sort((a, b) => a.date.localeCompare(b.date));
    const deltas = [];
    for (let i = 1; i < sorted.length; i++) {
      const d = (new Date(sorted[i].date) - new Date(sorted[i - 1].date)) / 86400000;
      deltas.push(d);
    }
    if (!deltas.length) continue;
    const mean = deltas.reduce((a, b) => a + b, 0) / deltas.length;
    const variance = deltas.reduce((a, b) => a + (b - mean) ** 2, 0) / deltas.length;
    const stdev = Math.sqrt(variance);
    let cadence = 'irregular';
    if (mean >= 6 && mean <= 8) cadence = 'weekly';
    else if (mean >= 13 && mean <= 16) cadence = 'biweekly';
    else if (mean >= 27 && mean <= 33) cadence = 'monthly';
    else if (mean >= 58 && mean <= 65) cadence = 'bimonthly';
    else if (mean >= 88 && mean <= 95) cadence = 'quarterly';
    else if (mean >= 360 && mean <= 370) cadence = 'yearly';
    const regularity = mean > 0 ? Math.max(0, 1 - stdev / mean) : 0;
    if (cadence === 'irregular' && regularity < 0.6) continue;
    const avgAmount = sorted.reduce((s, x) => s + x.amount, 0) / sorted.length;
    candidates.push({
      merchant: sorted[0].description,
      normalized: key.split('|')[0],
      cadence,
      count: sorted.length,
      avg_amount: Math.round(avgAmount * 100) / 100,
      first_seen: sorted[0].date,
      last_seen: sorted[sorted.length - 1].date,
      mean_days_between: Math.round(mean * 10) / 10,
      regularity: Math.round(regularity * 100) / 100,
      confidence: Math.round((Math.min(1, sorted.length / 6) * 0.6 + regularity * 0.4) * 100) / 100,
    });
  }
  return candidates.sort((a, b) => b.confidence - a.confidence);
}

function detectForgottenSubscriptions() {
  const now = new Date();
  const recurring = detectRecurring();
  return recurring.filter(r => {
    if (!['monthly', 'quarterly', 'yearly'].includes(r.cadence)) return false;
    if (r.count < 6) return false;
    const last = new Date(r.last_seen);
    if ((now - last) / 86400000 > 60) return false; // last charge > 60d ago = probably canceled
    const categorized = db.prepare(`SELECT category_manual FROM transactions WHERE description = ? ORDER BY date DESC LIMIT 1`).get(r.merchant);
    return !categorized || categorized.category_manual === 0;
  });
}

// ---------- MCP server ----------

const server = new Server({ name: 'personal-finance-mcp', version: '1.0.0' }, { capabilities: { tools: {} } });

const TOOLS = [
  { name: 'fin_ingest_csv', description: 'Ingest a bank or credit-card CSV into the finance store.', inputSchema: { type: 'object', properties: { path: { type: 'string' }, account: { type: 'string' } }, required: ['path', 'account'] } },
  { name: 'fin_accounts_list', description: 'List all accounts with transaction counts.', inputSchema: { type: 'object', properties: {} } },
  { name: 'fin_transactions_recent', description: 'Last N transactions across all accounts.', inputSchema: { type: 'object', properties: { limit: { type: 'number', default: 50 } } } },
  { name: 'fin_delete_account', description: 'Delete an account and all its transactions.', inputSchema: { type: 'object', properties: { account: { type: 'string' } }, required: ['account'] } },
  { name: 'fin_category_rule_add', description: 'Add a categorization rule (case-insensitive regex match on description).', inputSchema: { type: 'object', properties: { match_regex: { type: 'string' }, category: { type: 'string' }, priority: { type: 'number', default: 100 } }, required: ['match_regex', 'category'] } },
  { name: 'fin_category_rules_list', description: 'List category rules in priority order.', inputSchema: { type: 'object', properties: {} } },
  { name: 'fin_recategorize', description: 'Re-apply all rules to existing transactions (preserves manual overrides).', inputSchema: { type: 'object', properties: {} } },
  { name: 'fin_category_override', description: 'Set the category for a specific transaction id; marked as manual and sticky.', inputSchema: { type: 'object', properties: { id: { type: 'number' }, category: { type: 'string' } }, required: ['id', 'category'] } },
  { name: 'fin_search', description: 'Search transactions by text, date range, amount range, account, category.', inputSchema: { type: 'object', properties: { q: { type: 'string' }, start: { type: 'string' }, end: { type: 'string' }, min_amount: { type: 'number' }, max_amount: { type: 'number' }, account: { type: 'string' }, category: { type: 'string' }, limit: { type: 'number', default: 100 } } } },
  { name: 'fin_monthly_summary', description: 'Income, expense, net, per-category breakdown for a given YYYY-MM.', inputSchema: { type: 'object', properties: { month: { type: 'string' } }, required: ['month'] } },
  { name: 'fin_category_trend', description: 'Month-over-month spend for a category.', inputSchema: { type: 'object', properties: { category: { type: 'string' }, months: { type: 'number', default: 12 } }, required: ['category'] } },
  { name: 'fin_merchant_top', description: 'Top merchants by spend in a date range.', inputSchema: { type: 'object', properties: { start: { type: 'string' }, end: { type: 'string' }, limit: { type: 'number', default: 20 }, category: { type: 'string' } } } },
  { name: 'fin_recurring_detect', description: 'Detect recurring charges with cadence and confidence.', inputSchema: { type: 'object', properties: {} } },
  { name: 'fin_subscriptions_forgotten', description: 'Recurring charges >= 6 months old that have never been explicitly categorized — "zombie" subscription candidates.', inputSchema: { type: 'object', properties: {} } },
];

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args } = req.params;
  try {
    switch (name) {
      case 'fin_ingest_csv': {
        const p = expandPath(args.path);
        const res = await ingestCSV(p, args.account);
        return { content: [{ type: 'text', text: `Ingested ${res.inserted}/${res.rowCount} transactions (${res.duplicateSkipped} duplicates skipped) into ${args.account} from ${p}` }] };
      }
      case 'fin_accounts_list': {
        const rows = db.prepare(`SELECT a.name, a.created_at, COUNT(t.id) AS txn_count, MIN(t.date) AS first_txn, MAX(t.date) AS last_txn, ROUND(SUM(t.amount), 2) AS net FROM accounts a LEFT JOIN transactions t ON t.account = a.name GROUP BY a.name`).all();
        return { content: [{ type: 'text', text: JSON.stringify(rows, null, 2) }] };
      }
      case 'fin_transactions_recent': {
        const limit = Math.min(1000, args.limit || 50);
        const rows = db.prepare(`SELECT id, account, date, description, amount, category FROM transactions ORDER BY date DESC, id DESC LIMIT ?`).all(limit);
        return { content: [{ type: 'text', text: JSON.stringify(rows, null, 2) }] };
      }
      case 'fin_delete_account': {
        const info = db.prepare('DELETE FROM accounts WHERE name = ?').run(args.account);
        return { content: [{ type: 'text', text: `Deleted account ${args.account}: ${info.changes} row removed (and associated transactions via cascade).` }] };
      }
      case 'fin_category_rule_add': {
        try { new RegExp(args.match_regex); } catch (e) { throw new Error(`invalid regex: ${e.message}`); }
        db.prepare('INSERT INTO category_rules(priority, match_regex, category, created_at) VALUES (?, ?, ?, ?)')
          .run(args.priority || 100, args.match_regex, args.category, new Date().toISOString());
        return { content: [{ type: 'text', text: `Rule added: /${args.match_regex}/i → ${args.category}` }] };
      }
      case 'fin_category_rules_list': {
        const rows = db.prepare('SELECT id, priority, match_regex, category, created_at FROM category_rules ORDER BY priority ASC, id ASC').all();
        return { content: [{ type: 'text', text: JSON.stringify(rows, null, 2) }] };
      }
      case 'fin_recategorize': {
        const rules = db.prepare('SELECT match_regex, category FROM category_rules ORDER BY priority ASC').all();
        const compiled = rules.map(r => ({ re: new RegExp(r.match_regex, 'i'), category: r.category }));
        const rows = db.prepare('SELECT id, description FROM transactions WHERE category_manual = 0').all();
        const upd = db.prepare('UPDATE transactions SET category = ? WHERE id = ?');
        let changed = 0;
        const txn = db.transaction(() => {
          for (const r of rows) {
            for (const c of compiled) {
              if (c.re.test(r.description)) { upd.run(c.category, r.id); changed++; break; }
            }
          }
        });
        txn();
        return { content: [{ type: 'text', text: `Recategorized ${changed} transactions via ${compiled.length} rules.` }] };
      }
      case 'fin_category_override': {
        db.prepare('UPDATE transactions SET category = ?, category_manual = 1 WHERE id = ?').run(args.category, args.id);
        return { content: [{ type: 'text', text: `Transaction ${args.id} → ${args.category} (manual)` }] };
      }
      case 'fin_search': {
        const parts = ['1=1'];
        const params = [];
        if (args.q) { parts.push('description LIKE ?'); params.push('%' + args.q + '%'); }
        if (args.start) { parts.push('date >= ?'); params.push(args.start); }
        if (args.end) { parts.push('date <= ?'); params.push(args.end); }
        if (args.min_amount != null) { parts.push('amount >= ?'); params.push(args.min_amount); }
        if (args.max_amount != null) { parts.push('amount <= ?'); params.push(args.max_amount); }
        if (args.account) { parts.push('account = ?'); params.push(args.account); }
        if (args.category) { parts.push('category = ?'); params.push(args.category); }
        const limit = Math.min(1000, args.limit || 100);
        const rows = db.prepare(`SELECT id, account, date, description, amount, category FROM transactions WHERE ${parts.join(' AND ')} ORDER BY date DESC LIMIT ?`).all(...params, limit);
        return { content: [{ type: 'text', text: JSON.stringify({ count: rows.length, results: rows }, null, 2) }] };
      }
      case 'fin_monthly_summary': {
        const month = args.month; // YYYY-MM
        if (!/^\d{4}-\d{2}$/.test(month)) throw new Error('month must be YYYY-MM');
        const income = db.prepare(`SELECT COALESCE(SUM(amount), 0) AS v FROM transactions WHERE substr(date, 1, 7) = ? AND amount > 0`).get(month).v;
        const expense = db.prepare(`SELECT COALESCE(SUM(amount), 0) AS v FROM transactions WHERE substr(date, 1, 7) = ? AND amount < 0`).get(month).v;
        const cats = db.prepare(`SELECT COALESCE(category, 'uncategorized') AS category, ROUND(SUM(amount), 2) AS total, COUNT(*) AS n FROM transactions WHERE substr(date, 1, 7) = ? AND amount < 0 GROUP BY category ORDER BY total ASC`).all(month);
        return { content: [{ type: 'text', text: JSON.stringify({ month, income: Math.round(income * 100) / 100, expense: Math.round(expense * 100) / 100, net: Math.round((income + expense) * 100) / 100, categories: cats }, null, 2) }] };
      }
      case 'fin_category_trend': {
        const months = Math.min(36, args.months || 12);
        const rows = db.prepare(`SELECT substr(date, 1, 7) AS month, ROUND(SUM(amount), 2) AS total FROM transactions WHERE category = ? AND amount < 0 GROUP BY month ORDER BY month DESC LIMIT ?`).all(args.category, months);
        return { content: [{ type: 'text', text: JSON.stringify(rows.reverse(), null, 2) }] };
      }
      case 'fin_merchant_top': {
        const limit = Math.min(200, args.limit || 20);
        const parts = ['amount < 0'];
        const params = [];
        if (args.start) { parts.push('date >= ?'); params.push(args.start); }
        if (args.end) { parts.push('date <= ?'); params.push(args.end); }
        if (args.category) { parts.push('category = ?'); params.push(args.category); }
        const rows = db.prepare(`SELECT description, ROUND(SUM(amount), 2) AS total, COUNT(*) AS n FROM transactions WHERE ${parts.join(' AND ')} GROUP BY description ORDER BY total ASC LIMIT ?`).all(...params, limit);
        return { content: [{ type: 'text', text: JSON.stringify(rows, null, 2) }] };
      }
      case 'fin_recurring_detect': {
        const res = detectRecurring();
        return { content: [{ type: 'text', text: JSON.stringify({ count: res.length, candidates: res }, null, 2) }] };
      }
      case 'fin_subscriptions_forgotten': {
        const res = detectForgottenSubscriptions();
        return { content: [{ type: 'text', text: JSON.stringify({ count: res.length, zombies: res }, null, 2) }] };
      }
      default:
        throw new Error(`unknown tool: ${name}`);
    }
  } catch (e) {
    return { isError: true, content: [{ type: 'text', text: `Error: ${e.message || String(e)}` }] };
  }
});

await server.connect(new StdioServerTransport());
