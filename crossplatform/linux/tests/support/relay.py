#!/usr/bin/env python3
"""Tell-Relay auf 127.0.0.1 mit echtem TLS (Protokoll wie `tell-relay-worker`, unter `/upload/` wie `clip-worker`), nur für Tests.

    relay.py <Ordner>

Legt im Ordner `cert.pem` (Zertifikat und Testwurzel in einem), `port`, `log` (eine JSON-Zeile je Anfrage) und `bin/curl` an.
Dieses `curl` schreibt seine Argumente nach `argv` und ruft das echte mit der Testwurzel auf. Es lenkt jede Verbindung hierher,
auch die zum echten Relay: Kein Test verlässt den Rechner.

Steuerung über die Datei `mode`: fehlt sie, antwortet das Relay normal. `redirect` leitet um, `stall` antwortet nie, `refuse`
sagt 401, `slow` wartet 700 ms, `hold` wartet, bis der Test den Modus ändert.
"""
import http.server, json, os, shutil, ssl, subprocess, sys, threading, time, urllib.parse

DIR = os.path.abspath(sys.argv[1])
at = lambda name: os.path.join(DIR, name)
lock = threading.Lock()
vaults, tokens, seq = {}, {}, [0]


def mode():
    try:
        with open(at("mode")) as f:
            return f.read().strip()
    except FileNotFoundError:
        return ""


class Relay(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def reply(self, code, body=b"", headers=()):
        self.send_response(code)
        for k, v in headers:
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def handle_any(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        bearer = self.headers.get("Authorization") or ""
        with lock, open(at("log"), "a") as f:
            f.write(json.dumps({"method": self.command, "path": self.path, "bearer": bearer, "size": len(body), "title": self.headers.get("X-Tell-Title")}) + "\n")
        how = mode()
        if how == "redirect":
            return self.reply(302, headers=[("Location", "https://localhost/umgeleitet")])
        if how == "stall":
            time.sleep(60)
        if how == "slow":
            time.sleep(0.7)
        while mode() == "hold":
            time.sleep(0.01)
        url = urllib.parse.urlsplit(self.path)
        parts = url.path.strip("/").split("/")
        if parts[0] == "upload" and how != "refuse":  # Video-Server (`clip-worker`)
            link = f"https://localhost/c/{parts[1]}"
            return self.reply(200 if self.command == "DELETE" else 201, json.dumps({"ok": True, "url": link}).encode())
        with lock:
            # Das erste Token eines Tresors gilt, wie beim echten Relay
            if how == "refuse" or len(parts) < 4 or not bearer.startswith("Bearer ") or tokens.setdefault(parts[2], bearer) != bearer:
                return self.reply(401)
            self.vault(self.command, parts, urllib.parse.parse_qs(url.query), body)

    def vault(self, method, parts, query, body):
        blobs = vaults.setdefault(parts[2], [])
        name = parts[4] if len(parts) > 4 else None
        send = lambda v: self.reply(200, json.dumps(v).encode())
        if parts[3] == "usage":
            return send({"bytes": sum(len(b[2]) for b in blobs), "count": len(blobs), "quota": 1 << 30, "seq": str(seq[0])})
        if method == "PUT" and name:
            if any(b[1] == name for b in blobs):
                return self.reply(200)
            seq[0] += 1
            blobs.append((seq[0], name, body))
            return self.reply(201)
        if method == "GET" and name:
            found = [b[2] for b in blobs if b[1] == name]
            return self.reply(200, found[0]) if found else self.reply(404)
        if method == "GET":
            after = int(query.get("after", ["0"])[0] or 0)
            rest = [b for b in blobs if b[0] > after]
            items = rest[:500]
            return send({"items": [{"name": n, "size": len(d), "seq": str(s)} for s, n, d in items],
                         "next": str(items[-1][0] if items else after), "more": len(rest) > len(items)})
        if method == "DELETE":
            names = json.loads(body)["names"]
            vaults[parts[2]] = [b for b in blobs if b[1] not in names]
            return send({"deleted": len(names)})
        self.reply(404)

    do_GET = do_PUT = do_DELETE = handle_any


def main():
    os.makedirs(at("bin"), exist_ok=True)
    subprocess.run(["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-days", "2",
                    "-subj", "/CN=Tell Testrelay", "-addext", "subjectAltName=DNS:localhost,DNS:sync.usetell.app",
                    "-keyout", at("key.pem"), "-out", at("cert.pem")], check=True, stderr=subprocess.DEVNULL)
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(at("cert.pem"), at("key.pem"))

    class Server(http.server.ThreadingHTTPServer):
        daemon_threads = True

        def finish_request(self, request, client):  # Handshake im eigenen Thread, ein Abbruch stört niemanden
            try:
                super().finish_request(tls.wrap_socket(request, server_side=True), client)
            except OSError:
                pass

    server = Server(("127.0.0.1", 0), Relay)
    port = server.server_address[1]
    with open(at("bin/curl"), "w") as f:
        f.write(f"""#!/bin/sh
printf '%s\\n' "$@" >> '{DIR}/argv'
export CURL_CA_BUNDLE="${{TEST_CA-{DIR}/cert.pem}}"
exec '{shutil.which("curl")}' "$@" --connect-to '::127.0.0.1:{port}'
""")
    os.chmod(at("bin/curl"), 0o755)
    with open(at("port.tmp"), "w") as f:
        f.write(str(port))
    os.rename(at("port.tmp"), at("port"))
    server.serve_forever()


main()
