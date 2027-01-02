"use strict";
/* ---------- Basics ---------- */
const TOKEN = document.querySelector('meta[name="tell-token"]')?.content || "";
const $ = (s, r = document) => r.querySelector(s);
const $$ = (s, r = document) => [...r.querySelectorAll(s)];
/* „Bewegung reduzieren“ gilt sofort, auch wenn es bei offenem Fenster umgestellt wird */
const motionMQ = matchMedia("(prefers-reduced-motion: reduce)");
let REDUCED = motionMQ.matches;
motionMQ.addEventListener("change", e => { REDUCED = e.matches; });
const withToken = u => {
  if (!u?.startsWith("/api/")) return null;
  return TOKEN ? `${u}${u.includes("?") ? "&" : "?"}token=${encodeURIComponent(TOKEN)}` : u;
};
/* Rust liefert teils snake_case (serde), die Oberfläche spricht camelCase: beides lesen */
const pick = (o, ...keys) => { if (!o) return undefined; for (const k of keys) if (o[k] !== undefined && o[k] !== null) return o[k]; return undefined; };

const ICONS = {
  clock: '<circle cx="12" cy="12" r="8.5"/><path d="M12 7.5V12l3 2"/>',
  people: '<circle cx="9" cy="8" r="3.2"/><path d="M3.5 19.5c.6-3.3 2.8-5.2 5.5-5.2s4.9 1.9 5.5 5.2"/><path d="M15.6 5.1a3.1 3.1 0 0 1 0 5.8M17.6 14.6c1.6.7 2.6 2.3 2.9 4.9"/>',
  clip: '<rect x="3" y="6" width="13" height="12" rx="2.2"/><path d="M16 10.5l5-3v9l-5-3"/>',
  book: '<path d="M5 18.5V5.5A2.5 2.5 0 0 1 7.5 3H19v14H7.5A2.5 2.5 0 0 0 5 19.5 1.5 1.5 0 0 0 6.5 21H19"/><path d="M9 7.5h6"/>',
  devices: '<rect x="2.5" y="5" width="13" height="9.5" rx="1.6"/><path d="M1.5 17.5h11"/><rect x="17" y="8.5" width="5" height="11" rx="1.3"/>',
  gear: '<circle cx="12" cy="12" r="3.3"/><path d="M10 2.5h4l.6 2.3 1.8.8 2.1-1.1 2.9 2.9-1.1 2.1.7 1.7 2 .6v3.7l-2 .6-.7 1.8 1.1 2.1-2.9 2.8-2.1-1.1-1.8.8-.6 2.1h-4l-.6-2.1-1.8-.8-2.1 1.1L2.6 20l1.1-2.1-.7-1.8-2-.6v-3.7l2-.6.7-1.7-1.1-2.1 2.9-2.9 2.1 1.1 1.8-.8Z" transform="translate(1.7 .36) scale(.86)"/>',
  plus: '<path d="M5 12h14M12 5v14"/>',
  copy: '<rect x="8.5" y="8.5" width="11.5" height="11.5" rx="2"/><path d="M15.5 8.5V6a2 2 0 0 0-2-2H6a2 2 0 0 0-2 2v7.5a2 2 0 0 0 2 2h2.5"/>',
  pencil: '<path d="M14.5 5.5l4 4M4.5 19.5l1-4.5L16 4.5a1.4 1.4 0 0 1 2 0l1.5 1.5a1.4 1.4 0 0 1 0 2L9 18.5z"/>',
  check: '<path d="M5 12.5l4.5 4.5L19 7.5"/>',
  trash: '<path d="M4.5 7h15M10 11v5.5M14 11v5.5M6.5 7l.9 11.2A2 2 0 0 0 9.4 20h5.2a2 2 0 0 0 2-1.8L17.5 7M9.5 7V4.5h5V7"/>',
  search: '<circle cx="11" cy="11" r="6.5"/><path d="M20 20l-4.2-4.2"/>',
  back: '<path d="M14.5 5.5L8 12l6.5 6.5"/>',
  down: '<path d="M6.5 9.5l5.5 5.5 5.5-5.5"/>',
  monitor: '<rect x="3" y="4" width="18" height="12" rx="1.8"/><path d="M8.5 20h7M12 16v4"/>',
  window: '<rect x="3" y="4.5" width="18" height="15" rx="2"/><path d="M3 9h18"/>',
  app: '<rect x="4" y="4" width="16" height="16" rx="4"/><path d="M4 9h16"/>',
  lock: '<rect x="5" y="10.5" width="14" height="10" rx="2"/><path d="M8.5 10.5V8a3.5 3.5 0 0 1 7 0v2.5"/>',
  x: '<path d="M6.5 6.5l11 11M17.5 6.5l-11 11"/>',
  tray: '<path d="M12 3.5v10M8 10l4 4 4-4"/><path d="M4 14.5v3a2.5 2.5 0 0 0 2.5 2.5h11a2.5 2.5 0 0 0 2.5-2.5v-3"/>',
  sync: '<path d="M19.5 12a7.5 7.5 0 0 1-13 5.1M4.5 12a7.5 7.5 0 0 1 13-5.1"/><path d="M17.5 3.5v3.5H14M6.5 20.5V17H10"/>',
  link: '<path d="M10 14a4 4 0 0 0 5.7 0l3-3a4 4 0 1 0-5.7-5.7l-1 1"/><path d="M14 10a4 4 0 0 0-5.7 0l-3 3a4 4 0 1 0 5.7 5.7l1-1"/>',
  mic: '<rect x="9" y="3" width="6" height="11" rx="3"/><path d="M5.5 11a6.5 6.5 0 0 0 13 0M12 17.5V21"/>',
  camera: '<path d="M4 8.5A1.5 1.5 0 0 1 5.5 7h2l1.5-2h6l1.5 2h2A1.5 1.5 0 0 1 20 8.5v9a1.5 1.5 0 0 1-1.5 1.5h-13A1.5 1.5 0 0 1 4 17.5z"/><circle cx="12" cy="13" r="3.3"/>',
  message: '<path d="M4.5 5h15v10.5H10L5.5 19.5V15.5h-1z"/>',
  warn: '<path d="M12 4.5l8.5 15h-17z"/><path d="M12 10v4M12 17h.01"/>',
  sidebar: '<rect x="3" y="4.5" width="18" height="15" rx="2"/><path d="M15 4.5v15"/>',
  quote: '<path fill="currentColor" stroke="none" d="M10.2 6.2C6.9 7 5 9.4 5 12.8V18h5.2v-5.2H7.6c.1-2 1.1-3.3 3-4zM19.2 6.2C15.9 7 14 9.4 14 12.8V18h5.2v-5.2h-2.6c.1-2 1.1-3.3 3-4z"/>',
  keyboard: '<rect x="2.5" y="6" width="19" height="12" rx="2"/><path d="M6 10h.01M9.5 10h.01M13 10h.01M16.5 10h.01M7 14h10"/>',
  mouse: '<rect x="6.5" y="3" width="11" height="18" rx="5.5"/><path d="M12 7v3"/>',
  agent: '<path d="M8 9l-3 3 3 3M16 9l3 3-3 3M13.5 6.5l-3 11"/>',
  wave: '<path d="M4 10v4M8 7v10M12 4v16M16 8v8M20 11v2"/>',
  play: '<path d="M8 5.5v13l11-6.5z"/>',
  heart: '<path d="M12 20 4.3 12.5C-1 7.1 6 0 12 6.4 18 0 25 7.1 19.7 12.5Z"/>',
  arrowRight: '<path d="M5 12h13M13 6l6 6-6 6"/>',
  more: '<g fill="currentColor" stroke="none"><circle cx="5.5" cy="12" r="1.6"/><circle cx="12" cy="12" r="1.6"/><circle cx="18.5" cy="12" r="1.6"/></g>',
  sliders: '<path d="M4 7h9M17 7h3M4 12h3M11 12h9M4 17h11M19 17h1"/><circle cx="15" cy="7" r="2"/><circle cx="9" cy="12" r="2"/><circle cx="17" cy="17" r="2"/>',
};
const ic = (n, cls = "") => `<svg class="i ${cls}" viewBox="0 0 24 24" aria-hidden="true">${ICONS[n] || ""}</svg>`;

