#!/usr/bin/env python3
"""Loopback-Empfänger für den Webhook-E2E-Lauf (scripts/webhook-e2e.sh).

Prüft jede Anfrage unabhängig von Tell: HMAC-SHA256 über "<timestamp>.<body>" (Header X-Tell-Signature-256) gegen alle
Secrets der Secret-Datei, Replay-Fenster, Pflicht-Header, Schema, und dass im Body kein lokaler Pfad steht. Schreibt je
Anfrage eine JSON-Zeile ins Log. Nur 127.0.0.1.
"""
import base64, hashlib, hmac, json, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

secret_file, log_file, port_file = sys.argv[1], sys.argv[2], sys.argv[3]


def secrets():
    try:
        return [base64.b64decode(v) for v in json.load(open(secret_file)).values()]
    except (OSError, ValueError):
        return []


seen = {}


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        h = self.headers
        ts, sig = h.get("X-Tell-Timestamp", ""), h.get("X-Tell-Signature-256", "")
        valid = False
        if sig.startswith("sha256=") and ts.isdigit():
            for key in secrets():
                mac = hmac.new(key, ts.encode() + b"." + body, hashlib.sha256).hexdigest()
                valid = valid or hmac.compare_digest("sha256=" + mac, sig)
        try:
            env = json.loads(body)
        except ValueError:
            env = {}
        rec = {
            "path": self.path, "method": "POST", "hmac": "VALID" if valid else "INVALID",
            "fresh": ts.isdigit() and abs(time.time() - int(ts)) <= 300,
            "event_header": h.get("X-Tell-Event"), "delivery": h.get("X-Tell-Delivery"), "timestamp": ts,
            "content_type": h.get("Content-Type"), "user_agent": h.get("User-Agent"),
            "schema": env.get("schema"), "event": env.get("event"), "event_matches_header": env.get("event") == h.get("X-Tell-Event"),
            "payload_mode": env.get("payload_mode"), "resource_id": env.get("resource_id"),
            "data_keys": sorted((env.get("data") or {}).keys()), "has_text": "text" in (env.get("data") or {}),
            "local_path_in_body": b"/Users/" in body or b".tellclip" in body, "bytes": len(body),
        }
        # /flaky: der erste Versuch scheitert mit 500, damit Backoff und Wiederholung sichtbar werden
        seen[self.path] = seen.get(self.path, 0) + 1
        code = 500 if self.path == "/flaky" and seen[self.path] == 1 else 204
        rec["status"] = code
        open(log_file, "a").write(json.dumps(rec, sort_keys=True) + "\n")
        self.send_response(code)
        self.end_headers()

    def log_message(self, *a):
        pass


srv = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
open(port_file, "w").write(str(srv.server_address[1]))
srv.serve_forever()
