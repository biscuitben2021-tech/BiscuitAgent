#!/usr/bin/env node
// code-intelligence-mcp: Language-aware code intelligence over any repo.
// Wraps ripgrep + language-specific regex heuristics into a stable MCP surface.
// Handles Swift, TypeScript/JavaScript, Python, Go, Rust, Java, C/C++.
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { CallToolRequestSchema, ListToolsRequestSchema } from "@modelcontextprotocol/sdk/types.js";
import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { readFile, stat } from "node:fs/promises";
import { resolve, extname, relative } from "node:path";

const exec = promisify(execFile);
const RG = process.env.CIM_RG_PATH || "rg";

const LANG_BY_EXT = {
  ".swift": "swift", ".ts": "ts", ".tsx": "tsx", ".js": "js", ".jsx": "jsx",
  ".py": "py", ".go": "go", ".rs": "rust", ".java": "java",
  ".c": "c", ".h": "c", ".cc": "cpp", ".cpp": "cpp", ".hpp": "cpp",
  ".rb": "rb", ".kt": "kotlin", ".m": "objc", ".mm": "objc"
};

const DEFN_PATTERNS = {
  swift:  (n) => `(func|class|struct|enum|protocol|typealias|actor|extension)\\s+${n}\\b`,
  ts:     (n) => `(function|class|interface|type|enum|const|let|var)\\s+${n}\\b`,
  tsx:    (n) => `(function|class|interface|type|enum|const|let|var)\\s+${n}\\b`,
  js:     (n) => `(function|class|const|let|var)\\s+${n}\\b`,
  jsx:    (n) => `(function|class|const|let|var)\\s+${n}\\b`,
  py:     (n) => `^(async\\s+def|def|class)\\s+${n}\\b`,
  go:     (n) => `^(func|type)\\s+(\\([^)]+\\)\\s+)?${n}\\b`,
  rust:   (n) => `(fn|struct|enum|trait|impl|type|const|static|mod)\\s+${n}\\b`,
  java:   (n) => `(class|interface|enum|record)\\s+${n}\\b|\\b${n}\\s*\\(`,
  c:      (n) => `\\b${n}\\s*\\(`,
  cpp:    (n) => `\\b${n}\\s*\\(|(class|struct|enum)\\s+${n}\\b`,
  rb:     (n) => `(def|class|module)\\s+${n}\\b`,
  kotlin: (n) => `(fun|class|object|interface|typealias|val|var)\\s+${n}\\b`,
  objc:   (n) => `@(interface|implementation|protocol)\\s+${n}\\b|\\b${n}\\s*\\(`
};

function argText(x) { return { type: "text", text: typeof x === "string" ? x : JSON.stringify(x, null, 2) }; }
function errText(msg) { return { isError: true, content: [argText(`ERROR: ${msg}`)] }; }

async function rg(args, cwd) {
  try {
    const { stdout } = await exec(RG, args, { cwd, maxBuffer: 32 * 1024 * 1024 });
    return stdout;
  } catch (e) {
    if (e.code === 1) return ""; // no matches
    throw e;
  }
}

function parseRgJSON(out) {
  const hits = [];
  for (const line of out.split("\n")) {
    if (!line) continue;
    try {
      const row = JSON.parse(line);
      if (row.type === "match") {
        hits.push({
          path: row.data.path.text,
          line: row.data.line_number,
          text: (row.data.lines.text || "").replace(/\n$/, "")
        });
      }
    } catch { /* ignore */ }
  }
  return hits;
}

const TOOLS = [
  {
    name: "ci_find_symbol",
    description: "Locate definitions of a named symbol (function, class, type) across a project. Language-aware regex by file extension.",
    inputSchema: {
      type: "object",
      required: ["root", "symbol"],
      properties: {
        root: { type: "string" },
        symbol: { type: "string" },
        languages: { type: "array", items: { type: "string" }, description: "Restrict to languages like 'swift','ts','py'. Default: all." }
      }
    }
  },
  {
    name: "ci_find_references",
    description: "Find all textual references to a symbol. Returns file:line hits. Fast but not type-aware — combine with ci_find_symbol to disambiguate.",
    inputSchema: {
      type: "object",
      required: ["root", "symbol"],
      properties: {
        root: { type: "string" },
        symbol: { type: "string" },
        excludeDefs: { type: "boolean", default: false }
      }
    }
  },
  {
    name: "ci_call_graph",
    description: "Given a function name, return the set of callers (who calls this) and callees (what this calls). One-hop; run iteratively for deeper graphs.",
    inputSchema: {
      type: "object",
      required: ["root", "function"],
      properties: {
        root: { type: "string" },
        function: { type: "string" },
        maxHits: { type: "number", default: 200 }
      }
    }
  },
  {
    name: "ci_extract_function",
    description: "Extract a named function's full body by file path. Heuristic brace/indent matching — works for most languages.",
    inputSchema: {
      type: "object",
      required: ["path", "name"],
      properties: {
        path: { type: "string" },
        name: { type: "string" }
      }
    }
  },
  {
    name: "ci_impact_analysis",
    description: "Given a changed file path, return files that transitively import it (one hop). Useful before refactors.",
    inputSchema: {
      type: "object",
      required: ["root", "file"],
      properties: {
        root: { type: "string" },
        file: { type: "string" }
      }
    }
  },
  {
    name: "ci_dead_code_scan",
    description: "Identify exported symbols with zero references outside their defining file — candidates for deletion. Language heuristics; false positives expected on public APIs.",
    inputSchema: {
      type: "object",
      required: ["root"],
      properties: {
        root: { type: "string" },
        languages: { type: "array", items: { type: "string" } },
        ignorePublic: { type: "boolean", default: true }
      }
    }
  },
  {
    name: "ci_complexity_hotspots",
    description: "Rank files by a simple complexity score (length + nesting + branching density). Surfaces the top N candidates for refactor.",
    inputSchema: {
      type: "object",
      required: ["root"],
      properties: {
        root: { type: "string" },
        topN: { type: "number", default: 20 }
      }
    }
  },
  {
    name: "ci_semantic_grep",
    description: "Grep with language-aware scope. E.g. find pattern X only inside function bodies, or only inside class declarations.",
    inputSchema: {
      type: "object",
      required: ["root", "pattern"],
      properties: {
        root: { type: "string" },
        pattern: { type: "string" },
        scope: { type: "string", enum: ["any", "function", "class", "comment"], default: "any" }
      }
    }
  }
];

