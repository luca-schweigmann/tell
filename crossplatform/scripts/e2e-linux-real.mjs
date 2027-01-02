#!/usr/bin/env node
/* Echter Linux-Durchlauf ohne Attrappen: `tell daemon` mit echtem Parakeet-Modell, `tell ui`, echter Unix-Socket, echte
   Dateien, echte X11-Zwischenablage in Xvfb, echtes Chrome. Einmal in Desktop- und einmal in Mobilgröße, je mit frischem
   Datenordner. Es gibt genau einen Ersatz: das Mikrofon. `arecord` spielt hier WAV-Dateien in Echtzeit ab, denn ein
   Prüfrechner hat keins und niemand spricht hinein. `xdg-open` schreibt nur den Einmal-Link mit, geöffnet wird er in Chrome.

     node crossplatform/scripts/e2e-linux-real.mjs --linux-bin <tell, gebaut mit --features sherpa> \
       --model <parakeet-tdt-0.6b-v3-int8> --wav a.wav --wav b.wav [--shots <Ordner>]

   Braucht Xvfb, xclip und Chrome. `xdotool` darf fehlen: ohne Zielfeld endet jedes Diktat als Rettungskarte. */
import { spawn, execFileSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, renameSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { createConnection } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const all = name => process.argv.flatMap((a, i) => a === name ? [process.argv[i + 1]] : []);
const [BIN] = all("--linux-bin"), [MODEL] = all("--model"), WAVS = all("--wav"), [SHOTS] = all("--shots");
if (!BIN || !MODEL || WAVS.length < 2) { console.error("Aufruf: --linux-bin <tell> --model <Ordner> --wav a.wav --wav b.wav [--shots <Ordner>]"); process.exit(2); }
const CHROME = process.env.CHROME_BIN || "/usr/bin/google-chrome";
const VIEWS = [
  { name: "desktop", width: 1280, height: 800, deviceScaleFactor: 1, mobile: false },
  { name: "mobile", width: 390, height: 844, deviceScaleFactor: 3, mobile: true },
];
const sleep = ms => new Promise(r => setTimeout(r, ms));
let count = 0, failed = 0;
function check(name, ok, detail = "") {
  count++;
  if (!ok) failed++;
  console.log(`${ok ? "PASS" : "FAIL"} ${name}${detail ? ` (${detail})` : ""}`);
}
async function until(what, fn, timeout = 8000) {
  for (const end = Date.now() + timeout; Date.now() < end; await sleep(40)) {
    const v = await fn();
    if (v) return v;
  }
  throw new Error(`Zeit abgelaufen: ${what}`);
}

/* 16 Bit mono, beliebige Rate → 16 kHz roh, wie `arecord -t raw` */
function pcm16k(file) {
  const b = readFileSync(file);
  let rate = 0, at = 12;
  while (b.toString("latin1", at, at + 4) !== "data") {
    if (b.toString("latin1", at, at + 4) === "fmt ") {
      if (b.readUInt16LE(at + 10) !== 1 || b.readUInt16LE(at + 22) !== 16) throw new Error(`${file}: 16 Bit mono erwartet`);
      rate = b.readUInt32LE(at + 12);
    }
    at += 8 + b.readUInt32LE(at + 4);
  }
  const frames = Math.min(b.readUInt32LE(at + 4), b.length - at - 8) >> 1, sample = i => b.readInt16LE(at + 8 + 2 * Math.min(i, frames - 1));
  const out = Buffer.alloc(2 * Math.floor(frames * 16000 / rate));
  for (let i = 0; i < out.length / 2; i++) {
    const x = i * rate / 16000, lo = Math.floor(x);
    out.writeInt16LE(Math.round(sample(lo) + (sample(lo + 1) - sample(lo)) * (x - lo)), 2 * i);
  }
  return out;
}
const SPEECH = WAVS.map(pcm16k);

class Chrome {
  static async start(profile, view) {
    const c = new Chrome();
    c.proc = spawn(CHROME, ["--headless=new", "--no-sandbox", "--disable-gpu", "--disable-dev-shm-usage", "--no-first-run", "--disable-extensions",
      "--disable-sync", "--disable-background-networking", "--disable-component-update", "--remote-debugging-port=0", `--user-data-dir=${profile}`, "about:blank"], { stdio: "ignore" });
    const file = join(profile, "DevToolsActivePort");
    const [port, path] = await until("Chrome", () => existsSync(file) && readFileSync(file, "utf8").includes("/") && readFileSync(file, "utf8").trim().split("\n"), 15000);
    c.ws = new WebSocket(`ws://127.0.0.1:${port}${path}`);
    c.pending = new Map(); c.id = 0; c.responses = []; c.held = null;
    c.ws.addEventListener("message", ev => c.receive(JSON.parse(ev.data)));
    await new Promise((ok, no) => { c.ws.addEventListener("open", ok, { once: true }); c.ws.addEventListener("error", no, { once: true }); });
    const { targetId } = await c.send("Target.createTarget", { url: "about:blank" }, null);
    c.session = (await c.send("Target.attachToTarget", { targetId, flatten: true }, null)).sessionId;
    for (const domain of ["Page", "Runtime", "Network"]) await c.send(`${domain}.enable`);
    const { name, ...metrics } = view;
    await c.send("Emulation.setDeviceMetricsOverride", metrics);
    return c;
  }
  receive(m) {
    if (m.id) {
      const p = this.pending.get(m.id);
      this.pending.delete(m.id);
      return m.error ? p?.no(new Error(`${p.method}: ${m.error.message}`)) : p?.ok(m.result);
    }
    if (m.method === "Network.requestWillBeSent" && m.params.redirectResponse) this.responses.push(m.params.redirectResponse);
    if (m.method === "Network.responseReceived") this.responses.push(m.params.response);
    // Nur anhalten und später unverändert weiterschicken, nie selbst beantworten
    if (m.method === "Fetch.requestPaused") this.held ? this.held.push(m.params.requestId) : this.send("Fetch.continueRequest", { requestId: m.params.requestId });
  }
  send(method, params = {}, sessionId = this.session) {
    return new Promise((ok, no) => {
      this.pending.set(++this.id, { ok, no, method });
      this.ws.send(JSON.stringify({ id: this.id, method, params, ...(sessionId ? { sessionId } : {}) }));
    });
  }
  async eval(expression) {
    const r = await this.send("Runtime.evaluate", { expression, awaitPromise: true, returnByValue: true });
    if (r.exceptionDetails) throw new Error(r.exceptionDetails.exception?.description || r.exceptionDetails.text);
    return r.result.value;
  }
  has(selector) { return until(selector, () => this.eval(`!!document.querySelector(${JSON.stringify(selector)})`)); }
  wait(expression) { return until(expression.slice(0, 90), () => this.eval(expression)); }
  /* Echter Mausklick auf den sichtbaren Mittelpunkt; `text` wählt unter mehreren Treffern */
  async click(selector, text = "") {
    const find = `[...document.querySelectorAll(${JSON.stringify(selector)})].find(e => e.textContent.includes(${JSON.stringify(text)}) && e.getClientRects().length && !e.disabled)`;
    await until(`${selector} ${text}`, () => this.eval(`(() => { const e = ${find}; e?.scrollIntoView({ block: "center" }); return !!e; })()`));
    await sleep(120);
    const { x, y } = await this.eval(`(() => { const r = ${find}.getBoundingClientRect(); return { x: r.x + r.width / 2, y: r.y + r.height / 2 }; })()`);
    for (const type of ["mousePressed", "mouseReleased"]) await this.send("Input.dispatchMouseEvent", { type, x, y, button: "left", clickCount: 1 });
  }
  async enter(selector, text) { await this.click(selector); await this.send("Input.insertText", { text }); }
  async escape() { for (const type of ["keyDown", "keyUp"]) await this.send("Input.dispatchKeyEvent", { type, key: "Escape", code: "Escape", windowsVirtualKeyCode: 27 }); }
  async hold(urls) { this.held = []; await this.send("Fetch.enable", { patterns: urls.map(urlPattern => ({ urlPattern })) }); }
  async release() {
    const held = this.held; this.held = null;
    for (const requestId of held) await this.send("Fetch.continueRequest", { requestId });
    await this.send("Fetch.disable");
  }
  async shot(name) {
    if (!SHOTS) return;
    await sleep(350);
    writeFileSync(join(SHOTS, name), Buffer.from((await this.send("Page.captureScreenshot", { format: "png" })).data, "base64"), { mode: 0o644 });
  }
}

async function journey(view) {
  const say = (name, ok, detail) => check(`${view.name} · ${name}`, ok, detail);
  const root = mkdtempSync(join(tmpdir(), "tell-real-")), home = join(root, "home"), bin = join(root, "bin"), run = join(root, "run");
  const procs = [];
  let chrome;
  try {
    for (const d of [home, bin, run, join(home, "models")]) mkdirSync(d, { mode: 0o700 });
    symlinkSync(resolve(MODEL), join(home, "models", "parakeet-tdt-0.6b-v3-int8"));
    const mic = join(root, "mic.raw"), opened = join(root, "opened");
    const tool = (name, text) => { writeFileSync(join(bin, name), text); chmodSync(join(bin, name), 0o755); };
    tool("arecord", `#!${process.execPath}
const pcm = require("fs").readFileSync(${JSON.stringify(mic)}); let sent = 0; const start = Date.now();
setInterval(() => { for (const due = (Date.now() - start) * 32; sent < due; sent += 640) {
  const block = Buffer.alloc(640); if (sent < pcm.length) pcm.copy(block, 0, sent, sent + 640); process.stdout.write(block); } }, 20);
process.stdout.on("error", () => process.exit(0));\n`);
    tool("xdg-open", `#!/bin/sh\numask 077\nprintf '%s' "$1" > '${opened}.tmp' && mv '${opened}.tmp' '${opened}'\n`);

    const x = spawn("Xvfb", ["-displayfd", "3", "-screen", "0", "1280x800x24", "-nolisten", "tcp"], { stdio: ["ignore", "ignore", "ignore", "pipe"] });
    procs.push(x);
    const display = await new Promise((ok, no) => { x.once("error", no); x.once("exit", () => no(new Error("Xvfb endete"))); x.stdio[3].once("data", d => ok(`:${String(d).trim()}`)); });
    const env = { PATH: `${bin}:${process.env.PATH}`, HOME: home, TELL_HOME: home, XDG_RUNTIME_DIR: run, DISPLAY: display, LANG: "C.UTF-8", ...(process.env.LD_LIBRARY_PATH ? { LD_LIBRARY_PATH: process.env.LD_LIBRARY_PATH } : {}) };
    const tell = (...args) => new Promise((ok, no) => {
      const p = spawn(BIN, [...args, "--json"], { env, stdio: ["ignore", "pipe", "ignore"] });
      let out = "";
      p.stdout.on("data", d => out += d);
      p.once("error", no);
      p.once("close", () => { try { ok(JSON.parse(out)); } catch { no(new Error(`tell ${args[0]}: keine JSON-Antwort`)); } });
    });
    const daemon = spawn(BIN, ["daemon"], { env, stdio: ["ignore", "ignore", "pipe"] });
    procs.push(daemon);
    let log = "";
    daemon.stderr.on("data", d => log += d);
    const service = request => new Promise((ok, no) => {
      const s = createConnection(join(run, "tell/tell.sock"));
      let line = "";
      s.on("error", no); s.on("data", d => line += d); s.on("end", () => ok(JSON.parse(line)));
      s.write(JSON.stringify(request) + "\n");
    });
    const status = await until("Dienst mit geladenem Modell", async () => {
      if (daemon.exitCode !== null) throw new Error(`tell daemon endete: ${log.slice(-400)}`);
      const s = await service({ cmd: "status" }).catch(() => null);
      return s?.model_loaded && s;
    }, 60000);
    say("echter Dienst antwortet am Unix-Socket, Modell geladen", status.ok, `Modell ${status.model}`);

    const recordings = join(home, "data/recordings");
    const files = () => existsSync(recordings) ? readdirSync(recordings).sort() : [];
    const rescue = async () => (await service({ cmd: "rescue" })).rescue;
    async function dictate(i) {
      const before = (await rescue())?.at_ms;
      writeFileSync(`${mic}.tmp`, SPEECH[i]); renameSync(`${mic}.tmp`, mic);
      const started = await tell("dictate", "start");
      if (!started.ok) throw new Error(`Diktat startet nicht: ${JSON.stringify(started)}`);
      await sleep(SPEECH[i].length / 32 + 500);
      const stopped = await tell("dictate", "stop");
      if (stopped.error?.code === "not_recording") throw new Error("Die Aufnahme brach vor dem Beenden ab");
      return until("Karte zum Diktat", async () => { const r = await rescue(); return r && r.at_ms !== before && r; }, 30000);
    }
    const first = await dictate(0), second = await dictate(1);
    const texts = files().filter(f => /^rec-[\w-]+\.txt$/.test(f)).map(f => readFileSync(join(recordings, f), "utf8"));
    say("zwei gesprochene Diktate vollständig erkannt und mit Ton auf Platte", texts.length === 2 && [first, second].every(r => texts.includes(r.text) && r.cause !== "partial") && files().filter(f => /\.(wav|flac)$/.test(f)).length === 2, texts.join(" | "));

    // Sichtbares ragt weder aus dem Fenster noch aus seinem Kasten, und die Rettungskarte lässt dem Text Platz
    const fits = async page => {
      const bad = await chrome.eval(`[...document.querySelectorAll("#view *, .toast.show")].filter(e => {
        if (!(e instanceof HTMLElement) || e.closest(".sr, .acc:not(.open), [hidden]") || !e.checkVisibility({ opacityProperty: true, visibilityProperty: true })) return false;
        const r = e.getBoundingClientRect();
        return r.width > 0 && (r.left < -1 || r.right > innerWidth + 1 || (e.clientWidth && !e.matches("input,select,textarea") && e.scrollWidth > e.clientWidth + 2) || (e.matches(".banner .lab") && r.width < 180));
      }).map(e => e.localName + "." + e.className).slice(0, 5)`);
      say(`${page}: nichts abgeschnitten`, !bad.length, bad.join(", "));
    };

    // Einmal-Link: Chrome löst ihn ein, danach gilt er nicht mehr
    const ui = spawn(BIN, ["ui", "--port", "0", "--json"], { env, stdio: ["ignore", "pipe", "ignore"] });
    procs.push(ui);
    let out = "";
    ui.stdout.on("data", d => out += d);
    const { port, token: session } = await until("tell ui", () => { try { return JSON.parse(out); } catch { return null; } });
    const link = await until("Einmal-Link", () => existsSync(opened) && readFileSync(opened, "utf8"));
    chrome = await Chrome.start(join(root, "chrome"), view);
    await chrome.send("Page.navigate", { url: link });
    await chrome.has("#view");
    const redirect = chrome.responses.find(r => r.url === link), again = await fetch(link, { redirect: "manual" });
    say("Einmal-Link: 303 in die Sitzung, zweiter Aufruf abgelehnt", redirect?.status === 303 && !link.includes(session) && await chrome.eval("location.pathname.startsWith('/session/')")
      && again.status === 401 && !again.headers.get("location") && !(await again.text()).includes(session), `${redirect?.status}, dann ${again.status}`);

    // Verlauf, Zwischenablage, Suche
    await chrome.wait('!!document.querySelector(".ob-skip") || !!document.querySelector(".h-item")');
    if (await chrome.eval('!!document.querySelector(".ob-skip")')) await chrome.click(".ob-skip");
    await chrome.click('a[data-id="verlauf"]');
    await chrome.wait('document.querySelectorAll(".h-item[data-id]").length === 2');
    const shown = await chrome.eval('[...document.querySelectorAll(".h-item .h-text")].map(e => e.textContent)');
    await chrome.has(".rescue");
    await chrome.shot(`${view.name}-verlauf.png`);
    await fits("Verlauf mit Rettungskarte");
    say("Verlauf zeigt die Texte von der Platte, die Karte das letzte Diktat", texts.every(t => shown.includes(t.trim())) && await chrome.eval('document.querySelector(".rescue-text").textContent') === second.text);
    await chrome.click(".rescue-copy");
    const clipboard = await until("Zwischenablage", () => { try { return execFileSync("xclip", ["-selection", "clipboard", "-o"], { env, encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }); } catch { return null; } });
    say("Kopieren landet in der echten X11-Zwischenablage", clipboard === second.text);
    const word = first.text.match(/\p{L}{5,}/gu).find(w => !second.text.toLowerCase().includes(w.toLowerCase()));
    await chrome.click("#findBtn");
    await chrome.has(".cmdk-list");
    await chrome.send("Input.insertText", { text: word });
    await chrome.wait(`!document.querySelector("#cg-pages") && document.querySelectorAll(".cmdk-row").length > 0 && document.querySelector(".cmdk-list").textContent.includes(${JSON.stringify(word)})`);
    await chrome.shot(`${view.name}-suche.png`);
    say("Suche findet nur das passende Diktat", !(await chrome.eval('document.querySelector(".cmdk-list").textContent')).includes(second.text.slice(0, 20)), word);
    await chrome.escape();
    await chrome.wait('!document.querySelector(".cmdk")');

    // Einstellungen
    const config = () => JSON.parse(readFileSync(join(home, "config.json"), "utf8"));
    await chrome.click('a[data-id="einstellungen"]');
    await chrome.click('.set-tabs [data-v="diktieren"]');
    const modes = [];
    for (const mode of ["hold", "toggle"]) {
      await chrome.click(`#activationMode [data-v="${mode}"]`);
      await until(`config.json: ${mode}`, () => existsSync(join(home, "config.json")) && config()["activation-mode"] === mode);
      modes.push(config()["activation-mode"]);
    }
    await chrome.click('.dict-pages [data-v="text"]');
    await chrome.click('.dict-privacy [aria-label="Ohne Verlauf"]');
    await until("config.json: incognito", () => config().incognito === true);
    await chrome.has('.dict-privacy [aria-label="Ohne Verlauf"][aria-checked=true]');
    await chrome.shot(`${view.name}-settings.png`);
    await fits("Einstellungen");
    say("Tastenmodus und Inkognito stehen in config.json", modes.join() === "hold,toggle" && config().incognito === true, `activation-mode ${config()["activation-mode"]}, incognito ${config().incognito}`);

    // Der Wettlauf: Karte A steht noch auf der Seite, da kommt Inkognito-Diktat B dazu
    const saved = files().join();
    const a = await dictate(0);
    await chrome.click('a[data-id="verlauf"]');
    await chrome.wait(`document.querySelector(".rescue-text")?.textContent === ${JSON.stringify(a.text)}`);
    const cardA = await chrome.eval('GET("/api/rescue").then(r => r.rescue.cardId)');
    await chrome.hold(["*/api/rescue", "*/api/history"]);
    const b = await dictate(1);
    say("Inkognito: beide Diktate nur im Speicher, keine neue Datei", files().join() === saved && a.text !== b.text && !a.id && !b.id);
    say("die Seite zeigt noch Karte A, der Dienst hält schon B", await chrome.eval('document.querySelector(".rescue-text").textContent') === a.text && (await rescue()).at_ms === b.at_ms);
    chrome.responses = [];
    await chrome.click(".rescue-dismiss");
    await chrome.wait(`document.querySelector(".rescue-text")?.textContent === ${JSON.stringify(b.text)}`);
    const answer = chrome.responses.find(r => r.url.endsWith("/api/rescue/dismiss"));
    await chrome.release();
    await chrome.shot(`${view.name}-rettungskarte.png`);
    await fits("Meldung zur überholten Karte");
    const kept = await rescue();
    say("Verwerfen von A: 409, Karte B erscheint und bleibt im Dienst heil", answer?.status === 409 && kept?.text === b.text && kept.at_ms === b.at_ms, `HTTP ${answer?.status}`);
    const stale = await chrome.eval(`POST("/api/history/last/insert", { id: ${JSON.stringify(cardA)} }).then(() => 200, e => e.status)`);
    const direct = await service({ cmd: "rescue_dismiss", at_ms: a.at_ms });
    say("Einfügen und Verwerfen mit der Kennung von A treffen B auch am Socket nicht", stale === 409 && direct.dismissed === false && (await rescue())?.text === b.text, `HTTP ${stale}`);
    await chrome.click(".rescue-dismiss");
    await until("Karte B verworfen", async () => !(await rescue()));
    await chrome.wait('!document.querySelector(".rescue")');
    say("Verwerfen von B erreicht den Dienst", true);

    // Wörterbuch und Snippets
    const data = name => { try { return JSON.parse(readFileSync(join(home, "data", name), "utf8")); } catch { return null; } };
    await chrome.click('a[data-id="woerter"]');
    await chrome.enter('input[aria-label="Begriff"]', "Fahrtkostenabrechnung");
    await chrome.enter('input[aria-label^="Gehört als, mit"]', "fahrt kosten");
    await chrome.click(".add button", "Hinzufügen");
    await chrome.has('.w-item[data-key="Fahrtkostenabrechnung"]');
    await chrome.shot(`${view.name}-woerterbuch.png`);
    await fits("Wörterbuch");
    const glossary = JSON.stringify(data("glossary.json"));
    say("Begriff samt Schreibweise steht in glossary.json", glossary.includes("Fahrtkostenabrechnung") && glossary.includes("fahrt kosten"));
    await chrome.click(".tabs button", "Snippets");
    await chrome.enter('input[aria-label="Auslöser"]', "Grußformel");
    await chrome.enter('.snip input[aria-label="Text"]', "Viele Grüße aus Bremen");
    await chrome.click(".snip button", "Hinzufügen");
    await chrome.wait('document.querySelector(".word-list").textContent.includes("Grußformel")');
    say("Snippet steht in snippets.json", JSON.stringify(data("snippets.json")).includes("Viele Grüße aus Bremen"));

    // Datenschutzsperre
    await chrome.eval('location.hash = "#/einstellungen/webhooks"');
    await chrome.enter('.tokens input[aria-label="Token-Name"]', "E2E");
    await chrome.click(".tokens button", "Token erstellen");
    await chrome.has("code.secret");
    const token = await chrome.eval('document.querySelector("code.secret").textContent');
    const agent = async (path, body) => {
      const r = await fetch(`http://127.0.0.1:${port}${path}`, { method: body ? "POST" : "GET", body: body && JSON.stringify(body), headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" } });
      return { status: r.status, body: await r.text() };
    };
    const both = async () => [await agent("/v1/health"), await agent("/mcp", { jsonrpc: "2.0", id: 1, method: "tools/list" })];
    const codes = list => list.map(r => r.status).join(", ");
    const open = await both();
    await chrome.send("Page.reload"); // das Token darf auf kein Bild
    const lock = 'button[aria-label="Agent-Zugriff sperren"]';
    await chrome.has(`${lock}[aria-checked=false]`);
    await chrome.click(lock);
    await chrome.has(`${lock}[aria-checked=true]:enabled`);
    const locked = await both();
    if (await chrome.eval('!!document.querySelector("code.secret")')) throw new Error("Token noch sichtbar");
    await chrome.shot(`${view.name}-datenschutzsperre.png`);
    say("Datenschutzsperre: /v1 und /mcp antworten 503 ohne Inhalt", open.every(r => r.status === 200) && locked.every(r => r.status === 503 && !/tell_|version|tools/.test(r.body)), `offen ${codes(open)}; gesperrt ${codes(locked)}`);
    await chrome.click(lock);
    await chrome.has(`${lock}[aria-checked=false]:enabled`);
    say("Entsperrt gilt dasselbe Token wieder", (await both()).every(r => r.status === 200));
    await fits("Agents");
  } catch (e) {
    await chrome?.shot(`${view.name}-fehler.png`).catch(() => {});
    say("Durchlauf ohne Abbruch", false, e.message);
  } finally {
    chrome?.ws.close();
    for (const p of [chrome?.proc, ...procs.reverse()].filter(Boolean)) {
      if (p.exitCode !== null || p.signalCode) continue;
      const gone = new Promise(r => p.once("exit", r));
      p.kill();
      await Promise.race([gone, sleep(4000).then(() => p.kill("SIGKILL"))]);
    }
    rmSync(root, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
  }
}

if (SHOTS) mkdirSync(SHOTS, { recursive: true });
const begun = Date.now();
// Nacheinander: höchstens ein Sprachmodell zur Zeit
for (const view of VIEWS) await journey(view);
console.log(`\n${count - failed}/${count} grün in ${((Date.now() - begun) / 1000).toFixed(1)} s`);
process.exit(failed ? 1 : 0);
