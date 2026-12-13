#!/bin/bash
# Öffentliches Tell-DMG: Release-Build → Hardened Runtime → DMG (Tell.app + /Applications) → SHA-256.
#
#   ./app/scripts/package-dmg.sh --dry-run    lokaler Test (Apple Development oder ad-hoc), kein Upload zu Apple
#   ./app/scripts/package-dmg.sh --notarize   Auslieferung (Developer ID, Notarisierung, Stapling, Gatekeeper-Prüfung)
#   --out-dir <ordner>                        Ziel (Standard: externe Platte …/e24/dist-dmg, sonst app/dist)
#   --no-sparkle                              ohne Update-Feed bauen (die App prüft dann nie auf Updates)
#
# Umgebung: NOTARY_PROFILE (Standard tell-notary), TELL_BUNDLE_ID (Standard app.usetell.Tell, Testlauf app.usetell.Tell.test),
# TELL_SPARKLE_PUBLIC_KEY (öffentlicher EdDSA-Schlüssel) oder als Datei TELL_SPARKLE_PUBLIC_KEY_FILE
# (Standard app/sparkle-public-key.txt). Pflicht bei --notarize, außer mit --no-sparkle.
# Fasst /Applications und LaunchAgents nie an. Runbook: docs/public-release.md
set -euo pipefail

APP_DIR="$(cd "$(dirname "$0")/.." && pwd)"
NOTARY_PROFILE="${NOTARY_PROFILE:-tell-notary}"
MODE=""
OUT_DIR=""
NO_SPARKLE=0
SPARKLE_FEED_URL="https://usetell.app/appcast.xml"

usage() { sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; }
die() { printf 'FEHLER: %s\n' "$@" >&2; exit 1; }
step() { printf '\n==> %s\n' "$1"; }

while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) [ -z "$MODE" ] || die "--dry-run und --notarize schließen sich aus"; MODE=dry ;;
        --notarize) [ -z "$MODE" ] || die "--dry-run und --notarize schließen sich aus"; MODE=notarize ;;
        --out-dir) [ $# -ge 2 ] || die "--out-dir braucht einen Ordner"; OUT_DIR="$2"; shift ;;
        --no-sparkle) NO_SPARKLE=1 ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; die "unbekannte Option: $1" ;;
    esac
    shift
done
[ -n "$MODE" ] || { usage >&2; die "--dry-run oder --notarize angeben"; }
# macOS bindet Freigaben an ID und Signatur: Die öffentliche ID gibt es nur mit Developer ID
if [ "$MODE" = notarize ]; then
    BUNDLE_ID="${TELL_BUNDLE_ID:-app.usetell.Tell}" APP_NAME=Tell
else
    BUNDLE_ID="${TELL_BUNDLE_ID:-app.usetell.Tell.test}" APP_NAME="Tell Test"
    [ "$BUNDLE_ID" != app.usetell.Tell ] || die "Testbuild mit der öffentlichen ID app.usetell.Tell ist gesperrt, er macht installierte Freigaben wirkungslos." \
        "  Fix: TELL_BUNDLE_ID weglassen (Standard app.usetell.Tell.test) oder --notarize nutzen"
fi

if [ -z "$OUT_DIR" ]; then
    # Anderer Zielordner (z. B. externe Platte) über TELL_RELEASE_DIR.
    OUT_DIR="${TELL_RELEASE_DIR:-$APP_DIR/dist}"
fi

identity() { security find-identity -v -p codesigning | awk -F'"' -v want="$1" 'index($2, want) == 1 {print $2; exit}'; }

