#!/bin/bash
# Swift Build 6.4 passes --sysroot alone to clang. Without -isysroot the linker
# can stamp the deployment target as SDK, opting the app into macOS 14 styling.
set -euo pipefail
cd "$(dirname "$0")/.."
sdk=$(xcrun --sdk macosx --show-sdk-path)
swift build -Xswiftc -Xclang-linker -Xswiftc -isysroot -Xswiftc -Xclang-linker -Xswiftc "$sdk" "$@"
bin=$(swift build "$@" --show-bin-path)/SuperWispr
stamped=$(xcrun vtool -show-build "$bin" | awk '$1 == "sdk" {print $2; exit}')
expected=$(xcrun --sdk macosx --show-sdk-version)
if [[ ${stamped%%.*} != ${expected%%.*} ]]; then
    echo "Falsches SDK in SuperWispr ($stamped statt $expected). Linker-Optionen prüfen." >&2
    exit 1
fi
