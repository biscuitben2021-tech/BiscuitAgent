#!/usr/bin/env node
// memory-graph-mcp: Production persistent agent memory graph via MCP.
// Entities + typed edges + observations in SQLite with FTS5, MiniLM embeddings
// for semantic search, graph traversal (path, neighbors), and temporal decay
// so the graph self-prunes stale knowledge rather than growing forever.
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import Database from "better-sqlite3";
import { pipeline } from "@xenova/transformers";
import { randomUUID } from "node:crypto";
import { homedir } from "node:os";
import { mkdirSync } from "node:fs";
import { join, dirname } from "node:path";

const MAX_OBSERVATION_BYTES = 8 * 1024;
const MAX_ENTITY_NAME = 200;
const MAX_EDGES_PER_ENTITY = 500;
const EMBEDDING_MODEL = "Xenova/all-MiniLM-L6-v2";
const EMBEDDING_DIM = 384;
const DECAY_CUTOFF_MS = 30 * 86400 * 1000;
const DECAY_FACTOR = 0.95;
const PRUNE_IMPORTANCE_FLOOR = 0.1;
const PRUNE_ACCESS_FLOOR = 2;
const RRF_K = 60;
const BFS_MAX_DEPTH = 6;

const DB_PATH = process.env.MEMORY_GRAPH_DB
  ?? join(homedir(), ".memory-graph-mcp", "graph.db");

let db = null;
let embedder = null;
let embedderPromise = null;

function argText(x) {
  return { type: "text", text: typeof x === "string" ? x : JSON.stringify(x, null, 2) };
}
function errText(msg) {
  return { isError: true, content: [argText(`ERROR: ${msg}`)] };
}

function openDatabase() {
  if (db) return db;
  mkdirSync(dirname(DB_PATH), { recursive: true });
  db = new Database(DB_PATH);
  db.pragma("journal_mode = WAL");
  db.pragma("synchronous = NORMAL");
  db.pragma("foreign_keys = ON");
  db.exec(`
    CREATE TABLE IF NOT EXISTS entities (
      id TEXT PRIMARY KEY,
      name TEXT UNIQUE NOT NULL,
      type TEXT NOT NULL,
      created_at INTEGER NOT NULL,
      accessed_at INTEGER NOT NULL,
      access_count INTEGER NOT NULL DEFAULT 0,
      importance REAL NOT NULL DEFAULT 0.5
    );
    CREATE INDEX IF NOT EXISTS idx_entities_type ON entities(type);
    CREATE INDEX IF NOT EXISTS idx_entities_accessed ON entities(accessed_at);
    CREATE INDEX IF NOT EXISTS idx_entities_importance ON entities(importance);

    CREATE TABLE IF NOT EXISTS observations (
      id TEXT PRIMARY KEY,
      entity_id TEXT NOT NULL,
      content TEXT NOT NULL,
      source TEXT,
      confidence REAL NOT NULL DEFAULT 1.0,
      created_at INTEGER NOT NULL,
      FOREIGN KEY (entity_id) REFERENCES entities(id) ON DELETE CASCADE
    );
    CREATE INDEX IF NOT EXISTS idx_observations_entity ON observations(entity_id);
    CREATE INDEX IF NOT EXISTS idx_observations_created ON observations(created_at);

    CREATE TABLE IF NOT EXISTS edges (
      id TEXT PRIMARY KEY,
      from_id TEXT NOT NULL,
      to_id TEXT NOT NULL,
      type TEXT NOT NULL,
      weight REAL NOT NULL DEFAULT 1.0,
      created_at INTEGER NOT NULL,
      last_seen_at INTEGER NOT NULL,
      UNIQUE(from_id, to_id, type),
      FOREIGN KEY (from_id) REFERENCES entities(id) ON DELETE CASCADE,
      FOREIGN KEY (to_id) REFERENCES entities(id) ON DELETE CASCADE
    );
    CREATE INDEX IF NOT EXISTS idx_edges_from ON edges(from_id);
    CREATE INDEX IF NOT EXISTS idx_edges_to ON edges(to_id);
    CREATE INDEX IF NOT EXISTS idx_edges_type ON edges(type);

    CREATE TABLE IF NOT EXISTS embeddings (
      entity_id TEXT PRIMARY KEY,
      vector BLOB NOT NULL,
      model TEXT NOT NULL,
      FOREIGN KEY (entity_id) REFERENCES entities(id) ON DELETE CASCADE
    );

    CREATE VIRTUAL TABLE IF NOT EXISTS observations_fts USING fts5(
      content,
      entity_id UNINDEXED,
      observation_id UNINDEXED,
      tokenize = 'porter unicode61'
    );
  `);
  return db;
}

