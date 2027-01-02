#!/usr/bin/env node
// Dev/QA helper, not shipped in tell.exe.
// Serves the assembled UI (ui/template.html + modules, see ui/assemble.mjs) with a realistic in-memory mock of the Tell Windows REST API (0.3.0, Wave 1–3).
//
//   node crossplatform/windows/ui/mock-preview.mjs [--port 4517]
//
// Scenarios (open the page with ?mock=<name>, or GET /__mock?scenario=<name>):
//   default     everyday state: dense history with app icons, call detected, meetings with notes + Ergänzt,
//               video + photo clips (one shared), words, sync on, Clip-Worker configured
//   onboarding  fresh install: 4-step onboarding, empty Wörterbuch, sync off (add &obStep=3 to jump to „Fertig“)
//   recording   a meeting is running (live levels, live transcript, notes)
//   cliprec     a video clip is recording (live timer, mic level)
//   cliprescue  an interrupted recording that „default“ has as a finished video
//   noworker    like default, but no Clip-Worker configured yet (Link teilen opens the setup drawer)
//   syncoff     everything filled, Geräte-Sync off
//   empty       no data at all (empty states)
//   offline     every /api call fails with 503
//   update      an update is ready
//   store       friendly everyday content for the Microsoft Store images (store/render.mjs)
// Theme: ?theme=light|dark|system sets config.theme (default "system" follows prefers-color-scheme).

import { createServer } from "node:http";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { randomBytes } from "node:crypto";
import { assembleUi } from "./assemble.mjs";

const here = dirname(fileURLToPath(import.meta.url));
const portArg = process.argv.indexOf("--port");
const PORT = portArg > 0 ? Number(process.argv[portArg + 1]) : Number(process.env.PORT || 4517);
const TOKEN = randomBytes(12).toString("hex");

const MIN = 60_000, HOUR = 60 * MIN, DAY = 24 * HOUR;
const iso = ms => new Date(ms).toISOString();
const ago = ms => iso(Date.now() - ms);
const epochAgo = ms => (Date.now() - ms) / 1000; // Rust liefert Sekunden seit 1970 (f64)

const WORDS = ["anker", "birke", "kompass", "dunkel", "feder", "glanz", "hafen", "insel", "jaspis", "kiesel", "lavendel", "morgen"];

// 2 s H.264-Stub (320×200, Obsidian-Verlauf), damit <video> im Mock echt lädt
const STUB_MP4 = Buffer.from("AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAN2bW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAB9AAAQAAAQAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAqF0cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAABAAAAAAAAB9AAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAUAAAADIAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAfQAAAAAAABAAAAAAIZbWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAAAoAAAAUABVxAAAAAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRlb0hhbmRsZXIAAAABxG1pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAAAYRzdGJsAAAAvHN0c2QAAAAAAAAAAQAAAKxhdmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAUAAyABIAAAASAAAAAAAAAABFExhdmM2My4xLjEwMiBsaWJ4MjY0AAAAAAAAAAAAAAAAGP//AAAAMmF2Y0MBQsAV/+EAGWdCwBWmEQUG/lwEQAAAAwBAAAAFA8WLhGABAAZoyEIDksgAAAAQcGFzcAAAAAEAAAABAAAAFGJ0cnQAAAAAAAAdjAAAAAAAAAAYc3R0cwAAAAAAAAABAAAAFAAABAAAAAAUc3RzcwAAAAAAAAABAAAAAQAAABxzdHNjAAAAAAAAAAEAAAABAAAAFAAAAAEAAABkc3RzegAAAAAAAAAAAAAAFAAAA4kAAAALAAAACwAAABEAAAAQAAAAHQAAAEMAAAA/AAAATAAAAC4AAABBAAAASgAAAEoAAABAAAAATAAAAE8AAABEAAAARgAAADkAAAAXAAAAFHN0Y28AAAAAAAAAAQAAA6YAAABhdWR0YQAAAFltZXRhAAAAAAAAACFoZGxyAAAAAAAAAABtZGlyYXBwbAAAAAAAAAAAAAAAACxpbHN0AAAAJKl0b28AAAAcZGF0YQAAAAEAAAAATGF2ZjYzLjEuMTAyAAAACGZyZWUAAAdrbWRhdAAAAnMGBf//b9xF6b3m2Ui3lizYINkj7u94MjY0IC0gY29yZSAxNjUgcjMyMjIgYjM1NjA1YSAtIEguMjY0L01QRUctNCBBVkMgY29kZWMgLSBDb3B5bGVmdCAyMDAzLTIwMjUgLSBodHRwOi8vd3d3LnZpZGVvbGFuLm9yZy94MjY0Lmh0bWwgLSBvcHRpb25zOiBjYWJhYz0wIHJlZj0xNiBkZWJsb2NrPTE6MDowIGFuYWx5c2U9MHgxOjB4MTMxIG1lPXVtaCBzdWJtZT0xMCBwc3k9MSBwc3lfcmQ9MS4wMDowLjAwIG1peGVkX3JlZj0xIG1lX3JhbmdlPTI0IGNocm9tYV9tZT0xIHRyZWxsaXM9MiA4eDhkY3Q9MCBjcW09MCBkZWFkem9uZT0yMSwxMSBmYXN0X3Bza2lwPTEgY2hyb21hX3FwX29mZnNldD0tMiB0aHJlYWRzPTYgbG9va2FoZWFkX3RocmVhZHM9MSBzbGljZWRfdGhyZWFkcz0wIG5yPTAgZGVjaW1hdGU9MSBpbnRlcmxhY2VkPTAgYmx1cmF5X2NvbXBhdD0wIGNvbnN0cmFpbmVkX2ludHJhPTAgYmZyYW1lcz0wIHdlaWdodHA9MCBrZXlpbnQ9MjUwIGtleWludF9taW49MTAgc2NlbmVjdXQ9NDAgaW50cmFfcmVmcmVzaD0wIHJjX2xvb2thaGVhZD02MCByYz1jcmYgbWJ0cmVlPTEgY3JmPTQwLjAgcWNvbXA9MC42MCBxcG1pbj0wIHFwbWF4PTY5IHFwc3RlcD00IGlwX3JhdGlvPTEuNDAgYXE9MToxLjAwAIAAAAEOZYiCBHiMUAAQSdX3z2t71ferlvulferiVfer1d33q+ub3pVXXXXXWq61XXTSrq66661XTqutV1quuuoxV1quumLVXXWq666euutV11quubV65tXrp661XWq5tb1za1XXXWq61XT1qubV6666661XXXWq666jFXWqerrVMXXWq61XXXNrVdddarrm1elrVam711qutV1GKutV1Kq6661XT1SrpC6666661XNrVdarrrVdc2r111quutV1quuuuuuuuutV10yKupa6661XWq5tarU2tV11quubV666aVXXWq6666mVdT111qutTavXWq6eutV1quplXXVqpa6661XT1qubV6666661XNrVddeAAAAAB0GaHB/AILAAAAAHQZoqAjwCCwAAAA1BmjsH8By4HzCZ5VGwAAAADEGaSQH8BonuE64IYAAAABlBmllBvAaF/gfMJScfgEI4i/AfnEfgfMfAAAAAP0GaaYH8HR4RhM/R+FD+fhI/R+ET9H4TP0fhjAIRxH4D84j8D5rA+Y3AMBkGd/A+f43AMBhPAfmq6Pyn1iOKgAAAADtBmnnAjwUYBAcJiJc/CR+hHCJ+XAfnEXGn5cAwGj8Yfm+FPoV4jVYDU4jjq4U+j+fhE/FYHzFCfr64SgAAAEhBmoiAL8ICZHifE+JpYnjzzvP56VH48R5/wCA4RP0I5D93+A/OIuIP0fmP+Bwwp8KfdfgPziOP+FBPCny4HDHn5uKuuL+IrjIAAAAqQZqYkCfHieQTLHn5D8Jn5TusR+B8wkfhX4U/PSxHCZ+Ds+qvhk/CZ7UZAAAAPUGaqKB/GibdCdwkI8R2flrz2ok/E4CI0I4g/FfCnwp9COEvo/n4R+uB874R+z6hH5MD5hC+/mPKos/OfjYAAABGQZq4sG8YJ8TPieET+fhI/Z+FT85+OPwseNhM/R+Q/R9Rp+j8p/wHpjT9H5sB+cRxR+j+f75sBIYs/QjhM/WB80fz8h9RsAAAAEZBmsjAbwpgFpwme8RfgPziLhA/nlr8Rwke/4JRE+I8/WBsx5+hHn6P+B8x5+hH4D4wkfr5MBGYQ+/jz9cD9iOEj/9H5D8dAAAAPEGa2NAjwnfZf/6PSjhF4i5T+Iljz8Ex/PwsfhQ+s/Cx6U2B8xZ/Pqj8nATmIljT/gfN4HzBJgKDLgfMdAAAAEhBmujgK8l8eJp1X4BgOIWEREvXQjhL4U+FPlwH5xHHfKfz6xHG/JwPln/A+ZjxM30I6+1/r+c/L9CPEcWfm+3/CPwp910fUfAAAABLQZr48H8mB8////xAmd4nxPeAjN/Ie5z+I8Rz/FH8/n8/n5vixHiPEefm+SuIEeI8RzfLXH/NXHfJgfMQfiPjT8/xx+YRLCvwp8IQAAAAQEGbADehKrwEZ64T+hEbEn5D8vwgfk+z8afk+hHZ6UWI8R38x9RYjsv/898ZXKfij83x5+X4QP3gfMJH6PcK/CUAAABCQZsQN/AQX//v7///eLEzvE/857lPzCPEf8In6Ff8Jn/6PShL8Vwn+K4iuLwPWEREuI8//CQjz/8JiP+FPhT8+oTgAAAANUGbIBPhfAyYJD8x7UIn1Ifj8A4HEcJ/iPEeI5q4g/nvP/2I8R4jjj3/CnwofhT4U+EjyvEeAAAAE0GbMD+FjyqCo+oRvlPqCyuAg4A=", "base64");

