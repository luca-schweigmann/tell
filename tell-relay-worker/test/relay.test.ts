import { env, exports } from "cloudflare:workers";
import { runInDurableObject } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { VaultDO } from "../src/vault-do";
import { DEFAULT_QUOTA_BYTES, quotaBytes } from "../src/common";

const BASE = "https://relay.test";
const MiB = 1024 * 1024;

const hex = (n: number) => {
  const b = crypto.getRandomValues(new Uint8Array(n));
  return [...b].map((x) => x.toString(16).padStart(2, "0")).join("");
};
const newVault = () => ({ id: hex(16), token: hex(32) });
const newName = () => `${hex(16)}.tsb`;

function blob(size: number, fill = 0x41): Uint8Array {
  const out = new Uint8Array(size).fill(fill);
  out.set([0x54, 0x53, 0x42, 0x31]);
  return out;
}

async function sha256Hex(data: Uint8Array | string): Promise<string> {
  const bytes = typeof data === "string" ? new TextEncoder().encode(data) : data;
  const d = new Uint8Array(await crypto.subtle.digest("SHA-256", bytes));
  return [...d].map((x) => x.toString(16).padStart(2, "0")).join("");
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

async function seed(v: { id: string; token: string }, count: number): Promise<string[]> {
  const names: string[] = [];
  for (let i = 0; i < count; i++) {
    const name = newName();
    const res = await put(v, name, blob(64 + i, 0x30 + (i % 10)));
    expect(res.status).toBe(201);
    names.push(name);
  }
  return names;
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

describe("health and routing", () => {
  it("health is 200 ok without auth", async () => {
    const res = await call("/v1/health");
    expect(res.status).toBe(200);
    expect(await res.text()).toBe("ok");
  });

  it("unknown route 404, wrong method 405", async () => {
    const v = newVault();
    expect((await call("/nope")).status).toBe(404);
    expect((await call(`/v1/vault/${v.id}/usage`, { method: "POST" }, v.token)).status).toBe(405);
  });

  it("default quota is 1 GiB", () => {
    expect(quotaBytes({})).toBe(1_073_741_824);
    expect(DEFAULT_QUOTA_BYTES).toBe(1_073_741_824);
    expect(quotaBytes({ QUOTA_BYTES: "garbage" })).toBe(DEFAULT_QUOTA_BYTES);
  });
});

describe("auth", () => {
  it("missing header is 401", async () => {
    const v = newVault();
    const res = await call(`/v1/vault/${v.id}/usage`);
    expect(res.status).toBe(401);
    expect(await res.json()).toEqual({ error: "unauthorized" });
  });

  it("malformed bearer is 401", async () => {
    const v = newVault();
    for (const bad of ["Bearer short", `Bearer ${hex(32).toUpperCase()}`, `Basic ${v.token}`, v.token, `Bearer ${hex(33)}`]) {
      const res = await call(`/v1/vault/${v.id}/usage`, { headers: { authorization: bad } });
      expect(res.status, bad).toBe(401);
    }
  });

  it("wrong token for a bound vault is 403, TOFU binds the first token", async () => {
    const v = newVault();
    expect((await call(`/v1/vault/${v.id}/usage`, {}, v.token)).status).toBe(200);
    const res = await call(`/v1/vault/${v.id}/usage`, {}, hex(32));
    expect(res.status).toBe(403);
    expect(await res.json()).toEqual({ error: "forbidden" });
    expect((await call(`/v1/vault/${v.id}/usage`, {}, v.token)).status).toBe(200);
    // wrong token cannot read or write either
    const name = newName();
    expect((await put(v, name, blob(64))).status).toBe(201);
    expect((await call(`/v1/vault/${v.id}/blobs/${name}`, {}, hex(32))).status).toBe(403);
    expect((await call(`/v1/vault/${v.id}/blobs`, {}, hex(32))).status).toBe(403);
    expect((await call(`/v1/vault/${v.id}/blobs/${newName()}`, { method: "PUT", body: blob(64) }, hex(32))).status).toBe(403);
    expect((await call(`/v1/vault/${v.id}/blobs`, { method: "DELETE", body: JSON.stringify({ names: [name] }) }, hex(32))).status).toBe(403);
  });

  it("storage holds the SHA-256 of the token, never the token", async () => {
    const v = newVault();
    await put(v, newName(), blob(64));
    const stub = env.VAULT.get(env.VAULT.idFromName(v.id));
    await runInDurableObject(stub, async (_instance, state) => {
      const meta = state.storage.sql.exec<{ key: string; value: string }>("SELECT key, value FROM meta").toArray();
      expect(meta.find((r) => r.key === "token_sha256")?.value).toBe(await sha256Hex(v.token));
      expect(JSON.stringify(meta)).not.toContain(v.token);
      const rows = state.storage.sql.exec("SELECT * FROM blobs").toArray();
      expect(JSON.stringify(rows)).not.toContain(v.token);
    });
  });

  it("invalid vault id or blob name is 400", async () => {
    const v = newVault();
    expect((await call(`/v1/vault/${"g".repeat(32)}/usage`, {}, v.token)).status).toBe(400);
    expect((await call(`/v1/vault/${hex(15)}/blobs`, {}, v.token)).status).toBe(400);
    expect((await call(`/v1/vault/${v.id.toUpperCase()}/usage`, {}, v.token)).status).toBe(400);
    const res = await call(`/v1/vault/${v.id}/blobs/not-a-name.tsb`, {}, v.token);
    expect(res.status).toBe(400);
    expect(await res.json()).toEqual({ error: "bad_request" });
    expect((await call(`/v1/vault/${v.id}/blobs/${hex(16)}.bin`, { method: "PUT", body: blob(64) }, v.token)).status).toBe(400);
    expect((await call(`/v1/vault/${v.id}/blobs/${hex(16)}.tsb`.replace(".tsb", ".TSB"), {}, v.token)).status).toBe(400);
  });
});

describe("blobs", () => {
  it("download returns the exact uploaded bytes, stored in R2 under <vault>/<name>", async () => {
    const v = newVault();
    const name = newName();
    const body = blob(1104);
    crypto.getRandomValues(body.subarray(4));
    const res = await put(v, name, body);
    expect(res.status).toBe(201);
    expect(await res.json()).toEqual({ seq: "1" });

    const dl = await call(`/v1/vault/${v.id}/blobs/${name}`, {}, v.token);
    expect(dl.status).toBe(200);
    expect(dl.headers.get("content-type")).toBe("application/octet-stream");
    expect(new Uint8Array(await dl.arrayBuffer())).toEqual(body);

    const r2 = await env.BLOBS.get(`${v.id}/${name}`);
    expect(new Uint8Array(await r2!.arrayBuffer())).toEqual(body);
  });

  it("download of unknown name is 404", async () => {
    const v = newVault();
    const res = await call(`/v1/vault/${v.id}/blobs/${newName()}`, {}, v.token);
    expect(res.status).toBe(404);
    expect(await res.json()).toEqual({ error: "not_found" });
  });

  it("bad_blob: wrong magic and too short are 400", async () => {
    const v = newVault();
    const wrongMagic = blob(64);
    wrongMagic.set([0x58, 0x58, 0x58, 0x58]);
    for (const body of [wrongMagic, blob(47), new Uint8Array(0), new TextEncoder().encode("TSB1")]) {
      const res = await put(v, newName(), body);
      expect(res.status, `len ${body.length}`).toBe(400);
      expect(await res.json()).toEqual({ error: "bad_blob" });
    }
    expect((await put(v, newName(), blob(48))).status).toBe(201); // 48 bytes is the minimum
    expect((await (await call(`/v1/vault/${v.id}/usage`, {}, v.token)).json() as { count: number }).count).toBe(1);
  });

  it("too_large: 8 MiB + 1 is 413 (by content-length and by actual bytes), 8 MiB is accepted", async () => {
    const v = newVault();
    const tooBig = blob(8 * MiB + 1);
    const res = await put(v, newName(), tooBig);
    expect(res.status).toBe(413);
    expect(await res.json()).toEqual({ error: "too_large" });

    // chunked upload without content-length: the actual bytes are counted
    const stream = new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(tooBig.subarray(0, 4 * MiB));
        controller.enqueue(tooBig.subarray(4 * MiB));
        controller.close();
      },
    });
    const chunked = await call(
      `/v1/vault/${v.id}/blobs/${newName()}`,
      { method: "PUT", body: stream, duplex: "half" } as RequestInit,
      v.token,
    );
    expect(chunked.status).toBe(413);

    expect((await put(v, newName(), blob(8 * MiB))).status).toBe(201);
  });

  it("idempotent PUT: same bytes 200 with old seq, different bytes 409", async () => {
    const v = newVault();
    const name = newName();
    const body = blob(200, 0x55);
    expect(await (await put(v, name, body)).json()).toEqual({ seq: "1" });
    const other = await put(v, newName(), blob(100));
    expect(await other.json()).toEqual({ seq: "2" });

    const again = await put(v, name, body);
    expect(again.status).toBe(200);
    expect(await again.json()).toEqual({ seq: "1" });

    const conflict = await put(v, name, blob(200, 0x56));
    expect(conflict.status).toBe(409);
    expect(await conflict.json()).toEqual({ error: "conflict" });

    const usage = (await (await call(`/v1/vault/${v.id}/usage`, {}, v.token)).json()) as Record<string, unknown>;
    expect(usage).toMatchObject({ count: 2, bytes: 300, seq: "2" });
    // original bytes survive the conflict
    const dl = await call(`/v1/vault/${v.id}/blobs/${name}`, {}, v.token);
    expect(new Uint8Array(await dl.arrayBuffer())).toEqual(body);
  });

  it("R2 failure leaves no row and no quota usage", async () => {
    const v = newVault();
    await put(v, newName(), blob(64)); // bind vault
    const stub = env.VAULT.get(env.VAULT.idFromName(v.id));
    await runInDurableObject(stub, (instance) => {
      const original = (instance as unknown as { env: typeof env }).env;
      (instance as unknown as { env: unknown }).env = Object.create(original, {
        BLOBS: {
          value: {
            put: async () => {
              throw new Error("r2 down");
            },
            delete: async () => undefined,
          },
        },
      });
      (instance as unknown as { __orig: unknown }).__orig = original;
    });
    const res = await put(v, newName(), blob(500));
    expect(res.status).toBe(500);
    await runInDurableObject(stub, (instance) => {
      (instance as unknown as { env: unknown }).env = (instance as unknown as { __orig: unknown }).__orig;
    });
    const usage = (await (await call(`/v1/vault/${v.id}/usage`, {}, v.token)).json()) as Record<string, unknown>;
    expect(usage).toMatchObject({ count: 1, bytes: 64, seq: "1" });
    expect(((await (await list(v)).json()) as { items: unknown[] }).items).toHaveLength(1);
  });
});