async function getEmbedder() {
  if (embedder) return embedder;
  if (embedderPromise) return embedderPromise;
  embedderPromise = pipeline("feature-extraction", EMBEDDING_MODEL, { quantized: true })
    .then((e) => { embedder = e; return e; });
  return embedderPromise;
}

async function embedText(text) {
  const e = await getEmbedder();
  const output = await e(text, { pooling: "mean", normalize: true });
  const arr = new Float32Array(output.data);
  if (arr.length !== EMBEDDING_DIM) {
    throw new Error(`Unexpected embedding dim ${arr.length}, expected ${EMBEDDING_DIM}`);
  }
  return arr;
}

function vectorToBuffer(vec) {
  return Buffer.from(vec.buffer, vec.byteOffset, vec.byteLength);
}
function bufferToVector(buf) {
  return new Float32Array(buf.buffer, buf.byteOffset, buf.byteLength / 4);
}

function cosineSimilarity(a, b) {
  if (a.length !== b.length) return 0;
  let dot = 0, na = 0, nb = 0;
  for (let i = 0; i < a.length; i++) {
    dot += a[i] * b[i];
    na += a[i] * a[i];
    nb += b[i] * b[i];
  }
  const denom = Math.sqrt(na) * Math.sqrt(nb);
  return denom === 0 ? 0 : dot / denom;
}

function nowMs() { return Date.now(); }

function findEntityByName(name) {
  return db.prepare("SELECT * FROM entities WHERE name = ?").get(name);
}
function findEntityById(id) {
  return db.prepare("SELECT * FROM entities WHERE id = ?").get(id);
}
function resolveEntity(ref) {
  if (!ref) return null;
  const byId = findEntityById(ref);
  if (byId) return byId;
  return findEntityByName(ref);
}

function touchEntity(entityId) {
  db.prepare("UPDATE entities SET accessed_at = ?, access_count = access_count + 1 WHERE id = ?")
    .run(nowMs(), entityId);
}

function latestObservation(entityId) {
  const row = db.prepare("SELECT content FROM observations WHERE entity_id = ? ORDER BY created_at DESC LIMIT 1")
    .get(entityId);
  return row?.content ?? "";
}

function buildEmbeddingText(entity, observation) {
  const obs = (observation ?? "").slice(0, 512);
  return `${entity.name}: ${entity.type}${obs ? " — " + obs : ""}`;
}

async function reembedEntity(entity) {
  const obs = latestObservation(entity.id);
  const text = buildEmbeddingText(entity, obs);
  const vec = await embedText(text);
  db.prepare(`INSERT INTO embeddings (entity_id, vector, model) VALUES (?, ?, ?)
              ON CONFLICT(entity_id) DO UPDATE SET vector = excluded.vector, model = excluded.model`)
    .run(entity.id, vectorToBuffer(vec), EMBEDDING_MODEL);
}

function countEdgesForEntity(entityId) {
  const row = db.prepare("SELECT COUNT(*) as c FROM edges WHERE from_id = ? OR to_id = ?")
    .get(entityId, entityId);
  return row?.c ?? 0;
}

function validateObservation(content) {
  if (typeof content !== "string" || content.length === 0) {
    throw new Error("observation content must be a non-empty string");
  }
  const bytes = Buffer.byteLength(content, "utf8");
  if (bytes > MAX_OBSERVATION_BYTES) {
    throw new Error(`observation too large: ${bytes} bytes (max ${MAX_OBSERVATION_BYTES})`);
  }
}
function validateEntityName(name) {
  if (typeof name !== "string" || name.trim().length === 0) {
    throw new Error("entity name must be a non-empty string");
  }
  if (name.length > MAX_ENTITY_NAME) {
    throw new Error(`entity name too long: ${name.length} (max ${MAX_ENTITY_NAME})`);
  }
}

