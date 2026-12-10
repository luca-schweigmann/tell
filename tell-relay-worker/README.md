# tell-relay-worker

Zero-Knowledge-Briefkasten fuer verschluesselte `TSB1`-Sync-Blobs (Tell Relay). Vertrag: `contract/relay-api.md`.
Cloudflare Worker (`src/index.ts`) + ein Durable Object (SQLite) je Tresor (`src/vault-do.ts`) + R2 fuer die Bytes.

## Was der Server sieht

- Sieht: `vault_id`, zufaellige Blob-Namen, Groessen, Zeitpunkte, SHA-256 der (bereits verschluesselten) Blobs, IP-Adressen,
  `hex(SHA-256(relay_token))`.
- Sieht nie: den Klartext-Token (der Worker hasht ihn und reicht nur den Hash ans Durable Object), den `bundle_key`,
  Klartext-Inhalte. Es gibt kein Logging von Tokens oder Blob-Inhalten.

## Lokal testen (nicht auf dem Mac installieren, Box nutzen)

```sh
~/.agents/scripts/boat-run.sh --repo <scratch-repo mit tell-relay-worker/> --type large --delete -- \
  'npm ci && npx tsc --noEmit && npx vitest run'
```

Vitest laeuft mit `@cloudflare/vitest-plugin` (Nachfolger von `@cloudflare/vitest-pool-workers`, Miniflare mit echter
DO-SQLite und R2-Simulation). `QUOTA_BYTES` ist in `vitest.config.ts` auf 9 MiB gesetzt; Produktiv gilt 1 GiB.

## Live-Status (deployt seit 02.12.2026)

- [x] `wrangler r2 bucket create tell-relay-blobs`
- [x] `wrangler deploy` (Worker `tell-relay` + DO-Migration `v1`, `workers_dev = false`)
- [x] Custom Domain `https://sync.usetell.app` (Cloudflare-DNS, `GET /v1/health` -> `200 ok`, 7/7 Live-E2E-Checks grün)
- [x] Client-Basis-URL `https://sync.usetell.app` in Tell Mac (`5.4.0`) & Tell iOS verdrahtet
