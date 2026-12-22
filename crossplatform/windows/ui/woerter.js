/* ======================================================================
   WÖRTER & SNIPPETS
   ====================================================================== */
let wordsTab = "glossary";
const wordsCache = { terms: null, snippets: null };
function pageWoerter(root) {
  const body = el("div");
  const tabs = seg([["glossary", "Wörterbuch"], ["snippets", "Snippets"]], wordsTab, v => { wordsTab = v; show(); }, "Ansicht", "tabs");
  root.append(el("div", { class: "head" }, el("div", { class: "grow" }, el("h1", null, "Wörter")), tabs), body);
  function show() { body.replaceChildren(); (wordsTab === "glossary" ? glossaryView : snippetsView)(body); }
  show();
}
const splitAliases = s => [...new Set(s.split(/[,;\n]/).map(x => x.trim()).filter(Boolean))];

/* Wörterbuch als Datei: Export (JSON oder CSV mit „Schreibweise, Gehört als“) und Import (beides) */
function downloadText(filename, mime, content) {
  const a = el("a", { href: URL.createObjectURL(new Blob([content], { type: mime })), download: filename, hidden: true });
  document.body.append(a); a.click();
  setTimeout(() => { URL.revokeObjectURL(a.href); a.remove(); }, 1000);
}
function glossaryTransfer(onImported) {
  const picker = el("input", { type: "file", accept: ".json,.csv,.txt,application/json,text/csv", hidden: true, "aria-label": "Wörterbuch-Datei wählen" });
  picker.onchange = async () => {
    const f = picker.files?.[0]; picker.value = "";
    if (!f) return;
    // Vor dem Lesen prüfen: eine riesige Datei landet nie ganz im Speicher (der Server nimmt ohnehin höchstens 128 KB)
    if (f.size > 128 * 1024) return toast("Datei zu groß (max. 128 KB)", "err");
    try {
      const r = await POST("/api/glossary/import", { content: await f.text() });
      toast(`${plural(r.terms || 0, "Begriff", "Begriffe")} und ${plural(r.aliases || 0, "Schreibweise", "Schreibweisen")} übernommen`);
      onImported();
    } catch (e) { fail(e); }
  };
  const exp = format => async () => {
    try { const r = await GET(`/api/glossary/export?format=${format}`); downloadText(r.filename, r.mime, r.content); toast(`${r.filename} exportiert`); }
    catch (e) { fail(e); }
  };
  return row("Importieren und exportieren", "JSON oder CSV (Schreibweise, Gehört als).", picker,
    btnI("plus", "Importieren …", "sm glossary-import", () => picker.click()),
    btnI("copy", "JSON", "sm ghost glossary-export-json", exp("json")),
    btnI("copy", "CSV", "sm ghost glossary-export-csv", exp("csv")));
}

function wordRow(wrap, toggle, details, del, editor, save, change) {
  const panel = el("div", { class: "acc" + (toggle.getAttribute("aria-expanded") === "true" ? " open" : "") },
    el("div", null, el("div", { class: "w-edit" }, editor, save)));
  const row = el("div", { class: "w-row" }, el("div", { class: "lab" }, toggle, details), del);
  toggle.onclick = () => {
    const open = !panel.classList.contains("open");
    for (const other of $$(".w-item:has(.acc.open)", wrap.parentNode)) {
      $(".acc", other).classList.remove("open");
      $(".w-row .t", other).setAttribute("aria-expanded", "false");
    }
    panel.classList.toggle("open", open);
    toggle.setAttribute("aria-expanded", String(open));
    change(open);
    (open ? editor : toggle).focus({ preventScroll: true });
  };
  editor.addEventListener("keydown", e => { if (e.key === "Escape") toggle.click(); });
  wrap.append(row, panel);
  return wrap;
}

