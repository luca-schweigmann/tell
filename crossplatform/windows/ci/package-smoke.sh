#!/usr/bin/env bash
# Prüft unter Linux, was sich vom Packaging ohne Windows belegen lässt: die PowerShell-Skripte parsen fehlerfrei,
# der Workflow-Entwurf ist gültiges YAML, und package.ps1 baut mit vpk aus einer tell.exe Setup.exe, portable.zip,
# Prüfsummen und WinGet-Manifest. Schlank ist der Standard (kein Modell, Größen-Gate, Erststart-Download-Kennung in
# tell.exe Pflicht); -BundleModel baut das Offline-Paket mit Modell auf Kanal win-offline. Ist Wine da, folgt der Velopack-Lebenszyklus (Installation, Umzug alter Daten, Update,
# Deinstallation, Inhalt der Aufnahmen danach). Der Lebenszyklus braucht `win-update --feed`, das nur ein Prüfbau annimmt
# (Feature `test-update-feed`); die Release-Fassung prüft wine-smoke.sh darauf, dass sie die Quelle ablehnt.
#   package-smoke.sh <pfad/zu/tell.exe> [<pfad/zu/prüfbau/tell.exe>]
set -euo pipefail
exe=$(realpath "$1")
testexe=$(realpath "${2:-$1}")
cd "$(dirname "$0")/.."

sudo=$(command -v sudo || true)
export DEBIAN_FRONTEND=noninteractive DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1 POWERSHELL_TELEMETRY_OPTOUT=1
command -v unzip >/dev/null && python3 -c 'import yaml' 2>/dev/null || { $sudo apt-get update -qq && $sudo apt-get install -y -qq unzip python3-yaml libicu-dev >/dev/null 2>&1; }
# .NET 8 für vpk aus Microsofts Installationsskript, PowerShell als eigenständiges Tarball von GitHub.
if [ ! -x "$HOME/.dotnet/dotnet" ]; then
  curl -sSL https://dot.net/v1/dotnet-install.sh -o /tmp/dotnet-install.sh
  bash /tmp/dotnet-install.sh --channel 8.0 >/dev/null
fi
if [ ! -x "$HOME/.pwsh/pwsh" ]; then
  url=$(curl -sSL https://api.github.com/repos/PowerShell/PowerShell/releases/latest | grep -o 'https://[^"]*linux-x64\.tar\.gz' | head -n 1)
  mkdir -p "$HOME/.pwsh" && curl -sSL "$url" | tar -xz -C "$HOME/.pwsh" && chmod +x "$HOME/.pwsh/pwsh"
fi
export DOTNET_ROOT="$HOME/.dotnet" PATH="$HOME/.pwsh:$HOME/.dotnet:$HOME/.dotnet/tools:$PATH"
command -v vpk >/dev/null || dotnet tool install -g vpk >/dev/null
pwsh -NoLogo -NoProfile -Command '$PSVersionTable.PSVersion.ToString()'
vpk --help | head -n 2

echo "--- PowerShell-Skripte parsen"
pwsh -NoLogo -NoProfile -Command '
  $bad = 0
  foreach ($f in Get-ChildItem packaging, e2e -Filter *.ps1) {
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$errors)
    if ($errors) { $bad++; "FAIL $($f.Name)"; $errors | ForEach-Object { "  Zeile $($_.Extent.StartLineNumber): $($_.Message)" } } else { "ok   $($f.Name)" }
  }
  exit $bad'

echo "--- Workflow-Entwurf"
python3 -c '
import yaml
w = yaml.safe_load(open("ci/windows-release.yml"))
on = w.get("on", w.get(True))
assert list(on) == ["workflow_dispatch"], on
assert w["permissions"] == {"contents": "read"}
print("ok   ci/windows-release.yml: nur workflow_dispatch,", len(w["jobs"]["windows-x64"]["steps"]), "Schritte")'

echo "--- package.ps1 (schlank: Standard)"
marker=tell-first-run-model-download/v1
model=$(mktemp -d)/parakeet-tdt-0.6b-v3-int8
mkdir -p "$model" && for f in encoder.int8.onnx decoder.int8.onnx joiner.int8.onnx tokens.txt; do echo "Platzhalter" > "$model/$f"; done
# tell.exe ohne Erststart-Download darf nicht schlank gepackt werden; das Prüfen der Kennung lässt sich so belegen
lean_exe="$exe"
if ! grep -qa "$marker" "$exe"; then
  refused=$(mktemp -d)
  if pwsh -NoLogo -NoProfile -File packaging/package.ps1 -Exe "$exe" -OutDir "$refused" >"$refused/log" 2>&1; then
    echo "FAIL schlankes Paket aus tell.exe ohne Erststart-Download"; exit 1
  fi
  grep -q "Erststart-Download" "$refused/log" && echo "ok   ohne $marker in tell.exe: schlankes Packen abgelehnt" || { echo "FAIL ${FUNCNAME:-smoke}: erwartete Ausgabe fehlt"; exit 1; }
  # Bis model_download in der App verdrahtet ist, prüft der Rest eine Kopie mit angehängter Kennung
  lean_exe=$(mktemp -d)/tell.exe
  cp "$exe" "$lean_exe" && printf '%s' "$marker" >> "$lean_exe"
