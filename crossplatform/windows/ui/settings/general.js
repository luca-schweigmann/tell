/* ======================================================================
   EINSTELLUNGEN  (wie Tell Mac 5.11: Reiter links, Suche darüber, `Strg+,` oder Zahnrad)
   Allgemein · Diktieren · Aufnehmen · KI-Agents · Erweitert (`SETTINGS_TABS` in shell.js)
   ====================================================================== */
[
  ["theme", "Erscheinungsbild", ["Hell", "Dunkel", "Design", "Theme"]],
  ["open-source", "Open Source & kostenlos", ["GitHub", "Quelltext", "Lizenz"]],
  ["onboarding", "Einrichtung", ["Einführung", "Diktatprobe"]],
  ["autostart", "Mit Windows starten", ["Autostart", "Anmeldung"]],
  ["sync", "Geräte-Sync", ["Synchronisieren", "Ende-zu-Ende"]],
  ["updates", "Nach Updates suchen", ["Version", "Aktualisieren", "Updates"]],
  ["support", "Tell unterstützen", ["Spenden", "Kaffee"]],
].forEach(([id, title, keywords]) => registerSetting({ tab: "allgemein", id, title, keywords }));
/* Diese Zeilen gibt es nur mit der Fähigkeit; die Suche führt sonst ins Leere */
const SETTING_NEEDS = {
  autostart: "autostart", sync: "sync", "avoid-bluetooth": "mics", "agents-meetings": "meetings", "agents-clips": "clips",
  "meeting-import": "meetings", "meeting-privacy": "meetings", "video-privacy": "clips", "video-key": "clips", "appshot-locked": "clips", "appshot-t3": "agentShots",
  "pill-position": "pill", "pill-style": "pill", "pill-test": "pill", "appshot-agent": "agentShots",
};
[
  ["hotkey", "Taste zum Diktieren", ["Hotkey", "Tastenkürzel", "AltGr", "Kurzbefehl"]],
  ["activation-mode", "Tastenmodus", ["Halten", "Umschalten", "Drücken"]],
  ["languages", "Diktiersprachen", ["Sprache", "Deutsch", "Englisch", "Schrift", "Mehrsprachig"]],
  ["mic", "Mikrofon", ["Eingabe", "Pegel", "Audio"]],
  ["style", "Nachbearbeitung", ["Füllwörter", "Satzzeichen", "Wörtlich"]],
  ["avoid-bluetooth", "Bluetooth-Mikrofone meiden", ["Headset", "AirPods"]],
].forEach(([id, title, keywords]) => registerSetting({ tab: "diktieren", id, title, keywords }));

function settingsPages(rows, limit, render, start = 0) {
  const last = Math.max(0, Math.ceil(rows.length / limit) - 1);
  function show(page) {
    const controls = [];
    if (last) {
      const prev = btnI(null, "Zurück", "sm", () => show(page - 1));
      const next = btnI(null, "Weiter", "sm", () => show(page + 1));
      prev.disabled = !page;
      next.disabled = page === last;
      controls.push(prev, `${page + 1} / ${last + 1}`, next);
    }
    render(rows.slice(page * limit, (page + 1) * limit), controls, page);
  }
  show(Math.min(start, last));
}

