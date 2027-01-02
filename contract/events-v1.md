# Tell Events v1 (Webhooks)

Fester Vertrag zwischen `TellCore` (Swift, `TellMCP/WebhookEngine.swift`), `tell-core-rs` (Rust, Windows + Linux) und jedem Empfänger.
Tell sendet ausgehende Webhooks an Endpunkte, die der Mensch selbst in Tell einträgt (n8n, Zapier, eigener Server).
Standard: aus. Ohne aktiven Endpunkt entsteht weder eine Outbox noch ein Netzaufruf.

## Envelope

Jeder Aufruf ist ein `POST` mit `Content-Type: application/json; charset=utf-8` und genau diesem JSON-Objekt (UTF-8, Schlüssel sortiert, kompakt):

```json
{
  "schema": "tell.event.v1",
  "event_id": "9f1c2a4e-5b7d-4c3a-8e21-0d6f7a9b1c33",
  "event": "dictation.created",
  "occurred_at": "2026-12-09T08:15:30Z",
  "source_device": "tell-mac",
  "resource_id": "4711",
  "payload_mode": "id_only",
  "data": { "resource": "dictation" }
}
```

| Feld | Typ | Bedeutung |
|---|---|---|
| `schema` | String | immer `tell.event.v1`. Eine inkompatible Änderung vergibt `v2`, `v1` bleibt lesbar |
| `event_id` | UUID (klein) | ein Ereignis, auf allen Endpunkten dieselbe ID |
| `event` | String | eines der unten aufgeführten Ereignisse (oder `webhook.test`) |
| `occurred_at` | ISO 8601 UTC, Sekunden | wann es in Tell passiert ist, nicht wann gesendet wird |
| `source_device` | String | frei wählbare Gerätebezeichnung aus den Einstellungen, nie Hostname oder Benutzername |
| `resource_id` | String | ID der Ressource in Tell (Diktat-ID, Meeting-ID, Clip-UUID) |
| `payload_mode` | `id_only` \| `inline` | pro Endpunkt gewählt. `id_only` ist der Standard |
| `data` | Objekt | immer mit `resource` (`dictation`, `meeting`, `clip`, `test`); bei `inline` kommen die Felder der Tabelle dazu |

Unbekannte Felder in `data` muss ein Empfänger ignorieren (Erweiterung ohne `v2`).

## Ereignisse

| `event` | Auslöser | `data` bei `id_only` | zusätzlich bei `inline` |
|---|---|---|---|
| `dictation.created` | Diktat fertig und im Verlauf gespeichert | `resource: "dictation"` | `text`, `app` (optional), `mode` (optional) |
| `meeting.created` | macOS hat eine Aufnahme angelegt oder ein neues Meeting importiert | `resource: "meeting"` | immer `id_only` |
| `meeting.updated` | Ein Mensch hat in der Mac-App Ordner oder Tags geändert und gespeichert | `resource: "meeting"` | immer `id_only` |
| `meeting.deleted` | macOS hat ein zuvor sichtbares Standard-Meeting vollständig gelöscht | `resource: "meeting"` | immer `id_only` |
| `meeting.started` | Aufnahme eines Meetings beginnt | `resource: "meeting"` | `title`, `started_at` |
| `meeting.completed` | Meeting beendet | `resource: "meeting"` | `title`, `started_at`, `ended_at`, `segment_count` |
| `meeting.failed` | Verarbeitung fehlgeschlagen oder unvollständig | `resource: "meeting"` | keine Inhalte |
| `transcript.ready` | Transkript steht (Meeting: nach der Aufnahme; Clip: nach dem lokalen Transkribieren) | `resource: "meeting"` oder `"clip"` | Meeting: `title`, `segments[]` (`id`, `start_ms`, `end_ms`, `channel` = `mic`/`system`/`room`, `text`). Clip: `title`, `segments[]` (`start_ms`, `end_ms`, `text`) |
| `clip.created` | Clip fertig aufgenommen | `resource: "clip"` | `title` (optional), `duration_s`, `created_at` |

Für die drei neuen Ereignisse gilt auch an Inline-Endpunkten `payload_mode: "id_only"`. Änderungen erhalten jeweils eine eigene Ereignis-ID. Wiederholungen derselben Zustellung behalten ihre ID. Auf macOS erzeugt ein neuer Import einmalig `meeting.created`, unter Windows und Linux gibt es dieses Ereignis nicht. Ein wiederholter Import derselben externen ID erzeugt kein Ereignis. Agentenänderungen über `PATCH /v1/meetings/{id}` und `update_meeting` erzeugen auch bei geändertem Inhalt kein `meeting.updated`. So löst das Zurückschreiben einer Notiz keine weitere Verarbeitung aus.

