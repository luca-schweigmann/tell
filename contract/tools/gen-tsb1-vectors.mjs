// Unabhängige Referenz (Node, nur eingebautes `crypto`) für contract/tsb1-vectors.json.
// Aufruf: node contract/tools/gen-tsb1-vectors.mjs > contract/tsb1-vectors.json
import { createHash, hkdfSync, createCipheriv } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const words = readFileSync(join(here, '..', 'bip39-english.txt'), 'utf8').trim().split('\n');
const sha256 = (b) => createHash('sha256').update(b).digest();
const hex = (b) => Buffer.from(b).toString('hex');
const SALT = Buffer.from('tell-sync/v2');
const hkdf = (root, info, len) => Buffer.from(hkdfSync('sha256', root, SALT, Buffer.from(info), len));

function mnemonic(root) {
  const cs = sha256(root)[0] >> 4;
  let bits = [...root].map((b) => b.toString(2).padStart(8, '0')).join('') + cs.toString(2).padStart(4, '0');
  const out = [];
  for (let i = 0; i < 12; i++) out.push(words[parseInt(bits.slice(i * 11, i * 11 + 11), 2)]);
  return out;
}

function paddedLength(n) {
  const l = 4 + n;
  if (l <= 65536) { let p = 512; while (p < l) p <<= 1; return p; }
  return Math.ceil(l / 65536) * 65536;
}

function seal(root, blobId, nonce, payload) {
  const key = hkdf(root, 'bundle-key', 32);
  const vault = hex(hkdf(root, 'vault-id', 16));
  const plain = Buffer.alloc(paddedLength(payload.length));
  plain.writeUInt32BE(payload.length, 0);
  payload.copy(plain, 4);
  const aad = Buffer.concat([Buffer.from('TSB1'), blobId, Buffer.from(vault, 'utf8')]);
  const c = createCipheriv('aes-256-gcm', key, nonce);
  c.setAAD(aad);
  const ct = Buffer.concat([c.update(plain), c.final()]);
  return { blob: Buffer.concat([Buffer.from('TSB1'), blobId, nonce, ct, c.getAuthTag()]), aad, plainLength: plain.length };
}

const roots = [
  '00000000000000000000000000000000',
  '7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f',
  '80808080808080808080808080808080',
  'ffffffffffffffffffffffffffffffff',
  '0c1e24e5917779d297e14d45f14e1a1a',
];

const keys = roots.map((r) => {
  const root = Buffer.from(r, 'hex');
  const token = hex(hkdf(root, 'relay-token', 32));
  const w = mnemonic(root);
  return {
    root: r,
    words: w,
    pairing_uri: 'tell-sync://v1/' + w.join('-'),
    vault_id: hex(hkdf(root, 'vault-id', 16)),
    relay_token: token,
    relay_token_sha256: hex(sha256(Buffer.from(token, 'utf8'))),
    bundle_key: hex(hkdf(root, 'bundle-key', 32)),
    peer_auth: hex(hkdf(root, 'peer-auth', 32)),
    replica_key: hex(hkdf(root, 'replica', 32)),
  };
});

const blobCases = [
  { root: roots[4], blob_id: '000102030405060708090a0b0c0d0e0f', nonce: '101112131415161718191a1b', payload: '' },
  { root: roots[4], blob_id: 'a0a1a2a3a4a5a6a7a8a9aaabacadaeaf', nonce: 'b0b1b2b3b4b5b6b7b8b9babb',
    payload: '{"device":"Mac#0001","id":"bundle-1","records":[]}' },
  { root: roots[1], blob_id: 'ffeeddccbbaa99887766554433221100', nonce: '000000000000000000000001',
    payload: 'Grüße aus Tell · ' + 'x'.repeat(600) },
];

const blobs = blobCases.map((b) => {
  const payload = Buffer.from(b.payload, 'utf8');
  const s = seal(Buffer.from(b.root, 'hex'), Buffer.from(b.blob_id, 'hex'), Buffer.from(b.nonce, 'hex'), payload);
  return { ...b, payload_utf8_bytes: payload.length, padded_plaintext_length: s.plainLength, aad: hex(s.aad), blob: hex(s.blob) };
});

console.log(JSON.stringify({
  format: 'tell-tsb1-vectors', version: 1,
  spec: 'contract/tsb1.md',
  hkdf: { hash: 'SHA-256', salt_utf8: 'tell-sync/v2', ikm: 'root (16 bytes)' },
  padding: '4-byte big-endian length || payload || zeros; length bucket: <=64 KiB next power of two (min 512), above multiples of 64 KiB',
  bip39_wordlist_sha256: hex(sha256(readFileSync(join(here, '..', 'bip39-english.txt')))),
  keys, blobs,
}, null, 2));
