#!/bin/bash
# TELL_COHERE_BEAM=1 voice-mlrun bash app/scripts/bench-cohere-beam.sh dev200 test400
set -euo pipefail
umask 077
cd "$(dirname "$0")/../.."
if [[ "$#" == 0 || "${TELL_COHERE_BEAM:-}" != 1 ]]; then
    echo "TELL_COHERE_BEAM=1 voice-mlrun bash app/scripts/bench-cohere-beam.sh dev200 [test400]" >&2
    exit 2
fi
for set in "$@"; do
    case "$set" in dev200|test400) ;; *) echo "Use dev200 or test400" >&2; exit 2 ;; esac
done
export REAL_DATA="${REAL_DATA:?REAL_DATA = Ordner mit sets/ und wav/ setzen}"
PY="${PY:-python3}"
model="${COHERE_METAL_DIR:-$HOME/Library/Application Support/SuperWispr/models/cohere-transcribe-2.0-nano-metal}"
build="$(mktemp -d)"
trap 'rm -rf "$build"' EXIT
# Standalone runner next to the kernels, same Swift language mode as CohereMetal.
ln -s "$PWD/app/Sources/CohereMetal" "$build/SuperWispr_CohereMetal.bundle"
swiftc -parse-as-library -O -swift-version 5 app/Sources/CohereMetal/*.swift \
    TellCore/Sources/TellCore/WavWriter.swift app/scripts/CohereBeamBench.swift -o "$build/beam"
mkdir -p "$REAL_DATA/results"
out="$(mktemp -d "$REAL_DATA/results/cohere-beam.XXXXXX")"
"$build/beam" "$REAL_DATA" "$out" "$model" "$@"
for set in "$@"; do
    "$PY" bench/real/score.py "$set" "$out/${set}_greedy.jsonl" "$out/${set}_beam.jsonl" \
        --label greedy,beam --out "$out/score_$set"
done
echo "$out"