function qrSvg(seed) {
  // Deterministic QR-like pattern for preview only. The real backend renders a real QR code.
  const n = 29, cells = [];
  let x = seed >>> 0 || 7;
  const rnd = () => (x = (x * 1103515245 + 12345) >>> 0) / 2 ** 32;
  const finder = (cx, cy, r, c) => (r >= cy && r < cy + 7 && c >= cx && c < cx + 7);
  for (let r = 0; r < n; r++) for (let c = 0; c < n; c++) {
    let on;
    const f = [[0, 0], [n - 7, 0], [0, n - 7]].find(([fx, fy]) => finder(fx, fy, r, c));
    if (f) { const dr = r - f[1], dc = c - f[0]; on = dr === 0 || dr === 6 || dc === 0 || dc === 6 || (dr >= 2 && dr <= 4 && dc >= 2 && dc <= 4); }
    else if ([[0, 0], [n - 7, 0], [0, n - 7]].some(([fx, fy]) => r >= fy - 1 && r <= fy + 7 && c >= fx - 1 && c <= fx + 7)) on = false;
    else if (r === 6) on = c % 2 === 0; else if (c === 6) on = r % 2 === 0;
    else on = rnd() > 0.52;
    if (on) cells.push(`M${c} ${r}h1v1h-1z`);
  }
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${n} ${n}" shape-rendering="crispEdges"><rect width="${n}" height="${n}" fill="#fff"/><path fill="#000" d="${cells.join("")}"/></svg>`;
}

function clipImage(c) {
  // Fake screenshot (window chrome + text lines + accent panel) as SVG. Videos zeigen den Obsidian-Studio-Look.
  const hue = c.hue;
  const studio = c.kind === "video" && c.studioStyle === "obsidian";
  const lines = Array.from({ length: 7 }, (_, i) => `<rect x="${(studio ? 110 : 60) + (i % 3) * 8}" y="${(studio ? 120 : 92) + i * 24}" width="${220 + ((i * 97) % 200)}" height="9" rx="4.5" fill="#3a3d48"/>`).join("");
  const win = studio
    ? `<rect width="800" height="500" fill="url(#g)"/><rect x="70" y="56" width="660" height="388" rx="14" fill="#1f222b" stroke="#ffffff" stroke-opacity=".12"/><rect x="70" y="56" width="660" height="34" rx="14" fill="#2a2d37"/>`
    : `<rect width="800" height="500" fill="#14161c"/><rect x="24" y="24" width="752" height="452" rx="12" fill="#1f222b"/><rect x="24" y="24" width="752" height="40" rx="12" fill="#2a2d37"/>`;
  const panel = `<rect x="${studio ? 470 : 520}" y="${studio ? 118 : 96}" width="${studio ? 220 : 220}" height="140" rx="10" fill="hsl(${hue} 38% 44%)" opacity=".85"/><rect x="${studio ? 470 : 520}" y="${studio ? 272 : 252}" width="220" height="70" rx="10" fill="#2a2d37"/>`;
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 800 500"><defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#20232c"/><stop offset="1" stop-color="#0b0c10"/></linearGradient></defs>${win}${lines}${panel}</svg>`;
}

// Kleine App-Icons (Stand-ins für die echten, gecachten EXE-Icons)
const APP_ICONS = {
  mail: ["#D9480F", "#F2711C", '<rect x="7" y="10" width="18" height="13" rx="2.6" fill="#fff"/><path d="M8.6 12.4L16 18l7.4-5.6" stroke="#D9480F" stroke-width="1.8" fill="none" stroke-linecap="round" stroke-linejoin="round"/>'],
  chat: ["#2B8A3E", "#40A857", '<path d="M10 8.5h12a3.5 3.5 0 0 1 3.5 3.5v5a3.5 3.5 0 0 1-3.5 3.5h-5.6L12 24.5v-4h-2A3.5 3.5 0 0 1 6.5 17v-5A3.5 3.5 0 0 1 10 8.5z" fill="#fff"/>'],
  web: ["#364FC7", "#5C7CFA", '<g stroke="#fff" stroke-width="1.8" fill="none"><circle cx="16" cy="16" r="8.6"/><ellipse cx="16" cy="16" rx="3.8" ry="8.6"/><path d="M7.4 16h17.2"/></g>'],
  doc: ["#495057", "#6C757D", '<rect x="9" y="7" width="14" height="18" rx="2.4" fill="#fff"/><path d="M12.4 12.5h7.2M12.4 16h7.2M12.4 19.5h4.4" stroke="#495057" stroke-width="1.7" stroke-linecap="round"/>'],
  note: ["#E67700", "#FAB005", '<path d="M8 9.5A2.5 2.5 0 0 1 10.500 7h11A2.500 2.500 0 0 1 24 9.500V18l-6.500 7h-7A2.500 2.500 0 0 1 8 22.500z" fill="#fff"/><path d="M17.500 25v-4.500a2.500 2.500 0 0 1 2.500-2.500h4z" fill="#FFE3A3"/>'],
  outlook: ["#0F6CBD", "#28A8EA", '<rect x="7" y="9" width="11" height="14" rx="2" fill="#fff" opacity=".95"/><circle cx="12.5" cy="16" r="3" fill="none" stroke="#0F6CBD" stroke-width="2"/><path d="M19 11h8v10h-8" fill="#fff" opacity=".55"/>'],
  slack: ["#3F0F3F", "#611F69", '<g stroke-width="3.2" stroke-linecap="round"><path d="M13 9v7" stroke="#36C5F0"/><path d="M23 13h-7" stroke="#2EB67D"/><path d="M19 23v-7" stroke="#ECB22E"/><path d="M9 19h7" stroke="#E01E5A"/></g>'],
  chrome: ["#FFFFFF", "#F1F3F4", '<circle cx="16" cy="16" r="10" fill="#DB4437"/><path d="M16 16 L7.4 21 A10 10 0 0 0 16 26z" fill="#0F9D58"/><path d="M16 16 L16 26 A10 10 0 0 0 24.6 11z" fill="#F4B400"/><circle cx="16" cy="16" r="4.6" fill="#fff"/><circle cx="16" cy="16" r="3.4" fill="#4285F4"/>'],
  code: ["#0065A9", "#1F9CF0", '<path d="M21 7l-9 9 9 9V7z" fill="#fff" opacity=".9"/><path d="M12 12l-4 4 4 4" stroke="#fff" stroke-width="2.4" fill="none" stroke-linecap="round"/>'],
  teams: ["#4B53BC", "#7B83EB", '<rect x="7" y="10" width="12" height="12" rx="2" fill="#fff"/><path d="M10 13h6M13 13v6" stroke="#4B53BC" stroke-width="2"/><circle cx="23" cy="12" r="3" fill="#fff" opacity=".8"/>'],
  word: ["#185ABD", "#2B7CD3", '<rect x="9" y="8" width="14" height="16" rx="2" fill="#fff" opacity=".95"/><path d="M12 13l1.5 6 2.5-5 2.5 5 1.5-6" stroke="#185ABD" stroke-width="1.6" fill="none" stroke-linejoin="round"/>'],
  notion: ["#FFFFFF", "#F4F4F4", '<rect x="8" y="7" width="16" height="18" rx="2.5" fill="#fff" stroke="#111" stroke-width="1.8"/><path d="M12.5 21V11l7 10V11" stroke="#111" stroke-width="1.8" fill="none"/>'],
  zoom: ["#0B5CFF", "#2D8CFF", '<rect x="7" y="11" width="13" height="10" rx="2.5" fill="#fff"/><path d="M20 14.5l5-3v9l-5-3z" fill="#fff"/>'],
};
function appIconSvg(key) {
  const a = APP_ICONS[key]; if (!a) return null;
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32"><defs><linearGradient id="b" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="${a[1]}"/><stop offset="1" stop-color="${a[0]}"/></linearGradient></defs><rect x="1" y="1" width="30" height="30" rx="7" fill="url(#b)"/><rect x="1.25" y="1.25" width="29.5" height="29.5" rx="6.75" fill="none" stroke="#000" stroke-opacity=".08" stroke-width=".5"/>${a[2]}</svg>`;
}

const M1_SEGMENTS = [
  { ts: 4, speaker: "you", text: "Okay, dann fangen wir an. Wo stehen wir beim Windows-Release?" },
  { ts: 11, speaker: "them", text: "Der Build ist grün, der Installer läuft ohne Adminrechte. Die portable Fassung fehlt noch im Test." },
  { ts: 20, speaker: "them", text: "Wenn der Test heute durchgeht, können wir Freitag veröffentlichen." },
  { ts: 26, speaker: "you", text: "Die teste ich heute Nachmittag auf dem gesperrten Laptop, das ist der echte Fall." },
  { ts: 41, speaker: "them", text: "Gut. Und die Doku? Die müsste bis Donnerstag stehen." },
  { ts: 50, speaker: "you", text: "Übernimmt Lina, sie hat die Mac-Doku auch geschrieben." },
  { ts: 58, speaker: "them", text: "Dann halten wir fest: Release am Freitag, Lina schickt die Doku am Donnerstag." },
  { ts: 72, speaker: "them", text: "Bleibt der Preis für das Team-Paket. Da sind wir uns noch nicht einig." },
  { ts: 84, speaker: "you", text: "Lass uns dafür nächste Woche einen eigenen Termin machen." },
  { ts: 95, speaker: "them", text: "Ich schicke dir bis Montag zwei Varianten." },
];
const ev = i => ({ segment_index: i, ts_sec: M1_SEGMENTS[i].ts, speaker: M1_SEGMENTS[i].speaker === "you" ? "Du" : "Gegenüber", quote: M1_SEGMENTS[i].text });
// Wie Rust (serde ohne rename_all): snake_case
function m1Synthesis() {
  return {
    source: "local",
    title_suggestion: "Wochenplanung Produkt",
    enriched_notes: [
      { note_id: "n1", note_text: "Windows-Release Freitag?", anchor_sec: 8, additions: [
        { kind: "decision", text: "Release am Freitag, wenn der Test der portablen Fassung heute durchgeht.", evidence: [ev(2), ev(6)] },
        { kind: "detail", text: "Der Installer läuft ohne Adminrechte.", evidence: [ev(1)] }] },
      { note_id: "n2", note_text: "Portable heute selbst testen", anchor_sec: 27, additions: [
        { kind: "detail", text: "Test auf dem gesperrten Laptop, weil das der echte Fall ist.", evidence: [ev(3)] }] },
      { note_id: "n3", note_text: "Doku → Lina", anchor_sec: 49, additions: [
        { kind: "detail", text: "Lina schreibt die Doku bis Donnerstag, wie schon für den Mac.", evidence: [ev(4), ev(5)] }] },
      { note_id: "n4", note_text: "Preis Team-Paket offen", anchor_sec: 73, additions: [
        { kind: "detail", text: "Eigener Termin dafür nächste Woche.", evidence: [ev(8)] }] },
    ],
    todos: [
      { text: "Portable Fassung auf dem gesperrten Laptop testen", owner: "Du", evidence: ev(3), done: true },
      { text: "Doku bis Donnerstag schicken", owner: "Lina", evidence: ev(6), done: false },
      { text: "Zwei Preisvarianten bis Montag", owner: "Gegenüber", evidence: ev(9), done: false },
    ],
    missed_points: [{ heading: "Build-Status", excerpt: "Der Build ist grün.", evidence: ev(1) }],
    omitted_unverified_count: 2,
  };
}

