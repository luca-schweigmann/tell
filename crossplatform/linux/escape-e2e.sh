#!/usr/bin/env bash
# Isolierter X11-Desktop und eigener PulseAudio-Server ohne Hardwarezugriff.
# Aufruf: escape-e2e.sh /pfad/zur/tell-Binärdatei
set -euo pipefail
if [[ ${2:-} != --inside-xvfb ]]; then
  exec xvfb-run -a "$0" "${1:?tell-Binärdatei angeben}" --inside-xvfb
fi
tell=$(realpath "${1:?tell-Binärdatei angeben}")
work=$(mktemp -d)
export HOME=$work TELL_HOME=$work/tell XDG_RUNTIME_DIR=$work/run XDG_SESSION_TYPE=x11
unset WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE DBUS_SESSION_BUS_ADDRESS
mkdir -m 700 "$XDG_RUNTIME_DIR"
export PULSE_SERVER=unix:$work/pulse.sock
cleanup() {
  if [ -n "${daemon:-}" ]; then kill "$daemon" 2>/dev/null || true; fi
  kill "$pulse" 2>/dev/null || true
  wait || true
  rm -rf "$work"
}
pulseaudio ${PULSE_MODULE_PATH:+--dl-search-path="$PULSE_MODULE_PATH"} -n --daemonize=no --exit-idle-time=-1 \
  -L "module-native-protocol-unix socket=$work/pulse.sock auth-anonymous=1" \
  -L "module-null-source source_name=tell_e2e rate=16000 channels=1" >"$work/audio.log" 2>&1 &
pulse=$!
trap cleanup EXIT
for _ in {1..100}; do [ -S "$work/pulse.sock" ] && break; sleep .05; done
pactl get-default-source || { cat "$work/audio.log"; exit 1; }
"$tell" config set trigger.primary F9
"$tell" daemon >"$work/daemon.log" 2>&1 &
daemon=$!
python3 - <<'PY' || { cat "$work/daemon.log"; exit 1; }
import json, os, pathlib, socket, subprocess, time, wave

def status():
    with socket.socket(socket.AF_UNIX) as s:
        s.connect(os.environ["XDG_RUNTIME_DIR"] + "/tell/tell.sock")
        s.sendall(b'{"cmd":"status"}\n')
        return json.loads(s.makefile().readline())

def wait_for(predicate, timeout=4):
    until = time.monotonic() + timeout
    state = None
    while time.monotonic() < until:
        try:
            state = status()
            if predicate(state):
                return state
        except (FileNotFoundError, ConnectionRefusedError):
            pass
        time.sleep(.04)
    raise AssertionError(state)

def key(action, name):
    subprocess.run(["xdotool", action, name], check=True)

def esc():
    key("keydown", "Escape")
    time.sleep(.08)
    key("keyup", "Escape")
    time.sleep(.08)

wait_for(lambda s: (s.get("hotkey") or {}).get("ok"))
key("keydown", "F9")
wait_for(lambda s: s["seconds"] > .3)
esc()
wait_for(lambda s: s["state"] == "idle")
key("keyup", "F9")
time.sleep(.2)
key("keydown", "F9")
wait_for(lambda s: s["seconds"] >= 30, 35)
key("keydown", "Escape")
wait_for(lambda s: (s["cancel_hint_seconds"] or 0) > 0)
time.sleep(2.7)
key("keyup", "Escape")
time.sleep(.15)
s = status()
assert s["state"] == "recording" and s["cancel_hint_seconds"] is None, s
esc()
wait_for(lambda s: (s["cancel_hint_seconds"] or 0) > 0)
esc()
wait_for(lambda s: s["state"] == "idle" and s["cancel_hint_seconds"] is None)
key("keyup", "F9")
folder = pathlib.Path(os.environ["TELL_HOME"]) / "data/recordings"
files = list(folder.glob("*-aborted.wav"))
assert len(files) == 1 and not list(folder.glob("*.txt")), list(folder.iterdir())
with wave.open(str(files[0])) as f:
    duration = f.getnframes() / f.getframerate()
    assert duration > 30, duration
    print(f"Esc OK: kurzer Abbruch, Halten, Timeout, Bestätigung, {duration:.2f} s WAV")
PY