describe("quota", () => {
  it("507 beyond the quota, exactly at the quota is allowed, DELETE frees it", async () => {
    const v = newVault();
    expect(quotaBytes(env)).toBe(9 * MiB);
    const big = newName();
    expect((await put(v, big, blob(8 * MiB))).status).toBe(201);
    expect((await put(v, newName(), blob(1 * MiB))).status).toBe(201); // total == quota

    const full = await put(v, newName(), blob(48));
    expect(full.status).toBe(507);
    expect(await full.json()).toEqual({ error: "quota_exceeded" });

    const usage = (await (await call(`/v1/vault/${v.id}/usage`, {}, v.token)).json()) as Record<string, unknown>;
    expect(usage).toMatchObject({ bytes: 9 * MiB, count: 2, quota: 9 * MiB });

    // an idempotent retry of an existing blob is not blocked by a full vault
    expect((await put(v, big, blob(8 * MiB))).status).toBe(200);

    expect(await (await del(v, [big])).json()).toEqual({ deleted: 1 });
    const after = (await (await call(`/v1/vault/${v.id}/usage`, {}, v.token)).json()) as Record<string, unknown>;
    expect(after).toMatchObject({ bytes: 1 * MiB, count: 1 });
    expect((await put(v, newName(), blob(2 * MiB))).status).toBe(201);
  });

  it("quota is per vault", async () => {
    const a = newVault();
    const b = newVault();
    expect((await put(a, newName(), blob(8 * MiB))).status).toBe(201);
    expect((await put(b, newName(), blob(8 * MiB))).status).toBe(201);
  });
});

