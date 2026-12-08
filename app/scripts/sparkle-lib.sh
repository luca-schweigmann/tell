#!/bin/bash
# Gemeinsame Sparkle-Helfer für build-appcast.sh und preflight-public-release.sh (wird mit `source` geladen).

SPARKLE_KEYCHAIN_HINT="Schlüsselbund-Freigabe für sign_update/generate_keys einmalig mit „Immer erlauben“ bestätigen oder SPARKLE_ED_KEY_FILE nutzen"

# with_timeout <sekunden> <befehl …>: beendet den Befehl samt Kindprozessen nach Ablauf (Exit 142), statt ewig an
# einem Schlüsselbund-Dialog zu hängen. Eigene Prozessgruppe, damit kein Enkel die Ausgabe-Pipe offen hält.
# perl liegt auf jedem macOS, `timeout` nicht.
with_timeout() {
    local secs="$1"; shift
    perl -e '
        my $secs = shift;
        my $pid = fork() // die "fork: $!\n";
        if ($pid == 0) { setpgrp(0, 0); exec(@ARGV) or die "exec $ARGV[0]: $!\n"; }
        $SIG{ALRM} = sub { kill("TERM", -$pid); select(undef, undef, undef, 0.5); kill("KILL", -$pid); waitpid($pid, 0); exit 142; };
        $SIG{INT} = $SIG{TERM} = sub { kill("TERM", -$pid); exit 130; };   # Ctrl-C erreicht die eigene Gruppe nicht
        alarm $secs;
        waitpid($pid, 0);
        alarm 0;
        exit(($? & 127) ? 128 + ($? & 127) : $? >> 8);
    ' "$secs" "$@"
}

# ed25519_matches <public-key-base64> <datei> <signatur-base64>
# Prüft eine Sparkle-EdDSA-Signatur mit openssl gegen den ausgelieferten Public-Key, unabhängig vom Schlüsselbund.
# 0 = passt, 1 = passt nicht, 2 = nicht prüfbar (kein openssl mit Ed25519 oder kaputte Eingabe)
ed25519_matches() {
    local pub="$1" file="$2" sig="$3" dir ossl="" o rc=2
    dir="$(mktemp -d "${TMPDIR:-/tmp}/tell-ed25519.XXXXXX")" || return 2
    # SubjectPublicKeyInfo für Ed25519 (RFC 8410): fester 12-Byte-Kopf plus 32 Byte Schlüssel
    { printf '\x30\x2a\x30\x05\x06\x03\x2b\x65\x70\x03\x21\x00'; printf '%s' "$pub" | base64 -D 2>/dev/null; } > "$dir/pub.der"
    printf '%s' "$sig" | base64 -D > "$dir/sig" 2>/dev/null
    if [ "$(wc -c < "$dir/pub.der" | tr -d ' ')" = 44 ] && [ "$(wc -c < "$dir/sig" | tr -d ' ')" = 64 ]; then
        for o in /opt/homebrew/bin/openssl /usr/local/bin/openssl "$(command -v openssl 2>/dev/null || true)"; do
            [ -n "$o" ] && [ -x "$o" ] && "$o" pkey -pubin -inform DER -in "$dir/pub.der" -out "$dir/pub.pem" >/dev/null 2>&1 \
                && { ossl="$o"; break; }
        done
        if [ -n "$ossl" ]; then
            if "$ossl" pkeyutl -verify -pubin -inkey "$dir/pub.pem" -rawin -in "$file" -sigfile "$dir/sig" >/dev/null 2>&1; then
                rc=0
            else
                rc=1
            fi
        fi
    fi
    rm -rf "$dir"
    return "$rc"
}
