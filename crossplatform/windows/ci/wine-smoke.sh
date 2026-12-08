#!/usr/bin/env bash
# Startet die kreuzkompilierte tell.exe unter Wine (ohne Bildschirm, über Xvfb) und prüft, was sich ohne echtes Windows
# belegen lässt: Schreibort im Portable- und im installierten Modus, CLI des Kerns, Selbsttest mit Zwischenablage, Umzug alter
# Daten aus dem Programmordner (Inhalt, Konflikte, gesperrter Ordner) und dass eine Release-Fassung keine fremde Update-Quelle annimmt.
# Kein Ersatz für Windows 11: Hotkey, SendInput in fremde Fenster, WASAPI und Velopack prüft das E2E-Skript dort.
#   wine-smoke.sh <pfad/zu/tell.exe>
set -euo pipefail
exe=$(realpath "$1")

sudo=$(command -v sudo || true)
if ! command -v wine >/dev/null || ! command -v Xvfb >/dev/null; then
  export DEBIAN_FRONTEND=noninteractive
  $sudo apt-get update -qq && $sudo apt-get install -y -qq --no-install-recommends wine wine64 xvfb xauth python3 >/dev/null 2>&1
fi
export LC_ALL=C.UTF-8 WINEDEBUG=-all WINEPREFIX="${WINEPREFIX:-$HOME/.wine-tell}"
work=$(mktemp -d)
# Xvfb selbst starten: xvfb-run würde stderr in stdout mischen und die JSON-Ausgabe verderben.
Xvfb :97 -screen 0 1280x800x24 >/dev/null 2>&1 &
xvfb=$!
trap 'kill $xvfb 2>/dev/null || true; wineserver -k 2>/dev/null || true' EXIT
export DISPLAY=:97
sleep 1
wineboot -i >/dev/null 2>&1 || true
run() { wine "$@" 2>/dev/null | tr -d '\r'; }
field() { python3 -c 'import sys,json; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d}))' "$1"; }
check() { if [ "$2" = "$3" ]; then echo "ok   $1: $2"; else echo "FAIL $1: erwartet <$3>, bekommen <$2>"; exit 1; fi; }

echo "--- Portable: portable.flag neben tell.exe"
p="$work/Tell Portable"
mkdir -p "$p" && cp "$exe" "$p/tell.exe" && : > "$p/portable.flag"
appdata_before=$(find "$WINEPREFIX/drive_c/users" -ipath '*AppData*' -iname 'Tell*' 2>/dev/null | wc -l || true)
json=$(run "$p/tell.exe" win-selftest --json)
echo "$json"
check "mode" "$(field 'd["mode"]' <<<"$json")" "portable"
check "home endet auf TellData" "$(field 'd["home"].replace("\\","/").split("/")[-1]' <<<"$json")" "TellData"
check "home_writable" "$(field '[c["ok"] for c in d["checks"] if c["name"]=="home_writable"][0]' <<<"$json")" "True"
check "clipboard_roundtrip" "$(field '[c["ok"] for c in d["checks"] if c["name"]=="clipboard_roundtrip"][0]' <<<"$json")" "True"
check "blocked_target_keeps_text" "$(field '[c["ok"] for c in d["checks"] if c["name"]=="blocked_target_keeps_text"][0]' <<<"$json")" "True"
check "selftest ok" "$(field 'd["ok"]' <<<"$json")" "True"
run "$p/tell.exe" config set trigger.primary f9 --json >/dev/null
check "config im Portable-Ordner" "$(field 'd["trigger.primary"]' < "$p/TellData/config.json")" "f9"
json=$(run "$p/tell.exe" postprocess --text "ähm das kostet fünf Euro für Müller" --json)
echo "$json"
check "postprocess behält Umlaute" "$(field '"für Müller" in d["text"]' <<<"$json")" "True"
check "status home" "$(run "$p/tell.exe" status --json | field 'd["home"].replace("\\","/").split("/")[-1]')" "TellData"
appdata_after=$(find "$WINEPREFIX/drive_c/users" -ipath '*AppData*' -iname 'Tell*' 2>/dev/null | wc -l || true)
check "nichts außerhalb des Portable-Ordners" "$appdata_after" "$appdata_before"

