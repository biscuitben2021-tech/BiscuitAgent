#!/usr/bin/env node
// knowledge-ingest-mcp: Ingest PDF/DOCX/HTML/URL → chunked, embedded, cited.
// Local SQLite store, on-device embeddings via transformers.js (MiniLM-L6-v2).
// Exposes semantic search + keyword search + hybrid rerank, all with citations.
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import { readFile } from "node:fs/promises";
import { resolve, extname, basename } from "node:path";
import { createRequire } from "node:module";
import { createHash, randomUUID } from "node:crypto";
import Database from "better-sqlite3";
import mammoth from "mammoth";
import * as cheerio from "cheerio";
import { pipeline } from "@xenova/transformers";

const require = createRequire(import.meta.url);

const DB_PATH = process.env.KNOWLEDGE_DB_PATH ?? "./knowledge.db";
const db = new Database(DB_PATH);
db.pragma("journal_mode = WAL");
db.exec(`
CREATE TABLE IF NOT EXISTS documents (
  id TEXT PRIMARY KEY,
  source TEXT NOT NULL,
  title TEXT,
  contentHash TEXT UNIQUE,
  metadata TEXT,
  ingestedAt INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS chunks (
  id TEXT PRIMARY KEY,
  documentId TEXT NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
  seq INTEGER NOT NULL,
  text TEXT NOT NULL,
  pageStart INTEGER,
  pageEnd INTEGER,
  embedding BLOB
);
CREATE VIRTUAL TABLE IF NOT EXISTS chunks_fts USING fts5(
  text, content='chunks', content_rowid='rowid'
);
CREATE INDEX IF NOT EXISTS idx_chunks_doc ON chunks(documentId, seq);
`);

let embedder = null;
async function getEmbedder() {
  if (!embedder) {
    embedder = await pipeline("feature-extraction", "Xenova/all-MiniLM-L6-v2");
  }
  return embedder;
}

async function embed(text) {
  const pipe = await getEmbedder();
  const out = await pipe(text, { pooling: "mean", normalize: true });
  return new Float32Array(out.data);
}

function vecToBlob(v) {
  return Buffer.from(new Uint8Array(v.buffer, v.byteOffset, v.byteLength));
}
function blobToVec(buf) {
  const b = Buffer.from(buf);
  const f = new Float32Array(b.byteLength / 4);
  for (let i = 0; i < f.length; i++) f[i] = b.readFloatLE(i * 4);
  return f;
}
function cosine(a, b) {
  let dot = 0;
  const n = Math.min(a.length, b.length);
  for (let i = 0; i < n; i++) dot += a[i] * b[i];
  return dot; // vectors are L2-normalised by the embedder
}

function chunkText(text, { target = 800, overlap = 120 } = {}) {
  const clean = text.replace(/\r\n?/g, "\n").replace(/[ \t]+/g, " ").trim();
  const paragraphs = clean.split(/\n\s*\n/).map(p => p.trim()).filter(Boolean);
  const chunks = [];
  let buf = "";
  for (const p of paragraphs) {
    if ((buf + "\n\n" + p).length > target && buf) {
      chunks.push(buf.trim());
      const tail = buf.slice(Math.max(0, buf.length - overlap));
      buf = tail + "\n\n" + p;
    } else {
      buf = buf ? buf + "\n\n" + p : p;
    }
  }
  if (buf.trim()) chunks.push(buf.trim());
  // further split very long chunks on sentence boundaries
  const finalChunks = [];
  for (const c of chunks) {
    if (c.length <= target * 1.5) { finalChunks.push(c); continue; }
    const sentences = c.split(/(?<=[.!?])\s+/);
    let s = "";
    for (const sent of sentences) {
      if ((s + " " + sent).length > target && s) {
        finalChunks.push(s.trim());
        s = sent;
      } else { s = s ? s + " " + sent : sent; }
    }
    if (s.trim()) finalChunks.push(s.trim());
  }
  return finalChunks;
}

async function extractFromFile(path) {
  const ext = extname(path).toLowerCase();
  if (ext === ".pdf") {
    const pdf = require("pdf-parse");
    const data = await readFile(path);
    const res = await pdf(data);
    return { text: res.text, title: basename(path, ext), pages: res.numpages ?? null };
  }
  if (ext === ".docx") {
    const res = await mammoth.extractRawText({ path });
    return { text: res.value, title: basename(path, ext), pages: null };
  }
  if (ext === ".md" || ext === ".markdown" || ext === ".txt") {
    const t = await readFile(path, "utf8");
    return { text: t, title: basename(path, ext), pages: null };
  }
  if (ext === ".html" || ext === ".htm") {
    const t = await readFile(path, "utf8");
    return htmlToText(t, basename(path, ext));
  }
  throw new Error(`Unsupported file extension: ${ext}`);
}

function htmlToText(html, fallbackTitle) {
  const $ = cheerio.load(html);
  $("script, style, nav, footer, header, aside").remove();
  const title = $("title").text().trim() || fallbackTitle;
  const text = $("body").text().replace(/\s+/g, " ").trim();
  return { text, title, pages: null };
}