Bei Einzelfreigabe brauchen `meeting.created` und `meeting.updated` eine aktive Freigabe für dieses Meeting. Für `meeting.deleted` muss die Löschung diese Freigabe beendet haben. Tell prüft Freigabe, Profil und Geräteschutz vor dem Einreihen und bei jedem Zustellversuch erneut, auch nach der DNS-Auflösung. Für `meeting.deleted` muss die Löschung eines zuvor lesbaren Standard-Journals bestätigt sein. Ein wieder vorhandenes Journal, eine geschützte Kopie oder ein offener Löschauftrag sperrt die Zustellung.

`webhook.test` ist ein Ping aus den Einstellungen („Testereignis senden“). Er ist nicht abonnierbar, immer `id_only`, trägt als `resource_id` die Endpunkt-ID und `data.resource = "test"`.

Zustellung ist mindestens einmal. Gleiche `X-Tell-Delivery` heißt: dieselbe Zustellung, bei Wiederholung ignorieren.

## Header

| Header | Wert |
|---|---|
| `X-Tell-Event` | wie `event` |
| `X-Tell-Delivery` | UUID dieser Zustellung, bei jeder Wiederholung gleich (Idempotenz-Schlüssel) |
| `X-Tell-Timestamp` | Unix-Sekunden des Sendens, bei jeder Wiederholung neu |
| `X-Tell-Signature-256` | `sha256=<hex>`, HMAC-SHA256 mit dem Endpunkt-Secret über den String `"<timestamp>.<raw_body>"` (`X-Tell-Timestamp`, Punkt, Body-Bytes unverändert) |
| `User-Agent` | `Tell-Webhooks/1` |

Empfänger prüfen in dieser Reihenfolge: (1) `|jetzt − timestamp| ≤ 300` Sekunden (Replay-Fenster), (2) HMAC über die **rohen** Body-Bytes neu berechnen und zeitkonstant vergleichen, (3) `X-Tell-Delivery` gegen bereits gesehene IDs prüfen.

Referenzvektor (Secret `whsec_test_secret_0123456789abcdef`, Timestamp `1765268130`, Body `{"schema":"tell.event.v1"}`):
`sha256=3bb1991d26ae67dc191c8721c9bc9a2214bc0594e68f874918118df43b33bb0f` (mit `openssl dgst -sha256 -hmac` gegengerechnet, geprüft von `WebhookEngineTests`). Zusätzlich RFC 4231 Testfall 2.

## Zustellung

- Antwort `2xx` = zugestellt. Alles andere (Status, Timeout nach 10 s, Netzfehler) = Fehlversuch.
- Weiterleitungen (`3xx`) werden nie verfolgt und zählen als Fehlversuch (Schutz vor SSRF per 302).
- Kein Cookie-Speicher, kein Cache, keine Zugangsdaten in der URL.
- Wartezeit nach Fehlversuch 1 bis 4: 1 s, 5 s, 30 s, 2 min. Nach dem 5. Fehlversuch ist die Zustellung `dead` (Dead-Letter) und wird nicht mehr gesendet. Wiederholungen tragen denselben Body und dieselbe `X-Tell-Delivery`.
- Der Zustell-Log (`status`, `http_code`, `attempts`, `last_error`) enthält nie Inhalte. Der Body liegt nur, solange die Zustellung offen ist, in der lokalen Outbox (0600) und wird bei `delivered`, `dead` und `cancelled` genullt.

## Meeting-Status

`meeting.completed` bestätigt das dauerhaft gespeicherte Aufnahmeende nach der Verarbeitung. Erst `transcript.ready` meldet ein vollständiges Transkript. Die [lokale API](open-interfaces-v1.md) liefert den Fertigzeitpunkt. Rust sendet Meeting-Ereignisse immer als `id_only`. Auf macOS kann ein Endpunkt explizit Inline-Inhalte erhalten.

## Datenschutz

- **Lokal, POINT und Kunde feuern nie.** Meetings und Clips dieser Profile erzeugen kein Ereignis, kein `id_only`, kein `inline`, auch nicht `meeting.started`. Die Engine kann dafür keinen `WebhookPermit` bauen, es gibt keinen Umweg und keinen Schalter.
- Vor jedem Versuch liest Tell das Meeting erneut. Eine fehlende oder gesperrte Quelle verwirft den ausstehenden Inhalt ohne Zustellung.
- **Diktate** feuern nur bei `dictations: true` in `mcp-access.json` (derselbe Schalter und dieselben Filter wie `tell history` und `tell_search_dictations`): nie aus `protectedApps`, nie mit Kunde oder einem eigenen Lokal-Label im Text. Wird der Schalter ausgeschaltet, werden offene Diktat-Zustellungen verworfen.
- **Clips** tragen nie einen lokalen Dateipfad, nie Frames oder Audio, nur die Felder der Tabelle.
- Das Secret liegt nie in `webhooks.json`, auf macOS im Schlüsselbund und unter Windows und Linux in `<TellHome>/webhook-secrets/<secret_ref>`. Fehlt es oder ist es kürzer als 16 Byte, wird nichts gesendet (fail-closed).

