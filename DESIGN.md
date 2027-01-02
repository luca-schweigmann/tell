# Tell Design System (`DESIGN.md`)

Verbindliche Design-Grundlage für die native macOS-App **Tell** (SwiftUI + AppKit, macOS 14+).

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
| **T3 Indigo** | Chip `#8474FF` | Als Fläche mit 20 % Deckkraft nur im T3-Ziel-Chip (`DS.t3Indigo`, `DS.t3ChipOpacity`) |
| **Erfolg** | System Green (`#30D158`) | Nur noch im Fenster für echte Statusmeldungen, nie in der Pille. In der Pille bestätigt der Apfel-Treffer allein (T1), im Fenster ein schlichtes Häkchen in `.secondary`. |
| **Warnung** | Dunkles Orange auf hellen Flächen, helles Orange auf dunklen | Nur bei Handlungsbedarf, etwa fehlender Berechtigung |

## 3. Marke, App-Icon & Menüleisten-Symbol

- **Name & Slogan:** **Tell** („Tell your Mac.“), Wortmarke `tell` + roter Punkt. Marke (Variante A „Vermilion & Obsidian“, eine Geometrie in `TellMark`): ganzer, symmetrischer Apfel ohne Biss mit nach rechts gebogenem Stiel, durchbohrt von einem Pfeil im 45°-Schuss (↗) mit kompakter zweiflügeliger Finne, kräftigem Schaft und spitzer Dreiecksspitze (Wilhelm Tell). App-Icon und Kachel (`TellAppTile`, Onboarding und Sidebar): Obsidian-Apfel auf Signal-Vermilion mit Elfenbein-Pfeil. Zustandssignet in Pille und Menüleiste: der Apfel wird beim aktiven Hören Signal-Vermilion, der Pfeil mit Finne bleibt im 45°-Schuss. Nie Apples Logo oder einen angebissenen Apfel verwenden.
- **App-Icon (Variante A „Vermilion & Obsidian“, Full-Bleed):** Obsidian-Apfel mit Elfenbein-Pfeil auf randlosem Signal-Vermilion, ohne eigenen Squircle (macOS 26 maskiert selbst, kein grauer Rahmen). Master `app/Resources/AppIcon-master-1024.png` → `app/scripts/build-icon.sh` → `AppIcon.icon` + `Assets.car` (`CFBundleIconName`) + `AppIcon.icns` (Rückfall `CFBundleIconFile`).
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
  - Standardhöhe 32 pt, horizontales Padding 11 pt, Abstand 8 pt. Zwölf Balken teilen die Spur mit der Zeit.
  - Timer & Status: `12 pt .medium`, `.monospacedDigit()`, Timer wechselt ohne Überblendung (`.contentTransition(.identity)`): `.numericText()` füllt den Zeichen-Cache von CoreGraphics um 25 MB je Minute.
  - **Waveform-Pegel perzeptiv (dB):** `rms → 20·log10 → (dB + 46) / 36 → ^0,82`. −46 dB (Raumrauschen) bleibt bei 0, zurückgelehnt am Mikro (−34 … −24 dB) gibt 40–67 %, nah (−10 dB) 100 %. Glättung: schneller Anstieg (0,55), ruhiges Abklingen (0,18), höchstens 30 Bilder/s.
  - **Varianten (`--render-variants`):** A *Sculpted Obsidian* (38 pt, 18 Balken) · B *Ultra-Compact* (eingebaut, 32 pt, 12 enge Balken, kein Glühen) · C *Ambient Glow* (40 pt, zusätzlich Vermilion-Unterlicht unter der Kapsel). Umschalten über `PillStyle`.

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
- **Reduced Motion:** `accessibilityDisplayShouldReduceMotion` → Ein- und Ausblenden als kurzes Cross-Fade (`easeOut 0,12 s`), kein Versatz, keine Skalierung, keine Unschärfe. Zustandswechsel springen ohne Breitenanimation, Andocken sofort.
- **Unterbrechbar:** Jeder Zustand (z. B. neues Diktat während Bestätigung, Loslassen während Drag) geht direkt vom aktuellen Zustand weiter. Taucht die Pille auf, stehen neuer Inhalt und Lage sofort; nur die Hülle (Skalierung, Versatz, Unschärfe, Deckkraft) läuft weiter.

## 6. Die drei Oberflächen

### A. Menüleiste (`NSMenu`, kein `NSPopover`)
- Schließt immer sofort bei Klick außerhalb, springt nie an den oberen Rand.
- Optional komplett ausblendbar in den Einstellungen (Standard: sichtbar).
- Klick während Aufnahme stoppt & verarbeitet das Diktat (verwirft nie).
- Inhalt (kompakt): Statuszeile (deaktiviert), Mikrofon-Untermenü, Letztes Diktat einfügen (`⌃⌥V`), Aufnahmen retten (letzte 5), *Trennlinie*, Tell öffnen …, Einstellungen … (`⌘,`), Fenster schließen (`⌘Q`, Tell läuft in der Menüleiste weiter), Tell ganz beenden (`⌥⌘Q`).

