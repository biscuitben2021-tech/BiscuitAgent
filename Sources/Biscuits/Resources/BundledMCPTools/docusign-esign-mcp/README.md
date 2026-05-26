# docusign-esign-mcp

Production-grade MCP server for the **DocuSign eSignature REST API v2.1**. Gives an AI agent end-to-end control of envelope creation, template-based sending, recipient management, signing-URL generation, and audit-trail retrieval.

## What sets this apart

- **JWT user-impersonation auth.** The OAuth2 JWT-Grant flow (RFC 7523) is implemented in-process — the server reads a private RSA key, signs an assertion, and exchanges it for an access token at the right account-host base URL. No interactive consent flow at runtime, no shared service-credential rotation pain.
- **Account-host discovery.** DocuSign returns a per-account `base_uri` after authentication that you MUST use for every subsequent call (the marketing host `na3.docusign.net` is wrong for `na1.docusign.net` accounts and the API will silently misroute). This server discovers the right host once, caches it, and uses it for all envelope/template traffic.
- **Two ways to send: from-template (recommended) and from-document.** `docusign_envelope_create_from_template` is the right path 90% of the time for repeatable workflows (NDAs, MSAs, employment offers, COIs, vendor agreements). `docusign_envelope_create_from_document` is there for ad-hoc PDFs uploaded as base64. Both honor `status: "created"` (draft) vs `status: "sent"` (immediate dispatch).
- **Recipient routing model.** Sequential or parallel routing controlled by `routingOrder`. CC and Certified Delivery recipients supported as first-class types — these are the ones procurement teams demand and most lightweight integrations skip.
- **Embedded signing URLs.** `docusign_recipient_view` returns a one-shot URL the agent can ship to a customer for in-app embedded signing — this is the foundation of every "sign-in-flow" e-signature UX.
- **Full audit-trail retrieval.** `docusign_envelope_audit_events`, `docusign_envelope_documents_combined` (returns the certificate of completion + all signed PDFs as base64), and `docusign_envelope_recipients` make the agent capable of reconstructing the entire signing record for compliance / dispute response.
- **Bulk send.** `docusign_bulk_send_create` + `docusign_bulk_send_send` map to the DocuSign Bulk Send API for one-template-many-recipients use cases (mass NDA distribution, RIF letter signing, sales-rep contractor onboarding).
- **Sandbox-aware.** Set `DOCUSIGN_BASE_URL=https://account-d.docusign.com` for the demo environment. Production base is `https://account.docusign.com`. Every fix landed in demo can be re-pointed to prod with one env var.

## Install

```bash
cd docusign-esign-mcp
npm install
```

## Authentication (JWT Grant)

In **DocuSign Admin → Apps & Keys**, create an Integration Key and an RSA keypair. Grant the integration consent via the consent URL `{auth_base}/oauth/auth?response_type=code&scope=signature%20impersonation&client_id={IK}&redirect_uri={URI}` — required ONCE per impersonated user.

```bash
export DOCUSIGN_INTEGRATION_KEY=12345678-1234-1234-1234-123456789012
export DOCUSIGN_USER_ID=00000000-0000-0000-0000-000000000000   # API username (UUID) of the user to impersonate
export DOCUSIGN_PRIVATE_KEY_PATH=/secure/path/docusign-rsa.pem
export DOCUSIGN_BASE_URL=https://account.docusign.com           # or https://account-d.docusign.com for sandbox
export DOCUSIGN_ACCOUNT_ID=optional-explicit-account-id          # optional; auto-resolved from /oauth/userinfo otherwise
```

## Run

```bash
npm start
```

## Tools

### Read-only (auto-execute)
- `docusign_userinfo`, `docusign_accounts_list`, `docusign_brands_list`
- Templates: `docusign_templates_list`, `docusign_template_get`, `docusign_template_recipients`
- Envelopes: `docusign_envelopes_list`, `docusign_envelope_get`, `docusign_envelope_recipients`, `docusign_envelope_audit_events`, `docusign_envelope_documents_list`, `docusign_envelope_documents_combined`, `docusign_envelope_form_data`

### Mutating (`{ "confirm": true }` required)
- Envelope sending: `docusign_envelope_create_from_template`, `docusign_envelope_create_from_document`, `docusign_envelope_send_draft`, `docusign_envelope_void`
- Recipients: `docusign_envelope_correct_recipient`, `docusign_envelope_recipients_resend`
- Embedded signing: `docusign_recipient_view` (one-shot signing URL)
- Bulk send: `docusign_bulk_send_create`, `docusign_bulk_send_send`

## Why $1000+

DocuSign Business Pro is $40/user/month base; eSignature for Business is $25/user/month. The real cost is not the seat — it's the operations layer: a 50-person sales team running 20 contracts/rep/month is 12k envelopes/year, with at minimum 100 hours/year of "where did the contract go," "the customer's signing URL expired," "we need to void and resend with corrected pricing," and "compliance asked for the cert of completion for the audit." A specialist DocuSign Solutions Architect engagement (a CSM-package upsell, or an outside firm like LedgerSync / Conga / Concord) charges $15–50k to integrate DocuSign into a CRM workflow and build the agent-tooling exposed by this MCP.

For a fundraising round (10 SAFE notes, 10 stock-purchase agreements, 1 board consent), one agent that can fire all 21 envelopes from templates, monitor signing status, void-and-correct on the inevitable typo, and pull the cert of completion for the closing binder, replaces a paralegal week — at billable rates that's $5–15k of work. One M&A close, one financing, one large vendor onboarding pays for the MCP many times over.

## Security

- Integration key, user ID, and private-key material never leave the process. JWT assertions are signed in-process via Node `crypto` — no key shipped to a remote signing service.
- Access tokens are minted on-demand, cached for ~58 minutes, refreshed before expiry. The token, the bearer header, and any matching substring are scrubbed from every error message.
- Every mutating tool requires `{ "confirm": true }`. `docusign_envelope_void` additionally requires a non-empty `voided_reason` (DocuSign records this on the audit log).
- Embedded signing URLs are returned single-use and time-bounded by DocuSign — they cannot be replayed after first redemption.
- 30s default request timeout, 25MB cap on single-document fetches (envelope-documents-combined ZIP downloads can be large for multi-PDF envelopes).
