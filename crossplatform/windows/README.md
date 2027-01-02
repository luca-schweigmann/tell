# Tell für Windows 10/11 (x64)

`tell.exe` ist die Windows-Fassung von Tell auf dem gemeinsamen Rust-Kern `../tell-core-rs`: Taste halten, sprechen,
loslassen, der Text steht im aktiven Fenster. Sie braucht keine Administratorrechte, weder bei der Installation noch im
Betrieb, und schreibt nichts nach `HKLM` oder `Program Files`.

## Zwei Auslieferungen

| Datei | Für wen | Schreibt nach |
|---|---|---|
| `Tell-win-x64-Setup.exe` | eigener PC | Programm in `%LocalAppData%\Tell`, Daten in `%LocalAppData%\TellData`, Uninstall-Eintrag in `HKCU` |
| `Tell-win-x64-portable.zip` | gesperrte PCs wie bei POINT | nur in den entpackten Ordner (`TellData\`) |

Portabel läuft Tell, sobald neben `tell.exe` eine Datei `portable.flag` liegt. Im Zip liegt `tell.exe` in `current\`
(Velopack ersetzt diesen Ordner bei Updates), darum zählt dort das Flag in der Wurzel; Velopacks eigener Marker `.portable`
gilt genauso. Im Portable-Modus werden `TELL_HOME` und `%LocalAppData%` nicht angefasst.

Die installierte Fassung trennt Programm und Daten, weil Velopack bei der Deinstallation `%LocalAppData%\Tell` ganz löscht.
Daten älterer Versionen (`config.json`, `data\`, `models\`, `logs\` im Programmordner) zieht der erste Start einmal nach
`TellData` um. Liegt ein Eintrag schon an beiden Orten, kommen fehlende Dateien einzeln dazu; nichts wird überschrieben,
verschiedene alte Dateien landen unter `TellData\Altdaten\` und die Startmeldung sagt das. Lässt sich etwas nicht
verschieben (eine alte Instanz hält es offen), startet Tell nicht und nennt die Datei: sonst bliebe sie dort, wo die
Deinstallation sie löscht. Pro Benutzer und Datenordner läuft höchstens eine Tray-App (Mutex aus SID und Ordner).

Im Datenordner liegen `config.json`, `data\recordings\` (der Verlauf: je Diktat `.done.wav`, `.txt`, `.raw.txt`),
`data\glossary.json`, `data\snippets.json`, `models\` und `logs\tell.log` (ohne diktierten Text).

## Was beim Diktieren passiert

1. **Taste** (`trigger.primary`, Standard `rightalt` = AltGr): ein Low-Level-Tastaturhook meldet Drücken und Loslassen.
   Das künstliche „Strg links“, das AltGr auf deutschen Layouts mitschickt, wird übersprungen. Liegt die Taste allein auf
   Alt oder Windows, verhindert eine Maskentaste, dass beim Loslassen Menüleiste oder Startmenü aufgehen. Wer mit AltGr
   ein Zeichen tippt (AltGr+Q für „@“, AltGr+7 für „{“), diktiert nicht: kommt in den ersten zwei Sekunden nach dem
   Drücken eine weitere Taste dazu, verwirft Tell die Aufnahme, egal wie lange die Tasten gehalten werden. Eine später
   versehentlich berührte Taste beendet ein laufendes Diktat nicht.
2. **Aufnahme** über WASAPI (Shared Mode, Windows wandelt nach 16 kHz mono). Jeder Block geht sofort in `<id>.wav.part`
   auf die Platte. Mit `pre-roll` (Standard 300 ms) bleibt das Mikrofon nach einem Diktat am Netzteil 60 Sekunden offen und hält
   die letzten Millisekunden in einem Ring; das nächste Diktat beginnt mit ihnen, wie unter macOS. Auf Akku, im
   Energiesparmodus, bei gesperrter Sitzung, dunklem Bildschirm und im Ruhezustand geht das Mikrofon direkt nach dem
   Diktat zu (`src/power.rs`, wie macOS 5.5.6), damit Windows im Leerlauf in den Standby geht; eine laufende Aufnahme
   bricht das nie ab. Bluetooth-Mikrofone wählt Tell nie von selbst und hält sie nie offen.
3. **Erkennung** mit Parakeet Ultra (nachtrainiertes Parakeet TDT 0.6B v3, Lizenzhinweis `packaging/MODEL-NOTICE.txt`)
   über sherpa-onnx (Threads: physische Kerne, höchstens 8, `num-threads` überschreibt). Lange Diktate werden schon während des Sprechens stückweise erkannt, nach dem Loslassen bleibt nur das
   letzte Stück. Hängt die Erkennung länger als 2 Minuten plus doppelte Aufnahmelänge, gibt Tell auf, lädt das Modell neu
   und das nächste Diktat läuft normal; die Aufnahme bleibt offen. Danach die Nachbearbeitung des Kerns (Platzhalter
   `{datum}`, `{uhrzeit}`, `{wochentag}` aus der Ortszeit). Der Text wird als `<id>.txt` gespeichert, bevor irgendetwas
   eingefügt wird. Vom Verlauf bleiben die fünf neuesten zugestellten Aufnahmen (höchstens 7 Tage); offene nie gelöscht.
4. **Einfügen:** kurze Texte tippt `SendInput` als Unicode (äöüß€ und Emoji unabhängig vom Tastaturlayout), in Stücken
   von 50 Zeichen. Vor jedem Stück prüft Tell, ob das Zielfenster noch vorn ist. Ab 400 Zeichen fügt Tell über die
   Zwischenablage ein und stellt den alten Inhalt wieder her. Hat der Nutzer inzwischen selbst kopiert, bleibt sein
   Inhalt stehen; das prüft Tell jeweils, während es die Zwischenablage geöffnet hält. Liegt dort mehr als reiner Text
   (Bild, Dateien, formatierter Text aus Word oder dem Browser), bleibt die Zwischenablage unberührt und auch der lange
   Text wird getippt.

Der Text wird nicht eingefügt, sondern in Zwischenablage und Verlauf abgelegt und mit einem Hinweis gemeldet, wenn

- das Zielfenster mit Administratorrechten läuft (Windows verwirft dort Eingaben eines normalen Programms stumm, darum
  prüft Tell die Integritätsstufe vorher),
- das Fenster seit dem Loslassen der Taste gewechselt hat (wechselt es erst mitten im Tippen, hört Tell sofort auf und
  sagt, dass ein Teil schon dort steht),
- kein Eingabefenster da ist (Sperrbildschirm, UAC-Abfrage) oder Windows die Eingabe ablehnt.

Scheitert die Erkennung (Modell fehlt, lädt nicht), bleibt die Aufnahme liegen; „Offene Diktate nachholen“ im Tray-Menü
erkennt sie später und legt sie in den Verlauf, ohne etwas in ein Fenster zu tippen. Das neueste kommt zusätzlich in die
Zwischenablage; klappt das nicht, sagt die Meldung das und nennt nur den Verlauf. Nach einem Absturz rettet der nächste
Start angefangene Aufnahmen.

## Oberfläche

Tray-Symbol ist das Tell-Zeichen (Apfel mit Pfeil): in Ruhe als Umriss, hell oder dunkel passend zur Taskleiste
(`SystemUsesLightTheme`), bei Aufnahme als roter Apfel, bei der Erkennung mit Glanzlauf. Menü: Letztes Diktat kopieren,
Verlauf öffnen, Offene Diktate nachholen, Nach Updates suchen, Tell beenden.

Die Pille folgt dem Mac (5.5.5): Tell-Zeichen mit Zuständen (bereit, hört zu, verarbeitet, Treffer, Warnung), Pegel in dB
wie auf dem Mac, Zeit ab 5 s, Hinweis bei stummem Mikrofon. Stil über `pill-style` (`compact` 32 dp, `sculpted` 38 dp,
`ambient` 40 dp), Lage über `hud-anchor` (sechs Punkte). Sie nimmt nie den Fokus; nur die Kapsel selbst ist klickbar:
ziehen und loslassen dockt am nächsten Punkt an (auch per Wurf), Hover zeigt × zum Abbrechen. Gerendert wird mit
tiny-skia in eine `UpdateLayeredWindow`-Fläche, pro Monitor-DPI scharf; „Animationen aus“ in Windows ersetzt Bewegung
durch Einblenden.

Diktat-Taste darf auch eine Maustaste sein (`mouse3` Mitte, `mouse4`/`mouse5` Seitentasten). Ein `WH_MOUSE_LL`-Hook
schluckt nur diese eine Taste, solange sie gebunden ist.

App-Symbol: `assets/tell.ico` (16 bis 256 px) aus `app/Resources/AppIcon-master-1024.png`, neu erzeugen mit
`cargo run --example build-ico`; ein Test prüft, dass die Datei dazu passt. `build.rs` bettet es als `1 ICON` ein.

## Updates

Velopack im Benutzerbereich gegen `https://usetell.app/updates/win-x64`. Velopack prüft keine Signatur, deshalb ist die
Quelle in Release-Fassungen fest: sie lehnen `TELL_UPDATE_URL` und `win-update --feed` ab. Beides gilt nur in Debug-Builds
und in Prüfbauten mit `--features test-update-feed` (Packaging-Prüfung und Zero-Admin-E2E bauen dafür eine eigene Fassung);
`--feed` nennt die Quelle dort für genau einen Aufruf. Die installierte Fassung sieht eine Minute nach dem Start und dann täglich nach, lädt im Hintergrund und spielt
das Paket beim nächsten Start ein. Ein laufendes Diktat wird nie durch einen Neustart unterbrochen. Die Portable-Fassung
geht nie von selbst ins Netz; dort sucht nur der Menüpunkt.

## Befehle

`tell.exe` ohne Argumente startet die Tray-App. Mit Argumenten antwortet dieselbe Datei als CLI gegen den
Windows-Datenordner: alle Befehle des Kerns (`status`, `config`, `postprocess`, `transcribe`, `recover` …, jeweils mit
`--json`) sowie

- `tell.exe win-selftest [--json]`: Schreibort, Rechte, Zwischenablage mit Umlauten samt Wiederherstellung, Ablege-Weg,
  Taste, Mikrofone, Modell, Paketstand. Sendet keine Tasten und öffnet kein Fenster. Liegt in der Zwischenablage gerade
  ein Bild oder formatierter Text, lässt der Test sie in Ruhe und meldet die Zwischenablage-Prüfungen als „nicht
  geprüft“; der Selbsttest ist dann nicht bestanden (Exit-Code 1), bis er mit reinem Text oder leerer Zwischenablage
  wiederholt wird.
- `tell.exe win-update`: sucht und lädt ein Update (wie der Menüpunkt).
- `tell.exe win-rpc-probe <Portdatei> [--load-model] [--max-seconds N]`: der echte RPC-Server der App (`Server::start`, echte
  Windows-Plattform und Erweiterungen) ohne Tray, Pille, Hotkey und Mikrofon, nur auf `127.0.0.1` (freier Port). Schreibt
  `{"url","pid","uiPath"}` in die private Portdatei. Nur die Probe schreibt den Sitzungspfad. Halte die Datei aus Logs und Artefakten heraus.
  Für die headless Live-Phase der E2E (Update-Suche, Screenshots, Leerlauf-Messung); kein Ersatz für die App.
- `tell.exe win-render-hud [Ordner]`: rendert alle Pillen-Zustände und die Tray-Symbole als `win-hud-states.png` und
  `win-hud-dpi.png` (headless, auch auf macOS/Linux per `cargo run --release --example render-hud <Ordner>`).

## Bauen und packen (Windows)

```powershell
$env:RUSTFLAGS = '-C target-feature=+crt-static'
cargo build --release --target x86_64-pc-windows-msvc --features sherpa
dotnet tool install -g vpk
./packaging/package.ps1 -Exe target\x86_64-pc-windows-msvc\release\tell.exe
```

Ergebnis in `dist\`: `Tell-win-x64-Setup.exe`, `Tell-win-x64-portable.zip`, `SHA256SUMS.txt`, `updates\` (Velopack-Feed)
und `winget\` (Manifest für `winget install LucaSchweigmann.Tell --scope user`). Das Setup und die portable ZIP
sind unsignierte Vorschauen. Der Microsoft Store signiert das MSIX. Bei allen drei Varianten lädt Tell das Sprachmodell
beim ersten Start, sofern es noch fehlt. Danach funktioniert das Diktieren offline.

Für ein separates Offline-Paket nutze `-BundleModel -ModelDir <Modellordner> -OutDir dist-offline`.
Nur diese Variante liefert das Modell mit.

## Prüfen

| Was | Wo | Befehl |
|---|---|---|
| Tests, Kreuzkompilieren, `tell.exe` unter Wine, Packaging, Velopack-Lebenszyklus, MSVC-Build mit echter Erkennung | Linux-Box (Boat), nie auf dem Mac | `bash crossplatform/windows/ci/linux-gate.sh --full` |
| Zero-Admin-E2E als frischer Standardbenutzer | Windows-Runner | `ci/windows-release.yml` (Entwurf, nur `workflow_dispatch`) |
| Dieselbe E2E auf einem echten PC ohne Adminrechte | Windows 10/11 | `./e2e/zero-admin-e2e.ps1 -SetupExe … -PortableZip … -AsCurrentUser` |

Mit `-ReleaseSetupExe dist\Tell-win-x64-Setup.exe` (der Workflow setzt es) kommt nach der Standardprüfung eine Live-Phase mit
dem echten Release-Setup, also ohne `test-update-feed`, hinzu. Sie läuft unter demselben Standardbenutzer und ohne Tasten,
Klicks oder Einfügen in echte Apps:

| Schritt | Beweis |
|---|---|
| `win-update` gegen `https://usetell.app/updates/win-x64` | Exit 0, `ok`, Zustand `up_to_date` oder `downloaded`: WinHTTP, Windows-Zertifikatsspeicher, Weiterleitungen und `releases.win.json` laufen auf echtem Windows |
| `win-rpc-probe` | Nur der private Sitzungspfad liefert die Oberfläche, `/api/*` ohne oder mit falschem Token 401, fremder Host-Kopf 403 |
| `POST /api/update/check` | antwortet unter 500 ms, `mic-level` und `status` antworten währenddessen sofort, `update/status` endet in `upToDate`, `downloaded` oder `notPackaged` (nie `error`) |
| Edge headless, 1200x820 | je Einstellungen und Verlauf in Dark und Light ein PNG; geprüft werden Größe, Streuung und dass Dark dunkler als Light ist |
| `tell webhook test` | echter Python-Empfänger auf `127.0.0.1` rechnet `X-Tell-Signature-256` (HMAC-SHA256) unabhängig nach: `VALID`; eine gesperrte Adresse (Cloud-Metadata) sendet nichts |
| `tell history --json` | Opt-in aus: `enabled:false`; ein echtes, mit Parakeet erkanntes Diktat (`recover --transcribe`) erscheint nach dem Einschalten |
| Leerlauf | CPU (% eines Kerns und der Maschine) und RAM (Working Set, privat) des `tell.exe` mit geladenem Modell über 10 s ohne Anfragen |

Alle Messwerte und Schrittergebnisse stehen in `e2e-live-report.json`, die Bilder in `win-e2e-screenshots\`; der Workflow
lädt beides im Artefakt `tell-win-x64-report` hoch (14 Tage), die Pakete nur mit `keep_packages` (3 Tage). Nach einem geladenen Update beginnt die Phase mit einer frischen Installation,
weil jeder weitere Start von `tell.exe` ein fertig geladenes Paket einspielen würde.

Die E2E mit `-AsCurrentUser` bricht sofort ab, wenn auf dem Konto schon ein Tell-Ordner unter `%LocalAppData%` liegt oder
Tell läuft. Sie beendet und deinstalliert nur, was sie selbst gestartet und installiert hat.

Der Workflow liegt als Entwurf unter `ci/`. Aktiv wird er erst, wenn Luca das Go gibt und die Datei nach
`.github/workflows/` kopiert wird.

## Checkliste für Luca am echten Windows 11

Skripte senden keine Tasten in echte Programme und hören kein Mikrofon ab. Das hier geht nur von Hand:

1. Portable-Zip auf einem PC ohne Adminrechte entpacken, `Tell.exe` starten: Tray-Symbol und Pille „Tell läuft“ erscheinen,
   keine UAC-Abfrage, SmartScreen-Hinweis einmal bestätigen (unsigniert).
2. In Editor, Edge, Word, Outlook, VS Code und Windows Terminal je ein kurzes Diktat mit „Größe, Maß, fünf Euro, Müller“:
   Umlaute und € stimmen, der erste Laut fehlt nicht, die Menüleiste geht beim Loslassen von AltGr nicht auf.
3. Ein Diktat über 400 Zeichen, vorher im Editor ein Wort kopiert: Text kommt per Strg+V, das Wort liegt danach wieder
   in der Zwischenablage. Dasselbe mit einem Absatz aus Word oder einem Bild in der Zwischenablage: der Text wird
   getippt, Absatz bzw. Bild lassen sich danach unverändert einfügen.
4. Diktieren, während der Erkennung in ein anderes Fenster klicken: nichts wird getippt, Hinweis erscheint, Strg+V liefert
   den Text. In einer E-Mail „test@“ mit AltGr+Q tippen und die Tasten eine halbe Sekunde halten: es entsteht kein Diktat.
5. Diktat im normalen Fenster beginnen, in eine „Als Administrator“-Konsole wechseln, loslassen: Hinweis mit
   Administratorrechten, Text in der Zwischenablage. Erwartet und nicht zu ändern: solange ein Admin-Fenster vorn ist,
   meldet Windows Tell keine Tastendrücke, die Diktat-Taste startet dort also nichts.
6. Bluetooth-Headset verbinden: Tell nimmt weiter das eingebaute oder USB-Mikrofon.
7. 20 Minuten am Stück diktieren; währenddessen Tell im Task-Manager beenden und neu starten: die Aufnahme taucht als
   offenes Diktat auf und lässt sich nachholen.
8. `Setup.exe` als Standardbenutzer: installiert ohne UAC, Startmenü-Eintrag da, Deinstallation über „Apps“ geht ohne
   Adminrechte. Explorer, Startmenü, Taskleiste und Alt+Tab zeigen das Tell-Symbol, nicht das Windows-Standardsymbol.
9. Diktat-Taste auf `mouse4` stellen: Seitentaste halten diktiert, der Browser geht dabei nicht zurück. Taste zurück auf
   die Tastatur stellen: die Seitentaste wirkt wieder normal.
10. Pille bei 100 % und 150 % Skalierung und auf zwei Monitoren: scharf, nimmt nie den Fokus, ziehen und werfen dockt an
    einer Ecke bzw. Mitte an, × bei Hover bricht ab. Taskleiste hell/dunkel umstellen: Tray-Symbol wechselt die Farbe.

## Cohere Transcribe 2.0 Nano (optional)

Ein Build mit `--features sherpa,cohere-onnx` kann statt Parakeet **Cohere Transcribe 2.0 Nano** rechnen
(`tell.exe config set asr-engine cohere-nano`, danach Tell neu starten). Dafür braucht es `onnxruntime.dll` (x64, offizielles
Release von `microsoft/onnxruntime`) neben `tell.exe` oder in `<Datenordner>\runtime\` und das entpackte Modell in
`<Datenordner>\models\cohere-transcribe-2.0-nano-onnx\` (Einrichtung: `../README.md`). Fehlt etwas, erkennt Tell weiter mit
Parakeet; `tell.exe win-selftest` und `tell.exe doctor` nennen den Grund. Die ausgelieferten Pakete enthalten Cohere
**noch nicht**, und unter echtem Windows ist es noch nicht gelaufen (nur Kompilier-Prüfung `x86_64-pc-windows-gnu`).

**Lizenz:** Cohere Transcribe 2.0 Nano © Cohere Labs, Apache 2.0; ONNX-Konvertierung von `whisperian` und `Masterx`
(Apache 2.0). Wer das Modell mitliefert, legt `LICENSE` und `NOTICE.md` aus dem Bundle bei.

## Bekannte Grenzen

- Die Deinstallation lässt `%LocalAppData%\TellData` (Verlauf, Glossar, Modell) stehen; wer alles entfernen will, löscht
  den Ordner von Hand.
- Die Diktat-Taste und andere Einstellungen werden beim Start gelesen; nach `tell.exe config set …` Tell neu starten.
  Mikrofon-Einstellungen gelten ab dem nächsten Diktat.
- App-Shot (`trigger.appshot`) ist unter Windows noch ohne Wirkung.
- Vorpuffer, Vorab-Erkennung, Erkennungs-Tor, Zeitgrenze je Stück und der Neustart nach einer hängenden Erkennung sind unter
  Linux (Unit- und Flow-Tests, Kreuzkompilieren, Wine) geprüft, nicht auf echter Windows-Hardware mit Mikrofon.
- Hängt eine Erkennung, bleibt ihr Thread samt Modell im Speicher, bis Tell neu startet. Tell startet deshalb von selbst
  neu, sobald keine Aufnahme läuft; die betroffene Aufnahme liegt in Quarantäne und kommt nur über „Offene Diktate
  nachholen“ wieder dran (zuletzt).
- Nur x64. ARM64 (Snapdragon X) braucht einen eigenen Build und eigene Messungen.