function el(tag, attrs, ...kids) {
  const n = document.createElement(tag);
  if (attrs) for (const [k, v] of Object.entries(attrs)) {
    if (v == null || v === false) continue;
    if (k === "class") n.className = v;
    else if (k === "html") n.innerHTML = v;
    else if (k === "text") n.textContent = v;
    else if (k.startsWith("on")) n.addEventListener(k.slice(2), v);
    else n.setAttribute(k, v === true ? "" : v);
  }
  for (const c of kids.flat()) if (c != null && c !== false) n.append(c.nodeType ? c : document.createTextNode(String(c)));
  return n;
}
const iconNode = (n, cls) => { const t = document.createElement("template"); t.innerHTML = ic(n, cls); return t.content.firstChild; };
const iconBtn = (icon, label, onclick, cls = "") => { const b = el("button", { type: "button", class: "icon-btn " + cls, "aria-label": label, title: label, onclick }); b.innerHTML = ic(icon); return b; };
const btnI = (icon, label, cls, onclick) => { const b = el("button", { type: "button", class: "btn " + (cls || ""), onclick }); b.innerHTML = icon ? ic(icon) : ""; b.append(label); return b; };

/* Ruhiges „…“-Menü im Seitenkopf. Einträge: `{ icon, label, cls, onclick }`. Sie bleiben im Dokument, `hidden` blendet
   einen aus; ohne sichtbaren Eintrag verschwindet der Knopf (`refresh`). */
function moreMenu(items) {
  const list = el("div", { class: "menu", role: "menu", "aria-label": "Weitere Aktionen", hidden: true });
  const open = iconBtn("more", "Weitere Aktionen", () => show(list.hidden), "more-btn");
  const box = el("div", { class: "more" }, open, list);
  const shown = () => $$("[role=menuitem]", list).filter(b => !b.hidden && !b.disabled);
  let away = null;
  function show(on) {
    list.hidden = !on;
    open.setAttribute("aria-expanded", String(on));
    away?.abort(); away = null;
    if (!on) return;
    away = new AbortController();
    addEventListener("pointerdown", e => { if (!box.contains(e.target)) show(false); }, { capture: true, signal: away.signal });
    shown()[0]?.focus({ preventScroll: true });
  }
  open.setAttribute("aria-haspopup", "menu");
  open.setAttribute("aria-expanded", "false");
  for (const { icon, label, cls, onclick } of items) {
    const b = btnI(icon, label, cls, e => { show(false); open.focus({ preventScroll: true }); onclick(e); });
    b.className = "menu-item " + (cls || "");
    b.setAttribute("role", "menuitem"); b.tabIndex = -1;
    list.append(b);
  }
  box.addEventListener("keydown", e => {
    if (list.hidden) { if (e.key === "ArrowDown") { e.preventDefault(); show(true); } return; }
    const all = shown(), i = all.indexOf(document.activeElement);
    if (e.key === "Escape") { e.preventDefault(); e.stopPropagation(); show(false); open.focus(); return; }
    if (e.key === "Tab") { show(false); return; }
    const next = { ArrowDown: i + 1, ArrowUp: i - 1, Home: 0, End: all.length - 1 }[e.key];
    if (next === undefined || !all.length) return;
    e.preventDefault();
    all[(next + all.length) % all.length].focus();
  });
  box.refresh = () => { box.hidden = !$$("[role=menuitem]", list).some(b => !b.hidden); if (box.hidden) show(false); };
  box.refresh();
  return box;
}

/* Tell-Zeichen einfarbig (design/tell-mark/C/24plus-mono.svg), für ruhige Leer- und Dankseiten */
let signets = 0;
function signet() {
  const id = "signet" + ++signets, t = document.createElement("template");
  t.innerHTML = `<svg class="signet" viewBox="0 0 32 32" fill="currentColor" aria-hidden="true"><defs><clipPath id="${id}"><path d="M-32 -15.3 L47.3 64 H-32 Z M-16.7 -32 H64 V48.7 Z"/></clipPath></defs><g clip-path="url(#${id})"><path fill-rule="evenodd" d="M31.85 .15 L29.6 8.3 L28.4 5 L6 27.4 Q6 30.4 2.95 31.85 L3.45 28.55 L.15 29.05 Q1.6 26 4.6 26 L27 3.6 L23.7 2.4 Z M26.8 3.1 L30.25 1.75 L28.2 3.95 Z"/></g><path d="M14.5 8.35 C13.8 5.4 15.9 2.1 19.15 1.1 L20 3.6 Q16.55 5.1 16.5 8.35 Q15.5 8.8 14.5 8.35 Z"/><path fill-rule="evenodd" d="M15.5 10.4 C13.75 10.4 12.85 8.55 10.75 8.55 C7.4 8.55 5 11.5 5.25 15.7 C5.5 20.25 9.35 26.6 12.65 26.6 C13.85 26.6 14.45 25.8 15.5 25.8 C16.55 25.8 17.15 26.6 18.35 26.6 C21.65 26.6 25.5 20.25 25.75 15.7 C26 11.5 23.6 8.55 20.25 8.55 C18.15 8.55 17.25 10.4 15.5 10.4 Z M8 16.9 C7.15 14.35 8.25 11.25 10.9 11.25 C12.1 11.25 12.36 12.5 11.28 12.86 Q9.42 13.52 8.8 16.8 Q8.45 17.7 8 16.9 Z"/></svg>`;
  return t.content.firstChild;
}

/* App-Icon der Ziel-App (gecacht vom Backend), sonst ruhiges monochromes Fenster-Symbol */
function appIcon(key, title, cls = "h-app") {
  const box = el("span", { class: cls, title: title || null });
  if (key) {
    const img = el("img", { alt: "", src: withToken(`/api/icons/${encodeURIComponent(key)}`), loading: "lazy", decoding: "async", width: "18", height: "18" });
    img.addEventListener("error", () => { box.innerHTML = ic("app"); }, { once: true });
    box.append(img);
  } else box.innerHTML = ic("app");
  return box;
}