describe("listing and cursor", () => {
  it("empty vault lists nothing and keeps the cursor", async () => {
    const v = newVault();
    expect(await (await list(v)).json()).toEqual({ items: [], next: "0", more: false });
    expect(await (await list(v, "?after=42")).json()).toEqual({ items: [], next: "42", more: false });
  });

  it("ascending by seq, paging with after/limit/more", async () => {
    const v = newVault();
    const names = await seed(v, 7);

    const all = (await (await list(v)).json()) as { items: { name: string; size: number; seq: string }[]; next: string; more: boolean };
    expect(all.items.map((i) => i.name)).toEqual(names);
    expect(all.items.map((i) => i.seq)).toEqual(["1", "2", "3", "4", "5", "6", "7"]);
    expect(all.items[0]).toEqual({ name: names[0], size: 64, seq: "1" });
    expect(all.next).toBe("7");
    expect(all.more).toBe(false);

    const p1 = (await (await list(v, "?limit=3")).json()) as typeof all;
    expect(p1.items.map((i) => i.seq)).toEqual(["1", "2", "3"]);
    expect(p1).toMatchObject({ next: "3", more: true });
    const p2 = (await (await list(v, `?after=${p1.next}&limit=3`)).json()) as typeof all;
    expect(p2.items.map((i) => i.seq)).toEqual(["4", "5", "6"]);
    expect(p2).toMatchObject({ next: "6", more: true });
    const p3 = (await (await list(v, `?after=${p2.next}&limit=3`)).json()) as typeof all;
    expect(p3.items.map((i) => i.seq)).toEqual(["7"]);
    expect(p3).toMatchObject({ next: "7", more: false });
    const p4 = (await (await list(v, `?after=${p3.next}&limit=3`)).json()) as typeof all;
    expect(p4).toEqual({ items: [], next: "7", more: false });

    // exact page boundary: no phantom "more"
    const exact = (await (await list(v, "?after=4&limit=3")).json()) as typeof all;
    expect(exact).toMatchObject({ next: "7", more: false });
  });

  it("deleted blobs never appear, seq stays monotonic", async () => {
    const v = newVault();
    const names = await seed(v, 5);
    expect(await (await del(v, [names[1]!, names[4]!])).json()).toEqual({ deleted: 2 });
    const res = (await (await list(v)).json()) as { items: { name: string; seq: string }[]; next: string };
    expect(res.items.map((i) => i.seq)).toEqual(["1", "3", "4"]);
    expect(res.next).toBe("4");

    const fresh = await put(v, newName(), blob(64));
    expect(await fresh.json()).toEqual({ seq: "6" }); // seq 5 is never reused
    const usage = (await (await call(`/v1/vault/${v.id}/usage`, {}, v.token)).json()) as { seq: string };
    expect(usage.seq).toBe("6");

    // deleting the newest blob keeps the last seq
    const last = ((await (await list(v)).json()) as { items: { name: string }[] }).items.at(-1)!.name;
    await del(v, [last]);
    const usage2 = (await (await call(`/v1/vault/${v.id}/usage`, {}, v.token)).json()) as { seq: string };
    expect(usage2.seq).toBe("6");
    expect(await (await put(v, newName(), blob(64))).json()).toEqual({ seq: "7" });
  });

  it("1000 per page maximum, limit validation", async () => {
    const v = newVault();
    await seed(v, 2);
    expect((await list(v, "?limit=1000")).status).toBe(200);
    expect((await list(v, "?limit=1001")).status).toBe(400);
    expect((await list(v, "?limit=0")).status).toBe(400);
    expect((await list(v, "?limit=abc")).status).toBe(400);
    expect((await list(v, "?after=-1")).status).toBe(400);
    expect((await list(v, "?after=x")).status).toBe(400);
  });

  it("default page size is 500", async () => {
    const v = newVault();
    const stub = env.VAULT.get(env.VAULT.idFromName(v.id));
    await put(v, newName(), blob(64)); // bind vault
    await runInDurableObject(stub, (_i, state) => {
      for (let i = 0; i < 600; i++) {
        state.storage.sql.exec(
          "INSERT INTO blobs(name, size, sha256, created) VALUES(?, 64, 'x', 0)",
          `${i.toString(16).padStart(32, "0")}.tsb`,
        );
      }
    });
    const page = (await (await list(v)).json()) as { items: unknown[]; more: boolean; next: string };
    expect(page.items).toHaveLength(500);
    expect(page.more).toBe(true);
    expect(page.next).toBe("500");
    const max = (await (await list(v, "?limit=1000")).json()) as { items: unknown[]; more: boolean };
    expect(max.items).toHaveLength(601);
    expect(max.more).toBe(false);
  });
});

