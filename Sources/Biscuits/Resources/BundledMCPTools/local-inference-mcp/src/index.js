#!/usr/bin/env node
// local-inference-mcp — bridge to local LLM backends.
//
// Backends:
//   ollama              native /api/* (11434 default)
//   openai-compatible   LM Studio (1234), llama.cpp --api-server, vLLM
//   llamacpp-native     bespoke /completion endpoint on llama.cpp
//
// Tools:
//   llm_backend_detect     probe 127.0.0.1 for known backends
//   llm_list_models        list models on a backend
//   llm_pull_model         Ollama: pull model into cache
//   llm_delete_model       Ollama: delete cached model
//   llm_generate           single-turn completion
//   llm_chat               multi-turn chat (OpenAI-style messages[])
//   llm_embed              compute embedding vectors
//   llm_stream_to_file     stream a completion to a file (tail-able)
//   llm_compare_models     run same prompt against N models in parallel
//   llm_set_default        persist default backend/model in ~/.local-inference-mcp/config.json
//   llm_backend_health     status + version for a backend URL
//
// All outbound HTTP restricted to loopback (127.0.0.0/8, ::1). No shell
// invocation. Config writes wrapped in process.umask(0o077).

import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import { promises as fs, createWriteStream } from "node:fs";
import path from "node:path";
import os from "node:os";
import dns from "node:dns/promises";

// ─────────────────────────────────────────────────────────────────────
// Response helpers
// ─────────────────────────────────────────────────────────────────────

const ok = (obj) => ({
  content: [{ type: "text", text: JSON.stringify(obj, null, 2) }],
});

const errText = (msg, extra = {}) => ({
  content: [{ type: "text", text: JSON.stringify({ error: String(msg), ...extra }) }],
  isError: true,
});

const arg = (args, key, fallback = undefined) => {
  if (!args || typeof args !== "object") return fallback;
  const v = args[key];
  return v === undefined || v === null ? fallback : v;
};

// ─────────────────────────────────────────────────────────────────────
// Loopback enforcement
// ─────────────────────────────────────────────────────────────────────

function isLoopbackLiteral(host) {
  if (!host) return false;
  const h = host.toLowerCase();
  if (h === "localhost" || h === "localhost.") return true;
  // IPv4 literal
  const m4 = h.match(/^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/);
  if (m4) {
    const octets = [m4[1], m4[2], m4[3], m4[4]].map((n) => Number(n));
    if (octets.every((n) => n >= 0 && n <= 255)) {
      // 127.0.0.0/8
      if (octets[0] === 127) return true;
      return false;
    }
    return false;
  }
  // IPv6 literal: ::1 (with optional zone)
  if (h === "::1" || h.startsWith("::1%") || h === "[::1]") return true;
  // IPv4-mapped IPv6 loopback: ::ffff:127.0.0.1
  if (/^::ffff:127\.\d{1,3}\.\d{1,3}\.\d{1,3}$/.test(h)) return true;
  return false;
}

async function assertLoopbackURL(rawUrl) {
  let u;
  try {
    u = new URL(rawUrl);
  } catch {
    throw new Error(`invalid base URL: ${rawUrl}`);
  }
  if (u.protocol !== "http:" && u.protocol !== "https:") {
    throw new Error(`base URL must be http(s): ${u.protocol}`);
  }
  const host = u.hostname;
  if (isLoopbackLiteral(host)) return u;
  // Resolve via DNS and require ALL addresses to be loopback.
  try {
    const addrs = await dns.lookup(host, { all: true });
    if (!addrs.length) throw new Error(`no DNS results for ${host}`);
    for (const a of addrs) {
      if (!isLoopbackLiteral(a.address)) {
        throw new Error(`base URL host ${host} resolves to non-loopback ${a.address}; only 127.0.0.0/8 and ::1 are accepted`);
      }
    }
    return u;
  } catch (e) {
    throw new Error(`loopback check failed for ${host}: ${e.message || e}`);
  }
}

// ─────────────────────────────────────────────────────────────────────
// Backend detection
// ─────────────────────────────────────────────────────────────────────

const DEFAULT_BACKEND_PORTS = [
  { backend: "ollama", port: 11434, probe: "/api/tags" },
  { backend: "openai-compatible", port: 1234, probe: "/v1/models" },        // LM Studio
  { backend: "openai-compatible", port: 8080, probe: "/v1/models" },        // llama.cpp w/ --api
  { backend: "openai-compatible", port: 8000, probe: "/v1/models" },        // vLLM
  { backend: "llamacpp-native", port: 8080, probe: "/health" },             // llama.cpp server /health
];

