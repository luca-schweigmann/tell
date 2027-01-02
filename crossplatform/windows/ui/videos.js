/* ======================================================================
   VIDEOS  (Video mit Studio-Look, Zuschnitt und Export, App-Shots getrennt darunter, Link teilen)
   ====================================================================== */
const CLIP_PRIV = [["standard", "Standard"], ["local", "Nur auf diesem Gerät"], ["confidential", "Vertraulich"]];
const clipPrivLabel = p => (CLIP_PRIV.find(x => x[0] === p) || CLIP_PRIV[2])[1];
const REC = { kind: "video", mode: "screen", look: "obsidian", mic: true, camera: false, privacy: null };
// Solange hier nichts gewählt ist, gilt die Vorgabe aus Einstellungen › Aufnehmen
const recPrivacy = () => REC.privacy ?? S.config?.videoPrivacy;

function pageClips(root) {
  if (S.sub) return clipDetail(root, S.sub);
  let items = null, recoverable = [], sig = "", profileSeg = null;
  const recCard = el("div", { class: "card rec" });
  const recoverWrap = el("div");
  const grid = el("div", { "data-gallery": "videos" }, el("div", { class: "skel tall" }));
  const shotSect = el("div", { class: "sect", hidden: true }, "App-Shots");
  const shotGrid = el("div", { "data-gallery": "shots" });
  root.append(el("div", { class: "head" }, el("div", { class: "grow" }, el("h1", null, "Videos"))), recoverWrap, recCard, el("div", { class: "sect" }, "Letzte Videos"), grid, shotSect, shotGrid);

  /* Rekorder */
  function idle() {
    const kindSeg = seg([["video", "Video"], ["shot", "Foto"]], REC.kind, v => { REC.kind = v; idle(); }, "Art des Videos");
    const go_ = el("button", { class: "btn primary", type: "button" }, REC.kind === "video" ? "Aufnahme starten" : "Foto aufnehmen");
    const win = platformCaps().platform === "windows";   // Look und Kamera rendert nur Windows
    const opt = (label, ctl) => el("span", { class: "opt" }, label, ctl);
    const opts = el("div", { class: "rec-opts" },
      opt("Ziel", seg([["screen", "Bildschirm"], ["window", "Fenster"], ["region", "Bereich"]], REC.mode, v => REC.mode = v, "Ziel", "sm")));
    let note = null;
    if (REC.kind === "video") {
      opts.append(
        win ? opt("Look", seg([["obsidian", "Obsidian"], ["original", "Original"]], REC.look, v => REC.look = v, "Studio-Look", "sm")) : "",
        opt("Profil", profileSeg = seg(CLIP_PRIV, recPrivacy(), v => REC.privacy = v, "Profil", "sm")),
        el("div", { class: "rec-devices" }, el("span", { class: "opt" }, switchEl(REC.mic, v => REC.mic = v, "Mikrofon"), "Mikrofon"),
        win ? el("span", { class: "opt" }, switchEl(REC.camera, v => REC.camera = v, "Kamera"), "Kamera") : ""));
    } else {
      note = el("input", { class: "field rec-note", placeholder: "Notiz zum Foto (optional)", "aria-label": "Notiz zum Foto", maxlength: "500" });
      note.addEventListener("keydown", e => { if (e.key === "Enter") go_.click(); });
    }
    go_.onclick = () => REC.kind !== "video" ? shot(go_, note) : REC.mode === "region" ? pickRegion() : countdown();
    recCard.replaceChildren(...[el("div", { class: "rec-top" }, kindSeg, el("span", { class: "sp" }), go_), opts, note].filter(Boolean));
  }
  async function shot(btn, note) {
    btn.disabled = true; btn.textContent = REC.mode === "region" ? "Bereich aufziehen …" : "Nimmt auf …";
    try { const r = await POST("/api/clips/capture", { mode: REC.mode, note: note?.value.trim() || undefined }); toast("Foto gesichert"); await load(true); if (r.item?.id) flashInto($(`.clip[data-id="${CSS.escape(r.item.id)}"]`, shotGrid)); idle(); }
    catch (e) { fail(e); btn.disabled = false; btn.textContent = "Foto aufnehmen"; }
  }
  function countdown() {
    let n = 3, t;
    const num = el("div", { class: "n num", "aria-live": "assertive" }, String(n));
    const cancel = el("button", { class: "btn ghost", type: "button", onclick: () => { clearInterval(t); idle(); } }, "Abbrechen");
    recCard.replaceChildren(el("div", { class: "rec-live" }, el("div", { class: "count-down" }, num,
      el("div", { class: "lab" }, el("div", { class: "t" }, "Gleich geht es los"), el("div", { class: "s" }, REC.mode === "window" ? "Wechsle jetzt zum Fenster, das du zeigen willst." : "Der ganze Bildschirm wird aufgenommen."))), el("span", { class: "sp" }), cancel));
    cancel.focus();
    t = setInterval(() => {
      n -= 1;
      if (n > 0) { num.textContent = String(n); num.classList.remove("tick"); void num.offsetWidth; num.classList.add("tick"); return; }
      clearInterval(t); startVideo();
    }, 1000);
  }
  /* Bereich: erst aufziehen (Esc bricht ab), dann startet die Aufnahme ohne Countdown */
  function pickRegion() {
    recCard.replaceChildren(el("div", { class: "rec-live" }, el("div", { class: "lab" }, el("div", { class: "t" }, "Bereich aufziehen"),
      el("div", { class: "s" }, "Zieh mit der Maus ein Rechteck auf. Enter startet, Esc bricht ab."))));
    startVideo();
  }
  async function startVideo() {
    try {
      const r = await POST("/api/clips/record/start", { mode: REC.mode, studioStyle: REC.look, mic: REC.mic, camera: REC.camera, privacy: privacyToSend(REC.privacy, recPrivacy()) });
      liveBar(r.recording);
    } catch (e) { fail(e); idle(); }
  }
  let livePoll = null;
  function liveBar(rec) {
    const clock = el("div", { class: "rec-clock num" }, fmtShort(rec?.elapsedSec));
    const lvl = el("div", { class: "lvl", role: "meter", "aria-label": "Mikrofonpegel", "aria-valuemin": "0", "aria-valuemax": "100" }, ...Array.from({ length: 14 }, () => el("i")));
    const warn = el("div", { class: "s" }, rec?.mic === false ? "Ohne Mikrofon" : "Mikrofon an");
    const stopB = el("button", { class: "btn primary", type: "button" }, "Stoppen");
    const cancel = el("button", { class: "btn ghost", type: "button" }, "Abbrechen");
    const icon = el("span", { class: "tell-icon", role: "img" }), title = el("div", { class: "t", role: "status" });
    const head = (t, live) => { if (title.textContent === t) return; title.textContent = t; icon.setAttribute("aria-label", t); icon.style.animationPlayState = live ? "" : "paused"; };
    head("Aufnahme läuft", true);
    recCard.replaceChildren(el("div", { class: "rec-live" }, icon, el("div", { class: "lab" }, title, warn), lvl, clock, cancel, stopB));
    const bars = $$("i", lvl);
    const paint = st => {
      head("Aufnahme läuft", true);
      clock.textContent = fmtShort(st.elapsedSec);
      const k = Math.round(Math.max(0, Math.min(1, st.micLevel || 0)) * bars.length);
      bars.forEach((b, i) => b.className = i < k ? (i >= bars.length * .8 ? "hot" : "on") : "");
      lvl.setAttribute("aria-valuenow", Math.round((st.micLevel || 0) * 100));
      warn.textContent = st.warning || (st.mic === false ? "Ohne Mikrofon" : st.camera ? "Mikrofon und Kamera an" : "Mikrofon an");
    };
    livePoll?.stop();
    /* Ohne Antwort ist offen, ob die Aufnahme noch läuft: keine stehende Uhr zeigen. Stoppen und Abbrechen bleiben bedienbar. */
    const lost = () => {
      if (stopB.disabled) return;
      head("Aufnahmestand unbekannt", false);
      warn.textContent = "Tell meldet den Stand gerade nicht. Versucht es weiter.";
      clock.textContent = "–";
      for (const b of bars) b.className = "";
      lvl.setAttribute("aria-valuenow", "0");
    };
    let fails = 0;
    livePoll = poll(async () => {
      let r;
      try { r = await api("GET", "/api/clips/record/status", undefined, { timeoutMs: 3000 }); }
      catch (e) { if (e.status === 0 || ++fails >= 2) lost(); return; }     // wie die Statusanzeige: keine Antwort oder zweimal Fehler
      fails = 0;
      if (!r.recording) { livePoll.stop(); idle(); load(true); return; }
      paint(r.recording);
    }, 250);
    stopB.onclick = async () => {
      stopB.disabled = cancel.disabled = true; stopB.textContent = "Sichert …"; livePoll?.stop();
      try { const r = await POST("/api/clips/record/stop"); if (r.warning) toast(r.warning, "err"); else toast("Video gesichert"); go(`#/clips/${encodeURIComponent(r.item.id)}`); }
      catch (e) { fail(e); idle(); load(true); }
    };
    cancel.onclick = async () => {
      if (!await confirmDialog({ title: "Aufnahme verwerfen?", body: "Video und Ton dieser Aufnahme werden gelöscht.", confirm: "Verwerfen", danger: true })) return;
      livePoll?.stop();
      try { await POST("/api/clips/record/cancel"); toast("Aufnahme verworfen"); } catch (e) { fail(e); }
      idle();
    };
  }

  /* Galerie */
  function render() {
    if (recoverable.length) {
      const b = el("div", { class: "banner", role: "status" }); b.innerHTML = ic("tray");
      b.append(el("div", { class: "lab" }, el("div", { class: "t" }, recoverable.length === 1 ? "1 Aufnahme wurde unterbrochen" : `${recoverable.length} Aufnahmen wurden unterbrochen`),
        el("div", { class: "s num" }, `Der Ton ist gesichert (${recoverable.map(r => fmtShort(pick(r, "audioSec", "audio_sec"))).join(", ")}). Tell versucht beim nächsten Start, daraus ein Video zu machen.`)),
        el("button", { class: "btn", type: "button", onclick: discard }, "Verwerfen"));
      recoverWrap.replaceChildren(b);
    } else recoverWrap.replaceChildren();
    // Videos und App-Shots getrennt: App-Shot-Fotos tauchen nie in der Videos-Galerie auf
    const videos = items.filter(c => c.kind === "video"), shots = items.filter(c => c.kind !== "video");
    grid.replaceChildren(videos.length ? el("div", { class: "clips" }, ...videos.map(clipCard))
      : el("div", { class: "card" }, emptyState("clip", "Noch keine Videos", "Bildschirm, Fenster oder Bereich mit Ton aufnehmen, zuschneiden und teilen.")));
    shotSect.hidden = !shots.length;
    shotGrid.replaceChildren(...(shots.length ? [el("div", { class: "clips" }, ...shots.map(clipCard))] : []));
  }
  async function discard() {
    const ids = recoverable.map(r => r.id), many = ids.length > 1;
    if (!await confirmDialog({ title: many ? `${ids.length} Aufnahmen verwerfen?` : "Aufnahme verwerfen?", body: "Der gesicherte Ton wird gelöscht.", confirm: "Verwerfen", danger: true })) return;
    let note = "Verworfen";
    try {
      for (const id of ids) {
        // 409: während der Rückfrage gerettet oder schon weg. Kein Fehler, die Galerie zeigt gleich den neuen Stand.
        try { await DEL(`/api/clips/${encodeURIComponent(id)}/partial`); } catch (e) { if (e.status !== 409) throw e; note = e.message; }
      }
      toast(note);
    } catch (e) { fail(e); }
    load(true);
  }
  function clipCard(c) {
    const video = c.kind === "video";
    const img = el("img", { alt: "", loading: "lazy", decoding: "async", src: withToken(c.imageUrl || `/api/clips/${encodeURIComponent(c.id)}/image`) });
    img.onerror = () => img.remove();
    const shotBox = el("div", { class: "shot" }, img);
    if (video) { const p = el("span", { class: "dur-pill num" }); p.innerHTML = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M7 4.5v15l12.5-7.5z"/></svg>'; p.append(fmtShort(c.durationSec)); shotBox.append(p); }
    const s = el("div", { class: "s num" });
    if (c.privacy !== "standard") { s.append(iconNode("lock"), clipPrivLabel(c.privacy) + ", "); }
    else if (c.shareState === "shared" || c.shareUrl) s.append(iconNode("link"), "Geteilt, ");
    s.append(relTime(toDate(c.timestamp)));
    const card = el("div", { class: "card clip", role: "link", tabindex: "0", "data-id": c.id, "data-kind": video ? "video" : "shot", "aria-label": `${video ? "Video" : "App-Shot"}: ${c.title || c.note || "Ohne Titel"}` },
      shotBox, el("div", { class: "body" }, el("div", { class: "t" }, c.title || c.note || (video ? "Video" : "Foto")), s));
    const what = video ? "Video" : "App-Shot";
    const del = iconBtn("trash", `${what} löschen`, async e => {
      e.stopPropagation();
      if (!await askDelete(c)) return;
      try { await DEL(`/api/clips/${encodeURIComponent(c.id)}`); items = items.filter(x => x.id !== c.id); render(); toast(`${what} gelöscht`); } catch (err) { fail(err); }
    }, "del sm");
    card.append(del);
    const open = () => go(`#/clips/${encodeURIComponent(c.id)}`);
    card.addEventListener("click", open);
    card.addEventListener("keydown", e => { if (e.key === "Enter" && e.target === card) open(); });
    return card;
  }
  async function load(force) {
    try {
      const r = await GET("/api/clips");
      const nsig = JSON.stringify([(r.items || []).map(c => [c.id, c.title, c.privacy, c.shareState]), r.recoverable || []]);
      if (nsig === sig && !force) return; sig = nsig;
      items = r.items || []; recoverable = r.recoverable || []; render();
    } catch (e) { if (!items) grid.replaceChildren(emptyState("warn", "Videos laden nicht", e.message)); }
  }
  idle(); load();
  if (!recPrivacy()) loadConfig().then(() => profileSeg?.set(recPrivacy())).catch(() => {});
  GET("/api/clips/record/status").then(r => { if (r.recording) liveBar(r.recording); }).catch(() => {});
  poll(() => load(), 5000);
}

/* Pflicht-Rückfrage vor jedem Löschen (Karte und Detail) */
function askDelete(c) {
  const video = c.kind === "video";
  return confirmDialog({
    title: video ? "Video löschen?" : "App-Shot löschen?",
    body: c.shareUrl ? "Der geteilte Link wird zuerst gelöscht. Danach ist alles weg." : video ? "Video, Ton und Notiz sind danach weg." : "Bild und Notiz sind danach weg.",
    confirm: "Löschen", danger: true,
  });
}

/* Export: ganzes Video oder nur der Zuschnitt, landet unter Windows in „Videos › Tell“, sonst im Ordner `exports` der Tell-Daten */
function exportDialog(c) {
  return new Promise(res => {
    const d = el("dialog", { "aria-labelledby": "exT", class: "export-dlg" });
    const span = `${fmtShort(c.trimStart)} bis ${fmtShort(c.trimEnd)}`;
    let whole = !c.trimmed;
    const choice = seg([["trim", `Zuschnitt (${span})`], ["whole", "Ganzes Video"]], whole ? "whole" : "trim", v => whole = v === "whole", "Umfang", "sm");
    if (!c.trimmed) for (const b of $$("button", choice)) if (b.dataset.v === "trim") b.disabled = true;
    const ok = el("button", { class: "btn primary", type: "button" }, "Exportieren");
    d.append(
      el("div", { class: "dlg-h" }, el("div", null, el("h2", { id: "exT" }, "Video exportieren"), el("p", null, platformCaps().platform === "windows" ? "Als MP4-Datei in deinen Ordner Videos › Tell." : "Als MP4-Datei in den Ordner exports in deinen Tell-Daten."))),
      el("div", { class: "dlg-b" }, choice),
      el("div", { class: "dlg-f" }, el("button", { class: "btn ghost", type: "button", onclick: () => d.close("no") }, "Abbrechen"), ok));
    ok.onclick = () => d.close("yes");
    d.addEventListener("close", () => { res(d.returnValue === "yes" ? { whole } : null); d.remove(); });
    document.body.append(d); d.showModal(); ok.focus();
  });
}

async function clipDetail(root, id) {
  root.append(el("div", { class: "skel" }), el("div", { class: "skel tall" }));
  let c;
  try { c = (await GET(`/api/clips/${encodeURIComponent(id)}`)).item; }
  catch (e) { root.replaceChildren(backHead("Video", "#/clips", "Zurück zu Videos"), emptyState("warn", "Video nicht gefunden", e.message)); return; }
  const video = c.kind === "video";
  let editable = true;

  const back = el("button", { class: "back", type: "button", "aria-label": "Zurück zu Videos", onclick: () => go("#/clips") }); back.innerHTML = ic("back");
  const title = el("input", { class: "title-in", value: c.title || "", placeholder: "Ohne Titel", "aria-label": video ? "Titel des Videos" : "Titel des App-Shots", maxlength: "300" });
  const copyB = btnI("copy", video ? "Kopieren" : "Bild + Markdown kopieren", "", async () => { try { await POST(`/api/clips/${encodeURIComponent(c.id)}/copy`); flashCopied(copyB); } catch (e) { fail(e); } });
  const what = video ? "Video" : "App-Shot";
  const del = iconBtn("trash", `${what} löschen`, async () => {
    if (!await askDelete(c)) return;
    try { await DEL(`/api/clips/${encodeURIComponent(c.id)}`); toast(`${what} gelöscht`); go("#/clips"); } catch (e) { fail(e); }
  }, "danger");
  const head = el("div", { class: "head" }, back, el("div", { class: "grow" }, title), del, copyB);

  const player = el("div", { class: "player" });
  const vid = video ? el("video", { controls: true, playsinline: true, preload: "metadata", poster: withToken(c.imageUrl), src: withToken(c.videoUrl || `/api/clips/${encodeURIComponent(c.id)}/video`), "aria-label": c.title || "Video" }) : null;
  if (video) player.append(vid);
  else player.append(el("img", { alt: c.note || c.title || "App-Shot", src: withToken(c.imageUrl) }));

  /* Zuschnitt: Anfang und Ende wählen, der Player bleibt in den Grenzen; Export als eigene Datei */
  const trimCard = video ? el("div", { class: "card trim", "data-trim": "" }) : null;
  function paintTrim() {
    if (!video) return;
    const dur = Math.max(0.5, +c.durationSec || 0);
    let a = +(c.trimStart ?? 0), b = +(c.trimEnd ?? dur);
    if (!(b > a)) { a = 0; b = dur; }
    const range = (label, v) => el("input", { type: "range", class: "trim-range", min: "0", max: String(dur), step: "0.1", value: String(v), "aria-label": label });
    const start = range("Anfang", a), end = range("Ende", b);
    const span = el("div", { class: "s num", "aria-live": "polite" });
    const paintSpan = () => span.textContent = `${fmtShort(a)} bis ${fmtShort(b)}, Länge ${fmtShort(b - a)}`;
    start.oninput = () => { a = Math.min(+start.value, b - 0.5); start.value = a; paintSpan(); if (vid) vid.currentTime = a; };
    end.oninput = () => { b = Math.max(+end.value, a + 0.5); end.value = b; paintSpan(); if (vid) vid.currentTime = Math.max(a, b - 0.1); };
    paintSpan();
    const save = el("button", { class: "btn", type: "button" }, "Zuschnitt sichern");
    save.onclick = async () => {
      save.disabled = true;
      try { const r = await POST(`/api/clips/${encodeURIComponent(c.id)}/trim`, { start: a, end: b }); c = { ...c, ...r.item }; toast(c.trimmed ? "Zuschnitt gesichert" : "Ganzes Video bleibt"); paintTrim(); }
      catch (e) { fail(e); save.disabled = false; }
    };
    const reset = el("button", { class: "btn ghost", type: "button", disabled: !c.trimmed || null }, "Zurücksetzen");
    reset.onclick = async () => {
      try { const r = await POST(`/api/clips/${encodeURIComponent(c.id)}/trim`, { start: 0, end: dur }); c = { ...c, ...r.item }; toast("Zuschnitt entfernt"); paintTrim(); } catch (e) { fail(e); }
    };
    const exp = btnI("down", "Exportieren …", "primary", async () => {
      const pickd = await exportDialog(c); if (!pickd) return;
      exp.disabled = true;
      try { const r = await POST(`/api/clips/${encodeURIComponent(c.id)}/export`, { whole: pickd.whole }); toast(`Gespeichert: ${r.name}`); }
      catch (e) { fail(e); } finally { exp.disabled = false; }
    });
    trimCard.replaceChildren(
      el("div", { class: "row stack" }, el("div", { class: "lab" }, el("div", { class: "t" }, "Zuschneiden"), span),
        el("div", { class: "trim-ctl" }, el("label", null, "Anfang", start), el("label", null, "Ende", end))),
      el("div", { class: "row" }, el("div", { class: "lab" }, el("div", { class: "s" }, c.trimmed ? "Wiedergabe und Export nutzen den Zuschnitt. Das Original bleibt erhalten." : "Das Original bleibt immer erhalten.")),
        el("div", { class: "ctl" }, reset, save, exp)));
    trimCard.bounds = () => [a, b];
  }
  if (vid) {
    vid.addEventListener("play", () => { const [a, b] = trimCard.bounds?.() || [0, Infinity]; if (vid.currentTime < a || vid.currentTime >= b - 0.05) vid.currentTime = a; });
    vid.addEventListener("timeupdate", () => { const [, b] = trimCard.bounds?.() || [0, Infinity]; if (vid.currentTime >= b) { vid.pause(); vid.currentTime = b; } });
  }
  const meta = el("div", { class: "c-meta num" }, [fmtDate(toDate(c.timestamp)), video ? fmtShort(c.durationSec) : null, video ? (c.studioStyle === "original" ? "Original" : "Obsidian-Look") : (c.windowTitle || null)].filter(Boolean).join(", "));

  const note = el("textarea", { class: "field c-note", rows: "2", placeholder: "Notiz hinzufügen", "aria-label": "Notiz" }); note.value = c.note || "";
  async function saveMeta(field, value, input) {
    if (!editable || value === (c[field] || "")) return;
    try { const r = await POST(`/api/clips/${encodeURIComponent(c.id)}`, { [field]: value }); c = r.item || { ...c, [field]: value }; toast("Gesichert"); }
    catch (e) { input.value = c[field] || ""; if (e.status === 404 || e.status === 405) { editable = false; title.readOnly = note.readOnly = true; toast("Bearbeiten geht hier noch nicht", "err"); } else fail(e); }
  }
  title.addEventListener("keydown", e => { if (e.key === "Enter") title.blur(); });
  title.addEventListener("change", () => saveMeta("title", title.value.trim(), title));
  note.addEventListener("change", () => saveMeta("note", note.value.trim(), note));

  const privRow = el("div", { class: "row" }, el("div", { class: "lab" }, el("div", { class: "t" }, "Profil"), el("div", { class: "s" }, "Nur im Standardprofil kannst du einen Link teilen.")),
    el("div", { class: "ctl" }, seg(CLIP_PRIV, CLIP_PRIV.some(([v]) => v === c.privacy) ? c.privacy : "confidential", async v => {
      try { const r = await POST(`/api/clips/${encodeURIComponent(c.id)}/privacy`, { privacy: v }); c = r.item || { ...c, privacy: v }; if (r.warning) toast(r.warning, "err"); else toast(`Profil: ${clipPrivLabel(v)}`); paintShare(); }
      catch (e) { fail(e); }
    }, "Profil", "sm")));
  if (!CLIP_PRIV.some(([v]) => v === c.privacy)) {
    for (const button of $$("button", privRow)) button.disabled = true;
  }
  const shareRow = el("div", { class: "row stack" });
  const drawer = el("div", { class: "acc" });
  const card = el("div", { class: "card" }, privRow, video ? shareRow : null, video ? drawer : null);

  let worker = null, sharePoll = null;
  function paintShare(state) {
    if (!video) return;
    sharePoll?.stop(); sharePoll = null;
    const st = state || c.shareState || (c.shareUrl ? "shared" : "none");
    const lab = (t, s) => el("div", { class: "lab" }, el("div", { class: "t" }, t), s);
    if (c.privacy !== "standard") {
      shareRow.replaceChildren(lab("Link teilen", el("div", { class: "s lock-note" }, iconNode("lock"), "Bleibt auf diesem Gerät, nichts wird hochgeladen.")));
      drawer.classList.remove("open"); return;
    }
    if (st === "uploading") {
      shareRow.replaceChildren(lab("Link teilen", el("div", { class: "s" }, "Lädt hoch … Du kannst weiterarbeiten.")), el("div", { class: "ctl" }, el("button", { class: "btn", type: "button", disabled: true }, "Lädt hoch …")));
      sharePoll = poll(async () => {
        const r = await GET(`/api/clips/${encodeURIComponent(c.id)}/share`);
        if (r.state !== "uploading") { c.shareUrl = r.url || null; c.shareState = r.state; c.shareError = r.error; paintShare(); if (r.state === "shared") toast("Link ist bereit"); }
      }, 1000);
      polls.push(sharePoll);
      return;
    }
    if (st === "shared" && c.shareUrl) {
      const url = el("input", { class: "field", readonly: true, value: c.shareUrl, "aria-label": "Geteilter Link" });
      url.onfocus = () => url.select();
      const copy = btnI("copy", "Link kopieren", "primary", async () => (await copyText(c.shareUrl)) ? flashCopied(copy) : toast("Kopieren ging nicht", "err"));
      const rm = el("button", { class: "btn ghost danger", type: "button" }, "Link löschen");
      rm.onclick = async () => {
        if (!await confirmDialog({ title: "Link löschen?", body: "Wer den Link hat, sieht das Video danach nicht mehr.", confirm: "Link löschen", danger: true })) return;
        rm.disabled = true;
        try { const r = await DEL(`/api/clips/${encodeURIComponent(c.id)}/share`); c = r.item || { ...c, shareUrl: null, shareState: "none" }; c.shareState = "none"; c.shareUrl = null; toast("Link gelöscht"); paintShare(); } catch (e) { fail(e); rm.disabled = false; }
      };
      shareRow.replaceChildren(lab("Geteilter Link", el("div", { class: "s" }, worker?.host ? `Über ${worker.host}` : "Jeder mit dem Link kann es ansehen.")), el("div", { class: "share-url" }, url, copy, rm));
      return;
    }
    const share = el("button", { class: "btn primary", type: "button" }, st === "error" ? "Erneut versuchen" : "Link teilen");
    share.onclick = async () => {
      if (worker && !worker.configured) { openDrawer(); return; }
      share.disabled = true;
      try { await POST(`/api/clips/${encodeURIComponent(c.id)}/share`); c.shareState = "uploading"; paintShare("uploading"); }
      catch (e) { if (e.status === 409 && /Video-Server|eingerichtet/i.test(e.message)) { worker = { configured: false }; openDrawer(); } else fail(e); share.disabled = false; }
    };
    shareRow.replaceChildren(lab("Link teilen", el("div", { class: "s" }, st === "error" ? (c.shareError || "Hochladen ging nicht.") : "Lädt das Video auf deinen eigenen Video-Server.")), el("div", { class: "ctl" }, share));
  }
  function openDrawer() {
    const url = el("input", { class: "field", type: "url", placeholder: "https://videos.example.com", "aria-label": "Adresse des Video-Servers", autocomplete: "off", spellcheck: "false" });
    const tok = el("input", { class: "field", type: "password", placeholder: "Zugangsschlüssel", "aria-label": "Zugangsschlüssel des Video-Servers", autocomplete: "off" });
    const save = el("button", { class: "btn", type: "button" }, "Verbinden und teilen");
    const err = el("div", { class: "err", role: "alert" });
    save.onclick = async () => {
      err.textContent = "";
      if (!url.value.trim()) return url.focus(); if (!tok.value.trim()) return tok.focus();
      save.disabled = true;
      try {
        worker = await POST("/api/clips/worker", { url: url.value.trim(), token: tok.value.trim() });
        drawer.classList.remove("open");
        await POST(`/api/clips/${encodeURIComponent(c.id)}/share`); c.shareState = "uploading"; paintShare("uploading");
      } catch (e) { err.textContent = e.message; save.disabled = false; }
    };
    drawer.replaceChildren(el("div", null, el("div", { class: "drawer" },
      el("div", { class: "hint" }, "Einmal einrichten: dein eigener Video-Server. Der Zugangsschlüssel bleibt auf diesem Gerät."), url, tok, el("div", null, save), err)));
    requestAnimationFrame(() => { drawer.classList.add("open"); setTimeout(() => url.focus(), 120); });
  }

  const kids = [head, player, meta, ...(video ? [el("div", { class: "sect" }, "Zuschneiden und exportieren"), trimCard] : []), el("div", { class: "sect" }, video ? "Teilen" : "Profil"), card, el("div", { class: "sect" }, "Notiz"), note];
  if (c.transcript) kids.push(el("div", { class: "sect" }, "Transkript"), el("div", { class: "card c-tx" }, c.transcript));
  paintTrim();
  root.replaceChildren(...kids);
  // App-Shot: Kopieren ist die Hauptaktion; Video: Link teilen
  if (!video) copyB.classList.add("primary");
  paintShare();
  if (video) GET("/api/clips/worker").then(w => { worker = w; if (c.shareState === "shared") paintShare(); }).catch(() => {});
}
