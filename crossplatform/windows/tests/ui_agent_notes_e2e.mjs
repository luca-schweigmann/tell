#!/usr/bin/env node
// Browser-E2E: Agent-Notizen und Import in der echten Oberfläche (`ui/`), ausgeliefert vom echten Rust-Server
// (`examples/agent-notes-e2e.rs`). Keine Attrappe der API, nur erfundene Daten, echte Maus über das
// DevTools-Protokoll in Headless-Chrome; Node 22+.
//
//   node crossplatform/windows/tests/ui_agent_notes_e2e.mjs      (CHROME=/pfad/zu/chrome, SHOTS=<Ordner> für Bilder,
//                                                                 TELL=<fertige Linux-Binärdatei> statt des Fixtures)
//
// Weg (breit 1280×860 und schmal 393×852, je frischer Datenordner):
//   Import ist aus (404) → Mensch schaltet ihn unter „Agents & Webhooks“ ein → Agent importiert → Meeting steht in der Liste, für den
//   Agenten noch unsichtbar → Mensch schreibt eine eigene Notiz und gibt frei → Agent schreibt eine Notiz mit zwei Belegen →
//   eigener Reiter „Agent-Notizen“, HTML bleibt Text → Klick auf den zweiten Beleg markiert genau diese Stelle im Transkript →
//   „Meine Notizen“ unverändert → Freigabe zurück: Schreiben endet mit 404. Ohne Agent-Notiz kein Reiter. 0 Seitenfehler.
//   Dazu: Beleg ohne Stelle im Transkript wird gezählt statt falsch verlinkt, Segment ohne Text, Meeting ganz ohne Transkript,
//   minimales Zugriffsprofil (nur `meetingImport`), wiederholter Import und wiederholte Notiz ändern die Datei nicht.
import { spawn, execFileSync } from "node:child_process";
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const crate = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const scratch = mkdtempSync(join(tmpdir(), "tell-notes-e2e-"));
const procs = [];
const cleanup = () => {
  for (const p of procs) if (p.exitCode === null && p.signalCode === null) try { process.kill(-p.pid, "SIGKILL"); } catch {}
  try { rmSync(scratch, { recursive: true, force: true, maxRetries: 5 }); } catch {}
};
process.on("exit", cleanup);
for (const sig of ["SIGINT", "SIGTERM"]) process.on(sig, () => process.exit(1));
const sleep = ms => new Promise(r => setTimeout(r, ms));
const assert = (c, msg) => { if (!c) throw new Error(msg); };

function launch(cmd, args, pattern, opts = {}) {
  return new Promise((ok, fail) => {
    const p = spawn(cmd, args, { stdio: ["pipe", "pipe", "pipe"], detached: true, ...opts });
    procs.push(p);
    let out = "";
    const timer = setTimeout(() => fail(new Error(`${cmd} meldet sich nicht: ${out.slice(-500)}`)), 60_000);
    const on = d => { out += d; const m = out.match(pattern); if (m) { clearTimeout(timer); ok({ p, m }); } };
    p.stdout.on("data", on); p.stderr.on("data", on);
    p.on("error", e => { clearTimeout(timer); fail(e); });
    p.once("exit", code => { clearTimeout(timer); fail(new Error(`${cmd} endet (${code}): ${out.slice(-800)}`)); });
  });
}

let fixture;
if (!process.env.TELL) {
  const build = process.env.TELL_E2E_BUILD ? readFileSync(process.env.TELL_E2E_BUILD, "utf8") : execFileSync("cargo", ["build", "--locked", "--example", "agent-notes-e2e", "--message-format=json"], { cwd: crate, encoding: "utf8", maxBuffer: 64 << 20, stdio: ["ignore", "pipe", "inherit"] });
  fixture = build.split("\n").filter(Boolean).map(l => { try { return JSON.parse(l); } catch { return null; } }).find(m => m && m.reason === "compiler-artifact" && m.target?.name === "agent-notes-e2e" && m.executable)?.executable;
  assert(fixture, "Fixture agent-notes-e2e nicht gefunden");
}
async function tell(label) {
  if (fixture) {
    const { p, m } = await launch(fixture, [], /(\{"[a-zA-Z]+":[^\n]*\})/);
    return { ...JSON.parse(m[1]), p };
  }
  const home = join(scratch, label);
  mkdirSync(home);
  const { p, m } = await launch(process.env.TELL, ["ui", "--json", "--no-open", "--port", "0"], /(\{[\s\S]*?\n\})/, { env: { HOME: home, TELL_HOME: join(home, "tell"), XDG_RUNTIME_DIR: home, PATH: "/usr/bin:/bin" } });
  const info = JSON.parse(m[1]);
  return { ui: info.url.split("#")[0], api: `http://127.0.0.1:${info.port}`, token: info.token, home: join(home, "tell"), p };
}