function history(now) {
  const H = (min, app, text, dur, raw = "") => ({ id: "rec-" + Math.round(now / 1000 - min * 60), timestamp: Math.round(now - min * MIN), app: app ? app[0] : null, iconKey: app ? app[1] : null, appExe: app ? app[2] : null, text, rawText: raw, durationSec: dur, status: "done", state: "delivered" });
  const OUT = ["Outlook", "outlook", "outlook.exe"], SLACK = ["Slack", "slack", "slack.exe"], CHROME = ["Google Chrome", "chrome", "chrome.exe"], CODE = ["Visual Studio Code", "code", "Code.exe"], TEAMS = ["Microsoft Teams", "teams", "ms-teams.exe"], WORD = ["Word", "word", "WINWORD.EXE"], NOTION = ["Notion", "notion", "Notion.exe"];
  return [
    H(4, SLACK, "Kurzes Update zum Release: Der Windows-Build ist durch, ich teste heute Nachmittag noch die portable Fassung.", 9.4, "kurzes update zum release der windows build ist durch ich teste heute nachmittag noch die portable fassung"),
    H(19, CODE, "Bitte die Fehlermeldung beim Export prüfen, sie tritt nur mit Umlauten im Dateinamen auf.", 5.2),
    H(38, OUT, "Hallo Frau Müller, danke für die schnelle Rückmeldung. Passt Donnerstag um 14 Uhr für einen kurzen Call?", 6.1, "hallo frau müller danke für die schnelle rückmeldung passt donnerstag um vierzehn uhr für einen kurzen call"),
    H(64, CHROME, "Bitte die Größenangaben in der Übersicht prüfen, bei Schuhen fehlen die Halbgrößen.", 4.8),
    H(92, TEAMS, "Bin in fünf Minuten da.", 1.6),
    H(130, NOTION, "Notiz für morgen: Rechnung schicken, Angebot für den Workshop nachfassen und das Onboarding-Video schneiden.", 8.2),
    H(170, null, "Der Text kam ohne Ziel-App an, er liegt hier sicher.", 3.1),
    H(205, WORD, "Im zweiten Abschnitt fehlt noch die Quelle für die Zahlen aus dem letzten Quartal.", 4.4),
    H(240, SLACK, "Passt, ich übernehme die Doku für den Mac und ziehe danach die Windows-Screens nach.", 5.6),
    H(26 * 60, OUT, "Können wir die Synchronisierung so bauen, dass der Mac und das iPhone auch ohne Server im selben WLAN abgleichen? Das wäre für unterwegs deutlich robuster, und das Relay bleibt nur der Rückfall.", 14.9),
    H(29 * 60, CHROME, "Grüße aus Köln, bis nächste Woche!", 2.3),
    H(30 * 60, CODE, "Die Funktion sollte die Notizen entprellt speichern, sonst schreiben wir bei jedem Tastendruck.", 6.7),
    H(3 * 24 * 60, TEAMS, "Die Übergabe an das Team klappt, sobald die Doku für den Release steht. Ich schreibe sie heute Abend fertig.", 7.7),
  ];
}

function baseState() {
  const now = Date.now();
  return {
    offline: false,
    profiles: [],
    clipSettings: { excluded: [], videoKey: "", videoMode: "screen", deliverToAgent: true, t3Thread: "" },
    status: { ok: true, version: "0.3.0", platform: "windows", mode: "installed", engineReady: true, engineName: "Parakeet", recording: false, busy: false, pending: 0, hotkey: "rightalt", mic: "mic-usb", autostart: true, syncEnabled: true, meetingActive: false, update: { state: "uptodate", version: "0.3.0" } },
    config: { meetingPrivacy: "standard", hotkey: "rightalt", languages: "auto", mic: "mic-usb", avoidBluetooth: true, style: "auto", preRollMs: 300, autostart: true, onboardingDone: true, hudAnchor: "topCenter", pillStyle: "compact", theme: "system" },
    mics: [
      { id: "mic-usb", name: "Shure MV7 (USB)", bluetooth: false, isDefault: false },
      { id: "mic-int", name: "Mikrofonarray (Realtek Audio)", bluetooth: false, isDefault: true },
      { id: "mic-bt", name: "Sony WH-1000XM5", bluetooth: true, isDefault: false },
    ],
    history: history(now),
    detectedCall: { appName: "Zoom", windowTitle: "Zoom-Meeting", provider: "zoom", iconKey: "zoom" },
    meetings: [
      { id: "m1", title: "Wochenplanung Produkt", startedAt: epochAgo(DAY + 3 * HOUR), durationSec: 2460, privacy: "standard", segmentCount: M1_SEGMENTS.length, summary: "", finished: true },
      { id: "m2", title: "Kundencall Sportverein", startedAt: epochAgo(2 * DAY + 5 * HOUR), durationSec: 1320, privacy: "local", segmentCount: 3, summary: "", finished: true },
      { id: "m3", title: "", startedAt: epochAgo(5 * DAY), durationSec: 540, privacy: "standard", segmentCount: 1, summary: "", finished: true },
    ],
    meetingDetail: {
      m1: {
        segments: M1_SEGMENTS,
        markers: [],
        notes: [{ id: "n1", text: "Windows-Release Freitag?", anchor_sec: 8 }, { id: "n2", text: "Portable heute selbst testen", anchor_sec: 27 }, { id: "n3", text: "Doku → Lina", anchor_sec: 49 }, { id: "n4", text: "Preis Team-Paket offen", anchor_sec: 73 }],
        synthesis: m1Synthesis(),
      },
      m2: {
        segments: [
          { ts: 3, speaker: "them", text: "Hallo, schön, dass es geklappt hat. Wir wollen die Trainingspläne digital verteilen." },
          { ts: 14, speaker: "you", text: "Gerne. Wie viele Mannschaften sind das insgesamt?" },
          { ts: 20, speaker: "them", text: "Zwölf, dazu die Jugendabteilung." },
        ],
        markers: [], notes: [{ id: "k1", text: "12 Mannschaften + Jugend", anchor_sec: 21 }], synthesis: null,
      },
      m3: { segments: [{ ts: 2, speaker: "you", text: "Kurzer Test, ob der Systemton mitkommt." }], markers: [], notes: [], synthesis: null },
    },
    active: null,
    clips: [
      { id: "c1", kind: "video", timestamp: epochAgo(25 * MIN), title: "Header-Abstand auf Windows", windowTitle: "Tell", note: "Abstand im Header ist auf Windows größer als auf dem Mac.", durationSec: 42, studioStyle: "obsidian", privacy: "standard", shareUrl: null, transcript: "Hier siehst du den Header. Auf Windows ist der Abstand über dem Titel ungefähr doppelt so groß wie auf dem Mac. Das liegt am Fensterrahmen.", hue: 12 },
      { id: "c2", kind: "video", timestamp: epochAgo(3 * HOUR), title: "Export mit Umlauten", windowTitle: "Explorer", note: "", durationSec: 133, studioStyle: "obsidian", privacy: "standard", shareUrl: "https://clips.example.com/v/k3P9xq", transcript: "Ich exportiere jetzt die Datei Übersicht März, und genau hier kommt die Fehlermeldung.", hue: 210 },
      { id: "c3", kind: "shot", timestamp: epochAgo(DAY + HOUR), title: "Kalender-Ansicht", windowTitle: "Kalender", note: "Monatsansicht schneidet lange Termine ab.", durationSec: null, studioStyle: "original", privacy: "local", shareUrl: null, transcript: "", hue: 150 },
      { id: "c4", kind: "video", timestamp: epochAgo(2 * DAY), title: "Onboarding-Durchlauf", windowTitle: "Tell", note: "", durationSec: 318, studioStyle: "original", privacy: "confidential", shareUrl: null, transcript: "", hue: 32 },
    ],
    recoverable: [],
    recording: null,
    shares: {},
    worker: { configured: true, host: "clips.example.com" },
    mcp: { dictationsShared: false, meetings: "selected", clips: "off", words: "on", locked: false, sharedClipCount: 0, meetingImport: false, sharedMeetings: ["m1"], sharedClips: [], mcpCommand: '"C:\\Program Files\\Tell\\tell.exe" mcp' },
    glossary: [
      { term: "GraphQL", aliases: ["graph ql", "graf kuel"] },
      { term: "Velopack", aliases: ["velo pack"] },
      { term: "Parakeet", aliases: [] },
      { term: "Müller-Lüdenscheidt", aliases: ["müller lüdenscheid"] },
    ],
    snippets: [
      { trigger: "meine Adresse", text: "Musterstraße 12, 50667 Köln" },
      { trigger: "Kalender-Link", text: "https://cal.example.com/30min" },
      { trigger: "Signatur", text: "Viele Grüße\nDein Team" },
    ],
    sync: { ok: true, enabled: true, phase: "idle", relayUrl: "https://relay.usetell.app", lastSync: ago(2 * MIN), lastSummary: "5 Wörter, 3 Snippets, 2 Meetings", hasRecoveryKey: true },
    feedback: [],
    glossaryPosts: [],
    hudPreviews: 0,
    rescue: null,
    inserts: 0,
    configPosts: [],
  };
}

