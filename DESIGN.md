# Tell Design System (`DESIGN.md`)

Verbindliche Design-Grundlage für die native macOS-App **Tell** (früher SuperWispr; SwiftUI + AppKit, macOS 14+).

## 1. Leitprinzip: Quiet Precision

Eine Diktat-App ist dann gut, wenn sie **99 % der Zeit unsichtbar** ist, beim Sprechen **im Augenwinkel sofort Sicherheit gibt** und alles Drumherum in einem **ruhigen, nativen Mac-Fenster** liegt — ohne Entwickler-Schalter, ohne manuelle Wörterbuch-Pflicht und ohne störende Popover.

- **Jedes Wort verdient seinen Platz:** keine Eyebrows, keine dekorativen Trennstriche, keine Technik-Begriffe auf der Hauptfläche (kein „Daemon“, kein „Vorpuffer-Tuning“, kein `default`-Badge).
- **Effortless:** Lernen, Kontext und Mikrofon-Warmhalten laufen automatisch im Hintergrund.
- **Native macOS zuerst:** System-Materialien, adaptive Light/Dark-Farben, native Sidebar, echtes `NSMenu` in der Menüleiste.

## 2. Marken- & Farbrollen

| Rolle | Wert | Einsatz |
|---|---|---|
| **Fensterflächen** | Grund `DS.canvas` (hell `#F3F3F5`, dunkel `#1D1D1F`) · Karte `DS.card` (hell Weiß + Mikroschatten `black 3,5 %` r 2,5 y 1, dunkel `white 4,5 %` + Specular-Kante `white 11 % → 5 %`) · Haarlinie `DS.hairline` (1 px) · Sidebar-Vibrancy (`NSVisualEffectView .sidebar`) | Hauptfenster & Onboarding, hell & dunkel |
| **Primär-Knopf** (`TellPrimaryButtonStyle`) | Hell Obsidian-Tinte `#2B2E36 → #0B0C10` mit weißer Schrift, dunkel Platin `#FAFAFA → #D6D9E0` mit Obsidian-Schrift, Specular-Kante oben | Genau 1 je Ansicht; zeichnet auch offscreen in echter Farbe |
| **Schalter** (`TellSwitch`) | Akzentfarbe des Systems (an) / `DS.switchOff` (aus), selbst gezeichnet | Nie grau im inaktiven Fenster/Render |
| **Floating Pill (3.3 „Sculpted Obsidian“)** | Vertikales Obsidian-Glas `#1B1D24` → `#0B0C10` @ 90 % über `.hudWindow`-Material · Top-lit Specular-Rand `LinearGradient white 24 % → 7 %`, `0,75 pt` · äußere Haarlinie `black @ 50 %`, `0,5 pt` · Kontaktschatten `black @ 30 %` (r 1, y 0,5) + Umgebungsschatten `black @ 30 %` (r 14, y 5) | Immer dunkel, gestochen scharfe Kante auf reinem Weiß und auf Schwarz |
| **Platin-Balken** | `#FFFFFF` → `#D4D8E1` (vertikal), Deckkraft `55 % + 42 % × Pegel` | Waveform; ab 55 % Pegel mischt sich Vermilion ein und glüht leicht (r 2,5) |
| **Signal Vermilion** | `#FF5232` (Highlight `#FF7448`) | Ausschließlich aktives Aufnehmen (Apfel im Zustand „hört“, Waveform-Spitzen, Kernglühen hinter den mittleren Balken bis 30 % je nach Stimmstärke, Menüleisten-Icon beim Sprechen, App-Icon-Kern) |
| **Rewrite Indigo** | `#8474FF` | Ausschließlich aktiver Umschreib-Modus (Text markiert) · als Fläche `@ 20 %` nur im T3-Ziel-Chip (`DS.t3Indigo`, `DS.t3ChipOpacity`) |
| **Erfolg** | System Green (`#30D158`) | Nur noch im Fenster für echte Statusmeldungen, nie in der Pille. In der Pille bestätigt der Apfel-Treffer allein (T1), im Fenster ein schlichtes Häkchen in `.secondary`. |
| **Warnung** | System Orange (`#FF9F0A`) | Nur echte Handlungsbedarfe (fehlende Berechtigung, Rückfall-Mikrofon) |

## 3. Marke, App-Icon & Menüleisten-Symbol

- **Name & Slogan:** **Tell** („Tell your Mac.“), Wortmarke `tell` + roter Punkt. Marke (Variante A „Vermilion & Obsidian“, eine Geometrie in `TellMark`): ganzer, symmetrischer Apfel ohne Biss mit nach rechts gebogenem Stiel, durchbohrt von einem Pfeil im 45°-Schuss (↗) mit kompakter zweiflügeliger Finne, kräftigem Schaft und spitzer Dreiecksspitze (Wilhelm Tell). App-Icon und Kachel (`TellAppTile`, Onboarding und Sidebar): Obsidian-Apfel auf Signal-Vermilion mit Elfenbein-Pfeil. Zustandssignet in Pille und Menüleiste: der Apfel wird beim aktiven Hören Signal-Vermilion, der Pfeil mit Finne bleibt im 45°-Schuss. Nie Apples Logo oder einen angebissenen Apfel verwenden.
- **App-Icon (LUCA-GO-Sieger Variante A „Vermilion & Obsidian“, Full-Bleed):** Obsidian-Apfel mit Elfenbein-Pfeil auf randlosem Signal-Vermilion, ohne eigenen Squircle (macOS 26 maskiert selbst, kein grauer Rahmen). Master `app/Resources/AppIcon-master-1024.png` → `app/scripts/build-icon.sh` → `AppIcon.icon` + `Assets.car` (`CFBundleIconName`) + `AppIcon.icns` (Rückfall `CFBundleIconFile`).
- **Menüleisten-Symbol (`18×18 pt`, `TellMark`):** Apfel mit diagonalem Pfeil, Pfeil um den Apfel 1,3 pt freigestellt; Ruhe: monochromes Template; Aufnahme: Apfel Signal-Vermilion, Pfeil in Label-Farbe.
- **DMG:** Volume-Icon `.VolumeIcon.icns` (= `AppIcon.icns`) mit Custom-Icon-Flag, `app/scripts/package-dmg.sh`.
- **Treffer-Animation (`TellHit`):** Im Zustand „Eingefügt“ fliegt der Pfeil in ~0,26 s in den Apfel, der Apfel federt ~0,4 s nach. Bei „Bewegung reduzieren“ nur der Endzustand.

