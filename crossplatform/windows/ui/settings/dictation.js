function micLevelBars(n) {
  const wrap = el("div", { class: "meter-inline", role: "meter", "aria-label": "Mikrofonpegel", "aria-valuemin": "0", "aria-valuemax": "100" });
  const bars = Array.from({ length: n }, () => el("i")); wrap.append(...bars);
  wrap.set = lv => { const k = Math.round(lv * n); bars.forEach((b, i) => { b.className = i < k ? (i >= n * .78 ? "hot" : "on") : ""; }); wrap.setAttribute("aria-valuenow", Math.round(lv * 100)); };
  return wrap;
}
function startLevelPoll(cb, smooth = true) {
  let sm = 0;
  return poll(async () => { const r = await GET("/api/mic-level"); const raw = Math.max(0, Math.min(1, +r.level || 0)); sm = raw > sm ? sm + (raw - sm) * .55 : sm + (raw - sm) * .18; cb(smooth ? sm : raw); }, 90);
}
/* Eigene Tastenkombination aufnehmen: nächste Taste (mit Strg/Umschalt/Alt/Win) oder Maustaste 3 bis 5 */
const CODE_NAMES = { Space: "space", Pause: "pause", CapsLock: "capslock", Insert: "insert", Home: "home", End: "end", PageUp: "pageup", PageDown: "pagedown", ScrollLock: "scrolllock", ControlRight: "rightctrl", AltRight: "rightalt", ShiftRight: "rightshift" };
function recordChord(node, done) {
  if (node.classList.contains("listening")) return;
  node.classList.add("listening");
  node.replaceChildren("Taste drücken …");
  const mods = e => [e.ctrlKey && "ctrl", e.shiftKey && "shift", e.altKey && "alt", e.metaKey && "win"].filter(Boolean);
  let lone = null;
  const controller = new AbortController();
  const finish = chord => {
    controller.abort();
    node.classList.remove("listening");
    done(chord);
  };
  const kd = e => {
    e.preventDefault(); e.stopPropagation();
    if (e.key === "Escape") return finish(null);
    if (/^(Control|Shift|Alt|Meta)/.test(e.code)) { lone = CODE_NAMES[e.code] || null; return; }
    lone = null;
    let k = CODE_NAMES[e.code] || (/^Key([A-Z])$/.exec(e.code)?.[1].toLowerCase()) || (/^Digit(\d)$/.exec(e.code)?.[1]) || (/^F(\d{1,2})$/.test(e.code) ? e.code.toLowerCase() : null);
    if (!k) { node.replaceChildren("Diese Taste geht nicht, andere drücken …"); return; }
    finish([...mods(e), k].join("+"));
  };
  const ku = e => { if (lone && /^(Control|Shift|Alt)Right$/.test(e.code)) { e.preventDefault(); finish(lone); } };
  const md = e => { if (e.target === node && e.button === 0) return; const k = { 1: "mouse3", 3: "mouse4", 4: "mouse5" }[e.button]; if (k) { e.preventDefault(); e.stopPropagation(); finish([...mods(e), k].join("+")); } else if (e.button === 0) finish(null); };
  const ax = e => e.preventDefault();
  const options = { capture: true, signal: controller.signal };
  node.closest("dialog").addEventListener("close", () => finish(null), options);
  addEventListener("blur", () => finish(null), options);
  addEventListener("keydown", kd, options);
  addEventListener("keyup", ku, options);
  addEventListener("mousedown", md, options);
  addEventListener("auxclick", ax, options);
}

/* ======================================================================
   DIKTIERPROFILE, PRIVATSPHÄRE BEIM DIKTIEREN  (Reiter Diktieren)
   ====================================================================== */
