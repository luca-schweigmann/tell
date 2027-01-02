[
  ["pill-position", "Position", ["Aufnahmeanzeige", "Andocken", "Oben", "Unten"]],
  ["pill-style", "Stil", ["Aufnahmeanzeige", "Kompakt", "Unterlicht", "Form"]],
  ["pill-test", "Anzeige testen", ["Vorschau"]],
  ["video-key", "Video-Taste", ["Video", "Aufnahme", "Taste", "Bildschirm", "Bereich"]],
  ["appshot-locked", "Gesperrte Apps für App-Shots", ["App-Shot", "Passwort", "Datenschutz", "sperren"]],
  ["appshot-agent", "App-Shot an Coding-Agent", ["Cursor", "VS Code", "Windsurf", "Zed", "Terminal", "T3"]],
  ["appshot-t3", "Direkt an T3 senden", ["App-Shot", "Chat-Kennung"]],
  ["video-privacy", "Neue Videos nur auf diesem Gerät", ["Datenschutz", "Lokal", "Freigabe", "Link"]],
  ["meeting-privacy", "Neue Meetings nur auf diesem Gerät", ["Datenschutz", "Lokal", "Sync"]],
].forEach(([id, title, keywords]) => registerSetting({ tab: "aufnehmen", id, title, keywords }));
function tabPill() {
  const cp = platformCaps();
  return [...(cp.pill ? pillCards() : []), ...(cp.clips ? shotsAndVideos() : []), ...newRecordings(cp)];
}

/* Wohin neue Aufnahmen dürfen. Gilt auch für Video-Taste und erkannte Anrufe; einzelne Aufnahmen lassen sich danach ändern. */
function newRecordings(cp) {
  const rows = [["videoPrivacy", "Neue Videos nur auf diesem Gerät", "Kein Freigabe-Link und kein Agent-Zugriff.", cp.clips],
    ["meetingPrivacy", "Neue Meetings nur auf diesem Gerät", "Kein Geräte-Sync und kein Agent-Zugriff. Auch bei erkannten Anrufen.", cp.meetings]]
    .filter(([, , , available]) => available)
    .map(([key, title, note]) => row(title, note, switchEl(S.config?.[key] === "local", async (v, b) => {
      b.disabled = true;
      if (!await saveConfig({ [key]: v ? "local" : "standard" })) b.setAttribute("aria-checked", String(!v));
      else if (key === "videoPrivacy") REC.privacy = null;
      b.disabled = false;
    }, title)));
  return rows.length ? [el("div", { class: "sect" }, "Neue Aufnahmen"), el("div", { class: "card" }, ...rows)] : [];
}

/* Aufnahmeanzeige: nur, wo Tell sie selbst zeichnet */
function pillCards() {
  const c = S.config || {};
  let anchor = c.hudAnchor || "topCenter", style = c.pillStyle || "compact";
  const ZONES = [["topLeft", "Oben links"], ["topCenter", "Oben mittig"], ["topRight", "Oben rechts"], ["bottomLeft", "Unten links"], ["bottomCenter", "Unten mittig"], ["bottomRight", "Unten rechts"]];
  const desk = el("div", { class: "desk " + style, role: "radiogroup", "aria-label": "Position der Aufnahmeanzeige" });
  const where = el("div", { class: "s" });
  const zones = ZONES.map(([z, label]) => {
    const b = el("button", { type: "button", class: "zone", role: "radio", "data-z": z, "aria-label": label, title: label, "aria-checked": String(z === anchor) }, el("i"));
    b.onclick = async () => {
      const prev = anchor; anchor = z; paint();
      if (!await saveConfig({ hudAnchor: z }, true)) { anchor = prev; paint(); toast("Position ging nicht", "err"); } else toast(`Position: ${label}`);
    };
    return b;
  });
  desk.append(...zones);
  desk.addEventListener("keydown", e => {
    const i = ZONES.findIndex(z => z[0] === anchor); let j = i;
    if (e.key === "ArrowRight") j = i % 3 < 2 ? i + 1 : i; else if (e.key === "ArrowLeft") j = i % 3 > 0 ? i - 1 : i;
    else if (e.key === "ArrowDown") j = i < 3 ? i + 3 : i; else if (e.key === "ArrowUp") j = i >= 3 ? i - 3 : i; else return;
    e.preventDefault(); zones[j].focus(); zones[j].click();
  });
  function paint() { zones.forEach(b => { const on = b.dataset.z === anchor; b.setAttribute("aria-checked", String(on)); b.tabIndex = on ? 0 : -1; }); where.textContent = `${ZONES.find(z => z[0] === anchor)[1]}. Ziehe die Anzeige zum Andocken an eine Ecke.`; }
  paint();
  const styleSeg = seg([["compact", "Kompakt"], ["sculpted", "Standard"], ["ambient", "Mit Unterlicht"]], style, async v => {
    style = v; desk.className = "desk " + v; await saveConfig({ pillStyle: v }, true) || toast("Stil ging nicht", "err");
  }, "Stil der Aufnahmeanzeige", "sm");
  const test = btnI(null, "Anzeige testen", "", async () => { test.disabled = true; try { await POST("/api/hud/preview"); toast("Ziehe die Anzeige zum Andocken."); } catch (e) { fail(e); } finally { setTimeout(() => test.disabled = false, 1200); } });
  const posCard = el("div", { class: "card" }, el("div", { class: "anchor-wrap" }, desk, el("div", { class: "anchor-side" }, el("div", { class: "t" }, "Position"), where, test,
    el("div", { class: "t anchor-style" }, "Stil"), styleSeg)));
  return [el("div", { class: "sect" }, "Aufnahmeanzeige"), posCard];
}

