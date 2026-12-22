#!/usr/bin/env node
// Browser E2E: the Windows window matches the Tell Mac 5.11 design system (app/Sources/SuperWispr/DesignTokens.swift).
// It drives the assembled UI (ui/template.html + modules) in a real headless Chrome against ui/mock-preview.mjs, with real
// mouse and keyboard input over the DevTools protocol. It needs Node 22+ (global WebSocket) and Chrome.
//
//   node crossplatform/windows/tests/ui_parity_design_e2e.mjs      (CHROME=/path/to/chrome to override, SHOTS=<dir> for images)
//
// Each gate runs in light and dark, at the default window (820×600) and the minimum window (720×520):
//   1. Canvas: dark is Mac anthracite #1D1D1F, light stays #F3F3F5; cards are white 4.5 % (dark) or white (light), radius 12 px.
//   2. Density: page title 20 px, settings rows 36 px with 13 px titles, history text 13 px, day header 12 px,
//      at least 10 history entries per 600 px, content at most 640 px wide, nothing overflows sideways (overflowPx === 0).
//   3. Scroll edge: an 18 px mask-image on .scroll; top fade only once scrolled (> 2 px), bottom fade only while more follows;
//      a page without overflow (Erweitert at 820×600) has no fade class and no mask at all.
//   4. Vermilion only for recording: an active switch and the keyboard focus ring are not vermilion.
//   5. Settings: Strg+, opens five tabs like the Mac (Allgemein, Diktieren, Aufnehmen, KI-Agents, Erweitert); the live
//      search lists hits with their tab, and a click switches tab, scrolls the row into view and highlights it.
import { spawn } from "node:child_process";
import { mkdtempSync, mkdirSync, rmSync, existsSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const CHROME = process.env.CHROME || ["google-chrome", "chromium", "chromium-browser"].find(c => ["/usr/bin", "/usr/local/bin"].some(d => existsSync(join(d, c)))) || "google-chrome";
const SHOTS = process.env.SHOTS ? resolve(process.env.SHOTS) : null;
const procs = [];
const profile = mkdtempSync(join(tmpdir(), "tell-parity-"));
const cleanup = () => { for (const p of procs) p.kill("SIGKILL"); try { rmSync(profile, { recursive: true, force: true, maxRetries: 5 }); } catch {} };
process.on("exit", cleanup);
// Strg+C oder ein abbrechender Runner: Chrome, mock-preview.mjs und das Temp-Profil nicht liegen lassen
for (const [signal, code] of [["SIGINT", 130], ["SIGTERM", 143]]) process.on(signal, () => { cleanup(); process.exit(code); });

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
const browserWs = await launch(CHROME, ["--headless=new", "--remote-debugging-port=0", `--user-data-dir=${profile}`, "--no-first-run", "--no-default-browser-check", "about:blank"], /(ws:\/\/\S+)/).catch(e => fail(e.message));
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
  if (r.exceptionDetails) throw new Error(`${expr.slice(0, 200)}: ${r.exceptionDetails.exception?.description || r.exceptionDetails.text}`);
  return r.result.value;
};
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function until(expr, what, ms = 8000) {
  const end = Date.now() + ms;
  for (;;) {
    if (await js(expr)) return;
    if (Date.now() > end) throw new Error(`Timeout nach ${ms} ms: ${what}`);
    await sleep(80);
  }
}
async function click(x, y) {
  await cdp("Input.dispatchMouseEvent", { type: "mouseMoved", x, y });
  for (const type of ["mousePressed", "mouseReleased"]) await cdp("Input.dispatchMouseEvent", { type, x, y, button: "left", clickCount: 1 });
}
async function clickSelector(sel) {
  const place = () => js(`(() => { const n = document.querySelector(${JSON.stringify(sel)}); if (!n) return null; n.scrollIntoView({ block: "nearest" }); const r = n.getBoundingClientRect(); return r.width ? [r.left + r.width / 2, r.top + r.height / 2] : null; })()`);
  // Erst klicken, wenn das Ziel stillsteht: während die Seite weich scrollt, träfe der Klick daneben
  let box = await place();
  for (let last; box && String(box) !== String(last);) { last = box; await sleep(100); box = await place(); }
  if (!box) throw new Error(`nicht sichtbar: ${sel}`);
  await click(...box);
}
async function key(key, code, vk, modifiers = 0) {
  for (const type of ["rawKeyDown", "keyUp"]) await cdp("Input.dispatchKeyEvent", { type, key, code, windowsVirtualKeyCode: vk, modifiers });
}
const CTRL = 2;
async function open(theme, hash) {
  await cdp("Page.navigate", { url: `${base}/?mock=default&theme=${theme}${hash}` });
  await until(`document.readyState === "complete" && document.documentElement.dataset.theme === ${JSON.stringify(theme)} && !!document.querySelector("#view .page") && !document.querySelector("#view .skel")`, `Seite ${hash} (${theme})`);
  await js(`document.fonts.ready.then(() => true)`);
}
async function shot(name) {
  if (!SHOTS) return;
  mkdirSync(SHOTS, { recursive: true });
  const { data } = await cdp("Page.captureScreenshot", { format: "png" });
  writeFileSync(join(SHOTS, `${name}.png`), Buffer.from(data, "base64"));
}