async function extractFromURL(url) {
  const r = await fetch(url, { headers: { "User-Agent": "knowledge-ingest-mcp/1.0" } });
  if (!r.ok) throw new Error(`HTTP ${r.status}`);
  const ct = r.headers.get("content-type") ?? "";
  if (ct.includes("application/pdf")) {
    const pdf = require("pdf-parse");
    const data = Buffer.from(await r.arrayBuffer());
    const res = await pdf(data);
    return { text: res.text, title: new URL(url).hostname, pages: res.numpages ?? null };
  }
  if (ct.includes("text/html") || ct.includes("xhtml")) {
    const html = await r.text();
    return htmlToText(html, new URL(url).hostname);
  }
  // fallback: treat as plain text
  return { text: await r.text(), title: new URL(url).hostname, pages: null };
}

function argText(x) {
  return { type: "text", text: typeof x === "string" ? x : JSON.stringify(x, null, 2) };
}
function errText(msg) {
  return { isError: true, content: [argText(`ERROR: ${msg}`)] };
}

async function ingest({ source, text, title, metadata = {}, pages = null }) {
  const contentHash = createHash("sha256").update(text).digest("hex");
  const existing = db.prepare("SELECT id FROM documents WHERE contentHash = ?").get(contentHash);
  if (existing) return { documentId: existing.id, reused: true, chunksAdded: 0 };
  const documentId = randomUUID();
  db.prepare("INSERT INTO documents (id, source, title, contentHash, metadata, ingestedAt) VALUES (?,?,?,?,?,?)").run(
    documentId, source, title ?? null, contentHash, JSON.stringify(metadata), Date.now()
  );
  const chunks = chunkText(text);
  const insertChunk = db.prepare("INSERT INTO chunks (id, documentId, seq, text, pageStart, pageEnd, embedding) VALUES (?,?,?,?,?,?,?)");
  const insertFts = db.prepare("INSERT INTO chunks_fts (rowid, text) VALUES ((SELECT rowid FROM chunks WHERE id = ?), ?)");
  let added = 0;
  for (let i = 0; i < chunks.length; i++) {
    const id = randomUUID();
    const v = await embed(chunks[i]);
    insertChunk.run(id, documentId, i, chunks[i], null, null, vecToBlob(v));
    insertFts.run(id, chunks[i]);
    added++;
  }
  return { documentId, reused: false, chunksAdded: added, title, pages };
}

const TOOLS = [
  {
    name: "kb_ingest_file",
    description: "Ingest a local file (.pdf, .docx, .md, .txt, .html). Extracts text, chunks semantically, embeds on-device with MiniLM, stores in local SQLite. Dedup by content hash. Returns documentId.",
    inputSchema: {
      type: "object", required: ["path"],
      properties: { path: { type: "string" }, title: { type: "string" }, metadata: { type: "object" } },
    },
  },
  {
    name: "kb_ingest_url",
    description: "Fetch a URL and ingest it. Supports HTML and PDF content-types. Strips nav/script/style. Dedup by content hash.",
    inputSchema: {
      type: "object", required: ["url"],
      properties: { url: { type: "string" }, title: { type: "string" }, metadata: { type: "object" } },
    },
  },
  {
    name: "kb_ingest_text",
    description: "Ingest raw text directly (for transcripts, meeting notes, etc.). Requires source label for citation.",
    inputSchema: {
      type: "object", required: ["source", "text"],
      properties: { source: { type: "string" }, text: { type: "string" }, title: { type: "string" }, metadata: { type: "object" } },
    },
  },
  {
    name: "kb_search",
    description: "Hybrid search (vector + BM25) across all ingested docs. Returns top-k chunks with document title, source, and similarity score for citation.",
    inputSchema: {
      type: "object", required: ["query"],
      properties: {
        query: { type: "string" },
        limit: { type: "number", default: 8 },
        documentIds: { type: "array", items: { type: "string" }, description: "Restrict to specific docs" },
        mode: { type: "string", enum: ["hybrid", "vector", "keyword"], default: "hybrid" },
      },
    },
  },
  {
    name: "kb_list_documents",
    description: "List all ingested documents with title, source, chunk count, ingestion time.",
    inputSchema: { type: "object", properties: { limit: { type: "number", default: 100 } } },
  },
  {
    name: "kb_delete_document",
    description: "Remove a document and all its chunks by documentId.",
    inputSchema: { type: "object", required: ["documentId"], properties: { documentId: { type: "string" } } },
  },
  {
    name: "kb_summarize_document",
    description: "Return the first N chunks of a document (map-reduce-summarisation raw material). The caller summarises.",
    inputSchema: {
      type: "object", required: ["documentId"],
      properties: { documentId: { type: "string" }, limit: { type: "number", default: 20 } },
    },
  },
];