async function probeOne(entry, timeoutMs = 1500) {
  const url = `http://127.0.0.1:${entry.port}${entry.probe}`;
  const ctrl = new AbortController();
  const to = setTimeout(() => ctrl.abort(), timeoutMs);
  try {
    const res = await fetch(url, { signal: ctrl.signal });
    if (!res.ok) return null;
    let parsed = null;
    const ct = res.headers.get("content-type") || "";
    if (ct.includes("application/json")) {
      try { parsed = await res.json(); } catch { parsed = null; }
    } else {
      try { parsed = await res.text(); } catch { parsed = null; }
    }
    return {
      backend: entry.backend,
      port: entry.port,
      baseUrl: `http://127.0.0.1:${entry.port}`,
      probe: entry.probe,
      status: res.status,
      sample: typeof parsed === "string"
        ? parsed.slice(0, 200)
        : (parsed && typeof parsed === "object" ? Object.keys(parsed).slice(0, 10) : null),
    };
  } catch {
    return null;
  } finally {
    clearTimeout(to);
  }
}

async function backendDetect() {
  const results = await Promise.all(DEFAULT_BACKEND_PORTS.map((e) => probeOne(e)));
  const detected = results.filter(Boolean);
  return { detected, probed: DEFAULT_BACKEND_PORTS.length };
}

// ─────────────────────────────────────────────────────────────────────
// HTTP with timeout
// ─────────────────────────────────────────────────────────────────────

async function httpJSON(urlObj, { method = "GET", body, timeoutMs = 30000, headers = {} } = {}) {
  const ctrl = new AbortController();
  const to = setTimeout(() => ctrl.abort(), timeoutMs);
  try {
    const opts = {
      method,
      signal: ctrl.signal,
      headers: { "content-type": "application/json", ...headers },
    };
    if (body !== undefined) opts.body = typeof body === "string" ? body : JSON.stringify(body);
    const res = await fetch(urlObj.toString(), opts);
    const ct = res.headers.get("content-type") || "";
    let parsed;
    if (ct.includes("application/json")) {
      parsed = await res.json();
    } else {
      parsed = await res.text();
    }
    return { status: res.status, ok: res.ok, headers: Object.fromEntries(res.headers.entries()), body: parsed };
  } finally {
    clearTimeout(to);
  }
}

// ─────────────────────────────────────────────────────────────────────
// Backend validators
// ─────────────────────────────────────────────────────────────────────

const VALID_BACKENDS = ["ollama", "openai-compatible", "llamacpp-native"];

function normalizeBackend(b) {
  if (typeof b !== "string") throw new Error("backend must be a string");
  const s = b.toLowerCase();
  if (!VALID_BACKENDS.includes(s)) {
    throw new Error(`backend must be one of ${VALID_BACKENDS.join(", ")}`);
  }
  return s;
}

function validModelName(s) {
  if (typeof s !== "string") return false;
  if (s.length === 0 || s.length > 256) return false;
  // Model refs: name, name:tag, org/name, org/name:tag
  return /^[A-Za-z0-9._\-/:@]+$/.test(s);
}

function validatePromptStr(s, { maxBytes = 256 * 1024 } = {}) {
  if (typeof s !== "string") throw new Error("prompt must be a string");
  if (Buffer.byteLength(s, "utf8") > maxBytes) {
    throw new Error(`prompt exceeds ${maxBytes} bytes`);
  }
  return s;
}

function validateMessagesArr(arr, { maxCount = 1024, maxBytesEach = 128 * 1024 } = {}) {
  if (!Array.isArray(arr)) throw new Error("messages must be an array");
  if (arr.length === 0) throw new Error("messages must be non-empty");
  if (arr.length > maxCount) throw new Error(`too many messages (max ${maxCount})`);
  const out = [];
  for (const m of arr) {
    if (!m || typeof m !== "object") throw new Error("each message must be an object");
    const role = typeof m.role === "string" ? m.role : "";
    if (!["system", "user", "assistant", "tool"].includes(role)) {
      throw new Error(`role must be system/user/assistant/tool (got ${role})`);
    }
    const content = typeof m.content === "string" ? m.content : "";
    if (Buffer.byteLength(content, "utf8") > maxBytesEach) {
      throw new Error(`message content exceeds ${maxBytesEach} bytes`);
    }
    out.push({ role, content });
  }
  return out;
}

function validOutputPath(p) {
  if (typeof p !== "string" || p.length === 0) throw new Error("outPath must be non-empty string");
  if (p.length > 4096) throw new Error("outPath too long");
  if (/[\u0000-\u001F]/.test(p)) throw new Error("outPath contains control characters");
  return path.resolve(p);
}

// ─────────────────────────────────────────────────────────────────────
// Backend-specific adapters
// ─────────────────────────────────────────────────────────────────────

