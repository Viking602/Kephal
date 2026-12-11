#!/usr/bin/env bash
# Gate: SQLite schema. Builds both schemas in temporary databases with sqlite3 and diffs normalized dumps.
# Usage: bash schema-diff.sh [repo] [go-ref]. Exit 0 only when user_version matches and no Go row,
# minus allow/schema-diff.tsv, is missing in Zig. The allowlist key is "KIND table name", e.g.
# "COLUMN threads storage_tier" or "TABLE threads".
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/common.sh"
go_tree internal/store
bash "$HERE/go-schema-sql.sh" "$TMP/internal/store" > "$OUT/go-schema.sql"
"$AWK" -f "$HERE/zig-schema-sql.awk" "$REPO/daemon/src/store/migrations.zig" > "$OUT/zig-schema.sql"
sqlite3 "$TMP/go.db" < "$OUT/go-schema.sql"
sqlite3 "$TMP/zig.db" < "$OUT/zig-schema.sql"
sqlite3 "$TMP/go.db" < "$HERE/schema-dump.sql" | sort > "$OUT/go-schema.tsv"
sqlite3 "$TMP/zig.db" < "$HERE/schema-dump.sql" | sort > "$OUT/zig-schema.tsv"
gov=$(grep -cE '"migrations/[0-9]{3}_' "$TMP/internal/store/schema.go" || true)
zigv=$(grep -oE 'current_version: i64 = [0-9]+' "$REPO/daemon/src/store/migrations.zig" | grep -oE '[0-9]+$' || true)
comm -23 "$OUT/go-schema.tsv" "$OUT/zig-schema.tsv" > "$OUT/schema-go-only.tsv"
comm -13 "$OUT/go-schema.tsv" "$OUT/zig-schema.tsv" > "$OUT/schema-zig-only.tsv"
allow_apply schema-diff "$OUT/schema-go-only.tsv" 3 " "
line="schema"
for k in TABLE COLUMN INDEX FK; do
  line="$line $k go=$(grep -c "^$k$(printf '\t')" "$OUT/go-schema.tsv" || true) zig=$(grep -c "^$k$(printf '\t')" "$OUT/zig-schema.tsv" || true)"
done
n=$(count "$OUT/schema-go-only.tsv")
echo "$line user_version go=$gov zig=$zigv go_only=$n zig_only=$(count "$OUT/schema-zig-only.tsv") allowed=$(count "$OUT/schema-go-only.tsv.allowed")"
[ -n "$gov" ] && [ "$gov" = "$zigv" ] || n=$((n + 1))
gate_exit "$n"
