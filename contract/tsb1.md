# TSB1 · Schlüssel und Blob-Format (D-017 · S2)

Ein Format für alle Transporte (Tell Relay, Bonjour-LAN, BYO S3/R2/WebDAV/Ordner). Swift: `TellCore/Sources/TellSync/SyncKey.swift`,
`TellSync.swift` (`SyncEnvelope`). Vektoren: `tsb1-vectors.json` (erzeugt von der unabhängigen Node-Referenz
`tools/gen-tsb1-vectors.mjs`; Swift-Tests prüfen jede Zeile).

## Wurzel und Pairing

- `root` = 16 Byte Zufall (128 bit).
- 12 Wörter = BIP39 Englisch (`bip39-english.txt`, SHA-256 `2f5eed53…dbda`): `root` ‖ erste 4 bit von `SHA-256(root)`,
  in 12 × 11 bit. Eingabe tolerant: Groß/klein egal, Trenner Leerzeichen/Bindestrich/Komma/Zeile, eindeutiges
  4-Buchstaben-Präfix genügt. Prüfsumme ist Pflicht.
- QR-Code: `tell-sync://v1/<w1>-<w2>-…-<w12>`, optional `?relay=<https-URL>` für einen eigenen Relay.
- „Sync-Key wechseln“ = neue Wurzel, neuer Tresor, alle Einträge als Snapshot neu geschrieben; alter Tresor wird geleert.

## Ableitung (HKDF-SHA256, IKM = root, Salz = UTF-8 `tell-sync/v2`)

| Name | `info` (UTF-8) | Länge | Verwendung |
|---|---|---|---|
| `vault_id` | `vault-id` | 16 | lowercase Hex (32 Zeichen), öffentlich für den Relay |
| `relay_token` | `relay-token` | 32 | lowercase Hex (64 Zeichen) als `Authorization: Bearer` |
| `relay_token_sha256` | – | 32 | `hex(SHA-256(UTF-8(relay_token)))`, nur das speichert der Server |
| `bundle_key` | `bundle-key` | 32 | AES-256-GCM-Schlüssel der Blobs |
| `peer_auth` | `peer-auth` | 32 | HMAC-/HKDF-Schlüssel des Bonjour-Handshakes |
| `replica` | `replica` | 32 | nur lokal: versiegelte Replikat-Datei |

## Blob

```
offset  0  "TSB1"                    4 Byte
offset  4  blob_id                  16 Byte Zufall
offset 20  nonce                    12 Byte Zufall
offset 32  ciphertext               = Länge des gepaddeten Klartexts
end        tag                      16 Byte
AAD        "TSB1" ‖ blob_id ‖ UTF-8(vault_id)
Klartext   u32be(len(payload)) ‖ payload ‖ 0x00 … bis zur Eimergröße
Eimer      L = 4 + len(payload); L ≤ 65 536 → nächste Zweierpotenz ≥ L (mindestens 512); sonst Vielfaches von 65 536
```

- Öffnen prüft: Magic, Mindestgröße 48 + 512, Tag, Eimergröße passt exakt zur Länge, Padding nur Nullen.
- Größtes Blob: 8 MiB (`8 388 608` Byte). Blob-Name: `^[0-9a-f]{32}\.tsb$`, 128 bit Zufall, unabhängig von `blob_id`.

## Nutzlast (JSON, `sortedKeys`)

`ChangeBundle { id, device, records: [SyncRecord], snapshot?: { covers: [name], parts: [name] } }`

`SyncRecord { key: {kind, id}, version: {counter, device}, payload?: base64, profile?, op, at?, base?: {version, text}, ancestry?: [version] }`

- `kind`: `meeting`, `meetingNote`, `glossaryTerm`, `glossaryAlias`, `snippet`, `document`. Profile `point`/`kunde` werden beim Öffnen abgelehnt.
  `meeting` (seit D-019): `{id, title, started, profile, segments: [{index, start, end, speaker?, text}], meta?}`, letzte Fassung gewinnt;
  seine Notizen laufen als `meetingNote` mit `id = <meeting>/<note>`. Clients vor D-019 kennen `meeting` nicht und lehnen solche Bündel ab.
