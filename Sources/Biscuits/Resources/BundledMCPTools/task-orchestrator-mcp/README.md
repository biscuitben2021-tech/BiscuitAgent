# task-orchestrator-mcp

A durable task queue exposed as an MCP server. Designed for agent workflows that span multiple turns: schedule work, retry on failure, chain dependencies, fan-out + join, and run cron-style recurring jobs — all persisted to SQLite so nothing is lost across restarts.

**This server is a ledger, not an executor.** The agent itself executes each task by fetching the next runnable one (`task_next_ready`), doing the work, and calling back in with `task_complete` or `task_fail`. The orchestrator's job is to remember, order, retry, and unblock — not to run code.

## Why

LLM agents lose state at turn boundaries. Any non-trivial workflow — "deploy, smoke test, roll back on failure", "scrape 20 pages in parallel and summarise", "run this backup every night at 3 AM" — needs a persistent queue that outlives a single conversation. This server provides exactly that, with the primitives an agent needs and nothing more.

## Setup

```bash
cd task-orchestrator-mcp
npm install
```

Register with your MCP client (e.g. Claude Desktop):

```json
{
  "mcpServers": {
    "task-orchestrator": {
      "command": "node",
      "args": ["/absolute/path/to/task-orchestrator-mcp/src/index.js"]
    }
  }
}
```

State lives at `~/.task-orchestrator-mcp/tasks.db` (SQLite, WAL mode). Delete the file to reset the queue.

## Tools

| Tool | Purpose |
| --- | --- |
| `task_create` | Create a task. Supports priority, retry/backoff, deadlines, cron, dependencies, tags. |
| `task_get` | Full record + recent state-transition events. |
| `task_list` | Filter by status / tag / parent_id / name glob. Paginated. |
| `task_next_ready` | **Core API.** Atomically claim the next runnable task. |
| `task_complete` | Mark done, record result, unblock dependents. |
| `task_fail` | Mark failed. Retries with exponential backoff until `max_attempts`. |
| `task_cancel` | Recursive cancel: the task + all pending descendants. |
| `task_retry` | Force-retry a permanently-failed task. |
| `task_wait` | Long-poll (up to N seconds) for a runnable task. |
| `task_chain` | Create a sequence where each step depends on the previous. |
| `task_fanout` | Create N parallel tasks + one joiner that depends on all. |
| `task_events` | Recent state-transition events for a task. |
| `task_stats` | Queue health: status counts, avg time-in-queue, failed-last-24h, upcoming cron. |
| `task_prune` | Delete completed tasks older than N days. |
| `task_cron_tick` | Expand due cron templates into concrete pending tasks. Call on a heartbeat. |

### Semantics worth knowing

- **Claim is atomic.** `task_next_ready` picks the best-ready task, flips it to `running`, bumps `attempts`, stamps `started_at` — all inside one SQLite transaction. Two concurrent callers never claim the same row.
- **Priority order.** `ORDER BY priority DESC, created_at ASC`. Tie-break by age.
- **Backoff.** On fail, the next retry delay is `retry_backoff_ms * retry_backoff_factor ^ (attempts - 1)`. Defaults: 5 000 ms and 2.0.
- **Cycles are rejected.** `task_create` DFS-checks the dependency graph and refuses to insert a task whose `depends_on` would introduce a cycle.
- **Cron is a template.** A task with `cron` set stays in `waiting` forever and is expanded into concrete `pending` children on each `task_cron_tick`. Expansion is idempotent per minute boundary — calling every 30 s is safe.
- **Events are the audit log.** Every state transition writes an `events` row with type + timestamp, so `task_events` always shows you what actually happened.
- **Deadline enforcement.** A task whose `deadline` has passed is auto-failed at claim time rather than run.

## Scenarios

### 1. Single cron job — "run backup daily at 3 AM"

```jsonc
// Create the cron template once. Status starts as 'waiting'.
task_create {
  "name": "nightly-backup",
  "cron": "0 3 * * *",
  "payload": { "target": "~/Documents" },
  "max_attempts": 2
}
// → { "task_id": "abc…", "status": "waiting" }

// On the agent's heartbeat (say every 30 seconds), expand any due crons:
task_cron_tick {}
// → { "expanded": [{ "parent_cron_task_id": "abc…", "task_id": "def…", "fire_at": 1745380800000 }] }

// Then pull and run it:
task_next_ready {}
// → { "task": { "id": "def…", "name": "nightly-backup", "payload": "{\"target\":\"~/Documents\"}", … } }

// …agent does the backup…

task_complete { "task_id": "def…", "result": { "bytes": 14_238_921 } }
```

Tomorrow at 03:00, `task_cron_tick` will create another concrete run. The `abc…` template is never claimed directly.

### 2. Fan-out / join — "scrape 20 pages in parallel then summarise"

```jsonc
task_fanout {
  "tasks": [
    { "name": "scrape", "payload": { "url": "https://example.com/1" } },
    { "name": "scrape", "payload": { "url": "https://example.com/2" } },
    // … 18 more …
  ],
  "joiner": { "name": "summarise-all", "payload": { "style": "executive" } }
}
// → { "fanout_ids": [20 ids], "joiner_id": "join…" }

// Agent loop drains the queue. All 20 scrapes are immediately runnable; the
// joiner stays 'waiting' until the last scrape completes, then flips to
// 'pending' automatically.
while (true) {
  const { task } = await task_next_ready({});
  if (!task) break;
  const result = await doWork(task);
  await task_complete({ task_id: task.id, result });
}
```

The joiner receives control only when all 20 scrape tasks have reported `task_complete`. To read their results inside the joiner, the agent calls `task_list { parent_id: <joiner_id_not_used>, … }` or stores outputs keyed off a shared tag.

### 3. Chain with retry — "deploy → smoke test → rollback on fail"

```jsonc
task_chain {
  "steps": [
    { "name": "deploy-canary",   "max_attempts": 1 },
    { "name": "smoke-test",      "max_attempts": 3 },
    { "name": "promote-to-prod", "max_attempts": 1 }
  ],
  "tags": ["release-v1.4.2"]
}
// → { "task_ids": ["deploy…", "smoke…", "promote…"] }

// Agent drains the chain. If smoke-test fails, it retries up to 3× with
// exponential backoff (5s, 10s, 20s). If it exhausts retries, the chain
// halts — promote-to-prod stays 'waiting' forever because its dep never
// completed.

// On permanent failure, the agent rolls back:
const failed = await task_list({ status: "failed", tag: "release-v1.4.2" });
if (failed.tasks.length) {
  // Cancel whatever's still waiting in the release.
  await task_cancel({ task_id: "promote…" });
  // Enqueue the rollback.
  await task_create({
    name: "rollback-canary",
    payload: { from: "v1.4.2" },
    tags: ["release-v1.4.2", "rollback"],
    priority: 10
  });
}
```

The `priority: 10` guarantees the rollback jumps ahead of any other pending work in the queue.

## Durability

- SQLite in WAL mode with `synchronous = NORMAL` — durable across process crashes with minimal fsync overhead.
- Every state transition (create, claim, complete, fail, retry-scheduled, cancelled, cron-expanded) is written inside a transaction with its matching `events` row.
- Cron idempotency is enforced by the `cron_ledger` table; the same `(cron_task_id, minute_bucket)` pair is recorded at most once.

## License

MIT.