# Alles prüfen, bevor gebaut oder hochgeladen wird
SPARKLE_KEY=""
if [ "$NO_SPARKLE" = 0 ]; then
    KEY_FILE="${TELL_SPARKLE_PUBLIC_KEY_FILE:-$APP_DIR/sparkle-public-key.txt}"
    SPARKLE_KEY="${TELL_SPARKLE_PUBLIC_KEY:-}"
    if [ -z "$SPARKLE_KEY" ]; then
        if [ -f "$KEY_FILE" ]; then
            SPARKLE_KEY="$(tr -d '[:space:]' < "$KEY_FILE")"
            [ -n "$SPARKLE_KEY" ] || die "Schlüsseldatei $KEY_FILE ist leer"
        elif [ -n "${TELL_SPARKLE_PUBLIC_KEY_FILE:-}" ]; then
            die "Schlüsseldatei $KEY_FILE nicht gefunden"
        fi
    fi
    if [ -n "$SPARKLE_KEY" ]; then
        # 32 Byte in Base64; Platzhalter wie REPLACE_ME fallen hier mit durch
        [[ "$SPARKLE_KEY" =~ ^[A-Za-z0-9+/]{43}=$ ]] && [[ "$SPARKLE_KEY" != *REPLACE* && "$SPARKLE_KEY" != *TODO* ]] \
            || die "SUPublicEDKey ungültig: erwartet den öffentlichen EdDSA-Schlüssel (44 Zeichen Base64, endet auf =)"
    elif [ "$MODE" = notarize ]; then
        die "SUPublicEDKey fehlt: ein ausgeliefertes Tell ohne ihn kann sich nie selbst updaten. Einmal einrichten:" \
            "  1) Schlüsselpaar erzeugen und öffentlichen Teil ablegen: docs/public-release.md, Abschnitt 1" \
            "  2) oder TELL_SPARKLE_PUBLIC_KEY=<öffentlicher Schlüssel> setzen" \
            "  Bewusst ohne Auto-Update: --no-sparkle"
    fi
fi

NOTARY_TOOL=""
SIGN_MODE="local"
TEAM_ID="${TELL_TEAM_ID:-}"
if [ -z "$TEAM_ID" ] && command -v security >/dev/null 2>&1; then
    TEAM_ID="$(security find-identity -v -p codesigning 2>/dev/null \
        | sed -nE 's/.*\(([A-Z0-9]{10})\)"$/\1/p' | head -n 1 || true)"
fi
if [ "$MODE" = notarize ]; then
    step "Preflight: Developer ID (lokal oder Apple Cloud-Managed) und Notarisierung (asc oder notarytool)"
    SIGN_ID="$(identity 'Developer ID Application:')"
    if [ -n "$SIGN_ID" ]; then
        SIGN_MODE="local"
        echo "Signatur lokal: $SIGN_ID"
    elif command -v xcodebuild >/dev/null 2>&1; then
        [ -n "$TEAM_ID" ] || die "TELL_TEAM_ID fehlt für Cloud-Managed Signing (Apple Developer Team-ID setzen)."
        SIGN_MODE="cloud"
        SIGN_ID="$(identity 'Apple Development:')"
        [ -n "$SIGN_ID" ] || SIGN_ID="-"
        echo "Signatur via Apple Cloud-Managed Developer ID (xcodebuild -exportArchive, Team $TEAM_ID)"
    else
        die "weder lokales Zertifikat „Developer ID Application“ noch xcodebuild für Cloud-Managed Signing verfügbar."
    fi
    if command -v asc >/dev/null 2>&1 && asc notarization list >/dev/null 2>&1; then
        NOTARY_TOOL="asc"
        echo "Notarisierung bereit via asc (App Store Connect API-Key aus System-Schlüsselbund)"
    elif xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
        NOTARY_TOOL="notarytool"
        echo "Notarisierung bereit via xcrun notarytool (Profil: $NOTARY_PROFILE)"
    else
        die "weder asc-Notarisierung noch notarytool-Profil „$NOTARY_PROFILE“ bereit. Einrichten:" \
            "  1) asc auth login  ODER" \
            "  2) xcrun notarytool store-credentials $NOTARY_PROFILE --apple-id <APPLE-ID> --team-id <TEAM-ID>"
    fi
else
    SIGN_ID="$(identity 'Apple Development:')"
    [ -n "$SIGN_ID" ] || SIGN_ID="-"
