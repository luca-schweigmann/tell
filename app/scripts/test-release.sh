#!/bin/bash
# All package tests, then the sandboxed capture and offscreen cases requiring a private profile.
set -euo pipefail
cd "$(dirname "$0")/.."
(cd ../TellCore && swift test)
swift test
bash scripts/test-dictation-isolated.sh