### B. Floating Pill (HUD)
- **Standard-Position:** **Oben mittig** (`topCenter`, 14 pt unter Menüleiste auf dem aktiven Bildschirm).
- **Mehrere Bildschirme:** Die Pille merkt sich Anker **und** Bildschirm (`hudScreenName` = `NSScreen.localizedName`, z. B. `PHL34E1C5600`). Ziehen auf einen anderen Bildschirm setzt ihn; in den Einstellungen wählbar (`Immer aktiver Bildschirm` = `""` folgt der Maus). Ist der gemerkte Bildschirm abgesteckt, erscheint die Pille auf dem Bildschirm mit der Maus, die Wahl bleibt gespeichert.
- **Drag & Magnetic Snap (6 Ankerpunkte):** `topLeft`, `topCenter`, `topRight`, `bottomLeft`, `bottomCenter`, `bottomRight` (jeweils 16 pt Abstand vom `visibleFrame`-Rand).
  - Greifbar während Aufnahme, Verarbeitung oder Vorschau (`NSPanel` bleibt `.nonactivatingPanel`, `canBecomeKey = false` → stiehlt niemals Fokus!).
  - Während des Ziehens erscheint ein dezenter, halbtransparenter Zielrahmen am nächstgelegenen Snap-Punkt; beim Loslassen (mit Wurf-Projektion) gleitet die Pille dorthin und speichert Anker (`hudAnchor`) und Bildschirm (`hudScreenName`).
- **Zustände:**
  - *Ruhend:* unsichtbar.
  - *Aufnahme:* Vor dem ersten PCM-Block ruht das helle Signet. Beim Hören wird der Apfel rot. Die Welle füllt die ganze Spur und gibt ab 5 s weich Platz für die Zeit frei. Die Kapsel bleibt gleich breit. Schloss für Daueraufnahme, bei Hover × zum Abbrechen.
  - *Pfeil ins Textfeld (Experiment, Standard aus, `ArrowShot`):* einzige Ausnahme der Vermilion-Regel nach der Aufnahme. Beim Loslassen schießt der Signet-Pfeil in 0,30 s im Bogen aus der Pille, biegt sich mit der Bahn, wird ab 70 % des Wegs stufenlos zur Schreibmarke und schlägt mit kurzem Aufglühen ein. Steht der Text, läuft die Marke in 0,20 s darüber und geht in die echte Schreibmarke über. Der Text wartet nie auf den Pfeil. Kein Schuss bei „Bewegung reduzieren“, Passwortfeld, ausgeschlossener App, App-Shot oder ohne verlässliche Position.
  - *Stille Audio-Fehler (Audio-Wahrheit, `AudioWatchdog`):* 2 s ohne Frames → `Kein Signal vom Mikrofon`, 1,2 s nur digitale Stille (≤ −80 dBFS) → `Mikrofon stumm`. `mic.slash.fill` + Zeile in Warnorange ersetzt die Waveform, das Signet ruht, die Aufnahme läuft weiter. Prüftakt 250 ms auf dem Main-Actor (sichtbar < 2,5 s), Erholung nach 0,5 s echtem Signal, Ansage für Bildschirmleser genau einmal. Raumrauschen (−46 dB) warnt nie.
  - *Zustände:* Umriss bei Störung, Elfenbein bei Bereitschaft, Vermilion nur beim Hören. Platinfarbene Textzeilen mit einmaligem Glanz zeigen Verarbeitung. Der helle Apfel mit Pfeil bestätigt den Treffer.
  - *Verarbeitung:* Nach 250 ms erscheinen Zeichen und „Wandle um …“ zusammen. Bei langen Aufnahmen steht die Dauer dahinter. Schnellere Diktate springen direkt zum Treffer.
  - *Fertig / Gesendet:* Apfel-Treffer + `Eingefügt` (oder Return-Pfeil + `Gesendet`), dann ausblenden.
  - *Gelernt:* `Gelernt: X → Y` + `Rückgängig` (5 s, pausiert bei Hover).
  - *Entschieden (Kontext-Chamäleon, Snippets):* Treffer-Animation + eine Zeile + Kapsel-Knopf. Snippet ersetzt: `Snippet: Kalender-Link` + `Wörtlich` (5 s). Form geändert: `Als Chat-Zeile`, `Einzeilig, ohne Punkt`, `Als Mail gesetzt`, `Als Notiz gesetzt`, `Roh fürs Terminal` + `Original` (3 s). Nur wenn sich der Text wirklich geändert hat, sonst `Eingefügt`. Keine Modus-Badge während der Aufnahme (Cut-Liste gilt weiter).
  - *Diktat gesichert:* `tray.and.arrow.down.fill` + `Diktat gesichert` + `Einfügen` (8 s, pausiert bei Hover). Passwortfeld, App nach dem Loslassen gewechselt oder ⌘V kam nachweislich nicht an: Text liegt im Rettungs-Puffer (nie ungefragt in der Zwischenablage), `Einfügen` oder `⌃⌥V` setzt ihn genau einmal ins jetzt fokussierte Feld.
  - *Snippet per Stimme:* Apfel-Treffer + `Snippet gespeichert: X` + `Rückgängig` (5 s).
  - *App-Shot (T13):* höchstens 2 Textelemente, keine Emojis. Modus als gezeichnete Glyphe (`pencil.tip` Zeichnen, `cursorarrow` Bedienen) + `1 Bild`/`n Bilder`; fertig: `App-Shot kopiert` + Keycap `⌘V`, mit D-011 `In T3 Code` + kleine Kamera. Legende mit Keycaps, durch Komma getrennt.
  - *Hinweis / Schutz:* klares deutsches 1-Zeilen-Feedback (z. B. Passwortfeld, App gewechselt, Nichts erkannt).
  - *Direkt an T3 (3.4, gleiche 32-pt-Kapsel):* Punkt/`×`-Slot · Ziel-Chip `→ Haupt-Thread` (Indigo 20 %, weiß `11 pt .semibold`, Klick = Tab) · 12-Balken-Waveform · Timer ab 5 s · Kamera rechts (`camera` weiß 40 % = aus, `camera.fill` Vermilion = angehängt, orange mit Punkt = Freigabe fehlt; Klick = S). Fehlt die Bildschirmaufnahme-Freigabe, ersetzt 2,2 s lang `Ohne Bild, Freigabe fehlt` (orange) die Waveform. *Sendet:* Platinfarbene Textzeilen + `An Ziel-Chat …`. *Gesendet:* Apfel-Treffer + `→ Ziel-Chat` (+ kleine Kamera bei Bild), `0,9 s`. *Fehler:* `T3 nicht erreichbar – Text in Zwischenablage`. Render: `--render-t3-hud`.
