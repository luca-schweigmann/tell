// Run: node --test clip-worker/test/worker.test.mjs (Node >= 22.18 strips TypeScript natively, no npm install).
import { test, describe } from "node:test";
import assert from "node:assert/strict";
import worker, { parseRange, isPrivacyBlocked, brandingEnabled } from "../src/worker.ts";
import { detectLang, macCta, FALLBACK_POSTER, escapeHtml } from "../src/viewer.ts";
import { TELL_MARK_SRC } from "../src/tell-mark.ts";
import { makeBucket, videoBytes } from "./mock-r2.mjs";

const ID = "Ab3_x-9KqLm2";
const ORIGIN = "https://usetell.app";
const VIDEO = videoBytes(64);

function env(overrides = {}, objects) {
  return {
    CLIPS_BUCKET: makeBucket(
      objects ?? {
        [`${ID}/video`]: {
          data: VIDEO,
          contentType: "video/mp4",
          etag: "v1",
          customMetadata: {
            title: `<script>alert("x")</script> Demo & "Test"`,
            duration: "154",
            recorded: "2026-11-28",
            width: "1920",
            height: "1080",
          },
        },
        [`${ID}/poster`]: { data: "JPEGDATA", contentType: "image/jpeg", etag: "p1" },
        [`${ID}/meta.json`]: {
          data: JSON.stringify({
            chapters: [
              { t: 42, title: "Zweites <b>Kapitel</b>" },
              { t: 0, title: "Start" },
            ],
            transcript: [{ t: 3.5, text: "Hallo zusammen" }],
          }),
          contentType: "application/json",
        },
      },
    ),
    SHOW_TELL_BRANDING: "true",
    TELL_SITE_URL: "https://usetell.app",
    GENAI_URL: "https://generation-ai.org/join?from=tell-clip",
    ...overrides,
  };
}

const get = (path, e, headers = {}) => worker.fetch(new Request(ORIGIN + path, { headers }), e);

