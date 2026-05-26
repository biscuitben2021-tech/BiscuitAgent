#!/usr/bin/env node
// docusign-esign-mcp — DocuSign eSignature REST API v2.1 MCP server.
// Auth: JWT Grant (RFC 7523) self-minted in-process.
// Account-host base URI is auto-discovered from userinfo and cached.
// All mutations require { confirm: true }; voids require voided_reason.

import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import { readFileSync } from "node:fs";
import { createSign } from "node:crypto";

const IK = process.env.DOCUSIGN_INTEGRATION_KEY;
const USER_ID = process.env.DOCUSIGN_USER_ID;
const KEY_PATH = process.env.DOCUSIGN_PRIVATE_KEY_PATH;
const AUTH_BASE = (process.env.DOCUSIGN_BASE_URL || "https://account.docusign.com").replace(/\/+$/, "");
const ACCOUNT_ID_ENV = process.env.DOCUSIGN_ACCOUNT_ID || null;
const REQUEST_TIMEOUT_MS = 30_000;
const MAX_RESPONSE_BYTES = 25 * 1024 * 1024;

let PRIVATE_KEY = null;
let PRIVATE_KEY_ERROR = null;
if (KEY_PATH) {
  try {
    PRIVATE_KEY = readFileSync(KEY_PATH, "utf8");
  } catch (e) {
    PRIVATE_KEY_ERROR = e.message || String(e);
  }
}

let cachedToken = null; // { token, exp, base_uri, account_id }

// -------- helpers --------

function scrubError(err) {
  let msg = err && err.message ? String(err.message) : String(err);
  msg = msg.replace(/Authorization:\s*Bearer\s+[^\s,]+/gi, "Authorization: Bearer [redacted]");
  msg = msg.replace(/-----BEGIN [A-Z ]+-----[\s\S]+?-----END [A-Z ]+-----/g, "[redacted-key]");
  if (cachedToken && cachedToken.token) msg = msg.split(cachedToken.token).join("[redacted-token]");
  if (IK) msg = msg.split(IK).join("[redacted-ik]");
  return msg.slice(0, 2000);
}
function requireDocuSignCredentials() {
  if (!IK || !USER_ID || !KEY_PATH) {
    throw new Error("DocuSign is not configured: set DOCUSIGN_INTEGRATION_KEY, DOCUSIGN_USER_ID, and DOCUSIGN_PRIVATE_KEY_PATH.");
  }
  if (PRIVATE_KEY_ERROR) throw new Error(`DocuSign private key could not be read: ${PRIVATE_KEY_ERROR}`);
  if (!PRIVATE_KEY) throw new Error("DocuSign private key is unavailable.");
}

