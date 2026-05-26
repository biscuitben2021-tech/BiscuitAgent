#!/usr/bin/env node
// crypto-forensics-mcp: JWT decode/verify, x509 inspection, hash identification,
// HMAC sign/verify, encoding codec, password-hash scheme detection, entropy test.
// Pure Node.js crypto — no external deps, no network.
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import {
  createHash, createHmac, createVerify, createPrivateKey, createPublicKey,
  timingSafeEqual, X509Certificate,
} from "node:crypto";

function argText(x) {
  return { type: "text", text: typeof x === "string" ? x : JSON.stringify(x, null, 2) };
}
function errText(msg) {
  return { isError: true, content: [argText(`ERROR: ${msg}`)] };
}

// ---------------------------------------------------------------------------
// Encoding codec
// ---------------------------------------------------------------------------
const ENCODINGS = new Set(["utf8", "ascii", "base64", "base64url", "hex", "binary", "percent"]);

function decodeFrom(text, encoding) {
  switch (encoding) {
    case "utf8": case "ascii": return Buffer.from(text, encoding);
    case "base64": return Buffer.from(text.replace(/\s+/g, ""), "base64");
    case "base64url": {
      const s = text.replace(/\s+/g, "").replace(/-/g, "+").replace(/_/g, "/");
      const pad = s.length % 4 === 0 ? "" : "=".repeat(4 - (s.length % 4));
      return Buffer.from(s + pad, "base64");
    }
    case "hex": return Buffer.from(text.replace(/\s+/g, ""), "hex");
    case "binary": return Buffer.from(text, "binary");
    case "percent": return Buffer.from(decodeURIComponent(text), "utf8");
    default: throw new Error(`unsupported source encoding: ${encoding}`);
  }
}

