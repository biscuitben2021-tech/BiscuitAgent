#!/usr/bin/env node
// task-orchestrator-mcp: Durable task queue for agent workflows.
// NOT an executor — the agent itself executes tasks by calling back in.
// This server is a persistent ledger: schedule, track, retry, chain, fanout, cron.
// Storage: SQLite (WAL, synchronous=NORMAL, prepared statements) at ~/.task-orchestrator-mcp/tasks.db.
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import Database from "better-sqlite3";
import cronParser from "cron-parser";
import { randomUUID } from "node:crypto";
import { mkdirSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

// ---------- MCP helpers (match email-intelligence-mcp style) ----------
function argText(x) {
  return { type: "text", text: typeof x === "string" ? x : JSON.stringify(x, null, 2) };
}
function errText(msg) {
  return { isError: true, content: [argText(`ERROR: ${msg}`)] };
}

// ---------- Storage ----------
const DB_DIR = join(homedir(), ".task-orchestrator-mcp");
mkdirSync(DB_DIR, { recursive: true });
const DB_PATH = join(DB_DIR, "tasks.db");

const db = new Database(DB_PATH);
db.pragma("journal_mode = WAL");
db.pragma("synchronous = NORMAL");
db.pragma("foreign_keys = ON");

db.exec(`
  CREATE TABLE IF NOT EXISTS tasks (
    id TEXT PRIMARY KEY,
    parent_id TEXT,
    name TEXT NOT NULL,
    payload TEXT,
    status TEXT NOT NULL CHECK (status IN ('pending','running','completed','failed','cancelled','waiting')),
    priority INTEGER NOT NULL DEFAULT 0,
    attempts INTEGER NOT NULL DEFAULT 0,
    max_attempts INTEGER NOT NULL DEFAULT 3,
    not_before INTEGER,
    deadline INTEGER,
    retry_backoff_ms INTEGER NOT NULL DEFAULT 5000,
    retry_backoff_factor REAL NOT NULL DEFAULT 2.0,
    cron TEXT,
    depends_on TEXT,
    created_at INTEGER NOT NULL,
    started_at INTEGER,
    completed_at INTEGER,
    error TEXT,
    result TEXT,
    tags TEXT
  );
  CREATE INDEX IF NOT EXISTS idx_tasks_status ON tasks(status);
  CREATE INDEX IF NOT EXISTS idx_tasks_parent ON tasks(parent_id);
  CREATE INDEX IF NOT EXISTS idx_tasks_ready ON tasks(status, not_before, priority);
  CREATE INDEX IF NOT EXISTS idx_tasks_cron ON tasks(cron) WHERE cron IS NOT NULL;

  CREATE TABLE IF NOT EXISTS events (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    task_id TEXT NOT NULL,
    type TEXT NOT NULL,
    message TEXT,
    at INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_events_task ON events(task_id, at DESC);

  CREATE TABLE IF NOT EXISTS cron_ledger (
    cron_task_id TEXT NOT NULL,
    minute_bucket INTEGER NOT NULL,
    PRIMARY KEY (cron_task_id, minute_bucket)
  );
`);

// ---------- Prepared statements ----------
const stmt = {
  insertTask: db.prepare(`
    INSERT INTO tasks (id, parent_id, name, payload, status, priority, attempts, max_attempts,
      not_before, deadline, retry_backoff_ms, retry_backoff_factor, cron, depends_on, created_at, tags)
    VALUES (@id, @parent_id, @name, @payload, @status, @priority, @attempts, @max_attempts,
      @not_before, @deadline, @retry_backoff_ms, @retry_backoff_factor, @cron, @depends_on, @created_at, @tags)
  `),
  getTask: db.prepare(`SELECT * FROM tasks WHERE id = ?`),
  updateTask: db.prepare(`
    UPDATE tasks SET status=@status, attempts=@attempts, not_before=@not_before,
      started_at=@started_at, completed_at=@completed_at, error=@error, result=@result
    WHERE id=@id
  `),
  insertEvent: db.prepare(`INSERT INTO events (task_id, type, message, at) VALUES (?, ?, ?, ?)`),
  recentEvents: db.prepare(`SELECT * FROM events WHERE task_id = ? ORDER BY at DESC LIMIT ?`),
  pendingDeps: db.prepare(`SELECT id, status FROM tasks WHERE id IN (SELECT value FROM json_each(?))`),
  pendingDescendants: db.prepare(`
    WITH RECURSIVE descendants AS (
      SELECT id FROM tasks WHERE parent_id = ?
      UNION ALL
      SELECT t.id FROM tasks t JOIN descendants d ON t.parent_id = d.id
    )
    SELECT id FROM descendants
  `),
  cronTasks: db.prepare(`SELECT * FROM tasks WHERE cron IS NOT NULL AND status != 'cancelled'`),
  cronLedgerInsert: db.prepare(`INSERT OR IGNORE INTO cron_ledger (cron_task_id, minute_bucket) VALUES (?, ?)`),
  cronLedgerHit: db.prepare(`SELECT 1 FROM cron_ledger WHERE cron_task_id = ? AND minute_bucket = ?`),
  prune: db.prepare(`DELETE FROM tasks WHERE status = 'completed' AND completed_at < ?`),
  pruneEvents: db.prepare(`DELETE FROM events WHERE task_id NOT IN (SELECT id FROM tasks)`),
  statsByStatus: db.prepare(`SELECT status, COUNT(*) AS n FROM tasks GROUP BY status`),
  avgTimeInQueue: db.prepare(`
    SELECT AVG(started_at - created_at) AS avg_ms
    FROM tasks WHERE started_at IS NOT NULL
  `),
  failedLast24h: db.prepare(`SELECT COUNT(*) AS n FROM tasks WHERE status = 'failed' AND completed_at >= ?`),
  upcomingCronCount: db.prepare(`SELECT COUNT(*) AS n FROM tasks WHERE cron IS NOT NULL AND status = 'pending'`),
};

// ---------- Time + parsing helpers ----------
function now() {
  return Date.now();
}

function parseTime(v) {
  if (v == null) return null;
  if (typeof v === "number") return v;
  if (typeof v !== "string") throw new Error(`Invalid time value: ${JSON.stringify(v)}`);
  const trimmed = v.trim();
  if (/^\d+$/.test(trimmed)) return Number(trimmed);
  const d = new Date(trimmed);
  if (Number.isNaN(d.getTime())) throw new Error(`Cannot parse time: ${v}`);
  return d.getTime();
}

function jsonOrNull(v) {
  if (v == null) return null;
  try { return JSON.parse(v); } catch { return null; }
}

function stringifyPayload(p) {
  if (p == null) return null;
  if (typeof p === "string") return p;
  return JSON.stringify(p);
}

function normaliseTask(row) {
  if (!row) return null;
  return {
    ...row,
    depends_on: jsonOrNull(row.depends_on) ?? [],
    tags: jsonOrNull(row.tags) ?? [],
  };
}

function validateCron(expr) {
  if (!expr) return;
  try {
    cronParser.parseExpression(expr);
  } catch (e) {
    throw new Error(`Invalid cron expression "${expr}": ${e.message}`);
  }
}

// ---------- Cycle detection (DFS) ----------
// Candidate depends_on list is validated BEFORE insertion. Each referenced id
// must exist, and the hypothetical edge set (existing + new) must be acyclic.
function assertAcyclic(candidateId, dependsOn) {
  if (!Array.isArray(dependsOn) || dependsOn.length === 0) return;
  // Build reverse adjacency once: for each existing task, edges candidate -> dep.
  const allRows = db.prepare(`SELECT id, depends_on FROM tasks`).all();
  const edges = new Map(); // id -> Set<parentDepId>
  for (const r of allRows) {
    const deps = jsonOrNull(r.depends_on) ?? [];
    edges.set(r.id, new Set(deps));
  }
  // Ensure every referenced dependency actually exists.
  for (const dep of dependsOn) {
    if (!edges.has(dep)) throw new Error(`depends_on references missing task: ${dep}`);
  }
  // Add the hypothetical node.
  edges.set(candidateId, new Set(dependsOn));
  // DFS for a cycle reachable from candidateId.
  const colour = new Map(); // 0=unseen, 1=in-stack, 2=done
  function dfs(node) {
    const c = colour.get(node) ?? 0;
    if (c === 1) throw new Error(`Cycle detected involving ${node}`);
    if (c === 2) return;
    colour.set(node, 1);
    for (const next of edges.get(node) ?? []) dfs(next);
    colour.set(node, 2);
  }
  dfs(candidateId);
}

// ---------- Core state transitions ----------
// Wrapped in transactions so status + event row are atomic.
function emitEvent(task_id, type, message) {
  stmt.insertEvent.run(task_id, type, message ?? null, now());
}

function createTask(args) {
  const id = randomUUID();
  const nowMs = now();
  const notBefore = args.not_before != null ? parseTime(args.not_before) : null;
  const deadline = args.deadline != null ? parseTime(args.deadline) : null;
  if (args.cron) validateCron(args.cron);
  const dependsOn = Array.isArray(args.depends_on) ? args.depends_on : [];
  if (dependsOn.length) assertAcyclic(id, dependsOn);
  // A task with unmet dependencies or a cron schedule starts in 'waiting' /
  // 'pending' appropriately. Cron tasks stay as persistent cron templates
  // with status='waiting' and are expanded into concrete pending tasks by
  // task_cron_tick; they themselves never transition to running.
  let status = "pending";
  if (args.cron) status = "waiting";
  else if (dependsOn.length) {
    const depRows = stmt.pendingDeps.all(JSON.stringify(dependsOn));
    const allDone = depRows.length === dependsOn.length && depRows.every(r => r.status === "completed");
    if (!allDone) status = "waiting";
  }
  const row = {
    id,
    parent_id: args.parent_id ?? null,
    name: args.name,
    payload: stringifyPayload(args.payload),
    status,
    priority: Number.isFinite(args.priority) ? args.priority : 0,
    attempts: 0,
    max_attempts: Number.isFinite(args.max_attempts) ? args.max_attempts : 3,
    not_before: notBefore,
    deadline,
    retry_backoff_ms: Number.isFinite(args.retry_backoff_ms) ? args.retry_backoff_ms : 5000,
    retry_backoff_factor: Number.isFinite(args.retry_backoff_factor) ? args.retry_backoff_factor : 2.0,
    cron: args.cron ?? null,
    depends_on: JSON.stringify(dependsOn),
    created_at: nowMs,
    tags: JSON.stringify(Array.isArray(args.tags) ? args.tags : []),
  };
  const tx = db.transaction(() => {
    stmt.insertTask.run(row);
    emitEvent(id, "created", args.name);
  });
  tx();
  return id;
}

// Atomic claim: pick the next runnable task using the best-ready filter,
// flip it to 'running', bump attempts, set started_at. One transaction so
// two concurrent callers can never both claim the same row.
function claimNextReady(filter = {}) {
  let claimed = null;
  const tx = db.transaction(() => {
    const clauses = [
      "status = 'pending'",
      "(not_before IS NULL OR not_before <= @now)",
      "(cron IS NULL)", // cron templates are expanded into concrete pending tasks
    ];
    const params = { now: now() };
    if (filter.name_glob) {
      clauses.push("name LIKE @name_glob");
      params.name_glob = filter.name_glob.replace(/\*/g, "%");
    }
    if (filter.tag) {
      // json_each is expensive but tag filters are rare; OK for a queue.
      clauses.push("EXISTS (SELECT 1 FROM json_each(tags) WHERE value = @tag)");
      params.tag = filter.tag;
    }
    if (filter.parent_id) {
      clauses.push("parent_id = @parent_id");
      params.parent_id = filter.parent_id;
    }
    const candidates = db.prepare(`
      SELECT * FROM tasks
      WHERE ${clauses.join(" AND ")}
      ORDER BY priority DESC, created_at ASC
      LIMIT 50
    `).all(params);
    // Dependency check happens in-memory: a task whose depends_on list is all
    // completed is eligible. Tasks with unmet deps stay pending but skipped.
    for (const row of candidates) {
      const deps = jsonOrNull(row.depends_on) ?? [];
      if (deps.length) {
        const depRows = stmt.pendingDeps.all(JSON.stringify(deps));
        const allDone = depRows.length === deps.length && depRows.every(r => r.status === "completed");
        if (!allDone) continue;
      }
      // Deadline enforcement: if past deadline, auto-fail rather than run.
      if (row.deadline != null && row.deadline < now()) {
        db.prepare(`UPDATE tasks SET status='failed', error=?, completed_at=? WHERE id=?`)
          .run("deadline exceeded before start", now(), row.id);
        emitEvent(row.id, "failed", "deadline exceeded before start");
        continue;
      }
      db.prepare(`UPDATE tasks SET status='running', attempts=attempts+1, started_at=? WHERE id=?`)
        .run(now(), row.id);
      emitEvent(row.id, "started", `attempt ${row.attempts + 1}`);
      claimed = stmt.getTask.get(row.id);
      return;
    }
  });
  tx();
  return normaliseTask(claimed);
}

// When a task completes, any 'waiting' dependents whose dependencies are all
// completed flip to 'pending' and become visible to claimNextReady.
function advanceDependents(completedId) {
  const dependents = db.prepare(`
    SELECT id, depends_on FROM tasks
    WHERE status = 'waiting'
      AND depends_on LIKE '%' || ? || '%'
  `).all(completedId);
  for (const row of dependents) {
    const deps = jsonOrNull(row.depends_on) ?? [];
    if (!deps.includes(completedId)) continue; // LIKE false positive
    const depRows = stmt.pendingDeps.all(JSON.stringify(deps));
    const allDone = depRows.length === deps.length && depRows.every(r => r.status === "completed");
    if (allDone) {
      db.prepare(`UPDATE tasks SET status='pending' WHERE id=?`).run(row.id);
      emitEvent(row.id, "unblocked", `dep ${completedId} completed`);
    }
  }
}

function completeTask(id, result) {
  const tx = db.transaction(() => {
    const row = stmt.getTask.get(id);
    if (!row) throw new Error(`task ${id} not found`);
    if (row.status !== "running" && row.status !== "pending") {
      throw new Error(`cannot complete task in status=${row.status}`);
    }
    db.prepare(`UPDATE tasks SET status='completed', result=?, completed_at=? WHERE id=?`)
      .run(stringifyPayload(result), now(), id);
    emitEvent(id, "completed", null);
    advanceDependents(id);
  });
  tx();
}

function failTask(id, error) {
  let outcome = null;
  const tx = db.transaction(() => {
    const row = stmt.getTask.get(id);
    if (!row) throw new Error(`task ${id} not found`);
    if (row.status !== "running" && row.status !== "pending") {
      throw new Error(`cannot fail task in status=${row.status}`);
    }
    if (row.attempts < row.max_attempts) {
      // Exponential backoff: backoff_ms * factor^(attempts-1).
      // attempts was bumped at claim time, so attempts-1 = retries-so-far-1.
      const delay = Math.round(row.retry_backoff_ms * Math.pow(row.retry_backoff_factor, row.attempts - 1));
      const retryAt = now() + delay;
      db.prepare(`UPDATE tasks SET status='pending', not_before=?, error=? WHERE id=?`)
        .run(retryAt, String(error ?? ""), id);
      emitEvent(id, "retry_scheduled", `in ${delay}ms (attempt ${row.attempts}/${row.max_attempts})`);
      outcome = { rescheduled: true, retry_at: retryAt, attempts: row.attempts };
    } else {
      db.prepare(`UPDATE tasks SET status='failed', error=?, completed_at=? WHERE id=?`)
        .run(String(error ?? ""), now(), id);
      emitEvent(id, "failed", String(error ?? ""));
      outcome = { rescheduled: false, attempts: row.attempts };
    }
  });
  tx();
  return outcome;
}

function cancelRecursive(id) {
  let cancelled = 0;
  const tx = db.transaction(() => {
    const root = stmt.getTask.get(id);
    if (!root) throw new Error(`task ${id} not found`);
    const targets = [id, ...stmt.pendingDescendants.all(id).map(r => r.id)];
    const upd = db.prepare(`
      UPDATE tasks SET status='cancelled', completed_at=?
      WHERE id = ? AND status IN ('pending','waiting','running')
    `);
    for (const tid of targets) {
      const info = upd.run(now(), tid);
      if (info.changes) {
        emitEvent(tid, "cancelled", tid === id ? "explicit" : `cascade from ${id}`);
        cancelled += 1;
      }
    }
  });
  tx();
  return cancelled;
}

function retryTask(id) {
  const tx = db.transaction(() => {
    const row = stmt.getTask.get(id);
    if (!row) throw new Error(`task ${id} not found`);
    if (row.status !== "failed") throw new Error(`cannot retry task in status=${row.status}`);
    db.prepare(`
      UPDATE tasks SET status='pending', attempts=0, error=NULL, completed_at=NULL,
        started_at=NULL, not_before=NULL WHERE id=?
    `).run(id);
    emitEvent(id, "retry_forced", null);
  });
  tx();
}

// Cron expansion. Idempotent per minute: a cron task fires at most once per
// (cron_task_id, minute_bucket) pair, guarded by the cron_ledger unique key.
function cronTick() {
  const rows = stmt.cronTasks.all();
  const nowMs = now();
  const minuteBucket = Math.floor(nowMs / 60000);
  const expanded = [];
  const tx = db.transaction(() => {
    for (const row of rows) {
      let interval;
      try {
        interval = cronParser.parseExpression(row.cron, { currentDate: new Date(nowMs - 60000) });
      } catch {
        continue;
      }
      // Any cron fire whose due time falls at or before 'now' AND whose minute
      // bucket hasn't been processed yet gets expanded.
      let next;
      try { next = interval.next(); } catch { continue; }
      const fireAt = next.getTime();
      if (fireAt > nowMs) continue;
      const fireBucket = Math.floor(fireAt / 60000);
      if (stmt.cronLedgerHit.get(row.id, fireBucket)) continue;
      stmt.cronLedgerInsert.run(row.id, fireBucket);
      // Spawn a concrete pending child copy of this template.
      const childId = randomUUID();
      const child = {
        id: childId,
        parent_id: row.id,
        name: row.name,
        payload: row.payload,
        status: "pending",
        priority: row.priority,
        attempts: 0,
        max_attempts: row.max_attempts,
        not_before: fireAt,
        deadline: null,
        retry_backoff_ms: row.retry_backoff_ms,
        retry_backoff_factor: row.retry_backoff_factor,
        cron: null, // child is a concrete run, not a template
        depends_on: JSON.stringify([]),
        created_at: nowMs,
        tags: row.tags ?? JSON.stringify([]),
      };
      stmt.insertTask.run(child);
      emitEvent(childId, "cron_expanded", `from ${row.id} bucket=${fireBucket}`);
      expanded.push({ parent_cron_task_id: row.id, task_id: childId, fire_at: fireAt });
    }
  });
  tx();
  return expanded;
}

// ---------- Wait / long-poll ----------
// Cooperative long-poll. Sleeps in short slices so the process can be cancelled
// cleanly and so callers with tight timeouts (< poll interval) get a fresh
// result immediately.
async function waitForReady(filter, timeoutMs, pollMs) {
  const deadline = Date.now() + timeoutMs;
  // First attempt without waiting.
  const first = claimNextReady(filter);
  if (first) return first;
  while (Date.now() < deadline) {
    const remaining = deadline - Date.now();
    const slice = Math.min(pollMs, remaining);
    if (slice <= 0) break;
    await new Promise(r => setTimeout(r, slice));
    const hit = claimNextReady(filter);
    if (hit) return hit;
  }
  return null;
}

// ---------- Tool catalog ----------
const TOOLS = [
  {
    name: "task_create",
    description: "Create a new task. Returns { task_id, status }. If cron is set, task is stored as a persistent template (status=waiting) and expanded into concrete runs by task_cron_tick. If depends_on is set, status starts as 'waiting' until all dependencies complete. Rejects if depends_on would introduce a cycle.",
    inputSchema: {
      type: "object",
      required: ["name"],
      properties: {
        name: { type: "string", description: "Task name (human-readable handle)" },
        payload: { description: "Arbitrary data — string or JSON-serialisable object" },
        parent_id: { type: "string" },
        priority: { type: "number", default: 0 },
        max_attempts: { type: "number", default: 3 },
        not_before: { description: "ISO 8601 string or unix ms" },
        deadline: { description: "ISO 8601 string or unix ms. Past-deadline tasks auto-fail at claim time." },
        retry_backoff_ms: { type: "number", default: 5000 },
        retry_backoff_factor: { type: "number", default: 2.0 },
        cron: { type: "string", description: "Standard cron expression (5 or 6 field). Validated on create." },
        depends_on: { type: "array", items: { type: "string" }, description: "Task IDs this task waits on. Acyclic." },
        tags: { type: "array", items: { type: "string" } },
      },
    },
  },
  {
    name: "task_get",
    description: "Fetch a task record plus its most recent N events (default 20).",
    inputSchema: {
      type: "object",
      required: ["task_id"],
      properties: {
        task_id: { type: "string" },
        events_limit: { type: "number", default: 20 },
      },
    },
  },
  {
    name: "task_list",
    description: "List tasks with optional filters. Paginated via limit+offset. Filter by status, tag, parent_id, name_glob (SQL LIKE with * wildcards).",
    inputSchema: {
      type: "object",
      properties: {
        status: { type: "string", enum: ["pending", "running", "completed", "failed", "cancelled", "waiting"] },
        tag: { type: "string" },
        parent_id: { type: "string" },
        name_glob: { type: "string" },
        limit: { type: "number", default: 50 },
        offset: { type: "number", default: 0 },
      },
    },
  },
  {
    name: "task_next_ready",
    description: "CORE API. Atomically select and return the next runnable task: status=pending, not_before <= now, all depends_on completed, highest priority first, then oldest. Marks the row running, bumps attempts, stamps started_at. Returns null if nothing is runnable. Optional filters match task_list.",
    inputSchema: {
      type: "object",
      properties: {
        tag: { type: "string" },
        parent_id: { type: "string" },
        name_glob: { type: "string" },
      },
    },
  },
  {
    name: "task_complete",
    description: "Mark a running or pending task as completed and record its result. Unblocks any dependents whose deps are now all satisfied.",
    inputSchema: {
      type: "object",
      required: ["task_id"],
      properties: {
        task_id: { type: "string" },
        result: { description: "Arbitrary JSON-serialisable result (or string)" },
      },
    },
  },
  {
    name: "task_fail",
    description: "Mark a running task as failed. If attempts < max_attempts, reschedules with exponential backoff (retry_backoff_ms * factor^(attempts-1)) and sets status=pending. Otherwise permanently failed.",
    inputSchema: {
      type: "object",
      required: ["task_id", "error"],
      properties: {
        task_id: { type: "string" },
        error: { type: "string" },
      },
    },
  },
  {
    name: "task_cancel",
    description: "Cancel a task plus all its pending descendants (parent_id chain). Returns count of tasks actually flipped to cancelled. Already-completed or already-cancelled tasks are left alone.",
    inputSchema: {
      type: "object",
      required: ["task_id"],
      properties: { task_id: { type: "string" } },
    },
  },
  {
    name: "task_retry",
    description: "Force-retry a failed task. Resets attempts=0, error=null, status=pending.",
    inputSchema: {
      type: "object",
      required: ["task_id"],
      properties: { task_id: { type: "string" } },
    },
  },
  {
    name: "task_wait",
    description: "Long-poll for the next runnable task. Sleeps up to timeout_ms (default 30000) in poll_interval_ms slices (default 500). Returns the claimed task (same semantics as task_next_ready) or null on timeout.",
    inputSchema: {
      type: "object",
      properties: {
        tag: { type: "string" },
        parent_id: { type: "string" },
        name_glob: { type: "string" },
        timeout_ms: { type: "number", default: 30000 },
        poll_interval_ms: { type: "number", default: 500 },
      },
    },
  },
  {
    name: "task_chain",
    description: "Create a sequence of tasks where each depends on the previous. Returns the array of created task_ids in order. First task is immediately runnable; rest are 'waiting' until predecessors complete.",
    inputSchema: {
      type: "object",
      required: ["steps"],
      properties: {
        steps: {
          type: "array",
          items: {
            type: "object",
            required: ["name"],
            properties: {
              name: { type: "string" },
              payload: {},
              priority: { type: "number" },
              max_attempts: { type: "number" },
              tags: { type: "array", items: { type: "string" } },
            },
          },
        },
        tags: { type: "array", items: { type: "string" }, description: "Common tags added to every step" },
      },
    },
  },
  {
    name: "task_fanout",
    description: "Create N parallel tasks (all immediately runnable) plus one joiner task that depends on all of them. Joiner fires only when every fanout task completes. Returns { fanout_ids, joiner_id }.",
    inputSchema: {
      type: "object",
      required: ["tasks", "joiner"],
      properties: {
        tasks: {
          type: "array",
          items: {
            type: "object",
            required: ["name"],
            properties: {
              name: { type: "string" },
              payload: {},
              priority: { type: "number" },
              tags: { type: "array", items: { type: "string" } },
            },
          },
        },
        joiner: {
          type: "object",
          required: ["name"],
          properties: {
            name: { type: "string" },
            payload: {},
            priority: { type: "number" },
            tags: { type: "array", items: { type: "string" } },
          },
        },
      },
    },
  },
  {
    name: "task_events",
    description: "Return recent state-transition events for a task. Each event has { type, message, at }.",
    inputSchema: {
      type: "object",
      required: ["task_id"],
      properties: {
        task_id: { type: "string" },
        limit: { type: "number", default: 100 },
      },
    },
  },
  {
    name: "task_stats",
    description: "Queue health: counts by status, average time-in-queue (ms between created and started), failed-last-24h, upcoming-cron count.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "task_prune",
    description: "Delete completed tasks older than older_than_days (default 7). Also prunes orphan events. Returns counts.",
    inputSchema: {
      type: "object",
      properties: { older_than_days: { type: "number", default: 7 } },
    },
  },
  {
    name: "task_cron_tick",
    description: "Expand due cron templates into concrete pending tasks. Idempotent per minute boundary via the cron_ledger guard — calling every 30s is safe. Returns the list of newly-created task_ids.",
    inputSchema: { type: "object", properties: {} },
  },
];

// ---------- MCP server ----------
const server = new Server(
  { name: "task-orchestrator-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } }
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args = {} } = req.params;
  try {
    switch (name) {
      case "task_create": {
        if (!args.name) return errText("name is required");
        const id = createTask(args);
        const row = normaliseTask(stmt.getTask.get(id));
        return { content: [argText({ task_id: id, status: row.status })] };
      }
      case "task_get": {
        const row = normaliseTask(stmt.getTask.get(args.task_id));
        if (!row) return errText(`task not found: ${args.task_id}`);
        const events = stmt.recentEvents.all(args.task_id, args.events_limit ?? 20);
        return { content: [argText({ task: row, events })] };
      }
      case "task_list": {
        const clauses = [];
        const params = {};
        if (args.status) { clauses.push("status = @status"); params.status = args.status; }
        if (args.parent_id) { clauses.push("parent_id = @parent_id"); params.parent_id = args.parent_id; }
        if (args.name_glob) {
          clauses.push("name LIKE @name_glob");
          params.name_glob = args.name_glob.replace(/\*/g, "%");
        }
        if (args.tag) {
          clauses.push("EXISTS (SELECT 1 FROM json_each(tags) WHERE value = @tag)");
          params.tag = args.tag;
        }
        const where = clauses.length ? `WHERE ${clauses.join(" AND ")}` : "";
        const limit = Math.max(1, Math.min(args.limit ?? 50, 500));
        const offset = Math.max(0, args.offset ?? 0);
        const rows = db.prepare(`
          SELECT * FROM tasks ${where}
          ORDER BY created_at DESC
          LIMIT @limit OFFSET @offset
        `).all({ ...params, limit, offset });
        const total = db.prepare(`SELECT COUNT(*) AS n FROM tasks ${where}`).get(params).n;
        return { content: [argText({ total, limit, offset, tasks: rows.map(normaliseTask) })] };
      }
      case "task_next_ready": {
        const claimed = claimNextReady(args);
        return { content: [argText({ task: claimed })] };
      }
      case "task_complete": {
        if (!args.task_id) return errText("task_id is required");
        completeTask(args.task_id, args.result);
        return { content: [argText({ ok: true, task_id: args.task_id })] };
      }
      case "task_fail": {
        if (!args.task_id) return errText("task_id is required");
        const outcome = failTask(args.task_id, args.error);
        return { content: [argText({ ok: true, task_id: args.task_id, ...outcome })] };
      }
      case "task_cancel": {
        if (!args.task_id) return errText("task_id is required");
        const n = cancelRecursive(args.task_id);
        return { content: [argText({ ok: true, cancelled: n })] };
      }
      case "task_retry": {
        if (!args.task_id) return errText("task_id is required");
        retryTask(args.task_id);
        return { content: [argText({ ok: true, task_id: args.task_id })] };
      }
      case "task_wait": {
        const timeout = Math.max(0, Math.min(args.timeout_ms ?? 30000, 600000));
        const poll = Math.max(50, Math.min(args.poll_interval_ms ?? 500, 10000));
        const filter = { tag: args.tag, parent_id: args.parent_id, name_glob: args.name_glob };
        const task = await waitForReady(filter, timeout, poll);
        return { content: [argText({ task, timed_out: task == null })] };
      }
      case "task_chain": {
        if (!Array.isArray(args.steps) || args.steps.length === 0) return errText("steps must be a non-empty array");
        const ids = [];
        const commonTags = Array.isArray(args.tags) ? args.tags : [];
        for (let i = 0; i < args.steps.length; i++) {
          const step = args.steps[i];
          if (!step?.name) return errText(`step[${i}].name is required`);
          const id = createTask({
            name: step.name,
            payload: step.payload,
            priority: step.priority,
            max_attempts: step.max_attempts,
            tags: [...(step.tags ?? []), ...commonTags],
            depends_on: ids.length ? [ids[ids.length - 1]] : [],
          });
          ids.push(id);
        }
        return { content: [argText({ task_ids: ids })] };
      }
      case "task_fanout": {
        if (!Array.isArray(args.tasks) || args.tasks.length === 0) return errText("tasks must be a non-empty array");
        if (!args.joiner?.name) return errText("joiner.name is required");
        const fanoutIds = [];
        for (let i = 0; i < args.tasks.length; i++) {
          const t = args.tasks[i];
          if (!t?.name) return errText(`tasks[${i}].name is required`);
          fanoutIds.push(createTask({
            name: t.name,
            payload: t.payload,
            priority: t.priority,
            tags: t.tags,
          }));
        }
        const joinerId = createTask({
          name: args.joiner.name,
          payload: args.joiner.payload,
          priority: args.joiner.priority,
          tags: args.joiner.tags,
          depends_on: fanoutIds,
        });
        return { content: [argText({ fanout_ids: fanoutIds, joiner_id: joinerId })] };
      }
      case "task_events": {
        if (!args.task_id) return errText("task_id is required");
        const events = stmt.recentEvents.all(args.task_id, args.limit ?? 100);
        return { content: [argText({ events })] };
      }
      case "task_stats": {
        const byStatus = Object.fromEntries(stmt.statsByStatus.all().map(r => [r.status, r.n]));
        const avgMs = stmt.avgTimeInQueue.get()?.avg_ms ?? null;
        const since24h = now() - 86400000;
        const failed24 = stmt.failedLast24h.get(since24h).n;
        const upcomingCron = stmt.upcomingCronCount.get().n;
        return { content: [argText({
          by_status: byStatus,
          avg_time_in_queue_ms: avgMs,
          failed_last_24h: failed24,
          upcoming_cron: upcomingCron,
        })] };
      }
      case "task_prune": {
        const days = Math.max(0, args.older_than_days ?? 7);
        const cutoff = now() - days * 86400000;
        const tx = db.transaction(() => {
          const info = stmt.prune.run(cutoff);
          const evInfo = stmt.pruneEvents.run();
          return { tasks_deleted: info.changes, events_deleted: evInfo.changes };
        });
        const result = tx();
        return { content: [argText(result)] };
      }
      case "task_cron_tick": {
        const expanded = cronTick();
        return { content: [argText({ expanded })] };
      }
      default: return errText(`Unknown tool: ${name}`);
    }
  } catch (err) {
    return errText(err?.message ?? String(err));
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
