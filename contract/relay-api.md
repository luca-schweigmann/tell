# Tell Relay API v1 (D-017 · S1)

Zero-Knowledge-Briefkasten für `TSB1`-Blobs. Der Server sieht nur `vault_id`, zufällige Blob-Namen, Größen,
Zeitpunkte und IP-Adressen. Der Worker terminiert TLS und hasht den Bearer-Token mit SHA-256. Er leitet nur den Hash in einem internen Header an das VaultDO weiter. Der Klartext-Token wird weder protokolliert noch gespeichert. Bundle-Key und Klartextinhalte bleiben beim Client.
Gleicher Vertrag für Swift (`TellRelayTransport`), Rust (`tell-core-rs`) und den Worker (`tell-relay-worker/`).

## Bezeichner

| Feld | Format |
|---|---|
| `vault_id` | `^[0-9a-f]{32}$` (HKDF, siehe `tsb1.md`) |
| Blob-Name | `^[0-9a-f]{32}\.tsb$` (128 bit Zufall) |
| `relay_token` | `^[0-9a-f]{64}$` (HKDF, siehe `tsb1.md`), nur im `Authorization`-Kopf |
| Cursor | dezimale Sequenznummer als String (`"0"` = Anfang); streng monoton pro Tresor |

## Authentifizierung

- Jeder Aufruf unter `/v1/vault/:id/…` braucht `Authorization: Bearer <relay_token>`.
- Der Server rechnet `token_sha256 = hex(SHA-256(UTF-8(relay_token)))` und speichert nur diesen Wert.
- Erster authentifizierter Aufruf auf einen unbekannten Tresor legt ihn an und bindet `token_sha256` (TOFU).
  Danach muss jeder Aufruf denselben Hash liefern (konstante Zeit vergleichen).
- Fehlender oder falsch geformter Kopf: `401 {"error":"unauthorized"}`. Falscher Token für bestehenden Tresor:
  `403 {"error":"forbidden"}`.
- Ungültige `vault_id` oder Blob-Name: `400 {"error":"bad_request"}`.

## Endpunkte

### `GET /v1/health`
`200 ok` (ohne Auth).

### `GET /v1/vault/:id/blobs?after=<cursor>&limit=<n>`
- `after` fehlt = `"0"`. `limit` 1…1000, Standard 500.
- Antwort `200`:
  ```json
  {"items":[{"name":"<32hex>.tsb","size":1104,"seq":"7"}],"next":"7","more":false}
  ```
- `items` aufsteigend nach `seq`, nur Blobs mit `seq > after`, gelöschte erscheinen nie.
- `next` = `seq` des letzten Eintrags (oder `after`, wenn leer). `more` = es gibt weitere Einträge nach `next`.
- Client speichert `next` dauerhaft und fragt beim nächsten Mal `after=next`.

### `GET /v1/vault/:id/blobs/:name`
`200` mit `application/octet-stream` (genau die hochgeladenen Bytes) oder `404 {"error":"not_found"}`.

### `PUT /v1/vault/:id/blobs/:name`
- Körper: das gepaddete `TSB1`-Blob.
- Prüfungen: Größe ≤ `8 388 608` Byte (`413 {"error":"too_large"}`), beginnt mit `TSB1` und ≥ 48 Byte
  (`400 {"error":"bad_blob"}`), Tresor-Belegung + Größe ≤ `1 073 741 824` Byte (`507 {"error":"quota_exceeded"}`).
- Neu: `201 {"seq":"8"}`. Gleicher Name mit identischen Bytes (Wiederholung eines Background-Uploads):
  `200 {"seq":"<alter seq>"}`, keine neue Sequenz. Gleicher Name, andere Bytes: `409 {"error":"conflict"}`.
- Nach jedem neuen Blob bekommen alle offenen WebSockets des Tresors `{"type":"new","seq":"8"}`.

### `DELETE /v1/vault/:id/blobs`
- Körper `{"names":["<32hex>.tsb", …]}`, höchstens 1000 Namen.
- Unbekannte Namen werden ignoriert. Antwort `200 {"deleted":<n>}`. Gibt Kontingent frei.
- Offene WebSockets bekommen `{"type":"deleted","count":<n>}`.

### `GET /v1/vault/:id/usage`
`200 {"bytes":<n>,"count":<n>,"quota":1073741824,"seq":"<letzte seq>"}`.

### `GET /v1/vault/:id/ws` (WebSocket, Hibernation)
- `Upgrade: websocket` + `Authorization`-Kopf. Ohne Upgrade: `426 {"error":"upgrade_required"}`.
- Nach dem Verbinden: `{"type":"hello","seq":"<letzte seq>"}`.
- Danach nur Weck-Nachrichten (`new`, `deleted`); Clients holen Daten über `GET …/blobs?after=`.
- Clients senden höchstens `ping` (Text), Antwort `pong`.

## Grenzen

| Grenze | Wert |
|---|---|
| Größtes Blob | 8 MiB (`8 388 608` Byte) |
| Kontingent je Tresor | 1 GiB (`1 073 741 824` Byte, nur Text, Fair Use) |
| Blobs je Tresor | 50 000 (bei Überschreitung `507`) |
| Gleichzeitige Uploads je Tresor | 2 (weitere erhalten `429` mit `Retry-After`) |
| WebSockets je Tresor | 32 (weitere erhalten `429` mit `Retry-After`) |
| Größe des DELETE-Körpers | 128 KiB (bei Überschreitung `413`) |
| Namen je DELETE | 1000 |
| Einträge je Listen-Seite | 1000 |

## Speicherung (Cloudflare)

- Ein Durable Object (SQLite) je `vault_id`: Tabelle `blobs(seq INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT UNIQUE,
  size INTEGER, sha256 TEXT, created INTEGER)`, Tabelle `meta(key TEXT PRIMARY KEY, value TEXT)` mit `token_sha256`
  (und intern `vault_id` für die Alarm-Aufräumung), Tabelle `cleanup(name TEXT PRIMARY KEY)` für ausstehende R2-Löschungen.
- Bytes in R2 unter `<vault_id>/<name>`.
