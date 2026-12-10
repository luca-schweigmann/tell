#!/bin/sh
# Tell für den angemeldeten Nutzer installieren (ohne root). Aus dem entpackten Archiv starten: ./install.sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
home=${XDG_DATA_HOME:-$HOME/.local/share}/tell

# Die mitgelieferte Binärdatei ist gegen glibc 2.39 gebaut (Ubuntu 24.04+, Fedora 40+, Arch). Ältere glibc und musl (Alpine) laden sie nicht.
glibc=$(getconf GNU_LIBC_VERSION 2>/dev/null | cut -d' ' -f2 || true)
if [ -z "$glibc" ] || [ "$(printf '%s\n2.39\n' "$glibc" | sort -V | head -n 1)" != 2.39 ]; then
  echo "Tell braucht glibc >= 2.39 (Ubuntu 24.04 oder neuer, Fedora 40 oder neuer, Arch). Dieses System hat: ${glibc:-keine glibc (musl?)}." >&2
  exit 1
fi
if ! out=$("$here/bin/tell" --version 2>&1); then
  echo "Tell startet auf diesem System nicht (glibc >= 2.39 und x86_64 nötig). Meldung des Systems:" >&2
  echo "$out" >&2
  exit 1
fi
version=$(printf '%s\n' "$out" | cut -d' ' -f2)
# nie mit leerer oder fremder Version weiterarbeiten: `rm -rf "$home/versions/"` löschte sonst alle Versionen
case $version in
  ''|*[!0-9.]*|.*|*.|*..*) echo "Unerwartete Version von tell: \"$out\"" >&2; exit 1 ;;
esac

mkdir -p -m 700 "$home"
chmod 700 "$home"
mkdir -p -m 700 "$home/versions" "$home/data"
mkdir -p "$HOME/.local/bin"
new="$home/versions/$version"
if [ "$(readlink "$home/current" 2>/dev/null)" != "versions/$version" ]; then
  rm -rf "$new"
  cp -R "$here" "$new"
  ln -s "versions/$version" "$home/current.neu"
  mv -T "$home/current.neu" "$home/current"
fi
ln -sf "$home/current/bin/tell" "$HOME/.local/bin/tell"

# Parakeet TDT 0.6B v3 (INT8, 640 MB), jede Datei gegen ihre Prüfsumme
model="$home/models/parakeet-tdt-0.6b-v3-int8"
mkdir -p -m 700 "$home/models" "$model"
while read -r sum file; do
  echo "$sum  $model/$file" | sha256sum --check --status 2>/dev/null && continue
  echo "Lade Sprachmodell: $file"
  curl --fail --location --progress-bar --output "$model/$file.neu" \
    "https://huggingface.co/csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8/resolve/main/$file"
  echo "$sum  $model/$file.neu" | sha256sum --check --status || { rm "$model/$file.neu"; echo "Prüfsumme von $file stimmt nicht" >&2; exit 1; }
  mv "$model/$file.neu" "$model/$file"
done <<'SUMS'
0222a86147299d4dee90edf95b6d13827edb42ad8b7c9cf0b2582f030937c0b5 decoder.int8.onnx
1afbe69c1ffdabee94755f42e4daf1d93549131a3da11356bda84fcef0f2c479 encoder.int8.onnx
cbd02f3696e9944970111fb439d9c3fd365a80374565f13f2b9c7007d253fc98 joiner.int8.onnx
d58544679ea4bc6ac563d1f545eb7d474bd6cfa467f0a6e2c1dc1c7d37e3c35d tokens.txt
SUMS

units="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
mkdir -p "$units"
for unit in tell.service tell-pill.service; do
  sed "s|%h/.local/share/tell|$home|g" "$home/current/share/$unit" > "$units/$unit"
done
# Starter im Anwendungsmenü: öffnet die Oberfläche (`tell ui`). Der Pfad ist absolut, weil Menüs ~/.local/bin oft nicht im PATH haben.
apps="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
mkdir -p "$apps"
sed "s|^Exec=tell |Exec=$HOME/.local/bin/tell |; s|^Icon=tell\$|Icon=$home/current/share/tell.png|" "$home/current/share/tell.desktop" > "$apps/tell.desktop"
chmod 644 "$apps/tell.desktop"
command -v update-desktop-database >/dev/null && update-desktop-database "$apps" 2>/dev/null || true
systemctl --user daemon-reload
systemctl --user enable tell.service tell-pill.service
systemctl --user restart tell.service

echo
echo "Tell $version läuft. Für die Diktiertaste unter Hyprland ans Ende von ~/.config/hypr/hyprland.lua:"
echo "  dofile(\"$home/current/share/hyprland.lua\")"
echo "Auf anderen Oberflächen eine Taste auf diesen Befehl legen: tell dictate toggle"
echo "Oberfläche (Status, Verlauf, Wörterbuch, Einstellungen): im Anwendungsmenü \"Tell\" oder tell ui"
echo "Alles prüfen: tell doctor"
echo "In 60 Sekunden starten: tell setup (eigener Name, Wörterbuch und Diktat-Taste)"
echo "Coding-Agents verbinden: tell mcp-config"