const TOOLS = [
  {
    name: "mem_upsert_entity",
    description: "Create or update an entity by unique name. If the name or type changes, the embedding is refreshed. Returns the stored entity.",
    inputSchema: {
      type: "object",
      required: ["name", "type"],
      properties: {
        name: { type: "string", description: "Unique entity name (max 200 chars)" },
        type: { type: "string", description: "Entity type tag (person, place, concept, project, etc.)" },
        importance: { type: "number", description: "Initial importance 0-1; ignored if entity already exists" },
      },
    },
  },
  {
    name: "mem_add_observation",
    description: "Append an observation to an entity. Bumps accessed_at and refreshes the entity's embedding (since the embedding folds in the most recent observation).",
    inputSchema: {
      type: "object",
      required: ["entity", "content"],
      properties: {
        entity: { type: "string", description: "Entity id or name" },
        content: { type: "string", description: "Observation text (max 8 KB)" },
        source: { type: "string", description: "Where this observation came from" },
        confidence: { type: "number", description: "0-1 confidence, default 1.0" },
      },
    },
  },
  {
    name: "mem_link",
    description: "Add or touch a typed directed edge between two entities. Idempotent on (from, to, type) — repeated calls bump last_seen_at and optionally update weight.",
    inputSchema: {
      type: "object",
      required: ["from", "to", "type"],
      properties: {
        from: { type: "string", description: "Source entity id or name" },
        to: { type: "string", description: "Target entity id or name" },
        type: { type: "string", description: "Edge type (works-at, located-in, authored, depends-on, etc.)" },
        weight: { type: "number", description: "Edge weight, default 1.0" },
      },
    },
  },
  {
    name: "mem_unlink",
    description: "Remove a typed edge between two entities.",
    inputSchema: {
      type: "object",
      required: ["from", "to", "type"],
      properties: {
        from: { type: "string" },
        to: { type: "string" },
        type: { type: "string" },
      },
    },
  },
  {
    name: "mem_delete_entity",
    description: "Delete an entity and cascade-remove its observations, edges, and embedding.",
    inputSchema: {
      type: "object",
      required: ["entity"],
      properties: { entity: { type: "string", description: "Entity id or name" } },
    },
  },
  {
    name: "mem_get",
    description: "Fetch a full entity record: entity fields + all observations + outgoing/incoming edges (with resolved target names). Touches accessed_at.",
    inputSchema: {
      type: "object",
      required: ["entity"],
      properties: { entity: { type: "string", description: "Entity id or name" } },
    },
  },
  {
    name: "mem_search",
    description: "Hybrid search across the graph: FTS5 on observation text plus cosine similarity on entity embeddings, merged with Reciprocal Rank Fusion (k=60). Returns top-N entities with the best-matching observation snippet.",
    inputSchema: {
      type: "object",
      required: ["query"],
      properties: {
        query: { type: "string" },
        limit: { type: "number", default: 10 },
      },
    },
  },
  {
    name: "mem_semantic_search",
    description: "Pure embedding cosine search. Use when the user asks 'do you remember anything about X'. Lazily loads the MiniLM model on first call (slow first time, fast after).",
    inputSchema: {
      type: "object",
      required: ["query"],
      properties: {
        query: { type: "string" },
        limit: { type: "number", default: 10 },
        minSimilarity: { type: "number", default: 0.3 },
      },
    },
  },
  {
    name: "mem_path",
    description: "Find the shortest edge-path between two entities using BFS (max depth 6). Returns nodes and edges in order, or null if no path exists.",
    inputSchema: {
      type: "object",
      required: ["from", "to"],
      properties: {
        from: { type: "string" },
        to: { type: "string" },
        maxDepth: { type: "number", default: 6 },
      },
    },
  },
  {
    name: "mem_neighbors",
    description: "All entities reachable within N hops from a starting entity. Optional edge-type filter. Treats edges as undirected for traversal.",
    inputSchema: {
      type: "object",
      required: ["entity"],
      properties: {
        entity: { type: "string" },
        hops: { type: "number", default: 1 },
        edgeTypes: { type: "array", items: { type: "string" }, description: "If set, only traverse these edge types" },
      },
    },
  },
  {
    name: "mem_decay",
    description: "Temporal decay pass. Entities not accessed in >30 days get importance *= 0.95. Then prune any entity with importance<0.1, access_count<2, and no incoming edges. Returns before/after counts.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "mem_promote",
    description: "Adjust an entity's importance by a delta. Clamped to [0, 1]. Use to pin high-value memories that should survive decay.",
    inputSchema: {
      type: "object",
      required: ["entity", "delta"],
      properties: {
        entity: { type: "string" },
        delta: { type: "number", description: "Amount to add to importance, can be negative" },
      },
    },
  },
  {
    name: "mem_stats",
    description: "Graph overview: entity/observation/edge counts, average importance, top-10 most-accessed entities, top-10 most-connected entities.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "mem_export",
    description: "Export the entire graph as JSON (entities, observations, edges). Embeddings are omitted — they can be recomputed by re-embedding on import.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "mem_import",
    description: "Merge a JSON export into the current graph by entity name. Existing entities are updated; new observations append; new edges are added idempotently. Re-embeds every touched entity.",
    inputSchema: {
      type: "object",
      required: ["data"],
      properties: {
        data: {
          type: "object",
          description: "Graph export object from mem_export",
          properties: {
            entities: { type: "array" },
            observations: { type: "array" },
            edges: { type: "array" },
          },
        },
      },
    },
  },
];

