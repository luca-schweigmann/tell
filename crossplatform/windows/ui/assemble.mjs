#!/usr/bin/env node
// Setzt die Oberfläche aus `ui/template.html` und den Modulen zusammen. Jede Zeile `/*__ui:<Pfad>__*/` im Template wird
// durch den Inhalt von `ui/<Pfad>` ersetzt (ohne dessen letzten Zeilenumbruch). Dieselbe Regel steht in `ui/assemble.rs`
// für `windows/build.rs` und `tell-desktop/build.rs` (Windows und Linux); `tests/ui_assemble.test.mjs` hält beide gleich.
//
//   import { assembleUi } from "./assemble.mjs";   const html = assembleUi();
//   node crossplatform/windows/ui/assemble.mjs > index.html

import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

export const UI_DIR = dirname(fileURLToPath(import.meta.url));
export const MARKER = /^\/\*__ui:([A-Za-z0-9_\-./]+)__\*\/\r?$/;

/** Pfade der Module in der Reihenfolge des Templates */
export function uiParts(dir = UI_DIR) {
  return readFileSync(join(dir, "template.html"), "utf8").split("\n").map(l => l.match(MARKER)?.[1]).filter(Boolean);
}

export function assembleUi(dir = UI_DIR) {
  return readFileSync(join(dir, "template.html"), "utf8").split("\n").map(line => {
    const part = line.match(MARKER)?.[1];
    if (!part) return line;
    if (part.split("/").includes("..")) throw new Error(`ui/template.html: ${part} liegt außerhalb von ui/`);
    return readFileSync(join(dir, part), "utf8").replace(/\r?\n$/, "");
  }).join("\n");
}

if (import.meta.url === pathToFileURL(process.argv[1] || "").href) process.stdout.write(assembleUi());