async function findSymbolDefs(root, symbol, langs) {
  const patterns = [];
  for (const [ext, lang] of Object.entries(LANG_BY_EXT)) {
    if (langs && !langs.includes(lang)) continue;
    const maker = DEFN_PATTERNS[lang];
    if (maker) patterns.push({ ext, pattern: maker(symbol) });
  }
  const hits = [];
  for (const { ext, pattern } of patterns) {
    const args = ["--json", "-g", `**/*${ext}`, "-e", pattern, "."];
    const out = await rg(args, root).catch(() => "");
    hits.push(...parseRgJSON(out).map((h) => ({ ...h, ext })));
  }
  return hits;
}

const server = new Server({ name: "code-intelligence-mcp", version: "1.0.0" }, { capabilities: { tools: {} } });
server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args = {} } = req.params;
  try {
    switch (name) {
      case "ci_find_symbol": {
        const root = resolve(args.root);
        const hits = await findSymbolDefs(root, args.symbol, args.languages);
        return { content: [argText({ symbol: args.symbol, definitions: hits })] };
      }
      case "ci_find_references": {
        const root = resolve(args.root);
        const out = await rg(["--json", "-e", `\\b${args.symbol}\\b`, "."], root);
        const hits = parseRgJSON(out);
        const defs = args.excludeDefs ? new Set(
          (await findSymbolDefs(root, args.symbol)).map((d) => `${d.path}:${d.line}`)
        ) : null;
        const filtered = defs ? hits.filter((h) => !defs.has(`${h.path}:${h.line}`)) : hits;
        return { content: [argText({ symbol: args.symbol, count: filtered.length, hits: filtered.slice(0, 500) })] };
      }
      case "ci_call_graph": {
        const root = resolve(args.root);
        const defs = await findSymbolDefs(root, args.function);
        const callers = parseRgJSON(await rg(["--json", "-e", `\\b${args.function}\\s*\\(`, "."], root));
        // Callees: parse out calls from each definition's containing file, rough heuristic
        const calleeSet = new Set();
        for (const d of defs.slice(0, 5)) {
          try {
            const txt = await readFile(resolve(root, d.path), "utf8");
            const fn = extractFunctionBody(txt, args.function, extname(d.path));
            if (fn) {
              const calls = fn.match(/\b[A-Za-z_][A-Za-z0-9_]*\s*\(/g) || [];
              calls.forEach((c) => calleeSet.add(c.replace(/\s*\($/, "")));
            }
          } catch { /* ignore */ }
        }
        return { content: [argText({
          function: args.function,
          definitions: defs,
          callers: callers.slice(0, args.maxHits ?? 200),
          callees: [...calleeSet].filter((n) => n !== args.function).slice(0, args.maxHits ?? 200)
        })] };
      }
      case "ci_extract_function": {
        const txt = await readFile(args.path, "utf8");
        const body = extractFunctionBody(txt, args.name, extname(args.path));
        if (!body) return errText(`Function ${args.name} not found in ${args.path}`);
        return { content: [argText({ path: args.path, name: args.name, body })] };
      }
      case "ci_impact_analysis": {
        const root = resolve(args.root);
        const file = args.file;
        const base = file.replace(/\.[^.]+$/, "");
        const basename = base.split("/").pop();
        const hits = parseRgJSON(await rg([
          "--json", "-e", `(import|from|require|include|#import)[^\\n]*${basename}`, "."
        ], root));
        return { content: [argText({ file, importers: hits.slice(0, 200) })] };
      }
      case "ci_dead_code_scan": {
        const root = resolve(args.root);
        const langs = args.languages;
        const exports = [];
        for (const [ext, lang] of Object.entries(LANG_BY_EXT)) {
          if (langs && !langs.includes(lang)) continue;
          const pattern = lang === "ts" || lang === "tsx" || lang === "js" || lang === "jsx"
            ? `^export\\s+(function|class|const|let|var|type|interface|enum)\\s+([A-Za-z_][A-Za-z0-9_]*)`
            : lang === "py"
            ? `^(def|class)\\s+([A-Z][A-Za-z0-9_]*)`
            : lang === "swift"
            ? `^public\\s+(func|class|struct|enum|protocol)\\s+([A-Za-z_][A-Za-z0-9_]*)`
            : null;
          if (!pattern) continue;
          const out = await rg(["--json", "-g", `**/*${ext}`, "-e", pattern, "."], root);
          for (const h of parseRgJSON(out)) {
            const m = h.text.match(new RegExp(pattern));
            if (m) exports.push({ file: h.path, line: h.line, symbol: m[2] });
          }
        }
        const dead = [];
        for (const e of exports) {
          const refs = parseRgJSON(await rg(["--json", "-e", `\\b${e.symbol}\\b`, "."], root));
          const external = refs.filter((r) => r.path !== e.file);
          if (external.length === 0) dead.push(e);
        }
        return { content: [argText({ dead_count: dead.length, candidates: dead.slice(0, 200) })] };
      }
      case "ci_complexity_hotspots": {
        const root = resolve(args.root);
        const out = await rg(["--files"], root);
        const files = out.split("\n").filter(Boolean).filter((f) => LANG_BY_EXT[extname(f)]);
        const scored = [];
        for (const f of files.slice(0, 5000)) {
          try {
            const abs = resolve(root, f);
            const st = await stat(abs);
            if (st.size > 2_000_000) continue;
            const txt = await readFile(abs, "utf8");
            const lines = txt.split("\n").length;
            const branches = (txt.match(/\b(if|else|switch|case|for|while|catch)\b/g) || []).length;
            const maxNest = estimateMaxNesting(txt);
            scored.push({ path: f, score: lines + branches * 2 + maxNest * 10, lines, branches, maxNest });
          } catch { /* ignore */ }
        }
        scored.sort((a, b) => b.score - a.score);
        return { content: [argText({ hotspots: scored.slice(0, args.topN ?? 20) })] };
      }
      case "ci_semantic_grep": {
        const root = resolve(args.root);
        const hits = parseRgJSON(await rg(["--json", "-e", args.pattern, "."], root));
        // Filter by scope using simple line-context heuristics
        const out = [];
        for (const h of hits.slice(0, 1000)) {
          try {
            const txt = await readFile(resolve(root, h.path), "utf8");
            const lines = txt.split("\n");
            const ctx = lines.slice(Math.max(0, h.line - 8), h.line).join("\n");
            const inFunc = /\b(func|function|def|fn)\b/.test(ctx);
            const inClass = /\b(class|struct|interface|protocol|enum|trait)\b/.test(ctx);
            const inComment = /(^|\n)\s*(\/\/|#|\*)/.test(lines[h.line - 1] || "");
            const scope = inComment ? "comment" : inFunc ? "function" : inClass ? "class" : "any";
            if (args.scope === "any" || args.scope === scope) out.push({ ...h, scope });
          } catch { /* ignore */ }
        }
        return { content: [argText({ pattern: args.pattern, hits: out.slice(0, 500) })] };
      }
      default:
        return errText(`Unknown tool: ${name}`);
    }
  } catch (e) {
    return errText(e?.message ?? String(e));
  }
});

function extractFunctionBody(text, name, ext) {
  const lang = LANG_BY_EXT[ext];
  const lines = text.split("\n");
  const pat = DEFN_PATTERNS[lang]?.(name);
  if (!pat) return null;
  const re = new RegExp(pat);
  let startLine = -1;
  for (let i = 0; i < lines.length; i++) {
    if (re.test(lines[i])) { startLine = i; break; }
  }
  if (startLine < 0) return null;
  if (lang === "py") {
    const indent = (lines[startLine].match(/^\s*/) || [""])[0];
    let out = [lines[startLine]];
    for (let i = startLine + 1; i < lines.length; i++) {
      const line = lines[i];
      if (line.trim() === "") { out.push(line); continue; }
      const lineIndent = (line.match(/^\s*/) || [""])[0];
      if (lineIndent.length <= indent.length && line.trim() !== "") break;
      out.push(line);
    }
    return out.join("\n");
  }
  // Brace-balanced extraction
  let depth = 0;
  let started = false;
  const out = [];
  for (let i = startLine; i < lines.length; i++) {
    const line = lines[i];
    out.push(line);
    for (const ch of line) {
      if (ch === "{") { depth++; started = true; }
      else if (ch === "}") { depth--; if (started && depth === 0) return out.join("\n"); }
    }
  }
  return out.join("\n");
}

function estimateMaxNesting(text) {
  let depth = 0, max = 0;
  for (const ch of text) {
    if (ch === "{") { depth++; if (depth > max) max = depth; }
    else if (ch === "}") depth--;
  }
  return max;
}

const transport = new StdioServerTransport();
await server.connect(transport);
