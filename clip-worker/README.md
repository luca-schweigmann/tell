# Tell Clip Worker (BYO Cloudflare R2)

Teile Tell-Clips über deinen eigenen Cloudflare-Account. Die Videos liegen in deinem R2-Bucket, ein kleiner Worker zeigt sie unter `/c/<id>` an: ohne Login, ohne Cookie-Banner, ohne Tracker, ohne externe Schriften.

*Share Tell clips from your own Cloudflare account: videos live in your R2 bucket, a tiny Worker serves them at `/c/<id>`. No login, no cookies, no trackers.*

## Was es kostet / Cost

- **0 € Egress:** R2 berechnet keinen Download-Traffic.
- **Free Tier:** 10 GB Speicher pro Monat, 1 Mio. Schreib- und 10 Mio. Lese-Operationen, Workers 100.000 Aufrufe pro Tag.
- Für die meisten Leute bleibt das dauerhaft kostenlos.

## Einrichten in 3 Minuten / 3-minute setup

Voraussetzung: Cloudflare-Account und Node 22.18 oder neuer.

```bash
cd clip-worker
npx wrangler login
npx wrangler r2 bucket create tell-clips
npx wrangler deploy
```

Danach läuft der Viewer unter `https://tell-clips.<dein-subdomain>.workers.dev/c/<id>`.

**Eigene Domain / custom domain:** In `wrangler.toml` eine der beiden `routes`-Zeilen aktivieren und erneut `npx wrangler deploy`:

- `usetell.app/c/*` ist die Route für Tells eigene Instanz (Zone `usetell.app`).
- Für deine Domain: `routes = [{ pattern = "clips.example.com", custom_domain = true }]`. Links sehen dann so aus: `https://clips.example.com/c/<id>`.

## Clips hochladen / Upload

### Über den Worker (Tell-App, Standard)

Einmal ein Upload-Token setzen (ohne Token sind Uploads aus, `401`):

```bash
npx wrangler secret put UPLOAD_TOKEN
```

| Aufruf | Wirkung |
|---|---|
| `PUT /upload/<id>` | Video (Body = MP4, mit `Content-Type: video/webm` auch WebM). Optionale Header: `X-Tell-Title` (percent-encoded), `X-Tell-Lang` (`de`/`en`), `X-Tell-Seconds`, `X-Tell-Recorded`, `X-Tell-Width`, `X-Tell-Height`, `X-Tell-Privacy` |
| `PUT /upload/<id>?teil=poster` | Vorschaubild, JPG (Standard) oder PNG (`Content-Type: image/png`) |
| `PUT /upload/<id>?teil=meta` | `meta.json` (Titel, Sprache, Kapitel, Transkript), max. 512 KB |
| `DELETE /upload/<id>` | Link widerrufen: löscht `<id>/video`, `<id>/poster` und `<id>/meta.json` |

Alle Aufrufe brauchen `Authorization: Bearer <UPLOAD_TOKEN>`; der Vergleich läuft in konstanter Zeit. Antwort: `201 { "ok": true, "url": "https://…/c/<id>" }` bzw. `200 { "ok": true, "revoked": "<id>" }`.

```bash
curl -X PUT "https://usetell.app/upload/<id>" -H "Authorization: Bearer $UPLOAD_TOKEN" \
  -H "Content-Type: video/mp4" -H "X-Tell-Seconds: 94" --data-binary @clip.mp4
```

### Direkt in den Bucket

Alternativ lädt man über die S3-kompatible R2-API hoch. Pro Clip (ID: 6 bis 64 Zeichen aus `a-z A-Z 0-9 _ -`, Tell nimmt zufällige, nicht erratbare IDs):

| Key | Inhalt |
|---|---|
| `<id>/video` | MP4 oder WebM, `Content-Type` gesetzt |
| `<id>/poster` | optional, JPG oder PNG (wird `og:image`) |
| `<id>/meta.json` | optional, `{ "title", "lang", "chapters": [{ "t": 0, "title": "…" }], "transcript": [{ "t": 3.5, "text": "…" }] }` |

Metadaten am Video (`x-amz-meta-*`): `title` (UTF-8 percent-encoded), `lang` (`de`/`en`), `duration` (Sekunden), `recorded` (ISO-Datum), `width`, `height`, `privacy`.