- **macOS 26 (`DictationGlass`):** Die kompakte Standard-Pille (Aufnahme, Verarbeitung, Erfolg) ist eine Liquid-Glass-Kapsel (`glassEffect(.regular, in: Capsule())`) mit 36 pt Höhe, 12 pt horizontalem Padding (kompakt 7,5 pt), 20-pt-Signet (`TellMark`), 18-Balken-Waveform (93 pt breit, Schloss +14 pt), Primärschrift und `Wandle um …`. Bei „Transparenz reduzieren“, erhöhtem Kontrast oder ausgeschalteter Vibrancy zeichnet `DictationSurface`/`GlassControlSurface` stattdessen eine deckende Fläche mit Kontur. Auf macOS 14–25 sowie für T3-Aktionen, App-Shots und Rettung bleibt die klassische Obsidian-Pille (32 pt bzw. 38 pt) mit `PillChrome`.
- **Bestätigungstöne** ergänzen die Pille bei Start, Stopp und Einfügen. Standardmäßig an, unter Allgemein abschaltbar. Alle Zustände bleiben lautlos erkennbar.

### C. Hauptfenster (`NSWindow`, 820 × 600 pt, Minimum 720 × 520 pt) — State-of-the-Art macOS Craft
Struktur nach Things 3, Linear und Raycast (Einstellungen wie Apple im eigenen Fenster): drei ruhige Bereiche, rahmenlose Zeilen, jede Ansicht in **~1 Viewport**.

- **Anti-Slop-Gesetz:**
  - **NULL Status-Punkte (`●`, `Circle().fill` neben Statustext):** Zustand ist ausschließlich präziser Text, Position oder (nur wo nötig) ein ruhiges monochromes SF Symbol. Kein einziger farbiger Punkt vor „Bereit“, „Verfügbar“ oder „Nicht geladen“!
  - **NULL generische AI-Sparkle-Kacheln (`sparkles` in buntem Quadrat):** Marke ist das Tell-Apfel-Pfeil-Signet oder schlichte monochrome SF Symbols.
  - **Less is more:** Pro Zeile Titel + höchstens 1 ultra-kurze Unterzeile (≤ 10 Wörter) — keine Prosa-Wände, keine technischen Erklär-Absätze, keine dekorativen Trennstriche.
  - **Vollflächige Trefferflächen:** Jede klickbare Zeile/Kopfzeile nutzt `.frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)` + `.contentShape(Rectangle())`.
  - **Max. 1 Primary-CTA je Ansicht**; echte Light- & Dark-Mode-Elevation über native macOS-Materialien + feine 1-px-Haarlinien (`Color.primary.opacity(0.08)`).

