// In-memory stand-in for an R2 bucket binding (head/get with range, put, delete).
export function makeBucket(objects) {
  const store = new Map();
  for (const [key, o] of Object.entries(objects)) {
    const data = typeof o.data === "string" ? new TextEncoder().encode(o.data) : o.data;
    store.set(key, {
      key,
      data,
      size: data.byteLength,
      httpEtag: `"${o.etag ?? "etag-" + key.replace(/\W/g, "")}"`,
      uploaded: new Date("2026-11-28T10:00:00Z"),
      httpMetadata: { contentType: o.contentType },
      customMetadata: o.customMetadata ?? {},
    });
  }
  const meta = (o) => ({
    key: o.key,
    size: o.size,
    etag: o.httpEtag.slice(1, -1),
    httpEtag: o.httpEtag,
    uploaded: o.uploaded,
    httpMetadata: o.httpMetadata,
    customMetadata: o.customMetadata,
  });
  const calls = [];
  return {
    calls,
    store,
    async put(key, value, options = {}) {
      calls.push(["put", key, options]);
      let data;
      if (value === null || value === undefined) data = new Uint8Array();
      else if (typeof value === "string") data = new TextEncoder().encode(value);
      else if (value instanceof ArrayBuffer) data = new Uint8Array(value);
      else data = new Uint8Array(await new Response(value).arrayBuffer());
      store.set(key, {
        key,
        data,
        size: data.byteLength,
        httpEtag: `"put-${key.replace(/\W/g, "")}"`,
        uploaded: new Date("2026-11-29T10:00:00Z"),
        httpMetadata: options.httpMetadata ?? {},
        customMetadata: options.customMetadata ?? {},
      });
      return meta(store.get(key));
    },
    async delete(keys) {
      calls.push(["delete", keys]);
      for (const k of Array.isArray(keys) ? keys : [keys]) store.delete(k);
    },
    async head(key) {
      calls.push(["head", key]);
      const o = store.get(key);
      return o ? meta(o) : null;
    },
    async get(key, options) {
      calls.push(["get", key, options]);
      const o = store.get(key);
      if (!o) return null;
      if (options?.onlyIf && options.onlyIf.etagMatches !== meta(o).etag) return meta(o);
      let bytes = o.data;
      const r = options?.range;
      if (r) {
        const offset = r.suffix !== undefined ? o.size - r.suffix : r.offset ?? 0;
        const length = r.suffix !== undefined ? r.suffix : r.length ?? o.size - offset;
        bytes = o.data.slice(offset, offset + length);
      }
      return {
        ...meta(o),
        body: new Blob([bytes]).stream(),
        text: async () => new TextDecoder().decode(bytes),
      };
    },
  };
}

export function videoBytes(n = 64) {
  const out = new Uint8Array(n);
  for (let i = 0; i < n; i++) out[i] = i;
  return out;
}
