# tell-relay-worker

Tell Relay: a zero-knowledge mailbox for encrypted `TSB1` sync blobs. Contract: [`contract/relay-api.md`](../contract/relay-api.md).
A Cloudflare Worker (`src/index.ts`), one Durable Object with SQLite per vault (`src/vault-do.ts`) and R2 for the bytes.

## What the server sees

- **Sees:** `vault_id`, random blob names, sizes, timestamps, SHA-256 of the already-encrypted blobs, IP addresses,
  `hex(SHA-256(relay_token))`.
- **Never sees:** the plaintext token (the Worker hashes it and passes only the hash to the Durable Object), the
  `bundle_key`, or any plaintext content. Tokens and blob contents are never logged.

## Test

```sh
npm ci
npm run typecheck
npm test
```

Vitest runs with `@cloudflare/vitest-plugin` (Miniflare with real Durable Object SQLite and an R2 simulation).
`QUOTA_BYTES` is 9 MiB in `vitest.config.ts`; production uses 1 GiB.

## Deploy your own

```sh
npx wrangler login
npx wrangler r2 bucket create tell-relay-blobs
# wrangler.toml: point `routes` at your own domain, or remove it and set workers_dev = true
npx wrangler deploy
curl https://<your-relay>/v1/health   # → ok
```

Then enter the relay URL in Tell under Device Sync. The hosted instance runs at `https://sync.usetell.app`.
See [`docs/sync-and-self-hosting.md`](../docs/sync-and-self-hosting.md).