- **Navigation (Tell 5.0, D-009):** `⌘1` bis `⌘4` springen zu Verlauf, Meetings, Videos, Wörter. `⌘K` (Ablage › Suchen) öffnet die Suche, `⌘,` das Einstellungsfenster auf dem zuletzt offenen Reiter (anfangs *Allgemein*). Alte Ziele leiten um: `.dictionary`/`.learned` → Wörter, `.general`/`.privacy`/`.settings` → Einstellungsfenster (`MainRoute`, Pfade wie `tell://einstellungen/datenschutz`).
- **Sidebar (genau 4 Einträge, für immer; ein fünfter muss einen ersetzen):** Tell-Wortmarke, darunter das ruhige Feld `Suchen ⌘K` (sieht aus wie ein Suchfeld, öffnet die Suche), dann **Verlauf** (`clock`), **Meetings** (`person.2`), **Videos** (`video`), **Wörter** (`character.book.closed`), unten angeheftet `Einstellungen ⌘,` (`gearshape`). Keine Gruppen, keine Einstellungs-Unterpunkte.
- **Seitenkopf:** Titel `20 pt .semibold`, rechts höchstens ein Segment und ein `…`-Menü (natives `NSMenu`, VoiceOver „Weitere Aktionen“). Keine unbeschrifteten Symbole im Kopf, kein zweites Suchfeld.
- **Videos (eigenes Feature, getrennt vom App-Shot, 13.12.2026):** App-Shot = Foto + Sprache, Video = Bildschirm, Kamera und Stimme. Die App-Shot-Pille kennt nur `Foto`. Videos starten über den Knopf `Video aufnehmen` (⌘N im Bereich), den Menüpunkt `Video aufnehmen …`, die eigene `Video-Taste` (Einstellungen › Aufnehmen, ab Werk leer) oder `tell://video/aufnehmen`. Alle Wege öffnen nur die Leiste, aufgenommen wird nach `Starten`. Nach dem Stoppen öffnet sich der Bereich mit dem neuen Video aufgeklappt. Im Verlauf stehen nur Diktate. In der Oberfläche heißt es immer `Video`, nie `Clip`.
- **Verlauf (dichte Liste, Vorbild Raycast Clipboard History):** Unter dem Titel steht die Aktion zur gewählten Taste. Keine Karte je Eintrag. Tageskopf `12 pt .semibold` sekundär (`Heute`, `Gestern`, Wochentag und Datum). Zeile: echtes 16-pt-App-Icon der Ziel-App (Bundle-ID, gecacht; ohne App das Symbol `app` tertiär), Text `13 pt` höchstens 2 Zeilen (Klick zeigt alles, selektierbar), rechts die Uhrzeit `11,5 pt monospacedDigit` sekundär. Keine Latenz, kein App-Name, keine `·`-Kette in der Zeile (App-Name im Tooltip). Hover: Kopieren und Korrigieren ersetzen die Uhrzeit. Mindestens 10 Einträge je 600-pt-Fenster. `…`: Letztes Diktat einfügen, gesicherte Aufnahmen erneut umwandeln. Banner nur bei fehlenden Rechten oder Rückfall-Mikrofon.
- **Verdiente Einladung (D-013):** ab 7 Tagen seit dem ersten Start oder ab 100 Diktaten genau einmal eine `TellCard` unten im Verlauf, unter der Liste angeheftet: Zeile 1 primär `Tell hat dir diese Woche rund N Minuten Tippen gespart.` (N = Wörter der letzten 7 Tage / 56, sonst `bisher` über alle; unter 5 min keine Karte), Zeile 2 sekundär der Generation-AI-Satz, rechts leise `Nein danke` und Zweit-Knopf `Zeigen`. Beide Knöpfe beantworten für immer. Nie im Onboarding, nie als Banner, nie in der Pille; Berechnung 100 % lokal (`EarnedInvitation`, Render `--render-earned-invite`).
- **Wörter:** Segment `Wörterbuch | Snippets` im Kopf, darunter ein eingelassenes Eingabefeld (Return fügt hinzu). Wörterbuch ist **eine** Liste: Begriff primär, darunter `gehört als: graph ql`, wenn es Korrekturen gibt; ein Korrektur-Ziel erscheint genau einmal (0 Chips, 0 Dopplungen, Groß/Klein egal). Snippets: Auslöser primär, Text sekundär einzeilig. Löschen beim Überfahren (und Kontextmenü). `…`: Importieren, Exportieren, Schalter `Eigene Wörter genauer erkennen` (lädt das Zusatzmodell von selbst). Auf der Fläche nie `Neural Engine`, `Vokabel-Boosting`, `Vokabel-Modell`, Dateinamen.
- **Suche `⌘K` (Raycast-Muster, D-006):** schwebende Trefferliste, 560 pt breit, über dem ganzen Fenster mit Schleier (`DS.scrim`), öffnet ohne Animation, damit die erste Eingabe sofort sitzt. Ein Feld (`Verlauf, Meetings und Wörter durchsuchen`), darunter Gruppen `Verlauf`, `Meetings`, `Wörter` (je höchstens 5, je Meeting höchstens 2). Zeile: Icon, wörtlicher Ausschnitt mit fettem Suchwort, rechts Ort und Zeit. ↑↓ wählt, Return springt (Verlauf: Eintrag hervorgehoben; Meeting: öffnet an der Stelle; Wort: Wörter-Seite mit Eintrag), Esc oder Klick daneben schließt. Kein Chatfeld, keine generierten Antworten, kein „Frag Tell“. Ohne Suchbegriff erscheinen die letzten Diktate und Sprungziele. Erste Treffer < 150 ms bei 1.000 Diktaten.
- **Einstellungsfenster (`⌘,`, eigenes `NSWindow` 700 × 620, min 620 × 460):** Toolbar-Reiter im Apple-Stil (`.preference`, Symbol über Titel), Fenstertitel = Reiter, Inhalt ohne eigenen Seitenkopf. Schließen versteckt nur, der Fokus geht an die vorige App zurück, wenn kein Tell-Fenster mehr sichtbar ist. Jede Einstellung höchstens 2 Schritte ab `⌘,`.
  1. **Allgemein** (`gearshape`) — fehlende Berechtigungen als eine Warnzeile (`Mikrofon, Tastatur und Bildschirm erlauben`), Anmelden bei Login, Töne, `Verlauf speichern`, Geräte-Sync, Updates, `Tell unterstützen`.
  2. **Diktieren** (`waveform`) — Diktierprofil, Taste zum Diktieren (inkl. Modus), Mikrofon (Automatisch/Gerät + Pegeltest), **Sprache** als Mehrfachauswahl („Wähle alle Sprachen, die du sprichst“, `Automatisch` oder eine bis mehrere Sprachen), bei Cohere zusätzlich `Füllwörter weglassen` (Bereinigt/Wörtlich), `Aus meinen Korrekturen lernen`, `Diktat in Zwischenablage behalten`.
  3. **Aufnehmen** (`camera.viewfinder`) — Taste für App-Shots, Bildschirmfreigabe bei Bild, Ziel `App-Shot geht an` (zuletzt benutzten KI-Agent, Zwischenablage, T3 Code), Taste für Videos, `Neue Videos nur auf diesem Mac`, `Neue Meetings nur auf diesem Mac`, `Diktate nicht im Meeting mitschreiben`.
  4. **KI-Agents** (`app.connected.to.app.below.fill`) — Hauptschalter `KI-Agents dürfen Tell lesen`, vier Bereiche (Diktate, Meetings, App-Shots und Videos, Wörter), `Agent verbinden` (Befehl kopieren / Verbinden).
  5. **Erweitert** (`slider.horizontal.3`) — gut voreingestellte Themen als Zeilen: Tasten, Spracherkennung (Parakeet oder Cohere 2.0 Nano, Modell-Download, `Eigene Wörter genauer erkennen`, `Text glätten`, Seitenkontext, AirPods-Ton schützen), App-Shots und Videos, Privatsphäre (`Alles nur auf diesem Mac`, ausgenommene Apps, lokale Etiketten), Aussehen und Klang, Für Entwickler (Terminal-Befehl, MCP-Konfiguration, HTTP-API, Webhooks).
