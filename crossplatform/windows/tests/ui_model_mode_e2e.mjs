#!/usr/bin/env node
// Browser-E2E: Tastenmodus und Erststart-Download des Sprachmodells in der echten Oberfläche (`ui/`), ausgeliefert
// vom echten Rust-Server (`cargo run --features test-model-feed --example model-ui-e2e`: `Server::start`, `App`, `ModelSetup`, `ModelDownloader`,
// TCP-Transport) gegen einen echten HTTP-Modellserver auf 127.0.0.1. Keine Attrappe der API. Echte Maus über das
// DevTools-Protokoll in Headless-Chrome; Node 22+ (globales WebSocket).
//
//   node crossplatform/windows/tests/ui_model_mode_e2e.mjs      (CHROME=/pfad/zu/chrome überschreibt, SHOTS=<Ordner> für Bilder,
//                                                                ONLY=<Teil des Testnamens> wählt Tests aus)
//
// Wege:
//   1. Erststart ohne Modell: Banner „Sprachmodell fehlt“ → laden → Fortschritt (MB und %) → Abbrechen → „Wird
//      abgebrochen …“ (Knopf gesperrt) → „Download abgebrochen“ → Server meldet 503 → Fehler mit „Erneut laden“ → erneut
//      laden → Banner verschwindet ganz, „Bereit“, nach dem Neuladen bleibt es weg.
//   2. Fehlermeldung mit HTML/Script (echte Status-Antwort, nur `modelDownload.message` ausgetauscht): steht als Klartext
//      im Banner, kein Element entsteht, kein Script läuft.
//   3. Modell schon installiert: kein Banner, kein Download.
//   4. Tastenmodus: Automatisch → Umschalten → Gedrückt halten, je gespeichert und nach dem Neuladen angezeigt, die
//      Unterzeile von „Taste zum Diktieren“ folgt dem Modus; während des Speicherns ist die Auswahl `aria-disabled`; ein
//      abgelehntes Speichern (Server antwortet 400) setzt die Auswahl zurück und hängt nicht.
//   5. Diktiersprachen: Automatisch → Deutsch → Deutsch und Englisch → zurück, je in `config.json` gespeichert und nach dem
//      Neuladen angezeigt; ein abgelehntes Speichern lässt die alte Auswahl stehen.
//   Je Lauf in breitem und schmalem Fenster (1280×860 und 420×860): kein seitlicher Überlauf, 0 Seitenfehler. Das Fixture
//   endet regulär (stdin zu), sein Datenordner ist danach weg; Strg+C und SIGTERM räumen genauso auf.
import { spawn, execFileSync } from "node:child_process";
import { mkdtempSync, mkdirSync, rmSync, existsSync, writeFileSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const crate = resolve(here, "..");
const CHROME = process.env.CHROME || ["google-chrome", "chromium", "chromium-browser"].find(c => ["/usr/bin", "/usr/local/bin"].some(d => existsSync(join(d, c)))) || "google-chrome";
const procs = [];
const profile = mkdtempSync(join(tmpdir(), "tell-model-e2e-"));
const killAll = () => { for (const p of procs) { if (p.exitCode !== null || p.signalCode !== null) continue; try { process.kill(-p.pid, "SIGKILL"); } catch {} try { p.kill("SIGKILL"); } catch {} } };
const cleanup = () => { killAll(); try { rmSync(profile, { recursive: true, force: true, maxRetries: 5 }); } catch {} };
process.on("exit", cleanup);
const sleep = ms => new Promise(r => setTimeout(r, ms));
const exited = p => p.exitCode !== null || p.signalCode !== null;
/* Regulär beenden: stdin zu (das Fixture endet und räumt seinen Datenordner auf), nach 2 s Gnadenfrist hart */
async function stopGracefully(p, graceMs = 2000) {
  if (exited(p)) return true;
  const done = new Promise(r => p.once("exit", () => r(true)));
  try { p.stdin.end(); } catch {}
  if (await Promise.race([done, sleep(graceMs).then(() => false)])) return true;
  try { process.kill(-p.pid, "SIGKILL"); } catch {} try { p.kill("SIGKILL"); } catch {}
  return false;
}
let stopping = false;
for (const sig of ["SIGINT", "SIGTERM"]) {
  process.on(sig, async () => {
    if (stopping) return;
    stopping = true;
    console.log(`${sig}: räume auf …`);
    await Promise.all(procs.filter(p => p.stdin && !exited(p)).map(p => stopGracefully(p)));
    cleanup();
    process.exit(sig === "SIGINT" ? 130 : 143);
  });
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
const exampleExe = (() => {
  const build = process.env.TELL_E2E_BUILD ? readFileSync(process.env.TELL_E2E_BUILD, "utf8") : execFileSync("cargo", ["build", "--features", "test-model-feed", "--example", "model-ui-e2e", "--message-format=json-render-diagnostics"], { cwd: crate, encoding: "utf8", maxBuffer: 64 << 20, stdio: ["ignore", "pipe", "inherit"] });
  return build.split("\n").filter(Boolean).map(l => { try { return JSON.parse(l); } catch { return null; } }).find(m => m && m.reason === "compiler-artifact" && m.target?.name === "model-ui-e2e" && m.executable)?.executable;
})();
if (!exampleExe) throw new Error("Beispielbinary model-ui-e2e nicht gefunden");

async function fixture(installed) {
  const args = installed ? ["--installed"] : [];
  const { p, m } = await launch(exampleExe, args, /(\{"(?:ctl|ui|home)":[^\n]*\})/, 900_000, { cwd: crate });
  const info = JSON.parse(m[1]);
  return { ...info, stop: () => stopGracefully(p) };
}

const { m: wsMatch } = await launch(CHROME, ["--headless=new", "--remote-debugging-port=0", `--user-data-dir=${profile}`, "--no-first-run", "--no-default-browser-check", "--window-size=1280,860", "about:blank"], /(ws:\/\/\S+)/, 20000);
const devtools = new URL(wsMatch[1]).host;
const target = (await (await fetch(`http://${devtools}/json/list`)).json()).find(t => t.type === "page");
const ws = new WebSocket(target.webSocketDebuggerUrl);
await new Promise((r, j) => { ws.onopen = r; ws.onerror = j; });
let seq = 0;
const waiting = new Map(), handlers = new Map();
const pageErrors = [];
ws.onmessage = e => {
  const m = JSON.parse(e.data);
  if (m.id && waiting.has(m.id)) { waiting.get(m.id)(m); waiting.delete(m.id); return; }
  if (m.method === "Runtime.exceptionThrown") pageErrors.push(m.params.exceptionDetails?.exception?.description || m.params.exceptionDetails?.text);
  if (m.method === "Runtime.consoleAPICalled" && m.params.type === "error") pageErrors.push(m.params.args.map(a => a.value ?? a.description).join(" "));
  handlers.get(m.method)?.(m.params);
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
    if (Date.now() > end) throw new Error(`Zeitgrenze ${ms} ms: ${what}\n  Banner: ${await js(`document.querySelector("#modelSlot")?.textContent`)}\n  Seitenleiste: ${await js(`document.querySelector("#sideState")?.textContent`)}`);
    await sleep(80);
  }
}
async function clickSelector(sel) {
  const box = await js(`(() => { const n = document.querySelector(${JSON.stringify(sel)}); if (!n) return null; n.scrollIntoView({ block: "center" }); const r = n.getBoundingClientRect(); return r.width ? [r.left + r.width / 2, r.top + r.height / 2] : null; })()`);
  if (!box) throw new Error(`nicht sichtbar: ${sel}`);
  for (const type of ["mousePressed", "mouseReleased"]) await cdp("Input.dispatchMouseEvent", { type, x: box[0], y: box[1], button: "left", clickCount: 1 });
}
async function open(url) {
  await cdp("Page.navigate", { url });
  await until(`document.readyState === "complete" && typeof S === "object" && !!S.status`, "Seite geladen mit Status");
}
const assert = (c, msg) => { if (!c) throw new Error(msg); };
let viewport = "";
async function shot(name) {
  if (!process.env.SHOTS) return;
  mkdirSync(process.env.SHOTS, { recursive: true });
  const { data } = await cdp("Page.captureScreenshot", { format: "png" });
  writeFileSync(join(process.env.SHOTS, `${name}-${viewport}.png`), Buffer.from(data, "base64"));
}
const ctl = (f, q) => fetch(`${f.ctl}?${q}`).then(r => r.json());
const banner = `document.querySelector("#modelSlot .banner")`;
const bannerState = `${banner}?.dataset.modelState`;
const noOverflow = async what => { const o = await js(`document.documentElement.scrollWidth - innerWidth`); assert(o <= 1, `${what}: ${o}px seitlicher Überlauf`); };

const tests = {
  async "Erststart: laden, Fortschritt, abbrechen, Fehler, erneut laden, Banner verschwindet"(f) {
    await ctl(f, "drip=25&fail=0");
    await open(f.ui);
    await until(`${bannerState} === "idle"`, "Banner „Sprachmodell fehlt“");
    assert(!(await js(`document.querySelector("#modelSlot").hidden`)), "Banner sichtbar");
    assert(await js(`${banner}.textContent.includes("Sprachmodell fehlt")`), "Titel");
    await noOverflow("Banner idle");
    await clickSelector(`#modelSlot [data-model-act=download]`);
    await until(`${bannerState} === "downloading" && /\\d+ von \\d+ MB · \\d+ %/.test(${banner}.textContent) && parseFloat(document.querySelector("#modelSlot .mbar > i").style.width) > 0`, "Fortschritt mit MB und Prozent", 15000);
    assert(await js(`document.querySelector("#sideState").textContent.includes("Sprachmodell wird geladen")`), "Seitenleiste zeigt Download");
    await noOverflow("Banner downloading");
    await shot("banner-downloading");
    // Jeden gezeichneten Banner-Zustand mitschreiben: „Wird abgebrochen …“ muss mit gesperrtem Knopf erscheinen
    await js(`window.__seen = []; new MutationObserver(() => { const b = document.querySelector("#modelSlot .banner"); const a = b && b.querySelector("[data-model-act]"); if (b) window.__seen.push({ state: b.dataset.modelState, disabled: !!a?.disabled, aria: a?.getAttribute("aria-disabled"), text: b.textContent }); }).observe(document.querySelector("#modelSlot"), { childList: true, subtree: true, characterData: true }); true`);
    const t0 = Date.now();
    await clickSelector(`#modelSlot [data-model-act=cancel]`);
    await until(`${bannerState} === "cancelled" && ${banner}.textContent.includes("Download abgebrochen")`, "Abbruch sichtbar", 6000);
    assert(Date.now() - t0 < 5000, "Abbruch hängt nicht");
    const seen = await js(`window.__seen`);
    const cancelling = seen.find(x => x.state === "cancelling");
    assert(cancelling, `Zwischenzustand „Wird abgebrochen“ nie gezeigt: ${JSON.stringify(seen.map(x => x.state))}`);
    assert(cancelling.disabled && cancelling.aria === "true" && cancelling.text.includes("Wird abgebrochen …"), `Knopf während des Abbruchs gesperrt: ${JSON.stringify(cancelling)}`);
    assert(!seen.slice(seen.indexOf(cancelling)).some(x => x.state === "downloading"), "kein Rücksprung auf „lädt“ nach dem Abbruch");
    assert(await js(`!document.querySelector("#modelSlot [data-model-act]").disabled`), "Knopf wieder bedienbar");

    await ctl(f, "fail=503&drip=0");
    await clickSelector(`#modelSlot [data-model-act=download]`);
    await until(`${bannerState} === "failed" && ${banner}.textContent.includes("HTTP 503") && ${banner}.textContent.includes("Erneut laden")`, "Fehler mit Erneut laden", 10000);
    await shot("banner-failed");

    await ctl(f, "fail=0&drip=0");
    await clickSelector(`#modelSlot [data-model-act=download]`);
    await until(`document.querySelector("#modelSlot").hidden && !document.querySelector("#modelSlot").firstChild`, "Banner verschwindet nach ready", 20000);
    await until(`document.querySelector("#sideState").textContent.includes("Bereit")`, "Seitenleiste Bereit (Erkennung geladen)", 8000);
    await open(f.ui);
    await sleep(1800);
    assert(await js(`document.querySelector("#modelSlot").hidden && !document.querySelector("#modelSlot .banner")`), "nach Neuladen kein Banner");
  },
  async "Fehlermeldung mit HTML/Script steht nur als Klartext im Banner"(f) {
    // Echte Status-Antwort des Servers, nur `modelDownload` wird gegen eine Meldung mit Markup getauscht
    const payload = `<img src=x onerror="window.__xss=1"><script>window.__xss=2</script><b>fett</b>`;
    await open(f.ui);
    await js(`delete window.__xss; true`);
    await cdp("Fetch.enable", { patterns: [{ urlPattern: "*/api/status*", requestStage: "Response" }] });
    handlers.set("Fetch.requestPaused", async p => {
      try {
        const r = await cdp("Fetch.getResponseBody", { requestId: p.requestId });
        const st = JSON.parse(r.base64Encoded ? Buffer.from(r.body, "base64").toString("utf8") : r.body);
        st.modelDownload = { state: "failed", reason: "manifest", message: payload, retryable: false, installed: false };
        st.modelInstalled = false;
        await cdp("Fetch.fulfillRequest", { requestId: p.requestId, responseCode: 200, responseHeaders: [{ name: "Content-Type", value: "application/json" }, { name: "Cache-Control", value: "no-store" }], body: Buffer.from(JSON.stringify(st)).toString("base64") });
      } catch { await cdp("Fetch.continueRequest", { requestId: p.requestId }).catch(() => {}); }
    });
    try {
      await until(`${bannerState} === "failed" && ${banner}.textContent.includes(${JSON.stringify(payload)})`, "Meldung als Klartext im Banner", 8000);
      await sleep(600); // einem fehlerhaften <img> Zeit für onerror geben
      assert(await js(`window.__xss === undefined`), "Script aus der Meldung ist gelaufen");
      assert(await js(`document.querySelectorAll("#modelSlot img, #modelSlot script, #modelSlot b").length === 0`), "Markup aus der Meldung im Banner");
      const visible = await js(`(() => { const s = document.querySelector("#modelSlot [data-model-sub]"); const r = s.getBoundingClientRect(); return r.width > 0 && r.height > 0 && s.innerText.includes(${JSON.stringify(payload)}); })()`);
      assert(visible, "Klartext sichtbar im Banner");
      await noOverflow("Banner mit langer Meldung");
      await shot("banner-xss-text");
    } finally {
      handlers.delete("Fetch.requestPaused");
      await cdp("Fetch.disable");
    }
  },
  async "Diktiersprachen: mehrere wählen, gespeichert, nach dem Neuladen gezeigt, 400 ändert nichts"(f) {
    const label = `document.querySelector("#dictationLanguages")?.textContent`;
    const chosen = `[...document.querySelectorAll('.setup-panel .cap[aria-checked="true"]')].map(c => c.dataset.lang).join(",")`;
    const stored = `GET("/api/config").then(c => c.languages)`;
    const settings = async () => { await js(`location.hash = "#/einstellungen/diktieren"`); await until(`!!document.querySelector("#dictationLanguages")`, "Zeile Diktiersprachen"); };
    const tap = async (lang, want, name) => {
      await clickSelector(`.setup-panel [data-lang="${lang}"]`);
      await until(`${chosen} === ${JSON.stringify(want)} && ${label} === ${JSON.stringify(name)} && !document.querySelector('.setup-panel .caps[aria-busy="true"]')`, `Auswahl ${want}`);
      assert(await js(stored) === want, `gespeichert: ${want}`);
    };
    await open(f.ui);
    await settings();
    assert(await js(label) === "Automatisch", "ohne Einstellung automatisch");
    await clickSelector("#dictationLanguages");
    await until(`${chosen} === "auto"`, "Automatisch angekreuzt");
    await tap("de", "de", "Deutsch");
    await tap("en", "de,en", "Deutsch, Englisch");
    await noOverflow("Diktiersprachen");
    await shot("languages");

    await js(`window.realFetch = window.fetch; window.fetch = (u, o) => o?.method === "POST" && String(u).includes("/api/config") ? Promise.resolve(new Response('{"ok":false,"error":"Nein"}', { status: 400, headers: { "Content-Type": "application/json" } })) : window.realFetch(u, o); true`);
    await clickSelector(`.setup-panel [data-lang="ja"]`);
    await until(`document.querySelector("#toast").textContent.includes("Nein") && !document.querySelector('.setup-panel .caps[aria-busy="true"]')`, "Hinweis bei 400");
    assert(await js(chosen) === "de,en", "alte Auswahl bleibt");

    await cdp("Page.reload");
    await until(`document.readyState === "complete" && typeof S === "object" && !!S.status && !window.realFetch`, "neu geladen");
    await settings();
    await until(`${label} === "Deutsch, Englisch"`, "Auswahl nach dem Neuladen");
    await clickSelector("#dictationLanguages");
    await tap("de", "en", "Englisch");
    await tap("en", "auto", "Automatisch");
    await clickSelector(".setup-panel .dlg-f button");
    await until(`!document.querySelector(".setup-panel")`, "Fertig schließt die Auswahl");
  },
  async "Tastenmodus: Automatisch → Umschalten → Gedrückt halten, gespeichert und nach dem Neuladen gezeigt"(f) {
    const settings = f.ui + "#/einstellungen/diktieren";
    const pressed = `document.querySelector('#activationMode button[aria-pressed=true]')?.dataset.v`;
    const saved = `GET("/api/config").then(c => c.activationMode)`;
    await open(settings);
    await until(`!!document.querySelector("#activationMode")`, "Tastenmodus-Auswahl");
    assert(await js(pressed) === "auto", "Standard Automatisch");
    assert((await js(`document.querySelector("[data-mode-hint]").textContent`)).includes("gedrückt halten diktiert sofort"), "Erklärung Automatisch");
    const keyHint = `document.querySelector("[data-key-hint]")?.textContent`;
    assert(await js(keyHint) === "Tippen oder halten, sprechen.", "Unterzeile Taste bei Automatisch");
    // Seitenleiste unter „Bereit“: Kurzanleitung passend zum Modus (Mac), nicht immer „halten und sprechen“
    const sideHint = `document.querySelector("#sideState").textContent`;
    await until(`${sideHint}.includes("Bereit") && ${sideHint}.endsWith("tippen oder halten")`, "Seitenleiste Automatisch", 8000);
    await noOverflow("Einstellungen");
    for (const [v, hint, key, side] of [["toggle", "nochmal tippen stoppt", "Tippen, sprechen, nochmal tippen.", "zum Starten/Stoppen"], ["hold", "solange die Taste gehalten wird", "Halten, sprechen, loslassen.", "halten und sprechen"]]) {
      await clickSelector(`#activationMode button[data-v=${v}]`);
      await until(`${pressed} === "${v}" && document.querySelector("[data-mode-hint]").textContent.includes("${hint}") && ${keyHint} === "${key}"`, `Auswahl ${v}`);
      await until(`${saved}.then(m => m === "${v}")`, `gespeichert ${v}`);
      await until(`${sideHint}.endsWith("${side}")`, `Seitenleiste ${v}`, 8000);
      await until(`!document.querySelector("#activationMode").hasAttribute("aria-disabled")`, `Auswahl nach Speichern ${v} wieder frei`);
      // Kaltstart mit langsamer Konfiguration: unter „Bereit“ steht nie kurz der Hinweis für „Automatisch“
      const { identifier } = await cdp("Page.addScriptToEvaluateOnNewDocument", { source: `(() => {
        const real = window.fetch;
        window.fetch = async (path, opts) => { if (String(path) === "/api/config" && opts?.method === "GET") await new Promise(r => setTimeout(r, 400)); return real(path, opts); };
        window.__hints = [];
        new MutationObserver(() => { const t = document.querySelector("#sideState")?.textContent || ""; if (t.startsWith("Bereit") && window.__hints.at(-1) !== t) window.__hints.push(t); })
          .observe(document, { childList: true, subtree: true, characterData: true });
      })()` });
      await cdp("Page.reload"); // `open` mit gleicher Hash-Adresse lädt nicht neu
      await until(`window.__hints?.length > 0`, `Status nach Kaltstart ${v}`, 8000);
      await cdp("Page.removeScriptToEvaluateOnNewDocument", { identifier });
      const hints = await js(`window.__hints`);
      assert(hints.length === 1 && hints[0].endsWith(side), `Hinweis blitzt beim Start auf (${v}): ${JSON.stringify(hints)}`);
      await until(`${pressed} === "${v}" && ${keyHint} === "${key}"`, `nach Neuladen ${v}`);
      await shot(`settings-${v}`);
    }
    // Abgelehntes Speichern: zurück auf den gespeicherten Wert, Fehlerhinweis, nichts hängt
    await cdp("Fetch.enable", { patterns: [{ urlPattern: "*/api/config*", requestStage: "Request" }] });
    let duringSave = null;
    handlers.set("Fetch.requestPaused", async p => {
      // Während der Server „antwortet“: Auswahl für Hilfstechnik gesperrt
      if (p.request.method === "POST") duringSave = await js(`document.querySelector("#activationMode").getAttribute("aria-disabled")`);
      if (p.request.method === "POST") await cdp("Fetch.fulfillRequest", { requestId: p.requestId, responseCode: 400, responseHeaders: [{ name: "Content-Type", value: "application/json" }], body: btoa(JSON.stringify({ error: "activationMode: auto, toggle oder hold erwartet." })) });
      else await cdp("Fetch.continueRequest", { requestId: p.requestId });
    });
    try {
      await clickSelector(`#activationMode button[data-v=auto]`);
      await until(`${pressed} === "hold" && document.querySelector("#toast").textContent.includes("Tastenmodus konnte nicht gespeichert werden")`, "Rücksprung und Hinweis bei 400");
      assert(!(await js(`document.querySelector("#activationMode").dataset.disabled`)), "Auswahl wieder bedienbar");
      assert(duringSave === "true", `aria-disabled während des Speicherns: ${duringSave}`);
      assert(await js(`!document.querySelector("#activationMode").hasAttribute("aria-disabled")`), "aria-disabled danach entfernt");
      assert(await js(keyHint) === "Halten, sprechen, loslassen.", "Unterzeile zurück auf hold");
    } finally {
      handlers.delete("Fetch.requestPaused");
      await cdp("Fetch.disable");
    }
    assert(await js(saved) === "hold", "Server behält hold");
    await clickSelector(`#activationMode button[data-v=auto]`);
    await until(`${saved}.then(m => m === "auto")`, "zurück auf auto");
    await open(settings);
    await until(`${pressed} === "auto"`, "nach Neuladen auto");
  },
};

/* Einrichtung beim ersten Start, eigenes Fixture: der Test endet mit geladenem Modell */
const onboardingTest = async f => {
  const left = `document.querySelector(".ob-foot .left")`, text = `${left}.textContent`;
  const retry = `.ob-foot .model-retry`;
  // Fußzeile und Download-Zustand in jedem gezeichneten Bild mitschreiben: „fehlt“ darf auch nicht kurz aufblitzen
  const watch = () => js(`(() => { const seen = window.__foot = []; const frame = () => { if (seen !== window.__foot) return; const now = [S.status?.modelDownload?.state, ${left}?.textContent]; if (String(now) !== String(seen.at(-1))) seen.push(now); requestAnimationFrame(frame); }; frame(); return true; })()`);
  const neverMissing = async what => {
    const busy = (await js(`window.__foot`)).filter(([state]) => ["downloading", "verifying", "installing"].includes(state));
    assert(busy.length && !busy.some(([, t]) => t.includes("fehlt")), `${what}: ${JSON.stringify(busy.slice(0, 4))}`);
  };
  const progress = what => until(`/^Sprachmodell wird geladen …\\d+ %$/.test(${text}) && parseFloat(${left}.querySelector(".mbar > i").style.width) > 0 && Number(${left}.querySelector(".mbar").getAttribute("aria-valuenow")) > 0 && !document.querySelector("${retry}")`, what, 15000);

  await ctl(f, "drip=25&fail=0");
  await open(f.ui);
  await js(`POST("/api/config", { onboardingDone: false })`);
  await js(`POST("/api/model/download", {})`);
  await cdp("Page.reload");
  await until(`!!document.querySelector(".ob-foot .left") && !!S.status?.modelError`, "Einrichtung offen, Erkennung meldet fehlendes Modell");
  await watch();
  await sleep(1000);
  await neverMissing("„fehlt“ trotz laufendem Download");
  await progress("Fortschritt in der Einrichtung");
  const first = await js(`Number(${left}.querySelector(".mbar").getAttribute("aria-valuenow"))`);
  await until(`Number(${left}.querySelector(".mbar")?.getAttribute("aria-valuenow")) > ${first}`, "Fortschritt wächst");
  await neverMissing("„fehlt“ während des Downloads");
  assert(await js(`document.querySelector("#sideState").textContent.includes("Sprachmodell wird geladen")`), "Seitenleiste zeigt Download");
  await noOverflow("Einrichtung mit Fortschritt");
  await shot("onboarding-downloading");

  await js(`POST("/api/model/cancel", {})`);
  await until(`${text}.includes("Sprachmodell fehlt") && !!document.querySelector("${retry}")`, "nach Abbruch „Erneut laden“", 8000);
  await noOverflow("Einrichtung nach Abbruch");
  await shot("onboarding-cancelled");

  await ctl(f, "fail=503&drip=0");
  await clickSelector(retry);
  await until(`S.status.modelDownload.state === "failed" && ${text}.includes("Sprachmodell fehlt") && ${left}.title.includes("HTTP 503") && !!document.querySelector("${retry}")`, "nach Fehler „Erneut laden“ mit Grund", 10000);

  await ctl(f, "fail=0&drip=25");
  await watch();
  await clickSelector(retry);
  await progress("Fortschritt nach „Erneut laden“");
  await neverMissing("„fehlt“ nach „Erneut laden“");
  await ctl(f, "drip=0");
  await until(`${text} === "Sprachmodell bereit"`, "Sprachmodell bereit", 20000);
};

const installedTest = async f => {
  await open(f.ui);
  await sleep(3500); // zwei Statusabfragen
  assert(await js(`document.querySelector("#modelSlot").hidden && !document.querySelector("#modelSlot").firstChild`), "kein Banner mit installiertem Modell");
  assert(await js(`S.status.modelDownload.state === "ready" && S.status.modelInstalled === true`), "Status ready");
  assert((await ctl(f, "read=1")).hits === 0, "kein Download mit installiertem Modell");
  assert(await js(`document.querySelector("#sideState").textContent.includes("Bereit")`), "Bereit");
};

let failed = 0;
for (const [w, h, label] of [[1280, 860, "breit"], [420, 860, "schmal"]]) {
  await cdp("Emulation.setDeviceMetricsOverride", { width: w, height: h, deviceScaleFactor: 1, mobile: false });
  viewport = label;
  const only = process.env.ONLY || "";
  const runs = [[false, [["Einrichtung: Fortschritt statt „fehlt“, abbrechen, Fehler, erneut laden, bereit", onboardingTest]]], [false, Object.entries(tests)], [true, [["Modell installiert: kein Banner, kein Download", installedTest]]]]
    .map(([installed, list]) => [installed, list.filter(([name]) => name.includes(only))]).filter(([, list]) => list.length);
  for (const [installed, list] of runs) {
    let f;
    try { f = await fixture(installed); } catch (e) { console.log(`FAIL Start (${label})\n     ${e.message}`); failed++; continue; }
    for (const [name, fn] of list) {
      const before = pageErrors.length;
      try {
        await fn(f);
        assert(pageErrors.length === before, `Seitenfehler: ${pageErrors.slice(before).join(" | ")}`);
        console.log(`ok   ${name} (${label})`);
      } catch (e) { failed++; console.log(`FAIL ${name} (${label})\n     ${String(e.message).split("\n").join("\n     ")}`); }
    }
    // Die Seite fragt beim Beenden weiter, dicht an dicht: Auch dann darf keine Anfrage den Datenordner neu anlegen
    await js(`for (let i = 0; i < 4; i++) (async () => { try { for (;;) await GET("/api/status"); } catch {} })(); true`);
    const graceful = await f.stop();
    if (!graceful || existsSync(f.home)) { failed++; console.log(`FAIL Fixture-Ende (${label}): ${graceful ? "" : "nicht regulär beendet; "}${existsSync(f.home) ? "Datenordner bleibt liegen" : ""}`); }
  }
}
console.log(failed ? `${failed} fehlgeschlagen` : "alle grün");
ws.close();
cleanup();
process.exit(failed ? 1 : 0);