async function pageSettings(root) {
  const cp = platformCaps();
  /* Unterseiten bleiben in der Einstellungsansicht; links bleibt ihr Reiter gewählt */
  const subs = { unterstuetzen: ["allgemein", supportView], webhooks: ["agents", webhookView], ...(cp.sync ? { sync: ["allgemein", pageSync] } : {}) };
  const render = { allgemein: tabGeneral, diktieren: tabDictation, aufnehmen: tabPill, agents: tabAgents, erweitert: tabAdvanced };
  const visible = SETTINGS_TABS.filter(([id]) => id !== "aufnehmen" || cp.pill || cp.clips || cp.meetings);
  /* Unterseite nur bis zum ersten Reiterwechsel: danach zeigt der späte Ladeabschluss den Reiter, nicht mehr die Unterseite */
  let sub = subs[S.sub];
  let tab = sub ? sub[0] : settingsTab(S.sub);
  if (!visible.some(([id]) => id === tab)) tab = "allgemein";
  if (!sub && S.sub && S.sub !== "feedback" && S.sub !== tab) { history.replaceState(null, "", `#/einstellungen/${tab}`); S.sub = tab; }

  root.classList.add("settings");
  const search = el("input", { class: "field set-search", type: "search", placeholder: "Suchen", "aria-label": "Einstellungen durchsuchen", autocomplete: "off", spellcheck: "false" });
  const tabs = el("div", { class: "set-tabs", role: "tablist", "aria-label": "Bereich", "aria-orientation": "vertical" });
  const tabBtns = visible.map(([id, label, icon]) => {
    const b = el("button", { type: "button", role: "tab", "data-v": id, "data-label": label, onclick: () => select(id) });
    b.innerHTML = ic(icon); b.append(el("span", null, label));
    return b;
  });
  tabs.append(...tabBtns);
  tabs.addEventListener("keydown", e => {
    const i = tabBtns.findIndex(b => b.dataset.v === tab);
    const next = { ArrowDown: i + 1, ArrowRight: i + 1, ArrowUp: i - 1, ArrowLeft: i - 1, Home: 0, End: tabBtns.length - 1 }[e.key];
    if (next === undefined) return;
    e.preventDefault();
    const b = tabBtns[(next + tabBtns.length) % tabBtns.length];
    b.focus(); select(b.dataset.v);
  });
  const detail = el("div", { class: "set-detail" });
  root.append(el("aside", { class: "set-side" }, search, tabs), detail);
  const paintTabs = () => tabBtns.forEach(b => { const on = b.dataset.v === tab; b.setAttribute("aria-selected", String(on)); b.tabIndex = on ? 0 : -1; });
  paintTabs();

  let mics = null, pendingHit;
  function select(id, reveal) {
    if (search.value) search.value = "";
    history.replaceState(null, "", `#/einstellungen/${id}`); S.sub = tab = id; sub = null;
    pendingHit = reveal;
    stopPagePolls(); paintTabs(); show();
  }
  function show() {
    if (!root.isConnected) return;
    if (search.value.trim()) { stopPagePolls(); return showHits(); }
    const head = el("div", { class: "head" }, el("div", { class: "grow" }, el("h1", null, settingsTabLabel(tab))));
    if (!mics) { detail.replaceChildren(head, el("div", { class: "settings-body" }, el("div", { class: "skel tall" }))); return; }
    const reveal = pendingHit;
    pendingHit = null;
    if (tab === "allgemein") head.append(btnI("wave", "Einrichtung öffnen", "sm reopen", () => onboarding()));
    const body = el("div", { class: "settings-body" }, ...render[tab](mics, reveal));
    detail.replaceChildren(head, body);
    if (reveal) revealSetting(detail, reveal.title);
  }
  function showSub() {
    detail.replaceChildren();
    sub[1](detail);
    /* Zurück führt zum Reiter der Unterseite, nicht auf alte Pfade */
    const back = $(".back", detail);
    if (back) { const b = back.cloneNode(true); b.addEventListener("click", () => select(tab)); back.replaceWith(b); }
  }
  function showHits() {
    const hits = searchSettings(search.value).filter(e => visible.some(([id]) => id === e.tab) && cp[SETTING_NEEDS[e.id]] !== false);
    const list = hits.map(e => {
      const b = el("button", { type: "button", class: "row set-hit", "data-id": e.id, onclick: () => openHit(e) },
        el("div", { class: "lab" }, el("div", { class: "t" }, e.title)), el("span", { class: "set-hit-tab" }, settingsTabLabel(e.tab)));
      b.append(iconNode("arrowRight"));
      return b;
    });
    settingsPages(list, 6, (rows, controls) => {
      detail.replaceChildren(el("div", { class: "head" }, el("div", { class: "grow" }, el("h1", null, "Suchergebnisse")), ...controls),
        rows.length ? el("div", { class: "card set-results", role: "list" }, ...rows)
          : emptyState("search", "Keine Einstellung gefunden", `Nichts passt zu „${search.value.trim()}“.`));
    });
  }
  function openHit(e) {
    if (e.anchor === `#/einstellungen/${e.tab}`) select(e.tab, e);
    else { search.value = ""; go(e.anchor); }
  }
  search.addEventListener("input", () => sub && !search.value.trim() ? showSub() : show());
  search.addEventListener("keydown", e => {
    if (e.key === "Escape" && search.value) { e.preventDefault(); search.value = ""; sub ? showSub() : show(); }
    if (e.key === "Enter") { const first = $(".set-hit", detail); if (first) { e.preventDefault(); first.click(); } }
  });

  if (sub) showSub(); else show();
  try {
    const [, m] = await Promise.all([loadConfig(), cp.mics ? GET("/api/mics").catch(() => null) : null]);
    if (!root.isConnected) return;
    mics = m?.mics || [];
    if (!sub) show();
  } catch (e) {
    if (!sub) detail.replaceChildren(emptyState("warn", "Einstellungen laden nicht", e.message));
  }
}