function entityRow(e) {
  if (!e) return null;
  return {
    id: e.id,
    name: e.name,
    type: e.type,
    created_at: new Date(e.created_at).toISOString(),
    accessed_at: new Date(e.accessed_at).toISOString(),
    access_count: e.access_count,
    importance: e.importance,
  };
}

async function handleUpsertEntity(args) {
  validateEntityName(args.name);
  if (typeof args.type !== "string" || args.type.trim().length === 0) {
    throw new Error("type must be a non-empty string");
  }
  const existing = findEntityByName(args.name);
  const t = nowMs();
  if (existing) {
    const typeChanged = existing.type !== args.type;
    db.prepare("UPDATE entities SET type = ?, accessed_at = ? WHERE id = ?")
      .run(args.type, t, existing.id);
    const refreshed = findEntityById(existing.id);
    if (typeChanged) {
      await reembedEntity(refreshed);
    }
    return { entity: entityRow(refreshed), created: false };
  }
  const id = randomUUID();
  const importance = typeof args.importance === "number"
    ? Math.max(0, Math.min(1, args.importance))
    : 0.5;
  db.prepare(`INSERT INTO entities (id, name, type, created_at, accessed_at, access_count, importance)
              VALUES (?, ?, ?, ?, ?, 0, ?)`)
    .run(id, args.name, args.type, t, t, importance);
  const created = findEntityById(id);
  await reembedEntity(created);
  return { entity: entityRow(created), created: true };
}

async function handleAddObservation(args) {
  validateObservation(args.content);
  const entity = resolveEntity(args.entity);
  if (!entity) throw new Error(`Entity not found: ${args.entity}`);
  const confidence = typeof args.confidence === "number"
    ? Math.max(0, Math.min(1, args.confidence))
    : 1.0;
  const id = randomUUID();
  const t = nowMs();
  db.prepare(`INSERT INTO observations (id, entity_id, content, source, confidence, created_at)
              VALUES (?, ?, ?, ?, ?, ?)`)
    .run(id, entity.id, args.content, args.source ?? null, confidence, t);
  db.prepare(`INSERT INTO observations_fts (rowid, content, entity_id, observation_id)
              VALUES ((SELECT COALESCE(MAX(rowid),0)+1 FROM observations_fts), ?, ?, ?)`)
    .run(args.content, entity.id, id);
  touchEntity(entity.id);
  const refreshed = findEntityById(entity.id);
  await reembedEntity(refreshed);
  return {
    observation: {
      id,
      entity_id: entity.id,
      entity_name: entity.name,
      content: args.content,
      source: args.source ?? null,
      confidence,
      created_at: new Date(t).toISOString(),
    },
  };
}

function handleLink(args) {
  const from = resolveEntity(args.from);
  if (!from) throw new Error(`from entity not found: ${args.from}`);
  const to = resolveEntity(args.to);
  if (!to) throw new Error(`to entity not found: ${args.to}`);
  if (typeof args.type !== "string" || args.type.trim().length === 0) {
    throw new Error("edge type must be a non-empty string");
  }
  if (countEdgesForEntity(from.id) >= MAX_EDGES_PER_ENTITY) {
    throw new Error(`edge cap reached for ${from.name} (${MAX_EDGES_PER_ENTITY}); run mem_decay or prune`);
  }
  const existing = db.prepare("SELECT * FROM edges WHERE from_id = ? AND to_id = ? AND type = ?")
    .get(from.id, to.id, args.type);
  const t = nowMs();
  const weight = typeof args.weight === "number" ? args.weight : 1.0;
  if (existing) {
    db.prepare("UPDATE edges SET last_seen_at = ?, weight = ? WHERE id = ?")
      .run(t, weight, existing.id);
    return { edge_id: existing.id, updated: true, created: false };
  }
  const id = randomUUID();
  db.prepare(`INSERT INTO edges (id, from_id, to_id, type, weight, created_at, last_seen_at)
              VALUES (?, ?, ?, ?, ?, ?, ?)`)
    .run(id, from.id, to.id, args.type, weight, t, t);
  return { edge_id: id, created: true, updated: false };
}

function handleUnlink(args) {
  const from = resolveEntity(args.from);
  if (!from) throw new Error(`from entity not found: ${args.from}`);
  const to = resolveEntity(args.to);
  if (!to) throw new Error(`to entity not found: ${args.to}`);
  const result = db.prepare("DELETE FROM edges WHERE from_id = ? AND to_id = ? AND type = ?")
    .run(from.id, to.id, args.type);
  return { removed: result.changes };
}

