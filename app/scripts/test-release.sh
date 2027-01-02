#!/bin/bash
# All package tests, then the sandboxed capture and offscreen cases requiring a private profile.
set -euo pipefail
cd "$(dirname "$0")/.."
# Leerer Datenordner je Lauf. Ohne ihn weicht TellHome selbst in einen Temp-Ordner aus, nie in den echten.
SUPERWISPR_HOME="$(mktemp -d)"
export SUPERWISPR_HOME
trap 'rm -rf "$SUPERWISPR_HOME"' EXIT
(cd ../TellCore && swift test)
swift test
bash scripts/test-dictation-isolated.sh
swift build --package-path ../TellCore --product tell-meetings
bash ../scripts/test-meeting-privacy.sh
bin="$(swift build --show-bin-path)/SuperWispr"
TMPDIR="$SUPERWISPR_HOME" scripts/webhook-e2e.sh --binary "$bin"
"$bin" --meeting-video-e2e-probe "$SUPERWISPR_HOME/video"
# Echte Klicks in der Wegwerf-VM des Apple Lab: Dock und Fenster, Korrigieren, Sicherung, Beenden.
if [ -d "$HOME/.local/share/apple-lab" ]; then
  for way in wege dock; do scripts/vm/tell-vm.py "$way" --out ".build/vm/$way"; done
else
  echo "Release nicht geprüft: Apple Lab für die Klickwege fehlt." >&2
  exit 2
fi
echo "Vor jeder Installation zusätzlich: voice-mlrun bash bench/real/long-gate.sh <Tell.app> <label> (Parakeet und Cohere, Abdeckung ≥ 0,9)"
