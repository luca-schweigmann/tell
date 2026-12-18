#!/bin/sh
# Strip third-party bundles and resources that Tell never uses from the built product.
#
# Runs as a post-build phase on TellIOS and TellKeyboard so it sees the final app/appex
# bundle contents, including the embedded keyboard extension from the app phase.
# FluidAudio 0.18.6 links its LuxTts G2P text-to-speech resources (~1 MB) as a SwiftPM
# resource bundle even though Tell only uses ASR/VAD. Never remove ASR/VAD resources.

set -eu

if [ -z "${TARGET_BUILD_DIR:-}" ] || [ -z "${UNLOCALIZED_RESOURCES_FOLDER_PATH:-}" ]; then
    echo "strip-unused-bundles: missing Xcode build directory variables" >&2
    exit 1
fi

resources="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}"
[ -d "$resources" ] || exit 0

strip_path() {
    if [ -e "$1" ]; then
        echo "strip-unused-bundles: removing ${1#"${TARGET_BUILD_DIR}/"}"
        rm -rf "$1"
    fi
}

strip_product() {
    product="$1"
    [ -d "$product" ] || return 0

    # SwiftPM names the LuxTts resource target bundle FluidAudio_LuxTtsG2pResources.bundle.
    # Some package layouts also ship a LuxTts*.bundle directly; remove those whole bundles.
    # Frameworks (TellShared) may hold the package resources at their root or in Resources/.
    for bundle in "$product"/FluidAudio_*LuxTts*.bundle "$product"/LuxTts*.bundle \
                  "$product"/Resources/FluidAudio_*LuxTts*.bundle "$product"/Resources/LuxTts*.bundle; do
        strip_path "$bundle"
    done

    # Older/other SwiftPM layouts place TTS resources inside FluidAudio_FluidAudio.bundle.
    # Never drop that bundle wholesale because it may also hold ASR/VAD assets; only remove
    # LuxTts* entries, and remove the bundle itself if nothing but Info.plist remains.
    for bundle in "$product"/FluidAudio_FluidAudio.bundle "$product"/FluidAudio.bundle \
                  "$product"/Resources/FluidAudio_FluidAudio.bundle "$product"/Resources/FluidAudio.bundle; do
        [ -d "$bundle" ] || continue
        if [ -n "$(find "$bundle" -iname '*luxtts*' -print | head -n 1)" ]; then
            echo "strip-unused-bundles: removing LuxTts resources from ${bundle#"${TARGET_BUILD_DIR}/"}"
            find "$bundle" -iname '*luxtts*' -prune -exec rm -rf {} +
            if [ -z "$(find "$bundle" -type f ! -name Info.plist -print | head -n 1)" ]; then
                strip_path "$bundle"
            fi
        fi
    done
}

strip_product "$resources"
for framework in "$resources"/Frameworks/*.framework; do
    strip_product "$framework"
done
for appex in "$resources"/PlugIns/*.appex; do
    strip_product "$appex"
    for framework in "$appex"/Frameworks/*.framework; do
        strip_product "$framework"
    done
done

# Fail the build if a known LuxTts resource survived in this product. A hosted test bundle
# (PlugIns/*.xctest, left by an earlier test build) never ships, so it is not checked.
leftovers() {
    find "$resources" -path '*/PlugIns/*.xctest' -prune -o -iname '*luxtts*' -print
}
if [ -n "$(leftovers | head -n 1)" ]; then
    echo "strip-unused-bundles: LuxTts resources still present in $resources" >&2
    leftovers >&2
    exit 1
fi
