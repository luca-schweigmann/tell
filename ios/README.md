# Tell für iPhone

App, Tastatur, geteiltes Framework und Tests, erzeugt mit XcodeGen aus `project.yml`. Bundle-IDs `app.usetell.Tell`,
`.keyboard`; App Group `group.app.usetell.tell`.

| Target | Was es ist |
|---|---|
| `TellShared` (dynamisches Framework) | Einmalig `FluidAudio`, `TellCore`, `TellMeetings` und `TellSync` für App und Tastatur; eingebettet in `Tell.app`, nicht doppelt in `TellKeyboard.appex` |
| `TellIOS` (Produkt `Tell.app`) | Companion-App: Inbox mit Diktaten, Meetings, Wörter (Wörterbuch, Snippets), Suche; Einstellungen als Sheet |
| `TellKeyboard` | `UIInputViewController`: deutsche QWERTZ-Tastatur mit VoiceBar, Diktat ohne App-Wechsel |
| `TellIOSTests` | Swift Testing: Tipp-Engine, Diktat-Undo, Wörterbuch, Apfel-Zustände, Atem, Wellenform, Inbox, Meetings, Suche, Snippets |

`HEXShared/` geht in App und Tastatur. Die App liest den Activity-Payload von Build 5, um eine alte Live Activity beim Öffnen zu beenden.

## Der Apfel ist der Zustand (Fable T1)

| Apfel | Bedeutung | Wo |
|---|---|---|
| Umriss, Tinte 45 % | Tell schläft | Tell-Taste, Einrichtung |
| Gefüllt, Tinte, Pfeil zurückgezogen | Wartet nach dem Antippen auf den ersten Audio-Block | VoiceBar |
| Gefüllt, Vermilion, atmet 1,00–1,06 mit dem geglätteten Pegel | Audio kommt an | VoiceBar |
| Pfeil fliegt durch, Apfel federt | Text ist drin | Tell-Taste nach dem Einfügen |

Tinte ist Elfenbein in der Einrichtungskarte und Labelfarbe auf der Tastatur. `TellMark` (Core Graphics) und `TellMarkGlyph` (SwiftUI) teilen eine Geometrie.

## App (Fable T2)

- **Inbox:** Diktate und gesicherte Aufnahmen nach Tagen. Wischen zum Kopieren, Umwandeln oder Löschen.
  Fehlt Tastatur, voller Zugriff, Mikrofon oder Sprachmodell, zeigt die Inbox den nächsten Schritt.
- **Meetings:** liest `meetings.json` aus der App Group (vom Mac; der Abgleich fehlt noch).
- **Wörter:** eine Liste mit „gehört als“, Tipp auf ein Wort legt eine Schreibweise an; Snippets in `snippets.json`.
- **Suche:** reine Treffer über Inbox, Meetings, Wörter (D-006, keine Antworten).

## Tests

```sh
cd ios
xcodegen generate
xcodebuild -project TellIOS.xcodeproj -scheme TellIOS \
  -destination 'platform=iOS Simulator,name=iPhone 16 Pro' -derivedDataPath .build/gate \
  -parallel-testing-enabled NO -collect-test-diagnostics never -test-timeouts-enabled YES \
  -default-test-execution-time-allowance 60 -maximum-test-execution-time-allowance 60 \
  -testLanguage en -testRegion US -only-testing:TellIOSTests test
node --test scripts/test-*.mjs
```

Für das eingerichtete QA Lab erzwingt `scripts/run-tell-qa-lab.sh --simulator --strict` genau einen Versuch je Test. Ausgelassene Tests ergeben `NOT_VERIFIED` und Exit 1. Das gilt auch für Fälle, die ein echtes Gerät brauchen.

## Tipp-Craft (nach Hex)

