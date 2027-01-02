#!/usr/bin/env node
// Echter Browser-E2E-Test für die Tell-Web-UI (Windows/Linux).
// Startet mock-preview.mjs + Headless-Chrome, steuert per nativem CDP-WebSocket (Node 22, keine npm-Pakete)
// die gerenderten Nutzerflows in Dark & Light Mode und prüft Geometrie, Kontrast und Funktion.
//
//   node crossplatform/scripts/e2e-ui.mjs
//   --proof-dir DIR     Kontaktbögen, beide Fenstergrößen und Farben
//   --motion-out MP4    30-fps-Film aus Chrome mit Mikrofon-Testsignal
//   --linux-bin PATH    separates E2E mit echtem tell ui und leerem Testprofil
//   --state-only oder --layouts-only für kurze gezielte Wiederholungen
//
// Exit 0 = alle Checks grün, Exit 1 = mindestens ein Check rot.

import { spawn } from "node:child_process";
import { createServer } from "node:net";
import { mkdtempSync, readFileSync, realpathSync, rmSync, existsSync, writeFileSync, mkdirSync, chmodSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { assembleUi } from "../windows/ui/assemble.mjs";

const here = dirname(fileURLToPath(import.meta.url));
const root = join(here, "..");
const mockPath = join(root, "windows/ui/mock-preview.mjs");
const CHROME = process.env.CHROME_BIN || "/usr/bin/google-chrome";
const VIEWPORT = { width: 1280, height: 860 };
const proofIdx = process.argv.indexOf("--proof-out");
const PROOF_OUT = proofIdx >= 0 ? process.argv[proofIdx + 1] : null;
if (proofIdx >= 0 && (!PROOF_OUT || PROOF_OUT.startsWith("--"))) {
  console.error("--proof-out braucht einen PNG-Pfad.");
  process.exit(2);
}

const proofDirIdx = process.argv.indexOf("--proof-dir");
const PROOF_DIR = proofDirIdx >= 0 ? process.argv[proofDirIdx + 1] : null;
if (proofDirIdx >= 0 && (!PROOF_DIR || PROOF_DIR.startsWith("--"))) throw new Error("--proof-dir braucht ein Verzeichnis.");
const binaryIdx = process.argv.indexOf("--linux-bin");
const LINUX_BIN = binaryIdx >= 0 ? process.argv[binaryIdx + 1] : null;
if (binaryIdx >= 0 && !existsSync(LINUX_BIN)) throw new Error("--linux-bin braucht eine lokale tell-Binärdatei.");
const motionIdx = process.argv.indexOf("--motion-out");
const MOTION_OUT = motionIdx >= 0 ? process.argv[motionIdx + 1] : null;
if (motionIdx >= 0 && !MOTION_OUT?.endsWith(".mp4")) throw new Error("--motion-out braucht einen MP4-Pfad.");
const started = Date.now();
const checks = [];
let failed = 0;
function pass(name, detail = "") {
  checks.push({ name, ok: true, detail });
  console.log(`PASS ${name}${detail ? ` — ${detail}` : ""}`);
}
function fail(name, detail = "") {
  failed++;
  checks.push({ name, ok: false, detail });
  console.log(`FAIL ${name}${detail ? ` — ${detail}` : ""}`);
}
function check(name, ok, detail = "") {
  ok ? pass(name, detail) : fail(name, detail);
  return ok;
}
const sleep = ms => new Promise(r => setTimeout(r, ms));

class CDP {
  constructor(ws) {
    this.ws = ws;
    this.id = 0;
    this.pending = new Map();
    this.listeners = new Map();
    ws.addEventListener("message", ev => {
      const msg = JSON.parse(ev.data);
      if (msg.id) {
        const p = this.pending.get(msg.id);
        if (!p) return;
        this.pending.delete(msg.id);
        if (msg.error) p.reject(new Error(`${msg.error.message || "CDP error"} (${p.method})`));
        else p.resolve(msg.result || {});
        return;
      }
      if (msg.method) for (const fn of this.listeners.get(msg.method) || []) fn(msg.params, msg.sessionId);
    });
  }
  static async connect(url) {
    const ws = new WebSocket(url);
    await new Promise((resolve, reject) => {
      ws.addEventListener("open", resolve, { once: true });
      ws.addEventListener("error", () => reject(new Error("WebSocket-Verbindung zu Chrome fehlgeschlagen")), { once: true });
    });
    return new CDP(ws);
  }
  on(method, fn) {
    if (!this.listeners.has(method)) this.listeners.set(method, []);
    this.listeners.get(method).push(fn);
  }
  send(method, params = {}, sessionId) {
    const id = ++this.id;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject, method });
      this.ws.send(JSON.stringify({ id, method, params, ...(sessionId ? { sessionId } : {}) }));
    });
  }
  close() { try { this.ws.close(); } catch {} }
}

function launchMock() {
  return new Promise((resolve, reject) => {
    const proc = spawn(process.execPath, [mockPath, "--port", "0"], { stdio: ["ignore", "pipe", "pipe"] });
    let buf = "";
    const timer = setTimeout(() => reject(new Error(`Mock-Server startet nicht: ${buf}`)), 10000);
    proc.stdout.on("data", chunk => {
      buf += chunk;
      const m = /http:\/\/127\.0\.0\.1:(\d+)\//.exec(buf);
      if (m) { clearTimeout(timer); resolve({ proc, port: Number(m[1]) }); }
    });
    proc.stderr.on("data", chunk => { buf += chunk; });
    proc.on("exit", code => { if (code != null && !/127\.0\.0\.1/.test(buf)) { clearTimeout(timer); reject(new Error(`Mock-Server endete mit ${code}: ${buf}`)); } });
  });
}

async function launchChrome(profile) {
  const proc = spawn(CHROME, [
    "--headless=new", "--no-sandbox", "--disable-gpu", "--disable-dev-shm-usage",
    "--no-first-run", "--no-default-browser-check", "--disable-extensions", "--disable-sync",
    "--disable-background-networking", "--disable-component-update", "--mute-audio",
    "--remote-debugging-port=0", `--user-data-dir=${profile}`, `--window-size=${VIEWPORT.width},${VIEWPORT.height}`,
    "about:blank",
  ], { stdio: ["ignore", "ignore", "pipe"] });
  let stderr = "";
  proc.stderr.on("data", c => { stderr += c; });
  const portFile = join(profile, "DevToolsActivePort");
  let wsUrl = null;
  for (let i = 0; i < 200; i++) {
    if (existsSync(portFile)) {
      const lines = readFileSync(portFile, "utf8").trim().split("\n");
      if (lines.length >= 2 && lines[0] && lines[1]) { wsUrl = `ws://127.0.0.1:${lines[0].trim()}${lines[1].trim()}`; break; }
    }
    if (proc.exitCode != null) break;
    await sleep(50);
  }
  if (!wsUrl) throw new Error(`Chrome startet nicht (Exit ${proc.exitCode}): ${stderr.slice(0, 400)}`);
  return { proc, wsUrl };
}

async function writeProofSheet(cdp, shots, outPath) {
  const entries = [];
  const captions = [
    ["ob1", "Onboarding Schritt 1 · Sprich einfach."],
    ["ob2", "Onboarding Schritt 2 · Deine Taste"],
    ["ob3", "Onboarding Schritt 3 · Dein erstes Diktat"],
    ["ob4-loading", "Schritt 4 · Modell lädt (Fast bereit)"],
    ["ob4-ready", "Schritt 4 · Modell bereit (Alles bereit)"],
    ["verlauf", "Verlauf"],
    ["wortkorrektur", "Wortkorrektur-Dialog"],
  ];
  for (const theme of ["dark", "light"]) {
    const themeLabel = theme === "dark" ? "Dunkel" : "Hell";
    for (const [key, caption] of captions) {
      const data = shots.get(`${theme}-${key}`);
      if (!data) throw new Error(`Beweis-Screenshot fehlt: ${theme}-${key}`);
      entries.push({ label: `${themeLabel} · ${caption}`, data });
    }
  }
  await writeSheet(cdp, entries, outPath, { cols: 4, tileW: 560, aspect: VIEWPORT.height / VIEWPORT.width, title: "Tell · Windows/Linux UI · Hell + Dunkel" });
}

async function writeSheet(cdp, entries, outPath, { cols, tileW, aspect, title }) {
  const tileH = Math.round(tileW * aspect);
  const gap = 20, pad = 28, labelH = 30, headerH = 44;
  const rows = Math.ceil(entries.length / cols);
  const width = pad * 2 + cols * tileW + (cols - 1) * gap;
  const height = pad * 2 + headerH + rows * (tileH + labelH) + (rows - 1) * gap;
  const cells = entries.map(e => `<div class="cell"><div class="cap">${e.label}</div><img src="data:image/png;base64,${e.data}" width="${tileW}" height="${tileH}" alt=""></div>`).join("");
  const html = `<!doctype html><html lang="de"><head><meta charset="utf-8"><style>
    *{box-sizing:border-box}
    html,body{margin:0;background:#101216;color:#f2f4f8;font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif}
    .page{width:${width}px;height:${height}px;padding:${pad}px;overflow:hidden}
    h1{margin:0 0 18px;height:26px;line-height:26px;font-size:20px;font-weight:600;letter-spacing:-.2px;color:#f2f4f8}
    .grid{display:grid;grid-template-columns:repeat(${cols}, ${tileW}px);column-gap:${gap}px;row-gap:${gap}px}
    .cap{height:${labelH}px;display:flex;align-items:center;font-size:14px;font-weight:600;color:#c9ced8;white-space:nowrap}
    img{display:block;width:${tileW}px;height:${tileH}px;border-radius:10px;box-shadow:0 0 0 1px rgba(255,255,255,.12)}
  </style></head><body><div class="page"><h1>${title}</h1><div class="grid">${cells}</div></div></body></html>`;
  const { targetId } = await cdp.send("Target.createTarget", { url: "about:blank" });
  let proofSession = null;
  try {
    ({ sessionId: proofSession } = await cdp.send("Target.attachToTarget", { targetId, flatten: true }));
    await cdp.send("Page.enable", {}, proofSession);
    await cdp.send("Emulation.setDeviceMetricsOverride", { width, height, deviceScaleFactor: 1, mobile: false }, proofSession);
    const wrote = await cdp.send("Runtime.evaluate", {
      expression: `document.open(); document.write(${JSON.stringify(html)}); document.close(); true;`,
      returnByValue: true, awaitPromise: true,
    }, proofSession);
    if (wrote.exceptionDetails) throw new Error(wrote.exceptionDetails.text || "Beweis-URL konnte nicht geladen werden");
    const loaded = await cdp.send("Runtime.evaluate", {
      expression: `Promise.all([...document.images].map(img => img.complete ? Promise.resolve() : new Promise(r => { img.onload = r; img.onerror = r; }))).then(() => document.fonts.ready).then(() => [...document.images].every(img => img.naturalWidth > 0))`,
      returnByValue: true, awaitPromise: true,
    }, proofSession);
    if (loaded.exceptionDetails) throw new Error(loaded.exceptionDetails.text || "Beweis-Screenshots laden fehlgeschlagen");
    if (loaded.result?.value !== true) throw new Error("Mindestens ein Beweis-Screenshot ist leer.");
    const shot = await cdp.send("Page.captureScreenshot", { format: "png", fromSurface: true }, proofSession);
    const out = resolve(outPath);
    mkdirSync(dirname(out), { recursive: true });
    writeFileSync(out, Buffer.from(shot.data, "base64"));
    chmodSync(out, 0o644);
    pass("Beweisbild Hell+Dunkel geschrieben", `${out} (${entries.length} Kacheln, ${width}×${height}, Rechte 644)`);
  } finally {
    if (proofSession) { try { await cdp.send("Target.closeTarget", { targetId }); } catch {} }
  }
}

