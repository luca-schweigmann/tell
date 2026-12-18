import { DurableObject } from "cloudflare:workers";
import {
  BLOB_NAME_RE,
  DEFAULT_PAGE,
  MAX_BLOB_BYTES,
  MAX_DELETE_NAMES,
  MAX_PAGE,
  MIN_BLOB_BYTES,
  SECURITY_HEADERS,
  TOKEN_HASH_HEADER,
  TOKEN_RE,
  VAULT_ID_RE,
  errors,
  json,
  parseRoute,
  quotaBytes,
  sha256Hex,
  timingSafeEqualStr,
} from "./common";
import type { Env } from "./env";

const MAX_UPLOADS = 2;
const MAX_DELETES = 4;
const MAX_BLOBS = 50_000;
const MAX_WS = 32;
const MAX_DELETE_BYTES = 128 * 1024;
/** Cloudflare DO SQLite caps bound parameters at 100 per statement. */
const SQL_BATCH_SIZE = 96;
const ALARM_BACKOFF_MS = [5_000, 15_000, 60_000, 300_000] as const;
/** Upper bound a read waits for opportunistic R2 cleanup; SQLite reads must never hang on R2. */
const GET_CLEANUP_WAIT_MS = 100;

const TEXT_DECODER_FATAL = new TextDecoder("utf-8", { fatal: true, ignoreBOM: false });
const MAGIC = [0x54, 0x53, 0x42, 0x31] as const; // "TSB1"

function busy(): Response {
  const response = json({ error: "too_many_requests" }, 429);
  response.headers.set("Retry-After", "1");
  return response;
}

function parseContentLength(request: Request): number | null {
  const raw = request.headers.get("content-length");
  if (raw === null) return null;
  const trimmed = raw.trim();
  if (!/^[0-9]+$/.test(trimmed)) return null;
  const n = Number(trimmed);
  return Number.isSafeInteger(n) ? n : Number.POSITIVE_INFINITY;
}

function placeholders(count: number): string {
  return count === 1 ? "?" : "?,".repeat(count - 1) + "?";
}

function insertPlaceholders(count: number): string {
  return count === 1 ? "(?)" : "(?),".repeat(count - 1) + "(?)";
}

async function waitAtMost(promise: Promise<unknown>, ms: number): Promise<void> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    await Promise.race([
      promise,
      new Promise<void>((resolve) => {
        timer = setTimeout(resolve, ms);
      }),
    ]);
  } finally {
    if (timer !== undefined) clearTimeout(timer);
  }
}

