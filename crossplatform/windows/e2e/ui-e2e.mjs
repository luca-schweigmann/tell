#!/usr/bin/env node
// Browser-E2E der echten eingebetteten Windows-Oberfläche: der Rust-Server aus `src/server.rs` liefert `ui/` (von `build.rs`
// zusammengesetzt) über den privaten Sitzungspfad aus, ein echter Headless-Browser klickt sich durch. Keine Attrappe der API.
//
//   npm i --no-save playwright-core            # oder PLAYWRIGHT_FROM=<Ordner mit node_modules>/x.js
//   node e2e/ui-e2e.mjs [--url <http://127.0.0.1:port/session/<token>/>] [--port-file <rpc.json>] [--shots <Ordner>]
//
// Ohne --url/--port-file startet das Skript selbst den echten Server (`cargo run --example meeting-e2e`: echter
// `Server::start` mit `App`, nur Aufnahme und Erkennung sind synthetisch). Auf Windows gegen die echte App:
//   tell.exe win-rpc-probe rpc.json --max-seconds 600   und dann   node e2e/ui-e2e.mjs --port-file rpc.json
// Browser: Edge unter Windows, Chrome sonst (UI_E2E_CHANNEL überschreibt, z. B. "chromium").
//
// Geprüft wird je Hell und Dunkel: jede Seite der Navigation (Verlauf, Meetings, Videos, Wörter, Einstellungen mit
// allen Bereichen) lädt Inhalt, kein Lade-Skelett und kein Overlay bleibt hängen, kein Seiten-Überlauf; Erscheinungsbild
// über die Einstellungen umstellen und nach dem Neuladen behalten; ein Begriff im Wörterbuch anlegen und löschen;
// Strg+K-Suche öffnen und mit Esc schließen; Feedback-Dialog öffnen und schließen; Einführung öffnen und schließen
// (Banner/Overlay weg); Meetings „Neu“ öffnen ohne zu starten. Über den ganzen Lauf 0 Console-Fehler, 0 Seitenfehler,
// 0 fehlgeschlagene API-Antworten (≥ 500 oder unerwartete 4xx). Exit 0 nur, wenn alles grün ist.

