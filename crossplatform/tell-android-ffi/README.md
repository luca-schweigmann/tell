# Tell für Android · JNI-Vertrag

`app.usetell.tell.Native.call` akzeptiert alle Befehle. Die zusätzlichen
Einstiegspunkte `meeting` und `sync` akzeptieren jeweils nur ihre Befehlsgruppe.
Alle Aufrufe sind synchron. Die App führt sie außerhalb des UI-Threads aus und
übergibt als `home` immer `context.noBackupFilesDir.absolutePath`.

Eine laufende Erkennung blockiert nur weitere Erkennungen und `unloadModel`.
Bibliothek, Aufnahme und Sync bleiben währenddessen nutzbar. Ein Meeting, das
gerade transkribiert wird, lässt sich lesen. Löschen und Fortsetzen melden `busy`.

```kotlin
external fun call(home: String, command: String): String
external fun meeting(home: String, command: String): String
external fun sync(home: String, command: String): String
external fun write(id: String, block: ShortArray, count: Int)
external fun unloadModel()
```

Jeder String-Aufruf nimmt ein JSON-Objekt mit `op` an und liefert ein JSON-Objekt.
Ungültige Aufrufe werfen `IllegalStateException` mit einem kurzen Code.
Anfragen, Antworten, QR-Inhalt und Fehler des HTTPS-Clients gehören in kein Log.

## Diktiersprachen und „Nicht verstanden“

`{"op":"setLanguages","languages":"de,en"}` speichert die Sprachen, in denen
diktiert wird. `auto` hebt die Auswahl auf, ein einzelnes `de` bleibt gültig.
Unbekannte Sprachen melden `language` und ändern nichts. `dictation` liefert die
Auswahl als `languages` und alles Wählbare als `languageOptions`. Fehlt der Wert
in älteren Einstellungen, gilt `auto`. Nennt das aktive Profil über den Abgleich
eine eigene Sprache, kommt sie zur Auswahl hinzu.

Für jedes Diktat gelten die Regeln aus `asr-outcome-v1.json`. Eine Kopie liegt
unter `tests/fixtures`. Ein Test vergleicht sie mit `contract/`.

- Passt eine Schrift zu keiner gewählten Sprache, meldet `decode`
  `notUnderstood`. Es entsteht kein Verlaufseintrag und kein Abgleich. Die
  Aufnahme bleibt in `pending`. Ein neuer Versuch gilt mit der dann gewählten
  Sprache. Eine Aufnahme aus Inkognito (`private-…`) verwirft der Kern.
- Enthält eine Aufnahme ab 4 Sekunden weniger als 8 Zeichen je Sekunde, erkennt
  der Kern sie an den Sprechpausen geteilt ein zweites Mal. Scheitert das oder
  bringt es nicht mehr Text, bleibt der erste Text.

Meetings laufen ohne diese Regeln.

## Ein Meeting aufnehmen

1. Die App holt vor dem Start die Einwilligung ein. `consent` ist Pflicht und
   akzeptiert `verbal`, `chat` oder `invitation`. Ein Beispiel für den Start ist
   `{"op":"meetingStart","title":"Planung","consent":"verbal","privacy_profile":"lokal"}`.
   Ohne Titel lautet der Name „Meeting“. Standardprofil ist `lokal`.
2. Die Antwort enthält die `id`. Für jeden Block ruft die App
   `Native.write(id, block, count)` auf. PCM16, mono, 16 kHz, maximal 2.048
   Samples je Aufruf. Der Kern synchronisiert jeden Block mit dem Speicher.
   Diktat und Meeting teilen sich einen Recorder.
3. `{"op":"meetingMark","id":"m","text":"Entscheidung"}` setzt einen Marker an
   der aktuellen Audioposition. `text` ist optional. In allen Beispielen steht
   `m` für die vom Kern gelieferte ID.
4. `meetingPause`, `meetingResume` und `meetingStop` brauchen jeweils nur `id`.
   Nach einem Prozessabbruch erscheint die Aufnahme als `interrupted`. Die App
   kann sie fortsetzen, stoppen oder direkt transkribieren.
5. Für `{"op":"meetingTranscribe","id":"m"}` muss das lokale Parakeet-Modell
   bereitliegen. Der Kern speichert nach jedem Abschnitt von bis zu 30 Sekunden
   das Transkript und die nächste Sampleposition. Eine Pause beendet den
   Abschnitt, sofern auf beiden Seiten mindestens 100 ms Audio bleiben (kürzere
   Reste werden zusammengefasst). Leise Stille ohne Worte wird übersprungen;
   laute Abschnitte ohne Text blockieren spätere Sprache nicht, bleiben im
   Status `stopped` über `partial_text` sichtbar und werden beim nächsten
   Versuch einzeln erneut erkannt. Nach einem Fehler liefert
   `meetingDetail` den gesicherten Stand. Ein erneuter Versuch überspringt
   fertige Abschnitte. Bei `complete` liefert er das gespeicherte Ergebnis.

