// Zusammenbau der Oberfläche (`ui/assemble.mjs`) und Einstellungs-Register (`registerSetting` in `ui/shell.js`).
//   node --test crossplatform/windows/tests/ui_assemble.test.mjs
import { strict as assert } from "node:assert";
import { mkdtempSync, mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, relative } from "node:path";
import test from "node:test";
import vm from "node:vm";
import { assembleUi, uiParts, UI_DIR } from "../ui/assemble.mjs";

const TOOLS = new Set(["assemble.mjs", "mock-preview.mjs"]);
const sources = dir => readdirSync(dir, { withFileTypes: true }).flatMap(e =>
  e.isDirectory() ? sources(join(dir, e.name)) : /\.(js|css)$/.test(e.name) && !TOOLS.has(e.name) ? [relative(UI_DIR, join(dir, e.name)).replaceAll("\\", "/")] : []);

test("every module is in the template exactly once and nothing is left over", () => {
  const parts = uiParts();
  assert.deepEqual([...parts].sort(), sources(UI_DIR).sort());
  assert.equal(new Set(parts).size, parts.length);
  const html = assembleUi();
  assert.ok(html.startsWith("<!doctype html>") && html.endsWith("</html>\n"));
  assert.ok(!html.includes("/*__ui:"), "Platzhalter übrig");
  assert.equal(html.split("__TELL_TOKEN__").length, 2);
  assert.equal(html.split("<script>").length, 3, "Kopf-Skript und ein Hauptskript: Module teilen sich einen Gültigkeitsbereich");
  assert.equal(assembleUi(), html, "deterministisch");
});

