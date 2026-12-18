import { env, exports } from "cloudflare:workers";
import { runDurableObjectAlarm, runInDurableObject } from "cloudflare:test";
import { describe, expect, it, vi } from "vitest";
import { VaultDO } from "../src/vault-do";
import { bytesToHex, encodeUtf8, sha256Hex } from "../src/common";

const BASE = "https://relay.test";
const KiB = 1024;
const MiB = 1024 * 1024;

const hex = (n: number) => bytesToHex(crypto.getRandomValues(new Uint8Array(n)));
const newName = () => `${hex(16)}.tsb`;

function makeBlob(size: number, fill = 0x41): Uint8Array {
  const out = new Uint8Array(size).fill(fill);
  out.set([0x54, 0x53, 0x42, 0x31]);
  return out;
}

function call(path: string, init: RequestInit = {}, token?: string | null): Promise<Response> {
  const headers = new Headers(init.headers);
  if (token) headers.set("authorization", `Bearer ${token}`);
  return exports.default.fetch(new Request(`${BASE}${path}`, { ...init, headers }));
}

const put = (v: { id: string; token: string }, name: string, body: Uint8Array) =>
  call(`/v1/vault/${v.id}/blobs/${name}`, { method: "PUT", body }, v.token);
const list = (v: { id: string; token: string }, q = "") => call(`/v1/vault/${v.id}/blobs${q}`, {}, v.token);
const del = (v: { id: string; token: string }, names: string[]) =>
  call(`/v1/vault/${v.id}/blobs`, { method: "DELETE", body: JSON.stringify({ names }) }, v.token);

// ---- Independent TSB1 WebCrypto reference (matches contract/tsb1.md) ------------------------

interface SyntheticSyncKey {
  root: Uint8Array;
  vaultId: string;
  relayToken: string;
  relayTokenSha256: string;
  bundleKey: CryptoKey;
}

async function hkdfBits(root: Uint8Array, info: string, lengthBytes: number): Promise<Uint8Array> {
  const baseKey = await crypto.subtle.importKey("raw", root, "HKDF", false, ["deriveBits"]);
  const bits = await crypto.subtle.deriveBits(
    { name: "HKDF", hash: "SHA-256", salt: encodeUtf8("tell-sync/v2"), info: encodeUtf8(info) },
    baseKey,
    lengthBytes * 8,
  );
  return new Uint8Array(bits);
}

async function deriveSyncKey(root?: Uint8Array): Promise<SyntheticSyncKey> {
  const r = root ?? crypto.getRandomValues(new Uint8Array(16));
  const vaultId = bytesToHex(await hkdfBits(r, "vault-id", 16));
  const relayToken = bytesToHex(await hkdfBits(r, "relay-token", 32));
  const relayTokenSha256 = await sha256Hex(encodeUtf8(relayToken));
  const rawBundleKey = await hkdfBits(r, "bundle-key", 32);
  const bundleKey = await crypto.subtle.importKey("raw", rawBundleKey, { name: "AES-GCM" }, false, [
    "encrypt",
    "decrypt",
  ]);
  return { root: r, vaultId, relayToken, relayTokenSha256, bundleKey };
}

function tsb1PaddedLength(payloadLen: number): number {
  const l = 4 + payloadLen;
  if (l <= 65_536) {
    let p = 512;
    while (p < l) p <<= 1;
    return p;
  }
  return Math.ceil(l / 65_536) * 65_536;
}

async function sealTSB1(
  payload: Uint8Array,
  key: SyntheticSyncKey,
  blobId = crypto.getRandomValues(new Uint8Array(16)),
  nonce = crypto.getRandomValues(new Uint8Array(12)),
): Promise<Uint8Array> {
  const plain = new Uint8Array(tsb1PaddedLength(payload.length));
  new DataView(plain.buffer).setUint32(0, payload.length, false);
  plain.set(payload, 4);

  const vaultBytes = encodeUtf8(key.vaultId);
  const aad = new Uint8Array(4 + 16 + vaultBytes.length);
  aad.set([0x54, 0x53, 0x42, 0x31], 0);
  aad.set(blobId, 4);
  aad.set(vaultBytes, 20);

  const ctWithTag = new Uint8Array(
    await crypto.subtle.encrypt({ name: "AES-GCM", iv: nonce, additionalData: aad }, key.bundleKey, plain),
  );
  const out = new Uint8Array(4 + 16 + 12 + ctWithTag.length);
  out.set([0x54, 0x53, 0x42, 0x31], 0);
  out.set(blobId, 4);
  out.set(nonce, 20);
  out.set(ctWithTag, 32);
  return out;
}