/** One Durable Object per vault_id: auth binding (TOFU), blob index, quota, WebSocket wake-ups. */
export class VaultDO extends DurableObject<Env> {
  private chain: Promise<unknown> = Promise.resolve();
  private pendingSerial = 0;
  private uploads = 0;
  private deletes = 0;
  private boundTokenHash: string | null = null;
  private storedVaultId: string | null = null;
  private orphanCleanup = false;
  private alarmScheduled = false;
  private cleanupRetryStep = 0;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    const sql = this.ctx.storage.sql;
    sql.exec(
      `CREATE TABLE IF NOT EXISTS blobs(
         seq INTEGER PRIMARY KEY AUTOINCREMENT,
         name TEXT UNIQUE,
         size INTEGER,
         sha256 TEXT,
         created INTEGER
       )`,
    );
    sql.exec("CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT)");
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
    this.boundTokenHash =
      sql.exec<{ value: string }>("SELECT value FROM meta WHERE key = 'token_sha256'").toArray()[0]?.value ?? null;
    const vaultIdRow = sql.exec<{ value: string }>("SELECT value FROM meta WHERE key = 'vault_id'").toArray()[0];
    this.storedVaultId = vaultIdRow && VAULT_ID_RE.test(vaultIdRow.value) ? vaultIdRow.value : null;
    // Any row already in `cleanup` on cold start is guaranteed to be an orphan from a prior interrupted operation.
    this.orphanCleanup = sql.exec("SELECT 1 FROM cleanup LIMIT 1").toArray().length > 0;
    this.alarmScheduled = false;
    if (this.orphanCleanup && this.storedVaultId) {
      const vaultId = this.storedVaultId;
      // A crash before the error handler could schedule an alarm leaves cleanup rows without a timer.
      // Re-arm one on cold start so abandoned vaults still reconcile their R2 orphans.
      this.ctx.blockConcurrencyWhile(() => this.ensureCleanupAlarm(vaultId)).catch(() => undefined);
    }
    // ping -> pong is answered by the runtime without waking the object.
    this.ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("ping", "pong"));
  }

  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    const route = parseRoute(url.pathname);
    if (!route) return errors.notFound();
    if (!route.methods.includes(request.method)) return errors.methodNotAllowed(route.methods);
    if (!VAULT_ID_RE.test(route.vaultId)) return errors.badRequest();
    if (route.kind === "blob" && !BLOB_NAME_RE.test(route.name ?? "")) return errors.badRequest();

    const tokenHash = request.headers.get(TOKEN_HASH_HEADER);
    if (!tokenHash || !TOKEN_RE.test(tokenHash)) return errors.unauthorized();
    const denied = this.authenticate(tokenHash);
    if (denied) return denied;

    const vaultId = route.vaultId;
    this.persistVaultId(vaultId);
    if (request.method === "GET" && this.orphanCleanup && this.pendingSerial === 0) {
      const cleanup = this.serial(() => this.reconcile(vaultId)).catch(async () => {
        await this.scheduleCleanupAlarm(vaultId);
      });
      // SQLite index & totals are already consistent; keep pure-SQLite reads (list/usage/ws) available
      // during transient R2 outages or long-running mutations/alarm reconciliation.
      await waitAtMost(cleanup, GET_CLEANUP_WAIT_MS);
    }
    switch (route.kind) {
      case "list":
        if (request.method === "GET") return this.list(url);
        if (this.deletes >= MAX_DELETES) return busy();
        this.deletes++;
        try {
          return await this.remove(request, vaultId);
        } finally {
          this.deletes--;
        }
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

  async alarm(): Promise<void> {
    const row = this.ctx.storage.sql
      .exec<{ value: string }>("SELECT value FROM meta WHERE key = 'vault_id'")
      .toArray()[0];
    if (!row || !VAULT_ID_RE.test(row.value)) return;
    const vaultId = row.value;
    try {
      await this.serial(() => this.reconcile(vaultId));
    } catch {
      this.orphanCleanup = true;
      await this.scheduleCleanupAlarm(vaultId);
    }
  }

  // ---- auth ---------------------------------------------------------------------------------

  /** TOFU: first authenticated call binds the hash; later calls must match. Synchronous, hence atomic. */
  private authenticate(tokenHash: string): Response | null {
    if (this.boundTokenHash === null) {
      const sql = this.ctx.storage.sql;
      const row = sql.exec<{ value: string }>("SELECT value FROM meta WHERE key = 'token_sha256'").toArray()[0];
      if (!row) {
        sql.exec("INSERT INTO meta(key, value) VALUES('token_sha256', ?)", tokenHash);
        this.boundTokenHash = tokenHash;
        return null;
      }
      this.boundTokenHash = row.value;
    }
    return timingSafeEqualStr(this.boundTokenHash, tokenHash) ? null : errors.forbidden();
  }

  // ---- helpers ------------------------------------------------------------------------------

  /** Serialises mutating operations (PUT/DELETE/reconcile) so quota and idempotency checks cannot interleave. */
  private serial<T>(fn: () => Promise<T>): Promise<T> {
    this.pendingSerial++;
    const run = this.chain.then(fn, fn);
    this.chain = run.catch(() => undefined);
    return run.finally(() => {
      this.pendingSerial--;
    });
  }

  private persistVaultId(vaultId: string): void {
    if (this.storedVaultId === vaultId) return;
    this.ctx.storage.sql.exec("INSERT OR REPLACE INTO meta(key, value) VALUES('vault_id', ?)", vaultId);
    this.storedVaultId = vaultId;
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
    const sockets = this.ctx.getWebSockets();
    if (sockets.length === 0) return;
    const text = JSON.stringify(message);
    for (const ws of sockets) {
      try {
        ws.send(text);
      } catch {
        try {
          ws.close(1011, "send_failed");
        } catch {
          // already closed
        }
      }
    }
  }

  private async ensureCleanupAlarm(vaultId: string): Promise<void> {
    try {
      this.persistVaultId(vaultId);
      const existing = await this.ctx.storage.getAlarm();
      if (existing !== null) {
        this.alarmScheduled = true;
        return;
      }
      await this.ctx.storage.setAlarm(Date.now() + ALARM_BACKOFF_MS[0]!);
      this.alarmScheduled = true;
    } catch {
      // Best-effort alarm scheduling; the next request still attempts reconciliation.
    }
  }

  private async scheduleCleanupAlarm(vaultId: string): Promise<void> {
    try {
      this.persistVaultId(vaultId);
      const existing = await this.ctx.storage.getAlarm();
      if (existing !== null && existing > Date.now()) {
        this.alarmScheduled = true;
        return;
      }
      const delay = ALARM_BACKOFF_MS[Math.min(this.cleanupRetryStep, ALARM_BACKOFF_MS.length - 1)]!;
      this.cleanupRetryStep = Math.min(this.cleanupRetryStep + 1, ALARM_BACKOFF_MS.length - 1);
      await this.ctx.storage.setAlarm(Date.now() + delay);
      this.alarmScheduled = true;
    } catch {
      // Best-effort alarm scheduling; next request still reconciles synchronously.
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

    const cursor = this.ctx.storage.sql.exec<{ seq: number; name: string; size: number }>(
      "SELECT seq, name, size FROM blobs WHERE seq > ? ORDER BY seq ASC LIMIT ?",
      after,
      limit + 1,
    );
    const items: { name: string; size: number; seq: string }[] = [];
    let more = false;
    let lastSeq = after;
    for (const r of cursor) {
      if (items.length === limit) {
        more = true;
        break;
      }
      items.push({ name: r.name, size: r.size, seq: String(r.seq) });
      lastSeq = r.seq;
    }
    return json({ items, next: String(lastSeq), more });
  }

  private async download(vaultId: string, name: string): Promise<Response> {
    const sql = this.ctx.storage.sql;
    const row = sql.exec<{ size: number }>("SELECT size FROM blobs WHERE name = ?", name).toArray()[0];
    if (!row) return errors.notFound();
    let object: R2ObjectBody | null;
    try {
      object = await this.env.BLOBS.get(`${vaultId}/${name}`);
    } catch {
      return errors.storage();
    }
    if (!object) {
      // Disambiguate concurrent DELETE (404) from missing R2 object while row is still committed (500 so clients hold cursor).
      const stillPresent = sql.exec("SELECT 1 FROM blobs WHERE name = ?", name).toArray().length > 0;
      return stillPresent ? errors.storage() : errors.notFound();
    }
    if (object.size !== row.size) {
      await object.body?.cancel().catch(() => undefined);
      return errors.storage();
    }
    return new Response(object.body, {
      status: 200,
      headers: {
        "content-type": "application/octet-stream",
        "content-length": String(row.size),
        ...SECURITY_HEADERS,
      },
    });
  }

  private async upload(request: Request, vaultId: string, name: string): Promise<Response> {
    const declared = parseContentLength(request);
    if (declared !== null && declared > MAX_BLOB_BYTES) return errors.tooLarge();

    let read: ReadResult;
    try {
      read = await readLimited(request.body, MAX_BLOB_BYTES, declared, MAGIC);
    } catch {
      return errors.badRequest();
    }
    if (read === "too_large") return errors.tooLarge();
    if (read === "bad_blob") return errors.badBlob();
    const bytes = read;
    if (bytes.length < MIN_BLOB_BYTES) return errors.badBlob();

    const sha = await sha256Hex(bytes);
    return this.serial(async () => {
      const sql = this.ctx.storage.sql;
      const key = `${vaultId}/${name}`;
      const options = { sha256: sha, httpMetadata: { contentType: "application/octet-stream" } };
      let stagedCleanup = false;
      try {
        if (this.orphanCleanup) await this.reconcile(vaultId);
        const existing = sql
          .exec<{ seq: number; size: number; sha256: string }>(
            "SELECT seq, size, sha256 FROM blobs WHERE name = ?",
            name,
          )
          .toArray()[0];
        if (existing) {
          if (existing.sha256 !== sha || existing.size !== bytes.length) return errors.conflict();
          const head = await this.env.BLOBS.head(key);
          if (!head || head.size !== bytes.length) await this.env.BLOBS.put(key, bytes, options);
          return json({ seq: String(existing.seq) });
        }
        const totals = this.totals();
        if (totals.count >= MAX_BLOBS || totals.bytes + bytes.length > quotaBytes(this.env)) return errors.quota();
        // Until the index commit, recovery rolls this upload back.
        sql.exec("INSERT OR IGNORE INTO cleanup VALUES (?)", name);
        stagedCleanup = true;
        await this.ctx.storage.sync();
        await this.env.BLOBS.put(key, bytes, options);
        const seq = this.ctx.storage.transactionSync(() => {
          sql.exec("DELETE FROM cleanup WHERE name = ?", name);
          return sql
            .exec<{ seq: number }>(
              "INSERT INTO blobs(name, size, sha256, created) VALUES(?, ?, ?, ?) RETURNING seq",
              name,
              bytes.length,
              sha,
              Date.now(),
            )
            .one().seq;
        });
        stagedCleanup = false;
        this.broadcast({ type: "new", seq: String(seq) });
        return json({ seq: String(seq) }, 201);
      } catch {
        if (stagedCleanup || this.orphanCleanup) {
          this.orphanCleanup = true;
          await this.scheduleCleanupAlarm(vaultId);
        }
        return errors.storage();
      }
    });
  }

  /** Reconciles orphaned R2 objects in R2-safe batches of <= 1000 keys with incremental progress. */
  private async reconcile(vaultId: string): Promise<void> {
    const sql = this.ctx.storage.sql;
    let synced = false;
    for (;;) {
      const pending = sql
        .exec<{ name: string }>("SELECT name FROM cleanup LIMIT ?", MAX_DELETE_NAMES)
        .toArray();
      if (!pending.length) break;
      if (!synced) {
        await this.ctx.storage.sync();
        synced = true;
      }
      const names = pending.map((r) => r.name);
      await this.env.BLOBS.delete(names.map((n) => `${vaultId}/${n}`));
      this.ctx.storage.transactionSync(() => {
        for (let i = 0; i < names.length; i += SQL_BATCH_SIZE) {
          const batch = names.slice(i, i + SQL_BATCH_SIZE);
          sql.exec(`DELETE FROM cleanup WHERE name IN (${placeholders(batch.length)})`, ...batch);
        }
      });
      if (pending.length < MAX_DELETE_NAMES) break;
    }
    this.orphanCleanup = false;
    this.cleanupRetryStep = 0;
    if (this.alarmScheduled) {
      await this.ctx.storage.deleteAlarm().catch(() => undefined);
      this.alarmScheduled = false;
    }
  }

  private async remove(request: Request, vaultId: string): Promise<Response> {
    const declared = parseContentLength(request);
    if (declared !== null && declared > MAX_DELETE_BYTES) return errors.tooLarge();

    let body: unknown;
    try {
      const read = await readLimited(request.body, MAX_DELETE_BYTES, declared);
      if (read === "too_large") return errors.tooLarge();
      if (read === "bad_blob") return errors.badRequest();
      body = JSON.parse(TEXT_DECODER_FATAL.decode(read));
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
    const unique = Array.from(new Set(names));
    if (unique.length === 0 && !this.orphanCleanup) return json({ deleted: 0 });

    return this.serial(async () => {
      const sql = this.ctx.storage.sql;
      try {
        if (this.orphanCleanup) await this.reconcile(vaultId);
        if (unique.length === 0) return json({ deleted: 0 });
        const count = this.ctx.storage.transactionSync(() => {
          let deleted = 0;
          for (let i = 0; i < unique.length; i += SQL_BATCH_SIZE) {
            const batch = unique.slice(i, i + SQL_BATCH_SIZE);
            const removed = sql
              .exec<{ name: string }>(
                `DELETE FROM blobs WHERE name IN (${placeholders(batch.length)}) RETURNING name`,
                ...batch,
              )
              .toArray();
            if (removed.length) {
              deleted += removed.length;
              sql.exec(
                `INSERT OR IGNORE INTO cleanup(name) VALUES ${insertPlaceholders(removed.length)}`,
                ...removed.map((r) => r.name),
              );
            }
          }
          return deleted;
        });
        if (count) {
          this.orphanCleanup = true;
          this.broadcast({ type: "deleted", count });
          await this.reconcile(vaultId);
        }
        return json({ deleted: count });
      } catch {
        this.orphanCleanup = true;
        await this.scheduleCleanupAlarm(vaultId);
        return errors.storage();
      }
    });
  }

  private usage(): Response {
    const { bytes, count } = this.totals();
    return json({ bytes, count, quota: quotaBytes(this.env), seq: String(this.lastSeq()) });
  }

  private openSocket(request: Request): Response {
    if (request.headers.get("upgrade")?.trim().toLowerCase() !== "websocket") return errors.upgradeRequired();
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

type ReadResult = Uint8Array | "too_large" | "bad_blob";

/**
 * Reads a body into one buffer with bounded memory:
 * - Returns `"too_large"` as soon as actual bytes exceed `max`.
 * - If `magic` is provided, verifies the prefix bytes as soon as they arrive and cancels early on mismatch.
 * - Single-chunk bodies are returned zero-copy; multi-chunk bodies with valid `expectedLength` avoid 2x buffering.
 */
async function readLimited(
  body: ReadableStream<Uint8Array> | null,
  max: number,
  expectedLength: number | null = null,
  magic?: readonly number[],
): Promise<ReadResult> {
  if (!body) return new Uint8Array(0);
  const reader = body.getReader();
  const magicLen = magic?.length ?? 0;
  let magicChecked = 0;

  let firstChunk: Uint8Array | null = null;
  let prealloc: Uint8Array | null = null;
  let chunks: Uint8Array[] | null = null;
  let total = 0;

  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      if (value.length === 0) continue;

      const nextTotal = total + value.length;
      if (nextTotal > max) {
        await reader.cancel().catch(() => undefined);
        return "too_large";
      }

      if (magic && magicChecked < magicLen) {
        const take = Math.min(value.length, magicLen - magicChecked);
        for (let i = 0; i < take; i++) {
          if (value[i] !== magic[magicChecked + i]) {
            await reader.cancel().catch(() => undefined);
            return "bad_blob";
          }
        }
        magicChecked += take;
      }

      if (total === 0) {
        firstChunk = value;
      } else if (prealloc !== null) {
        if (nextTotal <= prealloc.length) {
          prealloc.set(value, total);
        } else {
          // Content-Length lied smaller than actual stream: fall back to chunk list.
          chunks = [prealloc.subarray(0, total), value];
          prealloc = null;
        }
      } else if (chunks !== null) {
        chunks.push(value);
      } else if (
        firstChunk !== null &&
        expectedLength !== null &&
        expectedLength >= nextTotal &&
        expectedLength <= max
      ) {
        prealloc = new Uint8Array(expectedLength);
        prealloc.set(firstChunk, 0);
        prealloc.set(value, total);
        firstChunk = null;
      } else {
        chunks = [firstChunk!, value];
        firstChunk = null;
      }

      total = nextTotal;
    }
  } finally {
    reader.releaseLock();
  }

  if (total === 0) return new Uint8Array(0);
  if (firstChunk !== null) return firstChunk;
  if (prealloc !== null) return total === prealloc.length ? prealloc : prealloc.slice(0, total);
  const out = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks!) {
    out.set(chunk, offset);
    offset += chunk.length;
  }
  return out;
}
