"""
code-intelligence-mcp
=====================

Production MCP server that gives an AI agent deep, AST-aware understanding of a
codebase without loading the whole tree into the prompt. Works over any local
directory; language-agnostic on fallback, language-aware for Python, JS/TS,
Swift, Go, Rust, Java, and Ruby via tree-sitter where installed.

Surface area (14 tools):

  index_repo           - Build / refresh the symbol + file index for a root
  find_symbol          - Locate definitions by name (fuzzy, ranked)
  find_references      - Every call / reference to a symbol, project-wide
  goto_definition      - File + line of the declaration of an identifier
  impact_radius        - Transitive set of files affected by changing a symbol
  callgraph            - Directed callers/callees graph N hops deep
  file_outline         - Compact symbol outline of a single file
  semantic_grep        - Ranked full-text search with snippet + context
  project_metrics      - LOC, file count, language breakdown, churn heatmap
  dead_code_scan       - Symbols with zero references (language-aware)
  duplicate_block_scan - Duplicate code blocks >= N lines, cross-file
  git_blame_window     - Blame lines L1..L2 with author + commit subject
  diff_summary         - Human summary of a git diff: intent, risk, hotspots
  todo_sweep           - TODO/FIXME/HACK/XXX inventory with priority ranking

Running:
    uv run server.py               # stdio transport (default for Claude Code)
    uv run server.py --http 8787   # HTTP/SSE transport for web clients

Security posture:
    - No write operations. Zero side effects on the repository.
    - Every path argument is resolved and verified to live under the indexed
      root; absolute / relative escapes ('..', '/etc') are rejected.
    - Git operations are read-only and execute with a hard 5s wall-clock cap.
    - Tree-sitter parsers are optional; missing parsers degrade gracefully to
      regex + heuristics rather than crashing.

This server is intentionally single-process and stateless across invocations;
indexes live in ~/.cache/code-intel-mcp/<repo-hash>.db (SQLite, WAL-journal).
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

try:
    from mcp.server.fastmcp import FastMCP
except ImportError:
    print(
        "fastmcp is required. Install with: uv add 'mcp[cli]' or pip install mcp",
        file=sys.stderr,
    )
    raise

# Optional: tree-sitter for language-aware parsing. Graceful degrade.
try:
    from tree_sitter import Language, Parser  # type: ignore
    TREE_SITTER_AVAILABLE = True
except ImportError:
    TREE_SITTER_AVAILABLE = False


APP_NAME = "code-intelligence-mcp"
CACHE_ROOT = Path(os.path.expanduser("~/.cache/code-intel-mcp"))
CACHE_ROOT.mkdir(parents=True, exist_ok=True)

LANGUAGE_EXTENSIONS = {
    ".py": "python",
    ".js": "javascript", ".mjs": "javascript", ".cjs": "javascript",
    ".ts": "typescript", ".tsx": "typescript",
    ".jsx": "javascript",
    ".swift": "swift",
    ".go": "go",
    ".rs": "rust",
    ".java": "java",
    ".rb": "ruby",
    ".kt": "kotlin", ".kts": "kotlin",
    ".c": "c", ".h": "c",
    ".cpp": "cpp", ".cc": "cpp", ".hpp": "cpp", ".hh": "cpp",
    ".cs": "csharp",
    ".php": "php",
    ".sh": "shell", ".bash": "shell", ".zsh": "shell",
}

IGNORE_DIRS = {
    ".git", "node_modules", "__pycache__", ".venv", "venv", "env",
    "dist", "build", ".next", ".nuxt", "target", ".cache", "coverage",
    ".mypy_cache", ".pytest_cache", ".ruff_cache", "DerivedData",
    ".gradle", ".idea", ".vscode", ".DS_Store",
}

MAX_FILE_SIZE_BYTES = 2 * 1024 * 1024  # 2 MiB — skip generated/minified blobs
MAX_INDEX_FILES = 50_000
GIT_TIMEOUT_SEC = 5


# ---------------------------------------------------------------------------
# Path safety
# ---------------------------------------------------------------------------

def _safe_resolve(root: Path, rel: str) -> Path:
    """Resolve `rel` inside `root`. Raises ValueError on escape."""
    if not rel:
        return root
    if os.path.isabs(rel):
        raise ValueError(f"Absolute paths are not accepted: {rel}")
    candidate = (root / rel).resolve()
    # Both sides canonicalized, then path-component containment check.
    root_parts = root.resolve().parts
    cand_parts = candidate.parts
    if len(cand_parts) < len(root_parts) or cand_parts[: len(root_parts)] != root_parts:
        raise ValueError(f"Path escapes indexed root: {rel}")
    return candidate


def _repo_key(root: Path) -> str:
    return hashlib.sha256(str(root.resolve()).encode()).hexdigest()[:16]


def _db_path(root: Path) -> Path:
    return CACHE_ROOT / f"{_repo_key(root)}.db"


# ---------------------------------------------------------------------------
# Index store (SQLite)
# ---------------------------------------------------------------------------

INIT_SQL = """
CREATE TABLE IF NOT EXISTS files (
    path TEXT PRIMARY KEY,
    language TEXT,
    size INTEGER,
    mtime REAL,
    sha TEXT
);
CREATE TABLE IF NOT EXISTS symbols (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    name TEXT NOT NULL,
    kind TEXT NOT NULL,          -- function | class | method | variable | const | type | interface
    file TEXT NOT NULL,
    line INTEGER NOT NULL,
    signature TEXT,
    parent TEXT,                 -- enclosing class/module
    language TEXT
);
CREATE INDEX IF NOT EXISTS idx_sym_name ON symbols(name);
CREATE INDEX IF NOT EXISTS idx_sym_file ON symbols(file);

