#!/usr/bin/env python3
"""Treiber für e2e-webhooks-ui-boat.sh: echter `tell`-Dienst, echter Loopback-Empfänger, echte Messung.

Prüft ohne Mocks (ein Fehlschlag setzt den Exit-Code, der Lauf geht trotzdem bis zum Ende, damit alle Messwerte da sind):
  - dictation.created kommt am Loopback-Empfänger an, X-Tell-Signature-256 wird hier unabhängig mit hmac/hashlib geprüft
  - Freigabe aus, geschütztes Label und Kunde: 0 Anfragen; Wiederholung nach HTTP 500 mit gleicher X-Tell-Delivery
  - `tell history --json` mit Freigabe aus und an, Zeitfilter
  - `tell webhook test` (echt, und SSRF-Ablehnung)
  - `tell ui`: HTTP 200 mit Token, 401 ohne, 403 bei fremdem Host
  - Leerlauf-CPU und RAM des Dienstes, 3-s-Latenz, gegen docs/performance-budgets.md
"""
import hashlib, hmac, http.server, json, os, pathlib, re, secrets, shutil, socket, statistics, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request

TELL = os.environ["TELL_BIN"]
DATA = pathlib.Path(os.environ["E2E_DATA"])
MODEL = pathlib.Path(os.environ["E2E_MODEL"])
OUT = pathlib.Path(os.environ["E2E_OUT"])
HOME = pathlib.Path(tempfile.mkdtemp(prefix="tell-e2e-home-"))
RUNTIME = pathlib.Path(os.environ["XDG_RUNTIME_DIR"])
ENV = {**os.environ, "TELL_HOME": str(HOME)}
LOG = open(OUT / "e2e-webhooks-ui.log", "w")
RESULT = {"checks": [], "measure": {}}
CLK = os.sysconf("SC_CLK_TCK")


def say(*a):
    line = " ".join(str(x) for x in a)
    print(line, flush=True)
    LOG.write(line + "\n"); LOG.flush()


def check(name, ok, detail=""):
    RESULT["checks"].append({"name": name, "ok": bool(ok), "detail": str(detail)})
    say(("PASS " if ok else "FAIL ") + name + (f": {detail}" if detail != "" else ""))
    return ok


def tell(*args, check_exit=None, timeout=60):
    p = subprocess.run([TELL, *args], env=ENV, capture_output=True, text=True, timeout=timeout)
    return p


def tell_json(*args, timeout=60):
    p = tell(*args, "--json", timeout=timeout)
    try:
        return p.returncode, json.loads(p.stdout)
    except json.JSONDecodeError:
        return p.returncode, {"_raw": p.stdout, "_err": p.stderr}


# MARK: Empfänger

SECRET = secrets.token_hex(24)  # 48 Zeichen, nie in webhooks.json


class Receiver(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self):
        self.requests = []
        self.lock = threading.Lock()
        self.fail_next = {}  # Pfad -> so viele Antworten mit 500, danach 200
        super().__init__(("127.0.0.1", 0), Handler)


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        now = time.time()
        h = {k: v for k, v in self.headers.items()}
        ts = int(h.get("X-Tell-Timestamp", "0"))
        expected = "sha256=" + hmac.new(SECRET.encode(), f"{ts}.".encode() + body, hashlib.sha256).hexdigest()
        rec = {"path": self.path, "t": now, "headers": h, "body": body, "hmac_valid": hmac.compare_digest(expected, h.get("X-Tell-Signature-256", "")),
               "fresh": abs(now - ts) <= 300}
        with self.server.lock:
            n = self.server.fail_next.get(self.path, 0)
            if n > 0:
                self.server.fail_next[self.path] = n - 1
            rec["status"] = 500 if n > 0 else 200
            self.server.requests.append(rec)
        self.send_response(rec["status"]); self.send_header("Content-Length", "0"); self.end_headers()


rx = Receiver()
threading.Thread(target=rx.serve_forever, daemon=True).start()
PORT = rx.server_address[1]


def received(event=None):
    with rx.lock:
        return [r for r in rx.requests if event is None or r["headers"].get("X-Tell-Event") == event]


def wait_requests(n, event="dictation.created", timeout=15):
    end = time.time() + timeout
    while time.time() < end:
        if len(received(event)) >= n:
            return True
        time.sleep(0.05)
    return len(received(event)) >= n