async function listModels({ backend, baseUrl }) {
  const u = await assertLoopbackURL(baseUrl);
  if (backend === "ollama") {
    const res = await httpJSON(new URL("/api/tags", u), { timeoutMs: 10000 });
    if (!res.ok) throw new Error(`ollama /api/tags returned ${res.status}`);
    const models = (res.body.models || []).map((m) => ({
      name: m.name,
      sizeBytes: m.size,
      modifiedAt: m.modified_at,
      digest: m.digest,
      family: m.details?.family,
      parameter_size: m.details?.parameter_size,
      quantization_level: m.details?.quantization_level,
    }));
    return { backend, models };
  }
  if (backend === "openai-compatible") {
    const res = await httpJSON(new URL("/v1/models", u), { timeoutMs: 10000 });
    if (!res.ok) throw new Error(`/v1/models returned ${res.status}`);
    const data = Array.isArray(res.body.data) ? res.body.data : [];
    return { backend, models: data.map((m) => ({ id: m.id, owned_by: m.owned_by, object: m.object })) };
  }
  if (backend === "llamacpp-native") {
    // llama.cpp native /health or /props — /props reports default model.
    const res = await httpJSON(new URL("/props", u), { timeoutMs: 10000 });
    if (!res.ok) {
      // Some builds expose /health only.
      const h = await httpJSON(new URL("/health", u), { timeoutMs: 5000 });
      return { backend, models: [], note: `llama.cpp native has single loaded model (/props unavailable), /health: ${JSON.stringify(h.body)}` };
    }
    return { backend, models: [{ id: res.body?.default_generation_settings?.model || "llama.cpp loaded model", details: res.body }] };
  }
  throw new Error(`unknown backend: ${backend}`);
}

async function pullModelOllama({ baseUrl, model, insecure = false }) {
  if (!validModelName(model)) throw new Error("invalid model name");
  const u = await assertLoopbackURL(baseUrl);
  // Non-streaming pull — Ollama default is streaming NDJSON. We pass stream=false.
  const res = await httpJSON(new URL("/api/pull", u), {
    method: "POST",
    body: { name: model, insecure: Boolean(insecure), stream: false },
    timeoutMs: 30 * 60 * 1000, // 30 minutes — large models
  });
  if (!res.ok) throw new Error(`ollama /api/pull returned ${res.status}: ${JSON.stringify(res.body)}`);
  return { backend: "ollama", model, result: res.body };
}

async function deleteModelOllama({ baseUrl, model }) {
  if (!validModelName(model)) throw new Error("invalid model name");
  const u = await assertLoopbackURL(baseUrl);
  const res = await httpJSON(new URL("/api/delete", u), {
    method: "DELETE",
    body: { name: model },
    timeoutMs: 30000,
  });
  if (!res.ok && res.status !== 404) {
    throw new Error(`ollama /api/delete returned ${res.status}: ${JSON.stringify(res.body)}`);
  }
  return { backend: "ollama", model, deleted: res.ok };
}

async function generateOnce({ backend, baseUrl, model, prompt, temperature, maxTokens, stop, system }) {
  if (!validModelName(model)) throw new Error("invalid model name");
  validatePromptStr(prompt);
  const u = await assertLoopbackURL(baseUrl);
  const t0 = Date.now();
  if (backend === "ollama") {
    const body = {
      model,
      prompt,
      stream: false,
      options: {},
    };
    if (typeof system === "string") body.system = system;
    if (typeof temperature === "number") body.options.temperature = temperature;
    if (Number.isInteger(maxTokens)) body.options.num_predict = maxTokens;
    if (Array.isArray(stop)) body.options.stop = stop.slice(0, 16).filter((s) => typeof s === "string");
    const res = await httpJSON(new URL("/api/generate", u), { method: "POST", body, timeoutMs: 10 * 60 * 1000 });
    if (!res.ok) throw new Error(`ollama /api/generate ${res.status}: ${JSON.stringify(res.body)}`);
    return {
      backend,
      model,
      text: res.body.response || "",
      done: res.body.done === true,
      promptTokens: res.body.prompt_eval_count,
      completionTokens: res.body.eval_count,
      latencyMs: Date.now() - t0,
    };
  }
  if (backend === "openai-compatible") {
    // Use /v1/chat/completions with a single user message (most compatible).
    const messages = [];
    if (typeof system === "string") messages.push({ role: "system", content: system });
    messages.push({ role: "user", content: prompt });
    const body = { model, messages, stream: false };
    if (typeof temperature === "number") body.temperature = temperature;
    if (Number.isInteger(maxTokens)) body.max_tokens = maxTokens;
    if (Array.isArray(stop)) body.stop = stop.slice(0, 4).filter((s) => typeof s === "string");
    const res = await httpJSON(new URL("/v1/chat/completions", u), { method: "POST", body, timeoutMs: 10 * 60 * 1000 });
    if (!res.ok) throw new Error(`/v1/chat/completions ${res.status}: ${JSON.stringify(res.body)}`);
    const choice = res.body.choices && res.body.choices[0];
    return {
      backend,
      model,
      text: choice?.message?.content || "",
      finishReason: choice?.finish_reason,
      promptTokens: res.body.usage?.prompt_tokens,
      completionTokens: res.body.usage?.completion_tokens,
      latencyMs: Date.now() - t0,
    };
  }
  if (backend === "llamacpp-native") {
    const body = { prompt, stream: false };
    if (typeof temperature === "number") body.temperature = temperature;
    if (Number.isInteger(maxTokens)) body.n_predict = maxTokens;
    if (typeof system === "string") body.system_prompt = system;
    if (Array.isArray(stop)) body.stop = stop.slice(0, 8).filter((s) => typeof s === "string");
    const res = await httpJSON(new URL("/completion", u), { method: "POST", body, timeoutMs: 10 * 60 * 1000 });
    if (!res.ok) throw new Error(`llama.cpp /completion ${res.status}: ${JSON.stringify(res.body)}`);
    return {
      backend,
      model: res.body.model || model || "llama.cpp loaded",
      text: res.body.content || "",
      tokensPredicted: res.body.tokens_predicted,
      tokensEvaluated: res.body.tokens_evaluated,
      latencyMs: Date.now() - t0,
    };
  }
  throw new Error(`unsupported backend for generate: ${backend}`);
}

