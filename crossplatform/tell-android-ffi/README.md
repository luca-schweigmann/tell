# Tell für Android · JNI-Vertrag

`app.usetell.tell.Native.call` akzeptiert alle Befehle. Die zusätzlichen
Einstiegspunkte `meeting` und `sync` akzeptieren jeweils nur ihre Befehlsgruppe.
Alle Aufrufe sind synchron. Die App führt sie außerhalb des UI-Threads aus und
übergibt als `home` immer `context.noBackupFilesDir.absolutePath`.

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
   das Transkript und die nächste Sampleposition. Nach einem Fehler liefert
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
Audiodaten, Diktatverlauf und Lernvorschläge bleiben auf dem Gerät.

## TellSync koppeln

- `syncStatus` liefert `{"paired":false}` oder `{"paired":true,"vault":"…","relay":"…"}`.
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

Nur `{"op":"syncRun"}` öffnet HTTPS-Verbindungen. Die Host-App benötigt dafür
`android.permission.INTERNET`. Die Antwort `{"uploaded":1,"downloaded":2}`
zählt Pakete. Die App kann den Aufruf nach einem Netzfehler wiederholen.
Bis zur Bestätigung bleiben Name und verschlüsselte Bytes eines unveränderten
Pakets erhalten. Jede Übertragung prüft erneut die lokalen Freigaben.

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

## Fehler und Prüfung

- `request`, `path`, `pcm`, `session`, `meeting` und `busy` betreffen Eingabe,
  App-Verzeichnis oder Aufnahmezustand.
- Bei `storage`, `model`, `asr` und `empty` den lokalen Stand erneut lesen.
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
