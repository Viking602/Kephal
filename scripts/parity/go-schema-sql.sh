#!/usr/bin/env bash
# Emit an executable SQL script equal to Go internal/store Store.init() on an empty DB.
# Order: migrations 001..008, ensureMigrationV9ColumnsTx ALTERs (schema.go), 009, 010.
# Usage: bash go-schema-sql.sh <extracted internal/store dir>
set -euo pipefail
S=$1
mapfile -t files < <(grep -oE '"migrations/[0-9]{3}_[a-z0-9_]+\.sql"' "$S/schema.go" | tr -d '"')
for f in "${files[@]}"; do
  n=${f#migrations/}; n=${n%%_*}
  if [ "$n" = "009" ]; then
    grep -oE '"ALTER TABLE threads ADD COLUMN [^"]*"' "$S/schema.go" | sed -e 's/^"//' -e 's/"$/;/'
  fi
  cat "$S/$f"; echo
done