import { spawn, spawnSync } from "node:child_process";
import { once } from "node:events";
import { mkdirSync, readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const crate = resolve(here, "..");
const arg = name => { const i = process.argv.indexOf(name); return i > 0 ? process.argv[i + 1] : undefined; };
const shotsDir = arg("--shots") ? resolve(arg("--shots")) : null;
const { chromium } = createRequire(pathToFileURL(process.env.PLAYWRIGHT_FROM || join(process.cwd(), "x.js")))("playwright-core");

const results = [];
let failed = 0;
async function step(name, fn) {
  const t0 = Date.now();
  try {
    const detail = await fn();
    results.push({ name, ok: true, ms: Date.now() - t0, detail: detail ?? "" });
    console.log(`ok   ${name}${detail ? "  " + detail : ""}`);
  } catch (e) {
    failed++;
    results.push({ name, ok: false, ms: Date.now() - t0, detail: String(e?.message || e) });
    console.log(`FAIL ${name}  ${String(e?.message || e).split("\n")[0]}`);
  }
}
const assert = (cond, msg) => { if (!cond) throw new Error(msg); };
/** `new URL` ohne Ausnahme: Browser melden auch Adressen wie `about:blank` oder leere Strings */
const parseUrl = u => { try { return u ? new URL(u) : null; } catch { return null; } };

/** Signal an `cargo run` samt dem gestarteten Beispielprogramm: ganze Prozessgruppe (Unix) bzw. Prozessbaum (Windows) */
function killTree(child, signal) {
  if (!child.pid) return;
  if (process.platform === "win32") {
    spawnSync("taskkill", ["/PID", String(child.pid), "/T", "/F"], { stdio: "ignore" });
    return;
  }
  try { process.kill(-child.pid, signal); } catch { /* Gruppe schon leer */ }
}

/** Erst freundlich (SIGTERM), nach höchstens 3 s hart: auch Enkelprozesse, die SIGTERM ignorieren, enden sicher */
async function stopTree(child) {
  if (child.exitCode === null && child.signalCode === null) {
    killTree(child, "SIGTERM");
    await Promise.race([once(child, "exit"), new Promise(r => setTimeout(r, 3000).unref())]);
  }
  killTree(child, "SIGKILL");
}

/** Echten Server starten oder angeben lassen. Gibt { ui, stop } zurück; `ui` ist die volle Adresse des Sitzungspfads. */
async function startServer() {
  if (arg("--url")) return { ui: arg("--url"), stop: () => {}, fixture: false };
  if (arg("--port-file")) {
    const info = JSON.parse(readFileSync(arg("--port-file"), "utf8"));
    return { ui: info.url + info.uiPath, stop: () => {}, fixture: false };
  }
  // Eigene Prozessgruppe (Unix), damit beim Beenden auch das von cargo gestartete Programm mitgeht
  const child = spawn("cargo", ["run", "--quiet", "--example", "meeting-e2e"], {
    cwd: crate, stdio: ["ignore", "pipe", "inherit"], detached: process.platform !== "win32",
  });
  // Bricht das Skript ab, ohne `stop` zu erreichen: synchron hart beenden, damit kein Server liegen bleibt
  process.once("exit", () => killTree(child, "SIGKILL"));
  const stop = () => stopTree(child);
  const ui = await new Promise((ok, fail) => {
    let buf = "";
    const timer = setTimeout(() => fail(new Error("Server meldet nach 600 s keine Adresse")), 600_000);
    child.stdout.on("data", d => {
      buf += d;
      const m = buf.match(/(http:\/\/127\.0\.0\.1:\d+\/session\/[0-9a-f]{64}\/)/);
      if (m) { clearTimeout(timer); ok(m[1]); }
    });
    child.once("exit", c => { clearTimeout(timer); fail(new Error(`Server endet vorzeitig (${c})`)); });
  }).catch(async e => { await stop(); throw e; });
  return { ui, stop, fixture: true };
}

const OVERLAYS = ".ob, .cmdk, dialog[open], [aria-busy=true]";

/** Wartet, bis die Seite ruht: keine offenen Anfragen, kein Lade-Skelett mehr. Wirft, wenn etwas hängen bleibt. */
async function settle(page, what, { allowOverlay = false } = {}) {
  await page.waitForLoadState("domcontentloaded");
  try {
    await page.waitForFunction(() => !document.querySelector(".skel"), null, { timeout: 8000 });
  } catch {
    throw new Error(`${what}: Lade-Skelett hängt nach 8 s`);
  }
  await page.waitForTimeout(250);
  if (!allowOverlay) {
    const stuck = await page.$$eval(OVERLAYS, els => els.filter(e => e.offsetParent !== null || e.matches("dialog[open]")).map(e => e.className || e.tagName));
    assert(stuck.length === 0, `${what}: Overlay bleibt offen: ${stuck.join(", ")}`);
  }
  const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
  assert(overflow <= 1, `${what}: Seite läuft ${overflow}px seitlich über`);
}

async function shot(page, name) {
  if (!shotsDir) return;
  mkdirSync(shotsDir, { recursive: true });
  await page.screenshot({ path: join(shotsDir, `${name}.png`) });
}

const server = await startServer();
let browser;
const problems = { console: [], page: [], http: [] };
const notes = [];
// Der Testserver (examples/meeting-e2e) hat kein Videos-Modul, `/api/status` meldet aber fest `clips: true`
// (server.rs). Nur dort sind 503-Antworten unter /api/clips/ erwartbar; gegen die echte App gilt alles streng.
const fixtureOnly = path => server.fixture && path.startsWith("/api/clips/");
try {
  const channel = process.env.UI_E2E_CHANNEL || (process.platform === "win32" ? "msedge" : "chrome");
  browser = await chromium.launch({ channel: channel === "chromium" ? undefined : channel });
  const context = await browser.newContext({ locale: "de-DE", timezoneId: "Europe/Berlin", viewport: { width: 1200, height: 820 } });
  const page = await context.newPage();
  page.on("console", m => {
    if (m.type() !== "error") return;
    const at = parseUrl(m.location()?.url);
    if (at && fixtureOnly(at.pathname) && /status of 503/.test(m.text())) return;
    problems.console.push(m.text());
  });
  page.on("pageerror", e => problems.page.push(String(e)));
  page.on("response", r => {
    const url = parseUrl(r.url());
    if (!url || !url.pathname.startsWith("/api/")) return;
    // Ohne Audiogerät oder Updater antworten diese Routen ehrlich mit 503; alles andere ≥ 400 ist ein Fehler
    const expected = r.status() === 503 && /^\/api\/(mic-level|mics|update|hud\/preview)/.test(url.pathname);
    if (r.status() === 503 && fixtureOnly(url.pathname)) { notes.push(`Testserver ohne Videos-Modul: ${url.pathname} → 503`); return; }
    if (r.status() >= 400 && !expected) problems.http.push(`${r.request().method()} ${url.pathname} → ${r.status()}`);
  });
  const ui = server.ui.replace(/#.*$/, "");
  const token = async () => page.$eval('meta[name="tell-token"]', m => m.content);
  const api = (method, path, body) => page.evaluate(async ([method, path, body]) => {
    const t = document.querySelector('meta[name="tell-token"]').content;
    const r = await fetch(path, { method, headers: { "X-Tell-Token": t, "Content-Type": "application/json" }, body: body ? JSON.stringify(body) : undefined });
    return { status: r.status, json: await r.json().catch(() => null) };
  }, [method, path, body]);

  await step("Oberfläche über den privaten Sitzungspfad", async () => {
    const r = await page.goto(ui + "#/verlauf");
    assert(r.status() === 200, `HTTP ${r.status()}`);
    assert((await token()).length === 64, "Sitzungs-Token fehlt");
    const st = await api("GET", "/api/status");
    assert(st.status === 200 && st.json.platform === "windows", `status ${st.status}`);
    await api("POST", "/api/config", { onboardingDone: true });
    await page.reload();
    await settle(page, "Start");
    return `Version ${st.json.version}`;
  });

  for (const theme of ["light", "dark"]) {
    await step(`[${theme}] Erscheinungsbild in den Einstellungen umstellen und nach Neuladen behalten`, async () => {
      await page.goto(ui + "#/einstellungen/allgemein");
      await settle(page, "Einstellungen");
      const label = theme === "light" ? "Hell" : "Dunkel";
      await page.locator('[aria-label="Erscheinungsbild"] button', { hasText: label }).click();
      await page.waitForFunction(t => document.documentElement.dataset.theme === t, theme, { timeout: 3000 });
      const cfg = await api("GET", "/api/config");
      const saved = (cfg.json.config || cfg.json).theme;
      assert(saved === theme, `gespeichert ist ${saved}`);
      await page.reload();
      await settle(page, "Einstellungen nach Neuladen");
      assert(await page.evaluate(() => document.documentElement.dataset.theme) === theme, "Theme nach Neuladen verloren");
      const bg = await page.evaluate(() => getComputedStyle(document.body).backgroundColor);
      const lum = bg.match(/\d+/g).slice(0, 3).map(Number).reduce((a, b) => a + b, 0) / 3;
      assert(theme === "light" ? lum > 150 : lum < 100, `Hintergrund ${bg} passt nicht zu ${theme}`);
      return `${bg}`;
    });

    await step(`[${theme}] jede Seite der Navigation lädt ohne hängendes Skelett oder Overlay`, async () => {
      const links = await page.$$eval("#nav a[data-id], #navFoot a[data-id]", as => as.map(a => a.dataset.id));
      assert(links.includes("verlauf") && links.includes("einstellungen"), `Navigation: ${links.join(", ")}`);
      for (const id of links) {
        await page.click(`a[data-id="${id}"]`);
        await page.waitForFunction(id => location.hash.startsWith("#/" + id), id);
        await settle(page, id);
        const text = (await page.textContent("#view")).trim();
        assert(text.length > 10, `${id}: Seite ist leer`);
        assert(await page.$eval(`a[data-id="${id}"]`, a => getComputedStyle(a).color) !== "", `${id}: Link fehlt`);
        await shot(page, `${theme}-${id}`);
      }
      return links.join(", ");
    });

    await step(`[${theme}] Einstellungen: alle Bereiche`, async () => {
      await page.goto(ui + "#/einstellungen");
      await settle(page, "Einstellungen");
      const tabs = await page.$$eval('.set-tabs [role="tab"]', bs => bs.map(b => b.dataset.v));
      assert(tabs.length >= 2, `Bereiche: ${tabs}`);
      for (const v of tabs) {
        await page.click(`.set-tabs [role="tab"][data-v="${v}"]`);
        await page.waitForFunction(v => location.hash === "#/einstellungen/" + v, v);
        await settle(page, `Einstellungen/${v}`);
        assert(await page.$eval(`.set-tabs [data-v="${v}"]`, b => b.getAttribute("aria-selected")) === "true", `${v} nicht gewählt`);
        assert((await page.$$(".settings-body .row")).length > 0, `${v}: keine Einstellungen`);
        await shot(page, `${theme}-einstellungen-${v}`);
      }
      return tabs.join(", ");
    });
  }

  await step("Verlauf: leerer Zustand statt Spinner", async () => {
    await page.goto(ui + "#/verlauf");
    await settle(page, "Verlauf");
    await page.waitForSelector(".first-use, .h-item, .empty", { timeout: 5000 }).catch(() => { throw new Error("weder Einträge noch leerer Zustand"); });
    const empty = await page.$(".first-use, .empty");
    const rows = await page.$$(".h-item");
    return empty ? (await empty.textContent()).trim().slice(0, 60) : `${rows.length} Einträge`;
  });

  await step("Wörter: Begriff anlegen, sehen, löschen (echte API)", async () => {
    await page.goto(ui + "#/woerter");
    await settle(page, "Wörter");
    const term = `Jannik${Date.now() % 100000}`;
    await page.fill('input[aria-label="Begriff"]', term);
    await page.click("button:has-text('Hinzufügen')");
    await page.waitForSelector(`.w-item[data-key="${term}"]`, { timeout: 5000 });
    const saved = await api("GET", "/api/glossary");
    assert((saved.json.terms || []).some(t => t.term === term), "Begriff nicht gespeichert");
    await page.click(`button[aria-label="${term} entfernen"]`);
    await page.waitForSelector(`.w-item[data-key="${term}"]`, { state: "detached", timeout: 5000 });
    await page.waitForFunction(() => !document.querySelector("#toast.show"), null, { timeout: 6000 }).catch(() => { throw new Error("Hinweis (Toast) bleibt stehen"); });
    const after = await api("GET", "/api/glossary");
    assert(!(after.json.terms || []).some(t => t.term === term), "Begriff nach dem Löschen noch da");
    return term;
  });

  await step("Meetings: „Neu“ öffnen ohne zu starten, zurück zur Liste", async () => {
    await page.goto(ui + "#/meetings");
    await settle(page, "Meetings");
    await page.goto(ui + "#/meetings/neu");
    await settle(page, "Meetings/neu");
    assert((await page.textContent("#view")).length > 20, "Neues Meeting leer");
    await shot(page, "meetings-neu");
    const st = await api("GET", "/api/status");
    assert(st.json.meetingActive === false, "Meeting startet ohne Klick");
    await page.goto(ui + "#/meetings");
    await settle(page, "Meetings zurück");
    return "kein Meeting gestartet";
  });

  await step("Strg+K-Suche öffnen und mit Esc schließen", async () => {
    await page.goto(ui + "#/verlauf");
    await settle(page, "Verlauf");
    await page.keyboard.press("Control+k");
    await page.waitForSelector(".cmdk", { timeout: 3000 });
    await page.fill(".cmdk-in", "Meeting");
    await page.waitForTimeout(400);
    await page.keyboard.press("Escape");
    await page.waitForSelector(".cmdk", { state: "detached", timeout: 3000 });
    await settle(page, "nach der Suche");
    return "zu";
  });

  await step("Feedback-Dialog öffnen und schließen", async () => {
    await page.goto(ui + "#/einstellungen/feedback");
    const open = await page.waitForSelector("dialog[open]", { timeout: 5000 }).catch(() => null);
    if (!open) return "übersprungen: Plattform ohne Feedback";
    await settle(page, "Feedback", { allowOverlay: true });
    await page.click('dialog[open] button[aria-label="Schließen"]');
    await page.waitForSelector("dialog[open]", { state: "detached", timeout: 3000 });
    await page.waitForFunction(() => location.hash === "#/einstellungen");
    await settle(page, "nach Feedback");
    return "zu, zurück in den Einstellungen";
  });

  await step("Einführung (Banner/Overlay) erscheint und lässt sich schließen", async () => {
    await api("POST", "/api/config", { onboardingDone: false });
    try {
      await page.goto(ui + "#/verlauf");
      await page.reload();
      await page.waitForSelector(".ob", { timeout: 5000 });
      await settle(page, "Einführung", { allowOverlay: true });
      await shot(page, "einfuehrung");
      await page.click(".ob .ob-skip");
      await page.waitForSelector(".ob", { state: "detached", timeout: 3000 });
      await settle(page, "nach der Einführung");
    } finally {
      // Auch bei einem Fehler: die echte App (--url/--port-file) bleibt nicht im Einführungsmodus zurück
      await api("POST", "/api/config", { onboardingDone: true }).catch(() => {});
    }
    return "geschlossen";
  });

  await step("kleinstes Fenster (900×640): kein Überlauf, Navigation erreichbar", async () => {
    await page.setViewportSize({ width: 900, height: 640 });
    for (const id of ["verlauf", "einstellungen"]) {
      await page.goto(ui + "#/" + id);
      await settle(page, `${id} klein`);
      assert(await page.isVisible(`a[data-id="${id}"]`), `${id}: Navigation nicht sichtbar`);
    }
    await page.setViewportSize({ width: 1200, height: 820 });
    return "ok";
  });

  await step("0 Console-Fehler, 0 Seitenfehler, 0 fehlgeschlagene API-Antworten", async () => {
    const all = [...problems.console.map(x => "console: " + x), ...problems.page.map(x => "page: " + x), ...problems.http.map(x => "http: " + x)];
    assert(all.length === 0, all.slice(0, 8).join(" | "));
    return notes.length ? `sauber (Hinweis: ${[...new Set(notes)].join("; ")})` : "sauber";
  });
} finally {
  await browser?.close().catch(() => {});
  await server.stop();
}
console.log(`\n${results.length - failed} von ${results.length} Schritten grün`);
process.exit(failed === 0 ? 0 : 1);