- Konflikt je Eintrag: höhere `version` (Lamport-Zähler, dann Geräte-ID) gewinnt. `meetingNote`/`document`: wenn keine
  Fassung in der `ancestry` der anderen steht → Absatz-diff3 (`diff3.md`) mit der älteren der beiden `base`.
  Zusammengeführter Eintrag: `version = {hi.counter + 1, "merge:" + hex(SHA-256("<lo>|<hi>"))[0..12]}`.
- Snapshot: ersetzt alle Blobs in `covers`, sobald alle `parts` vorliegen. Grabsteine leben 180 Tage (`at`); wer länger
  nicht empfangen hat, baut sein Replikat aus dem Spiegel neu auf.

> Die JSON-Nutzlast ist nicht Teil der Byte-Vektoren (JSON-Serialisierung unterscheidet sich je Sprache). Die Vektoren
> legen Schlüsselableitung, BIP39, Padding und Verschlüsselung fest; Merge-Verhalten legt `diff3-vectors.json` fest.

## Optionaler Diktat-Tresor

`syncDictations` ist auf jedem Gerät anfangs aus. Ein gekoppeltes Gerät darf bei aktiver Freigabe
neue Standard-Diktate als Text über das Relay übertragen. Es gibt keinen rückwirkenden Export des Verlaufs.
Meetings verwenden weiterhin den bisherigen Tresor.

Ältere Swift- und Rust-Decoder lehnen ein ganzes Bündel ab, sobald sie einen unbekannten `kind` lesen.
Deshalb darf `dictation` ausschließlich in einen getrennten Tresor. Seine Wurzel sind die 16 Bytes aus
HKDF-SHA256 mit der gekoppelten Wurzel als IKM, Salz `tell-sync/v2` und Info `dictations-v1` in UTF-8.
Aus dieser Wurzel folgen wie oben Tresor-ID, Authentifizierung und Verschlüsselung. Pairing, TSB1-Hülle
und Haupttresor bleiben unverändert. Ein alter Client sieht bei der Synchronisation keine Diktat-Blobs.
Die Trennung ist eine Versionsgrenze. Wer die Kopplungswörter hat, kann beide Schlüssel ableiten.

Jeder Blob enthält genau einen unveränderlichen Eintrag. `key.kind` ist `dictation`, `key.id` die
UUID in Großbuchstaben. `op` und die Bündel-ID entsprechen dieser UUID. `version.counter` ist 1.
`profile`, `base` und `ancestry` fehlen. `payload` enthält als Base64 kodiertes UTF-8-JSON mit genau vier Feldern.

```json
{"id":"91CFDC93-F418-47D5-A78F-F88694EF296C","text":"Termin vereinbaren","createdAt":1797757200,"sourceDevice":"iPhone"}
```

`createdAt` zählt Unix-Sekunden. `sourceDevice` ist `iPhone`, `mac` oder `android`, Groß- und Kleinschreibung zählt.
Derselbe Wert steht in `version.device` und im `device` des Bündels. Der Text umfasst höchstens 512 000 UTF-8-Bytes. Audio, Rohfassung, Dateipfade, App-IDs und zusätzliche Nutzfelder sind ausgeschlossen.
Das Relay erhält gepaddete, verschlüsselte Blobs. Zeitpunkt, Größe, Anzahl und Tresor-ID bleiben sichtbar.

Der Mac importiert Texte jeder bekannten Quelle außer `mac` anhand der UUID genau einmal. Die Importquittung bleibt nach lokaler Löschung
erhalten. Das Abschalten stoppt die Übertragung. Es löscht weder bereits zugestellte Kopien noch Relay-Blobs.
Schlüsselwechsel und „Vom Relay löschen“ erfassen beide Tresore. Der Diktat-Tresor hat keine Snapshots
oder geräteübergreifenden Löschmarkierungen.

### Neue Quellen und Vorwärtskompatibilität

Ein Empfänger teilt jeden Blob in genau eine von drei Gruppen ein. `vaults.dictations.cases` in `tsb1-vectors.json`
enthält für jede Gruppe Beispiele (`accept`, `wait`, `reject`).

- **Annehmen:** Alle Regeln erfüllt, Quelle bekannt. Der Cursor rückt erst nach dem dauerhaften Import vor.
- **Warten:** Der Blob lässt sich öffnen und erfüllt alle Regeln, nur die nicht leere Quelle ist unbekannt. Der Empfänger
  merkt sich den Blob-Namen dauerhaft, bevor der Cursor vorrückt, und prüft ihn bei jedem Abruf erneut. Nach einem
  Update, das die Quelle kennt, folgt der Import. Der Name entfällt erst, wenn der Blob angenommen, abgelehnt oder
  im Relay gelöscht ist.
