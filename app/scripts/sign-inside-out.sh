# Gemeinsame Signier-Funktion für build-app.sh und package-dmg.sh (per `source`, nicht direkt ausführen).
#
#   sign_inside_out <Tell.app> <Identität|-> <--timestamp|--timestamp=none> [codesign-Optionen nur für die App]
#
# Von innen nach außen und nie mit --deep: erst Sparkles XPC-Services, Autoupdate, Updater.app, dann das
# Framework, dann Hilfsprogramme (tell-mcp), zuletzt die App. Sparkles Teile bekommen immer Hardened Runtime.
# `|| return 1` je Schritt: in `if ! sign_inside_out …` gilt `set -e` nicht.
sign_inside_out() {
    local app="$1" identity="$2" stamp="$3"
    shift 3
    local framework="$app/Contents/Frameworks/Sparkle.framework" part
    [ -d "$framework" ] || { echo "FEHLER: $framework fehlt" >&2; return 1; }
    for part in "$framework"/Versions/B/XPCServices/*.xpc; do
        # Downloader.xpc bringt eigene Entitlements mit
        codesign --force --options runtime "$stamp" --preserve-metadata=entitlements --sign "$identity" "$part" || return 1
    done
    # Autoupdate ohne --preserve-metadata: das Entitlement der Auslieferung (application-identifier) ist ohne
    # Provisioning-Profil nicht erlaubt
    for part in "$framework/Versions/B/Autoupdate" "$framework/Versions/B/Updater.app" "$framework"; do
        codesign --force --options runtime "$stamp" --sign "$identity" "$part" || return 1
    done
    # Hilfsprogramme (tell-mcp) vor der App, mit Hardened Runtime. Symlinks (tell → ../MacOS/Tell) nicht signieren:
    # sie gehören als Verweis zur Signatur der App
    for part in "$app"/Contents/Helpers/*; do
        [ -f "$part" ] && [ ! -L "$part" ] || continue
        codesign --force --options runtime "$stamp" --sign "$identity" "$part" || return 1
    done
    codesign --force "$stamp" ${@+"$@"} --sign "$identity" "$app"
}