## 4. Typografie & Abstände

- **Schrift:** Native SF Pro (`NSFont.systemFont` / SwiftUI `.system`), Ziffern immer `.monospacedDigit()` (Timer, Latenz).
- **Hierarchie im Hauptfenster:**
  - Seitenkopf im Inhalt (keine Toolbar, Titelleiste transparent): `20 pt .semibold`, Tracking −0,2, optional 1 Zeile `12,5 pt` sekundär
  - Abschnitt: `12 pt .semibold` sekundär über einer `TellCard` (kein Versal-Eyebrow); Zeile `13 pt`, Unterzeile `11,5 pt` sekundär
  - Diktat-Text im Verlauf: `.body` (13–14 pt, großzügiger Zeilenabstand, direkt selektierbar)
  - Metadaten (Zeit, App): `.caption`, `.secondary`
- **Floating Pill:**
  - Höhe fix `38 pt`, Kapselform, horizontales Padding `14 pt`, Content-Abstand `10 pt`, 18 Balken à `2,5 pt` (Abstand `2 pt`, max. `20 pt`).
  - Timer & Status: `12 pt .medium`, `.monospacedDigit()`, Timer wechselt per `.contentTransition(.numericText())`.
  - **Waveform-Pegel perzeptiv (dB):** `rms → 20·log10 → (dB + 46) / 36 → ^0,82`. −46 dB (Raumrauschen) bleibt bei 0, zurückgelehnt am Mikro (−34 … −24 dB) gibt 40–67 %, nah (−10 dB) 100 %. Glättung: schneller Anstieg (0,55), ruhiges Abklingen (0,18), höchstens 30 Bilder/s.
  - **Varianten (Review-Board 3.3, `--render-variants`):** A *Sculpted Obsidian* (eingebaut, 38 pt, 18 Balken) · B *Ultra-Compact* (32 pt, 12 enge Balken, kein Glühen) · C *Ambient Glow* (40 pt, zusätzlich Vermilion-Unterlicht unter der Kapsel). Umschalten über `PillStyle`.

## 5. Bewegung & Physik (UI-Taste-Kanon)

- **Springs (SwiftUI-Konstanten in `DesignTokens.swift`):**
  - `Motion.pillIn`: `.spring(response: 0.24, dampingFraction: 0.86)` — Pille taucht auf: knackig, setzt sich sauber.
  - `Motion.pillOut`: `.easeOut(duration: 0.16)` — Pille verschwindet entschieden und sauber.
  - `Motion.pillMorph`: `.spring(response: 0.24, dampingFraction: 0.90)` — Zustandswechsel (Aufnahme → `Wandle um …` → `Eingefügt`): Breite morpht, Inhalt blendet über.
  - `Motion.snappy`: `.spring(response: 0.22, dampingFraction: 0.92)` — Klicks in den Einstellungen (Anker, `Erweitert`).
  - `Motion.gentle`: `.spring(response: 0.25, dampingFraction: 0.95)` — ruhige Übergänge im Fenster.
  - Regel: UI-Zustandswechsel unter 300 ms, nie von `scale(0)`. Ausnahmen sind nur Deko: Pulsieren, Atmen, Spinner und die Treffer-Animation.
- **Dynamic-Island-Auftauchen aus der Ankerkante:** verborgen = `offset(y: ±8)` (oben angedockt nach oben, unten nach unten), `scaleEffect(0.95, anchor: Ankerkante)`, `blur(2.5)`, `opacity(0)`; sichtbar = alles neutral. `pill-popin-motion.mp4` zeigt noch die Werte vor 3.9.0.
- **Andocken nach Ziehen:** Gleiten in `0,18–0,28 s` (wächst mit dem Weg), Kurve `(0.2, 0.9, 0.25, 1)` bremst weich ohne Überschwingen.
- **Wurf (Flick):** Geschwindigkeit der letzten 80 ms vor dem Loslassen wird `0,08 s` nach vorn projiziert, bevor der nächste Anker gewählt wird (gedeckelt auf 4000 pt/s; ruht die Maus > 60 ms, kein Wurf).
- **Reduced Motion:** `accessibilityDisplayShouldReduceMotion` → nur kurzes Cross-Fade (`easeOut 0,12 s`), kein Versatz, keine Skalierung, keine Unschärfe, Andocken sofort.
- **Unterbrechbar:** Jeder Zustand (z. B. neues Diktat während Bestätigung, Loslassen während Drag) geht direkt vom aktuellen Zustand weiter.

## 6. Die drei Oberflächen

### A. Menüleiste (`NSMenu`, kein `NSPopover`)
- Schließt immer sofort bei Klick außerhalb, springt nie an den oberen Rand.
- Optional komplett ausblendbar in den Einstellungen (Standard: sichtbar).
- Klick während Aufnahme stoppt & verarbeitet das Diktat (verwirft nie).
- Inhalt (kompakt): Statuszeile (deaktiviert), Mikrofon-Untermenü, Letztes Diktat einfügen (`⌃⌥V`), Aufnahmen retten (letzte 5), *Trennlinie*, Tell öffnen …, Einstellungen … (`⌘,`), Beenden (`⌘Q`).