echo "--- Velopack-Portable: tell.exe in current\\, Marker in der Wurzel"
v="$work/TellVelo"
mkdir -p "$v/current" && cp "$exe" "$v/current/tell.exe" && : > "$v/.portable"
check "mode" "$(run "$v/current/tell.exe" win-selftest --json | field 'd["mode"]')" "portable"
[ -d "$v/TellData" ] && [ ! -d "$v/current/TellData" ] && echo "ok   Daten in der Wurzel, nicht in current\\"

echo "--- Installiert: ohne Flag nach %LocalAppData%\\TellData (neben dem Programmordner, überlebt die Deinstallation)"
i="$work/inst"
mkdir -p "$i" && cp "$exe" "$i/tell.exe"
json=$(run "$i/tell.exe" win-selftest --json)
check "mode" "$(field 'd["mode"]' <<<"$json")" "installed"
check "home" "$(field '"/".join(d["home"].replace("\\","/").split("/")[-3:])' <<<"$json")" "AppData/Local/TellData"
check "selftest ok" "$(field 'd["ok"]' <<<"$json")" "True"
[ ! -e "$i/TellData" ] && echo "ok   nichts neben der installierten tell.exe"

echo "--- Umzug: ältere Versionen schrieben nach %LocalAppData%\\Tell (den Ordner löscht die Deinstallation)"
la=$(find "$WINEPREFIX/drive_c/users" -mindepth 3 -maxdepth 3 -type d -ipath '*/AppData/Local' ! -ipath '*/Public/*' | head -n 1)
legacy="$la/Tell"; data="$la/TellData"
rec=data/recordings/rec-20250101-120000-a1b2c3d4.wav
mkdir -p "$legacy/data/recordings" "$data"
printf 'RIFF alte Aufnahme %s' "$RANDOM" > "$legacy/$rec"
want=$(sha256sum < "$legacy/$rec")
echo '{"pre-roll": 0}' > "$legacy/config.json"
echo '{"trigger.primary": "f8"}' > "$data/config.json"
# gesperrt (wie eine Datei, die eine alte Instanz offen hält): Tell startet nicht und sagt es, statt die Daten zu lassen
chmod 555 "$legacy"
set +e; wine "$i/tell.exe" status --json >"$work/locked.out" 2>"$work/locked.err"; code=$?; set -e
chmod 755 "$legacy"
check "gesperrter Umzug: Exit-Code" "$code" "1"
grep -q "nicht umziehen" "$work/locked.err" && echo "ok   Meldung: $(grep -o 'Tell kann.*' "$work/locked.err" | head -n 1 | cut -c1-160)" || { echo "FAIL keine Meldung"; cat "$work/locked.err"; exit 1; }
check "nichts verloren" "$(sha256sum < "$legacy/$rec")" "$want"
check "Umzug danach" "$(run "$i/tell.exe" status --json | field 'd["ok"]')" "True"
check "Aufnahme in TellData, Inhalt gleich" "$(sha256sum < "$data/$rec")" "$want"
check "neue Einstellung gewinnt" "$(field 'd["trigger.primary"]' < "$data/config.json")" "f8"
check "alte Einstellung unter Altdaten" "$(field 'd["pre-roll"]' < "$data/Altdaten/config.json")" "0"
[ ! -e "$legacy/data" ] && [ ! -e "$legacy/config.json" ] && echo "ok   Programmordner ohne Daten"

echo "--- Release-Fassung: keine fremde Update-Quelle"
out=$(run "$i/tell.exe" win-update --feed 'C:\\boese' || true)
check "--feed abgelehnt" "$(field 'd["error"]["code"]' <<<"$out")" "feed_locked"
out=$(TELL_UPDATE_URL='file:///C:/boese' run "$i/tell.exe" win-update || true)
check "TELL_UPDATE_URL wirkt nicht" "$(field 'd["feed"]' <<<"$out")" "https://usetell.app/updates/win-x64"
echo "WINE SMOKE OK"
