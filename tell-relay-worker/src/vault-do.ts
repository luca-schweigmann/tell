import { DurableObject } from "cloudflare:workers";
import {
  BLOB_NAME_RE,
  DEFAULT_PAGE,
  MAX_BLOB_BYTES,
  MAX_DELETE_NAMES,
  MAX_PAGE,
  MIN_BLOB_BYTES,
  TOKEN_HASH_HEADER,
  TOKEN_RE,
  errors,
  json,
  parseRoute,
  quotaBytes,
  sha256Hex,
  timingSafeEqualStr,
} from "./common";
import type { Env } from "./env";

const MAX_UPLOADS = 2;
const MAX_BLOBS = 50_000;
const MAX_WS = 32;
const MAX_DELETE_BYTES = 128 * 1024;

function busy(): Response {
  const response = json({ error: "too_many_requests" }, 429);
  response.headers.set("Retry-After", "1");
  return response;
}

const MAGIC = [0x54, 0x53, 0x42, 0x31]; // "TSB1"

/** One Durable Object per vault_id: auth binding (TOFU), blob index, quota, WebSocket wake-ups. */
export class VaultDO extends DurableObject<Env> {
  private chain: Promise<unknown> = Promise.resolve();

  private uploads = 0;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    this.ctx.storage.sql.exec(
      `CREATE TABLE IF NOT EXISTS blobs(
         seq INTEGER PRIMARY KEY AUTOINCREMENT,
         name TEXT UNIQUE,
         size INTEGER,
         sha256 TEXT,
         created INTEGER
       )`,
    );
    this.ctx.storage.sql.exec("CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT)");
    const sql = this.ctx.storage.sql;
    this.ctx.storage.transactionSync(() => {
      sql.exec("CREATE TABLE IF NOT EXISTS cleanup(name TEXT PRIMARY KEY)");
      sql.exec("CREATE TABLE IF NOT EXISTS totals(id INTEGER PRIMARY KEY, bytes_total INTEGER, blob_count INTEGER)");
      if (!sql.exec("SELECT id FROM totals WHERE id = 1").toArray().length) {
        sql.exec("INSERT INTO totals SELECT 1, COALESCE(SUM(size), 0), COUNT(*) FROM blobs");
      }
      sql.exec(`CREATE TRIGGER IF NOT EXISTS count_insert AFTER INSERT ON blobs BEGIN
        UPDATE totals SET bytes_total = bytes_total + NEW.size, blob_count = blob_count + 1 WHERE id = 1;
      END`);
      sql.exec(`CREATE TRIGGER IF NOT EXISTS count_delete AFTER DELETE ON blobs BEGIN
        UPDATE totals SET bytes_total = bytes_total - OLD.size, blob_count = blob_count - 1 WHERE id = 1;
      END`);
    });
    // ping -> pong is answered by the runtime without waking the object.
    this.ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("ping", "pong"));
  }

  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    const route = parseRoute(url.pathname);
    if (!route) return errors.notFound();
    if (!route.methods.includes(request.method)) return errors.methodNotAllowed(route.methods);

    const tokenHash = request.headers.get(TOKEN_HASH_HEADER);
    if (!tokenHash || !TOKEN_RE.test(tokenHash)) return errors.unauthorized();
    const denied = this.authenticate(tokenHash);
    if (denied) return denied;

    const vaultId = route.vaultId;
    if (request.method === "GET" && this.ctx.storage.sql.exec("SELECT 1 FROM cleanup LIMIT 1").toArray().length) {
      try {
        await this.serial(() => this.reconcile(vaultId));
      } catch {
        return errors.storage();
      }
    }
    switch (route.kind) {
      case "list":
        return request.method === "GET" ? this.list(url) : this.remove(request, vaultId);
      case "blob":
        if (request.method === "GET") return this.download(vaultId, route.name!);
        if (this.uploads >= MAX_UPLOADS) return busy();
        this.uploads++;
        try {
          return await this.upload(request, vaultId, route.name!);
        } finally {
          this.uploads--;
        }
      case "usage":
        return this.usage();
      case "ws":
        return this.openSocket(request);
      default:
        return errors.notFound();
    }
  }

  // ---- auth ---------------------------------------------------------------------------------

  /** TOFU: first authenticated call binds the hash; later calls must match. Synchronous, hence atomic. */
  private authenticate(tokenHash: string): Response | null {
    const sql = this.ctx.storage.sql;
    const row = sql.exec<{ value: string }>("SELECT value FROM meta WHERE key = 'token_sha256'").toArray()[0];
    if (!row) {
      sql.exec("INSERT INTO meta(key, value) VALUES('token_sha256', ?)", tokenHash);
      return null;
    }
    return timingSafeEqualStr(row.value, tokenHash) ? null : errors.forbidden();
  }

  // ---- helpers ------------------------------------------------------------------------------

  /** Serialises mutating operations (PUT/DELETE) so quota and idempotency checks cannot interleave. */
  private serial<T>(fn: () => Promise<T>): Promise<T> {
    const run = this.chain.then(fn, fn);
    this.chain = run.catch(() => undefined);
    return run;
  }

  private lastSeq(): number {
    const row = this.ctx.storage.sql
      .exec<{ seq: number }>("SELECT seq FROM sqlite_sequence WHERE name = 'blobs'")
      .toArray()[0];
    return row?.seq ?? 0;
  }

  private totals(): { bytes: number; count: number } {
    const row = this.ctx.storage.sql
      .exec<{ bytes: number; count: number }>("SELECT bytes_total AS bytes, blob_count AS count FROM totals WHERE id = 1")
      .one();
    return { bytes: row.bytes, count: row.count };
  }

  private broadcast(message: unknown): void {
    const text = JSON.stringify(message);
    for (const ws of this.ctx.getWebSockets()) {
      try {
        ws.send(text);
      } catch {
        // socket already gone; the runtime cleans it up
      }
    }
  }

  // ---- endpoints ----------------------------------------------------------------------------

  private list(url: URL): Response {
    const afterRaw = url.searchParams.get("after") ?? "0";
    if (!/^[0-9]{1,15}$/.test(afterRaw)) return errors.badRequest();
    const after = Number(afterRaw);

    let limit = DEFAULT_PAGE;
    const limitRaw = url.searchParams.get("limit");
    if (limitRaw !== null) {
      if (!/^[0-9]{1,5}$/.test(limitRaw)) return errors.badRequest();
      limit = Number(limitRaw);
      if (limit < 1 || limit > MAX_PAGE) return errors.badRequest();
    }

    const rows = this.ctx.storage.sql
      .exec<{ seq: number; name: string; size: number }>(
        "SELECT seq, name, size FROM blobs WHERE seq > ? ORDER BY seq ASC LIMIT ?",
        after,
        limit + 1,
      )
      .toArray();
    const more = rows.length > limit;
    const page = more ? rows.slice(0, limit) : rows;
    const items = page.map((r) => ({ name: r.name, size: r.size, seq: String(r.seq) }));
    const next = page.length > 0 ? String(page[page.length - 1]!.seq) : String(after);
    return json({ items, next, more });
  }

  private async download(vaultId: string, name: string): Promise<Response> {
    const row = this.ctx.storage.sql
      .exec<{ size: number }>("SELECT size FROM blobs WHERE name = ?", name)
      .toArray()[0];
    if (!row) return errors.notFound();
    let object: R2ObjectBody | null;
    try {
      object = await this.env.BLOBS.get(`${vaultId}/${name}`);
    } catch {
      return errors.storage();
    }
    if (!object) return errors.notFound();
    return new Response(object.body, {
      status: 200,
      headers: {
        "content-type": "application/octet-stream",
        "content-length": String(row.size),
        "cache-control": "no-store",
      },
    });
  }

  private async upload(request: Request, vaultId: string, name: string): Promise<Response> {
    const declared = request.headers.get("content-length");
    if (declared !== null && /^[0-9]+$/.test(declared) && Number(declared) > MAX_BLOB_BYTES) {
      return errors.tooLarge();
    }
    const bytes = await readLimited(request.body, MAX_BLOB_BYTES);
    if (bytes === null) return errors.tooLarge();
    if (bytes.length < MIN_BLOB_BYTES || MAGIC.some((b, i) => bytes[i] !== b)) return errors.badBlob();

    const sha = await sha256Hex(bytes);
    return this.serial(async () => {
      const sql = this.ctx.storage.sql;
      const key = `${vaultId}/${name}`;
      const options = { sha256: sha, httpMetadata: { contentType: "application/octet-stream" } };
      try {
        await this.reconcile(vaultId);
        const existing = sql.exec<{ seq: number; size: number; sha256: string }>(
          "SELECT seq, size, sha256 FROM blobs WHERE name = ?", name,
        ).toArray()[0];
        if (existing) {
          if (existing.sha256 !== sha || existing.size !== bytes.length) return errors.conflict();
          if (!await this.env.BLOBS.head(key)) await this.env.BLOBS.put(key, bytes, options);
          return json({ seq: String(existing.seq) });
        }
        const totals = this.totals();
        if (totals.count >= MAX_BLOBS || totals.bytes + bytes.length > quotaBytes(this.env)) return errors.quota();
        // Until the index commit, recovery rolls this upload back.
        sql.exec("INSERT INTO cleanup VALUES (?)", name);
        await this.ctx.storage.sync();
        await this.env.BLOBS.put(key, bytes, options);
        const seq = this.ctx.storage.transactionSync(() => {
          sql.exec("DELETE FROM cleanup WHERE name = ?", name);
          return sql.exec<{ seq: number }>(
            "INSERT INTO blobs(name, size, sha256, created) VALUES(?, ?, ?, ?) RETURNING seq",
            name, bytes.length, sha, Date.now(),
          ).one().seq;
        });
        this.broadcast({ type: "new", seq: String(seq) });
        return json({ seq: String(seq) }, 201);
      } catch {
        return errors.storage();
      }
    });
  }

  private async reconcile(vaultId: string): Promise<void> {
    const sql = this.ctx.storage.sql;
    const pending = sql.exec<{ name: string }>("SELECT name FROM cleanup").toArray();
    if (!pending.length) return;
    await this.ctx.storage.sync();
    await this.env.BLOBS.delete(pending.map(({ name }) => `${vaultId}/${name}`));
    sql.exec("DELETE FROM cleanup");
  }

  private async remove(request: Request, vaultId: string): Promise<Response> {
    let body: unknown;
    try {
      const bytes = await readLimited(request.body, MAX_DELETE_BYTES);
      if (!bytes) return errors.tooLarge();
      body = JSON.parse(new TextDecoder().decode(bytes));
    } catch {
      return errors.badRequest();
    }
    const names = (body as { names?: unknown } | null)?.names;
    if (
      !Array.isArray(names) ||
      names.length > MAX_DELETE_NAMES ||
      !names.every((n) => typeof n === "string" && BLOB_NAME_RE.test(n))
    ) {
      return errors.badRequest();
    }

    return this.serial(async () => {
      const sql = this.ctx.storage.sql;
      try {
        await this.reconcile(vaultId);
        const count = this.ctx.storage.transactionSync(() => {
          let count = 0;
          for (const name of new Set(names)) {
            if (sql.exec("DELETE FROM blobs WHERE name = ? RETURNING name", name).toArray().length) {
              sql.exec("INSERT INTO cleanup VALUES (?)", name);
              count++;
            }
          }
          return count;
        });
        if (count) this.broadcast({ type: "deleted", count });
        await this.reconcile(vaultId);
        return json({ deleted: count });
      } catch {
        return errors.storage();
      }
    });
  }

  private usage(): Response {
    const { bytes, count } = this.totals();
    return json({ bytes, count, quota: quotaBytes(this.env), seq: String(this.lastSeq()) });
  }

  private openSocket(request: Request): Response {
    if (request.headers.get("upgrade")?.toLowerCase() !== "websocket") return errors.upgradeRequired();
    if (this.ctx.getWebSockets().length >= MAX_WS) return busy();
    const pair = new WebSocketPair();
    const client = pair[0];
    const server = pair[1];
    this.ctx.acceptWebSocket(server);
    server.send(JSON.stringify({ type: "hello", seq: String(this.lastSeq()) }));
    return new Response(null, { status: 101, webSocket: client });
  }

  // ---- WebSocket Hibernation handlers -------------------------------------------------------

  webSocketMessage(): void {
    // Clients only send "ping" (answered by the auto-response). Everything else is ignored.
  }

  webSocketClose(ws: WebSocket, code: number): void {
    try {
      ws.close(code >= 1000 && code <= 1011 && code !== 1005 && code !== 1006 ? code : 1000, "closing");
    } catch {
      // already closed
    }
  }

  webSocketError(ws: WebSocket): void {
    try {
      ws.close(1011, "error");
    } catch {
      // already closed
    }
  }
}

/** Reads a body into one buffer; returns null as soon as it exceeds `max` bytes. */
async function readLimited(body: ReadableStream<Uint8Array> | null, max: number): Promise<Uint8Array | null> {
  if (!body) return new Uint8Array(0);
  const reader = body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.length;
    if (total > max) {
      await reader.cancel().catch(() => undefined);
      return null;
    }
    chunks.push(value);
  }
  const out = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    out.set(chunk, offset);
    offset += chunk.length;
  }
  return out;
}