### B. Floating Pill (HUD)
- **Standard-Position:** **Oben mittig** (`topCenter`, 14 pt unter Menüleiste auf dem aktiven Bildschirm).
- **Mehrere Bildschirme:** Die Pille merkt sich Anker **und** Bildschirm (`hudScreenName` = `NSScreen.localizedName`, z. B. `PHL34E1C5600`). Ziehen auf einen anderen Bildschirm setzt ihn; in den Einstellungen wählbar (`Immer aktiver Bildschirm` = `""` folgt der Maus). Ist der gemerkte Bildschirm abgesteckt, erscheint die Pille auf dem Bildschirm mit der Maus, die Wahl bleibt gespeichert.
- **Drag & Magnetic Snap (6 Ankerpunkte):** `topLeft`, `topCenter`, `topRight`, `bottomLeft`, `bottomCenter`, `bottomRight` (jeweils 16 pt Abstand vom `visibleFrame`-Rand).
  - Greifbar während Aufnahme, Verarbeitung oder Vorschau (`NSPanel` bleibt `.nonactivatingPanel`, `canBecomeKey = false` → stiehlt niemals Fokus!).
  - Während des Ziehens erscheint ein dezenter, halbtransparenter Zielrahmen am nächstgelegenen Snap-Punkt; beim Loslassen (mit Wurf-Projektion) gleitet die Pille dorthin und speichert Anker (`hudAnchor`) und Bildschirm (`hudScreenName`).
- **Zustände:**
  - *Ruhend:* unsichtbar.
  - *Aufnahme (D-008, nie ein roter Punkt):* Tell-Signet links (bei Daueraufnahme mit Schloss). Es ruht als gedämpfter Platin-Apfel ohne Pfeil, bis der erste echte PCM-Block ankommt; dann schießt der Pfeil einmal durch den Vermilion-Apfel. + Waveform (flache Linie, solange kein Audio da ist) + Timer erst ab 5 s + bei Markierung Label `Umschreiben` (Indigo) + bei Hover dezentes `×` zum Abbrechen.
  - *Stille Audio-Fehler (Audio-Wahrheit, `AudioWatchdog`):* 2 s ohne Frames → `Kein Signal vom Mikrofon`, 1,2 s nur digitale Stille (≤ −80 dBFS) → `Mikrofon stumm`. `mic.slash.fill` + Zeile in Warnorange ersetzt die Waveform, das Signet ruht, die Aufnahme läuft weiter. Prüftakt 250 ms auf dem Main-Actor (sichtbar < 2,5 s), Erholung nach 0,5 s echtem Signal, Ansage für Bildschirmleser genau einmal. Raumrauschen (−46 dB) warnt nie.
  - *Apfel ist der Zustand (T1, `TellStateMark`):* kalt (Umriss, Fehler/kein Signal) · bereit (Elfenbein `DS.markIvory`) · hört (Vermilion, atmet `1 + 0,06 × Pegel`) · wandelt um (Glanzkante läuft über den Apfel) · Treffer (Pfeil fliegt ein, `TellHit`). 0 rote Punkte, 0 grüne Häkchen, 0 Spinner.
  - *Verarbeitung:* erst nach 250 ms sichtbar (`PillPhaseGate`); schnellere Diktate springen direkt auf den Treffer. Das Wort `Wandle um …` folgt erst nach 1 s (oder `Schreibe um …`; ab 30 s mit Dauer).
  - *Fertig / Gesendet:* Apfel-Treffer + `Eingefügt` (oder Return-Pfeil + `Gesendet`), dann ausblenden.
  - *Gelernt:* `Gelernt: X → Y` + `Rückgängig` (5 s, pausiert bei Hover).
  - *Entschieden (Kontext-Chamäleon, Snippets):* Treffer-Animation + eine Zeile + Kapsel-Knopf. Snippet ersetzt: `Snippet: Kalender-Link` + `Wörtlich` (5 s). Form geändert: `Als Chat-Zeile`, `Einzeilig, ohne Punkt`, `Als Mail gesetzt`, `Als Notiz gesetzt`, `Roh fürs Terminal` + `Original` (3 s). Nur wenn sich der Text wirklich geändert hat, sonst `Eingefügt`. Keine Modus-Badge während der Aufnahme (Cut-Liste gilt weiter).
  - *Diktat gesichert:* `tray.and.arrow.down.fill` + `Diktat gesichert` + `Einfügen` (8 s, pausiert bei Hover). Passwortfeld, App nach dem Loslassen gewechselt oder ⌘V kam nachweislich nicht an: Text liegt im Rettungs-Puffer (nie ungefragt in der Zwischenablage), `Einfügen` oder `⌃⌥V` setzt ihn genau einmal ins jetzt fokussierte Feld.
  - *Snippet per Stimme:* Apfel-Treffer + `Snippet gespeichert: X` + `Rückgängig` (5 s).
  - *App-Shot (T13):* höchstens 2 Textelemente, keine Emojis. Modus als gezeichnete Glyphe (`pencil.tip` Zeichnen, `cursorarrow` Bedienen) + `1 Bild`/`n Bilder`; fertig: `App-Shot kopiert` + Keycap `⌘V`, mit D-011 `In T3 Code` + kleine Kamera. Legende mit Keycaps, durch Komma getrennt.
  - *Hinweis / Schutz:* klares deutsches 1-Zeilen-Feedback (z. B. Passwortfeld, App gewechselt, Nichts erkannt).
  - *Direkt an T3 (3.4, gleiche 32-pt-Kapsel):* Punkt/`×`-Slot · Ziel-Chip `→ ORCHESTRATOR` (Indigo 20 %, weiß `11 pt .semibold`, Klick = Tab) · 12-Balken-Waveform · Timer ab 5 s · Kamera rechts (`camera` weiß 40 % = aus, `camera.fill` Vermilion = angehängt, orange mit Punkt = Freigabe fehlt; Klick = S). Fehlt die Bildschirmaufnahme-Freigabe, ersetzt 2,2 s lang `Bildschirmaufnahme fehlt – ohne Bild` (orange) die Waveform. *Sendet:* Apfel „wandelt um“ + `An ORCHESTRATOR …`. *Gesendet:* Apfel-Treffer + `→ ORCHESTRATOR` (+ kleine Kamera bei Bild), `0,9 s`. *Fehler:* `T3 nicht erreichbar – Text in Zwischenablage`. Render: `--render-t3-hud`.
