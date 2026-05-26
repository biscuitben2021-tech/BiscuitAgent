#!/usr/bin/env node
// resume-screener-mcp — parse, extract, match, rank.
// MIT. Local-only. Read-only on resumes.

import { Server } from '@modelcontextprotocol/sdk/server/index.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from '@modelcontextprotocol/sdk/types.js';
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';

const STATE_DIR = path.join(os.homedir(), '.resume-screener-mcp');
const JD_FILE = path.join(STATE_DIR, 'jds.json');
const MAX_FILE_BYTES = 20 * 1024 * 1024;
const MAX_TEXT_CHARS = 500_000;

function ensureStateDir() {
  if (!fs.existsSync(STATE_DIR)) fs.mkdirSync(STATE_DIR, { recursive: true, mode: 0o700 });
  try { fs.chmodSync(STATE_DIR, 0o700); } catch {}
}

function loadJDs() {
  ensureStateDir();
  if (!fs.existsSync(JD_FILE)) return {};
  try {
    return JSON.parse(fs.readFileSync(JD_FILE, 'utf8'));
  } catch {
    return {};
  }
}

function saveJDs(obj) {
  ensureStateDir();
  const tmp = JD_FILE + '.tmp';
  fs.writeFileSync(tmp, JSON.stringify(obj, null, 2), { mode: 0o600 });
  fs.renameSync(tmp, JD_FILE);
  try { fs.chmodSync(JD_FILE, 0o600); } catch {}
}

function expandPath(p) {
  if (!p) return p;
  if (p.startsWith('~/')) return path.join(os.homedir(), p.slice(2));
  return p;
}

// ---------- file parsing ----------

async function parsePDF(filePath) {
  // Lazy-load pdf-parse so the tool still starts if the dep is missing;
  // returns helpful error if user tries to use it.
  let pdfParse;
  try {
    const mod = await import('pdf-parse/lib/pdf-parse.js');
    pdfParse = mod.default || mod;
  } catch {
    throw new Error('pdf-parse not installed — run `npm install` in the resume-screener-mcp directory');
  }
  const buf = await fsp.readFile(filePath);
  if (buf.length > MAX_FILE_BYTES) throw new Error(`PDF too large: ${buf.length} bytes (cap 20 MB)`);
  const out = await pdfParse(buf);
  return (out.text || '').slice(0, MAX_TEXT_CHARS);
}

async function parseDOCX(filePath) {
  let mammoth;
  try {
    mammoth = (await import('mammoth')).default || (await import('mammoth'));
  } catch {
    throw new Error('mammoth not installed — run `npm install` in the resume-screener-mcp directory');
  }
  const stat = await fsp.stat(filePath);
  if (stat.size > MAX_FILE_BYTES) throw new Error(`DOCX too large: ${stat.size} bytes`);
  const result = await mammoth.extractRawText({ path: filePath });
  return (result.value || '').slice(0, MAX_TEXT_CHARS);
}

async function parseTXT(filePath) {
  const stat = await fsp.stat(filePath);
  if (stat.size > MAX_FILE_BYTES) throw new Error(`TXT too large: ${stat.size} bytes`);
  const txt = await fsp.readFile(filePath, 'utf8');
  return txt.slice(0, MAX_TEXT_CHARS);
}

async function parseAny(filePath) {
  const ext = path.extname(filePath).toLowerCase();
  if (ext === '.pdf') return parsePDF(filePath);
  if (ext === '.docx') return parseDOCX(filePath);
  if (ext === '.txt' || ext === '.md' || ext === '') return parseTXT(filePath);
  throw new Error(`unsupported extension: ${ext}`);
}

// ---------- field extraction ----------

const EMAIL_RE = /[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}/g;
const PHONE_RE = /(\+?\d{1,3}[\s.-]?)?\(?\d{3}\)?[\s.-]?\d{3}[\s.-]?\d{4}/g;
const URL_RE = /https?:\/\/[^\s<>()]+/g;
const LINKEDIN_RE = /(?:linkedin\.com\/in\/|linkedin:)([a-zA-Z0-9\-_/]+)/gi;
const GITHUB_RE = /(?:github\.com\/)([a-zA-Z0-9\-_/]+)/gi;