function handleDeleteEntity(args) {
  const entity = resolveEntity(args.entity);
  if (!entity) throw new Error(`Entity not found: ${args.entity}`);
  const obsCount = db.prepare("SELECT COUNT(*) as c FROM observations WHERE entity_id = ?").get(entity.id)?.c ?? 0;
  const edgeCount = countEdgesForEntity(entity.id);
  db.prepare("DELETE FROM observations_fts WHERE entity_id = ?").run(entity.id);
  db.prepare("DELETE FROM entities WHERE id = ?").run(entity.id);
  return {
    deleted: { id: entity.id, name: entity.name },
    cascaded: { observations: obsCount, edges: edgeCount },
  };
}

function handleGet(args) {
  const entity = resolveEntity(args.entity);
  if (!entity) throw new Error(`Entity not found: ${args.entity}`);
  touchEntity(entity.id);
  const observations = db.prepare(
    "SELECT id, content, source, confidence, created_at FROM observations WHERE entity_id = ? ORDER BY created_at DESC"
  ).all(entity.id).map(o => ({
    ...o,
    created_at: new Date(o.created_at).toISOString(),
  }));
  const outgoing = db.prepare(`
    SELECT e.id, e.type, e.weight, e.created_at, e.last_seen_at, t.id as to_id, t.name as to_name, t.type as to_type
    FROM edges e JOIN entities t ON t.id = e.to_id
    WHERE e.from_id = ? ORDER BY e.last_seen_at DESC
  `).all(entity.id).map(r => ({
    id: r.id, type: r.type, weight: r.weight,
    created_at: new Date(r.created_at).toISOString(),
    last_seen_at: new Date(r.last_seen_at).toISOString(),
    to: { id: r.to_id, name: r.to_name, type: r.to_type },
  }));
  const incoming = db.prepare(`
    SELECT e.id, e.type, e.weight, e.created_at, e.last_seen_at, f.id as from_id, f.name as from_name, f.type as from_type
    FROM edges e JOIN entities f ON f.id = e.from_id
    WHERE e.to_id = ? ORDER BY e.last_seen_at DESC
  `).all(entity.id).map(r => ({
    id: r.id, type: r.type, weight: r.weight,
    created_at: new Date(r.created_at).toISOString(),
    last_seen_at: new Date(r.last_seen_at).toISOString(),
    from: { id: r.from_id, name: r.from_name, type: r.from_type },
  }));
  return { entity: entityRow(findEntityById(entity.id)), observations, outgoing, incoming };
}

function ftsEscape(q) {
  // FTS5 MATCH is sensitive to punctuation. Tokenize the query into bare words
  // and OR them together so a user-typed phrase doesn't blow up the parser.
  const words = q.toLowerCase().match(/[a-z0-9]+/g) ?? [];
  if (words.length === 0) return null;
  return words.map(w => `"${w}"`).join(" OR ");
}

function ftsSearch(query, limit) {
  const q = ftsEscape(query);
  if (!q) return [];
  try {
    return db.prepare(`
      SELECT fts.entity_id, fts.observation_id, fts.content,
             bm25(observations_fts) as rank
      FROM observations_fts fts
      WHERE observations_fts MATCH ?
      ORDER BY rank LIMIT ?
    `).all(q, limit);
  } catch {
    return [];
  }
}

async function embeddingSearch(query, limit, minSim = 0) {
  const rows = db.prepare("SELECT entity_id, vector FROM embeddings").all();
  if (rows.length === 0) return [];
  const qvec = await embedText(query);
  const scored = [];
  for (const row of rows) {
    const v = bufferToVector(row.vector);
    const s = cosineSimilarity(qvec, v);
    if (s >= minSim) scored.push({ entity_id: row.entity_id, similarity: s });
  }
  scored.sort((a, b) => b.similarity - a.similarity);
  return scored.slice(0, limit);
}

async function handleSearch(args) {
  const limit = Math.max(1, Math.min(100, args.limit ?? 10));
  const ftsRows = ftsSearch(args.query, limit * 3);
  const embRows = await embeddingSearch(args.query, limit * 3);

  // Reciprocal Rank Fusion — entity_id is the merge key.
  const scores = new Map();
  const snippets = new Map();
  ftsRows.forEach((r, i) => {
    const s = 1 / (RRF_K + i + 1);
    scores.set(r.entity_id, (scores.get(r.entity_id) ?? 0) + s);
    if (!snippets.has(r.entity_id)) snippets.set(r.entity_id, r.content);
  });
  embRows.forEach((r, i) => {
    const s = 1 / (RRF_K + i + 1);
    scores.set(r.entity_id, (scores.get(r.entity_id) ?? 0) + s);
  });
  const ranked = [...scores.entries()]
    .sort((a, b) => b[1] - a[1])
    .slice(0, limit);

  const results = [];
  for (const [entityId, score] of ranked) {
    const entity = findEntityById(entityId);
    if (!entity) continue;
    const snippet = snippets.get(entityId) ?? latestObservation(entityId);
    results.push({
      entity: entityRow(entity),
      rrf_score: score,
      snippet: snippet.length > 300 ? snippet.slice(0, 300) + "…" : snippet,
    });
  }
  return { query: args.query, count: results.length, results };
}