- **Kein Ton:** Start & Stopp sind lautlos; die Pille ist das einzige Feedback.

### C. Hauptfenster (`NSWindow`, 820 × 600 pt, Minimum 720 × 520 pt) — State-of-the-Art macOS Craft
Struktur nach Things 3, Linear und Raycast (Einstellungen wie Apple im eigenen Fenster): drei ruhige Bereiche, rahmenlose Zeilen, jede Ansicht in **~1 Viewport**.

- **Anti-Slop-Gesetz (hart durch `Tell40SelfTest` geprüft!):**
  - **NULL Status-Punkte (`●`, `Circle().fill` neben Statustext):** Zustand ist ausschließlich präziser Text, Position oder (nur wo nötig) ein ruhiges monochromes SF Symbol. Kein einziger farbiger Punkt vor „Bereit“, „Verfügbar“ oder „Nicht geladen“!
  - **NULL generische AI-Sparkle-Kacheln (`sparkles` in buntem Quadrat):** Marke ist das Tell-Apfel-Pfeil-Signet oder schlichte monochrome SF Symbols.
  - **Less is more:** Pro Zeile Titel + höchstens 1 ultra-kurze Unterzeile (≤ 10 Wörter) — keine Prosa-Wände, keine technischen Erklär-Absätze, keine dekorativen Trennstriche.
  - **Vollflächige Trefferflächen:** Jede klickbare Zeile/Kopfzeile nutzt `.frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)` + `.contentShape(Rectangle())`.
  - **Max. 1 Primary-CTA je Ansicht**; echte Light- & Dark-Mode-Elevation über native macOS-Materialien + feine 1-px-Haarlinien (`Color.primary.opacity(0.08)`).

- **Navigation (Tell 5.0, D-009):** `⌘1` bis `⌘3` springen zu Verlauf, Meetings, Wörter. `⌘K` (Ablage › Suchen) öffnet die Suche, `⌘,` das Einstellungsfenster auf dem zuletzt offenen Reiter (anfangs *Allgemein*). Alte Ziele leiten um: `.dictionary`/`.learned` → Wörter, `.general`/`.privacy`/`.settings` → Einstellungsfenster (`MainRoute`, Pfade wie `tell://einstellungen/datenschutz`).
- **Sidebar (genau 3 Einträge, für immer; ein vierter muss einen ersetzen):** Tell-Wortmarke, darunter das ruhige Feld `Suchen ⌘K` (sieht aus wie ein Suchfeld, öffnet die Suche), dann **Verlauf** (`clock`), **Meetings** (`person.2`), **Wörter** (`character.book.closed`), unten angeheftet `Einstellungen ⌘,` (`gearshape`). Keine Gruppen, keine Einstellungs-Unterpunkte.
- **Seitenkopf:** Titel `20 pt .semibold`, rechts höchstens ein Segment und ein `…`-Menü (natives `NSMenu`, VoiceOver „Weitere Aktionen“). Keine unbeschrifteten Symbole im Kopf, kein zweites Suchfeld.
- **Verlauf (dichte Liste, Vorbild Raycast Clipboard History):** keine Karte je Eintrag. Tageskopf `12 pt .semibold` sekundär (`Heute`, `Gestern`, Wochentag und Datum). Zeile: echtes 16-pt-App-Icon der Ziel-App (Bundle-ID, gecacht; ohne App das Symbol `app` tertiär), Text `13 pt` höchstens 2 Zeilen (Klick zeigt alles, selektierbar), rechts die Uhrzeit `11,5 pt monospacedDigit` sekundär. Keine Latenz, kein App-Name, keine `·`-Kette in der Zeile (App-Name im Tooltip). Hover: Kopieren und Korrigieren ersetzen die Uhrzeit. Mindestens 10 Einträge je 600-pt-Fenster. `…`: Letztes Diktat einfügen, gesicherte Aufnahmen erneut umwandeln. Banner nur bei fehlenden Rechten oder Rückfall-Mikrofon.
- **Verdiente Einladung (D-013):** ab 7 Tagen seit dem ersten Start oder ab 100 Diktaten genau einmal eine `TellCard` unten im Verlauf, unter der Liste angeheftet: Zeile 1 primär `Tell hat dir diese Woche rund N Minuten Tippen gespart.` (N = Wörter der letzten 7 Tage / 56, sonst `bisher` über alle; unter 5 min keine Karte), Zeile 2 sekundär der Generation-AI-Satz, rechts leise `Nein danke` und Zweit-Knopf `Zeigen`. Beide Knöpfe beantworten für immer. Nie im Onboarding, nie als Banner, nie in der Pille; Berechnung 100 % lokal (`EarnedInvitation`, Render `--render-earned-invite`).
- **Wörter:** Segment `Wörterbuch | Snippets` im Kopf, darunter ein eingelassenes Eingabefeld (Return fügt hinzu). Wörterbuch ist **eine** Liste: Begriff primär, darunter `gehört als: graph ql`, wenn es Korrekturen gibt; ein Korrektur-Ziel erscheint genau einmal (0 Chips, 0 Dopplungen, Groß/Klein egal). Snippets: Auslöser primär, Text sekundär einzeilig. Löschen beim Überfahren (und Kontextmenü). `…`: Importieren, Exportieren, Schalter `Eigene Wörter genauer erkennen` (lädt das Zusatzmodell von selbst). Auf der Fläche nie `Neural Engine`, `Vokabel-Boosting`, `Vokabel-Modell`, Dateinamen.
- **Suche `⌘K` (Raycast-Muster, D-006):** schwebende Trefferliste, 560 pt breit, über dem ganzen Fenster mit Schleier (`DS.scrim`), erscheint ohne Animation. Ein Feld (`Verlauf, Meetings und Wörter durchsuchen`), darunter Gruppen `Verlauf`, `Meetings`, `Wörter` (je höchstens 5, je Meeting höchstens 2). Zeile: Icon, wörtlicher Ausschnitt mit fettem Suchwort, rechts Ort und Zeit. ↑↓ wählt, Return springt (Verlauf: Eintrag hervorgehoben; Meeting: öffnet an der Stelle; Wort: Wörter-Seite mit Eintrag), Esc oder Klick daneben schließt. Kein Chatfeld, keine generierten Antworten, kein „Frag Tell“. Leer: nur das Feld. Erste Treffer < 150 ms bei 1.000 Diktaten.
- **Einstellungsfenster (`⌘,`, eigenes `NSWindow` 700 × 620, min 620 × 460):** Toolbar-Reiter im Apple-Stil (`.preference`, Symbol über Titel), Fenstertitel = Reiter, Inhalt ohne eigenen Seitenkopf. Schließen versteckt nur, der Fokus geht an die vorige App zurück, wenn kein Tell-Fenster mehr sichtbar ist. Jede Einstellung höchstens 2 Schritte ab `⌘,`.
  1. **Allgemein** (`gearshape`) — Auslöser (Diktieren, Verhalten, Zweitauslöser, Senden, Shift/Enter), Mikrofon (Eingang + Pegeltest), Start (Anmelden, Menüleiste).
  2. **App-Shots & Pille** (`camera.viewfinder`) — App-Shot-Taste, Live-Stift, Tiefenkontext, Aufnahme-Pille (Bildschirm + interaktiver 6-Zonen-Anker + Vorschau).
  3. **Sprache & KI** (`waveform`) — Lokale Spracherkennung (Dienst-Zeile nur mit Daemon), Text-Politur (`Automatisch` / `Nur schnell` / `Apple Intelligence` / `Dienst`), Apple-Intelligence-Status als reiner Text, *Verstehen* (Seitenkontext, Still lernen).
  4. **Datenschutz** (`lock.shield`) — Privatsphäre (Inkognito, Direkt einfügen, Zwischenablage), direkt darunter genau eine Zeile **`Agent & API`** (Zustand als Text, rechts Menü `Verbinden` mit Claude Code, Codex, Hermes, Cursor, Antigravity; 0 Token, 0 Ports, 0 Pfade), darunter genau eine Schalter-Zeile **`Tell CLI (Terminal & KI-Agents)`** (`~/.local/bin/tell` → `Contents/Helpers/tell`, aus = nur der eigene Verweis geht, fremde Einträge bleiben, D-014, `docs/cli.md`), Ausgeschlossene Apps (Chips + App wählen), Berechtigungen, Updates, kompakte Lizenz-/Offline-Zeile.