let S = baseState();
let onboardingEngineTimer = null;
const SYNC_OFF = () => ({ ok: true, enabled: false, phase: "off", relayUrl: "https://relay.usetell.app", lastSync: null, lastSummary: null, hasRecoveryKey: false });
function scenario(name) {
  clearTimeout(onboardingEngineTimer);
  S = baseState();
  if (name === "onboarding") { S.config.onboardingDone = false; S.status.engineReady = false; onboardingEngineTimer = setTimeout(() => (S.status.engineReady = true), 6000); S.sync = SYNC_OFF(); S.status.syncEnabled = false; S.glossary = []; S.detectedCall = null; }
  if (name === "linux" || name === "linux-fresh") {
    Object.assign(S.status, { platform: "linux", daemon: true, hotkey_ok: true, engineName: null, syncEnabled: false, autostart: false, capabilities: { platform: "linux", clips: true } });
    S.clips = S.clips.map(c => ({ ...c, studioStyle: "original" }));
    S.recoverable = [{ id: "r1", title: "Video", timestamp: epochAgo(HOUR), audioSec: 42 }];
    S.mcp = { dictationsShared: false, meetings: "off", clips: "off", words: "on", locked: false, sharedClipCount: 0, meetingImport: false, sharedMeetings: [], mcpCommand: "tell mcp" };
    S.config.mic = ""; S.config.autostart = false; S.mics = []; S.sync = SYNC_OFF();
    if (name === "linux-fresh") {
      Object.assign(S.status, { daemon: false, engineReady: false });
      S.history = []; S.glossary = []; S.snippets = [];
    }
  }
  if (name.startsWith("privacy-")) {
    S.clips[0].privacy = S.meetings[0].privacy = name.slice("privacy-".length);
  }
  if (name === "nomic") { S.mics = []; S.config.mic = null; S.config.onboardingDone = false; }
  if (name === "recording") {
    S.detectedCall = null;
    startMeeting({ privacy: "standard", title: "Abstimmung Release 0.3.0" }); S.active.startedAt = epochAgo(4 * MIN + 12_000);
    S.active.notes = [{ id: "l1", text: "Autostart pro Benutzer, ohne Admin", anchor_sec: 31 }, { id: "l2", text: "Release-Notes bis morgen", anchor_sec: 118 }];
    S.status.pending = 1; S.history.unshift({ id: "rec-pending", timestamp: Date.now() - MIN, text: "", rawText: "", durationSec: 12, status: "pending", app: "Slack", iconKey: "slack" });
  }
  if (name === "cliprec") S.recording = { id: "c" + Date.now().toString(36), startedAt: Date.now() - 37_000, mode: "screen", mic: true, camera: false, privacy: "standard", studioStyle: "obsidian" };
  if (name === "cliprescue") { const c = S.clips.shift(); S.recoverable = [{ id: c.id, title: c.title, timestamp: c.timestamp, audioSec: c.durationSec }]; }
  if (name === "noworker") S.worker = { configured: false, host: null };
  if (name === "syncoff") { S.sync = SYNC_OFF(); S.status.syncEnabled = false; }
  if (name === "empty") { S.history = []; S.meetings = []; S.clips = []; S.glossary = []; S.snippets = []; S.detectedCall = null; }
  if (name === "offline") S.offline = true;
  if (name === "store") storeState();
  if (name === "update") S.status.update = { state: "ready", version: "0.3.1" };
}

/* Inhalte für die Store-Bilder: Alltag statt Entwicklerbeispiele, alles erfunden */
function storeState() {
  const now = Date.now();
  const H = (min, app, text, dur) => ({ id: "rec-" + Math.round(now / 1000 - min * 60), timestamp: Math.round(now - min * MIN), app: app ? app[0] : null, iconKey: app ? app[1] : null, appExe: app ? app[2] : null, text, rawText: "", durationSec: dur, status: "done", state: "delivered" });
  // Erfundene, neutrale Programme: der Store verbietet fremde Logos in den Bildern
  const MAIL = ["E-Mail", "mail", "mail.exe"], CHAT = ["Chat", "chat", "chat.exe"], WEB = ["Browser", "web", "browser.exe"], DOC = ["Dokument", "doc", "text.exe"], NOTE = ["Notizen", "note", "notizen.exe"];
  S.history = [
    H(3, MAIL, "Hallo Frau Müller, danke für die schnelle Rückmeldung. Passt Donnerstag um 14 Uhr für ein kurzes Gespräch?", 6.1),
    H(17, CHAT, "Ich bin gleich da, ihr könnt schon anfangen. Die Folien liegen im Ordner von gestern.", 4.9),
    H(41, DOC, "Im zweiten Abschnitt fehlt noch die Quelle für die Zahlen aus dem letzten Quartal.", 4.4),
    H(66, WEB, "Suche ein ruhiges Hotel in der Nähe vom Bahnhof, zwei Nächte, mit Frühstück.", 4.8),
    H(95, CHAT, "Passt, dann machen wir das so.", 1.6),
    H(133, NOTE, "Für morgen: Rechnung schicken, Angebot für den Workshop nachfassen und das Geschenk für Papa abholen.", 7.2),
    H(24 * 60 + 70, MAIL, "Vielen Dank für das nette Gespräch heute. Ich schicke Ihnen bis Freitag zwei Vorschläge mit Preisen.", 6.6),
    H(24 * 60 + 190, DOC, "Wir treffen uns künftig alle zwei Wochen, immer dienstags um zehn. Das Protokoll übernimmt reihum jemand anderes.", 7.9),
    H(24 * 60 + 260, WEB, "Grüße aus Köln, bis nächste Woche!", 2.3),
    H(24 * 60 + 330, CHAT, "Können wir den Termin um eine halbe Stunde nach hinten schieben?", 3.4),
  ];
  // Gespräch und Auswertung kommen aus der echten Synthese (examples/render-store-assets.rs)
  const real = JSON.parse(readFileSync(join(here, "../store/meeting.json"), "utf8"));
  const seg = real.segments.map(s => ({ ts: s.ts_sec, speaker: s.speaker === "Du" ? "you" : "them", text: s.text }));
  S.meetings = [
    { id: "m1", title: "Planung Sommerfest", startedAt: epochAgo(DAY + 3 * HOUR), durationSec: 1860, privacy: "standard", segmentCount: seg.length, summary: "", finished: true },
    { id: "m2", title: "Gespräch mit dem Steuerberater", startedAt: epochAgo(2 * DAY + 5 * HOUR), durationSec: 1320, privacy: "local", segmentCount: 3, summary: "", finished: true },
    { id: "m3", title: "Wochenstart im Team", startedAt: epochAgo(5 * DAY), durationSec: 940, privacy: "standard", segmentCount: 1, summary: "", finished: true },
  ];
  real.synthesis.todos[0].done = true;
  S.meetingDetail = { m1: { segments: seg, markers: [], notes: real.notes, synthesis: real.synthesis } };
  S.glossary = [
    { term: "Müller-Lüdenscheidt", aliases: ["müller lüdenscheid"] },
    { term: "Jannik", aliases: ["yannick", "janick"] },
    { term: "Sankt Augustin", aliases: ["sankt augustine"] },
    { term: "GraphQL", aliases: ["graph ql", "graf kuel"] },
    { term: "Kita Sonnenblume", aliases: [] },
    { term: "Café Lieblingsplatz", aliases: ["cafe lieblings platz"] },
  ];
  S.detectedCall = null; S.mcp.sharedMeetings = [];
  S.status.version = "1.4.0"; S.status.update = { state: "store" };
}

function startMeeting({ privacy, title } = {}) {
  privacy ??= S.config.meetingPrivacy || "standard";   // wie extensions/meetings.rs: ohne Angabe gilt der gespeicherte Standard
  S.active = { id: "live-" + Date.now().toString(36), startedAt: Date.now() / 1000, privacy, title: title || "", micLevel: 0, sysLevel: 0, segments: [], markers: [], notes: [], paused: false, pausedSec: 0 };
  S.status.meetingActive = true;
}
function activeOut() {
  const a = S.active; if (!a) return null;
  return { ...a, elapsedSec: (a.paused ? a.pausedAt : Date.now() / 1000) - a.startedAt - a.pausedSec };
}
const LIVE_LINES = [
  ["you", "Gut, dann gehen wir die offenen Punkte durch."],
  ["them", "Beim Installer gab es noch die Frage mit dem Autostart."],
  ["you", "Der ist jetzt pro Benutzer, ohne Adminrechte."],
  ["them", "Perfekt, dann kann das so raus."],
  ["you", "Die Release-Notes schreibe ich bis morgen."],
  ["them", "Super, dann schicke ich sie am Donnerstag an alle."],
];

// Simulated live signals
const t0 = Date.now();
function level(phase, speed = 1) {
  const t = (Date.now() - t0) / 1000 * speed;
  const env = 0.18 + 0.82 * Math.max(0, Math.sin(t * 0.9 + phase)) ** 0.6;
  return Math.min(1, env * (0.45 + 0.5 * Math.abs(Math.sin(t * 7.1 + phase * 3)) * Math.abs(Math.sin(t * 3.3 + phase))));
}
setInterval(() => {
  if (!S.active || S.active.paused) return;
  S.active.micLevel = level(0, 1);
  S.active.sysLevel = level(2.1, 0.8) * 0.8;
  const el = Date.now() / 1000 - S.active.startedAt;
  const n = Math.min(LIVE_LINES.length, Math.floor(el / 3));
  if (S.active.segments.length < n) { const [speaker, text] = LIVE_LINES[S.active.segments.length]; S.active.segments.push({ ts: Math.round(Math.min(el, 20 + S.active.segments.length * 22)), speaker, text }); }
}, 100);