function glossaryView(root) {
  let terms = wordsCache.terms, openTerm = null;
  const term = el("input", { class: "field", placeholder: "Neuer Begriff, z. B. Mauritz", "aria-label": "Begriff", autocomplete: "off" });
  const al = el("input", { class: "field", placeholder: "Gehört als (optional)", "aria-label": "Gehört als, mit Komma getrennt", autocomplete: "off" });
  const add = el("button", { class: "btn primary", type: "button" }, "Hinzufügen");
  const submit = async () => {
    const t = term.value.trim(); if (!t) { term.focus(); return; }
    add.disabled = true;
    try { await POST("/api/glossary", { term: t, aliases: splitAliases(al.value) }); term.value = ""; al.value = ""; await load(); term.focus(); }
    catch (e) { fail(e); } finally { add.disabled = false; }
  };
  add.onclick = submit; [term, al].forEach(i => i.addEventListener("keydown", e => { if (e.key === "Enter") submit(); }));
  const list = el("div", { class: "word-list" });
  const count = el("div", { class: "count num" });
  const learnOn = S.config?.autoLearn !== false;
  const learnSw = switchEl(learnOn, async (v, b) => {
    try { await POST("/api/config", { autoLearn: v }); S.config = { ...(S.config || {}), autoLearn: v }; toast(v ? "Lernen ist an" : "Lernen ist aus"); }
    catch (e) { b.setAttribute("aria-checked", String(!v)); fail(e); }
  }, "Automatisch aus Korrekturen lernen");
  const learnRow = row("Automatisch aus Korrekturen lernen", null, learnSw);
  root.append(el("div", { class: "card add" }, iconNode("plus"), term, al, add), list, count, el("div", { class: "card learn-row" }, learnRow, glossaryTransfer(() => load())));

  function render() {
    count.textContent = terms.length ? plural(terms.length, "Begriff", "Begriffe") : "";
    if (!terms.length) { list.replaceChildren(emptyState("book", "Wie heißt jemand, den du oft erwähnst?", "Bring Tell die richtige Schreibweise bei.")); return; }
    list.replaceChildren(...[...terms].sort((a, b) => a.term.localeCompare(b.term, "de")).map(item));
    if (S.flash) { const n = $$(".w-item", list).find(x => x.dataset.key === S.flash); S.flash = null; flashInto(n); }
  }
  function item(t) {
    const w = el("div", { class: "w-item", "data-key": t.term });
    const uniq = [...new Map((t.aliases || []).filter(a => a.toLowerCase() !== t.term.toLowerCase()).map(a => [a.toLowerCase(), a])).values()];
    const chips = uniq.length ? el("div", { class: "alias-chips" }, ...uniq.map(a => {
      const chip = el("span", { class: "alias-chip" }, a);
      const rm = el("button", { type: "button", "aria-label": `Gelernte Schreibweise ${a} entfernen`, title: "Gelernte Schreibweise entfernen" }, "×");
      const removeAlias = async e => {
        e.stopPropagation();
        try { await DEL("/api/glossary", { heard: a }); terms = (await GET("/api/glossary")).terms || []; wordsCache.terms = terms; render(); toast("Gelernte Schreibweise entfernt"); }
        catch (err) { fail(err); }
      };
      rm.onclick = removeAlias;
      chip.append(rm);
      return chip;
    })) : null;
    const heardAs = uniq.length ? el("div", { class: "s heard-as" }, `gehört als: ${uniq.join(", ")}`) : null;
    const row = el("button", { type: "button", class: "t", "aria-expanded": String(openTerm === t.term), title: "Aliase bearbeiten" }, t.term);
    const del = el("button", { class: "icon-btn danger", type: "button", "aria-label": `${t.term} entfernen` }); del.innerHTML = ic("x");
    del.onclick = async e => { e.stopPropagation(); try { await DEL("/api/glossary", { term: t.term }); terms = terms.filter(x => x.term !== t.term); wordsCache.terms = terms; render(); toast(`${t.term} entfernt`); } catch (err) { fail(err); } };
    const edit = el("input", { class: "field", value: uniq.join(", "), placeholder: "Gehört als, mit Komma getrennt", "aria-label": `Gehört als für ${t.term}` });
    const save = el("button", { class: "btn", type: "button" }, "Sichern");
    const doSave = async () => { try { await POST("/api/glossary", { term: t.term, aliases: splitAliases(edit.value) }); openTerm = null; await load(); toast("Gesichert"); } catch (e) { fail(e); } };
    save.onclick = doSave; edit.addEventListener("keydown", e => { if (e.key === "Enter") doSave(); });
    return wordRow(w, row, heardAs || chips ? el("div", null, heardAs, chips) : null, del, edit, save, open => { openTerm = open ? t.term : null; });
  }
  async function load() { try { terms = (await GET("/api/glossary")).terms || []; wordsCache.terms = terms; render(); } catch (e) { list.replaceChildren(emptyState("warn", "Wörterbuch lädt nicht", e.message)); } }
  if (terms) render();
  else list.append(el("div", { class: "skel" }));
  load();
}