const PROFILE_FORMS = [["auto", "Passend zur App"], ["standard", "Standard"], ["chat", "Chat"], ["mail", "E-Mail"], ["code", "Code"], ["terminal", "Terminal"], ["notes", "Notizen"]];
const listText = a => (a || []).join(", ");
/* Der Kern vergleicht Programme als `name.exe`; unter Linux trägt niemand diese Endung */
const onLinux = () => platformCaps().platform === "linux";
const appText = a => listText((a || []).map(x => onLinux() ? x.replace(/\.exe$/i, "") : x));
const appHint = names => `z. B. ${names.map(n => onLinux() ? n : `${n}.exe`).join(", ")}`;
[
  ["profiles", "Diktierprofile", ["Profil", "App", "Füllwörter", "Formatierung", "Chamäleon"]],
  ["incognito", "Ohne Verlauf", ["Inkognito", "Privat", "Nicht speichern"]],
  ["self-correction", "Selbstkorrektur", ["nein", "ich meine", "Korrektur"]],
  ["chameleon", "Chamäleon", ["Format", "App", "Stil"]],
  ["excluded-apps", "Ausgeschlossene Apps", ["Passwort", "Sperre", "Privat"]],
].forEach(([id, title, keywords]) => registerSetting({ tab: "diktieren", id, title, keywords }));

function profileDialog(p) {
  return new Promise(resolve => {
    const d = el("dialog", { class: "corr-dialog profile-dialog", "aria-labelledby": "profT" });
    const name = el("input", { class: "field", value: p?.name || "", "aria-label": "Name", maxlength: "60", autocomplete: "off" });
    const apps = el("input", { class: "field", value: appText(p?.apps), placeholder: appHint(onLinux() ? ["slack", "thunderbird"] : ["slack", "outlook"]), "aria-label": "Apps", autocomplete: "off" });
    const fillers = el("input", { class: "field", value: listText(p?.fillers), placeholder: "z. B. halt, quasi", "aria-label": "Füllwörter", autocomplete: "off" });
    const style = selectEl(STYLES, p?.style || "auto", "Nachbearbeitung", () => {});
    const form = selectEl(PROFILE_FORMS, p?.form || "auto", "Formatierung", () => {});
    const err = el("div", { class: "err", role: "alert" });
    const save = el("button", { class: "btn primary", type: "submit" }, "Sichern");
    const cancel = el("button", { class: "btn ghost", type: "button" }, "Abbrechen");
    cancel.onclick = () => d.close();
    const f = el("form", { novalidate: true },
      el("div", { class: "dlg-b" },
        el("label", { class: "lbl" }, "Name", name), el("label", { class: "lbl" }, "Apps", apps),
        el("label", { class: "lbl" }, "Füllwörter entfernen", fillers),
        el("label", { class: "lbl" }, "Nachbearbeitung", style), el("label", { class: "lbl" }, "Formatierung", form), err),
      el("div", { class: "dlg-f" }, cancel, save));
    f.addEventListener("submit", async e => {
      e.preventDefault();
      if (!name.value.trim()) { err.textContent = "Gib dem Profil einen Namen."; name.focus(); return; }
      save.disabled = true;
      try {
        const r = await POST("/api/profiles", { id: p?.id || "", name: name.value.trim(), apps: splitAliases(apps.value), fillers: splitAliases(fillers.value), style: style.value, form: form.value });
        d.close(); resolve(r.profile);
      } catch (x) { err.textContent = x.message || "Nicht gesichert"; save.disabled = false; }
    });
    d.addEventListener("close", () => { d.remove(); resolve(null); });
    d.append(el("div", { class: "dlg-h" }, el("div", null, el("h2", { id: "profT" }, p ? "Profil bearbeiten" : "Neues Diktierprofil"),
      el("p", null, "Gilt automatisch in den genannten Apps."))), f);
    document.body.append(d);
    d.showModal();
    setTimeout(() => name.focus(), 30);
  });
}