// Run in the browser. Body-only checks miss clipping inside a scroll container.
function surfaceAudit() {
  const root = document.querySelector("dialog[open], .cmdk-panel") || document.querySelector(".ob") || document.body;
  const parse = color => {
    const n = color.match(/[\d.]+/g)?.map(Number);
    return n?.length >= 3 ? [n[0], n[1], n[2], n[3] ?? 1] : [0, 0, 0, 0];
  };
  const over = (fg, bg) => bg.slice(0, 3).map((v, i) => fg[i] * fg[3] + v * (1 - fg[3]));
  const lum = rgb => rgb.slice(0, 3).reduce((sum, channel, i) => {
    const c = channel / 255;
    return sum + [0.2126, 0.7152, 0.0722][i] * (c <= .04045 ? c / 12.92 : ((c + .055) / 1.055) ** 2.4);
  }, 0);
  const clipped = [], faint = [], ratios = [], backgrounds = new Map();
  const ctx = document.createElement("canvas").getContext("2d");
  function background(el) {
    if (!el) return [255, 255, 255];
    if (backgrounds.has(el)) return backgrounds.get(el);
    const cs = getComputedStyle(el);
    let bg = over(parse(cs.backgroundColor), background(el.parentElement));
    // Tiny gradients draw the dropdown arrow outside the text area.
    if (cs.backgroundImage.startsWith("linear-gradient(") && cs.backgroundSize === "auto") {
      // Test the weaker stop, including each panel’s translucent tint.
      const stops = cs.backgroundImage.match(/rgba?\([^)]+\)/g);
      if (stops) bg = stops.map(stop => over(parse(stop), bg)).sort((a, b) => Math.abs(lum(a) - lum(parse(cs.color))) - Math.abs(lum(b) - lum(parse(cs.color))))[0];
    }
    backgrounds.set(el, bg);
    return bg;
  }
  for (const el of [root, ...root.querySelectorAll("*")]) {
    if (!(el instanceof HTMLElement) || el.closest(".sr, .acc:not(.open), [hidden], [inert]") || !el.offsetWidth || !el.offsetHeight) continue;
    const cs = getComputedStyle(el);
    if (!el.checkVisibility({ opacityProperty: true, visibilityProperty: true })) continue;
    const rect = el.getBoundingClientRect();
    const name = el.localName + (el.classList.length ? "." + [...el.classList].join(".") : "");
    const outside = rect.left < -1 || rect.right > innerWidth + 1;
    const overflow = !el.matches("input,textarea,select") && el.clientWidth && el.scrollWidth > el.clientWidth + 2;
    if (el.matches("input:placeholder-shown") && el.placeholder) {
      ctx.font = cs.font;
      if (ctx.measureText(el.placeholder).width + parseFloat(cs.paddingLeft) + parseFloat(cs.paddingRight) > el.clientWidth + 1)
        clipped.push(`${name} Hinweis: ${el.placeholder}`);
    }
    if (el.matches("select") && el.selectedOptions.length) {
      ctx.font = cs.font;
      const label = el.selectedOptions[0].textContent;
      if (ctx.measureText(label).width + parseFloat(cs.paddingLeft) + parseFloat(cs.paddingRight) > el.clientWidth + 1)
        clipped.push(`${name} Auswahl: ${label}`);
    }
    if (outside || overflow) clipped.push(`${name} (${Math.round(rect.left)}…${Math.round(rect.right)}, ${el.scrollWidth}/${el.clientWidth})`);
    if (el.matches(":disabled, option") || !([...el.childNodes].some(n => n.nodeType === Node.TEXT_NODE && n.data.trim()) || el.matches("input, textarea, select"))) continue;
    const bg = background(el);
    const color = el.matches(":placeholder-shown") ? getComputedStyle(el, "::placeholder").color : cs.color;
    const [a, b] = [lum(over(parse(color), bg)), lum(bg)].sort((x, y) => x - y);
    const ratio = (b + .05) / (a + .05);
    ratios.push(ratio);
    if (ratio < 4.5) faint.push(`${name} ${color} / ${bg.map(Math.round)} = ${ratio.toFixed(2)}`);
  }
  const pos = selector => {
    const rect = root.querySelector(selector)?.getBoundingClientRect();
    return rect && [rect.x, rect.y, rect.width, rect.height];
  };
  return { clipped: clipped.slice(0, 6), faint: faint.slice(0, 6), count: ratios.length,
    min: Number(Math.min(...ratios).toFixed(2)), header: pos(".head"), tabs: pos(".set-tabs"), action: pos(".ob-foot .primary") };
}

function glassAudit() {
  const canvas = document.querySelector(".ob canvas");
  if (!canvas) return null;
  const { width, height } = canvas, ctx = canvas.getContext("2d");
  const px = ctx.getImageData(0, 0, width, height).data;
  let red = 0, bright = 0, shade = 0, edge = 0;
  for (let i = 0; i < px.length; i += 4) {
    if (px[i+3] < 180) continue;
    if (px[i] > 170 && px[i+1] < 100) red++;
    if (px[i] > 210 && px[i+1] > 110) bright++;
    if (px[i] < 150 && px[i+1] < 80) shade++;
    const x = (i / 4) % width, y = Math.floor(i / 4 / width);
    if (x === 0 || y === 0 || x === width - 1 || y === height - 1) edge++;
  }
  return { width, height, red, bright, shade, edge, scale: width / canvas.clientWidth, dpr: devicePixelRatio };
}

// Außerhalb des Einrichtungsstarts steht das einfarbige Tell-Zeichen: kein Glasapfel, kein Rot
function signetAudit(scope) {
  const root = document.querySelector(scope), mark = root?.querySelector(".signet");
  if (!mark) return null;
  const r = mark.getBoundingClientRect(), ink = document.createElement("span");
  ink.style.color = "var(--ink-2)"; root.append(ink);
  const want = getComputedStyle(ink).color; ink.remove();
  return { glass: root.querySelectorAll("tell-glass, canvas").length, size: [r.width, r.height],
    colors: [...new Set([mark, ...mark.querySelectorAll("path")].map(n => getComputedStyle(n).fill))], want };
}

// Default: the „Tell unterstützen“ row in Einstellungen › Allgemein (first support link in the view).
async function openWebviewSupport(evaluate, has, supportLink = '#view a[href="https://usetell.app/support#unterstuetzen"]') {
  await has(supportLink);
  // Model the Windows host, which cancels popups. Prevent navigation even
  // if the fallback breaks. No browser, clipboard or payment site is opened.
  const linkState = await evaluate(`(() => {
    Object.defineProperty(window.chrome, "webview", { value: {}, configurable: true });
    const link = document.querySelector('${supportLink}');
    let intercepted = false;
    link.addEventListener("click", e => {
      intercepted = e.defaultPrevented;
      e.preventDefault();
    }, { once: true });
    link.click();
    delete window.chrome.webview;
    const field = document.querySelector("dialog[open] [readonly]");
    return { intercepted, correct: field?.value === link.href, focused: field && document.activeElement === field };
  })()`);
  check("WebView2 · Supportadresse auswählbar trotz gesperrter Popups",
    linkState.intercepted && linkState.correct && linkState.focused);
}

// The same DOM, state and interaction paths as the functional suite. Only
// contact sheets request screenshots. Layout/contrast run on every invocation.
async function inspectLayouts({ cdp, session, navigate, evaluate, waitFor, auditSurface, auditGlass, auditSignet, base }) {
  const shot = async () => (await cdp.send("Page.captureScreenshot", { format: "png", fromSurface: true }, session)).data;
  const motion = reduce => cdp.send("Emulation.setEmulatedMedia", {
    features: [{ name: "prefers-reduced-motion", value: reduce ? "reduce" : "no-preference" }],
  }, session);
  const next = async selector => evaluate(`document.querySelector(${JSON.stringify(selector)}).click()`);
  const has = (selector, desc = selector) => waitFor(`!!document.querySelector(${JSON.stringify(selector)})`, { desc });
  const themes = ["light", "dark"];
  for (const [width, height] of [[960, 680], [1280, 860], [402, 874]]) {
    const phone = width === 402;
    await cdp.send("Emulation.setDeviceMetricsOverride", {
      width, height, deviceScaleFactor: phone ? 2 : 1, mobile: phone
    }, session);
    const groups = new Map();
    for (const theme of themes) {
      const prefix = `${width}×${height} ${theme}`;
      const inspect = async (group, caption, selector) => {
        await has(selector, `${prefix} ${caption}`);
        await evaluate("new Promise(r => requestAnimationFrame(() => requestAnimationFrame(() => r(true))))");
        const layout = await auditSurface(`${prefix} ${caption}`);
        if (PROOF_DIR) {
          if (!groups.has(group)) groups.set(group, new Map());
          const views = groups.get(group);
          if (!views.has(caption)) views.set(caption, []);
          views.get(caption).push({ label: `${caption} · ${theme === "light" ? "Hell" : "Dunkel"}`, data: await shot() });
        }
        return layout;
      };
      await motion(true);
      await navigate(`${base}/?mock=linux-fresh&theme=${theme}`);
      await has(".first-use .reopen");
      await inspect("linux", "Erster Start", ".first-use .signet");
      await auditSignet(`${prefix} Erster Start`, ".first-use");
      check(`${prefix} Linux: Dienst aus, kein falsches Bereit`, await evaluate(`document.querySelector(".first-use h2")?.textContent === "Tell-Dienst ist aus"`));
      await next(".first-use .reopen");
      await has(".ob");
      if (phone) {
        await waitFor(`(${glassAudit})()?.red > 100`);
        const still = await evaluate(`(async () => {
          const canvas = document.querySelector(".ob canvas");
          const a = canvas.toDataURL();
          await new Promise(resolve => setTimeout(resolve, 120));
          return a === canvas.toDataURL();
        })()`);
        check(`${prefix} Bewegung reduzieren: identische Pixel`, still);
      }
      await next(".ob-foot .primary");
      await inspect("linux", "Tastenwahl", ".keycap");
      await next(".ob-skip");
      await next('#nav [data-id="woerter"]');
      await inspect("linux", "Noch keine Wörter", ".word-list .empty");
      await next('#navFoot [data-id="einstellungen"]');
      await next('.set-tabs [data-v="diktieren"]');
      await inspect("linux", "Einstellungen", ".hotkey-btn");
      check(`${prefix} Linux: nur verfügbare Funktionen`, await evaluate(`!document.querySelector('[data-id="meetings"],.meter-inline') && !!document.querySelector('#nav [data-id="clips"]')`));
      await next('.set-tabs [data-v="aufnehmen"]');
      await inspect("linux", "Aufnehmen", '[data-settings="shots-videos"] .hotkey-btn');
      // Anzeige und Weitergabe an Agents gibt es unter Linux nicht, und die Video-Taste tut noch nichts: das steht da
      check(`${prefix} Linux: Aufnehmen zeigt nur Videos und App-Shots`, await evaluate(`(() => {
        const text = document.querySelector(".settings-body").textContent;
        return !document.querySelector(".anchor-wrap") && !/Aufnahmeanzeige|Coding-Agent|T3|Passwortfeldern/.test(text) && /reagiert unter Linux aber noch nicht/.test(text);
      })()`));
      await next('#nav [data-id="clips"]');
      await inspect("linux", "Videos", ".banner .btn");
      check(`${prefix} Linux: Videos ohne Kamera und Look`, await evaluate(`!/Kamera|Look/.test(document.querySelector(".rec-opts").textContent)`));
      await next(".banner .btn");
      await next("dialog .danger");
      await waitFor('!document.querySelector(".banner")');
      await next('#navFoot [data-id="einstellungen"]');
      await next('[data-v="agents"]');
      await inspect("linux", "KI-Agents", ".grant [role=switch]");
      await navigate(`${base}/?mock=linux&theme=${theme}`);
      await inspect("linux", "Diktate", ".hit-word");
      if (phone) continue;

      await navigate(`${base}/?mock=onboarding&obStep=0&engine=ready&theme=${theme}`);
      const positions = [];
      const onboarding = async (id, name) => {
        await has(`.ob-panel[data-step="${id}"]`);
        if (id === 3) await auditSignet(`${prefix} ${name}`, ".ob");
        else if (id !== 1) {
          await waitFor(`(${glassAudit})()?.red > 100`, { desc: `${prefix} ${name} · Glas` });
          await auditGlass(`${prefix} ${name}`, id === 2 ? "Sprachwelle" : "Glasapfel");
        }
        positions.push((await inspect("onboard", name, ".ob-foot .primary")).action);
        const overflow = await evaluate(`[...document.querySelectorAll(".ob-panel,.ob-content,.ob-foot")].map(el => el.scrollHeight - el.clientHeight)`);
        check(`${prefix} ${name}: kein vertikaler Anschnitt`, overflow.every(n => n <= 1), overflow.join(", "));
      };
      await onboarding(0, "Willkommen");
      await next(".ob-foot .primary");
      await onboarding(1, "Einrichtung");
      for (const [i, title] of ["Mikrofon", "Sprache und Modell", "Datenschutz"].entries()) {
        await next(`.setup-row:nth-child(${i+1})`);
        if (i === 0) await has(".wave[aria-valuenow]");
        await inspect("options", title, "dialog.setup-panel[open]");
        await next("dialog.setup-panel[open] .primary");
        await waitFor('!document.querySelector("dialog.setup-panel")');
      }
      await next(".ob-foot .primary");
      await motion(false);
      await fetch(`${base}/__mock/recording?active=1`);
      await waitFor(`document.querySelector(".ob-try") && document.querySelector(".ob .down") && document.querySelector(".ob .silk")?.level > 0`);
      await sleep(235);
      await onboarding(2, "Sprechen");
      await fetch(`${base}/__mock/recording?active=0`);
      await motion(true);
      await next(".ob-add");
      await inspect("options", "Namen merken", ".ob-word");
      await evaluate("document.querySelector('dialog[open]').close()");
      await next(".ob-foot .primary");
      await onboarding(3, "Bereit");
      check(`${prefix} Einrichtung: Aktion bleibt stehen`, positions.every(p => JSON.stringify(p) === JSON.stringify(positions[0])), JSON.stringify(positions));

      await navigate(`${base}/?mock=default&theme=${theme}`);
      await inspect("app", "Verlauf", ".hit-word");
      await next(".hit-word");
      await inspect("extras", "Korrektur", "dialog.corr-dialog");
      await evaluate("document.querySelector('dialog[open]').close()");
      await next('#nav [data-id="meetings"]');
      await inspect("app", "Meetings", ".m-row");
      await next(".m-row");
      await inspect("extras", "Meetingnotizen", ".mt-bar .tabs");
      await next('#nav [data-id="clips"]');
      await inspect("extras", "Videos", ".clip");
      await next('#nav [data-id="woerter"]');
      await inspect("app", "Wörterbuch", ".w-row");
      await next('[data-v="snippets"]');
      await inspect("extras", "Textbausteine", ".add.snip");
      await next('#navFoot [data-id="einstellungen"]');
      await next('.set-tabs [data-v="diktieren"]');
      const general = await inspect("app", "Einstellungen", ".hotkey-btn");
      await next(".hotkey-btn");
      await inspect("settings", "Taste auswählen", "dialog.setup-panel .caps");
      await next("dialog.setup-panel .primary");
      await next('[data-v="aufnehmen"]');
      const pill = await inspect("settings", "Aufnehmen", ".anchor-wrap");
      await next('[data-v="agents"]');
      const privacy = await inspect("settings", "KI-Agents", ".grant [role=switch]:enabled");
      await next('[data-v="erweitert"]');
      await next(".agent-card .disclose");
      await inspect("settings", "Agenten-Konfiguration", ".agent-card .acc.open");
      await next('[data-v="agents"]');
      check(`${prefix} Einstellungen: stabile Reiter`, [pill, privacy].every(p => JSON.stringify(p.tabs) === JSON.stringify(general.tabs)));
      await evaluate(`[...document.querySelectorAll("button")].find(b => b.textContent === "Agents verwalten").click()`);
      await inspect("settings", "Agents & Webhooks", ".hooks .row.hook");
      await next(".back");
      await has(".grant [role=switch]");
      await next('.set-tabs [data-v="allgemein"]');
      await has("button.reopen");
      await evaluate(`[...document.querySelectorAll("button")].find(b => b.textContent === "Verwalten").click()`);
      await inspect("app", "Geräte-Sync", ".status-card");
      await next('#navFoot [data-id="einstellungen"]');
      await next('.set-tabs [data-v="allgemein"]');
      await inspect("settings", "Allgemein · Tell unterstützen", '#view .row a[href="https://usetell.app/support#unterstuetzen"]');
      await openWebviewSupport(evaluate, has);
      await next("dialog[open] .dlg-f .primary");
      await evaluate(`location.hash = "#/einstellungen/unterstuetzen"`);
      await inspect("app", "Tell unterstützen", ".support .signet");
      await auditSignet(`${prefix} Unterstützung`, ".support");
      await openWebviewSupport(evaluate, has, '.support a[href="https://usetell.app/support#unterstuetzen"]');
      await inspect("settings", "Link im Windows-App-Fenster", "dialog[open] [readonly]");
    }
    for (const [name, views] of groups) {
      const entries = [...views.values()].flat();
      await writeSheet(cdp, entries, join(PROOF_DIR, `${name}-${width}.png`), {
        cols: phone ? 4 : 2,
        tileW: phone ? 306 : width === 960 && ["app", "onboard"].includes(name) ? width : 600,
        aspect: height / width,
        title: `Tell   /   ${name === "linux" ? "Linux" : "Windows & Linux"}     ·     ${width} × ${height}`,
      });
    }
  }
  await motion(false);
}