function encodeTo(buf, encoding) {
  switch (encoding) {
    case "utf8": return buf.toString("utf8");
    case "ascii": return buf.toString("ascii");
    case "base64": return buf.toString("base64");
    case "base64url":
      return buf.toString("base64").replace(/=+$/, "").replace(/\+/g, "-").replace(/\//g, "_");
    case "hex": return buf.toString("hex");
    case "binary": return buf.toString("binary");
    case "percent": return encodeURIComponent(buf.toString("utf8"));
    default: throw new Error(`unsupported target encoding: ${encoding}`);
  }
}

async function codecConvert({ text, from, to }) {
  if (typeof text !== "string") return errText("text must be a string");
  if (!ENCODINGS.has(from)) return errText(`unsupported from encoding: ${from}`);
  if (!ENCODINGS.has(to)) return errText(`unsupported to encoding: ${to}`);
  if (text.length > 4_000_000) return errText("input too large (4 MB cap)");
  try {
    const buf = decodeFrom(text, from);
    const out = encodeTo(buf, to);
    return { bytes: buf.length, result: out };
  } catch (e) {
    return errText(`conversion failed: ${String(e.message ?? e)}`);
  }
}

// ---------------------------------------------------------------------------
// Hash identification (by length + shape)
// ---------------------------------------------------------------------------
function identifyHash({ text }) {
  if (typeof text !== "string") return errText("text must be a string");
  const s = text.trim();
  const matches = [];

  // Password hashes with $ prefix
  if (/^\$2[aby]\$/.test(s)) matches.push({ scheme: "bcrypt", confidence: "high" });
  if (/^\$1\$/.test(s)) matches.push({ scheme: "md5crypt", confidence: "high" });
  if (/^\$5\$/.test(s)) matches.push({ scheme: "sha256crypt", confidence: "high" });
  if (/^\$6\$/.test(s)) matches.push({ scheme: "sha512crypt", confidence: "high" });
  if (/^\$argon2(i|d|id)\$/.test(s)) matches.push({ scheme: "argon2", confidence: "high" });
  if (/^\$pbkdf2-sha256\$/.test(s)) matches.push({ scheme: "pbkdf2-sha256", confidence: "high" });
  if (/^\$scrypt\$/.test(s)) matches.push({ scheme: "scrypt", confidence: "high" });
  // Django / Flask style
  if (/^pbkdf2_sha256\$/.test(s)) matches.push({ scheme: "django-pbkdf2-sha256", confidence: "high" });

  // Raw hex digest length guesses
  if (/^[a-fA-F0-9]+$/.test(s)) {
    const len = s.length;
    const byLen = {
      8: ["CRC32"],
      16: ["MySQL323"],
      32: ["MD5", "NTLM", "MD4", "LM (partial)"],
      40: ["SHA-1", "MySQL5", "RIPEMD-160"],
      56: ["SHA-224"],
      64: ["SHA-256", "SHA3-256", "BLAKE2s", "Keccak-256"],
      96: ["SHA-384"],
      128: ["SHA-512", "SHA3-512", "BLAKE2b", "Whirlpool"],
    }[len];
    if (byLen) {
      for (const c of byLen) matches.push({ scheme: c, confidence: "medium (length match only)" });
    } else {
      matches.push({ scheme: `unknown hex (${len} chars / ${len / 2} bytes)`, confidence: "low" });
    }
  }

  // JWT
  if (/^eyJ[A-Za-z0-9_-]+\.eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*$/.test(s)) {
    matches.push({ scheme: "JWT (JSON Web Token)", confidence: "high" });
  }

  // UUID
  if (/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(s)) {
    matches.push({ scheme: "UUID", confidence: "high" });
  }

  return { input: s.slice(0, 256), length: s.length, candidates: matches };
}

// ---------------------------------------------------------------------------
// Hash compute
// ---------------------------------------------------------------------------
const HASH_ALGS = ["md5", "sha1", "sha224", "sha256", "sha384", "sha512", "sha3-256", "sha3-512"];

function hashCompute({ text, algorithm = "sha256", encoding = "hex", input_encoding = "utf8" }) {
  if (typeof text !== "string") return errText("text must be a string");
  if (!HASH_ALGS.includes(algorithm)) return errText(`unsupported algorithm: ${algorithm}`);
  try {
    const input = decodeFrom(text, input_encoding);
    const h = createHash(algorithm).update(input).digest();
    return { algorithm, bytes: h.length, digest: encodeTo(h, encoding) };
  } catch (e) {
    return errText(`hash failed: ${String(e.message ?? e)}`);
  }
}

// ---------------------------------------------------------------------------
// HMAC
// ---------------------------------------------------------------------------
function hmacCompute({ text, key, algorithm = "sha256", encoding = "hex", input_encoding = "utf8", key_encoding = "utf8" }) {
  if (typeof text !== "string" || typeof key !== "string") return errText("text and key must be strings");
  if (!HASH_ALGS.includes(algorithm)) return errText(`unsupported algorithm: ${algorithm}`);
  try {
    const input = decodeFrom(text, input_encoding);
    const keyBuf = decodeFrom(key, key_encoding);
    const h = createHmac(algorithm, keyBuf).update(input).digest();
    return { algorithm, bytes: h.length, mac: encodeTo(h, encoding) };
  } catch (e) {
    return errText(`hmac failed: ${String(e.message ?? e)}`);
  }
}

function hmacVerify({ text, key, expected_mac, algorithm = "sha256", input_encoding = "utf8", key_encoding = "utf8", mac_encoding = "hex" }) {
  if (typeof text !== "string" || typeof key !== "string" || typeof expected_mac !== "string") {
    return errText("text, key, expected_mac must be strings");
  }
  try {
    const input = decodeFrom(text, input_encoding);
    const keyBuf = decodeFrom(key, key_encoding);
    const expected = decodeFrom(expected_mac, mac_encoding);
    const computed = createHmac(algorithm, keyBuf).update(input).digest();
    if (computed.length !== expected.length) return { valid: false, reason: "length_mismatch" };
    const ok = timingSafeEqual(computed, expected);
    return { valid: ok, algorithm };
  } catch (e) {
    return errText(`hmac verify failed: ${String(e.message ?? e)}`);
  }
}

// ---------------------------------------------------------------------------
// JWT decode + verify
// ---------------------------------------------------------------------------
function jwtDecode({ token }) {
  if (typeof token !== "string") return errText("token must be a string");
  const parts = token.split(".");
  if (parts.length !== 3) return errText("token is not a three-part JWT");
  try {
    const header = JSON.parse(decodeFrom(parts[0], "base64url").toString("utf8"));
    const payload = JSON.parse(decodeFrom(parts[1], "base64url").toString("utf8"));
    const signatureBytes = decodeFrom(parts[2], "base64url").length;
    const notes = [];
    if (header.alg === "none") notes.push("alg is 'none' — unsigned token, trivially forgeable");
    if (header.alg === "HS256" && signatureBytes !== 32) notes.push(`HS256 signature should be 32 bytes, got ${signatureBytes}`);
    if (payload.exp && typeof payload.exp === "number" && payload.exp * 1000 < Date.now()) {
      notes.push(`token expired at ${new Date(payload.exp * 1000).toISOString()}`);
    }
    if (payload.nbf && typeof payload.nbf === "number" && payload.nbf * 1000 > Date.now()) {
      notes.push(`token not yet valid until ${new Date(payload.nbf * 1000).toISOString()}`);
    }
    return { header, payload, signature_bytes: signatureBytes, notes };
  } catch (e) {
    return errText(`decode failed: ${String(e.message ?? e)}`);
  }
}

function jwtVerify({ token, secret, secret_encoding = "utf8", public_key_pem }) {
  if (typeof token !== "string") return errText("token must be a string");
  const parts = token.split(".");
  if (parts.length !== 3) return errText("token is not a three-part JWT");
  const signingInput = `${parts[0]}.${parts[1]}`;
  let header, payload;
  try {
    header = JSON.parse(decodeFrom(parts[0], "base64url").toString("utf8"));
    payload = JSON.parse(decodeFrom(parts[1], "base64url").toString("utf8"));
  } catch (e) {
    return errText(`decode failed: ${String(e.message ?? e)}`);
  }
  const sig = decodeFrom(parts[2], "base64url");
  const alg = header.alg;
  try {
    // HS family
    if (/^HS(256|384|512)$/.test(alg)) {
      if (typeof secret !== "string") return errText("HS algorithm requires 'secret' string");
      const hashAlg = { HS256: "sha256", HS384: "sha384", HS512: "sha512" }[alg];
      const keyBuf = decodeFrom(secret, secret_encoding);
      const expected = createHmac(hashAlg, keyBuf).update(signingInput).digest();
      if (expected.length !== sig.length) return { valid: false, reason: "signature_length_mismatch", header, payload };
      return { valid: timingSafeEqual(expected, sig), algorithm: alg, header, payload };
    }
    // RS / ES / PS family
    if (/^(RS|ES|PS)(256|384|512)$/.test(alg)) {
      if (typeof public_key_pem !== "string") return errText(`${alg} requires 'public_key_pem'`);
      const hashAlg = { "256": "sha256", "384": "sha384", "512": "sha512" }[alg.slice(2)];
      const pubKey = createPublicKey(public_key_pem);
      const verifier = createVerify(hashAlg);
      verifier.update(signingInput);
      verifier.end();
      let sigBuf = sig;
      // ES signatures from JWTs are raw R|S — convert to DER for node verifier? simplest: pass dsaEncoding: "ieee-p1363"
      const opts = { key: pubKey };
      if (alg.startsWith("ES")) opts.dsaEncoding = "ieee-p1363";
      if (alg.startsWith("PS")) { opts.padding = 6; /* RSA_PKCS1_PSS_PADDING */ opts.saltLength = 32; }
      const ok = verifier.verify(opts, sigBuf);
      return { valid: ok, algorithm: alg, header, payload };
    }
    if (alg === "none") {
      return { valid: false, reason: "alg_none_refused", note: "alg=none is never acceptable" };
    }
    return errText(`unsupported alg: ${alg}`);
  } catch (e) {
    return errText(`verify failed: ${String(e.message ?? e)}`);
  }
}

// ---------------------------------------------------------------------------
// x509 certificate inspection
// ---------------------------------------------------------------------------
function certInspect({ pem }) {
  if (typeof pem !== "string") return errText("pem must be a string");
  try {
    const cert = new X509Certificate(pem);
    const now = new Date();
    const notBefore = new Date(cert.validFrom);
    const notAfter = new Date(cert.validTo);
    const daysToExpiry = Math.round((notAfter - now) / (1000 * 60 * 60 * 24));
    return {
      subject: cert.subject,
      issuer: cert.issuer,
      serial_number: cert.serialNumber,
      fingerprint_sha256: cert.fingerprint256,
      not_before: notBefore.toISOString(),
      not_after: notAfter.toISOString(),
      days_to_expiry: daysToExpiry,
      expired: now > notAfter,
      not_yet_valid: now < notBefore,
      ca: cert.ca ?? null,
      key_usage: cert.keyUsage ?? null,
      subject_alt_name: cert.subjectAltName ?? null,
      public_key_type: cert.publicKey?.asymmetricKeyType ?? null,
      public_key_size: cert.publicKey?.asymmetricKeyDetails ?? null,
    };
  } catch (e) {
    return errText(`cert parse failed: ${String(e.message ?? e)}`);
  }
}

// ---------------------------------------------------------------------------
// Shannon entropy — flag low-entropy tokens being treated as secrets.
// ---------------------------------------------------------------------------
function entropyTest({ text }) {
  if (typeof text !== "string" || text.length === 0) return errText("text must be a non-empty string");
  if (text.length > 200_000) return errText("input too large");
  const freq = new Map();
  for (const ch of text) freq.set(ch, (freq.get(ch) ?? 0) + 1);
  let H = 0;
  for (const n of freq.values()) {
    const p = n / text.length;
    H += -p * Math.log2(p);
  }
  const unique = freq.size;
  // Heuristic bucketing (bits per char, not bits per byte)
  let assessment;
  if (H < 2.5) assessment = "very low — likely natural language or repetitive";
  else if (H < 3.5) assessment = "low — English text range";
  else if (H < 4.5) assessment = "moderate — structured text with some random content";
  else if (H < 5.5) assessment = "high — hex or base64-like";
  else assessment = "very high — likely compressed or random binary";
  return {
    length: text.length,
    unique_chars: unique,
    shannon_entropy_bits_per_char: Number(H.toFixed(4)),
    assessment,
  };
}

// ---------------------------------------------------------------------------
// MCP wiring
// ---------------------------------------------------------------------------
const TOOLS = [
  { name: "codec_convert", description: "Convert text between utf8 / ascii / base64 / base64url / hex / binary / percent encodings." },
  { name: "identify_hash", description: "Identify the likely algorithm of a digest or password-hash string by shape and length." },
  { name: "hash_compute", description: "Compute a hash digest (md5 / sha1 / sha224 / sha256 / sha384 / sha512 / sha3-256 / sha3-512)." },
  { name: "hmac_compute", description: "Compute an HMAC with the given key and algorithm." },
  { name: "hmac_verify", description: "Verify an HMAC using constant-time comparison." },
  { name: "jwt_decode", description: "Decode a JWT without verifying — returns header, payload, and notes about alg=none / expiry / signature length." },
  { name: "jwt_verify", description: "Verify a JWT signature. Supports HS256/384/512 (shared secret) and RS/ES/PS 256/384/512 (public-key PEM)." },
  { name: "cert_inspect", description: "Parse an x509 PEM and return subject/issuer/validity/fingerprint/SAN/key-type." },
  { name: "entropy_test", description: "Shannon entropy estimate (bits per char) — flags low-entropy tokens being treated as secrets." },
];

const schemas = {
  codec_convert: { type: "object", required: ["text", "from", "to"], properties: { text: { type: "string" }, from: { type: "string" }, to: { type: "string" } } },
  identify_hash: { type: "object", required: ["text"], properties: { text: { type: "string" } } },
  hash_compute: { type: "object", required: ["text"], properties: { text: { type: "string" }, algorithm: { type: "string" }, encoding: { type: "string" }, input_encoding: { type: "string" } } },
  hmac_compute: { type: "object", required: ["text", "key"], properties: { text: { type: "string" }, key: { type: "string" }, algorithm: { type: "string" }, encoding: { type: "string" }, input_encoding: { type: "string" }, key_encoding: { type: "string" } } },
  hmac_verify: { type: "object", required: ["text", "key", "expected_mac"], properties: { text: { type: "string" }, key: { type: "string" }, expected_mac: { type: "string" }, algorithm: { type: "string" }, input_encoding: { type: "string" }, key_encoding: { type: "string" }, mac_encoding: { type: "string" } } },
  jwt_decode: { type: "object", required: ["token"], properties: { token: { type: "string" } } },
  jwt_verify: { type: "object", required: ["token"], properties: { token: { type: "string" }, secret: { type: "string" }, secret_encoding: { type: "string" }, public_key_pem: { type: "string" } } },
  cert_inspect: { type: "object", required: ["pem"], properties: { pem: { type: "string" } } },
  entropy_test: { type: "object", required: ["text"], properties: { text: { type: "string" } } },
};

const server = new Server(
  { name: "crypto-forensics-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } },
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({
  tools: TOOLS.map((t) => ({ ...t, inputSchema: schemas[t.name] })),
}));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const name = req.params?.name;
  const args = req.params?.arguments ?? {};
  try {
    let out;
    switch (name) {
      case "codec_convert": out = await codecConvert(args); break;
      case "identify_hash": out = identifyHash(args); break;
      case "hash_compute":  out = hashCompute(args); break;
      case "hmac_compute":  out = hmacCompute(args); break;
      case "hmac_verify":   out = hmacVerify(args); break;
      case "jwt_decode":    out = jwtDecode(args); break;
      case "jwt_verify":    out = jwtVerify(args); break;
      case "cert_inspect":  out = certInspect(args); break;
      case "entropy_test":  out = entropyTest(args); break;
      default: return errText(`unknown tool: ${name}`);
    }
    if (out && out.isError) return out;
    return { content: [argText(out)] };
  } catch (e) {
    return errText(String(e && e.message ? e.message : e));
  }
});

const transport = new StdioServerTransport();
server.connect(transport).catch((e) => {
  process.stderr.write(`crypto-forensics-mcp fatal: ${e}\n`);
  process.exit(1);
});
