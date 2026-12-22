#!/usr/bin/env node
// Browser-E2E: Diktat-Parität in der echten Oberfläche (`ui/`), ausgeliefert vom echten Rust-Server
// (`cargo test --test rescue_insert_mbt -- --ignored ui_fixture --exact --nocapture`: `Server::start`, `App`, `RescueStore`,
// echtes Glossar, echte Snippets, echte Diktierprofile, Verlauf auf Platte). Keine Attrappe der API. Echte Maus und echte
// Texteingabe über das DevTools-Protokoll in Headless-Chrome; Node 22+ (globales WebSocket).
//
//   node crossplatform/windows/tests/ui_dictation_parity_e2e.mjs   (CHROME=/pfad/zu/chrome, SHOTS=<Ordner> für Bilder,
//                                                                   ONLY=<Teil des Testnamens>)
//
// Wege:
//   1. Rettungskarte oben im Verlauf: Text und Ursache sichtbar → Kopieren (landet in der Zwischenablage der Plattform,
//      Karte bleibt) → × (Karte weg, auch nach dem Neuladen) → neue Karte → Einfügen (Text geht ans Zielfenster, Karte weg).
//   2. Volltext-Korrektur: „Text bearbeiten“ → Speichern; Uhrzeit, Tag und Position des Eintrags springen nicht;
//      „Gelernt: … → …“ mit „Rückgängig“; „Wörtlich“ setzt den gesprochenen Text wieder ein.
//   3. Diktierprofile: anlegen, umbenennen, löschen (mit Rückfrage); je nach dem Neuladen geprüft.
//   4. Wörterbuch: „gehört als: …“ unter dem Begriff; Import einer CSV-Datei über den Dateiauswahl-Dialog; Export als CSV
//      und JSON als echte Downloads.
//   5. Snippets: Reiter heißt „Snippets“, vorhandenes Snippet sichtbar, neues anlegen.
//   6. Datei transkribieren: eine `.exe` wird abgelehnt (Hinweis, nichts kommt an), eine WAV geht roh (kein Base64) und
//      Byte für Byte an die Plattform.
//   Je Lauf in breitem und schmalem Fenster (1280×860 und 420×860), je mit frischer Fixture: kein seitlicher Überlauf,
//   0 Seitenfehler. Das Fixture endet regulär (stdin zu), sein Datenordner ist danach weg.
import { spawn } from "node:child_process";
import { mkdtempSync, mkdirSync, rmSync, existsSync, writeFileSync, readFileSync, readdirSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const crate = resolve(here, "..");
const CHROME = process.env.CHROME || ["google-chrome", "chromium", "chromium-browser"].find(c => ["/usr/bin", "/usr/local/bin"].some(d => existsSync(join(d, c)))) || "google-chrome";
const procs = [];
/* Nur Fixtures bekommen ein reguläres Ende über stdin; Chrome wird beendet */
const fixtures = [];
const scratch = mkdtempSync(join(tmpdir(), "tell-dictation-e2e-"));
const profile = join(scratch, "chrome");
const downloads = join(scratch, "downloads");
mkdirSync(downloads, { recursive: true });
const killAll = () => { for (const p of procs) { if (p.exitCode !== null || p.signalCode !== null) continue; try { process.kill(-p.pid, "SIGKILL"); } catch {} try { p.kill("SIGKILL"); } catch {} } };
const cleanup = () => { killAll(); try { rmSync(scratch, { recursive: true, force: true, maxRetries: 5 }); } catch {} };
process.on("exit", cleanup);
const sleep = ms => new Promise(r => setTimeout(r, ms));
const exited = p => p.exitCode !== null || p.signalCode !== null;
async function stopGracefully(p, graceMs = 3000) {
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
    await Promise.all(fixtures.filter(p => !exited(p)).map(p => stopGracefully(p)));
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
/* Fixture mit Steuerung über stdin: `rescue` legt die Rettungskarte neu an, `state` meldet Zwischenablage und Eingefügtes */
async function fixture() {
  const args = ["test", "--quiet", "--test", "rescue_insert_mbt", "--", "--ignored", "ui_fixture", "--exact", "--nocapture"];
  const { p, m } = await launch("cargo", args, /(\{"(?:ui|home)":[^\n]*\})/, 900_000, { cwd: crate });
  fixtures.push(p);
  const info = JSON.parse(m[1]);
  let buf = "";
  const waiters = [];
  p.stdout.on("data", d => {
    buf += d;
    let i;
    while ((i = buf.indexOf("\n")) >= 0) {
      const line = buf.slice(0, i).trim();
      buf = buf.slice(i + 1);
      const w = waiters.findIndex(x => line.startsWith(x.prefix));
      if (w >= 0) waiters.splice(w, 1)[0].ok(line);
    }
  });
  const ask = (cmd, prefix) => new Promise((ok, fail) => {
    const t = setTimeout(() => fail(new Error(`Fixture antwortet nicht auf ${cmd}`)), 5000);
    waiters.push({ prefix, ok: v => { clearTimeout(t); ok(v); } });
    p.stdin.write(cmd + "\n");
  });
  return {
    ...info,
    rescue: () => ask("rescue", "rescue-ok"),
    state: async () => JSON.parse((await ask("state", "state:")).slice("state:".length)),
    stop: () => stopGracefully(p),
  };
}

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
await cdp("DOM.enable");
await cdp("Page.setDownloadBehavior", { behavior: "allow", downloadPath: downloads });
const js = async expr => {
  const r = await cdp("Runtime.evaluate", { expression: expr, awaitPromise: true, returnByValue: true });
  if (r.exceptionDetails) throw new Error(`${expr}: ${r.exceptionDetails.exception?.description || r.exceptionDetails.text}`);
  return r.result.value;
};
const q = sel => `document.querySelector(${JSON.stringify(sel)})`;
async function until(expr, what, ms = 8000) {
  const end = Date.now() + ms;
  for (;;) {
    if (await js(expr)) return;
    if (Date.now() > end) throw new Error(`Zeitgrenze ${ms} ms: ${what}\n  Hinweis: ${await js(`document.querySelector("#toast")?.textContent`)}`);
    await sleep(80);
  }
}
async function clickSelector(sel) {
  const box = await js(`(() => { const n = ${q(sel)}; if (!n) return null; n.scrollIntoView({ block: "center" }); const r = n.getBoundingClientRect(); return r.width ? [r.left + r.width / 2, r.top + r.height / 2] : null; })()`);
  if (!box) throw new Error(`nicht sichtbar: ${sel}`);
  for (const type of ["mousePressed", "mouseReleased"]) await cdp("Input.dispatchMouseEvent", { type, x: box[0], y: box[1], button: "left", clickCount: 1 });
}
/* In ein Feld tippen: echter Klick hinein, Inhalt markieren, echte Texteingabe */
async function typeInto(sel, text) {
  await clickSelector(sel);
  await js(`(() => { const n = ${q(sel)}; n.focus(); n.select?.(); return true; })()`);
  await cdp("Input.insertText", { text });
}
async function key(k, code, vk, modifiers = 0) {
  for (const type of ["rawKeyDown", "keyUp"]) await cdp("Input.dispatchKeyEvent", { type, key: k, code, windowsVirtualKeyCode: vk, modifiers });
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
const noOverflow = async what => { const o = await js(`document.documentElement.scrollWidth - innerWidth`); assert(o <= 1, `${what}: ${o}px seitlicher Überlauf`); };
const page = (f, hash) => f.ui.replace(/#.*$/, "") + hash;
const card = `.rescue-slot [data-rescue]`;
/* Eintrag öffnen wie mit der Tastatur (Tab bis zum Eintrag, Enter): ein Klick in den Text träfe ein Wort und öffnete
   die Wortkorrektur; im schmalen Fenster füllt der Text die ganze Zeile */
async function openRow(id) {
  if (await js(`${q(`.h-item[data-id="${id}"]`)}.classList.contains("open")`)) return;
  await js(`(() => { const n = ${q(`.h-item[data-id="${id}"] .h-main`)}; n.scrollIntoView({ block: "center" }); n.focus(); return true; })()`);
  await key("Enter", "Enter", 13);
  await until(`${q(`.h-item[data-id="${id}"]`)}.classList.contains("open")`, `Eintrag ${id} geöffnet`);
  await sleep(350);
}
const row = id => `.h-item[data-id="${id}"]`;

const tests = {
  async "Rettungskarte: zeigen, kopieren, verwerfen, einfügen"(f) {
    await open(page(f, "#/verlauf"));
    await until(`!!${q(card)}`, "Rettungskarte oben im Verlauf");
    assert(await js(`${q(card)}.textContent.includes("Bitte schick mir die Folien.") && ${q(card)}.textContent.includes("Nicht eingefügt – Fenster gewechselt")`), "Text und Ursache auf der Karte");
    assert(await js(`(() => { const c = ${q(card)}, l = ${q(".h-item")}; return !!l && (c.compareDocumentPosition(l) & Node.DOCUMENT_POSITION_FOLLOWING) > 0; })()`), "Karte steht über dem Verlauf");
    await noOverflow("Rettungskarte");
    await shot("rescue-card");
    await clickSelector(`${card} .rescue-copy`);
    await until(`${q(card + " .rescue-copy")}?.classList.contains("copied")`, "Kopieren bestätigt");
    assert((await f.state()).clipboard === "Bitte schick mir die Folien.", "Text liegt in der Zwischenablage der Plattform");
    assert(await js(`!!${q(card)}`), "Kopieren lässt die Karte stehen");
    await clickSelector(`${card} .rescue-dismiss`);
    await until(`!${q(card)}`, "× entfernt die Karte");
    await open(page(f, "#/verlauf"));
    await sleep(600);
    assert(await js(`!${q(card)}`), "nach dem Neuladen keine Karte");
    await f.rescue();
    await open(page(f, "#/verlauf"));
    await until(`!!${q(card)}`, "neue Karte");
    await clickSelector(`${card} .rescue-insert`);
    await until(`!${q(card)}`, "Einfügen entfernt die Karte");
    const st = await f.state();
    assert(st.inserted.at(-1)?.[0] === "Bitte schick mir die Folien.", `Text ging ans Zielfenster: ${JSON.stringify(st.inserted)}`);
    assert((await js(`GET("/api/rescue")`)).rescue === null, "Server hat keine Karte mehr");
  },
  async "Volltext-Korrektur: kein Zeitsprung, Gelernt mit Rückgängig, Wörtlich"(f) {
    const id = "rec-20261221-101500-ab12";
    await open(page(f, "#/verlauf"));
    await until(`!!${q(row(id))}`, "Eintrag im Verlauf");
    const where = `(() => { const n = ${q(row(id))}; const day = [...document.querySelectorAll(".day")].filter(d => d.compareDocumentPosition(n) & Node.DOCUMENT_POSITION_FOLLOWING).at(-1); return JSON.stringify([n.querySelector(".h-time").textContent, day?.textContent, [...document.querySelectorAll(".h-item")].indexOf(n)]); })()`;
    const before = await js(where);
    await openRow(id);
    await clickSelector(`${row(id)} .edit-text`);
    await until(`document.activeElement?.classList.contains("full-edit")`, "Editor mit Fokus");
    assert(await js(`${q(row(id) + " .full-edit")}.value`) === "Das läuft auf super base.", "Editor zeigt den ganzen Text");
    await noOverflow("Editor");
    await typeInto(`${row(id)} .full-edit`, "Das läuft auf Supabase.");
    await shot("full-edit");
    await clickSelector(`${row(id)} .save-text`);
    await until(`${q(row(id) + " .h-text")}.textContent.includes("Das läuft auf Supabase.")`, "korrigierter Text im Eintrag");
    await until(`!!${q(".learn-slot .learned")}`, "Hinweis „Gelernt“");
    assert(await js(`${q(".learn-slot .learned")}.textContent.startsWith("Gelernt: ")`), "Gelernt: X → Y");
    await shot("learned");
    const knows = `GET("/api/glossary").then(g => (g.terms || []).some(t => t.term === "Supabase" || (t.aliases || []).includes("super base")))`;
    assert(await js(knows), "Glossar kennt das Gelernte");
    await clickSelector(`.learn-slot .learn-undo`);
    await until(`!${q(".learn-slot .learned")}`, "Hinweis verschwindet nach Rückgängig");
    assert(!(await js(knows)), "Rückgängig nimmt das Gelernte heraus");
    assert(await js(where) === before, `Zeitstempel springt: ${before} → ${await js(where)}`);
    await open(page(f, "#/verlauf"));
    await until(`!!${q(row(id))} && ${q(row(id) + " .h-text")}.textContent.includes("Supabase")`, "Korrektur nach dem Neuladen");
    assert(await js(where) === before, "Zeitstempel springt nach dem Neuladen");
    // Strg+Enter speichert ebenso, Zeitstempel bleibt
    const other = "rec-20261221-103000-ef56";
    const whereOther = where.replace(JSON.stringify(row(id)), JSON.stringify(row(other)));
    const otherBefore = await js(whereOther);
    await openRow(other);
    await clickSelector(`${row(other)} .edit-text`);
    await typeInto(`${row(other)} .full-edit`, "Bitte schick mir die Folien bis Freitag.");
    await key("Enter", "Enter", 13, 2);
    await until(`${q(row(other) + " .h-text")}.textContent.includes("bis Freitag")`, "gespeichert mit Strg+Enter");
    assert(await js(whereOther) === otherBefore, "Zeitstempel springt nach Strg+Enter");
    // Wörtlich
    const lit = "rec-20261221-094200-cd34";
    await openRow(lit);
    await until(`!!${q(row(lit) + " .literal")}`, "„Wörtlich“ angeboten");
    await clickSelector(`${row(lit)} .literal`);
    await until(`${q(row(lit) + " .h-text")}.textContent.includes("termin morgen um neun bestätigt")`, "gesprochener Text eingesetzt");
    await noOverflow("Verlauf nach Korrektur");
  },
  async "Diktierprofile: anlegen, umbenennen, löschen"(f) {
    await open(page(f, "#/einstellungen/diktieren"));
    await until(`!!${q(".card.profiles .profile-add")}`, "Karte Diktierprofile");
    assert(await js(`${q(".card.dict-privacy")}?.textContent.includes("Inkognito")`), "Privatsphäre-Karte mit Inkognito");
    await clickSelector(".card.profiles .profile-add");
    await until(`!!${q("dialog.profile-dialog[open]")}`, "Profil-Dialog");
    await typeInto(`dialog.profile-dialog input[aria-label="Name"]`, "Chat");
    await typeInto(`dialog.profile-dialog input[aria-label="Apps"]`, "Slack.exe, teams.exe");
    await js(`(() => { const s = ${q('dialog.profile-dialog select[aria-label="Formatierung"]')}; s.value = "chat"; s.dispatchEvent(new Event("change")); return true; })()`);
    await noOverflow("Profil-Dialog");
    await shot("profile-dialog");
    await clickSelector(`dialog.profile-dialog button[type=submit]`);
    await until(`!${q("dialog.profile-dialog")} && [...document.querySelectorAll(".card.profiles [data-profile]")].some(r => r.textContent.includes("Chat") && r.textContent.includes("slack.exe"))`, "Profil in der Liste");
    await open(page(f, "#/einstellungen/diktieren"));
    await until(`[...document.querySelectorAll(".card.profiles [data-profile]")].some(r => r.textContent.includes("Chat"))`, "Profil nach dem Neuladen");
    await clickSelector(`.card.profiles [aria-label="Chat bearbeiten"]`);
    await until(`${q('dialog.profile-dialog input[aria-label="Name"]')}?.value === "Chat"`, "Dialog mit Profil");
    await typeInto(`dialog.profile-dialog input[aria-label="Name"]`, "Team-Chat");
    await clickSelector(`dialog.profile-dialog button[type=submit]`);
    await until(`!!${q('.card.profiles [aria-label="Team-Chat bearbeiten"]')}`, "umbenannt");
    const items = (await js(`GET("/api/profiles")`)).items;
    assert(items.length === 1 && items[0].name === "Team-Chat" && items[0].form === "chat", `Server: ${JSON.stringify(items)}`);
    await clickSelector(`.card.profiles [aria-label="Team-Chat löschen"]`);
    await until(`!!${q("dialog[open] .btn.danger")}`, "Rückfrage");
    await clickSelector(`dialog[open] .btn.danger`);
    await until(`!${q(".card.profiles [data-profile]")}`, "Profil gelöscht");
    assert((await js(`GET("/api/profiles")`)).items.length === 0, "Server hat kein Profil mehr");
    await noOverflow("Einstellungen");
  },
  async "Schneller Wechsel Diktieren → Allgemein: Diktierprofile bleiben in Diktieren"(f) {
    const own = `[...document.querySelectorAll("#view .profiles, #view .dict-privacy")].length + ($("#view").textContent.includes("Privatsphäre beim Diktieren") ? 1 : 0)`;
    const tab = v => `.set-tabs [data-v=${v}]`;
    const selected = v => `${q(`${tab(v)}[aria-selected=true]`)} !== null`;
    // `/api/profiles` antwortet erst nach dem Wechsel zurück; jede Zeichnung von Allgemein wird mitgeschrieben
    const { identifier } = await cdp("Page.addScriptToEvaluateOnNewDocument", { source: `(() => {
      const real = window.fetch;
      window.__late = 0;
      window.fetch = async (path, opts) => { if (!String(path).includes("/api/profiles")) return real(path, opts); await new Promise(r => setTimeout(r, 1500)); const res = await real(path, opts); window.__late++; return res; };
    })()` });
    try {
      await open(page(f, "#/verlauf"));
      await open(page(f, "#/einstellungen/diktieren"));
      await cdp("Page.reload");
      await until(`!!${q("#activationMode")}`, "Reiter Diktieren gezeichnet");
      await js(`window.__leaks = []; new MutationObserver(() => { if (${selected("allgemein")} && ${own}) window.__leaks.push($("#view").textContent.slice(0, 200)); }).observe($("#view"), { childList: true, subtree: true }); true`);
      for (const v of ["allgemein", "diktieren", "allgemein"]) {
        await clickSelector(tab(v));
        await until(selected(v), `Reiter ${v}`);
      }
      assert(await js(`window.__late`) === 0, "Antwort kam vor dem Wechsel, der Test prüft nichts");
      await until(`window.__late >= 2`, "verzögerte Antworten da");
      await sleep(200);
      assert(await js(own) === 0, `Diktierprofile in Allgemein: ${await js(`$("#view").textContent.slice(0, 400)`)}`);
      assert((await js(`window.__leaks`)).length === 0, "Diktierprofile blitzten in Allgemein auf");
      await shot("allgemein-ohne-profile");
      await clickSelector(tab("diktieren"));
      await until(`!!${q(".card.profiles .profile-add")} && ${own} === 3`, "beide Karten in Diktieren");
      await noOverflow("Diktieren");
      await js(`${q(".card.profiles")}.scrollIntoView({ block: "center" }); true`);
      await shot("diktieren-mit-profilen");
    } finally {
      await cdp("Page.removeScriptToEvaluateOnNewDocument", { identifier });
    }
  },
  async "Wörterbuch: gehört als, Import, Export"(f) {
    await open(page(f, "#/woerter"));
    await until(`!!${q('.w-item[data-key="Kubernetes"] .heard-as')}`, "Begriff mit „gehört als“");
    const sub = await js(`${q('.w-item[data-key="Kubernetes"] .heard-as')}.textContent`);
    assert(sub.startsWith("gehört als: ") && sub.includes("kuber netis") && sub.includes("kuba netes"), `Unterzeile: ${sub}`);
    await shot("woerter");
    const csv = join(scratch, "import.csv");
    writeFileSync(csv, "Schreibweise,Gehört als\nGrafana,graf ana\n");
    const { root } = await cdp("DOM.getDocument", { depth: 0 });
    const { nodeId } = await cdp("DOM.querySelector", { nodeId: root.nodeId, selector: `input[type=file][aria-label="Wörterbuch-Datei wählen"]` });
    assert(nodeId, "Dateiauswahl für den Import");
    await cdp("DOM.setFileInputFiles", { nodeId, files: [csv] });
    await until(`!!${q('.w-item[data-key="Grafana"] .heard-as')}`, "importierter Begriff mit „gehört als“");
    assert(await js(`document.querySelector("#toast").textContent.includes("übernommen")`), "Import gemeldet");
    for (const [btn, file, needle] of [[".glossary-export-csv", "tell-woerterbuch.csv", "Grafana"], [".glossary-export-json", "tell-woerterbuch.json", "kuber netis"]]) {
      await clickSelector(btn);
      const end = Date.now() + 8000;
      while (!(existsSync(join(downloads, file)) && readFileSync(join(downloads, file), "utf8").includes(needle))) {
        if (Date.now() > end) throw new Error(`Download ${file} fehlt (${readdirSync(downloads).join(", ")})`);
        await sleep(100);
      }
    }
    JSON.parse(readFileSync(join(downloads, "tell-woerterbuch.json"), "utf8"));
    assert(readFileSync(join(downloads, "tell-woerterbuch.csv"), "utf8").includes("Kubernetes"), "CSV enthält alle Begriffe");
    await noOverflow("Wörterbuch");
  },
  async "Snippets: Reiter, vorhandenes Snippet, neues anlegen"(f) {
    await open(page(f, "#/woerter"));
    await until(`!!${q('.seg.tabs button[data-v="snippets"]')}`, "Reiter");
    assert(await js(`${q('.seg.tabs button[data-v="snippets"]')}.textContent.trim()`) === "Snippets", "Reiter heißt „Snippets“");
    await clickSelector(`.seg.tabs button[data-v="snippets"]`);
    await until(`!!${q('.w-item[data-key="mein gruss"]')}`, "vorhandenes Snippet");
    assert(await js(`document.body.textContent.includes("Wörtlich")`), "Hinweis auf „Wörtlich“");
    await typeInto(`input[aria-label="Auslöser"]`, "unterschrift");
    await typeInto(`input[aria-label="Text"]`, "Beste Grüße, Tell");
    await clickSelector(`.card.add.snip .btn.primary`);
    await until(`!!${q('.w-item[data-key="unterschrift"]')}`, "neues Snippet in der Liste");
    assert((await js(`GET("/api/snippets")`)).items.some(s => s.trigger === "unterschrift" && s.text === "Beste Grüße, Tell"), "Server kennt das Snippet");
    await shot("snippets");
    await noOverflow("Snippets");
  },
  async "Datei transkribieren: .exe abgelehnt, WAV kommt roh an"(f) {
    await open(page(f, "#/verlauf"));
    await until(`!!${q("button.import-file")}`, "Knopf „Datei transkribieren“");
    const { root } = await cdp("DOM.getDocument", { depth: 0 });
    const { nodeId } = await cdp("DOM.querySelector", { nodeId: root.nodeId, selector: `input[type=file][aria-label="Audiodatei wählen"]` });
    assert(nodeId, "Dateiauswahl für Audio");
    const exe = join(scratch, "setup.exe");
    writeFileSync(exe, Buffer.alloc(4096, 0x4d));
    await cdp("DOM.setFileInputFiles", { nodeId, files: [exe] });
    await until(`${q("#toast")}.classList.contains("err") && ${q("#toast")}.textContent.includes("Nur Audio")`, "Ablehnung der .exe sichtbar");
    assert((await f.state()).imports.length === 0, ".exe kam bei der Plattform an");
    await shot("upload-exe");
    const wav = join(scratch, "Besprechung März.wav");
    const bytes = Buffer.alloc(48_044, 7);
    writeFileSync(wav, bytes);
    const { nodeId: again } = await cdp("DOM.querySelector", { nodeId: root.nodeId, selector: `input[type=file][aria-label="Audiodatei wählen"]` });
    await cdp("DOM.setFileInputFiles", { nodeId: again, files: [wav] });
    const end = Date.now() + 8000;
    let st;
    while (!(st = await f.state()).imports.length) {
      if (Date.now() > end) throw new Error("WAV kam nicht an");
      await sleep(100);
    }
    assert(st.imports.length === 1 && st.imports[0][0] === "Besprechung März.wav" && st.imports[0][1] === bytes.length, `Upload: ${JSON.stringify(st.imports)}`);
    await noOverflow("Verlauf mit Upload");
  },
};

let failed = 0;
for (const [w, h, label] of [[1280, 860, "breit"], [420, 860, "schmal"]]) {
  await cdp("Emulation.setDeviceMetricsOverride", { width: w, height: h, deviceScaleFactor: 1, mobile: false });
  viewport = label;
  const only = process.env.ONLY || "";
  const list = Object.entries(tests).filter(([name]) => name.includes(only));
  if (!list.length) continue;
  let f;
  try { f = await fixture(); } catch (e) { console.log(`FAIL Start (${label})\n     ${e.message}`); failed++; continue; }
  let graceful = false;
  try {
    for (const [name, fn] of list) {
      const before = pageErrors.length;
      try {
        await fn(f);
        assert(pageErrors.length === before, `Seitenfehler: ${pageErrors.slice(before).join(" | ")}`);
        console.log(`ok   ${name} (${label})`);
      } catch (e) { failed++; console.log(`FAIL ${name} (${label})\n     ${String(e.message).split("\n").join("\n     ")}`); }
    }
  } finally {
    // Auch nach einem unerwarteten Fehler endet das Fixture regulär (stdin zu), damit sein Datenordner verschwindet
    graceful = await f.stop();
  }
  if (!graceful || existsSync(f.home)) { failed++; console.log(`FAIL Fixture-Ende (${label}): ${graceful ? "" : "nicht regulär beendet; "}${existsSync(f.home) ? "Datenordner bleibt liegen" : ""}`); }
}
console.log(failed ? `${failed} fehlgeschlagen` : "alle grün");
ws.close();
cleanup();
process.exit(failed ? 1 : 0);