/* ---------- API ---------- */
let offline = false;
// `ctl.signal` bricht zusätzlich ab; `ctl.quiet` lässt den Offline-Hinweis dem Aufrufer (nur der jüngste Status setzt ihn)
async function api(method, path, body, ctl = {}) {
  const opts = { method, headers: { "X-Tell-Token": TOKEN } };
  // Kein Lesezugriff darf ewig hängen: sonst bleiben Statusschleife und Anzeige („Wandle um …“) stehen.
  if (method === "PUT" && path.endsWith("/notes")) opts.signal = AbortSignal.timeout(2500);
  else if (method === "GET") opts.signal = AbortSignal.timeout(15000);
  if (ctl.timeoutMs) opts.signal = AbortSignal.timeout(ctl.timeoutMs);
  if (ctl.signal) opts.signal = opts.signal ? AbortSignal.any([opts.signal, ctl.signal]) : ctl.signal;
  // `ctl.raw`: Datei/Blob unverändert als Body (Datei-Upload), sonst JSON
  if (ctl.raw) { opts.headers["Content-Type"] = "application/octet-stream"; opts.body = ctl.raw; }
  else if (body !== undefined) { opts.headers["Content-Type"] = "application/json"; opts.body = JSON.stringify(body); }
  let res;
  try { res = await fetch(path, opts); }
  catch (e) { if (!ctl.quiet) setOffline(true); const x = new Error("Tell antwortet gerade nicht."); x.status = 0; throw x; }
  if (!ctl.quiet) setOffline(false);
  let data = null;
  try { data = await res.json(); } catch {}
  if (!res.ok || (data && data.ok === false)) {
    // Der Loopback-Server kennt evtl. nur GET/POST/DELETE: PUT/PATCH einmal als POST wiederholen
    if ((method === "PUT" || method === "PATCH") && (res.status === 405 || (res.status === 400 && /invalid request|ungültige anfrage/i.test(data?.error || "")))) return api("POST", path, body);
    const x = new Error((data && (data.error || data.message)) || "Das hat nicht geklappt."); x.status = res.status; x.data = data; throw x;
  }
  return data || { ok: true };
}
const GET = p => api("GET", p), POST = (p, b) => api("POST", p, b ?? {}), DEL = (p, b) => api("DELETE", p, b), PUT = (p, b) => api("PUT", p, b), PATCH = (p, b) => api("PATCH", p, b);
function setOffline(v) {
  if (v === offline) return; offline = v;
  const b = $("#offline");
  if (v && !b) document.body.append(el("div", { id: "offline", class: "offline", role: "alert", text: "Tell antwortet gerade nicht. Versuche es gleich wieder." }));
  if (!v && b) b.remove();
}

/* ---------- Helpers ---------- */
let toastT;
function toast(msg, kind = "ok") {
  const t = $("#toast");
  t.className = "toast" + (kind === "err" ? " err" : "");
  t.innerHTML = ic(kind === "err" ? "warn" : "check");
  t.append(msg);
  requestAnimationFrame(() => t.classList.add("show"));
  clearTimeout(toastT); toastT = setTimeout(() => t.classList.remove("show"), 2200);
}
const fail = e => toast(e?.message || "Das hat nicht geklappt.", "err");

function toDate(ts) {
  if (ts == null || ts === "") return null;
  if (typeof ts === "number") return new Date(ts < 1e12 ? ts * 1000 : ts);
  const d = new Date(ts); return isNaN(d) ? null : d;
}
const pad = n => String(n).padStart(2, "0");
const fmtTime = d => d ? `${pad(d.getHours())}:${pad(d.getMinutes())}` : "";
function dayLabel(d) {
  if (!d) return "Früher";
  const a = new Date(d); a.setHours(0, 0, 0, 0);
  const t = new Date(); t.setHours(0, 0, 0, 0);
  const diff = Math.round((t - a) / 864e5);
  if (diff === 0) return "Heute";
  if (diff === 1) return "Gestern";
  return d.toLocaleDateString("de-DE", { weekday: "long", day: "numeric", month: "long" });
}
const fmtDate = d => d ? d.toLocaleDateString("de-DE", { day: "numeric", month: "short" }) + ", " + fmtTime(d) : "";
function fmtClock(sec) {
  sec = Math.max(0, Math.floor(sec || 0));
  const h = Math.floor(sec / 3600), m = Math.floor(sec % 3600 / 60), s = sec % 60;
  return h ? `${h}:${pad(m)}:${pad(s)}` : `${pad(m)}:${pad(s)}`;
}
const fmtShort = sec => { sec = Math.max(0, Math.round(sec || 0)); return `${Math.floor(sec / 60)}:${pad(sec % 60)}`; };
function fmtDur(sec) {
  sec = Math.round(sec || 0);
  if (sec < 60) return `${sec} s`;
  const m = Math.round(sec / 60);
  return m < 60 ? `${m} min` : `${Math.floor(m / 60)} h ${pad(m % 60)} min`;
}
function relTime(d) {
  if (!d) return "noch nie";
  const s = (Date.now() - d) / 1000;
  if (s < 50) return "gerade eben";
  if (s < 3600) return `vor ${Math.round(s / 60)} Min.`;
  if (s < 86400) return `vor ${Math.round(s / 3600)} Std.`;
  if (s < 2 * 86400) return `gestern, ${fmtTime(d)}`;
  return fmtDate(d);
}
const plural = (n, one, many) => `${n} ${n === 1 ? one : many}`;

/* Umlaut-tolerant: „Müller“ findet „muller“ und „mueller“ */
const strip = s => s.toLowerCase().replace(/ß/g, "ss").normalize("NFD").replace(/[̀-ͯ]/g, "");
const expand = s => s.toLowerCase().replace(/ä/g, "ae").replace(/ö/g, "oe").replace(/ü/g, "ue").replace(/ß/g, "ss").normalize("NFD").replace(/[̀-ͯ]/g, "");
function matches(text, q) {
  if (!q) return true;
  const t1 = strip(text), t2 = expand(text), q1 = strip(q), q2 = expand(q);
  return t1.includes(q1) || t2.includes(q2) || t2.includes(q1);
}
function foldMap(text, fn) { const map = []; let out = ""; for (let i = 0; i < text.length; i++) for (const c of fn(text[i])) { out += c; map.push(i); } return [out, map]; }
/* Erster Treffer als [start, end] in UTF-16 (wie matchUtf16 vom Backend) */
function findRange(text, q) {
  if (!q) return null;
  for (const [tf, qf] of [[strip, strip], [expand, expand], [expand, strip]]) {
    const [folded, map] = foldMap(text, tf), needle = qf(q);
    const idx = needle ? folded.indexOf(needle) : -1;
    if (idx >= 0) return [map[idx], map[idx + needle.length - 1] + 1];
  }
  return null;
}

async function copyText(s) {
  try { await navigator.clipboard.writeText(s); return true; }
  catch {
    const ta = el("textarea", { style: "position:fixed;opacity:0" }); ta.value = s; document.body.append(ta); ta.select();
    let ok = false; try { ok = document.execCommand("copy"); } catch {} ta.remove(); return ok;
  }
}
function flashCopied(btn, label = "Kopiert") {
  if (btn._prev == null) btn._prev = btn.innerHTML;
  const isIcon = btn.classList.contains("icon-btn");
  btn.classList.add("copied");
  btn.innerHTML = ic("check") + (isIcon ? "" : label);
  clearTimeout(btn._t);
  btn._t = setTimeout(() => { btn.innerHTML = btn._prev; btn._prev = null; btn.classList.remove("copied"); }, 1800);
}