// Helpers that run in the page
await cdp("Page.enable");
const PAGE_HELPERS = `
  window.__rgb = c => { const m = String(c).match(/[\\d.]+/g) || []; return m.slice(0, 4).map(Number); };
  window.__hex = c => "#" + __rgb(c).slice(0, 3).map(n => Math.round(n).toString(16).padStart(2, "0")).join("").toUpperCase();
  // Vermilion family of Tell (#D63A24, #FF5232, #C12E1C, #FF7448) or anything as red: strong red, little green and blue
  window.__vermilion = c => { const [r, g, b, a = 1] = __rgb(c); return a > 0.05 && r > 150 && g < 130 && b < 100 && r - g > 90; };
  window.__overflow = () => Math.max(document.documentElement.scrollWidth - innerWidth, (() => { const s = document.querySelector("#scroll"); return s.scrollWidth - s.clientWidth; })());
`;
await cdp("Page.addScriptToEvaluateOnNewDocument", { source: PAGE_HELPERS });

const results = [];
async function gate(name, fn) {
  try { const note = await fn(); results.push([true, name, note]); console.log(`PASS ${name}${note ? `  (${note})` : ""}`); }
  catch (e) { results.push([false, name, e.message]); console.log(`FAIL ${name}\n     ${e.message.split("\n").join("\n     ")}`); }
}
const expect = (ok, msg) => { if (!ok) throw new Error(msg); };

