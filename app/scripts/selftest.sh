#!/usr/bin/env bash
# Builds the macOS app (debug) and runs its headless selftest.
#   app/scripts/selftest.sh                 # all checks except the Neural Engine model checks
#   app/scripts/selftest.sh --with-models   # include model checks (downloads/loads the speech model)
# Exit code 0 only if every check passed. Never opens windows, never sends keystrokes or pastes to real apps.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build
BIN="$(swift build --show-bin-path)/SuperWispr"   # historic executable name, shipped as Tell.app
if [ "${1:-}" = "--with-models" ]; then
  exec "$BIN" --selftest
fi
exec "$BIN" --selftest --skip-models "$@"