const { m: found } = await launch(process.env.CHROME || "google-chrome", ["--headless=new", "--remote-debugging-port=0", `--user-data-dir=${join(scratch, "chrome")}`, "--no-first-run", "--no-default-browser-check", "about:blank"], /(ws:\/\/\S+)/);
const target = (await (await fetch(`http://${new URL(found[1]).host}/json/list`)).json()).find(t => t.type === "page");
const ws = new WebSocket(target.webSocketDebuggerUrl);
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
await cdp("Runtime.enable");
await cdp("Page.enable");
const js = async expression => {
  const r = await cdp("Runtime.evaluate", { expression, awaitPromise: true, returnByValue: true });
  if (r.exceptionDetails) throw new Error(`${expression}: ${r.exceptionDetails.exception?.description || r.exceptionDetails.text}`);
  return r.result.value;
};
async function until(expr, what) {
  for (const end = Date.now() + 10_000; !(await js(expr)); await sleep(60)) {
    if (Date.now() > end) throw new Error(`nicht eingetreten: ${what}\n${await js("document.body.innerText.slice(0, 900)")}`);
  }
}
const byText = (sel, text) => `[...document.querySelectorAll(${JSON.stringify(sel)})].find(n => n.textContent.trim() === ${JSON.stringify(text)})`;
const toggle = name => `document.querySelector('[role=switch][aria-label=${JSON.stringify(name)}]')`;
// Klickt erst, wenn das Ziel zweimal an derselben Stelle steht und dort wirklich obenauf liegt
async function click(expr, what) {
  let last = "";
  for (const end = Date.now() + 5000; Date.now() < end; await sleep(90)) {
    const at = await js(`(() => { const n = ${expr}; if (!n || n.disabled) return null; n.scrollIntoView({ block: "center", behavior: "instant" }); const r = n.getBoundingClientRect(), p = [r.left + r.width / 2, r.top + r.height / 2]; return r.width && n.contains(document.elementFromPoint(...p)) ? p : null; })()`);
    if (at && String(at) === last) {
      for (const type of ["mousePressed", "mouseReleased"]) await cdp("Input.dispatchMouseEvent", { type, x: at[0], y: at[1], button: "left", clickCount: 1 });
      return;
    }
    last = String(at);
  }
  throw new Error(`nicht klickbar: ${what}`);
}
async function shot(name) {
  const wide = await js("document.documentElement.scrollWidth - innerWidth");
  assert(wide <= 1, `${name}: ${wide} px seitlicher Überlauf`);
  if (!process.env.SHOTS) return;
  mkdirSync(process.env.SHOTS, { recursive: true });
  const { data } = await cdp("Page.captureScreenshot", { format: "png" });
  writeFileSync(join(process.env.SHOTS, `${name}-${viewport}.png`), Buffer.from(data, "base64"));
}

