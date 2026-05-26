# browser-automation-mcp

Production browser automation for agents. Playwright-backed, session-aware, stealth-capable.

## Tools
- `browser_session_open` / `browser_session_close` — session lifecycle with stealth fingerprint, auth-state replay, locale/timezone spoofing
- `browser_navigate` — goto with tunable wait strategy
- `browser_click` / `browser_fill` / `browser_wait_for` — deterministic interaction
- `browser_evaluate` — run arbitrary JS in page context
- `browser_extract_text` — Readability-style main-content extraction
- `browser_extract_structured` — CSS+attr map extractor with repeating-row support
- `browser_screenshot` — full-page / viewport / element
- `browser_network_capture` — capture XHR/fetch for API reverse-engineering
- `browser_storage_state_export` — cookie + localStorage snapshot for auth replay

## Run
```bash
npm install
node src/index.js
```

## Why it matters
Replaces brittle HTTP scraping with a real browser pipeline that handles SPAs, CAPTCHAs (via session replay), and JS-rendered data. One integration unlocks any website as a structured data source.