/* Karten wie die Diktierprofile laden nach und verschieben die Zeile: nachführen, solange sie hervorgehoben ist.
   Sobald jemand selbst scrollt, klickt oder tippt, bleibt die Seite stehen. */
function keepInView(target, scope) {
  const ctl = new AbortController();
  let height = scope.offsetHeight;
  const watch = new ResizeObserver(() => {
    if (scope.offsetHeight === height) return;
    height = scope.offsetHeight;
    target.scrollIntoView({ block: "center", behavior: REDUCED ? "auto" : "smooth" });
  });
  ctl.signal.addEventListener("abort", () => watch.disconnect());
  for (const type of ["wheel", "pointerdown", "keydown"]) addEventListener(type, () => ctl.abort(), { capture: true, passive: true, signal: ctl.signal });
  setTimeout(() => ctl.abort(), 1800);
  watch.observe(scope);
}

/* Treffer der Einstellungssuche: Zeile mit diesem Titel aufklappen, in die Mitte scrollen und kurz hervorheben */
function revealSetting(scope, title) {
  const want = settingsFold(title);
  const nodes = $$(".head .reopen, .row .t, .anchor-side .t, .anchor-side button, .disclose, .sect", scope);
  const text = n => settingsFold(n.firstChild?.textContent || n.textContent);
  const hit = nodes.find(n => text(n) === want) || nodes.find(n => text(n).startsWith(want)) || nodes.find(n => settingsFold(n.textContent).includes(want));
  if (!hit) return null;
  const acc = hit.closest(".acc");
  if (acc && !acc.classList.contains("open")) acc.previousElementSibling?.click();
  const target = hit.matches(".sect") ? hit.nextElementSibling : hit.closest(".row, .anchor-wrap, .disclose") || hit;
  flashInto(target);
  keepInView(target, scope);
  return target;
}

// AppWindow blocks external navigation and new windows in WebView2. Offer
// the exact address there, leaving normal browser links and clipboard intact.
function browserLink(e) {
  if (!window.chrome?.webview) return;
  e.preventDefault();
  const url = e.currentTarget.href;
  const address = el("input", { class: "field", "aria-label": "Adresse", readonly: true, value: url });
  const d = setupPanel("Im Browser öffnen", el("p", null, "Kopiere den Link und füge ihn in deinen Browser ein."), address);
  const copy = btnI("copy", "Link kopieren", "", async () => {
    if (await copyText(url)) flashCopied(copy);
    else { address.focus(); address.select(); }
  });
  $(".dlg-f", d).prepend(copy);
  address.focus(); address.select();
}