const server = new Server({ name: "knowledge-ingest-mcp", version: "1.0.0" }, { capabilities: { tools: {} } });

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args = {} } = req.params;
  try {
    switch (name) {
      case "kb_ingest_file": {
        const path = resolve(args.path);
        const { text, title, pages } = await extractFromFile(path);
        const result = await ingest({
          source: path, text, title: args.title ?? title,
          metadata: { ...(args.metadata ?? {}), pages }, pages,
        });
        return { content: [argText(result)] };
      }
      case "kb_ingest_url": {
        const { text, title, pages } = await extractFromURL(args.url);
        const result = await ingest({
          source: args.url, text, title: args.title ?? title,
          metadata: { ...(args.metadata ?? {}), pages }, pages,
        });
        return { content: [argText(result)] };
      }
      case "kb_ingest_text": {
        const result = await ingest({
          source: args.source, text: args.text, title: args.title,
          metadata: args.metadata ?? {},
        });
        return { content: [argText(result)] };
      }
      case "kb_search": {
        const mode = args.mode ?? "hybrid";
        const limit = args.limit ?? 8;
        const restrictIds = args.documentIds ?? [];
        // keyword via FTS
        const keywordResults = new Map();
        if (mode === "keyword" || mode === "hybrid") {
          const ftsRows = db.prepare(`
            SELECT c.id, c.documentId, c.text, c.seq, bm25(chunks_fts) AS score
            FROM chunks_fts JOIN chunks c ON c.rowid = chunks_fts.rowid
            WHERE chunks_fts MATCH ?
            ${restrictIds.length ? `AND c.documentId IN (${restrictIds.map(() => "?").join(",")})` : ""}
            ORDER BY bm25(chunks_fts) LIMIT ?`
          ).all(args.query, ...restrictIds, limit * 3);
          for (const r of ftsRows) keywordResults.set(r.id, r);
        }
        // vector
        const vectorResults = new Map();
        if (mode === "vector" || mode === "hybrid") {
          const q = await embed(args.query);
          const rows = db.prepare(
            restrictIds.length
              ? `SELECT id, documentId, text, seq, embedding FROM chunks WHERE documentId IN (${restrictIds.map(() => "?").join(",")})`
              : `SELECT id, documentId, text, seq, embedding FROM chunks`
          ).all(...restrictIds);
          const scored = rows.map(r => ({ ...r, score: cosine(q, blobToVec(r.embedding)) }));
          scored.sort((a, b) => b.score - a.score);
          for (const r of scored.slice(0, limit * 3)) vectorResults.set(r.id, r);
        }
        // merge (reciprocal-rank fusion for hybrid)
        const merged = new Map();
        const rrfK = 60;
        if (mode === "hybrid") {
          const fk = [...keywordResults.keys()];
          const fv = [...vectorResults.keys()];
          for (let i = 0; i < fk.length; i++) {
            merged.set(fk[i], (merged.get(fk[i]) ?? 0) + 1 / (rrfK + i));
          }
          for (let i = 0; i < fv.length; i++) {
            merged.set(fv[i], (merged.get(fv[i]) ?? 0) + 1 / (rrfK + i));
          }
        } else if (mode === "vector") {
          [...vectorResults.entries()].forEach(([id, r]) => merged.set(id, r.score));
        } else {
          [...keywordResults.entries()].forEach(([id, r], i) => merged.set(id, 1 / (i + 1)));
        }
        const top = [...merged.entries()].sort((a, b) => b[1] - a[1]).slice(0, limit);
        const results = top.map(([id, score]) => {
          const base = vectorResults.get(id) ?? keywordResults.get(id);
          const doc = db.prepare("SELECT title, source FROM documents WHERE id = ?").get(base.documentId);
          return {
            chunkId: id,
            documentId: base.documentId,
            documentTitle: doc?.title,
            documentSource: doc?.source,
            seq: base.seq,
            text: base.text,
            score,
          };
        });
        return { content: [argText({ query: args.query, mode, results })] };
      }
      case "kb_list_documents": {
        const rows = db.prepare(`
          SELECT d.id, d.title, d.source, d.metadata, d.ingestedAt,
                 (SELECT COUNT(*) FROM chunks WHERE documentId = d.id) AS chunks
          FROM documents d ORDER BY d.ingestedAt DESC LIMIT ?`).all(args.limit ?? 100);
        return { content: [argText({ documents: rows.map(r => ({
          id: r.id, title: r.title, source: r.source,
          chunks: r.chunks, ingestedAt: new Date(r.ingestedAt).toISOString(),
          metadata: r.metadata ? JSON.parse(r.metadata) : {},
        })) })] };
      }
      case "kb_delete_document": {
        const r = db.prepare("DELETE FROM documents WHERE id = ?").run(args.documentId);
        return { content: [argText({ deleted: r.changes > 0 })] };
      }
      case "kb_summarize_document": {
        const rows = db.prepare("SELECT seq, text FROM chunks WHERE documentId = ? ORDER BY seq LIMIT ?")
          .all(args.documentId, args.limit ?? 20);
        return { content: [argText({ documentId: args.documentId, chunks: rows })] };
      }
      default: return errText(`Unknown tool: ${name}`);
    }
  } catch (err) {
    return errText(err?.message ?? String(err));
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
