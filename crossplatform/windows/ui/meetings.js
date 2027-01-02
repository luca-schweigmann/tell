/* ======================================================================
   MEETINGS  (Granola: deine Notizen, Transkript daneben, Ergänzt mit Belegen)
   ====================================================================== */
const PRIV = { standard: "Standard", local: "Nur auf diesem Gerät" };
// § 201 StGB: Standard ist „Nur Text“, Audio nur auf ausdrücklichen Wunsch.
const MODES = [["text", "Nur Text (RAM)"], ["audio", "Mit lokalem Audio"]];
const CONSENT_BY = [["verbal", "Mündlich gefragt"], ["chat", "Im Chat zugestimmt"], ["invitation", "In der Einladung angekündigt"]];
const defaultMeetingPrivacy = () => S.config?.meetingPrivacy;   // undefined, solange die Einstellungen fehlen
const speakerName = s => ({ you: "Ich", me: "Ich", mic: "Ich", du: "Ich", ich: "Ich", them: "Gegenüber", other: "Gegenüber", sys: "Gegenüber", system: "Gegenüber", room: "Raum" })[String(s || "").toLowerCase()] || s || "Gegenüber";
const segSec = (x, started) => typeof x.ts === "number" && x.ts < 1e9 ? x.ts : (typeof x.ts_sec === "number" ? x.ts_sec : ((toDate(x.ts) - started) / 1000 || 0));
// Aufgenommene Sekunden des laufenden Meetings (`seen`: Zeitpunkt der Antwort). In der Pause steht die Uhr.
const recordedSec = a => a.paused || a.elapsedSec == null ? a.elapsedSec || 0 : a.elapsedSec + (Date.now() - (a.seen ||= Date.now())) / 1000;
// App des Calls, dessen Hinweis ausgeblendet wurde (null: keiner)
let dismissedCall = null;

function meetingPhase(state) {
  if (!state) return "";
  const time = new Date(state.changed_at_ms).toLocaleString("de-DE", { dateStyle: "short", timeStyle: "medium" });
  return ({
    recording: "Aufnahme läuft",
    finalizing_audio: "Schritt 1 von 2 · Audio sichern",
    transcribing: "Schritt 2 von 2 · Transkript erstellen",
    ready: `Transkript fertig am ${time}`,
    partial_recovery: "Transkript unvollständig · Ein Teil wurde gerettet",
    failed_retryable: "Transkription fehlgeschlagen · Erneuter Versuch nötig"
  })[state.phase] || "";
}

function pageMeetings(root) {
  if (S.sub) return meetingView(root, S.sub === "neu" ? null : S.sub);
  let data = null, listSig = "", activeSig = "", callSig = "";
  const newBtn = el("button", { class: "btn primary", type: "button", title: "Neues Meeting (Strg+N)", onclick: () => go("#/meetings/neu") }, "Neues Meeting");
  const callWrap = el("div"), activeWrap = el("div"), listWrap = el("div", null, el("div", { class: "skel" }), el("div", { class: "skel" }));
  root.append(el("div", { class: "head" }, el("div", { class: "grow" }, el("h1", null, "Meetings")), newBtn), callWrap, activeWrap, listWrap);

  function renderCall() {
    const c = data?.detectedCall || data?.detected_call;
    // Ausblenden gilt für den ganzen Call in dieser App, auch wenn sich der Fenstertitel ändert.
    const key = c ? String(c.appName || c.app_name || "einer App") : "";
    if (!c) dismissedCall = null;
    const sig = c ? `${key}|${c.windowTitle}|${data?.active ? 1 : 0}` : "";
    if (sig === callSig) return; callSig = sig;
    if (!c || key === dismissedCall || data?.active) { callWrap.replaceChildren(); return; }
    const appName = c.appName || c.app_name || "einer App";
    // Kein Direktstart: erst Entwurf mit Einverständnis-Abfrage.
    const start = el("button", { class: "btn", type: "button", onclick: () => go(`#/meetings/neu?title=${encodeURIComponent(c.windowTitle || `Call in ${appName}`)}`) }, "Meeting starten");
    const close = iconBtn("x", "Hinweis ausblenden", () => { dismissedCall = key; callWrap.replaceChildren(); }, "sm");
    const ico = el("span", { class: "app-ico" });
    if (c.iconKey) { const img = el("img", { alt: "", src: withToken(`/api/icons/${encodeURIComponent(c.iconKey)}`) }); img.onerror = () => { ico.innerHTML = ic("people"); }; ico.append(img); } else ico.innerHTML = ic("people");
    callWrap.replaceChildren(el("div", { class: "card call", role: "status" }, ico,
      el("div", { class: "lab" }, el("div", { class: "t" }, `Call in ${appName}`), el("div", { class: "s" }, "Mitschreiben startet erst mit deinem Klick.")), start, close));
  }
  function renderActive() {
    const a = data?.active;
    const sig = a ? [a.id, a.title, a.paused].join("|") : "";
    if (sig === activeSig) { const c = $(".dur", activeWrap); if (c && a) c.textContent = fmtClock(recordedSec(a)); return; }
    activeSig = sig;
    newBtn.disabled = !!a;
    if (!a) { activeWrap.replaceChildren(); return; }
    const mark = el("span", { class: "tell-icon mark", "aria-hidden": "true" });
    activeWrap.replaceChildren(el("div", { class: "sect" }, a.paused ? "Pausiert" : "Läuft gerade"), el("div", { class: "card m-list" },
      el("button", { type: "button", class: "m-row", onclick: () => go(`#/meetings/${encodeURIComponent(a.id)}`) }, mark,
        el("div", { class: "lab" }, el("div", { class: "t" }, a.title || "Ohne Titel"), el("div", { class: "s" }, a.paused ? "Mikrofon und Systemton sind aus, öffnen zum Fortsetzen" : "Tell schreibt mit, öffnen für Notizen")),
        el("span", { class: "dur num" }, fmtClock(recordedSec(a))))));
  }
  function renderList() {
    const items = data?.items || [];
    const sect = el("div", { class: "sect" + (data?.active || callWrap.firstChild ? " follows" : "") }, "Letzte Meetings");
    if (!items.length) { listWrap.replaceChildren(sect, el("div", { class: "card" }, emptyState("people", "Noch keine Meetings", "Nimm ein Gespräch auf und finde später jede wichtige Stelle wieder."))); return; }
    const card = el("div", { class: "card m-list" });
    for (const m of items) {
      const s = el("div", { class: "s num" });
      if (m.privacy !== "standard") s.innerHTML = ic("lock");
      s.append(`${fmtDate(toDate(m.startedAt))}, ${m.privacy !== "standard" ? "Nur auf diesem Gerät" : "Standard"}`);
      if (m.lifecycle) s.append(" · " + meetingPhase(m.lifecycle));
      if (m.pendingNotices?.length) s.prepend("Neu · ");
      card.append(el("button", { type: "button", class: "m-row", onclick: () => go(`#/meetings/${encodeURIComponent(m.id)}`) },
        el("div", { class: "lab" }, el("div", { class: "t" }, m.title || "Ohne Titel"), s),
        el("span", { class: "dur num" }, fmtDur(m.durationSec))));
    }
    listWrap.replaceChildren(sect, card);
  }
  async function load() {
    try { data = await GET("/api/meetings"); } catch (e) { if (!data) listWrap.replaceChildren(emptyState("warn", "Meetings laden nicht", e.message)); return; }
    renderCall(); renderActive();
    const ns = JSON.stringify([(data.items || []).map(m => [m.id, m.title, m.privacy, m.durationSec, m.lifecycle, m.pendingNotices]), !!data.active, !!callWrap.firstChild]);
    if (ns !== listSig) { listSig = ns; renderList(); }
  }
  load();
  poll(load, 2000);
  poll(() => renderActive(), 1000);
}