Manuell, zum Beispiel mit der AWS CLI:

```bash
aws s3 cp clip.mp4 s3://tell-clips/<id>/video \
  --endpoint-url https://<ACCOUNT_ID>.r2.cloudflarestorage.com \
  --content-type video/mp4 \
  --metadata duration=94,recorded=2026-11-29,privacy=privat
```

## Sprache / Language

Die Seite spricht Deutsch oder Englisch. Reihenfolge: `lang` aus `meta.json` oder am Video, sonst `Accept-Language` (`de`, sobald Deutsch darin vorkommt, sonst `en`). Ohne `Accept-Language` (viele Link-Vorschau-Bots) bleibt es Deutsch. Auf Englisch fällt die Generation-AI-Zeile weg.

## Tell-Branding und Download-Knopf

Unter dem Video stehen standardmäßig zwei leise Zeilen: das Tell-Signet mit `Aufgenommen mit Tell · Diktat für den Mac, kostenlos und lokal` und `Wie das gebaut ist: Generation AI`. Rechts daneben auf dem Mac ein Knopf, auf anderen Geräten `Link an mich schicken` und `Link kopieren`.

```toml
[vars]
SHOW_TELL_BRANDING = "true"   # "false" oder "aus" = white-label; "an" geht auch
DOWNLOAD_URL = ""             # leer: Mac-Knopf "Auf die Warteliste" → usetell.app/?ref=clip#zugang
                              # gesetzt: Mac-Knopf "Tell laden" → DOWNLOAD_URL?ref=clip
```

Dann `npx wrangler deploy`. Mit `SHOW_TELL_BRANDING = "false"` verschwinden beide Zeilen komplett, auch aus 404-Seiten und `og:site_name`. Die alte Variable `BRANDING = "an" | "aus"` aus `workers/tell-clips` wird weiter gelesen, wenn `SHOW_TELL_BRANDING` fehlt.

## Datenschutz / Privacy (D-012)

- Meetings und Aufnahmen mit einem strikt lokalen Datenschutzprofil (`Lokal` oder `Kunde`) bleiben zu 100 % auf dem Gerät. Tell lädt sie nie hoch.
- Zweite Sicherung im Worker, beim Hochladen: `X-Tell-Privacy: point|kunde` oder `"privacy": "point"|"kunde"` in `meta.json` → `403`, nichts landet im Bucket.
- Dritte Sicherung beim Ausliefern: Trägt ein Objekt `privacy: point` oder `privacy: kunde` (Groß/klein egal), antwortet der Worker mit `403` und `Cache-Control: no-store`, auch für Video und Poster. So kann ein falsch hochgeladener Clip nicht öffentlich werden.
- Die Seiten sind `noindex`. Wer den Link nicht kennt, findet den Clip nicht.
- Video und Poster werden mit `Cache-Control: no-store` ausgeliefert, damit ein Widerruf mit `DELETE /upload/<id>` (oder Löschen im Bucket) sofort wirksam wird und kein Browser-Cache alte Medien ohne Rückfrage weiter ausliefert. Die Viewer-Seite ist nach spätestens 60 Sekunden weg.

## Entwickeln / Develop

```bash
node --test test/worker.test.mjs   # keine Installation nötig, Node entfernt die TypeScript-Typen selbst
node scripts/preview.mjs           # statische Vorschau (de, en, white-label) mit dunklem Poster-Frame nach /tmp/tell-d013-proof
npx wrangler dev                   # lokal mit echtem R2-Binding
```

Routen: `GET /c/:id` (Viewer), `GET /c/:id/video` (Range-Requests, `206`/`416`/`304`, `If-Range`), `GET /c/:id/poster`, `PUT`/`DELETE /upload/:id`.

Ohne Poster zeigt der Player eine dunkle Obsidian-Fläche (`data:`-SVG) statt eines leeren Kastens. Dieser Ordner ist die eine Quelle für Tell Clips (D-012, D-013); `workers/tell-clips` im Landingpage-Repo ist darin aufgegangen. Umzug: Binding `CLIPS` heißt hier `CLIPS_BUCKET`, Keys sind `<id>/video` und `<id>/poster` statt `video.mp4`/`poster.jpg`.
