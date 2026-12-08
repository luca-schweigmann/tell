// Tell Clip Worker: BYO Cloudflare R2 clip viewer. Zero runtime dependencies.
//
// R2 layout per clip (id = 6-64 chars of [a-zA-Z0-9_-]):
//   <id>/video      MP4 or WebM, httpMetadata.contentType set,
//                   customMetadata: title, lang, duration (s), recorded (ISO), width, height, privacy
//   <id>/poster     optional JPG/PNG thumbnail
//   <id>/meta.json  optional { "title", "lang", "chapters": [{ "t", "title" }], "transcript": [{ "t", "text" }] }
//
// Routes:
//   GET    /c/:id         viewer page (de/en from meta.lang or Accept-Language)
//   GET    /c/:id/video   video bytes with Range support
//   GET    /c/:id/poster  poster image
//   PUT    /upload/:id    upload from the Tell app (Bearer UPLOAD_TOKEN): body = MP4/WebM,
//                         ?teil=poster (JPG/PNG), ?teil=meta (meta.json)
//   DELETE /upload/:id    revoke the link: deletes video, poster and meta.json

import { detectLang, renderMessageHtml, renderViewerHtml, type Chapter, type Lang, type TranscriptLine } from "./viewer.ts";

// Minimal R2 shapes so the template needs no @cloudflare/workers-types.
export interface R2Range {
  offset?: number;
  length?: number;
  suffix?: number;
}

export interface R2ObjectLike {
  key: string;
  size: number;
  etag: string;
  httpEtag: string;
  uploaded: Date;
  httpMetadata?: { contentType?: string };
  customMetadata?: Record<string, string>;
}

export interface R2ObjectBodyLike extends R2ObjectLike {
  body: ReadableStream;
  text(): Promise<string>;
}

export interface R2PutOptions {
  httpMetadata?: { contentType?: string };
  customMetadata?: Record<string, string>;
}

export interface R2BucketLike {
  head(key: string): Promise<R2ObjectLike | null>;
  get(key: string): Promise<R2ObjectBodyLike | null>;
  get(key: string, options: { onlyIf: { etagMatches: string }; range?: R2Range }): Promise<R2ObjectBodyLike | R2ObjectLike | null>;
  put(key: string, value: ReadableStream | ArrayBuffer | string | null, options?: R2PutOptions): Promise<unknown>;
  delete(keys: string | string[]): Promise<void>;
}

export interface Env {
  CLIPS_BUCKET: R2BucketLike;
  /** "true" (default) | "false" for white-label; "an"/"aus" accepted too. */
  SHOW_TELL_BRANDING?: string;
  /** Legacy name from workers/tell-clips ("an" | "aus"), used when SHOW_TELL_BRANDING is unset. */
  BRANDING?: string;
  TELL_SITE_URL?: string;
  GENAI_URL?: string;
  /** Empty until launch: Mac CTA goes to the waitlist. */
  DOWNLOAD_URL?: string;
  /** Secret (wrangler secret put UPLOAD_TOKEN). Unset = uploads disabled. */
  UPLOAD_TOKEN?: string;
}

export const ID_PATTERN = /^[a-zA-Z0-9_-]{6,64}$/;
const ASSET_CACHE = "no-store";
const MAX_META_BYTES = 512 * 1024;

export function brandingEnabled(env: Env): boolean {
  const raw = env.SHOW_TELL_BRANDING ?? env.BRANDING ?? "true";
  const v = String(raw).trim().toLowerCase();
  return v !== "false" && v !== "aus";
}

function readMeta(meta: Record<string, string> | undefined, key: string): string | undefined {
  if (!meta) return undefined;
  for (const [k, v] of Object.entries(meta)) if (k.toLowerCase() === key) return v;
  return undefined;
}

/**
 * Privacy values that mark a clip as local-only. `local` and `confidential` are the generic markers; `point` and
 * `kunde` are the identifiers of the two built-in local-only profiles that shipping Tell clients send.
 */
export const LOCAL_ONLY_PRIVACY = /^(local|confidential|point|kunde)\b/;

/** Defense in depth: clips with a local-only privacy profile are never stored or served, even if mis-uploaded. */
export function isPrivacyBlocked(meta: Record<string, string> | undefined): boolean {
  const value = readMeta(meta, "privacy");
  if (value === undefined) return false;
  return LOCAL_ONLY_PRIVACY.test(value.trim().toLowerCase());
}

