# Tell für Linux (x86_64)

Taste halten, sprechen, loslassen: der Text steht im fokussierten Feld. Alles läuft lokal und ohne root.

```sh
tar xzf tell-linux-x86_64.tar.gz && tell-*/install.sh   # lädt einmalig das Sprachmodell (640 MB)
tell setup                                              # eigener Name, Diktat-Taste, Start-Check
tell doctor                                             # was fehlt noch?
tell update                                             # nur auf Aufruf, signiert
```

- **System:** x86_64 mit **glibc >= 2.39** (Ubuntu 24.04 oder neuer, Fedora 40 oder neuer, Arch); ältere Systeme und musl (Alpine) laden die Binärdatei nicht, `install.sh` sagt das vorher. Das AppImage braucht zusätzlich FUSE 3: `fusermount3` (Paket `fuse3`); ohne FUSE `./Tell-linux-x86_64.AppImage --appimage-extract-and-run`.
- **Pakete:** `wl-clipboard`, `wtype` (GNOME und KDE: `ydotool`), `pipewire` (mit PipeWire 1.0, etwa Ubuntu 24.04, zusätzlich `alsa-utils`, weil das dortige `pw-record` kein `--raw` kann); für die Pille `gtk4-layer-shell` und `python-gobject`. Fehlt etwas, sagt Tell, was. Der Text liegt dann in der Zwischenablage oder in `tell recover`.
- **Taste:** Hyprland ab 0.55 über `share/hyprland.lua` (Standard: rechte Strg-Taste, weil AltGr auf deutschen Tastaturen für `@` gebraucht wird). Unter X11 greift der Dienst `trigger.primary`/`trigger.secondary` selbst (`XGrabKey`, halten zum Sprechen, AltGr+Q bricht ab) und tippt den Text mit `xdotool` (12 ms je Taste). Zeichen, die nicht auf der Tastaturbelegung liegen (Umlaute unter US-Belegung), legt xdotool kurz auf eine freie Taste; davon kann vereinzelt eines verloren gehen. GNOME und KDE unter Wayland: das GlobalShortcuts-Portal ist noch nicht angebunden, dort eine Taste auf `tell dictate toggle` legen; `tell doctor` sagt das ehrlich.
- **Zwischenablage:** Tell legt nach dem Einfügen den alten Inhalt mit allen Formaten zurück (Bild, HTML, Text), nach `paste-restore-delay` (650 ms). Das braucht Data-Control (KDE, Sway, Hyprland). Unter GNOME fasst Tell eine reiche Zwischenablage nicht an und tippt den Text, in Stücken, auch über 2000 Zeichen. Passwörter aus dem Passwortmanager werden nie gelesen.
- **Nachholen:** `tell recover` zeigt offene Aufnahmen, `tell recover --transcribe` erkennt sie (über den laufenden Dienst) und legt den Text ab, ohne etwas einzufügen. Der Dienst erkennt beim Start liegengebliebene Aufnahmen selbst.
- **Korrektur:** `tell correct "richtiger Text"` meldet eine Korrektur des letzten Diktats; mit `auto-learn` lernt das Glossar daraus.
- **Dienst:** `tell.service` hält das Modell warm (rund 1,1 GB RAM im Leerlauf). Mikrofon und Aufnahmeprogramm prüft er einmal beim Start und erst nach einer Änderung oder einem Fehler wieder. Mit `pre-roll` bleibt das Mikrofon nach einem Diktat 10 Minuten offen (Bluetooth nie). Socket-Protokoll: `tell-core-rs/src/daemon.rs`.
- **Update:** `tell update` prüft die neue Version vor dem Umschalten mit demselben Datenordner (`tell selfcheck`: Bibliotheken, Aufnahmeordner, eingebaute Erkennung); erst dann zeigt `current` auf sie, und über `current` läuft die Prüfung noch einmal. Scheitert sie, bleibt Tell auf der bisherigen Version. Es bleiben die neue und die vorige Version.
- **Hängt die Erkennung** (Zeitgrenze je Stück von höchstens 30 s), bleibt die Aufnahme gesichert und in Quarantäne: der automatische Rückstand lässt sie aus, `tell recover --transcribe` nimmt sie zuletzt. Der Dienst beendet sich und systemd startet ihn mit frischer Erkennung neu.

