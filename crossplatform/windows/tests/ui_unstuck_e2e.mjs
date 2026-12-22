#!/usr/bin/env node
// Browser E2E: nothing in the Tell window may stay stuck.
// It drives the assembled UI (ui/template.html + modules) in a real headless Chrome against ui/mock-preview.mjs, with real mouse and
// keyboard input over the DevTools protocol. It needs Node 22+ (global WebSocket) and Chrome.
//
//   node crossplatform/windows/tests/ui_unstuck_e2e.mjs        (CHROME=/path/to/chrome to override)
//
// Paths:
//   1. /api/status hangs while „Wandle um …“ shows: the window says „Tell antwortet nicht“ instead,
//      and goes back to „Bereit“ on its own once Tell answers again.
//   2. The „N Aufnahmen warten auf Text“ banner has an ×. It stays hidden and comes back for new recordings.
//   3. The call hint × holds even when the call's window title changes, and the hint returns for the next call.
//   4. A dialog closes on Esc (also with the caret in its text field) and on a click on the dimmed backdrop.
//   5. Parallel status requests: a late or broken older /api/status never overwrites a newer „Bereit“.
//
// Waits are condition polls. Negative checks („stays hidden“) wait for real fresh polls of the page (counted at the mock),
// never for a fixed time; only the race check watches #sideState for one bounded second after the stale answers land.
import { spawn } from "node:child_process";
import { mkdtempSync, rmSync, existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const CHROME = process.env.CHROME || ["google-chrome", "chromium", "chromium-browser"].find(c => ["/usr/bin", "/usr/local/bin"].some(d => existsSync(join(d, c)))) || "google-chrome";
const procs = [];
const profile = mkdtempSync(join(tmpdir(), "tell-e2e-"));
const cleanup = () => { for (const p of procs) p.kill("SIGKILL"); try { rmSync(profile, { recursive: true, force: true, maxRetries: 5 }); } catch {} };
process.on("exit", cleanup);

function launch(cmd, args, pattern, ms = 20000) {
  return new Promise((resolve, reject) => {
    const p = spawn(cmd, args, { stdio: ["ignore", "pipe", "pipe"] });
    procs.push(p);
    let out = "";
    const timer = setTimeout(() => reject(new Error(`${cmd} meldet sich nicht binnen ${ms} ms: ${out.slice(-500)}`)), ms);
    const on = d => { out += d; const m = out.match(pattern); if (m) { clearTimeout(timer); resolve(m[1]); } };
    p.stdout.on("data", on); p.stderr.on("data", on);
    p.on("error", e => { clearTimeout(timer); reject(e); });
    p.on("exit", code => { clearTimeout(timer); reject(new Error(`${cmd} exited ${code}: ${out.slice(-500)}`)); });
  });
}
const fail = msg => { console.log(`FAIL Start\n     ${msg}`); cleanup(); process.exit(1); };

const base = await launch(process.execPath, [join(here, "../ui/mock-preview.mjs"), "--port", "0"], /(http:\/\/127\.0\.0\.1:\d+)\//).catch(e => fail(e.message));
const browserWs = await launch(CHROME, ["--headless=new", "--remote-debugging-port=0", `--user-data-dir=${profile}`, "--no-first-run", "--no-default-browser-check", "--window-size=1280,860", "about:blank"], /(ws:\/\/\S+)/).catch(e => fail(e.message));
const devtools = new URL(browserWs).host;
const target = (await (await fetch(`http://${devtools}/json/list`)).json()).find(t => t.type === "page");

const ws = new WebSocket(target.webSocketDebuggerUrl);
await new Promise((r, j) => { ws.onopen = r; ws.onerror = j; });
let seq = 0;
const waiting = new Map();
ws.onmessage = e => { const m = JSON.parse(e.data); if (waiting.has(m.id)) { waiting.get(m.id)(m); waiting.delete(m.id); } };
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
const esc = async () => { for (const type of ["keyDown", "keyUp"]) await cdp("Input.dispatchKeyEvent", { type, key: "Escape", code: "Escape", windowsVirtualKeyCode: 27 }); };
async function until(expr, what, ms = 8000) {
  const end = Date.now() + ms;
  for (;;) {
    if (await js(expr)) return;
    if (Date.now() > end) throw new Error(`Timeout nach ${ms} ms: ${what}\n  Seitenleiste: ${await js(`document.querySelector("#sideState")?.textContent`)}`);
    await sleep(100);
  }
}
const mock = path => fetch(base + path).then(r => r.json());
// Wartet, bis die Seite `path` noch `n`-mal frisch abgefragt hat: dann hat sie den Stand nach der letzten Änderung sicher gesehen
async function served(path, n = 2, ms = 10000) {
  const hits = async () => (await mock(`/__mock/hits?path=${encodeURIComponent(path)}`)).n;
  const start = await hits(), end = Date.now() + ms;
  while ((await hits()) < start + n) {
    if (Date.now() > end) throw new Error(`Timeout nach ${ms} ms: ${n} frische Abfragen von ${path}`);
    await sleep(100);
  }
}
async function click(x, y) {
  for (const type of ["mousePressed", "mouseReleased"]) await cdp("Input.dispatchMouseEvent", { type, x, y, button: "left", clickCount: 1 });
}
async function clickSelector(sel) {
  const box = await js(`(() => { const r = document.querySelector(${JSON.stringify(sel)})?.getBoundingClientRect(); return r && r.width ? [r.left + r.width / 2, r.top + r.height / 2] : null; })()`);
  if (!box) throw new Error(`nicht sichtbar: ${sel}`);
  await click(...box);
}
async function open(hash) {
  await cdp("Page.navigate", { url: `${base}/${hash}` }); // no ?mock=: the state set by the test stays
  await until(`document.readyState === "complete" && !!document.querySelector("#sideState")?.textContent`, "Seite geladen");
}

const side = `document.querySelector("#sideState").textContent`;
const tests = {
  async "Hängender Status bleibt nicht auf „Wandle um …“ stehen"() {
    await open("");
    await until(`${side}.includes("Bereit")`, "Bereit");
    await mock("/__mock/busy?active=1");
    await until(`${side}.includes("Wandle um")`, "Wandle um");
    await mock("/__mock/stall?on=1");
    await until(`${side}.includes("Tell antwortet nicht") && !!document.querySelector("#offline")`, "Hinweis statt „Wandle um …“", 25000);
    // Auch der Zustand für Knöpfe und Hinweise hängt nicht auf dem alten `busy`
    await until(`S.status.busy === false && S.status.recording === false`, "Status neutralisiert", 1000);
    await mock("/__mock/stall?on=0"); await mock("/__mock/busy?active=0");
    await until(`${side}.includes("Bereit") && !document.querySelector("#offline")`, "zurück auf Bereit", 20000);
  },
  async "Wartende-Aufnahmen-Banner hat ein × und kommt bei neuen Aufnahmen zurück"() {
    await open("");
    await mock("/__mock/pending?n=2");
    const banner = `[...document.querySelectorAll(".banner")].find(b => /warten auf Text/.test(b.textContent))`;
    await until(`!!${banner} && ${banner}.textContent.includes("2 Aufnahmen")`, "Banner mit 2 Aufnahmen");
    await clickSelector(`.banner.calm [aria-label="Hinweis ausblenden"]`);
    await until(`!${banner}`, "Banner weg nach ×");
    await served("/api/status");
    if (await js(`!!${banner}`)) throw new Error("Banner kam ohne neue Aufnahme zurück");
    await open("");
    if (await js(`!!${banner}`)) throw new Error("Banner kam nach dem Neuladen zurück");
    await mock("/__mock/pending?n=3");
    await until(`!!${banner} && ${banner}.textContent.includes("3 Aufnahmen")`, "Banner zurück bei neuer Aufnahme");
    // Weniger wartende Aufnahmen senken den Wasserstand: die nächste neue zeigt das Banner wieder
    await clickSelector(`.banner.calm [aria-label="Hinweis ausblenden"]`);
    await until(`!${banner}`, "Banner weg nach × bei 3");
    await mock("/__mock/pending?n=1");
    await until(`localStorage.getItem("tell.pendingHidden") === "1"`, "Wasserstand sinkt auf 1");
    if (await js(`!!${banner}`)) throw new Error("Banner kam beim Sinken zurück");
    await mock("/__mock/pending?n=2");
    await until(`!!${banner} && ${banner}.textContent.includes("2 Aufnahmen")`, "Banner zurück bei neuer Aufnahme nach dem Sinken");
    await mock("/__mock/pending?n=0");
    await until(`!${banner}`, "Banner weg, wenn nichts mehr wartet");
  },
  async "Call-Hinweis bleibt nach × weg, auch wenn der Titel wechselt"() {
    await mock("/__mock/call?title=Zoom-Meeting");
    await open("#/meetings");
    const hint = `[...document.querySelectorAll(".card.call")].find(c => c.textContent.includes("Call in Zoom"))`;
    await until(`!!${hint}`, "Call-Hinweis sichtbar");
    await clickSelector(`.card.call [aria-label="Hinweis ausblenden"]`);
    await until(`!${hint}`, "Call-Hinweis weg nach ×");
    await mock("/__mock/call?title=Zoom-Meeting%20(2%20Teilnehmer)");
    await served("/api/meetings");
    if (await js(`!!${hint}`)) throw new Error("Call-Hinweis kam beim Titelwechsel zurück");
    // Call endet, während eine andere Seite offen ist: das Ausblenden verfällt über den Status, nicht erst auf #/meetings
    await js(`location.hash = "#/verlauf"`);
    await mock("/__mock/call");
    await until(`dismissedCall === null`, "Ausblenden verfällt mit dem Call-Ende", 8000);
    await mock("/__mock/call?title=Zoom-Meeting");
    await js(`location.hash = "#/meetings"`);
    await until(`!!${hint}`, "Call-Hinweis beim nächsten Call wieder da", 8000);
  },
  async "Dialog schließt mit Esc und mit Klick auf den Hintergrund"() {
    await open("#/einstellungen/feedback");
    await until(`!!document.querySelector("dialog[open]")`, "Feedback-Dialog offen");
    await click(4, 4);
    await until(`!document.querySelector("dialog")`, "Dialog zu und entfernt nach Klick auf Hintergrund");
    await js(`location.hash = "#/einstellungen/feedback"`);
    await until(`!!document.querySelector("dialog[open]")`, "Feedback-Dialog wieder offen");
    await click(...await js(`(() => { const r = document.querySelector("dialog[open]").getBoundingClientRect(); return [r.left + 20, r.top + 20]; })()`));
    await sleep(200);
    if (!(await js(`!!document.querySelector("dialog[open]")`))) throw new Error("Klick im Dialog hat ihn geschlossen");
    await esc();
    await until(`!document.querySelector("dialog")`, "Dialog zu und entfernt nach Esc");
    // Esc mit dem Cursor im Textfeld, ohne vorher irgendwo hinzuklicken
    await js(`location.hash = "#/einstellungen"`);
    await js(`location.hash = "#/einstellungen/feedback"`);
    await until(`document.activeElement?.id === "fbTitle" && document.activeElement.closest("dialog[open]")`, "Titelfeld im Dialog fokussiert");
    await cdp("Input.insertText", { text: "Hallo" });
    await until(`document.activeElement?.value === "Hallo"`, "getippt");
    await esc();
    await until(`!document.querySelector("dialog")`, "Dialog zu nach Esc im fokussierten Feld");
  },
  async "Älterer Statusabruf überschreibt den neueren nicht"() {
    await open("");
    await until(`${side}.includes("Bereit")`, "Bereit");
    for (const mode of ["ok", "fail"]) {
      await mock("/__mock/busy?active=1");
      await until(`${side}.includes("Wandle um")`, "Wandle um");
      // Ein Abruf startet noch mit dem alten Stand (busy) und hängt …
      await mock("/__mock/hold?on=1");
      await js(`void refreshStatus()`);
      await until(`fetch("/__mock/hold?on=1").then(r => r.json()).then(r => r.held > 0)`, "alter Abruf hängt");
      // Ab hier jede Anzeige mitschreiben: erlaubt sind nur der alte „Wandle um …“ und danach „Bereit“
      await js(`window.__sideLog = []; new MutationObserver(() => __sideLog.push(${side})).observe(document.querySelector("#sideState"), { childList: true, subtree: true, characterData: true })`);
      // … Tell wird fertig, ein neuerer Abruf meldet „Bereit“, ohne auf den hängenden zu warten (Chrome reiht gleiche
      // GET-URLs hinter der Cache-Sperre ein, bis der alte abgebrochen ist) …
      await mock("/__mock/hold?on=0");
      await mock("/__mock/busy?active=0");
      await js(`void refreshStatus()`);
      await until(`${side}.includes("Bereit") && S.status.busy === false`, "neuerer Stand Bereit, ohne auf den alten Abruf zu warten", 4000);
      // … erst danach kommt die alte Antwort (busy) an oder bricht ab: nichts davon darf durchschlagen
      await mock(`/__mock/release?mode=${mode}`);
      // Negativprüfung: eine begrenzte Sekunde beobachten, ob die freigegebene alte Antwort noch etwas ändert
      await sleep(1000);
      const log = await js(`__sideLog.concat(${side})`);
      const bad = log.find(t => !t.includes("Bereit") && !t.includes("Wandle um"));
      if (bad) throw new Error(`veralteter Abruf (${mode}) schlug durch: „${bad}“`);
      const after = log.slice(log.findIndex(t => t.includes("Bereit")));
      if (after.some(t => !t.includes("Bereit"))) throw new Error(`nach „Bereit“ kam der alte Stand zurück (${mode}): ${after.join(" → ")}`);
      if (await js(`S.status.busy !== false || !!document.querySelector("#offline")`)) throw new Error(`veralteter Abruf (${mode}) setzte busy oder offline`);
    }
  },
};

let failed = 0;
for (const [name, fn] of Object.entries(tests)) {
  await mock("/__mock?scenario=default");
  const t0 = Date.now();
  try { await fn(); console.log(`ok   ${name} (${((Date.now() - t0) / 1000).toFixed(1)} s)`); }
  catch (e) { failed++; console.log(`FAIL ${name}\n     ${e.message}`); }
}
console.log(failed ? `${failed} von ${Object.keys(tests).length} Wegen hängen` : `alle ${Object.keys(tests).length} Wege frei`);
ws.close();
process.exit(failed ? 1 : 0);
