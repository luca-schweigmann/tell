#!/usr/bin/env node
// Browser-E2E: Einrichtung beim ersten Start in der echten Oberfläche (`ui/`) gegen `ui/mock-preview.mjs`, mit echter Maus und
// Tastatur über das DevTools-Protokoll in Headless-Chrome; Node 22+ (globales WebSocket).
//
//   node crossplatform/windows/tests/ui_onboarding_e2e.mjs      (CHROME=/pfad/zu/chrome überschreibt, SHOTS=<Ordner> für Bilder)
//
// Wege:
//   1. Esc und „Später“ schließen nur: kein `onboardingDone: true`, Neuladen und Wiederöffnen setzen am selben Schritt fort.
//      Erst der Knopf in Schritt 4 speichert den Abschluss, genau einmal, und vergisst den Schritt.
//   2. Halten, Umschalten, Automatisch: Einrichtung und Seitenleiste erklären die eingestellte Bedienung.
//   3. Mikrofonliste lädt noch: „Wird gesucht …“, danach ohne Zutun die Geräte oder „Kein Mikrofon gefunden“.
//   4. Probe ohne fertiges Modell: Der Hinweis „gesichert“ kommt nur, wenn die Aufnahme wirklich gesichert ist.
//   5. Mikrofonliste scheitert: Ladefehler mit „Erneut versuchen“ statt „Kein Mikrofon gefunden“, danach die Geräte.
//   6. Erster Verlaufsabruf der Probe scheitert: Der Vergleichsstand kommt nach, alte Einträge zählen nicht, neue Diktate schon.
import { spawn } from "node:child_process";
import { mkdtempSync, mkdirSync, rmSync, existsSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const CHROME = process.env.CHROME || ["google-chrome", "chromium", "chromium-browser"].find(c => ["/usr/bin", "/usr/local/bin"].some(d => existsSync(join(d, c)))) || "google-chrome";
const procs = [];
const profile = mkdtempSync(join(tmpdir(), "tell-onboarding-e2e-"));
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
const waiting = new Map(), pageErrors = [];
let onPaused = null;
ws.onmessage = e => {
  const m = JSON.parse(e.data);
  if (waiting.has(m.id)) { waiting.get(m.id)(m); waiting.delete(m.id); }
  if (m.method === "Runtime.exceptionThrown") pageErrors.push(m.params.exceptionDetails?.exception?.description || m.params.exceptionDetails?.text);
  if (m.method === "Fetch.requestPaused") Promise.resolve(onPaused?.(m.params)).catch(err => pageErrors.push(`Fetch: ${err.message}`));
};
const cdp = (method, params = {}) => new Promise((resolve, reject) => {
  const id = ++seq;
  waiting.set(id, m => m.error ? reject(new Error(`${method}: ${m.error.message}`)) : resolve(m.result));
  ws.send(JSON.stringify({ id, method, params }));
});
await cdp("Runtime.enable");
await cdp("Page.enable");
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
    if (Date.now() > end) throw new Error(`Timeout nach ${ms} ms: ${what}\n  Einrichtung: ${await js(`document.querySelector(".ob")?.innerText`)}\n  Seitenleiste: ${await js(`document.querySelector("#sideState")?.textContent`)}`);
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
async function open() {
  await cdp("Page.navigate", { url: "about:blank" });
  await cdp("Page.navigate", { url: `${base}/` }); // ohne ?mock=: der Stand des Tests bleibt
  await until(`location.href.startsWith("http") && document.readyState === "complete" && typeof S === "object" && !!S.status && !!S.config`, "Seite geladen");
}
const assert = (c, msg) => { if (!c) throw new Error(msg); };
async function shot(name) {
  if (!process.env.SHOTS) return;
  mkdirSync(process.env.SHOTS, { recursive: true });
  const { data } = await cdp("Page.captureScreenshot", { format: "png" });
  writeFileSync(join(process.env.SHOTS, `${name}.png`), Buffer.from(data, "base64"));
}
/* Antworten des Mock-Servers unterwegs ändern oder zurückhalten, ohne ihn selbst anzufassen */
async function intercept(path, stage, handler, run) {
  onPaused = handler;
  await cdp("Fetch.enable", { patterns: [{ urlPattern: `*${path}`, requestStage: stage }] });
  try { await run(); } finally { await cdp("Fetch.disable"); onPaused = null; }
}
const respond = (p, code, body) => cdp("Fetch.fulfillRequest", { requestId: p.requestId, responseCode: code, responseHeaders: [{ name: "Content-Type", value: "application/json" }], body: Buffer.from(JSON.stringify(body)).toString("base64") });

const text = sel => `document.querySelector(${JSON.stringify(sel)})?.textContent`;
const side = text("#sideState");
const atStep = n => until(`document.querySelector(".ob-panel")?.dataset.step === "${n}"`, `Einrichtung bei Schritt ${n + 1}`);
const closed = () => until(`!document.querySelector(".ob") && !document.querySelector(".app").inert`, "Einrichtung geschlossen");
const remembered = `localStorage.getItem("tell.onboardingStep")`;
const next = () => clickSelector(".ob-foot .primary");
const completions = async () => (await mock("/__mock/state")).configPosts.filter(p => "onboardingDone" in p);
async function stillOpen(how, step) {
  await closed();
  await served("/api/status"); // ein Speichern nach dem Schließen wäre jetzt angekommen
  assert((await completions()).length === 0 && (await mock("/__mock/state")).config.onboardingDone === false, `${how} speichert onboardingDone: ${JSON.stringify(await completions())}`);
  assert(await js(remembered) === String(step), `${how}: gemerkter Schritt ${await js(remembered)} statt ${step}`);
}

const tests = {
  async "Esc und „Später“ unterbrechen nur, erst Schritt 4 schließt ab"() {
    await mock("/__mock/engine?ready=1");
    await open();
    await atStep(0);
    await next();
    await atStep(1);
    await esc();
    await stillOpen("Esc", 1);
    await open();
    await atStep(1);
    await shot("fortgesetzt-nach-esc");
    await next();
    await atStep(2);
    await clickSelector(".ob-skip");
    await stillOpen("„Später“", 2);
    // Wiederöffnen im selben Fenster
    await js(`location.hash = "#/einstellungen/allgemein"`);
    await until(`!!document.querySelector("button.reopen")`, "Einstellungen offen");
    await js(`document.querySelector("button.reopen").scrollIntoView({ block: "center" })`);
    await clickSelector("button.reopen");
    await atStep(2);
    await next();
    await atStep(3);
    await esc();
    await stillOpen("Esc in Schritt 4", 3);
    await open();
    await atStep(3);
    await next();
    await closed();
    await until(`${remembered} === null`, "Schritt nach dem Abschluss vergessen");
    const done = await completions();
    assert(done.length === 1 && done[0].onboardingDone === true, `Abschluss nicht genau einmal gespeichert: ${JSON.stringify(done)}`);
    await open();
    await served("/api/status");
    assert(!(await js(`!!document.querySelector(".ob")`)), "Einrichtung kommt nach dem Abschluss wieder");
    // Erneut ansehen beginnt vorn und merkt sich nichts
    await js(`location.hash = "#/einstellungen/allgemein"`);
    await until(`!!document.querySelector("button.reopen")`, "Einstellungen offen");
    await js(`document.querySelector("button.reopen").scrollIntoView({ block: "center" })`);
    await clickSelector("button.reopen");
    await atStep(0);
    await next();
    await atStep(1);
    await esc();
    await closed();
    assert(await js(remembered) === null, "fertige Einrichtung merkt sich einen Schritt");
  },
  async "Anleitung passt zu Halten, Umschalten und Automatisch"() {
    await mock("/__mock/engine?ready=1");
    let mode;
    // Der Mock kennt `activationMode` nicht: in jede Antwort von /api/config eintragen, wie sie der echte Server liefert
    const patch = async p => {
      const { body, base64Encoded } = await cdp("Fetch.getResponseBody", { requestId: p.requestId });
      const config = { ...JSON.parse(base64Encoded ? Buffer.from(body, "base64").toString() : body), activationMode: mode };
      await cdp("Fetch.fulfillRequest", { requestId: p.requestId, responseCode: 200, responseHeaders: [{ name: "Content-Type", value: "application/json" }], body: Buffer.from(JSON.stringify(config)).toString("base64") });
    };
    await intercept("/api/config", "Response", patch, async () => {
      for (const [value, press, end] of [
        ["hold", "halten", "Loslassen, um einzufügen"],
        ["toggle", "tippen", "Nochmal tippen, um einzufügen"],
        ["auto", "tippen oder halten", "Loslassen oder nochmal tippen"],
      ]) {
        mode = value;
        await js(`localStorage.removeItem("tell.onboardingStep")`);
        await open();
        await atStep(0);
        await next();
        await atStep(1);
        const same = async (sel, want) => { const got = await js(text(sel)); assert(got === want, `${mode}: „${got}“ statt „${want}“`); };
        await same(".ob .lead", `${press[0].toUpperCase()}${press.slice(1)} und sprechen. ${end}.`);
        await shot(`taste-${mode}`);
        await next();
        await atStep(2);
        await same(".ob .lead", `AltGr ${press} und einen Satz sagen. ${end}.`);
        await mock("/__mock/recording?active=1");
        await until(`${side} === ${JSON.stringify(`Hört zu${end}`)}`, `Seitenleiste während der Aufnahme (${mode})`);
        await shot(`probe-${mode}`);
        await mock("/__mock/recording?active=0");
        await next();
        await atStep(3);
        await same(".ob .recap", `AltGr${press} und sprechen`);
      }
    });
  },
  async "Mikrofonliste: „Wird gesucht …“, bis sie da ist"() {
    const message = text(`dialog.setup-panel p[role="status"]`), retry = `!document.querySelector("dialog .mic-retry").hidden`;
    for (const [scenario, found] of [["onboarding", true], ["nomic", false]]) {
      await mock(`/__mock?scenario=${scenario}`);
      await js(`localStorage.setItem("tell.onboardingStep", "1")`);
      let held;
      await intercept("/api/mics", "Request", p => { held = p.requestId; }, async () => {
        await open();
        await atStep(1);
        await until(`${text(".setup-row .value")} === "Wird gesucht …"`, "Zeile Mikrofon lädt");
        await clickSelector(".setup-row");
        await until(`${message} === "Wird gesucht …"`, `Fenster Mikrofon lädt (${scenario})`);
        assert(!(await js(retry)), "„Erneut prüfen“ schon während des Ladens");
        await shot(`mikrofon-laedt-${scenario}`);
        assert(held, "Abruf der Mikrofone nicht angehalten");
        await cdp("Fetch.continueRequest", { requestId: held });
        await until(found ? `${message}.startsWith("Sag kurz zum Test")` : `${message}.startsWith("Kein Mikrofon gefunden")`, `Fenster Mikrofon nach dem Laden (${scenario})`);
        assert(await js(retry) === !found, "„Erneut prüfen“ nur ohne Mikrofon");
        assert(await js(`document.querySelector("dialog select").value === (S.config.mic || "") && document.querySelector("dialog select").options.length > 1 === ${found}`), `Auswahl nach dem Laden (${scenario}): ${await js(`document.querySelector("dialog select").outerHTML + document.querySelector("dialog select").value + "/" + S.config.mic`)}`);
      });
    }
  },
  async "Probe ohne fertiges Modell: gesichert und nochmal sprechen"() {
    const saved = "Deine Probe ist gesichert. Sprich den Satz noch einmal, sobald das Modell bereit ist.";
    const hint = text(".ob-try .ob-ok");
    const record = async () => {
      await mock("/__mock/recording?active=1");
      await until(`${hint} === "Ich höre zu …"`, "Aufnahme läuft");
      await mock("/__mock/recording?active=0");
    };
    await mock("/__mock/engine?ready=0");
    await mock("/__mock/pending?n=1"); // eine ältere offene Aufnahme ist keine Probe
    await js(`localStorage.setItem("tell.onboardingStep", "2")`);
    await open();
    await atStep(2);
    // Abgebrochen: nichts gesichert, also auch nicht behaupten
    await record();
    await until(`${hint} === "Du kannst loslegen, sobald das Modell bereit ist."`, "Hinweis nach abgebrochener Probe");
    await record();
    await mock("/__mock/pending?n=2");
    await until(`${hint} === ${JSON.stringify(saved)}`, "Hinweis nach gesicherter Probe");
    await shot("probe-ohne-modell");
    await mock("/__mock/engine?ready=1");
    await until(`${text(".ob-foot .left")} === "Sprachmodell bereit" && ${hint} !== ${JSON.stringify(saved)}`, "Hinweis weg, sobald das Modell bereit ist");
  },
  async "Mikrofonliste scheitert: Ladefehler, dann „Erneut versuchen“"() {
    const message = text(`dialog.setup-panel p[role="status"]`), row = text(".setup-row .value");
    const buttons = `[...document.querySelectorAll("dialog .mic-retry button")].filter(b => b.getClientRects().length).map(b => b.textContent.trim()).join("|")`;
    const failed = `${message} === "Die Mikrofonliste konnte nicht geladen werden." && ${buttons} === "Erneut versuchen"`;
    await js(`localStorage.setItem("tell.onboardingStep", "1")`);
    let broken = true, asked = 0;
    await intercept("/api/mics", "Request", p => {
      asked++;
      return broken ? respond(p, 500, { ok: false, error: "Audiodienst antwortet nicht." }) : cdp("Fetch.continueRequest", { requestId: p.requestId });
    }, async () => {
      await open();
      await atStep(1);
      await until(`${row} === "Nicht geladen"`, "Zeile Mikrofon nennt den Ladefehler");
      await clickSelector(".setup-row");
      await until(failed, "Fenster Mikrofon nennt den Ladefehler");
      await shot("mikrofon-ladefehler");
      // Noch ein Fehlschlag bleibt ein Ladefehler
      await clickSelector("dialog .mic-retry:not([hidden]) button");
      await until(`document.querySelectorAll("dialog.setup-panel").length === 1 && !document.querySelector("dialog .mic-retry button:disabled") && ${failed}`, "zweiter Ladefehler");
      assert(asked === 2, `${asked} statt 2 Abrufe`);
      broken = false;
      await clickSelector("dialog .mic-retry:not([hidden]) button");
      await until(`${message}?.startsWith("Sag kurz zum Test") && document.querySelector("dialog select").options.length > 1 && ${buttons} === ""`, "Mikrofone nach erneutem Versuch");
      assert(!["Nicht geladen", "Zugriff prüfen"].includes(await js(row)), `Zeile Mikrofon nach dem Laden: ${await js(row)}`);
      await shot("mikrofon-nach-erneutem-versuch");
    });
  },
  async "Probe: gescheiterter erster Verlaufsabruf wird nachgeholt"() {
    const hint = text(".ob-try .ob-ok"), restore = `!document.querySelector(".ob-try .restore").hidden`;
    const record = async () => {
      await mock("/__mock/recording?active=1");
      await until(`${hint} === "Ich höre zu …"`, "Aufnahme läuft");
      await mock("/__mock/recording?active=0");
      await until(`${hint} !== "Ich höre zu …"`, "Aufnahme beendet");
    };
    await mock("/__mock/engine?ready=1");
    await js(`localStorage.setItem("tell.onboardingStep", "2")`);
    let items = [{ id: "alt", text: "Ein altes Diktat." }], asked = 0;
    await intercept("/api/history?limit=1", "Request", p => ++asked === 1
      ? respond(p, 500, { ok: false, error: "Verlauf nicht lesbar." }) : respond(p, 200, { ok: true, items }), async () => {
      await open();
      await atStep(2);
      const end = Date.now() + 8000;
      while (asked < 2) { assert(Date.now() < end, "Vergleichsstand wird nicht nachgeholt"); await sleep(50); }
      await served("/api/status");
      assert(asked === 2, `Vergleichsstand nach dem Erfolg erneut geholt: ${asked} Abrufe`);
      // Aufnahme ohne Ergebnis: Der alte Eintrag ist kein neues Diktat
      await record();
      await served("/api/status");
      assert(asked === 3 && !(await js(restore)), `alter Eintrag gilt als neues Diktat (${asked} Abrufe)`);
      items = [{ id: "neu", text: "Mein erstes Diktat." }, ...items];
      await record();
      await until(restore, "neues Diktat erkannt");
      await shot("probe-diktat-erkannt");
      await clickSelector(".ob-try .restore");
      await until(`document.querySelector(".ob-try textarea").value === "Mein erstes Diktat." && ${hint}.startsWith("Sitzt.")`, "neues Diktat übernommen");
    });
  },
};

let failed = 0;
for (const [name, fn] of Object.entries(tests)) {
  await mock("/__mock?scenario=onboarding");
  await open();
  await js(`localStorage.clear()`);
  pageErrors.length = 0;
  const t0 = Date.now();
  try { await fn(); assert(!pageErrors.length, `Seitenfehler: ${pageErrors.join("\n")}`); console.log(`ok   ${name} (${((Date.now() - t0) / 1000).toFixed(1)} s)`); }
  catch (e) { failed++; console.log(`FAIL ${name}\n     ${e.message}`); }
}
console.log(failed ? `${failed} von ${Object.keys(tests).length} Wegen rot` : `alle ${Object.keys(tests).length} Wege frei`);
ws.close();
process.exit(failed ? 1 : 0);
