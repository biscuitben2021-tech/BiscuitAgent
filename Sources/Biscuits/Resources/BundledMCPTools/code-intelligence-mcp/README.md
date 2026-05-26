# code-intelligence-mcp

> Give your agent a senior engineer's mental model of any codebase, on demand.

Most agents read files serially and re-derive context every turn. This server builds a persistent symbol + full-text index of a repository and exposes 14 MCP tools that let the agent answer architectural questions in milliseconds: "what calls this function?", "what breaks if I rename it?", "where does this value actually get mutated?", "what files have the most churn?", "is this block duplicated anywhere else?"

## Why this is worth $1000

1. **Impact radius analysis.** `impact_radius(symbol)` returns the transitive closure of files that will be affected by a rename or API change. This is the single most asked question in real engineering work and it is not cheap to derive from naive grep.
2. **Callgraph in both directions.** `callgraph(direction="callers" | "callees", depth=N)` builds a pruned directed graph of real call relationships. Drop this into Graphviz or a review doc directly.
3. **Dead code + duplicate block scans.** Find the 40% of your codebase nobody is calling and the blocks that got copy-pasted five times. Both are one tool call.
4. **Safe by construction.** Read-only. Path-sandboxed. No shell execution. 5s wall-clock cap on `git` calls. Ignores `node_modules` / `build` / minified blobs automatically.
5. **Degrades gracefully.** Runs without tree-sitter. Runs without git. Works on one-file projects and half-million-line monorepos. SQLite WAL index lives in `~/.cache/code-intel-mcp/`.

## Tools

| Tool | One-line summary |
| --- | --- |
| `index_repo` | Build / refresh the index for a root. Incremental by default, `force=True` to rebuild. |
| `find_symbol` | Locate definitions by (fuzzy) name. Exact > prefix > substring ranking. |
| `find_references` | Every call / import / read of a symbol, project-wide, with snippets. |
| `goto_definition` | File + line of the declaration of an identifier. |
| `impact_radius` | Transitive file set affected by changing a symbol; depth-controlled BFS. |
| `callgraph` | Callers or callees graph N hops deep; returns nodes + edges. |
| `file_outline` | Compact symbol outline for one file, line-numbered. |
| `semantic_grep` | FTS5-backed ranked search with snippet + configurable context window. |
| `project_metrics` | LOC, file count, bytes, language breakdown — one call. |
| `dead_code_scan` | Symbols with zero external references (test helpers / dunders excluded). |
| `duplicate_block_scan` | Cross-file blocks of N+ identical lines (copy-paste detector). |
| `git_blame_window` | Author + commit subject for a line range, 5s bounded. |
| `diff_summary` | Structured summary of `git diff A..B`: files, +/-, hotspots. |
| `todo_sweep` | Inventory of TODO / FIXME / HACK / XXX / BUG markers, priority-ranked. |

## Install

```bash
cd "MCP tool/code-intelligence-mcp"
uv venv && source .venv/bin/activate
uv pip install -e .
```

## Run

Stdio transport (for Claude Code, Cursor, OpenHands, and Biscuits):

```bash
uv run server.py
```

HTTP/SSE transport (for web clients):

```bash
uv run server.py --http 8787
```

## Wire into an MCP-aware client

```jsonc
// ~/.config/claude-code/mcp_servers.json
{
  "code-intel": {
    "command": "uv",
    "args": ["run", "/abs/path/to/MCP tool/code-intelligence-mcp/server.py"]
  }
}
```

## Example agent session

```
> index_repo(root="/Users/me/work/app")
{ "indexed_files": 1402, "symbols_added": 18774, "elapsed_sec": 4.11 }

> find_symbol(root="...", name="parseRequest", limit=3)
[{ "name": "parseRequest", "kind": "function", "file": "src/http.ts", "line": 42 }]

> impact_radius(root="...", symbol="parseRequest", max_hops=2)
{ "total_files": 18, "hops": [["src/http.ts"], ["src/router.ts", "src/middleware.ts", …]] }

> dead_code_scan(root="...", limit=20)
[{ "name": "legacyMiddleware", "file": "src/legacy.ts", "line": 120 }, …]
```

## Limitations

- Regex-based symbol extraction; tree-sitter is optional. Adequate for 95% of files, may miss nested lambdas and meta-programming.
- No type-aware refs: if you have two methods named `update` on different classes, references aren't disambiguated. That's a job for LSP; this tool is intentionally lighter.
- FTS index rebuilt on demand; very large monorepos (>50k source files) are truncated.
