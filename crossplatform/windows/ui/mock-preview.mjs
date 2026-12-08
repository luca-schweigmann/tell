#!/usr/bin/env node
// Dev/QA helper, not shipped in tell.exe.
// Serves ui/index.html with a realistic in-memory mock of the Tell Windows REST API.
//
//   node crossplatform/windows/ui/mock-preview.mjs [--port 4517]
//
// Scenarios (pick one by opening the page with ?mock=<name>, or GET /__mock?scenario=<name>):
//   default     everyday state: history, meetings, clips, words, sync on
//   onboarding  fresh install: 3-step onboarding (Mikrofon & Taste, Probediktat + erstes Wort, Bereit), empty Wörterbuch, sync off
//   recording   a meeting is running (live levels), one pending dictation
//   syncoff     everything filled, Geräte-Sync off
//   empty       no data at all (empty states)
//   offline     every /api call fails with 503

import { createServer } from "node:http";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { randomBytes } from "node:crypto";

const here = dirname(fileURLToPath(import.meta.url));
const portArg = process.argv.indexOf("--port");
const PORT = portArg > 0 ? Number(process.argv[portArg + 1]) : Number(process.env.PORT || 4517);
const TOKEN = randomBytes(12).toString("hex");

const MIN = 60_000, HOUR = 60 * MIN, DAY = 24 * HOUR;
const iso = ms => new Date(ms).toISOString();
const ago = ms => iso(Date.now() - ms);

const WORDS = ["anker", "birke", "kompass", "dunkel", "feder", "glanz", "hafen", "insel", "jaspis", "kiesel", "lavendel", "morgen"];

function qrSvg(seed) {
  // Deterministic QR-like pattern for preview only. The real backend renders a real QR code.
  const n = 29, cells = [];
  let x = seed >>> 0 || 7;
  const rnd = () => (x = (x * 1103515245 + 12345) >>> 0) / 2 ** 32;
  const finder = (cx, cy, r, c) => (r >= cy && r < cy + 7 && c >= cx && c < cx + 7);
  for (let r = 0; r < n; r++) for (let c = 0; c < n; c++) {
    let on;
    const f = [[0, 0], [n - 7, 0], [0, n - 7]].find(([fx, fy]) => finder(fx, fy, r, c));
    if (f) { const dr = r - f[1], dc = c - f[0]; on = dr === 0 || dr === 6 || dc === 0 || dc === 6 || (dr >= 2 && dr <= 4 && dc >= 2 && dc <= 4); }
    else if ([[0, 0], [n - 7, 0], [0, n - 7]].some(([fx, fy]) => r >= fy - 1 && r <= fy + 7 && c >= fx - 1 && c <= fx + 7)) on = false;
    else if (r === 6) on = c % 2 === 0; else if (c === 6) on = r % 2 === 0;
    else on = rnd() > 0.52;
    if (on) cells.push(`M${c} ${r}h1v1h-1z`);
  }
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${n} ${n}" shape-rendering="crispEdges"><rect width="${n}" height="${n}" fill="#fff"/><path fill="#000" d="${cells.join("")}"/></svg>`;
}

function clipImage(id, hue) {
  // Simple fake screenshot (window chrome + text lines) as SVG.
  const lines = Array.from({ length: 7 }, (_, i) => `<rect x="${60 + (i % 3) * 8}" y="${92 + i * 26}" width="${260 + ((i * 97) % 220)}" height="10" rx="5" fill="#3a3d48"/>`).join("");
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 800 500"><rect width="800" height="500" fill="#14161c"/><rect x="24" y="24" width="752" height="452" rx="12" fill="#1f222b"/><rect x="24" y="24" width="752" height="40" rx="12" fill="#2a2d37"/><circle cx="50" cy="44" r="6" fill="#4a4d58"/><circle cx="70" cy="44" r="6" fill="#4a4d58"/><circle cx="90" cy="44" r="6" fill="#4a4d58"/>${lines}<rect x="520" y="96" width="220" height="150" rx="10" fill="hsl(${hue} 42% 46%)" opacity=".8"/><rect x="520" y="262" width="220" height="80" rx="10" fill="#2a2d37"/></svg>`;
}

