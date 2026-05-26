# email-intelligence-mcp

Production email tooling for agents. IMAP + SMTP, thread-aware, safe-by-default.

## Tools
- `email_connect` / `email_disconnect` — session-scoped IMAP+SMTP, credentials wiped on close
- `email_list_mailboxes` — folder tree with per-folder counts + unread
- `email_triage_inbox` — ranked unread threads with urgency score + suggested action (reply-now / reply-today / archive / review)
- `email_smart_search` — natural-language IMAP query (`from X`, `subject contains Y`, `since 2026-01-01`, `has attachment`)
- `email_read_thread` — full parsed thread: text, HTML (capped), attachment metadata, refs/in-reply-to headers
- `email_draft_reply` — pre-populated reply object (To/Cc/Subject/References/In-Reply-To + quoted original) — never sends
- `email_send` — explicit send only; requires full header set — always gated by the agent permission matrix
- `email_contact_graph` — top correspondents, frequency, last-contact, raw material for CRM-style workflows
- `email_mark` — read / unread / flag / unflag / archive / trash / move

## Run
```bash
npm install
node src/index.js
```

## Why it matters
A single agent integration that turns an inbox into structured data: ranked triage, semantic search, safe drafting, contact graph. Separates draft-generation from send (one-way safety door) so an agent can propose without acting. Replaces ~6 hours/week of manual triage for any information worker.