## Ziel-URL (SSRF)

| Regel | Folge |
|---|---|
| Remote nur `https://` | `http://example.com` abgelehnt |
| `http://` nur für Loopback: `127.0.0.1`, `[::1]`, `localhost` | lokaler Empfänger ohne TLS erlaubt |
| keine Zugangsdaten in der URL (`user:pass@`) | abgelehnt |
| IP-Literale (auch `::ffff:a.b.c.d`) und alle DNS-Antworten gegen die Sperrliste | abgelehnt, wenn eine Adresse getroffen ist |
| mehrdeutige Zahlenformen (`2130706433`, `0x7f.1`, `0177.0.0.1`) | abgelehnt |

Sperrliste für Remote-Ziele: `0.0.0.0/8`, `127.0.0.0/8` (außer die drei Loopback-Namen oben), `169.254.0.0/16` (Link-Local, Cloud-Metadata `169.254.169.254`), `224.0.0.0/4` (Multicast), `240.0.0.0/4`, `100.100.100.200`, IPv6 `::`, `fe80::/10`, `ff00::/8`, `fd00:ec2::254`. Private LAN-Bereiche (`10/8`, `172.16/12`, `192.168/16`) und Tailscale (`100.64/10`) bleiben erlaubt: der Mensch trägt sein eigenes Ziel ein.

Grenze: Der DNS-Check vor dem Senden und die Verbindung der `URLSession` lösen den Namen getrennt auf (DNS-Rebinding bleibt theoretisch möglich). Wer das ausschließen will, trägt eine IP oder einen festen Namen ein.

## Konfiguration

`<TellHome>/webhooks.json` (0600), kein Secret im Klartext:

```json
{
  "schema": 1,
  "source_device": "tell-mac",
  "endpoints": [
    { "id": "ep-1", "url": "https://hooks.example.org/tell", "events": ["dictation.created", "meeting.completed"],
      "payload_mode": "id_only", "enabled": true, "secret_ref": "tell.webhook.ep-1" }
  ]
}
```

Fehlt die Datei oder ist sie kaputt: keine Endpunkte (fail-closed). Beim ersten Einreihen entsteht die Outbox unter `<TellHome>/data/`. Auf macOS heißt sie `webhooks-outbox.db`, unter Windows und Linux `webhooks-outbox.json`.

## Direktversand vom iPhone

Unter „Agent-Webhook (optional)“ das HTTPS-Ziel speichern, den Schlüssel aus dem Schlüsselbund am
Empfänger einrichten und den Versand einschalten. Schlüsselwechsel oder Zielwechsel deaktiviert den
Versand bis zum erneuten Einschalten. Ein Test sendet nur `webhook.test`. Der Status zeigt die letzte
Zustellung. Der Schalter gewährt dem Ziel die freigegebenen Standard-Diktate und -Meetings als `inline`
mit `source_device` gleich `iPhone`. Ereignisse sind `dictation.created`, `meeting.completed` und bei
vollständigem Ergebnis `transcript.ready`. Für Diktate ist `resource_id` eine UUID.

Nur HTTPS mit gültigem Zertifikat für den Zielnamen ist erlaubt. Standardmäßig muss jede aufgelöste
Adresse öffentlich sein. Die getrennte Freigabe für private Netze erlaubt zusätzlich RFC 1918 und
`100.64.0.0/10` für das eigene Netz oder Tailnet. Loopback, Link-Local, Metadatenadressen einschließlich
`169.254.169.254` und `100.100.100.200`, IPv6-ULA und IPv4-gemappte IPv6-Adressen bleiben gesperrt.
Die Verbindung nutzt die geprüfte Adresse mit dem ursprünglichen Namen für TLS und Host.
Weiterleitungen sind gesperrt. Gemischte DNS-Antworten mit gesperrten Adressen verwerfen das ganze Ziel.

Die Outbox bleibt über Neustarts erhalten. Tell prüft die Freigaben vor jeder Zustellung und nach dem
TLS-Aufbau. Eine neu gesperrte Aufnahme erhält keinen weiteren POST. Geräteschutz und Inkognito pausieren
die Zustellung. Bei Fehlern folgen bis zu vier Wiederholungen nach 1, 5, 30 und 120 Sekunden, solange
iOS die App ausführen lässt. Beim nächsten Aktivieren läuft die Warteschlange weiter.
Ein verlorenes HTTP-Ergebnis kann nach erfolgreicher Verarbeitung einen erneuten POST auslösen.
Empfänger prüfen Zeit und Signatur wie oben und speichern `event_id` vor der Verarbeitung atomar
mit dem Ergebnis. Wiederholungen behalten Body, Ereignis-ID und Zustell-ID.