fi
out=$(mktemp -d)
# -ModelDir ohne -BundleModel wird ignoriert (so ruft der bisherige Release-Workflow auf)
pwsh -NoLogo -NoProfile -File packaging/package.ps1 -Exe "$lean_exe" -ModelDir "$model" -OutDir "$out"
for f in Tell-win-x64-Setup.exe Tell-win-x64-portable.zip SHA256SUMS.txt winget/LucaSchweigmann.Tell.installer.yaml install.ps1; do
  [ -s "$out/$f" ] && echo "ok   $f" || { echo "FAIL $f fehlt"; exit 1; }
done
(cd "$out" && sha256sum -c SHA256SUMS.txt)
if command -v file >/dev/null; then file "$out/Tell-win-x64-Setup.exe"; fi
echo "Inhalt portable.zip:"
unzip -Z1 "$out/Tell-win-x64-portable.zip" | sort
for entry in portable.flag current/tell.exe Update.exe; do
  unzip -Z1 "$out/Tell-win-x64-portable.zip" | tr '\\' '/' | grep -qx "$entry" && echo "ok   Zip enthält $entry" || { echo "FAIL $entry fehlt im Zip"; exit 1; }
done
if unzip -Z1 "$out/Tell-win-x64-portable.zip" | tr '\\' '/' | grep -Eq '(^|/)models/|\.onnx$'; then echo "FAIL Modell im schlanken Zip"; exit 1; fi
echo "ok   schlankes Zip ohne Modell"
for f in Tell-win-x64-Setup.exe Tell-win-x64-portable.zip; do
  size=$(stat -c %s "$out/$f")
  [ "$size" -le $((50 * 1024 * 1024)) ] && echo "ok   $f $((size / 1024)) KiB (Gate 50 MB)" || { echo "FAIL $f $size Bytes > 50 MB"; exit 1; }
done
# Größen-Gate RED: mit 0 MB Grenze muss package.ps1 abbrechen
gate=$(mktemp -d)
if pwsh -NoLogo -NoProfile -File packaging/package.ps1 -Exe "$lean_exe" -OutDir "$gate" -MaxSizeMB 0 >"$gate/log" 2>&1; then
  echo "FAIL Größen-Gate greift nicht"; exit 1
fi
grep -q "Größen-Gate" "$gate/log" && echo "ok   Größen-Gate bricht über der Grenze ab" || { echo "FAIL ${FUNCNAME:-smoke}: erwartete Ausgabe fehlt"; exit 1; }
echo "Update-Feed:"; ls "$out/updates"

echo "--- package.ps1 -BundleModel (Offline-Paket)"
offline=$(mktemp -d)
pwsh -NoLogo -NoProfile -File packaging/package.ps1 -Exe "$exe" -BundleModel -ModelDir "$model" -OutDir "$offline"
for f in Tell-win-x64-offline-Setup.exe Tell-win-x64-offline-portable.zip SHA256SUMS.txt; do
  [ -s "$offline/$f" ] && echo "ok   $f" || { echo "FAIL $f fehlt"; exit 1; }
done
unzip -Z1 "$offline/Tell-win-x64-offline-portable.zip" | tr '\\' '/' | grep -qx current/models/parakeet-tdt-0.6b-v3-int8/tokens.txt && echo "ok   Offline-Zip enthält das Modell" || { echo "FAIL ${FUNCNAME:-smoke}: erwartete Ausgabe fehlt"; exit 1; }
ls "$offline/updates" | grep -q 'releases.win-offline.json' && echo "ok   eigener Update-Kanal win-offline" || { echo "FAIL Kanal win-offline fehlt: $(ls "$offline/updates")"; exit 1; }
[ ! -e "$offline/winget" ] && echo "ok   kein WinGet-Manifest für das Offline-Paket"
echo "WinGet-Manifest:"; grep -E 'PackageVersion|Scope|InstallerSha256|ElevationRequirement|InstallerUrl' "$out/winget/LucaSchweigmann.Tell.installer.yaml"
! grep -rq '{{' "$out/winget" && echo "ok   keine offenen Platzhalter"

if ! command -v wine >/dev/null || ! command -v Xvfb >/dev/null; then
  echo "PACKAGE SMOKE OK (ohne Velopack-Lebenszyklus: wine fehlt)"
  exit 0