- **Einstellungs-Sheets (`TellSheet`):** Titel `15 pt .semibold` + höchstens 1 Unterzeile, rechts `Fertig` (Esc). Breite 460 pt (Geräte-Sync 480 pt), Inhalt misst sich selbst (`CappedScrollView`): wächst bis 500 pt, darüber scrollt er. Knöpfe behalten ihre volle Breite (`fixedSize`), Eingabefelder stehen in einer eigenen vollen Zeile. Nie Zeilen übereinander, nie `Verber…`.
- **Geräte-Sync-Sheet (Vorbild WhatsApp Web, AirPods):** aus = Geräte-Symbol, ein Satz, Primär `Geräte-Sync aktivieren` (erzeugt den Schlüssel, WLAN an), darunter eingeklappt `Bereits eingerichtet? Mit bestehendem Gerät koppeln` (Feld + `Koppeln`). An = Karte `Geräte-Sync aktiv` + `Jetzt abgleichen`, darunter `Weiteres Gerät koppeln` mit QR-Code des Kopplungs-Links (CoreImage, schwarz auf Weiß auch im Dunkelmodus, ohne Glättung, Selftest liest ihn zurück) und `Link kopieren` (2 s `Kopiert`). Wiederherstellungs-Wörter (3×4-Gitter), Relay, `Direkt im WLAN`, `Schlüssel wechseln …` und `Trennen …` (je mit Rückfrage) liegen eingeklappt unter `Erweitert`. Render: `--render-settings <ordner>` (`11-` bis `18-`).

### E. Meetings (Tell Meetings, eigenes Granola)

Vorbild Granola: Notizen sind Lucas Text, das Transkript läuft daneben, nach dem Stoppen ergänzt Tell nur mit Belegen. Engine und Regeln: `docs/tell-meetings.md`.

