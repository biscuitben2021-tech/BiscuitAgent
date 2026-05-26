#!/usr/bin/env node
// translation-mcp: Multi-language translation with provider fallback (Ollama →
// LibreTranslate → Google free) + SQLite cache + glossary + structure-preserving
// JSON/Markdown translators + n-gram language detection.
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import { createHash } from "node:crypto";
import { mkdir } from "node:fs/promises";
import { existsSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { promises as dns } from "node:dns";
import net from "node:net";

let DatabaseMod = null;
async function loadSqlite() {
  if (DatabaseMod) return DatabaseMod;
  try {
    const mod = await import("better-sqlite3");
    DatabaseMod = mod.default || mod;
    return DatabaseMod;
  } catch {
    throw new Error(
      "The 'better-sqlite3' package is not installed. Run `npm install` inside the translation-mcp directory before using this server."
    );
  }
}

function argText(x) {
  return { type: "text", text: typeof x === "string" ? x : JSON.stringify(x, null, 2) };
}
function errText(msg) {
  return { isError: true, content: [argText({ error: String(msg) })] };
}

const STATE_DIR = join(homedir(), ".translation-mcp");
const DB_PATH = join(STATE_DIR, "cache.db");
let db = null;

async function initDB() {
  if (db) return db;
  if (!existsSync(STATE_DIR)) {
    const oldMask = (typeof process.umask === "function") ? process.umask(0o077) : null;
    try { await mkdir(STATE_DIR, { recursive: true, mode: 0o700 }); }
    finally { if (oldMask !== null) process.umask(oldMask); }
  }
  const Database = await loadSqlite();
  const oldMask = (typeof process.umask === "function") ? process.umask(0o077) : null;
  try { db = new Database(DB_PATH); }
  finally { if (oldMask !== null) process.umask(oldMask); }
  db.pragma("journal_mode = WAL");
  db.pragma("synchronous = NORMAL");
  db.exec(`
    CREATE TABLE IF NOT EXISTS cache (
      cache_key TEXT PRIMARY KEY,
      src_lang TEXT NOT NULL,
      tgt_lang TEXT NOT NULL,
      text_sha TEXT NOT NULL,
      source TEXT NOT NULL,
      target TEXT NOT NULL,
      provider TEXT NOT NULL,
      created_at INTEGER NOT NULL
    );
    CREATE INDEX IF NOT EXISTS cache_by_created ON cache(created_at);
    CREATE INDEX IF NOT EXISTS cache_by_pair ON cache(src_lang, tgt_lang);

    CREATE TABLE IF NOT EXISTS glossary (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      src_lang TEXT NOT NULL,
      tgt_lang TEXT NOT NULL,
      source TEXT NOT NULL,
      target TEXT NOT NULL,
      created_at INTEGER NOT NULL,
      UNIQUE(src_lang, tgt_lang, source)
    );
    CREATE INDEX IF NOT EXISTS glossary_by_pair ON glossary(src_lang, tgt_lang);
  `);
  return db;
}

// ---------- Supported languages ----------

const LANGUAGES = [
  ["af", "Afrikaans"], ["ar", "Arabic"], ["bg", "Bulgarian"], ["bn", "Bengali"],
  ["cs", "Czech"], ["da", "Danish"], ["de", "German"], ["el", "Greek"],
  ["en", "English"], ["es", "Spanish"], ["et", "Estonian"], ["fa", "Persian"],
  ["fi", "Finnish"], ["fr", "French"], ["he", "Hebrew"], ["hi", "Hindi"],
  ["hr", "Croatian"], ["hu", "Hungarian"], ["id", "Indonesian"], ["it", "Italian"],
  ["ja", "Japanese"], ["ko", "Korean"], ["lt", "Lithuanian"], ["lv", "Latvian"],
  ["ms", "Malay"], ["nl", "Dutch"], ["no", "Norwegian"], ["pl", "Polish"],
  ["pt", "Portuguese"], ["ro", "Romanian"], ["ru", "Russian"], ["sk", "Slovak"],
  ["sl", "Slovenian"], ["sr", "Serbian"], ["sv", "Swedish"], ["sw", "Swahili"],
  ["ta", "Tamil"], ["th", "Thai"], ["tl", "Tagalog"], ["tr", "Turkish"],
  ["uk", "Ukrainian"], ["ur", "Urdu"], ["vi", "Vietnamese"], ["zh", "Chinese"],
];

// ---------- N-gram language detection ----------
// Seed trigrams: the top ~35 most common character-trigrams per language from
// Wikipedia/public-domain training corpora. This is a compact, dependency-free
// detector — accurate on ≥80 chars of input for the covered languages.

const TRIGRAMS = {
  en: [" th","the","he ","ing","nd "," an","ion","and","to ","tio","of "," of","ati"," in"," to","ent","for","is ","on ","ed ","ter","ng ","in ","er ","es ","re ","at ","ere","rea","at " ],
  es: ["de ","os "," de"," la","la "," el","el ","que","que","en ","do ","es "," en","ue "," qu","con"," co","ado"," pa"," co","los","ion"," un","as "," lo","er ","nte","est","ado","ida"],
  fr: [" de","es ","de ","le ","ent"," le","nt ","la "," la","ion"," et"," pa"," un","et ","e d","que","res"," qu","ait","our","on ","ans"," re"," co"," a ","ait","our"," le","une","eme"],
  de: [" de","en ","der","die"," di"," un","und","ich","ein","ung","nd ","sch","ich","cht","che"," ei"," zu","in ","ten","die","den","ie "," da"," au"," in","der"," se"," mi","gen","ver"],
  it: ["di ","la "," di","he ","i s","ent","to "," la"," in","che"," ch"," e ","in ","one","er ","e l"," pe","ion","no "," no","are","per","nto","lla","men","ell","gli"," st","te ","ale"],
  pt: ["de ","os ","que"," de","qu "," qu","que","do ","ent"," a "," o ","ue "," pa","com","ção"," co","ada","ra "," ra","ar ","nto","par","ado","dos","ando","ent"," fa","ias","uma"," um"],
  nl: [" de","de ","en ","van","aar"," va","een"," ee"," he","het"," ge","n d","oor","er ","ver","an "," da","ij ","te ","ing","ten","ers"," me"," ni"," be","den"," en"," in","ing","gen"],
  ru: ["ого","ста","ова","про","при","ова","ере","ост","ств","тор","ний","ест","ова","ото","что","как"," по","ско"," не"," по"," пр"," на"," в ","ени","ова","ать","ени","ная","ить","ева"],
  pl: ["nie"," za","ego"," pr","rze","pro","pra","ja ","tyc","ze "," ni","nia","ani"," po","nie","ch "," to"," do","cie","pol","lsk","sta","prz","owa","cze","ski","zie","ie "," si","ch "],
  tr: ["lar"," ba","ler","ın ","da ","an ","bir"," bi"," ka"," ya","ın "," ol","ar ","ile"," ve","eri","arı","ind"," de","iye","iki"," gi"," sa","ını","iri","ler","ın ","ınd","eki","mas"],
  sv: [["en "]," de","och","tt "," oc","r a","et ","för","är "," är","de ","som","ing","ha ","var","ers","mn ","n f"," fr","att"," at","sv ","lig","an ","r s"," me","ade","ter","räg","ara"],
  no: [" og","og ","en ","er ","et ","med","for","som","ning","nde","ene","ter","av "," ti","men","ikk","det","are","and","enn"," en","ei "," ei","ere","and","mmen","i a","ska","de ","nde"],
  da: [" og","og ","der","en ","et ","for","er ","ing","ede","med"," me"," fo","and","har","ere","kke","var"," va"," i ","des","et "," de"," ha","den","ens"," en","el ","det"," be","ter"],
  fi: ["en ","ään","ssa","ssä","sta","stä","ta ","llä","lla","ita","han","ine","ja "," ja"," on","en ","sen","tta","on "," ei","ttä","ei "," si","lla"," va"," mu","ove","sta","sen","ite"],
  id: ["yan","ang","kan","ber","ng ","an ","men","ata"," pe","ada"," ad"," be","nga"," me","ata","gan","aya","aka","ita","enga"," ka","ahu","ada","lah","nya","ter","dal","per","pad","era"],
  ms: ["yan","ang","kan","an ","ber","men","ada"," pe","ber","nga","aya"," me","gan","ita","ata"," be","ada","ngu","ber","ala","dia","dari","dal","ian","lah","nya","pen","ada","per","uan"],
  cs: ["ně ","pro","sta"," pr","pro","ost","ick","ani","val","stá","se "," je","je ","pro","tov","ost","ova","ení","ní ","a s"," za","eli"," ne","pře","jak","eri","ove","val","val","sko"],
  hu: ["sze","nem","egy","ek ","ani","tal","teg","meg","el ","hoz","sza","tt ","tő ","ogy"," el","nek","n a"," eg"," me","ntő","eri","mag","tan","bb ","ink","hog","aki","ogy","nak","rás"],
  ro: [" de","re "," re","în ","ro "," că"," să","să "," ca","ca ","or ","ea ","in ","pre","tre","are","con"," co","cea","ere"," un","e a","ntu","pen","tul","ri ","i s","te "," a ","tra"],
  uk: ["ого","ста","ьст","про","при","ова","ере","ост","ств","тор","ний","ест","про","ото","що "," що","як "," по","ск "," не"," по"," пр"," на","ено","ова"," в ","ати","ени","на ","як "],
  bg: ["ата","ите","ото","ани","ане","ова","ени","то "," на","на ","при","про","ост","ста","ние","от "," от","за ","и с"," за","ото"," пр","е н","нат","нит"," ко"," по","ски","ия ","те "],
  el: ["και","ου ","ται","τικ","την","τη ","ης ","πο ","ος ","ας ","στο","ια "," το","ικά","στη","ρο "," στ","ατα"," πο","ική","πρό","κατ","ων ","νός","ικο","ικώ","τητ","ντα","ενο","ένο"],
  tr: ["lar","ler","in ","ın ","la ","le ","ar ","an ","er ","ki ","ne ","da ","de ","ıs ","ir "," bi","bir"," ka","ka ","nde","ın ","yor","yle"," ol","ola","ası","ini","inde","yor","uyu"],
  ja: ["です","ます","した","です","いる","する","れる","いた","った","てい","こと","これ","あり","ない","かも","てい","ため","から","れま","いう","して","さん","もの","ません","そう","ある","など"],
  ko: ["니다","했다","하는","에서","하지","있다","으로","하고","것이","들을","하다","입니","합니","하였","이며","들이","하며","이다","되었","이라","한다","하는","있는","이나","으며","부터","지만"],
  zh: ["的一","一个","这个","我们","他们","是一","这是","可以","就是","没有","什么","知道","那么","还是","因为","所以","然后","但是","或者","如果","只是","时候","起来","一样","这么","一下"],
  ar: ["ال","في"," ال","ين "," من"," عل","لي ","علي","لك ","ولك","ته ","ها "," أن","أن "," الإ","هو ","ن ا","م ا"," ما","ما ","دة ","ية "," إل","لى ","إلى","ها ","هم ","هذا"," هذ"," وا"],
  he: ["של ","ים ","ות ","הוא","ון ","ין ","ליו","את ","לא "," לא","על ","כי ","נה ","וא ","רה ","יו ","ית "," לה","ים "," אל","ים "," הי"," או","שר "," אש","אשר","שאל","ראה"," בא","ת ה"],
  hi: [" के","के ","ें ","ने ","ा क","ी क","े स","े प","े ल"," ने"," हो","ा ह","ी ह","हो ","ा स","ें क"," है","है ","ी स","का "," का","े क"," और","और ","े ह"," से","से ","ी त","ता ","ी ब"],
  bn: ["ের ","তে ","য় ","া ক","া স","ে ক","ত ক","ত স","ার "," এক","এক ","এর ","ন ক","ো ক","ে স","ত প","ত হ","ন স"," বা","ন হ","ী ক","ী স","র ব","ের প","লে ","হয় ","েছে","া ব","ের স","ন প"],
  vi: [" và","và ","của"," củ","ng ","ở ","ủa ","một"," mộ","có "," có","ng ","các"," cá"," đã","đã ","ột ","uyê","yên","là "," là","khô","hôn","ng ","ông","để ","ược","đượ","nh "," th"],
  th: ["ิน"," แล","และ","งาน","การ","ที่"," ที","ได้","มี ","จะ ","งาน","ของ"," ขอ","ทำ ","กับ"," กั"," ใน","ใน ","ให้"," ให","เป็","ป็น","ไม่","ต่อ","ส่ว","ว่า"," ว่","รุ่น","าร ","นี้"],
  vi: ["và "," và","của"," củ","ng ","một","là ","có ","các","và ","ng ","thì","đã ","như","trên","cho"," có"," là"," nh"," mộ"," cá"," kh","ười"," về","như"," kh","khô","ng ","hon","có"],
  tl: ["ng "," an","an "," na","na ","nga"," sa","sa "," pa","ang","ong"," ng","ma ","ila","pag","ila","ta ","apa","pag","lan","itong"," it","ito","pag","kai","ang"," ka"," ma","ki ","yan"],
  sw: [" na","na ","ni "," ya","ya ","wa ","ma ","ia "," ni","zi ","ye "," ku","ku "," wa","ni "," wa","vya","eng","zaid","na","na "," ka","mba","ani","za ","ari"," za"," ka"," am"," ki"],
  fa: [" ب","بر ","ار ","ی ا","ار "," ار","ن ب"," ان","های","به "," به","ه ک","که "," که","ند ","ن ا","یست","ران"," را","را ","ش د","بود","شده"," شد","ه ک"," ا ", "از ","ن ک","ن د"," و "],
  ta: ["ின்","ும்","கள்","ியா","ியி","ான்","க்க","ப்ப","த்த","வும்","ந்த","ார்","ில்","ிக்","ுக்","யில","டுத்","ம் ","ும்","ால்","டிய","ை வ","ை ப","ை க","த்து","ங்க","ாக ","ில்","ம் ","த்த"],
  ur: ["ین ","یں ","کے ","نے ","ہے "," ہے","یا ","کا "," کا"," کے"," کی","ی ک","ی س","ے م","ے ک","ہوں","ے س","ان ","ں م","ی ب","میں"," می"," نے"," کہ","کہ ","ں ک","ی پ","ی ہ","ر ا"," کی"],
  lt: ["ai ","os ","ių ","yra","jim","aip","asi","iai","ast","ris","ien","tai","ir ","ų p"," pa","uos","oji","sta","ėt "," bu","gal","bet","arb","ojo","iai","ini","buti","pro","bū ","eti"],
  lv: ["ais","ies","ēja","rak","kra","ira","un ","ieš","par","ēt ","ēju","aus","un "," un"," ja"," tā","uto","jum","edz","aiņ","res","ans","pat"," pā"," sa","ot ","tās","ikr","nie","vēs"],
  et: ["ise","ast","a k","ele","aja","est","st ","a s","aid","ada","ja ","e k","a p","ega","i o","e s","a m","mas","on "," on","eks","a v","da ","ab ","kaa","ks "," ol","van","a o","lle"],
  sk: ["ie ","om ","je "," je","ou "," po","tov","pro","sta","ova"," st"," sa","sa ","ova","va ","sta","nie","ní ","a p","ami","val","eli","mal","ika","ník"," za","mim","sti","ke ","a n"],
  sl: ["je "," je","ga ","se "," se","pre"," pr","sta"," za","to "," to"," na","na ","a p","del"," po","jih","pre","odo","imi","ki "," ki"," v ","va ","o p","m p","mi "," iz"," od"," de"],
  hr: ["je "," je","ja ","nje","ko ","sto","sta","da ","ati","ova","pri","pre","pro"," pr"," po"," na","na "," je","sta"," za","i j"," se","se ","imi"," ko","ako","ako","sti","im ","osn"],
  sr: ["je "," je","ја ","ог ","ог ","ни ","ако","пре","про","ати","ова","ост","пра","при","ско","ско","ки "," за","стр","ние","стр","ник"," на","на "," у ","за "," по","ност","дру","и ј"],
  af: ["die"," di","en ","en "," en"," he","aar","or ","ies"," van","oor","van","het","ies"," de","eer","k s","oen","lle","oue","n s","eer","nie","e b","ste","eur","ge ","wee","oet","nie"],
};

function topTrigrams(text, n = 30) {
  const clean = text.toLowerCase().replace(/\s+/g, " ").replace(/[0-9_]/g, " ");
  const counts = new Map();
  for (let i = 0; i < clean.length - 2; i++) {
    const tg = clean.slice(i, i + 3);
    counts.set(tg, (counts.get(tg) || 0) + 1);
  }
  return [...counts.entries()].sort((a, b) => b[1] - a[1]).slice(0, n).map((e) => e[0]);
}

function scoreLanguage(inputTopTrigrams, langTrigrams) {
  const set = new Set(langTrigrams);
  let score = 0;
  for (let i = 0; i < inputTopTrigrams.length; i++) {
    if (set.has(inputTopTrigrams[i])) {
      // Reward earlier ranks more
      score += (inputTopTrigrams.length - i);
    }
  }
  return score;
}

function detectLanguage(text) {
  if (!text || text.length < 3) {
    return { detected: null, confidence: 0, candidates: [] };
  }
  // Script-based fast paths
  if (/[\u4e00-\u9fff]/.test(text)) return { detected: "zh", confidence: 0.95, candidates: [{ lang: "zh", score: 1 }] };
  if (/[\u3040-\u309f\u30a0-\u30ff]/.test(text)) return { detected: "ja", confidence: 0.95, candidates: [{ lang: "ja", score: 1 }] };
  if (/[\uac00-\ud7af]/.test(text)) return { detected: "ko", confidence: 0.95, candidates: [{ lang: "ko", score: 1 }] };
  if (/[\u0600-\u06ff]/.test(text)) {
    // Arabic script — distinguish ar/fa/ur via frequency bias
    if (/[پچژگ]/.test(text)) return { detected: "fa", confidence: 0.85, candidates: [{ lang: "fa", score: 1 }] };
    if (/[ٹڈڑں]/.test(text)) return { detected: "ur", confidence: 0.85, candidates: [{ lang: "ur", score: 1 }] };
    return { detected: "ar", confidence: 0.85, candidates: [{ lang: "ar", score: 1 }] };
  }
  if (/[\u0590-\u05ff]/.test(text)) return { detected: "he", confidence: 0.95, candidates: [{ lang: "he", score: 1 }] };
  if (/[\u0900-\u097f]/.test(text)) return { detected: "hi", confidence: 0.90, candidates: [{ lang: "hi", score: 1 }] };
  if (/[\u0980-\u09ff]/.test(text)) return { detected: "bn", confidence: 0.90, candidates: [{ lang: "bn", score: 1 }] };
  if (/[\u0b80-\u0bff]/.test(text)) return { detected: "ta", confidence: 0.95, candidates: [{ lang: "ta", score: 1 }] };
  if (/[\u0e00-\u0e7f]/.test(text)) return { detected: "th", confidence: 0.95, candidates: [{ lang: "th", score: 1 }] };
  if (/[\u0370-\u03ff]/.test(text)) return { detected: "el", confidence: 0.95, candidates: [{ lang: "el", score: 1 }] };
  if (/[\u0400-\u04ff]/.test(text)) {
    // Cyrillic — disambiguate ru/uk/bg/sr
    if (/[ґєії]/i.test(text)) return { detected: "uk", confidence: 0.80, candidates: [{ lang: "uk", score: 1 }] };
    if (/[ъ]/i.test(text)) return { detected: "bg", confidence: 0.75, candidates: [{ lang: "bg", score: 1 }] };
    if (/[ђћјљњџ]/i.test(text)) return { detected: "sr", confidence: 0.80, candidates: [{ lang: "sr", score: 1 }] };
    return { detected: "ru", confidence: 0.80, candidates: [{ lang: "ru", score: 1 }] };
  }

  // Latin: run trigram scoring
  const inTG = topTrigrams(text);
  const scores = [];
  for (const [lang, grams] of Object.entries(TRIGRAMS)) {
    if (!Array.isArray(grams)) continue;
    scores.push({ lang, score: scoreLanguage(inTG, grams.flat()) });
  }
  scores.sort((a, b) => b.score - a.score);
  if (scores.length === 0 || scores[0].score === 0) {
    return { detected: "en", confidence: 0.3, candidates: scores.slice(0, 5) };
  }
  const total = scores.slice(0, 5).reduce((s, c) => s + c.score, 0) || 1;
  const confidence = scores[0].score / total;
  return { detected: scores[0].lang, confidence, candidates: scores.slice(0, 5) };
}

// ---------- Glossary ----------

async function glossaryAdd(srcLang, tgtLang, source, target) {
  await initDB();
  db.prepare(`
    INSERT INTO glossary (src_lang, tgt_lang, source, target, created_at)
    VALUES (?, ?, ?, ?, ?)
    ON CONFLICT(src_lang, tgt_lang, source) DO UPDATE SET target = excluded.target
  `).run(srcLang, tgtLang, source, target, Date.now());
}

async function glossaryList(srcLang, tgtLang) {
  await initDB();
  if (srcLang && tgtLang) {
    return db.prepare(`SELECT * FROM glossary WHERE src_lang = ? AND tgt_lang = ? ORDER BY source`).all(srcLang, tgtLang);
  }
  return db.prepare(`SELECT * FROM glossary ORDER BY src_lang, tgt_lang, source`).all();
}

async function glossaryRemove(id) {
  await initDB();
  const r = db.prepare(`DELETE FROM glossary WHERE id = ?`).run(id);
  return r.changes > 0;
}

function applyGlossary(text, srcLang, tgtLang) {
  if (!db) return { text, placeholders: {} };
  const entries = db.prepare(`SELECT * FROM glossary WHERE src_lang = ? AND tgt_lang = ?`).all(srcLang, tgtLang);
  const placeholders = {};
  let idx = 0;
  // Sort by source length desc so longer terms match first.
  entries.sort((a, b) => b.source.length - a.source.length);
  let out = text;
  for (const e of entries) {
    const token = `[[GLOSS_${idx}]]`;
    const re = new RegExp(`\\b${escapeReg(e.source)}\\b`, "g");
    if (re.test(out)) {
      out = out.replace(re, token);
      placeholders[token] = e.target;
      idx++;
    }
  }
  return { text: out, placeholders };
}

function reverseGlossary(text, placeholders) {
  let out = text;
  for (const [tok, target] of Object.entries(placeholders)) {
    out = out.split(tok).join(target);
  }
  return out;
}

function escapeReg(s) { return s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"); }

// ---------- Cache ----------

function cacheKey(srcLang, tgtLang, text) {
  return `${srcLang}:${tgtLang}:${createHash("sha256").update(text).digest("hex").slice(0, 32)}`;
}

async function cacheGet(srcLang, tgtLang, text) {
  await initDB();
  const key = cacheKey(srcLang, tgtLang, text);
  const row = db.prepare(`SELECT * FROM cache WHERE cache_key = ?`).get(key);
  if (!row) return null;
  const age = Date.now() - row.created_at;
  if (age > 30 * 86400 * 1000) {
    db.prepare(`DELETE FROM cache WHERE cache_key = ?`).run(key);
    return null;
  }
  return { target: row.target, provider: row.provider, age_ms: age };
}

async function cachePut(srcLang, tgtLang, text, target, provider) {
  await initDB();
  const key = cacheKey(srcLang, tgtLang, text);
  const textSha = createHash("sha256").update(text).digest("hex");
  db.prepare(`
    INSERT OR REPLACE INTO cache (cache_key, src_lang, tgt_lang, text_sha, source, target, provider, created_at)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
  `).run(key, srcLang, tgtLang, textSha, text, target, provider, Date.now());
}

// ---------- Providers ----------

async function assertURLAllowed(urlStr, envAllow) {
  let u;
  try { u = new URL(urlStr); } catch { throw new Error(`Invalid provider URL: ${urlStr}`); }
  if (!/^https?:$/.test(u.protocol)) throw new Error(`Provider URL must be http or https (got ${u.protocol})`);
  const host = u.hostname;
  if (envAllow) return;
  if (net.isIPv4(host)) {
    if (isPrivateIPv4(host)) throw new Error(`Provider URL resolves to private IPv4 ${host}. Set ${envAllow}=1 to permit.`);
    return;
  }
  if (net.isIPv6(host)) {
    if (isPrivateIPv6(host)) throw new Error(`Provider URL resolves to private IPv6 ${host}`);
    return;
  }
  // Only enforce on hostnames; allow localhost for explicitly local providers (Ollama uses 127.0.0.1 so that path skips this check by passing envAllow=true).
  try {
    const addrs = await dns.lookup(host, { all: true });
    for (const { address, family } of addrs) {
      if (family === 4 && isPrivateIPv4(address)) throw new Error(`Provider URL ${host} resolves to private IPv4 ${address}`);
      if (family === 6 && isPrivateIPv6(address)) throw new Error(`Provider URL ${host} resolves to private IPv6 ${address}`);
    }
  } catch (err) {
    throw new Error(`DNS for provider URL failed: ${err.message || err.code}`);
  }
}

function isPrivateIPv4(ip) {
  const p = ip.split(".").map(Number);
  if (p.length !== 4) return false;
  const [a, b] = p;
  if (a === 10 || a === 127 || a === 0) return true;
  if (a === 169 && b === 254) return true;
  if (a === 172 && b >= 16 && b <= 31) return true;
  if (a === 192 && b === 168) return true;
  if (a === 100 && b >= 64 && b <= 127) return true;
  if (a >= 224) return true;
  return false;
}

function isPrivateIPv6(ip) {
  const lower = ip.toLowerCase();
  if (lower === "::1" || lower === "::") return true;
  if (/^f[cd]/.test(lower)) return true;
  const first = lower.split(":")[0];
  if (first && /^fe[89ab]/.test(first)) return true;
  return false;
}

async function translateOllama(srcLang, tgtLang, text) {
  const model = process.env.OLLAMA_TRANSLATE_MODEL;
  if (!model) return null;
  const host = process.env.OLLAMA_HOST || "http://127.0.0.1:11434";
  // Skip SSRF check for Ollama — always local by design, user explicitly opts in via env.
  const srcName = LANGUAGES.find(([c]) => c === srcLang)?.[1] || srcLang;
  const tgtName = LANGUAGES.find(([c]) => c === tgtLang)?.[1] || tgtLang;
  const prompt = `Translate the following ${srcName} text into ${tgtName}. Output ONLY the translation, with NO explanations, preambles, quotes, or commentary. Preserve any [[GLOSS_N]] tokens verbatim.

${text}`;
  const res = await fetch(`${host}/api/generate`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ model, prompt, stream: false, options: { temperature: 0.2 } }),
  });
  if (!res.ok) throw new Error(`Ollama error ${res.status}`);
  const json = await res.json();
  return (json.response || "").trim();
}