fi
echo "--- Velopack-Lebenszyklus unter Wine (Prüfbau): installieren, umziehen, aktualisieren, deinstallieren"
cur=$(mktemp -d); next=$(mktemp -d)
pwsh -NoLogo -NoProfile -File packaging/package.ps1 -Exe "$testexe" -OutDir "$cur" -SkipDownloaderCheck >/dev/null
pwsh -NoLogo -NoProfile -File packaging/package.ps1 -Exe "$testexe" -OutDir "$next" -Version 9.9.9 -SkipDownloaderCheck >/dev/null
export LC_ALL=C.UTF-8 WINEDEBUG=-all WINEPREFIX="$(mktemp -d)/prefix"
Xvfb :96 -screen 0 1280x800x24 >/dev/null 2>&1 &
xvfb=$!
trap 'kill $xvfb 2>/dev/null || true; wineserver -k 2>/dev/null || true' EXIT
export DISPLAY=:96
sleep 1
wineboot -i >/dev/null 2>&1 || true
check() { if [ "$2" = "$3" ]; then echo "ok   $1: $2"; else echo "FAIL $1: erwartet <$3>, bekommen <$2>"; exit 1; fi; }
selftest() { timeout 90 wine "$1" win-selftest --json 2>/dev/null | tr -d '\r' | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d["mode"], [c["detail"] for c in d["checks"] if c["name"]=="package"][0], sep="|")'; }

timeout 180 wine "$cur/Tell-win-x64-Setup.exe" --silent >/dev/null 2>&1
sleep 3; wineserver -k || true; sleep 1
inst=$(find "$WINEPREFIX/drive_c/users" -maxdepth 6 -ipath '*AppData/Local/Tell' | head -n 1)
[ -x "$inst/current/tell.exe" ] && echo "ok   Setup.exe --silent installiert nach AppData/Local/Tell"
version=$(grep -oE '^version\s*=\s*"[^"]+"' Cargo.toml | head -n 1 | cut -d'"' -f2)
check "installierte Fassung" "$(selftest "$inst/current/tell.exe")" "installed|Velopack-Paket $version"
check "Uninstall-Eintrag in HKCU" "$(grep -c 'Uninstall\\\\Tell\]' "$WINEPREFIX/user.reg")" "1"
check "kein Eintrag in HKLM" "$(grep -ci 'Uninstall\\\\Tell\]' "$WINEPREFIX/system.reg" || true)" "0"
# Eine Aufnahme, wie ältere Versionen sie im Programmordner ablegten, und eine der neuen Fassung im Datenordner: beide müssen
# Umzug, Update und Deinstallation byte-gleich überstehen.
data=$(dirname "$inst")/TellData
old=data/recordings/rec-20250101-120000-a1b2c3d4.wav new=data/recordings/rec-20261204-120000-b5c6d7e8.wav
mkdir -p "$inst/data/recordings" "$data/data/recordings"
printf 'RIFF alt %s' "$RANDOM" > "$inst/$old"
printf 'RIFF neu %s' "$RANDOM" > "$data/$new"
want_old=$(sha256sum < "$inst/$old"); want_new=$(sha256sum < "$data/$new")
timeout 90 wine "$inst/current/tell.exe" status --json >/dev/null 2>&1 || { echo "FAIL tell status nach dem Anlegen alter Daten"; exit 1; }
check "Umzug: alte Aufnahme in TellData" "$(sha256sum < "$data/$old")" "$want_old"
[ ! -e "$inst/data" ] && echo "ok   Programmordner ohne Daten"
# Nur der Prüfbau nimmt eine Quelle an, und nur für diesen Aufruf.
update=$(timeout 180 wine "$inst/current/tell.exe" win-update --feed "$(winepath -w "$next/updates" 2>/dev/null)" 2>/dev/null | tr -d '\r')
check "win-update lädt die neue Version" "$(python3 -c 'import sys,json; d=json.loads(sys.argv[1]); print(d["state"], d["version"])' "$update")" "downloaded 9.9.9"
# Der nächste Start spielt das Paket ein und startet neu.
timeout 90 wine "$inst/current/tell.exe" win-selftest --json >/dev/null 2>&1 || true
sleep 15; wineserver -k || true; sleep 1
check "nach dem Neustart" "$(selftest "$inst/current/tell.exe")" "installed|Velopack-Paket 9.9.9"
timeout 120 wine "$inst/Update.exe" --uninstall --silent >/dev/null 2>&1 || true
sleep 6
[ ! -e "$inst/current/tell.exe" ] && echo "ok   Deinstallation entfernt Tell"
[ -d "$data" ] && echo "ok   Daten bleiben nach der Deinstallation ($(basename "$data"))" || { echo "FAIL Datenordner nach der Deinstallation weg"; exit 1; }
check "alte Aufnahme nach der Deinstallation" "$(sha256sum < "$data/$old")" "$want_old"
check "neue Aufnahme nach der Deinstallation" "$(sha256sum < "$data/$new")" "$want_new"
if [ -n "${BOAT_OUT:-}" ]; then mkdir -p "$BOAT_OUT/dist" && cp -r "$out/SHA256SUMS.txt" "$out/winget" "$BOAT_OUT/dist/"; fi
echo "PACKAGE SMOKE OK"
