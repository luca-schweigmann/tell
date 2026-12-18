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

mkdir -p "$home"
chmod 700 "$home"
mkdir -p "$home/versions" "$home/data"
chmod 700 "$home/versions" "$home/data"
mkdir -p "$HOME/.local/bin"

tmp=
cleanup() {
  if [ -n "$tmp" ]; then rm -rf -- "$tmp"; fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# Neue Version zuerst vollständig in einem eindeutigen Staging-Ordner prüfen; `current` bleibt bis zum Modell-Download unverändert.
need_switch=0
if [ "$(readlink "$home/current" 2>/dev/null)" != "versions/$version" ] || [ ! -x "$home/current/bin/tell" ]; then
  need_switch=1
  tmp=$(mktemp -d "$home/.install.XXXXXX")
  cp -R "$here/." "$tmp/version"
  staged=$("$tmp/version/bin/tell" --version 2>&1) || {
    echo "Die kopierte Binärdatei startet nicht. Meldung des Systems:" >&2
    echo "$staged" >&2
    exit 1
  }
  if [ "$staged" != "$out" ]; then
    echo "Unerwartete Version der kopierten Binärdatei: \"$staged\"" >&2
    exit 1
  fi
fi

# Sprachmodell von fester Revision, jede Datei gegen ihre Prüfsumme (Revision und Summen: share/fetch-model.sh).
# Erst wenn Binary und Modell vollständig geprüft sind, wird atomar auf die neue Version umgeschaltet.
"$here/share/fetch-model.sh" "$home"

if [ "$need_switch" = 1 ]; then
  new="$home/versions/$version"
  rm -rf -- "$new"
  mv -- "$tmp/version" "$new"
  # Eindeutiger Temp-Link (im selben Dateisystem wie current) + ln -sfnT: ein abgebrochener Lauf kann nie im alten Ziel landen.
  ln -sfnT "versions/$version" "$tmp/current"
  mv -T -- "$tmp/current" "$home/current"
  rm -rf -- "$tmp"
  tmp=
fi
ln -sf "$home/current/bin/tell" "$HOME/.local/bin/tell"

# Pfad in systemd-Unit-Werten (die Template-Zeilen sind gequotet): \ und " escapen, % als Specifier verdoppeln.
home_sd=$(printf '%s' "$home" | sed -e 's/[\\"]/\\&/g' -e 's/%/%%/g')
units="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
mkdir -p "$units"
for unit in tell.service tell-pill.service; do
  TELL_SD_HOME="$home_sd" awk '
    BEGIN { old = "%h/.local/share/tell"; rep = ENVIRON["TELL_SD_HOME"] }
    {
      line = $0
      out = ""
      while ((i = index(line, old)) > 0) {
        out = out substr(line, 1, i - 1) rep
        line = substr(line, i + length(old))
      }
      print out line
    }
  ' "$home/current/share/$unit" > "$units/$unit"
done
# Starter im Anwendungsmenü: öffnet die Oberfläche (`tell ui`). Der Pfad ist absolut, weil Menüs ~/.local/bin oft nicht im PATH haben.
apps="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
mkdir -p "$apps"
tell_bin_desktop=$(printf '%s' "$HOME/.local/bin/tell" | sed -e 's/[\\"`$]/\\&/g' -e 's/%/%%/g')
TELL_DESKTOP_BIN="\"$tell_bin_desktop\"" TELL_ICON="$home/current/share/tell.png" awk '
  /^Exec=tell / { print "Exec=" ENVIRON["TELL_DESKTOP_BIN"] " " substr($0, 11); next }
  /^Icon=tell$/ { print "Icon=" ENVIRON["TELL_ICON"]; next }
  { print }
' "$home/current/share/tell.desktop" > "$apps/tell.desktop"
chmod 644 "$apps/tell.desktop"
if command -v update-desktop-database >/dev/null; then
  update-desktop-database "$apps" 2>/dev/null || true
fi
# Ohne systemd-Benutzersitzung (Container, WSL, manche Minimal-Systeme) ist Tell trotzdem vollständig installiert;
# nur der Dienst startet nicht von selbst.
if systemctl --user show-environment >/dev/null 2>&1; then
  systemctl --user daemon-reload
  systemctl --user enable tell.service tell-pill.service
  if [ "$need_switch" = 1 ]; then
    systemctl --user restart tell.service
  elif ! systemctl --user is-active --quiet tell.service; then
    systemctl --user start tell.service
  fi
  state="läuft"
else
  state="ist installiert. Ohne systemd-Benutzersitzung startet der Dienst nicht selbst: tell daemon"
fi

echo
echo "Tell $version $state. Für die Diktiertaste unter Hyprland ans Ende von ~/.config/hypr/hyprland.lua:"
echo "  dofile(\"$home/current/share/hyprland.lua\")"
echo "Auf anderen Oberflächen eine Taste auf diesen Befehl legen: tell dictate toggle"
echo "Oberfläche (Status, Verlauf, Wörterbuch, Einstellungen): im Anwendungsmenü \"Tell\" oder tell ui"
echo "Alles prüfen: tell doctor"
echo "In 60 Sekunden starten: tell setup (eigener Name, Wörterbuch und Diktat-Taste)"
echo "Coding-Agents verbinden: tell mcp-config"