/** Single byte range only. Returns null to ignore the header (serve 200). */
export function parseRange(header: string | null, size: number): { offset: number; length: number } | "unsatisfiable" | null {
  if (!header) return null;
  const m = /^bytes=(\d*)-(\d*)$/.exec(header.trim());
  if (!m) return null;
  const [, startRaw, endRaw] = m;
  if (startRaw === "" && endRaw === "") return null;
  if (startRaw === "") {
    const suffix = Number(endRaw);
    if (suffix === 0 || size === 0) return "unsatisfiable";
    const length = Math.min(suffix, size);
    return { offset: size - length, length };
  }
  const start = Number(startRaw);
  if (start >= size) return "unsatisfiable";
  const end = endRaw === "" ? size - 1 : Math.min(Number(endRaw), size - 1);
  if (end < start) return null;
  return { offset: start, length: end - start + 1 };
}

function nonce(): string {
  return crypto.randomUUID().replace(/-/g, "");
}

function htmlHeaders(n: string, cache: string): Headers {
  return new Headers({
    "Content-Type": "text/html; charset=utf-8",
    "Cache-Control": cache,
    "Content-Security-Policy": `default-src 'none'; img-src 'self' data:; media-src 'self'; style-src 'nonce-${n}'; script-src 'nonce-${n}'; base-uri 'none'; form-action 'none'`,
    "X-Content-Type-Options": "nosniff",
    "Referrer-Policy": "no-referrer",
  });
}

function message(env: Env, lang: Lang, status: number, heading: string, line: string, cache = "no-store"): Response {
  const n = nonce();
  const body = renderMessageHtml({
    lang,
    heading,
    line,
    nonce: n,
    showBranding: brandingEnabled(env),
    tellSiteUrl: env.TELL_SITE_URL || "https://usetell.app",
  });
  return new Response(body, { status, headers: htmlHeaders(n, cache) });
}

const MESSAGES = {
  de: {
    notFound: ["Clip nicht gefunden", "Der Link stimmt nicht oder der Clip wurde gelöscht."],
    badRequest: ["Ungültiger Link", "Diese Clip-Adresse gibt es so nicht."],
    forbidden: ["Clip nicht öffentlich", "Dieser Clip bleibt auf dem Mac, auf dem er aufgenommen wurde."],
  },
  en: {
    notFound: ["Clip not found", "The link is wrong or the clip was deleted."],
    badRequest: ["Invalid link", "This clip address doesn't exist."],
    forbidden: ["Clip not public", "This clip stays on the Mac it was recorded on."],
  },
} as const;

const notFound = (env: Env, lang: Lang) => message(env, lang, 404, ...MESSAGES[lang].notFound);
const badRequest = (env: Env, lang: Lang) => message(env, lang, 400, ...MESSAGES[lang].badRequest);
const forbidden = (env: Env, lang: Lang) => message(env, lang, 403, ...MESSAGES[lang].forbidden, "no-store");

function toNumber(value: string | undefined): number | undefined {
  if (value === undefined || value.trim() === "") return undefined;
  const n = Number(value);
  return Number.isFinite(n) && n >= 0 ? n : undefined;
}

function decodeMetaText(value: string | undefined): string | undefined {
  if (value === undefined) return undefined;
  // S3 metadata is ASCII; Tell percent-encodes UTF-8 titles. Literal % stays as is.
  if (!value.includes("%")) return value;
  try {
    return decodeURIComponent(value);
  } catch {
    return value;
  }
}

interface ClipExtras {
  title?: string;
  lang?: string;
  privacy?: string;
  chapters: Chapter[];
  transcript: TranscriptLine[];
}

async function loadExtras(bucket: R2BucketLike, id: string): Promise<ClipExtras | null> {
  const empty: ClipExtras = { chapters: [], transcript: [] };
  let obj;
  try {
    obj = await bucket.get(`${id}/meta.json`);
  } catch {
    return null;
  }
  if (!obj) return empty;
  // Fail closed: if meta.json exists but exceeds MAX_META_BYTES, refuse all clip routes rather than skipping privacy checks.
  if (obj.size > MAX_META_BYTES) return { ...empty, privacy: "local" };
  if (isPrivacyBlocked(obj.customMetadata)) return { ...empty, privacy: "local" };
  let data: unknown;
  try {
    data = JSON.parse(await obj.text());
  } catch {
    return null;
  }
  if (!data || typeof data !== "object" || Array.isArray(data)) return null;
  const d = data as Record<string, unknown>;
  const list = <T>(raw: unknown, key: string, max: number, map: (t: number, s: string) => T): T[] => {
    if (!Array.isArray(raw)) return [];
    const out: T[] = [];
    for (const item of raw.slice(0, max)) {
      if (!item || typeof item !== "object") continue;
      const r = item as Record<string, unknown>;
      const t = Number(r.t);
      const s = r[key];
      if (Number.isFinite(t) && t >= 0 && typeof s === "string" && s.trim()) out.push(map(t, s.slice(0, 2000)));
    }
    return out.sort((a, b) => (a as { t: number }).t - (b as { t: number }).t);
  };
  return {
    title: typeof d.title === "string" ? d.title.slice(0, 300) : undefined,
    lang: typeof d.lang === "string" ? d.lang : undefined,
    privacy: typeof d.privacy === "string" ? d.privacy : undefined,
    chapters: list(d.chapters, "title", 300, (t, title) => ({ t, title })),
    transcript: list(d.transcript, "text", 5000, (t, text) => ({ t, text })),
  };
}