function supportView(root) {
  const support = "https://usetell.app/support#unterstuetzen";
  root.append(backHead("Tell unterstützen", "#/einstellungen", "Zurück zu Einstellungen"),
    el("div", { class: "support" }, signet(), el("h2", null, "Danke für deinen Rückhalt."),
      el("p", { class: "lead" }, "Tell bleibt kostenlos und Open Source. Mit deinem Beitrag hilfst du mir, Tell weiterzuentwickeln."),
      el("a", { class: "btn primary", href: support, target: "_blank", rel: "noopener noreferrer", onclick: browserLink }, iconNode("heart"), "Kaffee spendieren ↗"),
      btnI("copy", "Link kopieren", "ghost", async e => {
        const b = e.currentTarget;
        if (await copyText(support)) flashCopied(b);
        else setupPanel("Link zur Unterstützung", el("p", { class: "mono" }, support));
      })));
}


/* Reihenfolge wie auf dem Mac; gespeichert wird `auto`, `de` oder `de,en` (`cohere-language`) */
const LANGUAGES = [["de", "Deutsch"], ["en", "Englisch"], ["fr", "Französisch"], ["es", "Spanisch"], ["it", "Italienisch"], ["pt", "Portugiesisch"], ["nl", "Niederländisch"], ["pl", "Polnisch"], ["el", "Griechisch"], ["ar", "Arabisch"], ["vi", "Vietnamesisch"], ["zh", "Chinesisch"], ["ja", "Japanisch"], ["ko", "Koreanisch"]];
const chosenLanguages = () => { const all = String(S.config?.languages || "auto").split(","); return LANGUAGES.filter(([id]) => all.includes(id)).map(([id]) => id); };
function languagesLabel() {
  const names = chosenLanguages().map(id => LANGUAGES.find(l => l[0] === id)[1]);
  return !names.length ? "Automatisch" : names.length > 2 ? `${names.length} Sprachen` : names.join(", ");
}
function languageRow() {
  const button = btnI(null, languagesLabel(), "", () => setupPanel("Diktiersprachen", list, hint));
  button.id = "dictationLanguages";
  button.setAttribute("aria-haspopup", "dialog");
  const list = el("div", { class: "caps", role: "group", "aria-label": "Diktiersprachen" });
  const hint = el("div", { class: "caps-hint" }, "Wähle alle Sprachen, die du sprichst. Text in einer anderen Schrift gilt als nicht verstanden: Tell fügt nichts ein, die Aufnahme bleibt im Verlauf.");
  const caps = [["auto", "Automatisch"], ...LANGUAGES].map(([id, name]) => el("button", { type: "button", class: "cap", role: "checkbox", "data-lang": id, onclick: () => toggle(id) }, name));
  const paint = () => {
    const chosen = chosenLanguages();
    for (const cap of caps) cap.setAttribute("aria-checked", String(cap.dataset.lang === "auto" ? !chosen.length : chosen.includes(cap.dataset.lang)));
    button.textContent = languagesLabel();
  };
  async function toggle(id) {
    if (list.getAttribute("aria-busy") === "true") return;
    list.setAttribute("aria-busy", "true");
    const now = chosenLanguages();
    const next = id === "auto" ? [] : now.includes(id) ? now.filter(l => l !== id) : [...now, id];
    /* Alle gewählt heißt dasselbe wie automatisch; der Server speichert es genauso */
    await saveConfig({ languages: next.length && next.length < LANGUAGES.length ? next.join(",") : "auto" });
    list.removeAttribute("aria-busy");
    paint();
  }
  list.append(...caps); paint();
  return row("Diktiersprachen", "Eine Sprache gilt fest, bei mehreren erkennt Tell sie selbst.", button);
}
function dictationInput(mics) {
  const c = S.config || {}, st = S.status || {}, cp = platformCaps();
  /* Auslöser: Tasten und Maustasten als Keycaps, plus eigene Kombination */
  const hk = c.hotkey || st.hotkey || "rightalt";
  const caps = el("div", { class: "caps", role: "radiogroup", "aria-label": "Diktier-Auslöser" });
  const custom = el("button", { type: "button", class: "cap", role: "radio" });
  const hint = el("div", { class: "caps-hint" });
  let mode = activationMode(c.activationMode)[0];
  const paintHint = k => {
    const warning = /^mouse/.test(k) ? " Die Taste geht dann nicht mehr an Browser oder Apps." : "";
    hint.textContent = `${hotkeyName(k)} · ${activationMode(mode)[3]}${warning}`;
  };
  const select = async (k, node) => {
    if (caps.getAttribute("aria-busy") === "true") return;
    caps.setAttribute("aria-busy", "true");
    const prev = S.config?.hotkey || hk;
    $$(".cap", caps).forEach(b => b.setAttribute("aria-checked", String(b === node)));
    paintHint(k);
    const ok = await saveConfig({ hotkey: k });
    caps.removeAttribute("aria-busy");
    paint(ok ? k : prev);
    keyButton.replaceChildren(iconNode("keyboard"), hotkeyName(ok ? k : prev));
    return ok;
  };
  const capBtns = TRIGGERS.map(([k, label, icon]) => { const b = el("button", { type: "button", class: "cap", role: "radio", "aria-checked": "false", "data-k": k }); b.innerHTML = ic(icon); b.append(label); b.onclick = () => select(k, b); return b; });
  function paint(k) {
    const known = capBtns.find(b => b.dataset.k === k);
    capBtns.forEach(b => b.setAttribute("aria-checked", String(b === known)));
    custom.setAttribute("aria-checked", String(!known));
    for (const b of [...capBtns, custom]) b.tabIndex = b === (known || custom) ? 0 : -1;
    custom.innerHTML = ic("keyboard"); custom.append(known ? "Eigene Kombination …" : hotkeyName(k));
    paintHint(k);
  }
  custom.onclick = () => recordChord(custom, chord => { if (chord) select(chord, custom); else paint(S.config?.hotkey || hk); });
  caps.onkeydown = e => {
    const delta = { ArrowRight: 1, ArrowLeft: -1, ArrowDown: 2, ArrowUp: -2 }[e.key];
    if (!delta) return;
    e.preventDefault();
    const keys = [...caps.children], index = keys.indexOf(e.target);
    const target = keys[(index + delta + keys.length) % keys.length];
    target.focus();
    if (target !== custom) target.click();
  };
  caps.append(...capBtns, custom); paint(hk);

  const keyButton = btnI("keyboard", hotkeyName(hk), "hotkey-btn", () => {
    paintHint(S.config?.hotkey || hk);
    setupPanel("Taste zum Diktieren", caps, hint);
  });
  keyButton.setAttribute("aria-haspopup", "dialog");
  keyButton.setAttribute("aria-label", "Taste zum Diktieren ändern");
  const modeHint = el("div", { class: "s", "data-mode-hint": "" }, activationMode(mode)[2]);
  const keyHint = el("div", { class: "s", "data-key-hint": "" }, activationMode(mode)[3]);
  const showMode = v => { modeHint.textContent = activationMode(v)[2]; keyHint.textContent = activationMode(v)[3]; };
  const modeSeg = seg(ACTIVATION_MODES.map(([v, t]) => [v, t]), mode, async v => {
    const prev = mode;
    mode = v; showMode(v);
    modeSeg.dataset.disabled = "1"; modeSeg.setAttribute("aria-disabled", "true"); modeSeg.setAttribute("aria-busy", "true");
    const ok = await saveConfig({ activationMode: v }, true);
    delete modeSeg.dataset.disabled; modeSeg.removeAttribute("aria-disabled"); modeSeg.removeAttribute("aria-busy");
    if (ok) toast(`Tastenmodus: ${activationMode(v)[1]}`);
    else if (mode === v) { mode = prev; modeSeg.set(prev); showMode(prev); toast("Tastenmodus konnte nicht gespeichert werden.", "err"); }
  }, "Tastenmodus", "sm");
  modeSeg.id = "activationMode";
  const lvl = micLevelBars(22);
  const picker = selectEl(micOptions(mics), c.mic || "", "Mikrofon", async mic => {
    if (!await saveConfig({ mic: mic || null })) picker.value = S.config.mic || "";
  });
  const mic = cp.mics ? row("Mikrofon", el("div", { class: "s lvl-line" }, lvl), picker)
    : row("Mikrofon", "In Linux oder mit tell setup ändern.", el("span", { class: "value" }, micLabel(mics)));
  if (cp.mics) startLevelPoll(lvl.set);
  return [el("div", { class: "card" },
    row("Taste zum Diktieren", keyHint, keyButton),
    row("Tastenmodus", modeHint, modeSeg),
    languageRow(),
    mic, cp.mics && !mics.length && row("Kein Mikrofon gefunden", "Prüfe den Zugriff in Windows.", btnI("mic", "Zugriff prüfen", "", openMicSettings)),
    cp.mics && row("Bluetooth-Mikrofone meiden", null, switchEl(c.avoidBluetooth !== false, async (v, b) => {
      if (!await saveConfig({ avoidBluetooth: v })) b.setAttribute("aria-checked", String(!v));
    }, "Bluetooth-Mikrofone meiden")))];
}

