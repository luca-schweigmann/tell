# tell-core-rs

Plattformübergreifender Kern von Tell für Linux (Wayland/Hyprland, X11) und Windows 11. Das Crate `tell-core` liefert
die Bibliothek `tell_core` und die Binärdatei `tell`. Die macOS-App und `TellCore/` (Swift) bleiben unberührt; dieses
Crate ist der Rust-Port der Nachbearbeitung plus alles, was auf Linux/Windows plattformspezifisch ist.

Die Binärdatei hier ist nur der Kern, ohne Fenster. Das ausgelieferte Linux-`tell` mit `tell ui` baut `../linux` aus diesem
Kern und der gemeinsamen Oberfläche `../tell-desktop`.

## Module

| Modul | Inhalt |
|---|---|
| `postprocess`, `context`, `term_snapper`, `text_kit`, `wordlists` | Port von `LocalPostprocess`, `ContextDisambiguator`, `TermSnapper`, `TextKit`: Aliase → Füllwörter → Schleifen → Kontext → Snapping, Zeichen für Zeichen wie Swift |
| `learning` | Port von `CorrectionLearning` und der Lernregeln des Glossar-Stores |
| `glossary`, `snippets`, `swift_json` | `glossary.json` und `snippets.json` im Tell-macOS-Format (gleiche Bytes: sortierte Schlüssel, `"k" : v`, 0600, atomar per `rename`, `rev`/Löschmarker, Allerweltswort-Ablehnung); Snippet-Ersetzung wie in `DictationPipeline.swift` |
| `pipeline` | Nachbearbeitung + Snippet-Ersetzung auf dem fertigen Text |
| `recorder`, `wav` | `SafeRecorder` und `RecordingStore`: Audio sofort auf Platte, Kopf nach jedem Block gültig, Text vor dem Einfügen gespeichert, `recover()` |
| `asr` | Trait `AsrEngine`, `MockAsr`, `transcribe_long` (stückweise bei langen Aufnahmen), `SherpaOnnxEngine` hinter Feature `sherpa` (Parakeet TDT 0.6B v3, INT8 oder FP32 je nach Ordnerinhalt, `nemo_transducer`, greedy, `num_threads` Standard 6, Stücke ≤ 30 s mit Schnitt im leisesten 100-ms-Fenster der letzten 5 s) |
| `asr` (Feature `cohere-onnx`) | `CohereOnnxEngine`: Cohere Transcribe 2.0 Nano, wählbar über `asr-engine`, mit Rückfall auf Parakeet (`../README.md`) |
| `platform` | Traits `TextInjector`, `GlobalHotkey`, `MicSource`; Linux: `WtypeInjector` (wl-copy + wtype, Zwischenablage-Guard), `XdotoolInjector`, Backend-Erkennung (Hyprland / Wayland-Portal / X11), `HyprlandHotkey` (`hyprctl keyword bind/bindr`) + Trigger-Socket, `PactlMicSource`; Windows: `WindowsHotkey` (`WH_KEYBOARD_LL`) und `WindowsInjector` (`SendInput`, `KEYEVENTF_UNICODE`) unter `cfg(windows)`; alle Befehle laufen über den injizierbaren `CommandRunner` |
| `config`, `home`, `cli` | Konfiguration (`config.json`), Datenordner, Agent-CLI |

Datenordner: `TELL_HOME`, sonst Linux `$XDG_DATA_HOME/tell` (`~/.local/share/tell`), Windows `%APPDATA%\Tell`.
Darunter `config.json`, `data/glossary.json`, `data/snippets.json`, `data/recordings/`, `models/<modell>/`.

## Agent-CLI-Vertrag (D-014)

Jeder Subcommand versteht `--json` und `--help`. Mit `--json` kommt genau ein JSON-Objekt auf stdout, ohne `--json` eine
kurze menschliche Ausgabe. Exit-Codes: `0` Erfolg, `1` Laufzeit-/Umgebungsfehler (nicht gefunden, Werkzeug oder Modell fehlt;
`doctor` bei nicht bereitem System), `2` falsche Eingabe (unbekannter Schlüssel, ungültiger Wert, Parse-Fehler).

```text
tell status | doctor | recover [--transcribe]
tell correct "<richtiger Text>" [--id <diktat>]                  (lernt nur mit auto-learn)
tell history [--query <text>] [--since <iso|30m|24h|7d|2w>] [--until <iso>] [--limit <1..50>]   (nur lesend, nur mit Freigabe)
tell config list | get <key> | set <key> <value>
tell trigger list | set <primary|secondary|appshot> <chord>     (fire <name> press|release: versteckt, für Compositor-Bindungen)
tell mic list | set <id|auto>
tell dictionary list | add <term> [--heard <phrase>] | remove <term> [--alias]
tell snippet list | add <trigger> <text> | remove <id|trigger>
tell postprocess --text "…" [--no-glossary] [--no-snippets]
tell transcribe <wav> [--threads N]                             (nur mit --features sherpa oder cohere-onnx)
```