async function handleSemanticSearch(args) {
  const limit = Math.max(1, Math.min(100, args.limit ?? 10));
  const minSim = typeof args.minSimilarity === "number" ? args.minSimilarity : 0.3;
  const hits = await embeddingSearch(args.query, limit, minSim);
  const results = hits.map(h => {
    const entity = findEntityById(h.entity_id);
    if (!entity) return null;
    return {
      entity: entityRow(entity),
      similarity: h.similarity,
      snippet: latestObservation(h.entity_id).slice(0, 300),
    };
  }).filter(Boolean);
  return { query: args.query, count: results.length, results };
}

function handlePath(args) {
  const from = resolveEntity(args.from);
  if (!from) throw new Error(`from entity not found: ${args.from}`);
  const to = resolveEntity(args.to);
  if (!to) throw new Error(`to entity not found: ${args.to}`);
  const maxDepth = Math.max(1, Math.min(BFS_MAX_DEPTH, args.maxDepth ?? BFS_MAX_DEPTH));

  if (from.id === to.id) {
    return { found: true, depth: 0, nodes: [entityRow(from)], edges: [] };
  }
  // BFS over an undirected projection of the edge set.
  const queue = [[from.id, [from.id], []]];
  const visited = new Set([from.id]);
  const edgeStmt = db.prepare(`
    SELECT id, from_id, to_id, type, weight FROM edges
    WHERE from_id = ? OR to_id = ?
  `);
  while (queue.length > 0) {
    const [cur, nodePath, edgePath] = queue.shift();
    if (nodePath.length > maxDepth + 1) continue;
    const neighbors = edgeStmt.all(cur, cur);
    for (const e of neighbors) {
      const next = e.from_id === cur ? e.to_id : e.from_id;
      if (visited.has(next)) continue;
      const nextNodes = [...nodePath, next];
      const nextEdges = [...edgePath, { id: e.id, from: e.from_id, to: e.to_id, type: e.type, weight: e.weight }];
      if (next === to.id) {
        const nodes = nextNodes.map(id => entityRow(findEntityById(id)));
        return { found: true, depth: nextEdges.length, nodes, edges: nextEdges };
      }
      if (nextNodes.length <= maxDepth) {
        visited.add(next);
        queue.push([next, nextNodes, nextEdges]);
      }
    }
  }
  return { found: false, depth: null, nodes: [], edges: [] };
}

function handleNeighbors(args) {
  const start = resolveEntity(args.entity);
  if (!start) throw new Error(`Entity not found: ${args.entity}`);
  const hops = Math.max(1, Math.min(BFS_MAX_DEPTH, args.hops ?? 1));
  const typeFilter = Array.isArray(args.edgeTypes) && args.edgeTypes.length > 0
    ? new Set(args.edgeTypes) : null;

  const frontier = new Map();
  frontier.set(start.id, 0);
  const edgeStmt = db.prepare(`
    SELECT id, from_id, to_id, type, weight FROM edges
    WHERE from_id = ? OR to_id = ?
  `);
  let wave = [start.id];
  for (let depth = 1; depth <= hops; depth++) {
    const next = [];
    for (const cur of wave) {
      for (const e of edgeStmt.all(cur, cur)) {
        if (typeFilter && !typeFilter.has(e.type)) continue;
        const n = e.from_id === cur ? e.to_id : e.from_id;
        if (!frontier.has(n)) {
          frontier.set(n, depth);
          next.push(n);
        }
      }
    }
    wave = next;
    if (wave.length === 0) break;
  }
  frontier.delete(start.id);
  const results = [...frontier.entries()].map(([id, depth]) => ({
    entity: entityRow(findEntityById(id)),
    depth,
  })).sort((a, b) => a.depth - b.depth);
  return { start: entityRow(start), count: results.length, neighbors: results };
}