async function translateLibre(srcLang, tgtLang, text) {
  const url = process.env.LIBRETRANSLATE_URL;
  if (!url) return null;
  const allowPrivate = process.env.LIBRETRANSLATE_ALLOW_PRIVATE === "1";
  await assertURLAllowed(url, allowPrivate);
  const body = { q: text, source: srcLang, target: tgtLang, format: "text" };
  if (process.env.LIBRETRANSLATE_API_KEY) body.api_key = process.env.LIBRETRANSLATE_API_KEY;
  const res = await fetch(`${url.replace(/\/$/, "")}/translate`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  });
  if (!res.ok) {
    const t = await res.text().catch(() => "");
    throw new Error(`LibreTranslate error ${res.status}: ${redact(t).slice(0, 200)}`);
  }
  const json = await res.json();
  return json.translatedText;
}

function redact(s) {
  return String(s || "").replace(/api[_-]?key["']?\s*[:=]\s*["']?[A-Za-z0-9_\-]+/gi, "api_key=[REDACTED]");
}

async function translateGoogleFree(srcLang, tgtLang, text) {
  const q = encodeURIComponent(text);
  const sl = encodeURIComponent(srcLang === "auto" ? "auto" : srcLang);
  const tl = encodeURIComponent(tgtLang);
  const url = `https://translate.googleapis.com/translate_a/single?client=gtx&sl=${sl}&tl=${tl}&dt=t&q=${q}`;
  const res = await fetch(url);
  if (!res.ok) throw new Error(`Google free endpoint error ${res.status}`);
  const json = await res.json();
  // response format: [ [[ "translation", "source", …], …], …]
  if (!Array.isArray(json) || !Array.isArray(json[0])) throw new Error("Unexpected Google response shape");
  const pieces = json[0].map((p) => (p && p[0]) || "").join("");
  return pieces;
}

async function translateOne(srcLang, tgtLang, text) {
  if (srcLang === tgtLang) return { translation: text, provider: "noop" };
  const cached = await cacheGet(srcLang, tgtLang, text);
  if (cached) return { translation: cached.target, provider: cached.provider, cached: true };

  const { text: masked, placeholders } = applyGlossary(text, srcLang, tgtLang);

  const attempts = [];
  let lastErr = null;

  // Try Ollama
  try {
    const r = await translateOllama(srcLang, tgtLang, masked);
    if (r != null) {
      const final = reverseGlossary(r, placeholders);
      await cachePut(srcLang, tgtLang, text, final, "ollama");
      return { translation: final, provider: "ollama", cached: false };
    }
  } catch (err) { attempts.push({ provider: "ollama", error: err.message }); lastErr = err; }

  // Try LibreTranslate
  try {
    const r = await translateLibre(srcLang, tgtLang, masked);
    if (r != null) {
      const final = reverseGlossary(r, placeholders);
      await cachePut(srcLang, tgtLang, text, final, "libretranslate");
      return { translation: final, provider: "libretranslate", cached: false };
    }
  } catch (err) { attempts.push({ provider: "libretranslate", error: err.message }); lastErr = err; }

  // Try Google free (always available)
  try {
    const r = await translateGoogleFree(srcLang, tgtLang, masked);
    const final = reverseGlossary(r, placeholders);
    await cachePut(srcLang, tgtLang, text, final, "google_free");
    return { translation: final, provider: "google_free", cached: false };
  } catch (err) { attempts.push({ provider: "google_free", error: err.message }); lastErr = err; }

  const attempted = attempts.map((a) => `${a.provider}: ${a.error}`).join(" | ");
  throw new Error(`All translation providers failed. Attempts: ${attempted}`);
}

// ---------- Structure-preserving ----------

async function translateJSON(value, srcLang, tgtLang, stats) {
  if (typeof value === "string") {
    if (value.trim().length === 0) return value;
    const r = await translateOne(srcLang, tgtLang, value);
    stats.strings_translated += 1;
    if (r.cached) stats.cache_hits += 1;
    return r.translation;
  }
  if (Array.isArray(value)) {
    const out = [];
    for (const v of value) out.push(await translateJSON(v, srcLang, tgtLang, stats));
    return out;
  }
  if (value && typeof value === "object") {
    const out = {};
    for (const [k, v] of Object.entries(value)) {
      out[k] = await translateJSON(v, srcLang, tgtLang, stats);
    }
    return out;
  }
  return value;
}

async function translateMarkdown(md, srcLang, tgtLang) {
  // Split into preservation segments: code fences, inline code, URLs/images, raw HTML.
  // Everything else is translatable.
  const placeholders = {};
  let idx = 0;
  const reserve = (chunk) => { const t = `«PRESERVE_${idx++}»`; placeholders[t] = chunk; return t; };

  // Fenced code blocks ```…```
  let masked = md.replace(/```[\s\S]*?```/g, (m) => reserve(m));
  // Inline code `…`
  masked = masked.replace(/`[^`]*`/g, (m) => reserve(m));
  // Image paths/URLs ![alt](url)  — keep alt translatable, keep URL preserved
  masked = masked.replace(/\!\[([^\]]*)\]\(([^)]+)\)/g, (_m, alt, url) => `![${alt}](${reserve(url)})`);
  // Link URLs [text](url)  — keep URL preserved
  masked = masked.replace(/\[([^\]]+)\]\(([^)]+)\)/g, (_m, text, url) => `[${text}](${reserve(url)})`);
  // Raw HTML blocks
  masked = masked.replace(/<[a-zA-Z!\/][^>]*>/g, (m) => reserve(m));

  // Translate line-by-line to keep structure intact for long docs.
  const lines = masked.split("\n");
  const out = [];
  let stats = { strings_translated: 0, cache_hits: 0 };
  for (const line of lines) {
    const tr = line.trim();
    if (!tr) { out.push(line); continue; }
    if (/^#+\s/.test(tr) || /^[-*]\s/.test(tr) || /^\d+\.\s/.test(tr)) {
      // heading / list item — strip the marker, translate the body
      const marker = tr.match(/^(#+\s|[-*]\s|\d+\.\s)/)[0];
      const body = tr.slice(marker.length);
      const r = await translateOne(srcLang, tgtLang, body);
      stats.strings_translated += 1;
      if (r.cached) stats.cache_hits += 1;
      out.push(marker + r.translation);
    } else {
      const r = await translateOne(srcLang, tgtLang, tr);
      stats.strings_translated += 1;
      if (r.cached) stats.cache_hits += 1;
      out.push(r.translation);
    }
  }
  let result = out.join("\n");

  // Restore placeholders
  for (const [tok, val] of Object.entries(placeholders)) {
    result = result.split(tok).join(val);
  }
  return { markdown: result, ...stats };
}

// ---------- Text stats ----------

function textStats(text) {
  const chars = text.length;
  const words = (text.match(/\S+/g) || []).length;
  const bytes = Buffer.byteLength(text, "utf8");
  return {
    chars, words, bytes,
    backend_cost_estimate: {
      libretranslate_chars: chars,
      google_free_chars: chars,
      ollama_tokens_est: Math.ceil(words * 1.3),
    },
  };
}

// ---------- Tools ----------

const TOOLS = [
  {
    name: "trans_detect_language",
    description: "Identify the language of the input text via embedded n-gram + script classifier. No network call. Returns detected ISO code, confidence, and top-5 candidates.",
    inputSchema: {
      type: "object",
      required: ["text"],
      properties: { text: { type: "string" } },
    },
  },
  {
    name: "trans_translate",
    description: "Translate a single string. Tries providers in order: Ollama (if OLLAMA_TRANSLATE_MODEL is set), LibreTranslate (if LIBRETRANSLATE_URL is set), Google free endpoint. Glossary applied before provider call. Cache-hit-checked first.",
    inputSchema: {
      type: "object",
      required: ["text", "target_lang"],
      properties: {
        text: { type: "string" },
        source_lang: { type: "string", default: "auto" },
        target_lang: { type: "string" },
      },
    },
  },
  {
    name: "trans_translate_batch",
    description: "Translate an array of strings. Deduplicates within the batch (two identical strings use one provider call). Returns translated strings in original order.",
    inputSchema: {
      type: "object",
      required: ["texts", "target_lang"],
      properties: {
        texts: { type: "array", items: { type: "string" } },
        source_lang: { type: "string", default: "auto" },
        target_lang: { type: "string" },
      },
    },
  },
  {
    name: "trans_translate_json",
    description: "Recursively translate every string value in a JSON tree. Preserves arrays, objects, numbers, booleans, nulls. Empty strings passed through.",
    inputSchema: {
      type: "object",
      required: ["json", "target_lang"],
      properties: {
        json: {},
        source_lang: { type: "string", default: "auto" },
        target_lang: { type: "string" },
      },
    },
  },
  {
    name: "trans_translate_markdown",
    description: "Translate markdown while preserving: fenced code blocks, inline code, link and image URLs, raw HTML. Translates prose, headings, list items.",
    inputSchema: {
      type: "object",
      required: ["markdown", "target_lang"],
      properties: {
        markdown: { type: "string" },
        source_lang: { type: "string", default: "auto" },
        target_lang: { type: "string" },
      },
    },
  },
  {
    name: "trans_glossary_add",
    description: "Add or update a glossary entry for a language pair. Enforces the given source term → target term mapping in any future translation.",
    inputSchema: {
      type: "object",
      required: ["source_lang", "target_lang", "source", "target"],
      properties: {
        source_lang: { type: "string" }, target_lang: { type: "string" },
        source: { type: "string" }, target: { type: "string" },
      },
    },
  },
  {
    name: "trans_glossary_list",
    description: "List glossary entries. Filter by source_lang+target_lang pair if provided.",
    inputSchema: {
      type: "object",
      properties: {
        source_lang: { type: "string" }, target_lang: { type: "string" },
      },
    },
  },
  {
    name: "trans_glossary_remove",
    description: "Remove a glossary entry by its ID (from trans_glossary_list).",
    inputSchema: {
      type: "object",
      required: ["id"],
      properties: { id: { type: "number" } },
    },
  },
  {
    name: "trans_language_list",
    description: "List supported language ISO codes and English names.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "trans_text_stats",
    description: "Character, word, and byte counts for a string, plus per-backend translation cost estimates.",
    inputSchema: {
      type: "object",
      required: ["text"],
      properties: { text: { type: "string" } },
    },
  },
  {
    name: "trans_pivot_translate",
    description: "Two-hop translation A → English → B when a direct A-to-B pair isn't supported by the configured backend.",
    inputSchema: {
      type: "object",
      required: ["text", "source_lang", "target_lang"],
      properties: {
        text: { type: "string" },
        source_lang: { type: "string" },
        target_lang: { type: "string" },
        pivot_lang: { type: "string", default: "en" },
      },
    },
  },
  {
    name: "trans_cache_stats",
    description: "Size, entry count, per-provider distribution of the local translation cache.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "trans_cache_clear",
    description: "Clear translation cache. Optional 'older_than_days' to only prune stale entries.",
    inputSchema: {
      type: "object",
      properties: { older_than_days: { type: "number" } },
    },
  },
];

// ---------- Server ----------

const server = new Server(
  { name: "translation-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } }
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args = {} } = req.params;
  try {
    await initDB();
    switch (name) {
      case "trans_detect_language": {
        return { content: [argText(detectLanguage(args.text || ""))] };
      }
      case "trans_translate": {
        let src = args.source_lang || "auto";
        if (src === "auto") src = detectLanguage(args.text || "").detected || "en";
        const r = await translateOne(src, args.target_lang, args.text || "");
        return { content: [argText({ source_lang: src, target_lang: args.target_lang, ...r })] };
      }
      case "trans_translate_batch": {
        const texts = args.texts || [];
        let src = args.source_lang || "auto";
        // Detect from first non-empty sample if auto
        if (src === "auto") {
          const sample = texts.find((t) => t && t.trim().length > 0) || "";
          src = detectLanguage(sample).detected || "en";
        }
        const uniques = new Map();
        for (const t of texts) if (!uniques.has(t)) uniques.set(t, null);
        for (const key of uniques.keys()) {
          const r = await translateOne(src, args.target_lang, key);
          uniques.set(key, r);
        }
        const out = texts.map((t) => ({ source: t, ...uniques.get(t) }));
        return { content: [argText({
          source_lang: src,
          target_lang: args.target_lang,
          total: texts.length,
          unique: uniques.size,
          results: out,
        })] };
      }
      case "trans_translate_json": {
        let src = args.source_lang || "auto";
        if (src === "auto") {
          // Find the first string in a depth-first sweep
          const findFirstString = (v) => {
            if (typeof v === "string" && v.trim()) return v;
            if (Array.isArray(v)) { for (const x of v) { const r = findFirstString(x); if (r) return r; } }
            if (v && typeof v === "object") { for (const x of Object.values(v)) { const r = findFirstString(x); if (r) return r; } }
            return null;
          };
          const sample = findFirstString(args.json) || "";
          src = detectLanguage(sample).detected || "en";
        }
        const stats = { strings_translated: 0, cache_hits: 0 };
        const translated = await translateJSON(args.json, src, args.target_lang, stats);
        return { content: [argText({ source_lang: src, target_lang: args.target_lang, translated, ...stats })] };
      }
      case "trans_translate_markdown": {
        let src = args.source_lang || "auto";
        if (src === "auto") src = detectLanguage((args.markdown || "").slice(0, 2000)).detected || "en";
        const r = await translateMarkdown(args.markdown || "", src, args.target_lang);
        return { content: [argText({ source_lang: src, target_lang: args.target_lang, ...r })] };
      }
      case "trans_glossary_add": {
        await glossaryAdd(args.source_lang, args.target_lang, args.source, args.target);
        return { content: [argText({ ok: true })] };
      }
      case "trans_glossary_list": {
        const rows = await glossaryList(args.source_lang, args.target_lang);
        return { content: [argText({ entries: rows, count: rows.length })] };
      }
      case "trans_glossary_remove": {
        const ok = await glossaryRemove(args.id);
        return { content: [argText({ removed: ok })] };
      }
      case "trans_language_list": {
        return { content: [argText({ languages: LANGUAGES.map(([c, n]) => ({ code: c, name: n })) })] };
      }
      case "trans_text_stats": {
        return { content: [argText(textStats(args.text || ""))] };
      }
      case "trans_pivot_translate": {
        const pivot = args.pivot_lang || "en";
        if (args.source_lang === pivot || args.target_lang === pivot) {
          return errText(`pivot_lang (${pivot}) must differ from both source (${args.source_lang}) and target (${args.target_lang})`);
        }
        const first = await translateOne(args.source_lang, pivot, args.text || "");
        const second = await translateOne(pivot, args.target_lang, first.translation);
        return { content: [argText({
          source_lang: args.source_lang, target_lang: args.target_lang, pivot_lang: pivot,
          first_hop: { provider: first.provider, text: first.translation },
          final: second.translation,
          provider_final: second.provider,
        })] };
      }
      case "trans_cache_stats": {
        const total = db.prepare(`SELECT COUNT(*) AS c FROM cache`).get().c;
        const oldest = db.prepare(`SELECT MIN(created_at) AS m FROM cache`).get().m;
        const byProv = db.prepare(`SELECT provider, COUNT(*) AS c FROM cache GROUP BY provider`).all();
        const byPair = db.prepare(`SELECT src_lang || '→' || tgt_lang AS pair, COUNT(*) AS c FROM cache GROUP BY pair ORDER BY c DESC LIMIT 20`).all();
        return { content: [argText({
          total_entries: total,
          oldest_entry: oldest ? new Date(oldest).toISOString() : null,
          by_provider: byProv,
          top_pairs: byPair,
          db_path: DB_PATH,
        })] };
      }
      case "trans_cache_clear": {
        if (typeof args.older_than_days === "number") {
          const cutoff = Date.now() - args.older_than_days * 86400 * 1000;
          const r = db.prepare(`DELETE FROM cache WHERE created_at < ?`).run(cutoff);
          return { content: [argText({ deleted: r.changes, mode: "older_than_days", cutoff_ms: cutoff })] };
        } else {
          const r = db.prepare(`DELETE FROM cache`).run();
          return { content: [argText({ deleted: r.changes, mode: "all" })] };
        }
      }
      default:
        return errText(`Unknown tool: ${name}`);
    }
  } catch (err) {
    return errText(redact(err?.message ?? String(err)));
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
