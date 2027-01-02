[
  ["agents-read", "KI-Agents dürfen Tell lesen", ["Zugriff", "Erlauben", "Sperren", "Codex", "Claude", "Cursor"]],
  ["agents-dictations", "Diktate", ["Freigabe", "Lesen", "Agents", "Verlauf"]],
  ["agents-meetings", "Meetings", ["Freigabe", "Lesen", "Agents"]],
  ["agents-clips", "App-Shots und Videos", ["Freigabe", "Lesen", "Agents", "Fotos"]],
  ["agents-words", "Wörter", ["Freigabe", "Lesen", "Agents", "Wörterbuch", "Snippets"]],
  ["webhooks", "Agents & Webhooks", ["Token", "API", "Verbinden", "Claude", "Codex", "Cursor", "Endpunkt", "Zustellung"], "#/einstellungen/webhooks"],
  ["meeting-import", "Meetings von Agents importieren lassen", ["Import", "Granola", "Schreibrecht"], "#/einstellungen/webhooks"],
].forEach(([id, title, keywords, anchor]) => registerSetting({ tab: "agents", id, title, keywords, anchor }));
// Agents & Webhooks (#/einstellungen/webhooks): Tokens mit Rechten, 1-Klick-Verbinden, Kommandozeile, Webhooks und die
// Sperre für jeden Agent-Zugriff. Geheimnisse (Token, Webhook-Secret) zeigt die Seite genau einmal nach dem Anlegen.
const AGENT_DEFAULT_SCOPES = ["read:meetings", "mcp"];
// Vorauswahl für neue Webhooks: die Meeting-Ereignisse. Diktate, Clips und Fehlschläge wählt man bewusst dazu.
const HOOK_DEFAULT_EVENTS = ["meeting.started", "meeting.completed", "transcript.ready"];
function agentSecretBox(label, value, note) {
  const copy = btnI("copy", "Kopieren", "", async () => (await copyText(value)) ? flashCopied(copy) : toast("Kopieren ging nicht", "err"));
  return el("div", { class: "row once", role: "status", "aria-label": label },
    el("div", { class: "lab" }, el("div", { class: "t" }, label), el("code", { class: "mono secret" }, value),
      el("div", { class: "s" }, note)), el("div", { class: "ctl" }, copy));
}
function agentChecks(options, chosen, label) {
  const box = el("div", { role: "group", "aria-label": label, class: "agent-checks" });
  options.forEach(o => box.append(el("label", null,
    el("input", { type: "checkbox", value: o.id, checked: chosen.includes(o.id) || null }), o.label)));
  box.values = () => [...box.querySelectorAll("input:checked")].map(i => i.value);
  return box;
}
// Unter Linux hält die Agent-Sperre auch den Abgleich an
const lockPausesSync = () => { const cp = platformCaps(); return cp.platform === "linux" && cp.sync; };
function webhookView(root) {
  const head = backHead("Agents & Webhooks", "#/einstellungen/agents", "Zurück zu KI-Agents");
  const body = el("div", null, el("div", { class: "skel tall" }));
  root.append(head, body);
  let fresh = null; // einmal angezeigtes Geheimnis nach dem Anlegen
  async function load() {
    let a;
    try {
      const [agents, grants] = await Promise.all([GET("/api/agents"), GET("/api/mcp/access").catch(() => null)]);
      a = { ...agents, meetingImport: grants?.meetingImport };
    } catch (e) { body.replaceChildren(emptyState("warn", "Agents-Einstellungen laden nicht", e.message)); return; }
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
      row("Agent-Zugriff sperren", a.locked ? `Gesperrt: REST und MCP über HTTP antworten mit 503, Webhooks senden nichts.${lockPausesSync() ? " Auch der Geräte-Sync pausiert." : ""}`
        : `Sperrt sofort jeden Zugriff mit Token und alle Webhooks.${lockPausesSync() ? " Gesperrt pausiert auch der Geräte-Sync." : ""}`, lock),
      row("Lokale Adresse", el("div", { class: "s mono" }, where)));
    if (platformCaps().meetings) {
      const imports = switchEl(!!a.meetingImport, async (v, b) => {
        b.disabled = true;
        try {
          if ((await POST("/api/mcp/access", { meetingImport: v })).meetingImport !== v) throw new Error("Freigabe konnte nicht geändert werden.");
          toast(v ? "Import erlaubt" : "Import gesperrt");
        } catch (e) { b.setAttribute("aria-checked", String(!v)); fail(e); } finally { b.disabled = false; }
      }, "Meetings von Agents importieren lassen", typeof a.meetingImport !== "boolean");
      access.append(row("Meetings von Agents importieren lassen", "Nur für Tokens mit Schreibrecht.", imports));
    }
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
          el("pre", { class: "mono agent-snippet" }, text), copy);
      });
      const hint = c.kind === "command" ? (c.available ? "Trägt Tell als lokalen MCP-Server ein (ohne Token)." : "Programm nicht gefunden: Befehl zum Kopieren.")
        : c.kind === "file" ? "Ergänzt ~/.cursor/mcp.json." : "Eintrag zum Kopieren.";
      connect.append(row(c.label, hint, b), el("div", { class: "connect-out" }, out));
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
    const name = el("input", { class: "field", placeholder: "Name, z. B. Claude Code", "aria-label": "Token-Name", maxlength: 64, autocomplete: "off" });
    const scopes = agentChecks(a.scopes || [], AGENT_DEFAULT_SCOPES, "Rechte des Tokens");
    const create = el("button", { class: "btn primary", type: "button" }, "Token erstellen");
    create.onclick = () => act(create, async () => {
      const r = await POST("/api/agents/tokens", { name: name.value, scopes: scopes.values() });
      fresh = agentSecretBox("Neues Token", r.token, "Nur jetzt sichtbar. Tell speichert nur einen Prüfwert.");
      toast("Token erstellt"); await load();
    });
    tokens.append(el("div", { class: "row" }, el("div", { class: "lab" }, el("div", { class: "t" }, "Neues Token")), el("div", { class: "ctl new-entry" }, name, create)), scopes);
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
        el("div", { class: "lab" }, el("div", { class: "t mono" }, w.url),
          el("div", { class: "s" }, eventNames(w.events).join(", "), w.secretOk === false ? " · Secret fehlt" : "")),
        el("div", { class: "ctl" }, toggle, del)));
    }
    const url = el("input", { class: "field", placeholder: "https://…", "aria-label": "Webhook-Adresse", autocomplete: "off", spellcheck: "false" });
    const events = agentChecks(a.events || [], HOOK_DEFAULT_EVENTS, "Ereignisse");
    const add = el("button", { class: "btn primary", type: "button" }, "Webhook hinzufügen");
    add.onclick = () => act(add, async () => {
      const r = await POST("/api/agents/webhooks", { url: url.value, events: events.values() });
      fresh = agentSecretBox("Signatur-Secret", r.secret, "Nur jetzt sichtbar. Damit prüft dein Server die Signatur.");
      toast("Webhook hinzugefügt"); await load();
    });
    hooks.append(el("div", { class: "row" }, el("div", { class: "lab" }, el("div", { class: "t" }, "Neuer Webhook")), el("div", { class: "ctl new-entry" }, url, add)), events,
      row("Zustellungen prüfen", el("code", null, "tell webhook status"), btnI("copy", "Statusbefehl kopieren", "", async e => (await copyText("tell webhook status")) ? flashCopied(e.currentTarget) : toast("Kopieren ging nicht", "err"))));
    body.replaceChildren(...[access, fresh ? el("div", { class: "card fresh-secret" }, fresh) : null,
      el("div", { class: "sect" }, "Verbinden"), connect, el("div", { class: "sect" }, "Kommandozeile"), cliCard,
      el("div", { class: "sect" }, "Tokens"), tokens, el("div", { class: "sect" }, "Webhooks"), hooks].filter(Boolean));
  }
  load();
}
/* Reiter „KI-Agents“ wie Mac 5.11: ein Hauptschalter, darunter vier Bereiche. Die Schalter zeigen nur, was der Server sagt. */
function tabAgents() {
  const cp = platformCaps();
  const main = el("div", { class: "card" }), areas = el("div", { class: "card" });
  const AREAS = [
    ["dictationsShared", "Diktate", "Diktate für Agents freigeben", () => "Gilt auch für konfigurierte Diktat-Webhooks."],
    cp.meetings && ["meetings", "Meetings", "Meetings für Agents freigeben", a => singles(a.meetings, (pick(a, "sharedMeetings", "shared_meetings") || []).length)],
    cp.clips && ["clips", "App-Shots und Videos", "App-Shots und Videos für Agents freigeben", a => singles(a.clips, a.sharedClipCount || 0)],
    ["words", "Wörter", "Wörter für Agents freigeben", () => null],
  ].filter(Boolean);
  /* Nur wenn der Schalter allein nicht die ganze Wahrheit sagt */
  const singles = (level, n) => level !== "selected" || !n ? null : n === 1 ? "Nur 1 einzeln freigegebenes." : `Nur die ${n} einzeln freigegebenen.`;
  const isOn = v => v === true || v === "on" || v === "selected";
  let now = null;
  function toggle(on, label, send, confirmed, done) {
    return switchEl(on, async (v, b) => {
      b.disabled = true;
      try {
        const r = await send(v);
        if (confirmed(r) !== v) throw new Error("Freigabe konnte nicht geändert werden.");
        now = { ...now, ...r }; toast(done(v));
      } catch (e) { fail(e); }
      const focused = document.activeElement === b || document.activeElement === document.body;
      paint();
      if (focused) $(`[role=switch][aria-label="${label}"]`, b.closest(".settings-body") || document)?.focus({ preventScroll: true });
    }, label, !now);
  }
  function paint() {
    const open = !!now && !now.locked;
    const pausesSync = lockPausesSync();
    main.replaceChildren(row("KI-Agents dürfen Tell lesen",
      !now ? "Wird geprüft …" : open ? (pausesSync ? "Ausgeschaltet pausiert auch der Geräte-Sync." : null)
        : `Im Moment sieht kein Agent etwas.${pausesSync ? " Auch der Geräte-Sync pausiert." : ""}`,
      toggle(open, "KI-Agents dürfen Tell lesen", v => POST("/api/agents/lock", { locked: !v }), r => !r.locked, v => v ? "KI-Agents dürfen lesen" : "Kein Agent liest mehr mit")));
    areas.replaceChildren(...AREAS.map(([key, title, label, note]) => {
      const sw = toggle(isOn(now?.[key]), label, v => POST("/api/mcp/access", { [key]: v }), r => isOn(r[key]), v => `${title} ${v ? "freigegeben" : "gesperrt"}`);
      if (!open) sw.disabled = true;
      const r = row(title, now && note(now), sw);
      r.classList.add("grant"); r.dataset.area = key;
      return r;
    }));
  }
  paint();
  GET("/api/mcp/access").then(a => { now = a; paint(); }).catch(e => {
    $(".s", main).textContent = "Freigaben sind gerade nicht abrufbar.";
  });
  return [main, el("div", { class: "sect" }, "Das dürfen sie lesen"), areas,
    el("div", { class: "sect" }, "Verbinden"), el("div", { class: "card" },
      row("Agents & Webhooks", "Tokens, 1-Klick-Verbinden, Kommandozeile und Webhooks.", btnI("link", "Agents verwalten", "", () => go("#/einstellungen/webhooks"))))];
}
/* „Für Entwickler“ unter Erweitert: MCP-Eintrag und Terminal-Befehle zum Kopieren */
function developerCard() {
  let cfgText = mcpConfig(null);
  const statusLine = el("div", { class: "s" }, "Mit tell mcp verbinden."), pre = el("pre", null, cfgText);
  const copy = btnI("copy", "Konfiguration kopieren", "", async () => (await copyText(cfgText)) ? flashCopied(copy) : toast("Kopieren ging nicht", "err"));
  const det = el("div", { class: "det" }, el("div", { class: "t" }, "Für Claude Code, Codex oder Cursor"), pre, el("div", { class: "t" }, "Im Terminal"), el("pre", null, CLI_HELP));
  const [button, panel] = accordion("Für Entwickler", el("div", null, row("Agent & API (MCP)", statusLine, copy), det), "Agent & API (MCP), JSON und Befehle");
  GET("/api/mcp/access").then(a => { cfgText = mcpConfig(a.mcpCommand ?? a.mcp_command); pre.textContent = cfgText; }).catch(() => {});
  return el("div", { class: "card agent-card" }, button, panel);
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
