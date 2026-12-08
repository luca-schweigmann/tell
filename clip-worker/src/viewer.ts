// Tell Clip Viewer: one self-contained HTML page, no external requests.
// Palette and type follow DESIGN.md (Obsidian surface, ivory text, Vermilion accent).

import { TELL_MARK_SRC } from "./tell-mark.ts";

export interface Chapter {
  t: number;
  title: string;
}

export interface TranscriptLine {
  t: number;
  text: string;
}

export type Lang = "de" | "en";

export const TEXT = {
  de: {
    line: "Aufgenommen mit Tell · Diktat für den Mac, kostenlos und lokal",
    waitlist: "Auf die Warteliste",
    download: "Tell laden",
    sendLink: "Link an mich schicken",
    mailSubject: "Tell für Mac",
    copy: "Link kopieren",
    copied: "Kopiert",
    copiedStatus: "Link kopiert",
    copyFailed: "Kopieren ging nicht",
    genAiLead: "Wie das gebaut ist:",
    chapters: "Kapitel",
    transcript: "Transkript",
    brandedTitle: "Tell-Clip",
    plainTitle: "Clip",
    noVideo: "Dein Browser kann dieses Video nicht abspielen.",
    openVideo: "Video öffnen",
    home: "Tell für Mac",
    dateLocale: "de-DE",
  },
  en: {
    line: "Recorded with Tell · free, on-device dictation for Mac",
    waitlist: "Join the waitlist",
    download: "Get Tell",
    sendLink: "Send me the link",
    mailSubject: "Tell for Mac",
    copy: "Copy link",
    copied: "Copied",
    copiedStatus: "Link copied",
    copyFailed: "Couldn't copy",
    // English pages omit the German Generation AI line.
    genAiLead: "",
    chapters: "Chapters",
    transcript: "Transcript",
    brandedTitle: "Tell clip",
    plainTitle: "Clip",
    noVideo: "Your browser can't play this video.",
    openVideo: "Open video",
    home: "Tell for Mac",
    dateLocale: "en-US",
  },
} as const;

/** meta.lang wins; otherwise Accept-Language. "de" when German matches, else "en". No header at all → "de". */
export function detectLang(metaLang: string | undefined, acceptLanguage: string | null | undefined): Lang {
  const m = (metaLang ?? "").trim().toLowerCase();
  if (m === "de" || m.startsWith("de-")) return "de";
  if (m === "en" || m.startsWith("en-")) return "en";
  const al = (acceptLanguage ?? "").trim().toLowerCase();
  if (al === "") return "de";
  return /(^|,)\s*de(\b|-)/.test(al) ? "de" : "en";
}

/** Dark Obsidian surface used as poster when a clip has none, so no empty box or loading speck shows. */
export const FALLBACK_POSTER =
  "data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 16 9'%3E%3Crect width='16' height='9' fill='%2314161D'/%3E%3C/svg%3E";

/**
 * TellMark: the Variante A app icon (Vermilion & Obsidian) as a 64×64 px continuous squircle, shown at
 * 20 CSS px (3.2× pixels, crisp on retina). Inline data: URI, so zero extra requests; the CSP allows
 * `img-src 'self' data:`. Regenerate with `swift clip-worker/scripts/gen-tell-mark.swift`.
 * Decorative: the link text next to it already says "Tell", so alt="" keeps screen readers quiet.
 */
const TELL_MARK = `<img class="mark" src="${TELL_MARK_SRC}" width="20" height="20" alt="" decoding="async">`;

export interface ViewerModel {
  id: string;
  lang: Lang;
  /** Absolute origin of the request, e.g. https://usetell.app */
  origin: string;
  title?: string;
  durationSeconds?: number;
  /** ISO date or datetime */
  recorded?: string;
  videoType: string;
  width?: number;
  height?: number;
  hasPoster: boolean;
  chapters: Chapter[];
  transcript: TranscriptLine[];
  showBranding: boolean;
  tellSiteUrl: string;
  genAiUrl: string;
  /** Empty: Mac CTA goes to the waitlist (#zugang). Set: Mac CTA downloads Tell. */
  downloadUrl: string;
  /** Optional poster URL override (static previews); default /c/:id/poster */
  posterUrl?: string;
  /** CSP nonce for the inline style and script */
  nonce: string;
}

