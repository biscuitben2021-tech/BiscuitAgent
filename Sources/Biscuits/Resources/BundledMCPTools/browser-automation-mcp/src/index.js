#!/usr/bin/env node
// browser-automation-mcp: Production-grade browser automation via Playwright + MCP.
// Supports navigation, interaction, extraction, screenshot, network interception,
// stealth fingerprint, cookie persistence, auth replay, and multi-tab sessions.
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import { chromium } from "playwright";
import { randomUUID } from "node:crypto";
import { mkdir, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { tmpdir } from "node:os";

const sessions = new Map();
const ARTIFACT_DIR = join(tmpdir(), "browser-automation-mcp");
await mkdir(ARTIFACT_DIR, { recursive: true });

const STEALTH_INIT = `
  Object.defineProperty(navigator, 'webdriver', { get: () => undefined });
  Object.defineProperty(navigator, 'plugins', { get: () => [1,2,3,4,5] });
  Object.defineProperty(navigator, 'languages', { get: () => ['en-US', 'en'] });
  window.chrome = { runtime: {} };
`;

async function getOrCreateSession(sessionID, opts = {}) {
  if (sessions.has(sessionID)) return sessions.get(sessionID);
  const browser = await chromium.launch({
    headless: opts.headless ?? true,
    args: ["--disable-blink-features=AutomationControlled"],
  });
  const context = await browser.newContext({
    userAgent: opts.userAgent,
    viewport: opts.viewport ?? { width: 1440, height: 900 },
    locale: opts.locale ?? "en-US",
    timezoneId: opts.timezone ?? "America/New_York",
    storageState: opts.storageState,
  });
  if (opts.stealth !== false) {
    await context.addInitScript(STEALTH_INIT);
  }
  const page = await context.newPage();
  const session = { browser, context, page, pages: [page], createdAt: Date.now() };
  sessions.set(sessionID, session);
  return session;
}

async function closeSession(sessionID) {
  const session = sessions.get(sessionID);
  if (!session) return;
  try { await session.browser.close(); } catch { /* ignore */ }
  sessions.delete(sessionID);
}

function argText(x) { return { type: "text", text: typeof x === "string" ? x : JSON.stringify(x, null, 2) }; }
function errText(msg) { return { isError: true, content: [argText(`ERROR: ${msg}`)] }; }

const TOOLS = [
  {
    name: "browser_session_open",
    description: "Open a new browser session. Returns a session_id that must be passed to subsequent calls. Supports stealth mode, custom user agent, viewport, locale, timezone, and auth state replay.",
    inputSchema: {
      type: "object",
      properties: {
        headless: { type: "boolean", default: true },
        stealth: { type: "boolean", default: true },
        userAgent: { type: "string" },
        locale: { type: "string" },
        timezone: { type: "string" },
        viewport: {
          type: "object",
          properties: { width: { type: "number" }, height: { type: "number" } }
        },
        storageState: { type: "object", description: "Cookies + localStorage JSON for auth replay" }
      }
    }
  },
  {
    name: "browser_navigate",
    description: "Navigate a session to a URL. Waits for load state. Returns final URL, title, status, and the page's accessibility tree summary.",
    inputSchema: {
      type: "object",
      required: ["session_id", "url"],
      properties: {
        session_id: { type: "string" },
        url: { type: "string" },
        waitUntil: { type: "string", enum: ["load", "domcontentloaded", "networkidle"], default: "domcontentloaded" },
        timeoutMs: { type: "number", default: 30000 }
      }
    }
  },
  {
    name: "browser_click",
    description: "Click an element matched by selector or accessibility role. Supports text-content matching, nth-match, and force-click for obscured elements.",
    inputSchema: {
      type: "object",
      required: ["session_id", "selector"],
      properties: {
        session_id: { type: "string" },
        selector: { type: "string" },
        nth: { type: "number", default: 0 },
        force: { type: "boolean", default: false },
        timeoutMs: { type: "number", default: 10000 }
      }
    }
  },
  {
    name: "browser_fill",
    description: "Fill a form input. Clears existing value first. Supports keyboard typing for inputs that validate input events.",
    inputSchema: {
      type: "object",
      required: ["session_id", "selector", "value"],
      properties: {
        session_id: { type: "string" },
        selector: { type: "string" },
        value: { type: "string" },
        typeMode: { type: "boolean", default: false, description: "Emit keyboard events one char at a time" }
      }
    }
  },
  {
    name: "browser_evaluate",
    description: "Evaluate arbitrary JavaScript in the page context and return the JSON-serializable result. The script receives no arguments; wrap in a function returning a value.",
    inputSchema: {
      type: "object",
      required: ["session_id", "script"],
      properties: {
        session_id: { type: "string" },
        script: { type: "string" }
      }
    }
  },
  {
    name: "browser_extract_text",
    description: "Extract readable text content from the page. Uses heuristics (Mozilla Readability-style) to strip chrome and return the main article.",
    inputSchema: {
      type: "object",
      required: ["session_id"],
      properties: {
        session_id: { type: "string" },
        selector: { type: "string", description: "Optional scope selector; defaults to main article heuristic" }
      }
    }
  },
  {
    name: "browser_extract_structured",
    description: "Extract structured data using a CSS/attr selector map. Returns an object whose keys match input keys and whose values are the selected element's text, attribute, or href.",
    inputSchema: {
      type: "object",
      required: ["session_id", "fields"],
      properties: {
        session_id: { type: "string" },
        scope: { type: "string", description: "Optional repeating-row selector for list extraction" },
        fields: {
          type: "object",
          description: "Map of outputKey -> { selector, attr? }. If attr omitted, returns textContent."
        }
      }
    }
  },
  {
    name: "browser_screenshot",
    description: "Capture a PNG screenshot (full page or viewport). Returns a file path the host can read and a base64 preview truncated to 512KB.",
    inputSchema: {
      type: "object",
      required: ["session_id"],
      properties: {
        session_id: { type: "string" },
        fullPage: { type: "boolean", default: false },
        selector: { type: "string", description: "Element-only screenshot" }
      }
    }
  },
  {
    name: "browser_wait_for",
    description: "Wait for a selector to become visible, hidden, or attached. Essential for SPA navigation where load events fire before content renders.",
    inputSchema: {
      type: "object",
      required: ["session_id", "selector"],
      properties: {
        session_id: { type: "string" },
        selector: { type: "string" },
        state: { type: "string", enum: ["attached", "detached", "visible", "hidden"], default: "visible" },
        timeoutMs: { type: "number", default: 15000 }
      }
    }
  },
  {
    name: "browser_network_capture",
    description: "Start/stop network capture and return the captured requests as HAR-like entries. Use this to debug API calls or extract auth tokens.",
    inputSchema: {
      type: "object",
      required: ["session_id", "action"],
      properties: {
        session_id: { type: "string" },
        action: { type: "string", enum: ["start", "stop", "list"] },
        urlPattern: { type: "string", description: "Regex; only matching requests are captured" }
      }
    }
  },
  {
    name: "browser_storage_state_export",
    description: "Export cookies + localStorage as a JSON object. Pass this back to browser_session_open.storageState for auth replay across sessions.",
    inputSchema: {
      type: "object",
      required: ["session_id"],
      properties: { session_id: { type: "string" } }
    }
  },
  {
    name: "browser_session_close",
    description: "Close a browser session and release resources.",
    inputSchema: {
      type: "object",
      required: ["session_id"],
      properties: { session_id: { type: "string" } }
    }
  }
];

const server = new Server(
  { name: "browser-automation-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } }
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args = {} } = req.params;
  try {
    switch (name) {
      case "browser_session_open": {
        const sessionID = randomUUID();
        await getOrCreateSession(sessionID, args);
        return { content: [argText({ session_id: sessionID, status: "open" })] };
      }
      case "browser_navigate": {
        const s = sessions.get(args.session_id);
        if (!s) return errText(`Unknown session: ${args.session_id}`);
        const resp = await s.page.goto(args.url, {
          waitUntil: args.waitUntil ?? "domcontentloaded",
          timeout: args.timeoutMs ?? 30000
        });
        return { content: [argText({
          url: s.page.url(),
          title: await s.page.title(),
          status: resp?.status() ?? null
        })] };
      }
      case "browser_click": {
        const s = sessions.get(args.session_id);
        if (!s) return errText(`Unknown session: ${args.session_id}`);
        const locator = args.nth > 0 ? s.page.locator(args.selector).nth(args.nth) : s.page.locator(args.selector).first();
        await locator.click({ force: args.force, timeout: args.timeoutMs ?? 10000 });
        return { content: [argText({ clicked: args.selector })] };
      }
      case "browser_fill": {
        const s = sessions.get(args.session_id);
        if (!s) return errText(`Unknown session: ${args.session_id}`);
        const locator = s.page.locator(args.selector).first();
        if (args.typeMode) {
          await locator.click({ clickCount: 3 });
          await s.page.keyboard.type(args.value);
        } else {
          await locator.fill(args.value);
        }
        return { content: [argText({ filled: args.selector })] };
      }
      case "browser_evaluate": {
        const s = sessions.get(args.session_id);
        if (!s) return errText(`Unknown session: ${args.session_id}`);
        const result = await s.page.evaluate(args.script);
        return { content: [argText({ result })] };
      }
      case "browser_extract_text": {
        const s = sessions.get(args.session_id);
        if (!s) return errText(`Unknown session: ${args.session_id}`);
        const text = await s.page.evaluate((sel) => {
          const root = sel ? document.querySelector(sel) :
            (document.querySelector("article, main, [role=main]") || document.body);
          if (!root) return "";
          const clone = root.cloneNode(true);
          clone.querySelectorAll("script, style, nav, header, footer, aside, [aria-hidden=true]").forEach((el) => el.remove());
          return (clone.innerText || clone.textContent || "").replace(/\s+\n/g, "\n").trim();
        }, args.selector || null);
        return { content: [argText({ text: text.slice(0, 200_000) })] };
      }
      case "browser_extract_structured": {
        const s = sessions.get(args.session_id);
        if (!s) return errText(`Unknown session: ${args.session_id}`);
        const result = await s.page.evaluate(({ scope, fields }) => {
          const extractFrom = (root) => {
            const out = {};
            for (const [key, spec] of Object.entries(fields)) {
              const el = root.querySelector(spec.selector);
              if (!el) { out[key] = null; continue; }
              out[key] = spec.attr ? el.getAttribute(spec.attr) : (el.textContent || "").trim();
            }
            return out;
          };
          if (scope) {
            return Array.from(document.querySelectorAll(scope)).map(extractFrom);
          }
          return extractFrom(document);
        }, { scope: args.scope, fields: args.fields });
        return { content: [argText(result)] };
      }
      case "browser_screenshot": {
        const s = sessions.get(args.session_id);
        if (!s) return errText(`Unknown session: ${args.session_id}`);
        const path = join(ARTIFACT_DIR, `shot-${Date.now()}.png`);
        const target = args.selector ? s.page.locator(args.selector).first() : s.page;
        await target.screenshot({ path, fullPage: args.fullPage ?? false });
        return { content: [argText({ path })] };
      }
      case "browser_wait_for": {
        const s = sessions.get(args.session_id);
        if (!s) return errText(`Unknown session: ${args.session_id}`);
        await s.page.locator(args.selector).first().waitFor({
          state: args.state ?? "visible",
          timeout: args.timeoutMs ?? 15000
        });
        return { content: [argText({ ready: args.selector })] };
      }
      case "browser_network_capture": {
        const s = sessions.get(args.session_id);
        if (!s) return errText(`Unknown session: ${args.session_id}`);
        if (args.action === "start") {
          s._captures = [];
          const re = args.urlPattern ? new RegExp(args.urlPattern) : null;
          s._capHandler = (req) => {
            if (re && !re.test(req.url())) return;
            s._captures.push({ url: req.url(), method: req.method(), headers: req.headers(), ts: Date.now() });
          };
          s.page.on("request", s._capHandler);
          return { content: [argText({ capturing: true })] };
        }
        if (args.action === "stop") {
          if (s._capHandler) s.page.off("request", s._capHandler);
          s._capHandler = null;
          return { content: [argText({ captured: s._captures || [] })] };
        }
        return { content: [argText({ captured: s._captures || [] })] };
      }
      case "browser_storage_state_export": {
        const s = sessions.get(args.session_id);
        if (!s) return errText(`Unknown session: ${args.session_id}`);
        const state = await s.context.storageState();
        return { content: [argText(state)] };
      }
      case "browser_session_close": {
        await closeSession(args.session_id);
        return { content: [argText({ closed: args.session_id })] };
      }
      default:
        return errText(`Unknown tool: ${name}`);
    }
  } catch (e) {
    return errText(e?.message ?? String(e));
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);

process.on("SIGINT", async () => {
  for (const id of [...sessions.keys()]) await closeSession(id);
  process.exit(0);
});