async function viewer(request: Request, env: Env, id: string): Promise<Response> {
  const bucket = env.CLIPS_BUCKET;
  const [video, poster, extras] = await Promise.all([
    bucket.head(`${id}/video`),
    bucket.head(`${id}/poster`),
    loadExtras(bucket, id),
  ]);
  if (!extras) return json(503, { error: "metadata_unavailable" });
  const meta = video?.customMetadata;
  const lang = detectLang(extras.lang ?? readMeta(meta, "lang"), request.headers.get("Accept-Language"));
  if (!video) return notFound(env, lang);
  if (isPrivacyBlocked(meta) || isPrivacyBlocked(extras.privacy ? { privacy: extras.privacy } : undefined)) {
    return forbidden(env, lang);
  }
  const n = nonce();
  const width = toNumber(readMeta(meta, "width"));
  const height = toNumber(readMeta(meta, "height"));
  const html = renderViewerHtml({
    id,
    lang,
    origin: new URL(request.url).origin,
    title: extras.title ?? decodeMetaText(readMeta(meta, "title")),
    durationSeconds: toNumber(readMeta(meta, "duration")),
    recorded: readMeta(meta, "recorded"),
    videoType: video.httpMetadata?.contentType || "video/mp4",
    width: width && height ? Math.round(width) : undefined,
    height: width && height ? Math.round(height) : undefined,
    hasPoster: Boolean(poster) && !isPrivacyBlocked(poster?.customMetadata),
    chapters: extras.chapters,
    transcript: extras.transcript,
    showBranding: brandingEnabled(env),
    tellSiteUrl: env.TELL_SITE_URL || "https://usetell.app",
    genAiUrl: env.GENAI_URL || "https://generation-ai.org/join?from=tell-clip",
    downloadUrl: env.DOWNLOAD_URL || "",
    nonce: n,
  });
  return new Response(request.method === "HEAD" ? null : html, {
    status: 200,
    headers: htmlHeaders(n, "no-store"),
  });
}

async function asset(request: Request, env: Env, lang: Lang, id: string, kind: "video" | "poster"): Promise<Response> {
  const bucket = env.CLIPS_BUCKET;
  const key = `${id}/${kind}`;
  const [head, videoHead, extras] = await Promise.all([
    bucket.head(key),
    kind === "poster" ? bucket.head(`${id}/video`) : Promise.resolve(null),
    loadExtras(bucket, id),
  ]);
  if (!extras) return json(503, { error: "metadata_unavailable" });
  if (!head || (kind === "poster" && !videoHead)) return notFound(env, lang);
  if (
    isPrivacyBlocked(head.customMetadata) ||
    isPrivacyBlocked(videoHead?.customMetadata) ||
    isPrivacyBlocked(extras.privacy ? { privacy: extras.privacy } : undefined)
  ) {
    return forbidden(env, lang);
  }

  const allowed = kind === "video" ? ["video/mp4", "video/webm"] : ["image/jpeg", "image/png", "image/webp"];
  const contentType = head.httpMetadata?.contentType;
  if (!contentType || !allowed.includes(contentType)) return notFound(env, lang);
  const headers = new Headers({
    "Content-Type": contentType,
    "Accept-Ranges": "bytes",
    ETag: head.httpEtag,
    "Last-Modified": head.uploaded.toUTCString(),
    "Cache-Control": ASSET_CACHE,
    "Content-Security-Policy": "default-src 'none'; sandbox",
    "X-Content-Type-Options": "nosniff",
  });

  const inm = request.headers.get("If-None-Match");
  if (inm && inm.split(",").some((t) => t.trim() === head.httpEtag || t.trim() === "*")) {
    return new Response(null, { status: 304, headers });
  }

  const ifRange = request.headers.get("If-Range");
  const rangeHeader = ifRange && ifRange.trim() !== head.httpEtag ? null : request.headers.get("Range");
  const range = parseRange(rangeHeader, head.size);
  if (range === "unsatisfiable") {
    headers.set("Content-Range", `bytes */${head.size}`);
    headers.set("Cache-Control", "no-store");
    return new Response(null, { status: 416, headers });
  }

  if (request.method === "HEAD") {
    headers.set("Content-Length", String(range ? range.length : head.size));
    if (range) headers.set("Content-Range", `bytes ${range.offset}-${range.offset + range.length - 1}/${head.size}`);
    return new Response(null, { status: range ? 206 : 200, headers });
  }

  const obj = await bucket.get(key, { onlyIf: { etagMatches: head.etag }, range: range ?? undefined });
  if (!obj) return notFound(env, lang);
  if (!("body" in obj) || obj.etag !== head.etag) return json(412, { error: "asset_changed" });
  if (isPrivacyBlocked(obj.customMetadata)) return forbidden(env, lang);
  if (obj.httpMetadata?.contentType !== contentType) return notFound(env, lang);
  if (range) {
    headers.set("Content-Length", String(range.length));
    headers.set("Content-Range", `bytes ${range.offset}-${range.offset + range.length - 1}/${head.size}`);
    return new Response(obj.body, { status: 206, headers });
  }
  headers.set("Content-Length", String(head.size));
  return new Response(obj.body, { status: 200, headers });
}

