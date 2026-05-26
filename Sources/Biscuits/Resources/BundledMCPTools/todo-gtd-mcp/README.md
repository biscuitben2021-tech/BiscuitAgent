# todo-gtd-mcp

Durable Getting-Things-Done task management MCP server. Inbox, next actions, projects, contexts, energy levels, weekly review, FTS5 full-text search, natural-language date parsing (no `chrono` dependency), dated snapshots, and import/export for Taskpaper, todo.txt, and JSON.

## Capabilities

- **GTD workflow** — inbox, clarify, organize, reflect, engage. Every tool maps onto one of those five verbs.
- **Contexts** — `@home`, `@office`, `@phone`, `@computer`, `@errands`, `@anywhere` seeded by default. Add your own.
- **Projects** — multi-step outcomes with next-action tracking. `todo_project_review` flags stalled projects (no activity in N days).
- **Energy levels** — every task carries an energy tag (`low`, `medium`, `high`). `todo_list_today` can filter by "what can I do in 15 minutes with low energy".
- **Natural dates** — `tomorrow`, `today`, `next monday`, `in 3 days`, `friday`, `2026-05-01`. All parsed locally, no LLM call.
- **FTS5 search** — `todo_search` uses SQLite FTS5 for relevance-ranked text search over title, notes, project, and tags.
- **Snapshots** — `todo_snapshot daily` makes a dated copy of the DB. `list` to see snapshots, `restore` to roll back. Default retention 90 days.
- **Import / export** — Taskpaper (Project + `- task @context(...) @due(...)`), todo.txt (`(A) text +project @ctx due:YYYY-MM-DD`), and raw JSON.

## Install

```bash
npm install
```

State lives at `~/.todo-gtd-mcp/todo.db` (SQLite with WAL + FTS5). Created 0600 via `umask(0o077)` wrap. Snapshots go in `~/.todo-gtd-mcp/snapshots/YYYY-MM-DD.db`.

## Tools

| Tool | Purpose |
|------|---------|
| `todo_add` | Add a task. Accepts natural dates, tags, context, project, energy. |
| `todo_inbox_add` | Add to inbox (no context/project — capture now, clarify later). |
| `todo_process_inbox` | List inbox items with processing hints. |
| `todo_list` | List tasks with filters (context, project, status, due-before, tag). |
| `todo_list_next_actions` | List only the first actionable task per project. |
| `todo_list_today` | Overdue + due-today, optionally filtered by energy and available minutes. |
| `todo_complete` | Mark a task complete. |
| `todo_defer` | Defer a task to a future date (won't appear in lists until then). |
| `todo_waiting` | Mark a task as "waiting on someone". |
| `todo_delete` | Soft-delete (retained 30 days, then purged). |
| `todo_update` | Update fields on an existing task. |
| `todo_project_create` | Create a project. |
| `todo_project_list` | List projects with status counts. |
| `todo_project_review` | Flag stalled projects (no activity in N days, default 14). |
| `todo_context_create` | Add a custom context. |
| `todo_context_list` | List contexts. |
| `todo_weekly_review` | Aggregated review: overdue, waiting > 7 days, stalled projects, recent wins. |
| `todo_search` | FTS5 relevance-ranked search over title, notes, project, tags. |
| `todo_tag_list` | List tags with usage counts. |
| `todo_tag_merge` | Merge one tag into another across all tasks. |
| `todo_stats` | Completion rates, throughput, most-used contexts/projects. |
| `todo_export` | Export as JSON or Taskpaper markdown. |
| `todo_import` | Import from Taskpaper, todo.txt, or JSON. Deduplicates by title+project. |
| `todo_snapshot` | Make, list, or restore a dated DB snapshot. |

## Safety notes

- **Single-user local DB** — no server listens on a socket. This is a personal GTD store.
- **Soft delete** — `todo_delete` sets `deleted_at`. Records are purged after 30 days on startup.
- **Atomic snapshots** — `.backup()` via better-sqlite3's native API, not a file copy during writes. Safe under concurrent reads.
- **No network I/O** — everything is local disk + SQLite. Import parsers don't fetch remote URLs.
- **FTS5 injection-safe** — user queries are quoted with SQLite's `phrase` syntax; no raw SQL composition with user input.

## Worked examples

### 1. Capture then process

```jsonc
{"tool":"todo_inbox_add", "args":{"title":"Talk to Amy about Q3 forecast"}}
// => { id: 42, status: "inbox" }

{"tool":"todo_process_inbox", "args":{}}
// => lists inbox items. Agent decides: this is a project (needs scheduling + prep).

{"tool":"todo_project_create", "args":{"name":"Q3 forecast alignment"}}
// => { project_id: 7 }

{"tool":"todo_update", "args":{
  "id": 42,
  "project_id": 7,
  "context": "@phone",
  "energy": "low",
  "due_date": "tomorrow"
}}
// => { updated: true, due_date: "2026-04-24" }
```

### 2. Today view filtered by energy and time budget

```jsonc
{"tool":"todo_list_today", "args":{
  "energy": "low",
  "available_minutes": 20
}}
// => returns overdue + due-today tasks with energy<=low, sorted by estimated minutes asc,
//    cumulative sum capped at 20min.
```

### 3. Weekly review

```jsonc
{"tool":"todo_weekly_review", "args":{"stall_days": 14, "waiting_days": 7}}
// => {
//   overdue_count: 3,
//   overdue: [...],
//   stalled_projects: [{id:7, name:"Q3 forecast alignment", days_since_activity: 18}],
//   waiting_too_long: [{id:11, title:"Amy's forecast email", waiting_days: 9}],
//   completed_this_week: 24,
//   inbox_backlog: 5
// }
```

### 4. Import a todo.txt file

```jsonc
{"tool":"todo_import", "args":{
  "format": "todotxt",
  "content": "(A) Call dentist @phone due:2026-05-01 +Health\n(B) Read Q3 docs @computer +Work"
}}
// => { imported: 2, deduplicated: 0, created_projects: ["Health","Work"] }
```

### 5. Snapshot and restore

```jsonc
{"tool":"todo_snapshot", "args":{"action":"create"}}
// => { path: "~/.todo-gtd-mcp/snapshots/2026-04-24.db", bytes: 40960 }

{"tool":"todo_snapshot", "args":{"action":"list"}}
// => [{date:"2026-04-24",bytes:40960}, {date:"2026-04-17",bytes:38912}, ...]

{"tool":"todo_snapshot", "args":{"action":"restore", "date":"2026-04-17"}}
// => { restored_from: "2026-04-17", backup_of_current_saved_as: "pre-restore-2026-04-24.db" }
```