function baseState() {
  const now = Date.now();
  return {
    offline: false,
    status: { ok: true, version: "0.2.0", mode: "installed", engineReady: true, recording: false, busy: false, pending: 0, hotkey: "rightalt", mic: "mic-usb", autostart: true, syncEnabled: true, meetingActive: false, update: { state: "uptodate", version: "0.2.0" } },
    config: { hotkey: "rightalt", mic: "mic-usb", avoidBluetooth: true, style: "auto", preRollMs: 300, autostart: true, onboardingDone: true },
    mics: [
      { id: "mic-usb", name: "Shure MV7 (USB)", bluetooth: false, isDefault: false },
      { id: "mic-int", name: "Mikrofonarray (Realtek Audio)", bluetooth: false, isDefault: true },
      { id: "mic-bt", name: "Sony WH-1000XM5", bluetooth: true, isDefault: false },
    ],
    history: [
      { id: "h1", timestamp: iso(now - 4 * MIN), text: "Kurzes Update zum Release: Der Windows-Build ist durch, ich teste heute Nachmittag noch die Portable-Fassung auf dem POINT-Rechner.", rawText: "kurzes update zum release der windows build ist durch ich teste heute nachmittag noch die portable fassung auf dem point rechner", durationSec: 9.4, status: "done" },
      { id: "h2", timestamp: iso(now - 38 * MIN), text: "Hallo Frau Müller, danke für die schnelle Rückmeldung. Passt Donnerstag um 14 Uhr für einen kurzen Call?", rawText: "hallo frau müller danke für die schnelle rückmeldung passt donnerstag um vierzehn uhr für einen kurzen call", durationSec: 6.1, status: "done" },
      { id: "h3", timestamp: iso(now - 2 * HOUR), text: "Bitte die Größenangaben in der Übersicht prüfen, bei Schuhen fehlen die Halbgrößen.", rawText: "bitte die größenangaben in der übersicht prüfen bei schuhen fehlen die halbgrößen", durationSec: 4.8, status: "done" },
      { id: "h4", timestamp: iso(now - 3 * HOUR), text: "Notiz für morgen: Rechnung an Kunde schicken, Angebot für den Workshop nachfassen und das Onboarding-Video schneiden.", rawText: "notiz für morgen rechnung an kunde schicken angebot für den workshop nachfassen und das onboarding video schneiden", durationSec: 8.2, status: "done" },
      { id: "h5", timestamp: iso(now - DAY - 2 * HOUR), text: "Können wir die Synchronisierung so bauen, dass der Mac und das iPhone auch ohne Server im selben WLAN abgleichen? Das wäre für unterwegs deutlich robuster, und das Relay bleibt nur der Rückfall.", rawText: "", durationSec: 14.9, status: "done" },
      { id: "h6", timestamp: iso(now - DAY - 5 * HOUR), text: "Grüße aus Köln, bis nächste Woche!", rawText: "grüße aus köln bis nächste woche", durationSec: 2.3, status: "done" },
      { id: "h7", timestamp: iso(now - 3 * DAY), text: "Die Übergabe an das Team klappt, sobald die Doku für den Release steht. Ich schreibe sie heute Abend fertig.", rawText: "", durationSec: 7.7, status: "done" },
    ],
    meetings: [
      { id: "m1", title: "Wochenplanung Produkt", startedAt: ago(DAY + 3 * HOUR), durationSec: 2460, privacy: "standard", segmentCount: 38, summary: "Release 0.2.0 für Windows geht Freitag raus. Lina übernimmt die Doku, Luca testet die Portable-Fassung.\n\nOffen: Preis für das Team-Paket." },
      { id: "m2", title: "Kundencall Sportverein", startedAt: ago(2 * DAY + 5 * HOUR), durationSec: 1320, privacy: "local", segmentCount: 21, summary: "" },
      { id: "m3", title: "", startedAt: ago(5 * DAY), durationSec: 540, privacy: "standard", segmentCount: 9, summary: "" },
    ],
    meetingDetail: {
      m1: {
        segments: [
          { ts: 4, speaker: "you", text: "Okay, dann fangen wir an. Wo stehen wir beim Windows-Release?" },
          { ts: 11, speaker: "them", text: "Der Build ist grün, der Installer läuft ohne Adminrechte. Die Portable-Fassung fehlt noch im Test." },
          { ts: 26, speaker: "you", text: "Die teste ich heute auf dem POINT-Rechner, der ist gesperrt, das ist der echte Fall." },
          { ts: 41, speaker: "them", text: "Gut. Und die Doku? Die müsste bis Donnerstag stehen." },
          { ts: 50, speaker: "you", text: "Übernimmt Lina, sie hat die Mac-Doku auch geschrieben." },
          { ts: 72, speaker: "them", text: "Dann bleibt der Preis für das Team-Paket. Da sind wir uns noch nicht einig." },
        ],
        markers: [{ ts: 55, text: "Beschluss: Release Freitag" }],
      },
      m2: {
        segments: [
          { ts: 3, speaker: "them", text: "Hallo, schön, dass es geklappt hat. Wir wollen die Trainingspläne digital verteilen." },
          { ts: 14, speaker: "you", text: "Gerne. Wie viele Mannschaften sind das insgesamt?" },
          { ts: 20, speaker: "them", text: "Zwölf, dazu die Jugendabteilung." },
        ],
        markers: [],
      },
      m3: { segments: [{ ts: 2, speaker: "you", text: "Kurzer Test, ob der Systemton mitkommt." }], markers: [] },
    },
    active: null,
    clips: [
      { id: "c1", timestamp: ago(25 * MIN), note: "Abstand im Header ist auf Windows größer als auf dem Mac", markdown: "![Clip](clip-c1.png)\n\nAbstand im Header …", hue: 12 },
      { id: "c2", timestamp: ago(3 * HOUR), note: "Fehlermeldung beim Export, tritt nur mit Umlauten im Dateinamen auf", markdown: "", hue: 210 },
      { id: "c3", timestamp: ago(DAY + HOUR), note: "", markdown: "", hue: 150 },
    ],
    glossary: [
      { term: "GraphQL", aliases: ["graph ql", "graf kuel"] },
      { term: "Velopack", aliases: ["velo pack"] },
      { term: "POINT", aliases: ["point sports", "Point"] },
      { term: "Parakeet", aliases: [] },
      { term: "Müller-Lüdenscheidt", aliases: ["müller lüdenscheid"] },
    ],
    snippets: [
      { trigger: "meine Adresse", text: "Musterstraße 12, 50667 Köln" },
      { trigger: "Kalender-Link", text: "https://cal.example.com/luca/30min" },
      { trigger: "Signatur", text: "Viele Grüße\nLuca" },
    ],
    sync: { ok: true, enabled: true, phase: "idle", relayUrl: "https://relay.usetell.app", lastSync: ago(2 * MIN), lastSummary: "5 Wörter, 3 Snippets, 2 Meetings", pairingUri: "tell-sync://pair?k=Qm9va2VkLWtleS1mb3ItcHJldmlldw&r=relay.usetell.app", qrSvg: qrSvg(42), words: WORDS },
    feedback: [],
    glossaryPosts: [],
  };
}

