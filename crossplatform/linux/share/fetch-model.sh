#!/bin/sh
# Lädt das Sprachmodell Parakeet TDT 0.6B v3 (INT8, 640 MB) und prüft jede Datei gegen ihre volle SHA-256.
#   fetch-model.sh [Datenordner]   Standard wie tell: $TELL_HOME, sonst $XDG_DATA_HOME/tell, sonst ~/.local/share/tell
# Einzige Quelle der Modell-Revision und der Prüfsummen (install.sh und AppImage nutzen dieses Skript,
# check-model-pin.sh prüft es). Die Revision ist fest: `main` hat sich am 14.12.2026 geändert (neuer Encoder 269c3819…),
# danach scheiterte jede Neuinstallation an der Prüfsumme. Gemessen und freigegeben ist der Encoder 1afbe69c…
# (crossplatform/README.md); ein neues Modell kommt nur mit neuer Messung.
# TELL_MODEL_BASE: andere Quelle mit denselben Dateien (Spiegel, Test mit file://); geprüft wird trotzdem jede Summe.
set -eu
case ${TELL_HOME:-} in
  '') home=${XDG_DATA_HOME:-$HOME/.local/share}/tell ;;
  \~/*) home=$HOME/${TELL_HOME#\~/} ;;
  *) home=$TELL_HOME ;;
esac
home=${1:-$home}
rev=ed5d745623472f97cfc2e6c2916ee248798fc5a8
base=${TELL_MODEL_BASE:-https://huggingface.co/csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8/resolve/$rev}
model="$home/models/parakeet-tdt-0.6b-v3-int8"
(umask 077; mkdir -p -- "$model")
# Parallele Erststarts dürfen einander keine ungeprüften Dateien unterschieben.
tmpfile=
cleanup() {
  if [ -n "$tmpfile" ]; then rm -f -- "$tmpfile"; fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
while read -r sum file; do
  echo "$sum  $model/$file" | sha256sum --check --status 2>/dev/null && continue
  echo "Lade Sprachmodell: $file"
  tmpfile=$(mktemp "$model/$file.XXXXXX")
  curl --fail --location --retry 3 --progress-bar --output "$tmpfile" "$base/$file"
  echo "$sum  $tmpfile" | sha256sum --check --status || {
    echo "Prüfsumme von $file stimmt nicht (erwartet $sum). Nichts wurde ersetzt; später erneut starten." >&2
    exit 1
  }
  mv -- "$tmpfile" "$model/$file"
  tmpfile=
done <<'SUMS'
0222a86147299d4dee90edf95b6d13827edb42ad8b7c9cf0b2582f030937c0b5 decoder.int8.onnx
1afbe69c1ffdabee94755f42e4daf1d93549131a3da11356bda84fcef0f2c479 encoder.int8.onnx
cbd02f3696e9944970111fb439d9c3fd365a80374565f13f2b9c7007d253fc98 joiner.int8.onnx
d58544679ea4bc6ac563d1f545eb7d474bd6cfa467f0a6e2c1dc1c7d37e3c35d tokens.txt
SUMS