| Was | Wie | Wo |
|---|---|---|
| Rollover | Jede noch gehaltene Taste tippt, sobald die nächste runtergeht, in Reihenfolge; auch eine gehaltene Leertaste und ein offenes Akzent-Menü | `RolloverQueue` |
| Shift halten | Großbuchstaben, solange Shift gedrückt ist, danach wieder klein | `KeyboardEngine.shiftDown/Up` |
| Delete-Slide | Löschen halten und nach links ziehen: wortweise weg, zurückziehen holt Wörter zurück; pro Wort ein fester Haptik-Tick, die Leiste zeigt die Wörter durchgestrichen | `DeleteSlide` |
| Leertasten-Trackpad | Tick pro Schritt, ein Anschlag am Textende, Bewegung in UTF-16-Einheiten (Emoji und „ü“ als ein Zeichen) | `KeyboardEngine.utf16Offset` |
| Langdruck | a→ä, o→ö, u→ü, s→ß; Punkt-Taste neben Leerzeichen mit , ? ! … : ; | `KeyboardLayout` |
| Diktat-Undo | Nach jedem Diktat 8 s „Rückgängig“ in der Leiste; nimmt nur genau das Diktat zurück, sonst nichts | `DictationUndo` (Hex, MIT) |
| Wortleiste | Drei Slots, das Beste in der Mitte: Wörterbuch zuerst, dann `UITextChecker` (de_DE); gleiche Höhe wie die Aufnahme-Leiste | `Suggester` |
| Wörterbuch-Korrektur | Leertaste schreibt kleingetippte Wörterbuch-Begriffe richtig („github“ → „GitHub“), „github“ steht danach zum Zurücknehmen in der Leiste | `KeyboardEngine.space` |
| Tell-Logo | Kein roter Punkt (D-008): Apfel grau und still bis zum ersten echten Audio-Block, dann rot und atmend | `TellMarkView` |
| Haptik | Eine vorgewärmte `CHHapticEngine` (Reset/Stopp-Handler, UIKit-Ersatz im Simulator, ohne Taptic Engine und im Stromsparmodus), keine Generatoren pro Taste. Sechs Signaturen: Buchstabe (knackig), Funktion (satt), Leerzeichen/Return (warm), Ratsche (Delete-Slide, Trackpad, Akzente; mit dem Tempo), „Tell hört zu“ erst mit dem ersten echten Audio-Block (D-008), Pfeil-Treffer (Abschuss + Treffer 55 ms später, synchron zur Apfel-Animation) | `HapticSignature`, `TellHaptics` |
| Deutscher Treffer-Bias | Auf der Linie zwischen zwei Buchstaben gewinnt der im Deutschen wahrscheinlichere (sch, ck, qu, für …); Bigramme aus dem Kernwortschatz, Linie höchstens 18 % verschoben, Tastenmitte tippt immer die Taste | `GermanHitBias`, `GermanLexicon` |
| 123-Quick-Slide | 123 runter, Zahlen sind sofort da, auf `?` `!` `@` `€` `:` ziehen und loslassen: Zeichen tippt, zurück zu ABC; kurzer Tipp schaltet nur um | `PageQuickSlide` |
| Satzzeichen ans Wort | Nach Tells eigenem Leerzeichen (Wortleiste, Gleiten, Snippet, Diktat) rücken `. , ? ! : ;` ans Wort, mit Leerzeichen danach; ein von Hand getipptes Leerzeichen bleibt | `KeyboardEngine.smartPunctuation` |
| Einhand | 123 halten: Links, Voll, Rechts (82 % Breite, Pfeil im freien Rand zurück); auch in der App unter Tastatur, gespeichert in `TellSettings.oneHanded` | `KeyboardLayout.keys(oneHanded:)` |
| Snippets in der Leiste | Ohne getipptes Wort zeigt die Leiste die Snippets als ruhige Pillen, ein Tipp fügt den Text ein | `SnippetBook.quickPicks` |
| Gleiten | Ein Finger, ohne Absetzen über mindestens 1,15 Tastenbreiten und zwei Buchstaben: feine Vermilion-Spur, beim Loslassen das Wort mit Leerzeichen, Alternativen in der Leiste, Löschen nimmt es ganz zurück. Ein zweiter Finger sperrt das Gleiten (Rollover bleibt Tippen) | `GermanSwipeDecoder`, `SwipeGate` |

Schreibweisen („Gehört → Geschrieben“) liegen in `glossary.json`. Sie gelten beim
Tippen und Diktieren und werden mit dem Wörterbuch abgeglichen.

**Screenshots ohne synthetische Taps:** Im Simulator öffnet `--snap-state <szene>` einen festen Zustand, zum
Beispiel `ready`, `recording`, `build13-verlauf-light`, `build13-meetings`, `settings-start`, `onboarding-speak`
oder `recording-tour`. Die Szenen stehen in `DictationController+LaunchFixtures.swift`, `TellBuild13Fixtures.swift`,
`SettingsComponents.swift` und `OnboardingProgress.swift`.

**App-Icon:** `swift scripts/make-ios-icon.swift HEXMobile/Assets.xcassets/AppIcon.appiconset/icon-1024.png`
(vollflächig, ohne Alpha; iOS rundet selbst).

## TestFlight

App Store Connect: Tell My Mac (`6840612391`), interne TestFlight-Gruppe „Intern“.
iPhone mit iOS 26 oder neuer. Der Einladungslink für interne Tester kommt per E-Mail.

## Wie das Diktat in der Tastatur funktioniert

Bei aktivem Bereit-Modus nimmt die App über ihre gemischte Audio-Session auf.
Sonst nutzt die Tastatur mit Vollzugriff und Mikrofonfreigabe eine lokale Seite im
`WKWebView`. Die Seite kann vorab die verfügbaren Eingänge abfragen. Erst beim
Drücken der Tell-Taste öffnet sie das Mikrofon über `getUserMedia`.

