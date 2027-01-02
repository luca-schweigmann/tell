#!/bin/zsh
# The real Tell keyboard on the lab iPhone, one call: TellKeyboardDeviceTests with test sound only.
#
#   keyboard-on-iphone.sh [--fast|--skip-preflight] [--full-preflight] [test ...]
#                         all of them without names
#
#   --fast, --skip-preflight   skip the keyboard/Full Access preflight (test39) without asking
#   --full-preflight           always run test39, even when this exact install was verified
#
# Without either flag, test39 is cached per installed app path and source fingerprint: once it
# passed for the Tell that is still installed (recorded in $STATE and $STATE.preflight), the
# next run skips it and says "Tell keyboard already verified for this install". It runs again
# after any reinstall, new build, changed settings or with --full-preflight.
#
# Needs Tell in the iPhone's keyboard list with Full Access. It never switches either on: it looks
# first, with the Tell that is there, and says what is missing. Settings are put back at the end.
#
# Bluetooth is off on the iPhone from before the first start until the end, and back on after an
# abort too: Tell taking the microphone pulls someone's headphones over, and test sound must never
# reach them. If it can't be turned off for certain, nothing starts. Tell is quit at the end.
#
# Installs Tell at most once, and only when this build isn't on the iPhone already
# (tell-on-iphone.sh, which refuses five hours after an earlier install).
set -u
source "${0:A:h}/../../private/ios-lab.env" || exit 2   # IPHONE=<udid>, LAB=<folder for builds and reports>
DEVICE="$IPHONE"; HOST=app.usetell.TellQAHost; GROUP=group.app.usetell.tell
BUILD="$LAB/builds/keyboard-on-iphone"
STATE="$LAB/builds/keyboard-on-iphone.installed"; PREFLIGHT="$STATE.preflight"
WAS_ON="$LAB/builds/keyboard-on-iphone.bluetooth-was-on"
# The per-test device lease is released between groups. Serialize the whole
# sequence too, or a second runner can restore Bluetooth under the first one.
RUN_LOCK="$LAB/builds/keyboard-on-iphone.lock"
zmodload zsh/system && touch "$RUN_LOCK" && zsystem flock -t 0 -f run_fd "$RUN_LOCK" || {
  echo "STOP: cannot reserve the keyboard test runner"; exit 3
}
OUT=$(mktemp -d); export IOS_LAB_OWNER=tell-keyboard-on-iphone
SETTINGS=(experiments.fullKeyboard settings.dictationBarAutoStart settings.liveDictationTyping settings.liveDictationPreview settings.warmDuration)
cd "${0:A:h}/.."
FORCE_SKIP_PREFLIGHT=0
FULL_PREFLIGHT=0
TESTS=()
for arg in "$@"; do
  case "$arg" in
    --fast|--skip-preflight) FORCE_SKIP_PREFLIGHT=1 ;;
    --full-preflight) FULL_PREFLIGHT=1 ;;
    --*) echo "STOP: unknown option $arg"; exit 2 ;;
    *) TESTS+=("$arg") ;;
  esac
done
if (( FORCE_SKIP_PREFLIGHT && FULL_PREFLIGHT )); then
  echo "STOP: --skip-preflight and --full-preflight conflict"; exit 2
