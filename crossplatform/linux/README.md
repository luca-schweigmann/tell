# Tell für Linux (x86_64)

Taste halten, sprechen, loslassen, oder antippen, sprechen, nochmal antippen: der Text steht im fokussierten Feld. Alles läuft lokal und ohne root.

**Stand 0.3.0** ([`linux-v0.3.0`](https://github.com/luca-schweigmann/tell/releases/tag/linux-v0.3.0), 23.12.2026): Diktat, `tell ui`, Meetings, Geräte-Sync, Diktierprofile, Inkognito, Rettungskarte und ein lokaler MCP-Server mit 18 Werkzeugen. Videos und App-Shots kommen mit der nächsten Fassung (siehe „Videos und App-Shots“).

```sh
tar xzf tell-linux-x86_64.tar.gz && tell-*/install.sh   # lädt einmalig das Sprachmodell (640 MB)
./Tell-linux-x86_64.AppImage                            # oder AppImage: erster Start lädt dasselbe Modell, dann läuft der Dienst
tell setup                                              # eigener Name, Diktat-Taste, Start-Check
tell doctor                                             # was fehlt noch?
tell update                                             # nur auf Aufruf, signiert
tell ui                                                 # Oberfläche im Browser: Verlauf, Meetings, Wörterbuch, Snippets, Geräte-Sync, Agents, Einstellungen
```

- **System:** x86_64 mit **glibc >= 2.39** (Ubuntu 24.04 oder neuer, Fedora 40 oder neuer, Arch); ältere Systeme und musl (Alpine) laden die Binärdatei nicht, `install.sh` sagt das vorher. Das AppImage braucht zusätzlich FUSE 3: `fusermount3` (Paket `fuse3`); ohne FUSE `./Tell-linux-x86_64.AppImage --appimage-extract-and-run`.
- **Pakete:** `wl-clipboard`, `wtype` (GNOME und KDE: `ydotool`), `pipewire` (mit PipeWire 1.0, etwa Ubuntu 24.04, zusätzlich `alsa-utils`, weil das dortige `pw-record` kein `--raw` kann); für die Pille `gtk4-layer-shell` und `python-gobject`. Für Videos und App-Shots siehe unten. Fehlt etwas, sagt Tell, was. Der Text liegt dann in der Zwischenablage oder in `tell recover`.
- **Taste:** Hyprland ab 0.55 über `share/hyprland.lua` (Standard: rechte Strg-Taste, weil AltGr auf deutschen Tastaturen für `@` gebraucht wird). Unter X11 greift der Dienst `trigger.primary`/`trigger.secondary` selbst (`XGrabKey`, AltGr+Q bricht ab) und tippt den Text mit `xdotool` (12 ms je Taste). Zeichen, die nicht auf der Tastaturbelegung liegen (Umlaute unter US-Belegung), legt xdotool kurz auf eine freie Taste; davon kann vereinzelt eines verloren gehen. GNOME und KDE unter Wayland: das GlobalShortcuts-Portal ist noch nicht angebunden, dort eine Taste auf `tell dictate toggle` legen; `tell doctor` sagt das ehrlich.
- **Antippen oder halten:** `activation-mode` gilt ab dem nächsten Druck. `auto` (Standard): kurz antippen startet freihändig, nochmal antippen beendet; länger als 0,3 s gehalten beendet das Loslassen. `toggle`: jeder Druck schaltet um. `hold`: nur halten.
- **Das Mikrofon bleibt nie hängen:** Jede Aufnahme endet spätestens nach 20 Minuten. Geht das Loslassen einer gehaltenen Taste verloren, endet sie auch, sobald der Bildschirm gesperrt wird (Hyprland, sonst `loginctl`) oder beim nächsten Druck. Nach Zeitgrenze und Sperre fügt Tell nichts ein: Der Text liegt im Verlauf, `tell recover` zeigt ihn.
- **Geschützte Apps:** Tell merkt sich zu jedem Diktat die App im Vordergrund (X11, Hyprland, Sway). Diktate in `protectedApps` (`mcp-access.json`) sehen weder Agents (`tell history`) noch Webhooks; auf diesem Rechner bleiben sie gespeichert und in `tell ui` sichtbar. In `excluded-apps` nimmt Tell gar nicht erst auf. Ist etwas geschützt oder ausgeschlossen und die App nicht feststellbar (immer so unter GNOME und KDE mit Wayland), gilt das Diktat als geschützt.
- **Inkognito:** Mit `tell config set incognito true` oder dem Schalter in `tell ui` bleiben Ton und Text im Arbeitsspeicher, nichts kommt in den Verlauf, auf die Platte oder an Webhooks. Dafür lässt sich auch nichts nachholen: Scheitert die Erkennung, ist das Diktat weg. Scheitert nur das Einfügen, zeigt der Verlauf in `tell ui` den Text als Rettungskarte bis zum nächsten Diktat; sie endet spätestens mit dem Dienst.
- **Nicht angekommen:** Landete ein Diktat nicht im Zielfeld (Fenster gewechselt, kein Textfeld, nur teilweise eingefügt), zeigt `tell ui` oben im Verlauf eine Rettungskarte: kopieren, einfügen, verwerfen. „Einfügen“ wartet, bis du ins Zielfeld geklickt hast. Ein späteres geglücktes Diktat räumt die Karte nicht weg.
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

`--name` ist ein Alias für `--word`. Weitere Wörter mit `tell dictionary add` oder `tell correct`. `--style auto|light|raw` legt den Stil der Nachbearbeitung fest; er gilt wie `self-correction` („um 14 Uhr, äh nein, um 15 Uhr“) und `chameleon` (Form je App, etwa Chat ohne Schlusspunkt) ab dem nächsten Diktat. Die gewählte Taste gilt für den Dienst nach einem Neustart (`systemctl --user restart tell`, erst nach einem laufenden Diktat). Bei Hyprland zusätzlich vor dem eingebundenen Lua-Skript `tell_key = "F9"` setzen; bei anderen Wayland-Compositoren die Tastenzuordnung selbst anpassen.

Diktieren, Wörterbuch, Snippets, Meetings und Geräte-Sync laufen lokal unter Linux. Videos und App-Shots nimmst du in `tell ui` auf.

## Oberfläche: `tell ui`

`tell ui [--port N] [--no-open] [--json]` startet den App-Server auf `127.0.0.1` und öffnet ihn mit `xdg-open`. Oberfläche (`windows/ui/`) und Server (`tell-desktop/`) sind dieselben wie bei Tell für Windows: Verlauf mit Suche und Rettungskarte, Wörterbuch, Snippets, Diktierprofile, Inkognito, Tastenmodi, Agents mit Tokens und Sperre, Webhooks. Ohne `--port` nimmt Tell den festen Port 47731 (damit eingetragene Agents ihn wiederfinden) und weicht aus, wenn er belegt ist; `--port N` nimmt genau diesen oder scheitert, `--port 0` einen freien.

- **Adresse:** Die Seite liegt unter `/session/<Token>/`, jede Abfrage unter `/api/` braucht das Token als Header `X-Tell-Token`; ohne Token 401, fremder `Host` oder `Origin` 403.
- **Kein Token in der Prozessliste:** `xdg-open` bekommt nur einen Einmal-Link (`/open/<Code>`). Er gilt 60 Sekunden, genau einmal und nur für Programme desselben Benutzers, und leitet dann auf die Sitzungsadresse weiter.
- **Agents:** `/v1` und `/mcp` verlangen ein Token aus „Agents & Webhooks“. „Agent-Zugriff sperren“ (oder eine unlesbare `mcp-access.json`) schließt beide mit 503, auch `tell mcp`.
- **Ohne Dienst** zeigt die Seite das und liest Verlauf, Wörterbuch und Einstellungen trotzdem von der Platte.
- **Geräte-Sync:** siehe unten.
- **Meetings:** Tell nimmt dein Mikrofon („Ich“) und den Ton deines Standard-Ausgabegeräts („Gegenüber“) als zwei getrennte Spuren auf, sobald du bestätigst, dass alle einverstanden sind. „Nur Text“ hält den Ton im Arbeitsspeicher und schreibt keine Audiodatei. Das Mikrofon ist dasselbe wie beim Diktat (`tell mic`, `avoid-bluetooth-mic`). Für den Call-Ton braucht Tell `pw-record` mit `--raw` oder `parec` (Paket `pulseaudio-utils`); fehlt er oder gibt es kein Ausgabegerät, schreibt Tell nur das Mikrofon mit und sagt das. Endet `tell ui`, endet auch die Aufnahme. Solange ein Meeting läuft, lädt die Oberfläche ihre eigene Spracherkennung (mit Parakeet rund 1,1 GB zusätzlich).
- **Videos und App-Shots:** siehe unten.
- **Nur über die Befehlszeile:** Mikrofon, Autostart und Updates stellst du mit `tell mic`, systemd und `tell update` ein.

Der Starter `tell.desktop` (Anwendungsmenü, Rechtsklick: „Diktat umschalten“) wird von `install.sh` nach `~/.local/share/applications/` gelegt und steckt im AppImage.

**Diktat-Taste unter GNOME und KDE (Wayland):** `tell doctor` fragt das Portal `org.freedesktop.portal.GlobalShortcuts` wirklich ab (`gdbus`, sonst `busctl`) und sagt, ob es da ist. Tell bindet es noch nicht selbst an; in beiden Fällen legst du ein eigenes Tastenkürzel auf `tell dictate toggle` (GNOME: Einstellungen → Tastatur → Tastenkürzel anpassen → Eigene Kürzel; KDE: Systemeinstellungen → Tastenkürzel → Befehl hinzufügen).

## Videos und App-Shots

Im Reiter „Videos“ nimmst du Bildschirm, Fenster oder Bereich auf, als Video mit Mikrofon oder als Foto. Alles bleibt auf dem Rechner, bis du im Standardprofil einen Link teilst.

| | Hyprland, sway | X11 |
|---|---|---|
| Foto | `grim` | `imagemagick`, `scrot` oder `ffmpeg` |
| Video | `wf-recorder` und `ffmpeg` | `ffmpeg` |
| Fenster | `hyprctl` oder `swaymsg` (dabei) | `xdotool` |
| Bereich | `slurp` | `slop` |
| Kopieren | `wl-clipboard` | `xclip` |

- **GNOME und KDE unter Wayland:** geht noch nicht. Tell sagt das und nimmt nichts auf.
- **Gesperrter Bildschirm:** Dann entsteht weder Foto noch Video. Meldet weder Hyprland noch `loginctl` eine Sperre, gilt der Bildschirm als offen.
- **App-Shots, im Zweifel kein Foto:** Kennt Tell die App im Vordergrund nicht oder steht sie auf der Sperrliste (Passwortmanager, `pinentry`, polkit-Dialoge, `hyprlock`, `swaylock`), entsteht kein Bild, auch nicht von Bildschirm oder Bereich. Ein Fenster-Foto entfällt auch, wenn das Fenster beim Auslösen wechselt.
- **Fenster-Videos:** Dieselbe Prüfung läuft einmal beim Start. Was später im Ausschnitt erscheint, prüft Tell nicht.
- **Bildschirm- und Bereichs-Videos:** Die Sperrliste gilt hier nicht. Aufgenommen wird alles, was zu sehen ist.
- **Passwortfelder** in anderen Apps erkennt Tell unter Linux nie.
- **Nichts geht verloren:** Ton und Bild liegen schon während der Aufnahme auf der Platte. Nach einem Absturz endet das Mikrofon, und der nächste Start macht aus den Resten ein Video. Geht das nicht, bleibt der Ton in der Liste, bis du ihn verwirfst.
- **Fenster und Bildschirm:** Ein Fenster-Video zeigt den Ausschnitt, an dem das Fenster beim Start lag. „Bildschirm“ ist unter X11 die ganze Fläche aller Monitore.
- **Zuschnitt:** Der Export schneidet ohne neues Kodieren, darum kann er bis zu einer Sekunde früher anfangen. Die Datei landet in `exports` in deinen Tell-Daten.
- **Noch nicht da:** Kamera, Obsidian-Look und die Video-Taste. Die Taste lässt sich einstellen, löst aber nichts aus.

## Geräte-Sync

Wie bei Tell für Mac, iPhone und Windows: Ende-zu-Ende verschlüsselt, ohne Konto. Einrichten, koppeln (Link, QR-Code oder 12 Wörter), Schlüssel wechseln, Tresor leeren und trennen in `tell ui` unter „Einstellungen › Allgemein › Geräte-Sync“. Der Abgleich im Hintergrund läuft alle 15 Minuten und kurz nach dem Aufwachen, **solange `tell ui` läuft**; der Dienst `tell daemon` gleicht nicht ab.

- **Schlüssel im Schlüsselbund:** Tell legt über den Secret Service (GNOME Keyring, KWallet, KeePassXC) einen eigenen Eintrag an und versiegelt damit `data/sync/pairing.json`. Vorhandene Einträge ändert es nie.
- **Schlüsselbund gesperrt oder gestört:** Der Sync pausiert mit einer Fehlermeldung. Tell öffnet keinen Passwortdialog und schreibt den Schlüssel nie ersatzweise im Klartext. Nach dem Entsperren geht es ohne Zutun weiter.
- **Gar kein Schlüsselbund:** Der Schlüssel liegt als Datei nur für deinen Benutzer (0600). Die Sync-Seite und `GET /api/sync` (`keyStorage: "file"`, `warning`) sagen das deutlich. Kommt später ein Schlüsselbund dazu, zieht er beim nächsten Abgleich um.
- **Netz:** nur HTTPS über `curl`, mit den Zertifikaten des Systems und ohne Umleitungen. Das Zugangs-Token geht über stdin an `curl`, nie in die Prozessliste.

## Webhooks

Tell kann nach jedem fertigen Diktat einen Endpunkt benachrichtigen (n8n, Zapier, eigener Server): Vertrag in `contract/events-v1.md`, Standard aus. Ohne `webhooks.json` kostet das nichts (ein Dateizugriff je Diktat, kein Thread, keine Outbox).

```sh
tell webhook status                       # Endpunkte (ohne Secret und Adresspfad), letzte Zustellungen (ohne Inhalte)
tell webhook test ep-1                    # webhook.test an einen konfigurierten Endpunkt (ID oder genau dessen Adresse)
```

`~/.local/share/tell/webhooks.json` (Beispiel in `contract/events-v1.md`) und das Secret als Datei `~/.local/share/tell/webhook-secrets/<secret_ref>` mit Rechten 0600 und mindestens 16 Byte; ist sie für andere lesbar oder zu kurz, wird nichts gesendet. Diktate feuern nur mit `"dictations": true` in `mcp-access.json`, nie aus geschützten Apps und nie mit `Kunde`, `POINT` oder einem eigenen Lokal-Label im Text. Remote-Ziele nur über `https://` (über `curl`, an die geprüfte Adresse gebunden), `http://` nur für `127.0.0.1`, `[::1]` und `localhost`; Sperrliste und Zahlenformen wie im Vertrag. Wiederholungen nach 1 s, 5 s, 30 s und 2 min, danach `dead`; offene Zustellungen überleben einen Neustart (`data/webhooks-outbox.json`, 0600, ohne Inhalte nach Abschluss).

## Coding-Agents verbinden

```sh
tell mcp-config           # MCP-Block für Claude Code / Cursor / Antigravity, TOML für Codex
tell mcp-config --json    # maschinenlesbarer MCP-Block und CLI-Übersicht
```

Den ausgegebenen Block in die Konfiguration des gewünschten Agents übernehmen. Der Agent startet dann `tell mcp` als lokalen stdio-Server. Tell ändert die Agent-Konfiguration nicht selbst und öffnet weder Ports noch Netzverbindungen. Die 18 Werkzeuge decken Status, Systemprüfung, Wörterbuch (lesen und ändern), Textbausteine (keine, die nach Passwort oder Schlüssel aussehen), Meetings (lesen, suchen, Marker setzen) und Diktate ab; `tell_list_clips` nennt nur Videos und App-Shots im Standardprofil, nie versiegelte oder solche mit geschützten Namen in Titel, Fenster, Notiz oder Transkript. Diktate liest ein Agent nur, wenn du sie in `tell ui` freigibst, Meetings nur einzeln freigegebene, Aufnahmen nie. „Agent-Zugriff sperren“ schließt alles sofort. Alternativ verbindet `tell ui` Claude Code, Codex und Cursor per Klick. Nur vertrauenswürdige Clients verbinden: Der Client entscheidet selbst, ob er die Ergebnisse an sein Modell weiterleitet. Die vollständige CLI bleibt separat verfügbar, mit `--help` und `--json`.

## Bauen und prüfen

Die Binärdatei `tell` baut die Crate in diesem Ordner (`cargo build --release --locked --features sherpa`): Sie verbindet den Kern `../tell-core-rs` (Dienst, CLI) mit dem App-Server `../tell-desktop`. `cargo test --locked` startet die echte Binärdatei mit echtem Server und Dienst, ohne Fenster und Browser; die Oberfläche in Chrome prüft `node ../scripts/e2e-ui.mjs --linux-bin <tell>`.

`package.sh` baut Tarball, Manifest und AppImage nach `dist/`; Signieren steht im Kopf der Datei. Das Sprachmodell lädt `share/fetch-model.sh` (aus `install.sh` und dem AppImage) von einer festen Hugging-Face-Revision (`rev=`), weil sich `main` ändern kann; `check-model-pin.sh` prüft das vor jedem Paket, mit `--online` auch jede Prüfsumme gegen Hugging Face. Vor jedem Release läuft `e2e.sh` auf echter Hardware unter Hyprland: schwache Hardware (2 Kerne, 2 GB), installieren, per Taste in Terminal und GTK-Feld diktieren, gute und manipulierte Updates bei laufender Aufnahme, eine signierte, aber kaputte Version (Tell bleibt), Absturz mitten im Diktat. Ohne Hyprland und GPU (Boat-Box) läuft dasselbe unter sway headless: `e2e-boat.sh` holt Pakete, Modell und eine lange LibriVox-Lesung. `live-check.sh` prüft X11-Taste und langes Tippen unter Xvfb sowie den echten Einfüge-Weg unter sway.

`e2e-webhooks-ui-boat.sh` ist der Lauf für Webhooks, `tell ui` und die Budgets aus `docs/performance-budgets.md` auf einer frischen Boat-Box: Gate (Tests, `cargo check` für `x86_64-pc-windows-gnu`), Release-Binary mit sherpa, echter Dienst mit echtem Modell und virtuellem Mikrofon unter Xvfb, dann `e2e_webhooks_ui.py` mit einem echten Loopback-Empfänger (HMAC unabhängig in Python), `tell history`, `tell ui` per HTTP und der Messung von Leerlauf-CPU, RAM und 3-s-Latenz. Die Zahlen landen in `e2e-webhooks-ui.json`.

Das AppImage enthält nur Dienst und Befehle. Ohne Befehl gestartet lädt es fehlende Modelldateien (`share/fetch-model.sh`, dieselbe Revision und Prüfsummen wie `install.sh`) und startet dann den Dienst; `Tell-linux-x86_64.AppImage install-model` lädt nur das Modell. Es aktualisiert sich nicht selbst: neue Datei ersetzt die alte, Daten unter `~/.local/share/tell` bleiben.

**Release-Kandidat:** `release.sh --verify [<commit>]` baut den Commit zweimal von null in der festen Umgebung aus `Containerfile` (Ubuntu 24.04 per Digest, Rust 1.100.1, appimagetool 1.9.1, Laufzeit 20251108, alles mit SHA-256) und vergleicht jedes Byte; Ergebnis in `dist/`: Tarball, AppImage, `manifest.json`, `SHA256SUMS`, `release.json` (Commit, Werkzeuge, Modell-Revision und -Summen, Artefakte). `release-check.sh dist [--old <tell mit Testschlüssel> --key <PEM>] [--model <Ordner>] [--public <Ordner>]` prüft ihn auf frischem Ubuntu 24.04 ohne Desktop und Mikrofon: Neuinstallation und Update für Tarball und AppImage, abgelehnte manipulierte Updates, Erkennung einer echten deutschen Aufnahme, `tell ui` und `tell mcp`. Freigabeschritte: `RELEASE.md`.