function handleDecay() {
  const cutoff = nowMs() - DECAY_CUTOFF_MS;
  const before = db.prepare("SELECT COUNT(*) as c FROM entities").get()?.c ?? 0;
  const decayed = db.prepare(
    "UPDATE entities SET importance = MAX(0, importance * ?) WHERE accessed_at < ?"
  ).run(DECAY_FACTOR, cutoff).changes;

  // Prune: importance<0.1 AND access_count<2 AND no incoming edges.
  const prunable = db.prepare(`
    SELECT e.id FROM entities e
    WHERE e.importance < ?
      AND e.access_count < ?
      AND NOT EXISTS (SELECT 1 FROM edges ed WHERE ed.to_id = e.id)
  `).all(PRUNE_IMPORTANCE_FLOOR, PRUNE_ACCESS_FLOOR);
  let pruned = 0;
  const deleteStmt = db.prepare("DELETE FROM entities WHERE id = ?");
  const deleteFts = db.prepare("DELETE FROM observations_fts WHERE entity_id = ?");
  const tx = db.transaction((rows) => {
    for (const r of rows) {
      deleteFts.run(r.id);
      deleteStmt.run(r.id);
      pruned++;
    }
  });
  tx(prunable);
  const after = db.prepare("SELECT COUNT(*) as c FROM entities").get()?.c ?? 0;
  return { before, after, decayed_count: decayed, pruned_count: pruned };
}

function handlePromote(args) {
  const entity = resolveEntity(args.entity);
  if (!entity) throw new Error(`Entity not found: ${args.entity}`);
  if (typeof args.delta !== "number") throw new Error("delta must be a number");
  const next = Math.max(0, Math.min(1, entity.importance + args.delta));
  db.prepare("UPDATE entities SET importance = ? WHERE id = ?").run(next, entity.id);
  return {
    entity: entityRow(findEntityById(entity.id)),
    previous_importance: entity.importance,
    new_importance: next,
  };
}

function handleStats() {
  const counts = {
    entities: db.prepare("SELECT COUNT(*) as c FROM entities").get()?.c ?? 0,
    observations: db.prepare("SELECT COUNT(*) as c FROM observations").get()?.c ?? 0,
    edges: db.prepare("SELECT COUNT(*) as c FROM edges").get()?.c ?? 0,
    embeddings: db.prepare("SELECT COUNT(*) as c FROM embeddings").get()?.c ?? 0,
  };
  const avg = db.prepare("SELECT AVG(importance) as a FROM entities").get()?.a ?? 0;
  const topAccessed = db.prepare(
    "SELECT id, name, type, access_count, importance FROM entities ORDER BY access_count DESC LIMIT 10"
  ).all();
  const topConnected = db.prepare(`
    SELECT e.id, e.name, e.type, e.importance,
           (SELECT COUNT(*) FROM edges ed WHERE ed.from_id = e.id OR ed.to_id = e.id) AS degree
    FROM entities e
    ORDER BY degree DESC LIMIT 10
  `).all();
  return {
    counts,
    avg_importance: avg,
    top_accessed: topAccessed,
    top_connected: topConnected,
  };
}

function handleExport() {
  const entities = db.prepare("SELECT * FROM entities").all();
  const observations = db.prepare("SELECT * FROM observations").all();
  const edges = db.prepare("SELECT * FROM edges").all();
  // Resolve edge endpoints to entity names so the export is merge-safe across databases
  // where ids differ but names align.
  const idToName = new Map(entities.map(e => [e.id, e.name]));
  return {
    version: 1,
    exported_at: new Date().toISOString(),
    entities: entities.map(e => ({
      name: e.name, type: e.type,
      created_at: e.created_at, accessed_at: e.accessed_at,
      access_count: e.access_count, importance: e.importance,
    })),
    observations: observations.map(o => ({
      entity_name: idToName.get(o.entity_id),
      content: o.content, source: o.source,
      confidence: o.confidence, created_at: o.created_at,
    })).filter(o => o.entity_name),
    edges: edges.map(e => ({
      from_name: idToName.get(e.from_id),
      to_name: idToName.get(e.to_id),
      type: e.type, weight: e.weight,
      created_at: e.created_at, last_seen_at: e.last_seen_at,
    })).filter(e => e.from_name && e.to_name),
  };
}