describe("GET /c/:id viewer", () => {
  test("200 HTML with Tell branding, ref link, Generation AI line, OG tags, escaped title", async () => {
    const res = await get(`/c/${ID}`, env());
    assert.equal(res.status, 200);
    assert.match(res.headers.get("content-type"), /^text\/html/);
    const html = await res.text();

    assert.ok(html.includes("Aufgenommen mit Tell · Diktat für den Mac, kostenlos und lokal"));
    assert.ok(html.includes(`https://usetell.app/?ref=clip`), "generic referral link");
    assert.ok(html.includes(`<a href="https://usetell.app/?ref=clip#zugang">Auf die Warteliste</a>`), "Mac CTA → waitlist");
    assert.ok(/<img class="mark" src="data:image\/[a-z]+;base64,[A-Za-z0-9+/=]+" width="20" height="20" alt=""/.test(html), "inline TellMark data-URI");
    assert.ok(html.indexOf('<img class="mark"') < html.indexOf("<span>Aufgenommen mit Tell"), "TellMark sits before the line");
    assert.ok(html.includes('<html lang="de">'));
    assert.ok(html.includes("Link an mich schicken"));
    assert.ok(html.includes("Link kopieren"));
    assert.ok(
      html.includes(`mailto:?subject=Tell%20f%C3%BCr%20Mac&amp;body=https%3A%2F%2Fusetell.app%2F%3Fref%3Dclip`),
      "mailto with encoded ref link",
    );
    assert.ok(html.includes(`Wie das gebaut ist: <a href="https://generation-ai.org/join?from=tell-clip">Generation AI</a>`));

    assert.ok(html.includes(`<meta property="og:video" content="${ORIGIN}/c/${ID}/video">`));
    assert.ok(html.includes(`<meta property="og:image" content="${ORIGIN}/c/${ID}/poster">`));
    assert.ok(html.includes(`<meta property="og:video:type" content="video/mp4">`));
    assert.ok(html.includes(`<meta name="twitter:card" content="summary_large_image">`));
    assert.ok(html.includes(`<meta property="og:url" content="${ORIGIN}/c/${ID}">`));

    assert.ok(!html.includes(`<script>alert`), "raw title script must not appear");
    assert.ok(html.includes("&lt;script&gt;alert(&quot;x&quot;)&lt;/script&gt; Demo &amp; &quot;Test&quot;"));
    assert.ok(html.includes("Zweites &lt;b&gt;Kapitel&lt;/b&gt;"), "chapter titles escaped");

    assert.ok(html.includes(`<video controls playsinline preload="metadata" poster="/c/${ID}/poster"`));
    assert.ok(html.includes(`<span class="num">2:34</span>`), "duration in tabular nums");
    assert.ok(html.includes("28. November 2026"));
    assert.ok(html.indexOf('data-t="0"') < html.indexOf('data-t="42"'), "chapters sorted by time");
    assert.ok(html.includes("Hallo zusammen"));

    assert.ok(!html.includes("—"), "no em dash");
    assert.ok(!/(src|href)="https?:\/\/(?!usetell\.app|generation-ai\.org)/.test(html), "no external resources");
    assert.ok(!/<link[^>]+stylesheet|<script[^>]+src=/.test(html), "no external css/js");
    const csp = res.headers.get("content-security-policy");
    assert.match(csp, /default-src 'none'/);
    const nonce = /script-src 'nonce-([a-f0-9]+)'/.exec(csp)[1];
    assert.ok(html.includes(`<script nonce="${nonce}">`));
  });

  test("SHOW_TELL_BRANDING=false omits both branding lines", async () => {
    const res = await get(`/c/${ID}`, env({ SHOW_TELL_BRANDING: "false" }));
    assert.equal(res.status, 200);
    const html = await res.text();
    for (const needle of [
      "Aufgenommen mit Tell",
      "kostenlos für Mac",
      "Auf die Warteliste",
      "Link an mich schicken",
      '<img class="mark"',
      "data:image/webp",
      "Link kopieren",
      "Wie das gebaut ist",
      "Generation AI",
      "generation-ai.org",
      "usetell.app/?ref=clip",
      `og:site_name`,
    ]) {
      assert.ok(!html.includes(needle), `white-label must not contain "${needle}"`);
    }
    assert.ok(html.includes(`og:video`), "OG tags stay");
    assert.ok(html.includes("<video"), "player stays");
  });

  test("SHOW_TELL_BRANDING=\"FALSE \" is also off, missing var defaults to on", async () => {
    const off = await (await get(`/c/${ID}`, env({ SHOW_TELL_BRANDING: "FALSE " }))).text();
    assert.ok(!off.includes("Aufgenommen mit Tell"));
    const def = await (await get(`/c/${ID}`, env({ SHOW_TELL_BRANDING: undefined }))).text();
    assert.ok(def.includes("Aufgenommen mit Tell · Diktat für den Mac, kostenlos und lokal"));
  });

  test("no poster: no og:image, twitter summary card, dark fallback poster (no loading speck)", async () => {
    const e = env({}, { [`${ID}/video`]: { data: VIDEO, contentType: "video/webm" } });
    const html = await (await get(`/c/${ID}`, e)).text();
    assert.ok(!html.includes("og:image"));
    assert.ok(html.includes(`<meta name="twitter:card" content="summary">`));
    assert.ok(html.includes(` poster="${escapeHtml(FALLBACK_POSTER)}"`), "Obsidian data: poster");
    assert.ok(FALLBACK_POSTER.startsWith("data:image/svg+xml,") && FALLBACK_POSTER.includes("%2314161D"));
    assert.ok(html.includes(`type="video/webm"`));
    assert.ok(html.includes("<title>Tell-Clip</title>"));
  });

  test("percent-encoded UTF-8 title from S3 metadata is decoded", async () => {
    const e = env({}, { [`${ID}/video`]: { data: VIDEO, contentType: "video/mp4", customMetadata: { title: encodeURIComponent("Größe prüfen") } } });
    const html = await (await get(`/c/${ID}`, e)).text();
    assert.ok(html.includes("<h1>Größe prüfen</h1>"));
  });
});

describe("GET /c/:id/video", () => {
  test("full request: 200 with length, etag, accept-ranges, no-store cache for effective revocation", async () => {
    const res = await get(`/c/${ID}/video`, env());
    assert.equal(res.status, 200);
    assert.equal(res.headers.get("content-type"), "video/mp4");
    assert.equal(res.headers.get("accept-ranges"), "bytes");
    assert.equal(res.headers.get("content-length"), "64");
    assert.equal(res.headers.get("etag"), `"v1"`);
    assert.equal(res.headers.get("cache-control"), "no-store");
    assert.equal(res.headers.get("content-range"), null);
    const body = new Uint8Array(await res.arrayBuffer());
    assert.deepEqual(body, VIDEO);
  });

  test("Range: bytes=0-15 → 206 with exact Content-Range", async () => {
    const res = await get(`/c/${ID}/video`, env(), { Range: "bytes=0-15" });
    assert.equal(res.status, 206);
    assert.equal(res.headers.get("content-range"), "bytes 0-15/64");
    assert.equal(res.headers.get("content-length"), "16");
    assert.equal(res.headers.get("accept-ranges"), "bytes");
    assert.equal(res.headers.get("etag"), `"v1"`);
    assert.equal(res.headers.get("cache-control"), "no-store");
    assert.deepEqual(new Uint8Array(await res.arrayBuffer()), VIDEO.slice(0, 16));
  });

  test("open-ended and suffix ranges, 416 past the end", async () => {
    const open = await get(`/c/${ID}/video`, env(), { Range: "bytes=60-" });
    assert.equal(open.status, 206);
    assert.equal(open.headers.get("content-range"), "bytes 60-63/64");
    assert.deepEqual(new Uint8Array(await open.arrayBuffer()), VIDEO.slice(60));

    const suffix = await get(`/c/${ID}/video`, env(), { Range: "bytes=-4" });
    assert.equal(suffix.status, 206);
    assert.equal(suffix.headers.get("content-range"), "bytes 60-63/64");

    const tooFar = await get(`/c/${ID}/video`, env(), { Range: "bytes=64-70" });
    assert.equal(tooFar.status, 416);
    assert.equal(tooFar.headers.get("content-range"), "bytes */64");
  });

  test("If-None-Match → 304, stale If-Range → full 200", async () => {
    const cached = await get(`/c/${ID}/video`, env(), { "If-None-Match": `"v1"` });
    assert.equal(cached.status, 304);
    const stale = await get(`/c/${ID}/video`, env(), { Range: "bytes=0-15", "If-Range": `"old"` });
    assert.equal(stale.status, 200);
    assert.equal(stale.headers.get("content-length"), "64");
  });

  test("parseRange edge cases", () => {
    assert.deepEqual(parseRange("bytes=0-15", 64), { offset: 0, length: 16 });
    assert.deepEqual(parseRange("bytes=10-999", 64), { offset: 10, length: 54 });
    assert.equal(parseRange("bytes=0-1,4-5", 64), null);
    assert.equal(parseRange("items=0-1", 64), null);
    assert.equal(parseRange("bytes=5-2", 64), null);
    assert.equal(parseRange("bytes=-0", 64), "unsatisfiable");
  });
});

describe("GET /c/:id/poster", () => {
  test("serves poster, 404 when absent", async () => {
    const ok = await get(`/c/${ID}/poster`, env());
    assert.equal(ok.status, 200);
    assert.equal(ok.headers.get("content-type"), "image/jpeg");
    assert.equal(await ok.text(), "JPEGDATA");

    const e = env({}, { [`${ID}/video`]: { data: VIDEO, contentType: "video/mp4" } });
    assert.equal((await get(`/c/${ID}/poster`, e)).status, 404);
  });
});

describe("ID validation and path traversal", () => {
  for (const path of [
    "/c/../secret",
    "/c/a/b",
    "/c/..%2Fsecret",
    "/c/%2e%2e%2fsecret",
    "/c/abc",
    `/c/${"a".repeat(65)}`,
    "/c/abc$def",
    `/c/${ID}/video/extra`,
    `/c/${ID}/meta.json`,
    "/c/",
    "/",
  ]) {
    test(`${path} → 400/404`, async () => {
      const e = env();
      const res = await get(path, e);
      assert.ok([400, 404].includes(res.status), `got ${res.status}`);
      assert.ok(!(await res.text()).includes("<video"));
      for (const [, key] of e.CLIPS_BUCKET.calls) assert.ok(!key.includes(".."), `bucket touched with ${key}`);
    });
  }

  test("raw meta.json is never served directly", async () => {
    const res = await get(`/c/${ID}/meta.json`, env());
    assert.equal(res.status, 404);
  });

  test("non-GET methods → 405", async () => {
    const res = await worker.fetch(new Request(`${ORIGIN}/c/${ID}`, { method: "POST" }), env());
    assert.equal(res.status, 405);
  });
});

describe("missing object", () => {
  test("viewer and video 404 with plain page", async () => {
    const e = env({}, {});
    for (const p of [`/c/${ID}`, `/c/${ID}/video`, `/c/${ID}/poster`]) {
      const res = await get(p, e);
      assert.equal(res.status, 404, p);
      const html = await res.text();
      assert.ok(html.includes("Clip nicht gefunden"));
    }
    const plain = await (await get(`/c/${ID}`, env({ SHOW_TELL_BRANDING: "false" }, {}))).text();
    assert.ok(plain.includes("Clip nicht gefunden"));
    assert.ok(!plain.includes("Tell"), "white-label 404 has no Tell mention");
  });
});

describe("privacy defense in depth (local-only profiles)", () => {
  for (const privacy of ["point", "kunde", "POINT", "Kunde", " KUNDE "]) {
    test(`privacy="${privacy}" → 403 no-store on every route`, async () => {
      const e = env({}, {
        [`${ID}/video`]: { data: VIDEO, contentType: "video/mp4", customMetadata: { privacy, title: "Geheim" } },
        [`${ID}/poster`]: { data: "JPEGDATA", contentType: "image/jpeg" },
      });
      for (const p of [`/c/${ID}`, `/c/${ID}/video`, `/c/${ID}/poster`]) {
        for (const headers of [{}, { Range: "bytes=0-15" }]) {
          const res = await get(p, e, headers);
          assert.equal(res.status, 403, p);
          assert.equal(res.headers.get("cache-control"), "no-store", p);
          const text = await res.text();
          assert.ok(!text.includes("Geheim"), "title never leaks");
          assert.ok(!text.includes("JPEGDATA"));
        }
      }
      assert.ok(!e.CLIPS_BUCKET.calls.some(([op, key]) => op === "get" && key.endsWith("/video")), "video bytes never read");
    });
  }

  test("privacy flag only in meta.json blocks viewer, video AND poster across GET/HEAD/Range/304", async () => {
    for (const marker of ["Kunde", "POINT"]) {
      const viaMeta = env({}, {
        [`${ID}/video`]: { data: VIDEO, contentType: "video/mp4" },
        [`${ID}/poster`]: { data: "JPEGDATA", contentType: "image/jpeg" },
        [`${ID}/meta.json`]: { data: JSON.stringify({ privacy: marker }) },
      });
      for (const path of [`/c/${ID}`, `/c/${ID}/video`, `/c/${ID}/poster`]) {
        for (const [method, headers] of [
          ["GET", {}],
          ["HEAD", {}],
          ["GET", { Range: "bytes=0-15" }],
          ["GET", { "If-None-Match": `"v1"` }],
        ]) {
          const res = await worker.fetch(new Request(ORIGIN + path, { method, headers }), viaMeta);
          assert.equal(res.status, 403, `${marker} ${method} ${path}`);
          assert.equal(res.headers.get("cache-control"), "no-store", `${marker} ${method} ${path}`);
        }
      }
      assert.ok(!viaMeta.CLIPS_BUCKET.calls.some(([op, key]) => op === "get" && key.endsWith("/video")), "video bytes never read");
    }

    const viaPoster = env({}, {
      [`${ID}/video`]: { data: VIDEO, contentType: "video/mp4" },
      [`${ID}/poster`]: { data: "JPEGDATA", contentType: "image/jpeg", customMetadata: { Privacy: "point" } },
    });
    assert.equal((await get(`/c/${ID}/poster`, viaPoster)).status, 403);
    assert.ok(!(await (await get(`/c/${ID}`, viaPoster)).text()).includes("og:image"));
  });

  test("PUT /upload rejects percent-encoded X-Tell-Privacy and bare Authorization without Bearer", async () => {
    const e = env({ UPLOAD_TOKEN: TOKEN }, {});
    const bare = await put(`/upload/${ID}`, e, { headers: { Authorization: TOKEN } });
    assert.equal(bare.status, 401);
    for (const encoded of ["%70oint", "%6bunde", "POINT%20(100%25%20lokal)"]) {
      const res = await put(`/upload/${ID}`, e, { headers: auth({ "X-Tell-Privacy": encoded }) });
      assert.equal(res.status, 403, encoded);
    }
    assert.ok(!e.CLIPS_BUCKET.calls.some(([op]) => op === "put"), "bucket stays clean");
  });

  test("oversized meta.json (>512 KiB) fails closed with 403 no-store on viewer, video and poster", async () => {
    const bigMeta = "x".repeat(512 * 1024 + 16);
    const e = env({}, {
      [`${ID}/video`]: { data: VIDEO, contentType: "video/mp4" },
      [`${ID}/poster`]: { data: "JPEGDATA", contentType: "image/jpeg" },
      [`${ID}/meta.json`]: { data: bigMeta },
    });
    for (const path of [`/c/${ID}`, `/c/${ID}/video`, `/c/${ID}/poster`]) {
      const res = await get(path, e);
      assert.equal(res.status, 403, path);
      assert.equal(res.headers.get("cache-control"), "no-store", path);
    }
    assert.ok(!e.CLIPS_BUCKET.calls.some(([op, key]) => op === "get" && key.endsWith("/video")), "video bytes never read");
  });

  test("viewer puts video aspect-ratio inside nonce-authorized style block without inline style attribute", async () => {
    const html = await (await get(`/c/${ID}`, env())).text();
    assert.ok(!/<video[^>]*\sstyle=/.test(html), "no inline style attribute blocked by CSP");
    assert.ok(html.includes(".stage video{aspect-ratio:1920/1080}"));
  });

  test("isPrivacyBlocked only matches local-only profiles", () => {
    assert.equal(isPrivacyBlocked({ privacy: "privat" }), false);
    assert.equal(isPrivacyBlocked({ privacy: "localhost" }), false);
    assert.equal(isPrivacyBlocked({ privacy: "Local" }), true);
    assert.equal(isPrivacyBlocked({ privacy: "confidential" }), true);
    assert.equal(isPrivacyBlocked({ privacy: "pointless" }), false);
    assert.equal(isPrivacyBlocked({}), false);
    assert.equal(isPrivacyBlocked(undefined), false);
    assert.equal(isPrivacyBlocked({ PRIVACY: "Point (100 % lokal)" }), true);
  });
});

const TOKEN = "s3cr3t-token-0123456789abcdef";
const put = (path, e, { headers = {}, body = "BYTES", method = "PUT" } = {}) =>
  worker.fetch(new Request(ORIGIN + path, { method, headers, body: method === "PUT" ? body : undefined }), e);
const auth = (extra = {}) => ({ Authorization: `Bearer ${TOKEN}`, ...extra });

describe("PUT /upload/:id", () => {
  test("401 without token, with wrong token, and when UPLOAD_TOKEN is unset", async () => {
    const e = env({ UPLOAD_TOKEN: TOKEN });
    for (const headers of [{}, { Authorization: "Bearer wrong" }, { Authorization: `Bearer ${TOKEN}x` }, { Authorization: TOKEN.slice(0, -1) }, { Authorization: "Bearer " }]) {
      const res = await put(`/upload/${ID}`, e, { headers });
      assert.equal(res.status, 401, JSON.stringify(headers));
      assert.equal(res.headers.get("cache-control"), "no-store");
    }
    const off = env({ UPLOAD_TOKEN: "" });
    assert.equal((await put(`/upload/${ID}`, off, { headers: { Authorization: "Bearer " } })).status, 401);
    assert.ok(!e.CLIPS_BUCKET.calls.some(([op]) => op === "put" || op === "delete"), "bucket untouched");
  });

  test("valid token: 201, video stored with type + metadata, viewer serves it", async () => {
    const e = env({ UPLOAD_TOKEN: TOKEN }, {});
    const res = await put(`/upload/${ID}`, e, {
      headers: auth({ "Content-Type": "video/mp4", "X-Tell-Title": encodeURIComponent("Größe prüfen"), "X-Tell-Lang": "en", "X-Tell-Seconds": "94" }),
      body: VIDEO,
    });
    assert.equal(res.status, 201);
    assert.deepEqual(await res.json(), { ok: true, url: `${ORIGIN}/c/${ID}`, teil: "video" });
    const stored = e.CLIPS_BUCKET.store.get(`${ID}/video`);
    assert.deepEqual(stored.data, VIDEO);
    assert.equal(stored.httpMetadata.contentType, "video/mp4");
    assert.equal(stored.customMetadata.duration, "94");
    assert.equal(stored.customMetadata.lang, "en");

    const html = await (await get(`/c/${ID}`, e)).text();
    assert.ok(html.includes("<h1>Größe prüfen</h1>"), "title round-trips");
    assert.ok(html.includes('<html lang="en">'), "X-Tell-Lang → meta.lang");
    assert.ok(html.includes(`<span class="num">1:34</span>`));
    const vid = await get(`/c/${ID}/video`, e, { Range: "bytes=0-3" });
    assert.equal(vid.status, 206);
  });

  test("?teil=poster stores JPG (default) or PNG", async () => {
    const e = env({ UPLOAD_TOKEN: TOKEN }, {});
    assert.equal((await put(`/upload/${ID}?teil=poster`, e, { headers: auth(), body: "JPEG" })).status, 201);
    assert.equal(e.CLIPS_BUCKET.store.get(`${ID}/poster`).httpMetadata.contentType, "image/jpeg");
    const png = await put(`/upload/${ID}?teil=poster`, e, { headers: auth({ "Content-Type": "image/png" }), body: "PNG" });
    assert.equal(png.status, 201);
    assert.equal((await png.json()).teil, "poster");
    assert.equal(e.CLIPS_BUCKET.store.get(`${ID}/poster`).httpMetadata.contentType, "image/png");
  });

  test("?teil=meta stores JSON chapters, rejects invalid JSON and unknown teil", async () => {
    const e = env({ UPLOAD_TOKEN: TOKEN }, { [`${ID}/video`]: { data: VIDEO, contentType: "video/mp4" } });
    const meta = { title: "Mit Kapiteln", chapters: [{ t: 5, title: "Los geht's" }] };
    const res = await put(`/upload/${ID}?teil=meta`, e, { headers: auth({ "Content-Type": "application/json" }), body: JSON.stringify(meta) });
    assert.equal(res.status, 201);
    assert.equal(e.CLIPS_BUCKET.store.get(`${ID}/meta.json`).httpMetadata.contentType, "application/json");
    const html = await (await get(`/c/${ID}`, e)).text();
    assert.ok(html.includes("<h1>Mit Kapiteln</h1>"));
    assert.ok(html.includes("Los geht&#39;s"));

    assert.equal((await put(`/upload/${ID}?teil=meta`, e, { headers: auth(), body: "{nope" })).status, 400);
    assert.equal((await put(`/upload/${ID}?teil=meta`, e, { headers: auth(), body: "[1,2]" })).status, 400);
    assert.equal((await put(`/upload/${ID}?teil=zip`, e, { headers: auth() })).status, 400);
  });

  for (const privacy of ["point", "kunde", "POINT", " Kunde "]) {
    test(`X-Tell-Privacy: ${privacy.trim()} → 403 for video, poster and meta; nothing stored`, async () => {
      const e = env({ UPLOAD_TOKEN: TOKEN }, {});
      for (const q of ["", "?teil=poster", "?teil=meta"]) {
        const res = await put(`/upload/${ID}${q}`, e, { headers: auth({ "X-Tell-Privacy": privacy }), body: "{}" });
        assert.equal(res.status, 403, q);
      }
      assert.equal(e.CLIPS_BUCKET.store.size, 0);
    });
  }

  test("privacy point/kunde inside meta JSON → 403; harmless privacy passes", async () => {
    const e = env({ UPLOAD_TOKEN: TOKEN }, {});
    for (const privacy of ["point", "Kunde"]) {
      const res = await put(`/upload/${ID}?teil=meta`, e, { headers: auth(), body: JSON.stringify({ privacy }) });
      assert.equal(res.status, 403, privacy);
    }
    assert.equal(e.CLIPS_BUCKET.store.size, 0);
    assert.equal((await put(`/upload/${ID}?teil=meta`, e, { headers: auth(), body: JSON.stringify({ privacy: "privat" }) })).status, 201);
    assert.equal((await put(`/upload/${ID}`, e, { headers: auth({ "X-Tell-Privacy": "privat" }), body: VIDEO })).status, 201);
  });

  test("invalid id → 400 (after auth), other methods → 405", async () => {
    const e = env({ UPLOAD_TOKEN: TOKEN }, {});
    assert.equal((await put(`/upload/abc`, e, { headers: auth() })).status, 400);
    assert.equal((await put(`/upload/abc`, e)).status, 401);
    const post = await worker.fetch(new Request(`${ORIGIN}/upload/${ID}`, { method: "POST", headers: auth(), body: "x" }), e);
    assert.equal(post.status, 405);
    assert.equal(post.headers.get("allow"), "PUT, DELETE");
    assert.equal((await get(`/upload/${ID}`, e)).status, 405);
  });
});

describe("DELETE /upload/:id", () => {
  test("401 without token; with token deletes video, poster and meta.json, viewer then 404s", async () => {
    const e = env({ UPLOAD_TOKEN: TOKEN });
    assert.equal((await put(`/upload/${ID}`, e, { method: "DELETE" })).status, 401);
    assert.equal((await get(`/c/${ID}`, e)).status, 200);

    const res = await put(`/upload/${ID}`, e, { method: "DELETE", headers: auth() });
    assert.equal(res.status, 200);
    assert.deepEqual(await res.json(), { ok: true, revoked: ID });
    const del = e.CLIPS_BUCKET.calls.find(([op]) => op === "delete");
    assert.deepEqual(del[1], [`${ID}/video`, `${ID}/poster`, `${ID}/meta.json`]);
    assert.deepEqual([...e.CLIPS_BUCKET.store.keys()], [`revoked/${ID}`]);
    for (const p of [`/c/${ID}`, `/c/${ID}/video`, `/c/${ID}/poster`]) assert.equal((await get(p, e)).status, 404, p);
  });
});

describe("DOWNLOAD_URL", () => {
  test("empty → waitlist CTA (#zugang), set → download CTA with ref params", async () => {
    const off = await (await get(`/c/${ID}`, env({ DOWNLOAD_URL: "" }))).text();
    assert.ok(off.includes(`<a href="https://usetell.app/?ref=clip#zugang">Auf die Warteliste</a>`));
    assert.ok(!off.includes("Tell laden"));

    const on = await (await get(`/c/${ID}`, env({ DOWNLOAD_URL: "https://usetell.app/download/Tell.dmg" }))).text();
    assert.ok(on.includes(`<a href="https://usetell.app/download/Tell.dmg?ref=clip">Tell laden</a>`));
    assert.ok(!on.includes("Auf die Warteliste"));

    const en = await (await get(`/c/${ID}`, env({ DOWNLOAD_URL: "https://dl.example.com/tell?v=5" }), { "Accept-Language": "en-US,en;q=0.9" })).text();
    assert.ok(en.includes(`<a href="https://dl.example.com/tell?v=5&amp;ref=clip">Get Tell</a>`));
    const enWait = await (await get(`/c/${ID}`, env(), { "Accept-Language": "en" })).text();
    assert.ok(enWait.includes(">Join the waitlist</a>"));
  });

  test("macCta keeps a #fragment after the ref params", () => {
    const cta = macCta({ tellSiteUrl: "https://usetell.app", downloadUrl: "https://x.dev/get#mac", id: ID, lang: "de" });
    assert.equal(cta.href, `https://x.dev/get?ref=clip#mac`);
  });
});

describe("language de / en", () => {
  test("Accept-Language en → English copy, no Generation AI line", async () => {
    const res = await get(`/c/${ID}`, env(), { "Accept-Language": "en-GB,en;q=0.8" });
    const html = await res.text();
    assert.ok(html.includes('<html lang="en">'));
    assert.ok(html.includes("Recorded with Tell · free, on-device dictation for Mac"));
    assert.ok(html.includes("Send me the link"));
    assert.ok(html.includes("Copy link"));
    assert.ok(html.includes("November 28, 2026"));
    assert.ok(html.includes(">Chapters</h2>") && html.includes(">Transcript</h2>"));
    assert.ok(html.includes('<img class="mark" src="data:image/'), "TellMark in en too");
    for (const needle of ["Generation AI", "generation-ai.org", "Wie das gebaut ist", "Aufgenommen mit Tell", ">Kapitel</h2>"]) {
      assert.ok(!html.includes(needle), `en must not contain "${needle}"`);
    }
  });

  test("Accept-Language with de anywhere → German copy incl. Generation AI", async () => {
    for (const al of ["de-DE,de;q=0.9", "en-US,de;q=0.7", "de"]) {
      const html = await (await get(`/c/${ID}`, env(), { "Accept-Language": al })).text();
      assert.ok(html.includes("Aufgenommen mit Tell · Diktat für den Mac, kostenlos und lokal"), al);
      assert.ok(html.includes("Wie das gebaut ist: <a"), al);
    }
  });

  test("meta.lang beats Accept-Language (video metadata and meta.json)", async () => {
    const viaVideo = env({}, { [`${ID}/video`]: { data: VIDEO, contentType: "video/mp4", customMetadata: { lang: "de" } } });
    const de = await (await get(`/c/${ID}`, viaVideo, { "Accept-Language": "en" })).text();
    assert.ok(de.includes('<html lang="de">'));
    const viaMeta = env({}, {
      [`${ID}/video`]: { data: VIDEO, contentType: "video/mp4", customMetadata: { lang: "de" } },
      [`${ID}/meta.json`]: { data: JSON.stringify({ lang: "en" }) },
    });
    const en = await (await get(`/c/${ID}`, viaMeta, { "Accept-Language": "de" })).text();
    assert.ok(en.includes('<html lang="en">'));
  });

  test("404/403 pages follow Accept-Language", async () => {
    const nf = await (await get(`/c/${ID}`, env({}, {}), { "Accept-Language": "en" })).text();
    assert.ok(nf.includes("Clip not found") && nf.includes(">Tell for Mac</a>"));
    const blocked = env({}, { [`${ID}/video`]: { data: VIDEO, contentType: "video/mp4", customMetadata: { privacy: "kunde" } } });
    const fb = await get(`/c/${ID}/video`, blocked, { "Accept-Language": "en" });
    assert.equal(fb.status, 403);
    assert.ok((await fb.text()).includes("Clip not public"));
  });

  test("detectLang rules", () => {
    assert.equal(detectLang("en", "de"), "en");
    assert.equal(detectLang("de-AT", "en"), "de");
    assert.equal(detectLang(undefined, "fr-FR,fr;q=0.9"), "en");
    assert.equal(detectLang(undefined, "fr,de;q=0.5"), "de");
    assert.equal(detectLang(undefined, "dev"), "en");
    assert.equal(detectLang("xx", null), "de", "no header → German default");
  });
});

describe("branding aliases", () => {
  test('"an"/"aus" on SHOW_TELL_BRANDING and legacy BRANDING', async () => {
    const aus = await (await get(`/c/${ID}`, env({ SHOW_TELL_BRANDING: "aus" }))).text();
    assert.ok(!aus.includes("Aufgenommen mit Tell") && !aus.includes("Generation AI"));
    const an = await (await get(`/c/${ID}`, env({ SHOW_TELL_BRANDING: "an" }))).text();
    assert.ok(an.includes("Aufgenommen mit Tell"));
    const legacy = await (await get(`/c/${ID}`, env({ SHOW_TELL_BRANDING: undefined, BRANDING: "AUS" }))).text();
    assert.ok(!legacy.includes("Aufgenommen mit Tell"));
    assert.equal(brandingEnabled({ SHOW_TELL_BRANDING: "false", BRANDING: "an" }), false, "new var wins");
    assert.equal(brandingEnabled({ BRANDING: "an" }), true);
    assert.equal(brandingEnabled({}), true);
  });
});

describe("TellMark icon", () => {
  test("64 px Variante A data-URI: WebP, ≤ 12 KB base64, decodes to a 64×64 image", () => {
    const m = /^data:image\/webp;base64,([A-Za-z0-9+/]+=*)$/.exec(TELL_MARK_SRC);
    assert.ok(m, "data:image/webp;base64 URI");
    assert.ok(m[1].length <= 12 * 1024, `base64 ${m[1].length} B ≤ 12 KB`);
    const bin = Buffer.from(m[1], "base64");
    assert.equal(bin.toString("ascii", 0, 4), "RIFF");
    assert.equal(bin.toString("ascii", 8, 15), "WEBPVP8", "WebP container");
    assert.equal(bin.toString("ascii", 12, 16), "VP8L", "lossless");
    // VP8L header: 14-bit width-1 and height-1 after the 0x2f signature byte.
    const bits = bin.readUInt32LE(21);
    assert.equal((bits & 0x3fff) + 1, 64, "width 64");
    assert.equal(((bits >>> 14) & 0x3fff) + 1, 64, "height 64");
  });

  test("every <img> in branded, white-label and en pages is a data: URI (zero external requests)", async () => {
    const pages = [
      await (await get(`/c/${ID}`, env())).text(),
      await (await get(`/c/${ID}`, env({ SHOW_TELL_BRANDING: "false" }))).text(),
      await (await get(`/c/${ID}`, env(), { "Accept-Language": "en" })).text(),
    ];
    const imgs = pages.flatMap((h) => [...h.matchAll(/<img\b[^>]*>/g)].map((x) => x[0]));
    assert.equal(imgs.length, 2, "one mark per branded page, none on white-label");
    for (const tag of imgs) {
      const src = /\ssrc="([^"]*)"/.exec(tag)?.[1] ?? "";
      assert.ok(src.startsWith("data:image/"), `img src must be data:, got ${src.slice(0, 40)}`);
      assert.ok(/^data:image\/[a-z]+;base64,[A-Za-z0-9+/]+=*$/.test(src), "pure base64 payload, no URL");
    }
    assert.ok(!pages[1].includes("<img"), "white-label has no img at all");
  });
});