function json(status: number, data: unknown, extra: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(data), {
    status,
    headers: { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff", ...extra },
  });
}

/** Constant-time Bearer check: requires Bearer scheme and compares SHA-256 digests so neither content nor length leaks. */
export async function authorized(request: Request, env: Env): Promise<boolean> {
  const expected = env.UPLOAD_TOKEN || "";
  if (!expected) return false;
  const authHeader = request.headers.get("Authorization") || "";
  const match = /^Bearer\s+(\S.*)$/i.exec(authHeader);
  if (!match) return false;
  const given = match[1];
  const enc = new TextEncoder();
  const [a, b] = await Promise.all([
    crypto.subtle.digest("SHA-256", enc.encode(expected)),
    crypto.subtle.digest("SHA-256", enc.encode(given)),
  ]);
  const x = new Uint8Array(a);
  const y = new Uint8Array(b);
  let diff = given.length === 0 ? 1 : 0;
  for (let i = 0; i < x.length; i++) diff |= x[i] ^ y[i];
  return diff === 0;
}

function decodeHeader(value: string | null, max: number): string | undefined {
  if (!value) return undefined;
  let v = value;
  try {
    v = decodeURIComponent(value);
  } catch {
    // keep raw
  }
  v = v.trim().slice(0, max).replace(/[\uD800-\uDBFF]$/, "");
  return v || undefined;
}