async function openTSB1(blob: Uint8Array, key: SyntheticSyncKey): Promise<Uint8Array> {
  if (blob.length < 48 + 512) throw new Error("too short");
  if (blob[0] !== 0x54 || blob[1] !== 0x53 || blob[2] !== 0x42 || blob[3] !== 0x31) throw new Error("bad magic");
  const blobId = blob.subarray(4, 20);
  const nonce = blob.subarray(20, 32);
  const ctWithTag = blob.subarray(32);

  const vaultBytes = encodeUtf8(key.vaultId);
  const aad = new Uint8Array(4 + 16 + vaultBytes.length);
  aad.set([0x54, 0x53, 0x42, 0x31], 0);
  aad.set(blobId, 4);
  aad.set(vaultBytes, 20);

  const plain = new Uint8Array(
    await crypto.subtle.decrypt({ name: "AES-GCM", iv: nonce, additionalData: aad }, key.bundleKey, ctWithTag),
  );
  const len = new DataView(plain.buffer, plain.byteOffset, plain.byteLength).getUint32(0, false);
  if (len > plain.length - 4 || tsb1PaddedLength(len) !== plain.length) throw new Error("bad bucket");
  for (let i = 4 + len; i < plain.length; i++) {
    if (plain[i] !== 0) throw new Error("non-zero padding");
  }
  return plain.slice(4, 4 + len);
}

function openWs(v: { id: string; token: string }) {
  return call(`/v1/vault/${v.id}/ws`, { headers: { upgrade: "websocket" } }, v.token).then((res) => {
    expect(res.status).toBe(101);
    const ws = res.webSocket!;
    const queue: string[] = [];
    const waiters: ((m: string) => void)[] = [];
    ws.addEventListener("message", (e) => {
      const text = String(e.data);
      const w = waiters.shift();
      if (w) w(text);
      else queue.push(text);
    });
    ws.accept();
    const next = (): Promise<string> =>
      queue.length > 0
        ? Promise.resolve(queue.shift()!)
        : new Promise((resolve, reject) => {
            const t = setTimeout(() => reject(new Error("websocket message timeout")), 5000);
            waiters.push((m) => {
              clearTimeout(t);
              resolve(m);
            });
          });
    return { ws, next };
  });
}

// ---- 1. Synthetic E2E crypto, zero-knowledge boundaries, data minimization & logging -------

describe("synthetic E2E TSB1 flow & zero-knowledge boundaries", () => {
  it("transports real HKDF+AES-256-GCM TSB1 bundles end-to-end without leaking plaintext or bearer token anywhere", async () => {
    const key = await deriveSyncKey();
    const vault = { id: key.vaultId, token: key.relayToken };

    const sensitiveMarker = "SYNTHETIC-CONFIDENTIAL-NOTE-8842";
    const deviceMarker = "mac-synth-device-01";
    const bundle = {
      id: "bundle-synth-1",
      device: deviceMarker,
      records: [
        {
          key: { kind: "meetingNote", id: "m1/n1" },
          version: { counter: 1, device: deviceMarker },
          profile: "privat",
          op: `${deviceMarker}:1`,
          payload: btoa(JSON.stringify({ id: "m1/n1", title: "Synth", text: sensitiveMarker, profile: "privat" })),
        },
      ],
    };
    const sealed = await sealTSB1(encodeUtf8(JSON.stringify(bundle)), key);
    const blobName = newName();

    const ws = await openWs(vault);
    expect(JSON.parse(await ws.next())).toEqual({ type: "hello", seq: "0" });

    // Upload from Device A
    const up = await put(vault, blobName, sealed);
    expect(up.status).toBe(201);
    expect(await up.json()).toEqual({ seq: "1" });

    // Wakeup frame carries only seq, never blob name, plaintext, or token
    const wakeText = await ws.next();
    expect(JSON.parse(wakeText)).toEqual({ type: "new", seq: "1" });
    expect(wakeText).not.toContain(blobName);
    expect(wakeText).not.toContain(sensitiveMarker);
    expect(wakeText).not.toContain(key.relayToken);
    ws.ws.close(1000, "done");

    // Server-side inspection: R2 & DO SQLite contain neither plaintext nor bearer token
    const r2Obj = await env.BLOBS.get(`${vault.id}/${blobName}`);
    const r2Bytes = new Uint8Array(await r2Obj!.arrayBuffer());
    const r2Latin1 = new TextDecoder("latin1").decode(r2Bytes);
    expect(r2Latin1).not.toContain(sensitiveMarker);
    expect(r2Latin1).not.toContain(deviceMarker);
    expect(r2Latin1).not.toContain(key.relayToken);

    const stub = env.VAULT.get(env.VAULT.idFromName(vault.id));
    await runInDurableObject(stub, (_instance, state) => {
      const meta = JSON.stringify(state.storage.sql.exec("SELECT * FROM meta").toArray());
      const blobs = JSON.stringify(state.storage.sql.exec("SELECT * FROM blobs").toArray());
      const cleanup = JSON.stringify(state.storage.sql.exec("SELECT * FROM cleanup").toArray());
      for (const dump of [meta, blobs, cleanup]) {
        expect(dump).not.toContain(key.relayToken);
        expect(dump).not.toContain(sensitiveMarker);
        expect(dump).not.toContain(deviceMarker);
      }
      expect(meta).toContain(key.relayTokenSha256);
    });

    // Device B lists, downloads, opens, and verifies exact payload
    const page = (await (await list(vault, "?after=0&limit=500")).json()) as {
      items: { name: string; size: number; seq: string }[];
      next: string;
      more: boolean;
    };
    expect(page).toEqual({
      items: [{ name: blobName, size: sealed.length, seq: "1" }],
      next: "1",
      more: false,
    });
    const dl = await call(`/v1/vault/${vault.id}/blobs/${blobName}`, {}, vault.token);
    expect(dl.status).toBe(200);
    const downloaded = new Uint8Array(await dl.arrayBuffer());
    const opened = JSON.parse(new TextDecoder().decode(await openTSB1(downloaded, key)));
    expect(opened).toEqual(bundle);

    // Cross-vault AAD boundary: even if raw ciphertext is re-uploaded to Vault B, Vault B cannot decrypt it
    const otherKey = await deriveSyncKey();
    const otherVault = { id: otherKey.vaultId, token: otherKey.relayToken };
    expect((await put(otherVault, newName(), downloaded)).status).toBe(201);
    await expect(openTSB1(downloaded, otherKey)).rejects.toThrow();
  });

  it("produces zero console output on normal and error paths and sets security headers everywhere", async () => {
    const spies = [
      vi.spyOn(console, "log"),
      vi.spyOn(console, "warn"),
      vi.spyOn(console, "error"),
      vi.spyOn(console, "info"),
      vi.spyOn(console, "debug"),
    ];
    try {
      const key = await deriveSyncKey();
      const v = { id: key.vaultId, token: key.relayToken };
      const name = newName();
      const body = await sealTSB1(encodeUtf8("hello"), key);

      const responses = [
        await call("/v1/health"),
        await call("/v1/health", { method: "HEAD" }),
        await call("/nope"),
        await call(`/v1/vault/${v.id}/usage`, { method: "POST" }, v.token),
        await call(`/v1/vault/${v.id}/usage`),
        await call(`/v1/vault/${v.id}/usage`, {}, v.token),
        await call(`/v1/vault/${v.id}/usage`, {}, hex(32)),
        await put(v, name, body),
        await put(v, name, makeBlob(64, 0x99)), // 409
        await put(v, newName(), makeBlob(10)), // 400 bad_blob
        await call(`/v1/vault/${v.id}/blobs/${name}`, {}, v.token), // 200 download
        await call(`/v1/vault/${v.id}/blobs/${newName()}`, {}, v.token), // 404
        await call(`/v1/vault/${v.id}/ws`, {}, v.token), // 426
        await del(v, [name]),
      ];

      for (const res of responses) {
        expect(res.headers.get("cache-control"), `status ${res.status}`).toBe("no-store");
        expect(res.headers.get("x-content-type-options"), `status ${res.status}`).toBe("nosniff");
        await res.arrayBuffer();
      }

      for (const spy of spies) expect(spy).not.toHaveBeenCalled();
    } finally {
      for (const spy of spies) spy.mockRestore();
    }
  });
});