let S = baseState();
function scenario(name) {
  S = baseState();
  if (name === "onboarding") { S.config.onboardingDone = false; S.status.engineReady = false; setTimeout(() => (S.status.engineReady = true), 6000); S.sync = { ok: true, enabled: false, phase: "off", relayUrl: "https://relay.usetell.app", lastSync: null, lastSummary: null, pairingUri: null, qrSvg: null, words: null }; S.status.syncEnabled = false; S.glossary = []; }
  if (name === "recording") { startMeeting({ privacy: "standard", title: "Abstimmung Release 0.2.0" }); S.active.startedAt = ago(4 * MIN + 12_000); S.status.pending = 2; S.history.unshift({ id: "hp", timestamp: ago(MIN), text: "", rawText: "", durationSec: 12, status: "pending" }); }
  if (name === "syncoff") { S.sync = { ok: true, enabled: false, phase: "off", relayUrl: "https://relay.usetell.app", lastSync: null, lastSummary: null, pairingUri: null, qrSvg: null, words: null }; S.status.syncEnabled = false; }
  if (name === "empty") { S.history = []; S.meetings = []; S.clips = []; S.glossary = []; S.snippets = []; }
  if (name === "offline") S.offline = true;
  if (name === "update") S.status.update = { state: "ready", version: "0.2.1" };
}

function startMeeting({ privacy = "standard", title } = {}) {
  S.active = { id: "live-" + Date.now().toString(36), startedAt: iso(Date.now()), privacy, title: title || "", micLevel: 0, sysLevel: 0, segments: [] };
  S.status.meetingActive = true;
}
const LIVE_LINES = [
  ["you", "Gut, dann gehen wir die offenen Punkte durch."],
  ["them", "Beim Installer gab es noch die Frage mit dem Autostart."],
  ["you", "Der ist jetzt pro Benutzer, ohne Adminrechte."],
  ["them", "Perfekt, dann kann das so raus."],
];