/* ---------- Notizfeld wie Papier: jede Zeile eine Notiz mit Meeting-Zeit ---------- */
function notesEditor({ notes, getSec, onSave }) {
  const box = el("div", { class: "paper", role: "textbox", "aria-label": "Meine Notizen", "aria-multiline": "true" });
  let lines = (notes || []).map(n => ({ id: n.id || pick(n, "noteId", "note_id"), text: n.text || "", anchorSec: pick(n, "anchorSec", "anchor_sec") ?? null }));
  if (!lines.length || lines[lines.length - 1].text) lines.push(newLine());
  const timers = new Map();
  let writes = Promise.resolve();
  const unsaved = new Map();
  function enqueue(note) {
    unsaved.set(note.noteId, note);
    writes = writes.then(async () => {
      if (unsaved.get(note.noteId) !== note) return;
      await onSave(note);
      if (unsaved.get(note.noteId) === note) unsaved.delete(note.noteId);
    }).catch(fail);
  }
  function newLine(text = "") { return { id: "n" + Date.now().toString(36) + Math.random().toString(36).slice(2, 6), text, anchorSec: null }; }
  function save(l, now) {
    clearTimeout(timers.get(l.id));
    const fire = () => {
      timers.delete(l.id);
      if (!l.text && !l.saved) return;
      l.saved = true;
      const note = { noteId: l.id, text: l.text, anchorSec: l.anchorSec ?? 0 };
      enqueue(note);
    };
    if (now) fire(); else timers.set(l.id, setTimeout(fire, 350));
  }
  function caret(x) {
    const s = getSelection(); if (!s.rangeCount || !x.contains(s.anchorNode)) return 0;
    const r = s.getRangeAt(0), pre = r.cloneRange(); pre.selectNodeContents(x); pre.setEnd(r.startContainer, r.startOffset); return pre.toString().length;
  }
  function setCaret(x, off) {
    x.focus();
    const s = getSelection(), r = document.createRange();
    let node = x.firstChild;
    if (!node) { r.setStart(x, 0); }
    else { const w = document.createTreeWalker(x, NodeFilter.SHOW_TEXT); let n, left = off, placed = false; while ((n = w.nextNode())) { if (left <= n.length) { r.setStart(n, left); placed = true; break; } left -= n.length; } if (!placed) { r.selectNodeContents(x); r.collapse(false); } }
    r.collapse(true); s.removeAllRanges(); s.addRange(r);
  }
  function lineEl(l, i) {
    const t = el("span", { class: "nl-t num", "aria-hidden": "true" }, l.anchorSec != null && l.text ? fmtClock(l.anchorSec) : "");
    const x = el("div", { class: "nl-x", contenteditable: "plaintext-only", spellcheck: "true", "data-i": i });
    x.textContent = l.text;
    if (lines.length === 1 && !l.text) x.setAttribute("data-ph", "Notiere nur das Wichtige. Jede Zeile bekommt ihre Zeit.");
    x.addEventListener("input", () => {
      const was = l.text; l.text = x.textContent.replace(/\n/g, " ");
      if (!was && l.text && l.anchorSec == null) l.anchorSec = Math.max(0, Math.floor(getSec()));
      t.textContent = l.text && l.anchorSec != null ? fmtClock(l.anchorSec) : "";
      x.removeAttribute("data-ph");
      save(l);
    });
    x.addEventListener("keydown", e => {
      const idx = lines.indexOf(l);
      if (e.key === "Enter") {
        e.preventDefault();
        const off = caret(x), after = l.text.slice(off);
        l.text = l.text.slice(0, off); x.textContent = l.text; save(l, true);
        const n = newLine(after); if (after) n.anchorSec = Math.max(0, Math.floor(getSec()));
        lines.splice(idx + 1, 0, n); paint(); setCaret(lineX(idx + 1), 0); if (after) save(n);
      } else if (e.key === "Backspace" && idx > 0 && caret(x) === 0 && getSelection().isCollapsed) {
        e.preventDefault();
        const prev = lines[idx - 1], join = prev.text.length;
        prev.text += l.text; lines.splice(idx, 1);
        if (l.saved) { l.text = ""; save(l, true); }
        save(prev, true); paint(); setCaret(lineX(idx - 1), join);
      } else if (e.key === "ArrowUp" && idx > 0 && caret(x) === 0) { e.preventDefault(); setCaret(lineX(idx - 1), lines[idx - 1].text.length); }
      else if (e.key === "ArrowDown" && idx < lines.length - 1 && caret(x) === l.text.length) { e.preventDefault(); setCaret(lineX(idx + 1), 0); }
    });
    x.addEventListener("paste", e => {
      const txt = e.clipboardData?.getData("text/plain"); if (!txt || !/\r?\n/.test(txt)) return;
      e.preventDefault();
      const parts = txt.split(/\r?\n/); const idx = lines.indexOf(l), off = caret(x), tail = l.text.slice(off);
      l.text = l.text.slice(0, off) + parts[0]; if (l.text && l.anchorSec == null) l.anchorSec = Math.floor(getSec()); save(l, true);
      const extra = parts.slice(1).map((p, k) => { const n = newLine(p + (k === parts.length - 2 ? tail : "")); if (n.text) n.anchorSec = Math.floor(getSec()); return n; });
      lines.splice(idx + 1, 0, ...extra); extra.forEach(n => save(n, true));
      paint(); setCaret(lineX(idx + extra.length), (extra.at(-1)?.text.length ?? l.text.length) - tail.length);
    });
    return el("div", { class: "nl" }, t, x);
  }
  const lineX = i => $$(".nl-x", box)[i];
  function paint() { box.replaceChildren(...lines.map(lineEl)); }
  box.addEventListener("mousedown", e => { if (e.target === box) { e.preventDefault(); const last = lines.length - 1; setCaret(lineX(last), lines[last].text.length); } });
  paint();
  box.enqueue = enqueue;
  box.pending = () => [...unsaved.values()];
  box.flushAll = async () => {
    for (const l of lines) if (timers.has(l.id)) save(l, true);
    await writes;
    for (const note of unsaved.values()) enqueue(note);
    await writes;
    if (unsaved.size) throw new Error("Notizen noch nicht gesichert.");
  };
  box.notes = () => lines.filter(l => l.text);
  return box;
}

