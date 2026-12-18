#!/usr/bin/env bash
# Proves that a finished build of Tell can't hear a test file instead of the microphone.
#
#   check-release-audio.sh <Release Tell.app> [<Debug Tell.app>]
#
# Looks through every file of the Release app for what `DebugAudioInput` leaves in a binary. With a
# Debug app as well it first checks that the search finds it there, so "nothing found" means something.
set -euo pipefail
export LC_ALL=C
MARKS=(DebugAudioInput qa-audio-input qa.audioInputReady "No test audio" "test audio file, no microphone")
[[ -d "${1:-}" ]] || { sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

hits() { local n=0 m; for m in "${MARKS[@]}"; do n=$((n + $(grep -rlaF -- "$m" "$1" | wc -l))); done; echo "$n"; }

if [[ -n "${2:-}" ]]; then
  for part in "$2" "$2/PlugIns/TellKeyboard.appex"; do
    [[ "$(hits "$part")" -gt 0 ]] || { echo "FAIL: the search finds nothing in the Debug build either: $part"; exit 1; }
  done
fi
found=0
for m in "${MARKS[@]}"; do
  if grep -rlaF -- "$m" "$1"; then echo "FAIL: \"$m\" is in the Release build"; found=1; fi
done
[[ $found -eq 0 ]] || exit 1
echo "PASS: no test audio input in $(basename "$1") ($(find "$1" -type f | wc -l | tr -d ' ') files)"
