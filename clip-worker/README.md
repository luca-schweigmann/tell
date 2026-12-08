# Tell Clip Worker

Share Tell clips from your own Cloudflare account. Videos live in your R2 bucket; a tiny Worker serves them at
`/c/<id>`. No login, no cookie banner, no trackers, no external fonts.

## Cost

- **Zero egress fees:** R2 does not charge for downloads.
- **Free tier:** 10 GB storage per month, 1 M writes and 10 M reads, 100,000 Worker requests per day.
  For most people this stays free.

## Set up in three minutes

Requirements: a Cloudflare account and Node.js 22.18 or newer.

```bash
cd clip-worker
npx wrangler login
npx wrangler r2 bucket create tell-clips
npx wrangler deploy
```

The viewer then runs at `https://tell-clips.<your-subdomain>.workers.dev/c/<id>`.

**Custom domain:** enable a `routes` entry in `wrangler.toml` and deploy again, for example
`routes = [{ pattern = "clips.example.com", custom_domain = true }]`. Links then look like
`https://clips.example.com/c/<id>`.

## Uploading clips

### Through the Worker (what the Tell app does)

Set an upload token once (without it, uploads are disabled and return `401`):

```bash
npx wrangler secret put UPLOAD_TOKEN
```

| Request | Effect |
|---|---|
| `PUT /upload/<id>` | Video (body = MP4, or WebM with `Content-Type: video/webm`). Optional headers: `X-Tell-Title` (percent-encoded), `X-Tell-Lang` (`de`/`en`), `X-Tell-Seconds`, `X-Tell-Recorded`, `X-Tell-Width`, `X-Tell-Height`, `X-Tell-Privacy` |
| `PUT /upload/<id>?teil=poster` | Poster image, JPEG (default) or PNG (`Content-Type: image/png`) |
| `PUT /upload/<id>?teil=meta` | `meta.json` (title, language, chapters, transcript), max. 512 KB |
| `DELETE /upload/<id>` | Revoke the link: deletes `<id>/video`, `<id>/poster` and `<id>/meta.json` |

Every request needs `Authorization: Bearer <UPLOAD_TOKEN>`; the comparison runs in constant time. Responses:
`201 { "ok": true, "url": "https://…/c/<id>" }` or `200 { "ok": true, "revoked": "<id>" }`.

```bash
curl -X PUT "https://clips.example.com/upload/<id>" -H "Authorization: Bearer $UPLOAD_TOKEN" \
  -H "Content-Type: video/mp4" -H "X-Tell-Seconds: 94" --data-binary @clip.mp4
```

### Directly into the bucket

You can also upload through the S3-compatible R2 API. Per clip (ID: 6 to 64 characters from `a-z A-Z 0-9 _ -`;
Tell uses random, unguessable IDs):

| Key | Content |
|---|---|
| `<id>/video` | MP4 or WebM with `Content-Type` set |
| `<id>/poster` | Optional JPEG or PNG (becomes `og:image`) |
| `<id>/meta.json` | Optional `{ "title", "lang", "chapters": [{ "t": 0, "title": "…" }], "transcript": [{ "t": 3.5, "text": "…" }] }` |

Video metadata (`x-amz-meta-*`): `title` (UTF-8, percent-encoded), `lang` (`de`/`en`), `duration` (seconds),
`recorded` (ISO date), `width`, `height`, `privacy`.

```bash
aws s3 cp clip.mp4 s3://tell-clips/<id>/video \
  --endpoint-url https://<ACCOUNT_ID>.r2.cloudflarestorage.com \
  --content-type video/mp4 \
  --metadata duration=94,recorded=2026-11-29
```

## Language

The page speaks German or English: `lang` from `meta.json` or the video metadata wins, otherwise `Accept-Language`
(`de` if German appears anywhere in it, else `en`). Without `Accept-Language` (many link-preview bots) the page stays
German.

## Branding and download button

By default two quiet lines sit under the video: the Tell mark with *Recorded with Tell* and a credits line, plus a
download button on Macs (on other devices: *Send link to myself* and *Copy link*).

```toml
[vars]
SHOW_TELL_BRANDING = "true"   # "false" = white-label
DOWNLOAD_URL = ""             # empty: Mac button links to the waitlist; set: button links to DOWNLOAD_URL?ref=clip
```

With `SHOW_TELL_BRANDING = "false"` both lines disappear completely, including on 404 pages and in `og:site_name`.

## Privacy

- Clips recorded under a **local-only privacy profile** never leave the device; the Tell app does not upload them.
- **Second line of defense on upload:** an `X-Tell-Privacy` header or a `"privacy"` field in `meta.json` with a
  local-only value (`local`, `confidential` or one of the built-in local profile identifiers the apps send) is
  rejected with `403 privacy_local_only`. Nothing is written to the bucket. Encoded values are normalized first.
- **Third line of defense on delivery:** if any stored object carries a local-only privacy value (case-insensitive),
  the viewer, video and poster all answer `403` with `Cache-Control: no-store`. A mis-uploaded clip cannot go public.
- Pages are `noindex`; without the link, nobody finds the clip.
- Video and poster are served with `Cache-Control: no-store`, so a revocation (`DELETE /upload/<id>` or deleting from
  the bucket) takes effect immediately. The viewer page expires after at most 60 seconds.

## Develop

```bash
npm test                    # node --test, no install needed (Node strips the TypeScript types itself)
node scripts/preview.mjs    # static previews (de, en, white-label) into /tmp/tell-clip-preview
npx wrangler dev            # local run with a real R2 binding
```

Routes: `GET /c/:id` (viewer), `GET /c/:id/video` (range requests, `206`/`416`/`304`, `If-Range`),
`GET /c/:id/poster`, `PUT`/`DELETE /upload/:id`. Without a poster the player shows a dark Obsidian frame instead of an
empty box.