// ---- 2. Offline retry, device revocation, deletion & self-healing alarms --------------------

describe("offline retry, device revocation, and self-healing deletion", () => {
  it("device revocation rotates to a new vault and wipes the old vault completely", async () => {
    const oldKey = await deriveSyncKey();
    const oldVault = { id: oldKey.vaultId, token: oldKey.relayToken };
    const newKey = await deriveSyncKey();
    const newVault = { id: newKey.vaultId, token: newKey.relayToken };

    const names = [newName(), newName(), newName()];
    for (const n of names) {
      expect((await put(oldVault, n, await sealTSB1(encodeUtf8(`old-${n}`), oldKey))).status).toBe(201);
    }

    // Revoked device holds an open WS on the old vault
    const revokedWs = await openWs(oldVault);
    expect(JSON.parse(await revokedWs.next())).toEqual({ type: "hello", seq: "3" });

    // Trusted device migrates snapshot to new vault & wipes old vault
    const snapName = newName();
    expect((await put(newVault, snapName, await sealTSB1(encodeUtf8("snapshot-v2"), newKey))).status).toBe(201);
    const wipe = await del(oldVault, names);
    expect(wipe.status).toBe(200);
    expect(await wipe.json()).toEqual({ deleted: 3 });

    // Revoked device sees deleted wake-up, old vault is empty in SQLite and R2, and old token is 403 on new vault
    expect(JSON.parse(await revokedWs.next())).toEqual({ type: "deleted", count: 3 });
    revokedWs.ws.close(1000, "done");

    expect(await (await list(oldVault)).json()).toEqual({ items: [], next: "0", more: false });
    expect(await (await call(`/v1/vault/${oldVault.id}/usage`, {}, oldVault.token)).json()).toMatchObject({
      bytes: 0,
      count: 0,
    });
    expect((await env.BLOBS.list({ prefix: `${oldVault.id}/` })).objects).toHaveLength(0);
    expect((await list(newVault, "")).status).toBe(200);
    expect((await call(`/v1/vault/${newVault.id}/blobs`, {}, oldVault.token)).status).toBe(403);
    expect((await call(`/v1/vault/${newVault.id}/blobs/${snapName}`, {}, oldVault.token)).status).toBe(403);
  });

  it("self-heals orphaned R2 objects via DO alarm after an interrupted wipe on an abandoned vault", async () => {
    const key = await deriveSyncKey();
    const v = { id: key.vaultId, token: key.relayToken };
    const names = [newName(), newName()];
    for (const n of names) {
      expect((await put(v, n, makeBlob(560))).status).toBe(201);
    }

    const stub = env.VAULT.get(env.VAULT.idFromName(v.id));
    // Simulate R2 outage during DELETE (as in rotateKey wipe with `try?`)
    await runInDurableObject(stub, async (instance) => {
      const w = instance as unknown as { env: typeof env };
      const orig = w.env;
      w.env = Object.create(orig, {
        BLOBS: { value: { delete: async () => { throw new Error("r2 unavailable"); } } },
      });
      try {
        const res = await instance.fetch(
          new Request(`${BASE}/v1/vault/${v.id}/blobs`, {
            method: "DELETE",
            headers: { "x-relay-token-sha256": key.relayTokenSha256 },
            body: JSON.stringify({ names }),
          }),
        );
        expect(res.status).toBe(500);
        // Even while R2 is still down, pure-SQLite reads stay consistent and available (deleted blobs never visible)
        const listDuringOutage = await instance.fetch(
          new Request(`${BASE}/v1/vault/${v.id}/blobs`, {
            headers: { "x-relay-token-sha256": key.relayTokenSha256 },
          }),
        );
        expect(listDuringOutage.status).toBe(200);
        expect(await listDuringOutage.json()).toEqual({ items: [], next: "0", more: false });
        const dlDuringOutage = await instance.fetch(
          new Request(`${BASE}/v1/vault/${v.id}/blobs/${names[0]}`, {
            headers: { "x-relay-token-sha256": key.relayTokenSha256 },
          }),
        );
        expect(dlDuringOutage.status).toBe(404);
      } finally {
        w.env = orig;
      }
    });

    // R2 still holds the objects right now; no client will ever touch this abandoned vault again
    expect((await env.BLOBS.list({ prefix: `${v.id}/` })).objects).toHaveLength(2);

    // Alarm fires once R2 is healthy -> all orphaned R2 objects erased automatically!
    const ran = await runDurableObjectAlarm(stub);
    expect(ran).toBe(true);
    expect((await env.BLOBS.list({ prefix: `${v.id}/` })).objects).toHaveLength(0);
    await runInDurableObject(stub, (_i, state) => {
      expect(state.storage.sql.exec("SELECT name FROM cleanup").toArray()).toEqual([]);
    });
  });

  it("recovers orphaned R2 uploads after cold DO restart via constructor + alarm", async () => {
    const key = await deriveSyncKey();
    const v = { id: key.vaultId, token: key.relayToken };
    const name = newName();
    const stub = env.VAULT.get(env.VAULT.idFromName(v.id));

    await runInDurableObject(stub, (_i, state) => {
      state.storage.sql.exec(
        "CREATE TRIGGER abort_commit BEFORE INSERT ON blobs BEGIN SELECT RAISE(ABORT, 'crash'); END",
      );
    });
    expect((await put(v, name, makeBlob(560))).status).toBe(500);
    expect(await env.BLOBS.head(`${v.id}/${name}`)).not.toBeNull();

    // Simulate cold DO restart: fresh VaultDO reloads orphanCleanup from SQLite and alarm() cleans R2
    await runInDurableObject(stub, async (_i, state) => {
      const fresh = new VaultDO(state, env);
      await fresh.alarm();
      expect(state.storage.sql.exec("SELECT name FROM cleanup").toArray()).toEqual([]);
    });
    expect(await env.BLOBS.head(`${v.id}/${name}`)).toBeNull();
  });

  it("reconciles > 1000 cleanup rows in <= 1000-key R2 batches with incremental progress on partial failure", async () => {
    const key = await deriveSyncKey();
    const v = { id: key.vaultId, token: key.relayToken };
    await call(`/v1/vault/${v.id}/usage`, {}, v.token); // bind
    const stub = env.VAULT.get(env.VAULT.idFromName(v.id));

    const names = Array.from({ length: 1250 }, newName);
    await runInDurableObject(stub, (_i, state) => {
      state.storage.transactionSync(() => {
        for (const n of names) state.storage.sql.exec("INSERT INTO cleanup VALUES (?)", n);
      });
    });

    // Track R2 delete batch sizes and fail the 2nd batch once
    const batchSizes: number[] = [];
    await runInDurableObject(stub, async (instance) => {
      const w = instance as unknown as { env: typeof env };
      const orig = w.env;
      let calls = 0;
      w.env = Object.create(orig, {
        BLOBS: {
          value: {
            delete: async (keys: string | string[]) => {
              const arr = Array.isArray(keys) ? keys : [keys];
              batchSizes.push(arr.length);
              expect(arr.length).toBeLessThanOrEqual(1000);
              calls++;
              if (calls === 2) throw new Error("transient batch 2 error");
              await orig.BLOBS.delete(arr);
            },
          },
        },
      });
      // Force reload orphanCleanup via a fresh VaultDO or failed delete; invoke via list after eviction:
      try {
        (instance as unknown as { orphanCleanup: boolean }).orphanCleanup = true;
        const res = await instance.fetch(
          new Request(`${BASE}/v1/vault/${v.id}/blobs`, {
            headers: { "x-relay-token-sha256": key.relayTokenSha256 },
          }),
        );
        expect(res.status).toBe(200);
      } finally {
        w.env = orig;
      }
    });

    // Batch 1 (1000) succeeded & was removed from cleanup; batch 2 (250) failed and remains for alarm retry
    expect(batchSizes).toEqual([1000, 250]);
    await runInDurableObject(stub, (_i, state) => {
      const left = state.storage.sql.exec<{ c: number }>("SELECT COUNT(*) AS c FROM cleanup").one().c;
      expect(left).toBe(250);
    });

    // Alarm finishes the remaining 250 cleanly
    expect(await runDurableObjectAlarm(stub)).toBe(true);
    await runInDurableObject(stub, (_i, state) => {
      const left = state.storage.sql.exec<{ c: number }>("SELECT COUNT(*) AS c FROM cleanup").one().c;
      expect(left).toBe(0);
    });
  });

  it("re-arms a cleanup alarm on cold DO restart when a crash left cleanup rows without a timer", async () => {
    const key = await deriveSyncKey();
    const v = { id: key.vaultId, token: key.relayToken };
    const name = newName();
    const r2Key = `${v.id}/${name}`;
    await call(`/v1/vault/${v.id}/usage`, {}, v.token); // bind + persist vault_id
    await env.BLOBS.put(r2Key, makeBlob(560));
    const stub = env.VAULT.get(env.VAULT.idFromName(v.id));

    await runInDurableObject(stub, async (_i, state) => {
      state.storage.sql.exec("INSERT OR REPLACE INTO cleanup VALUES (?)", name);
      await state.storage.deleteAlarm();
      new VaultDO(state, env); // simulate cold restart with orphanCleanup loaded from SQLite
      for (let i = 0; i < 50 && (await state.storage.getAlarm()) === null; i++) {
        await new Promise((r) => setTimeout(r, 5));
      }
      expect(await state.storage.getAlarm()).not.toBeNull();
    });

    expect(await runDurableObjectAlarm(stub)).toBe(true);
    expect(await env.BLOBS.head(r2Key)).toBeNull();
    await runInDurableObject(stub, (_i, state) => {
      expect(state.storage.sql.exec("SELECT name FROM cleanup").toArray()).toEqual([]);
    });
  });

  it("does not head-of-line block reads behind slow alarm reconciliation or slow opportunistic R2 cleanup", async () => {
    const key = await deriveSyncKey();
    const v = { id: key.vaultId, token: key.relayToken };
    const orphanName = newName();
    const existingName = newName();
    expect((await put(v, existingName, makeBlob(560, 0x44))).status).toBe(201);
    await env.BLOBS.put(`${v.id}/${orphanName}`, makeBlob(560, 0x45));
    const stub = env.VAULT.get(env.VAULT.idFromName(v.id));

    await runInDurableObject(stub, async (instance, state) => {
      state.storage.sql.exec("INSERT OR REPLACE INTO cleanup VALUES (?)", orphanName);
      (instance as unknown as { orphanCleanup: boolean }).orphanCleanup = true;
      const w = instance as unknown as { env: typeof env };
      const orig = w.env;
      let release!: () => void;
      let entered!: () => void;
      const enteredP = new Promise<void>((r) => (entered = r));
      const hold = new Promise<void>((r) => (release = r));

      w.env = Object.create(orig, {
        BLOBS: {
          value: {
            put: (...args: Parameters<typeof orig.BLOBS.put>) => orig.BLOBS.put(...args),
            get: (...args: Parameters<typeof orig.BLOBS.get>) => orig.BLOBS.get(...args),
            head: (...args: Parameters<typeof orig.BLOBS.head>) => orig.BLOBS.head(...args),
            delete: async (keys: string | string[]) => {
              entered();
              await hold;
              await orig.BLOBS.delete(keys);
            },
          },
        },
      });
      const headers = { "x-relay-token-sha256": key.relayTokenSha256 };
      try {
        // Alarm reconciliation is in flight and slow: SQLite reads must not queue behind it.
        const alarmP = instance.alarm();
        await enteredP;
        const t0 = Date.now();
        const [usageRes, listRes, dlRes] = await Promise.all([
          instance.fetch(new Request(`${BASE}/v1/vault/${v.id}/usage`, { headers })),
          instance.fetch(new Request(`${BASE}/v1/vault/${v.id}/blobs`, { headers })),
          instance.fetch(new Request(`${BASE}/v1/vault/${v.id}/blobs/${existingName}`, { headers })),
        ]);
        expect(usageRes.status).toBe(200);
        expect(listRes.status).toBe(200);
        expect(dlRes.status).toBe(200);
        expect(Date.now() - t0).toBeLessThan(500);
        release();
        await alarmP;
        expect(await orig.BLOBS.head(`${v.id}/${orphanName}`)).toBeNull();

        // A GET-triggered cleanup that hangs on R2 also returns the SQLite read promptly.
        await env.BLOBS.put(`${v.id}/${orphanName}`, makeBlob(560, 0x46));
        state.storage.sql.exec("INSERT OR REPLACE INTO cleanup VALUES (?)", orphanName);
        (instance as unknown as { orphanCleanup: boolean }).orphanCleanup = true;
        let release2!: () => void;
        let entered2!: () => void;
        const entered2P = new Promise<void>((r) => (entered2 = r));
        const hold2 = new Promise<void>((r) => (release2 = r));
        w.env = Object.create(orig, {
          BLOBS: {
            value: {
              put: (...args: Parameters<typeof orig.BLOBS.put>) => orig.BLOBS.put(...args),
              get: (...args: Parameters<typeof orig.BLOBS.get>) => orig.BLOBS.get(...args),
              head: (...args: Parameters<typeof orig.BLOBS.head>) => orig.BLOBS.head(...args),
              delete: async (keys: string | string[]) => {
                entered2();
                await hold2;
                await orig.BLOBS.delete(keys);
              },
            },
          },
        });
        const started = Date.now();
        const readRes = await instance.fetch(new Request(`${BASE}/v1/vault/${v.id}/usage`, { headers }));
        expect(readRes.status).toBe(200);
        await entered2P;
        expect(Date.now() - started).toBeLessThan(500);
        const second = await instance.fetch(new Request(`${BASE}/v1/vault/${v.id}/blobs`, { headers }));
        expect(second.status).toBe(200);
        release2();
        for (let i = 0; i < 50; i++) {
          const left = state.storage.sql.exec<{ c: number }>("SELECT COUNT(*) AS c FROM cleanup").one().c;
          if (left === 0) break;
          await new Promise((r) => setTimeout(r, 5));
        }
        expect(state.storage.sql.exec("SELECT name FROM cleanup").toArray()).toEqual([]);
      } finally {
        w.env = orig;
      }
    });
  });

  it("returns 500 storage_error (not 404) when a committed blob is missing or size-mismatched in R2 so clients hold cursor", async () => {
    const key = await deriveSyncKey();
    const v = { id: key.vaultId, token: key.relayToken };
    const name = newName();
    expect((await put(v, name, makeBlob(560, 0x33))).status).toBe(201);

    // Out-of-band R2 object loss while SQLite still holds the committed row
    await env.BLOBS.delete(`${v.id}/${name}`);
    const missing = await call(`/v1/vault/${v.id}/blobs/${name}`, {}, v.token);
    expect(missing.status).toBe(500);
    expect(await missing.json()).toEqual({ error: "storage_error" });

    // Corrupted/truncated R2 object (size mismatch) -> 500 storage_error, and idempotent PUT repairs it directly!
    await env.BLOBS.put(`${v.id}/${name}`, makeBlob(100, 0x33));
    const truncated = await call(`/v1/vault/${v.id}/blobs/${name}`, {}, v.token);
    expect(truncated.status).toBe(500);
    expect(await truncated.json()).toEqual({ error: "storage_error" });

    expect((await put(v, name, makeBlob(560, 0x33))).status).toBe(200);
    const repaired = await call(`/v1/vault/${v.id}/blobs/${name}`, {}, v.token);
    expect(repaired.status).toBe(200);
    expect(new Uint8Array(await repaired.arrayBuffer())).toEqual(makeBlob(560, 0x33));
  });
});

