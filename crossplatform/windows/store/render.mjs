#!/usr/bin/env node
// npm i --no-save playwright-core && node store/render.mjs [Ausgabeordner]
// Fünf Store-Bilder in 2880 × 1620 und das Store-Logo in 1440 × 2160.
import { spawn } from "node:child_process";
import { mkdirSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { createRequire } from "node:module";

const here = dirname(fileURLToPath(import.meta.url));
const out = resolve(process.argv[2] || join(here, "out"));
const { chromium } = createRequire(pathToFileURL(process.env.PLAYWRIGHT_FROM || join(process.cwd(), "x.js")))("playwright-core");
const PORT = 4533;
const SHOTS = [
  ["2-verlauf", "/verlauf", "light", "Deine Diktate zum ", "Nachlesen."],
  ["3-meeting", "/meetings/m1", "dark", "Was habt ihr ", "vereinbart?"],
  ["4-woerter", "/woerter", "light", "Jannik schreibt sich ", "mit J."],
  ["5-einstellungen", "/einstellungen", "dark", "Du wählst die ", "Diktiertaste."],
];

mkdirSync(out, { recursive: true });
const server = spawn(process.execPath, [join(here, "../ui/mock-preview.mjs"), "--port", String(PORT)], { stdio: ["ignore", "pipe", "inherit"] });
let browser;
try {
  await new Promise((ok, fail) => { server.stdout.once("data", ok); server.once("exit", c => fail(new Error(`Mock-Server endet mit ${c}`))); });
  browser = await chromium.launch({ channel: process.platform === "win32" ? "msedge" : "chrome" });
  const base = { locale: "de-DE", timezoneId: "Europe/Berlin", reducedMotion: "reduce" };
  const page = await browser.newPage({ ...base, viewport: { width: 1440, height: 810 }, deviceScaleFactor: 2 });
  await page.goto(pathToFileURL(join(here, "hero.html")).href);
  await page.evaluate(async () => {
    await Promise.all([...document.images].filter(i => i.src).map(i => i.decode()));
    await document.fonts.ready;
    if (!document.fonts.check("680 126px Geist")) throw Error("Geist fehlt");
  });
  const save = async (target, name) => {
    await target.screenshot({ path: join(out, name + ".png") });
    console.log(name + ".png");
  };
  await save(page, "1-diktat");
  for (const [name, route, colorScheme, text, emphasis] of SHOTS) {
    // Die App unverändert aufnehmen. Die Bildzeile gehört nur zur Store-Vorlage.
    const app = await browser.newPage({ ...base, viewport: { width: 1000, height: 529 }, deviceScaleFactor: 2.32, colorScheme });
    await app.goto(`http://127.0.0.1:${PORT}/?mock=store&theme=${colorScheme}#${route}`);
    await app.waitForSelector(".nav a[aria-current=page]");
    await app.evaluate(async () => {
      await document.fonts.ready;
      if (![...document.fonts].some(f => f.family === "Geist" && f.status === "loaded")) throw Error("Geist fehlt in der App");
    });
    await app.waitForTimeout(1500); // Karten laden nach, der Mikrofonpegel braucht ein paar Takte
    const png = await app.screenshot();
    await app.close();
    await page.evaluate(async ([src, text, emphasis]) => {
      document.body.className = "screen";
      const em = document.createElement("em");
      em.textContent = emphasis;
      document.querySelector("h2").replaceChildren(text, em);
      const ui = document.querySelector("#ui");
      ui.src = src;
      await ui.decode();
    }, ["data:image/png;base64," + png.toString("base64"), text, emphasis]);
    await save(page, name);
  }
  const poster = await browser.newPage({ ...base, viewport: { width: 1440, height: 2160 } });
  await poster.goto(page.url());
  await poster.evaluate(async () => {
    document.body.className = "poster";
    await document.querySelector(".mark img").decode();
    await document.fonts.ready;
  });
  await save(poster, "poster-1440x2160");
} finally {
  await browser?.close();
  server.kill();
}