async function handleImport(args) {
  const data = args.data;
  if (!data || typeof data !== "object") throw new Error("data must be an export object");
  const ents = Array.isArray(data.entities) ? data.entities : [];
  const obs = Array.isArray(data.observations) ? data.observations : [];
  const edgs = Array.isArray(data.edges) ? data.edges : [];

  const touched = new Set();
  let entitiesInserted = 0, entitiesUpdated = 0;
  for (const e of ents) {
    if (!e.name || !e.type) continue;
    validateEntityName(e.name);
    const existing = findEntityByName(e.name);
    const t = nowMs();
    if (existing) {
      db.prepare("UPDATE entities SET type = ?, accessed_at = ? WHERE id = ?")
        .run(e.type, t, existing.id);
      touched.add(existing.id);
      entitiesUpdated++;
    } else {
      const id = randomUUID();
      const importance = typeof e.importance === "number" ? Math.max(0, Math.min(1, e.importance)) : 0.5;
      db.prepare(`INSERT INTO entities (id, name, type, created_at, accessed_at, access_count, importance)
                  VALUES (?, ?, ?, ?, ?, ?, ?)`)
        .run(id, e.name, e.type, e.created_at ?? t, e.accessed_at ?? t, e.access_count ?? 0, importance);
      touched.add(id);
      entitiesInserted++;
    }
  }

  let observationsInserted = 0;
  for (const o of obs) {
    if (!o.entity_name || !o.content) continue;
    try { validateObservation(o.content); } catch { continue; }
    const entity = findEntityByName(o.entity_name);
    if (!entity) continue;
    const id = randomUUID();
    const t = o.created_at ?? nowMs();
    db.prepare(`INSERT INTO observations (id, entity_id, content, source, confidence, created_at)
                VALUES (?, ?, ?, ?, ?, ?)`)
      .run(id, entity.id, o.content, o.source ?? null, o.confidence ?? 1.0, t);
    db.prepare(`INSERT INTO observations_fts (rowid, content, entity_id, observation_id)
                VALUES ((SELECT COALESCE(MAX(rowid),0)+1 FROM observations_fts), ?, ?, ?)`)
      .run(o.content, entity.id, id);
    touched.add(entity.id);
    observationsInserted++;
  }

  let edgesInserted = 0, edgesUpdated = 0;
  for (const e of edgs) {
    if (!e.from_name || !e.to_name || !e.type) continue;
    const from = findEntityByName(e.from_name);
    const to = findEntityByName(e.to_name);
    if (!from || !to) continue;
    const existing = db.prepare("SELECT id FROM edges WHERE from_id = ? AND to_id = ? AND type = ?")
      .get(from.id, to.id, e.type);
    const t = nowMs();
    if (existing) {
      db.prepare("UPDATE edges SET last_seen_at = ?, weight = ? WHERE id = ?")
        .run(t, e.weight ?? 1.0, existing.id);
      edgesUpdated++;
    } else {
      const id = randomUUID();
      db.prepare(`INSERT INTO edges (id, from_id, to_id, type, weight, created_at, last_seen_at)
                  VALUES (?, ?, ?, ?, ?, ?, ?)`)
        .run(id, from.id, to.id, e.type, e.weight ?? 1.0, e.created_at ?? t, e.last_seen_at ?? t);
      edgesInserted++;
    }
  }

  // Re-embed every touched entity so semantic search reflects the imported content.
  for (const id of touched) {
    const entity = findEntityById(id);
    if (entity) {
      try { await reembedEntity(entity); } catch { /* embedder may not be ready; skip silently */ }
    }
  }

  return {
    entities_inserted: entitiesInserted,
    entities_updated: entitiesUpdated,
    observations_inserted: observationsInserted,
    edges_inserted: edgesInserted,
    edges_updated: edgesUpdated,
    reembedded: touched.size,
  };
}

const server = new Server(
  { name: "memory-graph-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } }
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args = {} } = req.params;
  try {
    openDatabase();
    switch (name) {
      case "mem_upsert_entity": return { content: [argText(await handleUpsertEntity(args))] };
      case "mem_add_observation": return { content: [argText(await handleAddObservation(args))] };
      case "mem_link": return { content: [argText(handleLink(args))] };
      case "mem_unlink": return { content: [argText(handleUnlink(args))] };
      case "mem_delete_entity": return { content: [argText(handleDeleteEntity(args))] };
      case "mem_get": return { content: [argText(handleGet(args))] };
      case "mem_search": return { content: [argText(await handleSearch(args))] };
      case "mem_semantic_search": return { content: [argText(await handleSemanticSearch(args))] };
      case "mem_path": return { content: [argText(handlePath(args))] };
      case "mem_neighbors": return { content: [argText(handleNeighbors(args))] };
      case "mem_decay": return { content: [argText(handleDecay())] };
      case "mem_promote": return { content: [argText(handlePromote(args))] };
      case "mem_stats": return { content: [argText(handleStats())] };
      case "mem_export": return { content: [argText(handleExport())] };
      case "mem_import": return { content: [argText(await handleImport(args))] };
      default: return errText(`Unknown tool: ${name}`);
    }
  } catch (err) {
    return errText(err?.message ?? String(err));
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
