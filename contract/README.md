# contract/ (D-017 · S5)

Harter Vertrag zwischen `TellCore` (Swift 6, Mac + iOS), `tell-core-rs` (Rust, Windows + Linux) und `tell-relay-worker/`.
Wer hier etwas ändert, ändert alle Implementierungen im selben PR; die Tests jeder Seite lesen diese Dateien direkt.

| Datei | Inhalt | Geprüft von |
|---|---|---|
| `schema.sql` | `tell.db`: Items + FTS5, Segmente, Notizen, Glossar, Snippets, `changes`-Outbox (Trigger) | `TellDatabaseTests` (byte-gleich eingebettet) |
| `schema-protected.sql` | `tell-protected.db`: Lokal-Profile, keine Outbox, nie im Sync | `TellDatabaseTests` |
| `tsb1.md` + `tsb1-vectors.json` | BIP39, HKDF (`vault_id`, `relay_token`, `bundle_key`, `peer_auth`), gepaddetes `TSB1`, Tresore `dictations-v1` und `profiles-v1` | `ContractVectorTests`, `VaultContractTests`, `tell-desktop/src/sync.rs`, `tell-android-ffi/src/sync/{tsb1,wire}.rs`, `tell-android-ffi/src/profiles.rs` |
| `diff3.md` + `diff3-vectors.json` | Absatz-Merge, Konfliktblöcke | `ContractVectorTests` |
| `sync-merge-vectors.json` | Einträge zusammenführen: letzter Schreiber, Grabsteine, Notizen per diff3, Nachfahren, Lokal-Profile und Diktate bleiben draußen | `SyncMergeContractTests`, `tell-android-ffi/src/sync/merge.rs`, `tell-desktop/src/sync.rs` |
| `learning-vectors.json` | Lernen aus Korrekturen: `extract`, `changedWords`, `learnStrength`, Folgen über den Speicher | `ContractTextTests`, `tell-core-rs/tests/contract.rs` |
| `postprocess-vectors.json` | Nachbearbeitung ganz: Füllwörter, Hybridzahlen, Glossar, Bildschirmbeleg, Kurznamen | `ContractTextTests`, `tell-core-rs/tests/contract.rs` |
| `relay-api.md` | Tell-Relay-HTTP/WebSocket-API | `tell-relay-worker/test`, `TellRelayTransportTests` |
| `events-v1.md` | Tell Webhooks: Envelope `tell.event.v1`, neun abonnierbare Ereignisse plus `webhook.test` (zehn insgesamt), HMAC-Signatur, SSRF-Regeln, Outbox/Retry | `WebhookEngineTests` |
| `open-interfaces-v1.md` | Tell Meeting-Schnittstellen v1.1: REST und Streamable HTTP/MCP, Scopes, Agent-Writeback, Verarbeitungsphasen, iPhone über TellSync | `LocalAPITests`, `MeetingWriteTests`, `MeetingLoopbackTests`, `crossplatform/windows/tests/agent_writeback_mbt.rs`, `crossplatform/linux/tests/agent_writeback.rs` |
| `clips-streaming.md` | **Fehlt / offen:** Streaming-Clip-Upload, siehe unten | – |
| `asr-outcome-v1.json` | Ergebnis einer Erkennung: Status, Schriften je Sprache, Sprachwahl (`auto`, `de`, `de,en`), zweiter Lauf an den Sprechpausen (Schwellen, Schnitte, Wahl) | `TranscriptionResultTests`, `tell-core-rs/src/asr/outcome.rs`, `tell-android-ffi/src/outcome/tests.rs` (Kopie unter `tests/fixtures`) |
| `bip39-english.txt` | BIP39-Wortliste (SHA-256 `2f5eed53…dbda`) | `ContractVectorTests` |
| `tools/embed-schema.sh` | bettet die Schemata in `TellCore` ein | – |
| `tools/gen-tsb1-vectors.mjs` | unabhängige Node-Referenz für die TSB1-Vektoren (nur eingebautes `crypto`) | – |

## Fehlender Vertrag: Clip-Streaming

`contract/clips-streaming.md` existiert nicht, obwohl der Code darauf verweist: `TellCore/Sources/TellClips/ClipStreamUpload.swift` (D-019 E5),
`TellCore/Tests/TellClipsTests/ClipStreamUploadE2ETests.swift` und `docs/tell-meetings.md`. Der Client kennt
`POST /api/clips/stream/init`, `PUT /api/clips/stream/<id>/chunk/<seq>`, `finalize`, `poster` und `DELETE /upload/<id>`.
`clip-worker/src/worker.ts` implementiert davon nur den bisherigen Direkt-Upload (`PUT /upload/:id`, `DELETE /upload/:id`);
antwortet `init` mit 404 oder 405, fällt der Client auf den Direkt-Upload zurück. `ClipStreamUploadE2ETests` prüft den Client
gegen einen lokalen Loopback-Server, nicht gegen den Worker. Offen: den Streaming-Vertrag als Datei mit Testvektoren ergänzen
oder Client und Worker auf den tatsächlich unterstützten Umfang zurückführen.

## Verhaltensvektoren

Alle Texte sind erfunden. `sync-merge-vectors.json` zeigt `payload` lesbar (Objekt oder Glossar-Text), auf dem Draht ist es Base64.
Jede Reihenfolge in `orders` muss denselben Eintrag `expected` ergeben, `null` heißt: nichts kommt herein.

Bekannte Abweichungen, absichtlich nicht in den Vektoren:

- **Eigener Begriff in Großbuchstaben, der auch auf dem Bildschirm steht:** Glossar „LUMA“, gesprochen „luma“. Rust schreibt „LUMA“,
  Swift lässt „luma“ stehen, weil es den Begriff dann für eine Beschriftung hält. Eine Änderung in Swift braucht einen Beleg auf test400.
- **Zahlwörter und Abgleich mit der Live-Vorschau** (`GermanNumberNormalizer`, `GermanHybridNumberRepair` mit Vorschau) gibt es nur in Swift.
- **Dokumente** gleicht der Desktop nicht ab, er überspringt diese Merge-Fälle.
- **Diktat nur aus Leerraum:** Android lehnt es ab, Swift nimmt es an.