test("marker rule: whole line, last newline dropped, CRLF tolerated, no way out of ui/", () => {
  const dir = mkdtempSync(join(tmpdir(), "tell-ui-"));
  try {
    mkdirSync(join(dir, "settings"));
    writeFileSync(join(dir, "a.js"), "one\ntwo\n");
    writeFileSync(join(dir, "settings", "b.css"), "x{}\r\n");
    writeFileSync(join(dir, "template.html"), "<p>\n/*__ui:a.js__*/\r\n  /*__ui:a.js__*/\n/*__ui:settings/b.css__*/\n</p>\n");
    assert.equal(assembleUi(dir), "<p>\none\ntwo\n  /*__ui:a.js__*/\nx{}\n</p>\n");
    writeFileSync(join(dir, "template.html"), "/*__ui:../secret.js__*/\n");
    assert.throws(() => assembleUi(dir), /außerhalb/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

const registry = () => {
  const shell = readFileSync(join(UI_DIR, "shell.js"), "utf8");
  const block = shell.slice(shell.indexOf("/* ---------- Einstellungs-Register"));
  const ctx = vm.createContext({});
  vm.runInContext(`${block}\nObject.assign(this, { registerSetting, getRegisteredSettings, searchSettings, settingsTab, SETTINGS_TABS });`, ctx);
  return ctx;
};
const plain = v => JSON.parse(JSON.stringify(v));

test("settings register: entries per tab, id is unique, anchor defaults to the tab, old tab names move to the Mac tabs", () => {
  const ctx = registry();
  ctx.registerSetting({ tab: "diktieren", id: "hotkey", title: "Taste", keywords: ["AltGr"] });
  ctx.registerSetting({ tab: "datenschutz", id: "webhooks", title: "Webhooks", anchor: "#/einstellungen/webhooks" });
  ctx.registerSetting({ tab: "diktieren", id: "hotkey", title: "Taste zum Diktieren" });
  ctx.registerSetting({ tab: "pille", id: "pill-style", title: "Stil" });
  ctx.registerSetting({ tab: "datenschutz", id: "sync", title: "Geräte-Sync" });
  ctx.registerSetting({ tab: "allgemein", title: "ohne id" });
  ctx.registerSetting();
  assert.deepEqual(plain(ctx.getRegisteredSettings()), [
    { tab: "diktieren", id: "hotkey", title: "Taste zum Diktieren", keywords: [], anchor: "#/einstellungen/diktieren" },
    { tab: "agents", id: "webhooks", title: "Webhooks", keywords: [], anchor: "#/einstellungen/webhooks" },
    { tab: "aufnehmen", id: "pill-style", title: "Stil", keywords: [], anchor: "#/einstellungen/aufnehmen" },
    { tab: "allgemein", id: "sync", title: "Geräte-Sync", keywords: [], anchor: "#/einstellungen/allgemein" },
  ]);
  assert.ok(Object.isFrozen(ctx.getRegisteredSettings()[0]));
  assert.deepEqual(plain(ctx.SETTINGS_TABS.map(t => t[1])), ["Allgemein", "Diktieren", "Aufnehmen", "KI-Agents", "Erweitert"]);
  // Pfade wie tell://einstellungen/<pfad> auf dem Mac
  for (const [path, tab] of [["general", "allgemein"], ["speech", "diktieren"], ["pille", "aufnehmen"], ["ki", "agents"], ["advanced", "erweitert"], ["Erweitert", "erweitert"], ["unbekannt", null]])
    assert.equal(ctx.settingsTab(path), tab, path);

  // Jeder der fünf Reiter bekommt Zeilen aus den Modulen; jeder Reiter-Name im Quelltext ist bekannt
  const html = assembleUi();
  const named = [...new Set([...html.matchAll(/registerSetting\(\{ tab: "([a-z]+)"/g)].map(m => m[1]))];
  assert.ok(named.every(t => ctx.settingsTab(t)), `unbekannter Reiter in ${named}`);
  assert.deepEqual([...new Set(named.map(t => ctx.settingsTab(t)))].sort(), ["agents", "allgemein", "aufnehmen", "diktieren", "erweitert"]);
});

test("settings search ranks like the Mac: exact title, then title prefix, then title words, then keywords only", () => {
  const ctx = registry();
  ctx.registerSetting({ tab: "diktieren", id: "mic", title: "Mikrofon", keywords: ["Eingabe", "Pegel"] });
  ctx.registerSetting({ tab: "diktieren", id: "avoid-bluetooth", title: "Bluetooth-Mikrofone meiden", keywords: ["Headset"] });
  ctx.registerSetting({ tab: "allgemein", id: "test", title: "Mikrofon testen" });
  ctx.registerSetting({ tab: "aufnehmen", id: "pill-style", title: "Stil", keywords: ["Pille"] });
  const ids = q => plain(ctx.searchSettings(q)).map(e => e.id);
  assert.deepEqual(ids("mikrofon"), ["mic", "test", "avoid-bluetooth"]);
  assert.deepEqual(ids("Diktieren Mikrofon"), ["mic", "avoid-bluetooth"]);
  assert.deepEqual(ids("headset"), ["avoid-bluetooth"]);
  assert.deepEqual(ids("pille"), ["pill-style"]);
  assert.deepEqual(ids("Ä"), []);
  assert.deepEqual(ids("   "), []);
});

test("sidebar hint under „Bereit“ follows the key mode like the Mac: auto tap or hold, toggle start/stop, hold talk", () => {
  const shell = readFileSync(join(UI_DIR, "shell.js"), "utf8");
  const block = shell.slice(shell.indexOf("const KEYNAMES"), shell.indexOf("const STYLES"));
  const ctx = vm.createContext({});
  vm.runInContext(`${block}\nObject.assign(this, { readyHint });`, ctx);
  assert.equal(typeof ctx.readyHint, "function", "readyHint fehlt in shell.js");
  assert.equal(ctx.readyHint("rightalt", "auto"), "AltGr tippen oder halten");
  assert.equal(ctx.readyHint("rightalt", "toggle"), "AltGr zum Starten/Stoppen");
  assert.equal(ctx.readyHint("rightalt", "hold"), "AltGr halten und sprechen");
  assert.equal(ctx.readyHint("ctrl+mouse4", "toggle"), "Strg + Maustaste 4 zum Starten/Stoppen");
  // Unbekannt oder noch nicht geladen: wie der Kern (`ActivationMode::parse`) Automatisch
  assert.equal(ctx.readyHint(undefined, undefined), "AltGr tippen oder halten");
  assert.equal(ctx.readyHint("f9", "kaputt"), "F9 tippen oder halten");
  // Die Seitenleiste nutzt die Kurzanleitung, nicht mehr fest „halten und sprechen“
  assert.match(shell, /t = "Bereit"; s = readyHint\(st\.hotkey, S\.config\?\.activationMode\)/);
});