fi

mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
WORK="$(mktemp -d "$OUT_DIR/.work.XXXXXX")"
MNT_DIR=""
MNT=""
cleanup_work() {
    if [ -n "$MNT" ] && mount | grep -F " on $MNT " >/dev/null 2>&1; then
        hdiutil detach "$MNT" -quiet 2>/dev/null || hdiutil detach "$MNT" -force -quiet 2>/dev/null || return 0
    fi
    [ -n "$MNT_DIR" ] && rmdir "$MNT_DIR" 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup_work EXIT
# Mountpunkt immer auf der internen Platte: auf Volumes mit „Owners: Disabled“ (die externe Platte) verweigert
# hdiutil attach jeden Mountpunkt mit „Zugriff verweigert“
MNT_DIR="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/tell-dmg.XXXXXX")" && pwd -P)"   # physisch: mount zeigt /private/var/…

step "SwiftPM-Tests und isolierte Diktate"
"$APP_DIR/scripts/test-release.sh"

step "Release-Build"
"$APP_DIR/build-app.sh" --out "$WORK/build"
APP="$WORK/dmg/Tell.app"
mkdir -p "$WORK/dmg"
ditto "$WORK/build/Tell.app" "$APP"

plist() { /usr/libexec/PlistBuddy -c "$1" "$APP/Contents/Info.plist"; }
plist "Set :CFBundleIdentifier $BUNDLE_ID"
plist "Set :CFBundleName $APP_NAME"
plist "Set :CFBundleDisplayName $APP_NAME"
if [ -n "$SPARKLE_KEY" ]; then
    plist "Add :SUFeedURL string $SPARKLE_FEED_URL"
    plist "Add :SUPublicEDKey string $SPARKLE_KEY"
    plist "Add :SUEnableAutomaticChecks bool true"
    plist "Add :SUAllowsAutomaticUpdates bool true"
    UPDATES="Sparkle-Feed $SPARKLE_FEED_URL"
else
    UPDATES="aus (kein SUFeedURL, die App prüft nie auf Updates)"
fi
VERSION="$(plist 'Print :CFBundleShortVersionString')"
BUILD="$(plist 'Print :CFBundleVersion')"
ARCHS="$(lipo -archs "$APP/Contents/MacOS/Tell")"
[ "$ARCHS" = arm64 ] || die "erwartet arm64, gebaut: $ARCHS"
# Zero-Leak-Gate: kein Pfad des bauenden Macs (Home, Repo, externe Build-Platte) in einem ausgelieferten Binary
for bin in "$APP/Contents/MacOS/Tell" "$APP/Contents/Helpers/tell-mcp"; do
    for private_path in "$HOME/" "$(dirname "$APP_DIR")/" "/Volumes/"; do
        if LC_ALL=C grep -a -q -F -- "$private_path" "$bin"; then die "privater Pfad „$private_path“ in ${bin#"$APP/"}"; fi
    done
done

step "Signieren mit Hardened Runtime ($([ "$SIGN_MODE" = cloud ] && echo "Apple Cloud-Managed Developer ID" || ([ "$SIGN_ID" = - ] && echo ad-hoc || echo "${SIGN_ID%%:*}")))"
ENTITLEMENTS="$APP_DIR/Tell.entitlements"
if [ "$SIGN_ID" = - ] && [ "$SIGN_MODE" != cloud ]; then
    # nur lokaler Testlauf: ad-hoc hat keine Team-ID, Library Validation lehnt dann Sparkle.framework beim Start ab
    cp "$ENTITLEMENTS" "$WORK/adhoc.entitlements"
    ENTITLEMENTS="$WORK/adhoc.entitlements"
    /usr/libexec/PlistBuddy -c "Add :com.apple.security.cs.disable-library-validation bool true" "$ENTITLEMENTS"
