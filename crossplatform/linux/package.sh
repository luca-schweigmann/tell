#!/usr/bin/env bash
# Baut tell-linux-x86_64.tar.gz, das Update-Manifest und das AppImage nach crossplatform/linux/dist/.
#   package.sh [--dry-run]     --dry-run: AppDir bauen und prüfen, aber kein AppImage packen
# Ein Update gilt erst mit manifest.json.sig. Release: auf dem Mac `sign_update -p manifest.json > manifest.json.sig`
# (Sparkle, derselbe Schlüssel wie die Mac-Updates). Test: TELL_SIGN_KEY=<Ed25519-PEM>.
# APPIMAGETOOL=<Pfad>          Standard: appimagetool aus dem PATH
set -euo pipefail
cd "$(dirname "$0")"
dry=${1:-}
crate=../tell-core-rs
target=${CARGO_TARGET_DIR:-$crate/target}
export TZ=UTC

[ "$(uname -sm)" = "Linux x86_64" ] || { echo "package.sh läuft nur auf Linux x86_64" >&2; exit 1; }
cargo build --release --locked --features sherpa --manifest-path "$crate/Cargo.toml"
version=$("$target/release/tell" --version | cut -d' ' -f2)

rm -rf dist
tree="dist/tell-$version"
mkdir -p "$tree/bin"
install -m 755 -s "$target/release/tell" "$tree/bin/tell"
install -m 755 tell-pill "$tree/bin/tell-pill"
install -m 755 install.sh "$tree/install.sh"
cp -R share "$tree/share"
tar --sort=name --owner=0 --group=0 --numeric-owner -czf dist/tell-linux-x86_64.tar.gz -C dist "tell-$version"

sha=$(sha256sum dist/tell-linux-x86_64.tar.gz | cut -d' ' -f1)
printf '{"format":"tell-linux-update","platform":"linux-x86_64","version":"%s","archive":"tell-linux-x86_64.tar.gz","sha256":"%s"}\n' "$version" "$sha" > dist/manifest.json
if [ -n "${TELL_SIGN_KEY:-}" ]; then
  openssl pkeyutl -sign -inkey "$TELL_SIGN_KEY" -rawin -in dist/manifest.json | base64 -w0 > dist/manifest.json.sig
fi

app=dist/Tell.AppDir
cp -R "$tree" "$app"
rm "$app/install.sh"
cp share/tell.png "$app/tell.png"
printf '[Desktop Entry]\nType=Application\nName=Tell\nComment=Diktieren, lokal auf deinem Rechner\nExec=tell\nIcon=tell\nCategories=Utility;\nTerminal=true\n' > "$app/tell.desktop"
printf '#!/bin/sh\n# ohne Befehl startet der Diktat-Dienst\n[ $# -gt 0 ] || set -- daemon\nexec "$(dirname "$(readlink -f "$0")")/bin/tell" "$@"\n' > "$app/AppRun"
chmod 755 "$app/AppRun"
[ "$("$app/AppRun" --version)" = "tell $version" ]

if [ "$dry" = --dry-run ]; then
  echo "AppDir in Ordnung: $app"
else
  ARCH=x86_64 "${APPIMAGETOOL:-appimagetool}" "$app" dist/Tell-linux-x86_64.AppImage
fi
ls -l dist
