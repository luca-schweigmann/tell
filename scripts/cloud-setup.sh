#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
export CI=true

# The clip worker runs TypeScript directly with Node.
node -e 'const [major, minor] = process.versions.node.split(".").map(Number)
if (major < 22 || (major === 22 && minor < 18)) throw Error("Node.js >= 22.18 required")'

export PATH="${CARGO_HOME:-$HOME/.cargo}/bin:$PATH"
if ! command -v cargo >/dev/null; then
  curl -fsSL https://sh.rustup.rs | sh -s -- -y --profile minimal
fi

cargo fetch --locked --manifest-path crossplatform/tell-core-rs/Cargo.toml \
  --target "$(rustc -vV | sed -n 's/^host: //p')"
npm ci --prefix tell-relay-worker --no-audit --no-fund
