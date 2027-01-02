#!/bin/bash
# Echter Webhook-E2E-Beleg am gebauten Tell.app (kein Install, keine Tasten, keine Fenster, kein Schlüsselbund-Dialog).
# Nutzung: app/scripts/webhook-e2e.sh [Tell.app]   (Standard: app/dist/dev/Tell.app, vorher: app/build-app.sh --dev)
# Ein Python-Empfänger auf 127.0.0.1 nimmt die echten POSTs des Tell-Binarys an und prüft HMAC, Header und Schema selbst.
set -euo pipefail
cd "$(dirname "$0")/.."
APP="${1:-$PWD/dist/dev/Tell.app}"
BIN="$APP/Contents/MacOS/Tell"
if [[ $APP == --binary ]]; then BIN=${2:?Debug-Binary fehlt}; fi
[ -x "$BIN" ] || { echo "Tell-Binary fehlt: $BIN (erst app/build-app.sh --dev)" >&2; exit 2; }
strings -a "$BIN" | grep -F -- --webhook-e2e-probe >/dev/null || { echo "Dev-Build erforderlich" >&2; exit 2; }
W="$(mktemp -d "${TMPDIR:-/tmp}/tell-webhook-e2e.XXXXXX")"
python3 -I scripts/webhook_e2e_receiver.py "$W/secrets.json" "$W/requests.jsonl" "$W/port" &
SRV=$!
trap 'kill "$SRV" 2>/dev/null || true; wait "$SRV" 2>/dev/null || true' EXIT
for _ in $(seq 50); do [ -s "$W/port" ] && break; sleep 0.1; done
PORT="$(cat "$W/port")"
echo "== Empfänger 127.0.0.1:$PORT, Tell-Home $W/home"
SUPERWISPR_HOME="$W/home" TELL_WEBHOOK_SECRET_FILE="$W/secrets.json" "$BIN" --webhook-e2e-probe "http://127.0.0.1:$PORT" | tee "$W/probe.log"
echo "== Ohne Endpunkt (frisches Tell-Home, Diktat und Clip emittiert): keine webhooks.json, keine webhooks-outbox.db"
SUPERWISPR_HOME="$W/idle-home" TELL_WEBHOOK_SECRET_FILE="$W/idle-secrets.json" "$BIN" --webhook-e2e-probe "http://127.0.0.1:$PORT" --idle-only
( cd "$W/idle-home" && find . -type f | sort )
if [ -e "$W/idle-home/data/webhooks-outbox.db" ] || [ -e "$W/idle-home/webhooks.json" ]; then echo "FEHLER: Datei ohne Endpunkt angelegt" >&2; exit 1; fi
echo "idle: keine webhooks-outbox.db, keine webhooks.json"
echo "== Secret nie im Klartext in webhooks.json:"
if grep -qE '[0-9a-f]{32}' "$W/home/webhooks.json"; then echo "FEHLER: Secret in webhooks.json" >&2; exit 1; fi
cat "$W/home/webhooks.json"
echo "== Empfänger-Log (unabhängige Prüfung in Python)"
python3 -I - "$W/requests.jsonl" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1])]
for r in rows:
    print(f"POST {r['path']:9} event={r['event_header']:18} hmac={r['hmac']} fresh={r['fresh']} mode={r['payload_mode']:7} "
          f"data={r['data_keys']} delivery={(r['delivery'] or '')[:8]}… ts={r['timestamp']}")
retries = [r["status"] for r in rows if r["path"] == "/flaky"]
print("Wiederholung /flaky: Status je Versuch", retries, "(erwartet [500, 204])")
ok = (all(r["hmac"] == "VALID" and r["fresh"] and r["event_matches_header"] and r["schema"] == "tell.event.v1"
          and not r["local_path_in_body"] and r["delivery"] and r["timestamp"] and r["method"] == "POST" for r in rows))
by = {}
for r in rows:
    by[r["event_header"]] = by.get(r["event_header"], 0) + 1
print("Anfragen gesamt:", len(rows), by)
# erwartet: 2 Tests; Diktat 6 (idonly + inline, danach idonly + inline + /flaky mit 2 Versuchen); Clip 2; Meeting 1 (nur das erlaubte Profil)
expected = {"webhook.test": 2, "dictation.created": 6, "clip.created": 2, "meeting.completed": 1}
print("POINT/Kunde/Tresor/Etikett: 0 Requests (Zähler exakt wie erwartet, kein Clip/Meeting/Diktat mehr):", by == expected)
ok = ok and by == expected
print("alle HMAC VALID, Header/Schema ok, kein lokaler Pfad im Body:", ok)
idonly_text = any(r["has_text"] for r in rows if r["path"] == "/idonly")
inline_text = any(r["has_text"] for r in rows if r["path"] == "/inline")
print("Nur IDs: kein Text im Body:", not idonly_text, "| Mit Text: Text im Body:", inline_text)
sys.exit(0 if ok and retries == [500, 204] and not idonly_text and inline_text else 1)
PY
echo "== Dateien im Tell-Home"
( cd "$W/home" && find . -type f | sort )
echo "Ergebnis-Ordner: $W"