Bei beendeter App öffnet WebKit das Mikrofon mit `play-and-record`. Läuft bereits
Musik, übernimmt Tell vorher den Audiofokus mit einer eigenen Wiedergabesitzung.
Nur so erhielt der lokale Testplayer auf dem iPhone 13 zuverlässig
`ended + shouldResume`. Mischen, Absenken und eine erst nachträglich aktivierte
Sitzung reichten im Gerätetest nicht aus. Im Bereit-Modus läuft die Musik weiter.

Diese Übernahme kostet rund 750 ms: `setActive` wartet, bis iOS den Player ausgeblendet
hat. Gemessen auf dem iPhone 13 (iOS 27.2.1): Chat-Modi und WebKit allein unterbrechen ohne
Ausblenden, der Player bekommt dann kein `shouldResume`. Alle Wege mit `shouldResume` blenden
gleich lang aus (`playback` mit `default`, `spokenAudio`, `moviePlayback`, `shortFormVideo`,
`longFormAudio`-Policy sowie `soloAmbient`). Die Musik kommt nach jedem Diktat zurück, eine
Einstellung „Musik bleibt pausiert“ gibt es nicht mehr.

iOS stellt WebKits `getUserMedia` hinter unsere Aktivierung. Deshalb startet die Seite 30 ms
nach `setActive` parallel (`TellAudio.pageDelay`): Ihr Aufbau verschwindet im Ausblenden, das
Mikrofon öffnet rund 140 ms danach. Erster Ton ab Tastendruck: 941 bis 1150 ms statt 1159 bis
1265 ms seriell. Der Probe-Log zeigt jede Phase (`cold start over music: queue read active`,
`cold start page`, danach `first audio … (script, devices, getUserMedia, …)`). Das Worklet-Modul
lädt währenddessen; sein 200-ms-Budget zählt erst, wenn der Graph es braucht. Sonst fiel die
Seite nach einem Musikstart auf `ScriptProcessor` zurück und hielt danach kein Mikro mehr.

Ein `AudioWorklet` liefert den ersten Block und den ersten Block mit messbarem
Signal sofort. Dazwischen und danach bündelt es bis zu 1.024 Samples pro Nachricht.
Der erste Block kann noch Stille enthalten. Wenn das Worklet nicht lädt,
verarbeitet ein `ScriptProcessor` dieselbe Mikrofonspur.

Beim Stopp liefert das Worklet den Rest des letzten Blocks. Die Seite trennt
die Audioknoten und stoppt alle Mikrofonspuren, bevor sie `stopped` meldet.
Sobald `stopped` da ist, gibt Tell den Fokus sofort mit `notifyOthersOnDeactivation`
zurück, ohne auf das Pausieren des `AudioContext` oder einen Timeout zu warten.
Nur ein bestätigter, pausierter `AudioContext` samt geladenem Modul bleibt für das
nächste Diktat erhalten. Über die Fortsetzung entscheidet der Player.
Für den Gerätetest zählen seine Unterbrechungen und Neustarts. Auch WebKits
eigene Sitzung kann `isOtherAudioPlaying` auslösen.

Mikro offen halten (`KeyboardMicHold`): Ist Sofortstart an, hält die Tastatur nach einem
mit Fertig oder Loslassen beendeten Diktat die Mikrofonspur der Seite 60 s offen. Das nächste
Diktat überspringt dann `getUserMedia`. Das gilt nie, wenn beim Start andere Wiedergabe lief
(sie bliebe unterbrochen), bei Bluetooth (Kopfhörer blieben im Telefonmodus), im Stromsparmodus
und ohne Leiste der vollen Tastatur. Die Leiste zeigt „Mikro offen · Schließt in 42 s“ mit
Rückgängig und ✕, dazu iOS' orangen Punkt. Es endet mit ✕, Tippen, Ausblenden der Tastatur,
Speicherwarnung, Stummschalten oder Ende der Spur durch iOS und nach Ablauf der Zeit. Die
App kann die Tastatur nicht öffnen und nimmt im Hintergrund nichts auf. Länger als die
sichtbare Tastatur hält also nur der Bereit-Modus der App.

Messpunkte im Tastatur-Log: `first audio … ms after touch-down` (mit Stufe `held microphone`
statt `getUserMedia`, wenn das offene Mikro genutzt wurde), `transcribed in … s` und
`inserted … ms after release`.

Bei kurzen Unterbrechungen versucht die Seite, das Mikrofon im selben Diktat
wieder zu öffnen. Beim Ausblenden der Tastatur bleibt bereits aufgenommenes
Audio zur Verarbeitung erhalten.

