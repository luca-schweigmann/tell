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
# Echte Klicks in der Wegwerf-VM des Apple Lab: Dock und Fenster, Korrigieren, Sicherung, Beenden.
if [ -d "$HOME/.local/share/apple-lab" ]; then
  for way in wege dock; do scripts/vm/tell-vm.py "$way" --out ".build/vm/$way"; done
else
  echo "HINWEIS: kein Apple Lab auf diesem Rechner, die Klickwege liefen nicht." >&2
fi
echo "Vor jeder Installation zusätzlich: voice-mlrun bash bench/real/long-gate.sh <Tell.app> <label> (Parakeet und Cohere, Abdeckung ≥ 0,9)"