function requireConfirm(args, toolName) {
  if (!args || args.confirm !== true) throw new Error(`${toolName} is a mutating call. Re-run with { "confirm": true } to proceed.`);
}
function ensureString(v, name) {
  if (typeof v !== "string" || !v.trim()) throw new Error(`Argument '${name}' must be a non-empty string`);
  return v;
}
function b64url(buf) {
  return Buffer.from(buf).toString("base64").replace(/=+$/, "").replace(/\+/g, "-").replace(/\//g, "_");
}

async function mintToken() {
  requireDocuSignCredentials();
  const now = Math.floor(Date.now() / 1000);
  if (cachedToken && cachedToken.exp - now > 120) return cachedToken;
  const header = { alg: "RS256", typ: "JWT" };
  const claim = {
    iss: IK,
    sub: USER_ID,
    aud: AUTH_BASE.replace(/^https?:\/\//, ""),
    iat: now,
    exp: now + 3600,
    scope: "signature impersonation",
  };
  const headerB64 = b64url(JSON.stringify(header));
  const claimB64 = b64url(JSON.stringify(claim));
  const signingInput = `${headerB64}.${claimB64}`;
  const signer = createSign("RSA-SHA256");
  signer.update(signingInput);
  const sig = signer.sign(PRIVATE_KEY);
  const jwt = `${signingInput}.${b64url(sig)}`;

  const ctl = new AbortController();
  const timer = setTimeout(() => ctl.abort(), REQUEST_TIMEOUT_MS);
  let res;
  try {
    res = await fetch(`${AUTH_BASE}/oauth/token`, {
      method: "POST",
      headers: { "Content-Type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({
        grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer",
        assertion: jwt,
      }),
      signal: ctl.signal,
    });
  } finally { clearTimeout(timer); }
  const txt = await res.text();
  if (!res.ok) {
    throw new Error(`DocuSign token exchange failed ${res.status}: ${txt.slice(0, 500)}. If consent_required: visit ${AUTH_BASE}/oauth/auth?response_type=code&scope=signature%20impersonation&client_id=${IK}&redirect_uri=https://www.docusign.com to grant consent once.`);
  }
  const json = JSON.parse(txt);

  // Discover base_uri + account_id via userinfo.
  const ui = await fetch(`${AUTH_BASE}/oauth/userinfo`, {
    headers: { Authorization: `Bearer ${json.access_token}` },
  });
  const uiTxt = await ui.text();
  if (!ui.ok) throw new Error(`DocuSign userinfo failed ${ui.status}: ${uiTxt.slice(0, 400)}`);
  const uiJson = JSON.parse(uiTxt);
  const targetAccount =
    (ACCOUNT_ID_ENV && (uiJson.accounts || []).find((a) => a.account_id === ACCOUNT_ID_ENV)) ||
    (uiJson.accounts || []).find((a) => a.is_default) ||
    (uiJson.accounts || [])[0];
  if (!targetAccount) throw new Error("DocuSign userinfo returned no accounts for this user.");

  cachedToken = {
    token: json.access_token,
    exp: now + (json.expires_in || 3600),
    base_uri: targetAccount.base_uri,
    account_id: targetAccount.account_id,
    user_email: uiJson.email,
    user_name: uiJson.name,
  };
  return cachedToken;
}

async function ds(path, { method = "GET", body, query, accept = "application/json" } = {}) {
  const t = await mintToken();
  let url = `${t.base_uri}/restapi/v2.1/accounts/${t.account_id}${path}`;
  if (query && Object.keys(query).length) {
    const usp = new URLSearchParams();
    for (const [k, v] of Object.entries(query)) {
      if (v === undefined || v === null) continue;
      usp.append(k, String(v));
    }
    const qs = usp.toString();
    if (qs) url += (url.includes("?") ? "&" : "?") + qs;
  }
  const ctl = new AbortController();
  const timer = setTimeout(() => ctl.abort(), REQUEST_TIMEOUT_MS);
  let res;
  try {
    res = await fetch(url, {
      method,
      headers: {
        Authorization: `Bearer ${t.token}`,
        Accept: accept,
        ...(body ? { "Content-Type": "application/json" } : {}),
      },
      body: body ? JSON.stringify(body) : undefined,
      signal: ctl.signal,
    });
  } catch (e) {
    clearTimeout(timer);
    if (e.name === "AbortError") throw new Error(`DocuSign request timed out after ${REQUEST_TIMEOUT_MS}ms (${method} ${path})`);
    throw new Error(`DocuSign network error (${method} ${path}): ${scrubError(e)}`);
  }
  clearTimeout(timer);

  // Handle 429
  if (res.status === 429) {
    const ra = parseInt(res.headers.get("retry-after") || "1", 10);
    await new Promise((r) => setTimeout(r, Math.min(Math.max(ra, 1), 30) * 1000));
    return ds(path, { method, body, query, accept });
  }

  if (accept !== "application/json") {
    // Binary fetch (combined PDFs)
    if (!res.ok) {
      const t = await res.text();
      throw new Error(`DocuSign API ${res.status}: ${t.slice(0, 400)}`);
    }
    const buf = await res.arrayBuffer();
    if (buf.byteLength > MAX_RESPONSE_BYTES) throw new Error(`DocuSign response exceeded ${MAX_RESPONSE_BYTES} bytes`);
    return { content_type: res.headers.get("content-type"), bytes: buf.byteLength, base64: Buffer.from(buf).toString("base64") };
  }

  const text = await res.text();
  if (text.length > MAX_RESPONSE_BYTES) throw new Error(`DocuSign response exceeded ${MAX_RESPONSE_BYTES} bytes`);
  let parsed;
  try { parsed = text ? JSON.parse(text) : {}; } catch (_) { parsed = { raw: text.slice(0, 4000) }; }
  if (!res.ok) {
    const err = (parsed && (parsed.message || parsed.errorCode)) || text.slice(0, 500);
    throw new Error(`DocuSign API ${res.status} ${res.statusText}: ${scrubError({ message: err })}`);
  }
  return parsed;
}

// -------- tool definitions --------

const TOOLS = [
  // -- userinfo / accounts --
  { name: "docusign_userinfo", description: "Return the impersonated user's identity, account list, and discovered base_uri.", inputSchema: { type: "object", properties: {} } },
  { name: "docusign_accounts_list", description: "List all accounts the impersonated user belongs to.", inputSchema: { type: "object", properties: {} } },
  { name: "docusign_brands_list", description: "List brand profiles configured for this account (used in envelope branding).", inputSchema: { type: "object", properties: {} } },

  // -- templates --
  { name: "docusign_templates_list", description: "List templates owned by or shared with this user. Filter by search text, folder, or shared.", inputSchema: { type: "object", properties: { search_text: { type: "string" }, folder_ids: { type: "string" }, count: { type: "number", default: 50 }, shared: { type: "string", enum: ["all", "shared_with_me"] } } } },
  { name: "docusign_template_get", description: "Get full template definition: documents, recipients, tabs (signature/date/text fields), routing.", inputSchema: { type: "object", properties: { template_id: { type: "string" } }, required: ["template_id"] } },
  { name: "docusign_template_recipients", description: "Get just the recipient roles defined on a template (handy for filling out role lists before sending).", inputSchema: { type: "object", properties: { template_id: { type: "string" } }, required: ["template_id"] } },

  // -- envelopes (read) --
  { name: "docusign_envelopes_list", description: "List envelopes filtered by status, date range, search query, sender, recipient.", inputSchema: { type: "object", properties: {
    from_date: { type: "string", description: "ISO 8601 timestamp; envelopes with last_changed_date >= this." },
    to_date: { type: "string" },
    status: { type: "string", description: "Comma-separated list: created,sent,delivered,signed,completed,declined,voided" },
    search_text: { type: "string" }, user_id: { type: "string" },
    email: { type: "string", description: "Filter to envelopes where this email is a recipient." },
    folder_ids: { type: "string" }, count: { type: "number", default: 50 } } } },
  { name: "docusign_envelope_get", description: "Get a single envelope's status, recipients summary, sender, completion timestamp.", inputSchema: { type: "object", properties: { envelope_id: { type: "string" } }, required: ["envelope_id"] } },
  { name: "docusign_envelope_recipients", description: "Get envelope recipients with current status (sent/delivered/signed/declined) and routing order.", inputSchema: { type: "object", properties: { envelope_id: { type: "string" }, include_tabs: { type: "boolean" } }, required: ["envelope_id"] } },
  { name: "docusign_envelope_audit_events", description: "Get the full audit-event log for an envelope (creation, sent, viewed, signed, voided, with who+when+IP).", inputSchema: { type: "object", properties: { envelope_id: { type: "string" } }, required: ["envelope_id"] } },
  { name: "docusign_envelope_documents_list", description: "List documents in an envelope (each PDF + the certificate of completion).", inputSchema: { type: "object", properties: { envelope_id: { type: "string" } }, required: ["envelope_id"] } },
  { name: "docusign_envelope_documents_combined", description: "Download the combined signed PDFs (with cert of completion) as base64. Capped at 25MB.", inputSchema: { type: "object", properties: { envelope_id: { type: "string" } }, required: ["envelope_id"] } },
  { name: "docusign_envelope_form_data", description: "Get the values of every text field, checkbox, list, etc. that recipients filled in.", inputSchema: { type: "object", properties: { envelope_id: { type: "string" } }, required: ["envelope_id"] } },

  // -- envelopes (mutating) --
  { name: "docusign_envelope_create_from_template", description: "Send an envelope from an existing template. Recipients fill the template's roles. Pass status='sent' to dispatch immediately, status='created' for draft.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" },
    template_id: { type: "string" }, email_subject: { type: "string" }, email_body: { type: "string" },
    status: { type: "string", enum: ["created", "sent"], default: "sent" },
    template_roles: { type: "array", description: "Array of { roleName, name, email, routingOrder?, recipientId?, recipientType?, clientUserId?, accessCode?, identityVerification? }",
      items: { type: "object" } },
    custom_fields: { type: "object", description: "Map of envelope custom-field names to values." },
    brand_id: { type: "string" } },
    required: ["confirm", "template_id", "template_roles"] } },
  { name: "docusign_envelope_create_from_document", description: "Send an envelope from an inline document (base64 PDF) plus an explicit recipients tab spec. Use this for ad-hoc one-off sends without a template.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" },
    email_subject: { type: "string" }, email_body: { type: "string" },
    status: { type: "string", enum: ["created", "sent"], default: "sent" },
    documents: { type: "array", items: { type: "object" }, description: "Array of { documentId, name, fileExtension, documentBase64 }." },
    recipients: { type: "object", description: "Recipients dict per DocuSign API: { signers: [...], carbonCopies: [...], certifiedDeliveries: [...] }." } },
    required: ["confirm", "email_subject", "documents", "recipients"] } },
  { name: "docusign_envelope_send_draft", description: "Move a draft envelope (status=created) to status=sent.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, envelope_id: { type: "string" } },
    required: ["confirm", "envelope_id"] } },
  { name: "docusign_envelope_void", description: "Void a sent envelope. Requires confirm AND a non-empty voided_reason (DocuSign records this on the audit log).", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, envelope_id: { type: "string" }, voided_reason: { type: "string" } },
    required: ["confirm", "envelope_id", "voided_reason"] } },
  { name: "docusign_envelope_correct_recipient", description: "Correct a recipient on a sent envelope (fix typo in name/email, change routing order). Resends invitation to the corrected recipient.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, envelope_id: { type: "string" }, recipient_id: { type: "string" },
    name: { type: "string" }, email: { type: "string" }, routing_order: { type: "string" } },
    required: ["confirm", "envelope_id", "recipient_id"] } },
  { name: "docusign_envelope_recipients_resend", description: "Re-send the invitation email to one or more recipients on an envelope.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, envelope_id: { type: "string" }, recipient_ids: { type: "array", items: { type: "string" } } },
    required: ["confirm", "envelope_id", "recipient_ids"] } },

  // -- embedded signing --
  { name: "docusign_recipient_view", description: "Generate a one-shot embedded signing URL for a recipient (must have been added with clientUserId on the envelope). Returns a single-use URL.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, envelope_id: { type: "string" }, recipient_id: { type: "string" },
    user_name: { type: "string" }, email: { type: "string" }, client_user_id: { type: "string" },
    return_url: { type: "string" }, authentication_method: { type: "string", default: "none" } },
    required: ["confirm", "envelope_id", "user_name", "email", "client_user_id", "return_url"] } },

  // -- bulk send --
  { name: "docusign_bulk_send_create", description: "Create a bulk-send list (recipients + per-recipient field values). Returns a list ID to feed into docusign_bulk_send_send.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, name: { type: "string" }, bulk_copies: { type: "array", items: { type: "object" }, description: "Array of recipient batches per the DocuSign Bulk Send schema." } },
    required: ["confirm", "name", "bulk_copies"] } },
  { name: "docusign_bulk_send_send", description: "Send a draft envelope to all recipients in a bulk list. The draft envelope must have a placeholder recipient with role 'signer'.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, envelope_id: { type: "string" }, bulk_list_id: { type: "string" } },
    required: ["confirm", "envelope_id", "bulk_list_id"] } },
];