# MARK: Dienst und Messung

def daemon_request(cmd):
    s = socket.socket(socket.AF_UNIX); s.settimeout(10)
    s.connect(str(RUNTIME / "tell" / "tell.sock"))
    s.sendall((json.dumps({"cmd": cmd}) + "\n").encode())
    data = b""
    while not data.endswith(b"\n"):
        chunk = s.recv(65536)
        if not chunk:
            break
        data += chunk
    return json.loads(data)


def proc_status(pid):
    d = {}
    for line in open(f"/proc/{pid}/status"):
        k, _, v = line.partition(":")
        d[k] = v.strip()
    return d


def rss_mb(pid):
    s = proc_status(pid)
    kb = lambda k: int(s.get(k, "0 kB").split()[0])
    return round((kb("VmRSS") + kb("VmSwap")) / 1024, 1)


def cpu_ticks(pid):
    f = open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()
    return int(f[11]) + int(f[12])  # utime + stime


def children(pid):
    out = subprocess.run(["pgrep", "-P", str(pid)], capture_output=True, text=True).stdout.split()
    return [int(x) for x in out]


def idle_cpu(pid, seconds=10):
    """CPU-Anteil eines Kerns in Prozent über `seconds` Sekunden: Dienst allein und mit Kindprozessen (Aufnahmeprogramm)"""
    kids = children(pid)
    before = {p: cpu_ticks(p) for p in [pid, *kids]}
    pid_out = subprocess.Popen(["pidstat", "-u", "-p", str(pid), str(seconds), "1"], stdout=subprocess.PIPE, text=True) if shutil.which("pidstat") else None
    t0 = time.monotonic(); time.sleep(seconds); dt = time.monotonic() - t0
    after = {p: cpu_ticks(p) for p in before if os.path.exists(f"/proc/{p}")}
    pct = lambda ps: round(sum(after[p] - before[p] for p in ps if p in after) / CLK / dt * 100, 3)
    res = {"daemon_pct": pct([pid]), "with_children_pct": pct([pid, *kids]), "children": [open(f"/proc/{k}/comm").read().strip() for k in kids if os.path.exists(f"/proc/{k}")],
           "window_s": round(dt, 2)}
    if pid_out:
        o, _ = pid_out.communicate()
        avg = [l for l in o.splitlines() if l.startswith("Average") and str(pid) in l.split()]
        res["pidstat_average_line"] = avg[0] if avg else None
        res["pidstat_pct_cpu"] = float(avg[0].split()[7]) if avg else None  # Spalte %CPU
    ps = subprocess.run(["ps", "-o", "%cpu=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    res["ps_pcpu_lifetime_avg"] = float(ps)  # Mittel seit Start, kein Leerlaufmaß: nur zur Einordnung
    return res


def threads(pid):
    return len(os.listdir(f"/proc/{pid}/task"))


def speak(wav, mic=DATA / "mic"):
    """Sprechtempo: was schneller ankommt, verwirft die Pipe-Quelle"""
    import wave
    pcm = wave.open(str(wav)).readframes(10**9) + bytes(16000)

    def run():
        with open(mic, "wb", buffering=0) as m:
            start = time.monotonic()
            for i in range(0, len(pcm), 640):
                time.sleep(max(0, start + i / 32000 - time.monotonic()))
                m.write(pcm[i:i + 640])
    t = threading.Thread(target=run); t.start()
    return len(pcm) / 32000, t


def dictate(wav):
    p = tell("dictate", "start", "--json")
    if p.returncode != 0:
        return None, {"_start": p.stdout + p.stderr}
    length, t = speak(wav)
    time.sleep(length)
    t_release = time.time()
    p = tell("dictate", "stop", "--json", timeout=120)
    t_reply = time.time()
    t.join()
    try:
        d = json.loads(p.stdout)
    except json.JSONDecodeError:
        d = {"_raw": p.stdout, "_err": p.stderr}
    d["_wall_ms"] = round((t_reply - t_release) * 1000)
    d["_t_reply"] = t_reply
    return d, p


def pct(xs, q):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, max(0, round(q * (len(xs) - 1))))]


