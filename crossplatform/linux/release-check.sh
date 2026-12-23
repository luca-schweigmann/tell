#!/usr/bin/env bash
# Prüft einen Release-Kandidaten aus release.sh auf einem frischen Ubuntu 24.04 (glibc 2.39, podman, ohne Desktop und Mikrofon):
# Prüfsummen und Manifest, Neuinstallation und Update für Tarball und AppImage, Erkennung einer echten deutschen Aufnahme,
# Oberfläche (`tell ui`) und `tell mcp` aus beiden Paketen.
#   release-check.sh <dist> [--old <tell 0.1.x mit Testschlüssel> --key <Ed25519-PEM>] [--model <Datenordner mit models/>]
#                           [--public <Ordner mit öffentlichem tell-linux-x86_64.tar.gz und Tell-linux-x86_64.AppImage>]
# --old/--key: Update-Pfad des Tarballs (alte Version nimmt den Kandidaten über ein mit dem Testschlüssel signiertes Manifest an,
#              lehnt manipuliertes Archiv und falsche Signatur ab). Der echte Schlüssel wird nie gebraucht.
# --model: Modell lokal statt von Hugging Face (TELL_MODEL_BASE=file://…); die Prüfsummen gelten trotzdem.
# --public: installiert den Kandidaten über das öffentliche Paket (Daten bleiben) und prüft den AppImage-Wechsel mit
#           vorhandenen Daten. Das öffentliche 0.1.0 muss frisch scheitern: es lädt sein Modell von resolve/main.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
image=docker.io/library/ubuntu:24.04@sha256:b7521181b30c566b297c6b60a0a59124213353c05552c67c76285ffef2866486

if [ "${1:-}" != --inner ]; then
  dist=$(cd "$1" && pwd); shift
  mounts=(-v "$dist:/dist:ro" -v "$here/release-check.sh:/check.sh:ro")
  while [ $# -gt 0 ]; do
    case $1 in
      --old) mounts+=(-v "$(readlink -f "$2"):/old/tell:ro") ;;
      --key) mounts+=(-v "$(readlink -f "$2"):/key.pem:ro") ;;
      --model) mounts+=(-v "$(readlink -f "$2"):/model:ro") ;;
      --public) mounts+=(-v "$(readlink -f "$2"):/public:ro") ;;
      *) echo "unbekannt: $1" >&2; exit 2 ;;
    esac
    shift 2
  done
  exec podman run --rm --network=host "${mounts[@]}" "$image" bash /check.sh --inner
fi

