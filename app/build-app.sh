#!/bin/bash
# Baut Tell.app (signiert; früher SuperWispr) nach app/dist/ und installiert nach /Applications.
# --no-install: nur bauen und signieren (app/dist), /Applications bleibt unberührt.
# --out <ordner>: Tell.app dorthin bauen (schließt --no-install ein; für scripts/package-dmg.sh).
# --force-dev-install: den privaten Build trotzdem nach /Applications legen, auch über ein öffentliches Tell.
#   Ohne das Flag verweigert das Script /Applications, sobald dort Tell mit app.usetell.Tell liegt: ein privater
#   Build (de.lucaschweigmann.superwispr, Apple Development) darüber kostet alle TCC-Freigaben.
# Build-Artefakte liegen auf der externen Platte, ohne sie im Standard-Ordner `.build`.
set -euo pipefail
cd "$(dirname "$0")"
INSTALL=1
FORCE_DEV_INSTALL=0
OUT="$PWD/dist"
while [ $# -gt 0 ]; do
    case "$1" in
        --no-install) INSTALL=0 ;;
        --force-dev-install) FORCE_DEV_INSTALL=1 ;;
        --out) [ $# -ge 2 ] || { echo "--out braucht einen Ordner" >&2; exit 2; }
               OUT="$2"; INSTALL=0; shift ;;
        *) echo "Unbekannte Option: $1 (erlaubt: --no-install, --out <ordner>, --force-dev-install)" >&2; exit 2 ;;
    esac
    shift
