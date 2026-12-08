#!/usr/bin/env bash
# Baut die Produktionsvariante (x86_64-pc-windows-msvc, statische C-Laufzeit, Spracherkennung über sherpa-onnx) unter Linux
# mit cargo-xwin und lässt sie unter Wine echte Clips erkennen (die Testaufnahmen aus dem Modellarchiv, keine Luca-Daten).
# Belegt Linken und Erkennung der Windows-Binärdatei; Tempo und Mikrofon misst erst ein echtes Windows.
set -euo pipefail
cd "$(dirname "$0")/.."
[ -f "$HOME/.cargo/env" ] && . "$HOME/.cargo/env"

sudo=$(command -v sudo || true)
export DEBIAN_FRONTEND=noninteractive
command -v lld-link >/dev/null && command -v ffmpeg >/dev/null && command -v wine >/dev/null && command -v Xvfb >/dev/null || {
  $sudo apt-get update -qq && $sudo apt-get install -y -qq --no-install-recommends clang lld llvm ffmpeg wine wine64 xvfb >/dev/null 2>&1
}
rustup target add x86_64-pc-windows-msvc >/dev/null
command -v cargo-xwin >/dev/null || cargo install cargo-xwin --locked 2>&1 | tail -n 1
export XWIN_ACCEPT_LICENSE=1

build() { RUSTFLAGS="-C target-feature=+crt-static" cargo xwin build --release --target x86_64-pc-windows-msvc --features sherpa 2>&1 | grep -E '^error|Finished|could not compile' | tail -n 20; }
build || true
# Das Windows-SDK schreibt pathcch.lib klein, Rust verlangt PathCch.lib; unter Linux zählt die Schreibweise.
for dir in $(find "$HOME/.cache/cargo-xwin" -type d -path '*um/x86_64' 2>/dev/null); do
  [ -e "$dir/pathcch.lib" ] && ln -sf "$dir/pathcch.lib" "$dir/PathCch.lib"
done
exe=$PWD/target/x86_64-pc-windows-msvc/release/tell.exe
[ -f "$exe" ] || build
ls -l "$exe"
file "$exe"

model=${TELL_MODEL_DIR:-$HOME/models/parakeet-tdt-0.6b-v3-int8}
if [ ! -f "$model/tokens.txt" ]; then
  mkdir -p "$(dirname "$model")"
  curl -sSL https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8.tar.bz2 | tar -xj -C "$(dirname "$model")"
  mv "$(dirname "$model")/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8" "$model"
fi
echo "encoder.int8.onnx sha256 $(sha256sum "$model/encoder.int8.onnx" | cut -c1-16)…"

export LC_ALL=C.UTF-8 WINEDEBUG=-all WINEPREFIX="${WINEPREFIX:-$HOME/.wine-tell}"
Xvfb :95 -screen 0 1280x800x24 >/dev/null 2>&1 &
xvfb=$!
trap 'kill $xvfb 2>/dev/null || true; wineserver -k 2>/dev/null || true' EXIT
export DISPLAY=:95
sleep 1
wineboot -i >/dev/null 2>&1 || true
portable=$(mktemp -d)/Tell
mkdir -p "$portable" && cp "$exe" "$portable/tell.exe" && : > "$portable/portable.flag"
wine "$portable/tell.exe" config set model-dir "$(winepath -w "$model")" --json >/dev/null 2>&1
for clip in de en; do
  ffmpeg -v error -y -i "$model/test_wavs/$clip.wav" -ar 16000 -ac 1 -c:a pcm_s16le "$portable/$clip.wav"
  timeout 300 wine "$portable/tell.exe" transcribe "$(winepath -w "$portable/$clip.wav")" --json 2>/dev/null | tr -d '\r' |
    python3 -c 'import sys,json; d=json.load(sys.stdin); assert d["ok"] and d["text"].strip(), d; print("ok  ", sys.argv[1], "%.1f s Audio in %d ms:" % (d["seconds"], d["elapsed_ms"]), d["text"])' "$clip"
done
wine "$portable/tell.exe" win-selftest 2>/dev/null | tr -d '\r' | grep -E 'model|speech_engine'
echo "MSVC SHERPA OK"