function snippetsView(root) {
  let items = wordsCache.snippets, openT = null;
  const trig = el("input", { class: "field", placeholder: "Auslöser, z. B. Adresse", "aria-label": "Auslöser", autocomplete: "off" });
  const txt = el("input", { class: "field", placeholder: "Text, der eingefügt wird", "aria-label": "Text", autocomplete: "off" });
  const add = el("button", { class: "btn primary", type: "button" }, "Hinzufügen");
  const submit = async () => {
    const t = trig.value.trim(), x = txt.value.trim(); if (!t) return trig.focus(); if (!x) return txt.focus();
    add.disabled = true;
    try { await POST("/api/snippets", { trigger: t, text: x }); trig.value = ""; txt.value = ""; await load(); trig.focus(); }
    catch (e) { fail(e); } finally { add.disabled = false; }
  };
  add.onclick = submit; [trig, txt].forEach(i => i.addEventListener("keydown", e => { if (e.key === "Enter") submit(); }));
  const list = el("div", { class: "word-list" });
  const count = el("div", { class: "count" }, "Tell ersetzt den Auslöser beim Diktieren. Du kannst {datum}, {uhrzeit} und {wochentag} verwenden. Im Verlauf setzt „Wörtlich“ den gesprochenen Auslöser wieder ein.");
  root.append(el("div", { class: "card add snip" }, iconNode("plus"), trig, txt, add), list, count);

  function render() {
    if (!items.length) { list.replaceChildren(emptyState("message", "Ein Wort für einen ganzen Text.", "Sage „Meine Adresse“ und Tell setzt sie ein.")); return; }
    list.replaceChildren(...[...items].sort((a, b) => a.trigger.localeCompare(b.trigger, "de")).map(s => {
      const w = el("div", { class: "w-item", "data-key": s.trigger });
      const row = el("button", { type: "button", class: "t", "aria-expanded": String(openT === s.trigger), title: "Text bearbeiten" }, s.trigger);
      const del = el("button", { class: "icon-btn danger", type: "button", "aria-label": `${s.trigger} entfernen` }); del.innerHTML = ic("x");
      del.onclick = async e => { e.stopPropagation(); try { await DEL("/api/snippets", { trigger: s.trigger }); items = items.filter(x => x.trigger !== s.trigger); wordsCache.snippets = items; render(); toast("Snippet entfernt"); } catch (err) { fail(err); } };
      const ed = el("textarea", { class: "field", rows: "3", "aria-label": `Text für ${s.trigger}` }); ed.value = s.text;
      const save = el("button", { class: "btn", type: "button" }, "Sichern");
      save.onclick = async () => { try { await POST("/api/snippets", { trigger: s.trigger, text: ed.value }); openT = null; await load(); toast("Gesichert"); } catch (e) { fail(e); } };
      return wordRow(w, row, el("div", { class: "s" }, s.text), del, ed, save, open => { openT = open ? s.trigger : null; });
    }));
    if (S.flash) { const n = $$(".w-item", list).find(x => x.dataset.key === S.flash); S.flash = null; flashInto(n); }
  }
  async function load() { try { items = (await GET("/api/snippets")).items || []; wordsCache.snippets = items; render(); } catch (e) { list.replaceChildren(emptyState("warn", "Snippets laden nicht", e.message)); } }
  if (items) render();
  else list.append(el("div", { class: "skel" }));
  load();
}

/* ======================================================================
   GERÄTE-SYNC
   ====================================================================== */
function recoveryWordsWords(words) {
  return Array.isArray(words) ? words.filter(w => typeof w === "string" && w.length > 0) : [];
}
function recoveryWordsDialog(words, { fresh = false } = {}) {
  return new Promise(res => {
    const list = recoveryWordsWords(words);
    const phrase = list.join(" ");
    const d = el("dialog", { "aria-labelledby": "rwT" });
    const grid = el("div", { class: "words" }, ...list.map((w, i) => el("div", null, el("span", { class: "num" }, String(i + 1)), w)));
    const copy = btnI("copy", "12 Wörter kopieren", "", async () => {
      if (await copyText(phrase)) flashCopied(copy); else toast("Kopieren ging nicht", "err");
    });
    const ok = el("button", { type: "button", class: "btn primary" }, "Ich habe sie gesichert");
    ok.onclick = () => d.close("saved");
    d.addEventListener("close", () => { d.remove(); res(d.returnValue === "saved"); });
    const title = fresh ? "Deine 12 Wiederherstellungs-Wörter" : "Wiederherstellungs-Wörter";
    const sub = fresh
      ? "Notiere die 12 Wörter jetzt und bewahre sie sicher auf. Ohne sie lässt sich der Sync auf einem neuen Gerät nicht wiederherstellen."
      : "Wer sie kennt, kann deine verschlüsselten Daten lesen. Zeige sie nur auf deinem eigenen Bildschirm.";
    d.append(
      el("div", { class: "dlg-h" }, el("div", null, el("h2", { id: "rwT" }, title), el("p", null, sub))),
      el("div", { class: "dlg-b" }, grid),
      el("div", { class: "dlg-f" }, copy, ok));
    document.body.append(d);
    d.showModal();
    ok.focus();
  });
}
