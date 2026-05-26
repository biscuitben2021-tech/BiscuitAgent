#!/usr/bin/env node
// todo-gtd-mcp — Durable GTD-style task management MCP server.
//
// SQLite-backed. Inbox, next actions, projects, contexts, energy levels,
// weekly review, FTS5 full-text search, natural-language date parsing,
// dated snapshots, and Taskpaper/todo.txt/JSON import-export.
//
// Storage: ~/.todo-gtd-mcp/todo.db (WAL + FTS5, mode 0600)
// Snapshots: ~/.todo-gtd-mcp/snapshots/YYYY-MM-DD.db
//
// Every tool returns { content:[{type:"text", text:JSON.stringify(...)}] }
// or { content:[...], isError:true } on failure.

import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";

import os from "node:os";
import path from "node:path";
import fs from "node:fs";

// --------------------------------------------------------------------------
// Response helpers
// --------------------------------------------------------------------------

function argText(x) {
  return { type: "text", text: typeof x === "string" ? x : JSON.stringify(x, null, 2) };
}

function ok(payload) {
  return { content: [argText(payload)] };
}

function errText(msg) {
  return { isError: true, content: [argText({ error: String(msg) })] };
}

// --------------------------------------------------------------------------
// Dynamic SQLite loader with install hint
// --------------------------------------------------------------------------

let _sqlite = null;

async function loadSqlite() {
  if (_sqlite) return _sqlite;
  try {
    const mod = await import("better-sqlite3");
    _sqlite = mod.default || mod;
    return _sqlite;
  } catch (e) {
    throw new Error(
      "better-sqlite3 is not installed. Run `npm install` in the todo-gtd-mcp directory " +
        "(needs Node >= 18 and a working C++ toolchain).",
    );
  }
}

// --------------------------------------------------------------------------
// Filesystem helpers (0600 / umask-safe writes)
// --------------------------------------------------------------------------

const STATE_DIR = path.join(os.homedir(), ".todo-gtd-mcp");
const DB_PATH = path.join(STATE_DIR, "todo.db");
const SNAP_DIR = path.join(STATE_DIR, "snapshots");

function withUmask0077(fn) {
  const prev = process.umask(0o077);
  try {
    return fn();
  } finally {
    process.umask(prev);
  }
}

function ensureDirs() {
  withUmask0077(() => {
    if (!fs.existsSync(STATE_DIR)) fs.mkdirSync(STATE_DIR, { recursive: true, mode: 0o700 });
    if (!fs.existsSync(SNAP_DIR)) fs.mkdirSync(SNAP_DIR, { recursive: true, mode: 0o700 });
  });
}

function chmod0600(p) {
  try {
    fs.chmodSync(p, 0o600);
  } catch {
    /* best effort */
  }
}

// --------------------------------------------------------------------------
// Database init
// --------------------------------------------------------------------------

let _db = null;

async function getDB() {
  if (_db) return _db;
  ensureDirs();
  const Database = await loadSqlite();
  let db;
  withUmask0077(() => {
    db = new Database(DB_PATH);
  });
  chmod0600(DB_PATH);
  db.pragma("journal_mode = WAL");
  db.pragma("foreign_keys = ON");
  db.pragma("synchronous = NORMAL");

  db.exec(`
    CREATE TABLE IF NOT EXISTS contexts (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      name TEXT UNIQUE NOT NULL,
      created_at TEXT NOT NULL
    );

    CREATE TABLE IF NOT EXISTS projects (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      name TEXT UNIQUE NOT NULL,
      notes TEXT,
      status TEXT NOT NULL DEFAULT 'active',  -- active | on_hold | completed | abandoned
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      completed_at TEXT
    );

    CREATE TABLE IF NOT EXISTS tasks (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      title TEXT NOT NULL,
      notes TEXT,
      status TEXT NOT NULL DEFAULT 'inbox',   -- inbox | next | scheduled | waiting | someday | done | cancelled
      project_id INTEGER,
      context TEXT,
      energy TEXT DEFAULT 'medium',           -- low | medium | high
      estimated_minutes INTEGER,
      priority INTEGER DEFAULT 0,             -- 0..3 (A/B/C/D in todo.txt terms)
      due_date TEXT,                          -- YYYY-MM-DD
      defer_until TEXT,                       -- YYYY-MM-DD
      waiting_on TEXT,
      waiting_since TEXT,
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      completed_at TEXT,
      deleted_at TEXT,
      FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE SET NULL
    );

    CREATE INDEX IF NOT EXISTS idx_tasks_status ON tasks(status) WHERE deleted_at IS NULL;
    CREATE INDEX IF NOT EXISTS idx_tasks_due ON tasks(due_date) WHERE deleted_at IS NULL;
    CREATE INDEX IF NOT EXISTS idx_tasks_project ON tasks(project_id) WHERE deleted_at IS NULL;
    CREATE INDEX IF NOT EXISTS idx_tasks_context ON tasks(context) WHERE deleted_at IS NULL;

    CREATE TABLE IF NOT EXISTS tags (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      name TEXT UNIQUE NOT NULL
    );

    CREATE TABLE IF NOT EXISTS task_tags (
      task_id INTEGER NOT NULL,
      tag_id INTEGER NOT NULL,
      PRIMARY KEY (task_id, tag_id),
      FOREIGN KEY (task_id) REFERENCES tasks(id) ON DELETE CASCADE,
      FOREIGN KEY (tag_id) REFERENCES tags(id) ON DELETE CASCADE
    );

    CREATE VIRTUAL TABLE IF NOT EXISTS tasks_fts USING fts5(
      title, notes, project, tags, context,
      content='', tokenize='porter unicode61'
    );
  `);

  // Seed default contexts if empty.
  const ctxCount = db.prepare("SELECT COUNT(*) AS c FROM contexts").get().c;
  if (ctxCount === 0) {
    const now = new Date().toISOString();
    const ins = db.prepare("INSERT INTO contexts (name, created_at) VALUES (?,?)");
    const defaults = ["@home", "@office", "@phone", "@computer", "@errands", "@anywhere"];
    const tx = db.transaction((names) => {
      for (const n of names) ins.run(n, now);
    });
    tx(defaults);
  }

  _db = db;

  // Purge soft-deleted rows older than 30 days on startup.
  const cutoff = new Date(Date.now() - 30 * 86400 * 1000).toISOString();
  db.prepare("DELETE FROM tasks WHERE deleted_at IS NOT NULL AND deleted_at < ?").run(cutoff);

  return db;
}

// --------------------------------------------------------------------------
// Natural-language date parser (no chrono dep)
// --------------------------------------------------------------------------

const WEEKDAYS = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"];
const WEEKDAY_SHORT = { sun: 0, mon: 1, tue: 2, tues: 2, wed: 3, thu: 4, thur: 4, thurs: 4, fri: 5, sat: 6 };

function ymd(d) {
  const y = d.getFullYear();
  const m = String(d.getMonth() + 1).padStart(2, "0");
  const da = String(d.getDate()).padStart(2, "0");
  return `${y}-${m}-${da}`;
}

function addDays(d, n) {
  const c = new Date(d);
  c.setDate(c.getDate() + n);
  return c;
}

/**
 * Parse a date string. Accepts ISO (YYYY-MM-DD), "today", "tomorrow",
 * "yesterday", weekday names with optional "next ", "in N days", "N days".
 * Returns a YYYY-MM-DD string, or throws on unrecognized input.
 */
