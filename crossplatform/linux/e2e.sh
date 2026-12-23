#!/usr/bin/env bash
# Beweislauf auf echtem Linux: schwache Hardware (2 Kerne, 2 GB), installieren, per Taste diktieren, in Terminal und
# GTK-Feld einfügen, Updates gut und böse, kaputte signierte Version mit Rückkehr, Absturz mitten im Diktat.
# Läuft in einem eigenen unsichtbaren Hyprland (mit GPU-Renderknoten) oder, wo es kein Hyprland gibt, in sway headless
# ohne GPU, jeweils mit virtuellem Mikrofon, und räumt die Nutzer-Units danach wieder weg.
#   TELL_MODEL_DIR=<Parakeet-INT8-Ordner> TELL_LONG_WAV=<über 60 s Sprache, 16 kHz mono> crossplatform/linux/e2e.sh
#   TELL_E2E_DESKTOP=hyprland|sway erzwingt die Oberfläche. Auf einer Boat-Box: crossplatform/linux/e2e-boat.sh
# Bilder und Protokolle liegen danach in e2e-out/.
set -euo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd)
out=$repo/crossplatform/linux/e2e-out work=$repo/crossplatform/linux/.e2e
rm -rf "$out" "$work"; mkdir -p "$out" "$work/home"
export XDG_RUNTIME_DIR=/run/user/$(id -u) DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$(id -u)/bus
export CARGO_TARGET_DIR=$work/target
step() { printf '\n== %s\n' "$*"; }
json() { python3 -I -c 'import json,sys; d=json.load(sys.stdin); print(*[d.get(k) for k in sys.argv[1:]])' "$@"; }
fail() { echo "FEHLER: $*" >&2; exit 1; }
systemctl --user cat tell.service >/dev/null 2>&1 && fail "auf diesem Konto läuft schon ein Tell"
desktop=${TELL_E2E_DESKTOP:-$(command -v Hyprland >/dev/null && echo hyprland || echo sway)}
echo "Oberfläche: $desktop"

cleanup() {
  set +e
  journalctl --user -u tell -u tell-pill -u tell-mem --since "$since" --no-pager -o cat > "$out/journal.log" 2>&1
  systemctl --user stop tell-mem 2>/dev/null
  systemctl --user disable --now tell.service tell-pill.service 2>/dev/null
  rm -f "$XDG_RUNTIME_DIR"/systemd/user/tell{,-pill}.service
  systemctl --user daemon-reload
  systemctl --user unset-environment WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE XDG_CURRENT_DESKTOP SWAYSOCK
  [ -z "${mic:-}" ] || pactl unload-module "$mic"
  systemctl --user reset-failed tell-mem 2>/dev/null
  [ -z "${desk:-}" ] || pkill -KILL -P "$desk"
  kill -KILL $(jobs -p) 2>/dev/null
  rm -rf "$XDG_RUNTIME_DIR/hypr"
  [ -z "${swaysock:-}" ] || rm -f "$swaysock"
}
since=$(date '+%F %T')
trap cleanup EXIT

v1=$(sed -n 's/^version = "\(.*\)"$/\1/p' "$repo/crossplatform/tell-core-rs/Cargo.toml" | head -n 1)
# Folgeversionen immer über der gebauten, sonst lehnt der Updater sie als Rückschritt ab
next() { echo "${v1%.*}.$((${v1##*.} + $1))"; }
v2=$(next 1) broken=$(next 2) v3=$(next 3)
step "Pakete bauen ($v1 und $v2, Testschlüssel)"
openssl genpkey -algorithm ed25519 -out "$work/key.pem" 2>/dev/null
export TELL_UPDATE_PUBLIC_KEY=$(openssl pkey -in "$work/key.pem" -pubout -outform DER | tail -c 32 | base64)
(cd "$repo" && TELL_SIGN_KEY=$work/key.pem crossplatform/linux/package.sh --dry-run) > "$out/package.log" 2>&1 || { tail -30 "$out/package.log"; exit 1; }
tail -8 "$out/package.log"
cp -R "$repo/crossplatform/linux/dist" "$work/v1"
mkdir -p "$work/next/app"
cp "$repo/app/sparkle-public-key.txt" "$work/next/app/"
(cd "$repo" && git archive HEAD crossplatform contract) | tar -x -C "$work/next"
sed -i '/^name = "tell-core"/{n;s/"[0-9.]*"/"'"$v2"'"/}' "$work"/next/crossplatform/{tell-core-rs/Cargo.toml,linux/Cargo.lock}
TELL_SIGN_KEY=$work/key.pem "$work/next/crossplatform/linux/package.sh" --dry-run >> "$out/package.log" 2>&1 || { tail -30 "$out/package.log"; exit 1; }
server=$work/next/crossplatform/linux/dist