// Simulated live signals
let t0 = Date.now();
function level(phase, speed = 1) {
  const t = (Date.now() - t0) / 1000 * speed;
  const env = 0.18 + 0.82 * Math.max(0, Math.sin(t * 0.9 + phase)) ** 0.6;
  return Math.min(1, env * (0.45 + 0.5 * Math.abs(Math.sin(t * 7.1 + phase * 3)) * Math.abs(Math.sin(t * 3.3 + phase))));
}
setInterval(() => {
  if (!S.active) return;
  S.active.micLevel = level(0, 1);
  S.active.sysLevel = level(2.1, 0.8) * 0.8;
  const el = (Date.now() - Date.parse(S.active.startedAt)) / 1000;
  const n = Math.min(LIVE_LINES.length, Math.floor(el / 3));
  if (S.active.segments.length < n) { const [speaker, text] = LIVE_LINES[S.active.segments.length]; S.active.segments.push({ ts: Math.round(el), speaker, text }); }
}, 100);

const json = (res, code, body) => { res.writeHead(code, { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" }); res.end(JSON.stringify(body)); };
const readBody = req => new Promise(r => { let b = ""; req.on("data", c => (b += c)); req.on("end", () => { try { r(b ? JSON.parse(b) : {}); } catch { r({}); } }); });
const delay = ms => new Promise(r => setTimeout(r, ms));

function clipOut(c) { const { hue, ...rest } = c; return { ...rest, imageUrl: `/mock-img/${c.id}.svg` }; }

async function handleApi(req, res, url) {
  if (req.headers["x-tell-token"] !== TOKEN) return json(res, 401, { ok: false, error: "Nicht erlaubt." });
  if (S.offline) return json(res, 503, { ok: false, error: "Tell antwortet gerade nicht." });
  const p = url.pathname, m = req.method;
  const body = m === "POST" || m === "DELETE" ? await readBody(req) : {};
  let mm;

  if (p === "/api/status" && m === "GET") return json(res, 200, { ...S.status, onboardingDone: S.config.onboardingDone, pending: S.status.pending, syncEnabled: S.sync.enabled, meetingActive: !!S.active });
  if (p === "/api/history" && m === "GET") {
    const q = (url.searchParams.get("q") || "").toLowerCase();
    return json(res, 200, { ok: true, items: S.history.filter(h => !q || h.text.toLowerCase().includes(q)) });
  }
  if (p === "/api/history/recover" && m === "POST") {
    await delay(700);
    const n = S.status.pending; S.status.pending = 0;
    S.history = S.history.map(h => h.status === "pending" ? { ...h, status: "done", text: "Nachgeholt: Die Aufnahme von vorhin ist jetzt als Text da.", rawText: "nachgeholt die aufnahme von vorhin ist jetzt als text da" } : h);
    return json(res, 200, { ok: true, recovered: n });
  }
  if ((mm = p.match(/^\/api\/history\/([^/]+)\/copy$/)) && m === "POST") return json(res, S.history.some(h => h.id === mm[1]) ? 200 : 404, { ok: S.history.some(h => h.id === mm[1]) });
  if ((mm = p.match(/^\/api\/history\/([^/]+)$/)) && m === "DELETE") { S.history = S.history.filter(h => h.id !== decodeURIComponent(mm[1])); return json(res, 200, { ok: true }); }

  if (p === "/api/meetings" && m === "GET") return json(res, 200, { ok: true, active: S.active, items: S.meetings });
  if (p === "/api/meetings/start" && m === "POST") { if (S.active) return json(res, 409, { ok: false, error: "Es läuft schon ein Meeting." }); await delay(250); startMeeting(body); return json(res, 200, { ok: true, active: S.active }); }
  if (p === "/api/meetings/stop" && m === "POST") {
    if (!S.active) return json(res, 409, { ok: false, error: "Kein Meeting aktiv." });
    await delay(400);
    const a = S.active, durationSec = Math.round((Date.now() - Date.parse(a.startedAt)) / 1000);
    const id = "m" + Date.now().toString(36);
    S.meetings.unshift({ id, title: a.title || "Ohne Titel", startedAt: a.startedAt, durationSec, privacy: a.privacy, segmentCount: a.segments.length, summary: "" });
    S.meetingDetail[id] = { segments: a.segments, markers: a.markers || [] };
    S.active = null; S.status.meetingActive = false;
    return json(res, 200, { ok: true, meeting: { id } });
  }
  if ((mm = p.match(/^\/api\/meetings\/([^/]+)\/marker$/)) && m === "POST") {
    if (!S.active || S.active.id !== decodeURIComponent(mm[1])) return json(res, 404, { ok: false, error: "Meeting nicht aktiv." });
    (S.active.markers ||= []).push({ ts: Math.round((Date.now() - Date.parse(S.active.startedAt)) / 1000), text: body.text || "Marker" });
    return json(res, 200, { ok: true });
  }
  if ((mm = p.match(/^\/api\/meetings\/([^/]+)\/privacy$/)) && m === "POST") {
    const x = S.meetings.find(x => x.id === decodeURIComponent(mm[1])); if (!x) return json(res, 404, { ok: false, error: "Meeting nicht gefunden." });
    x.privacy = body.privacy === "local" ? "local" : "standard"; return json(res, 200, { ok: true });
  }
  if ((mm = p.match(/^\/api\/meetings\/([^/]+)$/))) {
    const id = decodeURIComponent(mm[1]); const x = S.meetings.find(x => x.id === id);
    if (m === "DELETE") { S.meetings = S.meetings.filter(x => x.id !== id); return json(res, 200, { ok: true }); }
    if (!x) return json(res, 404, { ok: false, error: "Meeting nicht gefunden." });
    const d = S.meetingDetail[id] || { segments: [], markers: [] };
    return json(res, 200, { ok: true, meeting: { ...x, segments: d.segments, markers: d.markers } });
  }

  if (p === "/api/clips" && m === "GET") return json(res, 200, { ok: true, items: S.clips.map(clipOut) });
  if (p === "/api/clips/capture" && m === "POST") {
    await delay(600);
    const c = { id: "c" + Date.now().toString(36), timestamp: iso(Date.now()), note: body.note || "", markdown: "", hue: Math.floor(Math.random() * 360) };
    S.clips.unshift(c); return json(res, 200, { ok: true, item: clipOut(c) });
  }
  if ((mm = p.match(/^\/api\/clips\/([^/]+)\/copy$/)) && m === "POST") return json(res, 200, { ok: true });
  if ((mm = p.match(/^\/api\/clips\/([^/]+)$/)) && m === "DELETE") { S.clips = S.clips.filter(c => c.id !== decodeURIComponent(mm[1])); return json(res, 200, { ok: true }); }

  if (p === "/api/glossary") {
    if (m === "GET") return json(res, 200, { ok: true, terms: S.glossary });
    if (m === "POST") {
      if (!String(body.term || "").trim()) return json(res, 400, { ok: false, error: "Begriff fehlt." });
      if (body.aliases != null && !(Array.isArray(body.aliases) && body.aliases.every(a => typeof a === "string"))) return json(res, 400, { ok: false, error: "Schreibweisen müssen eine Liste sein." });
      await delay(220); S.glossaryPosts.push(body);
      S.glossary = S.glossary.filter(t => t.term.toLowerCase() !== body.term.toLowerCase()); S.glossary.push({ term: body.term, aliases: body.aliases || [] }); return json(res, 200, { ok: true }); }
    if (m === "DELETE") { S.glossary = S.glossary.filter(t => t.term !== body.term); return json(res, 200, { ok: true }); }
  }
  if (p === "/api/snippets") {
    if (m === "GET") return json(res, 200, { ok: true, items: S.snippets });
    if (m === "POST") { S.snippets = S.snippets.filter(s => s.trigger !== body.trigger); S.snippets.push({ trigger: body.trigger, text: body.text }); return json(res, 200, { ok: true }); }
    if (m === "DELETE") { S.snippets = S.snippets.filter(s => s.trigger !== body.trigger); return json(res, 200, { ok: true }); }
  }

  if (p === "/api/sync" && m === "GET") return json(res, 200, S.sync);
  if (p === "/api/sync/create" && m === "POST") { await delay(500); S.sync = { ...baseState().sync, lastSync: iso(Date.now()), lastSummary: "Erster Abgleich fertig" }; S.status.syncEnabled = true; return json(res, 200, { ok: true }); }
  if (p === "/api/sync/pair" && m === "POST") {
    await delay(600);
    const v = String(body.input || "").trim();
    if (!/^tell-sync:\/\//.test(v) && v.split(/\s+/).length !== 12) return json(res, 400, { ok: false, error: "Der Kopplungs-Link ist ungültig." });
    S.sync = { ...baseState().sync, lastSync: iso(Date.now()), lastSummary: "Gekoppelt, alles abgeglichen" }; S.status.syncEnabled = true; return json(res, 200, { ok: true });
  }
  if (p === "/api/sync/now" && m === "POST") { S.sync.phase = "syncing"; await delay(900); S.sync.phase = "idle"; S.sync.lastSync = iso(Date.now()); return json(res, 200, { ok: true }); }
  if (p === "/api/sync/disable" && m === "POST") { S.sync = { ok: true, enabled: false, phase: "off", relayUrl: S.sync.relayUrl, lastSync: null, lastSummary: null, pairingUri: null, qrSvg: null, words: null }; S.status.syncEnabled = false; return json(res, 200, { ok: true }); }

  if (p === "/api/config") {
    if (m === "GET") return json(res, 200, { ok: true, ...S.config });
    if (m === "POST") { for (const k of ["hotkey", "mic", "avoidBluetooth", "style", "preRollMs", "autostart", "onboardingDone"]) if (k in body) S.config[k] = body[k]; S.status.hotkey = S.config.hotkey; S.status.mic = S.config.mic; S.status.autostart = S.config.autostart; return json(res, 200, { ok: true }); }
  }
  if (p === "/api/mics" && m === "GET") return json(res, 200, { ok: true, mics: S.mics });
  if (p === "/api/mic-level" && m === "GET") return json(res, 200, { ok: true, level: level(0.4, 1.4) });
  if (p === "/api/update/check" && m === "POST") { await delay(900); return json(res, 200, { ok: true, state: S.status.update.state, version: S.status.update.version }); }
  if (p === "/api/feedback" && m === "POST") {
    await delay(600);
    if (!["bug", "idea"].includes(body.kind) || !body.title || !body.body) return json(res, 400, { ok: false, error: "Titel oder Beschreibung sind noch zu kurz." });
    S.feedback.push(body); return json(res, 200, { ok: true });
  }
  return json(res, 404, { ok: false, error: "Unbekannter Endpunkt." });
}

// Simulated dictation: hold the hotkey 2 s in /__mock/dictate to exercise the onboarding keycap.
async function simulateDictation() {
  S.status.recording = true; await delay(1800); S.status.recording = false; S.status.busy = true; await delay(500); S.status.busy = false;
  S.history.unshift({ id: "h" + Date.now().toString(36), timestamp: iso(Date.now()), text: S.glossaryPosts.length ? `Hallo, ich bin ${S.glossaryPosts.at(-1).term}.` : "Das ist mein erstes Diktat mit Tell.", rawText: S.glossaryPosts.length ? `hallo ich bin ${(S.glossaryPosts.at(-1).aliases?.[0] || S.glossaryPosts.at(-1).term).toLowerCase()}` : "das ist mein erstes diktat mit tell", durationSec: 1.8, status: "done" });
}

const server = createServer(async (req, res) => {
  const url = new URL(req.url, `http://${req.headers.host}`);
  try {
    if (url.pathname.startsWith("/api/")) return await handleApi(req, res, url);
    if (url.pathname === "/__mock") { scenario(url.searchParams.get("scenario") || "default"); return json(res, 200, { ok: true }); }
    if (url.pathname === "/__mock/dictate") { simulateDictation(); return json(res, 200, { ok: true }); }
    if (url.pathname === "/__mock/feedback") return json(res, 200, S.feedback);
    if (url.pathname === "/__mock/glossary") return json(res, 200, { posts: S.glossaryPosts, terms: S.glossary });
    if ((url.pathname.match(/^\/mock-img\/([^/]+)\.svg$/))) {
      const id = url.pathname.split("/").pop().replace(".svg", ""); const c = S.clips.find(c => c.id === id);
      res.writeHead(c ? 200 : 404, { "Content-Type": "image/svg+xml" }); return res.end(c ? clipImage(id, c.hue) : "");
    }
    if (url.pathname === "/" || url.pathname === "/index.html") {
      if (url.searchParams.has("mock")) scenario(url.searchParams.get("mock"));
      const html = readFileSync(join(here, "index.html"), "utf8").replace("__TELL_TOKEN__", TOKEN);
      res.writeHead(200, { "Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store", "Content-Security-Policy": "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src 'self' data:; connect-src 'self'" });
      return res.end(html);
    }
    res.writeHead(404); res.end();
  } catch (e) { json(res, 500, { ok: false, error: String(e) }); }
});
server.listen(PORT, "127.0.0.1", () => console.log(`Tell UI mock: http://127.0.0.1:${PORT}/?mock=default  (scenarios: default, onboarding, recording, syncoff, empty, offline, update)`));