function seg(options, value, onChange, label, cls = "") {
  const isTabs = /\btabs\b/.test(cls);
  const attr = isTabs ? "aria-selected" : "aria-pressed";
  const wrap = el("div", { class: "seg " + cls, role: isTabs ? "tablist" : "group", "aria-label": label });
  const pill = el("span", { class: "pill", "aria-hidden": "true" });
  wrap.append(pill);
  const btns = options.map(([v, text]) => el("button", {
    type: "button",
    role: isTabs ? "tab" : null,
    [attr]: String(v === value),
    tabindex: isTabs ? (v === value ? "0" : "-1") : null,
    "data-label": text,
    "data-v": v,
    onclick: () => set(v, true),
  }, text));
  wrap.append(...btns);
  if (isTabs) {
    wrap.addEventListener("keydown", e => {
      const cur = btns.findIndex(b => b.getAttribute(attr) === "true");
      let next = cur;
      if (e.key === "ArrowRight") next = (cur + 1) % btns.length;
      else if (e.key === "ArrowLeft") next = (cur - 1 + btns.length) % btns.length;
      else if (e.key === "Home") next = 0;
      else if (e.key === "End") next = btns.length - 1;
      else return;
      e.preventDefault();
      btns[next].focus();
      set(options[next][0], true);
    });
  }
  function place() {
    const b = btns.find(b => b.getAttribute(attr) === "true");
    if (!b) { pill.style.opacity = "0"; return; }
    pill.style.opacity = "1"; pill.style.width = b.offsetWidth + "px"; pill.style.transform = `translateX(${b.offsetLeft - 3}px)`;
  }
  function set(v, user) {
    if (user && wrap.dataset.disabled) return;
    btns.forEach((b, i) => {
      const on = options[i][0] === v;
      b.setAttribute(attr, String(on));
      if (isTabs) b.tabIndex = on ? 0 : -1;
    });
    place(); if (user) onChange(v);
  }
  requestAnimationFrame(() => { pill.style.transition = "none"; place(); requestAnimationFrame(() => pill.style.transition = ""); });
  new ResizeObserver(place).observe(wrap);
  wrap.set = set;
  return wrap;
}
function switchEl(on, onChange, label, disabled) {
  const b = el("button", { type: "button", class: "switch", role: "switch", "aria-checked": String(!!on), "aria-label": label, disabled: disabled || null });
  b.addEventListener("click", () => { const v = b.getAttribute("aria-checked") !== "true"; b.setAttribute("aria-checked", String(v)); onChange(v, b); });
  return b;
}
function accordion(title, body, hint, open = false) {
  const id = "acc" + Math.random().toString(36).slice(2, 8);
  const btn = el("button", { type: "button", class: "disclose", "aria-expanded": String(open), "aria-controls": id }, title, hint ? el("span", { class: "hint" }, hint) : null);
  btn.append(iconNode("down"));
  const panel = el("div", { class: "acc" + (open ? " open" : ""), id }, el("div", null, body));
  btn.addEventListener("click", () => { const o = btn.getAttribute("aria-expanded") !== "true"; btn.setAttribute("aria-expanded", String(o)); panel.classList.toggle("open", o); });
  return [btn, panel];
}
function confirmDialog({ title, body, confirm, danger }) {
  return new Promise(res => {
    const d = el("dialog", { "aria-labelledby": "cdT" });
    const ok = el("button", { class: "btn " + (danger ? "danger" : "primary"), type: "button" }, confirm);
    d.append(
      el("div", { class: "dlg-h" }, el("div", null, el("h2", { id: "cdT" }, title), body ? el("p", null, body) : null)),
      el("div", { class: "dlg-f" }, el("button", { class: "btn ghost", type: "button", onclick: () => d.close("no") }, "Abbrechen"), ok));
    ok.onclick = () => d.close("yes");
    d.addEventListener("close", () => { res(d.returnValue === "yes"); d.remove(); });
    document.body.append(d); d.showModal(); ok.focus();
  });
}
function emptyState(icon, t, s, action) {
  const n = el("div", { class: "empty" }); n.innerHTML = ic(icon); n.append(el("div", { class: "t" }, t), s ? el("div", { class: "s" }, s) : "", action || ""); return n;
}
function backHead(title, to, label) {
  const b = el("button", { class: "back", type: "button", "aria-label": label || "Zurück", onclick: () => go(to) }); b.innerHTML = ic("back");
  return el("div", { class: "head" }, b, el("div", { class: "grow" }, el("h1", null, title)));
}
const row = (t, s, ...ctl) => el("div", { class: "row" }, el("div", { class: "lab" }, el("div", { class: "t" }, t), s ? (s.nodeType ? s : el("div", { class: "s" }, s)) : null), ctl.length ? el("div", { class: "ctl" }, ...ctl) : null);
const selectEl = (opts, val, label, on) => { const s = el("select", { class: "field", "aria-label": label }); opts.forEach(([v, t]) => s.append(el("option", { value: v, selected: v === val || null }, t))); s.onchange = () => on(s.value); return s; };

/* ---------- Theme ---------- */
const THEMES = [["system", "System"], ["light", "Hell"], ["dark", "Dunkel"]];
const darkMQ = matchMedia("(prefers-color-scheme: light)");
let themePref = (() => { try { return localStorage.getItem("tell-theme") || "system"; } catch { return "system"; } })();
function applyTheme(pref) {
  if (pref) themePref = THEMES.some(t => t[0] === pref) ? pref : "system";
  const t = themePref === "system" ? (darkMQ.matches ? "light" : "dark") : themePref;
  document.documentElement.dataset.theme = t;
  try { localStorage.setItem("tell-theme", themePref); } catch {}
}
darkMQ.addEventListener("change", () => applyTheme());

/* ---------- State ---------- */
const S = { status: null, config: null, page: "verlauf", sub: null, query: {}, flash: null };
const PAGES = [
  ["verlauf", "Verlauf", "clock"],
  ["meetings", "Meetings", "people"],
  ["clips", "Videos", "clip"],
  ["woerter", "Wörter", "book"],
];
/* Auslöser: Tastatur-Einzeltasten und Maustasten (tell_core::platform::chord) */
const TRIGGERS = [
  ["rightalt", "AltGr", "keyboard"], ["rightctrl", "Rechte Strg", "keyboard"],
  ["mouse4", "Maustaste 4 (Zurück)", "mouse"], ["mouse5", "Maustaste 5 (Vor)", "mouse"], ["mouse3", "Mittlere Maustaste", "mouse"],
];
const KEYNAMES = { rightalt: "AltGr", rightctrl: "Rechte Strg", rightshift: "Rechte Umschalt", capslock: "Feststelltaste", ctrl: "Strg", shift: "Umschalt", alt: "Alt", win: "Win", space: "Leertaste", mouse3: "Mittlere Maustaste", mouse4: "Maustaste 4", mouse5: "Maustaste 5", pause: "Pause", enter: "Eingabe", tab: "Tab" };
const hotkeyName = k => String(k || "rightalt").split("+").map(p => KEYNAMES[p] || (p.length === 1 ? p.toUpperCase() : p.toUpperCase())).join(" + ");
/* Kurzanleitung unter „Bereit“ je Tastenmodus (unbekannt wie der Kern: Automatisch) */
const readyHint = (k, mode) => `${hotkeyName(k)} ${mode === "toggle" ? "zum Starten/Stoppen" : mode === "hold" ? "halten und sprechen" : "tippen oder halten"}`;
/* Diktieren je Tastenmodus: [Taste bedienen, Diktat beenden] */
const dictateHint = mode => mode === "toggle" ? ["tippen", "Nochmal tippen, um einzufügen"]
  : mode === "hold" ? ["halten", "Loslassen, um einzufügen"] : ["tippen oder halten", "Loslassen oder nochmal tippen"];
const STYLES = [["auto", "Automatisch"], ["light", "Nur Satzzeichen"], ["raw", "Wörtlich"]];
/* Tastenmodus wie in Tell Mac: [Wert, Name, Erklärung, Kurzanleitung unter „Taste zum Diktieren“] */
const ACTIVATION_MODES = [
  ["auto", "Automatisch", "Kurz tippen startet und stoppt, gedrückt halten diktiert sofort.", "Tippen oder halten, sprechen."],
  ["toggle", "Umschalten", "Einmal tippen startet, nochmal tippen stoppt.", "Tippen, sprechen, nochmal tippen."],
  ["hold", "Gedrückt halten", "Diktiert nur, solange die Taste gehalten wird.", "Halten, sprechen, loslassen."],
];
const activationMode = v => ACTIVATION_MODES.find(m => m[0] === v) || ACTIVATION_MODES[0];

