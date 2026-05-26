# api-contract-mcp

API contract MCP server — OpenAPI validation, schema diff, mock server, replay harness. Pure Node stdlib + one MCP dep.

## Why this exists

"Call this endpoint, validate the response, diff the schema against last week's, and mock the failing case" is four different tools in most stacks (curl, ajv, oasdiff, Prism). This server is one stdio process that does all four — plus a saved-request library for replay.

## Tools

| Tool | Purpose |
|------|---------|
| `api_request` | Issue an HTTP request. Auto-parses JSON, returns `status`, `elapsed_ms`, `headers`, `body`, `body_bytes`, `truncated`. 2 MB response cap. |
| `api_validate_response` | Validate a body against a JSON Schema (draft-07 subset). Returns JSON-path-keyed violation list. |
| `api_validate_openapi_response` | Same but resolves the schema out of an OpenAPI 3.x spec given path + method + status. `$ref` resolved from `#/components/schemas/...`. |
| `api_contract_diff` | Diff two schemas. Labels each change BREAKING (required-added, type-changed, enum-value-removed, field-removed) or minor. `safe_to_ship` boolean answer. |
| `api_openapi_inspect` | Summarize an OpenAPI spec — operation count, paths, servers, security schemes, component count. |
| `api_mock_start` | Start a local HTTP mock server on 127.0.0.1. Takes a route list (path, method, status, body, optional delay). Single instance at a time. |
| `api_mock_stop` | Stop the mock server. |
| `api_request_save` | Save a request recipe (url + method + headers + body) by name for replay. Stored at `~/.biscuits-api-contract/<name>.json` with mode 0600. |
| `api_request_replay` | Replay a saved request. Returns the same shape as `api_request`. |
| `api_request_list` | List all saved requests with modified timestamps. |

## Safety

- **URL validation.** `new URL()` parse, scheme limited to http/https, credentials-in-URL rejected, cloud-metadata hosts (169.254.169.254, metadata.google.internal, metadata.azure.com) blocked.
- **Response cap.** 2 MB hard limit; oversized responses return `truncated: true` with a partial body.
- **Timeout cap.** Per-request timeout capped at 120 seconds regardless of caller value.
- **No shell.** Zero shell invocations anywhere in the server.
- **Mock-server safety.** Binds to 127.0.0.1 only, port range 1024-65535, one instance at a time, routes are exact-match with `{param}` placeholders.
- **Saved-request store.** Store path restricted to `[A-Za-z0-9._-]{1,128}`, path-escape rejected, saved files at mode 0600.
- **No external validator.** JSON Schema validator is written inline — no `ajv` supply-chain surface.

## Install

```bash
cd "MCP tool/api-contract-mcp"
npm install
```

## Run

```bash
node src/index.js
```

## Typical flows

- **Before merging an API PR:** load `before.json` + `after.json` spec snapshots, call `api_contract_diff`. If `breaking_count > 0`, fail the PR.
- **Integration test:** `api_request` → `api_validate_openapi_response` with the live OpenAPI spec.
- **Reproducing a bug:** `api_mock_start` with a route that returns the broken response, point the app at it, verify the fix.
- **Regression suite:** `api_request_save` every known-good call, then `api_request_replay` + validate in CI.