// Finite state oracles, independent of the page's JS and the server handlers.
// Navigate using rendered controls. Observe both the affordances and saved state.
async function checkStateModels({ base, navigate, clickSelector, clickText, evaluate, waitFor, pressKey, typeText, auditSurface }) {
  const state = async () => (await fetch(`${base}/__mock/state`)).json();
  const open = async (scenario, route = "") => navigate(`${base}/?mock=${scenario}&obStep=0&theme=light&engine=ready#/${route}`);
  const has = selector => waitFor(`!!document.querySelector(${JSON.stringify(selector)})`);
  const key = (key, code, vk) => pressKey(key, { code, vk });
  const steps = {
    start: { weiter: "taste", später: "app" },
    taste: { zurück: "start", weiter: "probe", später: "app" },
    probe: { zurück: "taste", weiter: "ende", später: "app" },
    ende: { zurück: "probe", weiter: "app" },
    app: { üben: "probe" },
  };
  const names = { start: "Sprich einfach.", taste: "Deine Taste", probe: "Dein erstes Diktat", ende: "Alles bereit" };
  const actions = { weiter: ".ob-foot .primary", zurück: ".ob-back", später: ".ob-skip", üben: ".practice" };
  let at = "start";
  async function step(event) {
    const to = steps[at][event];
    if (!to) throw new Error(`Ungültiges Modellereignis ${at} / ${event}`);
    if (event === "üben") await clickSelector(".more-btn");
    await clickSelector(actions[event]);
    if (to === "app") await waitFor('!document.querySelector(".ob")');
    else await waitFor(`document.querySelector("#obT")?.textContent === ${JSON.stringify(names[to])}`);
    const actual = await evaluate(`({
      modal: !!document.querySelector(".ob"), inert: document.querySelector(".app").inert,
      focus: !!document.querySelector(".ob")?.contains(document.activeElement),
      back: !!document.querySelector(".ob-back:not([hidden])"),
      later: !!document.querySelector(".ob-skip:not([hidden])")
    })`);
    const app = to === "app";
    check(`MBT Einrichtung ${at} → ${event} → ${to} · Fokus und Aktionen`,
      actual.modal !== app && actual.inert !== app && actual.focus !== app &&
      actual.back === !!steps[to].zurück && actual.later === !!steps[to].später);
    at = to;
  }
  await open("onboarding");
  await step("weiter");
  await clickSelector('[data-key="rightctrl"]');
  await has('.keycaps:not([aria-busy]) [data-key="rightctrl"][aria-checked=true]');
  await step("zurück");
  await step("weiter");
  check("MBT Einrichtung · Taste nach Rückkehr erhalten", (await state()).config.hotkey === "rightctrl" &&
    await evaluate('document.querySelector(".keycap[aria-checked=true]").dataset.key === "rightctrl"'));
  for (const [i, field, value] of [[0, "mic", "mic-int"], [1, "style", "light"], [2, "meetingPrivacy", "local"]]) {
    await clickSelector(".setup-row", { index: i });
    await has("dialog[open] select");
    await evaluate('document.querySelector("dialog[open] select").focus()');
    // In Chrome auf macOS öffnet Pfeil ab die native Liste, ohne die Auswahl zu ändern.
    if (process.platform === "darwin") {
      const letter = field === "mic" ? "M" : "N";
      await pressKey(letter, { code: "Key" + letter, vk: letter.charCodeAt(0), text: letter });
    } else await key("ArrowDown", "ArrowDown", 40);
    await clickSelector("dialog[open] .primary");
    check(`MBT Einrichtung · ${field} gespeichert`, (await state()).config[field] === value);
  }
  await step("weiter");
  await clickSelector(".ob-add");
  await has(".ob-word input");
  await typeText("Mira");
  await clickSelector("dialog[open] .primary");
  await waitFor('!document.querySelector("dialog[open]") && document.querySelector(".ob-add")?.textContent === "Mira"');
  await step("zurück");
  await step("weiter");
  check("MBT Probe · Wörterbuch bleibt erhalten", (await state()).glossaryPosts.at(-1)?.term === "Mira");
  // No insertion supplied. The UI must find the real new history row, offer it
  // explicitly, and clear the success marker on subsequent manual edits.
  await fetch(`${base}/__mock/dictate`);
  for (const [phase, marker, success] of [
    ["zuhören", ".ob kbd.down", false],
    ["umwandeln", ".ob-try .ob-ok", false],
    ["gesichert", ".ob-try .restore:not([hidden])", false],
    ["übernommen", ".ob-ok.yes", true],
    ["bearbeitet", ".ob-ok:not(.yes)", false],
  ]) {
    if (phase === "übernommen") await clickSelector(".ob-try .restore");
    if (phase === "bearbeitet") await typeText("!");
    await has(marker);
    if (phase === "umwandeln") await waitFor('document.querySelector(".ob-ok").textContent.includes("schreibe")');
    const actual = await evaluate('({ yes: !!document.querySelector(".ob-ok.yes"), text: document.querySelector(".ob-try textarea").value })');
    check(`MBT Probe · ${phase}`, actual.yes === success && (!success || actual.text === "Hallo, ich bin Mira."));
  }
  await step("weiter");
  await step("zurück");
  check("MBT Probe · eigener Text bleibt erhalten", await evaluate('document.querySelector(".ob-try textarea").value.includes("Mira")'));
  await step("weiter");
  await step("weiter");
  check("MBT Einrichtung · Abschluss genau einmal gespeichert", (await state()).configPosts.filter(p => p.onboardingDone).length === 1);
  await step("üben");
  await step("später");
  check("MBT Einrichtung · Üben schreibt keinen zweiten Abschluss", (await state()).configPosts.filter(p => p.onboardingDone).length === 1);

  await open("default", "sync");
  const pair = '[aria-controls="addDevicePanel"]';
  await has(pair);
  let codeVisible = false;
  for (const action of ["öffnen", "schließen", "öffnen", "verlassen", "zurückkehren"]) {
    if (action === "verlassen") await clickSelector(".back");
    else if (action === "zurückkehren") {
      await waitFor('[...document.querySelectorAll("#view button")].some(b => b.textContent.includes("Verwalten"))');
      await clickText("#view button", "Verwalten");
    }
    else await clickSelector(pair);
    codeVisible = action === "öffnen";
    // Der Code kommt erst auf Klick vom Server
    if (action === "öffnen" || action === "schließen") await waitFor(`document.querySelector('${pair}').getAttribute("aria-expanded") === "${codeVisible}"`, { desc: `Kopplung ${action}` });
    await has(action === "verlassen" ? ".set-tabs [data-v=allgemein][aria-selected=true]" : pair);
    const qr = await evaluate(`({
      open: document.querySelector('${pair}')?.getAttribute("aria-expanded") === "true",
      qr: !!document.querySelector("#addDevicePanel .qr svg"), copy: !!document.querySelector("#addDevicePanel button")
    })`);
    check(`MBT Sync · ${action} · Kopplungsdaten nur nach Anforderung`,
      [qr.open, qr.qr, qr.copy].every(value => value === codeVisible), JSON.stringify(qr));
  }

  for (const privacy of ["standard", "local", "confidential", "point", "kunde", "unbekannt"]) {
    const allowed = privacy === "standard";
    await open(`privacy-${privacy}`, "meetings/m1");
    await has(".share-card [role=switch]");
    const meeting = await evaluate(`({
      available: !document.querySelector(".share-card [role=switch]").disabled,
      unlock: !!document.querySelector(".share-card .btn")
    })`);
    check(`MBT Meeting · ${privacy} · Agent und Sync`, meeting.available === allowed && !meeting.unlock);
    await evaluate('location.hash = "#/clips/c1"');
    await has(".player");
    const clip = await evaluate(`({
      available: !!document.querySelector(".row.stack button:enabled"),
      locked: !!document.querySelector(".row.stack .lock-note"),
      profile: document.querySelector('[aria-label="Profil"] [aria-pressed=true]')?.dataset.v,
      editable: !!document.querySelector('[aria-label="Profil"] button:enabled'),
    })`);
    check(`MBT Video · ${privacy} · Upload nur im Standardprofil`,
      clip.available === allowed && clip.locked !== allowed && (clip.profile === "standard") === allowed &&
      clip.editable === ["standard", "local", "confidential"].includes(privacy));
  }

  await open("default", "einstellungen/agents");
  const grant = ".grant [role=switch]:enabled";
  await has(grant);
  await clickSelector('.set-tabs [data-v="erweitert"]');
  await clickSelector(".agent-card .disclose");
  await waitFor('JSON.parse(document.querySelector(".agent-card pre").textContent).mcpServers.tell.command !== "tell"');
  const exe = await evaluate('JSON.parse(document.querySelector(".agent-card pre").textContent).mcpServers.tell');
  check("Windows · MCP mit Leerzeichen im Pfad und genau einem Argument",
    exe.command === "C:\\Program Files\\Tell\\tell.exe" && JSON.stringify(exe.args) === '["mcp"]');
  await clickSelector('.set-tabs [data-v="agents"]');
  await has(grant);
  for (const allow of [true, false]) {
    await clickSelector(grant);
    await has(grant + `[aria-checked=${allow}]`);
    await clickText("#view button", "Agents verwalten");
    await has(".hooks .row.hook");
    check(`MBT Freigabe · Agents und Webhooks ${allow ? "an" : "aus"}`,
      (await state()).mcp.dictationsShared === allow);
    if (!allow) break;
    await clickSelector(".back");
    await has(grant + `[aria-checked=${allow}]`);
  }
  check("Agents · Token nur als Präfix, neue Token ohne Diktatrecht", await evaluate('document.querySelector(".tokens .token .mono").textContent === "tell_4f9c…" && !document.querySelector(".tokens input[value=\\"read:dictations\\"]").checked'));
  check("Webhooks · Zustellung über kopierbaren Statusbefehl", await evaluate('[...document.querySelectorAll(".hooks code")].some(c => c.textContent === "tell webhook status")'));
  await clickSelector('.hooks input[aria-label="Webhook-Adresse"]');
  await typeText("https://hooks.example.com/" + "lang/".repeat(30));
  await auditSurface("Webhooks mit langer Adresse");
  await open("default", "einstellungen/diktieren");
  await clickSelector(".hotkey-btn");
  await clickSelector("dialog .cap:last-child");
  await has(".cap.listening");
  await key("Escape", "Escape", 27);
  check("Eigene Taste · Escape verwirft ohne Konfigurationsänderung", !(await state()).configPosts.length &&
    await evaluate('!!document.querySelector("dialog[open] .cap[data-k=rightalt][aria-checked=true]")'));
  await clickSelector("dialog .cap:last-child");
  await has(".cap.listening");
  await key("F9", "F9", 120);
  await has('dialog .caps:not([aria-busy]) .cap:last-child[aria-checked=true]');
  await clickSelector("dialog .primary");
  check("Eigene Taste · F9 gespeichert und angezeigt", (await state()).config.hotkey === "f9" &&
    await evaluate('document.querySelector(".hotkey-btn").textContent === "F9"'));
  await clickSelector('.set-tabs [data-v="allgemein"]');
  await clickSelector("button.reopen");
  await clickSelector(".ob-foot .primary");
  await has('.keycap[data-key=f9][aria-checked=true]');
  await clickSelector(".ob-skip");
  await waitFor('document.activeElement?.matches("button.reopen")');
  pass("Eigene Taste · in Einrichtung übernommen, Fokus kehrt zurück");

  await open("default", "einstellungen/allgemein");
  await openWebviewSupport(evaluate, has);
  await auditSurface("WebView2 · Unterstützen");
  await open("nomic", "");
  at = "start";
  await step("weiter");
  await clickSelector(".setup-row");
  await has("dialog .mic-retry:not([hidden])");
  check("Einrichtung · kein Mikrofon, Zugriff und erneute Prüfung verfügbar", await evaluate('document.querySelectorAll(".mic-retry button:enabled").length === 2'));
  await auditSurface("Kein Mikrofon");
}