describe("delete", () => {
  it("removes R2 objects and rows, ignores unknown names, frees quota", async () => {
    const v = newVault();
    const names = await seed(v, 3);
    const ghost = newName();
    const res = await del(v, [names[0]!, names[0]!, ghost, names[2]!]);
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ deleted: 2 });

    expect(await env.BLOBS.get(`${v.id}/${names[0]}`)).toBeNull();
    expect(await env.BLOBS.get(`${v.id}/${names[2]}`)).toBeNull();
    expect(await env.BLOBS.get(`${v.id}/${names[1]}`)).not.toBeNull();
    expect((await call(`/v1/vault/${v.id}/blobs/${names[0]}`, {}, v.token)).status).toBe(404);
    const usage = (await (await call(`/v1/vault/${v.id}/usage`, {}, v.token)).json()) as Record<string, unknown>;
    expect(usage).toMatchObject({ count: 1, bytes: 65 });
  });

  it("validates body and the 1000 name limit", async () => {
    const v = newVault();
    const ok = Array.from({ length: 1000 }, newName);
    expect(await (await del(v, ok)).json()).toEqual({ deleted: 0 });
    expect((await del(v, [...ok, newName()])).status).toBe(400);
    expect((await del(v, ["bad"])).status).toBe(400);
    expect((await call(`/v1/vault/${v.id}/blobs`, { method: "DELETE", body: "{" }, v.token)).status).toBe(400);
    expect((await call(`/v1/vault/${v.id}/blobs`, { method: "DELETE", body: "{}" }, v.token)).status).toBe(400);
  });

  it("deletes 1000 real blobs in one call", async () => {
    const v = newVault();
    const stub = env.VAULT.get(env.VAULT.idFromName(v.id));
    await put(v, newName(), blob(64)); // bind
    const names = Array.from({ length: 1000 }, newName);
    await runInDurableObject(stub, async (_i, state) => {
      for (const n of names) {
        state.storage.sql.exec("INSERT INTO blobs(name, size, sha256, created) VALUES(?, 64, 'x', 0)", n);
      }
      for (let i = 0; i < names.length; i += 100) {
        await Promise.all(names.slice(i, i + 100).map((n) => env.BLOBS.put(`${v.id}/${n}`, blob(64))));
      }
    });
    expect(await (await del(v, names)).json()).toEqual({ deleted: 1000 });
    const usage = (await (await call(`/v1/vault/${v.id}/usage`, {}, v.token)).json()) as Record<string, unknown>;
    expect(usage).toMatchObject({ count: 1, bytes: 64 });
    expect((await env.BLOBS.list({ prefix: `${v.id}/` })).objects).toHaveLength(1);
  });
});