- **Einstellungs-Sheets (`TellSheet`):** Titel `15 pt .semibold` + höchstens 1 Unterzeile, rechts `Fertig` (Esc). Breite 460 pt (Geräte-Sync 480 pt), Inhalt misst sich selbst (`CappedScrollView`): wächst bis 500 pt, darüber scrollt er. Knöpfe behalten ihre volle Breite (`fixedSize`), Eingabefelder stehen in einer eigenen vollen Zeile. Nie Zeilen übereinander, nie `Verber…`.
- **Geräte-Sync-Sheet (Vorbild WhatsApp Web, AirPods):** aus = Geräte-Symbol, ein Satz, Primär `Geräte-Sync aktivieren` (erzeugt den Schlüssel, WLAN an), darunter eingeklappt `Bereits eingerichtet? Mit bestehendem Gerät koppeln` (Feld + `Koppeln`). An = Karte `Geräte-Sync aktiv` + `Jetzt abgleichen`, darunter `Weiteres Gerät koppeln` mit QR-Code des Kopplungs-Links (CoreImage, schwarz auf Weiß auch im Dunkelmodus, ohne Glättung, Selftest liest ihn zurück) und `Link kopieren` (2 s `Kopiert`). Wiederherstellungs-Wörter (3×4-Gitter), Relay, `Direkt im WLAN`, `Schlüssel wechseln …` und `Trennen …` (je mit Rückfrage) liegen eingeklappt unter `Erweitert`. Render: `--render-settings <ordner>` (`11-` bis `18-`).

### E. Meetings (Tell Meetings, eigenes Granola)

Vorbild Granola: Notizen sind Lucas Text, das Transkript läuft daneben, nach dem Stoppen ergänzt Tell nur mit Belegen. Engine und Regeln: `docs/tell-meetings.md`.

- **Übersicht:** Seitenkopf `Meetings` + genau ein Primär-Knopf `Neues Meeting` (`⌘N`). Darunter bei erkanntem Call die Karte `Call in Zoom` (Unterzeile `Mitschreiben startet erst mit deinem Klick.`, Zweit-Knopf `Notizen starten`, `×`), dann `Letzte Meetings` als Zeilen (Titel, Datum und Profil, Dauer rechts in `tabular-nums`). Leer: `person.2` + `Noch keine Meetings`.
- **Offenes Meeting, Kopfleiste (auf `DS.canvas`):** Zurück-Chevron (nicht während der Aufnahme), frei editierbarer Titel in `20 pt .semibold` (Platzhalter `Ohne Titel`), rechts der eine Primär-Knopf: `Starten`, `Stoppen`, nach dem Ende `Exportieren`. Zweite Zeile: Profil-Menü (`Privat`, `Lokal (100 % lokal)`, `Kunde (100 % lokal)`, während der Aufnahme nur strenger wählbar), Modus-Menü (`Nur Text (RAM)` Standard, `Mit Audio (Einwilligung)` fragt `Haben alle zugestimmt?` mit Kanal), `Hinweis kopieren` (§ 201 StGB, während der Aufnahme nur Symbol), Aufnahme-Uhr mit `mm:ss` in `tabular-nums` und `Gesichert bis mm:ss` (hängt die Erkennung hinterher: `Text hängt N s zurück`), rechts `sidebar.right` für das Transkript.
- **Aufnahme-Zeichen:** kein roter Punkt. Das Tell-Signet (`TellLogo`, 15 pt) steht ruhig bei 45 % Deckkraft und wird erst lebendig (volle Deckkraft, langsames Atmen, bei Reduce Motion still), sobald der erste echte PCM-Block mit hörbarem Signal ankommt.
- **Tastatur:** nur `⌘N` (Neues Meeting) und die System-Standards (`⌘Z`). Keine Mehrfach-Kürzel; Starten, Stoppen, Transkript und Export sind Klick-Knöpfe.
- **Notizfeld (auf `DS.card`, wie Papier):** natives `NSTextView`, 14 pt, Zeilenhöhe 1,18, jede Zeile eine Notiz. Links eine 58-pt-Spalte mit der Meeting-Zeit, zu der die Zeile begonnen wurde (`11 pt monospacedDigit`, tertiär, auf der Grundlinie der ersten Zeile). Der Anker entsteht beim ersten Zeichen, spätere Korrekturen verschieben ihn nie.
- **Transkript rechts (300 pt, in engen Fenstern unter den Notizen, `DS.canvas`, ein- und ausklappbar):** Absätze je Sprecher (`Du`, `Gegenüber`, `Raum` in `11,5 pt .semibold` sekundär + Zeit tertiär), Text `12,5 pt`. Vermutetes Echo wird nicht gezeigt. Folgt live nach unten; ein angeklickter Beleg wird mittig gezeigt und mit `DS.sidebarSelection` hinterlegt.
- **Nach dem Stoppen:** Reiter `Meine Notizen` und `Ergänzt` (feste Breite für fett und normal) + `10 min, Lokal`. `Ergänzt` zeigt eigene Zeilen wörtlich (`14 pt .medium`, primär, mit Zeitmarke), darunter ergänzte Aussagen grau (`13 pt`, sekundär, Beschlüsse mit `Beschluss` davor) und je ein Beleg-Chip (`quote.opening` + `00:20 Gegenüber`). Klick auf den Chip springt im Transkript zur Stelle. Danach `To-dos` (`square`, Herkunft rechts), `Nicht notiert` (Stichworte + wörtlicher Auszug), ganz unten leise `n Aussagen ohne sicheren Beleg weggelassen`.
- **Spur-Watchdog:** eine Zeile unter der Kopfleiste, nur bei echtem Zustand (spätestens nach 2 s ohne Frames oder nur Stille unter −80 dBFS). Mikrofon ohne Daten oder nur Stille: klarer Hinweistext, orange getönt mit `mic.slash` und `Mikrofon wählen`. Systemton still: neutral (`DS.inset`) mit `speaker.slash` und `Tonausgabe prüfen`, weil eine Gesprächspause normal ist. Verschwindet nach 0,5 s Signal.
- **Call-Hinweis außerhalb des Fensters:** Obsidian-Kapsel wie die Pille (38 pt, `DS.pillGlass`, Specular-Rand), oben rechts 16 pt vom Rand, `.floating`, stiehlt nie den Fokus. Inhalt: Tell-Signet 16 pt, `Call in Zoom`, Platin-Knopf `Notizen starten`, `×`. Startet nur nach Klick und dann immer `Nur Text`.

