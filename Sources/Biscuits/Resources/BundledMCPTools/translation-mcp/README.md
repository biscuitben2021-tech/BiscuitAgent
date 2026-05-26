# translation-mcp

Production translation MCP server with provider fallback (local Ollama → self-hosted LibreTranslate → Google free endpoint), a persistent SQLite cache, and structure-preserving translation for JSON and Markdown. Includes an embedded n-gram language detector so you don't need external API calls just to identify what language something is in.

## Capabilities

- **Language detection** — `trans_detect_language` runs a character-trigram classifier over 30 seed languages. No network call. Fast, cheap, good enough for "which translation pair do I need" questions.
- **Provider chain** — tries providers in priority order:
  1. **Ollama** (local LLM) when `OLLAMA_TRANSLATE_MODEL` is set. Expects `ollama serve` on `http://127.0.0.1:11434` (or `OLLAMA_HOST`).
  2. **LibreTranslate** (self-hosted open-source) when `LIBRETRANSLATE_URL` is set. Optional `LIBRETRANSLATE_API_KEY`.
  3. **Google Translate free endpoint** (`translate.googleapis.com/translate_a/single`) — the key-free mobile-webview endpoint. Rate-limited, but free. Use when nothing else is configured.
- **Glossary** — enforced term mappings per language pair. Stored in SQLite. Substitutions are applied with word-boundary regex BEFORE the backend call, and reversed after; the model never sees the canonical term's translation.
- **Structure-preserving translators**:
  - `trans_translate_json` recurses any JSON value, translates every string leaf, preserves objects/arrays/numbers/nulls.
  - `trans_translate_markdown` translates prose while preserving code fences, inline code, link URLs, image paths, raw HTML blocks.
- **Caching** — SHA-256-keyed LRU in SQLite at `~/.translation-mcp/cache.db`. 30-day TTL. `trans_cache_stats` / `trans_cache_clear` to observe and prune.
- **Pivot** — `trans_pivot_translate` does A → English → B when a backend doesn't support the direct pair.

## Install

```bash
npm install
```

### Configure providers (optional, pick any subset)

```bash
# Highest priority: local model via Ollama
export OLLAMA_TRANSLATE_MODEL=qwen2.5:14b
export OLLAMA_HOST=http://127.0.0.1:11434   # default

# Middle priority: self-hosted LibreTranslate
export LIBRETRANSLATE_URL=https://libretranslate.mycompany.internal
export LIBRETRANSLATE_API_KEY=…             # optional

# Lowest priority: Google free endpoint — no configuration needed, always available as fallback.
```

If none of the three are reachable, `trans_translate` returns a clear error identifying which providers were attempted.

## Tools

| Tool | Purpose |
|------|---------|
| `trans_detect_language` | Identify source language via embedded trigram classifier. |
| `trans_translate` | Translate a single string. |
| `trans_translate_batch` | Translate an array of strings, dedup'd and rate-limited. |
| `trans_translate_json` | Recursively translate every string value in a JSON tree. |
| `trans_translate_markdown` | Translate markdown with code/URL preservation. |
| `trans_pivot_translate` | Translate A → English → B when direct is unsupported. |
| `trans_glossary_add` | Add a term-pair mapping. |
| `trans_glossary_list` | List glossary entries, optionally filtered by language pair. |
| `trans_glossary_remove` | Remove a glossary entry. |
| `trans_language_list` | Supported languages (ISO code + English name). |
| `trans_text_stats` | Word/char counts and cost estimate per backend. |
| `trans_cache_stats` | Cache size, entry count, provider distribution. |
| `trans_cache_clear` | Clear cache, optionally only the entries older than `days`. |

## Safety notes

- **SSRF guard on LibreTranslate URL** — hostnames that resolve to private IPs are rejected unless you set `LIBRETRANSLATE_ALLOW_PRIVATE=1` (common for self-hosted in-cluster deployments).
- **Cache DB is 0600** — created with `umask(0o077)` per project convention. Glossary entries, user text, and translations all live there.
- **Google free endpoint is best-effort.** It is not a supported API and can return 429 or go silent at any time. The other two providers exist so you can degrade gracefully.
- **Provider keys never land in errors.** LibreTranslate API keys are redacted in any thrown messages.

## Worked examples

### 1. Detect then translate

```jsonc
{"tool": "trans_detect_language", "args": {"text": "Wie geht es dir heute?"}}
// => { detected: "de", confidence: 0.87, candidates: [ {lang:"de",...}, {lang:"nl",...} ] }

{"tool": "trans_translate", "args": {
  "text": "Wie geht es dir heute?",
  "source_lang": "de",
  "target_lang": "en"
}}
// => { translation: "How are you today?", provider: "ollama", cached: false }
```

### 2. Translate a JSON object with structure preserved

```jsonc
{"tool": "trans_translate_json", "args": {
  "json": {"title": "Welcome", "meta": {"desc": "Please sign in"}, "count": 3, "active": true},
  "source_lang": "en",
  "target_lang": "es"
}}
// => {
//   translated: {"title":"Bienvenido","meta":{"desc":"Por favor inicie sesión"},"count":3,"active":true},
//   strings_translated: 2, cache_hits: 0
// }
```

### 3. Glossary-enforced brand terms

```jsonc
{"tool": "trans_glossary_add", "args": {
  "source_lang": "en", "target_lang": "fr",
  "source": "Biscuits", "target": "Biscuits"
}}
// ensures our product name is never translated to "Biscuits" becoming "Gâteaux"

{"tool": "trans_translate", "args": {
  "text": "Biscuits is an AI agent platform",
  "source_lang": "en", "target_lang": "fr"
}}
// => { translation: "Biscuits est une plateforme d'agent IA", … }
```