- **Ablehnen:** Nicht zu öffnen oder eine andere Regel verletzt. Der Cursor rückt vor, der Blob wird nicht erneut gelesen.

Swift-Empfänger vor dieser Fassung kennen nur `iPhone` und `mac`. Sie lehnen jede andere Quelle ab und rücken den Cursor
trotzdem vor. Ein späteres Update holt diese Diktate nicht nach. Ein Client darf deshalb erst mit der Quelle `android` senden,
wenn alle Macs im Tresor diese Fassung haben. Dieselbe Reihenfolge gilt für jede weitere Quelle, solange Empfänger ohne die
Gruppe „Warten“ im Einsatz sind.

Windows und Linux lesen den Diktat-Tresor nicht. Ihre Cursor gelten nur für den Haupttresor.

## Optionaler Profil-Tresor

Diktierprofile laufen in einem eigenen Tresor mit eigener Freigabe je Gerät, anfangs aus. Seine Wurzel entsteht wie beim
Diktat-Tresor, mit Info `profiles-v1`. Swift: `ProfileSync.swift`. Windows und Linux gleichen Profile nicht ab.

Die Nutzlast des TSB1-Umschlags ist eine einzelne Änderung als UTF-8-JSON, ohne `ChangeBundle` und ohne `SyncRecord`.

```json
{"id":"5E3C8B1A-6E0B-4B52-9D0E-0B7B6C1D2E3F","operation":"00000000-0000-4000-8000-000000000001","revision":1,"profile":{"bundleIDs":[],"delivery":"pasteAndCopy","domains":["example.org"],"fillersOff":true,"formatting":true,"id":"5E3C8B1A-6E0B-4B52-9D0E-0B7B6C1D2E3F","language":"de","name":"Deutsch","sttEngine":"standard","vocabularySet":[]}}
```

- `id` benennt das Profil, `operation` diese eine Änderung. Beide sind UUIDs in Großbuchstaben.
- `revision` ist eine ganze Zahl von 1 bis 2⁶⁴ − 2. Eine lokale Änderung schreibt die gespeicherte Revision plus 1.
- `profile` fehlt bei einer Löschung. Sonst gilt `profile.id` = `id`, `name` enthält mehr als Leerraum und alle Felder des
  Beispiels sind Pflicht. `hotkey` (ganze Zahl) ist optional.
- `sttEngine`: `standard`, `parakeet`, `cohere`, `appleSpeech`. `delivery`: `pasteAndCopy`, `clipboardOnly`, `webhookEvent`,
  `localCommand`. Pfad und Freigabe eines lokalen Programms bleiben auf dem Mac.

**Konflikt je `id`:** Die höhere `revision` gewinnt immer, auch gegen eine ältere Löschung. Bei gleicher Revision gewinnt die
Löschung, sonst die größere `operation` im Zeichenvergleich. Die Reihenfolge der Zustellung ändert das Ergebnis nicht. Ein
unterlegener oder doppelter Blob bleibt ohne Wirkung. Löschungen bleiben als Änderung gespeichert.

**Größen:** Eine Änderung umfasst höchstens 64 000 Bytes JSON vor dem Padding. Leere Nutzlasten (0 Byte) sind ungültig.
Quittungen sind lokale Dateien mit 0 Byte, benannt nach der `operation` und getrennt je Tresor und Relay. Allein ihr
Vorhandensein zählt: Eine quittierte Änderung wird nicht erneut hochgeladen. Quittungen verlassen das Gerät nie.

Ungültige Änderungen werden übersprungen und erhalten keine Quittung, der Cursor rückt vor. Das gilt auch für unbekannte Werte
in `sttEngine` und `delivery`: Der Profil-Tresor kennt die Gruppe „Warten“ nicht. Neue Werte brauchen deshalb zuerst
aktualisierte Empfänger. Der Profil-Tresor hat keine Snapshots.

`vaults.profiles.cases` in `tsb1-vectors.json` nennt je Fall die Änderungen und den Index des Gewinners.
