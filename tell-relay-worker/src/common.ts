import type { Env } from "./env";

export const VAULT_ID_RE = /^[0-9a-f]{32}$/;
export const BLOB_NAME_RE = /^[0-9a-f]{32}\.tsb$/;
export const TOKEN_RE = /^[0-9a-f]{64}$/;

export const MAX_BLOB_BYTES = 8_388_608;
export const MIN_BLOB_BYTES = 48;
export const DEFAULT_QUOTA_BYTES = 1_073_741_824;
export const MAX_DELETE_NAMES = 1000;
export const MAX_PAGE = 1000;
export const DEFAULT_PAGE = 500;

/** Internal Worker -> Durable Object header: hex(SHA-256(bearer)). The plaintext token never leaves the Worker. */
export const TOKEN_HASH_HEADER = "x-relay-token-sha256";

export function quotaBytes(env: Pick<Env, "QUOTA_BYTES">): number {
  const raw = env.QUOTA_BYTES;
  if (raw !== undefined && /^[0-9]+$/.test(raw)) {
    const n = Number(raw);
    if (Number.isSafeInteger(n) && n > 0) return n;
  }
  return DEFAULT_QUOTA_BYTES;
}

export type RouteKind = "list" | "delete" | "blob" | "usage" | "ws";

export interface Route {
  kind: RouteKind;
  /** Raw (unvalidated) path segments. */
  vaultId: string;
  name?: string;
  /** Methods allowed on this path (keyed by kind; `blob` and `list` share a path prefix but differ in shape). */
  methods: string[];
}

/** Matches /v1/vault/:id/(blobs|blobs/:name|usage|ws). Returns null for anything else. */
export function parseRoute(pathname: string): Route | null {
  const parts = pathname.split("/");
  // ["", "v1", "vault", id, tail, (name)]
  if (parts.length < 5 || parts[0] !== "" || parts[1] !== "v1" || parts[2] !== "vault") return null;
  const vaultId = parts[3] ?? "";
  const tail = parts[4];
  if (parts.length === 5) {
    if (tail === "blobs") return { kind: "list", vaultId, methods: ["GET", "DELETE"] };
    if (tail === "usage") return { kind: "usage", vaultId, methods: ["GET"] };
    if (tail === "ws") return { kind: "ws", vaultId, methods: ["GET"] };
    return null;
  }
  if (parts.length === 6 && tail === "blobs") {
    return { kind: "blob", vaultId, name: parts[5] ?? "", methods: ["GET", "PUT"] };
  }
  return null;
}

const TEXT_ENCODER = new TextEncoder();
const HEX_TABLE: readonly string[] = Array.from({ length: 256 }, (_, i) => i.toString(16).padStart(2, "0"));

export const SECURITY_HEADERS = {
  "cache-control": "no-store",
  "x-content-type-options": "nosniff",
} as const;

export function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json", ...SECURITY_HEADERS },
  });
}

export const errors = {
  unauthorized: () => json({ error: "unauthorized" }, 401),
  forbidden: () => json({ error: "forbidden" }, 403),
  badRequest: () => json({ error: "bad_request" }, 400),
  notFound: () => json({ error: "not_found" }, 404),
  badBlob: () => json({ error: "bad_blob" }, 400),
  tooLarge: () => json({ error: "too_large" }, 413),
  conflict: () => json({ error: "conflict" }, 409),
  quota: () => json({ error: "quota_exceeded" }, 507),
  upgradeRequired: () => json({ error: "upgrade_required" }, 426),
  storage: () => json({ error: "storage_error" }, 500),
  methodNotAllowed: (allow: string[]) =>
    new Response(JSON.stringify({ error: "method_not_allowed" }), {
      status: 405,
      headers: { "content-type": "application/json", allow: allow.join(", "), ...SECURITY_HEADERS },
    }),
};

export function bytesToHex(bytes: Uint8Array): string {
  let out = "";
  for (let i = 0; i < bytes.length; i++) out += HEX_TABLE[bytes[i]!]!;
  return out;
}

export function encodeUtf8(value: string): Uint8Array {
  return TEXT_ENCODER.encode(value);
}

export async function sha256Hex(data: BufferSource): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", data);
  return bytesToHex(new Uint8Array(digest));
}

/** Constant-time comparison of two equal-purpose strings (length leak only). */
export function timingSafeEqualStr(a: string, b: string): boolean {
  const x = TEXT_ENCODER.encode(a);
  const y = TEXT_ENCODER.encode(b);
  if (x.length === y.length) {
    const subtle = crypto.subtle as SubtleCrypto & { timingSafeEqual?: (a: BufferSource, b: BufferSource) => boolean };
    if (typeof subtle.timingSafeEqual === "function") {
      return subtle.timingSafeEqual(x, y);
    }
  }
  let diff = x.length ^ y.length;
  const n = Math.max(x.length, y.length);
  for (let i = 0; i < n; i++) diff |= (x[i] ?? 0) ^ (y[i] ?? 0);
  return diff === 0;
}
