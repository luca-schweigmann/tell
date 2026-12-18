#!/bin/bash
# Nur lokale SwiftPM-Tests aus vorhandenem Build. Kein Start der App und kein Modellabruf.
# Vorher im app-Ordner mit vorhandenem Paketcache: swift build --build-tests --skip-update --disable-automatic-resolution
set -euo pipefail
cd "$(dirname "$0")/.."
products="$(swift build --show-bin-path)"
bundle="$products/SuperWisprTests.xctest"
[[ -d "$bundle" ]] || { echo "Lokaler Testbuild fehlt." >&2; exit 1; }
runner=$(xcrun --find xctest)
base=$(mktemp -d "$PWD/.build/echo-probe.XXXXXX")
mkdir -p "$base"/{profile,tmp,home}
classes=(
    RapidDictationTests FirstSentenceTests NativeEchoTests HandoffTests InterruptedDictationTests
    RecoveryRenderTests T3RecoveryTests T3SelfTestIsolationTests
)
# Optional: nur isolierte Kopien der sechs synthetischen v3-Beispiele und des
# vorhandenen Parakeet-Ultra-Benchmarkmodells. Nie beim gewöhnlichen Prüflauf laden.
launcher=(env)
fixture=""
if [[ $# != 0 ]]; then
    [[ $# == 2 && $1 == --synthetic-v3 && $2 == "$PWD"/.build/rapid-voice.* && -d $2/parakeet-ultra ]] || exit 2
    fixture="$2"
    [[ "$(dirname "$fixture")" == "$PWD/.build" && ! -L "$fixture" ]] || exit 2
    [[ -z "$(find "$fixture" -type l -print -quit)" ]] || exit 2
    # Je Stimme die drei kürzesten Sätze (Zeichenzahl, Reihenfolge des v3-Manifests
    # bei Gleichstand), je WAV gefolgt vom unveränderten spoken-Text ohne Zeilenumbruch.
    checksum=$(cd "$fixture" && cat {0,1,2,3,4,5}.{wav,reference} | shasum -a 256)
    [[ "$checksum" == "6046efda60982c31742d4e9bed55ce36f2c87dc3b79b6ef7c72f3267bd538d98  -" ]] || exit 2
    classes=(RapidVoiceProbe)
    launcher=(voice-mlrun env)
fi
selected=$(IFS=,; echo "${classes[*]/#/SuperWisprTests.}")
policy='(version 1)(allow default)
(deny network-outbound (remote ip "*:*"))
(deny file-read* file-write* (regex #"/\.t3/userdata(/|$)") (regex #"/Library/Application Support/SuperWispr(/|$)") (regex #"/Library/Application Support/FluidAudio(/|$)"))'
if ! "${launcher[@]}" -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$base/profile" CFFIXED_USER_HOME="$base/profile" \
    TMPDIR="$base/tmp/" SUPERWISPR_HOME="$base/home" TELL_DEFAULTS_SUITE="test.dictation.$(uuidgen)" \
    TELL_RAPID_FIXTURE="$fixture" TELL_REPO_ROOT="$PWD/.." TELL_OUTPUT="$base/renders" \
    sandbox-exec -p "$policy" /usr/bin/env DYLD_FRAMEWORK_PATH="$products" \
    "$runner" -XCTest "$selected" "$bundle" 2>&1 | awk '
    /^RAPID_TRIAL [0-9]+ RAPID_REFERENCE [0-9]+ RAPID_SPOKEN [0-9]+ RAPID_START [0-9]+ RAPID_SAME [0-9]+ RAPID_OVERLAP [0-9]+$/ { print > "/dev/stderr" }
    /T3_SENTINEL/ { leaked = 1 }
    / skipped / { skipped = 1 }
    /Test Suite .* passed/ { print $3 }
    /Executed [1-9][0-9]* tests?, with 0 failures/ { count = $2 }
    END {
        if (leaked || skipped || !count) exit 1
        print count
    }
' >"$base/result"; then
    echo "Fehler, übersprungene Prüfung oder Marker in der Ausgabe." >&2
    exit 1
fi
for name in "${classes[@]}"; do
    grep -Eq "^'([A-Za-z.]+\\.)?$name'$" "$base/result" || { echo "$name fehlt." >&2; exit 1; }
done
echo "$(tail -1 "$base/result") Prüfung(en) bestanden."
if [[ -z "$fixture" ]]; then echo "Ansichten unter ${base#"$PWD/"}/renders"; fi
