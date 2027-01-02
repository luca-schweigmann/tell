#!/bin/bash
# Argument: isoliertes Parakeet-Ultra-Modell mit Preprocessor, Encoder, Decoder, JointDecisionv3 und Vokabular.
set -euo pipefail
model=$(cd "${1:?Ordner der isolierten Modellkopie fehlt}" && pwd -P)
cd "$(dirname "$0")/.."
mkdir -p .build
run=$(mktemp -d "$PWD/.build/meeting-speech.XXXXXX")
trap 'rm -rf "$run"' EXIT
mkdir "$run/home"
ln -s "$model" "$run/parakeet-ultra"
say -v Anna -r 155 -o "$run/mic.wav" --data-format=LEI16@16000 'Ich schicke den Entwurf bis Freitag.'
say -v Anna -r 155 -o "$run/short.wav" --data-format=LEI16@16000 'Ja.'
say -v 'Eddy (Deutsch (Deutschland))' -r 150 -o "$run/system.wav" --data-format=LEI16@16000 'Das Budget beträgt fünfzig Euro pro Stunde.'
TELL_MEETING_SPEECH="$run" SUPERWISPR_HOME="$run/home" voice-mlrun swift test --filter MeetingSpeechPipelineTests
