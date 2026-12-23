# contract/ (D-017 · S5)

Harter Vertrag zwischen `TellCore` (Swift 6, Mac + iOS), `tell-core-rs` (Rust, Windows + Linux) und `tell-relay-worker/`.
Wer hier etwas ändert, ändert alle Implementierungen im selben PR; die Tests jeder Seite lesen diese Dateien direkt.

| Datei | Inhalt | Geprüft von |
|---|---|---|
| `schema.sql` | `tell.db`: Items + FTS5, Segmente, Notizen, Glossar, Snippets, `changes`-Outbox (Trigger) | `TellDatabaseTests` (byte-gleich eingebettet) |
| `schema-protected.sql` | `tell-protected.db`: Lokal-Profile, keine Outbox, nie im Sync | `TellDatabaseTests` |
| `tsb1.md` + `tsb1-vectors.json` | BIP39, HKDF (`vault_id`, `relay_token`, `bundle_key`, `peer_auth`), gepaddetes `TSB1`, Tresore `dictations-v1` und `profiles-v1` | `ContractVectorTests`, `VaultContractTests`, `windows/src/sync.rs` |
| `diff3.md` + `diff3-vectors.json` | Absatz-Merge, Konfliktblöcke | `ContractVectorTests` |
| `relay-api.md` | Tell-Relay-HTTP/WebSocket-API | `tell-relay-worker/test`, `TellRelayTransportTests` |
| `events-v1.md` | Tell Webhooks: Envelope `tell.event.v1`, fünf Ereignisse, HMAC-Signatur, SSRF-Regeln, Outbox/Retry | `WebhookEngineTests` |
| `bip39-english.txt` | BIP39-Wortliste (SHA-256 `2f5eed53…dbda`) | `ContractVectorTests` |
| `tools/embed-schema.sh` | bettet die Schemata in `TellCore` ein | – |
| `tools/gen-tsb1-vectors.mjs` | unabhängige Node-Referenz für die TSB1-Vektoren (nur eingebautes `crypto`) | – |
