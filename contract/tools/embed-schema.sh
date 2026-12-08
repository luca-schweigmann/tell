#!/bin/sh
# Bettet contract/schema.sql und contract/schema-protected.sql wörtlich in TellCore ein (Test prüft Gleichheit).
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
out="$root/TellCore/Sources/TellCore/TellDatabaseSchema.swift"
{
  echo '// Generiert von contract/tools/embed-schema.sh aus contract/schema.sql und contract/schema-protected.sql.'
  echo '// Nicht von Hand ändern: Schema im contract/ ändern und das Skript ausführen.'
  echo 'enum TellDatabaseSchema {'
  echo '    static let standard = #"""'
  cat "$root/contract/schema.sql"
  echo '"""#'
  echo ''
  echo '    static let protected = #"""'
  cat "$root/contract/schema-protected.sql"
  echo '"""#'
  echo '}'
} > "$out"
echo "$out"