async function chatOnce({ backend, baseUrl, model, messages, temperature, maxTokens, stop }) {
  if (!validModelName(model)) throw new Error("invalid model name");
  const msgs = validateMessagesArr(messages);
  const u = await assertLoopbackURL(baseUrl);
  const t0 = Date.now();
  if (backend === "ollama") {
    const body = { model, messages: msgs, stream: false, options: {} };
    if (typeof temperature === "number") body.options.temperature = temperature;
    if (Number.isInteger(maxTokens)) body.options.num_predict = maxTokens;
    if (Array.isArray(stop)) body.options.stop = stop.slice(0, 16).filter((s) => typeof s === "string");
    const res = await httpJSON(new URL("/api/chat", u), { method: "POST", body, timeoutMs: 10 * 60 * 1000 });
    if (!res.ok) throw new Error(`ollama /api/chat ${res.status}: ${JSON.stringify(res.body)}`);
    return {
      backend,
      model,
      message: res.body.message || { role: "assistant", content: "" },
      promptTokens: res.body.prompt_eval_count,
      completionTokens: res.body.eval_count,
      latencyMs: Date.now() - t0,
    };
  }
  if (backend === "openai-compatible") {
    const body = { model, messages: msgs, stream: false };
    if (typeof temperature === "number") body.temperature = temperature;
    if (Number.isInteger(maxTokens)) body.max_tokens = maxTokens;
    if (Array.isArray(stop)) body.stop = stop.slice(0, 4).filter((s) => typeof s === "string");
    const res = await httpJSON(new URL("/v1/chat/completions", u), { method: "POST", body, timeoutMs: 10 * 60 * 1000 });
    if (!res.ok) throw new Error(`/v1/chat/completions ${res.status}: ${JSON.stringify(res.body)}`);
    const choice = res.body.choices && res.body.choices[0];
    return {
      backend,
      model,
      message: choice?.message || { role: "assistant", content: "" },
      finishReason: choice?.finish_reason,
      promptTokens: res.body.usage?.prompt_tokens,
      completionTokens: res.body.usage?.completion_tokens,
      latencyMs: Date.now() - t0,
    };
  }
  if (backend === "llamacpp-native") {
    // Render messages into a single prompt with role prefixes.
    const rendered = msgs.map((m) => `${m.role.toUpperCase()}: ${m.content}`).join("\n") + "\nASSISTANT:";
    const body = { prompt: rendered, stream: false };
    if (typeof temperature === "number") body.temperature = temperature;
    if (Number.isInteger(maxTokens)) body.n_predict = maxTokens;
    const res = await httpJSON(new URL("/completion", u), { method: "POST", body, timeoutMs: 10 * 60 * 1000 });
    if (!res.ok) throw new Error(`llama.cpp /completion ${res.status}: ${JSON.stringify(res.body)}`);
    return {
      backend,
      model: res.body.model || model || "llama.cpp loaded",
      message: { role: "assistant", content: res.body.content || "" },
      latencyMs: Date.now() - t0,
    };
  }
  throw new Error(`unsupported backend for chat: ${backend}`);
}

async function embedOnce({ backend, baseUrl, model, input }) {
  if (!validModelName(model)) throw new Error("invalid model name");
  const inputs = Array.isArray(input) ? input : [input];
  if (inputs.length === 0) throw new Error("input must be non-empty");
  if (inputs.length > 64) throw new Error("too many inputs (max 64)");
  for (const s of inputs) validatePromptStr(String(s), { maxBytes: 64 * 1024 });
  const u = await assertLoopbackURL(baseUrl);
  const t0 = Date.now();
  if (backend === "ollama") {
    // Ollama /api/embeddings accepts single prompt per call; loop.
    const embeddings = [];
    for (const s of inputs) {
      const res = await httpJSON(new URL("/api/embeddings", u), {
        method: "POST",
        body: { model, prompt: String(s) },
        timeoutMs: 2 * 60 * 1000,
      });
      if (!res.ok) throw new Error(`ollama /api/embeddings ${res.status}: ${JSON.stringify(res.body)}`);
      embeddings.push(res.body.embedding || []);
    }
    return { backend, model, count: embeddings.length, dim: embeddings[0]?.length || 0, embeddings, latencyMs: Date.now() - t0 };
  }
  if (backend === "openai-compatible") {
    const res = await httpJSON(new URL("/v1/embeddings", u), {
      method: "POST",
      body: { model, input: inputs.length === 1 ? inputs[0] : inputs },
      timeoutMs: 2 * 60 * 1000,
    });
    if (!res.ok) throw new Error(`/v1/embeddings ${res.status}: ${JSON.stringify(res.body)}`);
    const data = Array.isArray(res.body.data) ? res.body.data : [];
    const embeddings = data.map((d) => d.embedding || []);
    return { backend, model, count: embeddings.length, dim: embeddings[0]?.length || 0, embeddings, latencyMs: Date.now() - t0 };
  }
  if (backend === "llamacpp-native") {
    const embeddings = [];
    for (const s of inputs) {
      const res = await httpJSON(new URL("/embedding", u), {
        method: "POST",
        body: { content: String(s) },
        timeoutMs: 2 * 60 * 1000,
      });
      if (!res.ok) throw new Error(`llama.cpp /embedding ${res.status}: ${JSON.stringify(res.body)}`);
      embeddings.push(res.body.embedding || []);
    }
    return { backend, model: model || "llama.cpp loaded", count: embeddings.length, dim: embeddings[0]?.length || 0, embeddings, latencyMs: Date.now() - t0 };
  }
  throw new Error(`unsupported backend for embed: ${backend}`);
}

