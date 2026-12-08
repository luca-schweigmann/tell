#!/bin/bash
# Baut das macOS-26-App-Icon (Full-Bleed, ohne grauen Squircle-Rahmen) aus Resources/AppIcon-master-1024.png:
#   Resources/AppIcon.icon/  (Icon-Composer-Bundle: icon.json + Assets/icon.png)
#   Resources/Assets.car     (actool, CFBundleIconName = AppIcon; macOS 26 rendert daraus Liquid Glass)
#   Resources/AppIcon.icns   (Rückfall für macOS 14/15, CFBundleIconFile = AppIcon)
# Aufruf: app/scripts/build-icon.sh   (braucht Xcode 26+ wegen .icon-Format)
set -euo pipefail
cd "$(dirname "$0")/.."
RES="$PWD/Resources"
MASTER="$RES/AppIcon-master-1024.png"
[ -f "$MASTER" ] || { echo "Master fehlt: $MASTER" >&2; exit 1; }

ICON="$RES/AppIcon.icon"
rm -rf "$ICON"
mkdir -p "$ICON/Assets"
cp "$MASTER" "$ICON/Assets/icon.png"
cat > "$ICON/icon.json" <<'JSON'
{
  "fill" : "automatic",
  "groups" : [
    {
      "layers" : [
        {
          "glass" : false,
          "image-name" : "icon.png",
          "name" : "icon"
        }
      ],
      "shadow" : {
        "kind" : "neutral",
        "opacity" : 0.5
      },
      "translucency" : {
        "enabled" : false,
        "value" : 0.5
      }
    }
  ],
  "supported-platforms" : {
    "squares" : "shared"
  }
}
JSON

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
xcrun actool "$ICON" --compile "$TMP" --output-format human-readable-text --notices --warnings --errors \
    --output-partial-info-plist "$TMP/partial.plist" --app-icon AppIcon --include-all-app-icons \
    --enable-on-demand-resources NO --development-region en --target-device mac \
    --minimum-deployment-target 14.0 --platform macosx
cp "$TMP/Assets.car" "$RES/Assets.car"
cp "$TMP/AppIcon.icns" "$RES/AppIcon.icns"
echo "$RES/Assets.car"
echo "$RES/AppIcon.icns"
