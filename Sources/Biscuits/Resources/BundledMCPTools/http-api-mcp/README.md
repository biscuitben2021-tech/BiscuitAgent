# http-api-mcp

Universal HTTP / REST / GraphQL client MCP server. Lets the agent talk to any HTTP API: send requests, save them as a named library, replay, assert response contracts, test rate limits, and step through OAuth2 client-credentials flows. **No third-party API key needed** for the tool itself — the agent supplies whichever credentials the target API requires.

## Why it exists

Postman, Insomnia, Bruno, and Hoppscotch all charge $20-50/user/month for team features (saved request libraries, environment variables, automated testing). When the LLM is the team, the agent is the one calling 30 different APIs across a project — and a generic, scriptable HTTP layer is the most over-budgeted piece of infrastructure in any agent build. This server is the agent's Postman.

## $1000 rationale

- **API integration consultancy**: replacing manual cURL + bash scripting with agent-driven request libraries cuts integration-build time by 30-60%. One client engagement clears five figures.
- **Backend QA / contract testing**: `http_test_endpoint` runs assertion suites against staging — catches the schema regression that would have silently corrupted production data. One avoided incident is worth $1000-100k.
- **Rate-limit / load profiling**: `http_rate_limit_test` finds an API's actual cap before you ship a feature that DDoSes a vendor and gets your IP banned. One avoided "vendor pulled the plug" incident pays for itself.
- **OAuth2 ceremony**: `http_oauth2_helper` saves you from re-reading the dance for every new vendor. Token caching included.
- **Webhook reverse-engineering**: when a vendor's docs are wrong, the only way to figure out the right request shape is to send 30 variations and diff the responses. This makes that loop one prompt instead of one hour.

## Tools exposed (8)

| Tool | Purpose |
|------|---------|
| `http_request` | Send arbitrary GET/POST/PUT/PATCH/DELETE/HEAD/OPTIONS with headers, body, query, timeout, redirect control |
| `http_graphql` | Send a GraphQL query/mutation with optional variables to a GraphQL endpoint |
| `http_save_request` | Save a request to a named library (with variable substitution) — the agent's request collection |
| `http_list_requests` | List all saved requests (optionally filtered by tag) |
| `http_replay` | Replay a saved request, optionally overriding variables (header, body, URL params) |
| `http_test_endpoint` | Send a request + assert against the response (status, JSON path equals/contains, schema, response time) |
| `http_rate_limit_test` | Send N requests at increasing RPS to find the rate limit |
| `http_oauth2_token` | Run the OAuth2 client-credentials flow and return a Bearer token (cached locally until expiry) |

## Install

```bash
cd "MCP tool/http-api-mcp"
npm install
```

Add to `~/Library/Application Support/Claude/claude_desktop_config.json`:

```json
{
  "mcpServers": {
    "http-api": {
      "command": "node",
      "args": ["/absolute/path/to/MCP tool/http-api-mcp/src/index.js"],
      "env": {
        "HTTP_API_LIBRARY_PATH": "~/Library/Application Support/http-api-mcp"
      }
    }
  }
}
```

## Example agent prompts

- "Send a POST to api.example.com/v2/orders with this JSON body, then save it as 'create_order' tagged staging."
- "Run a GraphQL query against api.shop.com/graphql for products(limit:10) returning id, name, price."
- "Test that GET /health returns 200 in <500ms and JSON {status:'ok'}, three times."
- "Find the actual rate limit on /search — start at 1 RPS, escalate to 50 RPS over 30 seconds, report when 429s start."
- "Get a fresh OAuth2 token from idp.example.com using client-credentials, then call /api/users with it."

## Storage

Saved request library lives at `$HTTP_API_LIBRARY_PATH/library.json` (default `~/Library/Application Support/http-api-mcp/library.json`). Single JSON file. Easy to back up, easy to share with a teammate.

OAuth2 tokens cached at `$HTTP_API_LIBRARY_PATH/oauth_tokens.json` keyed by client_id+token_url, expiring per the IdP's `expires_in` minus a 30-second safety margin.

## Safety

- All HTTP requests have a configurable timeout (default 30s, max 5m) and follow at most 5 redirects.
- Request bodies are capped at 10 MB; response bodies at 25 MB.
- SSRF guard: blocks loopback (127.0.0.0/8, ::1), link-local (169.254.0.0/16, fe80::/10), and metadata services (169.254.169.254 / fd00:ec2::254) by default. Set `HTTP_API_ALLOW_PRIVATE=1` to bypass for staging on a VPN.
- Sensitive headers (Authorization, Cookie, X-Api-Key, X-Auth-Token, etc.) are redacted in `http_list_requests` output and replay logs by default.

## License

MIT