step "Virtuelles Mikrofon"
mkfifo "$work/mic"
mic=$(pactl load-module module-pipe-source source_name=tell_e2e file="$work/mic" format=s16le rate=16000 channels=1)
pactl set-default-source tell_e2e
curl -sSfL -o "$work/de.wav" https://huggingface.co/csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8/resolve/ed5d745623472f97cfc2e6c2916ee248798fc5a8/test_wavs/de.wav
length() { python3 -I -c 'import sys, wave; w = wave.open(sys.argv[1]); print(w.getnframes() / 16000 + 1)' "$1"; }
# im Sprechtempo: was schneller ankommt, verwirft die Pipe-Quelle
speak() {
  python3 -I - "$1" "$work/mic" <<'PY' &
import sys, time, wave
pcm = wave.open(sys.argv[1]).readframes(10**9) + bytes(16000)
with open(sys.argv[2], "wb", buffering=0) as mic:
    start = time.monotonic()
    for i in range(0, len(pcm), 640):
        time.sleep(max(0, start + i / 32000 - time.monotonic()))
        mic.write(pcm[i:i + 640])
PY
}
clip=$(length "$work/de.wav")
wait_for() { for _ in $(seq 100); do eval "$1" && return 0; sleep .2; done; fail "wartet vergeblich: $1"; }
pid() { systemctl --user show -p MainPID --value "$1"; }
memory() { grep -E 'VmHWM|VmRSS' "/proc/$(pid "$1")/status" | tr -s '\t ' ' ' | paste -sd' '; }

export HOME=$work/home
tell=$HOME/.local/bin/tell
mkdir -p "$HOME/.local/share/tell/models"
cp -R "$TELL_MODEL_DIR" "$HOME/.local/share/tell/models/parakeet-tdt-0.6b-v3-int8"
mkdir "$HOME/unpack"
tar -xzf "$work/v1/tell-linux-x86_64.tar.gz" -C "$HOME/unpack"

step "Schwache Hardware: 2 Kerne (taskset -c 0,1), 2 GB Deckel ohne Swap, kurzes und langes Diktat"
two="taskset -c 0,1"
systemd-run --user --quiet --unit=tell-mem -p MemoryMax=2G -p MemorySwapMax=0 -p StandardError="file:$out/tell-mem.log" \
  -E TELL_HOME="$HOME/.local/share/tell" $two "$HOME/unpack/tell-$v1/bin/tell" daemon
export TELL_HOME=$HOME/.local/share/tell
early=$HOME/unpack/tell-$v1/bin/tell
wait_for '[ -S $XDG_RUNTIME_DIR/tell/tell.sock ]'
grep -q 'Erkennung mit 2 Threads' "$out/tell-mem.log" || fail "Dienst wählt nicht 2 Threads: $(grep Threads "$out/tell-mem.log")"
echo "Dienst: $(grep -o 'Erkennung mit [0-9]* Threads' "$out/tell-mem.log"), CPU-Liste $(taskset -cp "$(pid tell-mem)" | cut -d: -f2)"
[ "$($two "$early" status --json | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["model"]["threads"])')" = 2 ] || fail "auto_threads(0) ist nicht 2"
echo "tell status unter 2 Kernen: auto_threads(0) = 2"
sleep 4; echo "Leerlauf: $(memory tell-mem)"
dictate() { # <Name> <WAV>: diktiert und zeigt Länge, vorab erkannte Sekunden, Wartezeit nach dem Loslassen, Text
  "$early" dictate start --json > "$out/$1-start.json" || fail "Diktat startet nicht: $(cat "$out/$1-start.json"; tail -5 "$out/tell-mem.log")"
  speak "$2"
  sleep "$(length "$2")"
  "$early" dictate stop --json > "$out/$1.json" || true
  json ok seconds early_seconds text_ms text < "$out/$1.json"
}
for i in 1 2 3; do dictate "kurz-$i" "$work/de.wav"; done
dictate lang "$TELL_LONG_WAV"
python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["ok"] and d["seconds"] > 60 and d["early_seconds"] > 20, d' "$out/lang.json" \
  || fail "langes Diktat: $(cat "$out/lang.json")"