const SIZES = [[820, 600], [720, 520]];
for (const theme of ["light", "dark"]) {
  for (const [w, h] of SIZES) {
    const tag = `[${theme} ${w}×${h}]`;
    await cdp("Emulation.setDeviceMetricsOverride", { width: w, height: h, deviceScaleFactor: 1, mobile: false });

    await gate(`${tag} Verlauf: Mac-Leinwand, Titel 20 px, Verlauf 13 px, Tageskopf 12 px, ≥ 10 Einträge je 600 px, Inhalt ≤ 640 px, kein Überlauf`, async () => {
      await open(theme, "#/verlauf");
      await until(`document.querySelectorAll(".h-item").length >= 10`, "Verlauf mit Einträgen");
      const m = await js(`(() => {
        const cs = n => getComputedStyle(n);
        const page = document.querySelector("#view .page"), ps = cs(page);
        const items = [...document.querySelectorAll(".h-item")];
        const top0 = items[0].getBoundingClientRect().top;
        return {
          body: __hex(cs(document.body).backgroundColor), app: __hex(cs(document.querySelector(".app")).backgroundColor),
          main: __rgb(cs(document.querySelector(".main")).backgroundColor),
          h1: cs(document.querySelector(".head h1")).fontSize, text: cs(document.querySelector(".h-text")).fontSize, day: cs(document.querySelector(".day")).fontSize,
          per600: items.filter(n => n.getBoundingClientRect().top < top0 + 600).length,
          content: page.clientWidth - parseFloat(ps.paddingLeft) - parseFloat(ps.paddingRight),
          overflowPx: __overflow(), font: cs(document.body).fontFamily,
          sheen: cs(document.querySelector(".side")).backgroundImage, sideRadius: cs(document.querySelector(".side")).borderTopRightRadius,
        };
      })()`);
      const canvas = theme === "dark" ? "#1D1D1F" : "#F3F3F5";
      expect(m.body === canvas && m.app === canvas, `Leinwand ${m.body} / ${m.app}, erwartet ${canvas}`);
      expect(m.h1 === "20px", `Seitentitel ${m.h1}`);
      expect(m.text === "13px", `Verlaufstext ${m.text}`);
      expect(m.day === "12px", `Tageskopf ${m.day}`);
      expect(m.per600 >= 10, `nur ${m.per600} Einträge je 600 px`);
      expect(m.content <= 640, `Inhalt ${m.content} px breit`);
      expect(m.overflowPx === 0, `seitlicher Überlauf ${m.overflowPx} px`);
      expect(/^"?Segoe UI Variable"?,/.test(m.font) && !/Geist/.test(m.font), `Schrift ${m.font}`);
      expect(m.sheen === "none" && m.sideRadius === "0px", `Seitenleiste mit Deko: ${m.sheen}, Radius ${m.sideRadius}`);
      await shot(`${theme}-${w}x${h}-verlauf`);
      return `${m.per600} Einträge, Inhalt ${Math.round(m.content)} px`;
    });

    await gate(`${tag} Scroll-Kante: 18-px-Maske, oben erst nach dem Scrollen, unten solange mehr folgt`, async () => {
      const state = `(() => { const s = document.querySelector("#scroll"), cs = getComputedStyle(s); return {
        top: s.classList.contains("fade-top"), bottom: s.classList.contains("fade-bottom"),
        mask: cs.maskImage || cs.webkitMaskImage, fadeTop: cs.getPropertyValue("--fade-top").trim(), fadeBottom: cs.getPropertyValue("--fade-bottom").trim(),
        more: s.scrollHeight - s.clientHeight }; })()`;
      const atTop = await js(state);
      expect(/linear-gradient/.test(atTop.mask), `keine mask-image auf .scroll: ${atTop.mask}`);
      expect(!atTop.top && atTop.fadeTop === "0px", `oben schon ausgeblendet ohne Scrollen (${atTop.fadeTop})`);
      expect(atTop.more > 0 && atTop.bottom && atTop.fadeBottom === "18px", `unten keine Ausblendung, obwohl ${atTop.more} px folgen (${atTop.fadeBottom})`);
      await cdp("Input.dispatchMouseEvent", { type: "mouseWheel", x: w / 2 + 80, y: h / 2, deltaX: 0, deltaY: 160 });
      await until(`document.querySelector("#scroll").scrollTop > 2 && document.querySelector("#scroll").classList.contains("fade-top")`, "Maske oben nach dem Scrollen");
      const scrolled = await js(state);
      expect(scrolled.fadeTop === "18px", `Maske oben ${scrolled.fadeTop}`);
      // Kein Farbband: nichts Undurchsichtiges klebt oben im Scrollbereich
      const band = await js(`(() => { const s = document.querySelector("#scroll").getBoundingClientRect(); const n = document.elementFromPoint(s.left + s.width / 2, s.top + 4); const st = n && getComputedStyle(n); return st && (st.position === "sticky" || st.position === "fixed") ? n.className : ""; })()`);
      expect(!band, `klebendes Band oben: ${band}`);
      await js(`(s => { s.scrollTop = s.scrollHeight; })(document.querySelector("#scroll"))`);
      await until(`!document.querySelector("#scroll").classList.contains("fade-bottom")`, "unten keine Maske am Ende");
      await shot(`${theme}-${w}x${h}-scrolled`);
      if (w !== 820) return;
      // Kurze Seite ohne Überlauf: keine Ausblendung und keine Maske, die Kanten bleiben scharf
      await open(theme, "#/einstellungen/erweitert");
      await sleep(150);
      const short = await js(state);
      expect(short.more <= 0, `Erweitert ist bei ${w}×${h} nicht kurz (${short.more} px Überlauf)`);
      expect(!short.top && !short.bottom, `kurze Seite mit Ausblendung: fade-top=${short.top} fade-bottom=${short.bottom}`);
      expect(!/linear-gradient/.test(short.mask), `kurze Seite trägt mask-image: ${short.mask}`);
      return "kurze Seite ohne Maske";
    });

    await gate(`${tag} Einstellungen: Strg+, öffnet 5 Reiter wie Tell Mac, Karten 12 px, Zeilen 36 px / 13 px`, async () => {
      await open(theme, "#/verlauf");
      await key(",", "Comma", 188, CTRL);
      await until(`location.hash.startsWith("#/einstellungen") && !!document.querySelector(".settings-body .row")`, "Einstellungen nach Strg+,");
      const m = await js(`(() => {
        const cs = n => getComputedStyle(n);
        const tabs = [...document.querySelectorAll('.set-tabs [role="tab"]')];
        const card = document.querySelector(".settings-body .card"), row = document.querySelector(".settings-body .card > .row");
        const detail = document.querySelector(".set-detail");
        return {
          tabs: tabs.map(t => t.textContent.trim()), selected: tabs.filter(t => t.getAttribute("aria-selected") === "true").map(t => t.dataset.v),
          radius: cs(card).borderTopLeftRadius, card: __rgb(cs(card).backgroundColor), rowMin: cs(row).minHeight, rowH: row.getBoundingClientRect().height,
          rowT: cs(row.querySelector(".t")).fontSize, h1: cs(detail.querySelector(".head h1")).fontSize, detail: detail.getBoundingClientRect().width,
          overflowPx: __overflow(),
        };
      })()`);
      expect(JSON.stringify(m.tabs) === JSON.stringify(["Allgemein", "Diktieren", "Aufnehmen", "KI-Agents", "Erweitert"]), `Reiter ${m.tabs}`);
      expect(m.selected.length === 1 && m.selected[0] === "allgemein", `gewählt ${m.selected}`);
      expect(m.radius === "12px", `Kartenradius ${m.radius}`);
      const cardOk = theme === "dark" ? m.card[0] === 255 && m.card[1] === 255 && m.card[2] === 255 && Math.abs(m.card[3] - 0.045) < 0.004 : m.card.slice(0, 3).join() === "255,255,255" && (m.card[3] ?? 1) === 1;
      expect(cardOk, `Kartenfarbe rgba(${m.card})`);
      expect(m.rowMin === "36px" && m.rowH >= 36, `Zeile min ${m.rowMin}, hoch ${m.rowH}`);
      expect(m.rowT === "13px", `Zeilentitel ${m.rowT}`);
      expect(m.h1 === "20px", `Titel ${m.h1}`);
      expect(m.detail <= 640, `Inhalt ${m.detail} px breit`);
      expect(m.overflowPx === 0, `seitlicher Überlauf ${m.overflowPx} px`);
      for (const v of ["diktieren", "aufnehmen", "agents", "erweitert", "allgemein"]) {
        await clickSelector(`.set-tabs [role="tab"][data-v="${v}"]`);
        await until(`location.hash === "#/einstellungen/${v}" && document.querySelector('.set-tabs [data-v="${v}"]').getAttribute("aria-selected") === "true" && document.querySelectorAll(".settings-body .row").length > 0`, `Reiter ${v}`);
        const o = await js(`__overflow()`);
        expect(o === 0, `Reiter ${v}: seitlicher Überlauf ${o} px`);
        await shot(`${theme}-${w}x${h}-einstellungen-${v}`);
      }
      return `${m.tabs.join(", ")}`;
    });

    await gate(`${tag} Vermilion nur fürs Aufnehmen: aktiver Schalter und Tastaturfokus sind nicht rot`, async () => {
      await open(theme, "#/einstellungen/allgemein");
      await until(`!!document.querySelector('.settings-body .switch[aria-checked="true"]')`, "aktiver Schalter");
      const sw = await js(`getComputedStyle(document.querySelector('.settings-body .switch[aria-checked="true"]')).backgroundColor`);
      expect(!(await js(`__vermilion(${JSON.stringify(sw)})`)), `aktiver Schalter ist vermilion: ${sw}`);
      // Echter Tastaturfokus (Tab), damit :focus-visible greift
      await js(`document.activeElement?.blur(); document.querySelector(".set-search").focus(); true`);
      await key("Tab", "Tab", 9);
      const ring = await js(`(() => { const n = document.activeElement; const cs = getComputedStyle(n); return { sel: n.matches(":focus-visible"), style: cs.outlineStyle, color: cs.outlineColor, tag: n.tagName + "." + n.className }; })()`);
      expect(ring.sel && ring.style !== "none", `kein sichtbarer Fokusring auf ${ring.tag}`);
      expect(!(await js(`__vermilion(${JSON.stringify(ring.color)})`)), `Fokusring ist vermilion: ${ring.color}`);
      const selection = await js(`(() => { const st = [...document.styleSheets].flatMap(s => [...s.cssRules]).find(r => r.selectorText === "::selection"); return st ? getComputedStyle(document.documentElement).getPropertyValue("--select-bg").trim() : ""; })()`);
      expect(selection && !(await js(`__vermilion(${JSON.stringify(selection)})`)) && !/753128|FFD8D0/i.test(selection), `Textauswahl ist rot: ${selection}`);
      return `Schalter ${sw}, Fokus ${ring.color}`;
    });

    await gate(`${tag} Live-Suche: Treffer mit Reiter, Klick wechselt Reiter, scrollt zur Zeile und hebt sie hervor`, async () => {
      await open(theme, "#/einstellungen/allgemein");
      await clickSelector(".set-search");
      await cdp("Input.insertText", { text: "bluetooth" });
      await until(`[...document.querySelectorAll(".set-hit")].some(b => b.textContent.includes("Bluetooth-Mikrofone meiden") && b.textContent.includes("Diktieren"))`, "Treffer mit Reiter „Diktieren“");
      expect(await js(`document.querySelector(".set-detail h1").textContent === "Suchergebnisse"`), "Kopf „Suchergebnisse“ fehlt");
      await clickSelector(`.set-hit[data-id="avoid-bluetooth"]`);
      await until(`location.hash === "#/einstellungen/diktieren" && document.querySelector('.set-tabs [data-v="diktieren"]').getAttribute("aria-selected") === "true"`, "Reiter Diktieren gewählt");
      const lit = `[...document.querySelectorAll(".settings-body .row")].find(r => r.querySelector(".t")?.textContent === "Bluetooth-Mikrofone meiden")`;
      await until(`${lit}?.classList.contains("flash")`, "Zeile hervorgehoben");
      await until(`(() => { const r = ${lit}.getBoundingClientRect(), s = document.querySelector("#scroll").getBoundingClientRect(); return r.top >= s.top && r.bottom <= s.bottom; })()`, "Zeile im sichtbaren Bereich");
      expect(await js(`document.querySelector(".set-search").value === ""`), "Suchfeld nicht geleert");
      await shot(`${theme}-${w}x${h}-suche-treffer`);
      // Zweiter Treffer weiter unten in einem anderen Reiter: der Bereich scrollt dorthin
      await clickSelector(".set-search");
      await cdp("Input.insertText", { text: "kaffee" });
      await until(`!!document.querySelector('.set-hit[data-id="support"]')`, "Treffer Tell unterstützen");
      await clickSelector(`.set-hit[data-id="support"]`);
      await until(`location.hash === "#/einstellungen/allgemein"`, "Reiter Allgemein");
      const lit2 = `[...document.querySelectorAll(".settings-body .row")].find(r => r.querySelector(".t")?.textContent === "Tell unterstützen")`;
      await until(`${lit2}?.classList.contains("flash") && (() => { const r = ${lit2}.getBoundingClientRect(), s = document.querySelector("#scroll").getBoundingClientRect(); return r.top >= s.top && r.bottom <= s.bottom; })()`, "Unterstützen-Zeile sichtbar und hervorgehoben");
      // Nichts gefunden: ehrlicher Leerzustand
      await clickSelector(".set-search");
      await cdp("Input.insertText", { text: "xyzzy" });
      await until(`!document.querySelector(".set-hit") && /Keine Einstellung gefunden/.test(document.querySelector(".set-detail").textContent)`, "Leerzustand");
      await key("Escape", "Escape", 27);
      await until(`document.querySelector(".set-detail h1")?.textContent === "Allgemein"`, "Esc leert die Suche");
    });
  }
}

const failed = results.filter(r => !r[0]);
console.log(`\n${results.length - failed.length}/${results.length} Gates grün`);
cleanup();
process.exit(failed.length ? 1 : 0);
