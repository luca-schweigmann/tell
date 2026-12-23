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

// Getrennte Tresore: Wurzel = HKDF(gekoppelte Wurzel, info). Klartexte sind Bytefolgen des Vertrags, keine JSON-Normalform.
const paired = Buffer.from(roots[4], 'hex');
const vault = (info, blobId, nonce, payload) => {
  const root = hkdf(paired, info, 16);
  const text = JSON.stringify(payload);
  const blob = seal(root, Buffer.from(blobId, 'hex'), Buffer.from(nonce, 'hex'), Buffer.from(text, 'utf8')).blob;
  return { info, paired_root: roots[4], root: hex(root), vault_id: hex(hkdf(root, 'vault-id', 16)), blob_id: blobId, nonce, payload: text, blob: hex(blob) };
};

const dictationID = '91CFDC93-F418-47D5-A78F-F88694EF296C';
const dictation = (source, { fields = {}, record = {}, bundle = {} } = {}) => ({
  device: source, id: dictationID,
  records: [{
    key: { id: dictationID, kind: 'dictation' }, op: dictationID, version: { counter: 1, device: source },
    payload: Buffer.from(JSON.stringify({
      createdAt: 1797757200, id: dictationID, sourceDevice: source, text: 'Termin vereinbaren', ...fields,
    })).toString('base64'),
    ...record,
  }],
  ...bundle,
});
const dictationCases = [
  ['iPhone', 'accept', dictation('iPhone')],
  ['mac', 'accept', dictation('mac')],
  ['android', 'accept', dictation('android')],
  ['unknown source', 'wait', dictation('watch')],
  ['source is case-sensitive', 'wait', dictation('Android')],
  ['empty source', 'reject', dictation('')],
  ['android with foreign bundle device', 'reject', dictation('android', { bundle: { device: 'iPhone' } })],
  ['android with foreign payload source', 'reject', dictation('android', { fields: { sourceDevice: 'mac' } })],
  ['android with extra field', 'reject', dictation('android', { fields: { app: 'x' } })],
  ['android without text', 'reject', dictation('android', { fields: { text: '' } })],
  ['android second version', 'reject', dictation('android', { record: { version: { counter: 2, device: 'android' } } })],
  ['android with profile', 'reject', dictation('android', { record: { profile: 'privat' } })],
  ['unknown source with extra field', 'reject', dictation('watch', { fields: { app: 'x' } })],
  ['unknown source without text', 'reject', dictation('watch', { fields: { text: '' } })],
].map(([name, expect, bundle]) => ({ name, expect, bundle: JSON.stringify(bundle) }));

const profileID = '5E3C8B1A-6E0B-4B52-9D0E-0B7B6C1D2E3F';
const operation = (n) => `00000000-0000-4000-8000-00000000000${n}`;
const change = (revision, op, name) => ({
  id: profileID, operation: operation(op), revision,
  ...(name && { profile: {
    bundleIDs: [], delivery: 'pasteAndCopy', domains: ['example.org'], fillersOff: true, formatting: true,
    id: profileID, language: 'de', name, sttEngine: 'standard', vocabularySet: [],
  } }),
});
const profileCases = [   // `winner` = Index in `changes`, gleich für jede Reihenfolge der Zustellung; null = nichts gespeichert
  ['higher revision wins', [change(1, 9, 'Alt'), change(2, 1, 'Neu')], 1],
  ['higher revision beats an older deletion', [change(1, 9), change(2, 1, 'Neu')], 1],
  ['deletion wins a tie', [change(3, 9, 'Text'), change(3, 1)], 1],
  ['greater operation wins a tie', [change(3, 1, 'A'), change(3, 2, 'B')], 1],
  ['revision 0 is invalid', [change(0, 9, 'Null'), change(1, 1, 'Gültig')], 1],
  ['empty name is invalid', [change(2, 9, ' '), change(1, 1, 'Gültig')], 1],
  ['only invalid changes', [change(0, 1, 'Null')], null],
].map(([name, changes, winner]) => ({ name, changes: changes.map((c) => JSON.stringify(c)), winner }));

const vaults = {
  dictations: { ...vault('dictations-v1', '202122232425262728292a2b2c2d2e2f', '303132333435363738393a3b', dictation('android')), cases: dictationCases },
  profiles: { ...vault('profiles-v1', '404142434445464748494a4b4c4d4e4f', '505152535455565758595a5b', change(1, 1, 'Deutsch')), cases: profileCases },
};

console.log(JSON.stringify({
  format: 'tell-tsb1-vectors', version: 1,
  spec: 'contract/tsb1.md',
  hkdf: { hash: 'SHA-256', salt_utf8: 'tell-sync/v2', ikm: 'root (16 bytes)' },
  padding: '4-byte big-endian length || payload || zeros; length bucket: <=64 KiB next power of two (min 512), above multiples of 64 KiB',
  bip39_wordlist_sha256: hex(sha256(readFileSync(join(here, '..', 'bip39-english.txt')))),
  keys, blobs, vaults,
}, null, 2));