// ─────────────────────────────────────────────────────────────────────
// Stream to file — appends newline-delimited tokens as they arrive.
// ─────────────────────────────────────────────────────────────────────

async function streamToFile({ backend, baseUrl, model, prompt, outPath, temperature, maxTokens, system }) {
  if (!validModelName(model)) throw new Error("invalid model name");
  validatePromptStr(prompt);
  const outAbs = validOutputPath(outPath);
  const u = await assertLoopbackURL(baseUrl);
  const priorMask = process.umask(0o077);
  let fh;
  let stream;
  try {
    fh = await fs.open(outAbs, "w", 0o600);
    stream = fh.createWriteStream();
  } finally {
    process.umask(priorMask);
  }
  const t0 = Date.now();
  const ctrl = new AbortController();
  const walltimeout = setTimeout(() => ctrl.abort(), 10 * 60 * 1000);
  let totalChars = 0;
  let fullText = "";
  try {
    if (backend === "ollama") {
      const body = { model, prompt, stream: true, options: {} };
      if (typeof system === "string") body.system = system;
      if (typeof temperature === "number") body.options.temperature = temperature;
      if (Number.isInteger(maxTokens)) body.options.num_predict = maxTokens;
      const res = await fetch(new URL("/api/generate", u).toString(), {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify(body),
        signal: ctrl.signal,
      });
      if (!res.ok) throw new Error(`ollama stream ${res.status}`);
      let tail = "";
      for await (const chunk of res.body) {
        tail += Buffer.from(chunk).toString("utf8");
        let nl;
        while ((nl = tail.indexOf("\n")) !== -1) {
          const line = tail.slice(0, nl).trim();
          tail = tail.slice(nl + 1);
          if (!line) continue;
          try {
            const obj = JSON.parse(line);
            const t = obj.response || "";
            if (t) {
              stream.write(t);
              fullText += t;
              totalChars += t.length;
            }
          } catch {
            // Non-JSON line; ignore.
          }
        }
      }
    } else if (backend === "openai-compatible") {
      const messages = [];
      if (typeof system === "string") messages.push({ role: "system", content: system });
      messages.push({ role: "user", content: prompt });
      const body = { model, messages, stream: true };
      if (typeof temperature === "number") body.temperature = temperature;
      if (Number.isInteger(maxTokens)) body.max_tokens = maxTokens;
      const res = await fetch(new URL("/v1/chat/completions", u).toString(), {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify(body),
        signal: ctrl.signal,
      });
      if (!res.ok) throw new Error(`/v1/chat/completions stream ${res.status}`);
      let tail = "";
      for await (const chunk of res.body) {
        tail += Buffer.from(chunk).toString("utf8");
        let nl;
        while ((nl = tail.indexOf("\n")) !== -1) {
          let line = tail.slice(0, nl).trim();
          tail = tail.slice(nl + 1);
          if (!line) continue;
          if (line.startsWith("data:")) line = line.slice(5).trim();
          if (line === "[DONE]") continue;
          try {
            const obj = JSON.parse(line);
            const delta = obj.choices?.[0]?.delta?.content || "";
            if (delta) {
              stream.write(delta);
              fullText += delta;
              totalChars += delta.length;
            }
          } catch {
            // Ignore malformed SSE line.
          }
        }
      }
    } else if (backend === "llamacpp-native") {
      const body = { prompt, stream: true };
      if (typeof temperature === "number") body.temperature = temperature;
      if (Number.isInteger(maxTokens)) body.n_predict = maxTokens;
      if (typeof system === "string") body.system_prompt = system;
      const res = await fetch(new URL("/completion", u).toString(), {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify(body),
        signal: ctrl.signal,
      });
      if (!res.ok) throw new Error(`llama.cpp stream ${res.status}`);
      let tail = "";
      for await (const chunk of res.body) {
        tail += Buffer.from(chunk).toString("utf8");
        let nl;
        while ((nl = tail.indexOf("\n")) !== -1) {
          let line = tail.slice(0, nl).trim();
          tail = tail.slice(nl + 1);
          if (!line) continue;
          if (line.startsWith("data:")) line = line.slice(5).trim();
          if (!line) continue;
          try {
            const obj = JSON.parse(line);
            const t = obj.content || "";
            if (t) {
              stream.write(t);
              fullText += t;
              totalChars += t.length;
            }
            if (obj.stop) break;
          } catch {
            // Ignore.
          }
        }
      }
    } else {
      throw new Error(`unsupported backend for stream: ${backend}`);
    }
  } finally {
    clearTimeout(walltimeout);
    await new Promise((r) => stream.end(r));
    await fh.close();
  }
  const durationMs = Date.now() - t0;
  return {
    ok: true,
    backend,
    model,
    outPath: outAbs,
    chars: totalChars,
    durationMs,
    charsPerSec: durationMs > 0 ? Number(((totalChars * 1000) / durationMs).toFixed(2)) : 0,
    previewTail: fullText.slice(-200),
  };
}

