/* ======================================================================
   VERLAUF  (dichte Liste nach Tagen, echtes App-Icon, Hover-Aktionen)
   ====================================================================== */
/* ---------- Wort-Korrektur im Verlauf: Klick aufs Wort → ändern oder merken ---------- */
const WORD_RE = /\p{L}[\p{L}\p{N}'’\-]*/gu;
function replaceExactWords(text, heard, fixed) {
  let out = "", last = 0, m;
  const re = new RegExp(WORD_RE.source, "gu");
  while ((m = re.exec(text))) {
    out += text.slice(last, m.index) + (m[0] === heard ? fixed : m[0]);
    last = m.index + m[0].length;
  }
  return out + text.slice(last);
}
function paintWords(host, text, onWord) {
  host.replaceChildren();
  let last = 0, m;
  const re = new RegExp(WORD_RE.source, "gu");
  while ((m = re.exec(text))) {
    if (m.index > last) host.append(text.slice(last, m.index));
    const word = m[0];
    const b = el("button", { type: "button", class: "hit-word", title: `„${word}“ korrigieren`, "data-word": word }, word);
    b.addEventListener("click", e => {
      e.stopPropagation();
      if (getSelection().toString()) return;
      onWord(word);
    });
    host.append(b);
    last = m.index + word.length;
  }
  if (last < text.length) host.append(text.slice(last));
}
function wordCorrectionDialog(heard) {
  return new Promise(resolve => {
    const id = "wc" + Math.random().toString(36).slice(2, 8);
    const d = el("dialog", { class: "corr-dialog", "aria-labelledby": id });
    const input = el("input", { class: "field", value: heard, "aria-label": "Richtige Schreibweise", autocomplete: "off", spellcheck: "false", maxlength: "80" });
    const preview = el("div", { class: "corr-preview", "aria-live": "polite" });
    const err = el("div", { class: "err", role: "alert" });
    const updatePreview = () => { preview.textContent = input.value.trim() ? `„${heard}“ → „${input.value.trim()}“` : ""; };
    input.addEventListener("input", () => { err.textContent = ""; updatePreview(); });
    const cancel = el("button", { class: "btn ghost", type: "button" }, "Abbrechen");
    const once = el("button", { class: "btn", type: "button" }, "Nur diesmal ändern");
    const remember = el("button", { class: "btn primary", type: "submit" }, "Korrigieren und merken");
    const finish = () => {
      const fixed = input.value.trim();
      if (!fixed) { err.textContent = "Schreib zuerst die richtige Schreibweise."; input.focus(); return; }
      if (fixed === heard) { err.textContent = "Die Schreibweise ist noch dieselbe."; input.focus(); return; }
      d.close("remember");
    };
    cancel.onclick = () => d.close("cancel");
    once.onclick = () => {
      const fixed = input.value.trim();
      if (!fixed) { err.textContent = "Schreib zuerst die richtige Schreibweise."; input.focus(); return; }
      if (fixed === heard) { err.textContent = "Die Schreibweise ist noch dieselbe."; input.focus(); return; }
      d.close("once");
    };
    const form = el("form", { novalidate: true },
      el("div", { class: "dlg-b" },
        el("p", { class: "corr-heard" }, "Gehört als ", el("b", null, `„${heard}“`)),
        el("div", null, el("label", { class: "lbl", for: id }, "Richtige Schreibweise"), input),
        preview, err),
      el("div", { class: "dlg-f" }, cancel, once, remember));
    form.addEventListener("submit", e => { e.preventDefault(); finish(); });
    d.addEventListener("keydown", e => { if (e.key === "Escape") { e.preventDefault(); d.close("cancel"); } });
    d.addEventListener("close", () => {
      const rv = d.returnValue, fixed = input.value.trim();
      d.remove();
      resolve((rv === "once" || rv === "remember") ? { fixed, remember: rv === "remember" } : null);
    });
    d.append(
      el("div", { class: "dlg-h" }, el("div", null, el("h2", { id }, "Wie schreibt man das Wort?"), el("p", null, "Nur dieses Diktat ändern oder die Schreibweise für alle künftigen merken."))),
      form);
    document.body.append(d);
    d.showModal();
    updatePreview();
    setTimeout(() => { input.focus(); input.select(); }, 30);
  });
}

/* Tray „Verlauf öffnen“: der Status bringt die gewünschte Seite einmal mit */
document.addEventListener("tell:status", () => {
  const st = S.status;
  if (!st?.openPage || st.openedPage) return;
  st.openedPage = true;
  go({ verlauf: "#/verlauf", einstellungen: "#/einstellungen" }[st.openPage] || "#/verlauf");
});

/* Datei-Transkription: die Datei geht roh als Body an POST /api/history/transcribe?name=… (kein Base64, keine Kopie im DOM) */
const MAX_IMPORT_BYTES = 70 * 1024 * 1024;
const AUDIO_ACCEPT = ".wav,.mp3,.m4a,.mp4,.wma,.aac,.flac,.ogg,.webm,.mov,audio/*,video/*";

/* ======================================================================
   VERLAUF  (dichte Liste nach Tagen, echtes App-Icon, Hover-Aktionen)
   ====================================================================== */
function pageVerlauf(root) {
  let items = null, sig = "", fixing = 0, rescueSig = "", rescueCard;
  const banner = el("div");
  /* Rettungskarte: Diktat, das nicht im Feld ankam (oben im Verlauf) */
  const rescueSlot = el("div", { class: "rescue-slot" });
  /* „Gelernt: X → Y“ mit Rückgängig nach einer Volltext-Korrektur */
  const learnSlot = el("div", { class: "learn-slot" });
  const list = el("div", null, el("div", { class: "skel" }), el("div", { class: "skel" }), el("div", { class: "skel" }));
  const head = el("div", { class: "head" }, el("div", { class: "grow" }, el("h1", null, "Verlauf")));
  const isLinux = platformCaps().platform === "linux";
  const actions = [{ icon: "wave", label: "Diktat üben", cls: "practice", onclick: () => onboarding(2) }];
  /* Unter Linux fügt Tell am Cursor ein, und der steht nach dem Klick in diesem Fenster. Erst wenn der Nutzer ins Zielfeld
     gewechselt ist, geht der Auftrag raus, sonst landete der Text in Tell und gälte als eingefügt. Andere Seite, andere
     oder verworfene Karte: das Warten endet sofort, und es wird nichts eingefügt. */
  let waiting = null;
  const stopWaiting = () => { waiting?.abort(); waiting = null; };
  polls.push({ stop: stopWaiting });
  async function targetWindow() {
    if (!isLinux) return;
    stopWaiting();
    const { signal } = waiting = new AbortController();
    const pause = ms => new Promise((done, stop) => {
      const t = setTimeout(done, ms);
      signal.addEventListener("abort", () => { clearTimeout(t); stop(Object.assign(new Error("Nicht eingefügt."), { cancelled: true })); }, { once: true });
    });
    const focused = () => document.hasFocus();
    if (focused()) toast("Klick jetzt in das Feld für deinen Text.");
    for (const end = Date.now() + 15000; focused() && Date.now() < end;) await pause(100);
    await pause(600); // bis das Zielfeld den Cursor hat
    if (focused()) throw new Error("Nicht eingefügt. Klick nach „Einfügen“ in das Feld für deinen Text.");
  }
  async function insertLast(btn) {
    if (!btn || btn.disabled) return;
    btn.disabled = true;
    try { await targetWindow(); await POST("/api/history/last/insert"); toast("Letztes Diktat eingefügt"); }
    catch (e) { if (!e.cancelled) fail(e); }
    finally { btn.disabled = false; }
  }
  if (isLinux) actions.push({ icon: "arrowRight", label: "Letztes Diktat hier einfügen", cls: "insert-last", onclick: e => insertLast(e.currentTarget) });
  const canImport = !isLinux;
  if (canImport) {
    const picker = el("input", { type: "file", accept: AUDIO_ACCEPT, hidden: true, "aria-label": "Audiodatei wählen" });
    picker.onchange = () => { const f = picker.files?.[0]; picker.value = ""; if (f) importFile(f); };
    head.append(picker);
    actions.push({ icon: "plus", label: "Datei transkribieren", cls: "import-file", onclick: () => picker.click() });
    root.addEventListener("dragover", e => { if ([...(e.dataTransfer?.types || [])].includes("Files")) { e.preventDefault(); root.classList.add("dropping"); } });
    root.addEventListener("dragleave", e => { if (e.target === root) root.classList.remove("dropping"); });
    root.addEventListener("drop", e => {
      const f = e.dataTransfer?.files?.[0];
      root.classList.remove("dropping");
      if (!f) return;
      e.preventDefault();
      importFile(f);
    });
  }
  async function importFile(file) {
    if (file.size > MAX_IMPORT_BYTES) return toast("Datei zu groß (max. 70 MB)", "err");
    try {
      toast(`${file.name} wird transkribiert …`);
      await api("POST", `/api/history/transcribe?name=${encodeURIComponent(file.name)}`, undefined, { raw: file, timeoutMs: 300000 });
    } catch (e) { fail(e); }
  }
  const more = moreMenu(actions), practice = $(".practice", more), insertLastBtn = $(".insert-last", more);
  head.append(more);
  refreshActions();
  root.append(head, rescueSlot, learnSlot, banner, list);

  function renderRescue(r) {
    const nsig = r ? JSON.stringify([r.cardId, r.text, r.inserting]) : "";
    if (nsig === rescueSig) return;
    rescueSig = nsig;
    if (r?.cardId !== rescueCard) stopWaiting();
    rescueCard = r?.cardId;
    if (!r) { rescueSlot.replaceChildren(); return; }
    const gone = () => { stopWaiting(); rescueSig = ""; rescueCard = undefined; rescueSlot.replaceChildren(); };
    /* 409: seit der Anzeige kam ein neueres Diktat. Der Klick galt der alten Karte, also jetzt die aktuelle zeigen. */
    const failed = e => { if (e.status === 409 && e.data && "rescue" in e.data) renderRescue(e.data.rescue); fail(e); };
    const copyB = btnI("copy", "Kopieren", "sm rescue-copy", async () => {
      try { await POST("/api/rescue/copy", { id: r.cardId }); flashCopied(copyB); }
      catch (e) { if (e.status === 409) { failed(e); return; } if (await copyText(r.text)) flashCopied(copyB); else fail(e); }
    });
    const insertB = btnI("arrowRight", "Einfügen", "sm primary rescue-insert", async () => {
      insertB.disabled = true;
      try { await targetWindow(); await POST("/api/history/last/insert", { id: r.cardId }); gone(); toast("Eingefügt"); }
      catch (e) { insertB.disabled = false; if (!e.cancelled) failed(e); }
    });
    if (!isLinux) insertB.title = "Strg+Alt+V";
    if (r.inserting) insertB.disabled = true;
    const card = el("div", { class: "banner rescue", role: "status", "data-rescue": r.id });
    card.innerHTML = ic("warn");
    card.append(
      el("div", { class: "lab" },
        el("div", { class: "t" }, `Nicht eingefügt – ${r.detail && r.detail !== "Nicht eingefügt" ? r.detail : "gesichert"}`),
        el("div", { class: "s rescue-text" }, r.text)),
      copyB, insertB,
      iconBtn("x", "Verwerfen", async () => {
        stopWaiting();
        try { await POST("/api/rescue/dismiss", { id: r.cardId }); gone(); } catch (e) { failed(e); }
      }, "sm rescue-dismiss"));
    rescueSlot.replaceChildren(card);
  }

  // `undoId`: „Rückgängig“ gilt nur diesem Lern-Vorgang, nicht einem späteren
  function showLearned(label, undoId) {
    if (!label) return;
    const undo = btnI("back", "Rückgängig", "sm learn-undo", async () => {
      undo.disabled = true;
      try {
        const r = await DEL("/api/history/learned", undoId ? { id: undoId } : undefined);
        learnSlot.replaceChildren(); toast(r.undone === 0 ? "Nichts mehr zurückzunehmen." : "Rückgängig gemacht");
      }
      catch (e) { undo.disabled = false; fail(e); }
    });
    const note = el("div", { class: "banner calm learned", role: "status" });
    note.innerHTML = ic("check");
    note.append(el("div", { class: "lab" }, el("div", { class: "t" }, label)), undo,
      iconBtn("x", "Hinweis ausblenden", () => learnSlot.replaceChildren(), "sm"));
    learnSlot.replaceChildren(note);
  }
  function refreshActions() {
    practice.hidden = !items?.length || !!S.status?.recording || !!S.status?.busy;
    if (!insertLastBtn) return more.refresh();
    const n = S.status?.pending || 0;
    const salvage = (items || []).some(i => i.status === "pending" || i.status === "failed" || i.quarantined);
    insertLastBtn.hidden = !(n > 0 || salvage || (items && items.length > 0));
    more.refresh();
  }

  function renderBanner() {
    /* Nicht Verstandenes wartet nicht auf Text: es steht mit eigenem Hinweis in der Liste */
    const n = Math.max(0, (S.status?.pending || 0) - (S.status?.notUnderstood || 0));
    refreshActions();
    const first = $(".first-use", list);
    if (first) explainFirstUse(first);
    if (!n) { banner.replaceChildren(); delete banner.dataset.n; localStorage.removeItem("tell.pendingHidden"); return; }
    // Ausgeblendet bleibt ausgeblendet, bis neue Aufnahmen dazukommen. Das Audio bleibt unberührt.
    const hidden = +(localStorage.getItem("tell.pendingHidden") || 0);
    // Weniger als beim Ausblenden: Wasserstand mitsenken, damit die nächste neue Aufnahme das Banner wieder zeigt
    if (n < hidden) localStorage.setItem("tell.pendingHidden", String(n));
    if (n <= hidden) { banner.replaceChildren(); banner.dataset.n = n; return; }
    if (banner.dataset.n === String(n) && banner.firstChild) return;
    banner.dataset.n = n;
    const btn = el("button", { class: "btn", type: "button" }, "Jetzt umwandeln");
    btn.onclick = async () => {
      btn.disabled = true; btn.textContent = "Wandelt um …";
      try { const r = await POST("/api/history/recover"); toast(r.recovered != null ? `${plural(r.recovered, "Aufnahme", "Aufnahmen")} umgewandelt` : "Aufnahmen werden umgewandelt"); await refreshStatus(); await load(true); }
      catch (e) { fail(e); btn.disabled = false; btn.textContent = "Jetzt umwandeln"; }
    };
    const b = el("div", { class: "banner calm", role: "status" });
    b.innerHTML = ic("tray");
    b.append(el("div", { class: "lab" }, el("div", { class: "t" }, n === 1 ? "1 Aufnahme wartet auf Text" : `${n} Aufnahmen warten auf Text`), el("div", { class: "s" }, "Das Audio ist gesichert.")), btn);
    if (isLinux) b.append(btnI("arrowRight", "Letztes Diktat hier einfügen", "sm", e => insertLast(e.currentTarget)));
    b.append(iconBtn("x", "Hinweis ausblenden", () => { localStorage.setItem("tell.pendingHidden", String(n)); banner.replaceChildren(); }, "sm"));
    banner.replaceChildren(b);
  }

  function explainFirstUse(first) {
    const { error, ready, detail } = modelStatus();
    const st = S.status || {};
    const title = st.recording ? "Ich höre zu …" : st.busy ? "Ich schreibe …" : error || "Dein erstes Diktat.";
    const hint = st.recording ? "Lass die Taste los, wenn du fertig bist." : st.busy ? "Dein Text erscheint gleich hier." :
      detail || (ready ? `${readyHint(st.hotkey, S.config?.activationMode)}. Deine Diktate findest du hier wieder.` : "Das Sprachmodell lädt. Tell sichert deine Aufnahmen.");
    const label = $("h2", first), p = $("p", first);
    if (label.textContent !== title) label.textContent = title;
    const stopped = st.daemon === false;
    const guide = stopped ? "Starte Tell im Terminal, um zu diktieren." : hint;
    if (p.textContent !== guide) p.textContent = guide;
    $(".start-service", first).hidden = !stopped;
    $(".reopen", first).disabled = !!(st.recording || st.busy);
  }

  function render() {
    if (!items) return;
    refreshActions();
    if (!items.length) {
      const first = el("div", { class: "first-use" }, signet(), el("h2"), el("p"),
        btnI("copy", START_COMMAND, "start-service", async e => {
          const button = e.currentTarget;
          if (await copyText(START_COMMAND)) flashCopied(button, "Befehl kopiert");
          else toast("Kopieren ging nicht", "err");
        }),
        btnI("wave", "Einrichtung öffnen", "primary reopen", () => onboarding()));
      $(".start-service", first).setAttribute("aria-label", "Befehl zum Starten des Tell-Dienstes kopieren");
      explainFirstUse(first);
      list.replaceChildren(first);
      return;
    }
    const groups = new Map();
    for (const it of items) { const k = dayLabel(toDate(it.timestamp)); if (!groups.has(k)) groups.set(k, []); groups.get(k).push(it); }
    const frag = document.createDocumentFragment();
    for (const [day, arr] of groups) {
      frag.append(el("div", { class: "day", role: "heading", "aria-level": "2" }, day));
      const g = el("div", { role: "list" });
      arr.forEach(it => g.append(histItem(it)));
      frag.append(g);
    }
    list.replaceChildren(frag);
    if (S.flash) { const n = $(`.h-item[data-id="${CSS.escape(S.flash)}"]`, list); S.flash = null; if (n) { openItem(n, true); flashInto(n); } }
  }
  function openItem(wrap, o) {
    wrap.classList.toggle("open", o);
    $(".acc", wrap).classList.toggle("open", o);
    $(".h-main", wrap).setAttribute("aria-expanded", String(o));
  }

  /* Nur auf Klick: dieselbe Sprachwahl führt zum selben Ergebnis, von selbst versucht Tell es nicht noch einmal */
  async function convertAgain(btn) {
    btn.disabled = true; btn.textContent = "Wandelt um …";
    try {
      await POST("/api/history/recover");
      toast("Wird erneut umgewandelt");
      const waiting = () => items?.some(i => i.id === btn.dataset.again && i.notUnderstood);
      for (let i = 0; i < 20 && btn.isConnected && waiting(); i++) {
        await new Promise(r => setTimeout(r, 1000));
        if (!fixing) await load();
      }
    } catch (e) { fail(e); }
    btn.disabled = false; btn.textContent = "Erneut umwandeln";
  }

  function histItem(it) {
    const d = toDate(it.timestamp);
    /* Offen, aber schon erkannt, in einer Schrift, die keine gewählte Sprache benutzt */
    const missed = !!it.notUnderstood;
    /* Abgebrochen oder dauerhaft gescheitert: Das Audio bleibt, aber von selbst kommt kein Text mehr */
    const stuck = !it.text && (it.aborted ? "Abgebrochen" : it.quarantined ? "Nicht umgewandelt" : "");
    const pending = it.status === "pending" && !missed && !stuck;
    const wrap = el("div", { class: "h-item", role: "listitem", "data-id": it.id });
    const text = el("div", { class: "h-text" + (it.text ? "" : " wait") });
    const main = el("div", { role: "button", tabindex: "0", class: "h-main", "aria-expanded": "false" }, appIcon(pick(it, "iconKey", "appExe"), it.app), text);
    main.onclick = e => { if (getSelection().toString() || e.target.closest(".hit-word")) return; openItem(wrap, !wrap.classList.contains("open")); };
    main.onkeydown = e => {
      if (e.target !== main || getSelection().toString()) return;
      if (e.key === "Enter" || e.key === " ") { e.preventDefault(); openItem(wrap, !wrap.classList.contains("open")); }
    };
    function markFixedWords(corrected, markFixed) {
      const wanted = String(markFixed || "").trim();
      if (!wanted) return;
      const parts = wanted.match(WORD_RE) || [];
      const buttons = $$(".hit-word", text);
      if (parts.length <= 1) {
        buttons.forEach(w => { if (w.textContent === wanted) w.classList.add("just-fixed"); });
        return;
      }
      const wordsInText = new Set(corrected.match(WORD_RE) || []);
      if (!parts.every(p => wordsInText.has(p))) return;
      const targets = new Set(parts);
      buttons.forEach(w => { if (targets.has(w.textContent)) w.classList.add("just-fixed"); });
    }
    function paintText(markFixed) {
      if (it.text) {
        paintWords(text, it.text, word => fixWord(word));
        if (markFixed) markFixedWords(it.text, markFixed);
      } else text.textContent = stuck ? stuck : missed ? "Nicht verstanden" : pending ? "Wird noch umgewandelt" : "Kein Text";
      text.classList.toggle("wait", !it.text);
    }
    async function fixWord(heard) {
      const res = await wordCorrectionDialog(heard);
      if (!res) return;
      const before = it.text || "";
      const nextText = replaceExactWords(before, heard, res.fixed);
      if (nextText === before) return;
      // 0-ms-Anzeige: erst den Text live ersetzen, dann speichern (bei Fehler zurückrollen)
      fixing++;
      it.text = nextText;
      paintText(res.fixed);
      sig = "";
      setTimeout(() => $$(".just-fixed", text).forEach(w => w.classList.remove("just-fixed")), 620);
      try {
        try {
          await POST(`/api/history/${encodeURIComponent(it.id)}/text`, { text: nextText });
        } catch (err) {
          it.text = before;
          paintText();
          sig = "";
          fail(err);
          return;
        }
        if (res.remember) {
          try {
            await POST("/api/glossary", { heard, fixed: res.fixed });
            toast(`Gemerkt: ${heard} → ${res.fixed}`);
          } catch (err) { toast(`Text geändert, aber nicht gemerkt: ${err.message || "Fehler"}`, "err"); }
        } else toast("Text geändert");
      } finally { fixing--; }
    }
    const time = el("span", { class: "h-time num" + (pending ? " pend" : ""), title: it.durationSec ? `${fmtDur(it.durationSec)} gesprochen` : null }, pending ? "Offen" : fmtTime(d));
    const copy = iconBtn("copy", "Kopieren", async e => {
      e.stopPropagation();
      try { await POST(`/api/history/${encodeURIComponent(it.id)}/copy`); flashCopied(copy); }
      catch (err) { if (it.text && await copyText(it.text)) flashCopied(copy); else fail(err); }
    }, "sm");
    const fixBtn = iconBtn("pencil", "Korrigieren", e => { e.stopPropagation(); showFix(); }, "sm");
    if (!it.text) { copy.disabled = true; fixBtn.disabled = true; }
    const side = el("div", { class: "h-side" }, time, el("div", { class: "h-acts" }, copy, fixBtn));
    const more = el("div", { class: "h-more" });
    const acc = el("div", { class: "acc" }, el("div", null, more));
    function showDetails() {
      const del = btnI("trash", "Löschen", "ghost sm danger", async () => {
        try { await DEL(`/api/history/${encodeURIComponent(it.id)}`); items = items.filter(x => x.id !== it.id); sig = ""; render(); toast("Diktat gelöscht"); } catch (err) { fail(err); }
      });
      del.disabled = !(it.deletable ?? !pending);   // läuft noch oder wartet auf Text
      const edit = btnI("pencil", "Text bearbeiten", "ghost sm edit-text", () => showEditor());
      if (!it.text) edit.disabled = true;
      const literal = it.hasLiteral ? btnI("quote", "Wörtlich", "ghost sm literal", async () => {
        literal.disabled = true;
        try {
          const r = await POST(`/api/history/${encodeURIComponent(it.id)}/literal`);
          it.text = r.text; it.hasLiteral = false; sig = ""; paintText(); showDetails(); toast("Wörtlich eingesetzt");
        } catch (err) { literal.disabled = false; fail(err); }
      }) : null;
      if (literal) literal.title = "Snippet rückgängig: so einsetzen, wie gesprochen";
      const meta = [it.app, it.durationSec ? `${fmtDur(it.durationSec)} gesprochen` : null, d ? fmtDate(d) : null].filter(Boolean).join(", ");
      const again = missed ? btnI(null, "Erneut umwandeln", "sm again", e => convertAgain(e.currentTarget)) : null;
      if (again) again.dataset.again = it.id;
      more.replaceChildren(
        missed ? el("div", { class: "raw missed" }, "Der erkannte Text passt zu keiner deiner Diktiersprachen. Prüfe sie unter Einstellungen › Diktieren und wandle die Aufnahme dann erneut um.") : "",
        it.rawText && it.rawText !== it.text ? el("div", { class: "raw" }, el("span", null, missed ? "Erkannt: " : "Gesprochen: "), it.rawText) : "",
        el("div", { class: "acts num" }, el("span", null, meta), el("span", { class: "sp" }), again, literal, missed ? null : edit, del));
    }
    /* Volltext-Korrektur: ganzen Text ändern, Tell lernt daraus; Zeitstempel bleibt der der Aufnahme */
    function showEditor() {
      const area = el("textarea", { class: "field full-edit", "aria-label": "Text bearbeiten", spellcheck: "true" });
      area.value = it.text || "";
      const cancel = el("button", { class: "btn ghost sm", type: "button" }, "Abbrechen");
      const save = el("button", { class: "btn primary sm save-text", type: "button" }, "Speichern");
      const close = () => { fixing = Math.max(0, fixing - 1); showDetails(); };
      cancel.onclick = close;
      save.onclick = async () => {
        const next = area.value.trim();
        if (!next) return area.focus();
        if (next === (it.text || "").trim()) return close();
        save.disabled = true;
        try {
          const r = await POST(`/api/history/${encodeURIComponent(it.id)}/text`, { text: next, learn: true });
          it.text = r.text; sig = ""; paintText(); close();
          if (r.learnedLabel) showLearned(r.learnedLabel, r.learnedUndo); else toast("Text geändert");
        } catch (err) { save.disabled = false; fail(err); }
      };
      area.addEventListener("keydown", e => {
        if (e.key === "Escape") { e.preventDefault(); close(); }
        if (e.key === "Enter" && (e.ctrlKey || e.metaKey)) { e.preventDefault(); save.click(); }
      });
      fixing++;
      more.replaceChildren(area, el("div", { class: "acts" }, el("span", { class: "sp" }), cancel, save));
      openItem(wrap, true);
      setTimeout(() => area.focus(), 40);
    }
    function showFix() {
      const picked = getSelection().toString().trim();
      const heard = el("input", { class: "field", value: picked && picked.length < 60 ? picked : "", placeholder: "Falsch erkannt", "aria-label": "Falsch erkannt" });
      const fixed = el("input", { class: "field", placeholder: "Richtig geschrieben", "aria-label": "Richtig geschrieben" });
      const save = el("button", { class: "btn sm", type: "button" }, "Merken");
      const doSave = async () => {
        const h = heard.value.trim(), f = fixed.value.trim();
        if (!h) return heard.focus(); if (!f) return fixed.focus();
        save.disabled = true;
        try { await POST("/api/glossary", { heard: h, fixed: f }); toast(`Gemerkt: ${h} → ${f}`); showDetails(); openItem(wrap, false); }
        catch (err) { fail(err); } finally { save.disabled = false; }
      };
      save.onclick = doSave;
      [heard, fixed].forEach(i => i.addEventListener("keydown", e => { if (e.key === "Enter") doSave(); if (e.key === "Escape") { showDetails(); openItem(wrap, false); } }));
      more.replaceChildren(el("div", { class: "fix" }, heard, el("span", { class: "arrow", "aria-hidden": "true" }, "→"), fixed, save));
      openItem(wrap, true);
      setTimeout(() => (heard.value ? fixed : heard).focus(), 60);
    }
    paintText();
    showDetails();
    wrap.append(el("div", { class: "h-line" }, main, side), acc);
    return wrap;
  }

  async function load(force) {
    try {
      const r = await GET("/api/history");
      renderRescue(r.rescue || null);
      const next = r.items || [];
      const nsig = JSON.stringify(next.map(i => [i.id, i.status, i.text, i.hasLiteral, i.notUnderstood, i.quarantined, i.aborted, i.deletable]));
      if (nsig === sig && !force) return; sig = nsig; items = next; render();
    } catch (e) { if (!items) list.replaceChildren(emptyState("warn", "Verlauf lädt nicht", e.message)); }
  }
  renderBanner(); load();
  onStatus(renderBanner);
  poll(() => {
    if (!fixing && !$(".h-item:hover") && !$(".h-item.open")) return load();
    return GET("/api/rescue").then(r => renderRescue(r.rescue || null), () => {});
  }, 3000);
}
