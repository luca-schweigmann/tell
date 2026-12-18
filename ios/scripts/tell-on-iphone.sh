#!/bin/zsh
# Every install of Tell on a real iPhone goes through here, whoever does it.
#
#   tell-on-iphone.sh <device udid> check            is an install all right now?
#   tell-on-iphone.sh <device udid> record           one starts now by other means (xcodebuild test)
#   tell-on-iphone.sh <device udid> install <app>    check, record, install
#
# iOS looks for the keyboard again five hours after an install of Tell. Another install at that
# moment takes it off the list for good (docs/ios-tastatur-liste.md), so check refuses then.
set -u
setopt pipefail
source "${0:A:h}/../../private/ios-lab.env" || exit 2   # LAB=<folder for the list>
LOG="${TELL_INSTALLS:-$LAB/tell-iphone-installs.tsv}"
EARLY=17640 LATE=18480   # five hours, 6 minutes before to 8 after: an install can take minutes
DEVICE="${1:-}" ACTION="${2:-}"
[[ -n "$DEVICE" && "$ACTION" == (check|record|install) ]] || { sed -n '2,6p' "$0"; exit 2; }
[[ "$ACTION" != install || -d "${3:-}" ]] || { echo "STOP: no app at '${3:-}'"; exit 2; }

check() {
  [[ -f "$LOG" ]] || { echo "STOP: the list of installs is missing: $LOG"; return 6; }
  local now=${TELL_NOW:-$(date +%s)} free
  free=$(awk -F'\t' -v device="$DEVICE" -v now=$now -v early=$EARLY -v late=$LATE '
    $1 == device { at[++n] = $2 }
    END {
      free = now
      do { moved = 0; for (i in at) if (free > at[i] + early && free < at[i] + late) { free = at[i] + late; moved = 1 } } while (moved)
      print free
    }' "$LOG") || return 6
  (( free == now )) && return 0
  echo "STOP: Tell was installed five hours ago. Installing now can take its keyboard off the iPhone's list. Free again at $(date -r $((free + 59)) +%H:%M)."
  return 6
}
record() { printf '%s\t%s\t%s\n' "$DEVICE" "$(date +%s)" "$(date '+%Y-%m-%d %H:%M:%S')" >> "$LOG" || { echo "STOP: can't write $LOG"; return 6; } }

case "$ACTION" in
  check) check ;;
  record) record ;;
  install) check && record && timeout 400 xcrun devicectl device install app --device "$DEVICE" "$3" ;;
esac