// Common skill vocabulary — short enough to be fast, broad enough to cover tech.
const DEFAULT_SKILLS = [
  'python','javascript','typescript','java','kotlin','swift','objective-c','c','c++','c#','rust','go','golang','ruby','php','scala','perl','r','matlab','bash','shell','powershell','sql',
  'react','vue','angular','svelte','nextjs','nuxt','remix','gatsby','redux','mobx','tailwind','bootstrap','jquery',
  'nodejs','express','fastapi','django','flask','rails','spring','laravel','dotnet','aspnet','symfony',
  'postgres','postgresql','mysql','mariadb','sqlite','mongodb','redis','elasticsearch','cassandra','dynamodb','bigquery','snowflake','redshift','clickhouse','duckdb','neo4j',
  'docker','kubernetes','k8s','helm','terraform','ansible','puppet','chef','pulumi','cloudformation',
  'aws','gcp','azure','heroku','digitalocean','vercel','netlify','cloudflare','fastly',
  'kafka','rabbitmq','sqs','sns','pubsub','nats','zeromq','kinesis',
  'grpc','graphql','rest','openapi','protobuf','thrift','websocket',
  'linux','unix','macos','windows',
  'git','github','gitlab','bitbucket','ci','cd','jenkins','circleci','travis','github actions','gitlab ci','argo','argocd',
  'prometheus','grafana','datadog','newrelic','splunk','elk','loki','sentry','opentelemetry','jaeger','zipkin',
  'tensorflow','pytorch','keras','scikit-learn','pandas','numpy','scipy','xgboost','lightgbm','huggingface','transformers','spacy','nltk','opencv','jax',
  'machine learning','deep learning','nlp','computer vision','reinforcement learning','llm','rag','embeddings','fine-tuning',
  'distributed systems','microservices','event driven','serverless','lambda',
  'security','penetration testing','oauth','saml','oidc','jwt','mtls',
  'agile','scrum','kanban','jira','confluence','notion',
  'figma','sketch','adobe xd','photoshop','illustrator',
];

function extractFields(text, skillVocab) {
  const vocab = skillVocab && skillVocab.length ? skillVocab : DEFAULT_SKILLS;
  const emails = [...new Set(text.match(EMAIL_RE) || [])];
  const phones = [...new Set(text.match(PHONE_RE) || [])].filter(p => p.replace(/\D/g,'').length >= 10);
  const urls = [...new Set(text.match(URL_RE) || [])];
  const linkedin = [...text.matchAll(LINKEDIN_RE)].map(m => `linkedin.com/in/${m[1].replace(/\/$/,'')}`);
  const github = [...text.matchAll(GITHUB_RE)].map(m => `github.com/${m[1].replace(/\/$/,'')}`);
  const lower = text.toLowerCase();
  const matchedSkills = [];
  for (const s of vocab) {
    const pat = s.toLowerCase();
    // Word-boundary match; allow + and # inside the skill token.
    const escaped = pat.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
    const re = new RegExp(`(^|[^a-z0-9+#.])${escaped}([^a-z0-9+#.]|$)`, 'i');
    if (re.test(lower)) matchedSkills.push(s);
  }
  const name = extractName(text);
  const yearsExp = extractYearsOfExperience(text);
  const education = extractEducation(text);
  return {
    name,
    email: emails[0] || null,
    phone: phones[0] || null,
    urls: [...new Set([...urls, ...linkedin.map(l=>`https://${l}`), ...github.map(g=>`https://${g}`)])].slice(0, 10),
    linkedin: linkedin[0] || null,
    github: github[0] || null,
    skills: matchedSkills,
    years_experience: yearsExp,
    education,
    raw_text_length: text.length,
  };
}