// Advance Chrome's animation callbacks one frame at a time. This keeps the
// artwork on a 30 Hz timeline even if PNG encoding takes longer than 33 ms.
// The microphone, recording status and history all use the preview API.
function installFrameClock() {
  let seq = 0, instant = 0;
  Object.defineProperty(performance, "now", { value: () => instant });
  const pending = new Map();
  window.requestAnimationFrame = fn => { pending.set(++seq, fn); return seq; };
  window.cancelAnimationFrame = id => pending.delete(id);
  window.tickPreview = t => {
    instant = t;
    const queue = [...pending.values()];
    pending.clear();
    for (const fn of queue) fn(t);
  };
}

async function motionProof({ cdp, session, navigate, evaluate, waitFor, clickSelector, typeText, base }) {
  const width = 1280, height = 800, fps = 30;
  await cdp.send("Emulation.setDeviceMetricsOverride", { width, height, deviceScaleFactor: 1, mobile: false }, session);
  await cdp.send("Page.addScriptToEvaluateOnNewDocument", { source: `(${installFrameClock})()` }, session);
  await navigate(`${base}/?mock=onboarding&obStep=0&engine=ready&theme=dark`);
  await waitFor(`(${glassAudit})()?.red > 100`);
  mkdirSync(dirname(resolve(MOTION_OUT)), { recursive: true });
  const encoder = spawn("/usr/bin/ffmpeg", ["-v", "error", "-f", "image2pipe", "-framerate", String(fps),
    "-i", "pipe:0", "-an", "-c:v", "libx264", "-threads", "2", "-crf", "16", "-pix_fmt", "yuv420p",
    "-movflags", "+faststart", "-y", resolve(MOTION_OUT)], { stdio: ["pipe", "ignore", "pipe"] });
  let messages = "", frame = 0;
  encoder.stderr.on("data", chunk => { messages += chunk; });
  encoder.stdin.on("error", err => { messages += err.message; });
  const done = new Promise(resolve => {
    encoder.on("error", err => { messages += err.message; resolve(1); });
    encoder.on("close", resolve);
  });
  const frames = async count => {
    for (let k = 0; k < count; k++) {
      await evaluate(`tickPreview(${5000 + frame++ * 1000 / fps})`);
      const shot = await cdp.send("Page.captureScreenshot", { format: "png", fromSurface: true }, session);
      await new Promise((resolve, reject) => {
        encoder.stdin.write(Buffer.from(shot.data, "base64"), err => err ? reject(err) : resolve());
      });
    }
  };
  try {
    await frames(84);
    await clickSelector(".ob-foot .primary");
    await waitFor('!!document.querySelector(".keycap")');
    await frames(38);
    await clickSelector(".ob-foot .primary");
    await waitFor('!!document.querySelector(".ob-try textarea")');
    await fetch(`${base}/__mock/recording?active=1`);
    await waitFor('document.querySelector(".ob kbd.down") && document.querySelector(".ob .silk")?.level > 0');
    await frames(78);
    await fetch(`${base}/__mock/recording?active=0&complete=1`);
    await waitFor('!document.querySelector(".ob kbd.down")');
    await typeText("Das ist mein erstes Diktat mit Tell.");
    await waitFor('!!document.querySelector(".ob-ok.yes")');
    await frames(34);
  } finally {
    encoder.stdin.end();
    if (await done !== 0) throw new Error(`FFmpeg: ${messages.slice(0, 400)}`);
  }
  chmodSync(resolve(MOTION_OUT), 0o644);
  pass("Beweisfilm aus Chrome", `${frame} Bilder, ${frame / fps} s, ${fps} fps`);
}

// Optional integration run. Use the actual embedded document, CSP, routes,
// validators and persistent stores, in a fresh home with no user's daemon.
function launchTell(binary, profile) {
  const home = join(profile, "tell");
  mkdirSync(home, { mode: 0o700 });
  // Statt des Browsers schreibt `xdg-open` nur seine Argumente mit; `wl-copy` und `xclip` nehmen den Text an
  const bin = join(profile, "bin"), opened = join(profile, "opened"), copied = join(profile, "copied");
  mkdirSync(bin);
  const tool = (name, script) => writeFileSync(join(bin, name), `#!/bin/sh\n${script}\n`, { mode: 0o755 });
  tool("xdg-open", `printf '%s\\n' "$@" > '${opened}.tmp' && mv '${opened}.tmp' '${opened}'`);
  for (const name of ["wl-copy", "xclip"]) tool(name, `cat > '${copied}'`);
  const env = { PATH: `${bin}:${process.env.PATH}`, HOME: home, TELL_HOME: home, XDG_RUNTIME_DIR: home, WAYLAND_DISPLAY: "wayland-e2e" };
  return new Promise((resolve, reject) => {
    const proc = spawn(binary, ["ui", "--port", "0", "--json"], { env, stdio: ["ignore", "pipe", "ignore"] });
    const timer = setTimeout(() => { proc.kill(); reject(new Error("tell ui antwortet nicht")); }, 10000);
    proc.once("error", err => { clearTimeout(timer); reject(err); });
    proc.once("exit", () => { clearTimeout(timer); reject(new Error("tell ui wurde vorzeitig beendet")); });
    // The local capability URL must never appear in logs or in process args.
    let output = "";
    proc.stdout.on("data", chunk => {
      output += chunk;
      let info;
      try { info = JSON.parse(output); } catch { return; }
      clearTimeout(timer);
      if (info.ok && new URL(info.url).origin === `http://127.0.0.1:${info.port}`) {
        resolve({ proc, port: info.port, url: info.url, token: info.token, home, opened, copied });
      } else {
        proc.kill();
        reject(new Error("Ungültige Antwort von tell ui"));
      }
    });
  });
}

/* Stand-in für den Dienst (`tell daemon`) an seinem echten Socket: die Seite fragt über das echte `tell ui`, eingefügt wird
   nichts. Den echten Dienst mit echtem Verlauf prüft crossplatform/linux/tests. */
async function fakeService(home) {
  // `arriving`: ein Diktat, das genau zwischen der Prüfung von `tell ui` und dem Auftrag an den Dienst ankommt
  const state = { rescue: null, inserts: 0, arriving: null };
  mkdirSync(join(home, "tell"), { recursive: true, mode: 0o700 });
  const answer = {
    status: () => ({ ok: true, state: "idle", model: "ready", model_loaded: true, hotkey: { ok: true, detail: "" } }),
    rescue: () => ({ ok: true, rescue: state.rescue }),
    rescue_dismiss: ({ at_ms }) => {
      if (state.arriving) { state.rescue = state.arriving; state.arriving = null; }
      const dismissed = state.rescue?.at_ms === at_ms;
      if (dismissed) state.rescue = null;
      return { ok: true, dismissed };
    },
    insert_last: () => { state.inserts++; const rescued = !!state.rescue; state.rescue = null; return { ok: true, rescued }; },
  };
  const server = createServer(socket => {
    let line = "";
    socket.on("error", () => {});
    socket.on("data", chunk => {
      line += chunk;
      if (!line.includes("\n")) return;
      const request = JSON.parse(line), { cmd } = request;
      socket.end(JSON.stringify(answer[cmd]?.(request) ?? { ok: false, error: { code: "bad_request", message: cmd } }) + "\n");
    });
  });
  await new Promise((resolve, reject) => { server.once("error", reject); server.listen(join(home, "tell/tell.sock"), resolve); });
  return { state, close: () => server.close() };
}

