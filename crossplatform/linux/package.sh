#!/usr/bin/env bash
# Baut tell-linux-x86_64.tar.gz, das Update-Manifest und das AppImage nach crossplatform/linux/dist/.
#   package.sh [--dry-run]     --dry-run: AppDir bauen und prüfen, aber kein AppImage packen
# Ein Update gilt erst mit manifest.json.sig. Release: auf dem Mac `sign_update -p manifest.json > manifest.json.sig`
# (Sparkle, derselbe Schlüssel wie die Mac-Updates). Test: TELL_SIGN_KEY=<Ed25519-PEM>.
# APPIMAGETOOL=<Pfad>          Standard: appimagetool aus dem PATH
# APPIMAGE_RUNTIME=<Pfad>      feste AppImage-Laufzeit (sonst lädt appimagetool die neueste)
# SOURCE_DATE_EPOCH=<Sekunden> Zeitstempel in Tarball und AppImage (Standard: Zeit des letzten Commits)
# Reproduzierbarer Release-Kandidat in fester Umgebung: release.sh
set -euo pipefail
cd "$(dirname "$0")"
dry=${1:-}
crate=../tell-core-rs
target=${CARGO_TARGET_DIR:-$crate/target}
export TZ=UTC
export SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH:-$(git log -1 --format=%ct 2>/dev/null || date +%s)}

[ "$(uname -sm)" = "Linux x86_64" ] || { echo "package.sh läuft nur auf Linux x86_64" >&2; exit 1; }
./check-model-pin.sh  # Modell von fester Revision mit voller Prüfsumme, sonst scheitert jede Neuinstallation
cargo build --release --locked --features sherpa --manifest-path "$crate/Cargo.toml"
version=$("$target/release/tell" --version | cut -d' ' -f2)

rm -rf dist
tree="dist/tell-$version"
mkdir -p "$tree/bin"
install -m 755 -s "$target/release/tell" "$tree/bin/tell"
install -m 755 tell-pill "$tree/bin/tell-pill"
install -m 755 install.sh "$tree/install.sh"
cp -R share "$tree/share"
chmod -R u+rwX,go+rX,go-w "$tree"
# gleiche Quelle, gleiche Bytes: feste Reihenfolge, Besitzer, Zeit; gzip ohne Name und Zeit
find "$tree" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
tar --sort=name --owner=0 --group=0 --numeric-owner --mtime="@$SOURCE_DATE_EPOCH" -cf - -C dist "tell-$version" | gzip -9n > dist/tell-linux-x86_64.tar.gz

sha=$(sha256sum dist/tell-linux-x86_64.tar.gz | cut -d' ' -f1)
printf '{"format":"tell-linux-update","platform":"linux-x86_64","version":"%s","archive":"tell-linux-x86_64.tar.gz","sha256":"%s"}\n' "$version" "$sha" > dist/manifest.json
if [ -n "${TELL_SIGN_KEY:-}" ]; then
  openssl pkeyutl -sign -inkey "$TELL_SIGN_KEY" -rawin -in dist/manifest.json | base64 -w0 > dist/manifest.json.sig
fi

app=dist/Tell.AppDir
cp -R "$tree" "$app"
rm "$app/install.sh"
cp share/tell.png "$app/tell.png"
cp share/tell.desktop "$app/tell.desktop"
cat > "$app/AppRun" <<'APPRUN'
#!/bin/sh
# Ohne Befehl: Sprachmodell prüfen (beim ersten Start laden, feste Revision und Prüfsummen), dann den Diktat-Dienst starten.
# `install-model` lädt nur das Modell; alles andere geht an tell.
here=$(dirname "$(readlink -f "$0")")
case ${1:-} in
  install-model) shift; exec "$here/share/fetch-model.sh" "$@" ;;
  '') "$here/share/fetch-model.sh" || exit 1; set -- daemon ;;
esac
exec "$here/bin/tell" "$@"
APPRUN
chmod 755 "$app/AppRun"
find "$app" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
[ "$("$app/AppRun" --version)" = "tell $version" ]

if [ "$dry" = --dry-run ]; then
  echo "AppDir in Ordnung: $app"
else
  ARCH=x86_64 "${APPIMAGETOOL:-appimagetool}" --no-appstream ${APPIMAGE_RUNTIME:+--runtime-file "$APPIMAGE_RUNTIME"} \
    "$app" dist/Tell-linux-x86_64.AppImage
  chmod 755 dist/Tell-linux-x86_64.AppImage
  (cd dist && sha256sum tell-linux-x86_64.tar.gz Tell-linux-x86_64.AppImage manifest.json > SHA256SUMS)
fi
ls -l dist
