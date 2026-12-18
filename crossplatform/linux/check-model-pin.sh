#!/bin/sh
# Prüft, dass share/fetch-model.sh (von install.sh und dem AppImage genutzt) das Modell von einer festen Revision lädt und jede Datei eine volle SHA-256 hat.
#   check-model-pin.sh            nur die Skripte lesen (offline, für jeden Lauf)
#   check-model-pin.sh --online   zusätzlich gegen Hugging Face: Größe und SHA-256 jeder Datei an genau dieser Revision
# Hintergrund: `resolve/main` hat sich am 14.12.2026 geändert, danach scheiterte jede Neuinstallation an der Prüfsumme.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
install="$here/share/fetch-model.sh"
fail() { echo "check-model-pin: $*" >&2; exit 1; }

rev=$(sed -n 's/^rev=\([0-9a-f]*\)$/\1/p' "$install")
[ ${#rev} -eq 40 ] || fail "fetch-model.sh braucht rev=<40-stelliger Commit>, nicht main (gefunden: '${rev}')"
grep -q 'resolve/main' "$install" "$here/install.sh" && fail "lädt von resolve/main; Fix: resolve/\$rev in share/fetch-model.sh"
grep -q 'share/fetch-model.sh' "$here/install.sh" || fail "install.sh lädt das Modell nicht über share/fetch-model.sh"
[ -x "$install" ] || fail "share/fetch-model.sh ist nicht ausführbar"
sums=$(awk '/^SUMS$/{on=0} on{print} /<<.SUMS.$/{on=1}' "$install")
[ "$(printf '%s\n' "$sums" | wc -l)" -eq 4 ] || fail "erwartet 4 Modelldateien mit Prüfsumme"
printf '%s\n' "$sums" | grep -qv '^[0-9a-f]\{64\} [a-z0-9.]*$' && fail "Zeile ohne volle SHA-256: $(printf '%s\n' "$sums" | grep -v '^[0-9a-f]\{64\} ')"

if [ "${1:-}" = --online ]; then
  tree=$(curl -sSf "https://huggingface.co/api/models/csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8/tree/$rev")
  printf '%s\n' "$sums" | while read -r sum file; do
    if [ "$file" = tokens.txt ]; then  # kein LFS: Datei selbst hashen (94 KB)
      got=$(curl -sSfL "https://huggingface.co/csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8/resolve/$rev/$file" | sha256sum | cut -d' ' -f1)
    else
      got=$(printf '%s' "$tree" | python3 -I -c 'import json,sys; print(next((f.get("lfs") or {}).get("oid","") for f in json.load(sys.stdin) if f["path"]==sys.argv[1]))' "$file")
    fi
    [ "$got" = "$sum" ] || fail "$file an $rev hat $got, fetch-model.sh erwartet $sum"
    echo "ok $file"
  done
fi
echo "check-model-pin: in Ordnung (Revision $rev)"
