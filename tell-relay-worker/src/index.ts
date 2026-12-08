import { TOKEN_HASH_HEADER, TOKEN_RE, BLOB_NAME_RE, VAULT_ID_RE, errors, parseRoute, sha256Hex } from "./common";
import type { Env } from "./env";

export { VaultDO } from "./vault-do";

function bearerToken(request: Request): string | null {
  const header = request.headers.get("authorization");
  if (!header) return null;
  const match = /^Bearer ([^\s]+)$/i.exec(header.trim());
  const token = match?.[1];
  return token && TOKEN_RE.test(token) ? token : null;
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);

    if (url.pathname === "/v1/health") {
      if (request.method !== "GET" && request.method !== "HEAD") return errors.methodNotAllowed(["GET", "HEAD"]);
      return new Response("ok", { headers: { "content-type": "text/plain", "cache-control": "no-store" } });
    }

    const route = parseRoute(url.pathname);
    if (!route) return errors.notFound();
    if (!route.methods.includes(request.method)) return errors.methodNotAllowed(route.methods);

    const token = bearerToken(request);
    if (!token) return errors.unauthorized();

    if (!VAULT_ID_RE.test(route.vaultId)) return errors.badRequest();
    if (route.kind === "blob" && !BLOB_NAME_RE.test(route.name ?? "")) return errors.badRequest();

    const forwarded = new Request(request);
    forwarded.headers.delete("authorization");
    forwarded.headers.set(TOKEN_HASH_HEADER, await sha256Hex(new TextEncoder().encode(token)));

    const stub = env.VAULT.get(env.VAULT.idFromName(route.vaultId));
    return stub.fetch(forwarded);
  },
} satisfies ExportedHandler<Env>;
