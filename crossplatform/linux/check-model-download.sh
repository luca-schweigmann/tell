#!/bin/sh
# Zwei parallele Erststarts mit echtem curl und einem kleinen lokalen Modell.
set -eu
fetch=$(dirname "$0")/share/fetch-model.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
trap 'exit 1' INT TERM HUP
export TELL_MODEL_BASE="file://$tmp/mirror" TELL_HOME="$tmp/test home" tmp
mkdir "$tmp/mirror"
printf 'Modell' > "$tmp/mirror/test.bin"
sum=$(sha256sum < "$tmp/mirror/test.bin" | cut -d' ' -f1)
sed "/^done <</q" "$fetch" > "$tmp/fetch"
printf '%s test.bin\nSUMS\n' "$sum" >> "$tmp/fetch"
realcurl=$(command -v curl)
export realcurl
cat > "$tmp/curl" <<'CURL'
#!/bin/sh
set -eu
"$realcurl" "$@" --silent
if [ "${pause:-}" = yes ]; then
  touch "$tmp/ready"
  timeout 8 sh -c 'until test -f "$1"; do sleep 0.02; done' sh "$tmp/resume"
fi
CURL
chmod +x "$tmp/curl"
export PATH="$tmp:$PATH"
pause=yes sh "$tmp/fetch" &
first=$!
for _ in $(seq 1 400); do
  [ ! -f "$tmp/ready" ] || break
  sleep 0.02
done
test -f "$tmp/ready"
sh "$tmp/fetch"
touch "$tmp/resume"
wait "$first"
model="$TELL_HOME/models/parakeet-tdt-0.6b-v3-int8"
cmp "$model/test.bin" "$tmp/mirror/test.bin"
# Eine intakte Datei muss ohne Download nutzbar bleiben.
TELL_MODEL_BASE=file:///nonexistent sh "$tmp/fetch"
printf 'vorher' > "$model/test.bin"
printf 'defekt' > "$tmp/mirror/test.bin"
if sh "$tmp/fetch"; then exit 1; fi
if TELL_MODEL_BASE=file:///nonexistent sh "$tmp/fetch"; then exit 1; fi
test "$(cat "$model/test.bin")" = vorher
test "$(find "$model" -type f | wc -l)" -eq 1
echo 'Paralleler Download, Cache, Prüfsummenfehler und Abbruch OK'