/* App-Shots und Videos: Video-Taste, was sie aufnimmt, gesperrte Apps, Weitergabe an Coding-Agents */
function shotsAndVideos() {
  const cp = platformCaps(), linux = cp.platform === "linux";
  const card = el("div", { class: "card", "data-settings": "shots-videos" }, el("div", { class: "skel tall" }));
  let st = null;
  async function save(patch, okText) {
    try { const r = await POST("/api/clips/settings", patch); st = { ...r.settings, lockedApps: r.lockedApps }; if (okText) toast(okText); paint(); return true; }
    catch (e) { fail(e); paint(); return false; }
  }
  function keyButton() {
    const b = btnI("keyboard", st.videoKey ? hotkeyName(st.videoKey) : "Keine Taste", "hotkey-btn", () => listen());
    b.setAttribute("aria-label", "Video-Taste festlegen");
    function listen() {
      if (b.classList.contains("listening")) return;
      b.classList.add("listening"); b.replaceChildren("Taste drücken … (Entf: keine Taste)");
      const ctl = new AbortController();
      const done = async chord => { ctl.abort(); b.classList.remove("listening"); if (chord === null) return paint(); await save({ videoKey: chord }, chord ? `Video-Taste: ${hotkeyName(chord)}` : "Video-Taste aus"); };
      addEventListener("keydown", e => {
        e.preventDefault(); e.stopPropagation();
        if (e.key === "Escape") return done(null);
        if (e.key === "Delete" || e.key === "Backspace") return done("");
        if (/^(Control|Shift|Alt|Meta)/.test(e.code)) return;
        const k = (/^Key([A-Z])$/.exec(e.code)?.[1].toLowerCase()) || (/^Digit(\d)$/.exec(e.code)?.[1]) || (/^F(\d{1,2})$/.test(e.code) ? e.code.toLowerCase() : null);
        const mods = [e.ctrlKey && "ctrl", e.shiftKey && "shift", e.altKey && "alt", e.metaKey && "win"].filter(Boolean);
        if (!k || !mods.length) { b.replaceChildren("Bitte mit Strg, Alt oder Umschalt drücken …"); return; }
        done([...mods, k].join("+"));
      }, { capture: true, signal: ctl.signal });
      addEventListener("blur", () => done(null), { signal: ctl.signal });
    }
    return b;
  }
  function paint() {
    if (!st) return;
    const mode = seg([["screen", "Bildschirm"], ["window", "Fenster"], ["region", "Bereich"]], st.videoMode || "screen", v => save({ videoMode: v }, "Gesichert"), "Was die Video-Taste aufnimmt", "sm");
    const own = el("textarea", { class: "field", rows: "3", placeholder: "Eine App pro Zeile, z. B. Signal", "aria-label": "Eigene gesperrte Apps", spellcheck: "false" });
    own.value = (st.excluded || []).map(x => x.replace(/\.exe$/i, "")).join("\n");
    own.addEventListener("change", () => save({ excluded: own.value.split(/\n+/).map(x => x.trim()).filter(Boolean) }, "Gesperrte Apps gesichert"));
    const fixed = (st.lockedApps || []).map(x => x.replace(/\.exe$/i, "")).join(", ");
    const agent = switchEl(st.deliverToAgent !== false, v => save({ deliverToAgent: v }, v ? "App-Shots gehen an den Coding-Agent" : "App-Shots nur in die Zwischenablage"), "App-Shot an Coding-Agent geben");
    const t3 = el("input", { class: "field", value: st.t3Thread || "", placeholder: "Chat-Kennung", "aria-label": "T3-Chat für App-Shots", spellcheck: "false", autocomplete: "off" });
    t3.addEventListener("change", () => save({ t3Thread: t3.value.trim() }, t3.value.trim() ? "T3-Chat gesichert" : "T3-Chat entfernt"));
    card.replaceChildren(
      row("Video-Taste", linux ? "Tell merkt sich die Taste, reagiert unter Linux aber noch nicht darauf. Starte Videos im Reiter Videos."
        : "Startet und stoppt die Aufnahme. Für einen Bereich ein Rechteck ziehen und Enter drücken.", keyButton(), mode),
      el("div", { class: "row stack" }, el("div", { class: "lab" }, el("div", { class: "t" }, "Gesperrte Apps"),
        el("div", { class: "s" }, `Von diesen Apps entsteht nie ein App-Shot${linux ? "" : ", auch nicht aus Passwortfeldern"}. Immer gesperrt: ${fixed}.`)), own),
      ...(cp.agentShots ? [el("div", { class: "row stack" },
        el("div", { class: "lab" }, el("div", { class: "t" }, "An den Coding-Agent geben"), el("div", { class: "s" }, "Nach Enter landen Bild und Notiz direkt im zuletzt genutzten VS Code, Cursor, Windsurf, Zed, Terminal oder T3 Code.")),
        el("div", { class: "ctl" }, agent),
        el("div", { class: "row-more" }, el("div", { class: "lab" }, el("div", { class: "t" }, "Direkt an T3 senden"), el("div", { class: "s" }, "Mit Chat-Kennung geht jeder App-Shot ohne Umweg in diesen T3-Chat.")), t3))] : []));
  }
  GET("/api/clips/settings").then(r => { st = { ...r.settings, lockedApps: r.lockedApps }; paint(); })
    .catch(e => card.replaceChildren(emptyState("warn", "Einstellungen laden nicht", e.message)));
  return [el("div", { class: "sect" }, "App-Shots und Videos"), card];
}
