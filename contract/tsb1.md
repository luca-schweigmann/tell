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
