#!/usr/bin/env python3
"""Loopback-Empfänger für die Windows-E2E (zero-admin-e2e.ps1): prüft Tell-Webhooks ohne Mocks.

Bindet 127.0.0.1 auf einem freien Port, schreibt den Port atomar in --portfile und legt jede ankommende Anfrage samt
unabhängig geprüfter Signatur in --out ab (JSON-Liste). X-Tell-Signature-256 wird hier mit hmac/hashlib neu berechnet:
HMAC-SHA256 über "<X-Tell-Timestamp>.<roher Body>" mit dem Secret aus --secret-file (Format: contract/events-v1.md).
Beendet sich selbst nach --max-seconds. Antwortet immer 200.
"""
import argparse
import hashlib
import hmac
import http.server
import json
import os
import pathlib
import threading
import time


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--secret-file", required=True)
    ap.add_argument("--portfile", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--max-seconds", type=int, default=300)
    args = ap.parse_args()

    secret = pathlib.Path(args.secret_file).read_bytes().strip()
    out = pathlib.Path(args.out)
    lock = threading.Lock()
    received = []

    def write_atomic(path, text):
        tmp = str(path) + ".tmp"
        pathlib.Path(tmp).write_text(text, encoding="utf-8")
        os.replace(tmp, path)

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_POST(self):
            body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
            h = dict(self.headers.items())
            ts = int(h.get("X-Tell-Timestamp", "0") or 0)
            expected = "sha256=" + hmac.new(secret, f"{ts}.".encode() + body, hashlib.sha256).hexdigest()
            got = h.get("X-Tell-Signature-256", "")
            try:
                envelope = json.loads(body)
            except ValueError:
                envelope = {}
            rec = {
                "path": self.path,
                "event": h.get("X-Tell-Event", ""),
                "delivery": h.get("X-Tell-Delivery", ""),
                "signature": "VALID" if hmac.compare_digest(expected, got) else "INVALID",
                "fresh": abs(time.time() - ts) <= 300,
                "schema": envelope.get("schema", ""),
                "user_agent": h.get("User-Agent", ""),
                "received_at": time.time(),
            }
            with lock:
                received.append(rec)
                write_atomic(out, json.dumps(received, indent=2))
            self.send_response(200)
            self.send_header("Content-Length", "0")
            self.end_headers()

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    write_atomic(out, "[]")
    write_atomic(args.portfile, str(server.server_address[1]))
    threading.Timer(args.max_seconds, server.shutdown).start()
    server.serve_forever()


if __name__ == "__main__":
    main()