/* ---------- Plattform-Fähigkeiten (/api/status.capabilities) ---------- */
function platformCaps() {
  const c = S.status?.capabilities || {};
  const platform = c.platform || S.status?.platform || "windows";
  const win = platform === "windows";
  return {
    platform,
    meetings: c.meetings ?? win,
    clips: c.clips ?? win,
    sync: c.sync ?? win,
    mics: c.mics ?? win,
    autostart: c.autostart ?? win,
    updates: c.updates ?? win,
    feedback: c.feedback ?? win,
    pill: c.pill ?? win,
    agentShots: win,   // App-Shots in Coding-Agents einfügen und der Obsidian-Look: nur Windows
  };
}
const visiblePages = () => {
  const c = platformCaps();
  return PAGES.filter(([id]) => id === "meetings" ? c.meetings : id === "clips" ? c.clips : true);
};

/* ---------- Navigation ---------- */
function buildNav() {
  const nav = $("#nav"), foot = $("#navFoot");
  visiblePages().forEach(([id, label, icon], i) => nav.append(navLink(id, label, icon, `Strg ${i + 1}`)));
  foot.append(navLink("einstellungen", "Einstellungen", "gear", "Strg ,"));
  const f = $("#findBtn"); f.innerHTML = ic("search"); f.append(el("span", null, "Suchen"), el("kbd", null, "Strg K"));
  f.onclick = openSearch;
}
function navLink(id, label, icon, kbd) {
  const a = el("a", { href: "#/" + id, "data-id": id, title: label, "aria-label": label });
  a.innerHTML = ic(icon);
  a.append(el("span", null, label), el("span", { class: "kbd" }, kbd));
  return a;
}
function placeIndicator() {
  for (const [wrap, ind] of [[$("#nav"), $("#navInd")], [$("#navFoot"), $("#navIndFoot")]]) {
    const a = $(`a[data-id="${S.page}"]`, wrap);
    $$("a", wrap).forEach(x => x === a ? x.setAttribute("aria-current", "page") : x.removeAttribute("aria-current"));
    if (a) { ind.style.opacity = "1"; ind.style.transform = `translateY(${a.offsetTop}px)`; }
    else ind.style.opacity = "0";
  }
}
function go(hash) { if (location.hash === hash) route(); else location.hash = hash; }
function route() {
  const raw = location.hash.replace(/^#\/?/, "");
  const [path, qs = ""] = raw.split("?");
  let [page = "verlauf", sub = null] = path.split("/");
  /* Geräte-Sync lebt in den Einstellungen (Allgemein › Geräte-Sync); alte Links auf #/sync führen dorthin */
  if (page === "sync") { history.replaceState(null, "", "#/einstellungen/sync"); page = "einstellungen"; sub = "sync"; }
  const valid = [...visiblePages().map(p => p[0]), "einstellungen"];
  S.page = valid.includes(page) ? page : "verlauf"; S.sub = sub ? decodeURIComponent(sub) : null;
  S.query = Object.fromEntries(new URLSearchParams(qs));
  placeIndicator();
  stopPagePolls();
  $$("dialog[open]").forEach(d => d.close());
  const view = $("#view"); view.replaceChildren();
  const page_ = el("div", { class: "page" }); view.append(page_);
  $("#scroll").scrollTop = 0;
  const loaded = ({ verlauf: pageVerlauf, meetings: pageMeetings, clips: pageClips, woerter: pageWoerter, einstellungen: pageSettings })[S.page](page_);
  paintScrollFade();
  if (S.page === "einstellungen" && S.sub === "feedback" && platformCaps().feedback) openFeedback();
  return loaded;
}
addEventListener("hashchange", route);
/* Scroll-Kante wie auf dem Mac: 18 px weiche Maske oben (sobald gescrollt) und unten (solange mehr folgt), nie ein Farbband */
function paintScrollFade() {
  const s = $("#scroll");
  s.classList.toggle("fade-top", s.scrollTop > 2);
  s.classList.toggle("fade-bottom", Math.ceil(s.scrollTop + s.clientHeight) < s.scrollHeight - 1);
}
$("#scroll").addEventListener("scroll", paintScrollFade, { passive: true });
new ResizeObserver(paintScrollFade).observe($("#view"));
new ResizeObserver(paintScrollFade).observe($("#scroll"));
addEventListener("keydown", e => {
  const mod = (e.ctrlKey || e.metaKey) && !e.altKey;
  if (mod && e.key.toLowerCase() === "p" && $(".meeting-locked")) { e.preventDefault(); return; }
  if (mod && (e.key === "k" || e.key === "K")) { e.preventDefault(); if ($(".cmdk")) closeSearch(); else if (!$(".ob") && !$("dialog[open]")) openSearch(); return; }
  if (!mod || $("dialog[open]") || $(".ob") || $(".cmdk")) return;
  const pages = visiblePages();
  if (e.key >= "1" && e.key <= String(pages.length)) { go("#/" + pages[+e.key - 1][0]); e.preventDefault(); }
  if (e.key === ",") { go("#/einstellungen"); e.preventDefault(); }
  if ((e.key === "f" || e.key === "F") && $(".set-search")) { $(".set-search").focus(); $(".set-search").select(); e.preventDefault(); }
  if ((e.key === "n" || e.key === "N") && S.page === "meetings" && !S.status?.meetingActive) { go("#/meetings/neu"); e.preventDefault(); }
});

const polls = [];
function poll(fn, ms) { let alive = true; const id = { stop: () => alive = false }; (async function loop() { while (alive) { await new Promise(r => setTimeout(r, ms)); if (!alive) break; if (document.hidden) continue; try { await fn(); } catch {} } })(); polls.push(id); return id; }
function stopPagePolls() { while (polls.length) polls.pop().stop(); }
const onStatus = fn => { document.addEventListener("tell:status", fn); polls.push({ stop: () => document.removeEventListener("tell:status", fn) }); };

/* ---------- Status ---------- */
// Nur die jüngste Statusabfrage zählt: Poll, Sichtbarkeit, Speichern, Nachholen, Meeting-Start und Sync fragen parallel.
// Jede neue bricht die laufende ab; verspätete Antworten und Fehler älterer Abfragen ändern nichts.
let statusSeq = 0, statusAbort = null, statusFails = 0;
// `ready`: vor dem Anzeigen noch abwarten (Start: die Konfiguration)
async function refreshStatus(ready) {
  const seq = ++statusSeq;
  statusAbort?.abort();
  const ctl = statusAbort = new AbortController();
  const box = $("#sideState");
  let st;
  try { st = await api("GET", "/api/status", undefined, { signal: ctl.signal, quiet: true }); await ready; }
  catch (e) {
    if (seq !== statusSeq) return;
    statusAbort = null;
    // Kein veralteter Live-Zustand: „Hört zu“/„Wandle um …“ dürfen ohne Antwort nicht stehen bleiben.
    const t = "Tell antwortet nicht", s = "Versucht es weiter";
    if (box.textContent !== t + s) { box.className = "side-state err"; box.replaceChildren(el("strong", null, t), s); }
    // Zeitüberschreitung oder zweimal in Folge: auch Knöpfe und Hinweise hängen nicht auf altem `busy`/`recording`
    if (e.status === 0 || ++statusFails >= 2) {
      setOffline(true);
      S.status = { ...(S.status || {}), recording: false, busy: false };
      document.dispatchEvent(new CustomEvent("tell:status"));
    }
    return;
  }
  if (seq !== statusSeq) return;
  statusAbort = null;
  statusFails = 0;
  setOffline(false);
  S.status = st;
  // Ein ausgeblendeter Call-Hinweis gilt nur, solange dieser Call läuft, egal auf welcher Seite (Backends ohne Feld: nur Meetings-Seite)
  if (("detectedCall" in st || "detected_call" in st) && !(st.detectedCall || st.detected_call)) dismissedCall = null;
  let t, s, cls = "side-state", mark = null;
  if (st.recording) {
    t = "Hört zu"; s = dictateHint(S.config?.activationMode)[1]; cls += " rec";
    mark = el("span", { class: "voice-band", "aria-hidden": "true" }, el("i"), el("i"), el("i"), el("i"));
  }
  else if (st.busy) { t = "Wandle um …"; s = "Gleich steht der Text da"; mark = el("span", { class: "proc-arrow", "aria-hidden": "true", html: ic("arrowRight") }); }
  else if (st.meetingActive && st.meetingPaused) { t = "Meeting pausiert"; s = "Das Mikrofon ist aus"; }
  else if (st.meetingActive) {
    t = "Meeting läuft"; s = "Tell schreibt mit"; cls += " rec";
    mark = el("span", { class: "voice-band", "aria-hidden": "true" }, el("i"), el("i"), el("i"), el("i"));
  }
  else if (st.daemon === false || st.hotkey_ok === false) {
    t = modelStatus(st).error;
    s = st.daemon === false ? "Im Terminal starten" : "Andere Taste wählen";
    cls += " err";
  }
  else if (MODEL_RUNNING.has(st.modelDownload?.state)) { t = "Sprachmodell wird geladen"; s = st.modelDownload.state === "downloading" && st.modelDownload.total ? `${pct(st.modelDownload)} %` : "Gleich fertig"; }
  else if (!st.engineReady && st.modelError) { t = "Sprachmodell fehlt"; s = "Aufnahmen bleiben sicher"; cls += " err"; }
  else if (!st.engineReady) { t = "Sprachmodell lädt"; s = "Deine Aufnahmen sind sicher"; }
  else { t = "Bereit"; s = readyHint(st.hotkey, S.config?.activationMode); }
  if (box.className !== cls || box.textContent !== t + s) {
    box.className = cls;
    const strong = el("strong");
    if (mark) strong.append(mark);
    strong.append(t);
    box.replaceChildren(strong, s);
  }
  paintModelBanner(st.modelDownload);
  document.dispatchEvent(new CustomEvent("tell:status"));
}

/* ---------- Sprachmodell beim ersten Start (/api/status.modelDownload) ---------- */
// Ist das Modell da (`ready`) oder lädt diese Plattform keins nach, bleibt das Banner unsichtbar. Alle Texte gehen über
// textContent; Knöpfe haben eine Zeitgrenze und bleiben nie deaktiviert hängen.
const MODEL_RUNNING = new Set(["downloading", "verifying", "installing"]);
/* Läuft noch etwas, das die Statusabfrage schneller machen soll (auch der Abbruch bis zum sauberen Ende) */
const MODEL_BUSY = new Set([...MODEL_RUNNING, "cancelling"]);
const modelRunTitle = state => state === "verifying" ? "Sprachmodell wird geprüft …"
  : state === "installing" ? "Sprachmodell wird eingerichtet …" : "Sprachmodell wird geladen …";
const pct = d => Math.max(0, Math.min(100, Math.round(Number(d.percent) || 0)));
const mb = n => (Number(n) / 1e6).toLocaleString("de-DE", { maximumFractionDigits: 0 });
let modelKey = "";
function paintModelBanner(d) {
  const slot = $("#modelSlot");
  if (!slot) return;
  const state = d && typeof d === "object" ? String(d.state || "") : "";
  if (!state || state === "ready" || d.installed === true) {
    if (!slot.hidden || slot.firstChild) { slot.hidden = true; slot.replaceChildren(); modelKey = ""; }
    return;
  }
  const running = MODEL_RUNNING.has(state);
  const cancelling = state === "cancelling";
  const key = state + "|" + (d.preparing ? 1 : 0) + "|" + (d.message || "");
  if (key !== modelKey || !slot.firstChild) {
    modelKey = key;
    const failed = state === "failed";
    const b = el("div", { class: "banner" + (failed ? "" : " calm"), role: "status", "data-model-state": state });
    b.innerHTML = ic(failed ? "warn" : "wave");
    const title = failed ? "Sprachmodell konnte nicht geladen werden"
      : cancelling ? "Wird abgebrochen …"
      : state === "cancelled" ? "Download abgebrochen"
      : running ? modelRunTitle(state) : "Sprachmodell fehlt";
    const sub = el("div", { class: "s num", "data-model-sub": "" });
    const label = cancelling ? "Wird abgebrochen …" : running ? "Abbrechen" : failed ? "Erneut laden" : "Sprachmodell laden";
    const act = el("button", { class: "btn" + (running || cancelling ? "" : " primary"), type: "button", "data-model-act": cancelling ? "cancelling" : running ? "cancel" : "download" }, label);
    // Bis der Lauf sauber beendet ist, gibt es nichts zu klicken: kein Rücksprung auf „Abbrechen“, kein Doppelstart
    if (cancelling) { act.disabled = true; act.setAttribute("aria-disabled", "true"); }
    else act.onclick = () => modelAction(act, running ? "/api/model/cancel" : "/api/model/download", label);
    b.append(el("div", { class: "lab" }, el("div", { class: "t" }, title), sub), act);
    if (running || cancelling) b.append(el("div", { class: "mbar" + (state === "downloading" && !d.preparing ? "" : " wait"), role: "progressbar", "aria-label": "Fortschritt", "aria-valuemin": "0", "aria-valuemax": "100" }, el("i")));
    slot.replaceChildren(b);
    slot.hidden = false;
  }
  const sub = $("[data-model-sub]", slot), bar = $(".mbar", slot);
  if (state === "downloading") {
    sub.textContent = d.preparing || !d.total ? "Verbinde mit dem Download-Server …" : `${mb(d.done)} von ${mb(d.total)} MB · ${pct(d)} %`;
    if (bar) { bar.setAttribute("aria-valuenow", String(pct(d))); bar.firstChild.style.width = pct(d) + "%"; }
  } else if (cancelling) sub.textContent = "Der laufende Abschnitt wird sauber beendet.";
  else if (running) sub.textContent = "Gleich kannst du diktieren.";
  else if (state === "failed") sub.textContent = String(d.message || "Unbekannter Fehler") + (d.retryable === false ? "" : ". Versuch es gleich noch einmal.");
  else if (state === "cancelled") sub.textContent = "Ohne Sprachmodell wandelt Tell nichts um. Deine Aufnahmen bleiben gesichert.";
  else sub.textContent = "Einmaliger Download, danach läuft die Erkennung komplett auf deinem Gerät.";
}
async function modelAction(btn, path, label) {
  btn.disabled = true; btn.textContent = path.endsWith("cancel") ? "Bricht ab …" : "Startet …";
  try {
    const r = await api("POST", path, {}, { signal: AbortSignal.timeout(8000) });
    if (S.status) S.status.modelDownload = r;
    paintModelBanner(r);
    document.dispatchEvent(new CustomEvent("tell:status"));
    refreshStatus().catch(() => {});
  } catch (e) {
    toast(e.status === 0 ? "Tell antwortet gerade nicht." : e.message, "err");
  } finally {
    if (btn.isConnected) { btn.disabled = false; btn.textContent = label; }
  }
}

async function loadConfig() {
  const c = await GET("/api/config");
  S.config = { ...(S.config || {}), ...(c.config || c) };
  if (S.config.theme) applyTheme(S.config.theme);
}
/* Nur eine Wahl oder ein bekanntes „lokal“ geht mit. Sonst bleibt das Feld weg, und der Server nimmt seine gespeicherte Vorgabe. */
const privacyToSend = (chosen, shown) => chosen ?? (shown === "local" ? "local" : undefined);

async function saveConfig(patch, quiet) {
  try {
    // Zeitgrenze: ein hängender Server lässt keine Einstellung (und keinen Knopf) in „speichert“ stehen
    const r = await api("POST", "/api/config", patch, { signal: AbortSignal.timeout(10000) });
    S.config = { ...(S.config || {}), ...(r && typeof r === "object" ? r : {}), ...patch };
    if (!quiet) toast("Gesichert");
    refreshStatus();
    return true;
  } catch (e) { if (!quiet) fail(e); return false; }
}

/* ======================================================================
   SUCHE  Strg+K  (Raycast-Muster: schwebend, ohne Animation, nur Treffer)
   ====================================================================== */
const SEARCH_GROUPS = [["history", "Verlauf"], ["meetings", "Meetings"], ["clips", "Videos"], ["words", "Wörter"]];
/* Nur Bereiche, die es auf dieser Plattform gibt: kein Treffer führt auf eine fehlende Seite */
const searchGroups = () => { const c = platformCaps(); return SEARCH_GROUPS.filter(([key]) => (key !== "meetings" || c.meetings) && (key !== "clips" || c.clips)); };
let searchReturnFocus = null;
function closeSearch() { const c = $(".cmdk"); if (!c) return; c._stop?.(); c.remove(); searchReturnFocus?.focus?.(); }
function openSearch() {
  if ($(".cmdk")) return;
  searchReturnFocus = document.activeElement;
  let hits = [], sel = 0, seq = 0, timer = null, local = null;
  const groups = searchGroups(), names = groups.map(g => g[1]);
  const input = el("input", { class: "cmdk-in", type: "text", placeholder: `${names.slice(0, -1).join(", ")} und ${names.at(-1)} durchsuchen`, autocomplete: "off", spellcheck: "false", role: "combobox", "aria-expanded": "false", "aria-controls": "cmdkList", "aria-autocomplete": "list", "aria-label": "Suchen" });
  const list = el("div", { class: "cmdk-list", id: "cmdkList", role: "listbox", "aria-label": "Treffer" });
  const top = el("div", { class: "cmdk-top" }); top.innerHTML = ic("search"); top.append(input, el("kbd", null, "Esc"));
  const panel = el("div", { class: "cmdk-panel", role: "dialog", "aria-modal": "true", "aria-label": "Suchen" }, top, list);
  const scrim = el("div", { class: "cmdk" }, panel);
  scrim.addEventListener("mousedown", e => { if (e.target === scrim) closeSearch(); });
  scrim._stop = () => clearTimeout(timer);
  document.body.append(scrim);
  input.focus();
  input.addEventListener("input", () => { clearTimeout(timer); timer = setTimeout(run, 70); });
  input.addEventListener("keydown", e => {
    if (e.key === "Escape") { e.preventDefault(); closeSearch(); }
    else if (e.key === "ArrowDown" || e.key === "ArrowUp") { e.preventDefault(); if (!hits.length) return; sel = (sel + (e.key === "ArrowDown" ? 1 : -1) + hits.length) % hits.length; paintSel(true); }
    else if (e.key === "Enter") { e.preventDefault(); if (hits[sel]) jump(hits[sel]); }
  });

  /* Ohne Suchbegriff: die letzten Diktate und die Sprungziele. Die Ziele stehen sofort, die Diktate kommen dazu. */
  const intro = { history: [], pages: [...visiblePages(), ["einstellungen", "Einstellungen", "gear"]].map(([id, label, icon]) => ({ text: label, icon, route: "page", targetId: "#/" + id })) };
  function renderIntro() {
    paint([["history", "Letzte Diktate", intro.history], ["pages", "Gehe zu", intro.pages]], "");
    if (!intro.history.length) list.prepend(el("div", { class: "cmdk-intro" },
      el("div", { class: "t" }, "Was hast du gesagt?"),
      el("div", { class: "s" }, "Finde Wörter, Nachrichten und Gesprächsstellen wieder.")));
  }
  GET("/api/history").then(r => {
    intro.history = (r.items || []).filter(h => h.text).slice(0, 5).map(h => ({ text: h.text, place: h.app || null, timestamp: h.timestamp, route: "history", targetId: h.id, iconKey: h.iconKey || h.appExe }));
    if (scrim.isConnected && intro.history.length && !input.value.trim()) {
      const chosen = hits[sel];   // schon mit den Pfeiltasten gewählt: die Wahl bleibt
      const moved = sel > 0;
      renderIntro();
      if (moved) { sel = Math.max(0, hits.indexOf(chosen)); paintSel(true); }
    }
  }).catch(() => {});

  async function run() {
    const q = input.value.trim(), my = ++seq;
    if (!q) { renderIntro(); return; }
    let r;
    try { r = await GET(`/api/search?q=${encodeURIComponent(q)}`); }
    catch { r = await localSearch(q); }
    if (my !== seq) return;
    render(q, r || {});
  }
  // Rückfall, solange das Backend /api/search nicht liefert: Verlauf und Wörter direkt durchsuchen
  async function localSearch(q) {
    if (!local) {
      const [h, g, s, c] = await Promise.all([GET("/api/history").catch(() => ({})), GET("/api/glossary").catch(() => ({})), GET("/api/snippets").catch(() => ({})), platformCaps().clips ? GET("/api/clips").catch(() => ({})) : {}]);
      local = { history: h.items || [], terms: g.terms || [], snippets: s.items || [], clips: c.items || [] };
    }
    const cut = (text, range) => {
      if (!range || text.length <= 90) return { text, range };
      const start = Math.max(0, range[0] - 30), pre = start > 0 ? "…" : "";
      return { text: pre + text.slice(start, start + 120), range: [range[0] - start + pre.length, range[1] - start + pre.length] };
    };
    const history = local.history.filter(h => h.text && matches(h.text, q)).slice(0, 5).map(h => {
      const c = cut(h.text, findRange(h.text, q));
      return { id: "h" + h.id, text: c.text, matchUtf16: c.range, place: h.app || null, timestamp: h.timestamp, route: "history", targetId: h.id, appExe: h.iconKey || h.appExe };
    });
    const clipText = c => c.title || c.note || c.windowTitle || (c.kind === "video" ? "Video" : "Foto");
    const clips = local.clips.filter(c => matches([c.title, c.note, c.windowTitle, c.transcript].filter(Boolean).join(" "), q)).slice(0, 5).map(c => {
      const label = clipText(c);
      const hitText = matches(label, q) ? label : (c.note || c.windowTitle || label);
      const cutHit = cut(hitText, findRange(hitText, q));
      return { id: "c" + c.id, text: cutHit.text, matchUtf16: cutHit.range, place: c.kind === "video" ? "Video" : "Foto", timestamp: c.timestamp, route: "clips", targetId: c.id };
    });
    const words = [
      ...local.terms.filter(t => matches(t.term, q) || (t.aliases || []).some(a => matches(a, q))).map(t => ({ id: "g" + t.term, text: t.term, matchUtf16: findRange(t.term, q), place: "Wörterbuch", route: "glossary", targetId: t.term })),
      ...local.snippets.filter(s => matches(s.trigger, q) || matches(s.text || "", q)).map(s => ({ id: "s" + s.trigger, text: `${s.trigger}`, matchUtf16: findRange(s.trigger, q), place: "Snippet", route: "snippets", targetId: s.trigger })),
    ].slice(0, 5);
    return { history, meetings: [], clips, words };
  }

  function render(q, r) {
    paint(groups.map(([key, label]) => [key, label, (r[key] || []).slice(0, 5)]), q);
    if (!hits.length) list.replaceChildren(el("div", { class: "cmdk-none" }, "Keine Treffer"));
  }
  function paint(sections, q) {
    hits = []; sel = 0;
    const frag = document.createDocumentFragment();
    for (const [key, label, arr] of sections) {
      if (!arr.length) continue;
      const gid = "cg-" + key;
      const group = el("div", { role: "group", "aria-labelledby": gid }, el("div", { class: "cmdk-g", id: gid }, label));
      for (const h of arr) { const i = hits.length; hits.push(h); group.append(row(h, key, i, q)); }
      frag.append(group);
    }
    list.replaceChildren(frag);
    input.setAttribute("aria-expanded", String(hits.length > 0));
    paintSel(false);
  }
  function row(h, group, i, q) {
    const text = String(h.text || "");
    let range = pick(h, "matchUtf16", "match_utf16");
    if (!Array.isArray(range)) range = q ? findRange(text, q) : null;
    const x = el("span", { class: "x" });
    if (range && range[1] > range[0]) x.append(text.slice(0, range[0]), el("b", null, text.slice(range[0], range[1])), text.slice(range[1]));
    else x.append(text);
    const exe = pick(h, "iconKey", "appExe", "app_exe");
    let ico;
    if (group === "history") ico = appIcon(exe, h.place, "ico");
    else { ico = el("span", { class: "ico" }); ico.innerHTML = ic(h.icon || (group === "meetings" ? "people" : group === "clips" ? "clip" : "book")); }
    const d = toDate(h.timestamp), tsec = pick(h, "tSec", "t_sec");
    const when = group === "meetings" ? (tsec != null ? fmtClock(tsec) : null) : d ? (dayLabel(d) === "Heute" ? fmtTime(d) : d.toLocaleDateString("de-DE", { day: "numeric", month: "short" })) : null;
    const where = [h.place, when].filter(Boolean).join(", ");
    const b = el("button", { type: "button", class: "cmdk-row", role: "option", id: "ch" + i, "aria-selected": "false", tabindex: "-1" }, ico, x, where ? el("span", { class: "w num" }, where) : null);
    b.addEventListener("mousemove", () => { if (sel !== i) { sel = i; paintSel(false); } });
    b.addEventListener("click", () => jump(h));
    return b;
  }
  renderIntro();
  function paintSel(scroll) {
    $$(".cmdk-row", list).forEach((r, i) => r.setAttribute("aria-selected", String(i === sel)));
    const cur = $("#ch" + sel, list);
    if (cur) { input.setAttribute("aria-activedescendant", cur.id); if (scroll) cur.scrollIntoView({ block: "nearest" }); }
    else input.removeAttribute("aria-activedescendant");
  }
}
function jump(h) {
  const target = String(pick(h, "targetId", "target_id") ?? "");
  const routeName = h.route || "history";
  searchReturnFocus = null; closeSearch();
  if (routeName === "page") go(target);
  else if (routeName === "history") { S.flash = target; go("#/verlauf"); }
  else if (routeName === "meetings") { const t = pick(h, "tSec", "t_sec"); go(`#/meetings/${encodeURIComponent(target)}${t != null ? `?t=${Math.floor(t)}` : ""}`); }
  else if (routeName === "clips") { go(`#/clips/${encodeURIComponent(target)}`); }
  else { wordsTab = routeName === "snippets" ? "snippets" : "glossary"; S.flash = target; go("#/woerter"); }
}
function flashInto(node) {
  if (!node) return;
  node.scrollIntoView({ block: "center", behavior: REDUCED ? "auto" : "smooth" });
  node.classList.add("flash");
  setTimeout(() => node.classList.remove("flash"), 1800);
}

/* ---------- Einstellungs-Register: was die Einstellungssuche findet ----------
   Fünf Reiter wie Tell Mac 5.11 (`SettingsTab`). Jedes Einstellungsmodul meldet seine Zeilen an: Reiter, eindeutige id,
   Titel wie in der Zeile, Suchwörter und Sprungziel (Standard: der Reiter). Alte Reiter-Namen und Links gelten weiter.
   Ob eine Zeile auf dieser Plattform sichtbar ist, entscheidet der Reiter selbst. */
const SETTINGS_TABS = [
  ["allgemein", "Allgemein", "gear"],
  ["diktieren", "Diktieren", "wave"],
  ["aufnehmen", "Aufnehmen", "camera"],
  ["agents", "KI-Agents", "agent"],
  ["erweitert", "Erweitert", "sliders"],
];
/* Pfade wie `tell://einstellungen/<pfad>` auf dem Mac, dazu die Windows-Reiter bis 5.10 (Pille, Datenschutz) */
const SETTINGS_TAB_ALIAS = {
  general: "allgemein", geraete: "allgemein", "geräte": "allgemein",
  dictation: "diktieren", speech: "diktieren", sprache: "diktieren", mikrofon: "diktieren",
  capture: "aufnehmen", appshots: "aufnehmen", "app-shots": "aufnehmen", aufnahme: "aufnehmen", clips: "aufnehmen", meetings: "aufnehmen", pille: "aufnehmen", pill: "aufnehmen",
  agent: "agents", api: "agents", ki: "agents", ai: "agents", datenschutz: "agents", privacy: "agents",
  advanced: "erweitert",
};
/* Zeilen, die ein Modul anmeldet, deren Zuhause aber ein anderer Reiter ist (Mac: `SettingsTarget.tab`) */
const SETTINGS_HOME = { sync: "allgemein" };
const settingsTab = tab => {
  const t = String(tab || "").toLowerCase();
  return SETTINGS_TABS.some(([id]) => id === t) ? t : SETTINGS_TAB_ALIAS[t] || null;
};
const settingsTabLabel = tab => (SETTINGS_TABS.find(([id]) => id === tab) || [])[1] || "";
const SETTINGS_INDEX = new Map();
function registerSetting({ tab, id, title, keywords = [], anchor } = {}) {
  if (!tab || !id || !title) return;
  const home = SETTINGS_HOME[id] || settingsTab(tab) || tab;
  SETTINGS_INDEX.set(id, Object.freeze({ tab: home, id, title, keywords: Object.freeze([...keywords]), anchor: anchor || `#/einstellungen/${home}` }));
}
const getRegisteredSettings = () => [...SETTINGS_INDEX.values()];
/* Suche wie `SettingsSearchIndex.score`: alle Wörter müssen vorkommen; Titel gleich (auch „Reiter Titel“) > Titel beginnt
   mit dem ersten Wort > alle Wörter im Titel > nur in Suchwörtern. Gleichstand bleibt in Register-Reihenfolge. */
const settingsFold = s => String(s).toLowerCase().replace(/ä/g, "ae").replace(/ö/g, "oe").replace(/ü/g, "ue").replace(/ß/g, "ss").normalize("NFD").replace(/[\u0300-\u036f]/g, "").replace(/\s+/g, " ").trim();
function searchSettings(query, entries = getRegisteredSettings()) {
  const words = settingsFold(query).split(" ").filter(Boolean);
  if (!words.length) return [];
  const joined = words.join(" ");
  return entries.map((e, order) => {
    const heading = settingsFold(e.title), label = settingsFold(settingsTabLabel(e.tab));
    const terms = settingsFold([e.title, ...e.keywords, label].join(" "));
    if (!words.every(w => terms.includes(w))) return null;
    const score = heading === joined || `${label} ${heading}` === joined ? 3 : heading.startsWith(words[0]) ? 2 : words.every(w => heading.includes(w)) ? 1 : 0;
    return { entry: e, score, order };
  }).filter(Boolean).sort((a, b) => b.score - a.score || a.order - b.order).map(h => h.entry);
}