async function upload(request: Request, env: Env, id: string): Promise<Response> {
  if (request.method !== "PUT" && request.method !== "DELETE") {
    return json(405, { ok: false, error: "method_not_allowed" }, { Allow: "PUT, DELETE" });
  }
  if (!(await authorized(request, env))) return json(401, { ok: false, error: "unauthorized" }, { "WWW-Authenticate": "Bearer" });
  if (id === "revoked" || !ID_PATTERN.test(id)) return json(400, { ok: false, error: "invalid_id" });
  const bucket = env.CLIPS_BUCKET;

  if (request.method === "DELETE") {
    await bucket.put(`revoked/${id}`, "1");
    await bucket.delete([`${id}/video`, `${id}/poster`, `${id}/meta.json`]);
    return json(200, { ok: true, revoked: id });
  }

  if (await bucket.head(`revoked/${id}`)) return json(410, { error: "revoked" });

  // Defense in depth: normalize once before checking and storing so encoded values never bypass the offline lock.
  const rawPrivacyHeader = request.headers.get("X-Tell-Privacy");
  const normalizedPrivacy = decodeHeader(rawPrivacyHeader, 40);
  if (
    isPrivacyBlocked(rawPrivacyHeader ? { privacy: rawPrivacyHeader } : undefined) ||
    isPrivacyBlocked(normalizedPrivacy ? { privacy: normalizedPrivacy } : undefined)
  ) {
    return json(403, { ok: false, error: "privacy_local_only" });
  }

  const url = new URL(request.url);
  const teil = url.searchParams.get("teil") ?? "video";
  const contentType = (request.headers.get("Content-Type") || "").split(";")[0].trim().toLowerCase();
  const clipUrl = `${url.origin}/c/${id}`;

  async function uploaded(part: string, key: string): Promise<Response> {
    if (await bucket.head(`revoked/${id}`)) {
      await bucket.delete(key);
      return json(410, { error: "revoked" });
    }
    return json(201, { ok: true, url: clipUrl, teil: part });
  }

  if (teil === "meta") {
    const declared = Number(request.headers.get("Content-Length") || "0");
    if (declared > MAX_META_BYTES) return json(413, { ok: false, error: "meta_too_large" });
    const reader = request.body?.getReader();
    const chunks: Uint8Array[] = [];
    let size = 0;
    while (reader) {
      const { done, value } = await reader.read();
      if (done) break;
      size += value.byteLength;
      if (size > MAX_META_BYTES) {
        await reader.cancel();
        return json(413, { ok: false, error: "meta_too_large" });
      }
      chunks.push(value);
    }
    const bytes = new Uint8Array(size);
    let offset = 0;
    for (const chunk of chunks) {
      bytes.set(chunk, offset);
      offset += chunk.byteLength;
    }
    const text = new TextDecoder().decode(bytes);
    let data: unknown;
    try {
      data = JSON.parse(text);
    } catch {
      return json(400, { ok: false, error: "invalid_json" });
    }
    if (!data || typeof data !== "object" || Array.isArray(data)) return json(400, { ok: false, error: "invalid_json" });
    const privacy = (data as Record<string, unknown>).privacy;
    if (typeof privacy === "string" && isPrivacyBlocked({ privacy })) return json(403, { ok: false, error: "privacy_local_only" });
    await bucket.put(`${id}/meta.json`, text, { httpMetadata: { contentType: "application/json" } });
    return uploaded("meta", `${id}/meta.json`);
  }

  if (!request.body) return json(400, { ok: false, error: "empty_body" });

  if (teil === "poster") {
    const type = contentType === "image/png" ? "image/png" : "image/jpeg";
    await bucket.put(`${id}/poster`, request.body, { httpMetadata: { contentType: type } });
    return uploaded("poster", `${id}/poster`);
  }

  if (teil !== "video") return json(400, { ok: false, error: "invalid_teil" });

  const type = contentType === "video/webm" ? "video/webm" : "video/mp4";
  const customMetadata: Record<string, string> = {};
  for (const [key, header, max] of [
    ["title", "X-Tell-Title", 300],
    ["lang", "X-Tell-Lang", 10],
    ["duration", "X-Tell-Seconds", 20],
    ["recorded", "X-Tell-Recorded", 40],
    ["width", "X-Tell-Width", 10],
    ["height", "X-Tell-Height", 10],
  ] as const) {
    const v = decodeHeader(request.headers.get(header), max);
    // Titles go back in percent-encoded, matching the S3 upload path the viewer already decodes.
    if (v) customMetadata[key] = key === "title" ? encodeURIComponent(v) : v;
  }
  if (normalizedPrivacy) customMetadata.privacy = normalizedPrivacy;
  await bucket.put(`${id}/video`, request.body, { httpMetadata: { contentType: type }, customMetadata });
  return uploaded("video", `${id}/video`);
}

export async function handleRequest(request: Request, env: Env): Promise<Response> {
  const { pathname } = new URL(request.url);
  // The URL parser already resolves "." and ".." segments; encoded ones (%2e%2e, %2f) fail ID_PATTERN.
  const segs = pathname.replace(/^\/+/, "").split("/");
  if (segs[segs.length - 1] === "") segs.pop();

  if (segs[0] === "upload" && segs.length === 2) return upload(request, env, segs[1]);

  if (request.method !== "GET" && request.method !== "HEAD") {
    return new Response("Method Not Allowed", { status: 405, headers: { Allow: "GET, HEAD", "Cache-Control": "no-store" } });
  }
  const lang = detectLang(undefined, request.headers.get("Accept-Language"));

  if (segs[0] !== "c" || segs.length < 2 || segs.length > 3) return notFound(env, lang);
  const id = segs[1];
  if (id === "revoked" || !ID_PATTERN.test(id)) return badRequest(env, lang);
  let response: Response;
  if (segs.length === 2) response = await viewer(request, env, id);
  else if (segs[2] === "video" || segs[2] === "poster") response = await asset(request, env, lang, id, segs[2]);
  else return notFound(env, lang);
  // Check after selecting the representation so a concurrent revoke wins even if cleanup failed.
  if (await env.CLIPS_BUCKET.head(`revoked/${id}`)) {
    await response.body?.cancel();
    return notFound(env, lang);
  }
  return response;
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    try {
      return await handleRequest(request, env);
    } catch {
      return new Response("Fehler beim Laden des Clips", { status: 500, headers: { "Cache-Control": "no-store" } });
    }
  },
};
