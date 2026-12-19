#!/usr/bin/env node
// Echter Browser-E2E-Test für die Tell-Web-UI (Windows/Linux).
// Startet mock-preview.mjs + Headless-Chrome, steuert per nativem CDP-WebSocket (Node 22, keine npm-Pakete)
// die gerenderten Nutzerflows in Dark & Light Mode und prüft Geometrie, Kontrast und Funktion.
//
//   node crossplatform/scripts/e2e-ui.mjs
//
// Exit 0 = alle Checks grün, Exit 1 = mindestens ein Check rot.

import { spawn } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, existsSync, writeFileSync, mkdirSync, chmodSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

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
  const cols = 4, tileW = 560, tileH = Math.round(tileW * VIEWPORT.height / VIEWPORT.width);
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
  </style></head><body><div class="page"><h1>Tell · Windows/Linux UI · Hell + Dunkel</h1><div class="grid">${cells}</div></div></body></html>`;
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
    await sleep(250);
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

async function main() {
  const profile = mkdtempSync(join(tmpdir(), "tell-e2e-ui-"));
  let mock = null, chrome = null, cdp = null;
  const errors = [];
  try {
    mock = await launchMock();
    const base = `http://127.0.0.1:${mock.port}`;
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
      if (p.entry?.level === "error") errors.push(`log.error: ${p.entry.text || p.entry.url || ""}`);
    });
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
      await cdp.send("Page.navigate", { url }, S);
      await waitFor(`document.readyState === "complete" && !!document.querySelector("#view")`, { timeout: 10000, desc: url });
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

    const pressKey = async (key, { code = key, vk = 0, modifiers = 0 } = {}) => {
      await cdp.send("Input.dispatchKeyEvent", { type: "keyDown", key, code, windowsVirtualKeyCode: vk, nativeVirtualKeyCode: vk, modifiers }, S);
      await cdp.send("Input.dispatchKeyEvent", { type: "keyUp", key, code, windowsVirtualKeyCode: vk, nativeVirtualKeyCode: vk, modifiers }, S);
    };
    const typeText = async text => {
      await cdp.send("Input.insertText", { text }, S);
      await sleep(40);
    };

    const auditPage = async label => {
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

    const shots = new Map();
    const capture = async key => {
      if (!PROOF_OUT) return;
      await sleep(240);
      const r = await cdp.send("Page.captureScreenshot", { format: "png", fromSurface: true }, S);
      shots.set(key, r.data);
    };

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
      await navigate(`${base}/?mock=onboarding&engine=loading&theme=${theme}`);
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

      // Einstellungen mit allen drei Reitern
      await clickSelector(`#navFoot a[data-id="einstellungen"]`);
      try {
        await waitFor(`location.hash.startsWith("#/einstellungen") && document.querySelector("#view h1")?.textContent === "Einstellungen" && document.querySelectorAll(".seg.tabs button").length === 3`, { desc: `Einstellungen öffnen (${theme})` });
        pass(`Hauptseiten ${theme}: Einstellungen gerendert`);
      } catch (e) { fail(`Hauptseiten ${theme}: Einstellungen gerendert`, e.message); }
      const tabs = [
        ["allgemein", "Allgemein", "Nachbearbeitung"],
        ["pille", "Aufnahme-Pille", "Aufnahme-Pille"],
        ["datenschutz", "Datenschutz", "KI-Agents"],
      ];
      for (const [v, label, marker] of tabs) {
        try {
          await clickSelector(`.seg.tabs button[data-v="${v}"]`);
          await waitFor(`document.querySelector('.seg.tabs button[data-v="${v}"]')?.getAttribute("aria-selected") === "true" && document.querySelector("#view")?.textContent.includes(${JSON.stringify(marker)}) && document.querySelectorAll(".skel").length === 0`, { desc: `Reiter ${label} (${theme})` });
          pass(`Hauptseiten ${theme}: Einstellungen / ${label}`);
        } catch (e) { fail(`Hauptseiten ${theme}: Einstellungen / ${label}`, e.message); }
        await auditPage(`Hauptseiten ${theme} / Einstellungen/${v}`);
      }

      // Geräte-Sync: echten „Verwalten“-Button klicken, QR aufklappen, SVG-Größe prüfen
      try {
        await clickText("#view button", "Verwalten");
        await waitFor(`location.hash === "#/sync" && document.querySelector("#view h1")?.textContent === "Geräte-Sync"`, { desc: `Sync-Seite (${theme})` });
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
          if (!input || input.value !== "Release" || rows.length === 0) return null;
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

    if (PROOF_OUT) await writeProofSheet(cdp, shots, PROOF_OUT);

    // Konsolen-/Seitenfehler über den gesamten Lauf
    check("0 console.error / pageerror / log.error", errors.length === 0, errors.length ? errors.slice(0, 6).join(" | ") : "0 Fehler");
  } finally {
    try { cdp?.close(); } catch {}
    try { if (chrome?.proc && chrome.proc.exitCode == null) chrome.proc.kill("SIGKILL"); } catch {}
    try { if (mock?.proc && mock.proc.exitCode == null) mock.proc.kill("SIGKILL"); } catch {}
    await sleep(100);
    try { rmSync(profile, { recursive: true, force: true }); } catch {}
  }
}

try {
  await main();
} catch (e) {
  fail("E2E-Lauf abgebrochen", e?.stack || String(e));
} finally {
  const ms = Date.now() - started;
  const passed = checks.filter(c => c.ok).length;
  console.log(`\n${passed}/${checks.length} Checks bestanden, ${failed} rot, ${checks.length} gesamt in ${(ms / 1000).toFixed(2)} s`);
  process.exit(failed === 0 ? 0 : 1);
}