// ─────────────────────────────────────────────────────────────────────
// Compare N models — parallel generate against each.
// ─────────────────────────────────────────────────────────────────────

async function compareModels({ targets, prompt, temperature, maxTokens }) {
  if (!Array.isArray(targets) || targets.length === 0) throw new Error("targets must be non-empty array");
  if (targets.length > 8) throw new Error("too many targets (max 8)");
  validatePromptStr(prompt);
  for (const t of targets) {
    if (!t || typeof t !== "object") throw new Error("each target must be an object");
    if (typeof t.baseUrl !== "string") throw new Error("target.baseUrl required");
    if (!validModelName(t.model)) throw new Error(`invalid model in target: ${t.model}`);
    normalizeBackend(t.backend);
  }
  const runs = await Promise.all(targets.map(async (t) => {
    try {
      const res = await generateOnce({
        backend: normalizeBackend(t.backend),
        baseUrl: t.baseUrl,
        model: t.model,
        prompt,
        temperature,
        maxTokens,
      });
      return { target: { backend: t.backend, baseUrl: t.baseUrl, model: t.model }, ok: true, ...res };
    } catch (e) {
      return { target: { backend: t.backend, baseUrl: t.baseUrl, model: t.model }, ok: false, error: e.message || String(e) };
    }
  }));
  // Rank by latency (successful runs only).
  const ranked = runs.filter((r) => r.ok).sort((a, b) => (a.latencyMs || 0) - (b.latencyMs || 0));
  return { runs, fastestModel: ranked[0]?.target?.model || null, targetCount: targets.length };
}

// ─────────────────────────────────────────────────────────────────────
// Config persistence — ~/.local-inference-mcp/config.json @ 0600.
// ─────────────────────────────────────────────────────────────────────

function configPath() {
  return path.join(os.homedir(), ".local-inference-mcp", "config.json");
}

async function loadConfig() {
  const p = configPath();
  try {
    const raw = await fs.readFile(p, "utf8");
    return { path: p, config: JSON.parse(raw) };
  } catch (e) {
    if (e.code === "ENOENT") return { path: p, config: {} };
    throw e;
  }
}

async function saveConfig(next) {
  const p = configPath();
  const dir = path.dirname(p);
  const prior = process.umask(0o077);
  try {
    await fs.mkdir(dir, { recursive: true, mode: 0o700 });
    await fs.writeFile(p, JSON.stringify(next, null, 2), { mode: 0o600 });
    try {
      await fs.chmod(p, 0o600);
    } catch {}
  } finally {
    process.umask(prior);
  }
  return p;
}

async function setDefault({ backend, baseUrl, model }) {
  normalizeBackend(backend);
  await assertLoopbackURL(baseUrl);
  if (!validModelName(model)) throw new Error("invalid model name");
  const { config } = await loadConfig();
  const next = {
    ...config,
    defaultBackend: backend,
    defaultBaseUrl: baseUrl,
    defaultModel: model,
    updatedAt: new Date().toISOString(),
  };
  const savedPath = await saveConfig(next);
  return { ok: true, path: savedPath, config: next };
}

// ─────────────────────────────────────────────────────────────────────
// Backend health — version/status for one URL.
// ─────────────────────────────────────────────────────────────────────