/* Alles, was Linux seit der gemeinsamen Oberfläche dazubekommt */
async function linuxDesktopJourney({ server, cdp, session, navigate, clickSelector, clickText, typeText, waitFor, evaluate, shot }) {
  const { url, port, home, copied } = server;
  const has = selector => waitFor(`!!document.querySelector(${JSON.stringify(selector)})`);
  const enter = async (selector, text) => { await clickSelector(selector); await typeText(text); };
  const dictation = async () => { await clickSelector('a[data-id="einstellungen"]'); await clickSelector('.set-tabs [data-v="diktieren"]'); };
  const reload = async () => { await navigate(url); await has("#nav a"); };
  const agent = async (token, path, init = {}) => {
    const r = await fetch(`http://127.0.0.1:${port}${path}`, { ...init, headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" } });
    return { code: r.status, body: await r.text() };
  };

  // Tastenmodi
  await dictation();
  for (const mode of ["hold", "auto", "toggle"]) {
    await clickSelector(`#activationMode [data-v="${mode}"]`);
    await waitFor(`document.querySelector('#activationMode:not([aria-busy]) [data-v="${mode}"]')?.getAttribute("aria-pressed") === "true"`);
  }
  // Profile
  await clickSelector('.dict-pages [data-v="profiles"]');
  await clickSelector(".profile-add");
  await enter('.profile-dialog input[aria-label="Name"]', "Kurznachrichten");
  await enter('.profile-dialog input[aria-label="Apps"]', "slack, signal-desktop");
  await clickText(".profile-dialog button", "Sichern");
  await has(".profiles [data-profile]");
  check("Linux · Diktierprofil nennt Programme ohne .exe",
    await evaluate(`document.querySelector(".profiles [data-profile]").textContent.includes("Apps: slack, signal-desktop") && !document.querySelector("#view").textContent.includes(".exe") && ![...document.querySelectorAll("#view input")].some(i => /\\.exe/.test(i.placeholder))`));
  // Ohne Verlauf und ausgeschlossene Apps
  await clickSelector('.dict-pages [data-v="text"]');
  await clickSelector('.dict-privacy [aria-label="Ohne Verlauf"]');
  await has('.dict-privacy [aria-label="Ohne Verlauf"][aria-checked=true]');
  await enter(".excluded-apps", "keepassxc");
  await clickText(".dict-privacy button", "Sichern");
  await waitFor(`fetch("/api/config", { headers: { "X-Tell-Token": ${JSON.stringify(server.token)} } }).then(r => r.json()).then(c => c.excludedApps === "keepassxc")`);
  await shot("Profile und Inkognito", ".dict-privacy");
  await reload();
  await dictation();
  await has('#activationMode [data-v="toggle"][aria-pressed=true]');
  await clickSelector('.dict-pages [data-v="profiles"]');
  await has(".profiles [data-profile]");
  const profileSaved = await evaluate('document.querySelector(".profiles [data-profile]").textContent.includes("Kurznachrichten")');
  await clickSelector('.dict-pages [data-v="text"]');
  check("Linux · Tastenmodus, Profil, Ohne Verlauf und Ausnahme bleiben nach Neuladen erhalten", profileSaved &&
    await evaluate(`!!document.querySelector('.dict-privacy [aria-label="Ohne Verlauf"][aria-checked=true]') && document.querySelector(".excluded-apps").value === "keepassxc"`));
  const config = JSON.parse(readFileSync(join(home, "config.json"), "utf8"));
  check("Linux · der Dienst liest dieselben Einstellungen", config.incognito === true && JSON.stringify(config).includes("keepassxc"), Object.keys(config).join(", "));
  await clickSelector('.dict-privacy [aria-label="Ohne Verlauf"]');
  await has('.dict-privacy [aria-label="Ohne Verlauf"][aria-checked=false]');
  // Einstellungssuche ohne Sackgassen
  const settingsHits = async query => {
    await evaluate(`(() => { const i = document.querySelector(".set-search"); i.value = ${JSON.stringify(query)}; i.dispatchEvent(new Event("input", { bubbles: true })); })()`);
    return evaluate('[...document.querySelectorAll(".set-hit")].map(b => b.dataset.id)');
  };
  const found = await settingsHits("inkognito"), dead = [...await settingsHits("windows"), ...await settingsHits("bluetooth")];
  check("Linux · Einstellungssuche findet Inkognito und Sync, aber nichts, was es hier nicht gibt", found.includes("incognito") && (await settingsHits("sync")).length > 0 && !dead.length, [...found, "|", ...dead].join(" "));

  // Verlauf, Suche, Kopieren und Rettungskarte
  const recordings = join(home, "data/recordings");
  mkdirSync(recordings, { recursive: true });
  writeFileSync(join(recordings, "rec-e2e.txt"), "Die Lieferung aus Bremen kommt am Freitag.");
  const service = await fakeService(home);
  try {
    service.state.rescue = { id: "rec-e2e", text: "Die Lieferung aus Bremen kommt am Freitag.", cause: "focus_changed", at_ms: Date.now() };
    await reload();
    await clickSelector('a[data-id="verlauf"]');
    await has('.h-item[data-id="rec-e2e"]');
    await has('.rescue[data-rescue="rec-e2e"]');
    await shot("Rettungskarte", ".rescue");
    await clickSelector(".rescue-copy");
    for (let i = 0; i < 250 && !(existsSync(copied) && readFileSync(copied, "utf8") === service.state.rescue.text); i++) await sleep(20);
    check("Linux · Kopieren geht über die Zwischenablage der Sitzung", existsSync(copied) && readFileSync(copied, "utf8") === service.state.rescue.text);
    // Eingefügt wird erst, wenn der Nutzer Tell verlassen hat
    await clickSelector(".rescue-insert");
    await sleep(900);
    const early = service.state.inserts;
    await evaluate("document.hasFocus = () => false");
    await waitFor('!document.querySelector(".rescue")');
    check("Linux · Einfügen wartet, bis das Zielfeld den Cursor hat", early === 0 && service.state.inserts === 1, `${early} vorher, ${service.state.inserts} danach`);
    service.state.rescue = { id: "", text: "Nur im Speicher", cause: "not_delivered", at_ms: Date.now() + 1 };
    await reload();
    await has(".rescue");
    check("Linux · Rettungskarte sagt „Nicht eingefügt“ nur einmal", await evaluate(`document.querySelector(".rescue .t")?.textContent`) === "Nicht eingefügt – gesichert");
    service.state.arriving = { id: "", text: "Kam gerade dazu", cause: "not_delivered", at_ms: Date.now() + 2 };
    await clickSelector(".rescue-dismiss");
    await waitFor('document.querySelector(".rescue-text")?.textContent === "Kam gerade dazu"');
    check("Linux · Verwerfen der alten Karte lässt ein neues Diktat stehen und zeigt es", service.state.rescue?.text === "Kam gerade dazu");
    await clickSelector(".rescue-dismiss");
    await waitFor('!document.querySelector(".rescue")');
    check("Linux · Verwerfen erreicht den Dienst", service.state.rescue === null);
  } finally { service.close(); }
  await clickSelector("#findBtn");
  await typeText("bremen");
  await waitFor('!document.querySelector("#cg-pages") && document.querySelector(".cmdk-list")?.textContent.includes("Lieferung aus Bremen")');
  await shot("Suche", ".cmdk-panel");
  await cdp.send("Input.dispatchKeyEvent", { type: "keyDown", key: "Escape", code: "Escape", windowsVirtualKeyCode: 27 }, session);
  await waitFor('!document.querySelector(".cmdk")');
  pass("Linux · Suche findet ein Diktat im Volltext");

  // Agents: Token, Sperre, Widerruf, Webhook, Kommandozeile
  await evaluate('location.hash = "#/einstellungen/webhooks"');
  await enter('.tokens input[aria-label="Token-Name"]', "E2E");
  await clickText(".tokens button", "Token erstellen");
  await has("code.secret");
  const token = await evaluate('document.querySelector("code.secret").textContent');
  const rpc = { method: "POST", body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/list" }) };
  const both = async () => [await agent(token, "/v1/health"), await agent(token, "/mcp", rpc)];
  const lock = 'button[aria-label="Agent-Zugriff sperren"]';
  const open = await both();
  const lockRow = () => evaluate(`document.querySelector(${JSON.stringify(lock)}).closest(".row").innerText`);
  const openRow = await lockRow();
  await clickSelector(lock);
  await has(`${lock}[aria-checked=true]:enabled`);
  check("Linux · die Sperre unter Webhooks nennt den pausierten Geräte-Sync",
    openRow.includes("pausiert auch der Geräte-Sync") && (await lockRow()).includes("Auch der Geräte-Sync pausiert"), openRow);
  await shot("Agents gesperrt", ".tokens");
  const locked = await both();
  check("Linux · gesperrt: /v1 und /mcp antworten mit 503 und ohne Inhalt",
    open.every(r => r.code === 200) && locked.every(r => r.code === 503 && !/tell_|version/.test(r.body)), [...open, ...locked].map(r => r.code).join(", "));
  await clickSelector(lock);
  await has(`${lock}[aria-checked=false]:enabled`);
  check("Linux · entsperrt: dasselbe Token gilt sofort wieder", (await both()).every(r => r.code === 200));
  await clickSelector('button[aria-label="Token E2E widerrufen"]');
  await clickText("dialog button", "Widerrufen");
  await waitFor('!document.querySelector(".token")');
  check("Linux · widerrufen: Token abgelehnt", (await both()).every(r => r.code === 401));
  await enter('input[aria-label="Webhook-Adresse"]', "https://example.com/tell");
  await clickText(".hooks button", "Webhook hinzufügen");
  await has(".hook[data-hook]");
  await clickText("#view button", "Einrichten");
  for (let i = 0; i < 100 && !existsSync(join(home, ".local/bin/tell")); i++) await sleep(20);
  await waitFor('document.querySelector("#view").textContent.includes("Eingerichtet, aber")');
  check("Linux · Kommandozeile liegt in ~/.local/bin", existsSync(join(home, ".local/bin/tell")));
  await shot("Agents und Webhooks", ".hook");

  // Sync, Meetings und Videos sind da
  const api = path => evaluate(`fetch(${JSON.stringify(path)}, { headers: { "X-Tell-Token": ${JSON.stringify(server.token)} } }).then(r => r.json())`);
  const sync = await api("/api/sync"), caps = (await api("/api/status")).capabilities;
  check("Linux · Sync ist da und aus, ohne Wörter im Status", sync.available === true && sync.enabled === false && caps.sync === true && !/recovery_words|pairingUri|qrSvg/.test(JSON.stringify(sync))
    && await evaluate(`!document.querySelector('a[data-id="sync"]')`));
  const clips = await api("/api/clips"), clipSettings = await api("/api/clips/settings");
  check("Linux · Videos sind da, leer und mit gesperrten Anmeldedialogen", caps.clips === true && clips.items?.length === 0 && clips.recoverable?.length === 0
    && ["pinentry", "swaylock"].every(a => clipSettings.lockedApps?.includes(a)) && await evaluate(`!!document.querySelector('a[data-id="clips"]')`));
  check("Linux · Meetings sind da", caps.meetings === true && await evaluate(`!!document.querySelector('a[data-id="meetings"]')`));
}

async function linuxJourney({ server, cdp, session, navigate, clickSelector, clickText, typeText, waitFor, evaluate, auditSurface }) {
  const { url } = server;
  const shots = [];
  const has = selector => waitFor(`!!document.querySelector(${JSON.stringify(selector)})`);
  const shot = async (label, selector) => {
    await has(selector);
    await auditSurface("Linux · " + label);
    if (PROOF_DIR) shots.push({ label, data: (await cdp.send("Page.captureScreenshot", { format: "png" }, session)).data });
  };
  const enter = async (selector, text) => { await clickSelector(selector); await typeText(text); };
  // Der Weg des Nutzers: `tell ui` übergibt dem Browser einen Einmal-Link
  for (let i = 0; i < 200 && !existsSync(server.opened); i++) await sleep(20);
  const argv = readFileSync(server.opened, "utf8").trim();
  check("Linux · xdg-open sieht kein Sitzungs-Token", !argv.includes(server.token) && !argv.includes("/session/") && argv.startsWith(`http://127.0.0.1:${server.port}/open/`));
  await navigate(argv);
  await has(".first-use .reopen");
  check("Linux · Einmal-Link öffnet Tell genau einmal", await evaluate("location.pathname") === new URL(url).pathname
    && (await fetch(argv, { redirect: "manual" })).status === 401);
  check("Linux · Erster Start zeigt das ruhige Zeichen", await evaluate(`(${signetAudit})(".first-use")?.glass`) === 0);
  await shot("Erster Start", ".first-use");
  await clickSelector(".first-use .reopen");
  await clickSelector(".ob-foot .primary");
  await clickSelector('.keycap[data-key="rightctrl"]');
  await has('.keycaps:not([aria-busy]) [data-key="rightctrl"][aria-checked=true]');
  await shot("Taste ändern", ".setup-row");
  await clickSelector(".ob-skip");
  await clickSelector('a[data-id="woerter"]');
  await enter('.add input[aria-label="Begriff"]', "Morgenstern");
  await enter(".add input + input", "Morgen Stern");
  await clickSelector(".add .primary");
  await shot("Wörterbuch", '.w-item[data-key="Morgenstern"] .heard-as');
  await clickSelector('[data-v="snippets"]');
  await enter('.add input[aria-label="Auslöser"]', "Testgruß");
  await enter('.add input[aria-label="Text"]', "Bis morgen!");
  await clickSelector(".add .primary");
  await shot("Textbausteine", '.w-item[data-key="Testgruß"]');
  await clickSelector('a[data-id="einstellungen"]');
  await clickSelector('.set-tabs [data-v="allgemein"]');
  await has("button.reopen");
  const mode = await evaluate('document.documentElement.dataset.theme === "light" ? "dark" : "light"');
  await clickSelector(`[data-v="${mode}"]`);
  await waitFor(`document.documentElement.dataset.theme === "${mode}"`);
  await shot("Darstellung", "button.reopen");
  await evaluate(`location.hash = "#/einstellungen/unterstuetzen"`);
  await has(".support .signet");
  await shot("Unterstützung", '.support a[href="https://usetell.app/support#unterstuetzen"]');
  await clickSelector(".back");
  await clickSelector('.set-tabs [data-v="agents"]');
  const grant = ".grant [role=switch]:enabled";
  await has(grant);
  await clickSelector('.set-tabs [data-v="erweitert"]');
  await clickSelector(".agent-card .disclose");
  await waitFor('JSON.parse(document.querySelector(".agent-card pre").textContent).mcpServers.tell.command !== "tell"');
  const exe = await evaluate('JSON.parse(document.querySelector(".agent-card pre").textContent).mcpServers.tell');
  check("Linux · kopierbare MCP-Konfiguration hat genau ein Argument",
    exe.command === realpathSync(LINUX_BIN) && JSON.stringify(exe.args) === '["mcp"]');
  await clickSelector('.set-tabs [data-v="agents"]');
  // No user data, daemon, or configured destinations in this temporary profile.
  await has(grant + '[aria-checked=false]');
  for (const allow of [true, false]) {
    await clickSelector(grant);
    await has(grant + `[aria-checked=${allow}]`);
    await clickText("#view button", "Agents verwalten");
    await waitFor('document.querySelector("#view .back") && document.querySelector("#view").textContent.includes("Agents & Webhooks")');
    await clickSelector(".back");
    await has(grant + `[aria-checked=${allow}]`);
    pass(`Linux · Freigabe ${allow ? "erteilt" : "zurückgenommen"} und nach „Agents verwalten“ erhalten`);
  }
  // An empty document in between guarantees the second visit reads the stores.
  await cdp.send("Page.navigate", { url: "about:blank" }, session);
  await waitFor('location.href === "about:blank"');
  await navigate(url);
  await has(".first-use");
  await clickSelector('a[data-id="einstellungen"]');
  await clickSelector('.set-tabs [data-v="diktieren"]');
  await has(".hotkey-btn");
  check("Linux · Taste und Darstellung bleiben nach Neuladen erhalten",
    await evaluate(`document.querySelector(".hotkey-btn").textContent.includes("Rechte Strg") && document.documentElement.dataset.theme === "${mode}"`));
  await clickSelector('a[data-id="woerter"]');
  await has('.w-item[data-key="Morgenstern"] .heard-as');
  await clickSelector('[data-v="snippets"]');
  await has('.w-item[data-key="Testgruß"]');
  check("Linux · Wörterbuch, Aussprache und Textbaustein bleiben nach Neuladen erhalten",
    await evaluate('document.querySelector(".w-item").textContent.includes("Bis morgen!")'));
  await linuxDesktopJourney({ server, cdp, session, navigate, clickSelector, clickText, typeText, waitFor, evaluate, shot });
  if (PROOF_DIR) await writeSheet(cdp, shots, join(PROOF_DIR, "linux-e2e.png"), {
    cols: 2, tileW: 720, aspect: VIEWPORT.height / VIEWPORT.width, title: "Tell   /   Linux mit lokalem tell ui",
  });
}

async function main() {
  const profile = mkdtempSync(join(tmpdir(), "tell-e2e-ui-"));
  let server = null, chrome = null, cdp = null;
  const errors = [];
  let conflicts = 0;
  try {
    server = LINUX_BIN ? await launchTell(resolve(LINUX_BIN), profile) : await launchMock();
    const base = `http://127.0.0.1:${server.port}`;
    chrome = await launchChrome(profile);
    cdp = await CDP.connect(chrome.wsUrl);
    const { targetId } = await cdp.send("Target.createTarget", { url: "about:blank" });
    const { sessionId } = await cdp.send("Target.attachToTarget", { targetId, flatten: true });
    const S = sessionId;

    cdp.on("Runtime.exceptionThrown", p => {
      const d = p.exceptionDetails || {};
      errors.push(`pageerror: ${d.exception?.description || d.text || "unbekannt"}`);
    });
    cdp.on("Runtime.consoleAPICalled", p => {
      if (p.type !== "error") return;
      errors.push(`console.error: ${(p.args || []).map(a => a.value ?? a.description ?? "").join(" ")}`);
    });
    cdp.on("Log.entryAdded", p => {
      if (p.entry?.level !== "error") return;
      // Erwartet: der Klick auf eine überholte Rettungskarte wird mit 409 abgelehnt, und Chrome protokolliert jede 4xx
      if (LINUX_BIN && /status of 409/.test(p.entry.text) && p.entry.url?.endsWith("/api/rescue/dismiss") && !conflicts++) return;
      // Die Adresse nennt die Ursache; das Sitzungs-Token darin gehört nicht ins Protokoll
      const url = (p.entry.url || "").replace(/\b[a-f0-9]{24,}\b/gi, "[geschützt]");
      errors.push(`log.error: ${p.entry.text || ""} (${url})`);
    });
    const external = new Set();
    cdp.on("Network.requestWillBeSent", ({ request }) => {
      const url = new URL(request.url);
      if (url.origin !== base && !["about:", "data:"].includes(url.protocol)) external.add(url.origin);
    });
    await cdp.send("Network.enable", {}, S);
    await cdp.send("Page.enable", {}, S);
    await cdp.send("Runtime.enable", {}, S);
    await cdp.send("Log.enable", {}, S);
    await cdp.send("Emulation.setDeviceMetricsOverride", { width: VIEWPORT.width, height: VIEWPORT.height, deviceScaleFactor: 1, mobile: false }, S);

    const evaluate = async (expression, { awaitPromise = true } = {}) => {
      const r = await cdp.send("Runtime.evaluate", { expression, returnByValue: true, awaitPromise, userGesture: true }, S);
      if (r.exceptionDetails) {
        const desc = r.exceptionDetails.exception?.description || r.exceptionDetails.text || "eval error";
        throw new Error(`JS-Fehler: ${desc}\n${expression.slice(0, 200)}`);
      }
      return r.result?.value;
    };

    const waitFor = async (expression, { timeout = 6000, desc = expression.slice(0, 80) } = {}) => {
      const end = Date.now() + timeout;
      let lastErr = null;
      while (Date.now() < end) {
        try {
          const v = await evaluate(expression);
          if (v) return v;
        } catch (e) { lastErr = e; }
        await sleep(40);
      }
      throw new Error(`Timeout (${timeout} ms) beim Warten auf: ${desc}${lastErr ? ` (${lastErr.message})` : ""}`);
    };

    const navigate = async url => {
      // Erst entladen: Der Mock tauscht mit ?mock= sofort seinen Zustand. Polls und Bilder der alten Seite dürfen ihn nicht mehr treffen.
      await cdp.send("Page.navigate", { url: "about:blank" }, S);
      await waitFor('location.href === "about:blank" && document.readyState === "complete"', { desc: "leere Seite vor dem Laden" });
      await cdp.send("Page.navigate", { url }, S);
      await waitFor(`document.readyState === "complete" && !!document.querySelector("#view")`, { timeout: 10000, desc: "Tell-Oberfläche" });
      await evaluate(`document.fonts.ready.then(() => true)`);
      await sleep(80);
    };

    const clickPoint = async (x, y) => {
      await cdp.send("Input.dispatchMouseEvent", { type: "mouseMoved", x, y }, S);
      await cdp.send("Input.dispatchMouseEvent", { type: "mousePressed", x, y, button: "left", buttons: 1, clickCount: 1 }, S);
      await cdp.send("Input.dispatchMouseEvent", { type: "mouseReleased", x, y, button: "left", buttons: 0, clickCount: 1 }, S);
    };

    const elementRect = async (selector, index = 0) => evaluate(`(() => {
      const el = document.querySelectorAll(${JSON.stringify(selector)})[${index}];
      if (!el) return null;
      el.scrollIntoView({ block: "center", inline: "center" });
      const r = el.getBoundingClientRect();
      return { x: r.x, y: r.y, left: r.left, top: r.top, right: r.right, bottom: r.bottom, width: r.width, height: r.height };
    })()`);

    const clickSelector = async (selector, { index = 0, timeout = 5000 } = {}) => {
      const end = Date.now() + timeout;
      let rect = null;
      while (Date.now() < end) {
        rect = await evaluate(`(() => {
          const list = [...document.querySelectorAll(${JSON.stringify(selector)})];
          const el = list[${index}];
          if (!el) return null;
          const r = el.getBoundingClientRect();
          if (r.width <= 0 || r.height <= 0) return null;
          if (r.top < 0 || r.bottom > innerHeight || r.left < 0 || r.right > innerWidth) el.scrollIntoView({ block: "center", inline: "center" });
          return true;
        })()`);
        if (rect) break;
        await sleep(40);
      }
      if (!rect) throw new Error(`Nicht sichtbar/findbar: ${selector}[${index}]`);
      await sleep(30);
      rect = await elementRect(selector, index);
      if (!rect) throw new Error(`Element verschwunden: ${selector}[${index}]`);
      await clickPoint(rect.left + rect.width / 2, rect.top + rect.height / 2);
    };

    const clickText = async (selector, text, { timeout = 5000 } = {}) => {
      const idx = await waitFor(`(() => {
        const list = [...document.querySelectorAll(${JSON.stringify(selector)})];
        const i = list.findIndex(el => (el.textContent || "").trim().includes(${JSON.stringify(text)}));
        return i >= 0 ? i + 1 : null;
      })()`, { timeout, desc: `Button ${selector} mit Text "${text}"` });
      await clickSelector(selector, { index: idx - 1 });
    };

    const pressKey = async (key, { code = key, vk = 0, modifiers = 0, text } = {}) => {
      await cdp.send("Input.dispatchKeyEvent", { type: "keyDown", key, code, windowsVirtualKeyCode: vk, nativeVirtualKeyCode: vk, modifiers, text }, S);
      await cdp.send("Input.dispatchKeyEvent", { type: "keyUp", key, code, windowsVirtualKeyCode: vk, nativeVirtualKeyCode: vk, modifiers }, S);
    };
    const typeText = async text => {
      await cdp.send("Input.insertText", { text }, S);
      await sleep(40);
    };

    const auditPage = async label => {
      await auditSurface(label);
      const r = await evaluate(`(() => {
        const links = [...document.querySelectorAll("a[href]")].map(a => ({
          href: a.getAttribute("href") || "",
          target: a.getAttribute("target") || "",
          rel: a.getAttribute("rel") || "",
        }));
        const badPlaceholders = links.filter(l => l.href.includes("TODO_"));
        const supportLinks = links.filter(l => l.href === "https://usetell.app/support#unterstuetzen");
        const badSupportRel = supportLinks.filter(l => l.target !== "_blank" || !l.rel.includes("noopener"));
        const sw = document.documentElement.scrollWidth;
        const iw = window.innerWidth;
        return { badPlaceholders, supportCount: supportLinks.length, badSupportRel, sw, iw, overflow: sw > iw };
      })()`);
      check(`${label}: keine TODO-Platzhalter-Links`, r.badPlaceholders.length === 0);
      if (label.includes("Onboarding")) {
        check(`${label}: kein Unterstützen-Link im Onboarding`, r.supportCount === 0);
      } else if (label.includes("Einstellungen/allgemein")) {
        check(`${label}: Unterstützen-Link vorhanden & noopener`, r.supportCount === 1 && r.badSupportRel.length === 0);
      }
      check(`${label}: kein horizontaler Overflow`, !r.overflow, `scrollWidth=${r.sw}, innerWidth=${r.iw}`);
    };

    const auditSurface = async label => {
      await evaluate(`(async () => {
        await document.fonts.ready;
        const root = document.querySelector("dialog[open], .cmdk-panel") || document.querySelector(".ob") || document.body;
        // Don't read opacity, bounds or text during the dialog's entrance transition.
        await new Promise(resolve => requestAnimationFrame(resolve));
        const active = root.getAnimations({subtree:true}).filter(a => a.effect.getComputedTiming().endTime <= 350);
        await Promise.allSettled(active.map(a => a.finished));
      })()`);
      const a = await evaluate(`(${surfaceAudit})()`);
      check(`${label}: keine horizontal abgeschnittenen Inhalte`, !a.clipped.length, a.clipped.join(", "));
      check(`${label}: Textkontrast ≥ 4,5:1`, a.count > 0 && !a.faint.length,
        a.faint.length ? a.faint.join(", ") : `${a.count} Texte, min. ${a.min}:1`);
      return a;
    };
    const auditGlass = async (label, kind) => {
      const c = await evaluate(`(${glassAudit})()`);
      check(`${label}: ${kind} hochauflösend, mit Licht und Schatten, ohne Anschnitt`,
        c && Math.abs(c.scale - c.dpr) < .02 && c.red > 100 && c.bright > 5 && c.shade > 5 && !c.edge, JSON.stringify(c));
    };
    const auditSignet = async (label, scope) => {
      const c = await evaluate(`(${signetAudit})(${JSON.stringify(scope)})`);
      check(`${label}: ruhiges einfarbiges Tell-Zeichen statt Glasapfel`,
        c && !c.glass && c.size.every(n => n > 30 && n < 60) && c.colors.length === 1 && c.colors[0] === c.want, JSON.stringify(c));
    };
    const shots = new Map();
    const capture = async key => {
      if (!PROOF_OUT) return;
      await sleep(240);
      const r = await cdp.send("Page.captureScreenshot", { format: "png", fromSurface: true }, S);
      shots.set(key, r.data);
    };

    await cdp.send("Emulation.setEmulatedMedia", { features: [{ name: "prefers-reduced-motion", value: "reduce" }] }, S);
    if (LINUX_BIN) {
      const expected = assembleUi();
      const response = await fetch(server.url, { redirect: "error" });
      check("Linux · eingebettete Oberfläche entspricht dem aktuellen Quelltext", response.ok &&
        await response.text() === expected.replace("__TELL_TOKEN__", server.token));
      await linuxJourney({ server, cdp, session: S, navigate, clickSelector, clickText, typeText, waitFor, evaluate, auditSurface });
      check("0 externe Netzwerkanfragen", !external.size);
      check("0 Browserfehler", !errors.length, `${errors.length} Fehler`);
      return;
    }
    if (MOTION_OUT) {
      await cdp.send("Emulation.setEmulatedMedia", { features: [] }, S);
      await motionProof({ cdp, session: S, navigate, evaluate, waitFor, clickSelector, typeText, base });
      check("0 externe Netzwerkanfragen", !external.size, [...external].join(", "));
      check("0 Browserfehler", !errors.length, errors.slice(0, 3).join(", "));
      return;
    }
    if (process.argv.includes("--layouts-only")) {
      await inspectLayouts({ cdp, session: S, navigate, evaluate, waitFor, auditSurface, auditGlass, auditSignet, base });
      check("0 externe Netzwerkanfragen", !external.size, [...external].join(", "));
      check("0 Browserfehler", !errors.length, errors.slice(0, 3).join(", "));
      return;
    }
    await checkStateModels({ base, navigate, clickSelector, clickText, evaluate, waitFor, pressKey, typeText, auditSurface });
    await cdp.send("Emulation.setEmulatedMedia", { features: [] }, S);
    if (process.argv.includes("--state-only")) {
      check("0 externe Netzwerkanfragen", !external.size, [...external].join(", "));
      check("0 Browserfehler", !errors.length, errors.slice(0, 3).join(", "));
      return;
    }

    const auditOnboardingStep = async stepLabel => {
      const geo = await evaluate(`(() => {
        const rect = el => { const r = el.getBoundingClientRect(); return { left: r.left, top: r.top, right: r.right, bottom: r.bottom, width: r.width, height: r.height }; };
        const panels = [...document.querySelectorAll(".ob, .ob-panel, .ob-content")].map(el => ({
          cls: el.className, sh: el.scrollHeight, ch: el.clientHeight, ow: el.scrollWidth, cw: el.clientWidth,
          kids: [...el.children].map(k => ({ cls: k.className, h: Math.round(k.getBoundingClientRect().height), sh: k.scrollHeight })).slice(0, 6),
        }));
        const primary = document.querySelector(".ob-foot .btn.primary");
        const pr = primary ? rect(primary) : null;
        return {
          panels,
          docSh: document.documentElement.scrollHeight, docCh: document.documentElement.clientHeight,
          bodySh: document.body.scrollHeight, innerH: window.innerHeight,
          primary: pr,
          viewport: { w: innerWidth, h: innerHeight },
          primaryText: primary?.textContent?.trim() || "",
          heading: document.querySelector(".ob h2")?.textContent?.trim() || "",
          lead: document.querySelector(".ob .lead")?.textContent?.trim() || "",
          modelLine: document.querySelector(".ob-foot .left")?.textContent?.trim() || "",
        };
      })()`);
      const noScroll = geo.panels.every(p => p.sh <= p.ch + 1) && geo.docSh <= geo.docCh + 1 && geo.bodySh <= geo.innerH + 1;
      const badPanel = geo.panels.find(p => p.sh > p.ch + 1);
      check(`${stepLabel}: kein Überlauf/keine Scrollbar`, noScroll,
        badPanel ? `.${badPanel.cls} scrollHeight=${badPanel.sh} > clientHeight=${badPanel.ch} (${JSON.stringify(badPanel.kids)})` : `doc ${geo.docSh}/${geo.docCh}, body ${geo.bodySh}/${geo.innerH}`);
      const p = geo.primary;
      const pOk = !!p && p.width > 0 && p.height > 0 && p.left >= 0 && p.top >= 0 && p.right <= geo.viewport.w && p.bottom <= geo.viewport.h;
      check(`${stepLabel}: primärer Button vollständig im Viewport`, pOk, p ? `"${geo.primaryText}" [${p.left.toFixed(1)},${p.top.toFixed(1)} – ${p.right.toFixed(1)},${p.bottom.toFixed(1)}] in ${geo.viewport.w}×${geo.viewport.h}` : "fehlt");
      return geo;
    };

    // ─────────────────────────────────────────────────────────────────────
    // 1. Onboarding: alle 4 Schritte, Dark & Light
    // ─────────────────────────────────────────────────────────────────────
    for (const theme of ["dark", "light"]) {
      await navigate(`${base}/?mock=onboarding&obStep=0&engine=loading&theme=${theme}`);
      await waitFor(`!!document.querySelector(".ob")`, { desc: "Onboarding-Overlay" });
      check(`Onboarding ${theme}: Theme aktiv`, (await evaluate(`document.documentElement.dataset.theme`)) === theme);
      const steps = [
        { heading: "Sprich einfach." },
        { heading: "Deine Taste" },
        { heading: "Dein erstes Diktat" },
        { heading: "Fast bereit" },
      ];
      for (let i = 0; i < steps.length; i++) {
        const stepLabel = `Onboarding ${theme} Schritt ${i + 1}`;
        try {
          await waitFor(`document.querySelector(".ob h2")?.textContent === ${JSON.stringify(steps[i].heading)}`, { desc: `${stepLabel} Überschrift` });
        } catch (e) {
          fail(`${stepLabel}: Überschrift`, e.message);
          break;
        }
        const geo = await auditOnboardingStep(stepLabel);
        await auditSurface(stepLabel);
        if (i === 3) await auditSignet(stepLabel, ".ob");
        else if (i !== 1) {
          await waitFor(`(${glassAudit})()?.red > 100`, { desc: "Glas gerendert" });
          await auditGlass(stepLabel, i === 2 ? "Sprachwelle" : "Glasapfel");
        }

        if (i < 3) {
          await capture(`${theme}-ob${i + 1}`);
          if (i === 2) {
            // Manuell tippen darf das Diktat-Erfolgsfeedback NIE auf „Sitzt.“ schalten
            await clickSelector(".ob-try textarea");
            await typeText("Manuell getippt ohne Diktat.");
            await sleep(180);
            const ok = await evaluate(`(() => { const n = document.querySelector(".ob-ok"); return { cls: n?.className || "", text: n?.textContent || "", ta: document.querySelector(".ob-try textarea")?.value || "" }; })()`);
            check(`${stepLabel}: manuelles Tippen lässt .ob-ok ohne .yes`, !/\\byes\\b/.test(ok.cls), `class="${ok.cls}", text="${ok.text.slice(0, 80)}"`);
            check(`${stepLabel}: .ob-ok behauptet nicht „Sitzt.“`, !/Sitzt\\./.test(ok.text), `text="${ok.text.slice(0, 80)}"`);
            check(`${stepLabel}: Textarea enthält den manuellen Text`, ok.ta === "Manuell getippt ohne Diktat.");
          }
          await clickSelector(".ob-foot .btn.primary");
          continue;
        }

        // Schritt 4: Modell lädt noch → ehrlich „Fast bereit“ / „Verstanden“ (nie „Alles bereit“)
        check(`${stepLabel} (lädt): zeigt „Fast bereit“, nicht „Alles bereit“`, geo.heading === "Fast bereit" && geo.heading !== "Alles bereit", `Überschrift="${geo.heading}"`);
        check(`${stepLabel} (lädt): Button „Verstanden“`, geo.primaryText === "Verstanden", `"${geo.primaryText}"`);
        check(`${stepLabel} (lädt): „Sprachmodell wird vorbereitet“`, geo.modelLine === "Sprachmodell wird vorbereitet", `"${geo.modelLine}"`);
        check(`${stepLabel} (lädt): Lead beschreibt Hintergrund-Laden`, geo.lead === "Das Sprachmodell lädt im Hintergrund fertig — Tell wartet danach leise im Infobereich auf deine Taste.", `"${geo.lead}"`);
        await capture(`${theme}-ob4-loading`);

        // Modell wird fertig, während Schritt 4 offen ist → Ansicht aktualisiert sich automatisch
        try {
          await fetch(`${base}/__mock/engine?ready=1`);
          await waitFor(`document.querySelector(".ob h2")?.textContent === "Alles bereit" && document.querySelector(".ob-foot .btn.primary")?.textContent.trim() === "Los geht’s" && document.querySelector(".ob-foot .left")?.textContent.includes("Sprachmodell bereit")`, { timeout: 4000, desc: `${stepLabel}: automatische Aktualisierung auf „Alles bereit“` });
          pass(`${stepLabel} (bereit): aktualisiert sich ohne Neuladen auf „Alles bereit“`);
        } catch (e) {
          fail(`${stepLabel} (bereit): aktualisiert sich ohne Neuladen auf „Alles bereit“`, e.message);
          break;
        }
        const readyGeo = await auditOnboardingStep(`${stepLabel} (Modell bereit)`);
        check(`${stepLabel} (bereit): zeigt „Alles bereit“`, readyGeo.heading === "Alles bereit", `Überschrift="${readyGeo.heading}"`);
        check(`${stepLabel} (bereit): Button „Los geht’s“`, readyGeo.primaryText === "Los geht’s", `"${readyGeo.primaryText}"`);
        check(`${stepLabel} (bereit): „Sprachmodell bereit“`, readyGeo.modelLine === "Sprachmodell bereit", `"${readyGeo.modelLine}"`);
        check(`${stepLabel} (bereit): Lead „Tell wartet leise…“`, readyGeo.lead === "Tell wartet leise im Infobereich auf deine Taste.", `"${readyGeo.lead}"`);
        await capture(`${theme}-ob4-ready`);
        await clickSelector(".ob-foot .btn.primary"); // „Los geht’s“
        try {
          await waitFor(`!document.querySelector(".ob")`, { desc: "Onboarding schließt nach Los geht’s" });
          pass(`${stepLabel}: „Los geht’s“ schließt Onboarding`);
        } catch (e) {
          fail(`${stepLabel}: „Los geht’s“ schließt Onboarding`, e.message);
        }
      }
      await auditPage(`Onboarding ${theme}`);
    }

    // ─────────────────────────────────────────────────────────────────────
    // 2. Verlauf & Kontrast-Gate, Dark & Light  +  3. Wortkorrektur-Dialog
    // ─────────────────────────────────────────────────────────────────────
    for (const theme of ["dark", "light"]) {
      await navigate(`${base}/?mock=default&theme=${theme}`);
      await waitFor(`document.querySelectorAll(".hit-word").length > 0`, { desc: `Verlauf mit .hit-word (${theme})` });
      check(`Verlauf ${theme}: Theme aktiv`, (await evaluate(`document.documentElement.dataset.theme`)) === theme);

      const contrast = await evaluate(`(() => {
        const parse = s => {
          const m = /^rgba?\\(\\s*([\\d.]+)[,\\s]+([\\d.]+)[,\\s]+([\\d.]+)(?:\\s*[,/]\\s*([\\d.]+))?\\s*\\)$/i.exec(s || "");
          if (!m) return [0, 0, 0, 0];
          return [+m[1], +m[2], +m[3], m[4] === undefined ? 1 : +m[4]];
        };
        const over = (fg, bg) => {
          const a = fg[3];
          return [fg[0] * a + bg[0] * (1 - a), fg[1] * a + bg[1] * (1 - a), fg[2] * a + bg[2] * (1 - a), 1];
        };
        const effBg = el => {
          const chain = [];
          for (let n = el; n; n = n.parentElement) chain.push(parse(getComputedStyle(n).backgroundColor));
          let bg = parse(getComputedStyle(document.documentElement).backgroundColor);
          if (bg[3] === 0) bg = parse(getComputedStyle(document.body).backgroundColor);
          if (bg[3] === 0) bg = [255, 255, 255, 1];
          for (const layer of chain.reverse()) if (layer[3] > 0) bg = over(layer, bg);
          return bg;
        };
        const lum = c => {
          const f = v => { v /= 255; return v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4; };
          return 0.2126 * f(c[0]) + 0.7152 * f(c[1]) + 0.0722 * f(c[2]);
        };
        const ratio = (a, b) => { const l1 = lum(a), l2 = lum(b); return (Math.max(l1, l2) + 0.05) / (Math.min(l1, l2) + 0.05); };
        const words = [...document.querySelectorAll(".hit-word")];
        let min = Infinity, minInfo = null, bad = [];
        for (const w of words) {
          const cs = getComputedStyle(w);
          const bg = effBg(w);
          const fgRaw = parse(cs.color);
          const fg = fgRaw[3] < 1 ? over(fgRaw, bg) : fgRaw;
          const r = ratio(fg, bg);
          if (r < min) { min = r; minInfo = { word: w.textContent, color: cs.color, bg: bg.map(v => Math.round(v)), r }; }
          if (r < 4.5) bad.push({ word: w.textContent, color: cs.color, bg: bg.map(v => Math.round(v)), r });
        }
        const visible = words.filter(w => { const r = w.getBoundingClientRect(); return r.width > 0 && r.height > 0; }).length;
        return { count: words.length, visible, min: +min.toFixed(2), minInfo, bad: bad.slice(0, 5), badCount: bad.length };
      })()`);
      check(`Verlauf ${theme}: alle ${contrast.count} .hit-word sichtbar (${contrast.visible})`, contrast.count > 0 && contrast.visible === contrast.count);
      check(`Verlauf ${theme}: Kontrast aller .hit-word ≥ 4,5:1`, contrast.badCount === 0,
        contrast.badCount === 0 ? `min ${contrast.min}:1 („${contrast.minInfo.word}“ ${contrast.minInfo.color} auf rgb(${contrast.minInfo.bg.join(",")}))` : `min ${contrast.min}:1, ${contrast.badCount} unter 4,5 z. B. ${JSON.stringify(contrast.bad)}`);

      await capture(`${theme}-verlauf`);

      // 3. Wortkorrektur-Dialog: Geometrie + .just-fixed-Flow (mit Mehrwort + Klammern)
      await clickText(".hit-word", "Kurzes");
      await waitFor(`!!document.querySelector("dialog.corr-dialog[open]")`, { desc: `Wortkorrektur-Dialog (${theme})` });
      await sleep(120);
      await capture(`${theme}-wortkorrektur`);
      const dlgGeo = await evaluate(`(() => {
        const d = document.querySelector("dialog.corr-dialog[open]");
        const r = d.getBoundingClientRect();
        const dlg = { left: r.left, top: r.top, right: r.right, bottom: r.bottom, width: r.width, height: r.height };
        const buttons = [...d.querySelectorAll(".dlg-f button")].map(b => {
          const q = b.getBoundingClientRect();
          return { text: b.textContent.trim(), left: q.left, top: q.top, right: q.right, bottom: q.bottom, width: q.width, height: q.height };
        });
        return { dlg, buttons, vw: innerWidth, vh: innerHeight };
      })()`);
      const required = ["Abbrechen", "Nur diesmal ändern", "Korrigieren und merken"];
      for (const label of required) {
        const b = dlgGeo.buttons.find(x => x.text === label);
        const inside = !!b && b.width > 0 && b.height > 0 && b.left >= dlgGeo.dlg.left - 0.5 && b.right <= dlgGeo.dlg.right + 0.5 && b.top >= dlgGeo.dlg.top - 0.5 && b.bottom <= dlgGeo.dlg.bottom + 0.5;
        check(`Wortkorrektur ${theme}: Button „${label}“ vollständig im Dialog`, inside,
          b ? `[${b.left.toFixed(1)},${b.top.toFixed(1)} – ${b.right.toFixed(1)},${b.bottom.toFixed(1)}] in Dialog [${dlgGeo.dlg.left.toFixed(1)},${dlgGeo.dlg.top.toFixed(1)} – ${dlgGeo.dlg.right.toFixed(1)},${dlgGeo.dlg.bottom.toFixed(1)}]` : "Button fehlt");
      }
      // Echte Eingabe: Fokus, alles markieren, neuen Mehrwort-Begriff mit Klammern tippen
      await clickSelector("dialog.corr-dialog[open] input.field");
      await evaluate(`(() => { const i = document.querySelector("dialog.corr-dialog[open] input.field"); i.focus(); i.select(); return true; })()`);
      await typeText("Kurzes (korrigiert)");
      const typedVal = await evaluate(`document.querySelector("dialog.corr-dialog[open] input.field")?.value`);
      check(`Wortkorrektur ${theme}: Eingabe übernommen`, typedVal === "Kurzes (korrigiert)", `"${typedVal}"`);
      await clickText("dialog.corr-dialog[open] .dlg-f button", "Korrigieren und merken");
      try {
        await waitFor(`document.querySelectorAll(".just-fixed").length > 0`, { timeout: 1500, desc: `.just-fixed nach Korrektur (${theme})` });
        const fixed = await evaluate(`(() => {
          const nodes = [...document.querySelectorAll(".just-fixed")];
          const item = nodes[0]?.closest(".h-item");
          return { texts: nodes.map(n => n.textContent), itemText: item?.querySelector(".h-text")?.textContent || "", dialogOpen: !!document.querySelector("dialog.corr-dialog[open]") };
        })()`);
        check(`Wortkorrektur ${theme}: .just-fixed hängt an korrigierten .hit-word-Buttons`, fixed.texts.includes("Kurzes") && fixed.texts.includes("korrigiert"), `just-fixed=[${fixed.texts.join(", ")}]`);
        check(`Wortkorrektur ${theme}: Text enthält „Kurzes (korrigiert)“`, fixed.itemText.includes("Kurzes (korrigiert)"), `"${fixed.itemText.slice(0, 70)}…"`);
        check(`Wortkorrektur ${theme}: Dialog geschlossen`, !fixed.dialogOpen);
      } catch (e) {
        const dbg = await evaluate(`(() => ({ dlg: !!document.querySelector("dialog.corr-dialog[open]"), hash: location.hash, toast: document.querySelector("#toast")?.textContent || "", item: document.querySelector(".h-item .h-text")?.textContent || "", fixed: document.querySelectorAll(".just-fixed").length }))()`).catch(() => null);
        fail(`Wortkorrektur ${theme}: .just-fixed-Flow`, e.message + " " + JSON.stringify(dbg));
      }
      await sleep(700); // .just-fixed-Animation abklingen lassen

      // Pegelstriche: die Grundfarbe eines Themes darf aktive und übersteuerte Striche nicht überdecken
      await navigate(`${base}/?mock=recording&theme=${theme}#/meetings`);
      try {
        await waitFor(`!!document.querySelector(".m-row")`, { desc: `laufendes Meeting in der Liste (${theme})` });
        await evaluate(`document.querySelector(".m-row").click()`);
        await waitFor(`!!document.querySelector(".meter-inline i.on")`, { timeout: 8000, desc: `aktiver Pegelstrich im laufenden Meeting (${theme})` });
        for (const cls of ["meter-inline", "lvl"]) {
          const c = await evaluate(`(() => {
            const n = document.createElement("div"); n.className = "${cls}";
            n.innerHTML = '<i></i><i class="on"></i><i class="hot"></i><b style="color:var(--ink-2)"></b><b style="color:var(--record)"></b>';
            document.body.append(n);
            const [off, on, hot, ink, record] = [...n.children].map((e, i) => getComputedStyle(e)[i < 3 ? "backgroundColor" : "color"]);
            n.remove();
            return { off, on, hot, ink, record };
          })()`);
          check(`Pegel ${theme}: .${cls} zeigt aktive und übersteuerte Striche`, c.on === c.ink && c.hot === c.record && c.off !== c.on, JSON.stringify(c));
        }
      } catch (e) { fail(`Pegel ${theme}`, e.message); }

      // 4. Live-Recording & Meeting-Status (nur Dark, wie gefordert; Light nimmt den Rest mit)
      if (theme === "dark") {
        await navigate(`${base}/?mock=recording&theme=dark`);
        try {
          const vb = await waitFor(`(() => {
            const n = document.querySelector("#sideState .voice-band");
            if (!n) return null;
            const r = n.getBoundingClientRect();
            if (!(r.width > 0 && r.height > 0)) return null;
            const cs = getComputedStyle(n);
            if (cs.display === "none" || cs.visibility === "hidden" || +cs.opacity === 0) return null;
            return { w: r.width, h: r.height, state: document.querySelector("#sideState strong")?.textContent || "" };
          })()`, { timeout: 5000, desc: "sichtbares .voice-band im Meeting-Status" });
          await sleep(250);
          const still = await evaluate(`(() => { const n = document.querySelector("#sideState .voice-band"); if (!n) return null; const r = n.getBoundingClientRect(); return r.width > 0 && r.height > 0; })()`);
          check("Recording dark: .voice-band sichtbar im Seitenleisten-Status", !!vb && still === true, `width=${vb.w.toFixed(1)} height=${vb.h.toFixed(1)}, Status="${vb.state.trim()}"`);
        } catch (e) {
          fail("Recording dark: .voice-band sichtbar im Seitenleisten-Status", e.message);
        }
      }

      // 5. Alle Hauptseiten & Dialoge (Dark & Light)
      await navigate(`${base}/?mock=default&theme=${theme}`);
      await waitFor(`document.querySelector("#view h1")?.textContent === "Verlauf" && document.querySelectorAll(".hit-word").length > 0`, { desc: `Verlauf lädt (${theme})` });
      await auditPage(`Hauptseiten ${theme} / Verlauf`);

      const pages = [
        ["meetings", "Meetings"],
        ["clips", "Videos"],
        ["woerter", "Wörter"],
      ];
      for (const [id, heading] of pages) {
        await clickSelector(`#nav a[data-id="${id}"]`);
        try {
          await waitFor(`location.hash === "#/${id}" && document.querySelector("#view h1")?.textContent === ${JSON.stringify(heading)}`, { desc: `${heading} öffnet (${theme})` });
          await sleep(220);
          if (id === "meetings") await waitFor(`document.querySelectorAll(".m-row").length > 0`);
          if (id === "clips") await waitFor(`document.querySelectorAll(".clip").length > 0`);
          if (id === "woerter") await waitFor(`document.querySelectorAll(".term-row, .g-row, .card").length > 0`);
          pass(`Hauptseiten ${theme}: ${heading} gerendert`);
        } catch (e) { fail(`Hauptseiten ${theme}: ${heading} gerendert`, e.message); }
        await auditPage(`Hauptseiten ${theme} / ${heading}`);
      }

      // Einstellungen mit allen fünf Reitern (wie Mac 5.11), Allgemein zuletzt für „Verwalten“ (Geräte-Sync)
      await clickSelector(`#navFoot a[data-id="einstellungen"]`);
      try {
        await waitFor(`location.hash.startsWith("#/einstellungen") && document.querySelectorAll(".set-tabs [role=tab]").length === 5`, { desc: `Einstellungen öffnen (${theme})` });
        pass(`Hauptseiten ${theme}: Einstellungen gerendert`);
      } catch (e) { fail(`Hauptseiten ${theme}: Einstellungen gerendert`, e.message); }
      const tabs = [
        ["diktieren", "Diktieren", "Tastenmodus"],
        ["aufnehmen", "Aufnehmen", "Aufnahmeanzeige"],
        ["agents", "KI-Agents", "Das dürfen sie lesen"],
        ["erweitert", "Erweitert", "Hilfe"],
        ["allgemein", "Allgemein", "Erscheinungsbild"],
      ];
      for (const [v, label, marker] of tabs) {
        try {
          await clickSelector(`.set-tabs [role=tab][data-v="${v}"]`);
          await waitFor(`document.querySelector('.set-tabs [role=tab][data-v="${v}"]')?.getAttribute("aria-selected") === "true" && document.querySelector("#view")?.textContent.includes(${JSON.stringify(marker)}) && document.querySelectorAll(".skel").length === 0`, { desc: `Reiter ${label} (${theme})` });
          pass(`Hauptseiten ${theme}: Einstellungen / ${label}`);
        } catch (e) { fail(`Hauptseiten ${theme}: Einstellungen / ${label}`, e.message); }
        await auditPage(`Hauptseiten ${theme} / Einstellungen/${v}`);
      }

      // Geräte-Sync: echten „Verwalten“-Button klicken, QR aufklappen, SVG-Größe prüfen
      try {
        await clickText("#view button", "Verwalten");
        await waitFor(`location.hash === "#/einstellungen/sync" && document.querySelector("#view h1")?.textContent === "Geräte-Sync"`, { desc: `Sync-Seite (${theme})` });
        await waitFor(`[...document.querySelectorAll("#view button")].some(b => b.textContent.trim() === "Gerät hinzufügen")`, { desc: `Sync geladen (${theme})` });
        await clickText("#view button", "Gerät hinzufügen");
        const qr = await waitFor(`(() => {
          const panel = document.querySelector("#addDevicePanel");
          const svg = panel?.querySelector(".qr svg");
          if (!panel?.classList.contains("open") || !svg) return null;
          const r = svg.getBoundingClientRect();
          return { w: r.width, h: r.height, rects: svg.querySelectorAll("path, rect").length };
        })()`, { desc: `QR-SVG (${theme})` });
        check(`Geräte-Sync ${theme}: QR aufgeklappt und SVG > 100×100 px`, qr.w > 100 && qr.h > 100 && qr.rects > 0, `${qr.w.toFixed(1)}×${qr.h.toFixed(1)} px, ${qr.rects} Pfade`);
      } catch (e) {
        const dbg = await evaluate(`(() => ({ hash: location.hash, h1: document.querySelector("#view h1")?.textContent || "", buttons: [...document.querySelectorAll("#view button")].map(b => b.textContent.trim()).slice(0, 12) }))()`).catch(() => null);
        fail(`Geräte-Sync ${theme}: QR aufgeklappt und SVG > 100×100 px`, e.message + " " + JSON.stringify(dbg));
      }
      await auditPage(`Hauptseiten ${theme} / Sync`);

      // Strg+K-Suche: öffnen, tippen, Treffer, Escape schließt
      try {
        await pressKey("k", { code: "KeyK", vk: 75, modifiers: 2 });
        await waitFor(`!!document.querySelector(".cmdk .cmdk-in") && document.activeElement === document.querySelector(".cmdk .cmdk-in")`, { desc: `Strg+K öffnet Suche (${theme})` });
        await typeText("Release");
        const hits = await waitFor(`(() => {
          const input = document.querySelector(".cmdk-in");
          const rows = [...document.querySelectorAll(".cmdk-row")];
          if (!input || input.value !== "Release" || rows.length === 0 || document.querySelector("#cg-pages")) return null;
          return { count: rows.length, texts: rows.slice(0, 3).map(r => r.textContent.trim().slice(0, 60)) };
        })()`, { desc: `Suchtreffer (${theme})` });
        check(`Suche ${theme}: Strg+K öffnet, tippen findet Treffer`, hits.count > 0, `${hits.count} Treffer, z. B. „${hits.texts[0]}“`);
        await pressKey("Escape", { code: "Escape", vk: 27 });
        await waitFor(`!document.querySelector(".cmdk")`, { desc: `Escape schließt Suche (${theme})` });
        pass(`Suche ${theme}: Escape schließt`);
      } catch (e) {
        fail(`Suche ${theme}`, e.message);
        await evaluate(`document.querySelector(".cmdk")?.remove()`).catch(() => {});
      }
      await auditPage(`Hauptseiten ${theme} / Suche`);
    }

    await inspectLayouts({ cdp, session: S, navigate, evaluate, waitFor, auditSurface, auditGlass, auditSignet, base });
    if (PROOF_OUT) await writeProofSheet(cdp, shots, PROOF_OUT);

    check("0 externe Netzwerkanfragen", !external.size, [...external].join(", "));
    // Konsolen-/Seitenfehler über den gesamten Lauf
    check("0 console.error / pageerror / log.error", errors.length === 0, errors.length ? errors.slice(0, 6).join(" | ") : "0 Fehler");
  } finally {
    try { await cdp?.send("Browser.close"); } catch {}
    try { cdp?.close(); } catch {}
    if (chrome?.proc && chrome.proc.exitCode == null) await Promise.race([
      new Promise(resolve => chrome.proc.once("exit", resolve)), sleep(1500),
    ]);
    try { if (chrome?.proc && chrome.proc.exitCode == null) chrome.proc.kill("SIGKILL"); } catch {}
    try { if (server?.proc && server.proc.exitCode == null) server.proc.kill(); } catch {}
    await sleep(100);
    try { rmSync(profile, { recursive: true, force: true, maxRetries: 3 }); } catch {}
  }
}

try {
  await main();
} catch (e) {
  const error = e?.stack || String(e);
  fail("E2E-Lauf abgebrochen", LINUX_BIN ? error.replace(/\b[a-f0-9]{64}\b/gi, "[geschützt]") : error);
} finally {
  const ms = Date.now() - started;
  const passed = checks.filter(c => c.ok).length;
  console.log(`\n${passed}/${checks.length} Checks bestanden, ${failed} rot, ${checks.length} gesamt in ${(ms / 1000).toFixed(2)} s`);
  process.exit(failed === 0 ? 0 : 1);
}
