#!/usr/bin/env bash
# e2e.sh auf einer frischen Boat-Box (Ubuntu 24.04, KVM ohne GPU und ohne Hyprland): Pakete, Modell und eine echte lange
# Sprachprobe holen, dann e2e.sh unter sway headless. Nur in der Box starten:
#   boat-run.sh --repo … --type xlarge --timeout 3600 -- 'bash crossplatform/linux/e2e-boat.sh'
set -euo pipefail
cd "$(dirname "$0")/../.."
export DEBIAN_FRONTEND=noninteractive
sudo apt-get update -qq >/dev/null
sudo -E apt-get install -y -qq sway foot grim wtype wl-clipboard libnotify-bin gir1.2-gtk-4.0 python3-gi ffmpeg openssl curl bzip2 \
  pipewire-pulse pipewire-bin pipewire-alsa alsa-utils pulseaudio-utils fonts-dejavu-core >/dev/null
sudo -E apt-get install -y -qq gir1.2-gtk4layershell-1.0 >/dev/null 2>&1 || echo "gtk4-layer-shell fehlt: die Pille bleibt aus, Diktat und Einfügen nicht"
command -v cargo >/dev/null || { curl -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal >/dev/null; }
[ -f "$HOME/.cargo/env" ] && . "$HOME/.cargo/env"
sudo -E apt-get install -y -qq wireplumber >/dev/null
# Die Box bringt PulseAudio mit; Tell zielt auf PipeWire (pw-record, pipewire-pulse) wie aktuelle Desktops
# pactl startet sonst selbst wieder ein PulseAudio (autospawn), sobald keins läuft
mkdir -p "$HOME/.config/pulse"; echo "autospawn = no" > "$HOME/.config/pulse/client.conf"
systemctl --user stop pulseaudio.socket pulseaudio.service 2>/dev/null || true
systemctl --user mask pulseaudio.socket pulseaudio.service >/dev/null 2>&1 || true
pulseaudio --kill 2>/dev/null || true
systemctl --user enable --now pipewire.socket pipewire-pulse.socket wireplumber.service >/dev/null
systemctl --user restart pipewire.service pipewire-pulse.service wireplumber.service
for _ in $(seq 100); do pactl info 2>/dev/null | grep -q PipeWire && break; sleep 0.2; done
pactl info | grep -E '^Server Name' | grep -q PipeWire || {
  pactl info | grep -E '^Server Name' || true
  systemctl --user --no-pager status pipewire-pulse.service wireplumber.service | tail -30
  exit 1
}
pactl info | grep -E '^Server Name'
# Ubuntu 24.04 bringt PipeWire 1.0: dessen pw-record kann kein --raw, Tell nimmt dann über arecord (pipewire-alsa) auf
pw-record --help | grep -q -- --raw && echo "Aufnahme: pw-record" || echo "Aufnahme: arecord über pipewire-alsa (pw-record $(pw-record --version | grep -o '[0-9.]*' | tail -1) ohne --raw)"

data=$HOME/e2e-data; mkdir -p "$data"
model=$data/parakeet-tdt-0.6b-v3-int8
if [ ! -f "$model/tokens.txt" ]; then
  curl -sSL https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8.tar.bz2 | tar -xj -C "$data"
  mv "$data/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8" "$model"
fi

# Lange Probe: 75 s echte deutsche Lesung aus LibriVox (gemeinfrei), 16 kHz mono
long=$data/lang.wav
if [ ! -s "$long" ]; then
  mp3=$(python3 -I - <<'PY'
import json, urllib.request
q = "https://archive.org/advancedsearch.php?q=collection%3Alibrivoxaudio+AND+language%3A%28deu+OR+ger%29&fl%5B%5D=identifier&sort%5B%5D=downloads+desc&rows=15&output=json"
ids = [d["identifier"] for d in json.load(urllib.request.urlopen(q, timeout=30))["response"]["docs"]]
for i in ids:
    meta = json.load(urllib.request.urlopen(f"https://archive.org/metadata/{i}", timeout=30))
    files = sorted(f["name"] for f in meta.get("files", []) if f["name"].endswith("_64kb.mp3"))
    if files:
        print(f"https://archive.org/download/{i}/{files[0]}")
        break
else:
    raise SystemExit("keine deutsche LibriVox-Lesung gefunden")
PY
)
  echo "lange Probe aus $mp3"
  curl -sSfL "$mp3" -o "$data/lesung.mp3"
  ffmpeg -v error -y -ss 20 -t 75 -i "$data/lesung.mp3" -ar 16000 -ac 1 -c:a pcm_s16le "$long"
fi
python3 -I -c 'import sys, wave; w = wave.open(sys.argv[1]); print("lange Probe:", round(w.getnframes() / w.getframerate(), 1), "s")' "$long"

TELL_MODEL_DIR=$model TELL_LONG_WAV=$long bash crossplatform/linux/e2e.sh