- **Übersicht:** Seitenkopf `Meetings` + genau ein Primär-Knopf `Neues Meeting` (`⌘N`). Darunter bei erkanntem Call die Karte `Call in Zoom` (Unterzeile `Mitschreiben startet erst mit deinem Klick.`, Zweit-Knopf `Notizen starten`, `×`), dann `Letzte Meetings` als Zeilen (Titel, Datum und Profil, Dauer rechts in `tabular-nums`). Leer: `person.2` + `Noch keine Meetings`.
- **Offenes Meeting, Kopfleiste (auf `DS.canvas`):** Zurück-Chevron (nicht während der Aufnahme), frei editierbarer Titel in `20 pt .semibold` (Platzhalter `Ohne Titel`), rechts der eine Primär-Knopf: `Starten`, `Stoppen`, nach dem Ende `Exportieren`. Zweite Zeile: Profil-Menü (`Privat`, `POINT (100 % lokal)`, `Kunde (100 % lokal)`, während der Aufnahme nur strenger wählbar), Modus-Menü (`Nur Text (RAM)` Standard, `Mit Audio (Einwilligung)` fragt `Haben alle zugestimmt?` mit Kanal), `Hinweis kopieren` (§ 201 StGB, während der Aufnahme nur Symbol), Aufnahme-Uhr mit `mm:ss` in `tabular-nums` und `Gesichert bis mm:ss` (hängt die Erkennung hinterher: `Text hängt N s zurück`), rechts `sidebar.right` für das Transkript.
- **Aufnahme-Zeichen:** kein roter Punkt. Das Tell-Signet (`TellLogo`, 15 pt) steht ruhig bei 45 % Deckkraft und wird erst lebendig (volle Deckkraft, langsames Atmen, bei Reduce Motion still), sobald der erste echte PCM-Block mit hörbarem Signal ankommt.
- **Tastatur:** nur `⌘N` (Neues Meeting) und die System-Standards (`⌘Z`). Keine Mehrfach-Kürzel; Starten, Stoppen, Transkript und Export sind Klick-Knöpfe.
- **Notizfeld (auf `DS.card`, wie Papier):** natives `NSTextView`, 14 pt, Zeilenhöhe 1,18, jede Zeile eine Notiz. Links eine 58-pt-Spalte mit der Meeting-Zeit, zu der die Zeile begonnen wurde (`11 pt monospacedDigit`, tertiär, auf der Grundlinie der ersten Zeile). Der Anker entsteht beim ersten Zeichen, spätere Korrekturen verschieben ihn nie.
- **Transkript rechts (248 pt, `DS.canvas`, ein- und ausklappbar):** Absätze je Sprecher (`Du`, `Gegenüber`, `Raum` in `11,5 pt .semibold` sekundär + Zeit tertiär), Text `12,5 pt`. Vermutetes Echo wird nicht gezeigt. Folgt live nach unten; ein angeklickter Beleg wird mittig gezeigt und mit `DS.sidebarSelection` hinterlegt.
- **Nach dem Stoppen:** Reiter `Meine Notizen` und `Ergänzt` (feste Breite für fett und normal) + `10 min, POINT`. `Ergänzt` zeigt Lucas Zeilen wörtlich (`14 pt .medium`, primär, mit Zeitmarke), darunter ergänzte Aussagen grau (`13 pt`, sekundär, Beschlüsse mit `Beschluss` davor) und je ein Beleg-Chip (`quote.opening` + `00:20 Gegenüber`). Klick auf den Chip springt im Transkript zur Stelle. Danach `To-dos` (`square`, Herkunft rechts), `Nicht notiert` (Stichworte + wörtlicher Auszug), ganz unten leise `n Aussagen ohne sicheren Beleg weggelassen`.
- **Spur-Watchdog:** eine Zeile unter der Kopfleiste, nur bei echtem Zustand (spätestens nach 2 s ohne Frames oder nur Stille unter −80 dBFS). Mikrofon ohne Daten oder nur Stille: klarer Hinweistext, orange getönt mit `mic.slash` und `Mikrofon wählen`. Systemton still: neutral (`DS.inset`) mit `speaker.slash` und `Tonausgabe prüfen`, weil eine Gesprächspause normal ist. Verschwindet nach 0,5 s Signal.
- **Call-Hinweis außerhalb des Fensters:** Obsidian-Kapsel wie die Pille (38 pt, `DS.pillGlass`, Specular-Rand), oben rechts 16 pt vom Rand, `.floating`, stiehlt nie den Fokus. Inhalt: Tell-Signet 16 pt, `Call in Zoom`, Platin-Knopf `Notizen starten`, `×`. Startet nur nach Klick und dann immer `Nur Text`.