fi
GROUPS_OF_TESTS=(
  "test43_FullKeyboardOrDictationBar test40_QuietSpeechKeepsEveryWord test41_TooQuietSaysSo test42_SilenceSaysNothing"
  "test47_WarmDictationUnderLoadKeepsItsLength test44_AutoStartStartsTheDictationBar test45_LiveWordsReplaceTheKeysAndGoInOnceAfterDone"
  "test46_ColdStartOverMusicAlwaysComesBack test52_WarmDictationKeepsMusicPlaying"
  "test49_InstantStartShowsAndExpiresWithoutAnotherTap test51_SecondDictationReusesMicrophoneAndHoldsAgain"
)
(( ${#TESTS[@]} )) && GROUPS_OF_TESTS=("${TESTS[@]}")

TOKEN=""
lock() {
  local answer
  for _ in {1..160}; do
    answer=$(ios-lab lock-acquire --ttl 600 --wait 60 "$IOS_LAB_OWNER" 2>/dev/null) &&
      TOKEN=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["token"])' "$answer" 2>/dev/null) && [[ -n "$TOKEN" ]] && { export IOS_LAB_LOCK_TOKEN=$TOKEN; return; }
    sleep 15
  done
  echo "STOP: the iPhone stayed busy"; exit 3
}
unlock() { [[ -n "$TOKEN" ]] && ios-lab lock-release "$TOKEN" >/dev/null; TOKEN=""; unset IOS_LAB_LOCK_TOKEN; }
read_settings() {
  xcrun devicectl device copy from --device $DEVICE --domain-type appGroupDataContainer --domain-identifier $GROUP \
    --source Library/Preferences/$GROUP.plist --destination "$1" >/dev/null 2>&1 && [[ -s "$1" ]]
}

# Runs these tests and prints each result. Sets $result to the report.
run_tests() {
  local only=() code=0
  setopt localoptions pipefail
  for test in ${=1}; do only+=(--only TellQAHostUITests/TellKeyboardDeviceTests/$test); done
  touch "$OUT/start"; : > "$OUT/group.txt"
  nice -n 10 ~/.local/bin/apple-test TellIOS.xcodeproj TellQAHost --purpose hardware $only --wait 600 > "$OUT/test.log" 2>&1 || code=1
  result=$(find "$LAB" -maxdepth 2 -name '*.xcresult' -newer "$OUT/start" -path '*/phone-*' -print0 2>/dev/null | xargs -0 ls -td 2>/dev/null |
    while read -r r; do xcrun xcresulttool get test-results tests --path "$r" --compact 2>/dev/null | grep -q TellKeyboardDeviceTests && { echo "$r"; break; }; done)
  [[ -n "$result" ]] || { tail -5 "$OUT/test.log"; return 1; }
  xcrun xcresulttool get test-results tests --path "$result" --compact | python3 -c '
import json, sys
expected = set(sys.argv[1].split())
passed = set()
def walk(node):
    if node.get("nodeType") == "Test Case":
        print(node.get("result"), node["name"], node.get("duration", ""))
        if node.get("result") == "Passed":
            passed.add(node["name"].removesuffix("()"))
    if node.get("nodeType") == "Failure Message": print("   ", node["name"][:400])
    for child in node.get("children", []): walk(child)
for node in json.load(sys.stdin)["testNodes"]: walk(node)
if expected - passed:
    sys.exit("Not passed: " + ", ".join(sorted(expected - passed)))' "$1" | tee "$OUT/group.txt" || code=1
  return $code
}

# The file stays until Bluetooth is on again, so the next run makes up for one that was killed.
bluetooth_back() (
  trap - INT TERM HUP
  [[ -f "$WAS_ON" ]] || { unlock; exit 0; }
  [[ -n "$TOKEN" ]] || lock
  for app in app.usetell.Tell $HOST; do scripts/iphone-bluetooth.py quit $app || echo "STILL RUNNING on the iPhone: $app"; done
  echo "Bluetooth during the tests: $(scripts/iphone-bluetooth.py state)"
  scripts/iphone-bluetooth.py on && rm "$WAS_ON" || echo "TURN BLUETOOTH ON AGAIN on the iPhone"
  unlock
)
exec 3>&1; trap 'bluetooth_back >&3 2>&3' EXIT   # an abort lands in here while stdout is redirected
trap 'exit 130' INT TERM HUP
lock
case "$(scripts/iphone-bluetooth.py state)" in
  on) touch "$WAS_ON" && scripts/iphone-bluetooth.py off || { echo "STOP: no tests while Bluetooth is on"; exit 8; } ;;
  off) ;;
  *) echo "STOP: can't tell whether Bluetooth is off"; exit 8 ;;
esac
unlock

# What Tell is built from. Not the built app's signature: that one is new with every build.
# The Studio can run from a source snapshot without .git. Fingerprint actual
# build inputs there too; a failed git pipeline used to hash an empty list.
THIS=$(python3 - <<'PYTHON'
import hashlib, pathlib
digest = hashlib.sha256()
for root in ("HEXActivity", "HEXKeyboard", "HEXMobile", "HEXShared", "TellShared", "HEXWidgets",
             "TellIOS.xcodeproj", "Signing.xcconfig", "../TellCore/Sources", "../TellCore/Package.swift",
             "../app/Sources/SuperWispr/TellMark.swift"):
    base = pathlib.Path(root)
    if not base.exists():
        raise SystemExit(f"Missing build input: {root}")
    files = sorted(base.rglob("*")) if base.is_dir() else [base]
    for path in files:
        if path.is_file() and "xcuserdata" not in path.parts and path.name != ".DS_Store":
            digest.update(str(path).encode() + b"\0")
            digest.update(hashlib.sha256(path.read_bytes()).digest())
print(digest.hexdigest())
PYTHON
) || exit 4