## In 60 Sekunden starten: Der Mauritz-Moment

`tell setup` (auch `tell onboard`) prüft Mikrofon, Taste/Backend, Modell und Bluetooth-Schutz. Im Terminal kannst du die Diktat-Taste wählen, deinen Namen oder ein oft falsch erkanntes Wort und optional seine gehörte Schreibweise eintragen. Tell speichert den Begriff direkt im lokalen Wörterbuch (gleiches Format wie macOS/iOS/Windows).

Ohne Terminal zeigt der Befehl die Schritte an, ohne auf Eingaben zu warten. Per Flag lässt sich alles gezielt setzen, auch in Skripten:

```sh
tell setup --word Mauritz --alias Moritz --hotkey f9 --style auto --json
tell dictionary list
tell config get style
```

`--name` ist ein Alias für `--word`. Weitere Wörter mit `tell dictionary add` oder `tell correct`. `--style auto|light|raw` speichert eine Stilpräferenz; die lokale Nachbearbeitung ändert sich dadurch derzeit noch nicht. Die gewählte Taste gilt für den Dienst nach einem Neustart (`systemctl --user restart tell`, erst nach einem laufenden Diktat). Bei Hyprland zusätzlich vor dem eingebundenen Lua-Skript `tell_key = "F9"` setzen; bei anderen Wayland-Compositoren die Tastenzuordnung selbst anpassen.

Diktieren, Wörterbuch und Snippets laufen lokal unter Linux. Meetings, Clips und Geräte-Sync sind Teil der Tell-Plattform, aber noch nicht im Linux/Rust-Kern umgesetzt.

## Coding-Agents verbinden

```sh
tell mcp-config           # MCP-Block für Claude Code / Cursor / Antigravity, TOML für Codex
tell mcp-config --json    # maschinenlesbarer MCP-Block und CLI-Übersicht
```

Den ausgegebenen Block in die Konfiguration des gewünschten Agents übernehmen. Der Agent startet dann `tell mcp` als lokalen stdio-Server. Tell ändert die Agent-Konfiguration nicht selbst und öffnet weder Ports noch Netzverbindungen. MCP bietet Status, Systemprüfung, Wörterbuch (lesen und hinzufügen) sowie Snippet-Auslöser. Keine Snippet-Texte, Diktate, Aufnahmen oder privaten Meetings werden über MCP ausgegeben. Nur vertrauenswürdige Clients verbinden: Der Client entscheidet selbst, ob er die Ergebnisse an sein Modell weiterleitet. Die vollständige CLI bleibt separat verfügbar, mit `--help` und `--json`.

## Bauen und prüfen

`package.sh` baut Tarball, Manifest und AppImage nach `dist/`; Signieren steht im Kopf der Datei. Vor jedem Release läuft `e2e.sh` auf echter Hardware unter Hyprland: schwache Hardware (2 Kerne, 2 GB), installieren, per Taste in Terminal und GTK-Feld diktieren, gute und manipulierte Updates bei laufender Aufnahme, eine signierte, aber kaputte Version (Tell bleibt), Absturz mitten im Diktat. Ohne Hyprland und GPU (Boat-Box) läuft dasselbe unter sway headless: `e2e-boat.sh` holt Pakete, Modell und eine lange LibriVox-Lesung. `live-check.sh` prüft X11-Taste und langes Tippen unter Xvfb sowie den echten Einfüge-Weg unter sway.

Das AppImage enthält nur Dienst und Befehle. Es aktualisiert sich nicht selbst.