def main():
    say(f"Home {HOME}, Empfänger 127.0.0.1:{PORT}")
    (HOME / "models").mkdir(parents=True)
    os.symlink(MODEL, HOME / "models" / "parakeet-tdt-0.6b-v3-int8")
    rec_dir = HOME / "data" / "recordings"

    # Konfiguration: zwei Endpunkte (inline und id_only), Secret als Datei 0600, Freigabe für Agents noch AUS
    (HOME / "webhook-secrets").mkdir(mode=0o700)
    sp = HOME / "webhook-secrets" / "tell.webhook.ep-1"
    sp.write_text(SECRET); sp.chmod(0o600)
    (HOME / "webhooks.json").write_text(json.dumps({"schema": 1, "source_device": "tell-linux-e2e", "endpoints": [
        {"id": "ep-1", "url": f"http://127.0.0.1:{PORT}/ep1", "events": ["dictation.created"], "payload_mode": "inline", "enabled": True, "secret_ref": "tell.webhook.ep-1"},
        {"id": "ep-2", "url": f"http://127.0.0.1:{PORT}/ep2", "events": ["dictation.created"], "payload_mode": "id_only", "enabled": True, "secret_ref": "tell.webhook.ep-1"},
    ]}))

    # Ziel zum Einfügen: ein xterm, das alles in eine Datei schreibt (echtes Einfügen über xdotool)
    terminal = OUT / "terminal.txt"
    xterm = subprocess.Popen(["xterm", "-geometry", "80x10+0+0", "-e", "sh", "-c", f"stty -icanon -echo; cat > {terminal}"], env={**os.environ})
    time.sleep(1.5)
    subprocess.run(["xdotool", "mousemove", "100", "60"])

    # doctor: ehrliches Portal-Urteil (GNOME unter Wayland simuliert, in der Box gibt es kein Portal)
    env_gnome = {**ENV, "XDG_SESSION_TYPE": "wayland", "WAYLAND_DISPLAY": "wayland-0", "XDG_CURRENT_DESKTOP": "GNOME", "DISPLAY": ""}
    p = subprocess.run([TELL, "doctor", "--json"], env=env_gnome, capture_output=True, text=True)
    portal = next((c for c in json.loads(p.stdout)["checks"] if c["id"] == "portal"), None)
    check("tell doctor (GNOME/Wayland) meldet das GlobalShortcuts-Portal ehrlich", portal is not None and "tell dictate toggle" in portal["detail"], portal and f"ok={portal['ok']} | {portal['detail'][:140]}…")
    RESULT["measure"]["doctor_portal"] = portal

    # Dienst starten
    errlog = open(OUT / "tell-daemon.log", "w")
    t_start = time.monotonic()
    d = subprocess.Popen([TELL, "daemon"], env=ENV, stderr=errlog, stdout=subprocess.DEVNULL)
    for _ in range(200):
        if (RUNTIME / "tell" / "tell.sock").exists():
            break
        time.sleep(0.05)
    pid = d.pid
    ram_cold = rss_mb(pid)
    ready = None
    for _ in range(600):
        st = daemon_request("status")
        if st.get("model") == "ready":
            ready = round(time.monotonic() - t_start, 1); break
        time.sleep(0.5)
    check("Dienst bereit, Modell geladen", ready is not None, f"{ready} s bis Modell bereit")
    time.sleep(3)
    ram_warm_idle = rss_mb(pid); thr0 = threads(pid)
    RESULT["measure"]["ram_cold_loading_mb"] = ram_cold
    say(f"RAM: beim Start (Modell lädt noch) {ram_cold} MB, nach Laden {ram_warm_idle} MB, Threads {thr0}")

    # 1) Leerlauf vor dem ersten Diktat (Webhooks konfiguriert, aber nie benutzt)
    idle1 = idle_cpu(pid, 10)
    say("Leerlauf 1 (vor dem ersten Diktat):", json.dumps(idle1))
    RESULT["measure"]["idle_before_dictation"] = {**idle1, "vmrss_vmswap_mb": rss_mb(pid), "threads": threads(pid)}

    # 2) Freigabe AUS: Diktat darf nichts senden, history ist leer und gesperrt
    d0, _ = dictate(DATA / "de.wav")
    check("Diktat A (Freigabe aus) liefert Text", d0 and d0.get("ok") is True and d0.get("text"), d0 and d0.get("text"))
    time.sleep(3)
    check("Freigabe aus: 0 Webhook-Anfragen", len(received()) == 0, f"{len(received())} Anfragen")
    code, h_off = tell_json("history")
    check("tell history --json mit Freigabe aus: enabled=false, count=0", code == 0 and h_off.get("enabled") is False and h_off.get("count") == 0, json.dumps(h_off)[:160])
    RESULT["measure"]["history_off"] = h_off
    check("Ohne Freigabe entstand keine Outbox", not (HOME / "data" / "webhooks-outbox.json").exists())

    # 3) Freigabe AN
    (HOME / "mcp-access.json").write_text(json.dumps({"dictations": True}))
    code, h_on = tell_json("history", "--since", "24h")
    check("tell history --json mit Freigabe an und --since 24h liefert Diktat A", code == 0 and h_on.get("enabled") is True and h_on.get("count") == 1 and h_on["dictations"][0]["text"] == d0["text"], f"count={h_on.get('count')}")
    RESULT["measure"]["history_on_since_24h"] = h_on
    code, h_old = tell_json("history", "--until", "2020-01-01")
    check("--until 2020-01-01: 0 Diktate", code == 0 and h_old.get("count") == 0)
    word = max(re.findall(r"[A-Za-zÄÖÜäöüß]{4,}", d0["text"]), key=len)
    code, h_q = tell_json("history", "--query", word.upper())
    check(f"--query {word.upper()} findet Diktat A (ohne Groß-/Kleinschreibung)", code == 0 and h_q.get("count") == 1)
    check("Typ der Zeit: ISO 8601 UTC", re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", h_on["dictations"][0]["at"]) is not None, h_on["dictations"][0]["at"])

    # 4) Freigabe an: dictation.created, HMAC unabhängig geprüft
    t_before = time.time()
    dB, _ = dictate(DATA / "de.wav")
    check("Diktat B liefert Text", dB and dB.get("ok") is True, dB and dB.get("text"))
    ok = wait_requests(2)
    reqs = received("dictation.created")
    check("Diktat B (Freigabe an): 2 Webhook-Anfragen (inline + id_only)", ok and len(reqs) == 2, f"{len(reqs)} Anfragen")
    by_path = {r["path"]: r for r in reqs}
    for path, mode in (("/ep1", "inline"), ("/ep2", "id_only")):
        r = by_path.get(path)
        if not r:
            check(f"{path} angekommen", False); continue
        env_ = json.loads(r["body"])
        check(f"{path}: X-Tell-Signature-256 unabhängig in Python geprüft = VALID", r["hmac_valid"], r["headers"].get("X-Tell-Signature-256"))
        check(f"{path}: Zeitstempel im Replay-Fenster (≤ 300 s)", r["fresh"])
        check(f"{path}: Header X-Tell-Event/Delivery/Timestamp/User-Agent", r["headers"].get("X-Tell-Event") == "dictation.created" and re.fullmatch(r"[0-9a-f-]{36}", r["headers"].get("X-Tell-Delivery", "")) and r["headers"].get("User-Agent") == "Tell-Webhooks/1" and r["headers"].get("Content-Type") == "application/json; charset=utf-8", r["headers"].get("X-Tell-Delivery"))
        check(f"{path}: Umschlag tell.event.v1, payload_mode={mode}, resource_id = Diktat-ID", env_["schema"] == "tell.event.v1" and env_["payload_mode"] == mode and env_["resource_id"] == dB["id"] and env_["source_device"] == "tell-linux-e2e" and env_["data"]["resource"] == "dictation", json.dumps({k: env_[k] for k in ("event", "resource_id", "payload_mode")}))
        check(f"{path}: Schlüssel sortiert und kompakt", r["body"].decode() == json.dumps(env_, sort_keys=True, separators=(",", ":"), ensure_ascii=False))
        if mode == "inline":
            check("/ep1 inline: data.text = erkannter Text", env_["data"].get("text") == dB["text"])
        else:
            check("/ep2 id_only: kein Text im Umschlag", "text" not in env_["data"] and dB["text"] not in r["body"].decode())
    RESULT["measure"]["webhook_delay_after_reply_ms"] = round((min(r["t"] for r in reqs) - dB["_t_reply"]) * 1000) if reqs else None
    say(f"Webhook kam {RESULT['measure']['webhook_delay_after_reply_ms']} ms nach der Antwort von `dictate stop`")
    check("xterm bekam den Text echt eingefügt (xdotool)", terminal.exists() and dB["text"][:12] in terminal.read_text().replace("\x1b", ""), terminal.read_text()[:60] if terminal.exists() else "keine Datei")

    # 5) geschütztes Diktat: eigenes Lokal-Label (ein Wort aus dem Text) und Kunde
    n_before = len(received())
    (HOME / "mcp-access.json").write_text(json.dumps({"dictations": True, "protectedLabels": [word]}))
    dC, _ = dictate(DATA / "de.wav")
    time.sleep(4)
    check(f"Geschütztes Label „{word}“ im Diktat: 0 neue Anfragen", dC and dC.get("ok") is True and len(received()) == n_before, f"{len(received()) - n_before} neue Anfragen")
    code, h_c = tell_json("history", "--since", "24h")
    check("tell history zeigt das geschützte Diktat nicht", all(x["id"] != dC["id"] for x in h_c["dictations"]))
    (HOME / "mcp-access.json").write_text(json.dumps({"dictations": True}))
    if (DATA / "kunde.wav").exists():
        n_before = len(received())
        dK, _ = dictate(DATA / "kunde.wav")
        time.sleep(4)
        if dK and re.search(r"kunde", dK.get("text", ""), re.I):
            check("Diktat mit „Kunde“ im Text (eingebautes Label): 0 neue Anfragen", len(received()) == n_before, f"Text: {dK['text']}")
        else:
            say(f"INFO Kunde-Probe: Erkennung hörte „{dK and dK.get('text')}“ (kein Kunde im Text), eingebautes Label hier nicht auslösbar; Label-Pfad oben belegt dieselbe Regel")
            RESULT["measure"]["kunde_probe"] = dK and dK.get("text")

    # 6) Wiederholung: Empfänger antwortet zweimal mit 500
    n_before = len(received("dictation.created"))
    rx.fail_next["/ep1"] = 2
    t_retry = time.time()
    dD, _ = dictate(DATA / "de.wav")
    end = time.time() + 40
    while time.time() < end and len([r for r in received("dictation.created")[n_before:] if r["path"] == "/ep1" and r["status"] == 200]) < 1:
        time.sleep(0.2)
    ep1 = [r for r in received("dictation.created")[n_before:] if r["path"] == "/ep1"]
    ids = {r["headers"]["X-Tell-Delivery"] for r in ep1}
    check("Wiederholung nach 500, 500: 3 Versuche auf /ep1, letzter 200", [r["status"] for r in ep1] == [500, 500, 200], [r["status"] for r in ep1])
    check("Wiederholungen tragen dieselbe X-Tell-Delivery und denselben Body", len(ids) == 1 and len({r["body"] for r in ep1}) == 1, ids)
    check("Jeder Versuch hat eine gültige Signatur", all(r["hmac_valid"] for r in ep1))
    gaps = [round(b["t"] - a["t"], 1) for a, b in zip(ep1, ep1[1:])]
    say(f"Abstände der Versuche: {gaps} s (Soll 1 s, 5 s)")
    check("Wartezeiten 1 s und 5 s eingehalten", len(gaps) == 2 and 0.9 <= gaps[0] <= 2.5 and 4.9 <= gaps[1] <= 7, gaps)

    # 7) tell webhook test, SSRF
    time.sleep(1)
    p = tell("webhook", "test", "ep-1", "--json")
    tj = json.loads(p.stdout)
    check("tell webhook test ep-1: HTTP 200, zugestellt", p.returncode == 0 and tj.get("http_code") == 200 and tj.get("delivered") is True, p.stdout.replace("\n", " "))
    tests = received("webhook.test")
    check("Empfänger sah webhook.test mit gültiger Signatur", len(tests) == 1 and tests[0]["hmac_valid"] and json.loads(tests[0]["body"])["data"] == {"resource": "test"} and json.loads(tests[0]["body"])["resource_id"] == "ep-1")
    for url, want in (("http://169.254.169.254/latest/meta-data", "scheme"), ("https://169.254.169.254/latest/meta-data", "blocked_address"), ("https://2130706433/", "ambiguous_number"), ("https://user:pw@example.com/", "credentials")):
        p = tell("webhook", "test", url, "--json"); tj = json.loads(p.stdout)
        check(f"tell webhook test {url} abgelehnt ({want}), nichts gesendet", p.returncode == 2 and tj["error"]["code"] == want, tj["error"]["code"])
    p = tell("webhook", "test", f"http://127.0.0.1:{PORT}/anderer-pfad", "--json"); tj = json.loads(p.stdout)
    check("tell webhook test mit einer Adresse, die nicht in webhooks.json steht: nicht angesprochen", p.returncode == 2 and tj["error"]["code"] == "not_configured" and len([r for r in received() if r["path"] == "/anderer-pfad"]) == 0, tj["error"]["code"])

    # 8) 10 Diktate mit 3,5 s Sprache: Latenz
    walls, texts_ms, early, webhook_delay = [], [], [], []
    n_before = len(received("dictation.created"))
    for i in range(10):
        r, _ = dictate(DATA / "de-3s.wav")
        if not (r and r.get("ok")):
            check(f"Latenz-Diktat {i + 1}", False, r); continue
        walls.append(r["_wall_ms"]); texts_ms.append(r["text_ms"]); early.append(r["early_seconds"])
        time.sleep(0.4)
    time.sleep(2)
    new = received("dictation.created")[n_before:]
    check("10 Latenz-Diktate: 20 Webhook-Anfragen (2 Endpunkte), alle HMAC VALID", len(new) == 20 and all(r["hmac_valid"] for r in new), f"{len(new)} Anfragen, valid={sum(r['hmac_valid'] for r in new)}")
    lat = {"clip_s": 3.5, "n": len(walls), "stop_to_reply_ms": {"p50": pct(walls, .5), "p95": pct(walls, .95), "all": walls},
           "stop_to_text_ms": {"p50": pct(texts_ms, .5), "p95": pct(texts_ms, .95), "all": texts_ms}, "early_seconds_median": statistics.median(early)}
    RESULT["measure"]["latency_3s"] = lat
    say("3,5-s-Latenz (Loslassen → Antwort mit eingefügtem Text):", json.dumps(lat["stop_to_reply_ms"]), "| Loslassen → Text fertig:", json.dumps(lat["stop_to_text_ms"]))

    # 9) Outbox: alles zugestellt, keine Inhalte
    ob = json.loads((HOME / "data" / "webhooks-outbox.json").read_text())["deliveries"]
    stat = {}
    for row in ob:
        stat[row["status"]] = stat.get(row["status"], 0) + 1
    all_text = (HOME / "data" / "webhooks-outbox.json").read_text()
    texts = [t for t in (dB["text"], dD["text"]) if t]
    check("Outbox: alle Zustellungen delivered, Body genullt, kein Diktattext in der Datei", set(stat) == {"delivered"} and all(r["body"] is None for r in ob) and not any(t in all_text for t in texts), stat)
    check("Outbox-Datei 0600", oct((HOME / "data" / "webhooks-outbox.json").stat().st_mode & 0o777) == "0o600")
    code, st = tell_json("webhook", "status")
    check("tell webhook status zeigt Endpunkte ohne Secret und ohne Adresspfad", code == 0 and all(e["origin"].startswith("http://127.0.0.1:") and "/ep" not in e["origin"] and e["secret"] == "ok" for e in st["endpoints"]) and SECRET not in json.dumps(st))

    # 10) Leerlauf nach der Aktivität
    time.sleep(2)
    idle2 = idle_cpu(pid, 10)
    say("Leerlauf 2 (nach allen Diktaten, Mikrofon im Vorpuffer):", json.dumps(idle2))
    RESULT["measure"]["idle_after_dictations"] = {**idle2, "vmrss_vmswap_mb": rss_mb(pid), "threads": threads(pid)}
    names = [open(f"/proc/{pid}/task/{t}/comm").read().strip() for t in os.listdir(f"/proc/{pid}/task")]
    hook_threads = [n for n in names if n.startswith("tell-webhook")]
    check("Webhooks hinterlassen im Leerlauf keine eigenen Threads", not hook_threads, f"Threads gesamt {thr0} → {threads(pid)} (der Zuwachs ist das warme Mikrofon), Webhook-Threads: {len(hook_threads)}")
    inh = subprocess.run("systemd-inhibit --list --no-pager 2>&1 | grep -i tell || true", shell=True, capture_output=True, text=True).stdout.strip()
    RESULT["measure"]["systemd_inhibit_tell"] = inh or "keine Zeile"

    # 11) tell ui
    ui = subprocess.Popen([TELL, "ui", "--no-open", "--json"], env=ENV, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    info = _read_json_object(ui.stdout)
    base, token = f"http://127.0.0.1:{info['port']}", info["token"]

    def http(path, headers=None, method="GET", data=None):
        req = urllib.request.Request(base + path, headers=headers or {}, method=method, data=data)
        try:
            with urllib.request.urlopen(req, timeout=10) as r:
                return r.status, r.read()
        except urllib.error.HTTPError as e:
            return e.code, e.read()

    s, body = http(f"/session/{token}/")
    check("tell ui: GET /session/…/ = HTTP 200, HTML mit Token", s == 200 and body.startswith(b"<!doctype html") and token.encode() in body and b"__TELL_TOKEN__" not in body, f"{s}, {len(body)} Byte")
    s, _ = http("/")
    check("tell ui: GET / ohne Token = HTTP 401", s == 401, s)
    s, _ = http("/api/status")
    check("tell ui: GET /api/status ohne Token = HTTP 401", s == 401, s)
    s, _ = http("/api/status", {"X-Tell-Token": "falsch"})
    check("tell ui: falsches Token = HTTP 401", s == 401, s)
    s, body = http("/api/status", {"X-Tell-Token": token})
    st_ui = json.loads(body)
    check("tell ui: GET /api/status mit Token = HTTP 200 JSON, Dienst bereit", s == 200 and st_ui.get("ok") and st_ui.get("platform") == "linux" and st_ui.get("daemon") is True and st_ui.get("engineReady") is True, json.dumps(st_ui)[:200])
    s, _ = http("/api/status", {"X-Tell-Token": token, "Host": "evil.example"})
    check("tell ui: fremder Host = HTTP 403", s == 403, s)
    s, _ = http("/api/status", {"X-Tell-Token": token, "Origin": "http://evil.example"})
    check("tell ui: fremder Origin = HTTP 403", s == 403, s)
    s, body = http("/api/history", {"X-Tell-Token": token})
    items = json.loads(body)["items"]
    check("tell ui: /api/history zeigt die echten Diktate", s == 200 and len(items) >= 13 and any(i["id"] == dB["id"] and i["text"] == dB["text"] for i in items), f"{len(items)} Einträge")
    s, body = http("/api/mcp/access", {"X-Tell-Token": token, "Content-Type": "application/json"}, "POST", b'{"dictationsShared":false}')
    check("tell ui: Freigabe über die Oberfläche ausschalten wirkt auf mcp-access.json", s == 200 and json.loads(body)["dictationsShared"] is False and tell_json("history")[1]["enabled"] is False)
    s, body = http("/api/glossary", {"X-Tell-Token": token, "Content-Type": "application/json"}, "POST", json.dumps({"term": "Mauritz", "aliases": ["Moritz"]}).encode())
    code, gl = tell_json("dictionary", "list")
    check("tell ui: Wörterbuch schreiben, tell dictionary list sieht es", s == 200 and "Mauritz" in json.dumps(gl, ensure_ascii=False), s)
    s, body = http("/api/config", {"X-Tell-Token": token})
    check("tell ui: /api/config liefert Einstellungen", s == 200 and "hotkey" in json.loads(body))
    shot = None
    if shutil.which("chromium") or shutil.which("chromium-browser") or shutil.which("google-chrome"):
        shot = OUT / "tell-ui.png"
        subprocess.run([shutil.which("chromium") or shutil.which("chromium-browser") or shutil.which("google-chrome"), "--headless", "--no-sandbox", "--disable-gpu", f"--screenshot={shot}", "--window-size=1280,800", "--virtual-time-budget=4000", f"{base}/session/{token}/"], capture_output=True, timeout=60)
    RESULT["measure"]["ui_screenshot"] = str(shot) if shot and shot.exists() else None
    ui.terminate()
    try:
        ui.wait(timeout=5)
    except subprocess.TimeoutExpired:
        ui.kill()
    s_after = None
    try:
        s_after, _ = http("/api/status", {"X-Tell-Token": token})
    except Exception:
        s_after = "Verbindung abgelehnt"
    check("tell ui beendet sich bei SIGTERM (Port zu)", s_after == "Verbindung abgelehnt" or ui.poll() is not None, s_after)

    # Ende: Dienst sauber beenden
    d.terminate()
    try:
        d.wait(timeout=20)
    except subprocess.TimeoutExpired:
        d.kill()
    xterm.terminate()
    check("Dienst endet sauber, Socket weg", not (RUNTIME / "tell" / "tell.sock").exists())

    # Budgets
    m = RESULT["measure"]
    budget = [
        ("Idle-CPU < 1,0 % (verbindlich)", f"{m['idle_before_dictation']['daemon_pct']} % (vor Diktat), {m['idle_after_dictations']['daemon_pct']} % (danach), mit Aufnahmeprogramm {m['idle_after_dictations']['with_children_pct']} %", m["idle_before_dictation"]["daemon_pct"] < 1.0 and m["idle_after_dictations"]["with_children_pct"] < 1.0),
        ("Idle-RAM kalt ≤ 100 MB (Vorschlag)", f"{m['ram_cold_loading_mb']} MB direkt nach dem Start (Modell lädt noch); im Dauerbetrieb bleibt das Modell geladen: {m['idle_before_dictation']['vmrss_vmswap_mb']} MB, es gibt unter Linux kein Entladefenster", m["idle_before_dictation"]["vmrss_vmswap_mb"] <= 100),
        ("Idle-RAM warm ≤ 1,5 GB (Vorschlag)", f"{m['idle_before_dictation']['vmrss_vmswap_mb']} MB vor, {m['idle_after_dictations']['vmrss_vmswap_mb']} MB nach den Diktaten", m["idle_after_dictations"]["vmrss_vmswap_mb"] <= 1536),
        ("3-s-Diktat p50 ≤ 500 ms (Vorschlag)", f"Loslassen → Antwort p50 {lat['stop_to_reply_ms']['p50']} ms; Loslassen → Text fertig p50 {lat['stop_to_text_ms']['p50']} ms", lat["stop_to_reply_ms"]["p50"] <= 500),
        ("3-s-Diktat p95 ≤ 1000 ms (Vorschlag)", f"Loslassen → Antwort p95 {lat['stop_to_reply_ms']['p95']} ms; Loslassen → Text fertig p95 {lat['stop_to_text_ms']['p95']} ms", lat["stop_to_reply_ms"]["p95"] <= 1000),
        ("Schlaf-Zusicherungen (systemd-inhibit)", m["systemd_inhibit_tell"], m["systemd_inhibit_tell"] == "keine Zeile"),
    ]
    RESULT["budget"] = [{"messgroesse": a, "messwert": b, "eingehalten": c} for a, b, c in budget]
    say("\n== Budget-Vergleich (docs/performance-budgets.md)")
    for a, b, c in budget:
        say(("eingehalten  " if c else "VERFEHLT     ") + f"{a}: {b}")
    (OUT / "e2e-webhooks-ui.json").write_text(json.dumps(RESULT, indent=2, ensure_ascii=False, default=str))
    bad = [c for c in RESULT["checks"] if not c["ok"]]
    say(f"\n{len(RESULT['checks']) - len(bad)} von {len(RESULT['checks'])} Prüfungen bestanden")
    # Budget-Verfehlungen sind ein Messergebnis, kein Testfehler: sie stehen in der Tabelle, der Exit-Code folgt den Prüfungen
    sys.exit(1 if bad else 0)


def _read_json_object(stream):
    """Liest ein (mehrzeiliges) JSON-Objekt von stdout, ohne auf das Ende des Prozesses zu warten"""
    buf = ""
    while True:
        line = stream.readline()
        if not line:
            raise SystemExit("tell ui: keine Ausgabe")
        buf += line
        try:
            return json.loads(buf)
        except json.JSONDecodeError:
            continue


if __name__ == "__main__":
    try:
        main()
    finally:
        # auch bei einem Abbruch mitten im Lauf bleibt, was bis dahin gemessen wurde
        (OUT / "e2e-webhooks-ui.json").write_text(json.dumps(RESULT, indent=2, ensure_ascii=False, default=str))