async function backendHealth({ backend, baseUrl }) {
  const u = await assertLoopbackURL(baseUrl);
  const b = normalizeBackend(backend);
  if (b === "ollama") {
    const version = await httpJSON(new URL("/api/version", u), { timeoutMs: 5000 });
    const tags = await httpJSON(new URL("/api/tags", u), { timeoutMs: 5000 });
    return {
      backend: b,
      baseUrl: u.toString(),
      reachable: version.ok && tags.ok,
      version: version.body?.version,
      modelCount: Array.isArray(tags.body?.models) ? tags.body.models.length : null,
    };
  }
  if (b === "openai-compatible") {
    const r = await httpJSON(new URL("/v1/models", u), { timeoutMs: 5000 });
    return {
      backend: b,
      baseUrl: u.toString(),
      reachable: r.ok,
      status: r.status,
      modelCount: Array.isArray(r.body?.data) ? r.body.data.length : null,
    };
  }
  if (b === "llamacpp-native") {
    const r = await httpJSON(new URL("/health", u), { timeoutMs: 5000 });
    return {
      backend: b,
      baseUrl: u.toString(),
      reachable: r.ok,
      status: r.status,
      body: r.body,
    };
  }
  throw new Error(`unknown backend: ${b}`);
}

// ─────────────────────────────────────────────────────────────────────
// Tool catalog
// ─────────────────────────────────────────────────────────────────────

const BackendSchema = { type: "string", enum: VALID_BACKENDS };
const BaseUrlSchema = { type: "string", description: "Base URL on 127.0.0.1 / ::1 / localhost — non-loopback hosts are rejected." };

const TOOLS = [
  {
    name: "llm_backend_detect",
    description: "Probe 127.0.0.1 on known ports for Ollama (11434), LM Studio (1234), llama.cpp (8080), vLLM (8000). Returns detected backends with sample data.",
    inputSchema: { type: "object", properties: {}, additionalProperties: false },
  },
  {
    name: "llm_list_models",
    description: "List models available on a backend.",
    inputSchema: {
      type: "object",
      properties: { backend: BackendSchema, baseUrl: BaseUrlSchema },
      required: ["backend", "baseUrl"],
      additionalProperties: false,
    },
  },
  {
    name: "llm_pull_model",
    description: "Pull a model into the Ollama cache (non-streaming). Can take many minutes for large models.",
    inputSchema: {
      type: "object",
      properties: {
        baseUrl: BaseUrlSchema,
        model: { type: "string", description: "Model ref, e.g. llama3.1:8b, qwen2.5:7b-instruct" },
        insecure: { type: "boolean" },
      },
      required: ["baseUrl", "model"],
      additionalProperties: false,
    },
  },
  {
    name: "llm_delete_model",
    description: "Delete a cached Ollama model.",
    inputSchema: {
      type: "object",
      properties: { baseUrl: BaseUrlSchema, model: { type: "string" } },
      required: ["baseUrl", "model"],
      additionalProperties: false,
    },
  },
  {
    name: "llm_generate",
    description: "Single-turn completion. Returns full text + token counts + latency.",
    inputSchema: {
      type: "object",
      properties: {
        backend: BackendSchema,
        baseUrl: BaseUrlSchema,
        model: { type: "string" },
        prompt: { type: "string" },
        system: { type: "string" },
        temperature: { type: "number", minimum: 0, maximum: 2 },
        maxTokens: { type: "integer", minimum: 1, maximum: 32768 },
        stop: { type: "array", items: { type: "string" }, maxItems: 16 },
      },
      required: ["backend", "baseUrl", "model", "prompt"],
      additionalProperties: false,
    },
  },
  {
    name: "llm_chat",
    description: "Multi-turn chat. messages[] is OpenAI-style with role in {system,user,assistant,tool}.",
    inputSchema: {
      type: "object",
      properties: {
        backend: BackendSchema,
        baseUrl: BaseUrlSchema,
        model: { type: "string" },
        messages: {
          type: "array",
          items: {
            type: "object",
            properties: {
              role: { type: "string", enum: ["system", "user", "assistant", "tool"] },
              content: { type: "string" },
            },
            required: ["role", "content"],
            additionalProperties: true,
          },
        },
        temperature: { type: "number", minimum: 0, maximum: 2 },
        maxTokens: { type: "integer", minimum: 1, maximum: 32768 },
        stop: { type: "array", items: { type: "string" }, maxItems: 16 },
      },
      required: ["backend", "baseUrl", "model", "messages"],
      additionalProperties: false,
    },
  },
  {
    name: "llm_embed",
    description: "Compute embedding vectors. input may be a string or array of strings.",
    inputSchema: {
      type: "object",
      properties: {
        backend: BackendSchema,
        baseUrl: BaseUrlSchema,
        model: { type: "string" },
        input: {
          oneOf: [
            { type: "string" },
            { type: "array", items: { type: "string" }, maxItems: 64 },
          ],
        },
      },
      required: ["backend", "baseUrl", "model", "input"],
      additionalProperties: false,
    },
  },
  {
    name: "llm_stream_to_file",
    description: "Stream a completion to outPath as tokens arrive. File is created at mode 0600 and can be tailed during the run. Wall-clock timeout 10 minutes.",
    inputSchema: {
      type: "object",
      properties: {
        backend: BackendSchema,
        baseUrl: BaseUrlSchema,
        model: { type: "string" },
        prompt: { type: "string" },
        system: { type: "string" },
        outPath: { type: "string" },
        temperature: { type: "number", minimum: 0, maximum: 2 },
        maxTokens: { type: "integer", minimum: 1, maximum: 32768 },
      },
      required: ["backend", "baseUrl", "model", "prompt", "outPath"],
      additionalProperties: false,
    },
  },
  {
    name: "llm_compare_models",
    description: "Run the same prompt against up to 8 (backend, baseUrl, model) triples in parallel and return outputs + latencies + fastest.",
    inputSchema: {
      type: "object",
      properties: {
        targets: {
          type: "array",
          minItems: 1,
          maxItems: 8,
          items: {
            type: "object",
            properties: {
              backend: BackendSchema,
              baseUrl: BaseUrlSchema,
              model: { type: "string" },
            },
            required: ["backend", "baseUrl", "model"],
            additionalProperties: false,
          },
        },
        prompt: { type: "string" },
        temperature: { type: "number", minimum: 0, maximum: 2 },
        maxTokens: { type: "integer", minimum: 1, maximum: 32768 },
      },
      required: ["targets", "prompt"],
      additionalProperties: false,
    },
  },
  {
    name: "llm_set_default",
    description: "Persist a default (backend, baseUrl, model) triple to ~/.local-inference-mcp/config.json (mode 0600).",
    inputSchema: {
      type: "object",
      properties: {
        backend: BackendSchema,
        baseUrl: BaseUrlSchema,
        model: { type: "string" },
      },
      required: ["backend", "baseUrl", "model"],
      additionalProperties: false,
    },
  },
  {
    name: "llm_backend_health",
    description: "Return reachability + version (if available) + model count for a backend URL.",
    inputSchema: {
      type: "object",
      properties: { backend: BackendSchema, baseUrl: BaseUrlSchema },
      required: ["backend", "baseUrl"],
      additionalProperties: false,
    },
  },
];