lock
read_settings "$OUT/before.plist" || { unlock; echo "STOP: the settings can't be read, so they couldn't be put back"; exit 4; }
# The install's path on the iPhone changes with every install by anyone, so it proves this one is still there.
installed_path() {
  xcrun devicectl device info apps --device $DEVICE --bundle-id app.usetell.Tell -j "$OUT/apps.json" >/dev/null 2>&1
  python3 -c 'import json,sys; a=json.load(open(sys.argv[1]))["result"]["apps"]; print(a[0]["url"] if a else "")' "$OUT/apps.json" 2>/dev/null
}
current=$(installed_path)
skip_preflight=0
if (( FORCE_SKIP_PREFLIGHT )); then
  skip_preflight=1
  echo "Skipping Tell keyboard preflight (--skip-preflight)"
elif (( ! FULL_PREFLIGHT )) && [[ -n "$current" ]] &&
     [[ "$(cat "$STATE" 2>/dev/null)" == "$THIS $current" ]] &&
     [[ "$(cat "$PREFLIGHT" 2>/dev/null)" == "$THIS $current" ]]; then
  skip_preflight=1
  echo "Tell keyboard already verified for this install"
fi
unlock

if (( ! skip_preflight )); then
  echo "Looking for the Tell keyboard"
  if ! run_tests test39_KeyboardIsOnWithFullAccess > "$OUT/look.txt"; then
    missing=$(grep -oE 'Missing: .*' "$OUT/look.txt" | head -1)
    if [[ -n "$missing" ]]; then echo "STOP: $missing"; else echo "STOP: couldn't look"; cat "$OUT/look.txt"; fi
    exit 7
  fi
  # Only an unchanged install's verified keyboard is remembered for the next run.
  if [[ -n "$current" && "$(cat "$STATE" 2>/dev/null)" == "$THIS $current" ]]; then
    printf '%s %s\n' "$THIS" "$current" > "$PREFLIGHT"
  fi
fi

if [[ -n "$current" && "$(cat "$STATE" 2>/dev/null)" == "$THIS $current" ]]; then
  echo "This Tell is already on the iPhone"
else
  echo "Building Tell"
  nice -n 10 xcodebuild -project TellIOS.xcodeproj -scheme TellIOS -configuration Debug -destination generic/platform=iOS \
    -derivedDataPath "$BUILD" build -quiet > "$OUT/build.log" 2>&1 || { grep error: "$OUT/build.log" | sort -u | head -5; exit 1; }
  APP="$BUILD/Build/Products/Debug-iphoneos/Tell.app"
  lock
  scripts/tell-on-iphone.sh $DEVICE install "$APP" > "$OUT/install.log" 2>&1 || { unlock; tail -5 "$OUT/install.log"; exit 5; }
  current=$(installed_path)
  echo "$THIS $current" > "$STATE"; rm -f "$PREFLIGHT"; echo "Installed Tell at $(date +%H:%M:%S)"
fi
unlock

# An interrupted preview test could leave both switches set.
restore_settings() (
trap '' INT TERM HUP
[[ -n "$TOKEN" ]] || lock
back=(); while IFS= read -r line; do back+=(--qa-set "$line"); done < <(python3 - "$OUT/before.plist" $SETTINGS <<'P'
import plistlib, sys
values = plistlib.load(open(sys.argv[1], "rb"))
for key in sys.argv[2:]:
    value = values.get(key, "")
    print(f"{key}={str(value).lower() if isinstance(value, bool) else value}")
P
)
# A launch can come to nothing, so it counts only once the settings read back as they were.
restored=0
for _ in 1 2 3; do
  xcrun devicectl device process launch --terminate-existing --device $DEVICE $HOST --qa-note $back >/dev/null 2>&1; sleep 8
  read_settings "$OUT/after.plist" && python3 - "$OUT/before.plist" "$OUT/after.plist" $SETTINGS <<'P' && { restored=1; break; }
import plistlib, sys
before, after = (plistlib.load(open(path, "rb")) for path in sys.argv[1:3])
left = [key for key in sys.argv[3:] if before.get(key) != after.get(key)]
print("NOT put back:" if left else "Settings are as before", *left)
sys.exit(bool(left))
P
done
unlock
(( restored )) || { echo "STOP: could not verify restored settings"; return 4; }
)
trap 'restore_settings >&3 2>&3; bluetooth_back >&3 2>&3' EXIT

failed=0
for group in "${GROUPS_OF_TESTS[@]}"; do
  run_tests "$group" || failed=1
  for test in ${=group}; do
    [[ -n "$result" ]] && xcrun xcresulttool get test-results activities --path "$result" --test-id "TellKeyboardDeviceTests/$test()" 2>/dev/null | grep -oE '(PEGEL|LÄNGE|FOLGEDIKTAT|MUSIK)[^"]*'
  done
done

restore_settings
restore_code=$?
trap 'bluetooth_back >&3 2>&3' EXIT
(( restore_code == 0 )) || exit 4
(( failed )) && { echo "FAIL"; exit 1; }
echo "PASS"