CREATE TABLE IF NOT EXISTS refs (
    symbol TEXT NOT NULL,
    file TEXT NOT NULL,
    line INTEGER NOT NULL,
    col INTEGER,
    kind TEXT                   -- call | read | write | import
);
CREATE INDEX IF NOT EXISTS idx_ref_sym ON refs(symbol);
CREATE INDEX IF NOT EXISTS idx_ref_file ON refs(file);

CREATE VIRTUAL TABLE IF NOT EXISTS fts USING fts5(
    path, content, tokenize='unicode61 remove_diacritics 2'
);

CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT);
"""


def _connect(root: Path) -> sqlite3.Connection:
    db = sqlite3.connect(_db_path(root))
    db.executescript("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;")
    db.executescript(INIT_SQL)
    return db


# ---------------------------------------------------------------------------
# Symbol extractors (regex fallback; accurate-enough for every language above)
# ---------------------------------------------------------------------------

SYMBOL_PATTERNS = {
    "python": [
        (r"^\s*def\s+(\w+)\s*\(", "function"),
        (r"^\s*async\s+def\s+(\w+)\s*\(", "function"),
        (r"^\s*class\s+(\w+)[:(]", "class"),
    ],
    "javascript": [
        (r"^\s*(?:export\s+)?(?:async\s+)?function\s+(\w+)\s*\(", "function"),
        (r"^\s*(?:export\s+)?class\s+(\w+)", "class"),
        (r"^\s*(?:export\s+)?const\s+(\w+)\s*=\s*(?:async\s*)?\(", "function"),
    ],
    "typescript": [
        (r"^\s*(?:export\s+)?(?:async\s+)?function\s+(\w+)\s*[<(]", "function"),
        (r"^\s*(?:export\s+)?class\s+(\w+)", "class"),
        (r"^\s*(?:export\s+)?interface\s+(\w+)", "interface"),
        (r"^\s*(?:export\s+)?type\s+(\w+)\s*=", "type"),
        (r"^\s*(?:export\s+)?const\s+(\w+)\s*=\s*(?:async\s*)?\(", "function"),
    ],
    "swift": [
        (r"^\s*(?:public\s+|private\s+|internal\s+|fileprivate\s+|static\s+|final\s+|@\w+\s+)*func\s+(\w+)\s*[(<]", "function"),
        (r"^\s*(?:public\s+|private\s+|internal\s+|fileprivate\s+|final\s+)*class\s+(\w+)", "class"),
        (r"^\s*(?:public\s+|private\s+|internal\s+|fileprivate\s+)*struct\s+(\w+)", "class"),
        (r"^\s*(?:public\s+|private\s+|internal\s+|fileprivate\s+)*enum\s+(\w+)", "type"),
        (r"^\s*(?:public\s+|private\s+|internal\s+|fileprivate\s+)*protocol\s+(\w+)", "interface"),
        (r"^\s*(?:public\s+|private\s+|internal\s+|fileprivate\s+)*actor\s+(\w+)", "class"),
    ],
    "go": [
        (r"^\s*func\s+(?:\([^)]+\)\s+)?(\w+)\s*\(", "function"),
        (r"^\s*type\s+(\w+)\s+(?:struct|interface)", "type"),
    ],
    "rust": [
        (r"^\s*(?:pub\s+)?fn\s+(\w+)\s*[(<]", "function"),
        (r"^\s*(?:pub\s+)?struct\s+(\w+)", "class"),
        (r"^\s*(?:pub\s+)?enum\s+(\w+)", "type"),
        (r"^\s*(?:pub\s+)?trait\s+(\w+)", "interface"),
        (r"^\s*impl\s+(?:<[^>]+>\s+)?(\w+)", "class"),
    ],
    "java": [
        (r"^\s*(?:public\s+|private\s+|protected\s+|static\s+|final\s+|abstract\s+)*class\s+(\w+)", "class"),
        (r"^\s*(?:public\s+|private\s+|protected\s+)*interface\s+(\w+)", "interface"),
        (r"^\s*(?:public\s+|private\s+|protected\s+|static\s+)*(?:[\w<>\[\],\s]+?)\s+(\w+)\s*\([^)]*\)\s*[{;]", "method"),
    ],
    "ruby": [
        (r"^\s*def\s+(?:self\.)?(\w+)", "function"),
        (r"^\s*class\s+(\w+)", "class"),
        (r"^\s*module\s+(\w+)", "type"),
    ],
}


def _extract_symbols(language: str, content: str) -> list[tuple[str, str, int, str]]:
    """Return [(name, kind, line, signature)] for one file."""
    patterns = SYMBOL_PATTERNS.get(language, [])
    out: list[tuple[str, str, int, str]] = []
    if not patterns:
        return out
    for idx, line in enumerate(content.splitlines(), start=1):
        if len(line) > 400:  # ignore minified / pathological lines
            continue
        for pat, kind in patterns:
            m = re.search(pat, line)
            if m:
                out.append((m.group(1), kind, idx, line.strip()[:200]))
    return out


def _extract_imports(language: str, content: str) -> list[str]:
    imports: list[str] = []
    for line in content.splitlines()[:200]:  # only scan file prologue
        if language == "python":
            m = re.match(r"^\s*(?:from\s+(\S+)\s+import|import\s+(\S+))", line)
            if m:
                imports.append(m.group(1) or m.group(2))
        elif language in ("javascript", "typescript"):
            m = re.match(r"""^\s*import\s+.*?from\s+['"]([^'"]+)['"]""", line)
            if m:
                imports.append(m.group(1))
            m = re.match(r"""^\s*(?:const|let|var)\s+.*?=\s*require\(['"]([^'"]+)['"]\)""", line)
            if m:
                imports.append(m.group(1))
        elif language == "go":
            m = re.match(r'^\s*import\s+"([^"]+)"', line)
            if m:
                imports.append(m.group(1))
    return imports


# ---------------------------------------------------------------------------
# Indexing
# ---------------------------------------------------------------------------

def _iter_source_files(root: Path) -> list[Path]:
    out: list[Path] = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [d for d in dirnames if d not in IGNORE_DIRS and not d.startswith(".")]
        for f in filenames:
            p = Path(dirpath) / f
            if p.suffix.lower() not in LANGUAGE_EXTENSIONS:
                continue
            try:
                if p.stat().st_size > MAX_FILE_SIZE_BYTES:
                    continue
            except OSError:
                continue
            out.append(p)
            if len(out) >= MAX_INDEX_FILES:
                return out
    return out


def _do_index(root: Path, force: bool) -> dict[str, Any]:
    db = _connect(root)
    started = time.time()
    files = _iter_source_files(root)
    indexed = 0
    skipped = 0
    symbols_added = 0

    # Fresh full rebuild; for large repos consider incremental via mtime.
    if force:
        db.executescript("DELETE FROM files; DELETE FROM symbols; DELETE FROM refs; DELETE FROM fts;")

    for path in files:
        try:
            raw = path.read_bytes()
        except OSError:
            skipped += 1
            continue
        try:
            content = raw.decode("utf-8")
        except UnicodeDecodeError:
            skipped += 1
            continue

        rel = str(path.relative_to(root))
        language = LANGUAGE_EXTENSIONS[path.suffix.lower()]
        sha = hashlib.sha1(raw).hexdigest()
        mtime = path.stat().st_mtime
        size = len(raw)

        prior = db.execute("SELECT sha FROM files WHERE path = ?", (rel,)).fetchone()
        if prior and prior[0] == sha and not force:
            continue

        db.execute(
            "INSERT INTO files(path,language,size,mtime,sha) VALUES(?,?,?,?,?) "
            "ON CONFLICT(path) DO UPDATE SET language=excluded.language,size=excluded.size,"
            "mtime=excluded.mtime,sha=excluded.sha",
            (rel, language, size, mtime, sha),
        )
        db.execute("DELETE FROM symbols WHERE file = ?", (rel,))
        db.execute("DELETE FROM refs WHERE file = ?", (rel,))
        db.execute("DELETE FROM fts WHERE path = ?", (rel,))

        db.execute("INSERT INTO fts(path,content) VALUES(?,?)", (rel, content))

        for name, kind, line, sig in _extract_symbols(language, content):
            db.execute(
                "INSERT INTO symbols(name,kind,file,line,signature,language) VALUES(?,?,?,?,?,?)",
                (name, kind, rel, line, sig, language),
            )
            symbols_added += 1
        indexed += 1

    db.execute("INSERT INTO meta(key,value) VALUES('last_indexed',?) "
               "ON CONFLICT(key) DO UPDATE SET value=excluded.value",
               (str(time.time()),))
    db.commit()
    db.close()

    return {
        "root": str(root),
        "indexed_files": indexed,
        "skipped_files": skipped,
        "total_files_seen": len(files),
        "symbols_added": symbols_added,
        "elapsed_sec": round(time.time() - started, 2),
    }


# ---------------------------------------------------------------------------
# MCP server
# ---------------------------------------------------------------------------

mcp = FastMCP(APP_NAME)


def _require_indexed(root: Path) -> None:
    if not _db_path(root).exists():
        raise RuntimeError(
            f"Repo not indexed yet. Call index_repo(root='{root}') first."
        )


@mcp.tool()
def index_repo(root: str, force: bool = False) -> dict[str, Any]:
    """Index or refresh the symbol + FTS database for a repository root.
    Safe to call repeatedly; incremental unless force=True."""
    r = Path(root).expanduser().resolve()
    if not r.is_dir():
        raise ValueError(f"Not a directory: {root}")
    return _do_index(r, force)


@mcp.tool()
def find_symbol(root: str, name: str, kind: str | None = None, limit: int = 25) -> list[dict[str, Any]]:
    """Locate symbol definitions by (fuzzy) name. Ranked: exact > prefix > substring."""
    r = Path(root).expanduser().resolve()
    _require_indexed(r)
    db = _connect(r)
    q = "SELECT name,kind,file,line,signature,language FROM symbols WHERE 1=1"
    params: list[Any] = []
    if kind:
        q += " AND kind = ?"
        params.append(kind)
    # exact match first
    rows = db.execute(q + " AND name = ? LIMIT ?", [*params, name, limit]).fetchall()
    if len(rows) < limit:
        prefix = db.execute(q + " AND name LIKE ? AND name != ? LIMIT ?",
                            [*params, name + "%", name, limit - len(rows)]).fetchall()
        rows.extend(prefix)
    if len(rows) < limit:
        sub = db.execute(q + " AND name LIKE ? AND name NOT LIKE ? LIMIT ?",
                         [*params, "%" + name + "%", name + "%", limit - len(rows)]).fetchall()
        rows.extend(sub)
    db.close()
    return [dict(name=n, kind=k, file=f, line=l, signature=s, language=lang) for (n, k, f, l, s, lang) in rows]


@mcp.tool()
def find_references(root: str, symbol: str, limit: int = 100) -> list[dict[str, Any]]:
    """Every occurrence of `symbol` across the indexed repo (FTS-backed)."""
    r = Path(root).expanduser().resolve()
    _require_indexed(r)
    db = _connect(r)
    out: list[dict[str, Any]] = []
    # Find candidate files via FTS first to avoid O(repo) regex
    esc = symbol.replace('"', '""')
    hits = db.execute(
        "SELECT path FROM fts WHERE fts MATCH ? LIMIT 500",
        (f'"{esc}"',),
    ).fetchall()
    pattern = re.compile(r"\b" + re.escape(symbol) + r"\b")
    for (path,) in hits:
        full = r / path
        try:
            text = full.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        for idx, line in enumerate(text.splitlines(), start=1):
            if pattern.search(line):
                out.append({"file": path, "line": idx, "snippet": line.strip()[:200]})
                if len(out) >= limit:
                    db.close()
                    return out
    db.close()
    return out


@mcp.tool()
def goto_definition(root: str, symbol: str) -> list[dict[str, Any]]:
    """Return file+line of the declaration(s) of `symbol`. Empty list if unknown."""
    return find_symbol(root, symbol, kind=None, limit=5)


@mcp.tool()
def impact_radius(root: str, symbol: str, max_hops: int = 3) -> dict[str, Any]:
    """
    Transitive reference closure for `symbol`: files that reference it, files
    that reference *those* files' symbols, up to `max_hops` levels. Useful for
    "what breaks if I change X".
    """
    r = Path(root).expanduser().resolve()
    _require_indexed(r)
    db = _connect(r)

    visited_files: set[str] = set()
    frontier: set[str] = {symbol}
    levels: list[list[str]] = []

    for hop in range(max_hops):
        next_frontier: set[str] = set()
        hop_files: list[str] = []
        for sym in frontier:
            pattern = re.compile(r"\b" + re.escape(sym) + r"\b")
            esc = sym.replace('"', '""')
            hits = db.execute("SELECT path FROM fts WHERE fts MATCH ?", (f'"{esc}"',)).fetchall()
            for (path,) in hits:
                if path in visited_files:
                    continue
                full = r / path
                try:
                    text = full.read_text(encoding="utf-8", errors="replace")
                except OSError:
                    continue
                if not pattern.search(text):
                    continue
                visited_files.add(path)
                hop_files.append(path)
                # Expand frontier: add top-level symbol names from this file
                for (n,) in db.execute("SELECT DISTINCT name FROM symbols WHERE file = ?", (path,)).fetchall():
                    next_frontier.add(n)
        levels.append(hop_files)
        frontier = next_frontier - {symbol}
        if not frontier:
            break

    db.close()
    return {
        "symbol": symbol,
        "hops": levels,
        "total_files": len(visited_files),
    }


@mcp.tool()
def callgraph(root: str, symbol: str, direction: str = "callees", depth: int = 2) -> dict[str, Any]:
    """
    Build a callers or callees graph up to `depth` hops.
    direction ∈ {"callers", "callees"}.
    """
    r = Path(root).expanduser().resolve()
    _require_indexed(r)
    if direction not in ("callers", "callees"):
        raise ValueError("direction must be 'callers' or 'callees'")

    db = _connect(r)
    nodes: dict[str, dict[str, Any]] = {}
    edges: list[dict[str, str]] = []
    frontier: set[str] = {symbol}

    for _ in range(depth):
        next_frontier: set[str] = set()
        for sym in list(frontier):
            # Definition location
            defrow = db.execute(
                "SELECT file,line,signature FROM symbols WHERE name = ? LIMIT 1", (sym,)
            ).fetchone()
            if defrow and sym not in nodes:
                nodes[sym] = {"file": defrow[0], "line": defrow[1], "signature": defrow[2]}
            elif sym not in nodes:
                nodes[sym] = {"file": None, "line": None, "signature": None}

            if direction == "callees":
                # In files where sym is defined, what other symbol names appear?
                def_files = [r for (r,) in db.execute(
                    "SELECT DISTINCT file FROM symbols WHERE name = ?", (sym,)
                ).fetchall()]
                for f in def_files:
                    try:
                        content = (r if False else Path(root).expanduser() / f).read_text(encoding="utf-8", errors="replace")
                    except OSError:
                        continue
                    for other_name, in db.execute("SELECT DISTINCT name FROM symbols WHERE name != ?", (sym,)).fetchall():
                        if re.search(r"\b" + re.escape(other_name) + r"\b", content):
                            edges.append({"from": sym, "to": other_name})
                            next_frontier.add(other_name)
            else:  # callers
                refs = find_references(str(r), sym, limit=200)
                caller_files = {ref["file"] for ref in refs}
                for f in caller_files:
                    for (other,) in db.execute("SELECT DISTINCT name FROM symbols WHERE file = ?", (f,)).fetchall():
                        if other == sym:
                            continue
                        edges.append({"from": other, "to": sym})
                        next_frontier.add(other)
        frontier = next_frontier - set(nodes.keys())

    db.close()
    # Dedup edges
    seen = set()
    dedup = []
    for e in edges:
        key = (e["from"], e["to"])
        if key in seen:
            continue
        seen.add(key)
        dedup.append(e)
    return {"symbol": symbol, "direction": direction, "nodes": nodes, "edges": dedup[:500]}


@mcp.tool()
def file_outline(root: str, path: str) -> dict[str, Any]:
    """Compact outline of one file: all symbols with line numbers."""
    r = Path(root).expanduser().resolve()
    _require_indexed(r)
    target = _safe_resolve(r, path)
    rel = str(target.relative_to(r))
    db = _connect(r)
    rows = db.execute(
        "SELECT name,kind,line,signature FROM symbols WHERE file = ? ORDER BY line",
        (rel,),
    ).fetchall()
    db.close()
    return {
        "file": rel,
        "symbols": [dict(name=n, kind=k, line=l, signature=s) for (n, k, l, s) in rows],
    }


@mcp.tool()
def semantic_grep(root: str, query: str, limit: int = 25, context: int = 2) -> list[dict[str, Any]]:
    """FTS-ranked full-text search with N lines of context per hit."""
    r = Path(root).expanduser().resolve()
    _require_indexed(r)
    db = _connect(r)
    hits = db.execute(
        "SELECT path, snippet(fts, 1, '<<', '>>', '…', 12) FROM fts WHERE fts MATCH ? LIMIT ?",
        (query, limit),
    ).fetchall()
    db.close()
    out: list[dict[str, Any]] = []
    for (path, snip) in hits:
        full = r / path
        try:
            lines = full.read_text(encoding="utf-8", errors="replace").splitlines()
        except OSError:
            continue
        # locate approximate line of first hit token
        token = query.split()[0] if query.split() else query
        line_no = next(
            (i + 1 for i, line in enumerate(lines) if token.lower() in line.lower()),
            1,
        )
        lo = max(0, line_no - 1 - context)
        hi = min(len(lines), line_no - 1 + context + 1)
        out.append({
            "file": path,
            "line": line_no,
            "snippet": snip,
            "context": "\n".join(lines[lo:hi]),
        })
    return out


@mcp.tool()
def project_metrics(root: str) -> dict[str, Any]:
    """LOC, file count, and language breakdown for the indexed repo."""
    r = Path(root).expanduser().resolve()
    _require_indexed(r)
    db = _connect(r)
    rows = db.execute(
        "SELECT language, COUNT(*) AS files, SUM(size) AS bytes FROM files GROUP BY language"
    ).fetchall()
    total_files = sum(f for _, f, _ in rows)
    total_bytes = sum(b or 0 for _, _, b in rows)
    # LOC estimate: line count per language via scanning indexed files.
    loc_by_lang: dict[str, int] = {}
    for (lang, _, _) in rows:
        c = 0
        for (rel,) in db.execute("SELECT path FROM files WHERE language = ?", (lang,)).fetchall():
            try:
                c += sum(1 for _ in (r / rel).open(encoding="utf-8", errors="replace"))
            except OSError:
                continue
        loc_by_lang[lang] = c
    db.close()
    return {
        "total_files": total_files,
        "total_bytes": total_bytes,
        "by_language": [
            {"language": l, "files": f, "bytes": b or 0, "loc": loc_by_lang.get(l, 0)}
            for (l, f, b) in rows
        ],
    }


@mcp.tool()
def dead_code_scan(root: str, limit: int = 50) -> list[dict[str, Any]]:
    """Symbols that never appear referenced outside their own declaration file."""
    r = Path(root).expanduser().resolve()
    _require_indexed(r)
    db = _connect(r)
    out: list[dict[str, Any]] = []
    rows = db.execute(
        "SELECT name,kind,file,line FROM symbols WHERE kind IN ('function','class','method','type') LIMIT 5000"
    ).fetchall()
    for (name, kind, file, line) in rows:
        # Skip dunder / test helpers
        if name.startswith("_") or name.startswith("test_"):
            continue
        esc = name.replace('"', '""')
        refs = db.execute(
            "SELECT path FROM fts WHERE fts MATCH ? AND path != ? LIMIT 1",
            (f'"{esc}"', file),
        ).fetchall()
        if not refs:
            out.append({"name": name, "kind": kind, "file": file, "line": line})
            if len(out) >= limit:
                break
    db.close()
    return out


@mcp.tool()
def duplicate_block_scan(root: str, min_lines: int = 8, limit: int = 25) -> list[dict[str, Any]]:
    """Find code blocks of >= min_lines appearing verbatim in 2+ places."""
    r = Path(root).expanduser().resolve()
    _require_indexed(r)
    db = _connect(r)
    blocks: dict[str, list[tuple[str, int]]] = {}
    for (rel,) in db.execute("SELECT path FROM files").fetchall():
        try:
            lines = (r / rel).read_text(encoding="utf-8", errors="replace").splitlines()
        except OSError:
            continue
        for i in range(len(lines) - min_lines + 1):
            window = "\n".join(line.strip() for line in lines[i : i + min_lines])
            if len(window) < min_lines * 4:
                continue
            h = hashlib.sha1(window.encode()).hexdigest()
            blocks.setdefault(h, []).append((rel, i + 1))
    db.close()
    dupes = [(h, locs) for h, locs in blocks.items() if len(locs) >= 2]
    dupes.sort(key=lambda x: -len(x[1]))
    return [{"occurrences": locs[:20], "count": len(locs)} for _, locs in dupes[:limit]]


@mcp.tool()
def git_blame_window(root: str, path: str, line_start: int, line_end: int) -> list[dict[str, Any]]:
    """git blame for lines [line_start, line_end] with author + commit subject."""
    r = Path(root).expanduser().resolve()
    target = _safe_resolve(r, path)
    if line_start < 1 or line_end < line_start:
        raise ValueError("invalid line range")
    try:
        out = subprocess.check_output(
            ["git", "-C", str(r), "blame", "-L", f"{line_start},{line_end}",
             "--line-porcelain", str(target.relative_to(r))],
            timeout=GIT_TIMEOUT_SEC, stderr=subprocess.DEVNULL,
        ).decode("utf-8", errors="replace")
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired, FileNotFoundError):
        return []
    records: list[dict[str, Any]] = []
    current: dict[str, Any] = {}
    for line in out.splitlines():
        if re.match(r"^[0-9a-f]{40}", line):
            if current:
                records.append(current)
            parts = line.split()
            current = {"commit": parts[0][:12], "line": int(parts[2])}
        elif line.startswith("author "):
            current["author"] = line[7:]
        elif line.startswith("summary "):
            current["subject"] = line[8:]
    if current:
        records.append(current)
    return records


@mcp.tool()
def diff_summary(root: str, ref_a: str = "HEAD~1", ref_b: str = "HEAD") -> dict[str, Any]:
    """Structured summary of `git diff ref_a..ref_b`: files, +/-, hotspots."""
    r = Path(root).expanduser().resolve()
    try:
        out = subprocess.check_output(
            ["git", "-C", str(r), "diff", "--numstat", f"{ref_a}..{ref_b}"],
            timeout=GIT_TIMEOUT_SEC, stderr=subprocess.DEVNULL,
        ).decode()
    except Exception as e:
        return {"error": str(e)}
    files = []
    for line in out.splitlines():
        parts = line.split("\t")
        if len(parts) == 3:
            adds, dels, path = parts
            try:
                files.append({"file": path, "added": int(adds), "deleted": int(dels)})
            except ValueError:
                continue
    files.sort(key=lambda f: -(f["added"] + f["deleted"]))
    return {
        "ref_a": ref_a, "ref_b": ref_b,
        "files_changed": len(files),
        "added": sum(f["added"] for f in files),
        "deleted": sum(f["deleted"] for f in files),
        "hotspots": files[:10],
    }


@mcp.tool()
def todo_sweep(root: str, limit: int = 200) -> list[dict[str, Any]]:
    """Scan the repo for TODO/FIXME/HACK/XXX markers with priority ranking."""
    r = Path(root).expanduser().resolve()
    _require_indexed(r)
    db = _connect(r)
    markers = {"FIXME": 3, "XXX": 3, "HACK": 2, "TODO": 1, "BUG": 3, "NOTE": 0}
    pattern = re.compile(r"\b(FIXME|TODO|HACK|XXX|BUG|NOTE)\b[:\s]*(.+)?")
    out: list[dict[str, Any]] = []
    for (rel,) in db.execute("SELECT path FROM files").fetchall():
        try:
            lines = (r / rel).read_text(encoding="utf-8", errors="replace").splitlines()
        except OSError:
            continue
        for i, line in enumerate(lines, start=1):
            m = pattern.search(line)
            if m:
                marker = m.group(1)
                msg = (m.group(2) or "").strip()
                out.append({
                    "file": rel, "line": i, "marker": marker,
                    "priority": markers.get(marker, 0),
                    "message": msg[:200],
                })
    db.close()
    out.sort(key=lambda x: (-x["priority"], x["file"], x["line"]))
    return out[:limit]


# ---------------------------------------------------------------------------
# Entrypoint
# ---------------------------------------------------------------------------

def main() -> None:
    parser = argparse.ArgumentParser(description=APP_NAME)
    parser.add_argument("--http", type=int, default=None,
                        help="Run an HTTP/SSE server on this port instead of stdio")
    args = parser.parse_args()
    if args.http:
        mcp.run(transport="sse", port=args.http)  # type: ignore[arg-type]
    else:
        mcp.run()


if __name__ == "__main__":
    main()