describe("usage", () => {
  it("fresh vault", async () => {
    const v = newVault();
    const res = await call(`/v1/vault/${v.id}/usage`, {}, v.token);
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ bytes: 0, count: 0, quota: 9 * MiB, seq: "0" });
  });
});

describe("websocket", () => {
  it("without upgrade is 426", async () => {
    const v = newVault();
    const res = await call(`/v1/vault/${v.id}/ws`, {}, v.token);
    expect(res.status).toBe(426);
    expect(await res.json()).toEqual({ error: "upgrade_required" });
  });

  it("needs auth", async () => {
    const v = newVault();
    expect((await call(`/v1/vault/${v.id}/ws`, { headers: { upgrade: "websocket" } })).status).toBe(401);
    await call(`/v1/vault/${v.id}/usage`, {}, v.token);
    expect((await call(`/v1/vault/${v.id}/ws`, { headers: { upgrade: "websocket" } }, hex(32))).status).toBe(403);
  });

  it("hello on connect, new after PUT, deleted after DELETE, ping -> pong", async () => {
    const v = newVault();
    await seed(v, 2);
    const a = await openWs(v);
    const b = await openWs(v);
    expect(JSON.parse(await a.next())).toEqual({ type: "hello", seq: "2" });
    expect(JSON.parse(await b.next())).toEqual({ type: "hello", seq: "2" });

    const name = newName();
    expect((await put(v, name, blob(64))).status).toBe(201);
    expect(JSON.parse(await a.next())).toEqual({ type: "new", seq: "3" });
    expect(JSON.parse(await b.next())).toEqual({ type: "new", seq: "3" });

    // idempotent repeat does not wake anyone; the next message is the delete
    expect((await put(v, name, blob(64))).status).toBe(200);
    expect(await (await del(v, [name])).json()).toEqual({ deleted: 1 });
    expect(JSON.parse(await a.next())).toEqual({ type: "deleted", count: 1 });

    a.ws.send("ping");
    expect(await a.next()).toBe("pong");

    // another vault stays silent
    const other = newVault();
    await put(other, newName(), blob(64));
    a.ws.close(1000, "done");
    b.ws.close(1000, "done");
  });
});

