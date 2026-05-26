# crypto-forensics-mcp

Crypto forensics MCP server. Pure Node.js `node:crypto` — no external crypto dependencies, no network.

## Why this exists

Every LLM agent eventually gets asked to "decode this token", "is this a JWT", "what kind of hash is this", "verify this signature". Dragging in `jsonwebtoken`, `bcrypt-identifier`, `x509`, and `base-x` is supply-chain risk for what ships with the Node standard library. This server exposes a tight forensic surface backed only by `node:crypto` primitives.

## Tools

| Tool | Purpose |
|------|---------|
| `codec_convert` | Transcode bytes between utf8, ascii, base64, base64url, hex, binary, percent-encoding. |
| `identify_hash` | Classify a hash string — bcrypt / argon2 / pbkdf2 / scrypt / md5crypt / sha256crypt / sha512crypt / django / hex-digest heuristics. |
| `hash_compute` | Compute md5 / sha1 / sha224 / sha256 / sha384 / sha512 / sha3-256 / sha3-512 of bytes or strings. |
| `hmac_compute` | Compute HMAC over a message with a key. Any digest supported by OpenSSL. |
| `hmac_verify` | Constant-time HMAC compare via `timingSafeEqual`. |
| `jwt_decode` | Decode header + claims WITHOUT verifying signature. Flags `alg: none`, missing `exp`, missing `iat`, long-lived tokens. |
| `jwt_verify` | Verify JWT signature. HS256/384/512 with shared secret. RS/PS/ES 256/384/512 with PEM public key. `alg: none` always rejected. PSS padding + MGF1, IEEE P1363 encoding for ECDSA. |
| `cert_inspect` | Parse a PEM X.509 cert — subject, issuer, serial, SAN, validity window, `days_to_expiry`, SHA-256 fingerprint, key type. |
| `entropy_test` | Shannon entropy of a buffer with bucketing (suspicious / likely-text / likely-random). |

## Safety

- **No network.** This server never opens a socket.
- **No external crypto deps.** `package.json` has exactly one runtime dep (`@modelcontextprotocol/sdk`). Every primitive comes from Node's built-in `crypto`.
- **Constant-time compare.** `hmac_verify` and `jwt_verify` use `crypto.timingSafeEqual` with length-mismatch guard.
- **`alg: none` banned.** `jwt_verify` explicitly rejects `none` before the signature branch.
- **Input caps.** Strings/buffers larger than 16 MB are rejected with a structured error — a forensic agent should never paste an entire image in here.

## Install

```bash
cd "MCP tool/crypto-forensics-mcp"
npm install
```

## Run

```bash
node src/index.js
```

Wires up to any MCP-speaking client over stdio.

## Typical forensic flows

- **"What's in this token?"** — `jwt_decode` first, then `jwt_verify` with the issuer's public key.
- **"Is this MD5 or SHA-1?"** — `identify_hash` on the digest.
- **"Does this session cookie have enough entropy?"** — `entropy_test` on the base64-decoded bytes.
- **"When does this cert expire?"** — `cert_inspect` returns `days_to_expiry`.
- **"This webhook sends a signature — validate it."** — `codec_convert` → `hmac_verify`.
