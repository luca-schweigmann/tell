#!/usr/bin/env node
// Browser E2E: Videos and App-Shots in the Tell window.
// It drives the assembled UI (ui/template.html + modules) in a real headless Chrome against ui/mock-preview.mjs, with real mouse and
// keyboard input over the DevTools protocol. It needs Node 22+ (global WebSocket) and Chrome.
//
//   node crossplatform/windows/tests/ui_appshot_videos_e2e.mjs        (CHROME=/path/to/chrome to override)
//
// Paths:
//   1. The Videos gallery shows only videos. App-Shot photos sit in their own „App-Shots“ section.
//   2. Deleting asks first, on the card and in the detail view: „Abbrechen“ (or Esc) keeps the item, „Löschen“ removes it.
//   3. Trim and export: move start and end with the keyboard, save the trim, export the trim or the whole video.
//   4. Settings: Video-Taste and its mode are saved through /api/clips/settings.
//   5. Recording bar: when the status query keeps failing, the bar says so instead of freezing on „Aufnahme läuft“, and recovers.
//   6. Discarding an interrupted recording removes only that: if it was rescued during the question, the video appears, without an error.
//   7. Settings that do not load never turn the stored default „Nur auf diesem Gerät“ into „Standard“.
//   8. No technical words („Clip“, „Video-Worker“, „Upload-Token“, raw „HTTP …“) in ui/videos.js, ui/settings/capture.js
//      or in the rendered pages.
//
// The mock knows no trim, export or settings routes. This test answers them itself over CDP Fetch with the shapes
// of the Windows backend (src/extensions/clips.rs), and records every request body it saw.
import { spawn } from "node:child_process";
import { mkdtempSync, rmSync, existsSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const CHROME = process.env.CHROME || ["google-chrome", "chromium", "chromium-browser"].find(c => ["/usr/bin", "/usr/local/bin"].some(d => existsSync(join(d, c)))) || "google-chrome";
const procs = [];
const profile = mkdtempSync(join(tmpdir(), "tell-e2e-"));
// Jeder Kindprozess läuft in eigener Prozessgruppe: beim Aufräumen fällt die ganze Gruppe (Chrome startet Helfer).
const killTree = p => {
  if (p.exitCode !== null || p.signalCode !== null) return;
  try { if (process.platform !== "win32") process.kill(-p.pid, "SIGKILL"); else p.kill("SIGKILL"); } catch { try { p.kill("SIGKILL"); } catch {} }
};
let cleaned = false;
const cleanup = () => {
  if (cleaned) return;
  cleaned = true;
  for (const p of procs) killTree(p);
  try { rmSync(profile, { recursive: true, force: true, maxRetries: 5 }); } catch {}
};
process.on("exit", cleanup);
for (const [signal, code] of [["SIGINT", 130], ["SIGTERM", 143]]) process.on(signal, () => { cleanup(); process.exit(code); });

function launch(cmd, args, pattern, ms = 20000) {
  return new Promise((resolve, reject) => {
    const p = spawn(cmd, args, { stdio: ["ignore", "pipe", "pipe"], detached: process.platform !== "win32" });
    procs.push(p);
    let out = "";
    const timer = setTimeout(() => reject(new Error(`${cmd} meldet sich nicht binnen ${ms} ms: ${out.slice(-500)}`)), ms);
    const on = d => { out += d; const m = out.match(pattern); if (m) { clearTimeout(timer); resolve(m[1]); } };
    p.stdout.on("data", on); p.stderr.on("data", on);
    p.on("error", e => { clearTimeout(timer); reject(e); });
    p.on("exit", code => { clearTimeout(timer); reject(new Error(`${cmd} exited ${code}: ${out.slice(-500)}`)); });
  });
}
const failStart = msg => { console.log(`FAIL Start\n     ${msg}`); cleanup(); process.exit(1); };

const base = await launch(process.execPath, [join(here, "../ui/mock-preview.mjs"), "--port", "0"], /(http:\/\/127\.0\.0\.1:\d+)\//).catch(e => failStart(e.message));
const browserWs = await launch(CHROME, ["--headless=new", "--remote-debugging-port=0", `--user-data-dir=${profile}`, "--no-first-run", "--no-default-browser-check", "--window-size=1280,860", "about:blank"], /(ws:\/\/\S+)/).catch(e => failStart(e.message));
const devtools = new URL(browserWs).host;
const target = (await (await fetch(`http://${devtools}/json/list`)).json()).find(t => t.type === "page");

const ws = new WebSocket(target.webSocketDebuggerUrl);
await new Promise((r, j) => { ws.onopen = r; ws.onerror = j; });
let seq = 0;
const waiting = new Map();
ws.onmessage = e => {
  const m = JSON.parse(e.data);
  if (m.method === "Fetch.requestPaused") { answer(m.params).catch(err => console.log(`     Abfangen scheiterte: ${err.message}`)); return; }
  if (waiting.has(m.id)) { waiting.get(m.id)(m); waiting.delete(m.id); }
};
const cdp = (method, params = {}) => new Promise((resolve, reject) => {
  const id = ++seq;
  waiting.set(id, m => m.error ? reject(new Error(`${method}: ${m.error.message}`)) : resolve(m.result));
  ws.send(JSON.stringify({ id, method, params }));
});
const js = async expr => {
  const r = await cdp("Runtime.evaluate", { expression: expr, awaitPromise: true, returnByValue: true });
  if (r.exceptionDetails) throw new Error(`${expr}: ${r.exceptionDetails.exception?.description || r.exceptionDetails.text}`);
  return r.result.value;
};
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function until(expr, what, ms = 8000) {
  const end = Date.now() + ms;
  for (;;) {
    if (await js(expr)) return;
    if (Date.now() > end) throw new Error(`Timeout nach ${ms} ms: ${what}`);
    await sleep(100);
  }
}
const mock = path => fetch(base + path).then(r => r.json());
// Die API des Mocks braucht den Schlüssel, den die Seite im <meta name="tell-token"> trägt
const apiToken = (await (await fetch(`${base}/`)).text()).match(/name="tell-token" content="([^"]+)"/)?.[1];
if (!apiToken) failStart("Seite trägt keinen tell-token");
const api = path => fetch(base + path, { headers: { "X-Tell-Token": apiToken } }).then(r => r.json());
async function key(k, code, vk, modifiers = 0) {
  for (const type of ["rawKeyDown", "keyUp"]) await cdp("Input.dispatchKeyEvent", { type, key: k, code, windowsVirtualKeyCode: vk, modifiers });
}
async function clickSelector(sel) {
  const box = await js(`(() => { const n = document.querySelector(${JSON.stringify(sel)}); n?.scrollIntoView({ block: "center" }); const r = n?.getBoundingClientRect(); return r && r.width ? [r.left + r.width / 2, r.top + r.height / 2] : null; })()`);
  if (!box) throw new Error(`nicht sichtbar: ${sel}`);
  if (process.env.E2E_DEBUG) console.log("     klick", sel, box);
  await cdp("Input.dispatchMouseEvent", { type: "mouseMoved", x: box[0], y: box[1] });
  for (const type of ["mousePressed", "mouseReleased"]) await cdp("Input.dispatchMouseEvent", { type, x: box[0], y: box[1], button: "left", clickCount: 1 });
}
// Knopf nach sichtbarem Text klicken (innerhalb von `scope`)
async function clickText(scope, text) {
  const id = `e2e-${++seq}`;
  const ok = await js(`(() => { const b = [...document.querySelectorAll(${JSON.stringify(scope + " button")})].find(b => b.textContent.trim() === ${JSON.stringify(text)} && b.getClientRects().length); if (!b) return false; b.dataset.e2e = ${JSON.stringify(id)}; b.scrollIntoView({ block: "center" }); return true; })()`);
  if (!ok) throw new Error(`Knopf „${text}“ fehlt in ${scope}`);
  await clickSelector(`[data-e2e="${id}"]`);
}
async function open(hash) {
  await cdp("Page.navigate", { url: `${base}/${hash}` });
  await until(`document.readyState === "complete" && !!document.querySelector("#sideState")?.textContent`, "Seite geladen");
}
const dialogTitle = `document.querySelector("dialog[open] h2")?.textContent`;
const toastText = `(document.querySelector("#toast")?.textContent || "")`;

/* ---------- Backend-Routen, die der Mock nicht kennt (Format wie src/extensions/clips.rs) ---------- */
const LOCKED = ["keepassxc.exe", "1password.exe", "bitwarden.exe", "credentialuibroker.exe", "consent.exe", "logonui.exe"];
let seen, settings, trims, recStatus, configDown;
function resetBackend() {
  configDown = false;
  recStatus = "ok"; // "500": Server meldet Fehler, "weg": keine Verbindung
  seen = { trim: [], export: [], settings: [] };
  settings = { excluded: [], videoKey: "", videoMode: "screen", deliverToAgent: true, t3Thread: "" };
  trims = {};
}
resetBackend();
async function answer({ requestId, request }) {
  if (process.env.E2E_DEBUG) console.log("     abgefangen", request.method, request.url, request.postData || "");
  if (request.url.includes("/api/clips/record/status") && recStatus !== "500") {
    await cdp(recStatus === "ok" ? "Fetch.continueRequest" : "Fetch.failRequest", recStatus === "ok" ? { requestId } : { requestId, errorReason: "ConnectionRefused" });
    return;
  }
  if (new URL(request.url).pathname === "/api/config") {
    await cdp(configDown ? "Fetch.failRequest" : "Fetch.continueRequest", { requestId, ...(configDown && { errorReason: "ConnectionRefused" }) });
    return;
  }
  const url = new URL(request.url), body = request.postData ? JSON.parse(request.postData) : {};
  let status = 200, out;
  let mm;
  if (url.pathname === "/api/clips/record/status") { status = 500; out = { ok: false, error: "Status nicht lesbar" }; }
  else if (url.pathname === "/api/clips/settings") {
    if (request.method === "POST") {
      seen.settings.push(body);
      const s = { ...settings };
      if (Array.isArray(body.excluded)) s.excluded = body.excluded.map(x => /\.exe$/i.test(x) ? x.toLowerCase() : `${x.toLowerCase()}.exe`);
      if (typeof body.videoKey === "string") s.videoKey = body.videoKey;
      if (typeof body.videoMode === "string") {
        if (!["screen", "window", "region"].includes(body.videoMode)) { status = 400; out = { ok: false, error: "Diese Aufnahmeart kennt Tell nicht." }; }
        else s.videoMode = body.videoMode;
      }
      if (typeof body.deliverToAgent === "boolean") s.deliverToAgent = body.deliverToAgent;
      if (typeof body.t3Thread === "string") s.t3Thread = body.t3Thread;
      if (status === 200) settings = s;
    }
    out ??= { ok: true, settings, lockedApps: LOCKED };
  } else if ((mm = url.pathname.match(/^\/api\/clips\/([^/]+)\/(trim|export)$/))) {
    const id = decodeURIComponent(mm[1]);
    const item = (await api(`/api/clips/${encodeURIComponent(id)}`)).item;
    const dur = item.durationSec;
    if (mm[2] === "trim") {
      seen.trim.push({ id, ...body });
      const a = Math.max(0, +body.start || 0), b = Math.min(dur, +body.end > 0 ? +body.end : dur);
      trims[id] = a <= 0.001 && b >= dur - 0.001 ? null : [a, b];
    } else seen.export.push({ id, ...body });
    const t = trims[id];
    if (mm[2] === "trim") out = { ok: true, item: { ...item, trimStart: t ? t[0] : 0, trimEnd: t ? t[1] : dur, trimmed: !!t } };
    else { const trimmed = !!t && !body.whole; out = { ok: true, name: `${item.title}${trimmed ? " (Zuschnitt)" : ""}.mp4`, folder: "C:\\Users\\e2e\\Videos\\Tell", trimmed }; }
  }
  await cdp("Fetch.fulfillRequest", {
    requestId, responseCode: status, responseHeaders: [{ name: "Content-Type", value: "application/json" }],
    body: Buffer.from(JSON.stringify(out)).toString("base64"),
  });
}
await cdp("Fetch.enable", { patterns: ["*/api/clips/settings*", "*/api/clips/*/trim*", "*/api/clips/*/export*", "*/api/clips/record/status*", "*/api/config"].map(urlPattern => ({ urlPattern, requestStage: "Request" })) });

/* ---------- Verbotene Begriffe ---------- */
const FORBIDDEN = /\bClips?\b|Video-Worker|Upload-Token|\bWorker\b|\bToken\b|\bHTTP\b/;
const pageWords = `(() => {
  const roots = [document.querySelector("#view"), ...document.querySelectorAll("dialog[open]")].filter(Boolean);
  const parts = [];
  for (const r of roots) {
    parts.push(r.innerText);
    for (const n of r.querySelectorAll("[aria-label],[placeholder],[title],[alt]")) for (const a of ["aria-label", "placeholder", "title", "alt"]) if (n.getAttribute(a)) parts.push(n.getAttribute(a));
  }
  return parts.join("\\n");
})()`;
async function noJargon(where) {
  const text = await js(pageWords);
  const hit = text.split("\n").find(l => FORBIDDEN.test(l));
  if (hit) throw new Error(`Technikbegriff auf ${where}: „${hit.trim()}“`);
}

const tests = {
  async "Videos-Galerie zeigt keine App-Shot-Fotos"() {
    const all = (await api("/api/clips")).items;
    const videos = all.filter(c => c.kind === "video").map(c => c.id).sort(), shots = all.filter(c => c.kind !== "video").map(c => c.id).sort();
    if (!videos.length || !shots.length) throw new Error(`Mock braucht Videos und App-Shots: ${JSON.stringify(all.map(c => [c.id, c.kind]))}`);
    await open("#/clips");
    await until(`document.querySelectorAll('[data-gallery="videos"] [data-id]').length === ${videos.length}`, "Videos-Galerie gefüllt");
    const got = await js(`(() => {
      const ids = sel => [...document.querySelectorAll(sel)].map(n => n.dataset.id + ":" + n.dataset.kind).sort();
      const sect = document.querySelector('[data-gallery="shots"]')?.previousElementSibling;
      return { videos: ids('[data-gallery="videos"] [data-id]'), shots: ids('[data-gallery="shots"] [data-id]'), shotHead: sect && !sect.hidden ? sect.textContent : null };
    })()`);
    if (JSON.stringify(got.videos) !== JSON.stringify(videos.map(id => `${id}:video`))) throw new Error(`Videos-Galerie: ${got.videos.join(", ")}, erwartet nur ${videos.join(", ")}`);
    if (JSON.stringify(got.shots) !== JSON.stringify(shots.map(id => `${id}:shot`))) throw new Error(`App-Shots: ${got.shots.join(", ")}, erwartet ${shots.join(", ")}`);
    if (!/App-Shots/.test(got.shotHead || "")) throw new Error(`Abschnitt „App-Shots“ fehlt (${got.shotHead})`);
    await noJargon("der Videos-Seite");
  },

  async "Löschen fragt immer nach: Abbrechen behält, Löschen löscht"() {
    await open("#/clips");
    const card = `[data-gallery="videos"] [data-id="c4"]`;
    await until(`!!document.querySelector('${card}')`, "Karte c4");
    // Abbrechen behält
    await clickSelector(`${card} button[aria-label="Video löschen"]`);
    await until(`${dialogTitle} === "Video löschen?"`, "Rückfrage „Video löschen?“");
    await noJargon("der Lösch-Rückfrage");
    await clickText("dialog[open]", "Abbrechen");
    await until(`!document.querySelector("dialog[open]")`, "Rückfrage zu");
    await sleep(300);
    if (!await js(`!!document.querySelector('${card}')`)) throw new Error("Abbrechen hat die Karte entfernt");
    if (!(await api("/api/clips")).items.some(c => c.id === "c4")) throw new Error("Abbrechen hat im Backend gelöscht");
    // Esc auf einem App-Shot behält ihn auch
    const shot = `[data-gallery="shots"] [data-id="c3"]`;
    await clickSelector(`${shot} button[aria-label="App-Shot löschen"]`);
    await until(`${dialogTitle} === "App-Shot löschen?"`, "Rückfrage „App-Shot löschen?“");
    await key("Escape", "Escape", 27);
    await until(`!document.querySelector("dialog[open]")`, "Rückfrage per Esc zu");
    if (!(await api("/api/clips")).items.some(c => c.id === "c3")) throw new Error("Esc hat den App-Shot gelöscht");
    // Löschen löscht
    await clickSelector(`${card} button[aria-label="Video löschen"]`);
    await until(`${dialogTitle} === "Video löschen?"`, "Rückfrage erneut");
    await clickText("dialog[open]", "Löschen");
    await until(`!document.querySelector('${card}')`, "Karte weg nach Bestätigen");
    if ((await api("/api/clips")).items.some(c => c.id === "c4")) throw new Error("Bestätigen hat im Backend nicht gelöscht");
    await until(`${toastText}.includes("Video gelöscht")`, "Hinweis „Video gelöscht“");
    // Detailansicht: gleiche Rückfrage
    await open("#/clips/c1");
    await until(`!!document.querySelector('.head button[aria-label="Video löschen"]')`, "Detail c1");
    await clickSelector(`.head button[aria-label="Video löschen"]`);
    await until(`${dialogTitle} === "Video löschen?"`, "Rückfrage im Detail");
    await clickText("dialog[open]", "Abbrechen");
    await until(`!document.querySelector("dialog[open]")`, "Rückfrage im Detail zu");
    if (!(await api("/api/clips")).items.some(c => c.id === "c1")) throw new Error("Abbrechen im Detail hat gelöscht");
    if (!(await js(`location.hash`)).startsWith("#/clips/c1")) throw new Error("Abbrechen im Detail hat die Seite verlassen");
  },

  async "Zuschneiden und exportieren"() {
    resetBackend();
    await open("#/clips/c1");
    await until(`document.querySelectorAll("[data-trim] input.trim-range").length === 2`, "Zuschnitt-Regler");
    await noJargon("der Detailseite");
    // Anfang 3 s weiter, Ende 2 s früher, mit echten Pfeiltasten
    await js(`document.querySelector('[data-trim] input[aria-label="Anfang"]').focus()`);
    for (let i = 0; i < 30; i++) await key("ArrowRight", "ArrowRight", 39);
    await js(`document.querySelector('[data-trim] input[aria-label="Ende"]').focus()`);
    for (let i = 0; i < 20; i++) await key("ArrowLeft", "ArrowLeft", 37);
    await until(`document.querySelector("[data-trim] [aria-live]").textContent.includes("Länge")`, "Zeitspanne");
    // Export vor dem Sichern: nur „Ganzes Video“ wählbar
    await clickText("[data-trim]", "Exportieren …");
    await until(`${dialogTitle} === "Video exportieren"`, "Export-Dialog");
    if (!await js(`document.querySelector('dialog[open] button[data-v="trim"]').disabled`)) throw new Error("Zuschnitt war ohne gesicherten Zuschnitt wählbar");
    await noJargon("dem Export-Dialog");
    await clickText("dialog[open]", "Abbrechen");
    await until(`!document.querySelector("dialog[open]")`, "Export-Dialog zu");
    await sleep(200);
    if (seen.export.length) throw new Error(`Abbrechen hat exportiert: ${JSON.stringify(seen.export)}`);
    // Sichern
    await clickText("[data-trim]", "Zuschnitt sichern");
    await until(`${toastText}.includes("Zuschnitt gesichert")`, "Hinweis „Zuschnitt gesichert“");
    const t = seen.trim.at(-1);
    if (!t || t.id !== "c1" || Math.abs(t.start - 3) > 0.01 || Math.abs(t.end - 40) > 0.01) throw new Error(`Zuschnitt falsch gesendet: ${JSON.stringify(seen.trim)}`);
    await until(`!document.querySelector("[data-trim]").textContent.includes("Das Original bleibt immer erhalten") && [...document.querySelectorAll("[data-trim] button")].find(b => b.textContent === "Zurücksetzen")?.disabled === false`, "Zuschnitt aktiv");
    // Export des Zuschnitts (Vorwahl)
    await clickText("[data-trim]", "Exportieren …");
    await until(`${dialogTitle} === "Video exportieren" && document.querySelector('dialog[open] button[data-v="trim"]')?.getAttribute("aria-pressed") === "true"`, "Export-Dialog mit Zuschnitt vorgewählt");
    await clickText("dialog[open]", "Exportieren");
    await until(`${toastText}.includes("Gespeichert: Header-Abstand auf Windows (Zuschnitt).mp4")`, "Hinweis zum Export des Zuschnitts");
    if (JSON.stringify(seen.export) !== JSON.stringify([{ id: "c1", whole: false }])) throw new Error(`Export falsch gesendet: ${JSON.stringify(seen.export)}`);
    // Export des ganzen Videos
    await clickText("[data-trim]", "Exportieren …");
    await until(`${dialogTitle} === "Video exportieren"`, "Export-Dialog erneut");
    await clickText("dialog[open]", "Ganzes Video");
    await clickText("dialog[open]", "Exportieren");
    await until(`${toastText}.includes("Gespeichert: Header-Abstand auf Windows.mp4")`, "Hinweis zum Export des ganzen Videos");
    if (JSON.stringify(seen.export.at(-1)) !== JSON.stringify({ id: "c1", whole: true })) throw new Error(`Ganzes Video falsch gesendet: ${JSON.stringify(seen.export)}`);
    // Zurücksetzen schickt den ganzen Bereich
    await clickText("[data-trim]", "Zurücksetzen");
    await until(`${toastText}.includes("Zuschnitt entfernt")`, "Hinweis „Zuschnitt entfernt“");
    const r = seen.trim.at(-1);
    if (r.start !== 0 || r.end !== 42) throw new Error(`Zurücksetzen schickte ${JSON.stringify(r)}`);
  },

  async "Aufnahme-Leiste friert bei Statusfehler nicht ein"() {
    const bar = `(() => { const t = s => document.querySelector(".rec-live " + s); return t(".t") && { title: t(".t").textContent, icon: t(".tell-icon").getAttribute("aria-label"), clock: t(".rec-clock").textContent, hint: t(".s").textContent, lit: document.querySelectorAll(".rec-live .lvl i[class]:not([class=''])").length, stop: [...document.querySelectorAll(".rec-live button")].every(b => !b.disabled) }; })()`;
    for (const mode of ["500", "weg"]) {
      await mock("/__mock?scenario=cliprec");
      await open("#/clips");
      await until(`${bar}?.title === "Aufnahme läuft" && /\\d:\\d\\d/.test(${bar}.clock)`, "laufende Aufnahme");
      recStatus = mode;
      await until(`${bar}?.title !== "Aufnahme läuft"`, `Statusfehler (${mode}) sichtbar, Leiste steht noch auf „Aufnahme läuft“`, 4000);
      const b = await js(bar);
      if (JSON.stringify(b) !== JSON.stringify({ title: "Aufnahmestand unbekannt", icon: "Aufnahmestand unbekannt", clock: "–", hint: "Tell meldet den Stand gerade nicht. Versucht es weiter.", lit: 0, stop: true })) throw new Error(`Leiste bei Statusfehler (${mode}): ${JSON.stringify(b)}`);
      recStatus = "ok";
      await until(`${bar}?.title === "Aufnahme läuft" && /\\d:\\d\\d/.test(${bar}.clock)`, "Leiste erholt sich", 4000);
    }
  },

  async "Unterbrochene Aufnahme verwerfen: Inzwischen Gerettetes bleibt"() {
    const banner = `document.querySelector("#view .banner")`, card = `document.querySelector('[data-gallery="videos"] [data-id="c1"]')`;
    for (const rescued of [false, true]) {
      await mock("/__mock?scenario=cliprescue");
      await open("#/clips");
      await until(`${banner}?.textContent.includes("1 Aufnahme wurde unterbrochen") && !${card}`, "Hinweis auf die unterbrochene Aufnahme");
      await clickText("#view .banner", "Verwerfen");
      await until(`${dialogTitle} === "Aufnahme verwerfen?"`, "Rückfrage");
      if (rescued) await mock("/__mock?scenario=default");
      await clickText("dialog[open]", "Verwerfen");
      await until(`!${banner} && !!${card} === ${rescued}`, rescued ? "gerettetes Video in der Galerie" : "Aufnahme weg");
      const note = await js(`({ text: ${toastText}, err: document.querySelector("#toast").classList.contains("err") })`);
      if (note.err || note.text !== (rescued ? "Diese Aufnahme ist schon gesichert oder verworfen." : "Verworfen")) throw new Error(`Hinweis: ${JSON.stringify(note)}`);
      const { items, recoverable } = await api("/api/clips");
      if (items.some(c => c.id === "c1") !== rescued || recoverable.length) throw new Error(`Backend: ${JSON.stringify([items.map(c => c.id), recoverable])}`);
    }
  },

  async "Nicht geladene Einstellungen machen ein lokales Video nie zu „Standard“"() {
    const post = (path, body) => fetch(base + path, { method: "POST", headers: { "X-Tell-Token": apiToken, "Content-Type": "application/json" }, body: JSON.stringify(body) }).then(r => r.json());
    const chosen = `document.querySelector('.rec .seg[aria-label=Profil] [aria-pressed=true]')?.textContent ?? null`;
    for (const [when, click, want] of [["immer", null, "local"], ["nur beim Start", null, "local"], ["immer", "Standard", "standard"]]) {
      await post("/api/config", { videoPrivacy: "local" });
      configDown = true;
      await cdp("Page.navigate", { url: "about:blank" });   // nur ein anderer Anker lüde die Seite nicht neu
      await open("#/verlauf");
      configDown = when === "immer";
      await js(`location.hash = "#/clips"`);
      await until(`!!document.querySelector('.rec .seg[aria-label=Profil]')`, "Rekorder");
      if (when === "immer") {
        await sleep(300);
        if (await js(chosen) !== null) throw new Error(`zeigt „${await js(chosen)}“, obwohl der Standard unbekannt ist`);
      } else await until(`${chosen} === "Nur auf diesem Gerät"`, "nachgeladene Vorgabe „Nur auf diesem Gerät“");
      if (click) await clickText(".rec .seg[aria-label=Profil]", click);
      await clickText(".rec", "Aufnahme starten");
      let rec = null;
      for (let i = 0; i < 80 && !rec; i++, await sleep(100)) rec = (await api("/api/clips/record/status")).recording;
      if (!rec) throw new Error("Aufnahme startet nicht");
      const { privacy } = (await post("/api/clips/record/stop", {})).item;
      if (privacy !== want) throw new Error(`Config fehlt ${when}, gewählt ${click}: Video ${privacy}, erwartet ${want}`);
    }
  },

  async "Einstellungen: Video-Taste und Aufnahmeart"() {
    resetBackend();
    await open("#/einstellungen/pille");
    const card = `[data-settings="shots-videos"]`;
    await until(`!!document.querySelector('${card} button[aria-label="Video-Taste festlegen"]')`, "Karte „App-Shots und Videos“", 10000);
    const fixed = await js(`document.querySelector('${card}').innerText`);
    if (!/keepassxc/.test(fixed) || /\.exe/.test(fixed)) throw new Error(`Liste der immer gesperrten Apps fehlt oder zeigt Dateiendungen: ${fixed}`);
    await noJargon("den Einstellungen");
    await clickText(card, "Bereich");
    await until(`${toastText}.includes("Gesichert")`, "Aufnahmeart gesichert");
    if (JSON.stringify(seen.settings.at(-1)) !== JSON.stringify({ videoMode: "region" })) throw new Error(`Aufnahmeart falsch gesendet: ${JSON.stringify(seen.settings)}`);
    await clickSelector(`${card} button[aria-label="Video-Taste festlegen"]`);
    await until(`document.querySelector('${card} button[aria-label="Video-Taste festlegen"]').classList.contains("listening")`, "Taste wird erwartet");
    await key("v", "KeyV", 86); // ohne Modifier: abgewiesen, es wird weiter gewartet
    await until(`document.querySelector('${card} button[aria-label="Video-Taste festlegen"]').textContent.includes("Strg")`, "Hinweis auf Modifier");
    await key("V", "KeyV", 86, 2 | 8); // Strg+Umschalt+V
    await until(`${toastText}.includes("Video-Taste:")`, "Video-Taste gesichert");
    if (JSON.stringify(seen.settings.at(-1)) !== JSON.stringify({ videoKey: "ctrl+shift+v" })) throw new Error(`Video-Taste falsch gesendet: ${JSON.stringify(seen.settings)}`);
    if (settings.videoMode !== "region") throw new Error("Aufnahmeart ging verloren");
  },

  async "Keine Technikbegriffe in ui/videos.js und ui/settings/capture.js"() {
    const bad = [];
    for (const f of ["videos.js", "settings/capture.js"]) {
      readFileSync(join(here, "../ui", f), "utf8").split("\n").forEach((l, i) => { if (FORBIDDEN.test(l)) bad.push(`${f}:${i + 1}: ${l.trim()}`); });
    }
    if (bad.length) throw new Error(`${bad.length} Treffer:\n     ${bad.join("\n     ")}`);
  },
};

let failed = 0;
for (const [name, fn] of Object.entries(tests)) {
  await mock("/__mock?scenario=default");
  resetBackend();
  const t0 = Date.now();
  try { await fn(); console.log(`ok   ${name} (${((Date.now() - t0) / 1000).toFixed(1)} s)`); }
  catch (e) { failed++; console.log(`FAIL ${name}\n     ${e.message}`); }
}
console.log(failed ? `${failed} von ${Object.keys(tests).length} Wegen gescheitert` : `alle ${Object.keys(tests).length} Wege grün`);
ws.close();
process.exit(failed ? 1 : 0);