# ---- im Container ----
export DEBIAN_FRONTEND=noninteractive APPIMAGE_EXTRACT_AND_RUN=1
apt-get update -qq && apt-get install -y -qq --no-install-recommends ca-certificates curl openssl python3 >/dev/null
fail() { echo "FEHLER: $*" >&2; exit 1; }
step() { echo; echo "== $*"; }
json() { python3 -I -c 'import json,sys; d=json.load(sys.stdin); print(*[d.get(k) for k in sys.argv[1:]])' "$@"; }
[ -d /model ] && export TELL_MODEL_BASE=file:///model/models/parakeet-tdt-0.6b-v3-int8
curl --disable -sSfL --connect-timeout 10 --max-time 60 -o /tmp/de-22k.wav https://huggingface.co/csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8/resolve/ed5d745623472f97cfc2e6c2916ee248798fc5a8/test_wavs/de.wav
python3 -I - /tmp/de-22k.wav /tmp/de.wav <<'PY'  # Testaufnahme 22,05 kHz -> 16 kHz mono (lineare Interpolation reicht für den Test)
import array, sys, wave
r = wave.open(sys.argv[1]); assert r.getnchannels() == 1 and r.getsampwidth() == 2
src, a = r.getframerate(), array.array("h", r.readframes(r.getnframes()))
n = int(len(a) * 16000 / src)
out = array.array("h", (int(a[min(int(i * src / 16000), len(a) - 2)] + (a[min(int(i * src / 16000), len(a) - 2) + 1] - a[min(int(i * src / 16000), len(a) - 2)]) * (i * src / 16000 % 1)) for i in range(n)))
w = wave.open(sys.argv[2], "wb"); w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000); w.writeframes(out.tobytes())
PY
fresh() { export HOME=/tmp/home-$1; rm -rf "$HOME"; mkdir -p "$HOME"; unset TELL_HOME XDG_DATA_HOME TELL_UPDATE_URL; cd "$HOME"; }
transcribe() { local t; t=$("$@" transcribe /tmp/de.wav --json | json text); [ -n "$t" ] || fail "leere Erkennung"; echo "erkannt: $t"; }
ui_pid=""
stop_ui() {
  [ -n "${ui_pid:-}" ] || return 0
  kill "$ui_pid" 2>/dev/null || true
  for _ in $(seq 50); do kill -0 "$ui_pid" 2>/dev/null || break; sleep 0.1; done
  kill -9 "$ui_pid" 2>/dev/null || true
  wait "$ui_pid" 2>/dev/null || true
  ui_pid=""
  rm -f ui.json ui.html
}
trap stop_ui EXIT
ui_ok() {  # Oberfläche und App-Server stecken im Paket: Seite, Sitzungstoken, Version, Fähigkeiten, MCP
  "$@" ui --no-open --port 0 --json > ui.json 2> ui.log & ui_pid=$!
  local url token base
  for _ in $(seq 100); do json ok < ui.json 2>/dev/null | grep -q True && break; kill -0 "$ui_pid" 2>/dev/null || break; sleep 0.1; done
  json ok < ui.json 2>/dev/null | grep -q True || { cat ui.log; stop_ui; fail "tell ui startet nicht"; }
  url=$(json url < ui.json) token=$(json token < ui.json) base=http://127.0.0.1:$(json port < ui.json)
  curl --disable -sSf --connect-timeout 5 --max-time 10 -o ui.html --config - <<< "url = \"$url\"" && grep -q '<title>' ui.html || { stop_ui; fail "Oberfläche kommt nicht"; }
  [ "$(curl --disable -s --connect-timeout 5 --max-time 10 -o /dev/null -w '%{http_code}' "$base/api/status")" = 401 ] || { stop_ui; fail "Abfrage ohne Token angenommen"; }
  curl --disable -sSf --connect-timeout 5 --max-time 10 --config - "$base/api/status" <<< "header = \"X-Tell-Token: $token\"" | python3 -I -c '
import json, sys
s = json.load(sys.stdin); c = s["capabilities"]
assert s["version"] == sys.argv[1], s["version"]
assert c["platform"] == "linux" and c["meetings"] and c["sync"], c
print("Oberfläche", s["version"], "da, ohne Token 401, Meetings und Sync vorhanden")' "$version" || { stop_ui; fail "tell ui: Status"; }
  stop_ui
  echo '{"jsonrpc":"2.0","id":1,"method":"tools/list"}' | timeout -k 2 10 "$@" mcp | python3 -I -c '
import json, sys
tools = [t["name"] for t in json.loads(sys.stdin.readline())["result"]["tools"]]
required = {"tell_list_meetings", "tell_search", "tell_list_glossary", "tell_list_snippets"}
missing = required - set(tools)
assert not missing, f"MCP-Werkzeuge fehlen: {sorted(missing)} (erhalten: {tools})"
print("tell mcp:", len(tools), "Werkzeuge")' || fail "tell mcp"
}
model_ok() {
  local m=$1/models/parakeet-tdt-0.6b-v3-int8
  (cd "$m" && sha256sum -c --quiet) <<'SUMS' || fail "Modell in $m stimmt nicht"
0222a86147299d4dee90edf95b6d13827edb42ad8b7c9cf0b2582f030937c0b5  decoder.int8.onnx
1afbe69c1ffdabee94755f42e4daf1d93549131a3da11356bda84fcef0f2c479  encoder.int8.onnx
cbd02f3696e9944970111fb439d9c3fd365a80374565f13f2b9c7007d253fc98  joiner.int8.onnx
d58544679ea4bc6ac563d1f545eb7d474bd6cfa467f0a6e2c1dc1c7d37e3c35d  tokens.txt
SUMS
  echo "Modell: 4/4 Prüfsummen"
}

step "Prüfsummen und Manifest"
cd /dist && sha256sum -c SHA256SUMS
version=$(json version < manifest.json)
[ "$(json sha256 < manifest.json)" = "$(sha256sum tell-linux-x86_64.tar.gz | cut -d' ' -f1)" ] || fail "manifest.json passt nicht zum Tarball"
[ "$(json format platform archive < manifest.json)" = "tell-linux-update linux-x86_64 tell-linux-x86_64.tar.gz" ] || fail "Manifest-Felder"
echo "Version $version, glibc $(getconf GNU_LIBC_VERSION)"