// ---- 3. Stream, framing, input & admission hardening ----------------------------------------

describe("stream, framing, and admission hardening", () => {
  it("handles aborted PUT streams cleanly without leaking upload slots or crashing DO", async () => {
    const key = await deriveSyncKey();
    const v = { id: key.vaultId, token: key.relayToken };
    const stub = env.VAULT.get(env.VAULT.idFromName(v.id));

    await runInDurableObject(stub, async (instance) => {
      const headers = { "x-relay-token-sha256": key.relayTokenSha256 };
      let pullCount = 0;
      const failingStream = new ReadableStream<Uint8Array>({
        pull(c) {
          pullCount++;
          if (pullCount === 1) c.enqueue(makeBlob(64));
          else c.error(new Error("client reset"));
        },
      });
      const res = await instance.fetch(
        new Request(`${BASE}/v1/vault/${v.id}/blobs/${newName()}`, {
          method: "PUT",
          headers,
          body: failingStream,
          duplex: "half",
        } as RequestInit),
      );
      expect(res.status).toBe(400);
      expect(await res.json()).toEqual({ error: "bad_request" });
    });

    // Upload slots must be released and vault remains fully usable
    expect((await put(v, newName(), makeBlob(560))).status).toBe(201);
    expect((await put(v, newName(), makeBlob(560))).status).toBe(201);
  });

  it("aborts non-TSB1 chunked upload on the first chunk without pulling remaining megabytes", async () => {
    const key = await deriveSyncKey();
    const v = { id: key.vaultId, token: key.relayToken };
    const stub = env.VAULT.get(env.VAULT.idFromName(v.id));

    await runInDurableObject(stub, async (instance) => {
      let pulls = 0;
      let cancelled = false;
      const stream = new ReadableStream<Uint8Array>({
        pull(c) {
          pulls++;
          if (pulls <= 100) c.enqueue(new Uint8Array(64 * KiB).fill(0x58)); // "XXXX"
          else c.close();
        },
        cancel() {
          cancelled = true;
        },
      });
      const res = await instance.fetch(
        new Request(`${BASE}/v1/vault/${v.id}/blobs/${newName()}`, {
          method: "PUT",
          headers: { "x-relay-token-sha256": key.relayTokenSha256 },
          body: stream,
          duplex: "half",
        } as RequestInit),
      );
      expect(res.status).toBe(400);
      expect(await res.json()).toEqual({ error: "bad_blob" });
      expect(cancelled).toBe(true);
      expect(pulls).toBeLessThanOrEqual(2); // cancelled immediately on chunk 1, never pulled 100 chunks
    });
  });

  it("handles misleading Content-Length headers safely (both under-declared and over-declared)", async () => {
    const key = await deriveSyncKey();
    const v = { id: key.vaultId, token: key.relayToken };

    // Over-declared Content-Length (claims 2 MiB, actually sends 64 bytes in 2 chunks)
    const exact = makeBlob(64, 0x77);
    const overStream = new ReadableStream<Uint8Array>({
      start(c) {
        c.enqueue(exact.subarray(0, 10));
        c.enqueue(exact.subarray(10));
        c.close();
      },
    });
    const name = newName();
    const okRes = await call(
      `/v1/vault/${v.id}/blobs/${name}`,
      {
        method: "PUT",
        headers: { "content-length": String(2 * MiB) },
        body: overStream,
        duplex: "half",
      } as RequestInit,
      v.token,
    );
    expect(okRes.status).toBe(201);
    const dl = await call(`/v1/vault/${v.id}/blobs/${name}`, {}, v.token);
    expect(new Uint8Array(await dl.arrayBuffer())).toEqual(exact);
    expect(await (await call(`/v1/vault/${v.id}/usage`, {}, v.token)).json()).toMatchObject({ bytes: 64, count: 1 });

    // Under-declared Content-Length (claims 64 bytes, actually sends 8 MiB + 1)
    const huge = makeBlob(8 * MiB + 1);
    const underStream = new ReadableStream<Uint8Array>({
      start(c) {
        c.enqueue(huge.subarray(0, 4 * MiB));
        c.enqueue(huge.subarray(4 * MiB));
        c.close();
      },
    });
    const tooBig = await call(
      `/v1/vault/${v.id}/blobs/${newName()}`,
      {
        method: "PUT",
        headers: { "content-length": "64" },
        body: underStream,
        duplex: "half",
      } as RequestInit,
      v.token,
    );
    expect(tooBig.status).toBe(413);
  });

  it("validates vaultId and blobName inside VaultDO directly and caps concurrent slow DELETEs", async () => {
    const key = await deriveSyncKey();
    const v = { id: key.vaultId, token: key.relayToken };
    const stub = env.VAULT.get(env.VAULT.idFromName(v.id));

    await runInDurableObject(stub, async (instance) => {
      const headers = { "x-relay-token-sha256": key.relayTokenSha256 };
      // Direct defense-in-depth validation
      expect((await instance.fetch(new Request(`${BASE}/v1/vault/NOTHEX/usage`, { headers }))).status).toBe(400);
      expect((await instance.fetch(new Request(`${BASE}/v1/vault/${v.id}/blobs/bad.txt`, { headers }))).status).toBe(
        400,
      );

      // DELETE Content-Length fast-fail > 128 KiB
      const bigDel = await instance.fetch(
        new Request(`${BASE}/v1/vault/${v.id}/blobs`, {
          method: "DELETE",
          headers: { ...headers, "content-length": String(128 * KiB + 1) },
          body: "{}",
        }),
      );
      expect(bigDel.status).toBe(413);

      // Cap 4 simultaneous slow DELETE streams (5th receives 429) while PUT still succeeds
      const controllers: ReadableStreamDefaultController<Uint8Array>[] = [];
      const pendingDeletes: Promise<Response>[] = [];
      for (let i = 0; i < 4; i++) {
        let ctrl!: ReadableStreamDefaultController<Uint8Array>;
        const body = new ReadableStream<Uint8Array>({ start(c) { ctrl = c; } });
        controllers.push(ctrl);
        pendingDeletes.push(
          instance.fetch(new Request(`${BASE}/v1/vault/${v.id}/blobs`, { method: "DELETE", headers, body })),
        );
      }
      const fifth = await instance.fetch(
        new Request(`${BASE}/v1/vault/${v.id}/blobs`, {
          method: "DELETE",
          headers,
          body: JSON.stringify({ names: [] }),
        }),
      );
      expect(fifth.status).toBe(429);
      expect(fifth.headers.get("retry-after")).toBe("1");

      // PUT is not blocked by DELETE admission slots
      const putOk = await instance.fetch(
        new Request(`${BASE}/v1/vault/${v.id}/blobs/${newName()}`, {
          method: "PUT",
          headers,
          body: makeBlob(560),
        }),
      );
      expect(putOk.status).toBe(201);

      for (const ctrl of controllers) {
        ctrl.enqueue(encodeUtf8(JSON.stringify({ names: [] })));
        ctrl.close();
      }
      for (const p of pendingDeletes) expect((await p).status).toBe(200);
    });
  });
});

