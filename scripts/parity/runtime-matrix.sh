#!/usr/bin/env bash
# Gate: runtime adapter capability matrix, Go origin/main internal/runtime/<id> vs Zig daemon/src/runtime.
# Go capability = exported Adapter method names per adapter package (Probe, ProbeWith, Preview, Execute,
# EvictThread, EvictAll, Close, ProbeQuota, ResetQuota). Zig capability = mechanical greps listed below.
# Evidence limits: EvictThread, EvictAll, Close and ResetQuota are greps over the whole daemon,
# not per runtime. One hit marks the capability present for every runtime. Read the evidence column.
# Preview is per runtime: the runtime branch in runtime/preview.zig (served by settings.get and runtime.probe).
# Usage: bash runtime-matrix.sh [repo] [go-ref]. Exit 0 only when every Go capability, minus
# allow/runtime-matrix.tsv, has Zig evidence. The allowlist key is "runtime.Capability", e.g. "dim.Execute".
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/common.sh"
go_tree internal/runtime
Z="$REPO/daemon/src"
: > "$OUT/runtime-go.tsv"
for d in agy claude codex dim pi; do
  for f in "$TMP/internal/runtime/$d"/*.go; do
    case "$f" in *_test.go) continue;; esac
    grep -nE '^func \(a \*?[A-Za-z]*Adapter\) (Probe|ProbeWith|Preview|Execute|EvictThread|EvictAll|Close|ProbeQuota|ResetQuota)\(' "$f" \
      | sed -E "s|^([0-9]+):func \([^)]*\) ([A-Za-z]+)\(.*|$d\t\2\t${f#$TMP/}:\1|" >> "$OUT/runtime-go.tsv" || true
  done
done
# claude is streamjson.Adapter with claude.Codec (internal/runtime/claude/claude.go:33); attribute its methods to claude.
grep -nE '^func \(a \*?Adapter\) (Probe|ProbeWith|Preview|Execute|EvictThread|EvictAll|Close|ProbeQuota|ResetQuota)\(' "$TMP/internal/runtime/streamjson/stream.go" \
  | sed -E "s|^([0-9]+):func \([^)]*\) ([A-Za-z]+)\(.*|claude\t\2\tinternal/runtime/streamjson/stream.go:\1|" >> "$OUT/runtime-go.tsv" || true
sort -u -o "$OUT/runtime-go.tsv" "$OUT/runtime-go.tsv"
# Zig evidence per (runtime, capability). Each probe prints file:line or nothing.
zig_ev() { # $1 runtime $2 capability
  local rt=$1 cap=$2
  case "$cap" in
    Execute)   grep -nE "eql\(u8, rt, \"$rt\"\)" "$Z/runtime/executor.zig" | head -1 | sed "s|^|runtime/executor.zig:|;s|:\([0-9]*\):.*|:\1|" ;;
    Probe|ProbeWith) grep -nE "\"$rt\"" "$Z/runtime/discover.zig" | head -1 | sed "s|^|runtime/discover.zig:|;s|:\([0-9]*\):.*|:\1|" ;;
    Preview)   grep -nE "eql\(u8, runtime_id, \"$rt\"\)" "$Z/runtime/preview.zig" | head -1 | sed "s|^|runtime/preview.zig:|;s|:\([0-9]*\):.*|:\1|" ;;
    EvictThread|EvictAll|Close) grep -rnE 'pool\.(evict|release|acquire)\(|[eE]victThread' "$Z/runtime" "$Z/core" --include='*.zig' | head -1 | sed "s|^$Z/||;s|:\([0-9]*\):.*|:\1|" ;;
    ProbeQuota) grep -nE "eql\(u8, runtime_id, \"$rt\"\)" "$Z/runtime/auth.zig" | head -1 | sed "s|^|runtime/auth.zig:|;s|:\([0-9]*\):.*|:\1|" ;;
    ResetQuota) grep -rnE '"codex\.quota\.reset"|resetQuota|ResetQuota' "$Z" --include='*.zig' | head -1 | sed "s|^$Z/||;s|:\([0-9]*\):.*|:\1|" ;;
  esac
}
: > "$OUT/runtime-matrix.tsv"
while IFS=$'\t' read -r rt cap goloc; do
  ev=$(zig_ev "$rt" "$cap" || true)
  [ -n "$ev" ] || ev=NONE
  printf '%s\t%s\t%s\t%s\n' "$rt" "$cap" "$goloc" "$ev" >> "$OUT/runtime-matrix.tsv"
done < "$OUT/runtime-go.tsv"
"$AWK" -F'\t' '$4 == "NONE"' "$OUT/runtime-matrix.tsv" > "$OUT/runtime-missing.tsv"
allow_apply runtime-matrix "$OUT/runtime-missing.tsv" 2 .
n=$(count "$OUT/runtime-missing.tsv")
echo "runtime go_caps=$(count "$OUT/runtime-go.tsv") zig_none=$n allowed=$(count "$OUT/runtime-missing.tsv.allowed") adapters_go=$(cut -f1 "$OUT/runtime-go.tsv" | sort -u | paste -sd, -)"
gate_exit "$n"
