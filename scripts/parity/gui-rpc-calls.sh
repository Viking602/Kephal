#!/usr/bin/env bash
# Gate: every RPC method that the Zig GUI sends has an exact handler name in the Zig daemon.
# A prefix route does not count: browser.* reaches a state-only catch-all and extensions.plugin.* returns
# PluginsRemoved. Such rows are marked prefix:<p> in gui-rpc-unrouted.tsv.
# Usage: bash gui-rpc-calls.sh [repo] [go-ref]. Runs rpc-diff.sh first. Exit 0 only when no GUI method,
# minus allow/gui-rpc-calls.tsv, is unrouted or prefix-only.
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/common.sh"
bash "$HERE/rpc-diff.sh" "$REPO" "$REF" > /dev/null || [ $? = 1 ]
# A call site is .rpc/.submit/.typed/.call/.send/.request/.subscribe with a string literal method, also behind a
# type argument (typed) or an if/else that picks one of two literals. Every literal of the match is one method.
RX='\.(rpc|submit|typed|call|send|request|subscribe)\(([^,()]+, )?(a, |self\.allocator, )?(if \([^)]*\) "[a-z][a-z_.]*" else )?"[a-z][a-z_]*(\.[a-z_]+)*"'
( cd "$REPO" && { grep -rnoE "$RX" gui/src --include='*.zig' || true; } ) \
  | { grep -vE '(_tests?|/tests?|/tester)\.zig:' || true; } \
  | "$AWK" '{ split($0, f, ":"); loc = f[1] ":" f[2]; s = $0; sub(/^[^:]*:[0-9]*:/, "", s)
      while (match(s, /"[a-z][a-z_.]*"/)) { print substr(s, RSTART + 1, RLENGTH - 2) "\t" loc; s = substr(s, RSTART + RLENGTH) } }' \
  | sort -u -t "$(printf '\t')" -k1,1 > "$OUT/gui-rpc.tsv"
: > "$OUT/gui-rpc-unrouted.tsv"
while IFS=$'\t' read -r m loc; do
  grep -qxF "$m" "$OUT/zig-rpc.txt" && continue
  hit=""; while read -r p; do case "$m" in "$p"*) hit="$p";; esac; done < "$OUT/zig-rpc-prefixes.txt"
  printf '%s\t%s\t%s\n' "$m" "$loc" "${hit:+prefix:$hit}" >> "$OUT/gui-rpc-unrouted.tsv"
done < "$OUT/gui-rpc.tsv"
allow_apply gui-rpc-calls "$OUT/gui-rpc-unrouted.tsv"
n=$(count "$OUT/gui-rpc-unrouted.tsv")
echo "gui gui_methods=$(count "$OUT/gui-rpc.tsv") unrouted_or_prefix=$n prefix_only=$(grep -c "$(printf '\tprefix:')" "$OUT/gui-rpc-unrouted.tsv" || true) allowed=$(count "$OUT/gui-rpc-unrouted.tsv.allowed")"
gate_exit "$n"