fi
source "$APP_DIR/scripts/sign-inside-out.sh"
sign() {
    sign_inside_out "$APP" "$SIGN_ID" "$1" --options runtime --entitlements "$ENTITLEMENTS"
}
if [ "$SIGN_MODE" = cloud ]; then
    # Entitlements + Hardened Runtime vorab einbetten, danach übernimmt Xcode Cloud-Managed Developer ID alle Binaries & Frameworks
    sign --timestamp=none
    ARCHIVE="$WORK/Tell.xcarchive"
    mkdir -p "$ARCHIVE/Products/Applications"
    ditto "$APP" "$ARCHIVE/Products/Applications/Tell.app"
    cat > "$ARCHIVE/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>ApplicationProperties</key>
	<dict>
		<key>ApplicationPath</key>
		<string>Applications/Tell.app</string>
		<key>Architectures</key>
		<array><string>arm64</string></array>
		<key>CFBundleIdentifier</key>
		<string>$BUNDLE_ID</string>
		<key>CFBundleShortVersionString</key>
		<string>$VERSION</string>
		<key>CFBundleVersion</key>
		<string>$BUILD</string>
		<key>Team</key>
		<string>$TEAM_ID</string>
	</dict>
	<key>ArchiveVersion</key>
	<integer>2</integer>
	<key>Name</key>
	<string>Tell</string>
	<key>SchemeName</key>
	<string>Tell</string>
</dict>
</plist>
EOF
    cat > "$WORK/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key>
	<string>developer-id</string>
	<key>teamID</key>
	<string>$TEAM_ID</string>
	<key>signingStyle</key>
	<string>automatic</string>
</dict>
</plist>
EOF
    xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$WORK/cloud-export" \
        -exportOptionsPlist "$WORK/ExportOptions.plist" -allowProvisioningUpdates >/dev/null \
        || die "Cloud-Managed Developer-ID-Export fehlgeschlagen (Xcode-Account für Team $TEAM_ID prüfen)"
    rm -rf "$APP"
    ditto "$WORK/cloud-export/Tell.app" "$APP"
elif [ "$SIGN_ID" = - ]; then
    sign --timestamp=none
elif ! sign --timestamp; then
    [ "$MODE" = dry ] || die "Signieren mit sicherem Zeitstempel fehlgeschlagen"
    echo "Hinweis: Zeitstempel-Server nicht erreichbar, Testlauf ohne Zeitstempel" >&2
    sign --timestamp=none
fi
codesign --verify --deep --strict --verbose=2 "$APP"
if [ "$MODE" = notarize ]; then
    APP_DETAILS="$(codesign -dvv "$APP" 2>&1)"
    case "$APP_DETAILS" in *"Authority=Developer ID Application:"*) ;; *) die "App ist nicht mit Developer ID Application signiert" ;; esac