### D. Onboarding in 4 Schritten (`OnboardingView.swift`, Logik `Onboarding.swift`, 560 × 560 pt)
Vorbild Raycast, CleanShot X, Screen Studio, Linear: jeder Schritt eine Handlung, Time-to-First-Magic unter 60 s. Titelleiste transparent, oben mittig vier schmale Segmente (kein Zähler, keine Punkte), Schrittwechsel als ruhiger Versatz (22 pt) + Überblenden mit `Motion.gentle` (Reduced Motion: nur Überblenden). Alle Sätze stehen in `OnboardingCopy` (Selftest: 0 Gedankenstriche, höchstens 16 Wörter und 2 Sätze je Zeile).
- **Fuß (immer):** links die Bereitschaft des Sprachmodells, rechts `Zurück` (ab Schritt 2) und genau 1 Primär-Knopf. Das Modell startet beim Öffnen still im Hintergrund (`onWarmModel`); die erste Vorbereitung für die Neural Engine dauert auf einem frischen M1 Pro ~38 s (danach 0,27 s). Anzeige: 44-pt-Tintenbalken + `Sprachmodell lädt, 42 %` (Download) bzw. `Sprachmodell wird vorbereitet` (Schätzung `0,95 × (1 − e^(−t/12,7))`, nie voll vor bereit), dann Häkchen + `Sprachmodell bereit`.
- **1 Willkommen & Mikrofon:** Kachel (76 pt), `Sprich einfach.` + `Tell tippt lokal auf deinem Mac.`; Karte Mikrofon mit Live-Pegel (Signet hört mit, 52 Balken à 3 pt, Spitzen über 70 % in Vermilion), darunter `Sag kurz Hallo.`. Primär `Mikrofon erlauben` → `Weiter`. **AirPods-Schutz:** ist ein Bluetooth-Headset Systemeingang und noch kein Mikrofon gewählt, nimmt Tell das eingebaute Mikrofon und sagt es in einer Zeile (`AirPods erkannt: …`) mit Link `Ändern` (Gerätemenü).
- **2 Eine Freigabe:** nur Bedienungshilfen (Bildschirmaufnahme fragt das Onboarding nie, sie kommt beim ersten App-Shot über die Pille oder in Einstellungen › App-Shots). Titel `Eine Freigabe`, Untertitel `Damit Tell deine Taste hört und direkt am Cursor schreibt.`, Inhalt vertikal mittig. Herzstück ist eine Miniatur der Systemeinstellungen in reinem SwiftUI: Kopf `‹ Bedienungshilfen`, eine Zeile mit echtem `TellAppIcon` (24 pt) + `Tell` und einem Schalter, der ruhig auf Systemgrün gleitet und zurück (Reduced Motion: steht aus). Primär `Bedienungshilfen erlauben` ruft `ScreenCaptureAccess.requestAccessibilityAndOpenSettings()` (`AXIsProcessTrustedWithOptions` mit Prompt trägt Tell.app ein, dann `Privacy_Accessibility`). Darunter eingeklappt, ohne Kasten: `Tell nicht in der Liste?`; aufgeklappt ein Satz + Link `Tell im Finder zeigen`. **Auto-Weiter:** alle 0,4 s prüfen; kommt die Freigabe, Schalter fest grün + grüner Haken `Bedienungshilfen erlaubt`, nach 0,6 s Schritt 3. Kein ziehbares Icon und kein `NSImageView` (im echten `.app` setzte sich dessen Eigengröße von 128 pt gegen den Rahmen durch); der Selftest verlangt für jedes `Image(nsImage:)` Skalierung, Rahmen und Abschneiden.
- **3 Taste & erstes Diktat:** drei große Keycaps (`Rechte Option` Standard, `Links neben 1`, `Maustaste`, die nächste gedrückte Maustaste wird übernommen). Gewählt = Obsidian-Tinte (dunkel Platin), beim Sprechen glüht sie Vermilion. Darunter `App-Shot liegt automatisch auf ⌘ + <Taste>` (rechte ⌥ behält `⌘ + Maustaste 3`). Live-Probierfeld: `Drück jetzt deine Taste und sag einen Satz.`, danach Tell-Signet + `Sitzt, 142 ms lokal`. Taste nach 3 s nicht aktiv: Karte `Einmal kurz neu starten` + Primär `Tell neu starten`.
- **4 Fertig:** Kachel, `Alles bereit`; Karte mit Diktieren (`Rechte ⌥ halten`), Mikrofon, `Du findest Tell oben in der Menüleiste.` + Mini-Menüleiste mit dem Tell-Symbol. Darunter leise der Schalter `tell-Befehl für KI-Agents` (Standard aus, legt `~/.local/bin/tell` als Verweis auf `tell-mcp` an, fremde Dateien bleiben unberührt). Primär `Los geht’s`.
- Render: `--render-onboarding <ordner>` (4 Schritte + Auto-Weiter + aufgeklappter Notfall-Link, hell und dunkel, Retina).

## 7. Cut-Liste (was bewusst wegfällt)

| Entfernt / Versteckt | Grund |
|---|---|
| 440×560 Menüleisten-Popover | Sprang hoch, schloss nicht sauber bei Klick außerhalb, zu eng für Verlauf & Einstellungen |
| `default` / `chat` / `code` Tech-Badge & bunte Punkte auf der Pill | Unverständlicher Technik-Lärm beim Sprechen |
| Farbige Status-Punkte (`●`) in Onboarding, Einstellungen & Wörterbuch | Wiederholtes Luca-Veto (29.11.): „Diese Dreckspunkte will ich nie wieder sehen“ — Status ist Text oder Position |
| Orange AI-Sparkle-Kachel (`✨`) in Gelerntes/Wörterbuch | Generischer KI-Slop ohne Information |
| Endlose 1 800-pt-Einstellungs-Scrollwand | Ersetzt durch 4 Reiter im eigenen ⌘,-Fenster (~1 Viewport je Ansicht) |
| Sidebar mit 7 Einträgen und Gruppe „Einstellungen“ | Tell 5.0: genau 3 Einträge (Verlauf, Meetings, Wörter), Einstellungen im ⌘,-Fenster (D-009) |
| Karte je Verlaufseintrag, Latenz und `App · Zeit · ms` in der Zeile | Dichte rahmenlose Liste nach Tagen, App-Icon statt Name, nur die Uhrzeit |
| Begriffe als Chips neben den Korrekturen (doppelte Begriffe), Sektion „Neural Engine & Sync“ | Eine Wörter-Liste mit `gehört als`, Import/Export und genaueres Erkennen im `…`-Menü |
| Suchfeld im Verlaufs-Kopf, zwei unbeschriftete Kopf-Symbole | Eine Suche über alles (`⌘K`), Kopf-Aktionen im `…`-Menü |
| `73 ms` Latenz-Anzeige auf der Pill | Kein Nutzen im Alltag beim Diktieren (bleibt leise im Verlauf) |
| „Mikrofon warm halten“, „Vokabel-Boosting“, „Daemon-Befehl“ in Haupteinstellungen | Verschwinden; Boosting heißt im Wörter-`…`-Menü „Eigene Wörter genauer erkennen“, das Modell lädt von selbst |
| Feedback-Ton bei Start & Stopp | Luca will keinen Ton beim Aufnehmen; die Pille reicht |

## 8. Lokale Traces (3.3)

