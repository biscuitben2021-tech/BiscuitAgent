---
name: api-design-pro
description: Design production-grade REST/GraphQL APIs with versioning, pagination, idempotency, error envelopes, and an OpenAPI contract.
trust: curated
version: 1.0.0
categories: [backend, api, architecture]
---

# api-design-pro

## When to use
Invoke when the user asks to design, review, or refactor an HTTP API, a GraphQL schema, or an SDK boundary. Triggered by phrases: "design an API for", "REST endpoint", "OpenAPI spec", "idempotency key", "pagination strategy", "GraphQL schema", "resource model".

## Procedure

1. **Gather domain nouns**. Enumerate resources, their relationships, and the invariants (uniqueness, ownership, soft-delete semantics). Write them down as a plain-English list before touching HTTP.
2. **Pick a style**. REST for CRUD + resource graphs. GraphQL for client-shaped aggregations. gRPC for internal service-to-service. Never mix styles in one boundary.
3. **Version from day one**. Prefix with `/v1/` (URL-versioned) — do NOT use header-versioned unless you already have a gateway that strips it. Never ship a v0.
4. **Design read paths first**. Every `GET` list endpoint needs: cursor-based pagination (`?cursor=...&limit=`), deterministic ordering, filter grammar, and sparse fieldsets if payloads exceed 4KB.
5. **Design write paths with idempotency**. Every `POST`/`PUT` that mutates money, messages, or external-world effects takes an `Idempotency-Key` header. Store key → response for 24h minimum.
6. **Error envelope**. Commit to one error shape: `{error: {code: "snake_case_code", message: "human", details: {...}, request_id: "uuid"}}`. NEVER return bare 500s with stack traces.
7. **HTTP status semantics**. 200 success, 201 created with `Location` header, 202 accepted+async, 204 no-content, 400 bad input, 401 unauth, 403 forbidden-but-auth, 404 not-found, 409 conflict, 422 semantic-invalid, 429 rate-limited, 5xx server bug.
8. **Rate limit headers**. `X-RateLimit-Limit`, `X-RateLimit-Remaining`, `X-RateLimit-Reset` (epoch seconds). Return 429 with `Retry-After`.
9. **Authn/Authz**. Bearer tokens in `Authorization: Bearer <jwt>`. Never in query string. Scope claims in JWT; resource ownership checked server-side per endpoint.
10. **Write an OpenAPI 3.1 spec**. Every endpoint, every response code, every schema. This is the artifact — not the code.
11. **SDK ergonomics check**. Before shipping, write a 10-line example in Python, TypeScript, and curl. If any one feels awkward, fix the API, not the docs.

## Pitfalls
- Returning arrays at the top level of a list response — breaks forward-compat. Always wrap: `{data: [...], pagination: {...}}`.
- Offset pagination on anything that mutates — rows shift under the client. Cursor only.
- Exposing internal DB IDs (auto-incrementing integers) — leaks scale, enables enumeration. Use ULIDs or UUIDv7.
- `PATCH` with undefined semantics — pick JSON Merge Patch (RFC 7396) or JSON Patch (RFC 6902) and document it.
- Letting the client set timestamps. Server-authoritative `created_at`/`updated_at` only.
- Forgetting `If-None-Match` / `ETag` for GETs. Free bandwidth savings.
- Returning different error shapes from different services behind one gateway. Normalise at the edge.

## Verification
- `openapi-validator` passes on the spec.
- A fresh client can read the spec and hit every endpoint without source access.
- Every 4xx has a documented `error.code`.
- Every mutating endpoint has documented idempotency behaviour.
- Every list endpoint has documented pagination and ordering.

## Output format
Return: (1) the OpenAPI 3.1 YAML, (2) a one-paragraph "resource model" summary, (3) a 3-example curl quickstart.
