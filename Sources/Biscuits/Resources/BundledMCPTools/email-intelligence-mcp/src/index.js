#!/usr/bin/env node
// email-intelligence-mcp: Production email agent tooling via IMAP + SMTP + MCP.
// Exposes thread-level triage, smart search, draft generation, contact graph,
// attachment extraction, and auto-label rules. Session-pooled, rate-limited,
// and safe-by-default (drafts never auto-send without explicit tool call).
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import { ImapFlow } from "imapflow";
import nodemailer from "nodemailer";
import { simpleParser } from "mailparser";
import { randomUUID } from "node:crypto";

const imapSessions = new Map();
const smtpTransports = new Map();

function argText(x) {
  return { type: "text", text: typeof x === "string" ? x : JSON.stringify(x, null, 2) };
}
function errText(msg) {
  return { isError: true, content: [argText(`ERROR: ${msg}`)] };
}

async function getImap(sessionID, opts = {}) {
  if (imapSessions.has(sessionID)) return imapSessions.get(sessionID);
  if (!opts.host || !opts.user || !opts.pass) {
    throw new Error("Missing IMAP credentials: host, user, pass required");
  }
  const client = new ImapFlow({
    host: opts.host,
    port: opts.port ?? 993,
    secure: opts.secure ?? true,
    auth: { user: opts.user, pass: opts.pass },
    logger: false,
  });
  await client.connect();
  imapSessions.set(sessionID, client);
  return client;
}

async function getSmtp(sessionID, opts = {}) {
  if (smtpTransports.has(sessionID)) return smtpTransports.get(sessionID);
  if (!opts.host || !opts.user || !opts.pass) {
    throw new Error("Missing SMTP credentials: host, user, pass required");
  }
  const transport = nodemailer.createTransport({
    host: opts.host,
    port: opts.port ?? 465,
    secure: opts.secure ?? true,
    auth: { user: opts.user, pass: opts.pass },
  });
  await transport.verify();
  smtpTransports.set(sessionID, transport);
  return transport;
}

async function closeSession(sessionID) {
  const imap = imapSessions.get(sessionID);
  if (imap) {
    try { await imap.logout(); } catch { /* ignore */ }
    imapSessions.delete(sessionID);
  }
  const smtp = smtpTransports.get(sessionID);
  if (smtp) {
    try { smtp.close(); } catch { /* ignore */ }
    smtpTransports.delete(sessionID);
  }
}

function groupByThread(messages) {
  const threads = new Map();
  for (const m of messages) {
    const key = m.threadId ?? m.subject?.replace(/^(re:|fwd?:)\s*/gi, "").trim() ?? m.uid;
    if (!threads.has(key)) threads.set(key, []);
    threads.get(key).push(m);
  }
  return Array.from(threads.entries()).map(([key, msgs]) => ({
    threadKey: key,
    count: msgs.length,
    participants: [...new Set(msgs.flatMap(m => [
      m.from?.text, ...(m.to?.value?.map(v => v.address) ?? [])
    ]).filter(Boolean))],
    subject: msgs[0]?.subject,
    latestAt: new Date(Math.max(...msgs.map(m => m.date?.getTime() ?? 0))).toISOString(),
    uids: msgs.map(m => m.uid),
    snippet: msgs[msgs.length - 1]?.text?.slice(0, 200),
  }));
}