### D. Onboarding in 4 Schritten (`OnboardingView.swift`, Logik `Onboarding.swift`, 560 × 560 pt)
Vorbild Raycast, CleanShot X, Screen Studio, Linear: jeder Schritt eine Handlung, Time-to-First-Magic unter 60 s. Titelleiste transparent, oben mittig vier schmale Segmente (kein Zähler, keine Punkte), Schrittwechsel als ruhiger Versatz (22 pt) + Überblenden mit `Motion.gentle` (Reduced Motion: nur Überblenden). Alle Sätze stehen in `OnboardingCopy` (Selftest: 0 Gedankenstriche, höchstens 16 Wörter und 2 Sätze je Zeile).
- **Fuß (immer):** links die Bereitschaft des Sprachmodells, rechts `Zurück` (ab Schritt 2) und genau 1 Primär-Knopf. Das Modell startet beim Öffnen still im Hintergrund (`onWarmModel`); die erste Vorbereitung für die Neural Engine dauert auf einem frischen M1 Pro ~38 s (danach 0,27 s). Anzeige: 44-pt-Tintenbalken + `Sprachmodell lädt, 42 %` (Download) bzw. `Sprachmodell wird vorbereitet` (Schätzung `0,95 × (1 − e^(−t/12,7))`, nie voll vor bereit), dann Häkchen + `Sprachmodell bereit`.
- **1 Willkommen & Mikrofon.** Vor der Freigabe zeigt Tell am Beispielsatz, wie ein „ähm“ verschwindet. Danach beginnt erst mit `Probe starten` die freiwillige Aufnahme mit Live-Pegel. `Überspringen` geht direkt zur Einrichtung. Die Probe wartet im Arbeitsspeicher auf das lokale Modell. Bei einem Erkennungsfehler lässt sie sich ohne erneutes Sprechen wiederholen. Kein Verlauf, Lernen, Einfügen oder Kopieren. Beim Fokus- oder Schrittwechsel verwirft Tell die Probe und ignoriert späte Antworten. Die Mikrofonwahl mit AirPods-Schutz bleibt vor der Aufnahme erreichbar.
- **2 Eine Freigabe:** nur Bedienungshilfen (Bildschirmaufnahme fragt das Onboarding nie, sie kommt beim ersten App-Shot über die Pille oder in Einstellungen › Aufnehmen). Titel `Eine Freigabe`, Untertitel `Damit Tell deine Taste hört und direkt am Cursor schreibt.`, Inhalt vertikal mittig. Herzstück ist eine Miniatur der Systemeinstellungen in reinem SwiftUI: Kopf `‹ Bedienungshilfen`, eine Zeile mit echtem `TellAppIcon` (24 pt) + `Tell` und einem Schalter, der ruhig auf Systemgrün gleitet und zurück (Reduced Motion: steht aus). Primär `Bedienungshilfen erlauben` ruft `ScreenCaptureAccess.requestAccessibilityAndOpenSettings()` (`AXIsProcessTrustedWithOptions` mit Prompt trägt Tell.app ein, dann `Privacy_Accessibility`). Darunter eingeklappt, ohne Kasten: `Tell nicht in der Liste?`; aufgeklappt ein Satz + Link `Tell im Finder zeigen`. **Auto-Weiter:** alle 0,4 s prüfen; kommt die Freigabe, Schalter fest grün + grüner Haken `Bedienungshilfen erlaubt`, nach 0,6 s Schritt 3. Kein ziehbares Icon und kein `NSImageView` (im echten `.app` setzte sich dessen Eigengröße von 128 pt gegen den Rahmen durch); der Selftest verlangt für jedes `Image(nsImage:)` Skalierung, Rahmen und Abschneiden.
- **3 Taste & erstes Diktat.** Rechte Option, Taste links neben der 1 oder Maustaste wählen. Ab hier gilt das normale Diktierverhalten. Die Zeit erscheint nur, wenn der Satz der aktuellen Aufnahme tatsächlich am Ende des Probefelds steht. Eine getippte Änderung entfernt die Bestätigung. Bei inaktiver Taste nach 3 s Neustart anbieten.
- **4 Abschluss.** `Alles bereit` setzt Freigaben, aktive Taste und geladenes Sprachmodell voraus. Sonst zeigt Tell den fehlenden Schritt. Bei Ladefehler ist `Modell neu laden` direkt im Fuß erreichbar.
- **Lokaler Mac-Entwurf vom 12.12.2026 auf 5.8.0 (`a339e3b`).** `ae2dd15` bringt den ersten eigenen Satz von Schritt 3 nach 1. `546c56d` und `805501e` prüfen Feld und Aufnahme vor Return. `844ad70` verhindert eine dauerhafte private Kopie, wenn Einfügen ausfällt.
- **Sofort weiterdiktieren.** Zuvor konnten bis zu 300 ms des ersten Diktats in der zweiten WAV landen. Der alte Test hatte den Vorpuffer abgeschaltet. `9efc5fc` übernimmt nur noch den Leerlauf vor dem nächsten Tastendruck. `a5c84b7` reserviert beim Loslassen die Reihenfolge. Bei überlappenden Aufnahmen nutzt Tell den aktuellen Cursor für den Satzanschluss, sofern Feld und Kontext dies erlauben. Ohne bestätigbares Ziel kann der ältere Satz im Tell-Menü landen.
- **Gegenprobe.** Nach dem Testbuild prüft `bash app/scripts/test-dictation-isolated.sh` 36 Fälle. Für `--synthetic-v3` den isolierten Testordner mit den geprüften Kopien angeben. `RapidVoiceProbe` nutzt Parakeet Ultra und je Stimme die drei kürzesten Sätze aus dem früheren v3-Bench (nur noch in der git-Historie). Bei 80 ms Vorlauf war das Folgediktat vor dem Fix in 2 von 6 Fällen wortgleich mit der Einzelprobe, danach in 6 von 6. Großschreibung und Zeichen blieben unbewertet. Alle sechs kamen einzeln mit Abstand im fensterlosen AppKit-Feld an. Nur 3 von 6 trafen die Wortfolge der Vorlage. Kein Beleg für natürliche Stimme, fremde Apps oder andere Plattformen.
- **Nächster Vergleich.** Tell-Verantwortung prüft innerhalb von 48 Stunden nach Freigabe eines Mac-Praxistests zwei direkt aufeinanderfolgende Sätze im selben Feld und nach Feldwechsel. Bleiben Reihenfolge und Satzanschluss ohne Nacharbeit erhalten und wählt die Person beim zweiten gleichartigen Auftrag freiwillig Diktat? Mit 5.8.0 vergleichen, nur Wahl, Zeit bis zum brauchbaren Text und Korrekturbedarf festhalten. Vor einer Übernahme gilt zusätzlich der bestehende Real-Voice-Vergleich.
- Render: `--render-onboarding <ordner>` (4 Schritte + Auto-Weiter + aufgeklappter Notfall-Link, hell und dunkel, Retina).

