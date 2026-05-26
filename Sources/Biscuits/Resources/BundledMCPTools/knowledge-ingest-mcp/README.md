# knowledge-ingest-mcp

Production-grade knowledge-base MCP server. Ingest PDFs, DOCX, HTML, and raw text once; query them with hybrid semantic + keyword search and get back passages with precise citations. Everything runs locally — no cloud embeddings API, no data egress.

## Tools
- `kb_ingest_file` — parse a PDF / DOCX / HTML / MD / TXT file, chunk it semantically, embed, and index
- `kb_ingest_url` — fetch a URL, extract the main readable content via cheerio, then ingest
- `kb_ingest_text` — ingest a raw string (transcripts, notes, meeting minutes)
- `kb_search` — hybrid retrieval: BM25 (FTS5) + cosine (MiniLM-L6-v2 embeddings), merged via Reciprocal Rank Fusion, returns passages + citations
- `kb_list_documents` — inventory the KB with chunk counts and ingestion timestamps
- `kb_delete_document` — remove a document and all its chunks + embeddings
- `kb_summarize_document` — return the top-ranked chunks for a document as a skim-read summary

## How it works
- **Chunking:** semantic boundary splitter targeting ~800 chars with 120-char overlap; never splits mid-sentence unless a sentence exceeds the budget.
- **Embeddings:** `@xenova/transformers` running `Xenova/all-MiniLM-L6-v2` in-process. 384-dim vectors, L2-normalised, stored as Float32 blobs in SQLite.
- **Keyword index:** SQLite FTS5 virtual table over chunk text with porter tokenizer.
- **Hybrid search:** Reciprocal Rank Fusion (k=60) over the BM25 ranking and the cosine-similarity ranking. More robust than either signal alone — vector search handles paraphrase, FTS handles rare terms / proper nouns / numeric literals.
- **Storage:** single SQLite database at `$KB_DB_PATH` (default `./kb.sqlite`). Portable, inspectable, versionable.

## Run
```bash
npm install
node src/index.js
```

First run downloads the MiniLM model (~25 MB) to the transformers.js cache directory. Subsequent runs are offline.

## Why it matters
Every LLM agent is bottlenecked by context. Without a knowledge base, the agent re-reads the same docs every turn, truncates long manuals, and hallucinates page numbers. With this server connected, the agent ingests a 400-page handbook once and retrieves the three paragraphs that actually answer the user's question — with citations. One integration turns the agent into a custom RAG system that would otherwise take a team weeks to build and a paid vendor (Pinecone + OpenAI embeddings + custom chunker) meaningful ongoing cost. Ideal for corporate handbooks, legal corpora, research literature, personal Obsidian/notes vaults, and any workflow where "does it say X anywhere in these documents?" is the hot-path question.

## Notes
All processing is local. No document bytes leave the host. The embedding model runs on CPU via ONNX Runtime; on a modern laptop a 400-page PDF ingests in ~2-3 minutes and queries complete in under 200 ms. For bigger corpora, swap `Xenova/all-MiniLM-L6-v2` for `Xenova/bge-base-en-v1.5` in `src/index.js` (higher quality, ~3x slower).
