#!/usr/bin/env bash
# Linux-Gate für Tell Windows: Kern-, Linux- und Windows-Tests, danach Kreuzkompilieren nach x86_64-pc-windows-gnu.
# Läuft auf einer frischen Linux-VM (`bash crossplatform/windows/ci/linux-gate.sh`).
set -euo pipefail
cd "$(dirname "$0")/../.."

sudo=$(command -v sudo || true)
if ! command -v x86_64-w64-mingw32-gcc >/dev/null; then
  $sudo apt-get update -qq && $sudo apt-get install -y -qq mingw-w64 >/dev/null
fi
if ! command -v cargo >/dev/null; then
  curl -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal >/dev/null
fi
[ -f "$HOME/.cargo/env" ] && . "$HOME/.cargo/env"
rustup target add x86_64-pc-windows-gnu >/dev/null
rustc --version

step() { printf '\n=== %s ===\n' "$*"; }

step "tell-core-rs: cargo test"
(cd tell-core-rs && cargo test 2>&1 | grep -E '^(test result|error|failures:|---- )|FAILED|panicked')
(cd tell-core-rs && cargo test --test parity -- --nocapture 2>&1 | grep -E '^PARITÄT')

step "tell-linux: cargo test"
(cd linux && cargo test --locked 2>&1 | grep -E '^(test result|error|failures:|---- )|FAILED|panicked')

step "tell-win: cargo test"
(cd windows && cargo test 2>&1 | grep -E '^(test |test result|running|error|warning|failures:|---- )|FAILED|panicked')

step "tell-core-rs: cargo check --all-targets --target x86_64-pc-windows-gnu"
(cd tell-core-rs && cargo check --all-targets --target x86_64-pc-windows-gnu 2>&1 | tail -n 25)

step "tell-win: cargo check --target x86_64-pc-windows-gnu"
(cd windows && cargo check --all-targets --target x86_64-pc-windows-gnu 2>&1 | grep -E '^(warning|error)|-->|Finished|could not compile' | tail -n 80)

testexe=windows/target/tell-testfeed.exe
if [ "${1:-}" = "--full" ]; then
  # Prüfbau für den Velopack-Lebenszyklus (nimmt `win-update --feed` an); die Release-Fassung lehnt das ab
  step "tell-win: Prüfbau --features test-update-feed"
  (cd windows && cargo build --release --target x86_64-pc-windows-gnu --features test-update-feed 2>&1 | grep -E '^(warning|error)|-->|Finished|could not compile' | tail -n 40)
  cp windows/target/x86_64-pc-windows-gnu/release/tell.exe "$testexe"
fi

step "tell-win: cargo build --release --target x86_64-pc-windows-gnu"
(cd windows && cargo build --release --target x86_64-pc-windows-gnu 2>&1 | grep -E '^(warning|error)|-->|Finished|could not compile' | tail -n 40)
exe=windows/target/x86_64-pc-windows-gnu/release/tell.exe
ls -l "$exe"
file "$exe"
if [ -n "${BOAT_OUT:-}" ]; then cp "$exe" windows/Cargo.lock "$BOAT_OUT/"; fi

if [ "${1:-}" = "--full" ]; then
  step "tell.exe unter Wine"
  bash windows/ci/wine-smoke.sh "$exe"
  step "Packaging (PowerShell, vpk, Workflow-Entwurf)"
  bash windows/ci/package-smoke.sh "$exe" "$testexe"
  step "Produktionsvariante: MSVC + sherpa-onnx, echte Erkennung unter Wine"
  bash windows/ci/msvc-sherpa.sh
fi
echo "GATE OK"
