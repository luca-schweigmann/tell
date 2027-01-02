[
  ["feedback", "Problem oder Idee melden", ["Fehler", "Feedback", "Hilfe"]],
  ["mcp", "Agent & API (MCP)", ["KI", "Agents", "Claude", "Entwickler", "Terminal", "JSON"]],
  ["privacy-policy", "Datenschutzerklärung", ["Datenschutz"]],
].forEach(([id, title, keywords]) => registerSetting({ tab: "erweitert", id, title, keywords }));
const UPDATE_BUSY = new Set(["checking", "downloading"]);
function rememberUpdate(u) { if (S.status) S.status.update = { state: u.state, version: u.version, progress: u.progress, detail: u.detail }; }
/* Fragt den Stand ab, bis die Suche fertig ist; `onState` gibt false zurück, wenn nicht weiter gefragt werden soll */
function pollUpdate(onState) {
  (async () => {
    let fails = 0;
    for (;;) {
      await new Promise(r => setTimeout(r, 700));
      let u;
      try { u = await GET("/api/update/status"); fails = 0; }
      catch (e) {
        if (++fails < 5) continue;
        onState({ state: "error", detail: "Tell antwortet gerade nicht." });
        return;
      }
      rememberUpdate(u);
      if (onState(u) === false) return;
    }
  })();
}
function updateLabel(u) {
  const v = u?.version ? `Version ${u.version}` : "Ein Update";
  switch (String(u?.state || "").toLowerCase()) {
    case "checking": return "Sucht nach Updates …";
    case "available": return `${v} wird geladen.`;
    case "downloading": return `${v} wird geladen${Number.isFinite(u.progress) ? ` (${Math.round(u.progress)} %)` : ""}.`;
    case "ready": case "downloaded": return `${v} ist bereit und kommt beim nächsten Start.`;
    case "notpackaged": return "Portabel oder nicht über Setup installiert. Bitte über usetell.app aktualisieren.";
    case "store": return "Updates kommen automatisch über den Microsoft Store.";
    case "error": case "failed": {
      const d = String(u?.detail || "").trim();
      return d ? `Update-Suche fehlgeschlagen: ${d}${/[.!?]$/.test(d) ? "" : "."}` : "Update-Suche fehlgeschlagen. Bitte später noch einmal versuchen.";
    }
    case "disabled": case "manual": return "Portabel: Updates nur über diesen Knopf.";
    default: return "Du hast die neueste Version.";
  }
}

/* ---------- Feedback ---------- */
function openFeedback() {
  if ($("dialog.fb")) return;
  let kind = "bug";
  const d = el("dialog", { class: "fb", "aria-labelledby": "fbT" });
  const title = el("input", { class: "field", id: "fbTitle", placeholder: "Kurzer Titel", maxlength: "120", autocomplete: "off" });
  const body = el("textarea", { class: "field", id: "fbBody", rows: "5", placeholder: "Was ist passiert?" });
  const mail = el("input", { class: "field", id: "fbMail", type: "email", placeholder: "du@beispiel.de", autocomplete: "email" });
  let diag = true;
  const err = el("div", { class: "err", role: "alert" });
  const send = el("button", { class: "btn primary", type: "submit" }, "Meldung absenden");
  const tabs = seg([["bug", "Problem"], ["idea", "Idee"]], kind, v => { kind = v; body.placeholder = v === "bug" ? "Was ist passiert?" : "Was wünschst du dir?"; }, "Art der Meldung");
  const close = el("button", { class: "icon-btn", type: "button", "aria-label": "Schließen", onclick: () => d.close() }); close.innerHTML = ic("x");
  const form = el("form", { method: "dialog" },
    el("div", { class: "dlg-h" }, el("div", { class: "grow" }, el("h2", { id: "fbT" }, "Problem oder Idee melden"), el("p", null, "Ohne Konto und ohne Tracking, direkt an mich.")), close),
    el("div", { class: "dlg-b" },
      tabs,
      el("div", null, el("label", { class: "lbl", for: "fbTitle" }, "Titel"), title),
      el("div", null, el("label", { class: "lbl", for: "fbBody" }, "Beschreibung"), body),
      el("div", null, el("label", { class: "lbl", for: "fbMail" }, "E-Mail für Rückfragen (optional, bleibt privat)"), mail),
      el("div", { class: "toggle-row" }, el("div", { class: "lab" }, el("div", null, "Technische Diagnose anhängen"), el("div", { class: "s" }, "Version, Betriebssystem und Mikrofon. Nie Diktate oder Audio.")), switchEl(diag, v => diag = v, "Technische Diagnose anhängen")),
      err),
    el("div", { class: "dlg-f" }, el("button", { class: "btn ghost", type: "button", onclick: () => d.close() }, "Abbrechen"), send));
  form.addEventListener("submit", async e => {
    e.preventDefault(); err.textContent = "";
    const t = title.value.trim(), b = body.value.trim(), m = mail.value.trim();
    if (t.length < 3 || b.length < 10) { err.textContent = "Titel oder Beschreibung sind noch zu kurz."; return; }
    if (m && !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(m)) { err.textContent = "Die E-Mail-Adresse sieht unvollständig aus."; return; }
    send.disabled = true; send.textContent = "Wird gesendet …";
    try {
      await POST("/api/feedback", { kind, title: t, body: b, email: m || undefined, includeDiagnostics: diag });
      const ok = el("div", { class: "dlg-done" }); ok.innerHTML = ic("check");
      ok.append(el("div", { class: "t" }, "Danke, ist angekommen."), el("div", { class: "s" }, m ? "Ich melde mich, falls ich Rückfragen habe." : "Ich schaue es mir an."));
      d.replaceChildren(ok, el("div", { class: "dlg-f center" }, el("button", { class: "btn primary", type: "button", onclick: () => d.close() }, "Fertig")));
    } catch (x) { err.textContent = x.message || "Senden ging nicht. Versuch es gleich noch mal."; send.disabled = false; send.textContent = "Meldung absenden"; }
  });
  d.append(form);
  d.addEventListener("close", () => { d.remove(); if (location.hash.endsWith("/feedback")) history.replaceState(null, "", "#/einstellungen"); });
  document.body.append(d); d.showModal(); setTimeout(() => title.focus(), 30);
}

