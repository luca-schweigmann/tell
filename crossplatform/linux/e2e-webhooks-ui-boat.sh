#!/usr/bin/env bash
# Echter Linux-Lauf für Webhooks, `tell ui` und die Performance-Budgets auf einer frischen Boat-Box (Ubuntu 24.04, ohne GPU):
# baut das echte Release-Binary mit sherpa, startet den echten Dienst mit dem echten Parakeet-Modell und einem virtuellen
# Mikrofon unter Xvfb (X11-Einfügen über xdotool in ein xterm) und prüft dann gegen einen echten Loopback-Empfänger
# (HMAC unabhängig in Python), `tell history`, `tell ui` und die Budgets aus docs/performance-budgets.md.
# Davor das Gate: Kern-, Linux- und Windows-Tests und `cargo check` für x86_64-pc-windows-gnu.
#   bash crossplatform/linux/e2e-webhooks-ui-boat.sh
# Ergebnis: $BOAT_OUT/e2e-webhooks-ui.json und e2e-webhooks-ui.log (Standard: crossplatform/linux/e2e-out).
set -euo pipefail
cd "$(dirname "$0")/../.."
repo=$(pwd)
out=${BOAT_OUT:-$repo/crossplatform/linux/e2e-out}; mkdir -p "$out"
export DEBIAN_FRONTEND=noninteractive
export XDG_RUNTIME_DIR=/run/user/$(id -u) DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$(id -u)/bus
step() { printf '\n== %s\n' "$*"; }
fail() { echo "FEHLER: $*" >&2; exit 1; }
sudo=$(command -v sudo || true)

step "Pakete"
$sudo apt-get update -qq >/dev/null
$sudo -E apt-get install -y -qq xvfb xdotool xterm x11-utils x11-xkb-utils ffmpeg openssl curl bzip2 sysstat desktop-file-utils espeak-ng \
  pipewire-pulse pipewire-bin pipewire-alsa wireplumber alsa-utils pulseaudio-utils libnotify-bin mingw-w64 fonts-dejavu-core >/dev/null
command -v cargo >/dev/null || { curl -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal >/dev/null; }
[ -f "$HOME/.cargo/env" ] && . "$HOME/.cargo/env"
rustup target add x86_64-pc-windows-gnu >/dev/null
rustc --version; uname -srm; echo "Kerne: $(nproc), RAM: $(awk '/MemTotal/ {printf "%.1f GB", $2/1048576}' /proc/meminfo), CPU: $(lscpu | sed -n 's/^Model name: *//p')"

# Die Live-Tests (x11_live, wayland_live) brauchen echte Server und laufen in live-check.sh, hier ohne DISPLAY (übersprungen)
step "Gate: tell-core-rs cargo test"
(cd crossplatform/tell-core-rs && env -u DISPLAY -u WAYLAND_DISPLAY cargo test 2>&1 | tee "$out/test-core.log" | grep -E '^(test result|error|failures:)|FAILED|panicked') || true
! grep -qE 'FAILED|^error' "$out/test-core.log" || fail "tell-core-rs: Tests rot (siehe test-core.log)"
step "Gate: tell-linux cargo test"
(cd crossplatform/linux && env -u DISPLAY -u WAYLAND_DISPLAY cargo test --locked 2>&1 | tee "$out/test-linux.log" | grep -E '^(test result|error|failures:)|FAILED|panicked') || true
! grep -qE 'FAILED|^error' "$out/test-linux.log" || fail "tell-linux: Tests rot (siehe test-linux.log)"
step "Gate: tell-win cargo test"
(cd crossplatform/windows && env -u DISPLAY -u WAYLAND_DISPLAY cargo test 2>&1 | tee "$out/test-win.log" | grep -E '^(test result|error|failures:)|FAILED|panicked') || true
! grep -qE 'FAILED|^error' "$out/test-win.log" || fail "tell-win: Tests rot (siehe test-win.log)"
step "Gate: cargo check --all-targets --target x86_64-pc-windows-gnu (Kern und Windows)"
(cd crossplatform/tell-core-rs && cargo check --all-targets --target x86_64-pc-windows-gnu 2>&1 | tee "$out/check-core-win.log" | tail -n 3)
(cd crossplatform/windows && cargo check --all-targets --target x86_64-pc-windows-gnu 2>&1 | tee "$out/check-win.log" | tail -n 3)
! grep -qE '^error' "$out/check-core-win.log" "$out/check-win.log" || fail "windows-gnu: cargo check rot"
step "desktop-file-validate tell.desktop"
desktop-file-validate crossplatform/linux/share/tell.desktop && echo "tell.desktop: gültig"

