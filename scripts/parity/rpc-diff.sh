#!/usr/bin/env bash
# Gate: daemon RPC method names. Go reference internal/app vs Zig daemon/src/core/{actor,router}.zig.
# Usage: bash rpc-diff.sh [repo] [go-ref]. Exit 0 only when every Go method name, minus allow/rpc-diff.tsv,
# exists in Zig as an exact name. A Zig prefix route (PREFIX:) does not count as a name.
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/common.sh"
go_tree internal/app
( cd "$TMP/internal/app" && ls *.go | grep -v '_test\.go$' | xargs "$AWK" -f "$HERE/go-rpc-methods.awk" ) | sort -u > "$OUT/go-rpc.tsv"
mapfile -t rpc_files < <(zig_files core/rpc)
"$AWK" -f "$HERE/zig-rpc-methods.awk" "$REPO/daemon/src/core/actor.zig" "${rpc_files[@]}" "$REPO/daemon/src/core/router.zig" | sort -u > "$OUT/zig-rpc.tsv"
grep -v '^SUBACTION:' "$OUT/go-rpc.tsv" | cut -f1 | sort -u > "$OUT/go-rpc.txt"
grep -v '^PREFIX:' "$OUT/zig-rpc.tsv" | cut -f1 | sort -u > "$OUT/zig-rpc.txt"
{ grep '^PREFIX:' "$OUT/zig-rpc.tsv" || true; } | cut -f1 | sed 's/^PREFIX://' | sort -u > "$OUT/zig-rpc-prefixes.txt"
comm -23 "$OUT/go-rpc.txt" "$OUT/zig-rpc.txt" > "$OUT/rpc-go-only.txt"
comm -13 "$OUT/go-rpc.txt" "$OUT/zig-rpc.txt" > "$OUT/rpc-zig-only.txt"
comm -12 "$OUT/go-rpc.txt" "$OUT/zig-rpc.txt" > "$OUT/rpc-both.txt"
allow_apply rpc-diff "$OUT/rpc-go-only.txt"
n=$(count "$OUT/rpc-go-only.txt")
echo "rpc go=$(count "$OUT/go-rpc.txt") zig=$(count "$OUT/zig-rpc.txt") both=$(count "$OUT/rpc-both.txt") go_only=$n zig_only=$(count "$OUT/rpc-zig-only.txt") allowed=$(count "$OUT/rpc-go-only.txt.allowed") zig_prefixes=$(paste -sd, "$OUT/zig-rpc-prefixes.txt")"
gate_exit "$n"