export function parseDate(input, nowMs = Date.now()) {
  if (!input || typeof input !== "string") throw new Error("date must be a string");
  const s = input.trim().toLowerCase();
  const now = new Date(nowMs);

  // ISO form
  if (/^\d{4}-\d{2}-\d{2}$/.test(s)) {
    const probe = new Date(s + "T00:00:00");
    if (!isNaN(probe.getTime())) return s;
    throw new Error(`invalid ISO date: ${input}`);
  }

  if (s === "today") return ymd(now);
  if (s === "tomorrow" || s === "tmrw" || s === "tmw") return ymd(addDays(now, 1));
  if (s === "yesterday") return ymd(addDays(now, -1));

  // "in N days", "in N day", "in N week(s)", "in N month(s)"
  let m = s.match(/^in\s+(\d+)\s+(day|days|week|weeks|month|months)$/);
  if (m) {
    const n = parseInt(m[1], 10);
    const unit = m[2];
    if (unit.startsWith("day")) return ymd(addDays(now, n));
    if (unit.startsWith("week")) return ymd(addDays(now, n * 7));
    if (unit.startsWith("month")) {
      const c = new Date(now);
      c.setMonth(c.getMonth() + n);
      return ymd(c);
    }
  }

  // "N days"
  m = s.match(/^(\d+)\s+(day|days|week|weeks)$/);
  if (m) {
    const n = parseInt(m[1], 10);
    if (m[2].startsWith("day")) return ymd(addDays(now, n));
    return ymd(addDays(now, n * 7));
  }

  // Weekday with optional "next" / "this"
  m = s.match(/^(?:(next|this)\s+)?([a-z]+)$/);
  if (m) {
    const prefix = m[1];
    const dayWord = m[2];
    const idx = WEEKDAYS.indexOf(dayWord);
    const shortIdx = idx !== -1 ? idx : WEEKDAY_SHORT[dayWord];
    if (shortIdx !== undefined && shortIdx >= 0 && shortIdx <= 6) {
      const today = now.getDay();
      let delta = (shortIdx - today + 7) % 7;
      if (delta === 0) delta = 7; // "monday" when today is monday -> next monday
      if (prefix === "next" && delta <= 7) {
        // "next monday" usually means the monday of next week, not tomorrow if today is sunday.
        // If delta already >= 1, keep; if prefix is explicit "next" we always ensure at least 7 ahead only when delta < 7.
        if (delta < 7) delta += 0; // keep as-is; "next" accepted as synonym
      }
      return ymd(addDays(now, delta));
    }
  }

  // US-style MM/DD or MM/DD/YYYY
  m = s.match(/^(\d{1,2})\/(\d{1,2})(?:\/(\d{2,4}))?$/);
  if (m) {
    const mo = parseInt(m[1], 10);
    const da = parseInt(m[2], 10);
    let y = m[3] ? parseInt(m[3], 10) : now.getFullYear();
    if (y < 100) y += 2000;
    const probe = new Date(y, mo - 1, da);
    if (probe.getFullYear() === y && probe.getMonth() === mo - 1 && probe.getDate() === da) {
      return ymd(probe);
    }
  }

  throw new Error(`unrecognized date: ${input}`);
}

// --------------------------------------------------------------------------
// Core CRUD helpers
// --------------------------------------------------------------------------

function nowISO() {
  return new Date().toISOString();
}

async function ensureProject(name) {
  const db = await getDB();
  if (!name) return null;
  const row = db.prepare("SELECT id FROM projects WHERE name = ?").get(name);
  if (row) return row.id;
  const now = nowISO();
  const info = db
    .prepare("INSERT INTO projects (name, status, created_at, updated_at) VALUES (?, 'active', ?, ?)")
    .run(name, now, now);
  return info.lastInsertRowid;
}