step "Release-Binary (sherpa)"
export CARGO_TARGET_DIR=$HOME/tell-target
(cd crossplatform/linux && cargo build --release --locked --features sherpa 2>&1 | tail -n 3)
tell=$CARGO_TARGET_DIR/release/tell
"$tell" --version; ls -l "$tell"

step "PipeWire und virtuelles Mikrofon"
mkdir -p "$HOME/.config/pulse"; echo "autospawn = no" > "$HOME/.config/pulse/client.conf"
systemctl --user stop pulseaudio.socket pulseaudio.service 2>/dev/null || true
systemctl --user mask pulseaudio.socket pulseaudio.service >/dev/null 2>&1 || true
pulseaudio --kill 2>/dev/null || true
systemctl --user enable --now pipewire.socket pipewire-pulse.socket wireplumber.service >/dev/null
systemctl --user restart pipewire.service pipewire-pulse.service wireplumber.service
for _ in $(seq 100); do pactl info 2>/dev/null | grep -q PipeWire && break; sleep 0.2; done
pactl info | grep -E '^Server Name'
data=$HOME/e2e-data; mkdir -p "$data"
mkfifo "$data/mic"
# kurz nach dem Neustart von pipewire-pulse kann das Laden noch scheitern: ein paar Versuche, sonst mit Diagnose abbrechen
for i in 1 2 3 4 5 6 7 8 9 10; do
  mic=$(pactl load-module module-pipe-source source_name=tell_e2e file="$data/mic" format=s16le rate=16000 channels=1 2>"$data/load.err") && break
  echo "module-pipe-source Versuch $i: $(cat "$data/load.err")"; mic=; sleep 1
done
[ -n "$mic" ] || { pactl info | head -n 12; pactl list short modules; systemctl --user --no-pager status pipewire-pulse.service | tail -n 8; fail "module-pipe-source lässt sich nicht laden"; }
pactl set-default-source tell_e2e

step "Modell und Sprachproben"
model=$data/parakeet-tdt-0.6b-v3-int8
if [ ! -f "$model/tokens.txt" ]; then
  curl -sSL https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8.tar.bz2 | tar -xj -C "$data"
  mv "$data/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8" "$model"
fi
curl -sSfL -o "$data/de.wav" https://huggingface.co/csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8/resolve/ed5d745623472f97cfc2e6c2916ee248798fc5a8/test_wavs/de.wav
ffmpeg -v error -y -t 3.5 -i "$data/de.wav" -ar 16000 -ac 1 -c:a pcm_s16le "$data/de-3s.wav"
espeak-ng -v de -s 140 -w "$data/kunde-raw.wav" "Bitte schreibe dem Kunde eine kurze Antwort." && ffmpeg -v error -y -i "$data/kunde-raw.wav" -ar 16000 -ac 1 -c:a pcm_s16le "$data/kunde.wav" || echo "espeak-ng ohne Ton: Kunde-Probe entfällt"
ls -l "$data"/*.wav

step "Xvfb und xterm als Einfüge-Ziel"
Xvfb :99 -screen 0 1280x800x24 >/dev/null 2>&1 &
xvfb=$!
cleanup() { set +e; kill "$xvfb" $(jobs -p) 2>/dev/null; [ -z "${mic:-}" ] || pactl unload-module "$mic" 2>/dev/null; }
trap cleanup EXIT
for _ in $(seq 50); do DISPLAY=:99 xdpyinfo >/dev/null 2>&1 && break; sleep 0.2; done
export DISPLAY=:99
unset WAYLAND_DISPLAY; export XDG_SESSION_TYPE=x11

step "Lauf"
TELL_BIN=$tell E2E_DATA=$data E2E_MODEL=$model E2E_OUT=$out E2E_REPO=$repo python3 crossplatform/linux/e2e_webhooks_ui.py
echo "E2E OK"
