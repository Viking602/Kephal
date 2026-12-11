#!/usr/bin/env bash
# Gate: MCP tool names, Go reference internal/tools vs Zig daemon/src/mcp/bridge.zig,
# plus a check that the Zig daemon routes every ipc_method of the bridge (exact name).
# Usage: bash tools-diff.sh [repo] [go-ref]. Runs rpc-diff.sh first. Exit 0 only when no Go tool,
# minus allow/tools-diff.tsv, is missing and no bridge ipc_method is unrouted.
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/common.sh"
bash "$HERE/rpc-diff.sh" "$REPO" "$REF" > /dev/null || [ $? = 1 ]
go_tree internal/tools
( cd "$TMP/internal/tools" && ls *.go | grep -v '_test\.go$' | xargs "$AWK" -f "$HERE/go-tools.awk" ) | sort -u > "$OUT/go-tools.tsv"
mapfile -t tool_files < <(zig_files mcp/tools)
"$AWK" -f "$HERE/zig-tools.awk" "$REPO/daemon/src/mcp/bridge.zig" "${tool_files[@]}" | sort -u > "$OUT/zig-tools.tsv"
# Go merges the external flow_* tools into the session server (mcp.go registerExternalGenericTools).
cut -f1 "$OUT/go-tools.tsv" | sed 's/^external:/session:/' | sort -u > "$OUT/go-tools.txt"
cut -f1 "$OUT/zig-tools.tsv" | sort -u > "$OUT/zig-tools.txt"
comm -23 "$OUT/go-tools.txt" "$OUT/zig-tools.txt" > "$OUT/tools-go-only.txt"
comm -13 "$OUT/go-tools.txt" "$OUT/zig-tools.txt" > "$OUT/tools-zig-only.txt"
cut -f3 "$OUT/zig-tools.tsv" | sort -u | comm -23 - "$OUT/zig-rpc.txt" > "$OUT/tools-bridge-unrouted.txt"
allow_apply tools-diff "$OUT/tools-go-only.txt"
n=$(count "$OUT/tools-go-only.txt"); u=$(count "$OUT/tools-bridge-unrouted.txt")
echo "tools go=$(count "$OUT/go-tools.txt") zig=$(count "$OUT/zig-tools.txt") go_only=$n zig_only=$(count "$OUT/tools-zig-only.txt") bridge_unrouted=$u allowed=$(count "$OUT/tools-go-only.txt.allowed")"
gate_exit $((n + u))