## 7. Cut-Liste (was bewusst wegfällt)

| Entfernt / Versteckt | Grund |
|---|---|
| 440×560 Menüleisten-Popover | Sprang hoch, schloss nicht sauber bei Klick außerhalb, zu eng für Verlauf & Einstellungen |
| `default` / `chat` / `code` Tech-Badge & bunte Punkte auf der Pill | Unverständlicher Technik-Lärm beim Sprechen |
| Farbige Status-Punkte (`●`) in Onboarding, Einstellungen & Wörterbuch | Visueller Lärm ohne Mehrwert — Status ist ausschließlich Text oder Position |
| Orange AI-Sparkle-Kachel (`✨`) in Gelerntes/Wörterbuch | Generischer KI-Slop ohne Information |
| Endlose 1 800-pt-Einstellungs-Scrollwand | Ersetzt durch 5 Seiten im eigenen ⌘,-Fenster (~1 Viewport je Ansicht) |
| Sidebar mit 7 Einträgen und Gruppe „Einstellungen“ | Genau 4 Einträge (Verlauf, Meetings, Videos, Wörter), Einstellungen im ⌘,-Fenster (D-009) |
| Karte je Verlaufseintrag, Latenz und `App · Zeit · ms` in der Zeile | Dichte rahmenlose Liste nach Tagen, App-Icon statt Name, nur die Uhrzeit |
| Begriffe als Chips neben den Korrekturen (doppelte Begriffe), Sektion „Neural Engine & Sync“ | Eine Wörter-Liste mit `gehört als`, Import/Export und genaueres Erkennen im `…`-Menü |
| Suchfeld im Verlaufs-Kopf, zwei unbeschriftete Kopf-Symbole | Eine Suche über alles (`⌘K`), Kopf-Aktionen im `…`-Menü |
| `73 ms` Latenz-Anzeige auf der Pill | Kein Nutzen im Alltag beim Diktieren (bleibt leise im Verlauf) |
| „Mikrofon warm halten“, „Vokabel-Boosting“, „Daemon-Befehl“ in Haupteinstellungen | Verschwinden; Boosting heißt im Wörter-`…`-Menü „Eigene Wörter genauer erkennen“, das Modell lädt von selbst |
| Doppelte Feedback-Zeilen | Die Sprechblase in der Titelleiste ist in jedem Reiter erreichbar. |

## 8. Lokale Traces (3.3)

Pro Diktat eine Zeile in `latency.jsonl` im lokalen Log-Ordner der App (Datei `0600`), nur Zahlen und Flags, nie Diktat-, Bildschirm- oder Passworttext: `ts`, `audio_s` (0,1 s), `after_keyup_ms`, `stt_ms`, `polish_ms`, `mode`, `raw`, `context`, `stt` (`ane`/`fallback`), `streaming`, `stream_chunks`, `stream_tail_ms`, `mic`, `context_terms` (Anzahl), `snapped` (Anzahl laut Daemon `stats.snapped`), `form` (Kontext-Chamäleon), `form_changed`, `snippet` (Anzahl ersetzter Snippets), `mic_fault` (Audio-Wahrheit).

## 10. Kontext-Chamäleon & Voice-Snippets