`{"op":"meetingList"}` liefert `{"meetings":[…]}`, neueste zuerst. Jeder Eintrag
enthält die Felder bis einschließlich `marker_count` des folgenden Beispiels.
`meetingDetail` mit `id` sowie Start, Marker, Pause, Fortsetzen, Stopp und
Transkription liefern das vollständige Objekt. `started` zählt Sekunden seit
der Unix-Epoche. Die übrigen Zeiten beziehen sich auf das aufgenommene Audio.

```json
{
  "id": "m",
  "title": "Planung",
  "started": 1700000000.0,
  "privacy_profile": "lokal",
  "local_only": true,
  "status": "complete",
  "duration_sec": 4.5,
  "segment_count": 1,
  "marker_count": 1,
  "consent": "verbal",
  "segments": [{"index":0,"start":0.0,"end":4.5,"speaker":"room","text":"Ein Test."}],
  "markers": [{"kind":"highlight","t":2.5,"detail":"Entscheidung"}],
  "partial_text": null
}
```

`status` ist `recording`, `paused`, `interrupted`, `stopped` oder `complete`.
Importierte Segmente können `speaker` auslassen. Bei einem Import ist `consent`
für eine lokale Aufnahme `null`. `meetingDelete` mit `id` entfernt nach dem
Stopp auch das lokale Audio und liefert `{}`. Ein empfangener Löschmarker
entfernt das Meeting aus der Liste und lässt lokale Audiodaten bestehen.

## Daten auf dem Gerät

`lokal`, `point` und `kunde` erzwingen `local_only: true`. Eine separate
Sperrdatei schützt die ID auch bei beschädigten oder fehlenden Metadaten.
Das gilt ebenfalls für zugehörige Notizen und Löschmarker. Nur abgeschlossene
Meetings mit `privat` oder `genai` und `local_only: false` können in den Abgleich
gelangen. Die App kann auch `privacyProfile` und `localOnly` übergeben.
Audiodaten und Lernvorschläge bleiben auf dem Gerät, Diktattexte ebenfalls,
solange weder ihr Abgleich noch der Webhook eingeschaltet ist.

## TellSync koppeln

- `syncStatus` liefert `{"paired":false}` oder `paired`, `vault`, `relay`, die
  Schalter `dictations` und `profiles`, `paused` bei Inkognito, `waiting` als Zahl
  wartender Diktate, `last` mit `at`, `uploaded`, `downloaded` und `quarantined` oder `null` sowie
  `cleanup`, solange ein alter Tresor noch zu leeren ist.
- `syncCreate` erstellt einen neuen Tresor. Optional wählt `relay` eine eigene
  HTTPS-Basisadresse. `syncQr` gibt den geheimen Kopplungslink als `{"uri":"…"}`
  zurück. Die App zeigt ihn nur auf ausdrücklichen Wunsch an.
- `syncPreview` akzeptiert unter `uri` einen Kopplungslink oder die zwölf Wörter.
  Es liefert `{"vault":"…","relay":"…"}` ohne Kopplung oder Netzwerkzugriff.
  Nach Bestätigung speichert `syncPair` mit demselben `uri` die Kopplung.
  Beide Einrichtungsbefehle liefern den gekoppelten Status.
- Android Keystore schützt die Kopplung mit AES-GCM. Der Kern bricht bei
  fehlendem Schlüssel ab. `syncDisconnect` entfernt die lokale Kopplung und
  liefert `{"paired":false}`. Verschlüsselte Replikate und Relay bleiben erhalten.

## Änderungen übertragen

`syncRun`, `syncRotate`, `syncErase`, `syncDeliver` und `syncAgentTest` öffnen
HTTPS-Verbindungen, sonst kein Befehl. Die Host-App benötigt dafür
`android.permission.INTERNET`. `{"op":"syncRun"}` gleicht die Bibliothek ab, dazu
Profile und wartende Diktate, wenn ihr Schalter an ist. Die Antwort `{"uploaded":1,"downloaded":2}`
zählt Pakete. Bei unlesbaren Paketen gibt `quarantined` zusätzlich ihre Anzahl an.
Tell merkt sich ihre Namen mit dem Cursor und versucht sie beim nächsten Abgleich erneut.
Solange Pakete fehlen, bleibt der bisherige Schlüssel erhalten. Die App kann den Aufruf nach einem Netzfehler wiederholen.
Bis zur Bestätigung bleiben Name und verschlüsselte Bytes eines unveränderten
Pakets erhalten. Jede Übertragung prüft erneut die lokalen Freigaben. Bei
stehender Verbindung liest der Kern Profil, Status und `.local`-Datei jedes
enthaltenen Meetings noch einmal. Ist eines gesperrt oder geändert, geht kein
Byte des Pakets hinaus, und der Kern packt es neu.

Für Offline-Transport liefert `syncExport` ausstehende Pakete als
`{"blobs":[{"name":"…","data":"…"}],"oversized":0}`. `data` enthält genau ein
TSB1-Blob in Standard-Base64. Der Export bestätigt keine Zustellung.
`syncImport` nimmt `blobs` in derselben Form an und liefert `{"downloaded":1}`.
Passt ein einzelner Datensatz in kein Paket, bleibt er ausstehend.
`oversized` zählt solche Einträge. `syncRun` überträgt die übrigen und meldet
dann `tooLarge`.

