#!/usr/bin/env bash
# Fails if the public tree contains private paths, internal codenames, signing identities or
# third-party/customer names. Runs locally and in CI (.github/workflows/ci.yml).
#
#   scripts/oss-leak-check.sh            # scan tracked + untracked (non-ignored) files
#
# Exit 0 = clean, exit 1 = at least one hit (each hit is printed as file:line:match).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

SELF="scripts/oss-leak-check.sh"

# Generic ASR vocabulary rule ("review board") that is part of the frozen Swift↔Rust
# post-processing parity contract. It is product behaviour, not an internal reference.
PARITY_ALLOW='^(TellCore/Sources/TellCore/ContextDisambiguator\.swift|crossplatform/tell-core-rs/src/context\.rs|TellCore/Tests/TellCoreTests/Fixtures/postprocess_parity\.json):'

# 1) Hard-fail anywhere in the repository.
GLOBAL_PATTERNS=(
  '/Users/lucaschweigmann'
  '/Volumes/MacStudio Storage'
  'gpu-lab/e24'
  'e24-super-wispr'
  '9HM9S8R3G3'
  'Review-Board'
  'LUCA-GO'
  'Dreckspunkte'
  '~/\.agents'
  'point-sports'
  'Gerlingen'
  'Personio'
  'Pöter'
  'Nutrilize'
  'MagicLine'
  'EGYM'
  'FindMyEnergy'
)

# 2) Internal codenames that must not appear in public-facing documentation.
DOC_PATTERNS=(
  'SuperWispr'
  'ORCHESTRATOR'
  '\bPOINT\b'
)
DOC_PATHS=(
  README.md AGENTS.md DESIGN.md CHANGELOG.md SECURITY.md CONTRIBUTING.md
  docs clip-worker/README.md tell-relay-worker/README.md crossplatform/README.md
)

files() {
  git ls-files -z --cached --others --exclude-standard -- "$@" \
    | while IFS= read -r -d '' f; do
        [ -f "$f" ] && [ "$f" != "$SELF" ] && printf '%s\0' "$f"
      done
}

HITS_FILE="$(mktemp)"
trap 'rm -f "$HITS_FILE"' EXIT
report() { # $1 = label, stdin = grep output
  local out
  out="$(cat)"
  if [ -n "$out" ]; then
    printf '✗ %s\n%s\n' "$1" "$out"
    printf '%s\n' "$out" >> "$HITS_FILE"
  fi
}

scan() { # $1 = pattern, rest = pathspecs; prints file:line:text, never fails
  local p="$1"; shift
  { files "$@" | xargs -0 grep -nIE -- "$p" 2>/dev/null || true; } | { grep -vE "$PARITY_ALLOW" || true; }
}

for p in "${GLOBAL_PATTERNS[@]}"; do
  if [ "$p" = 'Gerlingen' ]; then
    scan "$p" | { grep -v 'de\.capitals' || true; } | report "forbidden anywhere: $p"
  else
    scan "$p" | report "forbidden anywhere: $p"
  fi
done

for p in "${DOC_PATTERNS[@]}"; do
  scan "$p" "${DOC_PATHS[@]}" | report "forbidden in public docs: $p"
done

hits="$(grep -c '' "$HITS_FILE" || true)"
if [ "$hits" -gt 0 ]; then
  printf '\noss-leak-check: %d hit(s). Remove or neutralize them before publishing.\n' "$hits"
  exit 1
fi
echo "oss-leak-check: 0 hits"