/* ---------- Offenes Meeting: Entwurf → läuft → fertig ---------- */
const noteDrafts = new Map();
async function meetingView(root, id) {
  root.classList.add("meeting-locked");
  root.classList.add("full");
  let mode = id ? null : "draft", m = null, active = null, chosen = null, recMode = "text", txOpen = true, tab = "notes", notesBox = null;
  let pendingNotes = [], stopWarning = "";
  const privacy = () => chosen ?? defaultMeetingPrivacy();
  for (const event of ["copy", "cut", "dragstart"]) {
    root.addEventListener(event, e => {
      if ((m?.privacy ?? active?.privacy ?? privacy()) !== "standard") e.preventDefault();
    });
  }
  const jumpSec = S.query.t != null ? +S.query.t : null;

  // Kopfleiste
  const back = el("button", { class: "back", type: "button", "aria-label": "Zurück zu Meetings", onclick: () => go("#/meetings") }); back.innerHTML = ic("back");
  const title = el("input", { class: "title-in", placeholder: "Ohne Titel", "aria-label": "Titel des Meetings", maxlength: "120", autocomplete: "off" });
  const primary = el("button", { class: "btn primary", type: "button" });
  const del = iconBtn("trash", "Meeting löschen", async () => {
    if (!await confirmDialog({ title: "Meeting löschen?", body: "Notizen, Transkript und Ergänzungen sind danach weg, auch auf gekoppelten Geräten.", confirm: "Löschen", danger: true })) return;
    try { await DEL(`/api/meetings/${encodeURIComponent(m.id)}`); noteDrafts.delete(m.id); toast("Meeting gelöscht"); go("#/meetings"); } catch (e) { fail(e); }
  }, "danger");
  const pauseBtn = el("button", { class: "btn mt-pause", type: "button", hidden: true });
  const top = el("div", { class: "mt-top" }, back, el("div", { class: "grow" }, title), del, pauseBtn, primary);
  const barLeft = el("div", { class: "bar-left" });
  const clock = el("div", { class: "mt-clock num", "aria-live": "off" }, el("span", { class: "tell-icon", "aria-hidden": "true" }), el("span", { class: "c" }, "00:00"));
  const txBtn = iconBtn("sidebar", "Transkript ein- oder ausblenden", () => setTx(!txOpen)); txBtn.setAttribute("aria-pressed", "true");
  const bar = el("div", { class: "mt-bar" }, barLeft, el("span", { class: "sp" }), clock, txBtn);
  const head = el("div", { class: "mt-head" }, top, bar);

  // Körper: Notizen links, Transkript rechts
  const mainInner = el("div", { class: "inner" });
  const mainPane = el("div", { class: "pane mt-main" }, mainInner);
  const txInner = el("div", { class: "inner" }, el("h3", null, "Transkript"));
  const txList = el("div", { "aria-live": "polite" });
  txInner.append(txList);
  const txPane = el("aside", { class: "pane mt-tx", "aria-label": "Transkript" }, txInner);
  const body = el("div", { class: "mt-body" }, mainPane, txPane);
  const notices = el("div", { "aria-live": "polite" });
  head.append(notices);
  root.append(head, body);
  if (innerWidth < 900) setTx(false);

  function setTx(o) { txOpen = o; body.classList.toggle("tx-closed", !o); txBtn.setAttribute("aria-pressed", String(o)); txPane.setAttribute("aria-hidden", String(!o)); txPane.inert = !o; }

  let txSig = "";
  function renderTranscript(segs, started, markers) {
    const pauses = (markers || []).filter(k => k.kind);
    // Sprecher, Zeit und Text aller Blöcke: Sprecherwechsel („Raum“ → „Ich“) und Echo-Korrekturen zeichnen sofort neu.
    // Ohne Text zählt der Modus, denn der Hinweis hängt an ihm.
    const sig = [...segs, ...pauses].map(s => `${s.speaker}|${s.ts}|${s.text}`).join("\n") || mode;
    if (sig === txSig) return; txSig = sig;
    const atBottom = txPane.scrollTop + txPane.clientHeight >= txPane.scrollHeight - 30;
    if (!segs.length && !pauses.length) { txList.replaceChildren(el("div", { class: "tx-empty" }, mode === "draft" ? "Startet erst mit deinem Klick." : mode === "live" ? "Sobald jemand spricht, steht es hier." : "Kein Transkript.")); return; }
    let prev = null;
    // Stabil sortiert: „Fortgesetzt“ steht vor dem Satz zur selben Zeit
    const rows = [...pauses.map(k => ({ t: k.ts, k })), ...segs.map((s, i) => ({ t: segSec(s, started), s, i }))].sort((a, b) => a.t - b.t);
    txList.replaceChildren(...rows.map(({ t, k, s, i }) => {
      if (k) { prev = null; return el("div", { class: "tx-pause num" }, `${k.text} ${fmtClock(t)}`); }
      const who = speakerName(s.speaker), same = who === prev; prev = who;
      return el("div", { class: "tx-b" + (same ? " cont" : ""), "data-i": i, "data-t": t },
        same ? null : el("div", { class: "who" }, who, el("span", { class: "num" }, fmtClock(t))),
        el("div", { class: "txt" }, s.text));
    }));
    if (mode === "live" && atBottom) txPane.scrollTop = txPane.scrollHeight;
  }
  function showSeg(idx, sec) {
    if (!txOpen) setTx(true);
    let n = idx != null ? $(`.tx-b[data-i="${idx}"]`, txList) : null;
    if (!n && sec != null) { const all = $$(".tx-b", txList); n = all.filter(b => +b.dataset.t <= sec + .5).at(-1) || all[0]; }
    if (!n) return;
    $$(".tx-b.hit", txList).forEach(b => b.classList.remove("hit"));
    const go_ = () => { n.scrollIntoView({ block: "center", behavior: REDUCED ? "auto" : "smooth" }); n.classList.add("hit"); clearTimeout(n._t); n._t = setTimeout(() => n.classList.remove("hit"), 2200); };
    setTimeout(go_, txOpen ? 0 : 260);
  }

  // Notizen speichern (PUT, entprellt im Editor)
  const saveNote = async note => {
    const mid = mode === "draft" ? null : (active?.id || m?.id);
    if (!mid) { pendingNotes = pendingNotes.filter(n => n.noteId !== note.noteId).concat(note); return; }
    const drafts = noteDrafts.get(mid) || new Map();
    noteDrafts.set(mid, drafts);
    drafts.set(note.noteId, note);
    const result = await PUT(`/api/meetings/${encodeURIComponent(mid)}/notes`, note);
    if (drafts.get(note.noteId) === note) drafts.delete(note.noteId);
    if (!drafts.size) noteDrafts.delete(mid);
    if (m?.id === mid && result.meeting) m.notes = result.meeting.notes;
  };
  // Zeitachse für Notizen: Uhrzeit seit dem Start, sie läuft in der Pause weiter wie die Zeiten im Transkript.
  const elapsed = () => mode === "live" && active ? (Date.now() - toDate(active.startedAt)) / 1000 : mode === "done" ? (m?.endSec ?? m?.durationSec ?? 0) : 0;

  // Titel: beim Start mitgeben, danach sichern, wo das Backend es kann
  let titleSaved = "";
  title.addEventListener("keydown", e => { if (e.key === "Enter") title.blur(); if (e.key === "Escape") { title.value = titleSaved; title.blur(); } });
  title.addEventListener("change", async () => {
    const v = title.value.trim(); if (mode === "draft" || v === titleSaved) return;
    const mid = active?.id || m?.id;
    try { await POST(`/api/meetings/${encodeURIComponent(mid)}/title`, { title: v }); titleSaved = v; toast("Titel gesichert"); }
    catch (e) { title.value = titleSaved; if (e.status === 404) { title.readOnly = true; toast("Titel lässt sich hier noch nicht ändern", "err"); } else fail(e); }
  });

  /* --- Entwurf --- */
  function draft() {
    const lockView = () => root.classList.toggle("meeting-locked", privacy() !== "standard");
    lockView();
    mode = "draft"; back.hidden = false; del.hidden = true;
    title.readOnly = false;
    primary.textContent = "Starten"; primary.disabled = false;
    primary.onclick = start;
    const privSeg = seg([["standard", "Standard"], ["local", "Nur auf diesem Gerät"]], privacy(), v => { chosen = v; lockView(); }, "Speicherort", "sm");
    if (!privacy()) loadConfig().then(() => { if (chosen === null && mode === "draft") { privSeg.set(privacy()); lockView(); } }).catch(() => {});
    const modeSeg = seg(MODES, recMode, v => { recMode = v; }, "Aufnahmeart", "sm");
    const copy = el("button", { class: "btn sm ghost", type: "button" }, "Hinweis kopieren");
    copy.onclick = () => copyNotice(copy);
    barLeft.replaceChildren(privSeg, modeSeg, copy);
    if (S.query.title && !title.value) title.value = S.query.title;
    clock.className = "mt-clock num"; $(".c", clock).textContent = "00:00";
    notesBox = notesEditor({ notes: [], getSec: elapsed, onSave: saveNote });
    mainInner.replaceChildren(notesBox);
    renderTranscript([], new Date());
    setTimeout(() => title.focus(), 60);
  }
  async function copyNotice(btn) {
    try {
      const r = await POST("/api/meetings/notice", { mode: recMode, privacy: privacyToSend(chosen, privacy()) });
      if (await copyText(r.text)) { flashCopied(btn, "Hinweis kopiert"); return true; }
      toast("Kopieren ging nicht", "err");
    } catch (e) { fail(e); }
    return false;
  }
  // Einverständnis aller vor dem Start (§ 201 StGB). Liefert den Kanal oder null.
  function askConsent() {
    return new Promise(res => {
      let by = "verbal", agreed = false;
      const d = el("dialog", { class: "consent-dlg", "aria-labelledby": "cnT" });
      const ok = el("button", { class: "btn primary", type: "button", disabled: true }, "Starten");
      const chk = el("button", { type: "button", class: "chk", role: "checkbox", "aria-checked": "false", "aria-labelledby": "cnL" }); chk.innerHTML = ic("check");
      const toggle = () => { agreed = !agreed; chk.setAttribute("aria-checked", String(agreed)); ok.disabled = !agreed; };
      chk.onclick = toggle;
      const channel = selectEl(CONSENT_BY, by, "Wie haben alle zugestimmt?", v => { by = v; });
      const copy = el("button", { class: "btn sm", type: "button" }, "Hinweis kopieren");
      copy.onclick = async () => { if (await copyNotice(copy)) { by = "chat"; channel.value = "chat"; } };
      const label = MODES.find(([v]) => v === recMode)[1];
      d.append(
        el("div", { class: "dlg-h" }, el("div", null, el("h2", { id: "cnT" }, "Sind alle einverstanden?"),
          el("p", null, `${label}. Frag alle im Gespräch, bevor Tell mitschreibt. Ohne Zustimmung startet nichts (§ 201 StGB).`))),
        el("div", { class: "dlg-b" },
          el("div", { class: "consent-check" }, chk, el("span", { id: "cnL", onclick: toggle }, "Alle im Gespräch sind einverstanden")),
          channel, el("div", null, copy)),
        el("div", { class: "dlg-f" }, el("button", { class: "btn ghost", type: "button", onclick: () => d.close("no") }, "Abbrechen"), ok));
      ok.onclick = () => d.close("yes");
      d.addEventListener("close", () => { res(d.returnValue === "yes" && agreed ? by : null); d.remove(); });
      document.body.append(d); d.showModal(); chk.focus();
    });
  }
  async function start() {
    const by = await askConsent();
    if (!by) return;
    primary.disabled = true; primary.textContent = "Startet …";
    try {
      const r = await POST("/api/meetings/start", { privacy: privacyToSend(chosen, privacy()), mode: recMode, title: title.value.trim() || undefined, consent: { confirmed: true, by } });
      active = r.active; titleSaved = title.value.trim();
      history.replaceState(null, "", `#/meetings/${encodeURIComponent(active.id)}`); S.sub = active.id;
      refreshStatus();
      live(true);
      for (const n of pendingNotes) notesBox.enqueue({ ...n, anchorSec: 0 }); pendingNotes = [];
    } catch (e) { fail(e); primary.disabled = false; primary.textContent = "Starten"; }
  }

  /* --- Läuft --- */
  function live(keepNotes) {
    root.classList.toggle("meeting-locked", active.privacy !== "standard");
    mode = "live"; back.hidden = true; del.hidden = true;
    primary.textContent = "Stoppen"; primary.disabled = false; primary.onclick = stop;
    pauseBtn.hidden = false; pauseBtn.disabled = false;
    if (!keepNotes) title.value = active.title || "";
    titleSaved = title.value;
    const tag = el("span", { class: "meta mode-tag" }); if (active.privacy !== "standard") tag.append(iconNode("lock")); tag.append(active.privacy !== "standard" ? " Nur auf diesem Gerät" : "Standard");
    tag.append(` · ${active.modeLabel || "Schreibt mit"}`);
    const status = el("span", { class: "meta num live-status", role: "status" }, active.status || "");
    const meters = el("span", { class: "meta meters" }, trackMeter("mic", "Mikrofon"), trackMeter("system", "Call-Ton"));
    const marker = el("button", { class: "btn sm", type: "button", title: "Diese Stelle im Meeting markieren" }, "Marker");
    marker.onclick = async () => {
      marker.disabled = true;
      try { await POST(`/api/meetings/${encodeURIComponent(active.id)}/marker`, { text: "Wichtiger Moment" }); flashCopied(marker, "Markiert"); }
      catch (e) { fail(e); } finally { marker.disabled = false; }
    };
    barLeft.replaceChildren(tag, status, meters, marker);
    const paint = () => {
      const paused = !!active.paused;
      pauseBtn.textContent = paused ? "Fortsetzen" : "Pausieren";
      pauseBtn.title = paused ? "Im selben Meeting weiter mitschreiben" : "Mikrofon und Systemton ausschalten, das Meeting bleibt offen";
      meters.style.display = paused ? "none" : "inline-flex";
      marker.hidden = paused;
      clock.classList.toggle("paused", paused);
      clock.setAttribute("aria-label", `Aufnahme ${paused ? "pausiert" : "läuft"}`);
      clock.classList.toggle("alive", !paused && Math.max(active.micLevel || 0, active.sysLevel || 0) > .06);
      paintLive(status, meters);
      renderTranscript(active.paragraphs?.length ? active.paragraphs : active.segments || [], toDate(active.startedAt), active.markers);
      tickLive();
    };
    let switches = 0;
    pauseBtn.onclick = async () => {
      const paused = !!active.paused;
      switches++;
      pauseBtn.disabled = primary.disabled = true;
      pauseBtn.textContent = paused ? "Startet …" : "Pausiert …";
      try {
        const r = await POST(`/api/meetings/${paused ? "resume" : "pause"}`);
        if (mode !== "live") return;
        active = { ...active, ...r.active, seen: undefined };
      } catch (e) { fail(e); }
      finally { switches++; if (mode === "live") { pauseBtn.disabled = primary.disabled = false; paint(); } }
    };
    // Neutrale Uhr: Signalrot gehört nur der Aufnahme, nicht der Zeit. `className` der fertigen Ansicht nimmt es zurück.
    clock.classList.add("running");
    if (!keepNotes || !notesBox) { notesBox = notesEditor({ notes: active.notes || [], getSec: elapsed, onSave: saveNote }); mainInner.replaceChildren(notesBox); }
    paint();
    poll(async () => {
      const turn = switches;
      const r = await GET("/api/meetings");
      if (mode !== "live" || turn !== switches || pauseBtn.disabled) return; // Antwort von vor dem Umschalten
      if (!r.active || r.active.id !== active.id) { if (mode === "live") { await openDone(active.id); } return; }
      active = { ...active, ...r.active, seen: undefined };
      if (document.activeElement !== title && active.title != null && active.title !== titleSaved) { title.value = active.title; titleSaved = active.title; }
      paint();
    }, 400);
    poll(async () => tickLive(), 500);
  }
  function tickLive() { if (mode === "live") $(".c", clock).textContent = fmtClock(recordedSec(active)); }
  function trackMeter(key, label) {
    const bars = el("span", { class: "meter-inline", "aria-hidden": "true" }, ...Array.from({ length: 5 }, () => el("i")));
    return el("span", { class: "track", "data-track": key, title: label }, label, bars);
  }
  let warnSig = "";
  function paintLive(status, meters) {
    status.textContent = active.status || "";
    for (const t of $$(".track", meters)) {
      const tr = active.tracks?.[t.dataset.track] || {};
      const level = tr.level ?? (t.dataset.track === "mic" ? active.micLevel : active.sysLevel) ?? 0;
      // Pegel in dB: -60 dBFS leer, 0 dBFS voll, fünf Striche
      const lit = level > 0 ? Math.round((20 * Math.log10(level) + 60) / 12) : 0;
      $$("i", t).forEach((b, i) => b.classList.toggle("on", i < lit));
      t.dataset.health = tr.health || "ok";
      t.style.opacity = tr.health && tr.health !== "ok" ? ".55" : "";
    }
    const w = active.warning || "";
    if (w === warnSig) return; warnSig = w;
    notices.replaceChildren(...(w ? [el("div", { role: "alert", class: "track-warning" + (active.warningCalm ? " calm" : "") }, w)] : []));
  }
  async function stop() {
    primary.disabled = true; primary.textContent = "Sichert …";
    pauseBtn.hidden = true;
    mode = "processing";
    stopPagePolls();
    clock.classList.remove("live", "running", "alive", "paused");
    const stage = el("span", { class: "meta", role: "status" }, meetingPhase({ phase: "finalizing_audio" }));
    barLeft.append(stage);
    poll(async () => {
      const current = (await GET(`/api/meetings/${encodeURIComponent(active.id)}`)).meeting;
      if (mode === "processing" && current.lifecycle) {
        stage.textContent = meetingPhase(current.lifecycle);
        primary.textContent = current.lifecycle.phase === "transcribing" ? "Transkribiert …" : "Sichert …";
      }
    }, 500);
    if (notesBox) notesBox.inert = true;
    try { await notesBox?.flushAll(); } catch { /* Retry against the finished journal. */ }
    try {
      const r = await POST("/api/meetings/stop");
      stopWarning = r.warning || "";
      refreshStatus();
      const mid = r.id || r.meeting?.id || active.id;
      history.replaceState(null, "", `#/meetings/${encodeURIComponent(mid)}`); S.sub = mid;
      stopPagePolls();
      const drafts = notesBox?.pending() || [];
      if (drafts.length) {
        try { await notesBox.flushAll(); } catch { /* Keep drafts in memory until the next save. */ }
        if (r.meeting) mergeDrafts(r.meeting, drafts);
      }
      await openDone(mid, r.meeting);
    } catch (e) {
      stopPagePolls();
      if (notesBox) notesBox.inert = false;
      fail(e);
      const current = await GET("/api/meetings").catch(() => null);
      if (!current || current.active?.id === active.id) live(true);
      else await openDone(active.id);
    }
  }

  function mergeDrafts(meeting, drafts) {
    for (const n of drafts) {
      meeting.notes = (meeting.notes || []).filter(x => (x.id || x.noteId) !== n.noteId);
      if (n.text) meeting.notes.push({ id: n.noteId, text: n.text, anchorSec: n.anchorSec });
    }
  }

  /* --- Fertig --- */
  async function openDone(mid, preset) {
    stopPagePolls();
    pauseBtn.hidden = true;
    mode = "done";
    try { m = preset && preset.segments ? preset : (await GET(`/api/meetings/${encodeURIComponent(mid)}`)).meeting; }
    catch (e) { mainInner.replaceChildren(emptyState("warn", "Meeting nicht gefunden", e.message)); barLeft.replaceChildren(); primary.hidden = true; del.hidden = true; title.readOnly = true; title.value = "Meeting"; return; }
    if (["finalizing_audio", "transcribing"].includes(m.lifecycle?.phase)) {
      mode = "processing";
      primary.disabled = true; primary.textContent = "Verarbeitet …";
      barLeft.replaceChildren(el("span", { role: "status", class: "meta" }, meetingPhase(m.lifecycle)));
      poll(() => openDone(mid), 1000);
      return;
    }
    root.classList.toggle("meeting-locked", m.privacy !== "standard");
    mergeDrafts(m, noteDrafts.get(mid)?.values() || []);
    const syn = m.synthesis || null;
    tab = syn && pick(syn, "enrichedNotes", "enriched_notes")?.length ? "added" : (S.query.tab === "added" ? "added" : (m.notes?.length ? "notes" : "added"));
    if (S.query.tab) tab = S.query.tab === "added" ? "added" : "notes";
    renderDone();
    if (jumpSec != null) showSeg(null, jumpSec);
  }
  function renderDone() {
    back.hidden = false; del.hidden = false; primary.hidden = false;
    title.readOnly = false;
    title.value = m.title || pick(m.synthesis, "titleSuggestion", "title_suggestion") || ""; titleSaved = title.value;
    primary.textContent = m.privacy === "standard" ? "Exportieren" : "Export gesperrt";
    primary.disabled = m.privacy !== "standard";
    primary.onclick = async () => m.privacy === "standard" && (await copyText(meetingMarkdown(m))) ? toast("Als Markdown kopiert") : toast("Kopieren ging nicht", "err");
    const agents = (m.agentNotes || []).length > 0;
    if (tab === "agents" && !agents) tab = "notes";
    const tabs = seg([["notes", "Meine Notizen"], ["added", "Ergänzt"], ...(agents ? [["agents", "Agent-Notizen"]] : [])], tab, v => { tab = v; paintTab(); }, "Ansicht", "sm tabs");
    const meta = el("span", { class: "meta num" }, `${fmtDur(m.durationSec)}, ${m.privacy !== "standard" ? "Nur auf diesem Gerät" : "Standard"}`);
    if (m.captureWarning) notices.setAttribute("role", "alert");
    if (m.lifecycle) meta.append(" · " + meetingPhase(m.lifecycle));
    barLeft.replaceChildren(tabs, meta);
    notices.replaceChildren(...(m.pendingNotices || []).map(n => {
      const ack = el("button", { class: "btn sm", type: "button" }, "Gelesen");
      const row = el("div", { class: "row" }, el("div", { class: "lab" }, meetingPhase(n)), ack);
      ack.onclick = async () => {
        ack.disabled = true;
        try {
          await POST(`/api/meetings/${encodeURIComponent(m.id)}/acknowledge`, { noticeId: n.notice_id });
          m.pendingNotices = m.pendingNotices.filter(x => x.notice_id !== n.notice_id);
          row.remove();
        } catch (e) { ack.disabled = false; fail(e); }
      };
      return row;
    }));
    const drafts = noteDrafts.get(m.id);
    if (drafts?.size) {
      const retry = el("button", { class: "btn sm", type: "button" }, "Erneut sichern");
      retry.onclick = async () => {
        retry.disabled = true;
        try { for (const n of [...drafts.values()]) await saveNote(n); await openDone(m.id); }
        catch (e) { fail(e); retry.disabled = false; }
      };
      notices.prepend(el("div", { role: "alert" }, "Notizen noch nicht gesichert. ", retry));
    }
    if (stopWarning || m.captureWarning) notices.prepend(el("div", { role: "alert", class: "meta" }, stopWarning || m.captureWarning));
    clock.className = "mt-clock num"; $(".c", clock).textContent = fmtClock(m.durationSec);
    clock.removeAttribute("aria-label");
    renderTranscript(m.segments || [], toDate(m.startedAt), m.markers);
    paintTab();
  }
  function paintTab() {
    if (tab === "notes") {
      notesBox = notesEditor({ notes: m.notes || [], getSec: elapsed, onSave: async n => { await saveNote(n); const i = (m.notes ||= []).findIndex(x => (x.id || x.noteId) === n.noteId); const v = { id: n.noteId, text: n.text, anchorSec: n.anchorSec }; if (i >= 0) m.notes[i] = v; else m.notes.push(v); } });
      mainInner.replaceChildren(notesBox, shareCard());
    } else mainInner.replaceChildren(tab === "agents" ? agentView() : addedView(), shareCard());
  }
  const evChip = ev => {
    const sec = pick(ev, "tsSec", "ts_sec") ?? 0, idx = pick(ev, "segmentIndex", "segment_index");
    const b = el("button", { type: "button", class: "ev num", title: ev.quote ? `„${ev.quote}“` : null, "aria-label": `Beleg bei ${fmtClock(sec)}, ${speakerName(ev.speaker)}` });
    b.innerHTML = ic("quote"); b.append(`${fmtClock(sec)} ${speakerName(ev.speaker)}`);
    b.onclick = () => showSeg(idx, sec);
    return b;
  };
  // Text der Agenten immer als Textknoten: Markdown bleibt sichtbar, HTML bleibt Text.
  function agentView() {
    const wrap = el("div", null, el("div", { class: "meta agent-hint" }, "Von deinen Agents. „Meine Notizen“ bleiben unberührt."));
    for (const n of m.agentNotes) {
      const at = toDate(n.updatedAt), refs = n.evidence || [];
      wrap.append(el("article", { class: "card agent-note", "aria-label": `Agent-Notiz: ${n.title}` },
        el("div", { class: "t" }, n.title),
        el("div", { class: "s num" }, `von ${n.agentId}${at ? `, ${fmtDate(at)}` : ""}`),
        el("div", { class: "md" }, n.markdown),
        refs.length ? el("div", { class: "evs" }, ...refs.map(evChip)) : null,
        n.missingEvidence ? el("div", { class: "s" }, `${plural(n.missingEvidence, "Beleg", "Belege")} nicht mehr im Transkript`) : null));
    }
    return wrap;
  }
  function addedView() {
    const syn = m.synthesis;
    const wrap = el("div");
    if (!syn) {
      const run = el("button", { class: "btn", type: "button" }, "Ergänzen");
      run.onclick = () => resynth(run);
      wrap.append(el("div", { class: "card" }, emptyState("quote", "Noch nicht ergänzt", "Tell ergänzt deine Notizen nur mit wörtlichen Belegen aus dem Transkript.", run)));
      return wrap;
    }
    const enriched = pick(syn, "enrichedNotes", "enriched_notes") || [];
    const paper = el("div", { class: "paper done" });
    if (!enriched.length) paper.append(el("div", { class: "tx-empty indent" }, "Keine eigenen Notizen in diesem Meeting."));
    for (const n of enriched) {
      const adds = (n.additions || []).map(a => el("div", { class: "add-i" },
        a.kind === "decision" ? el("span", { class: "kind" }, "Beschluss") : null, a.text, ...(a.evidence || []).slice(0, 2).map(evChip)));
      paper.append(el("div", { class: "en" }, el("span", { class: "ts num" }, fmtClock(pick(n, "anchorSec", "anchor_sec"))), el("div", null, el("div", { class: "note" }, pick(n, "noteText", "note_text") || ""), ...adds)));
    }
    wrap.append(paper);
    const todos = syn.todos || [];
    if (todos.length) {
      const list = el("div", { class: "card m-entries" });
      todos.forEach((t, i) => {
        const chk = el("button", { type: "button", class: "chk", role: "checkbox", "aria-checked": String(!!t.done), "aria-label": t.text }); chk.innerHTML = ic("check");
        const row = el("div", { class: "todo" + (t.done ? " done" : "") }, chk, el("div", { class: "x" }, t.text, t.evidence ? evChip(t.evidence) : null), t.owner ? el("span", { class: "who" }, t.owner) : null);
        chk.onclick = async () => {
          const v = !t.done; t.done = v; chk.setAttribute("aria-checked", String(v)); row.classList.toggle("done", v);
          try { await PATCH(`/api/meetings/${encodeURIComponent(m.id)}/todos/${i}`, { done: v }); }
          catch (e) { t.done = !v; chk.setAttribute("aria-checked", String(!v)); row.classList.toggle("done", !v); fail(e); }
        };
        list.append(row);
      });
      wrap.append(el("div", { class: "syn-sect" }, "To-dos"), list);
    }
    const missed = pick(syn, "missedPoints", "missed_points") || [];
    if (missed.length) {
      const list = el("div", { class: "card m-entries" });
      missed.forEach(p => list.append(el("div", { class: "miss" }, el("div", { class: "h" }, p.heading), el("div", { class: "q" }, `„${p.excerpt}“`, p.evidence ? evChip(p.evidence) : null))));
      wrap.append(el("div", { class: "syn-sect" }, "Nicht notiert"), list);
    }
    const omitted = pick(syn, "omittedUnverifiedCount", "omitted_unverified_count") || 0;
    const again = el("button", { class: "link", type: "button" }, "Neu zusammenfassen");
    again.onclick = () => resynth(again);
    wrap.append(el("div", { class: "syn-foot num" }, omitted ? el("span", null, `${plural(omitted, "Aussage", "Aussagen")} ohne sicheren Beleg weggelassen`) : el("span", null, "Jede Ergänzung hat einen wörtlichen Beleg."), el("span", { class: "sp" }), again));
    return wrap;
  }
  async function resynth(btn) {
    btn.disabled = true; const prev = btn.textContent; btn.textContent = "Ergänzt …";
    try {
      const r = await POST(`/api/meetings/${encodeURIComponent(m.id)}/synthesize`);
      m = r.meeting || { ...m, synthesis: r.synthesis || m.synthesis };
      if (!r.meeting && !r.synthesis) m = (await GET(`/api/meetings/${encodeURIComponent(m.id)}`)).meeting;
      tab = "added"; renderDone(); toast("Neu zusammengefasst");
    } catch (e) { fail(e); btn.disabled = false; btn.textContent = prev; }
  }
  function shareCard() {
    const local = m.privacy !== "standard";
    const card = el("div", { class: "card share-card" });
    // Geräte-Sync
    card.append(el("div", { class: "row" }, el("div", { class: "lab" }, el("div", { class: "t" }, "Geräte-Sync"), el("div", { class: "s" }, local ? "Nur auf diesem Gerät. Export gesperrt." : "Geht verschlüsselt an deine Geräte."))));
    // KI-Agents
    const agentRow = el("div", { class: "row" });
    const paintAgent = shared => {
      const sw = switchEl(shared, async (v, b) => {
        try { await POST("/api/mcp/access", { meetingId: m.id, shared: v }); m = { ...m, sharedWithMcp: v }; toast(v ? "Für KI-Agents freigegeben" : "Freigabe zurückgenommen"); }
        catch (e) { b.setAttribute("aria-checked", String(!v)); fail(e); }
      }, "Für KI-Agents freigeben", local);
      agentRow.replaceChildren(el("div", { class: "lab" }, el("div", { class: "t" }, "Für KI-Agents freigeben"),
        local ? el("div", { class: "s lock-note" }, iconNode("lock"), "Nur auf diesem Gerät, für Agents gesperrt.") : el("div", { class: "s" }, "Verbundene Apps können es lesen und Marker hinzufügen, mit Schreibrecht auch Agent-Notizen, Titel, Ordner, Tags und Teilnehmer.")), el("div", { class: "ctl" }, sw));
    };
    // Der Server kennt auch die Freigabe über den ganzen Bereich „Meetings“ und einzelne Ausnahmen davon
    paintAgent(!local && !!pick(m, "sharedWithMcp", "shared_with_mcp"));
    card.append(agentRow);
    return card;
  }

  // Start: welcher Zustand?
  if (!id) { draft(); return; }
  try {
    const r = await GET("/api/meetings");
    if (r.active && r.active.id === id) { active = r.active; live(false); return; }
  } catch {}
  await openDone(id);
}
function meetingMarkdown(m) {
  const started = toDate(m.startedAt), syn = m.synthesis;
  const L = [`# ${m.title || "Meeting"}`, "", `${fmtDate(started)}, ${fmtDur(m.durationSec)}`, ""];
  const enriched = syn ? pick(syn, "enrichedNotes", "enriched_notes") || [] : [];
  if (enriched.length) {
    L.push("## Notizen", "");
    for (const n of enriched) {
      L.push(`- ${fmtClock(pick(n, "anchorSec", "anchor_sec"))} ${pick(n, "noteText", "note_text")}`);
      for (const a of n.additions || []) L.push(`  - ${a.kind === "decision" ? "Beschluss: " : ""}${a.text}${(a.evidence || [])[0] ? ` (${fmtClock(pick(a.evidence[0], "tsSec", "ts_sec"))} ${speakerName(a.evidence[0].speaker)})` : ""}`);
    }
    L.push("");
  } else if (m.notes?.length) { L.push("## Notizen", ""); m.notes.forEach(n => L.push(`- ${fmtClock(pick(n, "anchorSec", "anchor_sec"))} ${n.text}`)); L.push(""); }
  if (syn?.todos?.length) { L.push("## To-dos", ""); syn.todos.forEach(t => L.push(`- [${t.done ? "x" : " "}] ${t.text}${t.owner ? ` (${t.owner})` : ""}`)); L.push(""); }
  L.push("## Transkript", "");
  const pauses = (m.markers || []).filter(k => k.kind).map(k => [k.ts, `*${k.text} ${fmtClock(k.ts)}*`]);
  const lines = (m.segments || []).map(s => [segSec(s, started), `**${speakerName(s.speaker)}** (${fmtClock(segSec(s, started))}): ${s.text}`]);
  // Stabil sortiert: „Fortgesetzt“ steht vor dem Satz zur selben Zeit
  [...pauses, ...lines].sort((a, b) => a[0] - b[0]).forEach(([, line]) => L.push(line, ""));
  return L.join("\n").trim() + "\n";
}