describe("SCRIPT_BRAND Mac vs iPad", () => {
  const MAC_UA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15";
  // Runs the page's real inline script against a stub navigator/document and reports which CTA shows.
  async function ctaFor(nav) {
    const html = await (await get(`/c/${ID}`, env())).text();
    const script = /<script nonce="[^"]*">([\s\S]*?)<\/script>/.exec(html)[1];
    const el = { "cta-mac": { hidden: false }, "cta-other": { hidden: true } };
    const doc = { querySelector: () => null, querySelectorAll: () => [], getElementById: (id) => el[id] ?? null };
    new Function("navigator", "document", script)(nav, doc);
    assert.notEqual(el["cta-mac"].hidden, el["cta-other"].hidden, "exactly one CTA visible");
    return el["cta-mac"].hidden ? "other" : "mac";
  }

  test("desktop Mac (maxTouchPoints 0) → Mac CTA", async () => {
    assert.equal(await ctaFor({ userAgent: MAC_UA, platform: "MacIntel", maxTouchPoints: 0 }), "mac");
  });
  test("iPadOS Safari (Mac UA, MacIntel, maxTouchPoints 5) → send/copy CTA", async () => {
    assert.equal(await ctaFor({ userAgent: MAC_UA, platform: "MacIntel", maxTouchPoints: 5 }), "other");
  });
  test("Mac with Playwright hasTouch (maxTouchPoints 1) still → Mac CTA", async () => {
    assert.equal(await ctaFor({ userAgent: MAC_UA, platform: "MacIntel", maxTouchPoints: 1 }), "mac");
  });
  test("iPhone and Windows → send/copy CTA", async () => {
    const iphone = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1";
    assert.equal(await ctaFor({ userAgent: iphone, platform: "iPhone", maxTouchPoints: 5 }), "other");
    assert.equal(await ctaFor({ userAgent: "Mozilla/5.0 (Windows NT 10.0; Win64; x64)", platform: "Win32", maxTouchPoints: 0 }), "other");
  });
});