// ─────────────────────────────────────────────────────────────────────
// Server wiring
// ─────────────────────────────────────────────────────────────────────

const server = new Server(
  { name: "local-inference-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } },
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const name = req.params.name;
  const args = req.params.arguments || {};
  try {
    switch (name) {
      case "llm_backend_detect":
        return ok(await backendDetect());
      case "llm_list_models":
        return ok(await listModels({
          backend: normalizeBackend(arg(args, "backend")),
          baseUrl: arg(args, "baseUrl"),
        }));
      case "llm_pull_model":
        return ok(await pullModelOllama({
          baseUrl: arg(args, "baseUrl"),
          model: arg(args, "model"),
          insecure: arg(args, "insecure", false),
        }));
      case "llm_delete_model":
        return ok(await deleteModelOllama({
          baseUrl: arg(args, "baseUrl"),
          model: arg(args, "model"),
        }));
      case "llm_generate":
        return ok(await generateOnce({
          backend: normalizeBackend(arg(args, "backend")),
          baseUrl: arg(args, "baseUrl"),
          model: arg(args, "model"),
          prompt: arg(args, "prompt"),
          system: arg(args, "system"),
          temperature: arg(args, "temperature"),
          maxTokens: arg(args, "maxTokens"),
          stop: arg(args, "stop"),
        }));
      case "llm_chat":
        return ok(await chatOnce({
          backend: normalizeBackend(arg(args, "backend")),
          baseUrl: arg(args, "baseUrl"),
          model: arg(args, "model"),
          messages: arg(args, "messages"),
          temperature: arg(args, "temperature"),
          maxTokens: arg(args, "maxTokens"),
          stop: arg(args, "stop"),
        }));
      case "llm_embed":
        return ok(await embedOnce({
          backend: normalizeBackend(arg(args, "backend")),
          baseUrl: arg(args, "baseUrl"),
          model: arg(args, "model"),
          input: arg(args, "input"),
        }));
      case "llm_stream_to_file":
        return ok(await streamToFile({
          backend: normalizeBackend(arg(args, "backend")),
          baseUrl: arg(args, "baseUrl"),
          model: arg(args, "model"),
          prompt: arg(args, "prompt"),
          system: arg(args, "system"),
          outPath: arg(args, "outPath"),
          temperature: arg(args, "temperature"),
          maxTokens: arg(args, "maxTokens"),
        }));
      case "llm_compare_models":
        return ok(await compareModels({
          targets: arg(args, "targets"),
          prompt: arg(args, "prompt"),
          temperature: arg(args, "temperature"),
          maxTokens: arg(args, "maxTokens"),
        }));
      case "llm_set_default":
        return ok(await setDefault({
          backend: arg(args, "backend"),
          baseUrl: arg(args, "baseUrl"),
          model: arg(args, "model"),
        }));
      case "llm_backend_health":
        return ok(await backendHealth({
          backend: arg(args, "backend"),
          baseUrl: arg(args, "baseUrl"),
        }));
      default:
        return errText(`unknown tool: ${name}`);
    }
  } catch (e) {
    return errText(e && e.message ? e.message : String(e));
  }
});

async function main() {
  const transport = new StdioServerTransport();
  await server.connect(transport);
}

main().catch((e) => {
  console.error(`[local-inference-mcp] fatal: ${e && e.message ? e.message : e}`);
  process.exit(1);
});