if [ -f /public/tell-linux-x86_64.tar.gz ]; then
  fresh public; tar xzf /public/tell-linux-x86_64.tar.gz; public=$(basename tell-*)
  if [ "$public" = tell-0.1.0 ]; then
    step "Öffentliches 0.1.0 frisch (erwartet: scheitert an der Prüfsumme, weil es von resolve/main lädt)"
    if (unset TELL_MODEL_BASE; ./tell-*/install.sh) > log 2>&1; then fail "öffentliches 0.1.0 installiert frisch?"; fi
    grep "Prüfsumme" log
  else
    step "Tarball: Kandidat über das öffentliche ${public#tell-}"
    "./$public/install.sh" > log 2>&1 || { tail -n 5 log; fail "öffentliches Paket installiert nicht"; }
    [ "$(.local/bin/tell --version)" = "tell ${public#tell-}" ] || fail "öffentliche Version nicht aktiv"
    .local/bin/tell dictionary add Mauritz --json >/dev/null
    tar xzf /dist/tell-linux-x86_64.tar.gz; "./tell-$version/install.sh" > log 2>&1 || { tail -n 5 log; fail "Kandidat installiert nicht"; }
    grep -q "Lade Sprachmodell" log && fail "lädt das Modell erneut"
    [ "$(.local/bin/tell --version)" = "tell $version" ] || fail "Kandidat nicht aktiv"
    .local/bin/tell dictionary list | grep -q Mauritz || fail "Wörterbuch nach Wechsel verloren"
    echo "in Ordnung"
  fi
fi

step "Tarball: Neuinstallation"
fresh tar; tar xzf /dist/tell-linux-x86_64.tar.gz
"./tell-$version/install.sh" 2>/dev/null | tail -n 7
[ "$(readlink .local/share/tell/current)" = "versions/$version" ] || fail "current"
[ "$(.local/bin/tell --version)" = "tell $version" ] || fail "tell --version"
model_ok .local/share/tell
[ -f .local/share/applications/tell.desktop ] && [ -f .config/systemd/user/tell.service ] || fail "Starter oder Dienst-Datei fehlt"
.local/bin/tell selfcheck --json | json ok version
transcribe .local/bin/tell
ui_ok .local/bin/tell
.local/bin/tell dictionary add Mauritz --json >/dev/null
step "Tarball: install.sh ein zweites Mal (nichts neu laden, Daten bleiben)"
"./tell-$version/install.sh" > log; grep -q "Lade Sprachmodell" log && fail "lädt erneut"
.local/bin/tell dictionary list | grep -q Mauritz || fail "Wörterbuch verloren"
echo "in Ordnung"