describe("durability and admission", () => {
  it("repairs a missing idempotent object without charging twice", async () => {
    const v = newVault();
    const [name] = await seed(v, 1);
    const key = `${v.id}/${name}`;
    await env.BLOBS.delete(key);
    const retry = await put(v, name, blob(64, 0x30));
    expect(retry.status).toBe(200);
    expect(await retry.json()).toEqual({ seq: "1" });
    expect(new Uint8Array(await (await env.BLOBS.get(key))!.arrayBuffer())).toEqual(blob(64, 0x30));
    expect(await (await call(`/v1/vault/${v.id}/usage`, {}, v.token)).json()).toMatchObject({ bytes: 64, count: 1 });
  });

  it("recovers an uploaded object after an interrupted index commit", async () => {
    const v = newVault();
    const name = newName();
    const stub = env.VAULT.get(env.VAULT.idFromName(v.id));
    await runInDurableObject(stub, (_, state) => {
      state.storage.sql.exec("CREATE TRIGGER interrupt BEFORE INSERT ON blobs BEGIN SELECT RAISE(ABORT, 'interrupted'); END");
    });
    expect((await put(v, name, blob(64))).status).toBe(500);
    expect(await env.BLOBS.head(`${v.id}/${name}`)).not.toBeNull();
    expect(await (await list(v)).json()).toMatchObject({ items: [] });
    expect(await env.BLOBS.head(`${v.id}/${name}`)).toBeNull();
  });

  it("commits row removal and quota before retrying interrupted R2 deletes", async () => {
    const v = newVault();
    const [name] = await seed(v, 1);
    const stub = env.VAULT.get(env.VAULT.idFromName(v.id));
    await runInDurableObject(stub, async (instance, state) => {
      const worker = instance as unknown as { env: typeof env };
      const original = worker.env;
      worker.env = Object.create(original, { BLOBS: { value: { delete: async () => { throw new Error("offline"); } } } });
      try {
        const response = await instance.fetch(new Request(`${BASE}/v1/vault/${v.id}/blobs`, {
          method: "DELETE", headers: { "x-relay-token-sha256": await sha256Hex(v.token) }, body: JSON.stringify({ names: [name] }),
        }));
        expect(response.status).toBe(500);
        expect(state.storage.sql.exec("SELECT name FROM blobs").toArray()).toEqual([]);
        expect(state.storage.sql.exec("SELECT name FROM cleanup").one().name).toBe(name);
        expect(state.storage.sql.exec("SELECT bytes_total,blob_count FROM totals").one()).toEqual({ bytes_total: 0, blob_count: 0 });
      } finally {
        worker.env = original;
      }
    });
    expect((await list(v)).status).toBe(200);
    expect(await env.BLOBS.head(`${v.id}/${name}`)).toBeNull();
  });

  it("limits simultaneous body reads and keeps a slow DELETE outside the mutation queue", async () => {
    const v = newVault();
    await runInDurableObject(env.VAULT.get(env.VAULT.idFromName(v.id)), async instance => {
      const headers = { "x-relay-token-sha256": await sha256Hex(v.token) };
      const url = `${BASE}/v1/vault/${v.id}/blobs`;
      const stream = (method: string, target: string) => {
        let control!: ReadableStreamDefaultController<Uint8Array>;
        const body = new ReadableStream<Uint8Array>({ start(controller) { control = controller; } });
        const response = instance.fetch(new Request(target, { method, headers, body }));
        return { control, response };
      };
      const deletion = stream("DELETE", url);
      const first = stream("PUT", url + "/" + newName());
      const second = stream("PUT", url + "/" + newName());
      const third = await instance.fetch(new Request(url + "/" + newName(), { method: "PUT", headers, body: blob(64) }));
      expect(third.status).toBe(429);
      expect(third.headers.get("retry-after")).toBeTruthy();
      first.control.enqueue(blob(64));
      first.control.close();
      expect((await first.response).status).toBe(201);
      second.control.close();
      expect((await second.response).status).toBe(400);
      deletion.control.enqueue(new Uint8Array(128 * 1024 + 1));
      expect((await deletion.response).status).toBe(413);
      expect((await instance.fetch(new Request(url + "/" + newName(), { method: "PUT", headers, body: blob(64) }))).status).toBe(201);
    });
  });

  it("backfills existing vault counters on upgrade and maintains them afterward", async () => {
    const v = newVault();
    const [name] = await seed(v, 2);
    await runInDurableObject(env.VAULT.get(env.VAULT.idFromName(v.id)), (_, state) => {
      const sql = state.storage.sql;
      sql.exec("DROP TRIGGER count_insert");
      sql.exec("DROP TRIGGER count_delete");
      sql.exec("DROP TABLE totals");
      new VaultDO(state, env);
      expect(sql.exec("SELECT bytes_total,blob_count FROM totals").one()).toEqual({ bytes_total: 129, blob_count: 2 });
    });
    expect((await del(v, [name])).status).toBe(200);
    expect(await (await call(`/v1/vault/${v.id}/usage`, {}, v.token)).json()).toMatchObject({ bytes: 65, count: 1 });
  });

  it("enforces the object ceiling independently of bytes", async () => {
    const v = newVault();
    const [name] = await seed(v, 1);
    await runInDurableObject(env.VAULT.get(env.VAULT.idFromName(v.id)), (_, state) => {
      state.storage.sql.exec("UPDATE totals SET blob_count = 50000");
    });
    expect((await put(v, newName(), blob(64))).status).toBe(507);
    expect((await put(v, name, blob(64, 0x30))).status).toBe(200);
    expect((await del(v, [name])).status).toBe(200);
    expect((await put(v, newName(), blob(64))).status).toBe(201);
  });

  it("caps sockets per vault", async () => {
    const v = newVault();
    const sockets: WebSocket[] = [];
    try {
      for (let i = 0; i < 32; i++) sockets.push((await openWs(v)).ws);
      const res = await call(`/v1/vault/${v.id}/ws`, { headers: { upgrade: "websocket" } }, v.token);
      expect(res.status).toBe(429);
      expect(res.headers.has("retry-after")).toBe(true);
    } finally {
      for (const ws of sockets) ws.close();
    }
  });
});