fi
# tell-CLI (D-014): relativer Symlink bleibt im Bundle (ditto erhält ihn) und zeigt aufs App-Binary
[ "$(readlink "$APP/Contents/Helpers/tell")" = ../MacOS/Tell ] || die "Symlink Contents/Helpers/tell -> ../MacOS/Tell fehlt"
# erst einlesen: „codesign | grep -q“ scheitert unter pipefail an der abgebrochenen Pipe
SIGNATURE="$(codesign -dv "$APP" 2>&1)"
case "$SIGNATURE" in *"flags="*"(runtime)"*|*"flags="*",runtime"*|*"runtime)"*) ;; *) die "Hardened Runtime fehlt in der Signatur" ;; esac
# jedes verschachtelte Teil einzeln: Hardened Runtime und dasselbe Team wie die App (sonst scheitert Library Validation)
team() { codesign -dvv "$1" 2>&1 | sed -n 's/^TeamIdentifier=//p'; }
APP_TEAM="$(team "$APP")"
SPARKLE_DIR="$APP/Contents/Frameworks/Sparkle.framework"
for part in "$SPARKLE_DIR"/Versions/B/XPCServices/*.xpc "$SPARKLE_DIR/Versions/B/Autoupdate" "$SPARKLE_DIR/Versions/B/Updater.app" "$SPARKLE_DIR"; do
    PART_SIGNATURE="$(codesign -dv "$part" 2>&1)"
    case "$PART_SIGNATURE" in *"runtime)"*) ;; *) die "Hardened Runtime fehlt: ${part#"$APP/"}" ;; esac
    [ "$(team "$part")" = "$APP_TEAM" ] || die "anderes Signatur-Team: ${part#"$APP/"}"
done
echo "Sparkle signiert wie die App (Team: $APP_TEAM)"

step "Start der signierten App"
python3 -I "$APP_DIR/scripts/smoke-app.py" "$APP"

# Notarisierung via asc (bevorzugt, nutzt bestehenden ASC-API-Key) oder xcrun notarytool
notarize() {
    local result="$WORK/notary.json" status id
    if [ "$NOTARY_TOOL" = asc ]; then
        asc notarization submit --file "$1" --wait --output json > "$result" \
            || { cat "$result" >&2; die "asc notarization submit fehlgeschlagen"; }
        status="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); a=d.get("data",d); print((a.get("attributes",a)).get("status",""))' "$result")"
        id="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); a=d.get("data",d); print(a.get("id",""))' "$result")"
        echo "Notarisierung (asc) $id: $status"
        if [ "$status" != Accepted ]; then
            [ -n "$id" ] && asc notarization log --id "$id" >&2 || true
            die "Apple hat $(basename "$1") nicht akzeptiert"
        fi
    else
        xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json > "$result" \
            || { cat "$result" >&2; die "notarytool submit fehlgeschlagen"; }
        status="$(plutil -extract status raw "$result")"
        id="$(plutil -extract id raw "$result")"
        echo "Notarisierung $id: $status"
        if [ "$status" != Accepted ]; then
            xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" >&2 || true
            die "Apple hat $(basename "$1") nicht akzeptiert"
        fi
    fi
}

if [ "$MODE" = notarize ]; then
    step "App notarisieren und stempeln (damit sie auch offline startet)"
    ditto -c -k --keepParent "$APP" "$WORK/Tell.zip"
    notarize "$WORK/Tell.zip"
    xcrun stapler staple "$APP"
fi

# Volume-Icon: Finder zeigt das Tell-Icon (Variante A) statt der weißen Platte. Custom-Icon-Flag am Volume-Wurzelordner:
# SetFile (Xcode-Tools), sonst FinderInfo direkt (kHasCustomIcon = 0x0400 in den Finder-Flags, Byte 8)
set_volume_icon() {
    local setfile=""
    if [ -x /usr/bin/SetFile ]; then setfile=/usr/bin/SetFile; else setfile="$(xcrun -f SetFile 2>/dev/null || true)"; fi
    if [ -n "$setfile" ] && "$setfile" -a C "$1" 2>/dev/null; then return 0; fi
    xattr -wx com.apple.FinderInfo "0000000000000000040000000000000000000000000000000000000000000000" "$1"
}

# Finder-Layout für das DMG-Fenster (640×400 pt Inhalt, Retina-Hintergrund, Tell.app links -> Programme rechts)
configure_dmg_window() {
    local mnt="$1"
    osascript <<APPLESCRIPT
tell application "Finder"
    set dmgFolder to (POSIX file "$mnt" as alias)
    set win to make new Finder window to dmgFolder
    delay 0.5
    set current view of win to icon view
    set toolbar visible of win to false
    set statusbar visible of win to false
    set bounds of win to {240, 180, 880, 608}
    set opts to icon view options of win
    set arrangement of opts to not arranged
    set icon size of opts to 104
    set text size of opts to 13
    set background picture of opts to (POSIX file "$mnt/.background/background.tiff" as alias)
    set position of item "Tell.app" of win to {176, 190}
    set position of item "Applications" of win to {464, 190}
    update dmgFolder without registering applications
    delay 1
    close win
end tell
APPLESCRIPT
}

step "DMG bauen (mit Custom-Installer-Fenster & Volume-Icon)"
ln -s /Applications "$WORK/dmg/Applications"
mkdir -p "$WORK/dmg/.background"
swift "$APP_DIR/scripts/make-dmg-bg.swift" "$WORK/bg-1x.png" "$WORK/bg-2x.png"
tiffutil -cathidpicheck "$WORK/bg-1x.png" "$WORK/bg-2x.png" -out "$WORK/dmg/.background/background.tiff" >/dev/null
NAME="Tell-$VERSION-arm64.dmg"
[ "$MODE" = notarize ] || NAME="Tell-$VERSION-arm64-dryrun.dmg"
DMG_MB="$(( $(du -sm "$WORK/dmg" | awk '{print $1}') + 24 ))"
hdiutil create -volname Tell -srcfolder "$WORK/dmg" -size "${DMG_MB}m" -fs HFS+ -format UDRW -ov -quiet "$WORK/rw.dmg"
# unter /Volumes/Tell* mounten (liegt auf interner Platte), damit Finder das .DS_Store zuverlässig schreibt
MNT="$(hdiutil attach "$WORK/rw.dmg" -readwrite -noverify -noautoopen | awk -F'\t' '/\/Volumes\//{print $NF}' | tail -n1)"
[ -n "$MNT" ] || die "rw.dmg ließ sich nicht mounten"
if ! configure_dmg_window "$MNT"; then
    echo "Hinweis: Finder-Layout konnte nicht per AppleScript gesetzt werden (headless?)" >&2
fi
# Volume-Icon erst NACH dem Finder-Layout setzen (Finder räumt es beim Fenster-Update sonst weg)
cp "$APP_DIR/Resources/AppIcon.icns" "$MNT/.VolumeIcon.icns"
if ! set_volume_icon "$MNT"; then hdiutil detach "$MNT" -quiet; die "Volume-Icon ließ sich nicht setzen"; fi
chflags hidden "$MNT/.VolumeIcon.icns" "$MNT/.background"
sync
sleep 1
hdiutil detach "$MNT" -quiet
MNT=""
hdiutil convert "$WORK/rw.dmg" -format UDZO -imagekey zlib-level=9 -ov -quiet -o "$WORK/$NAME"
rm -f "$WORK/rw.dmg"
hdiutil verify -quiet "$WORK/$NAME"

if [ "$MODE" = notarize ]; then
    step "DMG $([ "$SIGN_MODE" = local ] && echo 'signieren, ')notarisieren, stempeln"
    if [ "$SIGN_MODE" = local ]; then
        codesign --force --timestamp --sign "$SIGN_ID" "$WORK/$NAME"
    fi
    notarize "$WORK/$NAME"
    xcrun stapler staple "$WORK/$NAME"
    xcrun stapler validate "$WORK/$NAME"
    step "Gatekeeper-Prüfung"
    spctl --assess --type execute -vv "$APP"
    if [ "$SIGN_MODE" = local ]; then
        spctl --assess --type open --context context:primary-signature -vv "$WORK/$NAME"
    else
        echo "DMG notarisiert & gestempelt (Cloud-Managed Developer ID); App-Gatekeeper: Notarized Developer ID"
    fi
fi

mv -f "$WORK/$NAME" "$OUT_DIR/$NAME"
(cd "$OUT_DIR" && shasum -a 256 "$NAME" > "$NAME.sha256")

step "Fertig"
echo "DMG:     $OUT_DIR/$NAME"
echo "Version: $VERSION (Build $BUILD), $BUNDLE_ID"
echo "Updates: $UPDATES"
echo "Größe:   $(stat -f%z "$OUT_DIR/$NAME") Bytes"
echo "SHA-256: $(cut -d' ' -f1 "$OUT_DIR/$NAME.sha256")"
[ "$MODE" = notarize ] || echo "Testlauf: nicht notarisiert, NICHT weitergeben (Gatekeeper blockt auf fremden Macs)."