// -------- handlers --------

const server = new Server(
  { name: "docusign-esign-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } }
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args = {} } = req.params;
  try {
    let result;
    switch (name) {
      case "docusign_userinfo": {
        const t = await mintToken();
        const ui = await fetch(`${AUTH_BASE}/oauth/userinfo`, { headers: { Authorization: `Bearer ${t.token}` } });
        const txt = await ui.text();
        if (!ui.ok) throw new Error(`userinfo ${ui.status}: ${txt}`);
        result = JSON.parse(txt);
        break;
      }
      case "docusign_accounts_list": {
        const t = await mintToken();
        const ui = await fetch(`${AUTH_BASE}/oauth/userinfo`, { headers: { Authorization: `Bearer ${t.token}` } });
        const json = JSON.parse(await ui.text());
        result = json.accounts;
        break;
      }
      case "docusign_brands_list":
        result = await ds("/brands");
        break;

      case "docusign_templates_list":
        result = await ds("/templates", { query: { search_text: args.search_text, folder_ids: args.folder_ids, count: args.count || 50, shared: args.shared } });
        break;
      case "docusign_template_get":
        result = await ds(`/templates/${encodeURIComponent(ensureString(args.template_id, "template_id"))}`);
        break;
      case "docusign_template_recipients":
        result = await ds(`/templates/${encodeURIComponent(ensureString(args.template_id, "template_id"))}/recipients`);
        break;

      case "docusign_envelopes_list":
        result = await ds("/envelopes", { query: { from_date: args.from_date, to_date: args.to_date, status: args.status, search_text: args.search_text, user_id: args.user_id, email: args.email, folder_ids: args.folder_ids, count: args.count || 50 } });
        break;
      case "docusign_envelope_get":
        result = await ds(`/envelopes/${encodeURIComponent(ensureString(args.envelope_id, "envelope_id"))}`);
        break;
      case "docusign_envelope_recipients":
        result = await ds(`/envelopes/${encodeURIComponent(ensureString(args.envelope_id, "envelope_id"))}/recipients`, { query: { include_tabs: args.include_tabs ? "true" : undefined } });
        break;
      case "docusign_envelope_audit_events":
        result = await ds(`/envelopes/${encodeURIComponent(ensureString(args.envelope_id, "envelope_id"))}/audit_events`);
        break;
      case "docusign_envelope_documents_list":
        result = await ds(`/envelopes/${encodeURIComponent(ensureString(args.envelope_id, "envelope_id"))}/documents`);
        break;
      case "docusign_envelope_documents_combined":
        result = await ds(`/envelopes/${encodeURIComponent(ensureString(args.envelope_id, "envelope_id"))}/documents/combined`, { accept: "application/pdf" });
        break;
      case "docusign_envelope_form_data":
        result = await ds(`/envelopes/${encodeURIComponent(ensureString(args.envelope_id, "envelope_id"))}/form_data`);
        break;

      case "docusign_envelope_create_from_template": {
        requireConfirm(args, name);
        ensureString(args.template_id, "template_id");
        if (!Array.isArray(args.template_roles) || !args.template_roles.length) throw new Error("template_roles must be a non-empty array");
        const body = {
          templateId: args.template_id,
          templateRoles: args.template_roles,
          status: args.status || "sent",
          ...(args.email_subject ? { emailSubject: args.email_subject } : {}),
          ...(args.email_body ? { emailBlurb: args.email_body } : {}),
          ...(args.custom_fields ? { customFields: { textCustomFields: Object.entries(args.custom_fields).map(([name, value]) => ({ name, value: String(value), required: "false", show: "false" })) } } : {}),
          ...(args.brand_id ? { brandId: args.brand_id } : {}),
        };
        result = await ds("/envelopes", { method: "POST", body });
        break;
      }
      case "docusign_envelope_create_from_document": {
        requireConfirm(args, name);
        ensureString(args.email_subject, "email_subject");
        if (!Array.isArray(args.documents) || !args.documents.length) throw new Error("documents must be a non-empty array");
        if (!args.recipients || typeof args.recipients !== "object") throw new Error("recipients must be an object");
        const body = {
          emailSubject: args.email_subject,
          ...(args.email_body ? { emailBlurb: args.email_body } : {}),
          status: args.status || "sent",
          documents: args.documents,
          recipients: args.recipients,
        };
        result = await ds("/envelopes", { method: "POST", body });
        break;
      }
      case "docusign_envelope_send_draft":
        requireConfirm(args, name);
        result = await ds(`/envelopes/${encodeURIComponent(ensureString(args.envelope_id, "envelope_id"))}`, { method: "PUT", body: { status: "sent" } });
        break;
      case "docusign_envelope_void":
        requireConfirm(args, name);
        ensureString(args.voided_reason, "voided_reason");
        result = await ds(`/envelopes/${encodeURIComponent(ensureString(args.envelope_id, "envelope_id"))}`, { method: "PUT", body: { status: "voided", voidedReason: args.voided_reason } });
        break;
      case "docusign_envelope_correct_recipient": {
        requireConfirm(args, name);
        const recip = { recipientId: ensureString(args.recipient_id, "recipient_id") };
        for (const k of ["name", "email", "routing_order"]) if (args[k] !== undefined) recip[k === "routing_order" ? "routingOrder" : k] = args[k];
        const body = { signers: [recip] };
        result = await ds(`/envelopes/${encodeURIComponent(ensureString(args.envelope_id, "envelope_id"))}/recipients?resend_envelope=true`, { method: "PUT", body });
        break;
      }
      case "docusign_envelope_recipients_resend": {
        requireConfirm(args, name);
        if (!Array.isArray(args.recipient_ids) || !args.recipient_ids.length) throw new Error("recipient_ids must be a non-empty array");
        const body = { signers: args.recipient_ids.map((id) => ({ recipientId: id })) };
        result = await ds(`/envelopes/${encodeURIComponent(ensureString(args.envelope_id, "envelope_id"))}/recipients?resend_envelope=true`, { method: "PUT", body });
        break;
      }

      case "docusign_recipient_view": {
        requireConfirm(args, name);
        const body = {
          authenticationMethod: args.authentication_method || "none",
          email: ensureString(args.email, "email"),
          userName: ensureString(args.user_name, "user_name"),
          clientUserId: ensureString(args.client_user_id, "client_user_id"),
          recipientId: ensureString(args.recipient_id, "recipient_id"),
          returnUrl: ensureString(args.return_url, "return_url"),
        };
        result = await ds(`/envelopes/${encodeURIComponent(ensureString(args.envelope_id, "envelope_id"))}/views/recipient`, { method: "POST", body });
        break;
      }

      case "docusign_bulk_send_create": {
        requireConfirm(args, name);
        const body = {
          name: ensureString(args.name, "name"),
          bulkCopies: args.bulk_copies,
        };
        result = await ds("/bulk_send_lists", { method: "POST", body });
        break;
      }
      case "docusign_bulk_send_send":
        requireConfirm(args, name);
        result = await ds(`/bulk_send_lists/${encodeURIComponent(ensureString(args.bulk_list_id, "bulk_list_id"))}/send`, { method: "POST", body: { envelopeOrTemplateId: ensureString(args.envelope_id, "envelope_id") } });
        break;

      default:
        throw new Error(`Unknown tool: ${name}`);
    }
    return { content: [{ type: "text", text: JSON.stringify(result, null, 2) }] };
  } catch (e) {
    return { isError: true, content: [{ type: "text", text: `ERROR: ${scrubError(e)}` }] };
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
process.stderr.write("docusign-esign-mcp ready\n");
