#!/usr/bin/env bash
# Gate: RPC methods present in Go and Zig whose effective Zig handler only returns a constant body.
# Actor (core/actor.zig dispatchRpc) runs first; core/router.zig is the fallback.
# Usage: bash rpc-stubs.sh [repo] [go-ref]. Runs rpc-diff.sh first. Exit 0 only when no shared method,
# minus allow/rpc-stubs.tsv, is a constant stub.
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/common.sh"
bash "$HERE/rpc-diff.sh" "$REPO" "$REF" > /dev/null || [ $? = 1 ]
# Order = dispatch order: actor.zig, then core/rpc/*.zig (router.route checks them first), then router.zig.
mapfile -t rpc_files < <(zig_files core/rpc)
"$AWK" -f "$HERE/zig-rpc-stubs.awk" "$REPO/daemon/src/core/actor.zig" "${rpc_files[@]}" "$REPO/daemon/src/core/router.zig" > "$OUT/zig-rpc-handlers.tsv"
# Effective handler: the first actor entry, else the first router entry.
"$AWK" -F'\t' '$1 !~ /^PREFIX:/ { if (!($1 in loc) || (loc[$1] ~ /^core\/router/ && $2 ~ /^core\/actor/)) { loc[$1]=$2; fl[$1]=$4 } }
  END { for (m in loc) print m "\t" loc[m] "\t" fl[m] }' "$OUT/zig-rpc-handlers.tsv" | sort > "$OUT/zig-rpc-effective.tsv"
join -t "$(printf '\t')" "$OUT/rpc-both.txt" "$OUT/zig-rpc-effective.tsv" | "$AWK" -F'\t' '$3=="CONST_RETURN"' > "$OUT/rpc-stubbed.tsv"
allow_apply rpc-stubs "$OUT/rpc-stubbed.tsv"
n=$(count "$OUT/rpc-stubbed.tsv")
echo "stubs stubbed_shared=$n allowed=$(count "$OUT/rpc-stubbed.tsv.allowed")"
gate_exit "$n"