function dictationProfilesCard() {
  const card = el("div", { class: "card profiles" }, el("div", { class: "skel" }));
  let page = 0;
  const add = btnI("plus", "Profil anlegen", "sm profile-add", async () => { if (await profileDialog(null)) load(); });
  async function load() {
    let items;
    try { items = (await GET("/api/profiles")).items || []; }
    catch (e) { card.replaceChildren(row("Diktierprofile", e.message)); return; }
    const rows = items.map(p => {
      const edit = iconBtn("pencil", `${p.name} bearbeiten`, async () => { if (await profileDialog(p)) load(); }, "sm");
      const del = iconBtn("trash", `${p.name} löschen`, async () => {
        if (!await confirmDialog({ title: `Profil „${p.name}“ löschen?`, body: "Die Apps nutzen dann wieder das Standardprofil.", confirm: "Löschen", danger: true })) return;
        try { await DEL("/api/profiles", { id: p.id }); toast("Profil gelöscht"); load(); } catch (e) { fail(e); }
      }, "sm danger");
      const r = row(p.name, p.apps?.length ? `Apps: ${appText(p.apps)}` : "Keiner App zugeordnet", edit, del);
      r.dataset.profile = p.id;
      return r;
    });
    settingsPages(rows, 4, (visible, controls, index) => {
      page = index;
      card.replaceChildren(row("Standard", "Gilt für alle Apps ohne eigenes Profil.", ...controls),
        ...visible, row("Eigenes Profil", "Name, Apps, Füllwörter und Formatierung.", add));
    }, page);
  }
  load();
  return card;
}

function dictationPrivacyCard() {
  const c = S.config || {};
  const styleSel = selectEl(STYLES.some(x => x[0] === c.style) ? STYLES : [...STYLES, [c.style, c.style]], c.style || "auto", "Nachbearbeitung", async v => {
    if (!await saveConfig({ style: v })) styleSel.value = S.config.style || "auto";
  });
  const sw = (key, label) => switchEl(c[key] === true, async (v, b) => {
    if (!await saveConfig({ [key]: v })) b.setAttribute("aria-checked", String(!v));
  }, label);
  const excluded = el("input", { class: "field excluded-apps", value: c.excludedApps || "", placeholder: appHint([onLinux() ? "keepassxc" : "keepass"]), "aria-label": "Ausgeschlossene Apps" });
  const saveExcluded = btnI(null, "Sichern", "sm", () => saveConfig({ excludedApps: excluded.value.trim() }));
  excluded.addEventListener("keydown", e => { if (e.key === "Enter") saveExcluded.click(); });
  return el("div", { class: "card dict-privacy" },
    row("Ohne Verlauf", "Diktate landen nicht im Verlauf, Tell lernt nichts daraus.", sw("incognito", "Ohne Verlauf")),
    row("Nachbearbeitung", "„Automatisch“ entfernt auch Füllwörter.", styleSel),
    row("Selbstkorrektur", "„Um drei, nein vier“ wird zu „Um vier“.", sw("selfCorrection", "Selbstkorrektur")),
    row("Chamäleon", "Formatiert passend zur App: Chat, E-Mail, Code, Terminal.", sw("chameleon", "Chamäleon")),
    row("Ausgeschlossene Apps", "Hier diktiert Tell nie und liest nichts mit. Mehrere mit Komma trennen.", excluded, saveExcluded));
}

function tabDictation(mics, reveal) {
  const page = reveal?.id === "profiles" ? "profiles"
    : ["incognito", "style", "self-correction", "chameleon", "excluded-apps"].includes(reveal?.id) ? "text" : "input";
  const body = el("div");
  function show(id) {
    stopPagePolls();
    if (id === "profiles") body.replaceChildren(el("div", { class: "sect" }, "Diktierprofile"), dictationProfilesCard());
    else if (id === "text") body.replaceChildren(dictationPrivacyCard());
    else body.replaceChildren(...dictationInput(mics));
  }
  const pages = seg([["input", "Eingabe"], ["text", "Text & Datenschutz"], ["profiles", "Profile"]], page, show, "Diktieren", "tabs sm dict-pages");
  show(page);
  return [pages, body];
}
