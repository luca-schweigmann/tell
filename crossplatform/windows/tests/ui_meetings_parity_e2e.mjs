#!/usr/bin/env node
// Browser-E2E: Meetings-Parität (§ 201 StGB, Live-Transkript, Spurwarnung, Live-Titel) in der echten Oberfläche (`ui/`),
// ausgeliefert vom echten Rust-Server (`cargo test --test meetings_consent_mbt -- --ignored browser_fixture`: `Server::start`,
// `App`, `MeetingsExtension`, echte `MeetingSession` mit Live-Worker). Synthetisch sind nur Ton und Erkennung (feste
// Sätze). Keine Attrappe der API. Echte Maus über das DevTools-Protokoll in Headless-Chrome; Node 22+ (globales WebSocket).
//
//   node crossplatform/windows/tests/ui_meetings_parity_e2e.mjs   (CHROME=/pfad/zu/chrome, SHOTS=<Ordner> für Bilder)
//
// Weg je Fenster (1280×860 und 420×860, je frischer Datenordner):
//   1. Leere Liste zeigt „Noch keine Meetings“.
//   2. Neues Meeting: Standard „Nur Text (RAM)“, „Hinweis kopieren“ legt den deutschen Hinweis in die Zwischenablage.
//   3. Starten öffnet den Einverständnis-Dialog; „Starten“ bleibt gesperrt bis zum Haken; „Hinweis kopieren“ im Dialog
//      setzt den Weg auf „Im Chat“; der Server bekommt Modus „text“ und Einwilligung „chat“.
//   3b. Ohne Call-Ton heißt der Mikrofon-Block „Raum“; wird Call-Ton hörbar, heißt derselbe Block sofort „Ich“
//      (ohne neuen Block, der das Neuzeichnen sonst auslösen würde).
//   4. Live: Segmente von „Ich“ und „Gegenüber“ erscheinen, Status „Gesichert bis HH:MM“, Uhr nicht in Signalrot.
//   5. „Marker“ setzt einen Marker.
//   5b. „Pausieren“: Kopf „Pausiert“, Uhr steht, Pegel weg, kein neuer Text, Notiz bleibt möglich; auch die Liste zeigt es.
//      „Fortsetzen“: dasselbe Meeting, neuer Absatz unter „Pausiert“ und „Fortgesetzt“, beides auch nach dem Stoppen.
//   6. Mikrofon stumm (Fixture liefert keine Pakete): nach > 2 s ruhige Warnung, nach Erholung weg.
//   7. Titel live umbenennen, stoppen: der neue Titel bleibt. Keine .wav im Datenordner.
//   8. Einstellungen laden nicht, gespeichert ist „Nur auf diesem Gerät“: das nächste Meeting startet trotzdem lokal.
//   Kein seitlicher Überlauf, 0 Seitenfehler. Fixture endet regulär (stdin zu), sein Datenordner ist danach weg.
import { spawn, execFileSync } from "node:child_process";
import { mkdtempSync, mkdirSync, rmSync, existsSync, writeFileSync, readdirSync, readFileSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const crate = resolve(here, "..");
const CHROME = process.env.CHROME || ["google-chrome", "chromium", "chromium-browser"].find(c => ["/usr/bin", "/usr/local/bin"].some(d => existsSync(join(d, c)))) || "google-chrome";
const procs = [];
const profile = mkdtempSync(join(tmpdir(), "tell-meetings-e2e-"));
const exited = p => p.exitCode !== null || p.signalCode !== null;
const killAll = () => { for (const p of procs) { if (exited(p)) continue; try { process.kill(-p.pid, "SIGKILL"); } catch {} try { p.kill("SIGKILL"); } catch {} } };
const cleanup = () => { killAll(); try { rmSync(profile, { recursive: true, force: true, maxRetries: 5 }); } catch {} };
process.on("exit", cleanup);
for (const sig of ["SIGINT", "SIGTERM"]) process.on(sig, () => { cleanup(); process.exit(sig === "SIGINT" ? 130 : 143); });
const sleep = ms => new Promise(r => setTimeout(r, ms));

async function stopGracefully(p, graceMs = 5000) {
  if (exited(p)) return true;
  const done = new Promise(r => p.once("exit", () => r(true)));
  try { p.stdin.end(); } catch {}
  if (await Promise.race([done, sleep(graceMs).then(() => false)])) return true;
  try { process.kill(-p.pid, "SIGKILL"); } catch {} try { p.kill("SIGKILL"); } catch {}
  return false;
}
function launch(cmd, args, pattern, ms, opts = {}) {
  return new Promise((ok, fail) => {
    const p = spawn(cmd, args, { stdio: ["pipe", "pipe", "pipe"], detached: true, ...opts });
    procs.push(p);
    let out = "";
    const timer = setTimeout(() => fail(new Error(`${cmd} meldet sich nicht binnen ${ms} ms: ${out.slice(-500)}`)), ms);
    const on = d => { out += d; const m = out.match(pattern); if (m) { clearTimeout(timer); ok({ p, m }); } };
    p.stdout.on("data", on); p.stderr.on("data", on);
    p.on("error", e => { clearTimeout(timer); fail(e); });
    p.once("exit", code => { clearTimeout(timer); fail(new Error(`${cmd} endet (${code}): ${out.slice(-800)}`)); });
  });
}
const testExe = (() => {
  const build = process.env.TELL_E2E_BUILD ? readFileSync(process.env.TELL_E2E_BUILD, "utf8") : execFileSync("cargo", ["test", "--test", "meetings_consent_mbt", "--no-run", "--message-format=json-render-diagnostics"], { cwd: crate, encoding: "utf8", maxBuffer: 64 << 20, stdio: ["ignore", "pipe", "inherit"] });
  return build.split("\n").filter(Boolean).map(l => { try { return JSON.parse(l); } catch { return null; } }).find(m => m && m.reason === "compiler-artifact" && m.target?.name === "meetings_consent_mbt" && m.executable)?.executable;
})();
if (!testExe) throw new Error("Testbinary meetings_consent_mbt nicht gefunden");

async function fixture() {
  const args = ["--ignored", "--exact", "browser_fixture", "--nocapture"];
  const { p, m } = await launch(testExe, args, /(\{"(?:home|ui)":[^\n]*\})/, 900_000, { cwd: crate });
  const send = line => p.stdin.write(line + "\n");
  // Schaltet das Mikrofon stumm und liefert den Zeitpunkt des letzten Pakets, ab dem der Server die Stille misst
  const mute = () => new Promise((ok, fail) => {
    let out = "";
    const done = () => { clearTimeout(timer); p.stdout.off("data", on); };
    const on = d => { out += d; const m = out.match(/\{"lastMicMs":(\d+)\}/); if (m) { done(); ok(Number(m[1])); } };
    const timer = setTimeout(() => { done(); fail(new Error("Fixture bestätigt „mute“ nicht")); }, 5000);
    p.stdout.on("data", on);
    send("mute");
  });
  return { ...JSON.parse(m[1]), send, mute, stop: () => stopGracefully(p) };
}
const wavs = dir => existsSync(dir) ? readdirSync(dir).flatMap(n => { const p = join(dir, n); return statSync(p).isDirectory() ? wavs(p) : n.includes(".wav") ? [p] : []; }) : [];

const { m: wsMatch } = await launch(CHROME, ["--headless=new", "--remote-debugging-port=0", `--user-data-dir=${profile}`, "--no-first-run", "--no-default-browser-check", "--window-size=1280,860", "about:blank"], /(ws:\/\/\S+)/, 20000);
const devtools = new URL(wsMatch[1]).host;
const target = (await (await fetch(`http://${devtools}/json/list`)).json()).find(t => t.type === "page");
const ws = new WebSocket(target.webSocketDebuggerUrl);
await new Promise((r, j) => { ws.onopen = r; ws.onerror = j; });
let seq = 0;
const waiting = new Map();
const pageErrors = [];
ws.onmessage = e => {
  const m = JSON.parse(e.data);
  if (m.id && waiting.has(m.id)) { waiting.get(m.id)(m); waiting.delete(m.id); return; }
  if (m.method === "Fetch.requestPaused") { cdp("Fetch.failRequest", { requestId: m.params.requestId, errorReason: "ConnectionRefused" }).catch(() => {}); return; }
  if (m.method === "Runtime.exceptionThrown") pageErrors.push(m.params.exceptionDetails?.exception?.description || m.params.exceptionDetails?.text);
  if (m.method === "Runtime.consoleAPICalled" && m.params.type === "error") pageErrors.push(m.params.args.map(a => a.value ?? a.description).join(" "));
};
const cdp = (method, params = {}) => new Promise((ok, fail) => {
  const id = ++seq;
  waiting.set(id, m => m.error ? fail(new Error(`${method}: ${m.error.message}`)) : ok(m.result));
  ws.send(JSON.stringify({ id, method, params }));
});
await cdp("Runtime.enable");
await cdp("Page.enable");
await cdp("Emulation.setFocusEmulationEnabled", { enabled: true });
const js = async expr => {
  const r = await cdp("Runtime.evaluate", { expression: expr, awaitPromise: true, returnByValue: true, userGesture: true });
  if (r.exceptionDetails) throw new Error(`${expr}: ${r.exceptionDetails.exception?.description || r.exceptionDetails.text}`);
  return r.result.value;
};
async function until(expr, what, ms = 10000) {
  const end = Date.now() + ms;
  for (;;) {
    if (await js(expr)) return;
    if (Date.now() > end) throw new Error(`Zeitgrenze ${ms} ms: ${what}\n  Kopf: ${await js(`document.querySelector(".mt-head")?.innerText`)}`);
    await sleep(100);
  }
}
const assert = (c, msg) => { if (!c) throw new Error(msg); };
// Knopf nach sichtbarem Text finden und mit echter Maus klicken
async function click(sel, text = "") {
  // Erst klicken, wenn das Ziel zweimal an derselben Stelle steht (Scrollen und Dialog-Bewegung sind fertig) und dort oben liegt
  const where = `(() => { const n = [...document.querySelectorAll(${JSON.stringify(sel)})].find(n => n.textContent.includes(${JSON.stringify(text)}) && n.getClientRects().length); if (!n || n.disabled) return null; n.scrollIntoView({ block: "center", behavior: "instant" }); const r = n.getBoundingClientRect(); if (!r.width || !r.height) return null; const x = r.left + r.width / 2, y = r.top + r.height / 2; const hit = document.elementFromPoint(x, y); return hit && n.contains(hit) ? [x, y] : null; })()`;
  let box = null, last = null;
  const end = Date.now() + 5000;
  while (Date.now() < end) {
    box = await js(where);
    if (box && last && box[0] === last[0] && box[1] === last[1]) break;
    last = box; box = null;
    await sleep(80);
  }
  if (!box) throw new Error(`nicht klickbar: ${sel} „${text}“`);
  for (const type of ["mousePressed", "mouseReleased"]) await cdp("Input.dispatchMouseEvent", { type, x: box[0], y: box[1], button: "left", clickCount: 1 });
}
async function open(url) {
  await cdp("Page.navigate", { url });
  await until(`document.readyState === "complete" && typeof S === "object" && !!S.status`, "Seite geladen mit Status");
}
let viewport = "";
async function shot(name) {
  if (!process.env.SHOTS) return;
  mkdirSync(process.env.SHOTS, { recursive: true });
  const { data } = await cdp("Page.captureScreenshot", { format: "png" });
  writeFileSync(join(process.env.SHOTS, `${name}-${viewport}.png`), Buffer.from(data, "base64"));
}
const noOverflow = async what => { const o = await js(`document.documentElement.scrollWidth - innerWidth`); assert(o <= 1, `${what}: ${o}px seitlicher Überlauf`); };
const active = () => js(`GET("/api/meetings").then(r => r.active)`);

async function parity(f) {
  const origin = new URL(f.ui).origin;
  await cdp("Browser.grantPermissions", { origin, permissions: ["clipboardReadWrite", "clipboardSanitizedWrite"] }).catch(() => {});
  const ui = f.ui.split("#")[0];

  // 1. Leerer Zustand
  await open(`${ui}#/meetings`);
  await until(`document.querySelector(".empty .t")?.textContent === "Noch keine Meetings"`, "„Noch keine Meetings“");
  assert(!(await js(`document.body.innerText.includes("Dein erstes Meeting")`)), "alter Leertext");
  await noOverflow("leere Liste");
  await shot("empty");

  // 2. Entwurf: „Nur Text (RAM)“ ist Standard, Hinweis kopieren
  await click(".head .btn.primary", "Neues Meeting");
  await until(`!!document.querySelector(".mt-bar .seg[aria-label=Aufnahmeart]")`, "Entwurf mit Aufnahmeart");
  assert(await js(`document.querySelector(".seg[aria-label=Aufnahmeart] [aria-pressed=true]").textContent === "Nur Text (RAM)"`), "Standard ist Nur Text (RAM)");
  assert(await js(`[...document.querySelectorAll(".seg[aria-label=Aufnahmeart] button")].some(b => b.textContent === "Mit lokalem Audio")`), "Mit lokalem Audio wählbar");
  await js(`(() => { const t = document.querySelector(".title-in"); t.focus(); t.value = "Angebot Müller"; return true; })()`);
  await click(".mt-bar button", "Hinweis kopieren");
  await until(`document.querySelector(".mt-bar .btn.copied")?.textContent.includes("Hinweis kopiert")`, "Bestätigung „Hinweis kopiert“");
  const clip = await js(`navigator.clipboard.readText().catch(e => "FEHLER " + e.message)`);
  assert(/Kurzer Hinweis: .*kein Audio gespeichert, nur Text.*Ist das ok für dich\?/.test(clip), `Zwischenablage: ${clip}`);
  await noOverflow("Entwurf");

  // 3. Einverständnis-Dialog (Call-Ton zunächst still: Gespräch im Raum)
  f.send("nosys");
  await click(".mt-top .btn.primary", "Starten");
  await until(`document.querySelector("dialog.consent-dlg")?.open`, "Einverständnis-Dialog");
  assert(await js(`document.querySelector("dialog.consent-dlg").innerText.includes("§ 201 StGB")`), "Dialog nennt § 201 StGB");
  assert(await js(`document.querySelector("dialog.consent-dlg .btn.primary").disabled`), "Starten gesperrt ohne Haken");
  assert((await active()) == null, "noch nichts gestartet");
  await click("dialog.consent-dlg button", "Hinweis kopieren");
  await until(`document.querySelector("dialog.consent-dlg select").value === "chat"`, "Weg springt auf „Im Chat“");
  await shot("consent");
  await click("dialog.consent-dlg .chk");
  await until(`!document.querySelector("dialog.consent-dlg .btn.primary").disabled`, "Starten nach Haken frei");
  await click("dialog.consent-dlg .btn.primary", "Starten");
  await until(`!document.querySelector("dialog.consent-dlg") && document.querySelector(".mt-top .btn.primary").textContent === "Stoppen"`, "läuft");
  const a = await active();
  assert(a && a.mode === "text" && a.title === "Angebot Müller", `Server-Zustand: ${JSON.stringify(a)}`);
  const stored = JSON.parse(readFileSync(join(f.home, "data/meetings", `${a.id}.json`), "utf8"));
  assert(/^chat$/i.test(stored.consent?.by) && stored.recording_mode === "text", `Einwilligung „chat“ und Nur Text gespeichert: ${JSON.stringify([stored.consent, stored.recording_mode])}`);

  // 3b. „Raum“ → „Ich“ ohne neuen Block
  const whos = `[...document.querySelectorAll(".mt-tx .who")].map(w => w.firstChild.textContent)`;
  await until(`${whos}.includes("Raum")`, "Live-Block „Raum“ ohne Call-Ton", 25000);
  await f.mute();
  let count = -1;
  for (let stable = 0; stable < 15; await sleep(100)) { const n = (await active()).segments.length; stable = n === count ? stable + 1 : 0; count = n; }
  f.send("hum");
  await until(`GET("/api/meetings").then(r => r.active.segments.length > 0 && r.active.segments.every(s => s.speaker === "you"))`, "Server nennt den Block „Ich“", 8000);
  await until(`!${whos}.includes("Raum") && ${whos}.includes("Ich")`, "Oberfläche zeigt sofort „Ich“ statt „Raum“", 2000);
  assert((await active()).segments.length === count, "neuer Block statt Sprecherwechsel");
  await shot("room-to-me");
  f.send("speak");
  f.send("sys");

  // 4. Live-Transkript, Status, Uhr ohne Signalrot
  await until(`[...document.querySelectorAll(".mt-tx .tx-b .who")].map(w => w.firstChild.textContent).join("|").match(/Ich/) && [...document.querySelectorAll(".mt-tx .who")].some(w => w.textContent.startsWith("Gegenüber"))`, "Live-Segmente von „Ich“ und „Gegenüber“", 25000);
  assert(await js(`document.querySelector(".mt-tx").innerText.includes("Nummer")`), "Text der Erkennung sichtbar");
  await until(`/Gesichert bis \\d\\d:\\d\\d/.test(document.querySelector(".live-status")?.textContent)`, "Status „Gesichert bis HH:MM“", 8000);
  const colors = await js(`(() => { const p = document.createElement("span"); p.style.color = "var(--record)"; document.body.append(p); const rec = getComputedStyle(p).color; p.remove(); return [getComputedStyle(document.querySelector(".mt-clock .c")).color, rec, document.querySelector(".mt-clock").classList.contains("live"), getComputedStyle(document.querySelector(".mt-clock .tell-icon")).display]; })()`);
  assert(colors[0] !== colors[1] && !colors[2] && colors[3] === "block", `Uhr in Signalrot oder ohne Zeichen: ${JSON.stringify(colors)}`);
  assert(await js(`document.querySelectorAll(".mt-bar .meter-inline i.hot").length === 0`), "Pegel ohne Signalrot");
  await noOverflow("live");
  await shot("live");

  // 5. Marker
  await click(".mt-bar button", "Marker");
  await until(`GET("/api/meetings").then(r => r.active?.markers?.length === 1)`, "Marker gesetzt");

  // 5b. Pause
  const clockText = `document.querySelector(".mt-clock .c").textContent`;
  await click(".mt-top .mt-pause", "Pausieren");
  await until(`document.querySelector(".mt-pause").textContent === "Fortsetzen" && document.querySelector(".live-status").textContent.startsWith("Pausiert")`, "Kopf „Pausiert“");
  await until(`/^Pausiert \\d\\d:\\d\\d$/.test([...document.querySelectorAll(".tx-pause")].at(-1)?.textContent)`, "Zeile „Pausiert“ im Transkript");
  // Das vor der Pause Gesagte wird noch erkannt, danach kommt nichts mehr dazu.
  for (let n = -1, stable = 0; stable < 10; await sleep(100)) { const now = (await active()).segments.length; stable = now === n ? stable + 1 : 0; n = now; }
  const [frozen, said] = [await js(clockText), (await active()).segments.length];
  await js(`(() => { const t = document.querySelector(".paper [contenteditable]"); if (!t) return false; t.focus(); return true; })()`) || assert(false, "Notizfeld in der Pause");
  await cdp("Input.insertText", { text: "Notiz in der Pause" });
  await sleep(2500);
  assert(await js(clockText) === frozen, `Uhr läuft in der Pause: ${frozen} → ${await js(clockText)}`);
  const held = await active();
  assert(held.paused && held.segments.length === said && held.micLevel === 0 && held.sysLevel === 0, "Aufnahme läuft in der Pause weiter");
  assert(await js(`getComputedStyle(document.querySelector(".mt-bar .meter-inline")).display === "none" || !document.querySelector(".mt-bar .meter-inline").getClientRects().length`), "Pegel in der Pause sichtbar");
  assert(!(await js(`!!document.querySelector(".track-warning")`)), "Spurwarnung in der Pause");
  await until(`GET("/api/status").then(s => s.meetingActive && s.meetingPaused)`, "Status meldet die Pause");
  await until(`!document.body.innerText.includes("Tell schreibt mit") && (innerWidth < 700 || document.body.innerText.includes("Meeting pausiert"))`, "Seitenleiste „Meeting pausiert“");
  await noOverflow("Pause");
  await shot("paused");
  await click(".mt-top .mt-pause", "Fortsetzen");
  await until(`document.querySelector(".mt-pause").textContent === "Pausieren"`, "läuft wieder");
  await until(`GET("/api/meetings").then(r => r.active.id === ${JSON.stringify(a.id)} && r.active.segments.length > ${said})`, "neuer Text im selben Meeting", 25000);
  await until(`(() => { const rows = [...document.querySelectorAll(".mt-tx .tx-pause, .mt-tx .tx-b")]; const at = rows.findIndex(r => r.textContent.startsWith("Fortgesetzt")); return at > 0 && rows[at - 1].textContent.startsWith("Pausiert") && !!rows[at + 1]?.querySelector(".who"); })()`, "neuer Absatz nach „Fortgesetzt“");
  await shot("resumed");

  // 6. Spurwarnung: Mikrofon stumm → Warnung nach > 2 s → Erholung → weg
  assert(!(await js(`!!document.querySelector(".track-warning")`)), "keine Warnung, solange alles läuft");
  const lastPacket = await f.mute();
  await until(`/Mikrofon liefert seit \\d+ s keinen Ton/.test(document.querySelector(".track-warning")?.textContent)`, "ruhige Mikrofon-Warnung", 8000);
  const quiet = Date.now() - lastPacket;
  assert(quiet > 2000, `Warnung erst nach über 2 s, kam nach ${quiet} ms`);
  assert(await js(`document.querySelector(".mt-bar [data-track=mic]").dataset.health === "noData"`), "Mikrofon-Spur zeigt noData");
  assert(await js(`(() => { const p = document.createElement("span"); p.style.color = "var(--warn)"; document.body.append(p); const c = getComputedStyle(p).color; p.remove(); return getComputedStyle(document.querySelector(".track-warning")).color === c; })()`), "Mikrofon-Warnung ist orange getönt");
  await shot("warning");
  f.send("speak");
  await until(`!document.querySelector(".track-warning")`, "Warnung weg nach Erholung", 8000);

  // 7. Live-Titel ändern, stoppen, Titel bleibt
  await js(`(() => { const t = document.querySelector(".title-in"); t.focus(); t.value = "Angebot Müller, Runde 2"; t.dispatchEvent(new Event("change")); t.blur(); return true; })()`);
  await until(`GET("/api/meetings").then(r => r.active?.title === "Angebot Müller, Runde 2")`, "Live-Titel beim Server");
  await click(".mt-top .btn.primary", "Stoppen");
  await until(`location.hash.includes(${JSON.stringify(a.id)}) && document.querySelector(".mt-top .btn.primary").textContent !== "Stoppen" && !/Verarbeitet|sichern|Sichert|Transkribiert/.test(document.querySelector(".mt-top .btn.primary").textContent)`, "fertig", 30000);
  const done = await js(`GET("/api/meetings/${a.id}").then(r => r.meeting)`);
  assert(done.title === "Angebot Müller, Runde 2", `Titel nach Stopp: ${done.title}`);
  assert(await js(`document.querySelector(".title-in").value`) === "Angebot Müller, Runde 2", "Titel in der Ansicht nach Stopp");
  assert(await js(`!document.querySelector(".mt-clock").classList.contains("running") && getComputedStyle(document.querySelector(".mt-clock .tell-icon")).display === "none"`), "fertige Uhr ohne Live-Zeichen");
  assert((done.segments || []).length >= 2, "Transkript nach dem Stopp");
  const [stopMark, goMark] = done.markers.filter(k => k.kind);
  assert(stopMark?.text === "Pausiert" && goMark?.text === "Fortgesetzt" && goMark.ts - stopMark.ts > 2.5, `Pause gespeichert: ${JSON.stringify(done.markers)}`);
  assert(done.segments.every(s => s.ts < stopMark.ts || s.ts >= goMark.ts - .001), "Text in der Pause");
  assert(done.notes.some(n => n.text === "Notiz in der Pause" && (n.anchorSec ?? n.anchor_sec) >= Math.floor(stopMark.ts)), `Notiz in der Pause: ${JSON.stringify(done.notes)}`);
  assert(await js(`[...document.querySelectorAll(".tx-pause")].map(n => n.textContent.split(" ")[0]).join()`) === "Pausiert,Fortgesetzt", "Pause im fertigen Transkript");
  const leaked = wavs(f.home);
  assert(!leaked.length, `Nur Text hat Audio geschrieben: ${leaked.join(", ")}`);
  await shot("done");
}

// 8. Die Oberfläche kennt den gespeicherten Standard nicht und darf ihn nicht durch „Standard“ ersetzen
async function unknownDefaultStaysLocal(f) {
  const ui = f.ui.split("#")[0];
  const chosen = `document.querySelector(".seg[aria-label=Speicherort] [aria-pressed=true]")?.textContent ?? null`;
  const startMeeting = async () => {
    await click(".mt-top .btn.primary", "Starten");
    await until(`document.querySelector("dialog.consent-dlg")?.open`, "Einverständnis-Dialog");
    await click("dialog.consent-dlg .chk");
    await click("dialog.consent-dlg .btn.primary", "Starten");
    await until(`document.querySelector(".mt-top .btn.primary").textContent === "Stoppen"`, "läuft");
    const { id, privacy } = await active();
    await js(`POST("/api/meetings/stop", {}).then(() => true)`);
    await until(`GET("/api/meetings").then(r => r.active == null)`, "gestoppt", 30000);
    return [privacy, JSON.parse(readFileSync(join(f.home, "data/meetings", `${id}.json`), "utf8")).privacy];
  };
  await js(`POST("/api/config", { meetingPrivacy: "local" }).then(() => true)`);
  for (const [whole, pick, want] of [[true, "", "local"], [false, "", "local"], [true, "Standard", "standard"]]) {
    await cdp("Fetch.enable", { patterns: [{ urlPattern: "*/api/config", requestStage: "Request" }] });
    try {
      await cdp("Page.navigate", { url: "about:blank" });   // nur ein anderer Anker lüde die Seite nicht neu
      await open(`${ui}#/verlauf`);
      if (!whole) await cdp("Fetch.disable");
      await js(`location.hash = "#/meetings/neu"`);
      await until(`!!document.querySelector(".seg[aria-label=Speicherort]")`, "Entwurf");
      if (whole) {
        await sleep(300);
        assert(await js(chosen) === null, `zeigt „${await js(chosen)}“, obwohl der Standard unbekannt ist`);
        assert(await js(`!!document.querySelector(".meeting-locked")`), "ohne bekannten Standard gilt die Ansicht als lokal");
      } else await until(`${chosen} === "Nur auf diesem Gerät"`, "nachgeladene Vorgabe");
      if (pick) await click(".seg[aria-label=Speicherort] button", pick);
      const got = await startMeeting();
      assert(got.every(p => p === want), `Meeting startete als ${got}, erwartet ${want}`);
    } finally { await cdp("Fetch.disable"); }
  }
}

let failed = 0;
for (const [w, h, label] of [[1280, 860, "breit"], [420, 860, "schmal"]]) {
  await cdp("Emulation.setDeviceMetricsOverride", { width: w, height: h, deviceScaleFactor: 1, mobile: false });
  viewport = label;
  let f;
  try { f = await fixture(); } catch (e) { console.log(`FAIL Start (${label})\n     ${e.message}`); failed++; continue; }
  const before = pageErrors.length;
  try {
    await parity(f);
    if (label === "breit") await unknownDefaultStaysLocal(f);
    assert(pageErrors.length === before, `Seitenfehler: ${pageErrors.slice(before).join(" | ")}`);
    console.log(`ok   Meetings-Parität: leer, Einverständnis, Hinweis, live, Marker, Pause, Warnung, Titel (${label})`);
  } catch (e) { failed++; console.log(`FAIL Meetings-Parität (${label})\n     ${String(e.message).split("\n").join("\n     ")}`); }
  await js(`for (let i = 0; i < 4; i++) (async () => { try { for (;;) await GET("/api/status"); } catch {} })(); true`); // Seite fragt beim Beenden weiter
  const graceful = await f.stop();
  if (!graceful || existsSync(f.home)) { failed++; console.log(`FAIL Fixture-Ende (${label}): ${graceful ? "" : "nicht regulär beendet; "}${existsSync(f.home) ? "Datenordner bleibt liegen" : ""}`); }
}
console.log(failed ? `${failed} fehlgeschlagen` : "alle grün");
ws.close();
cleanup();
process.exit(failed ? 1 : 0);