async function ensureTag(name) {
  const db = await getDB();
  if (!name) return null;
  const clean = String(name).trim().replace(/^#/, "");
  if (!clean) return null;
  const row = db.prepare("SELECT id FROM tags WHERE name = ?").get(clean);
  if (row) return row.id;
  const info = db.prepare("INSERT INTO tags (name) VALUES (?)").run(clean);
  return info.lastInsertRowid;
}

async function ensureContext(name) {
  const db = await getDB();
  if (!name) return null;
  const clean = String(name).trim();
  if (!clean) return null;
  const withAt = clean.startsWith("@") ? clean : "@" + clean;
  const row = db.prepare("SELECT name FROM contexts WHERE name = ?").get(withAt);
  if (row) return row.name;
  db.prepare("INSERT INTO contexts (name, created_at) VALUES (?, ?)").run(withAt, nowISO());
  return withAt;
}

async function setTags(taskId, tagList) {
  const db = await getDB();
  db.prepare("DELETE FROM task_tags WHERE task_id = ?").run(taskId);
  if (!Array.isArray(tagList)) return;
  for (const t of tagList) {
    const tid = await ensureTag(t);
    if (tid) {
      db.prepare("INSERT OR IGNORE INTO task_tags (task_id, tag_id) VALUES (?, ?)").run(taskId, tid);
    }
  }
}

async function taskTagsList(taskId) {
  const db = await getDB();
  const rows = db
    .prepare(
      "SELECT t.name FROM tags t JOIN task_tags tt ON tt.tag_id = t.id WHERE tt.task_id = ? ORDER BY t.name",
    )
    .all(taskId);
  return rows.map((r) => r.name);
}

async function hydrateTask(row) {
  if (!row) return null;
  const db = await getDB();
  const tags = await taskTagsList(row.id);
  let projectName = null;
  if (row.project_id) {
    const p = db.prepare("SELECT name FROM projects WHERE id = ?").get(row.project_id);
    projectName = p ? p.name : null;
  }
  return { ...row, tags, project: projectName };
}

async function rebuildFTS(taskId) {
  const db = await getDB();
  const row = db.prepare("SELECT * FROM tasks WHERE id = ?").get(taskId);
  if (!row) return;
  const tags = await taskTagsList(taskId);
  let projectName = "";
  if (row.project_id) {
    const p = db.prepare("SELECT name FROM projects WHERE id = ?").get(row.project_id);
    projectName = p ? p.name : "";
  }
  db.prepare("DELETE FROM tasks_fts WHERE rowid = ?").run(taskId);
  if (row.deleted_at) return; // don't index deleted rows
  db.prepare(
    "INSERT INTO tasks_fts (rowid, title, notes, project, tags, context) VALUES (?,?,?,?,?,?)",
  ).run(taskId, row.title || "", row.notes || "", projectName, tags.join(" "), row.context || "");
}

// --------------------------------------------------------------------------
// Tools
// --------------------------------------------------------------------------

const TOOLS = [
  {
    name: "todo_add",
    description:
      "Add a task. Accepts natural-language dates (today, tomorrow, next tuesday, in 3 days, 2026-05-01). " +
      "Tags, contexts, projects, energy levels, and estimated minutes are all supported.",
    inputSchema: {
      type: "object",
      properties: {
        title: { type: "string" },
        notes: { type: "string" },
        project: { type: "string", description: "Project name; created if absent." },
        context: { type: "string", description: "Context like @home or @phone; @ prefix optional." },
        energy: { type: "string", enum: ["low", "medium", "high"] },
        estimated_minutes: { type: "integer", minimum: 1 },
        priority: { type: "integer", minimum: 0, maximum: 3 },
        due_date: { type: "string", description: "Natural date or YYYY-MM-DD" },
        defer_until: { type: "string", description: "Natural date or YYYY-MM-DD; task hidden until then." },
        tags: { type: "array", items: { type: "string" } },
        status: {
          type: "string",
          enum: ["inbox", "next", "scheduled", "waiting", "someday"],
          default: "next",
        },
      },
      required: ["title"],
    },
  },
  {
    name: "todo_inbox_add",
    description:
      "Capture-only inbox entry. No context, project, or date — just a title and optional notes. " +
      "Use when the user is brainstorming; clarify later with todo_process_inbox.",
    inputSchema: {
      type: "object",
      properties: {
        title: { type: "string" },
        notes: { type: "string" },
      },
      required: ["title"],
    },
  },
  {
    name: "todo_process_inbox",
    description: "List all inbox items awaiting clarification, with processing hints.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "todo_list",
    description: "List tasks with filters.",
    inputSchema: {
      type: "object",
      properties: {
        status: { type: "string" },
        context: { type: "string" },
        project: { type: "string" },
        tag: { type: "string" },
        due_before: { type: "string" },
        include_deleted: { type: "boolean", default: false },
        limit: { type: "integer", default: 100 },
      },
    },
  },
  {
    name: "todo_list_next_actions",
    description:
      "Return one next actionable task per active project, plus all context-only (no project) next tasks. " +
      "Honors defer_until (hidden until the deferred date).",
    inputSchema: {
      type: "object",
      properties: {
        context: { type: "string" },
        energy: { type: "string", enum: ["low", "medium", "high"] },
      },
    },
  },
  {
    name: "todo_list_today",
    description:
      "Overdue + due-today tasks. Optional energy filter and available_minutes cap (cumulative sum).",
    inputSchema: {
      type: "object",
      properties: {
        energy: { type: "string", enum: ["low", "medium", "high"] },
        available_minutes: { type: "integer", minimum: 1 },
        context: { type: "string" },
      },
    },
  },
  {
    name: "todo_complete",
    description: "Mark a task complete.",
    inputSchema: {
      type: "object",
      properties: { id: { type: "integer" } },
      required: ["id"],
    },
  },
  {
    name: "todo_defer",
    description: "Defer a task to a future date. Hidden from next-action lists until that date.",
    inputSchema: {
      type: "object",
      properties: {
        id: { type: "integer" },
        until: { type: "string", description: "Natural date or YYYY-MM-DD" },
      },
      required: ["id", "until"],
    },
  },
  {
    name: "todo_waiting",
    description: "Mark a task as waiting-on. Stores the name of the person/team and the date it entered waiting.",
    inputSchema: {
      type: "object",
      properties: {
        id: { type: "integer" },
        waiting_on: { type: "string" },
      },
      required: ["id", "waiting_on"],
    },
  },
  {
    name: "todo_delete",
    description: "Soft-delete a task. Retained 30 days, then auto-purged on next startup.",
    inputSchema: {
      type: "object",
      properties: { id: { type: "integer" } },
      required: ["id"],
    },
  },
  {
    name: "todo_update",
    description: "Update any task field. Only provided fields change.",
    inputSchema: {
      type: "object",
      properties: {
        id: { type: "integer" },
        title: { type: "string" },
        notes: { type: "string" },
        project: { type: "string" },
        project_id: { type: "integer" },
        context: { type: "string" },
        energy: { type: "string", enum: ["low", "medium", "high"] },
        estimated_minutes: { type: "integer" },
        priority: { type: "integer" },
        due_date: { type: "string" },
        defer_until: { type: "string" },
        status: { type: "string" },
        tags: { type: "array", items: { type: "string" } },
      },
      required: ["id"],
    },
  },
  {
    name: "todo_project_create",
    description: "Create a project.",
    inputSchema: {
      type: "object",
      properties: {
        name: { type: "string" },
        notes: { type: "string" },
      },
      required: ["name"],
    },
  },
  {
    name: "todo_project_list",
    description: "List projects with task counts.",
    inputSchema: {
      type: "object",
      properties: {
        status: { type: "string", enum: ["active", "on_hold", "completed", "abandoned"] },
      },
    },
  },
  {
    name: "todo_project_review",
    description: "Identify stalled projects — no task activity in the last N days (default 14).",
    inputSchema: {
      type: "object",
      properties: { stall_days: { type: "integer", default: 14 } },
    },
  },
  {
    name: "todo_context_create",
    description: "Add a custom context (e.g. @client-a).",
    inputSchema: {
      type: "object",
      properties: { name: { type: "string" } },
      required: ["name"],
    },
  },
  {
    name: "todo_context_list",
    description: "List all contexts with usage counts.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "todo_weekly_review",
    description:
      "Weekly-review aggregator: overdue, waiting > N days, stalled projects, completed-this-week, inbox backlog.",
    inputSchema: {
      type: "object",
      properties: {
        stall_days: { type: "integer", default: 14 },
        waiting_days: { type: "integer", default: 7 },
      },
    },
  },
  {
    name: "todo_search",
    description: "FTS5 relevance-ranked search over title, notes, project, tags, and context.",
    inputSchema: {
      type: "object",
      properties: {
        query: { type: "string" },
        limit: { type: "integer", default: 50 },
      },
      required: ["query"],
    },
  },
  {
    name: "todo_tag_list",
    description: "List tags with usage counts.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "todo_tag_merge",
    description: "Merge `from` tag into `to` tag across all tasks.",
    inputSchema: {
      type: "object",
      properties: {
        from: { type: "string" },
        to: { type: "string" },
      },
      required: ["from", "to"],
    },
  },
  {
    name: "todo_stats",
    description: "Summary counters: totals by status, completion rate last 7/30 days, top contexts, top projects.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "todo_export",
    description: "Export all tasks and projects.",
    inputSchema: {
      type: "object",
      properties: {
        format: { type: "string", enum: ["json", "taskpaper"], default: "json" },
      },
    },
  },
  {
    name: "todo_import",
    description:
      "Import tasks. Formats: `taskpaper` (Project + `- task @context(...) @due(...)`), " +
      "`todotxt` (`(A) text +project @ctx due:YYYY-MM-DD`), or `json` (the output of todo_export).",
    inputSchema: {
      type: "object",
      properties: {
        format: { type: "string", enum: ["taskpaper", "todotxt", "json"] },
        content: { type: "string" },
      },
      required: ["format", "content"],
    },
  },
  {
    name: "todo_snapshot",
    description: "Create, list, or restore a dated DB snapshot.",
    inputSchema: {
      type: "object",
      properties: {
        action: { type: "string", enum: ["create", "list", "restore", "prune"] },
        date: { type: "string", description: "YYYY-MM-DD; required for restore." },
        retention_days: { type: "integer", default: 90 },
      },
      required: ["action"],
    },
  },
];

// --------------------------------------------------------------------------
// Tool implementations
// --------------------------------------------------------------------------

async function tool_todo_add(a) {
  const db = await getDB();
  const title = String(a.title || "").trim();
  if (!title) return errText("title is required");

  let projectId = null;
  if (a.project) projectId = await ensureProject(a.project);
  let context = null;
  if (a.context) context = await ensureContext(a.context);

  let due = null;
  if (a.due_date) {
    try {
      due = parseDate(a.due_date);
    } catch (e) {
      return errText(String(e.message));
    }
  }
  let defer = null;
  if (a.defer_until) {
    try {
      defer = parseDate(a.defer_until);
    } catch (e) {
      return errText(String(e.message));
    }
  }

  const now = nowISO();
  const status = a.status || "next";
  const energy = a.energy || "medium";
  const info = db
    .prepare(
      `INSERT INTO tasks (title, notes, status, project_id, context, energy, estimated_minutes,
         priority, due_date, defer_until, created_at, updated_at)
       VALUES (?,?,?,?,?,?,?,?,?,?,?,?)`,
    )
    .run(
      title,
      a.notes || null,
      status,
      projectId,
      context,
      energy,
      a.estimated_minutes || null,
      a.priority || 0,
      due,
      defer,
      now,
      now,
    );
  const id = info.lastInsertRowid;
  if (Array.isArray(a.tags)) await setTags(id, a.tags);
  await rebuildFTS(id);

  const row = db.prepare("SELECT * FROM tasks WHERE id = ?").get(id);
  return ok(await hydrateTask(row));
}

async function tool_todo_inbox_add(a) {
  const db = await getDB();
  const title = String(a.title || "").trim();
  if (!title) return errText("title is required");
  const now = nowISO();
  const info = db
    .prepare(
      `INSERT INTO tasks (title, notes, status, energy, created_at, updated_at)
       VALUES (?,?,?,?,?,?)`,
    )
    .run(title, a.notes || null, "inbox", "medium", now, now);
  await rebuildFTS(info.lastInsertRowid);
  return ok({ id: info.lastInsertRowid, status: "inbox" });
}

async function tool_todo_process_inbox() {
  const db = await getDB();
  const rows = db
    .prepare(
      "SELECT * FROM tasks WHERE status = 'inbox' AND deleted_at IS NULL ORDER BY created_at ASC",
    )
    .all();
  const hydrated = [];
  for (const r of rows) hydrated.push(await hydrateTask(r));
  return ok({
    count: hydrated.length,
    items: hydrated,
    hints: [
      "For each item: decide if it's actionable.",
      "If not actionable: delete, or file as reference/someday.",
      "If actionable AND < 2 minutes: do it now.",
      "If actionable AND multi-step: create a project and define next action.",
      "If actionable AND single-step: assign a context, energy, and (optional) due date.",
    ],
  });
}

async function tool_todo_list(a) {
  const db = await getDB();
  const clauses = [];
  const params = [];
  if (!a.include_deleted) clauses.push("t.deleted_at IS NULL");
  if (a.status) {
    clauses.push("t.status = ?");
    params.push(a.status);
  }
  if (a.context) {
    clauses.push("t.context = ?");
    params.push(a.context.startsWith("@") ? a.context : "@" + a.context);
  }
  if (a.project) {
    clauses.push("p.name = ?");
    params.push(a.project);
  }
  if (a.due_before) {
    try {
      const d = parseDate(a.due_before);
      clauses.push("t.due_date IS NOT NULL AND t.due_date <= ?");
      params.push(d);
    } catch (e) {
      return errText(String(e.message));
    }
  }
  let tagJoin = "";
  if (a.tag) {
    tagJoin = "JOIN task_tags tt ON tt.task_id = t.id JOIN tags tg ON tg.id = tt.tag_id";
    clauses.push("tg.name = ?");
    params.push(String(a.tag).replace(/^#/, ""));
  }
  const where = clauses.length ? "WHERE " + clauses.join(" AND ") : "";
  const limit = Math.max(1, Math.min(500, a.limit || 100));
  const sql = `
    SELECT t.* FROM tasks t
    LEFT JOIN projects p ON p.id = t.project_id
    ${tagJoin}
    ${where}
    ORDER BY
      CASE WHEN t.due_date IS NULL THEN 1 ELSE 0 END,
      t.due_date ASC,
      t.priority DESC,
      t.created_at ASC
    LIMIT ?`;
  const rows = db.prepare(sql).all(...params, limit);
  const out = [];
  for (const r of rows) out.push(await hydrateTask(r));
  return ok({ count: out.length, tasks: out });
}

async function tool_todo_list_next_actions(a) {
  const db = await getDB();
  const today = ymd(new Date());
  const clauses = ["t.deleted_at IS NULL", "t.status IN ('next','scheduled')"];
  const params = [];
  clauses.push("(t.defer_until IS NULL OR t.defer_until <= ?)");
  params.push(today);
  if (a.context) {
    clauses.push("t.context = ?");
    params.push(a.context.startsWith("@") ? a.context : "@" + a.context);
  }
  if (a.energy) {
    // Return tasks with energy <= requested (low<=medium<=high).
    const levels = { low: ["low"], medium: ["low", "medium"], high: ["low", "medium", "high"] };
    const allowed = levels[a.energy];
    clauses.push(`t.energy IN (${allowed.map(() => "?").join(",")})`);
    params.push(...allowed);
  }
  const where = "WHERE " + clauses.join(" AND ");
  const rows = db
    .prepare(
      `SELECT t.* FROM tasks t ${where}
       ORDER BY t.project_id IS NULL, t.project_id, t.priority DESC, t.created_at ASC`,
    )
    .all(...params);

  // Collapse to "first per project", keep all with no project.
  const seenProjects = new Set();
  const next = [];
  for (const r of rows) {
    if (r.project_id == null) {
      next.push(r);
    } else if (!seenProjects.has(r.project_id)) {
      seenProjects.add(r.project_id);
      next.push(r);
    }
  }
  const out = [];
  for (const r of next) out.push(await hydrateTask(r));
  return ok({ count: out.length, next_actions: out });
}

async function tool_todo_list_today(a) {
  const db = await getDB();
  const today = ymd(new Date());
  const clauses = ["t.deleted_at IS NULL", "t.status NOT IN ('done','cancelled')"];
  const params = [];
  clauses.push("(t.due_date IS NOT NULL AND t.due_date <= ?)");
  params.push(today);
  clauses.push("(t.defer_until IS NULL OR t.defer_until <= ?)");
  params.push(today);
  if (a.energy) {
    const levels = { low: ["low"], medium: ["low", "medium"], high: ["low", "medium", "high"] };
    const allowed = levels[a.energy];
    clauses.push(`t.energy IN (${allowed.map(() => "?").join(",")})`);
    params.push(...allowed);
  }
  if (a.context) {
    clauses.push("t.context = ?");
    params.push(a.context.startsWith("@") ? a.context : "@" + a.context);
  }
  const rows = db
    .prepare(
      `SELECT t.* FROM tasks t WHERE ${clauses.join(" AND ")}
       ORDER BY t.due_date ASC,
                COALESCE(t.estimated_minutes, 999999) ASC,
                t.priority DESC`,
    )
    .all(...params);

  let remaining = a.available_minutes || null;
  const scheduled = [];
  const skipped = [];
  for (const r of rows) {
    const mins = r.estimated_minutes || 0;
    if (remaining != null) {
      if (mins <= remaining || remaining === 0) {
        scheduled.push(r);
        if (mins > 0) remaining -= mins;
      } else {
        skipped.push(r);
      }
    } else {
      scheduled.push(r);
    }
  }
  const schedHydrated = [];
  for (const r of scheduled) schedHydrated.push(await hydrateTask(r));
  const skippedHydrated = [];
  for (const r of skipped) skippedHydrated.push(await hydrateTask(r));
  return ok({
    today: today,
    scheduled_count: schedHydrated.length,
    minutes_remaining: remaining,
    scheduled: schedHydrated,
    skipped_for_time: skippedHydrated,
  });
}

async function tool_todo_complete(a) {
  const db = await getDB();
  const id = Number(a.id);
  const now = nowISO();
  const info = db
    .prepare(
      "UPDATE tasks SET status='done', completed_at=?, updated_at=? WHERE id=? AND deleted_at IS NULL",
    )
    .run(now, now, id);
  if (info.changes === 0) return errText(`task ${id} not found`);
  await rebuildFTS(id);
  return ok({ id, completed: true, completed_at: now });
}

async function tool_todo_defer(a) {
  const db = await getDB();
  let d;
  try {
    d = parseDate(a.until);
  } catch (e) {
    return errText(String(e.message));
  }
  const info = db
    .prepare(
      "UPDATE tasks SET defer_until=?, status='scheduled', updated_at=? WHERE id=? AND deleted_at IS NULL",
    )
    .run(d, nowISO(), a.id);
  if (info.changes === 0) return errText(`task ${a.id} not found`);
  await rebuildFTS(a.id);
  return ok({ id: a.id, defer_until: d });
}

async function tool_todo_waiting(a) {
  const db = await getDB();
  const now = nowISO();
  const info = db
    .prepare(
      "UPDATE tasks SET status='waiting', waiting_on=?, waiting_since=?, updated_at=? WHERE id=? AND deleted_at IS NULL",
    )
    .run(a.waiting_on, now, now, a.id);
  if (info.changes === 0) return errText(`task ${a.id} not found`);
  await rebuildFTS(a.id);
  return ok({ id: a.id, waiting_on: a.waiting_on, waiting_since: now });
}

async function tool_todo_delete(a) {
  const db = await getDB();
  const now = nowISO();
  const info = db
    .prepare("UPDATE tasks SET deleted_at=?, updated_at=? WHERE id=? AND deleted_at IS NULL")
    .run(now, now, a.id);
  if (info.changes === 0) return errText(`task ${a.id} not found`);
  db.prepare("DELETE FROM tasks_fts WHERE rowid = ?").run(a.id);
  return ok({ id: a.id, deleted: true });
}

async function tool_todo_update(a) {
  const db = await getDB();
  const id = Number(a.id);
  const existing = db.prepare("SELECT * FROM tasks WHERE id=? AND deleted_at IS NULL").get(id);
  if (!existing) return errText(`task ${id} not found`);

  const fields = [];
  const params = [];

  const push = (col, v) => {
    fields.push(`${col}=?`);
    params.push(v);
  };

  if (a.title !== undefined) push("title", a.title);
  if (a.notes !== undefined) push("notes", a.notes);
  if (a.context !== undefined) {
    const c = a.context ? await ensureContext(a.context) : null;
    push("context", c);
  }
  if (a.energy !== undefined) push("energy", a.energy);
  if (a.estimated_minutes !== undefined) push("estimated_minutes", a.estimated_minutes);
  if (a.priority !== undefined) push("priority", a.priority);
  if (a.status !== undefined) push("status", a.status);

  if (a.project !== undefined || a.project_id !== undefined) {
    let pid = null;
    if (a.project_id !== undefined) pid = a.project_id;
    else if (a.project) pid = await ensureProject(a.project);
    push("project_id", pid);
  }

  if (a.due_date !== undefined) {
    if (a.due_date === null || a.due_date === "") {
      push("due_date", null);
    } else {
      try {
        push("due_date", parseDate(a.due_date));
      } catch (e) {
        return errText(String(e.message));
      }
    }
  }

  if (a.defer_until !== undefined) {
    if (a.defer_until === null || a.defer_until === "") {
      push("defer_until", null);
    } else {
      try {
        push("defer_until", parseDate(a.defer_until));
      } catch (e) {
        return errText(String(e.message));
      }
    }
  }

  push("updated_at", nowISO());
  params.push(id);
  const sql = `UPDATE tasks SET ${fields.join(", ")} WHERE id = ?`;
  db.prepare(sql).run(...params);

  if (a.tags !== undefined) await setTags(id, a.tags);
  await rebuildFTS(id);

  const row = db.prepare("SELECT * FROM tasks WHERE id = ?").get(id);
  return ok(await hydrateTask(row));
}

async function tool_todo_project_create(a) {
  const db = await getDB();
  const name = String(a.name || "").trim();
  if (!name) return errText("name is required");
  const existing = db.prepare("SELECT id FROM projects WHERE name=?").get(name);
  if (existing) return errText(`project '${name}' already exists (id=${existing.id})`);
  const now = nowISO();
  const info = db
    .prepare("INSERT INTO projects (name, notes, status, created_at, updated_at) VALUES (?,?,?,?,?)")
    .run(name, a.notes || null, "active", now, now);
  return ok({ project_id: info.lastInsertRowid, name });
}

async function tool_todo_project_list(a) {
  const db = await getDB();
  let rows;
  if (a.status) {
    rows = db.prepare("SELECT * FROM projects WHERE status=? ORDER BY updated_at DESC").all(a.status);
  } else {
    rows = db.prepare("SELECT * FROM projects ORDER BY status, updated_at DESC").all();
  }
  const out = rows.map((p) => {
    const counts = db
      .prepare(
        `SELECT status, COUNT(*) AS n FROM tasks WHERE project_id=? AND deleted_at IS NULL GROUP BY status`,
      )
      .all(p.id);
    const byStatus = {};
    for (const c of counts) byStatus[c.status] = c.n;
    return { ...p, task_counts: byStatus };
  });
  return ok({ count: out.length, projects: out });
}

async function tool_todo_project_review(a) {
  const db = await getDB();
  const stallDays = a.stall_days || 14;
  const cutoff = new Date(Date.now() - stallDays * 86400 * 1000).toISOString();
  const rows = db
    .prepare(
      `SELECT p.*, (SELECT MAX(t.updated_at) FROM tasks t WHERE t.project_id=p.id AND t.deleted_at IS NULL) AS last_activity
       FROM projects p WHERE p.status='active'`,
    )
    .all();
  const stalled = [];
  for (const p of rows) {
    const last = p.last_activity || p.updated_at;
    if (last && last < cutoff) {
      const lastDate = new Date(last);
      const days = Math.floor((Date.now() - lastDate.getTime()) / 86400000);
      stalled.push({
        id: p.id,
        name: p.name,
        last_activity: last,
        days_since_activity: days,
        notes: p.notes,
      });
    }
  }
  stalled.sort((a, b) => b.days_since_activity - a.days_since_activity);
  return ok({ stall_threshold_days: stallDays, count: stalled.length, stalled_projects: stalled });
}

async function tool_todo_context_create(a) {
  const db = await getDB();
  const name = await ensureContext(a.name);
  return ok({ context: name });
}

async function tool_todo_context_list() {
  const db = await getDB();
  const rows = db.prepare("SELECT name, created_at FROM contexts ORDER BY name").all();
  const out = rows.map((c) => {
    const n = db
      .prepare(
        "SELECT COUNT(*) AS n FROM tasks WHERE context=? AND deleted_at IS NULL AND status NOT IN ('done','cancelled')",
      )
      .get(c.name).n;
    return { ...c, open_tasks: n };
  });
  return ok({ count: out.length, contexts: out });
}

async function tool_todo_weekly_review(a) {
  const db = await getDB();
  const today = ymd(new Date());
  const stallDays = a.stall_days || 14;
  const waitingDays = a.waiting_days || 7;

  const overdue = db
    .prepare(
      `SELECT * FROM tasks
       WHERE deleted_at IS NULL AND status NOT IN ('done','cancelled')
         AND due_date IS NOT NULL AND due_date < ?
       ORDER BY due_date ASC LIMIT 100`,
    )
    .all(today);
  const overdueHydrated = [];
  for (const r of overdue) overdueHydrated.push(await hydrateTask(r));

  const waitingCutoff = new Date(Date.now() - waitingDays * 86400 * 1000).toISOString();
  const waitingLong = db
    .prepare(
      `SELECT * FROM tasks
       WHERE deleted_at IS NULL AND status='waiting'
         AND waiting_since IS NOT NULL AND waiting_since < ?
       ORDER BY waiting_since ASC LIMIT 100`,
    )
    .all(waitingCutoff);
  const waitingHydrated = [];
  for (const r of waitingLong) {
    const h = await hydrateTask(r);
    const days = Math.floor(
      (Date.now() - new Date(r.waiting_since).getTime()) / 86400000,
    );
    h.waiting_days = days;
    waitingHydrated.push(h);
  }

  const stallCutoff = new Date(Date.now() - stallDays * 86400 * 1000).toISOString();
  const stalledProjects = db
    .prepare(
      `SELECT p.*, (SELECT MAX(t.updated_at) FROM tasks t WHERE t.project_id=p.id AND t.deleted_at IS NULL) AS last_activity
       FROM projects p WHERE p.status='active'`,
    )
    .all()
    .filter((p) => {
      const last = p.last_activity || p.updated_at;
      return last && last < stallCutoff;
    })
    .map((p) => {
      const last = p.last_activity || p.updated_at;
      const days = Math.floor((Date.now() - new Date(last).getTime()) / 86400000);
      return { id: p.id, name: p.name, days_since_activity: days };
    });

  const weekAgo = new Date(Date.now() - 7 * 86400 * 1000).toISOString();
  const completed = db
    .prepare(
      `SELECT COUNT(*) AS n FROM tasks WHERE status='done' AND completed_at >= ? AND deleted_at IS NULL`,
    )
    .get(weekAgo).n;

  const inboxBacklog = db
    .prepare(`SELECT COUNT(*) AS n FROM tasks WHERE status='inbox' AND deleted_at IS NULL`)
    .get().n;

  return ok({
    today,
    overdue_count: overdueHydrated.length,
    overdue: overdueHydrated,
    stalled_projects: stalledProjects,
    waiting_too_long: waitingHydrated,
    completed_this_week: completed,
    inbox_backlog: inboxBacklog,
    thresholds: { stall_days: stallDays, waiting_days: waitingDays },
  });
}

function sanitizeFTSQuery(q) {
  // FTS5 accepts quoted phrases. To keep user input injection-safe we wrap each
  // whitespace-delimited token as an FTS5 "phrase" after stripping embedded quotes.
  return String(q)
    .split(/\s+/)
    .map((t) => t.replace(/"/g, "").replace(/[^\w\-@#.]/g, ""))
    .filter(Boolean)
    .map((t) => `"${t}"`)
    .join(" ");
}

async function tool_todo_search(a) {
  const db = await getDB();
  const query = sanitizeFTSQuery(a.query);
  if (!query) return errText("query is empty after sanitization");
  const limit = Math.max(1, Math.min(500, a.limit || 50));
  const rows = db
    .prepare(
      `SELECT t.*, bm25(tasks_fts) AS rank
       FROM tasks_fts
       JOIN tasks t ON t.id = tasks_fts.rowid
       WHERE tasks_fts MATCH ? AND t.deleted_at IS NULL
       ORDER BY rank LIMIT ?`,
    )
    .all(query, limit);
  const out = [];
  for (const r of rows) out.push(await hydrateTask(r));
  return ok({ query: a.query, count: out.length, matches: out });
}

async function tool_todo_tag_list() {
  const db = await getDB();
  const rows = db
    .prepare(
      `SELECT t.name, COUNT(tt.task_id) AS usage
       FROM tags t LEFT JOIN task_tags tt ON tt.tag_id = t.id
       GROUP BY t.id ORDER BY usage DESC, t.name ASC`,
    )
    .all();
  return ok({ count: rows.length, tags: rows });
}

async function tool_todo_tag_merge(a) {
  const db = await getDB();
  const from = String(a.from).replace(/^#/, "");
  const to = String(a.to).replace(/^#/, "");
  const fromRow = db.prepare("SELECT id FROM tags WHERE name=?").get(from);
  if (!fromRow) return errText(`source tag '${from}' not found`);
  const toId = await ensureTag(to);

  const affectedTaskIds = db
    .prepare("SELECT task_id FROM task_tags WHERE tag_id=?")
    .all(fromRow.id)
    .map((r) => r.task_id);

  const tx = db.transaction(() => {
    for (const tid of affectedTaskIds) {
      db.prepare("INSERT OR IGNORE INTO task_tags (task_id, tag_id) VALUES (?,?)").run(tid, toId);
    }
    db.prepare("DELETE FROM task_tags WHERE tag_id=?").run(fromRow.id);
    db.prepare("DELETE FROM tags WHERE id=?").run(fromRow.id);
  });
  tx();
  for (const tid of affectedTaskIds) await rebuildFTS(tid);
  return ok({ merged: affectedTaskIds.length, from, to });
}

async function tool_todo_stats() {
  const db = await getDB();
  const totalsRows = db
    .prepare("SELECT status, COUNT(*) AS n FROM tasks WHERE deleted_at IS NULL GROUP BY status")
    .all();
  const totals = {};
  for (const r of totalsRows) totals[r.status] = r.n;

  const weekAgo = new Date(Date.now() - 7 * 86400 * 1000).toISOString();
  const monthAgo = new Date(Date.now() - 30 * 86400 * 1000).toISOString();
  const done7 = db
    .prepare("SELECT COUNT(*) AS n FROM tasks WHERE status='done' AND completed_at >= ?")
    .get(weekAgo).n;
  const done30 = db
    .prepare("SELECT COUNT(*) AS n FROM tasks WHERE status='done' AND completed_at >= ?")
    .get(monthAgo).n;

  const topContexts = db
    .prepare(
      `SELECT context, COUNT(*) AS n FROM tasks
       WHERE context IS NOT NULL AND deleted_at IS NULL AND status NOT IN ('done','cancelled')
       GROUP BY context ORDER BY n DESC LIMIT 10`,
    )
    .all();

  const topProjects = db
    .prepare(
      `SELECT p.name, COUNT(t.id) AS n
       FROM projects p LEFT JOIN tasks t ON t.project_id=p.id
         AND t.deleted_at IS NULL AND t.status NOT IN ('done','cancelled')
       WHERE p.status='active'
       GROUP BY p.id ORDER BY n DESC LIMIT 10`,
    )
    .all();

  return ok({
    totals_by_status: totals,
    completed_last_7_days: done7,
    completed_last_30_days: done30,
    top_contexts: topContexts,
    top_projects: topProjects,
  });
}

async function tool_todo_export(a) {
  const db = await getDB();
  const fmt = a.format || "json";
  const projects = db.prepare("SELECT * FROM projects ORDER BY name").all();
  const tasks = db
    .prepare("SELECT * FROM tasks WHERE deleted_at IS NULL ORDER BY project_id, created_at")
    .all();
  const hydratedTasks = [];
  for (const t of tasks) hydratedTasks.push(await hydrateTask(t));

  if (fmt === "json") {
    return ok({ version: 1, projects, tasks: hydratedTasks });
  }

  // Taskpaper format
  const lines = [];
  const tasksByProject = new Map();
  const orphan = [];
  for (const t of hydratedTasks) {
    if (t.project_id) {
      if (!tasksByProject.has(t.project_id)) tasksByProject.set(t.project_id, []);
      tasksByProject.get(t.project_id).push(t);
    } else {
      orphan.push(t);
    }
  }
  const pnames = new Map(projects.map((p) => [p.id, p.name]));
  for (const p of projects) {
    lines.push(`${p.name}:`);
    const list = tasksByProject.get(p.id) || [];
    for (const t of list) lines.push(renderTaskpaperLine(t));
    lines.push("");
  }
  if (orphan.length) {
    lines.push("Inbox:");
    for (const t of orphan) lines.push(renderTaskpaperLine(t));
  }
  return ok({ format: "taskpaper", content: lines.join("\n") });
}

function renderTaskpaperLine(t) {
  const parts = [`\t- ${t.title}`];
  if (t.context) parts.push(`@${t.context.replace(/^@/, "")}`);
  if (t.due_date) parts.push(`@due(${t.due_date})`);
  if (t.defer_until) parts.push(`@defer(${t.defer_until})`);
  if (t.energy && t.energy !== "medium") parts.push(`@energy(${t.energy})`);
  if (t.estimated_minutes) parts.push(`@time(${t.estimated_minutes})`);
  if (t.status === "done") parts.push("@done");
  if (t.status === "waiting") parts.push(`@waiting(${t.waiting_on || ""})`);
  for (const tag of t.tags || []) parts.push(`@${tag}`);
  return parts.join(" ");
}

async function tool_todo_import(a) {
  const fmt = a.format;
  const content = String(a.content || "");
  if (!content.trim()) return errText("content is empty");

  if (fmt === "json") return importJSON(content);
  if (fmt === "todotxt") return importTodotxt(content);
  if (fmt === "taskpaper") return importTaskpaper(content);
  return errText(`unknown import format: ${fmt}`);
}

async function importJSON(content) {
  const db = await getDB();
  let parsed;
  try {
    parsed = JSON.parse(content);
  } catch (e) {
    return errText(`JSON parse failed: ${e.message}`);
  }
  const inputTasks = Array.isArray(parsed.tasks) ? parsed.tasks : [];
  const inputProjects = Array.isArray(parsed.projects) ? parsed.projects : [];
  let imported = 0;
  let dedup = 0;
  const created_projects = [];

  for (const p of inputProjects) {
    if (!p.name) continue;
    const existing = db.prepare("SELECT id FROM projects WHERE name=?").get(p.name);
    if (!existing) {
      const now = nowISO();
      db.prepare(
        "INSERT INTO projects (name, notes, status, created_at, updated_at) VALUES (?,?,?,?,?)",
      ).run(p.name, p.notes || null, p.status || "active", now, now);
      created_projects.push(p.name);
    }
  }

  for (const t of inputTasks) {
    if (!t.title) continue;
    const projName = t.project || null;
    const existing = db
      .prepare("SELECT id FROM tasks WHERE title=? AND (project_id=? OR (project_id IS NULL AND ? IS NULL))")
      .get(t.title, projName ? await ensureProject(projName) : null, projName || null);
    if (existing) {
      dedup++;
      continue;
    }
    const pid = projName ? await ensureProject(projName) : null;
    const context = t.context ? await ensureContext(t.context) : null;
    const now = nowISO();
    const info = db
      .prepare(
        `INSERT INTO tasks (title, notes, status, project_id, context, energy, estimated_minutes, priority,
           due_date, defer_until, waiting_on, waiting_since, created_at, updated_at, completed_at)
         VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)`,
      )
      .run(
        t.title,
        t.notes || null,
        t.status || "next",
        pid,
        context,
        t.energy || "medium",
        t.estimated_minutes || null,
        t.priority || 0,
        t.due_date || null,
        t.defer_until || null,
        t.waiting_on || null,
        t.waiting_since || null,
        t.created_at || now,
        t.updated_at || now,
        t.completed_at || null,
      );
    if (Array.isArray(t.tags)) await setTags(info.lastInsertRowid, t.tags);
    await rebuildFTS(info.lastInsertRowid);
    imported++;
  }
  return ok({ imported, deduplicated: dedup, created_projects });
}

async function importTodotxt(content) {
  const db = await getDB();
  const lines = content.split(/\r?\n/).filter((l) => l.trim());
  let imported = 0;
  let dedup = 0;
  const createdProjects = new Set();

  for (const line of lines) {
    let rest = line.trim();
    let status = "next";
    let completed_at = null;

    if (rest.startsWith("x ")) {
      status = "done";
      completed_at = nowISO();
      rest = rest.slice(2).trim();
      // Drop completion-date (YYYY-MM-DD after "x ") if present
      const m = rest.match(/^(\d{4}-\d{2}-\d{2})\s+(.*)$/);
      if (m) rest = m[2];
    }

    let priority = 0;
    let m = rest.match(/^\(([A-D])\)\s+(.*)$/);
    if (m) {
      priority = { A: 3, B: 2, C: 1, D: 0 }[m[1]];
      rest = m[2];
    }

    // Leading creation-date YYYY-MM-DD
    m = rest.match(/^(\d{4}-\d{2}-\d{2})\s+(.*)$/);
    if (m) rest = m[2];

    let project = null;
    let context = null;
    let due = null;
    const tags = [];
    const tokens = rest.split(/\s+/);
    const titleParts = [];
    for (const tok of tokens) {
      if (tok.startsWith("+") && tok.length > 1) {
        project = tok.slice(1);
      } else if (tok.startsWith("@") && tok.length > 1) {
        context = tok;
      } else if (/^due:/i.test(tok)) {
        try {
          due = parseDate(tok.slice(4));
        } catch {
          /* ignore bad date */
        }
      } else if (tok.includes(":") && !tok.startsWith("http")) {
        // Key-value pair (todo.txt "tag:val")
        const [k, v] = tok.split(":", 2);
        if (k === "t") {
          try {
            const d = parseDate(v);
            // `t:` is defer-until in todo.txt convention
            tags.push(`defer-${d}`);
          } catch {
            /* ignore */
          }
        } else {
          tags.push(`${k}-${v}`);
        }
      } else {
        titleParts.push(tok);
      }
    }
    const title = titleParts.join(" ").trim();
    if (!title) continue;

    const pid = project ? await ensureProject(project) : null;
    if (project) createdProjects.add(project);
    const ctx = context ? await ensureContext(context) : null;

    const existing = db
      .prepare("SELECT id FROM tasks WHERE title=? AND (project_id=? OR (project_id IS NULL AND ? IS NULL))")
      .get(title, pid, pid);
    if (existing) {
      dedup++;
      continue;
    }
    const now = nowISO();
    const info = db
      .prepare(
        `INSERT INTO tasks (title, status, project_id, context, priority, due_date, created_at, updated_at, completed_at)
         VALUES (?,?,?,?,?,?,?,?,?)`,
      )
      .run(title, status, pid, ctx, priority, due, now, now, completed_at);
    if (tags.length) await setTags(info.lastInsertRowid, tags);
    await rebuildFTS(info.lastInsertRowid);
    imported++;
  }
  return ok({ imported, deduplicated: dedup, created_projects: Array.from(createdProjects) });
}

async function importTaskpaper(content) {
  const db = await getDB();
  const lines = content.split(/\r?\n/);
  let currentProject = null;
  let imported = 0;
  let dedup = 0;
  const createdProjects = new Set();

  for (let raw of lines) {
    if (!raw.trim()) continue;
    // Project header: line ending in `:` with no leading `- `
    if (/^[^\t\-][^:]*:\s*$/.test(raw)) {
      currentProject = raw.replace(/:\s*$/, "").trim();
      if (currentProject === "Inbox") currentProject = null;
      else createdProjects.add(currentProject);
      continue;
    }
    const m = raw.match(/^\s*-\s+(.*)$/);
    if (!m) continue;
    let body = m[1];

    // Extract @tag(value) pairs
    const attrs = {};
    const freeTags = [];
    body = body.replace(/@([a-zA-Z0-9_\-]+)(?:\(([^)]*)\))?/g, (_, k, v) => {
      if (v !== undefined) attrs[k.toLowerCase()] = v;
      else freeTags.push(k);
      return "";
    });
    const title = body.trim();
    if (!title) continue;

    let status = "next";
    let context = null;
    let due = null;
    let defer = null;
    let energy = "medium";
    let estimated = null;
    let waiting_on = null;
    const tags = [];

    for (const t of freeTags) {
      const lower = t.toLowerCase();
      if (lower === "done") status = "done";
      else if (lower === "waiting") status = "waiting";
      else if (lower.startsWith("@")) context = lower;
      else if (lower === "home" || lower === "office" || lower === "phone" || lower === "computer" || lower === "errands" || lower === "anywhere") {
        context = "@" + lower;
      } else tags.push(lower);
    }
    for (const [k, v] of Object.entries(attrs)) {
      if (k === "due") { try { due = parseDate(v); } catch { /* ignore */ } }
      else if (k === "defer") { try { defer = parseDate(v); } catch { /* ignore */ } }
      else if (k === "energy") energy = v;
      else if (k === "time") { const n = parseInt(v, 10); if (!isNaN(n)) estimated = n; }
      else if (k === "waiting") { status = "waiting"; waiting_on = v; }
      else if (k === "context") context = v.startsWith("@") ? v : "@" + v;
      else tags.push(`${k}-${v}`);
    }

    const pid = currentProject ? await ensureProject(currentProject) : null;
    const ctx = context ? await ensureContext(context) : null;

    const existing = db
      .prepare("SELECT id FROM tasks WHERE title=? AND (project_id=? OR (project_id IS NULL AND ? IS NULL))")
      .get(title, pid, pid);
    if (existing) {
      dedup++;
      continue;
    }
    const now = nowISO();
    const info = db
      .prepare(
        `INSERT INTO tasks (title, status, project_id, context, energy, estimated_minutes,
           due_date, defer_until, waiting_on, waiting_since, created_at, updated_at, completed_at)
         VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)`,
      )
      .run(
        title,
        status,
        pid,
        ctx,
        energy,
        estimated,
        due,
        defer,
        waiting_on,
        status === "waiting" ? now : null,
        now,
        now,
        status === "done" ? now : null,
      );
    if (tags.length) await setTags(info.lastInsertRowid, tags);
    await rebuildFTS(info.lastInsertRowid);
    imported++;
  }
  return ok({ imported, deduplicated: dedup, created_projects: Array.from(createdProjects) });
}

async function tool_todo_snapshot(a) {
  const db = await getDB();
  ensureDirs();
  if (a.action === "create") {
    const today = ymd(new Date());
    const target = path.join(SNAP_DIR, `${today}.db`);
    // better-sqlite3's .backup API returns a Promise.
    await db.backup(target);
    chmod0600(target);
    const st = fs.statSync(target);
    return ok({ path: target, date: today, bytes: st.size });
  }
  if (a.action === "list") {
    const files = fs
      .readdirSync(SNAP_DIR)
      .filter((f) => /^\d{4}-\d{2}-\d{2}\.db$/.test(f))
      .sort()
      .reverse();
    const out = files.map((f) => {
      const st = fs.statSync(path.join(SNAP_DIR, f));
      return { date: f.replace(/\.db$/, ""), bytes: st.size, modified: st.mtime.toISOString() };
    });
    return ok({ count: out.length, snapshots: out });
  }
  if (a.action === "prune") {
    const keep = a.retention_days || 90;
    const cutoffMs = Date.now() - keep * 86400 * 1000;
    let removed = 0;
    const files = fs.readdirSync(SNAP_DIR).filter((f) => /^\d{4}-\d{2}-\d{2}\.db$/.test(f));
    for (const f of files) {
      const full = path.join(SNAP_DIR, f);
      const st = fs.statSync(full);
      if (st.mtime.getTime() < cutoffMs) {
        fs.unlinkSync(full);
        removed++;
      }
    }
    return ok({ removed, retention_days: keep });
  }
  if (a.action === "restore") {
    if (!a.date) return errText("restore requires a 'date' argument (YYYY-MM-DD)");
    const src = path.join(SNAP_DIR, `${a.date}.db`);
    if (!fs.existsSync(src)) return errText(`snapshot ${a.date} not found`);

    const today = ymd(new Date());
    const backupPath = path.join(SNAP_DIR, `pre-restore-${today}.db`);
    // Back up current state first.
    await db.backup(backupPath);
    chmod0600(backupPath);

    // Close current connection, copy file in place, reopen.
    try { db.close(); } catch { /* ignore */ }
    _db = null;
    withUmask0077(() => {
      fs.copyFileSync(src, DB_PATH);
    });
    chmod0600(DB_PATH);
    await getDB(); // reopen

    return ok({
      restored_from: a.date,
      backup_of_current_saved_as: backupPath,
    });
  }
  return errText(`unknown action: ${a.action}`);
}

// --------------------------------------------------------------------------
// Dispatcher
// --------------------------------------------------------------------------

const HANDLERS = {
  todo_add: tool_todo_add,
  todo_inbox_add: tool_todo_inbox_add,
  todo_process_inbox: tool_todo_process_inbox,
  todo_list: tool_todo_list,
  todo_list_next_actions: tool_todo_list_next_actions,
  todo_list_today: tool_todo_list_today,
  todo_complete: tool_todo_complete,
  todo_defer: tool_todo_defer,
  todo_waiting: tool_todo_waiting,
  todo_delete: tool_todo_delete,
  todo_update: tool_todo_update,
  todo_project_create: tool_todo_project_create,
  todo_project_list: tool_todo_project_list,
  todo_project_review: tool_todo_project_review,
  todo_context_create: tool_todo_context_create,
  todo_context_list: tool_todo_context_list,
  todo_weekly_review: tool_todo_weekly_review,
  todo_search: tool_todo_search,
  todo_tag_list: tool_todo_tag_list,
  todo_tag_merge: tool_todo_tag_merge,
  todo_stats: tool_todo_stats,
  todo_export: tool_todo_export,
  todo_import: tool_todo_import,
  todo_snapshot: tool_todo_snapshot,
};

// --------------------------------------------------------------------------
// Server
// --------------------------------------------------------------------------

const server = new Server(
  { name: "todo-gtd-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } },
);

server.setRequestHandler(ListToolsRequestSchema, async () => {
  return { tools: TOOLS };
});

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const name = req.params?.name;
  const args = req.params?.arguments || {};
  const handler = HANDLERS[name];
  if (!handler) return errText(`unknown tool: ${name}`);
  try {
    return await handler(args);
  } catch (e) {
    return errText(e && e.message ? e.message : String(e));
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