echo "Danach: $(memory tell-mem), Spitze im cgroup: $(systemctl --user show -p MemoryPeak --value tell-mem), Status: $(systemctl --user is-active tell-mem)"
last=$(ls "$TELL_HOME"/data/recordings/*.done.wav | tail -1)
$two "$early" transcribe "$last" --json > "$out/lang-am-stueck.json"
[ "$(json text < "$out/lang-am-stueck.json")" = "$(cat "${last%.done.wav}.raw.txt")" ] && echo "Mitlaufend erkannt = am Stück erkannt ($(json seconds elapsed_ms < "$out/lang-am-stueck.json") ms am Stück)" || fail "Text unterscheidet sich vom Durchgang am Stück"
grep -E 'vorab erkannt' "$out/tell-mem.log" | tail -n 4
systemctl --user stop tell-mem
[ ! -e "$XDG_RUNTIME_DIR/tell/tell.sock" ] || fail "Socket bleibt nach dem Beenden liegen"
unset TELL_HOME

step "Installieren mit install.sh"
XDG_CONFIG_HOME=$XDG_RUNTIME_DIR "$HOME/unpack/tell-$v1/install.sh" 2>&1 | tail -6

if [ "$desktop" = hyprland ]; then
  step "Unsichtbares Hyprland mit hyprland.lua"
  root=$work/root; mkdir -p "$root"
  mirror=https://geo.mirror.pkgbuild.com/extra/os/x86_64
  for p in $(curl -s $mirror/ | grep -oE '"(cage|wlroots[0-9.]*|libliftoff|seatd|xcb-util-errors|xcb-util-renderutil)-[0-9][^"]*zst"' | tr -d '"'); do
    curl -sSf "$mirror/$p" | tar -x --zstd -C "$root" 2>/dev/null
  done
  # Hyprland verlangt vom umgebenden Compositor xdg_wm_base 6, cage bietet 5 an
  printf '#define _GNU_SOURCE\n#include <dlfcn.h>\n#include <stdint.h>\nvoid *wlr_xdg_shell_create(void *d, uint32_t v) { void *(*f)(void *, uint32_t) = dlsym(RTLD_NEXT, "wlr_xdg_shell_create"); return f(d, 6); }\n' > "$work/shim.c"
  gcc -shared -fPIC -o "$work/shim.so" "$work/shim.c"
  echo "hl.config({misc={disable_hyprland_logo=true}, input={resolve_binds_by_sym=true}}) dofile('$HOME/.local/share/tell/current/share/hyprland.lua')" > "$work/hypr.lua"
  WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 WLR_RENDER_DRM_DEVICE=/dev/dri/renderD128 LD_LIBRARY_PATH=$root/usr/lib LD_PRELOAD=$work/shim.so \
    "$root/usr/bin/cage" -- env -u LD_LIBRARY_PATH -u LD_PRELOAD Hyprland -c "$work/hypr.lua" > "$out/hyprland.log" 2>&1 &
  desk=$!
  wait_for 'systemctl --user show-environment | grep -q ^HYPRLAND_INSTANCE_SIGNATURE'
  export $(systemctl --user show-environment | grep -E '^(HYPRLAND_INSTANCE_SIGNATURE|WAYLAND_DISPLAY)=')
  hyprctl output create headless T1; sleep 1
  hyprctl keyword monitor T1,1280x720,0x0,1 >/dev/null || true
  [ -z "$(hyprctl configerrors | tr -d '[:space:]')" ] || fail "$(hyprctl configerrors)"
  wait_for '[ "$("$tell" status --json | python3 -I -c "import json,sys; print(json.load(sys.stdin)[\"listener\"][\"alive\"])")" = True ]'
  sleep 4
  key=Control_R
  focused() { hyprctl activewindow -j | json class; }
else
  step "Unsichtbares sway (headless, ohne GPU) mit Tastenbindung wie hyprland.lua"
  key=F9
  trigger="$HOME/.local/bin/tell trigger fire primary"
  cat > "$work/sway.conf" <<EOF
bindsym --no-repeat $key exec $trigger press
bindsym --release $key exec $trigger release
exec systemctl --user import-environment WAYLAND_DISPLAY SWAYSOCK XDG_CURRENT_DESKTOP; exec systemctl --user restart tell.service
EOF
  XDG_CURRENT_DESKTOP=sway WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 WLR_RENDERER=pixman sway -c "$work/sway.conf" > "$out/sway.log" 2>&1 &
  desk=$!
  wait_for 'systemctl --user show-environment | grep -q ^SWAYSOCK'
  export $(systemctl --user show-environment | grep -E '^(SWAYSOCK|WAYLAND_DISPLAY)=')
  swaysock=$SWAYSOCK
  wait_for '[ "$("$tell" status --json | python3 -I -c "import json,sys; print(json.load(sys.stdin)[\"listener\"][\"alive\"])")" = True ]'
  sleep 4
  focused() { swaymsg -t get_tree -r | python3 -I -c 'import json,sys
def walk(n):
    if n.get("focused"): return n.get("app_id") or (n.get("window_properties") or {}).get("class")
    for c in n.get("nodes", []) + n.get("floating_nodes", []):
        r = walk(c)
        if r: return r
print(walk(json.load(sys.stdin)))'; }
  # Tell erkennt Terminals nur unter Hyprland; unter sway gilt die Einstellung paste-chord (hier je Ziel gesetzt)
  chord() { "$tell" config set paste-chord "$1" --json >/dev/null; systemctl --user restart tell.service; wait_for '[ -S $XDG_RUNTIME_DIR/tell/tell.sock ]'; sleep 3; }
fi
p=$(pid tell); grep NoNewPrivs "/proc/$p/status"; awk '$5=="/"{print "Wurzel im Dienst:", $6}' "/proc/$p/mountinfo" | tail -1
stat -c '%A %n' "$XDG_RUNTIME_DIR/tell/tell.sock" "$XDG_RUNTIME_DIR/tell"

step "Taste halten, sprechen, loslassen"
wtype -P Shift_L -p Shift_L -s 900000 & # wie eine fest angeschlossene Tastatur
sleep 1; [ "$desktop" = hyprland ] && hyprctl dismissnotify >/dev/null
printf 'alter Inhalt' | wl-copy
hold() { speak "$work/de.wav"; wtype -P "$key" -s "$(python3 -I -c "print(int($clip*1000))")" -p "$key"; }
[ "$desktop" = hyprland ] || chord ctrl-shift-v
foot sh -c "stty -icanon -echo; cat > $out/terminal.txt" & sleep 2
focused
( sleep 2.5; grim "$out/pille.png" ) & hold
wait_for '[ -s $out/terminal.txt ]'; echo "Terminal: $(tr -d '\033' < "$out/terminal.txt")"
sleep 1; echo "Zwischenablage danach: $(wl-paste -n)"
cat > "$work/field.py" <<'PY'
import gi, sys
gi.require_version("Gtk", "4.0")
from gi.repository import Gtk
def up(app):
    e = Gtk.Entry(); w = Gtk.ApplicationWindow(application=app, child=e, title="Feld"); w.present(); e.grab_focus()
    e.connect("changed", lambda e: open(sys.argv[1], "w").write(e.get_text()))
a = Gtk.Application(application_id="test.feld"); a.connect("activate", up); a.run()
PY
[ "$desktop" = hyprland ] || chord ctrl-v
GSK_RENDERER=cairo GTK_A11Y=none GIO_USE_VFS=local python3 -I "$work/field.py" "$out/field.txt" 2>/dev/null & sleep 3
focused
hold
wait_for '[ -s $out/field.txt ]'; [ "$(cat "$out/field.txt")" = "$(tr -d '\033' < "$out/terminal.txt" | sed 's/\[20[01]~//g')" ] || fail "Terminal und Feld bekamen verschiedenen Text"; echo "GTK-Feld: $(cat "$out/field.txt")"

step "Update bei laufender Aufnahme"
export TELL_UPDATE_URL=file://$server
exe() { readlink "/proc/$(pid tell)/exe" | grep -o 'versions/[0-9.]*'; }
refuse() { if "$tell" update --json > "$work/answer"; then fail "angenommen: $1"; fi; echo "$1: $(json error < "$work/answer") | aktiv: $(readlink "$HOME/.local/share/tell/current")"; }
cp -R "$server" "$work/good"
sed -i "s/\"$v2\"/\"99.0.0\"/" "$server/manifest.json"; refuse "Manifest verändert"; cp "$work/good/manifest.json" "$server/"
printf x >> "$server/tell-linux-x86_64.tar.gz"; refuse "Archiv verändert"; cp "$work/good/tell-linux-x86_64.tar.gz" "$server/"
rm "$server/manifest.json.sig"; refuse "Signatur fehlt"; cp "$work/good/manifest.json.sig" "$server/"
echo "Gegenprobe, laufende Datei überschreiben: $(cp "$work/good/tell-$v2/bin/tell" "$HOME/.local/share/tell/versions/$v1/bin/tell" 2>&1 | grep -o 'Text file busy' || true)"
"$tell" dictate start >/dev/null; speak "$work/de.wav"
"$tell" update
echo "Dienst läuft weiter auf $(exe), neue Aufrufe: $("$tell" --version)"
[ "$(exe)" = versions/$v1 ] || fail "Neustart mitten im Diktat"
sleep "$clip"; "$tell" dictate stop --json | json ok text || true
wait_for '[ "$(exe)" = versions/$v2 ] && [ -S $XDG_RUNTIME_DIR/tell/tell.sock ]'; echo "Nach dem Diktat von selbst: $(exe)"

ln -sfn versions/$v1 "$HOME/.local/share/tell/current"; systemctl --user restart tell; sleep 1
echo "Im Leerlauf, vorher $(exe):"; "$tell" update; sleep 1
[ "$(exe)" = versions/$v2 ] || fail "Dienst startet nach dem Update nicht neu"; echo "danach $(exe)"

step "Echt signierte, aber kaputte Version: Startprüfung vor dem Umschalten, Tell bleibt auf $v2"
# Archiv aus $v2, nur bin/tell ist ein Vorschaltskript: es meldet <Version> und besteht die Startprüfung (ok) oder nicht
fake() {
  local v=$1 d=$work/fake-$1 sha
  rm -rf "$d"; mkdir -p "$d"; cp -R "$work/good/tell-$v2" "$d/tell-$v"
  mv "$d/tell-$v/bin/tell" "$d/tell-$v/bin/tell.real"
  cat > "$d/tell-$v/bin/tell" <<EOF
#!/bin/sh
here=\$(dirname "\$(readlink -f "\$0")")
case "\$1" in
  --version) echo "tell $v" ;;
  selfcheck) [ "$2" = ok ] || { echo "libsherpa-onnx-c-api.so: cannot open shared object file" >&2; exit 127; }
             "\$here/tell.real" selfcheck --json | sed 's/"version": *"[0-9.]*"/"version": "$v"/' ;;
  *) exec "\$here/tell.real" "\$@" ;;
esac
EOF
  chmod +x "$d/tell-$v/bin/tell"
  tar -czf "$d/tell-linux-x86_64.tar.gz" -C "$d" "tell-$v"
  sha=$(sha256sum "$d/tell-linux-x86_64.tar.gz" | cut -d' ' -f1)
  printf '{"format":"tell-linux-update","platform":"linux-x86_64","version":"%s","archive":"tell-linux-x86_64.tar.gz","sha256":"%s"}' "$v" "$sha" > "$d/manifest.json"
  openssl pkeyutl -sign -inkey "$work/key.pem" -rawin -in "$d/manifest.json" | base64 -w0 > "$d/manifest.json.sig"
}
versions() { ls "$HOME/.local/share/tell/versions" | grep -E '^[0-9.]+$' | paste -sd' '; }
fake "$broken" kaputt
export TELL_UPDATE_URL=file://$work/fake-$broken
if "$tell" update --json > "$work/answer"; then fail "kaputte Version angenommen"; fi
echo "Antwort: $(python3 -I -c 'import json,sys; e=json.load(sys.stdin)["error"]; print(e["code"], "|", e["message"])' < "$work/answer")"
[ "$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["error"]["code"])' < "$work/answer")" = rolled_back ] || fail "kein rolled_back"
[ "$(readlink "$HOME/.local/share/tell/current")" = versions/$v2 ] || fail "current zeigt auf $(readlink "$HOME/.local/share/tell/current")"
[ ! -e "$HOME/.local/share/tell/versions/$broken" ] || fail "die kaputte Version bleibt liegen"
[ "$(exe)" = versions/$v2 ] && [ -S "$XDG_RUNTIME_DIR/tell/tell.sock" ] || fail "Dienst nicht mehr auf $v2"
echo "aktiv: $(readlink "$HOME/.local/share/tell/current"), Dienst: $(exe), Versionen: $(versions)"

step "Gute Version danach: umschalten, Dienst neu, nur neue und vorige Version bleiben"
fake "$v3" ok
export TELL_UPDATE_URL=file://$work/fake-$v3
"$tell" update --json | json ok version updated
wait_for '[ "$(exe)" = versions/$v3 ] && [ -S $XDG_RUNTIME_DIR/tell/tell.sock ]'
[ "$(versions)" = "$v2 $v3" ] || fail "Versionen nach dem Aufräumen: $(versions)"
echo "Dienst: $(exe), Versionen: $(versions)"
unset TELL_UPDATE_URL

step "Absturz mitten im Diktat (SIGKILL): systemd startet neu, die Aufnahme wird gerettet und nachgeholt"
recs=$HOME/.local/share/tell/data/recordings
"$tell" dictate start --json >/dev/null; speak "$work/de.wav"; sleep 3
part=$(ls "$recs"/*.wav.part | tail -n 1); id=$(basename "$part" .wav.part)
before=$(pid tell); kill -KILL "$before"
echo "getötet: PID $before mitten in $id ($(stat -c %s "$part") Byte auf der Platte)"
wait_for '[ "$(pid tell)" != "$before" ] && [ "$(pid tell)" != 0 ] && [ -S $XDG_RUNTIME_DIR/tell/tell.sock ]'
echo "neu gestartet: PID $(pid tell), Neustarts: $(systemctl --user show -p NRestarts --value tell)"
"$tell" recover --transcribe --json > "$out/recover-transcribe.json" || fail "recover --transcribe: $(cat "$out/recover-transcribe.json")"
echo "recover --transcribe: $(json count transcribed < "$out/recover-transcribe.json") (der Dienst holt beim Start auch selbst nach)"
wait_for '[ -s "$recs/$id.txt" ]'
echo "gerettet: $id, Text: $(cat "$recs/$id.txt")"
[ "$("$tell" recover --json | json count)" = 0 ] || fail "nach dem Nachholen bleibt etwas offen"

step "Aufräumen und Reste"
systemctl --user restart tell; systemctl --user stop tell # mitten im Laden des Modells
systemctl --user is-failed --quiet tell && fail "Dienst stürzt beim Beenden ab"
ls -A "$XDG_RUNTIME_DIR/tell" 2>/dev/null || echo "keine Sockets mehr da"
echo "E2E OK"
