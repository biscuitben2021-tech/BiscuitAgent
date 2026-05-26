# memory-graph-mcp

A persistent agent memory graph exposed over MCP. Stores entities, typed edges, and observations in SQLite with FTS5 full-text search plus MiniLM embeddings for semantic recall. Includes graph traversal (shortest path, N-hop neighbors) and temporal decay so the graph self-prunes stale knowledge instead of growing forever.

Designed for long-lived agents that need a durable "do you remember anything about X" substrate without hosting a separate vector database.

## Install

```
npm install
```

(This README does not run install for you — run it yourself before first launch.)

Node >= 18 is required. The first tool call that hits the embedder will download the `Xenova/all-MiniLM-L6-v2` model (~25 MB, cached under `node_modules/@xenova/transformers/.cache`). Subsequent calls are fast.

## Configuration

| Env var | Default | Purpose |
|---|---|---|
| `MEMORY_GRAPH_DB` | `~/.memory-graph-mcp/graph.db` | SQLite file path. Parent directory is created automatically. |

## Run

```
node src/index.js
```

Or as a spawned MCP server from a client config:

```json
{
  "mcpServers": {
    "memory-graph": {
      "command": "node",
      "args": ["/absolute/path/to/memory-graph-mcp/src/index.js"],
      "env": { "MEMORY_GRAPH_DB": "/absolute/path/to/your/graph.db" }
    }
  }
}
```

## Schema

- `entities(id, name UNIQUE, type, created_at, accessed_at, access_count, importance)`
- `observations(id, entity_id, content, source, confidence, created_at)`
- `edges(id, from_id, to_id, type, weight, created_at, last_seen_at)` — UNIQUE on (from, to, type)
- `embeddings(entity_id, vector BLOB, model)` — Float32Array of 384-dim MiniLM output stored as a BLOB
- `observations_fts` — FTS5 virtual table over observation content, porter + unicode61 tokenizer

## Tools

| Tool | Purpose |
|---|---|
| `mem_upsert_entity` | Create or update an entity by unique name. Re-embeds on type change. |
| `mem_add_observation` | Append an observation; bumps accessed_at; refreshes the embedding. |
| `mem_link` | Add or touch a typed directed edge. Idempotent on (from, to, type). |
| `mem_unlink` | Remove a typed edge. |
| `mem_delete_entity` | Cascade-delete entity + observations + edges + embedding. |
| `mem_get` | Full record: entity, observations, outgoing + incoming edges. |
| `mem_search` | Hybrid FTS + embedding search, RRF-merged (k=60). |
| `mem_semantic_search` | Pure cosine on entity embeddings. |
| `mem_path` | Shortest BFS path between two entities, max depth 6. |
| `mem_neighbors` | All entities within N hops, optional edge-type filter. |
| `mem_decay` | Age out stale entities; prune low-importance unreferenced ones. |
| `mem_promote` | Adjust importance by a delta, clamped to [0,1]. |
| `mem_stats` | Counts, avg importance, top-accessed, top-connected. |
| `mem_export` | Dump the whole graph as merge-friendly JSON. |
| `mem_import` | Merge a JSON export by entity name; re-embeds touched entities. |

## Safety limits

- Observations: max 8192 bytes per observation (rejected with an explicit error).
- Entity name: max 200 characters.
- Edges per entity: max 500. Further `mem_link` calls reject with a suggestion to run `mem_decay`.

## Hybrid search details

`mem_search` runs two retrievals in parallel and merges with Reciprocal Rank Fusion:

1. FTS5 BM25 over observation text (porter stem + unicode61 fold). The user query is tokenized to bare words and OR'd together so phrase punctuation doesn't corrupt the MATCH parser.
2. Cosine similarity over entity embeddings. Each embedding summarizes the entity as `"{name}: {type} — {most-recent-observation}"`.

Final score for an entity is `sum over each list of 1 / (60 + rank)`. Top-N by summed score wins.

## Temporal decay

`mem_decay` is meant to be called on a schedule (daily is typical). It does two things:

1. Every entity whose `accessed_at` is older than 30 days has `importance *= 0.95`.
2. Any entity with `importance < 0.1` AND `access_count < 2` AND no incoming edges is pruned.

This prevents the graph from blowing up when the agent writes down every passing observation. High-value entities can be pinned with `mem_promote` to survive decay.

## Example: ingest a conversation, query it later

Given a conversation where the user mentions their colleague Ana works at Anthropic on the Claude project:

```
mem_upsert_entity  { "name": "Ana Kolenko", "type": "person", "importance": 0.8 }
mem_upsert_entity  { "name": "Anthropic",   "type": "organization" }
mem_upsert_entity  { "name": "Claude",      "type": "project" }

mem_add_observation { "entity": "Ana Kolenko",
                      "content": "Ana is a research engineer working on reinforcement learning from human feedback.",
                      "source": "conversation-2026-04-23",
                      "confidence": 0.95 }

mem_link { "from": "Ana Kolenko", "to": "Anthropic", "type": "works-at" }
mem_link { "from": "Ana Kolenko", "to": "Claude",    "type": "contributes-to" }
mem_link { "from": "Claude",      "to": "Anthropic", "type": "developed-by" }
```

Three weeks later, the user asks "what did I learn about reinforcement learning people?":

```
mem_semantic_search { "query": "reinforcement learning researcher", "limit": 5 }
```

Returns Ana as the top hit via embedding similarity. A follow-up traversal answers "who else is connected to the Claude project?":

```
mem_neighbors { "entity": "Claude", "hops": 2 }
mem_path      { "from": "Ana Kolenko", "to": "Anthropic" }
```

On the nightly maintenance pass:

```
mem_decay { }
```

Stale entities age out automatically; promoted ones (like Ana, with `importance: 0.8`) survive.

## Backup and portability

`mem_export` produces a name-keyed JSON dump. `mem_import` merges it into any database, re-embedding every touched entity so semantic search stays consistent across migrations. Use this to sync a graph between two machines or to roll back after a bad ingestion:

```
# Machine A
mem_export > backup.json

# Machine B
mem_import { "data": <paste of backup.json> }
```

Embeddings are intentionally NOT exported — the vectors are bound to the exact model version and would bloat the export by 1.5 KB per entity. Re-embedding on import is fast after the first call.
