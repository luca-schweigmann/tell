#!/usr/bin/env node
// Browser-E2E: „Agents & Webhooks“ und „Geräte-Sync“ in der echten Oberfläche (`ui/`), ausgeliefert vom echten Rust-Server
// (`e2e_fixture_server` in `tests/agents_sync_dpapi_mbt.rs`: `Server::start`, `App`, `SyncExtension`, Relay im Speicher).
// Keine Attrappe der API. Echte Maus und Tastatur über das DevTools-Protokoll in Headless-Chrome; Node 22+.
//
//   node crossplatform/windows/tests/ui_agents_sync_e2e.mjs      (CHROME=/pfad/zu/chrome, SHOTS=<Ordner> für Bilder)
//
// Eigener Weg „Sync-Schlüssel nicht lesbar“ (1280×860, 820×600 und 393×852): gekoppelten PC beschädigen, Knöpfe des Abgleichs sind weg,
//   „Erneut prüfen“ lässt die Datei stehen und erkennt eine wieder heile, „Neu einrichten“ legt sie erst nach Rückfrage beiseite
//   (und nichts, wenn der Schlüssel inzwischen wieder lesbar ist), danach mit den alten 12 Wörtern neu gekoppelt.
//   „Allgemein“ zeigt denselben Zustand. Datei verschwunden oder Status nach dem Beiseitelegen blockiert: wahre Meldung, Knöpfe frei.
//
// Wege (je breit 1280×860 und schmal 393×852, je frisches Fixture):
//   1. Token mit Rechten anlegen: Geheimnis einmal sichtbar, Liste zeigt nur den Präfix; mit dem Token antwortet
//      `/v1/health` 200, `/v1/dictations` (Recht fehlt) 403, `/mcp` listet nur erlaubte Tools.
//   2. Agent-Zugriff sperren → 503 (ein eben angezeigtes Token-Geheimnis verschwindet dabei), wieder frei → 200.
//   3. 1-Klick-Verbinden: Claude Code und Codex (Attrappen-Programme im PATH zeichnen ihre Argumente auf), Cursor
//      (`~/.cursor/mcp.json`), T3 Code (Eintrag zum Kopieren).
//   4. Kommandozeile einrichten: `tell.cmd` entsteht.
//   5. Webhook hinzufügen (alle Ereignisse wählbar, Meeting-Ereignisse vorausgewählt, Zeile mit deutschen Namen; Secret
//      einmal sichtbar, versiegelt gespeichert), pausieren, löschen (Secret-Datei weg).
//   6. Token widerrufen → sofort 401.
//   7. Sync einrichten (12 Wörter), QR-Code und Kopplungs-Link erst auf Klick geladen, Hinweis „Tell antwortet nicht“ nie über
//      Dialog oder Suche, Hintergrund-Sync an, Schlüssel wechseln (neue 12 Wörter), Tresor leeren: Knopf erst
//      nach exakt „LEEREN“ aktiv, danach ist der Sync aus.
//   8. Auf der Platte: Token-Speicher, Webhook-Secrets und Sync-Kopplung versiegelt, kein Geheimnis im Klartext.
//   Kein seitlicher Überlauf, 0 Seitenfehler. Das Fixture endet regulär (stdin zu).
import { spawn, execFileSync } from "node:child_process";
import { mkdtempSync, mkdirSync, rmSync, existsSync, writeFileSync, readFileSync, readdirSync, statSync, chmodSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const crate = resolve(here, "..");
const CHROME = process.env.CHROME || ["google-chrome", "chromium", "chromium-browser"].find(c => ["/usr/bin", "/usr/local/bin"].some(d => existsSync(join(d, c)))) || "google-chrome";
const procs = [];
const scratch = mkdtempSync(join(tmpdir(), "tell-agents-e2e-"));
const profile = join(scratch, "chrome");
const killAll = () => { for (const p of procs) { if (p.exitCode !== null || p.signalCode !== null) continue; try { process.kill(-p.pid, "SIGKILL"); } catch {} try { p.kill("SIGKILL"); } catch {} } };
// Dieselbe Datei als Nebenlauf: ein einzelner Weg in einem eigenen Fenster des Chrome, das der Hauptlauf gestartet hat
const side = process.argv[2] ? JSON.parse(process.argv[2]) : null;
const sides = [];
const cleanup = () => { for (const p of sides) p.kill(); killAll(); try { rmSync(scratch, { recursive: true, force: true, maxRetries: 5 }); } catch {} };
process.on("exit", cleanup);
for (const sig of ["SIGINT", "SIGTERM"]) process.on(sig, () => { cleanup(); process.exit(sig === "SIGINT" ? 130 : 143); });
const sleep = ms => new Promise(r => setTimeout(r, ms));
const exited = p => p.exitCode !== null || p.signalCode !== null;
const assert = (c, msg) => { if (!c) throw new Error(msg); };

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

// Testbinary einmal bauen; gestartet wird es direkt, damit PATH und HOME nur für das Fixture gelten
const build = side ? "" : process.env.TELL_E2E_BUILD ? readFileSync(process.env.TELL_E2E_BUILD, "utf8") : execFileSync("cargo", ["test", "--test", "agents_sync_dpapi_mbt", "--no-run", "--message-format=json"], { cwd: crate, encoding: "utf8", maxBuffer: 64 << 20, stdio: ["ignore", "pipe", "inherit"] });
const testExe = side?.testExe ?? build.split("\n").filter(Boolean).map(l => { try { return JSON.parse(l); } catch { return null; } }).find(m => m && m.reason === "compiler-artifact" && m.target?.name === "agents_sync_dpapi_mbt" && m.executable)?.executable;
assert(testExe, "Testbinary agents_sync_dpapi_mbt nicht gefunden");

async function fixture(label) {
  const home = join(scratch, `home-${label}`);
  const bin = join(scratch, `bin-${label}`);
  mkdirSync(home, { recursive: true }); mkdirSync(bin, { recursive: true });
  // Attrappen: echte Agent-CLIs laufen nie, die Argumente landen in einer Datei
  for (const name of ["claude", "codex"]) {
    const f = join(bin, name);
    writeFileSync(f, `#!/bin/sh\nprintf '%s\\n' "$*" >> "${join(home, name + ".args")}"\n`);
    chmodSync(f, 0o755);
  }
  const env = { ...process.env, HOME: home, PATH: `${bin}:/usr/bin:/bin` };
  delete env.USERPROFILE;
  const { p, m } = await launch(testExe, ["--ignored", "--exact", "e2e_fixture_server", "--nocapture"], /(\{"[a-zA-Z]+":[^\n]*\})/, 60_000, { env, cwd: home });
  const info = JSON.parse(m[1]);
  const stop = async () => {
    if (exited(p)) return true;
    const done = new Promise(r => p.once("exit", () => r(true)));
    try { p.stdin.end(); } catch {}
    return Promise.race([done, sleep(3000).then(() => false)]);
  };
  return { ...info, userHome: home, stop };
}

async function browser() {
  const { m: wsMatch } = await launch(CHROME, ["--headless=new", "--remote-debugging-port=0", `--user-data-dir=${profile}`, "--no-first-run", "--no-default-browser-check", "--window-size=1280,860", "about:blank"], /(ws:\/\/\S+)/, 20000);
  const devtools = new URL(wsMatch[1]).host;
  return (await (await fetch(`http://${devtools}/json/list`)).json()).find(t => t.type === "page").webSocketDebuggerUrl;
}
const page = side?.page ?? await browser();
const ws = new WebSocket(page);
await new Promise((r, j) => { ws.onopen = r; ws.onerror = j; });
let seq = 0;
const waiting = new Map();
const pageErrors = [];
ws.onmessage = e => {
  const m = JSON.parse(e.data);
  if (m.id && waiting.has(m.id)) { waiting.get(m.id)(m); waiting.delete(m.id); return; }
  // Netzausfall nur für den Statusabruf (`GET /api/sync`), das Löschen erreicht den echten Server
  if (m.method === "Fetch.requestPaused") {
    const { requestId, request } = m.params, lost = request.method === "GET" && new URL(request.url).pathname === "/api/sync";
    cdp(lost ? "Fetch.failRequest" : "Fetch.continueRequest", { requestId, ...(lost ? { errorReason: "ConnectionFailed" } : {}) }).catch(() => {});
  }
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
const js = async expr => {
  const r = await cdp("Runtime.evaluate", { expression: expr, awaitPromise: true, returnByValue: true });
  if (r.exceptionDetails) throw new Error(`${expr}: ${r.exceptionDetails.exception?.description || r.exceptionDetails.text}`);
  return r.result.value;
};
async function until(expr, what, ms = 10000) {
  const end = Date.now() + ms;
  for (;;) {
    if (await js(expr)) return;
    if (Date.now() > end) throw new Error(`Zeitgrenze ${ms} ms: ${what}\n  Hinweis: ${await js(`document.querySelector("#toast")?.textContent`)}`);
    await sleep(80);
  }
}
// Element per Ausdruck finden, in den Blick holen und mit der echten Maus klicken
const byText = (sel, text) => `[...document.querySelectorAll(${JSON.stringify(sel)})].find(n => n.textContent.trim() === ${JSON.stringify(text)})`;
const bySel = sel => `document.querySelector(${JSON.stringify(sel)})`;
async function click(expr, what) {
  // Erst klicken, wenn das Ziel nach dem Scrollen zweimal an derselben Stelle steht (Scrollen und Umbau sind fertig)
  // und dort wirklich oben liegt: Ein aufklappendes .acc schneidet seinen Inhalt noch ab, obwohl dessen Maße schon stimmen
  const where = `(() => { const n = ${expr}; if (!n || n.disabled) return null; n.scrollIntoView({ block: "center", behavior: "instant" }); const r = n.getBoundingClientRect(); if (!r.width || !r.height) return null; const x = r.left + r.width / 2, y = r.top + r.height / 2; const hit = document.elementFromPoint(x, y); return hit && n.contains(hit) ? [x, y] : null; })()`;
  let box = null, last = null;
  const end = Date.now() + 5000;
  while (Date.now() < end) {
    box = await js(where);
    if (box && last && box[0] === last[0] && box[1] === last[1]) break;
    last = box; box = null;
    await sleep(100);
  }
  if (!box) throw new Error(`nicht klickbar: ${what}`);
  for (const type of ["mousePressed", "mouseReleased"]) await cdp("Input.dispatchMouseEvent", { type, x: box[0], y: box[1], button: "left", clickCount: 1 });
}
async function type(expr, what, text) {
  await click(expr, what);
  await js(`(() => { const n = ${expr}; n.select?.(); return true; })()`);
  await cdp("Input.insertText", { text });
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
const agentCall = (f, path, token, body) => fetch(f.api + path, {
  method: body ? "POST" : "GET",
  headers: { ...(token ? { Authorization: `Bearer ${token}` } : {}), ...(body ? { "Content-Type": "application/json" } : {}) },
  body: body ? JSON.stringify(body) : undefined,
});
const status = async (f, path, token) => (await agentCall(f, path, token)).status;
const agents = () => js(`GET("/api/agents")`);
function walk(dir) {
  return readdirSync(dir).flatMap(n => { const p = join(dir, n); return statSync(p).isDirectory() ? walk(p) : [p]; });
}
const MAGIC = "TELLSEAL1\n";

async function run(f) {
  const secrets = [];
  const settings = f.ui + "#/einstellungen/webhooks";
  await open(settings);
  await until(`!!${bySel(`[aria-label="Token-Name"]`)}`, "Agents-Seite");
  await noOverflow("Agents-Seite");

  // 1. Token mit Rechten
  await type(bySel(`[aria-label="Token-Name"]`), "Token-Name", "E2E Agent");
  const dictBox = bySel(`[aria-label="Rechte des Tokens"] input[value="read:dictations"]`);
  assert(await js(`${dictBox}.checked === false`), "read:dictations ist nicht vorausgewählt");
  assert(await js(`${bySel(`[aria-label="Rechte des Tokens"] input[value="mcp"]`)}.checked`), "mcp vorausgewählt");
  await click(byText("button", "Token erstellen"), "Token erstellen");
  await until(`/^tell_[0-9a-f]{16}\\.[0-9a-f]{64}$/.test(${bySel(`[aria-label="Neues Token"] code.secret`)}?.textContent || "")`, "Neues Token einmal sichtbar");
  const token = await js(`${bySel(`[aria-label="Neues Token"] code.secret`)}.textContent`);
  secrets.push(token.split(".")[1]);
  const row = await js(`${bySel(".row.token")}.textContent`);
  assert(row.includes("E2E Agent") && row.includes(`${token.slice(0, 13)}…`) && !row.includes("……") && !row.includes(token.split(".")[1]), `Zeile zeigt nur Präfix: ${row}`);
  await shot("token-created");
  assert(await status(f, "/v1/health", token) === 200, "Health mit Token 200");
  assert(await status(f, "/v1/meetings", token) === 200, "Meetings mit read:meetings 200");
  assert(await status(f, "/v1/dictations", token) === 403, "Diktate ohne read:dictations 403");
  assert(await status(f, "/v1/health", token.slice(0, -1) + (token.endsWith("0") ? "1" : "0")) === 401, "verfälschtes Token 401");
  const list = await (await agentCall(f, "/mcp", token, { jsonrpc: "2.0", id: 1, method: "tools/list" })).json();
  const names = list.result.tools.map(t => t.name);
  assert(names.includes("tell_list_meetings") && names.includes("tell_search") && !names.includes("tell_add_note") && !names.includes("tell_list_history"), `MCP zeigt nur erlaubte Tools: ${names}`);
  await cdp("Page.reload", { ignoreCache: true });
  await until(`document.readyState === "complete" && typeof S === "object" && !!S.status && !!${bySel(".row.token")}`, "Tokenliste nach Neuladen");
  assert(!(await js(`document.body.innerText.includes(${JSON.stringify(token.split(".")[1])})`)), "Geheimnis nach dem Neuladen nicht mehr sichtbar");

  // 2. Sperre (ein frisch angezeigtes Geheimnis verschwindet mit der nächsten Aktion)
  await type(bySel(`[aria-label="Token-Name"]`), "Token-Name", "E2E Zwei");
  await click(byText("button", "Token erstellen"), "zweites Token erstellen");
  await until(`/^tell_/.test(${bySel(`[aria-label="Neues Token"] code.secret`)}?.textContent || "")`, "zweites Token einmal sichtbar");
  const second = await js(`${bySel(`[aria-label="Neues Token"] code.secret`)}.textContent`);
  secrets.push(second.split(".")[1]);
  await click(bySel(`[aria-label="Agent-Zugriff sperren"]`), "Sperre");
  await until(`${bySel(`[aria-label="Agent-Zugriff sperren"]`)}?.getAttribute("aria-checked") === "true" && document.body.innerText.includes("antworten mit 503")`, "Sperre an");
  assert(!(await js(`!!${bySel(`[aria-label="Neues Token"]`)} || document.body.innerText.includes(${JSON.stringify(second.split(".")[1])})`)), "Geheimnis nach dem Sperren nicht mehr sichtbar");
  assert(await status(f, "/v1/health", token) === 503, "gesperrt 503");
  await click(bySel(`[aria-label="Agent-Zugriff sperren"]`), "Sperre aus");
  // Der Schalter kippt sofort; erst load() baut die Seite neu auf und würde einen früheren Klick auf „Verbinden“ verschlucken
  await until(`${bySel(`[aria-label="Agent-Zugriff sperren"]`)}?.getAttribute("aria-checked") === "false" && !document.body.innerText.includes("antworten mit 503")`, "Sperre aus");
  assert(await status(f, "/v1/health", token) === 200, "wieder frei 200");

  // 3. Verbinden
  for (const c of ["claude", "codex"]) {
    await click(bySel(`[data-client="${c}"]`), `${c} verbinden`);
    await until(`(() => { const s = ${bySel(`[data-client="${c}"]`)}.closest(".row").nextElementSibling.textContent; return s.length > 0; })()`, `${c} meldet sich`, 20000);
    const args = readFileSync(join(f.userHome, `${c}.args`), "utf8");
    assert(/mcp add .*tell -- .+ mcp/.test(args), `${c} bekam „mcp add … tell -- <exe> mcp“: ${args}`);
    assert(!args.includes("tell_"), `${c} bekam kein Token`);
  }
  await click(bySel(`[data-client="cursor"]`), "Cursor verbinden");
  await until(`${bySel(`[data-client="cursor"]`)}.closest(".row").nextElementSibling.textContent.length > 0`, "Cursor meldet sich");
  const cursor = JSON.parse(readFileSync(join(f.userHome, ".cursor", "mcp.json"), "utf8"));
  assert(cursor.mcpServers?.tell?.args?.[0] === "mcp", `Cursor-Eintrag: ${JSON.stringify(cursor)}`);
  await click(bySel(`[data-client="t3"]`), "T3 Code verbinden");
  await until(`${bySel(`[data-client="t3"]`)}.closest(".row").nextElementSibling.querySelector("pre")?.textContent.includes("tell")`, "T3-Eintrag zum Kopieren");
  await noOverflow("Verbinden");
  await shot("connect");

  // 4. Kommandozeile
  await click(bySel(`[aria-label="Kommandozeile einrichten"]`), "Kommandozeile einrichten");
  await until(`document.body.innerText.includes("Eingerichtet")`, "Kommandozeile eingerichtet", 15000);
  const shim = join(f.cliDir, "tell.cmd");
  assert(existsSync(shim), "tell.cmd angelegt");
  rmSync(shim); try { rmSync(f.cliDir); } catch {}

  // 5. Webhook
  const offered = await js(`[...${bySel(`[aria-label="Ereignisse"]`)}.querySelectorAll("input")].map(i => i.value + ":" + i.checked).join(" ")`);
  assert(offered === "meeting.started:true meeting.completed:true transcript.ready:true meeting.failed:false dictation.created:false clip.created:false", `Ereignisse und Vorauswahl: ${offered}`);
  await type(bySel(`[aria-label="Webhook-Adresse"]`), "Webhook-Adresse", "http://127.0.0.1:9/tell-e2e");
  await click(byText("button", "Webhook hinzufügen"), "Webhook hinzufügen");
  await until(`(${bySel(`[aria-label="Signatur-Secret"] code.secret`)}?.textContent || "").length >= 32`, "Signatur-Secret einmal sichtbar");
  const hookSecret = await js(`${bySel(`[aria-label="Signatur-Secret"] code.secret`)}.textContent`);
  secrets.push(hookSecret.replace(/^whsec_/, ""));
  const hookId = await js(`${bySel(".row.hook")}.dataset.hook`);
  const hookRow = await js(`${bySel(".row.hook")}.textContent`);
  assert(hookRow.includes("Meeting gestartet, Meeting beendet, Meeting transkribiert") && !hookRow.includes("meeting.started"), `Webhook-Zeile mit deutschen Ereignisnamen: ${hookRow}`);
  const secretFiles = () => existsSync(join(f.home, "webhook-secrets")) ? readdirSync(join(f.home, "webhook-secrets")) : [];
  assert(secretFiles().length === 1, `eine Secret-Datei: ${secretFiles()}`);
  const toggle = bySel(`[aria-label="Webhook http://127.0.0.1:9/tell-e2e aktiv"]`);
  assert(await js(`${toggle}.getAttribute("aria-checked")`) === "true", "neuer Webhook aktiv");
  await click(toggle, "Webhook pausieren");
  await until(`GET("/api/agents").then(a => a.webhooks.find(w => w.id === ${JSON.stringify(hookId)})?.enabled === false)`, "Webhook pausiert gespeichert");
  await shot("webhook");
  await click(bySel(`[aria-label="Webhook http://127.0.0.1:9/tell-e2e löschen"]`), "Webhook löschen");
  await click(byText("dialog button", "Löschen"), "Löschen bestätigen");
  await until(`!${bySel(".row.hook")}`, "Webhook-Zeile weg");
  assert((await agents()).webhooks.length === 0, "Webhook gelöscht");
  assert(secretFiles().length === 0, `Secret-Datei weg: ${secretFiles()}`);

  // 6. Widerruf
  await click(bySel(`[aria-label="Token E2E Agent widerrufen"]`), "Token widerrufen");
  await click(byText("dialog button", "Widerrufen"), "Widerruf bestätigen");
  await until(`!document.body.innerText.includes("E2E Agent")`, "erste Tokenzeile weg");
  await click(bySel(`[aria-label="Token E2E Zwei widerrufen"]`), "zweites Token widerrufen");
  await click(byText("dialog button", "Widerrufen"), "zweiten Widerruf bestätigen");
  await until(`!${bySel(".row.token")}`, "Tokenzeilen weg");
  assert(await status(f, "/v1/health", token) === 401, "widerrufen 401");

  // 7. Sync
  await open(f.ui + "#/sync");
  await click(byText("button", "Neuen Sync starten"), "Neuen Sync starten");
  await until(`document.querySelectorAll("dialog .words > div").length === 12`, "12 Wörter", 15000);
  const words1 = await js(`[...document.querySelectorAll("dialog .words > div")].map(n => n.lastChild.textContent).join(" ")`);
  await click(byText("dialog button", "Ich habe sie gesichert"), "Wörter gesichert");
  await until(`!!${bySel(".status-card")}`, "Sync eingerichtet", 15000);
  // Neu eingerichtet gleicht Tell im Hintergrund ab; aus und wieder an, jeweils gespeichert
  const bg = bySel(`[aria-label="Im Hintergrund abgleichen"]`);
  await until(`${bg}?.getAttribute("aria-checked") === "true"`, "Hintergrund-Sync ist Standard");
  for (const want of [false, true]) {
    await click(bg, "Hintergrund-Sync");
    await until(`GET("/api/sync").then(s => s.background === ${want})`, `Hintergrund-Sync ${want} gespeichert`);
    await until(`${bg}?.getAttribute("aria-checked") === "${want}" && !${bg}.disabled`, `Schalter ${want}`);
  }
  await noOverflow("Sync an");
  await shot("sync-on");

  // Kopplungsdaten: vor dem Klick nie geladen und nie im Status, danach QR-Code und Link mit genau diesen Wörtern
  const asked = () => js(`performance.getEntriesByType("resource").filter(r => new URL(r.name).pathname === "/api/sync/pairing").length`);
  const link = "tell-sync://v1/" + words1.replaceAll(" ", "-");
  const quiet = JSON.stringify(await js(`GET("/api/sync")`));
  assert(!quiet.includes("tell-sync:") && !quiet.includes(words1) && !/pairingUri|qrSvg/.test(quiet), "Status enthält Kopplungsdaten");
  assert(await asked() === 0 && !(await js(`!!${bySel("#addDevicePanel .qr")}`)), "Kopplungsdaten ohne Klick geladen");
  const add = bySel(`[aria-controls="addDevicePanel"]`);
  await click(add, "Gerät hinzufügen");
  await until(`${bySel("#addDevicePanel .qr svg")}?.getBoundingClientRect().height > 100`, "QR-Code sichtbar");
  assert(await asked() === 1, "genau eine Anfrage nach den Kopplungsdaten");
  await sleep(300);   // Aufklappen
  await noOverflow("QR-Code");
  await shot("sync-qr");
  await cdp("Browser.grantPermissions", { permissions: ["clipboardReadWrite", "clipboardSanitizedWrite"] });
  await click(byText("#addDevicePanel button", "Kopplungs-Link kopieren"), "Kopplungs-Link kopieren");
  await until(`navigator.clipboard.readText().then(t => t.startsWith(${JSON.stringify(link)}))`, "Kopplungs-Link in der Zwischenablage");
  await js(`navigator.clipboard.writeText("")`);
  await click(add, "Code ausblenden");
  await until(`!${bySel("#addDevicePanel .qr")} && ${add}.getAttribute("aria-expanded") === "false"`, "QR-Code wieder weg");

  // Hinweis „Tell antwortet gerade nicht“: über der Seite, unter Suche und Dialog. Gemessen wird, was in seiner Mitte oben liegt.
  const above = open => js(`(() => {
    setOffline(true);
    try {
      const undo = (${open})(), r = document.querySelector("#offline").getBoundingClientRect();
      const top = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
      undo();
      return top.closest("#offline, .cmdk, .ob, dialog")?.tagName + "." + (top.closest("#offline, .cmdk, .ob, dialog")?.className || "");
    } finally { setOffline(false); }
  })()`);
  const layers = {
    Seite: await above(`() => () => {}`),
    Einführung: await above(`() => { const n = el("div", { class: "ob" }); document.body.append(n); return () => n.remove(); }`),
    Suche: await above(`() => { openSearch(); return closeSearch; }`),
    Dialog: await above(`() => { const d = el("dialog"); document.body.append(d); d.showModal(); return () => d.remove(); }`),
  };
  assert(JSON.stringify(Object.values(layers)) === JSON.stringify(["DIV.offline", "DIV.offline", "DIV.cmdk", "DIALOG."]), `Ebenen: ${JSON.stringify(layers)}`);

  await click(bySel("button.disclose"), "Erweitert");
  await js(`window.vorher = ${bySel("button.disclose")}, true`);
  await click(byText("button", "Schlüssel wechseln …"), "Schlüssel wechseln");
  await click(byText("dialog button", "Schlüssel wechseln"), "Wechsel bestätigen");
  await until(`document.querySelectorAll("dialog .words > div").length === 12`, "neue 12 Wörter", 15000);
  const words2 = await js(`[...document.querySelectorAll("dialog .words > div")].map(n => n.lastChild.textContent).join(" ")`);
  assert(words2 !== words1, "neue Wörter nach dem Wechsel");
  await click(byText("dialog button", "Ich habe sie gesichert"), "neue Wörter gesichert");
  await until(`!document.querySelector("dialog") && document.querySelector("#toast")?.textContent.includes("Neuer Schlüssel aktiv")`, "Dialog zu, neuer Schlüssel aktiv");
  // Die Seite baut sich nach dem Wechsel mehrmals neu auf, auch hinter dem Dialog. „Erweitert“ bleibt dabei offen.
  await until(`(n => n && n !== window.vorher && n.getAttribute("aria-expanded") === "true")(${bySel("button.disclose")})`, "Seite neu aufgebaut, Erweitert noch offen");
  await click(byText("button", "Sync-Tresor leeren …"), "Tresor leeren");
  const confirmBtn = byText("dialog button", "Tresor leeren");
  await until(`!!${confirmBtn} && ${confirmBtn}.disabled`, "Bestätigen erst gesperrt");
  await type(bySel(`[aria-label="Zum Bestätigen LEEREN eintippen"]`), "Bestätigungsfeld", "leeren");
  assert(await js(`${confirmBtn}.disabled`), "klein geschrieben bleibt gesperrt");
  await type(bySel(`[aria-label="Zum Bestätigen LEEREN eintippen"]`), "Bestätigungsfeld", "LEEREN");
  await until(`!${confirmBtn}.disabled`, "Bestätigen aktiv nach LEEREN");
  await shot("clear-vault");
  await click(confirmBtn, "Tresor leeren bestätigen");
  await until(`!!${bySel(".sync-off")}`, "Sync aus nach dem Leeren", 15000);
  assert((await js(`GET("/api/sync")`)).enabled === false, "Sync aus");
  await noOverflow("Sync aus");

  // 8. Platte
  for (const p of walk(f.home)) {
    const rel = p.slice(f.home.length + 1).replaceAll("\\", "/");
    const bytes = readFileSync(p);
    if (rel === "agent-api/tokens.json" || rel.startsWith("webhook-secrets/") || rel === "data/sync/pairing.json")
      assert(bytes.subarray(0, MAGIC.length).toString() === MAGIC, `${rel} versiegelt`);
    const text = bytes.toString("latin1");
    for (const s of secrets) assert(!text.includes(s), `${rel} enthält ein Geheimnis im Klartext`);
  }
  assert(existsSync(join(f.home, "agent-api/tokens.json")), "Token-Speicher vorhanden");
}

// Unlesbarer Sync-Schlüssel: klare Erklärung, nichts klickbar, was ihn braucht, und ein sicherer Weg hinaus
async function runUnreadable(f) {
  const file = join(f.home, "data/sync/pairing.json");
  const broken = MAGIC + "kein Umschlag";
  const buttons = () => js(`[...document.querySelectorAll("main button, main input")].filter(n => n.offsetParent).map(n => n.textContent.trim() || n.getAttribute("aria-label"))`);
  const card = bySel(".sync-unreadable"), again = byText("button", "Erneut prüfen"), reset = byText("button", "Neu einrichten …");
  const toastSays = text => until(`document.querySelector("#toast")?.textContent.includes(${JSON.stringify(text)})`, `Hinweis „${text}“`);
  const aside = () => readdirSync(dirname(file)).filter(n => n.startsWith("pairing.json.broken-"));
  const phase = () => js(`GET("/api/sync").then(s => s.phase)`);

  await open(f.ui + "#/sync");
  await click(byText("button", "Neuen Sync starten"), "Neuen Sync starten");
  await until(`document.querySelectorAll("dialog .words > div").length === 12`, "12 Wörter", 15000);
  const words = await js(`[...document.querySelectorAll("dialog .words > div")].map(n => n.lastChild.textContent).join(" ")`);
  await click(byText("dialog button", "Ich habe sie gesichert"), "Wörter gesichert");
  await until(`!!${bySel(".status-card")} && !document.querySelector("dialog")`, "Sync eingerichtet", 15000);
  const link = () => js(`POST("/api/sync/pairing").then(s => s.pairingUri)`), uri = await link();
  const intact = readFileSync(file);

  // Die offene Seite merkt den Schaden von selbst
  writeFileSync(file, broken);
  await until(`!!${card}`, "Fehlerkarte");
  const text = await js(`${card}.innerText`);
  assert(text.includes("Sync-Schlüssel nicht lesbar") && text.includes("nicht betroffen") && text.includes("Versiegelung beschädigt"), `Erklärung: ${text}`);
  const offered = await buttons();
  for (const gone of ["Jetzt abgleichen", "Im Hintergrund abgleichen", "Gerät hinzufügen", "Neuen Sync starten", "Koppeln", "Schlüssel wechseln …"]) assert(!offered.includes(gone), `„${gone}“ ist noch da: ${offered}`);
  await noOverflow("Schlüssel nicht lesbar");
  await shot("sync-unreadable");

  // „Allgemein“ sagt dasselbe und folgt, solange die Seite offen ist
  const general = `[...document.querySelectorAll(".row")].find(n => n.querySelector(".t")?.textContent === "Geräte-Sync")`;
  const says = (text, button) => until(`(n => n?.querySelector(".s").textContent.includes(${JSON.stringify(text)}) && n.querySelector("button").textContent.trim() === ${JSON.stringify(button)})(${general})`, `Allgemein: ${text}`);
  await open(f.ui + "#/einstellungen/allgemein");
  await says("nicht lesbar", "Prüfen");
  assert(!(await js(`${general}.textContent.includes("eingerichtet")`)), "Allgemein nennt den Sync trotz Fehler eingerichtet");
  await js(`${general}.scrollIntoView({ block: "center", behavior: "instant" })`);
  await noOverflow("Allgemein bei unlesbarem Schlüssel");
  await shot("general-unreadable");
  writeFileSync(file, intact);
  await says("Auf diesem Gerät eingerichtet", "Verwalten");
  writeFileSync(file, broken);
  await says("nicht lesbar", "Prüfen");
  await click(`${general}.querySelector("button")`, "Prüfen");
  await until(`!!${card}`, "Fehlerkarte über Allgemein");

  await click(again, "Erneut prüfen");
  await toastSays("weiterhin nicht lesbar");
  assert(readFileSync(file, "utf8") === broken, "Erneut prüfen lässt die Datei stehen");
  writeFileSync(file, intact);
  await until(`!!${bySel(".status-card")} || !!${again}`, "Seite bereit");
  if (await js(`!!${again}`)) await click(again, "Erneut prüfen nach der Reparatur");
  await until(`!!${bySel(".status-card")}`, "wieder eingerichtet");
  assert(await link() === uri, "derselbe Schlüssel gilt wieder");

  writeFileSync(file, broken);
  await until(`!!${card}`, "Fehlerkarte beim zweiten Mal");
  await click(reset, "Neu einrichten");
  await until(`!!document.querySelector("dialog")`, "Rückfrage");
  await noOverflow("Rückfrage");
  await shot("sync-unreadable-confirm");
  await click(byText("dialog button", "Abbrechen"), "Abbrechen");
  await until(`!document.querySelector("dialog")`, "Rückfrage zu");
  assert(readFileSync(file, "utf8") === broken, "Abbrechen lässt die Datei stehen");

  // Während der Rückfrage wieder lesbar: der heile Schlüssel bleibt
  await click(reset, "Neu einrichten");
  await until(`!!document.querySelector("dialog")`, "zweite Rückfrage");
  writeFileSync(file, intact);
  await js(`document.querySelector("#toast").textContent = ""`);   // derselbe Hinweis stand schon nach der Reparatur da
  await click(byText("dialog button", "Schlüssel beiseitelegen"), "Löschen bei heiler Datei");
  await toastSays("wieder lesbar");
  assert(existsSync(file) && await phase() === "idle", "heiler Schlüssel wurde nicht gelöscht");

  await shot("sync-readable-again");

  // Während der Rückfrage verschwunden: nicht „wieder lesbar“ behaupten
  writeFileSync(file, broken);
  await until(`!!${card}`, "Fehlerkarte vor dem Verschwinden");
  await click(reset, "Neu einrichten");
  await until(`!!document.querySelector("dialog")`, "Rückfrage vor dem Verschwinden");
  rmSync(file);
  await click(byText("dialog button", "Schlüssel beiseitelegen"), "Löschen ohne Datei");
  await toastSays("Kein Schlüssel mehr da");
  await until(`!!${bySel(".sync-off")}`, "Sync aus ohne Datei");
  await shot("sync-file-gone");

  // Gelöscht, aber der Status danach kommt nicht an: ehrlich melden, Knöpfe frei, dann von selbst weiter
  writeFileSync(file, broken);
  await until(`!!${card}`, "Fehlerkarte vor dem Ausfall");
  await click(reset, "Neu einrichten");
  await until(`!!document.querySelector("dialog")`, "Rückfrage vor dem Ausfall");
  await cdp("Fetch.enable", { patterns: [{ urlPattern: "*/api/sync*" }] });
  await click(byText("dialog button", "Schlüssel beiseitelegen"), "Löschen ohne Status");
  await toastSays("Schlüssel beiseitegelegt, aber der Status lädt nicht");
  assert(!existsSync(file) && aside().length === 1, "beiseitegelegt");
  assert(await js(`!!${again} && !${again}.disabled && !${reset}.disabled`), "Knöpfe nach dem Ausfall frei");
  await shot("sync-status-lost");
  await click(again, "Erneut prüfen ohne Status");
  await toastSays("Status lädt nicht. Bitte erneut prüfen.");
  assert(await js(`!!${again} && !${again}.disabled`), "Erneut prüfen wieder frei");
  await cdp("Fetch.disable");
  await until(`!!${bySel(".sync-off")}`, "Sync aus, sobald der Status wieder da ist");

  writeFileSync(file, broken);
  await until(`!!${card}`, "Fehlerkarte beim dritten Mal");
  await click(reset, "Neu einrichten");
  await click(byText("dialog button", "Schlüssel beiseitelegen"), "Löschen bestätigen");
  await until(`!!${bySel(".sync-off")}`, "Sync aus");
  assert(!existsSync(file) && await phase() === "off", "unlesbarer Schlüssel ist weg");
  assert(aside().length === 2 && aside().every(n => readFileSync(join(dirname(file), n), "utf8") === broken), `beiseitegelegt statt gelöscht: ${aside()}`);
  await type(bySel(`[aria-label="Kopplungs-Link oder 12 Wörter"]`), "12 Wörter", words);
  await click(byText("button", "Koppeln"), "Koppeln");
  await until(`!!${bySel(".status-card")}`, "neu gekoppelt", 15000);
  assert(await link() === uri, "mit den alten 12 Wörtern im selben Tresor");
  await noOverflow("neu gekoppelt");
}

let failed = 0;
const AGENTS = ["Agents, Webhooks und Sync", run], UNREADABLE = ["Sync-Schlüssel nicht lesbar", runUnreadable];
const WAYS = [[1280, 860, "breit", ...AGENTS], [393, 852, "schmal", ...AGENTS], [1280, 860, "1280x860", ...UNREADABLE], [820, 600, "820x600", ...UNREADABLE], [393, 852, "393x852", ...UNREADABLE]];
// „Nicht lesbar“ wartet je 27 s fast nur auf den 4-s-Abruf der Seite: zwei der drei Größen laufen daneben. Alle teilen sich
// ein Chrome, weil das Gate höchstens 1024 Threads hat. Die Zwischenablage braucht nur der Hauptlauf.
// Unter macOS meldet Chrome überdeckte Fenster als unsichtbar. Tell pausiert dort seine Statusabfragen.
const mainCount = process.platform === "darwin" ? WAYS.length : 3;
const mine = side ? WAYS.filter(w => w[2] === side.label) : WAYS.slice(0, mainCount);
const sideRuns = side ? [] : await Promise.all(WAYS.slice(mainCount).map(async ([, , label]) => {
  const { targetId } = await cdp("Target.createTarget", { url: "about:blank", newWindow: true });
  const p = spawn(process.execPath, [fileURLToPath(import.meta.url), JSON.stringify({ label, testExe, page: new URL(targetId, page).href })], { stdio: ["ignore", "inherit", "inherit"] });
  sides.push(p);
  return { label, end: new Promise(r => p.once("close", r)) };
}));
for (const [w, h, label, name, way] of mine) {
  await cdp("Emulation.setDeviceMetricsOverride", { width: w, height: h, deviceScaleFactor: 1, mobile: w === 393 });
  viewport = label;
  let f;
  try { f = await fixture(label); } catch (e) { console.log(`FAIL Start (${label})\n     ${e.message}`); failed++; continue; }
  const before = pageErrors.length;
  try {
    await way(f);
    assert(pageErrors.length === before, `Seitenfehler: ${pageErrors.slice(before).join(" | ")}`);
    console.log(`ok   ${name} (${label})`);
  } catch (e) { failed++; console.log(`FAIL ${name} (${label})\n     ${String(e.message).split("\n").join("\n     ")}`); await shot("fail"); }
  await cdp("Fetch.disable");
  await js(`for (let i = 0; i < 4; i++) (async () => { try { for (;;) await GET("/api/status"); } catch {} })(); true`); // Seite fragt beim Beenden weiter
  if (!(await f.stop())) { failed++; console.log(`FAIL Fixture-Ende (${label}): nicht regulär beendet`); }
  if (existsSync(f.home)) { failed++; console.log(`FAIL Fixture-Ende (${label}): Datenordner bleibt liegen`); }
}
for (const { label, end } of sideRuns) if (await end !== 0) { failed++; console.log(`FAIL Nebenlauf ${label}`); }   // auch null nach einem Signal
if (!side) console.log(failed ? `${failed} fehlgeschlagen` : "alle grün");
ws.close();
cleanup();
process.exit(failed ? 1 : 0);