Pro Diktat eine Zeile in `~/Library/Logs/SuperWispr/latency.jsonl` (Datei `0600`), nur Zahlen und Flags, nie Diktat-, Bildschirm- oder Passworttext: `ts`, `audio_s` (0,1 s), `after_keyup_ms`, `stt_ms`, `polish_ms`, `mode`, `raw`, `context`, `stt` (`ane`/`fallback`), `streaming`, `stream_chunks`, `stream_tail_ms`, `mic`, `context_terms` (Anzahl), `snapped` (Anzahl laut Daemon `stats.snapped`), `form` (Kontext-Chamäleon), `form_changed`, `snippet` (Anzahl ersetzter Snippets), `mic_fault` (Audio-Wahrheit).

## 10. Kontext-Chamäleon & Voice-Snippets

- **Chamäleon (`ContextChameleon`, `StyleProfile`):** feste Schalter, kein Prompt, < 1 ms. Einzeiliges Feld (AX `AXTextField`/`AXSearchField`/`AXComboBox`) schlägt jede App: kein Umbruch, kein Schlusspunkt. Chat: einzelner Satz ohne Punkt, „neue Zeile“ bricht um. Mail: Anrede und Gruß (nur als eigener Satz) auf eigene Zeilen. Notiz: „Überschrift X“ → `# X`, „erstens … zweitens“ → nummerierte Liste. Terminal: kein Schlusspunkt. Code und Standard: unverändert. Mitten im vorhandenen Text keine Mail-/Notiz-Zeilen. Inhaltswörter ändern sich nie (Selftest 0 WER).
- **Snippets (`SnippetEngine`, `snippets.json` 0600):** Auslöser ganz und als ganze Wörter (Groß/klein, Satzzeichen, Bindestrich/Leerzeichen/zusammen egal, nie in „Signatur-Datei“), längster zuerst. Allein = nur der Snippet-Text, mitten im Satz = ersetzt mit `Wörtlich`. Platzhalter `{datum}`, `{uhrzeit}`, `{wochentag}`, `{zwischenablage}`, `{auswahl}`. Anlegen: Text markieren, Taste halten, „Speicher das als Snippet …“. Im Passwortfeld nie ersetzt. Datei sync-fähig: stabile ID, `rev` + Geräte-ID, Löschmarker. Öffnen über *Erweitert › Protokolle › Traces öffnen*.

## 9. Direkt an T3 (3.4)

Sprachnachricht an einen offenen T3-Code-Chat statt an den Cursor. Normales Diktat bleibt unverändert: Tab, S und `⌘ Maustaste 3` werden während eines normalen Diktats nie abgefangen.

- **Bedienung:** `⌘ + Maustaste 3` startet (exakter Modifier-Abgleich, `Maustaste 3` allein bleibt Diktieren). Während der T3-Aufnahme: `Maustaste 3` (mit oder ohne `⌘`), rechte Option, `Enter`/Maustaste 4 = stoppen + senden · `Tab` = nächster Chat · `S` = Bildschirmfoto an/aus · `Z`/`⌫`/`⌘Z` = letzte Markierung zurück, `⇧⌘Z` = wieder her (beides verschluckt, geht nie an die App dahinter) · `Esc` = abbrechen (sendet nie). `⌘Tab`/`⌘S` bleiben bei der App.
- **Direkt an letzten Coding-Agent (D-011, ab Werk an, nur Ziel „Zwischenablage“):** Tell merkt sich per `didActivateApplicationNotification` (kein Takt) die zuletzt aktive Coding-Agent-App (T3 Code, Cursor, Claude, Codex, Antigravity, VS Code, Zed, Windsurf, Ghostty, iTerm, Terminal, Warp; Browser und Tell zählen nie). Nach dem App-Shot: Zwischenablage wie bisher (Bild + Text + Kontext), dann App nach vorn (`activate` + `AXFrontmost`), warten bis sie vorne ist (max. 0,8 s), genau ein `⌘V`. Läuft keine oder kommt sie nicht nach vorn: nur Zwischenablage + Hinweis. Schalter „Direkt an letzten Coding-Agent senden“ in App-Shots & Pille mit `Zuletzt aktiv: <App>`.
- **Ziele:** nur lesend aus `~/.t3/userdata/statev2.sqlite` (`mode=ro`, Busy-Timeout 150 ms, ~5 ms): offene Haupt-Chats ohne Subagenten, Delegationen, Kind-Chats, Erledigte und Schlummernde. `ORCHESTRATOR` immer zuerst, dann die 4 zuletzt aktiven. Der zuletzt gewählte Chat (`t3LastThreadID`) gilt wieder, solange er offen ist, sonst `ORCHESTRATOR`. Chip-Titel ≤ 22 Zeichen, Klammer-Präfix wie `[P1 · POINT]` fällt weg.
- **Erkennung:** derselbe Weg wie beim Diktat (Parakeet Ultra, Streaming, SpeechGate, Daemon-Politur `raw_mode` mit Bildschirm-Begriffen und Wiederholungsschutz), nie Umschreiben der Auswahl.
- **Kontext-Kopf:** `[Kontext: Safari · "Fenstertitel" (domain)]` vor dem Text (Titel ≤ 80 Zeichen); entfällt bei Passwortfeld/Secure Input und wenn T3 Code selbst vorne ist.
- **Bildschirmfoto:** nur der Bildschirm mit der Maus (`screencapture -x -R`), aufgenommen im Moment von `S` (oder beim Start, wenn standardmäßig an). Ablage `~/Library/Application Support/SuperWispr/data/captures/` (`0700`, Dateien `0600`, neueste 20 bleiben). Ohne Freigabe nie ein Systemdialog mitten im Diktat: Text geht ohne Bild. Die Freigabe ist optional (Berechtigungsfenster, eigene Zeile).
- **Senden:** `t3 thread send <id> -` mit der Nachricht über stdin, Frist 15 s. Scheitert es: Nachricht in die Zwischenablage, WAV bleibt gesichert, Text steht im Verlauf, `⌃⌥V` fügt ihn ein.