async function run(f) {
  const call = async (method, path, headers, body) => {
    const r = await fetch(f.api + path, { method, headers: { "Content-Type": "application/json", ...headers }, body: body && JSON.stringify(body) });
    return { status: r.status, body: await r.json().catch(() => null) };
  };
  const { token } = (await call("POST", "/api/agents/tokens", { "X-Tell-Token": f.token }, { name: "Ben", scopes: ["read:meetings", "write:meetings"], agentId: "ben" })).body;
  const agent = (method, path, body) => call(method, path, { Authorization: `Bearer ${token}` }, body);
  const open = async hash => {
    await cdp("Page.navigate", { url: "about:blank" });
    await cdp("Page.navigate", { url: f.ui + hash });
    await until(`document.readyState === "complete" && typeof S === "object" && !!S.status`, "Oberfläche geladen");
  };
  const lines = Array.from({ length: 40 }, (_, i) => ({ segment_id: `zeile-${i}`, ts_sec: i * 10, end_sec: i * 10 + 8, speaker: i % 2 ? "Kim Beispiel" : "Ich", text: i === 33 ? "Wir treffen uns am Freitag am See." : `Erfundener Satz Nummer ${i}.` }));
  const meeting = { external_source_id: "granola-42", title: "Ausflug planen", segments: lines };

  assert((await agent("POST", "/v1/meetings/import", meeting)).status === 404, "Import offen, bevor der Mensch ihn einschaltet");
  await call("POST", "/api/config", { "X-Tell-Token": f.token }, { onboardingDone: true });
  await open("#/einstellungen/webhooks");
  const importSwitch = toggle("Meetings von Agents importieren lassen");
  await until(`${importSwitch} && !${importSwitch}.disabled`, "Schalter für den Import");
  assert(await js(`${importSwitch}.getAttribute("aria-checked")`) === "false", "Import steht anfangs aus");
  await click(importSwitch, "Import einschalten");
  await until(`GET("/api/mcp/access").then(a => a.meetingImport === true)`, "Import gespeichert");
  await shot("1-webhooks");

  const first = await agent("POST", "/v1/meetings/import", meeting), again = await agent("POST", "/v1/meetings/import", meeting);
  assert(first.status === 200 && again.body.id === first.body.id, "Import idempotent");
  const id = first.body.id, path = `/v1/meetings/${id}`;
  assert((await agent("GET", path)).status === 404, "ohne Freigabe lesbar");

  await open("#/meetings");
  await until(`document.body.innerText.includes("Ausflug planen") && GET("/api/meetings").then(r => r.items.length === 1)`, "genau ein Meeting in der Liste");
  await open(`#/meetings/${id}`);
  await until(`document.querySelectorAll(".mt-tx .tx-b").length === 40`, "Transkript");
  assert(await js(`document.querySelector(".mt-tx .tx-b[data-i='1'] .who").firstChild.textContent`) === "Kim Beispiel", "Name aus der Quelle");
  assert(!await js(`!!${byText(".tabs button", "Agent-Notizen")}`), "Reiter ohne Agent-Notiz");
  await click(byText(".tabs button", "Meine Notizen"), "Reiter Meine Notizen");
  await click(`document.querySelector(".paper")`, "eigene Notiz");
  await cdp("Input.insertText", { text: "Badesachen nicht vergessen" });
  await until(`GET("/api/meetings/${id}").then(r => r.meeting.notes[0]?.text === "Badesachen nicht vergessen")`, "eigene Notiz gesichert");
  await click(toggle("Für KI-Agents freigeben"), "Freigabe");
  await until(`GET("/api/mcp/access").then(a => a.sharedMeetings.includes("${id}"))`, "Freigabe gespeichert");

  const refs = (await agent("GET", path)).body.segments.filter(s => /See|Nummer 2\./.test(s.text)).map(s => s.segment_id);
  const note = { agent_id: "ben", template_id: "beschluesse", title: "Beschlüsse", markdown: "Treffpunkt ist **Freitag** am See.\n<img src=x onerror=\"globalThis.XSS=1\">", segment_refs: refs };
  assert((await agent("PATCH", path, { agent_notes: [note] })).status === 200, "Agent-Notiz gespeichert");

  await open(`#/meetings/${id}`);
  await click(byText(".tabs button", "Agent-Notizen"), "Reiter Agent-Notizen");
  await until(`document.querySelector(".agent-note .md")?.textContent === ${JSON.stringify(note.markdown)}`, "Notiz wörtlich als Text");
  assert(await js(`!document.querySelector(".agent-note img") && globalThis.XSS === undefined && document.querySelector(".agent-note .s").textContent.startsWith("von ben, ")`), "HTML bleibt Text, Herkunft sichtbar");
  assert(await js(`document.querySelectorAll(".agent-note .ev").length`) === 2, "zwei Belege");
  await shot("2-agent-notiz");
  await click(`document.querySelectorAll(".agent-note .ev")[1]`, "Beleg");
  await until(`(() => { const hits = [...document.querySelectorAll(".mt-tx .tx-b.hit")], r = hits[0]?.getBoundingClientRect(); return hits.length === 1 && hits[0].dataset.i === "33" && hits[0].textContent.includes("am Freitag am See") && r.top >= 0 && r.bottom <= innerHeight; })()`, "zitierte Stelle markiert und im Blick");
  await shot("3-zitat");

  await open(`#/meetings/${id}`);
  await click(byText(".tabs button", "Meine Notizen"), "Reiter Meine Notizen");
  await until(`document.querySelector(".paper")?.innerText.includes("Badesachen nicht vergessen") || [...document.querySelectorAll(".paper textarea, .paper input")].some(n => n.value === "Badesachen nicht vergessen")`, "eigene Notiz steht unverändert da");
  assert(!await js(`document.querySelector(".mt-main").innerText.includes("Treffpunkt")`), "Agent-Text unter „Meine Notizen“");
  const file = join(f.home, "data/meetings", `${id}.json`), saved = readFileSync(file, "utf8");
  assert((await agent("PATCH", path, { agent_notes: [note] })).status === 200 && (await agent("POST", "/v1/meetings/import", meeting)).body.id === id, "Wiederholung angenommen");
  assert(readFileSync(file, "utf8") === saved, "Wiederholung schreibt nicht");

  // Wie nach einem neuen Transkript vom anderen Gerät: die zitierte Stelle 33 fehlt, Stelle 2 hat keinen Text mehr
  const changed = JSON.parse(saved);
  changed.segments.splice(33, 1);
  changed.segments[2].text = "";
  writeFileSync(file, JSON.stringify(changed));
  await open(`#/meetings/${id}`);
  await until(`document.querySelectorAll(".mt-tx .tx-b").length === 39`, "neues Transkript");
  await click(byText(".tabs button", "Agent-Notizen"), "Reiter Agent-Notizen");
  await until(`document.querySelector(".agent-note")?.innerText.includes("1 Beleg nicht mehr im Transkript")`, "fehlender Beleg genannt");
  assert(await js(`document.querySelectorAll(".agent-note .ev").length`) === 1, "fehlender Beleg ist nicht anklickbar");
  await shot("4-beleg-fehlt");
  await click(`document.querySelector(".agent-note .ev")`, "Beleg ohne Text");
  await until(`[...document.querySelectorAll(".mt-tx .tx-b.hit")].map(n => n.dataset.i).join() === "2"`, "Stelle ohne Text markiert, keine andere");
  assert(await js(`GET("/api/meetings/${id}").then(r => r.meeting.notes.length === 1 && r.meeting.notes[0].text === "Badesachen nicht vergessen")`), "eigene Notiz unverändert");

  // Nur `meetingImport`, sonst kein Feld: Fenster und Server sagen dasselbe, freigegeben ist nichts
  writeFileSync(join(f.home, "mcp-access.json"), `{"meetingImport":true}`);
  await open("#/einstellungen/webhooks");
  await until(`${importSwitch} && !${importSwitch}.disabled && ${importSwitch}.getAttribute("aria-checked") === "true"`, "Schalter zeigt das minimale Profil");
  const bare = await agent("POST", "/v1/meetings/import", { external_source_id: "leer-1", title: "Ohne Transkript", agent_notes: [{ agent_id: "ben", title: "Nur Notiz", markdown: "Ohne Beleg." }] });
  assert(bare.status === 200, `Import mit minimalem Profil: ${bare.status}`);
  assert((await agent("GET", `/v1/meetings/${bare.body.id}`)).status === 404 && (await agent("GET", path)).status === 404, "minimales Profil gibt nichts frei");
  await open(`#/meetings/${bare.body.id}`);
  await until(`document.querySelector(".mt-tx")?.textContent.includes("Kein Transkript.")`, "Hinweis auf fehlendes Transkript");
  await click(byText(".tabs button", "Agent-Notizen"), "Reiter Agent-Notizen");
  await until(`document.querySelector(".agent-note .md")?.textContent === "Ohne Beleg."`, "Notiz ohne Beleg");
  assert(await js(`!document.querySelector(".agent-note .ev") && !document.querySelector(".agent-note").innerText.includes("nicht mehr")`), "ohne Beleg weder Link noch Warnung");
  await shot("5-ohne-transkript");

  writeFileSync(file, saved);
  await open(`#/meetings/${id}`);
  await click(toggle("Für KI-Agents freigeben"), "Freigabe erneut");
  await until(`GET("/api/mcp/access").then(a => a.sharedMeetings.join() === "${id}" && a.meetingImport)`, "genau eine Freigabe, Import bleibt an");
  assert((await agent("GET", path)).status === 200, "nach der Freigabe lesbar");
  await open(`#/meetings/${id}`);
  const share = toggle("Für KI-Agents freigeben");
  await until(`${share}?.getAttribute("aria-checked") === "true"`, "Freigabe sichtbar");
  await click(share, "Freigabe zurücknehmen");
  await until(`GET("/api/mcp/access").then(a => !a.sharedMeetings.includes("${id}"))`, "Freigabe entzogen");
  assert((await agent("PATCH", path, { title: "Zu spät" })).status === 404, "nach dem Entzug schreibbar");
}

let failed = 0;
for (const [width, height, label] of [[1280, 860, "breit"], [393, 852, "schmal"]]) {
  viewport = label;
  await cdp("Emulation.setDeviceMetricsOverride", { width, height, deviceScaleFactor: process.env.SHOTS ? 2 : 1, mobile: width === 393 });
  const before = pageErrors.length;
  let f;
  try {
    f = await tell(label);
    await run(f);
    assert(pageErrors.length === before, `Seitenfehler: ${pageErrors.slice(before).join(" | ")}`);
    console.log(`ok   Agent-Notizen und Import (${label})`);
  } catch (e) {
    failed++;
    console.log(`FAIL Agent-Notizen und Import (${label})\n     ${String(e.message).split("\n").join("\n     ")}`);
    await shot("fehler").catch(() => {});
  }
  await cdp("Page.navigate", { url: "about:blank" });
  if (f) {
    const end = new Promise(r => f.p.once("exit", r));
    f.p.stdin.end();
    if (fixture) await Promise.race([end, sleep(3000)]); else f.p.kill("SIGKILL");
  }
}
console.log(failed ? `${failed} fehlgeschlagen` : "alle grün");
process.exit(failed ? 1 : 0);