export function escapeHtml(value: string): string {
  return value
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

export function formatDuration(totalSeconds: number): string {
  const s = Math.max(0, Math.floor(totalSeconds));
  const h = Math.floor(s / 3600);
  const m = Math.floor((s % 3600) / 60);
  const sec = String(s % 60).padStart(2, "0");
  return h > 0 ? `${h}:${String(m).padStart(2, "0")}:${sec}` : `${m}:${sec}`;
}

export function formatDate(iso: string, lang: Lang = "de"): string | undefined {
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return undefined;
  return new Intl.DateTimeFormat(TEXT[lang].dateLocale, { dateStyle: "long", timeZone: "UTC" }).format(d);
}

export function tellRefUrl(tellSiteUrl: string): string {
  return `${tellSiteUrl.replace(/\/+$/, "")}/?ref=clip`;
}

/** Mac CTA target: waitlist until launch, then DOWNLOAD_URL with the same ref params. */
export function macCta(m: { tellSiteUrl: string; downloadUrl: string; id: string; lang: Lang }): { href: string; label: string } {
  const t = TEXT[m.lang];
  const dl = m.downloadUrl.trim();
  if (!dl) return { href: `${tellRefUrl(m.tellSiteUrl)}#zugang`, label: t.waitlist };
  const [base, hash] = dl.split("#", 2);
  const ref = `ref=clip`;
  return { href: `${base}${base.includes("?") ? "&" : "?"}${ref}${hash !== undefined ? `#${hash}` : ""}`, label: t.download };
}

const BASE_CSS = `
:root{color-scheme:dark;--bg:#0B0C10;--surface:#14161D;--hair:rgba(244,239,230,0.09);--text:#F4EFE6;--muted:#9A9FA8;--accent:#FF5232}
*{box-sizing:border-box}
html{-webkit-text-size-adjust:100%}
body{margin:0;min-height:100svh;background:var(--bg);color:var(--text);font:15px/1.5 -apple-system,BlinkMacSystemFont,"SF Pro Text",sans-serif;-webkit-font-smoothing:antialiased}
::selection{background:rgba(255,82,50,0.35)}
a{color:inherit;text-decoration:none;transition:color 150ms ease-out}
a:hover{color:var(--text)}
:focus-visible{outline:2px solid var(--accent);outline-offset:2px;border-radius:6px}
main{width:100%;max-width:1040px;margin:0 auto;padding:32px 24px 40px}
.num{font-variant-numeric:tabular-nums}
@media (max-width:600px){main{padding:16px 16px 28px}}
@media (prefers-reduced-motion:reduce){*{transition:none!important}}
`;

const VIEWER_CSS = `
.stage{border-radius:12px;overflow:hidden;background:var(--surface);box-shadow:0 0 0 1px var(--hair)}
video{display:block;width:100%;height:auto;max-height:78svh;background:var(--surface);object-fit:contain}
h1{margin:20px 0 0;font-size:20px;line-height:1.3;font-weight:600;letter-spacing:-0.2px;overflow-wrap:anywhere}
.meta{margin:4px 0 0;font-size:13px;color:var(--muted)}
.meta span+span::before{content:"\\00B7";margin:0 0.45em}
.brand{margin-top:14px;font-size:13px;color:var(--muted)}
.brand p{margin:0}
.made{display:inline-flex;align-items:center;gap:8px}
.mark{width:20px;height:20px;flex:none;display:block}
.row1{display:flex;flex-wrap:wrap;align-items:center;justify-content:space-between;gap:4px 16px}
.row2{margin-top:2px;font-size:12px;color:rgba(154,159,168,0.8)}
.row2 a{color:var(--muted)}
.cta{display:inline-flex;gap:16px;align-items:baseline}
.cta[hidden]{display:none}
.cta a,.cta button{min-height:28px;display:inline-flex;align-items:center}
button.copy{appearance:none;border:0;background:none;padding:0;margin:0;font:inherit;color:inherit;cursor:pointer;display:inline-grid;transition:color 150ms ease-out}
button.copy:hover{color:var(--text)}
button.copy:active,.cta a:active{transform:scale(0.97)}
button.copy>span{grid-area:1/1}
button.copy .done{visibility:hidden}
button.copy[data-state=done] .idle{visibility:hidden}
button.copy[data-state=done] .done{visibility:visible;color:var(--text)}
.sr{position:absolute;width:1px;height:1px;overflow:hidden;clip:rect(0 0 0 0);white-space:nowrap}
section{margin-top:28px}
h2{margin:0 0 6px;font-size:12px;font-weight:600;color:var(--muted)}
ol{list-style:none;margin:0;padding:0}
.jump{appearance:none;border:0;background:none;color:var(--text);font:inherit;text-align:left;cursor:pointer;width:calc(100% + 20px);min-height:36px;display:grid;grid-template-columns:64px 1fr;gap:12px;align-items:baseline;padding:7px 10px;margin:0 -10px;border-radius:8px;transition:background-color 150ms ease-out}
.jump:hover{background:var(--surface)}
.jump:active{transform:scale(0.99)}
.jump .num{font-size:12.5px;color:var(--muted)}
.jump[aria-current=true] .num{color:var(--accent)}
.transcript .jump{font-size:14px;color:rgba(244,239,230,0.86)}
@media (max-width:600px){.stage{border-radius:10px;margin:0 -4px}.jump{grid-template-columns:52px 1fr}}
`;

function jumpList(heading: string, cls: string, items: { t: number; label: string }[]): string {
  if (items.length === 0) return "";
  const rows = items
    .map(
      (it) =>
        `<li><button type="button" class="jump" data-t="${it.t}"><span class="num">${formatDuration(it.t)}</span><span>${escapeHtml(it.label)}</span></button></li>`,
    )
    .join("");
  return `<section class="${cls}" aria-label="${heading}"><h2>${heading}</h2><ol>${rows}</ol></section>`;
}

function brandingFooter(m: ViewerModel): string {
  const t = TEXT[m.lang];
  const ref = tellRefUrl(m.tellSiteUrl);
  const cta = macCta(m);
  const mailto = `mailto:?subject=${encodeURIComponent(t.mailSubject)}&body=${encodeURIComponent(ref)}`;
  const refAttr = escapeHtml(ref);
  const genAi = t.genAiLead
    ? `\n<p class="row2">${t.genAiLead} <a href="${escapeHtml(m.genAiUrl)}">Generation AI</a></p>`
    : "";
  return `<footer class="brand">
<div class="row1">
<p><a class="made" href="${refAttr}">${TELL_MARK}<span>${t.line}</span></a></p>
<span class="cta" id="cta-mac"><a href="${escapeHtml(cta.href)}">${cta.label}</a></span>
<span class="cta" id="cta-other" hidden><a href="${escapeHtml(mailto)}">${t.sendLink}</a><button type="button" class="copy" id="copy" data-url="${refAttr}" data-ok="${escapeHtml(t.copiedStatus)}" data-fail="${escapeHtml(t.copyFailed)}"><span class="idle">${t.copy}</span><span class="done" aria-hidden="true">${t.copied}</span></button><span class="sr" role="status" id="copy-status"></span></span>
</div>${genAi}
</footer>`;
}

// Progressive enhancement: chapter jumps, active chapter, platform-aware CTA, copy feedback.
const SCRIPT_CORE = `(()=>{const v=document.querySelector("video"),b=[...document.querySelectorAll(".jump")];
b.forEach(x=>x.addEventListener("click",()=>{if(!v)return;v.currentTime=+x.dataset.t;v.play().catch(()=>{})}));
const ch=b.filter(x=>x.closest(".chapters"));if(v&&ch.length)v.addEventListener("timeupdate",()=>{let a=null;for(const x of ch)if(+x.dataset.t<=v.currentTime+0.25)a=x;ch.forEach(x=>x===a?x.setAttribute("aria-current","true"):x.removeAttribute("aria-current"))});`;

// Mac vs. other: the CTA "for Mac" only makes sense on a Mac. iPadOS Safari sends a Mac user agent
// ("Macintosh", platform "MacIntel"), so the UA alone cannot tell them apart. The touch check does:
// a desktop Mac reports navigator.maxTouchPoints = 0, a real iPad reports 5. The threshold is "> 1",
// not "> 0", so a Mac with a touch-emulating tool (e.g. Playwright hasTouch, which reports 1) still
// counts as Mac. Covered in worker.test.mjs ("SCRIPT_BRAND Mac vs iPad").
const SCRIPT_BRAND = `const n=navigator,ua=n.userAgent||"",p=(n.userAgentData&&n.userAgentData.platform)||n.platform||"";
const mac=/mac/i.test(p+" "+ua)&&!/iphone|ipad|ipod/i.test(ua)&&!(n.maxTouchPoints>1);
const cm=document.getElementById("cta-mac"),co=document.getElementById("cta-other");if(cm&&co){cm.hidden=!mac;co.hidden=mac}
const c=document.getElementById("copy"),st=document.getElementById("copy-status");
if(c)c.addEventListener("click",async()=>{try{await n.clipboard.writeText(c.dataset.url);c.dataset.state="done";st.textContent=c.dataset.ok}catch(e){st.textContent=c.dataset.fail}
clearTimeout(c._t);c._t=setTimeout(()=>{delete c.dataset.state;st.textContent=""},1800)});`;

export function renderViewerHtml(m: ViewerModel): string {
  const t = TEXT[m.lang];
  const fallbackTitle = m.showBranding ? t.brandedTitle : t.plainTitle;
  const title = (m.title && m.title.trim()) || fallbackTitle;
  const pageUrl = `${m.origin}/c/${encodeURIComponent(m.id)}`;
  const videoPath = `/c/${encodeURIComponent(m.id)}/video`;
  const posterPath = m.posterUrl ?? `/c/${encodeURIComponent(m.id)}/poster`;

  const metaParts: string[] = [];
  if (m.durationSeconds !== undefined) metaParts.push(`<span class="num">${formatDuration(m.durationSeconds)}</span>`);
  const dateLabel = m.recorded ? formatDate(m.recorded, m.lang) : undefined;
  if (dateLabel && m.recorded) metaParts.push(`<span><time datetime="${escapeHtml(m.recorded)}">${escapeHtml(dateLabel)}</time></span>`);

  const description = m.showBranding
    ? t.line
    : [m.durationSeconds !== undefined ? formatDuration(m.durationSeconds) : "", dateLabel ?? ""].filter(Boolean).join(" · ") || "Video";

  const og: string[] = [
    `<meta property="og:type" content="video.other">`,
    `<meta property="og:title" content="${escapeHtml(title)}">`,
    `<meta property="og:description" content="${escapeHtml(description)}">`,
    `<meta property="og:url" content="${escapeHtml(pageUrl)}">`,
    `<meta property="og:video" content="${escapeHtml(m.origin + videoPath)}">`,
    `<meta property="og:video:secure_url" content="${escapeHtml(m.origin + videoPath)}">`,
    `<meta property="og:video:type" content="${escapeHtml(m.videoType)}">`,
  ];
  if (m.width && m.height) {
    og.push(`<meta property="og:video:width" content="${m.width}">`, `<meta property="og:video:height" content="${m.height}">`);
  }
  if (m.showBranding) og.push(`<meta property="og:site_name" content="Tell">`);
  if (m.hasPoster) og.push(`<meta property="og:image" content="${escapeHtml(m.origin + posterPath)}">`);
  og.push(
    `<meta name="twitter:card" content="${m.hasPoster ? "summary_large_image" : "summary"}">`,
    `<meta name="twitter:title" content="${escapeHtml(title)}">`,
    `<meta name="twitter:description" content="${escapeHtml(description)}">`,
  );
  if (m.hasPoster) og.push(`<meta name="twitter:image" content="${escapeHtml(m.origin + posterPath)}">`);

  const ratioCss = m.width && m.height ? `.stage video{aspect-ratio:${m.width}/${m.height}}` : `.stage video{aspect-ratio:16/9}`;
  const posterAttr = ` poster="${escapeHtml(m.hasPoster ? posterPath : FALLBACK_POSTER)}"`;

  const chapters = jumpList(
    t.chapters,
    "chapters",
    m.chapters.map((c) => ({ t: c.t, label: c.title })),
  );
  const transcript = jumpList(
    t.transcript,
    "transcript",
    m.transcript.map((l) => ({ t: l.t, label: l.text })),
  );

  const script = SCRIPT_CORE + (m.showBranding ? SCRIPT_BRAND : "") + "})();";

  return `<!doctype html>
<html lang="${m.lang}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<meta name="robots" content="noindex">
<meta name="theme-color" content="#0B0C10">
<title>${escapeHtml(title)}</title>
<link rel="icon" href="data:,">
${og.join("\n")}
<style nonce="${m.nonce}">${BASE_CSS}${VIEWER_CSS}${ratioCss}</style>
</head>
<body>
<main>
<div class="stage"><video controls playsinline preload="metadata"${posterAttr}><source src="${videoPath}" type="${escapeHtml(m.videoType)}">${t.noVideo} <a href="${videoPath}">${t.openVideo}</a></video></div>
<h1>${escapeHtml(title)}</h1>
${metaParts.length ? `<p class="meta">${metaParts.join("")}</p>` : ""}
${m.showBranding ? brandingFooter(m) : ""}
${chapters}
${transcript}
</main>
<script nonce="${m.nonce}">${script}</script>
</body>
</html>`;
}

export function renderMessageHtml(opts: {
  lang: Lang;
  heading: string;
  line: string;
  nonce: string;
  showBranding: boolean;
  tellSiteUrl: string;
}): string {
  const site = escapeHtml(opts.tellSiteUrl);
  return `<!doctype html>
<html lang="${opts.lang}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="robots" content="noindex">
<meta name="theme-color" content="#0B0C10">
<title>${escapeHtml(opts.heading)}</title>
<link rel="icon" href="data:,">
<style nonce="${opts.nonce}">${BASE_CSS}
main{max-width:520px;padding-top:22svh}
h1{margin:0;font-size:20px;font-weight:600;letter-spacing:-0.2px}
p{margin:6px 0 0;color:var(--muted);font-size:14px}
.home{display:inline-block;margin-top:20px;font-size:13px;color:var(--muted)}
</style>
</head>
<body>
<main>
<h1>${escapeHtml(opts.heading)}</h1>
<p>${escapeHtml(opts.line)}</p>
${opts.showBranding ? `<a class="home" href="${site}">${TEXT[opts.lang].home}</a>` : ""}
</main>
</body>
</html>`;
}