- **Chamäleon (`ContextChameleon`, `StyleProfile`):** feste Schalter, kein Prompt, < 1 ms. Einzeiliges Feld (AX `AXTextField`/`AXSearchField`/`AXComboBox`) schlägt jede App: kein Umbruch, kein Schlusspunkt. Chat: einzelner Satz ohne Punkt, „neue Zeile“ bricht um. Mail: Anrede und Gruß (nur als eigener Satz) auf eigene Zeilen. Notiz: „Überschrift X“ → `# X`, „erstens … zweitens“ → nummerierte Liste. Terminal: kein Schlusspunkt. Code und Standard: unverändert. Mitten im vorhandenen Text keine Mail-/Notiz-Zeilen. Inhaltswörter ändern sich nie (Selftest 0 WER).
- **Snippets (`SnippetEngine`, `snippets.json` 0600):** Auslöser ganz und als ganze Wörter (Groß/klein, Satzzeichen, Bindestrich/Leerzeichen/zusammen egal, nie in „Signatur-Datei“), längster zuerst. Allein = nur der Snippet-Text, mitten im Satz = ersetzt mit `Wörtlich`. Platzhalter `{datum}`, `{uhrzeit}`, `{wochentag}`, `{zwischenablage}`, `{auswahl}`. Anlegen: Text markieren, Taste halten, „Speicher das als Snippet …“. Im Passwortfeld nie ersetzt. Datei sync-fähig: stabile ID, `rev` + Geräte-ID, Löschmarker. Öffnen über *Erweitert › Protokolle › Traces öffnen*.

## 9. Direkt an T3 (3.4)

Sprachnachricht an einen offenen T3-Code-Chat statt an den Cursor. Normales Diktat bleibt unverändert: Tab, S und `⌘ Maustaste 3` werden während eines normalen Diktats nie abgefangen.

- **Bedienung:** `⌘ + Maustaste 3` startet (exakter Modifier-Abgleich, `Maustaste 3` allein bleibt Diktieren). Während der T3-Aufnahme: `Maustaste 3` (mit oder ohne `⌘`), rechte Option, `Enter`/Maustaste 4 = stoppen + senden · `Tab` = nächster Chat · `S` = Bildschirmfoto an/aus · `Z`/`⌫`/`⌘Z` = letzte Markierung zurück, `⇧⌘Z` = wieder her (beides verschluckt, geht nie an die App dahinter) · `Esc` = abbrechen (sendet nie). `⌘Tab`/`⌘S` bleiben bei der App.
- **Direkt an letzten Coding-Agent (D-011, ab Werk an, nur Ziel „Zwischenablage“):** Tell merkt sich per `didActivateApplicationNotification` (kein Takt) die zuletzt aktive Coding-Agent-App (T3 Code, Cursor, Claude, Codex, Antigravity, VS Code, Zed, Windsurf, Ghostty, iTerm, Terminal, Warp; Browser und Tell zählen nie). Nach dem App-Shot: Zwischenablage wie bisher (Bild + Text + Kontext), dann App nach vorn (`activate` + `AXFrontmost`), warten bis sie vorne ist (max. 0,8 s), genau ein `⌘V`. Läuft keine oder kommt sie nicht nach vorn: nur Zwischenablage + Hinweis. Auswahl `App-Shot geht an` in Einstellungen › Aufnehmen mit „Zuletzt benutzten KI-Agent“ und Untertitel `Gerade: <App>`.
- **Ziele:** nur lesend aus `~/.t3/userdata/statev2.sqlite` (`mode=ro`, Busy-Timeout 150 ms, ~5 ms): offene Haupt-Chats ohne Subagenten, Delegationen, Kind-Chats, Erledigte und Schlummernde. Der Standard-Haupt-Thread immer zuerst, dann die 4 zuletzt aktiven. Der zuletzt gewählte Chat (`t3LastThreadID`) gilt wieder, solange er offen ist. Chip-Titel ≤ 22 Zeichen, Klammer-Präfix wie `[P1 · Projekt]` fällt weg.
- **Erkennung:** derselbe Weg wie beim Diktat (Parakeet Ultra, Streaming, SpeechGate, Daemon-Politur `raw_mode` mit Bildschirm-Begriffen und Wiederholungsschutz).
- **Kontext-Kopf:** `[Kontext: Safari · "Fenstertitel" (domain)]` vor dem Text (Titel ≤ 80 Zeichen); entfällt bei Passwortfeld/Secure Input und wenn T3 Code selbst vorne ist.
- **Bildschirmfoto:** nur der Bildschirm mit der Maus (`screencapture -x -R`), aufgenommen im Moment von `S` (oder beim Start, wenn standardmäßig an). Ablage unter `<AppSupport>/data/captures/` (`0700`, Dateien `0600`, neueste 20 bleiben). Ohne Freigabe nie ein Systemdialog mitten im Diktat: Text geht ohne Bild. Die Freigabe ist optional (Berechtigungsfenster, eigene Zeile).
- **Senden:** `t3 thread send <id> -` mit der Nachricht über stdin, Frist 15 s. Scheitert es: Nachricht in die Zwischenablage, WAV bleibt gesichert, Text steht im Verlauf, `⌃⌥V` fügt ihn ein.


## iPhone

- Die Tell-Taste bleibt im Sofortstart monochrom. Nur beim Zuhören reagiert der vermilionrote Wellenkern auf den Mikrofonpegel. App und Tastatur teilen die Kapsel mit × links und „Fertig“ rechts. Maximal 60 Bilder pro Sekunde, im Ruhezustand steht die Welle.
- Beim Diktieren ersetzt die Kapsel die Vorschläge. Die Buchstabentasten bleiben bedienbar und an ihrem Platz. Nur die ausdrücklich gewählte Live-Vorschau darf sie verdecken.
- Der Verlauf zeigt Text, Uhrzeit und eine Kopieraktion. Teilen und Löschen sind über Wischen, Kontextmenü und VoiceOver erreichbar. Die Statuspille nennt die Aktion und die verbleibende Bereitschaft.
- Im Onboarding stehen Titel und Anleitungen mittig, Eingaben und längere Texte linksbündig. Die stumme Demo wartet auf „Weiter“.