Für die erste Aufnahme müssen noch 32 MiB Prozessspeicher frei sein, bei wiederverwendeter
Webansicht 24 MiB. Null freie Bytes gelten nur im Simulator als unbegrenzt. In kleinen
Tastaturprozessen übernimmt Apple Speech die Erkennung. Für den lokalen Modellstart
prüft Tell das Prozesslimit und den freien Speicher. Cohere Nano braucht zusätzlich
ein geeignetes Gerät und den vollständigen vorkompilierten Cache in der App Group.

## Kein Diktat geht verloren

- Jede Aufnahme liegt in der App Group unter `Recordings/` (`RecordingVault`), nicht im Temp-Ordner.
- Erkannter Text geht zuerst in `dictations.json` (`DictationHistory`, letzte 50), erst danach wird
  die WAV gelöscht (`SafeHandoff`). Kann der Verlauf nicht geschrieben werden, bleibt die WAV.
- Scheitert die Erkennung (Modell fehlt, nichts erkannt, Fehler), bleibt die Aufnahme liegen. Die
  App zeigt sie als „gesicherte Aufnahmen“ mit Umwandeln; der Text landet im Testfeld.
- Gelöscht wird ohne Text nur bei ✕ und bei Antippern unter 0,3 s.
- Endet die Tastatur, bevor der Text eingefügt ist, hält sie ihn 10 Minuten als „Diktat einfügen“.

## Wächter während der Aufnahme (`CaptureWatchdog`)

- **Nur Nullen** 2,5 s lang (stummes oder verweigertes Mikrofon; ein stiller Raum ist nie exakt 0):
  die VoiceBar zeigt „Kein Ton vom Mikrofon“ statt des Pegels.
- **Keine Audioblöcke** 1,5 s lang: Die VoiceBar zeigt „Aufnahme unterbrochen“. Bleibt der Stream
  weitere 2,5 s aus, gibt Tell das Mikrofon frei und sichert die bisherige Aufnahme.
- Eine Audio-Unterbrechung, ein beendeter Mikrofon-Track oder ein App-Wechsel gibt das Mikrofon sofort frei.

## Tastatur

- Apple-Layout Deutsch: `qwertzuiopü`, `asdfghjklöä`, `yxcvbnm`; Seiten 123 und #+=; Globus nur,
  wenn iOS ihn verlangt (`needsInputModeSwitchKey`).
- Langdruck (0,36 s) für Akzente, `ß` auf s, `ẞ` in Großschrift, „ “ auf ", ?, ! und … auf Punkt.
- Ballon über der Taste, Rollover beim schnellen Tippen, Umschalt einmal oder doppelt für Feststellen.
- Großschreibung am Satzanfang, Doppel-Leerzeichen setzt Punkt, Leerzeichen auf 123 springt zurück.
- Leertaste 0,35 s halten: Trackpad, Cursor mit geschwindigkeitsabhängiger Verstärkung (wie Hex,
  bisher nur horizontal).
- Löschen: sofort ein Zeichen, Wiederholung nach 0,36 s, später zwei Zeichen, dann ganze Wörter.
  Halten und nach links ziehen löscht Wort für Wort, zurückziehen holt sie zurück.
- Haptik und Tastenklick (brauchen vollen Zugriff), hell und dunkel auf dem Tastatur-Glas des Systems.

## Wörterbuch und Mac

Auf dem Mac unter Datenschutz → Geräte-Sync den Tresor in iCloud Drive anlegen.
Auf dem iPhone unter Einstellungen › Geräte denselben Ordner und dieselbe
Passphrase verwenden. TellSync gleicht Begriffe und Schreibweisen Ende-zu-Ende
verschlüsselt ab. Die iPhone-Tastatur liest das Ergebnis aus der App Group.
Apple Speech erkennt das Diktat. TellCore wendet anschließend das Wörterbuch an,
entfernt Zögerlaute und kürzt Stotter-Schleifen.

## Simulator

Echte Aufnahme, Musik und AirPods prüft nur das iPhone.

## Gerätetest (Luca)

1. Tell beenden und in Nachrichten diktieren. Die Tastatur protokolliert die Zeit bis zum ersten Audioblock.
2. Diktat abschließen, abbrechen und während der Aufnahme zu einer anderen App wechseln.
   Der iOS-Mikrofonindikator soll nach jeder Variante ausgehen. Nach dem App-Wechsel soll die Inbox das Audio behalten.
3. T3 oder WhatsApp anschließend direkt aufnehmen lassen. Bei laufender Musik zwei Diktate und einen Abbruch prüfen.
   Im Bereit-Modus soll sie durchlaufen, bei beendeter App nach jedem Stopp wieder einsetzen.