done
# Schutz vor Signaturwechsel: /Applications/Tell.app trägt die öffentliche Bundle-ID und Developer ID, TCC hängt daran
refuse_applications() {
    echo "FEHLER: $1" >&2
    echo "  /Applications/Tell.app muss app.usetell.Tell mit Developer ID behalten, sonst gehen Mikrofon-, Bedienungshilfen- und" >&2
    echo "  Bildschirm-Freigaben verloren. Öffentlichen Build mit scripts/package-dmg.sh bauen. Bewusst überschreiben: --force-dev-install" >&2
    exit 2
}
# physischer Pfad, ohne etwas anzulegen: Symlinks und ../ führen nicht an der Prüfung vorbei
physical() {
    local d="$1" rest=""
    case "$d" in /*) ;; *) d="$PWD/$d" ;; esac
    while [ ! -d "$d" ]; do rest="/$(basename "$d")$rest"; d="$(dirname "$d")"; done
    printf '%s%s\n' "$(cd "$d" && pwd -P)" "$rest"
}
OUT_REAL="$(physical "$OUT")"
if [ "$FORCE_DEV_INSTALL" = 0 ]; then
    case "$OUT_REAL/" in
        /Applications/*) refuse_applications "--out zeigt nach $OUT_REAL, dorthin baut der private Build nie." ;;
    esac
    PUBLIC_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' /Applications/Tell.app/Contents/Info.plist 2>/dev/null || true)"
    if [ "$INSTALL" = 1 ] && [ -n "$PUBLIC_ID" ] && [ "$PUBLIC_ID" != de.lucaschweigmann.superwispr ]; then
        refuse_applications "in /Applications liegt Tell mit $PUBLIC_ID, ein Install ersetzte es durch den privaten Build. Nur bauen: --no-install"
    fi
fi
# Ein externer Scratch-Pfad (z. B. andere Platte) kommt über TELL_BUILD_SCRATCH.
SCRATCH="${TELL_BUILD_SCRATCH:-$PWD/.build}"

swift build -c release --scratch-path "$SCRATCH"
BIN_DIR="$(swift build -c release --scratch-path "$SCRATCH" --show-bin-path)"
BIN="$BIN_DIR/SuperWispr"
SPARKLE="$BIN_DIR/Sparkle.framework"
[ -d "$SPARKLE" ] || SPARKLE="$SCRATCH/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
[ -d "$SPARKLE" ] || { echo "Sparkle.framework nicht gefunden (weder $BIN_DIR noch artifacts)" >&2; exit 1; }

APP="$OUT/Tell.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Licenses" "$APP/Contents/Frameworks"
cp "$BIN" "$APP/Contents/MacOS/Tell"
# tell-mcp (D-006): der MCP-Server für den eigenen Agenten reist im Bundle mit, „Agent & API“ trägt diesen Pfad ein
MCP_SCRATCH="$SCRATCH/tellcore"
(cd ../TellCore && swift build -c release --product tell-mcp --scratch-path "$MCP_SCRATCH")
mkdir -p "$APP/Contents/Helpers"
cp "$(cd ../TellCore && swift build -c release --scratch-path "$MCP_SCRATCH" --show-bin-path)/tell-mcp" "$APP/Contents/Helpers/tell-mcp"
# tell-CLI (D-014): relativer Symlink aufs App-Binary. Nicht `Contents/MacOS/tell`: auf APFS ohne Groß/Klein-Unterscheidung
# ist das dieselbe Datei wie `Tell`. `~/.local/bin/tell` zeigt hierher (Einstellungen > Datenschutz > tell-CLI).
ln -s ../MacOS/Tell "$APP/Contents/Helpers/tell"
[ "$(readlink "$APP/Contents/Helpers/tell")" = ../MacOS/Tell ] || { echo "Symlink Contents/Helpers/tell fehlt" >&2; exit 1; }
ditto "$SPARKLE" "$APP/Contents/Frameworks/Sparkle.framework"
# Lizenztexte reisen mit jeder Kopie mit
cp "$SCRATCH/checkouts/Sparkle/LICENSE" "$APP/Contents/Resources/Licenses/Sparkle-LICENSE.txt"
cp "$SCRATCH/checkouts/FluidAudio/LICENSE" "$APP/Contents/Resources/Licenses/FluidAudio-LICENSE.txt"
ditto "$SCRATCH/checkouts/FluidAudio/ThirdPartyLicenses" "$APP/Contents/Resources/Licenses/FluidAudio-ThirdPartyLicenses"
cp "$PWD/Resources/Licenses/CohereMetal-LICENSE.txt" "$PWD/Resources/Licenses/CohereTranscribe-LICENSE.txt" "$APP/Contents/Resources/Licenses/"
# Metal-Kernel von CohereMetal (`KernelSource` sucht sie in Contents/Resources)
ditto "$BIN_DIR/SuperWispr_CohereMetal.bundle" "$APP/Contents/Resources/SuperWispr_CohereMetal.bundle"
# SwiftPM linkt @rpath/Sparkle.framework, kennt aber den Bundle-Ordner nicht
has_rpath() {
    local commands
    commands="$(otool -l "$APP/Contents/MacOS/Tell")"
    case "$commands" in *"path @executable_path/../Frameworks "*) return 0 ;; *) return 1 ;; esac
}
has_rpath || install_name_tool -add_rpath @executable_path/../Frameworks "$APP/Contents/MacOS/Tell"
has_rpath || { echo "rpath @executable_path/../Frameworks fehlt" >&2; exit 1; }
# App-Icon: Assets.car (macOS 26, Full-Bleed) + AppIcon.icns (Rückfall); neu erzeugen mit scripts/build-icon.sh
cp "$PWD/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "$PWD/Resources/Assets.car" "$APP/Contents/Resources/Assets.car"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>de.lucaschweigmann.superwispr</string>
    <key>CFBundleName</key><string>Tell</string>
    <key>CFBundleDisplayName</key><string>Tell</string>
    <key>CFBundleExecutable</key><string>Tell</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIconName</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>5.7.0</string>
    <key>CFBundleVersion</key><string>45</string>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleURLName</key><string>Tell Zitat-Adresse</string>
            <key>CFBundleURLSchemes</key><array><string>tell</string></array>
        </dict>
    </array>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSScreenCaptureUsageDescription</key><string>Für App-Shots mit Live-Stift: ein lokales Bildschirmfoto des aktiven Fensters oder Bildschirms. Bleibt auf diesem Mac.</string>
    <key>NSCameraUsageDescription</key><string>Für Clips mit Kamera-Bubble: dein Kamerabild wird lokal ins Video gesetzt und bleibt auf diesem Mac, bis du teilst.</string>
    <key>NSMicrophoneUsageDescription</key><string>Tell nimmt deine Stimme beim Diktieren auf und verarbeitet sie lokal auf diesem Mac.</string>
    <key>NSLocalNetworkUsageDescription</key><string>Nur wenn du den Geräte-Sync im WLAN einschaltest: Tell gleicht Wörterbuch und Snippets Ende-zu-Ende verschlüsselt direkt mit deinem iPhone oder Mac ab.</string>
    <key>NSBonjourServices</key><array><string>_tell-sync._tcp</string></array>
    <key>NSCalendarsFullAccessUsageDescription</key><string>Nur wenn du „Termine vorschlagen“ einschaltest: Tell liest Titel, Zeit und Teilnehmer deiner Termine auf diesem Mac und erinnert dich eine Minute vorher. Es startet nie von selbst und nichts verlässt den Mac.</string>
    <key>NSCalendarsUsageDescription</key><string>Nur wenn du „Termine vorschlagen“ einschaltest: Tell liest Titel, Zeit und Teilnehmer deiner Termine auf diesem Mac und erinnert dich eine Minute vorher. Es startet nie von selbst und nichts verlässt den Mac.</string>
    <key>NSAudioCaptureUsageDescription</key><string>Für Meeting-Notizen hört Tell den Ton deiner Call-App mit und wandelt ihn auf diesem Mac in Text um. Erst nach deinem Klick auf Starten.</string>
</dict>
</plist>
PLIST
SIGN_ID="$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development:/ {print $2; exit}')"
# Kein SUFeedURL in diesem Build: Sparkle bleibt aus. Den Feed setzt nur scripts/package-dmg.sh.
source "$PWD/scripts/sign-inside-out.sh"
sign_inside_out "$APP" "${SIGN_ID:--}" --timestamp=none
codesign --verify --deep --strict "$APP"
[ -L "$APP/Contents/Helpers/tell" ] && [ -x "$APP/Contents/Helpers/tell" ] || { echo "tell-CLI im Bundle nicht ausführbar" >&2; exit 1; }
if [ "$INSTALL" = 0 ]; then
    echo "$APP"
    exit 0
fi
# Bundle-ID bleibt de.lucaschweigmann.superwispr (TCC-Freigaben und Daten bleiben erhalten); alte SuperWispr.app wird ersetzt.
LSREG=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
if [ -d "/Applications/SuperWispr.app" ]; then
    "$LSREG" -u "/Applications/SuperWispr.app" || true
    rm -rf "/Applications/SuperWispr.app"
fi
rm -rf "/Applications/Tell.app"
ditto "$APP" "/Applications/Tell.app"
"$LSREG" -f "/Applications/Tell.app"
echo "/Applications/Tell.app"