// ---- 4. Non-blocking reads during uploads & bounded parallel normal usage -------------------

describe("concurrency and bounded parallel normal usage", () => {
  it("does not head-of-line block GET usage/list/download/ws while an R2 PUT is in flight", async () => {
    const key = await deriveSyncKey();
    const v = { id: key.vaultId, token: key.relayToken };
    const existingName = newName();
    expect((await put(v, existingName, makeBlob(560, 0x55))).status).toBe(201);

    const stub = env.VAULT.get(env.VAULT.idFromName(v.id));
    await runInDurableObject(stub, async (instance) => {
      const w = instance as unknown as { env: typeof env };
      const orig = w.env;
      let releasePut!: () => void;
      let putEnteredR2!: () => void;
      const entered = new Promise<void>((r) => (putEnteredR2 = r));
      const hold = new Promise<void>((r) => (releasePut = r));

      w.env = Object.create(orig, {
        BLOBS: {
          value: {
            put: async (...args: Parameters<typeof orig.BLOBS.put>) => {
              putEnteredR2();
              await hold;
              return orig.BLOBS.put(...args);
            },
            get: (...args: Parameters<typeof orig.BLOBS.get>) => orig.BLOBS.get(...args),
            head: (...args: Parameters<typeof orig.BLOBS.head>) => orig.BLOBS.head(...args),
            delete: (...args: Parameters<typeof orig.BLOBS.delete>) => orig.BLOBS.delete(...args),
          },
        },
      });
      try {
        const headers = { "x-relay-token-sha256": key.relayTokenSha256 };
        const inFlightPut = instance.fetch(
          new Request(`${BASE}/v1/vault/${v.id}/blobs/${newName()}`, {
            method: "PUT",
            headers,
            body: makeBlob(560, 0x66),
          }),
        );
        await entered;

        // While PUT is suspended inside BLOBS.put (with a row in `cleanup`), ALL reads must complete immediately!
        const [usageRes, listRes, dlRes] = await Promise.all([
          instance.fetch(new Request(`${BASE}/v1/vault/${v.id}/usage`, { headers })),
          instance.fetch(new Request(`${BASE}/v1/vault/${v.id}/blobs`, { headers })),
          instance.fetch(new Request(`${BASE}/v1/vault/${v.id}/blobs/${existingName}`, { headers })),
        ]);
        expect(usageRes.status).toBe(200);
        expect(await usageRes.json()).toMatchObject({ count: 1, bytes: 560 });
        expect(listRes.status).toBe(200);
        expect(((await listRes.json()) as { items: unknown[] }).items).toHaveLength(1);
        expect(dlRes.status).toBe(200);
        expect(new Uint8Array(await dlRes.arrayBuffer())).toEqual(makeBlob(560, 0x55));

        releasePut();
        const putRes = await inFlightPut;
        expect(putRes.status).toBe(201);
        expect(await putRes.json()).toEqual({ seq: "2" });
      } finally {
        w.env = orig;
      }
    });
  });

  it("handles 6 parallel vaults with 3 paired devices each (normal sync + retry + compaction) cleanly", async () => {
    const keys = await Promise.all(Array.from({ length: 6 }, () => deriveSyncKey()));
    await Promise.all(
      keys.map(async (key) => {
        const v = { id: key.vaultId, token: key.relayToken };
        const ws = await openWs(v);
        expect(JSON.parse(await ws.next())).toEqual({ type: "hello", seq: "0" });

        // Device A & B upload 3 sealed bundles each (including 1 idempotent retry)
        const uploadedNames: string[] = [];
        for (let i = 0; i < 6; i++) {
          const name = newName();
          const sealed = await sealTSB1(encodeUtf8(JSON.stringify({ idx: i, device: i % 2 === 0 ? "mac" : "ios" })), key);
          const res = await put(v, name, sealed);
          expect(res.status).toBe(201);
          uploadedNames.push(name);
          if (i === 2) {
            // Simulate dropped response -> idempotent retry
            const retry = await put(v, name, sealed);
            expect(retry.status).toBe(200);
          }
        }

        // Device C pulls via cursor pagination (limit=2) and verifies every blob decrypts
        let cursor = "0";
        const pulled: number[] = [];
        for (;;) {
          const page = (await (await list(v, `?after=${cursor}&limit=2`)).json()) as {
            items: { name: string; seq: string }[];
            next: string;
            more: boolean;
          };
          for (const item of page.items) {
            const raw = new Uint8Array(await (await call(`/v1/vault/${v.id}/blobs/${item.name}`, {}, v.token)).arrayBuffer());
            const parsed = JSON.parse(new TextDecoder().decode(await openTSB1(raw, key))) as { idx: number };
            pulled.push(parsed.idx);
          }
          cursor = page.next;
          if (!page.more) break;
        }
        expect(pulled).toEqual([0, 1, 2, 3, 4, 5]);

        // Compaction deletes first 4 blobs
        expect(await (await del(v, uploadedNames.slice(0, 4))).json()).toEqual({ deleted: 4 });
        const usage = (await (await call(`/v1/vault/${v.id}/usage`, {}, v.token)).json()) as { count: number; seq: string };
        expect(usage).toMatchObject({ count: 2, seq: "6" });
        ws.ws.close(1000, "done");
      }),
    );
  });
});