/* Zeile „Tell <Version>“ mit „Nach Updates suchen“ (Reiter Allgemein, wie Mac 5.11) */
function updateRow() {
  const st = S.status || {}, cp = platformCaps();
  const upd = st.update || {};
  const updText = el("div", { class: "s num" }, updateLabel(upd));
  const check = el("button", { class: "btn", type: "button" }, "Nach Updates suchen");
  /* Die Suche läuft im Hintergrund von Tell: POST stößt sie an, GET /api/update/status liefert den Verlauf (Prozent beim Laden) */
  const setBusy = busy => { check.disabled = busy; check.textContent = busy ? "Sucht …" : "Nach Updates suchen"; };
  const showUpdate = u => {
    if (!updText.isConnected) return false;
    updText.textContent = updateLabel(u);
    const busy = UPDATE_BUSY.has(String(u?.state || "").toLowerCase());
    setBusy(busy);
    return busy;
  };
  check.onclick = async () => {
    setBusy(true); updText.textContent = updateLabel({ state: "checking" });
    try {
      const r = await POST("/api/update/check");
      rememberUpdate(r);
      if (showUpdate(r)) pollUpdate(showUpdate);
    } catch (e) {
      const u = { state: "error", detail: e.status === 0 ? "Tell antwortet gerade nicht." : e.message };
      rememberUpdate(u); showUpdate(u);
    }
  };
  if (UPDATE_BUSY.has(String(upd.state || "").toLowerCase())) { setBusy(true); pollUpdate(showUpdate); }
  const versionTitle = `Tell ${st.version || ""}${st.mode === "portable" ? ", portabel" : ""}`;
  return cp.updates ? row(versionTitle, updText, upd.state === "store" ? null : check)
    : row(versionTitle, el("div", { class: "s num" }, "Updates unter Linux installierst du mit tell update."));
}

/* ---------- Reiter „Erweitert“: überall dieselben ruhigen Zeilen; melden geht nur, wo Tell eine Meldung senden kann ---------- */
function tabAdvanced() {
  const cp = platformCaps();
  const help = el("div", { class: "card" },
    cp.feedback ? row("Problem oder Idee melden", "Ohne Konto und ohne Tracking, direkt an mich.", btnI("message", "Melden …", "", openFeedback))
      : row("Problem oder Idee melden", "Öffentlich auf GitHub. Bitte keine Diktate einfügen.",
        el("a", { class: "btn", href: "https://github.com/luca-schweigmann/tell", target: "_blank", rel: "noopener noreferrer", onclick: browserLink }, "GitHub öffnen ↗")),
    row("Datenschutzerklärung", "Tell erkennt Sprache auf diesem Gerät.", btnI("link", "Öffnen", "", async () => { try { await POST("/api/privacy/open"); } catch (e) { fail(e); } })));
  return [el("div", { class: "sect" }, "Hilfe"), help, developerCard()];
}