Wörter, Aliase, Snippets und Meetings folgen dem Lamport-Zähler und bei
Gleichstand der Geräte-ID. Für parallel geänderte Dokumente und Meetingnotizen
gilt der Absatz-Merge aus [diff3](../../contract/diff3.md).
`syncTexts` liefert `{"texts":[…]}` mit `id`, `title`, `text` und optional
`profile`. Notizen enthalten zusätzlich `meetingID`. Ein vorhandener Eintrag
lässt sich mit `{"op":"syncEditText","key":{"kind":"meetingNote","id":"m/main"},"text":"Neu"}`
bearbeiten. Für Dokumente gilt `kind: "document"`. `syncDeleteText` braucht nur
`key`. Beide liefern `{}`.

## Diktate, Profile und neue Schlüssel

- `syncOptions` setzt `dictations` und `profiles`, beide ab Werk `false`, und
  liefert den Status. Ausschalten verwirft wartende Diktate.
- Profile liegen im Tresor `profiles-v1`. Die höhere `revision` gewinnt, bei
  Gleichstand die Löschung und dann die größere `operation`. Eine Änderung fasst
  höchstens 64.000 Byte. Leere Dateien quittieren, was übertragen ist.
  Empfangene Profile brauchen alle Pflichtfelder aus `DictationProfile` in
  TellCore und bekannte Werte für `sttEngine` und `delivery`. Andere überspringt
  Tell ohne Quittung.
- Diktate gehen als je ein Datensatz mit der Quelle `android` nach
  `dictations-v1`. Die App holt von dort nichts ab.
- `syncRotate` holt den alten Tresor zu Ende, wechselt auf neue Wörter und leert
  die alten Tresore. Misslingt nur das Leeren, wiederholt es `syncRun`.
- `syncErase` schaltet beide Optionen aus und leert die Tresore dieser Kopplung.

## Webhook

- `syncAgentSave` mit `url` legt eine Adresse mit neuem Schlüssel an, beide
  Schalter aus. `syncAgentSet` braucht `dictations` und `meetings`.
  `syncAgentRemove` löscht Adresse und Schlüssel. Alle drei und `syncAgent`
  liefern `{"set":false}` oder `set`, `url`, `dictations`, `meetings`, `paused`,
  `waiting` und `last` mit `at`, `status`, `error`.
- `syncAgentSecret` liefert den Schlüssel als `{"secret":"…"}`. Er liegt nur mit
  dem Android Keystore verschlüsselt auf dem Gerät.
- `syncAgentTest` sendet sofort ein Ereignis ohne Inhalt und liefert `ok` und
  `status`.
- Umschlag, Signatur und Wiederholungen folgen [Tell Events v1](../../contract/events-v1.md).
  Eine Weiterleitung gilt als Fehler. Abgelehnte Adressen melden `https`,
  `private` oder `address`. Tell löst den Namen je Versuch genau einmal auf und
  bricht ab, sobald eine Adresse privat ist. Die Verbindung geht direkt an eine
  der geprüften Adressen, ohne Proxy. SNI, Zertifikatsprüfung und `Host` nennen
  weiter den Namen.

`{"op":"syncDeliver"}` sendet alles Fällige und liefert `{"sent":1,"next":5.0}`.
`next` nennt die Sekunden bis zum nächsten Aufruf, `null` heißt warten auf ein
neues Diktat, Meeting oder das Ende von Inkognito.

Die Warteschlange enthält nur Verweise. Schalter, Inkognito, Text und
Meeting-Profil liest der Kern vor dem Einreihen, vor jedem Versuch und noch
einmal bei stehender Verbindung. Dann muss auch derselbe Eintrag noch in der
Warteschlange stehen: Aus- und Einschalten holt nichts Verworfenes zurück.
Inkognito hält Wartendes ohne Netzverkehr an. Alles andere verwirft es, auch
`"private": true` in `<id>.meta.json` des Diktats.

## Fehler und Prüfung

- `request`, `path`, `pcm`, `session`, `meeting` und `busy` betreffen Eingabe,
  App-Verzeichnis oder Aufnahmezustand.
- Bei `storage`, `model`, `asr`, `empty` und `notUnderstood` den lokalen Stand erneut lesen.
  Vorhandene Aufnahmen bleiben verfügbar.
- Bei `pairing`, `checksum`, `paired`, `unpaired` oder `keystore` den
  Kopplungsstatus prüfen. `replica`, `privacy`, `envelope`, `record` und
  `bundle` melden eine abgelehnte Datei oder Nutzlast.
- Der Transport meldet unter anderem `network`, `relay`, `authorization`,
  `conflict`, `quota`, `rateLimit` und `tooLarge`.

`cargo test --locked` in diesem Paket prüft die [TSB1-Vektoren](../../contract/tsb1-vectors.json),
den Austausch mit dem Desktop-Kern über einen simulierten [Relay](../../contract/relay-api.md),
die Profilgrenzen sowie die Wiederherstellung nach Prozessende. Die Tests
verwenden synthetische Audiodaten und einen lokalen Testdecoder.
