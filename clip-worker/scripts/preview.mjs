// Writes static previews of the real renderViewerHtml() output (branded de, branded en, white-label).
// Usage: node scripts/preview.mjs [outDir]   (default /tmp/tell-clip-preview)
//
// Static file:// previews have no /c/<id>/video to load, so Chrome would draw its loading
// spinner as a tiny white speck in the empty player. The previews therefore get a local,
// realistic dark poster frame and preload="none": the player shows a clean still, never a spinner.
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { renderViewerHtml } from "../src/viewer.ts";

const outDir = process.argv[2] || "/tmp/tell-clip-preview";
mkdirSync(outDir, { recursive: true });

// A still from a screen recording: obsidian desktop, a Tell onboarding window, the floating pill.
const bars = Array.from({ length: 18 }, (_, i) => {
  const h = [10, 16, 24, 34, 28, 40, 52, 44, 60, 56, 46, 38, 48, 30, 22, 26, 14, 10][i];
  const x = 874 + i * 10;
  return `<rect x="${x}" y="${835 - h / 2}" width="5" height="${h}" rx="2.5" fill="${i >= 7 && i <= 10 ? "#FF5232" : "#E4E7EE"}" fill-opacity="${i >= 7 && i <= 10 ? 0.95 : 0.8}"/>`;
}).join("");
const POSTER_SVG = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1920 1080" width="1920" height="1080">
<defs>
<linearGradient id="bg" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#171922"/><stop offset="1" stop-color="#0B0C10"/></linearGradient>
<linearGradient id="win" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#1E2029"/><stop offset="1" stop-color="#16181F"/></linearGradient>
<linearGradient id="pill" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#1B1D24"/><stop offset="1" stop-color="#0B0C10"/></linearGradient>
</defs>
<rect width="1920" height="1080" fill="url(#bg)"/>
<rect x="0" y="0" width="1920" height="34" fill="#0B0C10" fill-opacity="0.7"/>
<g transform="translate(0 -60)">
<rect x="420" y="150" width="1080" height="700" rx="22" fill="url(#win)" stroke="#F4EFE6" stroke-opacity="0.09" stroke-width="2"/>
<circle cx="458" cy="186" r="8" fill="#F4EFE6" fill-opacity="0.16"/><circle cx="486" cy="186" r="8" fill="#F4EFE6" fill-opacity="0.16"/><circle cx="514" cy="186" r="8" fill="#F4EFE6" fill-opacity="0.16"/>
<rect x="902" y="290" width="116" height="116" rx="32" fill="#0B0C10" stroke="#F4EFE6" stroke-opacity="0.12" stroke-width="2"/>
<g transform="translate(910 298) scale(1)"><path d="M52 37.5C46.5 32.6 33.5 33.4 33.5 47.6c0 12.2 8.1 22 13.9 22 2.2 0 3.2-1.2 4.6-1.2s2.4 1.2 4.6 1.2c5.8 0 13.9-9.8 13.9-22 0-14.2-13-15-18.5-10.1Z" fill="#FF5232"/><path d="M15.5 85.5 81.5 19.5M73 18.7l11.5-2.2-2.2 11.5" fill="none" stroke="#F4EFE6" stroke-width="6" stroke-linecap="round" stroke-linejoin="round"/></g>
<text x="960" y="482" text-anchor="middle" font-family="-apple-system,BlinkMacSystemFont,Helvetica Neue,sans-serif" font-size="44" font-weight="700" fill="#F4EFE6">Willkommen bei Tell</text>
<text x="960" y="530" text-anchor="middle" font-family="-apple-system,BlinkMacSystemFont,Helvetica Neue,sans-serif" font-size="24" fill="#9A9FA8">Halte fn gedrückt und sprich. Der Text steht dort, wo dein Cursor ist.</text>
<rect x="620" y="590" width="680" height="120" rx="16" fill="#0B0C10" fill-opacity="0.55" stroke="#F4EFE6" stroke-opacity="0.08" stroke-width="2"/>
<text x="652" y="640" font-family="-apple-system,BlinkMacSystemFont,Helvetica Neue,sans-serif" font-size="22" fill="#F4EFE6" fill-opacity="0.9">Jetzt sprech ich einfach ins Testfeld, und der Text</text>
<text x="652" y="676" font-family="-apple-system,BlinkMacSystemFont,Helvetica Neue,sans-serif" font-size="22" fill="#F4EFE6" fill-opacity="0.9">steht sofort da.</text>
<rect x="818" y="656" width="2.5" height="26" fill="#FF5232"/>
</g>
<rect x="858" y="808" width="204" height="54" rx="27" fill="url(#pill)" fill-opacity="0.92" stroke="#FFFFFF" stroke-opacity="0.16" stroke-width="1.5"/>
${bars}
</svg>`;
writeFileSync(join(outDir, "preview-poster.svg"), POSTER_SVG);

const base = {
  id: "k3Vq9xT2mLpA7cWz",
  origin: "https://usetell.app",
  title: "Onboarding-Flow in Tell 5.0 durchgeklickt",
  durationSeconds: 154,
  recorded: "2026-11-28",
  videoType: "video/mp4",
  width: 1920,
  height: 1080,
  hasPoster: true,
  posterUrl: "preview-poster.svg",
  chapters: [
    { t: 0, title: "Willkommen und Freigaben" },
    { t: 38, title: "Erstes Diktat im Testfeld" },
    { t: 97, title: "Pille an den Rand ziehen" },
  ],
  transcript: [
    { t: 0, text: "Ich zeig kurz, wie das neue Onboarding aussieht." },
    { t: 38, text: "Jetzt sprech ich einfach ins Testfeld, und der Text steht sofort da." },
  ],
  tellSiteUrl: "https://usetell.app",
  genAiUrl: "https://generation-ai.org/join?from=tell-clip",
  downloadUrl: "",
  nonce: "preview",
};

const variants = [
  ["clip-viewer-preview.html", { showBranding: true, lang: "de" }],
  ["clip-viewer-preview-en.html", { showBranding: true, lang: "en" }],
  ["clip-viewer-preview-whitelabel.html", { showBranding: false, lang: "de" }],
];
for (const [name, opts] of variants) {
  const file = join(outDir, name);
  // Preview only: no network fetch for the missing video, so no loading spinner.
  const html = renderViewerHtml({ ...base, ...opts }).replace('preload="metadata"', 'preload="none"');
  writeFileSync(file, html);
  console.log(file);
}
