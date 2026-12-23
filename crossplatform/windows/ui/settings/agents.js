[
  ["mcp", "Agent & API (MCP)", ["KI", "Agents", "Claude", "Freigabe"]],
  ["webhooks", "Agents & Webhooks", ["Token", "API", "Verbinden", "Claude", "Codex", "Cursor", "Endpunkt", "Zustellung"], "#/einstellungen/webhooks"],
  ["meeting-privacy", "Neue Meetings", ["Datenschutz", "Nur auf diesem Gerät"]],
  ["privacy-policy", "Datenschutzerklärung", ["Datenschutz"]],
].forEach(([id, title, keywords, anchor]) => registerSetting({ tab: "agents", id, title, keywords, anchor }));
// Agents & Webhooks (#/einstellungen/webhooks): Tokens mit Rechten, 1-Klick-Verbinden, Kommandozeile, Webhooks und die
// Sperre für jeden Agent-Zugriff. Geheimnisse (Token, Webhook-Secret) zeigt die Seite genau einmal nach dem Anlegen.
const AGENT_DEFAULT_SCOPES = ["read:meetings", "mcp"];
// Vorauswahl für neue Webhooks: die Meeting-Ereignisse. Diktate, Clips und Fehlschläge wählt man bewusst dazu.
const HOOK_DEFAULT_EVENTS = ["meeting.started", "meeting.completed", "transcript.ready"];
function agentSecretBox(label, value, note) {
  const copy = btnI("copy", "Kopieren", "", async () => (await copyText(value)) ? flashCopied(copy) : toast("Kopieren ging nicht", "err"));
  return el("div", { class: "row once", role: "status", "aria-label": label },
    el("div", { class: "lab" }, el("div", { class: "t" }, label), el("code", { class: "mono secret", style: "display:block;overflow-wrap:anywhere;user-select:text;margin-top:4px" }, value),
      el("div", { class: "s" }, note)), el("div", { class: "ctl" }, copy));
}
function agentChecks(options, chosen, label) {
  const box = el("div", { role: "group", "aria-label": label, style: "display:flex;flex-wrap:wrap;gap:6px 14px;padding:4px 18px 10px" });
  options.forEach(o => box.append(el("label", { style: "display:flex;gap:6px;align-items:center;font-size:13px" },
    el("input", { type: "checkbox", value: o.id, checked: chosen.includes(o.id) || null }), o.label)));
  box.values = () => [...box.querySelectorAll("input:checked")].map(i => i.value);
  return box;
}
function webhookView(root) {
  const head = backHead("Agents & Webhooks", "#/einstellungen/agents", "Zurück zu KI-Agents");
  const body = el("div", null, el("div", { class: "skel", style: "height:90px" }));
  root.append(head, body);
  let fresh = null; // einmal angezeigtes Geheimnis nach dem Anlegen
  async function load() {
    let a;
    try { a = await GET("/api/agents"); } catch (e) { body.replaceChildren(emptyState("warn", "Agents-Einstellungen laden nicht", e.message)); return; }
    render(a);
  }
  const act = async (b, fn) => { b.disabled = true; try { await fn(); } catch (e) { fail(e); } finally { b.disabled = false; } };
  function render(a) {
    const scopeLabel = Object.fromEntries((a.scopes || []).map(s => [s.id, s.label]));
    const eventLabel = Object.fromEntries((a.events || []).map(e => [e.id, e.label]));
    // Deutsche Namen in der Reihenfolge der Auswahl; unbekannte IDs (neuere Tell-Version) bleiben roh lesbar
    const eventNames = ids => [...(a.events || []).filter(e => (ids || []).includes(e.id)).map(e => e.label), ...(ids || []).filter(id => !eventLabel[id])];
    // Zugriff
    const lock = switchEl(!!a.locked, async (v, b) => {
      b.disabled = true;
      // Ein noch sichtbares Geheimnis verschwindet bei jeder weiteren Aktion
      try { const r = await POST("/api/agents/lock", { locked: v }); fresh = null; toast(r.locked ? "Agent-Zugriff gesperrt" : "Agent-Zugriff wieder offen"); await load(); }
      catch (e) { b.setAttribute("aria-checked", String(!v)); fail(e); } finally { b.disabled = false; }
    }, "Agent-Zugriff sperren");
    const where = a.apiUrl ? `REST ${a.apiUrl} · MCP ${a.mcpUrl}${a.fixedPort ? "" : " (Ausweich-Port)"}` : "Die lokale API startet mit Tell.";
    const access = el("div", { class: "card" },
      row("Agent-Zugriff sperren", a.locked ? "Gesperrt: REST und MCP über HTTP antworten mit 503." : "Sperrt sofort jeden Zugriff mit Token.", lock),
      row("Lokale Adresse", el("div", { class: "s mono", style: "overflow-wrap:anywhere" }, where)));
    // Verbinden
    const connect = el("div", { class: "card connect" });
    for (const c of a.clients || []) {
      const out = el("div");
      const b = el("button", { class: "btn", type: "button", "aria-label": `${c.label} verbinden`, "data-client": c.id }, "Verbinden");
      b.onclick = () => act(b, async () => {
        const r = await POST("/api/agents/connect", { client: c.id });
        if (r.connected) { toast(r.done || "Verbunden"); out.replaceChildren(el("div", { class: "s", role: "status" }, r.done || "Verbunden")); return; }
        const text = r.command || JSON.stringify(r.snippet, null, 2);
        const copy = btnI("copy", "Kopieren", "", async () => (await copyText(text)) ? flashCopied(copy) : toast("Kopieren ging nicht", "err"));
        out.replaceChildren(el("div", { class: "s", role: "status" }, r.reason || "Bitte selbst eintragen:"),
          el("pre", { class: "mono", style: "white-space:pre-wrap;overflow-wrap:anywhere;user-select:text;margin:6px 0" }, text), copy);
      });
      const hint = c.kind === "command" ? (c.available ? "Trägt Tell als lokalen MCP-Server ein (ohne Token)." : "Programm nicht gefunden: Befehl zum Kopieren.")
        : c.kind === "file" ? "Ergänzt ~/.cursor/mcp.json." : "Eintrag zum Kopieren.";
      connect.append(row(c.label, hint, b), el("div", { style: "padding:0 18px" }, out));
    }
    // Kommandozeile
    const cli = a.cli || {};
    const install = el("button", { class: "btn", type: "button", "aria-label": "Kommandozeile einrichten" }, cli.installed ? "Erneut einrichten" : "Einrichten");
    install.onclick = () => act(install, async () => {
      const r = await POST("/api/agents/cli/install");
      fresh = null;
      toast(r.pathAdded ? "tell ist im PATH. Neues Terminal öffnen." : r.onPath === false ? `tell eingerichtet. Ergänze ${r.dir} im PATH.` : "tell eingerichtet");
      await load();
    });
    const cliCard = el("div", { class: "card" }, row("tell im Terminal", cli.installed ? (cli.onPath ? "Eingerichtet und im PATH." : platformCaps().platform === "linux" ? `Eingerichtet, aber ${cli.dir} fehlt im PATH.` : "Eingerichtet. Ein neues Terminal findet tell.") : platformCaps().platform === "linux" ? "Legt tell in ~/.local/bin an." : "Legt tell.cmd an und ergänzt deinen Benutzer-PATH.", install));
    // Tokens
    const tokens = el("div", { class: "card tokens" });
    if (!(a.tokens || []).length) tokens.append(row("Noch kein Token", "Ein Token pro Agent. Rechte lassen sich nicht nachträglich erweitern."));
    for (const t of a.tokens || []) {
      const revoke = el("button", { class: "btn danger sm", type: "button", "aria-label": `Token ${t.name} widerrufen` }, "Widerrufen");
      revoke.onclick = async () => {
        if (!await confirmDialog({ title: `Token „${t.name}“ widerrufen?`, body: "Der Agent verliert sofort den Zugriff.", confirm: "Widerrufen", danger: true })) return;
        act(revoke, async () => { await DEL(`/api/agents/tokens/${encodeURIComponent(t.id)}`); fresh = null; toast("Token widerrufen"); await load(); });
      };
      tokens.append(el("div", { class: "row token", "data-token": t.id },
        el("div", { class: "lab" }, el("div", { class: "t" }, t.name),
          el("div", { class: "s" }, el("span", { class: "mono" }, t.prefix), " · ", (t.scopes || []).map(s => scopeLabel[s] || s).join(", "))),
        el("div", { class: "ctl" }, revoke)));
    }
    const name = el("input", { class: "field", placeholder: "Name, z. B. Claude Code", "aria-label": "Token-Name", maxlength: 64, autocomplete: "off", style: "flex:1 1 180px;min-width:0" });
    const scopes = agentChecks(a.scopes || [], AGENT_DEFAULT_SCOPES, "Rechte des Tokens");
    const create = el("button", { class: "btn primary", type: "button" }, "Token erstellen");
    create.onclick = () => act(create, async () => {
      const r = await POST("/api/agents/tokens", { name: name.value, scopes: scopes.values() });
      fresh = agentSecretBox("Neues Token", r.token, "Nur jetzt sichtbar. Tell speichert nur einen Prüfwert.");
      toast("Token erstellt"); await load();
    });
    tokens.append(el("div", { class: "row" }, el("div", { class: "lab" }, el("div", { class: "t" }, "Neues Token")), el("div", { class: "ctl", style: "flex:1 1 220px;gap:8px;flex-wrap:wrap;justify-content:flex-end" }, name, create)), scopes);
    // Webhooks
    const hooks = el("div", { class: "card hooks" });
    for (const w of a.webhooks || []) {
      const toggle = switchEl(!!w.enabled, async (v, b) => {
        b.disabled = true;
        try { await POST(`/api/agents/webhooks/${encodeURIComponent(w.id)}`, { enabled: v }); toast(v ? "Webhook aktiv" : "Webhook pausiert"); }
        catch (e) { b.setAttribute("aria-checked", String(!v)); fail(e); } finally { b.disabled = false; }
      }, `Webhook ${w.url} aktiv`);
      const del = el("button", { class: "btn danger sm", type: "button", "aria-label": `Webhook ${w.url} löschen` }, "Löschen");
      del.onclick = async () => {
        if (!await confirmDialog({ title: "Webhook löschen?", body: `${w.url} bekommt keine Ereignisse mehr. Das Secret wird gelöscht.`, confirm: "Löschen", danger: true })) return;
        act(del, async () => { await DEL(`/api/agents/webhooks/${encodeURIComponent(w.id)}`); fresh = null; toast("Webhook gelöscht"); await load(); });
      };
      hooks.append(el("div", { class: "row hook", "data-hook": w.id },
        el("div", { class: "lab" }, el("div", { class: "t mono", style: "overflow-wrap:anywhere" }, w.url),
          el("div", { class: "s" }, eventNames(w.events).join(", "), w.secretOk === false ? " · Secret fehlt" : "")),
        el("div", { class: "ctl" }, toggle, del)));
    }
    const url = el("input", { class: "field", placeholder: "https://…", "aria-label": "Webhook-Adresse", autocomplete: "off", spellcheck: "false", style: "flex:1 1 180px;min-width:0" });
    const events = agentChecks(a.events || [], HOOK_DEFAULT_EVENTS, "Ereignisse");
    const add = el("button", { class: "btn primary", type: "button" }, "Webhook hinzufügen");
    add.onclick = () => act(add, async () => {
      const r = await POST("/api/agents/webhooks", { url: url.value, events: events.values() });
      fresh = agentSecretBox("Signatur-Secret", r.secret, "Nur jetzt sichtbar. Damit prüft dein Server die Signatur.");
      toast("Webhook hinzugefügt"); await load();
    });
    hooks.append(el("div", { class: "row" }, el("div", { class: "lab" }, el("div", { class: "t" }, "Neuer Webhook")), el("div", { class: "ctl", style: "flex:1 1 220px;gap:8px;flex-wrap:wrap;justify-content:flex-end" }, url, add)), events,
      row("Zustellungen prüfen", el("code", null, "tell webhook status"), btnI("copy", "Statusbefehl kopieren", "", async e => (await copyText("tell webhook status")) ? flashCopied(e.currentTarget) : toast("Kopieren ging nicht", "err"))));
    body.replaceChildren(...[access, fresh ? el("div", { class: "card", style: "margin-top:12px" }, fresh) : null,
      el("div", { class: "sect" }, "Verbinden"), connect, el("div", { class: "sect" }, "Kommandozeile"), cliCard,
      el("div", { class: "sect" }, "Tokens"), tokens, el("div", { class: "sect" }, "Webhooks"), hooks].filter(Boolean));
  }
  load();
}
function tabPrivacy() {
  const st = S.status || {}, c = S.config || {}, cp = platformCaps();
  const card = el("div", { class: "card agent-card" });
  const statusLine = el("div", { class: "s" }, "Wird geprüft …");
  let cfgText = mcpConfig(null);
  const copy = btnI("copy", "Konfiguration kopieren", "", async () => (await copyText(cfgText)) ? flashCopied(copy) : toast("Kopieren ging nicht", "err"));
  const dictRow = el("div", { class: "row grant" });
  const pre = el("pre", null, cfgText);
  const det = el("div", { class: "det" }, el("div", { class: "t" }, "Für Claude Code, Codex oder Cursor"), pre, el("div", { class: "t" }, "Im Terminal"), el("pre", null, CLI_HELP));
  const paintDict = (on, can) => {
    dictRow.replaceChildren(el("div", { class: "lab" }, el("div", { class: "t" }, "Diktate für Agents freigeben"), el("div", { class: "s" }, "Gilt auch für konfigurierte Diktat-Webhooks.")),
      el("div", { class: "ctl" }, switchEl(on, async (v, b) => {
        b.disabled = true;
        try {
          const saved = await POST("/api/mcp/access", { dictationsShared: v });
          if (pick(saved, "dictationsShared", "dictations_shared") !== v) throw new Error("Freigabe konnte nicht geändert werden.");
          toast(v ? "Diktate freigegeben" : "Diktate gesperrt");
        } catch (e) { b.setAttribute("aria-checked", String(!v)); fail(e); }
        finally { b.disabled = false; }
      }, "Diktate für Agents freigeben", !can)));
  };
  paintDict(false, false);
  const devBody = el("div", null, row("Agent & API (MCP)", statusLine, copy), det);
  const [devBtn, devPanel] = accordion("Für Entwickler", devBody, "Agent & API (MCP), JSON und Befehle");
  card.append(dictRow, row("Agents & Webhooks", "Tokens, 1-Klick-Verbinden, Kommandozeile und Webhooks.",
    btnI("link", "Agents verwalten", "", () => go("#/einstellungen/webhooks"))), devBtn, devPanel);
  GET("/api/mcp/access").then(a => {
    const n = (pick(a, "sharedMeetings", "shared_meetings") || []).length;
    cfgText = mcpConfig(a.mcpCommand ?? a.mcp_command); pre.textContent = cfgText;
    statusLine.textContent = cp.meetings && n ? `${plural(n, "Meeting", "Meetings")} freigegeben.` : "Mit tell mcp verbinden.";
    paintDict(!!pick(a, "dictationsShared", "dictations_shared"), true);
  }).catch(() => { statusLine.textContent = "Verbindet sich über tell mcp. Meetings gibst du einzeln frei."; });

  const deviceRows = [];
  if (cp.meetings) {
    const privacy = seg(Object.entries(PRIV), defaultMeetingPrivacy(), async v => {
      if (!await saveConfig({ meetingPrivacy: v })) privacy.set(defaultMeetingPrivacy());
    }, "Standard für neue Meetings", "sm");
    deviceRows.push(row("Neue Meetings", "Auch bei erkannten Anrufen.", privacy));
  }
  if (cp.meetings || cp.clips) deviceRows.push(row("Lokale und vertrauliche Aufnahmen", "Kein Sync, Upload oder Zugriff durch Agents."));
  if (cp.platform === "linux") deviceRows.push(row("Lokale Erkennung", "Tell wandelt deine Sprache auf diesem Gerät in Text um."));
  deviceRows.push(row("Datenschutzerklärung", "Was Tell speichert und wo.", btnI("link", "Öffnen", "", async () => { try { await POST("/api/privacy/open"); } catch (e) { fail(e); } })));
  const deviceCard = el("div", { class: "card" }, ...deviceRows);
  return [el("div", { class: "sect" }, "KI-Agents"), card, el("div", { class: "sect" }, "Geräte & Datenschutz"), deviceCard];
}
function mcpConfig(cmd) {
  let entry;
  if (cmd && typeof cmd === "object") entry = { command: cmd.command, args: cmd.args || [] };
  else {
    // The local API returns a command line, including quotes for Windows paths
    // with spaces. MCP clients take the executable and its arguments separately.
    const line = typeof cmd === "string" && cmd.trim() ? cmd.trim() : "tell";
    const command = line.replace(/\s+mcp$/i, "").replace(/^"([^"]+)"$/, "$1");
    entry = { command, args: /tell-mcp(\.exe)?$/i.test(command) ? [] : ["mcp"] };
  }
  return JSON.stringify({ mcpServers: { tell: entry } }, null, 2);
}
const CLI_HELP = [
  "tell --help                    # alle Befehle",
  "tell status --json             # Zustand als JSON",
  "tell dictionary list --json    # Wörterbuch",
  "tell mcp-config --json         # MCP-Konfiguration",
].join("\n");
