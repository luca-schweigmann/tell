#!/bin/bash
# Baut den privaten Testbuild „Tell Dev“ (de.lucaschweigmann.superwispr, Apple Development) nach app/dist/Tell.app.
# --dev: optimierte Entwicklerwerkzeuge in dist/dev.
# --out <ordner>: Tell.app dorthin bauen (für scripts/package-dmg.sh).
# Installiert nie: macOS bindet Freigaben an ID und Signatur. Nach /Applications kommt nur das Developer-ID-DMG.
# Build-Artefakte liegen auf der externen Platte, ohne sie im Standard-Ordner `.build`.
set -euo pipefail
cd "$(dirname "$0")"
export TELL_DEV_TOOLS=0
OUT="$PWD/dist"
refuse_applications() {
    echo "FEHLER: $1 nach /Applications ist gesperrt: Ein Testbuild (Apple Development) macht dort die Bildschirm- und" >&2
    echo "  Bedienungshilfen-Freigaben wirkungslos. Fix: ohne diese Option bauen (app/dist) oder für /Applications" >&2
    echo "  scripts/package-dmg.sh --notarize nutzen (Developer ID)." >&2
    exit 2
}
while [ $# -gt 0 ]; do
    case "$1" in
        --dev) TELL_DEV_TOOLS=1 ;;
        --no-install) ;;   # Standard, für ältere Aufrufe
        --install|--force-dev-install) refuse_applications "$1" ;;
        --out) [ $# -ge 2 ] || { echo "--out braucht einen Ordner" >&2; exit 2; }
               OUT="$2"; shift ;;
        *) echo "Unbekannte Option: $1 (erlaubt: --dev, --out <ordner>)" >&2; exit 2 ;;
    esac
    shift
done
# physischer Pfad, ohne etwas anzulegen: Symlinks und ../ führen nicht an der Prüfung vorbei
physical() {
    local d="$1" rest=""
    case "$d" in /*) ;; *) d="$PWD/$d" ;; esac
    while [ ! -d "$d" ]; do rest="/$(basename "$d")$rest"; d="$(dirname "$d")"; done
    printf '%s%s\n' "$(cd "$d" && pwd -P)" "$rest"
}
if [ "$TELL_DEV_TOOLS" = 1 ] && [ "$OUT" = "$PWD/dist" ]; then OUT="$OUT/dev"; fi
case "$(physical "$OUT")/" in /Applications/*) refuse_applications "--out" ;; esac
# Ein externer Scratch-Pfad (z. B. andere Platte) kommt über TELL_BUILD_SCRATCH.
SCRATCH="${TELL_BUILD_SCRATCH:-$PWD/.build}"

scripts/build-mac.sh -c release --scratch-path "$SCRATCH"
BIN_DIR="$(swift build -c release --scratch-path "$SCRATCH" --show-bin-path)"
BIN="$BIN_DIR/SuperWispr"
if [ "$TELL_DEV_TOOLS" = 0 ]; then
    scripts/check-release-binary.sh "$BIN"
else
    strings -a "$BIN" | grep -F -- --latency-gate >/dev/null || { echo "Dev-Werkzeuge fehlen" >&2; exit 1; }
fi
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
# Sparkle ships universal executables. Copy only the architectures used by the app.
arch_flags=()
for arch in $(lipo -archs "$BIN"); do arch_flags+=(--arch "$arch"); done
ditto "${arch_flags[@]}" "$SPARKLE" "$APP/Contents/Frameworks/Sparkle.framework"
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
# Keep SwiftPM's original and dSYM for crash analysis. Strip only copies before signing.
if [ "$TELL_DEV_TOOLS" = 0 ]; then
    strip -S -x "$APP/Contents/MacOS/Tell" "$APP/Contents/Helpers/tell-mcp"
fi
# App-Icon: Assets.car (macOS 26, Full-Bleed) + AppIcon.icns (Rückfall); neu erzeugen mit scripts/build-icon.sh
cp "$PWD/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "$PWD/Resources/Assets.car" "$APP/Contents/Resources/Assets.car"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>de.lucaschweigmann.superwispr</string>
    <key>CFBundleName</key><string>Tell Dev</string>
    <key>CFBundleDisplayName</key><string>Tell Dev</string>
    <key>CFBundleExecutable</key><string>Tell</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIconName</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>5.10.3</string>
    <key>CFBundleVersion</key><string>52</string>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleURLName</key><string>Tell Zitat-Adresse</string>
            <key>CFBundleURLSchemes</key><array><string>tell</string></array>
        </dict>
    </array>
    <!-- Tell spricht nur Deutsch. Ohne diese Angabe nimmt macOS Englisch an, auch für Sparkle und Systemdialoge -->
    <key>CFBundleDevelopmentRegion</key><string>de</string>
    <key>CFBundleLocalizations</key><array><string>de</string></array>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSScreenCaptureUsageDescription</key><string>Für App-Shots mit Live-Stift: ein lokales Bildschirmfoto des aktiven Fensters oder Bildschirms. Bleibt auf diesem Mac.</string>
    <key>NSCameraUsageDescription</key><string>Für Clips mit Kamera-Bubble: dein Kamerabild wird lokal ins Video gesetzt und bleibt auf diesem Mac, bis du teilst.</string>
    <key>NSMicrophoneUsageDescription</key><string>Tell nimmt deine Stimme beim Diktieren auf und verarbeitet sie lokal auf diesem Mac.</string>
    <key>NSLocalNetworkUsageDescription</key><string>Für den Geräteabgleich: Tell gleicht Wörterbuch und Snippets Ende-zu-Ende verschlüsselt direkt mit deinem iPhone oder Mac im selben WLAN ab.</string>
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
echo "$APP"
