#!/usr/bin/env bash
# Echte Oberflächen ohne Hardware: unter Xvfb der X11-Tastengriff (XTEST über xdotool) und langes Tippen in Stücken in ein
# xterm; unter sway headless die Mehrformat-Zwischenablage (Data-Control) und der echte Einfüge-Weg (wl-copy --foreground,
# wtype, Zurücklegen) in ein foot-Terminal. Läuft in einer frischen Linux-Box, nie auf dem Mac:
#   boat-run.sh --repo … -- 'bash crossplatform/linux/live-check.sh'
# Ersetzt keinen Lauf an echter Hardware mit Mikrofon und echten Apps (e2e.sh).
set -euo pipefail
cd "$(dirname "$0")/../tell-core-rs"
sudo=$(command -v sudo || true)
$sudo apt-get update -qq >/dev/null
DEBIAN_FRONTEND=noninteractive $sudo apt-get install -y -qq xvfb xdotool x11-xkb-utils xterm sway wl-clipboard wtype foot fonts-dejavu-core >/dev/null
[ -f "$HOME/.cargo/env" ] && . "$HOME/.cargo/env"

runtime=$(mktemp -d) && chmod 700 "$runtime"
Xvfb :99 -screen 0 1280x800x24 >/dev/null 2>&1 &
xvfb=$!
XDG_RUNTIME_DIR=$runtime WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 WLR_RENDERER=pixman sway -c /dev/null >"$runtime/sway.log" 2>&1 &
sway=$!
trap 'kill $xvfb $sway 2>/dev/null || true' EXIT
for _ in $(seq 50); do ls "$runtime"/wayland-* >/dev/null 2>&1 && break; sleep 0.2; done
wayland=$(basename "$(ls "$runtime"/wayland-[0-9] | head -n 1)")

# Ein übersprungener Test zählt hier als Fehler: genau diese Umgebung soll ihn ausführen.
# In eine Datei, nicht per `$(…)`: Zwischenablage-Anbieter laufen im Hintergrund weiter und hielten die Pipe offen.
live() {
  local log="$runtime/live.log"
  timeout 600 "$@" >"$log" 2>&1 || { tail -n 40 "$log"; exit 1; }
  grep -E '^test |test result|übersprungen' "$log"
  ! grep -q übersprungen "$log" || { echo "FAIL übersprungen"; exit 1; }
}
echo "=== X11 (Xvfb :99)"
live env DISPLAY=:99 cargo test --test x11_live -- --nocapture --test-threads=1
echo "=== Wayland ($wayland, sway headless)"
live env XDG_RUNTIME_DIR="$runtime" WAYLAND_DISPLAY="$wayland" cargo test --test wayland_live -- --nocapture --test-threads=1
echo "LIVE OK"