const json = (res, code, body) => { res.writeHead(code, { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" }); res.end(JSON.stringify(body)); };
const readBody = req => new Promise(r => { let b = ""; req.on("data", c => (b += c)); req.on("end", () => { try { r(b ? JSON.parse(b) : {}); } catch { r({}); } }); });
const delay = ms => new Promise(r => setTimeout(r, ms));

function clipOut(c) {
  const { hue, ...rest } = c;
  const job = S.shares[c.id];
  const out = { ...rest, imageUrl: `/api/clips/${c.id}/image`, shareState: job === "uploading" ? "uploading" : c.shareUrl ? "shared" : "none" };
  if (c.kind === "video") out.videoUrl = `/api/clips/${c.id}/video`;
  return out;
}
function meetingDetailOut(x) {
  const d = S.meetingDetail[x.id] || { segments: [], markers: [], notes: [], synthesis: null };
  return { ...x, segments: d.segments, markers: d.markers, notes: d.notes, synthesis: d.synthesis,
    sharedWithMcp: x.privacy === "standard" && (S.mcp.meetings === "on" || S.mcp.sharedMeetings.includes(x.id)) };
}
function recordingOut() {
  const r = S.recording; if (!r) return null;
  return { id: r.id, elapsedSec: (Date.now() - r.startedAt) / 1000, micLevel: r.mic ? level(0.7, 1.3) : 0, mic: r.mic, camera: r.camera, frames: Math.round((Date.now() - r.startedAt) / 33), warning: null };
}

/* Suche über Verlauf, Meetings (Titel, Notizen, Transkript) und Wörter – Treffer im Format des Backends (matchUtf16 = JS-String-Index) */
const fold = s => s.toLowerCase().replace(/ß/g, "ss").normalize("NFD").replace(/[\u0300-\u036f]/g, "");
function hitRange(text, q) {
  const f = fold(text), n = fold(q); const i = f.indexOf(n);
  if (i < 0) return null;
  // fold() behält hier die Länge (NFD-Kombinationszeichen werden entfernt, nur ß wird länger): grob zurückrechnen
  let src = 0, k = 0; const map = [];
  for (const ch of text) { const ff = fold(ch); for (let j = 0; j < ff.length; j++) map.push(src); src += ch.length; k += ff.length; }
  const s = map[i] ?? 0, e = (map[i + n.length - 1] ?? s) + 1;
  return [s, e];
}
function excerpt(text, range) {
  if (!range || text.length <= 96) return { text, range };
  const start = Math.max(0, range[0] - 32), pre = start > 0 ? "…" : "";
  return { text: pre + text.slice(start, start + 120) + (start + 120 < text.length ? "…" : ""), range: [range[0] - start + pre.length, range[1] - start + pre.length] };
}
function search(q) {
  const t = performance.now();
  const out = { query: q, history: [], meetings: [], words: [] };
  if (!q.trim()) return { ...out, tookMs: 0 };
  for (const h of S.history) {
    if (out.history.length >= 5) break;
    const r = h.text && hitRange(h.text, q); if (!r) continue;
    const ex = excerpt(h.text, r);
    out.history.push({ id: "h" + h.id, group: "history", text: ex.text, matchUtf16: ex.range, place: h.app, timestamp: h.timestamp / 1000, route: "history", targetId: h.id, tSec: null, appExe: h.iconKey });
  }
  for (const m of S.meetings) {
    const d = S.meetingDetail[m.id] || { segments: [], notes: [] };
    const cands = [
      ...(d.notes || []).map((n, i) => ({ f: "notes", i, text: n.text, t: n.anchor_sec })),
      ...(d.segments || []).map((s, i) => ({ f: "segments", i, text: s.text, t: s.ts })),
    ];
    if (hitRange(m.title || "", q)) cands.unshift({ f: "title", i: 0, text: m.title, t: null });
    let n = 0;
    for (const c of cands) {
      if (n >= 2 || out.meetings.length >= 5) break;
      const r = hitRange(c.text, q); if (!r) continue;
      const ex = excerpt(c.text, r); n++;
      out.meetings.push({ id: `m${m.id}:${c.f}:${c.i}`, group: "meetings", text: ex.text, matchUtf16: ex.range, place: m.title || "Ohne Titel", timestamp: m.startedAt, route: "meetings", targetId: m.id, tSec: c.t, appExe: null });
    }
  }
  for (const g of S.glossary) {
    const r = hitRange(g.term, q) || (g.aliases.some(a => hitRange(a, q)) ? [0, 0] : null); if (!r) continue;
    out.words.push({ id: "g" + g.term, group: "words", text: g.term, matchUtf16: r[1] > r[0] ? r : null, place: "Wörterbuch", timestamp: null, route: "glossary", targetId: g.term, tSec: null, appExe: null });
  }
  for (const s of S.snippets) {
    const r = hitRange(s.trigger, q); if (!r) continue;
    out.words.push({ id: "s" + s.trigger, group: "words", text: s.trigger, matchUtf16: r, place: "Snippet", timestamp: null, route: "snippets", targetId: s.trigger, tSec: null, appExe: null });
  }
  out.words = out.words.slice(0, 5);
  return { ...out, tookMs: +(performance.now() - t).toFixed(2) };
}

const HOTKEY_RE = /^((ctrl|shift|alt|win)\+)*(rightalt|rightctrl|rightshift|capslock|pause|space|insert|home|end|pageup|pagedown|scrolllock|mouse[345]|f([1-9]|1[0-9]|2[0-4])|[a-z0-9])$/;
const ENUMS = { activationMode: ["auto", "hold", "toggle"], meetingPrivacy: ["standard", "local"], videoPrivacy: ["standard", "local"], style: ["auto", "light", "raw"], hudAnchor: ["topLeft", "topCenter", "topRight", "bottomLeft", "bottomCenter", "bottomRight"], pillStyle: ["compact", "sculpted", "ambient"], theme: ["system", "light", "dark"] };

const hits = {};
// /__mock/hold: status requests wait with the state of their arrival until /__mock/release
let holding = false, held = [];
async function handleApi(req, res, url) {
  const p = url.pathname, m = req.method;
  const tokenOk = req.headers["x-tell-token"] === TOKEN || (m === "GET" && url.searchParams.get("token") === TOKEN && (/^\/api\/clips\/[^/]+\/(image|video)$/.test(p) || /^\/api\/icons\//.test(p)));
  if (!tokenOk) return json(res, 401, { ok: false, error: "Nicht erlaubt." });
  if (S.offline) return json(res, 503, { ok: false, error: "Tell antwortet gerade nicht." });
  if (S.stall && p === "/api/status") return; // /__mock/stall: the request never answers
  hits[p] = (hits[p] || 0) + 1;
  const body = m !== "GET" ? await readBody(req) : {};
  let mm;

  if (p === "/api/status" && m === "GET" && holding) {
    // /__mock/hold: answer later with the state of now (a stale, slow status request)
    const snapshot = { ...S.status, onboardingDone: S.config.onboardingDone, syncEnabled: S.sync.enabled, syncPhase: S.sync.phase, meetingActive: !!S.active, meetingPaused: !!S.active?.paused, detectedCall: S.active ? null : S.detectedCall, hotkey: S.config.hotkey };
    held.push({ res, snapshot });
    return;
  }
  if (p === "/api/status" && m === "GET") return json(res, 200, { ...S.status, onboardingDone: S.config.onboardingDone, syncEnabled: S.sync.enabled, syncPhase: S.sync.phase, meetingActive: !!S.active, meetingPaused: !!S.active?.paused, detectedCall: S.active ? null : S.detectedCall, hotkey: S.config.hotkey });
  if (p === "/api/history" && m === "GET") {
    const q = (url.searchParams.get("q") || "").toLowerCase();
    return json(res, 200, { ok: true, items: S.history.filter(h => !q || h.text.toLowerCase().includes(q)), rescue: S.rescue });
  }
  if (p === "/api/history/recover" && m === "POST") {
    await delay(700);
    const n = S.status.pending; S.status.pending = 0;
    S.history = S.history.map(h => h.status === "pending" ? { ...h, status: "done", text: "Nachgeholt: Die Aufnahme von vorhin ist jetzt als Text da.", rawText: "nachgeholt die aufnahme von vorhin ist jetzt als text da" } : h);
    return json(res, 200, { ok: true, recovered: n });
  }
  if ((mm = p.match(/^\/api\/history\/([^/]+)\/copy$/)) && m === "POST") { const ok = S.history.some(h => h.id === mm[1]); return json(res, ok ? 200 : 404, { ok }); }
  if ((mm = p.match(/^\/api\/history\/([^/]+)\/text$/)) && m === "POST") {
    const h = S.history.find(x => x.id === decodeURIComponent(mm[1]));
    const text = typeof body.text === "string" ? body.text.trim() : "";
    if (!h) return json(res, 404, { ok: false, error: "Text nicht gefunden." });
    if (!text) return json(res, 400, { ok: false, error: "Ungültiger Text." });
    h.text = text; return json(res, 200, { ok: true, id: h.id, text });
  }
  if ((mm = p.match(/^\/api\/history\/([^/]+)$/)) && m === "DELETE") { S.history = S.history.filter(h => h.id !== decodeURIComponent(mm[1])); return json(res, 200, { ok: true }); }

  // Verlauf fragt danach, solange die Maus auf einem Eintrag steht oder einer offen ist
  if (p === "/api/rescue" && m === "GET") return json(res, 200, { ok: true, rescue: S.rescue });
  if (p === "/api/rescue/dismiss" && m === "POST") { if (S.rescue?.cardId === body.id) S.rescue = null; return json(res, 200, { ok: true }); }
  if (p === "/api/history/last/insert" && m === "POST") { S.inserts++; S.rescue = null; return json(res, 200, { ok: true }); }

  if (p === "/api/search" && m === "GET") return json(res, 200, { ok: true, ...search(url.searchParams.get("q") || "") });
  if ((mm = p.match(/^\/api\/icons\/([^/]+)$/)) && m === "GET") {
    const svg = appIconSvg(decodeURIComponent(mm[1]).replace(/\.exe$/i, "").toLowerCase());
    if (!svg) { res.writeHead(404, { "Content-Type": "text/plain" }); return res.end(); }
    res.writeHead(200, { "Content-Type": "image/svg+xml", "Cache-Control": "max-age=3600" }); return res.end(svg);
  }

  if (p === "/api/meetings" && m === "GET") return json(res, 200, { ok: true, active: activeOut(), items: S.meetings, detectedCall: S.active ? null : S.detectedCall });
  if (p === "/api/meetings/start" && m === "POST") { if (S.active) return json(res, 409, { ok: false, error: "Es läuft schon ein Meeting." }); await delay(200); startMeeting(body); S.detectedCall = null; return json(res, 200, { ok: true, active: activeOut() }); }
  if (/^\/api\/meetings\/(pause|resume)$/.test(p) && m === "POST") {
    const a = S.active; if (!a) return json(res, 409, { ok: false, error: "Kein Meeting aktiv." });
    const now = Date.now() / 1000, pause = p.endsWith("/pause");
    if (pause !== a.paused) {
      if (pause) a.pausedAt = now; else a.pausedSec += now - a.pausedAt;
      a.paused = pause; a.micLevel = a.sysLevel = 0;
      a.markers.push({ ts: now - a.startedAt, text: pause ? "Pausiert" : "Fortgesetzt", kind: pause ? "trackStopped" : "trackStarted" });
    }
    return json(res, 200, { ok: true, active: activeOut() });
  }
  if (p === "/api/meetings/stop" && m === "POST") {
    if (!S.active) return json(res, 409, { ok: false, error: "Kein Meeting aktiv." });
    await delay(350);
    const a = S.active, durationSec = Math.round(activeOut().elapsedSec);
    const id = "m" + Date.now().toString(36);
    const x = { id, title: a.title || "", startedAt: a.startedAt, durationSec, privacy: a.privacy, segmentCount: a.segments.length, summary: "", finished: true };
    S.meetings.unshift(x);
    const notes = a.notes || [];
    const syn = { source: "local", title_suggestion: a.title || "Release-Abstimmung", enriched_notes: notes.map(n => ({ note_id: n.id, note_text: n.text, anchor_sec: n.anchor_sec, additions: a.segments.length ? [{ kind: "detail", text: a.segments[Math.min(2, a.segments.length - 1)].text, evidence: [{ segment_index: Math.min(2, a.segments.length - 1), ts_sec: a.segments[Math.min(2, a.segments.length - 1)].ts, speaker: "Du", quote: a.segments[Math.min(2, a.segments.length - 1)].text }] }] : [] })), todos: [], missed_points: [], omitted_unverified_count: 0 };
    S.meetingDetail[id] = { segments: a.segments, markers: a.markers || [], notes, synthesis: syn };
    S.active = null; S.status.meetingActive = false;
    return json(res, 200, { ok: true, id, meeting: meetingDetailOut(x), warning: null });
  }
  if ((mm = p.match(/^\/api\/meetings\/([^/]+)\/notes$/)) && (m === "PUT" || m === "POST")) {
    const id = decodeURIComponent(mm[1]);
    const list = S.active?.id === id ? (S.active.notes ||= []) : S.meetingDetail[id]?.notes;
    if (!list) return json(res, 404, { ok: false, error: "Meeting nicht gefunden." });
    if (typeof body.noteId !== "string" || typeof body.text !== "string" || typeof body.anchorSec !== "number") return json(res, 400, { ok: false, error: "noteId, text und anchorSec fehlen." });
    const i = list.findIndex(n => n.id === body.noteId);
    if (!body.text.trim()) { if (i >= 0) list.splice(i, 1); }
    else if (i >= 0) list[i].text = body.text; // Anker bleibt
    else list.push({ id: body.noteId, text: body.text, anchor_sec: body.anchorSec });
    return json(res, 200, { ok: true });
  }
  if ((mm = p.match(/^\/api\/meetings\/([^/]+)\/title$/)) && m === "POST") {
    const id = decodeURIComponent(mm[1]);
    if (S.active?.id === id) { S.active.title = String(body.title || ""); return json(res, 200, { ok: true }); }
    const x = S.meetings.find(x => x.id === id); if (!x) return json(res, 404, { ok: false, error: "Meeting nicht gefunden." });
    x.title = String(body.title || ""); return json(res, 200, { ok: true });
  }
  if ((mm = p.match(/^\/api\/meetings\/([^/]+)\/synthesize$/)) && m === "POST") {
    const id = decodeURIComponent(mm[1]); const x = S.meetings.find(x => x.id === id);
    if (!x) return json(res, 404, { ok: false, error: "Meeting nicht gefunden." });
    await delay(600);
    const d = S.meetingDetail[id];
    if (id === "m1") { const keep = (d.synthesis?.todos || []).map(t => t.done); d.synthesis = m1Synthesis(); d.synthesis.todos.forEach((t, i) => t.done = keep[i] ?? t.done); }
    else d.synthesis = { source: "local", title_suggestion: x.title || "Meeting", enriched_notes: (d.notes || []).map(n => ({ note_id: n.id, note_text: n.text, anchor_sec: n.anchor_sec, additions: [] })), todos: [], missed_points: d.segments.slice(0, 1).map((s, i) => ({ heading: "Einstieg", excerpt: s.text, evidence: { segment_index: i, ts_sec: s.ts, speaker: s.speaker === "you" ? "Du" : "Gegenüber", quote: s.text } })), omitted_unverified_count: 1 };
    return json(res, 200, { ok: true, meeting: meetingDetailOut(x) });
  }
  if ((mm = p.match(/^\/api\/meetings\/([^/]+)\/todos\/(\d+)$/)) && (m === "PATCH" || m === "POST")) {
    const d = S.meetingDetail[decodeURIComponent(mm[1])]; const t = d?.synthesis?.todos?.[+mm[2]];
    if (!t) return json(res, 404, { ok: false, error: "To-do nicht gefunden." });
    if (typeof body.done !== "boolean") return json(res, 400, { ok: false, error: "done fehlt." });
    t.done = body.done; return json(res, 200, { ok: true });
  }
  if ((mm = p.match(/^\/api\/meetings\/([^/]+)\/marker$/)) && m === "POST") {
    if (!S.active || S.active.id !== decodeURIComponent(mm[1])) return json(res, 404, { ok: false, error: "Meeting nicht aktiv." });
    (S.active.markers ||= []).push({ ts: Math.round(Date.now() / 1000 - S.active.startedAt), text: body.text || "Marker" });
    return json(res, 200, { ok: true });
  }
  if ((mm = p.match(/^\/api\/meetings\/([^/]+)\/privacy$/)) && m === "POST") {
    const x = S.meetings.find(x => x.id === decodeURIComponent(mm[1])); if (!x) return json(res, 404, { ok: false, error: "Meeting nicht gefunden." });
    if (body.privacy !== "standard") return json(res, 400, { ok: false, error: "Nur Freigabe von Lokal zu Standard ist möglich." });
    x.privacy = "standard"; return json(res, 200, { ok: true, meeting: meetingDetailOut(x) });
  }
  if ((mm = p.match(/^\/api\/meetings\/([^/]+)$/))) {
    const id = decodeURIComponent(mm[1]); const x = S.meetings.find(x => x.id === id);
    if (m === "DELETE") { S.meetings = S.meetings.filter(x => x.id !== id); return json(res, 200, { ok: true }); }
    if (!x) return json(res, 404, { ok: false, error: "Meeting nicht gefunden." });
    return json(res, 200, { ok: true, meeting: meetingDetailOut(x) });
  }

  if (p === "/api/mcp/access") {
    if (m === "GET") return json(res, 200, { ok: true, ...S.mcp });
    if (m === "POST") {
      if (typeof body.dictationsShared === "boolean") S.mcp.dictationsShared = body.dictationsShared;
      for (const area of ["meetings", "clips", "words"]) if (typeof body[area] === "boolean") S.mcp[area] = body[area] ? "on" : "off";
      if (typeof body.meetings === "boolean" && !body.meetings) S.mcp.sharedMeetings = [];
      if (typeof body.meetingImport === "boolean") S.mcp.meetingImport = body.meetingImport;
      if (typeof body.meetingId === "string") {
        const x = S.meetings.find(x => x.id === body.meetingId);
        if (!x) return json(res, 404, { ok: false, error: "Meeting nicht gefunden." });
        if (x.privacy !== "standard" && body.shared) return json(res, 403, { ok: false, error: "Lokale Meetings bleiben für Agents gesperrt." });
        S.mcp.sharedMeetings = S.mcp.sharedMeetings.filter(i => i !== x.id).concat(body.shared ? [x.id] : []);
      }
      return json(res, 200, { ok: true, ...S.mcp });
    }
  }

  // Überblick wie `mcp::overview`; Anlegen, Sperren und Verbinden prüft `tests/ui_agents_sync_e2e.mjs` am echten Server
  if (p === "/api/agents/lock" && m === "POST") { S.mcp.locked = !!body.locked; return json(res, 200, { ok: true, locked: S.mcp.locked }); }
  if (p === "/api/agents" && m === "GET") return json(res, 200, {
    ok: true, locked: S.mcp.locked, port: 47821, fixedPort: true, apiUrl: "http://127.0.0.1:47821/v1", mcpUrl: "http://127.0.0.1:47821/mcp",
    tokens: [{ id: "t1", name: "Claude Code", prefix: "tell_4f9c…", scopes: ["read:meetings", "mcp"] }],
    scopes: [["read:meetings", "Freigegebene Meetings lesen"], ["read:dictations", "Diktatverlauf lesen"], ["mcp", "MCP über HTTP"]].map(([id, label]) => ({ id, label })),
    webhooks: [{ id: "wh-1", url: "https://hooks.example.com/tell", events: ["meeting.completed"], enabled: true, secretOk: true }],
    events: [["meeting.started", "Meeting gestartet"], ["meeting.completed", "Meeting beendet"], ["transcript.ready", "Meeting transkribiert"], ["dictation.created", "Neues Diktat"]].map(([id, label]) => ({ id, label })),
    clients: [["claude", "Claude Code", "command"], ["codex", "Codex", "command"], ["cursor", "Cursor", "file"], ["t3", "T3 Code", "snippet"]].map(([id, label, kind]) => ({ id, label, kind, available: true })),
    cli: { installed: true, onPath: true },
  });

  // Antwortform wie extensions/clips.rs::settings_json und server.rs (/api/profiles)
  if (p === "/api/clips/settings" && ["GET", "POST"].includes(m)) {
    if (m === "POST") Object.assign(S.clipSettings, body);
    return json(res, 200, { ok: true, settings: S.clipSettings, lockedApps: ["1password.exe", "bitwarden.exe", "keepass.exe", "keepassxc.exe"] });
  }
  if (p === "/api/profiles" && m === "GET") return json(res, 200, { ok: true, items: S.profiles });
  if (p === "/api/profiles" && m === "POST") {
    if (!body.name) return json(res, 400, { ok: false, error: "Ungültiges Profil." });
    const profile = { ...body, id: body.id || `profile-${Date.now()}` };
    S.profiles = [...S.profiles.filter(x => x.id !== profile.id), profile];
    return json(res, 200, { ok: true, profile });
  }
  if (p === "/api/profiles" && m === "DELETE") {
    if (!S.profiles.some(x => x.id === body.id)) return json(res, 404, { ok: false, error: "Profil nicht gefunden." });
    S.profiles = S.profiles.filter(x => x.id !== body.id);
    return json(res, 200, { ok: true });
  }
  if (p === "/api/clips" && m === "GET") return json(res, 200, { ok: true, items: S.clips.map(clipOut), recoverable: S.recoverable });
  if ((p === "/api/clips/capture" || p === "/api/clips") && m === "POST") {
    await delay(500);
    const c = { id: "c" + Date.now().toString(36), kind: "shot", timestamp: Date.now() / 1000, title: "Tell", windowTitle: "Tell", note: body.note || "", durationSec: null, studioStyle: "original", privacy: "standard", shareUrl: null, transcript: "", hue: Math.floor(Math.random() * 360) };
    S.clips.unshift(c); return json(res, 200, { ok: true, item: clipOut(c) });
  }
  if (p === "/api/clips/record/start" && m === "POST") {
    if (S.recording) return json(res, 409, { ok: false, error: "Es läuft schon eine Aufnahme." });
    if (!["screen", "window", undefined].includes(body.mode)) return json(res, 400, { ok: false, error: "Ungültiger Modus" });
    S.recording = { id: "c" + Date.now().toString(36), startedAt: Date.now(), mode: body.mode || "screen", mic: body.mic !== false, camera: !!body.camera, privacy: body.privacy || S.config.videoPrivacy || "standard", studioStyle: body.studioStyle || "obsidian" };
    return json(res, 200, { ok: true, recording: recordingOut() });
  }
  if (p === "/api/clips/record/status" && m === "GET") return json(res, 200, { ok: true, recording: recordingOut() });
  if (p === "/api/clips/record/stop" && m === "POST") {
    const r = S.recording; if (!r) return json(res, 409, { ok: false, error: "Keine Aufnahme aktiv." });
    await delay(400); S.recording = null;
    const c = { id: r.id, kind: "video", timestamp: r.startedAt / 1000, title: r.mode === "window" ? "Fenster-Aufnahme" : "Bildschirm-Aufnahme", windowTitle: "Tell", note: "", durationSec: Math.round((Date.now() - r.startedAt) / 1000), studioStyle: r.studioStyle, privacy: r.privacy, shareUrl: null, transcript: r.mic ? "Kurzer Rundgang durch die neue Ansicht." : "", hue: 260 };
    S.clips.unshift(c); return json(res, 200, { ok: true, item: clipOut(c), warning: null });
  }
  if (p === "/api/clips/record/cancel" && m === "POST") { if (!S.recording) return json(res, 409, { ok: false, error: "Keine Aufnahme aktiv." }); S.recording = null; return json(res, 200, { ok: true }); }
  if (p === "/api/clips/worker") {
    if (m === "GET") return json(res, 200, { ok: true, ...S.worker });
    if (m === "POST") {
      if (!/^https:\/\/[^/\s]+/.test(String(body.url || ""))) return json(res, 400, { ok: false, error: "Der Clip-Worker braucht eine https-Adresse." });
      if (!String(body.token || "").trim()) return json(res, 400, { ok: false, error: "Token fehlt." });
      S.worker = { configured: true, host: new URL(body.url).host }; return json(res, 200, { ok: true, ...S.worker });
    }
    if (m === "DELETE") { S.worker = { configured: false, host: null }; return json(res, 200, { ok: true, configured: false }); }
  }
  if ((mm = p.match(/^\/api\/clips\/([^/]+)\/(image|video)$/)) && m === "GET") {
    const c = S.clips.find(c => c.id === decodeURIComponent(mm[1]));
    if (!c) { res.writeHead(404); return res.end(); }
    if (mm[2] === "image") { res.writeHead(200, { "Content-Type": "image/svg+xml", "Cache-Control": "no-store" }); return res.end(clipImage(c)); }
    if (c.kind !== "video") { res.writeHead(404); return res.end(); }
    const range = /bytes=(\d+)-(\d*)/.exec(req.headers.range || "");
    if (range) {
      const s = +range[1], e = range[2] ? Math.min(+range[2], STUB_MP4.length - 1) : STUB_MP4.length - 1;
      res.writeHead(206, { "Content-Type": "video/mp4", "Accept-Ranges": "bytes", "Content-Range": `bytes ${s}-${e}/${STUB_MP4.length}`, "Content-Length": e - s + 1 });
      return res.end(STUB_MP4.subarray(s, e + 1));
    }
    res.writeHead(200, { "Content-Type": "video/mp4", "Accept-Ranges": "bytes", "Content-Length": STUB_MP4.length }); return res.end(STUB_MP4);
  }
  if ((mm = p.match(/^\/api\/clips\/([^/]+)\/share$/))) {
    const c = S.clips.find(c => c.id === decodeURIComponent(mm[1])); if (!c) return json(res, 404, { ok: false, error: "Clip nicht gefunden." });
    if (m === "POST") {
      if (c.privacy !== "standard") return json(res, 403, { ok: false, error: "Lokal geschützt, kein Upload." });
      if (c.kind !== "video") return json(res, 400, { ok: false, error: "Nur Videos lassen sich teilen." });
      if (!S.worker.configured) return json(res, 409, { ok: false, error: "Clip-Worker ist noch nicht konfiguriert." });
      if (S.shares[c.id] === "uploading") return json(res, 409, { ok: false, error: "Upload läuft schon." });
      S.shares[c.id] = "uploading";
      setTimeout(() => { delete S.shares[c.id]; c.shareUrl = `https://${S.worker.host}/v/${randomBytes(4).toString("hex")}`; }, 2200);
      return json(res, 200, { ok: true, state: "uploading" });
    }
    if (m === "GET") { const o = clipOut(c); return json(res, 200, { ok: true, state: o.shareState, url: c.shareUrl, error: null }); }
    if (m === "DELETE") { await delay(300); c.shareUrl = null; delete S.shares[c.id]; return json(res, 200, { ok: true, item: clipOut(c) }); }
  }
  if ((mm = p.match(/^\/api\/clips\/([^/]+)\/privacy$/)) && m === "POST") {
    const c = S.clips.find(c => c.id === decodeURIComponent(mm[1])); if (!c) return json(res, 404, { ok: false, error: "Clip nicht gefunden." });
    if (!["standard", "local", "confidential"].includes(body.privacy)) return json(res, 400, { ok: false, error: "Ungültiges Profil" });
    c.privacy = body.privacy; let warning = null;
    if (c.privacy !== "standard" && c.shareUrl) { c.shareUrl = null; warning = null; }
    return json(res, 200, { ok: true, item: clipOut(c), warning });
  }
  if ((mm = p.match(/^\/api\/clips\/([^/]+)\/partial$/)) && m === "DELETE") {
    const id = decodeURIComponent(mm[1]);
    if (!S.recoverable.some(r => r.id === id)) return json(res, 409, { ok: false, error: "Diese Aufnahme ist schon gesichert oder verworfen." });
    S.recoverable = S.recoverable.filter(r => r.id !== id); return json(res, 200, { ok: true });
  }
  if ((mm = p.match(/^\/api\/clips\/([^/]+)\/copy$/)) && m === "POST") return json(res, 200, { ok: true });
  if ((mm = p.match(/^\/api\/clips\/([^/]+)$/))) {
    const id = decodeURIComponent(mm[1]); const c = S.clips.find(c => c.id === id);
    if (m === "DELETE") { if (!c) return json(res, 404, { ok: false, error: "Clip nicht gefunden." }); S.clips = S.clips.filter(c => c.id !== id); return json(res, 200, { ok: true }); }
    if (!c) return json(res, 404, { ok: false, error: "Clip nicht gefunden." });
    if (m === "POST") { if (typeof body.title === "string") c.title = body.title.slice(0, 300); if (typeof body.note === "string") c.note = body.note; return json(res, 200, { ok: true, item: clipOut(c) }); }
    return json(res, 200, { ok: true, item: clipOut(c) });
  }

  if (p === "/api/glossary") {
    if (m === "GET") return json(res, 200, { ok: true, terms: S.glossary });
    if (m === "POST") {
      if (body.heard != null) {
        const h = String(body.heard).trim(), f = String(body.fixed || "").trim();
        if (!h || !f) return json(res, 400, { ok: false, error: "Glossary entry unchanged or invalid" });
        let t = S.glossary.find(t => t.term.toLowerCase() === f.toLowerCase());
        if (!t) S.glossary.push(t = { term: f, aliases: [] });
        if (!t.aliases.includes(h)) t.aliases.push(h);
        S.glossaryPosts.push(body); return json(res, 200, { ok: true, terms: S.glossary });
      }
      if (!String(body.term || "").trim()) return json(res, 400, { ok: false, error: "Begriff fehlt." });
      if (body.aliases != null && !(Array.isArray(body.aliases) && body.aliases.every(a => typeof a === "string"))) return json(res, 400, { ok: false, error: "Schreibweisen müssen eine Liste sein." });
      await delay(200); S.glossaryPosts.push(body);
      S.glossary = S.glossary.filter(t => t.term.toLowerCase() !== body.term.toLowerCase()); S.glossary.push({ term: body.term, aliases: body.aliases || [] }); return json(res, 200, { ok: true, terms: S.glossary });
    }
    if (m === "DELETE") { S.glossary = S.glossary.filter(t => t.term !== body.term); return json(res, 200, { ok: true, terms: S.glossary }); }
  }
  if (p === "/api/snippets") {
    if (m === "GET") return json(res, 200, { ok: true, items: S.snippets });
    if (m === "POST") { S.snippets = S.snippets.filter(s => s.trigger !== body.trigger); S.snippets.push({ trigger: body.trigger, text: body.text }); return json(res, 200, { ok: true }); }
    if (m === "DELETE") { S.snippets = S.snippets.filter(s => s.trigger !== body.trigger); return json(res, 200, { ok: true }); }
  }

  if (p === "/api/sync" && m === "GET") return json(res, 200, S.sync);
  if (p === "/api/sync/create" && m === "POST") { await delay(500); S.sync = { ...baseState().sync, lastSync: iso(Date.now()), lastSummary: "Erster Abgleich fertig" }; S.status.syncEnabled = true; return json(res, 200, { ok: true }); }
  if (p === "/api/sync/pair" && m === "POST") {
    await delay(600);
    const v = String(body.input || "").trim();
    if (!/^tell-sync:\/\//.test(v) && v.split(/\s+/).length !== 12) return json(res, 400, { ok: false, error: "Der Kopplungs-Link ist ungültig." });
    S.sync = { ...baseState().sync, lastSync: iso(Date.now()), lastSummary: "Gekoppelt, alles abgeglichen" }; S.status.syncEnabled = true; return json(res, 200, { ok: true });
  }
  if (p === "/api/sync/pairing" && m === "POST") return S.sync.enabled ? json(res, 200, { ok: true, pairingUri: "tell-sync://pair?k=Qm9va2VkLWtleS1mb3ItcHJldmlldw&r=relay.usetell.app", qrSvg: qrSvg(42) }) : json(res, 400, { ok: false, error: "Geräte-Sync ist nicht eingerichtet." });
  if (p === "/api/sync/now" && m === "POST") { S.sync.phase = "syncing"; await delay(900); S.sync.phase = "idle"; S.sync.lastSync = iso(Date.now()); return json(res, 200, { ok: true }); }
  if (p === "/api/sync/disable" && m === "POST") { S.sync = SYNC_OFF(); S.status.syncEnabled = false; return json(res, 200, { ok: true }); }

  if (p === "/api/config") {
    if (m === "GET") return json(res, 200, { ...S.config });
    if (m === "POST") {
      // wie server.rs: erst alles prüfen, dann schreiben; unbekannte Schlüssel → 400
      const allowed = ["hotkey", "activationMode", "languages", "mic", "meetingPrivacy", "videoPrivacy", "avoidBluetooth", "style", "preRollMs", "autostart", "onboardingDone", "hudAnchor", "pillStyle", "theme", "autoLearn"];
      for (const [k, v] of Object.entries(body)) {
        if (k === "ok") continue;
        if (!allowed.includes(k)) return json(res, 400, { ok: false, error: `Unknown or invalid setting: ${k}` });
        if (ENUMS[k] && !ENUMS[k].includes(v)) return json(res, 400, { ok: false, error: `Ungültiger Wert für ${k}` });
        if (k === "hotkey" && !HOTKEY_RE.test(String(v))) return json(res, 400, { ok: false, error: "Diese Taste geht unter Windows nicht." });
      }
      S.configPosts.push(body);
      for (const k of allowed) if (k in body) S.config[k] = body[k];
      S.status.hotkey = S.config.hotkey; S.status.mic = S.config.mic; S.status.autostart = S.config.autostart;
      return json(res, 200, { ...S.config });
    }
  }
  if (p === "/api/hud/preview" && m === "POST") { S.hudPreviews++; return json(res, 200, { ok: true, anchor: S.config.hudAnchor, style: S.config.pillStyle }); }
  if (p === "/api/mics" && m === "GET") return json(res, 200, { ok: true, mics: S.mics });
  if (p === "/api/mic-level" && m === "GET") return json(res, 200, { ok: true, level: level(0.4, 1.4) });
  // Wie die echte Tell: POST startet die Suche im Hintergrund und antwortet sofort, GET /api/update/status zeigt den Verlauf
  if (p === "/api/update/check" && m === "POST") {
    const busy = S.updateRun && ["checking", "downloading"].includes(S.updateRun.state);
    if (!busy) {
      const run = (S.updateRun = { state: "checking" });
      const ready = S.status.update.state === "ready";
      setTimeout(() => { if (ready) run.state = "downloading", run.version = "0.3.1", run.progress = 0; }, 600);
      for (let i = 1; i <= 4; i++) setTimeout(() => { if (run.state === "downloading") run.progress = i * 25; }, 600 + i * 500);
      setTimeout(() => { Object.assign(run, ready ? { state: "downloaded", version: "0.3.1" } : { state: "upToDate", version: S.status.update.version }); S.status.update = { state: run.state, version: run.version }; }, 600 + (ready ? 2600 : 900));
    }
    return json(res, 200, { ok: true, started: !busy, ...(busy ? S.updateRun : { state: "checking" }) });
  }
  if (p === "/api/update/status" && m === "GET") return json(res, 200, { ok: true, ...(S.updateRun || { state: "idle" }) });
  if (p === "/api/privacy/open" && m === "POST") return json(res, 200, { ok: true });
  if (p === "/api/system/open-mic-settings" && m === "POST") return json(res, 200, { ok: true });
  if (p === "/api/feedback" && m === "POST") {
    await delay(600);
    if (!["bug", "idea"].includes(body.kind) || !body.title || !body.body) return json(res, 400, { ok: false, error: "Titel oder Beschreibung sind noch zu kurz." });
    S.feedback.push(body); return json(res, 200, { ok: true });
  }
  return json(res, 404, { ok: false, error: "Unbekannter Endpunkt." });
}

// Simulated dictation: /__mock/dictate exercises the onboarding keycap.
async function simulateDictation() {
  S.status.recording = true; await delay(1800); S.status.recording = false; S.status.busy = true; await delay(500); S.status.busy = false;
  saveDictation();
}
function saveDictation() {
  const last = S.glossaryPosts.at(-1);
  S.history.unshift({ id: "rec-" + Date.now().toString(36), timestamp: Date.now(), app: "Tell", iconKey: null, text: last?.term ? `Hallo, ich bin ${last.term}.` : "Das ist mein erstes Diktat mit Tell.", rawText: last?.term ? `hallo ich bin ${(last.aliases?.[0] || last.term).toLowerCase()}` : "das ist mein erstes diktat mit tell", durationSec: 1.8, status: "done" });
}

const CSP = "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'";
const server = createServer(async (req, res) => {
  const url = new URL(req.url, `http://${req.headers.host}`);
  try {
    if (url.pathname.startsWith("/api/")) return await handleApi(req, res, url);
    if (url.pathname === "/__mock") { scenario(url.searchParams.get("scenario") || "default"); return json(res, 200, { ok: true }); }
    if (url.pathname === "/__mock/dictate") { simulateDictation(); return json(res, 200, { ok: true }); }
    if (url.pathname === "/__mock/recording") {
      S.status.recording = url.searchParams.get("active") === "1";
      if (!S.status.recording && url.searchParams.has("complete")) saveDictation();
      return json(res, 200, { ok: true });
    }
    // Stuck-state controls for tests/ui_unstuck_e2e.mjs
    if (url.pathname === "/__mock/hits") return json(res, 200, { ok: true, n: hits[url.searchParams.get("path")] || 0 });
    if (url.pathname === "/__mock/hold") { holding = url.searchParams.get("on") !== "0"; return json(res, 200, { ok: true, held: held.length }); }
    if (url.pathname === "/__mock/release") {
      // ok: the stale snapshots arrive now; fail: their connections break
      const q = held, fail = url.searchParams.get("mode") === "fail";
      held = [];
      for (const h of q) { if (fail) h.res.destroy(); else if (!h.res.destroyed) json(h.res, 200, h.snapshot); }
      return json(res, 200, { ok: true, released: q.length });
    }
    if (url.pathname === "/__mock/stall") { S.stall = url.searchParams.get("on") === "1"; return json(res, 200, { ok: true }); }
    if (url.pathname === "/__mock/busy") { S.status.busy = url.searchParams.get("active") === "1"; return json(res, 200, { ok: true }); }
    if (url.pathname === "/__mock/pending") { S.status.pending = Number(url.searchParams.get("n") || 0); return json(res, 200, { ok: true }); }
    if (url.pathname === "/__mock/call") {
      const title = url.searchParams.get("title");
      S.detectedCall = title ? { appName: "Zoom", windowTitle: title, provider: "zoom", iconKey: "zoom" } : null;
      return json(res, 200, { ok: true });
    }
    if (url.pathname === "/__mock/engine") {
      clearTimeout(onboardingEngineTimer);
      S.status.engineReady = url.searchParams.get("ready") === "1";
      return json(res, 200, { ok: true, engineReady: S.status.engineReady });
    }
    // /__mock/rescue?card=…: eine Rettungskarte wie nach einem misslungenen Einfügen, ohne `card` keine
    if (url.pathname === "/__mock/rescue") { const id = url.searchParams.get("card"); S.rescue = id ? { id: "rec-" + id, cardId: id, text: `Karte ${id}`, detail: "gesichert" } : null; return json(res, 200, { ok: true }); }
    if (url.pathname === "/__mock/state") return json(res, 200, { config: S.config, configPosts: S.configPosts, hudPreviews: S.hudPreviews, inserts: S.inserts, mcp: S.mcp, feedback: S.feedback, glossaryPosts: S.glossaryPosts, notes: Object.fromEntries(Object.entries(S.meetingDetail).map(([k, v]) => [k, v.notes])), activeNotes: S.active?.notes || null, todos: S.meetingDetail.m1?.synthesis?.todos?.map(t => t.done) });
    if (url.pathname === "/" || url.pathname === "/index.html") {
      if (url.searchParams.has("mock")) scenario(url.searchParams.get("mock"));
      const eng = url.searchParams.get("engine");
      if (eng === "loading" || eng === "ready") { clearTimeout(onboardingEngineTimer); S.status.engineReady = eng === "ready"; }
      if (url.searchParams.has("theme")) S.config.theme = ENUMS.theme.includes(url.searchParams.get("theme")) ? url.searchParams.get("theme") : "system";
      const html = assembleUi().replace("__TELL_TOKEN__", TOKEN);
      res.writeHead(200, { "Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store", "Content-Security-Policy": CSP });
      return res.end(html);
    }
    if (url.pathname === "/favicon.ico") { res.writeHead(204); return res.end(); }
    res.writeHead(404); res.end();
  } catch (e) { json(res, 500, { ok: false, error: String(e) }); }
});
server.listen(PORT, "127.0.0.1", () => console.log(`Tell UI mock: http://127.0.0.1:${server.address().port}/?mock=default  (scenarios: default, onboarding, recording, cliprec, cliprescue, noworker, syncoff, empty, offline, update)`));
