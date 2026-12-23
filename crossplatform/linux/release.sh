#!/usr/bin/env bash
# Reproduzierbarer Linux-Release-Kandidat: Tarball, AppImage, Update-Manifest, SHA256SUMS und release.json nach dist/.
#   release.sh [--verify] [<commit>]   --verify: ein zweites Mal von null bauen und jedes Byte vergleichen
# Gebaut wird ein Commit (Standard HEAD, per git archive, ungesicherte Änderungen zählen nicht) in der festen Umgebung aus
# Containerfile (podman), ohne Schlüssel. Zeitstempel = Commit-Zeit, also gleicher Commit = gleiche Bytes.
# Signieren und Hochladen sind eigene, freigabepflichtige Schritte (RELEASE.md).
set -euo pipefail
cd "$(dirname "$0")"
fail() { echo "release.sh: $*" >&2; exit 1; }
[ "$(uname -sm)" = "Linux x86_64" ] || fail "nur Linux x86_64"
command -v podman >/dev/null || fail "podman fehlt"
verify=; [ "${1:-}" = --verify ] && { verify=1; shift; }
commit=$(git rev-parse --verify "${1:-HEAD}^{commit}")
epoch=$(git log -1 --format=%ct "$commit")
image=tell-linux-build:$(git show "$commit:crossplatform/linux/Containerfile" | sha256sum | cut -c1-12)
git show "$commit:crossplatform/linux/Containerfile" | podman build -q -t "$image" -f - . >/dev/null

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

build() {  # $1: Zielordner; immer frische Quelle und frischer target-Ordner
  local src="$work/$1/src"
  mkdir -p "$src"
  git -C "$(git rev-parse --show-toplevel)" archive "$commit" crossplatform/tell-core-rs crossplatform/tell-desktop crossplatform/linux \
    crossplatform/windows/Cargo.toml crossplatform/windows/ui contract app/sparkle-public-key.txt | tar -x -C "$src"
  # package.sh prüft vorher den Modell-Pin (check-model-pin.sh) dieses Commits
  podman run --rm --network=host -e SOURCE_DATE_EPOCH="$epoch" -v "$src:/src" -w /src/crossplatform/linux "$image" \
    sh -c './package.sh && rustc -vV > dist/rustc.txt' > "$work/$1.log" 2>&1 || { tail -n 30 "$work/$1.log" >&2; fail "Bau $1 gescheitert"; }
  echo "$src/crossplatform/linux/dist"
}

out=$(build a)
if [ -n "$verify" ]; then
  again=$(build b)
  (cd "$again" && sha256sum -c "$out/SHA256SUMS") || fail "zweiter Bau weicht ab: nicht reproduzierbar"
  reproducible=true
else
  reproducible=null
fi

rm -rf dist
mkdir dist
cp "$out/tell-linux-x86_64.tar.gz" "$out/Tell-linux-x86_64.AppImage" "$out/manifest.json" "$out/SHA256SUMS" dist/
python3 -I - "$out" "$commit" "$epoch" "$image" "$reproducible" > dist/release.json <<'PY'
import hashlib, json, os, re, sys
out, commit, epoch, image, reproducible = sys.argv[1:]
manifest = json.load(open(os.path.join(out, "manifest.json")))
fetch = open(os.path.join(out, "tell-" + manifest["version"], "share", "fetch-model.sh")).read()
rev = re.search(r"^rev=([0-9a-f]{40})$", fetch, re.M).group(1)
sums = re.search(r"<<'SUMS'\n(.*?)\nSUMS", fetch, re.S).group(1).split("\n")
rustc = dict(l.split(": ", 1) for l in open(os.path.join(out, "rustc.txt")).read().splitlines() if ": " in l)
def art(name):
    p = os.path.join(out, name)
    return {"file": name, "bytes": os.path.getsize(p), "sha256": hashlib.sha256(open(p, "rb").read()).hexdigest()}
print(json.dumps({
    "product": "tell", "platform": "linux-x86_64", "version": manifest["version"],
    "commit": commit, "source_date_epoch": int(epoch), "reproducible_verified": json.loads(reproducible),
    "build": {"image": image, "base": "ubuntu:24.04 (glibc 2.39, Digest in Containerfile)",
              "rustc": rustc.get("release"), "rustc_commit": rustc.get("commit-hash"),
              "appimagetool": "1.9.1", "appimage_runtime": "type2-runtime 20251108"},
    "model": {"name": "parakeet-tdt-0.6b-v3-int8", "repo": "csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8",
              "revision": rev, "files": [dict(zip(("sha256", "file"), l.split(" ", 1))) for l in sums]},
    "artifacts": [art("tell-linux-x86_64.tar.gz"), art("Tell-linux-x86_64.AppImage"), art("manifest.json")],
    "update_manifest": manifest, "signed": False,
}, indent=2))
PY
ls -l dist
cat dist/SHA256SUMS