describe("asset and viewer boundaries", () => {
  test("viewer links, clipboard and email carry only generic referral", async () => {
    const response = await get(`/c/${ID}`, env());
    assert.equal(response.headers.get("cache-control"), "no-store");
    const html = await response.text();
    assert.equal(response.headers.get("referrer-policy"), "no-referrer");
    for (const [, target] of html.matchAll(/(?:href|data-url)="((?:https?:|mailto:)[^"]*)"/g)) {
      assert.ok(!decodeURIComponent(target).includes(ID), target);
    }
  });

  test("asset headers and MIME allowlist apply to HEAD and GET", async () => {
    for (const [kind, allowed] of [["video", ["video/mp4", "video/webm"]], ["poster", ["image/jpeg", "image/png", "image/webp"]]]) {
      for (const type of [...allowed, "text/plain", undefined]) {
        const e = env();
        e.CLIPS_BUCKET.store.get(`${ID}/${kind}`).httpMetadata.contentType = type;
        for (const method of ["HEAD", "GET"]) {
          const res = await worker.fetch(new Request(`${ORIGIN}/c/${ID}/${kind}`, { method }), e);
          assert.equal(res.status, allowed.includes(type) ? 200 : 404);
          if (res.ok) {
            assert.equal(res.headers.get("Content-Security-Policy"), "default-src 'none'; sandbox");
            assert.equal(res.headers.get("X-Content-Type-Options"), "nosniff");
          }
        }
      }
    }
  });

  test("conditional reads pin the version and validate metadata on the actual body", async () => {
    for (const [change, status] of [["etag", 412], ["privacy", 403], ["type", 404]]) {
      const e = env();
      const bucket = e.CLIPS_BUCKET;
      const read = bucket.get;
      bucket.get = (key, options) => {
        if (key.endsWith("/video")) {
          assert.deepEqual(options.onlyIf, { etagMatches: "v1" });
          const item = bucket.store.get(key);
          if (change === "etag") item.httpEtag = '"v2"';
          if (change === "privacy") item.customMetadata = { privacy: "kunde" };
          if (change === "type") item.httpMetadata = { contentType: "text/plain" };
        }
        return read(key, options);
      };
      assert.equal((await get(`/c/${ID}/video`, e, { Range: "bytes=0-8" })).status, status);
    }
  });

  test("metadata read and parse failures block every public route", async () => {
    for (const mode of ["invalid", "read error", "bucket error"]) {
      const e = env();
      const read = e.CLIPS_BUCKET.get;
      e.CLIPS_BUCKET.get = async (key, options) => {
        if (!key.endsWith("meta.json")) return read(key, options);
        if (mode === "bucket error") throw new Error("unavailable");
        return { size: 2, async text() {
          if (mode === "read error") throw new Error("unreadable");
          return "{";
        } };
      };
      for (const suffix of ["", "/video", "/poster"]) {
        const res = await get(`/c/${ID}${suffix}`, e);
        assert.equal(res.status, 503);
        assert.equal(res.headers.get("cache-control"), "no-store");
      }
    }
  });

  test("a poster without its parent is unavailable and non-cacheable", async () => {
    const e = env();
    e.CLIPS_BUCKET.store.delete(`${ID}/video`);
    const res = await get(`/c/${ID}/poster`, e);
    assert.equal(res.status, 404);
    assert.equal(res.headers.get("cache-control"), "no-store");
  });

  test("revocation survives residual assets and rejects every late upload", async () => {
    const e = env({ UPLOAD_TOKEN: TOKEN });
    e.CLIPS_BUCKET.delete = async () => { throw new Error("cleanup interrupted"); };
    assert.equal((await put(`/upload/${ID}`, e, { method: "DELETE", headers: auth() })).status, 500);
    for (const suffix of ["", "/video", "/poster"]) assert.equal((await get(`/c/${ID}${suffix}`, e)).status, 404);
    for (const part of ["video", "poster", "meta"]) {
      assert.equal((await put(`/upload/${ID}?teil=${part}`, e, { headers: auth() })).status, 410);
    }
  });

  test("oversized chunked metadata is cancelled before end of stream", async () => {
    let cancelled = false;
    const body = new ReadableStream({
      pull(controller) { controller.enqueue(new Uint8Array(64 * 1024)); },
      cancel() { cancelled = true; },
    });
    const res = await worker.fetch(new Request(`${ORIGIN}/upload/${ID}?teil=meta`, {
      method: "PUT", headers: auth(), body, duplex: "half",
    }), env({ UPLOAD_TOKEN: TOKEN }));
    assert.equal(res.status, 413);
    assert.ok(cancelled);
  });

  test("title truncation keeps complete Unicode characters", async () => {
    const e = env({ UPLOAD_TOKEN: TOKEN });
    const prefix = "a".repeat(299);
    const res = await put(`/upload/${ID}`, e, { headers: auth({ "X-Tell-Title": encodeURIComponent(prefix + "😀") }) });
    assert.equal(res.status, 201);
    assert.equal(e.CLIPS_BUCKET.store.get(`${ID}/video`).customMetadata.title, prefix);
  });
});

test("revocation during upload discards the late write", async () => {
  const e = env({ UPLOAD_TOKEN: TOKEN });
  const bucket = e.CLIPS_BUCKET;
  const write = bucket.put;
  bucket.put = async (key, body, options) => {
    if (key === `${ID}/video`) {
      const res = await put(`/upload/${ID}`, e, { method: "DELETE", headers: auth() });
      assert.equal(res.status, 200);
    }
    return write(key, body, options);
  };
  assert.equal((await put(`/upload/${ID}`, e, { headers: auth() })).status, 410);
  assert.deepEqual([...bucket.store.keys()], [`revoked/${ID}`]);
});
