#!/usr/bin/env bash
# Gate: CLI modes, subcommands and flags. Go reference internal/cli vs Zig daemon/src/main.zig.
# Usage: bash cli-diff.sh [repo] [go-ref]. Exit 0 only when every Go entry, minus allow/cli-diff.tsv, exists in Zig.
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/common.sh"
go_tree internal/cli
( cd "$TMP/internal/cli" && "$AWK" -f "$HERE/go-cli.awk" cli.go commands.go relay.go flow.go flow_subcommands.go history.go ) | sort -t "$(printf '\t')" -k1,1 -u > "$OUT/go-cli.tsv"
mapfile -t cli_files < <(zig_files cli)
"$AWK" -f "$HERE/zig-cli.awk" "$REPO/daemon/src/main.zig" "${cli_files[@]}" | sort -t "$(printf '\t')" -k1,1 -u > "$OUT/zig-cli.tsv"
cut -f1 "$OUT/go-cli.tsv" > "$OUT/go-cli.txt"
cut -f1 "$OUT/zig-cli.tsv" > "$OUT/zig-cli.txt"
comm -23 "$OUT/go-cli.txt" "$OUT/zig-cli.txt" > "$OUT/cli-go-only.txt"
comm -13 "$OUT/go-cli.txt" "$OUT/zig-cli.txt" > "$OUT/cli-zig-only.txt"
both=$(comm -12 "$OUT/go-cli.txt" "$OUT/zig-cli.txt" | wc -l | tr -d ' ')
allow_apply cli-diff "$OUT/cli-go-only.txt"
n=$(count "$OUT/cli-go-only.txt")
echo "cli go=$(count "$OUT/go-cli.txt") zig=$(count "$OUT/zig-cli.txt") both=$both go_only=$n zig_only=$(count "$OUT/cli-zig-only.txt") allowed=$(count "$OUT/cli-go-only.txt.allowed")"
gate_exit "$n"