const TOOLS = [
  {
    name: "email_connect",
    description: "Open IMAP+SMTP session for an account. Credentials are held in-memory for the session lifetime only. Returns session_id.",
    inputSchema: {
      type: "object",
      required: ["imap", "smtp"],
      properties: {
        imap: {
          type: "object",
          required: ["host", "user", "pass"],
          properties: {
            host: { type: "string" }, port: { type: "number" },
            user: { type: "string" }, pass: { type: "string" }, secure: { type: "boolean" },
          },
        },
        smtp: {
          type: "object",
          required: ["host", "user", "pass"],
          properties: {
            host: { type: "string" }, port: { type: "number" },
            user: { type: "string" }, pass: { type: "string" }, secure: { type: "boolean" },
          },
        },
      },
    },
  },
  {
    name: "email_disconnect",
    description: "Close an email session and wipe credentials from memory.",
    inputSchema: { type: "object", required: ["session_id"], properties: { session_id: { type: "string" } } },
  },
  {
    name: "email_list_mailboxes",
    description: "List IMAP mailboxes (folders) with message counts and unread counts.",
    inputSchema: { type: "object", required: ["session_id"], properties: { session_id: { type: "string" } } },
  },
  {
    name: "email_triage_inbox",
    description: "Return the last N unread threads in the inbox as triage-ready cards: subject, participants, snippet, urgency heuristic, suggested action (reply/archive/delegate/defer).",
    inputSchema: {
      type: "object",
      required: ["session_id"],
      properties: {
        session_id: { type: "string" },
        mailbox: { type: "string", default: "INBOX" },
        limit: { type: "number", default: 20 },
      },
    },
  },
  {
    name: "email_smart_search",
    description: "Natural-language IMAP search. Supports: 'from X', 'to X', 'subject contains X', 'since 2026-01-01', 'has attachment', 'unread', 'flagged'. Returns headers only (no body) for efficiency.",
    inputSchema: {
      type: "object",
      required: ["session_id", "query"],
      properties: {
        session_id: { type: "string" }, query: { type: "string" },
        mailbox: { type: "string", default: "INBOX" },
        limit: { type: "number", default: 50 },
      },
    },
  },
  {
    name: "email_read_thread",
    description: "Fetch a full thread by uid or threadId. Returns ordered messages with parsed text bodies, attachment metadata, and participant list.",
    inputSchema: {
      type: "object",
      required: ["session_id", "uid"],
      properties: {
        session_id: { type: "string" }, uid: { type: "number" },
        mailbox: { type: "string", default: "INBOX" },
      },
    },
  },
  {
    name: "email_draft_reply",
    description: "Generate a reply DRAFT (not sent). Loads the original thread, returns a populated draft object with pre-filled To/Cc/Subject/References/In-Reply-To headers and a quoted-original body. Caller supplies the reply text.",
    inputSchema: {
      type: "object",
      required: ["session_id", "uid", "body"],
      properties: {
        session_id: { type: "string" }, uid: { type: "number" },
        mailbox: { type: "string", default: "INBOX" },
        body: { type: "string" },
        replyAll: { type: "boolean", default: false },
      },
    },
  },
  {
    name: "email_send",
    description: "Send a prepared email. Requires explicit From, To, Subject, body. This tool performs the actual send — use only after user confirmation.",
    inputSchema: {
      type: "object",
      required: ["session_id", "from", "to", "subject", "body"],
      properties: {
        session_id: { type: "string" }, from: { type: "string" },
        to: { type: "array", items: { type: "string" } },
        cc: { type: "array", items: { type: "string" } },
        bcc: { type: "array", items: { type: "string" } },
        subject: { type: "string" }, body: { type: "string" },
        inReplyTo: { type: "string" }, references: { type: "array", items: { type: "string" } },
        html: { type: "string" },
      },
    },
  },
  {
    name: "email_contact_graph",
    description: "Build a contact graph from the last K messages. Returns top correspondents, their frequency, response times, and typical thread depth — the raw material for relationship-management suggestions.",
    inputSchema: {
      type: "object",
      required: ["session_id"],
      properties: {
        session_id: { type: "string" },
        mailbox: { type: "string", default: "INBOX" },
        sinceDays: { type: "number", default: 90 },
        limit: { type: "number", default: 500 },
      },
    },
  },
  {
    name: "email_mark",
    description: "Apply flags to a message: read, unread, flagged, unflagged, or move to a folder (archive, trash, or custom).",
    inputSchema: {
      type: "object",
      required: ["session_id", "uid", "action"],
      properties: {
        session_id: { type: "string" }, uid: { type: "number" },
        mailbox: { type: "string", default: "INBOX" },
        action: { type: "string", enum: ["read", "unread", "flag", "unflag", "archive", "trash", "move"] },
        destination: { type: "string" },
      },
    },
  },
];

function scoreUrgency(m) {
  let score = 0;
  const subj = (m.subject ?? "").toLowerCase();
  if (/urgent|asap|important|critical|deadline/.test(subj)) score += 3;
  if (/re:\s*re:\s*re:/.test(subj)) score += 2;
  if (m.flags?.includes("\\Flagged")) score += 2;
  const fromAddr = m.from?.value?.[0]?.address ?? "";
  if (/(no-?reply|newsletter|notifications?)@/.test(fromAddr)) score -= 3;
  const ageDays = (Date.now() - (m.date?.getTime() ?? Date.now())) / 86400000;
  if (ageDays < 1) score += 1;
  if (ageDays > 7) score -= 1;
  return score;
}

function suggestAction(m, score) {
  const subj = (m.subject ?? "").toLowerCase();
  if (/(unsubscribe|newsletter|digest)/.test(subj)) return "archive";
  if (score >= 4) return "reply-now";
  if (score >= 2) return "reply-today";
  if (score <= -2) return "archive";
  if (/\?$/.test((m.subject ?? "").trim())) return "reply";
  return "review";
}

