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
//   5. „Wichtiger Moment“ setzt einen Marker.
//   6. Mikrofon stumm (Fixture liefert keine Pakete): nach > 2 s ruhige Warnung, nach Erholung weg.
//   7. Titel live umbenennen, stoppen: der neue Titel bleibt. Keine .wav im Datenordner.
//   Kein seitlicher Überlauf, 0 Seitenfehler. Fixture endet regulär (stdin zu), sein Datenordner ist danach weg.
import { spawn } from "node:child_process";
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
async function fixture() {
  const args = ["test", "--quiet", "--test", "meetings_consent_mbt", "--", "--ignored", "--exact", "browser_fixture", "--nocapture"];
  const { p, m } = await launch("cargo", args, /(\{"(?:home|ui)":[^\n]*\})/, 900_000, { cwd: crate });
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
  const box = await js(`(() => { const n = [...document.querySelectorAll(${JSON.stringify(sel)})].find(n => n.textContent.includes(${JSON.stringify(text)}) && n.getClientRects().length); if (!n) return null; n.scrollIntoView({ block: "center" }); const r = n.getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2]; })()`);
  if (!box) throw new Error(`nicht sichtbar: ${sel} „${text}“`);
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
  await click(".mt-bar button", "Wichtiger Moment");
  await until(`GET("/api/meetings").then(r => r.active?.markers?.length === 1)`, "Marker gesetzt");

  // 6. Spurwarnung: Mikrofon stumm → Warnung nach > 2 s → Erholung → weg
  assert(!(await js(`!!document.querySelector(".track-warning")`)), "keine Warnung, solange alles läuft");
  const lastPacket = await f.mute();
  await until(`/Mikrofon liefert seit \\d+ s keinen Ton/.test(document.querySelector(".track-warning")?.textContent)`, "ruhige Mikrofon-Warnung", 8000);
  const quiet = Date.now() - lastPacket;
  assert(quiet > 2000, `Warnung erst nach über 2 s, kam nach ${quiet} ms`);
  assert(await js(`document.querySelector(".mt-bar [data-track=mic]").dataset.health === "noData"`), "Mikrofon-Spur zeigt noData");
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
  const leaked = wavs(f.home);
  assert(!leaked.length, `Nur Text hat Audio geschrieben: ${leaked.join(", ")}`);
  await shot("done");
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
    assert(pageErrors.length === before, `Seitenfehler: ${pageErrors.slice(before).join(" | ")}`);
    console.log(`ok   Meetings-Parität: leer, Einverständnis, Hinweis, live, Marker, Warnung, Titel (${label})`);
  } catch (e) { failed++; console.log(`FAIL Meetings-Parität (${label})\n     ${String(e.message).split("\n").join("\n     ")}`); }
  const graceful = await f.stop();
  if (!graceful || existsSync(f.home)) { failed++; console.log(`FAIL Fixture-Ende (${label}): ${graceful ? "" : "nicht regulär beendet; "}${existsSync(f.home) ? "Datenordner bleibt liegen" : ""}`); }
}
console.log(failed ? `${failed} fehlgeschlagen` : "alle grün");
ws.close();
cleanup();
process.exit(failed ? 1 : 0);