/* Folgt dem Status, solange die Seite offen ist: Der Schlüssel kann jederzeit unlesbar oder wieder lesbar werden */
function syncRow() {
  const text = el("div", { class: "s" }), open = btnI("devices", "", "", () => go("#/einstellungen/sync"));
  const paint = () => {
    const st = S.status || {};
    const [t, label] = st.syncPhase === "error" ? ["Sync-Schlüssel nicht lesbar. Der Abgleich pausiert.", "Prüfen"]
      : st.syncEnabled ? ["Auf diesem Gerät eingerichtet, Ende-zu-Ende verschlüsselt.", "Verwalten"]
        : ["Wörter, Snippets und Meetings auf deinen Geräten.", "Einrichten"];
    if (text.textContent === t) return;
    text.textContent = t;
    open.replaceChildren(iconNode("devices"), label);
  };
  paint(); onStatus(paint);
  return row("Geräte-Sync", text, open);
}

function tabGeneral(mics) {
  const c = S.config || {}, st = S.status || {}, cp = platformCaps();
  const themeSeg = seg(THEMES, themePref, async v => {
    const prev = themePref;
    applyTheme(v);
    if (!await saveConfig({ theme: v }, true)) { applyTheme(prev); themeSeg.set(prev); toast("Darstellung konnte nicht gespeichert werden.", "err"); }
  }, "Erscheinungsbild", "sm");
  const lookCard = el("div", { class: "card" }, row("Erscheinungsbild", null, themeSeg));

  const sysRows = [];
  if (cp.autostart) {
    sysRows.push(row("Mit Windows starten", "Tell liegt nach der Anmeldung im Infobereich bereit.", switchEl(!!(c.autostart ?? st.autostart), v => saveConfig({ autostart: v }), "Mit Windows starten")));
  } else {
    sysRows.push(row("Automatischer Start", "Unter Linux startet Tell über den systemd-Dienst nach der Anmeldung."));
  }
  /* Wie Mac 5.11: Geräte-Sync und Updates in einer Karte, danach „Tell unterstützen“ */
  if (cp.sync) sysRows.push(syncRow());
  sysRows.push(updateRow());
  const sysCard = el("div", { class: "card" }, ...sysRows);
  const supportCard = el("div", { class: "card" },
    row("Open Source & kostenlos", "Tell läuft komplett lokal auf deinem Gerät — ohne Abo, ohne Konto und ohne Werbung.",
      el("a", { class: "btn", href: "https://github.com/luca-schweigmann/tell", target: "_blank", rel: "noopener noreferrer", onclick: browserLink }, "GitHub öffnen ↗")),
    row("Tell unterstützen", "Tell ist kostenlos und Open Source. Wenn es dir hilft, spendier gern einen Kaffee.",
      el("a", { class: "btn", href: "https://usetell.app/support#unterstuetzen", target: "_blank", rel: "noopener noreferrer", onclick: browserLink }, "Kaffee spendieren ↗")));
  return [el("div", { class: "sect" }, "Darstellung"), lookCard,
    el("div", { class: "sect" }, "Start und Updates"), sysCard,
    el("div", { class: "sect" }, "Open Source"), supportCard];
}