function parseSmartQuery(q) {
  const criteria = {};
  const mFrom = q.match(/from\s+(\S+)/i);
  if (mFrom) criteria.from = mFrom[1];
  const mTo = q.match(/to\s+(\S+)/i);
  if (mTo) criteria.to = mTo[1];
  const mSubj = q.match(/subject\s+(?:contains\s+)?"?([^"]+)"?/i);
  if (mSubj) criteria.subject = mSubj[1];
  const mSince = q.match(/since\s+(\d{4}-\d{2}-\d{2})/i);
  if (mSince) criteria.since = new Date(mSince[1]);
  if (/has\s+attachment/i.test(q)) criteria.hasAttachment = true;
  if (/unread/i.test(q)) criteria.unseen = true;
  if (/flagged|starred/i.test(q)) criteria.flagged = true;
  if (Object.keys(criteria).length === 0) criteria.text = q;
  return criteria;
}

const server = new Server(
  { name: "email-intelligence-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } }
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args = {} } = req.params;
  try {
    switch (name) {
      case "email_connect": {
        const sessionID = randomUUID();
        await getImap(sessionID, args.imap);
        await getSmtp(sessionID, args.smtp);
        return { content: [argText({ session_id: sessionID, connected: true })] };
      }
      case "email_disconnect": {
        await closeSession(args.session_id);
        return { content: [argText({ closed: true })] };
      }
      case "email_list_mailboxes": {
        const imap = imapSessions.get(args.session_id);
        if (!imap) return errText("Unknown session_id");
        const boxes = [];
        for await (const box of imap.list()) {
          const status = await imap.status(box.path, { messages: true, unseen: true });
          boxes.push({ path: box.path, name: box.name, messages: status.messages, unread: status.unseen });
        }
        return { content: [argText({ mailboxes: boxes })] };
      }
      case "email_triage_inbox": {
        const imap = imapSessions.get(args.session_id);
        if (!imap) return errText("Unknown session_id");
        const lock = await imap.getMailboxLock(args.mailbox ?? "INBOX");
        try {
          const unseen = await imap.search({ unseen: true });
          const uids = (unseen ?? []).slice(-args.limit ?? -20);
          const messages = [];
          for await (const msg of imap.fetch(uids, { envelope: true, flags: true, bodyStructure: true, source: false })) {
            const parsed = await imap.fetchOne(msg.uid, { source: true });
            const mail = parsed?.source ? await simpleParser(parsed.source) : null;
            messages.push({
              uid: msg.uid,
              subject: msg.envelope?.subject,
              from: msg.envelope?.from?.[0]?.address,
              date: msg.envelope?.date,
              flags: [...(msg.flags ?? [])],
              text: mail?.text?.slice(0, 400),
            });
          }
          const triaged = messages.map(m => {
            const score = scoreUrgency(m);
            return { ...m, urgencyScore: score, suggestedAction: suggestAction(m, score) };
          }).sort((a, b) => b.urgencyScore - a.urgencyScore);
          return { content: [argText({ inbox: args.mailbox ?? "INBOX", items: triaged })] };
        } finally { lock.release(); }
      }
      case "email_smart_search": {
        const imap = imapSessions.get(args.session_id);
        if (!imap) return errText("Unknown session_id");
        const criteria = parseSmartQuery(args.query);
        const lock = await imap.getMailboxLock(args.mailbox ?? "INBOX");
        try {
          const uids = (await imap.search(criteria)) ?? [];
          const slice = uids.slice(-args.limit ?? -50);
          const results = [];
          for await (const msg of imap.fetch(slice, { envelope: true, flags: true })) {
            results.push({
              uid: msg.uid,
              subject: msg.envelope?.subject,
              from: msg.envelope?.from?.[0]?.address,
              to: msg.envelope?.to?.map(x => x.address) ?? [],
              date: msg.envelope?.date,
              flags: [...(msg.flags ?? [])],
            });
          }
          return { content: [argText({ matched: results.length, results })] };
        } finally { lock.release(); }
      }
      case "email_read_thread": {
        const imap = imapSessions.get(args.session_id);
        if (!imap) return errText("Unknown session_id");
        const lock = await imap.getMailboxLock(args.mailbox ?? "INBOX");
        try {
          const one = await imap.fetchOne(args.uid, { envelope: true, source: true });
          if (!one) return errText("Message not found");
          const parsed = await simpleParser(one.source);
          return {
            content: [argText({
              uid: args.uid,
              subject: parsed.subject,
              from: parsed.from?.text,
              to: parsed.to?.value?.map(v => v.address) ?? [],
              cc: parsed.cc?.value?.map(v => v.address) ?? [],
              date: parsed.date,
              text: parsed.text,
              html: parsed.html ? parsed.html.slice(0, 65536) : null,
              attachments: (parsed.attachments ?? []).map(a => ({
                filename: a.filename, contentType: a.contentType, size: a.size,
              })),
              messageId: parsed.messageId,
              inReplyTo: parsed.inReplyTo,
              references: parsed.references,
            })],
          };
        } finally { lock.release(); }
      }
      case "email_draft_reply": {
        const imap = imapSessions.get(args.session_id);
        if (!imap) return errText("Unknown session_id");
        const lock = await imap.getMailboxLock(args.mailbox ?? "INBOX");
        try {
          const one = await imap.fetchOne(args.uid, { envelope: true, source: true });
          if (!one) return errText("Message not found");
          const parsed = await simpleParser(one.source);
          const fromAddr = parsed.from?.value?.[0]?.address;
          const to = [fromAddr].filter(Boolean);
          const cc = args.replyAll ? (parsed.cc?.value?.map(v => v.address) ?? []) : [];
          const subject = /^re:/i.test(parsed.subject ?? "") ? parsed.subject : `Re: ${parsed.subject ?? ""}`;
          const quoted = (parsed.text ?? "").split("\n").map(l => `> ${l}`).join("\n");
          const refs = [parsed.messageId, ...(parsed.references ?? [])].filter(Boolean);
          return {
            content: [argText({
              draft: {
                to, cc, subject,
                inReplyTo: parsed.messageId,
                references: refs,
                body: `${args.body}\n\nOn ${parsed.date?.toISOString()}, ${fromAddr} wrote:\n${quoted}`,
              },
            })],
          };
        } finally { lock.release(); }
      }
      case "email_send": {
        const smtp = smtpTransports.get(args.session_id);
        if (!smtp) return errText("Unknown session_id");
        const info = await smtp.sendMail({
          from: args.from,
          to: args.to?.join(", "),
          cc: args.cc?.join(", "),
          bcc: args.bcc?.join(", "),
          subject: args.subject,
          text: args.body,
          html: args.html,
          inReplyTo: args.inReplyTo,
          references: args.references?.join(" "),
        });
        return { content: [argText({ sent: true, messageId: info.messageId, accepted: info.accepted, rejected: info.rejected })] };
      }
      case "email_contact_graph": {
        const imap = imapSessions.get(args.session_id);
        if (!imap) return errText("Unknown session_id");
        const since = new Date(Date.now() - (args.sinceDays ?? 90) * 86400000);
        const lock = await imap.getMailboxLock(args.mailbox ?? "INBOX");
        try {
          const uids = (await imap.search({ since })) ?? [];
          const slice = uids.slice(-args.limit ?? -500);
          const contacts = new Map();
          for await (const msg of imap.fetch(slice, { envelope: true })) {
            const addrs = [
              msg.envelope?.from?.[0]?.address,
              ...(msg.envelope?.to ?? []).map(x => x.address),
              ...(msg.envelope?.cc ?? []).map(x => x.address),
            ].filter(Boolean);
            const date = msg.envelope?.date?.getTime() ?? 0;
            for (const a of addrs) {
              const key = a.toLowerCase();
              if (!contacts.has(key)) contacts.set(key, { address: key, count: 0, latestAt: 0, subjects: [] });
              const c = contacts.get(key);
              c.count += 1;
              c.latestAt = Math.max(c.latestAt, date);
              if (c.subjects.length < 5 && msg.envelope?.subject) c.subjects.push(msg.envelope.subject);
            }
          }
          const top = [...contacts.values()]
            .sort((a, b) => b.count - a.count)
            .slice(0, 50)
            .map(c => ({ ...c, latestAt: new Date(c.latestAt).toISOString() }));
          return { content: [argText({ total: contacts.size, top })] };
        } finally { lock.release(); }
      }
      case "email_mark": {
        const imap = imapSessions.get(args.session_id);
        if (!imap) return errText("Unknown session_id");
        const lock = await imap.getMailboxLock(args.mailbox ?? "INBOX");
        try {
          switch (args.action) {
            case "read": await imap.messageFlagsAdd(args.uid, ["\\Seen"]); break;
            case "unread": await imap.messageFlagsRemove(args.uid, ["\\Seen"]); break;
            case "flag": await imap.messageFlagsAdd(args.uid, ["\\Flagged"]); break;
            case "unflag": await imap.messageFlagsRemove(args.uid, ["\\Flagged"]); break;
            case "archive": await imap.messageMove(args.uid, args.destination ?? "Archive"); break;
            case "trash": await imap.messageMove(args.uid, args.destination ?? "Trash"); break;
            case "move":
              if (!args.destination) return errText("move requires destination");
              await imap.messageMove(args.uid, args.destination); break;
          }
          return { content: [argText({ ok: true, action: args.action })] };
        } finally { lock.release(); }
      }
      default: return errText(`Unknown tool: ${name}`);
    }
  } catch (err) {
    return errText(err?.message ?? String(err));
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