function extractName(text) {
  // Heuristic: first line of resume that looks like a name (2-4 capitalized words, no digits, no email).
  const lines = text.split('\n').map(l => l.trim()).filter(l => l.length > 0 && l.length < 80);
  for (const line of lines.slice(0, 8)) {
    if (/@/.test(line)) continue;
    if (/\d/.test(line)) continue;
    const words = line.split(/\s+/);
    if (words.length < 2 || words.length > 5) continue;
    const capitalized = words.filter(w => /^[A-Z][a-zA-Z\-'.]*$/.test(w));
    if (capitalized.length >= 2 && capitalized.length === words.length) return line;
  }
  return null;
}

function extractYearsOfExperience(text) {
  // Two strategies combined: explicit statements ("7 years of experience") and date-range inference.
  const m = text.match(/(\d{1,2})\+?\s*(?:years?|yrs?)\s+(?:of\s+)?(?:experience|exp)/i);
  if (m) return parseInt(m[1], 10);

  // Scan date ranges and sum distinct months.
  const now = new Date();
  const ranges = [];
  const monthNames = '(?:jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)[a-z]*';
  const yearRe = /(\d{4})\s*[-\u2013\u2014]\s*(present|current|\d{4})/gi;
  for (const mm of text.matchAll(yearRe)) {
    const start = parseInt(mm[1], 10);
    const endRaw = mm[2].toLowerCase();
    const end = endRaw === 'present' || endRaw === 'current' ? now.getFullYear() : parseInt(endRaw, 10);
    if (start >= 1970 && end >= start && end <= now.getFullYear() + 1) {
      ranges.push([start * 12, end * 12]);
    }
  }
  const monthYearRe = new RegExp(`${monthNames}\\s+(\\d{4})\\s*[-\\u2013\\u2014]\\s*(?:(${monthNames})\\s+(\\d{4})|present|current)`, 'gi');
  for (const mm of text.matchAll(monthYearRe)) {
    const startYear = parseInt(mm[1], 10);
    let endYear, endMonth;
    if (mm[3]) { endYear = parseInt(mm[3], 10); endMonth = 6; }
    else { endYear = now.getFullYear(); endMonth = now.getMonth() + 1; }
    if (startYear >= 1970 && endYear >= startYear) {
      ranges.push([startYear * 12, endYear * 12 + endMonth]);
    }
  }
  if (!ranges.length) return null;
  // Merge overlapping
  ranges.sort((a, b) => a[0] - b[0]);
  const merged = [ranges[0]];
  for (let i = 1; i < ranges.length; i++) {
    const prev = merged[merged.length - 1];
    if (ranges[i][0] <= prev[1]) prev[1] = Math.max(prev[1], ranges[i][1]);
    else merged.push(ranges[i]);
  }
  const totalMonths = merged.reduce((s, [a, b]) => s + (b - a), 0);
  return Math.round(totalMonths / 12);
}

function extractEducation(text) {
  const degrees = [];
  if (/\bph\.?d\b|doctorate/i.test(text)) degrees.push('phd');
  if (/\b(m\.?s\.?|master'?s|mba|m\.eng)\b/i.test(text)) degrees.push('masters');
  if (/\b(b\.?s\.?|b\.?a\.?|bachelor'?s|b\.eng|b\.tech)\b/i.test(text)) degrees.push('bachelors');
  if (/\bassociate'?s\b/i.test(text)) degrees.push('associates');
  return degrees;
}

// ---------- matching ----------

const EDUCATION_RANK = { 'none': 0, 'highschool': 1, 'associates': 2, 'bachelors': 3, 'masters': 4, 'phd': 5 };

function matchResume(fields, jd) {
  const required = (jd.required_skills || []).map(s => s.toLowerCase());
  const nice = (jd.nice_to_have || []).map(s => s.toLowerCase());
  const resumeSkills = new Set((fields.skills || []).map(s => s.toLowerCase()));
  const matched = required.filter(s => resumeSkills.has(s));
  const missing = required.filter(s => !resumeSkills.has(s));
  const niceMatched = nice.filter(s => resumeSkills.has(s));
  const reqRate = required.length ? matched.length / required.length : 1.0;
  const niceRate = nice.length ? niceMatched.length / nice.length : 0;
  const minYears = jd.min_years || 0;
  const resumeYears = fields.years_experience || 0;
  const expScore = minYears === 0 ? 1.0 : Math.min(1.0, resumeYears / minYears);
  const seniority = (jd.seniority || []).map(s => s.toLowerCase());
  const seniorityMatched = seniority.some(t => new RegExp(`\\b${t}\\b`, 'i').test(JSON.stringify(fields)));
  const seniorityScore = seniority.length === 0 ? 0.5 : (seniorityMatched ? 1.0 : 0.0);
  const jdEdu = jd.min_education || null;
  let eduScore = 1.0;
  if (jdEdu) {
    const want = EDUCATION_RANK[jdEdu.toLowerCase()] || 0;
    const have = Math.max(0, ...(fields.education || []).map(e => EDUCATION_RANK[e] || 0));
    eduScore = have >= want ? 1.0 : have / Math.max(1, want);
  }
  const contactScore = (fields.email ? 0.5 : 0) + (fields.phone ? 0.5 : 0);

  const score =
    0.40 * reqRate +
    0.15 * niceRate +
    0.20 * expScore +
    0.10 * seniorityScore +
    0.10 * eduScore +
    0.05 * contactScore;

  return {
    score: Math.round(score * 1000) / 1000,
    breakdown: {
      required_skill_match: `${matched.length}/${required.length}`,
      required_skill_score: Math.round(reqRate * 100) / 100,
      nice_to_have_match: `${niceMatched.length}/${nice.length}`,
      nice_to_have_score: Math.round(niceRate * 100) / 100,
      years_experience: `${resumeYears} / min ${minYears}`,
      experience_score: Math.round(expScore * 100) / 100,
      seniority_keyword_matched: seniorityMatched,
      seniority_score: seniorityScore,
      education_score: Math.round(eduScore * 100) / 100,
      contact_score: contactScore,
    },
    matched,
    missing,
    nice_matched: niceMatched,
  };
}

// ---------- directory scan ----------

async function walkDir(dir, acc = []) {
  const entries = await fsp.readdir(dir, { withFileTypes: true });
  for (const e of entries) {
    const full = path.join(dir, e.name);
    if (e.isDirectory()) await walkDir(full, acc);
    else if (e.isFile()) {
      const ext = path.extname(e.name).toLowerCase();
      if (['.pdf', '.docx', '.txt', '.md'].includes(ext)) acc.push(full);
    }
  }
  return acc;
}

// ---------- MCP server ----------

const server = new Server({ name: 'resume-screener-mcp', version: '1.0.0' }, { capabilities: { tools: {} } });

const TOOLS = [
  {
    name: 'resume_parse_file',
    description: 'Parse one resume file (PDF/DOCX/TXT) and return extracted structured fields.',
    inputSchema: {
      type: 'object',
      properties: {
        path: { type: 'string', description: 'Absolute or ~-relative path to the resume file.' },
        skill_vocab: { type: 'array', items: { type: 'string' }, description: 'Optional custom skill list.' },
      },
      required: ['path'],
    },
  },
  {
    name: 'resume_parse_dir',
    description: 'Recursively parse every resume in a directory.',
    inputSchema: {
      type: 'object',
      properties: {
        dir: { type: 'string' },
        skill_vocab: { type: 'array', items: { type: 'string' } },
      },
      required: ['dir'],
    },
  },
  {
    name: 'resume_extract_skills',
    description: 'Extract skills from arbitrary text using a vocabulary list.',
    inputSchema: {
      type: 'object',
      properties: {
        text: { type: 'string' },
        skill_vocab: { type: 'array', items: { type: 'string' } },
      },
      required: ['text'],
    },
  },
  {
    name: 'resume_extract_experience',
    description: 'Infer years of experience from date ranges in text.',
    inputSchema: {
      type: 'object',
      properties: { text: { type: 'string' } },
      required: ['text'],
    },
  },
  {
    name: 'jd_register',
    description: 'Register a named job description for later matching.',
    inputSchema: {
      type: 'object',
      properties: {
        name: { type: 'string' },
        required_skills: { type: 'array', items: { type: 'string' } },
        nice_to_have: { type: 'array', items: { type: 'string' } },
        min_years: { type: 'number' },
        seniority: { type: 'array', items: { type: 'string' } },
        min_education: { type: 'string', description: 'bachelors | masters | phd' },
        description: { type: 'string' },
      },
      required: ['name', 'required_skills'],
    },
  },
  {
    name: 'jd_list',
    description: 'List registered job descriptions.',
    inputSchema: { type: 'object', properties: {} },
  },
  {
    name: 'resume_match',
    description: 'Score one resume file against a registered JD with a full breakdown.',
    inputSchema: {
      type: 'object',
      properties: {
        path: { type: 'string' },
        jd: { type: 'string' },
      },
      required: ['path', 'jd'],
    },
  },
  {
    name: 'resume_bulk_rank',
    description: 'Rank every resume in a directory against a JD. Returns top N with breakdowns.',
    inputSchema: {
      type: 'object',
      properties: {
        dir: { type: 'string' },
        jd: { type: 'string' },
        top_n: { type: 'number', default: 10 },
      },
      required: ['dir', 'jd'],
    },
  },
];

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args } = req.params;
  try {
    switch (name) {
      case 'resume_parse_file': {
        const p = expandPath(args.path);
        const text = await parseAny(p);
        const fields = extractFields(text, args.skill_vocab);
        return { content: [{ type: 'text', text: JSON.stringify({ path: p, ...fields }, null, 2) }] };
      }
      case 'resume_parse_dir': {
        const d = expandPath(args.dir);
        const files = await walkDir(d);
        const out = [];
        for (const f of files) {
          try {
            const text = await parseAny(f);
            out.push({ path: f, ...extractFields(text, args.skill_vocab) });
          } catch (e) {
            out.push({ path: f, error: String(e.message || e) });
          }
        }
        return { content: [{ type: 'text', text: JSON.stringify({ count: out.length, resumes: out }, null, 2) }] };
      }
      case 'resume_extract_skills': {
        const fields = extractFields(String(args.text || ''), args.skill_vocab);
        return { content: [{ type: 'text', text: JSON.stringify({ skills: fields.skills }, null, 2) }] };
      }
      case 'resume_extract_experience': {
        const yrs = extractYearsOfExperience(String(args.text || ''));
        return { content: [{ type: 'text', text: JSON.stringify({ years_experience: yrs }, null, 2) }] };
      }
      case 'jd_register': {
        const jds = loadJDs();
        const jd = {
          name: args.name,
          required_skills: args.required_skills || [],
          nice_to_have: args.nice_to_have || [],
          min_years: args.min_years || 0,
          seniority: args.seniority || [],
          min_education: args.min_education || null,
          description: args.description || '',
          created_at: new Date().toISOString(),
        };
        jds[jd.name] = jd;
        saveJDs(jds);
        return { content: [{ type: 'text', text: `Registered JD ${jd.name}` }] };
      }
      case 'jd_list': {
        const jds = loadJDs();
        const rows = Object.values(jds).map(j => ({
          name: j.name,
          required: j.required_skills.length,
          nice: j.nice_to_have.length,
          min_years: j.min_years,
        }));
        return { content: [{ type: 'text', text: JSON.stringify(rows, null, 2) }] };
      }
      case 'resume_match': {
        const jds = loadJDs();
        const jd = jds[args.jd];
        if (!jd) throw new Error(`unknown jd: ${args.jd}`);
        const p = expandPath(args.path);
        const text = await parseAny(p);
        const fields = extractFields(text);
        const match = matchResume(fields, jd);
        return { content: [{ type: 'text', text: JSON.stringify({ path: p, name: fields.name, ...match }, null, 2) }] };
      }
      case 'resume_bulk_rank': {
        const jds = loadJDs();
        const jd = jds[args.jd];
        if (!jd) throw new Error(`unknown jd: ${args.jd}`);
        const d = expandPath(args.dir);
        const files = await walkDir(d);
        const results = [];
        for (const f of files) {
          try {
            const text = await parseAny(f);
            const fields = extractFields(text);
            const match = matchResume(fields, jd);
            results.push({ path: f, name: fields.name, email: fields.email, ...match });
          } catch (e) {
            results.push({ path: f, error: String(e.message || e), score: 0 });
          }
        }
        results.sort((a, b) => (b.score || 0) - (a.score || 0));
        const topN = args.top_n || 10;
        return { content: [{ type: 'text', text: JSON.stringify({ total: results.length, top: results.slice(0, topN) }, null, 2) }] };
      }
      default:
        throw new Error(`unknown tool: ${name}`);
    }
  } catch (e) {
    return { isError: true, content: [{ type: 'text', text: `Error: ${e.message || String(e)}` }] };
  }
});

await server.connect(new StdioServerTransport());
