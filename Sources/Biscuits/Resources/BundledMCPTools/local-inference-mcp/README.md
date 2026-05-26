# local-inference-mcp

Local LLM backend bridge MCP server. Exposes detect / list / pull / delete
models, generate, chat, embed, streaming, and backend health across Ollama,
LM Studio (OpenAI-compatible), and llama.cpp server as MCP tools over stdio.

## Design

- **Loopback-only outbound.** All backends must bind to 127.0.0.1 / ::1. The
  server rejects any backend URL that resolves outside the loopback ranges.
  No external HTTP reaches this process.
- **Backend abstraction.** Three adapters: `ollama` (native `/api/*`),
  `openai-compatible` (LM Studio, llama.cpp `--server` with OpenAI routes,
  vLLM), and `llamacpp-native` (the bespoke llama.cpp `/completion`
  endpoint). Each tool accepts `{backend, baseUrl, model}` and the
  adapter handles protocol differences.
- **No external npm runtime deps** beyond the MCP SDK. All HTTP uses
  Node's built-in `fetch` (Node 18+). Streaming uses async iteration over
  the response body stream.
- **Config + secrets.** Default-backend selection persists at
  `~/.local-inference-mcp/config.json`, written with
  `process.umask(0o077)` so the file is mode 0600. No secrets are
  written — Ollama / LM Studio don't require auth when bound to loopback.
- **Timeouts.** Every non-streaming call has a bounded timeout (default
  5 min for generate, 10s for health/list). Streaming calls abort after
  10 minutes wall-clock.

## Install

```bash
cd local-inference-mcp
npm install
```

Backends (run separately):

- **Ollama** — `ollama serve` on port 11434
- **LM Studio** — run the built-in local server on port 1234
- **llama.cpp** — `./server --port 8080 --host 127.0.0.1`

## Tools

| Tool | Description |
|------|-------------|
| `llm_backend_detect` | Probe 127.0.0.1 on known ports for Ollama / LM Studio / llama.cpp. |
| `llm_list_models` | List available models on a backend. |
| `llm_pull_model` | Pull a model into the backend's cache (Ollama only). |
| `llm_delete_model` | Delete a cached model (Ollama only). |
| `llm_generate` | Single-turn completion. |
| `llm_chat` | Multi-turn chat with messages array. |
| `llm_embed` | Compute embedding vectors. |
| `llm_stream_to_file` | Stream a completion to a file (tail-able during run). |
| `llm_compare_models` | Run the same prompt against N models and return parallel outputs with latencies. |
| `llm_set_default` | Persist a default backend/model pair in `~/.local-inference-mcp/config.json`. |
| `llm_backend_health` | Return status + version for a specific backend URL. |

## Safety notes

- Base URL is parsed with `new URL()` and both the hostname and all
  resolved addresses are required to be in 127.0.0.0/8, ::1/128, or
  be literally `localhost`. Public addresses are rejected with a
  descriptive error.
- Prompts, chat messages, and model names are size-capped so a runaway
  Python generator or a pathological LLM can't fill memory on this
  side.
- No shell invocation. Ollama model pulls go over HTTP against the
  backend's `/api/pull`, never via the `ollama` CLI.

## Invocation

```json
{
  "mcpServers": {
    "local-inference": {
      "command": "npx",
      "args": ["local-inference-mcp"]
    }
  }
}
```

## License

MIT
