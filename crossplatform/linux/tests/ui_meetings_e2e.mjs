#!/usr/bin/env node
// Browser-E2E: Meetings mit der fertigen Linux-Binärdatei (`tell ui`, Feature `sherpa`), echtem PipeWire, echtem `pw-record`
// und echtem Parakeet. Nichts ist nachgestellt: Sprache läuft über virtuelle Geräte in PipeWire, das Mikrofon wird mit
// `pactl` stummgeschaltet, bedient wird mit echter Maus über das DevTools-Protokoll in Headless-Chrome. Node 22+.
//
//   TELL=<tell mit sherpa> MODEL=<Parakeet-Ordner> MIC_WAV=<Sprache> CALL_WAV=<andere Sprache> \
//   MIC_SINK=<Senke, die das Mikrofon speist> node crossplatform/linux/tests/ui_meetings_e2e.mjs
//   (RUN="podman exec …" startet tell, pactl und paplay in einem Container mit PipeWire, WORK=<Ordner,
//   den auch der Container sieht>, SHOTS=<Ordner> für Bilder)
//
// Braucht eine Wegwerf-Tonanlage: Standardquelle hängt an MIC_SINK, Standardsenke ist der „Call“. Deshalb nicht im Gate;
// dieselben Regeln prüft dort `tests/meetings.rs` ohne Tonanlage.
//
// Weg je Fenster (1280×800 „Nur Text“, 390×844 „Mit lokalem Audio“; je frischer Datenordner, „Nur auf diesem Gerät“):
//   leer → Einverständnis (ohne Haken gesperrt, Server lehnt ab) → Start → „Ich“ und „Gegenüber“ live, richtig zugeordnet
//   → Notiz und Marker → stumm: Warnung nach über 2 s, danach weg → Stopp → Transkript, gesperrter Export
//   Danach: kein Aufnahmeprogramm mehr da, „Nur Text“ ohne Ton auf der Platte, Speicherort unveränderlich, 0 Seitenfehler.
import { spawn, spawnSync } from "node:child_process";
import { mkdtempSync, mkdirSync, rmSync, writeFileSync, readdirSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const need = name => process.env[name] || (console.error(`${name} fehlt, siehe Kopf der Datei`), process.exit(2));
const [TELL, MODEL, MIC_WAV, CALL_WAV, MIC_SINK] = ["TELL", "MODEL", "MIC_WAV", "CALL_WAV", "MIC_SINK"].map(need);
const RUN = (process.env.RUN || "").split(" ").filter(Boolean);
const CHROME = process.env.CHROME || "google-chrome";
const sleep = ms => new Promise(r => setTimeout(r, ms));
const assert = (c, msg) => { if (!c) throw new Error(msg); };

// Alles, was im System mit der Tonanlage läuft
const argv = (cmd, args) => { const all = [...RUN, cmd, ...args]; return [all[0], all.slice(1)]; };
const sys = (cmd, ...args) => {
  const r = spawnSync(...argv(cmd, args), { encoding: "utf8" });
  if (r.error) throw r.error;
  if (r.status !== 0) throw new Error(`${cmd} ${args.join(" ")} scheiterte (${r.status}): ${(r.stderr || r.stdout || "").trim()}`);
  return r.stdout.trim();
};
const trySys = (cmd, ...args) => { spawnSync(...argv(cmd, args), { encoding: "utf8" }); };
const bg = (cmd, ...args) => spawn(...argv(cmd, args), { stdio: "ignore" });
const play = (sink, wav) => new Promise(r => bg("paplay", `--device=${sink}`, wav).once("exit", r));
const recorders = () => sys("ps", "-eo", "comm=").split("\n").map(l => l.trim()).filter(c => /^(pw-record|parec|arecord)$/.test(c));
const source = sys("pactl", "get-default-source"), callSink = sys("pactl", "get-default-sink");
assert(source && callSink && callSink !== MIC_SINK, `Tonanlage unbrauchbar: Quelle „${source}“, Senke „${callSink}“`);

const [work, profile] = [process.env.WORK || tmpdir(), tmpdir()].map(d => mkdtempSync(join(d, "tell-mt-")));
let tellPid = 0, chrome;
const cleanup = () => { if (tellPid) trySys("kill", "-9", String(tellPid)); chrome?.kill("SIGKILL"); trySys("pactl", "set-source-mute", source, "0"); for (const d of [work, profile]) rmSync(d, { recursive: true, force: true, maxRetries: 5 }); };
process.on("exit", cleanup);
for (const sig of ["SIGINT", "SIGTERM"]) process.on(sig, () => process.exit(1));

// Raumrauschen weit unter Sprache: Ein offenes Mikrofon ist nie digital still, ein stummgeschaltetes immer
const noise = join(work, "raum.wav");
{
  const n = 48000 * 150, b = Buffer.alloc(44 + n * 2);
  b.write("RIFF", 0); b.writeUInt32LE(36 + n * 2, 4); b.write("WAVEfmt ", 8); b.writeUInt32LE(16, 16); b.writeUInt16LE(1, 20); b.writeUInt16LE(1, 22);
  b.writeUInt32LE(48000, 24); b.writeUInt32LE(96000, 28); b.writeUInt16LE(2, 32); b.writeUInt16LE(16, 34); b.write("data", 36); b.writeUInt32LE(n * 2, 40);
  for (let i = 0; i < n; i++) b.writeInt16LE(Math.round((Math.random() - .5) * 60), 44 + i * 2);
  writeFileSync(noise, b);
}

const first = (p, stream, pattern) => new Promise((ok, fail) => {
  let out = "";
  const timer = setTimeout(() => fail(new Error(`keine Antwort: ${out.slice(-400)}`)), 20000);
  stream.on("data", d => { out += d; const m = out.match(pattern); if (m) { clearTimeout(timer); ok(m); } });
  p.once("exit", c => fail(new Error(`endet (${c}): ${out.slice(-400)}`)));
});
async function tell(home) {
  const p = spawn(...argv("sh", ["-c", 'echo "PID=$$"; TELL_HOME="$1" exec "$2" ui --json --no-open --port 0', "sh", home, TELL]), { stdio: ["ignore", "pipe", "inherit"] });
  p.stdout.once("data", d => { tellPid = Number(String(d).match(/PID=(\d+)/)?.[1] || 0); });
  const [, info] = await first(p, p.stdout, /(\{[\s\S]*?\n\})/);
  return JSON.parse(info);
}

chrome = spawn(CHROME, ["--headless=new", "--remote-debugging-port=0", `--user-data-dir=${profile}`, "--no-first-run", "--no-default-browser-check", "about:blank"], { stdio: ["ignore", "ignore", "pipe"] });
const devtools = new URL((await first(chrome, chrome.stderr, /(ws:\/\/\S+)/))[1]).host;
const page = (await (await fetch(`http://${devtools}/json/list`)).json()).find(t => t.type === "page");
const ws = new WebSocket(page.webSocketDebuggerUrl);
await new Promise((r, j) => { ws.onopen = r; ws.onerror = j; });
let seq = 0, viewport = "";
const waiting = new Map(), pageErrors = [];
ws.onmessage = e => {
  const m = JSON.parse(e.data);
  if (waiting.has(m.id)) { waiting.get(m.id)(m); waiting.delete(m.id); }
  if (m.method === "Runtime.exceptionThrown") pageErrors.push(m.params.exceptionDetails?.exception?.description || m.params.exceptionDetails?.text);
  if (m.method === "Runtime.consoleAPICalled" && m.params.type === "error") pageErrors.push(m.params.args.map(a => a.value ?? a.description).join(" "));
};
const cdp = (method, params = {}) => new Promise((ok, fail) => {
  waiting.set(++seq, m => m.error ? fail(new Error(`${method}: ${m.error.message}`)) : ok(m.result));
  ws.send(JSON.stringify({ id: seq, method, params }));
});
const js = async expression => {
  const r = await cdp("Runtime.evaluate", { expression, awaitPromise: true, returnByValue: true, userGesture: true });
  if (r.exceptionDetails) throw new Error(`${expression}: ${r.exceptionDetails.exception?.description || r.exceptionDetails.text}`);
  return r.result.value;
};
async function until(expr, what, ms = 10000) {
  for (const end = Date.now() + ms; !(await js(expr)); await sleep(50)) {
    if (Date.now() > end) throw new Error(`nach ${ms} ms nicht eingetreten: ${what}\n${await js("document.body.innerText.slice(0, 900)")}`);
  }
}
async function click(sel, text = "") {
  const at = await js(`(() => { const n = [...document.querySelectorAll(${JSON.stringify(sel)})].find(n => n.textContent.includes(${JSON.stringify(text)}) && n.getClientRects().length); if (!n) return null; n.scrollIntoView({ block: "center" }); const r = n.getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2]; })()`);
  assert(at, `nicht sichtbar: ${sel} „${text}“`);
  for (const type of ["mousePressed", "mouseReleased"]) await cdp("Input.dispatchMouseEvent", { type, x: at[0], y: at[1], button: "left", clickCount: 1 });
}
async function shot(name) {
  const wide = await js("document.documentElement.scrollWidth - innerWidth");
  assert(wide <= 1, `${name}: ${wide} px seitlicher Überlauf`);
  if (!process.env.SHOTS) return;
  mkdirSync(process.env.SHOTS, { recursive: true });
  const { data } = await cdp("Page.captureScreenshot", { format: "png" });
  writeFileSync(join(process.env.SHOTS, `${name}-${viewport}.png`), Buffer.from(data, "base64"));
}
const post = (path, body) => js(`fetch(${JSON.stringify(path)}, { method: "POST", headers: { "Content-Type": "application/json", "X-Tell-Token": TOKEN }, body: ${JSON.stringify(JSON.stringify(body))} }).then(r => r.status)`);
const warning = `(document.querySelector(".track-warning")?.textContent || "")`;
const words = s => new Set(s.toLowerCase().match(/\p{L}{4,}/gu));

async function meeting(home, mode, spoken) {
  const { url, token } = await tell(home);
  await cdp("Page.navigate", { url: `${url.split("#")[0]}#/meetings` });
  await until(`document.readyState === "complete" && typeof S === "object" && !!S.status`, "Oberfläche geladen");
  await js(`globalThis.TOKEN = ${JSON.stringify(token)}`);

  await until(`document.querySelector(".empty .t")?.textContent === "Noch keine Meetings"`, "leere Liste");
  await shot("1-leer");

  await click(".head .btn.primary", "Neues Meeting");
  await until(`!!document.querySelector(".seg[aria-label=Aufnahmeart]")`, "Entwurf");
  await click(".seg[aria-label=Speicherort] button", "Nur auf diesem Gerät");
  await click(".seg[aria-label=Aufnahmeart] button", mode === "text" ? "Nur Text" : "Mit lokalem Audio");
  await click(".title-in");
  await cdp("Input.insertText", { text: "Angebot durchgehen" });
  assert(await post("/api/meetings/start", { mode, privacy: "local" }) === 400, "Server startet ohne Einverständnis");
  await click(".mt-top .btn.primary", "Starten");
  await until(`document.querySelector("dialog.consent-dlg")?.open`, "Einverständnis-Dialog");
  await click("dialog.consent-dlg .btn.primary");
  assert(await js(`document.querySelector("dialog.consent-dlg").open && document.querySelector("dialog.consent-dlg").innerText.includes("§ 201 StGB")`), "Start ohne Haken möglich");
  assert(!recorders().length, "Mikrofon vor dem Einverständnis offen");
  await click("dialog.consent-dlg .chk");
  await until(`!document.querySelector("dialog.consent-dlg .btn.primary").disabled`, "Starten nach dem Haken frei");
  await sleep(300); // Überblendung des Hakens
  await shot("2-einverstaendnis");
  await click("dialog.consent-dlg .btn.primary", "Starten");
  await until(`document.querySelector(".mt-top .btn.primary").textContent === "Stoppen"`, "läuft");
  const id = await js(`GET("/api/meetings").then(r => r.active.id)`);
  await until(`GET("/api/meetings").then(r => r.active.tracks.mic.health === "ok" && !r.active.warning)`, "beide Spuren ohne Hinweis");
  assert(recorders().length === 2, `zwei Aufnahmen erwartet: ${recorders()}`);

  // Beide sprechen, erst nacheinander, dann gleichzeitig
  await play(MIC_SINK, MIC_WAV);
  await play(callSink, CALL_WAV);
  await Promise.all([play(MIC_SINK, MIC_WAV), play(callSink, CALL_WAV)]);
  const who = `[...document.querySelectorAll(".mt-tx .who")].map(w => w.firstChild.textContent)`;
  await until(`${who}.includes("Ich") && ${who}.includes("Gegenüber")`, "„Ich“ und „Gegenüber“ live", 40000);
  await click(".paper");
  await cdp("Input.insertText", { text: "Preis bis Freitag klären" });
  // Marker, während beide noch einmal sprechen: So sind auch die Pegel im Bild
  const talking = Promise.all([play(MIC_SINK, MIC_WAV), play(callSink, CALL_WAV)]);
  await until(`["mic", "system"].every(t => document.querySelector('[data-track=' + t + '] i.on'))`, "Pegel beider Spuren");
  await click(".mt-bar button", "Wichtiger Moment");
  await until(`GET("/api/meetings").then(r => r.active.markers?.length === 1)`, "Marker");
  assert(await js(`${warning} === ""`), `Warnung ohne Anlass: ${await js(warning)}`);
  assert(await post(`/api/meetings/${id}/privacy`, { privacy: "standard" }) === 409, "Speicherort im Meeting änderbar");
  await shot("3-live-marker");
  await talking;

  sys("pactl", "set-source-mute", source, "1");
  const muted = Date.now();
  await until(`/^Mikrofon ist seit \\d+ s stumm/.test(${warning})`, "Warnung bei stummem Mikrofon", 6000);
  const after = Date.now() - muted;
  assert(after > 1900 && after < 4000, `Warnung nach ${after} ms`);
  await shot("4-stumm-warnung");
  sys("pactl", "set-source-mute", source, "0");
  await until(`${warning} === ""`, "Warnung weg", 6000);

  await click(".mt-top .btn.primary", "Stoppen");
  await until(`document.querySelector(".mt-top .btn.primary").textContent === "Export gesperrt"`, "fertige Ansicht mit gesperrtem Export", 60000);
  assert(!recorders().length, `Aufnahme läuft nach dem Stopp weiter: ${recorders()}`);
  const done = await js(`GET("/api/meetings/${id}").then(r => r.meeting)`);
  if (await js(`document.querySelector(".mt-tx").inert`)) await click(".mt-bar button[aria-label^=Transkript]"); // schmal zugeklappt
  await until(`!document.querySelector(".mt-tx").inert && document.querySelector(".mt-tx").innerText.includes(${JSON.stringify(done.segments[0].text.slice(0, 12))})`, "Transkript sichtbar");
  await sleep(400); // Klappt weich auf
  await shot("5-detail");
  for (const [speaker, own, other] of [["you", spoken.mic, spoken.call], ["them", spoken.call, spoken.mic]]) {
    const heard = words(done.segments.filter(s => s.speaker === speaker).map(s => s.text).join(" "));
    assert([...own].filter(w => heard.has(w)).length >= own.size / 2, `${speaker}: Text fehlt: ${[...heard]}`);
    assert(![...other].some(w => heard.has(w) && !own.has(w)), `${speaker}: Text der anderen Spur: ${[...heard]}`);
  }
  assert(done.notes.some(n => n.text === "Preis bis Freitag klären") && done.markers.length === 1 && done.privacy === "local", "Notiz, Marker oder Speicherort fehlt");
  assert(await post(`/api/meetings/${id}/privacy`, { privacy: "standard" }) === 403, "Speicherort nachträglich änderbar");
  const files = readdirSync(home, { recursive: true }).filter(f => /\.(wav|pcm|raw|flac|ogg)/.test(f));
  assert(mode === "text" ? !files.length : files.length === 2 && files.every(f => /(mic|system)\//.test(f)), `Ton auf der Platte (${mode}): ${files}`);
  trySys("kill", "-9", String(tellPid));
  tellPid = 0;
  return `Warnung nach ${after} ms, ${done.segments.length} Blöcke, ${files.length} Tondateien`;
}

let failed = 0;
await cdp("Runtime.enable");
await cdp("Page.enable");
await cdp("Emulation.setFocusEmulationEnabled", { enabled: true });
const room = bg("paplay", `--device=${MIC_SINK}`, noise);
for (const [width, height, mode] of [[1280, 800, "text"], [390, 844, "audio"]]) {
  viewport = `${width}x${height}`;
  await cdp("Emulation.setDeviceMetricsOverride", { width, height, deviceScaleFactor: 1, mobile: width < 500 });
  const home = join(work, viewport), errors = pageErrors.length;
  mkdirSync(home);
  writeFileSync(join(home, "config.json"), JSON.stringify({ "model-dir": MODEL }));
  // Was das Modell aus den Dateien selbst liest, ist der Maßstab für die Zuordnung
  const read = wav => words(JSON.parse(sys("env", `TELL_HOME=${home}`, TELL, "transcribe", "--json", wav)).text);
  try {
    const result = await meeting(home, mode, { mic: read(MIC_WAV), call: read(CALL_WAV) });
    assert(pageErrors.length === errors, `Seitenfehler: ${pageErrors.slice(errors).join(" | ")}`);
    console.log(`ok   ${viewport} ${mode}: ${result}`);
  } catch (e) {
    failed++;
    console.log(`FAIL ${viewport} ${mode}\n     ${e.message.replaceAll("\n", "\n     ")}`);
    if (tellPid) trySys("kill", "-9", String(tellPid));
    tellPid = 0;
  }
}
room.kill();
trySys("pkill", "-f", noise);
console.log(failed ? `${failed} fehlgeschlagen` : "alle grün");
process.exit(failed ? 1 : 0);