if [ -f /old/tell ] && [ -f /key.pem ]; then
  step "Tarball: Update von $(/old/tell --version) (Testschlüssel) auf den Kandidaten"
  fresh upd
  old=$(/old/tell --version | cut -d' ' -f2)
  mkdir -p "pkg/tell-$old/bin" .local/share/tell/models
  tar xzf /dist/tell-linux-x86_64.tar.gz --strip-components=1 -C "pkg/tell-$old"
  install -m 755 /old/tell "pkg/tell-$old/bin/tell"
  if [ -d /model ]; then cp -R /model/models/. .local/share/tell/models/; else (unset TELL_MODEL_BASE; "pkg/tell-$old/share/fetch-model.sh"); fi
  "pkg/tell-$old/install.sh" > /dev/null
  [ "$(.local/bin/tell --version)" = "tell $old" ] || fail "alte Version nicht aktiv"
  .local/bin/tell dictionary add Mauritz --json >/dev/null
  srv() {  # $1 Ordner, $2 Archiv, $3 Signaturschlüssel
    mkdir -p "$1"; cp "$2" "$1/tell-linux-x86_64.tar.gz"
    printf '{"format":"tell-linux-update","platform":"linux-x86_64","version":"%s","archive":"tell-linux-x86_64.tar.gz","sha256":"%s"}\n' \
      "$version" "$(sha256sum /dist/tell-linux-x86_64.tar.gz | cut -d' ' -f1)" > "$1/manifest.json"
    openssl pkeyutl -sign -inkey "$3" -rawin -in "$1/manifest.json" | base64 -w0 > "$1/manifest.json.sig"
    export TELL_UPDATE_URL=file://$HOME/$1
  }
  refuse() { if .local/bin/tell update --json > answer; then fail "angenommen: $1"; fi
    echo "$1 abgelehnt: $(python3 -I -c 'import json,sys; e=json.load(sys.stdin)["error"]; print(e["code"])' < answer), aktiv: $(readlink .local/share/tell/current)"
    [ "$(readlink .local/share/tell/current)" = "versions/$old" ] || fail "nicht mehr auf $old"; }
  cp /dist/tell-linux-x86_64.tar.gz bad.tar.gz; printf 'x' | dd of=bad.tar.gz bs=1 seek=4096 conv=notrunc status=none
  srv u-bad bad.tar.gz /key.pem; refuse "manipuliertes Archiv"
  openssl genpkey -algorithm ed25519 -out other.pem
  srv u-sig /dist/tell-linux-x86_64.tar.gz other.pem; refuse "falsche Signatur"
  srv u-ok /dist/tell-linux-x86_64.tar.gz /key.pem
  .local/bin/tell update --json | json ok version updated
  [ "$(readlink .local/share/tell/current)" = "versions/$version" ] || fail "current zeigt auf $(readlink .local/share/tell/current)"
  [ "$(.local/bin/tell --version)" = "tell $version" ] || fail "nach Update"
  cmp .local/share/tell/versions/$version/bin/tell <(tar xzf /dist/tell-linux-x86_64.tar.gz -O "tell-$version/bin/tell") || fail "andere Binärdatei als im Kandidaten"
  .local/bin/tell dictionary list | grep -q Mauritz || fail "Wörterbuch nach Update verloren"
  transcribe .local/bin/tell
  echo "Versionen: $(ls .local/share/tell/versions | paste -sd' ')"
  unset TELL_UPDATE_URL
fi

app=/dist/Tell-linux-x86_64.AppImage
step "AppImage: Neuinstallation (erster Start lädt das Modell von der festen Revision)"
fresh app
[ "$("$app" --version)" = "tell $version" ] || fail "AppImage --version"
if [ -n "${TELL_MODEL_BASE:-}" ]; then
  (TELL_MODEL_BASE=file:///nirgends "$app" install-model) > log 2>&1 && fail "Modell ohne Quelle angenommen"
  [ ! -e .local/share/tell/models/parakeet-tdt-0.6b-v3-int8/encoder.int8.onnx ] || fail "halbes Modell liegt"
  echo "fehlende Quelle: sauber abgebrochen"
fi
export XDG_RUNTIME_DIR=$HOME/run; mkdir -m 700 "$XDG_RUNTIME_DIR"
timeout 120 "$app" > daemon.log 2>&1 & pid=$!
for _ in $(seq 200); do [ -S "$XDG_RUNTIME_DIR/tell/tell.sock" ] && break; kill -0 "$pid" 2>/dev/null || break; sleep 0.5; done
[ -S "$XDG_RUNTIME_DIR/tell/tell.sock" ] || { tail -n 20 daemon.log; fail "Dienst aus dem AppImage startet nicht"; }
echo "Dienst läuft (Socket da), Modell geladen: $("$app" status --json | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["model"]["present"])')"
kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null || true
model_ok .local/share/tell
transcribe "$app"
ui_ok "$app"
"$app" update --json > answer && fail "AppImage aktualisiert sich selbst?" || true
echo "tell update im AppImage: $(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["error"]["code"])' < answer)"

if [ -f /public/Tell-linux-x86_64.AppImage ]; then
  step "AppImage: Wechsel vom öffentlichen $(/public/Tell-linux-x86_64.AppImage --version) auf den Kandidaten"
  fresh appupd
  /public/Tell-linux-x86_64.AppImage dictionary add Mauritz --json >/dev/null
  /public/Tell-linux-x86_64.AppImage transcribe /tmp/de.wav --json > answer 2>&1 && fail "altes AppImage erkennt ohne Modell?" || true
  echo "öffentliches AppImage ohne Modell: $(head -c 160 answer)"
  "$app" install-model > /dev/null
  [ "$("$app" --version)" = "tell $version" ] || fail "--version"
  "$app" dictionary list | grep -q Mauritz || fail "Wörterbuch nach Wechsel verloren"
  transcribe "$app"
fi
step "ALLES IN ORDNUNG ($version)"
