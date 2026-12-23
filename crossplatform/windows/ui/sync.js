function pageSync(root) {
  let sy = null, phaseSig = "";
  const body = el("div", null, el("div", { class: "skel", style: "height:90px" }));
  // Geräte-Sync gehört in der neuen Einstellungs-Navigation (Track A) zu „Allgemein“
  const head = backHead("Geräte-Sync", "#/einstellungen/allgemein", "Zurück zu Einstellungen");
  $(".grow", head).append(el("p", { class: "sub" }, "Wörter, Snippets und Meetings auf deinen Geräten."));
  const keyNote = el("div");
  root.append(head, keyNote, body);

  // Nur Linux ohne Schlüsselbund meldet `warning`. Eigener Platz, damit eine halb getippte Kopplung stehen bleibt.
  function showWarning(text) {
    if (keyNote.textContent === (text || "")) return;
    keyNote.replaceChildren(...(text ? [el("div", { class: "banner", role: "alert", "data-key-storage": sy.keyStorage || "none" }, iconNode("warn"), el("div", { class: "lab" }, text))] : []));
  }

  // `false`: Status kam nicht an, die Ansicht blieb stehen. Nach `force` baut der nächste gelungene Abruf sie neu auf.
  async function load(force) {
    try { sy = await GET("/api/sync"); } catch (e) {
      if (force) phaseSig = "";
      if (!body.dataset.ok) body.replaceChildren(emptyState("warn", "Sync-Status lädt nicht", e.message));
      return false;
    }
    body.dataset.ok = "1";
    showWarning(sy.warning);
    const s = JSON.stringify([sy.enabled, sy.phase, sy.lastSync, sy.lastSummary, sy.background, sy.lastError]);
    if (s === phaseSig && !force) return true; phaseSig = s;
    if (sy.phase === "error") renderUnreadable(); else if (sy.enabled) renderOn(); else if (force || !$(".sync-off", body)) renderOff();
    return true;
  }

  function renderOff() {
    const off = el("div", { class: "card sync-off" });
    off.innerHTML = ic("devices", "big");
    const start = el("button", { class: "btn primary lg", type: "button" }, "Neuen Sync starten");
    start.onclick = async () => {
      start.disabled = true; start.textContent = "Wird eingerichtet …";
      try {
        const r = await POST("/api/sync/create");
        const words = recoveryWordsWords(r?.recovery_words ?? r?.recoveryWords);
        if (words.length === 12) await recoveryWordsDialog(words, { fresh: true });
        toast("Auf diesem Gerät eingerichtet");
        await load(true); refreshStatus();
      } catch (e) { fail(e); start.disabled = false; start.textContent = "Neuen Sync starten"; }
    };
    off.append(el("h2", null, "Geräte-Sync ist aus"), el("p", null, "Ende-zu-Ende verschlüsselt, ohne Konto. Nur deine Geräte haben den Schlüssel."), start);

    const input = el("input", { class: "field", placeholder: "tell-sync://… oder 12 Wörter", "aria-label": "Kopplungs-Link oder 12 Wörter", autocomplete: "off", spellcheck: "false" });
    const err = el("div", { class: "err", role: "alert" });
    const pair = el("button", { class: "btn", type: "button" }, "Koppeln");
    const doPair = async () => {
      const v = input.value.trim(); err.textContent = "";
      if (!v) return input.focus();
      if (!/^tell-sync:\/\//i.test(v)) { const n = v.split(/\s+/).filter(Boolean).length; if (n !== 12) { err.textContent = `Es braucht genau 12 Wörter, hier sind es ${n}.`; return; } }
      pair.disabled = true; pair.textContent = "Koppelt …";
      try { await POST("/api/sync/pair", { input: v }); toast("Gekoppelt"); await load(true); refreshStatus(); }
      catch (e) { err.textContent = e.message; pair.disabled = false; pair.textContent = "Koppeln"; }
    };
    pair.onclick = doPair; input.addEventListener("keydown", e => { if (e.key === "Enter") doPair(); });
    const pairCard = el("div", { class: "card pair" },
      el("div", { style: "font-weight:600" }, "Mit Mac oder iPhone koppeln"),
      el("div", { style: "color:var(--ink-2);font-size:12.5px;margin-top:2px" }, "Kopplungs-Link oder die 12 Wiederherstellungs-Wörter von deinem anderen Gerät."),
      el("div", { class: "row-in" }, input, pair), err);
    body.replaceChildren(off, el("div", { style: "height:12px" }), pairCard);
  }

  // Schlüssel auf der Platte unlesbar: nichts anbieten, was ihn braucht. Beiseitegelegt wird er nur nach Rückfrage.
  function renderUnreadable() {
    const again = el("button", { class: "btn primary", type: "button" }, "Erneut prüfen");
    const reset = el("button", { class: "btn danger", type: "button" }, "Neu einrichten …");
    reset.onclick = async () => {
      if (!await confirmDialog({ title: "Sync neu einrichten?", body: "Legt nur den unlesbaren Sync-Schlüssel auf diesem PC beiseite. Wörter, Snippets und Meetings bleiben. Danach koppelst du mit deinen 12 Wörtern oder dem Kopplungs-Link von einem anderen Gerät. Fehlt dir beides, startest du einen neuen Sync.", confirm: "Schlüssel beiseitelegen", danger: true })) return;
      // Ob er weicht, entscheidet der Server im selben Schritt: Ein wieder lesbarer Schlüssel bleibt.
      settle(async () => (await POST("/api/sync/disable", { onlyIfUnreadable: true })).removed);
    };
    // Knöpfe sperren, handeln, dann sagen, was der Server jetzt meldet
    const settle = async act => {
      again.disabled = reset.disabled = true; again.textContent = "Prüft …";
      try {
        const removed = act && await act();
        if (!await load(true)) throw new Error(removed ? "Schlüssel beiseitegelegt, aber der Status lädt nicht." : "Status lädt nicht. Bitte erneut prüfen.");
        refreshStatus();
        if (sy.phase === "error") toast("Schlüssel weiterhin nicht lesbar", "err");
        else if (sy.phase !== "off") toast("Schlüssel wieder lesbar");
        else toast(removed ? "Schlüssel beiseitegelegt. Jetzt neu koppeln." : "Kein Schlüssel mehr da. Jetzt neu koppeln.");
      } catch (e) { fail(e); again.disabled = reset.disabled = false; again.textContent = "Erneut prüfen"; }
    };
    again.onclick = () => settle();
    const actions = el("div", { class: "sync-actions" }, again, reset);
    const card = el("div", { class: "card sync-unreadable", role: "alert" }, emptyState("warn", "Sync-Schlüssel nicht lesbar",
      "Der Abgleich pausiert. Deine Wörter, Snippets und Meetings auf diesem PC sind davon nicht betroffen.", actions));
    if (sy.lastError) actions.before(el("div", { class: "err" }, sy.lastError));
    body.replaceChildren(card);
  }

  function renderOn() {
    const syncing = /sync|run|busy/i.test(sy.phase || "");
    const now = el("button", { class: "btn primary", type: "button", disabled: syncing || null }, syncing ? "Gleicht ab …" : "Jetzt abgleichen");
    now.onclick = async () => { now.disabled = true; now.textContent = "Gleicht ab …"; try { await POST("/api/sync/now"); await load(true); toast("Abgeglichen"); } catch (e) { fail(e); now.disabled = false; now.textContent = "Jetzt abgleichen"; } };
    const last = toDate(sy.lastSync);
    const lastLine = last ? `Zuletzt abgeglichen ${relTime(last)}` : "Zuletzt abgeglichen: noch nie";
    // Ehrlich: ein einzelner lokaler Schlüssel richtet dieses Gerät ein, er koppelt noch keine anderen Geräte.
    const status = el("div", { class: "card status-card" }, iconNode(sy.lastError ? "warn" : "check"),
      el("div", { class: "lab" }, el("div", { class: "t" }, "Auf diesem Gerät eingerichtet"), el("div", { class: "s num" }, `${lastLine}${sy.lastSummary ? ` · ${sy.lastSummary}` : ""}`),
        sy.lastError ? el("div", { class: "s err", role: "alert" }, `Letzter Abgleich fehlgeschlagen: ${sy.lastError}`) : null), now);
    const background = switchEl(!!sy.background, async (v, b) => {
      b.disabled = true;
      try { await POST("/api/sync/background", { enabled: v }); toast(v ? "Hintergrund-Sync an" : "Hintergrund-Sync aus"); await load(true); }
      catch (e) { b.setAttribute("aria-checked", String(!v)); fail(e); } finally { b.disabled = false; }
    }, "Im Hintergrund abgleichen");
    const backgroundCard = el("div", { class: "card", style: "margin-top:12px" },
      row("Im Hintergrund abgleichen", `Alle ${sy.intervalMin || 15} Minuten und kurz nach dem Aufwachen des PCs.`, background));

    // QR und Kopplungs-Link enthalten die 12 Wörter: erst auf Klick geladen, beim Ausblenden wieder weg.
    let loading = false;
    const panelBody = el("div");
    const panel = el("div", { class: "acc", id: "addDevicePanel" }, el("div", null, panelBody));
    const addToggle = el("button", { class: "btn", type: "button", "aria-expanded": "false", "aria-controls": "addDevicePanel" }, "Gerät hinzufügen");
    function showQr({ pairingUri, qrSvg }) {
      const qr = el("div", { class: "qr", role: "img", "aria-label": "QR-Code zum Koppeln" });
      if (typeof qrSvg === "string" && /^\s*<svg[\s>]/i.test(qrSvg) && !/<script|on\w+=/i.test(qrSvg)) qr.innerHTML = qrSvg;
      const copyLink = el("button", { class: "btn", type: "button", disabled: !pairingUri || null }); copyLink.innerHTML = ic("link") + "Kopplungs-Link kopieren";
      copyLink.onclick = async () => (await copyText(pairingUri)) ? flashCopied(copyLink) : toast("Kopieren ging nicht", "err");
      panelBody.append(el("div", { class: "qr-card" }, qr, el("div", null, el("div", { class: "t" }, "Weiteres Gerät koppeln"),
        el("p", null, "Öffne Tell auf deinem anderen Gerät, wähle dort „Mit anderem Gerät koppeln“ und scanne diesen Code. Oder füge dort den Link ein."), copyLink)));
    }
    addToggle.onclick = async () => {
      if (loading) return;
      const open = addToggle.getAttribute("aria-expanded") !== "true";
      if (open) {
        loading = true;
        try { showQr(await POST("/api/sync/pairing")); } catch (e) { return fail(e); } finally { loading = false; }
      } else panelBody.replaceChildren();
      addToggle.setAttribute("aria-expanded", String(open));
      addToggle.textContent = open ? "Code ausblenden" : "Gerät hinzufügen";
      panel.classList.toggle("open", open);
    };
    const addCard = el("div", { class: "card add-device" },
      el("div", { class: "row" }, el("div", { class: "lab" }, el("div", { class: "t" }, "Weitere Geräte"), el("div", { class: "s" }, "Kopple dein Gerät per QR-Code oder Link.")), el("div", { class: "ctl" }, addToggle)),
      panel);

    // Erweitert
    const advBody = el("div", { class: "adv" });
    if (sy.hasRecoveryKey) {
      const reveal = el("button", { class: "btn sm", type: "button" }, "12 Wörter anzeigen");
      reveal.onclick = async () => {
        if (!await confirmDialog({ title: "12 Wörter anzeigen?", body: "Die Wörter erscheinen im Klartext auf dem Bildschirm. Achte darauf, dass niemand mitliest.", confirm: "Anzeigen" })) return;
        reveal.disabled = true;
        try {
          const r = await POST("/api/sync/recovery-words", { confirm: true });
          const words = recoveryWordsWords(r?.recovery_words ?? r?.recoveryWords);
          if (words.length === 12) await recoveryWordsDialog(words);
          else toast("Wörter konnten nicht geladen werden.", "err");
        } catch (e) { fail(e); }
        finally { reveal.disabled = false; }
      };
      advBody.append(el("div", { class: "blk" }, el("div", { class: "top" }, el("div", { class: "t" }, "Wiederherstellungs-Wörter"), reveal), el("div", { class: "s" }, "Die 12 Wörter lassen sich hier mit Bestätigung erneut anzeigen. Wer sie kennt, kann den Sync auf einem neuen Gerät einrichten.")));
    }
    advBody.append(el("div", { class: "blk" }, el("div", { class: "top" }, el("div", { class: "t" }, "Relay-Adresse")), el("div", { class: "mono", style: "color:var(--ink-2)" }, sy.relayUrl || "Standard")));
    const rotate = el("button", { class: "btn", type: "button" }, "Schlüssel wechseln …");
    rotate.onclick = async () => {
      if (!await confirmDialog({ title: "Sync-Schlüssel wechseln?", body: "Der alte Tresor auf dem Relay wird geleert, dieser PC lädt alles mit dem neuen Schlüssel hoch. Andere Geräte koppelst du danach mit den neuen 12 Wörtern.", confirm: "Schlüssel wechseln" })) return;
      rotate.disabled = true;
      try {
        const r = await POST("/api/sync/rotate-key", { confirm: true });
        const words = recoveryWordsWords(r?.recovery_words ?? r?.recoveryWords);
        if (words.length === 12) await recoveryWordsDialog(words, { fresh: true });
        toast("Neuer Schlüssel aktiv"); await load(true);
      } catch (e) { fail(e); } finally { rotate.disabled = false; }
    };
    advBody.append(el("div", { class: "blk" }, el("div", { class: "top" }, el("div", { class: "t" }, "Schlüssel wechseln"), rotate), el("div", { class: "s" }, "Wenn die 12 Wörter in falsche Hände geraten sein könnten.")));
    const clear = el("button", { class: "btn danger", type: "button" }, "Sync-Tresor leeren …");
    clear.onclick = async () => {
      if (!await typedConfirm({ title: "Sync-Tresor leeren?", body: "Löscht alle verschlüsselten Daten dieses Tresors auf dem Relay und trennt diesen PC. Lokale Wörter, Snippets und Meetings bleiben. Noch gekoppelte Geräte laden ihren Stand beim nächsten Abgleich wieder hoch.", word: "LEEREN", confirm: "Tresor leeren" })) return;
      clear.disabled = true;
      try { const r = await POST("/api/sync/clear-vault", { confirm: "LEEREN" }); toast(`Tresor geleert (${plural(r.deleted || 0, "Eintrag", "Einträge")})`); await load(true); refreshStatus(); }
      catch (e) { fail(e); clear.disabled = false; }
    };
    advBody.append(el("div", { class: "blk" }, el("div", { class: "top" }, el("div", { class: "t" }, "Sync-Tresor leeren")), el("div", { class: "s", style: "margin-bottom:10px" }, "Entfernt alle Sync-Daten vom Relay. Zum Bestätigen LEEREN eintippen."), clear));
    const disc = el("button", { class: "btn danger", type: "button" }, "Sync auf diesem PC trennen …");
    disc.onclick = async () => {
      if (!await confirmDialog({ title: "Sync auf diesem PC trennen?", body: "Löscht nur den Sync-Schlüssel auf diesem PC. Wörterbuch, Snippets und Meetings bleiben.", confirm: "Trennen", danger: true })) return;
      try { await POST("/api/sync/disable"); toast("Sync getrennt"); await load(true); refreshStatus(); } catch (e) { fail(e); }
    };
    advBody.append(el("div", { class: "blk" }, el("div", { class: "top" }, el("div", { class: "t" }, "Trennen")), el("div", { class: "s", style: "margin-bottom:10px" }, "Andere Geräte gleichen danach ohne diesen PC weiter ab."), disc));
    // Jeder neue Stand baut die Seite um. Aufgeklapptes bleibt dabei offen, sonst verschwinden Knöpfe unter der Maus.
    const advOpen = $("button.disclose", body)?.getAttribute("aria-expanded") === "true";
    const [advBtn, advPanel] = accordion("Erweitert", advBody, "Wörter, Relay, Schlüssel, Tresor, Trennen", advOpen);
    const advCard = el("div", { class: "card", style: "margin-top:12px" }, advBtn, advPanel);
    body.replaceChildren(status, el("div", { style: "height:12px" }), addCard, advCard);
    status.after(backgroundCard);
  }
  load(true);
  poll(() => load(), 4000);
}

// Bestätigung mit getipptem Wort: der Knopf wird erst aktiv, wenn genau dieses Wort im Feld steht
function typedConfirm({ title, body, word, confirm }) {
  return new Promise(res => {
    const d = el("dialog", { "aria-labelledby": "tcT" });
    const input = el("input", { class: "field", "aria-label": `Zum Bestätigen ${word} eintippen`, autocomplete: "off", spellcheck: "false", placeholder: word });
    const ok = el("button", { class: "btn danger", type: "button", disabled: true }, confirm);
    input.oninput = () => { ok.disabled = input.value.trim() !== word; };
    input.addEventListener("keydown", e => { if (e.key === "Enter" && !ok.disabled) d.close("yes"); });
    d.append(
      el("div", { class: "dlg-h" }, el("div", null, el("h2", { id: "tcT" }, title), el("p", null, body), input)),
      el("div", { class: "dlg-f" }, el("button", { class: "btn ghost", type: "button", onclick: () => d.close("no") }, "Abbrechen"), ok));
    ok.onclick = () => d.close("yes");
    d.addEventListener("close", () => { res(d.returnValue === "yes" && input.value.trim() === word); d.remove(); });
    document.body.append(d); d.showModal(); input.focus();
  });
}
