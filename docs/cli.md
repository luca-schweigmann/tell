# `tell` CLI (D-014, Agent-First)

Mit `tell` prüfen und stellen Agents (Claude Code, Codex, Antigravity, Ben, Hermes) die laufende Tell-App vom Terminal aus ein. Dafür braucht es weder `defaults write` noch `pkill` noch Klicks in der Oberfläche. Jede Änderung gilt sofort, ohne Neustart.

Diese Seite beschreibt die CLI der Mac-App. Unter Linux gilt der Abschnitt [Linux](#linux-030).

## Installieren

- **Im Bundle:** `Tell.app/Contents/Helpers/tell` ist ein relativer Symlink auf `../MacOS/Tell` (dasselbe Binary, headless). `Contents/MacOS/tell` geht nicht, weil APFS ohne Groß/Klein-Unterscheidung `tell` und `Tell` als dieselbe Datei sieht.
- **In den PATH:** Tell > Einstellungen > Erweitert > Für Entwickler > Schalter `Befehl tell im Terminal` legt `~/.local/bin/tell` atomar als Symlink auf `Contents/Helpers/tell` an; Ausschalten entfernt per `unlink` nur genau diesen eigenen Verweis. Ein fremder Eintrag (Datei oder Symlink) bleibt unberührt, die Zeile zeigt dann „schon ein anderer Befehl“. Zeigt der Link auf eine alte Tell-Kopie, muss er manuell entfernt werden.
- **Entwickler-Build:** `app/dist/Tell.app/Contents/MacOS/Tell <befehl>` (oder `swift run --package-path app <befehl>`). Jedes Wort als erstes Argument geht in die CLI, auch ein vertippter Befehl (der endet mit Exit 2). Die App startet so nie versehentlich.

## Regeln

- `--json` geht überall. Die Ausgabe ist dann genau ein JSON-Objekt auf stdout mit `ok` (bool). Fehler sehen so aus: `{"ok": false, "error": {"code", "message", "hint"}}`.
- `--help` bzw. `-h` geht überall, auch `tell <befehl> --help`.
- **Exit-Codes:** `0` = Erfolg, `1` = nicht gefunden, Schreiben fehlgeschlagen oder `doctor` mit offenem Fehler, `2` = ungültige Eingabe (Befehl, Option, Wert, Kollision).
- **Live-Reload:** Jede schreibende Aktion schreibt erst atomar (UserDefaults der App bzw. `glossary.json`/`snippets.json`, 0600). Danach sendet sie `app.usetell.Tell.cliConfigChanged` (`DistributedNotificationCenter`, `deliverImmediately`). Die App lädt dann `Settings`, Auslöser (Hotkey-Tap), Mikrofon, Wörterbuch und Snippets neu.
- **Rechte:** TCC-Freigaben gelten je App, nicht für das Terminal. `status` und `doctor` fragen deshalb per `app.usetell.Tell.cliStatusRequest` bei der laufenden App nach. Die App schreibt `<home>/data/app-status.json` (0600, nur Rechte, PID, Version, kein Inhalt). Die CLI wartet bis 1,5 s. Antwortet die App nicht, steht `permissions.source` auf `stale` oder `unavailable`.
- **Ziel-Domain:** Im Bundle gilt die Bundle-ID des Bundles (`de.lucaschweigmann.superwispr` lokal, `app.usetell.Tell` öffentlich). Ohne Bundle gilt eine laufende Tell-App, danach `/Applications/Tell.app`. `TELL_DEFAULTS_SUITE` überschreibt das (Tests). `SUPERWISPR_HOME` wählt den Datenordner wie bei der App.
- **Privacy-Invariante:** Der Befehl `tell transcribe` verarbeitet die ausdrücklich angegebene lokale Datei und speichert ein neues Diktat. Er löst weder Hooks noch Webhooks aus. Die CLI greift auf keine Meetings zu. Vorhandene Diktate liest `tell history`, rein lesend, nur mit dem Opt-in aus Tell (`mcp-access.json`, Standard aus) und über denselben Kern wie `tell_search_dictations` (`AgentDictations`: geschützte Apps, Kunde und eigene Lokal-Labels fehlen immer; ohne vorhandenen Verlauf entsteht nie eine Datenbank). Der Selftest prüft das am Quelltext.

## Lokale Dateien transkribieren

```sh
tell transcribe "Beispiel.m4a" --profile Deutsch --json
```

Tell liest die erste Audiospur von WAV, M4A, MP3, MP4, MOV, AAC und FLAC mit AVFoundation. Nach dem Auflösen symbolischer Links muss das Ziel eine reguläre Datei bis 2 GiB mit höchstens zwei Stunden Audio sein. Ohne Profil gilt die lokale Standarderkennung. Das gewählte Modell muss installiert sein. Ein fehlender oder mehrdeutiger Profilname bricht den Import ab.

Ohne `--json` gibt Tell den Text aus. Mit `--json` enthält stdout ein Objekt mit `ok`, `text`, `id` und `source`. Tell speichert eine lokale WAV-Kopie und den Dateinamen im Verlauf. Bei aktivem Geräteschutz bleibt der Eintrag im geschützten Verlauf. Im Inkognitomodus ist der Import gesperrt. Lässt sich das Ergebnis nicht speichern, endet der Befehl mit Exit 1 und gibt den erkannten Text trotzdem aus, mit `--json` im Feld `text`.

## Befehle

| Befehl | Wirkung |
|---|---|
| `tell status [--json]` | Laufende App (PID, Version/Build), Rechte (`microphone`, `accessibility`, `inputMonitoring`, `screenRecording`, `hotkeyActive`), Sprachmodell (vorhanden, Name, geladen), Erkennung (siehe unten), Mikrofon (Name, UID, Transporttyp, Bluetooth gemieden), Auslöser, Anzahl Begriffe/Korrekturen/Snippets |
| `tell doctor [--json]` | Alle Voraussetzungen als Liste `checks[]` mit `status` (`ok`/`warn`/`error`), `fix` und, wo möglich, `command`. Exit 1, wenn ein `error` offen ist |
| `tell config list\|get <key>\|set <key> <value> [--json]` | Typ-sichere Einstellungen (bool, int mit Grenzen, enum mit festen Werten) |
| `tell trigger list\|set <role> <spec> [--mode auto\|hold\|toggle] [--json]` | Auslöser setzen. `role` ∈ `primary`, `secondary`, `appshot`, `send`. Ohne `<spec>`, nur `--mode`, ändert sich nur der Modus |
| `tell mic list\|set <uid\|name\|auto\|builtin> [--json]` | CoreAudio-Eingänge mit `transport` (`built-in`, `usb`, `bluetooth`, `virtual`, `continuity`, …). Ein Teilname reicht, Akzente zählen nicht (`rode` findet `RØDE PodMic USB`) |
| `tell dictionary list\|add <term> [--alias <gehört>]\|remove <term>\|remove --alias <gehört> [--json]` | Wörterbuch (`LocalGlossaryStore`) |
| `tell snippet list\|add <auslöser> <text>\|remove <auslöser> [--json]` | Voice-Snippets (`SnippetStore`) |
| `tell history [--query <text>] [--since <iso\|24h\|7d>] [--until <iso\|24h\|7d>] [--limit <1..50>] [--json]` | Eigene Diktate, neueste zuerst, nur lesend. Zeit als ISO 8601 (`2026-12-09`, `2026-12-09T08:00:00Z`) oder relativ (`30m`, `24h`, `7d`, `2w`); ein Datum ohne Uhrzeit gilt in UTC, als `--until` mit dem ganzen Tag. Ungültige Angaben enden mit Exit 2. Ohne Opt-in in Tell (Einstellungen › KI-Agents › Diktate) kommt `enabled: false`, `count: 0` und ein Hinweis, Exit 0 |
| `tell version [--json]` | Version und Pfad der CLI |

**Erkennung in der privaten Entwicklungsversion**

`asr.selected` ist die Wahl in den Einstellungen. `asr.engine` nennt das bereite Modell (`parakeet`, `cohere-nano-metal` oder `cohere-nano-coreml`). Meldet die App, dass kein Modell bereit ist, steht dort `null`. Ohne aktuelle Meldung zum Modell steht unter `source` der Wert `expected`. Dann ist die Angabe eine Erwartung anhand der Einstellungen und der vorhandenen Dateien. Ohne aktuelle Bereitschaftsmeldung bleiben `asr.ready` und `model.loaded` auf `null`. Die Meldung belegt nicht, mit welchem Modell ein einzelnes Diktat erkannt wurde.

Eine explizite Wahl bleibt bestehen. Sonst bevorzugt Tell ein kompatibles lokales Cohere-Modell. Ab macOS 26 beginnt auch ein frischer Mac ohne Parakeet mit Cohere. Ein vorhandenes Parakeet bleibt ohne kompatibles Cohere die Voreinstellung. Während eines Diktats kann Parakeet übernehmen, wenn es geladen oder auf dem Mac vorhanden ist. Bei der Vorbereitung oder einem erneuten Ladeversuch kann Tell fehlende Modelldateien herunterladen. Mit `tell config set asr-engine parakeet` wechselt man zurück.


### Einstellungen (`tell config list`)

`avoid-bluetooth-mic` (Standard `true`: „Automatisch“ nimmt statt eines Bluetooth-Headsets das eingebaute, sonst ein USB-Mikrofon; ein ausdrücklich gewähltes bleibt), `pre-roll` (`off|warm|always`), `auto-learn`, `context-enabled`, `keep-in-clipboard` („Diktat in Zwischenablage behalten“, Standard `true`; `false` legt das vorher Kopierte zurück), `paste-enabled`, `restore-delay-ms` (0 bis 5000), `show-menubar-icon`, `hud-anchor` (`top-left|top-center|top-right|bottom-left|bottom-center|bottom-right`), `model-polish` (`auto|fast-only|apple-intelligence`), `asr-engine` (`parakeet|cohere-nano`; Modellwahl und Rückfall siehe oben), `cohere-mode` (`clean|verbatim`), `cohere-language` (`auto|ar|de|el|en|es|fr|it|ja|ko|nl|pl|pt|vi|zh`, mehrere mit Komma: `de,en`; Text in einer Schrift, die zu keiner gewählten Sprache passt, gilt als nicht verstanden und wird nie eingefügt), `expressive-voice`, `vocabulary-boost`, `incognito`, `leave-dictation-out-of-meetings` (Standard `true`: die Meeting-Mikrofonspur bleibt während eines Diktats für genau diese Länge still), `arrow-shot`, `shift-sends`, `enter-sends`, `t3-draw`, `t3-cursor-marker`, `t3-rich-context`, `t3-screenshot`, `t3-shot-scope` (`window|display`), `t3-delivery-mode` (`clipboard|composer|direct-send`), `t3-send-directly`, `t3-auto-zoom`, `appshot-to-last-agent`.

Bool-Werte: `true/false`, `on/off`, `1/0`, `yes/no`, `ja/nein`, `an/aus`.

### Auslöser-Specs

`^` (Keycode 10, deutsche Taste links neben der 1), `cmd+^`, `ctrl+^`, `right-option`, `left-option`, `right-shift`, `left-control`, `fn`, `mouse3`, `cmd+mouse3`, `ctrl+opt+space`, `f13`, `keycode:10`, `none` (leert `secondary`, `appshot` oder `send`). Modifier: `cmd`, `ctrl`, `opt`/`alt`, `shift` (auch `⌘⌃⌥⇧`). Einzelne Buchstaben gelten im aktuellen Tastaturlayout. Kollisionen enden mit Exit 2 und `error.code = "collision"`, zum Beispiel ein Auslöser, den schon eine andere Rolle hat, die rechte Command-Taste oder ⌃⌥Leertaste (Talk-to-Mac), Esc oder Linksklick.

## Beispiele für Agents

```sh
tell status --json | jq '.permissions, .microphone.active'
tell doctor --json | jq -r '.checks[] | select(.status != "ok") | "\(.title): \(.command // .fix)"'
tell config set avoid-bluetooth-mic true
tell trigger set primary cmd+^ --mode hold
tell trigger set appshot none
tell mic set builtin
tell dictionary add Vercel --alias fussel
tell snippet add "kalender link" "https://cal.com/luca"
```

`tell status --json` (gekürzt):

```json
{
  "ok": true,
  "app": { "running": true, "pid": 94821, "version": "5.1.1", "build": "27", "bundleId": "de.lucaschweigmann.superwispr" },
  "permissions": { "source": "app", "microphone": "granted", "accessibility": true, "inputMonitoring": true, "screenRecording": false, "hotkeyActive": true },
  "model": { "available": true, "name": "parakeet-ultra", "loaded": true },
  "microphone": {
    "selection": "auto", "avoidBluetooth": true, "avoidedBluetooth": false, "fellBack": false,
    "active": { "name": "RØDE PodMic USB", "uid": "AppleUSBAudioEngine:…", "transport": "usb", "bluetooth": false }
  },
  "triggers": {
    "primary": { "spec": "mouse3", "mode": "toggle", "title": "Maustaste 3" },
    "secondary": { "spec": "right-option", "mode": "toggle", "title": "Rechte ⌥ Option" },
    "appshot": { "spec": "cmd+mouse3", "mode": "toggle", "title": "⌘Maustaste 3" },
    "send": null, "shiftSends": true, "enterSends": true
  },
  "dictionary": { "terms": 42, "aliases": 7 },
  "snippets": { "count": 3 }
}
```

`tell trigger set secondary mouse3 --json` bei Kollision:

```json
{ "ok": false, "error": { "code": "collision", "message": "mouse3 geht nicht für secondary: Schon für eine andere Aktion belegt." } }
```

## Linux (0.3.0)

Das Linux-`tell` (`linux-v0.3.0`) ist Dienst, CLI, Oberfläche und MCP-Server in einer Binärdatei. `--json` und die Exit-Codes gelten wie oben, die Einstellungen heißen teils anders (`tell config list`). `tell <befehl> --help` nennt alle Optionen.

| Befehl | Wirkung |
|---|---|
| `tell ui [--port N] [--no-open]` | Oberfläche im Browser auf `127.0.0.1`: Verlauf mit Rettungskarte, Meetings, Wörterbuch, Snippets, Diktierprofile, Inkognito, Geräte-Sync, Agents und Webhooks |
| `tell setup` | Einrichtung: Start-Check, Diktat-Taste, Stil, erstes eigenes Wort |
| `tell dictate toggle` | Diktat umschalten, etwa für ein eigenes Tastenkürzel unter GNOME und KDE |
| `tell recover [--transcribe]` | Offene Aufnahmen zeigen oder nachträglich erkennen, auch nicht verstandene (`notUnderstood`) |
| `tell correct <text>` | Letztes Diktat korrigieren |
| `tell mcp`, `tell mcp-config` | Lokaler MCP-Server über stdio mit 18 Werkzeugen, fertiger Block für den Client |
| `tell api` | Adresse von REST und MCP über HTTP, solange `tell ui` läuft |
| `tell update` | Signiertes Update, nur auf Aufruf |

- **Meetings** nimmt `tell ui` über PipeWire auf, Mikrofon und Call-Ton als zwei Spuren, erst nach bestätigtem Einverständnis aller. „Nur Text“ hält den Ton im Arbeitsspeicher.
- **Geräte-Sync** ist Ende-zu-Ende verschlüsselt und gleicht ab, solange `tell ui` läuft.
- **Bildschirmsperre:** Wird der Bildschirm während eines Diktats mit gehaltener Taste gesperrt, endet die Aufnahme. Tell fügt nichts ein, der Text liegt im Verlauf.
- **Clips** gibt es unter Linux noch nicht.

Details: [`crossplatform/linux/README.md`](../crossplatform/linux/README.md).

## Prüfen

`cd app && swift test` enthält `CLIContracts`. Der Test läuft mit eigenem `SUPERWISPR_HOME` und eigener UserDefaults-Suite und prüft alle Befehle, ungültige Eingaben und den Installer. Als echten Beweis startet er das gebaute Binary als CLI-Prozess (`config set`, `trigger set`) und prüft, dass ein Beobachter die Distributed Notification empfängt und `Settings` live neu lädt.
