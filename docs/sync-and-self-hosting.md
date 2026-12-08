# Sync and Self-Hosting

Device Sync is optional and off by default. When you turn it on, your dictionary, snippets and `Standard` meetings
travel between your Mac, iPhone, Windows PC and Linux machine **end-to-end encrypted**. The server, whether ours or
yours, only ever stores opaque, padded blobs.

The normative specification, with test vectors, lives in [`contract/`](../contract/):
`tsb1.md` (envelope and key derivation), `diff3.md` (paragraph merge), `relay-api.md` (HTTP API), `schema.sql` and
`schema-protected.sql` (local databases).

## Your key: 12 words

- A new sync vault is a 128-bit random root key shown as **12 BIP39 words** (English wordlist,
  [`contract/bip39-english.txt`](../contract/bip39-english.txt)). The first four letters of each word are enough.
- Pair another device by typing the words or by scanning a **QR code** with the pairing link
  `tell-sync://v1/<words>?relay=https://…`.
- From the root key, HKDF-SHA256 (salt `tell-sync/v2`) derives `vault_id`, `relay_token`, `bundle_key`,
  `peer_auth` and the replica key. The relay stores only `SHA-256(relay_token)`.
- **Rotate words** creates a new vault with a full snapshot and empties the old one on every transport.

There is no recovery service. Whoever has the 12 words can read your synced data; whoever does not, cannot.

## TSB1 envelope

```
TSB1 ‖ blob_id ‖ nonce ‖ AES-256-GCM( u32be(len) ‖ payload ‖ zero padding ) ‖ tag
AAD = TSB1 ‖ blob_id ‖ vault_id
```

Plaintext is padded into buckets (powers of two from 512 B to 64 KiB, then multiples of 64 KiB, max. 8 MiB) so sizes
leak as little as possible. Network transports refuse to upload anything that does not have the sealed shape.

## Merging

Each record uses Lamport last-writer-wins with tombstones (kept for 180 days). Meeting notes and text documents are
merged paragraph by paragraph with diff3: disjoint edits merge cleanly, identical edits apply once, real conflicts
keep both versions in a visible conflict block. **Text is never dropped.** Snapshots compact history.

## Transports

| Transport | Use |
|---|---|
| **Tell Relay** | Cloudflare Worker + Durable Object + R2. Hosted at `https://sync.usetell.app`, or self-host it (below). |
| **S3 / R2 / WebDAV** | Bring your own bucket (SigV4) or WebDAV server. |
| **Folder** | Any local or mounted folder (a NAS, an external drive, a synced folder). |
| **Bonjour (Wi-Fi)** | Direct device-to-device on the local network (`_tell-sync._tcp`), HMAC handshake, AES-256-GCM frames. |

One unreachable transport never blocks the others. `Local` meetings never leave the device on any transport.

## Self-host the sync relay (`tell-relay-worker/`)

Requirements: a Cloudflare account and Node.js 22 or newer.

```bash
cd tell-relay-worker
npm ci
npx wrangler login
npx wrangler r2 bucket create tell-relay-blobs
# Edit wrangler.toml: replace the `routes` entry with your own domain, or remove it to use workers.dev
npx wrangler deploy
curl https://<your-relay>/v1/health   # → ok
```

Then enter your relay URL in Tell under **Settings → Privacy → Device Sync**, or share it inside the pairing link
(`?relay=https://<your-relay>`).

What the relay can see: `vault_id`, random blob names, sizes, timestamps, SHA-256 of already-encrypted blobs, IP
addresses and the hash of the relay token. What it never sees: the token itself, the bundle key, or any plaintext.
Tests: `npm test` (Vitest with the Cloudflare Workers pool, real Durable Object SQLite and R2 simulation).

## Self-host clip sharing (`clip-worker/`)

The clip viewer turns a Tell clip into a private, unlisted link on your own domain: video in your R2 bucket, a tiny
Worker serving `/c/<id>`, no login, no cookies, no trackers, no external fonts.

```bash
cd clip-worker
npx wrangler login
npx wrangler r2 bucket create tell-clips
npx wrangler secret put UPLOAD_TOKEN
npx wrangler deploy
```

Full API, branding switches and privacy behaviour: [`clip-worker/README.md`](../clip-worker/README.md).
Tests: `npm test` (Node's built-in test runner, no install needed).
