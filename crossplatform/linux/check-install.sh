#!/bin/sh
# Regressionen für install.sh: atomares Umschalten erst nach Modellprüfung,
# Abbruch ohne Aktivierung, ehemaliger fester Temp-Link und Pfade mit Leerzeichen/&/%.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/tell-install-check.XXXXXX")
cleanup() { rm -rf -- "$tmp"; }
trap cleanup EXIT HUP INT TERM

fail() { echo "check-install: $*" >&2; exit 1; }

mkdir -p "$tmp/stub"
cat > "$tmp/stub/getconf" <<'STUB'
#!/bin/sh
echo "glibc 2.39"
STUB
cat > "$tmp/stub/systemctl" <<'STUB'
#!/bin/sh
exit 1
STUB
chmod 755 "$tmp/stub/getconf" "$tmp/stub/systemctl"

make_pkg() {
  version=$1
  pkg="$tmp/pkg-$version"
  mkdir -p "$pkg/bin" "$pkg/share"
  cp "$here/install.sh" "$pkg/install.sh"
  cp "$here/share/tell.service" "$here/share/tell-pill.service" "$here/share/tell.desktop" "$pkg/share/"
  cat > "$pkg/bin/tell" <<EOF
#!/bin/sh
if [ "\${1:-}" = --version ]; then echo "tell $version"; exit 0; fi
exit 0
EOF
  cat > "$pkg/bin/tell-pill" <<'EOF'
#!/bin/sh
exit 0
EOF
  cat > "$pkg/share/fetch-model.sh" <<'EOF'
#!/bin/sh
if [ "${FAIL_MODEL:-0}" = 1 ]; then echo "absichtlich gescheitert" >&2; exit 1; fi
exit 0
EOF
  chmod 755 "$pkg/install.sh" "$pkg/bin/tell" "$pkg/bin/tell-pill" "$pkg/share/fetch-model.sh"
}

make_pkg 2.0.0
make_pkg 3.0.0

base="$tmp/Home A & 100% B"
export HOME="$base/home"
export XDG_DATA_HOME="$base/data A & 100% B"
export XDG_CONFIG_HOME="$base/config A & 100% B"
export PATH="$tmp/stub:$PATH"
mkdir -p "$HOME"
home="$XDG_DATA_HOME/tell"

# 1. Installation mit Leerzeichen, & und % im Pfad
"$tmp/pkg-2.0.0/install.sh" >/dev/null
[ "$(readlink "$home/current")" = "versions/2.0.0" ] || fail "2.0.0 nicht aktiv"
unit="$XDG_CONFIG_HOME/systemd/user/tell.service"
[ -f "$unit" ] || fail "tell.service fehlt"
grep -q '^Environment="TELL_HOME=.*data A & 100%% B/tell"$' "$unit" || fail "TELL_HOME nicht sauber gequotet/escaped"
grep -q '^ExecStart=".*data A & 100%% B/tell/current/bin/tell" daemon$' "$unit" || fail "ExecStart nicht sauber gequotet/escaped"
grep -q '^ReadWritePaths="-.*data A & 100%% B/tell/data"$' "$unit" || fail "ReadWritePaths nicht sauber gequotet/escaped"
if command -v systemd-analyze >/dev/null 2>&1; then
  systemd-analyze verify "$unit" >/dev/null 2>&1 || fail "systemd-analyze lehnt tell.service ab"
fi
grep -q '^Exec=".*Home A & 100%% B/home/.local/bin/tell" ui$' "$XDG_DATA_HOME/applications/tell.desktop" || fail "tell.desktop Exec nicht sauber escaped"

# 2. Alter fester current.neu-Link und Abbruch beim Modell-Download dürfen 3.0.0 nicht aktivieren
ln -s "versions/2.0.0" "$home/current.neu"
if FAIL_MODEL=1 "$tmp/pkg-3.0.0/install.sh" >/dev/null 2>&1; then fail "Abbruch beim Modell wurde nicht gemeldet"; fi
[ "$(readlink "$home/current")" = "versions/2.0.0" ] || fail "current wurde vor dem Modell-Download umgeschaltet"
[ ! -e "$home/versions/3.0.0" ] || fail "abgebrochene Version blieb liegen"

# 3. Nach erfolgreichem Modell wird atomar umgeschaltet; der alte Link wurde nie verfolgt
"$tmp/pkg-3.0.0/install.sh" >/dev/null
[ "$(readlink "$home/current")" = "versions/3.0.0" ] || fail "3.0.0 nicht aktiv"
[ ! -e "$home/versions/2.0.0/versions" ] || fail "neuer Link wurde im alten Ziel angelegt"
[ "$(readlink "$home/current.neu")" = "versions/2.0.0" ] || fail "alter fester Temp-Link wurde verwendet"
[ "$("$home/current/bin/tell" --version)" = "tell 3.0.0" ] || fail "falsche aktive Version"
echo "check-install: atomares Umschalten, Abbruch und Pfad-Escaping in Ordnung"