**`tell history`** (Parität zu Tell macOS `tell history` und MCP `tell_search_dictations`, Kern in `src/history.rs`): liest nur lesend die
zugestellten Diktate aus `data/recordings/` und legt nie Dateien oder Ordner an. Ohne `"dictations": true` in `<TELL_HOME>/mcp-access.json`
(fehlt, kaputt oder `false`: aus) kommt `{"ok": true, "enabled": false, "count": 0, "dictations": [], "hint": …}` mit Exit 0 und der Ordner
bleibt ungelesen. Mit Freigabe fehlen Diktate aus `protectedApps` (Anzeigename oder Programm) und solche, die `Kunde`, `POINT` oder ein
`protectedLabels`-Label nennen (Wortfolge, ohne Groß-/Kleinschreibung, Akzente und Satzzeichen). `--since`/`--until` nehmen ISO 8601
(`2026-12-09`, `2026-12-09T08:00:00Z`, mit Versatz) oder relativ (`30m`, `24h`, `7d`, `2w`); ein Datum ohne Uhrzeit gilt in UTC und schließt
als `--until` den ganzen Tag ein. Falsche Werte für `--since`, `--until`, `--limit` (nur 1 bis 50) und `--query` (nicht leer) enden mit Exit 2,
auch ohne Freigabe, und der Fehler nennt nie den übergebenen Wert. Die Zeit eines Diktats ist die Änderungszeit seiner Textdatei.

Erfolg und Fehler:

```json
{ "ok": true, "key": "num-threads", "value": 0, "default": 0, "is_default": true, "type": "int", "range": [0, 64], "description": "…" }
{ "ok": false, "error": { "code": "unknown_key", "message": "unbekannter Schlüssel „nope“" } }
```

Konfigurationsschlüssel (Standard): `avoid-bluetooth-mic` (`true`), `pre-roll` (ms, `300`), `auto-learn` (`true`),
`hud-anchor` (`topCenter`; `topLeft|topCenter|topRight|bottomLeft|bottomCenter|bottomRight`), `model`, `model-dir`,
`num-threads` (`0` = physische Kerne, höchstens 8), `asr-engine` (`parakeet|cohere-nano`), `cohere-mode` (`clean|verbatim`),
`cohere-language` (Diktiersprachen: `auto`, ein ISO-Code oder mehrere mit Komma, `de,en`; Text in einer Schrift, die zu keiner passt, gilt als nicht verstanden und wird nie eingefügt), `mic`, `paste-chord`, `restore-clipboard`, `paste-restore-delay` (ms, `650`), `trigger.primary` (`rightalt`), `trigger.secondary`, `trigger.appshot`.
Tastenkombinationen: `rightalt`, `ctrl+alt+space`, `super+shift+d` …; `none` schaltet secondary/appshot ab.

`doctor --json` liefert: `ok`, `os`, `arch`, `backend` (`kind`: `hyprland|wayland_portal|x11|windows|unsupported`), `model`
(`dir`, `present`, `files`), `mic`, `triggers`, `listener`, `tools` (`wtype`, `wl-copy`, `wl-paste`, `xdotool`, `hyprctl`, `pactl`, `parec`),
`uinput`, `injector`, `checks[]`, `problems[]`.

## Testen

```sh
cargo test                       # headless: keine Tasten, Zwischenablage, Fenster; alles über gemockte Runner
cargo clippy --all-targets
# Windows/Linux-Targets nur prüfen (kein Linken); braucht die rustup-Toolchain mit installierten Targets:
rustup target add x86_64-pc-windows-gnu aarch64-pc-windows-msvc x86_64-unknown-linux-gnu
cargo check --all-targets --target x86_64-pc-windows-gnu
# Homebrew-rustc hat keine Windows-std: dann die rustup-Toolchain explizit nehmen
TC=$(rustup +stable which rustc | xargs dirname); PATH="$TC:$PATH" "$TC/cargo" check --all-targets --target aarch64-pc-windows-msvc
# echter Build mit Spracherkennung (lädt die sherpa-onnx-Bibliothek beim Build von GitHub, statisch gelinkt, ~41 MB)
cargo build --release --features sherpa
TELL_HOME=/pfad tell config set model v3-fp32 && tell transcribe clip.wav --json
# zusätzlich wählbar: Cohere Transcribe 2.0 Nano (ONNX Runtime wird zur Laufzeit geladen)
cargo build --release --features sherpa,cohere-onnx
cargo test --features cohere-onnx --lib
# Feature sherpa nur typprüfen, ohne die native Bibliothek zu laden:
SHERPA_ONNX_LIB_DIR=$(mktemp -d) cargo check --features sherpa
```

`tests/parity.rs` lädt `TellCore/Tests/TellCoreTests/Fixtures/postprocess_parity.json` per relativem Pfad (375 Fälle) und meldet
die Quote je Fall-Typ (`cargo test --test parity -- --nocapture`). `tests/fixtures/swift_*.json` hat echter Swift-Code
(`JSONSerialization`/`JSONEncoder`) geschrieben; `tests/formats.rs` liest sie und schreibt sie Byte für Byte identisch zurück.
